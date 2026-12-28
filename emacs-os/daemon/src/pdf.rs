//! Pure-Rust PDF Viewer, Visual Page Renderer, and Page Editor (`lopdf`).
//! Features:
//! - Inspect page count, dimensions, metadata, outlines/TOC, links, signature detection.
//! - Draw any page to a PNG on white or dark paper (`hayro`; no other program is needed).
//! - Full-document text search returning page numbers & snippets.
//! - Page Editor with undo/redo stack & atomic save (warns if signed):
//!   rotate pages (+/-90/180), delete pages, reorder/move pages, extract pages to new PDF,
//!   append another PDF, merge multiple PDFs and PNG/JPEG images into one PDF,
//!   plus create PDF from text/Office documents.

use lopdf::{dictionary, Dictionary, Document, Object, ObjectId, Stream};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize)]
pub struct PdfPageMeta {
    pub page: usize,
    pub width_pt: f64,
    pub height_pt: f64,
    pub rotation: i64,
    pub snippet: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct PdfInspect {
    pub rel_path: String,
    pub title: String,
    pub page_count: usize,
    pub version: String,
    pub is_signed: bool,
    pub outline: Vec<String>,
    pub pages: Vec<PdfPageMeta>,
    pub dirty: bool,
    pub can_undo: bool,
    pub can_redo: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct PdfPageView {
    pub rel_path: String,
    pub page: usize,
    pub page_count: usize,
    pub width_pt: f64,
    pub height_pt: f64,
    pub rotation: i64,
    pub text: String,
    pub render_path: String,
    pub render_kind: String, // "png" | "text" (not drawn, or only text was asked for)
    pub dark_paper: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct PdfSearchHit {
    pub page: usize,
    pub snippet: String,
}

struct PdfEditSession {
    doc: Document,
    undo_stack: Vec<Vec<u8>>,
    redo_stack: Vec<Vec<u8>>,
    /// How many changes the file on disk has; None if it is not one of the undo steps.
    saved_at: Option<usize>,
    stamp: Stamp,
    /// The pages, once read; extracting the text of all of them takes time.
    pages: Option<Vec<PdfPageMeta>>,
}

impl PdfEditSession {
    fn dirty(&self) -> bool {
        self.saved_at != Some(self.undo_stack.len())
    }
}

/// What tells whether a file was changed by someone else.
pub type Stamp = Option<(std::time::SystemTime, u64)>;

pub fn stamp(path: &Path) -> Stamp {
    let m = fs::metadata(path).ok()?;
    Some((m.modified().ok()?, m.len()))
}

pub struct PdfStudio {
    sessions: HashMap<String, PdfEditSession>,
}

impl PdfStudio {
    pub fn new() -> Self {
        Self {
            sessions: HashMap::new(),
        }
    }

    fn ensure_session(&mut self, abs_path: &Path, norm_rel: &str) -> Result<&mut PdfEditSession, String> {
        if self.sessions.get(norm_rel).is_some_and(|s| !s.dirty() && s.stamp != stamp(abs_path)) {
            self.sessions.remove(norm_rel);
        }
        if !self.sessions.contains_key(norm_rel) {
            let doc = Document::load(abs_path).map_err(|e| format!("Failed loading PDF: {}", e))?;
            self.sessions.insert(
                norm_rel.to_string(),
                PdfEditSession {
                    doc,
                    undo_stack: vec![],
                    redo_stack: vec![],
                    saved_at: Some(0),
                    stamp: stamp(abs_path),
                    pages: None,
                },
            );
        }
        Ok(self.sessions.get_mut(norm_rel).unwrap())
    }

    pub fn inspect(&mut self, abs_path: &Path, rel_path: &str) -> Result<PdfInspect, String> {
        let norm_rel = rel_path.replace('\\', "/");
        let sess = self.ensure_session(abs_path, &norm_rel)?;
        let pages_map = sess.doc.get_pages();
        let page_count = pages_map.len();
        let title = pdf_info_str(&sess.doc, "Title").unwrap_or_else(|| {
            abs_path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("Document")
                .to_string()
        });
        let is_signed = detect_pdf_signature(&sess.doc);
        let outline = extract_outline_titles(&sess.doc);

        let known = sess.pages.take();
        let read = known.is_none();
        let mut pages = known.unwrap_or_default();
        for (pnum, obj_id) in pages_map.iter().filter(|_| read) {
            let (w, h, rot) = page_geometry(&sess.doc, *obj_id);
            let txt = page_text(&sess.doc, *obj_id);
            let snippet: String = txt
                .split_whitespace()
                .take(18)
                .collect::<Vec<_>>()
                .join(" ");
            pages.push(PdfPageMeta {
                page: *pnum as usize,
                width_pt: w,
                height_pt: h,
                rotation: rot,
                snippet,
            });
        }
        sess.pages = Some(pages.clone());

        Ok(PdfInspect {
            rel_path: norm_rel,
            title,
            page_count,
            version: sess.doc.version.clone(),
            is_signed,
            outline,
            pages,
            dirty: sess.dirty(),
            can_undo: !sess.undo_stack.is_empty(),
            can_redo: !sess.redo_stack.is_empty(),
        })
    }

    pub fn render_page(
        &mut self,
        abs_path: &Path,
        rel_path: &str,
        page_num: usize,
        dark_paper: bool,
        width_px: u32,
        cache_dir: &Path,
    ) -> Result<PdfPageView, String> {
        let norm_rel = rel_path.replace('\\', "/");
        let sess = self.ensure_session(abs_path, &norm_rel)?;
        let pages_map = sess.doc.get_pages();
        let page_count = pages_map.len();
        if page_count == 0 {
            return Err("PDF has no pages".into());
        }
        let p = page_num.clamp(1, page_count);
        let obj_id = *pages_map.get(&(p as u32)).ok_or("Page not found")?;
        let (w, h, rot) = page_geometry(&sess.doc, obj_id);
        let text = page_text(&sess.doc, obj_id);

        let mut render_path = String::new();
        if width_px > 0 {
            let width = width_px.clamp(64, 4000);
            // The file as it is, unless there are changes that are not saved.
            let bytes = if sess.dirty() {
                doc_to_bytes(&mut sess.doc)?
            } else {
                fs::read(abs_path).map_err(|e| e.to_string())?
            };
            // The name says what is in it: Emacs keeps pictures by their file name.
            let file = cache_dir.join(format!("{:016x}_{p}_{width}{}.png", hash_bytes(&bytes), if dark_paper { "d" } else { "" }));
            if !file.is_file() {
                fs::create_dir_all(cache_dir).map_err(|e| e.to_string())?;
                if let Ok(img) = rasterize(bytes, p, width, dark_paper) {
                    img.save(&file).map_err(|e| e.to_string())?;
                    trim_cache(cache_dir, 60);
                }
            }
            if file.is_file() {
                render_path = file.to_string_lossy().to_string();
            }
        }

        Ok(PdfPageView {
            rel_path: norm_rel,
            page: p,
            page_count,
            width_pt: w,
            height_pt: h,
            rotation: rot,
            text,
            render_kind: if render_path.is_empty() { "text" } else { "png" }.into(),
            render_path,
            dark_paper,
        })
    }

    pub fn search(&mut self, abs_path: &Path, rel_path: &str, query: &str) -> Result<Vec<PdfSearchHit>, String> {
        let q = query.trim().to_ascii_lowercase();
        if q.is_empty() {
            return Ok(vec![]);
        }
        let norm_rel = rel_path.replace('\\', "/");
        let sess = self.ensure_session(abs_path, &norm_rel)?;
        let pages_map = sess.doc.get_pages();
        let mut hits = Vec::new();
        for (pnum, obj_id) in &pages_map {
            let txt = page_text(&sess.doc, *obj_id);
            let lower = txt.to_ascii_lowercase();
            if let Some(idx) = lower.find(&q) {
                let start = idx.saturating_sub(40);
                let end = (idx + q.len() + 60).min(txt.len());
                // Safe char boundary slice
                let snip: String = txt
                    .chars()
                    .skip(txt[..start].chars().count())
                    .take(txt[start..end].chars().count())
                    .collect();
                hits.push(PdfSearchHit {
                    page: *pnum as usize,
                    snippet: snip.replace('\n', " "),
                });
            }
        }
        Ok(hits)
    }

    pub fn edit(
        &mut self,
        abs_path: &Path,
        rel_path: &str,
        op: &str,
        args: &serde_json::Value,
    ) -> Result<PdfInspect, String> {
        let norm_rel = rel_path.replace('\\', "/");
        let sess = self.ensure_session(abs_path, &norm_rel)?;
        sess.pages = None;

        match op {
            "undo" => {
                let prev_bytes = sess.undo_stack.pop().ok_or("Nothing to undo")?;
                let cur_bytes = doc_to_bytes(&mut sess.doc)?;
                sess.redo_stack.push(cur_bytes);
                sess.doc = Document::load_mem(&prev_bytes).map_err(|e| e.to_string())?;
            }
            "redo" => {
                let next_bytes = sess.redo_stack.pop().ok_or("Nothing to redo")?;
                let cur_bytes = doc_to_bytes(&mut sess.doc)?;
                sess.undo_stack.push(cur_bytes);
                sess.doc = Document::load_mem(&next_bytes).map_err(|e| e.to_string())?;
            }
            "save" => {
                let bytes = doc_to_bytes(&mut sess.doc)?;
                crate::enclave::atomic_write(abs_path, &bytes)?;
                sess.saved_at = Some(sess.undo_stack.len());
                sess.stamp = stamp(abs_path);
            }
            "save_as" => {
                let dest_abs = args["dest_abs"].as_str().ok_or("Missing dest_abs")?;
                let bytes = doc_to_bytes(&mut sess.doc)?;
                crate::enclave::atomic_write(Path::new(dest_abs), &bytes)?;
            }
            "extract" => {
                let pages = parse_page_list(args);
                let dest_abs = args["dest_abs"].as_str().ok_or("Missing dest_abs")?;
                let mut cloned = Document::load_mem(&doc_to_bytes(&mut sess.doc)?).map_err(|e| e.to_string())?;
                let all: Vec<u32> = cloned.get_pages().keys().copied().collect();
                let to_delete: Vec<u32> = all.into_iter().filter(|p| !pages.contains(p)).collect();
                if to_delete.len() == cloned.get_pages().len() {
                    return Err("Select at least one valid page to extract".into());
                }
                cloned.delete_pages(&to_delete);
                cloned.prune_objects();
                let bytes = doc_to_bytes(&mut cloned)?;
                crate::enclave::atomic_write(Path::new(dest_abs), &bytes)?;
            }
            _ => {
                let snap = doc_to_bytes(&mut sess.doc)?;
                match op {
                    "rotate" => {
                        let pages = parse_page_list(args);
                        let delta = args["degrees"].as_i64().unwrap_or(90);
                        let map = sess.doc.get_pages();
                        for p in pages {
                            if let Some(&id) = map.get(&p) {
                                let cur = page_geometry(&sess.doc, id).2;
                                if let Ok(dict) = sess.doc.get_dictionary_mut(id) {
                                    let next = (cur + delta).rem_euclid(360);
                                    dict.set("Rotate", Object::Integer(next));
                                }
                            }
                        }
                    }
                    "delete" => {
                        let pages = parse_page_list(args);
                        let total = sess.doc.get_pages().len();
                        if pages.len() >= total {
                            return Err("Cannot delete all pages from a PDF".into());
                        }
                        sess.doc.delete_pages(&pages);
                        sess.doc.prune_objects();
                    }
                    "move" => {
                        let from = args["from"].as_u64().unwrap_or(1) as usize;
                        let to = args["to"].as_u64().unwrap_or(1) as usize;
                        reorder_page(&mut sess.doc, from, to)?;
                    }
                    "append" => {
                        let other_abs = args["other_abs"].as_str().ok_or("Missing other_abs")?;
                        let other = Document::load(other_abs).map_err(|e| e.to_string())?;
                        sess.doc = merge_documents(vec![
                            Document::load_mem(&snap).map_err(|e| e.to_string())?,
                            other,
                        ])?;
                    }
                    other => return Err(format!("Unknown PDF edit op '{}'", other)),
                }
                // The saved state cannot be reached again from an earlier one.
                if sess.saved_at.is_some_and(|n| n > sess.undo_stack.len()) {
                    sess.saved_at = None;
                }
                if sess.undo_stack.len() >= 15 {
                    sess.undo_stack.remove(0);
                    sess.saved_at = sess.saved_at.and_then(|n| n.checked_sub(1));
                }
                sess.undo_stack.push(snap);
                sess.redo_stack.clear();
            }
        }

        self.inspect(abs_path, rel_path)
    }
}

/// Merge multiple PDFs and/or PNG/JPEG images into one new PDF file.
pub fn merge_files_to_pdf(sources: &[PathBuf], dest: &Path) -> Result<usize, String> {
    if sources.is_empty() {
        return Err("Provide at least one source PDF or image".into());
    }
    let mut docs = Vec::new();
    for src in sources {
        let ext = src
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        if ext == "pdf" {
            docs.push(Document::load(src).map_err(|e| format!("Failed loading {}: {}", src.display(), e))?);
        } else if matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "bmp" | "webp") {
            docs.push(create_single_page_image_pdf(src)?);
        } else {
            return Err(format!("Unsupported source for PDF merge: {}", src.display()));
        }
    }
    let mut merged = merge_documents(docs)?;
    let count = merged.get_pages().len();
    let bytes = doc_to_bytes(&mut merged)?;
    crate::enclave::atomic_write(dest, &bytes)?;
    Ok(count)
}

/// Create a clean multi-page PDF from title + text pages (used for Office DOCX/PPTX export & tests).
pub fn create_text_pdf(title: &str, pages_text: &[Vec<String>], dest: &Path) -> Result<usize, String> {
    let mut doc = Document::with_version("1.5");
    let pages_id = doc.new_object_id();
    let font_id = doc.add_object(lopdf::dictionary! {
        "Type" => "Font",
        "Subtype" => "Type1",
        "BaseFont" => "Helvetica",
    });
    let resources_id = doc.add_object(lopdf::dictionary! {
        "Font" => lopdf::dictionary! { "F1" => font_id },
    });

    let mut kids = Vec::new();
    for lines in pages_text {
        let mut ops = String::from("BT\n/F1 11 Tf\n54 748 Td\n");
        for (i, line) in lines.iter().take(46).enumerate() {
            let safe = escape_pdf_string(line);
            if i == 0 {
                ops.push_str(&format!("({}) Tj\n", safe));
            } else {
                ops.push_str(&format!("0 -16 Td ({}) Tj\n", safe));
            }
        }
        ops.push_str("ET\n");
        let content_id = doc.add_object(Stream::new(Dictionary::new(), ops.into_bytes()));
        let page_id = doc.add_object(lopdf::dictionary! {
            "Type" => "Page",
            "Parent" => pages_id,
            "MediaBox" => vec![0.into(), 0.into(), 612.into(), 792.into()],
            "Resources" => resources_id,
            "Contents" => content_id,
        });
        kids.push(Object::Reference(page_id));
    }

    doc.objects.insert(
        pages_id,
        Object::Dictionary(lopdf::dictionary! {
            "Type" => "Pages",
            "Kids" => kids.clone(),
            "Count" => kids.len() as i64,
        }),
    );
    let catalog_id = doc.add_object(lopdf::dictionary! {
        "Type" => "Catalog",
        "Pages" => pages_id,
    });
    let info_id = doc.add_object(lopdf::dictionary! {
        "Title" => Object::String(title.as_bytes().to_vec(), lopdf::StringFormat::Literal),
        "Producer" => Object::String(b"Emacs OS PDF Studio".to_vec(), lopdf::StringFormat::Literal),
    });
    doc.trailer.set("Root", catalog_id);
    doc.trailer.set("Info", info_id);
    let bytes = doc_to_bytes(&mut doc)?;
    crate::enclave::atomic_write(dest, &bytes)?;
    Ok(kids.len())
}

fn create_single_page_image_pdf(img_path: &Path) -> Result<Document, String> {
    let img = image::open(img_path).map_err(|e| format!("Image decode failed: {}", e))?;
    let rgb = img.to_rgb8();
    let (w, h) = rgb.dimensions();
    let mut jpeg_bytes = Vec::new();
    let mut cursor = std::io::Cursor::new(&mut jpeg_bytes);
    image::DynamicImage::ImageRgb8(rgb)
        .write_to(&mut cursor, image::ImageFormat::Jpeg)
        .map_err(|e| e.to_string())?;

    let mut doc = Document::with_version("1.5");
    let pages_id = doc.new_object_id();
    let img_stream = Stream::new(
        lopdf::dictionary! {
            "Type" => "XObject",
            "Subtype" => "Image",
            "Width" => w as i64,
            "Height" => h as i64,
            "ColorSpace" => "DeviceRGB",
            "BitsPerComponent" => 8,
            "Filter" => "DCTDecode",
        },
        jpeg_bytes,
    );
    let img_id = doc.add_object(img_stream);
    let resources_id = doc.add_object(lopdf::dictionary! {
        "XObject" => lopdf::dictionary! { "Im0" => img_id },
    });
    let content = format!("q\n{} 0 0 {} 0 0 cm\n/Im0 Do\nQ\n", w, h);
    let content_id = doc.add_object(Stream::new(Dictionary::new(), content.into_bytes()));
    let page_id = doc.add_object(lopdf::dictionary! {
        "Type" => "Page",
        "Parent" => pages_id,
        "MediaBox" => vec![0.into(), 0.into(), (w as i64).into(), (h as i64).into()],
        "Resources" => resources_id,
        "Contents" => content_id,
    });
    doc.objects.insert(
        pages_id,
        Object::Dictionary(lopdf::dictionary! {
            "Type" => "Pages",
            "Kids" => vec![Object::Reference(page_id)],
            "Count" => 1,
        }),
    );
    let catalog_id = doc.add_object(lopdf::dictionary! {
        "Type" => "Catalog",
        "Pages" => pages_id,
    });
    doc.trailer.set("Root", catalog_id);
    Ok(doc)
}

fn merge_documents(documents: Vec<Document>) -> Result<Document, String> {
    let mut max_id = 1u32;
    let mut documents_pages: BTreeMap<ObjectId, Object> = BTreeMap::new();
    let mut documents_objects: BTreeMap<ObjectId, Object> = BTreeMap::new();
    let mut merged = Document::with_version("1.5");

    for mut doc in documents {
        doc.renumber_objects_with(max_id);
        max_id = doc.max_id + 1;
        for (_, object_id) in doc.get_pages() {
            if let Ok(obj) = doc.get_object(object_id) {
                documents_pages.insert(object_id, obj.clone());
            }
        }
        documents_objects.extend(doc.objects);
    }

    let mut catalog_object: Option<(ObjectId, Object)> = None;
    let mut pages_object: Option<(ObjectId, Object)> = None;

    for (object_id, object) in documents_objects.iter() {
        match object.type_name().unwrap_or("") {
            "Catalog" => {
                if catalog_object.is_none() {
                    catalog_object = Some((*object_id, object.clone()));
                }
            }
            "Pages" => {
                if let Ok(dict) = object.as_dict() {
                    let mut dict = dict.clone();
                    if let Some((_, ref obj)) = pages_object {
                        if let Ok(old_dict) = obj.as_dict() {
                            dict.extend(old_dict);
                        }
                    }
                    pages_object = Some((
                        pages_object.as_ref().map(|(id, _)| *id).unwrap_or(*object_id),
                        Object::Dictionary(dict),
                    ));
                }
            }
            "Page" | "Outlines" | "Outline" => {}
            _ => {
                merged.objects.insert(*object_id, object.clone());
            }
        }
    }

    let (pages_id, pages_obj) = pages_object.ok_or("Missing Pages dictionary")?;
    let mut page_ids = Vec::new();
    for (oid, mut obj) in documents_pages {
        if let Ok(dict) = obj.as_dict_mut() {
            dict.set("Parent", pages_id);
        }
        merged.objects.insert(oid, obj);
        page_ids.push(Object::Reference(oid));
    }
    let mut pages_dict = pages_obj.as_dict().map_err(|e| e.to_string())?.clone();
    pages_dict.set("Count", page_ids.len() as i64);
    pages_dict.set("Kids", page_ids);
    merged.objects.insert(pages_id, Object::Dictionary(pages_dict));

    let (cat_id, cat_obj) = catalog_object.ok_or("Missing Catalog dictionary")?;
    let mut cat_dict = cat_obj.as_dict().map_err(|e| e.to_string())?.clone();
    cat_dict.set("Pages", pages_id);
    cat_dict.remove(b"Outlines");
    merged.objects.insert(cat_id, Object::Dictionary(cat_dict));
    merged.trailer.set("Root", cat_id);
    merged.max_id = merged.objects.len() as u32;
    merged.renumber_objects();
    Ok(merged)
}

fn reorder_page(doc: &mut Document, from_1: usize, to_1: usize) -> Result<(), String> {
    let pages_map = doc.get_pages();
    let mut ordered: Vec<ObjectId> = pages_map.values().copied().collect();
    if from_1 == 0 || to_1 == 0 || from_1 > ordered.len() || to_1 > ordered.len() {
        return Err("Page index out of range".into());
    }
    let item = ordered.remove(from_1 - 1);
    ordered.insert(to_1 - 1, item);

    let root_id = doc
        .trailer
        .get(b"Root")
        .and_then(|o| o.as_reference())
        .map_err(|e| e.to_string())?;
    let pages_id = doc
        .get_dictionary(root_id)
        .and_then(|d| d.get(b"Pages"))
        .and_then(|o| o.as_reference())
        .map_err(|e| e.to_string())?;
    if let Ok(pages_dict) = doc.get_dictionary_mut(pages_id) {
        pages_dict.set(
            "Kids",
            ordered.iter().map(|&id| Object::Reference(id)).collect::<Vec<_>>(),
        );
        pages_dict.set("Count", ordered.len() as i64);
    }
    for oid in ordered {
        if let Ok(d) = doc.get_dictionary_mut(oid) {
            d.set("Parent", pages_id);
        }
    }
    Ok(())
}

fn doc_to_bytes(doc: &mut Document) -> Result<Vec<u8>, String> {
    let mut buf = Vec::new();
    doc.save_to(&mut buf).map_err(|e| format!("PDF serialize failed: {}", e))?;
    Ok(buf)
}

fn parse_page_list(args: &serde_json::Value) -> Vec<u32> {
    if let Some(arr) = args["pages"].as_array() {
        arr.iter().filter_map(|v| v.as_u64().map(|n| n as u32)).collect()
    } else if let Some(p) = args["page"].as_u64() {
        vec![p as u32]
    } else {
        vec![1]
    }
}

fn pdf_info_str(doc: &Document, key: &str) -> Option<String> {
    let info_id = doc.trailer.get(b"Info").ok()?.as_reference().ok()?;
    let dict = doc.get_dictionary(info_id).ok()?;
    let val = dict.get(key.as_bytes()).ok()?;
    let s = val.as_str().ok()?;
    Some(String::from_utf8_lossy(s).to_string())
}

fn detect_pdf_signature(doc: &Document) -> bool {
    doc.objects.values().any(|obj| {
        obj.as_dict()
            .ok()
            .and_then(|d| d.get(b"Type").ok())
            .and_then(|t| t.as_name_str().ok())
            == Some("Sig")
    })
}

fn extract_outline_titles(doc: &Document) -> Vec<String> {
    let mut titles = Vec::new();
    for obj in doc.objects.values() {
        if let Ok(d) = obj.as_dict() {
            if d.has(b"Title") && (d.has(b"Dest") || d.has(b"A") || d.has(b"Parent")) {
                if let Ok(t) = d.get(b"Title").and_then(|o| o.as_str()) {
                    let s = String::from_utf8_lossy(t).trim().to_string();
                    if !s.is_empty() && !titles.contains(&s) {
                        titles.push(s);
                    }
                }
            }
        }
    }
    titles.truncate(50);
    titles
}

/// The text of page ID, with a line for each line. (`Document::extract_text` only starts a new one
/// where a text object ends, and glues the others together.)
fn page_text(doc: &Document, id: ObjectId) -> String {
    let Ok(content) = doc.get_and_decode_page_content(id) else {
        return String::new();
    };
    let encodings: BTreeMap<Vec<u8>, lopdf::Encoding> = doc
        .get_page_fonts(id)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|(name, font)| Some((name, font.get_font_encoding(doc).ok()?)))
        .collect();
    let mut out = String::new();
    let mut font: Option<&lopdf::Encoding> = None;
    let mut height = None;
    let new_line = |out: &mut String| {
        if !out.is_empty() && !out.ends_with('\n') {
            out.push('\n');
        }
    };
    let show = |out: &mut String, font: Option<&lopdf::Encoding>, o: &Object| {
        if let (Some(font), Object::String(bytes, _)) = (font, o) {
            out.push_str(&Document::decode_text(font, bytes).unwrap_or_default());
        }
    };
    for op in &content.operations {
        let args = &op.operands;
        match op.operator.as_str() {
            "Tf" => font = args.first().and_then(|n| n.as_name().ok()).and_then(|n| encodings.get(n)),
            "T*" | "ET" => new_line(&mut out),
            "Td" | "TD" => {
                if args.get(1).and_then(obj_f64).is_some_and(|y| y != 0.0) {
                    new_line(&mut out);
                } else if !out.is_empty() && !out.ends_with(char::is_whitespace) {
                    out.push(' ');
                }
            }
            "Tm" => {
                let y = args.get(5).and_then(obj_f64);
                if y != height {
                    new_line(&mut out);
                    height = y;
                }
            }
            "Tj" => args.iter().for_each(|o| show(&mut out, font, o)),
            "'" | "\"" => {
                new_line(&mut out);
                args.iter().for_each(|o| show(&mut out, font, o));
            }
            "TJ" => {
                for o in args.first().and_then(|a| a.as_array().ok()).into_iter().flatten() {
                    // A wide gap between two parts is a space.
                    if obj_f64(o).is_some_and(|gap| gap < -200.0) && !out.ends_with(char::is_whitespace) {
                        out.push(' ');
                    }
                    show(&mut out, font, o);
                }
            }
            _ => {}
        }
    }
    out
}

/// The value of KEY for page ID: its own, or that of the nearest parent that has one.
fn inherited<'a>(doc: &'a Document, mut id: ObjectId, key: &[u8]) -> Option<&'a Object> {
    for _ in 0..32 {
        let dict = doc.get_dictionary(id).ok()?;
        if let Ok(value) = dict.get(key) {
            return doc.dereference(value).ok().map(|(_, o)| o);
        }
        id = dict.get(b"Parent").and_then(|o| o.as_reference()).ok()?;
    }
    None
}

