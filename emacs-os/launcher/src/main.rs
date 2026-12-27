use flate2::read::GzDecoder;
use sha2::{Digest, Sha256};
use std::env;
use std::fs;
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::process::Command;
use tar::Archive;

include!(concat!(env!("OUT_DIR"), "/embedded_bundle.rs"));

const VERSION: &str = env!("CARGO_PKG_VERSION");

fn main() {
    let raw_args: Vec<String> = env::args().skip(1).collect();
    let mut force_tui = false;
    let mut force_gui = false;
    let mut selftest = false;
    let mut data_override: Option<PathBuf> = None;
    let mut passthrough: Vec<String> = Vec::new();

    let mut i = 0;
    while i < raw_args.len() {
        match raw_args[i].as_str() {
            "--print-version" => {
                println!("{}", VERSION);
                return;
            }
            "--selftest" => {
                selftest = true;
            }
            "--tui" => {
                force_tui = true;
            }
            "--gui" => {
                force_gui = true;
            }
            "--data-dir" if i + 1 < raw_args.len() => {
                i += 1;
                data_override = Some(PathBuf::from(&raw_args[i]));
            }
            other => {
                passthrough.push(other.to_string());
            }
        }
        i += 1;
    }

    let root = match resolve_runtime_root() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("Emacs OS bootstrap error: {}", e);
            std::process::exit(1);
        }
    };

    let emacs_bin = find_emacs_binary(&root);
    let daemon_bin = find_daemon_binary(&root);
    let data_dir = data_override.unwrap_or_else(resolve_portable_data_dir);

    if selftest {
        if let Err(e) = run_selftest(&root, &emacs_bin, &daemon_bin, &data_dir) {
            eprintln!("SELFTEST FAILED: {}", e);
            std::process::exit(1);
        }
        return;
    }

    let mut cmd = Command::new(&emacs_bin);
    apply_portable_env(&mut cmd, &root, &daemon_bin, &data_dir);

    // Auto-detect TUI when requested or when running on a headless Unix terminal without display.
    let use_tui = if force_gui {
        false
    } else if force_tui {
        true
    } else {
        should_default_to_tui()
    };

    if use_tui && !passthrough.iter().any(|a| a == "-nw" || a == "--no-window-system") {
        cmd.arg("-nw");
    }

    // Pass bundled pdmp explicitly when present beside runtime root.
    let pdmp = find_pdmp(&root);
    if let Some(p) = pdmp {
        if !passthrough.iter().any(|a| a == "--dump-file") {
            cmd.arg("--dump-file").arg(p);
        }
    }

    // Auto-boot the Emacs OS shell reliably on normal interactive launches so host
    // ~/.emacs.d configs never hijack or break the portable desktop experience.
    let is_meta_or_raw = passthrough.iter().any(|a| {
        matches!(
            a.as_str(),
            "--batch" | "-batch" | "--version" | "-version" | "--help" | "-h" | "-Q" | "--quick" | "-q" | "--no-emacs-os"
        )
    });
    let filtered: Vec<String> = passthrough
        .into_iter()
        .filter(|a| a != "--no-emacs-os")
        .collect();
    if !is_meta_or_raw {
        cmd.args(["-Q", "-l", "emacs-os-boot", "-f", "emacs-os-start"]);
    }

    cmd.args(&filtered);
    match cmd.status() {
        Ok(status) => std::process::exit(status.code().unwrap_or(0)),
        Err(e) => {
            eprintln!("Failed to launch Emacs OS ({}): {}", emacs_bin.display(), e);
            std::process::exit(1);
        }
    }
}

