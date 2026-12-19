//! HTTP client for the Weibo web (`weibo.com/ajax/*`) API surface.
//!
//! Why the web API instead of the original app's `api.weibo.cn/2/*`?
//! The original client signs every request with `cum`, which is produced by
//! `libwbutil.so` (ARM-only native code calling `WeiboApplication.calculateS`).
//! That cannot be shipped on iOS and cannot be re-run off-device, so the
//! reconstruction targets the official web endpoints. They expose the same
//! underlying data (statuses, comments, profiles, hot search) and authenticate
//! through the same account cookies captured by the in-app login WebView.

use std::sync::{Arc, Mutex};

use reqwest::header::{HeaderMap, HeaderValue, ACCEPT, ACCEPT_LANGUAGE, REFERER};
use serde_json::Value;

use super::cookies::CookieJar;

pub const DESKTOP_UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
     (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36";

pub const MOBILE_UA: &str = "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 \
     (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36";

pub const WEIBO_BASE: &str = "https://weibo.com";

#[derive(Debug, Clone)]
pub struct WebError {
    pub kind: WebErrorKind,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WebErrorKind {
    /// No usable cookie / the server rejected the session.
    Unauthenticated,
    /// Server side throttling or risk control.
    Blocked,
    /// Endpoint returned `ok: 0` or an `error` field.
    Api,
    /// Networking problem (DNS, TLS, timeout...).
    Network,
    /// Unexpected payload.
    Parse,
}

impl WebError {
    pub fn new(kind: WebErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    pub fn unauthenticated() -> Self {
        Self::new(
            WebErrorKind::Unauthenticated,
            "登录状态已失效，请重新登录",
        )
    }

    pub fn blocked() -> Self {
        Self::new(
            WebErrorKind::Blocked,
            "请求被微博风控拦截，请稍后重试或更换网络",
        )
    }

    pub fn parse(message: impl Into<String>) -> Self {
        Self::new(WebErrorKind::Parse, message)
    }

    pub fn network(err: impl std::fmt::Display) -> Self {
        Self::new(WebErrorKind::Network, format!("网络请求失败：{err}"))
    }

    pub fn api(message: impl Into<String>) -> Self {
        Self::new(WebErrorKind::Api, message)
    }
}

impl std::fmt::Display for WebError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for WebError {}

pub type WebResult<T> = Result<T, WebError>;

#[derive(Clone)]
pub struct WebClient {
    http: reqwest::Client,
    jar: Arc<Mutex<CookieJar>>,
    ua: String,
}

impl WebClient {
    pub fn new() -> Self {
        let http = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(20))
            .connect_timeout(std::time::Duration::from_secs(10))
            .gzip(true)
            .brotli(true)
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());

        Self {
            http,
            jar: Arc::new(Mutex::new(CookieJar::new())),
            ua: DESKTOP_UA.to_string(),
        }
    }

    pub fn set_cookie(&self, raw: &str) -> usize {
        match self.jar.lock() {
            Ok(mut jar) => jar.import(raw),
            Err(_) => 0,
        }
    }

    pub fn cookie_header(&self) -> String {
        self.jar
            .lock()
            .map(|jar| jar.header())
            .unwrap_or_default()
    }

    pub fn cookie_items(&self) -> Vec<(String, String)> {
        self.jar
            .lock()
            .map(|jar| jar.to_vec())
            .unwrap_or_default()
    }

    pub fn cookie_value(&self, key: &str) -> Option<String> {
        self.jar
            .lock()
            .ok()
            .and_then(|jar| jar.get(key).map(|s| s.to_string()))
    }

    pub fn has_session(&self) -> bool {
        self.jar
            .lock()
            .map(|jar| jar.get("SUB").is_some())
            .unwrap_or(false)
    }

    pub fn clear_cookies(&self) {
        if let Ok(mut jar) = self.jar.lock() {
            jar.clear();
        }
    }

    fn headers(&self, referer: &str) -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert(
            reqwest::header::USER_AGENT,
            HeaderValue::from_str(&self.ua).unwrap_or(HeaderValue::from_static("Mozilla/5.0")),
        );
        headers.insert(
            ACCEPT,
            HeaderValue::from_static(
                "application/json, text/plain, */*",
            ),
        );
        headers.insert(
            ACCEPT_LANGUAGE,
            HeaderValue::from_static("zh-CN,zh;q=0.9,en;q=0.8"),
        );
        headers.insert(REFERER, HeaderValue::from_str(referer).unwrap_or(HeaderValue::from_static("https://weibo.com/")));
        headers.insert("X-Requested-With", HeaderValue::from_static("XMLHttpRequest"));

        let cookie = self.cookie_header();
        if !cookie.is_empty() {
            if let Ok(value) = HeaderValue::from_str(&cookie) {
                headers.insert(reqwest::header::COOKIE, value);
            }
        }
        if let Some(xsrf) = self.cookie_value("XSRF-TOKEN") {
            if let Ok(value) = HeaderValue::from_str(&xsrf) {
                headers.insert("X-XSRF-TOKEN", value);
            }
        }
        headers
    }

    fn absorb(&self, headers: &HeaderMap) {
        if let Ok(mut jar) = self.jar.lock() {
            jar.absorb(headers);
        }
    }

    /// Raw GET that returns the body without JSON parsing (used for JSONP).
    pub async fn get_raw(&self, url: &str, referer: &str) -> WebResult<String> {
        let response = self
            .http
            .get(url)
            .headers(self.headers(referer))
            .send()
            .await
            .map_err(WebError::network)?;
        self.absorb(response.headers());
        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        response.text().await.map_err(WebError::network)
    }

    /// Browser-like HTML GET without `X-Requested-With: XMLHttpRequest` so
    /// endpoints like `https://weibo.com/` and `https://weibo.cn/` do not reply
    /// with JSON login redirects instead of HTML + `Set-Cookie`.
    pub async fn get_html(&self, url: &str, referer: &str) -> WebResult<String> {
        let mut headers = HeaderMap::new();
        headers.insert(
            reqwest::header::USER_AGENT,
            HeaderValue::from_str(&self.ua).unwrap_or(HeaderValue::from_static("Mozilla/5.0")),
        );
        headers.insert(
            ACCEPT,
            HeaderValue::from_static(
                "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ),
        );
        headers.insert(
            ACCEPT_LANGUAGE,
            HeaderValue::from_static("zh-CN,zh;q=0.9,en;q=0.8"),
        );
        headers.insert(
            REFERER,
            HeaderValue::from_str(referer).unwrap_or(HeaderValue::from_static("https://weibo.com/")),
        );
        let cookie = self.cookie_header();
        if !cookie.is_empty() {
            if let Ok(value) = HeaderValue::from_str(&cookie) {
                headers.insert(reqwest::header::COOKIE, value);
            }
        }
        let response = self
            .http
            .get(url)
            .headers(headers)
            .send()
            .await
            .map_err(WebError::network)?;
        self.absorb(response.headers());
        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        response.text().await.map_err(WebError::network)
    }

    /// Mobile-web JSON GET with Android Chrome User-Agent and `MWeibo-Pwa: 1`
    /// for `https://m.weibo.cn/*` endpoints.
    pub async fn get_mobile_json(&self, url: &str, referer: &str) -> WebResult<Value> {
        let mut headers = self.headers(referer);
        headers.insert(
            reqwest::header::USER_AGENT,
            HeaderValue::from_static(MOBILE_UA),
        );
        headers.insert("MWeibo-Pwa", HeaderValue::from_static("1"));
        let response = self
            .http
            .get(url)
            .headers(headers)
            .send()
            .await
            .map_err(WebError::network)?;
        self.absorb(response.headers());
        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        if status.as_u16() == 418 {
            return Err(WebError::blocked());
        }
        let text = response.text().await.map_err(WebError::network)?;
        Self::decode(&text, status.as_u16())
    }

    /// Raw form POST that returns the body without JSON parsing (used for JSONP).
    pub async fn post_form_raw(
        &self,
        url: &str,
        form: &[(String, String)],
        referer: &str,
    ) -> WebResult<String> {
        let response = self
            .http
            .post(url)
            .headers(self.headers(referer))
            .form(form)
            .send()
            .await
            .map_err(WebError::network)?;
        self.absorb(response.headers());
        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        response.text().await.map_err(WebError::network)
    }

    pub async fn get_json_raw(&self, url: &str, referer: &str) -> WebResult<String> {
        let response = self
            .http
            .get(url)
            .headers(self.headers(referer))
            .send()
            .await
            .map_err(WebError::network)?;

        self.absorb(response.headers());

        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        if status.as_u16() == 418 {
            return Err(WebError::blocked());
        }

        let text = response.text().await.map_err(WebError::network)?;
        Self::validate_raw(&text, status.as_u16())?;
        Ok(text)
    }

    pub async fn post_form_json_raw(
        &self,
        url: &str,
        form: &[(String, String)],
        referer: &str,
    ) -> WebResult<String> {
        let response = self
            .http
            .post(url)
            .headers(self.headers(referer))
            .form(form)
            .send()
            .await
            .map_err(WebError::network)?;

        self.absorb(response.headers());

        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        if status.as_u16() == 418 {
            return Err(WebError::blocked());
        }

        let text = response.text().await.map_err(WebError::network)?;
        Self::validate_raw(&text, status.as_u16())?;
        Ok(text)
    }

    pub async fn get(&self, url: &str, referer: &str) -> WebResult<Value> {
        let response = self
            .http
            .get(url)
            .headers(self.headers(referer))
            .send()
            .await
            .map_err(WebError::network)?;

        self.absorb(response.headers());

        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        if status.as_u16() == 418 {
            return Err(WebError::blocked());
        }

        let text = response.text().await.map_err(WebError::network)?;
        Self::decode(&text, status.as_u16())
    }

    pub async fn post_form(
        &self,
        url: &str,
        form: &[(String, String)],
        referer: &str,
    ) -> WebResult<Value> {
        let response = self
            .http
            .post(url)
            .headers(self.headers(referer))
            .form(form)
            .send()
            .await
            .map_err(WebError::network)?;

        self.absorb(response.headers());

        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }
        if status.as_u16() == 418 {
            return Err(WebError::blocked());
        }

        let text = response.text().await.map_err(WebError::network)?;
        Self::decode(&text, status.as_u16())
    }

    /// Multipart upload (used by `picupload.weibo.com`).
    ///
    /// The endpoint answers `{"code":"A00006"}`-style JSON on success and a
    /// plain `{"code":"..."}` on failure, so errors are surfaced verbatim.
    pub async fn post_multipart(
        &self,
        url: &str,
        form: reqwest::multipart::Form,
        referer: &str,
    ) -> WebResult<Value> {
        let response = self
            .http
            .post(url)
            .headers(self.headers(referer))
            .multipart(form)
            .send()
            .await
            .map_err(WebError::network)?;

        self.absorb(response.headers());

        let status = response.status();
        if status.as_u16() == 403 || status.as_u16() == 401 {
            return Err(WebError::unauthenticated());
        }

        let text = response.text().await.map_err(WebError::network)?;
        Self::decode(&text, status.as_u16())
    }

    /// Validates a JSON response envelope without constructing a full `serde_json::Value` DOM.
    /// Serde skips all uninspected fields with zero heap allocations.
    pub fn validate_raw(text: &str, status: u16) -> WebResult<()> {
        let trimmed = text.trim_start();
        if trimmed.starts_with('<') {
            return Err(if status == 403 {
                WebError::unauthenticated()
            } else {
                WebError::api(format!("微博返回了网页错误（HTTP {status}）"))
            });
        }

        #[derive(Default)]
        struct RawEnvelope {
            error: Option<String>,
            ok: Option<i64>,
            msg: Option<String>,
            message: Option<String>,
        }

        struct OptString(Option<String>);

        impl<'de> serde::Deserialize<'de> for OptString {
            fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
            where
                D: serde::Deserializer<'de>,
            {
                struct OptStringVisitor;
                impl<'de> serde::de::Visitor<'de> for OptStringVisitor {
                    type Value = OptString;
                    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                        f.write_str("any JSON value")
                    }
                    fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(OptString(Some(v.to_string())))
                    }
                    fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                        Ok(OptString(Some(v)))
                    }
                    fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                        Ok(OptString(None))
                    }
                    fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                        Ok(OptString(None))
                    }
                    fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                        Ok(OptString(None))
                    }
                    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                        Ok(OptString(None))
                    }
                    fn visit_none<E>(self) -> Result<Self::Value, E> {
                        Ok(OptString(None))
                    }
                    fn visit_unit<E>(self) -> Result<Self::Value, E> {
                        Ok(OptString(None))
                    }
                    fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
                    where
                        A: serde::de::SeqAccess<'de>,
                    {
                        while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                        Ok(OptString(None))
                    }
                    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
                    where
                        A: serde::de::MapAccess<'de>,
                    {
                        while map
                            .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                            .is_some()
                        {}
                        Ok(OptString(None))
                    }
                }
                deserializer.deserialize_any(OptStringVisitor)
            }
        }

        struct OptOkFlag(Option<i64>);

        impl<'de> serde::Deserialize<'de> for OptOkFlag {
            fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
            where
                D: serde::Deserializer<'de>,
            {
                struct OptOkVisitor;
                impl<'de> serde::de::Visitor<'de> for OptOkVisitor {
                    type Value = OptOkFlag;
                    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                        f.write_str("any JSON value")
                    }
                    fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                        Ok(OptOkFlag(Some(v)))
                    }
                    fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                        Ok(OptOkFlag(i64::try_from(v).ok()))
                    }
                    fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                        Ok(OptOkFlag(None))
                    }
                    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                        Ok(OptOkFlag(None))
                    }
                    fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                        Ok(OptOkFlag(None))
                    }
                    fn visit_none<E>(self) -> Result<Self::Value, E> {
                        Ok(OptOkFlag(None))
                    }
                    fn visit_unit<E>(self) -> Result<Self::Value, E> {
                        Ok(OptOkFlag(None))
                    }
                    fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
                    where
                        A: serde::de::SeqAccess<'de>,
                    {
                        while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                        Ok(OptOkFlag(None))
                    }
                    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
                    where
                        A: serde::de::MapAccess<'de>,
                    {
                        while map
                            .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                            .is_some()
                        {}
                        Ok(OptOkFlag(None))
                    }
                }
                deserializer.deserialize_any(OptOkVisitor)
            }
        }

        impl<'de> serde::Deserialize<'de> for RawEnvelope {
            fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
            where
                D: serde::Deserializer<'de>,
            {
                struct RawEnvelopeVisitor;
                impl<'de> serde::de::Visitor<'de> for RawEnvelopeVisitor {
                    type Value = RawEnvelope;
                    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                        f.write_str("any valid JSON value")
                    }
                    fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                        Ok(RawEnvelope::default())
                    }
                    fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                        Ok(RawEnvelope::default())
                    }
                    fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                        Ok(RawEnvelope::default())
                    }
                    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                        Ok(RawEnvelope::default())
                    }
                    fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                        Ok(RawEnvelope::default())
                    }
                    fn visit_none<E>(self) -> Result<Self::Value, E> {
                        Ok(RawEnvelope::default())
                    }
                    fn visit_unit<E>(self) -> Result<Self::Value, E> {
                        Ok(RawEnvelope::default())
                    }
                    fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
                    where
                        A: serde::de::SeqAccess<'de>,
                    {
                        while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                        Ok(RawEnvelope::default())
                    }
                    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
                    where
                        A: serde::de::MapAccess<'de>,
                    {
                        let mut env = RawEnvelope::default();
                        while let Some(key) = map.next_key::<std::borrow::Cow<'de, str>>()? {
                            match key.as_ref() {
                                "error" => env.error = map.next_value::<OptString>()?.0,
                                "ok" => env.ok = map.next_value::<OptOkFlag>()?.0,
                                "msg" => env.msg = map.next_value::<OptString>()?.0,
                                "message" => env.message = map.next_value::<OptString>()?.0,
                                _ => {
                                    let _ = map.next_value::<serde::de::IgnoredAny>()?;
                                }
                            }
                        }
                        Ok(env)
                    }
                }
                deserializer.deserialize_any(RawEnvelopeVisitor)
            }
        }

        let env: RawEnvelope = serde_json::from_str(text)
            .map_err(|e| WebError::parse(format!("响应解析失败：{e}")))?;

        if let Some(err) = env.error.as_deref() {
            if !err.is_empty() {
                return Err(WebError::api(format!("微博接口错误：{err}")));
            }
        }
        if let Some(ok_flag) = env.ok {
            if ok_flag == -100 {
                return Err(WebError::unauthenticated());
            }
            if ok_flag == 0 {
                let msg = env
                    .msg
                    .as_deref()
                    .or(env.message.as_deref())
                    .unwrap_or("请求失败");
                return Err(WebError::api(msg.to_string()));
            }
        }
        Ok(())
    }

    fn decode(text: &str, status: u16) -> WebResult<Value> {
        let trimmed = text.trim_start();
        if trimmed.starts_with('<') {
            // Weibo answers with an HTML error page for unauthorised requests.
            return Err(if status == 403 {
                WebError::unauthenticated()
            } else {
                WebError::api(format!("微博返回了网页错误（HTTP {status}）"))
            });
        }

        let value: Value = serde_json::from_str(text)
            .map_err(|e| WebError::parse(format!("响应解析失败：{e}")))?;

        if let Some(err) = value.get("error").and_then(|v| v.as_str()) {
            if !err.is_empty() {
                return Err(WebError::api(format!("微博接口错误：{err}")));
            }
        }

        if let Some(ok) = value.get("ok") {
            let ok_flag = ok.as_i64().unwrap_or(1);
            if ok_flag == -100 {
                return Err(WebError::unauthenticated());
            }
            if ok_flag == 0 {
                let msg = value
                    .get("msg")
                    .or_else(|| value.get("message"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("请求失败");
                return Err(WebError::api(msg.to_string()));
            }
        }

        Ok(value)
    }
}

impl Default for WebClient {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_validate_raw_envelope() {
        assert!(WebClient::validate_raw(r#"{"ok":1,"data":{"statuses":[1,2,3]}}"#, 200).is_ok());
        // dm_send returns `message` as a JSON object rather than a string.
        assert!(
            WebClient::validate_raw(r#"{"result":true,"message":{"id":123,"text":"hi"}}"#, 200)
                .is_ok()
        );
        // Top-level JSON arrays and numeric error fields must be accepted.
        assert!(WebClient::validate_raw(r#"[1, 2, {"a": "b"}]"#, 200).is_ok());
        assert!(WebClient::validate_raw(r#"{"error":0,"ok":1}"#, 200).is_ok());
        assert!(WebClient::validate_raw(r#"{"ok":0,"message":{"nested":true}}"#, 200).is_err());
        assert!(matches!(
            WebClient::validate_raw(r#"{"ok":-100,"msg":"login"}"#, 200),
            Err(e) if e.kind == WebErrorKind::Unauthenticated
        ));
        assert!(WebClient::validate_raw(r#"{"ok":0,"msg":"bad"}"#, 200).is_err());
        assert!(WebClient::validate_raw(r#"{"error":"boom"}"#, 200).is_err());
        assert!(WebClient::validate_raw("{invalid", 200).is_err());
        assert!(WebClient::validate_raw("<html>login</html>", 403).is_err());
    }
}
