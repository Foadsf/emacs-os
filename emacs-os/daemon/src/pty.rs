//! Managed interactive shell / terminal process sessions inside the workspace enclave.
//! Keeps every spawned shell scoped to the user's enclave working directory and kills
//! all child sessions cleanly when the daemon shuts down.

use chrono::Utc;
use serde::Serialize;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};

#[derive(Debug, Clone, Serialize)]
pub struct TerminalInfo {
    pub id: String,
    pub shell: String,
    pub cwd: String,
    pub pid: u32,
    pub alive: bool,
    pub started_at: String,
}

struct ManagedTerminal {
    info: TerminalInfo,
    child: Child,
    output_buf: Arc<Mutex<Vec<u8>>>,
}

pub struct TerminalManager {
    sessions: HashMap<String, ManagedTerminal>,
}

impl TerminalManager {
    pub fn new() -> Self {
        Self {
            sessions: HashMap::new(),
        }
    }

    pub fn spawn(&mut self, cwd: &Path, shell_override: Option<&str>) -> Result<TerminalInfo, String> {
        let (shell, args): (String, Vec<&str>) = match shell_override {
            Some(s) if !s.trim().is_empty() => (s.trim().to_string(), vec![]),
            _ => default_shell(),
        };

        let mut cmd = Command::new(&shell);
        cmd.args(&args)
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Failed to spawn terminal shell '{}': {}", shell, e))?;

        let pid = child.id();
        let buf = Arc::new(Mutex::new(Vec::<u8>::new()));

        if let Some(mut stdout) = child.stdout.take() {
            let b = Arc::clone(&buf);
            std::thread::spawn(move || pump_reader(&mut stdout, b));
        }
        if let Some(mut stderr) = child.stderr.take() {
            let b = Arc::clone(&buf);
            std::thread::spawn(move || pump_reader(&mut stderr, b));
        }

        let id = format!("term-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0));
        let info = TerminalInfo {
            id: id.clone(),
            shell,
            cwd: cwd.to_string_lossy().to_string(),
            pid,
            alive: true,
            started_at: Utc::now().to_rfc3339(),
        };
        self.sessions.insert(
            id,
            ManagedTerminal {
                info: info.clone(),
                child,
                output_buf: buf,
            },
        );
        Ok(info)
    }

    pub fn write(&mut self, id: &str, data: &str) -> Result<usize, String> {
        let term = self
            .sessions
            .get_mut(id)
            .ok_or_else(|| format!("Unknown terminal '{}'", id))?;
        let stdin = term
            .child
            .stdin
            .as_mut()
            .ok_or_else(|| "Terminal stdin closed".to_string())?;
        stdin.write_all(data.as_bytes()).map_err(|e| e.to_string())?;
        stdin.flush().map_err(|e| e.to_string())?;
        Ok(data.len())
    }

    pub fn read(&mut self, id: &str) -> Result<String, String> {
        let term = self
            .sessions
            .get_mut(id)
            .ok_or_else(|| format!("Unknown terminal '{}'", id))?;
        let mut guard = term.output_buf.lock().unwrap();
        let text = String::from_utf8_lossy(&guard).to_string();
        guard.clear();
        Ok(text)
    }

    pub fn list(&mut self) -> Vec<TerminalInfo> {
        let mut out = Vec::new();
        for term in self.sessions.values_mut() {
            term.info.alive = matches!(term.child.try_wait(), Ok(None));
            out.push(term.info.clone());
        }
        out
    }

    pub fn close(&mut self, id: &str) -> bool {
        if let Some(mut term) = self.sessions.remove(id) {
            let _ = term.child.kill();
            let _ = term.child.wait();
            return true;
        }
        false
    }

    pub fn close_all(&mut self) {
        for (_, mut term) in self.sessions.drain() {
            let _ = term.child.kill();
            let _ = term.child.wait();
        }
    }
}

impl Drop for TerminalManager {
    fn drop(&mut self) {
        self.close_all();
    }
}

fn pump_reader<R: Read>(reader: &mut R, out: Arc<Mutex<Vec<u8>>>) {
    let mut chunk = [0u8; 4096];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let mut guard = out.lock().unwrap();
                if guard.len() > 256 * 1024 {
                    let drop_n = guard.len() - 128 * 1024;
                    guard.drain(0..drop_n);
                }
                guard.extend_from_slice(&chunk[..n]);
            }
        }
    }
}

fn default_shell() -> (String, Vec<&'static str>) {
    #[cfg(windows)]
    {
        ("cmd.exe".to_string(), vec!["/Q"])
    }
    #[cfg(not(windows))]
    {
        let sh = std::env::var("SHELL").unwrap_or_else(|_| "/bin/sh".to_string());
        (sh, vec![])
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_terminal_spawn_write_read_close() {
        let dir = tempdir().unwrap();
        let mut mgr = TerminalManager::new();
        let info = mgr.spawn(dir.path(), None).unwrap();
        assert!(info.alive);
        let cmd = if cfg!(windows) {
            "echo EMACS_OS_PTY_OK\r\n"
        } else {
            "echo EMACS_OS_PTY_OK\n"
        };
        mgr.write(&info.id, cmd).unwrap();
        let mut acc = String::new();
        for _ in 0..40 {
            std::thread::sleep(std::time::Duration::from_millis(100));
            acc.push_str(&mgr.read(&info.id).unwrap());
            if acc.contains("EMACS_OS_PTY_OK") {
                break;
            }
        }
        assert!(acc.contains("EMACS_OS_PTY_OK"), "unexpected terminal output: {}", acc);
        assert!(mgr.close(&info.id));
    }
}
