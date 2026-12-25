//! Sign-in through another provider (Google, Discord, GitHub...).
//!
//!   POST /social/start      -> asks ZITADEL for an intent, sends the browser to
//!                              the provider
//!   GET  /social/callback   -> the provider said who this is: sign in, create
//!                              the account if nobody has it yet
//!   GET  /social/userinfo/* -> profile of X and Reddit in the flat shape
//!                              ZITADEL's generic OAuth provider can read
//!
//! The strip on the sign-in page shows the providers ACTIVE in the login policy
//! of ZITADEL, nothing else: adding one there (`add_provider.py`) is enough.
//!
//! An existing account is only joined when the provider vouches for the address
//! AND nobody else can hold that account; see `join_existing`.

use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::{
    extract::{Path, Query, State},
    http::{header, HeaderMap, HeaderValue, StatusCode},
    response::{Html, IntoResponse, Response},
    Form, Json,
};
use reqwest::Method;
use serde::Deserialize;
use serde_json::{json, Value};
use tracing::{error, info, warn};

use crate::{
    alias_targets, api_json, cookie_value, finalize, hex_id, lang_for, redirect, render_error,
    session_from, set_session_cookie, urlencode, view, ApiError, App,
};

const COOKIE: &str = "zaccount_social";
const FLOW_TTL: Duration = Duration::from_secs(600);
const LIST_TTL: Duration = Duration::from_secs(60);

#[derive(Debug, Clone)]
pub struct Provider {
    id: String,
    /// What the button says.
    label: String,
    /// Which icon it wears, and the prefix of the names we make up.
    slug: &'static str,
    linking: bool,
    creation: bool,
}

/// One trip to a provider, bound to the browser by a cookie holding its id.
pub struct Flow {
    auth_request: String,
    provider: Provider,
    expires: Instant,
}

#[derive(Default)]
pub struct Social {
    list: std::sync::Mutex<Option<(Instant, Vec<Provider>)>>,
    flows: std::sync::Mutex<std::collections::HashMap<String, Flow>>,
}

// ---------------------------------------------------------------------------
// The providers
// ---------------------------------------------------------------------------

/// Icon and default label. ZITADEL names the big ones by type; the others are
/// "generic OAuth" and only their name tells them apart.
fn identify(kind: &str, name: &str) -> (&'static str, &'static str) {
    match kind.trim_start_matches("IDENTITY_PROVIDER_TYPE_") {
        "GOOGLE" => return ("google", "Google"),
        "APPLE" => return ("apple", "Apple"),
        "AZURE_AD" => return ("microsoft", "Microsoft"),
        "GITHUB" | "GITHUB_ES" => return ("github", "GitHub"),
        "GITLAB" | "GITLAB_SELF_HOSTED" => return ("gitlab", "GitLab"),
        _ => {}
    }
    let name = name.to_lowercase();
    if name == "x" || name.contains("twitter") {
        return ("x", "X");
    }
    for (slug, label) in [
        ("discord", "Discord"),
        ("reddit", "Reddit"),
        ("facebook", "Facebook"),
        ("twitch", "Twitch"),
        ("spotify", "Spotify"),
        ("microsoft", "Microsoft"),
    ] {
        if name.contains(slug) {
            return (slug, label);
        }
    }
    ("other", "SSO")
}

fn parse_providers(answer: &Value) -> Vec<Provider> {
    let rows = answer.get("identityProviders").and_then(|v| v.as_array());
    rows.into_iter()
        .flatten()
        .filter_map(|row| {
            let text = |key: &str| row.get(key).and_then(|v| v.as_str()).unwrap_or("");
            let allowed = |key: &str| {
                row.pointer(&format!("/options/{key}")).and_then(|v| v.as_bool()).unwrap_or(false)
            };
            let kind = text("type");
            // These two take a password here or a certificate, not a redirect.
            if text("id").is_empty() || kind.ends_with("_LDAP") || kind.ends_with("_JWT") {
                return None;
            }
            let (slug, label) = identify(kind, text("name"));
            Some(Provider {
                id: text("id").to_string(),
                label: if text("name").is_empty() { label } else { text("name") }.to_string(),
                slug,
                linking: allowed("isLinkingAllowed"),
                creation: allowed("isCreationAllowed") || allowed("isAutoCreation"),
            })
        })
        .collect()
}

/// Refreshes the list if it is old. A failure keeps the previous one: the form
/// must show whatever happens here.
pub async fn refresh(app: &App) {
    let fresh = {
        let list = app.social.list.lock().unwrap_or_else(|e| e.into_inner());
        matches!(&*list, Some((at, _)) if at.elapsed() < LIST_TTL)
    };
    if fresh {
        return;
    }
    let url = format!(
        "{}/v2/settings/login/idps?ctx.orgId={}",
        app.cfg.zitadel.api, app.cfg.zitadel.org_id
    );
    match api_json(app, Method::GET, &url, None).await {
        Ok(answer) => {
            let mut list = app.social.list.lock().unwrap_or_else(|e| e.into_inner());
            *list = Some((Instant::now(), parse_providers(&answer)));
        }
        Err(e) => warn!(status = e.status, message = %e.message, "cannot list the providers"),
    }
}

