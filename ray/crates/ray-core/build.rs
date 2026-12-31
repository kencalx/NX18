use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn parse_dmsh_chain(header_text: &str) -> String {
    for line in header_text.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("#define") {
            let parts: Vec<&str> = rest.split_whitespace().collect();
            if parts.len() >= 2 && parts[0] == "DMSH_CHAIN" {
                return parts[1].trim_matches('"').to_string();
            }
        }
    }
    "unknown".to_string()
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let repo_root = manifest_dir.parent().unwrap().parent().unwrap().parent().unwrap();
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());

    let chain_header = repo_root.join("dm/gfx/nvn/dmsh_chain.h");
    println!("cargo:rerun-if-changed={}", chain_header.display());
    let chain = fs::read_to_string(&chain_header)
        .map(|s| parse_dmsh_chain(&s))
        .unwrap_or_else(|_| "unknown".to_string());
    println!("cargo:rustc-env=NX18_DMSH_CHAIN={chain}");

    let bundle_script = repo_root.join("dm/tools/bundle_ios_profiles.py");
    let sdk_patches_py = repo_root.join("dm/tools/sdk_patches.py");
    let game_py = repo_root.join("dm/games/game.py");
    let seed_json = repo_root.join("beam/ios/Resources/WidgetSeed/bundled_profiles.json");
    let games_dir = repo_root.join("dm/games");
    println!("cargo:rerun-if-changed={}", bundle_script.display());
    println!("cargo:rerun-if-changed={}", sdk_patches_py.display());
    println!("cargo:rerun-if-changed={}", game_py.display());
    println!("cargo:rerun-if-changed={}", games_dir.display());
    if games_dir.is_dir() {
        if let Ok(entries) = fs::read_dir(&games_dir) {
            for ent in entries.flatten() {
                let gdir = ent.path();
                if gdir.is_dir() {
                    for fname in ["game.tsv", "patches.py"] {
                        let f = gdir.join(fname);
                        if f.is_file() {
                            println!("cargo:rerun-if-changed={}", f.display());
                        }
                    }
                }
            }
        }
    }
    if seed_json.is_file() {
        println!("cargo:rerun-if-changed={}", seed_json.display());
    }

    let out_profiles = out_dir.join("bundled_profiles.json");
    if bundle_script.is_file() {
        let mut generated = false;
        let mut last_err = String::new();
        for py in ["python", "python3"] {
            match Command::new(py)
                .env("PYTHONDONTWRITEBYTECODE", "1")
                .arg("-B")
                .arg(&bundle_script)
                .arg("--out")
                .arg(&out_profiles)
                .status()
            {
                Ok(st) if st.success() && out_profiles.is_file() => {
                    generated = true;
                    break;
                }
                Ok(st) => {
                    last_err = format!("{py} exited with status {st}");
                }
                Err(e) => {
                    last_err = format!("{py}: {e}");
                }
            }
        }
        if !generated {
            panic!(
                "Failed to run {} to generate bundled_profiles.json ({last_err})",
                bundle_script.display()
            );
        }
    } else if seed_json.is_file() {
        fs::copy(&seed_json, &out_profiles).expect("copy bundled_profiles.json fallback");
    } else {
        fs::write(
            &out_profiles,
            r#"{"schema":1,"default_profile":{},"games":{},"sdk_cuts":{}}"#,
        )
        .expect("write minimal bundled_profiles.json");
    }

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if target_os == "macos" {
        for dir in ["/opt/homebrew/lib", "/usr/local/lib"] {
            if std::path::Path::new(dir).join("libzstd.a").is_file() {
                println!("cargo:rustc-link-search=native={dir}");
                println!("cargo:rustc-link-lib=static=zstd");
                break;
            }
        }
    }
}
