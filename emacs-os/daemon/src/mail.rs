//! Mail store and client.
//!
//! - Mailbox in the user's enclave (Inbox, Drafts, Sent, Archive, Trash)
//! - Search (`from:`, `to:`, `subject:`, `is:unread`, `is:starred`,
//!   `has:attachment`, `folder:`, `date:7d`)
//! - IMAP and SMTP over TLS with pure-Rust `rustls`
//! - Nothing is sent unless the caller has the user's confirmation

use chrono::{DateTime, Duration, Utc};
use mail_builder::headers::address::Address;
use mail_builder::MessageBuilder;
use mail_parser::{MessageParser, MimeHeaders};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::sync::Arc;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailAttachment {
    pub name: String,
    pub size_bytes: u64,
    pub content_type: String,
    #[serde(default)]
    pub enclave_rel: Option<String>,
    /// Contents in the store itself, as versions up to 0.5 wrote them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_b64: Option<String>,
    /// Name of the file in `mail-files` that has the contents.
    #[serde(default)]
    pub blob: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailEntry {
    pub id: String,
    pub folder: String, // "Inbox" | "Drafts" | "Sent" | "Archive" | "Trash"
    pub from: String,
    pub to: Vec<String>,
    #[serde(default)]
    pub cc: Vec<String>,
    pub subject: String,
    pub body: String,
    pub unread: bool,
    #[serde(default)]
    pub starred: bool,
    pub received_at: String,
    #[serde(default)]
    pub attachments: Vec<MailAttachment>,
    #[serde(default)]
    pub message_id: String,
    /// Message-ID of the message that a draft answers.
    #[serde(default)]
    pub in_reply_to: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailAccount {
    pub id: String,
    pub label: String,
    pub email: String,
    pub imap_host: String,
    pub imap_port: u16,
    pub smtp_host: String,
    pub smtp_port: u16,
    pub username: String,
    /// Password stored via OS keyring reference or optional session secret (never logged).
    #[serde(default)]
    pub keyring_key: String,
}

pub fn load_messages(meta_dir: &Path) -> Vec<MailEntry> {
    let p = meta_dir.join("mail_v2.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(v) = serde_json::from_str::<Vec<MailEntry>>(&raw) {
            return v;
        }
    }
    vec![
        MailEntry {
            id: "msg-welcome-1".into(),
            folder: "Inbox".into(),
            from: "Emacs OS <welcome@emacs-os.local>".into(),
            to: vec!["local@workspace".into()],
            cc: vec![],
            subject: "Welcome to Emacs OS Mail".into(),
            body: "This mailbox is stored in your workspace.\n\n- Accounts: connect Microsoft or Google, or add any IMAP/SMTP account.\n- Search with from:, subject:, is:unread, is:starred, has:attachment, date:7d.\n- Messages are shown as text. Remote images and scripts are never loaded.\n- Nothing is sent before you confirm it.\n".into(),
            unread: true,
            starred: true,
            received_at: Utc::now().to_rfc3339(),
            attachments: vec![],
            message_id: String::new(),
            in_reply_to: String::new(),
        },
    ]
}

pub fn save_messages(meta_dir: &Path, items: &[MailEntry]) -> Result<(), String> {
    let p = meta_dir.join("mail_v2.json");
    let raw = serde_json::to_string_pretty(items).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&p, raw.as_bytes())
}

pub fn load_accounts(meta_dir: &Path) -> Vec<MailAccount> {
    let p = meta_dir.join("mail_accounts.json");
    fs::read_to_string(&p)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

pub fn save_account(meta_dir: &Path, acc: MailAccount) -> Result<Vec<MailAccount>, String> {
    let mut list = load_accounts(meta_dir);
    list.retain(|a| a.id != acc.id && a.email != acc.email);
    list.push(acc);
    let raw = serde_json::to_string_pretty(&list).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&meta_dir.join("mail_accounts.json"), raw.as_bytes())?;
    Ok(list)
}

