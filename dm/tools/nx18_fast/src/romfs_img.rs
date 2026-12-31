use anyhow::{bail, Context, Result};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::fs::File;
use std::io::Write;
use crate::io_at::FileReadAt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

pub const HEAD_SIZE: usize = 32; // <8sQQQ
pub const HEAD2_SIZE: usize = 48; // <8sQQQQQ
pub const HEAD_NX_SIZE: usize = 512; // DMROMFSN locked 512-byte NX Virtual Cartridge header
pub const NX_BLK_SIZE: usize = 24; // dm_nx_blk (<QIIBBHI)
pub const NX_CHECK_SLICE: usize = 16384; // 16 KiB CRC-32C slice
pub const NX_FLAG_VERIFY_CRC: u32 = 1;
pub const ENT_SIZE: usize = 24; // <QQIHBB
pub const MAGIC1: &[u8; 8] = b"DMROMFS1";
pub const MAGIC2: &[u8; 8] = b"DMROMFS2";
pub const MAGIC_NX: &[u8; 8] = b"DMROMFSN";

/// Castagnoli CRC-32C (reflected polynomial 0x82F63B78), software slicing-by-8 fallback.
#[allow(dead_code)]
fn crc32c_sw(data: &[u8]) -> u32 {
    static TABLES: OnceLock<[[u32; 256]; 8]> = OnceLock::new();
    let t = TABLES.get_or_init(|| {
        let mut tbl = [[0u32; 256]; 8];
        for i in 0..256usize {
            let mut c = i as u32;
            for _ in 0..8 {
                c = if (c & 1) != 0 {
                    (c >> 1) ^ 0x82F6_3B78
                } else {
                    c >> 1
                };
            }
            tbl[0][i] = c;
        }
        for s in 1..8 {
            for i in 0..256 {
                let prev = tbl[s - 1][i];
                tbl[s][i] = (prev >> 8) ^ tbl[0][(prev & 0xFF) as usize];
            }
        }
        tbl
    });

    let mut crc = 0xFFFF_FFFFu32;
    let mut chunks = data.chunks_exact(8);
    for ch in chunks.by_ref() {
        let lo = u32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]]) ^ crc;
        let hi = u32::from_le_bytes([ch[4], ch[5], ch[6], ch[7]]);
        crc = t[7][(lo & 0xFF) as usize]
            ^ t[6][((lo >> 8) & 0xFF) as usize]
            ^ t[5][((lo >> 16) & 0xFF) as usize]
            ^ t[4][((lo >> 24) & 0xFF) as usize]
            ^ t[3][(hi & 0xFF) as usize]
            ^ t[2][((hi >> 8) & 0xFF) as usize]
            ^ t[1][((hi >> 16) & 0xFF) as usize]
            ^ t[0][((hi >> 24) & 0xFF) as usize];
    }
    for &b in chunks.remainder() {
        crc = (crc >> 8) ^ t[0][((crc ^ b as u32) & 0xFF) as usize];
    }
    crc ^ 0xFFFF_FFFF
}

#[cfg(target_arch = "aarch64")]
#[inline]
#[target_feature(enable = "crc")]
unsafe fn crc32c_hw_arm64(data: &[u8]) -> u32 {
    use core::arch::aarch64::{__crc32cb, __crc32cd, __crc32ch, __crc32cw};
    let mut crc = 0xFFFF_FFFFu32;
    let mut p = data;
    while p.len() >= 8 {
        let v = u64::from_le_bytes([p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7]]);
        crc = __crc32cd(crc, v);
        p = &p[8..];
    }
    if p.len() >= 4 {
        let v = u32::from_le_bytes([p[0], p[1], p[2], p[3]]);
        crc = __crc32cw(crc, v);
        p = &p[4..];
    }
    if p.len() >= 2 {
        let v = u16::from_le_bytes([p[0], p[1]]);
        crc = __crc32ch(crc, v);
        p = &p[2..];
    }
    if !p.is_empty() {
        crc = __crc32cb(crc, p[0]);
    }
    crc ^ 0xFFFF_FFFF
}

/// Castagnoli CRC-32C (reflected polynomial 0x82F63B78), hardware-accelerated on AArch64.
pub fn crc32c(data: &[u8]) -> u32 {
    #[cfg(all(target_arch = "aarch64", target_vendor = "apple"))]
    {
        // All Apple Silicon (M-series, A11+) ARM64 CPUs support ARMv8 CRC32 instructions.
        unsafe { crc32c_hw_arm64(data) }
    }
    #[cfg(not(all(target_arch = "aarch64", target_vendor = "apple")))]
    {
        #[cfg(target_arch = "aarch64")]
        {
            if std::arch::is_aarch64_feature_detected!("crc") {
                return unsafe { crc32c_hw_arm64(data) };
            }
        }
        crc32c_sw(data)
    }
}

#[allow(dead_code)]
pub const IMG_ENT_DAMAGED: u8 = 0x01;
pub const IMG_ENT_ZSTD: u8 = 0x10;
pub const IMG_ENT_ZSTD_DICT: u8 = 0x20;
pub const IMG_ENT_ZSTD_BLK: u8 = 0x40;
pub const IMG_ENT_LZ4_BLK: u8 = 0x50;
#[allow(dead_code)]
pub const IMG_ENT_PLAIN_HEAD: u8 = 0x80;
pub const IMG_ENT_COMP_MASK: u8 = IMG_ENT_ZSTD | IMG_ENT_ZSTD_DICT | IMG_ENT_ZSTD_BLK;
pub const IMG_ZBLK_RAW_BIT: u64 = 1u64 << 63;
pub const ZDICT_MAX: usize = 4 << 20;
pub const ALIGN: usize = 16;
const MAX_ROMFS_READ_BYTES: u64 = 512 << 20;
const MAX_INDEX_BYTES: u64 = 256 << 20;
const MAX_NX_TABLE_BYTES: u64 = 256 << 20;

fn try_zero_vec(len: usize, label: &str) -> Result<Vec<u8>> {
    let mut v = Vec::new();
    v.try_reserve_exact(len)
        .with_context(|| format!("{label}: allocation failed for {len} bytes"))?;
    v.resize(len, 0);
    Ok(v)
}

#[derive(Clone, Debug)]
pub struct ImageEntry {
    pub name: String,
    pub offset: u64,
    pub size: u64,
    pub flags: u8,
    pub kind: u8,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NxBlockEntry {
    pub data_off: u64,
    pub stored_size: u32,
    pub logical_size: u32,
    pub codec: u8,
    pub flags: u8,
    pub r0: u16,
    pub first_check: u32,
}

impl NxBlockEntry {
    pub fn encode(&self) -> [u8; NX_BLK_SIZE] {
        let mut b = [0u8; NX_BLK_SIZE];
        b[0..8].copy_from_slice(&self.data_off.to_le_bytes());
        b[8..12].copy_from_slice(&self.stored_size.to_le_bytes());
        b[12..16].copy_from_slice(&self.logical_size.to_le_bytes());
        b[16] = self.codec;
        b[17] = self.flags;
        b[18..20].copy_from_slice(&self.r0.to_le_bytes());
        b[20..24].copy_from_slice(&self.first_check.to_le_bytes());
        b
    }

