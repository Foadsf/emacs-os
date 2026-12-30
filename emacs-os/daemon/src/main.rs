mod apps;
mod archive;
mod assistant;
mod calc;
mod calendar;
mod cloud;
#[cfg(any(windows, test))]
mod console;
mod enclave;
mod mail;
mod metadata;
mod music;
mod net;
mod oauth;
mod office;
mod pdf;
mod pictures;
mod productivity;
mod search;
mod tags;
mod webview;

#[cfg(target_env = "musl")]
#[global_allocator]
static ALLOCATOR: mimalloc::MiMalloc = mimalloc::MiMalloc;

use chrono::Utc;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Instant;

const VERSION: &str = env!("CARGO_PKG_VERSION");

struct DaemonState {
    started_at: Instant,
    enclave: enclave::EnclaveManager,
    clipboard: productivity::ClipboardStore,
    diagnostics: productivity::DiagnosticsLog,
    apps: apps::AppSupervisor,
    assistant: assistant::AssistantEngine,
    oauth: oauth::OAuthManager,
    webview: webview::WebViewManager,
    auth_webviews: HashMap<String, String>,
    pictures: pictures::PictureStudio,
    pdfs: pdf::PdfStudio,
    music: music::MusicPlayer,
    token: String,
}

#[derive(Deserialize)]
struct RpcRequest {
    #[allow(dead_code)]
    jsonrpc: Option<String>,
    id: Option<Value>,
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Serialize)]
struct RpcResponse {
    jsonrpc: &'static str,
    id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<RpcError>,
}

#[derive(Serialize)]
struct RpcError {
    code: i32,
    message: String,
}

fn generate_token() -> String {
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{:02x}", b)).collect()
}

fn default_data_dir() -> PathBuf {
    if let Ok(d) = std::env::var("EMACS_OS_DATA") {
        if !d.trim().is_empty() {
            return PathBuf::from(d);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let portable = dir.join("emacs-os-data");
            if std::fs::create_dir_all(&portable).is_ok() {
                return portable;
            }
        }
    }
    std::env::temp_dir().join("emacs-os-data")
}

fn main() {
    #[cfg(windows)]
    keep_pipes_private();
    let args: Vec<String> = std::env::args().collect();
    #[cfg(windows)]
    if args.get(1).is_some_and(|a| a == "--console") {
        std::process::exit(console::run(&args[2..]).unwrap_or_else(|e| {
            println!("{e}");
            1
        }));
    }
    let mut data_dir: Option<PathBuf> = None;
    let mut parent_pid: Option<u32> = None;
    let mut selftest = false;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--print-version" | "--version" => {
                println!("{}", VERSION);
                return;
            }
            "--selftest" => {
                selftest = true;
            }
            "--data-dir" if i + 1 < args.len() => {
                i += 1;
                data_dir = Some(PathBuf::from(&args[i]));
            }
            "--parent-pid" if i + 1 < args.len() => {
                i += 1;
                parent_pid = args[i].parse().ok();
            }
            _ => {}
        }
        i += 1;
    }

    let root = data_dir.unwrap_or_else(default_data_dir);
    if selftest {
        match run_selftest(&root) {
            Ok(msg) => {
                println!("{}", msg);
                return;
            }
            Err(e) => {
                eprintln!("SELFTEST FAILED: {}", e);
                std::process::exit(1);
            }
        }
    }

    let state = match init_state(root) {
        Ok(s) => Arc::new(Mutex::new(s)),
        Err(e) => {
            eprintln!("Failed to initialize daemon: {}", e);
            std::process::exit(1);
        }
    };

    let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
    let port = listener.local_addr().unwrap().port();
    let token = state.lock().unwrap().token.clone();

    // Single-line JSON handshake on stdout for Emacs client.
    println!(
        "{}",
        json!({
            "port": port,
            "token": token,
            "version": VERSION,
            "pid": std::process::id()
        })
    );
    let _ = std::io::stdout().flush();

    if let Some(ppid) = parent_pid {
        webview::remove_abandoned_profiles();
        let (st1, st2) = (Arc::clone(&state), Arc::clone(&state));
        std::thread::spawn(move || {
            wait_for_end_of_input();
            end_service(&st1);
        });
        std::thread::spawn(move || {
            wait_for_end_of_parent(ppid);
            end_service(&st2);
        });
    }

    for stream in listener.incoming().flatten() {
        let st = Arc::clone(&state);
        std::thread::spawn(move || handle_connection(stream, st));
    }
}

fn init_state(root: PathBuf) -> Result<DaemonState, String> {
    let enclave = enclave::EnclaveManager::new(root.clone())?;
    let apps = apps::AppSupervisor::new(&root)?;
    let mut diagnostics = productivity::DiagnosticsLog::new();
    diagnostics.record("info", "daemon", "Emacs OS daemon initialized");
    Ok(DaemonState {
        started_at: Instant::now(),
        enclave,
        clipboard: productivity::ClipboardStore::new(),
        diagnostics,
        apps,
        assistant: assistant::AssistantEngine::new(),
        oauth: oauth::OAuthManager::new(),
        webview: webview::WebViewManager::new(),
        auth_webviews: HashMap::new(),
        pictures: pictures::PictureStudio::new(),
        pdfs: pdf::PdfStudio::new(),
        music: music::MusicPlayer::new(),
        token: generate_token(),
    })
}

fn run_selftest(root: &PathBuf) -> Result<String, String> {
    let mut st = init_state(root.clone())?;
    let eval = calc::evaluate("12.5 A/dm2 to mA/cm2")?;
    if (eval.value - 125.0).abs() > 1e-6 {
        return Err("Calc self-test mismatch".into());
    }
    let files_dir = st.enclave.active_files_dir()?;
    let db = st.enclave.active_meta_dir()?.join("search.db");
    let idx = search::SearchIndex::open(&db)?;
    let indexed = idx.rebuild(&files_dir)?;
    let hits = idx.query("Emacs", 5)?;
    let _ = st.clipboard.push("selftest-clip");
    Ok(json!({
        "ok": true,
        "version": VERSION,
        "indexed_files": indexed,
        "search_hits": hits.len(),
        "calc_check": eval.formatted
    })
    .to_string())
}

/// Every program started from here gets a copy of each handle that can be inherited.  Emacs waits
/// for the last copy of its pipes to close, so one in a program that stays open would freeze it.
#[cfg(windows)]
fn keep_pipes_private() {
    use windows_sys::Win32::Foundation::{SetHandleInformation, HANDLE_FLAG_INHERIT};
    use windows_sys::Win32::System::Console::{GetStdHandle, STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE};
    for which in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
        unsafe { SetHandleInformation(GetStdHandle(which), HANDLE_FLAG_INHERIT, 0) };
    }
}

/// Close the web windows, wipe what they stored for this session and exit.
fn end_service(state: &Mutex<DaemonState>) -> ! {
    let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
    st.webview.clear_session();
    std::process::exit(0)
}

/// Emacs closes the input of the service when it quits.
fn wait_for_end_of_input() {
    let mut buf = [0u8; 64];
    loop {
        match std::io::stdin().read(&mut buf) {
            Ok(0) => return,
            Err(e) if e.kind() != std::io::ErrorKind::Interrupted => return,
            _ => {}
        }
    }
}

/// However Emacs ends.
#[cfg(unix)]
fn wait_for_end_of_parent(ppid: u32) {
    loop {
        std::thread::sleep(std::time::Duration::from_secs(2));
        // Signal 0 only checks that the process exists.
        let gone = unsafe { libc::kill(ppid as i32, 0) } != 0
            && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
        if gone {
            return;
        }
    }
}

#[cfg(windows)]
fn wait_for_end_of_parent(ppid: u32) {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Threading::{OpenProcess, WaitForSingleObject, INFINITE, PROCESS_SYNCHRONIZE};
    unsafe {
        let parent = OpenProcess(PROCESS_SYNCHRONIZE, 0, ppid);
        if !parent.is_null() {
            WaitForSingleObject(parent, INFINITE);
            CloseHandle(parent);
        }
    }
}

/// Whether the `Host` header names this computer, and not a name that only begins like it.
fn is_loopback_host(host: &str) -> bool {
    let name = match host.rsplit_once(':') {
        Some((name, port)) if port.bytes().all(|b| b.is_ascii_digit()) => name,
        _ => host,
    };
    name == "127.0.0.1" || name.eq_ignore_ascii_case("localhost")
}