pub fn search_messages(meta_dir: &Path, folder: Option<&str>, raw_query: &str) -> Vec<MailEntry> {
    let mut items = load_messages(meta_dir);
    items.sort_by(|a, b| b.received_at.cmp(&a.received_at));
    let mut from_f: Option<String> = None;
    let mut to_f: Option<String> = None;
    let mut subj_f: Option<String> = None;
    let mut folder_f: Option<String> = folder.map(|s| s.to_ascii_lowercase());
    let mut only_unread = false;
    let mut only_starred = false;
    let mut only_attach = false;
    let mut min_date: Option<chrono::DateTime<Utc>> = None;
    let mut free_terms: Vec<String> = Vec::new();

    for tok in raw_query.split_whitespace() {
        let low = tok.to_ascii_lowercase();
        if let Some(v) = low.strip_prefix("from:") {
            from_f = Some(v.to_string());
        } else if let Some(v) = low.strip_prefix("to:") {
            to_f = Some(v.to_string());
        } else if let Some(v) = low.strip_prefix("subject:") {
            subj_f = Some(v.to_string());
        } else if let Some(v) = low.strip_prefix("folder:") {
            folder_f = Some(v.to_string());
        } else if low == "is:unread" {
            only_unread = true;
        } else if low == "is:starred" {
            only_starred = true;
        } else if low == "has:attachment" {
            only_attach = true;
        } else if let Some(v) = low.strip_prefix("date:") {
            if let Some(days_s) = v.strip_suffix('d') {
                if let Ok(days) = days_s.parse::<i64>() {
                    min_date = Some(Utc::now() - Duration::days(days));
                }
            }
        } else {
            free_terms.push(low);
        }
    }

    items
        .into_iter()
        .filter(|m| {
            if let Some(ref f) = folder_f {
                if f == "starred" {
                    if !m.starred {
                        return false;
                    }
                } else if f != "all" && m.folder.to_ascii_lowercase() != *f {
                    return false;
                }
            }
            if only_unread && !m.unread {
                return false;
            }
            if only_starred && !m.starred {
                return false;
            }
            if only_attach && m.attachments.is_empty() {
                return false;
            }
            if let Some(ref v) = from_f {
                if !m.from.to_ascii_lowercase().contains(v) {
                    return false;
                }
            }
            if let Some(ref v) = to_f {
                if !m.to.iter().any(|t| t.to_ascii_lowercase().contains(v)) {
                    return false;
                }
            }
            if let Some(ref v) = subj_f {
                if !m.subject.to_ascii_lowercase().contains(v) {
                    return false;
                }
            }
            if let Some(min_dt) = min_date {
                if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(&m.received_at) {
                    if dt.with_timezone(&Utc) < min_dt {
                        return false;
                    }
                }
            }
            for term in &free_terms {
                let hay = format!("{} {} {}", m.from, m.subject, m.body).to_ascii_lowercase();
                if !hay.contains(term) {
                    return false;
                }
            }
            true
        })
        .collect()
}

/// What the user wrote.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct DraftInput {
    /// Draft to replace; empty for a new one.
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub to: Vec<String>,
    #[serde(default)]
    pub cc: Vec<String>,
    #[serde(default)]
    pub subject: String,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub in_reply_to: String,
}

pub fn save_draft(meta_dir: &Path, input: DraftInput, attachments: Vec<MailAttachment>) -> Result<MailEntry, String> {
    let mut items = load_messages(meta_dir);
    let is_draft = |m: &MailEntry| m.id == input.id && m.folder == "Drafts";
    let id = if items.iter().any(is_draft) {
        input.id.clone()
    } else {
        format!("draft-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0))
    };
    items.retain(|m| m.id != id);
    let clean = |v: Vec<String>| v.into_iter().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
    let msg = MailEntry {
        id,
        folder: "Drafts".into(),
        from: String::new(),
        to: clean(input.to),
        cc: clean(input.cc),
        subject: input.subject.replace(['\r', '\n'], " "),
        body: input.body,
        unread: false,
        starred: false,
        received_at: Utc::now().to_rfc3339(),
        attachments,
        message_id: String::new(),
        in_reply_to: input.in_reply_to,
    };
    items.insert(0, msg.clone());
    save_messages(meta_dir, &items)?;
    Ok(msg)
}

/// Send draft ID with SEND, then file it under Sent.
pub fn send_draft(
    meta_dir: &Path,
    id: &str,
    from: &str,
    send: impl FnOnce(&MailEntry) -> Result<(), String>,
) -> Result<(), String> {
    let msg = {
        let _stores = crate::net::store_guard(meta_dir)?;
        load_messages(meta_dir)
            .into_iter()
            .find(|m| m.id == id && m.folder == "Drafts")
            .ok_or("This draft does not exist any more")?
    };
    send(&msg)?;
    let _stores = crate::net::store_guard(meta_dir)?;
    let mut items = load_messages(meta_dir);
    if let Some(m) = items.iter_mut().find(|m| m.id == id) {
        m.folder = "Sent".into();
        m.from = from.to_string();
        m.received_at = Utc::now().to_rfc3339();
    }
    save_messages(meta_dir, &items)
}

pub fn set_flags(meta_dir: &Path, id: &str, unread: Option<bool>, starred: Option<bool>) -> Result<MailEntry, String> {
    let mut items = load_messages(meta_dir);
    let msg = items
        .iter_mut()
        .find(|m| m.id == id)
        .ok_or_else(|| format!("Message '{}' not found", id))?;
    if let Some(u) = unread {
        msg.unread = u;
    }
    if let Some(s) = starred {
        msg.starred = s;
    }
    let out = msg.clone();
    save_messages(meta_dir, &items)?;
    Ok(out)
}

pub fn move_message(meta_dir: &Path, id: &str, target_folder: &str) -> Result<MailEntry, String> {
    let mut items = load_messages(meta_dir);
    let msg = items
        .iter_mut()
        .find(|m| m.id == id)
        .ok_or_else(|| format!("Message '{}' not found", id))?;
    msg.folder = target_folder.to_string();
    let out = msg.clone();
    save_messages(meta_dir, &items)?;
    Ok(out)
}

pub fn delete_message(meta_dir: &Path, id: &str) -> Result<bool, String> {
    let mut items = load_messages(meta_dir);
    if let Some(msg) = items.iter_mut().find(|m| m.id == id) {
        if msg.folder != "Trash" {
            msg.folder = "Trash".into();
            save_messages(meta_dir, &items)?;
            return Ok(true);
        }
    }
    let Some(i) = items.iter().position(|m| m.id == id) else { return Ok(false) };
    let gone = items.remove(i);
    save_messages(meta_dir, &items)?;
    remember_deleted(meta_dir, id)?;
    for blob in gone.attachments.iter().filter_map(|a| a.blob.as_ref()) {
        if !items.iter().any(|m| m.attachments.iter().any(|a| a.blob.as_ref() == Some(blob))) {
            let _ = fs::remove_file(blob_path(meta_dir, blob));
        }
    }
    Ok(true)
}

pub fn save_attachment_to_path(meta_dir: &Path, msg_id: &str, att_name: &str, dest_path: &Path) -> Result<u64, String> {
    let items = load_messages(meta_dir);
    let msg = items
        .iter()
        .find(|m| m.id == msg_id)
        .ok_or_else(|| format!("Message '{}' not found", msg_id))?;
    let att = msg
        .attachments
        .iter()
        .find(|a| a.name == att_name)
        .ok_or_else(|| format!("Attachment '{}' not found", att_name))?;
    let bytes = attachment_data(meta_dir, att)?;
    crate::enclave::atomic_write(dest_path, &bytes)?;
    Ok(bytes.len() as u64)
}

/// Messages deleted for good, which a sync must not bring back.
fn load_deleted(meta_dir: &Path) -> Vec<String> {
    fs::read_to_string(meta_dir.join("mail_deleted.json"))
        .ok()
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default()
}

fn remember_deleted(meta_dir: &Path, id: &str) -> Result<(), String> {
    let mut ids = load_deleted(meta_dir);
    ids.push(id.to_string());
    let excess = ids.len().saturating_sub(5000);
    let raw = serde_json::to_string(&ids[excess..]).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&meta_dir.join("mail_deleted.json"), raw.as_bytes())
}

