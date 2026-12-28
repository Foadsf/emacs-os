//! Live Cloud Connectors for Microsoft Graph (M365 / Outlook / Calendar / To Do / OneDrive)
//! and Google REST APIs (Gmail / Google Calendar / Google Tasks / Google Drive).
//! Uses pure-Rust `ureq` + `rustls` with automatic OAuth2 Bearer token refresh.
//! Sending mail ALWAYS requires explicit `confirmed: true`.

use crate::mail;
use crate::oauth::{pct_encode, refresh_token_if_needed, ProviderConfig};
use crate::productivity::{load_tasks, save_tasks, TaskCard};
use crate::net::store_guard;
use crate::calendar::{load_events, normalize_time, save_events, CalendarEvent};
use chrono::{Duration, Utc};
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
    let resp = crate::net::agent().get(&url)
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
            let resp = crate::net::agent().put(&url)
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
            let resp = crate::net::agent().post(&url)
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

/// Send a complete RFC 5322 message.  The caller has the user's confirmation.
pub fn send_mail(cfg: &ProviderConfig, meta_dir: &Path, mime: &[u8], eps: &ApiEndpoints) -> Result<(), String> {
    let tok = refresh_token_if_needed(cfg, meta_dir, &cfg.provider)?;
    let auth = format!("Bearer {}", tok.access_token);
    match cfg.provider.as_str() {
        "microsoft" => crate::net::agent()
            .post(&format!("{}/me/sendMail", eps.ms_graph))
            .set("Authorization", &auth)
            .set("Content-Type", "text/plain")
            .send_string(&mail::b64_encode(mime))
            .map_err(|e| format!("Microsoft refused the message: {}", api_error(e)))?,
        "google" => crate::net::agent()
            .post(&format!("{}/users/me/messages/send", eps.google_gmail))
            .set("Authorization", &auth)
            .send_json(serde_json::json!({"raw": crate::oauth::b64url(mime)}))
            .map_err(|e| format!("Gmail refused the message: {}", api_error(e)))?,
        other => return Err(format!("Unsupported mail provider '{}'", other)),
    };
    Ok(())
}

/// The provider's own explanation, if it gave one.
fn api_error(e: ureq::Error) -> String {
    match e {
        ureq::Error::Status(code, resp) => {
            let v: serde_json::Value = resp.into_json().unwrap_or_default();
            match v["error"]["message"].as_str() {
                Some(m) => format!("{} ({})", m, code),
                None => format!("HTTP {}", code),
            }
        }
        other => other.to_string(),
    }
}

fn get_json(url: &str, token: &str) -> Result<serde_json::Value, String> {
    crate::net::agent()
        .get(url)
        .set("Authorization", &format!("Bearer {}", token))
        .call()
        .map_err(api_error)?
        .into_json()
        .map_err(|e| e.to_string())
}

/// Days of the calendar that are kept in step with the provider.
fn calendar_window() -> (String, String) {
    let day = |d: i64| (Utc::now() + Duration::days(d)).format("%Y-%m-%dT00:00:00Z").to_string();
    (day(-31), day(183))
}

/// Make the provider's events in the window what the provider says, so that
/// changed and cancelled ones do not linger.  PREFIX marks its events.
fn merge_events(meta_dir: &Path, prefix: &str, from: &str, events: Vec<CalendarEvent>) -> Result<usize, String> {
    let _stores = store_guard(meta_dir)?;
    let n = events.len();
    let mut all = load_events(meta_dir);
    all.retain(|e| !(e.id.starts_with(prefix) && (e.end_iso.as_str() >= from || events.iter().any(|n| n.id == e.id))));
    all.extend(events);
    all.sort_by(|a, b| a.start_iso.cmp(&b.start_iso));
    save_events(meta_dir, &all)?;
    Ok(n)
}