    pub fn decode(b: &[u8]) -> Result<Self> {
        if b.len() < NX_BLK_SIZE {
            bail!("dm_nx_blk truncated");
        }
        Ok(Self {
            data_off: u64::from_le_bytes(b[0..8].try_into().unwrap()),
            stored_size: u32::from_le_bytes(b[8..12].try_into().unwrap()),
            logical_size: u32::from_le_bytes(b[12..16].try_into().unwrap()),
            codec: b[16],
            flags: b[17],
            r0: u16::from_le_bytes(b[18..20].try_into().unwrap()),
            first_check: u32::from_le_bytes(b[20..24].try_into().unwrap()),
        })
    }
}

#[derive(Clone, Debug)]
pub struct NxVirtualHeader {
    pub idx_off: u64,
    pub idx_size: u64,
    pub count: u64,
    pub nx_generation: u64,
    pub nx_data_end: u64,
    pub block_count: u32,
    pub ref_count: u32,
    pub check_count: u32,
    pub blocks_off: u64,
    pub refs_off: u64,
    pub checks_off: u64,
    pub snapshot_identity: [u8; 32],
    pub nx_flags: u32,
    pub reserved0: u32,
    pub nx_path: String,
}

impl NxVirtualHeader {
    pub fn encode(&self) -> Result<[u8; HEAD_NX_SIZE]> {
        let pbytes = self.nx_path.as_bytes();
        if pbytes.is_empty() || pbytes.len() > 383 || pbytes.contains(&0) {
            bail!(
                "DMROMFSN nx_path invalid length {} (must be 1..=383 UTF-8 bytes without NUL)",
                pbytes.len()
            );
        }
        if self.idx_off < HEAD_NX_SIZE as u64 || (self.idx_off & 15) != 0 {
            bail!("DMROMFSN idx_off {:#x} must be >= 512 and 16-byte aligned", self.idx_off);
        }
        if self.nx_data_end < 8192 {
            bail!("DMROMFSN nx_data_end {} must be >= 8192", self.nx_data_end);
        }
        if (self.nx_flags & !NX_FLAG_VERIFY_CRC) != 0 || self.reserved0 != 0 {
            bail!("DMROMFSN unsupported flags/reserved0");
        }
        for (label, cnt, off) in [
            ("blocks_off", self.block_count, self.blocks_off),
            ("refs_off", self.ref_count, self.refs_off),
            ("checks_off", self.check_count, self.checks_off),
        ] {
            if cnt == 0 {
                if off != 0 {
                    bail!("DMROMFSN {label} must be 0 when count == 0");
                }
            } else if off < HEAD_NX_SIZE as u64 || (off & 15) != 0 {
                bail!("DMROMFSN {label} {off:#x} must be >= 512 and 16-byte aligned");
            }
        }

        let mut h = [0u8; HEAD_NX_SIZE];
        h[0..8].copy_from_slice(MAGIC_NX);
        h[8..16].copy_from_slice(&self.idx_off.to_le_bytes());
        h[16..24].copy_from_slice(&self.idx_size.to_le_bytes());
        h[24..32].copy_from_slice(&self.count.to_le_bytes());
        h[32..40].copy_from_slice(&self.nx_generation.to_le_bytes());
        h[40..48].copy_from_slice(&self.nx_data_end.to_le_bytes());
        h[48..52].copy_from_slice(&self.block_count.to_le_bytes());
        h[52..56].copy_from_slice(&self.ref_count.to_le_bytes());
        h[56..60].copy_from_slice(&self.check_count.to_le_bytes());
        h[60..64].copy_from_slice(&(pbytes.len() as u32).to_le_bytes());
        h[64..72].copy_from_slice(&self.blocks_off.to_le_bytes());
        h[72..80].copy_from_slice(&self.refs_off.to_le_bytes());
        h[80..88].copy_from_slice(&self.checks_off.to_le_bytes());
        h[88..120].copy_from_slice(&self.snapshot_identity);
        h[120..124].copy_from_slice(&self.nx_flags.to_le_bytes());
        h[124..128].copy_from_slice(&self.reserved0.to_le_bytes());
        h[128..128 + pbytes.len()].copy_from_slice(pbytes);
        Ok(h)
    }

