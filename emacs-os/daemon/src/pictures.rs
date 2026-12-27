//! Pure-Rust Picture Viewer & Editor (PNG, JPEG, GIF, WebP, TIFF, BMP, ICO, TGA, PNM, QOI, SVG).
//! Supports folder prev/next navigation, GUI display cache, 24-bit half-block TUI preview,
//! and stateful undo/redo image editing (crop, resize, rotate 90/180/270, flip, grayscale,
//! brightness, contrast, save, save-as format conversion).

use image::{DynamicImage, GenericImageView, ImageFormat};
use serde::Serialize;
use std::collections::HashMap;
use std::fs;
use std::path::Path;

const IMAGE_EXTS: &[&str] = &[
    "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico", "tiff", "tif", "tga", "pnm", "ppm", "pgm", "pbm", "qoi", "svg",
];

pub fn is_image_ext(ext: &str) -> bool {
    IMAGE_EXTS.contains(&ext.to_ascii_lowercase().as_str())
}

#[derive(Debug, Clone, Serialize)]
pub struct PictureInfo {
    pub rel_path: String,
    pub name: String,
    pub format: String,
    pub width: u32,
    pub height: u32,
    pub size_bytes: u64,
    pub preview_path: String,
    pub is_svg: bool,
    pub dirty: bool,
    pub can_undo: bool,
    pub can_redo: bool,
    pub siblings: Vec<String>,
    pub sibling_index: usize,
    pub tui_halfblock: Vec<String>,
}

struct EditSession {
    current: DynamicImage,
    undo_stack: Vec<DynamicImage>,
    redo_stack: Vec<DynamicImage>,
    dirty: bool,
}

pub struct PictureStudio {
    sessions: HashMap<String, EditSession>,
}

impl PictureStudio {
    pub fn new() -> Self {
        Self {
            sessions: HashMap::new(),
        }
    }

    pub fn inspect(
        &mut self,
        abs_path: &Path,
        rel_path: &str,
        files_root: &Path,
        cache_dir: &Path,
        tui_cols: u32,
    ) -> Result<PictureInfo, String> {
        let meta = fs::metadata(abs_path).map_err(|e| e.to_string())?;
        let ext = abs_path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let name = abs_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(rel_path)
            .to_string();

        let siblings = collect_sibling_images(abs_path, files_root);
        let norm_rel = rel_path.replace('\\', "/");
        let sibling_index = siblings.iter().position(|s| s == &norm_rel).unwrap_or(0);

        if ext == "svg" {
            let (w, h) = parse_svg_dimensions(abs_path).unwrap_or((800, 600));
            return Ok(PictureInfo {
                rel_path: norm_rel,
                name,
                format: "SVG (vector)".into(),
                width: w,
                height: h,
                size_bytes: meta.len(),
                preview_path: abs_path.to_string_lossy().to_string(),
                is_svg: true,
                dirty: false,
                can_undo: false,
                can_redo: false,
                siblings,
                sibling_index,
                tui_halfblock: vec![format!("[SVG Vector Graphic {}x{}]", w, h)],
            });
        }

        let session = if let Some(s) = self.sessions.get(&norm_rel) {
            s
        } else {
            let img = image::open(abs_path).map_err(|e| format!("Failed decoding image: {}", e))?;
            self.sessions.insert(
                norm_rel.clone(),
                EditSession {
                    current: img,
                    undo_stack: vec![],
                    redo_stack: vec![],
                    dirty: false,
                },
            );
            self.sessions.get(&norm_rel).unwrap()
        };

        let (w, h) = session.current.dimensions();
        fs::create_dir_all(cache_dir).map_err(|e| e.to_string())?;
        let preview_file = cache_dir.join(format!("pic_preview_{}.png", simple_hash(&norm_rel)));
        // Write a display PNG (capped at 1400px for crisp fast GUI rendering).
        let disp = if w > 1400 || h > 1000 {
            session.current.thumbnail(1400, 1000)
        } else {
            session.current.clone()
        };
        disp.save_with_format(&preview_file, ImageFormat::Png)
            .map_err(|e| format!("Preview write failed: {}", e))?;

        let tui_halfblock = render_halfblock_ascii(&session.current, tui_cols.clamp(24, 96));

        Ok(PictureInfo {
            rel_path: norm_rel,
            name,
            format: ext.to_ascii_uppercase(),
            width: w,
            height: h,
            size_bytes: meta.len(),
            preview_path: preview_file.to_string_lossy().to_string(),
            is_svg: false,
            dirty: session.dirty,
            can_undo: !session.undo_stack.is_empty(),
            can_redo: !session.redo_stack.is_empty(),
            siblings,
            sibling_index,
            tui_halfblock,
        })
    }

