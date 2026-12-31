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

    let dmsh_hdr_path = manifest.join("../../gfx/nvn/dmsh_chain.h");
    println!("cargo:rerun-if-changed={}", dmsh_hdr_path.display());
    let dmsh_chain = if dmsh_hdr_path.is_file() {
        let hdr = fs::read_to_string(&dmsh_hdr_path).unwrap_or_else(|e| {
            panic!("failed to read {}: {e}", dmsh_hdr_path.display());
        });
        hdr.lines()
            .find_map(|line| {
                let rest = line.trim().strip_prefix("#define DMSH_CHAIN")?;
                let start = rest.find('"')?;
                let after = &rest[start + 1..];
                let end = after.find('"')?;
                Some(after[..end].to_string())
            })
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                panic!("failed to parse non-empty DMSH_CHAIN from {}", dmsh_hdr_path.display());
            })
    } else {
        println!(
            "cargo:warning=missing {}; building with empty NX18_DMSH_CHAIN",
            dmsh_hdr_path.display()
        );
        String::new()
    };
    println!("cargo:rustc-env=NX18_DMSH_CHAIN={dmsh_chain}");

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();

    if target_os == "macos" || target_os == "ios" {
        // Link Apple system libraries dynamically (available on both macOS and iOS).
        println!("cargo:rustc-link-lib=dylib=sqlite3");
        println!("cargo:rustc-link-lib=dylib=compression");
    }

    if target_os == "ios" {
        // On iOS, libzstd symbols are resolved at app link time by libnx18_ios_host.a
        // (which compiles dm/third_party/zstd). Never pass macOS Homebrew libzstd.a on iOS.
        println!("cargo:rustc-cfg=has_zstd");
    } else if target_os == "macos" {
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
    } else {
        // On Windows/non-Apple builder hosts, zstd-sys statically builds and links libzstd + zdict.
        println!("cargo:rustc-cfg=has_zstd");
    }
    println!("cargo::rustc-check-cfg=cfg(has_zstd)");
}
