//! Native NUP v1 container and Switch Dump Folder reader & scanner.
//!
//! Mirrors `scripts/pack_nup.py`, `scripts/pack_dump.py`, and `dm/tools/programs.py`
//! so `.nup` containers (including Switch 2 standalone-update NUPs without a `v0` base)
//! and extracted dump folders can be scanned and streamed straight into `.nx` Virtual Carts
//! with constant memory and no `prod.keys`.

use crate::nx_archive::{parse_control_nacp, ControlNacp};
use anyhow::{anyhow, bail, Context, Result};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File};
use crate::io_at::FileReadAt;
use std::path::{Path, PathBuf};

// ---------- Program / Application / DLC helpers (dm/tools/programs.py) ----------

pub const PLATFORM_MASK: u64 = 0xFFu64 << 56;
pub const LOW_MASK: u64 = 0xFFFu64;
pub const MAX_PROGRAM_INDEX: u64 = 0xFF;
pub const MAX_DLC_INDEX: u64 = 2000;

pub fn program_index(tid: u64) -> Option<u32> {
    let low = tid & LOW_MASK;
    if low <= MAX_PROGRAM_INDEX {
        Some(low as u32)
    } else {
        None
    }
}

pub fn application_key(tid: u64) -> u64 {
    tid & !(PLATFORM_MASK | LOW_MASK)
}

pub fn is_switch2_tid(tid: u64) -> bool {
    (tid >> 56) == 0x04
}

/// Exact DLC index matching `dm/tools/programs.py::dlc_index(tid, app)`:
/// strips the top platform byte (`0xFF << 56`) on both sides so Switch 2 Editions (`04...`)
/// match Switch 1 (`01...`) DLCs cleanly.
pub fn dlc_index_exact(dlc_tid: u64, app_tid: u64) -> Option<u32> {
    let base = application_key(app_tid).checked_add(0x1000)?;
    let dlc_no_plat = dlc_tid & !PLATFORM_MASK;
    if dlc_no_plat > base && dlc_no_plat <= base + MAX_DLC_INDEX {
        Some((dlc_no_plat - base) as u32)
    } else {
        None
    }
}

pub fn npdm_program_id(npdm: &[u8], where_ctx: &str) -> Result<u64> {
    if npdm.len() < 0x78 || &npdm[0..4] != b"META" {
        bail!("{where_ctx}: not an NPDM ({} bytes)", npdm.len());
    }
    let off = u32::from_le_bytes(npdm[0x70..0x74].try_into().unwrap()) as usize;
    let size = u32::from_le_bytes(npdm[0x74..0x78].try_into().unwrap()) as usize;
    if size < 0x18 || off.checked_add(0x18).map_or(true, |end| end > npdm.len()) {
        bail!("{where_ctx}: invalid ACI0 section bounds");
    }
    if &npdm[off..off + 4] != b"ACI0" {
        bail!("{where_ctx}: no ACI0 section");
    }
    Ok(u64::from_le_bytes(
        npdm[off + 0x10..off + 0x18].try_into().unwrap(),
    ))
}

pub fn nso_build_id_from_slice(bytes: &[u8]) -> [u8; 32] {
    let mut out = [0u8; 32];
    if bytes.len() >= 0x60 && &bytes[0..4] == b"NSO0" {
        out.copy_from_slice(&bytes[0x40..0x60]);
    }
    out
}

fn read_u16_le(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes(b[off..off + 2].try_into().unwrap())
}

fn read_u32_le(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes(b[off..off + 4].try_into().unwrap())
}

fn read_u64_le(b: &[u8], off: usize) -> u64 {
    u64::from_le_bytes(b[off..off + 8].try_into().unwrap())
}

fn sha256_slice(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize().into()
}

// ---------- NUP v1 Reader (scripts/pack_nup.py) ----------

const NUP_SUPER_SIZE: usize = 0x80;
const NUP_TOC_SIZE: usize = 0x30;
const NUP_PKG_SIZE: usize = 0x40;
const NUP_DIR_SIZE: usize = 0x18;
const NUP_FILE_SIZE: usize = 0x50;
const NUP_TLV_SIZE: usize = 8;
const NUP_LZ4B_HEADER_SIZE: usize = 16;

pub const NUP_NO_DIR: u32 = 0xFFFF_FFFF;
pub const NUP_KIND_BASE: u8 = 0;
pub const NUP_KIND_UPDATE: u8 = 1;
pub const NUP_KIND_ADDON: u8 = 2;
pub const NUP_FLAG_STANDALONE: u8 = 1;

pub const NUP_CODEC_RAW: u8 = 0;
pub const NUP_CODEC_ZSTD: u8 = 1;
pub const NUP_CODEC_LZ4B: u8 = 2;

const NUP_TLV_NACP: u16 = 2;
const NUP_TLV_ICON: u16 = 3;
const NUP_TLV_BUILD_ID: u16 = 7;
const NUP_TLV_LICONS: u16 = 10;
const NUP_NACP_SIZE: usize = 0x4000;
const MAX_NUP_TOC_BYTES: u64 = 256 << 20;
const MAX_NUP_META_BYTES: u64 = 64 << 20;
const MAX_NUP_INMEM_FILE: u64 = 256 << 20;

const NUP_KIND_NAMES: [&str; 5] = ["base", "update", "addon", "addon_update", "system"];

#[derive(Clone, Debug)]
pub struct NupPackage {
    pub index: usize,
    pub title_id: u64,
    pub root: u32,
    pub exefs: u32,
    pub romfs: u32,
    pub version: u32,
    pub kind: u8,
    pub flags: u8,
    pub meta_off: u64,
    pub meta_size: u32,
}

impl NupPackage {
    pub fn display_label(&self, file_name: &str) -> String {
        let kind_name = NUP_KIND_NAMES.get(self.kind as usize).copied().unwrap_or("pkg");
        match self.kind {
            NUP_KIND_UPDATE => format!("{file_name} ({kind_name} {})", self.version),
            NUP_KIND_ADDON => format!("{file_name} ({kind_name} {:016X})", self.title_id),
            _ => format!("{file_name} ({kind_name})"),
        }
    }
}

#[derive(Clone, Debug)]
pub struct NupDir {
    pub name: Vec<u8>,
    pub first: u32,
    pub count: u32,
}

#[derive(Clone, Debug)]
pub struct NupFile {
    pub name: Vec<u8>,
    pub size: u64,
    pub sha256: [u8; 32],
    pub extent_off: u64,
    pub extent_size: u64,
    pub codec: u8,
}

pub struct NupReader {
    pub path: PathBuf,
    file: File,
    pub file_size: u64,
    pub blob_off: u64,
    pub data_end: u64,
    pub toc_sha: [u8; 32],
    pub packages: Vec<NupPackage>,
    pub dirs: Vec<NupDir>,
    pub files: Vec<NupFile>,
    pub slots: Vec<u32>,
}

pub struct NupScan {
    pub program_id: u64,
    pub app_id: u64,
    pub base_pkg: Option<usize>,
    pub update_pkgs: BTreeMap<u32, usize>,
    pub dlc_pkgs: BTreeMap<u64, usize>,
    pub meta_fallback_pkg: Option<usize>,
    /// Sibling programs (e.g. Switch 1 Program 0 alongside Switch 2 Program 1):
    /// `prog_index -> (program_id, latest_romfs_dir_idx)`.
    pub sibling_romfs: BTreeMap<u32, (u64, u32)>,
}

