use chrono::Utc;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Component, Path, PathBuf};

const MAX_UNDO_ENTRIES: usize = 30;
const MAX_LIST_ENTRIES: usize = 5000;
const RESERVED_WIN_NAMES: &[&str] = &[
    "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionInfo {
    pub account: String,
    pub slot: String,
    pub display_name: String,
    pub remember: bool,
    pub locked: bool,
    pub signed_in_at: String,
    pub workspace_root: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct FsEntry {
    pub name: String,
    pub rel_path: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: String,
    pub sync_state: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct FsListResult {
    pub rel_dir: String,
    pub entries: Vec<FsEntry>,
    pub truncated: bool,
    pub total_seen: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct QuickLookResult {
    pub rel_path: String,
    pub kind: String,
    pub size: u64,
    pub preview_lines: Vec<String>,
    pub top_words: Vec<(String, usize)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UndoRecord {
    pub id: String,
    pub kind: String, // "rename" | "bulk_rename" | "move" | "copy" | "mkdir" | "delete"
    pub timestamp: String,
    pub pairs: Vec<(String, String)>, // (original_rel, current_rel_or_bin_id)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BinItem {
    pub id: String,
    pub original_rel: String,
    pub deleted_at: String,
    pub size: u64,
    pub is_dir: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecoveryDraft {
    pub id: String,
    pub title: String,
    pub target_rel: Option<String>,
    pub content: String,
    pub saved_at: String,
}

const LOCAL_ACCOUNT: &str = "local@workspace";
const PIN_ROUNDS: std::num::NonZeroU32 = std::num::NonZeroU32::new(300_000).unwrap();

#[derive(Serialize, Deserialize)]
struct SavedSessions {
    active: String,
    sessions: Vec<SessionInfo>,
}

#[derive(Serialize, Deserialize)]
struct SavedPin {
    salt: String,
    hash: String,
}

pub struct EnclaveManager {
    pub data_root: PathBuf,
    pub sessions: HashMap<String, SessionInfo>,
    pub active_slot: Option<String>,
}

impl EnclaveManager {
    pub fn new(data_root: PathBuf) -> Result<Self, String> {
        fs::create_dir_all(&data_root).map_err(|e| e.to_string())?;
        let mut mgr = Self {
            data_root,
            sessions: HashMap::new(),
            active_slot: None,
        };
        // Everybody who was signed in still is.
        if let Ok(saved) = fs::read_to_string(mgr.sessions_path()) {
            if let Ok(saved) = serde_json::from_str::<SavedSessions>(&saved) {
                for s in saved.sessions {
                    mgr.signin(&s.account, Some(&s.display_name), s.remember)?;
                }
                if mgr.sessions.contains_key(&saved.active) {
                    mgr.active_slot = Some(saved.active);
                }
            }
        }
        // There is always a local workspace that needs no account.
        if mgr.sessions.is_empty() {
            mgr.signin(LOCAL_ACCOUNT, Some("Local User"), true)?;
        }
        mgr.save_sessions()?;
        // Restarting must not get around the PIN.
        if mgr.has_pin() {
            mgr.lock()?;
        }
        Ok(mgr)
    }

    fn sessions_path(&self) -> PathBuf {
        self.data_root.join("sessions.json")
    }

    fn save_sessions(&self) -> Result<(), String> {
        let saved = SavedSessions {
            active: self.active_slot.clone().unwrap_or_default(),
            sessions: self.sessions.values().cloned().collect(),
        };
        let raw = serde_json::to_string_pretty(&saved).map_err(|e| e.to_string())?;
        atomic_write(&self.sessions_path(), raw.as_bytes())
    }

    fn pin_path(&self) -> Option<PathBuf> {
        Some(self.slot_root(self.active_slot.as_deref()?).join(".enclave").join("pin.json"))
    }

    pub fn has_pin(&self) -> bool {
        self.pin_path().is_some_and(|p| p.is_file())
    }

    fn pin_matches(&self, pin: &str) -> bool {
        let Some(saved) = self.pin_path().and_then(|p| fs::read_to_string(p).ok()) else { return true };
        let Ok(saved) = serde_json::from_str::<SavedPin>(&saved) else { return false };
        let (Ok(salt), Ok(hash)) = (crate::mail::b64_decode(&saved.salt), crate::mail::b64_decode(&saved.hash)) else {
            return false;
        };
        ring::pbkdf2::verify(ring::pbkdf2::PBKDF2_HMAC_SHA256, PIN_ROUNDS, &salt, pin.as_bytes(), &hash).is_ok()
    }

    /// Set, change or (with an empty NEW) remove the PIN of the active
    /// account.  Returns whether there is one now.
    pub fn set_pin(&mut self, current: &str, new: &str) -> Result<bool, String> {
        self.require_unlocked()?;
        if !self.pin_matches(current) {
            return Err("The current PIN is not correct".into());
        }
        let path = self.pin_path().ok_or("No active session")?;
        if new.is_empty() {
            let _ = fs::remove_file(path);
            return Ok(false);
        }
        if new.chars().count() < 4 {
            return Err("Use at least 4 characters".into());
        }
        let salt: [u8; 16] = rand::random();
        let mut hash = [0u8; 32];
        ring::pbkdf2::derive(ring::pbkdf2::PBKDF2_HMAC_SHA256, PIN_ROUNDS, &salt, new.as_bytes(), &mut hash);
        let saved = SavedPin { salt: crate::mail::b64_encode(&salt), hash: crate::mail::b64_encode(&hash) };
        let raw = serde_json::to_string(&saved).map_err(|e| e.to_string())?;
        atomic_write(&path, raw.as_bytes())?;
        Ok(true)
    }

    pub fn account_slot(account: &str) -> String {
        let mut hasher = Sha256::new();
        hasher.update(account.trim().to_lowercase().as_bytes());
        let hex = format!("{:x}", hasher.finalize());
        hex[..16].to_string()
    }

    pub fn signin(
        &mut self,
        account: &str,
        display_name: Option<&str>,
        remember: bool,
    ) -> Result<SessionInfo, String> {
        let trimmed = account.trim();
        if trimmed.is_empty() {
            return Err("Account identifier cannot be empty".to_string());
        }
        let slot = Self::account_slot(trimmed);
        let root = self.slot_root(&slot);
        let is_new = !root.join("files").is_dir();
        fs::create_dir_all(root.join("files")).map_err(|e| e.to_string())?;
        fs::create_dir_all(root.join(".enclave").join("bin")).map_err(|e| e.to_string())?;
        fs::create_dir_all(root.join(".enclave").join("recovery")).map_err(|e| e.to_string())?;
        fs::create_dir_all(root.join(".enclave").join("notes")).map_err(|e| e.to_string())?;

        // Seed a helpful Welcome note if workspace is brand new.
        let welcome = root.join("files").join("Welcome.org");
        if is_new {
            let _ = fs::write(
                &welcome,
                "#+TITLE: Welcome to Emacs OS\n\n* Quick Start\n- Press Ctrl+K (or C-c k) for the unified Command Palette & Search.\n- Press Alt+1..Alt+8 to switch virtual desktops.\n- Press Ctrl+Alt+C for the built-in Assistant drawer.\n- Press Ctrl+Alt+/ for the interactive keyboard shortcuts sheet.\n",
            );
        }

        let info = SessionInfo {
            account: trimmed.to_string(),
            slot: slot.clone(),
            display_name: display_name
                .map(|s| s.to_string())
                .unwrap_or_else(|| trimmed.split('@').next().unwrap_or(trimmed).to_string()),
            remember,
            locked: false,
            signed_in_at: Utc::now().to_rfc3339(),
            workspace_root: root.join("files").to_string_lossy().to_string(),
        };
        self.sessions.insert(slot.clone(), info.clone());
        self.active_slot = Some(slot);
        self.save_sessions()?;
        Ok(info)
    }

    pub fn slot_root(&self, slot: &str) -> PathBuf {
        self.data_root.join("users").join(slot)
    }

    pub fn active_session(&self) -> Result<&SessionInfo, String> {
        let slot = self
            .active_slot
            .as_deref()
            .ok_or_else(|| "No active session".to_string())?;
        self.sessions
            .get(slot)
            .ok_or_else(|| "Active session missing".to_string())
    }

    pub fn require_unlocked(&self) -> Result<&SessionInfo, String> {
        let s = self.active_session()?;
        if s.locked {
            return Err("SESSION_LOCKED".to_string());
        }
        Ok(s)
    }

    pub fn active_files_dir(&self) -> Result<PathBuf, String> {
        let s = self.require_unlocked()?;
        Ok(self.slot_root(&s.slot).join("files"))
    }

    pub fn active_meta_dir(&self) -> Result<PathBuf, String> {
        let s = self.require_unlocked()?;
        Ok(self.slot_root(&s.slot).join(".enclave"))
    }

    pub fn lock(&mut self) -> Result<SessionInfo, String> {
        let slot = self
            .active_slot
            .clone()
            .ok_or_else(|| "No active session".to_string())?;
        let s = self
            .sessions
            .get_mut(&slot)
            .ok_or_else(|| "Active session missing".to_string())?;
        s.locked = true;
        Ok(s.clone())
    }

    /// With a PIN, the PIN unlocks.  Without one the lock only keeps people
    /// from glancing at the screen, and naming the account unlocks.
    pub fn unlock(&mut self, account_confirm: &str, pin: &str) -> Result<SessionInfo, String> {
        let has_pin = self.has_pin();
        if has_pin && !self.pin_matches(pin) {
            return Err("Wrong PIN".to_string());
        }
        let slot = self
            .active_slot
            .clone()
            .ok_or_else(|| "No active session".to_string())?;
        let s = self
            .sessions
            .get_mut(&slot)
            .ok_or_else(|| "Active session missing".to_string())?;
        if !has_pin && !account_confirm.trim().eq_ignore_ascii_case(&s.account) {
            return Err("Account confirmation mismatch".to_string());
        }
        s.locked = false;
        Ok(s.clone())
    }

    pub fn switch_user(&mut self, slot: &str) -> Result<SessionInfo, String> {
        let s = self
            .sessions
            .get(slot)
            .cloned()
            .ok_or_else(|| format!("Unknown session slot '{}'", slot))?;
        self.active_slot = Some(slot.to_string());
        self.save_sessions()?;
        // Another account's PIN holds for switching to it, too.
        if self.has_pin() {
            return self.lock();
        }
        Ok(s)
    }

    pub fn signout(&mut self, slot: Option<&str>) -> Result<bool, String> {
        let target = slot
            .map(|s| s.to_string())
            .or_else(|| self.active_slot.clone())
            .ok_or_else(|| "No active session".to_string())?;
        let info = self
            .sessions
            .remove(&target)
            .ok_or_else(|| format!("Unknown session slot '{}'", target))?;
        if !info.remember {
            let root = self.slot_root(&info.slot);
            if root.exists() {
                let _ = fs::remove_dir_all(&root);
            }
        }
        if self.active_slot.as_deref() == Some(target.as_str()) {
            self.active_slot = self.sessions.keys().next().cloned();
        }
        if self.active_slot.is_none() {
            self.signin(LOCAL_ACCOUNT, Some("Local User"), true)?;
        }
        self.save_sessions()?;
        Ok(!info.remember)
    }

    /// Resolve a relative path safely inside the active user's `files/` enclave.
    pub fn resolve_user_path(&self, rel: &str) -> Result<PathBuf, String> {
        let base = self.active_files_dir()?;
        let clean = sanitize_rel_path(rel)?;
        let candidate = base.join(&clean);
        // Reject symlink escape if parent or target already exists.
        if candidate.exists() {
            let canon_base = fs::canonicalize(&base).map_err(|e| e.to_string())?;
            let canon_cand = fs::canonicalize(&candidate).map_err(|e| e.to_string())?;
            if !canon_cand.starts_with(&canon_base) {
                return Err("Path escapes workspace enclave".to_string());
            }
        }
        Ok(candidate)
    }

    pub fn list_dir(&self, rel_dir: &str) -> Result<FsListResult, String> {
        let dir_path = if rel_dir.trim().is_empty() || rel_dir == "." || rel_dir == "/" {
            self.active_files_dir()?
        } else {
            self.resolve_user_path(rel_dir)?
        };
        if !dir_path.is_dir() {
            return Err(format!("Not a directory: {}", rel_dir));
        }
        let base = self.active_files_dir()?;
        let mut entries = Vec::new();
        let mut total_seen = 0usize;
        let mut truncated = false;

        for item in fs::read_dir(&dir_path).map_err(|e| e.to_string())? {
            let item = item.map_err(|e| e.to_string())?;
            let name = item.file_name().to_string_lossy().to_string();
            // Never expose internal enclave metadata files.
            if name.starts_with(".enclave") || name == ".emacs-os-lock" {
                continue;
            }
            total_seen += 1;
            if entries.len() >= MAX_LIST_ENTRIES {
                truncated = true;
                continue;
            }
            let meta = item.metadata().map_err(|e| e.to_string())?;
            let full = item.path();
            let rel = full
                .strip_prefix(&base)
                .unwrap_or(&full)
                .to_string_lossy()
                .replace('\\', "/");
            let modified = meta
                .modified()
                .ok()
                .map(|t| chrono::DateTime::<Utc>::from(t).to_rfc3339())
                .unwrap_or_default();
            entries.push(FsEntry {
                name,
                rel_path: rel,
                is_dir: meta.is_dir(),
                size: if meta.is_dir() { 0 } else { meta.len() },
                modified,
                sync_state: "local".to_string(),
            });
        }
        entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.to_lowercase().cmp(&b.name.to_lowercase())));
        Ok(FsListResult {
            rel_dir: rel_dir.to_string(),
            entries,
            truncated,
            total_seen,
        })
    }

    pub fn quicklook(&self, rel: &str) -> Result<QuickLookResult, String> {
        let p = self.resolve_user_path(rel)?;
        let meta = fs::metadata(&p).map_err(|e| e.to_string())?;
        if meta.is_dir() {
            let count = fs::read_dir(&p).map(|it| it.count()).unwrap_or(0);
            return Ok(QuickLookResult {
                rel_path: rel.to_string(),
                kind: "folder".to_string(),
                size: 0,
                preview_lines: vec![format!("Directory with {} item(s)", count)],
                top_words: vec![],
            });
        }
        let ext = p
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_lowercase();
        let text = crate::search::extract_text_for_preview(&p, &ext);
        let preview_lines: Vec<String> = text.lines().take(24).map(|l| l.chars().take(160).collect()).collect();
        let mut freq: HashMap<String, usize> = HashMap::new();
        for tok in text.split(|c: char| !c.is_alphanumeric()) {
            let w = tok.to_lowercase();
            if w.len() >= 4 {
                *freq.entry(w).or_insert(0) += 1;
            }
        }
        let mut top_words: Vec<(String, usize)> = freq.into_iter().collect();
        top_words.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
        top_words.truncate(8);

        let kind = match ext.as_str() {
            "png" | "jpg" | "jpeg" | "gif" | "webp" | "svg" | "tif" | "tiff" => "image",
            "pdf" => "pdf",
            "docx" | "xlsx" | "pptx" => "office",
            "zip" | "tar" | "gz" => "archive",
            "mp3" | "wav" | "ogg" | "flac" | "mp4" | "webm" => "media",
            _ => "text",
        };
        Ok(QuickLookResult {
            rel_path: rel.to_string(),
            kind: kind.to_string(),
            size: meta.len(),
            preview_lines,
            top_words,
        })
    }

    pub fn mkdir(&self, rel: &str) -> Result<String, String> {
        let p = self.resolve_user_path(rel)?;
        fs::create_dir_all(&p).map_err(|e| e.to_string())?;
        self.push_undo("mkdir", vec![(rel.to_string(), rel.to_string())])?;
        Ok(rel.to_string())
    }

    pub fn copy_item(&self, src_rel: &str, dest_dir_rel: &str) -> Result<String, String> {
        let src = self.resolve_user_path(src_rel)?;
        if !src.exists() {
            return Err(format!("Source does not exist: {}", src_rel));
        }
        let dest_dir = if dest_dir_rel.trim().is_empty() || dest_dir_rel == "." {
            self.active_files_dir()?
        } else {
            self.resolve_user_path(dest_dir_rel)?
        };
        fs::create_dir_all(&dest_dir).map_err(|e| e.to_string())?;
        let base_name = src.file_name().ok_or("Invalid filename")?.to_string_lossy().to_string();
        // Never overwrite existing file: generate "name (1).ext".
        let target = non_colliding_target(&dest_dir, &base_name);
        copy_recursive(&src, &target)?;
        let base = self.active_files_dir()?;
        let final_rel = target
            .strip_prefix(&base)
            .unwrap_or(&target)
            .to_string_lossy()
            .replace('\\', "/");
        self.push_undo("copy", vec![(src_rel.to_string(), final_rel.clone())])?;
        Ok(final_rel)
    }

    pub fn move_item(&self, src_rel: &str, dest_dir_rel: &str) -> Result<String, String> {
        let src = self.resolve_user_path(src_rel)?;
        if !src.exists() {
            return Err(format!("Source does not exist: {}", src_rel));
        }
        let dest_dir = if dest_dir_rel.trim().is_empty() || dest_dir_rel == "." {
            self.active_files_dir()?
        } else {
            self.resolve_user_path(dest_dir_rel)?
        };
        fs::create_dir_all(&dest_dir).map_err(|e| e.to_string())?;
        let base_name = src.file_name().ok_or("Invalid filename")?.to_string_lossy().to_string();
        let target = non_colliding_target(&dest_dir, &base_name);
        // Safe move: rename if possible, else copy then remove original only after full arrival.
        if fs::rename(&src, &target).is_err() {
            copy_recursive(&src, &target)?;
            if src.is_dir() {
                fs::remove_dir_all(&src).map_err(|e| e.to_string())?;
            } else {
                fs::remove_file(&src).map_err(|e| e.to_string())?;
            }
        }
        let base = self.active_files_dir()?;
        let final_rel = target
            .strip_prefix(&base)
            .unwrap_or(&target)
            .to_string_lossy()
            .replace('\\', "/");
        self.push_undo("move", vec![(src_rel.to_string(), final_rel.clone())])?;
        Ok(final_rel)
    }

    pub fn rename_item(&self, rel: &str, new_name: &str) -> Result<String, String> {
        validate_single_name(new_name)?;
        let src = self.resolve_user_path(rel)?;
        if !src.exists() {
            return Err(format!("Path does not exist: {}", rel));
        }
        let parent = src.parent().ok_or("No parent directory")?;
        let dst = parent.join(new_name);
        if dst.exists() {
            return Err(format!("Destination already exists: {}", new_name));
        }
        fs::rename(&src, &dst).map_err(|e| e.to_string())?;
        let base = self.active_files_dir()?;
        let final_rel = dst
            .strip_prefix(&base)
            .unwrap_or(&dst)
            .to_string_lossy()
            .replace('\\', "/");
        self.push_undo("rename", vec![(rel.to_string(), final_rel.clone())])?;
        Ok(final_rel)
    }

    /// All-or-nothing bulk rename inside each file's own folder.
    pub fn bulk_rename(&self, items: &[(String, String)]) -> Result<Vec<(String, String)>, String> {
        let mut plan: Vec<(PathBuf, PathBuf, String, String)> = Vec::new();
        let base = self.active_files_dir()?;
        let mut seen_targets = std::collections::HashSet::new();

        // Phase 1: Validate every rename upfront before mutating anything.
        for (rel, new_name) in items {
            validate_single_name(new_name)?;
            let src = self.resolve_user_path(rel)?;
            if !src.exists() {
                return Err(format!("Missing source: {}", rel));
            }
            let parent = src.parent().ok_or("No parent")?;
            let dst = parent.join(new_name);
            if dst.exists() && dst != src {
                return Err(format!("Target already exists: {}", new_name));
            }
            if !seen_targets.insert(dst.clone()) {
                return Err(format!("Duplicate rename target: {}", new_name));
            }
            let new_rel = dst
                .strip_prefix(&base)
                .unwrap_or(&dst)
                .to_string_lossy()
                .replace('\\', "/");
            plan.push((src, dst, rel.clone(), new_rel));
        }

        // Phase 2: Apply cleanly with rollback on failure.
        let mut applied: Vec<(PathBuf, PathBuf)> = Vec::new();
        for (src, dst, _, _) in &plan {
            if let Err(e) = fs::rename(src, dst) {
                for (a_src, a_dst) in applied.into_iter().rev() {
                    let _ = fs::rename(&a_dst, &a_src);
                }
                return Err(format!("Bulk rename aborted and rolled back: {}", e));
            }
            applied.push((src.clone(), dst.clone()));
        }

        let pairs: Vec<(String, String)> = plan
            .into_iter()
            .map(|(_, _, old_r, new_r)| (old_r, new_r))
            .collect();
        self.push_undo("bulk_rename", pairs.clone())?;
        Ok(pairs)
    }

    pub fn delete_to_bin(&self, rel: &str) -> Result<BinItem, String> {
        let src = self.resolve_user_path(rel)?;
        if !src.exists() {
            return Err(format!("Path does not exist: {}", rel));
        }
        let meta = fs::metadata(&src).map_err(|e| e.to_string())?;
        let id = format!("bin-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0));
        let bin_dir = self.active_meta_dir()?.join("bin");
        fs::create_dir_all(&bin_dir).map_err(|e| e.to_string())?;
        let dst = bin_dir.join(&id);
        if fs::rename(&src, &dst).is_err() {
            copy_recursive(&src, &dst)?;
            if src.is_dir() {
                fs::remove_dir_all(&src).map_err(|e| e.to_string())?;
            } else {
                fs::remove_file(&src).map_err(|e| e.to_string())?;
            }
        }
        let item = BinItem {
            id: id.clone(),
            original_rel: rel.to_string(),
            deleted_at: Utc::now().to_rfc3339(),
            size: if meta.is_dir() { 0 } else { meta.len() },
            is_dir: meta.is_dir(),
        };
        let mut manifest = self.load_bin_manifest()?;
        manifest.push(item.clone());
        self.save_bin_manifest(&manifest)?;
        self.push_undo("delete", vec![(rel.to_string(), id)])?;
        Ok(item)
    }

    pub fn list_bin(&self) -> Result<Vec<BinItem>, String> {
        self.load_bin_manifest()
    }

    pub fn restore_from_bin(&self, id: &str) -> Result<String, String> {
        let mut manifest = self.load_bin_manifest()?;
        let pos = manifest
            .iter()
            .position(|x| x.id == id)
            .ok_or_else(|| format!("Recycle bin item '{}' not found", id))?;
        let item = manifest.remove(pos);
        let src = self.active_meta_dir()?.join("bin").join(&item.id);
        let dst = self.resolve_user_path(&item.original_rel)?;
        if let Some(p) = dst.parent() {
            fs::create_dir_all(p).map_err(|e| e.to_string())?;
        }
        if fs::rename(&src, &dst).is_err() {
            copy_recursive(&src, &dst)?;
            if src.is_dir() {
                let _ = fs::remove_dir_all(&src);
            } else {
                let _ = fs::remove_file(&src);
            }
        }
        self.save_bin_manifest(&manifest)?;
        Ok(item.original_rel)
    }

    pub fn empty_bin(&self) -> Result<usize, String> {
        let manifest = self.load_bin_manifest()?;
        let count = manifest.len();
        let bin_dir = self.active_meta_dir()?.join("bin");
        if bin_dir.exists() {
            fs::remove_dir_all(&bin_dir).map_err(|e| e.to_string())?;
            fs::create_dir_all(&bin_dir).map_err(|e| e.to_string())?;
        }
        self.save_bin_manifest(&[])?;
        Ok(count)
    }

    pub fn undo_last(&self) -> Result<UndoRecord, String> {
        let mut stack = self.load_undo_stack()?;
        let rec = stack.pop().ok_or_else(|| "Nothing to undo".to_string())?;
        match rec.kind.as_str() {
            "rename" | "bulk_rename" | "move" => {
                for (old_rel, new_rel) in rec.pairs.iter().rev() {
                    let cur = self.resolve_user_path(new_rel)?;
                    let orig = self.resolve_user_path(old_rel)?;
                    if cur.exists() {
                        if let Some(p) = orig.parent() {
                            fs::create_dir_all(p).map_err(|e| e.to_string())?;
                        }
                        fs::rename(&cur, &orig).map_err(|e| e.to_string())?;
                    }
                }
            }
            "copy" | "mkdir" => {
                for (_, created_rel) in rec.pairs.iter().rev() {
                    let cur = self.resolve_user_path(created_rel)?;
                    if cur.is_dir() {
                        let _ = fs::remove_dir_all(&cur);
                    } else if cur.is_file() {
                        let _ = fs::remove_file(&cur);
                    }
                }
            }
            "delete" => {
                for (_, bin_id) in rec.pairs.iter().rev() {
                    let _ = self.restore_from_bin(bin_id);
                }
            }
            _ => {}
        }
        self.save_undo_stack(&stack)?;
        Ok(rec)
    }

    pub fn save_recovery_draft(
        &self,
        id: &str,
        title: &str,
        target_rel: Option<String>,
        content: &str,
    ) -> Result<RecoveryDraft, String> {
        let draft = RecoveryDraft {
            id: id.to_string(),
            title: title.to_string(),
            target_rel,
            content: content.to_string(),
            saved_at: Utc::now().to_rfc3339(),
        };
        let dir = self.active_meta_dir()?.join("recovery");
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let path = dir.join(format!("{}.json", sanitize_id(id)));
        let json = serde_json::to_string_pretty(&draft).map_err(|e| e.to_string())?;
        atomic_write(&path, json.as_bytes())?;
        Ok(draft)
    }

    pub fn list_recovery_drafts(&self) -> Result<Vec<RecoveryDraft>, String> {
        let dir = self.active_meta_dir()?.join("recovery");
        if !dir.exists() {
            return Ok(vec![]);
        }
        let mut out = Vec::new();
        for entry in fs::read_dir(&dir).map_err(|e| e.to_string())? {
            let entry = entry.map_err(|e| e.to_string())?;
            if entry.path().extension().and_then(|e| e.to_str()) == Some("json") {
                if let Ok(raw) = fs::read_to_string(entry.path()) {
                    if let Ok(d) = serde_json::from_str::<RecoveryDraft>(&raw) {
                        out.push(d);
                    }
                }
            }
        }
        out.sort_by(|a, b| b.saved_at.cmp(&a.saved_at));
        Ok(out)
    }

    pub fn discard_recovery_draft(&self, id: &str) -> Result<bool, String> {
        let path = self
            .active_meta_dir()?
            .join("recovery")
            .join(format!("{}.json", sanitize_id(id)));
        if path.exists() {
            fs::remove_file(&path).map_err(|e| e.to_string())?;
            return Ok(true);
        }
        Ok(false)
    }

    fn load_bin_manifest(&self) -> Result<Vec<BinItem>, String> {
        let p = self.active_meta_dir()?.join("bin_manifest.json");
        if !p.exists() {
            return Ok(vec![]);
        }
        let raw = fs::read_to_string(&p).map_err(|e| e.to_string())?;
        serde_json::from_str(&raw).map_err(|e| e.to_string())
    }

    fn save_bin_manifest(&self, items: &[BinItem]) -> Result<(), String> {
        let p = self.active_meta_dir()?.join("bin_manifest.json");
        let raw = serde_json::to_string_pretty(items).map_err(|e| e.to_string())?;
        atomic_write(&p, raw.as_bytes())
    }

    fn load_undo_stack(&self) -> Result<Vec<UndoRecord>, String> {
        let p = self.active_meta_dir()?.join("undo_journal.json");
        if !p.exists() {
            return Ok(vec![]);
        }
        let raw = fs::read_to_string(&p).map_err(|e| e.to_string())?;
        serde_json::from_str(&raw).map_err(|e| e.to_string())
    }

    fn save_undo_stack(&self, stack: &[UndoRecord]) -> Result<(), String> {
        let p = self.active_meta_dir()?.join("undo_journal.json");
        let raw = serde_json::to_string_pretty(stack).map_err(|e| e.to_string())?;
        atomic_write(&p, raw.as_bytes())
    }

    fn push_undo(&self, kind: &str, pairs: Vec<(String, String)>) -> Result<(), String> {
        let mut stack = self.load_undo_stack()?;
        stack.push(UndoRecord {
            id: format!("u-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
            kind: kind.to_string(),
            timestamp: Utc::now().to_rfc3339(),
            pairs,
        });
        if stack.len() > MAX_UNDO_ENTRIES {
            let drain = stack.len() - MAX_UNDO_ENTRIES;
            stack.drain(0..drain);
        }
        self.save_undo_stack(&stack)
    }
}

pub fn atomic_write(path: &Path, data: &[u8]) -> Result<(), String> {
    if let Some(p) = path.parent() {
        fs::create_dir_all(p).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, data).map_err(|e| e.to_string())?;
    fs::rename(&tmp, path).map_err(|e| e.to_string())
}

fn sanitize_id(s: &str) -> String {
    s.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect()
}

pub fn sanitize_rel_path(rel: &str) -> Result<PathBuf, String> {
    let mut clean = PathBuf::new();
    for comp in Path::new(rel).components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                validate_single_name(&s)?;
                clean.push(seg);
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!("Path traversal or absolute path refused: {}", rel));
            }
        }
    }
    Ok(clean)
}

pub fn validate_single_name(name: &str) -> Result<(), String> {
    let trimmed = name.trim();
    if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
        return Err(format!("Invalid name: '{}'", name));
    }
    if trimmed.contains('/') || trimmed.contains('\\') || trimmed.contains('\0') {
        return Err(format!("Path separator not allowed in name: '{}'", name));
    }
    let stem = trimmed.split('.').next().unwrap_or(trimmed).to_uppercase();
    if RESERVED_WIN_NAMES.contains(&stem.as_str()) {
        return Err(format!("Reserved device name refused: '{}'", name));
    }
    Ok(())
}