    pub fn decode(h: &[u8; HEAD_NX_SIZE]) -> Result<Self> {
        if &h[0..8] != MAGIC_NX {
            bail!("not a DMROMFSN header");
        }
        let idx_off = u64::from_le_bytes(h[8..16].try_into().unwrap());
        let idx_size = u64::from_le_bytes(h[16..24].try_into().unwrap());
        let count = u64::from_le_bytes(h[24..32].try_into().unwrap());
        let nx_generation = u64::from_le_bytes(h[32..40].try_into().unwrap());
        let nx_data_end = u64::from_le_bytes(h[40..48].try_into().unwrap());
        let block_count = u32::from_le_bytes(h[48..52].try_into().unwrap());
        let ref_count = u32::from_le_bytes(h[52..56].try_into().unwrap());
        let check_count = u32::from_le_bytes(h[56..60].try_into().unwrap());
        let path_len = u32::from_le_bytes(h[60..64].try_into().unwrap()) as usize;
        let blocks_off = u64::from_le_bytes(h[64..72].try_into().unwrap());
        let refs_off = u64::from_le_bytes(h[72..80].try_into().unwrap());
        let checks_off = u64::from_le_bytes(h[80..88].try_into().unwrap());
        let mut snapshot_identity = [0u8; 32];
        snapshot_identity.copy_from_slice(&h[88..120]);
        let nx_flags = u32::from_le_bytes(h[120..124].try_into().unwrap());
        let reserved0 = u32::from_le_bytes(h[124..128].try_into().unwrap());

        if idx_off < HEAD_NX_SIZE as u64 || (idx_off & 15) != 0 {
            bail!("DMROMFSN invalid idx_off {idx_off:#x}");
        }
        if nx_data_end < 8192 {
            bail!("DMROMFSN nx_data_end {nx_data_end} < 8192");
        }
        if path_len == 0 || path_len > 383 {
            bail!("DMROMFSN invalid path_len {path_len}");
        }
        if (nx_flags & !NX_FLAG_VERIFY_CRC) != 0 || reserved0 != 0 {
            bail!("DMROMFSN unsupported nx_flags {nx_flags:#x} or reserved0 {reserved0:#x}");
        }
        for (label, cnt, off) in [
            ("blocks_off", block_count, blocks_off),
            ("refs_off", ref_count, refs_off),
            ("checks_off", check_count, checks_off),
        ] {
            if cnt == 0 {
                if off != 0 {
                    bail!("DMROMFSN {label} must be 0 when count == 0");
                }
            } else if off < HEAD_NX_SIZE as u64 || (off & 15) != 0 {
                bail!("DMROMFSN invalid {label} {off:#x}");
            }
        }
        let path_slice = &h[128..128 + path_len];
        if path_slice.contains(&0) {
            bail!("DMROMFSN nx_path contains embedded NUL");
        }
        if h[128 + path_len..HEAD_NX_SIZE].iter().any(|&b| b != 0) {
            bail!("DMROMFSN nonzero header path padding");
        }
        let nx_path = std::str::from_utf8(path_slice)
            .context("DMROMFSN nx_path is not valid UTF-8")?
            .to_string();

        Ok(Self {
            idx_off,
            idx_size,
            count,
            nx_generation,
            nx_data_end,
            block_count,
            ref_count,
            check_count,
            blocks_off,
            refs_off,
            checks_off,
            snapshot_identity,
            nx_flags,
            reserved0,
            nx_path,
        })
    }
}

static NEXT_NX_INSTANCE_ID: AtomicU64 = AtomicU64::new(1);

const NX_BLOCK_CACHE_CAP: usize = 4;

thread_local! {
    static NX_BLOCK_LRU: RefCell<Vec<((u64, u32), Arc<[u8]>)>> = RefCell::new(Vec::with_capacity(NX_BLOCK_CACHE_CAP));
    #[cfg(has_zstd)]
    static TLS_ZSTD_DCTX: RefCell<Option<crate::ffi::ZstdDCtx>> = const { RefCell::new(None) };
}

struct NxVirtualBacking {
    instance_id: u64,
    nx_file: File,
    seal: Option<crate::nx_format::Nx18Seal>,
    header: NxVirtualHeader,
    blocks: Vec<NxBlockEntry>,
    refs: Vec<u32>,
    checks: Vec<u32>,
}

impl NxVirtualBacking {
    fn decode_block(&self, bid: u32) -> Result<Arc<[u8]>> {
        let key = (self.instance_id, bid);
        if let Some(hit) = NX_BLOCK_LRU.with(|lru| {
            let mut v = lru.borrow_mut();
            if let Some(pos) = v.iter().position(|(k, _)| *k == key) {
                let entry = v.remove(pos);
                let data = Arc::clone(&entry.1);
                v.push(entry);
                Some(data)
            } else {
                None
            }
        }) {
            return Ok(hit);
        }

        let blk = self
            .blocks
            .get(bid as usize)
            .with_context(|| format!("DMROMFSN block id {bid} out of range"))?;
        let stored = blk.stored_size as usize;
        let logical = blk.logical_size as usize;
        if blk
            .data_off
            .checked_add(stored as u64)
            .map_or(true, |end| end > self.header.nx_data_end)
        {
            bail!("DMROMFSN block {bid} out of nx_data_end bounds");
        }
        let mut raw = vec![0u8; stored];
        self.nx_file.read_exact_at(&mut raw, blk.data_off)?;
        if let Some(ref seal) = self.seal {
            seal.apply_at(blk.data_off, &mut raw)?;
        }
        let data = match blk.codec {
            0 => raw,
            1 => {
                #[cfg(has_zstd)]
                {
                    if raw.len() < 6 || &raw[0..4] != b"\x28\xB5\x2F\xFD" {
                        bail!("DMROMFSN block {bid}: invalid zstd magic");
                    }
                    if (raw[4] & 0x20) == 0 {
                        let exp = (raw[5] >> 3) as u32;
                        let mant = (raw[5] & 7) as u64;
                        if 10 + exp >= 63 {
                            bail!("DMROMFSN block {bid}: zstd window too large");
                        }
                        let base = 1u64 << (10 + exp);
                        let win = base + (base >> 3) * mant;
                        if win > (1 << 20) {
                            bail!("DMROMFSN block {bid}: zstd window {win} > 1 MiB");
                        }
                    }
                    let frame_sz = crate::ffi::zstd_find_frame_compressed_size(&raw)?;
                    if frame_sz != stored {
                        bail!("DMROMFSN block {bid}: zstd frame size {frame_sz} != stored {stored}");
                    }
                    let content_sz = crate::ffi::zstd_frame_content_size(&raw)?;
                    if content_sz != logical as u64 {
                        bail!(
                            "DMROMFSN block {bid}: zstd content size {content_sz} != logical {logical}"
                        );
                    }
                    let dec = TLS_ZSTD_DCTX.with(|cell| -> Result<Vec<u8>> {
                        let mut opt = cell.borrow_mut();
                        if opt.is_none() {
                            *opt = Some(crate::ffi::ZstdDCtx::new()?);
                        }
                        opt.as_mut().unwrap().decompress_exact(&raw, logical, None)
                    })?;
                    if dec.len() != logical {
                        bail!("DMROMFSN block {bid}: decoded length {} != {logical}", dec.len());
                    }
                    dec
                }
                #[cfg(not(has_zstd))]
                {
                    bail!("DMROMFSN block {bid}: zstd support not compiled in");
                }
            }
            other => bail!("DMROMFSN block {bid}: unsupported codec {other}"),
        };

        if (self.header.nx_flags & NX_FLAG_VERIFY_CRC) != 0 && !self.checks.is_empty() {
            let mut slice_idx = blk.first_check as usize;
            for chunk in data.chunks(NX_CHECK_SLICE) {
                let expected = *self
                    .checks
                    .get(slice_idx)
                    .with_context(|| format!("DMROMFSN block {bid}: missing CRC check {slice_idx}"))?;
                let got = crc32c(chunk);
                if got != expected {
                    bail!(
                        "DMROMFSN block {bid} slice {slice_idx}: CRC-32C mismatch (got {got:#010x}, expected {expected:#010x})"
                    );
                }
                slice_idx += 1;
            }
        }
        let arc: Arc<[u8]> = Arc::from(data);
        NX_BLOCK_LRU.with(|lru| {
            let mut v = lru.borrow_mut();
            if v.len() >= NX_BLOCK_CACHE_CAP {
                v.remove(0);
            }
            v.push((key, Arc::clone(&arc)));
        });
        Ok(arc)
    }