fn is_valid_child_name(raw: &[u8]) -> bool {
    !raw.is_empty()
        && raw != b"."
        && raw != b".."
        && !raw.contains(&b'/')
        && !raw.contains(&b'\\')
        && !raw.contains(&0)
}

fn is_nup_artifact(raw: &[u8]) -> bool {
    raw == b".listing"
}

fn is_image_bytes(v: &[u8]) -> bool {
    (v.len() >= 2 && v[0] == 0xFF && v[1] == 0xD8)
        || (v.len() >= 4 && &v[0..4] == b"\x89PNG")
}

fn is_nacp_like(v: &[u8]) -> bool {
    v.len() == NUP_NACP_SIZE && &v[0..4] != b"META" && !is_image_bytes(v)
}

/// Matches `scripts/pack_nup.py::shifted(recs)` for PR #20 shifted TLV numbering.
fn detect_shifted_meta(recs: &[(u16, Vec<u8>)]) -> bool {
    let mut first: HashMap<u16, &[u8]> = HashMap::new();
    for (t, v) in recs {
        first.entry(*t).or_insert(v.as_slice());
    }
    let rule = recs
        .iter()
        .any(|(t, v)| *t == 0 || (*t == NUP_TLV_BUILD_ID && v.len() != 32));
    for (test, at) in [
        (is_nacp_like as fn(&[u8]) -> bool, NUP_TLV_NACP),
        (is_image_bytes as fn(&[u8]) -> bool, NUP_TLV_ICON),
    ] {
        let low = first.get(&(at - 1)).map_or(false, |b| test(b));
        let spec = first.get(&at).map_or(false, |b| test(b));
        if low != spec {
            return low;
        }
    }
    rule
}

fn parse_localized_icons(payload: &[u8]) -> BTreeMap<String, Vec<u8>> {
    let mut out = BTreeMap::new();
    let mut p = 0usize;
    while p < payload.len() {
        let ln = payload[p] as usize;
        p += 1;
        if p + ln + 4 > payload.len() {
            break;
        }
        let tag = String::from_utf8_lossy(&payload[p..p + ln]).to_ascii_lowercase();
        p += ln;
        let dn = read_u32_le(payload, p) as usize;
        p += 4;
        if p + dn > payload.len() {
            break;
        }
        out.entry(tag).or_insert_with(|| payload[p..p + dn].to_vec());
        p += dn;
    }
    out
}

pub fn is_nup_file(path: &Path) -> bool {
    let Ok(f) = File::open(path) else {
        return false;
    };
    let mut magic = [0u8; 3];
    f.read_exact_at(&mut magic, 0).is_ok() && &magic == b"NUP"
}

/// Resolves a `.nup` file directly or a folder holding a single `.nup` file.
pub fn resolve_nup_source(path: &Path) -> Option<PathBuf> {
    if path.is_file() {
        return is_nup_file(path).then(|| path.to_path_buf());
    }
    if path.is_dir() {
        let Ok(rd) = fs::read_dir(path) else {
            return None;
        };
        let mut nups = Vec::new();
        for ent in rd.flatten() {
            let p = ent.path();
            if !p.is_file() {
                continue;
            }
            let Some(name) = p.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            let is_ext = p
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.eq_ignore_ascii_case("nup"))
                .unwrap_or(false);
            if is_ext && is_nup_file(&p) {
                nups.push(p);
            }
        }
        nups.sort();
        if nups.len() == 1 {
            return nups.into_iter().next();
        }
    }
    None
}

