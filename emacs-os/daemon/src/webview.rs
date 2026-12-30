//! Enclave-Isolated Embedded WebView Manager (Windows / Linux / macOS).
//!
//! Launches sign-in flows and web apps inside an isolated per-session enclave
//! browser profile so host browser cookies NEVER leak in and session data is
//! wiped completely on ephemeral sign-out or exit.
//!
//! NEVER launches the host OS default browser (`ShellExecuteW`, `xdg-open`, `open`).
//! - Windows: Isolated Edge/Chromium `--app=` profile with `--disable-features=msImplicitSignin`,
//!   attached directly to the Emacs OS frame HWND via Win32 `SetWindowLongPtrW(GWLP_HWNDPARENT)`
//!   and positioned centered inside the Emacs OS window bounds.
//! - macOS: Bundled SDK-free `objc_rt` native `WKWebView` helper (built on Linux via Zig)
//!   with non-persistent ephemeral `WKWebsiteDataStore`.
//! - Linux: Bundled WebKitGTK window (emacs-os/linux/web_start.c), whose windows share one
//!   server per profile.  A build without it uses an installed Chromium or Edge like Windows.

use chrono::Utc;
use rand::RngCore;
use serde::Serialize;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};

#[derive(Debug, Clone, Default)]
pub struct EmbedOptions {
    pub parent_hwnd: Option<u64>,
    pub x: Option<i32>,
    pub y: Option<i32>,
    pub width: Option<i32>,
    pub height: Option<i32>,
    pub is_auth: bool,
    pub remember: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct WebViewSession {
    pub id: String,
    pub url: String,
    pub title: String,
    pub backend: String,
    pub pid: u32,
    pub alive: bool,
    pub is_auth: bool,
    pub ephemeral_profile: bool,
    pub started_at: String,
}

struct ManagedView {
    info: WebViewSession,
    child: Child,
    #[cfg(windows)]
    hwnd: Arc<Mutex<isize>>,
}

pub struct WebViewManager {
    sessions: HashMap<String, ManagedView>,
    ephemeral_profile_dir: Option<PathBuf>,
    #[cfg(target_os = "linux")]
    used_profiles: std::collections::BTreeSet<PathBuf>,
}

impl WebViewManager {
    pub fn new() -> Self {
        Self {
            sessions: HashMap::new(),
            ephemeral_profile_dir: None,
            #[cfg(target_os = "linux")]
            used_profiles: Default::default(),
        }
    }

    /// Resolve the shared isolated web profile directory for this session.
    /// - `remember = false` (default): unique per-run temp directory wiped on sign-out / exit.
    /// - `remember = true`: persistent `<profile_root>/webprofile` inside the user's enclave.
    pub fn resolve_profile_dir(&mut self, profile_root: &Path, remember: bool) -> Result<(PathBuf, bool), String> {
        if remember {
            let dir = profile_root.join("webprofile");
            fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
            Ok((dir, false))
        } else {
            if let Some(existing) = &self.ephemeral_profile_dir {
                if existing.is_dir() {
                    return Ok((existing.clone(), true));
                }
            }
            let mut rnd = [0u8; 8];
            rand::thread_rng().fill_bytes(&mut rnd);
            let hex: String = rnd.iter().map(|b| format!("{:02x}", b)).collect();
            let dir = std::env::temp_dir().join(format!("{}{}-{}", PROFILE_PREFIX, std::process::id(), hex));
            fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
            self.ephemeral_profile_dir = Some(dir.clone());
            Ok((dir, true))
        }
    }

    #[allow(dead_code)]
    pub fn open(
        &mut self,
        url: &str,
        title: Option<&str>,
        profile_root: &Path,
    ) -> Result<WebViewSession, String> {
        self.open_embedded(url, title, profile_root, EmbedOptions::default())
    }