fn providers(app: &App) -> Vec<Provider> {
    let list = app.social.list.lock().unwrap_or_else(|e| e.into_inner());
    list.as_ref().map(|(_, rows)| rows.clone()).unwrap_or_default()
}

/// The strip of buttons, or nothing when no provider is active.
pub fn strip(app: &App, l: &str, auth_request: &str, csrf: &str) -> String {
    let rows = providers(app);
    if rows.is_empty() {
        return String::new();
    }
    let (title, before, after) = if l == "fr" {
        ("Continuer avec", "Précédents", "Suivants")
    } else {
        ("Continue with", "Previous", "Next")
    };
    let buttons: String = rows
        .iter()
        .map(|p| {
            format!(
                r#"<button type="submit" name="idp" value="{id}" class="chip" aria-label="{title} {label}">{icon}<span>{label}</span></button>"#,
                id = view::esc(&p.id),
                label = view::esc(&p.label),
                icon = icon(p.slug),
            )
        })
        .collect();
    // `_top`: the providers refuse to show up inside a frame (capi's).
    format!(
        r#"<form method="post" action="/social/start" target="_top" class="social">
          <input type="hidden" name="authRequest" value="{ar}">
          <input type="hidden" name="csrf" value="{csrf}">
          <div class="or"><span>{title}</span></div>
          <div class="belt">
            <button type="button" class="nudge prev" aria-label="{before}" hidden>‹</button>
            <div class="strip" role="group" aria-label="{title}">{buttons}</div>
            <button type="button" class="nudge next" aria-label="{after}" hidden>›</button>
          </div>
        </form>
        <script>{SCRIPT}</script>"#,
        ar = view::esc(auth_request),
        csrf = view::esc(csrf),
    )
}

// ---------------------------------------------------------------------------
// The trip
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
pub struct StartForm {
    #[serde(rename = "authRequest")]
    auth_request: String,
    csrf: String,
    idp: String,
}

pub async fn start(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<StartForm>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    if form.csrf != app.csrf(&form.auth_request) {
        return fail(&app, l, &form.auth_request, view::expired(l));
    }
    refresh(&app).await;
    let Some(provider) = providers(&app).into_iter().find(|p| p.id == form.idp) else {
        return fail(&app, l, &form.auth_request, refused(l));
    };

    let flow = hex_id();
    let back = format!("{}/social/callback?flow={flow}", app.cfg.public_url.trim_end_matches('/'));
    let body = json!({
        "idpId": provider.id,
        "urls": { "successUrl": back, "failureUrl": back },
    });
    let answer = match post(&app, "/v2/idp_intents", body).await {
        Ok(answer) => answer,
        Err(e) => {
            error!(provider = %provider.label, status = e.status, message = %e.message, "cannot start");
            return fail(&app, l, &form.auth_request, view::unavailable(l));
        }
    };
    let Some(url) = answer.get("authUrl").and_then(|v| v.as_str()) else {
        error!(provider = %provider.label, "the provider does not start with a redirect");
        return fail(&app, l, &form.auth_request, view::unavailable(l));
    };
    let mut res = redirect(url);
    keep(&app, &flow, Flow { auth_request: form.auth_request, provider, expires: Instant::now() + FLOW_TTL });
    set_cookie(&mut res, &flow, FLOW_TTL.as_secs());
    res
}

fn keep(app: &App, id: &str, flow: Flow) {
    let mut flows = app.social.flows.lock().unwrap_or_else(|e| e.into_inner());
    let now = Instant::now();
    flows.retain(|_, f| f.expires > now);
    flows.insert(id.to_string(), flow);
}

fn set_cookie(res: &mut Response, value: &str, age: u64) {
    let cookie = format!("{COOKIE}={value}; Path=/social; Max-Age={age}; HttpOnly; Secure; SameSite=Lax");
    if let Ok(v) = HeaderValue::from_str(&cookie) {
        res.headers_mut().append(header::SET_COOKIE, v);
    }
}

#[derive(Deserialize)]
pub struct CallbackQuery {
    #[serde(default)]
    flow: String,
    #[serde(default)]
    id: String,
    #[serde(default)]
    token: String,
    #[serde(default)]
    error: String,
}

pub async fn callback(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Query(q): Query<CallbackQuery>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    // The browser that comes back has to be the one that left: otherwise a link
    // could sign somebody into another person's account.
    let same = !q.flow.is_empty() && cookie_value(&headers, COOKIE).as_deref() == Some(q.flow.as_str());
    let flow = same
        .then(|| app.social.flows.lock().unwrap_or_else(|e| e.into_inner()).remove(&q.flow))
        .flatten()
        .filter(|f| f.expires > Instant::now());
    let Some(flow) = flow else {
        return Html(view::page(l, &app.cfg.brand, None, None, Some(view::Message::Error(view::expired(l))), ""))
            .into_response();
    };
    let mut res = match arrive(&app, l, &flow, &q).await {
        Ok(res) => res,
        Err(message) => fail(&app, l, &flow.auth_request, message),
    };
    set_cookie(&mut res, "", 0);
    res
}

