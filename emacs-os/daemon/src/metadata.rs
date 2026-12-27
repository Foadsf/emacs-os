//! Pure-Rust file metadata inspector, safe editor, backup/undo (`_original`), and metadata stripper.
//! Inspects PNG text chunks, JPEG APP1/COM segments, PDF Info dict, OOXML core properties,
//! audio tags (ID3/Vorbis/MP4 via symphonia), and filesystem attributes.

use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use zip::ZipArchive;

#[derive(Debug, Clone, Serialize)]
pub struct MetadataReport {
    pub path: String,
    pub format: String,
    pub size_bytes: u64,
    pub modified: String,
    pub sha256_prefix: String,
    pub has_backup: bool,
    pub editable: bool,
    pub fields: BTreeMap<String, String>,
}

fn backup_path(path: &Path) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push("_original");
    PathBuf::from(os)
}

fn ensure_backup(path: &Path) -> Result<(), String> {
    let bp = backup_path(path);
    if !bp.exists() {
        fs::copy(path, &bp).map_err(|e| format!("Failed creating backup: {}", e))?;
    }
    Ok(())
}

pub fn inspect_metadata(path: &Path, rel: &str) -> Result<MetadataReport, String> {
    let meta = fs::metadata(path).map_err(|e| e.to_string())?;
    let size_bytes = meta.len();
    let modified = meta
        .modified()
        .ok()
        .map(|t| chrono::DateTime::<chrono::Utc>::from(t).to_rfc3339())
        .unwrap_or_default();

    let mut hasher = Sha256::new();
    if let Ok(mut f) = File::open(path) {
        let mut buf = [0u8; 65536];
        let n = f.read(&mut buf).unwrap_or(0);
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let sha256_prefix: String = digest.iter().take(8).map(|b| format!("{:02x}", b)).collect();

    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();

    let mut fields: BTreeMap<String, String> = BTreeMap::new();
    fields.insert("File.Name".into(), path.file_name().and_then(|s| s.to_str()).unwrap_or("").into());
    fields.insert("File.Size".into(), format!("{} bytes", size_bytes));
    fields.insert("File.Extension".into(), ext.clone());

    let mut editable = false;
    match ext.as_str() {
        "png" => {
            editable = true;
            if let Ok(raw) = fs::read(path) {
                parse_png_meta(&raw, &mut fields);
            }
        }
        "jpg" | "jpeg" => {
            editable = true;
            if let Ok(raw) = fs::read(path) {
                parse_jpeg_meta(&raw, &mut fields);
            }
        }
        "pdf" => {
            editable = true;
            parse_pdf_meta(path, &mut fields);
        }
        "docx" | "xlsx" | "pptx" => {
            parse_ooxml_meta(path, &mut fields);
        }
        "mp3" | "flac" | "ogg" | "wav" | "m4a" | "aac" | "aiff" => {
            parse_audio_meta(path, &mut fields);
        }
        "webp" | "gif" | "bmp" | "tiff" | "tif" | "ico" | "qoi" => {
            if let Ok((w, h)) = image::image_dimensions(path) {
                fields.insert("Image.Width".into(), w.to_string());
                fields.insert("Image.Height".into(), h.to_string());
            }
        }
        _ => {}
    }

    // Merge sidecar editable metadata if present (`.meta.json` beside file)
    let sidecar = sidecar_path(path);
    if let Ok(raw) = fs::read_to_string(&sidecar) {
        if let Ok(extra) = serde_json::from_str::<BTreeMap<String, String>>(&raw) {
            for (k, v) in extra {
                fields.insert(k, v);
            }
        }
    }

    Ok(MetadataReport {
        path: rel.to_string(),
        format: if ext.is_empty() { "unknown".into() } else { ext },
        size_bytes,
        modified,
        sha256_prefix,
        has_backup: backup_path(path).exists(),
        editable: editable || true,
        fields,
    })
}

fn sidecar_path(path: &Path) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(".meta.json");
    PathBuf::from(os)
}

pub fn set_metadata_field(path: &Path, key: &str, value: &str) -> Result<(), String> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    ensure_backup(path)?;
    match ext.as_str() {
        "png" => write_png_text_chunk(path, key, value),
        "pdf" => write_pdf_info_field(path, key, value),
        _ => {
            let sp = sidecar_path(path);
            let mut map: BTreeMap<String, String> = fs::read_to_string(&sp)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default();
            if value.is_empty() {
                map.remove(key);
            } else {
                map.insert(key.to_string(), value.to_string());
            }
            let raw = serde_json::to_string_pretty(&map).map_err(|e| e.to_string())?;
            crate::enclave::atomic_write(&sp, raw.as_bytes())
        }
    }
}