fn handle_connection(mut stream: TcpStream, state: Arc<Mutex<DaemonState>>) {
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(10)));
    let mut reader = BufReader::new(match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });

    let mut request_line = String::new();
    if reader.read_line(&mut request_line).unwrap_or(0) == 0 {
        return;
    }
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let path = parts.next().unwrap_or("");

    let mut content_len: usize = 0;
    let mut host_ok = false;
    let mut provided_token = String::new();

    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap_or(0) == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            break;
        }
        if let Some((k, v)) = trimmed.split_once(':') {
            let kl = k.trim().to_ascii_lowercase();
            let val = v.trim();
            if kl == "content-length" {
                content_len = val.parse().unwrap_or(0);
            } else if kl == "host" {
                host_ok = is_loopback_host(val);
            } else if kl == "x-emacsos-token" {
                provided_token = val.to_string();
            }
        }
    }

    if !host_ok {
        write_http(&mut stream, 403, &json!({"error": "Forbidden Host"}).to_string());
        return;
    }

    let expected_token = lock(&state).token.clone();
    if provided_token != expected_token {
        write_http(&mut stream, 401, &json!({"error": "Unauthorized"}).to_string());
        return;
    }

    if method != "POST" || path != "/rpc" {
        write_http(&mut stream, 404, &json!({"error": "Not found"}).to_string());
        return;
    }

    if content_len > 8 * 1024 * 1024 {
        write_http(&mut stream, 413, &json!({"error": "Payload too large"}).to_string());
        return;
    }

    let mut body = vec![0u8; content_len];
    if reader.read_exact(&mut body).is_err() {
        write_http(&mut stream, 400, &json!({"error": "Incomplete body"}).to_string());
        return;
    }

    let req: RpcRequest = match serde_json::from_slice(&body) {
        Ok(r) => r,
        Err(e) => {
            write_http(&mut stream, 400, &json!({"error": format!("Invalid JSON: {}", e)}).to_string());
            return;
        }
    };

    let id = req.id.unwrap_or(Value::Null);
    let resp = dispatch_rpc(&state, &req.method, &req.params, id);
    let resp_json = serde_json::to_string(&resp).unwrap_or_else(|_| "{}".to_string());
    write_http(&mut stream, 200, &resp_json);
}

fn write_http(stream: &mut TcpStream, status: u16, body: &str) {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        413 => "Payload Too Large",
        _ => "Error",
    };
    let header = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        status,
        reason,
        body.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(body.as_bytes());
    let _ = stream.flush();
}

type RpcResult = Result<Value, (i32, String)>;

fn lock(state: &Mutex<DaemonState>) -> MutexGuard<'_, DaemonState> {
    // A request that panicked must not take all later ones down with it.
    state.lock().unwrap_or_else(|e| e.into_inner())
}

fn string_list(v: &Value) -> Vec<String> {
    v.as_array().into_iter().flatten().filter_map(|x| x.as_str().map(String::from)).collect()
}

fn dispatch_rpc(state: &Arc<Mutex<DaemonState>>, method: &str, params: &Value, id: Value) -> RpcResponse {
    let run = || match dispatch_network(state, method, params) {
        Some(res) => res,
        None => {
            let mut st = lock(state);
            let _stores = net::lock_stores();
            dispatch_state(&mut st, method, params)
        }
    };
    // A damaged file can trip an assertion in one of the format libraries.
    let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(run))
        .unwrap_or_else(|_| Err((-32603, format!("Internal error in {}", method))));
    if let Err((code, message)) = &res {
        if *code != -32002 {
            lock(state).diagnostics.record("error", method, message);
        }
    }
    let (result, error) = match res {
        Ok(v) => (Some(v), None),
        Err((code, message)) => (None, Some(RpcError { code, message })),
    };
    RpcResponse { jsonrpc: "2.0", id, result, error }
}

/// Methods that wait for a server.  They take the state lock only to collect
/// what they need, so that the rest of the application stays responsive.
/// Returns None for all other methods.
fn dispatch_network(state: &Arc<Mutex<DaemonState>>, method: &str, params: &Value) -> Option<RpcResult> {
    let text = |key: &str| params[key].as_str().unwrap_or("");
    let provider = params["provider"].as_str().unwrap_or("microsoft");
    let eps = cloud::ApiEndpoints::default();
    let account = || -> Result<(oauth::ProviderConfig, PathBuf), String> {
        let st = lock(state);
        Ok((st.oauth.resolve_provider(&st.enclave.data_root, provider)?, st.enclave.active_meta_dir()?))
    };
    let user_path = |rel: &str| lock(state).enclave.resolve_user_path(rel);
    let meta_dir = || lock(state).enclave.active_meta_dir();
    let mail_account = |meta: &std::path::Path| -> Result<mail::MailAccount, String> {
        let _stores = net::store_guard(meta)?;
        let id = text("account_id");
        mail::load_accounts(meta)
            .into_iter()
            .find(|a| a.id == id || a.email == id)
            .ok_or_else(|| "This mail account does not exist any more".to_string())
    };
    let confirmed = params["confirmed"].as_bool().unwrap_or(false);

    let (code, res): (i32, Result<Value, String>) = match method {
        "system.update.check" => (
            -32030,
            apps::check_github_update(params["repo"].as_str().unwrap_or("Foadsf/emacs-os"), VERSION),
        ),
        "system.update.stage" => {
            let root = lock(state).enclave.data_root.clone();
            (-32033, apps::stage_verified_update(&root, text("binary_url"), text("sums_url"), text("asset_name")))
        }
        "auth.oauth.start_device" => (
            -32061,
            account().and_then(|(cfg, meta)| {
                let oauth = lock(state).oauth.clone();
                oauth.start_device_login(cfg, meta).map(|f| json!(f))
            }),
        ),
        "auth.oauth.poll" => {
            let oauth = lock(state).oauth.clone();
            (-32062, oauth.poll_flow(text("flow_id")).map(|(flow, tok)| finish_poll(state, params, flow, tok)))
        }
        "cloud.sync_all" => (
            -32063,
            account().and_then(|(cfg, meta)| cloud::sync_all(&cfg, &meta, &eps).map(|r| json!(r))),
        ),
        "cloud.drive.list" => (
            -32064,
            account().and_then(|(cfg, meta)| {
                cloud::list_drive(&cfg, &meta, params["folder_id"].as_str(), &eps).map(|items| json!(items))
            }),
        ),
        "cloud.drive.download" => (
            -32065,
            account().and_then(|(cfg, meta)| {
                let dst = user_path(text("dest_rel"))?;
                let n = cloud::download_drive_file(&cfg, &meta, text("item_id"), &dst, &eps)?;
                Ok(json!({"saved": text("dest_rel"), "bytes": n}))
            }),
        ),
        "cloud.drive.upload" => (
            -32066,
            account().and_then(|(cfg, meta)| {
                let rel = text("rel_path");
                let src = user_path(rel)?;
                let name = params["remote_name"].as_str().unwrap_or(rel);
                let rid = cloud::upload_drive_file(&cfg, &meta, &src, name, &eps)?;
                Ok(json!({"uploaded": true, "remote_id": rid}))
            }),
        ),
        "cloud.mail.send" | "mail.send_smtp" if !confirmed => {
            (-32010, Err("Mail is only sent after the user confirmed it".into()))
        }
        "cloud.mail.send" => (
            -32067,
            account().and_then(|(cfg, meta)| {
                let from = oauth::load_vault(&meta).get(provider).map(|t| t.email.clone()).unwrap_or_default();
                mail::send_draft(&meta, text("id"), &from, |msg| {
                    cloud::send_mail(&cfg, &meta, &mail::build_mime(&meta, &from, msg)?, &eps)
                })?;
                Ok(json!({"sent": true}))
            }),
        ),
        "mail.send_smtp" => (
            -32067,
            meta_dir().and_then(|meta| {
                let acc = mail_account(&meta)?;
                mail::send_draft(&meta, text("id"), &acc.email, |msg| {
                    mail::send_smtp(&meta, &acc, text("password"), msg)
                })?;
                Ok(json!({"sent": true}))
            }),
        ),
        "mail.sync_imap" => (
            -32068,
            meta_dir().and_then(|meta| {
                let acc = mail_account(&meta)?;
                let limit = params["limit"].as_u64().unwrap_or(25) as usize;
                let n = mail::sync_imap_inbox(&meta, &acc, text("password"), limit)?;
                Ok(json!({"imported": n}))
            }),
        ),
        "widgets.weather" => {
            let policy = productivity::load_policy(&lock(state).enclave.data_root);
            let lat = params["lat"].as_f64().unwrap_or(52.37);
            let lon = params["lon"].as_f64().unwrap_or(4.90);
            let place = params["location"].as_str().unwrap_or("Amsterdam");
            (-32010, productivity::fetch_weather(lat, lon, place, &policy).map(|w| json!(w)))
        }
        "widgets.places" => {
            let policy = productivity::load_policy(&lock(state).enclave.data_root);
            (-32010, productivity::find_places(text("name"), &policy).map(|p| json!(p)))
        }
        "apps.install" => {
            let root = lock(state).apps.apps_root.clone();
            (-32031, apps::install(&root, text("app_id"), apps::GITHUB_API).map(|r| json!(r)))
        }
        "assistant.query" => {
            let reply = lock(state).assistant.handle_query(text("query"));
            // Only a query that nothing built in answers goes to the model.
            let reply = if reply.unanswered { assistant::ask_model(text("query")).unwrap_or(reply) } else { reply };
            (-32000, Ok(json!(reply)))
        }
        _ => return None,
    };
    Some(res.map_err(|e| if e == "SESSION_LOCKED" { map_lock_err(e) } else { (code, e) }))
}