/// Add new tasks; for known ones take over what the provider changed, but
/// leave the column the user put them in, unless they were completed.
fn merge_tasks(meta_dir: &Path, tasks: Vec<TaskCard>) -> Result<usize, String> {
    let _stores = store_guard(meta_dir)?;
    let mut cards = load_tasks(meta_dir);
    let mut added = 0;
    for t in tasks {
        if let Some(old) = cards.iter_mut().find(|c| c.id == t.id) {
            old.title = t.title;
            old.description = t.description;
            old.due_date = t.due_date;
            if t.bucket == "Done" {
                old.bucket = t.bucket;
            }
        } else {
            cards.push(t);
            added += 1;
        }
    }
    save_tasks(meta_dir, &cards)?;
    Ok(added)
}

// ---------------------------------------------------------------------------
// Microsoft Graph helpers
// ---------------------------------------------------------------------------

fn sync_ms_mail(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let val = get_json(
        &format!("{}/me/mailFolders/inbox/messages?$top=25&$orderby=receivedDateTime%20desc&$select=id,isRead,flag", base),
        token,
    )?;
    let listed: Vec<mail::RemoteMessage> = items(&val["value"])
        .filter_map(|m| {
            Some(mail::RemoteMessage {
                id: format!("ms-{}", m["id"].as_str()?),
                unread: !m["isRead"].as_bool().unwrap_or(true),
                starred: m["flag"]["flagStatus"].as_str() == Some("flagged"),
            })
        })
        .collect();
    mail::merge_remote(meta_dir, &listed, |id| {
        let url = format!("{}/me/messages/{}/$value", base, pct_encode(&id["ms-".len()..]));
        let resp = crate::net::agent()
            .get(&url)
            .set("Authorization", &format!("Bearer {}", token))
            .call()
            .map_err(api_error)?;
        mail::read_limited(resp.into_reader())
    })
}

fn items(v: &serde_json::Value) -> impl Iterator<Item = &serde_json::Value> {
    v.as_array().into_iter().flatten()
}

fn sync_ms_calendar(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let (from, to) = calendar_window();
    let val = get_json(
        &format!(
            "{}/me/calendarView?startDateTime={}&endDateTime={}&$top=250&$orderby=start/dateTime&$select=id,subject,start,end,isAllDay,location,bodyPreview,organizer",
            base, from, to
        ),
        token,
    )?;
    // Without a Prefer header Graph answers in UTC, but does not say so in
    // the time itself.  Days that are all-day events stay plain dates.
    let time = |t: &serde_json::Value, all_day: bool| {
        let s = t["dateTime"].as_str().unwrap_or("");
        if all_day {
            s.get(..10).unwrap_or(s).to_string()
        } else {
            normalize_time(&format!("{}Z", s.split('.').next().unwrap_or("").trim_end_matches('Z')))
        }
    };
    let events = items(&val["value"])
        .filter_map(|e| {
            let all_day = e["isAllDay"].as_bool().unwrap_or(false);
            Some(CalendarEvent {
                id: format!("ms-ev-{}", e["id"].as_str()?),
                title: e["subject"].as_str().unwrap_or("Event").to_string(),
                start_iso: time(&e["start"], all_day),
                end_iso: time(&e["end"], all_day),
                location: e["location"]["displayName"].as_str().unwrap_or("").to_string(),
                notes: e["bodyPreview"].as_str().unwrap_or("").to_string(),
                organizer: e["organizer"]["emailAddress"]["address"].as_str().unwrap_or("").to_string(),
            })
        })
        .collect();
    merge_events(meta_dir, "ms-ev-", &from, events)
}