    fn read_entry_slice(&self, ent: &ImageEntry, rel_off: u64, want: usize) -> Result<Vec<u8>> {
        if want == 0 {
            return Ok(Vec::new());
        }
        let first_ref = (ent.offset & 0xFFFF_FFFF) as usize;
        let log2 = ((ent.offset >> 32) & 0xFF) as u32;
        if !(16..=20).contains(&log2) {
            bail!("DMROMFSN entry {} invalid chunk_size_log2 {log2}", ent.name);
        }
        let chunk_sz = 1u64 << log2;
        let mut out = Vec::new();
        out.try_reserve_exact(want)
            .with_context(|| format!("DMROMFSN entry {} read allocation ({want} B)", ent.name))?;
        let mut cur = rel_off;
        let end = rel_off + want as u64;
        while cur < end {
            let chunk_idx = (cur >> log2) as usize;
            let in_chunk = (cur & (chunk_sz - 1)) as usize;
            let ref_idx = first_ref + chunk_idx;
            let bid = *self
                .refs
                .get(ref_idx)
                .with_context(|| format!("DMROMFSN entry {} ref {ref_idx} out of bounds", ent.name))?;
            let blk_data = self.decode_block(bid)?;
            if in_chunk >= blk_data.len() {
                bail!("DMROMFSN entry {} block {bid} shorter than chunk offset", ent.name);
            }
            let take = ((end - cur) as usize).min(blk_data.len() - in_chunk);
            out.extend_from_slice(&blk_data[in_chunk..in_chunk + take]);
            cur += take as u64;
        }
        Ok(out)
    }
}

#[allow(dead_code)]
pub struct RomfsImage {
    file: File,
    file_len: u64,
    pub version: u8,
    pub dict_bytes: Vec<u8>,
    #[cfg(has_zstd)]
    ddict: Option<crate::ffi::ZstdDDict>,
    nx_virtual: Option<NxVirtualBacking>,
    pub entries: Vec<ImageEntry>,
    pub by_name: HashMap<String, usize>,
}

impl RomfsImage {
    pub fn open(path: &Path) -> Result<Self> {
        let file = File::open(path).with_context(|| format!("open {}", path.display()))?;
        let file_len = file.metadata()?.len();
        if file_len < HEAD_SIZE as u64 {
            bail!("invalid RomFS image header: {}", path.display());
        }
        let mut h1 = [0u8; HEAD_SIZE];
        file.read_exact_at(&mut h1, 0)?;
        let magic = &h1[0..8];
        let idx_off = u64::from_le_bytes(h1[8..16].try_into().unwrap());
        let idx_size = u64::from_le_bytes(h1[16..24].try_into().unwrap());
        let count = u64::from_le_bytes(h1[24..32].try_into().unwrap());

        let (version, hdr_sz, dict_off, dict_size, nx_virtual) = if magic == MAGIC1 {
            (1u8, HEAD_SIZE as u64, 0u64, 0u64, None)
        } else if magic == MAGIC2 {
            if file_len < HEAD2_SIZE as u64 {
                bail!("invalid DMROMFS2 header: {}", path.display());
            }
            let mut h2 = [0u8; 16];
            file.read_exact_at(&mut h2, HEAD_SIZE as u64)?;
            let doff = u64::from_le_bytes(h2[0..8].try_into().unwrap());
            let dsz = u64::from_le_bytes(h2[8..16].try_into().unwrap());
            (2u8, HEAD2_SIZE as u64, doff, dsz, None)
        } else if magic == MAGIC_NX {
            if file_len < HEAD_NX_SIZE as u64 {
                bail!("invalid DMROMFSN header: {}", path.display());
            }
            let mut hn = [0u8; HEAD_NX_SIZE];
            file.read_exact_at(&mut hn, 0)?;
            let nh = NxVirtualHeader::decode(&hn)?;

            let mut cursor = HEAD_NX_SIZE as u64;
            let align16 = |x: u64| (x + 15) & !15;
            let check_pad = |from: u64, to: u64| -> Result<()> {
                if to < from {
                    bail!("DMROMFSN overlapping sections ({from:#x} > {to:#x})");
                }
                if to > from {
                    if to - from > 16 {
                        bail!("DMROMFSN excessive padding ({} bytes) in [{from:#x}..{to:#x})", to - from);
                    }
                    let mut pad = vec![0u8; (to - from) as usize];
                    file.read_exact_at(&mut pad, from)?;
                    if pad.iter().any(|&b| b != 0) {
                        bail!("DMROMFSN nonzero padding in [{from:#x}..{to:#x})");
                    }
                }
                Ok(())
            };

            let mut blocks = Vec::new();
            if nh.block_count > 0 {
                let want_off = align16(cursor);
                if nh.blocks_off != want_off {
                    bail!("DMROMFSN blocks_off {:#x} != expected {want_off:#x}", nh.blocks_off);
                }
                check_pad(cursor, nh.blocks_off)?;
                let bsz = (nh.block_count as u64)
                    .checked_mul(NX_BLK_SIZE as u64)
                    .ok_or_else(|| anyhow::anyhow!("DMROMFSN blocks table size overflow"))?;
                if bsz > MAX_NX_TABLE_BYTES {
                    bail!("DMROMFSN blocks table size {bsz} exceeds limit ({MAX_NX_TABLE_BYTES})");
                }
                if nh.blocks_off.saturating_add(bsz) > nh.idx_off {
                    bail!("DMROMFSN blocks table exceeds idx_off");
                }
                let mut raw_b = try_zero_vec(bsz as usize, "DMROMFSN blocks")?;
                file.read_exact_at(&mut raw_b, nh.blocks_off)?;
                blocks
                    .try_reserve_exact(nh.block_count as usize)
                    .with_context(|| format!("DMROMFSN blocks vec alloc ({})", nh.block_count))?;
                for i in 0..(nh.block_count as usize) {
                    let blk = NxBlockEntry::decode(&raw_b[i * NX_BLK_SIZE..(i + 1) * NX_BLK_SIZE])?;
                    if blk.codec > 1 || blk.flags != 0 || blk.r0 != 0 {
                        bail!("DMROMFSN invalid block {i} header");
                    }
                    if blk.logical_size == 0 || blk.logical_size > (1 << 20) || blk.stored_size == 0 {
                        bail!("DMROMFSN invalid block {i} sizes");
                    }
                    if blk.codec == 0 && blk.stored_size != blk.logical_size {
                        bail!("DMROMFSN raw block {i} stored_size != logical_size");
                    }
                    if blk.data_off < 8192
                        || blk
                            .data_off
                            .checked_add(blk.stored_size as u64)
                            .map_or(true, |e| e > nh.nx_data_end)
                    {
                        bail!("DMROMFSN block {i} data range out of bounds");
                    }
                    if nh.check_count > 0 {
                        let nslices = (blk.logical_size as u64).div_ceil(NX_CHECK_SLICE as u64);
                        if (blk.first_check as u64).saturating_add(nslices) > nh.check_count as u64 {
                            bail!("DMROMFSN block {i} CRC check slice out of bounds");
                        }
                    }
                    blocks.push(blk);
                }
                cursor = nh.blocks_off + bsz;
            }

            let mut refs = Vec::new();
            if nh.ref_count > 0 {
                let want_off = align16(cursor);
                if nh.refs_off != want_off {
                    bail!("DMROMFSN refs_off {:#x} != expected {want_off:#x}", nh.refs_off);
                }
                check_pad(cursor, nh.refs_off)?;
                let rsz = (nh.ref_count as u64)
                    .checked_mul(4)
                    .ok_or_else(|| anyhow::anyhow!("DMROMFSN refs table size overflow"))?;
                if rsz > MAX_NX_TABLE_BYTES {
                    bail!("DMROMFSN refs table size {rsz} exceeds limit ({MAX_NX_TABLE_BYTES})");
                }
                if nh.refs_off.saturating_add(rsz) > nh.idx_off {
                    bail!("DMROMFSN refs table exceeds idx_off");
                }
                let mut raw_r = try_zero_vec(rsz as usize, "DMROMFSN refs")?;
                file.read_exact_at(&mut raw_r, nh.refs_off)?;
                refs.try_reserve_exact(nh.ref_count as usize)
                    .with_context(|| format!("DMROMFSN refs vec alloc ({})", nh.ref_count))?;
                for ch in raw_r.chunks_exact(4) {
                    let bid = u32::from_le_bytes(ch.try_into().unwrap());
                    if bid >= nh.block_count {
                        bail!("DMROMFSN ref {bid} >= block_count {}", nh.block_count);
                    }
                    refs.push(bid);
                }
                cursor = nh.refs_off + rsz;
            }

            let mut checks = Vec::new();
            if nh.check_count > 0 {
                let want_off = align16(cursor);
                if nh.checks_off != want_off {
                    bail!("DMROMFSN checks_off {:#x} != expected {want_off:#x}", nh.checks_off);
                }
                check_pad(cursor, nh.checks_off)?;
                let csz = (nh.check_count as u64)
                    .checked_mul(4)
                    .ok_or_else(|| anyhow::anyhow!("DMROMFSN checks table size overflow"))?;
                if csz > MAX_NX_TABLE_BYTES {
                    bail!("DMROMFSN checks table size {csz} exceeds limit ({MAX_NX_TABLE_BYTES})");
                }
                if nh.checks_off.saturating_add(csz) > nh.idx_off {
                    bail!("DMROMFSN checks table exceeds idx_off");
                }
                let mut raw_c = try_zero_vec(csz as usize, "DMROMFSN checks")?;
                file.read_exact_at(&mut raw_c, nh.checks_off)?;
                checks
                    .try_reserve_exact(nh.check_count as usize)
                    .with_context(|| format!("DMROMFSN checks vec alloc ({})", nh.check_count))?;
                for ch in raw_c.chunks_exact(4) {
                    checks.push(u32::from_le_bytes(ch.try_into().unwrap()));
                }
                cursor = nh.checks_off + csz;
            }

            let want_idx = align16(cursor);
            if nh.idx_off != want_idx {
                bail!("DMROMFSN idx_off {:#x} != expected {want_idx:#x}", nh.idx_off);
            }
            check_pad(cursor, nh.idx_off)?;

            let resolved: PathBuf = {
                let ap = Path::new(&nh.nx_path);
                if ap.is_absolute() {
                    ap.to_path_buf()
                } else {
                    path.parent().unwrap_or_else(|| Path::new(".")).join(ap)
                }
            };
            let nx_file = crate::io_at::open_shared_read(&resolved).with_context(|| {
                format!(
                    "open DMROMFSN backing .nx archive {} (from {})",
                    resolved.display(),
                    path.display()
                )
            })?;
            let alen = nx_file.metadata()?.len();
            if nh.nx_data_end > alen {
                bail!(
                    "DMROMFSN backing .nx archive {} too short ({alen} < {})",
                    resolved.display(),
                    nh.nx_data_end
                );
            }
            let seal = crate::nx_format::read_backing_seal(&nx_file, Some(nh.nx_generation))?;

            (
                4u8,
                HEAD_NX_SIZE as u64,
                0u64,
                0u64,
                Some(NxVirtualBacking {
                    instance_id: NEXT_NX_INSTANCE_ID.fetch_add(1, Ordering::Relaxed),
                    nx_file,
                    seal,
                    header: nh,
                    blocks,
                    refs,
                    checks,
                }),
            )
        } else {
            bail!("invalid RomFS magic in {}", path.display());
        };

        if count == 0
            || count > 0xffff_ffff
            || idx_off < hdr_sz
            || idx_off > file_len
            || idx_size != file_len - idx_off
            || count > idx_size / ENT_SIZE as u64
        {
            bail!("invalid RomFS index bounds in {}", path.display());
        }
        if dict_size > 0 {
            if dict_size > ZDICT_MAX as u64
                || dict_off < hdr_sz
                || dict_off > idx_off
                || dict_size > idx_off - dict_off
            {
                bail!("invalid RomFS dictionary range in {}", path.display());
            }
        } else if dict_off != 0 {
            bail!("non-zero dict_off with zero dict_size in {}", path.display());
        }

        if idx_size > MAX_INDEX_BYTES {
            bail!("RomFS index size {idx_size} exceeds limit ({MAX_INDEX_BYTES}) in {}", path.display());
        }
        let mut dict_bytes = try_zero_vec(dict_size as usize, "RomFS dict")?;
        if dict_size > 0 {
            file.read_exact_at(&mut dict_bytes, dict_off)?;
        }
        #[cfg(has_zstd)]
        let ddict = if !dict_bytes.is_empty() {
            Some(crate::ffi::ZstdDDict::new(&dict_bytes)?)
        } else {
            None
        };

        let mut idx = try_zero_vec(idx_size as usize, "RomFS index")?;
        file.read_exact_at(&mut idx, idx_off)?;
        let pool_off = (count as usize) * ENT_SIZE;
        let pool = &idx[pool_off..];

        let mut entries = Vec::new();
        entries
            .try_reserve_exact(count as usize)
            .with_context(|| format!("RomFS entries vec alloc ({count})"))?;
        let mut by_name = HashMap::new();
        by_name
            .try_reserve(count as usize)
            .with_context(|| format!("RomFS by_name map alloc ({count})"))?;
        for i in 0..(count as usize) {
            let base = i * ENT_SIZE;
            let a = u64::from_le_bytes(idx[base..base + 8].try_into().unwrap());
            let b = u64::from_le_bytes(idx[base + 8..base + 16].try_into().unwrap());
            let name_off = u32::from_le_bytes(idx[base + 16..base + 20].try_into().unwrap()) as usize;
            let name_len = u16::from_le_bytes(idx[base + 20..base + 22].try_into().unwrap()) as usize;
            let kind = idx[base + 22];
            let flags = idx[base + 23];
            let name = if name_len > 0 && name_off + name_len <= pool.len() {
                String::from_utf8_lossy(&pool[name_off..name_off + name_len]).into_owned()
            } else {
                String::new()
            };
            if kind == 1 {
                if let Some(ref nxv) = nx_virtual {
                    if (flags & !(IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD)) != 0 {
                        bail!("DMROMFSN file entry '{name}' has unsupported flags {flags:#x}");
                    }
                    let first_ref = (a & 0xFFFF_FFFF) as u64;
                    let log2 = (a >> 32) & 0xFF;
                    if (a >> 40) != 0 || !(16..=20).contains(&log2) {
                        bail!("DMROMFSN file entry '{name}' invalid a={a:#x}");
                    }
                    let nchunks = if b == 0 {
                        0u64
                    } else {
                        ((b - 1) >> log2) + 1
                    };
                    if first_ref.saturating_add(nchunks) > nxv.refs.len() as u64 {
                        bail!("DMROMFSN file entry '{name}' block refs out of bounds");
                    }
                }
                if !name.is_empty() {
                    by_name.insert(name.clone(), i);
                }
            }
            entries.push(ImageEntry {
                name,
                offset: a,
                size: b,
                flags,
                kind,
            });
        }

        Ok(Self {
            file,
            file_len,
            version,
            dict_bytes,
            #[cfg(has_zstd)]
            ddict,
            nx_virtual,
            entries,
            by_name,
        })
    }

