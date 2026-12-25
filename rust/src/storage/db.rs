//! Thread-safe SQLite Database Manager for Share Weibo.
//!
//! Handles schema creation, PRAGMA optimizations, in-memory testing mode,
//! and synchronized access across asynchronous Tokio tasks.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use rusqlite::OptionalExtension;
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
    db_path: Option<Arc<PathBuf>>,
    read_pool: Arc<Mutex<Vec<rusqlite::Connection>>>,
    has_follower_fts: Arc<AtomicBool>,
}

const MAX_READ_POOL_CONNS: usize = 4;

impl DatabaseManager {
    /// Opens an in-memory database and executes schema initialization.
    /// Ideal for deterministic, fast unit tests.
    pub fn open_in_memory() -> Result<Self, StorageError> {
        let conn = rusqlite::Connection::open_in_memory()?;
        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
            db_path: None,
            read_pool: Arc::new(Mutex::new(Vec::new())),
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
            db_path: Some(Arc::new(path_ref.to_path_buf())),
            read_pool: Arc::new(Mutex::new(Vec::new())),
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
                 PRAGMA synchronous = NORMAL;
                 PRAGMA mmap_size = 67108864;
                 PRAGMA temp_store = MEMORY;
                 PRAGMA cache_size = -8000;",
            )?;
        }
        Ok(())
    }

    fn open_read_only_connection(path: &Path) -> Result<rusqlite::Connection, StorageError> {
        let flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
            | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let conn = rusqlite::Connection::open_with_flags(path, flags)?;
        conn.execute_batch(
            "PRAGMA busy_timeout = 5000;
             PRAGMA query_only = ON;
             PRAGMA mmap_size = 67108864;
             PRAGMA temp_store = MEMORY;
             PRAGMA cache_size = -4000;",
        )?;
        Ok(conn)
    }

    /// Executes the 9 core tables DDL script and idempotent migrations.
    pub fn init_schema(&self) -> Result<(), StorageError> {
        let mut conn = self.conn.lock().map_err(|_| StorageError::LockError)?;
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

        // Idempotent migration: add PINYIN_INITIALS column to existing FOLLOWER tables.
        let has_pinyin_initials: bool = {
            let mut stmt = conn.prepare("PRAGMA table_info(\"FOLLOWER\");")?;
            let cols = stmt.query_map([], |row| row.get::<_, String>(1))?;
            let mut found = false;
            for c in cols {
                if c?.eq_ignore_ascii_case("PINYIN_INITIALS") {
                    found = true;
                    break;
                }
            }
            found
        };
        if !has_pinyin_initials {
            if let Err(e) =
                conn.execute_batch("ALTER TABLE \"FOLLOWER\" ADD COLUMN \"PINYIN_INITIALS\" TEXT;")
            {
                if !e.to_string().to_lowercase().contains("duplicate column name") {
                    return Err(StorageError::Rusqlite(e));
                }
            }
        }

        // Idempotent index migrations for existing databases.
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS \"IDX_STATUS_DRAFTS_UID\" ON \"STATUS_DRAFTS\" (\"UID\", \"DATE\" DESC);
             CREATE INDEX IF NOT EXISTS \"IDX_BLACK_LIST_UID\" ON \"BLACK_LIST\" (\"UID\", \"TYPE\", \"STATE\", \"KEY\");
             CREATE INDEX IF NOT EXISTS \"IDX_FOLLOWER_UID_PINYIN\" ON \"FOLLOWER\" (\"UID\", \"PINYIN_NAME\");
             CREATE INDEX IF NOT EXISTS \"IDX_FOLLOWER_UID_INITIALS\" ON \"FOLLOWER\" (\"UID\", \"PINYIN_INITIALS\");",
        )?;

        // Idempotent one-time backfill for pre-upgrade FOLLOWER rows missing PINYIN_INITIALS.
        let mut pinyin_name_changed = false;
        let needs_backfill: bool = conn
            .query_row(
                "SELECT 1 FROM \"FOLLOWER\" WHERE \"PINYIN_INITIALS\" IS NULL LIMIT 1;",
                [],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if needs_backfill {
            let pending: Vec<(i64, String, Option<String>)> = {
                let mut stmt = conn.prepare(
                    "SELECT \"_id\", \"NAME\", \"PINYIN_NAME\" FROM \"FOLLOWER\" WHERE \"PINYIN_INITIALS\" IS NULL;",
                )?;
                let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
                let mut out = Vec::new();
                for r in rows {
                    out.push(r?);
                }
                out
            };
            if !pending.is_empty() {
                let tx = conn.transaction()?;
                {
                    let mut upd_both = tx.prepare_cached(
                        "UPDATE \"FOLLOWER\" SET \"PINYIN_NAME\" = ?1, \"PINYIN_INITIALS\" = ?2 WHERE \"_id\" = ?3;",
                    )?;
                    let mut upd_init = tx.prepare_cached(
                        "UPDATE \"FOLLOWER\" SET \"PINYIN_INITIALS\" = ?1 WHERE \"_id\" = ?2;",
                    )?;
                    for (rowid, name, existing_py) in pending {
                        let (auto_full, auto_initials) =
                            crate::storage::dao::follower_dao::compute_pinyin_keys(&name);
                        let missing_py = existing_py
                            .as_deref()
                            .map(str::trim)
                            .is_none_or(|s| s.is_empty());
                        if missing_py && !auto_full.is_empty() {
                            upd_both.execute(rusqlite::params![auto_full, auto_initials, rowid])?;
                            pinyin_name_changed = true;
                        } else {
                            upd_init.execute(rusqlite::params![auto_initials, rowid])?;
                        }
                    }
                }
                tx.commit()?;
            }
        }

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
            if docsize_count != row_count || pinyin_name_changed {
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

    /// Executes a closure with a borrowed writer connection.
    pub fn with_conn<F, R>(&self, f: F) -> Result<R, StorageError>
    where
        F: FnOnce(&rusqlite::Connection) -> Result<R, StorageError>,
    {
        let conn = self.conn.lock().map_err(|_| StorageError::LockError)?;
        f(&conn)
    }

    /// Executes a read-only query using a pooled WAL reader connection on file-backed DBs,
    /// allowing concurrent reads without blocking on the single writer mutex.
    pub fn with_read_conn<F, R>(&self, f: F) -> Result<R, StorageError>
    where
        F: FnOnce(&rusqlite::Connection) -> Result<R, StorageError>,
    {
        let Some(ref path) = self.db_path else {
            return self.with_conn(f);
        };

        let pooled = {
            let mut pool = self.read_pool.lock().map_err(|_| StorageError::LockError)?;
            pool.pop()
        };

        let reader = match pooled {
            Some(conn) => conn,
            None => match Self::open_read_only_connection(path.as_ref()) {
                Ok(conn) => conn,
                Err(_) => return self.with_conn(f),
            },
        };

        let result = f(&reader);

        if let Ok(mut pool) = self.read_pool.lock() {
            if pool.len() < MAX_READ_POOL_CONNS {
                pool.push(reader);
            }
        }

        result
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

    #[test]
    fn test_file_db_concurrent_wal_readers() {
        let dir = std::env::temp_dir().join(format!(
            "share_wal_pool_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let db_path = dir.join("test.db");
        let db = DatabaseManager::open_file(&db_path).unwrap();
        db.execute(
            "INSERT INTO \"SHARE_JSON\" (\"MODEL\", \"JSON\") VALUES ('k1', '{\"ok\":1}');",
            &[],
        )
        .unwrap();

        let mut handles = Vec::new();
        for _ in 0..8 {
            let db_clone = db.clone();
            handles.push(std::thread::spawn(move || {
                for _ in 0..20 {
                    let v: String = db_clone
                        .with_read_conn(|conn| {
                            conn.query_row(
                                "SELECT \"JSON\" FROM \"SHARE_JSON\" WHERE \"MODEL\" = 'k1';",
                                [],
                                |r| r.get(0),
                            )
                            .map_err(StorageError::Rusqlite)
                        })
                        .unwrap();
                    assert_eq!(v, "{\"ok\":1}");
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