    pub fn open_embedded(
        &mut self,
        url: &str,
        title: Option<&str>,
        profile_root: &Path,
        opts: EmbedOptions,
    ) -> Result<WebViewSession, String> {
        if !url.starts_with("https://")
            && !url.starts_with("http://127.0.0.1")
            && !url.starts_with("http://localhost")
        {
            return Err("Embedded WebView refuses non-HTTPS URLs".into());
        }

        let (profile_dir, is_ephemeral) = self.resolve_profile_dir(profile_root, opts.remember)?;
        let (backend, mut cmd) = detect_webview_command(url, title, &profile_dir, &opts)?;
        let child = cmd
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("Failed to launch embedded WebView ({}): {}", backend, e))?;
        let pid = child.id();
        #[cfg(target_os = "linux")]
        self.used_profiles.insert(profile_dir.clone());
        let id = format!(
            "{}-{}",
            if opts.is_auth { "wv-auth" } else { "wv" },
            Utc::now().timestamp_nanos_opt().unwrap_or(0)
        );
        let info = WebViewSession {
            id: id.clone(),
            url: url.to_string(),
            title: title.unwrap_or(if opts.is_auth { "Emacs OS Sign-In" } else { url }).to_string(),
            backend: backend.to_string(),
            pid,
            alive: true,
            is_auth: opts.is_auth,
            ephemeral_profile: is_ephemeral,
            started_at: Utc::now().to_rfc3339(),
        };

        #[cfg(windows)]
        let hwnd_slot = {
            let slot = Arc::new(Mutex::new(0isize));
            if let Some(parent_hwnd) = opts.parent_hwnd.filter(|&h| h != 0) {
                let slot_bg = Arc::clone(&slot);
                let rect = (
                    opts.x.unwrap_or(180),
                    opts.y.unwrap_or(120),
                    opts.width.unwrap_or(520),
                    opts.height.unwrap_or(660),
                );
                let is_auth = opts.is_auth;
                std::thread::spawn(move || {
                    win32_attach_child_window(pid, parent_hwnd as isize, rect, is_auth, slot_bg);
                });
            }
            slot
        };

        self.sessions.insert(
            id,
            ManagedView {
                info: info.clone(),
                child,
                #[cfg(windows)]
                hwnd: hwnd_slot,
            },
        );
        Ok(info)
    }

    pub fn list(&mut self) -> Vec<WebViewSession> {
        let mut out = Vec::new();
        for mv in self.sessions.values_mut() {
            mv.info.alive = matches!(mv.child.try_wait(), Ok(None));
            out.push(mv.info.clone());
        }
        out
    }

    /// Hide an auth WebView after successful sign-in without killing the shared profile's
    /// in-memory session cookie, or close it if hiding is unavailable on this platform.
    pub fn park_or_close(&mut self, id: &str) -> bool {
        #[cfg(windows)]
        {
            if let Some(mv) = self.sessions.get(id) {
                let h = *mv.hwnd.lock().unwrap();
                if h != 0 {
                    win32_hide_window(h);
                    return true;
                }
            }
        }
        self.close(id)
    }

    pub fn close(&mut self, id: &str) -> bool {
        if let Some(mut mv) = self.sessions.remove(id) {
            #[cfg(windows)]
            {
                let h = *mv.hwnd.lock().unwrap();
                if h != 0 {
                    win32_close_window(h);
                }
            }
            let _ = mv.child.kill();
            let _ = mv.child.wait();
            return true;
        }
        false
    }

    pub fn close_all(&mut self) {
        for (_, mut mv) in self.sessions.drain() {
            #[cfg(windows)]
            {
                let h = *mv.hwnd.lock().unwrap();
                if h != 0 {
                    win32_close_window(h);
                }
            }
            let _ = mv.child.kill();
            let _ = mv.child.wait();
        }
    }

    /// Close all enclave WebViews and wipe any ephemeral per-session web profile from disk.
    pub fn clear_session(&mut self) -> bool {
        self.close_all();
        #[cfg(target_os = "linux")]
        for dir in std::mem::take(&mut self.used_profiles) {
            end_server(&dir);
        }
        if let Some(dir) = self.ephemeral_profile_dir.take() {
            for _ in 0..25 {      // its last processes may still be closing files
                if fs::remove_dir_all(&dir).is_ok() || !dir.exists() {
                    return true;
                }
                std::thread::sleep(std::time::Duration::from_millis(80));
            }
            return !dir.exists();
        }
        false
    }
}

