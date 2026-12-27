use serde::Serialize;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Component, Path, PathBuf};
use zip::write::SimpleFileOptions;
use zip::{ZipArchive, ZipWriter};

pub const MAX_ENTRIES: usize = 5000;
pub const MAX_UNCOMPRESSED_BYTES: u64 = 256 * 1024 * 1024; // 256 MiB

#[derive(Debug, Clone, Serialize)]
pub struct ArchiveEntry {
    pub name: String,
    pub size: u64,
    pub compressed_size: u64,
    pub is_dir: bool,
}

fn sanitize_zip_rel(name: &str) -> Result<PathBuf, String> {
    let p = Path::new(name);
    let mut clean = PathBuf::new();
    for comp in p.components() {
        match comp {
            Component::Normal(seg) => clean.push(seg),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!("Unsafe archive entry path: {}", name));
            }
        }
    }
    if clean.as_os_str().is_empty() {
        return Err(format!("Empty archive entry path: {}", name));
    }
    Ok(clean)
}

pub fn list_zip(zip_path: &Path) -> Result<Vec<ArchiveEntry>, String> {
    let f = File::open(zip_path).map_err(|e| format!("Open zip failed: {}", e))?;
    let mut arch = ZipArchive::new(f).map_err(|e| format!("Invalid zip: {}", e))?;
    if arch.len() > MAX_ENTRIES {
        return Err(format!("Archive exceeds {} entry limit", MAX_ENTRIES));
    }
    let mut out = Vec::with_capacity(arch.len());
    for i in 0..arch.len() {
        let entry = arch.by_index(i).map_err(|e| e.to_string())?;
        out.push(ArchiveEntry {
            name: entry.name().to_string(),
            size: entry.size(),
            compressed_size: entry.compressed_size(),
            is_dir: entry.is_dir(),
        });
    }
    Ok(out)
}

pub fn create_zip(sources: &[PathBuf], dest_zip: &Path) -> Result<usize, String> {
    if let Some(parent) = dest_zip.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let file = File::create(dest_zip).map_err(|e| e.to_string())?;
    let mut writer = ZipWriter::new(file);
    let opts = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    let mut count = 0usize;

    for src in sources {
        let base_name = src
            .file_name()
            .ok_or_else(|| format!("Invalid source path: {}", src.display()))?;
        add_path_recursive(&mut writer, src, Path::new(base_name), opts, &mut count)?;
    }

    writer.finish().map_err(|e| e.to_string())?;
    Ok(count)
}

fn add_path_recursive(
    writer: &mut ZipWriter<File>,
    src: &Path,
    rel: &Path,
    opts: SimpleFileOptions,
    count: &mut usize,
) -> Result<(), String> {
    if *count >= MAX_ENTRIES {
        return Err(format!("Exceeded max archive entries ({})", MAX_ENTRIES));
    }
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if src.is_dir() {
        writer
            .add_directory(format!("{}/", rel_str.trim_end_matches('/')), opts)
            .map_err(|e| e.to_string())?;
        *count += 1;
        for entry in fs::read_dir(src).map_err(|e| e.to_string())? {
            let entry = entry.map_err(|e| e.to_string())?;
            let child = entry.path();
            let child_rel = rel.join(entry.file_name());
            add_path_recursive(writer, &child, &child_rel, opts, count)?;
        }
    } else if src.is_file() {
        writer.start_file(&rel_str, opts).map_err(|e| e.to_string())?;
        let mut f = File::open(src).map_err(|e| e.to_string())?;
        io::copy(&mut f, writer).map_err(|e| e.to_string())?;
        *count += 1;
    }
    Ok(())
}

pub fn extract_zip(zip_path: &Path, dest_dir: &Path) -> Result<usize, String> {
    fs::create_dir_all(dest_dir).map_err(|e| e.to_string())?;
    let f = File::open(zip_path).map_err(|e| format!("Open zip failed: {}", e))?;
    let mut arch = ZipArchive::new(f).map_err(|e| format!("Invalid zip: {}", e))?;
    if arch.len() > MAX_ENTRIES {
        return Err(format!("Archive exceeds {} entry limit", MAX_ENTRIES));
    }

    let mut total_bytes: u64 = 0;
    let mut extracted = 0usize;

    for i in 0..arch.len() {
        let mut entry = arch.by_index(i).map_err(|e| e.to_string())?;
        let clean_rel = sanitize_zip_rel(entry.name())?;
        let target = dest_dir.join(&clean_rel);

        if entry.is_dir() {
            fs::create_dir_all(&target).map_err(|e| e.to_string())?;
            continue;
        }
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
        let mut out = File::create(&target).map_err(|e| e.to_string())?;
        let mut buf = [0u8; 8192];
        loop {
            let n = entry.read(&mut buf).map_err(|e| e.to_string())?;
            if n == 0 {
                break;
            }
            total_bytes = total_bytes.saturating_add(n as u64);
            if total_bytes > MAX_UNCOMPRESSED_BYTES {
                return Err(format!(
                    "Archive uncompressed data exceeds {} byte limit",
                    MAX_UNCOMPRESSED_BYTES
                ));
            }
            out.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        }
        extracted += 1;
    }
    Ok(extracted)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_zip_roundtrip_and_zipslip_rejection() {
        let dir = tempdir().unwrap();
        let src_file = dir.path().join("hello.txt");
        fs::write(&src_file, "hello emacs os").unwrap();
        let zip_path = dir.path().join("bundle.zip");

        let count = create_zip(&[src_file], &zip_path).unwrap();
        assert_eq!(count, 1);

        let entries = list_zip(&zip_path).unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "hello.txt");

        let out_dir = dir.path().join("out");
        let extracted = extract_zip(&zip_path, &out_dir).unwrap();
        assert_eq!(extracted, 1);
        assert_eq!(fs::read_to_string(out_dir.join("hello.txt")).unwrap(), "hello emacs os");

        assert!(sanitize_zip_rel("../evil.txt").is_err());
        assert!(sanitize_zip_rel("/etc/passwd").is_err());
    }
}
