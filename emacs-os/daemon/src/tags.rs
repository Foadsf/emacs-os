//! TMSU-style SQLite file tagging & labeling engine with boolean/numeric queries.
//! Supports plain tags (`invoice`) and key=value tags (`year=2026`, `rating=5`),
//! batch tagging across multiple files (showing common vs partial tags),
//! boolean/comparison queries (`boat and year > 2020`, `not draft`),
//! and automatic tag migration when files are renamed or moved.

use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
pub struct TagEntry {
    pub key: String,
    pub value: Option<String>,
}

impl TagEntry {
    pub fn parse(raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err("Empty tag".into());
        }
        if let Some((k, v)) = trimmed.split_once('=') {
            let key = k.trim().to_lowercase();
            let val = v.trim().to_string();
            if key.is_empty() {
                return Err(format!("Invalid tag '{}'", raw));
            }
            Ok(Self {
                key,
                value: if val.is_empty() { None } else { Some(val) },
            })
        } else {
            Ok(Self {
                key: trimmed.to_lowercase(),
                value: None,
            })
        }
    }

    pub fn display(&self) -> String {
        match &self.value {
            Some(v) => format!("{}={}", self.key, v),
            None => self.key.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct TagSummary {
    pub tag: String,
    pub key: String,
    pub value: Option<String>,
    pub file_count: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct BatchTagState {
    pub files: Vec<String>,
    pub common: Vec<String>,
    pub partial: Vec<String>,
}

pub struct TagStore {
    conn: Connection,
}

impl TagStore {
    pub fn open(db_path: &Path) -> Result<Self, String> {
        if let Some(p) = db_path.parent() {
            fs::create_dir_all(p).map_err(|e| e.to_string())?;
        }
        let conn = Connection::open(db_path).map_err(|e| e.to_string())?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS file_tags (
                rel_path TEXT NOT NULL,
                tag_key  TEXT NOT NULL,
                tag_val  TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (rel_path, tag_key, tag_val)
            );
            CREATE INDEX IF NOT EXISTS idx_ft_path ON file_tags(rel_path);
            CREATE INDEX IF NOT EXISTS idx_ft_key ON file_tags(tag_key);",
        )
        .map_err(|e| e.to_string())?;
        Ok(Self { conn })
    }

    fn norm_path(p: &str) -> String {
        p.trim().replace('\\', "/").trim_start_matches('/').to_string()
    }

    pub fn add_tags(&self, rel_paths: &[String], raw_tags: &[String]) -> Result<usize, String> {
        let mut parsed = Vec::new();
        for t in raw_tags {
            parsed.push(TagEntry::parse(t)?);
        }
        let mut count = 0usize;
        for rp in rel_paths {
            let np = Self::norm_path(rp);
            if np.is_empty() {
                continue;
            }
            for te in &parsed {
                let val = te.value.as_deref().unwrap_or("");
                self.conn
                    .execute(
                        "INSERT OR IGNORE INTO file_tags (rel_path, tag_key, tag_val) VALUES (?1, ?2, ?3)",
                        params![np, te.key, val],
                    )
                    .map_err(|e| e.to_string())?;
                count += 1;
            }
        }
        Ok(count)
    }

    pub fn remove_tags(&self, rel_paths: &[String], raw_tags: &[String]) -> Result<usize, String> {
        let mut removed = 0usize;
        for rp in rel_paths {
            let np = Self::norm_path(rp);
            for raw in raw_tags {
                let te = TagEntry::parse(raw)?;
                let n = if let Some(v) = te.value {
                    self.conn
                        .execute(
                            "DELETE FROM file_tags WHERE rel_path = ?1 AND tag_key = ?2 AND tag_val = ?3",
                            params![np, te.key, v],
                        )
                        .map_err(|e| e.to_string())?
                } else {
                    self.conn
                        .execute(
                            "DELETE FROM file_tags WHERE rel_path = ?1 AND tag_key = ?2",
                            params![np, te.key],
                        )
                        .map_err(|e| e.to_string())?
                };
                removed += n;
            }
        }
        Ok(removed)
    }

    pub fn get_file_tags(&self, rel_path: &str) -> Result<Vec<String>, String> {
        let np = Self::norm_path(rel_path);
        let mut stmt = self
            .conn
            .prepare("SELECT tag_key, tag_val FROM file_tags WHERE rel_path = ?1 ORDER BY tag_key, tag_val")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![np], |r| {
                let k: String = r.get(0)?;
                let v: String = r.get(1)?;
                Ok(if v.is_empty() { k } else { format!("{}={}", k, v) })
            })
            .map_err(|e| e.to_string())?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r.map_err(|e| e.to_string())?);
        }
        Ok(out)
    }

    pub fn get_batch_state(&self, rel_paths: &[String]) -> Result<BatchTagState, String> {
        let files: Vec<String> = rel_paths.iter().map(|p| Self::norm_path(p)).filter(|p| !p.is_empty()).collect();
        if files.is_empty() {
            return Ok(BatchTagState {
                files,
                common: vec![],
                partial: vec![],
            });
        }
        let mut counts: BTreeMap<String, usize> = BTreeMap::new();
        for f in &files {
            for t in self.get_file_tags(f)? {
                *counts.entry(t).or_insert(0) += 1;
            }
        }
        let total = files.len();
        let mut common = Vec::new();
        let mut partial = Vec::new();
        for (t, c) in counts {
            if c == total {
                common.push(t);
            } else {
                partial.push(t);
            }
        }
        Ok(BatchTagState { files, common, partial })
    }

    pub fn list_all_tags(&self) -> Result<Vec<TagSummary>, String> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT tag_key, tag_val, COUNT(DISTINCT rel_path) as cnt
                 FROM file_tags
                 GROUP BY tag_key, tag_val
                 ORDER BY cnt DESC, tag_key ASC, tag_val ASC",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| {
                let k: String = r.get(0)?;
                let v: String = r.get(1)?;
                let cnt: i64 = r.get(2)?;
                let val_opt = if v.is_empty() { None } else { Some(v) };
                let disp = match &val_opt {
                    Some(vs) => format!("{}={}", k, vs),
                    None => k.clone(),
                };
                Ok(TagSummary {
                    tag: disp,
                    key: k,
                    value: val_opt,
                    file_count: cnt as usize,
                })
            })
            .map_err(|e| e.to_string())?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r.map_err(|e| e.to_string())?);
        }
        Ok(out)
    }

    pub fn all_file_tag_map(&self) -> Result<BTreeMap<String, Vec<TagEntry>>, String> {
        let mut stmt = self
            .conn
            .prepare("SELECT rel_path, tag_key, tag_val FROM file_tags ORDER BY rel_path, tag_key, tag_val")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| {
                let p: String = r.get(0)?;
                let k: String = r.get(1)?;
                let v: String = r.get(2)?;
                Ok((p, TagEntry { key: k, value: if v.is_empty() { None } else { Some(v) } }))
            })
            .map_err(|e| e.to_string())?;
        let mut map: BTreeMap<String, Vec<TagEntry>> = BTreeMap::new();
        for r in rows {
            let (p, te) = r.map_err(|e| e.to_string())?;
            map.entry(p).or_default().push(te);
        }
        Ok(map)
    }

    pub fn rename_path(&self, old_rel: &str, new_rel: &str) -> Result<usize, String> {
        let old_n = Self::norm_path(old_rel);
        let new_n = Self::norm_path(new_rel);
        if old_n.is_empty() || new_n.is_empty() || old_n == new_n {
            return Ok(0);
        }
        let mut moved = self
            .conn
            .execute(
                "UPDATE OR REPLACE file_tags SET rel_path = ?1 WHERE rel_path = ?2",
                params![new_n, old_n],
            )
            .map_err(|e| e.to_string())?;
        // Also migrate children if a directory was renamed/moved.
        let prefix = format!("{}/", old_n);
        let mut stmt = self
            .conn
            .prepare("SELECT DISTINCT rel_path FROM file_tags WHERE rel_path LIKE ?1")
            .map_err(|e| e.to_string())?;
        let like_pat = format!("{}%", prefix);
        let children: Vec<String> = stmt
            .query_map(params![like_pat], |r| r.get(0))
            .map_err(|e| e.to_string())?
            .filter_map(Result::ok)
            .collect();
        for ch in children {
            if let Some(rest) = ch.strip_prefix(&prefix) {
                let target = format!("{}/{}", new_n, rest);
                moved += self
                    .conn
                    .execute(
                        "UPDATE OR REPLACE file_tags SET rel_path = ?1 WHERE rel_path = ?2",
                        params![target, ch],
                    )
                    .map_err(|e| e.to_string())?;
            }
        }
        Ok(moved)
    }

    /// Evaluate a TMSU-compatible boolean & numeric comparison tag query:
    /// Examples:
    ///   "boat and year > 2020"
    ///   "(invoice or receipt) and not archived"
    ///   "project=alpha and rating >= 4"
    pub fn query(&self, expr: &str, universe: Option<&[String]>) -> Result<Vec<String>, String> {
        let tokens = tokenize_query(expr)?;
        if tokens.is_empty() {
            return Ok(vec![]);
        }
        let mut parser = QueryParser { tokens, pos: 0 };
        let ast = parser.parse_or()?;
        if parser.pos < parser.tokens.len() {
            return Err(format!("Unexpected token at position {}", parser.pos));
        }

        let map = self.all_file_tag_map()?;
        let mut candidates: BTreeSet<String> = map.keys().cloned().collect();
        if let Some(u) = universe {
            for p in u {
                candidates.insert(Self::norm_path(p));
            }
        }

        let mut matches = Vec::new();
        for path in candidates {
            let empty = Vec::new();
            let tags = map.get(&path).unwrap_or(&empty);
            if eval_ast(&ast, tags) {
                matches.push(path);
            }
        }
        Ok(matches)
    }
}

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    LParen,
    RParen,
    And,
    Or,
    Not,
    Op(String), // =, ==, !=, <, <=, >, >=
    Word(String),
}

