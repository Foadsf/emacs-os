use rusqlite::{params, Connection};
use serde::Serialize;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use zip::ZipArchive;

const MAX_XML_PART_BYTES: u64 = 8 * 1024 * 1024;
const MAX_TEXT_INDEX_BYTES: usize = 512 * 1024;

#[derive(Debug, Clone, Serialize)]
pub struct SearchHit {
    pub rel_path: String,
    pub name: String,
    pub ext: String,
    pub snippet: String,
    pub rank: f64,
    pub modified: String,
}

pub struct SearchIndex {
    conn: Connection,
}

impl SearchIndex {
    pub fn open(db_path: &Path) -> Result<Self, String> {
        if let Some(p) = db_path.parent() {
            fs::create_dir_all(p).map_err(|e| e.to_string())?;
        }
        let conn = Connection::open(db_path).map_err(|e| e.to_string())?;
        conn.execute_batch(
            "CREATE VIRTUAL TABLE IF NOT EXISTS files_fts USING fts5(
                rel_path UNINDEXED,
                name,
                ext UNINDEXED,
                body,
                modified UNINDEXED,
                tokenize='unicode61'
            );",
        )
        .map_err(|e| e.to_string())?;
        Ok(Self { conn })
    }

    pub fn rebuild(&self, files_root: &Path) -> Result<usize, String> {
        self.conn
            .execute("DELETE FROM files_fts", [])
            .map_err(|e| e.to_string())?;
        self.refresh(files_root)
    }

    /// Bring the index up to date with the files.  Return how many were read.
    pub fn refresh(&self, files_root: &Path) -> Result<usize, String> {
        let mut known: HashMap<String, String> = {
            let mut stmt = self.conn.prepare("SELECT rel_path, modified FROM files_fts").map_err(|e| e.to_string())?;
            let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).map_err(|e| e.to_string())?;
            rows.collect::<Result<_, _>>().map_err(|e| e.to_string())?
        };
        let mut count = 0usize;
        let tx = self.conn.unchecked_transaction().map_err(|e| e.to_string())?;
        self.walk_and_index(files_root, files_root, &mut known, &mut count)?;
        // What is left was not found any more.
        for rel in known.keys() {
            self.forget(rel)?;
        }
        tx.commit().map_err(|e| e.to_string())?;
        Ok(count)
    }

    fn forget(&self, rel: &str) -> Result<(), String> {
        self.conn
            .execute("DELETE FROM files_fts WHERE rel_path = ?1", params![rel])
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    fn walk_and_index(
        &self,
        base: &Path,
        dir: &Path,
        known: &mut HashMap<String, String>,
        count: &mut usize,
    ) -> Result<(), String> {
        if !dir.is_dir() {
            return Ok(());
        }
        for entry in fs::read_dir(dir).map_err(|e| e.to_string())? {
            let entry = entry.map_err(|e| e.to_string())?;
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with('.') {
                continue;
            }
            let path = entry.path();
            if path.is_dir() {
                self.walk_and_index(base, &path, known, count)?;
            } else if path.is_file() {
                let rel = path
                    .strip_prefix(base)
                    .unwrap_or(&path)
                    .to_string_lossy()
                    .replace('\\', "/");
                let ext = path
                    .extension()
                    .and_then(|e| e.to_str())
                    .unwrap_or("")
                    .to_lowercase();
                let modified = entry
                    .metadata()
                    .ok()
                    .and_then(|m| m.modified().ok())
                    .map(|t| chrono::DateTime::<chrono::Utc>::from(t).to_rfc3339())
                    .unwrap_or_default();
                match known.remove(&rel) {
                    Some(m) if m == modified => continue,
                    Some(_) => self.forget(&rel)?,
                    None => {}
                }
                let body = extract_text_for_preview(&path, &ext);
                self.conn
                    .execute(
                        "INSERT INTO files_fts (rel_path, name, ext, body, modified) VALUES (?1, ?2, ?3, ?4, ?5)",
                        params![rel, name, ext, body, modified],
                    )
                    .map_err(|e| e.to_string())?;
                *count += 1;
            }
        }
        Ok(())
    }

    pub fn query(&self, raw_query: &str, limit: usize) -> Result<Vec<SearchHit>, String> {
        let mut ext_filter: Option<String> = None;
        let mut after_filter: Option<String> = None;
        let mut terms: Vec<String> = Vec::new();

        for part in raw_query.split_whitespace() {
            if let Some(ext) = part.strip_prefix("ext:") {
                ext_filter = Some(ext.trim_start_matches('.').to_lowercase());
            } else if let Some(after) = part.strip_prefix("after:") {
                after_filter = Some(after.to_string());
            } else {
                let clean: String = part
                    .chars()
                    .filter(|c| c.is_alphanumeric() || *c == '_' || *c == '-')
                    .collect();
                if !clean.is_empty() {
                    // Quoted: a hyphen is an operator otherwise.
                    terms.push(format!("\"{}\"*", clean));
                }
            }
        }

        if terms.is_empty() {
            return Ok(vec![]);
        }
        let fts_expr = terms.join(" ");
        let mut stmt = self
            .conn
            .prepare(
                "SELECT rel_path, name, ext, snippet(files_fts, 3, '[', ']', '...', 12), bm25(files_fts), modified
                 FROM files_fts
                 WHERE files_fts MATCH ?1
                 ORDER BY bm25(files_fts)
                 LIMIT ?2",
            )
            .map_err(|e| e.to_string())?;

        let rows = stmt
            .query_map(params![fts_expr, (limit.max(1).min(200)) as i64], |r| {
                Ok(SearchHit {
                    rel_path: r.get(0)?,
                    name: r.get(1)?,
                    ext: r.get(2)?,
                    snippet: r.get(3)?,
                    rank: r.get(4)?,
                    modified: r.get(5)?,
                })
            })
            .map_err(|e| e.to_string())?;

        let mut hits = Vec::new();
        for row in rows {
            let hit = row.map_err(|e| e.to_string())?;
            if let Some(ref ext) = ext_filter {
                if &hit.ext != ext {
                    continue;
                }
            }
            if let Some(ref after) = after_filter {
                if hit.modified.as_str() < after.as_str() {
                    continue;
                }
            }
            hits.push(hit);
        }
        Ok(hits)
    }
}

