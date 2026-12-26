mod cache_check;
mod ffi;
mod nso_scan;
mod pack_ipa;
mod par;
mod pso_prep;
mod romfs_img;
mod romfs_subset;
mod shader_pack;
mod shader_tables;

use anyhow::Result;
use clap::{Parser, Subcommand};
use std::path::PathBuf;

const SOURCE_SHA: &str = env!("NX18_FAST_SOURCE_SHA");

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
    ShaderPack {
        #[arg(long)]
        spec: PathBuf,
    },
    /// Create a subset DMROMFS2 shader library image keeping app files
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
    PsoDigest {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        libs_json: PathBuf,
        #[arg(long)]
        out: PathBuf,
    },
    /// Single-pass parallel indexer of .metallib metadata/digests and .json reflections
    PsoIndex {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        out: PathBuf,
    },
    /// Parallel by-name extraction of .metallib entries into a scratch pool
    PsoExtract {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        names_json: PathBuf,
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Single-pass hash-indexed extraction of prewarm .metallib files
    PsoMaterialize {
        #[arg(long)]
        msl: PathBuf,
        #[arg(long)]
        want_json: PathBuf,
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Parallel Zip64 IPA packer with APFS clonefile reuse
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
    match cmd {
        Cmd::ShaderPack { spec } => shader_pack::cmd_shader_pack(&spec),
        Cmd::ShaderSubset {
            src,
            dst,
            skip_suffix,
            no_compress,
            level,
        } => shader_pack::cmd_shader_subset(&src, &dst, &skip_suffix, !no_compress, level),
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
        Cmd::PsoDigest {
            msl,
            libs_json,
            out,
        } => pso_prep::cmd_pso_digest(&msl, &libs_json, &out),
        Cmd::PsoIndex { msl, out } => pso_prep::cmd_pso_index(&msl, &out),
        Cmd::PsoExtract {
            msl,
            names_json,
            out_dir,
        } => pso_prep::cmd_pso_extract(&msl, &names_json, &out_dir),
        Cmd::PsoMaterialize {
            msl,
            want_json,
            out_dir,
        } => pso_prep::cmd_pso_materialize(&msl, &want_json, &out_dir),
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
    }
}