fn page_geometry(doc: &Document, obj_id: ObjectId) -> (f64, f64, i64) {
    let mut w = 612.0;
    let mut h = 792.0;
    let mut rot = 0i64;
    // Both may be written once, at a parent of the pages.
    if let Some(r) = inherited(doc, obj_id, b"Rotate").and_then(|o| o.as_i64().ok()) {
        rot = r;
    }
    {
        if let Some(arr) = inherited(doc, obj_id, b"MediaBox").and_then(|o| o.as_array().ok()) {
            if arr.len() == 4 {
                let x0 = obj_f64(&arr[0]).unwrap_or(0.0);
                let y0 = obj_f64(&arr[1]).unwrap_or(0.0);
                let x1 = obj_f64(&arr[2]).unwrap_or(612.0);
                let y1 = obj_f64(&arr[3]).unwrap_or(792.0);
                w = (x1 - x0).abs().max(72.0);
                h = (y1 - y0).abs().max(72.0);
            }
        }
    }
    if rot.rem_euclid(180) == 90 {
        (h, w, rot)
    } else {
        (w, h, rot)
    }
}

fn obj_f64(o: &Object) -> Option<f64> {
    match o {
        Object::Integer(i) => Some(*i as f64),
        Object::Real(f) => Some(*f as f64),
        _ => None,
    }
}

