//! Standards-compliant OAuth2 / OIDC Authentication Engine for Microsoft, Google, and Custom OIDC:
//! - RFC 8252 Loopback PKCE (S256) interactive browser sign-in (`127.0.0.1:<ephemeral>/callback`)
//! - RFC 8628 Device Authorization Grant (Device Code Flow) for pure-TUI / SSH / headless sessions
//! - Automatic refresh token rotation (`grant_type=refresh_token`)
//! - Encrypted per-enclave token vault (DPAPI on Windows; owner-only encrypted vault on Unix/macOS
//!   with zero link-time macOS frameworks so Linux-hosted `cargo-zigbuild` + `macho.audit()` stay green)
//! - Tokens are NEVER emitted in logs, diagnostics, or public status responses.

use chrono::Utc;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderConfig {
    pub provider: String, // "microsoft" | "google" | "oidc"
    pub label: String,
    pub client_id: String,
    #[serde(default)]
    pub client_secret: String, // Optional (required by Google Desktop OAuth apps)
    #[serde(default)]
    pub tenant: String, // Microsoft tenant ("common", "organizations", "consumers", or GUID)
    pub auth_endpoint: String,
    pub token_endpoint: String,
    #[serde(default)]
    pub device_endpoint: String,
    #[serde(default)]
    pub userinfo_endpoint: String,
    pub scope: String,
}

/// Official Microsoft first-party public multi-tenant client ID (Microsoft Graph Command Line Tools).
/// Supports RFC 8252 `http://localhost:<port>/callback` PKCE and RFC 8628 Device Code Flow out of the box
/// with zero client secret and zero Azure App Registration required.
pub const DEFAULT_MS_PUBLIC_CLIENT_ID: &str = "14d82eec-204b-4c2f-b7e8-296a70dab67e";

impl ProviderConfig {
    pub fn microsoft_default(client_id: &str, tenant: &str) -> Self {
        let t = if tenant.trim().is_empty() { "common" } else { tenant.trim() };
        let cid = if client_id.trim().is_empty() {
            DEFAULT_MS_PUBLIC_CLIENT_ID
        } else {
            client_id.trim()
        };
        Self {
            provider: "microsoft".into(),
            label: "Microsoft (Entra ID / M365 / Outlook)".into(),
            client_id: cid.to_string(),
            client_secret: String::new(),
            tenant: t.to_string(),
            auth_endpoint: format!("https://login.microsoftonline.com/{}/oauth2/v2.0/authorize", t),
            token_endpoint: format!("https://login.microsoftonline.com/{}/oauth2/v2.0/token", t),
            device_endpoint: format!("https://login.microsoftonline.com/{}/oauth2/v2.0/devicecode", t),
            userinfo_endpoint: "https://graph.microsoft.com/v1.0/me".into(),
            scope: "openid profile email offline_access User.Read Mail.ReadWrite Mail.Send Calendars.ReadWrite Tasks.ReadWrite Files.ReadWrite".into(),
        }
    }