/// Act on a sign-in that has ended: activate the account, put its window away.
fn finish_poll(
    state: &Mutex<DaemonState>,
    params: &Value,
    flow: oauth::FlowStatus,
    token: Option<oauth::StoredToken>,
) -> Value {
    let mut st = lock(state);
    let fid = flow.flow_id.clone();
    if let Some(tok) = token {
        if let Some(wid) = st.auth_webviews.remove(&fid) {
            st.webview.park_or_close(&wid);
        }
        let remember = params["remember"].as_bool().unwrap_or(false);
        if st.enclave.signin(&tok.email, Some(&tok.display_name), remember).is_ok() {
            if let Ok(meta) = st.enclave.active_meta_dir() {
                let _stores = net::lock_stores();
                let mut v = oauth::load_vault(&meta);
                v.insert(tok.provider.clone(), tok);
                let _ = oauth::save_vault(&meta, &v);
            }
        }
    } else if matches!(flow.state.as_str(), "error" | "expired" | "cancelled") {
        if let Some(wid) = st.auth_webviews.remove(&fid) {
            st.webview.close(&wid);
        }
    }
    json!(flow)
}

fn dispatch_state(st: &mut DaemonState, method: &str, params: &Value) -> RpcResult {
    match method {
        "system.health" => Ok(json!({
            "ok": true,
            "version": VERSION,
            "pid": std::process::id(),
            "uptime_seconds": st.started_at.elapsed().as_secs()
        })),
        "system.metrics" => {
            let ws_bytes = st
                .enclave
                .active_files_dir()
                .map(|d| apps::dir_size_bytes(&d))
                .unwrap_or(0);
            Ok(json!(apps::WorkspaceMetrics {
                daemon_pid: std::process::id(),
                uptime_seconds: st.started_at.elapsed().as_secs(),
                workspace_bytes: ws_bytes,
                platform: std::env::consts::OS.to_string(),
                arch: std::env::consts::ARCH.to_string(),
            }))
        }
        "system.policy.get" => Ok(json!(productivity::load_policy(&st.enclave.data_root))),
        "system.diagnostics.list" => Ok(json!(st.diagnostics.list())),
        "system.diagnostics.clear" => {
            st.diagnostics.clear();
            Ok(json!({"cleared": true}))
        }
        // OAuth2 PKCE, Mail, Calendar/ICS, Cloud Sync
        // First-class Microsoft, Google & Custom OIDC OAuth2 + Encrypted Vault
        "auth.providers.list" => {
            let list = st.oauth.load_provider_configs(&st.enclave.data_root);
            let sanitized: Vec<Value> = list
                .into_iter()
                .map(|c| {
                    json!({
                        "provider": c.provider,
                        "label": c.label,
                        "client_id": c.client_id,
                        "has_client_secret": !c.client_secret.is_empty(),
                        "tenant": c.tenant,
                        "auth_endpoint": c.auth_endpoint,
                        "token_endpoint": c.token_endpoint,
                        "device_endpoint": c.device_endpoint,
                        "scope": c.scope,
                        "configured": !c.client_id.trim().is_empty()
                    })
                })
                .collect();
            Ok(json!(sanitized))
        }
        "auth.providers.save" => {
            let prov = params["provider"].as_str().unwrap_or("microsoft").to_ascii_lowercase();
            let cid = params["client_id"].as_str().unwrap_or("");
            let csec = params["client_secret"].as_str().unwrap_or("");
            let tenant = params["tenant"].as_str().unwrap_or("common");
            let mut cfg = match prov.as_str() {
                "microsoft" => oauth::ProviderConfig::microsoft_default(cid, tenant),
                "google" => oauth::ProviderConfig::google_default(cid, csec),
                _ => oauth::ProviderConfig {
                    provider: prov.clone(),
                    label: params["label"].as_str().unwrap_or("Custom OIDC").to_string(),
                    client_id: cid.trim().to_string(),
                    client_secret: csec.trim().to_string(),
                    tenant: tenant.to_string(),
                    auth_endpoint: params["auth_endpoint"].as_str().unwrap_or("").to_string(),
                    token_endpoint: params["token_endpoint"].as_str().unwrap_or("").to_string(),
                    device_endpoint: params["device_endpoint"].as_str().unwrap_or("").to_string(),
                    userinfo_endpoint: params["userinfo_endpoint"].as_str().unwrap_or("").to_string(),
                    scope: params["scope"].as_str().unwrap_or("openid email profile").to_string(),
                },
            };
            if let Some(sc) = params["scope"].as_str() {
                if !sc.trim().is_empty() {
                    cfg.scope = sc.trim().to_string();
                }
            }
            st.oauth
                .save_provider_config(&st.enclave.data_root, cfg)
                .map(|l| json!({"saved": true, "providers": l.len()}))
                .map_err(map_lock_err)
        }
        "auth.status" => {
            let accounts = st
                .enclave
                .active_meta_dir()
                .map(|m| oauth::list_connected_accounts(&m))
                .unwrap_or_default();
            Ok(json!({
                "active_session": st.enclave.active_session().ok(),
                "accounts": accounts
            }))
        }
        "auth.oauth.start_loopback" | "auth.oauth.start_embedded" => {
            let prov = params["provider"].as_str().unwrap_or("microsoft");
            let open_embedded = params["open_embedded"]
                .as_bool()
                .or_else(|| params["open_browser"].as_bool())
                .unwrap_or(true);
            let login_hint = params["login_hint"].as_str().or_else(|| params["email"].as_str());
            let remember = params["remember"].as_bool().unwrap_or(false);
            let embed_opts = webview::EmbedOptions {
                parent_hwnd: params["parent_hwnd"].as_u64(),
                x: params["x"].as_i64().map(|v| v as i32),
                y: params["y"].as_i64().map(|v| v as i32),
                width: params["width"].as_i64().map(|v| v as i32),
                height: params["height"].as_i64().map(|v| v as i32),
                is_auth: true,
                remember,
            };
            match (
                st.oauth.resolve_provider(&st.enclave.data_root, prov),
                st.enclave.active_meta_dir(),
            ) {
                (Ok(cfg), Ok(meta)) => match st.oauth.start_loopback_login(cfg, meta.clone(), login_hint) {
                    Ok(mut flow) => {
                        let mut wv_id: Option<String> = None;
                        let mut wv_backend: Option<String> = None;
                        if open_embedded {
                            let title = format!("Sign in to Emacs OS ({})", prov);
                            match st.webview.open_embedded(&flow.auth_url, Some(&title), &meta, embed_opts) {
                                Ok(sess) => {
                                    st.auth_webviews.insert(flow.flow_id.clone(), sess.id.clone());
                                    wv_id = Some(sess.id);
                                    wv_backend = Some(sess.backend);
                                }
                                Err(e) => {
                                    let _ = st.oauth.cancel_flow(&flow.flow_id);
                                    return Err((-32060, e));
                                }
                            }
                        }
                        if wv_id.is_some() {
                            flow.message = format!(
                                "Sign-in open inside isolated Emacs OS WebView ({})",
                                wv_backend.as_deref().unwrap_or("enclave")
                            );
                        }
                        let mut out = json!(flow);
                        if let Some(obj) = out.as_object_mut() {
                            obj.insert("webview_id".into(), json!(wv_id));
                            obj.insert("webview_backend".into(), json!(wv_backend));
                            obj.insert("remember".into(), json!(remember));
                        }
                        Ok(out)
                    }
                    Err(e) => Err((-32060, e)),
                },
                (Err(e), _) | (_, Err(e)) => Err((-32060, e)),
            }
        }
        "auth.oauth.cancel" => {
            let fid = params["flow_id"].as_str().unwrap_or("");
            let cancelled = st.oauth.cancel_flow(fid);
            let mut closed = false;
            if let Some(wid) = st.auth_webviews.remove(fid) {
                closed = st.webview.close(&wid);
            }
            Ok(json!({"cancelled": cancelled, "webview_closed": closed}))
        }
        "auth.webview.start_google" => {
            let email = params["email"].as_str().unwrap_or("").trim();
            let remember = params["remember"].as_bool().unwrap_or(false);
            let embed_opts = webview::EmbedOptions {
                parent_hwnd: params["parent_hwnd"].as_u64(),
                x: params["x"].as_i64().map(|v| v as i32),
                y: params["y"].as_i64().map(|v| v as i32),
                width: params["width"].as_i64().map(|v| v as i32),
                height: params["height"].as_i64().map(|v| v as i32),
                is_auth: true,
                remember,
            };
            let url = if email.contains('@') {
                format!(
                    "https://accounts.google.com/ServiceLogin?Email={}&continue=https%3A%2F%2Fmyaccount.google.com%2F",
                    oauth::pct_encode(email)
                )
            } else {
                "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fmyaccount.google.com%2F".to_string()
            };
            match st.enclave.active_meta_dir().map_err(map_lock_err) {
                Ok(meta) => st
                    .webview
                    .open_embedded(&url, Some("Sign in to Emacs OS (Google)"), &meta, embed_opts)
                    .map(|s| json!(s))
                    .map_err(|e| (-32060, e)),
                Err(e) => Err(e),
            }
        }
        "auth.webview.complete_google" => {
            let email = params["email"].as_str().unwrap_or("").trim();
            let display = params["display_name"].as_str().unwrap_or("");
            let remember = params["remember"].as_bool().unwrap_or(false);
            let wid = params["webview_id"].as_str();
            if let Some(id_str) = wid {
                st.webview.park_or_close(id_str);
            }
            match st.enclave.signin(email, if display.is_empty() { None } else { Some(display) }, remember) {
                Ok(_sess) => match st.enclave.active_meta_dir() {
                    Ok(meta) => oauth::store_webview_account(&meta, "google", email, display)
                        .map(|tok| json!(oauth::PublicAccountSummary::from(&tok)))
                        .map_err(|e| (-32060, e)),
                    Err(e) => Err((-32060, e)),
                },
                Err(e) => Err((-32060, e)),
            }
        }
        "auth.oauth.disconnect" => {
            let prov = params["provider"].as_str().unwrap_or("microsoft");
            st.enclave
                .active_meta_dir()
                .and_then(|m| oauth::disconnect_provider(&m, prov))
                .map(|b| json!({"disconnected": b, "provider": prov}))
                .map_err(map_lock_err)
        }

        // Live Cloud Connectors (Microsoft Graph & Google Workspace APIs)
        "mail.list" => {
            let folder = params["folder"].as_str();
            let query = params["query"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .map(|m| json!(mail::search_messages(&m, folder, query)))
                .map_err(map_lock_err)
        }
        "mail.search" => {
            let folder = params["folder"].as_str();
            let query = params["query"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .map(|m| json!(mail::search_messages(&m, folder, query)))
                .map_err(map_lock_err)
        }
        "mail.draft.save" => {
            let input: mail::DraftInput = serde_json::from_value(params.clone()).unwrap_or_default();
            st.enclave
                .active_meta_dir()
                .and_then(|m| {
                    // Attachments the draft has already, less those the user
                    // removed, and workspace files to add.
                    let keep = string_list(&params["keep_attachments"]);
                    let mut atts: Vec<_> = mail::load_messages(&m)
                        .into_iter()
                        .find(|x| x.id == params["attachments_from"].as_str().unwrap_or(&input.id))
                        .map(|x| x.attachments)
                        .unwrap_or_default();
                    atts.retain(|a| keep.contains(&a.name));
                    for rel in string_list(&params["attach_files"]) {
                        let abs = st.enclave.resolve_user_path(&rel)?;
                        let raw = std::fs::read(&abs).map_err(|e| format!("Cannot attach '{}': {}", rel, e))?;
                        atts.push(mail::MailAttachment {
                            name: abs.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default(),
                            size_bytes: raw.len() as u64,
                            content_type: "application/octet-stream".into(),
                            blob: Some(mail::store_blob(&m, &raw)?),
                            enclave_rel: Some(rel),
                            data_b64: None,
                        });
                    }
                    mail::save_draft(&m, input, atts)
                })
                .map(|d| json!(d))
                .map_err(map_lock_err)
        }
        "mail.set_flags" => {
            let mid = params["id"].as_str().unwrap_or("");
            let unread = params["unread"].as_bool();
            let starred = params["starred"].as_bool();
            st.enclave
                .active_meta_dir()
                .and_then(|m| mail::set_flags(&m, mid, unread, starred))
                .map(|d| json!(d))
                .map_err(map_lock_err)
        }
        "mail.move" => {
            let mid = params["id"].as_str().unwrap_or("");
            let folder = params["folder"].as_str().unwrap_or("Archive");
            st.enclave
                .active_meta_dir()
                .and_then(|m| mail::move_message(&m, mid, folder))
                .map(|d| json!(d))
                .map_err(map_lock_err)
        }
        "mail.delete" => {
            let mid = params["id"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| mail::delete_message(&m, mid))
                .map(|b| json!({"deleted": b}))
                .map_err(map_lock_err)
        }
        "mail.save_attachment" => {
            let mid = params["id"].as_str().unwrap_or("");
            let att = params["attachment"].as_str().unwrap_or("");
            let dest_rel = params["dest_rel"].as_str().unwrap_or(att);
            st.enclave
                .active_meta_dir()
                .and_then(|m| {
                    let dst = st.enclave.resolve_user_path(dest_rel)?;
                    let bytes = mail::save_attachment_to_path(&m, mid, att, &dst)?;
                    Ok(json!({"saved": dest_rel, "bytes": bytes}))
                })
                .map_err(map_lock_err)
        }
        "mail.accounts.list" => st
            .enclave
            .active_meta_dir()
            .map(|m| json!(mail::load_accounts(&m)))
            .map_err(map_lock_err),
        "mail.accounts.save" => {
            let acc: Result<mail::MailAccount, _> = serde_json::from_value(params["account"].clone());
            match acc {
                Ok(a) => st
                    .enclave
                    .active_meta_dir()
                    .and_then(|m| mail::save_account(&m, a))
                    .map(|l| json!(l))
                    .map_err(map_lock_err),
                Err(e) => Err((-32602, format!("Invalid account: {}", e))),
            }
        }
        "calendar.list" => st
            .enclave
            .active_meta_dir()
            .map(|m| json!(calendar::load_events(&m)))
            .map_err(map_lock_err),
        "calendar.create" => {
            let title = params["title"].as_str().unwrap_or("Event");
            let start = params["start_iso"].as_str().unwrap_or("");
            let end = params["end_iso"].as_str().unwrap_or("");
            let loc = params["location"].as_str().unwrap_or("");
            let notes = params["notes"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| calendar::create_event(&m, title, start, end, loc, notes))
                .map(|e| json!(e))
                .map_err(map_lock_err)
        }
        "calendar.delete" => {
            let eid = params["id"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| calendar::delete_event(&m, eid))
                .map(|b| json!({"deleted": b}))
                .map_err(map_lock_err)
        }
        "calendar.import_ics" => {
            let ics = params["ics"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| calendar::import_ics(&m, ics))
                .map(|(n, repeating)| json!({"imported": n, "repeating": repeating}))
                .map_err(map_lock_err)
        }
        // Isolated Native / Embedded WebView Host
        "webview.open" => {
            let url = params["url"].as_str().unwrap_or("");
            let title = params["title"].as_str();
            let remember = params["remember"].as_bool().unwrap_or_else(|| {
                st.enclave
                    .active_session()
                    .map(|s| s.remember)
                    .unwrap_or(false)
            });
            let opts = webview::EmbedOptions {
                parent_hwnd: params["parent_hwnd"].as_u64(),
                x: params["x"].as_i64().map(|v| v as i32),
                y: params["y"].as_i64().map(|v| v as i32),
                width: params["width"].as_i64().map(|v| v as i32),
                height: params["height"].as_i64().map(|v| v as i32),
                is_auth: params["is_auth"].as_bool().unwrap_or(false),
                remember,
            };
            match st.enclave.active_meta_dir().map_err(map_lock_err) {
                Ok(meta) => st
                    .webview
                    .open_embedded(url, title, &meta, opts)
                    .map(|s| json!(s))
                    .map_err(|e| (-32040, e)),
                Err(e) => Err(e),
            }
        }
        "webview.list" => Ok(json!(st.webview.list())),
        "webview.close" => {
            let wid = params["id"].as_str().unwrap_or("");
            Ok(json!({"closed": st.webview.close(wid)}))
        }
        "webview.clear_session" => Ok(json!({"cleared": st.webview.clear_session()})),

        // Sessions & Multi-user Enclave
        "session.status" => Ok(json!({
            "has_pin": st.enclave.has_pin(),
            "active": st.enclave.active_session().ok(),
            "sessions": st.enclave.sessions.values().collect::<Vec<_>>()
        })),
        "session.signin" => {
            let account = params["account"].as_str().unwrap_or("");
            let display = params["display_name"].as_str();
            let remember = params["remember"].as_bool().unwrap_or(false);
            st.enclave
                .signin(account, display, remember)
                .map(|s| json!(s))
                .map_err(|e| (-32602, e))
        }
        "session.lock" => st.enclave.lock().map(|s| json!(s)).map_err(|e| (-32002, e)),
        "session.unlock" => {
            let account = params["account"].as_str().unwrap_or("");
            let pin = params["pin"].as_str().unwrap_or("");
            st.enclave.unlock(account, pin).map(|s| json!(s)).map_err(|e| (-32001, e))
        }
        "session.set_pin" => {
            let current = params["current"].as_str().unwrap_or("");
            // Without it, a caller's mistake would remove the PIN.
            match params["new"].as_str() {
                Some(new) => st.enclave.set_pin(current, new).map(|set| json!({"has_pin": set})).map_err(map_lock_err),
                None => Err((-32602, "The new PIN is missing".to_string())),
            }
        }
        "session.switch" => {
            let slot = params["slot"].as_str().unwrap_or("");
            st.enclave.switch_user(slot).map(|s| json!(s)).map_err(|e| (-32602, e))
        }
        "session.signout" => {
            let slot = params["slot"].as_str();
            st.clipboard.clear();
            st.auth_webviews.clear();
            let web_wiped = st.webview.clear_session();
            st.enclave
                .signout(slot)
                .map(|w| json!({"wiped": w, "web_profile_wiped": web_wiped}))
                .map_err(|e| (-32602, e))
        }

        // File Explorer & Safe Operations
        "fs.list" => {
            let rel = params["rel_dir"].as_str().unwrap_or("");
            st.enclave
                .list_dir(rel)
                .map(|r| {
                    let mut out = json!(r);
                    let tagged = st.enclave.active_meta_dir().and_then(|m| {
                        tags::TagStore::open(&m.join("tags.db"))?.all_file_tag_map()
                    });
                    if let (Ok(tagged), Some(entries)) = (tagged, out["entries"].as_array_mut()) {
                        for e in entries {
                            let of_file = e["rel_path"].as_str().and_then(|p| tagged.get(p));
                            e["tags"] =
                                json!(of_file.map(|l| l.iter().map(|t| t.display()).collect::<Vec<_>>()).unwrap_or_default());
                        }
                    }
                    out
                })
                .map_err(map_lock_err)
        }
        "fs.quicklook" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave.quicklook(rel).map(|r| json!(r)).map_err(map_lock_err)
        }
        "fs.mkdir" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave.mkdir(rel).map(|r| json!({"created": r})).map_err(map_lock_err)
        }
        "fs.copy" => {
            let src = params["src"].as_str().unwrap_or("");
            let dst = params["dest_dir"].as_str().unwrap_or("");
            st.enclave.copy_item(src, dst).map(|r| json!({"path": r})).map_err(map_lock_err)
        }
        "fs.move" => {
            let src = params["src"].as_str().unwrap_or("");
            let dst = params["dest_dir"].as_str().unwrap_or("");
            st.enclave
                .move_item(src, dst)
                .map(|r| {
                    move_tags(&st.enclave, src, &r);
                    json!({"path": r})
                })
                .map_err(map_lock_err)
        }
        "fs.rename" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let new_name = params["new_name"].as_str().unwrap_or("");
            st.enclave
                .rename_item(rel, new_name)
                .map(|r| {
                    move_tags(&st.enclave, rel, &r);
                    json!({"path": r})
                })
                .map_err(map_lock_err)
        }
        "fs.find" => {
            let q = params["query"].as_str().unwrap_or("");
            let limit = params["limit"].as_u64().unwrap_or(100) as usize;
            st.enclave
                .active_files_dir()
                .and_then(|files| search::find_files(&files, q, limit))
                .map(|hits| json!(hits))
                .map_err(map_lock_err)
        }

        // TMSU-style File Tagging & Labeling
        "tags.add" => {
            let files: Vec<String> = params["files"]
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let raw_tags: Vec<String> = params["tags"]
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            st.enclave
                .active_meta_dir()
                .and_then(|m| tags::TagStore::open(&m.join("tags.db"))?.add_tags(&files, &raw_tags))
                .map(|n| json!({"added": n}))
                .map_err(map_lock_err)
        }
        "tags.remove" => {
            let files: Vec<String> = params["files"]
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let raw_tags: Vec<String> = params["tags"]
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            st.enclave
                .active_meta_dir()
                .and_then(|m| tags::TagStore::open(&m.join("tags.db"))?.remove_tags(&files, &raw_tags))
                .map(|n| json!({"removed": n}))
                .map_err(map_lock_err)
        }
        "tags.get" => {
            let files: Vec<String> = params["files"]
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            st.enclave
                .active_meta_dir()
                .and_then(|m| tags::TagStore::open(&m.join("tags.db"))?.get_batch_state(&files))
                .map(|s| json!(s))
                .map_err(map_lock_err)
        }
        "tags.list" => st
            .enclave
            .active_meta_dir()
            .and_then(|m| tags::TagStore::open(&m.join("tags.db"))?.list_all_tags())
            .map(|l| json!(l))
            .map_err(map_lock_err),
        "tags.query" => {
            let q = params["query"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| tags::TagStore::open(&m.join("tags.db"))?.query(q, None))
                .map(|hits| json!(hits))
                .map_err(map_lock_err)
        }

        // File Metadata Viewer, Editor, Stripper & Undo
        "metadata.inspect" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| metadata::inspect_metadata(&p, rel))
                .map(|r| json!(r))
                .map_err(map_lock_err)
        }
        "metadata.set" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let key = params["key"].as_str().unwrap_or("");
            let val = params["value"].as_str().unwrap_or("");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| {
                    metadata::set_metadata_field(&p, key, val)?;
                    metadata::inspect_metadata(&p, rel)
                })
                .map(|r| json!(r))
                .map_err(map_lock_err)
        }
        "metadata.strip" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| metadata::strip_metadata(&p))
                .map(|n| json!({"stripped": n}))
                .map_err(map_lock_err)
        }
        "metadata.undo" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| metadata::undo_metadata(&p))
                .map(|b| json!({"restored": b}))
                .map_err(map_lock_err)
        }

        // Picture Viewer & Editor
        "pictures.inspect" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let cells = |key: &str| params[key].as_u64().unwrap_or(0).min(1000) as u32;
            let terminal = (cells("tui_cols"), cells("tui_rows"));
            match (
                st.enclave.resolve_user_path(rel),
                st.enclave.active_files_dir(),
                st.enclave.active_meta_dir(),
            ) {
                (Ok(abs), Ok(root), Ok(meta)) => st
                    .pictures
                    .inspect(&abs, rel, &root, &meta.join("pic-cache"), terminal)
                    .map(|r| json!(r))
                    .map_err(map_lock_err),
                (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => Err(map_lock_err(e)),
            }
        }
        "pictures.edit" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let op = params["op"].as_str().unwrap_or("");
            let mut args = params.clone();
            if let Some(dest_rel) = params["dest_rel"].as_str() {
                if let Ok(dabs) = st.enclave.resolve_user_path(dest_rel) {
                    args["dest_abs"] = json!(dabs.to_string_lossy());
                }
            }
            match (
                st.enclave.resolve_user_path(rel),
                st.enclave.active_files_dir(),
                st.enclave.active_meta_dir(),
            ) {
                (Ok(abs), Ok(root), Ok(meta)) => st
                    .pictures
                    .edit(&abs, rel, op, &args, &root, &meta.join("pic-cache"))
                    .map(|r| json!(r))
                    .map_err(map_lock_err),
                (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => Err(map_lock_err(e)),
            }
        }

        // PDF Viewer & Page Editor
        "pdf.inspect" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            match st.enclave.resolve_user_path(rel) {
                Ok(abs) => st.pdfs.inspect(&abs, rel).map(|r| json!(r)).map_err(map_lock_err),
                Err(e) => Err(map_lock_err(e)),
            }
        }
        "pdf.page" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let page = params["page"].as_u64().unwrap_or(1) as usize;
            let dark = params["dark_paper"].as_bool().unwrap_or(false);
            let width = params["width_px"].as_u64().unwrap_or(0).min(10_000) as u32;
            match (st.enclave.resolve_user_path(rel), st.enclave.active_meta_dir()) {
                (Ok(abs), Ok(meta)) => st
                    .pdfs
                    .render_page(&abs, rel, page, dark, width, &meta.join("pdf-cache"))
                    .map(|r| json!(r))
                    .map_err(map_lock_err),
                (Err(e), _) | (_, Err(e)) => Err(map_lock_err(e)),
            }
        }
        "pdf.search" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let q = params["query"].as_str().unwrap_or("");
            match st.enclave.resolve_user_path(rel) {
                Ok(abs) => st.pdfs.search(&abs, rel, q).map(|r| json!(r)).map_err(map_lock_err),
                Err(e) => Err(map_lock_err(e)),
            }
        }
        "pdf.edit" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let op = params["op"].as_str().unwrap_or("");
            let mut args = params.clone();
            if let Some(drel) = params["dest_rel"].as_str() {
                if let Ok(dabs) = st.enclave.resolve_user_path(drel) {
                    args["dest_abs"] = json!(dabs.to_string_lossy());
                }
            }
            if let Some(orel) = params["other_rel"].as_str() {
                if let Ok(oabs) = st.enclave.resolve_user_path(orel) {
                    args["other_abs"] = json!(oabs.to_string_lossy());
                }
            }
            match st.enclave.resolve_user_path(rel) {
                Ok(abs) => st.pdfs.edit(&abs, rel, op, &args).map(|r| json!(r)).map_err(map_lock_err),
                Err(e) => Err(map_lock_err(e)),
            }
        }
        "pdf.merge" => {
            let srcs: Vec<String> = params["sources"]
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let dest = params["dest_rel"].as_str().unwrap_or("merged.pdf");
            let resolved: Result<Vec<PathBuf>, String> =
                srcs.iter().map(|s| st.enclave.resolve_user_path(s)).collect();
            resolved
                .and_then(|rs| {
                    let dst = st.enclave.resolve_user_path(dest)?;
                    let pages = pdf::merge_files_to_pdf(&rs, &dst)?;
                    Ok(json!({"dest_rel": dest, "pages": pages}))
                })
                .map_err(map_lock_err)
        }

        // Office Documents (Excel/ODS + Word/PowerPoint)
        "office.excel.inspect" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let sheet = params["sheet"].as_str();
            let start_row = params["start_row"].as_u64().unwrap_or(0) as usize;
            let start_col = params["start_col"].as_u64().unwrap_or(0) as usize;
            let max_rows = params["max_rows"].as_u64().unwrap_or(40) as usize;
            let max_cols = params["max_cols"].as_u64().unwrap_or(14) as usize;
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| office::excel_inspect(&p, sheet, start_row, start_col, max_rows, max_cols))
                .map(|r| json!(r))
                .map_err(map_lock_err)
        }
        "office.excel.search" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let q = params["query"].as_str().unwrap_or("");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| office::excel_search(&p, q))
                .map(|r| json!(r))
                .map_err(map_lock_err)
        }
        "office.doc.inspect" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| office::doc_inspect(&p))
                .map(|r| json!(r))
                .map_err(map_lock_err)
        }
        "office.doc.export_pdf" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            let dest = params["dest_rel"].as_str().unwrap_or("exported.pdf");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| {
                    let doc = office::doc_inspect(&p)?;
                    let dst = st.enclave.resolve_user_path(dest)?;
                    let pages_text: Vec<Vec<String>> = doc
                        .pages
                        .iter()
                        .map(|pg| {
                            let mut ls = Vec::new();
                            if pg.lines.first().map(String::as_str) != Some(pg.heading.as_str()) {
                                ls.push(pg.heading.clone());
                            }
                            ls.extend(pg.lines.clone());
                            ls
                        })
                        .collect();
                    let n = pdf::create_text_pdf(&doc.title, &pages_text, &dst)?;
                    Ok(json!({"dest_rel": dest, "pages": n}))
                })
                .map_err(map_lock_err)
        }

        // Gapless Background Music Player
        "music.status" => Ok(json!(st.music.status())),
        "music.play" => {
            if let Some(files) = params["files"].as_array() {
                let mut list = Vec::new();
                for v in files {
                    if let Some(r) = v.as_str() {
                        if let Ok(abs) = st.enclave.resolve_user_path(r) {
                            list.push((r.to_string(), abs));
                        }
                    }
                }
                let idx = params["index"].as_u64().unwrap_or(0) as usize;
                st.music.play_paths(list, idx).map(|s| json!(s)).map_err(|e| (-32050, e))
            } else {
                let rel = params["rel_path"].as_str().unwrap_or("");
                match (st.enclave.resolve_user_path(rel), st.enclave.active_files_dir()) {
                    (Ok(abs), Ok(root)) => {
                        let (list, idx) = music::collect_folder_audio(&abs, &root);
                        st.music.play_paths(list, idx).map(|s| json!(s)).map_err(|e| (-32050, e))
                    }
                    (Err(e), _) | (_, Err(e)) => Err(map_lock_err(e)),
                }
            }
        }
        "music.toggle" => Ok(json!(st.music.toggle_pause())),
        "music.stop" => Ok(json!(st.music.stop())),
        "music.next" => st.music.next_track().map(|s| json!(s)).map_err(|e| (-32050, e)),
        "music.prev" => st.music.prev_track().map(|s| json!(s)).map_err(|e| (-32050, e)),
        "music.select" => {
            let idx = params["index"].as_u64().unwrap_or(0) as usize;
            st.music.select_track(idx).map(|s| json!(s)).map_err(|e| (-32050, e))
        }
        "music.seek" => {
            let delta = params["delta_sec"].as_f64().unwrap_or(10.0);
            Ok(json!(st.music.seek_relative(delta)))
        }
        "music.volume" => {
            let vol = params["volume"].as_u64().unwrap_or(80) as u8;
            Ok(json!(st.music.set_volume(vol)))
        }
        "music.order" => {
            let ord = params["order"].as_str();
            Ok(json!(st.music.cycle_order(ord)))
        }
        "fs.bulk_rename" => {
            let items: Vec<(String, String)> = params["items"]
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| Some((x["rel_path"].as_str()?.to_string(), x["new_name"].as_str()?.to_string())))
                        .collect()
                })
                .unwrap_or_default();
            st.enclave
                .bulk_rename(&items)
                .map(|r| {
                    for (old, new) in &items {
                        let new = match old.rsplit_once('/') {
                            Some((dir, _)) => format!("{}/{}", dir, new),
                            None => new.clone(),
                        };
                        move_tags(&st.enclave, old, &new);
                    }
                    json!({"renamed": r})
                })
                .map_err(map_lock_err)
        }
        "fs.delete_to_bin" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave.delete_to_bin(rel).map(|r| json!(r)).map_err(map_lock_err)
        }
        "fs.bin.list" => st.enclave.list_bin().map(|r| json!(r)).map_err(map_lock_err),
        "fs.bin.restore" => {
            let bid = params["id"].as_str().unwrap_or("");
            st.enclave.restore_from_bin(bid).map(|r| json!({"restored": r})).map_err(map_lock_err)
        }
        "fs.bin.empty" => st.enclave.empty_bin().map(|n| json!({"removed": n})).map_err(map_lock_err),
        "fs.undo" => st
            .enclave
            .undo_last()
            .map(|r| {
                if matches!(r.kind.as_str(), "move" | "rename" | "bulk_rename") {
                    for (old, new) in &r.pairs {
                        move_tags(&st.enclave, new, old);
                    }
                }
                json!(r)
            })
            .map_err(map_lock_err),

        // Safe ZIP Archives
        "archive.list" => {
            let rel = params["rel_path"].as_str().unwrap_or("");
            st.enclave
                .resolve_user_path(rel)
                .and_then(|p| archive::list_zip(&p))
                .map(|e| json!(e))
                .map_err(map_lock_err)
        }
        "archive.zip" => {
            let srcs: Vec<String> = params["sources"]
                .as_array()
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let dest = params["dest_zip"].as_str().unwrap_or("archive.zip");
            let resolved_srcs: Result<Vec<PathBuf>, String> = srcs
                .iter()
                .map(|s| st.enclave.resolve_user_path(s))
                .collect();
            resolved_srcs
                .and_then(|rs| {
                    let dst_p = st.enclave.resolve_user_path(dest)?;
                    archive::create_zip(&rs, &dst_p)
                })
                .map(|n| json!({"entries": n}))
                .map_err(map_lock_err)
        }
        "archive.unzip" => {
            let src = params["rel_path"].as_str().unwrap_or("");
            let dest_dir = params["dest_dir"].as_str().unwrap_or("extracted");
            st.enclave
                .resolve_user_path(src)
                .and_then(|sp| {
                    let dp = st.enclave.resolve_user_path(dest_dir)?;
                    archive::extract_zip(&sp, &dp)
                })
                .map(|n| json!({"extracted": n}))
                .map_err(map_lock_err)
        }

        // SQLite FTS5 BM25 Search
        "search.index_rebuild" => st
            .enclave
            .active_files_dir()
            .and_then(|files| {
                let db = st.enclave.active_meta_dir()?.join("search.db");
                let idx = search::SearchIndex::open(&db)?;
                idx.rebuild(&files)
            })
            .map(|n| json!({"indexed": n}))
            .map_err(map_lock_err),
        "search.query" => {
            let q = params["query"].as_str().unwrap_or("");
            let limit = params["limit"].as_u64().unwrap_or(25) as usize;
            st.enclave
                .active_files_dir()
                .and_then(|files| {
                    let db = st.enclave.active_meta_dir()?.join("search.db");
                    let idx = search::SearchIndex::open(&db)?;
                    idx.refresh(&files)?;
                    idx.query(q, limit)
                })
                .map(|hits| json!(hits))
                .map_err(map_lock_err)
        }

        // Recovery drafts
        "recovery.save_draft" => {
            let did = params["id"].as_str().unwrap_or("draft");
            let title = params["title"].as_str().unwrap_or("Untitled");
            let target = params["target_rel"].as_str().map(String::from);
            let content = params["content"].as_str().unwrap_or("");
            st.enclave
                .save_recovery_draft(did, title, target, content)
                .map(|d| json!(d))
                .map_err(map_lock_err)
        }
        "recovery.list_drafts" => st.enclave.list_recovery_drafts().map(|d| json!(d)).map_err(map_lock_err),
        "recovery.discard_draft" => {
            let did = params["id"].as_str().unwrap_or("");
            st.enclave.discard_recovery_draft(did).map(|b| json!({"discarded": b})).map_err(map_lock_err)
        }

        // Widgets & Weather
        "widgets.get" => st
            .enclave
            .active_meta_dir()
            .map(|m| json!(productivity::load_widgets(&m)))
            .map_err(map_lock_err),
        "widgets.save" => {
            let items: Vec<productivity::WidgetItem> =
                serde_json::from_value(params["widgets"].clone()).unwrap_or_default();
            st.enclave
                .active_meta_dir()
                .and_then(|m| productivity::save_widgets(&m, &items))
                .map(|_| json!({"saved": true}))
                .map_err(map_lock_err)
        }
        // Kanban Tasks
        "tasks.list" => st
            .enclave
            .active_meta_dir()
            .map(|m| json!(productivity::load_tasks(&m)))
            .map_err(map_lock_err),
        "tasks.create" => {
            let title = params["title"].as_str().unwrap_or("New Task").to_string();
            let bucket = params["bucket"].as_str().unwrap_or("Inbox").to_string();
            let priority = params["priority"].as_str().unwrap_or("normal").to_string();
            let description = params["description"].as_str().unwrap_or("").to_string();
            let due_date = params["due_date"].as_str().map(String::from);
            st.enclave
                .active_meta_dir()
                .and_then(|m| {
                    let mut tasks = productivity::load_tasks(&m);
                    let card = productivity::TaskCard {
                        id: format!("task-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
                        bucket,
                        title,
                        description,
                        priority,
                        due_date,
                        labels: vec![],
                        checklist: vec![],
                        created_at: Utc::now().to_rfc3339(),
                    };
                    tasks.push(card.clone());
                    productivity::save_tasks(&m, &tasks)?;
                    Ok(json!(card))
                })
                .map_err(map_lock_err)
        }
        "tasks.update" => {
            let tid = params["id"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| {
                    let mut tasks = productivity::load_tasks(&m);
                    let card = tasks.iter_mut().find(|t| t.id == tid).ok_or("This task does not exist any more")?;
                    if let Some(v) = params["title"].as_str().filter(|v| !v.trim().is_empty()) {
                        card.title = v.trim().to_string();
                    }
                    if let Some(v) = params["description"].as_str() {
                        card.description = v.to_string();
                    }
                    if let Some(v) = params["priority"].as_str() {
                        card.priority = v.to_string();
                    }
                    if let Some(v) = params["due_date"].as_str() {
                        card.due_date = Some(v.to_string()).filter(|v| !v.is_empty());
                    }
                    let updated = card.clone();
                    productivity::save_tasks(&m, &tasks)?;
                    Ok(json!(updated))
                })
                .map_err(map_lock_err)
        }
        "tasks.move" => {
            let tid = params["id"].as_str().unwrap_or("");
            let bucket = params["bucket"].as_str().unwrap_or("In Progress");
            st.enclave
                .active_meta_dir()
                .and_then(|m| {
                    let mut tasks = productivity::load_tasks(&m);
                    let card = tasks
                        .iter_mut()
                        .find(|t| t.id == tid)
                        .ok_or_else(|| format!("Task '{}' not found", tid))?;
                    card.bucket = bucket.to_string();
                    let updated = card.clone();
                    productivity::save_tasks(&m, &tasks)?;
                    Ok(json!(updated))
                })
                .map_err(map_lock_err)
        }
        "tasks.delete" => {
            let tid = params["id"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| {
                    let mut tasks = productivity::load_tasks(&m);
                    let before = tasks.len();
                    tasks.retain(|t| t.id != tid);
                    productivity::save_tasks(&m, &tasks)?;
                    Ok(json!({"deleted": tasks.len() < before}))
                })
                .map_err(map_lock_err)
        }

        // Calculator & Engineering Unit Converter
        "calc.eval" => {
            let expr = params["expression"].as_str().unwrap_or("");
            calc::evaluate(expr).map(|r| json!(r)).map_err(|e| (-32602, e))
        }

        // Clipboard History (in-memory, bounded to 25)
        "clipboard.list" => Ok(json!(st.clipboard.list())),
        "clipboard.push" => {
            let text = params["text"].as_str().unwrap_or("");
            Ok(json!(st.clipboard.push(text)))
        }
        "clipboard.pin" => {
            let cid = params["id"].as_str().unwrap_or("");
            Ok(json!({"toggled": st.clipboard.toggle_pin(cid)}))
        }
        "clipboard.delete" => {
            let cid = params["id"].as_str().unwrap_or("");
            Ok(json!({"deleted": st.clipboard.delete(cid)}))
        }
        "clipboard.clear" => {
            st.clipboard.clear();
            Ok(json!({"cleared": true}))
        }

        // Portable App Store & Added Web Apps
        "apps.catalog" => Ok(json!(st.apps.catalog())),
        "apps.webapps.remove" => {
            let wid = params["id"].as_str().unwrap_or("");
            st.enclave
                .active_meta_dir()
                .and_then(|m| apps::AppSupervisor::remove_webapp(&m, wid))
                .map(|b| json!({"removed": b}))
                .map_err(map_lock_err)
        }
        "apps.webapps.list" => st
            .enclave
            .active_meta_dir()
            .map(|m| json!(apps::AppSupervisor::load_added_webapps(&m)))
            .map_err(map_lock_err),
        "apps.webapps.add" => {
            let pol = productivity::load_policy(&st.enclave.data_root);
            if !pol.allow_added_webapps {
                Err((-32010, "Adding web apps is blocked by workspace policy".to_string()))
            } else {
                let name = params["name"].as_str().unwrap_or("Web App");
                let url = params["url"].as_str().unwrap_or("");
                st.enclave
                    .active_meta_dir()
                    .and_then(|m| apps::AppSupervisor::add_webapp(&m, name, url))
                    .map(|a| json!(a))
                    .map_err(map_lock_err)
            }
        }
        // Natural-Language Assistant (Preview-before-Write)
        "assistant.confirm" => {
            let cid = params["confirm_id"].as_str().unwrap_or("");
            match st.assistant.take_confirmation(cid) {
                Ok(act) => match act.kind.as_str() {
                    "create_task" => {
                        let title = act.payload["title"].as_str().unwrap_or("Task").to_string();
                        let bucket = act.payload["bucket"].as_str().unwrap_or("Inbox").to_string();
                        st.enclave
                            .active_meta_dir()
                            .and_then(|m| {
                                let mut tasks = productivity::load_tasks(&m);
                                let card = productivity::TaskCard {
                                    id: format!("task-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
                                    bucket,
                                    title,
                                    description: String::new(),
                                    priority: "normal".into(),
                                    due_date: None,
                                    labels: vec!["assistant".into()],
                                    checklist: vec![],
                                    created_at: Utc::now().to_rfc3339(),
                                };
                                tasks.push(card.clone());
                                productivity::save_tasks(&m, &tasks)?;
                                Ok(json!({"executed": true, "kind": "create_task", "task": card}))
                            })
                            .map_err(map_lock_err)
                    }
                    "draft_mail" => Ok(json!({
                        "executed": true,
                        "kind": "draft_mail",
                        "subject": act.payload["subject"]
                    })),
                    _ => Ok(json!({"executed": true, "kind": act.kind})),
                },
                Err(e) => Err((-32602, e)),
            }
        }

        _ => Err((-32601, format!("Method not found: {}", method))),
    }
}

