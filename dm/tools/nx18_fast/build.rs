use sha2::{Digest, Sha256};
use std::fs;
use std::path::{Path, PathBuf};

fn collect_rs(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    for entry in rd.flatten() {
        let p = entry.path();
        if p.is_dir() {
            collect_rs(&p, out);
        } else if p.extension().and_then(|e| e.to_str()) == Some("rs") {
            out.push(p);
        }
    }
}

fn main() {
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=src");

    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let mut files = vec![manifest.join("Cargo.toml"), manifest.join("build.rs")];
    collect_rs(&manifest.join("src"), &mut files);
    files.sort_by(|a, b| {
        a.strip_prefix(&manifest)
            .unwrap()
            .cmp(b.strip_prefix(&manifest).unwrap())
    });

    let mut hasher = Sha256::new();
    for p in &files {
        let rel = p
            .strip_prefix(&manifest)
            .unwrap()
            .to_string_lossy()
            .replace('\\', "/");
        hasher.update(rel.as_bytes());
        hasher.update([0u8]);
        hasher.update(fs::read(p).unwrap_or_default());
        hasher.update([0u8]);
    }
    let hex: String = hasher.finalize().iter().take(8).map(|b| format!("{b:02x}")).collect();
    println!("cargo:rustc-env=NX18_FAST_SOURCE_SHA={hex}");

    // Link macOS system libsqlite3 dynamically (always available).
    println!("cargo:rustc-link-lib=dylib=sqlite3");

    // Link libzstd statically by absolute path so ld64 never picks libzstd.1.dylib from Homebrew.
    let static_candidates = [
        "/opt/homebrew/lib/libzstd.a",
        "/usr/local/lib/libzstd.a",
    ];
    let mut linked_zstd = false;
    for cand in static_candidates {
        let p = Path::new(cand);
        if p.is_file() {
            println!("cargo:rustc-link-arg={}", p.display());
            println!("cargo:rustc-cfg=has_zstd");
            linked_zstd = true;
            break;
        }
    }
    if !linked_zstd {
        println!("cargo:warning=libzstd.a not found; building without zstd support");
    }
    println!("cargo::rustc-check-cfg=cfg(has_zstd)");
}