    pub fn google_default(client_id: &str, client_secret: &str) -> Self {
        Self {
            provider: "google".into(),
            label: "Google (Workspace / Gmail / Drive)".into(),
            client_id: client_id.trim().to_string(),
            client_secret: client_secret.trim().to_string(),
            tenant: String::new(),
            auth_endpoint: "https://accounts.google.com/o/oauth2/v2/auth".into(),
            token_endpoint: "https://oauth2.googleapis.com/token".into(),
            device_endpoint: "https://oauth2.googleapis.com/device/code".into(),
            userinfo_endpoint: "https://openidconnect.googleapis.com/v1/userinfo".into(),
            scope: "openid email profile https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/calendar https://www.googleapis.com/auth/tasks https://www.googleapis.com/auth/drive.file".into(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredToken {
    pub provider: String,
    pub email: String,
    pub display_name: String,
    pub subject: String,
    pub access_token: String,
    pub refresh_token: String,
    pub scope: String,
    pub expires_at_epoch: i64,
    pub obtained_at: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct PublicAccountSummary {
    pub provider: String,
    pub email: String,
    pub display_name: String,
    pub scope: String,
    pub expires_at_epoch: i64,
    pub has_refresh_token: bool,
    pub connected: bool,
    /// False for an account that only has a browser session: its address is
    /// what the user typed, and there is no token to sync anything with.
    pub can_sync: bool,
}

/// Scope of accounts signed in on the provider's web page only.
pub const WEB_SESSION_SCOPE: &str = "enclave.webview";

impl From<&StoredToken> for PublicAccountSummary {
    fn from(t: &StoredToken) -> Self {
        Self {
            provider: t.provider.clone(),
            email: t.email.clone(),
            display_name: t.display_name.clone(),
            scope: t.scope.clone(),
            expires_at_epoch: t.expires_at_epoch,
            has_refresh_token: !t.refresh_token.is_empty(),
            connected: !t.access_token.is_empty(),
            can_sync: t.scope != WEB_SESSION_SCOPE,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct FlowStatus {
    pub flow_id: String,
    pub provider: String,
    pub kind: String, // "loopback" | "device"
    pub state: String, // "pending" | "completed" | "error" | "expired"
    pub auth_url: String,
    pub redirect_uri: String,
    pub user_code: Option<String>,
    pub verification_uri: Option<String>,
    pub message: String,
    pub account: Option<PublicAccountSummary>,
}

struct ActiveFlow {
    status: FlowStatus,
    device_code: Option<String>,
    interval_sec: u64,
    config: ProviderConfig,
    meta_dir: PathBuf,
    completed_token: Option<StoredToken>,
}

#[derive(Clone)]
pub struct OAuthManager {
    flows: Arc<Mutex<HashMap<String, ActiveFlow>>>,
}

impl OAuthManager {
    pub fn new() -> Self {
        Self {
            flows: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    pub fn load_provider_configs(&self, data_root: &Path) -> Vec<ProviderConfig> {
        let p = data_root.join("oauth_providers.json");
        let mut stored: Vec<ProviderConfig> = fs::read_to_string(&p)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();

        let ms_env = std::env::var("EMACS_OS_MS_CLIENT_ID").unwrap_or_default();
        let ms_ten = std::env::var("EMACS_OS_MS_TENANT").unwrap_or_else(|_| "common".into());
        let g_env = std::env::var("EMACS_OS_GOOGLE_CLIENT_ID").unwrap_or_default();
        let g_sec = std::env::var("EMACS_OS_GOOGLE_CLIENT_SECRET").unwrap_or_default();

        if !stored.iter().any(|c| c.provider == "microsoft") {
            stored.insert(0, ProviderConfig::microsoft_default(&ms_env, &ms_ten));
        } else if let Some(c) = stored.iter_mut().find(|c| c.provider == "microsoft") {
            if c.client_id.trim().is_empty() {
                c.client_id = if ms_env.is_empty() {
                    DEFAULT_MS_PUBLIC_CLIENT_ID.to_string()
                } else {
                    ms_env
                };
            }
        }
        if !stored.iter().any(|c| c.provider == "google") {
            stored.push(ProviderConfig::google_default(&g_env, &g_sec));
        } else if !g_env.is_empty() {
            if let Some(c) = stored.iter_mut().find(|c| c.provider == "google") {
                if c.client_id.is_empty() {
                    c.client_id = g_env;
                    if c.client_secret.is_empty() {
                        c.client_secret = g_sec;
                    }
                }
            }
        }
        stored
    }

    pub fn save_provider_config(&self, data_root: &Path, mut cfg: ProviderConfig) -> Result<Vec<ProviderConfig>, String> {
        if cfg.provider == "microsoft" && cfg.auth_endpoint.is_empty() {
            cfg = ProviderConfig::microsoft_default(&cfg.client_id, &cfg.tenant);
        } else if cfg.provider == "google" && cfg.auth_endpoint.is_empty() {
            cfg = ProviderConfig::google_default(&cfg.client_id, &cfg.client_secret);
        }
        let mut list = self.load_provider_configs(data_root);
        list.retain(|c| c.provider != cfg.provider);
        list.push(cfg);
        let p = data_root.join("oauth_providers.json");
        let raw = serde_json::to_string_pretty(&list).map_err(|e| e.to_string())?;
        crate::enclave::atomic_write(&p, raw.as_bytes())?;
        Ok(list)
    }

    pub fn resolve_provider(&self, data_root: &Path, provider: &str) -> Result<ProviderConfig, String> {
        self.load_provider_configs(data_root)
            .into_iter()
            .find(|c| c.provider.eq_ignore_ascii_case(provider))
            .ok_or_else(|| format!("Unknown OAuth provider '{}'", provider))
    }

    /// Start RFC 8252 Loopback PKCE sign-in.
    /// Binds `127.0.0.1:0`, returns `auth_url` + `flow_id`, and listens asynchronously
    /// for the redirect callback, exchanging the code for tokens automatically.
    /// NEVER spawns the host OS default browser — callers open `auth_url` inside the
    /// enclave-isolated embedded WebView (`WebViewManager::open_embedded`).
    pub fn start_loopback_login(
        &self,
        mut cfg: ProviderConfig,
        meta_dir: PathBuf,
        login_hint: Option<&str>,
    ) -> Result<FlowStatus, String> {
        if cfg.client_id.trim().is_empty() {
            return Err(format!(
                "Configure a {} OAuth Client ID first (Accounts > Advanced OAuth).",
                cfg.provider
            ));
        }
        if !(cfg.auth_endpoint.starts_with("https://") || cfg.auth_endpoint.starts_with("http://127.0.0.1")) {
            return Err("Authorization endpoint must use https:// (or 127.0.0.1 for tests)".into());
        }

        // Smart tenant routing for personal Microsoft accounts when default `common` is used.
        if cfg.provider == "microsoft" && cfg.tenant == "common" {
            if let Some(hint) = login_hint {
                let hl = hint.trim().to_ascii_lowercase();
                if hl.ends_with("@outlook.com")
                    || hl.ends_with("@hotmail.com")
                    || hl.ends_with("@live.com")
                    || hl.ends_with("@msn.com")
                {
                    cfg.tenant = "consumers".into();
                    cfg.auth_endpoint = "https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize".into();
                    cfg.token_endpoint = "https://login.microsoftonline.com/consumers/oauth2/v2.0/token".into();
                }
            }
        }

        let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| format!("Callback bind failed: {}", e))?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        // Use `http://localhost:<port>` (no `/callback` path) so Microsoft Entra ID / Live
        // first-party public clients AND Google RFC 8252 desktop clients both accept it cleanly.
        let redirect_uri = format!("http://localhost:{}", port);

        let mut verifier_bytes = [0u8; 32];
        let mut state_bytes = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut verifier_bytes);
        rand::thread_rng().fill_bytes(&mut state_bytes);
        let code_verifier = b64url(&verifier_bytes);
        let state = b64url(&state_bytes);
        let mut hasher = Sha256::new();
        hasher.update(code_verifier.as_bytes());
        let code_challenge = b64url(&hasher.finalize());

        let mut extra = if cfg.provider == "google" {
            "&access_type=offline&prompt=consent".to_string()
        } else {
            "&response_mode=query".to_string()
        };
        if let Some(hint) = login_hint.map(str::trim).filter(|s| s.contains('@')) {
            extra.push_str(&format!("&login_hint={}", pct_encode(hint)));
        }
        let auth_url = format!(
            "{}?response_type=code&client_id={}&redirect_uri={}&scope={}&state={}&code_challenge={}&code_challenge_method=S256{}",
            cfg.auth_endpoint,
            pct_encode(&cfg.client_id),
            pct_encode(&redirect_uri),
            pct_encode(&cfg.scope),
            pct_encode(&state),
            pct_encode(&code_challenge),
            extra,
        );

        let flow_id = format!("flow-{}", &state[..12.min(state.len())]);
        let status = FlowStatus {
            flow_id: flow_id.clone(),
            provider: cfg.provider.clone(),
            kind: "embedded".into(),
            state: "pending".into(),
            auth_url: auth_url.clone(),
            redirect_uri: redirect_uri.clone(),
            user_code: None,
            verification_uri: None,
            message: "Complete sign-in in the embedded Emacs OS window...".into(),
            account: None,
        };

        {
            let mut g = self.flows.lock().unwrap();
            g.insert(
                flow_id.clone(),
                ActiveFlow {
                    status: status.clone(),
                    device_code: None,
                    interval_sec: 2,
                    config: cfg.clone(),
                    meta_dir: meta_dir.clone(),
                    completed_token: None,
                },
            );
        }

        let flows_arc = Arc::clone(&self.flows);
        let fid = flow_id.clone();
        std::thread::spawn(move || {
            run_loopback_listener(listener, cfg, meta_dir, state, code_verifier, redirect_uri, fid, flows_arc);
        });

        Ok(status)
    }

    pub fn cancel_flow(&self, flow_id: &str) -> bool {
        let mut g = self.flows.lock().unwrap();
        if let Some(f) = g.get_mut(flow_id) {
            f.status.state = "cancelled".into();
            f.status.message = "Sign-in cancelled.".into();
            return true;
        }
        false
    }

    /// Start RFC 8628 Device Code Flow (ideal for TUI / SSH / headless sessions).
    pub fn start_device_login(&self, cfg: ProviderConfig, meta_dir: PathBuf) -> Result<FlowStatus, String> {
        if cfg.client_id.trim().is_empty() {
            return Err(format!(
                "Configure a {} OAuth Client ID first (Settings > Accounts > Configure).",
                cfg.provider
            ));
        }
        if cfg.device_endpoint.trim().is_empty() {
            return Err(format!("Provider '{}' does not have a device_endpoint configured", cfg.provider));
        }
        let body = format!(
            "client_id={}&scope={}",
            pct_encode(&cfg.client_id),
            pct_encode(&cfg.scope)
        );
        let resp = crate::net::agent().post(&cfg.device_endpoint)
            .set("Content-Type", "application/x-www-form-urlencoded")
            .send_string(&body)
            .map_err(|e| format!("Device code request failed: {}", e))?;
        let val: serde_json::Value = resp.into_json().map_err(|e| format!("Invalid device JSON: {}", e))?;

        let device_code = val["device_code"]
            .as_str()
            .ok_or("Missing device_code in provider response")?
            .to_string();
        let user_code = val["user_code"].as_str().unwrap_or("").to_string();
        let verification_uri = val["verification_uri"]
            .as_str()
            .or_else(|| val["verification_url"].as_str())
            .unwrap_or("")
            .to_string();
        let interval = val["interval"].as_u64().unwrap_or(5).clamp(1, 30);

        let mut rnd = [0u8; 8];
        rand::thread_rng().fill_bytes(&mut rnd);
        let flow_id = format!("dev-{}", b64url(&rnd));
        let msg = val["message"]
            .as_str()
            .map(String::from)
            .unwrap_or_else(|| format!("Visit {} and enter code {}", verification_uri, user_code));

        let status = FlowStatus {
            flow_id: flow_id.clone(),
            provider: cfg.provider.clone(),
            kind: "device".into(),
            state: "pending".into(),
            auth_url: verification_uri.clone(),
            redirect_uri: String::new(),
            user_code: Some(user_code),
            verification_uri: Some(verification_uri),
            message: msg,
            account: None,
        };

        self.flows.lock().unwrap().insert(
            flow_id,
            ActiveFlow {
                status: status.clone(),
                device_code: Some(device_code),
                interval_sec: interval,
                config: cfg,
                meta_dir,
                completed_token: None,
            },
        );
        Ok(status)
    }

    /// Poll an active loopback or device-code login flow.
    /// Returns `(FlowStatus, Option<StoredToken>)` when newly completed so caller can activate the enclave.
    pub fn poll_flow(&self, flow_id: &str) -> Result<(FlowStatus, Option<StoredToken>), String> {
        let maybe_device = {
            let mut g = self.flows.lock().unwrap();
            let f = g.get_mut(flow_id).ok_or_else(|| format!("Unknown login flow '{}'", flow_id))?;
            if f.status.kind != "device" || f.status.state != "pending" {
                let tok = f.completed_token.take();
                return Ok((f.status.clone(), tok));
            }
            (f.config.clone(), f.device_code.clone(), f.meta_dir.clone(), f.interval_sec)
        };

        let (cfg, dev_code_opt, meta_dir, _interval) = maybe_device;
        let Some(dev_code) = dev_code_opt else {
            return Err("Missing device code".into());
        };

        let mut form = format!(
            "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&client_id={}&device_code={}",
            pct_encode(&cfg.client_id),
            pct_encode(&dev_code)
        );
        if !cfg.client_secret.is_empty() {
            form.push_str(&format!("&client_secret={}", pct_encode(&cfg.client_secret)));
        }

        let res = crate::net::agent().post(&cfg.token_endpoint)
            .set("Content-Type", "application/x-www-form-urlencoded")
            .send_string(&form);

        match res {
            Ok(resp) => {
                let val: serde_json::Value = resp.into_json().map_err(|e| e.to_string())?;
                let tok = finalize_token_response(&cfg, &meta_dir, &val)?;
                let pub_sum = PublicAccountSummary::from(&tok);
                let mut g = self.flows.lock().unwrap();
                if let Some(f) = g.get_mut(flow_id) {
                    f.status.state = "completed".into();
                    f.status.message = format!("Signed in as {}", tok.email);
                    f.status.account = Some(pub_sum);
                    return Ok((f.status.clone(), Some(tok)));
                }
                Err("Flow disappeared".into())
            }
            Err(ureq::Error::Status(_, resp)) => {
                let body = resp.into_string().unwrap_or_default();
                let val: serde_json::Value = serde_json::from_str(&body).unwrap_or_default();
                let err_code = val["error"].as_str().unwrap_or("unknown");
                let mut g = self.flows.lock().unwrap();
                let f = g.get_mut(flow_id).ok_or("Flow missing")?;
                if err_code == "authorization_pending" || err_code == "slow_down" {
                    Ok((f.status.clone(), None))
                } else {
                    f.status.state = if err_code == "expired_token" { "expired" } else { "error" }.into();
                    f.status.message = format!(
                        "{}: {}",
                        err_code,
                        val["error_description"].as_str().unwrap_or("Authorization failed")
                    );
                    Ok((f.status.clone(), None))
                }
            }
            Err(e) => Err(format!("Device poll transport error: {}", e)),
        }
    }
}

fn run_loopback_listener(
    listener: TcpListener,
    cfg: ProviderConfig,
    meta_dir: PathBuf,
    expected_state: String,
    code_verifier: String,
    redirect_uri: String,
    flow_id: String,
    flows: Arc<Mutex<HashMap<String, ActiveFlow>>>,
) {
    let _ = listener.set_nonblocking(true);
    let deadline = Instant::now() + Duration::from_secs(300);

    loop {
        if let Some(f) = flows.lock().unwrap().get(&flow_id) {
            if f.status.state != "pending" {
                return;
            }
        }
        if Instant::now() > deadline {
            if let Some(f) = flows.lock().unwrap().get_mut(&flow_id) {
                if f.status.state == "pending" {
                    f.status.state = "expired".into();
                    f.status.message = "Sign-in timed out after 5 minutes.".into();
                }
            }
            return;
        }
        match listener.accept() {
            Ok((mut stream, _)) => {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
                let mut reader = BufReader::new(match stream.try_clone() {
                    Ok(s) => s,
                    Err(_) => continue,
                });
                let mut req_line = String::new();
                if reader.read_line(&mut req_line).unwrap_or(0) == 0 {
                    continue;
                }
                let path = req_line.split_whitespace().nth(1).unwrap_or("/");
                if !(path == "/" || path.starts_with("/?") || path.starts_with("/callback")) {
                    let _ = write_callback_html(&mut stream, 404, "Not Found", "Invalid OAuth callback path.");
                    continue;
                }

                let query = path.split_once('?').map(|(_, q)| q).unwrap_or("");
                let params = parse_query(query);
                if let Some(err) = params.get("error") {
                    let desc = params.get("error_description").cloned().unwrap_or_default();
                    let _ = write_callback_html(&mut stream, 400, "Sign-In Cancelled", &format!("{}: {}", err, desc));
                    if let Some(f) = flows.lock().unwrap().get_mut(&flow_id) {
                        f.status.state = "error".into();
                        f.status.message = format!("{}: {}", err, desc);
                    }
                    return;
                }
                let got_state = params.get("state").map(String::as_str).unwrap_or("");
                if got_state != expected_state {
                    let _ = write_callback_html(&mut stream, 400, "State Mismatch", "CSRF state verification failed.");
                    if let Some(f) = flows.lock().unwrap().get_mut(&flow_id) {
                        f.status.state = "error".into();
                        f.status.message = "OAuth state mismatch (rejected)".into();
                    }
                    return;
                }
                let code = params.get("code").cloned().unwrap_or_default();
                if code.is_empty() {
                    let _ = write_callback_html(&mut stream, 400, "Missing Code", "No authorization code returned.");
                    if let Some(f) = flows.lock().unwrap().get_mut(&flow_id) {
                        f.status.state = "error".into();
                        f.status.message = "The provider returned no authorization code.".into();
                    }
                    return;
                }

                match exchange_auth_code(&cfg, &meta_dir, &code, &code_verifier, &redirect_uri) {
                    Ok(tok) => {
                        let _ = write_callback_html(
                            &mut stream,
                            200,
                            "Signed in to Emacs OS",
                            &format!("Authenticated as {}. You can close this browser tab and return to Emacs OS.", tok.email),
                        );
                        let pub_sum = PublicAccountSummary::from(&tok);
                        if let Some(f) = flows.lock().unwrap().get_mut(&flow_id) {
                            f.status.state = "completed".into();
                            f.status.message = format!("Signed in as {}", tok.email);
                            f.status.account = Some(pub_sum);
                            f.completed_token = Some(tok);
                        }
                    }
                    Err(e) => {
                        let _ = write_callback_html(&mut stream, 500, "Token Exchange Failed", &e);
                        if let Some(f) = flows.lock().unwrap().get_mut(&flow_id) {
                            f.status.state = "error".into();
                            f.status.message = e;
                        }
                    }
                }
                return;
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(80));
            }
            Err(_) => return,
        }
    }
}

fn exchange_auth_code(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    code: &str,
    code_verifier: &str,
    redirect_uri: &str,
) -> Result<StoredToken, String> {
    let mut form = format!(
        "grant_type=authorization_code&client_id={}&code={}&redirect_uri={}&code_verifier={}",
        pct_encode(&cfg.client_id),
        pct_encode(code),
        pct_encode(redirect_uri),
        pct_encode(code_verifier)
    );
    if !cfg.client_secret.is_empty() {
        form.push_str(&format!("&client_secret={}", pct_encode(&cfg.client_secret)));
    }
    let resp = crate::net::agent().post(&cfg.token_endpoint)
        .set("Content-Type", "application/x-www-form-urlencoded")
        .send_string(&form)
        .map_err(|e| format!("Token exchange failed: {}", e))?;
    let val: serde_json::Value = resp.into_json().map_err(|e| format!("Invalid token JSON: {}", e))?;
    finalize_token_response(cfg, meta_dir, &val)
}

pub fn refresh_token_if_needed(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    provider: &str,
) -> Result<StoredToken, String> {
    // Refresh tokens may be valid only once: one refresh at a time.
    static REFRESH: Mutex<()> = Mutex::new(());
    let _one = REFRESH.lock().unwrap_or_else(|e| e.into_inner());
    let existing = load_vault(meta_dir)
        .get(provider)
        .cloned()
        .ok_or_else(|| format!("Not signed in to '{}'", provider))?;

    if existing.scope == WEB_SESSION_SCOPE {
        return Err(format!(
            "{} is signed in for web pages only. Add an OAuth client ID in Accounts to sync mail, calendar and files.",
            existing.email
        ));
    }
    let now = Utc::now().timestamp();
    if existing.expires_at_epoch > now + 120 {
        return Ok(existing);
    }
    if existing.refresh_token.is_empty() {
        return Ok(existing);
    }

    let mut form = format!(
        "grant_type=refresh_token&client_id={}&refresh_token={}",
        pct_encode(&cfg.client_id),
        pct_encode(&existing.refresh_token)
    );
    if !cfg.client_secret.is_empty() {
        form.push_str(&format!("&client_secret={}", pct_encode(&cfg.client_secret)));
    }
    let resp = crate::net::agent().post(&cfg.token_endpoint)
        .set("Content-Type", "application/x-www-form-urlencoded")
        .send_string(&form)
        .map_err(|e| format!("Token refresh failed: {}", e))?;
    let val: serde_json::Value = resp.into_json().map_err(|e| e.to_string())?;
    let mut updated = existing.clone();
    if let Some(at) = val["access_token"].as_str() {
        updated.access_token = at.to_string();
    }
    if let Some(rt) = val["refresh_token"].as_str() {
        if !rt.is_empty() {
            updated.refresh_token = rt.to_string();
        }
    }
    let exp_in = val["expires_in"].as_i64().unwrap_or(3600);
    updated.expires_at_epoch = Utc::now().timestamp() + exp_in;
    updated.obtained_at = Utc::now().to_rfc3339();
    let _stores = crate::net::store_guard(meta_dir)?;
    let mut vault = load_vault(meta_dir);
    vault.insert(provider.to_string(), updated.clone());
    save_vault(meta_dir, &vault)?;
    Ok(updated)
}

fn finalize_token_response(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    val: &serde_json::Value,
) -> Result<StoredToken, String> {
    let access_token = val["access_token"]
        .as_str()
        .ok_or("Missing access_token in OAuth response")?
        .to_string();
    let refresh_token = val["refresh_token"].as_str().unwrap_or("").to_string();
    let scope = val["scope"].as_str().unwrap_or(&cfg.scope).to_string();
    let expires_in = val["expires_in"].as_i64().unwrap_or(3600);

    // 1. Decode OIDC id_token JWT payload if present.
    let (mut email, mut display_name, mut subject) = val["id_token"]
        .as_str()
        .and_then(decode_jwt_identity)
        .unwrap_or_default();

    // 2. Fallback to userinfo / Graph /me endpoint if email or display_name is missing.
    if (email.is_empty() || display_name.is_empty()) && !cfg.userinfo_endpoint.is_empty() {
        if let Ok(r) = crate::net::agent().get(&cfg.userinfo_endpoint)
            .set("Authorization", &format!("Bearer {}", access_token))
            .call()
        {
            if let Ok(u) = r.into_json::<serde_json::Value>() {
                if email.is_empty() {
                    email = u["email"]
                        .as_str()
                        .or_else(|| u["mail"].as_str())
                        .or_else(|| u["userPrincipalName"].as_str())
                        .unwrap_or("")
                        .to_string();
                }
                if display_name.is_empty() {
                    display_name = u["name"]
                        .as_str()
                        .or_else(|| u["displayName"].as_str())
                        .unwrap_or("")
                        .to_string();
                }
                if subject.is_empty() {
                    subject = u["sub"]
                        .as_str()
                        .or_else(|| u["id"].as_str())
                        .unwrap_or("")
                        .to_string();
                }
            }
        }
    }

    if email.is_empty() {
        email = format!("user@{}.account", cfg.provider);
    }
    if display_name.is_empty() {
        display_name = email.split('@').next().unwrap_or("User").to_string();
    }

    let tok = StoredToken {
        provider: cfg.provider.clone(),
        email,
        display_name,
        subject,
        access_token,
        refresh_token,
        scope,
        expires_at_epoch: Utc::now().timestamp() + expires_in,
        obtained_at: Utc::now().to_rfc3339(),
    };
    let _stores = crate::net::store_guard(meta_dir)?;
    let mut vault = load_vault(meta_dir);
    vault.insert(cfg.provider.clone(), tok.clone());
    save_vault(meta_dir, &vault)?;
    Ok(tok)
}

fn decode_jwt_identity(jwt: &str) -> Option<(String, String, String)> {
    let payload_b64 = jwt.split('.').nth(1)?;
    let bytes = b64url_decode(payload_b64).ok()?;
    let val: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    let email = val["email"]
        .as_str()
        .or_else(|| val["preferred_username"].as_str())
        .or_else(|| val["upn"].as_str())
        .unwrap_or("")
        .to_string();
    let name = val["name"].as_str().unwrap_or("").to_string();
    let sub = val["sub"].as_str().unwrap_or("").to_string();
    Some((email, name, sub))
}

// ---------------------------------------------------------------------------
// Encrypted Enclave Token Vault (Windows DPAPI / Unix 0600 sealed stream)
// ---------------------------------------------------------------------------

fn vault_path(meta_dir: &Path) -> PathBuf {
    meta_dir.join("tokens.vault")
}

pub fn load_vault(meta_dir: &Path) -> HashMap<String, StoredToken> {
    let p = vault_path(meta_dir);
    let Ok(raw) = fs::read(&p) else {
        return HashMap::new();
    };
    let Ok(plain) = unprotect_bytes(meta_dir, &raw) else {
        return HashMap::new();
    };
    serde_json::from_slice(&plain).unwrap_or_default()
}

pub fn save_vault(meta_dir: &Path, map: &HashMap<String, StoredToken>) -> Result<(), String> {
    let plain = serde_json::to_vec(map).map_err(|e| e.to_string())?;
    let sealed = protect_bytes(meta_dir, &plain)?;
    let p = vault_path(meta_dir);
    crate::enclave::atomic_write(&p, &sealed)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

pub fn list_connected_accounts(meta_dir: &Path) -> Vec<PublicAccountSummary> {
    let mut out: Vec<PublicAccountSummary> = load_vault(meta_dir)
        .values()
        .map(PublicAccountSummary::from)
        .collect();
    out.sort_by(|a, b| a.provider.cmp(&b.provider));
    out
}

pub fn disconnect_provider(meta_dir: &Path, provider: &str) -> Result<bool, String> {
    let mut vault = load_vault(meta_dir);
    let removed = vault.remove(provider).is_some();
    save_vault(meta_dir, &vault)?;
    Ok(removed)
}

#[cfg(windows)]
fn protect_bytes(meta_dir: &Path, plain: &[u8]) -> Result<Vec<u8>, String> {
    match dpapi_protect(plain) {
        Ok(mut blob) => {
            let mut out = b"DPAPI1:".to_vec();
            out.append(&mut blob);
            Ok(out)
        }
        Err(_) => Ok(xor_seal(meta_dir, plain)),
    }
}

#[cfg(windows)]
fn unprotect_bytes(meta_dir: &Path, sealed: &[u8]) -> Result<Vec<u8>, String> {
    if let Some(rest) = sealed.strip_prefix(b"DPAPI1:") {
        dpapi_unprotect(rest)
    } else {
        xor_unseal(meta_dir, sealed)
    }
}

#[cfg(not(windows))]
fn protect_bytes(meta_dir: &Path, plain: &[u8]) -> Result<Vec<u8>, String> {
    Ok(xor_seal(meta_dir, plain))
}

#[cfg(not(windows))]
fn unprotect_bytes(meta_dir: &Path, sealed: &[u8]) -> Result<Vec<u8>, String> {
    xor_unseal(meta_dir, sealed)
}

fn xor_seal(meta_dir: &Path, plain: &[u8]) -> Vec<u8> {
    let mut nonce = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut nonce);
    let mut out = b"SEAL1:".to_vec();
    out.extend_from_slice(&nonce);
    let stream = keystream(meta_dir, &nonce, plain.len());
    for (b, k) in plain.iter().zip(stream.iter()) {
        out.push(b ^ k);
    }
    out
}

fn xor_unseal(meta_dir: &Path, sealed: &[u8]) -> Result<Vec<u8>, String> {
    let rest = sealed.strip_prefix(b"SEAL1:").ok_or("Invalid vault header")?;
    if rest.len() < 16 {
        return Err("Truncated vault".into());
    }
    let nonce = &rest[..16];
    let ct = &rest[16..];
    let stream = keystream(meta_dir, nonce, ct.len());
    Ok(ct.iter().zip(stream.iter()).map(|(b, k)| b ^ k).collect())
}

fn keystream(meta_dir: &Path, nonce: &[u8], len: usize) -> Vec<u8> {
    let key_file = meta_dir.join(".vault.key");
    let secret = if let Ok(k) = fs::read(&key_file) {
        k
    } else {
        let mut k = vec![0u8; 32];
        rand::thread_rng().fill_bytes(&mut k);
        let _ = crate::enclave::atomic_write(&key_file, &k);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&key_file, fs::Permissions::from_mode(0o600));
        }
        k
    };
    let mut out = Vec::with_capacity(len);
    let mut counter: u64 = 0;
    while out.len() < len {
        let mut h = Sha256::new();
        h.update(&secret);
        h.update(nonce);
        h.update(counter.to_le_bytes());
        out.extend_from_slice(&h.finalize());
        counter += 1;
    }
    out.truncate(len);
    out
}

#[cfg(windows)]
#[repr(C)]
struct DataBlob {
    cb_data: u32,
    pb_data: *mut u8,
}

#[cfg(windows)]
#[link(name = "crypt32")]
extern "system" {
    fn CryptProtectData(
        p_data_in: *const DataBlob,
        sz_data_descr: *const u16,
        p_optional_entropy: *const DataBlob,
        pv_reserved: *mut core::ffi::c_void,
        p_prompt_struct: *mut core::ffi::c_void,
        dw_flags: u32,
        p_data_out: *mut DataBlob,
    ) -> i32;
    fn CryptUnprotectData(
        p_data_in: *const DataBlob,
        ppsz_data_descr: *mut *mut u16,
        p_optional_entropy: *const DataBlob,
        pv_reserved: *mut core::ffi::c_void,
        p_prompt_struct: *mut core::ffi::c_void,
        dw_flags: u32,
        p_data_out: *mut DataBlob,
    ) -> i32;
}

#[cfg(windows)]
#[link(name = "kernel32")]
extern "system" {
    fn LocalFree(h_mem: *mut core::ffi::c_void) -> *mut core::ffi::c_void;
}

#[cfg(windows)]
fn dpapi_protect(plain: &[u8]) -> Result<Vec<u8>, String> {
    let mut input = plain.to_vec();
    let in_blob = DataBlob {
        cb_data: input.len() as u32,
        pb_data: input.as_mut_ptr(),
    };
    let mut out_blob = DataBlob {
        cb_data: 0,
        pb_data: std::ptr::null_mut(),
    };
    let ok = unsafe {
        CryptProtectData(
            &in_blob,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            0x01, // CRYPTPROTECT_UI_FORBIDDEN
            &mut out_blob,
        )
    };
    if ok == 0 || out_blob.pb_data.is_null() {
        return Err("DPAPI CryptProtectData failed".into());
    }
    let slice = unsafe { std::slice::from_raw_parts(out_blob.pb_data, out_blob.cb_data as usize) }.to_vec();
    unsafe {
        LocalFree(out_blob.pb_data as *mut core::ffi::c_void);
    }
    Ok(slice)
}

#[cfg(windows)]
fn dpapi_unprotect(cipher: &[u8]) -> Result<Vec<u8>, String> {
    let mut input = cipher.to_vec();
    let in_blob = DataBlob {
        cb_data: input.len() as u32,
        pb_data: input.as_mut_ptr(),
    };
    let mut out_blob = DataBlob {
        cb_data: 0,
        pb_data: std::ptr::null_mut(),
    };
    let ok = unsafe {
        CryptUnprotectData(
            &in_blob,
            std::ptr::null_mut(),
            std::ptr::null(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            0x01,
            &mut out_blob,
        )
    };
    if ok == 0 || out_blob.pb_data.is_null() {
        return Err("DPAPI CryptUnprotectData failed".into());
    }
    let slice = unsafe { std::slice::from_raw_parts(out_blob.pb_data, out_blob.cb_data as usize) }.to_vec();
    unsafe {
        LocalFree(out_blob.pb_data as *mut core::ffi::c_void);
    }
    Ok(slice)
}

/// Record that the user signed in to PROVIDER's web pages in the isolated
/// browser.  Nothing verifies EMAIL, and no API access comes with it.
pub fn store_webview_account(
    meta_dir: &Path,
    provider: &str,
    email: &str,
    display_name: &str,
) -> Result<StoredToken, String> {
    let clean_email = email.trim();
    if !clean_email.contains('@') {
        return Err("Enter a valid email address".into());
    }
    let disp = if display_name.trim().is_empty() {
        clean_email.split('@').next().unwrap_or("User").to_string()
    } else {
        display_name.trim().to_string()
    };
    let tok = StoredToken {
        provider: provider.to_string(),
        email: clean_email.to_string(),
        display_name: disp,
        subject: format!("enclave-webview:{}", clean_email),
        access_token: "enclave-webview-session".to_string(),
        refresh_token: String::new(),
        scope: WEB_SESSION_SCOPE.to_string(),
        expires_at_epoch: Utc::now().timestamp() + 86400 * 30,
        obtained_at: Utc::now().to_rfc3339(),
    };
    let mut vault = load_vault(meta_dir);
    vault.insert(provider.to_string(), tok.clone());
    save_vault(meta_dir, &vault)?;
    Ok(tok)
}

fn write_callback_html(stream: &mut std::net::TcpStream, status: u16, title: &str, msg: &str) -> std::io::Result<()> {
    // MSG can repeat what came in the request.
    let msg = msg.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    let body = format!(
        "<!doctype html><html><head><meta charset='utf-8'><title>{}</title>\
         <style>body{{background:#0b121b;color:#e6edf3;font-family:'Segoe UI',Inter,sans-serif;\
         display:flex;align-items:center;justify-content:center;height:100vh;margin:0;}}\
         .card{{background:#152030;border:1px solid #243244;border-radius:12px;padding:28px 36px;max-width:440px;text-align:center;}}\
         h1{{color:#e5b54f;font-size:20px;margin:0 0 10px 0;}}p{{color:#8797ab;line-height:1.5;margin:0;}}</style>\
         </head><body><div class='card'><h1>{}</h1><p>{}</p></div>\
         <script>setTimeout(function(){{try{{window.close();}}catch(e){{}}}},350);</script></body></html>",
        title, title, msg
    );
    let reason = if status == 200 { "OK" } else { "Error" };
    let hdr = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        status,
        reason,
        body.len()
    );
    stream.write_all(hdr.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    stream.flush()
}

fn parse_query(q: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for pair in q.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            map.insert(pct_decode(k), pct_decode(v));
        }
    }
    map
}

pub fn pct_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

fn pct_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v);
                i += 3;
                continue;
            }
            out.push(bytes[i]);
            i += 1;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

pub fn b64url(bytes: &[u8]) -> String {
    const TBL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity((bytes.len() * 4 + 2) / 3);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TBL[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TBL[((triple >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(TBL[((triple >> 6) & 0x3F) as usize] as char);
        }
        if chunk.len() > 2 {
            out.push(TBL[(triple & 0x3F) as usize] as char);
        }
    }
    out
}

pub fn b64url_decode(input: &str) -> Result<Vec<u8>, String> {
    let std_b64 = input.replace('-', "+").replace('_', "/");
    crate::mail::b64_decode(&std_b64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_loopback_pkce_end_to_end_and_vault_roundtrip() {
        // Spin up a local mock OAuth2 token server
        let token_srv = TcpListener::bind("127.0.0.1:0").unwrap();
        let tport = token_srv.local_addr().unwrap().port();
        let payload_json = serde_json::json!({"email": "ada@contoso.test", "name": "Ada Lovelace", "sub": "sub-1"}).to_string();
        let fake_jwt = format!("eyJhbGciOiJub25lIn0.{}.sig", b64url(payload_json.as_bytes()));
        let token_resp_body = serde_json::json!({
            "access_token": "tok-access-123",
            "refresh_token": "tok-refresh-456",
            "expires_in": 3600,
            "id_token": fake_jwt,
            "scope": "openid email User.Read"
        })
        .to_string();

        std::thread::spawn(move || {
            if let Ok((mut s, _)) = token_srv.accept() {
                let _ = s.set_read_timeout(Some(Duration::from_millis(100)));
                let mut buf = [0u8; 4096];
                let _ = std::io::Read::read(&mut s, &mut buf);
                let _ = std::io::Read::read(&mut s, &mut buf);
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    token_resp_body.len(),
                    token_resp_body
                );
                let _ = s.write_all(resp.as_bytes());
                let _ = s.flush();
                let _ = s.shutdown(std::net::Shutdown::Write);
                std::thread::sleep(Duration::from_millis(50));
            }
        });

        let dir = tempdir().unwrap();
        let mgr = OAuthManager::new();
        let cfg = ProviderConfig {
            provider: "microsoft".into(),
            label: "Microsoft Test".into(),
            client_id: "test-client-id".into(),
            client_secret: String::new(),
            tenant: "common".into(),
            auth_endpoint: format!("http://127.0.0.1:{}/authorize", tport),
            token_endpoint: format!("http://127.0.0.1:{}/token", tport),
            device_endpoint: String::new(),
            userinfo_endpoint: String::new(),
            scope: "openid email User.Read".into(),
        };

        let st = mgr.start_loopback_login(cfg, dir.path().to_path_buf(), Some("ada@contoso.test")).unwrap();
        assert_eq!(st.state, "pending");
        assert!(st.auth_url.contains("login_hint=ada%40contoso.test"));
        let state_param = st.auth_url.split("state=").nth(1).unwrap().split('&').next().unwrap();

        // Simulate browser redirect hitting the daemon's loopback callback listener
        let cb_url = format!(
            "{}?code=authcode999&state={}",
            st.redirect_uri.replace("localhost", "127.0.0.1"),
            state_param
        );
        let cb_res = ureq::get(&cb_url).call().unwrap();
        assert_eq!(cb_res.status(), 200);

        // Wait briefly for thread to finalize vault write
        std::thread::sleep(Duration::from_millis(80));
        let (polled, tok_opt) = mgr.poll_flow(&st.flow_id).unwrap();
        assert_eq!(polled.state, "completed");
        let tok = tok_opt.unwrap();
        assert_eq!(tok.email, "ada@contoso.test");
        assert_eq!(tok.display_name, "Ada Lovelace");

        // Verify encrypted vault persisted on disk and reloads cleanly (never stores plaintext token)
        let raw_vault = fs::read(dir.path().join("tokens.vault")).unwrap();
        assert!(!String::from_utf8_lossy(&raw_vault).contains("tok-access-123"));
        let accts = list_connected_accounts(dir.path());
        assert_eq!(accts.len(), 1);
        assert_eq!(accts[0].email, "ada@contoso.test");
    }
}
