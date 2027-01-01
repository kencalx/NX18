//! Clean-room Nintendo Switch archive (.nsp / .xci / .nsz / .xcz / plain DNCA folder)
//! decryptor & extractor for on-device iOS/macOS cartridge building.
//!
//! Security rule: NEVER print or include key material (`prod.keys`, titlekeys, AES keys)
//! in logs or error messages.

use crate::ffi;
use crate::romfs_img::{RomfsImage, ALIGN, HEAD_SIZE, MAGIC1};
use anyhow::{anyhow, bail, Context, Result};
use flate2::read::DeflateDecoder;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufWriter, Read, Seek, SeekFrom, Write};
use crate::io_at::FileReadAt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::UNIX_EPOCH;

const COPY_CHUNK: usize = 4 << 20; // 4 MiB streaming buffer (iOS memory budget)
const MAX_ROMFS_ENTRIES: usize = 2_000_000;
const MAX_READ_VEC_BYTES: usize = 512 << 20;
const MAX_META_TABLE_BYTES: u64 = 256 << 20;
const MAX_NACP_BYTES: u64 = 1 << 20;
const MAX_TICKET_BYTES: u64 = 1 << 20;
const BKTR_NODE_SIZE: usize = 0x4000;

// ---------- Random-access storage abstraction ----------

pub trait ReadAt: Send + Sync {
    fn len(&self) -> u64;
    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()>;

    fn read_vec(&self, off: u64, len: usize) -> Result<Vec<u8>> {
        if len > MAX_READ_VEC_BYTES {
            bail!("read_vec length {len} exceeds cap ({MAX_READ_VEC_BYTES} B)");
        }
        let mut buf = Vec::new();
        buf.try_reserve_exact(len)
            .with_context(|| format!("read_vec allocation failed for {len} bytes"))?;
        buf.resize(len, 0);
        if len > 0 {
            self.read_exact_at(off, &mut buf)?;
        }
        Ok(buf)
    }
}

pub struct FileStorage {
    file: File,
    len: u64,
}

impl FileStorage {
    pub fn open(path: &Path) -> Result<Arc<Self>> {
        let file = File::open(path).with_context(|| format!("open {}", path.display()))?;
        let len = file.metadata()?.len();
        Ok(Arc::new(Self { file, len }))
    }
}

impl ReadAt for FileStorage {
    fn len(&self) -> u64 {
        self.len
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        if off.saturating_add(buf.len() as u64) > self.len {
            bail!(
                "file read out of bounds ({off:#x}+{} > {:#x})",
                buf.len(),
                self.len
            );
        }
        self.file.read_exact_at(buf, off)?;
        Ok(())
    }
}

pub struct VecStorage(pub Vec<u8>);

impl ReadAt for VecStorage {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        let s = off as usize;
        let e = s.checked_add(buf.len()).context("VecStorage offset overflow")?;
        if e > self.0.len() {
            bail!("VecStorage read out of bounds ({s:#x}..{e:#x} > {:#x})", self.0.len());
        }
        buf.copy_from_slice(&self.0[s..e]);
        Ok(())
    }
}

pub struct SubStorage {
    inner: Arc<dyn ReadAt>,
    base: u64,
    len: u64,
}

impl SubStorage {
    pub fn new(inner: Arc<dyn ReadAt>, base: u64, len: u64) -> Result<Arc<Self>> {
        if base.saturating_add(len) > inner.len() {
            bail!(
                "SubStorage out of bounds ({base:#x}+{len:#x} > {:#x})",
                inner.len()
            );
        }
        Ok(Arc::new(Self { inner, base, len }))
    }
}

impl ReadAt for SubStorage {
    fn len(&self) -> u64 {
        self.len
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        if off.saturating_add(buf.len() as u64) > self.len {
            bail!("SubStorage read out of bounds");
        }
        self.inner.read_exact_at(self.base + off, buf)
    }
}

pub struct AesCtrStorage {
    inner: Arc<dyn ReadAt>,
    key: [u8; 16],
    ctr_upper: [u8; 8],
    ctr_base: u64,
}

impl AesCtrStorage {
    pub fn new(inner: Arc<dyn ReadAt>, key: [u8; 16], ctr_upper: [u8; 8], ctr_base: u64) -> Arc<Self> {
        Arc::new(Self {
            inner,
            key,
            ctr_upper,
            ctr_base,
        })
    }
}

impl ReadAt for AesCtrStorage {
    fn len(&self) -> u64 {
        self.inner.len()
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        self.inner.read_exact_at(off, buf)?;
        ffi::aes128_ctr_crypt_offset(&self.key, &self.ctr_upper, self.ctr_base + off, buf)
    }
}

// ---------- Keyset & Ticket Parser ----------

fn decode_hex_secret(s: &str) -> Option<Vec<u8>> {
    let s = s.trim();
    if s.is_empty() || s.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let b = s.as_bytes();
    for i in (0..b.len()).step_by(2) {
        let hi = (b[i] as char).to_digit(16)?;
        let lo = (b[i + 1] as char).to_digit(16)?;
        out.push(((hi << 4) | lo) as u8);
    }
    Some(out)
}

#[derive(Default, Clone)]
pub struct ProdKeys {
    keys: HashMap<String, Vec<u8>>,
    encrypted_title_keys: HashMap<[u8; 16], [u8; 16]>,
    title_keys: HashMap<[u8; 16], [u8; 16]>,
}

impl ProdKeys {
    pub fn parse_str(text: &str) -> Result<Self> {
        let mut keys = HashMap::new();
        for raw_line in text.lines() {
            let line = raw_line.split('#').next().unwrap_or("").trim();
            if line.is_empty() || line.starts_with("//") {
                continue;
            }
            let Some((k, v)) = line.split_once('=') else {
                continue;
            };
            let k = k.trim().to_ascii_lowercase();
            if let Some(bytes) = decode_hex_secret(v) {
                keys.insert(k, bytes);
            }
        }
        Ok(Self {
            keys,
            encrypted_title_keys: HashMap::new(),
            title_keys: HashMap::new(),
        })
    }

    pub fn from_file(path: &Path) -> Result<Self> {
        let text = fs::read_to_string(path)
            .with_context(|| format!("failed to read prod.keys at {}", path.display()))?;
        Self::parse_str(&text)
    }

    fn get_16(&self, name: &str) -> Option<[u8; 16]> {
        let v = self.keys.get(name)?;
        if v.len() == 16 {
            let mut arr = [0u8; 16];
            arr.copy_from_slice(v);
            Some(arr)
        } else {
            None
        }
    }

    pub fn header_key(&self) -> Result<[u8; 32]> {
        let v = self
            .keys
            .get("header_key")
            .ok_or_else(|| anyhow!("prod.keys is missing required header_key"))?;
        if v.len() != 32 {
            bail!("prod.keys header_key must be 32 bytes");
        }
        let mut arr = [0u8; 32];
        arr.copy_from_slice(v);
        Ok(arr)
    }

    pub fn key_area_key(&self, kaek_idx: u8, master_idx: u8) -> Result<[u8; 16]> {
        let kind = match kaek_idx {
            0 => "application",
            1 => "ocean",
            2 => "system",
            _ => bail!("unsupported key_area_encryption_key_index {kaek_idx}"),
        };
        let direct_name = format!("key_area_key_{kind}_{master_idx:02x}");
        if let Some(k) = self.get_16(&direct_name) {
            return Ok(k);
        }
        let mk_name = format!("master_key_{master_idx:02x}");
        let master_key = self
            .get_16(&mk_name)
            .ok_or_else(|| anyhow!("prod.keys is missing {mk_name} (or {direct_name})"))?;
        let kek_gen_src = self
            .get_16("aes_kek_generation_source")
            .ok_or_else(|| anyhow!("prod.keys is missing aes_kek_generation_source"))?;
        let key_gen_src = self
            .get_16("aes_key_generation_source")
            .ok_or_else(|| anyhow!("prod.keys is missing aes_key_generation_source"))?;
        let kak_src_name = format!("key_area_key_{kind}_source");
        let kak_src = self
            .get_16(&kak_src_name)
            .ok_or_else(|| anyhow!("prod.keys is missing {kak_src_name}"))?;

        let mut kek = kek_gen_src;
        ffi::aes128_ecb_decrypt(&master_key, &mut kek)?;
        let mut src_kek = kak_src;
        ffi::aes128_ecb_decrypt(&kek, &mut src_kek)?;
        let mut final_key = key_gen_src;
        ffi::aes128_ecb_decrypt(&src_kek, &mut final_key)?;
        Ok(final_key)
    }

    pub fn titlekek(&self, master_idx: u8) -> Result<[u8; 16]> {
        let direct_name = format!("titlekek_{master_idx:02x}");
        if let Some(k) = self.get_16(&direct_name) {
            return Ok(k);
        }
        let mk_name = format!("master_key_{master_idx:02x}");
        let master_key = self
            .get_16(&mk_name)
            .ok_or_else(|| anyhow!("prod.keys is missing {mk_name} (or {direct_name})"))?;
        let tk_src = self
            .get_16("titlekek_source")
            .ok_or_else(|| anyhow!("prod.keys is missing titlekek_source"))?;
        let mut out = tk_src;
        ffi::aes128_ecb_decrypt(&master_key, &mut out)?;
        Ok(out)
    }

    /// Parse a Switch `.tik` ticket, retain `(rights_id, encrypted_title_key)` so `NcaReader::open`
    /// can unwrap it with the NCA header's authoritative `key_generation` (matching Horizon OS &
    /// LibHac), and eagerly unwrap into `self.title_keys` as a fallback for direct `get_title_key` callers.
    pub fn import_ticket(&mut self, tik: &[u8]) -> Result<[u8; 16]> {
        let parsed = parse_ticket_raw(tik)?;
        if parsed.title_key_type != 0 {
            bail!("personalized ticket is unsupported (expected common ticket)");
        }
        self.encrypted_title_keys
            .insert(parsed.rights_id, parsed.encrypted_title_key);
        let master_idx = parsed.master_key_rev.saturating_sub(1);
        let tkek = self.titlekek(master_idx)?;
        let mut plain = parsed.encrypted_title_key;
        ffi::aes128_ecb_decrypt(&tkek, &mut plain)?;
        self.title_keys.insert(parsed.rights_id, plain);
        Ok(parsed.rights_id)
    }

    pub fn insert_decrypted_title_key(&mut self, rights_id: [u8; 16], key: [u8; 16]) {
        self.title_keys.insert(rights_id, key);
    }

    pub fn get_title_key(&self, rights_id: &[u8; 16]) -> Option<[u8; 16]> {
        self.title_keys.get(rights_id).copied()
    }