fn resolve_runtime_root() -> Result<PathBuf, String> {
    if HAS_EMBEDDED_BUNDLE {
        verify_embedded_digest()?;
        let cache_root = select_cache_root().join(&BUNDLE_SHA256[..16]);
        let stamp = cache_root.join(".emacs-os-bundle.sha256");
        let already_ok = fs::read_to_string(&stamp)
            .map(|s| s.trim() == BUNDLE_SHA256)
            .unwrap_or(false);
        if !already_ok {
            let staging = cache_root.with_extension("staging");
            if staging.exists() {
                let _ = fs::remove_dir_all(&staging);
            }
            fs::create_dir_all(&staging).map_err(|e| format!("create staging: {}", e))?;
            let gz = GzDecoder::new(Cursor::new(BUNDLE_BYTES));
            let mut archive = Archive::new(gz);
            archive
                .unpack(&staging)
                .map_err(|e| format!("unpack embedded bundle: {}", e))?;
            fs::write(&staging.join(".emacs-os-bundle.sha256"), BUNDLE_SHA256)
                .map_err(|e| e.to_string())?;
            if cache_root.exists() {
                let _ = fs::remove_dir_all(&cache_root);
            }
            fs::rename(&staging, &cache_root).map_err(|e| format!("commit cache: {}", e))?;
        }
        return Ok(cache_root);
    }

    if let Ok(env_root) = env::var("EMACS_OS_ROOT") {
        let p = PathBuf::from(env_root);
        if p.exists() {
            return Ok(p);
        }
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            let sibling = dir.join("emacs-os-runtime");
            if sibling.exists() {
                return Ok(sibling);
            }
            return Ok(dir.to_path_buf());
        }
    }
    Err("No embedded bundle and no EMACS_OS_ROOT found".to_string())
}

fn verify_embedded_digest() -> Result<(), String> {
    let mut h = Sha256::new();
    h.update(BUNDLE_BYTES);
    let actual = format!("{:x}", h.finalize());
    if actual != BUNDLE_SHA256 {
        return Err("Embedded payload SHA-256 verification failed".to_string());
    }
    Ok(())
}

fn select_cache_root() -> PathBuf {
    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            let probe = dir.join(".emacs-os-cache");
            if fs::create_dir_all(&probe).is_ok() {
                return probe;
            }
        }
    }
    if cfg!(windows) {
        if let Ok(local) = env::var("LOCALAPPDATA") {
            return PathBuf::from(local).join("EmacsOS").join("cache");
        }
    }
    if let Ok(xdg) = env::var("XDG_CACHE_HOME") {
        return PathBuf::from(xdg).join("emacs-os");
    }
    if let Ok(home) = env::var("HOME") {
        return PathBuf::from(home).join(".cache").join("emacs-os");
    }
    env::temp_dir().join("emacs-os-cache")
}

fn resolve_portable_data_dir() -> PathBuf {
    if let Ok(d) = env::var("EMACS_OS_DATA") {
        if !d.trim().is_empty() {
            return PathBuf::from(d);
        }
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            let portable = dir.join("emacs-os-data");
            if fs::create_dir_all(&portable).is_ok() {
                return portable;
            }
        }
    }
    if cfg!(windows) {
        if let Ok(local) = env::var("LOCALAPPDATA") {
            return PathBuf::from(local).join("EmacsOS").join("data");
        }
    }
    if let Ok(home) = env::var("HOME") {
        return PathBuf::from(home).join(".local").join("share").join("emacs-os");
    }
    env::temp_dir().join("emacs-os-data")
}

fn find_emacs_binary(root: &Path) -> PathBuf {
    if let Ok(explicit) = env::var("EMACS_OS_EMACS_BIN") {
        let p = PathBuf::from(explicit);
        if p.exists() {
            return p;
        }
    }
    let candidates = if cfg!(windows) {
        vec![
            root.join("bin").join("emacs.exe"),
            root.join("src").join("emacs.exe"),
            root.join("emacs.exe"),
        ]
    } else if cfg!(target_os = "macos") {
        vec![
            root.join("bin").join("emacs"),
            root.join("src").join("emacs"),
            root.join("emacs"),
            PathBuf::from("/Applications/Emacs.app/Contents/MacOS/Emacs"),
            PathBuf::from("/opt/homebrew/bin/emacs"),
            PathBuf::from("/usr/local/bin/emacs"),
        ]
    } else {
        vec![
            root.join("bin").join("emacs"),
            root.join("src").join("emacs"),
            root.join("emacs"),
        ]
    };
    candidates.into_iter().find(|p| p.exists()).unwrap_or_else(|| {
        if cfg!(windows) {
            PathBuf::from("emacs.exe")
        } else {
            PathBuf::from("emacs")
        }
    })
}

fn find_daemon_binary(root: &Path) -> PathBuf {
    let name = if cfg!(windows) {
        "emacs-os-daemon.exe"
    } else {
        "emacs-os-daemon"
    };
    for c in [root.join("bin").join(name), root.join(name)] {
        if c.exists() {
            return c;
        }
    }
    PathBuf::from(name)
}