type Tls = BufReader<StreamOwned<ClientConnection, TcpStream>>;

fn tcp_connect(host: &str, port: u16) -> Result<TcpStream, String> {
    let limit = std::time::Duration::from_secs(12);
    let addrs = (host, port)
        .to_socket_addrs()
        .map_err(|e| format!("Server '{}' not found: {}", host, e))?;
    let mut last = format!("Server '{}' has no address", host);
    for addr in addrs {
        match TcpStream::connect_timeout(&addr, limit) {
            Ok(tcp) => {
                let _ = tcp.set_read_timeout(Some(limit));
                let _ = tcp.set_write_timeout(Some(limit));
                return Ok(tcp);
            }
            Err(e) => last = format!("Cannot connect to {}:{}: {}", host, port, e),
        }
    }
    Err(last)
}

fn tls_wrap(tcp: TcpStream, host: &str) -> Result<Tls, String> {
    let mut root_store = RootCertStore::empty();
    root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    // The same provider as in ureq; the other one needs a C compiler and NASM.
    #[allow(deprecated)]
    let provider = rustls::crypto::ring::default_provider();
    let config = ClientConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .map_err(|e| e.to_string())?
        .with_root_certificates(root_store)
        .with_no_client_auth();
    let server_name = ServerName::try_from(host.to_string()).map_err(|_| format!("Invalid TLS host '{}'", host))?;
    let conn = ClientConnection::new(Arc::new(config), server_name).map_err(|e| e.to_string())?;
    Ok(BufReader::new(StreamOwned::new(conn, tcp)))
}

// ---------------------------------------------------------------------------
// Messages from a server
// ---------------------------------------------------------------------------

/// What a server's mailbox listing says about a message.
pub struct RemoteMessage {
    pub id: String,
    pub unread: bool,
    pub starred: bool,
}

/// Larger messages are not downloaded completely.
const MAX_MESSAGE: u64 = 25 * 1024 * 1024;

pub fn read_limited(r: impl Read) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    r.take(MAX_MESSAGE).read_to_end(&mut out).map_err(|e| e.to_string())?;
    Ok(out)
}