pub fn extract_text_for_preview(path: &Path, ext: &str) -> String {
    match ext {
        "docx" | "xlsx" | "pptx" => extract_ooxml_text(path).unwrap_or_default(),
        "txt" | "md" | "org" | "el" | "rs" | "c" | "h" | "py" | "js" | "ts" | "json" | "toml"
        | "yaml" | "yml" | "csv" | "tsv" | "dat" | "ini" | "cfg" | "sh" | "ps1" | "html"
        | "xml" | "css" | "tex" | "log" | "tjp" => read_bounded_utf8(path),
        _ => {
            // Heuristic: if first 4 KB has no NUL bytes, treat as plain text.
            if let Ok(mut f) = File::open(path) {
                let mut probe = [0u8; 4096];
                if let Ok(n) = f.read(&mut probe) {
                    if !probe[..n].contains(&0) {
                        return read_bounded_utf8(path);
                    }
                }
            }
            format!("[Binary {} file]", if ext.is_empty() { "data" } else { ext })
        }
    }
}

fn read_bounded_utf8(path: &Path) -> String {
    let Ok(mut f) = File::open(path) else {
        return String::new();
    };
    let mut buf = vec![0u8; MAX_TEXT_INDEX_BYTES];
    let n = f.read(&mut buf).unwrap_or(0);
    buf.truncate(n);
    String::from_utf8_lossy(&buf).to_string()
}

fn extract_ooxml_text(path: &Path) -> Result<String, String> {
    let f = File::open(path).map_err(|e| e.to_string())?;
    let mut arch = ZipArchive::new(f).map_err(|e| e.to_string())?;
    let mut out = String::new();
    for i in 0..arch.len().min(500) {
        let mut entry = arch.by_index(i).map_err(|e| e.to_string())?;
        let name = entry.name().to_string();
        if !name.ends_with(".xml") || entry.size() > MAX_XML_PART_BYTES {
            continue;
        }
        if !(name.starts_with("word/document")
            || name.starts_with("xl/sharedStrings")
            || name.starts_with("ppt/slides/slide"))
        {
            continue;
        }
        let mut raw = String::new();
        let _ = entry.read_to_string(&mut raw);
        out.push_str(&strip_xml_tags(&raw));
        out.push('\n');
        if out.len() >= MAX_TEXT_INDEX_BYTES {
            let mut end = MAX_TEXT_INDEX_BYTES;
            while !out.is_char_boundary(end) {
                end -= 1;
            }
            out.truncate(end);
            break;
        }
    }
    Ok(out)
}