fn sync_ms_tasks(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let lists = get_json(&format!("{}/me/todo/lists", base), token)?;
    let mut tasks = Vec::new();
    for list in items(&lists["value"]).filter_map(|l| l["id"].as_str()).take(10) {
        let val = get_json(&format!("{}/me/todo/lists/{}/tasks?$top=50", base, pct_encode(list)), token)?;
        tasks.extend(items(&val["value"]).filter_map(|t| {
            Some(TaskCard {
                id: format!("ms-task-{}", t["id"].as_str()?),
                bucket: if t["status"].as_str() == Some("completed") { "Done" } else { "Inbox" }.into(),
                title: t["title"].as_str().unwrap_or("Microsoft To Do").to_string(),
                description: t["body"]["content"].as_str().unwrap_or("").to_string(),
                priority: t["importance"].as_str().unwrap_or("normal").to_string(),
                due_date: t["dueDateTime"]["dateTime"].as_str().and_then(|d| d.get(..10)).map(String::from),
                labels: vec!["microsoft".into()],
                checklist: vec![],
                created_at: Utc::now().to_rfc3339(),
            })
        }));
    }
    merge_tasks(meta_dir, tasks)
}

// ---------------------------------------------------------------------------
// Google REST API helpers
// ---------------------------------------------------------------------------

fn sync_google_mail(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let val = get_json(&format!("{}/users/me/messages?maxResults=25&labelIds=INBOX", base), token)?;
    let mut listed = Vec::new();
    for id in items(&val["messages"]).filter_map(|m| m["id"].as_str()) {
        let m = get_json(&format!("{}/users/me/messages/{}?format=minimal", base, pct_encode(id)), token)?;
        let has = |label: &str| items(&m["labelIds"]).any(|l| l.as_str() == Some(label));
        listed.push(mail::RemoteMessage {
            id: format!("goog-{}", id),
            unread: has("UNREAD"),
            starred: has("STARRED"),
        });
    }
    mail::merge_remote(meta_dir, &listed, |id| {
        let id = &id["goog-".len()..];
        let m = get_json(&format!("{}/users/me/messages/{}?format=raw", base, pct_encode(id)), token)?;
        crate::oauth::b64url_decode(m["raw"].as_str().unwrap_or(""))
    })
}

fn sync_google_calendar(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let (from, to) = calendar_window();
    let val = get_json(
        &format!(
            "{}/calendars/primary/events?maxResults=250&singleEvents=true&orderBy=startTime&timeMin={}&timeMax={}",
            base,
            pct_encode(&from),
            pct_encode(&to)
        ),
        token,
    )?;
    let time = |t: &serde_json::Value| normalize_time(t["dateTime"].as_str().or(t["date"].as_str()).unwrap_or(""));
    let events = items(&val["items"])
        .filter_map(|e| {
            Some(CalendarEvent {
                id: format!("goog-ev-{}", e["id"].as_str()?),
                title: e["summary"].as_str().unwrap_or("Event").to_string(),
                start_iso: time(&e["start"]),
                end_iso: time(&e["end"]),
                location: e["location"].as_str().unwrap_or("").to_string(),
                notes: e["description"].as_str().unwrap_or("").to_string(),
                organizer: e["organizer"]["email"].as_str().unwrap_or("").to_string(),
            })
        })
        .collect();
    merge_events(meta_dir, "goog-ev-", &from, events)
}