async fn arrive(app: &App, l: &'static str, flow: &Flow, q: &CallbackQuery) -> Result<Response, &'static str> {
    let provider = &flow.provider;
    if q.id.is_empty() || q.token.is_empty() {
        info!(provider = %provider.label, error = %q.error, "the provider sent nobody");
        return Err(refused(l));
    }
    let down = |step: &'static str| {
        move |e: ApiError| {
            error!(step, status = e.status, id = %e.error_id, message = %e.message, "social sign-in");
            view::unavailable(l)
        }
    };
    let intent = post(app, &format!("/v2/idp_intents/{}", urlencode(&q.id)), json!({ "idpIntentToken": q.token }))
        .await
        .map_err(down("intent"))?;

    let user = match intent.get("userId").and_then(|v| v.as_str()).filter(|v| !v.is_empty()) {
        Some(user) => user.to_string(),
        None => {
            let person = Person::read(provider, &intent).ok_or_else(|| {
                error!(provider = %provider.label, "the provider gave no user id");
                view::unavailable(l)
            })?;
            match owner_of(app, &person).await.map_err(down("lookup"))? {
                Some(owner) => join_existing(app, l, provider, &person, owner).await?,
                None if !provider.creation => return Err(no_account(l)),
                None => {
                    let made = post(app, "/v2/users/human", person.account(&app.cfg.zitadel.org_id))
                        .await
                        .map_err(|e| if e.status == 409 { taken(l) } else { down("create")(e) })?;
                    let id = made.get("userId").and_then(|v| v.as_str()).unwrap_or("").to_string();
                    info!(provider = %provider.label, user = %id, "account created");
                    id
                }
            }
        }
    };

    let checks = json!({ "checks": {
        "user": { "userId": user },
        "idpIntent": { "idpIntentId": q.id, "idpIntentToken": q.token },
    }});
    let session = post(app, "/v2/sessions", checks)
        .await
        .and_then(|v| session_from(&v))
        .map_err(|e| {
            // A deactivated account ends here, and must stay out.
            warn!(status = e.status, id = %e.error_id, message = %e.message, "no session after the provider");
            refused(l)
        })?;
    let target = finalize(app, &flow.auth_request, &session).await.map_err(|e| {
        error!(status = e.status, id = %e.error_id, message = %e.message, "finalize failed");
        if e.status == 404 { view::expired(l) } else { view::unavailable(l) }
    })?;
    info!(provider = %provider.label, "login completed through a provider");
    let mut res = redirect(&target);
    set_session_cookie(&mut res, &session);
    Ok(res)
}

fn fail(app: &App, l: &'static str, auth_request: &str, message: &'static str) -> Response {
    render_error(app, l, Some(auth_request), view::Message::Error(message))
}

async fn post(app: &App, path: &str, body: Value) -> Result<Value, ApiError> {
    let token = app.token().ok_or(ApiError {
        status: 500,
        message: "login client token missing".into(),
        error_id: "CONFIG".into(),
    })?;
    api_json(app, Method::POST, &format!("{}{path}", app.cfg.zitadel.api), Some((&token, body))).await
}

// ---------------------------------------------------------------------------
// Who the provider says this is
// ---------------------------------------------------------------------------

#[derive(Debug, PartialEq)]
struct Person {
    idp: String,
    external_id: String,
    handle: String,
    given: String,
    family: String,
    display: String,
    /// Only an address the provider vouches for. Microsoft lets a tenant write
    /// any address, X and Reddit give none.
    email: Option<String>,
    slug: &'static str,
}

