//! Live Cloud Connectors for Microsoft Graph (M365 / Outlook / Calendar / To Do / OneDrive)
//! and Google REST APIs (Gmail / Google Calendar / Google Tasks / Google Drive).
//! Uses pure-Rust `ureq` + `rustls` with automatic OAuth2 Bearer token refresh.
//! Sending mail ALWAYS requires explicit `confirmed: true`.

use crate::mail::{load_messages, save_messages, sanitize_html_if_needed, MailEntry};
use crate::oauth::{pct_encode, refresh_token_if_needed, ProviderConfig};
use crate::productivity::{load_tasks, save_tasks, TaskCard};
use crate::protocols::{load_events, save_events, CalendarEvent};
use chrono::Utc;
use serde::Serialize;
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize)]
pub struct CloudSyncReport {
    pub provider: String,
    pub email: String,
    pub mail_synced: usize,
    pub calendar_synced: usize,
    pub tasks_synced: usize,
    pub drive_items: usize,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CloudDriveItem {
    pub id: String,
    pub provider: String,
    pub name: String,
    pub is_folder: bool,
    pub size: u64,
    pub modified: String,
    pub web_url: String,
}

#[derive(Debug, Clone)]
pub struct ApiEndpoints {
    pub ms_graph: String,
    pub google_gmail: String,
    pub google_cal: String,
    pub google_tasks: String,
    pub google_drive: String,
}

impl Default for ApiEndpoints {
    fn default() -> Self {
        Self {
            ms_graph: "https://graph.microsoft.com/v1.0".into(),
            google_gmail: "https://gmail.googleapis.com/gmail/v1".into(),
            google_cal: "https://www.googleapis.com/calendar/v3".into(),
            google_tasks: "https://tasks.googleapis.com/tasks/v1".into(),
            google_drive: "https://www.googleapis.com/drive/v3".into(),
        }
    }
}

pub fn sync_all(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    eps: &ApiEndpoints,
) -> Result<CloudSyncReport, String> {
    let tok = refresh_token_if_needed(cfg, meta_dir, &cfg.provider)?;
    let mut warnings = Vec::new();

    let mail_synced = match cfg.provider.as_str() {
        "microsoft" => sync_ms_mail(&tok.access_token, &eps.ms_graph, meta_dir),
        "google" => sync_google_mail(&tok.access_token, &eps.google_gmail, meta_dir),
        other => Err(format!("Cloud mail sync not supported for provider '{}'", other)),
    }
    .unwrap_or_else(|e| {
        warnings.push(format!("mail: {}", e));
        0
    });

    let calendar_synced = match cfg.provider.as_str() {
        "microsoft" => sync_ms_calendar(&tok.access_token, &eps.ms_graph, meta_dir),
        "google" => sync_google_calendar(&tok.access_token, &eps.google_cal, meta_dir),
        _ => Ok(0),
    }
    .unwrap_or_else(|e| {
        warnings.push(format!("calendar: {}", e));
        0
    });

    let tasks_synced = match cfg.provider.as_str() {
        "microsoft" => sync_ms_tasks(&tok.access_token, &eps.ms_graph, meta_dir),
        "google" => sync_google_tasks(&tok.access_token, &eps.google_tasks, meta_dir),
        _ => Ok(0),
    }
    .unwrap_or_else(|e| {
        warnings.push(format!("tasks: {}", e));
        0
    });

    let drive_items = list_drive_items_with_token(&cfg.provider, &tok.access_token, None, eps)
        .map(|v| v.len())
        .unwrap_or_else(|e| {
            warnings.push(format!("drive: {}", e));
            0
        });

    Ok(CloudSyncReport {
        provider: cfg.provider.clone(),
        email: tok.email,
        mail_synced,
        calendar_synced,
        tasks_synced,
        drive_items,
        warnings,
    })
}

pub fn list_drive(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    folder_id: Option<&str>,
    eps: &ApiEndpoints,
) -> Result<Vec<CloudDriveItem>, String> {
    let tok = refresh_token_if_needed(cfg, meta_dir, &cfg.provider)?;
    list_drive_items_with_token(&cfg.provider, &tok.access_token, folder_id, eps)
}

pub fn download_drive_file(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    item_id: &str,
    dest_path: &Path,
    eps: &ApiEndpoints,
) -> Result<u64, String> {
    let tok = refresh_token_if_needed(cfg, meta_dir, &cfg.provider)?;
    let url = match cfg.provider.as_str() {
        "microsoft" => format!("{}/me/drive/items/{}/content", eps.ms_graph, pct_encode(item_id)),
        "google" => format!("{}/files/{}?alt=media", eps.google_drive, pct_encode(item_id)),
        other => return Err(format!("Unsupported drive provider '{}'", other)),
    };
    let resp = ureq::get(&url)
        .set("Authorization", &format!("Bearer {}", tok.access_token))
        .call()
        .map_err(|e| format!("Cloud download failed: {}", e))?;
    let mut bytes = Vec::new();
    use std::io::Read;
    resp.into_reader()
        .take(50 * 1024 * 1024)
        .read_to_end(&mut bytes)
        .map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(dest_path, &bytes)?;
    Ok(bytes.len() as u64)
}

pub fn upload_drive_file(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    src_path: &Path,
    remote_name: &str,
    eps: &ApiEndpoints,
) -> Result<String, String> {
    let tok = refresh_token_if_needed(cfg, meta_dir, &cfg.provider)?;
    let data = fs::read(src_path).map_err(|e| e.to_string())?;
    match cfg.provider.as_str() {
        "microsoft" => {
            let url = format!("{}/me/drive/root:/{}:/content", eps.ms_graph, pct_encode(remote_name));
            let resp = ureq::put(&url)
                .set("Authorization", &format!("Bearer {}", tok.access_token))
                .set("Content-Type", "application/octet-stream")
                .send_bytes(&data)
                .map_err(|e| format!("OneDrive upload failed: {}", e))?;
            let val: serde_json::Value = resp.into_json().unwrap_or_default();
            Ok(val["id"].as_str().unwrap_or(remote_name).to_string())
        }
        "google" => {
            let url = format!(
                "{}/files?uploadType=media",
                eps.google_drive.replace("/drive/v3", "/upload/drive/v3")
            );
            let resp = ureq::post(&url)
                .set("Authorization", &format!("Bearer {}", tok.access_token))
                .set("Content-Type", "application/octet-stream")
                .send_bytes(&data)
                .map_err(|e| format!("Google Drive upload failed: {}", e))?;
            let val: serde_json::Value = resp.into_json().unwrap_or_default();
            Ok(val["id"].as_str().unwrap_or(remote_name).to_string())
        }
        other => Err(format!("Unsupported drive provider '{}'", other)),
    }
}

/// Create a cloud draft (or send ONLY if `confirmed == true`).
pub fn send_or_draft_cloud_mail(
    cfg: &ProviderConfig,
    meta_dir: &Path,
    to: &[String],
    subject: &str,
    body: &str,
    confirmed_send: bool,
    eps: &ApiEndpoints,
) -> Result<String, String> {
    if to.is_empty() {
        return Err("Provide at least one recipient".into());
    }
    let tok = refresh_token_if_needed(cfg, meta_dir, &cfg.provider)?;
    match cfg.provider.as_str() {
        "microsoft" => {
            let rcpts: Vec<serde_json::Value> = to
                .iter()
                .map(|addr| serde_json::json!({"emailAddress": {"address": addr}}))
                .collect();
            let msg_obj = serde_json::json!({
                "subject": subject,
                "body": {"contentType": "Text", "content": body},
                "toRecipients": rcpts
            });
            let (url, payload) = if confirmed_send {
                (format!("{}/me/sendMail", eps.ms_graph), serde_json::json!({"message": msg_obj}))
            } else {
                (format!("{}/me/messages", eps.ms_graph), msg_obj)
            };
            let _ = ureq::post(&url)
                .set("Authorization", &format!("Bearer {}", tok.access_token))
                .send_json(payload)
                .map_err(|e| format!("Microsoft mail API error: {}", e))?;
            Ok(if confirmed_send { "sent" } else { "draft_created" }.into())
        }
        "google" => {
            let raw_rfc = format!(
                "To: {}\r\nSubject: {}\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n{}",
                to.join(", "),
                subject,
                body
            );
            let encoded = crate::oauth::b64url(raw_rfc.as_bytes());
            let (url, payload) = if confirmed_send {
                (
                    format!("{}/users/me/messages/send", eps.google_gmail),
                    serde_json::json!({"raw": encoded}),
                )
            } else {
                (
                    format!("{}/users/me/drafts", eps.google_gmail),
                    serde_json::json!({"message": {"raw": encoded}}),
                )
            };
            let _ = ureq::post(&url)
                .set("Authorization", &format!("Bearer {}", tok.access_token))
                .send_json(payload)
                .map_err(|e| format!("Gmail API error: {}", e))?;
            Ok(if confirmed_send { "sent" } else { "draft_created" }.into())
        }
        other => Err(format!("Unsupported mail provider '{}'", other)),
    }
}

// ---------------------------------------------------------------------------
// Microsoft Graph helpers
// ---------------------------------------------------------------------------

fn sync_ms_mail(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let url = format!(
        "{}/me/messages?$top=25&$select=id,subject,from,toRecipients,bodyPreview,isRead,receivedDateTime",
        base
    );
    let val: serde_json::Value = ureq::get(&url)
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;

    let mut msgs = load_messages(meta_dir);
    let mut added = 0usize;
    for item in val["value"].as_array().cloned().unwrap_or_default() {
        let id = format!("ms-{}", item["id"].as_str().unwrap_or(""));
        if id == "ms-" || msgs.iter().any(|m| m.id == id) {
            continue;
        }
        let from_name = item["from"]["emailAddress"]["name"].as_str().unwrap_or("");
        let from_addr = item["from"]["emailAddress"]["address"].as_str().unwrap_or("unknown");
        let from = if from_name.is_empty() {
            from_addr.to_string()
        } else {
            format!("{} <{}>", from_name, from_addr)
        };
        let to: Vec<String> = item["toRecipients"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|r| r["emailAddress"]["address"].as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        msgs.insert(
            0,
            MailEntry {
                id,
                folder: "Inbox".into(),
                from,
                to,
                cc: vec![],
                subject: item["subject"].as_str().unwrap_or("(No subject)").to_string(),
                body: sanitize_html_if_needed(item["bodyPreview"].as_str().unwrap_or("")),
                unread: !item["isRead"].as_bool().unwrap_or(true),
                starred: false,
                received_at: item["receivedDateTime"]
                    .as_str()
                    .map(String::from)
                    .unwrap_or_else(|| Utc::now().to_rfc3339()),
                attachments: vec![],
            },
        );
        added += 1;
    }
    save_messages(meta_dir, &msgs)?;
    Ok(added)
}

fn sync_ms_calendar(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let url = format!("{}/me/events?$top=25&$select=id,subject,start,end,location,bodyPreview,organizer", base);
    let val: serde_json::Value = ureq::get(&url)
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;
    let mut evs = load_events(meta_dir);
    let mut added = 0usize;
    for item in val["value"].as_array().cloned().unwrap_or_default() {
        let id = format!("ms-ev-{}", item["id"].as_str().unwrap_or(""));
        if id == "ms-ev-" || evs.iter().any(|e| e.id == id) {
            continue;
        }
        evs.push(CalendarEvent {
            id,
            title: item["subject"].as_str().unwrap_or("Event").to_string(),
            start_iso: item["start"]["dateTime"].as_str().unwrap_or("").to_string(),
            end_iso: item["end"]["dateTime"].as_str().unwrap_or("").to_string(),
            location: item["location"]["displayName"].as_str().unwrap_or("").to_string(),
            notes: item["bodyPreview"].as_str().unwrap_or("").to_string(),
            organizer: item["organizer"]["emailAddress"]["address"].as_str().unwrap_or("").to_string(),
        });
        added += 1;
    }
    evs.sort_by(|a, b| a.start_iso.cmp(&b.start_iso));
    save_events(meta_dir, &evs)?;
    Ok(added)
}

fn sync_ms_tasks(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let lists_val: serde_json::Value = ureq::get(&format!("{}/me/todo/lists", base))
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;
    let Some(first_list_id) = lists_val["value"]
        .as_array()
        .and_then(|a| a.first())
        .and_then(|v| v["id"].as_str())
    else {
        return Ok(0);
    };
    let tasks_val: serde_json::Value = ureq::get(&format!("{}/me/todo/lists/{}/tasks?$top=30", base, pct_encode(first_list_id)))
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;

    let mut cards = load_tasks(meta_dir);
    let mut added = 0usize;
    for item in tasks_val["value"].as_array().cloned().unwrap_or_default() {
        let id = format!("ms-task-{}", item["id"].as_str().unwrap_or(""));
        if id == "ms-task-" || cards.iter().any(|t| t.id == id) {
            continue;
        }
        let done = item["status"].as_str() == Some("completed");
        cards.push(TaskCard {
            id,
            bucket: if done { "Done" } else { "Inbox" }.into(),
            title: item["title"].as_str().unwrap_or("Microsoft To Do").to_string(),
            description: item["body"]["content"].as_str().unwrap_or("").to_string(),
            priority: item["importance"].as_str().unwrap_or("normal").to_string(),
            due_date: item["dueDateTime"]["dateTime"].as_str().map(String::from),
            labels: vec!["microsoft".into()],
            checklist: vec![],
            created_at: Utc::now().to_rfc3339(),
        });
        added += 1;
    }
    save_tasks(meta_dir, &cards)?;
    Ok(added)
}

// ---------------------------------------------------------------------------
// Google REST API helpers
// ---------------------------------------------------------------------------

fn sync_google_mail(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let list_val: serde_json::Value = ureq::get(&format!("{}/users/me/messages?maxResults=15", base))
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;

    let mut msgs = load_messages(meta_dir);
    let mut added = 0usize;
    for stub in list_val["messages"].as_array().cloned().unwrap_or_default() {
        let raw_id = stub["id"].as_str().unwrap_or("");
        let id = format!("goog-{}", raw_id);
        if raw_id.is_empty() || msgs.iter().any(|m| m.id == id) {
            continue;
        }
        let Ok(detail) = ureq::get(&format!(
            "{}/users/me/messages/{}?format=metadata&metadataHeaders=From&metadataHeaders=To&metadataHeaders=Subject&metadataHeaders=Date",
            base,
            pct_encode(raw_id)
        ))
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .and_then(|r| r.into_json::<serde_json::Value>().map_err(|e| e.into())) else {
            continue;
        };

        let mut from = String::new();
        let mut to = String::new();
        let mut subject = String::from("(No subject)");
        for h in detail["payload"]["headers"].as_array().cloned().unwrap_or_default() {
            match h["name"].as_str().unwrap_or("").to_ascii_lowercase().as_str() {
                "from" => from = h["value"].as_str().unwrap_or("").to_string(),
                "to" => to = h["value"].as_str().unwrap_or("").to_string(),
                "subject" => subject = h["value"].as_str().unwrap_or("(No subject)").to_string(),
                _ => {}
            }
        }
        let labels = detail["labelIds"].as_array().cloned().unwrap_or_default();
        let unread = labels.iter().any(|l| l.as_str() == Some("UNREAD"));
        let starred = labels.iter().any(|l| l.as_str() == Some("STARRED"));

        msgs.insert(
            0,
            MailEntry {
                id,
                folder: "Inbox".into(),
                from,
                to: if to.is_empty() { vec![] } else { vec![to] },
                cc: vec![],
                subject,
                body: detail["snippet"].as_str().unwrap_or("").to_string(),
                unread,
                starred,
                received_at: Utc::now().to_rfc3339(),
                attachments: vec![],
            },
        );
        added += 1;
    }
    save_messages(meta_dir, &msgs)?;
    Ok(added)
}

fn sync_google_calendar(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let val: serde_json::Value = ureq::get(&format!("{}/calendars/primary/events?maxResults=25", base))
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;
    let mut evs = load_events(meta_dir);
    let mut added = 0usize;
    for item in val["items"].as_array().cloned().unwrap_or_default() {
        let id = format!("goog-ev-{}", item["id"].as_str().unwrap_or(""));
        if id == "goog-ev-" || evs.iter().any(|e| e.id == id) {
            continue;
        }
        evs.push(CalendarEvent {
            id,
            title: item["summary"].as_str().unwrap_or("Event").to_string(),
            start_iso: item["start"]["dateTime"]
                .as_str()
                .or_else(|| item["start"]["date"].as_str())
                .unwrap_or("")
                .to_string(),
            end_iso: item["end"]["dateTime"]
                .as_str()
                .or_else(|| item["end"]["date"].as_str())
                .unwrap_or("")
                .to_string(),
            location: item["location"].as_str().unwrap_or("").to_string(),
            notes: item["description"].as_str().unwrap_or("").to_string(),
            organizer: item["organizer"]["email"].as_str().unwrap_or("").to_string(),
        });
        added += 1;
    }
    evs.sort_by(|a, b| a.start_iso.cmp(&b.start_iso));
    save_events(meta_dir, &evs)?;
    Ok(added)
}

fn sync_google_tasks(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let val: serde_json::Value = ureq::get(&format!("{}/lists/@default/tasks?maxResults=30", base))
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;
    let mut cards = load_tasks(meta_dir);
    let mut added = 0usize;
    for item in val["items"].as_array().cloned().unwrap_or_default() {
        let id = format!("goog-task-{}", item["id"].as_str().unwrap_or(""));
        if id == "goog-task-" || cards.iter().any(|t| t.id == id) {
            continue;
        }
        let done = item["status"].as_str() == Some("completed");
        cards.push(TaskCard {
            id,
            bucket: if done { "Done" } else { "Inbox" }.into(),
            title: item["title"].as_str().unwrap_or("Google Task").to_string(),
            description: item["notes"].as_str().unwrap_or("").to_string(),
            priority: "normal".into(),
            due_date: item["due"].as_str().map(String::from),
            labels: vec!["google".into()],
            checklist: vec![],
            created_at: Utc::now().to_rfc3339(),
        });
        added += 1;
    }
    save_tasks(meta_dir, &cards)?;
    Ok(added)
}

fn list_drive_items_with_token(
    provider: &str,
    token: &str,
    folder_id: Option<&str>,
    eps: &ApiEndpoints,
) -> Result<Vec<CloudDriveItem>, String> {
    match provider {
        "microsoft" => {
            let url = if let Some(fid) = folder_id.filter(|s| !s.is_empty()) {
                format!("{}/me/drive/items/{}/children?$top=50", eps.ms_graph, pct_encode(fid))
            } else {
                format!("{}/me/drive/root/children?$top=50", eps.ms_graph)
            };
            let val: serde_json::Value = ureq::get(&url)
                .set("Authorization", &format!("Bearer {}", token))
                .call()
                .map_err(|e| e.to_string())?
                .into_json()
                .map_err(|e| e.to_string())?;
            Ok(val["value"]
                .as_array()
                .cloned()
                .unwrap_or_default()
                .into_iter()
                .map(|it| CloudDriveItem {
                    id: it["id"].as_str().unwrap_or("").to_string(),
                    provider: "microsoft".into(),
                    name: it["name"].as_str().unwrap_or("").to_string(),
                    is_folder: it["folder"].is_object(),
                    size: it["size"].as_u64().unwrap_or(0),
                    modified: it["lastModifiedDateTime"].as_str().unwrap_or("").to_string(),
                    web_url: it["webUrl"].as_str().unwrap_or("").to_string(),
                })
                .collect())
        }
        "google" => {
            let q = if let Some(fid) = folder_id.filter(|s| !s.is_empty()) {
                format!("'{}' in parents and trashed = false", fid)
            } else {
                "trashed = false".into()
            };
            let url = format!(
                "{}/files?pageSize=50&fields=files(id,name,mimeType,size,modifiedTime,webViewLink)&q={}",
                eps.google_drive,
                pct_encode(&q)
            );
            let val: serde_json::Value = ureq::get(&url)
                .set("Authorization", &format!("Bearer {}", token))
                .call()
                .map_err(|e| e.to_string())?
                .into_json()
                .map_err(|e| e.to_string())?;
            Ok(val["files"]
                .as_array()
                .cloned()
                .unwrap_or_default()
                .into_iter()
                .map(|it| CloudDriveItem {
                    id: it["id"].as_str().unwrap_or("").to_string(),
                    provider: "google".into(),
                    name: it["name"].as_str().unwrap_or("").to_string(),
                    is_folder: it["mimeType"].as_str() == Some("application/vnd.google-apps.folder"),
                    size: it["size"].as_str().and_then(|s| s.parse::<u64>().ok()).unwrap_or(0),
                    modified: it["modifiedTime"].as_str().unwrap_or("").to_string(),
                    web_url: it["webViewLink"].as_str().unwrap_or("").to_string(),
                })
                .collect())
        }
        other => Err(format!("Unsupported drive provider '{}'", other)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::oauth::{save_vault, StoredToken};
    use std::collections::HashMap;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use tempfile::tempdir;

    #[test]
    fn test_microsoft_graph_sync_all_mock() {
        let srv = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = srv.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for _ in 0..5 {
                let Ok((mut s, _)) = srv.accept() else { break };
                let mut buf = [0u8; 2048];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let path = req.split_whitespace().nth(1).unwrap_or("");
                let body = if path.contains("/me/messages") {
                    serde_json::json!({"value": [{"id": "m1", "subject": "Q1 Kickoff", "from": {"emailAddress": {"name": "Alex", "address": "alex@contoso.test"}}, "toRecipients": [], "bodyPreview": "See attached agenda.", "isRead": false, "receivedDateTime": "2026-12-27T10:00:00Z"}]}).to_string()
                } else if path.contains("/me/events") {
                    serde_json::json!({"value": [{"id": "e1", "subject": "Architecture Sync", "start": {"dateTime": "2026-12-28T09:00:00Z"}, "end": {"dateTime": "2026-12-28T10:00:00Z"}, "location": {"displayName": "Teams"}, "bodyPreview": "Review", "organizer": {"emailAddress": {"address": "alex@contoso.test"}}}]}).to_string()
                } else if path.contains("/me/todo/lists/l1/tasks") {
                    serde_json::json!({"value": [{"id": "t1", "title": "Approve release notes", "status": "notStarted", "importance": "high", "body": {"content": ""}}]}).to_string()
                } else if path.contains("/me/todo/lists") {
                    serde_json::json!({"value": [{"id": "l1", "displayName": "Tasks"}]}).to_string()
                } else if path.contains("/me/drive") {
                    serde_json::json!({"value": [{"id": "d1", "name": "Roadmap.pdf", "size": 2048, "lastModifiedDateTime": "2026-12-27T09:00:00Z", "webUrl": "https://onedrive.test/d1"}]}).to_string()
                } else {
                    "{}".into()
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = s.write_all(resp.as_bytes());
            }
        });

        let dir = tempdir().unwrap();
        let mut vault = HashMap::new();
        vault.insert(
            "microsoft".into(),
            StoredToken {
                provider: "microsoft".into(),
                email: "ada@contoso.test".into(),
                display_name: "Ada".into(),
                subject: "sub-1".into(),
                access_token: "mock-ms-token".into(),
                refresh_token: String::new(),
                scope: "User.Read".into(),
                expires_at_epoch: Utc::now().timestamp() + 3600,
                obtained_at: Utc::now().to_rfc3339(),
            },
        );
        save_vault(dir.path(), &vault).unwrap();

        let cfg = ProviderConfig::microsoft_default("cid", "common");
        let mut eps = ApiEndpoints::default();
        eps.ms_graph = format!("http://127.0.0.1:{}", port);

        let rep = sync_all(&cfg, dir.path(), &eps).unwrap();
        assert_eq!(rep.mail_synced, 1);
        assert_eq!(rep.calendar_synced, 1);
        assert_eq!(rep.tasks_synced, 1);
        assert_eq!(rep.drive_items, 1);
        assert!(load_messages(dir.path()).iter().any(|m| m.subject == "Q1 Kickoff"));
        assert!(load_events(dir.path()).iter().any(|e| e.title == "Architecture Sync"));
        assert!(load_tasks(dir.path()).iter().any(|t| t.title == "Approve release notes"));
    }
}
