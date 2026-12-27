use chrono::Utc;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CatalogApp {
    pub id: String,
    pub name: String,
    pub category: String,
    pub description: String,
    pub version: String,
    pub license: String,
    pub homepage: String,
    pub download_url: String,
    pub sha256: String,
    pub binary_rel: String,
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

    /// Generic vendor-agnostic catalog of FLOSS engineering & productivity tools.
    pub fn default_catalog() -> Vec<CatalogApp> {
        vec![
            CatalogApp {
                id: "ripgrep".into(),
                name: "ripgrep".into(),
                category: "Developer".into(),
                description: "Ultra-fast recursive regex search tool (portable CLI)".into(),
                version: "14.1.1".into(),
                license: "MIT / Unlicense".into(),
                homepage: "https://github.com/BurntSushi/ripgrep".into(),
                download_url: "https://github.com/BurntSushi/ripgrep/releases".into(),
                sha256: "verify-from-release".into(),
                binary_rel: if cfg!(windows) { "rg.exe".into() } else { "rg".into() },
            },
            CatalogApp {
                id: "fd".into(),
                name: "fd-find".into(),
                category: "Developer".into(),
                description: "Fast user-friendly file finder".into(),
                version: "10.2.0".into(),
                license: "MIT / Apache-2.0".into(),
                homepage: "https://github.com/sharkdp/fd".into(),
                download_url: "https://github.com/sharkdp/fd/releases".into(),
                sha256: "verify-from-release".into(),
                binary_rel: if cfg!(windows) { "fd.exe".into() } else { "fd".into() },
            },
            CatalogApp {
                id: "openscad".into(),
                name: "OpenSCAD".into(),
                category: "Engineering / CAD".into(),
                description: "Script-first parametric 3D solid CAD modeler".into(),
                version: "2026".into(),
                license: "GPL-2.0".into(),
                homepage: "https://openscad.org".into(),
                download_url: "https://github.com/openscad/openscad/releases".into(),
                sha256: "verify-from-release".into(),
                binary_rel: if cfg!(windows) { "openscad.exe".into() } else { "openscad".into() },
            },
            CatalogApp {
                id: "solvespace".into(),
                name: "SolveSpace".into(),
                category: "Engineering / CAD".into(),
                description: "Parametric 2D/3D constraint-based CAD".into(),
                version: "3.1".into(),
                license: "GPL-3.0".into(),
                homepage: "https://solvespace.com".into(),
                download_url: "https://github.com/solvespace/solvespace/releases".into(),
                sha256: "verify-from-release".into(),
                binary_rel: if cfg!(windows) { "solvespace.exe".into() } else { "solvespace".into() },
            },
            CatalogApp {
                id: "rclone".into(),
                name: "rclone".into(),
                category: "Cloud Sync".into(),
                description: "Vendor-agnostic cloud storage sync (OneDrive, Google Drive, S3, WebDAV, SFTP)".into(),
                version: "1.69".into(),
                license: "MIT".into(),
                homepage: "https://rclone.org".into(),
                download_url: "https://github.com/rclone/rclone/releases".into(),
                sha256: "verify-from-release".into(),
                binary_rel: if cfg!(windows) { "rclone.exe".into() } else { "rclone".into() },
            },
        ]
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

    /// Download an HTTPS artifact and verify its exact SHA-256 digest before accepting it.
    pub fn verify_and_install_file(
        &self,
        app_id: &str,
        url: &str,
        expected_sha256: &str,
        filename: &str,
    ) -> Result<PathBuf, String> {
        if !url.starts_with("https://") {
            return Err("Refusing non-HTTPS download URL".to_string());
        }
        let resp = ureq::get(url)
            .timeout(std::time::Duration::from_secs(60))
            .call()
            .map_err(|e| format!("Download failed: {}", e))?;
        let mut bytes = Vec::new();
        resp.into_reader()
            .take(256 * 1024 * 1024)
            .read_to_end(&mut bytes)
            .map_err(|e| e.to_string())?;
        let actual = sha256_hex(&bytes);
        if !actual.eq_ignore_ascii_case(expected_sha256.trim()) {
            return Err(format!(
                "SHA-256 mismatch for {}: expected {}, got {}",
                app_id, expected_sha256, actual
            ));
        }
        let dir = self.apps_root.join(app_id);
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let dest = dir.join(filename);
        crate::enclave::atomic_write(&dest, &bytes)?;
        Ok(dest)
    }

    pub fn launch_installed(&mut self, app_id: &str, binary_rel: &str, args: &[String]) -> Result<u32, String> {
        let exe = self.apps_root.join(app_id).join(binary_rel);
        if !exe.exists() {
            return Err(format!("App '{}' is not installed at {}", app_id, exe.display()));
        }
        let child = Command::new(&exe)
            .args(args)
            .spawn()
            .map_err(|e| format!("Failed to spawn {}: {}", exe.display(), e))?;
        let pid = child.id();
        self.children
            .insert(app_id.to_string(), (child, Utc::now().to_rfc3339()));
        Ok(pid)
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

/// Check GitHub Releases for a newer Emacs OS release (vendor-agnostic public API).
pub fn check_github_update(repo: &str, current_version: &str) -> Result<serde_json::Value, String> {
    let url = format!("https://api.github.com/repos/{}/releases/latest", repo);
    let resp = ureq::get(&url)
        .set("User-Agent", "emacs-os-updater")
        .timeout(std::time::Duration::from_secs(6))
        .call()
        .map_err(|e| format!("Update check failed: {}", e))?;
    let v: serde_json::Value = resp.into_json().map_err(|e| e.to_string())?;
    let latest_tag = v["tag_name"].as_str().unwrap_or("").trim_start_matches('v');
    let update_available = !latest_tag.is_empty() && latest_tag != current_version;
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
    let sums_text = ureq::get(sums_url)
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

    let resp = ureq::get(binary_url)
        .set("User-Agent", "emacs-os-updater")
        .timeout(std::time::Duration::from_secs(120))
        .call()
        .map_err(|e| format!("Failed to download update binary: {}", e))?;
    let mut bytes = Vec::new();
    resp.into_reader()
        .take(256 * 1024 * 1024)
        .read_to_end(&mut bytes)
        .map_err(|e| e.to_string())?;

    let actual = sha256_hex(&bytes);
    if !actual.eq_ignore_ascii_case(&expected) {
        return Err(format!(
            "Update SHA-256 mismatch: expected {}, got {}",
            expected, actual
        ));
    }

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
        "sha256": actual,
        "probed_version": probed_version,
        "verified": true
    }))
}