impl Person {
    fn read(provider: &Provider, intent: &Value) -> Option<Person> {
        let info = intent.get("idpInformation")?;
        let raw = info.get("rawInformation").cloned().unwrap_or(Value::Null);
        // Google and Apple nest the claims under "User" in some versions.
        let raw = raw.get("User").filter(|v| v.is_object()).cloned().unwrap_or(raw);
        let text = |keys: &[&str]| {
            keys.iter()
                .filter_map(|k| raw.get(*k).and_then(|v| v.as_str()))
                .map(|s| s.trim().chars().take(150).collect::<String>())
                .find(|s| !s.is_empty())
        };
        let yes = |key: &str| match raw.get(key) {
            Some(Value::Bool(b)) => *b,
            Some(Value::String(s)) => s == "true", // Apple
            _ => false,
        };
        let external_id = info.get("userId").and_then(|v| v.as_str()).filter(|s| !s.is_empty())?.to_string();

        let vouched = match provider.slug {
            "google" | "apple" => yes("email_verified"),
            "discord" => yes("verified"),
            // GitHub only lets a verified address be the public one.
            "github" => true,
            _ => false,
        };
        let email = text(&["email"]).filter(|e| vouched && e.contains('@')).map(|e| e.to_lowercase());

        let handle = text(&["login", "username", "preferred_username", "screen_name"])
            .or_else(|| if provider.slug == "reddit" { text(&["name"]) } else { None })
            .or_else(|| info.get("userName").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(String::from))
            .unwrap_or_else(|| external_id.clone());
        let handle = handle.split('@').next().unwrap_or(&handle).to_string();

        let display = text(&["name", "displayName", "global_name"]).unwrap_or_else(|| handle.clone());
        let mut words = display.splitn(2, ' ');
        let first = words.next().unwrap_or("").to_string();
        let rest = words.next().unwrap_or("").trim().to_string();
        let given = text(&["given_name", "givenName"]).unwrap_or(first);
        // ZITADEL wants a family name; plenty of these accounts have none.
        let family = text(&["family_name", "surname"])
            .or(Some(rest).filter(|s| !s.is_empty()))
            .unwrap_or_else(|| "-".to_string());

        Some(Person {
            idp: provider.id.clone(),
            external_id,
            handle,
            given,
            family,
            display,
            email,
            slug: provider.slug,
        })
    }

    fn link(&self) -> Value {
        json!({ "idpId": self.idp, "userId": self.external_id, "userName": self.handle })
    }

    fn account(&self, org: &str) -> Value {
        // Without a vouched address, one that can never receive anything: the
        // apps recognise people by address, a claimed one could be anybody's.
        // `returnCode` keeps ZITADEL from mailing it.
        let id: String = self.external_id.chars().filter(|c| c.is_ascii_alphanumeric()).take(60).collect();
        let (username, email) = match &self.email {
            Some(email) => (email.clone(), json!({ "email": email, "isVerified": true })),
            None => (
                format!("{}-{}", self.slug, id),
                json!({ "email": format!("{}-{}@social.invalid", self.slug, id), "returnCode": {} }),
            ),
        };
        let mut body = json!({
            "username": username,
            "profile": { "givenName": self.given, "familyName": self.family, "displayName": self.display },
            "email": email,
            "idpLinks": [self.link()],
        });
        if !org.is_empty() {
            body["organization"] = json!({ "orgId": org });
        }
        body
    }
}

struct Owner {
    id: String,
    verified: bool,
}

/// The account that already answers to this address, extra addresses included.
async fn owner_of(app: &App, person: &Person) -> Result<Option<Owner>, ApiError> {
    let Some(email) = &person.email else { return Ok(None) };
    let mut queries = vec![
        json!({ "emailQuery": { "emailAddress": email, "method": "TEXT_QUERY_METHOD_EQUALS_IGNORE_CASE" } }),
        json!({ "loginNameQuery": { "loginName": email, "method": "TEXT_QUERY_METHOD_EQUALS_IGNORE_CASE" } }),
    ];
    let aliases = alias_targets(app, email);
    for name in &aliases {
        queries.push(json!({ "loginNameQuery": { "loginName": name, "method": "TEXT_QUERY_METHOD_EQUALS_IGNORE_CASE" } }));
    }
    let answer = post(app, "/v2/users", json!({ "queries": [{ "orQuery": { "queries": queries } }] })).await?;
    let rows = answer.get("result").and_then(|v| v.as_array()).cloned().unwrap_or_default();
    // Two accounts for one address: nobody can tell which, so neither is joined.
    let single = rows.len() == 1;
    Ok(rows.first().map(|user| Owner {
        id: user.get("userId").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        verified: single
            && aliases.is_empty()
            && user.pointer("/human/email/isVerified").and_then(|v| v.as_bool()).unwrap_or(false)
            && user
                .pointer("/human/email/email")
                .and_then(|v| v.as_str())
                .is_some_and(|e| e.eq_ignore_ascii_case(email)),
    }))
}

/// Joins the provider to an account that has the same address. If the account
/// never proved that address, whoever opened it may be somebody else: it is only
/// joined while it has no password, passkey or provider of its own.
async fn join_existing(
    app: &App,
    l: &'static str,
    provider: &Provider,
    person: &Person,
    owner: Owner,
) -> Result<String, &'static str> {
    if owner.id.is_empty() || !provider.linking {
        return Err(taken(l));
    }
    if !owner.verified {
        let url = format!("{}/v2/users/{}/authentication_methods", app.cfg.zitadel.api, owner.id);
        let methods = api_json(app, Method::GET, &url, None).await.map_err(|e| {
            error!(status = e.status, message = %e.message, "cannot read the sign-in methods");
            view::unavailable(l)
        })?;
        let unused = methods
            .get("authMethodTypes")
            .and_then(|v| v.as_array())
            .map(|a| a.is_empty())
            // An empty list is left out of the answer; `details` proves it is one.
            .unwrap_or(methods.get("details").is_some());
        if !unused {
            info!(user = %owner.id, "same address, but the account is in use and never proved it");
            return Err(taken(l));
        }
    }
    let path = format!("/v2/users/{}/links", owner.id);
    post(app, &path, json!({ "idpLink": person.link() })).await.map_err(|e| {
        error!(status = e.status, message = %e.message, "cannot link");
        view::unavailable(l)
    })?;
    info!(provider = %provider.label, user = %owner.id, "provider joined to an existing account");
    Ok(owner.id)
}