    /// Resolve a title key for an NCA with `HasRightsId`, unwrapping the raw ticket's encrypted
    /// title key using the NCA header's own `master_idx` (`max(key_generation, 1) - 1`).
    pub fn resolve_title_key(&self, rights_id: &[u8; 16], nca_master_idx: u8) -> Result<[u8; 16]> {
        if let Some(&enc_tk) = self.encrypted_title_keys.get(rights_id) {
            let tkek = self.titlekek(nca_master_idx)?;
            let mut plain = enc_tk;
            ffi::aes128_ecb_decrypt(&tkek, &mut plain)?;
            return Ok(plain);
        }
        self.title_keys.get(rights_id).copied().ok_or_else(|| {
            anyhow!("missing titlekey for rights_id (import .tik from NSP first)")
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedTicket {
    pub body_offset: usize,
    pub format_version: u8,
    pub title_key_type: u8,
    pub master_key_rev: u8,
    pub rights_id: [u8; 16],
    pub encrypted_title_key: [u8; 16],
}

pub fn parse_ticket_raw(tik: &[u8]) -> Result<ParsedTicket> {
    if tik.len() < 4 {
        bail!("ticket truncated (< 4 bytes)");
    }
    let sig_type = u32::from_le_bytes(tik[0..4].try_into().unwrap());
    let body_offset: usize = match sig_type {
        0x0001_0000 | 0x0001_0003 => 0x240,
        0x0001_0001 | 0x0001_0004 => 0x140,
        0x0001_0002 | 0x0001_0005 => 0x80,
        other => bail!("unsupported ticket signature type {other:#x}"),
    };
    if tik.len() < body_offset + 0x170 {
        bail!(
            "ticket truncated (len {} < required {})",
            tik.len(),
            body_offset + 0x170
        );
    }
    let mut encrypted_title_key = [0u8; 16];
    encrypted_title_key.copy_from_slice(&tik[body_offset + 0x40..body_offset + 0x50]);
    let format_version = tik[body_offset + 0x140];
    let title_key_type = tik[body_offset + 0x141];
    let mut rights_id = [0u8; 16];
    rights_id.copy_from_slice(&tik[body_offset + 0x160..body_offset + 0x170]);
    let raw_rev = tik[body_offset + 0x145];
    let master_key_rev = if raw_rev != 0 {
        raw_rev
    } else if rights_id[8..15] == [0u8; 7] && rights_id[15] != 0 {
        rights_id[15]
    } else {
        tik[body_offset + 0x146]
    };
    Ok(ParsedTicket {
        body_offset,
        format_version,
        title_key_type,
        master_key_rev,
        rights_id,
        encrypted_title_key,
    })
}

// ---------- PFS0 / HFS0 / XCI Container Readers ----------

#[derive(Clone, Debug)]
pub struct ArchiveEntry {
    pub name: String,
    pub offset: u64, // absolute offset in backing storage
    pub size: u64,
}

pub struct Pfs0Reader {
    storage: Arc<dyn ReadAt>,
    pub entries: Vec<ArchiveEntry>,
}

impl Pfs0Reader {
    pub fn open(storage: Arc<dyn ReadAt>) -> Result<Self> {
        if storage.len() < 16 {
            bail!("PFS0 truncated");
        }
        let mut hdr = [0u8; 16];
        storage.read_exact_at(0, &mut hdr)?;
        if &hdr[0..4] != b"PFS0" {
            bail!("invalid PFS0 magic");
        }
        let count = u32::from_le_bytes(hdr[4..8].try_into().unwrap()) as usize;
        let str_sz = u32::from_le_bytes(hdr[8..12].try_into().unwrap()) as usize;
        if count > 65536 || str_sz > (16 << 20) {
            bail!("PFS0 table implausibly large (count={count}, str_sz={str_sz})");
        }
        let table_sz = count
            .checked_mul(24)
            .and_then(|v| v.checked_add(str_sz))
            .context("PFS0 table overflow")?;
        let data_start = 16u64 + table_sz as u64;
        if data_start > storage.len() {
            bail!("PFS0 header extends past end of file");
        }
        let tbl = storage.read_vec(16, table_sz)?;
        let str_tab = &tbl[count * 24..];
        let mut entries = Vec::with_capacity(count);
        for i in 0..count {
            let b = i * 24;
            let rel_off = u64::from_le_bytes(tbl[b..b + 8].try_into().unwrap());
            let size = u64::from_le_bytes(tbl[b + 8..b + 16].try_into().unwrap());
            let str_off = u32::from_le_bytes(tbl[b + 16..b + 20].try_into().unwrap()) as usize;
            if str_off >= str_tab.len() {
                bail!("PFS0 entry {i} string offset out of bounds");
            }
            let end_nul = str_tab[str_off..]
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(str_tab.len() - str_off);
            let name = String::from_utf8_lossy(&str_tab[str_off..str_off + end_nul]).into_owned();
            let abs_off = data_start.checked_add(rel_off).context("PFS0 entry offset overflow")?;
            if abs_off.saturating_add(size) > storage.len() {
                bail!("PFS0 entry '{name}' extends past archive end");
            }
            entries.push(ArchiveEntry {
                name,
                offset: abs_off,
                size,
            });
        }
        Ok(Self { storage, entries })
    }

    pub fn open_entry(&self, ent: &ArchiveEntry) -> Result<Arc<dyn ReadAt>> {
        Ok(SubStorage::new(self.storage.clone(), ent.offset, ent.size)?)
    }

    pub fn read_entry(&self, ent: &ArchiveEntry) -> Result<Vec<u8>> {
        self.storage.read_vec(ent.offset, ent.size as usize)
    }
}

pub struct Hfs0Reader {
    storage: Arc<dyn ReadAt>,
    pub entries: Vec<ArchiveEntry>,
}

impl Hfs0Reader {
    pub fn open(storage: Arc<dyn ReadAt>, base_offset: u64) -> Result<Self> {
        if base_offset.saturating_add(16) > storage.len() {
            bail!("HFS0 header out of bounds");
        }
        let mut hdr = [0u8; 16];
        storage.read_exact_at(base_offset, &mut hdr)?;
        if &hdr[0..4] != b"HFS0" {
            bail!("invalid HFS0 magic at {base_offset:#x}");
        }
        let count = u32::from_le_bytes(hdr[4..8].try_into().unwrap()) as usize;
        let str_sz = u32::from_le_bytes(hdr[8..12].try_into().unwrap()) as usize;
        if count > 65536 || str_sz > (16 << 20) {
            bail!("HFS0 table implausibly large");
        }
        let table_sz = count
            .checked_mul(64)
            .and_then(|v| v.checked_add(str_sz))
            .context("HFS0 table overflow")?;
        let data_start = base_offset + 16 + table_sz as u64;
        if data_start > storage.len() {
            bail!("HFS0 header extends past archive");
        }
        let tbl = storage.read_vec(base_offset + 16, table_sz)?;
        let str_tab = &tbl[count * 64..];
        let mut entries = Vec::with_capacity(count);
        for i in 0..count {
            let b = i * 64;
            let rel_off = u64::from_le_bytes(tbl[b..b + 8].try_into().unwrap());
            let size = u64::from_le_bytes(tbl[b + 8..b + 16].try_into().unwrap());
            let str_off = u32::from_le_bytes(tbl[b + 16..b + 20].try_into().unwrap()) as usize;
            if str_off >= str_tab.len() {
                bail!("HFS0 entry {i} string offset out of bounds");
            }
            let end_nul = str_tab[str_off..]
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(str_tab.len() - str_off);
            let name = String::from_utf8_lossy(&str_tab[str_off..str_off + end_nul]).into_owned();
            let abs_off = data_start.checked_add(rel_off).context("HFS0 offset overflow")?;
            if abs_off.saturating_add(size) > storage.len() {
                bail!("HFS0 entry '{name}' extends past archive end");
            }
            entries.push(ArchiveEntry {
                name,
                offset: abs_off,
                size,
            });
        }
        Ok(Self { storage, entries })
    }

    pub fn open_entry(&self, ent: &ArchiveEntry) -> Result<Arc<dyn ReadAt>> {
        Ok(SubStorage::new(self.storage.clone(), ent.offset, ent.size)?)
    }
}

pub struct XciReader {
    pub secure: Hfs0Reader,
}

impl XciReader {
    pub fn open(storage: Arc<dyn ReadAt>) -> Result<Self> {
        let head_off = if storage.len() >= 0x200 && &storage.read_vec(0x100, 4)? == b"HEAD" {
            0x100u64
        } else if storage.len() >= 0x1200 && &storage.read_vec(0x1100, 4)? == b"HEAD" {
            0x1100u64
        } else {
            bail!("not a valid XCI file (missing HEAD magic at 0x100)");
        };
        let mut off_buf = [0u8; 8];
        storage.read_exact_at(head_off + 0x30, &mut off_buf)?;
        let root_hfs0_off = u64::from_le_bytes(off_buf)
            .checked_add(head_off - 0x100)
            .context("XCI root HFS0 offset overflow")?;
        let root = Hfs0Reader::open(storage.clone(), root_hfs0_off)?;
        let secure_ent = root
            .entries
            .iter()
            .find(|e| e.name == "secure")
            .ok_or_else(|| anyhow!("XCI missing 'secure' HFS0 partition"))?;
        let secure = Hfs0Reader::open(storage, secure_ent.offset)?;
        Ok(Self { secure })
    }
}

// ---------- NCZ Streaming Decompressor ----------

#[derive(Clone, Debug)]
struct NczSection {
    offset: u64,
    size: u64,
    crypto_type: u64,
    key: [u8; 16],
    ctr_upper: [u8; 8],
}

/// Decompresses an `.ncz` stream into a regular `.nca` file on disk using streaming `ZSTD_DStream`
/// (re-applying AES-128-CTR to `crypto_type == 3` sections so `NcaReader` and `BktrRomfsReader`
/// see an exact standard NCA).
pub fn decompress_ncz_to_file(ncz: &dyn ReadAt, out_nca_path: &Path) -> Result<()> {
    if ncz.len() < 0x4010 {
        bail!("NCZ truncated (< 0x4010 bytes)");
    }
    let mut header = vec![0u8; 0x4000];
    ncz.read_exact_at(0, &mut header)?;
    let mut sect_hdr = [0u8; 16];
    ncz.read_exact_at(0x4000, &mut sect_hdr)?;
    if &sect_hdr[0..8] != b"NCZSECTN" {
        bail!("NCZ missing NCZSECTN magic at 0x4000");
    }
    let sec_count = u64::from_le_bytes(sect_hdr[8..16].try_into().unwrap()) as usize;
    if sec_count > 1024 {
        bail!("NCZ implausible section count {sec_count}");
    }
    let sec_tbl_bytes = ncz.read_vec(0x4010, sec_count * 64)?;
    let mut sections = Vec::with_capacity(sec_count);
    for i in 0..sec_count {
        let b = i * 64;
        let offset = u64::from_le_bytes(sec_tbl_bytes[b..b + 8].try_into().unwrap());
        let size = u64::from_le_bytes(sec_tbl_bytes[b + 8..b + 16].try_into().unwrap());
        let crypto_type = u64::from_le_bytes(sec_tbl_bytes[b + 16..b + 24].try_into().unwrap());
        let mut key = [0u8; 16];
        key.copy_from_slice(&sec_tbl_bytes[b + 32..b + 48]);
        let mut ctr_upper = [0u8; 8];
        ctr_upper.copy_from_slice(&sec_tbl_bytes[b + 48..b + 56]);
        sections.push(NczSection {
            offset,
            size,
            crypto_type,
            key,
            ctr_upper,
        });
    }

    let mut payload_pos = 0x4010u64 + (sec_count as u64) * 64;
    let out_f = File::create(out_nca_path)
        .with_context(|| format!("create {}", out_nca_path.display()))?;
    let mut writer = BufWriter::with_capacity(256 * 1024, out_f);
    writer.write_all(&header)?;
    let mut nca_pos: u64 = 0x4000;

    let mut apply_and_write = |chunk: &mut [u8], pos: &mut u64| -> Result<()> {
        let mut done = 0usize;
        while done < chunk.len() {
            let cur_off = *pos + done as u64;
            // Find section containing cur_off (if any)
            let mut active: Option<&NczSection> = None;
            let mut next_boundary = cur_off + (chunk.len() - done) as u64;
            for s in &sections {
                let s_end = s.offset.saturating_add(s.size);
                if cur_off >= s.offset && cur_off < s_end {
                    active = Some(s);
                    next_boundary = next_boundary.min(s_end);
                    break;
                } else if s.offset > cur_off {
                    next_boundary = next_boundary.min(s.offset);
                }
            }
            let take = (next_boundary - cur_off) as usize;
            let slice = &mut chunk[done..done + take];
            if let Some(sec) = active {
                if sec.crypto_type == 3 {
                    ffi::aes128_ctr_crypt_offset(&sec.key, &sec.ctr_upper, cur_off, slice)?;
                }
            }
            writer.write_all(slice)?;
            done += take;
        }
        *pos += chunk.len() as u64;
        Ok(())
    };

    // Check for optional NCZBLOCK header
    let mut magic8 = [0u8; 8];
    let has_block = if payload_pos + 24 <= ncz.len() {
        ncz.read_exact_at(payload_pos, &mut magic8)?;
        &magic8 == b"NCZBLOCK"
    } else {
        false
    };

    #[cfg(has_zstd)]
    {
        if has_block {
            let bhdr = ncz.read_vec(payload_pos, 24)?;
            let block_size_exp = bhdr[11];
            let num_blocks = u32::from_le_bytes(bhdr[12..16].try_into().unwrap()) as usize;
            let decomp_size = u64::from_le_bytes(bhdr[16..24].try_into().unwrap());
            if !(14..=32).contains(&block_size_exp) {
                bail!("NCZBLOCK invalid block_size_exp {block_size_exp}");
            }
            let blk_size = 1usize << block_size_exp;
            let table_start = payload_pos
                .checked_add(24)
                .context("NCZBLOCK header offset overflow")?;
            let table_bytes = (num_blocks as u64)
                .checked_mul(4)
                .context("NCZBLOCK table size overflow")?;
            let max_table = ncz.len().saturating_sub(table_start);
            if table_bytes > max_table || table_bytes > MAX_READ_VEC_BYTES as u64 {
                bail!("NCZBLOCK implausible num_blocks {num_blocks} (table {table_bytes} B > {max_table} B)");
            }
            let sizes_raw = ncz.read_vec(table_start, table_bytes as usize)?;
            let mut c_off = table_start + table_bytes;
            let mut remaining = decomp_size;
            let mut dctx = ffi::ZstdDCtx::new()?;
            for i in 0..num_blocks {
                let csz = u32::from_le_bytes(sizes_raw[i * 4..i * 4 + 4].try_into().unwrap()) as usize;
                let expect = remaining.min(blk_size as u64) as usize;
                if csz > expect || csz > MAX_READ_VEC_BYTES {
                    bail!("NCZBLOCK block {i}: compressed size {csz} exceeds expected {expect}");
                }
                let raw = ncz.read_vec(c_off, csz)?;
                c_off = c_off.checked_add(csz as u64).context("NCZBLOCK offset overflow")?;
                let mut plain = if csz < expect {
                    dctx.decompress_exact(&raw, expect, None)?
                } else {
                    raw
                };
                apply_and_write(&mut plain, &mut nca_pos)?;
                remaining -= expect as u64;
            }
        } else {
            let mut dstream = ffi::ZstdDStream::new()?;
            let mut in_buf = vec![0u8; 256 * 1024];
            let mut out_buf = vec![0u8; 256 * 1024];
            while payload_pos < ncz.len() {
                let want = ((ncz.len() - payload_pos) as usize).min(in_buf.len());
                ncz.read_exact_at(payload_pos, &mut in_buf[..want])?;
                payload_pos += want as u64;
                let mut in_pos = 0usize;
                while in_pos < want {
                    let mut out_pos = 0usize;
                    let prev_in = in_pos;
                    let ret = dstream.decompress_step(&in_buf[..want], &mut in_pos, &mut out_buf, &mut out_pos)?;
                    if out_pos > 0 {
                        apply_and_write(&mut out_buf[..out_pos], &mut nca_pos)?;
                    }
                    if ret == 0 && in_pos == want {
                        break;
                    }
                    if in_pos == prev_in && out_pos == 0 {
                        if ret == 0 {
                            break;
                        }
                        bail!("NCZ zstd stream stalled");
                    }
                }
            }
        }
        writer.flush()?;
        Ok(())
    }
    #[cfg(not(has_zstd))]
    {
        let _ = apply_and_write;
        let _ = (has_block, payload_pos, writer, nca_pos);
        bail!("NCZ decompression requires zstd support")
    }
}

// ---------- NCA Header & Section / BKTR Reader ----------

#[derive(Clone, Debug)]
pub struct BktrHeaderInfo {
    pub table_offset: u64,
    pub table_size: u64,
    pub entry_count: u32,
}

#[derive(Clone, Debug)]
pub struct NcaSparseInfo {
    pub table_offset: u64,
    pub table_size: u64,
    pub entry_count: u32,
    pub physical_offset: u64,
    pub generation: u16,
}

#[derive(Clone, Debug)]
pub struct NcaSectionInfo {
    pub index: usize,
    pub start: u64,
    pub size: u64,
    pub fs_type: u8,         // 0 = RomFS, 1 = PFS0
    pub hash_type: u8,       // 2 = SHA256 (PFS0), 3 = IVFC (RomFS)
    pub encryption_type: u8, // 1 = None, 3 = AesCtr, 4 = AesCtrEx
    pub data_offset: u64,    // section-relative IVFC L6 or PFS0 data start
    pub data_size: u64,      // section-relative data size
    pub ctr_upper: [u8; 8],  // big-endian [secure_value, generation]
    pub reloc: Option<BktrHeaderInfo>,
    pub ctr_ex: Option<BktrHeaderInfo>,
    pub sparse: Option<NcaSparseInfo>,
}

pub struct NcaReader {
    storage: Arc<dyn ReadAt>,
    pub is_plain: bool,
    pub content_type: u8,
    pub title_id: u64,
    pub key_generation: u8,
    pub rights_id: [u8; 16],
    pub ctr_key: [u8; 16],
    pub content_id: Option<[u8; 16]>,
    pub sections: Vec<NcaSectionInfo>,
}

impl NcaReader {
    pub fn open(storage: Arc<dyn ReadAt>, keys: &ProdKeys) -> Result<Self> {
        if storage.len() < 0xC00 {
            bail!("NCA shorter than 0xC00 header ({} bytes)", storage.len());
        }
        let mut hdr = vec![0u8; 0xC00];
        storage.read_exact_at(0, &mut hdr)?;

        let magic_raw = &hdr[0x200..0x204];
        let is_plain = magic_raw == b"DNCA" || magic_raw == b"NCA3" || magic_raw == b"NCA2";
        if !is_plain {
            let hkey = keys.header_key()?;
            let mut first = hdr[0..0x400].to_vec();
            ffi::aes128_xts_nintendo_decrypt(&hkey, 0, &mut first)?;
            hdr[0..0x400].copy_from_slice(&first);
            let m = &hdr[0x200..0x204];
            if m == b"NCA3" {
                let mut rest = hdr[0x400..0xC00].to_vec();
                ffi::aes128_xts_nintendo_decrypt(&hkey, 2, &mut rest)?;
                hdr[0x400..0xC00].copy_from_slice(&rest);
            } else if m == b"NCA2" {
                for i in 0..4 {
                    let mut sec = hdr[0x400 + i * 0x200..0x400 + (i + 1) * 0x200].to_vec();
                    ffi::aes128_xts_nintendo_decrypt(&hkey, 0, &mut sec)?;
                    hdr[0x400 + i * 0x200..0x400 + (i + 1) * 0x200].copy_from_slice(&sec);
                }
            } else {
                bail!("failed to decrypt NCA header (bad header_key or corrupt NCA)");
            }
        }

        let content_type = hdr[0x205];
        let key_gen_old = hdr[0x206];
        let kaek_index = hdr[0x207];
        let title_id = u64::from_le_bytes(hdr[0x210..0x218].try_into().unwrap());
        let key_gen_new = hdr[0x220];
        let key_generation = key_gen_old.max(key_gen_new);
        let master_idx = if key_generation > 0 {
            key_generation - 1
        } else {
            0
        };
        let mut rights_id = [0u8; 16];
        rights_id.copy_from_slice(&hdr[0x230..0x240]);

        let has_rights = rights_id.iter().any(|&b| b != 0);
        let ctr_key = if is_plain {
            [0u8; 16]
        } else if has_rights {
            keys.resolve_title_key(&rights_id, master_idx)?
        } else {
            let kak = keys.key_area_key(kaek_index, master_idx)?;
            let mut key_area = [0u8; 64];
            key_area.copy_from_slice(&hdr[0x300..0x340]);
            ffi::aes128_ecb_decrypt(&kak, &mut key_area)?;
            let mut k = [0u8; 16];
            k.copy_from_slice(&key_area[0x20..0x30]);
            k
        };

        let mut sections = Vec::new();
        for i in 0..4usize {
            let se_off = 0x240 + i * 16;
            let media_start = u32::from_le_bytes(hdr[se_off..se_off + 4].try_into().unwrap()) as u64;
            let media_end = u32::from_le_bytes(hdr[se_off + 4..se_off + 8].try_into().unwrap()) as u64;
            if media_start == 0 && media_end == 0 {
                continue;
            }
            let start = media_start * 0x200;
            let end = media_end * 0x200;
            if end <= start {
                continue;
            }
            let fs = &hdr[0x400 + i * 0x200..0x400 + (i + 1) * 0x200];

            // Nintendo NCA Sparse Layer (NcaSparseInfo at fs+0x148..0x178)
            let sparse = if &fs[0x158..0x15C] == b"BKTR" {
                let gen = u16::from_le_bytes(fs[0x170..0x172].try_into().unwrap());
                if gen != 0 {
                    Some(NcaSparseInfo {
                        table_offset: u64::from_le_bytes(fs[0x148..0x150].try_into().unwrap()),
                        table_size: u64::from_le_bytes(fs[0x150..0x158].try_into().unwrap()),
                        entry_count: u32::from_le_bytes(fs[0x160..0x164].try_into().unwrap()),
                        physical_offset: u64::from_le_bytes(fs[0x168..0x170].try_into().unwrap()),
                        generation: gen,
                    })
                } else {
                    None
                }
            } else {
                None
            };

            if let Some(ref sp) = sparse {
                let phys_ok = if sp.table_size == 0 {
                    sp.physical_offset <= storage.len()
                } else {
                    sp.physical_offset
                        .checked_add(sp.table_offset)
                        .and_then(|x| x.checked_add(sp.table_size))
                        .map_or(false, |lim| lim <= storage.len())
                };
                if !phys_ok {
                    continue;
                }
            } else if end > storage.len() {
                continue;
            }

            let fs_type = fs[2];
            let hash_type = fs[3];
            let encryption_type = if is_plain { 1 } else { fs[4] };

            let (data_offset, data_size) = if hash_type == 2 {
                // HierarchicalSha256 (PFS0 / ExeFS): data layer at +0x08 + 0x38
                let doff = u64::from_le_bytes(fs[0x40..0x48].try_into().unwrap());
                let dsz = u64::from_le_bytes(fs[0x48..0x50].try_into().unwrap());
                (doff, dsz)
            } else if hash_type == 3 && &fs[0x08..0x0C] == b"IVFC" {
                let levels = u32::from_le_bytes(fs[0x14..0x18].try_into().unwrap()) as usize;
                let last_idx = levels.saturating_sub(2).min(5);
                let l_off = 0x18 + last_idx * 0x18;
                let doff = u64::from_le_bytes(fs[l_off..l_off + 8].try_into().unwrap());
                let dsz = u64::from_le_bytes(fs[l_off + 8..l_off + 16].try_into().unwrap());
                (doff, dsz)
            } else {
                (0, end - start)
            };

            // Switch NCA counter: u64 LE at fs+0x140 converted to big-endian upper 8 bytes
            let raw_ctr = u64::from_le_bytes(fs[0x140..0x148].try_into().unwrap());
            let ctr_upper = raw_ctr.to_be_bytes();

            let reloc = if &fs[0x110..0x114] == b"BKTR" {
                let toff = u64::from_le_bytes(fs[0x100..0x108].try_into().unwrap());
                let tsz = u64::from_le_bytes(fs[0x108..0x110].try_into().unwrap());
                let ecnt = u32::from_le_bytes(fs[0x118..0x11C].try_into().unwrap());
                if tsz > 0 {
                    Some(BktrHeaderInfo {
                        table_offset: toff,
                        table_size: tsz,
                        entry_count: ecnt,
                    })
                } else {
                    None
                }
            } else {
                None
            };

            let ctr_ex = if &fs[0x130..0x134] == b"BKTR" {
                let toff = u64::from_le_bytes(fs[0x120..0x128].try_into().unwrap());
                let tsz = u64::from_le_bytes(fs[0x128..0x130].try_into().unwrap());
                let ecnt = u32::from_le_bytes(fs[0x138..0x13C].try_into().unwrap());
                if tsz > 0 {
                    Some(BktrHeaderInfo {
                        table_offset: toff,
                        table_size: tsz,
                        entry_count: ecnt,
                    })
                } else {
                    None
                }
            } else {
                None
            };

            sections.push(NcaSectionInfo {
                index: i,
                start,
                size: end - start,
                fs_type,
                hash_type,
                encryption_type,
                data_offset,
                data_size,
                ctr_upper,
                reloc,
                ctr_ex,
                sparse,
            });
        }

        Ok(Self {
            storage,
            is_plain,
            content_type,
            title_id,
            key_generation,
            rights_id,
            ctr_key,
            content_id: None,
            sections,
        })
    }

    pub fn is_sparse(&self) -> bool {
        self.sections.iter().any(|s| s.sparse.is_some())
    }

    pub fn is_patch_program(&self) -> bool {
        self.content_type == 0
            && self
                .sections
                .iter()
                .any(|s| s.reloc.is_some() || s.encryption_type == 4)
    }

    pub fn find_section_by_fs_type(&self, fs_type: u8) -> Option<&NcaSectionInfo> {
        self.sections.iter().find(|s| s.fs_type == fs_type)
    }

    /// Locate the Code (ExeFS) PFS0 section on a Program NCA without confusing Section 2 (Logo PFS0)
    /// or an intentionally empty sparse section (`table_size == 0`) with real ExeFS.
    pub fn find_code_section(&self) -> Option<&NcaSectionInfo> {
        if self.content_type != 0 {
            return self.find_section_by_fs_type(1);
        }
        let sec = self
            .sections
            .iter()
            .find(|s| s.fs_type == 1 && s.index == 0)
            .or_else(|| self.sections.iter().find(|s| s.fs_type == 1 && s.index != 2))?;
        if sec
            .sparse
            .as_ref()
            .is_some_and(|sp| sp.table_size == 0 || sp.entry_count == 0)
        {
            return None;
        }
        Some(sec)
    }

    pub fn open_section_raw(&self, sec: &NcaSectionInfo) -> Result<Arc<dyn ReadAt>> {
        if let Some(ref sp) = sec.sparse {
            if sp.table_size == 0 || sp.entry_count == 0 {
                return Ok(Arc::new(ZeroStorage(sec.size)));
            }
            let tbl_file_off = sp
                .physical_offset
                .checked_add(sp.table_offset)
                .context("sparse table offset overflow")?;
            let mut tbl_bytes = self.storage.read_vec(tbl_file_off, sp.table_size as usize)?;
            let encrypted = !self.is_plain && sec.encryption_type != 1;
            if encrypted {
                let mut sparse_ctr_upper = [0u8; 8];
                sparse_ctr_upper[0..4].copy_from_slice(&sec.ctr_upper[0..4]);
                sparse_ctr_upper[4] = (sp.generation >> 8) as u8;
                sparse_ctr_upper[5] = sp.generation as u8;
                ffi::aes128_ctr_crypt_offset(
                    &self.ctr_key,
                    &sparse_ctr_upper,
                    tbl_file_off,
                    &mut tbl_bytes,
                )?;
            }
            let (bktr_end, relocs) = parse_bktr_reloc(
                &VecStorage(tbl_bytes),
                &BktrHeaderInfo {
                    table_offset: 0,
                    table_size: sp.table_size,
                    entry_count: sp.entry_count,
                },
            )?;
            let data_encrypted = !self.is_plain && (sec.encryption_type == 3 || sec.encryption_type == 4);
            return Ok(Arc::new(SparseSectionStorage {
                storage: self.storage.clone(),
                physical_offset: sp.physical_offset,
                sec_start: sec.start,
                total_len: sec.size,
                bktr_end,
                encrypted: data_encrypted,
                ctr_key: self.ctr_key,
                ctr_upper: sec.ctr_upper,
                relocs,
            }));
        }
        let sub: Arc<dyn ReadAt> = SubStorage::new(self.storage.clone(), sec.start, sec.size)?;
        match sec.encryption_type {
            1 => Ok(sub),
            3 => Ok(AesCtrStorage::new(sub, self.ctr_key, sec.ctr_upper, sec.start)),
            4 => Ok(AesCtrStorage::new(sub, self.ctr_key, sec.ctr_upper, sec.start)),
            other => bail!("unsupported NCA section encryption_type {other}"),
        }
    }

    pub fn open_section_data(&self, sec: &NcaSectionInfo) -> Result<Arc<dyn ReadAt>> {
        let raw = self.open_section_raw(sec)?;
        Ok(SubStorage::new(raw, sec.data_offset, sec.data_size)?)
    }
}

struct ZeroStorage(u64);

impl ReadAt for ZeroStorage {
    fn len(&self) -> u64 {
        self.0
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        if off.saturating_add(buf.len() as u64) > self.0 {
            bail!("ZeroStorage read out of bounds");
        }
        buf.fill(0);
        Ok(())
    }
}

struct SparseSectionStorage {
    storage: Arc<dyn ReadAt>,
    physical_offset: u64,
    sec_start: u64,
    total_len: u64,
    bktr_end: u64,
    encrypted: bool,
    ctr_key: [u8; 16],
    ctr_upper: [u8; 8],
    relocs: Vec<RelocEntry>,
}

impl ReadAt for SparseSectionStorage {
    fn len(&self) -> u64 {
        self.total_len
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        if off.saturating_add(buf.len() as u64) > self.total_len {
            bail!("SparseSectionStorage read out of bounds");
        }
        let mut done = 0usize;
        while done < buf.len() {
            let cur = off + done as u64;
            if self.relocs.is_empty() || cur >= self.bktr_end {
                buf[done..].fill(0);
                break;
            }
            if cur < self.relocs[0].virt_off {
                let next_off = self.relocs[0].virt_off.min(self.bktr_end);
                let take = ((next_off - cur) as usize).min(buf.len() - done);
                buf[done..done + take].fill(0);
                done += take;
                continue;
            }
            let idx = match self.relocs.binary_search_by_key(&cur, |e| e.virt_off) {
                Ok(i) => i,
                Err(i) => i - 1,
            };
            let ent = &self.relocs[idx];
            let next_off = self
                .relocs
                .get(idx + 1)
                .map(|e| e.virt_off.min(self.bktr_end))
                .unwrap_or(self.bktr_end);
            if next_off <= cur {
                bail!("Sparse BKTR range stalled at {cur:#x} (next={next_off:#x})");
            }
            let take = ((next_off - cur) as usize).min(buf.len() - done);
            let slice = &mut buf[done..done + take];
            if ent.storage_idx == 0 {
                let phys_off = ent
                    .phys_off
                    .checked_add(cur - ent.virt_off)
                    .context("sparse phys_off overflow")?;
                let file_off = self
                    .physical_offset
                    .checked_add(phys_off)
                    .context("sparse file_off overflow")?;
                self.storage.read_exact_at(file_off, slice)?;
                if self.encrypted {
                    ffi::aes128_ctr_crypt_offset(
                        &self.ctr_key,
                        &self.ctr_upper,
                        self.sec_start + cur,
                        slice,
                    )?;
                }
            } else {
                slice.fill(0);
            }
            done += take;
        }
        Ok(())
    }
}

// ---------- BKTR Relocation & AesCtrEx Patch RomFS Storage ----------

#[derive(Clone, Debug)]
struct RelocEntry {
    virt_off: u64,
    phys_off: u64,
    storage_idx: u32,
}

#[derive(Clone, Debug)]
struct CtrExEntry {
    offset: u64,
    generation: u32,
}

fn parse_bktr_reloc(raw_sec: &dyn ReadAt, info: &BktrHeaderInfo) -> Result<(u64, Vec<RelocEntry>)> {
    let hdr_node = raw_sec.read_vec(info.table_offset, BKTR_NODE_SIZE)?;
    let num_buckets = u32::from_le_bytes(hdr_node[4..8].try_into().unwrap()) as usize;
    let max_buckets = (info.table_size as usize / BKTR_NODE_SIZE)
        .saturating_sub(1)
        .min(65536);
    if num_buckets > max_buckets {
        bail!("BKTR reloc num_buckets {num_buckets} exceeds table limit {max_buckets}");
    }
    let total_end = u64::from_le_bytes(hdr_node[8..16].try_into().unwrap());
    let mut entries = Vec::with_capacity((info.entry_count as usize).min(max_buckets * 818 + 16));
    for b in 0..num_buckets {
        let node_off = info
            .table_offset
            .checked_add(((b + 1) * BKTR_NODE_SIZE) as u64)
            .context("BKTR reloc node offset overflow")?;
        let node = raw_sec.read_vec(node_off, BKTR_NODE_SIZE)?;
        let ecnt = u32::from_le_bytes(node[4..8].try_into().unwrap()) as usize;
        for e in 0..ecnt {
            let p = 16 + e * 20;
            if p + 20 > node.len() {
                break;
            }
            let virt_off = u64::from_le_bytes(node[p..p + 8].try_into().unwrap());
            let phys_off = u64::from_le_bytes(node[p + 8..p + 16].try_into().unwrap());
            let storage_idx = u32::from_le_bytes(node[p + 16..p + 20].try_into().unwrap());
            entries.push(RelocEntry {
                virt_off,
                phys_off,
                storage_idx,
            });
        }
    }
    entries.sort_by_key(|e| e.virt_off);
    for w in entries.windows(2) {
        if w[1].virt_off <= w[0].virt_off {
            bail!("BKTR reloc table contains duplicate/non-monotonic virt_off {:#x}", w[1].virt_off);
        }
    }
    Ok((total_end, entries))
}

fn parse_bktr_ctrex(raw_sec: &dyn ReadAt, info: &BktrHeaderInfo) -> Result<Vec<CtrExEntry>> {
    let hdr_node = raw_sec.read_vec(info.table_offset, BKTR_NODE_SIZE)?;
    let num_buckets = u32::from_le_bytes(hdr_node[4..8].try_into().unwrap()) as usize;
    let max_buckets = (info.table_size as usize / BKTR_NODE_SIZE)
        .saturating_sub(1)
        .min(65536);
    if num_buckets > max_buckets {
        bail!("BKTR ctrex num_buckets {num_buckets} exceeds table limit {max_buckets}");
    }
    let mut entries = Vec::with_capacity((info.entry_count as usize).min(max_buckets * 1023 + 16));
    for b in 0..num_buckets {
        let node_off = info
            .table_offset
            .checked_add(((b + 1) * BKTR_NODE_SIZE) as u64)
            .context("BKTR ctrex node offset overflow")?;
        let node = raw_sec.read_vec(node_off, BKTR_NODE_SIZE)?;
        let ecnt = u32::from_le_bytes(node[4..8].try_into().unwrap()) as usize;
        for e in 0..ecnt {
            let p = 16 + e * 16;
            if p + 16 > node.len() {
                break;
            }
            let offset = u64::from_le_bytes(node[p..p + 8].try_into().unwrap());
            let generation = u32::from_le_bytes(node[p + 12..p + 16].try_into().unwrap());
            entries.push(CtrExEntry { offset, generation });
        }
    }
    entries.sort_by_key(|e| e.offset);
    for w in entries.windows(2) {
        if w[1].offset <= w[0].offset {
            bail!("BKTR ctrex table contains duplicate/non-monotonic offset {:#x}", w[1].offset);
        }
    }
    Ok(entries)
}

struct PatchCtrExReader {
    patch_raw_encrypted: Arc<dyn ReadAt>,
    patch_sec_start: u64,
    patch_encrypted: bool,
    patch_key: [u8; 16],
    patch_secure_be: [u8; 4],
    ctrex: Vec<CtrExEntry>,
}

impl ReadAt for PatchCtrExReader {
    fn len(&self) -> u64 {
        self.patch_raw_encrypted.len()
    }

    fn read_exact_at(&self, phys_off: u64, buf: &mut [u8]) -> Result<()> {
        if !self.patch_encrypted {
            return self.patch_raw_encrypted.read_exact_at(phys_off, buf);
        }
        let mut done = 0usize;
        while done < buf.len() {
            let cur = phys_off + done as u64;
            let idx = match self.ctrex.binary_search_by_key(&cur, |e| e.offset) {
                Ok(i) => i,
                Err(0) => 0,
                Err(i) => i - 1,
            };
            let (gen, next_off) = if !self.ctrex.is_empty() && cur < self.ctrex[0].offset {
                (0u32, self.ctrex[0].offset)
            } else {
                let g = self.ctrex.get(idx).map(|e| e.generation).unwrap_or(0);
                let n = self
                    .ctrex
                    .get(idx + 1)
                    .map(|e| e.offset)
                    .unwrap_or(u64::MAX);
                (g, n)
            };
            if next_off <= cur {
                bail!("BKTR ctrex range stalled at {cur:#x} (next={next_off:#x})");
            }
            let take = ((next_off - cur) as usize).min(buf.len() - done);
            if take == 0 {
                bail!("BKTR ctrex zero-length step at {cur:#x}");
            }
            let slice = &mut buf[done..done + take];
            self.patch_raw_encrypted.read_exact_at(cur, slice)?;
            let mut ctr_upper = [0u8; 8];
            ctr_upper[0..4].copy_from_slice(&self.patch_secure_be);
            ctr_upper[4..8].copy_from_slice(&gen.to_be_bytes());
            ffi::aes128_ctr_crypt_offset(
                &self.patch_key,
                &ctr_upper,
                self.patch_sec_start + cur,
                slice,
            )?;
            done += take;
        }
        Ok(())
    }
}

pub struct BktrRomfsReader {
    base_sec: Arc<dyn ReadAt>,
    patch_phys: PatchCtrExReader,
    total_len: u64,
    relocs: Vec<RelocEntry>,
}

impl BktrRomfsReader {
    pub fn open(base_nca: &NcaReader, patch_nca: &NcaReader) -> Result<Arc<dyn ReadAt>> {
        let base_sec_info = base_nca
            .find_section_by_fs_type(0)
            .ok_or_else(|| anyhow!("base Program NCA has no RomFS section"))?;
        let patch_sec_info = patch_nca
            .find_section_by_fs_type(0)
            .ok_or_else(|| anyhow!("update Program NCA has no RomFS section"))?;

        let Some(ref reloc_info) = patch_sec_info.reloc else {
            // Non-BKTR full replacement RomFS in update NCA
            return patch_nca.open_section_data(patch_sec_info);
        };

        let base_sec = base_nca.open_section_raw(base_sec_info)?;
        let patch_sec_ctr = patch_nca.open_section_raw(patch_sec_info)?;
        let patch_encrypted = !patch_nca.is_plain && patch_sec_info.encryption_type != 1;
        // Parse AesCtrEx FIRST using section's initial CTR so the reloc table can be decrypted
        // with per-offset AesCtrEx generations (when encryption_type == 4).
        let ctrex = if patch_encrypted {
            if let Some(ref cinfo) = patch_sec_info.ctr_ex {
                parse_bktr_ctrex(patch_sec_ctr.as_ref(), cinfo)?
            } else {
                Vec::new()
            }
        } else {
            Vec::new()
        };

        let patch_raw_encrypted: Arc<dyn ReadAt> = SubStorage::new(
            patch_nca.storage.clone(),
            patch_sec_info.start,
            patch_sec_info.size,
        )?;
        let mut patch_secure_be = [0u8; 4];
        patch_secure_be.copy_from_slice(&patch_sec_info.ctr_upper[0..4]);

        let patch_phys = PatchCtrExReader {
            patch_raw_encrypted,
            patch_sec_start: patch_sec_info.start,
            patch_encrypted,
            patch_key: patch_nca.ctr_key,
            patch_secure_be,
            ctrex,
        };
        let (total_len, relocs) = if patch_encrypted && !patch_phys.ctrex.is_empty() {
            parse_bktr_reloc(&patch_phys, reloc_info)
                .or_else(|_| parse_bktr_reloc(patch_sec_ctr.as_ref(), reloc_info))?
        } else {
            parse_bktr_reloc(patch_sec_ctr.as_ref(), reloc_info)?
        };

        let merged: Arc<dyn ReadAt> = Arc::new(Self {
            base_sec,
            patch_phys,
            total_len,
            relocs,
        });
        Ok(SubStorage::new(
            merged,
            patch_sec_info.data_offset,
            patch_sec_info.data_size,
        )?)
    }

    fn read_patch_phys(&self, phys_off: u64, buf: &mut [u8]) -> Result<()> {
        self.patch_phys.read_exact_at(phys_off, buf)
    }
}

impl ReadAt for BktrRomfsReader {
    fn len(&self) -> u64 {
        self.total_len
    }

    fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<()> {
        if off.saturating_add(buf.len() as u64) > self.total_len {
            bail!("BKTR read out of bounds");
        }
        let mut done = 0usize;
        while done < buf.len() {
            let cur = off + done as u64;
            let idx = match self.relocs.binary_search_by_key(&cur, |e| e.virt_off) {
                Ok(i) => i,
                Err(0) => bail!("BKTR missing relocation entry for offset {cur:#x}"),
                Err(i) => i - 1,
            };
            let ent = &self.relocs[idx];
            let next_virt = self
                .relocs
                .get(idx + 1)
                .map(|e| e.virt_off)
                .unwrap_or(self.total_len);
            if next_virt <= cur {
                bail!("BKTR reloc range stalled at {cur:#x} (next={next_virt:#x})");
            }
            let take = ((next_virt - cur) as usize).min(buf.len() - done);
            if take == 0 {
                bail!("BKTR reloc zero-length step at {cur:#x}");
            }
            let phys = ent
                .phys_off
                .checked_add(cur - ent.virt_off)
                .context("BKTR phys offset overflow")?;
            let slice = &mut buf[done..done + take];
            if ent.storage_idx == 0 {
                self.base_sec.read_exact_at(phys, slice)?;
            } else {
                self.read_patch_phys(phys, slice)?;
            }
            done += take;
        }
        Ok(())
    }
}

// ---------- Switch IVFC L6 RomFS Parser ----------

#[derive(Clone, Debug)]
pub struct SwitchRomfsFile {
    pub path: String,
    pub ivfc_offset: u64, // offset from start of IVFC L6 data (= header.data_off + file.data_offset)
    pub size: u64,
}

pub fn enumerate_switch_romfs(romfs: &dyn ReadAt) -> Result<Vec<SwitchRomfsFile>> {
    if romfs.len() < 0x50 {
        bail!("Switch RomFS shorter than 0x50 header");
    }
    let hdr = romfs.read_vec(0, 0x50)?;
    let dir_meta_off = u64::from_le_bytes(hdr[0x18..0x20].try_into().unwrap());
    let dir_meta_sz = u64::from_le_bytes(hdr[0x20..0x28].try_into().unwrap());
    let file_meta_off = u64::from_le_bytes(hdr[0x38..0x40].try_into().unwrap());
    let file_meta_sz = u64::from_le_bytes(hdr[0x40..0x48].try_into().unwrap());
    let data_off = u64::from_le_bytes(hdr[0x48..0x50].try_into().unwrap());

    if dir_meta_sz > MAX_META_TABLE_BYTES
        || file_meta_sz > MAX_META_TABLE_BYTES
        || dir_meta_off.saturating_add(dir_meta_sz) > romfs.len()
        || file_meta_off.saturating_add(file_meta_sz) > romfs.len()
    {
        bail!("Switch RomFS metadata tables out of bounds or exceed cap");
    }
    let dir_meta = romfs.read_vec(dir_meta_off, dir_meta_sz as usize)?;
    let file_meta = romfs.read_vec(file_meta_off, file_meta_sz as usize)?;

    let mut out = Vec::new();
    let mut visited_dirs: HashSet<u32> = HashSet::new();
    let mut visited_files: HashSet<u32> = HashSet::new();
    let mut stack: Vec<(u32, String)> = Vec::new();
    if dir_meta.len() >= 24 {
        stack.push((0, String::new()));
    }

    while let Some((doff, prefix)) = stack.pop() {
        if !visited_dirs.insert(doff) {
            bail!("Switch RomFS directory cycle at {doff:#x}");
        }
        let d = doff as usize;
        if d + 24 > dir_meta.len() {
            bail!("Switch RomFS directory entry out of bounds at {doff:#x}");
        }
        let first_child_dir = u32::from_le_bytes(dir_meta[d + 8..d + 12].try_into().unwrap());
        let first_file = u32::from_le_bytes(dir_meta[d + 12..d + 16].try_into().unwrap());

        // Enumerate files in this directory
        let mut foff = first_file;
        while foff != 0xFFFF_FFFF {
            if !visited_files.insert(foff) {
                bail!("Switch RomFS file cycle at {foff:#x}");
            }
            let f = foff as usize;
            if f + 32 > file_meta.len() {
                bail!("Switch RomFS file entry out of bounds at {foff:#x}");
            }
            let next_sib = u32::from_le_bytes(file_meta[f + 4..f + 8].try_into().unwrap());
            let rel_data_off = u64::from_le_bytes(file_meta[f + 8..f + 16].try_into().unwrap());
            let fsize = u64::from_le_bytes(file_meta[f + 16..f + 24].try_into().unwrap());
            let nlen = u32::from_le_bytes(file_meta[f + 28..f + 32].try_into().unwrap()) as usize;
            if f + 32 + nlen > file_meta.len() {
                bail!("Switch RomFS file name out of bounds");
            }
            let name = String::from_utf8_lossy(&file_meta[f + 32..f + 32 + nlen]).into_owned();
            let full_path = if prefix.is_empty() {
                name
            } else {
                format!("{prefix}/{name}")
            };
            let ivfc_offset = data_off
                .checked_add(rel_data_off)
                .context("Switch RomFS file offset overflow")?;
            if ivfc_offset.saturating_add(fsize) > romfs.len() {
                bail!("Switch RomFS file '{full_path}' data out of bounds");
            }
            out.push(SwitchRomfsFile {
                path: full_path,
                ivfc_offset,
                size: fsize,
            });
            if out.len() > MAX_ROMFS_ENTRIES {
                bail!("Switch RomFS exceeds maximum entry cap");
            }
            foff = next_sib;
        }

        // Push child directories
        let mut cdoff = first_child_dir;
        let mut queued_dirs: HashSet<u32> = HashSet::new();
        while cdoff != 0xFFFF_FFFF {
            if !queued_dirs.insert(cdoff) {
                bail!("Switch RomFS child dir cycle at offset {cdoff:#x}");
            }
            if queued_dirs.len() > MAX_ROMFS_ENTRIES {
                bail!("Switch RomFS exceeds maximum directory entry cap");
            }
            let cd = cdoff as usize;
            if cd + 24 > dir_meta.len() {
                bail!("Switch RomFS child dir out of bounds");
            }
            let next_sib = u32::from_le_bytes(dir_meta[cd + 4..cd + 8].try_into().unwrap());
            let nlen = u32::from_le_bytes(dir_meta[cd + 20..cd + 24].try_into().unwrap()) as usize;
            if cd + 24 + nlen > dir_meta.len() {
                bail!("Switch RomFS dir name out of bounds");
            }
            let name = String::from_utf8_lossy(&dir_meta[cd + 24..cd + 24 + nlen]).into_owned();
            let sub_prefix = if prefix.is_empty() {
                name
            } else {
                format!("{prefix}/{name}")
            };
            stack.push((cdoff, sub_prefix));
            cdoff = next_sib;
        }
    }

    out.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(out)
}

// ---------- Control NACP & Icon ----------

#[derive(Clone, Debug, Default)]
pub struct ControlNacp {
    pub title: String,
    pub publisher: String,
    pub version: String,
    pub icon_jpg: Option<Vec<u8>>,
    pub raw_nacp: Option<Vec<u8>>,
}

const MAX_DISPLAY_NAME_BYTES: usize = 200;

/// Returns `true` when `s` is non-empty after trimming and contains no control
/// characters or UTF-8 replacement characters (`U+FFFD`).
pub fn is_clean_display_name(s: &str) -> bool {
    let trimmed = s.trim();
    !trimmed.is_empty() && !trimmed.chars().any(|c| c.is_control() || c == '\u{FFFD}')
}

fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// Validates and clamps a cosmetic display name to <= 200 UTF-8 bytes so it
/// always fits comfortably inside `dm_runtime_profile_t.name[256]`.
pub fn sanitize_display_name(raw: &str, fallback: &str) -> String {
    if !is_clean_display_name(raw) {
        return truncate_utf8_bytes(fallback.trim(), MAX_DISPLAY_NAME_BYTES).to_string();
    }
    truncate_utf8_bytes(raw.trim(), MAX_DISPLAY_NAME_BYTES).to_string()
}

fn decode_clean_cstr(slice: &[u8]) -> Option<String> {
    let end = slice.iter().position(|&b| b == 0).unwrap_or(slice.len());
    if end == 0 {
        return None;
    }
    let s = std::str::from_utf8(&slice[..end]).ok()?.trim();
    if is_clean_display_name(s) {
        Some(s.to_string())
    } else {
        None
    }
}

/// Decompress a Switch NACP title table when newer SDKs store it as
/// `u16_le zlen` + raw deflate inflating to exactly `0x6000` bytes (32 × 0x300).
/// Matches `dm/tools/nacp.py`.
fn nacp_title_table(nacp: &[u8]) -> std::borrow::Cow<'_, [u8]> {
    if nacp.len() >= 2 {
        let zlen = u16::from_le_bytes([nacp[0], nacp[1]]) as usize;
        let max_src = nacp.len().min(0x3000);
        if zlen > 0 && 2 + zlen <= max_src {
            let src = &nacp[2..2 + zlen];
            let mut zbuf = Vec::new();
            if DeflateDecoder::new(src).take(0x6001).read_to_end(&mut zbuf).is_ok()
                && zbuf.len() == 0x6000
            {
                return std::borrow::Cow::Owned(zbuf);
            }
        }
    }
    std::borrow::Cow::Borrowed(&nacp[..nacp.len().min(0x3000)])
}

pub fn parse_control_nacp(nacp: &[u8]) -> ControlNacp {
    let mut title = String::new();
    let mut publisher = String::new();
    let table = nacp_title_table(nacp);
    // Title entries are 0x300 bytes each (16 uncompressed, 32 when deflate-compressed):
    // title name is 0x200 bytes at +0, publisher is 0x100 bytes at +0x200.
    for lang in 0..(table.len() / 0x300) {
        let base = lang * 0x300;
        let Some(t) = decode_clean_cstr(&table[base..base + 0x200]) else {
            continue;
        };
        title = t;
        publisher = decode_clean_cstr(&table[base + 0x200..base + 0x300]).unwrap_or_default();
        break;
    }
    let version = if nacp.len() >= 0x3070 {
        decode_clean_cstr(&nacp[0x3060..0x3070]).unwrap_or_default()
    } else {
        String::new()
    };
    ControlNacp {
        title,
        publisher,
        version: if version.is_empty() {
            "1.0.0".to_string()
        } else {
            version
        },
        icon_jpg: None,
        raw_nacp: if nacp.len() == 0x4000 {
            Some(nacp.to_vec())
        } else {
            None
        },
    }
}

pub fn read_control_nca(nca: &NcaReader) -> Result<ControlNacp> {
    let sec = nca
        .find_section_by_fs_type(0)
        .ok_or_else(|| anyhow!("Control NCA has no RomFS section"))?;
    let romfs = nca.open_section_data(sec)?;
    let files = enumerate_switch_romfs(romfs.as_ref())?;
    let mut info = ControlNacp {
        title: String::new(),
        publisher: String::new(),
        version: "1.0.0".to_string(),
        icon_jpg: None,
        raw_nacp: None,
    };
    if let Some(f) = files.iter().find(|f| f.path == "control.nacp") {
        if f.size > MAX_NACP_BYTES {
            bail!("control.nacp size {} exceeds cap ({MAX_NACP_BYTES} B)", f.size);
        }
        let bytes = romfs.read_vec(f.ivfc_offset, f.size as usize)?;
        info = parse_control_nacp(&bytes);
    }
    let icon_file = files
        .iter()
        .find(|f| f.path == "icon_AmericanEnglish.dat")
        .or_else(|| {
            files
                .iter()
                .find(|f| f.path.starts_with("icon_") && f.path.ends_with(".dat"))
        });
    if let Some(ic) = icon_file {
        if ic.size > 0 && ic.size <= (4 << 20) {
            info.icon_jpg = Some(romfs.read_vec(ic.ivfc_offset, ic.size as usize)?);
        }
    }
    Ok(info)
}

#[derive(Clone, Debug)]
pub struct CnmtInfo {
    pub title_id: u64,
    pub version: u32,
    pub meta_type: u8, // 0x80=Application, 0x81=Patch, 0x82=AddOnContent
    pub content_ids: Vec<([u8; 16], u8)>,
}

pub fn parse_cnmt_from_nca(nca: &NcaReader) -> Result<CnmtInfo> {
    if nca.content_type != 1 {
        bail!("NCA is not a Meta NCA (content_type={})", nca.content_type);
    }
    let sec = nca
        .find_section_by_fs_type(1)
        .ok_or_else(|| anyhow!("Meta NCA has no PFS0 section"))?;
    let data = nca.open_section_data(sec)?;
    let pfs = Pfs0Reader::open(data)
        .context("failed to open Meta NCA PFS0 section (corrupt NCA or wrong decryption key)")?;
    let cnmt_ent = pfs
        .entries
        .iter()
        .find(|e| e.name.to_ascii_lowercase().ends_with(".cnmt"))
        .ok_or_else(|| anyhow!("Meta NCA PFS0 contains no .cnmt file"))?;
    let raw = pfs.read_entry(cnmt_ent)?;
    if raw.len() < 0x20 {
        bail!("CNMT shorter than 0x20 bytes");
    }
    let title_id = u64::from_le_bytes(raw[0..8].try_into().unwrap());
    let version = u32::from_le_bytes(raw[8..12].try_into().unwrap());
    let meta_type = raw[12];
    let ext_hdr_size = u16::from_le_bytes(raw[14..16].try_into().unwrap()) as usize;
    let content_count = u16::from_le_bytes(raw[16..18].try_into().unwrap()) as usize;
    let rec_start = 0x20usize.saturating_add(ext_hdr_size);
    let mut content_ids = Vec::with_capacity(content_count);
    for i in 0..content_count {
        let off = rec_start + i * 0x38;
        if off + 0x38 > raw.len() {
            break;
        }
        let mut cid = [0u8; 16];
        cid.copy_from_slice(&raw[off + 0x20..off + 0x30]);
        let rtype = raw[off + 0x36];
        content_ids.push((cid, rtype));
    }
    Ok(CnmtInfo {
        title_id,
        version,
        meta_type,
        content_ids,
    })
}

pub fn open_plain_dnca(storage: Arc<dyn ReadAt>) -> Result<NcaReader> {
    if storage.len() < 0xC00 {
        bail!("plain DNCA shorter than 0xC00 header");
    }
    let mut magic = [0u8; 4];
    storage.read_exact_at(0x200, &mut magic)?;
    if &magic != b"DNCA" && &magic != b"NCA3" && &magic != b"NCA2" {
        bail!("NCA is not a decrypted plaintext DNCA (magic={:?})", magic);
    }
    NcaReader::open(storage, &ProdKeys::default())
}

pub fn canonicalize_nso_modules(extracted_mods: &[String]) -> Vec<String> {
    let mut modules = Vec::new();
    let canonical = [
        "main", "subsdk0", "subsdk1", "subsdk2", "subsdk3", "subsdk4", "subsdk5", "subsdk6",
        "subsdk7", "subsdk8", "subsdk9", "sdk",
    ];
    for m in canonical {
        if extracted_mods.iter().any(|x| x == m) {
            modules.push(m.to_string());
        }
    }
    for m in extracted_mods {
        if m != "rtld" && !modules.iter().any(|x| x == m) {
            modules.push(m.clone());
        }
    }
    modules
}

// ---------- High-Level Package Opening & Extraction ----------

pub struct LoadedPackage {
    pub ncas: Vec<NcaReader>,
    pub open_errors: Vec<String>,
}

impl LoadedPackage {
    pub fn err_summary(&self) -> String {
        if self.open_errors.is_empty() {
            String::new()
        } else {
            format!(" (NCA errors: {})", self.open_errors.join("; "))
        }
    }
}

pub fn parse_nca_content_id_from_name(name: &str) -> Option<[u8; 16]> {
    let base = Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(name);
    let prefix = base.split('.').next()?;
    if prefix.len() != 32 {
        return None;
    }
    let bytes = decode_hex_secret(prefix)?;
    if bytes.len() != 16 {
        return None;
    }
    let mut out = [0u8; 16];
    out.copy_from_slice(&bytes);
    Some(out)
}

type NczCacheKey = (PathBuf, u64, u128, String);

struct NczCacheState {
    dirs: HashSet<PathBuf>,
    entries: HashMap<NczCacheKey, PathBuf>,
    inflight: HashSet<NczCacheKey>,
    seq: u64,
}

static NCZ_CACHE: OnceLock<(Mutex<NczCacheState>, Condvar)> = OnceLock::new();

fn ncz_cache() -> &'static (Mutex<NczCacheState>, Condvar) {
    NCZ_CACHE.get_or_init(|| {
        (
            Mutex::new(NczCacheState {
                dirs: HashSet::new(),
                entries: HashMap::new(),
                inflight: HashSet::new(),
                seq: 0,
            }),
            Condvar::new(),
        )
    })
}

/// Remove all cached decompressed `.nca` temp files created from `.ncz` entries in `open_package`.
pub fn clear_ncz_cache() {
    let Some((mu, _)) = NCZ_CACHE.get() else {
        return;
    };
    if let Ok(mut guard) = mu.lock() {
        for (_, p) in guard.entries.drain() {
            let _ = fs::remove_file(&p);
        }
        if guard.inflight.is_empty() {
            for d in guard.dirs.drain() {
                let _ = fs::remove_dir_all(&d);
            }
        }
    }
}

/// RAII guard that clears the shared NCZ decompression cache when dropped.
pub struct NczCacheGuard;

impl Drop for NczCacheGuard {
    fn drop(&mut self) {
        clear_ncz_cache();
    }
}

fn pick_ncz_cache_dir(fallback_dir: &Path) -> Result<PathBuf> {
    let preferred = fallback_dir.join("ncz_cache");
    if !fallback_dir.as_os_str().is_empty() && fs::create_dir_all(&preferred).is_ok() {
        // Verify writability with a tiny probe only when creating/choosing the directory.
        let probe = preferred.join(format!(".w_{}", std::process::id()));
        if fs::write(&probe, b"").is_ok() {
            let _ = fs::remove_file(&probe);
            return Ok(preferred);
        }
    }
    let d = std::env::temp_dir().join(format!("nx18_ncz_cache_{}", std::process::id()));
    fs::create_dir_all(&d)?;
    Ok(d)
}

fn get_or_decompress_ncz_cached(
    pkg_path: &Path,
    meta: &fs::Metadata,
    entry_name: &str,
    sub: &dyn ReadAt,
    fallback_dir: &Path,
    tag: &str,
    idx: usize,
) -> Result<PathBuf> {
    let canon = fs::canonicalize(pkg_path).unwrap_or_else(|_| pkg_path.to_path_buf());
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let key: NczCacheKey = (canon, meta.len(), mtime_ns, entry_name.to_string());
    let (mu, cv) = ncz_cache();

    let (target_path, cached_hit) = {
        let Ok(mut guard) = mu.lock() else {
            let out_nca = fallback_dir.join(format!("{tag}_{idx}.nca"));
            decompress_ncz_to_file(sub, &out_nca)?;
            return Ok(out_nca);
        };
        loop {
            if let Some(existing) = guard.entries.get(&key) {
                if existing.is_file() {
                    break (existing.clone(), true);
                }
                guard.entries.remove(&key);
            }
            if guard.inflight.contains(&key) {
                guard = match cv.wait(guard) {
                    Ok(g) => g,
                    Err(e) => e.into_inner(),
                };
                continue;
            }
            let dir = pick_ncz_cache_dir(fallback_dir)?;
            guard.dirs.insert(dir.clone());
            let seq = guard.seq;
            guard.seq += 1;
            guard.inflight.insert(key.clone());
            break (dir.join(format!("ncz_{seq}.nca")), false);
        }
    };

    if cached_hit {
        return Ok(target_path);
    }

    struct InflightGuard<'a> {
        mu: &'a Mutex<NczCacheState>,
        cv: &'a Condvar,
        key: NczCacheKey,
    }
    impl Drop for InflightGuard<'_> {
        fn drop(&mut self) {
            if let Ok(mut guard) = self.mu.lock() {
                guard.inflight.remove(&self.key);
            }
            self.cv.notify_all();
        }
    }
    let _inflight = InflightGuard {
        mu,
        cv,
        key: key.clone(),
    };