const PROFILE_PREFIX: &str = "emacs-os-enclave-web-";

/// Wipe the temporary profiles of services that could not do so, such as at a power cut.
pub fn remove_abandoned_profiles() {
    for entry in fs::read_dir(std::env::temp_dir()).into_iter().flatten().flatten() {
        let name = entry.file_name();
        let owner = name.to_str().and_then(|n| n.strip_prefix(PROFILE_PREFIX)?.split('-').next()?.parse().ok());
        if owner.is_some_and(|pid| !process_exists(pid)) {
            let _ = fs::remove_dir_all(entry.path());
        }
    }
}

#[cfg(unix)]
fn process_exists(pid: u32) -> bool {
    // Signal 0 only checks that the process exists.
    unsafe { libc::kill(pid as i32, 0) == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH) }
}

#[cfg(windows)]
fn process_exists(pid: u32) -> bool {
    use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, ERROR_INVALID_PARAMETER};
    use windows_sys::Win32::System::Threading::{OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return GetLastError() != ERROR_INVALID_PARAMETER;
        }
        CloseHandle(process);
        true
    }
}

impl Drop for WebViewManager {
    fn drop(&mut self) {
        let _ = self.clear_session();
    }
}

fn bundled_helper() -> Option<PathBuf> {
    let helper = std::env::current_exe().ok()?.parent()?.join(if cfg!(windows) {
        "emacs-os-webview.exe"
    } else {
        "emacs-os-webview"
    });
    helper.is_file().then_some(helper)
}

/// On Linux the windows of a profile share a server, which stays a while for the next one.
#[cfg(target_os = "linux")]
fn end_server(profile_dir: &Path) {
    if let Some(helper) = bundled_helper().filter(|_| profile_dir.join("run").is_dir()) {
        let _ = Command::new(helper).arg("--quit").arg(profile_dir).status();
    }
}

