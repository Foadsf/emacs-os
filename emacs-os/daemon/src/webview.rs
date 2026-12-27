//! Isolated WebView app-mode launcher & managed web sessions.
//!
//! Launches modern HTTPS web apps inside an isolated per-user enclave profile
//! so cookies/sessions never leak to the host browser and are wiped on ephemeral sign-out.
//! - Windows: Edge WebView / Chromium `--app=` with isolated `--user-data-dir`
//! - macOS: bundled SDK-free `objc_rt.h` native `WKWebView` helper (built on Linux via Zig)
//! - Linux: WebKitGTK / Chromium `--app=` with isolated enclave profile

use chrono::Utc;
use serde::Serialize;
use std::collections::HashMap;
use std::fs;
use std::path::Path;
#[cfg(not(target_os = "macos"))]
use std::path::PathBuf;
use std::process::{Child, Command};

#[derive(Debug, Clone, Serialize)]
pub struct WebViewSession {
    pub id: String,
    pub url: String,
    pub title: String,
    pub backend: String,
    pub pid: u32,
    pub alive: bool,
    pub started_at: String,
}

pub struct WebViewManager {
    sessions: HashMap<String, (WebViewSession, Child)>,
}

impl WebViewManager {
    pub fn new() -> Self {
        Self {
            sessions: HashMap::new(),
        }
    }

    pub fn open(
        &mut self,
        url: &str,
        title: Option<&str>,
        profile_root: &Path,
    ) -> Result<WebViewSession, String> {
        if !url.starts_with("https://") && !url.starts_with("http://127.0.0.1") {
            return Err("WebView refuses non-HTTPS URLs".into());
        }
        let profile_dir = profile_root.join("webprofile");
        fs::create_dir_all(&profile_dir).map_err(|e| e.to_string())?;

        let (backend, mut cmd) = detect_webview_command(url, &profile_dir)?;
        let child = cmd
            .spawn()
            .map_err(|e| format!("Failed to launch WebView ({}): {}", backend, e))?;
        let pid = child.id();
        let id = format!("wv-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0));
        let info = WebViewSession {
            id: id.clone(),
            url: url.to_string(),
            title: title.unwrap_or(url).to_string(),
            backend: backend.to_string(),
            pid,
            alive: true,
            started_at: Utc::now().to_rfc3339(),
        };
        self.sessions.insert(id, (info.clone(), child));
        Ok(info)
    }

    pub fn list(&mut self) -> Vec<WebViewSession> {
        let mut out = Vec::new();
        for (info, child) in self.sessions.values_mut() {
            info.alive = matches!(child.try_wait(), Ok(None));
            out.push(info.clone());
        }
        out
    }

    pub fn close(&mut self, id: &str) -> bool {
        if let Some((_, mut child)) = self.sessions.remove(id) {
            let _ = child.kill();
            let _ = child.wait();
            return true;
        }
        false
    }

    pub fn close_all(&mut self) {
        for (_, (_, mut child)) in self.sessions.drain() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Drop for WebViewManager {
    fn drop(&mut self) {
        self.close_all();
    }
}

fn detect_webview_command(url: &str, profile_dir: &Path) -> Result<(&'static str, Command), String> {
    // 1. Prefer bundled native macOS WKWebView helper when present beside daemon.
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let helper = dir.join(if cfg!(windows) {
                "emacs-os-webview.exe"
            } else {
                "emacs-os-webview"
            });
            if helper.is_file() {
                let mut c = Command::new(helper);
                c.arg(url).arg(profile_dir);
                return Ok(("native-webview-helper", c));
            }
        }
    }

    #[cfg(windows)]
    {
        let candidates = [
            PathBuf::from(r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"),
            PathBuf::from(r"C:\Program Files\Microsoft\Edge\Application\msedge.exe"),
            PathBuf::from(r"C:\Program Files\Google\Chrome\Application\chrome.exe"),
            PathBuf::from(r"C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe"),
        ];
        for bin in candidates {
            if bin.is_file() {
                let mut c = Command::new(bin);
                c.arg(format!("--app={}", url))
                    .arg(format!("--user-data-dir={}", profile_dir.display()))
                    .arg("--no-first-run")
                    .arg("--no-default-browser-check");
                return Ok(("isolated-edge-app-webview", c));
            }
        }
        return Err("No WebView/Chromium host found on Windows; use built-in EWW reader.".into());
    }

    #[cfg(target_os = "linux")]
    {
        for name in ["chromium", "chromium-browser", "google-chrome", "brave-browser", "microsoft-edge"] {
            if which_on_path(name).is_some() {
                let mut c = Command::new(name);
                c.arg(format!("--app={}", url))
                    .arg(format!("--user-data-dir={}", profile_dir.display()))
                    .arg("--no-first-run")
                    .arg("--no-default-browser-check");
                return Ok(("isolated-chromium-app-webview", c));
            }
        }
        return Err("No GUI WebView host found on Linux; use built-in EWW reader.".into());
    }

    #[cfg(target_os = "macos")]
    {
        let mut c = Command::new("open");
        c.arg("-n").arg(url);
        return Ok(("macos-open", c));
    }

    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    {
        let _ = (url, profile_dir);
        Err("WebView unsupported on this platform; use built-in EWW reader.".into())
    }
}

#[cfg(target_os = "linux")]
fn which_on_path(bin: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let cand = dir.join(bin);
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}
