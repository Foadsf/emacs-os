use flate2::read::GzDecoder;
use sha2::{Digest, Sha256};
use std::env;
use std::fs;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::sync::mpsc::sync_channel;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};
use tar::Archive;

#[cfg(windows)]
mod windows;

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

    let is_nw = |a: &String| a == "-nw" || a == "--no-window-system";
    // Raw Emacs invocations keep the caller's console and get no shell.
    let is_meta_or_raw = passthrough.iter().any(|a| {
        matches!(
            a.as_str(),
            "--batch" | "-batch" | "--version" | "-version" | "--help" | "-h" | "-Q" | "--quick" | "-q" | "--no-emacs-os"
        )
    });
    // Auto-detect TUI when requested or when running on a headless Unix terminal without display.
    let use_tui = !force_gui && (force_tui || passthrough.iter().any(is_nw) || should_default_to_tui());
    let mode = if selftest || is_meta_or_raw {
        Mode::Tool
    } else if use_tui {
        Mode::Tui
    } else {
        Mode::Gui
    };

    #[cfg(windows)]
    match mode {
        Mode::Gui => windows::detach_own_console(),
        Mode::Tui => windows::prepare_console(),
        Mode::Tool => {}
    }

    let root = match resolve_runtime_root(mode) {
        Ok(r) => r,
        Err(e) => fail(&format!("Emacs OS could not start: {}", e)),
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

    let mut cmd = emacs_command(&root, &emacs_bin);
    apply_portable_env(&mut cmd, &root, &daemon_bin, &data_dir);

    if use_tui && !passthrough.iter().any(is_nw) {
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
    let filtered: Vec<String> = passthrough
        .into_iter()
        .filter(|a| a != "--no-emacs-os")
        .collect();
    if !is_meta_or_raw {
        cmd.args(["-Q", "-l", "emacs-os-boot", "-f", "emacs-os-start"]);
    }

    cmd.args(&filtered);
    run_emacs(cmd, mode, &emacs_bin)
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Gui,
    Tui,
    /// Self-test or a raw Emacs invocation such as `--batch`.
    Tool,
}

/// Report a fatal error where the user can see it, and exit.
fn fail(message: &str) -> ! {
    eprintln!("{}", message);
    #[cfg(windows)]
    if !windows::has_console() {
        windows::error_box(message);
    }
    std::process::exit(1);
}

/// Become Emacs: no parent is left between it and the terminal or session.
#[cfg(unix)]
fn run_emacs(mut cmd: Command, _mode: Mode, emacs_bin: &Path) -> ! {
    use std::os::unix::process::CommandExt;
    let e = cmd.exec();
    fail(&format!("Failed to launch Emacs OS ({}): {}", emacs_bin.display(), e))
}

#[cfg(windows)]
fn run_emacs(mut cmd: Command, mode: Mode, emacs_bin: &Path) -> ! {
    use std::os::windows::process::CommandExt;
    if mode == Mode::Gui {
        cmd.creation_flags(windows::CREATE_NO_WINDOW);
    }
    match cmd.status() {
        Ok(status) => std::process::exit(status.code().unwrap_or(1)),
        Err(e) => fail(&format!("Failed to launch Emacs OS ({}): {}", emacs_bin.display(), e)),
    }
}

const STAMP: &str = ".emacs-os-bundle.sha256";

fn resolve_runtime_root(mode: Mode) -> Result<PathBuf, String> {
    if HAS_EMBEDDED_BUNDLE {
        let cache = select_cache_root();
        let cache_root = cache.join(&BUNDLE_SHA256[..16]);
        if !is_unpacked(&cache_root) {
            verify_embedded_digest()?;
            // Name the staging directory after this process: a second launcher
            // may be unpacking at the same time.
            let staging = cache.join(format!("{}.staging-{}", &BUNDLE_SHA256[..16], std::process::id()));
            let result = unpack_with_progress(&staging, mode).and_then(|()| commit(&staging, &cache_root));
            if result.is_err() {
                let _ = fs::remove_dir_all(&staging);
            }
            result?;
            remove_unused_runtimes(&cache, &cache_root);
        }
        if let Ok(f) = fs::File::options().append(true).open(cache_root.join(STAMP)) {
            let _ = f.set_modified(SystemTime::now());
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

fn is_unpacked(cache_root: &Path) -> bool {
    fs::read_to_string(cache_root.join(STAMP))
        .map(|s| s.trim() == BUNDLE_SHA256)
        .unwrap_or(false)
}

fn unpack_with_progress(staging: &Path, mode: Mode) -> Result<(), String> {
    let _ = fs::remove_dir_all(staging);
    fs::create_dir_all(staging).map_err(|e| format!("create {}: {}", staging.display(), e))?;
    #[cfg(windows)]
    let _window = (mode == Mode::Gui).then(windows::show_progress);
    if mode != Mode::Gui {
        eprintln!("Getting Emacs OS {} ready (first start only)...", VERSION);
    }
    unpack_bundle(BUNDLE_BYTES, staging, &|done, total| {
        #[cfg(windows)]
        windows::set_progress(done, total);
        #[cfg(not(windows))]
        let _ = (done, total);
    })?;
    fs::write(staging.join(STAMP), BUNDLE_SHA256).map_err(|e| e.to_string())
}

/// Move a finished staging directory into place.
fn commit(staging: &Path, cache_root: &Path) -> Result<(), String> {
    for attempt in 0.. {
        if is_unpacked(cache_root) {
            // Another launcher was faster.
            let _ = fs::remove_dir_all(staging);
            return Ok(());
        }
        if cache_root.exists() {
            let _ = fs::remove_dir_all(cache_root);
        }
        match fs::rename(staging, cache_root) {
            Ok(()) => return Ok(()),
            // Virus scanners keep new files open for a moment.
            Err(_) if attempt < 40 => std::thread::sleep(Duration::from_millis(250)),
            Err(e) => return Err(format!("install into {}: {}", cache_root.display(), e)),
        }
    }
    unreachable!()
}

/// Counts the compressed bytes that have been read.
struct CountingReader<'a, F: Fn(u64, u64)> {
    data: &'a [u8],
    total: u64,
    report: &'a F,
}

impl<F: Fn(u64, u64)> Read for CountingReader<'_, F> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.data.read(buf)?;
        (self.report)(self.total - self.data.len() as u64, self.total);
        Ok(n)
    }
}

/// Unpack a tar.gz into DEST.  Decompression is sequential, but most of the
/// time goes to creating thousands of files that a virus scanner looks at one
/// by one, so several threads write them.  All files get the same time: Emacs
/// complains about a compiled file that is older than its source.
fn unpack_bundle<F: Fn(u64, u64)>(bundle: &[u8], dest: &Path, report: &F) -> Result<(), String> {
    type Job = (PathBuf, Vec<u8>, u32);
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).clamp(2, 8);
    let (tx, rx) = sync_channel::<Job>(threads * 8);
    let rx = Arc::new(Mutex::new(rx));
    let reader = CountingReader { data: bundle, total: bundle.len() as u64, report };
    let mut archive = Archive::new(GzDecoder::new(reader));
    let time = SystemTime::now();

    std::thread::scope(|scope| {
        let writers: Vec<_> = (0..threads)
            .map(|_| {
                let rx = Arc::clone(&rx);
                scope.spawn(move || -> Result<(), String> {
                    loop {
                        let job = rx.lock().unwrap().recv();
                        let Ok((path, data, mode)) = job else { return Ok(()) };
                        write_file(&path, &data, mode, time).map_err(|e| format!("write {}: {}", path.display(), e))?;
                    }
                })
            })
            .collect();
        // The writers hold the only receivers now, so that sending fails, and
        // unpacking stops, when all of them have given up.
        drop(rx);

        let mut read = || -> std::io::Result<()> {
            let mut last_dir = PathBuf::new();
            for entry in archive.entries()? {
                let mut entry = entry?;
                let rel = entry.path()?.into_owned();
                if !rel.components().all(|c| matches!(c, Component::Normal(_) | Component::CurDir)) {
                    return Err(std::io::Error::other(format!("unsafe path {}", rel.display())));
                }
                let path = dest.join(rel);
                if entry.header().entry_type().is_file() {
                    let dir = path.parent().unwrap_or(dest);
                    if dir != last_dir {
                        fs::create_dir_all(dir)?;
                        last_dir = dir.to_path_buf();
                    }
                    let mode = entry.header().mode().unwrap_or(0o644);
                    let mut data = Vec::with_capacity(entry.size() as usize);
                    entry.read_to_end(&mut data)?;
                    if tx.send((path, data, mode)).is_err() {
                        break;
                    }
                } else {
                    entry.unpack_in(dest)?;
                }
            }
            Ok(())
        };
        let read_result = read().map_err(|e| format!("unpack: {}", e));
        drop(tx);
        for w in writers {
            w.join().map_err(|_| "unpack: writer thread died".to_string())??;
        }
        read_result
    })
}

