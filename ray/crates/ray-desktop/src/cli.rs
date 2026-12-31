//! Headless CLI subcommands for NX18 Ray Desktop (Windows & Linux).

use crate::settings::RaySettings;
use anyhow::Result;
use clap::{Parser, Subcommand};
use nx18_ray_core::beam_server;
use nx18_ray_core::builder::{self, BuildJob, BuildMode, ExtraMediaSpec};
use nx18_ray_core::profile::Nx18Profile;
use nx18_ray_core::social::SocialService;
use std::path::PathBuf;

#[derive(Parser, Debug)]
#[command(
    name = "nx18-ray",
    version,
    about = "NX18 Ray — Virtual Cart Builder & Tools, Beam Stream client, and NX18 Profile & Friends"
)]
pub struct Cli {
    #[command(subcommand)]
    pub cmd: Option<Command>,
}

#[derive(Subcommand, Debug)]
pub enum Command {
    /// Scan Switch game files or folders (.nsp/.xci/.nsz/.xcz/.nup/Dump Folder)
    Scan {
        paths: Vec<PathBuf>,
        #[arg(long)]
        keys: Option<PathBuf>,
        #[arg(long)]
        json: bool,
    },
    /// Build an NX18-exclusive (N18C) Virtual Cart (.nx) for NX18 X3 (macOS & iOS)
    Build {
        base: PathBuf,
        #[arg(long = "update")]
        updates: Vec<PathBuf>,
        #[arg(long = "dlc")]
        dlcs: Vec<PathBuf>,
        #[arg(short, long)]
        out: PathBuf,
        #[arg(long)]
        keys: Option<PathBuf>,
        #[arg(long)]
        title_id: Option<String>,
        #[arg(long)]
        program_index: Option<u32>,
        #[arg(long)]
        data_only: bool,
        #[arg(long)]
        no_zstd: bool,
        #[arg(long)]
        art: Option<PathBuf>,
        #[arg(long)]
        logo: Option<PathBuf>,
        #[arg(long)]
        icon: Option<PathBuf>,
        #[arg(long)]
        manual: Option<PathBuf>,
        #[arg(long = "cheat")]
        cheats: Vec<PathBuf>,
        #[arg(long)]
        json: bool,
    },
    /// Inspect or verify an NX18 Virtual Cart (.nx)
    Inspect {
        cart: PathBuf,
        #[arg(long)]
        verify: bool,
        #[arg(long)]
        json: bool,
    },
    /// Enrich an existing .nx Virtual Cart with updates, DLCs, media, or cheats
    Enrich {
        cart: PathBuf,
        #[arg(long = "update")]
        updates: Vec<PathBuf>,
        #[arg(long = "dlc")]
        dlcs: Vec<PathBuf>,
        #[arg(long)]
        keys: Option<PathBuf>,
        #[arg(long)]
        art: Option<PathBuf>,
        #[arg(long)]
        logo: Option<PathBuf>,
        #[arg(long)]
        icon: Option<PathBuf>,
        #[arg(long)]
        manual: Option<PathBuf>,
        #[arg(long = "cheat")]
        cheats: Vec<PathBuf>,
        #[arg(long)]
        no_zstd: bool,
        #[arg(long)]
        json: bool,
    },
    /// Split an .nx Virtual Cart into FAT32-safe parts (.nx.00, .nx.01, ...)
    Split {
        cart: PathBuf,
        #[arg(short, long)]
        out_dir: PathBuf,
        #[arg(long, default_value_t = 4_000_000_000u64)]
        chunk_bytes: u64,
    },
    /// Join FAT32 split parts (.nx.00, .nx.01, ...) back into an .nx archive
    Join {
        first_part: PathBuf,
        #[arg(short, long)]
        out: PathBuf,
    },
    /// Validate, merge, and embed a pure-descriptor PSO prewarm seed TSV into an .nx Virtual Cart
    EmbedPso {
        cart: PathBuf,
        pso: PathBuf,
        #[arg(long)]
        json: bool,
    },
    /// Extract the embedded PSO prewarm seed TSV (nx18_pso/pso_user.tsv) from an .nx Virtual Cart
    ExtractPso {
        cart: PathBuf,
        #[arg(short, long)]
        out: PathBuf,
        #[arg(long)]
        json: bool,
    },
    /// Serve sealed N18C Virtual Carts (.nx) to Mac/iOS NX 18 Beam over LAN
    Serve {
        dir: PathBuf,
        #[arg(long, default_value_t = 4818)]
        port: u16,
    },
    /// Show current NX18 Ray profile and Friend Code
    Profile,
    /// List NX18 friends and pending requests
    Friends,
}