    pub fn file_entries(&self) -> Vec<&ImageEntry> {
        self.entries
            .iter()
            .filter(|e| e.kind == 1 && !e.name.is_empty())
            .collect()
    }

    /// Look up a relative path (e.g. `"Pack/ZsDic.pack.zs"` or `"System/Version.txt"`) inside
    /// a tree-indexed (`entries[0].kind == 0`) or flat RomFS image and return its entry index.
    pub fn find(&self, rel_path: &str) -> Option<usize> {
        let trimmed = rel_path.trim_matches('/');
        if trimmed.is_empty() || self.entries.is_empty() {
            return None;
        }
        if self.entries[0].kind != 0 {
            return self.by_name.get(trimmed).copied();
        }
        let mut cur = 0usize;
        for part in trimmed.split('/').filter(|s| !s.is_empty()) {
            let dir = self.entries.get(cur)?;
            if dir.kind != 0 {
                return None;
            }
            let first = dir.offset as usize;
            let count = dir.size as usize;
            let end = first.checked_add(count)?;
            if end > self.entries.len() {
                return None;
            }
            let slice = &self.entries[first..end];
            let found = slice
                .binary_search_by(|e| e.name.as_str().cmp(part))
                .ok()
                .or_else(|| slice.iter().position(|e| e.name == part))?;
            cur = first + found;
        }
        Some(cur)
    }