fn refused(l: &str) -> &'static str {
    if l == "fr" {
        "La connexion avec ce service n'a pas abouti. Réessaie ou choisis un autre moyen."
    } else {
        "Signing in with that service did not work. Try again or pick another way."
    }
}

fn no_account(l: &str) -> &'static str {
    if l == "fr" {
        "Aucun compte n'est lié à ce service, et il ne permet pas d'en créer un."
    } else {
        "No account is linked to that service, and it may not create one."
    }
}

fn taken(l: &str) -> &'static str {
    if l == "fr" {
        "Un compte existe déjà avec cette adresse. Connecte-toi avec ton mot de passe ou ta passkey."
    } else {
        "An account already uses this address. Sign in with your password or passkey."
    }
}

// ---------------------------------------------------------------------------
// Profiles ZITADEL cannot read by itself
// ---------------------------------------------------------------------------

/// X nests the profile under `data`, and Reddit turns away unnamed clients.
/// ZITADEL calls this with the person's own token; it goes to one fixed address.
pub async fn userinfo(State(app): State<Arc<App>>, Path(name): Path<String>, headers: HeaderMap) -> Response {
    let url = match name.as_str() {
        "x" => "https://api.x.com/2/users/me",
        "reddit" => "https://oauth.reddit.com/api/v1/me",
        _ => return StatusCode::NOT_FOUND.into_response(),
    };
    let Some(auth) = headers.get(header::AUTHORIZATION) else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let answer = app.http.get(url).header(header::AUTHORIZATION, auth.as_bytes()).send().await;
    let Ok(answer) = answer else { return StatusCode::BAD_GATEWAY.into_response() };
    if !answer.status().is_success() {
        warn!(provider = %name, status = %answer.status(), "profile refused");
        return StatusCode::BAD_GATEWAY.into_response();
    }
    match answer.json::<Value>().await {
        Ok(v) => Json(flat_profile(&v)).into_response(),
        Err(_) => StatusCode::BAD_GATEWAY.into_response(),
    }
}