fn tokenize_query(s: &str) -> Result<Vec<Tok>, String> {
    let mut out = Vec::new();
    let chars: Vec<char> = s.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c.is_whitespace() {
            i += 1;
            continue;
        }
        if c == '(' {
            out.push(Tok::LParen);
            i += 1;
        } else if c == ')' {
            out.push(Tok::RParen);
            i += 1;
        } else if c == '=' || c == '!' || c == '<' || c == '>' {
            let mut op = String::new();
            op.push(c);
            if i + 1 < chars.len() && chars[i + 1] == '=' {
                op.push('=');
                i += 2;
            } else {
                i += 1;
            }
            if op == "!" {
                out.push(Tok::Not);
            } else {
                out.push(Tok::Op(op));
            }
        } else if c == '"' || c == '\'' {
            let quote = c;
            i += 1;
            let mut buf = String::new();
            while i < chars.len() && chars[i] != quote {
                buf.push(chars[i]);
                i += 1;
            }
            if i >= chars.len() {
                return Err("Unterminated quoted string in tag query".into());
            }
            i += 1;
            out.push(Tok::Word(buf));
        } else {
            let mut buf = String::new();
            while i < chars.len()
                && !chars[i].is_whitespace()
                && !matches!(chars[i], '(' | ')' | '=' | '!' | '<' | '>')
            {
                buf.push(chars[i]);
                i += 1;
            }
            match buf.to_ascii_lowercase().as_str() {
                "and" | "&&" => out.push(Tok::And),
                "or" | "||" => out.push(Tok::Or),
                "not" => out.push(Tok::Not),
                _ => out.push(Tok::Word(buf)),
            }
        }
    }
    Ok(out)
}