    /// Walks the breadth-first directory tree from entry 0 and returns `(rel_path, entry_index)`
    /// for every file entry (e.g. `"Shader/Foo.bfsha.zs"`).
    pub fn file_paths(&self) -> Vec<(String, usize)> {
        let mut out = Vec::new();
        if self.entries.is_empty() {
            return out;
        }
        if self.entries[0].kind != 0 {
            for (i, e) in self.entries.iter().enumerate() {
                if e.kind == 1 && !e.name.is_empty() {
                    out.push((e.name.clone(), i));
                }
            }
            return out;
        }
        let mut visited = vec![false; self.entries.len()];
        visited[0] = true;
        let mut stack: Vec<(usize, String)> = vec![(0, String::new())];
        while let Some((dir_idx, prefix)) = stack.pop() {
            let dir = &self.entries[dir_idx];
            let first = dir.offset as usize;
            let count = dir.size as usize;
            if first.saturating_add(count) > self.entries.len() {
                continue;
            }
            for child_idx in (first..first + count).rev() {
                let child = &self.entries[child_idx];
                let path = if prefix.is_empty() {
                    child.name.clone()
                } else {
                    format!("{prefix}/{}", child.name)
                };
                if child.kind == 0 {
                    if !visited[child_idx] {
                        visited[child_idx] = true;
                        stack.push((child_idx, path));
                    }
                } else if child.kind == 1 {
                    out.push((path, child_idx));
                }
            }
        }
        out
    }

    pub fn read_entry_by_name(&self, name: &str) -> Result<Vec<u8>> {
        let Some(&idx) = self.by_name.get(name) else {
            bail!("entry not found in image: {name}");
        };
        self.read_entry(&self.entries[idx])
    }

    #[allow(dead_code)]
    pub fn read_raw_stored(&self, ent: &ImageEntry) -> Result<Vec<u8>> {
        if self.nx_virtual.is_some() {
            return self.read_entry(ent);
        }
        let comp = ent.flags & IMG_ENT_COMP_MASK;
        if comp == 0 {
            if ent.size > MAX_ROMFS_READ_BYTES
                || ent
                    .offset
                    .checked_add(ent.size)
                    .map_or(true, |end| end > self.file_len)
            {
                bail!("entry {} out of bounds or exceeds read cap ({} B)", ent.name, ent.size);
            }
            let mut buf = try_zero_vec(ent.size as usize, &ent.name)?;
            if !buf.is_empty() {
                self.file.read_exact_at(&mut buf, ent.offset)?;
            }
            return Ok(buf);
        }
        if comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT {
            if ent.offset.checked_add(4).map_or(true, |end| end > self.file_len) {
                bail!("compressed entry {} header out of bounds", ent.name);
            }
            let mut len_buf = [0u8; 4];
            self.file.read_exact_at(&mut len_buf, ent.offset)?;
            let clen = u32::from_le_bytes(len_buf) as u64;
            if clen > MAX_ROMFS_READ_BYTES
                || ent
                    .offset
                    .checked_add(4 + clen)
                    .map_or(true, |end| end > self.file_len)
            {
                bail!("compressed entry {} length out of bounds ({clen} B)", ent.name);
            }
            let mut buf = try_zero_vec((4 + clen) as usize, &ent.name)?;
            buf[..4].copy_from_slice(&len_buf);
            if clen > 0 {
                self.file.read_exact_at(&mut buf[4..], ent.offset + 4)?;
            }
            return Ok(buf);
        }
        bail!("unsupported block-compressed entry {}", ent.name);
    }