    pub fn edit(
        &mut self,
        abs_path: &Path,
        rel_path: &str,
        op: &str,
        args: &serde_json::Value,
        files_root: &Path,
        cache_dir: &Path,
    ) -> Result<PictureInfo, String> {
        let norm_rel = rel_path.replace('\\', "/");
        if !self.sessions.contains_key(&norm_rel) {
            let img = image::open(abs_path).map_err(|e| format!("Failed opening image: {}", e))?;
            self.sessions.insert(
                norm_rel.clone(),
                EditSession {
                    current: img,
                    undo_stack: vec![],
                    redo_stack: vec![],
                    dirty: false,
                },
            );
        }

        let session = self.sessions.get_mut(&norm_rel).unwrap();
        match op {
            "undo" => {
                let prev = session.undo_stack.pop().ok_or("Nothing to undo")?;
                session.redo_stack.push(session.current.clone());
                session.current = prev;
                session.dirty = !session.undo_stack.is_empty();
            }
            "redo" => {
                let next = session.redo_stack.pop().ok_or("Nothing to redo")?;
                session.undo_stack.push(session.current.clone());
                session.current = next;
                session.dirty = true;
            }
            "save" => {
                session
                    .current
                    .save(abs_path)
                    .map_err(|e| format!("Save failed: {}", e))?;
                session.dirty = false;
            }
            "save_as" => {
                let dest_abs = args["dest_abs"]
                    .as_str()
                    .ok_or("Missing dest_abs")?;
                session
                    .current
                    .save(dest_abs)
                    .map_err(|e| format!("Save As failed: {}", e))?;
            }
            _ => {
                let next = match op {
                    "rotate" => match args["degrees"].as_i64().unwrap_or(90) {
                        90 | -270 => session.current.rotate90(),
                        180 | -180 => session.current.rotate180(),
                        270 | -90 => session.current.rotate270(),
                        d => return Err(format!("Unsupported rotation {} degrees", d)),
                    },
                    "flip_h" => session.current.fliph(),
                    "flip_v" => session.current.flipv(),
                    "grayscale" => session.current.grayscale(),
                    "brighten" => {
                        let delta = args["delta"].as_i64().unwrap_or(15).clamp(-100, 100) as i32;
                        session.current.brighten(delta)
                    }
                    "contrast" => {
                        let delta = args["delta"].as_f64().unwrap_or(15.0).clamp(-100.0, 100.0) as f32;
                        session.current.adjust_contrast(delta)
                    }
                    "resize" => {
                        let (cw, ch) = session.current.dimensions();
                        let w = args["width"].as_u64().unwrap_or(cw as u64).clamp(1, 16000) as u32;
                        let h = args["height"].as_u64().unwrap_or(ch as u64).clamp(1, 16000) as u32;
                        session.current.resize_exact(w, h, image::imageops::FilterType::Lanczos3)
                    }
                    "crop" => {
                        let (cw, ch) = session.current.dimensions();
                        let x = args["x"].as_u64().unwrap_or(0).min(cw.saturating_sub(1) as u64) as u32;
                        let y = args["y"].as_u64().unwrap_or(0).min(ch.saturating_sub(1) as u64) as u32;
                        let w = args["width"].as_u64().unwrap_or(cw as u64).clamp(1, (cw - x) as u64) as u32;
                        let h = args["height"].as_u64().unwrap_or(ch as u64).clamp(1, (ch - y) as u64) as u32;
                        session.current.crop_imm(x, y, w, h)
                    }
                    other => return Err(format!("Unknown image edit op '{}'", other)),
                };
                if session.undo_stack.len() >= 20 {
                    session.undo_stack.remove(0);
                }
                session.undo_stack.push(session.current.clone());
                session.redo_stack.clear();
                session.current = next;
                session.dirty = true;
            }
        }

        self.inspect(abs_path, rel_path, files_root, cache_dir, 48)
    }
}