impl NupReader {
    pub fn open(path: &Path) -> Result<Self> {
        let file = File::open(path).with_context(|| format!("open {}", path.display()))?;
        let file_size = file.metadata()?.len();
        if file_size < NUP_SUPER_SIZE as u64 {
            bail!("{}: not a NUP (too short)", path.display());
        }
        let mut sb = [0u8; NUP_SUPER_SIZE];
        file.read_exact_at(&mut sb, 0)?;

        if &sb[0..3] != b"NUP" {
            bail!("{}: not a NUP", path.display());
        }
        if sb[3] != 1 {
            bail!(
                "{}: NUP format version {}; this reader supports version 1",
                path.display(),
                sb[3]
            );
        }
        let hsize = read_u16_le(&sb, 4) as u64;
        let toc_off = read_u64_le(&sb, 8);
        let toc_size = read_u64_le(&sb, 16);
        let mut toc_sha = [0u8; 32];
        toc_sha.copy_from_slice(&sb[24..56]);
        let blob_raw = read_u64_le(&sb, 56);
        let fsize_raw = read_u64_le(&sb, 64);
        let npkg = read_u32_le(&sb, 72) as usize;
        let flags = read_u32_le(&sb, 76);

        if hsize < NUP_SUPER_SIZE as u64 || toc_off < hsize || flags != 0 {
            bail!("{}: unsupported NUP header", path.display());
        }

        let (blob_off, data_end) = if toc_off == hsize {
            if fsize_raw != file_size {
                bail!(
                    "{}: {} bytes, header says {} (incomplete copy?)",
                    path.display(),
                    file_size,
                    fsize_raw
                );
            }
            let toc_end = toc_off
                .checked_add(toc_size)
                .ok_or_else(|| anyhow!("{}: TOC size overflow", path.display()))?;
            if blob_raw < toc_end || (blob_raw % 16) != 0 || blob_raw > fsize_raw {
                bail!("{}: TOC and data regions overlap", path.display());
            }
            (blob_raw, fsize_raw)
        } else {
            // TOC-at-end layout (upstream ce79692)
            let toc_end = toc_off
                .checked_add(toc_size)
                .ok_or_else(|| anyhow!("{}: TOC size overflow", path.display()))?;
            if toc_end != file_size {
                bail!(
                    "{}: {} bytes, but table of contents ends at {} (incomplete copy?)",
                    path.display(),
                    file_size,
                    toc_end
                );
            }
            (hsize, toc_off)
        };

        if toc_size < NUP_TOC_SIZE as u64 || toc_size > MAX_NUP_TOC_BYTES {
            bail!("{}: invalid NUP TOC size {}", path.display(), toc_size);
        }
        let mut toc = vec![0u8; toc_size as usize];
        file.read_exact_at(&mut toc, toc_off)?;
        if sha256_slice(&toc) != toc_sha {
            bail!(
                "{}: table of contents does not match its SHA-256 (damaged file)",
                path.display()
            );
        }

        if &toc[0..4] != b"TOC\x01" {
            bail!("{}: malformed NUP TOC magic", path.display());
        }
        let tpkg = read_u32_le(&toc, 4) as usize;
        let ndirs = read_u64_le(&toc, 8) as usize;
        let nfiles = read_u64_le(&toc, 16) as usize;
        let pool_off = read_u64_le(&toc, 24) as usize;
        let pool_size = read_u64_le(&toc, 32) as usize;

        let need = NUP_TOC_SIZE
            .checked_add(tpkg.checked_mul(NUP_PKG_SIZE).ok_or_else(|| anyhow!("TOC overflow"))?)
            .and_then(|v| v.checked_add(ndirs.checked_mul(NUP_DIR_SIZE)?))
            .and_then(|v| v.checked_add(nfiles.checked_mul(NUP_FILE_SIZE)?))
            .ok_or_else(|| anyhow!("{}: TOC table size overflow", path.display()))?;

        if tpkg != npkg
            || npkg == 0
            || toc.len() < need
            || pool_off < need
            || pool_off.checked_add(pool_size).map_or(true, |e| e > toc.len())
            || (pool_off - need) % 4 != 0
        {
            bail!("{}: malformed table of contents", path.display());
        }
        let pool = &toc[pool_off..pool_off + pool_size];
        let read_name = |off: u32, len: u32| -> Result<Vec<u8>> {
            let o = off as usize;
            let n = len as usize;
            if o.checked_add(n).map_or(true, |e| e > pool.len()) {
                bail!("{}: name out of bounds", path.display());
            }
            Ok(pool[o..o + n].to_vec())
        };

        let mut p = NUP_TOC_SIZE;
        let mut packages = Vec::with_capacity(npkg);
        for i in 0..npkg {
            let r = &toc[p..p + NUP_PKG_SIZE];
            p += NUP_PKG_SIZE;
            let title_id = read_u64_le(r, 0);
            let root = read_u32_le(r, 8);
            let exefs = read_u32_le(r, 12);
            let romfs = read_u32_le(r, 16);
            let version = read_u32_le(r, 20);
            let kind = r[24];
            let pflags = r[25];
            let r1 = read_u16_le(r, 26);
            let r2 = read_u32_le(r, 28);
            let meta_off = read_u64_le(r, 32);
            let meta_size = read_u32_le(r, 40);
            if kind as usize >= NUP_KIND_NAMES.len() {
                bail!("{}: package {i} has unknown kind {kind}", path.display());
            }
            if r1 != 0 || r2 != 0 || (pflags & !NUP_FLAG_STANDALONE) != 0 {
                bail!(
                    "{}: package {i} has reserved fields or flags set",
                    path.display()
                );
            }
            packages.push(NupPackage {
                index: i,
                title_id,
                root,
                exefs,
                romfs,
                version,
                kind,
                flags: pflags,
                meta_off,
                meta_size,
            });
        }

        let mut dirs = Vec::with_capacity(ndirs);
        for _ in 0..ndirs {
            let r = &toc[p..p + NUP_DIR_SIZE];
            p += NUP_DIR_SIZE;
            let o = read_u32_le(r, 0);
            let n = read_u32_le(r, 4);
            let first = read_u32_le(r, 8);
            let count = read_u32_le(r, 12);
            dirs.push(NupDir {
                name: read_name(o, n)?,
                first,
                count,
            });
        }

        let mut files = Vec::with_capacity(nfiles);
        for _ in 0..nfiles {
            let r = &toc[p..p + NUP_FILE_SIZE];
            p += NUP_FILE_SIZE;
            let o = read_u32_le(r, 0);
            let n = read_u32_le(r, 4);
            let size = read_u64_le(r, 8);
            let extent_off = read_u64_le(r, 16);
            let extent_size = read_u64_le(r, 24);
            let mut sha256 = [0u8; 32];
            sha256.copy_from_slice(&r[32..64]);
            let codec = r[64];
            let cflags = r[65];
            let name = read_name(o, n)?;
            if !matches!(codec, NUP_CODEC_RAW | NUP_CODEC_ZSTD | NUP_CODEC_LZ4B) || cflags != 0 {
                bail!(
                    "{}: file {:?} uses unsupported codec {} or flags {:#x}",
                    path.display(),
                    String::from_utf8_lossy(&name),
                    codec,
                    cflags
                );
            }
            if size > 0 {
                if extent_off < blob_off
                    || extent_off
                        .checked_add(extent_size)
                        .map_or(true, |e| e > data_end)
                    || (extent_off % 16) != 0
                    || extent_size == 0
                    || (codec == NUP_CODEC_RAW && extent_size != size)
                {
                    bail!(
                        "{}: file {:?} extent out of bounds",
                        path.display(),
                        String::from_utf8_lossy(&name)
                    );
                }
            } else if extent_off != 0 || extent_size != 0 || codec != 0 {
                bail!(
                    "{}: empty file {:?} has non-zero extent or codec",
                    path.display(),
                    String::from_utf8_lossy(&name)
                );
            }
            files.push(NupFile {
                name,
                size,
                sha256,
                extent_off,
                extent_size,
                codec,
            });
        }

        let nslots = (pool_off - p) / 4;
        let mut slots = Vec::with_capacity(nslots);
        for i in 0..nslots {
            slots.push(read_u32_le(&toc, p + i * 4));
        }

        for d in &dirs {
            let end = (d.first as usize)
                .checked_add(d.count as usize)
                .ok_or_else(|| anyhow!("{}: dir slot overflow", path.display()))?;
            if end > slots.len() {
                bail!(
                    "{}: folder {:?} slot range out of bounds",
                    path.display(),
                    String::from_utf8_lossy(&d.name)
                );
            }
        }
        let total_nodes = ndirs + nfiles;
        for &s in &slots {
            if s as usize >= total_nodes {
                bail!("{}: child slot {s} out of bounds", path.display());
            }
        }

        // Pre-sort each directory's child slots once at index build time.
        for d in &dirs {
            let first = d.first as usize;
            let count = d.count as usize;
            slots[first..first + count].sort_by(|&a, &b| {
                let sa = a as usize;
                let sb = b as usize;
                let (na, da, ia) = if sa < ndirs {
                    (dirs[sa].name.as_slice(), true, sa)
                } else {
                    (files[sa - ndirs].name.as_slice(), false, sa - ndirs)
                };
                let (nb, db, ib) = if sb < ndirs {
                    (dirs[sb].name.as_slice(), true, sb)
                } else {
                    (files[sb - ndirs].name.as_slice(), false, sb - ndirs)
                };
                na.cmp(nb).then(da.cmp(&db)).then(ia.cmp(&ib))
            });
        }

        // Iterative acyclic DFS check (matches pack_nup.py::_acyclic)
        let mut state = vec![0u8; ndirs];
        for top in 0..ndirs {
            if state[top] != 0 {
                continue;
            }
            state[top] = 1;
            let mut stack: Vec<(usize, usize)> = vec![(top, 0)];
            while let Some((d, idx)) = stack.pop() {
                let first = dirs[d].first as usize;
                let count = dirs[d].count as usize;
                if idx >= count {
                    state[d] = 2;
                    continue;
                }
                stack.push((d, idx + 1));
                let child_slot = slots[first + idx] as usize;
                if child_slot < ndirs {
                    if state[child_slot] == 1 {
                        bail!(
                            "{}: folder {:?} (index {child_slot}) contains itself (damaged file)",
                            path.display(),
                            String::from_utf8_lossy(&dirs[child_slot].name)
                        );
                    }
                    if state[child_slot] == 0 {
                        state[child_slot] = 1;
                        stack.push((child_slot, 0));
                    }
                }
            }
        }

        // Validate referenced child names
        let mut checked = vec![false; total_nodes];
        for d in &dirs {
            let first = d.first as usize;
            let count = d.count as usize;
            for &s in &slots[first..first + count] {
                let si = s as usize;
                if checked[si] {
                    continue;
                }
                checked[si] = true;
                let child_name = if si < ndirs {
                    &dirs[si].name
                } else {
                    &files[si - ndirs].name
                };
                if !is_valid_child_name(child_name) {
                    bail!(
                        "{}: invalid child name {:?}",
                        path.display(),
                        String::from_utf8_lossy(child_name)
                    );
                }
            }
        }

        let mut reader = Self {
            path: path.to_path_buf(),
            file,
            file_size,
            blob_off,
            data_end,
            toc_sha,
            packages,
            dirs,
            files,
            slots,
        };

        for idx in 0..reader.packages.len() {
            let k = &reader.packages[idx];
            if (k.root as usize) >= ndirs
                || (k.exefs != NUP_NO_DIR && (k.exefs as usize) >= ndirs)
                || (k.romfs != NUP_NO_DIR && (k.romfs as usize) >= ndirs)
                || (k.meta_size > 0
                    && k.meta_off
                        .checked_add(k.meta_size as u64)
                        .map_or(true, |e| e > data_end))
            {
                bail!("{}: package {idx} out of bounds", path.display());
            }
            if k.romfs == NUP_NO_DIR && k.exefs != NUP_NO_DIR {
                let inferred = reader.infer_program_romfs(k.root, k.exefs);
                reader.packages[idx].romfs = inferred;
            }
        }

        Ok(reader)
    }