    let part_path = target_path.with_extension("nca.part");
    if let Err(e) = decompress_ncz_to_file(sub, &part_path) {
        let _ = fs::remove_file(&part_path);
        return Err(e);
    }
    if let Err(e) = fs::rename(&part_path, &target_path) {
        let _ = fs::remove_file(&part_path);
        if target_path.is_file() {
            if let Ok(mut guard) = mu.lock() {
                guard.entries.insert(key, target_path.clone());
            }
            return Ok(target_path);
        }
        return Err(e.into());
    }
    if let Ok(mut guard) = mu.lock() {
        guard.entries.insert(key, target_path.clone());
    }
    Ok(target_path)
}

pub fn open_package(
    pkg_path: &Path,
    keys: &mut ProdKeys,
    scratch_dir: &Path,
    tag: &str,
) -> Result<LoadedPackage> {
    let meta = fs::metadata(pkg_path)
        .with_context(|| format!("stat archive {}", pkg_path.display()))?;
    if meta.is_dir() {
        // Plain DNCA folder support
        let mut ncas = Vec::new();
        let mut open_errors = Vec::new();
        let mut paths: Vec<PathBuf> = fs::read_dir(pkg_path)?
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| {
                p.is_file()
                    && p.file_name()
                        .and_then(|s| s.to_str())
                        .map(|s| s.ends_with(".nca"))
                        .unwrap_or(false)
            })
            .collect();
        paths.sort();
        for p in paths {
            let st = FileStorage::open(&p)?;
            let cid = p
                .file_name()
                .and_then(|s| s.to_str())
                .and_then(parse_nca_content_id_from_name);
            match NcaReader::open(st, keys) {
                Ok(mut nca) => {
                    nca.content_id = cid;
                    ncas.push(nca);
                }
                Err(e) => open_errors.push(format!("{}: {e:#}", p.display())),
            }
        }
        return Ok(LoadedPackage { ncas, open_errors });
    }

    let storage = FileStorage::open(pkg_path)?;
    let mut magic = [0u8; 4];
    storage.read_exact_at(0, &mut magic)?;

    let (entries, is_pfs0): (Vec<ArchiveEntry>, bool) = if &magic == b"PFS0" {
        let pfs = Pfs0Reader::open(storage.clone())?;
        // First pass: import all .tik tickets before opening any NCAs
        for ent in &pfs.entries {
            if ent.name.to_ascii_lowercase().ends_with(".tik") && ent.size <= MAX_TICKET_BYTES {
                if let Ok(tik_bytes) = pfs.read_entry(ent) {
                    let _ = keys.import_ticket(&tik_bytes);
                }
            }
        }
        (pfs.entries, true)
    } else {
        let xci = XciReader::open(storage.clone())?;
        for ent in &xci.secure.entries {
            if ent.name.to_ascii_lowercase().ends_with(".tik") && ent.size <= MAX_TICKET_BYTES {
                if let Ok(tik_bytes) = storage.read_vec(ent.offset, ent.size as usize) {
                    let _ = keys.import_ticket(&tik_bytes);
                }
            }
        }
        (xci.secure.entries, false)
    };
    let _ = is_pfs0;

    let mut ncas = Vec::new();
    let mut open_errors = Vec::new();
    for (idx, ent) in entries.iter().enumerate() {
        let low = ent.name.to_ascii_lowercase();
        let cid = parse_nca_content_id_from_name(&ent.name);
        if low.ends_with(".nca") {
            let sub: Arc<dyn ReadAt> = SubStorage::new(storage.clone(), ent.offset, ent.size)?;
            match NcaReader::open(sub, keys) {
                Ok(mut nca) => {
                    nca.content_id = cid;
                    ncas.push(nca);
                }
                Err(e) => open_errors.push(format!("{}: {e:#}", ent.name)),
            }
        } else if low.ends_with(".ncz") {
            let sub: Arc<dyn ReadAt> = SubStorage::new(storage.clone(), ent.offset, ent.size)?;
            let out_nca =
                get_or_decompress_ncz_cached(pkg_path, &meta, &ent.name, sub.as_ref(), scratch_dir, tag, idx)?;
            let dec_st = FileStorage::open(&out_nca)?;
            match NcaReader::open(dec_st, keys) {
                Ok(mut nca) => {
                    nca.content_id = cid;
                    ncas.push(nca);
                }
                Err(e) => open_errors.push(format!("{}: {e:#}", ent.name)),
            }
        }
    }

    Ok(LoadedPackage { ncas, open_errors })
}

