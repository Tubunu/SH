//! Data Access Object for `SHARE_JSON` table.
//! Universal key-value structured cache for feeds, topics, cardlists, and user profiles.

use rusqlite::params;

use crate::storage::db::{DatabaseManager, StorageError};

pub struct ShareJsonDao<'a> {
    db: &'a DatabaseManager,
}

impl<'a> ShareJsonDao<'a> {
    pub fn new(db: &'a DatabaseManager) -> Self {
        Self { db }
    }

    /// Stores or replaces a JSON cache item under the given model key.
    pub fn put(&self, model: &str, json: &str) -> Result<(), StorageError> {
        self.db.with_conn(|conn| {
            let mut stmt = conn.prepare_cached(
                "INSERT INTO \"SHARE_JSON\" (\"MODEL\", \"JSON\") VALUES (?1, ?2)
                 ON CONFLICT(\"MODEL\") DO UPDATE SET \"JSON\" = excluded.\"JSON\";",
            )?;
            stmt.execute(params![model, json])?;
            Ok(())
        })
    }

    /// Retrieves cached JSON content by model key.
    pub fn get(&self, model: &str) -> Result<Option<String>, StorageError> {
        self.db.with_read_conn(|conn| {
            let mut stmt = conn.prepare_cached(
                "SELECT \"JSON\" FROM \"SHARE_JSON\" WHERE \"MODEL\" = ?1 LIMIT 1;",
            )?;
            let mut rows = stmt.query(params![model])?;
            if let Some(row) = rows.next()? {
                let json: String = row.get(0)?;
                Ok(Some(json))
            } else {
                Ok(None)
            }
        })
    }

    /// Deletes a cache entry by model key.
    pub fn delete(&self, model: &str) -> Result<bool, StorageError> {
        self.db.with_conn(|conn| {
            let mut stmt = conn.prepare_cached(
                "DELETE FROM \"SHARE_JSON\" WHERE \"MODEL\" = ?1;",
            )?;
            let affected = stmt.execute(params![model])?;
            Ok(affected > 0)
        })
    }

    /// Deletes all cache entries matching a key prefix using the BINARY PK range index.
    pub fn delete_by_prefix(&self, prefix: &str) -> Result<usize, StorageError> {
        if prefix.is_empty() {
            return self.db.with_conn(|conn| {
                let affected = conn.execute("DELETE FROM \"SHARE_JSON\";", [])?;
                Ok(affected)
            });
        }
        let upper = next_prefix_bound(prefix);
        self.db.with_conn(|conn| {
            let affected = match upper {
                Some(ref hi) => {
                    let mut stmt = conn.prepare_cached(
                        "DELETE FROM \"SHARE_JSON\" WHERE \"MODEL\" >= ?1 AND \"MODEL\" < ?2;",
                    )?;
                    stmt.execute(params![prefix, hi])?
                }
                None => {
                    let mut stmt = conn.prepare_cached(
                        "DELETE FROM \"SHARE_JSON\" WHERE \"MODEL\" >= ?1;",
                    )?;
                    stmt.execute(params![prefix])?
                }
            };
            Ok(affected)
        })
    }
}

/// Computes the smallest valid UTF-8 string strictly greater than every string starting with `prefix`.
fn next_prefix_bound(prefix: &str) -> Option<String> {
    let mut s = prefix.to_string();
    while let Some(c) = s.pop() {
        let mut next = c as u32 + 1;
        if (0xD800..=0xDFFF).contains(&next) {
            next = 0xE000;
        }
        if let Some(next_char) = char::from_u32(next) {
            s.push(next_char);
            return Some(s);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_share_json_cache() {
        let db = DatabaseManager::open_in_memory().unwrap();
        let dao = ShareJsonDao::new(&db);

        assert!(dao.get("feed_cache_1001").unwrap().is_none());

        dao.put("feed_cache_1001", "{\"statuses\":[1,2,3]}").unwrap();
        let fetched = dao.get("feed_cache_1001").unwrap().unwrap();
        assert_eq!(fetched, "{\"statuses\":[1,2,3]}");

        // Overwrite
        dao.put("feed_cache_1001", "{\"statuses\":[4,5,6]}").unwrap();
        let overwritten = dao.get("feed_cache_1001").unwrap().unwrap();
        assert_eq!(overwritten, "{\"statuses\":[4,5,6]}");

        // Delete
        assert!(dao.delete("feed_cache_1001").unwrap());
        assert!(dao.get("feed_cache_1001").unwrap().is_none());

        // Range prefix delete
        dao.put("pref_a", "1").unwrap();
        dao.put("pref_b", "2").unwrap();
        dao.put("pref_中文", "3").unwrap();
        dao.put("preg_keep", "4").unwrap();
        dao.put("other", "5").unwrap();
        assert_eq!(dao.delete_by_prefix("pref_").unwrap(), 3);
        assert!(dao.get("pref_a").unwrap().is_none());
        assert!(dao.get("pref_中文").unwrap().is_none());
        assert_eq!(dao.get("preg_keep").unwrap().as_deref(), Some("4"));
        assert_eq!(dao.get("other").unwrap().as_deref(), Some("5"));
    }

    #[test]
    fn test_delete_by_prefix_utf8_boundaries() {
        let db = DatabaseManager::open_in_memory().unwrap();
        let dao = ShareJsonDao::new(&db);

        // Chars ending in UTF-8 byte 0xBF (e.g., '亿' U+4EBF = E4 BA BF, '使' U+4F7F = E4 BD BF)
        // and ASCII 0x7F must never widen the upper bound or wipe sibling rows.
        dao.put("cache_亿", "1").unwrap();
        dao.put("cache_亿1", "2").unwrap();
        dao.put("cache_热", "3").unwrap();
        dao.put("cache_你", "4").unwrap();
        dao.put("cache_使", "5").unwrap();
        dao.put("cache_使a", "6").unwrap();
        dao.put("亿", "7").unwrap();
        dao.put("亿abc", "8").unwrap();
        dao.put("热", "9").unwrap();
        dao.put("a\x7f", "10").unwrap();
        dao.put("a\x7fx", "11").unwrap();
        dao.put("b", "12").unwrap();

        assert_eq!(dao.delete_by_prefix("cache_亿").unwrap(), 2);
        assert!(dao.get("cache_亿").unwrap().is_none());
        assert!(dao.get("cache_亿1").unwrap().is_none());
        assert_eq!(dao.get("cache_热").unwrap().as_deref(), Some("3"));
        assert_eq!(dao.get("cache_你").unwrap().as_deref(), Some("4"));
        assert_eq!(dao.get("cache_使").unwrap().as_deref(), Some("5"));

        assert_eq!(dao.delete_by_prefix("cache_使").unwrap(), 2);
        assert!(dao.get("cache_使").unwrap().is_none());
        assert!(dao.get("cache_使a").unwrap().is_none());
        assert_eq!(dao.get("cache_热").unwrap().as_deref(), Some("3"));

        assert_eq!(dao.delete_by_prefix("亿").unwrap(), 2);
        assert!(dao.get("亿").unwrap().is_none());
        assert!(dao.get("亿abc").unwrap().is_none());
        assert_eq!(dao.get("热").unwrap().as_deref(), Some("9"));

        assert_eq!(dao.delete_by_prefix("a\x7f").unwrap(), 2);
        assert!(dao.get("a\x7f").unwrap().is_none());
        assert!(dao.get("a\x7fx").unwrap().is_none());
        assert_eq!(dao.get("b").unwrap().as_deref(), Some("12"));

        // Max Unicode scalar prefix produces None (unbounded >= prefix).
        assert_eq!(next_prefix_bound("\u{10FFFF}"), None);
        assert_eq!(next_prefix_bound("a\u{10FFFF}"), Some("b".to_string()));
        assert_eq!(next_prefix_bound("\u{D7FF}"), Some("\u{E000}".to_string()));
    }
}