/// Update the flags of the LISTED messages and FETCH the ones that are new.
/// Returns how many were added.
pub fn merge_remote(
    meta_dir: &Path,
    listed: &[RemoteMessage],
    mut fetch: impl FnMut(&str) -> Result<Vec<u8>, String>,
) -> Result<usize, String> {
    let known: std::collections::HashSet<String> = {
        let _stores = crate::net::store_guard(meta_dir)?;
        load_messages(meta_dir).into_iter().map(|m| m.id).chain(load_deleted(meta_dir)).collect()
    };
    let mut fetched = Vec::new();
    let mut failure = None;
    for m in listed.iter().filter(|m| !known.contains(&m.id)) {
        match fetch(&m.id) {
            Ok(raw) => fetched.push((m, raw)),
            Err(e) => {
                // Keep what arrived before the connection broke.
                failure = Some(e);
                break;
            }
        }
    }

    let _stores = crate::net::store_guard(meta_dir)?;
    let mut msgs = load_messages(meta_dir);
    for m in &mut msgs {
        if let Some(r) = listed.iter().find(|r| r.id == m.id) {
            m.unread = r.unread;
            m.starred = r.starred;
        }
    }
    let mut added = 0;
    for (r, raw) in fetched {
        if msgs.iter().any(|m| m.id == r.id) {
            continue;
        }
        let mut entry = entry_from_mime(meta_dir, &r.id, &raw)?;
        entry.unread = r.unread;
        entry.starred = r.starred;
        msgs.push(entry);
        added += 1;
    }
    msgs.sort_by(|a, b| b.received_at.cmp(&a.received_at));
    save_messages(meta_dir, &msgs)?;
    match failure {
        Some(e) if added == 0 => Err(e),
        _ => Ok(added),
    }
}

/// Convert an RFC 5322 message.  HTML-only messages become text, so nothing
/// in them is ever run or loaded from the network.
fn entry_from_mime(meta_dir: &Path, id: &str, raw: &[u8]) -> Result<MailEntry, String> {
    let msg = MessageParser::default().parse(raw).ok_or("The message cannot be read")?;
    let addresses = |a: Option<&mail_parser::Address>| -> Vec<String> {
        a.into_iter()
            .flat_map(|a| a.iter())
            .filter_map(|a| {
                let addr = a.address()?;
                Some(match a.name() {
                    Some(n) if n != addr => format!("{} <{}>", n, addr),
                    _ => addr.to_string(),
                })
            })
            .collect()
    };
    let mut attachments = Vec::new();
    for part in msg.attachments() {
        let data = part.contents();
        attachments.push(MailAttachment {
            name: safe_file_name(part.attachment_name().unwrap_or("attachment")),
            size_bytes: data.len() as u64,
            content_type: part
                .content_type()
                .map(|t| format!("{}/{}", t.ctype(), t.subtype().unwrap_or("octet-stream")))
                .unwrap_or_else(|| "application/octet-stream".into()),
            enclave_rel: None,
            data_b64: None,
            blob: Some(store_blob(meta_dir, data)?),
        });
    }
    let received = msg
        .date()
        .and_then(|d| DateTime::<Utc>::from_timestamp(d.to_timestamp(), 0))
        .unwrap_or_else(Utc::now);
    Ok(MailEntry {
        id: id.to_string(),
        folder: "Inbox".into(),
        from: addresses(msg.from()).into_iter().next().unwrap_or_else(|| "(unknown sender)".into()),
        to: addresses(msg.to()),
        cc: addresses(msg.cc()),
        subject: msg.subject().filter(|s| !s.trim().is_empty()).unwrap_or("(No subject)").to_string(),
        body: msg.body_text(0).map(|b| b.replace("\r\n", "\n")).unwrap_or_default(),
        unread: true,
        starred: false,
        received_at: received.to_rfc3339(),
        attachments,
        message_id: msg.message_id().unwrap_or("").to_string(),
        in_reply_to: String::new(),
    })
}

/// A name from a message, reduced to a file name.
fn safe_file_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or("");
    let clean: String = base
        .chars()
        .map(|c| if c.is_control() || "<>:\"|?*".contains(c) { '_' } else { c })
        .collect();
    let clean = clean.trim_matches([' ', '.']);
    if clean.is_empty() { "attachment".into() } else { clean.to_string() }
}

// Attachments are files of their own, named after their contents: the list of
// messages is read and sent to the client often.

fn blob_path(meta_dir: &Path, blob: &str) -> PathBuf {
    meta_dir.join("mail-files").join(blob)
}

pub fn store_blob(meta_dir: &Path, data: &[u8]) -> Result<String, String> {
    let name = crate::apps::sha256_hex(data);
    let path = blob_path(meta_dir, &name);
    if !path.is_file() {
        crate::enclave::atomic_write(&path, data)?;
    }
    Ok(name)
}

fn attachment_data(meta_dir: &Path, att: &MailAttachment) -> Result<Vec<u8>, String> {
    match (&att.blob, &att.data_b64) {
        (Some(b), _) => fs::read(blob_path(meta_dir, b)).map_err(|e| format!("'{}' is missing: {}", att.name, e)),
        (None, Some(b64)) => b64_decode(b64),
        (None, None) => Err(format!("'{}' has no contents", att.name)),
    }
}