    fn infer_program_romfs(&self, root: u32, exefs_dir: u32) -> u32 {
        let mut matches = Vec::new();
        for (name, is_dir, prog_root) in self.children(root) {
            if !is_dir || name != b"program" {
                continue;
            }
            for (_, is_program, prog_dir) in self.children(prog_root as u32) {
                if !is_program {
                    continue;
                }
                let mut found_exefs = None;
                let mut found_romfs = NUP_NO_DIR;
                for (cname, c_is_dir, cid) in self.children(prog_dir as u32) {
                    if !c_is_dir {
                        continue;
                    }
                    if cname == b"exefs" {
                        found_exefs = Some(cid as u32);
                    } else if cname == b"romfs" {
                        found_romfs = cid as u32;
                    }
                }
                if found_exefs == Some(exefs_dir) {
                    matches.push(found_romfs);
                }
            }
        }
        if matches.len() == 1 {
            matches[0]
        } else {
            NUP_NO_DIR
        }
    }

    /// Returns `(name_bytes, is_dir, index_into_dirs_or_files)`, sorted by name bytes,
    /// omitting `.listing` artifacts (matches `pack_nup.py::children`).
    /// Child slots are pre-sorted during `NupReader::open`.
    pub fn children(&self, dir_idx: u32) -> Vec<(Vec<u8>, bool, usize)> {
        let d = &self.dirs[dir_idx as usize];
        let ndirs = self.dirs.len();
        let first = d.first as usize;
        let count = d.count as usize;
        let mut out = Vec::with_capacity(count);
        for &s in &self.slots[first..first + count] {
            let si = s as usize;
            if si < ndirs {
                out.push((self.dirs[si].name.clone(), true, si));
            } else {
                let fi = si - ndirs;
                if !is_nup_artifact(&self.files[fi].name) {
                    out.push((self.files[fi].name.clone(), false, fi));
                }
            }
        }
        out
    }

    pub fn child_file(&self, dir_idx: u32, name: &[u8]) -> Option<usize> {
        let d = &self.dirs[dir_idx as usize];
        let ndirs = self.dirs.len();
        let first = d.first as usize;
        let count = d.count as usize;
        for &s in &self.slots[first..first + count] {
            let si = s as usize;
            if si >= ndirs {
                let fi = si - ndirs;
                let fname = self.files[fi].name.as_slice();
                if fname == name && !is_nup_artifact(fname) {
                    return Some(fi);
                }
            }
        }
        None
    }

    pub fn tree_bytes(&self, dir_idx: u32) -> u64 {
        let mut total = 0u64;
        let mut stack = vec![dir_idx];
        while let Some(d) = stack.pop() {
            for (_, is_dir, idx) in self.children(d) {
                if is_dir {
                    stack.push(idx as u32);
                } else {
                    total = total.saturating_add(self.files[idx].size);
                }
            }
        }
        total
    }

    pub fn collect_dir_files(
        &self,
        dir_idx: u32,
        prefix: &str,
        skip_dotfiles: bool,
    ) -> Result<Vec<(String, usize)>> {
        let mut out = Vec::new();
        let mut stack: Vec<(u32, String)> = vec![(dir_idx, prefix.to_string())];
        while let Some((d, pre)) = stack.pop() {
            let kids = self.children(d);
            for (name_bytes, is_dir, idx) in kids.into_iter().rev() {
                if skip_dotfiles && name_bytes.starts_with(b".") {
                    continue;
                }
                let name = std::str::from_utf8(&name_bytes).with_context(|| {
                    format!(
                        "{}: non-UTF8 path component {:?}",
                        self.path.display(),
                        String::from_utf8_lossy(&name_bytes)
                    )
                })?;
                let full = if pre.is_empty() {
                    name.to_string()
                } else {
                    format!("{pre}/{name}")
                };
                if is_dir {
                    stack.push((idx as u32, full));
                } else {
                    out.push((full, idx));
                }
            }
        }
        Ok(out)
    }

