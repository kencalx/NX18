use anyhow::Result;
use clap::{Parser, Subcommand};
#[cfg(target_vendor = "apple")]
use nx18_ios_core::{
    cache_check, cartridge_macho, cms_sign, on_device_build, pack_ipa, pso_prep, shader_pack,
};
use nx18_ios_core::{
    ffi, mii_model, nso_scan, nx_format, pso_seed, romfs_subset, shader_tables, SOURCE_SHA,
};
use std::path::PathBuf;

#[derive(Parser)]
#[command(name = "nx18-fast", about = "Native build accelerator for NX 18")]
struct Cli {
    /// Print the 16-char source SHA-256 digest and exit
    #[arg(long)]
    source_sha: bool,

    #[command(subcommand)]
    cmd: Option<Cmd>,
}

#[derive(Subcommand)]
enum Cmd {
    /// Write a DMROMFS2/1 shader library image from a JSON spec (cas DB, old image, or files)
    #[cfg(target_vendor = "apple")]
    ShaderPack {
        #[arg(long)]
        spec: PathBuf,
    },
    /// Create a subset DMROMFS2 shader library image keeping app files
    #[cfg(target_vendor = "apple")]
    ShaderSubset {
        src: PathBuf,
        dst: PathBuf,
        #[arg(long = "skip-suffix")]
        skip_suffix: Vec<String>,
        #[arg(long)]
        no_compress: bool,
        #[arg(long, default_value_t = 3)]
        level: i32,
    },
    /// Parallel shader package indexing, hashing, and cache lookup
    #[cfg(target_vendor = "apple")]
    CacheCheck {
        #[arg(long)]
        spec: PathBuf,
    },
    /// Parallel c1_full.tsv and cb_extent.tsv generator
    ShaderTables {
        #[arg(long)]
        lib: PathBuf,
        #[arg(long)]
        c1_out: Option<PathBuf>,
        #[arg(long)]
        cb_out: Option<PathBuf>,
        #[arg(long, default_value = "cbuf")]
        kind_cbuf: String,
        #[arg(long, default_value = "sbuf")]
        kind_sbuf: String,
    },
    /// Parallel .metallib SHA-256 digest for pso_offline.py
    #[cfg(target_vendor = "apple")]
    PsoDigest {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        libs_json: PathBuf,
        #[arg(long)]
        out: PathBuf,
    },
    /// Single-pass parallel indexer of .metallib metadata/digests and .json reflections
    #[cfg(target_vendor = "apple")]
    PsoIndex {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        out: PathBuf,
    },
    /// Parallel by-name extraction of .metallib entries into a scratch pool
    #[cfg(target_vendor = "apple")]
    PsoExtract {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        names_json: PathBuf,
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Single-pass hash-indexed extraction of prewarm .metallib files
    #[cfg(target_vendor = "apple")]
    PsoMaterialize {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        want_json: PathBuf,
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Parallel Zip64 IPA packer with APFS clonefile reuse
    #[cfg(target_vendor = "apple")]
    PackIpa {
        out: PathBuf,
        #[arg(long, default_value = "")]
        store: String,
        #[arg(long)]
        skip: Vec<String>,
        #[arg(long = "skip-suffix")]
        skip_suffix: Vec<String>,
        #[arg(long)]
        no_reuse: bool,
        maps: Vec<String>,
    },
    /// Parallel AArch64 x18 candidate & special-instruction scanner for patch_nso.py
    NsoScan {
        #[arg(long)]
        image: PathBuf,
        #[arg(long)]
        ranges: String,
        #[arg(long)]
        out: PathBuf,
    },
    /// Zero-recompression RomFS.img (DMROMFS1/DMROMFS2) subsetter dropping listed guest paths
    RomfsSubset {
        src: PathBuf,
        drop_list: PathBuf,
        dst: PathBuf,
    },
    /// Emit a 16 KB page-aligned arm64-apple-ios MH_DYLIB game cartridge from a JSON spec
    #[cfg(target_vendor = "apple")]
    CartridgeDylib {
        #[arg(long)]
        spec: PathBuf,
    },
    /// Build a complete on-device Single-App Cartridge from a Switch .nx/.nsp/.xci/.nsz archive
    #[cfg(target_vendor = "apple")]
    BuildCartridge {
        #[arg(long)]
        spec: PathBuf,
    },
    /// Validate and inspect an NXFormat (.nx) archive without prod.keys
    InspectNx {
        nx: PathBuf,
        #[arg(long)]
        out: Option<PathBuf>,
        #[arg(long)]
        verify: bool,
    },
    /// Scan a Switch game folder or single .nsp/.xci/.nsz file to classify Base, Updates, and DLCs
    ScanPackages {
        source: PathBuf,
        #[arg(long)]
        keys: Option<PathBuf>,
        #[arg(long)]
        title_id: Option<String>,
        #[arg(long)]
        out: Option<PathBuf>,
    },
    /// Convert Switch .nsp/.xci/.nsz archives (+ optional updates & DLCs) into an NXFormat 0.2 (.nx) archive
    PackNx {
        #[arg(long)]
        spec: PathBuf,
        #[arg(long)]
        progress_json: bool,
    },
    /// Enrich an existing .nx archive with extra_tree_dir files and/or additional snapshots (generation + 1)
    EnrichNx {
        #[arg(long)]
        spec: PathBuf,
        #[arg(long)]
        progress_json: bool,
    },
    /// Extract optional nx18/ playable payload (manifest, media, cheats, versions) from an .nx archive
    ExtractPlayable {
        nx: PathBuf,
        #[arg(long)]
        out_dir: PathBuf,
        #[arg(long)]
        version: Option<String>,
    },
    /// Encode a signed .framework bundle into a compact public NXCSPAT2 detached signature delta (.nxcs)
    #[cfg(target_vendor = "apple")]
    EncodeNxcs {
        #[arg(long)]
        framework: PathBuf,
        #[arg(long, default_value = "xcode-team")]
        signed_mode: String,
        #[arg(long)]
        out: PathBuf,
        #[arg(long)]
        meta_out: Option<PathBuf>,
    },
    /// Extract and validate MiiModel (0100000000000802) 3D assets from a folder, .nca, .nsp, or firmware .zip
    ExtractMiiModel {
        #[arg(long)]
        source: PathBuf,
        #[arg(long)]
        keys: Option<PathBuf>,
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Extract and validate pure-descriptor nx18_pso/pso_user.tsv from a sealed .nx archive
    ExtractPsoSeed {
        nx_path: PathBuf,
        #[arg(long)]
        out: PathBuf,
    },
    /// Validate and deterministically merge one or more pure-descriptor PSO seed TSV files
    MergePsoSeed {
        #[arg(required = true)]
        inputs: Vec<PathBuf>,
        #[arg(long)]
        out: PathBuf,
    },
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    if cli.source_sha {
        println!("{SOURCE_SHA}");
        return Ok(());
    }
    let Some(cmd) = cli.cmd else {
        println!("nx18-fast {SOURCE_SHA} (zstd={})", ffi::has_zstd());
        return Ok(());
    };
    let _ncz_cache_guard = nx18_ios_core::nx_archive::NczCacheGuard;
    match cmd {
        #[cfg(target_vendor = "apple")]
        Cmd::ShaderPack { spec } => shader_pack::cmd_shader_pack(&spec),
        #[cfg(target_vendor = "apple")]
        Cmd::ShaderSubset {
            src,
            dst,
            skip_suffix,
            no_compress,
            level,
        } => shader_pack::cmd_shader_subset(&src, &dst, &skip_suffix, !no_compress, level),
        #[cfg(target_vendor = "apple")]
        Cmd::CacheCheck { spec } => cache_check::cmd_cache_check(&spec),
        Cmd::ShaderTables {
            lib,
            c1_out,
            cb_out,
            kind_cbuf,
            kind_sbuf,
        } => shader_tables::cmd_shader_tables(
            &lib,
            c1_out.as_deref(),
            cb_out.as_deref(),
            &kind_cbuf,
            &kind_sbuf,
        ),
        #[cfg(target_vendor = "apple")]
        Cmd::PsoDigest {
            msl,
            libs_json,
            out,
        } => pso_prep::cmd_pso_digest(&msl, &libs_json, &out),
        #[cfg(target_vendor = "apple")]
        Cmd::PsoIndex { msl, out } => pso_prep::cmd_pso_index(&msl, &out),
        #[cfg(target_vendor = "apple")]
        Cmd::PsoExtract {
            msl,
            names_json,
            out_dir,
        } => pso_prep::cmd_pso_extract(&msl, &names_json, &out_dir),
        #[cfg(target_vendor = "apple")]
        Cmd::PsoMaterialize {
            msl,
            want_json,
            out_dir,
        } => pso_prep::cmd_pso_materialize(&msl, &want_json, &out_dir),
        #[cfg(target_vendor = "apple")]
        Cmd::PackIpa {
            out,
            store,
            skip,
            skip_suffix,
            no_reuse,
            maps,
        } => pack_ipa::cmd_pack_ipa(&out, &store, &skip, &skip_suffix, no_reuse, &maps),
        Cmd::NsoScan { image, ranges, out } => nso_scan::cmd_nso_scan(&image, &ranges, &out),
        Cmd::RomfsSubset {
            src,
            drop_list,
            dst,
        } => romfs_subset::cmd_romfs_subset(&src, &drop_list, &dst),
        #[cfg(target_vendor = "apple")]
        Cmd::CartridgeDylib { spec } => cartridge_macho::cmd_cartridge_dylib(&spec),
        #[cfg(target_vendor = "apple")]
        Cmd::BuildCartridge { spec } => {
            let res = on_device_build::cmd_build_cartridge(&spec)?;
            println!(
                "built cartridge {} ({} v{}, mode={}, shaders={}) -> {}",
                res.title_id,
                res.name,
                res.version,
                res.storage_mode_used,
                res.shader_count,
                res.game_dir
            );
            Ok(())
        }
        Cmd::InspectNx { nx, out, verify } => {
            let info = match out {
                Some(p) => nx_format::inspect_nx_archive_to_json_ex(&nx, &p, verify)?,
                None => nx_format::inspect_nx_archive_ex(&nx, verify)?,
            };
            println!("{}", serde_json::to_string_pretty(&info)?);
            Ok(())
        }
        Cmd::ScanPackages {
            source,
            keys,
            title_id,
            out,
        } => {
            let info = match out {
                Some(p) => nx_format::scan_switch_packages_to_json(
                    &source,
                    keys.as_deref(),
                    title_id.as_deref(),
                    &p,
                )?,
                None => nx_format::scan_switch_packages_for_nx(
                    &source,
                    keys.as_deref(),
                    title_id.as_deref(),
                )?,
            };
            println!("{}", serde_json::to_string_pretty(&info)?);
            Ok(())
        }
        Cmd::PackNx {
            spec,
            progress_json,
        } => {
            use std::io::Write;
            let text = std::fs::read_to_string(&spec)?;
            let parsed: nx_format::ConvertToNxSpec = serde_json::from_str(&text)?;
            let outcome = nx_format::convert_archives_to_nx_detailed(&parsed, |tick| {
                if progress_json {
                    let mut obj = serde_json::Map::new();
                    obj.insert("ev".into(), serde_json::Value::from("progress"));
                    obj.insert("step".into(), serde_json::Value::from(tick.summary_step()));
                    obj.insert("frac".into(), serde_json::Value::from(tick.frac));
                    obj.insert("elapsed".into(), serde_json::Value::from(tick.elapsed_secs));
                    if let Some(d) = tick.done_bytes {
                        obj.insert("done".into(), serde_json::Value::from(d));
                        obj.insert("unit".into(), serde_json::Value::from("B"));
                    }
                    if let Some(t) = tick.total_bytes {
                        obj.insert("total".into(), serde_json::Value::from(t));
                    }
                    if let Some(r) = tick.rate_bps {
                        obj.insert("rate_bps".into(), serde_json::Value::from(r));
                    }
                    if let Some(e) = tick.eta_secs {
                        obj.insert("eta".into(), serde_json::Value::from(e));
                    }
                    if let Some(ref n) = tick.note {
                        if !n.is_empty() {
                            obj.insert("note".into(), serde_json::Value::from(n.as_str()));
                        }
                    }
                    if tick.unique_blocks > 0 {
                        obj.insert("blocks".into(), serde_json::Value::from(tick.unique_blocks));
                    }
                    if tick.dedup_saved_bytes > 0 {
                        obj.insert(
                            "dedup_saved_bytes".into(),
                            serde_json::Value::from(tick.dedup_saved_bytes),
                        );
                    }
                    println!("{}", serde_json::Value::Object(obj));
                    let _ = std::io::stdout().flush();
                }
            });
            match outcome {
                Ok(res) => {
                    if progress_json {
                        let ev = serde_json::json!({
                            "ev": "result",
                            "result": res,
                        });
                        println!("{ev}");
                        let _ = std::io::stdout().flush();
                    } else {
                        println!(
                            "packed .nx {} ({}, versions={}, dlcs={}, blocks={}, saved={} B) -> {}",
                            res.title_id,
                            res.name,
                            res.version_count,
                            res.dlc_count,
                            res.unique_blocks,
                            res.dedup_saved_bytes,
                            res.out_nx_path
                        );
                    }
                    Ok(())
                }
                Err(err) => {
                    if progress_json {
                        let ev = serde_json::json!({
                            "ev": "error",
                            "message": format!("{err:#}"),
                        });
                        println!("{ev}");
                        let _ = std::io::stdout().flush();
                    }
                    Err(err)
                }
            }
        }
        Cmd::EnrichNx {
            spec,
            progress_json,
        } => {
            use std::io::Write;
            let text = std::fs::read_to_string(&spec)?;
            let parsed: nx_format::EnrichNxSpec = serde_json::from_str(&text)?;
            let outcome = nx_format::enrich_nx_archive_detailed(&parsed, |tick| {
                if progress_json {
                    let mut obj = serde_json::Map::new();
                    obj.insert("ev".into(), serde_json::Value::from("progress"));
                    obj.insert("step".into(), serde_json::Value::from(tick.summary_step()));
                    obj.insert("frac".into(), serde_json::Value::from(tick.frac));
                    obj.insert("elapsed".into(), serde_json::Value::from(tick.elapsed_secs));
                    if let Some(d) = tick.done_bytes {
                        obj.insert("done".into(), serde_json::Value::from(d));
                        obj.insert("unit".into(), serde_json::Value::from("B"));
                    }
                    if let Some(t) = tick.total_bytes {
                        obj.insert("total".into(), serde_json::Value::from(t));
                    }
                    if let Some(r) = tick.rate_bps {
                        obj.insert("rate_bps".into(), serde_json::Value::from(r));
                    }
                    if let Some(e) = tick.eta_secs {
                        obj.insert("eta".into(), serde_json::Value::from(e));
                    }
                    if let Some(ref n) = tick.note {
                        if !n.is_empty() {
                            obj.insert("note".into(), serde_json::Value::from(n.as_str()));
                        }
                    }
                    if tick.unique_blocks > 0 {
                        obj.insert("blocks".into(), serde_json::Value::from(tick.unique_blocks));
                    }
                    if tick.dedup_saved_bytes > 0 {
                        obj.insert(
                            "dedup_saved_bytes".into(),
                            serde_json::Value::from(tick.dedup_saved_bytes),
                        );
                    }
                    println!("{}", serde_json::Value::Object(obj));
                    let _ = std::io::stdout().flush();
                }
            });
            match outcome {
                Ok(res) => {
                    if progress_json {
                        let ev = serde_json::json!({
                            "ev": "result",
                            "result": res,
                        });
                        println!("{ev}");
                        let _ = std::io::stdout().flush();
                    } else {
                        println!(
                            "enriched .nx (gen={}, added_blocks={}, extra_files={}, saved={} B) -> {}",
                            res.generation,
                            res.added_blocks,
                            res.extra_file_count,
                            res.dedup_saved_bytes,
                            res.nx_path
                        );
                    }
                    Ok(())
                }
                Err(err) => {
                    if progress_json {
                        let ev = serde_json::json!({
                            "ev": "error",
                            "message": format!("{err:#}"),
                        });
                        println!("{ev}");
                        let _ = std::io::stdout().flush();
                    }
                    Err(err)
                }
            }
        }
        Cmd::ExtractPlayable {
            nx,
            out_dir,
            version,
        } => {
            let manifest = nx_format::extract_nx_playable_payload(
                &nx,
                &out_dir,
                version.as_deref(),
            )?;
            println!("{}", serde_json::to_string_pretty(&manifest)?);
            Ok(())
        }
        #[cfg(target_vendor = "apple")]
        Cmd::EncodeNxcs {
            framework,
            signed_mode,
            out,
            meta_out,
        } => {
            let meta = cms_sign::encode_nxcspat2_from_framework(&framework, &signed_mode, &out)?;
            let json = serde_json::to_string_pretty(&meta)?;
            if let Some(mp) = meta_out {
                if let Some(parent) = mp.parent() {
                    if !parent.as_os_str().is_empty() {
                        std::fs::create_dir_all(parent)?;
                    }
                }
                std::fs::write(&mp, format!("{json}\n"))?;
            }
            println!("{json}");
            Ok(())
        }
        Cmd::ExtractMiiModel {
            source,
            keys,
            out_dir,
        } => {
            let report = mii_model::extract_mii_model_assets(&source, keys.as_deref(), &out_dir)?;
            println!("{}", serde_json::to_string_pretty(&report)?);
            Ok(())
        }
        Cmd::ExtractPsoSeed { nx_path, out } => {
            match nx_format::extract_pso_seed_from_nx(&nx_path)? {
                Some(text) => {
                    let rows = pso_seed::count_pso_rows(&text);
                    pso_seed::write_atomic_text(&out, &text)?;
                    println!(
                        "{}",
                        serde_json::json!({
                            "found": true,
                            "rows": rows,
                            "out_path": out.to_string_lossy(),
                        })
                    );
                }
                None => {
                    println!(
                        "{}",
                        serde_json::json!({
                            "found": false,
                            "rows": 0,
                            "out_path": serde_json::Value::Null,
                        })
                    );
                }
            }
            Ok(())
        }
        Cmd::MergePsoSeed { inputs, out } => {
            let first_bytes = std::fs::read(&inputs[0])?;
            let first_text = String::from_utf8(first_bytes)?;
            let (mut merged, mut total_rows, first_added) =
                pso_seed::validate_and_merge_pso_tsv("", &first_text)?;
            let mut added_rows = if inputs.len() == 1 {
                first_added
            } else {
                0
            };
            for inp in &inputs[1..] {
                let bytes = std::fs::read(inp)?;
                let text = String::from_utf8(bytes)?;
                let (next_merged, next_total, next_added) =
                    pso_seed::validate_and_merge_pso_tsv(&merged, &text)?;
                merged = next_merged;
                total_rows = next_total;
                added_rows += next_added;
            }
            pso_seed::write_atomic_text(&out, &merged)?;
            println!(
                "{}",
                serde_json::json!({
                    "total_rows": total_rows,
                    "added_rows": added_rows,
                    "out_path": out.to_string_lossy(),
                })
            );
            Ok(())
        }
    }
}
