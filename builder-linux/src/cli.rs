//! Headless CLI subcommands for NX18 Builder for Linux.

use crate::pipeline::{self, BuildJob, BuildMode, ExtraMediaSpec};
use anyhow::Result;
use clap::{Parser, Subcommand};
use std::path::PathBuf;

#[derive(Parser, Debug)]
#[command(
    name = "nx18-builder",
    version,
    about = "NX18 Builder for Linux — build NX18-exclusive Virtual Carts (.nx) for NX18 X3 on macOS & iOS"
)]
pub struct Cli {
    #[command(subcommand)]
    pub cmd: Option<Command>,

    /// Optional game files or folders to preload in the GUI when no subcommand is given
    pub files: Vec<PathBuf>,
}

#[derive(Subcommand, Debug)]
pub enum Command {
    /// Scan Switch game files or folders (.nsp/.xci/.nsz/.xcz/.nup/Dump Folder)
    Scan {
        /// One or more files or folders to scan
        paths: Vec<PathBuf>,
        /// Path to prod.keys (required for encrypted NSP/XCI/NSZ/XCZ)
        #[arg(long)]
        keys: Option<PathBuf>,
        /// Output machine-readable JSON
        #[arg(long)]
        json: bool,
    },
    /// Build an NX18-exclusive (N18C) Virtual Cart (.nx) for NX18 X3 (macOS & iOS)
    Build {
        /// Base game archive (.nsp/.xci/.nsz/.xcz/.nup) or Dump Folder
        base: PathBuf,
        /// Optional update package(s)
        #[arg(long = "update")]
        updates: Vec<PathBuf>,
        /// Optional DLC package(s)
        #[arg(long = "dlc")]
        dlcs: Vec<PathBuf>,
        /// Output .nx Virtual Cart file path
        #[arg(short, long)]
        out: PathBuf,
        /// Path to prod.keys (required for encrypted NSP/XCI/NSZ/XCZ)
        #[arg(long)]
        keys: Option<PathBuf>,
        /// Override Title ID selection when multiple titles are present
        #[arg(long)]
        title_id: Option<String>,
        /// Fast Data-Only pack (skip AArch64 NSO/NRO rewriting and profile generation)
        #[arg(long)]
        data_only: bool,
        /// Store RAW blocks without Zstd compression
        #[arg(long)]
        no_zstd: bool,
        /// Optional custom key art (art.jpg)
        #[arg(long)]
        art: Option<PathBuf>,
        /// Optional custom logo (logo.png)
        #[arg(long)]
        logo: Option<PathBuf>,
        /// Optional custom icon (icon.png)
        #[arg(long)]
        icon: Option<PathBuf>,
        /// Optional manual PDF (manual.pdf)
        #[arg(long)]
        manual: Option<PathBuf>,
        /// Optional cheat text file(s)
        #[arg(long = "cheat")]
        cheats: Vec<PathBuf>,
        /// Output machine-readable JSON result
        #[arg(long)]
        json: bool,
    },
    /// Inspect and optionally verify (CRC-32C + SHA-256) an NX18 Virtual Cart (.nx)
    Inspect {
        /// Path to .nx Virtual Cart
        cart: PathBuf,
        /// Verify every block's 16 KiB CRC-32C slices and every file's SHA-256
        #[arg(long)]
        verify: bool,
        /// Output machine-readable JSON
        #[arg(long)]
        json: bool,
    },
    /// Enrich an existing .nx Virtual Cart with updates, DLCs, media, or cheats (upgrades legacy NXAR -> N18C)
    Enrich {
        /// Existing .nx Virtual Cart to update in-place
        cart: PathBuf,
        /// Optional additional update package(s)
        #[arg(long = "update")]
        updates: Vec<PathBuf>,
        /// Optional additional DLC package(s)
        #[arg(long = "dlc")]
        dlcs: Vec<PathBuf>,
        /// Path to prod.keys (required when adding encrypted NSP/XCI/NSZ/XCZ)
        #[arg(long)]
        keys: Option<PathBuf>,
        /// Optional custom key art (art.jpg)
        #[arg(long)]
        art: Option<PathBuf>,
        /// Optional custom logo (logo.png)
        #[arg(long)]
        logo: Option<PathBuf>,
        /// Optional custom icon (icon.png)
        #[arg(long)]
        icon: Option<PathBuf>,
        /// Optional manual PDF (manual.pdf)
        #[arg(long)]
        manual: Option<PathBuf>,
        /// Optional cheat text file(s)
        #[arg(long = "cheat")]
        cheats: Vec<PathBuf>,
        /// Store newly added blocks RAW without Zstd compression
        #[arg(long)]
        no_zstd: bool,
        /// Output machine-readable JSON result
        #[arg(long)]
        json: bool,
    },
    /// Serve sealed N18C Virtual Carts (.nx) to iOS NX 18 Beam over LAN via Beam Link
    Serve {
        /// Folder containing sealed .nx Virtual Carts
        dir: PathBuf,
        /// TCP port to listen on (0 picks a free port)
        #[arg(long, default_value_t = 4818)]
        port: u16,
    },
}