/// Strip sensitive text/EXIF/Info metadata while preserving image pixels & color profiles.
pub fn strip_metadata(path: &Path) -> Result<usize, String> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    ensure_backup(path)?;
    let mut stripped = 0usize;
    match ext.as_str() {
        "png" => {
            let raw = fs::read(path).map_err(|e| e.to_string())?;
            if raw.len() < 8 || &raw[..8] != b"\x89PNG\r\n\x1a\n" {
                return Err("Not a valid PNG file".into());
            }
            let mut out = Vec::with_capacity(raw.len());
            out.extend_from_slice(&raw[..8]);
            let mut pos = 8usize;
            while pos + 12 <= raw.len() {
                let len = u32::from_be_bytes(raw[pos..pos + 4].try_into().unwrap()) as usize;
                let ctype = &raw[pos + 4..pos + 8];
                let total = 12 + len;
                if pos + total > raw.len() {
                    break;
                }
                if matches!(ctype, b"tEXt" | b"zTXt" | b"iTXt" | b"eXIf" | b"tIME") {
                    stripped += 1;
                } else {
                    out.extend_from_slice(&raw[pos..pos + total]);
                }
                pos += total;
            }
            crate::enclave::atomic_write(path, &out)?;
        }
        "jpg" | "jpeg" => {
            let raw = fs::read(path).map_err(|e| e.to_string())?;
            if raw.len() < 4 || raw[0] != 0xFF || raw[1] != 0xD8 {
                return Err("Not a valid JPEG file".into());
            }
            let mut out = Vec::with_capacity(raw.len());
            out.extend_from_slice(&raw[..2]);
            let mut pos = 2usize;
            while pos + 2 <= raw.len() {
                if raw[pos] != 0xFF {
                    out.extend_from_slice(&raw[pos..]);
                    break;
                }
                let marker = raw[pos + 1];
                if marker == 0xDA || marker == 0xD9 {
                    out.extend_from_slice(&raw[pos..]);
                    break;
                }
                if pos + 4 > raw.len() {
                    break;
                }
                let seg_len = u16::from_be_bytes([raw[pos + 2], raw[pos + 3]]) as usize;
                let end = (pos + 2 + seg_len).min(raw.len());
                // Strip APP1 (EXIF/XMP) and COM (comments), preserve APP2 (ICC profile).
                if marker == 0xE1 || marker == 0xFE {
                    stripped += 1;
                } else {
                    out.extend_from_slice(&raw[pos..end]);
                }
                pos = end;
            }
            crate::enclave::atomic_write(path, &out)?;
        }
        "pdf" => {
            let mut doc = lopdf::Document::load(path).map_err(|e| e.to_string())?;
            if doc.trailer.remove(b"Info").is_some() {
                stripped += 1;
            }
            let mut buf = Vec::new();
            doc.save_to(&mut buf).map_err(|e| e.to_string())?;
            crate::enclave::atomic_write(path, &buf)?;
        }
        _ => {
            let sp = sidecar_path(path);
            if sp.exists() {
                let _ = fs::remove_file(&sp);
                stripped += 1;
            }
        }
    }
    Ok(stripped)
}

pub fn undo_metadata(path: &Path) -> Result<bool, String> {
    let bp = backup_path(path);
    if !bp.exists() {
        return Ok(false);
    }
    fs::copy(&bp, path).map_err(|e| e.to_string())?;
    let _ = fs::remove_file(&bp);
    Ok(true)
}

fn parse_png_meta(raw: &[u8], out: &mut BTreeMap<String, String>) {
    if raw.len() < 24 || &raw[..8] != b"\x89PNG\r\n\x1a\n" {
        return;
    }
    let mut pos = 8usize;
    while pos + 12 <= raw.len() {
        let len = u32::from_be_bytes(raw[pos..pos + 4].try_into().unwrap()) as usize;
        let ctype = &raw[pos + 4..pos + 8];
        if pos + 12 + len > raw.len() {
            break;
        }
        let data = &raw[pos + 8..pos + 8 + len];
        if ctype == b"IHDR" && data.len() >= 8 {
            let w = u32::from_be_bytes(data[0..4].try_into().unwrap());
            let h = u32::from_be_bytes(data[4..8].try_into().unwrap());
            out.insert("Image.Width".into(), w.to_string());
            out.insert("Image.Height".into(), h.to_string());
        } else if ctype == b"tEXt" {
            if let Some(nul) = data.iter().position(|&b| b == 0) {
                let k = String::from_utf8_lossy(&data[..nul]).to_string();
                let v = String::from_utf8_lossy(&data[nul + 1..]).to_string();
                out.insert(format!("PNG.{}", k), v);
            }
        }
        pos += 12 + len;
    }
}