#[derive(Clone, Debug)]
pub struct ExtractedArchive {
    pub title_id: String,
    pub program_id: u64,
    pub name: String,
    pub version: String,
    pub exefs_dir: PathBuf,
    pub modules: Vec<String>,
    pub romfs_img_path: PathBuf,
    pub storage_mode_used: String,
    pub icon_jpg: Option<Vec<u8>>,
}

/// Extract ExeFS and RomFS (`DMROMFS1` flat image) from Switch archives.
pub fn extract_archive_to_cartridge(
    base_path: &Path,
    update_path: Option<&Path>,
    prod_keys_path: &Path,
    work_dir: &Path,
    out_romfs_img: &Path,
) -> Result<ExtractedArchive> {
    let scratch = work_dir.join("ncz_scratch");
    fs::create_dir_all(&scratch)?;

    let mut keys = if prod_keys_path.is_file() {
        ProdKeys::from_file(prod_keys_path)?
    } else {
        ProdKeys::default()
    };

    let base_pkg = open_package(base_path, &mut keys, &scratch, "base")?;
    let upd_pkg = match update_path {
        Some(up) => Some(open_package(up, &mut keys, &scratch, "upd")?),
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
                base_path.display(),
                base_pkg.err_summary()
            )
        })?;

    let program_id = base_prog.title_id;
    let title_id = format!("{program_id:016X}");

    let emb_patch_cnmt = base_cnmts
        .iter()
        .filter(|c| c.meta_type == 0x81 && (c.title_id & !0xFFFu64) == (program_id & !0xFFFu64))
        .max_by_key(|c| c.version);

    let upd_prog = upd_pkg
        .as_ref()
        .and_then(|pkg| {
            pkg.ncas
                .iter()
                .find(|n| n.content_type == 0 && (n.title_id == program_id || n.title_id == (program_id | 0x800)))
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
                            && (n.title_id == program_id || n.title_id == (program_id | 0x800))
                            && n.content_id
                                .is_some_and(|cid| pc.content_ids.iter().any(|(c, _)| *c == cid))
                    })
                })
                .or_else(|| {
                    base_pkg.ncas.iter().find(|n| {
                        n.content_type == 0
                            && !std::ptr::eq(*n, base_prog)
                            && (n.title_id == (program_id | 0x800)
                                || (n.title_id == program_id && n.is_patch_program()))
                    })
                })
        });

    if upd_prog.is_none() && base_prog.is_sparse() {
        bail!(
            "the base game's Program NCA in {} is sparse and requires its update package",
            base_path.display()
        );
    }

    // Control NCA: prefer external update's Control NCA, then embedded patch Control NCA, then base's
    let ctrl_nca = upd_pkg
        .as_ref()
        .and_then(|pkg| {
            pkg.ncas
                .iter()
                .find(|n| n.content_type == 2 && (n.title_id == program_id || n.title_id == (program_id | 0x800)))
                .or_else(|| pkg.ncas.iter().find(|n| n.content_type == 2))
        })
        .or_else(|| {
            emb_patch_cnmt.and_then(|pc| {
                base_pkg.ncas.iter().find(|n| {
                    n.content_type == 2
                        && (n.title_id == program_id || n.title_id == (program_id | 0x800))
                        && n.content_id
                            .is_some_and(|cid| pc.content_ids.iter().any(|(c, _)| *c == cid))
                })
            })
        })
        .or_else(|| {
            app_cnmt.and_then(|ac| {
                base_pkg.ncas.iter().find(|n| {
                    n.content_type == 2
                        && n.title_id == program_id
                        && n.content_id
                            .is_some_and(|cid| ac.content_ids.iter().any(|(c, _)| *c == cid))
                })
            })
        })
        .or_else(|| {
            base_pkg
                .ncas
                .iter()
                .find(|n| n.content_type == 2 && n.title_id == program_id)
        });

    let ctrl = ctrl_nca
        .and_then(|c| read_control_nca(c).ok())
        .unwrap_or_else(|| ControlNacp {
            title: title_id.clone(),
            publisher: String::new(),
            version: "1.0.0".to_string(),
            icon_jpg: None,
            raw_nacp: None,
        });
    let name = if ctrl.title.is_empty() {
        title_id.clone()
    } else {
        ctrl.title
    };

    // 1. Extract ExeFS (from update Program NCA if present, else base Program NCA)
    let exefs_dir = work_dir.join("exefs");
    fs::create_dir_all(&exefs_dir)?;
    let exefs_nca = upd_prog.unwrap_or(base_prog);
    let code_sec = exefs_nca
        .find_code_section()
        .ok_or_else(|| anyhow!("Program NCA has no ExeFS (PFS0) section"))?;
    let code_data = exefs_nca.open_section_data(code_sec)?;
    let exefs_pfs = Pfs0Reader::open(code_data)
        .context("failed to open Program NCA ExeFS PFS0 section (corrupt NCA or wrong titlekey)")?;
    let mut extracted_mods = Vec::new();
    for ent in &exefs_pfs.entries {
        if ent.name.is_empty() || ent.name.contains('/') || ent.name.contains("..") {
            continue;
        }
        let dst = exefs_dir.join(&ent.name);
        let bytes = exefs_pfs.read_entry(ent)?;
        fs::write(&dst, &bytes)?;
        if bytes.len() >= 4 && &bytes[0..4] == b"NSO0" {
            extracted_mods.push(ent.name.clone());
        }
    }

    // Order modules canonically: main, subsdk0..9, sdk (rtld excluded from cartridge dylib unless needed; loader runs main/subsdk/sdk)
    let modules = canonicalize_nso_modules(&extracted_mods);

    // 2. Extract RomFS -> DMROMFS1 (romfs_img)
    if let Some(parent) = out_romfs_img.parent() {
        fs::create_dir_all(parent)?;
    }
    let has_romfs = base_prog.find_section_by_fs_type(0).is_some()
        || upd_prog.and_then(|u| u.find_section_by_fs_type(0)).is_some();

    let storage_mode_used = "romfs_img".to_string();

    if !has_romfs {
        write_empty_dmromfs1(out_romfs_img)?;
    } else if let Some(upd) = upd_prog {
        if let Some(upd_sec) = upd.find_section_by_fs_type(0) {
            if upd_sec.reloc.is_some() {
                let romfs_st: Arc<dyn ReadAt> = BktrRomfsReader::open(base_prog, upd)?;
                let files = enumerate_switch_romfs(romfs_st.as_ref())?;
                write_streaming_dmromfs1(romfs_st.as_ref(), &files, out_romfs_img)?;
            } else {
                // Non-BKTR update RomFS: merge base RomFS files (if any) with update RomFS overriding collisions.
                let base_opt = if let Some(bsec) = base_prog.find_section_by_fs_type(0) {
                    let bst = base_prog.open_section_data(bsec)?;
                    let bfiles = enumerate_switch_romfs(bst.as_ref())?;
                    Some((bst, bfiles))
                } else {
                    None
                };
                let ust = upd.open_section_data(upd_sec)?;
                let ufiles = enumerate_switch_romfs(ust.as_ref())?;
                if base_opt.is_none() {
                    write_streaming_dmromfs1(ust.as_ref(), &ufiles, out_romfs_img)?;
                } else {
                    let (bst, bfiles) = base_opt.unwrap();
                    let u_paths: std::collections::HashSet<String> =
                        ufiles.iter().map(|f| f.path.clone()).collect();
                    let mut combined: Vec<(String, Arc<dyn ReadAt>, u64, u64)> =
                        Vec::with_capacity(bfiles.len() + ufiles.len());
                    for sf in bfiles {
                        if !u_paths.contains(&sf.path) {
                            combined.push((sf.path, bst.clone(), sf.ivfc_offset, sf.size));
                        }
                    }
                    for sf in ufiles {
                        combined.push((sf.path, ust.clone(), sf.ivfc_offset, sf.size));
                    }
                    combined.sort_by(|a, b| a.0.cmp(&b.0));
                    let total_base_only = combined.len();
                    let mut merged_files = Vec::with_capacity(total_base_only);
                    struct MultiStorage {
                        entries: Vec<(Arc<dyn ReadAt>, u64, u64, u64)>, // (storage, virt_off, src_off, size)
                    }
                    impl ReadAt for MultiStorage {
                        fn len(&self) -> u64 {
                            self.entries
                                .last()
                                .map(|(_, v, _, s)| v.saturating_add(*s))
                                .unwrap_or(0)
                        }
                        fn read_exact_at(&self, offset: u64, mut buf: &mut [u8]) -> Result<()> {
                            let mut cur = offset;
                            while !buf.is_empty() {
                                let idx = self
                                    .entries
                                    .partition_point(|(_, v, _, s)| v.saturating_add(*s) <= cur);
                                let Some((st, virt, src, sz)) = self.entries.get(idx) else {
                                    bail!("MultiStorage read out of range at {cur:#x}");
                                };
                                let rel = cur - virt;
                                let avail = sz.saturating_sub(rel);
                                if avail == 0 {
                                    bail!("MultiStorage zero-length gap at {cur:#x}");
                                }
                                let take = (buf.len() as u64).min(avail) as usize;
                                let (head, tail) = buf.split_at_mut(take);
                                st.read_exact_at(src + rel, head)?;
                                cur = cur.checked_add(take as u64).context("MultiStorage offset overflow")?;
                                buf = tail;
                            }
                            Ok(())
                        }
                    }
                    let mut virt_entries = Vec::with_capacity(combined.len());
                    let mut voff = 0u64;
                    for (path, st, src_off, size) in combined {
                        merged_files.push(SwitchRomfsFile {
                            path,
                            ivfc_offset: voff,
                            size,
                        });
                        virt_entries.push((st, voff, src_off, size));
                        voff = voff.checked_add(size).context("merged RomFS size overflow")?;
                    }
                    let merged_st = MultiStorage {
                        entries: virt_entries,
                    };
                    write_streaming_dmromfs1(&merged_st, &merged_files, out_romfs_img)?;
                }
            }
        } else {
            let sec = base_prog
                .find_section_by_fs_type(0)
                .ok_or_else(|| anyhow!("base Program NCA missing RomFS section"))?;
            let romfs_st = base_prog.open_section_data(sec)?;
            let files = enumerate_switch_romfs(romfs_st.as_ref())?;
            write_streaming_dmromfs1(romfs_st.as_ref(), &files, out_romfs_img)?;
        }
    } else {
        let sec = base_prog
            .find_section_by_fs_type(0)
            .ok_or_else(|| anyhow!("base Program NCA missing RomFS section"))?;
        let romfs_st = base_prog.open_section_data(sec)?;
        let files = enumerate_switch_romfs(romfs_st.as_ref())?;
        write_streaming_dmromfs1(romfs_st.as_ref(), &files, out_romfs_img)?;
    }

    // Clean up temporary NCZ scratch files
    let _ = fs::remove_dir_all(&scratch);

    Ok(ExtractedArchive {
        title_id,
        program_id,
        name,
        version: ctrl.version,
        exefs_dir,
        modules,
        romfs_img_path: out_romfs_img.to_path_buf(),
        storage_mode_used,
        icon_jpg: ctrl.icon_jpg,
    })
}