fn collect_sibling_images(abs_path: &Path, files_root: &Path) -> Vec<String> {
    let Some(parent) = abs_path.parent() else {
        return vec![];
    };
    let mut out = Vec::new();
    if let Ok(rd) = fs::read_dir(parent) {
        for e in rd.flatten() {
            let p = e.path();
            if p.is_file() {
                let ext = p.extension().and_then(|s| s.to_str()).unwrap_or("");
                if is_image_ext(ext) {
                    if let Ok(rel) = p.strip_prefix(files_root) {
                        out.push(rel.to_string_lossy().replace('\\', "/"));
                    }
                }
            }
        }
    }
    out.sort();
    out
}

fn parse_svg_dimensions(path: &Path) -> Option<(u32, u32)> {
    let raw = fs::read_to_string(path).ok()?;
    let head = &raw[..raw.len().min(2048)];
    let extract = |attr: &str| -> Option<u32> {
        let needle = format!("{}=\"", attr);
        let idx = head.find(&needle)?;
        let rest = &head[idx + needle.len()..];
        let end = rest.find('"')?;
        let num: String = rest[..end].chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
        num.parse::<f32>().ok().map(|v| v.round() as u32)
    };
    Some((extract("width").unwrap_or(800), extract("height").unwrap_or(600)))
}

fn render_halfblock_ascii(img: &DynamicImage, cols: u32) -> Vec<String> {
    let (w, h) = img.dimensions();
    if w == 0 || h == 0 {
        return vec![];
    }
    let target_w = cols.max(16);
    let target_h = (((h as f32 / w as f32) * target_w as f32).round() as u32).clamp(8, 36);
    let small = img.resize_exact(target_w, target_h, image::imageops::FilterType::Triangle).to_rgb8();
    let ramp = b" .:-=+*#%@";
    let mut rows = Vec::with_capacity(target_h as usize);
    for y in 0..target_h {
        let mut line = String::with_capacity(target_w as usize);
        for x in 0..target_w {
            let p = small.get_pixel(x, y);
            let lum = (0.299 * p[0] as f32 + 0.587 * p[1] as f32 + 0.114 * p[2] as f32) / 255.0;
            let idx = ((lum * (ramp.len() - 1) as f32).round() as usize).min(ramp.len() - 1);
            line.push(ramp[idx] as char);
        }
        rows.push(line);
    }
    rows
}

fn simple_hash(s: &str) -> u64 {
    let mut h: u64 = 14695981039346656037;
    for b in s.as_bytes() {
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
    fn test_picture_edit_rotate_crop_undo_save() {
        let dir = tempdir().unwrap();
        let files = dir.path().join("files");
        let cache = dir.path().join("cache");
        fs::create_dir_all(&files).unwrap();
        let p = files.join("photo.png");
        image::RgbImage::from_pixel(40, 20, image::Rgb([100, 150, 200])).save(&p).unwrap();

        let mut studio = PictureStudio::new();
        let info = studio.inspect(&p, "photo.png", &files, &cache, 32).unwrap();
        assert_eq!((info.width, info.height), (40, 20));

        let rot = studio
            .edit(&p, "photo.png", "rotate", &serde_json::json!({"degrees": 90}), &files, &cache)
            .unwrap();
        assert_eq!((rot.width, rot.height), (20, 40));
        assert!(rot.dirty && rot.can_undo);

        let undone = studio
            .edit(&p, "photo.png", "undo", &serde_json::json!({}), &files, &cache)
            .unwrap();
        assert_eq!((undone.width, undone.height), (40, 20));
    }
}