/// Tags follow a file from path OLD to NEW.
fn move_tags(enclave: &enclave::EnclaveManager, old: &str, new: &str) {
    if let Ok(store) = enclave.active_meta_dir().and_then(|m| tags::TagStore::open(&m.join("tags.db"))) {
        let _ = store.rename_path(old, new);
    }
}

fn map_lock_err(e: String) -> (i32, String) {
    if e == "SESSION_LOCKED" {
        (-32002, e)
    } else {
        (-32020, e)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_only_this_computer_is_a_host() {
        for good in ["127.0.0.1:54321", "127.0.0.1", "localhost:54321", "LocalHost"] {
            assert!(is_loopback_host(good), "{good}");
        }
        for bad in ["", "evil.example", "127.0.0.1.evil.example", "localhost.evil.example:80", "127.0.0.1@evil.example", "127.0.0.10", "evil.example:127.0.0.1"] {
            assert!(!is_loopback_host(bad), "{bad}");
        }
    }

    #[test]
    fn test_rpc_end_to_end_security_and_dispatch() {
        let tmp = tempdir().unwrap();
        let st = Arc::new(Mutex::new(init_state(tmp.path().to_path_buf()).unwrap()));

        // Health
        let h = dispatch_rpc(&st, "system.health", &json!({}), json!(1));
        assert!(h.error.is_none());
        assert_eq!(h.result.unwrap()["ok"], true);

        // Create task -> list tasks
        let c = dispatch_rpc(
            &st,
            "tasks.create",
            &json!({"title": "Ship portable binary", "bucket": "In Progress", "priority": "high"}),
            json!(2),
        );
        assert!(c.error.is_none());
        let tid = c.result.unwrap()["id"].as_str().unwrap().to_string();

        // Move task to Done
        let mv = dispatch_rpc(&st, "tasks.move", &json!({"id": tid, "bucket": "Done"}), json!(3));
        assert_eq!(mv.result.unwrap()["bucket"], "Done");

        // Assistant write requires confirmation before creating task
        let q = dispatch_rpc(&st, "assistant.query", &json!({"query": "add task Review PR"}), json!(4));
        let cid = q.result.unwrap()["pending_confirmation"]["confirm_id"]
            .as_str()
            .unwrap()
            .to_string();
        let cfm = dispatch_rpc(&st, "assistant.confirm", &json!({"confirm_id": cid}), json!(5));
        assert_eq!(cfm.result.unwrap()["executed"], true);

        // Lock blocks FS access
        let _ = dispatch_rpc(&st, "session.lock", &json!({}), json!(6));
        let blocked = dispatch_rpc(&st, "fs.list", &json!({"rel_dir": ""}), json!(7));
        assert_eq!(blocked.error.unwrap().code, -32002);
        let blocked = dispatch_rpc(&st, "cloud.sync_all", &json!({}), json!(8));
        assert_eq!(blocked.error.unwrap().code, -32002);
    }

    fn state() -> (tempfile::TempDir, Arc<Mutex<DaemonState>>) {
        let tmp = tempdir().unwrap();
        let st = Arc::new(Mutex::new(init_state(tmp.path().to_path_buf()).unwrap()));
        (tmp, st)
    }

    /// A mail server that never answers must not freeze the rest.
    #[test]
    fn test_waiting_for_a_server_does_not_block_other_requests() {
        let (_tmp, st) = state();
        let silent = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = silent.local_addr().unwrap().port();
        let acc = json!({"id": "a", "label": "x", "email": "a@b.c", "username": "a", "keyring_key": "",
                         "imap_host": "127.0.0.1", "imap_port": port, "smtp_host": "", "smtp_port": 465});
        assert!(dispatch_rpc(&st, "mail.accounts.save", &json!({"account": acc}), json!(1)).error.is_none());
        let bg = Arc::clone(&st);
        std::thread::spawn(move || dispatch_rpc(&bg, "mail.sync_imap", &json!({"account_id": "a"}), json!(2)));
        let _connection = silent.accept().unwrap();
        let t = Instant::now();
        assert!(dispatch_rpc(&st, "tasks.list", &json!({}), json!(3)).error.is_none());
        assert!(t.elapsed().as_secs() < 3, "blocked for {:?}", t.elapsed());
    }

    #[test]
    fn test_a_panic_is_answered_and_leaves_the_service_usable() {
        let (_tmp, st) = state();
        let bg = Arc::clone(&st);
        let _ = std::thread::spawn(move || {
            let _guard = bg.lock().unwrap();
            panic!("poison the lock");
        })
        .join();
        assert!(dispatch_rpc(&st, "tasks.list", &json!({}), json!(1)).error.is_none());
    }

    #[test]
    fn test_mail_is_never_sent_without_confirmation() {
        let (_tmp, st) = state();
        for method in ["mail.send_smtp", "cloud.mail.send"] {
            let r = dispatch_rpc(&st, method, &json!({"id": "x"}), json!(1));
            assert_eq!(r.error.unwrap().code, -32010);
        }
    }

    #[test]
    fn test_drafts_keep_and_add_attachments() {
        let (_tmp, st) = state();
        let d = dispatch_rpc(&st, "mail.draft.save", &json!({"to": ["a@b.c"], "attach_files": ["Welcome.org"]}), json!(1));
        let d = d.result.unwrap();
        assert_eq!(d["attachments"][0]["name"], "Welcome.org");
        let keep = json!({"id": d["id"], "keep_attachments": ["Welcome.org"]});
        let again = dispatch_rpc(&st, "mail.draft.save", &keep, json!(2)).result.unwrap();
        assert_eq!(again["attachments"].as_array().unwrap().len(), 1);
        let none = dispatch_rpc(&st, "mail.draft.save", &json!({"id": d["id"]}), json!(3)).result.unwrap();
        assert_eq!(none["attachments"].as_array().unwrap().len(), 0);
        let missing = dispatch_rpc(&st, "mail.draft.save", &json!({"attach_files": ["nope.txt"]}), json!(4));
        assert!(missing.error.is_some());
    }
}
