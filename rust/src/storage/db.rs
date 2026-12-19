//! Thread-safe SQLite Database Manager for Share Weibo.
//!
//! Handles schema creation, PRAGMA optimizations, in-memory testing mode,
//! and synchronized access across asynchronous Tokio tasks.

use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use thiserror::Error;

pub const SCHEMA_SQL: &str = include_str!("schema.sql");

#[derive(Error, Debug)]
pub enum StorageError {
    #[error("Database error: {0}")]
    Rusqlite(#[from] rusqlite::Error),
    #[error("Lock acquisition error")]
    LockError,
    #[error("IO error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Entity not found: {0}")]
    NotFound(String),
    #[error("Serialization error: {0}")]
    Serialization(#[from] serde_json::Error),
    #[error("Storage validation failed: {0}")]
    Validation(String),
}

#[derive(Clone)]
pub struct DatabaseManager {
    conn: Arc<Mutex<rusqlite::Connection>>,
    has_follower_fts: Arc<AtomicBool>,
}

impl DatabaseManager {
    /// Opens an in-memory database and executes schema initialization.
    /// Ideal for deterministic, fast unit tests.
    pub fn open_in_memory() -> Result<Self, StorageError> {
        let conn = rusqlite::Connection::open_in_memory()?;
        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
            has_follower_fts: Arc::new(AtomicBool::new(false)),
        };
        db.init_pragmas(true)?;
        db.init_schema()?;
        Ok(db)
    }

    /// Opens a persistent SQLite database at the specified file path.
    /// Automatically creates parent directories if they don't exist.
    pub fn open_file<P: AsRef<Path>>(path: P) -> Result<Self, StorageError> {
        let path_ref = path.as_ref();
        if let Some(parent) = path_ref.parent() {
            if !parent.exists() {
                std::fs::create_dir_all(parent)?;
            }
        }

        let conn = rusqlite::Connection::open(path_ref)?;
        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
            has_follower_fts: Arc::new(AtomicBool::new(false)),
        };
        db.init_pragmas(false)?;
        db.init_schema()?;
        Ok(db)
    }

    pub fn has_follower_fts(&self) -> bool {
        self.has_follower_fts.load(Ordering::Relaxed)
    }

    /// Initializes performance and safety PRAGMAs.
    fn init_pragmas(&self, is_memory: bool) -> Result<(), StorageError> {
        let conn = self.conn.lock().map_err(|_| StorageError::LockError)?;
        conn.execute_batch(
            "PRAGMA foreign_keys = ON;
             PRAGMA busy_timeout = 5000;",
        )?;
        if !is_memory {
            conn.execute_batch(
                "PRAGMA journal_mode = WAL;
                 PRAGMA synchronous = NORMAL;",
            )?;
        }
        Ok(())
    }

    /// Executes the 9 core tables DDL script and idempotent migrations.
    pub fn init_schema(&self) -> Result<(), StorageError> {
        let conn = self.conn.lock().map_err(|_| StorageError::LockError)?;
        conn.execute_batch(SCHEMA_SQL)?;

        // Idempotent migration: add AVATAR column to existing STATUS_HISTORY tables.
        let has_avatar: bool = {
            let mut stmt = conn.prepare("PRAGMA table_info(\"STATUS_HISTORY\");")?;
            let cols = stmt.query_map([], |row| row.get::<_, String>(1))?;
            let mut found = false;
            for c in cols {
                if c?.eq_ignore_ascii_case("AVATAR") {
                    found = true;
                    break;
                }
            }
            found
        };
        if !has_avatar {
            if let Err(e) =
                conn.execute_batch("ALTER TABLE \"STATUS_HISTORY\" ADD COLUMN \"AVATAR\" TEXT;")
            {
                if !e.to_string().to_lowercase().contains("duplicate column name") {
                    return Err(StorageError::Rusqlite(e));
                }
            }
        }

        // Idempotent index migrations for existing databases.
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS \"IDX_STATUS_DRAFTS_UID\" ON \"STATUS_DRAFTS\" (\"UID\", \"DATE\" DESC);
             CREATE INDEX IF NOT EXISTS \"IDX_BLACK_LIST_UID\" ON \"BLACK_LIST\" (\"UID\", \"TYPE\", \"STATE\", \"KEY\");",
        )?;

