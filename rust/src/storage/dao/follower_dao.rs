//! Data Access Object for `FOLLOWER` table.
//! Manages local follower & following directory for instant `@` mentions search.

use std::collections::HashSet;

use pinyin::ToPinyin;
use rusqlite::{params, Row};

use crate::storage::db::{DatabaseManager, StorageError};
use crate::storage::models::FollowerEntity;

/// Computes lowercase full Pinyin and Pinyin initials from a display name.
/// Example: `"王小明"` -> `("wangxiaoming", "wxm")`, `"AliceZhang"` -> `("alicezhang", "az")`.
pub fn compute_pinyin_keys(name: &str) -> (String, String) {
    let mut full = String::with_capacity(name.len() * 2);
    let mut initials = String::with_capacity(name.len());
    let mut prev_ascii_alnum = false;
    let mut prev_ascii_lower = false;

    for ch in name.chars() {
        if let Some(py) = ch.to_pinyin() {
            let plain = py.plain();
            full.push_str(plain);
            if let Some(first) = plain.chars().next() {
                initials.push(first);
            }
            prev_ascii_alnum = false;
            prev_ascii_lower = false;
        } else if ch.is_ascii_alphanumeric() {
            let lower = ch.to_ascii_lowercase();
            full.push(lower);
            let is_boundary = !prev_ascii_alnum || (ch.is_ascii_uppercase() && prev_ascii_lower);
            if is_boundary {
                initials.push(lower);
            }
            prev_ascii_alnum = true;
            prev_ascii_lower = ch.is_ascii_lowercase();
        } else {
            prev_ascii_alnum = false;
            prev_ascii_lower = false;
        }
    }

    (full, initials)
}

/// Computes the exclusive lexicographical upper bound for a non-empty ASCII prefix
/// so SQLite can satisfy prefix matching via a B-tree range scan on `IDX_FOLLOWER_UID_INITIALS`.
fn ascii_prefix_upper_bound(prefix: &str) -> Option<String> {
    if prefix.is_empty() || !prefix.is_ascii() {
        return None;
    }
    let mut bytes = prefix.as_bytes().to_vec();
    while let Some(last) = bytes.pop() {
        if last < 0x7F {
            bytes.push(last + 1);
            return String::from_utf8(bytes).ok();
        }
    }
    None
}

fn sort_and_truncate_followers(list: &mut Vec<FollowerEntity>, limit: usize) {
    list.sort_by(|a, b| {
        b.following
            .unwrap_or(0)
            .cmp(&a.following.unwrap_or(0))
            .then_with(|| a.name.cmp(&b.name))
    });
    list.truncate(limit);
}

pub struct FollowerDao<'a> {
    db: &'a DatabaseManager,
}

impl<'a> FollowerDao<'a> {
    pub fn new(db: &'a DatabaseManager) -> Self {
        Self { db }
    }

    fn row_to_entity(row: &Row) -> rusqlite::Result<FollowerEntity> {
        Ok(FollowerEntity {
            id: row.get(0)?,
            uid: row.get(1)?,
            tid: row.get(2)?,
            name: row.get(3)?,
            pinyin_name: row.get(4)?,
            gender: row.get(5)?,
            description: row.get(6)?,
            avatar: row.get(7)?,
            verified: row.get(8)?,
            verified_type: row.get(9)?,
            following: row.get(10)?,
            follow_me: row.get(11)?,
        })
    }

