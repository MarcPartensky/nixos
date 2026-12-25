//! Password and account pages: everything a person needs to recover or manage
//! their own access without an administrator.
//!
//!   GET/POST /password/reset    one-time link -> new password -> signed in
//!   GET/POST /password/forgot   ask for that link by email
//!   GET      /account           who is signed in, change password, passkeys
//!   POST     /account/auth      sign-in scoped to the account page
//!   POST     /account/password  change the password, knowing the current one
//!
//! Why the reset lives HERE and not on ZITADEL's own login host: that page ends
//! on the ZITADEL console, on another domain, with a session none of the apps
//! can use. The person then had to type the new password again on this domain,
//! where a browser offers the OLD one it saved. Setting the password on this
//! host opens the SSO session in the same request, so nothing is retyped.

use super::*;

/// Minimum delay between two reset emails for the same account.
const RESET_COOLDOWN: std::time::Duration = std::time::Duration::from_secs(120);
/// ZITADEL refuses a longer `urlTemplate`.
const URL_TEMPLATE_MAX: usize = 200;

// ---------------------------------------------------------------------------
// ZITADEL calls
// ---------------------------------------------------------------------------

/// What proves the caller may set this password.
enum Proof<'a> {
    Code(&'a str),
    Current(&'a str),
}

/// What a refused password change means for the person in front of the page.
#[derive(Debug, PartialEq, Clone, Copy)]
pub(crate) enum Refusal {
    TooShort,
    NoLower,
    NoUpper,
    NoNumber,
    NoSymbol,
    /// The one-time code is wrong, expired or already used.
    DeadLink,
    WrongCurrent,
    Unavailable,
}

/// ZITADEL's ids, not its messages: messages are localized. The prefix of the
/// policy ids moved between versions (COMMA-, DOMAIN-), the suffix did not.
fn refusal(e: &ApiError) -> Refusal {
    let suffix = e.error_id.rsplit('-').next().unwrap_or_default();
    match suffix {
        "HuJf6" => Refusal::TooShort,
        "co3Xw" => Refusal::NoLower,
        "VoaRj" => Refusal::NoUpper,
        "ZBv4H" => Refusal::NoNumber,
        "ZDLwA" => Refusal::NoSymbol,
        "3M0fs" => Refusal::WrongCurrent,
        // Code not found (already used), no password on that user.
        "2M9fs" | "G8dh3" => Refusal::DeadLink,
        _ if e.error_id.starts_with("CODE-") || e.status == 404 => Refusal::DeadLink,
        _ => Refusal::Unavailable,
    }
}

fn config_error() -> ApiError {
    ApiError { status: 500, message: "login client token missing".into(), error_id: "CONFIG".into() }
}

/// The id goes into an API path called with a privileged token: digits only,
/// so nothing typed in a URL can steer that call to another endpoint.
fn valid_user_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 32 && id.bytes().all(|b| b.is_ascii_digit())
}

async fn set_password(app: &App, user_id: &str, password: &str, proof: Proof<'_>) -> Result<(), ApiError> {
    let token = app.token().ok_or_else(config_error)?;
    let mut body = serde_json::json!({
        "newPassword": { "password": password, "changeRequired": false }
    });
    match proof {
        Proof::Code(code) => body["verificationCode"] = code.into(),
        Proof::Current(current) => body["currentPassword"] = current.into(),
    }
    api_json(
        app,
        reqwest::Method::POST,
        &format!("{}/v2/users/{}/password", app.cfg.zitadel.api, user_id),
        Some((&token, body)),
    )
    .await?;
    Ok(())
}

async fn session_for_user(app: &App, user_id: &str, password: &str) -> Result<Session, ApiError> {
    let token = app.token().ok_or_else(config_error)?;
    let body = serde_json::json!({
        "checks": { "user": { "userId": user_id }, "password": { "password": password } }
    });
    let url = format!("{}/v2/sessions", app.cfg.zitadel.api);
    let v = api_json(app, reqwest::Method::POST, &url, Some((&token, body))).await?;
    session_from(&v)
}

/// The instance's own password rules, so the page announces what ZITADEL will
/// actually enforce. None = unreadable, the page then stays silent about them.
async fn password_rules(app: &App) -> Option<Value> {
    let url = format!("{}/v2/settings/password/complexity", app.cfg.zitadel.api);
    match api_json(app, reqwest::Method::GET, &url, None).await {
        Ok(v) => v.get("settings").cloned(),
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, "password rules unreadable");
            None
        }
    }
}