    /// Streams uncompressed bytes of `file_idx` into `on_bytes`, verifying both
    /// exact logical size and SHA-256 against the NUP TOC.
    pub fn stream_file<F>(&self, file_idx: usize, mut on_bytes: F) -> Result<u64>
    where
        F: FnMut(&[u8]) -> Result<()>,
    {
        let f = &self.files[file_idx];
        let fname = String::from_utf8_lossy(&f.name);
        let mut h = Sha256::new();
        let mut written = 0u64;

        if f.size == 0 {
            let digest: [u8; 32] = h.finalize().into();
            if digest != f.sha256 {
                bail!(
                    "{}: empty file '{}' SHA-256 mismatch",
                    self.path.display(),
                    fname
                );
            }
            return Ok(0);
        }

        match f.codec {
            NUP_CODEC_RAW => {
                let mut buf = vec![0u8; (4 << 20).min(f.extent_size as usize).max(1)];
                let mut pos = 0u64;
                while pos < f.extent_size {
                    let take = ((f.extent_size - pos) as usize).min(buf.len());
                    self.file
                        .read_exact_at(&mut buf[..take], f.extent_off + pos)?;
                    h.update(&buf[..take]);
                    on_bytes(&buf[..take])?;
                    written += take as u64;
                    pos += take as u64;
                }
            }
            NUP_CODEC_ZSTD => {
                #[cfg(has_zstd)]
                {
                    thread_local! {
                        static TLS_NUP_ZSTD: std::cell::RefCell<Option<(crate::ffi::ZstdDStream, Vec<u8>, Vec<u8>)>> = const { std::cell::RefCell::new(None) };
                    }
                    TLS_NUP_ZSTD.with(|cell| -> Result<()> {
                        let mut opt = cell.borrow_mut();
                        if opt.is_none() {
                            *opt = Some((
                                crate::ffi::ZstdDStream::new()?,
                                vec![0u8; 256 * 1024],
                                vec![0u8; 256 * 1024],
                            ));
                        }
                        let (dstream, in_buf, out_buf) = opt.as_mut().unwrap();
                        dstream.reset()?;
                        let mut pos = 0u64;
                        let mut last_ret = 1usize;
                        while pos < f.extent_size {
                            let take = ((f.extent_size - pos) as usize).min(in_buf.len());
                            self.file
                                .read_exact_at(&mut in_buf[..take], f.extent_off + pos)?;
                            pos += take as u64;

                            let mut in_pos = 0usize;
                            while in_pos < take {
                                let mut out_pos = 0usize;
                                let prev_in = in_pos;
                                let ret = dstream.decompress_step(
                                    &in_buf[..take],
                                    &mut in_pos,
                                    out_buf,
                                    &mut out_pos,
                                )?;
                                last_ret = ret;
                                if out_pos > 0 {
                                    written = written.saturating_add(out_pos as u64);
                                    if written > f.size {
                                        bail!(
                                            "{}: '{}' zstd output exceeded declared size {}",
                                            self.path.display(),
                                            fname,
                                            f.size
                                        );
                                    }
                                    h.update(&out_buf[..out_pos]);
                                    on_bytes(&out_buf[..out_pos])?;
                                }
                                if in_pos == prev_in && out_pos == 0 {
                                    if ret == 0 {
                                        break;
                                    }
                                    bail!(
                                        "{}: '{}' zstd stream stalled",
                                        self.path.display(),
                                        fname
                                    );
                                }
                            }
                        }
                        if last_ret != 0 {
                            bail!(
                                "{}: '{}' truncated zstd frame",
                                self.path.display(),
                                fname
                            );
                        }
                        Ok(())
                    })?;
                }
                #[cfg(not(has_zstd))]
                {
                    bail!(
                        "{}: '{}' uses Zstd compression, but libzstd is not linked",
                        self.path.display(),
                        fname
                    );
                }
            }
            NUP_CODEC_LZ4B => {
                if f.extent_size < NUP_LZ4B_HEADER_SIZE as u64 {
                    bail!("{}: '{}': truncated LZ4B header", self.path.display(), fname);
                }
                let mut hdr = [0u8; NUP_LZ4B_HEADER_SIZE];
                self.file.read_exact_at(&mut hdr, f.extent_off)?;
                if &hdr[0..4] != b"LZ4B" {
                    bail!("{}: '{}': invalid LZ4B magic", self.path.display(), fname);
                }
                let shift = read_u32_le(&hdr, 4);
                let count = read_u32_le(&hdr, 8) as u64;
                let lflags = read_u32_le(&hdr, 12);
                if !(12..=16).contains(&shift) || lflags != 0 {
                    bail!("{}: '{}': invalid LZ4B header", self.path.display(), fname);
                }
                let block_size = 1u64 << shift;
                let expected_count = f.size.div_ceil(block_size);
                if count != expected_count {
                    bail!(
                        "{}: '{}': invalid LZ4B block count",
                        self.path.display(),
                        fname
                    );
                }
                let table_bytes = (count + 1)
                    .checked_mul(8)
                    .ok_or_else(|| anyhow!("LZ4B offset table overflow"))?;
                let table_size = (NUP_LZ4B_HEADER_SIZE as u64)
                    .checked_add(table_bytes)
                    .ok_or_else(|| anyhow!("LZ4B table_size overflow"))?;
                if table_size > f.extent_size {
                    bail!(
                        "{}: '{}': truncated LZ4B offset table",
                        self.path.display(),
                        fname
                    );
                }
                let mut table_raw = vec![0u8; table_bytes as usize];
                self.file
                    .read_exact_at(&mut table_raw, f.extent_off + NUP_LZ4B_HEADER_SIZE as u64)?;
                let first = read_u64_le(&table_raw, 0);
                let last = read_u64_le(&table_raw, (count as usize) * 8);
                if first != table_size || last != f.extent_size {
                    bail!(
                        "{}: '{}': invalid LZ4B extent bounds",
                        self.path.display(),
                        fname
                    );
                }
                let mut block_start = first;
                for blk in 0..(count as usize) {
                    let block_end = read_u64_le(&table_raw, (blk + 1) * 8);
                    let raw_size = block_size.min(f.size - (blk as u64) * block_size);
                    if block_end <= block_start || block_end > f.extent_size {
                        bail!(
                            "{}: '{}': invalid LZ4B block {blk} bounds",
                            self.path.display(),
                            fname
                        );
                    }
                    let stored_size = block_end - block_start;
                    if stored_size > raw_size {
                        bail!(
                            "{}: '{}': invalid LZ4B block {blk} size",
                            self.path.display(),
                            fname
                        );
                    }
                    let mut comp = vec![0u8; stored_size as usize];
                    self.file
                        .read_exact_at(&mut comp, f.extent_off + block_start)?;
                    let plain = if stored_size < raw_size {
                        crate::ffi::lz4_raw_decompress(&comp, raw_size as usize)?
                    } else {
                        comp
                    };
                    h.update(&plain);
                    on_bytes(&plain)?;
                    written += plain.len() as u64;
                    block_start = block_end;
                }
            }
            other => bail!(
                "{}: '{}': unsupported codec {other}",
                self.path.display(),
                fname
            ),
        }

        let digest: [u8; 32] = h.finalize().into();
        if written != f.size || digest != f.sha256 {
            bail!(
                "{}: '{}' does not match its size or SHA-256 (damaged file)",
                self.path.display(),
                fname
            );
        }
        Ok(written)
    }

    pub fn read_file(&self, file_idx: usize) -> Result<Vec<u8>> {
        let size = self.files[file_idx].size;
        if size > MAX_NUP_INMEM_FILE {
            bail!(
                "{}: file '{}' ({} bytes) exceeds in-memory read cap",
                self.path.display(),
                String::from_utf8_lossy(&self.files[file_idx].name),
                size
            );
        }
        let mut out = Vec::with_capacity(size as usize);
        self.stream_file(file_idx, |chunk| {
            out.extend_from_slice(chunk);
            Ok(())
        })?;
        Ok(out)
    }