fn escape_pdf_string(s: &str) -> String {
    s.chars()
        .map(|c| match c {
            '\\' => "\\\\".to_string(),
            '(' => "\\(".to_string(),
            ')' => "\\)".to_string(),
            c if c.is_ascii() && !c.is_control() => c.to_string(),
            _ => " ".to_string(),
        })
        .collect()
}

/// Draw page PAGE (from 1) of the PDF in BYTES, WIDTH pixels wide.
/// Dark paper inverts the lightness and keeps the hues.
fn rasterize(bytes: Vec<u8>, page: usize, width: u32, dark_paper: bool) -> Result<image::RgbImage, String> {
    use hayro::hayro_interpret::InterpreterSettings;
    use hayro::hayro_syntax::Pdf;
    use hayro::vello_cpu::color::palette::css::WHITE;
    use hayro::{render, PixmapSettings, RenderCache, RenderSettings};

    let draw = move || -> Result<image::RgbImage, String> {
        let pdf = Pdf::new(bytes).map_err(|e| format!("{e:?}"))?;
        let pages = pdf.pages();
        let page = pages.get(page - 1).ok_or("Page not found")?;
        let (w, h) = page.render_dimensions();
        if !(w > 0.0 && h > 0.0) {
            return Err("The page has no size".into());
        }
        // A very long page is drawn smaller rather than with a huge bitmap.
        let scale = (width as f32 / w).min(12_000.0 / h);
        let pixmap = render(
            page,
            &RenderCache::new(),
            &InterpreterSettings::default(),
            &RenderSettings::default(),
            &PixmapSettings { x_scale: scale, y_scale: scale, bg_color: WHITE },
        );
        let (pw, ph) = (pixmap.width() as u32, pixmap.height() as u32);
        let mut rgb = Vec::with_capacity((pw * ph * 3) as usize);
        for p in pixmap.data_as_u8_slice().chunks_exact(4) {
            let mut c = [p[0], p[1], p[2]];
            if dark_paper {
                let sum = *c.iter().max().unwrap() as i32 + *c.iter().min().unwrap() as i32;
                c = c.map(|v| (24 + (v as i32 + 255 - sum) * 206 / 255) as u8);
            }
            rgb.extend_from_slice(&c);
        }
        image::RgbImage::from_raw(pw, ph, rgb).ok_or_else(|| "The page has no size".into())
    };
    // Broken files must neither end the service nor its stack.
    std::thread::Builder::new()
        .stack_size(32 << 20)
        .spawn(draw)
        .map_err(|e| e.to_string())?
        .join()
        .unwrap_or_else(|_| Err("The page cannot be drawn".into()))
}

