//! Calendar store and iCalendar (RFC 5545) import.
//!
//! Times are kept as `2026-12-28T09:00:00Z` (an instant),
//! `2026-12-28T09:00:00` (local time) or `2026-12-28` (all day).

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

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

pub fn load_events(meta_dir: &Path) -> Vec<CalendarEvent> {
    fs::read_to_string(meta_dir.join("calendar.json"))
        .ok()
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default()
}

pub fn save_events(meta_dir: &Path, events: &[CalendarEvent]) -> Result<(), String> {
    let raw = serde_json::to_string_pretty(events).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(&meta_dir.join("calendar.json"), raw.as_bytes())
}

/// Bring a time from a provider, a file or the user into the form above.
pub fn normalize_time(s: &str) -> String {
    let s = s.trim();
    // Basic format, as in iCalendar: 20261228T090000Z.
    let compact = |s: &str| -> Option<String> {
        let (date, time) = s.split_once('T').unwrap_or((s, ""));
        if date.len() != 8 || !date.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let day = format!("{}-{}-{}", &date[..4], &date[4..6], &date[6..8]);
        let (clock, zone) = match time.strip_suffix('Z') {
            Some(t) => (t, "Z"),
            None => (time, ""),
        };
        if clock.is_empty() {
            return Some(day);
        }
        if clock.len() < 4 || !clock.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let sec = clock.get(4..6).unwrap_or("00");
        Some(format!("{}T{}:{}:{}{}", day, &clock[..2], &clock[2..4], sec, zone))
    };
    if let Some(t) = compact(s) {
        return t;
    }
    // With an offset: the same instant in UTC, so that texts sort by time.
    if let Ok(t) = DateTime::parse_from_rfc3339(s) {
        return t.with_timezone(&Utc).format("%Y-%m-%dT%H:%M:%SZ").to_string();
    }
    s.to_string()
}

fn valid_time(s: &str) -> bool {
    chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d").is_ok()
        || chrono::NaiveDateTime::parse_from_str(s.trim_end_matches('Z'), "%Y-%m-%dT%H:%M:%S").is_ok()
}

pub fn create_event(
    meta_dir: &Path,
    title: &str,
    start: &str,
    end: &str,
    location: &str,
    notes: &str,
) -> Result<CalendarEvent, String> {
    let title = title.trim();
    if title.is_empty() {
        return Err("An event needs a title".into());
    }
    let start_iso = normalize_time(start);
    let end_iso = if end.trim().is_empty() { start_iso.clone() } else { normalize_time(end) };
    for t in [&start_iso, &end_iso] {
        if !valid_time(t) {
            return Err(format!("'{}' is not a date or time", t));
        }
    }
    if end_iso < start_iso {
        return Err("The event ends before it starts".into());
    }
    let mut events = load_events(meta_dir);
    let ev = CalendarEvent {
        id: format!("ev-{}", Utc::now().timestamp_nanos_opt().unwrap_or(0)),
        title: title.to_string(),
        start_iso,
        end_iso,
        location: location.to_string(),
        notes: notes.to_string(),
        organizer: String::new(),
    };
    events.push(ev.clone());
    events.sort_by(|a, b| a.start_iso.cmp(&b.start_iso));
    save_events(meta_dir, &events)?;
    Ok(ev)
}

pub fn delete_event(meta_dir: &Path, id: &str) -> Result<bool, String> {
    let mut events = load_events(meta_dir);
    let before = events.len();
    events.retain(|e| e.id != id);
    save_events(meta_dir, &events)?;
    Ok(events.len() < before)
}