    /// Reads package control metadata (TLV block with PR #20 shift handling + fallback `control.nacp`).
    pub fn package_control_meta(
        &self,
        pkg_idx: usize,
        fallback_idx: Option<usize>,
    ) -> Result<Option<ControlNacp>> {
        let mut merged: HashMap<u16, Vec<u8>> = HashMap::new();
        let order: Vec<usize> = match fallback_idx {
            Some(fb) if fb != pkg_idx => vec![fb, pkg_idx],
            _ => vec![pkg_idx],
        };

        for idx in order {
            let pkg = &self.packages[idx];
            let mut recs: Vec<(u16, Vec<u8>)> = Vec::new();
            if pkg.meta_size > 0 {
                if (pkg.meta_size as u64) > MAX_NUP_META_BYTES {
                    bail!(
                        "{}: package {idx} meta block too large ({} bytes)",
                        self.path.display(),
                        pkg.meta_size
                    );
                }
                let mut raw = vec![0u8; pkg.meta_size as usize];
                self.file.read_exact_at(&mut raw, pkg.meta_off)?;
                let mut p = 0usize;
                while p + NUP_TLV_SIZE <= raw.len() {
                    let t = read_u16_le(&raw, p);
                    let n = read_u32_le(&raw, p + 4) as usize;
                    p += NUP_TLV_SIZE;
                    if p.checked_add(n).map_or(true, |e| e > raw.len()) {
                        bail!(
                            "{}: package {idx} meta record {t:#x} runs past its block",
                            self.path.display()
                        );
                    }
                    recs.push((t, raw[p..p + n].to_vec()));
                    p += n;
                }
            }
            let shifted = detect_shifted_meta(&recs);
            let mut pkg_map: HashMap<u16, Vec<u8>> = HashMap::new();
            for (t, v) in recs {
                let effective_t = if shifted { t.saturating_add(1) } else { t };
                pkg_map.entry(effective_t).or_insert(v);
            }
            if !pkg_map.get(&NUP_TLV_NACP).map_or(false, |v| is_nacp_like(v)) {
                if let Some(fi) = self.child_file(pkg.root, b"control.nacp") {
                    if self.files[fi].size == NUP_NACP_SIZE as u64 {
                        if let Ok(data) = self.read_file(fi) {
                            if is_nacp_like(&data) {
                                pkg_map.insert(NUP_TLV_NACP, data);
                            }
                        }
                    }
                }
            }
            if let Some(b) = pkg_map.get(&NUP_TLV_NACP) {
                if !is_nacp_like(b) {
                    pkg_map.remove(&NUP_TLV_NACP);
                }
            }
            for (k, v) in pkg_map {
                merged.insert(k, v);
            }
        }

        let nacp_bytes = merged.get(&NUP_TLV_NACP).filter(|v| is_nacp_like(v));
        let icon_bytes = merged
            .get(&NUP_TLV_ICON)
            .filter(|v| is_image_bytes(v))
            .cloned()
            .or_else(|| {
                let licons = merged
                    .get(&NUP_TLV_LICONS)
                    .map(|p| parse_localized_icons(p))
                    .unwrap_or_default();
                licons
                    .get("en-us")
                    .or_else(|| licons.get("en"))
                    .or_else(|| licons.values().next())
                    .filter(|v| is_image_bytes(v))
                    .cloned()
            });

        if nacp_bytes.is_none() && icon_bytes.is_none() {
            return Ok(None);
        }

        let mut ctrl = if let Some(nb) = nacp_bytes {
            parse_control_nacp(nb)
        } else {
            ControlNacp {
                title: String::new(),
                publisher: String::new(),
                version: String::new(),
                icon_jpg: None,
                raw_nacp: None,
            }
        };
        if let Some(ic) = icon_bytes {
            ctrl.icon_jpg = Some(ic);
        }
        Ok(Some(ctrl))
    }

    pub fn scan(&self, want_title_id: Option<&str>) -> Result<NupScan> {
        self.scan_with_program(want_title_id, None)
    }

    pub fn scan_with_program(
        &self,
        want_title_id: Option<&str>,
        want_program_index: Option<u32>,
    ) -> Result<NupScan> {
        let want_tid = match want_title_id.filter(|s| !s.trim().is_empty()) {
            Some(s) => Some(
                u64::from_str_radix(s.trim().trim_start_matches("0x").trim_start_matches("0X"), 16)
                    .with_context(|| format!("invalid title_id '{s}'"))?,
            ),
            None => None,
        };

        let bases: Vec<usize> = self
            .packages
            .iter()
            .filter(|k| k.kind == NUP_KIND_BASE)
            .map(|k| k.index)
            .collect();
        let updates: Vec<usize> = self
            .packages
            .iter()
            .filter(|k| k.kind == NUP_KIND_UPDATE)
            .map(|k| k.index)
            .collect();

        if bases.is_empty()
            && (updates.is_empty()
                || updates
                    .iter()
                    .any(|&i| (self.packages[i].flags & NUP_FLAG_STANDALONE) == 0))
        {
            bail!(
                "{}: no base game: pack the base game and its update into one NUP, or use updates marked standalone_update with complete exefs/ and romfs/",
                self.path.display()
            );
        }

        let mut pid_by_pkg: HashMap<usize, u64> = HashMap::new();
        for &idx in bases.iter().chain(updates.iter()) {
            let k = &self.packages[idx];
            if k.exefs != NUP_NO_DIR {
                if let Some(fi) = self.child_file(k.exefs, b"main.npdm") {
                    let npdm = self.read_file(fi)?;
                    let pid = npdm_program_id(
                        &npdm,
                        &format!("{} package {idx} exefs/main.npdm", self.path.display()),
                    )?;
                    pid_by_pkg.insert(idx, pid);
                }
            }
        }
        if pid_by_pkg.is_empty() {
            bail!(
                "{}: no exefs/main.npdm in the base or updates",
                self.path.display()
            );
        }

        let mut progs: BTreeMap<u32, u64> = BTreeMap::new();
        let mut unique_ids: Vec<u64> = pid_by_pkg.values().copied().collect();
        unique_ids.sort_unstable();
        unique_ids.dedup();

        let mut app_key: Option<u64> = None;
        for &x in &unique_ids {
            let p_idx = program_index(x).ok_or_else(|| {
                anyhow!(
                    "{}: program ID {x:016X} is not a base title ID nor a program of one",
                    self.path.display()
                )
            })?;
            let k = application_key(x);
            if let Some(prev) = app_key {
                if prev != k {
                    bail!(
                        "{}: base and updates have different application IDs",
                        self.path.display()
                    );
                }
            } else {
                app_key = Some(k);
            }
            if progs.insert(p_idx, x).is_some() {
                bail!(
                    "{}: duplicate program index {p_idx} with differing platform IDs",
                    self.path.display()
                );
            }
        }

        let by_id: HashMap<u64, u32> = progs.iter().map(|(&i, &id)| (id, i)).collect();
        let min_prog = *progs.keys().next().unwrap();
        let owner = |k: &NupPackage| -> u32 {
            if let Some(&pid) = pid_by_pkg.get(&k.index) {
                return by_id[&pid];
            }
            by_id
                .get(&k.title_id)
                .or_else(|| by_id.get(&(k.title_id & !0x800)))
                .copied()
                .unwrap_or(min_prog)
        };

        let mut per: BTreeMap<u32, (Vec<usize>, BTreeMap<u32, usize>)> = progs
            .keys()
            .map(|&i| (i, (Vec::new(), BTreeMap::new())))
            .collect();
        for &idx in bases.iter().chain(updates.iter()) {
            let k = &self.packages[idx];
            let ow = owner(k);
            let entry = per.get_mut(&ow).unwrap();
            if k.kind == NUP_KIND_BASE {
                entry.0.push(idx);
            } else {
                if k.version == 0 {
                    bail!("{}: an update of version 0", self.path.display());
                }
                if entry.1.insert(k.version, idx).is_some() {
                    bail!(
                        "{}: two updates of version {}",
                        self.path.display(),
                        k.version
                    );
                }
            }
        }
        for (pi, (b, _)) in &per {
            if b.len() > 1 {
                bail!(
                    "{}: {} base packages of program {pi}",
                    self.path.display(),
                    b.len()
                );
            }
        }

        // Choose program: explicit want_program_index -> exact want_tid match -> Switch 2 program (04...) -> program 0 -> lowest program
        let chosen_prog_idx = if let Some(req_idx) = want_program_index {
            if progs.contains_key(&req_idx) {
                req_idx
            } else {
                let avail: Vec<String> = progs.keys().map(|k| k.to_string()).collect();
                bail!(
                    "{}: requested program_index {req_idx} not found (available: [{}])",
                    self.path.display(),
                    avail.join(", ")
                );
            }
        } else if let Some(wt) = want_tid {
            progs
                .iter()
                .find(|(_, &id)| id == wt)
                .or_else(|| {
                    progs
                        .iter()
                        .find(|(_, &id)| (id & !LOW_MASK) == (wt & !LOW_MASK))
                })
                .map(|(&i, _)| i)
                .unwrap_or(min_prog)
        } else if let Some((&sw2_idx, _)) = progs.iter().find(|(_, &id)| (id >> 56) == 0x04) {
            sw2_idx
        } else if progs.contains_key(&0) {
            0
        } else {
            min_prog
        };

        let program_id = progs[&chosen_prog_idx];
        let app_id = program_id & !LOW_MASK;
        let (b_list, update_pkgs) = per.remove(&chosen_prog_idx).unwrap();
        let base_pkg = b_list
            .first()
            .copied()
            .filter(|&bi| self.tree_bytes(self.packages[bi].root) > 0);
        let meta_fallback_pkg = bases.first().copied().or(Some(0));

        // Collect sibling programs' latest non-empty RomFS (e.g. Program 0 for a Switch 2 Edition)
        let mut sibling_romfs: BTreeMap<u32, (u64, u32)> = BTreeMap::new();
        for (sib_idx, (sib_bases, sib_upds)) in per {
            let Some(&sib_pid) = progs.get(&sib_idx) else {
                continue;
            };
            let latest_romfs = sib_upds
                .values()
                .rev()
                .copied()
                .chain(sib_bases.iter().copied())
                .map(|pi| self.packages[pi].romfs)
                .find(|&d| d != NUP_NO_DIR && self.tree_bytes(d) > 0);
            if let Some(rdir) = latest_romfs {
                sibling_romfs.insert(sib_idx, (sib_pid, rdir));
            }
        }

        let mut dlc_pkgs = BTreeMap::new();
        for k in &self.packages {
            if k.kind != NUP_KIND_ADDON {
                continue;
            }
            if dlc_index_exact(k.title_id, program_id).is_none() {
                bail!(
                    "{}: {:016X} is not a DLC of {:016X}",
                    self.path.display(),
                    k.title_id,
                    program_id
                );
            }
            if k.romfs == NUP_NO_DIR {
                bail!(
                    "{}: DLC {:016X} has no romfs/",
                    self.path.display(),
                    k.title_id
                );
            }
            if dlc_pkgs.insert(k.title_id, k.index).is_some() {
                bail!(
                    "{}: DLC {:016X} appears more than once",
                    self.path.display(),
                    k.title_id
                );
            }
        }

        Ok(NupScan {
            program_id,
            app_id,
            base_pkg,
            update_pkgs,
            dlc_pkgs,
            meta_fallback_pkg,
            sibling_romfs,
        })
    }
}