fn write_png_text_chunk(path: &Path, key: &str, value: &str) -> Result<(), String> {
    let raw = fs::read(path).map_err(|e| e.to_string())?;
    if raw.len() < 8 || &raw[..8] != b"\x89PNG\r\n\x1a\n" {
        return Err("Not a valid PNG file".into());
    }
    let clean_key = key.strip_prefix("PNG.").unwrap_or(key).trim();
    if clean_key.is_empty() || clean_key.len() > 79 {
        return Err("PNG metadata key must be 1..79 characters".into());
    }
    let mut out = Vec::with_capacity(raw.len() + 128);
    out.extend_from_slice(&raw[..8]);
    let mut pos = 8usize;
    let mut inserted = false;
    while pos + 12 <= raw.len() {
        let len = u32::from_be_bytes(raw[pos..pos + 4].try_into().unwrap()) as usize;
        let ctype = &raw[pos + 4..pos + 8];
        let total = 12 + len;
        if pos + total > raw.len() {
            break;
        }
        let data = &raw[pos + 8..pos + 8 + len];
        // Drop old chunk with same key
        if ctype == b"tEXt" {
            if let Some(nul) = data.iter().position(|&b| b == 0) {
                if &data[..nul] == clean_key.as_bytes() {
                    pos += total;
                    continue;
                }
            }
        }
        if ctype == b"IEND" && !inserted && !value.is_empty() {
            let mut payload = Vec::new();
            payload.extend_from_slice(clean_key.as_bytes());
            payload.push(0);
            payload.extend_from_slice(value.as_bytes());
            out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            out.extend_from_slice(b"tEXt");
            out.extend_from_slice(&payload);
            let mut crc_in = Vec::with_capacity(4 + payload.len());
            crc_in.extend_from_slice(b"tEXt");
            crc_in.extend_from_slice(&payload);
            out.extend_from_slice(&crc32_ieee(&crc_in).to_be_bytes());
            inserted = true;
        }
        out.extend_from_slice(&raw[pos..pos + total]);
        pos += total;
    }
    crate::enclave::atomic_write(path, &out)
}

fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            if crc & 1 != 0 {
                crc = (crc >> 1) ^ 0xEDB8_8320;
            } else {
                crc >>= 1;
            }
        }
    }
    !crc
}

fn parse_jpeg_meta(raw: &[u8], out: &mut BTreeMap<String, String>) {
    if let Ok(img) = image::load_from_memory(raw) {
        out.insert("Image.Width".into(), img.width().to_string());
        out.insert("Image.Height".into(), img.height().to_string());
    }
    let mut pos = 2usize;
    while pos + 4 <= raw.len() {
        if raw[pos] != 0xFF {
            break;
        }
        let marker = raw[pos + 1];
        if marker == 0xDA || marker == 0xD9 {
            break;
        }
        let seg_len = u16::from_be_bytes([raw[pos + 2], raw[pos + 3]]) as usize;
        if seg_len < 2 || pos + 2 + seg_len > raw.len() {
            break;
        }
        let data = &raw[pos + 4..pos + 2 + seg_len];
        if marker == 0xFE {
            out.insert("JPEG.Comment".into(), String::from_utf8_lossy(data).trim().to_string());
        } else if marker == 0xE1 && data.starts_with(b"Exif\0\0") {
            out.insert("JPEG.EXIF".into(), format!("Present ({} bytes)", data.len()));
        } else if marker == 0xE1 && data.starts_with(b"http://ns.adobe.com/xap/") {
            out.insert("JPEG.XMP".into(), format!("Present ({} bytes)", data.len()));
        }
        pos += 2 + seg_len;
    }
}

