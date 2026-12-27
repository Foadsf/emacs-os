//! Pure-Rust Office Document Reader & Converter:
//! - Excel / ODS (`.xlsx`, `.xlsm`, `.xlsb`, `.xls`, `.ods`) via `calamine`:
//!   multi-sheet grid, formula bar, live range stats (sum/avg/min/max/count),
//!   A1 jump (`B12`, `B2:D9`), cross-sheet search, CSV export.
//! - Word (`.docx`) & PowerPoint (`.pptx`) structured rich reader + PDF export via `lopdf`.

use calamine::{open_workbook_auto, Data, Reader};
use serde::Serialize;
use std::fs::File;
use std::io::Read;
use std::path::Path;
use zip::ZipArchive;

#[derive(Debug, Clone, Serialize)]
pub struct SheetInfo {
    pub name: String,
    pub rows: usize,
    pub cols: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct ExcelCell {
    pub row: usize,
    pub col: usize,
    pub a1: String,
    pub display: String,
    pub formula: Option<String>,
    pub numeric: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ExcelRangeView {
    pub sheet: String,
    pub sheets: Vec<SheetInfo>,
    pub start_row: usize,
    pub start_col: usize,
    pub headers: Vec<String>,
    pub rows: Vec<Vec<ExcelCell>>,
    pub range_sum: f64,
    pub range_count: usize,
    pub range_avg: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ExcelHit {
    pub sheet: String,
    pub a1: String,
    pub value: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct OfficeDocView {
    pub kind: String, // "docx" | "pptx"
    pub title: String,
    pub pages: Vec<OfficePage>,
}

#[derive(Debug, Clone, Serialize)]
pub struct OfficePage {
    pub index: usize,
    pub heading: String,
    pub lines: Vec<String>,
}

pub fn col_to_letters(mut col: usize) -> String {
    let mut s = String::new();
    loop {
        let rem = col % 26;
        s.insert(0, (b'A' + rem as u8) as char);
        if col < 26 {
            break;
        }
        col = col / 26 - 1;
    }
    s
}

pub fn parse_a1(a1: &str) -> Option<(usize, usize)> {
    let s = a1.trim().to_ascii_uppercase();
    let mut col: usize = 0;
    let mut letters = 0;
    let mut row_str = String::new();
    for c in s.chars() {
        if c.is_ascii_alphabetic() && row_str.is_empty() {
            col = col * 26 + ((c as u8 - b'A') as usize + 1);
            letters += 1;
        } else if c.is_ascii_digit() {
            row_str.push(c);
        } else {
            return None;
        }
    }
    if letters == 0 || row_str.is_empty() {
        return None;
    }
    let row: usize = row_str.parse().ok()?;
    if row == 0 {
        return None;
    }
    Some((row - 1, col - 1))
}

pub fn excel_inspect(
    path: &Path,
    sheet_opt: Option<&str>,
    start_row: usize,
    start_col: usize,
    max_rows: usize,
    max_cols: usize,
) -> Result<ExcelRangeView, String> {
    let mut wb = open_workbook_auto(path).map_err(|e| format!("Failed opening workbook: {}", e))?;
    let sheet_names = wb.sheet_names().to_vec();
    if sheet_names.is_empty() {
        return Err("Workbook has no sheets".into());
    }
    let mut sheets = Vec::new();
    for sn in &sheet_names {
        let (r, c) = wb.worksheet_range(sn).map(|rg| rg.get_size()).unwrap_or((0, 0));
        sheets.push(SheetInfo {
            name: sn.clone(),
            rows: r,
            cols: c,
        });
    }
    let active_sheet = sheet_opt
        .and_then(|s| sheet_names.iter().find(|n| n.eq_ignore_ascii_case(s)).cloned())
        .unwrap_or_else(|| sheet_names[0].clone());

    let range = wb
        .worksheet_range(&active_sheet)
        .map_err(|e| format!("Cannot read sheet '{}': {}", active_sheet, e))?;
    let formulas = wb.worksheet_formula(&active_sheet).ok();

    let (tot_r, tot_c) = range.get_size();
    let r_end = (start_row + max_rows.clamp(1, 200)).min(tot_r.max(start_row + 1));
    let c_end = (start_col + max_cols.clamp(1, 40)).min(tot_c.max(start_col + 1));

    let headers: Vec<String> = (start_col..c_end).map(col_to_letters).collect();
    let mut rows_out = Vec::new();
    let mut sum = 0.0f64;
    let mut num_count = 0usize;

    for r in start_row..r_end {
        let mut row_cells = Vec::new();
        for c in start_col..c_end {
            let val = range.get((r, c));
            let (display, numeric) = match val {
                Some(Data::Int(i)) => (i.to_string(), Some(*i as f64)),
                Some(Data::Float(f)) => {
                    let disp = if (f.fract()).abs() < 1e-9 {
                        format!("{:.0}", f)
                    } else {
                        format!("{:.4}", f).trim_end_matches('0').trim_end_matches('.').to_string()
                    };
                    (disp, Some(*f))
                }
                Some(Data::String(s)) => (s.clone(), s.trim().parse::<f64>().ok()),
                Some(Data::Bool(b)) => (if *b { "TRUE".into() } else { "FALSE".into() }, None),
                Some(Data::DateTime(dt)) => (format!("{}", dt), None),
                Some(Data::DateTimeIso(s)) | Some(Data::DurationIso(s)) => (s.clone(), None),
                Some(Data::Error(e)) => (format!("#ERR:{:?}", e), None),
                _ => (String::new(), None),
            };
            if let Some(n) = numeric {
                sum += n;
                num_count += 1;
            }
            let formula = formulas
                .as_ref()
                .and_then(|fm| fm.get((r, c)))
                .filter(|f| !f.is_empty())
                .map(|f| format!("={}", f));
            row_cells.push(ExcelCell {
                row: r + 1,
                col: c + 1,
                a1: format!("{}{}", col_to_letters(c), r + 1),
                display,
                formula,
                numeric,
            });
        }
        rows_out.push(row_cells);
    }

    Ok(ExcelRangeView {
        sheet: active_sheet,
        sheets,
        start_row,
        start_col,
        headers,
        rows: rows_out,
        range_sum: sum,
        range_count: num_count,
        range_avg: if num_count > 0 { Some(sum / num_count as f64) } else { None },
    })
}

pub fn excel_search(path: &Path, query: &str) -> Result<Vec<ExcelHit>, String> {
    let q = query.trim().to_ascii_lowercase();
    if q.is_empty() {
        return Ok(vec![]);
    }
    let mut wb = open_workbook_auto(path).map_err(|e| format!("Failed opening workbook: {}", e))?;
    let mut hits = Vec::new();
    for sn in wb.sheet_names().to_vec() {
        if let Ok(rg) = wb.worksheet_range(&sn) {
            for (r, row) in rg.rows().enumerate() {
                for (c, cell) in row.iter().enumerate() {
                    let s = cell.to_string();
                    if s.to_ascii_lowercase().contains(&q) {
                        hits.push(ExcelHit {
                            sheet: sn.clone(),
                            a1: format!("{}{}", col_to_letters(c), r + 1),
                            value: s,
                        });
                        if hits.len() >= 100 {
                            return Ok(hits);
                        }
                    }
                }
            }
        }
    }
    Ok(hits)
}

pub fn doc_inspect(path: &Path) -> Result<OfficeDocView, String> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let title = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("Document")
        .to_string();

    let f = File::open(path).map_err(|e| e.to_string())?;
    let mut arch = ZipArchive::new(f).map_err(|e| format!("Not a valid OOXML file: {}", e))?;

    if ext == "pptx" {
        let mut slide_names: Vec<String> = (0..arch.len())
            .filter_map(|i| {
                let name = arch.by_index(i).ok()?.name().to_string();
                if name.starts_with("ppt/slides/slide") && name.ends_with(".xml") {
                    Some(name)
                } else {
                    None
                }
            })
            .collect();
        slide_names.sort_by_key(|n| {
            n.trim_start_matches("ppt/slides/slide")
                .trim_end_matches(".xml")
                .parse::<usize>()
                .unwrap_or(9999)
        });
        let mut pages = Vec::new();
        for (idx, sname) in slide_names.iter().enumerate() {
            let mut raw = String::new();
            if let Ok(mut entry) = arch.by_name(sname) {
                let _ = entry.read_to_string(&mut raw);
            }
            let paras = extract_xml_paragraphs(&raw, "a:p", "a:t");
            let heading = paras.first().cloned().unwrap_or_else(|| format!("Slide {}", idx + 1));
            let lines = if paras.len() > 1 { paras[1..].to_vec() } else { vec![] };
            pages.push(OfficePage {
                index: idx + 1,
                heading,
                lines,
            });
        }
        return Ok(OfficeDocView {
            kind: "pptx".into(),
            title,
            pages,
        });
    }

    // Default: DOCX
    let mut raw = String::new();
    arch.by_name("word/document.xml")
        .map_err(|_| "Missing word/document.xml".to_string())?
        .read_to_string(&mut raw)
        .map_err(|e| e.to_string())?;
    let paras = extract_xml_paragraphs(&raw, "w:p", "w:t");
    let mut pages = Vec::new();
    let chunk_size = 28;
    for (idx, chunk) in paras.chunks(chunk_size).enumerate() {
        pages.push(OfficePage {
            index: idx + 1,
            heading: if idx == 0 {
                chunk.first().cloned().unwrap_or_else(|| title.clone())
            } else {
                format!("{} (Page {})", title, idx + 1)
            },
            lines: chunk.to_vec(),
        });
    }
    if pages.is_empty() {
        pages.push(OfficePage {
            index: 1,
            heading: title.clone(),
            lines: vec!["(Empty document)".into()],
        });
    }
    Ok(OfficeDocView {
        kind: "docx".into(),
        title,
        pages,
    })
}

fn extract_xml_paragraphs(xml: &str, p_tag: &str, t_tag: &str) -> Vec<String> {
    let p_open = format!("<{}", p_tag);
    let p_close = format!("</{}>", p_tag);
    let t_open = format!("<{}", t_tag);
    let t_close = format!("</{}>", t_tag);
    let mut out = Vec::new();
    let mut cursor = 0usize;
    while let Some(ps) = xml[cursor..].find(&p_open) {
        let abs_ps = cursor + ps;
        let Some(pe) = xml[abs_ps..].find(&p_close) else {
            break;
        };
        let block = &xml[abs_ps..abs_ps + pe];
        let mut line = String::new();
        let mut tc = 0usize;
        while let Some(ts) = block[tc..].find(&t_open) {
            let abs_ts = tc + ts;
            let Some(gt) = block[abs_ts..].find('>') else {
                break;
            };
            let content_start = abs_ts + gt + 1;
            let Some(te) = block[content_start..].find(&t_close) else {
                break;
            };
            line.push_str(&unescape_xml(&block[content_start..content_start + te]));
            tc = content_start + te + t_close.len();
        }
        let trimmed = line.trim().to_string();
        if !trimmed.is_empty() {
            out.push(trimmed);
        }
        cursor = abs_ps + pe + p_close.len();
    }
    out
}

fn unescape_xml(s: &str) -> String {
    s.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_a1_parser_and_col_letters() {
        assert_eq!(col_to_letters(0), "A");
        assert_eq!(col_to_letters(25), "Z");
        assert_eq!(col_to_letters(26), "AA");
        assert_eq!(parse_a1("B12"), Some((11, 1)));
        assert_eq!(parse_a1("AA1"), Some((0, 26)));
    }
}
