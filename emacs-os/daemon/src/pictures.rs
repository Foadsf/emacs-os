//! Pure-Rust Picture Viewer & Editor (PNG, JPEG, GIF, WebP, TIFF, BMP, ICO, TGA, PNM, QOI, SVG).
//! Supports folder prev/next navigation, GUI display cache, colored half blocks for terminals,
//! and stateful undo/redo image editing (crop, resize, rotate 90/180/270, flip, grayscale,
//! brightness, contrast, save, save-as format conversion).

use crate::pdf::{stamp, trim_cache, Stamp};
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
    pub tui_pixels: Vec<String>,
}

struct EditSession {
    current: DynamicImage,
    undo_stack: Vec<DynamicImage>,
    redo_stack: Vec<DynamicImage>,
    /// How many changes the file on disk has; None if it is not one of the undo steps.
    saved_at: Option<usize>,
    stamp: Stamp,
    /// Grows with every change.
    version: u64,
}

impl EditSession {
    fn open(path: &Path) -> Result<Self, String> {
        Ok(Self {
            current: open_upright(path)?,
            undo_stack: vec![],
            redo_stack: vec![],
            saved_at: Some(0),
            stamp: stamp(path),
            version: 0,
        })
    }

    fn dirty(&self) -> bool {
        self.saved_at != Some(self.undo_stack.len())
    }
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

    fn session(&mut self, path: &Path, rel: &str) -> Result<&mut EditSession, String> {
        // Read a file again that something else changed.
        if self.sessions.get(rel).is_some_and(|s| !s.dirty() && s.stamp != stamp(path)) {
            self.sessions.remove(rel);
        }
        if !self.sessions.contains_key(rel) {
            self.sessions.insert(rel.to_string(), EditSession::open(path)?);
        }
        Ok(self.sessions.get_mut(rel).unwrap())
    }