    /// Batch inserts or updates follower records with idempotency, auto-computed Pinyin keys,
    /// and incremental FTS5 index maintenance.
    pub fn insert_or_replace_batch(
        &self,
        uid: &str,
        followers: &[FollowerEntity],
    ) -> Result<(), StorageError> {
        if followers.is_empty() {
            return Ok(());
        }
        let has_fts = self.db.has_follower_fts();
        let bulk_rebuild = has_fts && followers.len() > 1000;
        self.db.with_conn_mut(|conn| {
            let tx = conn.transaction()?;
            {
                let mut select_old = tx.prepare_cached(
                    "SELECT \"_id\", \"NAME\", \"PINYIN_NAME\"
                     FROM \"FOLLOWER\"
                     WHERE \"UID\" = ?1 AND \"TID\" = ?2
                     LIMIT 1;",
                )?;
                let mut fts_delete = if has_fts && !bulk_rebuild {
                    Some(tx.prepare_cached(
                        "INSERT INTO \"FOLLOWER_FTS\"(\"FOLLOWER_FTS\", rowid, \"NAME\", \"PINYIN_NAME\")
                         VALUES('delete', ?1, ?2, ?3);",
                    )?)
                } else {
                    None
                };
                let mut fts_insert = if has_fts && !bulk_rebuild {
                    Some(tx.prepare_cached(
                        "INSERT INTO \"FOLLOWER_FTS\"(rowid, \"NAME\", \"PINYIN_NAME\")
                         VALUES(?1, ?2, ?3);",
                    )?)
                } else {
                    None
                };
                let mut stmt = tx.prepare_cached(
                    "INSERT OR REPLACE INTO \"FOLLOWER\" (
                        \"UID\", \"TID\", \"NAME\", \"PINYIN_NAME\", \"PINYIN_INITIALS\", \"GENDER\",
                        \"DESCRIPTION\", \"AVATAR\", \"VERIFIED\", \"VERIFIED_TYPE\",
                        \"FOLLOWING\", \"FOLLOW_ME\"
                    ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12);",
                )?;
                for f in followers {
                    if let Some(ref mut del_stmt) = fts_delete {
                        let old_row: Option<(i64, String, Option<String>)> = select_old
                            .query_row(params![uid, f.tid], |r| {
                                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
                            })
                            .ok();
                        if let Some((old_id, old_name, old_py)) = old_row {
                            let _ = del_stmt.execute(params![old_id, old_name, old_py]);
                        }
                    }

                    let (auto_full, auto_initials) = compute_pinyin_keys(&f.name);
                    let effective_pinyin: Option<String> = match f.pinyin_name.as_deref() {
                        Some(s) if !s.trim().is_empty() => Some(s.trim().to_ascii_lowercase()),
                        _ if !auto_full.is_empty() => Some(auto_full),
                        _ => None,
                    };
                    // Store empty string instead of NULL so NULL unambiguously marks un-migrated rows.
                    let effective_initials: Option<String> = Some(auto_initials);

                    stmt.execute(params![
                        uid,
                        f.tid,
                        f.name,
                        effective_pinyin,
                        effective_initials,
                        f.gender,
                        f.description,
                        f.avatar,
                        f.verified,
                        f.verified_type,
                        f.following,
                        f.follow_me,
                    ])?;

                    if let Some(ref mut ins_stmt) = fts_insert {
                        let new_rowid = tx.last_insert_rowid();
                        let _ = ins_stmt.execute(params![new_rowid, f.name, effective_pinyin]);
                    }
                }
            }
            if bulk_rebuild {
                tx.execute(
                    "INSERT INTO \"FOLLOWER_FTS\"(\"FOLLOWER_FTS\") VALUES('rebuild');",
                    [],
                )?;
            }
            tx.commit()?;
            Ok(())
        })
    }

    /// Searches followers by name, full pinyin, or pinyin initials
    /// (combines FTS5 trigram index for >= 3 chars with indexed PINYIN_INITIALS lookup).
    pub fn search_by_query(
        &self,
        uid: &str,
        query: &str,
        limit: usize,
    ) -> Result<Vec<FollowerEntity>, StorageError> {
        let trimmed = query.trim();
        let trimmed_lower = trimmed.to_lowercase();
        let use_fts = self.db.has_follower_fts()
            && !trimmed.contains('\0')
            && trimmed.chars().count() >= 3;
        self.db.with_read_conn(|conn| {
            if use_fts {
                let fts_query = format!("\"{}\"", trimmed.replace('"', "\"\""));
                let fts_result: Result<Vec<FollowerEntity>, rusqlite::Error> = (|| {
                    let mut stmt = conn.prepare_cached(
                        "SELECT f.\"_id\", f.\"UID\", f.\"TID\", f.\"NAME\", f.\"PINYIN_NAME\", f.\"GENDER\",
                                f.\"DESCRIPTION\", f.\"AVATAR\", f.\"VERIFIED\", f.\"VERIFIED_TYPE\",
                                f.\"FOLLOWING\", f.\"FOLLOW_ME\"
                         FROM \"FOLLOWER_FTS\" ft
                         INNER JOIN \"FOLLOWER\" f ON f.\"_id\" = ft.rowid
                         WHERE ft.\"FOLLOWER_FTS\" MATCH ?1 AND f.\"UID\" = ?2
                         ORDER BY f.\"FOLLOWING\" DESC, f.\"NAME\" ASC
                         LIMIT ?3;",
                    )?;
                    let iter = stmt.query_map(params![fts_query, uid, limit], |row| {
                        Self::row_to_entity(row)
                    })?;
                    let mut list = Vec::new();
                    for item in iter {
                        list.push(item?);
                    }
                    Ok(list)
                })();
                if let Ok(mut list) = fts_result {
                    if trimmed_lower.is_ascii() {
                        let mut seen: HashSet<String> =
                            list.iter().map(|e| e.tid.clone()).collect();
                        let mut merged_initials = false;
                        // Unconditionally query the B-tree prefix index so high-priority
                        // FOLLOWING=1 initials matches are never dropped behind FTS matches.
                        if let Some(upper) = ascii_prefix_upper_bound(&trimmed_lower) {
                            let mut init_stmt = conn.prepare_cached(
                                "SELECT \"_id\", \"UID\", \"TID\", \"NAME\", \"PINYIN_NAME\", \"GENDER\",
                                        \"DESCRIPTION\", \"AVATAR\", \"VERIFIED\", \"VERIFIED_TYPE\",
                                        \"FOLLOWING\", \"FOLLOW_ME\"
                                 FROM \"FOLLOWER\"
                                 WHERE \"UID\" = ?1 AND \"PINYIN_INITIALS\" >= ?2 AND \"PINYIN_INITIALS\" < ?3
                                 ORDER BY \"FOLLOWING\" DESC, \"NAME\" ASC
                                 LIMIT ?4;",
                            )?;
                            let iter = init_stmt.query_map(
                                params![uid, trimmed_lower, upper, limit],
                                |row| Self::row_to_entity(row),
                            )?;
                            for item in iter {
                                let entity = item?;
                                if seen.insert(entity.tid.clone()) {
                                    list.push(entity);
                                    merged_initials = true;
                                }
                            }
                        }
                        if merged_initials {
                            sort_and_truncate_followers(&mut list, limit);
                        }
                        // Secondary substring fallback only when slots remain.
                        if list.len() < limit {
                            let init_pattern = format!("%{}%", trimmed_lower);
                            let mut sub_stmt = conn.prepare_cached(
                                "SELECT \"_id\", \"UID\", \"TID\", \"NAME\", \"PINYIN_NAME\", \"GENDER\",
                                        \"DESCRIPTION\", \"AVATAR\", \"VERIFIED\", \"VERIFIED_TYPE\",
                                        \"FOLLOWING\", \"FOLLOW_ME\"
                                 FROM \"FOLLOWER\"
                                 WHERE \"UID\" = ?1 AND \"PINYIN_INITIALS\" LIKE ?2
                                 ORDER BY \"FOLLOWING\" DESC, \"NAME\" ASC
                                 LIMIT ?3;",
                            )?;
                            let iter = sub_stmt.query_map(
                                params![uid, init_pattern, limit],
                                |row| Self::row_to_entity(row),
                            )?;
                            let mut merged_sub = false;
                            for item in iter {
                                let entity = item?;
                                if seen.insert(entity.tid.clone()) {
                                    list.push(entity);
                                    merged_sub = true;
                                }
                            }
                            if merged_sub {
                                sort_and_truncate_followers(&mut list, limit);
                            }
                        }
                    }
                    return Ok(list);
                }
            }

            let pattern = format!("%{}%", trimmed);
            let pattern_lower = format!("%{}%", trimmed_lower);
            let mut stmt = conn.prepare_cached(
                "SELECT \"_id\", \"UID\", \"TID\", \"NAME\", \"PINYIN_NAME\", \"GENDER\",
                        \"DESCRIPTION\", \"AVATAR\", \"VERIFIED\", \"VERIFIED_TYPE\",
                        \"FOLLOWING\", \"FOLLOW_ME\"
                 FROM \"FOLLOWER\"
                 WHERE \"UID\" = ?1 AND (
                     \"NAME\" LIKE ?2
                     OR \"PINYIN_NAME\" LIKE ?3
                     OR \"PINYIN_INITIALS\" LIKE ?3
                 )
                 ORDER BY \"FOLLOWING\" DESC, \"NAME\" ASC
                 LIMIT ?4;",
            )?;
            let iter = stmt.query_map(params![uid, pattern, pattern_lower, limit], |row| {
                Self::row_to_entity(row)
            })?;
            let mut list = Vec::new();
            for item in iter {
                list.push(item?);
            }
            Ok(list)
        })
    }

    /// Lists followers with limit.
    pub fn list_all(&self, uid: &str, limit: usize) -> Result<Vec<FollowerEntity>, StorageError> {
        self.db.with_read_conn(|conn| {
            let mut stmt = conn.prepare_cached(
                "SELECT \"_id\", \"UID\", \"TID\", \"NAME\", \"PINYIN_NAME\", \"GENDER\",
                        \"DESCRIPTION\", \"AVATAR\", \"VERIFIED\", \"VERIFIED_TYPE\",
                        \"FOLLOWING\", \"FOLLOW_ME\"
                 FROM \"FOLLOWER\"
                 WHERE \"UID\" = ?1
                 ORDER BY \"NAME\" ASC
                 LIMIT ?2;",
            )?;
            let iter = stmt.query_map(params![uid, limit], |row| Self::row_to_entity(row))?;
            let mut list = Vec::new();
            for item in iter {
                list.push(item?);
            }
            Ok(list)
        })
    }

    /// Clears all followers for a user.
    pub fn clear_all(&self, uid: &str) -> Result<usize, StorageError> {
        let has_fts = self.db.has_follower_fts();
        self.db.with_conn_mut(|conn| {
            let tx = conn.transaction()?;
            let affected = tx.execute("DELETE FROM \"FOLLOWER\" WHERE \"UID\" = ?1;", params![uid])?;
            if has_fts && affected > 0 {
                tx.execute(
                    "INSERT INTO \"FOLLOWER_FTS\"(\"FOLLOWER_FTS\") VALUES('rebuild');",
                    [],
                )?;
            }
            tx.commit()?;
            Ok(affected)
        })
    }

    /// Counts followers for a user.
    pub fn count(&self, uid: &str) -> Result<usize, StorageError> {
        self.db.with_read_conn(|conn| {
            let mut stmt =
                conn.prepare_cached("SELECT COUNT(*) FROM \"FOLLOWER\" WHERE \"UID\" = ?1;")?;
            let count: usize = stmt.query_row(params![uid], |r| r.get(0))?;
            Ok(count)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_follower_search() {
        let db = DatabaseManager::open_in_memory().unwrap();
        let dao = FollowerDao::new(&db);

        let list = vec![
            FollowerEntity {
                uid: "1001001".to_string(),
                tid: "2001".to_string(),
                name: "张三".to_string(),
                pinyin_name: Some("zhangsan".to_string()),
                following: Some(1),
                ..Default::default()
            },
            FollowerEntity {
                uid: "1001001".to_string(),
                tid: "2002".to_string(),
                name: "李四".to_string(),
                pinyin_name: Some("lisi".to_string()),
                following: Some(1),
                ..Default::default()
            },
        ];

        dao.insert_or_replace_batch("1001001", &list).unwrap();
        assert_eq!(dao.count("1001001").unwrap(), 2);

        // Verify idempotency with duplicate batch insertion
        dao.insert_or_replace_batch("1001001", &list).unwrap();
        assert_eq!(dao.count("1001001").unwrap(), 2);

        // Search by Chinese name
        let res_cn = dao.search_by_query("1001001", "张", 10).unwrap();
        assert_eq!(res_cn.len(), 1);
        assert_eq!(res_cn[0].tid, "2001");

        // Search by Pinyin
        let res_py = dao.search_by_query("1001001", "li", 10).unwrap();
        assert_eq!(res_py.len(), 1);
        assert_eq!(res_py[0].tid, "2002");

        // Search >= 3 chars (FTS5 trigram fast path)
        let res_fts = dao.search_by_query("1001001", "zhang", 10).unwrap();
        assert_eq!(res_fts.len(), 1);
        assert_eq!(res_fts[0].tid, "2001");

        // NUL byte in >= 3 char query must safely fall back to LIKE instead of FTS5 error.
        let res_nul = dao.search_by_query("1001001", "ab\0cd", 10).unwrap();
        assert!(res_nul.is_empty());

        // Auto-computed Pinyin + Pinyin initials (both when pinyin_name is None and when provided)
        let extra = vec![
            FollowerEntity {
                uid: "1001001".to_string(),
                tid: "2003".to_string(),
                name: "王小明".to_string(),
                pinyin_name: None,
                following: Some(1),
                ..Default::default()
            },
            FollowerEntity {
                uid: "1001001".to_string(),
                tid: "2004".to_string(),
                name: "陈大华".to_string(),
                pinyin_name: Some("chendahua".to_string()),
                following: Some(1),
                ..Default::default()
            },
        ];
        dao.insert_or_replace_batch("1001001", &extra).unwrap();

        let by_initials = dao.search_by_query("1001001", "wxm", 10).unwrap();
        assert_eq!(by_initials.len(), 1);
        assert_eq!(by_initials[0].tid, "2003");

        let by_short_initials = dao.search_by_query("1001001", "wx", 10).unwrap();
        assert_eq!(by_short_initials.len(), 1);
        assert_eq!(by_short_initials[0].tid, "2003");

        let by_auto_full = dao.search_by_query("1001001", "wang", 10).unwrap();
        assert_eq!(by_auto_full.len(), 1);
        assert_eq!(by_auto_full[0].tid, "2003");

        let by_provided_initials = dao.search_by_query("1001001", "cdh", 10).unwrap();
        assert_eq!(by_provided_initials.len(), 1);
        assert_eq!(by_provided_initials[0].tid, "2004");
    }

    #[test]
    fn test_follower_legacy_backfill_ranking_and_index_plan() {
        // 1. Legacy schema without PINYIN_INITIALS column backfills automatically on open.
        let tmp_dir = std::env::temp_dir().join(format!(
            "share_follower_mig_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&tmp_dir).unwrap();
        let db_path = tmp_dir.join("legacy.db");
        {
            let raw = rusqlite::Connection::open(&db_path).unwrap();
            raw.execute_batch(
                "CREATE TABLE \"FOLLOWER\" (
                    \"_id\" INTEGER PRIMARY KEY AUTOINCREMENT,
                    \"UID\" TEXT NOT NULL,
                    \"TID\" TEXT NOT NULL,
                    \"NAME\" TEXT NOT NULL,
                    \"PINYIN_NAME\" TEXT,
                    \"GENDER\" TEXT,
                    \"DESCRIPTION\" TEXT,
                    \"AVATAR\" TEXT,
                    \"VERIFIED\" INTEGER,
                    \"VERIFIED_TYPE\" INTEGER,
                    \"FOLLOWING\" INTEGER,
                    \"FOLLOW_ME\" INTEGER,
                    UNIQUE(\"UID\", \"TID\")
                );
                INSERT INTO \"FOLLOWER\" (\"UID\", \"TID\", \"NAME\", \"PINYIN_NAME\", \"FOLLOWING\")
                VALUES ('u1', 't_legacy', '王小明', NULL, 1);",
            )
            .unwrap();
        }
        let reopened = DatabaseManager::open_file(&db_path).unwrap();
        let dao = FollowerDao::new(&reopened);
        let found = dao.search_by_query("u1", "wxm", 20).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].tid, "t_legacy");
        // Verify full pinyin was also backfilled for FTS search.
        let found_py = dao.search_by_query("u1", "wang", 20).unwrap();
        assert_eq!(found_py.len(), 1);
        assert_eq!(found_py[0].tid, "t_legacy");
        drop(reopened);
        let _ = std::fs::remove_dir_all(&tmp_dir);

        // 2. Tight limit ranking: FOLLOWING=1 initials match beats FOLLOWING=0 FTS match.
        let db = DatabaseManager::open_in_memory().unwrap();
        let dao = FollowerDao::new(&db);
        dao.insert_or_replace_batch(
            "u1",
            &[
                FollowerEntity {
                    uid: "u1".to_string(),
                    tid: "t_fts_unfollowed".to_string(),
                    name: "awxm_stranger".to_string(),
                    pinyin_name: Some("awxm_stranger".to_string()),
                    following: Some(0),
                    ..Default::default()
                },
                FollowerEntity {
                    uid: "u1".to_string(),
                    tid: "t_init_following".to_string(),
                    name: "王小明".to_string(),
                    pinyin_name: None,
                    following: Some(1),
                    ..Default::default()
                },
            ],
        )
        .unwrap();
        let top1 = dao.search_by_query("u1", "wxm", 1).unwrap();
        assert_eq!(top1.len(), 1);
        assert_eq!(top1[0].tid, "t_init_following");

        // 3. EXPLAIN QUERY PLAN verifies prefix range scan uses IDX_FOLLOWER_UID_INITIALS.
        let upper = ascii_prefix_upper_bound("wxm").unwrap();
        assert_eq!(upper, "wxn");
        let plan_detail: String = db
            .with_read_conn(|conn| {
                let mut stmt = conn.prepare(
                    "EXPLAIN QUERY PLAN
                     SELECT \"_id\" FROM \"FOLLOWER\"
                     WHERE \"UID\" = ?1 AND \"PINYIN_INITIALS\" >= ?2 AND \"PINYIN_INITIALS\" < ?3
                     ORDER BY \"FOLLOWING\" DESC, \"NAME\" ASC
                     LIMIT 20;",
                )?;
                let rows = stmt.query_map(params!["u1", "wxm", upper], |r| r.get::<_, String>(3))?;
                let mut parts = Vec::new();
                for r in rows {
                    parts.push(r?);
                }
                Ok(parts.join(" | "))
            })
            .unwrap();
        assert!(
            plan_detail.contains("IDX_FOLLOWER_UID_INITIALS"),
            "Expected IDX_FOLLOWER_UID_INITIALS in plan: {plan_detail}"
        );
    }
}
