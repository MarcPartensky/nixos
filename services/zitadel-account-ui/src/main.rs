//! Single-page account UI for ZITADEL (the login view of the instance).
//!
//! ZITADEL's hosted login (v1 and v2) is identifier-first: the username page
//! posts, then the password page shows up. This service replaces it with one
//! form (identifier + password) by using the ZITADEL v2 APIs directly:
//!
//!   GET  /login?authRequest=V2_...   -> renders the single form
//!   POST /login                      -> POST /v2/sessions (user + password
//!                                       checks in one call), then
//!                                       POST /v2/oidc/auth_requests/{id} with
//!                                       the session, then redirect to the
//!                                       callback URL ZITADEL returns.
//!
//!   GET  /logout[?post_logout_redirect=<https://…marcpartensky.com/…>]
//!                                    -> ends the ZITADEL session the cookie
//!                                       names, clears the cookie, then leaves
//!                                       for that address (an app's sign-out)
//!                                       or for the portal.
//!
//!   /password/reset, /password/forgot, /account
//!                                    -> recover or manage one's own access
//!                                       (see `account.rs`).
//!
//!   /social/start, /social/callback  -> sign in through Google, Discord... (see
//!                                       `social.rs`).
//!
//! Applications opt in one by one: ZITADEL app setting "Use new login UI" with
//! this service as custom base URL. Nothing instance-wide is switched.

use std::sync::Arc;

mod account;
mod social;

use axum::{
    extract::{Query, State},
    http::{header, HeaderMap, HeaderValue, StatusCode},
    response::{Html, IntoResponse, Response},
    routing::{get, post},
    Form, Json, Router,
};
use hmac::{Hmac, Mac};
use serde::Deserialize;
use serde_json::Value;
use sha2::Sha256;
use tracing::{error, info, warn};

type HmacSha256 = Hmac<Sha256>;

const COOKIE_NAME: &str = "zaccount_session";
const COOKIE_MAX_AGE: u64 = 30 * 24 * 3600;

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
struct Config {
    listen: String,
    #[serde(default)]
    public_url: String,
    zitadel: ZitadelConfig,
    #[serde(default)]
    brand: Brand,
    /// Default UI language: "en" unless the visitor's IP says otherwise.
    #[serde(default = "default_lang")]
    lang: String,
    /// Per-country overrides on the visitor IP: `{ FR: fr }` sends French
    /// visitors to French and leaves everybody else on `lang`.
    #[serde(default)]
    lang_by_country: std::collections::HashMap<String, String>,
    /// Where a visitor lands when opening this UI without an auth request (the
    /// portal). Empty = keep the informational page instead.
    #[serde(default = "default_home_url")]
    home_url: String,
    /// Country lookup: DB-IP lite (mmdb) read through `mmdblookup`.
    #[serde(default)]
    geoip: GeoIpConfig,
    /// Optional YAML file listing extra addresses per account
    /// (`aliases: { "old@gmail.com": "marc" }`). Re-read on every attempt, so
    /// the list can be edited live. Empty = only real ZITADEL identifiers work.
    #[serde(default)]
    aliases_file: String,
}

#[derive(Debug, Clone, Deserialize)]
struct GeoIpConfig {
    /// Path of the country database. Empty = no lookup, `lang` always wins.
    #[serde(default)]
    database: String,
    /// Binary reading the database (libmaxminddb's `mmdblookup`).
    #[serde(default = "default_geoip_lookup")]
    lookup: String,
}

impl Default for GeoIpConfig {
    fn default() -> Self {
        GeoIpConfig { database: String::new(), lookup: default_geoip_lookup() }
    }
}

fn default_geoip_lookup() -> String {
    "mmdblookup".to_string()
}

#[derive(Debug, Clone, Deserialize)]
struct ZitadelConfig {
    api: String,
    host_header: String,
    token_file: String,
    /// Organization whose login policy lists the providers, and where the
    /// accounts they bring are created. Empty = the instance's default.
    #[serde(default)]
    org_id: String,
}

#[derive(Debug, Clone, Deserialize)]
struct Brand {
    #[serde(default = "default_title")]
    title: String,
    #[serde(default)]
    subtitle: String,
    /// Title shown to French visitors (falls back to `title`).
    #[serde(default)]
    title_fr: String,
    /// Subtitle shown to French visitors (falls back to `subtitle`).
    #[serde(default)]
    subtitle_fr: String,
}

impl Default for Brand {
    fn default() -> Self {
        Brand {
            title: default_title(),
            title_fr: String::new(),
            subtitle: String::new(),
            subtitle_fr: String::new(),
        }
    }
}

fn default_title() -> String {
    "Marc's Infra".to_string()
}

fn default_home_url() -> String {
    "https://s.marcpartensky.com/homelab".to_string()
}

fn default_lang() -> String {
    "en".to_string()
}

impl Config {
    fn load(path: &str) -> anyhow_like::Result<Config> {
        let raw = std::fs::read_to_string(path)?;
        let mut cfg: Config = serde_yaml::from_str(&raw)?;
        // Environment overrides win over the YAML file (12-factor habit used by
        // every other service on this host).
        if let Ok(v) = std::env::var("ZACCOUNT_LISTEN") {
            cfg.listen = v;
        }
        if let Ok(v) = std::env::var("ZACCOUNT_API") {
            cfg.zitadel.api = v;
        }
        if let Ok(v) = std::env::var("ZACCOUNT_HOST_HEADER") {
            cfg.zitadel.host_header = v;
        }
        if let Ok(v) = std::env::var("ZACCOUNT_TOKEN_FILE") {
            cfg.zitadel.token_file = v;
        }
        if let Ok(v) = std::env::var("ZACCOUNT_PUBLIC_URL") {
            cfg.public_url = v;
        }
        if let Ok(v) = std::env::var("ZACCOUNT_LANG") {
            cfg.lang = v;
        }
        if let Ok(v) = std::env::var("ZACCOUNT_HOME_URL") {
            cfg.home_url = v;
        }
        if let Ok(v) = std::env::var("ZACCOUNT_ALIASES_FILE") {
            cfg.aliases_file = v;
        }
        Ok(cfg)
    }
}

/// Tiny error type so the service stays free of extra dependencies.
mod anyhow_like {
    pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
}

// ---------------------------------------------------------------------------
// Shared state
// ---------------------------------------------------------------------------

struct App {
    cfg: Config,
    http: reqwest::Client,
    /// Per-process key used to sign the CSRF token bound to an auth request.
    csrf_key: Vec<u8>,
    /// Country of a client IP, so the GeoIP database is read once per visitor.
    countries: std::sync::Mutex<std::collections::HashMap<String, (String, std::time::Instant)>>,
    /// Passkey ceremonies in flight, keyed by an opaque id handed to the page.
    /// The ZITADEL session token itself never leaves this process.
    pending: std::sync::Mutex<std::collections::HashMap<String, Pending>>,
    /// When a reset email last left for a user id, so the public "forgot
    /// password" form cannot be used to flood somebody's mailbox.
    resets: std::sync::Mutex<std::collections::HashMap<String, std::time::Instant>>,
    /// Sign-in through other providers: the list shown, and the trips under way.
    social: social::Social,
}

/// One passkey login in flight: the session ZITADEL created for the challenged
/// user, the auth request it answers, and when it stops being worth keeping.
struct Pending {
    session: Session,
    auth_request: String,
    expires: std::time::Instant,
}

const PENDING_TTL: std::time::Duration = std::time::Duration::from_secs(180);

impl App {
    fn token(&self) -> Option<String> {
        match std::fs::read_to_string(&self.cfg.zitadel.token_file) {
            Ok(s) => {
                let s = s.trim().to_string();
                if s.is_empty() {
                    None
                } else {
                    Some(s)
                }
            }
            Err(e) => {
                error!(file = %self.cfg.zitadel.token_file, error = %e, "cannot read login client token");
                None
            }
        }
    }

    fn csrf(&self, auth_request: &str) -> String {
        let mut mac = HmacSha256::new_from_slice(&self.csrf_key).expect("hmac accepts any key len");
        mac.update(auth_request.as_bytes());
        hex::encode(mac.finalize().into_bytes())[..32].to_string()
    }

    /// Relying-party id of the passkeys: this service's own host. A passkey is
    /// bound to that domain at registration, so registration has to happen here
    /// too — a credential enrolled on ZITADEL's own login host would never
    /// answer a challenge issued for this one.
    fn rp_domain(&self) -> String {
        self.cfg
            .public_url
            .trim_start_matches("https://")
            .trim_start_matches("http://")
            .split('/')
            .next()
            .unwrap_or_default()
            .split(':')
            .next()
            .unwrap_or_default()
            .to_string()
    }

    /// Hand the page an opaque id instead of a ZITADEL session token.
    fn stash(&self, session: Session, auth_request: String) -> String {
        let mut map = self.pending.lock().unwrap_or_else(|e| e.into_inner());
        let now = std::time::Instant::now();
        map.retain(|_, p| p.expires > now);
        let id = hex::encode(random_key());
        map.insert(
            id.clone(),
            Pending { session, auth_request, expires: now + PENDING_TTL },
        );
        id
    }

    fn unstash(&self, id: &str) -> Option<Pending> {
        let mut map = self.pending.lock().unwrap_or_else(|e| e.into_inner());
        let pending = map.remove(id);
        pending.filter(|p| p.expires > std::time::Instant::now())
    }
}

// ---------------------------------------------------------------------------
// ZITADEL API
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct ApiError {
    status: u16,
    message: String,
    error_id: String,
}

impl ApiError {
    fn is_credentials(&self) -> bool {
        // ZITADEL answers 400/401/404 for a wrong login name or password
        // ("Errors.User.NotFound", "Errors.User.Password.Invalid").
        self.status == 400
            || self.status == 401
            || self.status == 404
            || self.error_id.contains("Password")
            || self.error_id.contains("User.NotFound")
    }

    /// True when ZITADEL did not find the identifier at all, as opposed to a
    /// wrong password on a known account. Only this case is worth retrying with
    /// another address of the same person: retrying after a bad password would
    /// burn the per-user attempt counter for nothing.
    fn is_unknown_user(&self) -> bool {
        self.status == 404
            || self.error_id.starts_with("QUERY")
            || self.message.to_lowercase().contains("could not be found")
    }
}

#[derive(Debug, Deserialize)]
struct AuthRequest {
    #[serde(default)]
    client_id: String,
    #[serde(default)]
    redirect_uri: String,
}

impl AuthRequest {
    /// Readable one-line summary for the logs: which application is asking.
    fn summary(&self) -> String {
        format!("client={} redirect={}", self.client_id, self.redirect_uri)
    }
}

fn parse_api_error(status: u16, body: &str) -> ApiError {
    let v: Value = serde_json::from_str(body).unwrap_or(Value::Null);
    let message = v
        .get("message")
        .and_then(|m| m.as_str())
        .unwrap_or("unexpected answer from ZITADEL")
        .to_string();
    let error_id = v.get("details")
        .and_then(|d| d.get(0))
        .and_then(|d| d.get("id"))
        .and_then(|i| i.as_str())
        .unwrap_or("")
        .to_string();
    ApiError { status, message, error_id }
}

async fn get_auth_request(app: &App, id: &str) -> Result<AuthRequest, ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let url = format!("{}/v2/oidc/auth_requests/{}", app.cfg.zitadel.api, id);
    let res = app
        .http
        .get(url)
        .header(header::HOST, &app.cfg.zitadel.host_header)
        .bearer_auth(token)
        .send()
        .await
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "NETWORK".into() })?;
    let status = res.status().as_u16();
    let body = res.text().await.unwrap_or_default();
    if !(200..300).contains(&status) {
        return Err(parse_api_error(status, &body));
    }
    let v: Value = serde_json::from_str(&body)
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "PARSE".into() })?;
    let req = v.get("authRequest").cloned().unwrap_or(Value::Null);
    Ok(AuthRequest {
        client_id: req.get("clientId").and_then(|x| x.as_str()).unwrap_or("").to_string(),
        redirect_uri: req.get("redirectUri").and_then(|x| x.as_str()).unwrap_or("").to_string(),
    })
}

#[derive(Debug)]
struct Session {
    id: String,
    token: String,
}

// ---------------------------------------------------------------------------
// Identity resolution: one account, several addresses
// ---------------------------------------------------------------------------
//
// ZITADEL stores exactly ONE email per human user (`users14_humans.email`) and
// `/v2/sessions` only accepts identifiers it knows: the login name (a second
// address works only if it is literally the username). So the extra addresses
// are resolved HERE, at the login layer, in two steps:
//
//   1. `aliases.yml`  : explicit map, edited by hand, re-read on every attempt
//                       (no restart), e.g. `marc.old@gmail.com: marc`
//   2. e-mail lookup  : the account's own `email` field, searched through the
//                       management API. The hosted login v1 did that for us;
//                       the session API does not, so we do it here.
//
// Only an identifier ZITADEL does not know is retried: a rejected password
// stops the loop on purpose (per-user attempt counter).

/// aliases.yml: `aliases: { "<extra address>": "<login name>" }`.
#[derive(Debug, Default, Deserialize)]
struct AliasFile {
    #[serde(default)]
    aliases: std::collections::HashMap<String, String>,
}