    /// Describe a picture and write a PNG of it to look at. TERMINAL is the size (columns, lines) to
    /// return it in as pixels, or (0, 0).
    pub fn inspect(
        &mut self,
        abs_path: &Path,
        rel_path: &str,
        files_root: &Path,
        cache_dir: &Path,
        terminal: (u32, u32),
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
                tui_pixels: vec![],
            });
        }

        let session = self.session(abs_path, &norm_rel)?;

        let (w, h) = session.current.dimensions();
        fs::create_dir_all(cache_dir).map_err(|e| e.to_string())?;
        // The name changes with the content: Emacs keeps pictures by their file name.
        let made = session
            .stamp
            .and_then(|(t, _)| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map_or(0, |d| d.as_millis());
        let preview_file = cache_dir.join(format!("{:016x}_{made}_{}.png", simple_hash(&norm_rel), session.version));
        if !preview_file.is_file() {
            // No larger than a screen.
            let shown = if w > 2560 || h > 1600 { session.current.thumbnail(2560, 1600) } else { session.current.clone() };
            let eight_bit = if shown.color().has_alpha() {
                DynamicImage::ImageRgba8(shown.to_rgba8())
            } else {
                DynamicImage::ImageRgb8(shown.to_rgb8())
            };
            eight_bit
                .save_with_format(&preview_file, ImageFormat::Png)
                .map_err(|e| format!("Preview write failed: {}", e))?;
            trim_cache(cache_dir, 40);
        }

        let tui_pixels = terminal_pixels(&session.current, terminal.0.min(200), terminal.1.min(100));

        Ok(PictureInfo {
            rel_path: norm_rel,
            name,
            format: ext.to_ascii_uppercase(),
            width: w,
            height: h,
            size_bytes: meta.len(),
            preview_path: preview_file.to_string_lossy().to_string(),
            is_svg: false,
            dirty: session.dirty(),
            can_undo: !session.undo_stack.is_empty(),
            can_redo: !session.redo_stack.is_empty(),
            siblings,
            sibling_index,
            tui_pixels,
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
        let session = self.session(abs_path, &norm_rel)?;
        session.version += 1;
        match op {
            "undo" => {
                let prev = session.undo_stack.pop().ok_or("Nothing to undo")?;
                session.redo_stack.push(session.current.clone());
                session.current = prev;
            }
            "redo" => {
                let next = session.redo_stack.pop().ok_or("Nothing to redo")?;
                session.undo_stack.push(session.current.clone());
                session.current = next;
            }
            "save" => {
                write_picture(&session.current, abs_path)?;
                session.saved_at = Some(session.undo_stack.len());
                session.stamp = stamp(abs_path);
            }
            "save_as" => {
                let dest_abs = args["dest_abs"]
                    .as_str()
                    .ok_or("Missing dest_abs")?;
                write_picture(&session.current, Path::new(dest_abs))?;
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
                // The saved state cannot be reached again from an earlier one.
                if session.saved_at.is_some_and(|n| n > session.undo_stack.len()) {
                    session.saved_at = None;
                }
                if session.undo_stack.len() >= 20 {
                    session.undo_stack.remove(0);
                    session.saved_at = session.saved_at.and_then(|n| n.checked_sub(1));
                }
                session.undo_stack.push(session.current.clone());
                session.redo_stack.clear();
                session.current = next;
            }
        }

        self.inspect(abs_path, rel_path, files_root, cache_dir, (0, 0))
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
    let tag = &raw[raw.find("<svg")?..];
    let tag = &tag[..tag.find('>')?];
    let value = |attr: &str| -> Option<&str> {
        let rest = tag.split_once(&format!(" {attr}="))?.1;
        let quote = rest.chars().next().filter(|c| matches!(c, '"' | '\''))?;
        rest[1..].split(quote).next()
    };
    let pixels = |v: &str| -> Option<u32> {
        let number: String = v.trim().chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
        // A share of the page is no size.
        (!v.contains('%')).then(|| number.parse::<f32>().ok().map(|n| n.round() as u32))?
    };
    let area: Vec<u32> = value("viewBox").unwrap_or("").split([' ', ',']).filter(|s| !s.is_empty()).filter_map(pixels).collect();
    let size = |attr: &str, i: usize, otherwise: u32| value(attr).and_then(pixels).or(area.get(i).copied()).unwrap_or(otherwise);
    Some((size("width", 2, 800), size("height", 3, 600)))
}

/// The picture for a terminal of COLS cells and ROWS lines: rows of pixels, each a string of six
/// hexadecimal digits per pixel. A cell shows two pixels, one above the other, so their number is even.
fn terminal_pixels(img: &DynamicImage, cols: u32, rows: u32) -> Vec<String> {
    let (w, h) = img.dimensions();
    if w == 0 || h == 0 || cols == 0 {
        return vec![];
    }
    let scale = (cols as f32 / w as f32).min(2.0 * rows.max(1) as f32 / h as f32).min(1.0);
    let small = img
        .resize_exact(
            ((w as f32 * scale).round() as u32).max(1),
            ((h as f32 * scale / 2.0).round() as u32).max(1) * 2,
            image::imageops::FilterType::Triangle,
        )
        .to_rgba8();
    small
        .rows()
        .map(|row| {
            row.map(|p| {
                // Transparent parts are middle gray, which light and dark drawings are both visible on.
                let c = |i: usize| ((p[i] as u32 * p[3] as u32 + 128 * (255 - p[3] as u32)) / 255) as u8;
                format!("{:02x}{:02x}{:02x}", c(0), c(1), c(2))
            })
            .collect()
        })
        .collect()
}

/// Read a picture the way up that its camera noted.
fn open_upright(path: &Path) -> Result<DynamicImage, String> {
    use image::ImageDecoder;
    let fail = |e: image::ImageError| format!("Cannot read this picture: {e}");
    let reader = image::ImageReader::open(path)
        .and_then(|r| r.with_guessed_format())
        .map_err(|e| e.to_string())?;
    let mut decoder = reader.into_decoder().map_err(fail)?;
    let turn = decoder.orientation().unwrap_or(image::metadata::Orientation::NoTransforms);
    let mut img = DynamicImage::from_decoder(decoder).map_err(fail)?;
    img.apply_orientation(turn);
    Ok(img)
}

/// Write IMG to PATH in the format of its extension.
fn write_picture(img: &DynamicImage, path: &Path) -> Result<(), String> {
    let format = ImageFormat::from_path(path).map_err(|e| e.to_string())?;
    let flat;
    let img = if matches!(format, ImageFormat::Jpeg | ImageFormat::Pnm | ImageFormat::Bmp) {
        // These have no transparency: put it on white.
        let mut rgba = img.to_rgba8();
        for p in rgba.pixels_mut() {
            let a = p[3] as u32;
            for i in 0..3 {
                p[i] = ((p[i] as u32 * a + 255 * (255 - a)) / 255) as u8;
            }
        }
        flat = DynamicImage::ImageRgb8(DynamicImage::ImageRgba8(rgba).to_rgb8());
        &flat
    } else {
        img
    };
    let mut bytes = std::io::Cursor::new(Vec::new());
    img.write_to(&mut bytes, format)
        .or_else(|_| {
            bytes = std::io::Cursor::new(Vec::new());
            DynamicImage::ImageRgba8(img.to_rgba8()).write_to(&mut bytes, format)
        })
        .map_err(|e| format!("Cannot write this kind of picture: {e}"))?;
    crate::enclave::atomic_write(path, bytes.get_ref())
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
        let info = studio.inspect(&p, "photo.png", &files, &cache, (0, 0)).unwrap();
        assert_eq!((info.width, info.height), (40, 20));

        let rot = studio
            .edit(&p, "photo.png", "rotate", &serde_json::json!({"degrees": 90}), &files, &cache)
            .unwrap();
        assert_eq!((rot.width, rot.height), (20, 40));
        assert!(rot.dirty && rot.can_undo);
        // Another picture has another file name, or Emacs keeps showing the first one.
        assert_ne!(rot.preview_path, info.preview_path);

        let undone = studio
            .edit(&p, "photo.png", "undo", &serde_json::json!({}), &files, &cache)
            .unwrap();
        assert_eq!((undone.width, undone.height), (40, 20));
        assert!(!undone.dirty);

        // A file that something else changed is read again.
        image::RgbImage::from_pixel(7, 9, image::Rgb([1, 2, 3])).save(&p).unwrap();
        let again = studio.inspect(&p, "photo.png", &files, &cache, (0, 0)).unwrap();
        assert_eq!((again.width, again.height), (7, 9));
    }

    #[test]
    fn terminals_get_colored_pixels() {
        let mut img = image::RgbaImage::from_pixel(40, 40, image::Rgba([255, 0, 0, 255]));
        for (_, y, p) in img.enumerate_pixels_mut() {
            if y >= 20 {
                *p = image::Rgba([0, 0, 255, 255]);
            }
        }
        let rows = terminal_pixels(&DynamicImage::ImageRgba8(img), 20, 30);
        assert_eq!((rows.len(), rows[0].len()), (20, 20 * 6));
        assert!(rows[0].starts_with("ff0000") && rows[19].starts_with("0000ff"));
        // As high as the lines allow, never larger than the picture.
        let tall = terminal_pixels(&DynamicImage::new_rgb8(100, 1000), 80, 10);
        assert_eq!((tall.len(), tall[0].len()), (20, 2 * 6));
        assert_eq!(terminal_pixels(&DynamicImage::new_rgb8(8, 8), 80, 30).len(), 8);
    }

    #[test]
    fn sizes_of_drawings() {
        let dir = tempdir().unwrap();
        let size = |text: &str| {
            let file = dir.path().join("a.svg");
            fs::write(&file, text).unwrap();
            parse_svg_dimensions(&file)
        };
        assert_eq!(size("<?xml version='1.0'?><svg width='300' height='200'/>"), Some((300, 200)));
        assert_eq!(size("<svg stroke-width=\"3\" width=\"12.6px\" height=\"8\"></svg>"), Some((13, 8)));
        assert_eq!(size("<svg width=\"100%\" viewBox=\"0 0 64 32\"></svg>"), Some((64, 32)));
    }

    #[test]
    fn transparent_pictures_can_become_jpeg() {
        let dir = tempdir().unwrap();
        let file = dir.path().join("a.jpg");
        write_picture(&DynamicImage::ImageRgba8(image::RgbaImage::from_pixel(8, 8, image::Rgba([0, 0, 0, 0]))), &file).unwrap();
        assert!(image::open(&file).unwrap().to_rgb8().get_pixel(4, 4)[0] > 250);
    }
}