/// Extract DLC `.nsp`/`.xci`/`.nsz` packages into `out_aoc_dir/<index>.img` (`DMROMFS1`).
/// Returns the number of DLC images written.
pub fn extract_dlc_packages_to_aoc(
    dlc_paths: &[String],
    app_id: u64,
    prod_keys_path: &Path,
    work_dir: &Path,
    out_aoc_dir: &Path,
) -> Result<usize> {
    let active: Vec<&str> = dlc_paths
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    if active.is_empty() {
        return Ok(0);
    }
    let scratch = work_dir.join("dlc_ncz_scratch");
    fs::create_dir_all(&scratch)?;
    fs::create_dir_all(out_aoc_dir)?;

    let mut keys = if prod_keys_path.is_file() {
        ProdKeys::from_file(prod_keys_path)?
    } else {
        ProdKeys::default()
    };

    let mut used_indices: HashSet<u32> = HashSet::new();
    let mut written = 0usize;
    for (di, dp) in active.iter().enumerate() {
        let pkg = open_package(Path::new(dp), &mut keys, &scratch, &format!("dlc{di}"))?;
        let cnmt_info = pkg
            .ncas
            .iter()
            .find(|n| n.content_type == 1)
            .and_then(|m| parse_cnmt_from_nca(m).ok());
        let data_nca = pkg
            .ncas
            .iter()
            .find(|n| n.content_type == 4 || n.content_type == 5)
            .ok_or_else(|| {
                anyhow!(
                    "no Data/PublicData NCA found in DLC {dp}{}",
                    pkg.err_summary()
                )
            })?;
        let raw_tid = cnmt_info
            .as_ref()
            .filter(|c| c.meta_type == 0x82 && c.title_id != 0)
            .map(|c| c.title_id)
            .unwrap_or(data_nca.title_id);
        let base = app_id.checked_add(0x1000).unwrap_or(app_id);
        let mut idx = if raw_tid > base && raw_tid <= base.saturating_add(2000) {
            (raw_tid - base) as u32
        } else if (raw_tid & 0x1000) != 0 && (1..=2000).contains(&(raw_tid & 0xFFF)) {
            (raw_tid & 0xFFF) as u32
        } else {
            0
        };
        if idx == 0 || used_indices.contains(&idx) {
            idx = (1u32..=2000)
                .find(|cand| !used_indices.contains(cand))
                .ok_or_else(|| anyhow!("too many DLC packages (> 2000)"))?;
        }
        used_indices.insert(idx);

        let aoc_img = out_aoc_dir.join(format!("{idx}.img"));
        match data_nca.find_section_by_fs_type(0) {
            Some(sec) => {
                let romfs_st = data_nca.open_section_data(sec)?;
                let files = enumerate_switch_romfs(romfs_st.as_ref())?;
                write_streaming_dmromfs1(romfs_st.as_ref(), &files, &aoc_img)?;
            }
            None => {
                write_empty_dmromfs1(&aoc_img)?;
            }
        }
        written += 1;
    }

    let _ = fs::remove_dir_all(&scratch);
    Ok(written)
}