    pub fn read_entry_slice(&self, ent: &ImageEntry, rel_off: u64, len: usize) -> Result<Vec<u8>> {
        if rel_off >= ent.size || len == 0 {
            return Ok(Vec::new());
        }
        let want = (len as u64).min(ent.size - rel_off);
        if want > MAX_ROMFS_READ_BYTES {
            bail!("slice read for {} exceeds read cap ({want} B)", ent.name);
        }
        let want = want as usize;
        if let Some(ref nxv) = self.nx_virtual {
            return nxv.read_entry_slice(ent, rel_off, want);
        }
        let comp = ent.flags & IMG_ENT_COMP_MASK;
        if comp == 0 {
            let abs = ent
                .offset
                .checked_add(rel_off)
                .context("RomFS slice offset overflow")?;
            if abs.checked_add(want as u64).map_or(true, |end| end > self.file_len) {
                bail!("RomFS slice out of bounds for {}", ent.name);
            }
            let mut buf = try_zero_vec(want, &ent.name)?;
            self.file.read_exact_at(&mut buf, abs)?;
            return Ok(buf);
        }
        #[cfg(has_zstd)]
        if comp == IMG_ENT_ZSTD && rel_off.saturating_add(want as u64) <= 65536 {
            let need = (rel_off as usize) + want;
            if ent.offset.checked_add(4).map_or(false, |end| end <= self.file_len) {
                let mut len_buf = [0u8; 4];
                if self.file.read_exact_at(&mut len_buf, ent.offset).is_ok() {
                    let clen = u32::from_le_bytes(len_buf) as u64;
                    if clen > 0
                        && clen <= MAX_ROMFS_READ_BYTES
                        && ent
                            .offset
                            .checked_add(4 + clen)
                            .map_or(false, |end| end <= self.file_len)
                    {
                        let read_len = clen.min(256 << 10) as usize;
                        if let Ok(mut cbuf) = try_zero_vec(read_len, &ent.name) {
                            if self.file.read_exact_at(&mut cbuf, ent.offset + 4).is_ok() {
                                if let Ok(pref) = crate::ffi::zstd_decompress_prefix(&cbuf, None, need) {
                                    if pref.len() >= need {
                                        let start = rel_off as usize;
                                        return Ok(pref[start..start + want].to_vec());
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        let full = self.read_entry(ent)?;
        let start = rel_off as usize;
        let end = start.saturating_add(want).min(full.len());
        Ok(full[start..end].to_vec())
    }

    pub fn read_entry(&self, ent: &ImageEntry) -> Result<Vec<u8>> {
        if ent.size > MAX_ROMFS_READ_BYTES {
            bail!("entry {} exceeds in-memory read cap ({} B)", ent.name, ent.size);
        }
        if let Some(ref nxv) = self.nx_virtual {
            if ent.size == 0 {
                return Ok(Vec::new());
            }
            return nxv.read_entry_slice(ent, 0, ent.size as usize);
        }
        let comp = ent.flags & IMG_ENT_COMP_MASK;
        if comp == 0 {
            if ent
                .offset
                .checked_add(ent.size)
                .map_or(true, |end| end > self.file_len)
            {
                bail!("entry {} extends past EOF", ent.name);
            }
            let mut buf = try_zero_vec(ent.size as usize, &ent.name)?;
            if !buf.is_empty() {
                self.file.read_exact_at(&mut buf, ent.offset)?;
            }
            return Ok(buf);
        }
        #[cfg(has_zstd)]
        if comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT {
            if ent.offset.checked_add(4).map_or(true, |end| end > self.file_len) {
                bail!("compressed entry {} header out of bounds", ent.name);
            }
            let mut len_buf = [0u8; 4];
            self.file.read_exact_at(&mut len_buf, ent.offset)?;
            let clen = u32::from_le_bytes(len_buf) as u64;
            if clen > MAX_ROMFS_READ_BYTES
                || ent
                    .offset
                    .checked_add(4 + clen)
                    .map_or(true, |end| end > self.file_len)
            {
                bail!("compressed entry {} length out of bounds ({clen} B)", ent.name);
            }
            let mut cbuf = try_zero_vec(clen as usize, &ent.name)?;
            if clen > 0 {
                self.file.read_exact_at(&mut cbuf, ent.offset + 4)?;
            }
            let dict = if comp == IMG_ENT_ZSTD_DICT {
                self.ddict.as_ref()
            } else {
                None
            };
            return TLS_ZSTD_DCTX.with(|cell| {
                let mut opt = cell.borrow_mut();
                if opt.is_none() {
                    *opt = Some(crate::ffi::ZstdDCtx::new()?);
                }
                opt.as_mut()
                    .unwrap()
                    .decompress_exact(&cbuf, ent.size as usize, dict)
            });
        }
        bail!("unsupported compression flags 0x{:02x} for {}", ent.flags, ent.name)
    }

    /// Encode header + index + pool matching Python `shader_lib.write` and `romfs.py`.
    pub fn encode_index(
        entries: &[(Vec<u8>, u64, u64, u8)],
        data_end: u64,
        use_v2: bool,
        dict_off: u64,
        dict_size: u64,
    ) -> (Vec<u8>, Vec<u8>) {
        let mut idx = Vec::with_capacity((entries.len() + 1) * ENT_SIZE);
        let mut pool = Vec::new();
        // Entry 0: root directory
        idx.extend_from_slice(&1u64.to_le_bytes());
        idx.extend_from_slice(&(entries.len() as u64).to_le_bytes());
        idx.extend_from_slice(&0u32.to_le_bytes());
        idx.extend_from_slice(&0u16.to_le_bytes());
        idx.push(0); // kind = dir
        idx.push(0); // flags = 0

        for (name, off, size, flags) in entries {
            idx.extend_from_slice(&off.to_le_bytes());
            idx.extend_from_slice(&size.to_le_bytes());
            idx.extend_from_slice(&(pool.len() as u32).to_le_bytes());
            idx.extend_from_slice(&(name.len() as u16).to_le_bytes());
            idx.push(1); // kind = file
            idx.push(*flags);
            pool.extend_from_slice(name);
        }
        let idx_len = (idx.len() + pool.len()) as u64;
        let count = (entries.len() + 1) as u64;
        let mut head = Vec::with_capacity(if use_v2 { HEAD2_SIZE } else { HEAD_SIZE });
        if use_v2 {
            head.extend_from_slice(MAGIC2);
            head.extend_from_slice(&data_end.to_le_bytes());
            head.extend_from_slice(&idx_len.to_le_bytes());
            head.extend_from_slice(&count.to_le_bytes());
            head.extend_from_slice(&dict_off.to_le_bytes());
            head.extend_from_slice(&dict_size.to_le_bytes());
        } else {
            head.extend_from_slice(MAGIC1);
            head.extend_from_slice(&data_end.to_le_bytes());
            head.extend_from_slice(&idx_len.to_le_bytes());
            head.extend_from_slice(&count.to_le_bytes());
        }
        idx.extend_from_slice(&pool);
        (head, idx)
    }

    /// Encode a hierarchical breadth-first directory tree index (`img_ent[] + name_pool`)
    /// matching `dm/host/romfs_image.h` validation rules (strict byte-lexicographic sibling order,
    /// contiguous breadth-first child runs).
    /// Input `files`: `(relative_path, data_offset, file_size, flags)` where `relative_path` uses `'/'`.
    /// Returns `(count, index_and_pool_bytes)`.
    pub fn encode_tree_index(files: &[(String, u64, u64, u8)]) -> Result<(u64, Vec<u8>)> {
        #[derive(Default)]
        struct DirNode {
            children: BTreeMap<Vec<u8>, ChildNode>,
        }
        enum ChildNode {
            Dir(DirNode),
            File { offset: u64, size: u64, flags: u8 },
        }

        let mut root = DirNode::default();
        for (rel, offset, size, flags) in files {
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
                if part == "." || part == ".." || part.len() > 0x300 || part.as_bytes().contains(&0) {
                    bail!("invalid RomFS path component '{part}' in '{rel}'");
                }
                let key = part.as_bytes().to_vec();
                if pi + 1 == parts.len() {
                    cur.children.insert(
                        key,
                        ChildNode::File {
                            offset: *offset,
                            size: *size,
                            flags: *flags,
                        },
                    );
                } else {
                    let entry = cur
                        .children
                        .entry(key)
                        .or_insert_with(|| ChildNode::Dir(DirNode::default()));
                    match entry {
                        ChildNode::Dir(d) => cur = d,
                        ChildNode::File { .. } => {
                            bail!("RomFS path conflict: '{part}' is both file and directory in '{rel}'")
                        }
                    }
                }
            }
        }

        // BFS numbering: entry 0 is root.
        let mut flat: Vec<(u64, u64, u32, u16, u8, u8)> = Vec::new();
        let mut pool: Vec<u8> = Vec::new();
        let mut q: VecDeque<(usize, &DirNode)> = VecDeque::new();

        flat.push((1, root.children.len() as u64, 0, 0, 0, 0));
        q.push_back((0, &root));
        let mut next_child: u64 = 1;

        while let Some((dir_idx, dir_node)) = q.pop_front() {
            let child_start = next_child;
            let child_count = dir_node.children.len() as u64;
            flat[dir_idx].0 = child_start;
            flat[dir_idx].1 = child_count;
            next_child += child_count;

            for (name_bytes, child) in &dir_node.children {
                let noff = u32::try_from(pool.len())
                    .context("RomFS index name pool exceeds 4 GiB u32::MAX limit")?;
                let nlen = u16::try_from(name_bytes.len())
                    .context("RomFS index entry name exceeds u16::MAX bytes")?;
                pool.extend_from_slice(name_bytes);
                match child {
                    ChildNode::Dir(sub) => {
                        let my_idx = flat.len();
                        flat.push((0, 0, noff, nlen, 0, 0));
                        q.push_back((my_idx, sub));
                    }
                    ChildNode::File { offset, size, flags } => {
                        flat.push((*offset, *size, noff, nlen, 1, *flags));
                    }
                }
            }
        }

        let count = flat.len() as u64;
        let mut idx = Vec::with_capacity(flat.len() * ENT_SIZE + pool.len());
        for (a, b, noff, nlen, kind, flags) in flat {
            idx.extend_from_slice(&a.to_le_bytes());
            idx.extend_from_slice(&b.to_le_bytes());
            idx.extend_from_slice(&noff.to_le_bytes());
            idx.extend_from_slice(&nlen.to_le_bytes());
            idx.push(kind);
            idx.push(flags);
        }
        idx.extend_from_slice(&pool);
        Ok((count, idx))
    }
}

/// Write a `DMROMFSN` (version = 4) Virtual Cartridge RomFS image referencing blocks inside a backing `.nx` file.
#[allow(clippy::too_many_arguments)]
pub fn write_nx_virtual_romfs_image(
    out_path: &Path,
    nx_path_str: &str,
    nx_generation: u64,
    nx_data_end: u64,
    snapshot_identity: [u8; 32],
    verify_crc: bool,
    blocks: &[NxBlockEntry],
    refs: &[u32],
    checks: &[u32],
    files: &[(String, u64, u64, u8)],
) -> Result<()> {
    if let Some(p) = out_path.parent() {
        std::fs::create_dir_all(p)?;
    }
    let (count, idx_bytes) = RomfsImage::encode_tree_index(files)?;
    let align16 = |x: u64| (x + 15) & !15;
    let mut cursor = HEAD_NX_SIZE as u64;

    let blocks_off = if blocks.is_empty() {
        0u64
    } else {
        cursor = align16(cursor);
        let o = cursor;
        cursor += (blocks.len() as u64) * (NX_BLK_SIZE as u64);
        o
    };
    let refs_off = if refs.is_empty() {
        0u64
    } else {
        cursor = align16(cursor);
        let o = cursor;
        cursor += (refs.len() as u64) * 4;
        o
    };
    let checks_off = if checks.is_empty() {
        0u64
    } else {
        cursor = align16(cursor);
        let o = cursor;
        cursor += (checks.len() as u64) * 4;
        o
    };
    let idx_off = align16(cursor);

    let header = NxVirtualHeader {
        idx_off,
        idx_size: idx_bytes.len() as u64,
        count,
        nx_generation,
        nx_data_end: nx_data_end.max(8192),
        block_count: u32::try_from(blocks.len()).context("DMROMFSN block_count overflow")?,
        ref_count: u32::try_from(refs.len()).context("DMROMFSN ref_count overflow")?,
        check_count: u32::try_from(checks.len()).context("DMROMFSN check_count overflow")?,
        blocks_off,
        refs_off,
        checks_off,
        snapshot_identity,
        nx_flags: if verify_crc { NX_FLAG_VERIFY_CRC } else { 0 },
        reserved0: 0,
        nx_path: nx_path_str.to_string(),
    };
    let hdr_bytes = header.encode()?;

    let tmp_path = out_path.with_file_name(format!(
        ".{}.{}.tmp",
        out_path.file_name().and_then(|s| s.to_str()).unwrap_or("romfs"),
        std::process::id()
    ));
    let write_res: Result<()> = (|| {
        let mut f = File::create(&tmp_path)
            .with_context(|| format!("create DMROMFSN temp image {}", tmp_path.display()))?;
        f.write_all(&hdr_bytes)?;
        let mut pos = HEAD_NX_SIZE as u64;
        let zeros = [0u8; 16];
        let write_pad = |f: &mut File, pos: &mut u64, target: u64| -> Result<()> {
            if target > *pos {
                let mut rem = (target - *pos) as usize;
                while rem > 0 {
                    let n = rem.min(zeros.len());
                    f.write_all(&zeros[..n])?;
                    rem -= n;
                }
                *pos = target;
            }
            Ok(())
        };

        if !blocks.is_empty() {
            write_pad(&mut f, &mut pos, blocks_off)?;
            let mut buf = Vec::with_capacity(blocks.len() * NX_BLK_SIZE);
            for b in blocks {
                buf.extend_from_slice(&b.encode());
            }
            f.write_all(&buf)?;
            pos += buf.len() as u64;
        }
        if !refs.is_empty() {
            write_pad(&mut f, &mut pos, refs_off)?;
            let mut buf = Vec::with_capacity(refs.len() * 4);
            for &r in refs {
                buf.extend_from_slice(&r.to_le_bytes());
            }
            f.write_all(&buf)?;
            pos += buf.len() as u64;
        }
        if !checks.is_empty() {
            write_pad(&mut f, &mut pos, checks_off)?;
            let mut buf = Vec::with_capacity(checks.len() * 4);
            for &c in checks {
                buf.extend_from_slice(&c.to_le_bytes());
            }
            f.write_all(&buf)?;
            pos += buf.len() as u64;
        }
        write_pad(&mut f, &mut pos, idx_off)?;
        f.write_all(&idx_bytes)?;
        f.flush()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    if let Err(err) = std::fs::rename(&tmp_path, out_path) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err).with_context(|| {
            format!(
                "rename DMROMFSN image {} -> {}",
                tmp_path.display(),
                out_path.display()
            )
        });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crc32c_hw_matches_sw_across_lengths_and_alignments() {
        // RFC 3720 standard Castagnoli test vector
        assert_eq!(crc32c(b"123456789"), 0xE306_9283);
        assert_eq!(crc32c_sw(b"123456789"), 0xE306_9283);

        let mut buf = vec![0u8; 65545];
        let mut x = 0x1234_5678_9ABC_DEF0u64;
        for b in &mut buf {
            x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            *b = (x >> 33) as u8;
        }

        let mut lengths: Vec<usize> = (0..=257).collect();
        lengths.extend([4096, 16384, 65537]);
        for len in lengths {
            for align_off in 0..8usize {
                let slice = &buf[align_off..align_off + len];
                assert_eq!(
                    crc32c(slice),
                    crc32c_sw(slice),
                    "CRC-32C mismatch for len={len} align_off={align_off}"
                );
            }
        }
    }
}