/// Extra addresses configured for one identifier, compared case-insensitively.
fn alias_targets(app: &App, identifier: &str) -> Vec<String> {
    if app.cfg.aliases_file.is_empty() {
        return Vec::new();
    }
    let raw = match std::fs::read_to_string(&app.cfg.aliases_file) {
        Ok(r) => r,
        Err(e) => {
            warn!(file = %app.cfg.aliases_file, error = %e, "alias file unreadable");
            return Vec::new();
        }
    };
    let parsed: AliasFile = match serde_yaml::from_str(&raw) {
        Ok(p) => p,
        Err(e) => {
            warn!(file = %app.cfg.aliases_file, error = %e, "alias file invalid, ignored");
            return Vec::new();
        }
    };
    let wanted = identifier.trim().to_lowercase();
    parsed
        .aliases
        .into_iter()
        .filter(|(k, _)| k.trim().to_lowercase() == wanted)
        .map(|(_, v)| v.trim().to_string())
        .filter(|v| !v.is_empty())
        .collect()
}

/// The login name attached to an address stored in the account's `email` field.
async fn login_name_by_email(app: &App, address: &str) -> Option<String> {
    let token = app.token()?;
    let url = format!("{}/management/v1/users/_search", app.cfg.zitadel.api);
    let body = serde_json::json!({
        "limit": 10,
        "queries": [{
            "emailQuery": { "emailAddress": address.trim(), "method": "TEXT_QUERY_METHOD_EQUALS" }
        }]
    });
    let res = app
        .http
        .post(url)
        .header(header::HOST, &app.cfg.zitadel.host_header)
        .bearer_auth(token)
        .json(&body)
        .send()
        .await
        .ok()?;
    if !res.status().is_success() {
        warn!(status = %res.status(), "email lookup refused by the API");
        return None;
    }
    let v: Value = res.json().await.ok()?;
    let first = v.get("result")?.get(0)?;
    first
        .get("preferredLoginName")
        .and_then(|x| x.as_str())
        .or_else(|| first.get("userName").and_then(|x| x.as_str()))
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// Every identifier worth trying for what the user typed, most direct first.
async fn identifier_candidates(app: &App, typed: &str) -> Vec<String> {
    let mut raw = vec![typed.trim().to_string()];
    raw.extend(alias_targets(app, typed));
    if typed.contains('@') {
        if let Some(login) = login_name_by_email(app, typed).await {
            raw.push(login);
        }
    }
    let mut out: Vec<String> = Vec::new();
    for candidate in raw {
        let candidate = candidate.trim().to_string();
        if candidate.is_empty() || out.iter().any(|e| e.eq_ignore_ascii_case(&candidate)) {
            continue;
        }
        out.push(candidate);
    }
    out
}

/// Tries each candidate with the SAME password. Stops on the first success and
/// on any answer that is not "unknown user" (wrong password = final).
async fn authenticate(app: &App, typed: &str, password: &str) -> Result<Session, ApiError> {
    let candidates = identifier_candidates(app, typed).await;
    let mut last: Option<ApiError> = None;
    for candidate in candidates {
        match create_session(app, &candidate, password).await {
            Ok(session) => {
                if !candidate.eq_ignore_ascii_case(typed.trim()) {
                    info!(typed = %typed, resolved = %candidate, "extra address resolved");
                }
                return Ok(session);
            }
            Err(e) => {
                let retry = e.is_unknown_user();
                last = Some(e);
                if !retry {
                    break;
                }
            }
        }
    }
    Err(last.unwrap_or(ApiError {
        status: 404,
        message: "no identifier resolved".into(),
        error_id: "RESOLVE".into(),
    }))
}

async fn create_session(app: &App, login_name: &str, password: &str) -> Result<Session, ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let url = format!("{}/v2/sessions", app.cfg.zitadel.api);
    // Both checks in a single call: that is what removes the second page.
    let body = serde_json::json!({
        "checks": {
            "user": { "loginName": login_name },
            "password": { "password": password }
        }
    });
    let res = app
        .http
        .post(url)
        .header(header::HOST, &app.cfg.zitadel.host_header)
        .bearer_auth(token)
        .json(&body)
        .send()
        .await
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "NETWORK".into() })?;
    let status = res.status().as_u16();
    let text = res.text().await.unwrap_or_default();
    if !(200..300).contains(&status) {
        return Err(parse_api_error(status, &text));
    }
    let v: Value = serde_json::from_str(&text)
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "PARSE".into() })?;
    let id = v.get("sessionId").and_then(|x| x.as_str()).unwrap_or("").to_string();
    let tok = v.get("sessionToken").and_then(|x| x.as_str()).unwrap_or("").to_string();
    if id.is_empty() || tok.is_empty() {
        return Err(ApiError { status: 502, message: "session without token".into(), error_id: "PARSE".into() });
    }
    Ok(Session { id, token: tok })
}

async fn finalize(app: &App, auth_request: &str, session: &Session) -> Result<String, ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let url = format!("{}/v2/oidc/auth_requests/{}", app.cfg.zitadel.api, auth_request);
    let body = serde_json::json!({
        "session": { "sessionId": session.id, "sessionToken": session.token }
    });
    let res = app
        .http
        .post(url)
        .header(header::HOST, &app.cfg.zitadel.host_header)
        .bearer_auth(token)
        .json(&body)
        .send()
        .await
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "NETWORK".into() })?;
    let status = res.status().as_u16();
    let text = res.text().await.unwrap_or_default();
    if !(200..300).contains(&status) {
        return Err(parse_api_error(status, &text));
    }
    let v: Value = serde_json::from_str(&text)
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "PARSE".into() })?;
    v.get("callbackUrl")
        .and_then(|x| x.as_str())
        .map(|s| s.to_string())
        .ok_or(ApiError { status: 502, message: "no callbackUrl".into(), error_id: "PARSE".into() })
}

// ---------------------------------------------------------------------------
// Passkeys (WebAuthN)
// ---------------------------------------------------------------------------
//
// The cryptographic verification stays in ZITADEL: this service only relays the
// browser's assertion. Registration runs HERE (not on ZITADEL's own login host)
// because a credential is bound to the relying-party domain it was created for,
// and login challenges are issued for `public_url`'s host.

/// POST /v2/sessions with a user check and a WebAuthN challenge: the response
/// carries the credential request options the browser has to answer.
async fn create_passkey_session(app: &App, login_name: &str) -> Result<(Session, Value), ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let body = serde_json::json!({
        "checks": { "user": { "loginName": login_name } },
        "challenges": { "webAuthN": {
            "domain": app.rp_domain(),
            "userVerificationRequirement": "USER_VERIFICATION_REQUIREMENT_REQUIRED"
        }}
    });
    let v = api_json(
        app,
        reqwest::Method::POST,
        &format!("{}/v2/sessions", app.cfg.zitadel.api),
        Some((&token, body)),
    )
    .await?;
    let session = session_from(&v)?;
    let options = v
        .pointer("/challenges/webAuthN/publicKeyCredentialRequestOptions")
        .cloned()
        .unwrap_or(Value::Null);
    Ok((session, options))
}

/// PATCH /v2/sessions/{id} with the assertion: on success ZITADEL rotates the
/// session token, so the caller gets the new one back.
async fn check_passkey(app: &App, session: &Session, credential: &Value) -> Result<Session, ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let body = serde_json::json!({
        "checks": { "webAuthN": { "credentialAssertionData": credential } }
    });
    let v = api_json(
        app,
        reqwest::Method::PATCH,
        &format!("{}/v2/sessions/{}", app.cfg.zitadel.api, session.id),
        Some((&token, body)),
    )
    .await?;
    Ok(Session {
        id: session.id.clone(),
        token: v
            .get("sessionToken")
            .and_then(|x| x.as_str())
            .unwrap_or(&session.token)
            .to_string(),
    })
}

/// Best effort: a challenged session nobody answers has no business living on.
async fn delete_session(app: &App, session: &Session) {
    if let Some(token) = app.token() {
        let body = serde_json::json!({ "sessionToken": session.token });
        let _ = app
            .http
            .delete(format!("{}/v2/sessions/{}", app.cfg.zitadel.api, session.id))
            .header(header::HOST, &app.cfg.zitadel.host_header)
            .bearer_auth(token)
            .json(&body)
            .send()
            .await;
    }
}

async fn begin_passkey_registration(
    app: &App,
    user_id: &str,
    code_id: &str,
    code: &str,
) -> Result<(String, Value), ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let body = serde_json::json!({
        "code": { "id": code_id, "code": code },
        "domain": app.rp_domain()
    });
    let v = api_json(
        app,
        reqwest::Method::POST,
        &format!("{}/v2/users/{}/passkeys", app.cfg.zitadel.api, user_id),
        Some((&token, body)),
    )
    .await?;
    let id = v
        .get("passkeyId")
        .and_then(|x| x.as_str())
        .unwrap_or_default()
        .to_string();
    let options = v
        .get("publicKeyCredentialCreationOptions")
        .cloned()
        .unwrap_or(Value::Null);
    if id.is_empty() || options.is_null() {
        return Err(ApiError { status: 502, message: "no passkey options".into(), error_id: "PARSE".into() });
    }
    Ok((id, options))
}

async fn finish_passkey_registration(
    app: &App,
    user_id: &str,
    passkey_id: &str,
    name: &str,
    credential: &Value,
) -> Result<(), ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let body = serde_json::json!({
        "publicKeyCredential": credential,
        "passkeyName": name
    });
    api_json(
        app,
        reqwest::Method::POST,
        &format!("{}/v2/users/{}/passkeys/{}", app.cfg.zitadel.api, user_id, passkey_id),
        Some((&token, body)),
    )
    .await?;
    Ok(())
}

/// A one-time registration code for a signed-in user, returned to this
/// process only: it is the proof `RegisterPasskey` asks for when the caller
/// is not the user. Minting it server-side from the session identity is what
/// lets a signed-in browser register a new passkey without an email round
/// trip — and without the code ever reaching the page.
async fn create_passkey_registration_code(app: &App, user_id: &str) -> Result<(String, String), ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let v = api_json(
        app,
        reqwest::Method::POST,
        &format!("{}/v2/users/{}/passkeys/registration_link", app.cfg.zitadel.api, user_id),
        Some((&token, serde_json::json!({ "returnCode": {} }))),
    )
    .await?;
    let code_id = v.pointer("/code/id").and_then(|x| x.as_str()).unwrap_or_default().to_string();
    let code = v.pointer("/code/code").and_then(|x| x.as_str()).unwrap_or_default().to_string();
    if code_id.is_empty() || code.is_empty() {
        return Err(ApiError { status: 502, message: "no registration code".into(), error_id: "PARSE".into() });
    }
    Ok((code_id, code))
}

/// Every passkey enrolled for a user, normalized to `{id, name, state}`.
/// ZITADEL allows several passkeys per user; there is no cap to enforce here.
async fn list_passkeys(app: &App, user_id: &str) -> Result<Vec<Value>, ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    let v = api_json(
        app,
        reqwest::Method::POST,
        &format!("{}/v2/users/{}/passkeys/_search", app.cfg.zitadel.api, user_id),
        Some((&token, serde_json::json!({}))),
    )
    .await?;
    let rows = v.get("result").and_then(|x| x.as_array()).cloned().unwrap_or_default();
    Ok(rows
        .iter()
        .map(|row| {
            serde_json::json!({
                "id": row.get("id").and_then(|x| x.as_str()).unwrap_or_default(),
                "name": row.get("name").and_then(|x| x.as_str()).unwrap_or_default(),
                "state": row.get("state").and_then(|x| x.as_str()).unwrap_or_default(),
            })
        })
        .filter(|row| !row["id"].as_str().unwrap_or_default().is_empty())
        .collect())
}

async fn remove_passkey(app: &App, user_id: &str, passkey_id: &str) -> Result<(), ApiError> {
    api_json(
        app,
        reqwest::Method::DELETE,
        &format!("{}/v2/users/{}/passkeys/{}", app.cfg.zitadel.api, user_id, passkey_id),
        None,
    )
    .await?;
    Ok(())
}

/// One JSON call to ZITADEL with the instance Host header and the login client
/// token; any non-2xx becomes an `ApiError` carrying ZITADEL's own message.
async fn api_json(
    app: &App,
    method: reqwest::Method,
    url: &str,
    body: Option<(&String, Value)>,
) -> Result<Value, ApiError> {
    let mut req = app
        .http
        .request(method, url)
        .header(header::HOST, &app.cfg.zitadel.host_header);
    if let Some((token, body)) = body {
        req = req.bearer_auth(token).json(&body);
    } else if let Some(token) = app.token() {
        // Bodyless calls (passkey removal) authenticate with the same PAT.
        req = req.bearer_auth(token);
    }
    let res = req
        .send()
        .await
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "NETWORK".into() })?;
    let status = res.status().as_u16();
    let text = res.text().await.unwrap_or_default();
    if !(200..300).contains(&status) {
        return Err(parse_api_error(status, &text));
    }
    if text.trim().is_empty() {
        return Ok(Value::Null);
    }
    serde_json::from_str(&text)
        .map_err(|e| ApiError { status: 502, message: e.to_string(), error_id: "PARSE".into() })
}