/// Extract a decrypted `DNCA` snapshot (base + optional BKTR patch Program NCA + Control NCA)
/// without needing `prod.keys`. Used for `native` snapshots inside `.nx` archives.
pub fn extract_plain_dnca_snapshot(
    nca_files: &[(String, Arc<dyn ReadAt>)],
    expected_program_id: Option<u64>,
    work_dir: &Path,
    out_romfs_img: &Path,
) -> Result<ExtractedArchive> {
    let mut named_ncas: Vec<(String, NcaReader)> = Vec::new();
    for (name, st) in nca_files {
        let nca = open_plain_dnca(st.clone())
            .with_context(|| format!("open plain DNCA '{name}'"))?;
        named_ncas.push((name.clone(), nca));
    }

    // Parse CNMTs (if any) to prefer the Patch/target Control NCA over Base Control NCA.
    let mut patch_ctrl_hex: Option<String> = None;
    for (_, nca) in &named_ncas {
        if nca.content_type == 1 {
            if let Ok(cm) = parse_cnmt_from_nca(nca) {
                if cm.meta_type == 0x81 {
                    if let Some((cid, _)) = cm.content_ids.iter().find(|(_, rt)| *rt == 3) {
                        patch_ctrl_hex = Some(
                            cid.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                        );
                    }
                }
            }
        }
    }

    // Identify base Program NCA (no BKTR reloc) and optional patch Program NCA (has BKTR reloc).
    let progs: Vec<&NcaReader> = named_ncas
        .iter()
        .map(|(_, n)| n)
        .filter(|n| {
            n.content_type == 0
                && expected_program_id.map_or(true, |pid| n.title_id == pid)
        })
        .collect();
    if progs.is_empty() {
        bail!("no plain DNCA Program NCA found in native snapshot");
    }

    let patch_prog = progs.iter().copied().find(|n| {
        n.find_section_by_fs_type(0)
            .and_then(|s| s.reloc.as_ref())
            .is_some()
    });
    let base_prog = progs
        .iter()
        .copied()
        .find(|n| {
            n.find_section_by_fs_type(0)
                .and_then(|s| s.reloc.as_ref())
                .is_none()
        })
        .or_else(|| progs.first().copied())
        .ok_or_else(|| anyhow!("no base Program DNCA found"))?;

    let program_id = expected_program_id.unwrap_or(base_prog.title_id);
    let title_id = format!("{program_id:016X}");

    let ctrl_nca = patch_ctrl_hex
        .as_deref()
        .and_then(|hex| {
            named_ncas.iter().find_map(|(name, n)| {
                if n.content_type == 2 && name.to_ascii_lowercase().starts_with(hex) {
                    Some(n)
                } else {
                    None
                }
            })
        })
        .or_else(|| {
            named_ncas
                .iter()
                .rev()
                .find_map(|(_, n)| {
                    if n.content_type == 2 && n.title_id == program_id {
                        Some(n)
                    } else {
                        None
                    }
                })
        })
        .or_else(|| {
            named_ncas
                .iter()
                .rev()
                .find_map(|(_, n)| if n.content_type == 2 { Some(n) } else { None })
        });

    let ctrl = ctrl_nca
        .and_then(|c| read_control_nca(c).ok())
        .unwrap_or_default();

    // 1. Extract ExeFS (from patch Program NCA if present, else base Program NCA)
    let exefs_dir = work_dir.join("exefs");
    fs::create_dir_all(&exefs_dir)?;
    let exefs_nca = patch_prog.unwrap_or(base_prog);
    let code_sec = exefs_nca
        .find_code_section()
        .ok_or_else(|| anyhow!("Program DNCA has no ExeFS (PFS0) section"))?;
    let code_data = exefs_nca.open_section_data(code_sec)?;
    let exefs_pfs = Pfs0Reader::open(code_data)
        .context("failed to open Program NCA ExeFS PFS0 section (corrupt NCA or wrong titlekey)")?;
    let mut extracted_mods = Vec::new();
    for ent in &exefs_pfs.entries {
        if ent.name.is_empty() || ent.name.contains('/') || ent.name.contains("..") {
            continue;
        }
        let dst = exefs_dir.join(&ent.name);
        let bytes = exefs_pfs.read_entry(ent)?;
        fs::write(&dst, &bytes)?;
        if bytes.len() >= 4 && &bytes[0..4] == b"NSO0" {
            extracted_mods.push(ent.name.clone());
        }
    }
    let modules = canonicalize_nso_modules(&extracted_mods);

    // 2. Extract RomFS into DMROMFS1 (merging base + BKTR patch when present)
    if let Some(parent) = out_romfs_img.parent() {
        fs::create_dir_all(parent)?;
    }
    let has_romfs = base_prog.find_section_by_fs_type(0).is_some()
        || patch_prog.and_then(|u| u.find_section_by_fs_type(0)).is_some();
    if !has_romfs {
        write_empty_dmromfs1(out_romfs_img)?;
    } else {
        let romfs_st: Arc<dyn ReadAt> = if let Some(upd) = patch_prog {
            BktrRomfsReader::open(base_prog, upd)?
        } else {
            let sec = base_prog
                .find_section_by_fs_type(0)
                .ok_or_else(|| anyhow!("Program DNCA missing RomFS section"))?;
            base_prog.open_section_data(sec)?
        };
        let files = enumerate_switch_romfs(romfs_st.as_ref())?;
        write_streaming_dmromfs1(romfs_st.as_ref(), &files, out_romfs_img)?;
    }

    Ok(ExtractedArchive {
        title_id: title_id.clone(),
        program_id,
        name: ctrl.title,
        version: ctrl.version,
        exefs_dir,
        modules,
        romfs_img_path: out_romfs_img.to_path_buf(),
        storage_mode_used: "romfs_img".to_string(),
        icon_jpg: ctrl.icon_jpg,
    })
}