/// Import the VEVENTs of an iCalendar file.  Importing a file again updates
/// its events.  Returns how many events there were, and how many of them
/// repeat: only the first occurrence of those is stored.
pub fn import_ics(meta_dir: &Path, text: &str) -> Result<(usize, usize), String> {
    if !text.contains("BEGIN:VCALENDAR") {
        return Err("This is not an iCalendar (.ics) file".into());
    }
    // Long lines are folded: a line that starts with a blank continues the
    // one before it.
    let mut lines: Vec<String> = Vec::new();
    for raw in text.lines() {
        match (raw.strip_prefix([' ', '\t']), lines.last_mut()) {
            (Some(rest), Some(last)) => last.push_str(rest),
            _ => lines.push(raw.trim_end().to_string()),
        }
    }
    let unescape = |v: &str| {
        let mut out = String::with_capacity(v.len());
        let mut chars = v.chars();
        while let Some(c) = chars.next() {
            match c {
                '\\' => match chars.next() {
                    Some('n' | 'N') => out.push('\n'),
                    Some(other) => out.push(other),
                    None => {}
                },
                _ => out.push(c),
            }
        }
        out.trim().to_string()
    };

    let mut events = load_events(meta_dir);
    let mut current: Option<CalendarEvent> = None;
    // Components inside an event, such as VALARM, have a DESCRIPTION too.
    let mut nested = 0usize;
    let (mut imported, mut recurring) = (0, 0);
    for line in &lines {
        let Some((head, value)) = line.split_once(':') else { continue };
        let name = head.split(';').next().unwrap_or("").to_ascii_uppercase();
        match (name.as_str(), value.trim(), current.as_mut()) {
            ("BEGIN", "VEVENT", None) => {
                current = Some(CalendarEvent {
                    id: String::new(),
                    title: "Event".into(),
                    start_iso: String::new(),
                    end_iso: String::new(),
                    location: String::new(),
                    notes: String::new(),
                    organizer: String::new(),
                })
            }
            ("BEGIN", _, Some(_)) => nested += 1,
            ("END", "VEVENT", Some(_)) => {
                let mut ev = current.take().unwrap();
                if ev.end_iso.is_empty() {
                    ev.end_iso = ev.start_iso.clone();
                }
                if ev.id.is_empty() {
                    ev.id = format!("ics-{}-{}", ev.start_iso, ev.title);
                }
                if valid_time(&ev.start_iso) {
                    events.retain(|e| e.id != ev.id);
                    events.push(ev);
                    imported += 1;
                }
            }
            ("END", _, Some(_)) => nested = nested.saturating_sub(1),
            (_, _, Some(ev)) if nested == 0 => match name.as_str() {
                "UID" => ev.id = format!("ics-{}", value.trim()),
                "SUMMARY" => ev.title = unescape(value),
                "LOCATION" => ev.location = unescape(value),
                "DESCRIPTION" => ev.notes = unescape(value),
                "DTSTART" => ev.start_iso = normalize_time(value),
                "DTEND" => ev.end_iso = normalize_time(value),
                "ORGANIZER" => ev.organizer = value.trim_start_matches("mailto:").trim_start_matches("MAILTO:").to_string(),
                "RRULE" => recurring += 1,
                _ => {}
            },
            _ => {}
        }
    }
    events.sort_by(|a, b| a.start_iso.cmp(&b.start_iso));
    save_events(meta_dir, &events)?;
    Ok((imported, recurring))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_times_are_normalized() {
        for (given, want) in [
            ("20261228T090000Z", "2026-12-28T09:00:00Z"),
            ("20261228T0900", "2026-12-28T09:00:00"),
            ("20261228", "2026-12-28"),
            ("2026-12-28T10:00:00+01:00", "2026-12-28T09:00:00Z"),
            ("2026-12-28", "2026-12-28"),
        ] {
            assert_eq!(normalize_time(given), want);
        }
    }

    #[test]
    fn test_ics_import_unfolds_unescapes_and_updates() {
        let dir = tempdir().unwrap();
        let ics = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:42@example.org\r\nSUMMARY:Design\\, then a long\r\n  review\r\nDTSTART;TZID=Europe/Amsterdam:20261228T090000\r\nDTEND:20261228T100000\r\nLOCATION:Room A\r\nRRULE:FREQ=WEEKLY\r\nBEGIN:VALARM\r\nDESCRIPTION:Reminder\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
        assert_eq!(import_ics(dir.path(), ics).unwrap(), (1, 1));
        assert_eq!(import_ics(dir.path(), &ics.replace("Room A", "Room B")).unwrap(), (1, 1));
        let evs = load_events(dir.path());
        assert_eq!(evs.len(), 1);
        assert_eq!(evs[0].title, "Design, then a long review");
        assert_eq!(evs[0].start_iso, "2026-12-28T09:00:00");
        assert_eq!((evs[0].location.as_str(), evs[0].notes.as_str()), ("Room B", ""));
        assert!(import_ics(dir.path(), "hello").is_err());
    }

    #[test]
    fn test_events_are_checked_before_they_are_stored() {
        let dir = tempdir().unwrap();
        assert!(create_event(dir.path(), "x", "tomorrow", "", "", "").is_err());
        assert!(create_event(dir.path(), "", "2026-12-28", "", "", "").is_err());
        assert!(create_event(dir.path(), "x", "2026-12-28", "2026-12-27", "", "").is_err());
        let ev = create_event(dir.path(), "x", "2026-12-28", "", "", "").unwrap();
        assert!(delete_event(dir.path(), &ev.id).unwrap());
        assert!(load_events(dir.path()).is_empty());
    }
}