fn session_from(v: &Value) -> Result<Session, ApiError> {
    let id = v.get("sessionId").and_then(|x| x.as_str()).unwrap_or_default().to_string();
    let token = v.get("sessionToken").and_then(|x| x.as_str()).unwrap_or_default().to_string();
    if id.is_empty() || token.is_empty() {
        return Err(ApiError { status: 502, message: "session without token".into(), error_id: "PARSE".into() });
    }
    Ok(Session { id, token })
}

// ---------------------------------------------------------------------------
// HTTP handlers
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
struct LoginQuery {
    #[serde(rename = "authRequest")]
    auth_request: Option<String>,
    /// Where `/logout` returns the browser: an absolute https URL on this
    /// instance's domain, dropped if it is anything else (see `logout_target`).
    #[serde(rename = "post_logout_redirect")]
    post_logout_redirect: Option<String>,
}

#[derive(Debug, Deserialize)]
struct LoginForm {
    #[serde(rename = "authRequest")]
    auth_request: String,
    csrf: String,
    login_name: String,
    password: String,
}

fn normalize_lang(s: &str) -> &'static str {
    if s.eq_ignore_ascii_case("fr") { "fr" } else { "en" }
}

/// Real client address: the service listens on loopback behind the proxy, so
/// the socket peer is always 127.0.0.1 and only the forwarded headers help.
fn client_ip(headers: &HeaderMap) -> Option<String> {
    for name in ["x-forwarded-for", "x-real-ip", "x-client-ip"] {
        if let Some(raw) = headers.get(name).and_then(|v| v.to_str().ok()) {
            if let Some(first) = raw.split(',').next() {
                let ip = first.trim();
                if !ip.is_empty() && ip.parse::<std::net::IpAddr>().is_ok() {
                    return Some(ip.to_string());
                }
            }
        }
    }
    None
}

/// `mmdblookup --file db --ip ip country iso_code` prints `"FR" <utf8_string>`.
fn country_by_ip(lookup: &str, database: &str, ip: &str) -> Option<String> {
    if database.is_empty() {
        return None;
    }
    let out = std::process::Command::new(lookup)
        .args(["--file", database, "--ip", ip, "country", "iso_code"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let code = text.split('"').nth(1)?.trim().to_uppercase();
    if code.len() == 2 { Some(code) } else { None }
}

/// Country of the visitor: CDN header when present, then the local database,
/// cached per IP (one hour) so a page view costs at most one lookup.
async fn country_of(app: &Arc<App>, headers: &HeaderMap) -> Option<String> {
    for name in ["cf-ipcountry", "x-vercel-ip-country", "x-country-code"] {
        if let Some(v) = headers.get(name).and_then(|v| v.to_str().ok()) {
            let c = v.trim().to_uppercase();
            if c.len() == 2 && c != "XX" {
                return Some(c);
            }
        }
    }
    let ip = client_ip(headers)?;
    if let Ok(cache) = app.countries.lock() {
        if let Some((country, at)) = cache.get(&ip) {
            if at.elapsed() < std::time::Duration::from_secs(3600) {
                return Some(country.clone());
            }
        }
    }
    let lookup = app.cfg.geoip.lookup.clone();
    let database = app.cfg.geoip.database.clone();
    let ip_query = ip.clone();
    let country = tokio::task::spawn_blocking(move || country_by_ip(&lookup, &database, &ip_query))
        .await
        .ok()
        .flatten()?;
    if let Ok(mut cache) = app.countries.lock() {
        cache.insert(ip, (country.clone(), std::time::Instant::now()));
    }
    Some(country)
}

/// English by default; a visitor from an overridden country gets that language.
async fn lang_for(app: &Arc<App>, headers: &HeaderMap) -> &'static str {
    if let Some(country) = country_of(app, headers).await {
        if let Some(code) = app.cfg.lang_by_country.get(&country) {
            return normalize_lang(code);
        }
    }
    normalize_lang(&app.cfg.lang)
}

fn cookie_value(headers: &HeaderMap, name: &str) -> Option<String> {
    let raw = headers.get(header::COOKIE)?.to_str().ok()?;
    for part in raw.split(';') {
        let part = part.trim();
        if let Some(rest) = part.strip_prefix(name) {
            if let Some(v) = rest.strip_prefix('=') {
                return Some(v.to_string());
            }
        }
    }
    None
}

fn split_session_cookie(v: &str) -> Option<Session> {
    let (id, tok) = v.split_once('|')?;
    if id.is_empty() || tok.is_empty() {
        return None;
    }
    Some(Session { id: id.to_string(), token: tok.to_string() })
}

async fn healthz() -> &'static str {
    "ok"
}

/// The app icon: favicon and the mark at the top of the card. Copied verbatim
/// from capi's `web/dist/icon.svg`, so the login page and the app that sends
/// people here carry the same mark.
async fn icon() -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "image/svg+xml"),
            (header::CACHE_CONTROL, "public, max-age=86400"),
        ],
        include_bytes!("icon.svg"),
    )
}

/// `GET /.well-known/assetlinks.json`: the Digital Asset Links statement that
/// binds the capi Android app (`com.marcpartensky.capi`, signed by the
/// long-lived capi key) to this domain. Android checks it before the app's
/// WebView may create or use a passkey for this relying party in-app; without
/// it the WebView has no `PublicKeyCredential` and the enrollment can only
/// happen in a real browser.
async fn assetlinks() -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "public, max-age=3600"),
        ],
        r#"[{"relation":["delegate_permission/common.handle_all_urls"],"target":{"namespace":"android_app","package_name":"com.marcpartensky.capi","sha256_cert_fingerprints":["A1:34:D1:B1:60:1C:B0:EA:A4:48:74:32:36:D2:E5:84:71:B4:85:EB:3B:DB:74:CF:AD:54:8B:08:3E:97:0C:E2"]}}]"#,
    )
}

/// `GET /whoami`: the login name behind this browser's SSO cookie, so an app of
/// the infra can greet the person instead of the device.
///
/// It answers `{"login":""}` — never an error, never a 4xx — when there is no
/// session: a greeting must not cost a page, and a caller cannot tell an expired
/// cookie from a fresh browser anyway. Only the caller's own session is read,
/// there is no lookup by name in the URL.
///
/// CORS: the call comes from another subdomain of the same site, so the cookie
/// travels (SameSite=Lax compares registrable domains) while the response is
/// cross-origin and needs its own headers. The front asks with `credentials`, so
/// the origin is echoed rather than a wildcard.
async fn whoami(State(app): State<Arc<App>>, headers: HeaderMap) -> Response {
    let login = match cookie_value(&headers, COOKIE_NAME).and_then(|c| split_session_cookie(&c)) {
        Some(session) => session_login_name(&app, &session).await.unwrap_or_default(),
        None => {
            warn!(cookie = ?headers.get(header::COOKIE), "whoami without a session");
            String::new()
        }
    };
    let mut res = Json(serde_json::json!({ "login": login })).into_response();
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    if let Some(origin) = origin.filter(|o| allowed_origin(o)) {
        if let Ok(value) = HeaderValue::from_str(origin) {
            let h = res.headers_mut();
            h.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, value);
            h.insert(
                header::ACCESS_CONTROL_ALLOW_CREDENTIALS,
                HeaderValue::from_static("true"),
            );
            h.insert(header::VARY, HeaderValue::from_static("Origin"));
        }
    }
    res
}

/// CORS headers for the cross-subdomain JSON answers (`/whoami`,
/// `/passkeys/list`): the origin is echoed only for a door of this infra,
/// never a wildcard, because the call carries credentials.
fn cors_json(headers: &HeaderMap, value: Value) -> Response {
    let mut res = Json(value).into_response();
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    if let Some(origin) = origin.filter(|o| allowed_origin(o)) {
        if let Ok(value) = HeaderValue::from_str(origin) {
            let h = res.headers_mut();
            h.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, value);
            h.insert(
                header::ACCESS_CONTROL_ALLOW_CREDENTIALS,
                HeaderValue::from_static("true"),
            );
            h.insert(header::VARY, HeaderValue::from_static("Origin"));
        }
    }
    res
}

/// Any door of marc's infra, plus a loopback port for the render tests. A
/// third-party site gets no CORS header, and its request would carry no cookie
/// anyway (SameSite=Lax).
fn allowed_origin(origin: &str) -> bool {
    let host = origin
        .trim_start_matches("https://")
        .trim_start_matches("http://");
    let host = host.split([':', '/']).next().unwrap_or_default();
    host == "marcpartensky.com"
        || host.ends_with(".marcpartensky.com")
        || host == "localhost"
        || host == "127.0.0.1"
}

/// The signed-in account behind a stored session: who ZITADEL verified, in
/// the session's own factors. The user id is what the passkey management
/// endpoints need; a page never supplies it, it is read off the cookie here.
struct SessionIdentity {
    user_id: String,
    login: String,
    display: String,
}

fn cookie_session(headers: &HeaderMap) -> Option<Session> {
    cookie_value(headers, COOKIE_NAME).and_then(|c| split_session_cookie(&c))
}

async fn session_identity(app: &App, session: &Session) -> Option<SessionIdentity> {
    let token = match app.token() {
        Some(token) => token,
        None => {
            warn!("session identity has no login client token");
            return None;
        }
    };
    let url = format!("{}/v2/sessions/{}", app.cfg.zitadel.api, session.id);
    let res = match app
        .http
        .get(url)
        .header(header::HOST, &app.cfg.zitadel.host_header)
        // Two credentials, not one: the service user's PAT authorizes the call,
        // the session token proves whose session is being read.
        .bearer_auth(token)
        .header("x-zitadel-session-token", &session.token)
        .send()
        .await
    {
        Ok(res) => res,
        Err(e) => {
            warn!(error = %e, "session identity cannot reach the session API");
            return None;
        }
    };
    let status = res.status();
    let text = res.text().await.unwrap_or_default();
    if !status.is_success() {
        warn!(%status, body = %text, "session identity read refused");
        return None;
    }
    let v: Value = match serde_json::from_str(&text) {
        Ok(v) => v,
        Err(e) => {
            warn!(error = %e, body = %text, "session identity body is not JSON");
            return None;
        }
    };
    let user = v.pointer("/session/factors/user")?;
    let identity = SessionIdentity {
        user_id: user.get("id").and_then(|x| x.as_str()).unwrap_or_default().to_string(),
        login: user.get("loginName").and_then(|x| x.as_str()).unwrap_or_default().to_string(),
        display: user.get("displayName").and_then(|x| x.as_str()).unwrap_or_default().to_string(),
    };
    if identity.user_id.is_empty() || identity.login.is_empty() {
        warn!(body = %text, "session has no verified user");
        return None;
    }
    Some(identity)
}

/// The account behind a stored session: `loginName` from the session's own
/// factors. The login client may read the sessions it created, which is exactly
/// what this needs.
async fn session_login_name(app: &App, session: &Session) -> Option<String> {
    session_identity(app, session).await.map(|identity| identity.login)
}

/// Landing page when no auth request is given.
async fn root_page(app: &Arc<App>, headers: &HeaderMap) -> Html<String> {
    let l = lang_for(app, headers).await;
    Html(view::page(
        l,
        &app.cfg.brand,
        None,
        None,
        Some(view::Message::Info(view::welcome(l))),
        "",
    ))
}

async fn root(State(app): State<Arc<App>>, headers: HeaderMap) -> Response {
    // Somebody opened the login domain directly: send them to the portal, which
    // starts the OIDC flow and lands on the form. A dead-end "this is the sign-in
    // screen" card is useless, and with a valid cookie the portal logs them in
    // silently.
    if !app.cfg.home_url.is_empty() {
        return redirect(&app.cfg.home_url);
    }
    root_page(&app, &headers).await.into_response()
}

async fn get_login(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Query(q): Query<LoginQuery>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    let Some(ar) = q.auth_request.filter(|s| !s.is_empty()) else {
        if !app.cfg.home_url.is_empty() {
            return redirect(&app.cfg.home_url);
        }
        return root_page(&app, &headers).await.into_response();
    };
    // Validate the request early: an expired auth request must not look like a
    // wrong password.
    match get_auth_request(&app, &ar).await {
        Ok(req) => info!(auth_request = %ar, app = %req.summary(), "auth request opened"),
        Err(e) if e.status == 404 => {
            return Html(view::page(
                l,
                &app.cfg.brand,
                None,
                None,
                Some(view::Message::Error(view::expired(l))),
                "",
            ))
            .into_response();
        }
        Err(e) => warn!(status = e.status, message = %e.message, "cannot read auth request"),
    }

    // Silent SSO: if this browser already went through this UI, reuse the
    // ZITADEL session instead of asking again.
    if let Some(cookie) = cookie_value(&headers, COOKIE_NAME) {
        if let Some(session) = split_session_cookie(&cookie) {
            match finalize(&app, &ar, &session).await {
                Ok(callback) => {
                    info!(client = %"sso", "login completed with existing session");
                    return redirect(&callback);
                }
                Err(e) => warn!(status = e.status, id = %e.error_id, "stored session rejected, showing the form"),
            }
        }
    }

    let csrf = app.csrf(&ar);
    social::refresh(&app).await;
    let social = social::strip(&app, l, &ar, &csrf);
    Html(view::page(
        l,
        &app.cfg.brand,
        Some(&ar),
        Some(&csrf),
        None,
        &social,
    ))
    .into_response()
}