/// Fetch the newest LIMIT messages of the inbox.
pub fn sync_imap_inbox(meta_dir: &Path, acc: &MailAccount, password: &str, limit: usize) -> Result<usize, String> {
    let tls = tls_wrap(tcp_connect(&acc.imap_host, acc.imap_port)?, &acc.imap_host)?;
    imap_session(tls, meta_dir, acc, password, limit)
}

fn imap_session<S: Read + Write>(
    mut conn: BufReader<S>,
    meta_dir: &Path,
    acc: &MailAccount,
    password: &str,
    limit: usize,
) -> Result<usize, String> {
    if imap_response(&mut conn)?.is_none() {
        return Err("The mail server closed the connection".into());
    }
    imap_cmd(&mut conn, &format!("LOGIN {} {}", imap_quote(&acc.username)?, imap_quote(password)?))?;
    let mut exists = 0usize;
    let mut validity = String::new();
    for (text, _) in imap_cmd(&mut conn, "SELECT INBOX")? {
        let words: Vec<&str> = text.split_whitespace().collect();
        if words.get(2).is_some_and(|w| w.eq_ignore_ascii_case("EXISTS")) {
            exists = words[1].parse().unwrap_or(0);
        }
        if let Some(rest) = text.split("[UIDVALIDITY ").nth(1) {
            validity = rest.split(']').next().unwrap_or("").to_string();
        }
    }
    let mut added = 0;
    if exists > 0 {
        let first = exists.saturating_sub(limit.clamp(1, 200)) + 1;
        // Message numbers change when messages are deleted; UIDs do not.
        let prefix = format!("imap-{}-{}-", acc.id, validity);
        let listed: Vec<RemoteMessage> = imap_cmd(&mut conn, &format!("FETCH {}:{} (UID FLAGS)", first, exists))?
            .iter()
            .filter_map(|(text, _)| {
                let uid = text.split("UID ").nth(1)?.split(|c: char| !c.is_ascii_digit()).next()?;
                Some(RemoteMessage {
                    id: format!("{}{}", prefix, uid),
                    unread: !text.contains("\\Seen"),
                    starred: text.contains("\\Flagged"),
                })
            })
            .collect();
        added = merge_remote(meta_dir, &listed, |id| {
            // PEEK: looking at a message here must not mark it as read there.
            imap_cmd(&mut conn, &format!("UID FETCH {} BODY.PEEK[]<0.{}>", &id[prefix.len()..], MAX_MESSAGE))?
                .into_iter()
                .find_map(|(_, literal)| literal)
                .ok_or_else(|| "The mail server did not send the message".to_string())
        })?;
    }
    let _ = imap_cmd(&mut conn, "LOGOUT");
    Ok(added)
}

/// One response: its text and the literal (counted data) in it, if any.
type ImapResponse = (String, Option<Vec<u8>>);

fn imap_response<S: Read + Write>(conn: &mut BufReader<S>) -> Result<Option<ImapResponse>, String> {
    let mut text = String::new();
    let mut literal = None;
    loop {
        let mut line = Vec::new();
        conn.read_until(b'\n', &mut line).map_err(|e| format!("Mail server: {}", e))?;
        if line.is_empty() {
            return Ok(None);
        }
        let line = String::from_utf8_lossy(&line);
        let line = line.trim_end();
        text.push_str(line);
        // "{123}" at the end of a line: that many bytes follow, then the
        // response goes on.
        let size = line
            .strip_suffix('}')
            .and_then(|l| l.rsplit_once('{'))
            .and_then(|(_, n)| n.parse::<u64>().ok());
        let Some(size) = size else { return Ok(Some((text, literal))) };
        if size > MAX_MESSAGE {
            return Err("The mail server sent too much data".into());
        }
        let mut data = vec![0; size as usize];
        conn.read_exact(&mut data).map_err(|e| format!("Mail server: {}", e))?;
        literal = Some(data);
    }
}

fn imap_cmd<S: Read + Write>(conn: &mut BufReader<S>, cmd: &str) -> Result<Vec<ImapResponse>, String> {
    let send = |c: &mut BufReader<S>| {
        c.get_mut().write_all(format!("A1 {}\r\n", cmd).as_bytes())?;
        c.get_mut().flush()
    };
    send(conn).map_err(|e| format!("Mail server: {}", e))?;
    let mut out = Vec::new();
    while let Some(resp) = imap_response(conn)? {
        match resp.0.strip_prefix("A1 ") {
            Some(status) if status.to_ascii_uppercase().starts_with("OK") => return Ok(out),
            Some(status) => return Err(format!("The mail server answered: {}", status)),
            None => out.push(resp),
        }
    }
    Err("The mail server closed the connection".into())
}

fn imap_quote(s: &str) -> Result<String, String> {
    if s.chars().any(char::is_control) {
        return Err("User name or password contains a control character".into());
    }
    Ok(format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\"")))
}

// ---------------------------------------------------------------------------
// Sending.  Only called after the user confirmed.
// ---------------------------------------------------------------------------