/// `(user id, login name)` of the active person behind a login name.
async fn active_human(app: &App, login_name: &str) -> Option<(String, String)> {
    let token = app.token()?;
    let body = serde_json::json!({
        "query": { "limit": 2 },
        "queries": [{ "loginNameQuery": {
            "loginName": login_name, "method": "TEXT_QUERY_METHOD_EQUALS_IGNORE_CASE"
        }}]
    });
    let url = format!("{}/v2/users", app.cfg.zitadel.api);
    let v = match api_json(app, reqwest::Method::POST, &url, Some((&token, body))).await {
        Ok(v) => v,
        Err(e) => {
            warn!(status = e.status, id = %e.error_id, "password reset: user lookup refused");
            return None;
        }
    };
    let user = v.get("result")?.as_array()?.iter().find(|u| {
        u.get("human").is_some() && u.get("state").and_then(|s| s.as_str()) == Some("USER_STATE_ACTIVE")
    })?;
    let id = user.get("userId")?.as_str()?.to_string();
    let login = user.get("preferredLoginName").and_then(|x| x.as_str()).unwrap_or(login_name).to_string();
    valid_user_id(&id).then_some((id, login))
}

/// The link ZITADEL writes in the email. `{{.UserID}}` and `{{.Code}}` are
/// filled by ZITADEL; the login name is ours, it lets the browser save the new
/// password under the right account.
fn reset_url_template(public_url: &str, login: &str) -> String {
    let base = format!(
        "{}/password/reset?userID={{{{.UserID}}}}&code={{{{.Code}}}}",
        public_url.trim_end_matches('/')
    );
    let full = format!("{base}&loginName={}", urlencode(login));
    if full.len() <= URL_TEMPLATE_MAX { full } else { base }
}

