use chrono::Utc;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};

/// A program the Apps page offers.
#[derive(Debug, Clone, Serialize)]
pub struct CatalogApp {
    pub id: &'static str,
    pub name: &'static str,
    pub category: &'static str,
    pub description: &'static str,
    pub license: &'static str,
    pub homepage: &'static str,
    /// Runs in a window of its own rather than in the terminal.
    pub gui: bool,
    /// GitHub repository whose releases can be installed from here.
    pub repo: Option<&'static str>,
    pub path: Option<String>,
}

fn catalog_entries() -> Vec<CatalogApp> {
    let app = |id, name, category, description, license, homepage, gui, repo| CatalogApp {
        id,
        name,
        category,
        description,
        license,
        homepage,
        gui,
        repo,
        path: None,
    };
    vec![
        app("rg", "ripgrep", "Developer", "Search text in files, fast", "MIT / Unlicense", "https://github.com/BurntSushi/ripgrep", false, Some("BurntSushi/ripgrep")),
        app("fd", "fd", "Developer", "Find files by name", "MIT / Apache-2.0", "https://github.com/sharkdp/fd", false, Some("sharkdp/fd")),
        app("rclone", "rclone", "Cloud storage", "Copy and sync files with OneDrive, Google Drive, S3, WebDAV and SFTP", "MIT", "https://rclone.org", false, Some("rclone/rclone")),
        app("openscad", "OpenSCAD", "CAD", "Solid models from scripts", "GPL-2.0", "https://openscad.org/downloads.html", true, None),
        app("solvespace", "SolveSpace", "CAD", "Parametric 2D and 3D drawing", "GPL-3.0", "https://solvespace.com/download.pl", true, None),
    ]
}

/// How release files for this computer are named.
fn release_suffixes() -> &'static [&'static str] {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("windows", "x86_64") => &["x86_64-pc-windows-msvc.zip", "windows-amd64.zip"],
        ("windows", "aarch64") => &["aarch64-pc-windows-msvc.zip", "windows-arm64.zip"],
        ("macos", "aarch64") => &["aarch64-apple-darwin.tar.gz", "osx-arm64.zip"],
        ("macos", _) => &["x86_64-apple-darwin.tar.gz", "osx-amd64.zip"],
        ("linux", "x86_64") => &["x86_64-unknown-linux-musl.tar.gz", "linux-amd64.zip"],
        ("linux", "aarch64") => &["aarch64-unknown-linux-gnu.tar.gz", "aarch64-unknown-linux-musl.tar.gz", "linux-arm64.zip"],
        _ => &[],
    }
}

fn exe_name(id: &str) -> String {
    format!("{}{}", id, std::env::consts::EXE_SUFFIX)
}

fn find_below(dir: &Path, name: &str) -> Option<PathBuf> {
    let entries: Vec<PathBuf> = fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).collect();
    entries
        .iter()
        .find(|p| p.is_file() && p.file_name().is_some_and(|n| n.eq_ignore_ascii_case(name)))
        .cloned()
        .or_else(|| entries.iter().filter(|p| p.is_dir()).find_map(|d| find_below(d, name)))
}

/// Where program ID is: installed from here, or on this computer already.
fn locate(apps_root: &Path, app: &CatalogApp) -> Option<PathBuf> {
    let exe = exe_name(app.id);
    find_below(&apps_root.join(app.id), &exe)
        .or_else(|| {
            std::env::split_paths(&std::env::var_os("PATH")?)
                .map(|d| d.join(&exe))
                .find(|p| p.is_file())
        })
        .or_else(|| {
            let p = PathBuf::from(std::env::var_os("ProgramFiles")?).join(app.name).join(&exe);
            p.is_file().then_some(p)
        })
}

pub const GITHUB_API: &str = "https://api.github.com";