/// The bare address in "Name <address>".
fn bare_address(s: &str) -> Result<&str, String> {
    let addr = match s.rsplit_once('<') {
        Some((_, rest)) => rest.trim_end().strip_suffix('>').unwrap_or(rest),
        None => s,
    }
    .trim();
    let ok = addr.split_once('@').is_some_and(|(u, d)| !u.is_empty() && !d.is_empty() && !d.contains('@'))
        && !addr.chars().any(|c| c.is_whitespace() || "<>,;".contains(c))
        && !s.chars().any(char::is_control);
    if ok { Ok(addr) } else { Err(format!("'{}' is not a mail address", s.trim())) }
}

fn address(s: &str) -> Result<Address<'_>, String> {
    let addr = bare_address(s)?;
    let name = s.split('<').next().unwrap_or("").trim().trim_matches('"');
    Ok(if name.is_empty() || name == addr {
        Address::from(addr)
    } else {
        Address::from((name, addr))
    })
}

/// Build the message to transmit.  FROM is the sender's address.
pub fn build_mime(meta_dir: &Path, from: &str, msg: &MailEntry) -> Result<Vec<u8>, String> {
    if msg.to.is_empty() && msg.cc.is_empty() {
        return Err("The message has no recipients".into());
    }
    fn list(v: &[String]) -> Result<Vec<Address<'_>>, String> {
        v.iter().map(|s| address(s)).collect()
    }
    let from_addr = bare_address(from)?;
    let domain = from_addr.rsplit('@').next().unwrap_or("localhost");
    let mut b = MessageBuilder::new()
        .from(address(from)?)
        .to(Address::new_list(list(&msg.to)?))
        .subject(msg.subject.as_str())
        .date(Utc::now().timestamp())
        // The default would contain the name of this computer.
        .message_id(format!("{:032x}@{}", rand::random::<u128>(), domain))
        .text_body(msg.body.as_str());
    if !msg.cc.is_empty() {
        b = b.cc(Address::new_list(list(&msg.cc)?));
    }
    if !msg.in_reply_to.is_empty() {
        b = b.in_reply_to(msg.in_reply_to.as_str()).references(msg.in_reply_to.as_str());
    }
    for att in &msg.attachments {
        b = b.attachment(att.content_type.as_str(), att.name.as_str(), attachment_data(meta_dir, att)?);
    }
    b.write_to_vec().map_err(|e| e.to_string())
}

/// Submit a message.  Port 465 is encrypted from the start; on any other port
/// the connection must switch to TLS (STARTTLS) before anything is sent.
pub fn send_smtp(meta_dir: &Path, acc: &MailAccount, password: &str, msg: &MailEntry) -> Result<(), String> {
    let mime = build_mime(meta_dir, &acc.email, msg)?;
    let tcp = tcp_connect(&acc.smtp_host, acc.smtp_port)?;
    let mut conn = if acc.smtp_port == 465 {
        let mut conn = tls_wrap(tcp, &acc.smtp_host)?;
        smtp_reply(&mut conn, "220")?;
        conn
    } else {
        let mut plain = BufReader::new(tcp);
        smtp_reply(&mut plain, "220")?;
        smtp_cmd(&mut plain, "EHLO localhost", "250")?;
        smtp_cmd(&mut plain, "STARTTLS", "220")
            .map_err(|e| format!("The server offers no encryption on port {}: {}", acc.smtp_port, e))?;
        tls_wrap(plain.into_inner(), &acc.smtp_host)?
    };
    smtp_submit(&mut conn, acc, password, msg, &mime)
}

fn smtp_submit<S: Read + Write>(
    conn: &mut BufReader<S>,
    acc: &MailAccount,
    password: &str,
    msg: &MailEntry,
    mime: &[u8],
) -> Result<(), String> {
    smtp_cmd(conn, "EHLO localhost", "250")?;
    let secret = b64_encode(format!("\0{}\0{}", acc.username, password).as_bytes());
    smtp_cmd(conn, &format!("AUTH PLAIN {}", secret), "235").map_err(|e| format!("Sign-in failed. {}", e))?;
    smtp_cmd(conn, &format!("MAIL FROM:<{}>", bare_address(&acc.email)?), "250")?;
    for rcpt in msg.to.iter().chain(&msg.cc) {
        smtp_cmd(conn, &format!("RCPT TO:<{}>", bare_address(rcpt)?), "25")?;
    }
    smtp_cmd(conn, "DATA", "354")?;
    // A line that starts with a dot gets another one (RFC 5321, 4.5.2).
    let mut data = Vec::with_capacity(mime.len() + 64);
    for line in mime.split_inclusive(|&b| b == b'\n') {
        if line.starts_with(b".") {
            data.push(b'.');
        }
        data.extend_from_slice(line);
    }
    if !data.ends_with(b"\r\n") {
        data.extend_from_slice(b"\r\n");
    }
    data.extend_from_slice(b".");
    conn.get_mut().write_all(&data).map_err(|e| format!("Mail server: {}", e))?;
    smtp_cmd(conn, "", "250")?;
    let _ = smtp_cmd(conn, "QUIT", "221");
    Ok(())
}

