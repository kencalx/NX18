//! NXFormat 1.0.4 (wire versions 0.2 and 0.3) validator, inspector, extractor,
//! and Switch archive -> `.nx` Virtual Cartridge converter.
//!
//! Pure-Rust implementation matching SPEC.md 1.0.4 and `scripts/pack_nx.py`.
//! Supports both RAW (`codec = 0`) and Zstandard (`codec = 1`) blocks on macOS and iOS.
//! Writing `.nx` archives compresses chunks with Zstd on macOS (`#[cfg(all(has_zstd, not(target_os = "ios")))]`)
//! and stores SHA-256 content-deduplicated RAW chunks on iOS (since iOS links `zstddeclib.c` only).

use crate::nx_archive::{
    self, canonicalize_nso_modules, enumerate_switch_romfs, extract_plain_dnca_dlc,
    extract_plain_dnca_snapshot, is_clean_display_name, open_package, parse_cnmt_from_nca,
    parse_control_nacp, probe_plain_dnca_dlc_tid, read_control_nca, BktrRomfsReader, ControlNacp,
    NcaReader, Pfs0Reader, ProdKeys, ReadAt, SwitchRomfsFile,
};
use crate::romfs_img::{
    crc32c, write_nx_virtual_romfs_image, NxBlockEntry, RomfsImage, ALIGN, HEAD_SIZE, MAGIC1,
};
use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::fs::{self, File};
use std::io::{BufWriter, Seek, SeekFrom, Write};
use crate::io_at::FileReadAt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub const NX_PAGE: usize = 4096;
pub const NX_DATA_START: u64 = 8192;
pub const NX_CHECK_SIZE: usize = 16384;
pub const NX_NO: u32 = 0xFFFF_FFFF;
pub const NX18_MAGIC: &[u8; 4] = b"N18C";
pub const LEGACY_NX_MAGIC: &[u8; 4] = b"NXAR";
pub const NX18_SEAL_TAG: &[u8; 8] = b"NX18S001";
pub const NX18_SEAL_CRC_XOR: u32 = 0x4E58_3138;
pub const NX18_CART_SEAL_DOMAIN: &[u8; 32] = b"NX18-EXCLUSIVE-VIRTUAL-CART-V01!";
const MIB: u64 = 1 << 20;
const INT64_MAX: u64 = i64::MAX as u64;

const HEADER_SIZE: usize = 256;
const CATALOG_SIZE: usize = 128;
const APP_SIZE: usize = 80;
const PROGRAM_SIZE: usize = 64;
const SNAPSHOT_SIZE: usize = 120;
const LOCAL_SIZE: usize = 24;
const DEPEND_SIZE: usize = 56;
const EXT_SIZE: usize = 32;
const MEDIA_HEAD_SIZE: usize = 32;
const MEDIA_REC_SIZE: usize = 64;
const MANIFEST_SIZE: usize = 96;
const DIR_SIZE: usize = 16;
const ENT_SIZE: usize = 24;
const FILE_SIZE: usize = 64;
const BLOCK_SIZE: usize = 24;
const HISTORY_ROW_SIZE: usize = 48;

pub const SNAP_BASE: u8 = 0;
pub const SNAP_UPDATE: u8 = 1;
pub const SNAP_DLC: u8 = 2;
pub const SNAP_STANDALONE: u8 = 3;
pub const SNAP_UNKNOWN: u8 = 4;

const MEDIA_PNG: u16 = 1;
const MEDIA_JPEG: u16 = 2;
const MEDIA_NPDM: u16 = 3;
const MEDIA_NACP: u16 = 4;
const MEDIA_OPAQUE: u16 = 5;

const EXT_FIRMWARE: u32 = 0x0001_0001;
const EXT_LANGUAGES: u32 = 0x0001_0002;
const EXT_REGIONS: u32 = 0x0001_0003;
const EXT_HISTORY: u32 = 0x0001_0004;
const EXT_NATIVE: u32 = 0x0001_0005;
const EXT_RECIPES: u32 = 0x0001_0006;
const EXT_RESOURCES: u32 = 0x0001_0008;
const EXT_EXTRA: u32 = 0x0001_0009;

const DAMAGE_CODES: &[&str] = &[
    "length",
    "bounds",
    "structure",
    "padding",
    "catalog_hash",
    "manifest_hash",
    "index_hash",
];

// ---------- Structured NX Error ----------

#[derive(Debug, Clone)]
pub struct NxError {
    pub code: &'static str,
    pub message: String,
}

impl NxError {
    pub fn new(code: &'static str, msg: impl Into<String>) -> Self {
        Self {
            code,
            message: msg.into(),
        }
    }
}

impl fmt::Display for NxError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[nx:{}] {}", self.code, self.message)
    }
}

impl std::error::Error for NxError {}

fn nx_err<T>(code: &'static str, msg: impl Into<String>) -> Result<T> {
    Err(NxError::new(code, msg).into())
}

pub fn error_code(err: &anyhow::Error) -> Option<&'static str> {
    err.downcast_ref::<NxError>().map(|e| e.code)
}

#[inline]
fn align_up(x: u64, a: u64) -> u64 {
    (x + a - 1) & !(a - 1)
}

#[inline]
fn align_up_usize(x: usize, a: usize) -> usize {
    (x + a - 1) & !(a - 1)
}

fn read_u16(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes(b[off..off + 2].try_into().unwrap())
}

fn read_u32(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes(b[off..off + 4].try_into().unwrap())
}

fn read_u64(b: &[u8], off: usize) -> u64 {
    u64::from_le_bytes(b[off..off + 8].try_into().unwrap())
}

fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize().into()
}

fn valid_lang_tag(raw: &[u8]) -> bool {
    if raw.is_empty() || raw.len() > 63 {
        return false;
    }
    for sub in raw.split(|&c| c == b'-') {
        if sub.is_empty() || sub.len() > 8 {
            return false;
        }
        if !sub
            .iter()
            .all(|&c| (b'a'..=b'z').contains(&c) || (b'0'..=b'9').contains(&c))
        {
            return false;
        }
    }
    true
}

/// Position-indexed AES-128-CTR container seal binding Virtual Carts exclusively to NX18.
/// Every payload byte at archive offset >= `NX_DATA_START` (8192) is XOR-transformed with
/// AES-128-CTR keyed by `SHA256(NX18_CART_SEAL_DOMAIN || seal_nonce)`.
#[derive(Clone, Debug)]
pub struct Nx18Seal {
    pub nonce: [u8; 16],
    key: [u8; 16],
    iv_prefix: [u8; 8],
}

impl Nx18Seal {
    pub fn from_nonce(nonce: &[u8; 16]) -> Self {
        let mut h = Sha256::new();
        h.update(NX18_CART_SEAL_DOMAIN);
        h.update(nonce);
        let dk: [u8; 32] = h.finalize().into();
        let mut key = [0u8; 16];
        let mut iv_prefix = [0u8; 8];
        key.copy_from_slice(&dk[0..16]);
        iv_prefix.copy_from_slice(&dk[16..24]);
        Self {
            nonce: *nonce,
            key,
            iv_prefix,
        }
    }

    pub fn generate() -> Result<Self> {
        let mut nonce = [0u8; 16];
        crate::io_at::fill_random_bytes(&mut nonce)
            .context("generate NX18 cart seal nonce")?;
        if nonce == [0u8; 16] {
            nonce[0] = 1;
        }
        Ok(Self::from_nonce(&nonce))
    }

    pub fn reserved_bytes(&self) -> [u8; 24] {
        let mut r = [0u8; 24];
        r[0..8].copy_from_slice(NX18_SEAL_TAG);
        r[8..24].copy_from_slice(&self.nonce);
        r
    }

    pub fn from_slot(slot: &NxHeaderSlot) -> Result<Option<Self>> {
        if &slot.magic == NX18_MAGIC {
            if &slot.reserved[0..8] != NX18_SEAL_TAG {
                return nx_err("header", "invalid NX18 seal tag in header");
            }
            let mut nonce = [0u8; 16];
            nonce.copy_from_slice(&slot.reserved[8..24]);
            if nonce == [0u8; 16] {
                return nx_err("header", "zero NX18 seal nonce in header");
            }
            Ok(Some(Self::from_nonce(&nonce)))
        } else {
            if slot.reserved != [0u8; 24] {
                return nx_err("header", "reserved header bytes invalid");
            }
            Ok(None)
        }
    }

    #[inline]
    pub fn apply_at(&self, file_off: u64, buf: &mut [u8]) -> Result<()> {
        if buf.is_empty() {
            return Ok(());
        }
        let end_off = file_off.saturating_add(buf.len() as u64);
        if end_off <= NX_DATA_START {
            return Ok(());
        }
        let skip = NX_DATA_START.saturating_sub(file_off) as usize;
        let start_off = file_off.saturating_add(skip as u64);
        crate::ffi::aes128_ctr_crypt_offset(&self.key, &self.iv_prefix, start_off, &mut buf[skip..])
    }
}

/// Parse the active `Nx18Seal` (if any) from a backing `.nx` archive's dual header slots
/// for `DMROMFSN` virtual mounting. Returns `Ok(Some(seal))` for `N18C` carts and
/// `Ok(None)` for legacy `NXAR` carts.
pub fn read_backing_seal(file: &File, expected_generation: Option<u64>) -> Result<Option<Nx18Seal>> {
    let fsz = file.metadata()?.len();
    if fsz < NX_DATA_START {
        bail!("backing .nx archive shorter than 8192 bytes");
    }
    let slots = NxArchive::read_slots(file, fsz)?;
    if let Some(want_gen) = expected_generation {
        if let Some((_, _, slot)) = slots.iter().find(|(g, _, _)| *g == want_gen) {
            return Nx18Seal::from_slot(slot);
        }
    }
    Nx18Seal::from_slot(&slots[0].2)
}

/// Fast magic check: returns true if `path` has `N18C` (NX18-exclusive) or legacy `NXAR` at offset 0 or 4096.
pub fn is_nx_file(path: &Path) -> bool {
    let Ok(f) = crate::io_at::open_shared_read(path) else {
        return false;
    };
    let mut buf = [0u8; 4];
    if f.read_exact_at(&mut buf, 0).is_ok() && (&buf == NX18_MAGIC || &buf == LEGACY_NX_MAGIC) {
        return true;
    }
    if f.read_exact_at(&mut buf, NX_PAGE as u64).is_ok()
        && (&buf == NX18_MAGIC || &buf == LEGACY_NX_MAGIC)
    {
        return true;
    }
    false
}

// ---------- Budgets ----------

#[derive(Clone, Debug)]
pub struct NxBudgets {
    pub manifest: u64,
    pub index: u64,
    pub dirs: usize,
    pub files: usize,
    pub entries: usize,
    pub refs: usize,
    pub nodes: usize,
    pub visits: usize,
    pub path_bytes: usize,
}

impl Default for NxBudgets {
    fn default() -> Self {
        Self {
            manifest: 256 * MIB,
            index: 256 * MIB,
            dirs: 1 << 20,
            files: 1 << 21,
            entries: 1 << 22,
            refs: 1 << 24,
            nodes: 1 << 22,
            visits: 1 << 26,
            path_bytes: 1 << 30,
        }
    }
}

// ---------- Parsed Structures ----------

#[derive(Clone, Debug)]
pub struct NxHeaderSlot {
    pub magic: [u8; 4],
    pub major: u16,
    pub minor: u16,
    pub header_size: u32,
    pub required_features: u16,
    pub optional_features: u16,
    pub archive_size: u64,
    pub cat_off: u64,
    pub cat_size: u64,
    pub media_off: u64,
    pub media_size: u64,
    pub data_off: u64,
    pub data_size: u64,
    pub man_off: u64,
    pub man_size: u64,
    pub idx_off: u64,
    pub nblocks: u64,
    pub integ_off: u64,
    pub integ_size: u64,
    pub cat_sha: [u8; 32],
    pub man_sha: [u8; 32],
    pub idx_sha: [u8; 32],
    pub generation: u64,
    pub check_size: u32,
    pub reserved: [u8; 24],
    pub crc: u32,
}

impl NxHeaderSlot {
    fn parse(raw: &[u8; HEADER_SIZE]) -> Self {
        let mut magic = [0u8; 4];
        let mut cat_sha = [0u8; 32];
        let mut man_sha = [0u8; 32];
        let mut idx_sha = [0u8; 32];
        let mut reserved = [0u8; 24];
        magic.copy_from_slice(&raw[0..4]);
        cat_sha.copy_from_slice(&raw[120..152]);
        man_sha.copy_from_slice(&raw[152..184]);
        idx_sha.copy_from_slice(&raw[184..216]);
        reserved.copy_from_slice(&raw[228..252]);
        Self {
            magic,
            major: read_u16(raw, 4),
            minor: read_u16(raw, 6),
            header_size: read_u32(raw, 8),
            required_features: read_u16(raw, 12),
            optional_features: read_u16(raw, 14),
            archive_size: read_u64(raw, 16),
            cat_off: read_u64(raw, 24),
            cat_size: read_u64(raw, 32),
            media_off: read_u64(raw, 40),
            media_size: read_u64(raw, 48),
            data_off: read_u64(raw, 56),
            data_size: read_u64(raw, 64),
            man_off: read_u64(raw, 72),
            man_size: read_u64(raw, 80),
            idx_off: read_u64(raw, 88),
            nblocks: read_u64(raw, 96),
            integ_off: read_u64(raw, 104),
            integ_size: read_u64(raw, 112),
            cat_sha,
            man_sha,
            idx_sha,
            generation: read_u64(raw, 216),
            check_size: read_u32(raw, 224),
            reserved,
            crc: read_u32(raw, 252),
        }
    }

    fn encode(&self) -> [u8; HEADER_SIZE] {
        let mut b = [0u8; HEADER_SIZE];
        b[0..4].copy_from_slice(&self.magic);
        b[4..6].copy_from_slice(&self.major.to_le_bytes());
        b[6..8].copy_from_slice(&self.minor.to_le_bytes());
        b[8..12].copy_from_slice(&self.header_size.to_le_bytes());
        b[12..14].copy_from_slice(&self.required_features.to_le_bytes());
        b[14..16].copy_from_slice(&self.optional_features.to_le_bytes());
        b[16..24].copy_from_slice(&self.archive_size.to_le_bytes());
        b[24..32].copy_from_slice(&self.cat_off.to_le_bytes());
        b[32..40].copy_from_slice(&self.cat_size.to_le_bytes());
        b[40..48].copy_from_slice(&self.media_off.to_le_bytes());
        b[48..56].copy_from_slice(&self.media_size.to_le_bytes());
        b[56..64].copy_from_slice(&self.data_off.to_le_bytes());
        b[64..72].copy_from_slice(&self.data_size.to_le_bytes());
        b[72..80].copy_from_slice(&self.man_off.to_le_bytes());
        b[80..88].copy_from_slice(&self.man_size.to_le_bytes());
        b[88..96].copy_from_slice(&self.idx_off.to_le_bytes());
        b[96..104].copy_from_slice(&self.nblocks.to_le_bytes());
        b[104..112].copy_from_slice(&self.integ_off.to_le_bytes());
        b[112..120].copy_from_slice(&self.integ_size.to_le_bytes());
        b[120..152].copy_from_slice(&self.cat_sha);
        b[152..184].copy_from_slice(&self.man_sha);
        b[184..216].copy_from_slice(&self.idx_sha);
        b[216..224].copy_from_slice(&self.generation.to_le_bytes());
        b[224..228].copy_from_slice(&self.check_size.to_le_bytes());
        b[228..252].copy_from_slice(&self.reserved);
        let mut c = crc32c(&b[0..252]);
        if &self.magic == NX18_MAGIC {
            c ^= NX18_SEAL_CRC_XOR;
        }
        b[252..256].copy_from_slice(&c.to_le_bytes());
        b
    }

    fn header_crc_valid(&self, raw: &[u8; HEADER_SIZE]) -> bool {
        let mut expected = crc32c(&raw[0..252]);
        if &self.magic == NX18_MAGIC {
            expected ^= NX18_SEAL_CRC_XOR;
        }
        expected == self.crc
    }
}

#[derive(Clone, Debug)]
pub struct NxLocalized {
    pub lang: String,
    pub title: Option<String>,
    pub icon: u32,
}

#[derive(Clone, Debug)]
pub struct NxApp {
    pub index: usize,
    pub id: u64,
    pub platform: u8,
    pub flags: u8,
    pub first_program: u32,
    pub nprograms: u32,
    pub first_snapshot: u32,
    pub nsnapshots: u32,
    pub title: Option<String>,
    pub publisher: Option<String>,
    pub icon: u32,
    pub first_local: u32,
    pub nlocal: u32,
    pub nacp: u32,
    pub opaque_first: u32,
    pub opaque_count: u32,
    pub meta_snapshot: u32,
    pub localized: Vec<NxLocalized>,
}

#[derive(Clone, Debug)]
pub struct NxProgram {
    pub index: usize,
    pub id: u64,
    pub app: u32,
    pub kind: u8,
    pub flags: u8,
    pub content_id: [u8; 16],
    pub first_snapshot: u32,
    pub nsnapshots: u32,
    pub npdm: u32,
}

#[derive(Clone, Debug)]
pub struct NxSnapshot {
    pub index: usize,
    pub app_index: usize,
    pub program: u32,
    pub snap_type: u8,
    pub flags: u8,
    pub version: u32,
    pub root: u32,
    pub logical_size: u64,
    pub display_version: Option<String>,
    pub content_id: [u8; 16],
    pub first_dep: u32,
    pub ndeps: u32,
    pub identity: [u8; 32],
    pub build_id: [u8; 32],
    pub exefs_dir: u32,
    pub romfs_dir: u32,
    pub kind: String, // "tree" | "native" | "empty" | "other"
    pub addon_title_id: Option<u64>,
}

#[derive(Clone, Debug)]
pub struct NxHistoryRow {
    pub title: Option<String>,
    pub publisher: Option<String>,
    pub icon: u32,
    pub nacp: u32,
    pub localized: Vec<NxLocalized>,
}

#[derive(Clone, Debug)]
pub struct NxMediaRecord {
    pub media_type: u16,
    pub abs_off: u64,
    pub size: u64,
    pub sha256: [u8; 32],
}

#[derive(Clone, Debug)]
pub struct NxDirEntry {
    pub name: Vec<u8>,
    pub is_dir: bool,
    pub target: u32,
}

#[derive(Clone, Debug)]
pub struct NxFileRecord {
    pub size: u64,
    pub first_ref: u32,
    pub ref_count: u32,
    pub chunk_log2: u8,
    pub sha256: [u8; 32],
}

pub struct NxArchive {
    pub path: PathBuf,
    file: File,
    file_size: u64,
    seal: Option<Nx18Seal>,
    pub is_nx18_sealed: bool,
    pub major: u16,
    pub minor: u16,
    pub generation: u64,
    pub archive_size: u64,
    pub data_end: u64,
    pub fell_back_from_generation: Option<u64>,
    pub apps: Vec<NxApp>,
    pub programs: Vec<NxProgram>,
    pub snapshots: Vec<NxSnapshot>,
    pub history: HashMap<usize, HashMap<usize, NxHistoryRow>>,
    pub media_records: Vec<NxMediaRecord>,
    pub dirs: Vec<(u32, u32)>,
    pub ents: Vec<NxDirEntry>,
    pub refs: Vec<u32>,
    pub files: Vec<NxFileRecord>,
    pub blocks: Vec<NxBlockEntry>,
    pub integrity: Vec<u32>,
    pub resource_dirs: Vec<(u32, u32)>,
    pub extra_root: u32,
}

struct MountState {
    seal: Option<Nx18Seal>,
    major: u16,
    minor: u16,
    generation: u64,
    archive_size: u64,
    data_end: u64,
    apps: Vec<NxApp>,
    programs: Vec<NxProgram>,
    snapshots: Vec<NxSnapshot>,
    history: HashMap<usize, HashMap<usize, NxHistoryRow>>,
    media_records: Vec<NxMediaRecord>,
    dirs: Vec<(u32, u32)>,
    ents: Vec<NxDirEntry>,
    refs: Vec<u32>,
    files: Vec<NxFileRecord>,
    blocks: Vec<NxBlockEntry>,
    integrity: Vec<u32>,
    resource_dirs: Vec<(u32, u32)>,
    extra_root: u32,
}

impl NxArchive {
    pub fn open(path: &Path) -> Result<Self> {
        Self::open_with_budgets(path, &NxBudgets::default())
    }

    pub fn open_with_budgets(path: &Path, budgets: &NxBudgets) -> Result<Self> {
        let file = crate::io_at::open_shared_read(path)
            .map_err(|e| NxError::new("io", format!("{}: {e}", path.display())))?;
        let file_size = file
            .metadata()
            .map_err(|e| NxError::new("io", format!("{}: {e}", path.display())))?
            .len();
        if file_size < NX_DATA_START {
            return nx_err(
                "length",
                format!(
                    "{}: {file_size} bytes, shorter than the two header pages (8192)",
                    path.display()
                ),
            );
        }

        let slots = Self::read_slots(&file, file_size)?;
        let mut fell_back = None;
        let state = match Self::mount_slot(&file, file_size, &slots[0].2, budgets) {
            Ok(st) => st,
            Err(e) => {
                let code = error_code(&e).unwrap_or("");
                if DAMAGE_CODES.contains(&code)
                    && slots.len() >= 2
                    && slots[0].0 != slots[1].0
                {
                    match Self::mount_slot(&file, file_size, &slots[1].2, budgets) {
                        Ok(st2) => {
                            fell_back = Some(slots[0].0);
                            st2
                        }
                        Err(_) => return Err(e),
                    }
                } else {
                    return Err(e);
                }
            }
        };

        Ok(Self {
            path: path.to_path_buf(),
            file,
            file_size,
            is_nx18_sealed: state.seal.is_some(),
            seal: state.seal,
            major: state.major,
            minor: state.minor,
            generation: state.generation,
            archive_size: state.archive_size,
            data_end: state.data_end,
            fell_back_from_generation: fell_back,
            apps: state.apps,
            programs: state.programs,
            snapshots: state.snapshots,
            history: state.history,
            media_records: state.media_records,
            dirs: state.dirs,
            ents: state.ents,
            refs: state.refs,
            files: state.files,
            blocks: state.blocks,
            integrity: state.integrity,
            resource_dirs: state.resource_dirs,
            extra_root: state.extra_root,
        })
    }

    fn read_exact_range(file: &File, file_size: u64, off: u64, len: usize) -> Result<Vec<u8>> {
        if off
            .checked_add(len as u64)
            .map_or(true, |end| end > file_size)
        {
            return nx_err("bounds", format!("read [{off:#x}, +{len:#x}) exceeds file size {file_size:#x}"));
        }
        let mut buf = vec![0u8; len];
        if len > 0 {
            file.read_exact_at(&mut buf, off)
                .map_err(|e| NxError::new("io", format!("pread at {off:#x}: {e}")))?;
        }
        Ok(buf)
    }

    fn read_payload_range(
        file: &File,
        file_size: u64,
        seal: Option<&Nx18Seal>,
        off: u64,
        len: usize,
    ) -> Result<Vec<u8>> {
        let mut buf = Self::read_exact_range(file, file_size, off, len)?;
        if let Some(s) = seal {
            s.apply_at(off, &mut buf)
                .map_err(|e| NxError::new("io", format!("unseal at {off:#x}: {e}")))?;
        }
        Ok(buf)
    }

    fn read_slots(file: &File, file_size: u64) -> Result<Vec<(u64, [u8; HEADER_SIZE], NxHeaderSlot)>> {
        let mut valid = Vec::new();
        for &at in &[0u64, NX_PAGE as u64] {
            let page = Self::read_exact_range(file, file_size, at, NX_PAGE)?;
            if &page[0..4] != NX18_MAGIC && &page[0..4] != LEGACY_NX_MAGIC {
                continue;
            }
            let raw: [u8; HEADER_SIZE] = page[0..HEADER_SIZE].try_into().unwrap();
            let slot = NxHeaderSlot::parse(&raw);
            if !slot.header_crc_valid(&raw) {
                continue;
            }
            if page[HEADER_SIZE..NX_PAGE].iter().any(|&b| b != 0) {
                continue;
            }
            valid.push((slot.generation, raw, slot));
        }
        if valid.is_empty() {
            return nx_err(
                "unsupported",
                "neither header slot is valid (magic, CRC-32C, page padding)",
            );
        }
        if valid.len() == 2 && valid[0].0 == valid[1].0 && valid[0].1 != valid[1].1 {
            return nx_err(
                "format",
                format!("both header slots are valid with generation {} but differ", valid[0].0),
            );
        }
        valid.sort_by(|a, b| b.0.cmp(&a.0));
        Ok(valid)
    }

    fn check_range(at: u64, size: u64, limit: u64, what: &str) -> Result<(u64, u64)> {
        if at > limit || size > limit - at {
            return nx_err(
                "bounds",
                format!("{what} ([{at:#x}, +{size:#x})) lies outside {limit:#x}"),
            );
        }
        Ok((at, at + size))
    }

    fn check_table(
        at: u64,
        count: usize,
        elem_size: usize,
        total: u64,
        optional: bool,
    ) -> Result<Option<(u64, u64)>> {
        if count == 0 {
            if at != 0 && optional {
                return nx_err("structure", "an empty table has a non-zero offset");
            }
            return Ok(None);
        }
        if at == 0 || (at % 8) != 0 {
            return nx_err("structure", "a table offset is zero or misaligned");
        }
        let byte_len = (count as u64)
            .checked_mul(elem_size as u64)
            .ok_or_else(|| NxError::new("bounds", "table byte size overflow"))?;
        if byte_len > total {
            return nx_err("bounds", "a table is larger than its region");
        }
        Ok(Some(Self::check_range(at, byte_len, total, "table")?))
    }

    fn mount_slot(
        file: &File,
        file_size: u64,
        h: &NxHeaderSlot,
        budgets: &NxBudgets,
    ) -> Result<MountState> {
        if h.major != 0 || (h.minor != 2 && h.minor != 3) || h.header_size != 256 {
            return nx_err(
                "version",
                format!("unsupported NX format version {}.{} (header_size={})", h.major, h.minor, h.header_size),
            );
        }
        if h.required_features != 1 {
            return nx_err(
                "feature",
                format!("unsupported required feature bits {:#06x}", h.required_features),
            );
        }
        if h.optional_features != 0 {
            return nx_err(
                "feature",
                format!("unsupported optional feature bits {:#06x}", h.optional_features),
            );
        }
        let seal = Nx18Seal::from_slot(h)?;
        if h.check_size as usize != NX_CHECK_SIZE {
            return nx_err("header", "integrity check size invalid");
        }
        if h.archive_size > file_size {
            return nx_err(
                "length",
                format!("file is {file_size} bytes, header declares {}", h.archive_size),
            );
        }
        if h.archive_size > INT64_MAX || h.cat_size > 16 * MIB {
            return nx_err("resource", "archive or Catalog size above format limit");
        }
        if h.nblocks > (1u64 << 32) || (h.integ_size % 4) != 0 {
            return nx_err("structure", "block count or integrity table size invalid");
        }
        if h.nblocks == 0 {
            if h.idx_off != 0
                || h.integ_off != 0
                || h.data_off != 0
                || h.data_size != 0
                || h.integ_size != 0
            {
                return nx_err("structure", "no blocks, but block regions are set");
            }
        } else if h.data_off != NX_DATA_START
            || h.idx_off == 0
            || h.integ_off == 0
            || h.data_size == 0
            || h.integ_size == 0
        {
            return nx_err("structure", "blocks without valid Data region or block index");
        }

        Self::check_range(h.cat_off, h.cat_size, h.archive_size, "Catalog")?;
        let catalog =
            Self::read_payload_range(file, file_size, seal.as_ref(), h.cat_off, h.cat_size as usize)?;
        if sha256_bytes(&catalog) != h.cat_sha {
            return nx_err("catalog_hash", "Catalog SHA-256 mismatch");
        }
        if h.man_size < MANIFEST_SIZE as u64 || h.man_size > (4u64 << 30) {
            return nx_err("resource", "Manifest size outside format limit");
        }
        if h.media_size == 0 && h.media_off != 0 {
            return nx_err("structure", "no Media region, but media_off is non-zero");
        }

        let mut tail: Vec<(u64, u64, &str)> = Vec::new();
        if h.media_size > 0 {
            tail.push((h.media_off, h.media_size, "Media"));
        }
        tail.push((h.cat_off, h.cat_size, "Catalog"));
        tail.push((h.man_off, h.man_size, "Manifest"));
        let idx_bytes_len = h.nblocks * BLOCK_SIZE as u64;
        if h.nblocks > 0 {
            tail.push((h.idx_off, idx_bytes_len, "block index"));
            tail.push((h.integ_off, h.integ_size, "integrity table"));
        }

        let data_end = if h.nblocks > 0 {
            h.data_off
                .checked_add(h.data_size)
                .ok_or_else(|| NxError::new("bounds", "data_end overflow"))?
        } else {
            0
        };
        let min_tail_start = align_up(if h.nblocks > 0 { data_end } else { NX_DATA_START }, 16);
        let start = tail[0].0;
        if (start % 16) != 0 || start < min_tail_start {
            return nx_err(
                "structure",
                format!("tail ({}) does not start after Data on a 16-byte boundary", tail[0].2),
            );
        }
        let mut end = start;
        for (k, &(at, size, what)) in tail.iter().enumerate() {
            if k > 0 && at != align_up(end, 16) {
                return nx_err("structure", format!("{what} is not at its packed offset in tail"));
            }
            Self::check_range(at, size, h.archive_size, what)?;
            if k > 0 && at > end {
                let pad = Self::read_payload_range(
                    file,
                    file_size,
                    seal.as_ref(),
                    end,
                    (at - end) as usize,
                )?;
                if pad.iter().any(|&b| b != 0) {
                    return nx_err("padding", format!("nonzero padding before {what}"));
                }
            }
            end = at + size;
        }
        if end != h.archive_size {
            return nx_err("length", "tail does not end at archive_size");
        }

        if idx_bytes_len.saturating_add(h.integ_size) > budgets.index {
            return nx_err("resource", "block index exceeds reader budget");
        }
        let index_raw = if h.nblocks > 0 {
            Self::read_payload_range(
                file,
                file_size,
                seal.as_ref(),
                h.idx_off,
                idx_bytes_len as usize,
            )?
        } else {
            Vec::new()
        };
        let integ_raw = if h.nblocks > 0 {
            Self::read_payload_range(
                file,
                file_size,
                seal.as_ref(),
                h.integ_off,
                h.integ_size as usize,
            )?
        } else {
            Vec::new()
        };
        {
            let mut hasher = Sha256::new();
            hasher.update(&index_raw);
            hasher.update(&integ_raw);
            let digest: [u8; 32] = hasher.finalize().into();
            if digest != h.idx_sha {
                return nx_err("index_hash", "block index / integrity table SHA-256 mismatch");
            }
        }

        let mut cat_res = Self::parse_catalog(&catalog, h.minor)?;
        let media_records = Self::parse_media(
            file,
            file_size,
            seal.as_ref(),
            h.media_off,
            h.media_size,
            &cat_res.media_refs,
            &cat_res.opaque_ranges,
        )?;

        if h.man_size > budgets.manifest {
            return nx_err("resource", "Manifest exceeds reader budget");
        }
        let manifest =
            Self::read_payload_range(file, file_size, seal.as_ref(), h.man_off, h.man_size as usize)?;
        if sha256_bytes(&manifest) != h.man_sha {
            return nx_err("manifest_hash", "Manifest SHA-256 mismatch");
        }
        let man = Self::parse_manifest(&manifest, h.nblocks as usize, budgets)?;
        let (blocks, integrity) =
            Self::parse_blocks(&index_raw, &integ_raw, h.data_off, data_end, h.nblocks as usize, &man.files, &man.refs)?;

        Self::validate_resources(&cat_res.resource_dirs, &cat_res.snapshots, &man.dirs, &man.ents)?;
        let (tree_dirs, tree_files) = Self::validate_trees(
            &mut cat_res.apps,
            &cat_res.programs,
            &mut cat_res.snapshots,
            &man.dirs,
            &man.ents,
            &man.files,
            budgets,
        )?;
        Self::validate_extra(
            cat_res.extra_root,
            &cat_res.resource_dirs,
            &tree_dirs,
            &tree_files,
            &man.dirs,
            &man.ents,
            budgets,
        )?;

        Ok(MountState {
            seal,
            major: h.major,
            minor: h.minor,
            generation: h.generation,
            archive_size: h.archive_size,
            data_end,
            apps: cat_res.apps,
            programs: cat_res.programs,
            snapshots: cat_res.snapshots,
            history: cat_res.history,
            media_records,
            dirs: man.dirs,
            ents: man.ents,
            refs: man.refs,
            files: man.files,
            blocks,
            integrity,
            resource_dirs: cat_res.resource_dirs,
            extra_root: cat_res.extra_root,
        })
    }

    // ---- Catalog parser ----

    fn read_pool_string(
        pool: &[u8],
        off: u32,
        len: u32,
        required: bool,
        limit: usize,
    ) -> Result<Option<String>> {
        if off == NX_NO {
            if len != 0 || required {
                return nx_err("string", "absent string has length or is required");
            }
            return Ok(None);
        }
        if len == 0 {
            return nx_err("string", "present string has length 0");
        }
        let off_u = off as usize;
        let len_u = len as usize;
        if len_u > limit || off_u > pool.len() || len_u > pool.len() - off_u {
            return nx_err("bounds", "string reference out of pool bounds or exceeds limit");
        }
        let raw = &pool[off_u..off_u + len_u];
        if raw.contains(&0) {
            return nx_err("string", "string contains NUL byte");
        }
        match std::str::from_utf8(raw) {
            Ok(s) => Ok(Some(s.to_string())),
            Err(_) => nx_err("string", "string is not valid UTF-8"),
        }
    }

    fn parse_localized(
        pool: &[u8],
        row: &[u8],
        prev_lang: Option<&[u8]>,
    ) -> Result<NxLocalized> {
        let lang_off = read_u32(row, 0);
        let lang_len = read_u32(row, 4);
        let t_off = read_u32(row, 8);
        let t_len = read_u32(row, 12);
        let icon = read_u32(row, 16);
        let flags = read_u32(row, 20);
        let lang = Self::read_pool_string(pool, lang_off, lang_len, true, 63)?.unwrap();
        if !valid_lang_tag(lang.as_bytes()) || flags != 0 {
            return nx_err("catalog", format!("invalid language tag '{lang}' or localized flags"));
        }
        if let Some(prev) = prev_lang {
            if lang.as_bytes() <= prev {
                return nx_err("catalog", "localized entries unsorted or duplicate");
            }
        }
        let title = Self::read_pool_string(pool, t_off, t_len, false, 4096)?;
        if title.is_none() && icon == NX_NO {
            return nx_err("catalog", format!("localized entry '{lang}' has neither title nor icon"));
        }
        Ok(NxLocalized { lang, title, icon })
    }

    fn parse_catalog(cat: &[u8], minor: u16) -> Result<ParsedCatalog> {
        if cat.len() < CATALOG_SIZE {
            return nx_err("catalog", "Catalog shorter than 128-byte header");
        }
        let magic = &cat[0..4];
        let ver = read_u16(cat, 4);
        let hsize = read_u16(cat, 6);
        let total = read_u64(cat, 8);
        let flags = read_u32(cat, 16);
        let napps = read_u32(cat, 20) as usize;
        let nprogs = read_u32(cat, 24) as usize;
        let nsnaps = read_u32(cat, 28) as usize;
        let nlocal = read_u32(cat, 32) as usize;
        let ndeps = read_u32(cat, 36) as usize;
        let nexts = read_u32(cat, 40) as usize;
        let r0 = read_u32(cat, 44);
        let app_off = read_u64(cat, 48);
        let prog_off = read_u64(cat, 56);
        let snap_off = read_u64(cat, 64);
        let local_off = read_u64(cat, 72);
        let dep_off = read_u64(cat, 80);
        let ext_off = read_u64(cat, 88);
        let pool_off = read_u64(cat, 96);
        let pool_size = read_u64(cat, 104);
        let r1 = &cat[112..128];

        if magic != b"NXCT"
            || ver != 1
            || hsize != 128
            || total != cat.len() as u64
            || flags != 0
            || r0 != 0
            || r1.iter().any(|&b| b != 0)
        {
            return nx_err("catalog", "invalid Catalog header");
        }
        if !(1..=4096).contains(&napps)
            || nprogs > 16384
            || !(1..=65536).contains(&nsnaps)
            || nlocal > 16384
            || ndeps > 32768
            || nexts > 4096
        {
            return nx_err("resource", "Catalog counts above format limits");
        }

        let clen = cat.len() as u64;
        let t_app = Self::check_table(app_off, napps, APP_SIZE, clen, false)?;
        let t_prog = Self::check_table(prog_off, nprogs, PROGRAM_SIZE, clen, false)?;
        let t_snap = Self::check_table(snap_off, nsnaps, SNAPSHOT_SIZE, clen, false)?;
        let t_local = Self::check_table(local_off, nlocal, LOCAL_SIZE, clen, true)?;
        let t_dep = Self::check_table(dep_off, ndeps, DEPEND_SIZE, clen, true)?;
        let t_ext = Self::check_table(ext_off, nexts, EXT_SIZE, clen, true)?;
        if (pool_off % 8) != 0 {
            return nx_err("catalog", "Catalog string pool misaligned");
        }
        let t_pool = Self::check_range(pool_off, pool_size, clen, "string pool")?;

        let mut spans: Vec<(u64, u64)> = vec![(0, CATALOG_SIZE as u64)];
        for t in [t_app, t_prog, t_snap, t_local, t_dep, t_ext].into_iter().flatten() {
            spans.push(t);
        }
        spans.push(t_pool);
        spans.sort();
        for w in spans.windows(2) {
            let (_, e0) = w[0];
            let (s1, _) = w[1];
            if s1 < e0 {
                return nx_err("catalog", "Catalog tables overlap");
            }
            if cat[e0 as usize..s1 as usize].iter().any(|&b| b != 0) {
                return nx_err("padding", "nonzero Catalog padding");
            }
        }

        let mut cursor = CATALOG_SIZE as u64;
        for (at, cnt, sz) in [
            (app_off, napps, APP_SIZE),
            (prog_off, nprogs, PROGRAM_SIZE),
            (snap_off, nsnaps, SNAPSHOT_SIZE),
            (local_off, nlocal, LOCAL_SIZE),
            (dep_off, ndeps, DEPEND_SIZE),
            (ext_off, nexts, EXT_SIZE),
        ] {
            if cnt > 0 {
                cursor = align_up(cursor, 8);
                if at != cursor {
                    return nx_err("catalog", "Catalog table not at packed offset");
                }
                cursor += (cnt * sz) as u64;
            } else if at != 0 {
                return nx_err("catalog", "empty Catalog table has non-zero offset");
            }
        }
        cursor = align_up(cursor, 8);
        if pool_off != cursor {
            return nx_err("catalog", "Catalog string pool not at packed offset");
        }
        cursor += pool_size;
        let pool = &cat[pool_off as usize..(pool_off + pool_size) as usize];

        // Parse apps
        let mut apps = Vec::with_capacity(napps);
        let mut media_refs: Vec<(u32, &'static [u16])> = Vec::new();
        let mut opaque_ranges: Vec<(u32, u32)> = Vec::new();
        let mut pcur = 0u32;
        let mut scur = 0u32;
        let mut lcur = 0u32;
        for i in 0..napps {
            let r = &cat[app_off as usize + i * APP_SIZE..app_off as usize + (i + 1) * APP_SIZE];
            let id = read_u64(r, 0);
            let platform = r[8];
            let aflags = r[9];
            let ar0 = read_u16(r, 10);
            let first_program = read_u32(r, 12);
            let nprograms = read_u32(r, 16);
            let first_snapshot = read_u32(r, 20);
            let nsnapshots = read_u32(r, 24);
            let title_off = read_u32(r, 28);
            let title_len = read_u32(r, 32);
            let pub_off = read_u32(r, 36);
            let pub_len = read_u32(r, 40);
            let icon = read_u32(r, 44);
            let first_local = read_u32(r, 48);
            let nlocal_a = read_u32(r, 52);
            let nacp = read_u32(r, 56);
            let opaque_first = read_u32(r, 60);
            let opaque_count = read_u32(r, 64);
            let meta_snapshot = read_u32(r, 68);
            let ar1 = &r[72..80];

            if id == 0 || platform > 2 || (aflags & !3) != 0 || ar0 != 0 || ar1.iter().any(|&b| b != 0) {
                return nx_err("catalog", format!("invalid application record {i}"));
            }
            if i > 0 {
                let prev: &NxApp = &apps[i - 1];
                if (platform, id) <= (prev.platform, prev.id) {
                    return nx_err("catalog", "applications unsorted or duplicate (platform, id)");
                }
            }
            if nprograms > 0 {
                if first_program != pcur || (first_program as usize + nprograms as usize) > nprogs {
                    return nx_err("catalog", format!("application {id:016X}: invalid program range"));
                }
                pcur += nprograms;
            } else if first_program != NX_NO {
                return nx_err("catalog", format!("application {id:016X}: invalid empty program range"));
            }
            if first_snapshot != scur
                || nsnapshots == 0
                || (first_snapshot as usize + nsnapshots as usize) > nsnaps
            {
                return nx_err("catalog", format!("application {id:016X}: invalid snapshot range"));
            }
            scur += nsnapshots;
            let title = Self::read_pool_string(pool, title_off, title_len, false, 4096)?;
            let publisher = Self::read_pool_string(pool, pub_off, pub_len, false, 4096)?;
            if icon != NX_NO {
                media_refs.push((icon, &[MEDIA_PNG, MEDIA_JPEG]));
            }
            if nacp != NX_NO {
                media_refs.push((nacp, &[MEDIA_NACP]));
            }
            if first_local != lcur || (first_local as usize + nlocal_a as usize) > nlocal {
                return nx_err("catalog", format!("application {id:016X}: invalid localized range"));
            }
            lcur += nlocal_a;

            let has_meta = title.is_some()
                || publisher.is_some()
                || icon != NX_NO
                || nacp != NX_NO
                || nlocal_a > 0
                || opaque_count > 0;
            if meta_snapshot == NX_NO {
                if has_meta {
                    return nx_err("catalog", format!("application {id:016X}: metadata without meta_snapshot"));
                }
            } else if !(first_snapshot..first_snapshot + nsnapshots).contains(&meta_snapshot) {
                return nx_err("catalog", format!("application {id:016X}: meta_snapshot out of app range"));
            } else if !has_meta {
                return nx_err("catalog", format!("application {id:016X}: meta_snapshot with no metadata"));
            }

            if opaque_count > 0 {
                if opaque_count > 65535 || opaque_first > 65535 - opaque_count {
                    return nx_err("catalog", format!("application {id:016X}: opaque media range exceeds limit"));
                }
                for m in opaque_first..opaque_first + opaque_count {
                    media_refs.push((m, &[MEDIA_OPAQUE]));
                }
                opaque_ranges.push((opaque_first, opaque_first + opaque_count));
            } else if opaque_first != 0 && opaque_first != NX_NO {
                return nx_err("catalog", format!("application {id:016X}: empty opaque range has start"));
            }

            apps.push(NxApp {
                index: i,
                id,
                platform,
                flags: aflags,
                first_program,
                nprograms,
                first_snapshot,
                nsnapshots,
                title,
                publisher,
                icon,
                first_local,
                nlocal: nlocal_a,
                nacp,
                opaque_first,
                opaque_count,
                meta_snapshot,
                localized: Vec::new(),
            });
        }
        if pcur as usize != nprogs || scur as usize != nsnaps || lcur as usize != nlocal {
            return nx_err("catalog", "application ranges do not cover Catalog tables");
        }

        // Parse programs
        let mut programs = Vec::with_capacity(nprogs);
        for i in 0..nprogs {
            let r =
                &cat[prog_off as usize + i * PROGRAM_SIZE..prog_off as usize + (i + 1) * PROGRAM_SIZE];
            let id = read_u64(r, 0);
            let app = read_u32(r, 8);
            let kind = r[12];
            let pflags = r[13];
            let pr0 = read_u16(r, 14);
            let mut content_id = [0u8; 16];
            content_id.copy_from_slice(&r[16..32]);
            let first_snapshot = read_u32(r, 32);
            let nsnapshots = read_u32(r, 36);
            let npdm = read_u32(r, 40);
            let pr1 = read_u32(r, 44);
            let pr2 = &r[48..64];
            if id == 0
                || app as usize >= napps
                || kind > 2
                || (pflags & !1) != 0
                || pr0 != 0
                || pr1 != 0
                || pr2.iter().any(|&b| b != 0)
            {
                return nx_err("catalog", format!("invalid program record {i}"));
            }
            if ((pflags & 1) != 0) != (content_id != [0u8; 16]) {
                return nx_err("catalog", format!("program {id:016X}: content_id flag mismatch"));
            }
            if i > 0 {
                let prev: &NxProgram = &programs[i - 1];
                if (app, id) <= (prev.app, prev.id) {
                    return nx_err("catalog", "programs unsorted or duplicate");
                }
            }
            if nsnapshots == 0 || (first_snapshot as usize + nsnapshots as usize) > nsnaps {
                return nx_err("catalog", format!("program {id:016X}: invalid snapshot range"));
            }
            if npdm != NX_NO {
                if nsnapshots != 1 {
                    return nx_err("catalog", format!("program {id:016X}: single NPDM for multiple snapshots"));
                }
                media_refs.push((npdm, &[MEDIA_NPDM]));
            }
            programs.push(NxProgram {
                index: i,
                id,
                app,
                kind,
                flags: pflags,
                content_id,
                first_snapshot,
                nsnapshots,
                npdm,
            });
        }

        // Parse snapshots
        let mut snapshots = Vec::with_capacity(nsnaps);
        let mut of_program: Vec<Vec<usize>> = vec![Vec::new(); nprogs];
        for i in 0..nsnaps {
            let r = &cat[snap_off as usize + i * SNAPSHOT_SIZE
                ..snap_off as usize + (i + 1) * SNAPSHOT_SIZE];
            let program = read_u32(r, 0);
            let snap_type = r[4];
            let sflags = r[5];
            let sr0 = read_u16(r, 6);
            let version = read_u32(r, 8);
            let root = read_u32(r, 12);
            let logical_size = read_u64(r, 16);
            let dv_off = read_u32(r, 24);
            let dv_len = read_u32(r, 28);
            let mut content_id = [0u8; 16];
            content_id.copy_from_slice(&r[32..48]);
            let first_dep = read_u32(r, 48);
            let ndeps_s = read_u32(r, 52);
            let mut identity = [0u8; 32];
            identity.copy_from_slice(&r[56..88]);
            let mut build_id = [0u8; 32];
            build_id.copy_from_slice(&r[88..120]);

            if program != NX_NO && (program as usize) < nprogs {
                of_program[program as usize].push(i);
            }
            if (sflags & 2) != 0
                && (snap_type != SNAP_DLC
                    || program != NX_NO
                    || content_id[0..8] == [0u8; 8]
                    || content_id[8..16] != [0u8; 8])
            {
                return nx_err("catalog", format!("snapshot {i}: invalid ADDON_TITLE_ID flag"));
            }
            if snap_type > SNAP_UNKNOWN
                || (sflags & !3) != 0
                || sr0 != 0
                || (program == NX_NO && snap_type != SNAP_DLC)
                || (program != NX_NO && program as usize >= nprogs)
                || (((sflags & 1) != 0) != (build_id != [0u8; 32]))
            {
                return nx_err("catalog", format!("invalid snapshot record {i}"));
            }
            let display_version = Self::read_pool_string(pool, dv_off, dv_len, false, 256)?;
            let addon_title_id = if (sflags & 2) != 0 {
                Some(u64::from_le_bytes(content_id[0..8].try_into().unwrap()))
            } else {
                None
            };
            snapshots.push(NxSnapshot {
                index: i,
                app_index: 0,
                program,
                snap_type,
                flags: sflags,
                version,
                root,
                logical_size,
                display_version,
                content_id,
                first_dep,
                ndeps: ndeps_s,
                identity,
                build_id,
                exefs_dir: NX_NO,
                romfs_dir: NX_NO,
                kind: "empty".to_string(),
                addon_title_id,
            });
        }

        for p in &programs {
            let expected: Vec<usize> =
                (p.first_snapshot as usize..(p.first_snapshot + p.nsnapshots) as usize).collect();
            if of_program[p.index] != expected {
                return nx_err("catalog", format!("program {:016X}: snapshot range mismatch", p.id));
            }
        }

        let mut owner = vec![0usize; nsnaps];
        for a in &mut apps {
            if a.nprograms > 0 {
                for pi in a.first_program as usize..(a.first_program + a.nprograms) as usize {
                    if programs[pi].app as usize != a.index {
                        return nx_err("catalog", format!("application {:016X}: foreign program", a.id));
                    }
                }
            }
            let p_lo = if a.nprograms > 0 { a.first_program } else { 0 };
            let p_hi = if a.nprograms > 0 {
                a.first_program + a.nprograms
            } else {
                0
            };
            let mut dlc_seen = false;
            let mut last_prog: i64 = -1;
            for si in a.first_snapshot as usize..(a.first_snapshot + a.nsnapshots) as usize {
                owner[si] = a.index;
                snapshots[si].app_index = a.index;
                let s = &snapshots[si];
                if s.program == NX_NO {
                    if s.snap_type != SNAP_DLC {
                        return nx_err("catalog", format!("snapshot {si}: only DLC may lack program"));
                    }
                    dlc_seen = true;
                } else if !(p_lo..p_hi).contains(&s.program)
                    || dlc_seen
                    || (s.program as i64) < last_prog
                {
                    return nx_err("catalog", format!("application {:016X}: snapshot {si} out of order", a.id));
                } else {
                    last_prog = s.program as i64;
                }
            }
            // Localized entries for this app
            let mut prev_lang: Option<Vec<u8>> = None;
            for li in a.first_local as usize..(a.first_local + a.nlocal) as usize {
                let row = &cat[local_off as usize + li * LOCAL_SIZE
                    ..local_off as usize + (li + 1) * LOCAL_SIZE];
                let loc = Self::parse_localized(pool, row, prev_lang.as_deref())?;
                if loc.icon != NX_NO {
                    media_refs.push((loc.icon, &[MEDIA_PNG, MEDIA_JPEG]));
                }
                prev_lang = Some(loc.lang.as_bytes().to_vec());
                a.localized.push(loc);
            }
        }

        // Snapshot uniqueness, sorting, dependency ranges
        let mut seen_ident: HashSet<[u8; 32]> = HashSet::with_capacity(nsnaps);
        let mut dcur = 0u32;
        type SnapSortKey = (usize, usize, u8, u32, [u8; 16], [u8; 32]);
        let mut last_key: Option<SnapSortKey> = None;
        for s in &snapshots {
            if s.identity == [0u8; 32] || !seen_ident.insert(s.identity) {
                return nx_err("catalog", format!("snapshot {}: zero or duplicate identity", s.index));
            }
            let pkey = if s.program == NX_NO {
                nprogs
            } else {
                s.program as usize
            };
            let key: SnapSortKey = (
                s.app_index,
                pkey,
                s.snap_type,
                s.version,
                s.content_id,
                s.build_id,
            );
            if let Some(prev) = last_key {
                if key <= prev {
                    return nx_err("catalog", "snapshots unsorted or duplicate key");
                }
            }
            last_key = Some(key);
            if s.first_dep != dcur || (s.first_dep as usize + s.ndeps as usize) > ndeps {
                return nx_err("catalog", format!("snapshot {}: invalid dependency range", s.index));
            }
            dcur += s.ndeps;
        }
        if dcur as usize != ndeps {
            return nx_err("catalog", "snapshot ranges do not cover dependencies");
        }
        for a in &apps {
            if a.meta_snapshot != NX_NO && snapshots[a.meta_snapshot as usize].snap_type == SNAP_DLC {
                return nx_err("catalog", format!("application {:016X}: DLC cannot be meta_snapshot", a.id));
            }
        }

        // Validate dependencies
        for di in 0..ndeps {
            let r = &cat[dep_off as usize + di * DEPEND_SIZE
                ..dep_off as usize + (di + 1) * DEPEND_SIZE];
            let kind = r[0];
            let dflags = r[1];
            let dr0 = read_u16(r, 2);
            let cid = &r[4..20];
            let target = &r[20..52];
            let dr1 = read_u32(r, 52);
            if !(1..=3).contains(&kind)
                || (dflags & !1) != 0
                || dr0 != 0
                || dr1 != 0
                || target.iter().all(|&b| b == 0)
            {
                return nx_err("catalog", "invalid dependency record");
            }
            let cid_zero = cid.iter().all(|&b| b == 0);
            if ((dflags & 1) != 0) == cid_zero {
                return nx_err("catalog", "dependency content_id flag/value mismatch");
            }
        }

        // Validate extensions
        let mut extra_root = NX_NO;
        let mut history: HashMap<usize, HashMap<usize, NxHistoryRow>> = HashMap::new();
        let mut resource_dirs: Vec<(u32, u32)> = Vec::new();
        let mut ext_prior: Option<(u32, u16, u32)> = None;

        for e in 0..nexts {
            let r = &cat[ext_off as usize + e * EXT_SIZE..ext_off as usize + (e + 1) * EXT_SIZE];
            let type_id = read_u32(r, 0);
            let eflags = read_u32(r, 4);
            let okind = read_u16(r, 8);
            let er0 = read_u16(r, 10);
            let oidx = read_u32(r, 12);
            let p_off = read_u64(r, 16);
            let p_size = read_u64(r, 24);

            if (eflags & !1) != 0 || okind > 3 || er0 != 0 {
                return nx_err("catalog", format!("invalid extension record {e}"));
            }
            let owner_bad = match okind {
                0 => oidx != NX_NO,
                1 => oidx as usize >= napps,
                2 => oidx as usize >= nprogs,
                3 => oidx as usize >= nsnaps,
                _ => true,
            };
            if owner_bad {
                return nx_err("catalog", format!("extension {type_id:#010x}: invalid owner"));
            }
            if let Some(prev) = ext_prior {
                if (type_id, okind, oidx) <= prev {
                    return nx_err("catalog", format!("extension {type_id:#010x}: unsorted or duplicate"));
                }
            }
            ext_prior = Some((type_id, okind, oidx));
            let (lo, hi) = Self::check_range(p_off, p_size, clen, "extension payload")?;
            if lo < pool_off + pool_size {
                return nx_err("catalog", format!("extension {type_id:#010x}: overlaps tables/pool"));
            }
            let aligned = align_up(cursor, 8);
            if aligned > clen || cat[cursor as usize..aligned as usize].iter().any(|&b| b != 0) {
                return nx_err("padding", format!("nonzero padding before extension {type_id:#010x}"));
            }
            cursor = aligned;
            if lo != cursor {
                return nx_err("catalog", format!("extension {type_id:#010x}: payload not at packed offset"));
            }
            cursor = hi;
            let payload = &cat[lo as usize..hi as usize];

            if matches!(type_id, EXT_FIRMWARE | EXT_LANGUAGES | EXT_REGIONS)
                && (okind != 1 || apps[oidx as usize].meta_snapshot == NX_NO)
            {
                return nx_err("catalog", format!("extension {type_id:#010x}: missing app meta_snapshot"));
            }

            match type_id {
                EXT_FIRMWARE => {
                    if p_size != 4 {
                        return nx_err("catalog", "invalid required-firmware extension");
                    }
                }
                EXT_LANGUAGES => {
                    Self::validate_ext_languages(payload)?;
                }
                EXT_REGIONS => {
                    if payload.len() < 4 {
                        return nx_err("catalog", "invalid regions extension");
                    }
                    let n = read_u16(payload, 0) as usize;
                    if !(1..=249).contains(&n) || payload.len() != 2 + 2 * n {
                        return nx_err("catalog", "invalid regions extension size");
                    }
                    let mut prev_code: Option<&[u8]> = None;
                    for i in 0..n {
                        let code = &payload[2 + 2 * i..4 + 2 * i];
                        if !code.iter().all(|&c| (b'A'..=b'Z').contains(&c)) {
                            return nx_err("catalog", "invalid region code");
                        }
                        if let Some(p) = prev_code {
                            if code <= p {
                                return nx_err("catalog", "unsorted or duplicate region code");
                            }
                        }
                        prev_code = Some(code);
                    }
                }
                EXT_HISTORY => {
                    if okind != 1 || eflags != 1 {
                        return nx_err("catalog", "invalid Snapshot Metadata History extension");
                    }
                    let rows = Self::parse_ext_history(
                        &apps[oidx as usize],
                        payload,
                        pool,
                        &owner,
                        &mut media_refs,
                    )?;
                    history.insert(oidx as usize, rows);
                }
                EXT_NATIVE => {
                    if okind != 1 || eflags != 1 {
                        return nx_err("catalog", "invalid Snapshot Native Metadata extension");
                    }
                    Self::validate_ext_native(
                        &apps[oidx as usize],
                        payload,
                        &owner,
                        &snapshots,
                        &programs,
                        &mut media_refs,
                    )?;
                }
                EXT_RESOURCES => {
                    if okind != 1 || eflags != 1 || payload.len() < 16 {
                        return nx_err("catalog", "invalid Source Resources extension");
                    }
                    let magic = &payload[0..4];
                    let v = read_u16(payload, 4);
                    let hs = read_u16(payload, 6);
                    let n = read_u32(payload, 8) as usize;
                    let rr = read_u32(payload, 12);
                    if magic != b"NXSR"
                        || v != 1
                        || hs != 16
                        || rr != 0
                        || !(1..=4096).contains(&n)
                        || payload.len() != 16 + 8 * n
                    {
                        return nx_err("catalog", "invalid Source Resources header");
                    }
                    let mut res_prior: Option<(u32, u32)> = None;
                    for i in 0..n {
                        let item = (read_u32(payload, 16 + 8 * i), read_u32(payload, 20 + 8 * i));
                        if item.0 > 1 || res_prior.map_or(false, |p| item <= p) {
                            return nx_err("catalog", "invalid or unsorted source resource");
                        }
                        resource_dirs.push(item);
                        res_prior = Some(item);
                    }
                }
                EXT_RECIPES => {
                    if okind != 1 || eflags != 0 {
                        return nx_err("catalog", "invalid Rebuild Recipes extension");
                    }
                    Self::validate_ext_recipes(payload)?;
                }
                EXT_EXTRA => {
                    if okind != 0 || eflags != 0 || payload.len() != 16 {
                        return nx_err("catalog", "invalid Extra Files extension");
                    }
                    let magic = &payload[0..4];
                    let v = read_u16(payload, 4);
                    let hs = read_u16(payload, 6);
                    let root = read_u32(payload, 8);
                    let rr = read_u32(payload, 12);
                    if magic != b"NXEX" || v != 1 || hs != 16 || rr != 0 {
                        return nx_err("catalog", "invalid Extra Files header");
                    }
                    extra_root = root;
                }
                _ => {
                    if (eflags & 1) != 0 {
                        return nx_err("feature", format!("unknown required extension {type_id:#010x}"));
                    }
                }
            }
        }

        if resource_dirs.len() > 4096 || (minor == 3) != !resource_dirs.is_empty() {
            return nx_err("catalog", format!("NX 0.{minor} Source Resources mismatch"));
        }
        if cursor != clen {
            return nx_err("catalog", "Catalog has trailing bytes after last payload");
        }
        for &ai in history.keys() {
            if apps[ai].meta_snapshot == NX_NO {
                return nx_err("catalog", "metadata history without app meta_snapshot");
            }
        }

        Ok(ParsedCatalog {
            apps,
            programs,
            snapshots,
            history,
            resource_dirs,
            extra_root,
            media_refs,
            opaque_ranges,
        })
    }

    fn validate_ext_languages(payload: &[u8]) -> Result<()> {
        if payload.len() < 3 {
            return nx_err("catalog", "invalid supported-languages extension");
        }
        let n = read_u16(payload, 0) as usize;
        if !(1..=64).contains(&n) {
            return nx_err("catalog", "supported-languages count outside 1..=64");
        }
        let mut p = 2usize;
        let mut prev: &[u8] = b"";
        for _ in 0..n {
            if p >= payload.len() {
                return nx_err("catalog", "supported-languages truncated");
            }
            let ln = payload[p] as usize;
            p += 1;
            if !(1..=63).contains(&ln) || ln > payload.len() - p {
                return nx_err("catalog", "invalid supported-language length");
            }
            let tag = &payload[p..p + ln];
            p += ln;
            if !valid_lang_tag(tag) || tag <= prev {
                return nx_err("catalog", "invalid or unsorted supported language");
            }
            prev = tag;
        }
        if p != payload.len() {
            return nx_err("catalog", "trailing bytes after supported languages");
        }
        Ok(())
    }

    fn parse_ext_history(
        app: &NxApp,
        payload: &[u8],
        pool: &[u8],
        owner: &[usize],
        media_refs: &mut Vec<(u32, &'static [u16])>,
    ) -> Result<HashMap<usize, NxHistoryRow>> {
        if payload.len() < 24 {
            return nx_err("catalog", "Snapshot Metadata History truncated");
        }
        let magic = &payload[0..4];
        let v = read_u16(payload, 4);
        let hs = read_u16(payload, 6);
        let nrec = read_u32(payload, 8) as usize;
        let nloc = read_u32(payload, 12) as usize;
        let nopq = read_u32(payload, 16) as usize;
        let rr = read_u32(payload, 20);
        let expect_len = 24usize
            .saturating_add(nrec.saturating_mul(HISTORY_ROW_SIZE))
            .saturating_add(nloc.saturating_mul(LOCAL_SIZE))
            .saturating_add(nopq.saturating_mul(4));
        if magic != b"NXSM" || v != 1 || hs != 24 || rr != 0 || nrec == 0 || payload.len() != expect_len {
            return nx_err("catalog", "invalid Snapshot Metadata History header or size");
        }
        if app.meta_snapshot == NX_NO
            || app.nsnapshots < 2
            || nrec > (app.nsnapshots as usize - 1)
            || nloc > 16384
        {
            return nx_err("catalog", "invalid Snapshot Metadata History counts");
        }
        let lbase = 24 + nrec * HISTORY_ROW_SIZE;
        let obase = lbase + nloc * LOCAL_SIZE;
        let mut rows = HashMap::with_capacity(nrec);
        let mut lcur = 0usize;
        let mut ocur = 0usize;
        let mut prior: i64 = -1;
        for r in 0..nrec {
            let b = &payload[24 + r * HISTORY_ROW_SIZE..24 + (r + 1) * HISTORY_ROW_SIZE];
            let si = read_u32(b, 0) as usize;
            let t_off = read_u32(b, 4);
            let t_len = read_u32(b, 8);
            let p_off = read_u32(b, 12);
            let p_len = read_u32(b, 16);
            let icon = read_u32(b, 20);
            let nacp = read_u32(b, 24);
            let first_l = read_u32(b, 28) as usize;
            let nl = read_u32(b, 32) as usize;
            let first_o = read_u32(b, 36) as usize;
            let no = read_u32(b, 40) as usize;
            let hrr = read_u32(b, 44);
            if hrr != 0
                || !(app.first_snapshot as usize..(app.first_snapshot + app.nsnapshots) as usize)
                    .contains(&si)
                || si == app.meta_snapshot as usize
                || (si as i64) <= prior
                || owner[si] != app.index
                || first_l != lcur
                || nl > nloc - lcur
                || first_o != ocur
                || no > nopq - ocur
            {
                return nx_err("catalog", "invalid Snapshot Metadata History row");
            }
            let title = Self::read_pool_string(pool, t_off, t_len, false, 4096)?;
            let publisher = Self::read_pool_string(pool, p_off, p_len, false, 4096)?;
            if title.is_none() && publisher.is_none() && icon == NX_NO && nacp == NX_NO && nl == 0 && no == 0 {
                return nx_err("catalog", "empty Snapshot Metadata History row");
            }
            if icon != NX_NO {
                media_refs.push((icon, &[MEDIA_PNG, MEDIA_JPEG]));
            }
            if nacp != NX_NO {
                media_refs.push((nacp, &[MEDIA_NACP]));
            }
            let mut localized = Vec::with_capacity(nl);
            let mut prev_lang: Option<Vec<u8>> = None;
            for i in first_l..first_l + nl {
                let lr = &payload[lbase + i * LOCAL_SIZE..lbase + (i + 1) * LOCAL_SIZE];
                let loc = Self::parse_localized(pool, lr, prev_lang.as_deref())?;
                if loc.icon != NX_NO {
                    media_refs.push((loc.icon, &[MEDIA_PNG, MEDIA_JPEG]));
                }
                prev_lang = Some(loc.lang.as_bytes().to_vec());
                localized.push(loc);
            }
            for i in first_o..first_o + no {
                let om = read_u32(payload, obase + i * 4);
                media_refs.push((om, &[MEDIA_OPAQUE]));
            }
            rows.insert(
                si,
                NxHistoryRow {
                    title,
                    publisher,
                    icon,
                    nacp,
                    localized,
                },
            );
            prior = si as i64;
            lcur += nl;
            ocur += no;
        }
        if lcur != nloc || ocur != nopq {
            return nx_err("catalog", "metadata history rows do not cover arrays");
        }
        Ok(rows)
    }

    fn validate_ext_native(
        app: &NxApp,
        payload: &[u8],
        owner: &[usize],
        snapshots: &[NxSnapshot],
        programs: &[NxProgram],
        media_refs: &mut Vec<(u32, &'static [u16])>,
    ) -> Result<()> {
        if payload.len() < 16 {
            return nx_err("catalog", "invalid Snapshot Native Metadata extension");
        }
        let magic = &payload[0..4];
        let v = read_u16(payload, 4);
        let hs = read_u16(payload, 6);
        let n = read_u32(payload, 8) as usize;
        let rr = read_u32(payload, 12);
        if magic != b"NXNM"
            || v != 1
            || hs != 16
            || rr != 0
            || n == 0
            || n > app.nsnapshots as usize
            || payload.len() != 16 + 16 * n
        {
            return nx_err("catalog", "invalid Snapshot Native Metadata header");
        }
        let mut prev: i64 = -1;
        for i in 0..n {
            let b = &payload[16 + 16 * i..32 + 16 * i];
            let si = read_u32(b, 0) as usize;
            let npdm = read_u32(b, 4);
            let fw = read_u32(b, 8);
            let nflags = read_u32(b, 12);
            if si >= owner.len()
                || owner[si] != app.index
                || (si as i64) <= prev
                || (nflags & !1) != 0
                || ((nflags & 1) == 0 && fw != 0)
                || (npdm == NX_NO && (nflags & 1) == 0)
            {
                return nx_err("catalog", "invalid Snapshot Native Metadata row");
            }
            if npdm != NX_NO {
                let prog = snapshots[si].program;
                if prog == NX_NO || programs[prog as usize].npdm != NX_NO {
                    return nx_err("catalog", "snapshot NPDM without program or beside program NPDM");
                }
                media_refs.push((npdm, &[MEDIA_NPDM]));
            }
            prev = si as i64;
        }
        Ok(())
    }

    fn validate_ext_recipes(payload: &[u8]) -> Result<()> {
        if payload.len() < 16 {
            return nx_err("catalog", "invalid Rebuild Recipes extension");
        }
        let magic = &payload[0..4];
        let v = read_u16(payload, 4);
        let hs = read_u16(payload, 6);
        let n = read_u32(payload, 8) as usize;
        let rr = read_u32(payload, 12);
        if magic != b"NXRC" || v != 1 || hs != 16 || rr != 0 || !(1..=4096).contains(&n) {
            return nx_err("catalog", "invalid Rebuild Recipes header");
        }
        let mut at = 16usize;
        let mut prev: Option<[u8; 32]> = None;
        for _ in 0..n {
            if at + 8 > payload.len() {
                return nx_err("catalog", "rebuild recipe truncated");
            }
            let ln = read_u64(payload, at) as usize;
            let start = at + 8;
            let end = start.saturating_add(ln);
            if ln < 104 || end > payload.len() {
                return nx_err("catalog", "rebuild recipe length invalid");
            }
            let rec = &payload[start..end];
            if &rec[0..8] != b"NXRECIPE" {
                return nx_err("catalog", "rebuild recipe magic invalid");
            }
            let digest = sha256_bytes(&rec[0..rec.len() - 32]);
            let stored: [u8; 32] = rec[rec.len() - 32..].try_into().unwrap();
            if digest != stored {
                return nx_err("catalog", "rebuild recipe SHA-256 mismatch");
            }
            if let Some(p) = prev {
                if stored <= p {
                    return nx_err("catalog", "rebuild recipes unsorted or duplicate");
                }
            }
            prev = Some(stored);
            let next_at = align_up_usize(end, 8);
            if next_at > payload.len() || payload[end..next_at].iter().any(|&b| b != 0) {
                return nx_err("catalog", "invalid rebuild recipe padding");
            }
            at = next_at;
        }
        if at != payload.len() {
            return nx_err("catalog", "trailing bytes after rebuild recipes");
        }
        Ok(())
    }

    // ---- Media parser ----

    fn parse_media(
        file: &File,
        file_size: u64,
        seal: Option<&Nx18Seal>,
        off: u64,
        size: u64,
        media_refs: &[(u32, &'static [u16])],
        opaque_ranges: &[(u32, u32)],
    ) -> Result<Vec<NxMediaRecord>> {
        let mut records = Vec::new();
        if size > 0 {
            Self::check_range(off, size, file_size, "Media region")?;
            if (off % 16) != 0 || size < MEDIA_HEAD_SIZE as u64 || size > (4u64 << 30) {
                return nx_err("structure", "invalid Media region alignment or size");
            }
            let hdr = Self::read_payload_range(file, file_size, seal, off, MEDIA_HEAD_SIZE)?;
            let magic = &hdr[0..4];
            let v = read_u16(&hdr, 4);
            let hs = read_u16(&hdr, 6);
            let total = read_u64(&hdr, 8);
            let n = read_u32(&hdr, 16) as usize;
            let rsize = read_u16(&hdr, 20);
            let r0 = read_u16(&hdr, 22);
            let rec_off = read_u32(&hdr, 24);
            let pay_off = read_u32(&hdr, 28) as u64;

            if magic != b"NXMD"
                || v != 1
                || hs != 32
                || total != size
                || rsize != 64
                || r0 != 0
                || rec_off != 32
            {
                return nx_err("structure", "invalid Media header");
            }
            if !(1..=65535).contains(&n) || pay_off != align_up(32 + (n as u64) * 64, 16) {
                return nx_err("structure", "invalid Media record count or payload start");
            }
            let rec_bytes_len = (n * MEDIA_REC_SIZE) as u64;
            Self::check_range(off + 32, rec_bytes_len, off + size, "Media records")?;
            if pay_off > 32 + rec_bytes_len {
                let pad = Self::read_payload_range(
                    file,
                    file_size,
                    seal,
                    off + 32 + rec_bytes_len,
                    (pay_off - (32 + rec_bytes_len)) as usize,
                )?;
                if pad.iter().any(|&b| b != 0) {
                    return nx_err("padding", "nonzero Media table padding");
                }
            }
            let recs_raw =
                Self::read_payload_range(file, file_size, seal, off + 32, rec_bytes_len as usize)?;
            let mut cursor = pay_off;
            for i in 0..n {
                let r = &recs_raw[i * MEDIA_REC_SIZE..(i + 1) * MEDIA_REC_SIZE];
                let mtype = read_u16(r, 0);
                let codec = r[2];
                let mflags = r[3];
                let stored = read_u64(r, 4);
                let logical = read_u64(r, 12);
                let d_off = read_u64(r, 20);
                let mut sha = [0u8; 32];
                sha.copy_from_slice(&r[28..60]);
                let rr = read_u32(r, 60);
                if !(1..=5).contains(&mtype) || codec != 0 || mflags != 0 || rr != 0 {
                    return nx_err("structure", format!("invalid Media record {i}"));
                }
                if stored == 0 || stored > 64 * MIB || logical != stored || (d_off % 16) != 0 {
                    return nx_err("resource", format!("Media record {i} size/alignment invalid"));
                }
                if d_off != align_up(cursor, 16) {
                    return nx_err("structure", format!("Media record {i} not at packed offset"));
                }
                let (lo, hi) = Self::check_range(d_off, stored, size, "Media payload")?;
                if lo > cursor {
                    let pad = Self::read_payload_range(
                        file,
                        file_size,
                        seal,
                        off + cursor,
                        (lo - cursor) as usize,
                    )?;
                    if pad.iter().any(|&b| b != 0) {
                        return nx_err("padding", "nonzero Media payload padding");
                    }
                }
                records.push(NxMediaRecord {
                    media_type: mtype,
                    abs_off: off + lo,
                    size: stored,
                    sha256: sha,
                });
                cursor = hi;
            }
            if cursor != size {
                return nx_err("structure", "Media region has trailing bytes");
            }
        }

        let mut counts = vec![0usize; records.len()];
        for &(m, allowed) in media_refs {
            let Some(rec) = records.get(m as usize) else {
                return nx_err("catalog", format!("media reference {m} out of range"));
            };
            if !allowed.contains(&rec.media_type) {
                return nx_err("catalog", format!("media reference {m} has incompatible type"));
            }
            counts[m as usize] += 1;
        }
        for (m, rec) in records.iter().enumerate() {
            if counts[m] == 0 {
                return nx_err("catalog", format!("unreferenced Media record {m}"));
            }
            if rec.media_type != MEDIA_PNG && rec.media_type != MEDIA_JPEG && counts[m] != 1 {
                return nx_err("catalog", format!("non-icon Media record {m} referenced {} times", counts[m]));
            }
        }
        let mut opq = opaque_ranges.to_vec();
        opq.sort();
        for w in opq.windows(2) {
            if w[1].0 < w[0].1 {
                return nx_err("catalog", "opaque media ranges overlap");
            }
        }
        Ok(records)
    }

    // ---- Manifest parser ----

    fn parse_manifest(man: &[u8], nblocks: usize, budgets: &NxBudgets) -> Result<ParsedManifest> {
        if man.len() < MANIFEST_SIZE {
            return nx_err("manifest", "Manifest shorter than 96-byte header");
        }
        let magic = &man[0..4];
        let v = read_u16(man, 4);
        let hs = read_u16(man, 6);
        let total = read_u64(man, 8);
        let ndirs = read_u32(man, 16) as usize;
        let nfiles = read_u32(man, 20) as usize;
        let nents = read_u32(man, 24) as usize;
        let nrefs = read_u32(man, 28) as usize;
        let dir_off = read_u64(man, 32);
        let file_off = read_u64(man, 40);
        let ent_off = read_u64(man, 48);
        let ref_off = read_u64(man, 56);
        let path_off = read_u64(man, 64);
        let path_size = read_u64(man, 72);
        let rr = &man[80..96];

        if magic != b"NXMF" || v != 1 || hs != 96 || total != man.len() as u64 || rr.iter().any(|&b| b != 0) {
            return nx_err("manifest", "invalid Manifest header");
        }
        if !(1..=16_777_216).contains(&ndirs)
            || nfiles > 33_554_432
            || nents > 50_331_648
            || path_size > (2u64 << 30)
        {
            return nx_err("resource", "Manifest counts above format limits");
        }
        if ndirs > budgets.dirs
            || nfiles > budgets.files
            || nents > budgets.entries
            || nrefs > budgets.refs
        {
            return nx_err("resource", "Manifest counts above reader budgets");
        }

        let mlen = man.len() as u64;
        let t_dir = Self::check_table(dir_off, ndirs, DIR_SIZE, mlen, false)?;
        let t_file = Self::check_table(file_off, nfiles, FILE_SIZE, mlen, true)?;
        let t_ent = Self::check_table(ent_off, nents, ENT_SIZE, mlen, true)?;
        let t_ref = if nrefs == 0 {
            if ref_off != 0 {
                return nx_err("structure", "empty block reference table has offset");
            }
            None
        } else {
            if ref_off == 0 || (ref_off % 4) != 0 {
                return nx_err("structure", "block reference table offset zero or misaligned");
            }
            Some(Self::check_range(ref_off, (nrefs as u64) * 4, mlen, "block refs")?)
        };
        let t_path = Self::check_range(path_off, path_size, mlen, "path pool")?;

        let mut spans = vec![(0u64, MANIFEST_SIZE as u64)];
        for t in [t_dir, t_file, t_ent, t_ref].into_iter().flatten() {
            spans.push(t);
        }
        spans.push(t_path);
        spans.sort();
        for w in spans.windows(2) {
            let (_, e0) = w[0];
            let (s1, _) = w[1];
            if s1 < e0 {
                return nx_err("manifest", "Manifest tables overlap");
            }
            if man[e0 as usize..s1 as usize].iter().any(|&b| b != 0) {
                return nx_err("padding", "nonzero Manifest padding");
            }
        }

        let mut cursor = MANIFEST_SIZE as u64;
        for (at, cnt, sz, al) in [
            (dir_off, ndirs, DIR_SIZE, 8u64),
            (file_off, nfiles, FILE_SIZE, 8),
            (ent_off, nents, ENT_SIZE, 8),
            (ref_off, nrefs, 4, 4),
        ] {
            if cnt > 0 {
                cursor = align_up(cursor, al);
                if at != cursor {
                    return nx_err("manifest", "Manifest table not at packed offset");
                }
                cursor += (cnt * sz) as u64;
            } else if at != 0 {
                return nx_err("manifest", "empty Manifest table has offset");
            }
        }
        cursor = align_up(cursor, 8);
        if path_off != cursor {
            return nx_err("manifest", "path pool not at packed offset");
        }
        if cursor + path_size != mlen {
            return nx_err("manifest", "Manifest has trailing bytes");
        }

        let pool_end = path_off + path_size;
        let mut dirs = Vec::with_capacity(ndirs);
        let mut ents = Vec::with_capacity(nents);
        let mut ecur = 0usize;
        for d in 0..ndirs {
            let dr = &man[dir_off as usize + d * DIR_SIZE..dir_off as usize + (d + 1) * DIR_SIZE];
            let first = read_u32(dr, 0);
            let count = read_u32(dr, 4);
            let dflags = read_u32(dr, 8);
            let drr = read_u32(dr, 12);
            if first as usize != ecur
                || (first as usize + count as usize) > nents
                || dflags != 0
                || drr != 0
            {
                return nx_err("manifest", format!("directory {d}: invalid entry range or flags"));
            }
            dirs.push((first, count));
            let mut prev_name: Option<&[u8]> = None;
            for e in first as usize..(first as usize + count as usize) {
                let er =
                    &man[ent_off as usize + e * ENT_SIZE..ent_off as usize + (e + 1) * ENT_SIZE];
                let n_off = read_u64(er, 0);
                let n_len = read_u32(er, 8) as usize;
                let target = read_u32(er, 12);
                let kind = er[16];
                let eflags = er[17];
                let er0 = read_u16(er, 18);
                let er1 = read_u32(er, 20);
                if (kind != 1 && kind != 2)
                    || eflags != 0
                    || er0 != 0
                    || er1 != 0
                    || !(1..=4096).contains(&n_len)
                {
                    return nx_err("path", format!("invalid directory entry {e}"));
                }
                if n_off < path_off || n_off > pool_end || (n_len as u64) > pool_end - n_off {
                    return nx_err("bounds", format!("entry {e} name outside path pool"));
                }
                let name = &man[n_off as usize..n_off as usize + n_len];
                if std::str::from_utf8(name).is_err() {
                    return nx_err("path", format!("entry {e} name is not valid UTF-8"));
                }
                if name.contains(&0)
                    || name.contains(&b'/')
                    || name.contains(&b'\\')
                    || name == b"."
                    || name == b".."
                {
                    return nx_err("path", format!("entry {e} has unsafe path component"));
                }
                if let Some(prev) = prev_name {
                    if name <= prev {
                        return nx_err("path", format!("directory {d}: names unsorted or duplicate"));
                    }
                }
                prev_name = Some(name);
                if (kind == 1 && target as usize >= ndirs) || (kind == 2 && target as usize >= nfiles)
                {
                    return nx_err("manifest", format!("entry {e} target out of range"));
                }
                ents.push(NxDirEntry {
                    name: name.to_vec(),
                    is_dir: kind == 1,
                    target,
                });
            }
            ecur += count as usize;
        }
        if ecur != nents {
            return nx_err("manifest", "directories do not cover entries");
        }

        let mut refs = Vec::with_capacity(nrefs);
        for i in 0..nrefs {
            refs.push(read_u32(man, ref_off as usize + i * 4));
        }

        let mut files = Vec::with_capacity(nfiles);
        let mut rcur = 0usize;
        for i in 0..nfiles {
            let fr = &man[file_off as usize + i * FILE_SIZE..file_off as usize + (i + 1) * FILE_SIZE];
            let size = read_u64(fr, 0);
            let first = read_u32(fr, 8);
            let count = read_u32(fr, 12);
            let log2 = fr[16];
            let fflags = fr[17];
            let fr0 = read_u16(fr, 18);
            let mut sha = [0u8; 32];
            sha.copy_from_slice(&fr[20..52]);
            let fr1 = &fr[52..64];
            if size > INT64_MAX
                || !(16..=20).contains(&log2)
                || fflags != 0
                || fr0 != 0
                || fr1.iter().any(|&b| b != 0)
            {
                return nx_err("manifest", format!("invalid file record {i}"));
            }
            let expected_count = if size == 0 {
                0u64
            } else {
                ((size - 1) >> log2) + 1
            };
            if count as u64 != expected_count
                || first as usize != rcur
                || (first as usize + count as usize) > nrefs
            {
                return nx_err("manifest", format!("file record {i}: block count/range mismatch"));
            }
            for &bid in &refs[first as usize..first as usize + count as usize] {
                if bid as usize >= nblocks {
                    return nx_err("manifest", format!("file record {i}: block ref {bid} out of range"));
                }
            }
            rcur += count as usize;
            files.push(NxFileRecord {
                size,
                first_ref: first,
                ref_count: count,
                chunk_log2: log2,
                sha256: sha,
            });
        }
        if rcur != nrefs {
            return nx_err("manifest", "files do not cover block references");
        }

        Ok(ParsedManifest {
            dirs,
            ents,
            refs,
            files,
        })
    }

    // ---- Blocks parser ----

    fn parse_blocks(
        index_raw: &[u8],
        integ_raw: &[u8],
        data_off: u64,
        data_end: u64,
        nblocks: usize,
        files: &[NxFileRecord],
        refs: &[u32],
    ) -> Result<(Vec<NxBlockEntry>, Vec<u32>)> {
        let mut blocks = Vec::with_capacity(nblocks);
        let mut last = data_off;
        let mut check = 0u64;
        for i in 0..nblocks {
            let blk = NxBlockEntry::decode(&index_raw[i * BLOCK_SIZE..(i + 1) * BLOCK_SIZE])?;
            if blk.flags != 0
                || blk.r0 != 0
                || blk.codec > 1
                || blk.logical_size == 0
                || blk.logical_size as u64 > MIB
                || blk.stored_size == 0
                || blk.stored_size as u64 > MIB + 65536
            {
                return nx_err("block", format!("invalid block record {i}"));
            }
            if blk.first_check as u64 != check {
                return nx_err("block", format!("block {i}: first_check mismatch"));
            }
            check += (blk.logical_size as u64).div_ceil(NX_CHECK_SIZE as u64);
            if check * 4 > integ_raw.len() as u64 {
                return nx_err("structure", "integrity table shorter than blocks' slices");
            }
            if (blk.data_off % 16) != 0 || blk.data_off < align_up(last, 16) {
                return nx_err("block", format!("block {i}: overlapping or misaligned"));
            }
            Self::check_range(blk.data_off, blk.stored_size as u64, data_end, "block payload")?;
            if blk.codec == 0 && blk.stored_size != blk.logical_size {
                return nx_err("block", format!("block {i}: raw stored != logical"));
            }
            last = blk.data_off + blk.stored_size as u64;
            blocks.push(blk);
        }
        if nblocks > 0 {
            if last != data_end {
                return nx_err("length", "Data region does not end at last block");
            }
            if check * 4 != integ_raw.len() as u64 {
                return nx_err("structure", "integrity table size mismatch");
            }
        }
        for (fi, f) in files.iter().enumerate() {
            let chunk = 1u64 << f.chunk_log2;
            for k in 0..(f.ref_count as usize) {
                let bid = refs[f.first_ref as usize + k] as usize;
                let expect_sz = chunk.min(f.size - (k as u64) * chunk);
                if blocks[bid].logical_size as u64 != expect_sz {
                    return nx_err("manifest", format!("file {fi} chunk {k}: block logical size mismatch"));
                }
            }
        }
        let mut integrity = Vec::with_capacity(integ_raw.len() / 4);
        for ch in integ_raw.chunks_exact(4) {
            integrity.push(u32::from_le_bytes(ch.try_into().unwrap()));
        }
        Ok((blocks, integrity))
    }

    fn validate_resources(
        resource_dirs: &[(u32, u32)],
        snapshots: &[NxSnapshot],
        dirs: &[(u32, u32)],
        ents: &[NxDirEntry],
    ) -> Result<()> {
        let mut roots = HashSet::new();
        let kids: HashSet<u32> = ents.iter().filter(|e| e.is_dir).map(|e| e.target).collect();
        let snap_roots: HashSet<u32> = snapshots.iter().map(|s| s.root).collect();
        for &(kind, root) in resource_dirs {
            if root as usize >= dirs.len()
                || !roots.insert(root)
                || kids.contains(&root)
                || snap_roots.contains(&root)
            {
                return nx_err("manifest", format!("source resource folder {root} invalid"));
            }
            let (first, count) = dirs[root as usize];
            let members = &ents[first as usize..(first + count) as usize];
            if members.is_empty() || members.iter().any(|e| e.is_dir) {
                return nx_err("manifest", "source resource is not a flat non-empty file set");
            }
            let uniq: HashSet<u32> = members.iter().map(|e| e.target).collect();
            if uniq.len() != members.len() {
                return nx_err("manifest", "source resource has duplicate file records");
            }
            if kind == 1 && (members.len() != 1 || members[0].name != b"partition.hfs0") {
                return nx_err("manifest", "system update resource missing partition.hfs0");
            }
        }
        Ok(())
    }

    fn validate_trees(
        apps: &mut [NxApp],
        programs: &[NxProgram],
        snapshots: &mut [NxSnapshot],
        dirs: &[(u32, u32)],
        ents: &[NxDirEntry],
        files: &[NxFileRecord],
        budgets: &NxBudgets,
    ) -> Result<(HashSet<u32>, HashSet<u32>)> {
        let mut visits = 0usize;
        let mut pbytes = 0usize;
        let mut all_dirs = HashSet::new();
        let mut all_files = HashSet::new();

        for s in snapshots.iter_mut() {
            if s.root as usize >= dirs.len() {
                return nx_err("manifest", format!("snapshot {}: root directory out of range", s.index));
            }
            let mut nodes: Vec<(Vec<u8>, u8, usize)> = vec![(Vec::new(), 1, usize::MAX)];
            let mut seen_d: HashSet<u32> = HashSet::new();
            seen_d.insert(s.root);
            let mut seen_f: HashSet<u32> = HashSet::new();
            let mut total = 0u64;
            let mut todo: Vec<(u32, Vec<u8>, usize)> = vec![(s.root, Vec::new(), 0)];

            while let Some((d, pre, depth)) = todo.pop() {
                let (first, count) = dirs[d as usize];
                for ent in &ents[first as usize..(first + count) as usize] {
                    let mut path = Vec::with_capacity(pre.len() + 1 + ent.name.len());
                    if !pre.is_empty() {
                        path.extend_from_slice(&pre);
                        path.push(b'/');
                    }
                    path.extend_from_slice(&ent.name);
                    pbytes += path.len();
                    if ent.is_dir {
                        if depth + 1 > 256 {
                            return nx_err("resource", format!("snapshot {}: directory depth > 256", s.index));
                        }
                        if !seen_d.insert(ent.target) {
                            return nx_err("manifest", format!("snapshot {}: repeated/cyclic directory", s.index));
                        }
                        nodes.push((path.clone(), 1, usize::MAX));
                        todo.push((ent.target, path, depth + 1));
                    } else {
                        if !seen_f.insert(ent.target) {
                            return nx_err("manifest", format!("snapshot {}: repeated file record", s.index));
                        }
                        total = total.saturating_add(files[ent.target as usize].size);
                        nodes.push((path, 2, ent.target as usize));
                    }
                    if nodes.len() > budgets.nodes {
                        return nx_err("resource", format!("snapshot {}: node count exceeds budget", s.index));
                    }
                }
            }
            visits += nodes.len();
            all_dirs.extend(seen_d);
            all_files.extend(seen_f);
            if visits > budgets.visits || pbytes > budgets.path_bytes {
                return nx_err("resource", "snapshot trees exceed reader budgets");
            }
            if total != s.logical_size {
                return nx_err(
                    "manifest",
                    format!("snapshot {}: logical_size {} != sum {}", s.index, s.logical_size, total),
                );
            }

            nodes.sort_by(|a, b| a.0.cmp(&b.0));
            let app = &apps[s.app_index];
            let pid = if s.program == NX_NO {
                u64::MAX
            } else {
                programs[s.program as usize].id
            };
            let mut h = Sha256::new();
            h.update(b"NX-SNAPSHOT-ID\0");
            h.update(3u16.to_le_bytes());
            h.update([app.platform]);
            h.update(app.id.to_le_bytes());
            h.update(pid.to_le_bytes());
            h.update([s.snap_type]);
            h.update(s.version.to_le_bytes());
            h.update(s.content_id);
            h.update((nodes.len() as u32).to_le_bytes());
            for (path, kind, t) in &nodes {
                h.update([*kind]);
                h.update((path.len() as u32).to_le_bytes());
                h.update(path);
                if *kind == 2 {
                    h.update(files[*t].size.to_le_bytes());
                    h.update(files[*t].sha256);
                }
            }
            let computed: [u8; 32] = h.finalize().into();
            if computed != s.identity {
                return nx_err("snapshot_identity", format!("snapshot {}: identity mismatch", s.index));
            }

            let (r_first, r_count) = dirs[s.root as usize];
            let top = &ents[r_first as usize..(r_first + r_count) as usize];
            let mut has_nca = false;
            for ent in top {
                if ent.is_dir && ent.name == b"exefs" {
                    s.exefs_dir = ent.target;
                } else if ent.is_dir && ent.name == b"romfs" {
                    s.romfs_dir = ent.target;
                } else if !ent.is_dir {
                    let low = String::from_utf8_lossy(&ent.name).to_ascii_lowercase();
                    if low.ends_with(".nca") {
                        has_nca = true;
                    }
                }
            }
            s.kind = if s.exefs_dir != NX_NO || s.romfs_dir != NX_NO {
                "tree".to_string()
            } else if has_nca {
                "native".to_string()
            } else if top.is_empty() {
                "empty".to_string()
            } else {
                "other".to_string()
            };
        }

        for a in apps.iter() {
            let mut has_base = false;
            let mut has_dlc = false;
            for si in a.first_snapshot as usize..(a.first_snapshot + a.nsnapshots) as usize {
                if snapshots[si].snap_type == SNAP_BASE {
                    has_base = true;
                } else if snapshots[si].snap_type == SNAP_DLC {
                    has_dlc = true;
                }
            }
            if ((a.flags & 1) != 0) != has_base || ((a.flags & 2) != 0) != has_dlc {
                return nx_err("catalog", format!("application {:016X}: base/DLC flags mismatch", a.id));
            }
        }

        Ok((all_dirs, all_files))
    }

    fn validate_extra(
        extra_root: u32,
        resource_dirs: &[(u32, u32)],
        tree_dirs: &HashSet<u32>,
        tree_files: &HashSet<u32>,
        dirs: &[(u32, u32)],
        ents: &[NxDirEntry],
        budgets: &NxBudgets,
    ) -> Result<()> {
        if extra_root == NX_NO {
            return Ok(());
        }
        let kids: HashSet<u32> = ents.iter().filter(|e| e.is_dir).map(|e| e.target).collect();
        let res_dirs: HashSet<u32> = resource_dirs.iter().map(|&(_, r)| r).collect();
        let mut res_files: HashSet<u32> = HashSet::new();
        for &r in &res_dirs {
            let (first, count) = dirs[r as usize];
            for e in &ents[first as usize..(first + count) as usize] {
                if !e.is_dir {
                    res_files.insert(e.target);
                }
            }
        }
        if extra_root as usize >= dirs.len()
            || kids.contains(&extra_root)
            || res_dirs.contains(&extra_root)
            || tree_dirs.contains(&extra_root)
        {
            return nx_err("manifest", format!("extra files folder {extra_root} invalid"));
        }
        let (rf, rc) = dirs[extra_root as usize];
        if rc == 0 {
            return nx_err("manifest", "extra files folder is empty");
        }
        let _ = rf;
        let mut seen_d: HashSet<u32> = HashSet::new();
        seen_d.insert(extra_root);
        let mut seen_f: HashSet<u32> = HashSet::new();
        let mut todo: Vec<(u32, usize, usize)> = vec![(extra_root, 0, 0)];
        let mut pbytes = 0usize;
        while let Some((d, depth, plen)) = todo.pop() {
            let (first, count) = dirs[d as usize];
            for e in &ents[first as usize..(first + count) as usize] {
                pbytes += plen + e.name.len() + 1;
                if seen_d.len() + seen_f.len() > budgets.nodes || pbytes > budgets.path_bytes {
                    return nx_err("resource", "extra files tree exceeds budgets");
                }
                if e.is_dir {
                    if depth + 1 > 256 {
                        return nx_err("resource", "extra files depth > 256");
                    }
                    if !seen_d.insert(e.target)
                        || tree_dirs.contains(&e.target)
                        || res_dirs.contains(&e.target)
                    {
                        return nx_err("manifest", "extra files folder repeated or shared");
                    }
                    todo.push((e.target, depth + 1, plen + e.name.len() + 1));
                } else if !seen_f.insert(e.target)
                    || tree_files.contains(&e.target)
                    || res_files.contains(&e.target)
                {
                    return nx_err("manifest", "extra files record repeated or shared");
                }
            }
        }
        Ok(())
    }

    // ---- Reading & Verification ----

    pub fn children(&self, dir_idx: u32) -> &[NxDirEntry] {
        let (first, count) = self.dirs[dir_idx as usize];
        &self.ents[first as usize..(first + count) as usize]
    }

    pub fn read_media(&self, idx: u32) -> Result<Vec<u8>> {
        let rec = self
            .media_records
            .get(idx as usize)
            .ok_or_else(|| NxError::new("bounds", format!("media index {idx} out of range")))?;
        let data = Self::read_payload_range(
            &self.file,
            self.file_size,
            self.seal.as_ref(),
            rec.abs_off,
            rec.size as usize,
        )?;
        if sha256_bytes(&data) != rec.sha256 {
            return nx_err("media_hash", format!("Media record {idx} SHA-256 mismatch"));
        }
        Ok(data)
    }

    pub fn read_block(&self, bid: u32, verify_crc: bool) -> Result<Vec<u8>> {
        let blk = self
            .blocks
            .get(bid as usize)
            .ok_or_else(|| NxError::new("block", format!("block {bid} out of range")))?;
        let stored = blk.stored_size as usize;
        let logical = blk.logical_size as usize;
        let raw = Self::read_payload_range(
            &self.file,
            self.file_size,
            self.seal.as_ref(),
            blk.data_off,
            stored,
        )?;
        let data = if blk.codec == 0 {
            raw
        } else {
            decode_nx_zstd_block(bid, &raw, logical)?
        };
        if verify_crc {
            let mut sidx = blk.first_check as usize;
            for slice in data.chunks(NX_CHECK_SIZE) {
                let expected = self.integrity[sidx];
                if crc32c(slice) != expected {
                    return nx_err(
                        "block_hash",
                        format!("block {bid}: CRC-32C mismatch at slice {sidx}"),
                    );
                }
                sidx += 1;
            }
        }
        Ok(data)
    }

    pub fn read_file(&self, file_idx: u32, verify_crc: bool) -> Result<Vec<u8>> {
        const MAX_NX_FILE_READ_BYTES: u64 = 512 << 20;
        let f = self
            .files
            .get(file_idx as usize)
            .ok_or_else(|| NxError::new("manifest", format!("file {file_idx} out of range")))?;
        if f.size > MAX_NX_FILE_READ_BYTES {
            return nx_err(
                "resource",
                format!("file {file_idx} size {} exceeds in-memory read cap", f.size),
            );
        }
        let mut out = Vec::new();
        out.try_reserve_exact(f.size as usize)
            .map_err(|_| NxError::new("resource", format!("file {file_idx} allocation failed ({} B)", f.size)))?;
        let mut h = Sha256::new();
        for k in 0..(f.ref_count as usize) {
            let bid = self.refs[f.first_ref as usize + k];
            let blk = self.read_block(bid, verify_crc)?;
            h.update(&blk);
            out.extend_from_slice(&blk);
        }
        let digest: [u8; 32] = h.finalize().into();
        if out.len() as u64 != f.size || digest != f.sha256 {
            // Check blocks' CRC-32C to report block_hash if a block is damaged
            for k in 0..(f.ref_count as usize) {
                let bid = self.refs[f.first_ref as usize + k];
                self.read_block(bid, true)?;
            }
            return nx_err("file_hash", format!("file {file_idx} SHA-256 mismatch"));
        }
        Ok(out)
    }

    pub fn read_file_range(&self, file_idx: u32, off: u64, buf: &mut [u8]) -> Result<()> {
        let f = self
            .files
            .get(file_idx as usize)
            .ok_or_else(|| NxError::new("manifest", format!("file {file_idx} out of range")))?;
        if off.saturating_add(buf.len() as u64) > f.size {
            return nx_err("bounds", format!("file {file_idx} range out of bounds"));
        }
        let chunk_sz = 1u64 << f.chunk_log2;
        let mut done = 0usize;
        while done < buf.len() {
            let cur = off + done as u64;
            let cidx = (cur >> f.chunk_log2) as usize;
            let in_c = (cur & (chunk_sz - 1)) as usize;
            let bid = self.refs[f.first_ref as usize + cidx];
            let blk = self.read_block(bid, false)?;
            let take = (buf.len() - done).min(blk.len().saturating_sub(in_c));
            if take == 0 {
                return nx_err("block", format!("file {file_idx} short block {bid}"));
            }
            buf[done..done + take].copy_from_slice(&blk[in_c..in_c + take]);
            done += take;
        }
        Ok(())
    }

    /// Full level-4 verification: every Media SHA-256, every physical block (including orphans)
    /// decoded + CRC-32C checked, and every file record's SHA-256 checked.
    pub fn verify_all(&self) -> Result<()> {
        for m in 0..self.media_records.len() {
            let _ = self.read_media(m as u32)?;
        }
        for bid in 0..self.blocks.len() {
            let _ = self.read_block(bid as u32, true)?;
        }
        for fi in 0..self.files.len() {
            let f = &self.files[fi];
            let mut h = Sha256::new();
            let mut total = 0u64;
            for k in 0..(f.ref_count as usize) {
                let bid = self.refs[f.first_ref as usize + k];
                let blk = self.read_block(bid, false)?;
                h.update(&blk);
                total += blk.len() as u64;
            }
            let digest: [u8; 32] = h.finalize().into();
            if total != f.size || digest != f.sha256 {
                return nx_err("file_hash", format!("file {fi} SHA-256 mismatch"));
            }
        }
        Ok(())
    }

    /// Resolve a snapshot's display metadata (NACP bytes, icon bytes, title, publisher),
    /// falling back to its exact Base snapshot if absent.
    pub fn resolve_snapshot_meta(&self, snap_idx: usize) -> Result<ResolvedNxMeta> {
        let s = &self.snapshots[snap_idx];
        let base_idx = if s.snap_type != SNAP_DLC {
            let a = &self.apps[s.app_index];
            (a.first_snapshot as usize..(a.first_snapshot + a.nsnapshots) as usize).find(|&i| {
                let cand = &self.snapshots[i];
                cand.snap_type == SNAP_BASE && cand.program == s.program
            })
        } else {
            None
        };

        let mut order = vec![snap_idx];
        if let Some(bi) = base_idx {
            if bi != snap_idx {
                order.push(bi);
            }
        }

        let mut out = ResolvedNxMeta::default();
        for si in order {
            let rec = self.display_record(si);
            let Some((nacp_id, icon_id, locs, title, publisher)) = rec else {
                continue;
            };
            let mut nacp_bytes = if nacp_id != NX_NO {
                self.read_media(nacp_id).ok()
            } else {
                None
            };
            let mut title_pick = title;
            if let Some(ref nb) = nacp_bytes {
                if nb.len() != 0x4000 {
                    nacp_bytes = None;
                    title_pick = None;
                }
            }
            if out.nacp.is_none() && nacp_bytes.is_some() {
                out.nacp = nacp_bytes;
            }
            if out.title.is_none() {
                out.title = title_pick.filter(|t| !t.trim().is_empty()).or_else(|| {
                    pick_localized(locs, |l| l.title.clone().filter(|t| !t.trim().is_empty()))
                });
            }
            if out.publisher.is_none() {
                out.publisher = publisher.filter(|p| !p.trim().is_empty());
            }
            if out.icon.is_none() {
                let chosen_icon = if icon_id != NX_NO {
                    Some(icon_id)
                } else {
                    pick_localized(locs, |l| if l.icon != NX_NO { Some(l.icon) } else { None })
                };
                if let Some(mid) = chosen_icon {
                    out.icon = self.read_media(mid).ok();
                }
            }
        }
        Ok(out)
    }

    fn display_record(
        &self,
        snap_idx: usize,
    ) -> Option<(u32, u32, &[NxLocalized], Option<String>, Option<String>)> {
        let s = &self.snapshots[snap_idx];
        let a = &self.apps[s.app_index];
        if a.meta_snapshot as usize == snap_idx {
            return Some((a.nacp, a.icon, &a.localized, a.title.clone(), a.publisher.clone()));
        }
        if let Some(row) = self.history.get(&s.app_index).and_then(|m| m.get(&snap_idx)) {
            return Some((
                row.nacp,
                row.icon,
                &row.localized,
                row.title.clone(),
                row.publisher.clone(),
            ));
        }
        None
    }

    pub fn primary_program_of(&self, app: &NxApp) -> Option<&NxProgram> {
        if app.nprograms == 0 {
            return None;
        }
        let slice = &self.programs[app.first_program as usize..(app.first_program + app.nprograms) as usize];
        if let Some(p) = slice.iter().find(|p| p.kind == 0 && p.id == app.id) {
            return Some(p);
        }
        let primaries: Vec<&NxProgram> = slice.iter().filter(|p| p.kind == 0).collect();
        if primaries.len() == 1 {
            return Some(primaries[0]);
        }
        if let Some(p) = slice.iter().find(|p| p.id == app.id) {
            return Some(p);
        }
        if slice.len() == 1 {
            return Some(&slice[0]);
        }
        slice.first()
    }

    pub fn find_path(&self, root_dir: u32, rel_path: &str) -> Option<(bool, u32)> {
        if root_dir == NX_NO || (root_dir as usize) >= self.dirs.len() {
            return None;
        }
        let trimmed = rel_path.trim_matches('/');
        if trimmed.is_empty() {
            return Some((true, root_dir));
        }
        let mut cur_dir = root_dir;
        let parts: Vec<&str> = trimmed.split('/').collect();
        for (idx, part) in parts.iter().enumerate() {
            if part.is_empty()
                || *part == "."
                || *part == ".."
                || part.contains('\\')
                || part.contains('\0')
            {
                return None;
            }
            let found = self
                .children(cur_dir)
                .iter()
                .find(|e| e.name.as_slice() == part.as_bytes())?;
            if idx + 1 == parts.len() {
                return Some((found.is_dir, found.target));
            }
            if !found.is_dir {
                return None;
            }
            cur_dir = found.target;
        }
        None
    }

    pub fn read_playable_manifest(&self) -> Result<Option<NxPlayableManifest>> {
        if self.extra_root == NX_NO {
            return Ok(None);
        }
        let Some((false, fid)) = self.find_path(self.extra_root, "nx18/manifest.json") else {
            return Ok(None);
        };
        let bytes = self.read_file(fid, true)?;
        let manifest: NxPlayableManifest =
            serde_json::from_slice(&bytes).context("parse nx18/manifest.json")?;
        Ok(Some(manifest))
    }

    /// Resolve a human-readable game title embedded in the `nx18/` playable payload
    /// (used for Switch 2 `.nup`-backed `.nx` archives that lack an NACP record in Catalog media).
    pub fn read_embedded_nx18_title(&self, title_id: &str) -> Option<String> {
        if self.extra_root == NX_NO {
            return None;
        }
        let accept = |s: &str| -> Option<String> {
            let t = s.trim();
            if t.is_empty() || t.eq_ignore_ascii_case(title_id) {
                None
            } else {
                Some(t.to_string())
            }
        };

        // 1. nx18/media/about.json ("name" or "title")
        if let Some((false, fid)) = self.find_path(self.extra_root, "nx18/media/about.json") {
            if let Ok(bytes) = self.read_file(fid, false) {
                if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) {
                    if let Some(n) = v
                        .get("name")
                        .and_then(|x| x.as_str())
                        .and_then(&accept)
                        .or_else(|| v.get("title").and_then(|x| x.as_str()).and_then(&accept))
                    {
                        return Some(n);
                    }
                }
            }
        }

        // 2. nx18/versions/<vk>/profile/{runtime_profile.json,profile.json,launcher.json,game.tsv}
        if let Ok(Some(manifest)) = self.read_playable_manifest() {
            let mut ver_keys: Vec<String> = Vec::new();
            if let Some(ref def) = manifest.default_version {
                if !def.is_empty() {
                    ver_keys.push(def.clone());
                }
            }
            for k in manifest.versions.keys() {
                if !ver_keys.iter().any(|x| x == k) {
                    ver_keys.push(k.clone());
                }
            }
            for vk in ver_keys {
                for jname in ["runtime_profile.json", "profile.json", "launcher.json"] {
                    let rel = format!("nx18/versions/{vk}/profile/{jname}");
                    if let Some((false, fid)) = self.find_path(self.extra_root, &rel) {
                        if let Ok(bytes) = self.read_file(fid, false) {
                            if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) {
                                if let Some(n) = v
                                    .get("name")
                                    .and_then(|x| x.as_str())
                                    .and_then(&accept)
                                    .or_else(|| {
                                        v.get("keys")
                                            .and_then(|k| k.get("name"))
                                            .and_then(|x| x.as_str())
                                            .and_then(&accept)
                                    })
                                {
                                    return Some(n);
                                }
                            }
                        }
                    }
                }
                let tsv_rel = format!("nx18/versions/{vk}/profile/game.tsv");
                if let Some((false, fid)) = self.find_path(self.extra_root, &tsv_rel) {
                    if let Ok(bytes) = self.read_file(fid, false) {
                        if let Ok(text) = std::str::from_utf8(&bytes) {
                            for line in text.lines() {
                                let trimmed = line.trim();
                                if trimmed.is_empty() || trimmed.starts_with('#') {
                                    continue;
                                }
                                if let Some((k, val)) = trimmed.split_once('\t') {
                                    if k.trim() == "name" {
                                        if let Some(n) = accept(val) {
                                            return Some(n);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        None
    }

    pub fn extract_file_to_path(&self, file_idx: u32, dst: &Path) -> Result<u64> {
        let f = self
            .files
            .get(file_idx as usize)
            .ok_or_else(|| NxError::new("manifest", format!("file {file_idx} out of range")))?;
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        let out_file = File::create(dst).with_context(|| format!("create {}", dst.display()))?;
        let mut w = BufWriter::with_capacity(4 << 20, out_file);
        let mut h = Sha256::new();
        let mut total = 0u64;
        for k in 0..(f.ref_count as usize) {
            let bid = self.refs[f.first_ref as usize + k];
            let blk = self.read_block(bid, false)?;
            h.update(&blk);
            w.write_all(&blk)?;
            total += blk.len() as u64;
        }
        w.flush()?;
        drop(w);
        let digest: [u8; 32] = h.finalize().into();
        if total != f.size || digest != f.sha256 {
            let _ = fs::remove_file(dst);
            for k in 0..(f.ref_count as usize) {
                let bid = self.refs[f.first_ref as usize + k];
                self.read_block(bid, true)?;
            }
            return nx_err("file_hash", format!("file {file_idx} SHA-256 mismatch"));
        }
        Ok(total)
    }

    pub fn extract_subtree(&self, dir_idx: u32, dst_dir: &Path) -> Result<usize> {
        if dir_idx == NX_NO || (dir_idx as usize) >= self.dirs.len() {
            return nx_err("manifest", format!("directory {dir_idx} out of range"));
        }
        fs::create_dir_all(dst_dir)?;
        let mut extracted = 0usize;
        let mut stack: Vec<(u32, PathBuf)> = vec![(dir_idx, dst_dir.to_path_buf())];
        while let Some((cur_dir, cur_dst)) = stack.pop() {
            fs::create_dir_all(&cur_dst)?;
            for ent in self.children(cur_dir) {
                let name = std::str::from_utf8(&ent.name)
                    .map_err(|_| NxError::new("path", "entry name is not valid UTF-8"))?;
                if name.is_empty()
                    || name == "."
                    || name == ".."
                    || name.contains('/')
                    || name.contains('\\')
                    || name.contains('\0')
                {
                    return nx_err("path", format!("unsafe entry name '{name}' in subtree"));
                }
                let child_dst = cur_dst.join(name);
                if ent.is_dir {
                    stack.push((ent.target, child_dst));
                } else {
                    self.extract_file_to_path(ent.target, &child_dst)?;
                    extracted += 1;
                }
            }
        }
        Ok(extracted)
    }
}

pub fn extract_pso_seed_from_nx(nx_path: &Path) -> Result<Option<String>> {
    let nx = NxArchive::open(nx_path)?;
    if nx.extra_root == NX_NO {
        return Ok(None);
    }
    let Some((false, fid)) = nx.find_path(nx.extra_root, crate::pso_seed::PSO_SEED_NX_PATH) else {
        return Ok(None);
    };
    let bytes = nx.read_file(fid, true)?;
    let (validated, _) =
        crate::pso_seed::validate_pso_seed_bytes(&bytes, crate::pso_seed::PSO_SEED_NX_PATH)?;
    Ok(Some(validated))
}

fn merge_pso_seed_from_nx_into_dir(nx: &NxArchive, out_dir: &Path) -> Result<Option<(usize, usize)>> {
    if nx.extra_root == NX_NO {
        return Ok(None);
    }
    let Some((false, fid)) = nx.find_path(nx.extra_root, crate::pso_seed::PSO_SEED_NX_PATH) else {
        return Ok(None);
    };
    let bytes = nx.read_file(fid, true)?;
    let (incoming, _) =
        crate::pso_seed::validate_pso_seed_bytes(&bytes, crate::pso_seed::PSO_SEED_NX_PATH)?;
    let out_tsv = out_dir.join("pso_user.tsv");
    let existing = out_tsv.is_file().then_some(out_tsv.as_path());
    let (total, added) = crate::pso_seed::merge_pso_seed_into_file(existing, &incoming, &out_tsv)?;
    Ok(Some((total, added)))
}

pub fn extract_nx_playable_payload(
    nx_path: &Path,
    out_dir: &Path,
    version: Option<&str>,
) -> Result<Option<NxPlayableManifest>> {
    let nx = NxArchive::open(nx_path)?;
    if nx.extra_root == NX_NO {
        return Ok(None);
    }
    let _ = merge_pso_seed_from_nx_into_dir(&nx, out_dir)?;
    let Some((false, man_fid)) = nx.find_path(nx.extra_root, "nx18/manifest.json") else {
        return Ok(None);
    };
    let manifest_bytes = nx.read_file(man_fid, true)?;
    let manifest: NxPlayableManifest =
        serde_json::from_slice(&manifest_bytes).context("parse nx18/manifest.json")?;

    let nx18_out = out_dir.join("nx18");
    fs::create_dir_all(&nx18_out)?;
    fs::write(nx18_out.join("manifest.json"), &manifest_bytes)?;

    if let Some((true, media_dir)) = nx.find_path(nx.extra_root, "nx18/media") {
        nx.extract_subtree(media_dir, &nx18_out.join("media"))?;
    }
    if let Some((true, cheats_dir)) = nx.find_path(nx.extra_root, "nx18/cheats") {
        nx.extract_subtree(cheats_dir, &nx18_out.join("cheats"))?;
    }

    if let Some((true, vers_dir)) = nx.find_path(nx.extra_root, "nx18/versions") {
        let out_vers = nx18_out.join("versions");
        if let Some(raw_v) = version.filter(|s| !s.trim().is_empty()) {
            let trimmed = raw_v.trim();
            let norm = if trimmed.starts_with('v') {
                trimmed.to_string()
            } else {
                format!("v{trimmed}")
            };
            let hit = nx
                .find_path(vers_dir, trimmed)
                .filter(|(is_d, _)| *is_d)
                .map(|(_, d)| (trimmed.to_string(), d))
                .or_else(|| {
                    nx.find_path(vers_dir, &norm)
                        .filter(|(is_d, _)| *is_d)
                        .map(|(_, d)| (norm, d))
                });
            if let Some((key, d)) = hit {
                nx.extract_subtree(d, &out_vers.join(key))?;
            } else {
                bail!("playable version '{trimmed}' not found under nx18/versions/");
            }
        } else {
            for ent in nx.children(vers_dir) {
                if !ent.is_dir {
                    continue;
                }
                let name = std::str::from_utf8(&ent.name)
                    .map_err(|_| NxError::new("path", "version directory name not valid UTF-8"))?;
                if name.is_empty()
                    || name == "."
                    || name == ".."
                    || name.contains('/')
                    || name.contains('\\')
                    || name.contains('\0')
                {
                    return nx_err("path", format!("unsafe version directory name '{name}'"));
                }
                nx.extract_subtree(ent.target, &out_vers.join(name))?;
            }
        }
    }

    Ok(Some(manifest))
}

fn pick_localized<T, F>(locs: &[NxLocalized], f: F) -> Option<T>
where
    F: Fn(&NxLocalized) -> Option<T>,
{
    for target in ["en-us", "en"] {
        for l in locs {
            if l.lang.eq_ignore_ascii_case(target) {
                if let Some(v) = f(l) {
                    return Some(v);
                }
            }
        }
    }
    for l in locs {
        if let Some(v) = f(l) {
            return Some(v);
        }
    }
    None
}

fn decode_nx_zstd_block(bid: u32, raw: &[u8], logical: usize) -> Result<Vec<u8>> {
    #[cfg(has_zstd)]
    {
        if raw.len() < 6 || &raw[0..4] != b"\x28\xB5\x2F\xFD" {
            return nx_err("zstd", format!("block {bid}: not a standard zstd frame"));
        }
        let fhd = raw[4];
        let single_seg = (fhd & 0x20) != 0;
        let dict_flag = fhd & 0x03;
        if !single_seg {
            let wd = raw[5];
            let exp = (wd >> 3) as u32;
            let mant = (wd & 7) as u64;
            if 10 + exp >= 63 {
                return nx_err("zstd", format!("block {bid}: zstd window exponent overflow"));
            }
            let base = 1u64 << (10 + exp);
            let win = base + (base >> 3) * mant;
            if win > MIB {
                return nx_err("zstd", format!("block {bid}: zstd window {win} > 1 MiB"));
            }
        }
        let dict_off = if single_seg { 5 } else { 6 };
        let dict_len = match dict_flag {
            0 => 0usize,
            1 => 1,
            2 => 2,
            _ => 4,
        };
        if dict_len > 0 {
            if dict_off + dict_len > raw.len() {
                return nx_err("zstd", format!("block {bid}: truncated zstd dict_id"));
            }
            let dict_id = match dict_len {
                1 => raw[dict_off] as u32,
                2 => u16::from_le_bytes(raw[dict_off..dict_off + 2].try_into().unwrap()) as u32,
                _ => u32::from_le_bytes(raw[dict_off..dict_off + 4].try_into().unwrap()),
            };
            if dict_id != 0 {
                return nx_err("zstd", format!("block {bid}: zstd frame requires dictionary {dict_id}"));
            }
        }
        let frame_sz = crate::ffi::zstd_find_frame_compressed_size(raw)
            .map_err(|e| NxError::new("zstd", format!("block {bid}: {e}")))?;
        if frame_sz != raw.len() {
            return nx_err(
                "zstd",
                format!("block {bid}: frame size {frame_sz} != stored {} (trailing bytes or multi-frame)", raw.len()),
            );
        }
        let content_sz = crate::ffi::zstd_frame_content_size(raw)
            .map_err(|e| NxError::new("zstd", format!("block {bid}: {e}")))?;
        if content_sz != logical as u64 {
            return nx_err(
                "zstd",
                format!("block {bid}: zstd content size {content_sz} != logical {logical}"),
            );
        }
        let mut dctx = crate::ffi::ZstdDCtx::new()
            .map_err(|e| NxError::new("zstd", format!("block {bid}: {e}")))?;
        let dec = dctx
            .decompress_exact(raw, logical, None)
            .map_err(|e| NxError::new("zstd", format!("block {bid}: {e}")))?;
        if dec.len() != logical {
            return nx_err(
                "zstd",
                format!("block {bid}: decoded {} != logical {logical}", dec.len()),
            );
        }
        Ok(dec)
    }
    #[cfg(not(has_zstd))]
    {
        let _ = (raw, logical);
        nx_err("zstd", format!("block {bid}: zstd support not compiled in"))
    }
}

struct ParsedCatalog {
    apps: Vec<NxApp>,
    programs: Vec<NxProgram>,
    snapshots: Vec<NxSnapshot>,
    history: HashMap<usize, HashMap<usize, NxHistoryRow>>,
    resource_dirs: Vec<(u32, u32)>,
    extra_root: u32,
    media_refs: Vec<(u32, &'static [u16])>,
    opaque_ranges: Vec<(u32, u32)>,
}

struct ParsedManifest {
    dirs: Vec<(u32, u32)>,
    ents: Vec<NxDirEntry>,
    refs: Vec<u32>,
    files: Vec<NxFileRecord>,
}

#[derive(Default, Clone, Debug)]
pub struct ResolvedNxMeta {
    pub nacp: Option<Vec<u8>>,
    pub icon: Option<Vec<u8>>,
    pub title: Option<String>,
    pub publisher: Option<String>,
}

/// Zero-staging random-access `ReadAt` view of a single file inside an `NxArchive`.
struct NxFileStorage {
    archive: Arc<NxArchive>,
    file_idx: u32,
    len: u64,
}

impl ReadAt for NxFileStorage {
    fn len(&self) -> u64 {
        self.len
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        self.archive.read_file_range(self.file_idx, off, buf)
    }
}

// ---------- Inspection API (matches nx18_ios_core.h) ----------

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NxIosSignatureEntry {
    pub team_id: String,
    #[serde(default)]
    pub authority: String,
    pub lc_uuid: String,
    pub signed_sha256: String,
    #[serde(default)]
    pub cdhash: String,
    #[serde(default)]
    pub expires_unix: i64,
    #[serde(default)]
    pub signed_mode: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NxPlayableVersionInfo {
    pub version: u32,
    #[serde(default)]
    pub build_id: String,
    #[serde(default)]
    pub modules: Vec<String>,
    #[serde(default)]
    pub has_patched: bool,
    #[serde(default)]
    pub has_profile: bool,
    #[serde(default)]
    pub has_mac_shaders: bool,
    #[serde(default)]
    pub has_ios_shaders: bool,
    #[serde(default)]
    pub has_jit: bool,
    #[serde(default)]
    pub ios_signatures: BTreeMap<String, NxIosSignatureEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NxPlayableManifest {
    pub schema: u32,
    pub dmsh_chain: String,
    #[serde(default)]
    pub built_at: String,
    #[serde(default)]
    pub default_version: Option<String>,
    #[serde(default)]
    pub versions: BTreeMap<String, NxPlayableVersionInfo>,
    #[serde(default)]
    pub media_files: Vec<String>,
    #[serde(default)]
    pub cheat_files: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NxInspectVersion {
    pub version: u32,
    pub display_version: String,
    pub snapshot_type: String,
    pub kind: String,
    pub logical_size: u64,
    pub build_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NxInspectDlc {
    pub addon_title_id: String,
    pub index: u32,
    pub version: u32,
    pub kind: String,
    pub logical_size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NxInspectApp {
    pub title_id: String,
    pub name: String,
    pub publisher: String,
    pub platform: u8,
    pub is_switch2: bool,
    pub versions: Vec<NxInspectVersion>,
    pub dlcs: Vec<NxInspectDlc>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NxProgramInfo {
    pub slot: u32,
    pub program_index: u32,
    pub title_id: String,
    pub is_switch2: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NxInspection {
    pub format_version: String,
    pub generation: u64,
    pub archive_size: u64,
    pub fell_back_from_generation: Option<u64>,
    #[serde(default)]
    pub is_nx18_sealed: bool,
    #[serde(default)]
    pub verified_integrity: bool,
    #[serde(default)]
    pub unique_blocks: u64,
    #[serde(default)]
    pub total_logical_bytes: u64,
    #[serde(default)]
    pub has_extra_files: bool,
    #[serde(default)]
    pub playable_payload: Option<NxPlayableManifest>,
    #[serde(default)]
    pub programs: Vec<NxProgramInfo>,
    #[serde(default)]
    pub has_switch2_edition: bool,
    pub applications: Vec<NxInspectApp>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScannedPackageEntry {
    pub path: String,
    pub file_name: String,
    pub role: String,
    pub title_id: String,
    pub version: u32,
    pub display_version: Option<String>,
    pub file_size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScannedSwitchPackages {
    pub title_id: String,
    pub name: String,
    pub is_switch2: bool,
    pub base: Option<ScannedPackageEntry>,
    pub updates: Vec<ScannedPackageEntry>,
    pub dlcs: Vec<ScannedPackageEntry>,
    pub warnings: Vec<String>,
}

fn snap_type_name(t: u8) -> &'static str {
    match t {
        SNAP_BASE => "base",
        SNAP_UPDATE => "update",
        SNAP_DLC => "dlc",
        SNAP_STANDALONE => "standalone_update",
        _ => "unknown",
    }
}

fn dlc_index_for(dlc_tid: u64, app_id: u64) -> Option<u32> {
    let base = app_id.checked_add(0x1000)?;
    if dlc_tid > base && dlc_tid <= base + 2000 {
        Some((dlc_tid - base) as u32)
    } else {
        None
    }
}

fn dlc_index_for_app(dlc_tid: u64, app_id: u64, primary_prog_id: Option<u64>) -> Option<u32> {
    if let Some(idx) = dlc_index_for(dlc_tid, app_id) {
        return Some(idx);
    }
    if let Some(pid) = primary_prog_id {
        if let Some(idx) = dlc_index_for(dlc_tid, pid) {
            return Some(idx);
        }
        if let Some(idx) = crate::nup_dump::dlc_index_exact(dlc_tid, pid) {
            return Some(idx);
        }
    }
    if let Some(idx) = crate::nup_dump::dlc_index_exact(dlc_tid, app_id) {
        return Some(idx);
    }
    // Switch 2 Edition packages may bundle Switch 1 (0100...) DLC snapshots under a 0400... app (or vice versa).
    let app_hi = app_id >> 56;
    let dlc_hi = dlc_tid >> 56;
    if (app_hi == 0x04 && dlc_hi == 0x01) || (app_hi == 0x01 && dlc_hi == 0x04) {
        let low = dlc_tid & 0xFFF;
        if (dlc_tid & 0x1000) != 0 && (1..=2000).contains(&low) {
            return Some(low as u32);
        }
    }
    None
}

fn resolve_dlc_tid(nx: &Arc<NxArchive>, s: &NxSnapshot) -> Option<u64> {
    if let Some(tid) = s.addon_title_id {
        return Some(tid);
    }
    if s.kind == "native" {
        let ncas = collect_native_nca_storages(nx, s);
        return probe_plain_dnca_dlc_tid(&ncas);
    }
    None
}

fn collect_native_nca_storages(nx: &Arc<NxArchive>, s: &NxSnapshot) -> Vec<(String, Arc<dyn ReadAt>)> {
    let mut out = Vec::new();
    for ent in nx.children(s.root) {
        if ent.is_dir {
            continue;
        }
        let name = String::from_utf8_lossy(&ent.name).into_owned();
        if name.to_ascii_lowercase().ends_with(".nca") {
            let len = nx.files[ent.target as usize].size;
            let st: Arc<dyn ReadAt> = Arc::new(NxFileStorage {
                archive: nx.clone(),
                file_idx: ent.target,
                len,
            });
            out.push((name, st));
        }
    }
    out
}

pub fn inspect_nx_archive(nx_path: &Path) -> Result<NxInspection> {
    inspect_nx_archive_ex(nx_path, false)
}

pub fn inspect_nx_archive_ex(nx_path: &Path, full_verify: bool) -> Result<NxInspection> {
    let nx = Arc::new(NxArchive::open(nx_path)?);
    if full_verify {
        nx.verify_all()?;
    }
    let unique_blocks = nx.blocks.len() as u64;
    let total_logical_bytes = nx
        .files
        .iter()
        .map(|f| f.size)
        .fold(0u64, u64::saturating_add);
    let mut applications = Vec::with_capacity(nx.apps.len());

    for app in &nx.apps {
        let primary_prog = nx.primary_program_of(app);
        let app_tid_u64 = primary_prog.map(|p| p.id).unwrap_or(app.id);
        let title_id = format!("{app_tid_u64:016X}");
        let is_switch2 = app.platform == 2 || title_id.starts_with("04");

        let mut name = app
            .title
            .clone()
            .filter(|t| is_clean_display_name(t))
            .or_else(|| {
                pick_localized(&app.localized, |l| {
                    l.title.clone().filter(|t| is_clean_display_name(t))
                })
            })
            .unwrap_or_default();
        let mut publisher = app
            .publisher
            .clone()
            .filter(|p| is_clean_display_name(p))
            .unwrap_or_default();
        if (name.is_empty() || publisher.is_empty()) && app.nacp != NX_NO {
            if let Ok(nb) = nx.read_media(app.nacp) {
                if nb.len() == 0x4000 {
                    let parsed = parse_control_nacp(&nb);
                    if name.is_empty() && !parsed.title.is_empty() {
                        name = parsed.title;
                    }
                    if publisher.is_empty() && !parsed.publisher.is_empty() {
                        publisher = parsed.publisher;
                    }
                }
            }
        }
        if name.is_empty() || name.eq_ignore_ascii_case(&title_id) {
            if let Some(embedded_name) = nx.read_embedded_nx18_title(&title_id) {
                name = embedded_name;
            }
        }
        if name.is_empty() {
            name = title_id.clone();
        }

        let mut versions = Vec::new();
        let mut dlcs = Vec::new();
        for si in app.first_snapshot as usize..(app.first_snapshot + app.nsnapshots) as usize {
            let s = &nx.snapshots[si];
            if s.snap_type == SNAP_DLC {
                let addon_tid = resolve_dlc_tid(&nx, s);
                let addon_str = addon_tid
                    .map(|t| format!("{t:016X}"))
                    .unwrap_or_default();
                let idx = addon_tid
                    .and_then(|t| dlc_index_for_app(t, app.id, primary_prog.map(|p| p.id)))
                    .unwrap_or(0);
                dlcs.push(NxInspectDlc {
                    addon_title_id: addon_str,
                    index: idx,
                    version: s.version,
                    kind: s.kind.clone(),
                    logical_size: s.logical_size,
                });
            } else if primary_prog.map_or(true, |p| s.program as usize == p.index) {
                let dv = s
                    .display_version
                    .clone()
                    .filter(|v| !v.trim().is_empty())
                    .or_else(|| {
                        nx.resolve_snapshot_meta(si)
                            .ok()
                            .and_then(|m| m.nacp)
                            .map(|nb| parse_control_nacp(&nb).version)
                    })
                    .unwrap_or_else(|| {
                        if s.version == 0 {
                            "1.0.0".to_string()
                        } else {
                            format!("v{}", s.version)
                        }
                    });
                let build_id = if (s.flags & 1) != 0 {
                    s.build_id.iter().map(|b| format!("{b:02x}")).collect()
                } else {
                    String::new()
                };
                versions.push(NxInspectVersion {
                    version: s.version,
                    display_version: dv,
                    snapshot_type: snap_type_name(s.snap_type).to_string(),
                    kind: s.kind.clone(),
                    logical_size: s.logical_size,
                    build_id,
                });
            }
        }
        versions.sort_by_key(|v| v.version);

        applications.push(NxInspectApp {
            title_id,
            name,
            publisher,
            platform: app.platform,
            is_switch2,
            versions,
            dlcs,
        });
    }

    let programs: Vec<NxProgramInfo> = nx
        .programs
        .iter()
        .enumerate()
        .map(|(slot_i, p)| {
            let pidx = crate::nup_dump::program_index(p.id).unwrap_or((p.id & 0xFFF) as u32);
            NxProgramInfo {
                slot: slot_i as u32,
                program_index: pidx,
                title_id: format!("{:016X}", p.id),
                is_switch2: (p.id >> 56) == 0x04,
            }
        })
        .collect();
    let has_switch2_edition = if programs.len() > 1 {
        let lowest = programs
            .iter()
            .min_by_key(|p| (p.program_index, p.slot))
            .unwrap();
        !lowest.is_switch2 && programs.iter().any(|p| p.is_switch2)
    } else {
        false
    };

    let has_extra_files = nx.extra_root != NX_NO;
    let playable_payload = nx.read_playable_manifest().ok().flatten();

    Ok(NxInspection {
        format_version: format!("{}.{}", nx.major, nx.minor),
        generation: nx.generation,
        archive_size: nx.archive_size,
        fell_back_from_generation: nx.fell_back_from_generation,
        is_nx18_sealed: nx.is_nx18_sealed,
        verified_integrity: full_verify,
        unique_blocks,
        total_logical_bytes,
        has_extra_files,
        playable_payload,
        programs,
        has_switch2_edition,
        applications,
    })
}

pub fn inspect_nx_archive_to_json(nx_path: &Path, out_json_path: &Path) -> Result<NxInspection> {
    inspect_nx_archive_to_json_ex(nx_path, out_json_path, false)
}

pub fn inspect_nx_archive_to_json_ex(
    nx_path: &Path,
    out_json_path: &Path,
    full_verify: bool,
) -> Result<NxInspection> {
    let info = inspect_nx_archive_ex(nx_path, full_verify)?;
    if let Some(p) = out_json_path.parent() {
        fs::create_dir_all(p)?;
    }
    fs::write(out_json_path, serde_json::to_string_pretty(&info)? + "\n")
        .with_context(|| format!("write {}", out_json_path.display()))?;
    Ok(info)
}

fn is_switch_package_file(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    if name.starts_with('.') {
        return false;
    }
    let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
        return false;
    };
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "nsp" | "xci" | "nsz" | "xcz"
    )
}

/// Scans a Switch game folder, `.nup` container, Dump Folder, or single `.nsp`/`.xci`/`.nsz`/`.xcz`
/// file and classifies Base, Update, and DLC packages for Virtual Cart (`.nx`) packing.
pub fn scan_switch_packages_for_nx(
    source: &Path,
    prod_keys_path: Option<&Path>,
    want_title_id: Option<&str>,
) -> Result<ScannedSwitchPackages> {
    let _ncz_cache_guard = crate::nx_archive::NczCacheGuard;
    if let Some(nup_path) = crate::nup_dump::resolve_nup_source(source) {
        return scan_nup_packages_for_nx(&nup_path, want_title_id);
    }
    if crate::nup_dump::is_dump_folder(source) {
        return scan_dump_folder_packages_for_nx(source);
    }

    let want_tid = match want_title_id.filter(|s| !s.trim().is_empty()) {
        Some(s) => Some(
            u64::from_str_radix(s.trim().trim_start_matches("0x").trim_start_matches("0X"), 16)
                .with_context(|| format!("invalid title_id '{s}'"))?
                & !0xFFFu64,
        ),
        None => None,
    };

    let mut keys = match prod_keys_path {
        Some(p) if p.is_file() => ProdKeys::from_file(p)?,
        _ => ProdKeys::default(),
    };

    let mut candidates: Vec<PathBuf> = Vec::new();
    if source.is_dir() {
        for entry in fs::read_dir(source).with_context(|| format!("read_dir {}", source.display()))? {
            let entry = entry?;
            let p = entry.path();
            if p.is_file() && is_switch_package_file(&p) {
                candidates.push(p);
            }
        }
        candidates.sort();
    } else if source.is_file() {
        candidates.push(source.to_path_buf());
    } else {
        bail!("source path does not exist: {}", source.display());
    }

    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let scratch_dir =
        std::env::temp_dir().join(format!("nx18_scan_pkg_{}_{nonce}", std::process::id()));
    fs::create_dir_all(&scratch_dir)?;
    struct ScanGuard(PathBuf);
    impl Drop for ScanGuard {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let _guard = ScanGuard(scratch_dir.clone());

    struct RawDiscovered {
        app_id: u64,
        entry: ScannedPackageEntry,
        title_name: Option<String>,
    }

    let mut raw_bases: Vec<RawDiscovered> = Vec::new();
    let mut raw_updates: Vec<RawDiscovered> = Vec::new();
    let mut raw_dlcs: Vec<RawDiscovered> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();

    for (idx, file_path) in candidates.iter().enumerate() {
        let file_name = file_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or_default()
            .to_string();
        let file_size = fs::metadata(file_path).map(|m| m.len()).unwrap_or(0);
        let path_str = file_path.to_string_lossy().into_owned();

        let pkg = match open_package(file_path, &mut keys, &scratch_dir, &format!("scan{idx}")) {
            Ok(p) => p,
            Err(e) => {
                warnings.push(format!("{file_name}: {e}"));
                continue;
            }
        };

        let mut ctrls_by_tid: HashMap<u64, ControlNacp> = HashMap::new();
        let mut ctrls_by_cid: HashMap<[u8; 16], ControlNacp> = HashMap::new();
        for n in &pkg.ncas {
            if n.content_type == 2 {
                if let Ok(c) = read_control_nca(n) {
                    if let Some(cid) = n.content_id {
                        ctrls_by_cid.insert(cid, c.clone());
                    }
                    ctrls_by_tid.entry(n.title_id).or_insert(c);
                }
            }
        }
        let first_ctrl = ctrls_by_tid.values().next().cloned();
        let pkg_has_sparse_base = pkg
            .ncas
            .iter()
            .any(|n| n.content_type == 0 && !n.is_patch_program() && n.is_sparse());
        let pkg_base_start = raw_bases.len();
        let pkg_upd_start = raw_updates.len();

        let mut found_any_cnmt = false;
        for n in &pkg.ncas {
            if n.content_type != 1 {
                continue;
            }
            let Ok(cnmt) = parse_cnmt_from_nca(n) else {
                continue;
            };
            let cnmt_ctrl = cnmt
                .content_ids
                .iter()
                .find_map(|(cid, _)| ctrls_by_cid.get(cid));
            match cnmt.meta_type {
                0x80 if cnmt.title_id != 0 => {
                    found_any_cnmt = true;
                    let app_id = cnmt.title_id & !0xFFFu64;
                    let ctrl = cnmt_ctrl
                        .or_else(|| ctrls_by_tid.get(&cnmt.title_id))
                        .or(first_ctrl.as_ref());
                    raw_bases.push(RawDiscovered {
                        app_id,
                        entry: ScannedPackageEntry {
                            path: path_str.clone(),
                            file_name: file_name.clone(),
                            role: "base".to_string(),
                            title_id: format!("{:016X}", cnmt.title_id),
                            version: cnmt.version,
                            display_version: ctrl
                                .map(|c| c.version.clone())
                                .filter(|v| !v.is_empty()),
                            file_size,
                        },
                        title_name: ctrl.map(|c| c.title.clone()).filter(|t| !t.is_empty()),
                    });
                }
                0x81 if cnmt.title_id != 0 => {
                    found_any_cnmt = true;
                    let app_id = cnmt.title_id & !0xFFFu64;
                    let ctrl = cnmt_ctrl
                        .or_else(|| ctrls_by_tid.get(&cnmt.title_id))
                        .or_else(|| ctrls_by_tid.get(&app_id))
                        .or(first_ctrl.as_ref());
                    raw_updates.push(RawDiscovered {
                        app_id,
                        entry: ScannedPackageEntry {
                            path: path_str.clone(),
                            file_name: file_name.clone(),
                            role: "update".to_string(),
                            title_id: format!("{:016X}", cnmt.title_id),
                            version: cnmt.version,
                            display_version: ctrl
                                .map(|c| c.version.clone())
                                .filter(|v| !v.is_empty()),
                            file_size,
                        },
                        title_name: ctrl.map(|c| c.title.clone()).filter(|t| !t.is_empty()),
                    });
                }
                0x82 if cnmt.title_id != 0 => {
                    found_any_cnmt = true;
                    let app_id = cnmt.title_id.saturating_sub(0x1000) & !0xFFFu64;
                    raw_dlcs.push(RawDiscovered {
                        app_id,
                        entry: ScannedPackageEntry {
                            path: path_str.clone(),
                            file_name: file_name.clone(),
                            role: "dlc".to_string(),
                            title_id: format!("{:016X}", cnmt.title_id),
                            version: cnmt.version,
                            display_version: None,
                            file_size,
                        },
                        title_name: None,
                    });
                }
                _ => {}
            }
        }
        // When a combined (1G+1U) package has a sparse base Program NCA that can only run through
        // its embedded update, advertise the embedded update's playable version on the base row.
        if pkg_has_sparse_base {
            for base_item in &mut raw_bases[pkg_base_start..] {
                if let Some(best_emb) = raw_updates[pkg_upd_start..]
                    .iter()
                    .filter(|u| u.app_id == base_item.app_id)
                    .max_by_key(|u| u.entry.version)
                {
                    if best_emb.entry.version > base_item.entry.version {
                        base_item.entry.version = best_emb.entry.version;
                    }
                    if best_emb.entry.display_version.is_some() {
                        base_item.entry.display_version = best_emb.entry.display_version.clone();
                    }
                    if best_emb.title_name.is_some() {
                        base_item.title_name = best_emb.title_name.clone();
                    }
                }
            }
        }

        if !found_any_cnmt {
            let mut classified = false;
            for n in &pkg.ncas {
                if n.content_type == 0 && n.title_id != 0 {
                    classified = true;
                    let app_id = n.title_id & !0xFFFu64;
                    let ctrl = ctrls_by_tid.get(&n.title_id).or(first_ctrl.as_ref());
                    if (n.title_id & 0xFFF) == 0x800 {
                        raw_updates.push(RawDiscovered {
                            app_id,
                            entry: ScannedPackageEntry {
                                path: path_str.clone(),
                                file_name: file_name.clone(),
                                role: "update".to_string(),
                                title_id: format!("{:016X}", n.title_id),
                                version: 65536,
                                display_version: ctrl
                                    .map(|c| c.version.clone())
                                    .filter(|v| !v.is_empty()),
                                file_size,
                            },
                            title_name: ctrl.map(|c| c.title.clone()).filter(|t| !t.is_empty()),
                        });
                    } else {
                        raw_bases.push(RawDiscovered {
                            app_id,
                            entry: ScannedPackageEntry {
                                path: path_str.clone(),
                                file_name: file_name.clone(),
                                role: "base".to_string(),
                                title_id: format!("{:016X}", n.title_id),
                                version: 0,
                                display_version: ctrl
                                    .map(|c| c.version.clone())
                                    .filter(|v| !v.is_empty()),
                                file_size,
                            },
                            title_name: ctrl.map(|c| c.title.clone()).filter(|t| !t.is_empty()),
                        });
                    }
                } else if (n.content_type == 4 || n.content_type == 5) && (n.title_id & 0x1000) != 0
                {
                    classified = true;
                    let app_id = n.title_id.saturating_sub(0x1000) & !0xFFFu64;
                    raw_dlcs.push(RawDiscovered {
                        app_id,
                        entry: ScannedPackageEntry {
                            path: path_str.clone(),
                            file_name: file_name.clone(),
                            role: "dlc".to_string(),
                            title_id: format!("{:016X}", n.title_id),
                            version: 0,
                            display_version: None,
                            file_size,
                        },
                        title_name: None,
                    });
                }
            }
            if !classified {
                warnings.push(format!(
                    "{file_name}: no readable Program/Data NCA found{}",
                    pkg.err_summary()
                ));
            }
        }
    }

    let target_app_id = want_tid
        .or_else(|| raw_bases.first().map(|b| b.app_id))
        .or_else(|| raw_updates.first().map(|u| u.app_id))
        .or_else(|| raw_dlcs.first().map(|d| d.app_id))
        .unwrap_or(0);

    let base_item = raw_bases
        .iter()
        .find(|b| target_app_id == 0 || b.app_id == target_app_id)
        .or_else(|| if want_tid.is_none() { raw_bases.first() } else { None });
    let base_path_str = base_item.map(|b| b.entry.path.as_str());

    let mut seen_upd_paths: HashSet<(String, u32)> = HashSet::new();
    let mut updates: Vec<ScannedPackageEntry> = Vec::new();
    for u in &raw_updates {
        if target_app_id != 0 && u.app_id != target_app_id {
            continue;
        }
        // If update is embedded inside the base multi-content file, omit duplicate separate path row.
        if base_path_str == Some(u.entry.path.as_str()) {
            continue;
        }
        if seen_upd_paths.insert((u.entry.path.clone(), u.entry.version)) {
            updates.push(u.entry.clone());
        }
    }
    updates.sort_by(|a, b| a.version.cmp(&b.version).then(a.file_name.cmp(&b.file_name)));

    let mut seen_dlc_keys: HashSet<(String, String)> = HashSet::new();
    let mut dlcs: Vec<ScannedPackageEntry> = Vec::new();
    for d in &raw_dlcs {
        let dlc_tid_u64 = u64::from_str_radix(&d.entry.title_id, 16).unwrap_or(0);
        let matches_app = target_app_id == 0
            || d.app_id == target_app_id
            || dlc_index_for_app(dlc_tid_u64, target_app_id, Some(target_app_id)).is_some();
        if !matches_app {
            continue;
        }
        if base_path_str == Some(d.entry.path.as_str()) {
            continue;
        }
        if seen_dlc_keys.insert((d.entry.path.clone(), d.entry.title_id.clone())) {
            dlcs.push(d.entry.clone());
        }
    }
    dlcs.sort_by(|a, b| a.title_id.cmp(&b.title_id).then(a.version.cmp(&b.version)));

    let title_id = if target_app_id != 0 {
        format!("{target_app_id:016X}")
    } else {
        String::new()
    };
    let name = raw_updates
        .iter()
        .rev()
        .find(|u| target_app_id == 0 || u.app_id == target_app_id)
        .and_then(|u| u.title_name.clone())
        .or_else(|| base_item.and_then(|b| b.title_name.clone()))
        .unwrap_or_else(|| title_id.clone());
    let is_switch2 = title_id.starts_with("04");

    Ok(ScannedSwitchPackages {
        title_id,
        name,
        is_switch2,
        base: base_item.map(|b| b.entry.clone()),
        updates,
        dlcs,
        warnings,
    })
}

fn scan_nup_packages_for_nx(
    nup_path: &Path,
    want_title_id: Option<&str>,
) -> Result<ScannedSwitchPackages> {
    let nup = crate::nup_dump::NupReader::open(nup_path)?;
    let scan = nup.scan(want_title_id)?;
    let nup_path_str = nup_path.to_string_lossy().into_owned();
    let nup_fname = nup_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("game.nup")
        .to_string();
    let title_id = format!("{:016X}", scan.program_id);
    let is_switch2 = title_id.starts_with("04");

    let mut best_name: Option<String> = None;
    let base = if let Some(bi) = scan.base_pkg {
        let pkg = &nup.packages[bi];
        let ctrl = nup.package_control_meta(bi, None).ok().flatten();
        if let Some(t) = ctrl
            .as_ref()
            .map(|c| c.title.as_str())
            .filter(|t| !t.is_empty())
        {
            best_name = Some(t.to_string());
        }
        Some(ScannedPackageEntry {
            path: nup_path_str.clone(),
            file_name: pkg.display_label(&nup_fname),
            role: "base".to_string(),
            title_id: title_id.clone(),
            version: pkg.version,
            display_version: ctrl
                .as_ref()
                .map(|c| c.version.clone())
                .filter(|v| !v.is_empty()),
            file_size: nup.tree_bytes(pkg.root),
        })
    } else {
        None
    };

    let mut updates = Vec::with_capacity(scan.update_pkgs.len());
    for (&ver, &pi) in &scan.update_pkgs {
        let pkg = &nup.packages[pi];
        let ctrl = nup
            .package_control_meta(
                pi,
                if scan.base_pkg.is_none() {
                    scan.meta_fallback_pkg
                } else {
                    None
                },
            )
            .ok()
            .flatten();
        if let Some(t) = ctrl
            .as_ref()
            .map(|c| c.title.as_str())
            .filter(|t| !t.is_empty())
        {
            best_name = Some(t.to_string());
        }
        updates.push(ScannedPackageEntry {
            path: nup_path_str.clone(),
            file_name: pkg.display_label(&nup_fname),
            role: "update".to_string(),
            title_id: title_id.clone(),
            version: ver,
            display_version: ctrl
                .as_ref()
                .map(|c| c.version.clone())
                .filter(|v| !v.is_empty()),
            file_size: nup.tree_bytes(pkg.root),
        });
    }

    let mut dlcs = Vec::with_capacity(scan.dlc_pkgs.len());
    for (&dtid, &pi) in &scan.dlc_pkgs {
        let pkg = &nup.packages[pi];
        dlcs.push(ScannedPackageEntry {
            path: nup_path_str.clone(),
            file_name: pkg.display_label(&nup_fname),
            role: "dlc".to_string(),
            title_id: format!("{dtid:016X}"),
            version: pkg.version,
            display_version: None,
            file_size: nup.tree_bytes(pkg.root),
        });
    }

    let name = best_name.unwrap_or_else(|| title_id.clone());
    Ok(ScannedSwitchPackages {
        title_id,
        name,
        is_switch2,
        base,
        updates,
        dlcs,
        warnings: Vec::new(),
    })
}

fn scan_dump_folder_packages_for_nx(folder: &Path) -> Result<ScannedSwitchPackages> {
    let scan = crate::nup_dump::scan_dump_folder(folder)?;
    let title_id = format!("{:016X}", scan.program_id);
    let is_switch2 = title_id.starts_with("04");
    let mut best_name: Option<String> = None;

    let base = if let Some(ref bdir) = scan.base_dir {
        if bdir.join("romfs").is_dir() {
            let ctrl = crate::nup_dump::read_dump_optional_control(bdir);
            if let Some(t) = ctrl
                .as_ref()
                .map(|c| c.title.as_str())
                .filter(|t| !t.is_empty())
            {
                best_name = Some(t.to_string());
            }
            let label = if bdir == folder {
                folder
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("base")
                    .to_string()
            } else {
                "base".to_string()
            };
            Some(ScannedPackageEntry {
                path: bdir.to_string_lossy().into_owned(),
                file_name: label,
                role: "base".to_string(),
                title_id: title_id.clone(),
                version: 0,
                display_version: ctrl
                    .as_ref()
                    .map(|c| c.version.clone())
                    .filter(|v| !v.is_empty()),
                file_size: crate::nup_dump::host_dir_tree_bytes(bdir),
            })
        } else {
            None
        }
    } else {
        None
    };

    let mut updates = Vec::with_capacity(scan.update_dirs.len());
    for (&ver, udir) in &scan.update_dirs {
        let ctrl = crate::nup_dump::read_dump_optional_control(udir);
        if let Some(t) = ctrl
            .as_ref()
            .map(|c| c.title.as_str())
            .filter(|t| !t.is_empty())
        {
            best_name = Some(t.to_string());
        }
        updates.push(ScannedPackageEntry {
            path: udir.to_string_lossy().into_owned(),
            file_name: format!("updates/{ver}"),
            role: "update".to_string(),
            title_id: title_id.clone(),
            version: ver,
            display_version: ctrl
                .as_ref()
                .map(|c| c.version.clone())
                .filter(|v| !v.is_empty()),
            file_size: crate::nup_dump::host_dir_tree_bytes(udir),
        });
    }

    let mut dlcs = Vec::with_capacity(scan.dlc_romfs_dirs.len());
    for (&dtid, rdir) in &scan.dlc_romfs_dirs {
        dlcs.push(ScannedPackageEntry {
            path: rdir.to_string_lossy().into_owned(),
            file_name: format!("dlc/{dtid:016X}"),
            role: "dlc".to_string(),
            title_id: format!("{dtid:016X}"),
            version: 0,
            display_version: None,
            file_size: crate::nup_dump::host_dir_tree_bytes(rdir),
        });
    }

    let name = best_name.unwrap_or_else(|| title_id.clone());
    Ok(ScannedSwitchPackages {
        title_id,
        name,
        is_switch2,
        base,
        updates,
        dlcs,
        warnings: Vec::new(),
    })
}

pub fn scan_switch_packages_to_json(
    source: &Path,
    prod_keys_path: Option<&Path>,
    want_title_id: Option<&str>,
    out_json_path: &Path,
) -> Result<ScannedSwitchPackages> {
    let info = scan_switch_packages_for_nx(source, prod_keys_path, want_title_id)?;
    if let Some(p) = out_json_path.parent() {
        fs::create_dir_all(p)?;
    }
    fs::write(out_json_path, serde_json::to_string_pretty(&info)? + "\n")
        .with_context(|| format!("write {}", out_json_path.display()))?;
    Ok(info)
}

// ---------- Cartridge Extraction from .nx ----------

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NxVersionSummary {
    pub version: u32,
    pub display_version: String,
    pub snapshot_type: String,
    pub logical_size: u64,
}

#[derive(Clone, Debug)]
pub struct ExtractedNxCartridge {
    pub title_id: String,
    pub program_id: u64,
    pub name: String,
    pub version: String,
    pub is_switch2_hint: bool,
    pub exefs_dir: PathBuf,
    pub modules: Vec<String>,
    pub romfs_img_path: PathBuf,
    pub romfs_programs_dir: Option<PathBuf>,
    pub storage_mode_used: String,
    pub icon_jpg: Option<Vec<u8>>,
    pub nx_active_version: u32,
    pub nx_available_versions: Vec<NxVersionSummary>,
    pub dlc_count: usize,
}

fn select_app_and_snapshot(
    nx: &NxArchive,
    want_title_id: Option<&str>,
    want_version: Option<u32>,
) -> Result<(usize, usize, Vec<NxVersionSummary>)> {
    let want_tid = match want_title_id.filter(|s| !s.trim().is_empty()) {
        Some(s) => Some(
            u64::from_str_radix(s.trim().trim_start_matches("0x").trim_start_matches("0X"), 16)
                .with_context(|| format!("invalid nx_title_id '{s}'"))?,
        ),
        None => None,
    };

    let game_apps: Vec<&NxApp> = nx
        .apps
        .iter()
        .filter(|a| {
            (a.first_snapshot as usize..(a.first_snapshot + a.nsnapshots) as usize)
                .any(|si| nx.snapshots[si].snap_type != SNAP_DLC)
        })
        .collect();

    let app = if let Some(tid) = want_tid {
        game_apps
            .iter()
            .copied()
            .find(|a| {
                a.id == tid
                    || nx.primary_program_of(a).map_or(false, |p| p.id == tid)
            })
            .ok_or_else(|| NxError::new("select", format!("title_id {tid:016X} not found in archive")))?
    } else if game_apps.len() == 1 {
        game_apps[0]
    } else if game_apps.is_empty() {
        return nx_err("select", "archive contains no playable application (only DLC)");
    } else {
        return nx_err(
            "select",
            format!("archive contains {} games; specify nx_title_id", game_apps.len()),
        );
    };

    let prog = nx
        .primary_program_of(app)
        .ok_or_else(|| NxError::new("select", format!("application {:016X} has no program", app.id)))?;

    let mut playable: Vec<&NxSnapshot> = (app.first_snapshot as usize
        ..(app.first_snapshot + app.nsnapshots) as usize)
        .map(|si| &nx.snapshots[si])
        .filter(|s| {
            s.snap_type != SNAP_DLC
                && s.snap_type != SNAP_UNKNOWN
                && s.program as usize == prog.index
                && (s.kind == "native"
                    || (s.exefs_dir != NX_NO
                        && nx
                            .children(s.exefs_dir)
                            .iter()
                            .any(|e| !e.is_dir && e.name == b"main"))
                    || (s.romfs_dir != NX_NO && !nx.children(s.romfs_dir).is_empty()))
        })
        .collect();
    if playable.is_empty() {
        return nx_err(
            "select",
            format!("no playable snapshot found for {:016X}", app.id),
        );
    }
    playable.sort_by_key(|s| s.version);
    let avail: Vec<NxVersionSummary> = playable
        .iter()
        .map(|s| {
            let dv = s
                .display_version
                .clone()
                .filter(|v| !v.trim().is_empty())
                .or_else(|| {
                    nx.resolve_snapshot_meta(s.index)
                        .ok()
                        .and_then(|m| m.nacp)
                        .map(|nb| parse_control_nacp(&nb).version)
                        .filter(|v| !v.trim().is_empty())
                })
                .unwrap_or_else(|| {
                    if s.version == 0 {
                        "1.0.0".to_string()
                    } else {
                        format!("v{}", s.version)
                    }
                });
            NxVersionSummary {
                version: s.version,
                display_version: dv,
                snapshot_type: snap_type_name(s.snap_type).to_string(),
                logical_size: s.logical_size,
            }
        })
        .collect();
    let avail_nums: Vec<u32> = avail.iter().map(|v| v.version).collect();

    let chosen = if let Some(v) = want_version {
        playable
            .iter()
            .copied()
            .find(|s| s.version == v)
            .ok_or_else(|| {
                NxError::new(
                    "select",
                    format!("version {v} not found in archive (available: {avail_nums:?})"),
                )
            })?
    } else {
        // Default to highest version (latest update if present, else base)
        *playable.last().unwrap()
    };

    Ok((app.index, chosen.index, avail))
}

/// Peek the selected application's uppercase 16-hex `title_id` without extracting yet
/// (used to know `game_dir` before computing relative backing paths for `DMROMFSN`).
pub fn peek_nx_title_id(nx_path: &Path, want_title_id: Option<&str>) -> Result<String> {
    let nx = NxArchive::open(nx_path)?;
    let (app_idx, _, _) = select_app_and_snapshot(&nx, want_title_id, None)?;
    let app = &nx.apps[app_idx];
    let pid = nx.primary_program_of(app).map(|p| p.id).unwrap_or(app.id);
    Ok(format!("{pid:016X}"))
}

fn collect_nx_dir_files(nx: &NxArchive, root_dir: u32) -> Vec<(String, u32)> {
    let mut out = Vec::new();
    let mut stack: Vec<(u32, String)> = vec![(root_dir, String::new())];
    while let Some((d, pre)) = stack.pop() {
        let kids = nx.children(d);
        for ent in kids.iter().rev() {
            let name = String::from_utf8_lossy(&ent.name).into_owned();
            let path = if pre.is_empty() {
                name
            } else {
                format!("{pre}/{name}")
            };
            if ent.is_dir {
                stack.push((ent.target, path));
            } else {
                out.push((path, ent.target));
            }
        }
    }
    out
}

fn write_nx_files_to_dmromfsn(
    nx: &NxArchive,
    raw_files: Vec<(String, u32)>,
    snapshot_identity: [u8; 32],
    backing_nx_path: &str,
    out_img: &Path,
) -> Result<()> {
    // Compact referenced blocks, refs, and CRC-32C slices for this image
    let mut block_remap: HashMap<u32, u32> = HashMap::new();
    let mut blocks: Vec<NxBlockEntry> = Vec::new();
    let mut refs: Vec<u32> = Vec::new();
    let mut checks: Vec<u32> = Vec::new();
    let mut entries: Vec<(String, u64, u64, u8)> = Vec::with_capacity(raw_files.len());

    for (rel_path, file_idx) in raw_files {
        let f = &nx.files[file_idx as usize];
        let first_ref = refs.len() as u64;
        for k in 0..(f.ref_count as usize) {
            let old_bid = nx.refs[f.first_ref as usize + k];
            let new_bid = match block_remap.get(&old_bid) {
                Some(&nb) => nb,
                None => {
                    let old_blk = nx.blocks[old_bid as usize];
                    let nslices = (old_blk.logical_size as usize).div_ceil(NX_CHECK_SIZE);
                    let new_first_check = checks.len() as u32;
                    let old_fc = old_blk.first_check as usize;
                    checks.extend_from_slice(&nx.integrity[old_fc..old_fc + nslices]);
                    let mut nb_ent = old_blk;
                    nb_ent.first_check = new_first_check;
                    let nb = blocks.len() as u32;
                    blocks.push(nb_ent);
                    block_remap.insert(old_bid, nb);
                    nb
                }
            };
            refs.push(new_bid);
        }
        let packed_a = first_ref | ((f.chunk_log2 as u64) << 32);
        entries.push((rel_path, packed_a, f.size, 0u8));
    }

    write_nx_virtual_romfs_image(
        out_img,
        backing_nx_path,
        nx.generation,
        nx.data_end.max(NX_DATA_START),
        snapshot_identity,
        true,
        &blocks,
        &refs,
        &checks,
        &entries,
    )
}

fn write_nx_dir_to_dmromfsn(
    nx: &NxArchive,
    romfs_dir: Option<u32>,
    snapshot_identity: [u8; 32],
    backing_nx_path: &str,
    out_img: &Path,
) -> Result<()> {
    let raw_files = match romfs_dir {
        Some(d) => collect_nx_dir_files(nx, d),
        None => Vec::new(),
    };
    write_nx_files_to_dmromfsn(nx, raw_files, snapshot_identity, backing_nx_path, out_img)
}

fn write_nx_files_to_dmromfs1(
    nx: &NxArchive,
    raw_files: Vec<(String, u32)>,
    out_img: &Path,
) -> Result<()> {
    if let Some(p) = out_img.parent() {
        fs::create_dir_all(p)?;
    }
    if raw_files.is_empty() {
        return nx_archive::write_empty_dmromfs1(out_img);
    }

    let f = File::create(out_img).with_context(|| format!("create {}", out_img.display()))?;
    let mut w = BufWriter::with_capacity(4 << 20, f);
    w.write_all(&[0u8; HEAD_SIZE])?;
    let mut pos = HEAD_SIZE as u64;
    let zeros = [0u8; ALIGN];
    let mut entries: Vec<(String, u64, u64, u8)> = Vec::with_capacity(raw_files.len());

    for (rel_path, file_idx) in raw_files {
        let pad = ((ALIGN as u64) - (pos & (ALIGN as u64 - 1))) & (ALIGN as u64 - 1);
        if pad > 0 {
            w.write_all(&zeros[..pad as usize])?;
            pos += pad;
        }
        let file_off = pos;
        let fr = &nx.files[file_idx as usize];
        let mut h = Sha256::new();
        let mut written = 0u64;
        for k in 0..(fr.ref_count as usize) {
            let bid = nx.refs[fr.first_ref as usize + k];
            let blk = nx.read_block(bid, false)?;
            h.update(&blk);
            w.write_all(&blk)?;
            written += blk.len() as u64;
        }
        let digest: [u8; 32] = h.finalize().into();
        if written != fr.size || digest != fr.sha256 {
            return nx_err("file_hash", format!("file '{rel_path}' SHA-256 mismatch"));
        }
        pos += written;
        entries.push((rel_path, file_off, fr.size, 0u8));
    }

    let pad = ((ALIGN as u64) - (pos & (ALIGN as u64 - 1))) & (ALIGN as u64 - 1);
    if pad > 0 {
        w.write_all(&zeros[..pad as usize])?;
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

fn write_nx_dir_to_dmromfs1(nx: &NxArchive, romfs_dir: Option<u32>, out_img: &Path) -> Result<()> {
    let Some(d) = romfs_dir else {
        if let Some(p) = out_img.parent() {
            fs::create_dir_all(p)?;
        }
        return nx_archive::write_empty_dmromfs1(out_img);
    };
    let raw_files = collect_nx_dir_files(nx, d);
    write_nx_files_to_dmromfs1(nx, raw_files, out_img)
}

fn collect_best_dlcs_for_app(
    nx: &Arc<NxArchive>,
    app: &NxApp,
    program_id: u64,
) -> BTreeMap<u32, usize> {
    let mut best_dlcs: BTreeMap<u32, usize> = BTreeMap::new();
    for si in app.first_snapshot as usize..(app.first_snapshot + app.nsnapshots) as usize {
        let s = &nx.snapshots[si];
        if s.snap_type != SNAP_DLC {
            continue;
        }
        let Some(dtid) = resolve_dlc_tid(nx, s) else {
            continue;
        };
        let Some(didx) = dlc_index_for_app(dtid, app.id, Some(program_id)) else {
            continue;
        };
        match best_dlcs.get(&didx) {
            Some(&prev_si) if nx.snapshots[prev_si].version >= s.version => {}
            _ => {
                best_dlcs.insert(didx, si);
            }
        }
    }
    best_dlcs
}

/// Detect a pre-merged Switch 2 Edition `.nx` (single program `0400...001` whose `romfs/` has
/// Program 0's `System/Version.txt` pre-merged, paired with an Upgrade Pack DLC containing
/// `System/AoCUpgradeVersion.txt`). On Switch 2 hardware, Program 1's own `content:` RomFS holds
/// only its stub files (`.nrr/*`, `System/RegionLangMask.txt`, without `System/Version.txt`), so
/// the game probes `content:/System/Version.txt` == NotFound before mounting Program 0 via
/// `MountRom("conorig", 0)` and the Upgrade Pack DLC via `MountAddOnContent("aocup", ...)`.
fn is_premerged_sw2_upgrade_pack(
    nx: &NxArchive,
    app: &NxApp,
    prog: &NxProgram,
    snap: &NxSnapshot,
    best_dlcs: &BTreeMap<u32, usize>,
) -> bool {
    if app.nprograms != 1 || (prog.id & 0xfff) == 0 || snap.kind == "native" || snap.romfs_dir == NX_NO {
        return false;
    }
    if nx.find_path(snap.romfs_dir, "System/Version.txt").is_none() {
        return false;
    }
    best_dlcs.values().any(|&si| {
        let ds = &nx.snapshots[si];
        ds.romfs_dir != NX_NO && nx.find_path(ds.romfs_dir, "System/AoCUpgradeVersion.txt").is_some()
    })
}

fn filter_sw2_program1_stub_files(raw_files: Vec<(String, u32)>) -> Vec<(String, u32)> {
    let stub: Vec<(String, u32)> = raw_files
        .iter()
        .filter(|(rel, _)| rel.starts_with(".nrr/") || rel == "System/RegionLangMask.txt")
        .cloned()
        .collect();
    if !stub.is_empty() {
        return stub;
    }
    raw_files
        .into_iter()
        .filter(|(rel, _)| rel != "System/Version.txt")
        .collect()
}

/// Collect sibling program snapshots `(switch_program_index, snap_index)` for multi-program `.nx` apps.
fn collect_sibling_program_snapshots(
    nx: &NxArchive,
    app: &NxApp,
    primary_prog: &NxProgram,
) -> BTreeMap<u32, usize> {
    let mut out = BTreeMap::new();
    if app.nprograms <= 1 {
        return out;
    }
    let slice = &nx.programs[app.first_program as usize..(app.first_program + app.nprograms) as usize];
    for p in slice {
        if p.index == primary_prog.index {
            continue;
        }
        let pidx = (p.id & 0xfff) as u32;
        let best = (p.first_snapshot as usize..(p.first_snapshot + p.nsnapshots) as usize)
            .filter(|&si| {
                let s = &nx.snapshots[si];
                s.snap_type != SNAP_DLC && s.kind != "native" && s.romfs_dir != NX_NO
            })
            .max_by_key(|&si| nx.snapshots[si].version);
        if let Some(si) = best {
            out.insert(pidx, si);
        }
    }
    out
}

/// Extract an `.nx` archive snapshot (plus its DLCs) into `work_dir` without requiring `prod.keys`.
#[allow(clippy::too_many_arguments)]
pub fn extract_nx_to_cartridge(
    nx_path: &Path,
    want_title_id: Option<&str>,
    want_version: Option<u32>,
    work_dir: &Path,
    out_romfs_img: &Path,
    out_aoc_dir: &Path,
    storage_mode: &str,
    romfs_backing_nx_path: &str,
    aoc_backing_nx_path: &str,
) -> Result<ExtractedNxCartridge> {
    let nx = Arc::new(NxArchive::open(nx_path)?);
    let (app_idx, snap_idx, avail_versions) =
        select_app_and_snapshot(&nx, want_title_id, want_version)?;
    let app = &nx.apps[app_idx];
    let snap = &nx.snapshots[snap_idx];
    let prog = nx.primary_program_of(app).unwrap();
    let program_id = prog.id;
    let title_id = format!("{program_id:016X}");
    let is_switch2_hint = app.platform == 2;
    let use_virtual = storage_mode == "nx_virtual";

    let media_meta = nx.resolve_snapshot_meta(snap_idx)?;
    let media_nacp = media_meta.nacp.as_deref().map(parse_control_nacp);
    let best_dlcs = collect_best_dlcs_for_app(&nx, app, program_id);
    let premerged_sw2_upgrade = is_premerged_sw2_upgrade_pack(&nx, app, prog, snap, &best_dlcs);
    let sibling_progs = collect_sibling_program_snapshots(&nx, app, prog);
    let out_romfs_programs_dir = work_dir.join("romfs_programs");
    let mut wrote_sibling_romfs = false;

    let (exefs_dir, modules, storage_mode_used, mut name, mut version, mut icon_jpg) =
        if snap.kind == "native" {
            if use_virtual {
                eprintln!(
                    "[nx] native DNCA snapshot v{} for {title_id} extracted as romfs_img (DMROMFS1); DMROMFSN requires tree snapshots",
                    snap.version
                );
            }
            let nca_storages = collect_native_nca_storages(&nx, snap);
            let ext = extract_plain_dnca_snapshot(
                &nca_storages,
                Some(program_id),
                work_dir,
                out_romfs_img,
            )?;
            (
                ext.exefs_dir,
                ext.modules,
                ext.storage_mode_used,
                ext.name,
                ext.version,
                ext.icon_jpg,
            )
        } else {
            // Tree snapshot
            if snap.exefs_dir == NX_NO {
                return nx_err("select", format!("snapshot v{} has no exefs/ directory", snap.version));
            }
            let exefs_dir = work_dir.join("exefs");
            fs::create_dir_all(&exefs_dir)?;
            let mut extracted_mods = Vec::new();
            for ent in nx.children(snap.exefs_dir) {
                if ent.is_dir || ent.name.starts_with(b".") {
                    continue;
                }
                let fname = String::from_utf8_lossy(&ent.name).into_owned();
                if fname.is_empty() || fname.contains('/') || fname.contains("..") {
                    continue;
                }
                let data = nx.read_file(ent.target, false)?;
                fs::write(exefs_dir.join(&fname), &data)?;
                if data.len() >= 4 && &data[0..4] == b"NSO0" {
                    extracted_mods.push(fname);
                }
            }
            let modules = canonicalize_nso_modules(&extracted_mods);
            let romfs_opt = if snap.romfs_dir != NX_NO {
                Some(snap.romfs_dir)
            } else {
                None
            };
            let mode_used = if premerged_sw2_upgrade {
                let full_files = collect_nx_dir_files(&nx, snap.romfs_dir);
                let stub_files = filter_sw2_program1_stub_files(full_files.clone());
                fs::create_dir_all(&out_romfs_programs_dir)?;
                let prog0_img = out_romfs_programs_dir.join("0.img");
                if use_virtual {
                    write_nx_files_to_dmromfsn(
                        &nx,
                        full_files,
                        snap.identity,
                        aoc_backing_nx_path,
                        &prog0_img,
                    )?;
                    write_nx_files_to_dmromfsn(
                        &nx,
                        stub_files,
                        snap.identity,
                        romfs_backing_nx_path,
                        out_romfs_img,
                    )?;
                    wrote_sibling_romfs = true;
                    "nx_virtual".to_string()
                } else {
                    write_nx_files_to_dmromfs1(&nx, full_files, &prog0_img)?;
                    write_nx_files_to_dmromfs1(&nx, stub_files, out_romfs_img)?;
                    wrote_sibling_romfs = true;
                    "romfs_img".to_string()
                }
            } else if use_virtual {
                write_nx_dir_to_dmromfsn(
                    &nx,
                    romfs_opt,
                    snap.identity,
                    romfs_backing_nx_path,
                    out_romfs_img,
                )?;
                "nx_virtual".to_string()
            } else {
                write_nx_dir_to_dmromfs1(&nx, romfs_opt, out_romfs_img)?;
                "romfs_img".to_string()
            };
            (
                exefs_dir,
                modules,
                mode_used,
                String::new(),
                String::new(),
                None,
            )
        };

    // Extract sibling program RomFS images (e.g. Program 0 -> romfs_programs/0.img)
    if !sibling_progs.is_empty() {
        fs::create_dir_all(&out_romfs_programs_dir)?;
        for (pidx, si) in sibling_progs {
            let ss = &nx.snapshots[si];
            let sib_img = out_romfs_programs_dir.join(format!("{pidx}.img"));
            if use_virtual {
                write_nx_dir_to_dmromfsn(
                    &nx,
                    Some(ss.romfs_dir),
                    ss.identity,
                    aoc_backing_nx_path,
                    &sib_img,
                )?;
            } else {
                write_nx_dir_to_dmromfs1(&nx, Some(ss.romfs_dir), &sib_img)?;
            }
            wrote_sibling_romfs = true;
        }
    }

    // Merge metadata fallbacks from Media NACP / Media title / nx18 embedded title / snapshot display_version
    if !is_clean_display_name(&name) || name.eq_ignore_ascii_case(&title_id) {
        name = media_nacp
            .as_ref()
            .map(|c| c.title.clone())
            .filter(|s| is_clean_display_name(s) && !s.trim().eq_ignore_ascii_case(&title_id))
            .or_else(|| {
                media_meta
                    .title
                    .clone()
                    .filter(|s| is_clean_display_name(s) && !s.trim().eq_ignore_ascii_case(&title_id))
            })
            .or_else(|| nx.read_embedded_nx18_title(&title_id).filter(|s| is_clean_display_name(s)))
            .unwrap_or_else(|| title_id.clone());
    }
    if version.is_empty() {
        version = snap
            .display_version
            .clone()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| media_nacp.as_ref().map(|c| c.version.clone()))
            .unwrap_or_else(|| {
                if snap.version == 0 {
                    "1.0.0".to_string()
                } else {
                    format!("v{}", snap.version)
                }
            });
    }
    if icon_jpg.is_none() {
        icon_jpg = media_meta.icon;
    }

    // Extract bundled DLCs -> out_aoc_dir/<index>.img (pick newest version per DLC addon_title_id)
    let mut dlc_count = 0usize;
    if !best_dlcs.is_empty() {
        fs::create_dir_all(out_aoc_dir)?;
        for (didx, si) in best_dlcs {
            let ds = &nx.snapshots[si];
            let aoc_img = out_aoc_dir.join(format!("{didx}.img"));
            if ds.kind == "native" {
                if use_virtual {
                    eprintln!(
                        "[nx] native DNCA DLC index {didx} for {title_id} extracted as DMROMFS1 (romfs_img)"
                    );
                }
                let ncas = collect_native_nca_storages(&nx, ds);
                extract_plain_dnca_dlc(&ncas, &aoc_img)?;
            } else {
                let d_romfs = if ds.romfs_dir != NX_NO {
                    Some(ds.romfs_dir)
                } else {
                    None
                };
                if use_virtual {
                    write_nx_dir_to_dmromfsn(
                        &nx,
                        d_romfs,
                        ds.identity,
                        aoc_backing_nx_path,
                        &aoc_img,
                    )?;
                } else {
                    write_nx_dir_to_dmromfs1(&nx, d_romfs, &aoc_img)?;
                }
            }
            dlc_count += 1;
        }
    }

    // If the cart embeds a pure-descriptor PSO prewarm seed, validate & merge it into work_dir/pso_user.tsv
    let _ = merge_pso_seed_from_nx_into_dir(&nx, work_dir)?;

    Ok(ExtractedNxCartridge {
        title_id,
        program_id,
        name,
        version,
        is_switch2_hint,
        exefs_dir,
        modules,
        romfs_img_path: out_romfs_img.to_path_buf(),
        romfs_programs_dir: if wrote_sibling_romfs {
            Some(out_romfs_programs_dir)
        } else {
            None
        },
        storage_mode_used,
        icon_jpg,
        nx_active_version: snap.version,
        nx_available_versions: avail_versions,
        dlc_count,
    })
}

fn canonicalize_best_effort_nx(path: &Path) -> PathBuf {
    if let Ok(c) = fs::canonicalize(path) {
        return c;
    }
    let mut tail = Vec::new();
    let mut cur = path;
    loop {
        if let Ok(c) = fs::canonicalize(cur) {
            let mut out = c;
            for seg in tail.into_iter().rev() {
                out.push(seg);
            }
            return out;
        }
        match cur.file_name() {
            Some(name) => {
                tail.push(name.to_os_string());
                match cur.parent() {
                    Some(p) if p != cur => cur = p,
                    _ => break,
                }
            }
            None => break,
        }
    }
    path.to_path_buf()
}

pub fn compute_backing_relpath(from_dir: &Path, target_file: &Path) -> String {
    use std::path::Component;
    let from = canonicalize_best_effort_nx(from_dir);
    let target = canonicalize_best_effort_nx(target_file);
    let f_comps: Vec<Component<'_>> = from.components().collect();
    let t_comps: Vec<Component<'_>> = target.components().collect();

    let mut common = 0usize;
    while common < f_comps.len() && common < t_comps.len() && f_comps[common] == t_comps[common] {
        common += 1;
    }
    let up = f_comps.len().saturating_sub(common);
    if common >= 2 && up <= 4 {
        let mut rel = PathBuf::new();
        for _ in 0..up {
            rel.push("..");
        }
        for c in &t_comps[common..] {
            rel.push(c.as_os_str());
        }
        let s = rel.to_string_lossy().into_owned();
        if !s.is_empty() && s.len() <= 383 {
            return s;
        }
    }
    target.to_string_lossy().into_owned()
}

/// Regenerates `DMROMFSN` v4 virtual mount stubs (`romfs.img` and `aoc/<idx>.img`) inside `game_dir`
/// pinned to `nx_path`'s current `generation` and `data_end` in `<10 ms`, without touching the
/// framework binary, shaders, or saves.
///
/// Used after in-place `enrich_nx_archive` (which increments `generation`) and when staging a
/// standalone `.ipa` with a bundle-relative `cartridge.nx` (`romfs_rel_override = Some("cartridge.nx")`,
/// `aoc_rel_override = Some("../cartridge.nx")`).
pub fn refresh_nx_virtual_mounts(
    nx_path: &Path,
    game_dir: &Path,
    nx_title_id: Option<&str>,
    nx_version: Option<u32>,
    romfs_rel_override: Option<&str>,
    aoc_rel_override: Option<&str>,
) -> Result<usize> {
    let nx = Arc::new(NxArchive::open(nx_path)?);
    let (app_idx, snap_idx, _) = select_app_and_snapshot(&nx, nx_title_id, nx_version)?;
    let app = &nx.apps[app_idx];
    let snap = &nx.snapshots[snap_idx];
    let prog = nx.primary_program_of(app).unwrap();
    let program_id = prog.id;

    fs::create_dir_all(game_dir)?;
    let romfs_rel = romfs_rel_override
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| compute_backing_relpath(game_dir, nx_path));
    let aoc_dir = game_dir.join("aoc");
    let aoc_rel = aoc_rel_override
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| compute_backing_relpath(&aoc_dir, nx_path));

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);

    let best_dlcs = collect_best_dlcs_for_app(&nx, app, program_id);
    let premerged_sw2_upgrade = is_premerged_sw2_upgrade_pack(&nx, app, prog, snap, &best_dlcs);
    let sibling_progs = collect_sibling_program_snapshots(&nx, app, prog);
    let progs_dir = game_dir.join("romfs_programs");
    let progs_rel = aoc_rel_override
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| compute_backing_relpath(&progs_dir, nx_path));

    let mut refreshed = 0usize;
    if snap.kind != "native" {
        let stage_romfs = game_dir.join(format!(".romfs.img.refresh.{}.{nanos}", std::process::id()));
        let final_romfs = game_dir.join("romfs.img");
        if premerged_sw2_upgrade {
            let full_files = collect_nx_dir_files(&nx, snap.romfs_dir);
            let stub_files = filter_sw2_program1_stub_files(full_files.clone());
            fs::create_dir_all(&progs_dir)?;
            let stage_p0 = progs_dir.join(format!(".0.img.refresh.{}.{nanos}", std::process::id()));
            let final_p0 = progs_dir.join("0.img");
            write_nx_files_to_dmromfsn(&nx, full_files, snap.identity, &progs_rel, &stage_p0)?;
            fs::rename(&stage_p0, &final_p0).with_context(|| {
                format!(
                    "commit refreshed sibling romfs {} -> {}",
                    stage_p0.display(),
                    final_p0.display()
                )
            })?;
            refreshed += 1;
            write_nx_files_to_dmromfsn(&nx, stub_files, snap.identity, &romfs_rel, &stage_romfs)?;
        } else {
            let romfs_opt = if snap.romfs_dir != NX_NO {
                Some(snap.romfs_dir)
            } else {
                None
            };
            write_nx_dir_to_dmromfsn(&nx, romfs_opt, snap.identity, &romfs_rel, &stage_romfs)?;
        }
        fs::rename(&stage_romfs, &final_romfs).with_context(|| {
            format!(
                "commit refreshed romfs {} -> {}",
                stage_romfs.display(),
                final_romfs.display()
            )
        })?;
        refreshed += 1;
    }

    if !sibling_progs.is_empty() {
        fs::create_dir_all(&progs_dir)?;
        for (pidx, si) in sibling_progs {
            let ss = &nx.snapshots[si];
            let stage_sib = progs_dir.join(format!(".{pidx}.img.refresh.{}.{nanos}", std::process::id()));
            let final_sib = progs_dir.join(format!("{pidx}.img"));
            write_nx_dir_to_dmromfsn(&nx, Some(ss.romfs_dir), ss.identity, &progs_rel, &stage_sib)?;
            fs::rename(&stage_sib, &final_sib).with_context(|| {
                format!(
                    "commit refreshed sibling romfs {} -> {}",
                    stage_sib.display(),
                    final_sib.display()
                )
            })?;
            refreshed += 1;
        }
    }

    if !best_dlcs.is_empty() {
        fs::create_dir_all(&aoc_dir)?;
        for (didx, si) in best_dlcs {
            let ds = &nx.snapshots[si];
            if ds.kind == "native" {
                continue;
            }
            let d_romfs = if ds.romfs_dir != NX_NO {
                Some(ds.romfs_dir)
            } else {
                None
            };
            let stage_aoc =
                aoc_dir.join(format!(".{didx}.img.refresh.{}.{nanos}", std::process::id()));
            let final_aoc = aoc_dir.join(format!("{didx}.img"));
            write_nx_dir_to_dmromfsn(&nx, d_romfs, ds.identity, &aoc_rel, &stage_aoc)?;
            fs::rename(&stage_aoc, &final_aoc).with_context(|| {
                format!(
                    "commit refreshed aoc {} -> {}",
                    stage_aoc.display(),
                    final_aoc.display()
                )
            })?;
            refreshed += 1;
        }
    }

    Ok(refreshed)
}

// ---------- Converter: Switch .nsp / .xci / .nsz -> NXFormat 0.2 (.nx) ----------

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Deserialize)]
pub struct ConvertToNxSpec {
    pub base_path: String,
    #[serde(default)]
    pub update_path: Option<String>,
    #[serde(default)]
    pub update_paths: Vec<String>,
    #[serde(default)]
    pub dlc_paths: Vec<String>,
    #[serde(default)]
    pub include_versions: Option<Vec<u32>>,
    #[serde(default)]
    pub include_dlc_ids: Option<Vec<String>>,
    #[serde(default)]
    pub title_id: Option<String>,
    #[serde(default)]
    pub program_index: Option<u32>,
    #[serde(default)]
    pub prod_keys_path: String,
    #[serde(default = "default_true")]
    pub compress_zstd: bool,
    pub out_nx_path: String,
    #[serde(default)]
    pub out_result_json: String,
    #[serde(default)]
    pub extra_tree_dir: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct EnrichNxSpec {
    pub nx_path: String,
    #[serde(default)]
    pub extra_tree_dir: Option<String>,
    #[serde(default)]
    pub pso_seed_tsv_path: Option<String>,
    #[serde(default)]
    pub add_update_paths: Vec<String>,
    #[serde(default)]
    pub add_dlc_paths: Vec<String>,
    #[serde(default)]
    pub prod_keys_path: Option<String>,
    #[serde(default = "default_true")]
    pub compress_zstd: bool,
    #[serde(default)]
    pub out_result_json: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnrichNxResult {
    pub nx_path: String,
    pub generation: u64,
    pub archive_size: u64,
    pub added_blocks: u64,
    pub dedup_saved_bytes: u64,
    pub extra_file_count: usize,
    pub snapshot_count: usize,
    pub version_count: usize,
    pub dlc_count: usize,
    pub zstd_compressed: bool,
    #[serde(default)]
    pub pso_seed_rows: usize,
    #[serde(default)]
    pub pso_added_rows: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConvertToNxResult {
    pub title_id: String,
    pub name: String,
    pub out_nx_path: String,
    pub archive_size: u64,
    #[serde(default)]
    pub logical_total_bytes: u64,
    pub version_count: usize,
    pub dlc_count: usize,
    pub unique_blocks: u64,
    pub dedup_saved_bytes: u64,
    pub zstd_compressed: bool,
}

#[derive(Clone, Debug, Default)]
pub struct NxProgressTick {
    pub step: String,
    pub frac: f64,
    pub done_bytes: Option<u64>,
    pub total_bytes: Option<u64>,
    pub rate_bps: Option<u64>,
    pub eta_secs: Option<f64>,
    pub elapsed_secs: f64,
    pub unique_blocks: u64,
    pub dedup_saved_bytes: u64,
    pub note: Option<String>,
}

pub fn format_human_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = 1024.0 * 1024.0;
    const GB: f64 = 1024.0 * 1024.0 * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.2} GB", b / GB)
    } else if b >= MB {
        format!("{:.1} MB", b / MB)
    } else if b >= KB {
        format!("{:.0} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}

fn format_u64_commas(v: u64) -> String {
    let s = v.to_string();
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len() + s.len() / 3);
    for (i, &ch) in bytes.iter().enumerate() {
        if i > 0 && (bytes.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(ch as char);
    }
    out
}

impl NxProgressTick {
    pub fn simple(step: impl Into<String>, frac: f64, started_at: Instant) -> Self {
        Self {
            step: step.into(),
            frac: frac.clamp(0.0, 1.0),
            elapsed_secs: started_at.elapsed().as_secs_f64(),
            ..Self::default()
        }
    }

    pub fn summary_step(&self) -> String {
        let mut parts: Vec<String> = vec![self.step.clone()];
        if let (Some(done), Some(total)) = (self.done_bytes, self.total_bytes) {
            if total > 0 {
                parts.push(format!(
                    "{} / {}",
                    format_human_bytes(done),
                    format_human_bytes(total)
                ));
            }
        }
        if let Some(rate) = self.rate_bps {
            if rate >= (1 << 20) {
                parts.push(format!("{:.0} MB/s", rate as f64 / (1024.0 * 1024.0)));
            } else if rate >= (1 << 10) {
                parts.push(format!("{:.0} KB/s", rate as f64 / 1024.0));
            }
        }
        if self.unique_blocks > 0 {
            parts.push(format!("{} blks", format_u64_commas(self.unique_blocks)));
        }
        if self.dedup_saved_bytes >= (16 << 20) {
            parts.push(format!("saved {}", format_human_bytes(self.dedup_saved_bytes)));
        }
        parts.join(" · ")
    }
}

fn copy_file_with_progress<P>(
    src: &Path,
    dst: &Path,
    label: &str,
    frac_start: f64,
    frac_end: f64,
    job_started: Instant,
    on_tick: &mut P,
) -> Result<u64>
where
    P: FnMut(&NxProgressTick),
{
    use std::io::Read;
    let total = fs::metadata(src)
        .with_context(|| format!("metadata {}", src.display()))?
        .len();
    let mut reader = File::open(src).with_context(|| format!("open {}", src.display()))?;
    let mut writer = File::create(dst).with_context(|| format!("create {}", dst.display()))?;
    let mut buf = vec![0u8; 4 << 20];
    let mut done = 0u64;
    let copy_started = Instant::now();
    let mut last_emit = Instant::now();
    let emit_now = |done: u64, on_tick: &mut P| {
        let sub = if total > 0 {
            (done as f64 / total as f64).clamp(0.0, 1.0)
        } else {
            1.0
        };
        let elapsed = copy_started.elapsed().as_secs_f64();
        let rate_bps = if elapsed >= 0.05 && done > 0 {
            Some((done as f64 / elapsed) as u64)
        } else {
            None
        };
        let eta_secs = rate_bps.and_then(|r| {
            if r > 0 && total > done {
                Some((total - done) as f64 / r as f64)
            } else {
                None
            }
        });
        let tick = NxProgressTick {
            step: label.to_string(),
            frac: frac_start + (frac_end - frac_start) * sub,
            done_bytes: Some(done),
            total_bytes: Some(total),
            rate_bps,
            eta_secs,
            elapsed_secs: job_started.elapsed().as_secs_f64(),
            unique_blocks: 0,
            dedup_saved_bytes: 0,
            note: src
                .file_name()
                .and_then(|s| s.to_str())
                .map(|s| s.to_string()),
        };
        on_tick(&tick);
    };
    emit_now(0, on_tick);
    loop {
        let n = reader
            .read(&mut buf)
            .with_context(|| format!("read {}", src.display()))?;
        if n == 0 {
            break;
        }
        writer
            .write_all(&buf[..n])
            .with_context(|| format!("write {}", dst.display()))?;
        done += n as u64;
        if last_emit.elapsed() >= Duration::from_millis(200) {
            last_emit = Instant::now();
            emit_now(done, on_tick);
        }
    }
    writer.flush()?;
    emit_now(done, on_tick);
    Ok(done)
}

enum InputSource {
    Memory(Vec<u8>),
    StorageRange {
        storage: Arc<dyn ReadAt>,
        offset: u64,
        size: u64,
    },
    HostFile {
        path: PathBuf,
        size: u64,
    },
    NupFile {
        nup: Arc<crate::nup_dump::NupReader>,
        file_idx: usize,
    },
    ExistingRefs {
        size: u64,
        chunk_log2: u8,
        sha256: [u8; 32],
        block_ids: Vec<u32>,
    },
}

fn collect_extra_tree_files(root: &Path) -> Result<BTreeMap<String, InputSource>> {
    let mut out = BTreeMap::new();
    if !root.is_dir() {
        return Ok(out);
    }
    fn walk(base: &Path, cur: &Path, out: &mut BTreeMap<String, InputSource>) -> Result<()> {
        let mut entries: Vec<_> = fs::read_dir(cur)
            .with_context(|| format!("read_dir {}", cur.display()))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        entries.sort_by_key(|e| e.file_name());
        for ent in entries {
            let fname_os = ent.file_name();
            let Some(fname) = fname_os.to_str() else {
                bail!("non-UTF8 file name under extra_tree_dir: {:?}", fname_os);
            };
            if fname == ".DS_Store" || fname.starts_with("._") {
                continue;
            }
            if fname.is_empty()
                || fname == "."
                || fname == ".."
                || fname.contains('/')
                || fname.contains('\\')
                || fname.contains('\0')
            {
                bail!("unsafe file name '{fname}' under extra_tree_dir");
            }
            let path = ent.path();
            let ft = ent.file_type()?;
            if ft.is_dir() {
                walk(base, &path, out)?;
            } else if ft.is_file() {
                let rel = path
                    .strip_prefix(base)
                    .with_context(|| format!("strip_prefix {}", path.display()))?
                    .components()
                    .map(|c| {
                        c.as_os_str()
                            .to_str()
                            .ok_or_else(|| anyhow!("non-UTF8 path segment"))
                    })
                    .collect::<Result<Vec<_>>>()?
                    .join("/");
                let size = fs::metadata(&path)?.len();
                out.insert(rel, InputSource::HostFile { path, size });
            }
        }
        Ok(())
    }
    walk(root, root, &mut out)?;
    Ok(out)
}

fn build_nxex_payload(extra_root: u32) -> Vec<u8> {
    let mut b = Vec::with_capacity(16);
    b.extend_from_slice(b"NXEX");
    b.extend_from_slice(&1u16.to_le_bytes());
    b.extend_from_slice(&16u16.to_le_bytes());
    b.extend_from_slice(&extra_root.to_le_bytes());
    b.extend_from_slice(&0u32.to_le_bytes());
    b
}

struct TreeProgressState<'a> {
    label: &'a str,
    frac_start: f64,
    frac_end: f64,
    job_started: Instant,
    tree_started: Instant,
    last_emit: Instant,
    done_bytes: u64,
    total_bytes: u64,
    done_files: usize,
    total_files: usize,
    current_file: String,
}

impl TreeProgressState<'_> {
    fn advance<P: FnMut(&NxProgressTick)>(
        &mut self,
        delta_bytes: u64,
        blocks: u64,
        dedup_saved: u64,
        on_tick: &mut P,
        force: bool,
    ) {
        self.done_bytes = self.done_bytes.saturating_add(delta_bytes);
        if self.total_bytes > 0 && self.done_bytes > self.total_bytes {
            self.done_bytes = self.total_bytes;
        }
        self.emit(blocks, dedup_saved, on_tick, force);
    }

    fn emit<P: FnMut(&NxProgressTick)>(
        &mut self,
        blocks: u64,
        dedup_saved: u64,
        on_tick: &mut P,
        force: bool,
    ) {
        if self.label.is_empty() {
            return;
        }
        if !force && self.last_emit.elapsed() < Duration::from_millis(200) {
            return;
        }
        self.last_emit = Instant::now();
        let sub = if self.total_bytes > 0 {
            (self.done_bytes as f64 / self.total_bytes as f64).clamp(0.0, 1.0)
        } else if self.total_files > 0 {
            (self.done_files as f64 / self.total_files as f64).clamp(0.0, 1.0)
        } else {
            1.0
        };
        let elapsed = self.tree_started.elapsed().as_secs_f64();
        let rate_bps = if elapsed >= 0.05 && self.done_bytes > 0 {
            Some((self.done_bytes as f64 / elapsed) as u64)
        } else {
            None
        };
        let eta_secs = rate_bps.and_then(|r| {
            if r > 0 && self.total_bytes > self.done_bytes {
                Some((self.total_bytes - self.done_bytes) as f64 / r as f64)
            } else {
                None
            }
        });
        let tick = NxProgressTick {
            step: self.label.to_string(),
            frac: (self.frac_start + (self.frac_end - self.frac_start) * sub).clamp(0.0, 1.0),
            done_bytes: (self.total_bytes > 0).then_some(self.done_bytes),
            total_bytes: (self.total_bytes > 0).then_some(self.total_bytes),
            rate_bps,
            eta_secs,
            elapsed_secs: self.job_started.elapsed().as_secs_f64(),
            unique_blocks: blocks,
            dedup_saved_bytes: dedup_saved,
            note: (!self.current_file.is_empty()).then(|| self.current_file.clone()),
        };
        on_tick(&tick);
    }
}

struct NxWriterManifest {
    chunk_log2: u8,
    compress_zstd: bool,
    seal: Nx18Seal,
    seal_scratch: Vec<u8>,
    writer: BufWriter<File>,
    data_pos: u64,
    blocks: Vec<NxBlockEntry>,
    integrity: Vec<u32>,
    dedup: HashMap<([u8; 32], u32), u32>,
    dedup_saved_bytes: u64,
    zstd_used: bool,
    #[cfg(all(has_zstd, not(target_os = "ios")))]
    cctx: Option<crate::ffi::ZstdCCtx>,
    dirs: Vec<Vec<(Vec<u8>, bool, u32)>>,
    files: Vec<NxFileRecord>,
    refs: Vec<u32>,
}

impl NxWriterManifest {
    fn create(out_path: &Path, chunk_log2: u8, compress_zstd: bool) -> Result<Self> {
        if let Some(p) = out_path.parent() {
            fs::create_dir_all(p)?;
        }
        let seal = Nx18Seal::generate()?;
        let f = File::create(out_path)
            .with_context(|| format!("create {}", out_path.display()))?;
        let mut writer = BufWriter::with_capacity(4 << 20, f);
        writer.write_all(&vec![0u8; NX_DATA_START as usize])?;
        #[cfg(all(has_zstd, not(target_os = "ios")))]
        let cctx = if compress_zstd {
            Some(crate::ffi::ZstdCCtx::new()?)
        } else {
            None
        };
        Ok(Self {
            chunk_log2,
            compress_zstd,
            seal,
            seal_scratch: Vec::new(),
            writer,
            data_pos: NX_DATA_START,
            blocks: Vec::new(),
            integrity: Vec::new(),
            dedup: HashMap::new(),
            dedup_saved_bytes: 0,
            zstd_used: false,
            #[cfg(all(has_zstd, not(target_os = "ios")))]
            cctx,
            dirs: Vec::new(),
            files: Vec::new(),
            refs: Vec::new(),
        })
    }

    fn write_payload(&mut self, bytes: &[u8]) -> Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        const CHUNK: usize = 4 << 20;
        let mut off = 0usize;
        while off < bytes.len() {
            let take = (bytes.len() - off).min(CHUNK);
            self.seal_scratch.clear();
            self.seal_scratch.extend_from_slice(&bytes[off..off + take]);
            self.seal.apply_at(self.data_pos, &mut self.seal_scratch)?;
            self.writer.write_all(&self.seal_scratch)?;
            self.data_pos += take as u64;
            off += take;
        }
        Ok(())
    }

    fn write_pad16(&mut self) -> Result<()> {
        let rem = (self.data_pos & 15) as usize;
        if rem != 0 {
            let pad = 16 - rem;
            self.write_payload(&[0u8; 16][..pad])?;
        }
        Ok(())
    }

    fn push_chunk(&mut self, chunk: &[u8]) -> Result<u32> {
        let key = (sha256_bytes(chunk), chunk.len() as u32);
        if let Some(&existing_bid) = self.dedup.get(&key) {
            self.dedup_saved_bytes += chunk.len() as u64;
            return Ok(existing_bid);
        }

        let first_check = self.integrity.len() as u32;
        for slice in chunk.chunks(NX_CHECK_SIZE) {
            self.integrity.push(crc32c(slice));
        }

        #[allow(unused_mut)]
        let mut stored_buf: Option<Vec<u8>> = None;
        #[allow(unused_mut)]
        let mut codec = 0u8;

        #[cfg(all(has_zstd, not(target_os = "ios")))]
        if self.compress_zstd {
            if let Some(ref mut cctx) = self.cctx {
                if let Ok(z) = cctx.compress(chunk, 3) {
                    if z.len() < chunk.len() && z.len() >= 6 && &z[0..4] == b"\x28\xB5\x2F\xFD" {
                        let win_ok = if (z[4] & 0x20) != 0 {
                            true
                        } else {
                            let exp = (z[5] >> 3) as u32;
                            let mant = (z[5] & 7) as u64;
                            10 + exp < 63 && {
                                let base = 1u64 << (10 + exp);
                                base + (base >> 3) * mant <= MIB
                            }
                        };
                        if win_ok
                            && crate::ffi::zstd_find_frame_compressed_size(&z).ok() == Some(z.len())
                            && crate::ffi::zstd_frame_content_size(&z).ok() == Some(chunk.len() as u64)
                        {
                            stored_buf = Some(z);
                            codec = 1;
                            self.zstd_used = true;
                        }
                    }
                }
            }
        }
        #[cfg(not(all(has_zstd, not(target_os = "ios"))))]
        let _ = self.compress_zstd;

        self.write_pad16()?;
        let data_off = self.data_pos;
        let stored_len = stored_buf.as_deref().unwrap_or(chunk).len();
        self.write_payload(stored_buf.as_deref().unwrap_or(chunk))?;

        let bid = self.blocks.len() as u32;
        self.blocks.push(NxBlockEntry {
            data_off,
            stored_size: stored_len as u32,
            logical_size: chunk.len() as u32,
            codec,
            flags: 0,
            r0: 0,
            first_check,
        });
        self.dedup.insert(key, bid);
        Ok(bid)
    }

    fn push_chunks_batch(&mut self, chunks: &[&[u8]]) -> Result<Vec<u32>> {
        if chunks.is_empty() {
            return Ok(Vec::new());
        }
        if chunks.len() == 1 {
            return Ok(vec![self.push_chunk(chunks[0])?]);
        }

        #[cfg(all(has_zstd, not(target_os = "ios")))]
        let compress_zstd = self.compress_zstd;
        let dedup_ref = &self.dedup;
        let threads = crate::par::default_threads();

        type BatchItem = (([u8; 32], u32), Option<(Vec<u32>, Option<Vec<u8>>)>);
        let prepared: Vec<BatchItem> = crate::par::par_try_map(chunks, threads, |_, &chunk| -> Result<BatchItem> {
            let key = (sha256_bytes(chunk), chunk.len() as u32);
            if dedup_ref.contains_key(&key) {
                return Ok((key, None));
            }
            let mut crcs = Vec::with_capacity(chunk.len().div_ceil(NX_CHECK_SIZE));
            for slice in chunk.chunks(NX_CHECK_SIZE) {
                crcs.push(crc32c(slice));
            }
            #[allow(unused_mut)]
            let mut stored_buf: Option<Vec<u8>> = None;
            #[cfg(all(has_zstd, not(target_os = "ios")))]
            if compress_zstd {
                static NX_CCTX_POOL: std::sync::OnceLock<std::sync::Mutex<Vec<crate::ffi::ZstdCCtx>>> =
                    std::sync::OnceLock::new();
                const MAX_POOLED_CCTX: usize = 16;
                let pool = NX_CCTX_POOL.get_or_init(|| std::sync::Mutex::new(Vec::new()));
                struct CctxGuard<'a> {
                    pool: &'a std::sync::Mutex<Vec<crate::ffi::ZstdCCtx>>,
                    cctx: Option<crate::ffi::ZstdCCtx>,
                }
                impl Drop for CctxGuard<'_> {
                    fn drop(&mut self) {
                        if let Some(c) = self.cctx.take() {
                            if let Ok(mut g) = self.pool.lock() {
                                if g.len() < MAX_POOLED_CCTX {
                                    g.push(c);
                                }
                            }
                        }
                    }
                }
                let reused = pool.lock().ok().and_then(|mut g| g.pop());
                let mut cctx_guard = CctxGuard {
                    pool,
                    cctx: reused.or_else(|| crate::ffi::ZstdCCtx::new().ok()),
                };
                let comp_opt: Option<Vec<u8>> = (|| {
                    let cctx = cctx_guard.cctx.as_mut()?;
                    let z = cctx.compress(chunk, 3).ok()?;
                    if z.len() < chunk.len() && z.len() >= 6 && &z[0..4] == b"\x28\xB5\x2F\xFD" {
                        let win_ok = if (z[4] & 0x20) != 0 {
                            true
                        } else {
                            let exp = (z[5] >> 3) as u32;
                            let mant = (z[5] & 7) as u64;
                            10 + exp < 63 && {
                                let base = 1u64 << (10 + exp);
                                base + (base >> 3) * mant <= MIB
                            }
                        };
                        if win_ok
                            && crate::ffi::zstd_find_frame_compressed_size(&z).ok() == Some(z.len())
                            && crate::ffi::zstd_frame_content_size(&z).ok() == Some(chunk.len() as u64)
                        {
                            return Some(z);
                        }
                    }
                    None
                })();
                stored_buf = comp_opt;
            }
            Ok((key, Some((crcs, stored_buf))))
        })?;

        let mut out_bids = Vec::with_capacity(chunks.len());
        for (&chunk, (key, work_opt)) in chunks.iter().zip(prepared.into_iter()) {
            // Re-check self.dedup sequentially to catch both pre-existing and intra-batch duplicates.
            if let Some(&existing_bid) = self.dedup.get(&key) {
                self.dedup_saved_bytes += chunk.len() as u64;
                out_bids.push(existing_bid);
                continue;
            }
            let (crcs, stored_buf) = work_opt.ok_or_else(|| {
                anyhow!("internal error: missing prepared chunk payload for non-dedup key")
            })?;
            let first_check = self.integrity.len() as u32;
            self.integrity.extend_from_slice(&crcs);
            let codec = if stored_buf.is_some() {
                self.zstd_used = true;
                1u8
            } else {
                0u8
            };
            self.write_pad16()?;
            let data_off = self.data_pos;
            let payload = stored_buf.as_deref().unwrap_or(chunk);
            let stored_len = payload.len();
            self.write_payload(payload)?;

            let bid = self.blocks.len() as u32;
            self.blocks.push(NxBlockEntry {
                data_off,
                stored_size: stored_len as u32,
                logical_size: chunk.len() as u32,
                codec,
                flags: 0,
                r0: 0,
                first_check,
            });
            self.dedup.insert(key, bid);
            out_bids.push(bid);
        }
        Ok(out_bids)
    }

    fn add_file(&mut self, src: InputSource) -> Result<u32> {
        self.add_file_with_progress(src, None, &mut |_| {})
    }

    fn add_file_with_progress<P>(
        &mut self,
        src: InputSource,
        mut prog: Option<&mut TreeProgressState<'_>>,
        on_tick: &mut P,
    ) -> Result<u32>
    where
        P: FnMut(&NxProgressTick),
    {
        const BATCH_CHUNKS: usize = 32;
        let chunk_sz = 1usize << self.chunk_log2;
        let first_ref = self.refs.len() as u32;
        let mut h = Sha256::new();
        let total_size: u64;

        match src {
            InputSource::Memory(bytes) => {
                total_size = bytes.len() as u64;
                h.update(&bytes);
                let batch_bytes = chunk_sz * BATCH_CHUNKS;
                for window in bytes.chunks(batch_bytes) {
                    let slices: Vec<&[u8]> = window.chunks(chunk_sz).collect();
                    let bids = self.push_chunks_batch(&slices)?;
                    self.refs.extend_from_slice(&bids);
                    if let Some(st) = prog.as_deref_mut() {
                        st.advance(
                            window.len() as u64,
                            self.blocks.len() as u64,
                            self.dedup_saved_bytes,
                            on_tick,
                            false,
                        );
                    }
                }
            }
            InputSource::StorageRange {
                storage,
                offset,
                size,
            } => {
                total_size = size;
                let batch_bytes = chunk_sz * BATCH_CHUNKS;
                let mut buf = vec![0u8; (size.min(batch_bytes as u64) as usize).max(1)];
                let mut done = 0u64;
                while done < size {
                    let take = ((size - done) as usize).min(buf.len());
                    storage.read_exact_at(offset + done, &mut buf[..take])?;
                    h.update(&buf[..take]);
                    let slices: Vec<&[u8]> = buf[..take].chunks(chunk_sz).collect();
                    let bids = self.push_chunks_batch(&slices)?;
                    self.refs.extend_from_slice(&bids);
                    done += take as u64;
                    if let Some(st) = prog.as_deref_mut() {
                        st.advance(
                            take as u64,
                            self.blocks.len() as u64,
                            self.dedup_saved_bytes,
                            on_tick,
                            false,
                        );
                    }
                }
            }
            InputSource::HostFile { path, size } => {
                use std::io::Read;
                total_size = size;
                let mut f = File::open(&path)
                    .with_context(|| format!("open {}", path.display()))?;
                let batch_bytes = chunk_sz * BATCH_CHUNKS;
                let mut buf = vec![0u8; (size.min(batch_bytes as u64) as usize).max(1)];
                let mut done = 0u64;
                while done < size {
                    let take = ((size - done) as usize).min(buf.len());
                    f.read_exact(&mut buf[..take])
                        .with_context(|| format!("read {}", path.display()))?;
                    h.update(&buf[..take]);
                    let slices: Vec<&[u8]> = buf[..take].chunks(chunk_sz).collect();
                    let bids = self.push_chunks_batch(&slices)?;
                    self.refs.extend_from_slice(&bids);
                    done += take as u64;
                    if let Some(st) = prog.as_deref_mut() {
                        st.advance(
                            take as u64,
                            self.blocks.len() as u64,
                            self.dedup_saved_bytes,
                            on_tick,
                            false,
                        );
                    }
                }
            }
            InputSource::NupFile { nup, file_idx } => {
                let mut pending_chunk = Vec::with_capacity(chunk_sz);
                let mut written_total = 0u64;
                nup.stream_file(file_idx, |data| {
                    h.update(data);
                    written_total = written_total.saturating_add(data.len() as u64);
                    let mut off = 0usize;
                    while off < data.len() {
                        if pending_chunk.is_empty() && data.len() - off >= chunk_sz {
                            let bid = self.push_chunk(&data[off..off + chunk_sz])?;
                            self.refs.push(bid);
                            off += chunk_sz;
                        } else {
                            let need = chunk_sz - pending_chunk.len();
                            let take = need.min(data.len() - off);
                            pending_chunk.extend_from_slice(&data[off..off + take]);
                            off += take;
                            if pending_chunk.len() == chunk_sz {
                                let bid = self.push_chunk(&pending_chunk)?;
                                self.refs.push(bid);
                                pending_chunk.clear();
                            }
                        }
                    }
                    if let Some(st) = prog.as_deref_mut() {
                        st.advance(
                            data.len() as u64,
                            self.blocks.len() as u64,
                            self.dedup_saved_bytes,
                            on_tick,
                            false,
                        );
                    }
                    Ok(())
                })?;
                if !pending_chunk.is_empty() {
                    let bid = self.push_chunk(&pending_chunk)?;
                    self.refs.push(bid);
                }
                total_size = written_total;
            }
            InputSource::ExistingRefs {
                size,
                chunk_log2,
                sha256,
                block_ids,
            } => {
                let fidx = self.files.len() as u32;
                let ref_count = block_ids.len() as u32;
                self.refs.extend_from_slice(&block_ids);
                self.files.push(NxFileRecord {
                    size,
                    first_ref,
                    ref_count,
                    chunk_log2,
                    sha256,
                });
                if let Some(st) = prog.as_deref_mut() {
                    st.advance(
                        size,
                        self.blocks.len() as u64,
                        self.dedup_saved_bytes,
                        on_tick,
                        false,
                    );
                }
                return Ok(fidx);
            }
        }

        let ref_count = self.refs.len() as u32 - first_ref;
        let fidx = self.files.len() as u32;
        self.files.push(NxFileRecord {
            size: total_size,
            first_ref,
            ref_count,
            chunk_log2: self.chunk_log2,
            sha256: h.finalize().into(),
        });
        Ok(fidx)
    }

    fn add_tree(&mut self, flat_files: BTreeMap<String, InputSource>) -> Result<u32> {
        let now = Instant::now();
        self.add_tree_with_progress(flat_files, "", 0.0, 0.0, now, &mut |_| {})
    }

    fn add_tree_with_progress<P>(
        &mut self,
        flat_files: BTreeMap<String, InputSource>,
        label: &str,
        frac_start: f64,
        frac_end: f64,
        job_started: Instant,
        on_tick: &mut P,
    ) -> Result<u32>
    where
        P: FnMut(&NxProgressTick),
    {
        enum Node {
            Dir(BTreeMap<Vec<u8>, Node>),
            File(InputSource),
        }

        let total_files = flat_files.len();
        let total_bytes: u64 = flat_files
            .values()
            .map(|src| match src {
                InputSource::Memory(b) => b.len() as u64,
                InputSource::StorageRange { size, .. }
                | InputSource::HostFile { size, .. }
                | InputSource::ExistingRefs { size, .. } => *size,
                InputSource::NupFile { nup, file_idx } => {
                    nup.files.get(*file_idx).map(|f| f.size).unwrap_or(0)
                }
            })
            .fold(0u64, u64::saturating_add);

        let mut root = BTreeMap::<Vec<u8>, Node>::new();
        for (rel, src) in flat_files {
            let trimmed = rel.trim_matches('/');
            if trimmed.is_empty() {
                continue;
            }
            let parts: Vec<&str> = trimmed.split('/').filter(|p| !p.is_empty()).collect();
            if parts.is_empty() {
                continue;
            }
            let mut cur = &mut root;
            for (pi, &part) in parts.iter().enumerate() {
                let key = part.as_bytes().to_vec();
                if pi + 1 == parts.len() {
                    cur.insert(key, Node::File(src));
                    break;
                } else {
                    let entry = cur
                        .entry(key)
                        .or_insert_with(|| Node::Dir(BTreeMap::new()));
                    match entry {
                        Node::Dir(sub) => cur = sub,
                        Node::File(_) => bail!("path conflict in tree at '{rel}'"),
                    }
                }
            }
        }

        let mut state = TreeProgressState {
            label,
            frac_start,
            frac_end,
            job_started,
            tree_started: Instant::now(),
            last_emit: Instant::now(),
            done_bytes: 0,
            total_bytes,
            done_files: 0,
            total_files,
            current_file: String::new(),
        };
        if !label.is_empty() {
            state.emit(self.blocks.len() as u64, self.dedup_saved_bytes, on_tick, true);
        }

        fn build_dir<P: FnMut(&NxProgressTick)>(
            w: &mut NxWriterManifest,
            map: BTreeMap<Vec<u8>, Node>,
            state: &mut TreeProgressState<'_>,
            on_tick: &mut P,
        ) -> Result<u32> {
            let d = w.dirs.len() as u32;
            w.dirs.push(Vec::new());
            let mut kids = Vec::with_capacity(map.len());
            for (name, node) in map {
                match node {
                    Node::Dir(sub) => {
                        let sub_id = build_dir(w, sub, state, on_tick)?;
                        kids.push((name, true, sub_id));
                    }
                    Node::File(src) => {
                        if !state.label.is_empty() {
                            state.current_file = String::from_utf8_lossy(&name).into_owned();
                        }
                        let fid = if state.label.is_empty() {
                            w.add_file_with_progress(src, None, on_tick)?
                        } else {
                            w.add_file_with_progress(src, Some(state), on_tick)?
                        };
                        state.done_files += 1;
                        if !state.label.is_empty() {
                            state.emit(w.blocks.len() as u64, w.dedup_saved_bytes, on_tick, false);
                        }
                        kids.push((name, false, fid));
                    }
                }
            }
            w.dirs[d as usize] = kids;
            Ok(d)
        }

        let res = build_dir(self, root, &mut state, on_tick)?;
        if !label.is_empty() {
            state.done_bytes = state.total_bytes;
            state.emit(self.blocks.len() as u64, self.dedup_saved_bytes, on_tick, true);
        }
        Ok(res)
    }

    fn identity_nodes(&self, root: u32) -> Vec<(Vec<u8>, u8, usize)> {
        let mut nodes = vec![(Vec::new(), 1u8, usize::MAX)];
        fn walk(
            dirs: &[Vec<(Vec<u8>, bool, u32)>],
            d: u32,
            pre: &[u8],
            out: &mut Vec<(Vec<u8>, u8, usize)>,
        ) {
            for (name, is_dir, target) in &dirs[d as usize] {
                let mut p = Vec::with_capacity(pre.len() + 1 + name.len());
                if !pre.is_empty() {
                    p.extend_from_slice(pre);
                    p.push(b'/');
                }
                p.extend_from_slice(name);
                out.push((p.clone(), if *is_dir { 1 } else { 2 }, *target as usize));
                if *is_dir {
                    walk(dirs, *target, &p, out);
                }
            }
        }
        walk(&self.dirs, root, b"", &mut nodes);
        nodes.sort_by(|a, b| a.0.cmp(&b.0));
        nodes
    }

    fn encode_manifest(&self) -> Vec<u8> {
        let ndirs = self.dirs.len();
        let nfiles = self.files.len();
        let nents: usize = self.dirs.iter().map(|k| k.len()).sum();
        let nrefs = self.refs.len();

        let dir_off = MANIFEST_SIZE;
        let mut cur = dir_off + ndirs * DIR_SIZE;
        let file_off = if nfiles > 0 {
            cur = align_up_usize(cur, 8);
            let o = cur;
            cur += nfiles * FILE_SIZE;
            o
        } else {
            0
        };
        let ent_off = if nents > 0 {
            cur = align_up_usize(cur, 8);
            let o = cur;
            cur += nents * ENT_SIZE;
            o
        } else {
            0
        };
        let ref_off = if nrefs > 0 {
            cur = align_up_usize(cur, 4);
            let o = cur;
            cur += nrefs * 4;
            o
        } else {
            0
        };
        let path_off = align_up_usize(cur, 8);

        let mut dirs_raw = Vec::with_capacity(ndirs * DIR_SIZE);
        let mut ents_raw = Vec::with_capacity(nents * ENT_SIZE);
        let mut names = Vec::new();
        let mut ecur = 0u32;
        for kids in &self.dirs {
            dirs_raw.extend_from_slice(&ecur.to_le_bytes());
            dirs_raw.extend_from_slice(&(kids.len() as u32).to_le_bytes());
            dirs_raw.extend_from_slice(&0u32.to_le_bytes());
            dirs_raw.extend_from_slice(&0u32.to_le_bytes());
            for (name, is_dir, target) in kids {
                let noff = (path_off + names.len()) as u64;
                ents_raw.extend_from_slice(&noff.to_le_bytes());
                ents_raw.extend_from_slice(&(name.len() as u32).to_le_bytes());
                ents_raw.extend_from_slice(&target.to_le_bytes());
                ents_raw.push(if *is_dir { 1 } else { 2 });
                ents_raw.push(0);
                ents_raw.extend_from_slice(&0u16.to_le_bytes());
                ents_raw.extend_from_slice(&0u32.to_le_bytes());
                names.extend_from_slice(name);
            }
            ecur += kids.len() as u32;
        }

        let total = path_off + names.len();
        let mut m = vec![0u8; total];
        m[dir_off..dir_off + dirs_raw.len()].copy_from_slice(&dirs_raw);
        for (i, f) in self.files.iter().enumerate() {
            let b = file_off + i * FILE_SIZE;
            m[b..b + 8].copy_from_slice(&f.size.to_le_bytes());
            m[b + 8..b + 12].copy_from_slice(&f.first_ref.to_le_bytes());
            m[b + 12..b + 16].copy_from_slice(&f.ref_count.to_le_bytes());
            m[b + 16] = f.chunk_log2;
            m[b + 20..b + 52].copy_from_slice(&f.sha256);
        }
        if nents > 0 {
            m[ent_off..ent_off + ents_raw.len()].copy_from_slice(&ents_raw);
        }
        for (i, &r) in self.refs.iter().enumerate() {
            m[ref_off + i * 4..ref_off + (i + 1) * 4].copy_from_slice(&r.to_le_bytes());
        }
        m[path_off..].copy_from_slice(&names);

        m[0..4].copy_from_slice(b"NXMF");
        m[4..6].copy_from_slice(&1u16.to_le_bytes());
        m[6..8].copy_from_slice(&96u16.to_le_bytes());
        m[8..16].copy_from_slice(&(total as u64).to_le_bytes());
        m[16..20].copy_from_slice(&(ndirs as u32).to_le_bytes());
        m[20..24].copy_from_slice(&(nfiles as u32).to_le_bytes());
        m[24..28].copy_from_slice(&(nents as u32).to_le_bytes());
        m[28..32].copy_from_slice(&(nrefs as u32).to_le_bytes());
        m[32..40].copy_from_slice(&(dir_off as u64).to_le_bytes());
        m[40..48].copy_from_slice(&(file_off as u64).to_le_bytes());
        m[48..56].copy_from_slice(&(ent_off as u64).to_le_bytes());
        m[56..64].copy_from_slice(&(ref_off as u64).to_le_bytes());
        m[64..72].copy_from_slice(&(path_off as u64).to_le_bytes());
        m[72..80].copy_from_slice(&(names.len() as u64).to_le_bytes());
        m
    }
}

fn read_exefs_from_prog(nca: &NcaReader) -> Result<(BTreeMap<String, Vec<u8>>, [u8; 32])> {
    let code_sec = nca
        .find_code_section()
        .ok_or_else(|| anyhow!("Program NCA has no ExeFS (PFS0) section"))?;
    let code_data = nca.open_section_data(code_sec)?;
    let pfs = Pfs0Reader::open(code_data)
        .context("failed to open Program NCA ExeFS PFS0 section (corrupt NCA or wrong titlekey)")?;
    let mut files = BTreeMap::new();
    let mut build_id = [0u8; 32];
    for ent in &pfs.entries {
        if ent.name.is_empty() || ent.name.contains('/') || ent.name.contains("..") {
            continue;
        }
        let bytes = pfs.read_entry(ent)?;
        if ent.name == "main" && bytes.len() >= 0x60 && &bytes[0..4] == b"NSO0" {
            build_id.copy_from_slice(&bytes[0x40..0x60]);
        }
        files.insert(ent.name.clone(), bytes);
    }
    Ok((files, build_id))
}

fn read_romfs_entries(nca: &NcaReader) -> Result<Option<(Arc<dyn ReadAt>, Vec<SwitchRomfsFile>)>> {
    let Some(sec) = nca.find_section_by_fs_type(0) else {
        return Ok(None);
    };
    let st = nca.open_section_data(sec)?;
    let files = enumerate_switch_romfs(st.as_ref())?;
    Ok(Some((st, files)))
}

struct PendingSnapshot {
    snap_type: u8,
    /// Index into the caller's `programs` slice (`None` for `SNAP_DLC`).
    program_slot: Option<u32>,
    version: u32,
    root: u32,
    logical_size: u64,
    display_version: Option<String>,
    content_id: [u8; 16],
    addon_tid: Option<u64>,
    build_id: [u8; 32],
    identity: [u8; 32],
    ctrl: Option<ControlNacp>,
}

fn compute_snapshot_identity(
    platform: u8,
    app_id: u64,
    program_id: u64,
    snap_type: u8,
    version: u32,
    content_id: [u8; 16],
    nodes: &[(Vec<u8>, u8, usize)],
    files: &[NxFileRecord],
) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(b"NX-SNAPSHOT-ID\0");
    h.update(3u16.to_le_bytes());
    h.update([platform]);
    h.update(app_id.to_le_bytes());
    h.update(program_id.to_le_bytes());
    h.update([snap_type]);
    h.update(version.to_le_bytes());
    h.update(content_id);
    h.update((nodes.len() as u32).to_le_bytes());
    for (path, kind, t) in nodes {
        h.update([*kind]);
        h.update((path.len() as u32).to_le_bytes());
        h.update(path);
        if *kind == 2 {
            h.update(files[*t].size.to_le_bytes());
            h.update(files[*t].sha256);
        }
    }
    h.finalize().into()
}

fn icon_media_type(bytes: &[u8]) -> u16 {
    if bytes.len() >= 8 && &bytes[0..8] == b"\x89PNG\r\n\x1a\n" {
        MEDIA_PNG
    } else {
        MEDIA_JPEG
    }
}

/// Converts Switch `.nsp`/`.xci`/`.nsz`, `.nup` containers, or extracted Dump Folders
/// (+ optional Updates & DLCs) into a single SHA-256 block-deduplicated NXFormat 0.2 (`.nx`)
/// Virtual Cartridge archive.
pub fn convert_archives_to_nx<F>(
    spec: &ConvertToNxSpec,
    mut progress: F,
) -> Result<ConvertToNxResult>
where
    F: FnMut(&str, f64),
{
    convert_archives_to_nx_detailed(spec, |tick| {
        progress(&tick.summary_step(), tick.frac);
    })
}

pub fn convert_archives_to_nx_detailed<F>(
    spec: &ConvertToNxSpec,
    mut progress: F,
) -> Result<ConvertToNxResult>
where
    F: FnMut(&NxProgressTick),
{
    let job_started = Instant::now();
    let _ncz_cache_guard = crate::nx_archive::NczCacheGuard;
    if spec.base_path.is_empty() {
        bail!("convert_to_nx spec missing 'base_path'");
    }
    if spec.out_nx_path.is_empty() {
        bail!("convert_to_nx spec missing 'out_nx_path'");
    }

    let base_src_path = Path::new(&spec.base_path);
    if let Some(nup_path) = crate::nup_dump::resolve_nup_source(base_src_path) {
        return convert_nup_to_nx(&nup_path, spec, job_started, progress);
    }
    if crate::nup_dump::is_dump_folder(base_src_path) {
        return convert_dump_to_nx(base_src_path, spec, job_started, progress);
    }

    progress(&NxProgressTick::simple(
        "Loading prod.keys & opening Switch archives",
        0.04,
        job_started,
    ));
    let mut keys = if !spec.prod_keys_path.is_empty() && Path::new(&spec.prod_keys_path).is_file() {
        ProdKeys::from_file(Path::new(&spec.prod_keys_path))?
    } else {
        ProdKeys::default()
    };

    let out_path = PathBuf::from(&spec.out_nx_path);
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let parent_dir = out_path.parent().unwrap_or_else(|| Path::new("."));
    let scratch_dir = parent_dir.join(format!(".nx_conv_tmp_{}_{nonce}", std::process::id()));
    fs::create_dir_all(&scratch_dir)?;
    let out_fname = out_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("archive.nx");
    let partial_nx_path =
        parent_dir.join(format!(".{out_fname}.partial.{}.{nonce}", std::process::id()));
    struct TmpGuard(PathBuf, PathBuf, bool);
    impl Drop for TmpGuard {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
            if self.2 {
                let _ = fs::remove_file(&self.1);
            }
        }
    }
    let mut _guard = TmpGuard(scratch_dir.clone(), partial_nx_path.clone(), true);

    let base_pkg = open_package(Path::new(&spec.base_path), &mut keys, &scratch_dir, "base")?;
    let base_cnmts: Vec<nx_archive::CnmtInfo> = base_pkg
        .ncas
        .iter()
        .filter(|n| n.content_type == 1)
        .filter_map(|m| parse_cnmt_from_nca(m).ok())
        .collect();
    let app_cnmt = base_cnmts
        .iter()
        .find(|c| c.meta_type == 0x80 && c.title_id != 0);

    let base_prog = app_cnmt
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
        .ok_or_else(|| {
            anyhow!(
                "no Program NCA found in {}{}",
                spec.base_path,
                base_pkg.err_summary()
            )
        })?;

    let app_id = base_prog.title_id;
    let title_id = format!("{app_id:016X}");
    let platform: u8 = if title_id.starts_with("04") { 2 } else { 1 };

    let base_ver = app_cnmt.map(|c| c.version).unwrap_or(0);

    let base_ctrl = app_cnmt
        .and_then(|ac| {
            base_pkg.ncas.iter().find(|n| {
                n.content_type == 2
                    && n.title_id == app_id
                    && n.content_id
                        .is_some_and(|cid| ac.content_ids.iter().any(|(c, _)| *c == cid))
            })
        })
        .or_else(|| {
            base_pkg
                .ncas
                .iter()
                .find(|n| n.content_type == 2 && n.title_id == app_id)
        })
        .or_else(|| base_pkg.ncas.iter().find(|n| n.content_type == 2))
        .and_then(|c| read_control_nca(c).ok());

    let mut effective_update_paths: Vec<String> = Vec::new();
    let mut seen_upd_input: HashSet<String> = HashSet::new();
    if !spec.update_paths.is_empty() {
        for p in &spec.update_paths {
            let trimmed = p.trim();
            if !trimmed.is_empty() && seen_upd_input.insert(trimmed.to_string()) {
                effective_update_paths.push(trimmed.to_string());
            }
        }
    } else if let Some(up) = spec.update_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        effective_update_paths.push(up.to_string());
    }

    let mut opened_updates = Vec::new();
    for (ui, up) in effective_update_paths.iter().enumerate() {
        let upkg = open_package(Path::new(up), &mut keys, &scratch_dir, &format!("upd{ui}"))?;
        let raw_upd_ver = upkg
            .ncas
            .iter()
            .filter(|n| n.content_type == 1)
            .filter_map(|m| parse_cnmt_from_nca(m).ok())
            .find(|c| c.meta_type == 0x81)
            .or_else(|| {
                upkg.ncas
                    .iter()
                    .find(|n| n.content_type == 1)
                    .and_then(|m| parse_cnmt_from_nca(m).ok())
            })
            .map(|c| c.version)
            .unwrap_or(0);
        let upd_ver = if raw_upd_ver > base_ver {
            raw_upd_ver
        } else {
            base_ver.saturating_add(65536u32.saturating_mul((ui as u32).saturating_add(1)))
        };
        opened_updates.push((upd_ver, upkg));
    }
    opened_updates.sort_by_key(|(v, _)| *v);
    // Deduplicate identical update versions (keep the latest entry for each version)
    let mut dedup_updates: Vec<(u32, _)> = Vec::new();
    for (v, pkg) in opened_updates {
        if let Some(last) = dedup_updates.last_mut() {
            if last.0 == v {
                *last = (v, pkg);
                continue;
            }
        }
        dedup_updates.push((v, pkg));
    }

    // Discover embedded Patch Program NCAs in multi-content (1G+1U) NSP/XCI archives.
    // On Switch, Patch Program NCAs carry `app_id` (not `app_id | 0x800`); only the Patch CNMT carries `0x800`.
    let mut embedded_updates: Vec<(u32, &NcaReader, Option<ControlNacp>)> = Vec::new();
    let mut emb_patch_cnmts: Vec<&nx_archive::CnmtInfo> = base_cnmts
        .iter()
        .filter(|c| c.meta_type == 0x81 && (c.title_id & !0xFFFu64) == (app_id & !0xFFFu64))
        .collect();
    emb_patch_cnmts.sort_by_key(|c| c.version);
    for pc in emb_patch_cnmts {
        let emb_prog = base_pkg
            .ncas
            .iter()
            .find(|n| {
                n.content_type == 0
                    && !std::ptr::eq(*n, base_prog)
                    && (n.title_id == app_id || n.title_id == (app_id | 0x800))
                    && n.content_id
                        .is_some_and(|cid| pc.content_ids.iter().any(|(c, _)| *c == cid))
            })
            .or_else(|| {
                base_pkg.ncas.iter().find(|n| {
                    n.content_type == 0
                        && !std::ptr::eq(*n, base_prog)
                        && (n.title_id == (app_id | 0x800)
                            || (n.title_id == app_id && n.is_patch_program()))
                })
            });
        let Some(emb_prog) = emb_prog else {
            continue;
        };
        let emb_ver = if pc.version > base_ver {
            pc.version
        } else {
            base_ver.saturating_add(65536)
        };
        let emb_ctrl = base_pkg
            .ncas
            .iter()
            .find(|n| {
                n.content_type == 2
                    && (n.title_id == app_id || n.title_id == (app_id | 0x800))
                    && n.content_id
                        .is_some_and(|cid| pc.content_ids.iter().any(|(c, _)| *c == cid))
            })
            .and_then(|c| read_control_nca(c).ok())
            .or_else(|| base_ctrl.clone());
        embedded_updates.push((emb_ver, emb_prog, emb_ctrl));
    }
    if embedded_updates.is_empty() {
        if let Some(emb_prog) = base_pkg.ncas.iter().find(|n| {
            n.content_type == 0
                && !std::ptr::eq(*n, base_prog)
                && (n.title_id == (app_id | 0x800) || (n.title_id == app_id && n.is_patch_program()))
        }) {
            let emb_ver = base_ver.saturating_add(65536);
            let emb_ctrl = base_pkg
                .ncas
                .iter()
                .find(|n| n.content_type == 2 && n.title_id == (app_id | 0x800))
                .and_then(|c| read_control_nca(c).ok())
                .or_else(|| base_ctrl.clone());
            embedded_updates.push((emb_ver, emb_prog, emb_ctrl));
        }
    }

    let base_is_sparse = base_prog.is_sparse();
    if base_is_sparse && dedup_updates.is_empty() && embedded_updates.is_empty() {
        bail!(
            "the base game's Program NCA in {} is sparse and requires its update package to build a Virtual Cart",
            spec.base_path
        );
    }

    let mut man = NxWriterManifest::create(&partial_nx_path, 18, spec.compress_zstd)?;
    let mut pending: Vec<PendingSnapshot> = Vec::new();
    let mut programs: Vec<(u64, u8)> = vec![(app_id, 0u8)];
    let mut primary_prog_id = app_id;
    let mut eff_platform = platform;
    let mut eff_app_id = app_id;

    // 1. Base snapshot (type = 0). Sparse base NCAs cannot run standalone (their omitted ExeFS/RomFS
    // ranges only exist through an update's BKTR patch), so keep `base_prog` for BKTR merging only.
    let has_upds = !dedup_updates.is_empty() || !embedded_updates.is_empty();
    let has_dlcs = spec.dlc_paths.iter().any(|p| !p.trim().is_empty());
    let base_end_frac = if !has_upds && !has_dlcs {
        0.88
    } else if !has_upds {
        0.72
    } else {
        0.48
    };
    let (base_exefs_opt, base_romfs) = if base_is_sparse {
        (None, None)
    } else {
        progress(&NxProgressTick::simple(
            "Opening Base snapshot",
            0.09,
            job_started,
        ));
        let (base_exefs, base_bid) = read_exefs_from_prog(base_prog)?;
        let base_romfs = read_romfs_entries(base_prog)?;

        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (name, bytes) in &base_exefs {
            tree.insert(format!("exefs/{name}"), InputSource::Memory(bytes.clone()));
        }
        if let Some((ref st, ref files)) = base_romfs {
            for sf in files {
                tree.insert(
                    format!("romfs/{}", sf.path),
                    InputSource::StorageRange {
                        storage: st.clone(),
                        offset: sf.ivfc_offset,
                        size: sf.size,
                    },
                );
            }
        }
        let root = man.add_tree_with_progress(
            tree,
            "Packing Base snapshot",
            0.10,
            base_end_frac,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            app_id,
            SNAP_BASE,
            base_ver,
            [0u8; 16],
            &nodes,
            &man.files,
        );
        pending.push(PendingSnapshot {
            snap_type: SNAP_BASE,
            program_slot: Some(0),
            version: base_ver,
            root,
            logical_size,
            display_version: base_ctrl.as_ref().map(|c| c.version.clone()).filter(|s| !s.is_empty()),
            content_id: [0u8; 16],
            addon_tid: None,
            build_id: base_bid,
            identity: ident,
            ctrl: base_ctrl.clone(),
        });
        (Some((base_exefs, base_bid)), base_romfs)
    };

    // Helper closure-style builder for one merged Update snapshot (external or embedded multi-content XCI)
    let mut packed_update_versions: HashSet<u32> = HashSet::new();
    let total_upd_count = dedup_updates.len();
    let upd_start_base = if base_is_sparse { 0.10 } else { base_end_frac };
    let upd_end_all = if has_dlcs { 0.74 } else { 0.88 };
    for (ui, (upd_ver, upkg)) in dedup_updates.iter().enumerate() {
        let span = (upd_end_all - upd_start_base) / total_upd_count.max(1) as f64;
        let u_start = upd_start_base + span * ui as f64;
        let u_end = u_start + span;
        let u_label = format!("Packing Update {} of {}", ui + 1, total_upd_count);
        progress(&NxProgressTick::simple(&u_label, u_start, job_started));
        let upd_prog = upkg
            .ncas
            .iter()
            .find(|n| n.content_type == 0 && (n.title_id == app_id || n.title_id == (app_id | 0x800)))
            .or_else(|| upkg.ncas.iter().find(|n| n.content_type == 0))
            .ok_or_else(|| {
                anyhow!(
                    "no Program NCA found in update archive{}",
                    upkg.err_summary()
                )
            })?;

        let upd_ctrl = upkg
            .ncas
            .iter()
            .find(|n| n.content_type == 2)
            .and_then(|c| read_control_nca(c).ok());

        let (upd_exefs, upd_bid) = match read_exefs_from_prog(upd_prog) {
            Ok(v) => v,
            Err(e) => match base_exefs_opt.as_ref() {
                Some(fallback) => fallback.clone(),
                None => return Err(e),
            },
        };

        let is_distinct_program = (upd_prog.title_id & 0x7ff) != (app_id & 0x7ff)
            || ((upd_prog.title_id >> 56) == 0x04 && (app_id >> 56) != 0x04);
        let (snap_prog_slot, snap_prog_id, snap_type) = if is_distinct_program {
            let pid = upd_prog.title_id & !0x800;
            let slot = if let Some(pos) = programs.iter().position(|&(p, _)| p == pid) {
                pos as u32
            } else {
                // Promote Switch 2 program to primary (kind = 0) and mark Switch 1 Program 0 as sibling (kind = 1).
                if (pid >> 56) == 0x04 {
                    for p in &mut programs {
                        p.1 = 1;
                    }
                    primary_prog_id = pid;
                    eff_platform = 2;
                    eff_app_id = pid & !0xfff;
                    programs.push((pid, 0u8));
                } else {
                    programs.push((pid, 1u8));
                }
                (programs.len() - 1) as u32
            };
            (slot, pid, SNAP_BASE)
        } else {
            (0u32, app_id, SNAP_UPDATE)
        };

        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (name, bytes) in upd_exefs {
            tree.insert(format!("exefs/{name}"), InputSource::Memory(bytes));
        }

        if let Some(upd_sec) = upd_prog.find_section_by_fs_type(0) {
            if !is_distinct_program && upd_sec.reloc.is_some() {
                let merged_st = BktrRomfsReader::open(base_prog, upd_prog)?;
                let merged_files = enumerate_switch_romfs(merged_st.as_ref())?;
                for sf in merged_files {
                    tree.insert(
                        format!("romfs/{}", sf.path),
                        InputSource::StorageRange {
                            storage: merged_st.clone(),
                            offset: sf.ivfc_offset,
                            size: sf.size,
                        },
                    );
                }
            } else {
                // Only merge Program 0's base RomFS when the update belongs to the SAME program index.
                if !is_distinct_program {
                    if let Some((ref bst, ref bfiles)) = base_romfs {
                        for sf in bfiles {
                            tree.insert(
                                format!("romfs/{}", sf.path),
                                InputSource::StorageRange {
                                    storage: bst.clone(),
                                    offset: sf.ivfc_offset,
                                    size: sf.size,
                                },
                            );
                        }
                    }
                }
                let ust = upd_prog.open_section_data(upd_sec)?;
                let ufiles = enumerate_switch_romfs(ust.as_ref())?;
                for sf in ufiles {
                    tree.insert(
                        format!("romfs/{}", sf.path),
                        InputSource::StorageRange {
                            storage: ust.clone(),
                            offset: sf.ivfc_offset,
                            size: sf.size,
                        },
                    );
                }
            }
        } else if !is_distinct_program {
            if let Some((ref bst, ref bfiles)) = base_romfs {
                for sf in bfiles {
                    tree.insert(
                        format!("romfs/{}", sf.path),
                        InputSource::StorageRange {
                            storage: bst.clone(),
                            offset: sf.ivfc_offset,
                            size: sf.size,
                        },
                    );
                }
            }
        }

        let root = man.add_tree_with_progress(
            tree,
            &u_label,
            u_start,
            u_end,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let ident = compute_snapshot_identity(
            eff_platform,
            eff_app_id,
            snap_prog_id,
            snap_type,
            *upd_ver,
            [0u8; 16],
            &nodes,
            &man.files,
        );
        packed_update_versions.insert(*upd_ver);
        pending.push(PendingSnapshot {
            snap_type,
            program_slot: Some(snap_prog_slot),
            version: *upd_ver,
            root,
            logical_size,
            display_version: upd_ctrl.as_ref().map(|c| c.version.clone()).filter(|s| !s.is_empty()),
            content_id: [0u8; 16],
            addon_tid: None,
            build_id: upd_bid,
            identity: ident,
            ctrl: upd_ctrl,
        });
    }

    // 2b. Multi-content XCI/NSP embedded Update Program NCAs (if not already provided externally)
    for (emb_ver, emb_upd_prog, emb_ctrl) in embedded_updates {
        if !packed_update_versions.contains(&emb_ver) {
            let emb_start = if dedup_updates.is_empty() { upd_start_base } else { 0.60 };
            let emb_end = if has_dlcs { 0.74 } else { 0.88 };
            progress(&NxProgressTick::simple(
                "Packing embedded Update snapshot",
                emb_start,
                job_started,
            ));
            let (upd_exefs, upd_bid) = match read_exefs_from_prog(emb_upd_prog) {
                Ok(v) => v,
                Err(e) => match base_exefs_opt.as_ref() {
                    Some(fallback) => fallback.clone(),
                    None => return Err(e),
                },
            };
            let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
            for (name, bytes) in upd_exefs {
                tree.insert(format!("exefs/{name}"), InputSource::Memory(bytes));
            }
            if let Some(upd_sec) = emb_upd_prog.find_section_by_fs_type(0) {
                if upd_sec.reloc.is_some() {
                    let merged_st = BktrRomfsReader::open(base_prog, emb_upd_prog)?;
                    let merged_files = enumerate_switch_romfs(merged_st.as_ref())?;
                    for sf in merged_files {
                        tree.insert(
                            format!("romfs/{}", sf.path),
                            InputSource::StorageRange {
                                storage: merged_st.clone(),
                                offset: sf.ivfc_offset,
                                size: sf.size,
                            },
                        );
                    }
                } else {
                    if let Some((ref bst, ref bfiles)) = base_romfs {
                        for sf in bfiles {
                            tree.insert(
                                format!("romfs/{}", sf.path),
                                InputSource::StorageRange {
                                    storage: bst.clone(),
                                    offset: sf.ivfc_offset,
                                    size: sf.size,
                                },
                            );
                        }
                    }
                    let ust = emb_upd_prog.open_section_data(upd_sec)?;
                    let ufiles = enumerate_switch_romfs(ust.as_ref())?;
                    for sf in ufiles {
                        tree.insert(
                            format!("romfs/{}", sf.path),
                            InputSource::StorageRange {
                                storage: ust.clone(),
                                offset: sf.ivfc_offset,
                                size: sf.size,
                            },
                        );
                    }
                }
            } else if let Some((ref bst, ref bfiles)) = base_romfs {
                for sf in bfiles {
                    tree.insert(
                        format!("romfs/{}", sf.path),
                        InputSource::StorageRange {
                            storage: bst.clone(),
                            offset: sf.ivfc_offset,
                            size: sf.size,
                        },
                    );
                }
            }
            let root = man.add_tree_with_progress(
                tree,
                "Packing embedded Update snapshot",
                emb_start,
                emb_end,
                job_started,
                &mut progress,
            )?;
            let nodes = man.identity_nodes(root);
            let logical_size: u64 = nodes
                .iter()
                .filter(|(_, k, _)| *k == 2)
                .map(|(_, _, t)| man.files[*t].size)
                .sum();
            let ident = compute_snapshot_identity(
                platform,
                app_id,
                app_id,
                SNAP_UPDATE,
                emb_ver,
                [0u8; 16],
                &nodes,
                &man.files,
            );
            packed_update_versions.insert(emb_ver);
            pending.push(PendingSnapshot {
                snap_type: SNAP_UPDATE,
                program_slot: Some(0),
                version: emb_ver,
                root,
                logical_size,
                display_version: emb_ctrl
                    .as_ref()
                    .map(|c| c.version.clone())
                    .filter(|s| !s.is_empty()),
                content_id: [0u8; 16],
                addon_tid: None,
                build_id: upd_bid,
                identity: ident,
                ctrl: emb_ctrl,
            });
        }
    }

    // 3. Optional DLC snapshots (type = 2, flags = 2 ADDON_TITLE_ID)
    let mut dlc_count = 0usize;
    let mut used_dlc_keys: HashSet<(u64, u32)> = HashSet::new();
    let total_dlcs = spec.dlc_paths.iter().filter(|p| !p.trim().is_empty()).count();
    let mut dlc_seen = 0usize;
    for (di, dp) in spec.dlc_paths.iter().enumerate() {
        if dp.trim().is_empty() {
            continue;
        }
        let d_span = 0.14 / total_dlcs.max(1) as f64;
        let d_start = 0.74 + d_span * dlc_seen as f64;
        let d_end = d_start + d_span;
        dlc_seen += 1;
        let d_label = format!("Packing DLC {} of {}", dlc_seen, total_dlcs);
        progress(&NxProgressTick::simple(&d_label, d_start, job_started));
        let dpkg = open_package(Path::new(dp), &mut keys, &scratch_dir, &format!("dlc{di}"))?;
        let cnmt_info = dpkg
            .ncas
            .iter()
            .find(|n| n.content_type == 1)
            .and_then(|m| parse_cnmt_from_nca(m).ok());
        let data_nca = dpkg
            .ncas
            .iter()
            .find(|n| n.content_type == 4 || n.content_type == 5)
            .ok_or_else(|| {
                anyhow!(
                    "no Data/PublicData NCA found in DLC {dp}{}",
                    dpkg.err_summary()
                )
            })?;

        let raw_dlc_tid = cnmt_info
            .as_ref()
            .filter(|c| c.meta_type == 0x82 && c.title_id != 0)
            .map(|c| c.title_id)
            .unwrap_or(data_nca.title_id);
        let dlc_ver = cnmt_info.map(|c| c.version).unwrap_or(0);
        let addon_tid = if dlc_index_for_app(raw_dlc_tid, eff_app_id, Some(primary_prog_id)).is_some()
            && !used_dlc_keys.contains(&(raw_dlc_tid, dlc_ver))
        {
            raw_dlc_tid
        } else {
            let mut assigned = None;
            for cand_idx in 1u64..=2000 {
                let cand = eff_app_id + 0x1000 + cand_idx;
                if !used_dlc_keys.iter().any(|&(tid, _)| tid == cand) {
                    assigned = Some(cand);
                    break;
                }
            }
            assigned.ok_or_else(|| anyhow!("too many DLC packages (> 2000)"))?
        };
        used_dlc_keys.insert((addon_tid, dlc_ver));

        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        if let Some((st, files)) = read_romfs_entries(data_nca)? {
            for sf in files {
                tree.insert(
                    format!("romfs/{}", sf.path),
                    InputSource::StorageRange {
                        storage: st.clone(),
                        offset: sf.ivfc_offset,
                        size: sf.size,
                    },
                );
            }
        }
        let root = man.add_tree_with_progress(
            tree,
            &d_label,
            d_start,
            d_end,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let mut cid = [0u8; 16];
        cid[0..8].copy_from_slice(&addon_tid.to_le_bytes());
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            u64::MAX,
            SNAP_DLC,
            dlc_ver,
            cid,
            &nodes,
            &man.files,
        );
        pending.push(PendingSnapshot {
            snap_type: SNAP_DLC,
            program_slot: None,
            version: dlc_ver,
            root,
            logical_size,
            display_version: None,
            content_id: cid,
            addon_tid: Some(addon_tid),
            build_id: [0u8; 32],
            identity: ident,
            ctrl: None,
        });
        dlc_count += 1;
    }

    // 3b. Multi-content XCI/NSP embedded DLC Data NCAs (when not already covered externally)
    let emb_dlc_vers: HashMap<u64, u32> = base_pkg
        .ncas
        .iter()
        .filter(|n| n.content_type == 1)
        .filter_map(|m| parse_cnmt_from_nca(m).ok())
        .filter(|c| c.meta_type == 0x82 && c.title_id != 0)
        .map(|c| (c.title_id, c.version))
        .collect();
    for data_nca in base_pkg
        .ncas
        .iter()
        .filter(|n| n.content_type == 4 || n.content_type == 5)
    {
        if dlc_index_for_app(data_nca.title_id, eff_app_id, Some(primary_prog_id)).is_none() {
            continue;
        }
        let dlc_ver = emb_dlc_vers.get(&data_nca.title_id).copied().unwrap_or(0);
        if used_dlc_keys.contains(&(data_nca.title_id, dlc_ver)) {
            continue;
        }
        used_dlc_keys.insert((data_nca.title_id, dlc_ver));
        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        if let Some((st, files)) = read_romfs_entries(data_nca)? {
            for sf in files {
                tree.insert(
                    format!("romfs/{}", sf.path),
                    InputSource::StorageRange {
                        storage: st.clone(),
                        offset: sf.ivfc_offset,
                        size: sf.size,
                    },
                );
            }
        }
        let root = man.add_tree(tree)?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let mut cid = [0u8; 16];
        cid[0..8].copy_from_slice(&data_nca.title_id.to_le_bytes());
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            u64::MAX,
            SNAP_DLC,
            dlc_ver,
            cid,
            &nodes,
            &man.files,
        );
        pending.push(PendingSnapshot {
            snap_type: SNAP_DLC,
            program_slot: None,
            version: dlc_ver,
            root,
            logical_size,
            display_version: None,
            content_id: cid,
            addon_tid: Some(data_nca.title_id),
            build_id: [0u8; 32],
            identity: ident,
            ctrl: None,
        });
        dlc_count += 1;
    }

    let res = finalize_converted_nx(
        eff_app_id,
        primary_prog_id,
        &programs,
        eff_platform,
        pending,
        dlc_count,
        man,
        spec,
        &partial_nx_path,
        &out_path,
        job_started,
        &mut progress,
    )?;
    _guard.2 = false;
    Ok(res)
}

#[allow(clippy::too_many_arguments)]
fn finalize_converted_nx<F>(
    app_id: u64,
    prog_id: u64,
    programs_in: &[(u64, u8)],
    platform: u8,
    mut pending: Vec<PendingSnapshot>,
    dlc_count: usize,
    mut man: NxWriterManifest,
    spec: &ConvertToNxSpec,
    partial_nx_path: &Path,
    out_path: &Path,
    job_started: Instant,
    progress: &mut F,
) -> Result<ConvertToNxResult>
where
    F: FnMut(&NxProgressTick),
{
    let title_id = format!("{prog_id:016X}");
    let has_playable_snapshot = pending.iter().any(|s| {
        s.snap_type != SNAP_DLC
            && s.logical_size > 0
            && man.identity_nodes(s.root).iter().any(|(p, k, _)| {
                *k == 2 && (p == b"exefs/main" || p.starts_with(b"romfs/"))
            })
    });
    if !has_playable_snapshot {
        bail!(
            "refusing to write unplayable .nx archive for {title_id}: no snapshot contains exefs/main or romfs/"
        );
    }
    // NXCT requires Program records strictly sorted by (app, id); remap pending program_slot indices.
    let mut prog_order: Vec<(usize, u64, u8)> = programs_in
        .iter()
        .enumerate()
        .map(|(i, &(id, kind))| (i, id, kind))
        .collect();
    prog_order.sort_by_key(|&(_, id, _)| id);
    let mut slot_remap = vec![0u32; prog_order.len()];
    for (new_idx, &(old_idx, _, _)) in prog_order.iter().enumerate() {
        slot_remap[old_idx] = new_idx as u32;
    }
    for s in &mut pending {
        if let Some(old_slot) = s.program_slot {
            s.program_slot = Some(slot_remap[old_slot as usize]);
        }
    }
    let nprogs = prog_order.len() as u32;

    // Defer snapshot identity hashing until post-promotion (platform, app_id, sorted program ID)
    // are final so base, embedded/external updates, and embedded/external DLCs never carry stale IDs.
    for s in &mut pending {
        let snap_prog_id = match s.program_slot {
            Some(slot) => prog_order[slot as usize].1,
            None => u64::MAX,
        };
        let nodes = man.identity_nodes(s.root);
        s.identity = compute_snapshot_identity(
            platform,
            app_id,
            snap_prog_id,
            s.snap_type,
            s.version,
            s.content_id,
            &nodes,
            &man.files,
        );
    }

    // Sort snapshots by spec key: (prog_or_nprogs, type, version, content_id, build_id)
    pending.sort_by_key(|s| {
        (
            s.program_slot.unwrap_or(nprogs) as usize,
            s.snap_type,
            s.version,
            s.content_id,
            s.build_id,
        )
    });

    progress(&NxProgressTick {
        step: "Writing N18C catalog, manifest & integrity index".to_string(),
        frac: 0.91,
        elapsed_secs: job_started.elapsed().as_secs_f64(),
        unique_blocks: man.blocks.len() as u64,
        dedup_saved_bytes: man.dedup_saved_bytes,
        ..NxProgressTick::default()
    });

    // String pool & Media table builders
    let mut str_map: HashMap<Vec<u8>, u32> = HashMap::new();
    let mut str_pool: Vec<u8> = Vec::new();
    let mut sref = |opt: Option<&str>| -> (u32, u32) {
        let Some(s) = opt.filter(|s| !s.is_empty()) else {
            return (NX_NO, 0);
        };
        let b = s.as_bytes();
        let off = match str_map.get(b) {
            Some(&o) => o,
            None => {
                let o = str_pool.len() as u32;
                str_pool.extend_from_slice(b);
                str_map.insert(b.to_vec(), o);
                o
            }
        };
        (off, b.len() as u32)
    };

    let mut media_items: Vec<(u16, Vec<u8>)> = Vec::new();
    let mut mref = |mtype: u16, bytes: Option<Vec<u8>>| -> u32 {
        let Some(b) = bytes.filter(|v| !v.is_empty()) else {
            return NX_NO;
        };
        let idx = media_items.len() as u32;
        media_items.push((mtype, b));
        idx
    };

    // Determine primary metadata snapshot (highest (version, index) non-DLC snapshot with metadata)
    let mut meta_snaps: Vec<usize> = pending
        .iter()
        .enumerate()
        .filter(|(_, s)| {
            s.snap_type != SNAP_DLC
                && s.ctrl.as_ref().map_or(false, |c| {
                    !c.title.is_empty()
                        || !c.publisher.is_empty()
                        || c.icon_jpg.is_some()
                        || c.raw_nacp.is_some()
                })
        })
        .map(|(i, _)| i)
        .collect();
    meta_snaps.sort_by_key(|&i| (pending[i].version, i));
    let chosen_meta = meta_snaps.last().copied();

    let (app_title_ref, app_pub_ref, app_icon, app_nacp, app_name_str) =
        if let Some(ci) = chosen_meta {
            let c = pending[ci].ctrl.as_ref().unwrap();
            let t = sref((!c.title.is_empty()).then_some(c.title.as_str()));
            let p = sref((!c.publisher.is_empty()).then_some(c.publisher.as_str()));
            let ic = c
                .icon_jpg
                .as_ref()
                .map(|b| mref(icon_media_type(b), Some(b.clone())))
                .unwrap_or(NX_NO);
            let na = mref(MEDIA_NACP, c.raw_nacp.clone());
            let nm = if !c.title.is_empty() {
                c.title.clone()
            } else {
                title_id.clone()
            };
            (t, p, ic, na, nm)
        } else {
            ((NX_NO, 0), (NX_NO, 0), NX_NO, NX_NO, title_id.clone())
        };

    // Snapshot Metadata History extension for older non-DLC snapshots with metadata
    let mut ext_rows: Vec<(u32, u32, u16, u32, Vec<u8>)> = Vec::new();
    let hist_snaps: Vec<usize> = meta_snaps
        .iter()
        .copied()
        .filter(|&i| Some(i) != chosen_meta)
        .collect();
    if !hist_snaps.is_empty() {
        let mut hist_sorted = hist_snaps;
        hist_sorted.sort();
        let mut hbuf = Vec::new();
        hbuf.extend_from_slice(b"NXSM");
        hbuf.extend_from_slice(&1u16.to_le_bytes());
        hbuf.extend_from_slice(&24u16.to_le_bytes());
        hbuf.extend_from_slice(&(hist_sorted.len() as u32).to_le_bytes());
        hbuf.extend_from_slice(&0u32.to_le_bytes()); // nloc
        hbuf.extend_from_slice(&0u32.to_le_bytes()); // nopq
        hbuf.extend_from_slice(&0u32.to_le_bytes()); // r0
        for si in hist_sorted {
            let c = pending[si].ctrl.as_ref().unwrap();
            let t = sref((!c.title.is_empty()).then_some(c.title.as_str()));
            let p = sref((!c.publisher.is_empty()).then_some(c.publisher.as_str()));
            let ic = c
                .icon_jpg
                .as_ref()
                .map(|b| mref(icon_media_type(b), Some(b.clone())))
                .unwrap_or(NX_NO);
            let na = mref(MEDIA_NACP, c.raw_nacp.clone());
            hbuf.extend_from_slice(&(si as u32).to_le_bytes());
            hbuf.extend_from_slice(&t.0.to_le_bytes());
            hbuf.extend_from_slice(&t.1.to_le_bytes());
            hbuf.extend_from_slice(&p.0.to_le_bytes());
            hbuf.extend_from_slice(&p.1.to_le_bytes());
            hbuf.extend_from_slice(&ic.to_le_bytes());
            hbuf.extend_from_slice(&na.to_le_bytes());
            hbuf.extend_from_slice(&0u32.to_le_bytes()); // first_l
            hbuf.extend_from_slice(&0u32.to_le_bytes()); // nl
            hbuf.extend_from_slice(&0u32.to_le_bytes()); // first_o
            hbuf.extend_from_slice(&0u32.to_le_bytes()); // no
            hbuf.extend_from_slice(&0u32.to_le_bytes()); // rr
        }
        ext_rows.push((EXT_HISTORY, 1, 1, 0, hbuf));
    }

    // Optional Extra Files extension (EXT_EXTRA = 0x00010009, NXEX v1)
    if let Some(extra_dir_str) = spec.extra_tree_dir.as_deref().filter(|s| !s.trim().is_empty()) {
        let extra_map = collect_extra_tree_files(Path::new(extra_dir_str))?;
        if !extra_map.is_empty() {
            let extra_root = man.add_tree(extra_map)?;
            ext_rows.push((EXT_EXTRA, 0, 0, NX_NO, build_nxex_payload(extra_root)));
        }
    }
    ext_rows.sort_by_key(|e| (e.0, e.2, e.3));

    let has_base = pending.iter().any(|s| s.snap_type == SNAP_BASE);
    let has_dlc = pending.iter().any(|s| s.snap_type == SNAP_DLC);
    let app_flags = (if has_base { 1u8 } else { 0 }) | (if has_dlc { 2u8 } else { 0 });

    // Encode App row (80 B)
    let mut app_row = [0u8; APP_SIZE];
    app_row[0..8].copy_from_slice(&app_id.to_le_bytes());
    app_row[8] = platform;
    app_row[9] = app_flags;
    app_row[12..16].copy_from_slice(&0u32.to_le_bytes()); // first_program
    app_row[16..20].copy_from_slice(&nprogs.to_le_bytes()); // nprograms
    app_row[20..24].copy_from_slice(&0u32.to_le_bytes()); // first_snapshot
    app_row[24..28].copy_from_slice(&(pending.len() as u32).to_le_bytes());
    app_row[28..32].copy_from_slice(&app_title_ref.0.to_le_bytes());
    app_row[32..36].copy_from_slice(&app_title_ref.1.to_le_bytes());
    app_row[36..40].copy_from_slice(&app_pub_ref.0.to_le_bytes());
    app_row[40..44].copy_from_slice(&app_pub_ref.1.to_le_bytes());
    app_row[44..48].copy_from_slice(&app_icon.to_le_bytes());
    app_row[48..52].copy_from_slice(&0u32.to_le_bytes()); // first_local
    app_row[52..56].copy_from_slice(&0u32.to_le_bytes()); // nlocal
    app_row[56..60].copy_from_slice(&app_nacp.to_le_bytes());
    app_row[60..64].copy_from_slice(&0u32.to_le_bytes()); // opaque_first
    app_row[64..68].copy_from_slice(&0u32.to_le_bytes()); // opaque_count
    app_row[68..72].copy_from_slice(
        &(chosen_meta.map(|i| i as u32).unwrap_or(NX_NO)).to_le_bytes(),
    );

    // Encode Program rows (64 B each, sorted ascending by program id)
    let mut prog_rows = Vec::with_capacity(prog_order.len() * PROGRAM_SIZE);
    for (pidx, &(_, pid, pkind)) in prog_order.iter().enumerate() {
        let first_s = pending
            .iter()
            .position(|s| s.program_slot == Some(pidx as u32))
            .unwrap_or(0) as u32;
        let cnt_s = pending
            .iter()
            .filter(|s| s.program_slot == Some(pidx as u32))
            .count() as u32;
        let mut pr = [0u8; PROGRAM_SIZE];
        pr[0..8].copy_from_slice(&pid.to_le_bytes());
        pr[8..12].copy_from_slice(&0u32.to_le_bytes()); // app = 0
        pr[12] = pkind;
        pr[32..36].copy_from_slice(&first_s.to_le_bytes());
        pr[36..40].copy_from_slice(&cnt_s.to_le_bytes());
        pr[40..44].copy_from_slice(&NX_NO.to_le_bytes()); // npdm = NO
        prog_rows.extend_from_slice(&pr);
    }

    // Encode Snapshot rows (120 B each)
    let mut snap_rows = Vec::with_capacity(pending.len() * SNAPSHOT_SIZE);
    for s in &pending {
        let dv_ref = sref(s.display_version.as_deref());
        let mut sflags = 0u8;
        if s.build_id != [0u8; 32] {
            sflags |= 1;
        }
        if s.addon_tid.is_some() {
            sflags |= 2;
        }
        let mut r = [0u8; SNAPSHOT_SIZE];
        r[0..4].copy_from_slice(&s.program_slot.unwrap_or(NX_NO).to_le_bytes());
        r[4] = s.snap_type;
        r[5] = sflags;
        r[8..12].copy_from_slice(&s.version.to_le_bytes());
        r[12..16].copy_from_slice(&s.root.to_le_bytes());
        r[16..24].copy_from_slice(&s.logical_size.to_le_bytes());
        r[24..28].copy_from_slice(&dv_ref.0.to_le_bytes());
        r[28..32].copy_from_slice(&dv_ref.1.to_le_bytes());
        r[32..48].copy_from_slice(&s.content_id);
        r[48..52].copy_from_slice(&0u32.to_le_bytes()); // first_dep
        r[52..56].copy_from_slice(&0u32.to_le_bytes()); // ndeps
        r[56..88].copy_from_slice(&s.identity);
        r[88..120].copy_from_slice(&s.build_id);
        snap_rows.extend_from_slice(&r);
    }

    // Encode Catalog
    let mut cur = CATALOG_SIZE;
    let app_off = align_up_usize(cur, 8);
    cur = app_off + APP_SIZE;
    let prog_off = align_up_usize(cur, 8);
    cur = prog_off + prog_rows.len();
    let snap_off = align_up_usize(cur, 8);
    cur = snap_off + snap_rows.len();
    let local_off = 0usize;
    let dep_off = 0usize;
    let ext_off = if !ext_rows.is_empty() {
        cur = align_up_usize(cur, 8);
        let o = cur;
        cur += ext_rows.len() * EXT_SIZE;
        o
    } else {
        0
    };
    let pool_off = align_up_usize(cur, 8);
    cur = pool_off + str_pool.len();
    let mut ext_pay_offs = Vec::with_capacity(ext_rows.len());
    for e in &ext_rows {
        cur = align_up_usize(cur, 8);
        ext_pay_offs.push(cur);
        cur += e.4.len();
    }
    let mut cat = vec![0u8; cur];
    cat[app_off..app_off + APP_SIZE].copy_from_slice(&app_row);
    cat[prog_off..prog_off + prog_rows.len()].copy_from_slice(&prog_rows);
    cat[snap_off..snap_off + snap_rows.len()].copy_from_slice(&snap_rows);
    for (i, (e, &poff)) in ext_rows.iter().zip(ext_pay_offs.iter()).enumerate() {
        let er = ext_off + i * EXT_SIZE;
        cat[er..er + 4].copy_from_slice(&e.0.to_le_bytes());
        cat[er + 4..er + 8].copy_from_slice(&e.1.to_le_bytes());
        cat[er + 8..er + 10].copy_from_slice(&e.2.to_le_bytes());
        cat[er + 12..er + 16].copy_from_slice(&e.3.to_le_bytes());
        cat[er + 16..er + 24].copy_from_slice(&(poff as u64).to_le_bytes());
        cat[er + 24..er + 32].copy_from_slice(&(e.4.len() as u64).to_le_bytes());
        cat[poff..poff + e.4.len()].copy_from_slice(&e.4);
    }
    cat[pool_off..pool_off + str_pool.len()].copy_from_slice(&str_pool);

    let cat_len = cat.len() as u64;
    cat[0..4].copy_from_slice(b"NXCT");
    cat[4..6].copy_from_slice(&1u16.to_le_bytes());
    cat[6..8].copy_from_slice(&128u16.to_le_bytes());
    cat[8..16].copy_from_slice(&cat_len.to_le_bytes());
    cat[20..24].copy_from_slice(&1u32.to_le_bytes()); // napps
    cat[24..28].copy_from_slice(&nprogs.to_le_bytes()); // nprogs
    cat[28..32].copy_from_slice(&(pending.len() as u32).to_le_bytes()); // nsnaps
    cat[40..44].copy_from_slice(&(ext_rows.len() as u32).to_le_bytes()); // nexts
    cat[48..56].copy_from_slice(&(app_off as u64).to_le_bytes());
    cat[56..64].copy_from_slice(&(prog_off as u64).to_le_bytes());
    cat[64..72].copy_from_slice(&(snap_off as u64).to_le_bytes());
    cat[72..80].copy_from_slice(&(local_off as u64).to_le_bytes());
    cat[80..88].copy_from_slice(&(dep_off as u64).to_le_bytes());
    cat[88..96].copy_from_slice(&(ext_off as u64).to_le_bytes());
    cat[96..104].copy_from_slice(&(pool_off as u64).to_le_bytes());
    cat[104..112].copy_from_slice(&(str_pool.len() as u64).to_le_bytes());

    // Encode Media region (if non-empty)
    let media_region = if !media_items.is_empty() {
        let n = media_items.len();
        let pay_off = align_up_usize(MEDIA_HEAD_SIZE + n * MEDIA_REC_SIZE, 16);
        let mut mcur = pay_off;
        let mut recs = Vec::with_capacity(n * MEDIA_REC_SIZE);
        for (mtype, bytes) in &media_items {
            mcur = align_up_usize(mcur, 16);
            let mut r = [0u8; MEDIA_REC_SIZE];
            r[0..2].copy_from_slice(&mtype.to_le_bytes());
            r[4..12].copy_from_slice(&(bytes.len() as u64).to_le_bytes());
            r[12..20].copy_from_slice(&(bytes.len() as u64).to_le_bytes());
            r[20..28].copy_from_slice(&(mcur as u64).to_le_bytes());
            r[28..60].copy_from_slice(&sha256_bytes(bytes));
            recs.extend_from_slice(&r);
            mcur += bytes.len();
        }
        let mut reg = vec![0u8; mcur];
        reg[0..4].copy_from_slice(b"NXMD");
        reg[4..6].copy_from_slice(&1u16.to_le_bytes());
        reg[6..8].copy_from_slice(&32u16.to_le_bytes());
        reg[8..16].copy_from_slice(&(mcur as u64).to_le_bytes());
        reg[16..20].copy_from_slice(&(n as u32).to_le_bytes());
        reg[20..22].copy_from_slice(&64u16.to_le_bytes());
        reg[24..28].copy_from_slice(&32u32.to_le_bytes());
        reg[28..32].copy_from_slice(&(pay_off as u32).to_le_bytes());
        reg[32..32 + recs.len()].copy_from_slice(&recs);
        let mut p = pay_off;
        for (_, bytes) in &media_items {
            p = align_up_usize(p, 16);
            reg[p..p + bytes.len()].copy_from_slice(bytes);
            p += bytes.len();
        }
        Some(reg)
    } else {
        None
    };

    let manifest_bytes = man.encode_manifest();
    let data_size = if !man.blocks.is_empty() {
        man.data_pos - NX_DATA_START
    } else {
        0
    };

    let mut index_bytes = Vec::with_capacity(man.blocks.len() * BLOCK_SIZE);
    for b in &man.blocks {
        index_bytes.extend_from_slice(&b.encode());
    }
    let mut integ_bytes = Vec::with_capacity(man.integrity.len() * 4);
    for &c in &man.integrity {
        integ_bytes.extend_from_slice(&c.to_le_bytes());
    }

    // Append tail: Media?, Catalog, Manifest, BlockIndex?, Integrity?
    let append_region = |m: &mut NxWriterManifest, bytes: &[u8]| -> Result<u64> {
        m.write_pad16()?;
        let at = m.data_pos;
        m.write_payload(bytes)?;
        Ok(at)
    };

    let (media_off, media_size) = if let Some(ref reg) = media_region {
        let off = append_region(&mut man, reg)?;
        (off, reg.len() as u64)
    } else {
        (0u64, 0u64)
    };
    let cat_off = append_region(&mut man, &cat)?;
    let man_off = append_region(&mut man, &manifest_bytes)?;
    let (idx_off, integ_off) = if !man.blocks.is_empty() {
        let io = append_region(&mut man, &index_bytes)?;
        let co = append_region(&mut man, &integ_bytes)?;
        (io, co)
    } else {
        (0u64, 0u64)
    };

    let archive_size = man.data_pos;
    let idx_sha: [u8; 32] = {
        let mut h = Sha256::new();
        h.update(&index_bytes);
        h.update(&integ_bytes);
        h.finalize().into()
    };

    let header = NxHeaderSlot {
        magic: *NX18_MAGIC,
        major: 0,
        minor: 2,
        header_size: 256,
        required_features: 1,
        optional_features: 0,
        archive_size,
        cat_off,
        cat_size: cat.len() as u64,
        media_off,
        media_size,
        data_off: if !man.blocks.is_empty() { NX_DATA_START } else { 0 },
        data_size,
        man_off,
        man_size: manifest_bytes.len() as u64,
        idx_off,
        nblocks: man.blocks.len() as u64,
        integ_off,
        integ_size: integ_bytes.len() as u64,
        cat_sha: sha256_bytes(&cat),
        man_sha: sha256_bytes(&manifest_bytes),
        idx_sha,
        generation: 0,
        check_size: NX_CHECK_SIZE as u32,
        reserved: man.seal.reserved_bytes(),
        crc: 0,
    };
    let hdr_raw = header.encode();

    man.writer.flush()?;
    let mut inner = man.writer.into_inner()?;
    inner.seek(SeekFrom::Start(0))?;
    inner.write_all(&hdr_raw)?;
    inner.seek(SeekFrom::Start(NX_PAGE as u64))?;
    inner.write_all(&hdr_raw)?;
    inner.flush()?;
    drop(inner);

    fs::rename(partial_nx_path, out_path)
        .with_context(|| format!("commit {} -> {}", partial_nx_path.display(), out_path.display()))?;

    let version_count = pending.iter().filter(|s| s.snap_type != SNAP_DLC).count();
    let logical_total_bytes = man
        .files
        .iter()
        .map(|f| f.size)
        .fold(0u64, u64::saturating_add);
    let res = ConvertToNxResult {
        title_id,
        name: app_name_str,
        out_nx_path: out_path.to_string_lossy().into_owned(),
        archive_size,
        logical_total_bytes,
        version_count,
        dlc_count,
        unique_blocks: man.blocks.len() as u64,
        dedup_saved_bytes: man.dedup_saved_bytes,
        zstd_compressed: man.zstd_used,
    };

    if !spec.out_result_json.is_empty() {
        let rp = Path::new(&spec.out_result_json);
        if let Some(p) = rp.parent() {
            fs::create_dir_all(p)?;
        }
        fs::write(rp, serde_json::to_string_pretty(&res)? + "\n")?;
    }
    progress(&NxProgressTick {
        step: "Complete".to_string(),
        frac: 1.0,
        elapsed_secs: job_started.elapsed().as_secs_f64(),
        unique_blocks: res.unique_blocks,
        dedup_saved_bytes: res.dedup_saved_bytes,
        ..NxProgressTick::default()
    });
    Ok(res)
}

fn convert_nup_to_nx<F>(
    nup_path: &Path,
    spec: &ConvertToNxSpec,
    job_started: Instant,
    mut progress: F,
) -> Result<ConvertToNxResult>
where
    F: FnMut(&NxProgressTick),
{
    use crate::nup_dump::{
        npdm_program_id, nso_build_id_from_slice, NupReader, NUP_NO_DIR,
    };

    progress(&NxProgressTick::simple(
        "Opening NUP container",
        0.04,
        job_started,
    ));
    let nup = Arc::new(NupReader::open(nup_path)?);
    let scan = nup.scan_with_program(spec.title_id.as_deref(), spec.program_index)?;
    let app_id = scan.app_id;
    let prog_id = scan.program_id;
    let platform: u8 = if (prog_id >> 56) == 0x04 { 2 } else { 1 };

    let out_path = PathBuf::from(&spec.out_nx_path);
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let parent_dir = out_path.parent().unwrap_or_else(|| Path::new("."));
    let out_fname = out_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("archive.nx");
    let partial_nx_path =
        parent_dir.join(format!(".{out_fname}.partial.{}.{nonce}", std::process::id()));
    struct PartialGuard(PathBuf, bool);
    impl Drop for PartialGuard {
        fn drop(&mut self) {
            if self.1 {
                let _ = fs::remove_file(&self.0);
            }
        }
    }
    let mut guard = PartialGuard(partial_nx_path.clone(), true);

    let mut man = NxWriterManifest::create(&partial_nx_path, 18, spec.compress_zstd)?;
    let mut pending: Vec<PendingSnapshot> = Vec::new();

    let base_romfs_dir = scan
        .base_pkg
        .map(|bi| nup.packages[bi].romfs)
        .filter(|&d| d != NUP_NO_DIR);
    let emit_base_pkg = scan.base_pkg.filter(|&bi| {
        let k = &nup.packages[bi];
        k.exefs != NUP_NO_DIR
            && nup.child_file(k.exefs, b"main").is_some()
            && nup.child_file(k.exefs, b"main.npdm").is_some()
            && k.romfs != NUP_NO_DIR
    });

    let want_vers: Option<HashSet<u32>> = spec
        .include_versions
        .as_ref()
        .map(|v| v.iter().copied().collect());
    let selected_updates: Vec<(u32, usize)> = scan
        .update_pkgs
        .iter()
        .filter(|(&ver, _)| want_vers.as_ref().map_or(true, |set| set.contains(&ver)))
        .map(|(&ver, &pi)| (ver, pi))
        .collect();

    let want_dlcs: Option<HashSet<String>> = spec
        .include_dlc_ids
        .as_ref()
        .map(|v| v.iter().map(|s| s.trim().to_ascii_uppercase()).collect());
    let selected_dlcs: Vec<(u64, usize)> = scan
        .dlc_pkgs
        .iter()
        .filter(|(&dtid, _)| {
            want_dlcs
                .as_ref()
                .map_or(true, |set| set.contains(&format!("{dtid:016X}")))
        })
        .map(|(&dtid, &pi)| (dtid, pi))
        .collect();

    if emit_base_pkg.is_none() && selected_updates.is_empty() {
        bail!(
            "{}: no base game or selected update version to pack",
            nup_path.display()
        );
    }

    let add_nup_version = |man: &mut NxWriterManifest,
                               pkg_idx: usize,
                               snap_type: u8,
                               version: u32,
                               fallback_meta: Option<usize>,
                               label: &str,
                               f_start: f64,
                               f_end: f64,
                               progress: &mut F|
     -> Result<PendingSnapshot> {
        let pkg = &nup.packages[pkg_idx];
        if pkg.exefs == NUP_NO_DIR {
            bail!("{}: package {pkg_idx} has no exefs/", nup_path.display());
        }
        let main_idx = nup
            .child_file(pkg.exefs, b"main")
            .ok_or_else(|| anyhow!("{}: package {pkg_idx} missing exefs/main", nup_path.display()))?;
        let npdm_idx = nup
            .child_file(pkg.exefs, b"main.npdm")
            .ok_or_else(|| {
                anyhow!(
                    "{}: package {pkg_idx} missing exefs/main.npdm",
                    nup_path.display()
                )
            })?;
        let npdm_bytes = nup.read_file(npdm_idx)?;
        let pid = npdm_program_id(&npdm_bytes, &format!("package {pkg_idx} exefs/main.npdm"))?;
        if pid != prog_id {
            bail!(
                "{}: package {pkg_idx} program ID {pid:016X} != {prog_id:016X}",
                nup_path.display()
            );
        }
        let romfs_dir = if pkg.romfs != NUP_NO_DIR {
            pkg.romfs
        } else if let Some(bd) = base_romfs_dir {
            bd
        } else {
            bail!(
                "{}: package {pkg_idx} has no romfs/ and no base romfs/",
                nup_path.display()
            );
        };

        let main_bytes = nup.read_file(main_idx)?;
        let build_id = nso_build_id_from_slice(&main_bytes);
        let ctrl = nup.package_control_meta(pkg_idx, fallback_meta)?;

        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (rel, fi) in nup.collect_dir_files(pkg.exefs, "exefs", true)? {
            if fi == main_idx {
                tree.insert(rel, InputSource::Memory(main_bytes.clone()));
            } else if fi == npdm_idx {
                tree.insert(rel, InputSource::Memory(npdm_bytes.clone()));
            } else {
                tree.insert(
                    rel,
                    InputSource::NupFile {
                        nup: nup.clone(),
                        file_idx: fi,
                    },
                );
            }
        }
        for (rel, fi) in nup.collect_dir_files(romfs_dir, "romfs", false)? {
            tree.insert(
                rel,
                InputSource::NupFile {
                    nup: nup.clone(),
                    file_idx: fi,
                },
            );
        }

        let root = man.add_tree_with_progress(
            tree,
            label,
            f_start,
            f_end,
            job_started,
            progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            prog_id,
            snap_type,
            version,
            [0u8; 16],
            &nodes,
            &man.files,
        );
        Ok(PendingSnapshot {
            snap_type,
            program_slot: Some(0),
            version,
            root,
            logical_size,
            display_version: ctrl
                .as_ref()
                .map(|c| c.version.clone())
                .filter(|s| !s.is_empty()),
            content_id: [0u8; 16],
            addon_tid: None,
            build_id,
            identity: ident,
            ctrl,
        })
    };

    let nup_has_upds = !selected_updates.is_empty();
    let nup_has_dlcs = !selected_dlcs.is_empty() || !scan.sibling_romfs.is_empty();
    let nup_base_end = if !nup_has_upds && !nup_has_dlcs {
        0.88
    } else if !nup_has_upds {
        0.72
    } else {
        0.48
    };
    if let Some(bi) = emit_base_pkg {
        let ver = nup.packages[bi].version;
        pending.push(add_nup_version(
            &mut man,
            bi,
            SNAP_BASE,
            ver,
            None,
            "Packing Base snapshot from NUP",
            0.08,
            nup_base_end,
            &mut progress,
        )?);
    }

    let upd_snap_type = if emit_base_pkg.is_some() {
        SNAP_UPDATE
    } else {
        SNAP_STANDALONE
    };
    let total_upds = selected_updates.len().max(1);
    let nup_upd_start = if emit_base_pkg.is_some() { nup_base_end } else { 0.08 };
    let nup_upd_end = if nup_has_dlcs { 0.72 } else { 0.88 };
    for (ui, &(ver, pi)) in selected_updates.iter().enumerate() {
        let span = (nup_upd_end - nup_upd_start) / total_upds as f64;
        let u_start = nup_upd_start + span * ui as f64;
        let u_end = u_start + span;
        let label = format!("Packing Update {} of {} from NUP", ui + 1, selected_updates.len());
        let fb = if emit_base_pkg.is_none() {
            scan.meta_fallback_pkg
        } else {
            None
        };
        pending.push(add_nup_version(
            &mut man,
            pi,
            upd_snap_type,
            ver,
            fb,
            &label,
            u_start,
            u_end,
            &mut progress,
        )?);
    }

    let mut dlc_count = 0usize;
    let total_dlcs = selected_dlcs.len().max(1);
    for (di, &(dtid, pi)) in selected_dlcs.iter().enumerate() {
        let span = 0.14 / total_dlcs as f64;
        let d_start = 0.72 + span * di as f64;
        let d_end = d_start + span;
        let d_label = format!("Packing DLC {} of {} from NUP", di + 1, selected_dlcs.len());
        let pkg = &nup.packages[pi];
        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (rel, fi) in nup.collect_dir_files(pkg.romfs, "romfs", false)? {
            tree.insert(
                rel,
                InputSource::NupFile {
                    nup: nup.clone(),
                    file_idx: fi,
                },
            );
        }
        let root = man.add_tree_with_progress(
            tree,
            &d_label,
            d_start,
            d_end,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let mut cid = [0u8; 16];
        cid[0..8].copy_from_slice(&dtid.to_le_bytes());
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            u64::MAX,
            SNAP_DLC,
            pkg.version,
            cid,
            &nodes,
            &man.files,
        );
        pending.push(PendingSnapshot {
            snap_type: SNAP_DLC,
            program_slot: None,
            version: pkg.version,
            root,
            logical_size,
            display_version: None,
            content_id: cid,
            addon_tid: Some(dtid),
            build_id: [0u8; 32],
            identity: ident,
            ctrl: None,
        });
        dlc_count += 1;
    }

    // Sibling program RomFS snapshots (e.g. Switch 1 Program 0 in a two-program Switch 2 Edition NUP)
    let mut nup_programs: Vec<(u64, u8)> = vec![(prog_id, 0u8)];
    for (&_sib_idx, &(sib_pid, sib_romfs_dir)) in &scan.sibling_romfs {
        let pslot = nup_programs.len() as u32;
        nup_programs.push((sib_pid, 1u8));
        let sib_label = format!("Packing sibling program {:016X} RomFS from NUP", sib_pid);
        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (rel, fi) in nup.collect_dir_files(sib_romfs_dir, "romfs", false)? {
            tree.insert(
                rel,
                InputSource::NupFile {
                    nup: nup.clone(),
                    file_idx: fi,
                },
            );
        }
        let root = man.add_tree_with_progress(
            tree,
            &sib_label,
            0.85,
            0.89,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            sib_pid,
            SNAP_BASE,
            0,
            [0u8; 16],
            &nodes,
            &man.files,
        );
        pending.push(PendingSnapshot {
            snap_type: SNAP_BASE,
            program_slot: Some(pslot),
            version: 0,
            root,
            logical_size,
            display_version: None,
            content_id: [0u8; 16],
            addon_tid: None,
            build_id: [0u8; 32],
            identity: ident,
            ctrl: None,
        });
    }

    let res = finalize_converted_nx(
        app_id,
        prog_id,
        &nup_programs,
        platform,
        pending,
        dlc_count,
        man,
        spec,
        &partial_nx_path,
        &out_path,
        job_started,
        &mut progress,
    )?;
    guard.1 = false;
    Ok(res)
}

fn convert_dump_to_nx<F>(
    folder: &Path,
    spec: &ConvertToNxSpec,
    job_started: Instant,
    mut progress: F,
) -> Result<ConvertToNxResult>
where
    F: FnMut(&NxProgressTick),
{
    use crate::nup_dump::{
        collect_host_dir_files, npdm_program_id, nso_build_id_from_slice,
        read_dump_optional_control, scan_dump_folder,
    };

    progress(&NxProgressTick::simple(
        "Scanning Dump Folder",
        0.04,
        job_started,
    ));
    let scan = scan_dump_folder(folder)?;
    let app_id = scan.app_id;
    let prog_id = scan.program_id;
    let platform: u8 = if (prog_id >> 56) == 0x04 { 2 } else { 1 };

    let out_path = PathBuf::from(&spec.out_nx_path);
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let parent_dir = out_path.parent().unwrap_or_else(|| Path::new("."));
    let out_fname = out_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("archive.nx");
    let partial_nx_path =
        parent_dir.join(format!(".{out_fname}.partial.{}.{nonce}", std::process::id()));
    struct PartialGuard(PathBuf, bool);
    impl Drop for PartialGuard {
        fn drop(&mut self) {
            if self.1 {
                let _ = fs::remove_file(&self.0);
            }
        }
    }
    let mut guard = PartialGuard(partial_nx_path.clone(), true);

    let mut man = NxWriterManifest::create(&partial_nx_path, 18, spec.compress_zstd)?;
    let mut pending: Vec<PendingSnapshot> = Vec::new();

    let base_romfs_dir = scan
        .base_dir
        .as_ref()
        .map(|b| b.join("romfs"))
        .filter(|p| p.is_dir());
    let emit_base_dir = scan.base_dir.as_ref().filter(|b| {
        b.join("exefs/main").is_file()
            && b.join("exefs/main.npdm").is_file()
            && b.join("romfs").is_dir()
    });

    let want_vers: Option<HashSet<u32>> = spec
        .include_versions
        .as_ref()
        .map(|v| v.iter().copied().collect());
    let selected_updates: Vec<(u32, &PathBuf)> = scan
        .update_dirs
        .iter()
        .filter(|(&ver, _)| want_vers.as_ref().map_or(true, |set| set.contains(&ver)))
        .map(|(&ver, p)| (ver, p))
        .collect();

    let want_dlcs: Option<HashSet<String>> = spec
        .include_dlc_ids
        .as_ref()
        .map(|v| v.iter().map(|s| s.trim().to_ascii_uppercase()).collect());
    let selected_dlcs: Vec<(u64, &PathBuf)> = scan
        .dlc_romfs_dirs
        .iter()
        .filter(|(&dtid, _)| {
            want_dlcs
                .as_ref()
                .map_or(true, |set| set.contains(&format!("{dtid:016X}")))
        })
        .map(|(&dtid, p)| (dtid, p))
        .collect();

    if emit_base_dir.is_none() && selected_updates.is_empty() {
        bail!(
            "{}: no base game or selected update version to pack",
            folder.display()
        );
    }

    let add_dump_version = |man: &mut NxWriterManifest,
                                ver_dir: &Path,
                                snap_type: u8,
                                version: u32,
                                label: &str,
                                f_start: f64,
                                f_end: f64,
                                progress: &mut F|
     -> Result<PendingSnapshot> {
        let exefs_dir = ver_dir.join("exefs");
        let main_path = exefs_dir.join("main");
        let npdm_path = exefs_dir.join("main.npdm");
        if !main_path.is_file() || !npdm_path.is_file() {
            bail!("{}: missing exefs/main or exefs/main.npdm", ver_dir.display());
        }
        let npdm_bytes = fs::read(&npdm_path)?;
        let pid = npdm_program_id(&npdm_bytes, &npdm_path.display().to_string())?;
        if pid != prog_id {
            bail!(
                "{}: program ID {pid:016X} != {prog_id:016X}",
                ver_dir.display()
            );
        }
        let romfs_dir = if ver_dir.join("romfs").is_dir() {
            ver_dir.join("romfs")
        } else if let Some(ref bd) = base_romfs_dir {
            bd.clone()
        } else {
            bail!("{}: missing romfs/ folder", ver_dir.display());
        };

        let mut main_head = [0u8; 0x60];
        let build_id = {
            let f = File::open(&main_path)?;
            if f.read_exact_at(&mut main_head, 0).is_ok() {
                nso_build_id_from_slice(&main_head)
            } else {
                [0u8; 32]
            }
        };
        let ctrl = read_dump_optional_control(ver_dir);

        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (rel, path, size) in collect_host_dir_files(&exefs_dir, "exefs", true)? {
            tree.insert(rel, InputSource::HostFile { path, size });
        }
        for (rel, path, size) in collect_host_dir_files(&romfs_dir, "romfs", false)? {
            tree.insert(rel, InputSource::HostFile { path, size });
        }

        let root = man.add_tree_with_progress(
            tree,
            label,
            f_start,
            f_end,
            job_started,
            progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            prog_id,
            snap_type,
            version,
            [0u8; 16],
            &nodes,
            &man.files,
        );
        Ok(PendingSnapshot {
            snap_type,
            program_slot: Some(0),
            version,
            root,
            logical_size,
            display_version: ctrl
                .as_ref()
                .map(|c| c.version.clone())
                .filter(|s| !s.is_empty()),
            content_id: [0u8; 16],
            addon_tid: None,
            build_id,
            identity: ident,
            ctrl,
        })
    };

    let dump_has_upds = !selected_updates.is_empty();
    let dump_has_dlcs = !selected_dlcs.is_empty();
    let dump_base_end = if !dump_has_upds && !dump_has_dlcs {
        0.88
    } else if !dump_has_upds {
        0.72
    } else {
        0.48
    };
    if let Some(bdir) = emit_base_dir {
        pending.push(add_dump_version(
            &mut man,
            bdir,
            SNAP_BASE,
            0,
            "Packing Base snapshot from Dump Folder",
            0.08,
            dump_base_end,
            &mut progress,
        )?);
    }

    let upd_snap_type = if emit_base_dir.is_some() {
        SNAP_UPDATE
    } else {
        SNAP_STANDALONE
    };
    let total_upds = selected_updates.len().max(1);
    let dump_upd_start = if emit_base_dir.is_some() { dump_base_end } else { 0.08 };
    let dump_upd_end = if dump_has_dlcs { 0.72 } else { 0.88 };
    for (ui, &(ver, udir)) in selected_updates.iter().enumerate() {
        let span = (dump_upd_end - dump_upd_start) / total_upds as f64;
        let u_start = dump_upd_start + span * ui as f64;
        let u_end = u_start + span;
        let label = format!(
            "Packing Update {} of {} from Dump Folder",
            ui + 1,
            selected_updates.len()
        );
        pending.push(add_dump_version(
            &mut man,
            udir,
            upd_snap_type,
            ver,
            &label,
            u_start,
            u_end,
            &mut progress,
        )?);
    }

    let mut dlc_count = 0usize;
    let total_dlcs = selected_dlcs.len().max(1);
    for (di, &(dtid, rdir)) in selected_dlcs.iter().enumerate() {
        let span = 0.16 / total_dlcs as f64;
        let d_start = 0.72 + span * di as f64;
        let d_end = d_start + span;
        let d_label = format!("Packing DLC {} of {} from Dump Folder", di + 1, selected_dlcs.len());
        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (rel, path, size) in collect_host_dir_files(rdir, "romfs", false)? {
            tree.insert(rel, InputSource::HostFile { path, size });
        }
        let root = man.add_tree_with_progress(
            tree,
            &d_label,
            d_start,
            d_end,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let mut cid = [0u8; 16];
        cid[0..8].copy_from_slice(&dtid.to_le_bytes());
        let ident = compute_snapshot_identity(
            platform,
            app_id,
            u64::MAX,
            SNAP_DLC,
            0,
            cid,
            &nodes,
            &man.files,
        );
        pending.push(PendingSnapshot {
            snap_type: SNAP_DLC,
            program_slot: None,
            version: 0,
            root,
            logical_size,
            display_version: None,
            content_id: cid,
            addon_tid: Some(dtid),
            build_id: [0u8; 32],
            identity: ident,
            ctrl: None,
        });
        dlc_count += 1;
    }

    let dump_programs = [(prog_id, 0u8)];
    let res = finalize_converted_nx(
        app_id,
        prog_id,
        &dump_programs,
        platform,
        pending,
        dlc_count,
        man,
        spec,
        &partial_nx_path,
        &out_path,
        job_started,
        &mut progress,
    )?;
    guard.1 = false;
    Ok(res)
}

// ---------- Enrich existing .nx archive (generation + 1, atomic rename) ----------

fn sha256_file_on_disk(path: &Path) -> Result<(u64, [u8; 32])> {
    use std::io::Read;
    let mut f = File::open(path).with_context(|| format!("open {}", path.display()))?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    let mut total = 0u64;
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
        total += n as u64;
    }
    Ok((total, h.finalize().into()))
}

fn read_active_catalog_raw(nx_path: &Path) -> Result<(Vec<u8>, u16, u64)> {
    let f = crate::io_at::open_shared_read(nx_path)?;
    let fsz = f.metadata()?.len();
    let mut best: Option<(u64, u16, Vec<u8>)> = None;
    for &at in &[0u64, NX_PAGE as u64] {
        let mut page = [0u8; NX_PAGE];
        if f.read_exact_at(&mut page, at).is_err() {
            continue;
        }
        if &page[0..4] != NX18_MAGIC && &page[0..4] != LEGACY_NX_MAGIC {
            continue;
        }
        let raw: [u8; HEADER_SIZE] = page[0..HEADER_SIZE].try_into().unwrap();
        let slot = NxHeaderSlot::parse(&raw);
        if !slot.header_crc_valid(&raw) || page[HEADER_SIZE..].iter().any(|&b| b != 0) {
            continue;
        }
        let Ok(seal) = Nx18Seal::from_slot(&slot) else {
            continue;
        };
        if slot.cat_size > 16 * MIB
            || slot.cat_off < NX_DATA_START
            || slot
                .cat_off
                .checked_add(slot.cat_size)
                .map_or(true, |end| end > fsz)
        {
            continue;
        }
        let mut cat = Vec::new();
        if cat.try_reserve_exact(slot.cat_size as usize).is_err() {
            continue;
        }
        cat.resize(slot.cat_size as usize, 0);
        if f.read_exact_at(&mut cat, slot.cat_off).is_err() {
            continue;
        }
        if let Some(ref s) = seal {
            if s.apply_at(slot.cat_off, &mut cat).is_err() {
                continue;
            }
        }
        if sha256_bytes(&cat) != slot.cat_sha {
            continue;
        }
        if let Some((g, _, ref best_cat)) = best {
            if slot.generation == g {
                if *best_cat != cat {
                    return Err(NxError::new(
                        "header",
                        "conflicting header slots with equal generation and differing catalogs",
                    )
                    .into());
                }
                continue;
            }
            if slot.generation > g {
                best = Some((slot.generation, slot.minor, cat));
            }
        } else {
            best = Some((slot.generation, slot.minor, cat));
        }
    }
    let (generation, minor, cat) =
        best.ok_or_else(|| NxError::new("header", "no valid header slot with matching catalog"))?;
    Ok((cat, minor, generation))
}

fn clone_existing_subtree(
    nx: &NxArchive,
    old_dir: u32,
    man: &mut NxWriterManifest,
    old_file_to_new: &mut HashMap<u32, u32>,
) -> Result<u32> {
    let new_d = man.dirs.len() as u32;
    man.dirs.push(Vec::new());
    let mut kids = Vec::new();
    for ent in nx.children(old_dir) {
        if ent.is_dir {
            let sub_d = clone_existing_subtree(nx, ent.target, man, old_file_to_new)?;
            kids.push((ent.name.clone(), true, sub_d));
        } else {
            let new_fid = if let Some(&nf) = old_file_to_new.get(&ent.target) {
                nf
            } else {
                let f = &nx.files[ent.target as usize];
                let block_ids = nx.refs[f.first_ref as usize..(f.first_ref + f.ref_count) as usize].to_vec();
                let nf = man.add_file(InputSource::ExistingRefs {
                    size: f.size,
                    chunk_log2: f.chunk_log2,
                    sha256: f.sha256,
                    block_ids,
                })?;
                old_file_to_new.insert(ent.target, nf);
                nf
            };
            kids.push((ent.name.clone(), false, new_fid));
        }
    }
    man.dirs[new_d as usize] = kids;
    Ok(new_d)
}

fn collect_existing_extra_files(
    nx: &NxArchive,
    root_dir: u32,
) -> BTreeMap<String, InputSource> {
    let mut out = BTreeMap::new();
    if root_dir == NX_NO {
        return out;
    }
    for (rel, old_fid) in collect_nx_dir_files(nx, root_dir) {
        let f = &nx.files[old_fid as usize];
        let block_ids = nx.refs[f.first_ref as usize..(f.first_ref + f.ref_count) as usize].to_vec();
        out.insert(
            rel,
            InputSource::ExistingRefs {
                size: f.size,
                chunk_log2: f.chunk_log2,
                sha256: f.sha256,
                block_ids,
            },
        );
    }
    out
}

pub fn enrich_nx_archive<F>(spec: &EnrichNxSpec, mut progress: F) -> Result<EnrichNxResult>
where
    F: FnMut(&str, f64),
{
    enrich_nx_archive_detailed(spec, |tick| {
        progress(&tick.summary_step(), tick.frac);
    })
}

pub fn enrich_nx_archive_detailed<F>(
    spec: &EnrichNxSpec,
    mut progress: F,
) -> Result<EnrichNxResult>
where
    F: FnMut(&NxProgressTick),
{
    use std::fs::OpenOptions;
    let job_started = Instant::now();
    let _ncz_cache_guard = crate::nx_archive::NczCacheGuard;

    if spec.nx_path.is_empty() {
        bail!("enrich_nx spec missing 'nx_path'");
    }
    let nx_path = PathBuf::from(&spec.nx_path);
    if !nx_path.is_file() {
        bail!("archive not found: {}", nx_path.display());
    }

    progress(&NxProgressTick::simple(
        "Opening existing .nx archive",
        0.05,
        job_started,
    ));
    let nx = NxArchive::open(&nx_path)?;
    let (old_cat, old_minor, active_gen) = read_active_catalog_raw(&nx_path)?;
    if nx.apps.is_empty() {
        bail!("existing .nx archive has no applications");
    }

    let existing_block_count = nx.blocks.len() as u64;
    let existing_data_end = if !nx.blocks.is_empty() {
        nx.data_end
    } else {
        NX_DATA_START
    };

    let parent_dir = nx_path.parent().unwrap_or_else(|| Path::new("."));
    let nx_fname = nx_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("archive.nx");
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let partial_nx_path =
        parent_dir.join(format!(".{nx_fname}.enrich.{}.{nonce}", std::process::id()));
    let scratch_dir = parent_dir.join(format!(".nx_enrich_tmp_{}_{nonce}", std::process::id()));

    struct EnrichGuard {
        partial: PathBuf,
        scratch: PathBuf,
        cleanup_partial: bool,
    }
    impl Drop for EnrichGuard {
        fn drop(&mut self) {
            if self.cleanup_partial {
                let _ = fs::remove_file(&self.partial);
            }
            let _ = fs::remove_dir_all(&self.scratch);
        }
    }
    let mut guard = EnrichGuard {
        partial: partial_nx_path.clone(),
        scratch: scratch_dir.clone(),
        cleanup_partial: true,
    };

    progress(&NxProgressTick::simple(
        "Staging copy-on-write clone",
        0.08,
        job_started,
    ));
    if !crate::ffi::mac_clonefile(&nx_path, &partial_nx_path) {
        copy_file_with_progress(
            &nx_path,
            &partial_nx_path,
            "Staging archive copy",
            0.08,
            0.24,
            job_started,
            &mut progress,
        )?;
    }

    let mut stage_file = OpenOptions::new()
        .read(true)
        .write(true)
        .open(&partial_nx_path)
        .with_context(|| format!("open {}", partial_nx_path.display()))?;

    // Reuse existing N18C seal so existing data blocks stay zero-copy (APFS clonefile);
    // if upgrading a legacy unsealed NXAR archive, generate a fresh N18C seal and
    // seal the existing [NX_DATA_START..existing_data_end) region in-place.
    let out_seal = if let Some(ref existing_seal) = nx.seal {
        existing_seal.clone()
    } else {
        let fresh = Nx18Seal::generate()?;
        if existing_data_end > NX_DATA_START {
            let total_seal = existing_data_end - NX_DATA_START;
            let seal_started = Instant::now();
            let mut last_seal_emit = Instant::now();
            let mut off = NX_DATA_START;
            let mut buf = vec![0u8; 4 << 20];
            while off < existing_data_end {
                let take = ((existing_data_end - off) as usize).min(buf.len());
                stage_file.read_exact_at(&mut buf[..take], off)?;
                fresh.apply_at(off, &mut buf[..take])?;
                stage_file.write_all_at(&buf[..take], off)?;
                off += take as u64;
                if last_seal_emit.elapsed() >= Duration::from_millis(200) || off >= existing_data_end {
                    last_seal_emit = Instant::now();
                    let done = off - NX_DATA_START;
                    let sub = (done as f64 / total_seal.max(1) as f64).clamp(0.0, 1.0);
                    let elapsed = seal_started.elapsed().as_secs_f64();
                    let rate_bps = (elapsed >= 0.05 && done > 0).then(|| (done as f64 / elapsed) as u64);
                    let eta_secs = rate_bps.and_then(|r| {
                        (r > 0 && total_seal > done).then(|| (total_seal - done) as f64 / r as f64)
                    });
                    progress(&NxProgressTick {
                        step: "Sealing N18C payload".to_string(),
                        frac: 0.24 + 0.10 * sub,
                        done_bytes: Some(done),
                        total_bytes: Some(total_seal),
                        rate_bps,
                        eta_secs,
                        elapsed_secs: job_started.elapsed().as_secs_f64(),
                        unique_blocks: existing_block_count,
                        dedup_saved_bytes: 0,
                        note: None,
                    });
                }
            }
        }
        fresh
    };
    stage_file.seek(SeekFrom::Start(existing_data_end))?;

    let chunk_log2: u8 = nx
        .files
        .first()
        .map(|f| f.chunk_log2)
        .filter(|&l| (16..=20).contains(&l))
        .unwrap_or(18);

    #[cfg(all(has_zstd, not(target_os = "ios")))]
    let cctx = if spec.compress_zstd {
        Some(crate::ffi::ZstdCCtx::new()?)
    } else {
        None
    };

    // Index existing files by (size, sha256) so identical incoming files reuse block refs without re-writing.
    let mut existing_file_refs: HashMap<(u64, [u8; 32]), (u8, Vec<u32>)> = HashMap::new();
    let mut dedup: HashMap<([u8; 32], u32), u32> = HashMap::new();
    for f in &nx.files {
        let block_ids =
            nx.refs[f.first_ref as usize..(f.first_ref + f.ref_count) as usize].to_vec();
        if f.ref_count == 1 && block_ids.len() == 1 {
            dedup.entry((f.sha256, f.size as u32)).or_insert(block_ids[0]);
        }
        existing_file_refs
            .entry((f.size, f.sha256))
            .or_insert((f.chunk_log2, block_ids));
    }

    let mut man = NxWriterManifest {
        chunk_log2,
        compress_zstd: spec.compress_zstd,
        seal: out_seal,
        seal_scratch: Vec::new(),
        writer: BufWriter::with_capacity(4 << 20, stage_file),
        data_pos: existing_data_end,
        blocks: nx.blocks.clone(),
        integrity: nx.integrity.clone(),
        dedup,
        dedup_saved_bytes: 0,
        zstd_used: nx.blocks.iter().any(|b| b.codec == 1),
        #[cfg(all(has_zstd, not(target_os = "ios")))]
        cctx,
        dirs: Vec::new(),
        files: Vec::new(),
        refs: Vec::new(),
    };

    // 1. Copy all existing snapshot trees (preserving existing block refs & disjointness)
    let mut old_file_to_new_snap: HashMap<u32, u32> = HashMap::new();
    let mut new_snap_roots: Vec<u32> = Vec::with_capacity(nx.snapshots.len());
    for s in &nx.snapshots {
        let nr = clone_existing_subtree(&nx, s.root, &mut man, &mut old_file_to_new_snap)?;
        new_snap_roots.push(nr);
    }

    // Copy any source resource directories (NX 0.3)
    let mut res_dir_remap: HashMap<u32, u32> = HashMap::new();
    for &(_, old_rd) in &nx.resource_dirs {
        let mut old_res_file_map: HashMap<u32, u32> = HashMap::new();
        let nr = clone_existing_subtree(&nx, old_rd, &mut man, &mut old_res_file_map)?;
        res_dir_remap.insert(old_rd, nr);
    }

    // Reconstruct mutable app/program/snapshot records from existing archive
    struct MutableSnap {
        old_index: Option<usize>,
        app_index: usize,
        program: u32,
        snap_type: u8,
        flags: u8,
        version: u32,
        root: u32,
        logical_size: u64,
        display_version_ref: (u32, u32),
        display_version_str: Option<String>,
        content_id: [u8; 16],
        _first_dep: u32,
        ndeps: u32,
        identity: [u8; 32],
        build_id: [u8; 32],
    }

    let snap_off_old = read_u64(&old_cat, 64) as usize;
    let pool_off_old = read_u64(&old_cat, 96) as usize;
    let pool_size_old = read_u64(&old_cat, 104) as usize;
    let mut str_pool = old_cat[pool_off_old..pool_off_old + pool_size_old].to_vec();
    let mut str_map: HashMap<Vec<u8>, u32> = HashMap::new();
    let mut sref = |opt: Option<&str>| -> (u32, u32) {
        let Some(s) = opt.filter(|s| !s.is_empty()) else {
            return (NX_NO, 0);
        };
        let b = s.as_bytes();
        let off = match str_map.get(b) {
            Some(&o) => o,
            None => {
                let o = str_pool.len() as u32;
                str_pool.extend_from_slice(b);
                str_map.insert(b.to_vec(), o);
                o
            }
        };
        (off, b.len() as u32)
    };

    let mut mut_snaps: Vec<MutableSnap> = Vec::with_capacity(nx.snapshots.len());
    for (i, s) in nx.snapshots.iter().enumerate() {
        let sr = &old_cat[snap_off_old + i * SNAPSHOT_SIZE..snap_off_old + (i + 1) * SNAPSHOT_SIZE];
        let dv_off = read_u32(sr, 24);
        let dv_len = read_u32(sr, 28);
        mut_snaps.push(MutableSnap {
            old_index: Some(i),
            app_index: s.app_index,
            program: s.program,
            snap_type: s.snap_type,
            flags: s.flags,
            version: s.version,
            root: new_snap_roots[i],
            logical_size: s.logical_size,
            display_version_ref: (dv_off, dv_len),
            display_version_str: None,
            content_id: s.content_id,
            _first_dep: s.first_dep,
            ndeps: s.ndeps,
            identity: s.identity,
            build_id: s.build_id,
        });
    }

    // 2. Optionally append new update/DLC snapshots (when requested)
    let has_new_pkgs = spec.add_update_paths.iter().any(|s| !s.trim().is_empty())
        || spec.add_dlc_paths.iter().any(|s| !s.trim().is_empty());
    let mut keys = if has_new_pkgs {
        fs::create_dir_all(&scratch_dir)?;
        if let Some(kp) = spec.prod_keys_path.as_deref().filter(|s| !s.trim().is_empty()) {
            let p = Path::new(kp);
            if p.is_file() {
                ProdKeys::from_file(p)?
            } else {
                ProdKeys::default()
            }
        } else {
            ProdKeys::default()
        }
    } else {
        ProdKeys::default()
    };

    let primary_app = &nx.apps[0];
    let primary_app_id = primary_app.id;
    let primary_platform = primary_app.platform;
    let primary_prog_idx = nx
        .primary_program_of(primary_app)
        .map(|p| p.index as u32)
        .unwrap_or(0);
    let primary_prog_id = nx
        .primary_program_of(primary_app)
        .map(|p| p.id)
        .unwrap_or(primary_app_id);

    let total_enr_upds = spec.add_update_paths.iter().filter(|s| !s.trim().is_empty()).count();
    let mut enr_upd_idx = 0usize;
    for (ui, up) in spec.add_update_paths.iter().enumerate() {
        let trimmed = up.trim();
        if trimmed.is_empty() {
            continue;
        }
        let u_span = 0.14 / total_enr_upds.max(1) as f64;
        let u_start = 0.34 + u_span * enr_upd_idx as f64;
        let u_end = u_start + u_span;
        enr_upd_idx += 1;
        let u_label = format!("Appending update snapshot {} of {}", enr_upd_idx, total_enr_upds);
        progress(&NxProgressTick::simple(&u_label, u_start, job_started));
        let upkg = open_package(Path::new(trimmed), &mut keys, &scratch_dir, &format!("enr_u{ui}"))?;
        let upd_prog = upkg
            .ncas
            .iter()
            .find(|n| n.content_type == 0 && (n.title_id == primary_prog_id || n.title_id == (primary_prog_id | 0x800)))
            .or_else(|| upkg.ncas.iter().find(|n| n.content_type == 0))
            .ok_or_else(|| anyhow!("no Program NCA in update {trimmed}{}", upkg.err_summary()))?;
        let upd_ver = upkg
            .ncas
            .iter()
            .filter(|n| n.content_type == 1)
            .filter_map(|m| parse_cnmt_from_nca(m).ok())
            .find(|c| c.meta_type == 0x81)
            .map(|c| c.version)
            .unwrap_or_else(|| {
                mut_snaps
                    .iter()
                    .filter(|s| s.app_index == 0 && s.snap_type != SNAP_DLC)
                    .map(|s| s.version)
                    .max()
                    .unwrap_or(0)
                    .saturating_add(65536)
            });
        let upd_ctrl = upkg
            .ncas
            .iter()
            .find(|n| n.content_type == 2)
            .and_then(|c| read_control_nca(c).ok());
        let (upd_exefs, upd_bid) = read_exefs_from_prog(upd_prog)?;
        let upd_key = (0usize, primary_prog_idx, SNAP_UPDATE, upd_ver, [0u8; 16], upd_bid);
        if mut_snaps.iter().any(|s| {
            (s.app_index, s.program, s.snap_type, s.version, s.content_id, s.build_id) == upd_key
        }) {
            continue;
        }
        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        for (name, bytes) in upd_exefs {
            tree.insert(format!("exefs/{name}"), InputSource::Memory(bytes));
        }
        if let Some(upd_sec) = upd_prog.find_section_by_fs_type(0) {
            if upd_sec.reloc.is_some() {
                bail!("update {trimmed} uses BKTR delta patching which requires the base NCA; re-pack with convert_archives_to_nx");
            }
            let ust = upd_prog.open_section_data(upd_sec)?;
            for sf in enumerate_switch_romfs(ust.as_ref())? {
                tree.insert(
                    format!("romfs/{}", sf.path),
                    InputSource::StorageRange {
                        storage: ust.clone(),
                        offset: sf.ivfc_offset,
                        size: sf.size,
                    },
                );
            }
        }
        let root = man.add_tree_with_progress(
            tree,
            &u_label,
            u_start,
            u_end,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let ident = compute_snapshot_identity(
            primary_platform,
            primary_app_id,
            primary_prog_id,
            SNAP_UPDATE,
            upd_ver,
            [0u8; 16],
            &nodes,
            &man.files,
        );
        mut_snaps.push(MutableSnap {
            old_index: None,
            app_index: 0,
            program: primary_prog_idx,
            snap_type: SNAP_UPDATE,
            flags: if upd_bid != [0u8; 32] { 1 } else { 0 },
            version: upd_ver,
            root,
            logical_size,
            display_version_ref: (NX_NO, 0),
            display_version_str: upd_ctrl.and_then(|c| (!c.version.is_empty()).then_some(c.version)),
            content_id: [0u8; 16],
            _first_dep: 0,
            ndeps: 0,
            identity: ident,
            build_id: upd_bid,
        });
    }

    let total_enr_dlcs = spec.add_dlc_paths.iter().filter(|s| !s.trim().is_empty()).count();
    let mut enr_dlc_idx = 0usize;
    for (di, dp) in spec.add_dlc_paths.iter().enumerate() {
        let trimmed = dp.trim();
        if trimmed.is_empty() {
            continue;
        }
        let d_span = 0.12 / total_enr_dlcs.max(1) as f64;
        let d_start = 0.48 + d_span * enr_dlc_idx as f64;
        let d_end = d_start + d_span;
        enr_dlc_idx += 1;
        let d_label = format!("Appending DLC snapshot {} of {}", enr_dlc_idx, total_enr_dlcs);
        progress(&NxProgressTick::simple(&d_label, d_start, job_started));
        let dpkg = open_package(Path::new(trimmed), &mut keys, &scratch_dir, &format!("enr_d{di}"))?;
        let cnmt_info = dpkg
            .ncas
            .iter()
            .find(|n| n.content_type == 1)
            .and_then(|m| parse_cnmt_from_nca(m).ok());
        let data_nca = dpkg
            .ncas
            .iter()
            .find(|n| n.content_type == 4 || n.content_type == 5)
            .ok_or_else(|| anyhow!("no Data/PublicData NCA in DLC {trimmed}{}", dpkg.err_summary()))?;
        let raw_dlc_tid = cnmt_info
            .as_ref()
            .filter(|c| c.meta_type == 0x82 && c.title_id != 0)
            .map(|c| c.title_id)
            .unwrap_or(data_nca.title_id);
        let dlc_ver = cnmt_info.map(|c| c.version).unwrap_or(0);
        let mut cid = [0u8; 16];
        cid[0..8].copy_from_slice(&raw_dlc_tid.to_le_bytes());
        let dlc_key = (0usize, NX_NO, SNAP_DLC, dlc_ver, cid, [0u8; 32]);
        if mut_snaps.iter().any(|s| {
            (s.app_index, s.program, s.snap_type, s.version, s.content_id, s.build_id) == dlc_key
        }) {
            continue;
        }
        let mut tree: BTreeMap<String, InputSource> = BTreeMap::new();
        if let Some((st, files)) = read_romfs_entries(data_nca)? {
            for sf in files {
                tree.insert(
                    format!("romfs/{}", sf.path),
                    InputSource::StorageRange {
                        storage: st.clone(),
                        offset: sf.ivfc_offset,
                        size: sf.size,
                    },
                );
            }
        }
        let root = man.add_tree_with_progress(
            tree,
            &d_label,
            d_start,
            d_end,
            job_started,
            &mut progress,
        )?;
        let nodes = man.identity_nodes(root);
        let logical_size: u64 = nodes
            .iter()
            .filter(|(_, k, _)| *k == 2)
            .map(|(_, _, t)| man.files[*t].size)
            .sum();
        let ident = compute_snapshot_identity(
            primary_platform,
            primary_app_id,
            u64::MAX,
            SNAP_DLC,
            dlc_ver,
            cid,
            &nodes,
            &man.files,
        );
        mut_snaps.push(MutableSnap {
            old_index: None,
            app_index: 0,
            program: NX_NO,
            snap_type: SNAP_DLC,
            flags: 2,
            version: dlc_ver,
            root,
            logical_size,
            display_version_ref: (NX_NO, 0),
            display_version_str: None,
            content_id: cid,
            _first_dep: 0,
            ndeps: 0,
            identity: ident,
            build_id: [0u8; 32],
        });
    }

    // 3. Build fresh, strictly disjoint extra_root tree (existing extra files merged with extra_tree_dir)
    progress(&NxProgressTick::simple(
        "Indexing playable payload",
        0.60,
        job_started,
    ));
    let mut merged_extra: BTreeMap<String, InputSource> =
        collect_existing_extra_files(&nx, nx.extra_root);
    let mut incoming_count = 0usize;
    if let Some(extra_dir_str) = spec.extra_tree_dir.as_deref().filter(|s| !s.trim().is_empty()) {
        let extra_dir = Path::new(extra_dir_str);
        if extra_dir.is_dir() {
            let incoming = collect_extra_tree_files(extra_dir)?;
            let incoming_total_bytes: u64 = incoming
                .values()
                .map(|src| match src {
                    InputSource::HostFile { size, .. } => *size,
                    InputSource::Memory(b) => b.len() as u64,
                    _ => 0,
                })
                .fold(0u64, u64::saturating_add);
            let mut indexed_bytes = 0u64;
            let idx_started = Instant::now();
            let mut last_idx_emit = Instant::now();
            for (rel, src) in incoming {
                incoming_count += 1;
                let final_src = match src {
                    InputSource::HostFile { path, size: _ } => {
                        let (actual_sz, sha) = sha256_file_on_disk(&path)?;
                        indexed_bytes = indexed_bytes.saturating_add(actual_sz);
                        if last_idx_emit.elapsed() >= Duration::from_millis(200) {
                            last_idx_emit = Instant::now();
                            let sub = if incoming_total_bytes > 0 {
                                (indexed_bytes as f64 / incoming_total_bytes as f64).clamp(0.0, 1.0)
                            } else {
                                1.0
                            };
                            let el = idx_started.elapsed().as_secs_f64();
                            let rate = (el >= 0.05 && indexed_bytes > 0)
                                .then(|| (indexed_bytes as f64 / el) as u64);
                            progress(&NxProgressTick {
                                step: "Indexing playable payload".to_string(),
                                frac: 0.60 + 0.12 * sub,
                                done_bytes: (incoming_total_bytes > 0).then_some(indexed_bytes),
                                total_bytes: (incoming_total_bytes > 0).then_some(incoming_total_bytes),
                                rate_bps: rate,
                                eta_secs: None,
                                elapsed_secs: job_started.elapsed().as_secs_f64(),
                                unique_blocks: man.blocks.len() as u64,
                                dedup_saved_bytes: man.dedup_saved_bytes,
                                note: Some(rel.clone()),
                            });
                        }
                        if let Some((cl2, block_ids)) = existing_file_refs.get(&(actual_sz, sha)) {
                            man.dedup_saved_bytes += actual_sz;
                            InputSource::ExistingRefs {
                                size: actual_sz,
                                chunk_log2: *cl2,
                                sha256: sha,
                                block_ids: block_ids.clone(),
                            }
                        } else {
                            InputSource::HostFile { path, size: actual_sz }
                        }
                    }
                    other => other,
                };
                merged_extra.insert(rel, final_src);
            }
        }
    }
    let mut pso_seed_rows = 0usize;
    let mut pso_added_rows = 0usize;
    if let Some(pso_path_str) = spec
        .pso_seed_tsv_path
        .as_deref()
        .filter(|s| !s.trim().is_empty())
    {
        let pso_path = Path::new(pso_path_str);
        let incoming_bytes =
            fs::read(pso_path).with_context(|| format!("read pso_seed_tsv_path {}", pso_path.display()))?;
        let incoming_text = String::from_utf8(incoming_bytes)
            .with_context(|| format!("{}: PSO seed TSV is not valid UTF-8", pso_path.display()))?;
        let existing_text = if nx.extra_root != NX_NO {
            if let Some((false, fid)) = nx.find_path(nx.extra_root, crate::pso_seed::PSO_SEED_NX_PATH) {
                let eb = nx.read_file(fid, true)?;
                String::from_utf8(eb).context("existing nx18_pso/pso_user.tsv is not valid UTF-8")?
            } else {
                String::new()
            }
        } else {
            String::new()
        };
        let (merged, total, added) =
            crate::pso_seed::validate_and_merge_pso_tsv(&existing_text, &incoming_text)?;
        merged_extra.insert(
            crate::pso_seed::PSO_SEED_NX_PATH.to_string(),
            InputSource::Memory(merged.into_bytes()),
        );
        pso_seed_rows = total;
        pso_added_rows = added;
    }

    let extra_file_count = merged_extra.len();
    let _ = incoming_count;
    let new_extra_root = if !merged_extra.is_empty() {
        Some(man.add_tree_with_progress(
            merged_extra,
            "Writing playable payload",
            0.72,
            0.89,
            job_started,
            &mut progress,
        )?)
    } else {
        None
    };

    // 4. Sort snapshots cleanly & build old->new index maps
    let nprogs = nx.programs.len();
    mut_snaps.sort_by_key(|s| {
        (
            s.app_index,
            if s.program == NX_NO {
                nprogs
            } else {
                s.program as usize
            },
            s.snap_type,
            s.version,
            s.content_id,
            s.build_id,
        )
    });

    let mut old_snap_to_new: HashMap<usize, u32> = HashMap::new();
    for (ni, s) in mut_snaps.iter().enumerate() {
        if let Some(oi) = s.old_index {
            old_snap_to_new.insert(oi, ni as u32);
        }
    }

    // Read existing Catalog tables to preserve verbatim (apps, programs, localized, deps, exts)
    let napps = read_u32(&old_cat, 20) as usize;
    let nlocal = read_u32(&old_cat, 32) as usize;
    let ndeps = read_u32(&old_cat, 36) as usize;
    let nexts = read_u32(&old_cat, 40) as usize;
    let app_off_old = read_u64(&old_cat, 48) as usize;
    let prog_off_old = read_u64(&old_cat, 56) as usize;
    let local_off_old = read_u64(&old_cat, 72) as usize;
    let dep_off_old = read_u64(&old_cat, 80) as usize;
    let ext_off_old = read_u64(&old_cat, 88) as usize;

    let mut app_rows = Vec::with_capacity(napps * APP_SIZE);
    for ai in 0..napps {
        let mut r: [u8; APP_SIZE] = old_cat[app_off_old + ai * APP_SIZE..app_off_old + (ai + 1) * APP_SIZE]
            .try_into()
            .unwrap();
        let first_s = mut_snaps
            .iter()
            .position(|s| s.app_index == ai)
            .unwrap_or(0) as u32;
        let cnt_s = mut_snaps.iter().filter(|s| s.app_index == ai).count() as u32;
        let has_base = mut_snaps.iter().any(|s| s.app_index == ai && s.snap_type == SNAP_BASE);
        let has_dlc = mut_snaps.iter().any(|s| s.app_index == ai && s.snap_type == SNAP_DLC);
        r[9] = (if has_base { 1 } else { 0 }) | (if has_dlc { 2 } else { 0 });
        r[20..24].copy_from_slice(&first_s.to_le_bytes());
        r[24..28].copy_from_slice(&cnt_s.to_le_bytes());
        let old_meta = read_u32(&r, 68);
        if old_meta != NX_NO {
            let new_meta = *old_snap_to_new.get(&(old_meta as usize)).unwrap_or(&old_meta);
            r[68..72].copy_from_slice(&new_meta.to_le_bytes());
        }
        app_rows.extend_from_slice(&r);
    }

    let mut prog_rows = Vec::with_capacity(nprogs * PROGRAM_SIZE);
    for pi in 0..nprogs {
        let mut r: [u8; PROGRAM_SIZE] = old_cat
            [prog_off_old + pi * PROGRAM_SIZE..prog_off_old + (pi + 1) * PROGRAM_SIZE]
            .try_into()
            .unwrap();
        let first_s = mut_snaps
            .iter()
            .position(|s| s.program == pi as u32)
            .unwrap_or(0) as u32;
        let cnt_s = mut_snaps.iter().filter(|s| s.program == pi as u32).count() as u32;
        r[32..36].copy_from_slice(&first_s.to_le_bytes());
        r[36..40].copy_from_slice(&cnt_s.to_le_bytes());
        prog_rows.extend_from_slice(&r);
    }

    let local_rows = if nlocal > 0 {
        old_cat[local_off_old..local_off_old + nlocal * LOCAL_SIZE].to_vec()
    } else {
        Vec::new()
    };
    let dep_rows = if ndeps > 0 {
        old_cat[dep_off_old..dep_off_old + ndeps * DEPEND_SIZE].to_vec()
    } else {
        Vec::new()
    };

    // Preserve old extensions (remapping snapshot/resource indices), replacing EXT_EXTRA
    let mut ext_rows: Vec<(u32, u32, u16, u32, Vec<u8>)> = Vec::new();
    for ei in 0..nexts {
        let er = &old_cat[ext_off_old + ei * EXT_SIZE..ext_off_old + (ei + 1) * EXT_SIZE];
        let type_id = read_u32(er, 0);
        let eflags = read_u32(er, 4);
        let okind = read_u16(er, 8);
        let oidx = read_u32(er, 12);
        let p_off = read_u64(er, 16) as usize;
        let p_size = read_u64(er, 24) as usize;
        if type_id == EXT_EXTRA {
            continue;
        }
        let mut payload = old_cat[p_off..p_off + p_size].to_vec();
        let new_oidx = if okind == 3 {
            *old_snap_to_new.get(&(oidx as usize)).unwrap_or(&oidx)
        } else {
            oidx
        };
        if type_id == EXT_HISTORY && payload.len() >= 24 {
            let nrec = read_u32(&payload, 8) as usize;
            let mut entries: Vec<(u32, Vec<u8>)> = Vec::with_capacity(nrec);
            for ri in 0..nrec {
                let off = 24 + ri * HISTORY_ROW_SIZE;
                let old_si = read_u32(&payload, off) as usize;
                let new_si = *old_snap_to_new.get(&old_si).unwrap_or(&(old_si as u32));
                let mut row = payload[off..off + HISTORY_ROW_SIZE].to_vec();
                row[0..4].copy_from_slice(&new_si.to_le_bytes());
                entries.push((new_si, row));
            }
            entries.sort_by_key(|(si, _)| *si);
            for (ri, (_, row)) in entries.into_iter().enumerate() {
                let off = 24 + ri * HISTORY_ROW_SIZE;
                payload[off..off + HISTORY_ROW_SIZE].copy_from_slice(&row);
            }
        } else if type_id == EXT_NATIVE && payload.len() >= 16 {
            let nrec = read_u32(&payload, 8) as usize;
            let mut entries: Vec<(u32, Vec<u8>)> = Vec::with_capacity(nrec);
            for ri in 0..nrec {
                let off = 16 + ri * 16;
                let old_si = read_u32(&payload, off) as usize;
                let new_si = *old_snap_to_new.get(&old_si).unwrap_or(&(old_si as u32));
                let mut row = payload[off..off + 16].to_vec();
                row[0..4].copy_from_slice(&new_si.to_le_bytes());
                entries.push((new_si, row));
            }
            entries.sort_by_key(|(si, _)| *si);
            for (ri, (_, row)) in entries.into_iter().enumerate() {
                let off = 16 + ri * 16;
                payload[off..off + 16].copy_from_slice(&row);
            }
        } else if type_id == EXT_RESOURCES && payload.len() >= 16 {
            let nrec = read_u32(&payload, 8) as usize;
            let mut entries: Vec<(u32, u32)> = Vec::with_capacity(nrec);
            for ri in 0..nrec {
                let off = 16 + ri * 8;
                let kind = read_u32(&payload, off);
                let old_rd = read_u32(&payload, off + 4);
                let new_rd = *res_dir_remap.get(&old_rd).unwrap_or(&old_rd);
                entries.push((kind, new_rd));
            }
            entries.sort();
            for (ri, (kind, rd)) in entries.into_iter().enumerate() {
                let off = 16 + ri * 8;
                payload[off..off + 4].copy_from_slice(&kind.to_le_bytes());
                payload[off + 4..off + 8].copy_from_slice(&rd.to_le_bytes());
            }
        }
        ext_rows.push((type_id, eflags, okind, new_oidx, payload));
    }
    if let Some(er) = new_extra_root {
        ext_rows.push((EXT_EXTRA, 0, 0, NX_NO, build_nxex_payload(er)));
    }
    ext_rows.sort_by_key(|e| (e.0, e.2, e.3));

    // Encode updated Snapshot rows
    let mut snap_rows = Vec::with_capacity(mut_snaps.len() * SNAPSHOT_SIZE);
    let mut dcur = 0u32;
    for s in &mut_snaps {
        let dv_ref = if s.display_version_str.is_some() {
            sref(s.display_version_str.as_deref())
        } else {
            s.display_version_ref
        };
        let mut r = [0u8; SNAPSHOT_SIZE];
        r[0..4].copy_from_slice(&s.program.to_le_bytes());
        r[4] = s.snap_type;
        r[5] = s.flags;
        r[8..12].copy_from_slice(&s.version.to_le_bytes());
        r[12..16].copy_from_slice(&s.root.to_le_bytes());
        r[16..24].copy_from_slice(&s.logical_size.to_le_bytes());
        r[24..28].copy_from_slice(&dv_ref.0.to_le_bytes());
        r[28..32].copy_from_slice(&dv_ref.1.to_le_bytes());
        r[32..48].copy_from_slice(&s.content_id);
        r[48..52].copy_from_slice(&dcur.to_le_bytes());
        r[52..56].copy_from_slice(&s.ndeps.to_le_bytes());
        r[56..88].copy_from_slice(&s.identity);
        r[88..120].copy_from_slice(&s.build_id);
        snap_rows.extend_from_slice(&r);
        dcur += s.ndeps;
    }

    // Encode new Catalog
    let mut cur = CATALOG_SIZE;
    let app_off = align_up_usize(cur, 8);
    cur = app_off + app_rows.len();
    let prog_off = if !prog_rows.is_empty() {
        cur = align_up_usize(cur, 8);
        let o = cur;
        cur += prog_rows.len();
        o
    } else {
        0
    };
    let snap_off = align_up_usize(cur, 8);
    cur = snap_off + snap_rows.len();
    let local_off = if !local_rows.is_empty() {
        cur = align_up_usize(cur, 8);
        let o = cur;
        cur += local_rows.len();
        o
    } else {
        0
    };
    let dep_off = if !dep_rows.is_empty() {
        cur = align_up_usize(cur, 8);
        let o = cur;
        cur += dep_rows.len();
        o
    } else {
        0
    };
    let ext_off = if !ext_rows.is_empty() {
        cur = align_up_usize(cur, 8);
        let o = cur;
        cur += ext_rows.len() * EXT_SIZE;
        o
    } else {
        0
    };
    let pool_off = align_up_usize(cur, 8);
    cur = pool_off + str_pool.len();
    let mut ext_pay_offs = Vec::with_capacity(ext_rows.len());
    for e in &ext_rows {
        cur = align_up_usize(cur, 8);
        ext_pay_offs.push(cur);
        cur += e.4.len();
    }
    let mut cat = vec![0u8; cur];
    cat[app_off..app_off + app_rows.len()].copy_from_slice(&app_rows);
    if !prog_rows.is_empty() {
        cat[prog_off..prog_off + prog_rows.len()].copy_from_slice(&prog_rows);
    }
    cat[snap_off..snap_off + snap_rows.len()].copy_from_slice(&snap_rows);
    if !local_rows.is_empty() {
        cat[local_off..local_off + local_rows.len()].copy_from_slice(&local_rows);
    }
    if !dep_rows.is_empty() {
        cat[dep_off..dep_off + dep_rows.len()].copy_from_slice(&dep_rows);
    }
    for (i, (e, &poff)) in ext_rows.iter().zip(ext_pay_offs.iter()).enumerate() {
        let er = ext_off + i * EXT_SIZE;
        cat[er..er + 4].copy_from_slice(&e.0.to_le_bytes());
        cat[er + 4..er + 8].copy_from_slice(&e.1.to_le_bytes());
        cat[er + 8..er + 10].copy_from_slice(&e.2.to_le_bytes());
        cat[er + 12..er + 16].copy_from_slice(&e.3.to_le_bytes());
        cat[er + 16..er + 24].copy_from_slice(&(poff as u64).to_le_bytes());
        cat[er + 24..er + 32].copy_from_slice(&(e.4.len() as u64).to_le_bytes());
        cat[poff..poff + e.4.len()].copy_from_slice(&e.4);
    }
    cat[pool_off..pool_off + str_pool.len()].copy_from_slice(&str_pool);

    let cat_len = cat.len() as u64;
    cat[0..4].copy_from_slice(b"NXCT");
    cat[4..6].copy_from_slice(&1u16.to_le_bytes());
    cat[6..8].copy_from_slice(&128u16.to_le_bytes());
    cat[8..16].copy_from_slice(&cat_len.to_le_bytes());
    cat[20..24].copy_from_slice(&(napps as u32).to_le_bytes());
    cat[24..28].copy_from_slice(&(nprogs as u32).to_le_bytes());
    cat[28..32].copy_from_slice(&(mut_snaps.len() as u32).to_le_bytes());
    cat[32..36].copy_from_slice(&(nlocal as u32).to_le_bytes());
    cat[36..40].copy_from_slice(&(ndeps as u32).to_le_bytes());
    cat[40..44].copy_from_slice(&(ext_rows.len() as u32).to_le_bytes());
    cat[48..56].copy_from_slice(&(app_off as u64).to_le_bytes());
    cat[56..64].copy_from_slice(&(prog_off as u64).to_le_bytes());
    cat[64..72].copy_from_slice(&(snap_off as u64).to_le_bytes());
    cat[72..80].copy_from_slice(&(local_off as u64).to_le_bytes());
    cat[80..88].copy_from_slice(&(dep_off as u64).to_le_bytes());
    cat[88..96].copy_from_slice(&(ext_off as u64).to_le_bytes());
    cat[96..104].copy_from_slice(&(pool_off as u64).to_le_bytes());
    cat[104..112].copy_from_slice(&(str_pool.len() as u64).to_le_bytes());

    // Read existing Media region verbatim (unsealed if source cart is N18C)
    let media_region = if !nx.media_records.is_empty() {
        let f = crate::io_at::open_shared_read(&nx_path)?;
        let fsz = f.metadata()?.len();
        let mut best: Option<(u64, u64, u64)> = None;
        for &at in &[0u64, NX_PAGE as u64] {
            let mut page = [0u8; NX_PAGE];
            if f.read_exact_at(&mut page, at).is_err() {
                continue;
            }
            if &page[0..4] != NX18_MAGIC && &page[0..4] != LEGACY_NX_MAGIC {
                continue;
            }
            let raw: [u8; HEADER_SIZE] = page[0..HEADER_SIZE].try_into().unwrap();
            let slot = NxHeaderSlot::parse(&raw);
            if slot.header_crc_valid(&raw)
                && slot.generation == active_gen
                && slot.media_size > 0
                && slot.media_size <= 64 * MIB
                && slot
                    .media_off
                    .checked_add(slot.media_size)
                    .map_or(false, |end| end <= fsz)
            {
                best = Some((slot.media_off, slot.media_size, slot.generation));
                break;
            }
        }
        if let Some((moff, msz, _)) = best {
            let mut buf = Vec::new();
            buf.try_reserve_exact(msz as usize)
                .with_context(|| format!("media region alloc failed ({msz} B)"))?;
            buf.resize(msz as usize, 0);
            f.read_exact_at(&mut buf, moff)?;
            if let Some(ref s) = nx.seal {
                s.apply_at(moff, &mut buf)?;
            }
            Some(buf)
        } else {
            None
        }
    } else {
        None
    };

    // 5. Write tail (Media?, Catalog, Manifest, BlockIndex?, Integrity?)
    progress(&NxProgressTick {
        step: "Writing updated N18C tail & headers".to_string(),
        frac: 0.91,
        elapsed_secs: job_started.elapsed().as_secs_f64(),
        unique_blocks: man.blocks.len() as u64,
        dedup_saved_bytes: man.dedup_saved_bytes,
        ..NxProgressTick::default()
    });
    let manifest_bytes = man.encode_manifest();
    let data_size = if !man.blocks.is_empty() {
        man.data_pos - NX_DATA_START
    } else {
        0
    };
    let mut index_bytes = Vec::with_capacity(man.blocks.len() * BLOCK_SIZE);
    for b in &man.blocks {
        index_bytes.extend_from_slice(&b.encode());
    }
    let mut integ_bytes = Vec::with_capacity(man.integrity.len() * 4);
    for &c in &man.integrity {
        integ_bytes.extend_from_slice(&c.to_le_bytes());
    }

    let append_region = |m: &mut NxWriterManifest, bytes: &[u8]| -> Result<u64> {
        m.write_pad16()?;
        let at = m.data_pos;
        m.write_payload(bytes)?;
        Ok(at)
    };

    let (media_off, media_size) = if let Some(ref reg) = media_region {
        let off = append_region(&mut man, reg)?;
        (off, reg.len() as u64)
    } else {
        (0u64, 0u64)
    };
    let cat_off = append_region(&mut man, &cat)?;
    let man_off = append_region(&mut man, &manifest_bytes)?;
    let (idx_off, integ_off) = if !man.blocks.is_empty() {
        let io = append_region(&mut man, &index_bytes)?;
        let co = append_region(&mut man, &integ_bytes)?;
        (io, co)
    } else {
        (0u64, 0u64)
    };

    let archive_size = man.data_pos;
    let idx_sha: [u8; 32] = {
        let mut h = Sha256::new();
        h.update(&index_bytes);
        h.update(&integ_bytes);
        h.finalize().into()
    };

    let new_gen = active_gen.saturating_add(1);
    let header = NxHeaderSlot {
        magic: *NX18_MAGIC,
        major: 0,
        minor: old_minor,
        header_size: 256,
        required_features: 1,
        optional_features: 0,
        archive_size,
        cat_off,
        cat_size: cat.len() as u64,
        media_off,
        media_size,
        data_off: if !man.blocks.is_empty() { NX_DATA_START } else { 0 },
        data_size,
        man_off,
        man_size: manifest_bytes.len() as u64,
        idx_off,
        nblocks: man.blocks.len() as u64,
        integ_off,
        integ_size: integ_bytes.len() as u64,
        cat_sha: sha256_bytes(&cat),
        man_sha: sha256_bytes(&manifest_bytes),
        idx_sha,
        generation: new_gen,
        check_size: NX_CHECK_SIZE as u32,
        reserved: man.seal.reserved_bytes(),
        crc: 0,
    };
    let hdr_raw = header.encode();

    man.writer.flush()?;
    let mut inner = man.writer.into_inner()?;
    inner.set_len(archive_size)?;
    inner.seek(SeekFrom::Start(0))?;
    inner.write_all(&hdr_raw)?;
    inner.seek(SeekFrom::Start(NX_PAGE as u64))?;
    inner.write_all(&hdr_raw)?;
    inner.sync_all()?;
    drop(inner);
    drop(nx);

    fs::rename(&partial_nx_path, &nx_path).with_context(|| {
        format!(
            "commit {} -> {}",
            partial_nx_path.display(),
            nx_path.display()
        )
    })?;
    guard.cleanup_partial = false;

    let added_blocks = (man.blocks.len() as u64).saturating_sub(existing_block_count);
    let version_count = mut_snaps.iter().filter(|s| s.snap_type != SNAP_DLC).count();
    let dlc_count = mut_snaps.iter().filter(|s| s.snap_type == SNAP_DLC).count();
    let res = EnrichNxResult {
        nx_path: nx_path.to_string_lossy().into_owned(),
        generation: new_gen,
        archive_size,
        added_blocks,
        dedup_saved_bytes: man.dedup_saved_bytes,
        extra_file_count,
        snapshot_count: mut_snaps.len(),
        version_count,
        dlc_count,
        zstd_compressed: man.zstd_used,
        pso_seed_rows,
        pso_added_rows,
    };

    if let Some(rp_str) = spec.out_result_json.as_deref().filter(|s| !s.trim().is_empty()) {
        let rp = Path::new(rp_str);
        if let Some(p) = rp.parent() {
            fs::create_dir_all(p)?;
        }
        fs::write(rp, serde_json::to_string_pretty(&res)? + "\n")?;
    }
    progress(&NxProgressTick {
        step: "Complete".to_string(),
        frac: 1.0,
        elapsed_secs: job_started.elapsed().as_secs_f64(),
        unique_blocks: man.blocks.len() as u64,
        dedup_saved_bytes: man.dedup_saved_bytes,
        ..NxProgressTick::default()
    });
    Ok(res)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::romfs_img::RomfsImage;

    #[test]
    fn conformance_all_61_nx_fixtures() {
        let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let fixtures_dir = manifest_dir
            .parent()
            .unwrap()
            .join("tests")
            .join("fixtures")
            .join("nx");
        let index_path = fixtures_dir.join("fixture_index.json");
        let text = fs::read_to_string(&index_path)
            .with_context(|| format!("read {}", index_path.display()))
            .unwrap();
        let idx: serde_json::Value = serde_json::from_str(&text).unwrap();
        let fixtures = idx["fixtures"].as_array().unwrap();
        assert_eq!(fixtures.len(), 61, "expected all 61 conformance fixtures");

        for entry in fixtures {
            let fname = entry["file"].as_str().unwrap();
            let expected = entry["expected"].as_str().unwrap();
            let expected_err = entry["expected_error"].as_str();
            let fpath = fixtures_dir.join(fname);
            assert!(fpath.is_file(), "missing fixture {}", fpath.display());

            match expected {
                "accept" => {
                    let nx = NxArchive::open(&fpath)
                        .unwrap_or_else(|e| panic!("fixture {fname} expected accept, open failed: {e:#}"));
                    nx.verify_all()
                        .unwrap_or_else(|e| panic!("fixture {fname} expected accept, verify_all failed: {e:#}"));
                    // Also ensure inspect_nx_archive succeeds
                    let insp = inspect_nx_archive(&fpath)
                        .unwrap_or_else(|e| panic!("fixture {fname} inspect failed: {e:#}"));
                    assert!(!insp.applications.is_empty());
                }
                "reject" => {
                    let res = NxArchive::open(&fpath);
                    let err = res
                        .err()
                        .unwrap_or_else(|| panic!("fixture {fname} expected reject ({expected_err:?}), but opened OK"));
                    let got_code = error_code(&err);
                    assert_eq!(
                        got_code, expected_err,
                        "fixture {fname}: wrong error code (got {got_code:?}, expected {expected_err:?}, err={err:#})"
                    );
                }
                "reject_full_verify" => {
                    let nx = NxArchive::open(&fpath)
                        .unwrap_or_else(|e| panic!("fixture {fname} expected open OK before full verify: {e:#}"));
                    let res = nx.verify_all();
                    let err = res.err().unwrap_or_else(|| {
                        panic!("fixture {fname} expected reject_full_verify ({expected_err:?}), but verify_all passed")
                    });
                    let got_code = error_code(&err);
                    assert_eq!(
                        got_code, expected_err,
                        "fixture {fname}: wrong full-verify error code (got {got_code:?}, expected {expected_err:?}, err={err:#})"
                    );
                }
                other => panic!("unexpected fixture expectation '{other}' for {fname}"),
            }
        }
    }

    #[test]
    fn dmromfsn_reads_raw_and_zstd_blocks_from_conformance_fixture() {
        let fixtures_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .join("tests/fixtures/nx");
        let nx_path = fixtures_dir.join("mixed_raw_zstd.nx");
        let nx = NxArchive::open(&nx_path).unwrap();
        let snap = &nx.snapshots[0];
        let dir = std::env::temp_dir().join(format!(
            "nx18_dmromfsn_test_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        let img_path = dir.join("romfs.img");
        write_nx_dir_to_dmromfsn(
            &nx,
            Some(snap.root),
            snap.identity,
            nx_path.to_str().unwrap(),
            &img_path,
        )
        .unwrap();

        let img = RomfsImage::open(&img_path).unwrap();
        assert_eq!(img.version, 4);
        let paths = img.file_paths();
        assert!(!paths.is_empty());
        for (rel, idx) in paths {
            let from_img = img.read_entry(&img.entries[idx]).unwrap();
            // Compare with direct NxArchive read
            let ent = nx
                .children(snap.root)
                .iter()
                .find(|e| String::from_utf8_lossy(&e.name) == rel)
                .unwrap();
            let from_nx = nx.read_file(ent.target, true).unwrap();
            assert_eq!(from_img, from_nx, "mismatch reading {rel} via DMROMFSN");
            // Also verify cross-block slice read
            if from_img.len() > 270_000 {
                let slice = img
                    .read_entry_slice(&img.entries[idx], 260_000, 8192)
                    .unwrap();
                assert_eq!(slice, &from_img[260_000..268_192]);
            }
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn inspect_ex_verify_and_spec_multi_updates() {
        let fixtures_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .join("tests/fixtures/nx");
        let nx_path = fixtures_dir.join("mixed_raw_zstd.nx");
        let quick = inspect_nx_archive(&nx_path).unwrap();
        assert!(!quick.verified_integrity);
        assert!(quick.unique_blocks > 0);
        assert!(quick.total_logical_bytes > 0);

        let full = inspect_nx_archive_ex(&nx_path, true).unwrap();
        assert!(full.verified_integrity);
        assert_eq!(full.unique_blocks, quick.unique_blocks);
        assert_eq!(full.total_logical_bytes, quick.total_logical_bytes);

        let spec_single: ConvertToNxSpec = serde_json::from_str(
            r#"{
                "base_path": "/tmp/base.nsp",
                "update_path": "/tmp/upd1.nsp",
                "dlc_paths": ["/tmp/dlc1.nsp"],
                "prod_keys_path": "/tmp/prod.keys",
                "out_nx_path": "/tmp/out.nx"
            }"#,
        )
        .unwrap();
        assert_eq!(spec_single.update_path.as_deref(), Some("/tmp/upd1.nsp"));
        assert!(spec_single.update_paths.is_empty());
        assert!(spec_single.compress_zstd);

        let spec_multi: ConvertToNxSpec = serde_json::from_str(
            r#"{
                "base_path": "/tmp/base.nsp",
                "update_paths": ["/tmp/upd1.nsp", "/tmp/upd2.nsp"],
                "dlc_paths": [],
                "prod_keys_path": "/tmp/prod.keys",
                "compress_zstd": false,
                "out_nx_path": "/tmp/out.nx"
            }"#,
        )
        .unwrap();
        assert_eq!(spec_multi.update_paths.len(), 2);
        assert!(!spec_multi.compress_zstd);
    }

    #[test]
    fn pack_nx_extra_tree_and_enrich_passes_rust_and_python_verify() {
        use crate::nso_rewrite::test_helpers::build_nso0;
        use crate::nx_archive::test_helpers::{
            build_encrypted_nca3, build_pfs0, build_switch_romfs,
        };
        #[cfg(target_os = "macos")]
        use std::process::Command;

        let dir = std::env::temp_dir().join(format!(
            "nx18_extra_enrich_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x71u8; 32];
        let kak_app_00 = [0x72u8; 16];
        let ctr_key = [0x73u8; 16];
        let tid = 0x0100_8888_1111_0000u64;
        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let shared = vec![0xABu8; 4096];
        let romfs = build_switch_romfs(&[("hello.txt", b"WORLD"), ("dup.bin", &shared)]);
        let prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );
        let nsp_path = dir.join("base.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        // Prepare initial extra_tree_dir with .DS_Store and ._* noise that must be skipped
        let extra1 = dir.join("extra1");
        fs::create_dir_all(extra1.join("nx18/media")).unwrap();
        fs::create_dir_all(extra1.join("nx18/cheats")).unwrap();
        fs::create_dir_all(extra1.join("nx18/versions/v0/patched")).unwrap();
        fs::write(extra1.join(".DS_Store"), b"junk").unwrap();
        fs::write(extra1.join("nx18/media/._art.jpg"), b"junk2").unwrap();
        fs::write(extra1.join("nx18/media/art.jpg"), b"JPEG_ART_V1").unwrap();
        fs::write(extra1.join("nx18/cheats/ABCDEF0123456789.txt"), b"[Cheat]\n04000000").unwrap();
        fs::write(extra1.join("nx18/versions/v0/patched/stub.bin"), b"STUB").unwrap();
        let man1 = NxPlayableManifest {
            schema: 1,
            dmsh_chain: "3215c1b350a0".to_string(),
            built_at: "2026-12-28T04:00:00Z".to_string(),
            default_version: Some("v0".to_string()),
            versions: BTreeMap::from([(
                "v0".to_string(),
                NxPlayableVersionInfo {
                    version: 0,
                    build_id: "ABCDEF0123456789".to_string(),
                    modules: vec!["main".to_string()],
                    has_patched: false,
                    has_profile: false,
                    has_mac_shaders: false,
                    has_ios_shaders: false,
                    has_jit: false,
                    ios_signatures: BTreeMap::new(),
                },
            )]),
            media_files: vec!["art.jpg".to_string()],
            cheat_files: vec!["ABCDEF0123456789.txt".to_string()],
        };
        fs::write(
            extra1.join("nx18/manifest.json"),
            serde_json::to_vec_pretty(&man1).unwrap(),
        )
        .unwrap();

        let out_nx = dir.join("packed.nx");
        let conv = convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: nsp_path.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: Some(extra1.to_string_lossy().into_owned()),
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(conv.version_count, 1);

        let nx1 = NxArchive::open(&out_nx).unwrap();
        nx1.verify_all().unwrap();
        assert_eq!(nx1.generation, 0);
        assert_ne!(nx1.extra_root, NX_NO);
        assert!(nx1.find_path(nx1.extra_root, "nx18/media/art.jpg").is_some());
        assert!(nx1.find_path(nx1.extra_root, ".DS_Store").is_none());
        assert!(nx1.find_path(nx1.extra_root, "nx18/media/._art.jpg").is_none());
        let insp1 = inspect_nx_archive(&out_nx).unwrap();
        assert!(insp1.has_extra_files);
        assert_eq!(insp1.playable_payload.as_ref(), Some(&man1));
        drop(nx1);

        #[cfg(target_os = "macos")]
        {
            let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .to_path_buf();
            let pack_nx_py = repo_root.join("scripts/pack_nx.py");
            let py_bin = find_python_with_zstd();
            let py1 = Command::new(py_bin)
                .arg(&pack_nx_py)
                .arg(&out_nx)
                .arg("--verify")
                .output()
                .unwrap();
            assert!(
                py1.status.success(),
                "pack_nx.py --verify failed after pack: stdout={} stderr={}",
                String::from_utf8_lossy(&py1.stdout),
                String::from_utf8_lossy(&py1.stderr)
            );
        }

        // Enrich with additional media + identical file (dedup) + updated manifest
        let extra2 = dir.join("extra2");
        fs::create_dir_all(extra2.join("nx18/media")).unwrap();
        fs::write(extra2.join("nx18/media/logo.png"), b"\x89PNG_LOGO").unwrap();
        fs::write(extra2.join("nx18/media/dup_copy.bin"), &shared).unwrap();
        let mut man2 = man1.clone();
        man2.media_files.push("logo.png".to_string());
        fs::write(
            extra2.join("nx18/manifest.json"),
            serde_json::to_vec_pretty(&man2).unwrap(),
        )
        .unwrap();

        let enr = enrich_nx_archive(
            &EnrichNxSpec {
                nx_path: out_nx.to_string_lossy().into_owned(),
                extra_tree_dir: Some(extra2.to_string_lossy().into_owned()),
                pso_seed_tsv_path: None,
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(enr.generation, 1);
        assert!(enr.dedup_saved_bytes >= shared.len() as u64);

        let nx2 = NxArchive::open(&out_nx).unwrap();
        nx2.verify_all().unwrap();
        assert_eq!(nx2.generation, 1);
        assert!(nx2.find_path(nx2.extra_root, "nx18/media/art.jpg").is_some());
        assert!(nx2.find_path(nx2.extra_root, "nx18/media/logo.png").is_some());
        assert!(nx2.find_path(nx2.extra_root, "nx18/media/dup_copy.bin").is_some());
        assert_eq!(nx2.read_playable_manifest().unwrap().as_ref(), Some(&man2));
        drop(nx2);

        #[cfg(target_os = "macos")]
        {
            let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .to_path_buf();
            let pack_nx_py = repo_root.join("scripts/pack_nx.py");
            let py_bin = find_python_with_zstd();
            let py2 = Command::new(py_bin)
                .arg(&pack_nx_py)
                .arg(&out_nx)
                .arg("--verify")
                .output()
                .unwrap();
            assert!(
                py2.status.success(),
                "pack_nx.py --verify failed after enrich: stdout={} stderr={}",
                String::from_utf8_lossy(&py2.stdout),
                String::from_utf8_lossy(&py2.stderr)
            );
        }

        let ext_dir = dir.join("extracted_playable");
        let got_man = extract_nx_playable_payload(&out_nx, &ext_dir, Some("v0"))
            .unwrap()
            .unwrap();
        assert_eq!(got_man, man2);
        assert_eq!(
            fs::read(ext_dir.join("nx18/media/art.jpg")).unwrap(),
            b"JPEG_ART_V1"
        );
        assert_eq!(
            fs::read(ext_dir.join("nx18/media/logo.png")).unwrap(),
            b"\x89PNG_LOGO"
        );
        assert_eq!(
            fs::read(ext_dir.join("nx18/versions/v0/patched/stub.bin")).unwrap(),
            b"STUB"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn generation_fallback_on_truncated_slot_b_tail() {
        use crate::nso_rewrite::test_helpers::build_nso0;
        use crate::nx_archive::test_helpers::{
            build_encrypted_nca3, build_pfs0, build_switch_romfs,
        };
        use std::fs::OpenOptions;

        let dir = std::env::temp_dir().join(format!(
            "nx18_gen_fallback_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x81u8; 32];
        let kak_app_00 = [0x82u8; 16];
        let ctr_key = [0x83u8; 16];
        let tid = 0x0100_9999_2222_0000u64;
        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let romfs = build_switch_romfs(&[("ok.txt", b"GEN0")]);
        let prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );
        let nsp_path = dir.join("base.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        let out_nx = dir.join("fb.nx");
        convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: nsp_path.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: false,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();

        // Corrupt slot B to claim valid CRC with generation=1 pointing past EOF (truncated tail)
        let f = OpenOptions::new().read(true).write(true).open(&out_nx).unwrap();
        let mut raw = [0u8; HEADER_SIZE];
        f.read_exact_at(&mut raw, 0).unwrap();
        let mut bad_slot = NxHeaderSlot::parse(&raw);
        assert_eq!(bad_slot.generation, 0);
        bad_slot.generation = 1;
        bad_slot.archive_size = bad_slot.archive_size.saturating_add(4096);
        let bad_encoded = bad_slot.encode();
        f.write_all_at(&bad_encoded, NX_PAGE as u64).unwrap();
        f.sync_all().unwrap();
        drop(f);

        let nx = NxArchive::open(&out_nx).unwrap();
        assert_eq!(nx.generation, 0);
        assert_eq!(nx.fell_back_from_generation, Some(1));
        nx.verify_all().unwrap();

        let _ = fs::remove_dir_all(&dir);
    }

    fn build_synthetic_npdm(program_id: u64) -> Vec<u8> {
        let mut b = vec![0u8; 0xB0];
        b[0..4].copy_from_slice(b"META");
        let aci_off = 0x80u32;
        let aci_size = 0x30u32;
        b[0x70..0x74].copy_from_slice(&aci_off.to_le_bytes());
        b[0x74..0x78].copy_from_slice(&aci_size.to_le_bytes());
        b[0x80..0x84].copy_from_slice(b"ACI0");
        b[0x90..0x98].copy_from_slice(&program_id.to_le_bytes());
        b
    }

    fn build_synthetic_nacp(title: &str, publisher: &str, version: &str) -> Vec<u8> {
        let mut b = vec![0u8; 0x4000];
        let tb = title.as_bytes();
        b[0..tb.len().min(0x200)].copy_from_slice(&tb[..tb.len().min(0x200)]);
        let pb = publisher.as_bytes();
        b[0x200..0x200 + pb.len().min(0x100)].copy_from_slice(&pb[..pb.len().min(0x100)]);
        let vb = version.as_bytes();
        b[0x3060..0x3060 + vb.len().min(0x10)].copy_from_slice(&vb[..vb.len().min(0x10)]);
        b
    }

    fn build_lz4b_payload(plain: &[u8], shift: u32) -> Vec<u8> {
        let block_size = 1usize << shift;
        let chunks: Vec<&[u8]> = plain.chunks(block_size).collect();
        let count = chunks.len() as u32;
        let table_size = 16 + (chunks.len() + 1) * 8;
        let mut offsets = vec![table_size as u64];
        let mut body = Vec::new();
        for ch in chunks {
            let stored = match crate::ffi::lz4_raw_compress(ch) {
                Ok(c) if c.len() < ch.len() => c,
                _ => ch.to_vec(),
            };
            body.extend_from_slice(&stored);
            offsets.push((table_size + body.len()) as u64);
        }
        let mut out = Vec::with_capacity(table_size + body.len());
        out.extend_from_slice(b"LZ4B");
        out.extend_from_slice(&shift.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        for off in offsets {
            out.extend_from_slice(&off.to_le_bytes());
        }
        out.extend_from_slice(&body);
        out
    }

    #[cfg(target_os = "macos")]
    fn find_python_with_zstd() -> &'static str {
        use std::process::Command;
        [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "python3",
        ]
        .into_iter()
        .find(|cand| {
            Command::new(cand)
                .args(["-c", "from compression import zstd"])
                .output()
                .map(|o| o.status.success())
                .unwrap_or(false)
                || Command::new(cand)
                    .args(["-c", "from backports import zstd"])
                    .output()
                    .map(|o| o.status.success())
                    .unwrap_or(false)
        })
        .unwrap_or("python3")
    }

    #[test]
    fn nup_v1_standalone_update_zstd_shifted_meta_and_dlc_to_nx() {
        use crate::nso_rewrite::test_helpers::build_nso0;
        #[cfg(target_os = "macos")]
        use std::process::Command;

        let dir = std::env::temp_dir().join(format!(
            "nx18_nup_to_nx_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let tid: u64 = 0x0400_41E0_212A_E000;
        let dlc_tid: u64 = 0x0400_41E0_212A_F001;
        let npdm = build_synthetic_npdm(tid);
        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let zstd_plain = b"Fast Fusion Switch 2 Zstd RomFS data! ".repeat(1024);
        let lz4b_plain = b"Fast Fusion LZ4B block stream payload! ".repeat(1024);
        let dlc_plain = b"Fast Fusion DLC Track Pack 01".to_vec();

        #[cfg(all(has_zstd, not(target_os = "ios")))]
        let zstd_stored = {
            let mut cctx = crate::ffi::ZstdCCtx::new().unwrap();
            cctx.compress(&zstd_plain, 3).unwrap()
        };
        #[cfg(not(all(has_zstd, not(target_os = "ios"))))]
        let zstd_stored = zstd_plain.clone();
        #[cfg(all(has_zstd, not(target_os = "ios")))]
        let zstd_codec = 1u8;
        #[cfg(not(all(has_zstd, not(target_os = "ios"))))]
        let zstd_codec = 0u8;

        let lz4b_stored = build_lz4b_payload(&lz4b_plain, 12);

        // Build PR #20 shifted TLV metadata block: type 1 = NACP (0x4000 B), type 2 = JPEG icon
        let nacp = build_synthetic_nacp("Fast Fusion", "Shin'en Multimedia", "1.2.0");
        let fake_jpeg = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, b'J', b'F', b'I', b'F', 0xFF, 0xD9];
        let mut meta_block = Vec::new();
        for (t, payload) in [(1u16, nacp.as_slice()), (2u16, fake_jpeg.as_slice())] {
            meta_block.extend_from_slice(&t.to_le_bytes());
            meta_block.extend_from_slice(&0u16.to_le_bytes());
            meta_block.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            meta_block.extend_from_slice(payload);
        }

        // Build TOC-at-end NUP v1 (header 0x80 -> aligned blobs + meta -> TOC at end)
        let mut nup_bytes = vec![0u8; 0x80];
        let push_blob = |buf: &mut Vec<u8>, data: &[u8]| -> u64 {
            while buf.len() % 16 != 0 {
                buf.push(0);
            }
            let off = buf.len() as u64;
            buf.extend_from_slice(data);
            off
        };

        let off_main = push_blob(&mut nup_bytes, &main_nso);
        let off_npdm = push_blob(&mut nup_bytes, &npdm);
        let off_zstd = push_blob(&mut nup_bytes, &zstd_stored);
        let off_lz4b = push_blob(&mut nup_bytes, &lz4b_stored);
        let off_dlc = push_blob(&mut nup_bytes, &dlc_plain);
        let off_meta = push_blob(&mut nup_bytes, &meta_block);

        // String pool
        let mut pool = Vec::new();
        let mut add_str = |s: &[u8]| -> (u32, u32) {
            let o = pool.len() as u32;
            pool.extend_from_slice(s);
            (o, s.len() as u32)
        };

        // Dirs: 0=upd_root, 1=upd_exefs, 2=upd_romfs, 3=dlc_root, 4=dlc_romfs
        let n_empty = add_str(b"");
        let n_exefs = add_str(b"exefs");
        let n_romfs = add_str(b"romfs");
        let n_main = add_str(b"main");
        let n_npdm = add_str(b"main.npdm");
        let n_zfile = add_str(b"track_zstd.bin");
        let n_lfile = add_str(b"track_lz4b.bin");
        let n_dfile = add_str(b"dlc_pack.dat");
        let n_listing = add_str(b".listing");

        let ndirs = 5u32;
        // Files: 0=main, 1=main.npdm, 2=track_zstd.bin, 3=track_lz4b.bin, 4=dlc_pack.dat, 5=.listing (artifact)
        // Slots layout:
        // dir 0 (upd_root): [1, 2]
        // dir 1 (upd_exefs): [ndirs+0, ndirs+1]
        // dir 2 (upd_romfs): [ndirs+2, ndirs+3, ndirs+5]
        // dir 3 (dlc_root): [4]
        // dir 4 (dlc_romfs): [ndirs+4]
        let slots: Vec<u32> = vec![
            1,
            2,
            ndirs + 0,
            ndirs + 1,
            ndirs + 2,
            ndirs + 3,
            ndirs + 5,
            4,
            ndirs + 4,
        ];
        let dirs_spec = [
            (n_empty, 0u32, 2u32),
            (n_exefs, 2, 2),
            (n_romfs, 4, 3),
            (n_empty, 7, 1),
            (n_romfs, 8, 1),
        ];
        let files_spec: [((u32, u32), u64, u64, u64, [u8; 32], u8); 6] = [
            (n_main, main_nso.len() as u64, off_main, main_nso.len() as u64, sha256_bytes(&main_nso), 0),
            (n_npdm, npdm.len() as u64, off_npdm, npdm.len() as u64, sha256_bytes(&npdm), 0),
            (n_zfile, zstd_plain.len() as u64, off_zstd, zstd_stored.len() as u64, sha256_bytes(&zstd_plain), zstd_codec),
            (n_lfile, lz4b_plain.len() as u64, off_lz4b, lz4b_stored.len() as u64, sha256_bytes(&lz4b_plain), 2),
            (n_dfile, dlc_plain.len() as u64, off_dlc, dlc_plain.len() as u64, sha256_bytes(&dlc_plain), 0),
            (n_listing, 0, 0, 0, sha256_bytes(b""), 0),
        ];

        let mut toc = Vec::new();
        let pool_off = 0x30 + 2 * 0x40 + dirs_spec.len() * 0x18 + files_spec.len() * 0x50 + slots.len() * 4;
        toc.extend_from_slice(b"TOC\x01");
        toc.extend_from_slice(&2u32.to_le_bytes()); // npkg
        toc.extend_from_slice(&(dirs_spec.len() as u64).to_le_bytes());
        toc.extend_from_slice(&(files_spec.len() as u64).to_le_bytes());
        toc.extend_from_slice(&(pool_off as u64).to_le_bytes());
        toc.extend_from_slice(&(pool.len() as u64).to_le_bytes());
        toc.extend_from_slice(&0u64.to_le_bytes());

        // Pkg 0: standalone update v262144
        let mut p0 = [0u8; 0x40];
        p0[0..8].copy_from_slice(&(tid | 0x800).to_le_bytes());
        p0[8..12].copy_from_slice(&0u32.to_le_bytes()); // root
        p0[12..16].copy_from_slice(&1u32.to_le_bytes()); // exefs
        p0[16..20].copy_from_slice(&2u32.to_le_bytes()); // romfs
        p0[20..24].copy_from_slice(&262144u32.to_le_bytes()); // version
        p0[24] = 1; // UPDATE
        p0[25] = 1; // STANDALONE
        p0[32..40].copy_from_slice(&off_meta.to_le_bytes());
        p0[40..44].copy_from_slice(&(meta_block.len() as u32).to_le_bytes());
        toc.extend_from_slice(&p0);

        // Pkg 1: DLC 040041E0212AF001
        let mut p1 = [0u8; 0x40];
        p1[0..8].copy_from_slice(&dlc_tid.to_le_bytes());
        p1[8..12].copy_from_slice(&3u32.to_le_bytes()); // root
        p1[12..16].copy_from_slice(&crate::nup_dump::NUP_NO_DIR.to_le_bytes());
        p1[16..20].copy_from_slice(&4u32.to_le_bytes()); // romfs
        p1[20..24].copy_from_slice(&0u32.to_le_bytes());
        p1[24] = 2; // ADDON
        p1[25] = 0;
        toc.extend_from_slice(&p1);

        for ((o, n), first, count) in dirs_spec {
            let mut d = [0u8; 0x18];
            d[0..4].copy_from_slice(&o.to_le_bytes());
            d[4..8].copy_from_slice(&n.to_le_bytes());
            d[8..12].copy_from_slice(&first.to_le_bytes());
            d[12..16].copy_from_slice(&count.to_le_bytes());
            toc.extend_from_slice(&d);
        }
        for ((o, n), sz, eoff, esz, sha, codec) in files_spec {
            let mut f = [0u8; 0x50];
            f[0..4].copy_from_slice(&o.to_le_bytes());
            f[4..8].copy_from_slice(&n.to_le_bytes());
            f[8..16].copy_from_slice(&sz.to_le_bytes());
            f[16..24].copy_from_slice(&eoff.to_le_bytes());
            f[24..32].copy_from_slice(&esz.to_le_bytes());
            f[32..64].copy_from_slice(&sha);
            f[64] = codec;
            toc.extend_from_slice(&f);
        }
        for s in slots {
            toc.extend_from_slice(&s.to_le_bytes());
        }
        toc.extend_from_slice(&pool);

        let toc_off = nup_bytes.len() as u64;
        let toc_sha = sha256_bytes(&toc);
        nup_bytes.extend_from_slice(&toc);

        // Superblock (TOC-at-end layout)
        nup_bytes[0..4].copy_from_slice(b"NUP\x01");
        nup_bytes[4..6].copy_from_slice(&0x80u16.to_le_bytes());
        nup_bytes[8..16].copy_from_slice(&toc_off.to_le_bytes());
        nup_bytes[16..24].copy_from_slice(&(toc.len() as u64).to_le_bytes());
        nup_bytes[24..56].copy_from_slice(&toc_sha);
        nup_bytes[72..76].copy_from_slice(&2u32.to_le_bytes());

        let nup_path = dir.join("Fast Fusion.nup");
        fs::write(&nup_path, &nup_bytes).unwrap();

        // 1. Scan NUP folder without prod.keys
        let scanned = scan_switch_packages_for_nx(&dir, None, None).unwrap();
        assert_eq!(scanned.title_id, "040041E0212AE000");
        assert_eq!(scanned.name, "Fast Fusion");
        assert!(scanned.is_switch2);
        assert!(scanned.base.is_none());
        assert_eq!(scanned.updates.len(), 1);
        assert_eq!(scanned.updates[0].version, 262144);
        assert_eq!(scanned.dlcs.len(), 1);
        assert_eq!(scanned.dlcs[0].title_id, "040041E0212AF001");

        // 2. Convert NUP -> .nx without prod.keys
        let out_nx = dir.join("Fast Fusion.nx");
        let conv = convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: dir.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: String::new(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(conv.title_id, "040041E0212AE000");
        assert_eq!(conv.name, "Fast Fusion");
        assert_eq!(conv.version_count, 1);
        assert_eq!(conv.dlc_count, 1);

        // 3. Verify in Rust
        let nx = NxArchive::open(&out_nx).unwrap();
        nx.verify_all().unwrap();
        assert_eq!(nx.apps[0].platform, 2);
        assert_eq!(nx.apps[0].flags, 2); // has_dlc, !has_base
        assert_eq!(nx.apps[0].title.as_deref(), Some("Fast Fusion"));
        assert_ne!(nx.apps[0].icon, NX_NO);
        assert_ne!(nx.apps[0].nacp, NX_NO);
        let upd_snap = nx.snapshots.iter().find(|s| s.snap_type == SNAP_STANDALONE).unwrap();
        assert_eq!(upd_snap.version, 262144);
        let (z_is_dir, zf) = nx.find_path(upd_snap.root, "romfs/track_zstd.bin").unwrap();
        assert!(!z_is_dir);
        assert_eq!(nx.read_file(zf, true).unwrap(), zstd_plain);
        let (l_is_dir, lf) = nx.find_path(upd_snap.root, "romfs/track_lz4b.bin").unwrap();
        assert!(!l_is_dir);
        assert_eq!(nx.read_file(lf, true).unwrap(), lz4b_plain);
        assert!(nx.find_path(upd_snap.root, "romfs/.listing").is_none());
        let dlc_snap = nx.snapshots.iter().find(|s| s.snap_type == SNAP_DLC).unwrap();
        assert_eq!(dlc_snap.addon_title_id, Some(dlc_tid));
        let (d_is_dir, df) = nx.find_path(dlc_snap.root, "romfs/dlc_pack.dat").unwrap();
        assert!(!d_is_dir);
        assert_eq!(nx.read_file(df, true).unwrap(), dlc_plain);
        drop(nx);

        // 4. Verify in Python scripts/pack_nx.py (--verify and scan())
        #[cfg(target_os = "macos")]
        {
            let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .to_path_buf();
            let pack_nx_py = repo_root.join("scripts/pack_nx.py");
            let py_bin = find_python_with_zstd();
            let py_v = Command::new(py_bin)
                .arg(&pack_nx_py)
                .arg(&out_nx)
                .arg("--verify")
                .output()
                .unwrap();
            assert!(
                py_v.status.success(),
                "pack_nx.py --verify failed on NUP->NX: stdout={} stderr={}",
                String::from_utf8_lossy(&py_v.stdout),
                String::from_utf8_lossy(&py_v.stderr)
            );
            let py_s = Command::new(py_bin)
                .args([
                    "-c",
                    "import sys; sys.path.insert(0, sys.argv[1]); import pack_nx; \
                     n = pack_nx.Nx(sys.argv[2]); app, base, vers, dlc = pack_nx.scan(n); \
                     assert app == 0x040041E0212AE000 and base is None and 262144 in vers and 0x040041E0212AF001 in dlc",
                    repo_root.join("scripts").to_str().unwrap(),
                    out_nx.to_str().unwrap(),
                ])
                .output()
                .unwrap();
            assert!(
                py_s.status.success(),
                "pack_nx.scan failed on NUP->NX: stdout={} stderr={}",
                String::from_utf8_lossy(&py_s.stdout),
                String::from_utf8_lossy(&py_s.stderr)
            );
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn dump_folder_switch2_base_update_dlc_to_nx() {
        use crate::nso_rewrite::test_helpers::build_nso0;
        #[cfg(target_os = "macos")]
        use std::process::Command;

        let dir = std::env::temp_dir().join(format!(
            "nx18_dump_to_nx_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(dir.join("base/exefs")).unwrap();
        fs::create_dir_all(dir.join("base/romfs/stage")).unwrap();
        fs::create_dir_all(dir.join("updates/65536/exefs")).unwrap();
        fs::create_dir_all(dir.join("updates/65536/romfs/stage")).unwrap();
        fs::create_dir_all(dir.join("dlc/0400555511111001/0/romfs")).unwrap();

        let tid: u64 = 0x0400_5555_1111_0000;
        let dlc_tid: u64 = 0x0400_5555_1111_1001;
        let npdm = build_synthetic_npdm(tid);
        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);

        fs::write(dir.join("base/exefs/main"), &main_nso).unwrap();
        fs::write(dir.join("base/exefs/main.npdm"), &npdm).unwrap();
        fs::write(dir.join("base/romfs/stage/level1.bin"), b"BASE_LEVEL1_DATA").unwrap();
        fs::write(dir.join("updates/65536/exefs/main"), &main_nso).unwrap();
        fs::write(dir.join("updates/65536/exefs/main.npdm"), &npdm).unwrap();
        fs::write(dir.join("updates/65536/romfs/stage/level1.bin"), b"UPD_LEVEL1_DATA").unwrap();
        fs::write(dir.join("dlc/0400555511111001/0/romfs/bonus.bin"), b"DLC_BONUS").unwrap();

        // 1. Scan Dump Folder without prod.keys
        let scanned = scan_switch_packages_for_nx(&dir, None, None).unwrap();
        assert_eq!(scanned.title_id, "0400555511110000");
        assert!(scanned.is_switch2);
        assert!(scanned.base.is_some());
        assert_eq!(scanned.updates.len(), 1);
        assert_eq!(scanned.updates[0].version, 65536);
        assert_eq!(scanned.dlcs.len(), 1);
        assert_eq!(scanned.dlcs[0].title_id, "0400555511111001");

        // 2. Pack full Dump Folder -> .nx without prod.keys
        let out_nx = dir.join("dump_game.nx");
        let conv = convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: dir.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: String::new(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(conv.version_count, 2);
        assert_eq!(conv.dlc_count, 1);

        let nx = NxArchive::open(&out_nx).unwrap();
        nx.verify_all().unwrap();
        assert_eq!(nx.apps[0].platform, 2);
        assert_eq!(nx.apps[0].flags, 3); // has_base + has_dlc
        assert_eq!(nx.apps[0].meta_snapshot, NX_NO); // no NACP/icon in dump
        let dlc_snap = nx.snapshots.iter().find(|s| s.snap_type == SNAP_DLC).unwrap();
        assert_eq!(dlc_snap.addon_title_id, Some(dlc_tid));
        drop(nx);

        // 3. Verify filtered packing (base only, no updates, no DLCs)
        let filtered_nx = dir.join("dump_filtered.nx");
        let conv_f = convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: dir.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: Some(Vec::new()),
                include_dlc_ids: Some(Vec::new()),
                title_id: None,
                program_index: None,
                prod_keys_path: String::new(),
                compress_zstd: true,
                out_nx_path: filtered_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(conv_f.version_count, 1);
        assert_eq!(conv_f.dlc_count, 0);
        NxArchive::open(&filtered_nx).unwrap().verify_all().unwrap();

        // 4. Verify full dump .nx with Python pack_nx.py
        #[cfg(target_os = "macos")]
        {
            let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .to_path_buf();
            let pack_nx_py = repo_root.join("scripts/pack_nx.py");
            let py_bin = find_python_with_zstd();
            let py_v = Command::new(py_bin)
                .arg(&pack_nx_py)
                .arg(&out_nx)
                .arg("--verify")
                .output()
                .unwrap();
            assert!(
                py_v.status.success(),
                "pack_nx.py --verify failed on Dump->NX: stdout={} stderr={}",
                String::from_utf8_lossy(&py_v.stdout),
                String::from_utf8_lossy(&py_v.stderr)
            );
            let py_s = Command::new(py_bin)
                .args([
                    "-c",
                    "import sys; sys.path.insert(0, sys.argv[1]); import pack_nx; \
                     n = pack_nx.Nx(sys.argv[2]); app, base, vers, dlc = pack_nx.scan(n); \
                     assert app == 0x0400555511110000 and base is not None and 65536 in vers and 0x0400555511111001 in dlc",
                    repo_root.join("scripts").to_str().unwrap(),
                    out_nx.to_str().unwrap(),
                ])
                .output()
                .unwrap();
            assert!(
                py_s.status.success(),
                "pack_nx.scan failed on Dump->NX: stdout={} stderr={}",
                String::from_utf8_lossy(&py_s.stdout),
                String::from_utf8_lossy(&py_s.stderr)
            );
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn extract_and_refresh_multi_program_and_premerged_sw2_upgrade_pack() {
        use crate::nso_rewrite::test_helpers::build_nso0;
        use crate::romfs_img::{RomfsImage, MAGIC_NX};

        let dir = std::env::temp_dir().join(format!(
            "nx18_sw2_multi_prog_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let p0_id: u64 = 0x0100_7EF0_0011_E000;
        let p1_id: u64 = 0x0400_7EF0_0011_E001;
        let dlc3_id: u64 = 0x0400_7EF0_0011_F003;
        let npdm = build_synthetic_npdm(p1_id);
        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);

        // --- Case 1: Multi-program .nx (Program 1 primary 04007EF00011E001 + Program 0 sibling 01007EF00011E000) ---
        let multi_nx = dir.join("botw_multi.nx");
        {
            let partial = dir.join("botw_multi.nx.part");
            let mut man = NxWriterManifest::create(&partial, 18, false).unwrap();
            let mut p1_tree = BTreeMap::new();
            p1_tree.insert("exefs/main".to_string(), InputSource::Memory(main_nso.clone()));
            p1_tree.insert("exefs/main.npdm".to_string(), InputSource::Memory(npdm.clone()));
            p1_tree.insert(
                "romfs/.nrr/AllDll.Nin_Ounce_NVN2.nrr".to_string(),
                InputSource::Memory(b"NRR0_STUB".to_vec()),
            );
            p1_tree.insert(
                "romfs/System/RegionLangMask.txt".to_string(),
                InputSource::Memory(b"USen\n".to_vec()),
            );
            let p1_root = man.add_tree(p1_tree).unwrap();
            let p1_nodes = man.identity_nodes(p1_root);
            let p1_sz: u64 = p1_nodes
                .iter()
                .filter(|(_, k, _)| *k == 2)
                .map(|(_, _, t)| man.files[*t].size)
                .sum();
            let p1_ident = compute_snapshot_identity(
                2,
                p1_id,
                p1_id,
                SNAP_BASE,
                1114112,
                [0u8; 16],
                &p1_nodes,
                &man.files,
            );

            let mut p0_tree = BTreeMap::new();
            p0_tree.insert(
                "romfs/System/Version.txt".to_string(),
                InputSource::Memory(b"1.9.0\n".to_vec()),
            );
            p0_tree.insert(
                "romfs/Pack/Bootup.pack".to_string(),
                InputSource::Memory(b"BOOTUP_PACK".to_vec()),
            );
            let p0_root = man.add_tree(p0_tree).unwrap();
            let p0_nodes = man.identity_nodes(p0_root);
            let p0_sz: u64 = p0_nodes
                .iter()
                .filter(|(_, k, _)| *k == 2)
                .map(|(_, _, t)| man.files[*t].size)
                .sum();
            let p0_ident = compute_snapshot_identity(
                2,
                p1_id,
                p0_id,
                SNAP_BASE,
                1114112,
                [0u8; 16],
                &p0_nodes,
                &man.files,
            );

            let pending = vec![
                PendingSnapshot {
                    snap_type: SNAP_BASE,
                    program_slot: Some(0),
                    version: 1114112,
                    root: p1_root,
                    logical_size: p1_sz,
                    display_version: Some("1.9.0".to_string()),
                    content_id: [0u8; 16],
                    addon_tid: None,
                    build_id: [0u8; 32],
                    identity: p1_ident,
                    ctrl: None,
                },
                PendingSnapshot {
                    snap_type: SNAP_BASE,
                    program_slot: Some(1),
                    version: 1114112,
                    root: p0_root,
                    logical_size: p0_sz,
                    display_version: None,
                    content_id: [0u8; 16],
                    addon_tid: None,
                    build_id: [0u8; 32],
                    identity: p0_ident,
                    ctrl: None,
                },
            ];
            let spec = ConvertToNxSpec {
                base_path: String::new(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: String::new(),
                compress_zstd: false,
                out_nx_path: multi_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            };
            // Deliberately pass unsorted programs [(p1_id, 0), (p0_id, 1)] to verify NXCT sorting + slot remap
            finalize_converted_nx(
                p1_id,
                p1_id,
                &[(p1_id, 0), (p0_id, 1)],
                2,
                pending,
                0,
                man,
                &spec,
                &partial,
                &multi_nx,
                Instant::now(),
                &mut |_| {},
            )
            .unwrap();
        }
        NxArchive::open(&multi_nx).unwrap().verify_all().unwrap();

        let work1 = dir.join("work_multi");
        let romfs1 = work1.join("romfs.img");
        let aoc1 = work1.join("aoc");
        let ext1 = extract_nx_to_cartridge(
            &multi_nx,
            None,
            None,
            &work1,
            &romfs1,
            &aoc1,
            "nx_virtual",
            multi_nx.to_str().unwrap(),
            multi_nx.to_str().unwrap(),
        )
        .unwrap();
        assert_eq!(ext1.title_id, "04007EF00011E001");
        let progs1 = ext1
            .romfs_programs_dir
            .expect("multi-program .nx must emit romfs_programs_dir");
        let sib0_path = progs1.join("0.img");
        assert!(sib0_path.is_file());
        assert_eq!(&fs::read(&romfs1).unwrap()[0..8], MAGIC_NX);
        assert_eq!(&fs::read(&sib0_path).unwrap()[0..8], MAGIC_NX);

        let r1 = RomfsImage::open(&romfs1).unwrap();
        assert!(r1.find(".nrr/AllDll.Nin_Ounce_NVN2.nrr").is_some());
        assert!(r1.find("System/Version.txt").is_none());
        let s0 = RomfsImage::open(&sib0_path).unwrap();
        let ver_idx = s0.find("System/Version.txt").expect("0.img must have System/Version.txt");
        assert_eq!(s0.read_entry(&s0.entries[ver_idx]).unwrap(), b"1.9.0\n");

        // Refresh must also regenerate both romfs.img and romfs_programs/0.img
        let refreshed1 = refresh_nx_virtual_mounts(&multi_nx, &work1, None, None, None, None).unwrap();
        assert!(refreshed1 >= 2);
        assert!(RomfsImage::open(&sib0_path).unwrap().find("Pack/Bootup.pack").is_some());

        // --- Case 2: Pre-merged single-program Switch 2 Edition .nx + Upgrade Pack DLC 3 ---
        let premerged_nx = dir.join("botw_premerged.nx");
        {
            let partial = dir.join("botw_premerged.nx.part");
            let mut man = NxWriterManifest::create(&partial, 18, false).unwrap();
            let mut merged_tree = BTreeMap::new();
            merged_tree.insert("exefs/main".to_string(), InputSource::Memory(main_nso.clone()));
            merged_tree.insert("exefs/main.npdm".to_string(), InputSource::Memory(npdm.clone()));
            merged_tree.insert(
                "romfs/.nrr/AllDll.Nin_Ounce_NVN2.nrr".to_string(),
                InputSource::Memory(b"NRR0_PREMERGED".to_vec()),
            );
            merged_tree.insert(
                "romfs/System/RegionLangMask.txt".to_string(),
                InputSource::Memory(b"USen\n".to_vec()),
            );
            merged_tree.insert(
                "romfs/System/Version.txt".to_string(),
                InputSource::Memory(b"1.9.0\n".to_vec()),
            );
            merged_tree.insert(
                "romfs/Pack/Bootup.pack".to_string(),
                InputSource::Memory(b"PREMERGED_BOOTUP".to_vec()),
            );
            let m_root = man.add_tree(merged_tree).unwrap();
            let m_nodes = man.identity_nodes(m_root);
            let m_sz: u64 = m_nodes
                .iter()
                .filter(|(_, k, _)| *k == 2)
                .map(|(_, _, t)| man.files[*t].size)
                .sum();
            let m_ident = compute_snapshot_identity(
                2,
                p1_id,
                p1_id,
                SNAP_BASE,
                1114112,
                [0u8; 16],
                &m_nodes,
                &man.files,
            );

            let mut dlc_tree = BTreeMap::new();
            dlc_tree.insert(
                "romfs/System/AoCUpgradeVersion.txt".to_string(),
                InputSource::Memory(b"1.0.0\n".to_vec()),
            );
            let d_root = man.add_tree(dlc_tree).unwrap();
            let d_nodes = man.identity_nodes(d_root);
            let d_sz: u64 = d_nodes
                .iter()
                .filter(|(_, k, _)| *k == 2)
                .map(|(_, _, t)| man.files[*t].size)
                .sum();
            let mut d_cid = [0u8; 16];
            d_cid[0..8].copy_from_slice(&dlc3_id.to_le_bytes());
            let d_ident = compute_snapshot_identity(
                2,
                p1_id,
                u64::MAX,
                SNAP_DLC,
                0,
                d_cid,
                &d_nodes,
                &man.files,
            );

            let pending = vec![
                PendingSnapshot {
                    snap_type: SNAP_BASE,
                    program_slot: Some(0),
                    version: 1114112,
                    root: m_root,
                    logical_size: m_sz,
                    display_version: Some("1.9.0".to_string()),
                    content_id: [0u8; 16],
                    addon_tid: None,
                    build_id: [0u8; 32],
                    identity: m_ident,
                    ctrl: None,
                },
                PendingSnapshot {
                    snap_type: SNAP_DLC,
                    program_slot: None,
                    version: 0,
                    root: d_root,
                    logical_size: d_sz,
                    display_version: None,
                    content_id: d_cid,
                    addon_tid: Some(dlc3_id),
                    build_id: [0u8; 32],
                    identity: d_ident,
                    ctrl: None,
                },
            ];
            let spec = ConvertToNxSpec {
                base_path: String::new(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: String::new(),
                compress_zstd: false,
                out_nx_path: premerged_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            };
            finalize_converted_nx(
                p1_id,
                p1_id,
                &[(p1_id, 0)],
                2,
                pending,
                1,
                man,
                &spec,
                &partial,
                &premerged_nx,
                Instant::now(),
                &mut |_| {},
            )
            .unwrap();
        }
        NxArchive::open(&premerged_nx).unwrap().verify_all().unwrap();

        let work2 = dir.join("work_premerged");
        let romfs2 = work2.join("romfs.img");
        let aoc2 = work2.join("aoc");
        let ext2 = extract_nx_to_cartridge(
            &premerged_nx,
            None,
            None,
            &work2,
            &romfs2,
            &aoc2,
            "nx_virtual",
            premerged_nx.to_str().unwrap(),
            premerged_nx.to_str().unwrap(),
        )
        .unwrap();
        let progs2 = ext2
            .romfs_programs_dir
            .expect("pre-merged Sw2 upgrade pack must emit romfs_programs/0.img");
        let sib0_2 = progs2.join("0.img");
        assert!(sib0_2.is_file());

        // Primary romfs.img must hold ONLY Program 1 stub files (no System/Version.txt, no Pack/Bootup.pack)
        let r2 = RomfsImage::open(&romfs2).unwrap();
        assert!(r2.find(".nrr/AllDll.Nin_Ounce_NVN2.nrr").is_some());
        assert!(r2.find("System/RegionLangMask.txt").is_some());
        assert!(r2.find("System/Version.txt").is_none());
        assert!(r2.find("Pack/Bootup.pack").is_none());

        // Sibling romfs_programs/0.img must hold full Switch 1 RomFS
        let s0_2 = RomfsImage::open(&sib0_2).unwrap();
        assert!(s0_2.find("System/Version.txt").is_some());
        let bp_idx = s0_2.find("Pack/Bootup.pack").expect("0.img must contain Pack/Bootup.pack");
        assert_eq!(s0_2.read_entry(&s0_2.entries[bp_idx]).unwrap(), b"PREMERGED_BOOTUP");

        // Refresh must preserve the exact stub/sibling split
        let refreshed2 =
            refresh_nx_virtual_mounts(&premerged_nx, &work2, None, None, None, None).unwrap();
        assert!(refreshed2 >= 3); // 0.img + romfs.img + aoc/3.img
        let r2_after = RomfsImage::open(&romfs2).unwrap();
        assert!(r2_after.find("System/Version.txt").is_none());
        assert!(r2_after.find(".nrr/AllDll.Nin_Ounce_NVN2.nrr").is_some());
        assert!(RomfsImage::open(&sib0_2).unwrap().find("System/Version.txt").is_some());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn pack_nx_combined_1g_1u_with_sparse_base_and_bktr_patch() {
        use crate::ffi;
        use crate::nso_rewrite::test_helpers::build_nso0;
        use crate::nx_archive::test_helpers::{build_encrypted_nca3, build_pfs0, build_switch_romfs};
        use crate::romfs_img::RomfsImage;

        fn build_cnmt_bytes(
            tid: u64,
            version: u32,
            meta_type: u8,
            records: &[([u8; 16], u8)],
        ) -> Vec<u8> {
            let mut out = vec![0u8; 0x20];
            out[0..8].copy_from_slice(&tid.to_le_bytes());
            out[8..12].copy_from_slice(&version.to_le_bytes());
            out[12] = meta_type;
            out[14..16].copy_from_slice(&0u16.to_le_bytes()); // ext_hdr_size = 0
            out[16..18].copy_from_slice(&(records.len() as u16).to_le_bytes());
            for (cid, rtype) in records {
                let mut rec = [0u8; 0x38];
                rec[0x20..0x30].copy_from_slice(cid);
                rec[0x36] = *rtype;
                out.extend_from_slice(&rec);
            }
            out
        }

        fn build_bktr_reloc_table(total_end: u64, entries: &[(u64, u64, i32)]) -> Vec<u8> {
            let mut tbl = vec![0u8; 0x8000];
            // Header node (0x4000 bytes)
            tbl[4..8].copy_from_slice(&1u32.to_le_bytes()); // num_buckets = 1
            tbl[8..16].copy_from_slice(&total_end.to_le_bytes());
            tbl[16..24].copy_from_slice(&0u64.to_le_bytes()); // bucket 0 base offset
            // Bucket 0 at 0x4000
            let b = 0x4000usize;
            tbl[b + 4..b + 8].copy_from_slice(&(entries.len() as u32).to_le_bytes());
            tbl[b + 8..b + 16].copy_from_slice(&total_end.to_le_bytes());
            for (i, (voff, poff, sidx)) in entries.iter().enumerate() {
                let eo = b + 16 + i * 20;
                tbl[eo..eo + 8].copy_from_slice(&voff.to_le_bytes());
                tbl[eo + 8..eo + 16].copy_from_slice(&poff.to_le_bytes());
                tbl[eo + 16..eo + 20].copy_from_slice(&sidx.to_le_bytes());
            }
            tbl
        }

        fn build_bktr_ctrex_table(total_end: u64, entries: &[(u64, u32)]) -> Vec<u8> {
            let mut tbl = vec![0u8; 0x8000];
            tbl[4..8].copy_from_slice(&1u32.to_le_bytes());
            tbl[8..16].copy_from_slice(&total_end.to_le_bytes());
            tbl[16..24].copy_from_slice(&0u64.to_le_bytes());
            let b = 0x4000usize;
            tbl[b + 4..b + 8].copy_from_slice(&(entries.len() as u32).to_le_bytes());
            tbl[b + 8..b + 16].copy_from_slice(&total_end.to_le_bytes());
            for (i, (off, gen)) in entries.iter().enumerate() {
                let eo = b + 16 + i * 16;
                tbl[eo..eo + 8].copy_from_slice(&off.to_le_bytes());
                tbl[eo + 12..eo + 16].copy_from_slice(&gen.to_le_bytes());
            }
            tbl
        }

        let dir = std::env::temp_dir().join(format!(
            "nx18_sparse_1g1u_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x42u8; 32];
        let kak_app_00 = [0x55u8; 16];
        let ctr_key = [0x77u8; 16];
        let app_tid = 0x0100_4A40_10FE_A000u64;
        let upd_tid = app_tid | 0x800;
        let subprog_tid = app_tid + 1;

        let keys_txt = format!(
            "header_key = {}\nkey_area_key_application_00 = {}\n",
            header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
        );
        let keys_path = dir.join("prod.keys");
        fs::write(&keys_path, keys_txt).unwrap();

        // Build valid merged RomFS spanning both patch (storage 1) and sparse base (storage 0)
        let base_blob: Vec<u8> = (0..0x4000u32)
            .map(|i| ((i.wrapping_mul(29) ^ 0xA5) & 0xFF) as u8)
            .collect();
        let patch_blob: Vec<u8> = (0..0x2400u32)
            .map(|i| ((i.wrapping_mul(17) ^ 0x5A) & 0xFF) as u8)
            .collect();
        let merged_romfs = build_switch_romfs(&[
            ("patched.bin", &patch_blob),
            ("base_only.bin", &base_blob),
        ]);
        let split = 0x2000usize;
        assert!(merged_romfs.len() > split + 0x1000);
        let part0 = &merged_romfs[..split];
        let part1 = &merged_romfs[split..];
        let part0_padded_len = (part0.len() + 0x1FF) & !0x1FF;
        let part1_padded_len = (part1.len() + 0x1FF) & !0x1FF;

        // --- 1. Sparse Base Program NCA (0x80):
        //     sec 0 = sparse-empty ExeFS (virtual range beyond file end, table_size=0)
        //     sec 1 = AES-CTR + Sparse BKTR RomFS (virtual gap [0..0x8000), physical data at 0x4000)
        //     sec 2 = plaintext Logo PFS0 (NintendoLogo.png, StartupMovie.gif)
        let logo_pfs = build_pfs0(&[
            ("NintendoLogo.png", b"\x89PNG_LOGO"),
            ("StartupMovie.gif", b"GIF89a_MOVIE"),
        ]);
        let logo_start = 0xC00u64;
        let logo_end = 0x4000u64;
        assert!(logo_pfs.len() as u64 <= logo_end - logo_start);

        let base_sec1_start = 0x4000u64;
        let base_virt_part1 = 0x8000u64;
        let base_sec1_virt_size = base_virt_part1 + part1_padded_len as u64;
        let base_sec1_end = base_sec1_start + base_sec1_virt_size;
        let base_sec0_start = (base_sec1_end + 0x3FFF) & !0x3FFF;
        let base_sec0_end = base_sec0_start + 0x4000;
        let base_sec1_ctr_raw = 0x0000_0002_0000_0000u64;
        let base_sec1_ctr_upper = base_sec1_ctr_raw.to_be_bytes();
        let base_sparse_phys = 0x4000u64;
        let base_sparse_tbl_off = part1_padded_len as u64;
        let base_sparse_tbl_sz = 0x8000u64;
        let base_file_end = base_sparse_phys + base_sparse_tbl_off + base_sparse_tbl_sz;
        assert!(
            base_sec1_end > base_file_end || base_sec0_end > base_file_end,
            "sparse virtual section must extend beyond physical NCA size"
        );

        let mut base_hdr = vec![0u8; 0xC00];
        base_hdr[0x200..0x204].copy_from_slice(b"NCA3");
        base_hdr[0x205] = 0; // Program
        base_hdr[0x208..0x210].copy_from_slice(&base_file_end.to_le_bytes());
        base_hdr[0x210..0x218].copy_from_slice(&app_tid.to_le_bytes());
        let mut key_area = [0u8; 64];
        key_area[0x20..0x30].copy_from_slice(&ctr_key);
        ffi::aes128_ecb_encrypt(&kak_app_00, &mut key_area).unwrap();
        base_hdr[0x300..0x340].copy_from_slice(&key_area);

        // sec 0: sparse-empty ExeFS
        base_hdr[0x240..0x244].copy_from_slice(&((base_sec0_start / 0x200) as u32).to_le_bytes());
        base_hdr[0x244..0x248].copy_from_slice(&((base_sec0_end / 0x200) as u32).to_le_bytes());
        {
            let fs0 = &mut base_hdr[0x400..0x600];
            fs0[0..2].copy_from_slice(&2u16.to_le_bytes());
            fs0[2] = 1; // PFS0
            fs0[3] = 2; // PFS0 hash
            fs0[4] = 3; // AES-CTR
            fs0[0x148..0x150].copy_from_slice(&0u64.to_le_bytes()); // table_offset = 0
            fs0[0x150..0x158].copy_from_slice(&0u64.to_le_bytes()); // table_size = 0
            fs0[0x158..0x15C].copy_from_slice(b"BKTR");
            fs0[0x160..0x164].copy_from_slice(&0u32.to_le_bytes()); // entry_count = 0
            fs0[0x168..0x170].copy_from_slice(&base_file_end.to_le_bytes()); // physical_offset
            fs0[0x170..0x172].copy_from_slice(&1u16.to_le_bytes()); // generation
        }
        // sec 1: AES-CTR + Sparse BKTR RomFS
        base_hdr[0x250..0x254].copy_from_slice(&((base_sec1_start / 0x200) as u32).to_le_bytes());
        base_hdr[0x254..0x258].copy_from_slice(&((base_sec1_end / 0x200) as u32).to_le_bytes());
        {
            let fs1 = &mut base_hdr[0x600..0x800];
            fs1[0..2].copy_from_slice(&2u16.to_le_bytes());
            fs1[2] = 0; // RomFS
            fs1[3] = 3; // IVFC
            fs1[4] = 3; // AES-CTR
            fs1[0x08..0x0C].copy_from_slice(b"IVFC");
            fs1[0x14..0x18].copy_from_slice(&2u32.to_le_bytes());
            fs1[0x18..0x20].copy_from_slice(&0u64.to_le_bytes());
            fs1[0x20..0x28].copy_from_slice(&base_sec1_virt_size.to_le_bytes());
            fs1[0x140..0x148].copy_from_slice(&base_sec1_ctr_raw.to_le_bytes());
            fs1[0x148..0x150].copy_from_slice(&base_sparse_tbl_off.to_le_bytes());
            fs1[0x150..0x158].copy_from_slice(&base_sparse_tbl_sz.to_le_bytes());
            fs1[0x158..0x15C].copy_from_slice(b"BKTR");
            fs1[0x160..0x164].copy_from_slice(&1u32.to_le_bytes());
            fs1[0x168..0x170].copy_from_slice(&base_sparse_phys.to_le_bytes());
            fs1[0x170..0x172].copy_from_slice(&1u16.to_le_bytes());
        }
        // sec 2: plaintext Logo PFS0
        base_hdr[0x260..0x264].copy_from_slice(&((logo_start / 0x200) as u32).to_le_bytes());
        base_hdr[0x264..0x268].copy_from_slice(&((logo_end / 0x200) as u32).to_le_bytes());
        {
            let fs2 = &mut base_hdr[0x800..0xA00];
            fs2[0..2].copy_from_slice(&2u16.to_le_bytes());
            fs2[2] = 1; // PFS0
            fs2[3] = 2; // PFS0 hash
            fs2[4] = 1; // None (plaintext)
            fs2[0x40..0x48].copy_from_slice(&0u64.to_le_bytes());
            fs2[0x48..0x50].copy_from_slice(&(logo_pfs.len() as u64).to_le_bytes());
        }
        ffi::aes128_xts_nintendo_encrypt(&header_key, 0, &mut base_hdr).unwrap();

        let mut base_nca = base_hdr;
        let mut logo_buf = vec![0u8; (logo_end - logo_start) as usize];
        logo_buf[..logo_pfs.len()].copy_from_slice(&logo_pfs);
        base_nca.extend_from_slice(&logo_buf);

        // Encrypt physical sparse chunk at virtual NCA offset `base_sec1_start + base_virt_part1`
        let mut sparse_chunk = vec![0u8; part1_padded_len];
        sparse_chunk[..part1.len()].copy_from_slice(part1);
        ffi::aes128_ctr_crypt_offset(
            &ctr_key,
            &base_sec1_ctr_upper,
            base_sec1_start + base_virt_part1,
            &mut sparse_chunk,
        )
        .unwrap();
        base_nca.extend_from_slice(&sparse_chunk);

        // Encrypt sparse BKTR table with generation=1 at physical table offset
        let mut sparse_tbl = build_bktr_reloc_table(
            base_sec1_virt_size,
            &[(0, 0, 1), (base_virt_part1, 0, 0)],
        );
        let mut sparse_tbl_ctr_upper = [0u8; 8];
        sparse_tbl_ctr_upper[0..4].copy_from_slice(&base_sec1_ctr_upper[0..4]);
        sparse_tbl_ctr_upper[5] = 1; // generation = 1
        ffi::aes128_ctr_crypt_offset(
            &ctr_key,
            &sparse_tbl_ctr_upper,
            base_sparse_phys + base_sparse_tbl_off,
            &mut sparse_tbl,
        )
        .unwrap();
        base_nca.extend_from_slice(&sparse_tbl);
        assert_eq!(base_nca.len() as u64, base_file_end);

        // --- 2. Patch Program 0 NCA (0x81) with tid == app_tid (NOT 0x800!) + AesCtrEx + BKTR ---
        let npdm = build_synthetic_npdm(app_tid);
        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let patch_exefs = build_pfs0(&[("main", &main_nso), ("main.npdm", &npdm)]);
        let patch_sec0_start = 0xC00u64;
        let patch_sec0_len = ((patch_exefs.len() as u64 + 0x1FF) & !0x1FF).max(0x200);
        let patch_sec0_end = patch_sec0_start + patch_sec0_len;
        let patch_sec1_start = patch_sec0_end;
        let reloc_off = part0_padded_len as u64;
        let ctrex_off = reloc_off + 0x8000;
        let patch_sec1_size = ctrex_off + 0x8000;
        let patch_sec1_end = patch_sec1_start + patch_sec1_size;

        let patch_sec0_ctr_raw = 0x0000_0001_0000_0002u64;
        let patch_sec1_ctr_raw = 0x0000_0005_0000_0000u64;
        let patch_sec1_ctr_upper = patch_sec1_ctr_raw.to_be_bytes();

        let mut patch_hdr = vec![0u8; 0xC00];
        patch_hdr[0x200..0x204].copy_from_slice(b"NCA3");
        patch_hdr[0x205] = 0; // Program
        patch_hdr[0x208..0x210].copy_from_slice(&patch_sec1_end.to_le_bytes());
        patch_hdr[0x210..0x218].copy_from_slice(&app_tid.to_le_bytes()); // same tid as base!
        patch_hdr[0x300..0x340].copy_from_slice(&key_area);

        // sec 0: ExeFS
        patch_hdr[0x240..0x244].copy_from_slice(&((patch_sec0_start / 0x200) as u32).to_le_bytes());
        patch_hdr[0x244..0x248].copy_from_slice(&((patch_sec0_end / 0x200) as u32).to_le_bytes());
        {
            let fs0 = &mut patch_hdr[0x400..0x600];
            fs0[0..2].copy_from_slice(&2u16.to_le_bytes());
            fs0[2] = 1;
            fs0[3] = 2;
            fs0[4] = 3; // AES-CTR
            fs0[0x40..0x48].copy_from_slice(&0u64.to_le_bytes());
            fs0[0x48..0x50].copy_from_slice(&(patch_exefs.len() as u64).to_le_bytes());
            fs0[0x140..0x148].copy_from_slice(&patch_sec0_ctr_raw.to_le_bytes());
        }
        // sec 1: AesCtrEx + BKTR RomFS
        patch_hdr[0x250..0x254].copy_from_slice(&((patch_sec1_start / 0x200) as u32).to_le_bytes());
        patch_hdr[0x254..0x258].copy_from_slice(&((patch_sec1_end / 0x200) as u32).to_le_bytes());
        {
            let fs1 = &mut patch_hdr[0x600..0x800];
            fs1[0..2].copy_from_slice(&2u16.to_le_bytes());
            fs1[2] = 0; // RomFS
            fs1[3] = 3; // IVFC
            fs1[4] = 4; // AesCtrEx
            fs1[0x08..0x0C].copy_from_slice(b"IVFC");
            fs1[0x14..0x18].copy_from_slice(&2u32.to_le_bytes());
            fs1[0x18..0x20].copy_from_slice(&0u64.to_le_bytes());
            fs1[0x20..0x28].copy_from_slice(&(merged_romfs.len() as u64).to_le_bytes());
            // PatchInfo: Relocation at +0x100, AesCtrEx at +0x120
            fs1[0x100..0x108].copy_from_slice(&reloc_off.to_le_bytes());
            fs1[0x108..0x110].copy_from_slice(&0x8000u64.to_le_bytes());
            fs1[0x110..0x114].copy_from_slice(b"BKTR");
            fs1[0x118..0x11C].copy_from_slice(&2u32.to_le_bytes());
            fs1[0x120..0x128].copy_from_slice(&ctrex_off.to_le_bytes());
            fs1[0x128..0x130].copy_from_slice(&0x8000u64.to_le_bytes());
            fs1[0x130..0x134].copy_from_slice(b"BKTR");
            fs1[0x138..0x13C].copy_from_slice(&1u32.to_le_bytes());
            fs1[0x140..0x148].copy_from_slice(&patch_sec1_ctr_raw.to_le_bytes());
        }
        ffi::aes128_xts_nintendo_encrypt(&header_key, 0, &mut patch_hdr).unwrap();

        let mut patch_nca = patch_hdr;
        let mut enc_exefs = vec![0u8; patch_sec0_len as usize];
        enc_exefs[..patch_exefs.len()].copy_from_slice(&patch_exefs);
        ffi::aes128_ctr_crypt_offset(
            &ctr_key,
            &patch_sec0_ctr_raw.to_be_bytes(),
            patch_sec0_start,
            &mut enc_exefs,
        )
        .unwrap();
        patch_nca.extend_from_slice(&enc_exefs);

        // Patch RomFS data encrypted with AesCtrEx generation 2
        let mut gen2_upper = [0u8; 8];
        gen2_upper[0..4].copy_from_slice(&patch_sec1_ctr_upper[0..4]);
        gen2_upper[4..8].copy_from_slice(&2u32.to_be_bytes());
        let mut enc_part0 = vec![0u8; part0_padded_len];
        enc_part0[..part0.len()].copy_from_slice(part0);
        ffi::aes128_ctr_crypt_offset(&ctr_key, &gen2_upper, patch_sec1_start, &mut enc_part0)
            .unwrap();
        patch_nca.extend_from_slice(&enc_part0);

        let mut enc_reloc = build_bktr_reloc_table(
            merged_romfs.len() as u64,
            &[(0, 0, 1), (split as u64, base_virt_part1, 0)],
        );
        ffi::aes128_ctr_crypt_offset(
            &ctr_key,
            &patch_sec1_ctr_upper,
            patch_sec1_start + reloc_off,
            &mut enc_reloc,
        )
        .unwrap();
        patch_nca.extend_from_slice(&enc_reloc);

        let mut enc_ctrex = build_bktr_ctrex_table(patch_sec1_size, &[(0, 2)]);
        ffi::aes128_ctr_crypt_offset(
            &ctr_key,
            &patch_sec1_ctr_upper,
            patch_sec1_start + ctrex_off,
            &mut enc_ctrex,
        )
        .unwrap();
        patch_nca.extend_from_slice(&enc_ctrex);

        // --- 3. Secondary Patch Sub-Program NCA (01004A4010FEA001) to ensure it is not confused with Program 0 ---
        let subprog_romfs = build_switch_romfs(&[("sub.bin", b"SUB_PROGRAM")]);
        let subprog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            subprog_tid,
            None,
            Some(&subprog_romfs),
        );

        // --- 4. Control NCAs (base 1.1.0, patch 1.2.0) + CNMT Meta NCAs (0x80 + 0x81) ---
        let base_ctrl_romfs = build_switch_romfs(&[(
            "control.nacp",
            &build_synthetic_nacp("Bayonetta 3", "Nintendo", "1.1.0"),
        )]);
        let base_ctrl_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            2,
            app_tid,
            None,
            Some(&base_ctrl_romfs),
        );
        let patch_ctrl_romfs = build_switch_romfs(&[(
            "control.nacp",
            &build_synthetic_nacp("Bayonetta 3", "Nintendo", "1.2.0"),
        )]);
        let patch_ctrl_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            2,
            app_tid,
            None,
            Some(&patch_ctrl_romfs),
        );

        let cid_base_prog = [0x11u8; 16];
        let cid_base_ctrl = [0x12u8; 16];
        let cid_patch_prog = [0x21u8; 16];
        let cid_patch_sub = [0x22u8; 16];
        let cid_patch_ctrl = [0x23u8; 16];

        let base_cnmt_pfs = build_pfs0(&[(
            "Application_01004a4010fea000.cnmt",
            &build_cnmt_bytes(app_tid, 65536, 0x80, &[(cid_base_prog, 1), (cid_base_ctrl, 3)]),
        )]);
        let base_cnmt_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            1,
            app_tid,
            Some(&base_cnmt_pfs),
            None,
        );
        let patch_cnmt_pfs = build_pfs0(&[(
            "Patch_01004a4010fea800.cnmt",
            &build_cnmt_bytes(
                upd_tid,
                131072,
                0x81,
                &[(cid_patch_prog, 1), (cid_patch_sub, 1), (cid_patch_ctrl, 3)],
            ),
        )]);
        let patch_cnmt_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            1,
            upd_tid,
            Some(&patch_cnmt_pfs),
            None,
        );

        let nsp = build_pfs0(&[
            ("11111111111111111111111111111111.nca", &base_nca),
            ("12121212121212121212121212121212.nca", &base_ctrl_nca),
            ("21212121212121212121212121212121.nca", &patch_nca),
            ("22222222222222222222222222222222.nca", &subprog_nca),
            ("23232323232323232323232323232323.nca", &patch_ctrl_nca),
            ("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.cnmt.nca", &base_cnmt_nca),
            ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.cnmt.nca", &patch_cnmt_nca),
        ]);
        let nsp_path = dir.join("Bayonetta 3 [01004A4010FEA000] [v131072] (1G+1U).nsp");
        fs::write(&nsp_path, &nsp).unwrap();

        // 1. Scan combined (1G+1U).nsp
        let scanned = scan_switch_packages_for_nx(&dir, Some(&keys_path), None).unwrap();
        assert_eq!(scanned.title_id, "01004A4010FEA000");
        assert_eq!(scanned.name, "Bayonetta 3");
        assert!(scanned.warnings.is_empty(), "unexpected warnings: {:?}", scanned.warnings);
        let base_entry = scanned.base.expect("base entry present");
        assert_eq!(base_entry.version, 131072);
        assert_eq!(base_entry.display_version.as_deref(), Some("1.2.0"));

        // 2. Convert combined (1G+1U).nsp -> .nx
        let out_nx = dir.join("Bayonetta 3.nx");
        let conv = convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: nsp_path.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: false,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(conv.title_id, "01004A4010FEA000");
        assert_eq!(conv.version_count, 1);

        // 3. Verify .nx integrity, snapshot contents, and no Logo PFS0 mis-extraction
        let nx = NxArchive::open(&out_nx).unwrap();
        nx.verify_all().unwrap();
        assert_eq!(nx.snapshots.len(), 1);
        let s = &nx.snapshots[0];
        assert_eq!(s.snap_type, SNAP_UPDATE);
        assert_eq!(s.version, 131072);
        assert_eq!(s.display_version.as_deref(), Some("1.2.0"));
        assert!(nx.find_path(s.root, "exefs/main").is_some());
        assert!(nx.find_path(s.root, "exefs/main.npdm").is_some());
        assert!(
            nx.find_path(s.root, "exefs/NintendoLogo.png").is_none(),
            "Logo PFS0 must never be extracted as ExeFS"
        );
        let (_, f_base) = nx.find_path(s.root, "romfs/base_only.bin").unwrap();
        assert_eq!(nx.read_file(f_base, true).unwrap(), base_blob);
        let (_, f_patch) = nx.find_path(s.root, "romfs/patched.bin").unwrap();
        assert_eq!(nx.read_file(f_patch, true).unwrap(), patch_blob);
        drop(nx);

        // 4. Verify extraction from the generated .nx cartridge
        let work = dir.join("work_extract");
        let romfs_img = work.join("romfs.img");
        let aoc_dir = work.join("aoc");
        let ext = extract_nx_to_cartridge(
            &out_nx,
            None,
            None,
            &work,
            &romfs_img,
            &aoc_dir,
            "nx_virtual",
            out_nx.to_str().unwrap(),
            out_nx.to_str().unwrap(),
        )
        .unwrap();
        assert_eq!(ext.title_id, "01004A4010FEA000");
        assert_eq!(ext.modules, vec!["main"]);
        let img = RomfsImage::open(&romfs_img).unwrap();
        assert_eq!(img.read_entry_by_name("base_only.bin").unwrap(), base_blob);
        assert_eq!(img.read_entry_by_name("patched.bin").unwrap(), patch_blob);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn n18c_exclusive_seal_hides_payload_and_rejects_unsealed_nxar_forgery() {
        use crate::nso_rewrite::test_helpers::build_nso0;
        use crate::nx_archive::test_helpers::{
            build_encrypted_nca3, build_pfs0, build_switch_romfs,
        };

        let dir = std::env::temp_dir().join(format!(
            "nx18_n18c_seal_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x91u8; 32];
        let kak_app_00 = [0x92u8; 16];
        let ctr_key = [0x93u8; 16];
        let tid = 0x0100_7777_8888_0000u64;
        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let marker = b"NX18_EXCLUSIVE_CANARY_PAYLOAD_DO_NOT_EXPOSURE_0123456789ABCDEF";
        let romfs_blob = marker.repeat(1024);
        let romfs = build_switch_romfs(&[("canary/data.bin", &romfs_blob)]);
        let prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );
        let nsp_path = dir.join("base.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        let out_nx = dir.join("sealed.nx");
        convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: nsp_path.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();

        // 1. Inspect raw wire bytes on disk: MUST carry N18C header + NX18S001 + non-zero nonce,
        //    and MUST NOT leak plaintext NXCT/NXMF/NXMD/Zstd magic or RomFS canary payload.
        let raw_bytes = fs::read(&out_nx).unwrap();
        assert_eq!(&raw_bytes[0..4], NX18_MAGIC);
        assert_eq!(&raw_bytes[NX_PAGE..NX_PAGE + 4], NX18_MAGIC);
        assert_eq!(&raw_bytes[228..236], NX18_SEAL_TAG);
        assert_ne!(&raw_bytes[236..252], &[0u8; 16]);
        let payload = &raw_bytes[NX_DATA_START as usize..];
        assert!(!payload.windows(4).any(|w| w == b"NXCT"), "plaintext NXCT leaked");
        assert!(!payload.windows(4).any(|w| w == b"NXMF"), "plaintext NXMF leaked");
        assert!(!payload.windows(4).any(|w| w == b"\x28\xB5\x2F\xFD"), "plaintext Zstd magic leaked");
        assert!(!payload.windows(marker.len()).any(|w| w == marker), "plaintext RomFS payload leaked");

        // 2. NX18 reader & full CRC-32C + SHA-256 verification succeed seamlessly.
        let insp = inspect_nx_archive_ex(&out_nx, true).unwrap();
        assert!(insp.is_nx18_sealed);
        assert!(insp.verified_integrity);

        // 3. Forging header slots back to plain NXFormat ("NXAR", zero reserved, standard CRC-32C)
        //    MUST fail to open because the entire payload [8192..EOF) is NX18-sealed ciphertext.
        let forged_nx = dir.join("forged_nxar.nx");
        let mut forged = raw_bytes.clone();
        for &slot_off in &[0usize, NX_PAGE] {
            forged[slot_off..slot_off + 4].copy_from_slice(LEGACY_NX_MAGIC);
            forged[slot_off + 228..slot_off + 252].fill(0);
            let plain_crc = crc32c(&forged[slot_off..slot_off + 252]);
            forged[slot_off + 252..slot_off + 256].copy_from_slice(&plain_crc.to_le_bytes());
        }
        fs::write(&forged_nx, &forged).unwrap();
        let err = NxArchive::open(&forged_nx)
            .err()
            .expect("forged unsealed NXAR header must fail on sealed payload");
        assert_eq!(error_code(&err), Some("catalog_hash"));

        // 4. Verify enriching a legacy unsealed NXAR fixture upgrades it to N18C!
        let fixture_src = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../tests/fixtures/nx/minimal_valid.nx");
        if fixture_src.is_file() {
            let legacy_copy = dir.join("legacy_upgrade.nx");
            fs::copy(&fixture_src, &legacy_copy).unwrap();
            assert!(!NxArchive::open(&legacy_copy).unwrap().is_nx18_sealed);
            let extra = dir.join("upgrade_extra");
            fs::create_dir_all(extra.join("nx18")).unwrap();
            fs::write(extra.join("nx18/note.txt"), b"upgraded").unwrap();
            enrich_nx_archive(
                &EnrichNxSpec {
                    nx_path: legacy_copy.to_string_lossy().into_owned(),
                    extra_tree_dir: Some(extra.to_string_lossy().into_owned()),
                    pso_seed_tsv_path: None,
                    add_update_paths: Vec::new(),
                    add_dlc_paths: Vec::new(),
                    prod_keys_path: None,
                    compress_zstd: true,
                    out_result_json: None,
                },
                |_, _| {},
            )
            .unwrap();
            let upgraded = inspect_nx_archive_ex(&legacy_copy, true).unwrap();
            assert!(upgraded.is_nx18_sealed, "enriched legacy cart must be upgraded to N18C");
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sealed_nx_enrich_extract_pso_seed_roundtrip_and_multi_program_inspection() {
        use crate::nso_rewrite::test_helpers::build_nso0;
        use crate::nx_archive::test_helpers::{
            build_encrypted_nca3, build_pfs0, build_switch_romfs,
        };

        let dir = std::env::temp_dir().join(format!(
            "nx18_pso_m7_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x41u8; 32];
        let kak_app_00 = [0x42u8; 16];
        let ctr_key = [0x43u8; 16];
        let tid = 0x0100_ABCD_EF00_0000u64;
        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let romfs = build_switch_romfs(&[("hello.txt", b"world")]);
        let prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );
        let nsp_path = dir.join("base.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        let out_nx = dir.join("pso_roundtrip.nx");
        convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: nsp_path.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();

        // Initially no PSO seed
        assert!(extract_pso_seed_from_nx(&out_nx).unwrap().is_none());

        // Enrich with first PSO seed TSV
        let seed1 = dir.join("seed1.tsv");
        fs::write(&seed1, "# NX18 PSO\nS\taa11\t0\nR\tbb22\t1\n").unwrap();
        let r1 = enrich_nx_archive(
            &EnrichNxSpec {
                nx_path: out_nx.to_string_lossy().into_owned(),
                extra_tree_dir: None,
                pso_seed_tsv_path: Some(seed1.to_string_lossy().into_owned()),
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(r1.pso_seed_rows, 2);
        assert_eq!(r1.pso_added_rows, 2);
        assert!(inspect_nx_archive_ex(&out_nx, true).unwrap().is_nx18_sealed);

        // Enrich again with overlapping seed TSV -> merges & preserves header
        let seed2 = dir.join("seed2.tsv");
        fs::write(&seed2, "# other\nR\tbb22\t1\nC\tcc33\t2\n").unwrap();
        let r2 = enrich_nx_archive(
            &EnrichNxSpec {
                nx_path: out_nx.to_string_lossy().into_owned(),
                extra_tree_dir: None,
                pso_seed_tsv_path: Some(seed2.to_string_lossy().into_owned()),
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(r2.pso_seed_rows, 3);
        assert_eq!(r2.pso_added_rows, 1);

        let extracted = extract_pso_seed_from_nx(&out_nx).unwrap().unwrap();
        assert_eq!(extracted, "# NX18 PSO\nS\taa11\t0\nR\tbb22\t1\nC\tcc33\t2\n");

        // extract_nx_playable_payload merges nx18_pso/pso_user.tsv into out_dir/pso_user.tsv
        let stage_out = dir.join("stage_out");
        fs::create_dir_all(&stage_out).unwrap();
        fs::write(stage_out.join("pso_user.tsv"), "S\taa11\t0\nM\tdd44\t3\n").unwrap();
        let _ = extract_nx_playable_payload(&out_nx, &stage_out, None).unwrap();
        assert_eq!(
            fs::read_to_string(stage_out.join("pso_user.tsv")).unwrap(),
            "S\taa11\t0\nM\tdd44\t3\nR\tbb22\t1\nC\tcc33\t2\n"
        );

        // Single-program inspection populates programs and has_switch2_edition == false
        let insp_single = inspect_nx_archive_ex(&out_nx, false).unwrap();
        assert_eq!(insp_single.programs.len(), 1);
        assert_eq!(insp_single.programs[0].program_index, 0);
        assert!(!insp_single.programs[0].is_switch2);
        assert!(!insp_single.has_switch2_edition);

        // Multi-program Switch 2 Edition inspection sets has_switch2_edition == true
        let sw2_ed_nx = dir.join("sw2_edition.nx");
        let p0_id = 0x0100_7EF0_0011_E000u64;
        let p1_id = 0x0400_7EF0_0011_E001u64;
        let npdm = build_synthetic_npdm(p1_id);
        {
            let partial = dir.join("sw2_edition.nx.part");
            let mut man = NxWriterManifest::create(&partial, 18, false).unwrap();
            let mut t0 = BTreeMap::new();
            t0.insert("exefs/main".to_string(), InputSource::Memory(main_nso.clone()));
            t0.insert("romfs/base.bin".to_string(), InputSource::Memory(b"P0".to_vec()));
            let r0 = man.add_tree(t0).unwrap();
            let n0 = man.identity_nodes(r0);
            let s0: u64 = n0.iter().filter(|(_, k, _)| *k == 2).map(|(_, _, t)| man.files[*t].size).sum();
            let id0 = compute_snapshot_identity(2, p1_id, p0_id, SNAP_BASE, 0, [0u8; 16], &n0, &man.files);

            let mut t1 = BTreeMap::new();
            t1.insert("exefs/main".to_string(), InputSource::Memory(main_nso));
            t1.insert("exefs/main.npdm".to_string(), InputSource::Memory(npdm));
            t1.insert("romfs/sw2.bin".to_string(), InputSource::Memory(b"P1".to_vec()));
            let r1 = man.add_tree(t1).unwrap();
            let n1 = man.identity_nodes(r1);
            let s1: u64 = n1.iter().filter(|(_, k, _)| *k == 2).map(|(_, _, t)| man.files[*t].size).sum();
            let id1 = compute_snapshot_identity(2, p1_id, p1_id, SNAP_BASE, 0, [0u8; 16], &n1, &man.files);

            let pending = vec![
                PendingSnapshot {
                    snap_type: SNAP_BASE,
                    program_slot: Some(0),
                    version: 0,
                    root: r0,
                    logical_size: s0,
                    display_version: Some("1.0.0".to_string()),
                    content_id: [0u8; 16],
                    addon_tid: None,
                    build_id: [0u8; 32],
                    identity: id0,
                    ctrl: None,
                },
                PendingSnapshot {
                    snap_type: SNAP_BASE,
                    program_slot: Some(1),
                    version: 0,
                    root: r1,
                    logical_size: s1,
                    display_version: Some("1.0.0".to_string()),
                    content_id: [0u8; 16],
                    addon_tid: None,
                    build_id: [0u8; 32],
                    identity: id1,
                    ctrl: None,
                },
            ];
            let spec = ConvertToNxSpec {
                base_path: String::new(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: String::new(),
                compress_zstd: false,
                out_nx_path: sw2_ed_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            };
            finalize_converted_nx(
                p1_id,
                p1_id,
                &[(p0_id, 0), (p1_id, 1)],
                2,
                pending,
                0,
                man,
                &spec,
                &partial,
                &sw2_ed_nx,
                Instant::now(),
                &mut |_| {},
            )
            .unwrap();
        }
        let insp_sw2 = inspect_nx_archive_ex(&sw2_ed_nx, true).unwrap();
        assert!(insp_sw2.is_nx18_sealed);
        assert_eq!(insp_sw2.programs.len(), 2);
        assert_eq!(insp_sw2.programs[0].program_index, 0);
        assert!(!insp_sw2.programs[0].is_switch2);
        assert_eq!(insp_sw2.programs[1].program_index, 1);
        assert!(insp_sw2.programs[1].is_switch2);
        assert!(insp_sw2.has_switch2_edition);

        let _ = fs::remove_dir_all(&dir);
    }
}