/// Probe a native DLC DNCA set to extract its Add-On Content title ID (from Meta CNMT or Data NCA).
pub fn probe_plain_dnca_dlc_tid(nca_files: &[(String, Arc<dyn ReadAt>)]) -> Option<u64> {
    let mut fallback_tid = None;
    for (_, st) in nca_files {
        let Ok(nca) = open_plain_dnca(st.clone()) else {
            continue;
        };
        if nca.content_type == 1 {
            if let Ok(cm) = parse_cnmt_from_nca(&nca) {
                if cm.meta_type == 0x82 && cm.title_id != 0 {
                    return Some(cm.title_id);
                }
            }
        } else if (nca.content_type == 4 || nca.content_type == 5) && nca.title_id != 0 {
            fallback_tid = Some(nca.title_id);
        }
    }
    fallback_tid
}

/// Extract a decrypted DLC Data/PublicData DNCA RomFS into a flat `DMROMFS1` image at `out_romfs_img`.
pub fn extract_plain_dnca_dlc(
    nca_files: &[(String, Arc<dyn ReadAt>)],
    out_romfs_img: &Path,
) -> Result<Option<u64>> {
    let mut addon_tid = None;
    let mut data_nca: Option<NcaReader> = None;
    for (name, st) in nca_files {
        let nca = open_plain_dnca(st.clone())
            .with_context(|| format!("open plain DLC DNCA '{name}'"))?;
        if nca.content_type == 1 {
            if let Ok(cm) = parse_cnmt_from_nca(&nca) {
                if cm.meta_type == 0x82 && cm.title_id != 0 {
                    addon_tid = Some(cm.title_id);
                }
            }
        } else if nca.content_type == 4 || nca.content_type == 5 {
            if addon_tid.is_none() && nca.title_id != 0 {
                addon_tid = Some(nca.title_id);
            }
            data_nca = Some(nca);
        }
    }
    if let Some(parent) = out_romfs_img.parent() {
        fs::create_dir_all(parent)?;
    }
    let Some(dn) = data_nca else {
        write_empty_dmromfs1(out_romfs_img)?;
        return Ok(addon_tid);
    };
    let Some(sec) = dn.find_section_by_fs_type(0) else {
        write_empty_dmromfs1(out_romfs_img)?;
        return Ok(addon_tid);
    };
    let romfs_st = dn.open_section_data(sec)?;
    let files = enumerate_switch_romfs(romfs_st.as_ref())?;
    write_streaming_dmromfs1(romfs_st.as_ref(), &files, out_romfs_img)?;
    Ok(addon_tid)
}

pub fn write_empty_dmromfs1(out_path: &Path) -> Result<()> {
    let (count, idx) = RomfsImage::encode_tree_index(&[])?;
    let mut head = Vec::with_capacity(HEAD_SIZE);
    head.extend_from_slice(MAGIC1);
    head.extend_from_slice(&(HEAD_SIZE as u64).to_le_bytes());
    head.extend_from_slice(&(idx.len() as u64).to_le_bytes());
    head.extend_from_slice(&count.to_le_bytes());
    let mut f = File::create(out_path)?;
    f.write_all(&head)?;
    f.write_all(&idx)?;
    f.flush()?;
    Ok(())
}

pub fn write_streaming_dmromfs1(
    romfs: &dyn ReadAt,
    files: &[SwitchRomfsFile],
    out_path: &Path,
) -> Result<()> {
    let f = File::create(out_path).with_context(|| format!("create {}", out_path.display()))?;
    let mut w = BufWriter::with_capacity(COPY_CHUNK, f);
    let zero_hdr = [0u8; HEAD_SIZE];
    w.write_all(&zero_hdr)?;
    let mut pos: u64 = HEAD_SIZE as u64;

    let mut chunk_buf = vec![0u8; COPY_CHUNK];
    let mut entries: Vec<(String, u64, u64, u8)> = Vec::with_capacity(files.len());
    let pad_zeros = [0u8; ALIGN];

    for sf in files {
        let pad = ((ALIGN as u64) - (pos & (ALIGN as u64 - 1))) & (ALIGN as u64 - 1);
        if pad > 0 {
            w.write_all(&pad_zeros[..pad as usize])?;
            pos += pad;
        }
        let file_off = pos;
        let mut done = 0u64;
        while done < sf.size {
            let take = ((sf.size - done) as usize).min(chunk_buf.len());
            romfs.read_exact_at(sf.ivfc_offset + done, &mut chunk_buf[..take])?;
            w.write_all(&chunk_buf[..take])?;
            done += take as u64;
            pos += take as u64;
        }
        entries.push((sf.path.clone(), file_off, sf.size, 0u8));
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

// ---------- Synthetic Archive Builder Helpers (for tests) ----------

#[cfg(any(test, feature = "test-helpers"))]
pub mod test_helpers {
    use super::*;

    pub fn build_pfs0(files: &[(&str, &[u8])]) -> Vec<u8> {
        let mut str_tab = Vec::new();
        let mut str_offs = Vec::new();
        for (name, _) in files {
            str_offs.push(str_tab.len() as u32);
            str_tab.extend_from_slice(name.as_bytes());
            str_tab.push(0);
        }
        while str_tab.len() % 16 != 0 {
            str_tab.push(0);
        }
        let mut out = Vec::new();
        out.extend_from_slice(b"PFS0");
        out.extend_from_slice(&(files.len() as u32).to_le_bytes());
        out.extend_from_slice(&(str_tab.len() as u32).to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());

        let mut data_off = 0u64;
        for (i, (_, data)) in files.iter().enumerate() {
            out.extend_from_slice(&data_off.to_le_bytes());
            out.extend_from_slice(&(data.len() as u64).to_le_bytes());
            out.extend_from_slice(&str_offs[i].to_le_bytes());
            out.extend_from_slice(&0u32.to_le_bytes());
            data_off += data.len() as u64;
        }
        out.extend_from_slice(&str_tab);
        for (_, data) in files {
            out.extend_from_slice(data);
        }
        out
    }

    /// Build a minimal valid Switch IVFC L6 RomFS blob holding flat root-level files (or 1-level dirs).
    pub fn build_switch_romfs(files: &[(&str, &[u8])]) -> Vec<u8> {
        // Simple 1-directory (root) RomFS with flat or nested files:
        // For tests, group by optional single directory component.
        let mut dir_meta = Vec::new();
        let mut file_meta = Vec::new();
        let mut data_blob = Vec::new();

        // Build file entries chained under root
        let mut prev_file_pos: Option<usize> = None;
        for (name, content) in files {
            let cur_pos = file_meta.len();
            if let Some(pp) = prev_file_pos {
                file_meta[pp + 4..pp + 8].copy_from_slice(&(cur_pos as u32).to_le_bytes());
            }
            prev_file_pos = Some(cur_pos);
            let data_off = data_blob.len() as u64;
            data_blob.extend_from_slice(content);
            while data_blob.len() % 16 != 0 {
                data_blob.push(0);
            }
            let nb = name.as_bytes();
            file_meta.extend_from_slice(&0u32.to_le_bytes()); // parent = root (0)
            file_meta.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes()); // next_sibling
            file_meta.extend_from_slice(&data_off.to_le_bytes());
            file_meta.extend_from_slice(&(content.len() as u64).to_le_bytes());
            file_meta.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes()); // hash_next
            file_meta.extend_from_slice(&(nb.len() as u32).to_le_bytes());
            file_meta.extend_from_slice(nb);
            while file_meta.len() % 4 != 0 {
                file_meta.push(0);
            }
        }

        // Root directory entry (offset 0)
        dir_meta.extend_from_slice(&0u32.to_le_bytes()); // parent
        dir_meta.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes()); // next_sibling
        dir_meta.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes()); // first_child_dir
        dir_meta.extend_from_slice(&(if files.is_empty() { 0xFFFF_FFFFu32 } else { 0u32 }).to_le_bytes());
        dir_meta.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes()); // hash_next
        dir_meta.extend_from_slice(&0u32.to_le_bytes()); // name_len = 0

        let dir_hash_off = 0x50u64;
        let dir_hash_sz = 4u64;
        let dir_meta_off = dir_hash_off + dir_hash_sz;
        let dir_meta_sz = dir_meta.len() as u64;
        let file_hash_off = dir_meta_off + dir_meta_sz;
        let file_hash_sz = 4u64;
        let file_meta_off = file_hash_off + file_hash_sz;
        let file_meta_sz = file_meta.len() as u64;
        let data_off = (file_meta_off + file_meta_sz + 15) & !15;

        let mut out = vec![0u8; data_off as usize];
        out[0x00..0x08].copy_from_slice(&0x50u64.to_le_bytes());
        out[0x08..0x10].copy_from_slice(&dir_hash_off.to_le_bytes());
        out[0x10..0x18].copy_from_slice(&dir_hash_sz.to_le_bytes());
        out[0x18..0x20].copy_from_slice(&dir_meta_off.to_le_bytes());
        out[0x20..0x28].copy_from_slice(&dir_meta_sz.to_le_bytes());
        out[0x28..0x30].copy_from_slice(&file_hash_off.to_le_bytes());
        out[0x30..0x38].copy_from_slice(&file_hash_sz.to_le_bytes());
        out[0x38..0x40].copy_from_slice(&file_meta_off.to_le_bytes());
        out[0x40..0x48].copy_from_slice(&file_meta_sz.to_le_bytes());
        out[0x48..0x50].copy_from_slice(&data_off.to_le_bytes());
        out[dir_hash_off as usize..dir_hash_off as usize + 4].copy_from_slice(&0u32.to_le_bytes());
        out[dir_meta_off as usize..dir_meta_off as usize + dir_meta.len()].copy_from_slice(&dir_meta);
        out[file_hash_off as usize..file_hash_off as usize + 4].copy_from_slice(&0u32.to_le_bytes());
        out[file_meta_off as usize..file_meta_off as usize + file_meta.len()].copy_from_slice(&file_meta);
        out.extend_from_slice(&data_blob);
        out
    }

    pub fn build_encrypted_nca3(
        header_key: &[u8; 32],
        kak_app_00: &[u8; 16],
        ctr_key: &[u8; 16],
        content_type: u8,
        title_id: u64,
        exefs_pfs0: Option<&[u8]>,
        romfs_data: Option<&[u8]>,
    ) -> Vec<u8> {
        let mut hdr = vec![0u8; 0xC00];
        hdr[0x200..0x204].copy_from_slice(b"NCA3");
        hdr[0x205] = content_type;
        hdr[0x206] = 0; // key_gen 0 -> master_key_00
        hdr[0x207] = 0; // application
        hdr[0x210..0x218].copy_from_slice(&title_id.to_le_bytes());

        // Encrypt key area (slot 2 holds ctr_key)
        let mut key_area = [0u8; 64];
        key_area[0x20..0x30].copy_from_slice(ctr_key);
        ffi::aes128_ecb_encrypt(kak_app_00, &mut key_area).unwrap();
        hdr[0x300..0x340].copy_from_slice(&key_area);

        let mut body = Vec::new();
        let mut cur_off = 0xC00u64;

        let mut add_sec = |idx: usize, fs_type: u8, hash_type: u8, payload: &[u8], ctr_raw: u64| {
            let start = cur_off;
            let padded_len = (payload.len() as u64 + 0x1FF) & !0x1FF;
            let end = start + padded_len.max(0x200);
            let se = 0x240 + idx * 16;
            hdr[se..se + 4].copy_from_slice(&((start / 0x200) as u32).to_le_bytes());
            hdr[se + 4..se + 8].copy_from_slice(&((end / 0x200) as u32).to_le_bytes());

            let fs = &mut hdr[0x400 + idx * 0x200..0x400 + (idx + 1) * 0x200];
            fs[0..2].copy_from_slice(&2u16.to_le_bytes());
            fs[2] = fs_type;
            fs[3] = hash_type;
            fs[4] = 3; // AES-CTR
            if hash_type == 2 {
                fs[0x40..0x48].copy_from_slice(&0u64.to_le_bytes());
                fs[0x48..0x50].copy_from_slice(&(payload.len() as u64).to_le_bytes());
            } else {
                fs[0x08..0x0C].copy_from_slice(b"IVFC");
                fs[0x14..0x18].copy_from_slice(&2u32.to_le_bytes()); // 2 levels => L0 is data at +0x18
                fs[0x18..0x20].copy_from_slice(&0u64.to_le_bytes());
                fs[0x20..0x28].copy_from_slice(&(payload.len() as u64).to_le_bytes());
            }
            fs[0x140..0x148].copy_from_slice(&ctr_raw.to_le_bytes());

            let mut enc = vec![0u8; (end - start) as usize];
            enc[..payload.len()].copy_from_slice(payload);
            ffi::aes128_ctr_crypt_offset(ctr_key, &ctr_raw.to_be_bytes(), start, &mut enc).unwrap();
            body.extend_from_slice(&enc);
            cur_off = end;
        };

        if let Some(ex) = exefs_pfs0 {
            add_sec(0, 1, 2, ex, 0x0000_0001_0000_0002);
        }
        if let Some(rf) = romfs_data {
            add_sec(1, 0, 3, rf, 0x0000_0003_0000_0004);
        }

        hdr[0x208..0x210].copy_from_slice(&cur_off.to_le_bytes());
        ffi::aes128_xts_nintendo_encrypt(header_key, 0, &mut hdr).unwrap();
        hdr.extend_from_slice(&body);
        hdr
    }
}

#[cfg(test)]
mod tests {
    use super::test_helpers::*;
    use super::*;

    #[test]
    fn crypto_xts_ctr_and_ticket_offsets() {
        let key32 = [0x11u8; 32];
        let mut buf = vec![0u8; 0x400];
        for (i, b) in buf.iter_mut().enumerate() {
            *b = (i as u8).wrapping_mul(37).wrapping_add(5);
        }
        let orig = buf.clone();
        ffi::aes128_xts_nintendo_encrypt(&key32, 0, &mut buf).unwrap();
        assert_ne!(buf, orig);
        ffi::aes128_xts_nintendo_decrypt(&key32, 0, &mut buf).unwrap();
        assert_eq!(buf, orig);

        // CTR offset alignment test (aligned vs unaligned mid-block slice)
        let k16 = [0x22u8; 16];
        let upper = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08];
        let mut full = vec![0xA5u8; 64];
        ffi::aes128_ctr_crypt_offset(&k16, &upper, 0x100, &mut full).unwrap();
        let mut sub = full[13..51].to_vec();
        ffi::aes128_ctr_crypt_offset(&k16, &upper, 0x100 + 13, &mut sub).unwrap();
        assert!(sub.iter().all(|&b| b == 0xA5));

