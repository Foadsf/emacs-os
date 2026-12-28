use sha2::{Digest, Sha256};
use std::env;
use std::fs;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=EMACS_OS_BUNDLE_TAR_GZ");
    println!("cargo:rerun-if-changed=app.rc");
    println!("cargo:rerun-if-changed=app.manifest");
    // Icon and manifest; does nothing unless the target is Windows.
    embed_resource::compile_for("app.rc", ["emacs-os-launcher"], embed_resource::NONE)
        .manifest_required()
        .unwrap();
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let dest = out_dir.join("embedded_bundle.rs");

    if let Ok(bundle_path) = env::var("EMACS_OS_BUNDLE_TAR_GZ") {
        let p = PathBuf::from(&bundle_path);
        println!("cargo:rerun-if-changed={}", p.display());
        let bytes = fs::read(&p).expect("Failed to read EMACS_OS_BUNDLE_TAR_GZ");
        let mut h = Sha256::new();
        h.update(&bytes);
        let digest = format!("{:x}", h.finalize());
        let abs = fs::canonicalize(&p).unwrap_or(p);
        let code = format!(
            "pub const HAS_EMBEDDED_BUNDLE: bool = true;\npub const BUNDLE_SHA256: &str = {:?};\npub const BUNDLE_BYTES: &[u8] = include_bytes!({:?});\n",
            digest,
            abs.to_string_lossy()
        );
        fs::write(&dest, code).unwrap();
    } else {
        let code = "pub const HAS_EMBEDDED_BUNDLE: bool = false;\npub const BUNDLE_SHA256: &str = \"\";\npub const BUNDLE_BYTES: &[u8] = &[];\n";
        fs::write(&dest, code).unwrap();
    }
}