#[derive(Debug)]
enum Ast {
    Or(Box<Ast>, Box<Ast>),
    And(Box<Ast>, Box<Ast>),
    Not(Box<Ast>),
    HasKey(String),
    Compare { key: String, op: String, val: String },
}

struct QueryParser {
    tokens: Vec<Tok>,
    pos: usize,
}

impl QueryParser {
    fn peek(&self) -> Option<&Tok> {
        self.tokens.get(self.pos)
    }
    fn next(&mut self) -> Option<Tok> {
        if self.pos < self.tokens.len() {
            let t = self.tokens[self.pos].clone();
            self.pos += 1;
            Some(t)
        } else {
            None
        }
    }
    fn parse_or(&mut self) -> Result<Ast, String> {
        let mut left = self.parse_and()?;
        while matches!(self.peek(), Some(Tok::Or)) {
            self.next();
            let right = self.parse_and()?;
            left = Ast::Or(Box::new(left), Box::new(right));
        }
        Ok(left)
    }
    fn parse_and(&mut self) -> Result<Ast, String> {
        let mut left = self.parse_not()?;
        loop {
            match self.peek() {
                Some(Tok::And) => {
                    self.next();
                    let right = self.parse_not()?;
                    left = Ast::And(Box::new(left), Box::new(right));
                }
                // Implicit AND for adjacent terms like `boat year=2026`
                Some(Tok::Word(_)) | Some(Tok::LParen) | Some(Tok::Not) => {
                    let right = self.parse_not()?;
                    left = Ast::And(Box::new(left), Box::new(right));
                }
                _ => break,
            }
        }
        Ok(left)
    }
    fn parse_not(&mut self) -> Result<Ast, String> {
        if matches!(self.peek(), Some(Tok::Not)) {
            self.next();
            return Ok(Ast::Not(Box::new(self.parse_not()?)));
        }
        self.parse_primary()
    }
    fn parse_primary(&mut self) -> Result<Ast, String> {
        match self.next() {
            Some(Tok::LParen) => {
                let inner = self.parse_or()?;
                if !matches!(self.next(), Some(Tok::RParen)) {
                    return Err("Expected closing ')' in tag query".into());
                }
                Ok(inner)
            }
            Some(Tok::Word(w)) => {
                let key = w.to_lowercase();
                if let Some(Tok::Op(op)) = self.peek().cloned() {
                    self.next();
                    let val = match self.next() {
                        Some(Tok::Word(v)) => v,
                        _ => return Err(format!("Expected value after '{} {}'", key, op)),
                    };
                    Ok(Ast::Compare { key, op, val })
                } else {
                    Ok(Ast::HasKey(key))
                }
            }
            other => Err(format!("Unexpected token in tag query: {:?}", other)),
        }
    }
}