fn write_file(path: &Path, data: &[u8], _mode: u32, time: SystemTime) -> std::io::Result<()> {
    let mut file = fs::File::create(path)?;
    file.write_all(data)?;
    file.set_modified(time)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(_mode & 0o777))?;
    }
    Ok(())
}

/// Every version unpacks into a directory of its own.  Remove those that no
/// launcher has used for a month.
fn remove_unused_runtimes(cache: &Path, current: &Path) {
    const KEEP: Duration = Duration::from_secs(30 * 24 * 3600);
    let Ok(entries) = fs::read_dir(cache) else { return };
    for dir in entries.flatten().map(|e| e.path()) {
        let unused = fs::metadata(dir.join(STAMP))
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .is_some_and(|age| age > KEEP);
        if unused && dir != current {
            let _ = fs::remove_dir_all(&dir);
        }
    }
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
            root.join("Emacs.app").join("Contents").join("MacOS").join("Emacs"),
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

/// The bundled `libexec/emacs/VERSION/CONFIGURATION` directory.
fn find_helper_dir(root: &Path) -> Option<PathBuf> {
    let subdir = |dir: PathBuf| {
        fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).find(|p| p.is_dir())
    };
    subdir(subdir(root.join("libexec").join("emacs"))?)
}

/// The command that starts Emacs.  The Linux bundle has the C library and its
/// loader too, so that Emacs runs on every distribution.  The path of the
/// libraries is an argument, not LD_LIBRARY_PATH: programs that Emacs starts
/// belong to the host and need the libraries of the host.
fn emacs_command(root: &Path, emacs_bin: &Path) -> Command {
    let lib = root.join("lib");
    let loader = fs::read_dir(&lib).ok().and_then(|d| {
        d.flatten().map(|e| e.path()).find(|p| p.file_name().is_some_and(|n| n.to_string_lossy().starts_with("ld-linux")))
    });
    match loader {
        Some(loader) if emacs_bin.starts_with(root) => {
            let mut cmd = Command::new(loader);
            cmd.arg("--inhibit-cache").arg("--library-path").arg(&lib).arg("--argv0").arg(emacs_bin).arg(emacs_bin);
            cmd
        }
        _ => Command::new(emacs_bin),
    }
}