// ---------- Dump Folder Scanner (scripts/pack_dump.py) ----------

pub struct DumpScan {
    pub program_id: u64,
    pub app_id: u64,
    pub base_dir: Option<PathBuf>,
    pub update_dirs: BTreeMap<u32, PathBuf>,
    pub dlc_romfs_dirs: BTreeMap<u64, PathBuf>,
}

fn dump_has_code(dir: &Path) -> bool {
    dir.join("exefs").join("main.npdm").is_file()
}

fn dump_is_version_dir(dir: &Path) -> bool {
    dump_has_code(dir) && dir.join("romfs").is_dir()
}

fn dump_updates(folder: &Path) -> BTreeMap<u32, PathBuf> {
    let mut out = BTreeMap::new();
    let udir = folder.join("updates");
    let Ok(rd) = fs::read_dir(&udir) else {
        return out;
    };
    for ent in rd.flatten() {
        let p = ent.path();
        if !p.is_dir() {
            continue;
        }
        let Some(name) = p.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if !name.is_empty() && name.bytes().all(|b| b.is_ascii_digit()) {
            if let Ok(ver) = name.parse::<u32>() {
                if ver > 0 {
                    out.insert(ver, p);
                }
            }
        }
    }
    out
}

fn dump_base_of(folder: &Path) -> Option<PathBuf> {
    let sub = folder.join("base");
    if dump_has_code(&sub) {
        return Some(sub);
    }
    if dump_is_version_dir(folder) {
        return Some(folder.to_path_buf());
    }
    None
}

pub fn is_dump_folder(path: &Path) -> bool {
    if !path.is_dir() {
        return false;
    }
    let ups = dump_updates(path);
    if let Some(base) = dump_base_of(path) {
        base.join("romfs").is_dir() || ups.values().any(|p| p.join("romfs").is_dir())
    } else {
        ups.values().any(|p| dump_is_version_dir(p))
    }
}

pub fn scan_dump_folder(folder: &Path) -> Result<DumpScan> {
    if !is_dump_folder(folder) {
        bail!(
            "{}: no base/exefs/main.npdm with a RomFS in base/ or updates/<version>/, nor exefs/main.npdm and romfs directly",
            folder.display()
        );
    }
    let base_dir = dump_base_of(folder);
    let update_dirs = dump_updates(folder);
    let npdm_owner = base_dir
        .as_ref()
        .or_else(|| {
            update_dirs
                .iter()
                .rev()
                .find(|(_, p)| dump_is_version_dir(p))
                .map(|(_, p)| p)
        })
        .ok_or_else(|| anyhow!("{}: no version folder with main.npdm", folder.display()))?;

    let npdm_path = npdm_owner.join("exefs").join("main.npdm");
    let npdm_bytes = fs::read(&npdm_path).with_context(|| format!("read {}", npdm_path.display()))?;
    let program_id = npdm_program_id(&npdm_bytes, &npdm_path.display().to_string())?;
    if program_index(program_id).is_none() {
        bail!(
            "{}: program ID {program_id:016X} is not a base title ID nor a program of one",
            folder.display()
        );
    }
    let app_id = program_id & !LOW_MASK;

    let mut dlc_romfs_dirs = BTreeMap::new();
    let dlc_root = folder.join("dlc");
    if dlc_root.is_dir() {
        let mut entries: Vec<PathBuf> = fs::read_dir(&dlc_root)?
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.is_dir())
            .collect();
        entries.sort();
        for d in entries {
            let Some(name) = d.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            let tid = u64::from_str_radix(name, 16)
                .with_context(|| format!("{}: not a DLC title ID", d.display()))?;
            if dlc_index_exact(tid, program_id).is_none() {
                bail!(
                    "{}: {tid:016X} is not a DLC of {program_id:016X}",
                    d.display()
                );
            }
            let mut roms = Vec::new();
            for sub in fs::read_dir(&d)?.flatten() {
                let sp = sub.path();
                if sp.is_dir() {
                    let cand = sp.join("romfs");
                    if cand.is_dir() {
                        roms.push(cand);
                    }
                }
            }
            roms.sort();
            if roms.is_empty() && d.join("romfs").is_dir() {
                roms.push(d.join("romfs"));
            }
            if roms.len() != 1 {
                bail!(
                    "{}: expected one <n>/romfs folder, found {}",
                    d.display(),
                    roms.len()
                );
            }
            dlc_romfs_dirs.insert(tid, roms.into_iter().next().unwrap());
        }
    }

    Ok(DumpScan {
        program_id,
        app_id,
        base_dir,
        update_dirs,
        dlc_romfs_dirs,
    })
}