pub fn run_command(cmd: Command) -> Result<()> {
    match cmd {
        Command::Scan { paths, keys, json } => {
            let games = pipeline::scan_sources(&paths, keys.as_deref())?;
            if json {
                println!("{}", serde_json::to_string_pretty(&games)?);
            } else {
                for g in &games {
                    println!(
                        "{} [{}] ({}) | base={} updates={} dlcs={} profile={}",
                        g.name,
                        g.title_id,
                        if g.is_switch2 { "Switch 2" } else { "Switch 1" },
                        if g.base.is_some() { "yes" } else { "no" },
                        g.updates.len(),
                        g.dlcs.len(),
                        if g.has_known_profile { "registered" } else { "generic" },
                    );
                }
            }
            Ok(())
        }
        Command::Build {
            base,
            updates,
            dlcs,
            out,
            keys,
            title_id,
            data_only,
            no_zstd,
            art,
            logo,
            icon,
            manual,
            cheats,
            json,
        } => {
            let job = BuildJob {
                base_path: base,
                update_paths: updates,
                dlc_paths: dlcs,
                title_id,
                prod_keys_path: keys,
                out_nx_path: out,
                mode: if data_only {
                    BuildMode::DataOnly
                } else {
                    BuildMode::PlayableCodeAndData
                },
                compress_zstd: !no_zstd,
                extras: ExtraMediaSpec {
                    art_path: art,
                    logo_path: logo,
                    icon_path: icon,
                    manual_pdf_path: manual,
                    cheat_files: cheats,
                },
            };
            let mut last_step = String::new();
            let report = pipeline::build_virtual_cart(&job, |step, frac| {
                if !json && step != last_step {
                    eprintln!("[{:3.0}%] {step}", frac * 100.0);
                    last_step = step.to_string();
                }
            })?;
            if json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                println!(
                    "Built NX18-Exclusive (N18C) Virtual Cart: {} [{}]",
                    report.name, report.title_id
                );
                println!(
                    "  Output: {} ({}, logical {}, dedup saved {})",
                    report.out_nx_path,
                    pipeline::format_bytes(report.archive_size),
                    pipeline::format_bytes(report.logical_total_bytes),
                    pipeline::format_bytes(report.dedup_saved_bytes),
                );
                println!(
                    "  Versions: {}, DLCs: {}, Patched NSOs: {}, NROs: {}, Zstd: {}",
                    report.version_count,
                    report.dlc_count,
                    report.patched_modules.len(),
                    report.rewritten_nros,
                    if report.zstd_compressed { "yes" } else { "no" },
                );
            }
            Ok(())
        }
        Command::Inspect { cart, verify, json } => {
            let info = pipeline::inspect_cart(&cart, verify)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&info)?);
            } else {
                let seal = if info.is_nx18_sealed {
                    "N18C (NX18-Exclusive Seal)"
                } else {
                    "Legacy NXAR (unsealed)"
                };
                println!(
                    "Virtual Cart: {} | Format v{} | Gen {} | Seal: {}",
                    cart.display(),
                    info.format_version,
                    info.generation,
                    seal
                );
                println!(
                    "  Archive: {} | Logical: {} | Blocks: {} | Verified: {}",
                    pipeline::format_bytes(info.archive_size),
                    pipeline::format_bytes(info.total_logical_bytes),
                    info.unique_blocks,
                    if info.verified_integrity { "PASS (CRC-32C + SHA-256)" } else { "quick header/hash check" }
                );
                for app in &info.applications {
                    println!(
                        "  Title: {} [{}] ({}) — {} version(s), {} DLC(s)",
                        app.name,
                        app.title_id,
                        if app.is_switch2 { "Switch 2" } else { "Switch 1" },
                        app.versions.len(),
                        app.dlcs.len()
                    );
                }
                if let Some(ref p) = info.playable_payload {
                    println!(
                        "  NX18 Payload: schema={}, chain={}, versions={}, media={}, cheats={}",
                        p.schema,
                        p.dmsh_chain,
                        p.versions.len(),
                        p.media_files.len(),
                        p.cheat_files.len()
                    );
                }
            }
            Ok(())
        }
        Command::Enrich {
            cart,
            updates,
            dlcs,
            keys,
            art,
            logo,
            icon,
            manual,
            cheats,
            no_zstd,
            json,
        } => {
            let extras = ExtraMediaSpec {
                art_path: art,
                logo_path: logo,
                icon_path: icon,
                manual_pdf_path: manual,
                cheat_files: cheats,
            };
            let mut last_step = String::new();
            let res = pipeline::enrich_cart(
                &cart,
                &updates,
                &dlcs,
                keys.as_deref(),
                &extras,
                !no_zstd,
                |step, frac| {
                    if !json && step != last_step {
                        eprintln!("[{:3.0}%] {step}", frac * 100.0);
                        last_step = step.to_string();
                    }
                },
            )?;
            if json {
                println!("{}", serde_json::to_string_pretty(&res)?);
            } else {
                println!(
                    "Updated NX18-Exclusive (N18C) Virtual Cart -> {} (gen={}, size={}, extra_files={})",
                    res.nx_path,
                    res.generation,
                    pipeline::format_bytes(res.archive_size),
                    res.extra_file_count,
                );
            }
            Ok(())
        }
        Command::Serve { dir, port } => {
            let handle = crate::beam_link::start_server(dir, port)?;
            println!(
                "NX18 Beam Link server listening on http://{}:{}",
                handle.local_ip, handle.port
            );
            println!("Serving {} sealed N18C Virtual Cart(s)", handle.game_count());
            println!("Pairing Code: {}", handle.pairing_code());
            println!("Deep Link:    {}", handle.pairing_uri());
            println!("Press Ctrl+C to stop.");
            loop {
                std::thread::sleep(std::time::Duration::from_secs(2));
                let _ = handle.refresh_catalog();
            }
        }
    }
}