        // Create FTS5 trigram table for fast substring @ autocomplete when available.
        let fts_ok = conn
            .execute_batch(
                "CREATE VIRTUAL TABLE IF NOT EXISTS \"FOLLOWER_FTS\" USING fts5(
                    \"NAME\",
                    \"PINYIN_NAME\",
                    content='FOLLOWER',
                    content_rowid='_id',
                    tokenize='trigram'
                );",
            )
            .is_ok();
        let mut fts_usable = fts_ok;
        if fts_ok {
            // For external-content FTS5 tables, COUNT(*) on FOLLOWER_FTS reads the
            // content table directly instead of the index; inspect _docsize instead.
            let docsize_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM \"FOLLOWER_FTS_docsize\";", [], |r| {
                    r.get(0)
                })
                .unwrap_or(-1);
            let row_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM \"FOLLOWER\";", [], |r| r.get(0))
                .unwrap_or(0);
            if docsize_count != row_count {
                if conn
                    .execute_batch(
                        "INSERT INTO \"FOLLOWER_FTS\"(\"FOLLOWER_FTS\") VALUES('rebuild');",
                    )
                    .is_err()
                {
                    fts_usable = false;
                }
            }
        }
        self.has_follower_fts.store(fts_usable, Ordering::Relaxed);
        Ok(())
    }

    /// Executes a closure with a borrowed connection.
    pub fn with_conn<F, R>(&self, f: F) -> Result<R, StorageError>
    where
        F: FnOnce(&rusqlite::Connection) -> Result<R, StorageError>,
    {
        let conn = self.conn.lock().map_err(|_| StorageError::LockError)?;
        f(&conn)
    }

    /// Executes a closure with a mutable connection.
    pub fn with_conn_mut<F, R>(&self, f: F) -> Result<R, StorageError>
    where
        F: FnOnce(&mut rusqlite::Connection) -> Result<R, StorageError>,
    {
        let mut conn = self.conn.lock().map_err(|_| StorageError::LockError)?;
        f(&mut conn)
    }

    /// Executes an arbitrary SQL command.
    pub fn execute(
        &self,
        sql: &str,
        params: &[&dyn rusqlite::ToSql],
    ) -> Result<usize, StorageError> {
        let conn = self.conn.lock().map_err(|_| StorageError::LockError)?;
        Ok(conn.execute(sql, params)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_in_memory_db_schema_tables() {
        let db = DatabaseManager::open_in_memory().unwrap();
        db.with_conn(|conn| {
            let mut stmt = conn
                .prepare("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;")
                .map_err(StorageError::Rusqlite)?;
            let tables: Vec<String> = stmt
                .query_map([], |row| row.get(0))
                .unwrap()
                .map(|r| r.unwrap())
                .collect();

            assert!(tables.contains(&"USER".to_string()));
            assert!(tables.contains(&"STATUS_DRAFTS".to_string()));
            assert!(tables.contains(&"STATUS_HISTORY".to_string()));
            assert!(tables.contains(&"GROUP_LIST".to_string()));
            assert!(tables.contains(&"GROUP_MEMBER".to_string()));
            assert!(tables.contains(&"FOLLOWER".to_string()));
            assert!(tables.contains(&"BLACK_LIST".to_string()));
            assert!(tables.contains(&"USER_HISTORY".to_string()));
            assert!(tables.contains(&"SHARE_JSON".to_string()));
            Ok(())
        })
        .unwrap();
    }

    #[test]
    fn test_follower_fts_rebuilds_on_existing_db_with_empty_docsize() {
        let db = DatabaseManager::open_in_memory().unwrap();
        // Simulate an existing pre-FTS5 database: rows in FOLLOWER while FOLLOWER_FTS is unpopulated.
        db.with_conn(|conn| {
            conn.execute_batch("DROP TABLE IF EXISTS \"FOLLOWER_FTS\";")?;
            conn.execute(
                "INSERT INTO \"FOLLOWER\" (\"UID\", \"TID\", \"NAME\", \"PINYIN_NAME\", \"FOLLOWING\")
                 VALUES ('u1', 't1', 'AliceZhang', 'alicezhang', 1);",
                [],
            )?;
            Ok(())
        })
        .unwrap();

        // Re-running init_schema must detect docsize_count (0) != row_count (1) and rebuild.
        db.init_schema().unwrap();
        assert!(db.has_follower_fts());

        let count: i64 = db
            .with_conn(|conn| {
                conn.query_row(
                    "SELECT COUNT(*) FROM \"FOLLOWER_FTS\" WHERE \"FOLLOWER_FTS\" MATCH '\"alice\"';",
                    [],
                    |r| r.get(0),
                )
                .map_err(StorageError::Rusqlite)
            })
            .unwrap();
        assert_eq!(count, 1);
    }
}