        // Ticket v2 RSA-2048 SHA256 (0x010004 => body at 0x140)
        let mut tik = vec![0u8; 0x2C0];
        tik[0..4].copy_from_slice(&0x0001_0004u32.to_le_bytes());
        let expected_enc_tk = [0xABu8; 16];
        let expected_rid = [0xCDu8; 16];
        tik[0x140 + 0x40..0x140 + 0x50].copy_from_slice(&expected_enc_tk);
        tik[0x140 + 0x140] = 2; // format_version
        tik[0x140 + 0x141] = 0; // common
        tik[0x140 + 0x145] = 3; // master_key_rev -> master_key_02
        tik[0x140 + 0x160..0x140 + 0x170].copy_from_slice(&expected_rid);
        let parsed = parse_ticket_raw(&tik).unwrap();
        assert_eq!(parsed.body_offset, 0x140);
        assert_eq!(parsed.format_version, 2);
        assert_eq!(parsed.title_key_type, 0);
        assert_eq!(parsed.master_key_rev, 3);
        assert_eq!(parsed.rights_id, expected_rid);
        assert_eq!(parsed.encrypted_title_key, expected_enc_tk);
    }

    #[test]
    fn synthetic_nsp_nca3_extract_romfs_img() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_archive_test_{}_{}",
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
        let tid = 0x0100_1234_5678_0000u64;

        let keys_txt = format!(
            "header_key = {}\nkey_area_key_application_00 = {}\n",
            header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
        );
        let keys_path = dir.join("prod.keys");
        fs::write(&keys_path, keys_txt).unwrap();

        let exefs = build_pfs0(&[("main", b"NSO0_SYNTHETIC_PAYLOAD"), ("main.npdm", b"META")]);
        let romfs = build_switch_romfs(&[
            ("hello.txt", b"Hello Switch Native!"),
            ("shader.bin", &[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC]),
        ]);
        let prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );

        let mut nacp = vec![0u8; 0x4000];
        nacp[0..14].copy_from_slice(b"Synthetic Game");
        nacp[0x3060..0x3065].copy_from_slice(b"1.2.3");
        let ctrl_romfs = build_switch_romfs(&[
            ("control.nacp", &nacp),
            ("icon_AmericanEnglish.dat", b"\xFF\xD8\xFF\xE0FAKEJPG"),
        ]);
        let ctrl_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            2,
            tid,
            None,
            Some(&ctrl_romfs),
        );

        let nsp = build_pfs0(&[("prog.nca", &prog_nca), ("ctrl.nca", &ctrl_nca)]);
        let nsp_path = dir.join("game.nsp");
        fs::write(&nsp_path, &nsp).unwrap();

        // Extract standard DMROMFS1 romfs.img
        let work1 = dir.join("w1");
        let romfs1 = dir.join("romfs1.img");
        let ext1 = extract_archive_to_cartridge(&nsp_path, None, &keys_path, &work1, &romfs1)
            .unwrap();
        assert_eq!(ext1.title_id, "0100123456780000");
        assert_eq!(ext1.name, "Synthetic Game");
        assert_eq!(ext1.version, "1.2.3");
        assert_eq!(ext1.storage_mode_used, "romfs_img");
        assert!(ext1.icon_jpg.is_some());
        let img1 = RomfsImage::open(&romfs1).unwrap();
        assert_eq!(img1.version, 1);
        assert_eq!(img1.read_entry_by_name("hello.txt").unwrap(), b"Hello Switch Native!");
        assert_eq!(
            img1.read_entry_by_name("shader.bin").unwrap(),
            vec![0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC]
        );

        let _ = fs::remove_dir_all(&dir);
    }

    fn build_plain_dnca(
        content_type: u8,
        title_id: u64,
        exefs_pfs0: Option<&[u8]>,
        romfs_data: Option<&[u8]>,
    ) -> Vec<u8> {
        let mut hdr = vec![0u8; 0xC00];
        hdr[0x200..0x204].copy_from_slice(b"DNCA");
        hdr[0x205] = content_type;
        hdr[0x210..0x218].copy_from_slice(&title_id.to_le_bytes());

        let mut body = Vec::new();
        let mut cur_off = 0xC00u64;
        let mut add_sec = |idx: usize, fs_type: u8, hash_type: u8, payload: &[u8]| {
            let start = cur_off;
            let padded_len = (payload.len() as u64 + 0x1FF) & !0x1FF;
            let end = start + padded_len.max(0x200);
            let se = 0x240 + idx * 16;
            hdr[se..se + 4].copy_from_slice(&((start / 0x200) as u32).to_le_bytes());
            hdr[se + 4..se + 8].copy_from_slice(&((end / 0x200) as u32).to_le_bytes());

            let fs = &mut hdr[0x400 + idx * 0x200..0x400 + (idx + 1) * 0x200];
            fs[0..2].copy_from_slice(&2u16.to_le_bytes());
            fs[2] = fs_type;
            fs[3] = hash_type;
            fs[4] = 1; // None (plain)
            if hash_type == 2 {
                fs[0x40..0x48].copy_from_slice(&0u64.to_le_bytes());
                fs[0x48..0x50].copy_from_slice(&(payload.len() as u64).to_le_bytes());
            } else {
                fs[0x08..0x0C].copy_from_slice(b"IVFC");
                fs[0x14..0x18].copy_from_slice(&2u32.to_le_bytes());
                fs[0x18..0x20].copy_from_slice(&0u64.to_le_bytes());
                fs[0x20..0x28].copy_from_slice(&(payload.len() as u64).to_le_bytes());
            }
            let mut buf = vec![0u8; (end - start) as usize];
            buf[..payload.len()].copy_from_slice(payload);
            body.extend_from_slice(&buf);
            cur_off = end;
        };
        if let Some(ex) = exefs_pfs0 {
            add_sec(0, 1, 2, ex);
        }
        if let Some(rf) = romfs_data {
            add_sec(1, 0, 3, rf);
        }
        hdr[0x208..0x210].copy_from_slice(&cur_off.to_le_bytes());
        hdr.extend_from_slice(&body);
        hdr
    }

    #[test]
    fn plain_dnca_snapshot_and_dlc_extract_without_keys() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_dnca_test_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        let tid = 0x0100_4444_5555_0000u64;
        let exefs = build_pfs0(&[("main", b"NSO0_PLAIN_DNCA"), ("main.npdm", b"META")]);
        let romfs = build_switch_romfs(&[("plain.txt", b"DECRYPTED_DNCA_ROMFS")]);
        let prog = build_plain_dnca(0, tid, Some(&exefs), Some(&romfs));
        let mut nacp = vec![0u8; 0x4000];
        nacp[0..10].copy_from_slice(b"Plain DNCA");
        nacp[0x3060..0x3065].copy_from_slice(b"3.0.0");
        let ctrl_romfs = build_switch_romfs(&[("control.nacp", &nacp)]);
        let ctrl = build_plain_dnca(2, tid, None, Some(&ctrl_romfs));

        let ncas: Vec<(String, Arc<dyn ReadAt>)> = vec![
            ("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.nca".to_string(), Arc::new(VecStorage(prog))),
            ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.nca".to_string(), Arc::new(VecStorage(ctrl))),
        ];
        let out_romfs = dir.join("romfs.img");
        let ext = extract_plain_dnca_snapshot(&ncas, Some(tid), &dir, &out_romfs).unwrap();
        assert_eq!(ext.title_id, "0100444455550000");
        assert_eq!(ext.name, "Plain DNCA");
        assert_eq!(ext.version, "3.0.0");
        assert_eq!(ext.modules, vec!["main"]);
        let img = RomfsImage::open(&out_romfs).unwrap();
        assert_eq!(img.read_entry_by_name("plain.txt").unwrap(), b"DECRYPTED_DNCA_ROMFS");

        let dlc_tid = tid + 0x1002;
        let dlc_romfs = build_switch_romfs(&[("addon.dat", b"DLC2_BYTES")]);
        let dlc_nca = build_plain_dnca(5, dlc_tid, None, Some(&dlc_romfs));
        let dlc_ncas: Vec<(String, Arc<dyn ReadAt>)> = vec![(
            "cccccccccccccccccccccccccccccccc.nca".to_string(),
            Arc::new(VecStorage(dlc_nca)),
        )];
        let out_dlc = dir.join("2.img");
        let got_tid = extract_plain_dnca_dlc(&dlc_ncas, &out_dlc).unwrap();
        assert_eq!(got_tid, Some(dlc_tid));
        let dimg = RomfsImage::open(&out_dlc).unwrap();
        assert_eq!(dimg.read_entry_by_name("addon.dat").unwrap(), b"DLC2_BYTES");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn malformed_xci_and_bktr_do_not_panic() {
        // XCI with HEAD at 0x1100 and root_hfs0_off = u64::MAX (must return Err, not overflow)
        let mut xci = vec![0u8; 0x1200];
        xci[0x1100..0x1104].copy_from_slice(b"HEAD");
        xci[0x1130..0x1138].copy_from_slice(&u64::MAX.to_le_bytes());
        assert!(XciReader::open(Arc::new(VecStorage(xci))).is_err());

        // BKTR reloc with absurd num_buckets (must fail bounds check)
        let mut bktr = vec![0u8; BKTR_NODE_SIZE * 2];
        bktr[4..8].copy_from_slice(&100u32.to_le_bytes());
        let info = BktrHeaderInfo {
            table_offset: 0,
            table_size: (BKTR_NODE_SIZE * 2) as u64,
            entry_count: 1,
        };
        assert!(parse_bktr_reloc(&VecStorage(bktr), &info).is_err());

        // RomFS header with absurd dir_meta_sz (must fail cap check, not OOM)
        let mut rfs = vec![0u8; 0x50];
        rfs[0x20..0x28].copy_from_slice(&(1u64 << 40).to_le_bytes());
        assert!(enumerate_switch_romfs(&VecStorage(rfs)).is_err());

        // ReadAt::read_vec cap check
        assert!(VecStorage(vec![0u8; 16]).read_vec(0, MAX_READ_VEC_BYTES + 1).is_err());
    }

    #[test]
    fn parse_control_nacp_deflate_compressed_title() {
        use flate2::write::DeflateEncoder;
        use flate2::Compression;

        let mut raw_titles = vec![0u8; 0x6000]; // 32 languages x 0x300
        let want_title = "The Legend of Zelda: Breath of the Wild \u{2013} Nintendo Switch 2 Edition";
        let want_pub = "Nintendo";
        raw_titles[..want_title.len()].copy_from_slice(want_title.as_bytes());
        raw_titles[0x200..0x200 + want_pub.len()].copy_from_slice(want_pub.as_bytes());

        let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
        enc.write_all(&raw_titles).unwrap();
        let compressed = enc.finish().unwrap();
        assert!(compressed.len() + 2 <= 0x3000);

        let mut nacp = vec![0u8; 0x4000];
        nacp[0..2].copy_from_slice(&(compressed.len() as u16).to_le_bytes());
        nacp[2..2 + compressed.len()].copy_from_slice(&compressed);
        nacp[0x3060..0x3065].copy_from_slice(b"1.9.0");

        let parsed = parse_control_nacp(&nacp);
        assert_eq!(parsed.title, want_title);
        assert_eq!(parsed.publisher, want_pub);
        assert_eq!(parsed.version, "1.9.0");
    }

    #[test]
    fn parse_control_nacp_rejects_binary_garbage() {
        let mut nacp = vec![0u8; 0x4000];
        // Non-deflate binary garbage containing control bytes and invalid UTF-8
        nacp[0..12].copy_from_slice(&[0x5A, 0x01, 0xFF, 0xFE, 0x41, 0x4B, 0x18, 0x99, 0x0C, 0x1B, 0x80, 0x00]);
        nacp[0x3060..0x3065].copy_from_slice(b"1.9.0");

        let parsed = parse_control_nacp(&nacp);
        assert!(parsed.title.is_empty(), "expected empty title on garbage bytes, got {:?}", parsed.title);
        assert!(parsed.publisher.is_empty());
        assert_eq!(parsed.version, "1.9.0");
    }

    #[test]
    fn ticket_zero_0x145_unwraps_with_nca_header_key_generation() {
        let header_key = [0x61u8; 32];
        let titlekek_00 = [0x11u8; 16]; // wrong key if ticket +0x145 == 0 were trusted blindly
        let titlekek_0d = [0x2Du8; 16]; // generation 0x0e -> master_idx 0x0d
        let ctr_key = [0x88u8; 16];
        let tid = 0x0100_62B0_1525_C000u64;
        let mut rights_id = [0u8; 16];
        rights_id[0..8].copy_from_slice(&tid.to_be_bytes());
        rights_id[15] = 0x0e;

        let keys_txt = format!(
            "header_key = {}\ntitlekek_00 = {}\ntitlekek_0d = {}\n",
            header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            titlekek_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            titlekek_0d.iter().map(|b| format!("{b:02x}")).collect::<String>(),
        );

        let mut enc_tk = ctr_key;
        ffi::aes128_ecb_encrypt(&titlekek_0d, &mut enc_tk).unwrap();

        // Ticket v2 matching Persona 4 Golden Base NSP: +0x145 == 0x00, +0x146 == 0x0e, rights_id[15] == 0x0e
        let mut tik = vec![0u8; 0x2C0];
        tik[0..4].copy_from_slice(&0x0001_0004u32.to_le_bytes());
        tik[0x140 + 0x40..0x140 + 0x50].copy_from_slice(&enc_tk);
        tik[0x140 + 0x140] = 2; // format_version
        tik[0x140 + 0x141] = 0; // common
        tik[0x140 + 0x145] = 0x00;
        tik[0x140 + 0x146] = 0x0e;
        tik[0x140 + 0x160..0x140 + 0x170].copy_from_slice(&rights_id);

        let parsed = parse_ticket_raw(&tik).unwrap();
        assert_eq!(parsed.master_key_rev, 0x0e);

        // Build a titlekey-encrypted NCA3 with key_generation = 0x0e (master_idx = 0x0d)
        let exefs = build_pfs0(&[("main", b"NSO0_P4G_EXEFS_OK")]);
        let start = 0xC00u64;
        let padded_len = ((exefs.len() as u64 + 0x1FF) & !0x1FF).max(0x200);
        let end = start + padded_len;
        let mut hdr = vec![0u8; 0xC00];
        hdr[0x200..0x204].copy_from_slice(b"NCA3");
        hdr[0x205] = 0; // Program
        hdr[0x206] = 2; // legacy crypto_type
        hdr[0x207] = 0; // application
        hdr[0x208..0x210].copy_from_slice(&end.to_le_bytes());
        hdr[0x210..0x218].copy_from_slice(&tid.to_le_bytes());
        hdr[0x220] = 0x0e; // key_gen_new -> master_idx 0x0d
        hdr[0x230..0x240].copy_from_slice(&rights_id);
        hdr[0x240..0x244].copy_from_slice(&((start / 0x200) as u32).to_le_bytes());
        hdr[0x244..0x248].copy_from_slice(&((end / 0x200) as u32).to_le_bytes());
        let fs = &mut hdr[0x400..0x600];
        fs[0..2].copy_from_slice(&2u16.to_le_bytes());
        fs[2] = 1; // PFS0
        fs[3] = 2; // HierarchicalSha256
        fs[4] = 3; // AES-CTR
        fs[0x40..0x48].copy_from_slice(&0u64.to_le_bytes());
        fs[0x48..0x50].copy_from_slice(&(exefs.len() as u64).to_le_bytes());
        let ctr_raw = 0x0000_0001_0000_0002u64;
        fs[0x140..0x148].copy_from_slice(&ctr_raw.to_le_bytes());
        ffi::aes128_xts_nintendo_encrypt(&header_key, 0, &mut hdr).unwrap();
        let mut enc_body = vec![0u8; padded_len as usize];
        enc_body[..exefs.len()].copy_from_slice(&exefs);
        ffi::aes128_ctr_crypt_offset(&ctr_key, &ctr_raw.to_be_bytes(), start, &mut enc_body).unwrap();
        let mut nca_bytes = hdr;
        nca_bytes.extend_from_slice(&enc_body);

        // Case 1: +0x145 == 0x00 (Persona 4 Golden Base ticket layout)
        let mut keys = ProdKeys::parse_str(&keys_txt).unwrap();
        keys.import_ticket(&tik).unwrap();
        let nca = NcaReader::open(Arc::new(VecStorage(nca_bytes.clone())), &keys).unwrap();
        let code_sec = nca.find_code_section().unwrap();
        let pfs = Pfs0Reader::open(nca.open_section_data(code_sec).unwrap()).unwrap();
        assert_eq!(pfs.read_entry(&pfs.entries[0]).unwrap(), b"NSO0_P4G_EXEFS_OK");

        // Case 2: even if +0x145 holds a wrong non-zero generation (0x01), NCA header's 0x0e still wins
        let mut tik_mismatch = tik.clone();
        tik_mismatch[0x140 + 0x145] = 0x01;
        let mut keys2 = ProdKeys::parse_str(&keys_txt).unwrap();
        keys2.import_ticket(&tik_mismatch).unwrap();
        let nca2 = NcaReader::open(Arc::new(VecStorage(nca_bytes)), &keys2).unwrap();
        let code_sec2 = nca2.find_code_section().unwrap();
        let pfs2 = Pfs0Reader::open(nca2.open_section_data(code_sec2).unwrap()).unwrap();
        assert_eq!(pfs2.read_entry(&pfs2.entries[0]).unwrap(), b"NSO0_P4G_EXEFS_OK");
    }
}