/// Install the latest release of catalog program APP_ID.  The file must have
/// the SHA-256 that GitHub recorded when the publisher uploaded it.
pub fn install(apps_root: &Path, app_id: &str, api: &str) -> Result<serde_json::Value, String> {
    let app = catalog_entries()
        .into_iter()
        .find(|a| a.id == app_id)
        .ok_or_else(|| format!("Unknown program '{}'", app_id))?;
    let repo = app.repo.ok_or_else(|| format!("{} is not available here; see {}", app.name, app.homepage))?;
    let release: serde_json::Value = crate::net::agent()
        .get(&format!("{}/repos/{}/releases/latest", api, repo))
        .call()
        .map_err(|e| format!("Cannot look up {}: {}", app.name, e))?
        .into_json()
        .map_err(|e| e.to_string())?;
    let suffixes = release_suffixes();
    let asset = suffixes
        .iter()
        .find_map(|s| {
            release["assets"].as_array()?.iter().find(|a| a["name"].as_str().is_some_and(|n| n.ends_with(s)))
        })
        .ok_or_else(|| format!("{} has no release for this computer", app.name))?;
    let expected = asset["digest"]
        .as_str()
        .and_then(|d| d.strip_prefix("sha256:"))
        .ok_or_else(|| format!("The release of {} has no checksum, so it was not installed", app.name))?;
    let url = asset["browser_download_url"].as_str().unwrap_or("");
    let bytes = download(url, expected)?;

    // Unpack beside the old version and swap at the end.
    let staging = apps_root.join(format!("{}.new", app.id));
    let _ = fs::remove_dir_all(&staging);
    fs::create_dir_all(&staging).map_err(|e| e.to_string())?;
    let name = asset["name"].as_str().unwrap_or("");
    let unpacked = if name.ends_with(".zip") {
        let zip = staging.join("download.zip");
        fs::write(&zip, &bytes)
            .map_err(|e| e.to_string())
            .and_then(|()| crate::archive::extract_zip(&zip, &staging))
            .map(|_| {
                let _ = fs::remove_file(&zip);
            })
    } else {
        tar::Archive::new(flate2::read::GzDecoder::new(bytes.as_slice()))
            .unpack(&staging)
            .map_err(|e| e.to_string())
    };
    let ready = unpacked.and_then(|()| {
        find_below(&staging, &exe_name(app.id)).ok_or_else(|| format!("The release does not contain {}", exe_name(app.id)))
    });
    if let Err(e) = ready {
        let _ = fs::remove_dir_all(&staging);
        return Err(format!("Cannot install {}: {}", app.name, e));
    }
    let dest = apps_root.join(app.id);
    if dest.exists() {
        fs::remove_dir_all(&dest).map_err(|e| format!("{} is in use: {}", app.name, e))?;
    }
    fs::rename(&staging, &dest).map_err(|e| e.to_string())?;
    Ok(serde_json::json!({
        "name": app.name,
        "version": release["tag_name"].as_str().unwrap_or("").trim_start_matches('v'),
        "path": locate(apps_root, &app).map(|p| p.to_string_lossy().to_string()),
    }))
}