fn strip_xml_tags(xml: &str) -> String {
    let mut out = String::with_capacity(xml.len() / 2);
    let mut in_tag = false;
    for ch in xml.chars() {
        match ch {
            '<' => {
                in_tag = true;
                if !out.ends_with(' ') && !out.is_empty() {
                    out.push(' ');
                }
            }
            '>' => in_tag = false,
            _ if !in_tag => out.push(ch),
            _ => {}
        }
    }
    out
}

#[derive(Debug, Clone, Serialize)]
pub struct FindEntry {
    pub rel_path: String,
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: String,
    pub ext: String,
}

/// Fast DNR / `fd`-style recursive file finder supporting:
/// - glob/substring tokens (`*.pdf`, `report`)
/// - exclusions (`-old*`, `-tmp`)
/// - `size:+2M` / `size:-500K`
/// - `newer:7d` / `older:30d`
/// - `type:folder` / `type:dir` / `type:file`
/// - `ext:pdf`
pub fn find_files(files_root: &Path, raw_query: &str, limit: usize) -> Result<Vec<FindEntry>, String> {
    let mut includes: Vec<String> = Vec::new();
    let mut excludes: Vec<String> = Vec::new();
    let mut min_size: Option<u64> = None;
    let mut max_size: Option<u64> = None;
    let mut newer_days: Option<i64> = None;
    let mut older_days: Option<i64> = None;
    let mut type_filter: Option<&str> = None;
    let mut ext_filter: Option<String> = None;

    for tok in raw_query.split_whitespace() {
        let low = tok.to_ascii_lowercase();
        if let Some(v) = low.strip_prefix("size:+") {
            min_size = parse_size_bytes(v);
        } else if let Some(v) = low.strip_prefix("size:-") {
            max_size = parse_size_bytes(v);
        } else if let Some(v) = low.strip_prefix("newer:") {
            newer_days = v.trim_end_matches('d').parse::<i64>().ok();
        } else if let Some(v) = low.strip_prefix("older:") {
            older_days = v.trim_end_matches('d').parse::<i64>().ok();
        } else if let Some(v) = low.strip_prefix("type:") {
            type_filter = match v {
                "folder" | "dir" | "d" => Some("dir"),
                "file" | "f" => Some("file"),
                _ => None,
            };
        } else if let Some(v) = low.strip_prefix("ext:") {
            ext_filter = Some(v.trim_start_matches('.').to_string());
        } else if let Some(v) = low.strip_prefix('-') {
            if !v.is_empty() {
                excludes.push(v.to_string());
            }
        } else {
            includes.push(low);
        }
    }

    let now = chrono::Utc::now();
    let mut results = Vec::new();
    walk_find(
        files_root,
        files_root,
        &includes,
        &excludes,
        min_size,
        max_size,
        newer_days,
        older_days,
        type_filter,
        ext_filter.as_deref(),
        now,
        limit.clamp(1, 500),
        &mut results,
    )?;
    Ok(results)
}

#[allow(clippy::too_many_arguments)]
fn walk_find(
    base: &Path,
    dir: &Path,
    includes: &[String],
    excludes: &[String],
    min_size: Option<u64>,
    max_size: Option<u64>,
    newer_days: Option<i64>,
    older_days: Option<i64>,
    type_filter: Option<&str>,
    ext_filter: Option<&str>,
    now: chrono::DateTime<chrono::Utc>,
    limit: usize,
    out: &mut Vec<FindEntry>,
) -> Result<(), String> {
    if out.len() >= limit || !dir.is_dir() {
        return Ok(());
    }
    for entry in fs::read_dir(dir).map_err(|e| e.to_string())? {
        if out.len() >= limit {
            break;
        }
        let Ok(entry) = entry else { continue };
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        let path = entry.path();
        let is_dir = path.is_dir();
        let rel = path
            .strip_prefix(base)
            .unwrap_or(&path)
            .to_string_lossy()
            .replace('\\', "/");
        let name_low = name.to_ascii_lowercase();
        let rel_low = rel.to_ascii_lowercase();

        if excludes.iter().any(|ex| glob_or_contains(ex, &name_low) || glob_or_contains(ex, &rel_low)) {
            continue;
        }

        let meta = entry.metadata().ok();
        let size = if is_dir { 0 } else { meta.as_ref().map(|m| m.len()).unwrap_or(0) };
        let mod_dt = meta
            .as_ref()
            .and_then(|m| m.modified().ok())
            .map(chrono::DateTime::<chrono::Utc>::from);
        let modified = mod_dt.map(|d| d.to_rfc3339()).unwrap_or_default();
        let ext = path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();

        let mut matched = true;
        if let Some(tf) = type_filter {
            if (tf == "dir" && !is_dir) || (tf == "file" && is_dir) {
                matched = false;
            }
        }
        if matched {
            if let Some(ef) = ext_filter {
                if is_dir || ext != ef {
                    matched = false;
                }
            }
        }
        if matched {
            if let Some(ms) = min_size {
                if is_dir || size < ms {
                    matched = false;
                }
            }
        }
        if matched {
            if let Some(ms) = max_size {
                if is_dir || size > ms {
                    matched = false;
                }
            }
        }
        if matched {
            if let Some(nd) = newer_days {
                if let Some(dt) = mod_dt {
                    if (now - dt).num_days() > nd {
                        matched = false;
                    }
                }
            }
        }
        if matched {
            if let Some(od) = older_days {
                if let Some(dt) = mod_dt {
                    if (now - dt).num_days() < od {
                        matched = false;
                    }
                }
            }
        }
        if matched && !includes.is_empty() {
            matched = includes
                .iter()
                .all(|inc| glob_or_contains(inc, &name_low) || glob_or_contains(inc, &rel_low));
        }

        if matched {
            out.push(FindEntry {
                rel_path: rel,
                name,
                is_dir,
                size,
                modified,
                ext,
            });
        }

        if is_dir {
            walk_find(
                base,
                &path,
                includes,
                excludes,
                min_size,
                max_size,
                newer_days,
                older_days,
                type_filter,
                ext_filter,
                now,
                limit,
                out,
            )?;
        }
    }
    Ok(())
}

