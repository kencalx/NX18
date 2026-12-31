//! Clean-room ARM64 NSO0 / NRO0 loader and Apple-kernel rewriter (pure Rust, zero Capstone).
//! Emits exact binary/TSV/DMG1 outputs compatible with `dm/host/loader.c` and `cartridge_macho.rs`.

use crate::ffi;
use anyhow::{anyhow, bail, Context, Result};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;

const PAGE: u32 = 0x1000;
const SIZE_MAX: u32 = 0x7FFF_FFFF;
const LZ4_MAX_RATIO: u64 = 255;
const ZSTD_SMALL_CAP: u64 = 16 << 20;
const DATA_MIN: u32 = 0x1000;
const NSO_ZSTD: u32 = 1 << 7;
const NRO_COMPRESSED: u32 = 1 << 1;

const KEY_K18: u32 = 0;
const KEY_KTLS: u32 = 1;
const KEY_KTLR: u32 = 2;
const KEY_KGATE: u32 = 3;

const GATE_KIND_SVC: u32 = 0;
const GATE_KIND_OBS: u32 = 3;

const NOP: u32 = 0xD503_201F;

// ---------- AArch64 Instruction Encoders (exact match to dm/tools/nso_asm.py) ----------

#[inline]
fn enc_b(frm: i64, to: i64) -> Result<u32> {
    let off = to - frm;
    if !(-(1i64 << 27)..(1i64 << 27)).contains(&off) || (off & 3) != 0 {
        bail!("B branch out of ±128 MiB reach: {frm:#x} -> {to:#x} (delta={off:#x})");
    }
    Ok(0x1400_0000 | (((off >> 2) as u32) & 0x03FF_FFFF))
}

#[inline]
fn enc_stp(t: u32, t2: u32, n: u32, off: i32) -> u32 {
    0xA900_0000 | ((((off / 8) as u32) & 0x7F) << 15) | (t2 << 10) | (n << 5) | t
}

#[inline]
fn enc_ldp(t: u32, t2: u32, n: u32, off: i32) -> u32 {
    0xA940_0000 | ((((off / 8) as u32) & 0x7F) << 15) | (t2 << 10) | (n << 5) | t
}

#[inline]
fn enc_stp_pre(t: u32, t2: u32, n: u32, off: i32) -> u32 {
    0xA980_0000 | ((((off / 8) as u32) & 0x7F) << 15) | (t2 << 10) | (n << 5) | t
}

#[inline]
fn enc_ldp_post(t: u32, t2: u32, n: u32, off: i32) -> u32 {
    0xA8C0_0000 | ((((off / 8) as u32) & 0x7F) << 15) | (t2 << 10) | (n << 5) | t
}

#[inline]
fn enc_stur(t: u32, n: u32, off: i32) -> u32 {
    0xF800_0000 | (((off as u32) & 0x1FF) << 12) | (n << 5) | t
}

#[inline]
fn enc_ldur(t: u32, n: u32, off: i32) -> u32 {
    0xF840_0000 | (((off as u32) & 0x1FF) << 12) | (n << 5) | t
}

#[inline]
fn enc_ldrx(t: u32, n: u32, imm12: u32) -> u32 {
    0xF940_0000 | ((imm12 & 0xFFF) << 10) | (n << 5) | t
}

#[inline]
fn enc_ldrw(t: u32, n: u32, imm12: u32) -> u32 {
    0xB940_0000 | ((imm12 & 0xFFF) << 10) | (n << 5) | t
}

#[inline]
fn enc_ldrsw(t: u32, n: u32, imm12: u32) -> u32 {
    0xB980_0000 | ((imm12 & 0xFFF) << 10) | (n << 5) | t
}

#[inline]
fn enc_strx(t: u32, n: u32, imm12: u32) -> u32 {
    0xF900_0000 | ((imm12 & 0xFFF) << 10) | (n << 5) | t
}

#[inline]
fn enc_movx(d: u32, m: u32) -> u32 {
    0xAA00_03E0 | (m << 16) | d
}

#[inline]
fn enc_mrs_tpidrro(t: u32) -> u32 {
    0xD53B_D060 | t
}

#[inline]
fn enc_adrp(d: u32, pc: i64, target: i64) -> Result<u32> {
    let imm = ((target & !0xFFF) - (pc & !0xFFF)) >> 12;
    if !(-(1i64 << 20)..(1i64 << 20)).contains(&imm) {
        bail!("ADRP out of ±4 GiB reach: pc={pc:#x} target={target:#x}");
    }
    let u = imm as u32;
    Ok(0x9000_0000 | ((u & 3) << 29) | (((u >> 2) & 0x7_FFFF) << 5) | d)
}

#[inline]
fn enc_addi(d: u32, n: u32, imm12: u32, sh: u32) -> u32 {
    0x9100_0000 | ((sh & 1) << 22) | ((imm12 & 0xFFF) << 10) | (n << 5) | d
}

#[inline]
fn enc_subi(d: u32, n: u32, imm12: u32, sh: u32) -> u32 {
    0xD100_0000 | ((sh & 1) << 22) | ((imm12 & 0xFFF) << 10) | (n << 5) | d
}

#[inline]
fn enc_cmpr(n: u32, m: u32) -> u32 {
    0xEB00_001F | (m << 16) | (n << 5)
}

#[inline]
fn enc_beq(frm: i64, to: i64) -> Result<u32> {
    let off = to - frm;
    if !(-(1i64 << 20)..(1i64 << 20)).contains(&off) || (off & 3) != 0 {
        bail!("B.EQ out of ±1 MiB reach: {frm:#x} -> {to:#x} (delta={off:#x})");
    }
    Ok(0x5400_0000 | (((off >> 2) as u32) & 0x7_FFFF) << 5)
}

#[inline]
fn enc_brk(imm16: u32) -> u32 {
    0xD420_0000 | ((imm16 & 0xFFFF) << 5)
}

#[inline]
fn enc_addr(d: u32, n: u32, m: u32) -> u32 {
    0x8B00_0000 | (m << 16) | (n << 5) | d
}

#[inline]
fn enc_br(n: u32) -> u32 {
    0xD61F_0000 | (n << 5)
}

#[inline]
fn enc_blr(n: u32) -> u32 {
    0xD63F_0000 | (n << 5)
}

#[inline]
fn enc_and_align16k(d: u32, n: u32) -> u32 {
    0x9272_C600 | (n << 5) | d
}

#[inline]
fn enc_movz64(d: u32, imm16: u32, hw: u32) -> u32 {
    0xD280_0000 | ((hw & 3) << 21) | ((imm16 & 0xFFFF) << 5) | d
}

#[inline]
fn enc_movk64(d: u32, imm16: u32, hw: u32) -> u32 {
    0xF280_0000 | ((hw & 3) << 21) | ((imm16 & 0xFFFF) << 5) | d
}

// ---------- Bundled Profiles JSON Schema ----------

#[derive(Debug, Clone, Deserialize)]
pub struct BundledProfiles {
    #[serde(default)]
    pub schema: u32,
    #[serde(default)]
    pub default_profile: serde_json::Value,
    #[serde(default)]
    pub games: HashMap<String, BundledGameEntry>,
    #[serde(default)]
    pub sdk_cuts: HashMap<String, Vec<BundledCutRow>>,
}

fn deserialize_u32_or_hex<'de, D>(deserializer: D) -> std::result::Result<u32, D::Error>
where
    D: serde::Deserializer<'de>,
{
    struct U32OrHexVisitor;

    impl<'de> serde::de::Visitor<'de> for U32OrHexVisitor {
        type Value = u32;

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a u32 integer or hex instruction word string (e.g. \"aa0003f4\")")
        }

        fn visit_u64<E: serde::de::Error>(self, v: u64) -> std::result::Result<u32, E> {
            u32::try_from(v).map_err(|_| E::custom(format!("u32 overflow: {v}")))
        }

        fn visit_i64<E: serde::de::Error>(self, v: i64) -> std::result::Result<u32, E> {
            u32::try_from(v).map_err(|_| E::custom(format!("negative or overflowing u32: {v}")))
        }

        fn visit_str<E: serde::de::Error>(self, s: &str) -> std::result::Result<u32, E> {
            let trimmed = s.trim();
            let hex = trimmed
                .strip_prefix("0x")
                .or_else(|| trimmed.strip_prefix("0X"))
                .unwrap_or(trimmed);
            u32::from_str_radix(hex, 16)
                .map_err(|e| E::custom(format!("invalid hex u32 '{s}': {e}")))
        }
    }

    deserializer.deserialize_any(U32OrHexVisitor)
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct BundledGameEntry {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub unsupported: String,
    #[serde(default)]
    pub game_tsv: String,
    #[serde(default)]
    pub profile: serde_json::Value,
    #[serde(default)]
    pub cuts: HashMap<String, Vec<BundledCutRow>>,
    #[serde(default)]
    pub obs: HashMap<String, Vec<BundledObsRow>>,
    #[serde(default)]
    pub capabilities: HashMap<String, Vec<String>>,
}

/// `[offset_int, "orig_hex", "new_hex", "reason", is_alias_bool]`
#[derive(Debug, Clone, Deserialize)]
pub struct BundledCutRow(pub u64, pub String, pub String, pub String, pub bool);

/// `[offset_int, obs_id_int, orig_word_int_or_hex_str, "reason"]`
#[derive(Debug, Clone, Deserialize)]
pub struct BundledObsRow(
    pub u64,
    pub i32,
    #[serde(deserialize_with = "deserialize_u32_or_hex")] pub u32,
    pub String,
);

impl BundledProfiles {
    pub fn load_optional(path: Option<&Path>) -> Result<Option<Self>> {
        let Some(p) = path else { return Ok(None) };
        if !p.is_file() {
            return Ok(None);
        }
        let text = fs::read_to_string(p).with_context(|| format!("read {}", p.display()))?;
        let parsed: Self = serde_json::from_str(&text)
            .with_context(|| format!("parse bundled_profiles.json at {}", p.display()))?;
        Ok(Some(parsed))
    }

    pub fn cuts_for_build(&self, title_id: &str, build_id: &str) -> Vec<BundledCutRow> {
        let mut out = Vec::new();
        if let Some(c) = self.sdk_cuts.get(build_id) {
            out.extend(c.iter().cloned());
        }
        if let Some(g) = self.games.get(&title_id.to_ascii_uppercase()) {
            if let Some(c) = g.cuts.get(build_id) {
                out.extend(c.iter().cloned());
                return out;
            }
        }
        // Check across all game entries for shared build IDs (matches patch_nso.py)
        for g in self.games.values() {
            if let Some(c) = g.cuts.get(build_id) {
                out.extend(c.iter().cloned());
                break;
            }
        }
        out
    }

    pub fn obs_for_build(&self, title_id: &str, build_id: &str) -> Vec<BundledObsRow> {
        if let Some(g) = self.games.get(&title_id.to_ascii_uppercase()) {
            if let Some(o) = g.obs.get(build_id) {
                return o.clone();
            }
        }
        Vec::new()
    }

    pub fn capabilities_for_build(&self, title_id: &str, build_id: &str) -> Vec<String> {
        if let Some(g) = self.games.get(&title_id.to_ascii_uppercase()) {
            if let Some(caps) = g.capabilities.get(build_id) {
                return caps.clone();
            }
        }
        Vec::new()
    }
}

// ---------- NSO0 / NRO0 Loader ----------

pub struct LoadedModule {
    pub image: Vec<u8>,
    pub segments: [(u32, u32); 3], // (mem_off, size) for text, ro, data
    pub bss: u32,
    pub build_id: [u8; 32],
    pub is_nro: bool,
}

impl LoadedModule {
    pub fn text_end(&self) -> u32 {
        self.segments[0].1
    }

    pub fn build_id_hex16(&self) -> String {
        self.build_id[0..16]
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect()
    }
}

/// Validate a ZBIC (Switch FW 22+ zstd-variant) frame header before rejecting or forwarding:
/// checks magic, window size against Horizon's `SIZE_MAX`, dict-id field length, and declared
/// `Frame_Content_Size` against the segment's uncompressed size (matching `dm/tools/nso.py:_zbic_header_check`).
fn zbic_header_check(raw: &[u8], expected_size: u64) -> Result<()> {
    if raw.len() < 5 || &raw[0..4] != b"ZBIC" {
        bail!("ZBIC header is missing or truncated");
    }
    let fhd = raw[4];
    let fcs_flag = (fhd >> 6) & 3;
    let single_seg = (fhd >> 5) & 1;
    let dict_id_flag = (fhd & 3) as usize;
    let mut pos = 5usize;
    if single_seg == 0 {
        if pos >= raw.len() {
            bail!("ZBIC header is truncated");
        }
        let wd = raw[pos];
        pos += 1;
        let exp = 10u32 + ((wd >> 3) as u32);
        if exp >= 63 {
            bail!("ZBIC window exponent {exp} exceeds Horizon limit");
        }
        let win_base = 1u64 << exp;
        let win_size = win_base + (win_base >> 3) * ((wd & 7) as u64);
        if win_size > SIZE_MAX as u64 {
            bail!("ZBIC window {win_size:#x} exceeds Horizon limit");
        }
    }
    pos = pos
        .checked_add([0usize, 1, 2, 4][dict_id_flag])
        .ok_or_else(|| anyhow!("ZBIC header offset overflow"))?;
    let fcs: u64 = match fcs_flag {
        0 => {
            if single_seg == 0 {
                return Ok(());
            }
            if pos + 1 > raw.len() {
                bail!("ZBIC header is truncated");
            }
            raw[pos] as u64
        }
        1 => {
            if pos + 2 > raw.len() {
                bail!("ZBIC header is truncated");
            }
            (u16::from_le_bytes(raw[pos..pos + 2].try_into().unwrap()) as u64) + 256
        }
        2 => {
            if pos + 4 > raw.len() {
                bail!("ZBIC header is truncated");
            }
            u32::from_le_bytes(raw[pos..pos + 4].try_into().unwrap()) as u64
        }
        _ => {
            if pos + 8 > raw.len() {
                bail!("ZBIC header is truncated");
            }
            u64::from_le_bytes(raw[pos..pos + 8].try_into().unwrap())
        }
    };
    if fcs != expected_size {
        bail!("ZBIC frame declares {fcs:#x} bytes, not the {expected_size:#x} of the header: the file is damaged");
    }
    Ok(())
}

pub fn load_nso_or_nro(raw: &[u8], name: &str) -> Result<LoadedModule> {
    if raw.len() >= 4 && &raw[0..4] == b"NSO0" {
        if raw.len() < 0x100 {
            bail!("{name}: NSO0 header truncated ({} bytes)", raw.len());
        }
        let flags = u32::from_le_bytes(raw[0x0C..0x10].try_into().unwrap());
        let mut stored = [(0u32, 0u32, 0u32); 3];
        for i in 0..3 {
            let b = 0x10 + i * 0x10;
            let fo = u32::from_le_bytes(raw[b..b + 4].try_into().unwrap());
            let mo = u32::from_le_bytes(raw[b + 4..b + 8].try_into().unwrap());
            let sz = u32::from_le_bytes(raw[b + 8..b + 12].try_into().unwrap());
            stored[i] = (fo, mo, sz);
        }
        let mut csz = [0u32; 3];
        for i in 0..3 {
            let c = u32::from_le_bytes(raw[0x60 + i * 4..0x64 + i * 4].try_into().unwrap());
            csz[i] = if ((flags >> i) & 1) != 0 { c } else { stored[i].2 };
        }
        let bss = u32::from_le_bytes(raw[0x3C..0x40].try_into().unwrap());
        let mut build_id = [0u8; 32];
        build_id.copy_from_slice(&raw[0x40..0x60]);
        if bss > SIZE_MAX {
            bail!("{name}: bss size {bss:#x} exceeds Horizon limit");
        }
        if stored[0].1 != 0 {
            bail!("{name}: text segment offset {:#x} != 0", stored[0].1);
        }
        for i in 0..3 {
            let (fo, mo, sz) = stored[i];
            let c = csz[i];
            if mo % PAGE != 0 || sz > SIZE_MAX {
                bail!("{name}: segment {i} bad alignment/size (mo={mo:#x}, sz={sz:#x})");
            }
            if c > 0
                && (fo < 0x100
                    || (fo as usize)
                        .checked_add(c as usize)
                        .map_or(true, |e| e > raw.len()))
            {
                bail!("{name}: segment {i} out of file bounds");
            }
            if ((flags >> i) & 1) != 0 {
                if c > sz {
                    bail!("{name}: segment {i} stored compressed in {c:#x} bytes, more than its {sz:#x}");
                }
                if sz > 0 && c == 0 {
                    bail!("{name}: segment {i} claims {sz:#x} bytes from 0 stored: the file is damaged");
                }
                if (flags & NSO_ZSTD) == 0
                    && (sz as u64) > (c as u64).saturating_mul(LZ4_MAX_RATIO)
                {
                    bail!("{name}: segment {i} claims {sz:#x} bytes from {c:#x} stored, more than LZ4 can produce");
                }
            }
            if i > 0 && mo < stored[i - 1].1.saturating_add(stored[i - 1].2) {
                bail!("{name}: segment {i} overlaps previous segment");
            }
        }
        let end = stored[2]
            .1
            .checked_add(stored[2].2)
            .ok_or_else(|| anyhow!("{name}: segment end overflow"))?;
        let has_zstd = (flags & NSO_ZSTD) != 0 && (flags & 7) != 0;
        let max_file_span = (raw.len() as u64).saturating_mul(LZ4_MAX_RATIO);
        if !has_zstd {
            if (end as u64) > max_file_span {
                bail!(
                    "{name}: segments span {end:#x} bytes, more than a file of {:#x} bytes can fill",
                    raw.len()
                );
            }
        } else {
            let seg_sum = (stored[0].2 as u64) + (stored[1].2 as u64) + (stored[2].2 as u64);
            let total_gap = (end as u64).saturating_sub(seg_sum);
            if total_gap > max_file_span {
                bail!(
                    "{name}: segments span {end:#x} bytes with {total_gap:#x} bytes of gaps, more than file of {:#x} bytes can fill",
                    raw.len()
                );
            }
            if (end as u64) > max_file_span.max(ZSTD_SMALL_CAP) {
                bail!(
                    "{name}: segments span {end:#x} bytes, more than a ZBIC file of {:#x} bytes can expand to",
                    raw.len()
                );
            }
        }
        if end > SIZE_MAX {
            bail!("{name}: image span {end:#x} exceeds Horizon limit");
        }
        // Decompress and verify every segment BEFORE allocating the combined image.
        let mut segs: [Vec<u8>; 3] = [Vec::new(), Vec::new(), Vec::new()];
        for i in 0..3 {
            let (fo, _mo, sz) = stored[i];
            let c = csz[i];
            let src = &raw[fo as usize..(fo as usize) + (c as usize)];
            let seg_bytes: Vec<u8> = if ((flags >> i) & 1) != 0 {
                if sz == 0 && c == 0 {
                    Vec::new()
                } else if (flags & NSO_ZSTD) != 0 {
                    zbic_header_check(src, sz as u64)
                        .with_context(|| format!("{name}: segment {i}"))?;
                    bail!(
                        "{name}: segment {i} uses ZBIC (Switch FW 22+ zstd variant); stock zstd cannot decode ZBIC — requires Python zbic package / canonical prep"
                    );
                } else {
                    ffi::lz4_raw_decompress(src, sz as usize)
                        .with_context(|| format!("{name}: LZ4 decompress segment {i}"))?
                }
            } else {
                let mut v = Vec::new();
                v.try_reserve_exact(src.len())
                    .with_context(|| format!("{name}: segment {i} alloc failed ({} B)", src.len()))?;
                v.extend_from_slice(src);
                v
            };
            if seg_bytes.len() != sz as usize {
                bail!(
                    "{name}: segment {i} size mismatch ({} != {})",
                    seg_bytes.len(),
                    sz
                );
            }
            if ((flags >> (3 + i)) & 1) != 0 {
                let digest = Sha256::digest(&seg_bytes);
                let expect = &raw[0xA0 + 0x20 * i..0xC0 + 0x20 * i];
                if digest.as_slice() != expect {
                    bail!("{name}: segment {i} SHA-256 hash mismatch");
                }
            }
            segs[i] = seg_bytes;
        }
        let mut image = Vec::new();
        image
            .try_reserve_exact(end as usize)
            .with_context(|| format!("{name}: image allocation failed ({end:#x} bytes)"))?;
        image.resize(end as usize, 0);
        for i in 0..3 {
            let (_, mo, sz) = stored[i];
            image[mo as usize..(mo as usize) + (sz as usize)].copy_from_slice(&segs[i]);
            segs[i] = Vec::new();
        }
        Ok(LoadedModule {
            image,
            segments: [
                (stored[0].1, stored[0].2),
                (stored[1].1, stored[1].2),
                (stored[2].1, stored[2].2),
            ],
            bss,
            build_id,
            is_nro: false,
        })
    } else if raw.len() >= 0x80 && &raw[0x10..0x14] == b"NRO0" {
        let size = u32::from_le_bytes(raw[0x18..0x1C].try_into().unwrap());
        let nflags = u32::from_le_bytes(raw[0x1C..0x20].try_into().unwrap());
        if (nflags & NRO_COMPRESSED) != 0 {
            bail!("{name}: compressed NRO is unsupported");
        }
        if size < 0x80 || size > SIZE_MAX || (size as usize) > raw.len() {
            bail!("{name}: invalid NRO size {size:#x}");
        }
        let mut segs = [(0u32, 0u32); 3];
        let mut at = 0u32;
        for i in 0..3 {
            let o = u32::from_le_bytes(raw[0x20 + i * 8..0x24 + i * 8].try_into().unwrap());
            let sz = u32::from_le_bytes(raw[0x24 + i * 8..0x28 + i * 8].try_into().unwrap());
            if o != at || sz % PAGE != 0 {
                bail!("{name}: NRO segment {i} layout invalid");
            }
            segs[i] = (o, sz);
            at += sz;
        }
        if at != size {
            bail!("{name}: NRO segments end at {at:#x} != size {size:#x}");
        }
        let bss = u32::from_le_bytes(raw[0x38..0x3C].try_into().unwrap());
        let mut build_id = [0u8; 32];
        build_id.copy_from_slice(&raw[0x40..0x60]);
        Ok(LoadedModule {
            image: raw[..size as usize].to_vec(),
            segments: segs,
            bss,
            build_id,
            is_nro: true,
        })
    } else {
        bail!("{name}: not an NSO0 or NRO0 module");
    }
}

// ---------- MOD0 Dynamic Imports & SDK/API Detection ----------

pub struct ModuleInspection {
    pub imports: HashSet<String>,
    pub has_nvn: bool,
    pub has_vulkan: bool,
    pub has_opengl: bool,
    pub is_ounce_sdk: bool,
}