fn flat_profile(v: &Value) -> Value {
    let from = v.get("data").unwrap_or(v);
    let mut out = json!({});
    for key in ["id", "name", "username"] {
        if let Some(value) = from.get(key) {
            out[key] = value.clone();
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Looks
// ---------------------------------------------------------------------------

/// Brand marks from Simple Icons (CC0), drawn in the text colour.
fn icon(slug: &str) -> String {
    let path = match slug {
        "google" => "M12.48 10.92v3.28h7.84c-.24 1.84-.853 3.187-1.787 4.133-1.147 1.147-2.933 2.4-6.053 2.4-4.827 0-8.6-3.893-8.6-8.72s3.773-8.72 8.6-8.72c2.6 0 4.507 1.027 5.907 2.347l2.307-2.307C18.747 1.44 16.133 0 12.48 0 5.867 0 .307 5.387.307 12s5.56 12 12.173 12c3.573 0 6.267-1.173 8.373-3.36 2.16-2.16 2.84-5.213 2.84-7.667 0-.76-.053-1.467-.173-2.053H12.48z",
        "apple" => "M12.152 6.896c-.948 0-2.415-1.078-3.96-1.04-2.04.027-3.91 1.183-4.961 3.014-2.117 3.675-.546 9.103 1.519 12.09 1.013 1.454 2.208 3.09 3.792 3.039 1.52-.065 2.09-.987 3.935-.987 1.831 0 2.35.987 3.96.948 1.637-.026 2.676-1.48 3.676-2.948 1.156-1.688 1.636-3.325 1.662-3.415-.039-.013-3.182-1.221-3.22-4.857-.026-3.04 2.48-4.494 2.597-4.559-1.429-2.09-3.623-2.324-4.39-2.376-2-.156-3.675 1.09-4.61 1.09zM15.53 3.83c.843-1.012 1.4-2.427 1.245-3.83-1.207.052-2.662.805-3.532 1.818-.78.896-1.454 2.338-1.273 3.714 1.338.104 2.715-.688 3.559-1.701",
        "x" => "M18.901 1.153h3.68l-8.04 9.19L24 22.846h-7.406l-5.8-7.584-6.638 7.584H.474l8.6-9.83L0 1.154h7.594l5.243 6.932ZM17.61 20.644h2.039L6.486 3.24H4.298Z",
        "discord" => "M20.317 4.3698a19.7913 19.7913 0 00-4.8851-1.5152.0741.0741 0 00-.0785.0371c-.211.3753-.4447.8648-.6083 1.2495-1.8447-.2762-3.68-.2762-5.4868 0-.1636-.3933-.4058-.8742-.6177-1.2495a.077.077 0 00-.0785-.037 19.7363 19.7363 0 00-4.8852 1.515.0699.0699 0 00-.0321.0277C.5334 9.0458-.319 13.5799.0992 18.0578a.0824.0824 0 00.0312.0561c2.0528 1.5076 4.0413 2.4228 5.9929 3.0294a.0777.0777 0 00.0842-.0276c.4616-.6304.8731-1.2952 1.226-1.9942a.076.076 0 00-.0416-.1057c-.6528-.2476-1.2743-.5495-1.8722-.8923a.077.077 0 01-.0076-.1277c.1258-.0943.2517-.1923.3718-.2914a.0743.0743 0 01.0776-.0105c3.9278 1.7933 8.18 1.7933 12.0614 0a.0739.0739 0 01.0785.0095c.1202.099.246.1981.3728.2924a.077.077 0 01-.0066.1276 12.2986 12.2986 0 01-1.873.8914.0766.0766 0 00-.0407.1067c.3604.698.7719 1.3628 1.225 1.9932a.076.076 0 00.0842.0286c1.961-.6067 3.9495-1.5219 6.0023-3.0294a.077.077 0 00.0313-.0552c.5004-5.177-.8382-9.6739-3.5485-13.6604a.061.061 0 00-.0312-.0286zM8.02 15.3312c-1.1825 0-2.1569-1.0857-2.1569-2.419 0-1.3332.9555-2.4189 2.157-2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332-.9555 2.4189-2.1569 2.4189zm7.9748 0c-1.1825 0-2.1569-1.0857-2.1569-2.419 0-1.3332.9554-2.4189 2.1569-2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332-.946 2.4189-2.1568 2.4189Z",
        "reddit" => "M12 0C5.373 0 0 5.373 0 12c0 3.314 1.343 6.314 3.515 8.485l-2.286 2.286C.775 23.225 1.097 24 1.738 24H12c6.627 0 12-5.373 12-12S18.627 0 12 0Zm4.388 3.199c1.104 0 1.999.895 1.999 1.999 0 1.105-.895 2-1.999 2-.946 0-1.739-.657-1.947-1.539v.002c-1.147.162-2.032 1.15-2.032 2.341v.007c1.776.067 3.4.567 4.686 1.363.473-.363 1.064-.58 1.707-.58 1.547 0 2.802 1.254 2.802 2.802 0 1.117-.655 2.081-1.601 2.531-.088 3.256-3.637 5.876-7.997 5.876-4.361 0-7.905-2.617-7.998-5.87-.954-.447-1.614-1.415-1.614-2.538 0-1.548 1.255-2.802 2.803-2.802.645 0 1.239.218 1.712.585 1.275-.79 2.881-1.291 4.64-1.365v-.01c0-1.663 1.263-3.034 2.88-3.207.188-.911.993-1.595 1.959-1.595Zm-8.085 8.376c-.784 0-1.459.78-1.506 1.797-.047 1.016.64 1.429 1.426 1.429.786 0 1.371-.369 1.418-1.385.047-1.017-.553-1.841-1.338-1.841Zm7.406 0c-.786 0-1.385.824-1.338 1.841.047 1.017.634 1.385 1.418 1.385.785 0 1.473-.413 1.426-1.429-.046-1.017-.721-1.797-1.506-1.797Zm-3.703 4.013c-.974 0-1.907.048-2.77.135-.147.015-.241.168-.183.305.483 1.154 1.622 1.964 2.953 1.964 1.33 0 2.47-.81 2.953-1.964.057-.137-.037-.29-.184-.305-.863-.087-1.795-.135-2.769-.135Z",
        "github" => "M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12",
        "gitlab" => "m23.6004 9.5927-.0337-.0862L20.3.9814a.851.851 0 0 0-.3362-.405.8748.8748 0 0 0-.9997.0539.8748.8748 0 0 0-.29.4399l-2.2055 6.748H7.5375l-2.2057-6.748a.8573.8573 0 0 0-.29-.4412.8748.8748 0 0 0-.9997-.0537.8585.8585 0 0 0-.3362.4049L.4332 9.5015l-.0325.0862a6.0657 6.0657 0 0 0 2.0119 7.0105l.0113.0087.03.0213 4.976 3.7264 2.462 1.8633 1.4995 1.1321a1.0085 1.0085 0 0 0 1.2197 0l1.4995-1.1321 2.4619-1.8633 5.006-3.7489.0125-.01a6.0682 6.0682 0 0 0 2.0094-7.003z",
        "facebook" => "M9.101 23.691v-7.98H6.627v-3.667h2.474v-1.58c0-4.085 1.848-5.978 5.858-5.978.401 0 .955.042 1.468.103a8.68 8.68 0 0 1 1.141.195v3.325a8.623 8.623 0 0 0-.653-.036 26.805 26.805 0 0 0-.733-.009c-.707 0-1.259.096-1.675.309a1.686 1.686 0 0 0-.679.622c-.258.42-.374.995-.374 1.752v1.297h3.919l-.386 2.103-.287 1.564h-3.246v8.245C19.396 23.238 24 18.179 24 12.044c0-6.627-5.373-12-12-12s-12 5.373-12 12c0 5.628 3.874 10.35 9.101 11.647Z",
        "twitch" => "M11.571 4.714h1.715v5.143H11.57zm4.715 0H18v5.143h-1.714zM6 0L1.714 4.286v15.428h5.143V24l4.286-4.286h3.428L22.286 12V0zm14.571 11.143l-3.428 3.428h-3.429l-3 3v-3H6.857V1.714h13.714Z",
        "spotify" => "M12 0C5.4 0 0 5.4 0 12s5.4 12 12 12 12-5.4 12-12S18.66 0 12 0zm5.521 17.34c-.24.359-.66.48-1.021.24-2.82-1.74-6.36-2.101-10.561-1.141-.418.122-.779-.179-.899-.539-.12-.421.18-.78.54-.9 4.56-1.021 8.52-.6 11.64 1.32.42.18.479.659.301 1.02zm1.44-3.3c-.301.42-.841.6-1.262.3-3.239-1.98-8.159-2.58-11.939-1.38-.479.12-1.02-.12-1.14-.6-.12-.48.12-1.021.6-1.141C9.6 9.9 15 10.561 18.72 12.84c.361.181.54.78.241 1.2zm.12-3.36C15.24 8.4 8.82 8.16 5.16 9.301c-.6.179-1.2-.181-1.38-.721-.18-.601.18-1.2.72-1.381 4.26-1.26 11.28-1.02 15.721 1.621.539.3.719 1.02.419 1.56-.299.421-1.02.599-1.559.3z",
        "microsoft" => "M0 0h11.4v11.4H0zM12.6 0H24v11.4H12.6zM0 12.6h11.4V24H0zM12.6 12.6H24V24H12.6z",
        _ => "M12 2a5 5 0 0 1 5 5v3h1a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-8a2 2 0 0 1 2-2h1V7a5 5 0 0 1 5-5zm0 2a3 3 0 0 0-3 3v3h6V7a3 3 0 0 0-3-3z",
    };
    format!(r#"<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="{path}"/></svg>"#)
}

pub const STYLE: &str = r#"
  .social { margin-top:14px; }
  .belt { position:relative; margin:0 -24px; }
  .strip {
    display:flex; gap:8px; overflow-x:auto; padding:4px 24px;
    scrollbar-width:none; overscroll-behavior-x:contain;
    -webkit-mask-image:linear-gradient(90deg, transparent, #000 28px, #000 calc(100% - 28px), transparent);
    mask-image:linear-gradient(90deg, transparent, #000 28px, #000 calc(100% - 28px), transparent);
  }
  .strip::-webkit-scrollbar { display:none; }
  /* Everything fits: centred, nothing to scroll. */
  .belt.still .strip { justify-content:center; -webkit-mask-image:none; mask-image:none; }
  .chip {
    flex:none; width:auto; margin:0; padding:0 14px;
    display:flex; align-items:center; gap:8px;
    background:transparent; color:var(--text); border:1px solid var(--surface1);
    font-size:13.5px; font-weight:500; white-space:nowrap;
  }
  .chip:hover { background:rgba(69,71,90,.32); border-color:#585b70; }
  .chip svg { width:16px; height:16px; flex:none; }
  .chip:focus-visible { outline-offset:-3px; }
  .nudge {
    position:absolute; top:50%; transform:translateY(-50%); z-index:1;
    width:28px; height:28px; margin:0; padding:0 0 2px; border-radius:50%;
    background:var(--surface0); color:var(--text); border:1px solid var(--surface1);
    font-size:17px; line-height:1;
  }
  .nudge:hover { background:var(--surface1); }
  .nudge:active { transform:translateY(-50%); }
  .nudge[hidden] { display:none; }
  .prev { left:6px; } .next { right:6px; }
  body.kb-open .social { display:none; }
  /* A finger swipes: the arrows would only cover the buttons. */
  @media (pointer:coarse) { .nudge { display:none; } }
  @media (max-width:520px) { .belt { margin:0 -18px; } .strip { padding:4px 18px; } }
"#;

/// The strip drifts back and forth until somebody touches it. It holds still
/// under the pointer, so a button never slides away from a click, and for people
/// who asked for less motion.
const SCRIPT: &str = r#"(() => {
  const belt = document.currentScript.previousElementSibling.querySelector('.belt');
  const strip = belt.querySelector('.strip');
  const prev = belt.querySelector('.prev'), next = belt.querySelector('.next');
  const room = () => strip.scrollWidth - strip.clientWidth;
  const show = () => {
    const still = room() < 2;
    belt.classList.toggle('still', still);
    prev.hidden = still || strip.scrollLeft < 2;
    next.hidden = still || strip.scrollLeft > room() - 2;
  };
  const calm = matchMedia('(prefers-reduced-motion: reduce)');
  let held = false, done = false, way = 1, at = 0, last = 0;
  const stop = () => { done = true; };
  const drift = now => {
    if (done) return;
    const step = Math.min(now - last, 50) * 0.022;
    last = now;
    if (!held && !calm.matches && room() > 1) {
      at = Math.max(0, Math.min(room(), at + way * step));
      if (at >= room()) way = -1; else if (at <= 0) way = 1;
      strip.scrollLeft = at;
    }
    requestAnimationFrame(drift);
  };
  belt.addEventListener('pointerenter', () => { held = true; });
  belt.addEventListener('pointerleave', () => { held = false; at = strip.scrollLeft; });
  for (const e of ['pointerdown', 'wheel', 'touchstart', 'focusin'])
    belt.addEventListener(e, stop, { passive: true });
  const go = d => { stop(); strip.scrollBy({ left: d * strip.clientWidth * 0.7, behavior: calm.matches ? 'auto' : 'smooth' }); };
  prev.addEventListener('click', () => go(-1));
  next.addEventListener('click', () => go(1));
  strip.addEventListener('scroll', show, { passive: true });
  addEventListener('resize', show);
  show();
  requestAnimationFrame(t => { last = t; drift(t); });
})();"#;

#[cfg(test)]
mod tests {
    use super::*;

    fn provider(slug: &'static str) -> Provider {
        Provider { id: "9".into(), label: slug.into(), slug, linking: true, creation: true }
    }
    fn read(slug: &'static str, raw: Value) -> Person {
        let intent = json!({ "idpInformation": { "idpId": "9", "userId": "42", "userName": "", "rawInformation": raw } });
        Person::read(&provider(slug), &intent).unwrap()
    }

    #[test]
    fn only_vouched_addresses_count() {
        let mail = |slug, raw| read(slug, raw).email;
        assert_eq!(mail("google", json!({"email":"A@b.c","email_verified":true})).as_deref(), Some("a@b.c"));
        assert_eq!(mail("google", json!({"email":"a@b.c","email_verified":false})), None);
        assert_eq!(mail("google", json!({"User":{"email":"a@b.c","email_verified":true}})).as_deref(), Some("a@b.c"));
        assert_eq!(mail("apple", json!({"email":"a@b.c","email_verified":"true"})).as_deref(), Some("a@b.c"));
        assert_eq!(mail("discord", json!({"email":"a@b.c"})), None);
        assert_eq!(mail("microsoft", json!({"email":"marc@x.y","email_verified":true})), None);
        assert_eq!(mail("other", json!({"email":"a@b.c","email_verified":true})), None);
    }

    #[test]
    fn an_account_can_be_made_without_address_or_name() {
        let body = read("reddit", json!({"id":"t2","name":"some_one"})).account("7");
        assert_eq!(body["username"], "reddit-42");
        assert_eq!(body["email"]["email"], "reddit-42@social.invalid");
        assert!(body["email"].get("isVerified").is_none() && body["email"].get("returnCode").is_some());
        assert_eq!(body["profile"]["givenName"], "some_one");
        assert_eq!(body["profile"]["familyName"], "-");
        assert_eq!(body["organization"]["orgId"], "7");
        assert_eq!(body["idpLinks"][0]["userId"], "42");
        let body = read("x", json!({"id":"1","name":"Ada King Lovelace","username":"ada"})).account("");
        assert_eq!(body["profile"]["familyName"], "King Lovelace");
        assert_eq!(body["idpLinks"][0]["userName"], "ada");
        assert!(body.get("organization").is_none());
    }

    #[test]
    fn providers_are_named_and_filtered() {
        let rows = parse_providers(&json!({ "identityProviders": [
            {"id":"1","name":"","type":"IDENTITY_PROVIDER_TYPE_GOOGLE","options":{"isCreationAllowed":true}},
            {"id":"2","name":"X","type":"IDENTITY_PROVIDER_TYPE_OAUTH"},
            {"id":"3","name":"Corp","type":"IDENTITY_PROVIDER_TYPE_LDAP"},
            {"id":"4","name":"Discord","type":"IDENTITY_PROVIDER_TYPE_OAUTH"}
        ]}));
        let seen: Vec<_> = rows.iter().map(|p| (p.slug, p.label.as_str(), p.creation)).collect();
        assert_eq!(seen, [("google", "Google", true), ("x", "X", false), ("discord", "Discord", false)]);
        assert!(parse_providers(&json!({})).is_empty());
    }

    #[test]
    fn x_profile_is_flattened() {
        assert_eq!(flat_profile(&json!({"data":{"id":"1","name":"N","username":"u","z":1}})), json!({"id":"1","name":"N","username":"u"}));
        assert_eq!(flat_profile(&json!({"id":"t","name":"r","secret":1})), json!({"id":"t","name":"r"}));
    }
}