fn parse_size_bytes(s: &str) -> Option<u64> {
    let s = s.trim().to_ascii_lowercase();
    let (num, mult) = if let Some(n) = s.strip_suffix("gb").or_else(|| s.strip_suffix('g')) {
        (n, 1024 * 1024 * 1024u64)
    } else if let Some(n) = s.strip_suffix("mb").or_else(|| s.strip_suffix('m')) {
        (n, 1024 * 1024u64)
    } else if let Some(n) = s.strip_suffix("kb").or_else(|| s.strip_suffix('k')) {
        (n, 1024u64)
    } else {
        (s.trim_end_matches('b'), 1u64)
    };
    num.parse::<f64>().ok().map(|v| (v * mult as f64) as u64)
}

fn glob_or_contains(pat: &str, text: &str) -> bool {
    if !pat.contains('*') && !pat.contains('?') {
        return text.contains(pat);
    }
    let p: Vec<char> = pat.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star, mut match_i) = (None, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star = Some(pi);
            match_i = ti;
            pi += 1;
        } else if let Some(st) = star {
            pi = st + 1;
            match_i += 1;
            ti = match_i;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn index_follows_changes_of_the_files() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("files");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("a.txt"), "alpha twenty-one").unwrap();
        let idx = SearchIndex::open(&tmp.path().join("search.db")).unwrap();
        assert_eq!(idx.refresh(&root).unwrap(), 1);
        assert_eq!(idx.refresh(&root).unwrap(), 0);
        assert_eq!(idx.query("twenty-one", 5).unwrap().len(), 1);
        fs::write(root.join("b.txt"), "alpha").unwrap();
        fs::remove_file(root.join("a.txt")).unwrap();
        assert_eq!(idx.refresh(&root).unwrap(), 1);
        let hits = idx.query("alpha", 5).unwrap();
        assert_eq!(hits.iter().map(|h| h.rel_path.as_str()).collect::<Vec<_>>(), ["b.txt"]);
    }
    use tempfile::tempdir;

    #[test]
    fn test_fts5_search_and_filters() {
        let dir = tempdir().unwrap();
        let files = dir.path().join("files");
        fs::create_dir_all(&files).unwrap();
        fs::write(
            files.join("roadmap.org"),
            "Portable Emacs OS architecture with SQLite FTS5 indexing and tiling workspaces.",
        )
        .unwrap();
        fs::write(files.join("notes.txt"), "Shopping list: coffee beans and oat milk.").unwrap();

        let idx = SearchIndex::open(&dir.path().join("search.db")).unwrap();
        let n = idx.rebuild(&files).unwrap();
        assert_eq!(n, 2);

        let hits = idx.query("SQLite ext:org", 10).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].name, "roadmap.org");

        let miss = idx.query("SQLite ext:txt", 10).unwrap();
        assert!(miss.is_empty());

        let found = find_files(&files, "*.org size:+10B -notes*", 20).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].name, "roadmap.org");
    }
}
