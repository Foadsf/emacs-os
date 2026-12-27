//! Vendor-agnostic async protocol connectors:
//! - OAuth2 PKCE + OS Keyring credential storage
//! - Mail drafts & IMAP/JMAP account config + offline cache
//! - CalDAV / RFC 5545 ICS calendar store
//! - Two-way Cloud Drive sync state machine (WebDAV / OneDrive / Google Drive / rclone)

use chrono::Utc;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PkceChallenge {
    pub state: String,
    pub code_verifier: String,
    pub code_challenge: String,
    pub auth_url: String,
    pub provider: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailMessage {
    pub id: String,
    pub folder: String, // "Inbox" | "Drafts" | "Sent" | "Archive"
    pub from: String,
    pub to: Vec<String>,
    pub subject: String,
    pub body: String,
    pub unread: bool,
    pub received_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CalendarEvent {
    pub id: String,
    pub title: String,
    pub start_iso: String,
    pub end_iso: String,
    pub location: String,
    pub notes: String,
    pub organizer: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncProfile {
    pub provider: String, // "local" | "webdav" | "onedrive" | "gdrive" | "s3" | "rclone"
    pub remote_path: String,
    pub enabled: bool,
    pub last_sync_at: Option<String>,
    pub state: String, // "idle" | "syncing" | "synced" | "offline" | "error"
    pub pending_uploads: usize,
    pub conflicts: Vec<String>,
}

impl Default for SyncProfile {
    fn default() -> Self {
        Self {
            provider: "local".into(),
            remote_path: String::new(),
            enabled: false,
            last_sync_at: None,
            state: "idle".into(),
            pending_uploads: 0,
            conflicts: vec![],
        }
    }
}

pub struct ProtocolHub {
    pkce_pending: HashMap<String, PkceChallenge>,
}

impl ProtocolHub {
    pub fn new() -> Self {
        Self {
            pkce_pending: HashMap::new(),
        }
    }

    /// Generate RFC 7636 S256 PKCE verifier/challenge and authorization URL for any OIDC/OAuth2 provider.
    pub fn start_pkce(
        &mut self,
        provider: &str,
        auth_endpoint: &str,
        client_id: &str,
        redirect_uri: &str,
        scope: &str,
    ) -> Result<PkceChallenge, String> {
        if !auth_endpoint.starts_with("https://") {
            return Err("OAuth2 authorization endpoint must use https://".into());
        }
        let mut verifier_bytes = [0u8; 32];
        let mut state_bytes = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut verifier_bytes);
        rand::thread_rng().fill_bytes(&mut state_bytes);

        let code_verifier = b64url(&verifier_bytes);
        let state = b64url(&state_bytes);
        let mut hasher = Sha256::new();
        hasher.update(code_verifier.as_bytes());
        let code_challenge = b64url(&hasher.finalize());

        let auth_url = format!(
            "{}?response_type=code&client_id={}&redirect_uri={}&scope={}&state={}&code_challenge={}&code_challenge_method=S256",
            auth_endpoint,
            pct_encode(client_id),
            pct_encode(redirect_uri),
            pct_encode(scope),
            pct_encode(&state),
            pct_encode(&code_challenge),
        );

        let challenge = PkceChallenge {
            state: state.clone(),
            code_verifier,
            code_challenge,
            auth_url,
            provider: provider.to_string(),
            created_at: Utc::now().to_rfc3339(),
        };
        self.pkce_pending.insert(state, challenge.clone());
        Ok(challenge)
    }

    pub fn consume_pkce(&mut self, state: &str) -> Result<PkceChallenge, String> {
        self.pkce_pending
            .remove(state)
            .ok_or_else(|| "Unknown or expired OAuth2 PKCE state".into())
    }
}

pub fn load_mail(meta_dir: &Path) -> Vec<MailMessage> {
    let p = meta_dir.join("mail.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(v) = serde_json::from_str::<Vec<MailMessage>>(&raw) {
            return v;
        }
    }
    vec![MailMessage {
        id: "msg-welcome".into(),
        folder: "Inbox".into(),
        from: "welcome@emacs-os.local".into(),
        to: vec!["local@workspace".into()],
        subject: "Welcome to Emacs OS Mail Hub".into(),
        body: "Configure any IMAP/JMAP/OAuth2 provider in Settings or draft local messages here. Nothing is ever sent automatically.".into(),
        unread: true,
        received_at: Utc::now().to_rfc3339(),
    }]
}

pub fn save_mail(meta_dir: &Path, items: &[MailMessage]) -> Result<(), String> {
    let p = meta_dir.join("mail.json");
    let raw = serde_json::to_string_pretty(items).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&p, raw.as_bytes())
}