async fn post_login(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<LoginForm>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    let expected = app.csrf(&form.auth_request);
    if form.csrf != expected {
        return render_error(&app, l, Some(&form.auth_request), view::Message::Error(view::expired(l)));
    }
    let login_name = form.login_name.trim();
    if login_name.is_empty() || form.password.is_empty() {
        return render_error(&app, l, Some(&form.auth_request), view::Message::Error(view::missing(l)));
    }

    let session = match authenticate(&app, login_name, &form.password).await {
        Ok(s) => s,
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "session check refused");
            let msg = if e.is_credentials() {
                view::Message::Error(view::bad_credentials(l))
            } else {
                view::Message::Error(view::unavailable(l))
            };
            return render_error(&app, l, Some(&form.auth_request), msg);
        }
    };

    match finalize(&app, &form.auth_request, &session).await {
        Ok(callback) => {
            info!("login completed");
            let mut res = redirect(&callback);
            // Remember the ZITADEL session so the next application does not ask
            // for a password again (this is the SSO the hosted UI would give).
            set_session_cookie(&mut res, &session);
            res
        }
        Err(e) => {
            error!(status = e.status, id = %e.error_id, message = %e.message, "finalize failed");
            let msg = if e.error_id == "AUTH-AWfge" {
                view::Message::Error(view::not_login_client(l))
            } else if e.status == 404 {
                view::Message::Error(view::expired(l))
            } else {
                view::Message::Error(view::unavailable(l))
            };
            render_error(&app, l, Some(&form.auth_request), msg)
        }
    }
}

fn set_session_cookie(res: &mut Response, session: &Session) {
    let cookie = format!(
        "{}={}|{}; Path=/; Max-Age={}; HttpOnly; Secure; SameSite=Lax",
        COOKIE_NAME, session.id, session.token, COOKIE_MAX_AGE
    );
    if let Ok(v) = HeaderValue::from_str(&cookie) {
        res.headers_mut().append(header::SET_COOKIE, v);
    }
}

// ---------------------------------------------------------------------------
// Passkey handlers (called by the page's JavaScript, JSON in / JSON out)
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PasskeyBeginForm {
    auth_request: String,
    csrf: String,
    login_name: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PasskeyFinishForm {
    pending: String,
    credential: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterQuery {
    /// `userID` is what ZITADEL's own UI calls it; accept both spellings.
    #[serde(alias = "userID")]
    user_id: Option<String>,
    #[serde(alias = "codeID")]
    code_id: Option<String>,
    code: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterBeginForm {
    user_id: String,
    code_id: String,
    code: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterFinishForm {
    user_id: String,
    passkey_id: String,
    name: String,
    credential: String,
}

async fn passkey_begin(
    State(app): State<Arc<App>>,
    Form(form): Form<PasskeyBeginForm>,
) -> Response {
    if form.csrf != app.csrf(&form.auth_request) {
        return Json(serde_json::json!({ "status": "expired" })).into_response();
    }
    let typed = form.login_name.trim();
    if typed.is_empty() {
        return Json(serde_json::json!({ "status": "missing" })).into_response();
    }

    // Same identifier resolution as the password path: a passkey belongs to the
    // account, so every address of that account has to reach the challenge.
    for candidate in identifier_candidates(&app, typed).await {
        match create_passkey_session(&app, &candidate).await {
            Ok((session, options)) => {
                if options.is_null() || options.as_object().map(|o| o.is_empty()).unwrap_or(true) {
                    delete_session(&app, &session).await;
                    info!(user = %candidate, "passkey: no credential enrolled");
                    return Json(serde_json::json!({ "status": "no_passkey" })).into_response();
                }
                info!(user = %candidate, "passkey: challenge issued");
                let id = app.stash(session, form.auth_request.clone());
                return Json(serde_json::json!({
                    "status": "ok",
                    "id": id,
                    "options": options,
                }))
                .into_response();
            }
            Err(e) if e.is_unknown_user() => continue,
            Err(e) => {
                // No passkey enrolled answers WEBAU-* (500): that is a fallback
                // to the password form, not an incident.
                warn!(status = e.status, id = %e.error_id, message = %e.message, "passkey: no challenge");
                return Json(serde_json::json!({ "status": "no_passkey" })).into_response();
            }
        }
    }
    Json(serde_json::json!({ "status": "no_passkey" })).into_response()
}

async fn passkey_finish(
    State(app): State<Arc<App>>,
    Form(form): Form<PasskeyFinishForm>,
) -> Response {
    let Some(pending) = app.unstash(&form.pending) else {
        return Json(serde_json::json!({ "status": "expired" })).into_response();
    };
    let credential: Value = match serde_json::from_str(&form.credential) {
        Ok(v) => v,
        Err(e) => {
            warn!(error = %e, "passkey: unreadable assertion");
            return Json(serde_json::json!({ "status": "refused" })).into_response();
        }
    };
    let session = match check_passkey(&app, &pending.session, &credential).await {
        Ok(s) => s,
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "passkey refused");
            return Json(serde_json::json!({ "status": "refused" })).into_response();
        }
    };
    match finalize(&app, &pending.auth_request, &session).await {
        Ok(callback) => {
            info!("login completed with a passkey");
            let mut res = Json(serde_json::json!({ "status": "ok", "url": callback })).into_response();
            set_session_cookie(&mut res, &session);
            res
        }
        Err(e) => {
            error!(status = e.status, id = %e.error_id, message = %e.message, "passkey finalize failed");
            let status = if e.error_id == "AUTH-AWfge" { "forbidden" } else { "refused" };
            Json(serde_json::json!({ "status": status })).into_response()
        }
    }
}

async fn register_page(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Query(q): Query<RegisterQuery>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    let (Some(user_id), Some(code_id), Some(code)) = (q.user_id, q.code_id, q.code) else {
        return Html(view::page(
            l,
            &app.cfg.brand,
            None,
            None,
            Some(view::Message::Error(view::expired(l))),
            "",
        ))
        .into_response();
    };
    Html(view::register_page(
        l,
        &app.cfg.brand,
        &app.cfg.home_url,
        &user_id,
        &code_id,
        &code,
    ))
    .into_response()
}

async fn register_begin(
    State(app): State<Arc<App>>,
    Form(form): Form<RegisterBeginForm>,
) -> Response {
    match begin_passkey_registration(&app, &form.user_id, &form.code_id, &form.code).await {
        Ok((passkey_id, options)) => {
            info!(passkey = %passkey_id, "passkey: registration started");
            Json(serde_json::json!({
                "status": "ok",
                "passkeyId": passkey_id,
                "options": options,
            }))
            .into_response()
        }
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "passkey registration refused");
            let status = if e.status == 400 || e.error_id.contains("Invalid") {
                "expired"
            } else {
                "error"
            };
            Json(serde_json::json!({ "status": status })).into_response()
        }
    }
}

async fn register_finish(
    State(app): State<Arc<App>>,
    Form(form): Form<RegisterFinishForm>,
) -> Response {
    let name = form.name.trim();
    let name = if name.is_empty() { "Passkey" } else { name };
    let credential: Value = match serde_json::from_str(&form.credential) {
        Ok(v) => v,
        Err(_) => return Json(serde_json::json!({ "status": "error" })).into_response(),
    };
    match finish_passkey_registration(&app, &form.user_id, &form.passkey_id, name, &credential).await {
        Ok(()) => {
            info!(passkey = %form.passkey_id, "passkey: registered");
            Json(serde_json::json!({ "status": "ok" })).into_response()
        }
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "passkey verification refused");
            Json(serde_json::json!({ "status": "error" })).into_response()
        }
    }
}

/// The signed-in identity behind this request's cookie, if any. Every
/// passkey management handler goes through here: the user id comes from the
/// session ZITADEL verified, never from the request body.
async fn request_identity(app: &App, headers: &HeaderMap) -> Option<SessionIdentity> {
    let session = cookie_session(headers)?;
    session_identity(app, &session).await
}

#[derive(Debug, Deserialize)]
struct PasskeysAuthForm {
    login_name: String,
    password: String,
}

/// `POST /passkeys/auth`: password sign-in scoped to this page. It mints the
/// same `zaccount_session` cookie as `/login`, so a browser that lands here
/// signed out can manage its passkeys without going through an app first.
async fn passkeys_auth(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<PasskeysAuthForm>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    match authenticate(&app, &form.login_name, &form.password).await {
        Ok(session) => {
            let mut res = redirect("/passkeys");
            set_session_cookie(&mut res, &session);
            res
        }
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "passkeys page sign-in refused");
            Html(view::passkeys_page(
                l,
                &app.cfg.brand,
                &app.cfg.home_url,
                None,
                &[],
                Some(view::Message::Error(view::bad_credentials(l))),
            ))
            .into_response()
        }
    }
}

/// `GET /passkeys`: the management page — every enrolled passkey, add another
/// (several are allowed), remove one. Signed out, it shows the password form.
async fn passkeys_page_handler(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
) -> Response {
    let l = lang_for(&app, &headers).await;
    let Some(identity) = request_identity(&app, &headers).await else {
        return Html(view::passkeys_page(
            l,
            &app.cfg.brand,
            &app.cfg.home_url,
            None,
            &[],
            None,
        ))
        .into_response();
    };
    let passkeys = match list_passkeys(&app, &identity.user_id).await {
        Ok(rows) => rows,
        Err(e) => {
            error!(status = e.status, id = %e.error_id, message = %e.message, "passkeys list failed");
            Vec::new()
        }
    };
    Html(view::passkeys_page(
        l,
        &app.cfg.brand,
        &app.cfg.home_url,
        Some((identity.login.clone(), identity.display.clone())),
        &passkeys,
        None,
    ))
    .into_response()
}

/// `GET /passkeys/list`: the same list as JSON, for the launcher's account
/// menu (another subdomain, credentials included). Never an error status: a
/// signed-out browser answers `authenticated: false`, like `/whoami`.
async fn passkeys_list(State(app): State<Arc<App>>, headers: HeaderMap) -> Response {
    let Some(identity) = request_identity(&app, &headers).await else {
        return cors_json(
            &headers,
            serde_json::json!({ "authenticated": false, "login": "", "passkeys": [] }),
        );
    };
    let (passkeys, error) = match list_passkeys(&app, &identity.user_id).await {
        Ok(rows) => (rows, String::new()),
        Err(e) => {
            error!(status = e.status, id = %e.error_id, message = %e.message, "passkeys list failed");
            (Vec::new(), e.message)
        }
    };
    cors_json(
        &headers,
        serde_json::json!({
            "authenticated": true,
            "login": identity.login,
            "display": identity.display,
            "passkeys": passkeys,
            "error": error,
        }),
    )
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PasskeyRemoveForm {
    passkey_id: String,
}

async fn passkeys_remove(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<PasskeyRemoveForm>,
) -> Response {
    let Some(identity) = request_identity(&app, &headers).await else {
        return Json(serde_json::json!({ "status": "out" })).into_response();
    };
    if form.passkey_id.trim().is_empty() {
        return Json(serde_json::json!({ "status": "error" })).into_response();
    }
    match remove_passkey(&app, &identity.user_id, form.passkey_id.trim()).await {
        Ok(()) => {
            info!(passkey = %form.passkey_id, "passkey: removed");
            Json(serde_json::json!({ "status": "ok" })).into_response()
        }
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "passkey removal refused");
            Json(serde_json::json!({ "status": "error" })).into_response()
        }
    }
}

/// `POST /passkeys/register/begin`: start enrolling one more passkey for the
/// signed-in account. The registration code is minted and consumed inside
/// this process; the page only ever sees the creation options.
async fn passkeys_register_begin(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
) -> Response {
    let Some(identity) = request_identity(&app, &headers).await else {
        return Json(serde_json::json!({ "status": "out" })).into_response();
    };
    let started = async {
        let (code_id, code) = create_passkey_registration_code(&app, &identity.user_id).await?;
        begin_passkey_registration(&app, &identity.user_id, &code_id, &code).await
    }
    .await;
    match started {
        Ok((passkey_id, options)) => {
            info!(passkey = %passkey_id, "passkey: registration started (signed-in)");
            Json(serde_json::json!({
                "status": "ok",
                "passkeyId": passkey_id,
                "options": options,
            }))
            .into_response()
        }
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "passkey registration refused");
            Json(serde_json::json!({ "status": "error" })).into_response()
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PasskeyRegisterSessionFinishForm {
    passkey_id: String,
    name: String,
    credential: String,
}

async fn passkeys_register_finish(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<PasskeyRegisterSessionFinishForm>,
) -> Response {
    let Some(identity) = request_identity(&app, &headers).await else {
        return Json(serde_json::json!({ "status": "out" })).into_response();
    };
    let name = form.name.trim();
    let name = if name.is_empty() { "Passkey" } else { name };
    let credential: Value = match serde_json::from_str(&form.credential) {
        Ok(v) => v,
        Err(_) => return Json(serde_json::json!({ "status": "error" })).into_response(),
    };
    match finish_passkey_registration(&app, &identity.user_id, &form.passkey_id, name, &credential).await {
        Ok(()) => {
            info!(passkey = %form.passkey_id, "passkey: registered (signed-in)");
            Json(serde_json::json!({ "status": "ok" })).into_response()
        }
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, message = %e.message, "passkey verification refused");
            Json(serde_json::json!({ "status": "error" })).into_response()
        }
    }
}

