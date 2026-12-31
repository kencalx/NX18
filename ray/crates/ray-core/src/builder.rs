//! Core NX18 Virtual Cart builder pipeline for Windows.
//!
//! Produces NX18-exclusive `N18C` sealed `.nx` Virtual Carts strictly for NX18 X3 on
//! Apple Silicon (macOS M1–M5, iPad M3+, iPhone/iPad mini A20 / A20 Pro).
//! Single-pass Playable Code + Data mode stages rewritten AArch64 NSOs/NROs, game profiles,
//! optional media/cheats, and `nx18/manifest.json` before packing so multi-GB archives are
//! written only once.

use anyhow::{anyhow, bail, Context, Result};
use nx18_ios_core::nro_collect_rs;
use nx18_ios_core::nso_rewrite::{self, BundledProfiles};
use nx18_ios_core::nup_dump::{self, NupReader, NUP_NO_DIR};
use nx18_ios_core::nx_archive::{
    canonicalize_nso_modules, enumerate_switch_romfs, open_package, parse_cnmt_from_nca,
    read_control_nca, write_streaming_dmromfs1, BktrRomfsReader, CnmtInfo, NcaReader,
    NczCacheGuard, Pfs0Reader, ProdKeys, ReadAt, SwitchRomfsFile,
};
use nx18_ios_core::romfs_img::{RomfsImage, ALIGN, HEAD_SIZE, MAGIC1};
use nx18_ios_core::nx_format::{
    self, ConvertToNxResult, ConvertToNxSpec, EnrichNxResult, EnrichNxSpec, NxInspection,
    NxPlayableManifest, NxPlayableVersionInfo, ScannedPackageEntry, ScannedSwitchPackages,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

pub const DMSH_CHAIN: &str = env!("NX18_DMSH_CHAIN");
const EMBEDDED_PROFILES_JSON: &str =
    include_str!(concat!(env!("OUT_DIR"), "/bundled_profiles.json"));

static BUNDLED_PROFILES: OnceLock<Option<BundledProfiles>> = OnceLock::new();

pub fn bundled_profiles() -> Option<&'static BundledProfiles> {
    BUNDLED_PROFILES
        .get_or_init(|| serde_json::from_str::<BundledProfiles>(EMBEDDED_PROFILES_JSON).ok())
        .as_ref()
}