/// Keep the KEEP newest files of cache directory DIR.
pub fn trim_cache(dir: &Path, keep: usize) {
    let mut files: Vec<_> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
        .collect();
    files.sort();
    for (_, path) in files.iter().take(files.len().saturating_sub(keep)) {
        let _ = fs::remove_file(path);
    }
}

fn hash_bytes(bytes: &[u8]) -> u64 {
    let mut h: u64 = 14695981039346656037;
    for b in bytes {
        h ^= *b as u64;
        h = h.wrapping_mul(1099511628211);
    }
    h
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_pdf_create_inspect_rotate_extract_merge() {
        let dir = tempdir().unwrap();
        let p1 = dir.path().join("doc1.pdf");
        let p2 = dir.path().join("doc2.pdf");
        create_text_pdf(
            "Harbour Report",
            &[
                vec!["Harbour Report".into(), "The year in figures.".into()],
                vec!["Ships by month".into(), "Steady summer traffic.".into()],
            ],
            &p1,
        )
        .unwrap();
        create_text_pdf("Appendix", &[vec!["Appendix Notes".into()]], &p2).unwrap();

        let mut studio = PdfStudio::new();
        let ins = studio.inspect(&p1, "doc1.pdf").unwrap();
        assert_eq!(ins.page_count, 2);

        let rot = studio
            .edit(&p1, "doc1.pdf", "rotate", &serde_json::json!({"pages": [1], "degrees": 90}))
            .unwrap();
        assert_eq!(rot.pages[0].rotation, 90);
        assert!(rot.dirty && rot.can_undo);

        // Undo goes back to the file; after saving, undo is a change again.
        assert!(!studio.edit(&p1, "doc1.pdf", "undo", &serde_json::json!({})).unwrap().dirty);
        studio.edit(&p1, "doc1.pdf", "redo", &serde_json::json!({})).unwrap();
        assert!(!studio.edit(&p1, "doc1.pdf", "save", &serde_json::json!({})).unwrap().dirty);
        assert!(studio.edit(&p1, "doc1.pdf", "undo", &serde_json::json!({})).unwrap().dirty);

        let merged = dir.path().join("merged.pdf");
        let total = merge_files_to_pdf(&[p1, p2], &merged).unwrap();
        assert_eq!(total, 3);
    }

    #[test]
    fn pages_are_drawn() {
        let dir = tempdir().unwrap();
        let file = dir.path().join("a.pdf");
        create_text_pdf("A", &[vec!["Harbour Report".into(), "The year in figures.".into()]], &file).unwrap();
        let mut studio = PdfStudio::new();
        let cache = dir.path().join("cache");
        let ink = |v: &PdfPageView| {
            let img = image::open(&v.render_path).unwrap().to_luma8();
            let paper = img.get_pixel(0, 0)[0];
            (img.width(), paper, img.pixels().filter(|p| p[0].abs_diff(paper) > 90).count())
        };
        let light = studio.render_page(&file, "a.pdf", 1, false, 600, &cache).unwrap();
        assert_eq!(light.render_kind, "png");
        let (w, paper, marks) = ink(&light);
        assert!((598..=600).contains(&w) && paper == 255 && marks > 200, "{w} {paper} {marks}");
        let dark = studio.render_page(&file, "a.pdf", 1, true, 600, &cache).unwrap();
        let (_, paper, marks) = ink(&dark);
        assert!(paper < 40 && marks > 200, "{paper} {marks}");
        assert_ne!(light.render_path, dark.render_path);
        // A turned page is another picture, before it is saved too.
        studio.edit(&file, "a.pdf", "rotate", &serde_json::json!({"pages": [1], "degrees": 90})).unwrap();
        let turned = studio.render_page(&file, "a.pdf", 1, false, 600, &cache).unwrap();
        assert_ne!(light.render_path, turned.render_path);
        assert!(turned.width_pt > turned.height_pt);
        // Only the text, for terminals.
        let plain = studio.render_page(&file, "a.pdf", 1, false, 0, &cache).unwrap();
        assert_eq!(plain.render_kind, "text");
        assert!(plain.text.lines().any(|l| l == "The year in figures."), "{:?}", plain.text);
    }

    #[test]
    fn a_broken_file_is_an_error() {
        assert!(rasterize(b"%PDF-1.7 nonsense".to_vec(), 1, 300, false).is_err());
    }
}
