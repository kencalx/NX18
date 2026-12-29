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
            if c > 0 && (fo < 0x100 || (fo as usize).saturating_add(c as usize) > raw.len()) {
                bail!("{name}: segment {i} out of file bounds");
            }
            if i > 0 && mo < stored[i - 1].1.saturating_add(stored[i - 1].2) {
                bail!("{name}: segment {i} overlaps previous segment");
            }
        }
        let end = stored[2]
            .1
            .checked_add(stored[2].2)
            .ok_or_else(|| anyhow!("{name}: segment end overflow"))?;
        if end > SIZE_MAX {
            bail!("{name}: image span {end:#x} exceeds Horizon limit");
        }
        let mut image = vec![0u8; end as usize];
        for i in 0..3 {
            let (fo, mo, sz) = stored[i];
            let c = csz[i];
            let src = &raw[fo as usize..(fo as usize) + (c as usize)];
            let seg_bytes: Vec<u8> = if ((flags >> i) & 1) != 0 {
                if sz == 0 && c == 0 {
                    Vec::new()
                } else if (flags & NSO_ZSTD) != 0 {
                    bail!("{name}: ZBIC (Switch FW 22+ zstd) NSO segment is not supported on-device yet");
                } else {
                    ffi::lz4_raw_decompress(src, sz as usize)
                        .with_context(|| format!("{name}: LZ4 decompress segment {i}"))?
                }
            } else {
                src.to_vec()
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
            image[mo as usize..(mo as usize) + (sz as usize)].copy_from_slice(&seg_bytes);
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
            } else if (orig_w & 0xFC00_0000) == 0x9400_0000 {
                bail!("site_window: unrelocated BL instruction {orig_w:#010x} at {addr:#x}");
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

        // Code scan start (NRO skips 0x8..0x80 header bytes)
        let code_ranges: Vec<(u32, u32)> = if is_nro && text_end > 0x80 {
            vec![(0, 8), (0x80, text_end & !3)]
        } else {
            vec![(0, text_end & !3)]
        };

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

        // Pass 3: Exclusive windows touching x18/w18
        for &(s, e) in &code_ranges {
            let mut o = s;
            while o + 4 <= e {
                if done.contains(&o) {
                    o += 4;
                    continue;
                }
                let w0 = u32::from_le_bytes(img[o as usize..o as usize + 4].try_into().unwrap());
                if is_excl_load(w0) {
                    let mut seg: Vec<(u32, u32)> = vec![(o, w0)];
                    let mut j = o + 4;
                    let mut found_store = false;
                    while j + 4 <= e && seg.len() < 16 {
                        let wj = u32::from_le_bytes(img[j as usize..j as usize + 4].try_into().unwrap());
                        if is_excl_load(wj) {
                            break;
                        }
                        seg.push((j, wj));
                        if is_excl_store(wj) {
                            found_store = true;
                            // Optional trailing cbz/cbnz status retry
                            if j + 8 <= e {
                                let wn = u32::from_le_bytes(
                                    img[j as usize + 4..j as usize + 8].try_into().unwrap(),
                                );
                                if (wn & 0x7E00_0000) == 0x3400_0000 {
                                    seg.push((j + 4, wn));
                                }
                            }
                            break;
                        }
                        j += 4;
                    }
                    if found_store && seg.iter().any(|&(_, w)| has_r18(w)) {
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
                        o = hi;
                        continue;
                    }
                }
                o += 4;
            }
        }

        // Pass 4: Linear scan for system registers, SVCs, timers, SP alignment, and all remaining x18 sites
        for &(s, e) in &code_ranges {
            let mut o = s;
            while o + 4 <= e {
                if done.contains(&o) {
                    o += 4;
                    continue;
                }
                let idx = o as usize;
                let w = u32::from_le_bytes(img[idx..idx + 4].try_into().unwrap());

                let target_site: Option<i64> = if (w & 0xFFE0_001F) == 0xD400_0001 {
                    // SVC #imm
                    emitter.use_area(o);
                    Some(emitter.site_svc(o, (w >> 5) & 0xFFFF)?)
                } else if (w & 0xFFFF_FFE0) == 0xD53B_D040 {
                    // MRS xN, tpidr_el0
                    emitter.use_area(o);
                    Some(emitter.site_sysreg_read(o, w & 31, KEY_KTLS)?)
                } else if (w & 0xFFFF_FFE0) == 0xD51B_D040 {
                    // MSR tpidr_el0, xN
                    emitter.use_area(o);
                    Some(emitter.site_tpidr_write(o, w & 31)?)
                } else if (w & 0xFFFF_FFE0) == 0xD53B_D060 {
                    // MRS xN, tpidrro_el0
                    emitter.use_area(o);
                    Some(emitter.site_sysreg_read(o, w & 31, KEY_KTLR)?)
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E020 {
                    // MRS xN, cntpct_el0
                    emitter.use_area(o);
                    Some(emitter.site_fast_timer(o, "cntpct", w & 31)?)
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E040 {
                    // MRS xN, cntvct_el0
                    emitter.use_area(o);
                    Some(emitter.site_fast_timer(o, "cntvct", w & 31)?)
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E000 {
                    // MRS xN, cntfrq_el0
                    emitter.use_area(o);
                    Some(emitter.site_fast_timer(o, "cntfrq", w & 31)?)
                } else if (w & 0xFFFF_FFE0) == 0xD53B_0020 {
                    // MRS xN, ctr_el0
                    emitter.use_area(o);
                    Some(emitter.site_ctr_el0(o, w & 31)?)
                } else if (w & 0xFFE0_FC1F) == 0xCB20_63FF && ((w >> 16) & 31) != 18 && ((w >> 16) & 31) != 31 {
                    // SUB SP, SP, xN (unshifted)
                    emitter.use_area(o);
                    Some(emitter.site_sp_align(o, (w >> 16) & 31, w)?)
                } else if has_r18(w) {
                    emitter.use_area(o);
                    if (w & 0x1F00_0000) == 0x1000_0000 {
                        // ADR / ADRP x18, label
                        Some(emitter.site_pcrel_adr(o, w)?)
                    } else if (w & 0x3B00_0000) == 0x1800_0000 {
                        // LDR literal x18/w18, label
                        Some(emitter.site_pcrel_ldr_lit(o, w)?)
                    } else if (w & 0x7C00_0000) == 0x3400_0000 {
                        // CBZ / CBNZ / TBZ / TBNZ x18/w18
                        Some(emitter.site_cond(o, w)?)
                    } else if w == 0xD63F_0240 {
                        // BLR x18
                        Some(emitter.site_blr(o)?)
                    } else if w == 0xD61F_0240 {
                        // BR x18
                        Some(emitter.site_br_call()?)
                    } else if is_sp_dest_with_r18(w) {
                        // ADD/MOV SP, x18
                        Some(emitter.site_sp(o, w)?)
                    } else {
                        Some(emitter.site_plain(o, w)?)
                    }
                } else {
                    None
                };

                if let Some(start) = target_site {
                    let br = enc_b(o as i64, start)?;
                    img[idx..idx + 4].copy_from_slice(&br.to_le_bytes());
                    done.insert(o);
                }
                o += 4;
            }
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
        // 0x44: br x18                  (0xD61F0240) -> site_br_call
        // 0x48: mov sp, x18 (add sp,x18,#0) (0x9100025F) -> site_sp
        // 0x4C: ldr x0, [x18, #8]       (0xF9400640) -> site_plain (readonly)
        // 0x50: add x18, x18, #16       (0x91004252) -> site_plain (writeback)
        // 0x54: nop                     (0xD503201F) -> untouched
        let insns: [u32; 22] = [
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
            0xD61F_0240,
            0x9100_025F,
            0xF940_0640,
            0x9100_4252,
            NOP,
        ];
        let mut text = vec![0u8; 0x1000];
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
        // Word 21 (0x54) stayed NOP
        assert_eq!(u32::from_le_bytes(patched[0x54..0x58].try_into().unwrap()), NOP);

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
}