pub fn inspect_module_image(img: &[u8]) -> ModuleInspection {
    let mut imports = HashSet::new();
    let is_ounce_sdk = img
        .windows(11)
        .any(|w| w == b"spec: Ounce");

    if img.len() >= 12 {
        let mod0 = u32::from_le_bytes(img[4..8].try_into().unwrap()) as usize;
        if mod0 + 24 <= img.len() && &img[mod0..mod0 + 4] == b"MOD0" {
            let dyn_rel = i32::from_le_bytes(img[mod0 + 4..mod0 + 8].try_into().unwrap()) as isize;
            let dyn_off = (mod0 as isize + dyn_rel) as usize;
            if dyn_off < img.len() && (dyn_off & 7) == 0 {
                let mut sym_off = 0usize;
                let mut str_off = 0usize;
                let mut str_sz = 0usize;
                let mut p = dyn_off;
                while p + 16 <= img.len() {
                    let tag = i64::from_le_bytes(img[p..p + 8].try_into().unwrap());
                    let val = u64::from_le_bytes(img[p + 8..p + 16].try_into().unwrap()) as usize;
                    p += 16;
                    if tag == 0 {
                        break;
                    }
                    match tag {
                        5 => str_off = val,  // DT_STRTAB
                        6 => sym_off = val,  // DT_SYMTAB
                        10 => str_sz = val,  // DT_STRSZ
                        _ => {}
                    }
                }
                if sym_off > 0 && str_off > sym_off && str_off < img.len() {
                    let nsym = ((str_off - sym_off) / 24).min(2_000_000);
                    let str_end = if str_sz > 0 && str_off + str_sz <= img.len() {
                        str_off + str_sz
                    } else {
                        img.len()
                    };
                    let strtab = &img[str_off..str_end];
                    for i in 1..nsym {
                        let s = sym_off + i * 24;
                        let st_name = u32::from_le_bytes(img[s..s + 4].try_into().unwrap()) as usize;
                        let st_shndx = u16::from_le_bytes(img[s + 6..s + 8].try_into().unwrap());
                        if st_shndx == 0 && st_name < strtab.len() {
                            let nul = strtab[st_name..]
                                .iter()
                                .position(|&b| b == 0)
                                .unwrap_or(strtab.len() - st_name);
                            if let Ok(sym) = std::str::from_utf8(&strtab[st_name..st_name + nul]) {
                                if !sym.is_empty() {
                                    imports.insert(sym.to_string());
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let has_nvn = imports.iter().any(|s| {
        s == "nvnDeviceInitialize"
            || s == "nvnBootstrapLoader"
            || s.starts_with("nvn")
            || s.starts_with("_ZN3nvn")
    });
    let has_vulkan = imports
        .iter()
        .any(|s| s == "vkCreateInstance" || s == "vkGetInstanceProcAddr");
    let has_opengl = imports
        .iter()
        .any(|s| s == "eglGetDisplay" || s == "eglInitialize" || s == "glDrawArrays");

    ModuleInspection {
        imports,
        has_nvn,
        has_vulkan,
        has_opengl,
        is_ounce_sdk,
    }
}

/// Returns `true` if a decompressed NSO0/NRO0 image exports (defines, `st_shndx != 0`) `target_sym`.
pub fn module_defines_export(img: &[u8], target_sym: &str) -> bool {
    if img.len() < 12 || target_sym.is_empty() {
        return false;
    }
    let mod0 = u32::from_le_bytes(img[4..8].try_into().unwrap()) as usize;
    if mod0 + 24 > img.len() || &img[mod0..mod0 + 4] != b"MOD0" {
        return false;
    }
    let dyn_rel = i32::from_le_bytes(img[mod0 + 4..mod0 + 8].try_into().unwrap()) as isize;
    let dyn_off = match (mod0 as isize).checked_add(dyn_rel) {
        Some(v) if v >= 0 => v as usize,
        _ => return false,
    };
    if dyn_off >= img.len() || (dyn_off & 7) != 0 {
        return false;
    }
    let mut sym_off = 0usize;
    let mut str_off = 0usize;
    let mut str_sz = 0usize;
    let mut p = dyn_off;
    while p + 16 <= img.len() {
        let tag = i64::from_le_bytes(img[p..p + 8].try_into().unwrap());
        let val = u64::from_le_bytes(img[p + 8..p + 16].try_into().unwrap()) as usize;
        p += 16;
        if tag == 0 {
            break;
        }
        match tag {
            5 => str_off = val,
            6 => sym_off = val,
            10 => str_sz = val,
            _ => {}
        }
    }
    if sym_off == 0 || str_off <= sym_off || str_off >= img.len() {
        return false;
    }
    let nsym = ((str_off - sym_off) / 24).min(2_000_000);
    let str_end = if str_sz > 0 && str_off.saturating_add(str_sz) <= img.len() {
        str_off + str_sz
    } else {
        img.len()
    };
    let strtab = &img[str_off..str_end];
    let target_bytes = target_sym.as_bytes();
    for i in 1..nsym {
        let s = sym_off + i * 24;
        if s + 24 > img.len() {
            break;
        }
        let st_shndx = u16::from_le_bytes(img[s + 6..s + 8].try_into().unwrap());
        if st_shndx == 0 {
            continue;
        }
        let st_name = u32::from_le_bytes(img[s..s + 4].try_into().unwrap()) as usize;
        if st_name < strtab.len() {
            let nul = strtab[st_name..]
                .iter()
                .position(|&b| b == 0)
                .unwrap_or(strtab.len() - st_name);
            if &strtab[st_name..st_name + nul] == target_bytes {
                return true;
            }
        }
    }
    false
}

// ---------- Clean-Room AArch64 Bitfield Decoder & Register Substitutor ----------

const BIT_RD: u8 = 1 << 0;  // bits [4:0]
const BIT_RN: u8 = 1 << 1;  // bits [9:5]
const BIT_RT2: u8 = 1 << 2; // bits [14:10]
const BIT_RM: u8 = 1 << 3;  // bits [20:16]

/// Returns a bitmask of which standard 5-bit fields in AArch64 instruction `w`
/// encode general-purpose registers (X/W/SP/ZR).
#[inline]
fn gpr_fields(w: u32) -> u8 {
    let op0 = (w >> 25) & 0xF;

    // 1. Data Processing — Immediate (op0 = 100x)
    if (op0 & 0b1110) == 0b1000 {
        let op1 = (w >> 23) & 7;
        return match op1 {
            0b000 | 0b001 => BIT_RD,                   // ADR / ADRP
            0b010 | 0b011 | 0b100 | 0b110 => BIT_RD | BIT_RN, // ADD/SUB imm, ADDG, Logical imm, Bitfield
            0b101 => BIT_RD,                           // MOVN / MOVZ / MOVK
            0b111 => BIT_RD | BIT_RN | BIT_RM,         // EXTR
            _ => 0,
        };
    }

    // 2. Branches, Exception Generating, System (op0 = 101x)
    if (op0 & 0b1110) == 0b1010 {
        // B / BL
        if (w & 0x7C00_0000) == 0x1400_0000 {
            return 0;
        }
        // B.cond
        if (w & 0xFF00_0010) == 0x5400_0000 {
            return 0;
        }
        // CBZ / CBNZ / TBZ / TBNZ
        if (w & 0x7C00_0000) == 0x3400_0000 {
            return BIT_RD;
        }
        // Exception generation (SVC, HVC, SMC, BRK, HLT)
        if (w & 0xFF00_0000) == 0xD400_0000 {
            return 0;
        }
        // System instructions (0xD5xxxxxx)
        if (w & 0xFFC0_0000) == 0xD500_0000 {
            // Hints, barriers, CLREX, MSR(imm): op0 == 0 && CRn in {2,3,4}
            if (w & 0xFFF8_0000) == 0xD500_0000 {
                return 0;
            }
            // SYS / SYSL / MRS / MSR (reg)
            return BIT_RD;
        }
        // Unconditional branch (register): BR, BLR, RET, PAC branches
        if (w & 0xFE00_0000) == 0xD600_0000 {
            // Authenticated BRAA/BLRAA/BRAB/BLRAB have op2=0x1F, bit 11=1, and Rm in [4:0]
            if (w & 0x0080_0800) == 0x0080_0800 {
                return BIT_RN | BIT_RD;
            }
            return BIT_RN;
        }
        return 0;
    }

    // 3. Loads and Stores (op0 & 0101 == 0100)
    if (op0 & 0b0101) == 0b0100 {
        let v = (w >> 26) & 1;
        // Load/Store Exclusive / Ordered / CAS
        if (w & 0x3F00_0000) == 0x0800_0000 {
            let o2 = (w >> 23) & 1;
            let l = (w >> 22) & 1;
            let o1 = (w >> 21) & 1;
            let mut m = BIT_RD | BIT_RN;
            if o1 == 1 {
                m |= BIT_RT2;
            }
            if (o2 == 0 && l == 0) || o2 == 1 {
                m |= BIT_RM;
            }
            return m;
        }
        // Load register (literal)
        if (w & 0x3B00_0000) == 0x1800_0000 {
            if v == 1 {
                return 0; // SIMD/FP literal load: no GPRs
            }
            // PRFM (literal): opc == 0b11
            if (w >> 30) == 3 {
                return 0;
            }
            return BIT_RD;
        }
        // Load/Store Pair (LDP/STP/LDNP/STNP/LDPSW)
        if (w & 0x3A00_0000) == 0x2800_0000 {
            if v == 1 {
                return BIT_RN; // SIMD/FP pair: only Rn is GPR
            }
            return BIT_RD | BIT_RN | BIT_RT2;
        }
        // Load/Store single register (unsigned imm, unscaled, pre/post, reg-offset, atomics)
        if (w & 0x3A00_0000) == 0x3800_0000 {
            let size = (w >> 30) & 3;
            let opc = (w >> 22) & 3;
            let is_prfm = v == 0 && size == 3 && opc == 2;
            let mut m = BIT_RN;
            if v == 0 && !is_prfm {
                m |= BIT_RD;
            }
            // Unsigned offset (bit 24 == 1): no Rm
            if (w & 0x0100_0000) == 0 {
                // bit 21 == 1: register offset ([11:10]==10) or atomic ([11:10]==00)
                if (w & 0x0020_0000) != 0 {
                    let op4 = (w >> 10) & 3;
                    if op4 == 0b10 || (v == 0 && op4 == 0b00) {
                        m |= BIT_RM;
                    }
                }
            }
            return m;
        }
        // Advanced SIMD Load/Store structures (LD1..LD4 / ST1..ST4)
        if (w & 0xBE00_0000) == 0x0C00_0000 {
            let mut m = BIT_RN;
            if (w & 0x0080_0000) != 0 {
                // post-index: Rm != 31 is GPR
                if ((w >> 16) & 31) != 31 {
                    m |= BIT_RM;
                }
            }
            return m;
        }
        return 0;
    }

    // 4. Data Processing — Register (op0 & 0111 == 0101)
    if (op0 & 0b0111) == 0b0101 {
        // Data-processing (3 source): MADD, MSUB, SMADDL, UMADDL, etc.
        if (w & 0x1F00_0000) == 0x1B00_0000 {
            return BIT_RD | BIT_RN | BIT_RT2 | BIT_RM;
        }
        // Data-processing (1 source): RBIT, REV, CLZ, CLS, PAC*
        if (w & 0x5FE0_0000) == 0x5AC0_0000 {
            return BIT_RD | BIT_RN;
        }
        // Conditional compare (register & immediate): CCMP / CCMN
        if (w & 0x1FE0_0400) == 0x1A40_0000 {
            if (w & 0x0000_0800) != 0 {
                return BIT_RN; // immediate form
            }
            return BIT_RN | BIT_RM; // register form
        }
        // Logical shifted, Add/Sub shifted/extended, ADC/SBC, CSEL/CSINC/CSINV/CSNEG, 2-source
        return BIT_RD | BIT_RN | BIT_RM;
    }

    // 5. Data Processing — Scalar FP & Advanced SIMD (op0 & 0111 == 0111)
    if (op0 & 0b0111) == 0b0111 {
        // FP <-> Integer conversions & FMOV GP<->FP:
        // (w & 0x5F20_FC00) == 0x1E20_0000 (int<->fp) or 0x1E00_0000 (fixed-point)
        if (w & 0x5F20_0000) == 0x1E20_0000 && (w & 0x0000_FC00) == 0 {
            let opcode = (w >> 16) & 7;
            // opcode 2,3,7 = GP -> FP (Rn is GPR); 0,1,4,5,6 = FP -> GP (Rd is GPR)
            return match opcode {
                2 | 3 | 7 => BIT_RN,
                0 | 1 | 4 | 5 | 6 => BIT_RD,
                _ => 0,
            };
        }
        // Fixed-point FP <-> Int: (w & 0x5F20_0000) == 0x1E00_0000
        if (w & 0x5F20_0000) == 0x1E00_0000 {
            let opcode = (w >> 16) & 7;
            return match opcode {
                2 | 3 => BIT_RN,       // SCVTF / UCVTF (fixed)
                0 | 1 => BIT_RD,       // FCVTZS / FCVTZU (fixed)
                _ => 0,
            };
        }
        // Advanced SIMD copy GP <-> V: DUP general / INS general / SMOV / UMOV
        if (w & 0x9F20_8400) == 0x0E00_0400 {
            let op = (w >> 29) & 1;
            let imm4 = (w >> 11) & 0xF;
            if op == 0 {
                return match imm4 {
                    0b0001 | 0b0011 => BIT_RN, // DUP / INS general
                    0b0101 | 0b0111 => BIT_RD, // SMOV / UMOV
                    _ => 0,
                };
            }
        }
        return 0;
    }

    0
}

#[inline]
fn has_r18(w: u32) -> bool {
    let m = gpr_fields(w);
    if m == 0 {
        return false;
    }
    ((m & BIT_RD) != 0 && (w & 31) == 18)
        || ((m & BIT_RN) != 0 && ((w >> 5) & 31) == 18)
        || ((m & BIT_RT2) != 0 && ((w >> 10) & 31) == 18)
        || ((m & BIT_RM) != 0 && ((w >> 16) & 31) == 18)
}

#[inline]
fn subst_r18(w: u32, s: u32) -> u32 {
    let m = gpr_fields(w);
    let mut out = w;
    if (m & BIT_RD) != 0 && (out & 31) == 18 {
        out = (out & !31) | s;
    }
    if (m & BIT_RN) != 0 && ((out >> 5) & 31) == 18 {
        out = (out & !(31 << 5)) | (s << 5);
    }
    if (m & BIT_RT2) != 0 && ((out >> 10) & 31) == 18 {
        out = (out & !(31 << 10)) | (s << 10);
    }
    if (m & BIT_RM) != 0 && ((out >> 16) & 31) == 18 {
        out = (out & !(31 << 16)) | (s << 16);
    }
    out
}

#[inline]
fn regs_used_mask(w: u32) -> u32 {
    let m = gpr_fields(w);
    let mut mask = 0u32;
    if (m & BIT_RD) != 0 {
        mask |= 1u32 << (w & 31);
    }
    if (m & BIT_RN) != 0 {
        mask |= 1u32 << ((w >> 5) & 31);
    }
    if (m & BIT_RT2) != 0 {
        mask |= 1u32 << ((w >> 10) & 31);
    }
    if (m & BIT_RM) != 0 {
        mask |= 1u32 << ((w >> 16) & 31);
    }
    mask
}

fn pick_two_scratch(used_mask: u32) -> (u32, u32) {
    let forbidden = used_mask | (1u32 << 18) | (1u32 << 29) | (1u32 << 30) | (1u32 << 31);
    let mut res = [0u32; 2];
    let mut found = 0usize;
    for r in (9..=17u32).chain(0..=8u32).chain(19..=28u32) {
        if (forbidden & (1u32 << r)) == 0 {
            res[found] = r;
            found += 1;
            if found == 2 {
                return (res[0], res[1]);
            }
        }
    }
    (16, 17)
}

fn pick_one_scratch(used_mask: u32) -> u32 {
    pick_two_scratch(used_mask).0
}

#[inline]
fn sign_extend(val: u32, bits: u32) -> i64 {
    let shift = 64 - bits;
    (((val as u64) << shift) as i64) >> shift
}

/// Exact port of `patch_nso.py` `insn_readonly_x18(w)`.
fn insn_readonly_x18(w: u32) -> bool {
    let rd = w & 31;
    let rn = (w >> 5) & 31;
    let rt2 = (w >> 10) & 31;
    let rm = (w >> 16) & 31;

    // 1. Unsigned-offset load/store
    if (w & 0x3F00_0000) == 0x3900_0000 {
        let size = (w >> 30) & 3;
        let opc = (w >> 22) & 3;
        if opc == 0 {
            return rn == 18 || rd == 18;
        }
        if size >= 2 && opc == 3 {
            return false;
        }
        return rn == 18 && rd != 18;
    }
    if (w & 0x3F00_0000) == 0x3D00_0000 {
        let size = (w >> 30) & 3;
        let opc = (w >> 22) & 3;
        if size != 0 && opc >= 2 {
            return false;
        }
        return rn == 18;
    }
    // 2. Unscaled LDUR/STUR (no writeback)
    if (w & 0x3F20_0C00) == 0x3800_0000 {
        let size = (w >> 30) & 3;
        let opc = (w >> 22) & 3;
        if opc == 0 {
            return rn == 18 || rd == 18;
        }
        if size >= 2 && opc == 3 {
            return false;
        }
        return rn == 18 && rd != 18;
    }
    if (w & 0x3F20_0C00) == 0x3C00_0000 {
        let size = (w >> 30) & 3;
        let opc = (w >> 22) & 3;
        if size != 0 && opc >= 2 {
            return false;
        }
        return rn == 18;
    }
    // 3. Signed-offset non-writeback LDP/STP/LDPSW
    if (w & 0x3F80_0000) == 0x2900_0000 {
        let opc = (w >> 30) & 3;
        let is_load = (w >> 22) & 1;
        if opc == 3 {
            return false;
        }
        if is_load == 0 {
            if opc == 1 {
                return false;
            }
            return rn == 18 || rd == 18 || rt2 == 18;
        }
        return rn == 18 && rd != 18 && rt2 != 18;
    }
    if (w & 0x3F80_0000) == 0x2D00_0000 {
        let opc = (w >> 30) & 3;
        if opc == 3 {
            return false;
        }
        return rn == 18;
    }
    // 4. Immediate ADD/SUB (Rn == 18, Rd != 18; or CMP/CMN with Rd == 31)
    if (w & 0x1F80_0000) == 0x1100_0000 {
        let setflags = (w >> 29) & 1;
        if setflags == 0 {
            return rn == 18 && rd != 18;
        }
        return rn == 18 && rd == 31;
    }
    // 5. MOV Rd, x18 / w18
    if (w & 0x7FE0_FFE0) == 0x2A00_03E0 {
        return rm == 18 && rd != 18;
    }
    // 6. CBZ / CBNZ / TBZ / TBNZ
    if (w & 0x7E00_0000) == 0x3400_0000 || (w & 0x7E00_0000) == 0x3600_0000 {
        return rd == 18;
    }
    // 7. Register-offset load/store
    if (w & 0x3F20_0C00) == 0x3820_0800 {
        let opt = (w >> 13) & 7;
        if !matches!(opt, 2 | 3 | 6 | 7) {
            return false;
        }
        let size = (w >> 30) & 3;
        let opc = (w >> 22) & 3;
        if opc == 0 {
            return rn == 18 || rm == 18 || rd == 18;
        }
        if size >= 2 && opc == 3 {
            return false;
        }
        if size == 3 && opc == 2 {
            return rn == 18 || rm == 18;
        }
        return (rn == 18 || rm == 18) && rd != 18;
    }
    if (w & 0x3F20_0C00) == 0x3C20_0800 {
        let opt = (w >> 13) & 7;
        if !matches!(opt, 2 | 3 | 6 | 7) {
            return false;
        }
        let size = (w >> 30) & 3;
        let opc = (w >> 22) & 3;
        if size != 0 && opc >= 2 {
            return false;
        }
        return rn == 18 || rm == 18;
    }
    // 8. Shifted-register ADD/SUB/logical
    if (w & 0x1F20_0000) == 0x0B00_0000 {
        let shift = (w >> 22) & 3;
        let imm6 = (w >> 10) & 63;
        if shift == 3 || ((w >> 31) == 0 && imm6 >= 32) {
            return false;
        }
        return (rn == 18 || rm == 18) && rd != 18;
    }
    if (w & 0x1F00_0000) == 0x0A00_0000 {
        let imm6 = (w >> 10) & 63;
        if (w >> 31) == 0 && imm6 >= 32 {
            return false;
        }
        return (rn == 18 || rm == 18) && rd != 18;
    }
    false
}

/// Computes the signed byte delta applied to `SP` by a pre/post-index load/store with `Rn == 31`.
fn sp_writeback_delta(w: u32) -> i32 {
    let rn = (w >> 5) & 31;
    if rn != 31 {
        return 0;
    }
    let op0 = (w >> 25) & 0xF;
    if (op0 & 0b0101) != 0b0100 {
        return 0;
    }
    let v = (w >> 26) & 1;
    // Load/store pair pre-index ([24:23]=11) or post-index ([24:23]=01)
    if (w & 0x3A00_0000) == 0x2800_0000 {
        let mode = (w >> 23) & 3;
        if mode == 1 || mode == 3 {
            let imm7 = sign_extend((w >> 15) & 0x7F, 7) as i32;
            let scale = if v == 0 {
                2 + ((w >> 31) & 1)
            } else {
                2 + ((w >> 30) & 3)
            };
            return imm7 << scale;
        }
    }
    // Single load/store pre-index ([11:10]=11) or post-index ([11:10]=01)
    if (w & 0x3B20_0400) == 0x3800_0400 {
        return sign_extend((w >> 12) & 0x1FF, 9) as i32;
    }
    0
}

#[inline]
fn is_excl_load(w: u32) -> bool {
    (w & 0x3FFF_7C00) == 0x085F_7C00 || (w & 0xBFFF_0000) == 0x887F_0000
}

#[inline]
fn is_excl_store(w: u32) -> bool {
    (w & 0x3FE0_7C00) == 0x0800_7C00 || (w & 0xBFE0_0000) == 0x8820_0000
}

#[inline]
fn is_unordered_excl(w: u32) -> bool {
    (w & 0x3FFF_FC00) == 0x085F_7C00
        || (w & 0xBFFF_8000) == 0x887F_0000
        || (w & 0x3FE0_FC00) == 0x0800_7C00
        || (w & 0xBFE0_8000) == 0x8820_0000
}

#[inline]
fn is_sp_dest_with_r18(w: u32) -> bool {
    let rd = w & 31;
    if rd != 31 {
        return false;
    }
    // ADD/SUB immediate (non-flag-setting): [29]=0, [28:24]=10001 -> Rd is SP
    if (w & 0x3F00_0000) == 0x1100_0000 {
        return ((w >> 5) & 31) == 18;
    }
    // ADD/SUB extended register (non-flag-setting): [29]=0, [28:21]=01011001 -> Rd is SP
    if (w & 0x3FE0_0000) == 0x0B20_0000 {
        return ((w >> 5) & 31) == 18 || ((w >> 16) & 31) == 18;
    }
    false
}

/// Returns `(kind_tag, target_addr)` if `w` at `pc` is a PC-relative direct branch.
/// `kind_tag`: 0 = B, 1 = B.cond, 2 = CBZ/CBNZ, 3 = TBZ/TBNZ.
#[inline]
fn decode_direct_branch(w: u32, pc: i64) -> Option<(u8, i64)> {
    if (w & 0xFC00_0000) == 0x1400_0000 {
        let off = sign_extend(w & 0x03FF_FFFF, 26) << 2;
        return Some((0, pc + off));
    }
    if (w & 0xFF00_0010) == 0x5400_0000 {
        let off = sign_extend((w >> 5) & 0x7_FFFF, 19) << 2;
        return Some((1, pc + off));
    }
    if (w & 0x7E00_0000) == 0x3400_0000 {
        let off = sign_extend((w >> 5) & 0x7_FFFF, 19) << 2;
        return Some((2, pc + off));
    }
    if (w & 0x7E00_0000) == 0x3600_0000 {
        let off = sign_extend((w >> 5) & 0x3FFF, 14) << 2;
        return Some((3, pc + off));
    }
    None
}

fn reencode_direct_branch(w: u32, kind: u8, pc: i64, new_tgt: i64) -> Result<u32> {
    let off = (new_tgt - pc) >> 2;
    match kind {
        0 => enc_b(pc, new_tgt),
        1 | 2 => {
            if !(-(1i64 << 18)..(1i64 << 18)).contains(&off) {
                bail!("B.cond/CBZ/CBNZ out of ±1 MiB range at {pc:#x} -> {new_tgt:#x}");
            }
            Ok((w & 0xFF00_001F) | (((off as u32) & 0x7_FFFF) << 5))
        }
        3 => {
            if !(-(1i64 << 13)..(1i64 << 13)).contains(&off) {
                bail!("TBZ/TBNZ out of ±32 KiB range at {pc:#x} -> {new_tgt:#x}");
            }
            Ok((w & 0xFFF8_001F) | (((off as u32) & 0x3FFF) << 5))
        }
        _ => unreachable!(),
    }
}

#[inline]
fn is_clrex(w: u32) -> bool {
    (w & 0xFFFF_F0FF) == 0xD503_305F
}

#[inline]
fn is_bl(w: u32) -> bool {
    (w & 0xFC00_0000) == 0x9400_0000
}

#[inline]
fn is_svc(w: u32) -> bool {
    (w & 0xFFE0_001F) == 0xD400_0001
}

#[inline]
fn is_udf_brk_hlt(w: u32) -> bool {
    (w & 0xFFFF_0000) == 0x0000_0000
        || (w & 0xFFE0_001F) == 0xD420_0000
        || (w & 0xFFE0_001F) == 0xD440_0000
}

#[inline]
fn is_ret_like(w: u32) -> bool {
    (w & 0xFFFF_FC1F) == 0xD65F_0000 || w == 0xD65F_0BFF || w == 0xD65F_0FFF
}

#[inline]
fn is_br_or_blr_like(w: u32) -> bool {
    // BR, BLR, BRAA, BRAB, BRAAZ, BRABZ, BLRAA, BLRAB, BLRAAZ, BLRABZ
    (w & 0xFFFF_FC1F) == 0xD61F_0000
        || (w & 0xFFFF_FC1F) == 0xD63F_0000
        || (w & 0xFEFF_FC00) == 0xD61F_0800
        || (w & 0xFEFF_FC00) == 0xD63F_0800
        || (w & 0xFEFF_FC00) == 0xD71F_0800
        || (w & 0xFEFF_FC00) == 0xD73F_0800
}

#[inline]
fn is_uncond_b(w: u32) -> bool {
    (w & 0xFC00_0000) == 0x1400_0000
}

#[inline]
fn is_terminator(w: u32) -> bool {
    is_uncond_b(w) || is_ret_like(w) || (w & 0xFFFF_FC1F) == 0xD61F_0000 || is_udf_brk_hlt(w)
}

/// Canonical exclusive access width/kind tag (matches `patch_nso.py:_excl_kind`).
#[inline]
fn excl_kind(w: u32) -> Option<(u8, bool)> {
    // Returns (kind_id, is_load): 0=b, 1=h, 2=w, 3=x, 4=pw, 5=px
    if (w & 0x3FFF_7C00) == 0x085F_7C00 {
        let size = ((w >> 30) & 3) as u8;
        return Some((size, true));
    }
    if (w & 0xBFFF_0000) == 0x887F_0000 {
        let is_64 = (w >> 30) & 1;
        return Some((4 + is_64 as u8, true));
    }
    if (w & 0x3FE0_7C00) == 0x0800_7C00 {
        let size = ((w >> 30) & 3) as u8;
        return Some((size, false));
    }
    if (w & 0xBFE0_0000) == 0x8820_0000 {
        let is_64 = (w >> 30) & 1;
        return Some((4 + is_64 as u8, false));
    }
    None
}

// ---------- .eh_frame_hdr FDE parsing & inline DATA_BLOCKS exclusion (port of dm/tools/nso_code.py) ----------

fn read_eh_ptr(img: &[u8], o: usize, enc: u8, ehs: usize) -> Option<(i64, usize)> {
    let fmt = enc & 0x0F;
    let app = enc & 0x70;
    let (mut v, sz): (i64, usize) = match fmt {
        0x03 => {
            let b: [u8; 4] = img.get(o..o.checked_add(4)?)?.try_into().ok()?;
            (u32::from_le_bytes(b) as i64, 4)
        }
        0x0B => {
            let b: [u8; 4] = img.get(o..o.checked_add(4)?)?.try_into().ok()?;
            (i32::from_le_bytes(b) as i64, 4)
        }
        0x00 | 0x04 => {
            let b: [u8; 8] = img.get(o..o.checked_add(8)?)?.try_into().ok()?;
            (u64::from_le_bytes(b) as i64, 8)
        }
        0x0C => {
            let b: [u8; 8] = img.get(o..o.checked_add(8)?)?.try_into().ok()?;
            (i64::from_le_bytes(b), 8)
        }
        _ => return None,
    };
    match app {
        0x10 => v = v.checked_add(o as i64)?,
        0x30 => v = v.checked_add(ehs as i64)?,
        _ => {}
    }
    Some((v, sz))
}

fn read_uleb128(img: &[u8], mut o: usize, limit: usize) -> Option<(u64, usize)> {
    let mut r = 0u64;
    let mut sh = 0u32;
    for _ in 0..10 {
        if o >= limit || o >= img.len() {
            return None;
        }
        let b = img[o];
        o += 1;
        if sh < 64 {
            r |= ((b & 0x7F) as u64) << sh;
        }
        if (b & 0x80) == 0 {
            return Some((r, o));
        }
        sh += 7;
    }
    None
}

fn eh_frame_hdr_bounds(img: &[u8]) -> Option<(usize, usize)> {
    if img.len() < 8 {
        return None;
    }
    let m0 = u32::from_le_bytes(img[4..8].try_into().ok()?) as usize;
    if img.get(m0..m0.checked_add(4)?)? != b"MOD0" {
        return None;
    }
    let eh_off_rel = i32::from_le_bytes(img.get(m0.checked_add(16)?..m0.checked_add(20)?)?.try_into().ok()?);
    let eh_end_rel = i32::from_le_bytes(img.get(m0.checked_add(20)?..m0.checked_add(24)?)?.try_into().ok()?);
    let ehs = (m0 as i64).checked_add(eh_off_rel as i64)?;
    let ehe = (m0 as i64).checked_add(eh_end_rel as i64)?;
    if ehs < 0 || ehe < ehs || (ehe as usize) > img.len() {
        return None;
    }
    Some((ehs as usize, ehe as usize))
}

/// Parse sorted `(start, end)` function ranges from `MOD0` + `.eh_frame_hdr`.
/// Returns empty on absent or malformed `MOD0` / `.eh_frame_hdr` (never panics or over-allocates).
fn parse_eh_frame_fde_ranges(img: &[u8]) -> Vec<(u32, u32)> {
    let Some((ehs, ehe)) = eh_frame_hdr_bounds(img) else {
        return Vec::new();
    };
    if ehe - ehs < 12 || img[ehs] != 1 || matches!(img[ehs + 3], 0 | 0xFF) {
        return Vec::new();
    }
    let penc = img[ehs + 1];
    let cenc = img[ehs + 2];
    let tenc = img[ehs + 3];
    let mut o = ehs + 4;
    let Some((_, s1)) = read_eh_ptr(img, o, penc, ehs) else {
        return Vec::new();
    };
    o = match o.checked_add(s1) {
        Some(v) => v,
        None => return Vec::new(),
    };
    let Some((nfde_i64, s2)) = read_eh_ptr(img, o, cenc, ehs) else {
        return Vec::new();
    };
    o = match o.checked_add(s2) {
        Some(v) => v,
        None => return Vec::new(),
    };
    if nfde_i64 <= 0 || o > ehe {
        return Vec::new();
    }
    let entry_sz = match tenc & 0x0F {
        0x03 | 0x0B => 4usize,
        0x00 | 0x04 | 0x0C => 8usize,
        _ => return Vec::new(),
    };
    let max_entries = (ehe - o) / (entry_sz * 2);
    let nfde = (nfde_i64 as usize).min(max_entries);

    let mut cies: HashMap<usize, u8> = HashMap::new();
    let cie_encoding = |cie: usize, cache: &mut HashMap<usize, u8>| -> Option<u8> {
        if let Some(&e) = cache.get(&cie) {
            return Some(e);
        }
        let mut p = cie.checked_add(8)?;
        let ver = *img.get(p)?;
        p += 1;
        let nul = img.get(p..)?.iter().position(|&b| b == 0)?;
        let aug = &img[p..p + nul];
        p = p.checked_add(nul + 1)?;
        let (_, np) = read_uleb128(img, p, img.len())?;
        p = np;
        // data alignment (SLEB128)
        let mut steps = 0usize;
        while *img.get(p)? & 0x80 != 0 {
            p += 1;
            steps += 1;
            if steps > 10 {
                return None;
            }
        }
        p = p.checked_add(1)?;
        // return address register
        if ver == 1 {
            p = p.checked_add(1)?;
        } else {
            let (_, np2) = read_uleb128(img, p, img.len())?;
            p = np2;
        }
        let mut enc = 0u8;
        if aug.starts_with(b"z") {
            let (_, np3) = read_uleb128(img, p, img.len())?;
            p = np3;
            for &ch in &aug[1..] {
                match ch {
                    b'R' => {
                        enc = *img.get(p)?;
                        p += 1;
                    }
                    b'P' => {
                        let pe = *img.get(p)?;
                        p += 1;
                        let (_, psz) = read_eh_ptr(img, p, pe, ehs)?;
                        p = p.checked_add(psz)?;
                    }
                    b'L' => {
                        p = p.checked_add(1)?;
                    }
                    _ => {}
                }
            }
        }
        cache.insert(cie, enc);
        Some(enc)
    };

    let mut out: Vec<(u32, u32)> = Vec::new();
    for _ in 0..nfde {
        let Some((_, sa)) = read_eh_ptr(img, o, tenc, ehs) else {
            break;
        };
        o += sa;
        let Some((fde_i64, sf)) = read_eh_ptr(img, o, tenc, ehs) else {
            break;
        };
        o += sf;
        if fde_i64 < 0 {
            continue;
        }
        let f = fde_i64 as usize;
        let Some(cptr) = f.checked_add(4) else {
            continue;
        };
        let Some(c_bytes) = img.get(cptr..cptr.saturating_add(4)) else {
            continue;
        };
        let cie_delta = u32::from_le_bytes(c_bytes.try_into().unwrap()) as usize;
        let Some(cie) = cptr.checked_sub(cie_delta) else {
            continue;
        };
        let Some(enc) = cie_encoding(cie, &mut cies) else {
            continue;
        };
        let Some((st, sl)) = read_eh_ptr(img, f.saturating_add(8), enc, ehs) else {
            continue;
        };
        let Some((ln, _)) = read_eh_ptr(img, f.saturating_add(8 + sl), enc & 0x0F, ehs) else {
            continue;
        };
        if st >= 0 && ln > 0 {
            if let (Ok(s32), Some(end64)) = (u32::try_from(st), st.checked_add(ln)) {
                if let Ok(e32) = u32::try_from(end64) {
                    if e32 > s32 && (e32 as usize) <= img.len() {
                        out.push((s32, e32));
                    }
                }
            }
        }
    }
    out.sort_unstable();
    out
}

/// Conservative ARMv8 / v8.1 / v8.2 / FP / Advanced SIMD instruction validity recognizer.
/// Designed so real non-FDE assembly (zlib, libunwind, NEON, LSE, crypto, barriers, sysregs)
/// always returns `true`, while inline data (zeroes, 0xFFFF_FFFF, ASCII, small ints, invalid
/// bit patterns) returns `false`.
fn is_valid_aarch64_word(w: u32) -> bool {
    let op0 = (w >> 25) & 0xF;
    match op0 {
        // Unallocated / reserved (0000 includes UDF #imm16 which is data/trap padding)
        0b0000 | 0b0001 | 0b0010 | 0b0011 => false,

        // Data processing -- Immediate (100x)
        0b1000 | 0b1001 => {
            let sub = (w >> 23) & 0x7;
            match sub {
                0b000 | 0b001 => true, // ADR / ADRP
                0b010 => ((w >> 22) & 3) < 2, // ADD/SUB imm (sh=0 or 1)
                0b011 => false, // MTE addg/subg (not Switch)
                0b100 => {
                    // Logical imm: sf=0 requires N=0; imms/N must not be degenerate
                    let sf = (w >> 31) & 1;
                    let n = (w >> 22) & 1;
                    let imms = (w >> 10) & 0x3F;
                    if sf == 0 && n != 0 {
                        return false;
                    }
                    let mask = if n != 0 { 0x3F } else { 0x1F };
                    (imms & mask) != mask && ((n << 6) | (!imms & 0x3F)) > 1
                }
                0b101 => {
                    // Move wide imm (MOVN / MOVZ / MOVK)
                    let sf = (w >> 31) & 1;
                    let opc = (w >> 29) & 3;
                    let hw = (w >> 21) & 3;
                    opc != 1 && (sf == 1 || hw < 2)
                }
                0b110 => {
                    // Bitfield (SBFM / BFM / UBFM)
                    let sf = (w >> 31) & 1;
                    let opc = (w >> 29) & 3;
                    let n = (w >> 22) & 1;
                    let immr = (w >> 16) & 0x3F;
                    let imms = (w >> 10) & 0x3F;
                    opc != 3 && sf == n && (sf == 1 || (immr < 32 && imms < 32))
                }
                0b111 => {
                    // Extract (EXTR)
                    let sf = (w >> 31) & 1;
                    let op21 = (w >> 29) & 3;
                    let n = (w >> 22) & 1;
                    let o0 = (w >> 21) & 1;
                    let imms = (w >> 10) & 0x3F;
                    op21 == 0 && o0 == 0 && sf == n && (sf == 1 || imms < 32)
                }
                _ => false,
            }
        }

        // Branches, Exception Generating and System instructions (101x)
        0b1010 | 0b1011 => {
            if (w & 0x7C00_0000) == 0x1400_0000 {
                return true; // B / BL
            }
            if (w & 0x7E00_0000) == 0x3400_0000 || (w & 0x7E00_0000) == 0x3600_0000 {
                return true; // CBZ / CBNZ / TBZ / TBNZ
            }
            if (w & 0xFF00_0010) == 0x5400_0000 {
                return true; // B.cond
            }
            if (w & 0xFF00_0000) == 0xD400_0000 {
                // Exception generation: SVC/HVC/SMC/BRK/HLT/DCPS
                let opc = (w >> 21) & 7;
                let op2 = (w >> 2) & 7;
                let ll = w & 3;
                return op2 == 0
                    && matches!((opc, ll), (0, 1..=3) | (1, 0) | (2, 0) | (5, 1..=3));
            }
            if (w & 0xFFC0_0000) == 0xD500_0000 {
                return true; // System (NOP, hints, DMB, DSB, ISB, CLREX, MRS, MSR, SYS, SYSL)
            }
            if (w & 0xFE00_0000) == 0xD600_0000 {
                let opc = (w >> 21) & 0xF;
                let op2 = (w >> 16) & 0x1F;
                let op3 = (w >> 10) & 0x3F;
                let op4 = w & 0x1F;
                if op2 != 0x1F {
                    return false;
                }
                return match opc {
                    0 | 1 | 2 => op3 == 0 && op4 == 0, // BR / BLR / RET
                    4 | 5 => op3 == 0 && ((w >> 5) & 0x1F) == 0x1F && op4 == 0, // ERET / DRPS
                    8 | 9 => (op3 == 0 || op3 == 2 || op3 == 3) && (op4 == 0 || op3 >= 2), // PAC BR/BLR
                    10 => op3 == 2 || op3 == 3, // RETAA / RETAB
                    _ => false,
                };
            }
            false
        }

        // Loads and Stores (x1x0)
        0b0100 | 0b0110 | 0b1100 | 0b1110 => {
            // Load/store exclusive & ordered & CAS/CASP
            if (w & 0x3F00_0000) == 0x0800_0000 {
                let o2 = (w >> 23) & 1;
                let o1 = (w >> 21) & 1;
                let size = (w >> 30) & 3;
                if o2 == 1 && o1 == 1 {
                    return false;
                }
                if o1 == 1 && size < 2 {
                    return false; // pair exclusive requires 32/64-bit
                }
                return true;
            }
            // Advanced SIMD load/store multiple / single structures
            if (w & 0xBF00_0000) == 0x0C00_0000 || (w & 0xBF00_0000) == 0x0D00_0000 {
                return true;
            }
            // Load register (literal)
            if (w & 0x3B00_0000) == 0x1800_0000 {
                let v = (w >> 26) & 1;
                let opc = (w >> 30) & 3;
                return !(v == 1 && opc == 3);
            }
            // Load/store no-allocate pair (LDNP / STNP) and pair (LDP / STP / LDPSW)
            if (w & 0x3A00_0000) == 0x2800_0000 {
                let opc = (w >> 30) & 3;
                let v = (w >> 26) & 1;
                let mode = (w >> 23) & 3;
                if opc == 3 {
                    return false;
                }
                if v == 0 && mode == 0 && opc == 1 {
                    return false; // no LDPSW no-allocate
                }
                return true;
            }
            // Load/store register (unscaled, imm post/pre, unpriv, atomic LSE, reg-off, unsigned imm)
            if (w & 0x3B00_0000) == 0x3800_0000 {
                let size = (w >> 30) & 3;
                let v = (w >> 26) & 1;
                let opc = (w >> 22) & 3;
                if v == 0 && size == 3 && opc == 3 {
                    return false;
                }
                if (w & 0x0020_0C00) == 0x0020_0800 {
                    // Register-offset
                    let opt = (w >> 13) & 7;
                    return matches!(opt, 2 | 3 | 6 | 7);
                }
                if (w & 0x0020_0C00) == 0x0020_0000 {
                    // v8.1 LSE atomics (LDADD/SWP/etc.)
                    return v == 0;
                }
                return true;
            }
            if (w & 0x3B00_0000) == 0x3900_0000 {
                // Unsigned immediate load/store
                let size = (w >> 30) & 3;
                let v = (w >> 26) & 1;
                let opc = (w >> 22) & 3;
                return !(v == 0 && size == 3 && opc == 3);
            }
            false
        }

        // Data Processing -- Register (x101)
        0b0101 | 0b1101 => {
            let op1 = (w >> 28) & 1;
            let op2 = (w >> 21) & 0xF;
            if op1 == 0 {
                if (op2 & 0b1000) == 0 {
                    // Logical (shifted register)
                    let sf = (w >> 31) & 1;
                    let imm6 = (w >> 10) & 0x3F;
                    return sf == 1 || imm6 < 32;
                }
                if (op2 & 0b0001) == 0 {
                    // Add/sub (shifted register)
                    let sf = (w >> 31) & 1;
                    let shift = (w >> 22) & 3;
                    let imm6 = (w >> 10) & 0x3F;
                    return shift != 3 && (sf == 1 || imm6 < 32);
                }
                // Add/sub (extended register)
                let opt = (w >> 22) & 3;
                let imm3 = (w >> 10) & 7;
                return opt == 0 && imm3 <= 4;
            }
            match op2 {
                0b0000 => ((w >> 10) & 0x3F) == 0, // Add/sub with carry
                0b0010 => ((w >> 10) & 1) == 0 && ((w >> 4) & 1) == 0, // Conditional compare
                0b0100 => ((w >> 11) & 1) == 0, // Conditional select
                0b0110 => {
                    // Data-processing (1-source or 2-source)
                    let op = (w >> 30) & 1;
                    let s = (w >> 29) & 1;
                    op == 0 && s == 0
                }
                0b1000..=0b1111 => {
                    // Data-processing (3-source): MADD/MSUB/SMADDL/UMADDL/SMULH/UMULH
                    ((w >> 29) & 3) == 0
                }
                _ => false,
            }
        }

        // Data Processing -- Scalar Floating-Point and Advanced SIMD (x111)
        0b0111 | 0b1111 => {
            let op0_hi = (w >> 28) & 1;
            let op1 = (w >> 23) & 3;
            if op0_hi == 0 {
                // Advanced SIMD & Crypto
                if (w & 0xFF00_0000) == 0x4E00_0000 || (w & 0xFF00_0000) == 0x6E00_0000 {
                    // Crypto AES / SHA / SIMD 3-same / 2-reg-misc / copy / across-lanes / table / permute
                    return true;
                }
                if (w & 0xDF00_0000) == 0x0E00_0000
                    || (w & 0xDF00_0000) == 0x0F00_0000
                    || (w & 0xDF00_0000) == 0x4F00_0000
                    || (w & 0xDF00_0000) == 0x5E00_0000
                    || (w & 0xDF00_0000) == 0x5F00_0000
                {
                    // Guard against 0xFFFF_xxxx / 0x7FFF_xxxx which have reserved high patterns
                    return (w & 0x0080_0000) == 0 || (w & 0x0060_0000) != 0x0060_0000;
                }
                if (w & 0xFF3F_0C00) == 0x4E28_0800 || (w & 0xFF00_0000) == 0x5E00_0000 {
                    return true;
                }
                return false;
            }
            // Scalar FP (op0_hi == 1, bit 28 = 1): bit 31 must be 0 except FP16/special
            let m = (w >> 31) & 1;
            let s = (w >> 29) & 1;
            if m != 0 || s != 0 {
                return false;
            }
            // FP 1-source / 2-source / 3-source / compare / imm / cond-compare / cond-select / conv
            let ftype = (w >> 22) & 3;
            if ftype == 2 {
                return false; // reserved FP precision type 0b10
            }
            op1 <= 3
        }

        _ => false,
    }
}

/// Compute sorted inline data blocks in `[0, text_end)` (port of `dm/tools/nso_code.py:data_blocks`).
fn compute_data_blocks(img: &[u8], text_end: u32, is_nro: bool) -> Vec<(u32, u32)> {
    let text_end = text_end.min(img.len() as u32);
    let mut last = if is_nro { 0x80u32.min(text_end) } else { 0 };
    let mut gaps: Vec<(u32, u32)> = Vec::new();
    for (s, e) in parse_eh_frame_fde_ranges(img) {
        if s >= text_end {
            break;
        }
        if s > last {
            gaps.push((last, s));
        }
        last = last.max(e);
    }
    if last < text_end {
        gaps.push((last, text_end));
    }
    let mut out: Vec<(u32, u32)> = if is_nro && text_end >= 0x80 {
        vec![(8, 0x80)]
    } else {
        Vec::new()
    };
    for (s, e) in gaps {
        let sa = (s.saturating_add(3)) & !3;
        let ea = e & !3;
        if ea <= sa || ea - sa < DATA_MIN {
            continue;
        }
        let mut undecodable = 0usize;
        let mut a = sa;
        while a + 4 <= ea {
            let idx = a as usize;
            let w = u32::from_le_bytes(img[idx..idx + 4].try_into().unwrap());
            if !is_valid_aarch64_word(w) {
                undecodable += 1;
            }
            a += 4;
        }
        if undecodable * 4 > ((ea - sa) / 4) as usize {
            out.push((sa, ea));
        }
    }
    out
}

/// Subtract sorted `data_blocks` from `[0, text_end & !3)` producing sorted executable `code_ranges`.
fn code_ranges_from_data_blocks(text_end: u32, data_blocks: &[(u32, u32)]) -> Vec<(u32, u32)> {
    let end = text_end & !3;
    let mut out = Vec::new();
    let mut cur = 0u32;
    for &(ds, de) in data_blocks {
        let ds_c = ds.min(end);
        let de_c = de.min(end);
        if ds_c > cur {
            out.push((cur, ds_c));
        }
        cur = cur.max(de_c);
    }
    if cur < end {
        out.push((cur, end));
    }
    out
}

// ---------- BR x18 classification (port of dm/tools/patch_nso.py) ----------

#[derive(Debug, Clone, PartialEq, Eq)]
enum BrX18Kind {
    JumpBase { base: i64, count: usize },
    JumpTable(Vec<i64>),
    TailCall,
}

fn func_bounds_for(addr: u32, fde_ranges: &[(u32, u32)], data_blocks: &[(u32, u32)], text_end: u32) -> (u32, u32) {
    // Prefer exact containing FDE if present.
    if let Some(&(fs, fe)) = fde_ranges.iter().find(|&&(s, e)| addr >= s && addr < e) {
        return (fs, fe.min(text_end));
    }
    // Otherwise match patch_nso.py:func_of(a) using sorted FDE starts.
    if !fde_ranges.is_empty() {
        let idx = fde_ranges.partition_point(|&(s, _)| s <= addr);
        if idx > 0 {
            let start = fde_ranges[idx - 1].0;
            let end = fde_ranges.get(idx).map(|&(s, _)| s).unwrap_or(text_end);
            return (start, end.min(text_end));
        }
        let lo = data_blocks
            .iter()
            .filter(|&&(_, e)| e <= addr)
            .map(|&(_, e)| e)
            .max()
            .unwrap_or(0);
        return (lo, fde_ranges[0].0.min(text_end));
    }
    let lo = data_blocks
        .iter()
        .filter(|&&(_, e)| e <= addr)
        .map(|&(_, e)| e)
        .max()
        .unwrap_or(0);
    let hi = data_blocks
        .iter()
        .filter(|&&(s, _)| s > addr)
        .map(|&(s, _)| s)
        .min()
        .unwrap_or(text_end)
        .min(text_end);
    (lo, hi)
}

#[inline]
fn decode_cmp_imm(w: u32) -> Option<(u32, bool, u32)> {
    // SUBS Wd/Xd=31, Wn/Xn, #imm12[, lsl #12]
    if (w & 0x7F80_001F) == 0x7100_001F {
        let is_64 = (w >> 31) != 0;
        let rn = (w >> 5) & 31;
        let sh = (w >> 22) & 1;
        let imm = ((w >> 10) & 0xFFF) << (12 * sh);
        return Some((rn, is_64, imm));
    }
    None
}

#[inline]
fn decode_add_imm(w: u32) -> Option<(u32, u32, bool, u32)> {
    if (w & 0x7F80_0000) == 0x1100_0000 {
        let is_64 = (w >> 31) != 0;
        let rd = w & 31;
        let rn = (w >> 5) & 31;
        let sh = (w >> 22) & 1;
        let imm = ((w >> 10) & 0xFFF) << (12 * sh);
        return Some((rd, rn, is_64, imm));
    }
    None
}

#[inline]
fn decode_adrp_imm(w: u32, pc: i64) -> Option<(u32, i64)> {
    if (w & 0x9F00_0000) == 0x9000_0000 {
        let rd = w & 31;
        let immlo = (w >> 29) & 3;
        let immhi = (w >> 5) & 0x7_FFFF;
        let imm = sign_extend((immhi << 2) | immlo, 21);
        return Some((rd, (pc & !0xFFF) + (imm << 12)));
    }
    None
}

#[inline]
fn decode_adr_imm(w: u32, pc: i64) -> Option<(u32, i64)> {
    if (w & 0x9F00_0000) == 0x1000_0000 {
        let rd = w & 31;
        let immlo = (w >> 29) & 3;
        let immhi = (w >> 5) & 0x7_FFFF;
        let imm = sign_extend((immhi << 2) | immlo, 21);
        return Some((rd, pc + imm));
    }
    None
}

#[inline]
fn decode_mov_w(w: u32) -> Option<(u32, u32)> {
    // ORR Wd, WZR, Wm (mov wD, wM)
    if (w & 0xFFE0_FFE0) == 0x2A00_03E0 {
        return Some((w & 31, (w >> 16) & 31));
    }
    None
}

#[inline]
fn is_plain_ldr_x18(w: u32) -> bool {
    // Unsigned-offset 64-bit LDR x18, [xN/sp, #imm]
    (w & 0xFFC0_001F) == 0xF940_0012
}

#[inline]
fn is_plain_ldp_x18(w: u32) -> bool {
    // Signed-offset 64-bit LDP x18, xT, [xN/sp, #imm] (or xT, x18)
    (w & 0xFFC0_0000) == 0xA940_0000 && ((w & 31) == 18 || ((w >> 10) & 31) == 18)
}

fn word_writes_reg(w: u32, reg: u32) -> bool {
    // Conservative check for non-branch instructions that write destination register `reg` (0..30).
    if reg >= 31 {
        return false;
    }
    // Branches, stores, compares do not write Rd
    if (w & 0x7C00_0000) == 0x1400_0000
        || (w & 0xFF00_0010) == 0x5400_0000
        || (w & 0x7E00_0000) == 0x3400_0000
        || (w & 0x7E00_0000) == 0x3600_0000
        || (w & 0xFE00_0000) == 0xD600_0000
        || (w & 0x7F00_001F) == 0x7100_001F
        || (w & 0x7F00_001F) == 0x6B00_001F
        || (w & 0x7F00_001F) == 0x7200_001F
        || (w & 0x7F00_001F) == 0x6A00_001F
    {
        return false;
    }
    // Stores: STP/STR/STUR/STRB/STRH (only L=0 / opc=00; never skip LDR!)
    if (w & 0x3BC0_0000) == 0x2900_0000
        || (w & 0x3BC0_0000) == 0x2800_0000
        || (w & 0x3BC0_0000) == 0x2880_0000
        || (w & 0x3BC0_0000) == 0x2980_0000
        || (w & 0x3BC0_0000) == 0x3900_0000
        || (w & 0x3BC0_0000) == 0x3800_0000
    {
        return false;
    }
    // LDP writes both Rt and Rt2
    if (w & 0x3BC0_0000) == 0x2940_0000 || (w & 0x3BC0_0000) == 0x28C0_0000 || (w & 0x3BC0_0000) == 0x29C0_0000 {
        return (w & 31) == reg || ((w >> 10) & 31) == reg;
    }
    // NOP / hints / barriers / MSR
    if (w & 0xFFFF_F000) == 0xD503_2000 || (w & 0xFFFF_F000) == 0xD503_3000 || (w & 0xFFF0_0000) == 0xD510_0000 {
        return false;
    }
    (w & 31) == reg
}

fn guarded_count_words(ctx: &[(u32, u32)], kc: usize, kl: usize) -> Option<usize> {
    let (_, cw) = ctx[kc];
    let (_, _, n) = decode_cmp_imm(cw)?;
    let n = n as usize;
    let ld_addr = ctx[kl].0;
    for &(paddr, pw) in &ctx[kc + 1..kl] {
        if (pw & 0xFF00_0010) == 0x5400_0000 {
            let cond = pw & 0xF;
            let (_, tgt) = decode_direct_branch(pw, paddr as i64)?;
            let inside = tgt > paddr as i64 && tgt <= ld_addr as i64;
            match cond {
                // b.hi (8), b.hs/b.cs (2)
                8 => return if inside { None } else { Some(n.checked_add(1)?) },
                2 => return if inside { None } else { Some(n) },
                // b.ls (9), b.lo/b.cc (3)
                9 | 3 => {
                    if !inside {
                        return None;
                    }
                    let before = ctx[kc + 1..=kl]
                        .iter()
                        .find(|&&(a, _)| a as i64 == tgt - 4)
                        .map(|&(_, bw)| bw)?;
                    if !is_terminator(before) {
                        return None;
                    }
                    return if cond == 9 { Some(n.checked_add(1)?) } else { Some(n) };
                }
                _ => return None,
            }
        }
        // Any flag-setting instruction, call, or unconditional branch invalidates the guard.
        if is_uncond_b(pw)
            || is_bl(pw)
            || is_br_or_blr_like(pw)
            || is_ret_like(pw)
            || (pw & 0x3F80_0000) == 0x3100_0000 // ADDS/SUBS imm
            || (pw & 0x3F20_0000) == 0x2B00_0000 // ADDS/SUBS reg
            || (pw & 0x7F80_0000) == 0x7200_0000 // ANDS imm
            || (pw & 0x7F00_0000) == 0x6A00_0000 // ANDS/BICS reg
            || (pw & 0x1FE0_0C10) == 0x1A40_0000 // CCMP/CCMN
            || (pw & 0xFFE0_FC00) == 0x1E20_2000 // FCMP
            || (pw & 0xFFF0_0000) == 0xD510_0000 // MSR
        {
            return None;
        }
    }
    None
}

fn classify_br_x18(img: &[u8], addr: u32, func_lo: u32, func_hi: u32) -> Option<BrX18Kind> {
    let ctx_lo = func_lo.max(addr.saturating_sub(16 * 4));
    let mut ctx: Vec<(u32, u32)> = Vec::new();
    let mut a = ctx_lo;
    while a < addr && (a as usize) + 4 <= img.len() {
        let w = u32::from_le_bytes(img[a as usize..a as usize + 4].try_into().unwrap());
        ctx.push((a, w));
        a += 4;
    }

    // 1. Offset-table form: cmp wIdx,#N; b.hi; ldrsw xT,[xRb,xIdx,lsl #2]; add x18,xT,xRb; br x18
    if let Some((add_idx, &(_, add_w))) = ctx
        .iter()
        .enumerate()
        .rev()
        .find(|&(_, &(_, w))| (w & 0xFFE0_FC1F) == 0x8B00_0012)
    {
        let rn = (add_w >> 5) & 31;
        let rm = (add_w >> 16) & 31;
        let candidates = [(rn, rm), (rm, rn)];
        for (t_reg, rb) in candidates {
            let ld_found = ctx[..add_idx].iter().enumerate().rev().find(|&(_, &(_, w))| {
                // LDRSW xT, [xRb, xIdx, (lsl|uxtw|sxtw) #2]
                (w & 0xFFE0_1C00) == 0xB8A0_1800
                    && matches!((w >> 13) & 7, 2 | 3 | 6)
                    && (w & 31) == t_reg
                    && ((w >> 5) & 31) == rb
            });
            if let Some((ld_pos, &(ld_addr, ld_w))) = ld_found {
                let mut idx_reg = (ld_w >> 16) & 31;
                let mut changed = false;
                let mut count_opt: Option<usize> = None;
                for i in (0..ld_pos).rev() {
                    let (_, pw) = ctx[i];
                    if let Some((dst, src)) = decode_mov_w(pw) {
                        if dst == idx_reg {
                            idx_reg = src;
                            continue;
                        }
                    }
                    if let Some((crn, _is64, _imm)) = decode_cmp_imm(pw) {
                        if crn == idx_reg {
                            if let Some(g) = guarded_count_words(&ctx, i, ld_pos) {
                                count_opt = Some(g);
                                break;
                            }
                            continue;
                        }
                    }
                    if word_writes_reg(pw, idx_reg) || (is_bl(pw) && idx_reg <= 18) {
                        changed = true;
                    }
                }
                if let (Some(count), false) = (count_opt, changed) {
                    if count > 0 && count <= 4096 {
                        // Resolve table base xRb via ADD xRb, xRb, #lo + ADRP xRb, page
                        let mut lo_opt: Option<u32> = None;
                        let mut page_opt: Option<i64> = None;
                        let search_lo = func_lo.max(ld_addr.saturating_sub(256 * 4));
                        let mut p = ld_addr;
                        while p > search_lo {
                            p -= 4;
                            let pw = u32::from_le_bytes(img[p as usize..p as usize + 4].try_into().unwrap());
                            if !word_writes_reg(pw, rb) {
                                continue;
                            }
                            if lo_opt.is_none() {
                                if let Some((rd, rn2, true, imm)) = decode_add_imm(pw) {
                                    if rd == rb && rn2 == rb {
                                        lo_opt = Some(imm);
                                        continue;
                                    }
                                }
                            } else if let Some((rd, pg)) = decode_adrp_imm(pw, p as i64) {
                                if rd == rb {
                                    page_opt = Some(pg);
                                    break;
                                }
                            }
                            break;
                        }
                        if let (Some(lo), Some(page)) = (lo_opt, page_opt) {
                            let tb = page + lo as i64;
                            if tb >= 0
                                && (tb as usize)
                                    .checked_add(count * 4)
                                    .map_or(false, |end| end <= img.len())
                            {
                                let mut targets = Vec::with_capacity(count);
                                let mut all_ok = true;
                                for i in 0..count {
                                    let off_pos = (tb as usize) + i * 4;
                                    let delta = i32::from_le_bytes(
                                        img[off_pos..off_pos + 4].try_into().unwrap(),
                                    );
                                    let tgt = tb + delta as i64;
                                    if tgt < func_lo as i64 || tgt >= func_hi as i64 || (tgt & 3) != 0 {
                                        all_ok = false;
                                        break;
                                    }
                                    targets.push(tgt);
                                }
                                if all_ok && !targets.is_empty() {
                                    return Some(BrX18Kind::JumpTable(targets));
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // 2. Byte/halfword ADR + ADD lsl #2 + BR x18 jump table (site_br)
    let base_opt = ctx
        .iter()
        .rev()
        .find_map(|&(pa, pw)| decode_adr_imm(pw, pa as i64).filter(|&(rd, _)| rd == 18).map(|(_, b)| b));
    if let Some(base) = base_opt {
        let add_idx_opt = ctx.iter().rev().find_map(|&(_, pw)| {
            if (pw & 0xFFE0_FFFF) == 0x8B00_0A52 {
                // ADD x18, x18, xRm, lsl #2
                Some((pw >> 16) & 31)
            } else if (pw & 0xFFE0_1FFF) == 0x8B20_0A52 && matches!((pw >> 13) & 7, 2 | 3 | 6 | 7) {
                // ADD x18, x18, wRm/xRm, (uxtw|uxtx|sxtw|sxtx) #2
                Some((pw >> 16) & 31)
            } else {
                None
            }
        });
        if let Some(idx_reg) = add_idx_opt {
            let mut width: Option<usize> = None;
            for &(_, pw) in ctx.iter().rev() {
                let rd = pw & 31;
                if rd != idx_reg {
                    continue;
                }
                // LDRB / LDRSB (unsigned imm or reg-offset)
                if (pw & 0xFFC0_0000) == 0x3940_0000
                    || (pw & 0xFFE0_0C00) == 0x3860_0800
                    || (pw & 0xFF80_0000) == 0x3980_0000
                    || (pw & 0xFFA0_0C00) == 0x38A0_0800
                {
                    width = Some(256);
                    break;
                }
                // LDRH / LDRSH (unsigned imm or reg-offset)
                if (pw & 0xFFC0_0000) == 0x7940_0000
                    || (pw & 0xFFE0_0C00) == 0x7860_0800
                    || (pw & 0xFF80_0000) == 0x7980_0000
                    || (pw & 0xFFA0_0C00) == 0x78A0_0800
                {
                    width = Some(65536);
                    break;
                }
            }
            if let Some(w_max) = width {
                // Check for a tightening cmp wIdx, #N guard if present
                let guarded_n = if ctx.is_empty() {
                    None
                } else {
                    ctx.iter().enumerate().rev().find_map(|(i, &(_, pw))| {
                        let (crn, _, _) = decode_cmp_imm(pw)?;
                        if crn == idx_reg {
                            guarded_count_words(&ctx, i, ctx.len() - 1)
                        } else {
                            None
                        }
                    })
                };
                let count = guarded_n.unwrap_or(w_max).min(w_max);
                if count > 0
                    && (base & 3) == 0
                    && base >= func_lo as i64
                    && base.checked_add((count as i64) * 4).map_or(false, |e| e <= func_hi as i64)
                {
                    return Some(BrX18Kind::JumpBase { base, count });
                }
            }
        }
    }

    // 3. Proven indirect tail call (matches patch_nso.py:tail_call_at_end & tail_call_padded)
    let is_end = addr.saturating_add(4) == func_hi;
    let is_padded = if !is_end && addr.saturating_add(4) < func_hi {
        let mut p = addr + 4;
        let mut ok = true;
        while p + 4 <= func_hi && (p as usize) + 4 <= img.len() {
            let pw = u32::from_le_bytes(img[p as usize..p as usize + 4].try_into().unwrap());
            if pw != NOP && pw != 0 {
                ok = false;
                break;
            }
            p += 4;
        }
        ok
    } else {
        false
    };
    if is_end || is_padded {
        let mut p = addr;
        while p > func_lo {
            p -= 4;
            if (p as usize) + 4 > img.len() {
                break;
            }
            let pw = u32::from_le_bytes(img[p as usize..p as usize + 4].try_into().unwrap());
            if !word_writes_reg(pw, 18) {
                continue;
            }
            if is_plain_ldr_x18(pw) || (is_padded && is_plain_ldp_x18(pw)) {
                return Some(BrX18Kind::TailCall);
            }
            break;
        }
    }

    None
}

// ---------- Exclusive window validation & split/retry helpers (port of patch_nso.py:1027-1212) ----------

fn check_window_branches(seg: &[(u32, u32)]) -> Result<()> {
    if seg.is_empty() {
        return Ok(());
    }
    if !seg.iter().any(|&(_, w)| is_uncond_b(w)) {
        return Ok(());
    }
    for pair in seg.windows(2) {
        if pair[1].0 != pair[0].0.saturating_add(4) {
            bail!(
                "noncontiguous exclusive window at {:#x} -> {:#x}",
                pair[0].0,
                pair[1].0
            );
        }
    }
    let by_addr: HashMap<u32, u32> = seg.iter().copied().collect();
    let mut pending: Vec<(u32, bool)> = vec![(seg[0].0, false)];
    let mut seen: HashSet<(u32, bool)> = HashSet::new();
    while let Some((addr, mut live)) = pending.pop() {
        let Some(&w) = by_addr.get(&addr) else {
            if live {
                bail!("branch leaves exclusive window with live reservation at {addr:#x}");
            }
            continue;
        };
        if !seen.insert((addr, live)) {
            continue;
        }
        if is_excl_load(w) {
            live = true;
        } else if is_excl_store(w) || is_clrex(w) {
            live = false;
        }
        if let Some((bkind, tgt)) = decode_direct_branch(w, addr as i64) {
            if let Ok(tgt32) = u32::try_from(tgt) {
                if bkind == 0 {
                    pending.push((tgt32, live));
                } else {
                    pending.push((tgt32, live));
                    pending.push((addr.saturating_add(4), live));
                }
            } else if live {
                bail!("branch target out of u32 range with live reservation at {addr:#x}");
            }
        } else {
            pending.push((addr.saturating_add(4), live));
        }
    }
    Ok(())
}

/// Result of `split_window`: `(head, head_ft, tail)`.
type SplitWindowResult = (Vec<(u32, u32)>, Option<i64>, Vec<(u32, u32)>);

fn split_window(
    insl: &[(u32, u32)],
    i: usize,
    by_addr: &HashMap<u32, usize>,
    out_stores: &HashSet<u32>,
) -> Option<SplitWindowResult> {
    let (load_addr, load_w) = insl[i];
    let (load_kind, _) = excl_kind(load_w)?;
    let load_base = (load_w >> 5) & 31;
    let load_rt = load_w & 31;
    let mut k = i + 1;
    let mut branched = false;
    while k < insl.len() && k - i < 16 {
        if insl[k].0 != insl[k - 1].0.saturating_add(4) {
            return None;
        }
        let (addr, w) = insl[k];
        // Case 2: store-first compare-exchange (b.eq store; [b] clrex)
        if !branched && k - i <= 8 && (w & 0xFF00_001F) == 0x5400_0000 {
            if let Some((_, tgt)) = decode_direct_branch(w, addr as i64) {
                if let Ok(tgt32) = u32::try_from(tgt) {
                    if let Some(&pos) = by_addr.get(&tgt32) {
                        if pos + 1 < i {
                            let (st_addr, st_w) = insl[pos];
                            let (stat_addr, stat_w) = insl[pos + 1];
                            let st_kind = excl_kind(st_w);
                            let st_base = (st_w >> 5) & 31;
                            let st_rt = st_w & 31;
                            let st_rs = (st_w >> 16) & 31;
                            let stat_cbnz_ok = (stat_w & 0x7F00_0000) == 0x3500_0000
                                && (stat_w & 31) == st_rs
                                && decode_direct_branch(stat_w, stat_addr as i64)
                                    .map_or(false, |(_, t)| t == load_addr as i64);
                            if stat_addr == st_addr.saturating_add(4)
                                && st_kind == Some((load_kind, false))
                                && st_base == load_base
                                && ((load_rt == st_rt) || ((w >> 31) == 0))
                                && stat_cbnz_ok
                                && k + 1 < insl.len()
                                && insl[k + 1].0 == addr.saturating_add(4)
                            {
                                let mut end_w = insl[k + 1].1;
                                if is_uncond_b(end_w) {
                                    end_w = decode_direct_branch(end_w, insl[k + 1].0 as i64)
                                        .and_then(|(_, t)| u32::try_from(t).ok())
                                        .and_then(|t32| by_addr.get(&t32).copied())
                                        .map(|q| insl[q].1)
                                        .unwrap_or(0);
                                }
                                if is_clrex(end_w) {
                                    if out_stores.contains(&st_addr) {
                                        return None;
                                    }
                                    if pos > 0
                                        && insl[pos - 1].0.saturating_add(4) == st_addr
                                        && is_terminator(insl[pos - 1].1)
                                    {
                                        return Some((
                                            insl[i..=k].to_vec(),
                                            Some(addr as i64 + 4),
                                            vec![insl[pos], insl[pos + 1]],
                                        ));
                                    }
                                    return None;
                                }
                            }
                        }
                    }
                }
            }
        }
        // Case 1: unconditional B over an unrelated block to a contiguous store-exclusive tail
        if is_uncond_b(w) {
            let tgt = decode_direct_branch(w, addr as i64)?.1;
            let tgt32 = u32::try_from(tgt).ok()?;
            let &pos = by_addr.get(&tgt32)?;
            if pos == 0 || pos == k + 1 || (pos >= i && pos <= k) {
                return None;
            }
            if insl[pos - 1].0.saturating_add(4) != insl[pos].0 || !is_terminator(insl[pos - 1].1) {
                return None;
            }
            let mut j = pos;
            while j < insl.len() && (k - i + 1) + (j - pos) < 16 {
                if j > pos && insl[j].0 != insl[j - 1].0.saturating_add(4) {
                    return None;
                }
                let wj = insl[j].1;
                if is_excl_store(wj) {
                    if j + 1 < insl.len()
                        && insl[j + 1].0 == insl[j].0.saturating_add(4)
                        && (insl[j + 1].1 & 0x7E00_0000) == 0x3400_0000
                    {
                        j += 1;
                    }
                    let seg1 = insl[i..=k].to_vec();
                    let seg2 = insl[pos..=j].to_vec();
                    let s1_addrs: HashSet<u32> = seg1.iter().map(|&(a, _)| a).collect();
                    if seg2.iter().any(|&(a, _)| s1_addrs.contains(&a)) {
                        return None;
                    }
                    return Some((seg1, None, seg2));
                }
                if is_excl_load(wj)
                    || is_clrex(wj)
                    || is_uncond_b(wj)
                    || is_ret_like(wj)
                    || is_bl(wj)
                    || is_br_or_blr_like(wj)
                    || is_udf_brk_hlt(wj)
                    || is_svc(wj)
                {
                    return None;
                }
                j += 1;
            }
            return None;
        }
        if is_excl_store(w)
            || is_excl_load(w)
            || is_clrex(w)
            || is_ret_like(w)
            || is_bl(w)
            || is_br_or_blr_like(w)
            || is_udf_brk_hlt(w)
            || is_svc(w)
        {
            return None;
        }
        if decode_direct_branch(w, addr as i64).is_some() {
            branched = true;
        }
        k += 1;
    }
    None
}

fn retry_block(insl: &[(u32, u32)], k: usize, wseg: &[(u32, u32)]) -> Option<(Vec<(u32, u32)>, Vec<(u32, u32)>)> {
    let (br_addr, br_w) = insl[k];
    let (_, tgt) = decode_direct_branch(br_w, br_addr as i64)?;
    let tgt32 = u32::try_from(tgt).ok()?;
    let idx = wseg.iter().position(|&(a, _)| a == tgt32)?;
    let tail = &wseg[idx..];
    if tail.is_empty() || !is_excl_store(tail[0].1) {
        return None;
    }
    let lo = k.saturating_sub(8);
    for p in (lo..k).rev() {
        let (_, q) = insl[p];
        if is_excl_load(q) {
            return Some((insl[p..=k].to_vec(), tail.to_vec()));
        }
        if decode_direct_branch(q, insl[p].0 as i64).is_some()
            || is_bl(q)
            || is_br_or_blr_like(q)
            || is_ret_like(q)
            || is_excl_store(q)
        {
            return None;
        }
    }
    None
}

// ---------- Patch Area Emitter ----------

struct PatchEmitter {
    front: Vec<u8>,
    back: Vec<u8>,
    patch_off: i64,
    back_off: i64,
    key_page_off: i64,
    two: bool,
    split: u32,
    use_back: bool,
    gates: Vec<(u64, &'static str, i32, u32)>, // (ret_off, kind, arg, orig_off)
    slot_refs: usize,
}

impl PatchEmitter {
    fn new(patch_off: i64, back_off: i64, key_page_off: i64, two: bool, split: u32) -> Self {
        Self {
            front: Vec::with_capacity(64 * 1024),
            back: Vec::new(),
            patch_off,
            back_off,
            key_page_off,
            two,
            split,
            use_back: false,
            gates: Vec::new(),
            slot_refs: 0,
        }
    }

    fn use_area(&mut self, site_addr: u32) {
        self.use_back = self.two && site_addr >= self.split;
    }

    fn here(&self) -> i64 {
        if self.use_back {
            self.back_off + self.back.len() as i64
        } else {
            self.patch_off + self.front.len() as i64
        }
    }

    fn emit(&mut self, w: u32) {
        let b = w.to_le_bytes();
        if self.use_back {
            self.back.extend_from_slice(&b);
        } else {
            self.front.extend_from_slice(&b);
        }
    }

    fn emit_key_addr(&mut self, reg: u32, key_idx: u32) -> Result<()> {
        self.slot_refs += 1;
        let pc = self.here();
        self.emit(enc_adrp(reg, pc, self.key_page_off)?);
        self.emit(enc_ldrx(reg, reg, key_idx));
        Ok(())
    }

    fn emit_slot_addr(&mut self, base: u32, key_reg: u32, key_idx: u32) -> Result<()> {
        self.emit_key_addr(key_reg, key_idx)?;
        self.emit(enc_addr(base, base, key_reg));
        Ok(())
    }

    fn emit_gate_call(&mut self) -> Result<()> {
        self.emit(enc_mrs_tpidrro(30));
        self.emit_slot_addr(30, 29, KEY_KGATE)?;
        self.emit(enc_ldrx(30, 30, 0));
        self.emit(enc_ldrx(29, 31, 0));
        Ok(())
    }

    fn emit_fast_gate_call(&mut self, kind_id: u32, arg: u32) -> Result<()> {
        let packed = ((kind_id & 0xFF) << 24) | (arg & 0xFF_FFFF);
        self.emit(enc_mrs_tpidrro(30));
        self.emit_slot_addr(30, 16, KEY_KGATE)?;
        self.emit(enc_ldrx(30, 30, 0));
        self.emit(enc_addi(30, 30, 4, 1)); // +0x4000 -> _dm_fast_gate_stubs
        self.emit(enc_movz64(16, packed & 0xFFFF, 0));
        if (packed >> 16) != 0 {
            self.emit(enc_movk64(16, (packed >> 16) & 0xFFFF, 1));
        }
        self.emit(enc_blr(30));
        Ok(())
    }

    fn site_slot_copy(&mut self, addr: u32, src_key: u32, dst_key: u32) -> Result<i64> {
        let start = self.here();
        self.emit(enc_stp(16, 17, 31, -16));
        self.emit(enc_stur(15, 31, -24));
        self.emit(enc_mrs_tpidrro(16));
        self.emit_slot_addr(16, 17, src_key)?;
        self.emit(enc_ldrx(15, 16, 0));
        self.emit(enc_mrs_tpidrro(16));
        self.emit_slot_addr(16, 17, dst_key)?;
        self.emit(enc_strx(15, 16, 0));
        self.emit(enc_ldur(15, 31, -24));
        self.emit(enc_ldp(16, 17, 31, -16));
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_sysreg_read(&mut self, addr: u32, rd: u32, key_idx: u32) -> Result<i64> {
        if rd == 18 {
            return self.site_slot_copy(addr, key_idx, KEY_K18);
        }
        if rd == 31 {
            let start = self.here();
            let pc = self.here();
            self.emit(enc_b(pc, addr as i64 + 4)?);
            return Ok(start);
        }
        let tmp = if rd != 16 { 16 } else { 17 };
        let start = self.here();
        self.emit(enc_stur(tmp, 31, -16));
        self.emit(enc_mrs_tpidrro(rd));
        self.emit_slot_addr(rd, tmp, key_idx)?;
        self.emit(enc_ldrx(rd, rd, 0));
        self.emit(enc_ldur(tmp, 31, -16));
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_tpidr_write(&mut self, addr: u32, rn: u32) -> Result<i64> {
        if rn == 18 {
            return self.site_slot_copy(addr, KEY_K18, KEY_KTLS);
        }
        let t = pick_one_scratch(1u32 << rn);
        let tmp = if rn != 16 && t != 16 { 16 } else { 17 };
        let start = self.here();
        self.emit(enc_stur(t, 31, -16));
        self.emit(enc_stur(tmp, 31, -24));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, tmp, KEY_KTLS)?;
        self.emit(enc_strx(rn, t, 0));
        self.emit(enc_ldur(tmp, 31, -24));
        self.emit(enc_ldur(t, 31, -16));
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_ctr_el0(&mut self, addr: u32, rd: u32) -> Result<i64> {
        // Switch Cortex-A57 CTR_EL0 = 0x84448004
        const CTR_VAL: u32 = 0x8444_8004;
        let start = self.here();
        if rd == 18 {
            self.emit(enc_stp(16, 17, 31, -16));
            self.emit(enc_stur(15, 31, -24));
            self.emit(enc_movz64(15, CTR_VAL & 0xFFFF, 0));
            self.emit(enc_movk64(15, CTR_VAL >> 16, 1));
            self.emit(enc_mrs_tpidrro(16));
            self.emit_slot_addr(16, 17, KEY_K18)?;
            self.emit(enc_strx(15, 16, 0));
            self.emit(enc_ldur(15, 31, -24));
            self.emit(enc_ldp(16, 17, 31, -16));
        } else if rd != 31 {
            self.emit(enc_movz64(rd, CTR_VAL & 0xFFFF, 0));
            self.emit(enc_movk64(rd, CTR_VAL >> 16, 1));
        }
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_fast_timer(&mut self, addr: u32, kind: &'static str, rd: u32) -> Result<i64> {
        let start = self.here();
        self.emit(enc_stp_pre(16, 17, 31, -32));
        self.emit(enc_stp(29, 30, 31, 16));
        self.emit(enc_mrs_tpidrro(16));
        self.emit_slot_addr(16, 17, KEY_KGATE)?;
        self.emit(enc_ldrx(16, 16, 0));
        self.emit(enc_and_align16k(17, 16));
        self.emit(enc_addi(17, 17, 8, 1)); // +0x8000 -> _dm_fast_cntfrq
        if kind != "cntfrq" {
            self.emit(enc_addi(17, 17, 4, 0)); // +0x8004 -> _dm_fast_cntpct
        }
        self.emit(enc_blr(17));
        let ret = self.here();
        match rd {
            18 => {
                self.emit(enc_mrs_tpidrro(17));
                self.emit_slot_addr(17, 30, KEY_K18)?;
                self.emit(enc_strx(16, 17, 0));
            }
            16 => self.emit(enc_strx(16, 31, 0)),
            17 => self.emit(enc_strx(16, 31, 1)),
            29 => self.emit(enc_strx(16, 31, 2)),
            30 => self.emit(enc_strx(16, 31, 3)),
            31 => {}
            _ => self.emit(enc_movx(rd, 16)),
        }
        self.emit(enc_ldp(29, 30, 31, 16));
        self.emit(enc_ldp_post(16, 17, 31, 32));
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        self.gates.push((ret as u64, kind, rd as i32, addr));
        Ok(start)
    }

    fn site_svc(&mut self, addr: u32, imm: u32) -> Result<i64> {
        let is_fast = matches!(imm, 0x0C | 0x0E | 0x10 | 0x1E | 0x25 | 0x27 | 0x29);
        let start = self.here();
        if is_fast {
            self.emit(enc_stp_pre(16, 17, 31, -32));
            self.emit(enc_stp(29, 30, 31, 16));
            self.emit_fast_gate_call(GATE_KIND_SVC, imm)?;
            let ret = self.here();
            self.emit(enc_ldp(29, 30, 31, 16));
            self.emit(enc_ldp_post(16, 17, 31, 32));
            let pc = self.here();
            self.emit(enc_b(pc, addr as i64 + 4)?);
            self.gates.push((ret as u64, "svc", imm as i32, addr));
        } else {
            self.emit(enc_stp_pre(29, 30, 31, -16));
            self.emit_gate_call()?;
            self.emit(enc_blr(30));
            let ret = self.here();
            self.emit(enc_ldp_post(29, 30, 31, 16));
            let pc = self.here();
            self.emit(enc_b(pc, addr as i64 + 4)?);
            self.gates.push((ret as u64, "svc", imm as i32, addr));
        }
        Ok(start)
    }

    fn site_obs(&mut self, addr: u32, oid: i32, orig_word: u32) -> Result<i64> {
        let start = self.here();
        if (0..=0xFF_FFFF).contains(&oid) {
            self.emit(enc_stp_pre(16, 17, 31, -32));
            self.emit(enc_stp(29, 30, 31, 16));
            self.emit_fast_gate_call(GATE_KIND_OBS, oid as u32)?;
            let ret = self.here();
            self.emit(enc_ldp(29, 30, 31, 16));
            self.emit(enc_ldp_post(16, 17, 31, 32));
            self.emit(orig_word);
            let pc = self.here();
            self.emit(enc_b(pc, addr as i64 + 4)?);
            self.gates.push((ret as u64, "obs", oid, addr));
        } else {
            self.emit(enc_stp_pre(29, 30, 31, -16));
            self.emit_gate_call()?;
            self.emit(enc_blr(30));
            let ret = self.here();
            self.emit(enc_ldp_post(29, 30, 31, 16));
            self.emit(orig_word);
            let pc = self.here();
            self.emit(enc_b(pc, addr as i64 + 4)?);
            self.gates.push((ret as u64, "obs", oid, addr));
        }
        Ok(start)
    }

    fn site_sp_align(&mut self, addr: u32, n: u32, _orig_word: u32) -> Result<i64> {
        let (s, t) = pick_two_scratch(1u32 << n);
        let start = self.here();
        // Round xN up to 16 bytes into scratch register xS so the caller's xN is preserved.
        self.emit(enc_stp(s, t, 31, -16));
        self.emit(enc_addi(t, 31, 0, 0)); // mov xT, sp
        self.emit(enc_addi(s, n, 15, 0)); // add xS, xN, #15
        self.emit(0x927C_EC00 | (s << 5) | s); // and xS, xS, #~15
        self.emit(0xCB20_63FF | (s << 16)); // sub sp, sp, xS
        self.emit(enc_ldp(s, t, t, -16));
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_pcrel_adr(&mut self, addr: u32, w: u32) -> Result<i64> {
        let is_adrp = (w & 0x8000_0000) != 0;
        let immlo = (w >> 29) & 3;
        let immhi = (w >> 5) & 0x7_FFFF;
        let imm = sign_extend((immhi << 2) | immlo, 21);
        let tgt = if is_adrp {
            ((addr as i64) & !0xFFF) + (imm << 12)
        } else {
            (addr as i64) + imm
        };
        let (s, t) = pick_two_scratch(0);
        let start = self.here();
        self.emit(enc_stp(s, t, 31, -16));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, s, KEY_K18)?;
        let pc = self.here();
        self.emit(enc_adrp(s, pc, tgt)?);
        if !is_adrp {
            self.emit(enc_addi(s, s, (tgt & 0xFFF) as u32, 0));
        }
        self.emit(enc_strx(s, t, 0));
        self.emit(enc_ldp(s, t, 31, -16));
        let pc2 = self.here();
        self.emit(enc_b(pc2, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_pcrel_ldr_lit(&mut self, addr: u32, w: u32) -> Result<i64> {
        let opc = (w >> 30) & 3;
        let imm19 = sign_extend((w >> 5) & 0x7_FFFF, 19) << 2;
        let tgt = (addr as i64) + imm19;
        let (s, t) = pick_two_scratch(0);
        let start = self.here();
        self.emit(enc_stp(s, t, 31, -16));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, s, KEY_K18)?;
        let pc = self.here();
        self.emit(enc_adrp(s, pc, tgt)?);
        self.emit(enc_addi(s, s, (tgt & 0xFFF) as u32, 0));
        match opc {
            0 => self.emit(enc_ldrw(s, s, 0)),
            1 => self.emit(enc_ldrx(s, s, 0)),
            2 => self.emit(enc_ldrsw(s, s, 0)),
            _ => bail!("invalid literal LDR opc {opc} at {addr:#x}"),
        }
        self.emit(enc_strx(s, t, 0));
        self.emit(enc_ldp(s, t, 31, -16));
        let pc2 = self.here();
        self.emit(enc_b(pc2, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_cond(&mut self, addr: u32, w: u32) -> Result<i64> {
        let (kind, tgt) = decode_direct_branch(w, addr as i64)
            .ok_or_else(|| anyhow!("site_cond called on non-branch at {addr:#x}"))?;
        let (s, t) = pick_two_scratch(regs_used_mask(w));
        let start = self.here();
        self.emit(enc_stp(s, t, 31, -16));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, s, KEY_K18)?;
        self.emit(enc_ldrx(s, t, 0));
        let br_pc = self.here();
        let taken = br_pc + 12;
        let nw = if kind == 2 {
            // CBZ/CBNZ: imm19 in [23:5], Rt in [4:0]
            let off = ((taken - br_pc) >> 2) as u32;
            (w & 0xFF00_0000) | ((off & 0x7_FFFF) << 5) | s
        } else {
            // TBZ/TBNZ: imm14 in [18:5], Rt in [4:0]
            let off = ((taken - br_pc) >> 2) as u32;
            (w & 0xFFF8_0000) | ((off & 0x3FFF) << 5) | s
        };
        self.emit(nw);
        self.emit(enc_ldp(s, t, 31, -16));
        let pc_ft = self.here();
        self.emit(enc_b(pc_ft, addr as i64 + 4)?);
        self.emit(enc_ldp(s, t, 31, -16));
        let pc_tk = self.here();
        self.emit(enc_b(pc_tk, tgt)?);
        Ok(start)
    }

    fn site_blr(&mut self, addr: u32) -> Result<i64> {
        let start = self.here();
        self.emit(enc_mrs_tpidrro(16));
        self.emit_slot_addr(16, 17, KEY_K18)?;
        self.emit(enc_ldrx(16, 16, 0));
        let ret = addr as i64 + 4;
        let pc = self.here();
        self.emit(enc_adrp(30, pc, ret)?);
        self.emit(enc_addi(30, 30, (ret & 0xFFF) as u32, 0));
        self.emit(enc_br(16));
        Ok(start)
    }

    fn site_br(&mut self, base: i64, count: usize) -> Result<i64> {
        // Save x16/x17 to red zone so live temporaries across the jump table survive.
        let start = self.here();
        self.emit(enc_stur(16, 31, -16));
        self.emit(enc_stur(17, 31, -24));
        self.emit(enc_mrs_tpidrro(16));
        self.emit_slot_addr(16, 17, KEY_K18)?;
        self.emit(enc_ldrx(16, 16, 0));
        self.emit(enc_ldur(17, 31, -24));
        let padbase = start + 4 * 24;
        let delta = padbase - base;
        let neg = delta < 0;
        let dl = delta.unsigned_abs();
        let mut hi = dl >> 12;
        let lo = (dl & 0xFFF) as u32;
        let mut ops: Vec<u32> = Vec::new();
        while hi > 0 {
            let h = hi.min(0xFFF) as u32;
            ops.push(if neg {
                enc_subi(16, 16, h, 1)
            } else {
                enc_addi(16, 16, h, 1)
            });
            hi -= h as u64;
        }
        if lo != 0 {
            ops.push(if neg {
                enc_subi(16, 16, lo, 0)
            } else {
                enc_addi(16, 16, lo, 0)
            });
        }
        if ops.len() > 12 {
            bail!("site_br: delta {delta:#x} exceeds 12 add/sub instructions");
        }
        for op in ops {
            self.emit(op);
        }
        self.emit(enc_br(16));
        while self.here() < padbase {
            self.emit(NOP);
        }
        let tails = padbase + 4 * (count as i64);
        for i in 0..count {
            let pc = self.here();
            self.emit(enc_b(pc, tails + 8 * (i as i64))?);
        }
        for i in 0..count {
            self.emit(enc_ldur(16, 31, -16));
            let pc = self.here();
            self.emit(enc_b(pc, base + 4 * (i as i64))?);
        }
        Ok(start)
    }

    fn site_br_tab(&mut self, targets: &[i64]) -> Result<i64> {
        let start = self.here();
        self.emit(enc_stur(16, 31, -16));
        self.emit(enc_stur(17, 31, -24));
        self.emit(enc_mrs_tpidrro(16));
        self.emit_slot_addr(16, 17, KEY_K18)?;
        self.emit(enc_ldrx(16, 16, 0));
        let mut uniq: Vec<i64> = targets.to_vec();
        uniq.sort_unstable();
        uniq.dedup();
        let pads = self.here() + 4 * (4 * (uniq.len() as i64) + 1);
        for (k, &t) in uniq.iter().enumerate() {
            let pc0 = self.here();
            self.emit(enc_adrp(17, pc0, t)?);
            self.emit(enc_addi(17, 17, (t & 0xFFF) as u32, 0));
            self.emit(enc_cmpr(16, 17));
            let pc3 = self.here();
            self.emit(enc_beq(pc3, pads + 12 * (k as i64))?);
        }
        self.emit(enc_brk(0x18));
        for &t in &uniq {
            self.emit(enc_ldur(16, 31, -16));
            self.emit(enc_ldur(17, 31, -24));
            let pc = self.here();
            self.emit(enc_b(pc, t)?);
        }
        Ok(start)
    }

    fn site_br_call(&mut self) -> Result<i64> {
        let start = self.here();
        self.emit(enc_mrs_tpidrro(16));
        self.emit_slot_addr(16, 17, KEY_K18)?;
        self.emit(enc_ldrx(16, 16, 0));
        self.emit(enc_br(16));
        Ok(start)
    }

    fn site_sp(&mut self, addr: u32, w: u32) -> Result<i64> {
        let (s, t) = pick_two_scratch(regs_used_mask(w));
        let start = self.here();
        self.emit(enc_stp(s, t, 31, -16));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, s, KEY_K18)?;
        self.emit(enc_ldrx(s, t, 0));
        self.emit(enc_addi(t, 31, 0, 0)); // mov xT, sp
        self.emit(subst_r18(w, s));
        self.emit(enc_ldp(s, t, t, -16));
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_plain(&mut self, addr: u32, w: u32) -> Result<i64> {
        let (s, t) = pick_two_scratch(regs_used_mask(w));
        let dlt = sp_writeback_delta(w);
        let save = if dlt < 0 {
            // Keep the saved (s, t) pair strictly below any pre/post-index SP writeback.
            ((dlt.checked_sub(32).ok_or_else(|| {
                anyhow!("site_plain: sp writeback delta {dlt} overflow at {addr:#x}")
            })?) & !15)
                .min(-112)
        } else {
            -16
        };
        let restore = save
            .checked_sub(dlt)
            .ok_or_else(|| anyhow!("site_plain: sp restore offset overflow at {addr:#x}"))?;
        if !(-512..=504).contains(&save)
            || !(-512..=504).contains(&restore)
            || (save & 7) != 0
            || (restore & 7) != 0
        {
            bail!(
                "site_plain: sp writeback delta {dlt} at {addr:#x} out of STP/LDP imm7 range (save={save}, restore={restore})"
            );
        }
        let readonly = insn_readonly_x18(w);
        let start = self.here();
        self.emit(enc_stp(s, t, 31, save));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, s, KEY_K18)?;
        self.emit(enc_ldrx(s, t, 0));
        self.emit(subst_r18(w, s));
        if !readonly {
            self.emit(enc_strx(s, t, 0));
        }
        self.emit(enc_ldp(s, t, 31, restore));
        let pc = self.here();
        self.emit(enc_b(pc, addr as i64 + 4)?);
        Ok(start)
    }

    fn site_window(&mut self, seg: &[(u32, u32)]) -> Result<i64> {
        check_window_branches(seg)?;
        let mut used = 0u32;
        for &(_, w) in seg {
            used |= regs_used_mask(w);
        }
        let (s, t) = pick_two_scratch(used);
        let lo = seg[0].0 as i64;
        let hi = seg[seg.len() - 1].0 as i64 + 4;
        let start = self.here();
        self.emit(enc_stp(s, t, 31, -16));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, s, KEY_K18)?;
        self.emit(enc_ldrx(s, t, 0));

        let copy0 = self.here();
        let n = seg.len() as i64;
        // Fall-through stub sits right at copy0 + 4*n (16 bytes); external exits start at copy0 + 4*n + 16.
        let exits = copy0 + 4 * n + 16;
        let mut ex_targets: Vec<i64> = Vec::new();
        let mut words: Vec<u32> = Vec::with_capacity(seg.len());

        for (k, &(addr, orig_w)) in seg.iter().enumerate() {
            let mut w = if has_r18(orig_w) {
                subst_r18(orig_w, s)
            } else {
                orig_w
            };
            let pc = copy0 + 4 * (k as i64);
            if let Some((bkind, tgt)) = decode_direct_branch(orig_w, addr as i64) {
                let newt = if tgt >= lo && tgt < hi {
                    copy0 + (tgt - lo)
                } else {
                    let idx = if let Some(pos) = ex_targets.iter().position(|&x| x == tgt) {
                        pos
                    } else {
                        ex_targets.push(tgt);
                        ex_targets.len() - 1
                    };
                    exits + 16 * (idx as i64)
                };
                w = reencode_direct_branch(w, bkind, pc, newt)?;
            } else if (orig_w & 0x9F00_0000) == 0x9000_0000 {
                // ADRP inside window
                let rd = orig_w & 31;
                let immlo = (orig_w >> 29) & 3;
                let immhi = (orig_w >> 5) & 0x7_FFFF;
                let imm = sign_extend((immhi << 2) | immlo, 21);
                let tgt = ((addr as i64) & !0xFFF) + (imm << 12);
                w = enc_adrp(if rd == 18 { s } else { rd }, pc, tgt)?;
            } else if (orig_w & 0x9F00_0000) == 0x1000_0000 {
                bail!("site_window: unrelocated ADR instruction {orig_w:#010x} at {addr:#x}");
            } else if (orig_w & 0x3B00_0000) == 0x1800_0000 {
                bail!("site_window: unrelocated literal LDR instruction {orig_w:#010x} at {addr:#x}");
            } else if is_bl(orig_w) || is_br_or_blr_like(orig_w) || is_ret_like(orig_w) || is_svc(orig_w) {
                bail!("site_window: forbidden control-flow instruction {orig_w:#010x} at {addr:#x}");
            }
            words.push(w);
        }
        for w in words {
            self.emit(w);
        }
        // Emit fall-through stub FIRST, then external exit stubs
        for tgt in std::iter::once(hi).chain(ex_targets.into_iter()) {
            self.emit(enc_strx(s, t, 0));
            self.emit(enc_ldp(s, t, 31, -16));
            let bpc = self.here();
            self.emit(enc_b(bpc, tgt)?);
            self.emit(NOP);
        }
        Ok(start)
    }

    fn site_retry_window(&mut self, parts: &[(&[(u32, u32)], Option<i64>)]) -> Result<i64> {
        let mut used = 0u32;
        for &(seg, _) in parts {
            for &(_, w) in seg {
                used |= regs_used_mask(w);
            }
        }
        let (s, t) = pick_two_scratch(used);
        let start = self.here();
        self.emit(enc_stp(s, t, 31, -16));
        self.emit(enc_mrs_tpidrro(t));
        self.emit_slot_addr(t, s, KEY_K18)?;
        self.emit(enc_ldrx(s, t, 0));

        let mut pos: HashMap<u32, i64> = HashMap::new();
        let mut at = self.here();
        for &(seg, ft) in parts {
            for &(addr, _) in seg {
                pos.insert(addr, at);
                at += 4;
            }
            if ft.is_some() {
                at += 16;
            }
        }
        let exits = at;
        let mut ex_targets: Vec<i64> = Vec::new();
        for &(seg, ft) in parts {
            for &(addr, orig_w) in seg {
                let mut w = if has_r18(orig_w) {
                    subst_r18(orig_w, s)
                } else {
                    orig_w
                };
                let pc = self.here();
                if let Some((bkind, tgt)) = decode_direct_branch(orig_w, addr as i64) {
                    let in_pos = u32::try_from(tgt).ok().and_then(|t32| pos.get(&t32).copied());
                    if bkind == 0 && in_pos.is_none() {
                        bail!("site_retry_window: unconditional B leaves split window at {addr:#x} -> {tgt:#x}");
                    }
                    let newt = if let Some(p) = in_pos {
                        p
                    } else {
                        let idx = if let Some(i) = ex_targets.iter().position(|&x| x == tgt) {
                            i
                        } else {
                            ex_targets.push(tgt);
                            ex_targets.len() - 1
                        };
                        exits + 16 * (idx as i64)
                    };
                    w = reencode_direct_branch(w, bkind, pc, newt)?;
                } else if (orig_w & 0x9F00_0000) == 0x9000_0000 {
                    let rd = orig_w & 31;
                    let immlo = (orig_w >> 29) & 3;
                    let immhi = (orig_w >> 5) & 0x7_FFFF;
                    let imm = sign_extend((immhi << 2) | immlo, 21);
                    let tgt = ((addr as i64) & !0xFFF) + (imm << 12);
                    w = enc_adrp(if rd == 18 { s } else { rd }, pc, tgt)?;
                } else if (orig_w & 0x9F00_0000) == 0x1000_0000
                    || (orig_w & 0x3B00_0000) == 0x1800_0000
                    || is_bl(orig_w)
                    || is_br_or_blr_like(orig_w)
                    || is_ret_like(orig_w)
                    || is_svc(orig_w)
                {
                    bail!("site_retry_window: forbidden instruction {orig_w:#010x} at {addr:#x}");
                }
                self.emit(w);
            }
            if let Some(ft_addr) = ft {
                self.emit(enc_strx(s, t, 0));
                self.emit(enc_ldp(s, t, 31, -16));
                let bpc = self.here();
                self.emit(enc_b(bpc, ft_addr)?);
                self.emit(NOP);
            }
        }
        for tgt in ex_targets {
            self.emit(enc_strx(s, t, 0));
            self.emit(enc_ldp(s, t, 31, -16));
            let bpc = self.here();
            self.emit(enc_b(bpc, tgt)?);
            self.emit(NOP);
        }
        Ok(start)
    }
}

// ---------- Rewriter Driver ----------

#[derive(Debug, Clone)]
pub struct RewriteResult {
    pub build_id: String,
    pub text_end: u32,
    pub patch_bytes: usize,
    pub gate_count: usize,
    pub cut_count: usize,
    pub is_ounce_sdk: bool,
    pub has_nvn: bool,
    pub has_vulkan: bool,
    pub has_opengl: bool,
}

fn parse_hex_exact(s: &str) -> Result<Vec<u8>> {
    let s = s.trim();
    if s.len() % 2 != 0 {
        bail!("odd hex length in cut: {}", s.len());
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let b = s.as_bytes();
    for i in (0..b.len()).step_by(2) {
        let hi = (b[i] as char)
            .to_digit(16)
            .ok_or_else(|| anyhow!("bad hex char in cut"))?;
        let lo = (b[i + 1] as char)
            .to_digit(16)
            .ok_or_else(|| anyhow!("bad hex char in cut"))?;
        out.push(((hi << 4) | lo) as u8);
    }
    Ok(out)
}

fn compute_layout(
    img_len: usize,
    text_end: u32,
    bss: u32,
    front_override: Option<usize>,
) -> Result<(bool, bool, usize, i64, usize, usize, usize, usize, u32)> {
    let data_end = img_len + bss as usize;
    let near_patch_off = (((data_end + 0x3FFF) & !0x3FFF) + 0x4000 + 0xFFFF) & !0xFFFF;
    let far = near_patch_off > 0x700_0000;
    let mut front = 0x200_0000usize;
    let big_text = far && (text_end as usize + front > 0x800_0000 - 0x10000);
    let two = big_text && (text_end as usize > 0x800_0000 - 0x10000);
    let mut back_min = 0usize;
    if two {
        let raw = (((data_end + 0x3FFF) & !0x3FFF) + 0x8000 + 0xFFFF) & !0xFFFF;
        back_min = raw.saturating_sub(0x800_0000) + 0x10_0000;
        let max_front = 0x800_0000usize
            .checked_sub(0x10_0000)
            .and_then(|v| v.checked_sub(back_min))
            .ok_or_else(|| {
                anyhow!("module too large for dual-area FAR layout (data_end={data_end:#x}, back_min={back_min:#x})")
            })?;
        front = front_override.unwrap_or_else(|| 0x100_0000usize.min(max_front & !0xFFFF));
    } else if big_text {
        let avail = (0x800_0000usize - 0x10000)
            .checked_sub(text_end as usize)
            .ok_or_else(|| anyhow!("text_end {text_end:#x} exceeds BIG_TEXT reach"))?;
        front = front_override.unwrap_or_else(|| avail & !0xFFFF);
    }
    let split = if two {
        (0x800_0000usize.saturating_sub(front).saturating_sub(0x10_0000)).max(back_min) as u32
    } else {
        0u32
    };

    if far {
        let file_image_len = (img_len + 0x3FFF) & !0x3FFF;
        let key_page_off = (data_end + 0x3FFF) & !0x3FFF;
        let image_size = key_page_off + 0x4000;
        let patch_off = -(front as i64);
        let back_off = if two {
            (key_page_off + 0x8000 + 0xFFFF) & !0xFFFF
        } else {
            0
        };
        Ok((
            far,
            two,
            front,
            patch_off,
            key_page_off,
            file_image_len,
            image_size,
            back_off,
            split,
        ))
    } else {
        let key_page_off = (data_end + 0x3FFF) & !0x3FFF;
        let patch_off = (((key_page_off + 0x4000) + 0xFFFF) & !0xFFFF) as i64;
        Ok((far, false, 0, patch_off, key_page_off, 0, 0, 0, 0))
    }
}

pub fn rewrite_module(
    src_path: &Path,
    out_dir: &Path,
    mod_name: &str,
    title_id: &str,
    bundled: Option<&BundledProfiles>,
) -> Result<RewriteResult> {
    let raw = fs::read(src_path).with_context(|| format!("read {}", src_path.display()))?;
    let loaded = load_nso_or_nro(&raw, mod_name)?;
    rewrite_loaded_module(loaded, out_dir, mod_name, title_id, bundled)
}

pub fn rewrite_loaded_module(
    loaded: LoadedModule,
    out_dir: &Path,
    mod_name: &str,
    title_id: &str,
    bundled: Option<&BundledProfiles>,
) -> Result<RewriteResult> {
    let build_id = loaded.build_id_hex16();
    let text_end = loaded.text_end();
    let ro_off = loaded.segments[1].0;
    let data_off = loaded.segments[2].0;
    let bss = loaded.bss;
    let is_nro = loaded.is_nro;

    let inspection = inspect_module_image(&loaded.image);
    if mod_name == "main" && !inspection.has_nvn && (inspection.has_vulkan || inspection.has_opengl)
    {
        bail!(
            "unsupported graphics API: module '{mod_name}' imports Vulkan/OpenGL without NVN (NX 18 requires NVN)"
        );
    }

    let mut base_img = loaded.image;
    let orig_text = base_img[..text_end as usize].to_vec();

    // Apply matching cuts from bundled_profiles.json
    let mut applied_cuts: Vec<(u64, String, String, String, bool)> = Vec::new();
    if let Some(bp) = bundled {
        for cut in bp.cuts_for_build(title_id, &build_id) {
            let off = cut.0 as usize;
            let ob = parse_hex_exact(&cut.1)?;
            let nb = parse_hex_exact(&cut.2)?;
            if ob.len() != nb.len() || off.checked_add(ob.len()).map_or(true, |end| end > base_img.len()) {
                continue;
            }
            if base_img[off..off + ob.len()] == ob[..] {
                base_img[off..off + nb.len()].copy_from_slice(&nb);
                applied_cuts.push((cut.0, cut.1, cut.2, cut.3, cut.4));
            }
        }
    }

    let obs_rows: Vec<BundledObsRow> = bundled
        .map(|bp| bp.obs_for_build(title_id, &build_id))
        .unwrap_or_default();
    let caps: Vec<String> = if mod_name == "main" {
        bundled
            .map(|bp| bp.capabilities_for_build(title_id, &build_id))
            .unwrap_or_default()
    } else {
        Vec::new()
    };

    // Retry once with grown FRONT if BIG_TEXT patch area overflows initial FRONT
    let base_len = base_img.len();
    let mut front_override: Option<usize> = None;
    for attempt in 0..2 {
        let (far, two, front, patch_off, key_page_off, file_image_len, mut image_size, back_off, split) =
            compute_layout(base_len, text_end, bss, front_override)?;

        let mut img = if !far || attempt == 1 {
            std::mem::take(&mut base_img)
        } else {
            base_img.clone()
        };
        if !far {
            img.resize(key_page_off + 0x4000, 0);
        }

        // Parse .eh_frame_hdr FDE ranges and exclude inline data blocks (plus NRO header +8..+0x80)
        let fde_ranges = parse_eh_frame_fde_ranges(&img);
        let data_blocks = compute_data_blocks(&img, text_end, is_nro);
        let code_ranges = code_ranges_from_data_blocks(text_end, &data_blocks);

        // Pass 1: Upgrade unordered ldxr*/ldxp/stxr*/stxp to acquire/release in place
        let mut ordered: HashSet<u32> = HashSet::new();
        for &(s, e) in &code_ranges {
            let mut o = s;
            while o + 4 <= e {
                let idx = o as usize;
                let w = u32::from_le_bytes(img[idx..idx + 4].try_into().unwrap());
                if is_unordered_excl(w) {
                    let nw = w | 0x8000;
                    img[idx..idx + 4].copy_from_slice(&nw.to_le_bytes());
                    ordered.insert(o);
                }
                o += 4;
            }
        }

        let mut emitter = PatchEmitter::new(
            patch_off,
            back_off as i64,
            key_page_off as i64,
            two,
            split,
        );
        let mut done: HashSet<u32> = HashSet::new();
        let mut win_spans: Vec<(u32, u32)> = Vec::new();
        let mut applied_obs: Vec<(u64, i32, u32, String)> = Vec::new();

        // Pass 2: Registered OBS gates
        for obs in &obs_rows {
            let off = obs.0 as u32;
            if (off as usize) + 4 <= text_end as usize && !done.contains(&off) {
                let w = u32::from_le_bytes(img[off as usize..off as usize + 4].try_into().unwrap());
                if w == obs.2 && !has_r18(w) {
                    emitter.use_area(off);
                    let start = emitter.site_obs(off, obs.1, w)?;
                    let br = enc_b(off as i64, start)?;
                    img[off as usize..off as usize + 4].copy_from_slice(&br.to_le_bytes());
                    done.insert(off);
                    applied_obs.push((obs.0, obs.1, obs.2, obs.3.clone()));
                }
            }
        }

        // Pass 3: Exclusive windows (including split windows and out-of-line retry blocks) touching x18/w18
        let mut out_stores: HashSet<u32> = HashSet::new();
        let mut found_windows: Vec<Vec<(u32, u32)>> = Vec::new();
        let mut found_splits: Vec<SplitWindowResult> = Vec::new();
        for &(s, e) in &code_ranges {
            let mut insl: Vec<(u32, u32)> = Vec::new();
            let mut o = s;
            while o + 4 <= e {
                let w = u32::from_le_bytes(img[o as usize..o as usize + 4].try_into().unwrap());
                insl.push((o, w));
                o += 4;
            }
            let by_addr: HashMap<u32, usize> = insl
                .iter()
                .enumerate()
                .map(|(i, &(a, _))| (a, i))
                .collect();
            let mut i = 0usize;
            while i < insl.len() {
                let (addr, w0) = insl[i];
                if done.contains(&addr) || !is_excl_load(w0) {
                    i += 1;
                    continue;
                }
                if let Some((seg1, ft1, seg2)) = split_window(&insl, i, &by_addr, &out_stores) {
                    let touches_18 = seg1.iter().any(|&(_, w)| has_r18(w))
                        || seg2.iter().any(|&(_, w)| has_r18(w));
                    if touches_18 {
                        let both_ok = !seg1.iter().chain(seg2.iter()).any(|&(a, _)| done.contains(&a));
                        if both_ok {
                            found_splits.push((seg1, ft1, seg2));
                        }
                    }
                    i += 1;
                    continue;
                }
                let mut j = i;
                while j < insl.len() && !is_excl_store(insl[j].1) {
                    j += 1;
                }
                if j >= insl.len() || j - i >= 16 {
                    i += 1;
                    continue;
                }
                if insl[i + 1..j].iter().any(|&(_, w)| is_excl_load(w)) {
                    i += 1;
                    continue;
                }
                let st_addr = insl[j].0;
                if j + 1 < insl.len() && (insl[j + 1].1 & 0x7E00_0000) == 0x3400_0000 {
                    j += 1;
                }
                let seg = &insl[i..=j];
                if seg.iter().any(|&(_, w)| has_r18(w)) && !seg.iter().any(|&(a, _)| done.contains(&a)) {
                    found_windows.push(seg.to_vec());
                    out_stores.insert(st_addr);
                }
                i = j + 1;
            }
            // Detect out-of-line retry blocks branching into the store-exclusive of an accepted window
            let win_heads: HashSet<u32> = found_windows.iter().map(|w| w[0].0).collect();
            let win_all: HashSet<u32> = found_windows
                .iter()
                .flat_map(|w| w.iter().map(|&(a, _)| a))
                .collect();
            let mut retry_emits: Vec<(Vec<(u32, u32)>, Vec<(u32, u32)>)> = Vec::new();
            for k in 0..insl.len() {
                let (ka, kw) = insl[k];
                if let Some((_, tgt)) = decode_direct_branch(kw, ka as i64) {
                    if let Ok(t32) = u32::try_from(tgt) {
                        if win_all.contains(&t32) && !win_heads.contains(&t32) {
                            if let Some(wseg) = found_windows.iter().find(|w| w.iter().any(|&(a, _)| a == t32)) {
                                if !wseg.iter().any(|&(a, _)| a == ka) {
                                    if let Some(rb) = retry_block(&insl, k, wseg) {
                                        if !rb.0.iter().any(|&(a, _)| done.contains(&a)) {
                                            retry_emits.push(rb);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            for seg in found_windows.drain(..) {
                let lo = seg[0].0;
                let hi = seg[seg.len() - 1].0 + 4;
                emitter.use_area(lo);
                let start = emitter.site_window(&seg)?;
                let br = enc_b(lo as i64, start)?;
                img[lo as usize..lo as usize + 4].copy_from_slice(&br.to_le_bytes());
                for &(a, _) in &seg {
                    done.insert(a);
                }
                win_spans.push((lo, hi));
            }
            for (seg1, ft1, seg2) in found_splits.drain(..) {
                let lo = seg1[0].0;
                let seg2_ft = seg2[seg2.len() - 1].0 as i64 + 4;
                emitter.use_area(lo);
                let start = emitter.site_retry_window(&[(&seg1, ft1), (&seg2, Some(seg2_ft))])?;
                let br = enc_b(lo as i64, start)?;
                img[lo as usize..lo as usize + 4].copy_from_slice(&br.to_le_bytes());
                for &(a, _) in seg1.iter().chain(seg2.iter()) {
                    done.insert(a);
                }
                win_spans.push((seg1[0].0, seg1[seg1.len() - 1].0 + 4));
                win_spans.push((seg2[0].0, seg2[seg2.len() - 1].0 + 4));
            }
            for (rblk, tail) in retry_emits {
                let lo = rblk[0].0;
                let rblk_ft = rblk[rblk.len() - 1].0 as i64 + 4;
                let tail_ft = tail[tail.len() - 1].0 as i64 + 4;
                emitter.use_area(lo);
                let start = emitter.site_retry_window(&[(&rblk, Some(rblk_ft)), (&tail, Some(tail_ft))])?;
                let br = enc_b(lo as i64, start)?;
                img[lo as usize..lo as usize + 4].copy_from_slice(&br.to_le_bytes());
                for &(a, _) in &rblk {
                    done.insert(a);
                }
                win_spans.push((rblk[0].0, rblk[rblk.len() - 1].0 + 4));
            }
        }

        // Snapshot unmutated image before Pass 4 so classify_br_x18 sees original ldr/adr/add instructions.
        let orig_img = img[..base_len.min(img.len())].to_vec();
        // Pass 4: System registers, SVCs, timers, SP alignment, and all remaining x18 sites.
        // With DM_STUB_HOT_PACK != 0 (default), Tier-0 hot stubs (timers, tpidr_r/tpidrro_r,
        // fast SVCs, and DM_STUB_PROFILE PCs) are packed ahead of loop-local x18 (Tier 1) and
        // cold stubs (Tier 2), padded to 64 B L1I lines at the Tier-0 boundary. For BIG_TEXT
        // modules, 8 MiB windowing (o >> 23) keeps every stub safely inside ARM64 B reach.
        let hot_pack = std::env::var("DM_STUB_HOT_PACK")
            .map(|v| v != "0")
            .unwrap_or(true);
        let stub_prof: HashMap<u32, u64> = std::env::var("DM_STUB_PROFILE")
            .ok()
            .filter(|p| !p.is_empty())
            .and_then(|p| fs::read_to_string(p).ok())
            .map(|txt| {
                let mut m: HashMap<u32, u64> = HashMap::new();
                for line in txt.lines() {
                    let line = line.trim();
                    if line.is_empty() || line.starts_with('#') {
                        continue;
                    }
                    let mut it = line.split('\t');
                    if let (Some(off_s), Some(cnt_s)) = (it.next(), it.next()) {
                        let parse_u64 = |s: &str| -> Option<u64> {
                            let s = s.trim();
                            if let Some(h) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
                                u64::from_str_radix(h, 16).ok()
                            } else {
                                s.parse::<u64>().ok()
                            }
                        };
                        if let (Some(off), Some(cnt)) = (parse_u64(off_s), parse_u64(cnt_s)) {
                            if cnt > 0 && off <= u32::MAX as u64 {
                                let e = m.entry(off as u32).or_insert(0);
                                if cnt > *e {
                                    *e = cnt;
                                }
                            }
                        }
                    }
                }
                m
            })
            .unwrap_or_default();
        let big_text = far && (text_end as usize + front > 0x800_0000 - 0x10000);

        #[derive(Clone, Copy)]
        enum Pass4Kind {
            Svc(u32),
            TpidrR(u32),
            TpidrW(u32),
            TpidrroR(u32),
            Cntpct(u32),
            Cntvct(u32),
            Cntfrq(u32),
            Ctr(u32),
            SpAlign(u32),
            X18,
        }

        let mut pass4_items: Vec<(u8, u32, u8, u64, u32, u32, Pass4Kind)> = Vec::new();
        let loop_spans: Vec<(u32, u32)> = if hot_pack {
            let mut raw_spans: Vec<(u32, u32)> = Vec::new();
            for &(s, e) in &code_ranges {
                let mut o = s;
                while o + 4 <= e {
                    let idx = o as usize;
                    let w = u32::from_le_bytes(img[idx..idx + 4].try_into().unwrap());
                    if let Some((_bkind, tgt)) = decode_direct_branch(w, o as i64) {
                        let pc = o as i64;
                        if tgt >= s as i64 && tgt <= pc && pc - tgt <= 0x1_0000 {
                            raw_spans.push((tgt as u32, o));
                        }
                    }
                    o += 4;
                }
            }
            raw_spans.sort_unstable();
            let mut merged: Vec<(u32, u32)> = Vec::new();
            for (lo, hi) in raw_spans {
                if let Some(last) = merged.last_mut() {
                    if lo <= last.1 {
                        if hi > last.1 {
                            last.1 = hi;
                        }
                        continue;
                    }
                }
                merged.push((lo, hi));
            }
            merged
        } else {
            Vec::new()
        };

        let in_hot_loop = |addr: u32| -> bool {
            if loop_spans.is_empty() {
                return false;
            }
            let pos = loop_spans.partition_point(|&(lo, _)| lo <= addr);
            pos > 0 && addr <= loop_spans[pos - 1].1
        };
        for &(s, e) in &code_ranges {
            let mut o = s;
            while o + 4 <= e {
                if done.contains(&o) {
                    o += 4;
                    continue;
                }
                let idx = o as usize;
                let w = u32::from_le_bytes(img[idx..idx + 4].try_into().unwrap());
                let kind = if (w & 0xFFE0_001F) == 0xD400_0001 {
                    Some(Pass4Kind::Svc((w >> 5) & 0xFFFF))
                } else if (w & 0xFFFF_FFE0) == 0xD53B_D040 {
                    Some(Pass4Kind::TpidrR(w & 31))
                } else if (w & 0xFFFF_FFE0) == 0xD51B_D040 {
                    Some(Pass4Kind::TpidrW(w & 31))
                } else if (w & 0xFFFF_FFE0) == 0xD53B_D060 {
                    Some(Pass4Kind::TpidrroR(w & 31))
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E020 {
                    Some(Pass4Kind::Cntpct(w & 31))
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E040 {
                    Some(Pass4Kind::Cntvct(w & 31))
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E000 {
                    Some(Pass4Kind::Cntfrq(w & 31))
                } else if (w & 0xFFFF_FFE0) == 0xD53B_0020 {
                    Some(Pass4Kind::Ctr(w & 31))
                } else if (w & 0xFFE0_FC1F) == 0xCB20_63FF
                    && ((w >> 16) & 31) != 18
                    && ((w >> 16) & 31) != 31
                {
                    Some(Pass4Kind::SpAlign((w >> 16) & 31))
                } else if has_r18(w) {
                    Some(Pass4Kind::X18)
                } else {
                    None
                };
                if let Some(k) = kind {
                    let prof = stub_prof.get(&o).copied().unwrap_or(0);
                    let (area_idx, win_idx, tier) = if hot_pack {
                        let a_idx = if two && o >= split { 1u8 } else { 0u8 };
                        let w_idx = if big_text { o >> 23 } else { 0u32 };
                        let t = if prof > 0 {
                            0u8
                        } else {
                            match k {
                                Pass4Kind::Cntpct(_)
                                | Pass4Kind::Cntvct(_)
                                | Pass4Kind::Cntfrq(_)
                                | Pass4Kind::TpidrR(_)
                                | Pass4Kind::TpidrroR(_) => 0u8,
                                Pass4Kind::Svc(imm)
                                    if matches!(
                                        imm,
                                        0x0C | 0x0E | 0x10 | 0x1E | 0x25 | 0x27 | 0x29
                                    ) =>
                                {
                                    0u8
                                }
                                Pass4Kind::X18 if in_hot_loop(o) => 1u8,
                                _ => 2u8,
                            }
                        };
                        (a_idx, w_idx, t)
                    } else {
                        (0u8, 0u32, 0u8)
                    };
                    pass4_items.push((area_idx, win_idx, tier, prof, o, w, k));
                }
                o += 4;
            }
        }

        if hot_pack {
            pass4_items.sort_by(|a, b| {
                (a.0, a.1, a.2, std::cmp::Reverse(a.3), a.4)
                    .cmp(&(b.0, b.1, b.2, std::cmp::Reverse(b.3), b.4))
            });
        }

        let mut prev_hot_group: Option<(u8, u32)> = None;
        let mut prev_hot_tier: Option<u8> = None;
        for (area_idx, win_idx, tier, _prof, o, w, k) in pass4_items {
            emitter.use_area(o);
            if hot_pack {
                let grp = (area_idx, win_idx);
                if prev_hot_group == Some(grp) && prev_hot_tier == Some(0) && tier > 0 {
                    while (emitter.here() & 63) != 0 {
                        emitter.emit(NOP);
                    }
                }
                prev_hot_group = Some(grp);
                prev_hot_tier = Some(tier);
            }
            let start = match k {
                Pass4Kind::Svc(imm) => emitter.site_svc(o, imm)?,
                Pass4Kind::TpidrR(rd) => emitter.site_sysreg_read(o, rd, KEY_KTLS)?,
                Pass4Kind::TpidrW(rn) => emitter.site_tpidr_write(o, rn)?,
                Pass4Kind::TpidrroR(rd) => emitter.site_sysreg_read(o, rd, KEY_KTLR)?,
                Pass4Kind::Cntpct(rd) => emitter.site_fast_timer(o, "cntpct", rd)?,
                Pass4Kind::Cntvct(rd) => emitter.site_fast_timer(o, "cntvct", rd)?,
                Pass4Kind::Cntfrq(rd) => emitter.site_fast_timer(o, "cntfrq", rd)?,
                Pass4Kind::Ctr(rd) => emitter.site_ctr_el0(o, rd)?,
                Pass4Kind::SpAlign(rn) => emitter.site_sp_align(o, rn, w)?,
                Pass4Kind::X18 => {
                    if (w & 0x1F00_0000) == 0x1000_0000 {
                        emitter.site_pcrel_adr(o, w)?
                    } else if (w & 0x3B00_0000) == 0x1800_0000 {
                        emitter.site_pcrel_ldr_lit(o, w)?
                    } else if (w & 0x7C00_0000) == 0x3400_0000 {
                        emitter.site_cond(o, w)?
                    } else if w == 0xD63F_0240 {
                        emitter.site_blr(o)?
                    } else if w == 0xD61F_0240 {
                        // BR x18: classify jump table vs proven tail call; never clobber live x16/x17 blindly.
                        let (flo, fhi) = func_bounds_for(o, &fde_ranges, &data_blocks, text_end);
                        match classify_br_x18(&orig_img, o, flo, fhi) {
                            Some(BrX18Kind::JumpBase { base, count }) => {
                                emitter.site_br(base, count)?
                            }
                            Some(BrX18Kind::JumpTable(targets)) => {
                                emitter.site_br_tab(&targets)?
                            }
                            Some(BrX18Kind::TailCall) => emitter.site_br_call()?,
                            None => bail!(
                                "{mod_name}: unrecognized BR x18 at {o:#x} in [{flo:#x}..{fhi:#x}); refusing to clobber live x16/x17"
                            ),
                        }
                    } else if is_sp_dest_with_r18(w) {
                        emitter.site_sp(o, w)?
                    } else {
                        emitter.site_plain(o, w)?
                    }
                }
            };
            let idx = o as usize;
            let br = enc_b(o as i64, start)?;
            img[idx..idx + 4].copy_from_slice(&br.to_le_bytes());
            done.insert(o);
        }

        // Check FAR front area fit; retry once with larger FRONT if needed
        if far && emitter.front.len() > front.saturating_sub(0x4000) {
            if attempt == 0 && front_override.is_none() {
                front_override = Some((emitter.front.len() + 0x4000 + 0xFFFF) & !0xFFFF);
                continue;
            }
            bail!(
                "{mod_name}: patch area ({:#x} bytes) exceeds FRONT ({front:#x})",
                emitter.front.len()
            );
        }

        // No more retries possible: release base_img before assembling final outputs.
        drop(std::mem::take(&mut base_img));

        // Compute <mod>.changed.tsv directly in memory before img is consumed/written.
        let mut changed_words: Vec<u32> = Vec::new();
        let mut o = 0u32;
        while (o as usize) + 4 <= text_end as usize {
            let i = o as usize;
            let orig_w = u32::from_le_bytes(orig_text[i..i + 4].try_into().unwrap());
            let cur_w = u32::from_le_bytes(img[i..i + 4].try_into().unwrap());
            if cur_w != orig_w && !(ordered.contains(&o) && cur_w == (orig_w | 0x8000)) {
                changed_words.push(o);
            }
            o += 4;
        }
        drop(orig_text);
        for (lo, hi) in &win_spans {
            let mut w = *lo;
            while w < *hi {
                changed_words.push(w);
                w += 4;
            }
        }
        changed_words.sort_unstable();
        changed_words.dedup();
        let mut runs: Vec<(u32, u32)> = Vec::new();
        for w in changed_words {
            if let Some(last) = runs.last_mut() {
                if last.0 + last.1 == w {
                    last.1 += 4;
                    continue;
                }
            }
            runs.push((w, 4));
        }
        let mut changed_tsv = format!("# BUILD_ID\t{build_id}\n");
        for (off, len) in runs {
            changed_tsv.push_str(&format!("{off:#x}\t{len:#x}\n"));
        }

        // Assemble final <mod>.patched.bin
        fs::create_dir_all(out_dir)?;
        let front_len = emitter.front.len();
        let back_len = (emitter.back.len() + 0x3FFF) & !0x3FFF;
        let bin_path = out_dir.join(format!("{mod_name}.patched.bin"));
        if far {
            let mut out_bytes = img;
            out_bytes.resize(file_image_len, 0);
            if two {
                image_size = back_off + back_len;
                let mut front_padded = emitter.front;
                let fpad = (0x4000 - (front_padded.len() & 0x3FFF)) & 0x3FFF;
                front_padded.resize(front_padded.len() + fpad, 0);
                out_bytes.extend_from_slice(&front_padded);
                let mut back_padded = emitter.back;
                back_padded.resize(back_len, 0);
                out_bytes.extend_from_slice(&back_padded);
            } else {
                out_bytes.extend_from_slice(&emitter.front);
            }
            fs::write(&bin_path, &out_bytes)?;
        } else {
            let mut out_bytes = img;
            out_bytes.resize(patch_off as usize, 0);
            out_bytes.extend_from_slice(&emitter.front);
            fs::write(&bin_path, &out_bytes)?;
        }

        // Write <mod>.fixups.tsv
        let mut fix_txt = String::new();
        fix_txt.push_str(&format!("# PATCH_OFF\t{patch_off:#x}\n"));
        fix_txt.push_str(&format!("# KEY_PAGE_OFF\t{key_page_off:#x}\n"));
        fix_txt.push_str("# KEY_PAGE_SIZE\t0x4000\n");
        fix_txt.push_str(&format!("# TEXT_END\t{text_end:#x}\n"));
        fix_txt.push_str(&format!("# RO_OFF\t{ro_off:#x}\n"));
        fix_txt.push_str(&format!("# DATA_OFF\t{data_off:#x}\n"));
        if far {
            fix_txt.push_str(&format!("# IMAGE_SIZE\t{image_size:#x}\n"));
            fix_txt.push_str(&format!("# FILE_IMAGE_LEN\t{file_image_len:#x}\n"));
        }
        if two {
            fix_txt.push_str(&format!("# BACK_OFF\t{back_off:#x}\n"));
            fix_txt.push_str(&format!("# BACK_LEN\t{back_len:#x}\n"));
        }
        fix_txt.push_str("# KEY_K18_IDX\t0\n");
        fix_txt.push_str("# KEY_KTLS_IDX\t1\n");
        fix_txt.push_str("# KEY_KTLR_IDX\t2\n");
        fix_txt.push_str("# KEY_KGATE_IDX\t3\n");
        for cap in &caps {
            fix_txt.push_str(&format!("# {cap}\t1\n"));
        }
        for (off, ob, nb, _why, is_alias) in &applied_cuts {
            if *is_alias {
                fix_txt.push_str(&format!("# ALIAS_CUT\t{off:#x}\t{ob}\t{nb}\n"));
            }
        }
        fix_txt.push_str(&format!("# BUILD_ID\t{build_id}\n"));
        fs::write(out_dir.join(format!("{mod_name}.fixups.tsv")), fix_txt)?;

        // Write <mod>.gates.tsv and <mod>.gates.bin (DMG1)
        let mut gates_tsv = String::new();
        let mut dmg1 = Vec::with_capacity(16 + emitter.gates.len() * 24);
        dmg1.extend_from_slice(b"DMG1");
        dmg1.extend_from_slice(&1u32.to_le_bytes());
        dmg1.extend_from_slice(&(emitter.gates.len() as u32).to_le_bytes());
        dmg1.extend_from_slice(&0u32.to_le_bytes());
        for &(ret, kind, arg, orig) in &emitter.gates {
            gates_tsv.push_str(&format!("{ret:#x}\t{kind}\t{arg}\t{orig:#x}\n"));
            dmg1.extend_from_slice(&ret.to_le_bytes());
            dmg1.extend_from_slice(&orig.to_le_bytes());
            dmg1.extend_from_slice(&arg.to_le_bytes());
            let mut kbuf = [0u8; 8];
            let kb = kind.as_bytes();
            let n = kb.len().min(7);
            kbuf[..n].copy_from_slice(&kb[..n]);
            dmg1.extend_from_slice(&kbuf);
        }
        fs::write(out_dir.join(format!("{mod_name}.gates.tsv")), gates_tsv)?;
        fs::write(out_dir.join(format!("{mod_name}.gates.bin")), dmg1)?;

        // Write <mod>.cuts.tsv
        let mut cuts_tsv = format!("# BUILD_ID\t{build_id}\n");
        for (off, ob, nb, why, _) in &applied_cuts {
            cuts_tsv.push_str(&format!("{off:#x}\t{ob}\t{nb}\t{why}\n"));
        }
        fs::write(out_dir.join(format!("{mod_name}.cuts.tsv")), cuts_tsv)?;

        // Write <mod>.obs.tsv
        let mut obs_tsv = format!("# BUILD_ID\t{build_id}\n");
        for (off, oid, ow, why) in &applied_obs {
            obs_tsv.push_str(&format!("{off:#x}\t{oid}\t{ow}\t{why}\n"));
        }
        fs::write(out_dir.join(format!("{mod_name}.obs.tsv")), obs_tsv)?;

        // Write <mod>.changed.tsv
        fs::write(out_dir.join(format!("{mod_name}.changed.tsv")), changed_tsv)?;

        let patch_bytes = front_len + if two { back_len } else { 0 };
        return Ok(RewriteResult {
            build_id,
            text_end,
            patch_bytes,
            gate_count: emitter.gates.len(),
            cut_count: applied_cuts.len(),
            is_ounce_sdk: inspection.is_ounce_sdk,
            has_nvn: inspection.has_nvn,
            has_vulkan: inspection.has_vulkan,
            has_opengl: inspection.has_opengl,
        });
    }

    unreachable!()
}

/// Compute `mem_used` from rewritten non-NRO modules in `patched_dir`, matching
/// `dm/games/profile_guess.py::mem_used`. Returns `Some(need + 4 MiB)` when the
/// non-big-bss module footprint exceeds the default 64 MiB (`0x400_0000`), or `None`
/// when 64 MiB already covers the modules.
pub fn compute_mem_used(patched_dir: &Path, modules: &[String]) -> Option<u64> {
    let parse_signed_hex = |s: &str| -> Option<i64> {
        let tok = s.trim();
        let (neg, rest) = if let Some(r) = tok.strip_prefix('-') {
            (true, r)
        } else if let Some(r) = tok.strip_prefix('+') {
            (false, r)
        } else {
            (false, tok)
        };
        let hex = rest
            .strip_prefix("0x")
            .or_else(|| rest.strip_prefix("0X"))
            .unwrap_or(rest);
        let mag = u64::from_str_radix(hex, 16).ok()?;
        if neg {
            i64::try_from(mag).ok().map(|v| -v)
        } else {
            i64::try_from(mag).ok()
        }
    };
    let parse_u64_hex = |s: &str| -> Option<u64> {
        let tok = s.trim();
        let hex = tok
            .strip_prefix("0x")
            .or_else(|| tok.strip_prefix("0X"))
            .unwrap_or(tok);
        u64::from_str_radix(hex, 16).ok()
    };

    let mut total = 0u64;
    let mut big = 0u64;
    for m in modules {
        let fix_path = patched_dir.join(format!("{m}.fixups.tsv"));
        let text = fs::read_to_string(&fix_path).ok()?;
        let mut hdr: HashMap<String, String> = HashMap::new();
        for line in text.lines() {
            if let Some(rest) = line.strip_prefix("# ") {
                let mut parts = rest.split_whitespace();
                if let (Some(k), Some(v)) = (parts.next(), parts.next()) {
                    hdr.insert(k.to_string(), v.to_string());
                }
            }
        }
        let key_off = hdr
            .get("KEY_PAGE_OFF")
            .and_then(|v| parse_u64_hex(v))
            .unwrap_or(0);
        let patch_off = hdr
            .get("PATCH_OFF")
            .and_then(|v| parse_signed_hex(v))
            .unwrap_or(0);
        let size = if patch_off < 0 {
            let sz = if key_off > 0 {
                key_off
            } else {
                let img_sz = hdr
                    .get("IMAGE_SIZE")
                    .and_then(|v| parse_u64_hex(v))
                    .unwrap_or(0);
                let back_len = hdr
                    .get("BACK_LEN")
                    .and_then(|v| parse_u64_hex(v))
                    .unwrap_or(0);
                img_sz.saturating_sub(back_len)
            };
            let file_img_len = hdr
                .get("FILE_IMAGE_LEN")
                .and_then(|v| parse_u64_hex(v))
                .unwrap_or(0);
            big = big.saturating_add(sz.saturating_sub(file_img_len));
            sz
        } else if key_off > 0 {
            key_off
        } else {
            let bin_len = fs::metadata(patched_dir.join(format!("{m}.patched.bin")))
                .ok()?
                .len();
            (bin_len + 0x3FFF) & !0x3FFF
        };
        total = total.saturating_add(size);
    }
    let need = ((total + 0x1F_FFFF) & !0x1F_FFFF).saturating_sub(big);
    const MIB64: u64 = 64 << 20;
    const MIB4: u64 = 4 << 20;
    if need > MIB64 {
        Some(need.saturating_add(MIB4))
    } else {
        None
    }
}

/// Raise `mem_used` in `profile_val` and rewrite `dm_dir/profile.json` for unregistered titles
/// whose rewritten ExeFS modules exceed the default 64 MiB `mem_used` (e.g. `010044901C5C2000`
/// where 80 MiB of modules caused `SetHeapSize 0xc9400000 + modules 0x5000000 > app pool 0xcd500000`).
pub fn apply_computed_mem_used(
    dm_dir: &Path,
    profile_val: &mut serde_json::Value,
    patched_dir: &Path,
    modules: &[String],
    is_registered: bool,
) -> Result<()> {
    if is_registered {
        return Ok(());
    }
    let Some(need_used) = compute_mem_used(patched_dir, modules) else {
        return Ok(());
    };
    let cur_used = profile_val
        .get("mem_used")
        .and_then(|v| v.as_u64())
        .unwrap_or(0x0400_0000);
    if need_used > cur_used {
        if let Some(obj) = profile_val.as_object_mut() {
            obj.insert("mem_used".into(), serde_json::json!(need_used));
            fs::create_dir_all(dm_dir)?;
            fs::write(
                dm_dir.join("profile.json"),
                serde_json::to_string_pretty(&*profile_val)? + "\n",
            )?;
        }
    }
    Ok(())
}

/// Reads `sys_resource` (META +0x14, u32 LE) from `exefs_dir/main.npdm`, matching `profile_guess.py`.
pub fn read_npdm_sys_resource(exefs_dir: &Path) -> Option<u32> {
    let bytes = fs::read(exefs_dir.join("main.npdm")).ok()?;
    if bytes.len() >= 0x18 && &bytes[0..4] == b"META" {
        Some(u32::from_le_bytes(bytes[0x14..0x18].try_into().unwrap()))
    } else {
        None
    }
}

/// Emit `dm/profile.json` (compatible with `dm/host/runtime_profile.c`) and a clean default
/// `dm/launcher.json` inside `dm_dir`.
pub fn write_profile_and_launcher(
    dm_dir: &Path,
    title_id: &str,
    name: &str,
    program_id: u64,
    modules: &[String],
    sw2_mode: bool,
    bundled: Option<&BundledProfiles>,
) -> Result<serde_json::Value> {
    write_profile_and_launcher_with_sysres(
        dm_dir,
        title_id,
        name,
        program_id,
        modules,
        sw2_mode,
        bundled,
        None,
    )
}

/// Same as `write_profile_and_launcher`, optionally using `main.npdm`'s `sys_resource` to pick
/// the alias/heap split for unregistered titles (ensuring `heap_cap >= app_pool`).
#[allow(clippy::too_many_arguments)]
pub fn write_profile_and_launcher_with_sysres(
    dm_dir: &Path,
    title_id: &str,
    name: &str,
    program_id: u64,
    modules: &[String],
    sw2_mode: bool,
    bundled: Option<&BundledProfiles>,
    npdm_sys_resource: Option<u32>,
) -> Result<serde_json::Value> {
    fs::create_dir_all(dm_dir)?;
    let tid = title_id.to_ascii_uppercase();
    let matched_game = bundled
        .and_then(|bp| bp.games.get(&tid))
        .and_then(|g| g.profile.as_object());
    let mut profile_obj: serde_json::Map<String, serde_json::Value> = match matched_game
        .or_else(|| bundled.and_then(|bp| bp.default_profile.as_object()))
    {
        Some(map) => map.clone(),
        None => {
            let mut m = serde_json::Map::new();
            m.insert("mem_used".into(), serde_json::json!(0x400_0000u64));
            m.insert("sys_resource".into(), serde_json::json!(0x200_0000u64));
            m.insert("romfs_marker".into(), serde_json::json!("."));
            m.insert("fps_max".into(), serde_json::json!(60));
            m.insert("fps_hold".into(), serde_json::json!(1));
            m.insert("opmode".into(), serde_json::json!(1));
            m
        }
    };

    if matched_game.is_none() {
        if sw2_mode {
            // Inherit safe non-memory, non-build-gated gameplay/rendering hints from a registered
            // Switch 1 base sibling (e.g. 01007EF00011E000 -> 04007EF00011E001) when available.
            let sw1_sib = format!("01{:014X}", program_id & 0x00FF_FFFF_FFFF_F000);
            if let Some(sib_prof) = bundled
                .and_then(|bp| bp.games.get(&sw1_sib))
                .and_then(|g| g.profile.as_object())
            {
                for key in [
                    "pad_layout",
                    "tex_flush_upload",
                    "tex_dirty_upload",
                    "present_snap",
                    "upload_slots",
                ] {
                    if let Some(v) = sib_prof.get(key) {
                        profile_obj.insert(key.into(), v.clone());
                    }
                }
            }
            // Switch 2 EPD / NVN2 titles routinely rely on SetRenderEnableConditional and >= 8 upload slots.
            // Override default_profile's pre-populated render_cond=0 and upload_slots=3 explicitly.
            profile_obj.insert("render_cond".into(), serde_json::json!(1));
            if profile_obj
                .get("upload_slots")
                .and_then(|v| v.as_i64())
                .unwrap_or(0)
                < 8
            {
                profile_obj.insert("upload_slots".into(), serde_json::json!(8));
            }

            // Switch 2 application pool is 9.00 GB; ensure heap_cap = mem_reserve - mem_alias - mem_stack - 0x10000000 >= app_pool.
            profile_obj.insert("app_pool".into(), serde_json::json!(0x2_4000_0000u64));
            profile_obj.insert("mem_stack".into(), serde_json::json!(0x1000_0000u64));
            if npdm_sys_resource == Some(0) {
                profile_obj.insert("sys_resource".into(), serde_json::json!(0u64));
                profile_obj.insert("mem_alias".into(), serde_json::json!(0x1000_0000u64));
                profile_obj.insert("mem_reserve".into(), serde_json::json!(0x2_7000_0000u64));
            } else {
                if let Some(sr) = npdm_sys_resource {
                    profile_obj.insert("sys_resource".into(), serde_json::json!(sr as u64));
                }
                profile_obj.insert("mem_alias".into(), serde_json::json!(0x1_1800_0000u64));
                profile_obj.insert("mem_reserve".into(), serde_json::json!(0x3_7800_0000u64));
            }
        } else if npdm_sys_resource == Some(0) {
            // Switch 1 without virtual address memory: 4.00 GB block -> 3.25 GB heap > 0xCD500000 pool.
            profile_obj.insert("sys_resource".into(), serde_json::json!(0u64));
            profile_obj.insert("mem_alias".into(), serde_json::json!(0x1000_0000u64));
            profile_obj.insert("mem_stack".into(), serde_json::json!(0x1000_0000u64));
            profile_obj.insert("mem_reserve".into(), serde_json::json!(0x1_0000_0000u64));
            profile_obj.insert("app_pool".into(), serde_json::json!(0x0_CD50_0000u64));
        } else {
            // Unregistered Switch 1 title with virtual address memory (or unknown sys_resource):
            // without a Mac heap_check boot, reserve 8.125 GB of PROT_NONE VA so both the full
            // 3.25 GB heap (> 0xCD500000 pool) and the 4.375 GB alias region fit simultaneously.
            if let Some(sr) = npdm_sys_resource {
                profile_obj.insert("sys_resource".into(), serde_json::json!(sr as u64));
            }
            profile_obj.insert("mem_reserve".into(), serde_json::json!(0x2_0800_0000u64));
            profile_obj.insert("mem_alias".into(), serde_json::json!(0x1_1800_0000u64));
            profile_obj.insert("mem_stack".into(), serde_json::json!(0x1000_0000u64));
            profile_obj.insert("app_pool".into(), serde_json::json!(0x0_CD50_0000u64));
        }
    }

    let safe_name = crate::nx_archive::sanitize_display_name(name, &tid);
    profile_obj.insert("id".into(), serde_json::json!(tid));
    profile_obj.insert("name".into(), serde_json::json!(safe_name));
    profile_obj.insert("program_id".into(), serde_json::json!(program_id));
    profile_obj.insert("modules".into(), serde_json::json!(modules));
    profile_obj.insert("nmod".into(), serde_json::json!(modules.len()));
    profile_obj.insert("sw2_mode".into(), serde_json::json!(if sw2_mode { 1 } else { 0 }));

    let profile_val = serde_json::Value::Object(profile_obj);
    fs::write(
        dm_dir.join("profile.json"),
        serde_json::to_string_pretty(&profile_val)? + "\n",
    )?;

    let launcher_path = dm_dir.join("launcher.json");
    if !launcher_path.is_file() {
        let console_str = if sw2_mode { "switch2" } else { "switch1" };
        let opmode_def = if sw2_mode { "0" } else { "1" };
        let has_camera_aspect = fs::read_to_string(dm_dir.join("main.fixups.tsv"))
            .map(|txt| {
                txt.lines()
                    .any(|ln| ln == "# CAMERA_ASPECT" || ln.starts_with("# CAMERA_ASPECT\t"))
            })
            .unwrap_or(false);
        let has_ultrawide_mod = fs::read_to_string(dm_dir.join("mods.tsv"))
            .map(|txt| {
                txt.lines().any(|ln| {
                    !ln.is_empty()
                        && !ln.starts_with('#')
                        && ln.split('\t').next() == Some("ultrawide")
                })
            })
            .unwrap_or(false);
        let has_screen_aspect = profile_val
            .get("screen_aspect")
            .and_then(|v| v.as_i64().or_else(|| v.as_bool().map(i64::from)))
            .unwrap_or(0)
            != 0;
        let supports_native_aspect = has_camera_aspect || has_ultrawide_mod || has_screen_aspect;
        let picture_note = if supports_native_aspect {
            "Fill crops the game's 16:9 picture to cover the screen: health bars, subtitles or maps near the edges can be cut off. Stretch fills the screen without cropping, so the picture looks wider. Native renders the game to match your screen's aspect ratio."
        } else {
            "Fill crops the game's 16:9 picture to cover the screen: health bars, subtitles or maps near the edges can be cut off. Stretch fills the screen without cropping, so the picture looks wider."
        };
        let picture_options = if supports_native_aspect {
            serde_json::json!([["fit", "Fit"], ["fill", "Fill"], ["stretch", "Stretch"], ["native", "Native"]])
        } else {
            serde_json::json!([["fit", "Fit"], ["fill", "Fill"], ["stretch", "Stretch"]])
        };
        let settings = serde_json::json!([
            {
                "env": "DM_OPMODE",
                "kind": "choice",
                "label": "Console mode",
                "note": "",
                "default": opmode_def,
                "section": "Game",
                "level": "basic",
                "options": [["1", "Docked"], ["0", "Handheld"]]
            },
            {
                "env": "DM_PICTURE_FIT",
                "kind": "choice",
                "label": "Picture",
                "note": picture_note,
                "default": "fit",
                "section": "Game",
                "level": "basic",
                "options": picture_options
            },
            {
                "env": "DM_PRESENT_UPSCALE",
                "kind": "choice",
                "label": "Upscaling",
                "note": "Uses more GPU time and can increase heat.",
                "default": "off",
                "section": "Game",
                "level": "advanced",
                "options": [["off", "Standard"], ["metalfx", "MetalFX"]]
            },
            {
                "env": "DM_AUTO_HDR",
                "kind": "choice",
                "label": "HDR & Display P3",
                "note": "HDR10 and Display P3 EDR output. Neural keeps HUD brightness natural; Curve is a lightweight fallback.",
                "default": "0",
                "section": "Game",
                "level": "advanced",
                "options": [["0", "Off"], ["2", "Neural"], ["1", "Curve"]]
            },
            {
                "env": "DM_SPATIAL_AUDIO",
                "kind": "choice",
                "label": "Spatial Audio",
                "note": "Discrete 5.1 surround with Personalized Spatial Audio on headphones and optional virtual surround on built-in speakers.",
                "default": "auto",
                "section": "Game",
                "level": "advanced",
                "options": [["auto", "Automatic"], ["fixed", "Fixed"], ["tracked", "Head Tracked"], ["off", "Off"]]
            },
            {
                "env": "DM_SHOW_FPS",
                "kind": "toggle",
                "label": "Vitals",
                "note": "Frame rate, CPU power, heat, battery and time at the top.",
                "default": "0",
                "section": "Game",
                "level": "basic"
            },
            {
                "env": "DM_TOUCH_SIZE",
                "kind": "choice",
                "label": "Touch control size",
                "note": "",
                "default": "1",
                "section": "Controls",
                "level": "basic",
                "options": [["0.7", "Small"], ["0.85", "Medium"], ["1", "Large"]]
            },
            {
                "env": "DM_TOUCH_OPACITY",
                "kind": "choice",
                "label": "Touch control opacity",
                "note": "",
                "default": "1",
                "section": "Controls",
                "level": "basic",
                "options": [["0.4", "Faint"], ["0.7", "Light"], ["1", "Normal"], ["1.5", "Strong"]]
            },
            {
                "env": "DM_TOUCH_HAPTICS",
                "kind": "toggle",
                "label": "Touch feedback",
                "note": "",
                "default": "1",
                "section": "Controls",
                "level": "basic"
            },
            {
                "env": "DM_PAD_LAYOUT",
                "kind": "choice",
                "label": "Button layout",
                "note": "Switch matches the buttons by place, as on a Switch controller. As printed follows the letters on your controller.",
                "default": "switch",
                "section": "Controls",
                "level": "advanced",
                "options": [["switch", "Switch"], ["printed", "As printed"]]
            },
            {
                "env": "DM_MOTION",
                "kind": "toggle",
                "label": "Motion controls",
                "note": "Aim and steer by moving the controller or the phone, in games that use motion.",
                "default": "1",
                "section": "Controls",
                "level": "advanced"
            },
            {
                "env": "DM_RUMBLE",
                "kind": "toggle",
                "label": "Game rumble",
                "note": "",
                "default": "1",
                "section": "Controls",
                "level": "basic"
            },
            {
                "env": "DM_SW2",
                "kind": "toggle",
                "label": "Switch 2 controllers",
                "note": "Plays Joy-Con 2 and Pro Controller 2 over Bluetooth: hold Sync on one during the game to pair it (on iPhone and iPad, after each start). The system asks once for Bluetooth access.",
                "default": "0",
                "section": "Controls",
                "level": "basic"
            },
            {
                "env": "DM_METAL_HUD",
                "kind": "toggle",
                "label": "Performance HUD",
                "note": "Apple's overlay: frame rate, GPU time and memory.",
                "default": "0",
                "section": "Troubleshooting",
                "level": "advanced"
            }
        ]);
        let launcher_val = serde_json::json!({
            "schema": 1,
            "title_id": tid,
            "name": safe_name,
            "console": console_str,
            "presets": ["battery", "balanced", "quality", "performance"],
            "moves": {},
            "preset_env": {},
            "settings": settings
        });
        fs::write(
            launcher_path,
            serde_json::to_string_pretty(&launcher_val)? + "\n",
        )?;
    }

    Ok(profile_val)
}

/// Helper to build a minimal valid uncompressed or LZ4-compressed NSO0 binary (used by unit tests).
#[cfg(any(test, feature = "test-helpers"))]
pub mod test_helpers {
    use super::*;

    pub fn build_nso0(text: &[u8], ro: &[u8], data: &[u8], bss: u32, compress_lz4: bool) -> Vec<u8> {
        let mut hdr = vec![0u8; 0x100];
        hdr[0..4].copy_from_slice(b"NSO0");
        let text_pad = (text.len() + 0xFFF) & !0xFFF;
        let ro_pad = (ro.len() + 0xFFF) & !0xFFF;
        let ro_off = text_pad as u32;
        let data_off = (text_pad + ro_pad) as u32;
        let segs = [(0u32, text), (ro_off, ro), (data_off, data)];

        let mut flags = 0x38u32; // verify SHA-256 on all 3 segments
        let mut body = Vec::new();
        for (i, (mo, seg)) in segs.iter().enumerate() {
            let hash = Sha256::digest(seg);
            hdr[0xA0 + i * 0x20..0xC0 + i * 0x20].copy_from_slice(&hash);
            let stored = if compress_lz4 && !seg.is_empty() {
                flags |= 1 << i;
                ffi::lz4_raw_compress(seg).unwrap()
            } else {
                seg.to_vec()
            };
            let fo = (0x100 + body.len()) as u32;
            let b = 0x10 + i * 0x10;
            hdr[b..b + 4].copy_from_slice(&fo.to_le_bytes());
            hdr[b + 4..b + 8].copy_from_slice(&mo.to_le_bytes());
            hdr[b + 8..b + 12].copy_from_slice(&(seg.len() as u32).to_le_bytes());
            hdr[0x60 + i * 4..0x64 + i * 4].copy_from_slice(&(stored.len() as u32).to_le_bytes());
            body.extend_from_slice(&stored);
        }
        hdr[0x0C..0x10].copy_from_slice(&flags.to_le_bytes());
        hdr[0x3C..0x40].copy_from_slice(&bss.to_le_bytes());
        for i in 0..16 {
            hdr[0x40 + i] = (i as u8) + 0xA0;
        }
        hdr.extend_from_slice(&body);
        hdr
    }
}

#[cfg(test)]
mod tests {
    use super::test_helpers::*;
    use super::*;

    #[test]
    fn rewrites_all_arm64_site_kinds_and_dmg1() {
        // Build a synthetic .text covering every rewrite site kind:
        // 0x00: ldxr w0, [x1]           (0x885F7C20) -> ordered in place to ldaxr (0x885FFC20)
        // 0x04: stxr w2, w0, [x1]       (0x88027C20) -> ordered in place to stlxr (0x8802FC20)
        // 0x08: ldxr w18, [x1]          (0x885F7C32) -> window with x18!
        // 0x0C: add w18, w18, #1        (0x11000652)
        // 0x10: stxr w2, w18, [x1]      (0x88027C32)
        // 0x14: cbnz w2, #-12           (0x35FFFFA2)
        // 0x18: mrs x0, tpidr_el0       (0xD53BD040)
        // 0x1C: msr tpidr_el0, x0       (0xD51BD040)
        // 0x20: mrs x18, tpidrro_el0    (0xD53BD072) -> slot copy
        // 0x24: svc #0x27               (0xD40004E1) -> fast leaf SVC
        // 0x28: svc #0x01               (0xD4000021) -> classic SVC
        // 0x2C: mrs x3, cntpct_el0      (0xD53BE023) -> fast timer
        // 0x30: mrs x18, cntfrq_el0     (0xD53BE012) -> fast timer into K18
        // 0x34: sub sp, sp, x4          (0xCB2463FF) -> sp_align
        // 0x38: adrp x18, #0x1000       (0xB0000012) -> site_pcrel
        // 0x3C: cbz x18, #+8            (0xB4000052) -> site_cond
        // 0x40: blr x18                 (0xD63F0240) -> site_blr
        // 0x44: mov sp, x18 (add sp,x18,#0) (0x9100025F) -> site_sp
        // 0x48: ldr x0, [x18, #8]       (0xF9400640) -> site_plain (readonly)
        // 0x4C: add x18, x18, #16       (0x91004252) -> site_plain (writeback)
        // 0x50: ldr x18, [x0]           (0xF9400012) -> tail-call target load
        // 0x54: br x18                  (0xD61F0240) -> site_br_call
        // 0x58: nop                     (0xD503201F) -> untouched
        let insns: [u32; 23] = [
            0x885F_7C20,
            0x8802_7C20,
            0x885F_7C32,
            0x1100_0652,
            0x8802_7C32,
            0x35FF_FFA2,
            0xD53B_D040,
            0xD51B_D040,
            0xD53B_D072,
            0xD400_04E1,
            0xD400_0021,
            0xD53B_E023,
            0xD53B_E012,
            0xCB24_63FF,
            0xB000_0012,
            0xB400_0052,
            0xD63F_0240,
            0x9100_025F,
            0xF940_0640,
            0x9100_4252,
            0xF940_0012,
            0xD61F_0240,
            NOP,
        ];
        let mut text = vec![0u8; 0x1000];
        for off in (0..0x1000).step_by(4) {
            text[off..off + 4].copy_from_slice(&NOP.to_le_bytes());
        }
        for (i, w) in insns.iter().enumerate() {
            text[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        let nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x2000, true);

        let dir = std::env::temp_dir().join(format!(
            "nx18_nso_rewrite_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        let nso_path = dir.join("main");
        fs::write(&nso_path, &nso).unwrap();

        let out_dir = dir.join("patched");
        let res = rewrite_module(&nso_path, &out_dir, "main", "0100123456780000", None).unwrap();
        assert_eq!(res.gate_count, 4); // 2 SVCs + 2 timers
        assert!(res.patch_bytes > 0);

        let patched = fs::read(out_dir.join("main.patched.bin")).unwrap();
        // Words 0 and 1 upgraded in place to acquire/release
        assert_eq!(u32::from_le_bytes(patched[0..4].try_into().unwrap()), 0x885F_FC20);
        assert_eq!(u32::from_le_bytes(patched[4..8].try_into().unwrap()), 0x8802_FC20);
        // Word 2 (0x08) is now an unconditional B to the window stub
        let w2 = u32::from_le_bytes(patched[8..12].try_into().unwrap());
        assert_eq!(w2 >> 26, 0b000101, "expected B branch at window head");
        // Word 22 (0x58) stayed NOP
        assert_eq!(u32::from_le_bytes(patched[0x58..0x5C].try_into().unwrap()), NOP);

        // Verify DMG1 header and record count
        let dmg1 = fs::read(out_dir.join("main.gates.bin")).unwrap();
        assert_eq!(&dmg1[0..4], b"DMG1");
        assert_eq!(u32::from_le_bytes(dmg1[4..8].try_into().unwrap()), 1);
        assert_eq!(u32::from_le_bytes(dmg1[8..12].try_into().unwrap()), 4);
        assert_eq!(dmg1.len(), 16 + 4 * 24);

        // Verify fixups.tsv has all required keys for loader.c
        let fixups = fs::read_to_string(out_dir.join("main.fixups.tsv")).unwrap();
        for key in [
            "# PATCH_OFF",
            "# KEY_PAGE_OFF",
            "# KEY_PAGE_SIZE",
            "# TEXT_END",
            "# KEY_K18_IDX\t0",
            "# KEY_KTLS_IDX\t1",
            "# KEY_KTLR_IDX\t2",
            "# KEY_KGATE_IDX\t3",
            "# BUILD_ID",
        ] {
            assert!(fixups.contains(key), "fixups missing {key}");
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn site_sp_align_preserves_xn_and_site_plain_checks_dlt_bounds() {
        // site_sp_align must NOT emit `add x4, x4, #15` (modifying x4 in place).
        let mut em = PatchEmitter::new(0x10000, 0, 0x8000, false, 0);
        let sub_sp_x4 = 0xCB24_63FFu32;
        em.site_sp_align(0x100, 4, sub_sp_x4).unwrap();
        let emitted: Vec<u32> = em
            .front
            .chunks_exact(4)
            .map(|c| u32::from_le_bytes(c.try_into().unwrap()))
            .collect();
        let clobbers_x4 = emitted
            .iter()
            .any(|&w| (w & 0xFFC0_0000) == 0x9100_0000 && (w & 31) == 4);
        assert!(!clobbers_x4, "site_sp_align must preserve x4, emitted: {emitted:#x?}");

        // site_plain with dlt = -128 (str x18, [sp, #-128]!) must place save strictly below -128.
        let str_pre_m128 = 0xF818_0FF2u32; // str x18, [sp, #-128]!
        assert_eq!(sp_writeback_delta(str_pre_m128), -128);
        let mut em2 = PatchEmitter::new(0x10000, 0, 0x8000, false, 0);
        em2.site_plain(0x100, str_pre_m128).unwrap();
        let w_stp = u32::from_le_bytes(em2.front[0..4].try_into().unwrap());
        let imm7_stp = sign_extend((w_stp >> 15) & 0x7F, 7) * 8;
        assert!(imm7_stp < -128, "expected save below -128, got {imm7_stp}");

        // site_plain with dlt = +504 (ldp x18, x1, [sp], #504): restore = -16 - 504 = -520 < -512 -> Err.
        let ldp_post_p504 = 0xA8C0_07F2u32 | (63u32 << 15);
        assert_eq!(sp_writeback_delta(ldp_post_p504), 504);
        assert!(em2.site_plain(0x104, ldp_post_p504).is_err());

        // Huge module compute_layout must bail cleanly instead of underflowing.
        assert!(compute_layout(0x1800_0000, 0x0900_0000, 0x0100_0000, None).is_err());

        // site_window must reject unrelocated BL inside exclusive window touching x18.
        let mut em3 = PatchEmitter::new(0x10000, 0, 0x8000, false, 0);
        let win = vec![
            (0x100, 0x885F_7C32u32), // ldxr w18, [x1]
            (0x104, 0x9400_0010u32), // bl +0x40
            (0x108, 0x8802_7C32u32), // stxr w2, w18, [x1]
        ];
        assert!(em3.site_window(&win).is_err());
    }

    #[test]
    fn load_real_bundled_profiles_catalog() {
        // Verify deserialize_u32_or_hex accepts integers, lowercase hex strings, and 0x-prefixed hex.
        let row_int: BundledObsRow = serde_json::from_str(r#"[4096, 1, 2852127732, "int"]"#).unwrap();
        let row_hex: BundledObsRow = serde_json::from_str(r#"[4096, 1, "aa0003f4", "hex"]"#).unwrap();
        let row_0x: BundledObsRow = serde_json::from_str(r#"[4096, 1, "0xAA0003F4", "0x"]"#).unwrap();
        assert_eq!(row_int.2, 0xAA00_03F4);
        assert_eq!(row_hex.2, 0xAA00_03F4);
        assert_eq!(row_0x.2, 0xAA00_03F4);

        let catalog_path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../beam/ios/Resources/WidgetSeed/bundled_profiles.json");
        assert!(
            catalog_path.is_file(),
            "expected bundled_profiles.json at {}",
            catalog_path.display()
        );
        let bp = BundledProfiles::load_optional(Some(&catalog_path))
            .expect("bundled_profiles.json must parse cleanly")
            .expect("bundled_profiles.json must exist");
        assert!(
            bp.games.len() >= 600,
            "expected >= 600 bundled games, got {}",
            bp.games.len()
        );

        let check_obs = |tid: &str, bid: &str, expected_word: u32| {
            let obs = bp.obs_for_build(tid, bid);
            assert!(
                obs.iter().any(|r| r.2 == expected_word),
                "expected OBS word {expected_word:#010x} for {tid} build {bid}, got {obs:?}"
            );
        };
        check_obs("0100152000022000", "158c0c7399aabd7bf83795c2ef3484c7", 0xAA00_03F4);
        check_obs("040074A01BF12000", "e25c90c1c136638885659fd55bf8a03b", 0x7100_013F);
        check_obs("0400E88025B1A000", "a7730d0f74d168d90422354c8317f76f", 0xAA00_03F3);

        let fast_fusion = bp
            .games
            .get("040041E0212AE000")
            .expect("Fast Fusion must be in bundled_profiles.json");
        assert_eq!(fast_fusion.name, "Fast Fusion");
    }

    #[test]
    fn write_profile_unregistered_sw2_uses_sw2_memory_and_clamps_name() {
        let tmp = std::env::temp_dir().join(format!(
            "nx18-sw2-prof-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut games = HashMap::new();
        games.insert(
            "0100000000010000".to_string(),
            BundledGameEntry {
                name: "Registered SW1 with sw2_mode".to_string(),
                unsupported: String::new(),
                game_tsv: String::new(),
                profile: serde_json::json!({
                    "mem_reserve": 0x1_0000_0000u64,
                    "mem_alias": 0x1000_0000u64,
                    "mem_stack": 0x1000_0000u64,
                    "app_pool": 0x0_CD50_0000u64,
                    "sw2_mode": 1
                }),
                cuts: HashMap::new(),
                obs: HashMap::new(),
                capabilities: HashMap::new(),
            },
        );
        let bp = BundledProfiles {
            schema: 1,
            default_profile: serde_json::json!({
                "mem_reserve": 0x1_4000_0000u64,
                "mem_alias": 0x0_B800_0000u64,
                "mem_stack": 0x1000_0000u64,
                "app_pool": 0x0_CD50_0000u64,
                "sw2_mode": 0
            }),
            games,
            sdk_cuts: HashMap::new(),
        };

        let mods = vec!["main".to_string(), "sdk".to_string()];
        let garbage_name = format!("Z\u{0001}{}", "A".repeat(400));
        let prof = write_profile_and_launcher(
            &tmp.join("unreg"),
            "04007EF00011E001",
            &garbage_name,
            0x0400_7EF0_0011_E001,
            &mods,
            true,
            Some(&bp),
        )
        .unwrap();
        assert_eq!(prof["mem_reserve"].as_u64(), Some(0x3_7800_0000));
        assert_eq!(prof["mem_alias"].as_u64(), Some(0x1_1800_0000));
        assert_eq!(prof["mem_stack"].as_u64(), Some(0x1000_0000));
        assert_eq!(prof["app_pool"].as_u64(), Some(0x2_4000_0000));
        let heap_cap = prof["mem_reserve"].as_u64().unwrap()
            - prof["mem_alias"].as_u64().unwrap()
            - prof["mem_stack"].as_u64().unwrap()
            - 0x1000_0000;
        assert_eq!(heap_cap, 0x2_4000_0000);
        assert_eq!(prof["sw2_mode"].as_i64(), Some(1));
        assert_eq!(prof["name"].as_str(), Some("04007EF00011E001"));

        // Unregistered Switch 2 game with NPDM sys_resource == 0 uses compact 9.75 GB block (9 GB heap)
        let prof_nosr = write_profile_and_launcher_with_sysres(
            &tmp.join("unreg_nosr"),
            "04007EF00011E001",
            "Breath of the Wild",
            0x0400_7EF0_0011_E001,
            &mods,
            true,
            Some(&bp),
            Some(0),
        )
        .unwrap();
        assert_eq!(prof_nosr["mem_reserve"].as_u64(), Some(0x2_7000_0000));
        assert_eq!(prof_nosr["mem_alias"].as_u64(), Some(0x1000_0000));
        assert_eq!(prof_nosr["sys_resource"].as_u64(), Some(0));
        assert_eq!(prof_nosr["app_pool"].as_u64(), Some(0x2_4000_0000));
        let heap_cap_nosr = prof_nosr["mem_reserve"].as_u64().unwrap()
            - prof_nosr["mem_alias"].as_u64().unwrap()
            - prof_nosr["mem_stack"].as_u64().unwrap()
            - 0x1000_0000;
        assert_eq!(heap_cap_nosr, 0x2_4000_0000);

        let launcher_txt = fs::read_to_string(tmp.join("unreg/launcher.json")).unwrap();
        let launcher: serde_json::Value = serde_json::from_str(&launcher_txt).unwrap();
        assert_eq!(launcher["name"].as_str(), Some("04007EF00011E001"));
        assert_eq!(launcher["console"].as_str(), Some("switch2"));
        assert!(!launcher["settings"].as_array().unwrap().is_empty());

        // Registered Switch 1 game with sw2_mode=true keeps its own game.tsv memory layout
        let reg_prof = write_profile_and_launcher(
            &tmp.join("reg"),
            "0100000000010000",
            "Super Mario Odyssey",
            0x0100_0000_0001_0000,
            &mods,
            true,
            Some(&bp),
        )
        .unwrap();
        assert_eq!(reg_prof["mem_reserve"].as_u64(), Some(0x1_0000_0000));
        assert_eq!(reg_prof["mem_alias"].as_u64(), Some(0x1000_0000));
        assert_eq!(reg_prof["app_pool"].as_u64(), Some(0x0_CD50_0000));
        assert_eq!(reg_prof["sw2_mode"].as_i64(), Some(1));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn compute_mem_used_raises_unregistered_and_skips_registered() {
        let tmp = std::env::temp_dir().join(format!(
            "nx18-mem-used-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let patched = tmp.join("patched");
        let dm_unreg = tmp.join("dm_unreg");
        let dm_reg = tmp.join("dm_reg");
        fs::create_dir_all(&patched).unwrap();
        fs::create_dir_all(&dm_unreg).unwrap();
        fs::create_dir_all(&dm_reg).unwrap();

        // Synthetic 010044901C5C2000-like module footprint: 0x3800000 + 0x1000000 + 0x800000 = 0x5000000 (80 MiB)
        fs::write(
            patched.join("main.fixups.tsv"),
            "# PATCH_OFF\t0x3600000\n# KEY_PAGE_OFF\t0x3800000\n",
        )
        .unwrap();
        fs::write(
            patched.join("subsdk0.fixups.tsv"),
            "# PATCH_OFF\t0xe00000\n# KEY_PAGE_OFF\t0x1000000\n",
        )
        .unwrap();
        fs::write(
            patched.join("sdk.fixups.tsv"),
            "# PATCH_OFF\t0x600000\n# KEY_PAGE_OFF\t0x800000\n",
        )
        .unwrap();

        let mods = vec![
            "main".to_string(),
            "subsdk0".to_string(),
            "sdk".to_string(),
        ];
        assert_eq!(compute_mem_used(&patched, &mods), Some(0x0540_0000));

        // Unregistered profile gets raised mem_used written to dm/profile.json
        let mut prof_unreg = serde_json::json!({
            "mem_used": 0x0400_0000u64,
            "app_pool": 0x0_CD50_0000u64
        });
        apply_computed_mem_used(&dm_unreg, &mut prof_unreg, &patched, &mods, false).unwrap();
        assert_eq!(prof_unreg["mem_used"].as_u64(), Some(0x0540_0000));
        let disk_unreg: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(dm_unreg.join("profile.json")).unwrap())
                .unwrap();
        assert_eq!(disk_unreg["mem_used"].as_u64(), Some(0x0540_0000));

        // Registered profile stays untouched
        let mut prof_reg = serde_json::json!({
            "mem_used": 0x0400_0000u64,
            "app_pool": 0x0_CD50_0000u64
        });
        apply_computed_mem_used(&dm_reg, &mut prof_reg, &patched, &mods, true).unwrap();
        assert_eq!(prof_reg["mem_used"].as_u64(), Some(0x0400_0000));
        assert!(!dm_reg.join("profile.json").exists());

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn write_profile_unregistered_sw1_sysres_and_sw2_sibling_hints() {
        let tmp = std::env::temp_dir().join(format!(
            "nx18-sw1-sw2-hints-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut games = HashMap::new();
        games.insert(
            "01007EF00011E000".to_string(),
            BundledGameEntry {
                name: "The Legend of Zelda: Breath of the Wild".to_string(),
                unsupported: String::new(),
                game_tsv: String::new(),
                profile: serde_json::json!({
                    "mem_reserve": 0x1_4000_0000u64,
                    "mem_alias": 0x1000_0000u64,
                    "app_pool": 0x0_CD50_0000u64,
                    "pad_layout": 2,
                    "present_snap": 1,
                    "upload_slots": 12
                }),
                cuts: HashMap::new(),
                obs: HashMap::new(),
                capabilities: HashMap::new(),
            },
        );
        let bp = BundledProfiles {
            schema: 1,
            default_profile: serde_json::json!({
                "mem_reserve": 0x1_4000_0000u64,
                "mem_alias": 0x0_B800_0000u64,
                "mem_stack": 0x1000_0000u64,
                "app_pool": 0x0_CD50_0000u64,
                "sw2_mode": 0
            }),
            games,
            sdk_cuts: HashMap::new(),
        };
        let mods = vec!["main".to_string(), "sdk".to_string()];

        // 1. Unregistered Switch 1 with sys_resource != 0 gets expanded VA block so heap_cap >= app_pool
        let sw1 = write_profile_and_launcher_with_sysres(
            &tmp.join("sw1"),
            "010044901C5C2000",
            "CAPCOM FIGHTING COLLECTION 2",
            0x0100_4490_1C5C_2000,
            &mods,
            false,
            Some(&bp),
            Some(0x200_0000),
        )
        .unwrap();
        assert_eq!(sw1["mem_reserve"].as_u64(), Some(0x2_0800_0000));
        assert_eq!(sw1["mem_alias"].as_u64(), Some(0x1_1800_0000));
        assert_eq!(sw1["mem_stack"].as_u64(), Some(0x1000_0000));
        assert_eq!(sw1["app_pool"].as_u64(), Some(0x0_CD50_0000));
        let sw1_heap_cap = sw1["mem_reserve"].as_u64().unwrap()
            - sw1["mem_alias"].as_u64().unwrap()
            - sw1["mem_stack"].as_u64().unwrap()
            - 0x1000_0000;
        assert_eq!(sw1_heap_cap, 0x0_D000_0000);
        assert!(sw1_heap_cap >= sw1["app_pool"].as_u64().unwrap());

        // 2. Unregistered Switch 2 Edition inherits safe non-memory hints from Switch 1 sibling 01007EF00011E000
        let sw2 = write_profile_and_launcher_with_sysres(
            &tmp.join("sw2"),
            "04007EF00011E001",
            "Breath of the Wild Switch 2 Edition",
            0x0400_7EF0_0011_E001,
            &mods,
            true,
            Some(&bp),
            Some(0x200_0000),
        )
        .unwrap();
        assert_eq!(sw2["app_pool"].as_u64(), Some(0x2_4000_0000));
        assert_eq!(sw2["mem_reserve"].as_u64(), Some(0x3_7800_0000));
        assert_eq!(sw2["pad_layout"].as_i64(), Some(2));
        assert_eq!(sw2["present_snap"].as_i64(), Some(1));
        assert_eq!(sw2["upload_slots"].as_i64(), Some(12));
        assert_eq!(sw2["render_cond"].as_i64(), Some(1));

        // 3. With realistic default_profile (render_cond=0, upload_slots=3) and Switch 1 sibling carrying
        //    screen_aspect=1 and render_cond=0, unregistered Switch 2 must NOT inherit screen_aspect,
        //    must force render_cond=1, must bump upload_slots>=8, and must size sys_resource=0 correctly.
        let mut realistic_games = HashMap::new();
        realistic_games.insert(
            "01007EF00011E000".to_string(),
            BundledGameEntry {
                name: "BotW SW1".to_string(),
                unsupported: String::new(),
                game_tsv: String::new(),
                profile: serde_json::json!({
                    "mem_reserve": 0x1_4000_0000u64,
                    "mem_alias": 0x1000_0000u64,
                    "app_pool": 0x0_CD50_0000u64,
                    "pad_layout": 2,
                    "present_snap": 1,
                    "upload_slots": 3,
                    "render_cond": 0,
                    "screen_aspect": 1
                }),
                cuts: HashMap::new(),
                obs: HashMap::new(),
                capabilities: HashMap::new(),
            },
        );
        let bp_real = BundledProfiles {
            schema: 1,
            default_profile: serde_json::json!({
                "mem_reserve": 0x1_4000_0000u64,
                "mem_alias": 0x0_B800_0000u64,
                "mem_stack": 0x1000_0000u64,
                "app_pool": 0x0_CD50_0000u64,
                "sw2_mode": 0,
                "screen_aspect": 0,
                "render_cond": 0,
                "upload_slots": 3
            }),
            games: realistic_games,
            sdk_cuts: HashMap::new(),
        };
        let sw2_sib = write_profile_and_launcher_with_sysres(
            &tmp.join("sw2_sib"),
            "04007EF00011E001",
            "Breath of the Wild Switch 2 Edition",
            0x0400_7EF0_0011_E001,
            &mods,
            true,
            Some(&bp_real),
            Some(0),
        )
        .unwrap();
        assert_eq!(sw2_sib["screen_aspect"].as_i64(), Some(0));
        assert_eq!(sw2_sib["render_cond"].as_i64(), Some(1));
        assert_eq!(sw2_sib["upload_slots"].as_i64(), Some(8));
        assert_eq!(sw2_sib["mem_reserve"].as_u64(), Some(0x2_7000_0000));
        assert_eq!(sw2_sib["mem_alias"].as_u64(), Some(0x1000_0000));

        let sw2_nosib = write_profile_and_launcher_with_sysres(
            &tmp.join("sw2_nosib"),
            "0400999900000001",
            "Unregistered Switch 2 Game",
            0x0400_9999_0000_0001,
            &mods,
            true,
            Some(&bp_real),
            Some(0),
        )
        .unwrap();
        assert_eq!(sw2_nosib["screen_aspect"].as_i64(), Some(0));
        assert_eq!(sw2_nosib["render_cond"].as_i64(), Some(1));
        assert_eq!(sw2_nosib["upload_slots"].as_i64(), Some(8));
        assert_eq!(sw2_nosib["mem_reserve"].as_u64(), Some(0x2_7000_0000));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn launcher_json_includes_native_picture_only_when_supported() {
        let tmp = std::env::temp_dir().join(format!("nx18_launcher_native_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let with_cap = tmp.join("with_cap");
        let without_cap = tmp.join("without_cap");
        fs::create_dir_all(&with_cap).unwrap();
        fs::create_dir_all(&without_cap).unwrap();
        fs::write(with_cap.join("main.fixups.tsv"), "# CAMERA_ASPECT\t1\n").unwrap();

        let mods = vec!["main".to_string(), "sdk".to_string()];
        write_profile_and_launcher_with_sysres(
            &with_cap,
            "0100999900000001",
            "Aspect Game",
            0x0100_9999_0000_0001,
            &mods,
            false,
            None,
            Some(0),
        )
        .unwrap();
        write_profile_and_launcher_with_sysres(
            &without_cap,
            "0100999900000002",
            "Standard Game",
            0x0100_9999_0000_0002,
            &mods,
            false,
            None,
            Some(0),
        )
        .unwrap();

        let with_json: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(with_cap.join("launcher.json")).unwrap())
                .unwrap();
        let pic_with = with_json["settings"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["env"] == "DM_PICTURE_FIT")
            .unwrap();
        assert!(pic_with["options"]
            .as_array()
            .unwrap()
            .iter()
            .any(|o| o[0] == "native"));

        let without_json: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(without_cap.join("launcher.json")).unwrap())
                .unwrap();
        let pic_without = without_json["settings"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["env"] == "DM_PICTURE_FIT")
            .unwrap();
        assert!(!pic_without["options"]
            .as_array()
            .unwrap()
            .iter()
            .any(|o| o[0] == "native"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn zbic_and_nso_prealloc_bounds() {
        // Valid ZBIC frame header (single segment, 1-byte FCS = 0x10)
        let good_zbic = [b'Z', b'B', b'I', b'C', 0x20, 0x10];
        assert!(zbic_header_check(&good_zbic, 0x10).is_ok());
        assert!(zbic_header_check(&good_zbic, 0x20).is_err());
        assert!(zbic_header_check(b"ZSTD\x20\x10", 0x10).is_err());
        assert!(zbic_header_check(b"ZBIC", 0x10).is_err());

        // Window size exceeding SIZE_MAX (0x7FFF_FFFF) must fail
        let huge_win = [b'Z', b'B', b'I', b'C', 0x00, 0xF8]; // wd=0xF8 -> exp = 10 + 31 = 41
        assert!(zbic_header_check(&huge_win, 0x10).is_err());

        // Helper to build minimal NSO0 buffer
        let make_nso = |flags: u32, segs: [(u32, u32, u32); 3], csz: [u32; 3], payload: &[u8]| {
            let mut b = vec![0u8; 0x100 + payload.len()];
            b[0..4].copy_from_slice(b"NSO0");
            b[0x0C..0x10].copy_from_slice(&flags.to_le_bytes());
            for i in 0..3 {
                let o = 0x10 + i * 0x10;
                b[o..o + 4].copy_from_slice(&segs[i].0.to_le_bytes());
                b[o + 4..o + 8].copy_from_slice(&segs[i].1.to_le_bytes());
                b[o + 8..o + 12].copy_from_slice(&segs[i].2.to_le_bytes());
                b[0x60 + i * 4..0x64 + i * 4].copy_from_slice(&csz[i].to_le_bytes());
            }
            b[0x100..].copy_from_slice(payload);
            b
        };

        // c > sz rejected
        let nso_c_gt_sz = make_nso(1, [(0x100, 0, 4), (0x100, 0x1000, 0), (0x100, 0x1000, 0)], [8, 0, 0], &[0u8; 8]);
        assert!(load_nso_or_nro(&nso_c_gt_sz, "t").is_err());

        // sz > 0 && c == 0 rejected
        let nso_zero_c = make_nso(1, [(0x100, 0, 16), (0x100, 0x1000, 0), (0x100, 0x1000, 0)], [0, 0, 0], &[]);
        assert!(load_nso_or_nro(&nso_zero_c, "t").is_err());

        // LZ4 ratio > 255 rejected before allocating image
        let nso_lz4_bomb = make_nso(1, [(0x100, 0, 1024), (0x100, 0x1000, 0), (0x100, 0x1000, 0)], [2, 0, 0], &[0u8; 2]);
        assert!(load_nso_or_nro(&nso_lz4_bomb, "t").is_err());

        // Valid ZBIC payload returns clear message mentioning Python zbic / canonical prep
        let nso_zbic = make_nso(
            NSO_ZSTD | 1,
            [(0x100, 0, 0x10), (0x100, 0x1000, 0), (0x100, 0x1000, 0)],
            [good_zbic.len() as u32, 0, 0],
            &good_zbic,
        );
        let err = load_nso_or_nro(&nso_zbic, "t").err().expect("ZBIC must error");
        let msg = format!("{err:#}");
        assert!(msg.contains("ZBIC") && msg.contains("zbic"), "unexpected ZBIC error: {msg}");

        // Excessive inter-segment span rejected before allocation
        let nso_gap = make_nso(0, [(0x100, 0, 0), (0x100, 0x1000_0000, 0), (0x100, 0x1000_0000, 0)], [0, 0, 0], &[]);
        assert!(load_nso_or_nro(&nso_gap, "t").is_err());
    }

    #[test]
    fn data_blocks_exclusion_and_valid_arm64_words() {
        // Real ARMv8 / FP / SIMD / LSE / system instructions must be recognized as valid code.
        for &w in &[
            NOP,
            0xD65F_03C0, // RET
            0xD61F_0240, // BR x18
            0x1400_0004, // B #0x10
            0xD101_03FF, // SUB sp, sp, #0x40
            0xA9BF_7BFD, // STP x29, x30, [sp, #-16]!
            0x9000_0010, // ADRP x16, #0
            0xD282_4680, // MOVZ x0, #0x1234
            0x2A01_03E0, // MOV w0, w1
            0x885F_7C12, // LDXR w18, [x0]
            0x8809_FC12, // STLXR w9, w18, [x0]
            0xB8B2_7892, // LDRSW x18, [x4, x18, lsl #2]
            0x1E22_2820, // FADD s0, s1, s2
            0x4EA2_8420, // ADD v0.4s, v1.4s, v2.4s
            0xD53B_D060, // MRS x0, tpidrro_el0
            0xB400_0092, // CBZ x18, #0x10
        ] {
            assert!(is_valid_aarch64_word(w), "expected valid AArch64 word {w:#010x}");
        }
        // Common inline data words must be rejected.
        for &w in &[0x0000_0000, 0x0000_0042, 0xFFFF_FFFF] {
            assert!(!is_valid_aarch64_word(w), "expected invalid data word {w:#010x}");
        }

        // Absent/invalid MOD0 returns empty FDE ranges without panicking.
        assert!(parse_eh_frame_fde_ranges(&vec![0u8; 0x200]).is_empty());

        // Synthetic image: [0..0x2000) zeroes (data gap >= 0x1000), [0x2000..0x3000) NOPs (code gap >= 0x1000)
        let mut img = vec![0u8; 0x3000];
        for off in (0x2000..0x3000).step_by(4) {
            img[off..off + 4].copy_from_slice(&NOP.to_le_bytes());
        }
        let dbs = compute_data_blocks(&img, 0x3000, false);
        assert_eq!(dbs, vec![(0, 0x3000)]);
        // With 50% zeroes over [0..0x3000) the single gap is data; split via FDE at [0x1000..0x1010)
        // or test separate code-only image:
        let mut code_only = vec![0u8; 0x2000];
        for off in (0..0x2000).step_by(4) {
            code_only[off..off + 4].copy_from_slice(&NOP.to_le_bytes());
        }
        assert!(compute_data_blocks(&code_only, 0x2000, false).is_empty());
        // NRO always excludes header bytes (8, 0x80) even when text is short
        assert_eq!(compute_data_blocks(&code_only, 0x100, true), vec![(8, 0x80)]);

        // Code range subtraction
        assert_eq!(
            code_ranges_from_data_blocks(0x3000, &[(8, 0x80), (0x1000, 0x2000)]),
            vec![(0, 8), (0x80, 0x1000), (0x2000, 0x3000)]
        );
    }

    #[test]
    fn split_window_and_check_window_branches_tests() {
        // Safe window: ldxr w18,[x0]; cbz w18,out; stxr w9,w18,[x0]; cbnz w9,ldxr
        let safe_seg = vec![
            (0x100u32, 0x885F_FC12u32), // ldaxr w18, [x0]
            (0x104u32, 0x1400_0001u32), // b 0x108 (into store)
            (0x108u32, 0x8809_FC12u32), // stlxr w9, w18, [x0]
            (0x10Cu32, 0x35FF_FFA9u32), // cbnz w9, 0x100
        ];
        assert!(check_window_branches(&safe_seg).is_ok());

        // Unsafe window: unconditional B leaves window while reservation is live
        let unsafe_seg = vec![
            (0x100u32, 0x885F_FC12u32), // ldaxr w18, [x0]
            (0x104u32, 0x1400_0040u32), // b 0x204 (leaves window with live reservation!)
            (0x108u32, 0x8809_FC12u32), // stlxr w9, w18, [x0]
        ];
        assert!(check_window_branches(&unsafe_seg).is_err());

        // split_window Case 1: unconditional B over unrelated block ending in RET to store-exclusive tail
        let insl = vec![
            (0x100u32, 0x885F_FC12u32), // ldaxr w18, [x0]
            (0x104u32, 0x1400_0003u32), // b 0x110
            (0x108u32, NOP),
            (0x10Cu32, 0xD65F_03C0u32), // ret (terminator before tail)
            (0x110u32, 0x8809_FC12u32), // stlxr w9, w18, [x0]
            (0x114u32, 0x35FF_FF69u32), // cbnz w9, 0x100
        ];
        let by_addr: HashMap<u32, usize> = insl.iter().enumerate().map(|(i, &(a, _))| (a, i)).collect();
        let out_stores = HashSet::new();
        let sp = split_window(&insl, 0, &by_addr, &out_stores).expect("expected split_window Case 1");
        assert_eq!(sp.0.len(), 2);
        assert!(sp.1.is_none());
        assert_eq!(sp.2.len(), 2);

        // site_retry_window emits cleanly
        let mut em = PatchEmitter::new(0x10000, 0, 0x20000, false, 0);
        let start = em.site_retry_window(&[(&sp.0, sp.1), (&sp.2, Some(0x118))]).unwrap();
        assert_eq!(start, 0x10000);
        assert!(!em.front.is_empty());
    }

    #[test]
    fn br_x18_classification_and_emitters() {
        // 1. Offset-table form: adrp x4; add x4,x4,#lo; cmp w0,#1; b.hi out; ldrsw x18,[x4,x0,lsl #2]; add x18,x18,x4; br x18
        let mut img = vec![0u8; 0x2000];
        let mut put = |off: usize, w: u32| {
            img[off..off + 4].copy_from_slice(&w.to_le_bytes());
        };
        let tb = 0x1000u32;
        put(0x100, enc_adrp(4, 0x100, tb as i64).unwrap());
        put(0x104, enc_addi(4, 4, 0, 0));
        put(0x108, 0x7100_041F); // cmp w0, #1
        put(0x10C, 0x5400_0208); // b.hi 0x14C (outside dispatch)
        put(0x110, 0xB8A0_7892); // ldrsw x18, [x4, x0, lsl #2]
        put(0x114, 0x8B04_0252); // add x18, x18, x4
        put(0x118, 0xD61F_0240); // br x18
        // Table entries pointing to 0x120 and 0x128 (relative to tb = 0x1000)
        put(tb as usize, (0x120i32 - tb as i32) as u32);
        put(tb as usize + 4, (0x128i32 - tb as i32) as u32);

        let kind = classify_br_x18(&img, 0x118, 0x100, 0x200);
        assert_eq!(kind, Some(BrX18Kind::JumpTable(vec![0x120, 0x128])));

        // Emit site_br_tab and site_br
        let mut em = PatchEmitter::new(0x10000, 0, 0x20000, false, 0);
        let st_tab = em.site_br_tab(&[0x120, 0x128]).unwrap();
        assert_eq!(st_tab, 0x10000);
        let st_br = em.site_br(0x120, 2).unwrap();
        assert!(st_br > st_tab);

        // 2. ADR + ADD lsl #2 + LDRB + BR x18 jump base form
        let mut img2 = vec![0u8; 0x1000];
        let mut put2 = |off: usize, w: u32| {
            img2[off..off + 4].copy_from_slice(&w.to_le_bytes());
        };
        put2(0x100, 0x3940_0000); // ldrb w0, [x0]
        put2(0x104, 0x7100_041F); // cmp w0, #1
        put2(0x108, 0x5400_0208); // b.hi 0x148
        put2(0x10C, 0x1000_0092); // adr x18, 0x11C
        put2(0x110, 0x8B00_0A52); // add x18, x18, x0, lsl #2
        put2(0x114, 0xD61F_0240); // br x18
        assert_eq!(
            classify_br_x18(&img2, 0x114, 0x100, 0x600),
            Some(BrX18Kind::JumpBase { base: 0x11C, count: 2 })
        );

        // 3. Proven tail call at end of function
        let mut img3 = vec![0u8; 0x200];
        img3[0x100..0x104].copy_from_slice(&0xF940_0C12u32.to_le_bytes()); // ldr x18, [x0, #0x18]
        img3[0x104..0x108].copy_from_slice(&0xD61F_0240u32.to_le_bytes()); // br x18
        assert_eq!(classify_br_x18(&img3, 0x104, 0x100, 0x108), Some(BrX18Kind::TailCall));

        // 4. Unrecognized BR x18 must return None (never silently clobber x16/x17)
        let mut img4 = vec![0u8; 0x200];
        img4[0x100..0x104].copy_from_slice(&0x8B00_0032u32.to_le_bytes()); // add x18, x1, x0
        img4[0x104..0x108].copy_from_slice(&0xD61F_0240u32.to_le_bytes()); // br x18
        assert_eq!(classify_br_x18(&img4, 0x104, 0x100, 0x200), None);
    }

    #[test]
    fn stub_hot_pack_prioritizes_tier0_and_profile_with_64b_padding() {
        let tmp = std::env::temp_dir().join(format!("nx18_hot_pack_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let out_hot = tmp.join("hot");
        let out_off = tmp.join("off");
        let out_prof = tmp.join("prof");
        fs::create_dir_all(&out_hot).unwrap();
        fs::create_dir_all(&out_off).unwrap();
        fs::create_dir_all(&out_prof).unwrap();

        // Synthetic module text:
        // 0x00: add x18, x0, x1       (Tier 2 cold x18)
        // 0x04: add x18, x2, x3       (Tier 2 cold x18, profiled in out_prof -> Tier 0)
        // 0x08: mrs x0, cntvct_el0    (Tier 0 timer)
        // 0x0c: svc #0x0e             (Tier 0 fast SVC)
        // 0x10: mrs x1, tpidrro_el0   (Tier 0 thread-local read)
        let words: [u32; 5] = [
            0x8B01_0012,
            0x8B03_0052,
            0xD53B_E040,
            0xD400_01C1,
            0xD53B_D061,
        ];
        let mut image = Vec::with_capacity(0x4000);
        for w in words {
            image.extend_from_slice(&w.to_le_bytes());
        }
        while image.len() < 0x4000 {
            image.extend_from_slice(&NOP.to_le_bytes());
        }

        let make_loaded = || LoadedModule {
            image: image.clone(),
            segments: [(0, 0x4000), (0x4000, 0), (0x4000, 0)],
            bss: 0,
            build_id: [0x11; 32],
            is_nro: false,
        };

        let first_b_tgt = |dir: &Path, site_off: usize| -> i64 {
            let bin = fs::read(dir.join("main.patched.bin")).unwrap();
            let w = u32::from_le_bytes(bin[site_off..site_off + 4].try_into().unwrap());
            assert_eq!(w & 0xFC00_0000, 0x1400_0000, "site {site_off:#x} must branch to stub");
            let disp = sign_extend((w & 0x03FF_FFFF) as u32, 26) << 2;
            site_off as i64 + disp
        };

        // Default (hot pack ON)
        std::env::set_var("DM_STUB_HOT_PACK", "1");
        std::env::remove_var("DM_STUB_PROFILE");
        rewrite_loaded_module(make_loaded(), &out_hot, "main", "0100000000000000", None).unwrap();
        let t_x18_cold = first_b_tgt(&out_hot, 0x00);
        let t_x18_2 = first_b_tgt(&out_hot, 0x04);
        let t_timer = first_b_tgt(&out_hot, 0x08);
        let t_svc = first_b_tgt(&out_hot, 0x0c);
        let t_tlr = first_b_tgt(&out_hot, 0x10);
        assert!(t_timer < t_x18_cold, "Tier-0 timer must precede cold x18");
        assert!(t_svc < t_x18_cold, "Tier-0 fast SVC must precede cold x18");
        assert!(t_tlr < t_x18_cold, "Tier-0 tpidrro_r must precede cold x18");
        assert!(t_x18_cold < t_x18_2, "cold x18 sites stay address-ordered");
        assert_eq!(t_x18_cold & 63, 0, "Tier 0 -> Tier 2 transition must be 64-byte L1I aligned");

        // Legacy mode (DM_STUB_HOT_PACK=0)
        std::env::set_var("DM_STUB_HOT_PACK", "0");
        rewrite_loaded_module(make_loaded(), &out_off, "main", "0100000000000000", None).unwrap();
        let o_x18_0 = first_b_tgt(&out_off, 0x00);
        let o_timer = first_b_tgt(&out_off, 0x08);
        assert!(o_x18_0 < o_timer, "DM_STUB_HOT_PACK=0 preserves ascending address order");

        // Profile promotion (promote 0x04 to Tier 0 with highest count)
        let prof_file = tmp.join("prof.tsv");
        fs::write(&prof_file, "# offset\tcount\n0x04\t500\n").unwrap();
        std::env::set_var("DM_STUB_HOT_PACK", "1");
        std::env::set_var("DM_STUB_PROFILE", &prof_file);
        rewrite_loaded_module(make_loaded(), &out_prof, "main", "0100000000000000", None).unwrap();
        let p_x18_cold = first_b_tgt(&out_prof, 0x00);
        let p_x18_prof = first_b_tgt(&out_prof, 0x04);
        let p_timer = first_b_tgt(&out_prof, 0x08);
        assert!(p_x18_prof < p_timer, "profiled site must sit ahead of unprofiled Tier-0");
        assert!(p_timer < p_x18_cold, "Tier-0 must sit ahead of cold x18");
        assert_eq!(p_x18_cold & 63, 0, "Tier 0 -> Tier 2 transition must be 64-byte L1I aligned");

        std::env::remove_var("DM_STUB_PROFILE");
        std::env::remove_var("DM_STUB_HOT_PACK");
        let _ = fs::remove_dir_all(&tmp);
    }
}