/// The value of EMACSLOADPATH for the bundled Lisp in LISP_DIR.
fn load_path(lisp_dir: &Path) -> String {
    let sep = if cfg!(windows) { ";" } else { ":" };
    let eos_lisp = lisp_dir.join("emacs-os");
    let mut dirs = Vec::new();
    if eos_lisp.exists() {
        dirs.push(eos_lisp.display().to_string());
    }
    dirs.push(lisp_dir.display().to_string());
    let has_emacs_lisp = ["simple.elc", "simple.el", "simple.el.gz"].iter().any(|n| lisp_dir.join(n).exists());
    if !has_emacs_lisp {
        // Emacs.app brings its own Lisp: an empty element stands for it.
        // Without that, Emacs finds none of its libraries.
        dirs.push(String::new());
    }
    dirs.join(sep)
}

fn apply_portable_env(cmd: &mut Command, root: &Path, daemon_bin: &Path, data_dir: &Path) {
    cmd.env("EMACS_OS_ROOT", root);
    cmd.env("EMACS_OS_DATA", data_dir);
    cmd.env("EMACS_OS_DAEMON_BIN", daemon_bin);

    let lisp = root.join("share").join("emacs").join("lisp");
    let lisp_alt = root.join("lisp");
    let lisp_dir = if lisp.exists() { lisp } else { lisp_alt };
    if lisp_dir.exists() {
        cmd.env("EMACSLOADPATH", load_path(&lisp_dir));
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

    // Helper programs: cmdproxy (the shell on Windows), hexl, movemail...
    if let Some(helpers) = find_helper_dir(root) {
        cmd.env("EMACSPATH", helpers);
    }

    // Prepend bundled bin/lib directories so bundled DLLs/shared libs resolve portably.
    let bin_dir = root.join("bin");
    if bin_dir.exists() {
        let cur = env::var("PATH").unwrap_or_default();
        let sep = if cfg!(windows) { ";" } else { ":" };
        cmd.env("PATH", format!("{}{}{}", bin_dir.display(), sep, cur));
    }
    #[cfg(target_os = "linux")]
    if root.join("lib").exists() {
        // Plug-ins of the host are built for other libraries than the bundled ones.
        // emacs-os-boot.el takes these variables back for the programs that Emacs starts.
        cmd.env("GDK_PIXBUF_MODULE_FILE", "/dev/null");
        cmd.env("GTK_IM_MODULE_FILE", "/dev/null");
        cmd.env("GIO_MODULE_DIR", root.join("lib").join("gio"));
        cmd.env("GSETTINGS_SCHEMA_DIR", root.join("share").join("glib-2.0").join("schemas"));
        // Descriptions of terminals, for hosts that have none.
        if env::var_os("TERMINFO_DIRS").is_none() {
            cmd.env("TERMINFO_DIRS", format!("/etc/terminfo:/lib/terminfo:/usr/share/terminfo:{}", root.join("share").join("terminfo").display()));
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
    for (what, path) in [("Emacs", emacs_bin), ("the service", daemon_bin)] {
        if !path.exists() {
            return Err(format!("{} is missing ({})", what, path.display()));
        }
    }
    let out = Command::new(daemon_bin)
        .args(["--selftest", "--data-dir"])
        .arg(data_dir)
        .output()
        .map_err(|e| format!("daemon selftest spawn: {}", e))?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).to_string());
    }
    println!("daemon: {}", String::from_utf8_lossy(&out.stdout).trim());

    // Load the shell, not only `--version`: that also works without any Lisp.
    let mut cmd = emacs_command(root, emacs_bin);
    apply_portable_env(&mut cmd, root, daemon_bin, data_dir);
    let out = cmd
        .args(["-Q", "--batch", "-l", "emacs-os-boot", "--eval", "(princ (emacs-version))"])
        .output()
        .map_err(|e| format!("start Emacs ({}): {}", emacs_bin.display(), e))?;
    let text = String::from_utf8_lossy(&out.stdout);
    if !out.status.success() || !text.contains("GNU Emacs") {
        return Err(format!("the shell does not load: {}", String::from_utf8_lossy(&out.stderr).trim()));
    }
    println!("emacs: {}", text.lines().next().unwrap_or(""));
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

    fn bundle(files: &[(&str, &[u8])]) -> Vec<u8> {
        let gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        let mut tar = tar::Builder::new(gz);
        for (name, data) in files {
            let mut h = tar::Header::new_gnu();
            h.set_size(data.len() as u64);
            h.set_mode(0o755);
            // `set_path` refuses "..", which is what one test needs.
            h.as_gnu_mut().unwrap().name[..name.len()].copy_from_slice(name.as_bytes());
            h.set_cksum();
            tar.append(&h, *data).unwrap();
        }
        tar.into_inner().unwrap().finish().unwrap()
    }

    fn scratch(name: &str) -> PathBuf {
        let d = env::temp_dir().join(format!("emacs-os-launcher-{}-{}", name, std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn test_unpack_writes_every_file_and_reports_progress() {
        let dir = scratch("unpack");
        let names: Vec<String> = (0..300).map(|i| format!("d{}/f{}", i % 7, i)).collect();
        let files: Vec<(&str, &[u8])> = names.iter().map(|n| (n.as_str(), n.as_bytes())).collect();
        let last = Mutex::new((0, 0));
        unpack_bundle(&bundle(&files), &dir, &|d, t| *last.lock().unwrap() = (d, t)).unwrap();
        for n in &names {
            assert_eq!(fs::read_to_string(dir.join(n)).unwrap(), *n);
        }
        let time = |n: &String| fs::metadata(dir.join(n)).unwrap().modified().unwrap();
        assert!(names.iter().all(|n| time(n) == time(&names[0])), "files have different times");
        let (done, total) = *last.lock().unwrap();
        assert!(total > 0 && done == total);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn test_unpack_refuses_to_leave_the_directory() {
        let dir = scratch("escape");
        assert!(unpack_bundle(&bundle(&[("../escaped", b"x")]), &dir.join("in"), &|_, _| ()).is_err());
        assert!(!dir.join("escaped").exists());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn test_unpack_reports_a_file_that_cannot_be_written() {
        let dir = scratch("blocked");
        fs::create_dir_all(dir.join("a")).unwrap(); // a directory where a file belongs
        assert!(unpack_bundle(&bundle(&[("a", b"x")]), &dir, &|_, _| ()).is_err());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn test_load_path_keeps_the_lisp_of_an_emacs_that_brings_its_own() {
        let dir = scratch("loadpath");
        fs::create_dir_all(dir.join("emacs-os")).unwrap();
        let sep = if cfg!(windows) { ";" } else { ":" };
        assert!(load_path(&dir).ends_with(sep), "no Lisp of Emacs in the bundle: {}", load_path(&dir));
        fs::write(dir.join("simple.elc"), b"").unwrap();
        assert!(load_path(&dir).ends_with(&dir.display().to_string()));
        assert!(load_path(&dir).starts_with(&dir.join("emacs-os").display().to_string()));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn test_emacs_starts_through_the_bundled_loader() {
        let dir = scratch("loader");
        let emacs = dir.join("bin").join("emacs");
        assert_eq!(emacs_command(&dir, &emacs).get_program(), emacs.as_os_str());
        fs::create_dir_all(dir.join("lib")).unwrap();
        fs::write(dir.join("lib").join("ld-linux-x86-64.so.2"), b"").unwrap();
        let cmd = emacs_command(&dir, &emacs);
        assert!(cmd.get_program().to_string_lossy().ends_with("ld-linux-x86-64.so.2"));
        assert_eq!(cmd.get_args().last().unwrap(), emacs.as_os_str());
        // An Emacs of the host uses the libraries of the host.
        assert_eq!(emacs_command(&dir, Path::new("/usr/bin/emacs")).get_program(), "/usr/bin/emacs");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn test_selftest_fails_without_emacs() {
        let dir = scratch("noemacs");
        let missing = dir.join("no-such-program");
        let err = run_selftest(&dir, &missing, &missing, &dir).unwrap_err();
        assert!(err.contains("Emacs is missing"), "{}", err);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn test_only_long_unused_runtimes_are_removed() {
        let dir = scratch("cleanup");
        let make = |name: &str, days: u64| {
            let d = dir.join(name);
            fs::create_dir_all(&d).unwrap();
            let f = fs::File::create(d.join(STAMP)).unwrap();
            f.set_modified(SystemTime::now() - Duration::from_secs(days * 24 * 3600)).unwrap();
            d
        };
        let (old, recent, current) = (make("old", 60), make("recent", 2), make("current", 60));
        let foreign = dir.join("not-ours");
        fs::create_dir_all(&foreign).unwrap();
        remove_unused_runtimes(&dir, &current);
        assert!(!old.exists() && recent.exists() && current.exists() && foreign.exists());
        fs::remove_dir_all(&dir).unwrap();
    }
}