/// Clears the remembered session, so the next visit asks for a password again.
///
/// Dropping the cookie is not enough on its own: the ZITADEL session behind it
/// stays live server-side, and an app that kept a token (or a browser that got
/// the cookie back some other way) would not be asking anything. The cookie
/// carries the session token, so `/logout` terminates that session too, then
/// leaves for `post_logout_redirect` when it names an address of this instance —
/// which is how an app's sign-out ends the account session and comes back to
/// its own login page instead of landing on the portal.
async fn get_logout(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Query(q): Query<LoginQuery>,
) -> Response {
    if let Some(cookie) = cookie_value(&headers, COOKIE_NAME) {
        if let Some(session) = split_session_cookie(&cookie) {
            delete_session(&app, &session).await;
            info!("logout: ZITADEL session terminated");
        }
    }
    let target = q
        .post_logout_redirect
        .as_deref()
        .and_then(logout_target)
        .or_else(|| match q.auth_request.as_deref() {
            Some(ar) if !ar.is_empty() => Some(format!("/login?authRequest={}", urlencode(ar))),
            _ => None,
        })
        .unwrap_or_else(|| "/".to_string());
    let mut res = redirect(&target);
    if let Ok(v) = HeaderValue::from_str(&format!(
        "{}=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax",
        COOKIE_NAME
    )) {
        res.headers_mut().append(header::SET_COOKIE, v);
    }
    res
}

/// The one address a logout may land on: an absolute https URL whose host is
/// this instance's domain. Anything else is ignored and the caller keeps the
/// default landing — an open redirect on the login page is a phishing gift, and
/// the parameter is exactly the kind a stranger gets to choose.
fn logout_target(raw: &str) -> Option<String> {
    let url = raw.trim();
    let rest = url.strip_prefix("https://")?;
    if rest.contains('\\') || rest.contains('\r') || rest.contains('\n') {
        return None;
    }
    let host = rest.split(&['/', '?', '#'][..]).next()?;
    let allowed = host == "marcpartensky.com" || host.ends_with(".marcpartensky.com");
    if allowed {
        Some(url.to_string())
    } else {
        None
    }
}

fn render_error(app: &App, l: &'static str, auth_request: Option<&str>, msg: view::Message) -> Response {
    let csrf = auth_request.map(|ar| app.csrf(ar));
    let social = match (auth_request, &csrf) {
        (Some(ar), Some(csrf)) => social::strip(app, l, ar, csrf),
        _ => String::new(),
    };
    (
        StatusCode::OK,
        Html(view::page(l, &app.cfg.brand, auth_request, csrf.as_deref(), Some(msg), &social)),
    )
        .into_response()
}

fn redirect(location: &str) -> Response {
    let mut res = StatusCode::SEE_OTHER.into_response();
    match HeaderValue::from_str(location) {
        Ok(v) => {
            res.headers_mut().insert(header::LOCATION, v);
            res
        }
        Err(_) => (StatusCode::INTERNAL_SERVER_ERROR, "invalid redirect").into_response(),
    }
}

fn urlencode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

#[tokio::main]
async fn main() -> anyhow_like::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let path = std::env::args().nth(1).unwrap_or_else(|| "/etc/zitadel-account-ui/config.yml".to_string());
    let cfg = Config::load(&path)?;
    let listen = cfg.listen.clone();

    // The CSRF key only lives in memory: a restart invalidates forms that were
    // open, which is the desired behaviour (and never weakens a fresh page).
    let key = random_key();

    let app = Arc::new(App {
        cfg,
        http: reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(15))
            .user_agent("zitadel-account-ui/0.1")
            .build()?,
        csrf_key: key,
        countries: std::sync::Mutex::new(std::collections::HashMap::new()),
        pending: std::sync::Mutex::new(std::collections::HashMap::new()),
        resets: std::sync::Mutex::new(std::collections::HashMap::new()),
        social: social::Social::default(),
    });

    let router = Router::new()
        .route("/", get(root))
        .route("/login", get(get_login).post(post_login))
        .route("/logout", get(get_logout))
        .route("/passkey/begin", post(passkey_begin))
        .route("/passkey/finish", post(passkey_finish))
        .route("/passkey/register", get(register_page))
        .route("/passkey/register/begin", post(register_begin))
        .route("/passkey/register/finish", post(register_finish))
        // Passkey management for a signed-in browser: list, add several,
        // remove. The user id is read from the session cookie server-side.
        .route("/passkeys", get(passkeys_page_handler))
        .route("/passkeys/list", get(passkeys_list))
        .route("/passkeys/auth", post(passkeys_auth))
        .route("/passkeys/remove", post(passkeys_remove))
        .route("/passkeys/register/begin", post(passkeys_register_begin))
        .route("/passkeys/register/finish", post(passkeys_register_finish))
        // Recover or manage one's own access (see `account.rs`).
        .route("/password/reset", get(account::reset_page).post(account::reset_submit))
        .route("/password/forgot", get(account::forgot_page).post(account::forgot_submit))
        .route("/account", get(account::account_page))
        .route("/account/auth", post(account::account_auth))
        .route("/account/password", post(account::account_password))
        // Sign in through another provider (see `social.rs`).
        .route("/social/start", post(social::start))
        .route("/social/callback", get(social::callback))
        .route("/social/userinfo/{name}", get(social::userinfo))
        .route("/healthz", get(healthz))
        .route("/icon.svg", get(icon))
        // Digital Asset Links: binds the capi Android app to this domain, the
        // association Android requires before its WebView may run WebAuthn
        // (passkey creation and sign-in) for this relying party from inside
        // the app. The package and fingerprint are the shipped capi signer.
        .route("/.well-known/assetlinks.json", get(assetlinks))
        // Who the caller is, for the apps that greet them (see `whoami`).
        .route("/whoami", get(whoami))
        .with_state(app);

    let listener = tokio::net::TcpListener::bind(&listen).await?;
    info!(%listen, "zitadel-account-ui listening");
    axum::serve(listener, router).await?;
    Ok(())
}

fn hex_id() -> String {
    hex::encode(random_key())
}

fn random_key() -> Vec<u8> {
    use std::io::Read;
    let mut buf = vec![0u8; 32];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        let _ = f.read_exact(&mut buf);
    }
    buf
}

// ---------------------------------------------------------------------------
// View
// ---------------------------------------------------------------------------

mod view {
    use super::Brand;
    use serde_json::Value;