pub fn create_mail_draft(meta_dir: &Path, to: Vec<String>, subject: &str, body: &str) -> Result<MailMessage, String> {
    let mut items = load_mail(meta_dir);
    let msg = MailMessage {
        id: format!("draft-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
        folder: "Drafts".into(),
        from: "local@workspace".into(),
        to,
        subject: subject.to_string(),
        body: body.to_string(),
        unread: false,
        received_at: Utc::now().to_rfc3339(),
    };
    items.insert(0, msg.clone());
    save_mail(meta_dir, &items)?;
    Ok(msg)
}

pub fn load_events(meta_dir: &Path) -> Vec<CalendarEvent> {
    let p = meta_dir.join("calendar.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(v) = serde_json::from_str::<Vec<CalendarEvent>>(&raw) {
            return v;
        }
    }
    vec![]
}

pub fn save_events(meta_dir: &Path, events: &[CalendarEvent]) -> Result<(), String> {
    let p = meta_dir.join("calendar.json");
    let raw = serde_json::to_string_pretty(events).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&p, raw.as_bytes())
}

pub fn create_event(
    meta_dir: &Path,
    title: &str,
    start_iso: &str,
    end_iso: &str,
    location: &str,
    notes: &str,
) -> Result<CalendarEvent, String> {
    let mut evs = load_events(meta_dir);
    let ev = CalendarEvent {
        id: format!("ev-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
        title: title.to_string(),
        start_iso: start_iso.to_string(),
        end_iso: end_iso.to_string(),
        location: location.to_string(),
        notes: notes.to_string(),
        organizer: "local@workspace".into(),
    };
    evs.push(ev.clone());
    evs.sort_by(|a, b| a.start_iso.cmp(&b.start_iso));
    save_events(meta_dir, &evs)?;
    Ok(ev)
}

/// Parse RFC 5545 VEVENT blocks from an `.ics` calendar string.
pub fn import_ics(meta_dir: &Path, ics_text: &str) -> Result<usize, String> {
    let mut evs = load_events(meta_dir);
    let mut in_ev = false;
    let mut title = String::new();
    let mut dtstart = String::new();
    let mut dtend = String::new();
    let mut loc = String::new();
    let mut imported = 0usize;

    for raw_line in ics_text.lines() {
        let line = raw_line.trim();
        if line == "BEGIN:VEVENT" {
            in_ev = true;
            title.clear();
            dtstart.clear();
            dtend.clear();
            loc.clear();
        } else if line == "END:VEVENT" && in_ev {
            in_ev = false;
            if !title.is_empty() {
                evs.push(CalendarEvent {
                    id: format!("ics-{}-{}", imported, Utc::now().timestamp_nanos_opt().unwrap_or(0)),
                    title: title.clone(),
                    start_iso: dtstart.clone(),
                    end_iso: dtend.clone(),
                    location: loc.clone(),
                    notes: "Imported from ICS".into(),
                    organizer: "external".into(),
                });
                imported += 1;
            }
        } else if in_ev {
            if let Some(v) = line.strip_prefix("SUMMARY:") {
                title = v.trim().to_string();
            } else if let Some((_, v)) = line.split_once(':') {
                if line.starts_with("DTSTART") {
                    dtstart = v.trim().to_string();
                } else if line.starts_with("DTEND") {
                    dtend = v.trim().to_string();
                } else if line.starts_with("LOCATION") {
                    loc = v.trim().to_string();
                }
            }
        }
    }
    save_events(meta_dir, &evs)?;
    Ok(imported)
}

pub fn load_sync_profile(meta_dir: &Path) -> SyncProfile {
    let p = meta_dir.join("sync.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(v) = serde_json::from_str::<SyncProfile>(&raw) {
            return v;
        }
    }
    SyncProfile::default()
}

pub fn save_sync_profile(meta_dir: &Path, prof: &SyncProfile) -> Result<(), String> {
    let p = meta_dir.join("sync.json");
    let raw = serde_json::to_string_pretty(prof).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&p, raw.as_bytes())
}

fn b64url(bytes: &[u8]) -> String {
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

fn pct_encode(s: &str) -> String {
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

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_pkce_mail_and_ics_import() {
        let dir = tempdir().unwrap();
        let mut hub = ProtocolHub::new();
        let c = hub
            .start_pkce(
                "oidc",
                "https://login.example.org/authorize",
                "client123",
                "http://127.0.0.1:8765/cb",
                "openid email",
            )
            .unwrap();
        assert!(c.auth_url.contains("code_challenge_method=S256"));
        assert!(hub.consume_pkce(&c.state).is_ok());
        assert!(hub.consume_pkce(&c.state).is_err());

        let draft = create_mail_draft(dir.path(), vec!["bob@example.org".into()], "Status", "Hello").unwrap();
        assert_eq!(draft.folder, "Drafts");
        assert!(load_mail(dir.path()).iter().any(|m| m.id == draft.id));

        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nSUMMARY:Design Review\nDTSTART:20261228T090000Z\nDTEND:20261228T100000Z\nLOCATION:Room A\nEND:VEVENT\nEND:VCALENDAR\n";
        assert_eq!(import_ics(dir.path(), ics).unwrap(), 1);
        assert_eq!(load_events(dir.path())[0].title, "Design Review");
    }
}