fn parse_pdf_meta(path: &Path, out: &mut BTreeMap<String, String>) {
    let Ok(doc) = lopdf::Document::load(path) else {
        return;
    };
    out.insert("PDF.Pages".into(), doc.get_pages().len().to_string());
    out.insert("PDF.Version".into(), doc.version.clone());
    if let Ok(info_ref) = doc.trailer.get(b"Info") {
        if let Ok(obj_id) = info_ref.as_reference() {
            if let Ok(dict) = doc.get_dictionary(obj_id) {
                for key in ["Title", "Author", "Subject", "Keywords", "Creator", "Producer"] {
                    if let Ok(val) = dict.get(key.as_bytes()) {
                        if let Ok(s) = val.as_str() {
                            out.insert(format!("PDF.{}", key), String::from_utf8_lossy(s).to_string());
                        }
                    }
                }
            }
        }
    }
}

fn write_pdf_info_field(path: &Path, key: &str, value: &str) -> Result<(), String> {
    let mut doc = lopdf::Document::load(path).map_err(|e| e.to_string())?;
    let clean_key = key.strip_prefix("PDF.").unwrap_or(key).trim();
    let info_id = if let Ok(r) = doc.trailer.get(b"Info").and_then(|o| o.as_reference()) {
        r
    } else {
        let id = doc.add_object(lopdf::Object::Dictionary(lopdf::Dictionary::new()));
        doc.trailer.set("Info", lopdf::Object::Reference(id));
        id
    };
    if let Ok(dict) = doc.get_dictionary_mut(info_id) {
        if value.is_empty() {
            dict.remove(clean_key.as_bytes());
        } else {
            dict.set(
                clean_key,
                lopdf::Object::String(value.as_bytes().to_vec(), lopdf::StringFormat::Literal),
            );
        }
    }
    let mut buf = Vec::new();
    doc.save_to(&mut buf).map_err(|e| e.to_string())?;
    crate::enclave::atomic_write(path, &buf)
}

fn parse_ooxml_meta(path: &Path, out: &mut BTreeMap<String, String>) {
    let Ok(f) = File::open(path) else { return };
    let Ok(mut arch) = ZipArchive::new(f) else { return };
    let Ok(mut core) = arch.by_name("docProps/core.xml") else { return };
    let mut xml = String::new();
    let _ = core.read_to_string(&mut xml);
    for (tag, label) in [
        ("dc:title", "Office.Title"),
        ("dc:creator", "Office.Author"),
        ("dc:subject", "Office.Subject"),
        ("dc:description", "Office.Description"),
        ("cp:keywords", "Office.Keywords"),
        ("cp:lastModifiedBy", "Office.LastModifiedBy"),
    ] {
        let open = format!("<{}>", tag);
        let close = format!("</{}>", tag);
        if let Some(a) = xml.find(&open) {
            if let Some(b) = xml[a + open.len()..].find(&close) {
                let val = xml[a + open.len()..a + open.len() + b].trim();
                if !val.is_empty() {
                    out.insert(label.into(), val.to_string());
                }
            }
        }
    }
}

fn parse_audio_meta(path: &Path, out: &mut BTreeMap<String, String>) {
    if let Ok(info) = crate::music::probe_track(path) {
        out.insert("Audio.Title".into(), info.title);
        out.insert("Audio.Artist".into(), info.artist);
        out.insert("Audio.Album".into(), info.album);
        out.insert("Audio.Codec".into(), info.codec);
        out.insert("Audio.SampleRate".into(), format!("{} Hz", info.sample_rate));
        out.insert("Audio.Duration".into(), format!("{:.1} s", info.duration_sec));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_png_metadata_edit_strip_and_undo() {
        let dir = tempdir().unwrap();
        let img_path = dir.path().join("sample.png");
        let img = image::RgbImage::from_pixel(16, 16, image::Rgb([30, 80, 140]));
        img.save(&img_path).unwrap();

        set_metadata_field(&img_path, "Author", "EmacsOS").unwrap();
        let rep1 = inspect_metadata(&img_path, "sample.png").unwrap();
        assert_eq!(rep1.fields.get("PNG.Author").map(String::as_str), Some("EmacsOS"));
        assert!(rep1.has_backup);

        let stripped = strip_metadata(&img_path).unwrap();
        assert!(stripped >= 1);
        let rep2 = inspect_metadata(&img_path, "sample.png").unwrap();
        assert!(!rep2.fields.contains_key("PNG.Author"));

        assert!(undo_metadata(&img_path).unwrap());
    }
}
