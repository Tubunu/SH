//! Session / multi-account persistence.
//!
//! Only cookie material is stored on disk. Everything else (profile, avatar)
//! is refreshed from the server on start-up so that the local cache can never
//! diverge from the real account state.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::client::WebClient;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct Account {
    pub uid: String,
    pub screen_name: String,
    pub avatar: String,
    pub cookie: Vec<(String, String)>,
    #[serde(default)]
    pub is_guest: bool,
}

impl Account {
    pub fn cookie_string(&self) -> String {
        self.cookie
            .iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("; ")
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SessionFile {
    #[serde(default)]
    pub accounts: Vec<Account>,
    #[serde(default)]
    pub active_uid: String,
}

pub struct SessionStore {
    path: PathBuf,
    data: SessionFile,
}

static ATOMIC_TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub fn write_file_atomic(path: &std::path::Path, raw: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("创建目录失败：{e}"))?;
    }
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let pid = std::process::id();
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("data");
    let tmp_path = path.with_file_name(format!("{file_name}.{pid}.{seq}.tmp"));
    if let Err(e) = std::fs::write(&tmp_path, raw) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(format!("写入临时文件失败：{e}"));
    }
    match std::fs::rename(&tmp_path, path) {
        Ok(()) => Ok(()),
        Err(e) => {
            // On Windows, fall back only if rename fails across target edge cases.
            let _ = std::fs::remove_file(&tmp_path);
            std::fs::write(path, raw).map_err(|_| format!("写入会话失败：{e}"))
        }
    }
}

pub fn write_session_file(path: &std::path::Path, raw: &str) -> Result<(), String> {
    write_file_atomic(path, raw)
}

impl SessionStore {
    pub fn load(dir: &str) -> Self {
        let path = Path::new(dir).join("session.json");
        let data = std::fs::read_to_string(&path)
            .ok()
            .and_then(|raw| serde_json::from_str::<SessionFile>(&raw).ok())
            .unwrap_or_default();
        Self { path, data }
    }

    /// Serializes session data to JSON string (safe to call under lock, then write outside lock).
    pub fn serialize_pretty(&self) -> Result<(std::path::PathBuf, String), String> {
        let raw = serde_json::to_string_pretty(&self.data)
            .map_err(|e| format!("序列化会话失败：{e}"))?;
        Ok((self.path.clone(), raw))
    }

    pub fn save(&self) -> Result<(), String> {
        let (path, raw) = self.serialize_pretty()?;
        write_session_file(&path, &raw)
    }

    pub fn active(&self) -> Option<&Account> {
        if self.data.active_uid.is_empty() {
            return self.data.accounts.first();
        }
        self.data
            .accounts
            .iter()
            .find(|a| a.uid == self.data.active_uid)
            .or_else(|| self.data.accounts.first())
    }

    pub fn accounts(&self) -> &[Account] {
        &self.data.accounts
    }

    /// Inserts or replaces an account and makes it the active one.
    pub fn upsert(&mut self, account: Account) {
        if account.uid.is_empty() {
            return;
        }
        self.data.active_uid = account.uid.clone();
        if let Some(existing) = self
            .data
            .accounts
            .iter_mut()
            .find(|a| a.uid == account.uid)
        {
            *existing = account;
        } else {
            self.data.accounts.push(account);
        }
    }

    pub fn set_active(&mut self, uid: &str) -> Result<Account, String> {
        let found = self
            .data
            .accounts
            .iter()
            .find(|a| a.uid == uid)
            .cloned()
            .ok_or_else(|| "账号不存在".to_string())?;
        self.data.active_uid = uid.to_string();
        Ok(found)
    }

    pub fn remove(&mut self, uid: &str) {
        self.data.accounts.retain(|a| a.uid != uid);
        if self.data.active_uid == uid {
            self.data.active_uid = self
                .data
                .accounts
                .first()
                .map(|a| a.uid.clone())
                .unwrap_or_default();
        }
    }

    /// Applies the active account's cookies onto a client instance.
    pub fn apply_to(&self, client: &WebClient) {
        client.clear_cookies();
        if let Some(account) = self.active() {
            client.set_cookie(&account.cookie_string());
        }
    }
}