pub fn bundled_profile_count() -> usize {
    bundled_profiles().map(|b| b.games.len()).unwrap_or(0)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BuildMode {
    /// Data + Rewritten AArch64 NSOs/NROs + NX18 Profile + optional Media/Cheats (for Mac & iOS NX18 X3).
    PlayableCodeAndData,
    /// Fast Data-Only pack (+ optional Media/Cheats, no AArch64 NSO/NRO code rewriting).
    DataOnly,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ExtraMediaSpec {
    pub art_path: Option<PathBuf>,
    pub logo_path: Option<PathBuf>,
    pub icon_path: Option<PathBuf>,
    pub manual_pdf_path: Option<PathBuf>,
    pub cheat_files: Vec<PathBuf>,
}

impl ExtraMediaSpec {
    pub fn is_empty(&self) -> bool {
        self.art_path.is_none()
            && self.logo_path.is_none()
            && self.icon_path.is_none()
            && self.manual_pdf_path.is_none()
            && self.cheat_files.is_empty()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectedGame {
    pub title_id: String,
    pub name: String,
    pub publisher: String,
    pub is_switch2: bool,
    pub requires_keys: bool,
    pub has_known_profile: bool,
    pub base: Option<ScannedPackageEntry>,
    pub updates: Vec<ScannedPackageEntry>,
    pub dlcs: Vec<ScannedPackageEntry>,
    pub warnings: Vec<String>,
    #[serde(skip)]
    pub icon_bytes: Option<Vec<u8>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BuildJob {
    pub base_path: PathBuf,
    pub update_paths: Vec<PathBuf>,
    pub dlc_paths: Vec<PathBuf>,
    pub title_id: Option<String>,
    #[serde(default)]
    pub program_index: Option<u32>,
    pub prod_keys_path: Option<PathBuf>,
    pub out_nx_path: PathBuf,
    pub mode: BuildMode,
    pub compress_zstd: bool,
    pub extras: ExtraMediaSpec,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BuildReport {
    pub title_id: String,
    pub name: String,
    pub out_nx_path: String,
    pub archive_size: u64,
    pub logical_total_bytes: u64,
    pub version_count: usize,
    pub dlc_count: usize,
    pub unique_blocks: u64,
    pub dedup_saved_bytes: u64,
    pub zstd_compressed: bool,
    pub is_nx18_sealed: bool,
    pub mode: BuildMode,
    pub patched_modules: Vec<String>,
    pub rewritten_nros: usize,
    pub has_profile: bool,
}

pub fn sanitize_filename(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    for ch in name.chars() {
        if matches!(
            ch,
            '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*' | '\0'..='\x1f'
        ) {
            out.push(' ');
        } else {
            out.push(ch);
        }
    }
    let collapsed = out.split_whitespace().collect::<Vec<_>>().join(" ");
    let trimmed = collapsed.trim_matches(|c: char| c == '.' || c == ' ');
    if trimmed.is_empty() {
        "NX18_Game".to_string()
    } else {
        trimmed.chars().take(120).collect()
    }
}

pub fn format_bytes(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
    let b = bytes as f64;
    if b >= GIB {
        format!("{:.2} GiB", b / GIB)
    } else if b >= MIB {
        format!("{:.1} MiB", b / MIB)
    } else if b >= KIB {
        format!("{:.1} KiB", b / KIB)
    } else {
        format!("{bytes} B")
    }
}

fn utc_now_iso() -> String {
    // Civil date conversion from UNIX epoch seconds (Howard Hinnant algorithm) — zero extra deps.
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{min:02}:{sec:02}Z")
}

fn path_needs_keys(path: &Path) -> bool {
    if path.is_dir() {
        return !nup_dump::is_dump_folder(path);
    }
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    matches!(ext.as_str(), "nsp" | "xci" | "nsz" | "xcz")
}

/// Extract icon and publisher metadata from a scanned base/update package for UI preview.
fn extract_preview_meta(
    scanned: &ScannedSwitchPackages,
    prod_keys: Option<&Path>,
) -> (String, Option<Vec<u8>>) {
    let cand_path = scanned
        .updates
        .last()
        .or(scanned.base.as_ref())
        .map(|e| PathBuf::from(&e.path));
    let Some(p) = cand_path else {
        return (String::new(), None);
    };

    if p.is_dir() && nup_dump::is_dump_folder(&p) {
        if let Ok(ds) = nup_dump::scan_dump_folder(&p) {
            let ver_dir = ds
                .update_dirs
                .values()
                .next_back()
                .or(ds.base_dir.as_ref());
            if let Some(vd) = ver_dir {
                if let Some(ctrl) = nup_dump::read_dump_optional_control(vd) {
                    return (ctrl.publisher, ctrl.icon_jpg);
                }
            }
        }
        return (String::new(), None);
    }

    let ext = p
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    if ext == "nup" {
        if let Ok(nup) = NupReader::open(&p) {
            if let Ok(scan) = nup.scan(None) {
                let pkg_idx = scan
                    .update_pkgs
                    .values()
                    .next_back()
                    .copied()
                    .or(scan.base_pkg)
                    .or(scan.meta_fallback_pkg);
                if let Some(pi) = pkg_idx {
                    if let Ok(Some(ctrl)) = nup.package_control_meta(pi, scan.meta_fallback_pkg) {
                        return (ctrl.publisher, ctrl.icon_jpg);
                    }
                }
            }
        }
        return (String::new(), None);
    }

    if let Some(kp) = prod_keys {
        if let Ok(mut keys) = ProdKeys::from_file(kp) {
            let tmp_scratch = tempfile::Builder::new().prefix(".nx18_meta_").tempdir();
            if let Ok(scratch) = tmp_scratch {
                if let Ok(pkg) = open_package(&p, &mut keys, scratch.path(), "meta") {
                    for nca in &pkg.ncas {
                        if nca.content_type == 2 {
                            if let Ok(ctrl) = read_control_nca(nca) {
                                return (ctrl.publisher, ctrl.icon_jpg);
                            }
                        }
                    }
                }
            }
        }
    }
    (String::new(), None)
}

/// Scan one or more dropped paths (files, game folders, NUPs, or Dump Folders) into detected games.
pub fn scan_sources(
    paths: &[PathBuf],
    prod_keys: Option<&Path>,
) -> Result<Vec<DetectedGame>> {
    let _ncz_cache_guard = NczCacheGuard;
    if paths.is_empty() {
        bail!("No game files or folders provided");
    }

    // If a single directory or single file was provided, scan it directly.
    // If multiple loose files were dropped, scan each and merge by title_id!
    let mut grouped: BTreeMap<String, DetectedGame> = BTreeMap::new();
    let mut seen_paths: HashMap<String, ()> = HashMap::new();

    for input in paths {
        if !input.exists() {
            bail!("Path does not exist: {}", input.display());
        }
        let scanned = nx_format::scan_switch_packages_for_nx(input, prod_keys, None)
            .with_context(|| format!("scan {}", input.display()))?;
        let tid = scanned.title_id.to_ascii_uppercase();
        let (publisher, icon_bytes) = extract_preview_meta(&scanned, prod_keys);
        let requires_keys = scanned
            .base
            .as_ref()
            .map(|b| path_needs_keys(Path::new(&b.path)))
            .unwrap_or(false)
            || scanned
                .updates
                .iter()
                .any(|u| path_needs_keys(Path::new(&u.path)))
            || scanned
                .dlcs
                .iter()
                .any(|d| path_needs_keys(Path::new(&d.path)));
        let has_known_profile = bundled_profiles()
            .map(|bp| bp.games.contains_key(&tid))
            .unwrap_or(false);

        let entry = grouped.entry(tid.clone()).or_insert_with(|| DetectedGame {
            title_id: tid.clone(),
            name: scanned.name.clone(),
            publisher: publisher.clone(),
            is_switch2: scanned.is_switch2,
            requires_keys,
            has_known_profile,
            base: None,
            updates: Vec::new(),
            dlcs: Vec::new(),
            warnings: Vec::new(),
            icon_bytes: icon_bytes.clone(),
        });

        if entry.name.is_empty() || entry.name.eq_ignore_ascii_case(&tid) {
            if !scanned.name.is_empty() {
                entry.name = scanned.name;
            }
        }
        if entry.publisher.is_empty() && !publisher.is_empty() {
            entry.publisher = publisher;
        }
        if entry.icon_bytes.is_none() && icon_bytes.is_some() {
            entry.icon_bytes = icon_bytes;
        }
        entry.requires_keys |= requires_keys;

        if let Some(b) = scanned.base {
            if entry.base.is_none() {
                seen_paths.insert(b.path.clone(), ());
                entry.base = Some(b);
            }
        }
        for u in scanned.updates {
            if seen_paths.insert(u.path.clone(), ()).is_none() {
                entry.updates.push(u);
            }
        }
        for d in scanned.dlcs {
            if seen_paths.insert(d.path.clone(), ()).is_none() {
                entry.dlcs.push(d);
            }
        }
        for w in scanned.warnings {
            if !entry.warnings.contains(&w) {
                entry.warnings.push(w);
            }
        }
    }

    let mut result: Vec<DetectedGame> = grouped.into_values().collect();
    for g in &mut result {
        g.updates.sort_by_key(|u| u.version);
        g.dlcs.sort_by(|a, b| a.title_id.cmp(&b.title_id));
    }
    Ok(result)
}

fn is_nro_related_path(rel_path: &str) -> bool {
    let lower = rel_path.to_ascii_lowercase();
    lower.ends_with(".nrr")
        || lower.ends_with(".nro")
        || lower.ends_with(".nro.zs")
        || lower.ends_with(".snro")
        || lower.ends_with(".nrolz")
        || lower.ends_with("zsdic.pack.zs")
        || lower.ends_with(".zsdic")
}

struct ExtractedCodeSource {
    title_id: String,
    program_id: u64,
    name: String,
    version: u32,
    is_switch2: bool,
    build_id: String,
    exefs_dir: PathBuf,
    in_memory_exefs: Option<Vec<(String, Vec<u8>)>>,
    nro_romfs_img: Option<PathBuf>,
}

fn extract_exefs_and_nro_subset_from_nca(
    base_path: &Path,
    update_path: Option<&Path>,
    keys_path: &Path,
    work_dir: &Path,
    allow_patch_only: bool,
) -> Result<ExtractedCodeSource> {
    let mut keys = ProdKeys::from_file(keys_path)?;
    let pkg_scratch = work_dir.join("pkg_scratch");
    fs::create_dir_all(&pkg_scratch)?;
    let base_pkg = open_package(base_path, &mut keys, &pkg_scratch, "base")?;
    let upd_pkg = match update_path {
        Some(up) => Some(open_package(up, &mut keys, &pkg_scratch, "upd")?),
        None => None,
    };

    let base_cnmts: Vec<CnmtInfo> = base_pkg
        .ncas
        .iter()
        .filter(|n| n.content_type == 1)
        .filter_map(|m| parse_cnmt_from_nca(m).ok())
        .collect();
    let app_cnmt = base_cnmts.iter().find(|c| c.meta_type == 0x80 && c.title_id != 0);

    // Pick lowest non-patch Program NCA (content_type == 0) in base package (preferring 0x80 Application CNMT)
    let base_prog: &NcaReader = app_cnmt
        .and_then(|ac| {
            base_pkg
                .ncas
                .iter()
                .filter(|n| {
                    n.content_type == 0
                        && n.content_id
                            .is_some_and(|cid| ac.content_ids.iter().any(|(c, _)| *c == cid))
                })
                .min_by_key(|n| n.title_id)
        })
        .or_else(|| {
            base_pkg
                .ncas
                .iter()
                .filter(|n| n.content_type == 0 && !n.is_patch_program())
                .min_by_key(|n| n.title_id)
        })
        .or_else(|| {
            base_pkg
                .ncas
                .iter()
                .filter(|n| n.content_type == 0)
                .min_by_key(|n| n.title_id)
        })
        .ok_or_else(|| anyhow!("Base package has no Program NCA"))?;

    let base_program_id = base_prog.title_id;
    let app_id = base_program_id & !0xFFFu64;
    let title_id = format!("{app_id:016X}");
    let is_switch2 = title_id.starts_with("04");

    let emb_patch_cnmt = base_cnmts
        .iter()
        .filter(|c| c.meta_type == 0x81 && (c.title_id & !0xFFFu64) == app_id)
        .max_by_key(|c| c.version);

    let upd_prog: Option<&NcaReader> = upd_pkg
        .as_ref()
        .and_then(|pkg| {
            pkg.ncas.iter().find(|n| {
                n.content_type == 0
                    && (n.title_id == base_program_id || n.title_id == (base_program_id | 0x800))
            })
        })
        .or_else(|| {
            if upd_pkg.is_some() {
                return None;
            }
            emb_patch_cnmt
                .and_then(|pc| {
                    base_pkg.ncas.iter().find(|n| {
                        n.content_type == 0
                            && !std::ptr::eq(*n, base_prog)
                            && (n.title_id == base_program_id
                                || n.title_id == (base_program_id | 0x800))
                            && n.content_id
                                .is_some_and(|cid| pc.content_ids.iter().any(|(c, _)| *c == cid))
                    })
                })
                .or_else(|| {
                    base_pkg.ncas.iter().find(|n| {
                        n.content_type == 0
                            && !std::ptr::eq(*n, base_prog)
                            && (n.title_id == (base_program_id | 0x800)
                                || (n.title_id == base_program_id && n.is_patch_program()))
                    })
                })
        });

    if !allow_patch_only && upd_prog.is_none() && base_prog.is_sparse() {
        bail!(
            "the base game's Program NCA in {} is sparse and requires its update package",
            base_path.display()
        );
    }

    let upd_version: u32 = if let Some(ref pkg) = upd_pkg {
        pkg.ncas
            .iter()
            .filter(|n| n.content_type == 1)
            .filter_map(|n| parse_cnmt_from_nca(n).ok())
            .filter(|c| c.meta_type == 0x81)
            .map(|c| c.version)
            .max()
            .unwrap_or(0)
    } else if let Some(pc) = emb_patch_cnmt {
        pc.version
    } else {
        0
    };

    // Control NCA: prefer external update's Control NCA, then embedded patch Control NCA, then app_cnmt, then base's
    let ctrl_nca = upd_pkg
        .as_ref()
        .and_then(|pkg| {
            pkg.ncas
                .iter()
                .find(|n| {
                    n.content_type == 2
                        && (n.title_id == base_program_id || n.title_id == (base_program_id | 0x800))
                })
                .or_else(|| pkg.ncas.iter().find(|n| n.content_type == 2))
        })
        .or_else(|| {
            emb_patch_cnmt.and_then(|pc| {
                base_pkg.ncas.iter().find(|n| {
                    n.content_type == 2
                        && (n.title_id == base_program_id || n.title_id == (base_program_id | 0x800))
                        && n.content_id
                            .is_some_and(|cid| pc.content_ids.iter().any(|(c, _)| *c == cid))
                })
            })
        })
        .or_else(|| {
            app_cnmt.and_then(|ac| {
                base_pkg.ncas.iter().find(|n| {
                    n.content_type == 2
                        && n.title_id == base_program_id
                        && n.content_id
                            .is_some_and(|cid| ac.content_ids.iter().any(|(c, _)| *c == cid))
                })
            })
        })
        .or_else(|| {
            base_pkg
                .ncas
                .iter()
                .find(|n| n.content_type == 2 && n.title_id == base_program_id)
        })
        .or_else(|| base_pkg.ncas.iter().find(|n| n.content_type == 2));

    let name = ctrl_nca
        .and_then(|c| read_control_nca(c).ok())
        .map(|c| c.title)
        .filter(|t| !t.is_empty())
        .unwrap_or_else(|| title_id.clone());

    let active_prog = upd_prog.unwrap_or(base_prog);

    // Extract ExeFS from active Program NCA (update overrides base).
    // Keep module buffers in memory when total ExeFS size <= 512 MiB to avoid
    // writing NSOs and immediately reading them back during AArch64 rewriting.
    const MAX_INMEM_EXEFS_BYTES: u64 = 512 << 20;
    let exefs_dir = work_dir.join("exefs");
    fs::create_dir_all(&exefs_dir)?;
    let exefs_sec = active_prog
        .find_code_section()
        .ok_or_else(|| anyhow!("Program NCA has no ExeFS section"))?;
    let exefs_data = active_prog.open_section_data(exefs_sec)?;
    let pfs = Pfs0Reader::open(exefs_data)?;
    let total_exefs_bytes: u64 = pfs.entries.iter().fold(0u64, |acc, e| acc.saturating_add(e.size));
    let keep_in_mem = total_exefs_bytes <= MAX_INMEM_EXEFS_BYTES;
    let mut mem_exefs: Vec<(String, Vec<u8>)> = if keep_in_mem {
        Vec::with_capacity(pfs.entries.len())
    } else {
        Vec::new()
    };
    let mut build_id = String::new();
    for ent in &pfs.entries {
        let bytes = pfs.read_entry(ent)?;
        if ent.name == "main" && bytes.len() >= 0x60 && &bytes[0..4] == b"NSO0" {
            build_id = bytes[0x40..0x60]
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect();
        }
        if keep_in_mem {
            if ent.name == "main.npdm" {
                fs::write(exefs_dir.join(&ent.name), &bytes)?;
            }
            mem_exefs.push((ent.name.clone(), bytes));
        } else {
            fs::write(exefs_dir.join(&ent.name), &bytes)?;
        }
    }

    // Check RomFS for `.nrr` dynamic modules; only build a tiny filtered DMROMFS1 if present!
    let mut nro_romfs_img = None;
    let romfs_opt: Option<Arc<dyn ReadAt>> = if let Some(up) = upd_prog {
        BktrRomfsReader::open(base_prog, up)
            .ok()
            .or_else(|| {
                up.find_section_by_fs_type(0)
                    .and_then(|s| up.open_section_data(s).ok())
            })
            .or_else(|| {
                base_prog
                    .find_section_by_fs_type(0)
                    .and_then(|s| base_prog.open_section_data(s).ok())
            })
    } else {
        base_prog
            .find_section_by_fs_type(0)
            .and_then(|s| base_prog.open_section_data(s).ok())
    };

    if let Some(romfs) = romfs_opt {
        if let Ok(files) = enumerate_switch_romfs(romfs.as_ref()) {
            let has_nrr = files
                .iter()
                .any(|f| f.path.to_ascii_lowercase().ends_with(".nrr"));
            if has_nrr {
                let subset: Vec<SwitchRomfsFile> = files
                    .into_iter()
                    .filter(|f| is_nro_related_path(&f.path))
                    .collect();
                if !subset.is_empty() {
                    let img_path = work_dir.join("nro_subset.img");
                    write_streaming_dmromfs1(romfs.as_ref(), &subset, &img_path)?;
                    nro_romfs_img = Some(img_path);
                }
            }
        }
    }

    Ok(ExtractedCodeSource {
        title_id,
        program_id: app_id,
        name,
        version: if upd_prog.is_some() || allow_patch_only {
            upd_version
        } else {
            0
        },
        is_switch2,
        build_id,
        exefs_dir,
        in_memory_exefs: if keep_in_mem { Some(mem_exefs) } else { None },
        nro_romfs_img,
    })
}

fn sort_updates_by_cnmt_version(
    update_paths: &[PathBuf],
    keys_path: &Path,
    work_dir: &Path,
) -> Vec<PathBuf> {
    if update_paths.len() <= 1 {
        return update_paths.to_vec();
    }
    let Ok(mut keys) = ProdKeys::from_file(keys_path) else {
        return update_paths.to_vec();
    };
    let scratch = work_dir.join("upd_sort_scratch");
    let _ = fs::create_dir_all(&scratch);
    let mut keyed: Vec<(u32, PathBuf)> = update_paths
        .iter()
        .enumerate()
        .map(|(i, p)| {
            let tag = format!("sort_u{i}");
            let ver = open_package(p, &mut keys, &scratch, &tag)
                .ok()
                .and_then(|pkg| {
                    pkg.ncas
                        .iter()
                        .filter(|n| n.content_type == 1)
                        .filter_map(|n| parse_cnmt_from_nca(n).ok())
                        .filter(|c| c.meta_type == 0x81)
                        .map(|c| c.version)
                        .max()
                })
                .unwrap_or(0);
            (ver, p.clone())
        })
        .collect();
    keyed.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    keyed.into_iter().map(|(_, p)| p).collect()
}

fn write_dmromfs1_from_host_files(
    files: &[(String, PathBuf, u64)],
    out_path: &Path,
) -> Result<()> {
    use std::io::{BufWriter, Seek, SeekFrom, Write};
    let f = fs::File::create(out_path).with_context(|| format!("create {}", out_path.display()))?;
    let mut w = BufWriter::with_capacity(4 << 20, f);
    w.write_all(&[0u8; HEAD_SIZE])?;
    let mut pos: u64 = HEAD_SIZE as u64;
    let pad_zeros = [0u8; ALIGN];
    let mut entries: Vec<(String, u64, u64, u8)> = Vec::with_capacity(files.len());
    for (rel, path, _) in files {
        let pad = ((ALIGN as u64) - (pos & (ALIGN as u64 - 1))) & (ALIGN as u64 - 1);
        if pad > 0 {
            w.write_all(&pad_zeros[..pad as usize])?;
            pos += pad;
        }
        let file_off = pos;
        let mut src = fs::File::open(path).with_context(|| format!("open {}", path.display()))?;
        let written = std::io::copy(&mut src, &mut w)?;
        pos += written;
        entries.push((rel.clone(), file_off, written, 0u8));
    }
    let pad = ((ALIGN as u64) - (pos & (ALIGN as u64 - 1))) & (ALIGN as u64 - 1);
    if pad > 0 {
        w.write_all(&pad_zeros[..pad as usize])?;
        pos += pad;
    }
    let idx_off = pos;
    let (count, idx_bytes) = RomfsImage::encode_tree_index(&entries)?;
    w.write_all(&idx_bytes)?;
    w.flush()?;
    let mut inner = w.into_inner()?;
    inner.seek(SeekFrom::Start(0))?;
    let mut head = [0u8; HEAD_SIZE];
    head[0..8].copy_from_slice(MAGIC1);
    head[8..16].copy_from_slice(&idx_off.to_le_bytes());
    head[16..24].copy_from_slice(&(idx_bytes.len() as u64).to_le_bytes());
    head[24..32].copy_from_slice(&count.to_le_bytes());
    inner.write_all(&head)?;
    inner.flush()?;
    Ok(())
}

fn write_dmromfs1_from_nup_files(
    nup: &NupReader,
    files: &[(String, usize)],
    out_path: &Path,
) -> Result<()> {
    use std::io::{BufWriter, Seek, SeekFrom, Write};
    let f = fs::File::create(out_path).with_context(|| format!("create {}", out_path.display()))?;
    let mut w = BufWriter::with_capacity(4 << 20, f);
    w.write_all(&[0u8; HEAD_SIZE])?;
    let mut pos: u64 = HEAD_SIZE as u64;
    let pad_zeros = [0u8; ALIGN];
    let mut entries: Vec<(String, u64, u64, u8)> = Vec::with_capacity(files.len());
    for (rel, fid) in files {
        let pad = ((ALIGN as u64) - (pos & (ALIGN as u64 - 1))) & (ALIGN as u64 - 1);
        if pad > 0 {
            w.write_all(&pad_zeros[..pad as usize])?;
            pos += pad;
        }
        let file_off = pos;
        let written = nup.stream_file(*fid, |chunk| {
            w.write_all(chunk)?;
            Ok(())
        })?;
        pos += written;
        entries.push((rel.clone(), file_off, written, 0u8));
    }
    let pad = ((ALIGN as u64) - (pos & (ALIGN as u64 - 1))) & (ALIGN as u64 - 1);
    if pad > 0 {
        w.write_all(&pad_zeros[..pad as usize])?;
        pos += pad;
    }
    let idx_off = pos;
    let (count, idx_bytes) = RomfsImage::encode_tree_index(&entries)?;
    w.write_all(&idx_bytes)?;
    w.flush()?;
    let mut inner = w.into_inner()?;
    inner.seek(SeekFrom::Start(0))?;
    let mut head = [0u8; HEAD_SIZE];
    head[0..8].copy_from_slice(MAGIC1);
    head[8..16].copy_from_slice(&idx_off.to_le_bytes());
    head[16..24].copy_from_slice(&(idx_bytes.len() as u64).to_le_bytes());
    head[24..32].copy_from_slice(&count.to_le_bytes());
    inner.write_all(&head)?;
    inner.flush()?;
    Ok(())
}

fn extract_exefs_from_nup_or_dump(
    base_path: &Path,
    update_paths: &[PathBuf],
    work_dir: &Path,
) -> Result<Option<ExtractedCodeSource>> {
    let mut best: Option<ExtractedCodeSource> = None;
    let mut candidates: Vec<(usize, &Path)> = Vec::with_capacity(1 + update_paths.len());
    candidates.push((0, base_path));
    for (i, up) in update_paths.iter().enumerate() {
        if up != base_path {
            candidates.push((i + 1, up.as_path()));
        }
    }

    for (idx, src_path) in candidates {
        let cand_work = work_dir.join(format!("unenc_{idx}"));
        let exefs_dir = cand_work.join("exefs");
        fs::create_dir_all(&exefs_dir)?;

        if src_path.is_dir() && nup_dump::is_dump_folder(src_path) {
            let ds = nup_dump::scan_dump_folder(src_path)?;
            let base_dir_ref = ds.base_dir.clone();
            let (ver, ver_dir) = if let Some((&v, p)) = ds.update_dirs.iter().next_back() {
                (v, p.clone())
            } else if let Some(b) = ds.base_dir {
                (0u32, b)
            } else {
                continue;
            };
            let src_exefs = ver_dir.join("exefs");
            if !src_exefs.is_dir() {
                continue;
            }
            let mut build_id = String::new();
            for ent in fs::read_dir(&src_exefs)? {
                let ent = ent?;
                if !ent.file_type()?.is_file() {
                    continue;
                }
                let fname = ent.file_name();
                let Some(name_str) = fname.to_str() else { continue };
                if name_str == ".DS_Store" || name_str.starts_with("._") {
                    continue;
                }
                let bytes = fs::read(ent.path())?;
                if name_str == "main" && bytes.len() >= 0x60 && &bytes[0..4] == b"NSO0" {
                    build_id = bytes[0x40..0x60]
                        .iter()
                        .map(|b| format!("{b:02x}"))
                        .collect();
                }
                fs::write(exefs_dir.join(name_str), &bytes)?;
            }
            let mut nro_romfs_img = None;
            let romfs_candidates = [
                Some(ver_dir.join("romfs")),
                base_dir_ref.map(|b| b.join("romfs")),
            ];
            for rc in romfs_candidates.into_iter().flatten() {
                if rc.is_dir() {
                    if let Ok(files) = nup_dump::collect_host_dir_files(&rc, "", true) {
                        if files.iter().any(|(r, _, _)| r.to_ascii_lowercase().ends_with(".nrr")) {
                            let subset: Vec<(String, PathBuf, u64)> = files
                                .into_iter()
                                .filter(|(r, _, _)| is_nro_related_path(r))
                                .collect();
                            if !subset.is_empty() {
                                let img_path = cand_work.join("nro_subset.img");
                                if write_dmromfs1_from_host_files(&subset, &img_path).is_ok() {
                                    nro_romfs_img = Some(img_path);
                                }
                                break;
                            }
                        }
                    }
                }
            }
            let title_id = format!("{:016X}", ds.program_id);
            let name = nup_dump::read_dump_optional_control(&ver_dir)
                .map(|c| c.title)
                .filter(|t| !t.is_empty())
                .unwrap_or_else(|| title_id.clone());
            let cand = ExtractedCodeSource {
                is_switch2: title_id.starts_with("04"),
                title_id,
                program_id: ds.program_id,
                name,
                version: ver,
                build_id,
                exefs_dir,
                in_memory_exefs: None,
                nro_romfs_img,
            };
            if best.as_ref().map(|b| cand.version >= b.version).unwrap_or(true) {
                best = Some(cand);
            }
            continue;
        }

        let ext = src_path
            .extension()
            .and_then(|e| e.to_str())
            .map(|s| s.to_ascii_lowercase())
            .unwrap_or_default();
        if ext == "nup" {
            let nup = NupReader::open(src_path)?;
            let scan = nup.scan(None)?;
            let (ver, pi) = if let Some((&v, &idx_p)) = scan.update_pkgs.iter().next_back() {
                (v, idx_p)
            } else if let Some(idx_p) = scan.base_pkg {
                (0u32, idx_p)
            } else {
                continue;
            };
            let pkg = &nup.packages[pi];
            if pkg.exefs == NUP_NO_DIR {
                continue;
            }
            let mut build_id = String::new();
            for (rel, fid) in nup.collect_dir_files(pkg.exefs, "", true)? {
                let fname = rel.rsplit('/').next().unwrap_or(&rel);
                let bytes = nup.read_file(fid)?;
                if fname == "main" && bytes.len() >= 0x60 && &bytes[0..4] == b"NSO0" {
                    build_id = bytes[0x40..0x60]
                        .iter()
                        .map(|b| format!("{b:02x}"))
                        .collect();
                }
                fs::write(exefs_dir.join(fname), &bytes)?;
            }
            let mut nro_romfs_img = None;
            let romfs_dirs = [
                (pkg.romfs != NUP_NO_DIR).then_some(pkg.romfs),
                scan.base_pkg
                    .filter(|&bi| bi != pi && nup.packages[bi].romfs != NUP_NO_DIR)
                    .map(|bi| nup.packages[bi].romfs),
            ];
            for rd in romfs_dirs.into_iter().flatten() {
                if let Ok(files) = nup.collect_dir_files(rd, "", true) {
                    if files.iter().any(|(r, _)| r.to_ascii_lowercase().ends_with(".nrr")) {
                        let subset: Vec<(String, usize)> = files
                            .into_iter()
                            .filter(|(r, _)| is_nro_related_path(r))
                            .collect();
                        if !subset.is_empty() {
                            let img_path = cand_work.join("nro_subset.img");
                            if write_dmromfs1_from_nup_files(&nup, &subset, &img_path).is_ok() {
                                nro_romfs_img = Some(img_path);
                            }
                            break;
                        }
                    }
                }
            }
            let title_id = format!("{:016X}", scan.program_id);
            let name = nup
                .package_control_meta(pi, scan.meta_fallback_pkg)
                .ok()
                .flatten()
                .map(|c| c.title)
                .filter(|t| !t.is_empty())
                .unwrap_or_else(|| title_id.clone());
            let cand = ExtractedCodeSource {
                is_switch2: title_id.starts_with("04"),
                title_id,
                program_id: scan.program_id,
                name,
                version: ver,
                build_id,
                exefs_dir,
                in_memory_exefs: None,
                nro_romfs_img,
            };
            if best.as_ref().map(|b| cand.version >= b.version).unwrap_or(true) {
                best = Some(cand);
            }
        }
    }

    Ok(best)
}

fn stage_user_extras(
    extras: &ExtraMediaSpec,
    nx18_dir: &Path,
) -> Result<(Vec<String>, Vec<String>)> {
    let mut media_files = Vec::new();
    let mut cheat_files = Vec::new();

    let media_dir = nx18_dir.join("media");
    let copy_media = |src: &Option<PathBuf>, dst_name: &str, out: &mut Vec<String>| -> Result<()> {
        if let Some(ref p) = src {
            if p.is_file() {
                fs::create_dir_all(&media_dir)?;
                fs::copy(p, media_dir.join(dst_name))
                    .with_context(|| format!("stage media {}", p.display()))?;
                out.push(dst_name.to_string());
            }
        }
        Ok(())
    };
    copy_media(&extras.art_path, "art.jpg", &mut media_files)?;
    copy_media(&extras.logo_path, "logo.png", &mut media_files)?;
    copy_media(&extras.icon_path, "icon.png", &mut media_files)?;
    copy_media(&extras.manual_pdf_path, "manual.pdf", &mut media_files)?;

    if !extras.cheat_files.is_empty() {
        let cheats_dir = nx18_dir.join("cheats");
        fs::create_dir_all(&cheats_dir)?;
        for cp in &extras.cheat_files {
            if !cp.is_file() {
                continue;
            }
            let fname = cp
                .file_name()
                .and_then(|s| s.to_str())
                .ok_or_else(|| anyhow!("invalid cheat filename"))?;
            fs::copy(cp, cheats_dir.join(fname))
                .with_context(|| format!("stage cheat {}", cp.display()))?;
            cheat_files.push(fname.to_string());
        }
    }

    Ok((media_files, cheat_files))
}

fn code_source_has_exefs(src: &ExtractedCodeSource) -> bool {
    if let Some(ref mem) = src.in_memory_exefs {
        return mem
            .iter()
            .any(|(name, bytes)| name != "main.npdm" && !name.starts_with('.') && bytes.len() >= 4 && &bytes[0..4] == b"NSO0");
    }
    fs::read_dir(&src.exefs_dir)
        .ok()
        .map(|rd| {
            rd.filter_map(|e| e.ok()).any(|e| {
                let fname = e.file_name();
                let Some(name) = fname.to_str() else {
                    return false;
                };
                if name == "main.npdm" || name.starts_with('.') {
                    return false;
                }
                e.file_type().map(|t| t.is_file()).unwrap_or(false)
            })
        })
        .unwrap_or(false)
}

fn pick_best_code_source(
    a: Option<ExtractedCodeSource>,
    b: Option<ExtractedCodeSource>,
) -> Option<ExtractedCodeSource> {
    match (a, b) {
        (Some(sa), Some(sb)) => {
            let a_ok = code_source_has_exefs(&sa);
            let b_ok = code_source_has_exefs(&sb);
            if a_ok && !b_ok {
                Some(sa)
            } else if b_ok && !a_ok {
                Some(sb)
            } else if sb.version > sa.version {
                Some(sb)
            } else {
                Some(sa)
            }
        }
        (Some(sa), None) => Some(sa),
        (None, Some(sb)) => Some(sb),
        (None, None) => None,
    }
}

struct StagedPlayableVersion {
    patched_modules: Vec<String>,
    rewritten_nros: usize,
    has_profile: bool,
}

fn stage_playable_version(
    src: ExtractedCodeSource,
    nx18_dir: &Path,
    existing_manifest: Option<NxPlayableManifest>,
    extras: &ExtraMediaSpec,
    progress_base: f32,
    progress_span: f32,
    progress: &mut dyn FnMut(&str, f32),
) -> Result<StagedPlayableVersion> {
    let ver_key = format!("v{}", src.version);
    let ver_dir = nx18_dir.join("versions").join(&ver_key);
    let patched_dir = ver_dir.join("patched");
    let profile_dir = ver_dir.join("profile");
    fs::create_dir_all(&patched_dir)?;
    fs::create_dir_all(&profile_dir)?;

    let mut patched_modules = Vec::new();
    let mut rewritten_nros = 0usize;

    // Discover & sort Switch NSO modules canonically (rtld, main, subsdk*, sdk).
    let bundled = bundled_profiles();
    if let Some(mem_mods) = src.in_memory_exefs {
        let mut mem_map: HashMap<String, Vec<u8>> = mem_mods
            .into_iter()
            .filter(|(name, _)| name != "main.npdm" && !name.starts_with('.'))
            .collect();
        let raw_names: Vec<String> = mem_map.keys().cloned().collect();
        let ordered_mods = canonicalize_nso_modules(&raw_names);
        let total_mods = ordered_mods.len().max(1);
        for (idx, mod_name) in ordered_mods.iter().enumerate() {
            let frac = progress_base + (progress_span * 0.80) * (idx as f32 / total_mods as f32);
            progress(&format!("Rewriting AArch64 module: {mod_name}"), frac);
            if let Some(raw) = mem_map.remove(mod_name) {
                if raw.len() >= 4 && &raw[0..4] == b"NSO0" {
                    let loaded = nso_rewrite::load_nso_or_nro(&raw, mod_name)
                        .with_context(|| format!("load AArch64 NSO module '{mod_name}'"))?;
                    nso_rewrite::rewrite_loaded_module(
                        loaded,
                        &patched_dir,
                        mod_name,
                        &src.title_id,
                        bundled,
                    )
                    .with_context(|| format!("rewrite AArch64 NSO module '{mod_name}'"))?;
                    patched_modules.push(mod_name.clone());
                }
            }
        }
    } else {
        let raw_names: Vec<String> = fs::read_dir(&src.exefs_dir)?
            .filter_map(|e| e.ok())
            .filter(|e| e.file_type().map(|t| t.is_file()).unwrap_or(false))
            .filter_map(|e| e.file_name().to_str().map(|s| s.to_string()))
            .filter(|name| name != "main.npdm" && !name.starts_with('.'))
            .collect();
        let ordered_mods = canonicalize_nso_modules(&raw_names);

        let total_mods = ordered_mods.len().max(1);
        for (idx, mod_name) in ordered_mods.iter().enumerate() {
            let frac = progress_base + (progress_span * 0.80) * (idx as f32 / total_mods as f32);
            progress(&format!("Rewriting AArch64 module: {mod_name}"), frac);
            let mod_path = src.exefs_dir.join(mod_name);
            if let Ok(raw) = fs::read(&mod_path) {
                if raw.len() >= 4 && &raw[0..4] == b"NSO0" {
                    let loaded = nso_rewrite::load_nso_or_nro(&raw, mod_name)
                        .with_context(|| format!("load AArch64 NSO module '{mod_name}'"))?;
                    nso_rewrite::rewrite_loaded_module(
                        loaded,
                        &patched_dir,
                        mod_name,
                        &src.title_id,
                        bundled,
                    )
                    .with_context(|| format!("rewrite AArch64 NSO module '{mod_name}'"))?;
                    patched_modules.push(mod_name.clone());
                }
            }
        }
    }

    if let Some(ref nro_img) = src.nro_romfs_img {
        progress("Rewriting RomFS NRO dynamic modules", progress_base + progress_span * 0.88);
        if let Ok(nro_out) = nro_collect_rs::collect_and_rewrite_nros(
            std::slice::from_ref(nro_img),
            &patched_dir,
            &profile_dir,
            &src.title_id,
            bundled,
        ) {
            rewritten_nros = nro_out.rewritten_nros.len();
        }
    }

    progress("Generating NX18 runtime profile", progress_base + progress_span);
    // Temporarily place main.fixups.tsv in profile_dir so write_profile_and_launcher_with_sysres
    // detects CAMERA_ASPECT and emits DM_PICTURE_FIT=native for eligible games.
    let staged_fixups_src = patched_dir.join("main.fixups.tsv");
    let temp_fixups_dst = profile_dir.join("main.fixups.tsv");
    let copied_fixups = if staged_fixups_src.is_file() && !temp_fixups_dst.is_file() {
        fs::copy(&staged_fixups_src, &temp_fixups_dst).is_ok()
    } else {
        false
    };
    let sys_res = nso_rewrite::read_npdm_sys_resource(&src.exefs_dir);
    let mut profile_val = nso_rewrite::write_profile_and_launcher_with_sysres(
        &profile_dir,
        &src.title_id,
        &src.name,
        src.program_id,
        &patched_modules,
        src.is_switch2,
        bundled,
        sys_res,
    )?;
    if copied_fixups {
        let _ = fs::remove_file(&temp_fixups_dst);
    }
    let is_registered = bundled
        .map(|bp| bp.games.contains_key(&src.title_id))
        .unwrap_or(false);
    let _ = nso_rewrite::apply_computed_mem_used(
        &profile_dir,
        &mut profile_val,
        &patched_dir,
        &patched_modules,
        is_registered,
    );
    // Write raw game.tsv when the title has a registered NX18 profile.
    if let Some(entry) = bundled.and_then(|bp| bp.games.get(&src.title_id)) {
        if !entry.game_tsv.trim().is_empty() {
            fs::write(profile_dir.join("game.tsv"), &entry.game_tsv)?;
        }
    }
    let has_profile = true;

    let (media_files, cheat_files) = stage_user_extras(extras, nx18_dir)?;

    let mut man = existing_manifest.unwrap_or(NxPlayableManifest {
        schema: 1,
        dmsh_chain: DMSH_CHAIN.to_string(),
        built_at: utc_now_iso(),
        default_version: None,
        versions: BTreeMap::new(),
        media_files: Vec::new(),
        cheat_files: Vec::new(),
    });
    man.dmsh_chain = DMSH_CHAIN.to_string();
    man.built_at = utc_now_iso();
    man.versions.insert(
        ver_key.clone(),
        NxPlayableVersionInfo {
            version: src.version,
            build_id: src.build_id,
            modules: patched_modules.clone(),
            has_patched: !patched_modules.is_empty(),
            has_profile,
            has_mac_shaders: false,
            has_ios_shaders: false,
            has_jit: false,
            ios_signatures: BTreeMap::new(),
        },
    );
    man.default_version = man
        .versions
        .iter()
        .max_by_key(|(_, info)| info.version)
        .map(|(k, _)| k.clone())
        .or(Some(ver_key));
    for m in media_files {
        if !man.media_files.contains(&m) {
            man.media_files.push(m);
        }
    }
    for c in cheat_files {
        if !man.cheat_files.contains(&c) {
            man.cheat_files.push(c);
        }
    }
    fs::write(
        nx18_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&man)?,
    )?;

    Ok(StagedPlayableVersion {
        patched_modules,
        rewritten_nros,
        has_profile,
    })
}

/// Build an NX18-exclusive (`N18C` sealed) Virtual Cart `.nx` from Switch game files.
pub fn build_virtual_cart<F>(job: &BuildJob, mut progress: F) -> Result<BuildReport>
where
    F: FnMut(&str, f32),
{
    let base_needs_keys = path_needs_keys(&job.base_path);
    let (enc_updates, unenc_updates): (Vec<PathBuf>, Vec<PathBuf>) = job
        .update_paths
        .iter()
        .cloned()
        .partition(|p| path_needs_keys(p));
    let needs_keys = base_needs_keys
        || !enc_updates.is_empty()
        || job.dlc_paths.iter().any(|p| path_needs_keys(p));

    if needs_keys {
        let ok = job
            .prod_keys_path
            .as_deref()
            .map(|p| p.is_file())
            .unwrap_or(false);
        if !ok {
            bail!("prod.keys is required for encrypted NSP/XCI/NSZ/XCZ packages");
        }
    }

    let out_parent = job
        .out_nx_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(out_parent)?;

    // Clear shared NCZ decompression cache once the build completes (or fails) to reclaim temp space.
    let _ncz_cache_guard = NczCacheGuard;

    // Keep temporary staging on the output drive (never in the user's home folder).
    let stage_tmp = tempfile::Builder::new()
        .prefix(".nx18_win_stage_")
        .tempdir_in(out_parent)?;
    let extra_root = stage_tmp.path().join("extra_tree");
    let nx18_dir = extra_root.join("nx18");

    let mut patched_modules = Vec::new();
    let mut rewritten_nros = 0usize;
    let mut has_profile = false;
    let mut has_extra_tree = false;

    if job.mode == BuildMode::PlayableCodeAndData {
        progress("Extracting ExeFS for AArch64 rewriting", 0.04);
        let code_work = stage_tmp.path().join("code_work");
        fs::create_dir_all(&code_work)?;

        let enc_cand: Option<ExtractedCodeSource> =
            if base_needs_keys || !enc_updates.is_empty() {
                let keys_path = job.prod_keys_path.as_deref().unwrap();
                let enc_work = code_work.join("enc");
                fs::create_dir_all(&enc_work)?;
                let sorted_updates =
                    sort_updates_by_cnmt_version(&enc_updates, keys_path, &enc_work);
                if base_needs_keys {
                    let latest_upd = sorted_updates.last().map(|p| p.as_path());
                    Some(extract_exefs_and_nro_subset_from_nca(
                        &job.base_path,
                        latest_upd,
                        keys_path,
                        &enc_work,
                        false,
                    )?)
                } else if let Some(latest_upd) = sorted_updates.last() {
                    extract_exefs_and_nro_subset_from_nca(
                        latest_upd,
                        None,
                        keys_path,
                        &enc_work,
                        true,
                    )
                    .ok()
                } else {
                    None
                }
            } else {
                None
            };

        let unenc_cand: Option<ExtractedCodeSource> = if !base_needs_keys {
            extract_exefs_from_nup_or_dump(&job.base_path, &unenc_updates, &code_work)?
        } else if let Some((first_u, rest_u)) = unenc_updates.split_first() {
            extract_exefs_from_nup_or_dump(first_u, rest_u, &code_work).ok().flatten()
        } else {
            None
        };

        let code_src = pick_best_code_source(enc_cand, unenc_cand);

        if let Some(src) = code_src {
            let staged = stage_playable_version(
                src,
                &nx18_dir,
                None,
                &job.extras,
                0.08,
                0.17,
                &mut progress,
            )?;
            patched_modules = staged.patched_modules;
            rewritten_nros = staged.rewritten_nros;
            has_profile = staged.has_profile;
            has_extra_tree = true;
        }
    } else if !job.extras.is_empty() {
        fs::create_dir_all(&nx18_dir)?;
        let (media_files, cheat_files) = stage_user_extras(&job.extras, &nx18_dir)?;
        if !media_files.is_empty() || !cheat_files.is_empty() {
            let manifest = NxPlayableManifest {
                schema: 1,
                dmsh_chain: DMSH_CHAIN.to_string(),
                built_at: utc_now_iso(),
                default_version: None,
                versions: BTreeMap::new(),
                media_files,
                cheat_files,
            };
            fs::write(
                nx18_dir.join("manifest.json"),
                serde_json::to_vec_pretty(&manifest)?,
            )?;
            has_extra_tree = true;
        }
    }

    let base_frac = if job.mode == BuildMode::PlayableCodeAndData {
        0.28f32
    } else {
        0.05f32
    };
    let span_frac = 1.0 - base_frac;

    let spec = ConvertToNxSpec {
        base_path: job.base_path.to_string_lossy().into_owned(),
        update_path: None,
        update_paths: job
            .update_paths
            .iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect(),
        dlc_paths: job
            .dlc_paths
            .iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect(),
        include_versions: None,
        include_dlc_ids: None,
        title_id: job.title_id.clone(),
        program_index: job.program_index,
        prod_keys_path: job
            .prod_keys_path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default(),
        compress_zstd: job.compress_zstd,
        out_nx_path: job.out_nx_path.to_string_lossy().into_owned(),
        out_result_json: String::new(),
        extra_tree_dir: if has_extra_tree {
            Some(extra_root.to_string_lossy().into_owned())
        } else {
            None
        },
    };

    let conv: ConvertToNxResult = nx_format::convert_archives_to_nx(&spec, |step, f| {
        let clamped = (f as f32).clamp(0.0, 1.0);
        progress(step, base_frac + span_frac * clamped);
    })?;

    Ok(BuildReport {
        title_id: conv.title_id,
        name: conv.name,
        out_nx_path: conv.out_nx_path,
        archive_size: conv.archive_size,
        logical_total_bytes: conv.logical_total_bytes,
        version_count: conv.version_count,
        dlc_count: conv.dlc_count,
        unique_blocks: conv.unique_blocks,
        dedup_saved_bytes: conv.dedup_saved_bytes,
        zstd_compressed: conv.zstd_compressed,
        is_nx18_sealed: true,
        mode: job.mode,
        patched_modules,
        rewritten_nros,
        has_profile,
    })
}

pub fn inspect_cart(nx_path: &Path, full_verify: bool) -> Result<NxInspection> {
    nx_format::inspect_nx_archive_ex(nx_path, full_verify)
}

pub fn enrich_cart<F>(
    nx_path: &Path,
    add_updates: &[PathBuf],
    add_dlcs: &[PathBuf],
    prod_keys: Option<&Path>,
    extras: &ExtraMediaSpec,
    compress_zstd: bool,
    mut progress: F,
) -> Result<EnrichNxResult>
where
    F: FnMut(&str, f32),
{
    let _ncz_cache_guard = NczCacheGuard;
    let parent = nx_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let stage_tmp = tempfile::Builder::new()
        .prefix(".nx18_win_enrich_")
        .tempdir_in(parent)?;
    let extra_root = stage_tmp.path().join("extra_tree");
    let nx18_dir = extra_root.join("nx18");
    let mut extra_tree_dir = None;

    let existing_manifest = nx_format::NxArchive::open(nx_path)
        .ok()
        .and_then(|a| a.read_playable_manifest().ok().flatten());
    let is_playable = existing_manifest
        .as_ref()
        .map(|m| !m.versions.is_empty())
        .unwrap_or(false);

    let mut staged_update = false;
    if is_playable && !add_updates.is_empty() {
        let code_work = stage_tmp.path().join("code_work");
        fs::create_dir_all(&code_work)?;
        let (enc_updates, unenc_updates): (Vec<PathBuf>, Vec<PathBuf>) = add_updates
            .iter()
            .cloned()
            .partition(|p| path_needs_keys(p));

        let enc_cand = if !enc_updates.is_empty() {
            if let Some(kp) = prod_keys.filter(|p| p.is_file()) {
                let enc_work = code_work.join("enc");
                let _ = fs::create_dir_all(&enc_work);
                let sorted = sort_updates_by_cnmt_version(&enc_updates, kp, &enc_work);
                sorted.last().and_then(|latest| {
                    extract_exefs_and_nro_subset_from_nca(latest, None, kp, &enc_work, true).ok()
                })
            } else {
                None
            }
        } else {
            None
        };

        let unenc_cand = if let Some((first_u, rest_u)) = unenc_updates.split_first() {
            extract_exefs_from_nup_or_dump(first_u, rest_u, &code_work)
                .ok()
                .flatten()
        } else {
            None
        };

        if let Some(src) = pick_best_code_source(enc_cand, unenc_cand) {
            progress("Rewriting update ExeFS for playable cart", 0.04);
            stage_playable_version(
                src,
                &nx18_dir,
                existing_manifest.clone(),
                extras,
                0.05,
                0.20,
                &mut progress,
            )?;
            extra_tree_dir = Some(extra_root.to_string_lossy().into_owned());
            staged_update = true;
        }
    }

    if !staged_update && !extras.is_empty() {
        fs::create_dir_all(&nx18_dir)?;
        let (media_files, cheat_files) = stage_user_extras(extras, &nx18_dir)?;
        let mut man = existing_manifest.unwrap_or(NxPlayableManifest {
            schema: 1,
            dmsh_chain: DMSH_CHAIN.to_string(),
            built_at: utc_now_iso(),
            default_version: None,
            versions: BTreeMap::new(),
            media_files: Vec::new(),
            cheat_files: Vec::new(),
        });
        for m in media_files {
            if !man.media_files.contains(&m) {
                man.media_files.push(m);
            }
        }
        for c in cheat_files {
            if !man.cheat_files.contains(&c) {
                man.cheat_files.push(c);
            }
        }
        man.built_at = utc_now_iso();
        fs::write(
            nx18_dir.join("manifest.json"),
            serde_json::to_vec_pretty(&man)?,
        )?;
        extra_tree_dir = Some(extra_root.to_string_lossy().into_owned());
    }

    let spec = EnrichNxSpec {
        nx_path: nx_path.to_string_lossy().into_owned(),
        extra_tree_dir,
        pso_seed_tsv_path: None,
        add_update_paths: add_updates
            .iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect(),
        add_dlc_paths: add_dlcs
            .iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect(),
        prod_keys_path: prod_keys.map(|p| p.to_string_lossy().into_owned()),
        compress_zstd,
        out_result_json: None,
    };

    nx_format::enrich_nx_archive(&spec, |step, f| progress(step, f as f32))
}

/// Validates, merges, and embeds a pure-descriptor PSO prewarm seed TSV (`nx18_pso/pso_user.tsv`)
/// into an existing N18C-sealed `.nx` Virtual Cart.
pub fn embed_pso_seed_into_nx(nx_path: &Path, pso_tsv_path: &Path) -> Result<EnrichNxResult> {
    if !nx_path.is_file() {
        bail!("Virtual Cart not found: {}", nx_path.display());
    }
    if !pso_tsv_path.is_file() {
        bail!("PSO seed TSV not found: {}", pso_tsv_path.display());
    }
    let spec = EnrichNxSpec {
        nx_path: nx_path.to_string_lossy().into_owned(),
        extra_tree_dir: None,
        pso_seed_tsv_path: Some(pso_tsv_path.to_string_lossy().into_owned()),
        add_update_paths: Vec::new(),
        add_dlc_paths: Vec::new(),
        prod_keys_path: None,
        compress_zstd: true,
        out_result_json: None,
    };
    nx_format::enrich_nx_archive(&spec, |_, _| {})
}

/// Extracts `nx18_pso/pso_user.tsv` from an N18C-sealed `.nx` Virtual Cart to `out_path`.
/// Returns `(found, data_row_count)`.
pub fn extract_pso_seed_to_file(nx_path: &Path, out_path: &Path) -> Result<(bool, usize)> {
    if !nx_path.is_file() {
        bail!("Virtual Cart not found: {}", nx_path.display());
    }
    let Some(tsv_text) = nx_format::extract_pso_seed_from_nx(nx_path)? else {
        return Ok((false, 0));
    };
    let (_, row_count, _) = nx18_ios_core::pso_seed::validate_and_merge_pso_tsv("", &tsv_text)?;
    if let Some(parent) = out_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent)?;
    }
    let tmp = out_path.with_extension("tsv.tmp");
    fs::write(&tmp, tsv_text.as_bytes())
        .with_context(|| format!("write {}", tmp.display()))?;
    fs::rename(&tmp, out_path)
        .with_context(|| format!("rename {} -> {}", tmp.display(), out_path.display()))?;
    Ok((true, row_count))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IntegrityReport {
    pub path: String,
    pub is_nx18_sealed: bool,
    pub archive_size: u64,
    pub title_id: String,
    pub name: String,
    pub total_files_checked: usize,
    pub ok: bool,
    pub summary: String,
}

/// Verifies an `.nx` Virtual Cart's `N18C` seal, metadata structure, and file readability.
pub fn verify_nx_integrity(nx_path: &Path) -> Result<IntegrityReport> {
    let meta = fs::metadata(nx_path).with_context(|| format!("stat {}", nx_path.display()))?;
    let insp = nx_format::inspect_nx_archive_ex(nx_path, true)?;
    let app = insp.applications.first();
    let tid = app.map(|a| a.title_id.clone()).unwrap_or_default();
    let name = app.map(|a| a.name.clone()).unwrap_or_else(|| tid.clone());
    let file_count = app
        .map(|a| a.versions.len() + a.dlcs.len())
        .unwrap_or(0)
        + insp
            .playable_payload
            .as_ref()
            .map(|p| p.media_files.len() + p.cheat_files.len() + p.versions.len())
            .unwrap_or(0);
    let ok = insp.is_nx18_sealed && !insp.applications.is_empty();
    let summary = if ok {
        format!(
            "Valid NX18-sealed N18C archive ({} entries, {} bytes)",
            file_count,
            meta.len()
        )
    } else if !insp.is_nx18_sealed {
        "Archive is NOT NX18-sealed (missing N18C seal)".to_string()
    } else {
        "Archive contains no application entries".to_string()
    };
    Ok(IntegrityReport {
        path: nx_path.to_string_lossy().into_owned(),
        is_nx18_sealed: insp.is_nx18_sealed,
        archive_size: meta.len(),
        title_id: tid,
        name,
        total_files_checked: file_count,
        ok,
        summary,
    })
}

/// Splits a large `.nx` archive into FAT32-safe parts (`<name>.nx.00`, `.01`, ...).
pub fn split_nx_for_fat32(
    nx_path: &Path,
    out_dir: &Path,
    chunk_bytes: u64,
    mut progress: impl FnMut(&str, f32),
) -> Result<Vec<PathBuf>> {
    use std::io::{Read, Write};
    if chunk_bytes == 0 {
        bail!("Chunk size must be > 0");
    }
    let meta = fs::metadata(nx_path)?;
    let total = meta.len();
    let fname = nx_path
        .file_name()
        .ok_or_else(|| anyhow!("Invalid .nx filename"))?
        .to_string_lossy()
        .into_owned();
    fs::create_dir_all(out_dir)?;

    let mut src = fs::File::open(nx_path)?;
    let mut parts = Vec::new();
    let mut buf = vec![0u8; 4 * 1024 * 1024];
    let mut written_total = 0u64;
    let mut part_idx = 0usize;

    loop {
        if written_total >= total && part_idx > 0 {
            break;
        }
        let part_path = out_dir.join(format!("{fname}.{part_idx:02}"));
        let mut dst = fs::File::create(&part_path)?;
        let mut part_written = 0u64;
        while part_written < chunk_bytes {
            let max_read = (buf.len() as u64).min(chunk_bytes - part_written) as usize;
            let n = src.read(&mut buf[..max_read])?;
            if n == 0 {
                break;
            }
            dst.write_all(&buf[..n])?;
            part_written += n as u64;
            written_total += n as u64;
            if total > 0 {
                progress(
                    &format!("Splitting part {part_idx:02}"),
                    (written_total as f32 / total as f32).clamp(0.0, 1.0),
                );
            }
        }
        dst.flush()?;
        if part_written == 0 && part_idx > 0 {
            drop(dst);
            let _ = fs::remove_file(&part_path);
            break;
        }
        parts.push(part_path);
        part_idx += 1;
        if total == 0 {
            break;
        }
    }
    Ok(parts)
}

/// Joins FAT32-split `.nx.00`, `.nx.01`, ... parts back into a single `.nx` archive.
pub fn join_split_nx(
    first_part_path: &Path,
    out_nx_path: &Path,
    mut progress: impl FnMut(&str, f32),
) -> Result<u64> {
    use std::io::{Read, Write};
    let fname = first_part_path
        .file_name()
        .ok_or_else(|| anyhow!("Invalid part path"))?
        .to_string_lossy()
        .into_owned();
    let stem = fname
        .strip_suffix(".00")
        .ok_or_else(|| anyhow!("Select the first split part ending in .00"))?;
    let parent = first_part_path.parent().unwrap_or_else(|| Path::new("."));

    let mut parts = Vec::new();
    let mut total = 0u64;
    for idx in 0..1000usize {
        let p = parent.join(format!("{stem}.{idx:02}"));
        if !p.is_file() {
            break;
        }
        total += fs::metadata(&p)?.len();
        parts.push(p);
    }
    if parts.is_empty() {
        bail!("No split parts found for {stem}");
    }
    if let Some(op) = out_nx_path.parent() {
        fs::create_dir_all(op)?;
    }
    let mut out = fs::File::create(out_nx_path)?;
    let mut buf = vec![0u8; 4 * 1024 * 1024];
    let mut done = 0u64;
    for (idx, part) in parts.iter().enumerate() {
        let mut src = fs::File::open(part)?;
        loop {
            let n = src.read(&mut buf)?;
            if n == 0 {
                break;
            }
            out.write_all(&buf[..n])?;
            done += n as u64;
            if total > 0 {
                progress(
                    &format!("Joining part {idx:02}/{}", parts.len()),
                    (done as f32 / total as f32).clamp(0.0, 1.0),
                );
            }
        }
    }
    out.flush()?;
    Ok(done)
}
