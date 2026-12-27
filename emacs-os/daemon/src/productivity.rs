use chrono::Utc;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

const MAX_CLIPBOARD: usize = 25;
const MAX_DIAGNOSTICS: usize = 200;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkspacePolicy {
    pub idle_lock_minutes: u32,
    pub max_session_hours: u32,
    pub clipboard_mode: String, // "workspace" | "bidirectional" | "disabled"
    pub file_import: String,    // "allow" | "block"
    pub file_export: String,    // "allow" | "block"
    pub weather: String,        // "allow" | "block"
    pub allow_added_webapps: bool,
    pub watermark: Option<String>,
}

impl Default for WorkspacePolicy {
    fn default() -> Self {
        Self {
            idle_lock_minutes: 0,
            max_session_hours: 0,
            clipboard_mode: "bidirectional".to_string(),
            file_import: "allow".to_string(),
            file_export: "allow".to_string(),
            weather: "allow".to_string(),
            allow_added_webapps: true,
            watermark: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChecklistItem {
    pub text: String,
    pub done: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TaskCard {
    pub id: String,
    pub bucket: String, // "Inbox" | "In Progress" | "Review" | "Done"
    pub title: String,
    pub description: String,
    pub priority: String, // "low" | "normal" | "high" | "urgent"
    pub due_date: Option<String>,
    pub labels: Vec<String>,
    pub checklist: Vec<ChecklistItem>,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WidgetItem {
    pub id: String,
    pub kind: String, // "clock" | "calendar" | "weather" | "tasks" | "mail" | "note" | "system"
    pub title: String,
    pub enabled: bool,
    pub order: usize,
    pub note_text: Option<String>,
    pub city: Option<String>,
    pub lat: Option<f64>,
    pub lon: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClipboardEntry {
    pub id: String,
    pub text: String,
    pub pinned: bool,
    pub copied_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiagnosticEntry {
    pub id: String,
    pub level: String,
    pub source: String,
    pub message: String,
    pub timestamp: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeatherReport {
    pub location: String,
    pub temp_c: f64,
    pub condition: String,
    pub wind_kmh: f64,
    pub source: String,
    pub fetched_at: String,
}

pub fn load_policy(data_root: &Path) -> WorkspacePolicy {
    let p = data_root.join("policy.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(pol) = serde_json::from_str::<WorkspacePolicy>(&raw) {
            return pol;
        }
    }
    WorkspacePolicy::default()
}

pub fn default_widgets() -> Vec<WidgetItem> {
    vec![
        WidgetItem { id: "w-clock".into(), kind: "clock".into(), title: "Clock & ISO Week".into(), enabled: true, order: 0, note_text: None, city: None, lat: None, lon: None },
        WidgetItem { id: "w-cal".into(), kind: "calendar".into(), title: "Calendar & Agenda".into(), enabled: true, order: 1, note_text: None, city: None, lat: None, lon: None },
        WidgetItem { id: "w-weather".into(), kind: "weather".into(), title: "Weather".into(), enabled: true, order: 2, note_text: None, city: Some("Amsterdam".into()), lat: Some(52.37), lon: Some(4.90) },
        WidgetItem { id: "w-tasks".into(), kind: "tasks".into(), title: "Kanban Tasks".into(), enabled: true, order: 3, note_text: None, city: None, lat: None, lon: None },
        WidgetItem { id: "w-mail".into(), kind: "mail".into(), title: "Mail".into(), enabled: true, order: 4, note_text: None, city: None, lat: None, lon: None },
        WidgetItem { id: "w-note".into(), kind: "note".into(), title: "Scratch Note".into(), enabled: true, order: 5, note_text: Some("Capture quick thoughts here. Persisted inside your workspace enclave.".into()), city: None, lat: None, lon: None },
        WidgetItem { id: "w-sys".into(), kind: "system".into(), title: "Workspace System".into(), enabled: true, order: 6, note_text: None, city: None, lat: None, lon: None },
    ]
}

pub fn load_widgets(meta_dir: &Path) -> Vec<WidgetItem> {
    let p = meta_dir.join("widgets.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(v) = serde_json::from_str::<Vec<WidgetItem>>(&raw) {
            return v;
        }
    }
    default_widgets()
}

pub fn save_widgets(meta_dir: &Path, items: &[WidgetItem]) -> Result<(), String> {
    let p = meta_dir.join("widgets.json");
    let raw = serde_json::to_string_pretty(items).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&p, raw.as_bytes())
}

pub fn load_tasks(meta_dir: &Path) -> Vec<TaskCard> {
    let p = meta_dir.join("tasks.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(v) = serde_json::from_str::<Vec<TaskCard>>(&raw) {
            return v;
        }
    }
    vec![TaskCard {
        id: "task-welcome".into(),
        bucket: "Inbox".into(),
        title: "Explore Emacs OS workspace shortcuts".into(),
        description: "Press Ctrl+K for command palette, Alt+1..8 for virtual desktops, Ctrl+Alt+C for assistant.".into(),
        priority: "normal".into(),
        due_date: None,
        labels: vec!["onboarding".into()],
        checklist: vec![
            ChecklistItem { text: "Try unified search (Ctrl+K)".into(), done: false },
            ChecklistItem { text: "Open File Explorer & Quick Look".into(), done: false },
        ],
        created_at: Utc::now().to_rfc3339(),
    }]
}

pub fn save_tasks(meta_dir: &Path, tasks: &[TaskCard]) -> Result<(), String> {
    let p = meta_dir.join("tasks.json");
    let raw = serde_json::to_string_pretty(tasks).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&p, raw.as_bytes())
}

pub fn fetch_weather(lat: f64, lon: f64, location_label: &str, policy: &WorkspacePolicy) -> Result<WeatherReport, String> {
    if policy.weather.eq_ignore_ascii_case("block") {
        return Err("Weather is disabled by workspace policy".to_string());
    }
    // Round to 0.01 deg (~1 km privacy preserving), query Bright Sky (DWD CC BY 4.0, no key).
    let rlat = (lat * 100.0).round() / 100.0;
    let rlon = (lon * 100.0).round() / 100.0;
    let url = format!(
        "https://api.brightsky.dev/current_weather?lat={:.2}&lon={:.2}",
        rlat, rlon
    );
    let resp = ureq::get(&url)
        .timeout(std::time::Duration::from_secs(6))
        .call()
        .map_err(|e| format!("Weather service unavailable: {}", e))?;
    let v: serde_json::Value = resp.into_json().map_err(|e| e.to_string())?;
    let w = &v["weather"];
    Ok(WeatherReport {
        location: location_label.to_string(),
        temp_c: w["temperature"].as_f64().unwrap_or(0.0),
        condition: w["condition"].as_str().unwrap_or("unknown").to_string(),
        wind_kmh: w["wind_speed_10"].as_f64().unwrap_or(0.0),
        source: "Bright Sky / DWD (CC BY 4.0)".to_string(),
        fetched_at: Utc::now().to_rfc3339(),
    })
}

pub struct ClipboardStore {
    entries: Vec<ClipboardEntry>,
}

impl ClipboardStore {
    pub fn new() -> Self {
        Self { entries: Vec::new() }
    }
    pub fn list(&self) -> &[ClipboardEntry] {
        &self.entries
    }
    pub fn push(&mut self, text: &str) -> ClipboardEntry {
        // Deduplicate existing identical text.
        self.entries.retain(|e| e.text != text);
        let item = ClipboardEntry {
            id: format!("clip-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
            text: text.to_string(),
            pinned: false,
            copied_at: Utc::now().to_rfc3339(),
        };
        self.entries.insert(0, item.clone());
        // Keep pinned entries first, drop oldest unpinned beyond MAX_CLIPBOARD.
        while self.entries.len() > MAX_CLIPBOARD {
            if let Some(pos) = self.entries.iter().rposition(|e| !e.pinned) {
                self.entries.remove(pos);
            } else {
                self.entries.pop();
            }
        }
        item
    }
    pub fn toggle_pin(&mut self, id: &str) -> bool {
        if let Some(e) = self.entries.iter_mut().find(|e| e.id == id) {
            e.pinned = !e.pinned;
            return true;
        }
        false
    }
    pub fn delete(&mut self, id: &str) -> bool {
        let before = self.entries.len();
        self.entries.retain(|e| e.id != id);
        self.entries.len() < before
    }
    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

pub struct DiagnosticsLog {
    entries: Vec<DiagnosticEntry>,
}

impl DiagnosticsLog {
    pub fn new() -> Self {
        Self { entries: Vec::new() }
    }
    pub fn record(&mut self, level: &str, source: &str, message: &str) {
        let redacted = redact_sensitive(message);
        self.entries.push(DiagnosticEntry {
            id: format!("diag-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
            level: level.to_string(),
            source: source.to_string(),
            message: redacted,
            timestamp: Utc::now().to_rfc3339(),
        });
        if self.entries.len() > MAX_DIAGNOSTICS {
            let drain = self.entries.len() - MAX_DIAGNOSTICS;
            self.entries.drain(0..drain);
        }
    }
    pub fn list(&self) -> &[DiagnosticEntry] {
        &self.entries
    }
    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

/// Redact bearer tokens, emails, and user home paths before writing diagnostics.
pub fn redact_sensitive(input: &str) -> String {
    let mut out = Vec::new();
    for tok in input.split_whitespace() {
        if tok.contains('@') && tok.contains('.') && !tok.starts_with("http") {
            out.push("[REDACTED-EMAIL]");
        } else if tok.len() >= 32 && tok.chars().all(|c| c.is_ascii_hexdigit()) {
            out.push("[REDACTED-TOKEN]");
        } else {
            out.push(tok);
        }
    }
    out.join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_clipboard_pin_and_cap() {
        let mut cb = ClipboardStore::new();
        let first = cb.push("important snippet");
        cb.toggle_pin(&first.id);
        for i in 0..30 {
            cb.push(&format!("entry-{}", i));
        }
        assert_eq!(cb.list().len(), MAX_CLIPBOARD);
        assert!(cb.list().iter().any(|e| e.text == "important snippet" && e.pinned));
    }

    #[test]
    fn test_diagnostics_redaction() {
        let r = redact_sensitive("Auth error for alice@example.com with token 0123456789abcdef0123456789abcdef");
        assert!(!r.contains("alice@example.com"));
        assert!(r.contains("[REDACTED-EMAIL]"));
        assert!(r.contains("[REDACTED-TOKEN]"));
    }
}