/// Download URL and check its SHA-256.
fn download(url: &str, sha256: &str) -> Result<Vec<u8>, String> {
    let local = cfg!(test) && url.starts_with("http://127.0.0.1:");
    if !url.starts_with("https://") && !local {
        return Err("Refusing a download that is not encrypted".into());
    }
    let resp = crate::net::agent().get(url).call().map_err(|e| format!("Download failed: {}", e))?;
    let mut bytes = Vec::new();
    resp.into_reader()
        .take(512 * 1024 * 1024)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("Download failed: {}", e))?;
    let actual = sha256_hex(&bytes);
    if !actual.eq_ignore_ascii_case(sha256.trim()) {
        return Err(format!("The download is damaged or was changed: its SHA-256 is {}, not {}", actual, sha256.trim()));
    }
    Ok(bytes)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AddedWebApp {
    pub id: String,
    pub name: String,
    pub url: String,
    pub icon: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct RunningAppInfo {
    pub app_id: String,
    pub pid: u32,
    pub started_at: String,
    pub alive: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct WorkspaceMetrics {
    pub daemon_pid: u32,
    pub uptime_seconds: u64,
    pub managed_processes: usize,
    pub workspace_bytes: u64,
    pub platform: String,
    pub arch: String,
}

pub struct AppSupervisor {
    pub apps_root: PathBuf,
    children: HashMap<String, (Child, String)>,
}

impl AppSupervisor {
    pub fn new(data_root: &Path) -> Result<Self, String> {
        let apps_root = data_root.join("apps");
        fs::create_dir_all(&apps_root).map_err(|e| e.to_string())?;
        Ok(Self {
            apps_root,
            children: HashMap::new(),
        })
    }

    /// The catalog, with what is on this computer already.
    pub fn catalog(&self) -> Vec<CatalogApp> {
        let mut apps = catalog_entries();
        for app in &mut apps {
            app.path = locate(&self.apps_root, app).map(|p| p.to_string_lossy().to_string());
        }
        apps
    }

    pub fn launch(&mut self, app_id: &str) -> Result<u32, String> {
        let app = catalog_entries()
            .into_iter()
            .find(|a| a.id == app_id)
            .ok_or_else(|| format!("Unknown program '{}'", app_id))?;
        let exe = locate(&self.apps_root, &app).ok_or_else(|| format!("{} is not installed", app.name))?;
        let child = Command::new(&exe).spawn().map_err(|e| format!("Cannot start {}: {}", app.name, e))?;
        let pid = child.id();
        self.children.insert(app_id.to_string(), (child, Utc::now().to_rfc3339()));
        Ok(pid)
    }

    pub fn load_added_webapps(meta_dir: &Path) -> Vec<AddedWebApp> {
        let p = meta_dir.join("webapps.json");
        if let Ok(raw) = fs::read_to_string(&p) {
            if let Ok(v) = serde_json::from_str::<Vec<AddedWebApp>>(&raw) {
                return v;
            }
        }
        vec![
            AddedWebApp { id: "web-mail".into(), name: "Webmail".into(), url: "https://outlook.live.com/mail/".into(), icon: "mail".into() },
            AddedWebApp { id: "web-docs".into(), name: "Cloud Docs".into(), url: "https://www.office.com/".into(), icon: "doc".into() },
            AddedWebApp { id: "web-search".into(), name: "Web Search".into(), url: "https://duckduckgo.com/".into(), icon: "globe".into() },
        ]
    }

    pub fn remove_webapp(meta_dir: &Path, id: &str) -> Result<bool, String> {
        let mut apps = Self::load_added_webapps(meta_dir);
        let before = apps.len();
        apps.retain(|a| a.id != id);
        let raw = serde_json::to_string_pretty(&apps).map_err(|e| e.to_string())?;
        crate::enclave::atomic_write(&meta_dir.join("webapps.json"), raw.as_bytes())?;
        Ok(apps.len() < before)
    }

    pub fn add_webapp(meta_dir: &Path, name: &str, url: &str) -> Result<AddedWebApp, String> {
        if !url.starts_with("https://") {
            return Err("Only https:// web app URLs are permitted".to_string());
        }
        let mut apps = Self::load_added_webapps(meta_dir);
        if apps.len() >= 32 {
            return Err("Maximum of 32 user web apps reached".to_string());
        }
        let app = AddedWebApp {
            id: format!("web-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
            name: name.trim().to_string(),
            url: url.trim().to_string(),
            icon: "globe".to_string(),
        };
        apps.push(app.clone());
        let p = meta_dir.join("webapps.json");
        let raw = serde_json::to_string_pretty(&apps).map_err(|e| e.to_string())?;
        crate::enclave::atomic_write(&p, raw.as_bytes())?;
        Ok(app)
    }

    pub fn list_running(&mut self) -> Vec<RunningAppInfo> {
        let mut out = Vec::new();
        for (id, (child, started)) in self.children.iter_mut() {
            let alive = matches!(child.try_wait(), Ok(None));
            out.push(RunningAppInfo {
                app_id: id.clone(),
                pid: child.id(),
                started_at: started.clone(),
                alive,
            });
        }
        out
    }

    pub fn stop_app(&mut self, app_id: &str) -> Result<bool, String> {
        if let Some((mut child, _)) = self.children.remove(app_id) {
            let _ = child.kill();
            let _ = child.wait();
            return Ok(true);
        }
        Ok(false)
    }

    pub fn stop_all(&mut self) {
        for (_, (mut child, _)) in self.children.drain() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Drop for AppSupervisor {
    fn drop(&mut self) {
        self.stop_all();
    }
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    format!("{:x}", h.finalize())
}

pub fn dir_size_bytes(path: &Path) -> u64 {
    let mut total = 0u64;
    if let Ok(entries) = fs::read_dir(path) {
        for e in entries.flatten() {
            let p = e.path();
            if p.is_dir() {
                total = total.saturating_add(dir_size_bytes(&p));
            } else if let Ok(m) = e.metadata() {
                total = total.saturating_add(m.len());
            }
        }
    }
    total
}

/// "0.10.1" as numbers, so that it is newer than "0.9".
fn version_key(v: &str) -> Vec<u64> {
    let mut key: Vec<u64> = v
        .split('-')
        .next()
        .unwrap_or("")
        .split('.')
        .map(|n| n.parse().unwrap_or(0))
        .collect();
    while key.last() == Some(&0) {
        key.pop();
    }
    key
}

/// Check GitHub Releases for a newer Emacs OS release (vendor-agnostic public API).
pub fn check_github_update(repo: &str, current_version: &str) -> Result<serde_json::Value, String> {
    let url = format!("https://api.github.com/repos/{}/releases/latest", repo);
    let resp = crate::net::agent().get(&url)
        .set("User-Agent", "emacs-os-updater")
        .timeout(std::time::Duration::from_secs(6))
        .call()
        .map_err(|e| format!("Update check failed: {}", e))?;
    let v: serde_json::Value = resp.into_json().map_err(|e| e.to_string())?;
    let latest_tag = v["tag_name"].as_str().unwrap_or("").trim_start_matches('v');
    let update_available = version_key(latest_tag) > version_key(current_version);
    Ok(serde_json::json!({
        "current_version": current_version,
        "latest_version": latest_tag,
        "update_available": update_available,
        "release_url": v["html_url"].as_str().unwrap_or(""),
        "assets": v["assets"]
    }))
}

/// Download a release binary + SHA256SUMS, verify digest and `--print-version` probe,
/// and stage it inside `<data_root>/updates/` without ever executing an unverified file.
pub fn stage_verified_update(
    data_root: &Path,
    binary_url: &str,
    sums_url: &str,
    asset_name: &str,
) -> Result<serde_json::Value, String> {
    if !binary_url.starts_with("https://") || !sums_url.starts_with("https://") {
        return Err("Refusing non-HTTPS update URL".into());
    }
    let sums_text = crate::net::agent().get(sums_url)
        .set("User-Agent", "emacs-os-updater")
        .timeout(std::time::Duration::from_secs(15))
        .call()
        .map_err(|e| format!("Failed to fetch SHA256SUMS: {}", e))?
        .into_string()
        .map_err(|e| e.to_string())?;

    let expected = sums_text
        .lines()
        .find_map(|ln| {
            let mut it = ln.split_whitespace();
            let hash = it.next()?;
            let name = it.next()?.trim_start_matches('*');
            if name == asset_name {
                Some(hash.to_string())
            } else {
                None
            }
        })
        .ok_or_else(|| format!("Asset '{}' not listed in SHA256SUMS", asset_name))?;

    let bytes = download(binary_url, &expected)?;

    let updates_dir = data_root.join("updates");
    fs::create_dir_all(&updates_dir).map_err(|e| e.to_string())?;
    let staged = updates_dir.join(asset_name);
    crate::enclave::atomic_write(&staged, &bytes)?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&staged, fs::Permissions::from_mode(0o755));
    }

    // Verify the staged executable reports its version via --print-version.
    let probe = Command::new(&staged)
        .arg("--print-version")
        .output()
        .map_err(|e| format!("Failed to probe staged update binary: {}", e))?;
    if !probe.status.success() {
        let _ = fs::remove_file(&staged);
        return Err("Staged update binary failed --print-version probe; deleted.".into());
    }
    let probed_version = String::from_utf8_lossy(&probe.stdout).trim().to_string();
    Ok(serde_json::json!({
        "staged_path": staged.to_string_lossy(),
        "sha256": expected,
        "probed_version": probed_version,
        "verified": true
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::TcpListener;
    use tempfile::tempdir;

    #[test]
    fn test_versions_compare_as_numbers() {
        assert!(version_key("0.10.0") > version_key("0.9.3"));
        assert!(version_key("0.5.0") < version_key("0.5.1"));
        assert_eq!(version_key("1.0"), version_key("1.0.0"));
    }

    /// Serve a release of fd that contains its program, or something else.
    fn release_server(digest: impl Fn(&[u8]) -> String + Send + 'static) -> String {
        let mut zip = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        let opts = zip::write::SimpleFileOptions::default();
        zip.start_file(format!("fd-v9/{}", exe_name("fd")), opts).unwrap();
        zip.write_all(b"program").unwrap();
        let zip = zip.finish().unwrap().into_inner();
        let srv = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", srv.local_addr().unwrap());
        let url = base.clone();
        std::thread::spawn(move || {
            for mut s in srv.incoming().flatten() {
                let mut buf = [0u8; 4096];
                let n = s.read(&mut buf).unwrap_or(0);
                let body = if String::from_utf8_lossy(&buf[..n]).contains("/releases/latest") {
                    let asset = serde_json::json!({
                        "name": format!("fd-v9-{}", release_suffixes()[0].replace(".tar.gz", ".zip")),
                        "browser_download_url": format!("{}/file", url),
                        "digest": digest(&zip),
                    });
                    serde_json::json!({"tag_name": "v9.1", "assets": [asset]}).to_string().into_bytes()
                } else {
                    zip.clone()
                };
                let _ = s.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).as_bytes());
                let _ = s.write_all(&body);
            }
        });
        base
    }

    #[cfg(windows)] // elsewhere the release files are tar.gz
    #[test]
    fn test_install_unpacks_a_verified_release() {
        let dir = tempdir().unwrap();
        let api = release_server(|z| format!("sha256:{}", sha256_hex(z)));
        let r = install(dir.path(), "fd", &api).unwrap();
        assert_eq!(r["version"], "9.1");
        assert_eq!(fs::read(r["path"].as_str().unwrap()).unwrap(), b"program");
        install(dir.path(), "fd", &api).unwrap(); // over an existing one
    }

    #[cfg(windows)]
    #[test]
    fn test_install_refuses_wrong_or_missing_checksums() {
        let dir = tempdir().unwrap();
        let err = install(dir.path(), "fd", &release_server(|_| format!("sha256:{}", "0".repeat(64)))).unwrap_err();
        assert!(err.contains("damaged"), "{}", err);
        let err = install(dir.path(), "fd", &release_server(|_| String::new())).unwrap_err();
        assert!(err.contains("no checksum"), "{}", err);
        assert!(!dir.path().join("fd").exists());
        assert!(install(dir.path(), "openscad", "http://127.0.0.1:1").is_err());
    }
}