pub fn read_dump_optional_control(ver_dir: &Path) -> Option<ControlNacp> {
    let nacp_bytes = [ver_dir.join("control.nacp"), ver_dir.join("control").join("control.nacp")]
        .into_iter()
        .find_map(|p| fs::read(p).ok().filter(|b| is_nacp_like(b)));

    let icon_candidates = [
        ver_dir.join("icon.jpg"),
        ver_dir.join("icon.jpeg"),
        ver_dir.join("icon.png"),
        ver_dir.join("icon_AmericanEnglish.dat"),
        ver_dir.join("control").join("icon.jpg"),
        ver_dir.join("control").join("icon.jpeg"),
        ver_dir.join("control").join("icon.png"),
        ver_dir.join("control").join("icon_AmericanEnglish.dat"),
        ver_dir.join("art").join("icon.jpg"),
        ver_dir.join("art").join("icon.jpeg"),
        ver_dir.join("art").join("icon.png"),
    ];
    let mut icon_bytes = icon_candidates
        .into_iter()
        .find_map(|p| fs::read(p).ok().filter(|b| is_image_bytes(b)));

    if icon_bytes.is_none() {
        for dir in [ver_dir.to_path_buf(), ver_dir.join("control")] {
            let Ok(rd) = fs::read_dir(&dir) else {
                continue;
            };
            let mut dat_paths: Vec<PathBuf> = rd
                .flatten()
                .filter_map(|e| {
                    let name = e.file_name().to_str()?.to_string();
                    if name.starts_with("icon_") && name.ends_with(".dat") {
                        Some(e.path())
                    } else {
                        None
                    }
                })
                .collect();
            dat_paths.sort();
            if let Some(bytes) = dat_paths
                .into_iter()
                .find_map(|p| fs::read(p).ok().filter(|b| is_image_bytes(b)))
            {
                icon_bytes = Some(bytes);
                break;
            }
        }
    }

    if nacp_bytes.is_none() && icon_bytes.is_none() {
        return None;
    }
    let mut ctrl = if let Some(nb) = nacp_bytes {
        parse_control_nacp(&nb)
    } else {
        ControlNacp {
            title: String::new(),
            publisher: String::new(),
            version: String::new(),
            icon_jpg: None,
            raw_nacp: None,
        }
    };
    if let Some(ic) = icon_bytes {
        ctrl.icon_jpg = Some(ic);
    }
    Some(ctrl)
}

pub fn host_dir_tree_bytes(dir: &Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![dir.to_path_buf()];
    while let Some(cur) = stack.pop() {
        let Ok(rd) = fs::read_dir(&cur) else {
            continue;
        };
        for ent in rd.flatten() {
            let name_os = ent.file_name();
            if let Some(s) = name_os.to_str() {
                if s == ".DS_Store" || s.starts_with("._") || s == ".listing" {
                    continue;
                }
            }
            let p = ent.path();
            if let Ok(ft) = ent.file_type() {
                if ft.is_dir() {
                    stack.push(p);
                } else if ft.is_file() {
                    if let Ok(m) = ent.metadata() {
                        total = total.saturating_add(m.len());
                    }
                }
            }
        }
    }
    total
}

pub fn collect_host_dir_files(
    root: &Path,
    prefix: &str,
    skip_dotfiles: bool,
) -> Result<Vec<(String, PathBuf, u64)>> {
    let mut out = Vec::new();
    if !root.is_dir() {
        return Ok(out);
    }
    fn walk(
        cur: &Path,
        pre: &str,
        skip_dotfiles: bool,
        out: &mut Vec<(String, PathBuf, u64)>,
    ) -> Result<()> {
        let mut entries: Vec<_> = fs::read_dir(cur)
            .with_context(|| format!("read_dir {}", cur.display()))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        entries.sort_by_key(|e| e.file_name());
        for ent in entries {
            let fname_os = ent.file_name();
            let Some(fname) = fname_os.to_str() else {
                bail!("non-UTF8 file name under {}", cur.display());
            };
            if fname == ".DS_Store" || fname.starts_with("._") || fname == ".listing" {
                continue;
            }
            if skip_dotfiles && fname.starts_with('.') {
                continue;
            }
            if !is_valid_child_name(fname.as_bytes()) {
                bail!("unsafe file name '{fname}' under {}", cur.display());
            }
            let p = ent.path();
            let ft = ent.file_type()?;
            let rel = if pre.is_empty() {
                fname.to_string()
            } else {
                format!("{pre}/{fname}")
            };
            if ft.is_dir() {
                walk(&p, &rel, skip_dotfiles, out)?;
            } else if ft.is_file() {
                let sz = ent.metadata()?.len();
                out.push((rel, p, sz));
            }
        }
        Ok(())
    }
    walk(root, prefix, skip_dotfiles, &mut out)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn make_temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("nx18_nup_dump_{tag}_{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn fake_nacp(title: &str) -> Vec<u8> {
        let mut buf = vec![0u8; 0x4000];
        let b = title.as_bytes();
        buf[..b.len()].copy_from_slice(b);
        buf
    }

    #[test]
    fn test_read_dump_optional_control_nested_control_and_art_icons() {
        let root = make_temp_dir("control_nested");
        let ctrl_dir = root.join("control");
        fs::create_dir_all(&ctrl_dir).unwrap();
        fs::write(ctrl_dir.join("control.nacp"), fake_nacp("Fire Emblem")).unwrap();
        let fake_jpg = b"\xFF\xD8\xFF\xE0\x00\x10JFIF";
        fs::write(ctrl_dir.join("icon_AmericanEnglish.dat"), fake_jpg).unwrap();

        let parsed = read_dump_optional_control(&root).expect("should read control/ nacp and icon");
        assert_eq!(parsed.title, "Fire Emblem");
        assert_eq!(parsed.icon_jpg.as_deref(), Some(&fake_jpg[..]));
        let _ = fs::remove_dir_all(&root);

        let root2 = make_temp_dir("art_icon");
        let art_dir = root2.join("art");
        fs::create_dir_all(&art_dir).unwrap();
        let fake_png = b"\x89PNG\r\n\x1a\nFAKEPNG";
        fs::write(art_dir.join("icon.png"), fake_png).unwrap();

        let parsed2 = read_dump_optional_control(&root2).expect("should read art/icon.png");
        assert_eq!(parsed2.icon_jpg.as_deref(), Some(&fake_png[..]));
        let _ = fs::remove_dir_all(&root2);
    }
}