pub fn run_command(cmd: Command) -> Result<()> {
    match cmd {
        Command::Scan { paths, keys, json } => {
            let games = builder::scan_sources(&paths, keys.as_deref())?;
            if json {
                println!("{}", serde_json::to_string_pretty(&games)?);
            } else {
                for g in &games {
                    println!(
                        "{} [{}] ({}) | base={} updates={} dlcs={}",
                        g.name,
                        g.title_id,
                        if g.is_switch2 { "Switch 2" } else { "Switch 1" },
                        if g.base.is_some() { "yes" } else { "no" },
                        g.updates.len(),
                        g.dlcs.len(),
                    );
                }
            }
            Ok(())
        }
        Command::Build {
            base, updates, dlcs, out, keys, title_id, program_index, data_only, no_zstd,
            art, logo, icon, manual, cheats, json,
        } => {
            let rep = builder::build_virtual_cart(
                &BuildJob {
                    base_path: base,
                    update_paths: updates,
                    dlc_paths: dlcs,
                    title_id,
                    program_index,
                    prod_keys_path: keys,
                    out_nx_path: out,
                    mode: if data_only { BuildMode::DataOnly } else { BuildMode::PlayableCodeAndData },
                    compress_zstd: !no_zstd,
                    extras: ExtraMediaSpec {
                        art_path: art,
                        logo_path: logo,
                        icon_path: icon,
                        manual_pdf_path: manual,
                        cheat_files: cheats,
                    },
                },
                |step, f| {
                    if !json {
                        eprint!("\r[{:3.0}%] {step:<48}", f * 100.0);
                    }
                },
            )?;
            if !json {
                eprintln!();
                println!("Built {} [{}] -> {} ({} bytes, N18C sealed={})", rep.name, rep.title_id, rep.out_nx_path, rep.archive_size, rep.is_nx18_sealed);
            } else {
                println!("{}", serde_json::to_string_pretty(&rep)?);
            }
            Ok(())
        }
        Command::Inspect { cart, verify, json } => {
            if verify {
                let r = builder::verify_nx_integrity(&cart)?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&r)?);
                } else {
                    println!("{}", r.summary);
                }
                if !r.ok {
                    anyhow::bail!("Integrity verification failed");
                }
                return Ok(());
            }
            let insp = nx18_ios_core::nx_format::inspect_nx_archive_ex(&cart, false)?;
            println!("{}", serde_json::to_string_pretty(&insp)?);
            Ok(())
        }
        Command::Enrich {
            cart, updates, dlcs, keys, art, logo, icon, manual, cheats, no_zstd, json,
        } => {
            let res = builder::enrich_cart(
                &cart,
                &updates,
                &dlcs,
                keys.as_deref(),
                &ExtraMediaSpec {
                    art_path: art,
                    logo_path: logo,
                    icon_path: icon,
                    manual_pdf_path: manual,
                    cheat_files: cheats,
                },
                !no_zstd,
                |step, f| {
                    if !json {
                        eprint!("\r[{:3.0}%] {step:<48}", f * 100.0);
                    }
                },
            )?;
            if !json {
                eprintln!();
            }
            println!("{}", serde_json::to_string_pretty(&res)?);
            Ok(())
        }
        Command::Split { cart, out_dir, chunk_bytes } => {
            let parts = builder::split_nx_for_fat32(&cart, &out_dir, chunk_bytes, |s, f| {
                eprint!("\r[{:3.0}%] {s:<40}", f * 100.0);
            })?;
            eprintln!();
            println!("Created {} split parts in {}", parts.len(), out_dir.display());
            Ok(())
        }
        Command::Join { first_part, out } => {
            let bytes = builder::join_split_nx(&first_part, &out, |s, f| {
                eprint!("\r[{:3.0}%] {s:<40}", f * 100.0);
            })?;
            eprintln!();
            println!("Joined {bytes} bytes -> {}", out.display());
            Ok(())
        }
        Command::EmbedPso { cart, pso, json } => {
            let res = builder::embed_pso_seed_into_nx(&cart, &pso)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&res)?);
            } else {
                println!(
                    "Embedded PSO seed into {} ({} total row(s), {} added, N18C sealed).",
                    res.nx_path, res.pso_seed_rows, res.pso_added_rows
                );
            }
            Ok(())
        }
        Command::ExtractPso { cart, out, json } => {
            let (found, rows) = builder::extract_pso_seed_to_file(&cart, &out)?;
            if json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "found": found,
                        "rows": rows,
                        "out_path": out.to_string_lossy(),
                    }))?
                );
            } else if found {
                println!("Extracted {rows} PSO seed row(s) -> {}", out.display());
            } else {
                println!("No embedded PSO seed (nx18_pso/pso_user.tsv) found in {}.", cart.display());
            }
            Ok(())
        }
        Command::Serve { dir, port } => {
            let srv = beam_server::start_server(dir.clone(), port)?;
            println!("NX18 Ray Beam Link serving {} on http://{}:{}", dir.display(), srv.local_ip, srv.port);
            println!("Pairing Code: {}", srv.pairing_code());
            println!("Pairing URI : {}", srv.pairing_uri());
            loop {
                std::thread::sleep(std::time::Duration::from_secs(3600));
            }
        }
        Command::Profile => {
            let dir = RaySettings::data_dir();
            let settings = RaySettings::load();
            let prof = Nx18Profile::load(&dir);
            let soc = SocialService::load(&dir, Some(&settings.social_relay_url));
            let id = soc.identity(&prof.name)?;
            println!("Name       : {}", prof.name);
            println!("Friend Code: {}", id.friend_code);
            println!("Linked Mac : {}", if prof.linked_to_mac { prof.linked_mac_name.as_deref().unwrap_or("Yes") } else { "Standalone" });
            println!("Relay      : {}", soc.relay_url);
            Ok(())
        }
        Command::Friends => {
            let dir = RaySettings::data_dir();
            let settings = RaySettings::load();
            let soc = SocialService::load(&dir, Some(&settings.social_relay_url));
            for f in &soc.state.friends {
                println!("{} [{}] {:?} / {:?}", f.display_name, f.friend_code, f.state, f.presence);
            }
            if soc.state.friends.is_empty() {
                println!("No friends yet. Add friends via Friend Code in the NX18 Ray app.");
            }
            Ok(())
        }
    }
}