fn smtp_cmd<S: Read + Write>(conn: &mut BufReader<S>, cmd: &str, expect: &str) -> Result<(), String> {
    let w = conn.get_mut();
    w.write_all(format!("{}\r\n", cmd).as_bytes())
        .and_then(|()| w.flush())
        .map_err(|e| format!("Mail server: {}", e))?;
    smtp_reply(conn, expect)
}

fn smtp_reply<S: Read + Write>(conn: &mut BufReader<S>, expect: &str) -> Result<(), String> {
    loop {
        let mut line = String::new();
        if conn.read_line(&mut line).map_err(|e| format!("Mail server: {}", e))? == 0 {
            return Err("The mail server closed the connection".into());
        }
        if !line.starts_with(expect) {
            return Err(format!("The mail server answered: {}", line.trim()));
        }
        // "250-" continues, "250 " ends the reply.
        if line.as_bytes().get(3) != Some(&b'-') {
            return Ok(());
        }
    }
}

pub fn b64_encode(input: &[u8]) -> String {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((input.len() + 2) / 3 * 4);
    for ch in input.chunks(3) {
        let b0 = ch[0] as u32;
        let b1 = if ch.len() > 1 { ch[1] as u32 } else { 0 };
        let b2 = if ch.len() > 2 { ch[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        out.push(if ch.len() > 1 { T[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if ch.len() > 2 { T[(n & 63) as usize] as char } else { '=' });
    }
    out
}

pub fn b64_decode(input: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    let mut vals = Vec::with_capacity(4);
    for b in input.bytes() {
        if b.is_ascii_whitespace() || b == b'=' {
            continue;
        }
        let v = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return Err("Invalid base64 character".into()),
        };
        vals.push(v);
        if vals.len() == 4 {
            out.push((vals[0] << 2) | (vals[1] >> 4));
            out.push((vals[1] << 4) | (vals[2] >> 2));
            out.push((vals[2] << 6) | vals[3]);
            vals.clear();
        }
    }
    if vals.len() == 2 {
        out.push((vals[0] << 2) | (vals[1] >> 4));
    } else if vals.len() == 3 {
        out.push((vals[0] << 2) | (vals[1] >> 4));
        out.push((vals[1] << 4) | (vals[2] >> 2));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn draft(dir: &Path, to: &str, subject: &str, body: &str) -> MailEntry {
        let att = MailAttachment {
            name: "tides.csv".into(),
            size_bytes: 16,
            content_type: "text/csv".into(),
            enclave_rel: None,
            data_b64: None,
            blob: Some(store_blob(dir, b"time,m\n06:12,2.4").unwrap()),
        };
        let input = DraftInput {
            to: vec![to.into()],
            subject: subject.into(),
            body: body.into(),
            ..Default::default()
        };
        save_draft(dir, input, vec![att]).unwrap()
    }

    fn account() -> MailAccount {
        MailAccount {
            id: "a".into(),
            label: "Test".into(),
            email: "ada@example.org".into(),
            imap_host: String::new(),
            imap_port: 993,
            smtp_host: String::new(),
            smtp_port: 465,
            username: "ada".into(),
            keyring_key: String::new(),
        }
    }

    /// A server that answers from a script and records what it was sent.
    struct Script {
        answers: std::io::Cursor<Vec<u8>>,
        sent: Vec<u8>,
    }
    impl Script {
        fn new(answers: &str) -> BufReader<Script> {
            BufReader::new(Script { answers: std::io::Cursor::new(answers.as_bytes().to_vec()), sent: vec![] })
        }
    }
    impl Read for Script {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            self.answers.read(buf)
        }
    }
    impl Write for Script {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.sent.extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn test_search_flags_and_attachments() {
        let dir = tempdir().unwrap();
        let d = draft(dir.path(), "marit@example.org", "Tide tables for December", "High water at 06:12");
        set_flags(dir.path(), &d.id, Some(true), Some(true)).unwrap();
        assert_eq!(search_messages(dir.path(), None, "subject:tide is:starred has:attachment").len(), 1);
        assert_eq!(search_messages(dir.path(), None, "subject:tide from:nobody").len(), 0);

        let saved = dir.path().join("tides_out.csv");
        save_attachment_to_path(dir.path(), &d.id, "tides.csv", &saved).unwrap();
        assert!(fs::read_to_string(&saved).unwrap().contains("06:12"));

        // Into the trash first, then for good, together with its files.
        let blob = blob_path(dir.path(), d.attachments[0].blob.as_ref().unwrap());
        assert!(delete_message(dir.path(), &d.id).unwrap() && blob.exists());
        assert!(delete_message(dir.path(), &d.id).unwrap() && !blob.exists());
        assert_eq!(load_deleted(dir.path()), [d.id]);
    }

    #[test]
    fn test_saving_a_draft_again_replaces_it() {
        let dir = tempdir().unwrap();
        let d = draft(dir.path(), "bob@example.org", "One", "x");
        let again = DraftInput { id: d.id.clone(), subject: "Two".into(), ..Default::default() };
        assert_eq!(save_draft(dir.path(), again, vec![]).unwrap().id, d.id);
        let drafts = search_messages(dir.path(), Some("Drafts"), "");
        assert_eq!((drafts.len(), drafts[0].subject.as_str()), (1, "Two"));
    }

    #[test]
    fn test_imap_session_reads_messages_flags_and_literals() {
        let dir = tempdir().unwrap();
        let body = "From: =?utf-8?Q?J=C3=B8rgen?= <jorgen@example.org>\r\nTo: ada@example.org, Bob <bob@example.org>\r\nSubject: =?utf-8?B?VGlkZSDinJM=?=\r\nDate: Mon, 28 Dec 2026 10:00:00 +0100\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/html\r\n\r\n<p>High <b>water</b></p><script>evil()</script>\r\n--b\r\nContent-Type: text/csv\r\nContent-Disposition: attachment; filename=\"../../x.csv\"\r\n\r\na,b\r\n--b--\r\n";
        let mut conn = Script::new(&format!(
            "* OK ready\r\nA1 OK in\r\n* 7 EXISTS\r\n* OK [UIDVALIDITY 99] ok\r\nA1 OK selected\r\n\
             * 7 FETCH (UID 1204 FLAGS (\\Flagged))\r\nA1 OK\r\n\
             * 7 FETCH (UID 1204 BODY[]<0> {{{}}}\r\n{})\r\nA1 OK\r\n* BYE\r\nA1 OK\r\n",
            body.len(),
            body
        ));
        let greeting = std::mem::replace(&mut conn, Script::new(""));
        assert_eq!(imap_session(greeting, dir.path(), &account(), "s\"e\\cret", 20).unwrap(), 1);
        let all = search_messages(dir.path(), Some("Inbox"), "subject:tide");
        let m = &all[0];
        assert_eq!(m.id, "imap-a-99-1204");
        assert_eq!(m.from, "J\u{f8}rgen <jorgen@example.org>");
        assert_eq!(m.to, ["ada@example.org", "Bob <bob@example.org>"]);
        assert_eq!(m.subject, "Tide \u{2713}");
        assert_eq!(m.received_at, "2026-12-28T09:00:00+00:00");
        assert!(m.body.contains("High water") && !m.body.contains("evil"), "{}", m.body);
        assert!(m.unread && m.starred);
        assert_eq!(m.attachments[0].name, "x.csv");
    }

    #[test]
    fn test_imap_refused_login_is_reported() {
        let dir = tempdir().unwrap();
        let err = imap_session(Script::new("* OK\r\nA1 NO [AUTHENTICATIONFAILED] no\r\n"), dir.path(), &account(), "x", 5).unwrap_err();
        assert!(err.contains("AUTHENTICATIONFAILED"));
        assert!(imap_quote("a\r\nA2 LOGOUT").is_err());
    }

    #[test]
    fn test_smtp_message_is_complete_and_dot_stuffed() {
        let dir = tempdir().unwrap();
        let mut msg = draft(dir.path(), "Marit <marit@example.org>", "Getij \u{2713}", "one\r\n.two\r\n");
        msg.cc = vec!["bob@example.org".into()];
        msg.in_reply_to = "k1@example.org".into();
        let mime = build_mime(dir.path(), "ada@example.org", &msg).unwrap();
        let mut conn = Script::new("250-x\r\n250 ok\r\n235 ok\r\n250 ok\r\n250 ok\r\n250 ok\r\n354 go\r\n250 queued\r\n221 bye\r\n");
        smtp_submit(&mut conn, &account(), "pw", &msg, &mime).unwrap();
        let sent = String::from_utf8(conn.get_ref().sent.clone()).unwrap();
        assert!(sent.contains("RCPT TO:<marit@example.org>\r\nRCPT TO:<bob@example.org>\r\n"));
        assert!(sent.contains("\r\n..two\r\n"), "{}", sent);
        assert!(sent.contains("In-Reply-To: <k1@example.org>"));
        assert!(sent.contains("\r\n.\r\nQUIT"));
        // What arrives is what was written.
        let back = entry_from_mime(dir.path(), "x", &mime).unwrap();
        assert_eq!((back.subject.as_str(), back.cc.len(), back.attachments.len()), ("Getij \u{2713}", 1, 1));
        assert_eq!(attachment_data(dir.path(), &back.attachments[0]).unwrap(), b"time,m\n06:12,2.4");
    }

    #[test]
    fn test_bad_recipients_are_refused() {
        for bad in ["", "bob", "a b@c.d", "a@b\r\nRCPT TO:<x@y.z>", "a@b,c@d"] {
            assert!(bare_address(bad).is_err(), "{:?}", bad);
        }
        assert_eq!(bare_address("Bob <bob@example.org>").unwrap(), "bob@example.org");
    }
}