fn non_colliding_target(dir: &Path, name: &str) -> PathBuf {
    let candidate = dir.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let p = Path::new(name);
    let stem = p.file_stem().and_then(|s| s.to_str()).unwrap_or(name);
    let ext = p.extension().and_then(|e| e.to_str());
    for i in 1..10000 {
        let next_name = match ext {
            Some(e) => format!("{} ({}).{}", stem, i, e),
            None => format!("{} ({})", stem, i),
        };
        let next = dir.join(next_name);
        if !next.exists() {
            return next;
        }
    }
    dir.join(format!("{}-copy", name))
}

fn copy_recursive(src: &Path, dst: &Path) -> Result<(), String> {
    if src.is_dir() {
        fs::create_dir_all(dst).map_err(|e| e.to_string())?;
        for entry in fs::read_dir(src).map_err(|e| e.to_string())? {
            let entry = entry.map_err(|e| e.to_string())?;
            copy_recursive(&entry.path(), &dst.join(entry.file_name()))?;
        }
    } else {
        fs::copy(src, dst).map_err(|e| e.to_string())?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_enclave_isolation_lock_and_undo() {
        let tmp = tempdir().unwrap();
        let mut mgr = EnclaveManager::new(tmp.path().to_path_buf()).unwrap();

        // Ephemeral user gets wiped on sign-out
        let ephem = mgr.signin("guest@example.org", Some("Guest"), false).unwrap();
        let guest_file = mgr.resolve_user_path("notes.txt").unwrap();
        fs::write(&guest_file, "ephemeral secret").unwrap();
        assert!(guest_file.exists());

        // Lock blocks fs ops
        mgr.lock().unwrap();
        assert_eq!(mgr.list_dir("").unwrap_err(), "SESSION_LOCKED");
        mgr.unlock("guest@example.org", "").unwrap();

        // Copy beside itself -> "notes (1).txt", then undo removes it
        let copied = mgr.copy_item("notes.txt", "").unwrap();
        assert_eq!(copied, "notes (1).txt");
        mgr.undo_last().unwrap();
        assert!(!mgr.resolve_user_path("notes (1).txt").unwrap().exists());

        // Delete to bin -> restore via undo
        let bin_item = mgr.delete_to_bin("notes.txt").unwrap();
        assert!(!guest_file.exists());
        assert_eq!(mgr.list_bin().unwrap().len(), 1);
        mgr.restore_from_bin(&bin_item.id).unwrap();
        assert!(guest_file.exists());

        // Path traversal & reserved Windows device names rejected
        assert!(mgr.resolve_user_path("../escape.txt").is_err());
        assert!(mgr.rename_item("notes.txt", "CON.txt").is_err());

        // Ephemeral sign-out wipes enclave folder
        let wiped = mgr.signout(Some(&ephem.slot)).unwrap();
        assert!(wiped);
        assert!(!mgr.slot_root(&ephem.slot).exists());
    }

    #[test]
    fn test_sessions_and_pin_survive_a_restart() {
        let dir = tempdir().unwrap();
        let start = || EnclaveManager::new(dir.path().to_path_buf()).unwrap();
        let mut mgr = start();
        mgr.signin("ada@example.org", Some("Ada"), true).unwrap();
        fs::remove_file(mgr.active_files_dir().unwrap().join("Welcome.org")).unwrap();

        let mut mgr = start();
        assert_eq!(mgr.active_session().unwrap().account, "ada@example.org");
        assert!(!mgr.active_files_dir().unwrap().join("Welcome.org").exists(), "a deleted file came back");
        assert!(mgr.set_pin("", "12").is_err());
        assert!(mgr.set_pin("", "2468").unwrap());
        assert!(mgr.set_pin("0000", "1357").is_err());

        let mut mgr = start();
        assert_eq!(mgr.list_dir("").unwrap_err(), "SESSION_LOCKED");
        assert!(mgr.unlock("ada@example.org", "").is_err());
        assert!(!mgr.unlock("", "2468").unwrap().locked);
        assert!(!mgr.set_pin("2468", "").unwrap());
    }

    #[test]
    fn test_signing_out_leaves_a_usable_workspace() {
        let dir = tempdir().unwrap();
        let mut mgr = EnclaveManager::new(dir.path().to_path_buf()).unwrap();
        mgr.signout(None).unwrap();
        assert_eq!(mgr.active_session().unwrap().account, LOCAL_ACCOUNT);
    }
}