/// Runs detached from the request: the page answers the same thing, at the same
/// speed, whether the account exists or not.
async fn send_reset_email(app: Arc<App>, typed: String) {
    for candidate in identifier_candidates(&app, &typed).await {
        let Some((user_id, login)) = active_human(&app, &candidate).await else { continue };
        {
            let mut sent = app.resets.lock().unwrap_or_else(|e| e.into_inner());
            sent.retain(|_, at| at.elapsed() < RESET_COOLDOWN);
            if sent.contains_key(&user_id) {
                info!(user = %user_id, "password reset: email already sent recently");
                return;
            }
            sent.insert(user_id.clone(), std::time::Instant::now());
        }
        let Some(token) = app.token() else { return };
        let body = serde_json::json!({ "sendLink": {
            "notificationType": "NOTIFICATION_TYPE_Email",
            "urlTemplate": reset_url_template(&app.cfg.public_url, &login)
        }});
        let url = format!("{}/v2/users/{}/password_reset", app.cfg.zitadel.api, user_id);
        match api_json(&app, reqwest::Method::POST, &url, Some((&token, body))).await {
            Ok(_) => info!(user = %user_id, "password reset: email requested"),
            Err(e) => {
                error!(user = %user_id, status = e.status, id = %e.error_id, message = %e.message, "password reset: email refused");
                // Nothing left: the person may try again right away.
                app.resets.lock().unwrap_or_else(|e| e.into_inner()).remove(&user_id);
            }
        }
        return;
    }
    info!("password reset: no active account for that identifier");
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

/// These pages carry a one-time code or change a password: never cached, never
/// framed, and the URL (which holds the code) never leaks as a referrer.
fn private(mut res: Response) -> Response {
    let h = res.headers_mut();
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    h.insert(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
    h.insert(header::X_FRAME_OPTIONS, HeaderValue::from_static("DENY"));
    res
}

/// A form posted from another site or subdomain. Browsers set this header
/// themselves; the ones too old to send it are let through, SameSite=Lax still
/// keeps the session cookie out of a cross-site POST.
fn foreign_post(headers: &HeaderMap) -> bool {
    headers
        .get("sec-fetch-site")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v != "same-origin" && v != "none")
}

fn forbidden() -> Response {
    private(StatusCode::FORBIDDEN.into_response())
}

fn html(page: String) -> Response {
    private(Html(page).into_response())
}

#[derive(Deserialize)]
pub(crate) struct ResetQuery {
    #[serde(rename = "userID")]
    user_id: Option<String>,
    code: Option<String>,
    #[serde(rename = "loginName")]
    login_name: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ResetForm {
    user_id: String,
    code: String,
    #[serde(default)]
    login_name: String,
    password: String,
    confirm: String,
}

pub(crate) async fn reset_page(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Query(q): Query<ResetQuery>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    let user_id = q.user_id.unwrap_or_default();
    let code = q.code.unwrap_or_default();
    let login = q.login_name.unwrap_or_default();
    if !valid_user_id(&user_id) || code.is_empty() {
        return html(pages::forgot(l, &app.cfg.brand, &login, Some(pages::dead_link(l))));
    }
    let rules = password_rules(&app).await;
    html(pages::reset(l, &app.cfg.brand, &user_id, &code, &login, rules.as_ref(), None))
}

pub(crate) async fn reset_submit(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<ResetForm>,
) -> Response {
    if foreign_post(&headers) {
        return forbidden();
    }
    let l = lang_for(&app, &headers).await;
    if !valid_user_id(&form.user_id) || form.code.is_empty() {
        return html(pages::forgot(l, &app.cfg.brand, &form.login_name, Some(pages::dead_link(l))));
    }
    let problem = if form.password.is_empty() {
        Some(pages::empty(l))
    } else if form.password != form.confirm {
        Some(pages::mismatch(l))
    } else {
        match set_password(&app, &form.user_id, &form.password, Proof::Code(form.code.trim())).await {
            Ok(()) => None,
            Err(e) => {
                warn!(user = %form.user_id, status = e.status, id = %e.error_id, "password reset refused");
                match refusal(&e) {
                    Refusal::DeadLink => {
                        return html(pages::forgot(l, &app.cfg.brand, &form.login_name, Some(pages::dead_link(l))))
                    }
                    other => Some(pages::refused(l, other)),
                }
            }
        }
    };
    if let Some(problem) = problem {
        // The code survives a refused password: same form, same link.
        let rules = password_rules(&app).await;
        return html(pages::reset(
            l, &app.cfg.brand, &form.user_id, &form.code, &form.login_name, rules.as_ref(), Some(problem),
        ));
    }
    info!(user = %form.user_id, "password reset: new password set");
    match session_for_user(&app, &form.user_id, &form.password).await {
        Ok(session) => {
            // The portal starts its own sign-in, comes back to /login, and the
            // cookie answers it silently.
            let target = if app.cfg.home_url.is_empty() { "/account" } else { &app.cfg.home_url };
            let mut res = redirect(target);
            set_session_cookie(&mut res, &session);
            private(res)
        }
        Err(e) => {
            error!(user = %form.user_id, status = e.status, id = %e.error_id, message = %e.message, "session after reset failed");
            html(pages::sign_in(l, &app.cfg.brand, &form.login_name, Some(view::Message::Info(pages::changed_sign_in(l)))))
        }
    }
}

#[derive(Deserialize)]
pub(crate) struct ForgotForm {
    login_name: String,
}

pub(crate) async fn forgot_page(State(app): State<Arc<App>>, headers: HeaderMap) -> Response {
    let l = lang_for(&app, &headers).await;
    html(pages::forgot(l, &app.cfg.brand, "", None))
}

pub(crate) async fn forgot_submit(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<ForgotForm>,
) -> Response {
    if foreign_post(&headers) {
        return forbidden();
    }
    let l = lang_for(&app, &headers).await;
    let typed = form.login_name.trim().to_string();
    if typed.is_empty() || typed.len() > 200 {
        return html(pages::forgot(l, &app.cfg.brand, "", None));
    }
    tokio::spawn(send_reset_email(app.clone(), typed));
    html(pages::forgot_sent(l, &app.cfg.brand))
}

#[derive(Deserialize)]
pub(crate) struct AccountQuery {
    changed: Option<String>,
}

pub(crate) async fn account_page(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Query(q): Query<AccountQuery>,
) -> Response {
    let l = lang_for(&app, &headers).await;
    let Some(identity) = request_identity(&app, &headers).await else {
        return html(pages::sign_in(l, &app.cfg.brand, "", None));
    };
    let message = q.changed.map(|_| view::Message::Info(pages::changed(l)));
    let rules = password_rules(&app).await;
    html(pages::account(l, &app.cfg.brand, &app.cfg.home_url, &identity, rules.as_ref(), message))
}

#[derive(Deserialize)]
pub(crate) struct AccountAuthForm {
    login_name: String,
    password: String,
}

pub(crate) async fn account_auth(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<AccountAuthForm>,
) -> Response {
    if foreign_post(&headers) {
        return forbidden();
    }
    match authenticate(&app, &form.login_name, &form.password).await {
        Ok(session) => {
            let mut res = redirect("/account");
            set_session_cookie(&mut res, &session);
            private(res)
        }
        Err(e) => {
            let l = lang_for(&app, &headers).await;
            warn!(status = e.status, id = %e.error_id, message = %e.message, "account page sign-in refused");
            let text = if e.is_credentials() { view::bad_credentials(l) } else { view::unavailable(l) };
            html(pages::sign_in(l, &app.cfg.brand, &form.login_name, Some(view::Message::Error(text))))
        }
    }
}

#[derive(Deserialize)]
pub(crate) struct ChangeForm {
    current: String,
    password: String,
    confirm: String,
}

pub(crate) async fn account_password(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Form(form): Form<ChangeForm>,
) -> Response {
    if foreign_post(&headers) {
        return forbidden();
    }
    let l = lang_for(&app, &headers).await;
    // The user id comes from the verified session, never from the form.
    let Some(identity) = request_identity(&app, &headers).await else {
        return html(pages::sign_in(l, &app.cfg.brand, "", None));
    };
    let problem = if form.current.is_empty() || form.password.is_empty() {
        Some(pages::empty(l))
    } else if form.password != form.confirm {
        Some(pages::mismatch(l))
    } else {
        match set_password(&app, &identity.user_id, &form.password, Proof::Current(&form.current)).await {
            Ok(()) => None,
            Err(e) => {
                warn!(user = %identity.user_id, status = e.status, id = %e.error_id, "password change refused");
                Some(pages::refused(l, refusal(&e)))
            }
        }
    };
    if let Some(problem) = problem {
        let rules = password_rules(&app).await;
        return html(pages::account(
            l, &app.cfg.brand, &app.cfg.home_url, &identity, rules.as_ref(), Some(view::Message::Error(problem)),
        ));
    }
    info!(user = %identity.user_id, "password changed from the account page");
    let mut res = redirect("/account?changed=1");
    // A session proven with the new password replaces the one proven with the
    // old: this browser stays signed in whatever ZITADEL does of the latter.
    if let Ok(session) = session_for_user(&app, &identity.user_id, &form.password).await {
        if let Some(old) = cookie_session(&headers) {
            delete_session(&app, &old).await;
        }
        set_session_cookie(&mut res, &session);
    }
    private(res)
}

// ---------------------------------------------------------------------------
// Pages
// ---------------------------------------------------------------------------

mod pages {
    use super::super::view::{self, esc, Message, PASSWORD_BODY, STYLE, VIEWPORT_BODY};
    use super::super::{Brand, SessionIdentity};
    use super::Refusal;
    use serde_json::Value;

    fn t(l: &str, en: &'static str, fr: &'static str) -> &'static str {
        if l == "fr" { fr } else { en }
    }

    pub fn dead_link(l: &str) -> &'static str {
        t(l, "This link has expired or was already used. Ask for a new one here.",
             "Ce lien a expiré ou a déjà servi. Demandes-en un nouveau ici.")
    }
    pub fn mismatch(l: &str) -> &'static str {
        t(l, "The two new passwords are different.", "Les deux nouveaux mots de passe sont différents.")
    }
    pub fn empty(l: &str) -> &'static str {
        t(l, "Fill in every field.", "Remplis tous les champs.")
    }
    pub fn changed(l: &str) -> &'static str {
        t(l, "Password changed.", "Mot de passe changé.")
    }
    pub fn changed_sign_in(l: &str) -> &'static str {
        t(l, "Password changed. Sign in with the new one.", "Mot de passe changé. Connecte-toi avec le nouveau.")
    }
    pub fn refused(l: &str, r: Refusal) -> &'static str {
        match r {
            Refusal::TooShort => t(l, "This password is too short.", "Ce mot de passe est trop court."),
            Refusal::NoLower => t(l, "Add a lowercase letter.", "Ajoute une minuscule."),
            Refusal::NoUpper => t(l, "Add an uppercase letter.", "Ajoute une majuscule."),
            Refusal::NoNumber => t(l, "Add a number.", "Ajoute un chiffre."),
            Refusal::NoSymbol => t(l, "Add a symbol, like ! or #.", "Ajoute un symbole, comme ! ou #."),
            Refusal::WrongCurrent => t(l, "The current password is wrong.", "Le mot de passe actuel est incorrect."),
            Refusal::DeadLink => dead_link(l),
            Refusal::Unavailable => t(l,
                "The password could not be changed. Try again in a moment.",
                "Le mot de passe n'a pas pu être changé. Réessaie dans un instant."),
        }
    }

    /// "At least 8 characters, with a lowercase letter, ..." from the settings.
    pub fn rules_line(l: &str, rules: Option<&Value>) -> String {
        let Some(rules) = rules else { return String::new() };
        let min = match rules.get("minLength") {
            Some(Value::String(s)) => s.parse::<u64>().unwrap_or(0),
            Some(v) => v.as_u64().unwrap_or(0),
            None => 0,
        };
        let on = |k: &str| rules.get(k).and_then(|v| v.as_bool()).unwrap_or(false);
        let mut parts = Vec::new();
        if on("requiresLowercase") { parts.push(t(l, "a lowercase letter", "une minuscule")); }
        if on("requiresUppercase") { parts.push(t(l, "an uppercase letter", "une majuscule")); }
        if on("requiresNumber") { parts.push(t(l, "a number", "un chiffre")); }
        if on("requiresSymbol") { parts.push(t(l, "a symbol", "un symbole")); }
        let head = if l == "fr" { format!("Au moins {min} caractères") } else { format!("At least {min} characters") };
        if parts.is_empty() {
            return format!("{head}.");
        }
        format!("{head}{} {}.", t(l, ", with", ", avec"), parts.join(", "))
    }

    fn banner(m: Option<Message>) -> String {
        match m {
            Some(Message::Error(m)) => format!(r#"<div class="msg error" role="alert">{}</div>"#, esc(m)),
            Some(Message::Info(m)) => format!(r#"<div class="msg info" role="status">{}</div>"#, esc(m)),
            None => String::new(),
        }
    }

    fn password_field(l: &str, id: &str, label: &str, autocomplete: &str) -> String {
        let (show, hide) = (t(l, "Show password", "Afficher le mot de passe"), t(l, "Hide password", "Masquer le mot de passe"));
        format!(
            r#"<div class="field">
        <label for="{id}">{label}</label>
        <div class="pw">
          <input id="{id}" name="{id}" type="password" autocomplete="{autocomplete}" required>
          <button type="button" class="eye" aria-controls="{id}" aria-pressed="false"
                  aria-label="{show}" data-hide="{hide}" title="{show}">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"
                 stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M2.5 12S6 5.8 12 5.8 21.5 12 21.5 12 18 18.2 12 18.2 2.5 12 2.5 12z"/>
              <circle cx="12" cy="12" r="2.7"/>
              <path class="slash" d="M4 20.5 20 3.5"/>
            </svg>
          </button>
        </div>
      </div>"#
        )
    }

    fn new_password_fields(l: &str, rules: Option<&Value>) -> String {
        format!(
            "{}\n      {}\n      <p class=\"rules\">{}</p>",
            password_field(l, "password", t(l, "New password", "Nouveau mot de passe"), "new-password"),
            password_field(l, "confirm", t(l, "New password again", "Confirme le nouveau mot de passe"), "new-password"),
            rules_line(l, rules),
        )
    }

    fn login_field(l: &str, login: &str) -> String {
        format!(
            r#"<div class="field">
        <label for="login_name">{}</label>
        <input id="login_name" name="login_name" type="text" value="{}" autocomplete="username"
               autocapitalize="none" autocorrect="off" spellcheck="false" required>
      </div>"#,
            t(l, "Username or email", "Identifiant ou adresse mail"),
            esc(login),
        )
    }

    fn shell(l: &str, brand: &Brand, title: &str, sub: &str, body: &str) -> String {
        format!(
            r#"<!doctype html>
<html lang="{l}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover, interactive-widget=resizes-content">
<meta name="color-scheme" content="dark">
<meta name="robots" content="noindex">
<link rel="icon" type="image/svg+xml" href="/icon.svg">
<title>{title} · {brand}</title>
<style>
{STYLE}
</style>
</head>
<body>
  <main class="card">
    <img class="logo" src="/icon.svg" width="44" height="44" alt="">
    <h1>{title}</h1>
    <p class="sub">{sub}</p>
    {body}
  </main>
  <script>{VIEWPORT_BODY}
{PASSWORD_BODY}</script>
</body>
</html>"#,
            title = esc(title),
            brand = esc(if l == "fr" && !brand.title_fr.is_empty() { &brand.title_fr } else { &brand.title }),
            sub = esc(sub),
        )
    }

    pub fn reset(
        l: &str, brand: &Brand, user_id: &str, code: &str, login: &str,
        rules: Option<&Value>, error: Option<&'static str>,
    ) -> String {
        // The read-only username is for the password manager: without it the
        // new password is saved under no account, next to the stale one.
        let who = if login.is_empty() {
            String::new()
        } else {
            format!(
                r#"<div class="field">
        <label for="username">{}</label>
        <input id="username" type="text" value="{}" autocomplete="username" readonly tabindex="-1">
      </div>"#,
                t(l, "Account", "Compte"),
                esc(login)
            )
        };
        let body = format!(
            r#"{banner}
    <form method="post" action="/password/reset" autocomplete="on">
      <input type="hidden" name="userId" value="{user_id}">
      <input type="hidden" name="code" value="{code}">
      <input type="hidden" name="loginName" value="{login}">
      {who}
      {fields}
      <button type="submit">{submit}</button>
    </form>"#,
            banner = banner(error.map(Message::Error)),
            user_id = esc(user_id),
            code = esc(code),
            login = esc(login),
            fields = new_password_fields(l, rules),
            submit = t(l, "Save and sign in", "Enregistrer et me connecter"),
        );
        shell(l, brand, t(l, "New password", "Nouveau mot de passe"),
              t(l, "Choose it once: you are signed in right after.", "Choisis-le une fois : tu es connecté juste après."), &body)
    }

    pub fn forgot(l: &str, brand: &Brand, login: &str, error: Option<&'static str>) -> String {
        let body = format!(
            r#"{banner}
    <form method="post" action="/password/forgot">
      {field}
      <button type="submit">{submit}</button>
    </form>
    <div class="foot"><a class="alt" href="/">{back}</a></div>"#,
            banner = banner(error.map(Message::Error)),
            field = login_field(l, login),
            submit = t(l, "Email me a link", "M'envoyer un lien"),
            back = t(l, "Back to sign-in", "Retour à la connexion"),
        );
        shell(l, brand, t(l, "Forgot password", "Mot de passe oublié"),
              t(l, "We email you a link to choose a new one.", "On t'envoie un lien pour en choisir un nouveau."), &body)
    }

    pub fn forgot_sent(l: &str, brand: &Brand) -> String {
        let body = format!(
            r#"{}
    <div class="foot"><a class="alt" href="/">{}</a></div>"#,
            banner(Some(Message::Info(t(l,
                "If this account exists, an email is on its way. The link works for a limited time.",
                "Si ce compte existe, un mail est en route. Le lien ne marche que pendant un temps limité.")))),
            t(l, "Back to sign-in", "Retour à la connexion"),
        );
        shell(l, brand, t(l, "Check your email", "Regarde tes mails"), "", &body)
    }

    pub fn sign_in(l: &str, brand: &Brand, login: &str, message: Option<Message>) -> String {
        let body = format!(
            r#"{banner}
    <form method="post" action="/account/auth" autocomplete="on">
      {login}
      {password}
      <button type="submit">{submit}</button>
    </form>
    <div class="foot"><a class="alt" href="/password/forgot">{forgot}</a></div>"#,
            banner = banner(message),
            login = login_field(l, login),
            password = password_field(l, "password", t(l, "Password", "Mot de passe"), "current-password"),
            submit = t(l, "Sign in", "Se connecter"),
            forgot = view::forgot_label(l),
        );
        shell(l, brand, t(l, "My account", "Mon compte"),
              t(l, "Sign in to manage your account.", "Connecte-toi pour gérer ton compte."), &body)
    }

    pub fn account(
        l: &str, brand: &Brand, home: &str, identity: &SessionIdentity,
        rules: Option<&Value>, message: Option<Message>,
    ) -> String {
        let who = if identity.display.trim().is_empty() || identity.display == identity.login {
            identity.login.clone()
        } else {
            format!("{} ({})", identity.display, identity.login)
        };
        let body = format!(
            r#"{banner}
    <form method="post" action="/account/password" autocomplete="on">
      <input type="text" name="username" value="{login}" autocomplete="username" readonly hidden>
      {current}
      {fields}
      <button type="submit">{submit}</button>
    </form>
    <div class="sep"></div>
    <nav class="links">
      <a href="/passkeys">{passkeys}</a>
      <a href="/password/forgot">{forgot}</a>
      <a href="{home}">{apps}</a>
      <a href="/logout">{logout}</a>
    </nav>"#,
            banner = banner(message),
            login = esc(&identity.login),
            current = password_field(l, "current", t(l, "Current password", "Mot de passe actuel"), "current-password"),
            fields = new_password_fields(l, rules),
            submit = t(l, "Change my password", "Changer mon mot de passe"),
            passkeys = t(l, "Manage my passkeys", "Gérer mes passkeys"),
            forgot = view::forgot_label(l),
            home = esc(home),
            apps = t(l, "Open my apps", "Ouvrir mes apps"),
            logout = t(l, "Sign out", "Me déconnecter"),
        );
        shell(l, brand, t(l, "My account", "Mon compte"), &who, &body)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn err(status: u16, id: &str) -> ApiError {
        ApiError { status, message: String::new(), error_id: id.into() }
    }

    #[test]
    fn refusals_follow_zitadel_ids() {
        // Ids recorded on the live instance (ZITADEL 2.71.7).
        for (id, want) in [
            ("DOMAIN-HuJf6", Refusal::TooShort),
            ("DOMAIN-co3Xw", Refusal::NoLower),
            ("DOMAIN-VoaRj", Refusal::NoUpper),
            ("DOMAIN-ZBv4H", Refusal::NoNumber),
            ("DOMAIN-ZDLwA", Refusal::NoSymbol),
            ("CODE-woT0xc", Refusal::DeadLink),
            ("COMMAND-2M9fs", Refusal::DeadLink),
            ("COMMAND-G8dh3", Refusal::DeadLink),
            ("COMMAND-3M0fs", Refusal::WrongCurrent),
        ] {
            assert_eq!(refusal(&err(400, id)), want, "{id}");
        }
        assert_eq!(refusal(&err(502, "NETWORK")), Refusal::Unavailable);
    }

    #[test]
    fn user_id_cannot_steer_the_api_path() {
        assert!(valid_user_id("402548119100719404"));
        for bad in ["", "1/../2", "12?x=1", "%2e%2e", "abc", " 12"] {
            assert!(!valid_user_id(bad), "{bad}");
        }
    }

    #[test]
    fn email_link_points_here_and_fits() {
        assert_eq!(
            reset_url_template("https://account.example.com/", "a+b@c.d"),
            "https://account.example.com/password/reset?userID={{.UserID}}&code={{.Code}}&loginName=a%2Bb%40c.d"
        );
        let long = reset_url_template("https://account.example.com", &"x".repeat(300));
        assert!(long.len() <= URL_TEMPLATE_MAX && long.ends_with("{{.Code}}"));
    }

    #[test]
    fn foreign_forms_are_refused() {
        let with = |v: &'static str| {
            let mut h = HeaderMap::new();
            h.insert("sec-fetch-site", HeaderValue::from_static(v));
            h
        };
        assert!(foreign_post(&with("cross-site")) && foreign_post(&with("same-site")));
        assert!(!foreign_post(&with("same-origin")) && !foreign_post(&HeaderMap::new()));
    }

    #[test]
    fn pages_escape_what_comes_from_the_url() {
        let page = pages::reset("en", &Brand::default(), "1", "\"><script>x", "<b>", None, None);
        assert!(!page.contains("\"><script>x") && !page.contains("<b>"));
    }

    #[test]
    fn rules_are_read_from_the_settings() {
        let rules = serde_json::json!({ "minLength": "8", "requiresUppercase": true, "requiresSymbol": true });
        assert_eq!(pages::rules_line("en", Some(&rules)), "At least 8 characters, with an uppercase letter, a symbol.");
        assert_eq!(pages::rules_line("en", None), "");
    }
}