fn eval_ast(ast: &Ast, tags: &[TagEntry]) -> bool {
    match ast {
        Ast::Or(a, b) => eval_ast(a, tags) || eval_ast(b, tags),
        Ast::And(a, b) => eval_ast(a, tags) && eval_ast(b, tags),
        Ast::Not(a) => !eval_ast(a, tags),
        Ast::HasKey(k) => tags.iter().any(|t| t.key == *k),
        Ast::Compare { key, op, val } => tags.iter().any(|t| {
            if t.key != *key {
                return false;
            }
            let Some(ref tv) = t.value else {
                return false;
            };
            if let (Ok(a), Ok(b)) = (tv.parse::<f64>(), val.parse::<f64>()) {
                match op.as_str() {
                    "=" | "==" => (a - b).abs() < 1e-9,
                    "!=" => (a - b).abs() >= 1e-9,
                    "<" => a < b,
                    "<=" => a <= b,
                    ">" => a > b,
                    ">=" => a >= b,
                    _ => false,
                }
            } else {
                let a = tv.to_lowercase();
                let b = val.to_lowercase();
                match op.as_str() {
                    "=" | "==" => a == b,
                    "!=" => a != b,
                    "<" => a < b,
                    "<=" => a <= b,
                    ">" => a > b,
                    ">=" => a >= b,
                    _ => false,
                }
            }
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_tags_crud_query_and_rename() {
        let dir = tempdir().unwrap();
        let store = TagStore::open(&dir.path().join("tags.db")).unwrap();
        store
            .add_tags(
                &["charts/harbour.pdf".into(), "photos/dock.png".into()],
                &["boat".into(), "year=2026".into()],
            )
            .unwrap();
        store
            .add_tags(&["charts/harbour.pdf".into()], &["priority=5".into()])
            .unwrap();

        let batch = store
            .get_batch_state(&["charts/harbour.pdf".into(), "photos/dock.png".into()])
            .unwrap();
        assert!(batch.common.contains(&"boat".to_string()));
        assert!(batch.partial.contains(&"priority=5".to_string()));

        let q1 = store.query("boat and year > 2020 and not draft", None).unwrap();
        assert_eq!(q1.len(), 2);
        let q2 = store.query("boat and priority >= 5", None).unwrap();
        assert_eq!(q2, vec!["charts/harbour.pdf".to_string()]);

        store.rename_path("charts/harbour.pdf", "archive/harbour-2026.pdf").unwrap();
        let moved_tags = store.get_file_tags("archive/harbour-2026.pdf").unwrap();
        assert!(moved_tags.contains(&"year=2026".to_string()));
    }
}