fn detect_webview_command(
    url: &str,
    title: Option<&str>,
    profile_dir: &Path,
    opts: &EmbedOptions,
) -> Result<(&'static str, Command), String> {
    let w = opts.width.unwrap_or(if opts.is_auth { 520 } else { 1120 });
    let h = opts.height.unwrap_or(if opts.is_auth { 660 } else { 760 });
    let x = opts.x.unwrap_or(180);
    let y = opts.y.unwrap_or(100);

    // 1. Prefer the bundled window (macOS and Linux) when present beside the daemon.
    if let Some(helper) = bundled_helper() {
        let mut c = Command::new(helper);
        c.arg(url)
            .arg(profile_dir)
            .arg(format!("{},{},{},{}", x, y, w, h))
            .arg(title.unwrap_or(if opts.is_auth { "Emacs OS Sign-In" } else { "Emacs OS WebView" }));
        return Ok(("native-webview-helper", c));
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
                    .arg(format!("--window-size={},{}", w, h))
                    .arg(format!("--window-position={},{}", x, y))
                    .arg("--no-first-run")
                    .arg("--no-default-browser-check")
                    .arg("--disable-sync")
                    .arg("--disable-extensions")
                    .arg("--disable-default-apps")
                    .arg("--disable-features=msEdgeSignIn,msImplicitSignin,msEdgeAccountConsistency")
                    .arg("--new-window");
                return Ok(("embedded-enclave-webview", c));
            }
        }
        return Err("No isolated WebView runtime (Edge/Chromium) found on Windows.".into());
    }

    #[cfg(target_os = "linux")]
    {
        for name in ["chromium", "chromium-browser", "google-chrome", "brave-browser", "microsoft-edge"] {
            if which_on_path(name).is_some() {
                let mut c = Command::new(name);
                c.arg(format!("--app={}", url))
                    .arg(format!("--user-data-dir={}", profile_dir.display()))
                    .arg(format!("--window-size={},{}", w, h))
                    .arg(format!("--window-position={},{}", x, y))
                    .arg("--no-first-run")
                    .arg("--no-default-browser-check")
                    .arg("--disable-sync")
                    .arg("--disable-extensions")
                    .arg("--new-window");
                return Ok(("embedded-enclave-webview", c));
            }
        }
        return Err("No isolated GUI WebView host found on Linux; use TUI Device Code sign-in or built-in EWW.".into());
    }

    #[cfg(target_os = "macos")]
    {
        let _ = (url, title, profile_dir, opts, x, y, w, h);
        return Err("Bundled native emacs-os-webview helper missing on macOS; refusing to open host Safari.".into());
    }

    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    {
        let _ = (url, title, profile_dir, opts, x, y, w, h);
        Err("Embedded WebView unsupported on this platform; use TUI Device Code sign-in.".into())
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

// ---------------------------------------------------------------------------
// Windows Win32 Window Ownership & Positioning (Zero Extra Crates)
// ---------------------------------------------------------------------------

#[cfg(windows)]
mod win32 {
    use std::ffi::c_void;

    pub const GWLP_HWNDPARENT: i32 = -8;
    pub const SW_HIDE: i32 = 0;
    pub const SWP_SHOWWINDOW: u32 = 0x0040;
    pub const SWP_NOACTIVATE: u32 = 0x0010;
    pub const WM_CLOSE: u32 = 0x0010;

    pub type EnumWindowsProc = extern "system" fn(isize, isize) -> i32;

    #[link(name = "user32")]
    extern "system" {
        pub fn EnumWindows(cb: EnumWindowsProc, lparam: isize) -> i32;
        pub fn GetWindowThreadProcessId(hwnd: isize, lpdw_process_id: *mut u32) -> u32;
        pub fn IsWindowVisible(hwnd: isize) -> i32;
        pub fn GetWindowTextW(hwnd: isize, lp_string: *mut u16, n_max_count: i32) -> i32;
        pub fn GetClassNameW(hwnd: isize, lp_class_name: *mut u16, n_max_count: i32) -> i32;
        pub fn SetWindowLongPtrW(hwnd: isize, n_index: i32, dw_new_long: isize) -> isize;
        pub fn SetWindowPos(
            hwnd: isize,
            hwnd_insert_after: isize,
            x: i32,
            y: i32,
            cx: i32,
            cy: i32,
            u_flags: u32,
        ) -> i32;
        pub fn ShowWindow(hwnd: isize, n_cmd_show: i32) -> i32;
        pub fn PostMessageW(hwnd: isize, msg: u32, wparam: usize, lparam: isize) -> i32;
        pub fn SetForegroundWindow(hwnd: isize) -> i32;
        pub fn BringWindowToTop(hwnd: isize) -> i32;
        pub fn IsWindow(hwnd: isize) -> i32;
        pub fn GetWindow(hwnd: isize, u_cmd: u32) -> isize;
        pub fn GetParent(hwnd: isize) -> isize;
    }

    pub struct SearchCtx {
        pub target_pid: u32,
        pub parent_hwnd: isize,
        pub snapshot_before: Vec<isize>,
        pub found: isize,
        pub prefer_auth_title: bool,
    }

    pub extern "system" fn snapshot_cb(hwnd: isize, lparam: isize) -> i32 {
        let list = unsafe { &mut *(lparam as *mut Vec<isize>) };
        if unsafe { IsWindowVisible(hwnd) } != 0 {
            let cls = get_class_name(hwnd);
            if cls.starts_with("Chrome_WidgetWin") {
                list.push(hwnd);
            }
        }
        1
    }

    pub extern "system" fn find_new_cb(hwnd: isize, lparam: isize) -> i32 {
        let ctx = unsafe { &mut *(lparam as *mut SearchCtx) };
        if hwnd == ctx.parent_hwnd || unsafe { IsWindowVisible(hwnd) } == 0 {
            return 1;
        }
        let mut pid: u32 = 0;
        unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
        let cls = get_class_name(hwnd);
        if !cls.starts_with("Chrome_WidgetWin") {
            return 1;
        }
        let is_new = !ctx.snapshot_before.contains(&hwnd);
        let pid_match = pid == ctx.target_pid;
        if pid_match || is_new {
            let title = get_window_text(hwnd);
            if title.is_empty() {
                return 1;
            }
            if ctx.prefer_auth_title {
                let tl = title.to_ascii_lowercase();
                if pid_match
                    || tl.contains("sign in")
                    || tl.contains("microsoft")
                    || tl.contains("google")
                    || tl.contains("accounts")
                    || tl.contains("emacs os")
                    || is_new
                {
                    ctx.found = hwnd;
                    return 0;
                }
            } else {
                ctx.found = hwnd;
                return 0;
            }
        }
        1
    }

    pub fn get_window_text(hwnd: isize) -> String {
        let mut buf = [0u16; 256];
        let n = unsafe { GetWindowTextW(hwnd, buf.as_mut_ptr(), buf.len() as i32) };
        if n > 0 {
            String::from_utf16_lossy(&buf[..n as usize])
        } else {
            String::new()
        }
    }

    pub fn get_class_name(hwnd: isize) -> String {
        let mut buf = [0u16; 128];
        let n = unsafe { GetClassNameW(hwnd, buf.as_mut_ptr(), buf.len() as i32) };
        if n > 0 {
            String::from_utf16_lossy(&buf[..n as usize])
        } else {
            String::new()
        }
    }

    #[allow(dead_code)]
    pub fn _keep_imports(_: *const c_void) {}
}

#[cfg(windows)]
fn win32_attach_child_window(
    pid: u32,
    parent_hwnd: isize,
    rect: (i32, i32, i32, i32),
    is_auth: bool,
    slot: Arc<Mutex<isize>>,
) {
    use win32::*;
    if unsafe { IsWindow(parent_hwnd) } == 0 {
        return;
    }
    let mut before: Vec<isize> = Vec::new();
    unsafe {
        EnumWindows(snapshot_cb, (&mut before as *mut Vec<isize>) as isize);
    }

    for _ in 0..80 {
        std::thread::sleep(std::time::Duration::from_millis(50));
        let mut ctx = SearchCtx {
            target_pid: pid,
            parent_hwnd,
            snapshot_before: before.clone(),
            found: 0,
            prefer_auth_title: is_auth,
        };
        unsafe {
            EnumWindows(find_new_cb, (&mut ctx as *mut SearchCtx) as isize);
        }
        if ctx.found != 0 {
            *slot.lock().unwrap() = ctx.found;
            unsafe {
                SetWindowLongPtrW(ctx.found, GWLP_HWNDPARENT, parent_hwnd);
                let (x, y, w, h) = rect;
                SetWindowPos(ctx.found, 0 /* HWND_TOP */, x, y, w, h, SWP_SHOWWINDOW);
                BringWindowToTop(ctx.found);
                SetForegroundWindow(ctx.found);
            }
            return;
        }
    }
    let _ = (SWP_NOACTIVATE, GetWindow, GetParent);
}

#[cfg(windows)]
fn win32_hide_window(hwnd: isize) {
    if hwnd != 0 && unsafe { win32::IsWindow(hwnd) } != 0 {
        unsafe {
            win32::ShowWindow(hwnd, win32::SW_HIDE);
        }
    }
}

#[cfg(windows)]
fn win32_close_window(hwnd: isize) {
    if hwnd != 0 && unsafe { win32::IsWindow(hwnd) } != 0 {
        unsafe {
            win32::PostMessageW(hwnd, win32::WM_CLOSE, 0, 0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_ephemeral_profile_is_isolated_and_wiped_on_clear() {
        let dir = tempdir().unwrap();
        let mut mgr = WebViewManager::new();
        let (ephem, is_ephem) = mgr.resolve_profile_dir(dir.path(), false).unwrap();
        assert!(is_ephem);
        assert!(ephem.is_dir());
        assert!(!ephem.starts_with(dir.path()));

        let (pers, is_ephem2) = mgr.resolve_profile_dir(dir.path(), true).unwrap();
        assert!(!is_ephem2);
        assert_eq!(pers, dir.path().join("webprofile"));

        assert!(mgr.clear_session());
        assert!(!ephem.exists());
    }
}