    pub enum Message {
        Error(&'static str),
        Info(&'static str),
    }

    pub fn expired(l: &str) -> &'static str {
        if l == "fr" {
            "Ce lien de connexion a expiré. Relance la connexion depuis l'application."
        } else {
            "This sign-in link has expired. Start again from the application."
        }
    }
    pub fn bad_credentials(l: &str) -> &'static str {
        if l == "fr" {
            "Identifiant ou mot de passe incorrect."
        } else {
            "Wrong username or password."
        }
    }
    pub fn missing(l: &str) -> &'static str {
        if l == "fr" {
            "Renseigne ton identifiant et ton mot de passe."
        } else {
            "Fill in both your username and your password."
        }
    }
    pub fn unavailable(l: &str) -> &'static str {
        if l == "fr" {
            "La connexion est momentanément indisponible. Réessaie dans un instant."
        } else {
            "Sign-in is temporarily unavailable. Try again in a moment."
        }
    }
    pub fn not_login_client(l: &str) -> &'static str {
        if l == "fr" {
            "Le mot de passe est bon, mais cette page n'a pas le droit de finaliser la connexion (rôle IAM_LOGIN_CLIENT manquant)."
        } else {
            "The password is right, but this page may not finalize the sign-in (IAM_LOGIN_CLIENT role missing)."
        }
    }
    pub fn forgot_label(l: &str) -> &'static str {
        if l == "fr" { "Mot de passe oublié ?" } else { "Forgot password?" }
    }
    /// Shown on `/` when there is no auth request to serve.
    pub fn welcome(l: &str) -> &'static str {
        if l == "fr" {
            "Cette page est l'écran de connexion. Ouvre l'application que tu veux utiliser."
        } else {
            "This is the sign-in screen. Open the application you want to use."
        }
    }

    pub fn esc(s: &str) -> String {
        s.replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;")
            .replace('"', "&quot;")
            .replace('\'', "&#39;")
    }

    pub fn page(
        l: &str,
        brand: &Brand,
        auth_request: Option<&str>,
        csrf: Option<&str>,
        message: Option<Message>,
        social: &str,
    ) -> String {
        let (
            welcome,
            id_label,
            pw_label,
            submit,
            hint,
            passkey_label,
            or_label,
            open_label,
            show_pw,
            hide_pw,
        ) = if l == "fr" {
            (
                "Bienvenue",
                "Identifiant ou adresse mail",
                "Mot de passe",
                "Se connecter",
                "Ton compte de l'infra, partagé par toutes les apps.",
                "Se connecter avec une passkey",
                "ou",
                "Ouvrir la connexion dans un nouvel onglet",
                "Afficher le mot de passe",
                "Masquer le mot de passe",
            )
        } else {
            (
                "Welcome",
                "Username or email",
                "Password",
                "Sign in",
                "One account for every app of the infra.",
                "Sign in with a passkey",
                "or",
                "Open the sign-in page in a new tab",
                "Show password",
                "Hide password",
            )
        };

        let form = match (auth_request, csrf) {
            (Some(ar), Some(csrf)) => format!(
                r#"
<form method="post" action="/login" id="login-form" autocomplete="on">
          <input type="hidden" name="authRequest" value="{ar}">
          <input type="hidden" name="csrf" value="{csrf}">
          <div class="field">
            <label for="login_name">{id_label}</label>
            <input id="login_name" name="login_name" type="text" autocomplete="username webauthn"
                   autocapitalize="none" autocorrect="off" spellcheck="false" required autofocus>
          </div>
          <div class="field">
            <label for="password">{pw_label}</label>
            <div class="pw">
              <input id="password" name="password" type="password" autocomplete="current-password"
                     required>
              <button type="button" id="pw-toggle" class="eye" aria-controls="password"
                      aria-pressed="false" aria-label="{show_pw}" data-hide="{hide_pw}"
                      title="{show_pw}">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
                     stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <path d="M2.5 12S6 5.8 12 5.8 21.5 12 21.5 12 18 18.2 12 18.2 2.5 12 2.5 12z"/>
                  <circle cx="12" cy="12" r="2.7"/>
                  <path class="slash" d="M4 20.5 20 3.5"/>
                </svg>
              </button>
            </div>
          </div>
          <button type="submit">{submit}</button>
          <a class="alt small forgot" href="/password/forgot">{forgot}</a>
          <div class="or"><span>{or_label}</span></div>
          <button type="button" id="passkey-btn" class="passkey secondary">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
                 stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M2.6 17.4A2 2 0 0 0 2 18.8V21a1 1 0 0 0 1 1h3a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h1a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h.2a2 2 0 0 0 1.4-.6l.8-.8a6.5 6.5 0 1 0-4-4z"/>
              <circle cx="16.5" cy="7.5" r=".6" fill="currentColor"/>
            </svg>
            <span>{passkey_label}</span>
          </button>
          <div id="passkey-note" class="msg info" role="status" hidden></div>
          <a id="passkey-open" class="alt small" target="_blank" rel="noopener" hidden
             href="/login?authRequest={ar}">{open_label}</a>
        </form>"#,
                ar = esc(ar),
                csrf = esc(csrf),
                id_label = id_label,
                pw_label = pw_label,
                submit = submit,
                passkey_label = passkey_label,
                or_label = or_label,
                open_label = open_label,
                show_pw = show_pw,
                forgot = forgot_label(l),
            ),
            _ => String::new(),
        };

        let banner = match message {
            Some(Message::Error(m)) => format!(r#"<div class="msg error" role="alert">{}</div>"#, esc(m)),
            Some(Message::Info(m)) => format!(r#"<div class="msg info">{}</div>"#, esc(m)),
            None => String::new(),
        };

        let footer = match auth_request {
            Some(ar) => format!(
                r#"<div class="sep"></div><a class="alt" href="/logout?authRequest={}">{}</a>"#,
                esc(ar),
                if l == "fr" { "Utiliser un autre compte" } else { "Use another account" }
            ),
            None => String::new(),
        };

        format!(
            r#"<!doctype html>
<html lang="{l}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover, interactive-widget=resizes-content">
<meta name="color-scheme" content="dark">
<meta name="robots" content="noindex">
<link rel="icon" type="image/svg+xml" href="/icon.svg">
<title>{title} · {welcome}</title>
<style>
{style}{social_style}
</style>
</head>
<body>
  <main class="card">
    <img class="logo" src="/icon.svg" width="44" height="44" alt="">
    <h1>{title}</h1>
    <p class="sub">{welcome}{sub_dot}</p>
    {banner}
    {form}
    {social}
    <div class="foot">{hint}{footer}</div>
  </main>
  {viewport_script}
  {passkey_script}
</body>
</html>"#,
            l = l,
            style = STYLE,
            // Per-language title: French visitors get `title_fr` when it is
            // set, everybody else `title`. Used by both <title> and <h1>.
            title = esc(if l == "fr" && !brand.title_fr.is_empty() {
                &brand.title_fr
            } else {
                &brand.title
            }),
            welcome = welcome,
            sub_dot = {
                // Optional per-language subtitle: French visitors get
                // `subtitle_fr` when it is set, everybody else `subtitle`.
                let sub = if l == "fr" && !brand.subtitle_fr.is_empty() {
                    &brand.subtitle_fr
                } else {
                    &brand.subtitle
                };
                if sub.is_empty() {
                    String::new()
                } else {
                    format!(" · {}", esc(sub))
                }
            },
            banner = banner,
            form = form,
            social = social,
            social_style = super::social::STYLE,
            hint = hint,
            footer = footer,
            viewport_script = format!("<script>{}</script>", VIEWPORT_BODY),
            passkey_script = if auth_request.is_some() {
                format!(
                    "<script>{}\n{}\n{}</script>",
                    PK_HELPERS, PASSWORD_BODY, PASSKEY_BODY
                )
            } else {
                String::new()
            },
        )
    }

    /// Passkey helpers shared by the sign-in page and the registration page.
    /// ZITADEL hands the ceremony out as base64url JSON; the browser wants
    /// ArrayBuffers, hence the two conversions.
    const PK_HELPERS: &str = r#"
const PK = {
  b64: {
    to(v){
      if (typeof v !== 'string') return v;
      let s = v.replace(/-/g, '+').replace(/_/g, '/');
      s += '='.repeat((4 - s.length % 4) % 4);
      const bin = atob(s), out = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
      return out;
    },
    from(buf){
      const b = new Uint8Array(buf);
      let s = '';
      for (let i = 0; i < b.length; i++) s += String.fromCharCode(b[i]);
      return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    }
  },
  async post(url, data){
    const r = await fetch(url, {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Accept': 'application/json' },
      body: new URLSearchParams(data)
    });
    return r.json();
  },
  lang(){ return document.documentElement.lang === 'fr' ? 'fr' : 'en'; },
  t(en, fr){ return PK.lang() === 'fr' ? fr : en; },
  request(raw){
    const o = (raw && raw.publicKey) ? raw.publicKey : (raw || {});
    const out = Object.assign({}, o);
    out.challenge = PK.b64.to(o.challenge);
    if (o.allowCredentials) out.allowCredentials = o.allowCredentials.map(function (c) {
      return Object.assign({}, c, { id: PK.b64.to(c.id) });
    });
    if (!out.userVerification) out.userVerification = 'preferred';
    if (!out.timeout) out.timeout = 60000;
    return out;
  },
  creation(raw){
    const o = (raw && raw.publicKey) ? raw.publicKey : (raw || {});
    const out = Object.assign({}, o);
    out.challenge = PK.b64.to(o.challenge);
    if (o.user) out.user = Object.assign({}, o.user, { id: PK.b64.to(o.user.id) });
    if (o.excludeCredentials) out.excludeCredentials = o.excludeCredentials.map(function (c) {
      return Object.assign({}, c, { id: PK.b64.to(c.id) });
    });
    const selection = Object.assign({}, o.authenticatorSelection || {});
    selection.userVerification = 'required';
    if (!selection.residentKey) selection.residentKey = 'preferred';
    out.authenticatorSelection = selection;
    return out;
  },
  assertion(cred){
    const r = cred.response;
    const out = {
      id: cred.id,
      rawId: PK.b64.from(cred.rawId),
      type: cred.type,
      response: {
        clientDataJSON: PK.b64.from(r.clientDataJSON),
        authenticatorData: PK.b64.from(r.authenticatorData),
        signature: PK.b64.from(r.signature)
      },
      clientExtensionResults: cred.getClientExtensionResults ? cred.getClientExtensionResults() : {}
    };
    if (r.userHandle) out.response.userHandle = PK.b64.from(r.userHandle);
    return out;
  },
  attestation(cred){
    const r = cred.response;
    const out = {
      id: cred.id,
      rawId: PK.b64.from(cred.rawId),
      type: cred.type,
      response: {
        clientDataJSON: PK.b64.from(r.clientDataJSON),
        attestationObject: PK.b64.from(r.attestationObject)
      },
      clientExtensionResults: cred.getClientExtensionResults ? cred.getClientExtensionResults() : {}
    };
    if (r.getTransports) out.response.transports = r.getTransports();
    return out;
  }
};
"#;

    /// Password field: an eye button that reveals what was typed, and hides it
    /// again. The state lives on `aria-pressed` so the icon and the label agree.
    pub const PASSWORD_BODY: &str = r#"
document.querySelectorAll('.eye').forEach(function (btn) {
  const input = document.getElementById(btn.getAttribute('aria-controls'));
  if (!input) return;
  function paint(shown) {
    input.type = shown ? 'text' : 'password';
    btn.setAttribute('aria-pressed', shown ? 'true' : 'false');
    const label = shown ? btn.dataset.hide : btn.dataset.show;
    btn.setAttribute('aria-label', label);
    btn.title = label;
  }
  btn.dataset.show = btn.getAttribute('aria-label');
  btn.addEventListener('click', function () {
    paint(input.type === 'password');
    input.focus();
  });
});
"#;

    /// Mobile keyboard: it covers half the screen, and nothing on the page may
    /// hide behind it. Three cases, because engines disagree:
    ///   - Android browsers shrink the page (`interactive-widget`);
    ///   - iOS keeps the page at full height and only shrinks the visual
    ///     viewport, whose height becomes --vvh;
    ///   - some WebViews report nothing at all.
    /// So a touched field always moves the card to the top (`typing`) with room
    /// to scroll below, then the field AND its button are scrolled into what is
    /// left of the screen. `kb-open`, only when the keyboard was measured, also
    /// drops what is not needed while typing.
    pub const VIEWPORT_BODY: &str = r#"
(function () {
  var vv = window.visualViewport;
  var root = document.documentElement, body = document.body;
  var timer = 0, wasKb = false, kb = false, touched = false;
  function height() { return vv ? vv.height : window.innerHeight; }
  var peak = height();
  function field() {
    var a = document.activeElement;
    return a && a.matches && a.matches('input:not([type=hidden]):not([readonly])') ? a : null;
  }
  function apply() {
    timer = 0;
    var h = Math.round(height());
    if (h > peak) peak = h;
    root.style.setProperty('--vvh', h + 'px');
    // A keyboard eats 250 px or more, browser toolbars never 150: the gap is
    // measured against the tallest viewport seen, so chrome collapsing does
    // not look like a keyboard.
    kb = (peak - h) > 150;
    body.classList.toggle('kb-open', kb);
    // `touched`: autofocus on load opens no keyboard, the card stays centred.
    body.classList.toggle('typing', touched && !!field());
    if (!kb && wasKb && !field() && window.scrollY > 0) window.scrollTo(0, 0);
    wasKb = kb;
  }
  function reveal() {
    var a = field();
    if (!a || !touched) return;
    var scope = a.closest('form') || a.closest('.card');
    var btn = scope && scope.querySelector('button[type=submit], button.passkey');
    var label = a.id && document.querySelector('label[for="' + a.id + '"]');
    var top = (label || a).getBoundingClientRect().top - 10;
    var bottom = (btn || a).getBoundingClientRect().bottom + 12;
    var from = vv ? vv.offsetTop : 0;
    // Keyboard not reported: assume it takes the lower half.
    var to = from + (kb ? height() : height() * 0.5);
    var move = 0;
    if (bottom > to) move = Math.min(bottom - to, top - from);
    else if (top < from) move = top - from;
    if (Math.abs(move) > 1) window.scrollBy(0, move);
  }
  function schedule() { if (!timer) timer = setTimeout(apply, 16); }
  function settle() { schedule(); setTimeout(reveal, 60); setTimeout(reveal, 350); }
  document.addEventListener('pointerdown', function (e) {
    if (e.pointerType !== 'mouse') touched = true;
  }, true);
  if (vv) {
    vv.addEventListener('resize', settle);
    vv.addEventListener('scroll', schedule);
  }
  window.addEventListener('orientationchange', function () { peak = 0; settle(); });
  document.addEventListener('focusin', settle);
  document.addEventListener('focusout', schedule);
  apply();
})();
"#;

    /// Sign-in page: one click on the sensor, or the password form below.
    const PASSKEY_BODY: &str = r#"
(function () {
  const form = document.getElementById('login-form');
  if (!form) return;
  const ident = document.getElementById('login_name');
  const btn = document.getElementById('passkey-btn');
  const note = document.getElementById('passkey-note');
  const open = document.getElementById('passkey-open');
  const KEY = 'zaccount_user';

  function say(msg, kind) {
    if (!note) return;
    note.textContent = msg || '';
    note.className = 'msg ' + (kind || 'info');
    note.hidden = !msg;
  }

  function remembered() {
    try { return localStorage.getItem(KEY) || ''; } catch (e) { return ''; }
  }
  function remember(name) {
    try { localStorage.setItem(KEY, name); } catch (e) {}
  }

  async function signIn() {
    const typed = (ident.value || remembered()).trim();
    if (!typed) {
      ident.focus();
      say(PK.t('Type your username first.', 'Renseigne ton identifiant d\'abord.'), 'info');
      return;
    }
    ident.value = typed;
    if (!window.PublicKeyCredential) {
      say(PK.t('This browser cannot use passkeys. Sign in with your password.',
               'Ce navigateur ne gère pas les passkeys. Connecte-toi avec ton mot de passe.'), 'error');
      return;
    }
    btn.disabled = true;
    say(PK.t('Waiting for your passkey…', 'En attente de ta passkey…'), 'info');
    try {
      const begin = await PK.post('/passkey/begin', {
        authRequest: form.authRequest.value,
        csrf: form.csrf.value,
        loginName: typed
      });
      if (begin.status === 'no_passkey') {
        say(PK.t('No passkey on this account yet: use your password.',
                 'Aucune passkey sur ce compte pour l\'instant : utilise ton mot de passe.'), 'info');
        return;
      }
      if (begin.status === 'expired') {
        say(PK.t('This sign-in link expired. Start again from the application.',
                 'Ce lien de connexion a expiré. Relance depuis l\'application.'), 'error');
        return;
      }
      if (begin.status !== 'ok') {
        say(PK.t('Sign-in is unavailable right now.', 'La connexion est indisponible.'), 'error');
        return;
      }
      const cred = await navigator.credentials.get({ publicKey: PK.request(begin.options) });
      say(PK.t('Checking…', 'Vérification…'), 'info');
      const done = await PK.post('/passkey/finish', {
        pending: begin.id,
        credential: JSON.stringify(PK.assertion(cred))
      });
      if (done.status === 'ok') {
        remember(typed);
        window.location.replace(done.url);
        return;
      }
      if (done.status === 'expired') {
        say(PK.t('The challenge expired. Try again.', 'Le défi a expiré. Réessaie.'), 'error');
        return;
      }
      if (done.status === 'forbidden') {
        say(PK.t('This page may not finalize the sign-in (IAM_LOGIN_CLIENT missing).',
                 'Cette page ne peut pas finaliser la connexion (IAM_LOGIN_CLIENT manquant).'), 'error');
        return;
      }
      say(PK.t('That passkey was refused. Try again or use your password.',
               'Passkey refusée. Réessaie ou utilise ton mot de passe.'), 'error');
    } catch (e) {
      if (e && (e.name === 'NotAllowedError' || e.name === 'AbortError')) {
        say(PK.t('Cancelled.', 'Annulé.'), 'info');
      } else if (e && (e.name === 'SecurityError' || e.name === 'NotSupportedError')) {
        say(PK.t('Passkeys are blocked inside this frame.', 'Les passkeys sont bloquées dans ce cadre.'), 'error');
        if (open) open.hidden = false;
      } else {
        say(PK.t('Passkey error: ', 'Erreur passkey : ') + (e && e.message ? e.message : e), 'error');
      }
    } finally {
      btn.disabled = false;
    }
  }

  if (remembered() && !ident.value) ident.value = remembered();
  form.addEventListener('submit', function () {
    if ((ident.value || '').trim()) remember(ident.value.trim());
  });
  btn.addEventListener('click', function (e) { e.preventDefault(); signIn(); });

  // Straight to the sensor on the next visit, but never inside a frame: an
  // unrequested prompt there is noise (and the policy may block it anyway).
  const standalone = (function () { try { return window.top === window.self; } catch (e) { return false; } })();
  if (standalone && remembered()) setTimeout(signIn, 250);
})();
"#;

    /// Passkey management page (`/passkeys`): every passkey enrolled for the
    /// signed-in account, add another one (ZITADEL allows several per user),
    /// remove one. Signed out, the same page offers the password form that
    /// mints the session cookie it then manages under.
    pub fn passkeys_page(
        l: &str,
        brand: &Brand,
        home: &str,
        identity: Option<(String, String)>,
        passkeys: &[Value],
        message: Option<Message>,
    ) -> String {
        let fr = l == "fr";
        let (title, sub_out, id_label, pw_label, submit, home_label) = if fr {
            (
                "Passkeys",
                "Connecte-toi pour gérer les passkeys de ton compte. Plusieurs passkeys sont possibles : une par appareil.",
                "Identifiant ou adresse mail",
                "Mot de passe",
                "Se connecter",
                "Retour à l'accueil",
            )
        } else {
            (
                "Passkeys",
                "Sign in to manage this account's passkeys. Several passkeys are allowed: one per device.",
                "Username or email",
                "Password",
                "Sign in",
                "Back to the home page",
            )
        };
        let msg_html = match &message {
            Some(Message::Error(m)) => {
                format!(r#"<div class="msg error" role="alert">{}</div>"#, esc(m))
            }
            Some(Message::Info(m)) => {
                format!(r#"<div class="msg info" role="status">{}</div>"#, esc(m))
            }
            None => String::new(),
        };
        let body = match &identity {
            None => format!(
                r#"<p class="sub">{sub_out}</p>
    {msg_html}
    <form method="post" action="/passkeys/auth" autocomplete="on">
      <div class="field">
        <label for="login_name">{id_label}</label>
        <input id="login_name" name="login_name" type="text" autocomplete="username webauthn"
               autocapitalize="none" autocorrect="off" spellcheck="false" required autofocus>
      </div>
      <div class="field">
        <label for="password">{pw_label}</label>
        <input id="password" name="password" type="password" autocomplete="current-password" required>
      </div>
      <button type="submit">{submit}</button>
    </form>"#,
                sub_out = sub_out,
                msg_html = msg_html,
                id_label = id_label,
                pw_label = pw_label,
                submit = submit,
            ),
            Some((login, display)) => {
                let who = if display.trim().is_empty() { login.as_str() } else { display.as_str() };
                let (signed_in, name_label, add_label, hint, empty_label, remove_label, confirm_label) = if fr {
                    (
                        "Connecté",
                        "Nom de cet appareil (optionnel)",
                        "Ajouter une passkey sur cet appareil",
                        "Chaque appareil peut avoir sa passkey : ajoute-en une ici, puis une autre sur l'autre.",
                        "Aucune passkey pour l'instant. Ajoute-en une ci-dessous.",
                        "Retirer",
                        "Confirmer le retrait",
                    )
                } else {
                    (
                        "Signed in",
                        "Name of this device (optional)",
                        "Add a passkey on this device",
                        "Every device can carry its own passkey: add one here, then another on the other.",
                        "No passkey yet. Add one below.",
                        "Remove",
                        "Confirm removal",
                    )
                };
                let mut rows = String::new();
                for row in passkeys {
                    let id = row.get("id").and_then(|x| x.as_str()).unwrap_or_default();
                    if id.is_empty() {
                        continue;
                    }
                    let name = row.get("name").and_then(|x| x.as_str()).unwrap_or_default();
                    let name = if name.trim().is_empty() { "Passkey" } else { name };
                    let state = row.get("state").and_then(|x| x.as_str()).unwrap_or_default();
                    let short: String = id.chars().take(10).collect();
                    rows.push_str(&format!(
                        r#"<li class="pk-row" data-id="{id}">
      <span class="pk-name">{name}</span>
      <span class="pk-meta mono">{short}…{state}</span>
      <button type="button" class="secondary pk-remove" data-remove="{id}" data-label="{remove_label}" data-confirm="{confirm_label}">{remove_label}</button>
    </li>"#,
                        id = esc(id),
                        name = esc(name),
                        short = esc(&short),
                        state = esc(state),
                        remove_label = remove_label,
                        confirm_label = confirm_label,
                    ));
                }
                format!(
                    r#"<p class="sub">{signed_in} : <strong>{who}</strong></p>
    {msg_html}
    <div id="pk-note" class="msg info" role="status" hidden></div>
    <ul id="pk-list" class="pk-list">{rows}</ul>
    <p id="pk-empty" class="sub"{empty_hidden}>{empty_label}</p>
    <div class="sep"></div>
    <div class="field">
      <label for="pk_name">{name_label}</label>
      <input id="pk_name" type="text" maxlength="60" autocomplete="off" spellcheck="false"
             placeholder="MacBook Touch ID, Pixel, YubiKey…">
    </div>
    <button type="button" id="pk-add" class="passkey">
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
           stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
        <path d="M12 2a5 5 0 0 0-5 5v2"/><path d="M17 9V7A5 5 0 0 0 12 2"/>
        <path d="M3 11h18v10a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z"/><circle cx="12" cy="16" r="2"/>
      </svg>
      <span>{add_label}</span>
    </button>
    <p class="hint">{hint}</p>"#,
                    signed_in = signed_in,
                    who = esc(who),
                    msg_html = msg_html,
                    rows = rows,
                    empty_hidden = if passkeys.is_empty() { "" } else { " hidden" },
                    empty_label = empty_label,
                    name_label = name_label,
                    add_label = add_label,
                    hint = hint,
                )
            }
        };
        let script = if identity.is_some() { MANAGE_BODY } else { "" };
        format!(
            r##"<!doctype html>
<html lang="{l}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover, interactive-widget=resizes-content">
<meta name="color-scheme" content="dark">
<meta name="robots" content="noindex">
<link rel="icon" type="image/svg+xml" href="/icon.svg">
<title>{title} · {brand_title}</title>
<style>
{style}
{extra_style}
</style>
</head>
<body>
  <main class="card">
    <img class="logo" src="/icon.svg" width="44" height="44" alt="">
    <h1>{title}</h1>
    {body}
    <div class="foot"><a class="alt" href="{home}">{home_label}</a></div>
  </main>
  {viewport_script}
  <script>{helpers}</script>
  <script>{script}</script>
</body>
</html>"##,
            l = l,
            style = STYLE,
            extra_style = r#"
  .card { max-width: 540px; }
  .pk-list { list-style:none; margin:0 0 6px; padding:0; }
  .pk-row { display:flex; align-items:center; gap:10px; padding:10px 12px; margin-bottom:8px;
    background:rgba(180,190,254,.07); border:1px solid rgba(69,71,90,.85); border-radius:9px; }
  .pk-name { flex:1; min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; font-size:14px; font-weight:600; }
  .pk-meta { font-size:11px; color:var(--overlay); white-space:nowrap; }
  .pk-remove { width:auto; height:34px; margin:0; padding:0 12px; flex:none; font-size:12.5px; }
  .pk-remove.arm { background:var(--red); color:#11111b; border-color:var(--red); }
  .pk-remove:disabled { opacity:.55; }
  .hint { margin:12px 0 0; font-size:12px; line-height:1.45; color:var(--overlay); text-align:center; }
  #pk-note { margin:0 0 14px; }
"#,
            title = title,
            brand_title = esc(&brand.title),
            body = body,
            home = esc(home),
            home_label = home_label,
            viewport_script = format!("<script>{}</script>", VIEWPORT_BODY),
            helpers = PK_HELPERS,
            script = script,
        )
    }

    /// Management script for `/passkeys` (signed-in only): add a passkey on
    /// this device, remove one with a two-tap confirm, refresh the list in
    /// place. The ceremony again runs on this origin: the credential is
    /// bound to this relying-party domain.
    const MANAGE_BODY: &str = r#"
(function () {
  const listEl = document.getElementById('pk-list');
  const emptyEl = document.getElementById('pk-empty');
  const nameEl = document.getElementById('pk_name');
  const addBtn = document.getElementById('pk-add');
  const note = document.getElementById('pk-note');
  if (!listEl) return;
  function say(msg, kind) {
    note.textContent = msg || '';
    note.className = 'msg ' + (kind || 'info');
    note.hidden = !msg;
  }
  function rowFor(pk) {
    const li = document.createElement('li');
    li.className = 'pk-row';
    li.dataset.id = pk.id;
    const name = document.createElement('span');
    name.className = 'pk-name';
    name.textContent = (pk.name || '').trim() || 'Passkey';
    const meta = document.createElement('span');
    meta.className = 'pk-meta mono';
    meta.textContent = String(pk.id || '').slice(0, 10) + '…' + (pk.state || '');
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'secondary pk-remove';
    btn.dataset.remove = pk.id;
    btn.dataset.label = PK.t('Remove', 'Retirer');
    btn.dataset.confirm = PK.t('Confirm removal', 'Confirmer le retrait');
    btn.textContent = btn.dataset.label;
    li.append(name, meta, btn);
    return li;
  }
  function paint(rows) {
    listEl.replaceChildren(...rows.map(rowFor));
    if (emptyEl) emptyEl.hidden = rows.length > 0;
  }
  async function refresh() {
    const r = await fetch('/passkeys/list', { credentials: 'same-origin', cache: 'no-store' });
    const body = await r.json().catch(() => null);
    if (!body || !body.authenticated) { location.reload(); return; }
    paint(Array.isArray(body.passkeys) ? body.passkeys : []);
  }
  // Remove: first tap arms the button, second tap deletes. No modal.
  listEl.addEventListener('click', async function (e) {
    const btn = e.target.closest('[data-remove]');
    if (!btn || btn.disabled) return;
    if (!btn.classList.contains('arm')) {
      btn.classList.add('arm');
      btn.textContent = btn.dataset.confirm || btn.textContent;
      setTimeout(function () {
        btn.classList.remove('arm');
        btn.textContent = btn.dataset.label || btn.textContent;
      }, 4000);
      return;
    }
    btn.disabled = true;
    say(PK.t('Removing…', 'Retrait…'), 'info');
    try {
      const done = await PK.post('/passkeys/remove', { passkeyId: btn.dataset.remove });
      if (done.status === 'ok') { say(PK.t('Passkey removed.', 'Passkey retirée.'), 'info'); await refresh(); }
      else if (done.status === 'out') { location.reload(); }
      else { say(PK.t('Removal refused.', 'Retrait refusé.'), 'error'); btn.disabled = false; }
    } catch (err) {
      say(PK.t('Removal refused.', 'Retrait refusé.'), 'error');
      btn.disabled = false;
    }
  });
  addBtn.addEventListener('click', async function () {
    if (!window.PublicKeyCredential) {
      say(PK.t('This browser cannot create passkeys. Try Chrome or Safari on this device.',
               'Ce navigateur ne crée pas de passkeys. Essaie Chrome ou Safari sur cet appareil.'), 'error');
      return;
    }
    addBtn.disabled = true;
    say(PK.t('Waiting for the authenticator…', 'En attente de l\'authentificateur…'), 'info');
    try {
      const begin = await PK.post('/passkeys/register/begin', {});
      if (begin.status === 'out') { location.reload(); return; }
      if (begin.status !== 'ok') {
        say(PK.t('Could not start the registration.', 'Impossible de démarrer l\'enregistrement.'), 'error');
        return;
      }
      const cred = await navigator.credentials.create({ publicKey: PK.creation(begin.options) });
      say(PK.t('Verifying…', 'Vérification…'), 'info');
      const done = await PK.post('/passkeys/register/finish', {
        passkeyId: begin.passkeyId,
        name: (nameEl.value || '').trim(),
        credential: JSON.stringify(PK.attestation(cred))
      });
      if (done.status === 'out') { location.reload(); return; }
      if (done.status !== 'ok') {
        say(PK.t('ZITADEL refused this passkey.', 'ZITADEL a refusé cette passkey.'), 'error');
        return;
      }
      nameEl.value = '';
      say(PK.t('Passkey added on this device.', 'Passkey ajoutée sur cet appareil.'), 'info');
      await refresh();
    } catch (e) {
      if (e && (e.name === 'NotAllowedError' || e.name === 'AbortError')) {
        say(PK.t('Cancelled.', 'Annulé.'), 'info');
      } else {
        say(PK.t('Passkey error: ', 'Erreur passkey : ') + (e && e.message ? e.message : e), 'error');
      }
    } finally {
      addBtn.disabled = false;
    }
  });
})();
"#;

    /// Registration page: enrolled from THIS host, so the credential is bound
    /// to the same relying-party domain the login challenge is issued for.
    pub fn register_page(
        l: &str,
        brand: &Brand,
        home: &str,
        user_id: &str,
        code_id: &str,
        code: &str,
    ) -> String {
        let (title, sub, name_label, go, done_msg, home_label) = if l == "fr" {
            (
                "Enregistrer une passkey",
                "Ton empreinte ou ton visage ouvrira tous tes services, sans mot de passe.",
                "Nom de cet appareil",
                "Enregistrer sur cet appareil",
                "Passkey enregistrée. Tu peux fermer cet onglet et te connecter avec ton empreinte.",
                "Retour à l'accueil",
            )
        } else {
            (
                "Register a passkey",
                "Your fingerprint or your face opens every service, without a password.",
                "Name of this device",
                "Register on this device",
                "Passkey registered. You can close this tab and sign in with your fingerprint.",
                "Back to the home page",
            )
        };

        format!(
            r#"<!doctype html>
<html lang="{l}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover, interactive-widget=resizes-content">
<meta name="color-scheme" content="dark">
<meta name="robots" content="noindex">
<link rel="icon" type="image/svg+xml" href="/icon.svg">
<title>{title} · {brand_title}</title>
<style>
{style}
</style>
</head>
<body>
  <main class="card">
    <img class="logo" src="/icon.svg" width="44" height="44" alt="">
    <h1>{title}</h1>
    <p class="sub">{sub}</p>
    <div id="pk-note" class="msg info" role="status" hidden></div>
    <div id="pk-form">
      <div class="field">
        <label for="pk_name">{name_label}</label>
        <input id="pk_name" type="text" maxlength="60" autocomplete="off" spellcheck="false"
               placeholder="MacBook Touch ID, Pixel, YubiKey…">
      </div>
      <button type="button" id="pk-go" class="passkey">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
             stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
          <path d="M12 2a5 5 0 0 0-5 5v2"/>
          <path d="M17 9V7A5 5 0 0 0 12 2"/>
          <path d="M3 11h18v10a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z"/>
          <circle cx="12" cy="16" r="2"/>
        </svg>
        <span>{go}</span>
      </button>
    </div>
    <p id="pk-done" class="done" hidden>{done_msg}</p>
    <div class="foot"><a class="alt" href="{home}">{home_label}</a></div>
  </main>
  {viewport_script}
  <div id="pk-data" data-user="{user_id}" data-code-id="{code_id}" data-code="{code}" hidden></div>
  <script>{helpers}
(function () {{
  const data = document.getElementById('pk-data');
  const userID = data.dataset.user, codeID = data.dataset.codeId, code = data.dataset.code;
  const nameEl = document.getElementById('pk_name');
  const btn = document.getElementById('pk-go');
  const note = document.getElementById('pk-note');
  function say(msg, kind) {{
    note.textContent = msg || '';
    note.className = 'msg ' + (kind || 'info');
    note.hidden = !msg;
  }}
  btn.addEventListener('click', async function () {{
    const name = (nameEl.value || '').trim();
    if (!name) {{
      say(PK.t('Give this passkey a name.', 'Donne un nom à cette passkey.'), 'error');
      nameEl.focus();
      return;
    }}
    if (!window.PublicKeyCredential) {{
      say(PK.t('This browser cannot create passkeys. Try Chrome or Safari on this device.',
               'Ce navigateur ne crée pas de passkeys. Essaie Chrome ou Safari sur cet appareil.'), 'error');
      return;
    }}
    btn.disabled = true;
    say(PK.t('Waiting for the authenticator…', 'En attente de l\'authentificateur…'), 'info');
    try {{
      const begin = await PK.post('/passkey/register/begin', {{ userId: userID, codeId: codeID, code: code }});
      if (begin.status !== 'ok') {{
        say(PK.t('This link is no longer valid. Ask for a new one.',
                 'Ce lien n\'est plus valide. Demande-en un nouveau.'), 'error');
        return;
      }}
      const cred = await navigator.credentials.create({{ publicKey: PK.creation(begin.options) }});
      say(PK.t('Verifying…', 'Vérification…'), 'info');
      const done = await PK.post('/passkey/register/finish', {{
        userId: userID,
        passkeyId: begin.passkeyId,
        name: name,
        credential: JSON.stringify(PK.attestation(cred))
      }});
      if (done.status !== 'ok') {{
        say(PK.t('ZITADEL refused this passkey.', 'ZITADEL a refusé cette passkey.'), 'error');
        return;
      }}
      document.getElementById('pk-form').hidden = true;
      note.hidden = true;
      document.getElementById('pk-done').hidden = false;
    }} catch (e) {{
      if (e && (e.name === 'NotAllowedError' || e.name === 'AbortError')) {{
        say(PK.t('Cancelled.', 'Annulé.'), 'info');
      }} else {{
        say(PK.t('Passkey error: ', 'Erreur passkey : ') + (e && e.message ? e.message : e), 'error');
      }}
    }} finally {{
      btn.disabled = false;
    }}
  }});
}})();
  </script>
</body>
</html>"#,
            l = l,
            style = STYLE,
            title = title,
            sub = sub,
            name_label = name_label,
            go = go,
            done_msg = done_msg,
            home_label = home_label,
            viewport_script = format!("<script>{}</script>", VIEWPORT_BODY),
            brand_title = esc(&brand.title),
            home = esc(home),
            user_id = esc(user_id),
            code_id = esc(code_id),
            code = esc(code),
            helpers = PK_HELPERS,
        )
    }

    /// Catppuccin Mocha, the same card the desktop app shows.
    pub const STYLE: &str = r#"  :root {
    --bg:#1e1e2e; --mantle:#181825; --crust:#11111b;
    --surface0:#313244; --surface1:#45475a;
    --text:#cdd6f4; --subtext:#a6adc8; --overlay:#6c7086;
    --accent:#b4befe; --accent-hover:#c7d2ff;
    --red:#f38ba8; --green:#a6e3a1; --yellow:#f9e2af;
  }
  * { box-sizing:border-box; }
  /* Own background: without it the body's gradient tiles on a page taller than
     the screen. */
  html { height:100%; scroll-padding-bottom:96px; background:var(--bg); }
  body {
    min-height:100%;
    /* --vvh is the visual viewport height, kept up to date by VIEWPORT_BODY:
       on iOS the layout viewport does not shrink when the keyboard opens, so
       100dvh would leave the bottom of the card behind the keyboard. */
    min-height:var(--vvh, 100dvh);
    margin:0; display:flex;
    /* Safe areas: the sheet never sits under a notch or the home bar. */
    padding:
      max(20px, env(safe-area-inset-top)) max(20px, env(safe-area-inset-right))
      max(20px, env(safe-area-inset-bottom)) max(20px, env(safe-area-inset-left));
    background:
      radial-gradient(900px 500px at 50% -10%, rgba(180,190,254,.10), transparent 62%),
      radial-gradient(700px 420px at 100% 110%, rgba(148,226,213,.06), transparent 60%),
      var(--bg);
    color:var(--text);
    font-family:-apple-system, BlinkMacSystemFont, "SF Pro Text", "Inter", system-ui, "Segoe UI", sans-serif;
    -webkit-font-smoothing:antialiased;
    text-rendering:optimizeLegibility;
    overflow-x:hidden;
  }
  .card {
    width:100%; max-width:372px;
    /* margin:auto instead of body align-items:center: a short viewport scrolls
       from the top of the card instead of clipping it. */
    margin:auto;
    background:linear-gradient(180deg, rgba(49,50,68,.55), rgba(24,24,37,.92));
    border:1px solid rgba(69,71,90,.85);
    border-radius:14px;
    box-shadow:0 24px 64px rgba(0,0,0,.48), inset 0 1px 0 rgba(205,214,244,.05);
    padding:22px 24px 20px;
  }
  h1 {
    margin:0 0 6px; font-size:23px; font-weight:600; letter-spacing:-.02em;
    color:var(--accent);
  }
  /* The app mark: capi's icon, the same one the app shows. */
  .logo {
    width:44px; height:44px; display:block; margin:0 0 14px;
    border-radius:11px; background:#f6e7d3;
    box-shadow:0 6px 18px rgba(0,0,0,.42);
  }
  .sub { margin:0 0 22px; font-size:13.5px; line-height:1.45; color:var(--subtext); }
  .field { margin-bottom:14px; }
  label {
    display:block; margin-bottom:7px; font-size:12.5px; font-weight:500;
    color:var(--subtext); letter-spacing:.01em;
  }
  input {
    width:100%; height:41px; padding:0 12px;
    background:var(--crust); color:var(--text);
    border:1px solid var(--surface1); border-radius:9px;
    font-size:14.5px; font-family:inherit;
    transition:border-color .15s ease, box-shadow .15s ease;
  }
  input:hover { border-color:#585b70; }
  input:focus {
    outline:none; border-color:rgba(180,190,254,.75);
    box-shadow:0 0 0 3px rgba(180,190,254,.16);
  }
  button {
    width:100%; height:41px; margin-top:6px;
    background:var(--accent); color:#11111b;
    border:0; border-radius:9px;
    font-size:14.5px; font-weight:600; font-family:inherit;
    cursor:pointer; transition:background .15s ease, transform .06s ease;
  }
  button:hover { background:var(--accent-hover); }
  button:active { transform:translateY(1px); }
  .msg {
    margin-bottom:16px; padding:10px 12px; border-radius:9px;
    font-size:13px; line-height:1.4;
  }
  .msg.error { background:rgba(243,139,168,.10); border:1px solid rgba(243,139,168,.34); color:var(--red); }
  .msg.info { background:rgba(180,190,254,.08); border:1px solid rgba(180,190,254,.26); color:var(--subtext); }
  .foot { margin-top:18px; text-align:center; font-size:11.5px; color:var(--overlay); }
  .sep { height:1px; margin:16px 0 10px; background:linear-gradient(90deg, transparent, rgba(69,71,90,.9), transparent); }
  .alt { color:var(--overlay); text-decoration:none; }
  .alt:hover { color:var(--accent); }
  button.passkey { display:flex; align-items:center; justify-content:center; gap:8px; }
  button.passkey svg { width:17px; height:17px; flex:none; }
  button.passkey:disabled { opacity:.55; cursor:progress; }
  button.secondary { background:transparent; color:var(--text); border:1px solid var(--surface1); }
  button.secondary:hover { background:rgba(69,71,90,.32); border-color:#585b70; }
  .or { display:flex; align-items:center; gap:10px; margin:12px 0 6px; font-size:11px; color:var(--overlay); text-transform:uppercase; letter-spacing:.1em; }
  .or::before, .or::after { content:""; flex:1; height:1px; background:linear-gradient(90deg, transparent, rgba(69,71,90,.9), transparent); }
  #passkey-note { margin:10px 0 0; }
  .small { display:block; margin-top:12px; font-size:12px; text-align:center; }
  .rules { margin:-4px 0 14px; font-size:12px; line-height:1.45; color:var(--overlay); }
  .links { display:flex; flex-direction:column; gap:2px; }
  .links a {
    padding:9px 10px; border-radius:9px; font-size:13.5px;
    color:var(--subtext); text-decoration:none;
  }
  .links a:hover { background:rgba(69,71,90,.32); color:var(--accent); }
  input[readonly] { color:var(--overlay); }
  .done { margin:18px 0 4px; font-size:14px; line-height:1.5; color:var(--green); }
  /* Password field + its eye button. */
  .pw { position:relative; display:block; }
  .pw input { padding-right:46px; }
  .eye {
    position:absolute; top:0; right:0; width:42px; height:100%;
    margin:0; padding:0; display:flex; align-items:center; justify-content:center;
    background:transparent; color:var(--overlay); border:0; border-radius:0 9px 9px 0;
    cursor:pointer; transition:color .15s ease;
    -webkit-tap-highlight-color:transparent;
  }
  .eye:hover { background:transparent; color:var(--accent); }
  .eye:active { transform:none; }
  .eye svg { width:19px; height:19px; }
  .eye .slash { opacity:0; transition:opacity .12s ease; }
  .eye[aria-pressed="true"] { color:var(--subtext); }
  .eye[aria-pressed="true"] .slash { opacity:1; }
  button:focus-visible, a:focus-visible, .eye:focus-visible {
    outline:2px solid rgba(180,190,254,.8); outline-offset:2px;
  }
  .eye:focus-visible { outline-offset:-3px; }
  /* A field was touched: the card goes up at once, with room below to scroll it
     above a keyboard, even one the browser does not report. */
  body.typing { padding-bottom:50vh; }
  body.typing > .card { margin-top:0; margin-bottom:0; }
  /* Keyboard open: nothing stays behind the keyboard. The card moves to the top
     of the visible band, and what is not needed while typing gives way, so the
     identifier, the password and the button always fit above the keyboard. */
  body.kb-open { align-items:flex-start; }
  body.kb-open > .card {
    margin:0 auto; padding:16px 20px 16px; border-radius:12px;
  }
  body.kb-open .sub { display:none; }
  body.kb-open .logo { display:none; }
  body.kb-open h1 { font-size:20px; margin-bottom:10px; }
  body.kb-open .field { margin-bottom:10px; }
  body.kb-open #login-form .or,
  body.kb-open #login-form .passkey,
  body.kb-open .forgot,
  body.kb-open .links,
  body.kb-open .sep,
  body.kb-open #passkey-note,
  body.kb-open #passkey-open,
  body.kb-open .foot { display:none; }
  /* Touch targets: 46 px, and 16 px text so iOS never zooms on focus. */
  @media (pointer:coarse) {
    input, button { height:46px; font-size:16px; }
  }
  @media (max-width:520px) {
    body { padding:
      max(16px, env(safe-area-inset-top)) max(16px, env(safe-area-inset-right))
      max(16px, env(safe-area-inset-bottom)) max(16px, env(safe-area-inset-left)); }
    .card { max-width:none; padding:18px 18px 20px; }
    input, button { height:46px; font-size:16px; }
    .eye { width:48px; }
    .pw input { padding-right:52px; }
    h1 { font-size:22px; }
    .sub { margin-bottom:18px; }
  }
  @media (max-width:360px) {
    .card { padding:16px 14px 18px; }
    h1 { font-size:20px; }
    .sub { font-size:13px; margin-bottom:16px; }
    .field { margin-bottom:12px; }
  }
  /* Short viewport (landscape phone, split window): compact, and the card
     scrolls instead of being clipped. */
  @media (max-height:640px) {
    .sub { margin-bottom:14px; }
    .field { margin-bottom:11px; }
    .foot { margin-top:12px; }
  }
"#;
}