fn find_pdmp(root: &Path) -> Option<PathBuf> {
    for c in [
        root.join("bin").join("emacs.pdmp"),
        root.join("libexec").join("emacs.pdmp"),
        root.join("src").join("emacs.pdmp"),
    ] {
        if c.exists() {
            return Some(c);
        }
    }
    None
}

fn apply_portable_env(cmd: &mut Command, root: &Path, daemon_bin: &Path, data_dir: &Path) {
    cmd.env("EMACS_OS_ROOT", root);
    cmd.env("EMACS_OS_DATA", data_dir);
    cmd.env("EMACS_OS_DAEMON_BIN", daemon_bin);

    let lisp = root.join("share").join("emacs").join("lisp");
    let lisp_alt = root.join("lisp");
    let lisp_dir = if lisp.exists() { lisp } else { lisp_alt };
    if lisp_dir.exists() {
        let eos_lisp = lisp_dir.join("emacs-os");
        let sep = if cfg!(windows) { ";" } else { ":" };
        let val = if eos_lisp.exists() {
            format!("{}{}{}", eos_lisp.display(), sep, lisp_dir.display())
        } else {
            lisp_dir.display().to_string()
        };
        cmd.env("EMACSLOADPATH", val);
    }

    for etc in [root.join("share").join("emacs").join("etc"), root.join("etc")] {
        if etc.exists() {
            if etc.join("charsets").exists() {
                cmd.env("EMACSDATA", &etc);
            }
            if etc.join("DOC").exists() {
                cmd.env("EMACSDOC", &etc);
            }
            break;
        }
    }

    // Prepend bundled bin/lib directories so bundled DLLs/shared libs resolve portably.
    let bin_dir = root.join("bin");
    if bin_dir.exists() {
        let cur = env::var("PATH").unwrap_or_default();
        let sep = if cfg!(windows) { ";" } else { ":" };
        cmd.env("PATH", format!("{}{}{}", bin_dir.display(), sep, cur));
    }
    #[cfg(target_os = "linux")]
    {
        let lib_dir = root.join("lib");
        if lib_dir.exists() {
            let cur = env::var("LD_LIBRARY_PATH").unwrap_or_default();
            cmd.env("LD_LIBRARY_PATH", format!("{}:{}", lib_dir.display(), cur));
        }
    }
}

#[cfg(unix)]
fn should_default_to_tui() -> bool {
    env::var("DISPLAY").map(|s| s.is_empty()).unwrap_or(true)
        && env::var("WAYLAND_DISPLAY").map(|s| s.is_empty()).unwrap_or(true)
        && !cfg!(target_os = "macos")
}

#[cfg(windows)]
fn should_default_to_tui() -> bool {
    false
}

fn run_selftest(root: &Path, emacs_bin: &Path, daemon_bin: &Path, data_dir: &Path) -> Result<(), String> {
    if daemon_bin.exists() {
        let out = Command::new(daemon_bin)
            .args(["--selftest", "--data-dir"])
            .arg(data_dir)
            .output()
            .map_err(|e| format!("daemon selftest spawn: {}", e))?;
        if !out.status.success() {
            return Err(String::from_utf8_lossy(&out.stderr).to_string());
        }
        println!("daemon: {}", String::from_utf8_lossy(&out.stdout).trim());
    }
    if emacs_bin.exists() {
        let mut cmd = Command::new(emacs_bin);
        apply_portable_env(&mut cmd, root, daemon_bin, data_dir);
        let out = cmd
            .arg("--version")
            .output()
            .map_err(|e| format!("emacs --version spawn: {}", e))?;
        if !out.status.success() {
            return Err(String::from_utf8_lossy(&out.stderr).to_string());
        }
        let first = String::from_utf8_lossy(&out.stdout)
            .lines()
            .next()
            .unwrap_or("")
            .to_string();
        println!("emacs: {}", first);
    }
    println!(
        "launcher: ok (version={}, embedded_bundle={})",
        VERSION, HAS_EMBEDDED_BUNDLE
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_launcher_defaults() {
        assert!(!VERSION.is_empty());
        let d = resolve_portable_data_dir();
        assert!(!d.as_os_str().is_empty());
    }
}