fn sync_google_tasks(token: &str, base: &str, meta_dir: &Path) -> Result<usize, String> {
    let val = get_json(&format!("{}/lists/@default/tasks?maxResults=100", base), token)?;
    let tasks = items(&val["items"])
        .filter_map(|t| {
            Some(TaskCard {
                id: format!("goog-task-{}", t["id"].as_str()?),
                bucket: if t["status"].as_str() == Some("completed") { "Done" } else { "Inbox" }.into(),
                title: t["title"].as_str().unwrap_or("Google Task").to_string(),
                description: t["notes"].as_str().unwrap_or("").to_string(),
                priority: "normal".into(),
                due_date: t["due"].as_str().and_then(|d| d.get(..10)).map(String::from),
                labels: vec!["google".into()],
                checklist: vec![],
                created_at: Utc::now().to_rfc3339(),
            })
        })
        .collect();
    merge_tasks(meta_dir, tasks)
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
            let val: serde_json::Value = crate::net::agent().get(&url)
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
            let val: serde_json::Value = crate::net::agent().get(&url)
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

    const MIME: &str = "From: Alex <alex@contoso.test>\r\nTo: ada@contoso.test\r\nSubject: =?utf-8?Q?Q1_Kickoff_=E2=9C=93?=\r\nDate: Sun, 27 Dec 2026 10:00:00 +0100\r\nMessage-ID: <k1@contoso.test>\r\n\r\nSee attached agenda, all of it.\r\n";

    #[test]
    fn test_calendar_merge_follows_the_provider() {
        let dir = tempdir().unwrap();
        let ev = |id: &str, title: &str, start: &str| CalendarEvent {
            id: id.into(),
            title: title.into(),
            start_iso: start.into(),
            end_iso: start.into(),
            location: String::new(),
            notes: String::new(),
            organizer: String::new(),
        };
        save_events(
            dir.path(),
            &[
                ev("ms-ev-old", "Long past", "2020-01-01T09:00:00Z"),
                ev("ms-ev-1", "Moved", "2026-12-28T09:00:00Z"),
                ev("ms-ev-2", "Cancelled", "2026-12-28T11:00:00Z"),
                ev("ev-local", "Mine", "2026-12-28T12:00:00Z"),
            ],
        )
        .unwrap();
        merge_events(dir.path(), "ms-ev-", "2026-11-27T00:00:00Z", vec![ev("ms-ev-1", "Moved", "2026-12-29T09:00:00Z")]).unwrap();
        let got: Vec<_> = load_events(dir.path()).into_iter().map(|e| (e.title, e.start_iso)).collect();
        assert_eq!(
            got,
            [
                ("Long past".to_string(), "2020-01-01T09:00:00Z".to_string()),
                ("Mine".to_string(), "2026-12-28T12:00:00Z".to_string()),
                ("Moved".to_string(), "2026-12-29T09:00:00Z".to_string()),
            ]
        );
    }

    #[test]
    fn test_microsoft_graph_sync_all_mock() {
        let srv = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = srv.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for _ in 0..6 {
                let Ok((mut s, _)) = srv.accept() else { break };
                let mut buf = [0u8; 2048];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let path = req.split_whitespace().nth(1).unwrap_or("");
                let body = if path.contains("/me/messages/m1/$value") {
                    MIME.to_string()
                } else if path.contains("/inbox/messages") {
                    serde_json::json!({"value": [{"id": "m1", "isRead": false}]}).to_string()
                } else if path.contains("/me/calendarView") {
                    serde_json::json!({"value": [{"id": "e1", "subject": "Architecture Sync", "start": {"dateTime": "2026-12-28T09:00:00.0000000", "timeZone": "UTC"}, "end": {"dateTime": "2026-12-28T10:00:00.0000000", "timeZone": "UTC"}, "location": {"displayName": "Teams"}, "bodyPreview": "Review", "organizer": {"emailAddress": {"address": "alex@contoso.test"}}}]}).to_string()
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
        assert_eq!(rep.warnings, Vec::<String>::new());
        let msgs = mail::load_messages(dir.path());
        let m = msgs.iter().find(|m| m.subject == "Q1 Kickoff \u{2713}").expect("message with a decoded subject");
        assert_eq!(m.body.trim(), "See attached agenda, all of it.");
        assert_eq!(m.received_at, "2026-12-27T09:00:00+00:00");
        assert!(m.unread);
        let evs = load_events(dir.path());
        assert_eq!(evs[0].title, "Architecture Sync");
        assert_eq!(evs[0].start_iso, "2026-12-28T09:00:00Z");
        assert!(load_tasks(dir.path()).iter().any(|t| t.title == "Approve release notes"));
    }
}
