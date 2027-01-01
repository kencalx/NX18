//! Multi-engine NVN1 / NVN2 parallel shader splitter (pure Rust, works on iOS and macOS).
//! Reads `RomfsImage` (`DMROMFS1` / `DMROMFS2` / `DMROMFSN`) + decompressed `ExeFS/main`,
//! unpacks nested Zstd/Zlib/Gzip/Yaz0/SARC/KPKA/UnityFS containers, extracts NVN1 & NVN2
//! shaders (BNSH, BAHS, GLSLC, KPKA SDF, UnityFS, raw adjacent pairs), and emits exact
//! `BTCDBTCD` 0x38-byte-header packages + `shader_map.tsv`, `shader_facts.tsv`, `shader_pairs.tsv`.

use crate::ffi;
use crate::nso_rewrite::load_nso_or_nro;
use crate::par::{default_threads, par_map};
use crate::romfs_img::RomfsImage;
use anyhow::{bail, Context, Result};
use flate2::read::{DeflateDecoder, GzDecoder, ZlibDecoder};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File};
use std::io::{BufWriter, Read, Write};
use std::path::{Path, PathBuf};

pub const CTL_MAGIC: [u8; 4] = [0x34, 0x12, 0x76, 0x98]; // 0x98761234 LE
pub const GFX_MAGIC: [u8; 4] = [0x78, 0x56, 0x34, 0x12]; // 0x12345678 LE
pub const CS_MAGIC: [u8; 4] = [0x79, 0x56, 0x34, 0x12];  // 0x12345679 LE
pub const NVN2_KEY_CTL: usize = 0x48;

const MAX_DECOMP_BYTES: usize = 256 << 20;
const MAX_RECURSION_DEPTH: usize = 4;
#[cfg(target_os = "ios")]
const MAX_SINGLE_FILE_SCAN: u64 = 512 << 20;
#[cfg(not(target_os = "ios"))]
const MAX_SINGLE_FILE_SCAN: u64 = 1536 << 20;

const STAGES_6: [&str; 6] = ["vs", "hs", "ds", "gs", "ps", "cs"];

fn stage_full_name(st: &str) -> &'static str {
    match st {
        "vs" => "vertex",
        "hs" => "hull",
        "ds" => "domain",
        "gs" => "geometry",
        "ps" => "pixel",
        "cs" => "compute",
        "ts" => "task",
        "ms" => "mesh",
        _ => "vertex",
    }
}

#[inline]
pub fn nvn2_ctl(ctl: &[u8]) -> bool {
    ctl.len() >= NVN2_KEY_CTL && ctl[0..4] == CTL_MAGIC && ctl[4..8] == [0xC9, 0, 0, 0]
}

#[inline]
pub fn ctl_len(ctl: &[u8]) -> usize {
    if nvn2_ctl(ctl) {
        return NVN2_KEY_CTL;
    }
    if ctl.len() < 0x24 {
        return 0x880;
    }
    let n = u32::from_le_bytes(ctl[0x20..0x24].try_into().unwrap()) as usize;
    if (0x760..0x880).contains(&n) {
        n
    } else {
        0x880
    }
}

#[inline]
pub fn sph_stage(code: &[u8]) -> Option<&'static str> {
    if code.len() < 0x34 {
        return None;
    }
    let w = u32::from_le_bytes(code[0x30..0x34].try_into().unwrap());
    let st = (w >> 10) & 0xF;
    if st == 0 && (w & 0x1F) == 1 {
        return Some("vs");
    }
    match st {
        1 => Some("vs"),
        2 => Some("hs"),
        3 => Some("ds"),
        4 => Some("gs"),
        5 => Some("ps"),
        _ => None,
    }
}

#[inline]
pub fn nvn2_stage(ctl: &[u8], code: &[u8]) -> Option<&'static str> {
    if ctl.len() > 0x56 {
        match ctl[0x56] {
            5 => return Some("cs"),
            6 => return Some("ts"),
            7 => return Some("ms"),
            _ => {}
        }
    }
    if code.len() < 4 {
        return None;
    }
    let mut padded = [0u8; 0x34];
    padded[0x30..0x34].copy_from_slice(&code[0..4]);
    let st = sph_stage(&padded);
    if ctl.len() > 0x56 && matches!(ctl[0x56], 0 | 1 | 2) {
        if !matches!(code[0] & 0x1F, 1 | 2) || st.is_none() {
            return Some("cs");
        }
    }
    st
}

pub fn check_shader(st: &str, ctl: &[u8], code: &[u8]) -> bool {
    if ctl.len() < 0x24 || ctl[0..4] != CTL_MAGIC || ctl.len() < ctl_len(ctl) {
        return false;
    }
    if code.is_empty() {
        return false;
    }
    if nvn2_ctl(ctl) {
        let expect = u32::from_le_bytes(ctl[0x44..0x48].try_into().unwrap()) as usize;
        return expect == code.len();
    }
    if ctl.len() < 0x708 {
        return false;
    }
    if st == "cs" {
        if code.len() >= 4 && code[0..4] == GFX_MAGIC {
            return false;
        }
    } else if code.len() < 0x80 || code[0..4] != GFX_MAGIC {
        return false;
    }
    let expect = u32::from_le_bytes(ctl[0x704..0x708].try_into().unwrap()) as usize;
    expect == code.len()
}

pub fn compute_skey(ctl: &[u8], code: &[u8], key_skip: (usize, usize)) -> String {
    let cl = ctl_len(ctl).min(ctl.len());
    let mut kctl = ctl[..cl].to_vec();
    if nvn2_ctl(ctl) {
        if kctl.len() >= 0x34 {
            kctl[0x30..0x34].fill(0);
        }
    } else if key_skip.1 > 0 && key_skip.0 + key_skip.1 <= kctl.len() {
        kctl[key_skip.0..key_skip.0 + key_skip.1].fill(0);
    }
    let mut hasher = Sha256::new();
    hasher.update(&kctl);
    hasher.update(code);
    let dig = hasher.finalize();
    dig[..8].iter().map(|b| format!("{b:02x}")).collect()
}

#[derive(Clone)]
struct FoundShader {
    where_str: String,
    stage: &'static str,
    ctl: Vec<u8>,
    code: Vec<u8>,
    var_group: Option<String>, // shared by stages of the same program variation for (vs, ps) pairing
}

// ---------- Decompression & Archive Unpackers ----------

fn decompress_yaz0(data: &[u8]) -> Option<Vec<u8>> {
    if data.len() < 16 || &data[0..4] != b"Yaz0" {
        return None;
    }
    let out_len = u32::from_be_bytes(data[4..8].try_into().unwrap()) as usize;
    if out_len > MAX_DECOMP_BYTES {
        return None;
    }
    let mut out = Vec::with_capacity(out_len);
    let mut src = 16usize;
    let mut mask = 0u8;
    let mut header = 0u8;
    while out.len() < out_len && src < data.len() {
        if mask == 0 {
            header = data[src];
            src += 1;
            mask = 0x80;
        }
        if (header & mask) != 0 {
            if src >= data.len() {
                break;
            }
            out.push(data[src]);
            src += 1;
        } else {
            if src + 2 > data.len() {
                break;
            }
            let b0 = data[src] as usize;
            let b1 = data[src + 1] as usize;
            src += 2;
            let dist = (((b0 & 0x0F) << 8) | b1) + 1;
            let mut len = b0 >> 4;
            if len == 0 {
                if src >= data.len() {
                    break;
                }
                len = data[src] as usize + 0x12;
                src += 1;
            } else {
                len += 2;
            }
            if dist > out.len() {
                return None;
            }
            for _ in 0..len {
                if out.len() >= out_len {
                    break;
                }
                let b = out[out.len() - dist];
                out.push(b);
            }
        }
        mask >>= 1;
    }
    if out.len() == out_len {
        Some(out)
    } else {
        None
    }
}

fn try_decompress_zstd(data: &[u8]) -> Option<Vec<u8>> {
    if data.len() < 4 || data[0..4] != [0x28, 0xB5, 0x2F, 0xFD] {
        return None;
    }
    #[cfg(has_zstd)]
    {
        let mut ds = ffi::ZstdDStream::new().ok()?;
        ds.decompress_all(data, MAX_DECOMP_BYTES).ok()
    }
    #[cfg(not(has_zstd))]
    {
        None
    }
}

fn try_decompress_zlib_or_gzip(data: &[u8]) -> Option<Vec<u8>> {
    if data.len() < 6 {
        return None;
    }
    if data[0] == 0x1F && data[1] == 0x8B {
        let dec = GzDecoder::new(data);
        let mut out = Vec::new();
        dec.take(MAX_DECOMP_BYTES as u64).read_to_end(&mut out).ok()?;
        if !out.is_empty() {
            return Some(out);
        }
    }
    if data[0] == 0x78 && (((data[0] as u16) << 8) | (data[1] as u16)) % 31 == 0 {
        let dec = ZlibDecoder::new(data);
        let mut out = Vec::new();
        dec.take(MAX_DECOMP_BYTES as u64).read_to_end(&mut out).ok()?;
        if !out.is_empty() {
            return Some(out);
        }
    }
    None
}

fn unpack_sarc(data: &[u8]) -> Option<Vec<(String, &[u8])>> {
    if data.len() < 0x20 || &data[0..4] != b"SARC" {
        return None;
    }
    let le = data[6] == 0xFF && data[7] == 0xFE;
    let u16_at = |off: usize| -> u16 {
        if le {
            u16::from_le_bytes(data[off..off + 2].try_into().unwrap())
        } else {
            u16::from_be_bytes(data[off..off + 2].try_into().unwrap())
        }
    };
    let u32_at = |off: usize| -> u32 {
        if le {
            u32::from_le_bytes(data[off..off + 4].try_into().unwrap())
        } else {
            u32::from_be_bytes(data[off..off + 4].try_into().unwrap())
        }
    };
    let hdr_len = u16_at(4) as usize;
    let data_off = u32_at(12) as usize;
    if hdr_len.checked_add(12).map_or(true, |e| e > data.len())
        || &data[hdr_len..hdr_len + 4] != b"SFAT"
    {
        return None;
    }
    let sfat_hdr_len = u16_at(hdr_len + 4) as usize;
    let node_count = u16_at(hdr_len + 6) as usize;
    let nodes_start = hdr_len.checked_add(sfat_hdr_len)?;
    let nodes_bytes = node_count.checked_mul(16)?;
    let sfnt_start = nodes_start.checked_add(nodes_bytes)?;
    if sfnt_start.checked_add(8).map_or(true, |e| e > data.len())
        || &data[sfnt_start..sfnt_start + 4] != b"SFNT"
    {
        return None;
    }
    let sfnt_hdr_len = u16_at(sfnt_start + 4) as usize;
    let names_base = sfnt_start.checked_add(sfnt_hdr_len)?;
    if names_base > data.len() {
        return None;
    }
    let mut out = Vec::with_capacity(node_count.min(4096));
    for i in 0..node_count {
        let p = nodes_start.checked_add(i.checked_mul(16)?)?;
        if p.checked_add(16).map_or(true, |e| e > data.len()) {
            break;
        }
        let attrs = u32_at(p + 4);
        let start = u32_at(p + 8) as usize;
        let end = u32_at(p + 12) as usize;
        let abs_s = data_off.saturating_add(start);
        let abs_e = data_off.saturating_add(end);
        if abs_s > abs_e || abs_e > data.len() {
            continue;
        }
        let name = if ((attrs >> 24) & 1) != 0 {
            let name_rel = ((attrs & 0x00FF_FFFF) as usize).checked_mul(4);
            let noff = name_rel.and_then(|r| names_base.checked_add(r));
            if let Some(noff) = noff.filter(|&o| o < data.len()) {
                let nul = data[noff..]
                    .iter()
                    .position(|&b| b == 0)
                    .unwrap_or(data.len() - noff);
                String::from_utf8_lossy(&data[noff..noff + nul]).into_owned()
            } else {
                format!("entry_{i}")
            }
        } else {
            format!("entry_{i}")
        };
        out.push((name, &data[abs_s..abs_e]));
    }
    Some(out)
}

fn unpack_unityfs(data: &[u8]) -> Option<Vec<(String, Vec<u8>)>> {
    if data.len() < 48 || &data[0..8] != b"UnityFS\0" {
        return None;
    }
    let fmt = u32::from_be_bytes(data[8..12].try_into().unwrap());
    let mut p = 12usize;
    for _ in 0..2 {
        let nul = data[p..].iter().position(|&b| b == 0)?;
        p += nul + 1;
    }
    if p + 20 > data.len() {
        return None;
    }
    let _total_sz = i64::from_be_bytes(data[p..p + 8].try_into().unwrap());
    let csz = u32::from_be_bytes(data[p + 8..p + 12].try_into().unwrap()) as usize;
    let usz = u32::from_be_bytes(data[p + 12..p + 16].try_into().unwrap()) as usize;
    let flags = u32::from_be_bytes(data[p + 16..p + 20].try_into().unwrap());
    p += 20;
    if fmt >= 7 {
        p = (p + 15) & !15;
    }
    if usz > MAX_DECOMP_BYTES {
        return None;
    }
    let info_raw = if (flags & 0x80) != 0 {
        if csz > data.len() {
            return None;
        }
        &data[data.len() - csz..]
    } else {
        if p + csz > data.len() {
            return None;
        }
        let s = &data[p..p + csz];
        p += csz;
        s
    };
    let info = match flags & 0x3F {
        0 => info_raw.get(..usz)?.to_vec(),
        2 | 3 => ffi::lz4_raw_decompress(info_raw, usz).ok()?,
        _ => return None,
    };
    if info.len() < 24 {
        return None;
    }
    let mut q = 16usize;
    let nb = i32::from_be_bytes(info[q..q + 4].try_into().unwrap()) as usize;
    q += 4;
    if q + nb * 10 + 4 > info.len() {
        return None;
    }
    let mut blocks = Vec::with_capacity(nb);
    for _ in 0..nb {
        let u = u32::from_be_bytes(info[q..q + 4].try_into().unwrap()) as usize;
        let c = u32::from_be_bytes(info[q + 4..q + 8].try_into().unwrap()) as usize;
        let f = u16::from_be_bytes(info[q + 8..q + 10].try_into().unwrap());
        q += 10;
        blocks.push((u, c, f));
    }
    let nn = i32::from_be_bytes(info[q..q + 4].try_into().unwrap()) as usize;
    q += 4;
    let mut nodes = Vec::with_capacity(nn);
    for _ in 0..nn {
        if q + 20 > info.len() {
            return None;
        }
        let off = i64::from_be_bytes(info[q..q + 8].try_into().unwrap()) as usize;
        let sz = i64::from_be_bytes(info[q + 8..q + 16].try_into().unwrap()) as usize;
        q += 20;
        let nul = info[q..].iter().position(|&b| b == 0)?;
        let name = String::from_utf8_lossy(&info[q..q + nul]).into_owned();
        q += nul + 1;
        nodes.push((off, sz, name));
    }
    if (flags & 0x200) != 0 {
        p = (p + 15) & !15;
    }
    let mut merged = Vec::new();
    for (u, c, f) in blocks {
        if p + c > data.len() || merged.len().saturating_add(u) > MAX_DECOMP_BYTES {
            return None;
        }
        let raw = &data[p..p + c];
        p += c;
        match f & 0x3F {
            0 => merged.extend_from_slice(raw.get(..u)?),
            2 | 3 => merged.extend_from_slice(&ffi::lz4_raw_decompress(raw, u).ok()?),
            _ => return None,
        }
    }
    let mut out = Vec::with_capacity(nodes.len());
    for (off, sz, name) in nodes {
        if off.saturating_add(sz) <= merged.len() {
            out.push((name, merged[off..off + sz].to_vec()));
        }
    }
    Some(out)
}

// ---------- Format-Specific Shader Extractors ----------

fn extract_bnsh(d: &[u8], base: usize, label: &str, out: &mut Vec<FoundShader>) {
    if base + 0x88 > d.len() || &d[base + 0x60..base + 0x64] != b"grsc" {
        return;
    }
    let nvar = u32::from_le_bytes(d[base + 0x7C..base + 0x80].try_into().unwrap()) as usize;
    let pvar = u64::from_le_bytes(d[base + 0x80..base + 0x88].try_into().unwrap()) as usize;
    if nvar > 1_000_000 {
        return;
    }
    for v in 0..nvar {
        let v_off = base.saturating_add(pvar).saturating_add(0x40 * v + 0x10);
        if v_off + 8 > d.len() {
            break;
        }
        let prog = u64::from_le_bytes(d[v_off..v_off + 8].try_into().unwrap()) as usize;
        if prog == 0 {
            continue;
        }
        let var_id = format!("{label}#BNSH@{base:#x}#var{v}");
        for (si, &st) in STAGES_6.iter().enumerate() {
            let sc_off = base.saturating_add(prog).saturating_add(8 + 8 * si);
            if sc_off + 8 > d.len() {
                continue;
            }
            let sc = u64::from_le_bytes(d[sc_off..sc_off + 8].try_into().unwrap()) as usize;
            if sc == 0 || base + sc + 0x20 > d.len() {
                continue;
            }
            let pctl = u64::from_le_bytes(d[base + sc + 8..base + sc + 16].try_into().unwrap()) as usize;
            let pcode = u64::from_le_bytes(d[base + sc + 16..base + sc + 24].try_into().unwrap()) as usize;
            let ncode = u32::from_le_bytes(d[base + sc + 24..base + sc + 28].try_into().unwrap()) as usize;
            let nctl = u32::from_le_bytes(d[base + sc + 28..base + sc + 32].try_into().unwrap()) as usize;
            if base + pctl + nctl <= d.len() && base + pcode + ncode <= d.len() {
                let ctl = &d[base + pctl..base + pctl + nctl];
                let code = &d[base + pcode..base + pcode + ncode];
                if check_shader(st, ctl, code) {
                    out.push(FoundShader {
                        where_str: var_id.clone(),
                        stage: st,
                        ctl: ctl.to_vec(),
                        code: code.to_vec(),
                        var_group: Some(var_id.clone()),
                    });
                }
            }
        }
        // NVN2 optional task (+0x40) and mesh (+0x48) stages
        for (off, st, st_byte) in [(0x40usize, "ts", 6u8), (0x48usize, "ms", 7u8)] {
            let sc_off = base.saturating_add(prog).saturating_add(off);
            if sc_off + 8 > d.len() {
                continue;
            }
            let sc = u64::from_le_bytes(d[sc_off..sc_off + 8].try_into().unwrap()) as usize;
            if sc == 0 || base + sc + 0x20 > d.len() {
                continue;
            }
            let pctl = u64::from_le_bytes(d[base + sc + 8..base + sc + 16].try_into().unwrap()) as usize;
            let pcode = u64::from_le_bytes(d[base + sc + 16..base + sc + 24].try_into().unwrap()) as usize;
            let ncode = u32::from_le_bytes(d[base + sc + 24..base + sc + 28].try_into().unwrap()) as usize;
            let nctl = u32::from_le_bytes(d[base + sc + 28..base + sc + 32].try_into().unwrap()) as usize;
            if (0x48..0x10000).contains(&nctl)
                && base + pctl + nctl <= d.len()
                && base + pcode + ncode <= d.len()
            {
                let ctl = &d[base + pctl..base + pctl + nctl];
                let code = &d[base + pcode..base + pcode + ncode];
                if nvn2_ctl(ctl) && ctl.len() > 0x56 && ctl[0x56] == st_byte && check_shader(st, ctl, code) {
                    out.push(FoundShader {
                        where_str: var_id.clone(),
                        stage: st,
                        ctl: ctl.to_vec(),
                        code: code.to_vec(),
                        var_group: Some(var_id.clone()),
                    });
                }
            }
        }
    }
}

fn bahs_binary_records(d: &[u8], region: usize, taken: &BTreeSet<usize>) -> Option<(Vec<(usize, u32)>, usize)> {
    let min_taken = *taken.iter().next()?;
    if min_taken < 0x18 {
        return None;
    }
    let arr = min_taken - 0x18;
    if arr < 0x20 || arr + 8 > d.len() {
        return None;
    }
    let asz = u32::from_le_bytes(d[arr..arr + 4].try_into().unwrap()) as usize;
    let acnt = u32::from_le_bytes(d[arr + 4..arr + 8].try_into().unwrap()) as usize;
    let end = arr.checked_add(asz)?;
    let strays = 1usize.max(taken.len() / 100);
    if acnt == 0 || end > region || acnt < taken.len().saturating_sub(strays) {
        return None;
    }
    let mut o = arr + 8;
    let mut recs = Vec::with_capacity(acnt);
    for _ in 0..acnt {
        if o + 0x20 > end {
            return None;
        }
        let rs = u32::from_le_bytes(d[o..o + 4].try_into().unwrap()) as usize;
        let kind = u32::from_le_bytes(d[o + 4..o + 8].try_into().unwrap());
        if rs < 0x20 {
            return None;
        }
        recs.push((o + 0x10, kind));
        o = o.checked_add(rs)?;
    }
    if o != end {
        return None;
    }
    let rec_offsets: BTreeSet<usize> = recs.iter().map(|&(a, _)| a).collect();
    if taken.difference(&rec_offsets).count() > strays {
        return None;
    }
    Some((recs, end))
}

fn bahs_variations(
    d: &[u8],
    label: &str,
    taken: &BTreeSet<usize>,
    recs: &[(usize, u32)],
    o: usize,
) -> HashMap<usize, String> {
    let mut var_map = HashMap::new();
    let acnt = recs.len();
    if o + 8 > d.len() {
        return var_map;
    }
    let psz = u32::from_le_bytes(d[o..o + 4].try_into().unwrap()) as usize;
    let pcnt = u32::from_le_bytes(d[o + 4..o + 8].try_into().unwrap()) as usize;
    let Some(pend) = o.checked_add(psz) else {
        return var_map;
    };
    if pend > d.len() || pcnt == 0 {
        return var_map;
    }
    let mut q = o + 8;
    let mut bases = Vec::with_capacity(pcnt + 1);
    for _ in 0..pcnt {
        if q + 16 > pend {
            return var_map;
        }
        let rs = u32::from_le_bytes(d[q..q + 4].try_into().unwrap()) as usize;
        let base = u32::from_le_bytes(d[q + 12..q + 16].try_into().unwrap()) as usize;
        if rs < 16 || base > acnt || bases.last().is_some_and(|&prev| base < prev) {
            return var_map;
        }
        bases.push(base);
        let Some(next_q) = q.checked_add(rs) else {
            return var_map;
        };
        q = next_q;
    }
    if q != pend {
        return var_map;
    }
    bases.push(acnt);
    for p in 0..pcnt {
        let mut seen = [0usize; 2];
        for i in bases[p]..bases[p + 1] {
            let (a, k) = recs[i];
            if k > 1 {
                continue;
            }
            let ku = k as usize;
            if taken.contains(&a) {
                var_map.insert(a, format!("{label}#BAHS#prog{p}#var{}", seen[ku]));
            }
            seen[ku] += 1;
        }
    }
    var_map
}

fn extract_bahs(d: &[u8], label: &str, out: &mut Vec<FoundShader>) {
    if d.len() < 0x20 || &d[0..4] != b"BAHS" {
        return;
    }
    // agl's .sharcfb shares the BAHS magic, but holds reflection and fallback data without NVN control sections.
    if label.ends_with(".sharcfb")
        && u32::from_le_bytes(d[8..12].try_into().unwrap()) as usize == d.len()
        && !d.windows(4).any(|w| w == CTL_MAGIC)
    {
        return;
    }
    let rsz = u32::from_le_bytes(d[0x18..0x1C].try_into().unwrap()) as usize;
    let region = u32::from_le_bytes(d[0x1C..0x20].try_into().unwrap()) as usize;
    if region < 0x20 || region.saturating_add(rsz) > d.len() {
        return;
    }
    let mut found: Vec<(usize, usize, FoundShader)> = Vec::new();
    let mut a = 0usize;
    while a + 16 <= region {
        let off = u32::from_le_bytes(d[a..a + 4].try_into().unwrap()) as usize;
        let z = u32::from_le_bytes(d[a + 4..a + 8].try_into().unwrap());
        let csz = u32::from_le_bytes(d[a + 8..a + 12].try_into().unwrap()) as usize;
        let rel = i32::from_le_bytes(d[a + 12..a + 16].try_into().unwrap()) as isize;
        a += 4;
        if z != 0 || (off & 0xFF) != 0 {
            continue;
        }
        let c_isize = (a - 4) as isize + rel;
        if c_isize < 0 {
            continue;
        }
        let c = c_isize as usize;
        if c.saturating_add(csz) > region || c + 4 > d.len() || d[c..c + 4] != CTL_MAGIC {
            continue;
        }
        let ctl = &d[c..c + csz];
        let is_nvn2 = (0x48..0x10000).contains(&csz) && nvn2_ctl(ctl);
        if !is_nvn2 && !(csz == 0x880 || csz == 0x88C || (0x760..0x880).contains(&csz)) {
            continue;
        }
        let code_len_off = if is_nvn2 { 0x44 } else { 0x704 };
        if csz < code_len_off + 4 {
            continue;
        }
        let n = u32::from_le_bytes(ctl[code_len_off..code_len_off + 4].try_into().unwrap()) as usize;
        if off.saturating_add(n) > rsz || region + off + n > d.len() {
            continue;
        }
        let code = &d[region + off..region + off + n];
        let st = if is_nvn2 {
            nvn2_stage(ctl, code)
        } else if code.len() >= 4 && code[0..4] == CS_MAGIC {
            Some("cs")
        } else if code.len() >= 4 && code[0..4] == GFX_MAGIC {
            sph_stage(code)
        } else {
            None
        };
        if let Some(st) = st {
            if check_shader(st, ctl, code) {
                found.push((
                    a - 4,
                    c,
                    FoundShader {
                        where_str: format!("{label}#BAHS@{:#x}", a - 4),
                        stage: st,
                        ctl: ctl.to_vec(),
                        code: code.to_vec(),
                        var_group: None,
                    },
                ));
            }
        }
    }
    let mut spans: Vec<(usize, usize)> = found
        .iter()
        .map(|(_, c, s)| (*c, *c + ctl_len(&s.ctl)))
        .collect();
    spans.sort_unstable_by_key(|&(lo, hi)| (lo, hi));
    let mut merged: Vec<(usize, usize)> = Vec::with_capacity(spans.len());
    for (lo, hi) in spans {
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
    let candidates: Vec<(usize, FoundShader)> = found
        .into_iter()
        .filter(|(entry_off, _, _)| {
            let idx = merged.partition_point(|&(lo, _)| lo <= *entry_off);
            idx == 0 || *entry_off >= merged[idx - 1].1
        })
        .map(|(entry_off, _, s)| (entry_off, s))
        .collect();
    let mut offsets: BTreeSet<usize> = candidates.iter().map(|(a, _)| *a).collect();
    let var_groups = if let Some((records, end)) = bahs_binary_records(d, region, &offsets) {
        let rec_offsets: BTreeSet<usize> = records.iter().map(|&(a, _)| a).collect();
        offsets.retain(|a| rec_offsets.contains(a));
        bahs_variations(d, label, &offsets, &records, end)
    } else {
        HashMap::new()
    };
    for (entry_off, mut s) in candidates {
        if offsets.contains(&entry_off) {
            if let Some(vg) = var_groups.get(&entry_off) {
                s.var_group = Some(vg.clone());
            }
            out.push(s);
        }
    }
}

fn extract_sdf(d: &[u8], label: &str, out: &mut Vec<FoundShader>) {
    if d.len() < 16 || &d[0..4] != b"SDF\0" {
        return;
    }
    let ver = u16::from_le_bytes(d[4..6].try_into().unwrap());
    let n = u16::from_le_bytes(d[6..8].try_into().unwrap()) as usize;
    if ver != 1 || n == 0 {
        return;
    }
    const LAYOUTS: [(usize, usize, usize, usize); 4] = [
        (0x10, 0x108, 0, 8),
        (0x10, 0x110, 8, 0x58),
        (0x18, 0x110, 8, 0x58),
        (0x18, 0x110, 8, 0x60),
    ];
    let matched = LAYOUTS.iter().copied().find(|&(base, size, lens, at)| {
        let Some(end) = size.checked_mul(n).and_then(|v| base.checked_add(v)) else {
            return false;
        };
        if end > d.len() {
            return false;
        }
        let mut any = false;
        for i in 0..n {
            for si in 0..6 {
                let slot_off = base + size * i + 0x10 + si * 8;
                let Some(slot_bytes) = d.get(slot_off..slot_off + 8) else {
                    return false;
                };
                let o = u64::from_le_bytes(slot_bytes.try_into().unwrap()) as usize;
                if o == 0 {
                    continue;
                }
                any = true;
                let Some(magic_end) = o.checked_add(at).and_then(|v| v.checked_add(4)) else {
                    return false;
                };
                if o < end || magic_end > d.len() || d[o + at..magic_end] != CTL_MAGIC {
                    return false;
                }
                let Some(lens_end) = o.checked_add(lens).and_then(|v| v.checked_add(8)) else {
                    return false;
                };
                if lens_end > d.len() {
                    return false;
                }
                let nctl = u32::from_le_bytes(d[o + lens..o + lens + 4].try_into().unwrap()) as usize;
                let ncode = u32::from_le_bytes(d[o + lens + 4..o + lens + 8].try_into().unwrap()) as usize;
                let Some(blob_end) = o
                    .checked_add(at)
                    .and_then(|v| v.checked_add(nctl))
                    .and_then(|v| v.checked_add(ncode))
                else {
                    return false;
                };
                if blob_end > d.len() {
                    return false;
                }
            }
        }
        any
    });
    let Some((base, size, lens, at)) = matched else {
        return;
    };
    for i in 0..n {
        let var_id = format!("{label}#SDF#var{i}");
        for (si, &st0) in STAGES_6.iter().enumerate() {
            let slot_off = base + size * i + 0x10 + si * 8;
            let Some(slot_bytes) = d.get(slot_off..slot_off + 8) else {
                continue;
            };
            let o = u64::from_le_bytes(slot_bytes.try_into().unwrap()) as usize;
            if o == 0 {
                continue;
            }
            let Some(lens_end) = o.checked_add(lens).and_then(|v| v.checked_add(8)) else {
                continue;
            };
            if lens_end > d.len() {
                continue;
            }
            let nctl = u32::from_le_bytes(d[o + lens..o + lens + 4].try_into().unwrap()) as usize;
            let ncode = u32::from_le_bytes(d[o + lens + 4..o + lens + 8].try_into().unwrap()) as usize;
            let Some(ctl_start) = o.checked_add(at) else {
                continue;
            };
            let Some(ctl_end) = ctl_start.checked_add(nctl) else {
                continue;
            };
            let Some(code_end) = ctl_end.checked_add(ncode) else {
                continue;
            };
            if code_end > d.len() {
                continue;
            }
            let ctl = &d[ctl_start..ctl_end];
            let code = &d[ctl_end..code_end];
            let st = if nvn2_ctl(ctl) {
                match nvn2_stage(ctl, code) {
                    Some(g) => g,
                    None => continue,
                }
            } else {
                st0
            };
            if check_shader(st, ctl, code) {
                out.push(FoundShader {
                    where_str: var_id.clone(),
                    stage: st,
                    ctl: ctl.to_vec(),
                    code: code.to_vec(),
                    var_group: Some(var_id.clone()),
                });
            }
        }
    }
}

fn extract_kpka(d: &[u8], label: &str, out: &mut Vec<FoundShader>) {
    if d.len() < 16 || &d[0..4] != b"KPKA" || d[4] != 4 {
        return;
    }
    let feat = u16::from_le_bytes(d[6..8].try_into().unwrap());
    let count = u32::from_le_bytes(d[8..12].try_into().unwrap()) as usize;
    if (feat & !0x60) != 0 || 16 + count * 0x30 > d.len() {
        return;
    }
    // Optional KPKA_BLOCKS table
    let mut blocks: Option<(usize, Vec<(usize, usize)>)> = None;
    if (feat & 0x20) != 0 {
        let mut at = 16 + count * 0x30;
        if (feat & 0x40) != 0 && at + 4 <= d.len() {
            let nrec = u32::from_le_bytes(d[at..at + 4].try_into().unwrap()) as usize;
            at += 8 + 16 * nrec;
        }
        if at + 8 <= d.len() {
            let bl = u32::from_le_bytes(d[at..at + 4].try_into().unwrap()) as usize;
            let nb = u32::from_le_bytes(d[at + 4..at + 8].try_into().unwrap()) as usize;
            if at + 8 + nb * 8 <= d.len() {
                let mut bs = Vec::with_capacity(nb);
                for bi in 0..nb {
                    let v = u64::from_le_bytes(d[at + 8 + bi * 8..at + 16 + bi * 8].try_into().unwrap());
                    bs.push(((v & ((1u64 << 42) - 1)) as usize, (v >> 42) as usize));
                }
                blocks = Some((bl, bs));
            }
        }
    }

    for i in 0..count {
        let b = 16 + i * 0x30;
        let hash = u64::from_le_bytes(d[b..b + 8].try_into().unwrap());
        let off = u64::from_le_bytes(d[b + 8..b + 16].try_into().unwrap()) as usize;
        let csz = u64::from_le_bytes(d[b + 16..b + 24].try_into().unwrap()) as usize;
        let usz = u64::from_le_bytes(d[b + 24..b + 32].try_into().unwrap()) as usize;
        let attr = u64::from_le_bytes(d[b + 32..b + 40].try_into().unwrap());
        if usz < 0x10 || usz > MAX_DECOMP_BYTES {
            continue;
        }
        let payload: Vec<u8> = if (attr & 0x100_0000) != 0 {
            let Some((bl, ref bs)) = blocks else { continue };
            let mut buf = Vec::with_capacity(usz);
            let mut bi = off;
            while buf.len() < usz && bi < bs.len() {
                let (boff, bn) = bs[bi];
                bi += 1;
                if boff.checked_add(bn).map_or(true, |e| e > d.len()) {
                    break;
                }
                let raw = &d[boff..boff + bn];
                if bn == bl {
                    buf.extend_from_slice(raw);
                } else if let Some(dec) = try_decompress_zstd(raw) {
                    buf.extend_from_slice(&dec);
                } else {
                    break;
                }
            }
            buf.truncate(usz);
            buf
        } else {
            if off.saturating_add(csz) > d.len() {
                continue;
            }
            let raw = &d[off..off + csz];
            match attr & 0xF {
                0 => raw.to_vec(),
                1 => {
                    let dec = DeflateDecoder::new(raw);
                    let mut buf = Vec::new();
                    if dec.take(usz as u64).read_to_end(&mut buf).is_err() {
                        continue;
                    }
                    buf
                }
                2 => match try_decompress_zstd(raw) {
                    Some(v) => v,
                    None => continue,
                },
                _ => continue,
            }
        };
        if payload.len() >= 4 && &payload[0..4] == b"SDF\0" {
            extract_sdf(&payload, &format!("{label}#{hash:016x}"), out);
        }
    }
}

/// Extract NVN1/NVN2 shaders from raw adjacent `(ctl, code)` or `(code, ctl)` pairs
/// (catches GLSLC outputs, Unity subprogram blobs, and loose shaders in `main` or RomFS).
fn extract_raw_nvn(d: &[u8], label: &str, seen_ctls: &mut BTreeSet<(usize, usize)>, out: &mut Vec<FoundShader>) {
    let mut pos = 0usize;
    while pos + 0x48 <= d.len() {
        let Some(rel) = d[pos..].windows(4).position(|w| w == CTL_MAGIC) else {
            break;
        };
        let c = pos + rel;
        pos = c + 4;
        if seen_ctls.iter().any(|&(lo, hi)| c >= lo && c < hi) {
            continue;
        }

        if nvn2_ctl(&d[c..]) {
            let own_len = u32::from_le_bytes(d[c + 0x30..c + 0x34].try_into().unwrap()) as usize;
            let code_len = u32::from_le_bytes(d[c + 0x44..c + 0x48].try_into().unwrap()) as usize;
            if code_len == 0 || code_len > (16 << 20) {
                continue;
            }
            let clen = if (0x48..0x10000).contains(&own_len) && c + own_len <= d.len() {
                own_len
            } else {
                0xD8.min(d.len() - c)
            };
            let ctl = &d[c..c + clen];
            // Try code right after control (c + clen) or right before control (c - code_len)
            let code_opt = if c + clen + code_len <= d.len() {
                let cand = &d[c + clen..c + clen + code_len];
                if let Some(st) = nvn2_stage(ctl, cand) {
                    if check_shader(st, ctl, cand) {
                        Some((st, cand))
                    } else {
                        None
                    }
                } else {
                    None
                }
            } else {
                None
            }
            .or_else(|| {
                if c >= code_len {
                    let cand = &d[c - code_len..c];
                    let st = nvn2_stage(ctl, cand)?;
                    if check_shader(st, ctl, cand) {
                        Some((st, cand))
                    } else {
                        None
                    }
                } else {
                    None
                }
            });
            if let Some((st, code)) = code_opt {
                seen_ctls.insert((c, c + clen));
                out.push(FoundShader {
                    where_str: format!("{label}#RAW@{c:#x}"),
                    stage: st,
                    ctl: ctl.to_vec(),
                    code: code.to_vec(),
                    var_group: None,
                });
            }
        } else if c + 0x760 <= d.len() {
            let clen = ctl_len(&d[c..]);
            if c + clen > d.len() || clen < 0x760 {
                continue;
            }
            let ctl = &d[c..c + clen];
            let code_len = u32::from_le_bytes(ctl[0x704..0x708].try_into().unwrap()) as usize;
            if code_len < 0x30 || code_len > (16 << 20) {
                continue;
            }
            // Check adjacent code right after ctl (at c+clen or 16B/256B aligned) or right before ctl (c - code_len)
            let mut candidates: Vec<usize> = Vec::with_capacity(4);
            candidates.push(c + clen);
            let a16 = (c + clen + 15) & !15;
            if a16 != c + clen {
                candidates.push(a16);
            }
            if c >= code_len {
                candidates.push(c - code_len);
            }
            for ko in candidates {
                if ko + code_len > d.len() {
                    continue;
                }
                let code = &d[ko..ko + code_len];
                let st = if code[0..4] == CS_MAGIC {
                    Some("cs")
                } else if code[0..4] == GFX_MAGIC {
                    sph_stage(code)
                } else {
                    None
                };
                if let Some(st) = st {
                    if check_shader(st, ctl, code) {
                        seen_ctls.insert((c, c + clen));
                        out.push(FoundShader {
                            where_str: format!("{label}#RAW@{c:#x}"),
                            stage: st,
                            ctl: ctl.to_vec(),
                            code: code.to_vec(),
                            var_group: None,
                        });
                        break;
                    }
                }
            }
        }
    }
}

fn extract_ndsr(d: &[u8], label: &str, out: &mut Vec<FoundShader>) {
    const NDSR_HEADER_MAX: usize = 0x10000;
    let n = d.len();
    if n < 0x20 || &d[0..4] != b"NDSR" || n >= 0x1_0000_0000usize {
        return;
    }
    let header_end = n.min(NDSR_HEADER_MAX);
    let records_from = |o: usize| -> usize {
        let count = ((header_end.saturating_sub(o)) / 16).min(16);
        let mut hits = 0usize;
        for i in 0..count {
            let p = o + i * 16;
            let c = u32::from_le_bytes(d[p..p + 4].try_into().unwrap()) as usize;
            if c.saturating_add(NVN2_KEY_CTL) <= n && nvn2_ctl(&d[c..c + NVN2_KEY_CTL]) {
                hits += 1;
            }
        }
        hits
    };
    let mut o = if records_from(0x14) > records_from(0x10) {
        0x14usize
    } else {
        0x10usize
    };
    let mut scan_end = header_end;
    let mut cur_vs_group: Option<String> = None;
    while o + 16 <= scan_end {
        let c = u32::from_le_bytes(d[o..o + 4].try_into().unwrap()) as usize;
        let cl = u32::from_le_bytes(d[o + 4..o + 8].try_into().unwrap()) as usize;
        let k = u32::from_le_bytes(d[o + 8..o + 12].try_into().unwrap()) as usize;
        let kw = u32::from_le_bytes(d[o + 12..o + 16].try_into().unwrap());
        if c == 0 && cl == 0 && k == 0 && kw == 0 {
            break;
        }
        let cl_len = (cl >> 4).max(NVN2_KEY_CTL);
        if c.saturating_add(cl_len) > n || !nvn2_ctl(&d[c..c + NVN2_KEY_CTL]) {
            o += 8;
            continue;
        }
        o += 16;
        let ctl = &d[c..c + cl_len];
        let code_len = u32::from_le_bytes(ctl[0x44..0x48].try_into().unwrap()) as usize;
        if k.saturating_add(code_len) > n {
            continue;
        }
        let code = &d[k..k + code_len];
        let Some(st) = nvn2_stage(ctl, code) else {
            continue;
        };
        if !check_shader(st, ctl, code) {
            continue;
        }
        if c > o {
            scan_end = scan_end.min(c);
        }
        if k > o {
            scan_end = scan_end.min(k);
        }
        let where_str = format!("{label}#NDSR@{c:#x}");
        let var_group = if st == "vs" {
            let g = format!("{label}#NDSR#{c:#x}");
            cur_vs_group = Some(g.clone());
            Some(g)
        } else if st == "ps" {
            cur_vs_group.take()
        } else {
            None
        };
        out.push(FoundShader {
            where_str,
            stage: st,
            ctl: ctl.to_vec(),
            code: code.to_vec(),
            var_group,
        });
    }
}

fn extract_ndve(d: &[u8], label: &str, out: &mut Vec<FoundShader>) {
    if d.len() < 0x18 || &d[0..4] != b"NDVE" {
        return;
    }
    let pack_len = u32::from_le_bytes(d[0x0C..0x10].try_into().unwrap()) as usize;
    let model_cnt = u32::from_le_bytes(d[0x14..0x18].try_into().unwrap()) as usize;
    let Some(pack_off) = model_cnt.checked_mul(8).and_then(|v| v.checked_add(0x18)) else {
        return;
    };
    let Some(nets_off) = pack_off.checked_add(pack_len) else {
        return;
    };
    if nets_off > d.len() {
        return;
    }
    extract_ndsr(&d[pack_off..nets_off], label, out);
    let mut seen = BTreeSet::new();
    extract_raw_nvn(&d[nets_off..], &format!("{label}#NDVE"), &mut seen, out);
}

/// Recursively unpack containers and extract all NVN1/NVN2 shaders from a byte buffer.
fn scan_blob(
    data: &[u8],
    label: &str,
    depth: usize,
    zdicts: &HashMap<u32, Vec<u8>>,
    out: &mut Vec<FoundShader>,
) {
    if data.len() < 16 || depth > MAX_RECURSION_DEPTH {
        return;
    }

    // 1. Decompression wrappers: Zstd (with optional Pack/ZsDic.pack.zs dictionary), Yaz0, Gzip/Zlib
    if data[0..4] == [0x28, 0xB5, 0x2F, 0xFD] {
        let did = ffi::zstd_frame_dict_id(data);
        if did != 0 {
            if let Some(dict) = zdicts.get(&did) {
                if let Ok(dec) = ffi::zstd_decompress_with_dict(data, dict, MAX_DECOMP_BYTES) {
                    scan_blob(&dec, label, depth + 1, zdicts, out);
                    return;
                }
            }
        } else if let Some(dec) = try_decompress_zstd(data) {
            scan_blob(&dec, label, depth + 1, zdicts, out);
            return;
        }
    }
    if &data[0..4] == b"Yaz0" {
        if let Some(dec) = decompress_yaz0(data) {
            scan_blob(&dec, label, depth + 1, zdicts, out);
            return;
        }
    }
    if (data[0] == 0x1F && data[1] == 0x8B)
        || (data[0] == 0x78 && (((data[0] as u16) << 8) | (data[1] as u16)) % 31 == 0)
    {
        if let Some(dec) = try_decompress_zlib_or_gzip(data) {
            scan_blob(&dec, label, depth + 1, zdicts, out);
            return;
        }
    }

    // 2. Archive containers: SARC, KPKA, UnityFS
    if &data[0..4] == b"SARC" {
        if let Some(members) = unpack_sarc(data) {
            for (name, bytes) in members {
                scan_blob(&bytes, &format!("{label}/{name}"), depth + 1, zdicts, out);
            }
            return;
        }
    }
    if &data[0..4] == b"KPKA" {
        extract_kpka(data, label, out);
        return;
    }
    if data.len() >= 8 && &data[0..8] == b"UnityFS\0" {
        if let Some(members) = unpack_unityfs(data) {
            for (name, bytes) in members {
                scan_blob(&bytes, &format!("{label}/{name}"), depth + 1, zdicts, out);
            }
            return;
        }
    }

    // 3. Direct shader containers: BAHS, SDF, NDSR, NDVE
    if &data[0..4] == b"BAHS" {
        extract_bahs(data, label, out);
        return;
    }
    if &data[0..4] == b"SDF\0" {
        extract_sdf(data, label, out);
        return;
    }
    if &data[0..4] == b"NDSR" {
        extract_ndsr(data, label, out);
        return;
    }
    if &data[0..4] == b"NDVE" {
        extract_ndve(data, label, out);
        return;
    }

    // 4. Embedded BNSH headers (can appear inside bfsha, esetb, blarc, main)
    let before = out.len();
    let mut pos = 0usize;
    while pos + 0x88 <= data.len() {
        let Some(rel) = data[pos..].windows(8).position(|w| w == b"BNSH\0\0\0\0") else {
            break;
        };
        let at = pos + rel;
        extract_bnsh(data, at, label, out);
        pos = at + 8;
    }

    // 5. Fallback raw NVN1/NVN2 control+code pairs (catches GLSLC, Unity subprograms, roulibr networks, loose shaders)
    if out.len() == before {
        let mut seen = BTreeSet::new();
        extract_raw_nvn(data, label, &mut seen, out);
    }
}

// ---------- Public Entry Point ----------

#[derive(Debug, Clone)]
pub struct ShaderSplitResult {
    pub shader_count: usize,
    pub compute_facts_count: usize,
    pub pair_count: usize,
    pub packages: Vec<String>,
}

fn source_group(where_str: &str) -> &'static str {
    if where_str.starts_with("main") {
        "main"
    } else {
        "romfs"
    }
}

pub fn split_shaders_from_image(
    romfs_img_path: &Path,
    exefs_main_path: Option<&Path>,
    out_pkg_dir: &Path,
    out_map_path: &Path,
    out_facts_path: &Path,
    out_pairs_path: &Path,
    key_skip: (usize, usize),
) -> Result<ShaderSplitResult> {
    let mut primary = Vec::new();
    if romfs_img_path.is_file() {
        primary.push(romfs_img_path.to_path_buf());
    }
    let mut mods: Vec<(&str, &[u8])> = Vec::new();
    let mut main_img_storage: Option<Vec<u8>> = None;
    if let Some(main_p) = exefs_main_path {
        if main_p.is_file() {
            let raw = fs::read(main_p).with_context(|| format!("read {}", main_p.display()))?;
            let img_bytes = if raw.len() >= 4 && &raw[0..4] == b"NSO0" {
                load_nso_or_nro(&raw, "main")?.image
            } else {
                raw
            };
            main_img_storage = Some(img_bytes);
        }
    }
    if let Some(ref b) = main_img_storage {
        mods.push(("main", b.as_slice()));
    }
    split_shaders_from_sources(
        &primary,
        &[],
        false,
        &mods,
        out_pkg_dir,
        out_map_path,
        out_facts_path,
        out_pairs_path,
        key_skip,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn split_shaders_from_sources(
    primary_romfs_images: &[PathBuf],
    sibling_romfs_images: &[PathBuf],
    nvn2_only_in_siblings: bool,
    module_images: &[(&str, &[u8])],
    out_pkg_dir: &Path,
    out_map_path: &Path,
    out_facts_path: &Path,
    out_pairs_path: &Path,
    key_skip: (usize, usize),
) -> Result<ShaderSplitResult> {
    split_shaders_from_sources_with_progress(
        primary_romfs_images,
        sibling_romfs_images,
        nvn2_only_in_siblings,
        module_images,
        out_pkg_dir,
        out_map_path,
        out_facts_path,
        out_pairs_path,
        key_skip,
        |_, _| {},
    )
}

#[allow(clippy::too_many_arguments)]
pub fn split_shaders_from_sources_with_progress<F>(
    primary_romfs_images: &[PathBuf],
    sibling_romfs_images: &[PathBuf],
    nvn2_only_in_siblings: bool,
    module_images: &[(&str, &[u8])],
    out_pkg_dir: &Path,
    out_map_path: &Path,
    out_facts_path: &Path,
    out_pairs_path: &Path,
    key_skip: (usize, usize),
    mut on_progress: F,
) -> Result<ShaderSplitResult>
where
    F: FnMut(&str, f64),
{
    let mut all_found: Vec<FoundShader> = Vec::new();

    // 0. Open RomfsImages and load Pack/ZsDic.pack.zs dictionaries (if present in any image)
    let mut opened_primary: Vec<(String, RomfsImage)> = Vec::new();
    for p in primary_romfs_images {
        if !p.is_file() {
            continue;
        }
        let img = RomfsImage::open(p)?;
        let tag = p
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("romfs.img")
            .to_string();
        opened_primary.push((tag, img));
    }
    let mut opened_sibling: Vec<(String, RomfsImage)> = Vec::new();
    for p in sibling_romfs_images {
        if !p.is_file() {
            continue;
        }
        let img = RomfsImage::open(p)?;
        let tag = p
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("0.img")
            .to_string();
        opened_sibling.push((tag, img));
    }

    let mut zdicts: HashMap<u32, Vec<u8>> = HashMap::new();
    for (_, img) in opened_primary.iter().chain(opened_sibling.iter()) {
        if let Some(idx) = img.find("Pack/ZsDic.pack.zs") {
            let ent = &img.entries[idx];
            if ent.kind == 1 && ent.size > 0 && ent.size <= (64 << 20) {
                if let Ok(raw) = img.read_entry(ent) {
                    for (did, bytes) in ffi::parse_zsdic_pack_zs(&raw) {
                        zdicts.entry(did).or_insert(bytes);
                    }
                }
            }
        }
    }

    // 1. Scan decompressed ExeFS/main and collected NRO module images in parallel
    let threads = default_threads().min(4); // cap memory concurrency on iOS
    on_progress("Scanning ExeFS & NRO modules for NVN shaders", 0.05);
    if module_images.len() > 1 {
        let per_mod: Vec<Vec<FoundShader>> = par_map(module_images, threads, |_, (mod_label, img_bytes)| {
            let mut local = Vec::new();
            scan_blob(img_bytes, mod_label, 0, &zdicts, &mut local);
            local
        });
        for chunk in per_mod {
            all_found.extend(chunk);
        }
    } else {
        for (mod_label, img_bytes) in module_images {
            scan_blob(img_bytes, mod_label, 0, &zdicts, &mut all_found);
        }
    }

    let primary_lists: Vec<(String, &RomfsImage, Vec<(String, usize)>)> = opened_primary
        .iter()
        .map(|(tag, img)| (tag.clone(), img, img.file_paths()))
        .collect();
    let sibling_lists: Vec<(String, &RomfsImage, Vec<(String, usize)>)> = opened_sibling
        .iter()
        .map(|(tag, img)| (tag.clone(), img, img.file_paths()))
        .collect();
    let total_scan_files: usize = primary_lists
        .iter()
        .map(|(_, _, l)| l.len())
        .chain(sibling_lists.iter().map(|(_, _, l)| l.len()))
        .sum();
    let mut scanned_files = 0usize;
    let mut last_scan_emit = std::time::Instant::now();

    // 2. Scan primary RomfsImages (romfs.img + aoc/*.img) in parallel batches across CPU cores
    for (tag, img, file_paths) in &primary_lists {
        let prefix = if tag == "romfs.img" {
            String::new()
        } else {
            format!("aoc/{tag}:")
        };
        for batch in file_paths.chunks(64) {
            let per_file: Vec<Vec<FoundShader>> = par_map(batch, threads, |_, (rel, idx)| {
                let ent = &img.entries[*idx];
                if ent.size < 16 {
                    return Vec::new();
                }
                if ent.size > MAX_SINGLE_FILE_SCAN {
                    eprintln!(
                        "[RED] shader_split_rs: skipping {rel} ({} bytes > scan cap {MAX_SINGLE_FILE_SCAN})",
                        ent.size
                    );
                    return Vec::new();
                }
                let Ok(head) = img.read_entry_slice(ent, 0, 16) else {
                    return Vec::new();
                };
                if !may_contain_shaders(rel, &head) {
                    return Vec::new();
                }
                let Ok(bytes) = img.read_entry(ent) else {
                    return Vec::new();
                };
                let mut local = Vec::new();
                let lbl = if prefix.is_empty() {
                    format!("/{rel}")
                } else {
                    format!("/{prefix}{rel}")
                };
                scan_blob(&bytes, &lbl, 0, &zdicts, &mut local);
                local
            });
            for chunk in per_file {
                all_found.extend(chunk);
            }
            scanned_files += batch.len();
            if total_scan_files > 0
                && (last_scan_emit.elapsed() >= std::time::Duration::from_millis(250)
                    || scanned_files >= total_scan_files)
            {
                last_scan_emit = std::time::Instant::now();
                let f = 0.08 + 0.80 * (scanned_files as f64 / total_scan_files as f64);
                on_progress(
                    &format!(
                        "Scanning RomFS for NVN shaders · {scanned_files} / {total_scan_files} files · {} found",
                        all_found.len()
                    ),
                    f,
                );
            }
        }
    }

    // 2b. Scan sibling program RomfsImages (romfs_programs/*.img), optionally filtering to NVN2 only
    for (tag, img, file_paths) in &sibling_lists {
        for batch in file_paths.chunks(64) {
            let per_file: Vec<Vec<FoundShader>> = par_map(batch, threads, |_, (rel, idx)| {
                let ent = &img.entries[*idx];
                if ent.size < 16 || ent.size > MAX_SINGLE_FILE_SCAN {
                    return Vec::new();
                }
                let Ok(head) = img.read_entry_slice(ent, 0, 16) else {
                    return Vec::new();
                };
                if !may_contain_shaders(rel, &head) {
                    return Vec::new();
                }
                let Ok(bytes) = img.read_entry(ent) else {
                    return Vec::new();
                };
                let mut local = Vec::new();
                scan_blob(
                    &bytes,
                    &format!("/romfs_programs/{tag}:{rel}"),
                    0,
                    &zdicts,
                    &mut local,
                );
                if nvn2_only_in_siblings {
                    local.retain(|f| nvn2_ctl(&f.ctl));
                }
                local
            });
            for chunk in per_file {
                all_found.extend(chunk);
            }
            scanned_files += batch.len();
            if total_scan_files > 0
                && (last_scan_emit.elapsed() >= std::time::Duration::from_millis(250)
                    || scanned_files >= total_scan_files)
            {
                last_scan_emit = std::time::Instant::now();
                let f = 0.08 + 0.80 * (scanned_files as f64 / total_scan_files as f64);
                on_progress(
                    &format!(
                        "Scanning RomFS for NVN shaders · {scanned_files} / {total_scan_files} files · {} found",
                        all_found.len()
                    ),
                    f,
                );
            }
        }
    }

    // 3. Deduplicate by 16-hex key and collect (vs, ps) variation pairs
    let mut by_key: BTreeMap<String, FoundShader> = BTreeMap::new();
    let mut var_stages: HashMap<String, (Vec<String>, Vec<String>)> = HashMap::new();

    for f in all_found {
        let key = compute_skey(&f.ctl, &f.code, key_skip);
        if let Some(ref vg) = f.var_group {
            let e = var_stages.entry(vg.clone()).or_default();
            if f.stage == "vs" {
                e.0.push(key.clone());
            } else if f.stage == "ps" {
                e.1.push(key.clone());
            }
        }
        by_key.entry(key).or_insert(f);
    }

    let mut pairs: BTreeSet<(String, String)> = BTreeSet::new();
    for (vs_list, ps_list) in var_stages.values() {
        for v in vs_list {
            for p in ps_list {
                pairs.insert((v.clone(), p.clone()));
            }
        }
    }

    // 4. Write BTCDBTCD packages (<out_pkg_dir>/<stage>_<group>.bin)
    fs::create_dir_all(out_pkg_dir)?;
    if let Ok(rd) = fs::read_dir(out_pkg_dir) {
        for ent in rd.flatten() {
            if ent.path().extension().and_then(|s| s.to_str()) == Some("bin") {
                let _ = fs::remove_file(ent.path());
            }
        }
    }

    let mut ordered_keys: Vec<String> = by_key.keys().cloned().collect();
    ordered_keys.sort_by(|a, b| {
        let fa = &by_key[a];
        let fb = &by_key[b];
        (source_group(&fa.where_str), &fa.where_str, a)
            .cmp(&(source_group(&fb.where_str), &fb.where_str, b))
    });

    let mut writers: HashMap<String, BufWriter<File>> = HashMap::new();
    let mut pkg_counts: HashMap<String, usize> = HashMap::new();
    let mut map_rows: Vec<(String, usize, &'static str, String, String)> = Vec::new();
    let mut facts: BTreeMap<String, ([u32; 3], u32)> = BTreeMap::new();

    for key in &ordered_keys {
        let f = &by_key[key];
        let grp = source_group(&f.where_str);
        let pkg_name = format!("{}_{grp}.bin", f.stage);

        let key_bytes = hex_decode_8(key)?;
        let mut rec = Vec::with_capacity(0x38 + f.code.len() + f.ctl.len());
        rec.extend_from_slice(b"BTCDBTCD");
        rec.extend_from_slice(&key_bytes);
        rec.resize(0x28, 0);
        rec.extend_from_slice(&(f.ctl.len() as u32).to_le_bytes());
        rec.extend_from_slice(&(f.code.len() as u32).to_le_bytes());
        rec.extend_from_slice(&[0u8; 8]); // pad to 0x38
        rec.extend_from_slice(&f.code);
        rec.extend_from_slice(&f.ctl);

        let w = match writers.entry(pkg_name.clone()) {
            std::collections::hash_map::Entry::Occupied(o) => o.into_mut(),
            std::collections::hash_map::Entry::Vacant(v) => {
                let fh = File::create(out_pkg_dir.join(&pkg_name))?;
                v.insert(BufWriter::with_capacity(256 * 1024, fh))
            }
        };
        w.write_all(&rec)?;

        let idx = *pkg_counts.get(&pkg_name).unwrap_or(&0);
        pkg_counts.insert(pkg_name.clone(), idx + 1);
        map_rows.push((
            pkg_name,
            idx,
            stage_full_name(f.stage),
            key.clone(),
            f.where_str.clone(),
        ));

        if f.stage == "cs" {
            let (lg_off, sh_off) = if nvn2_ctl(&f.ctl) {
                (0x58usize, 0x64usize)
            } else {
                (0x748usize, 0x754usize)
            };
            if f.ctl.len() >= sh_off + 4 {
                let x = u32::from_le_bytes(f.ctl[lg_off..lg_off + 4].try_into().unwrap());
                let y = u32::from_le_bytes(f.ctl[lg_off + 4..lg_off + 8].try_into().unwrap());
                let z = u32::from_le_bytes(f.ctl[lg_off + 8..lg_off + 12].try_into().unwrap());
                let sh = u32::from_le_bytes(f.ctl[sh_off..sh_off + 4].try_into().unwrap());
                if x > 0 && y > 0 && z > 0 {
                    let shared_aligned = ((sh + 15) / 16) * 16;
                    facts.insert(key.clone(), ([x, y, z], shared_aligned));
                }
            }
        }
    }
    let mut packages: Vec<String> = writers.keys().cloned().collect();
    packages.sort();
    for (_, mut w) in writers {
        w.flush()?;
    }

    // 5. Write shader_map.tsv, shader_facts.tsv, shader_pairs.tsv
    if let Some(p) = out_map_path.parent() {
        fs::create_dir_all(p)?;
    }
    let mut map_txt = String::from(
        "# kind: evidence  on-device Rust shader split -> control section + code area keys\n\
         package\tindex\tstage\tdm_ctl_sha16\tsource\n",
    );
    for (pkg, idx, stage, key, src) in &map_rows {
        map_txt.push_str(&format!("{pkg}\t{idx}\t{stage}\t{key}\t{src}\n"));
    }
    fs::write(out_map_path, map_txt)?;

    let mut facts_txt = String::from(
        "# Answer table for translation queries (generated by shader_split_rs): key <TAB> fact JSON\n",
    );
    for (k, (local, shared)) in &facts {
        facts_txt.push_str(&format!(
            "{k}\t{{\"local\":[{},{},{}],\"shared\":{shared}}}\n",
            local[0], local[1], local[2]
        ));
    }
    fs::write(out_facts_path, facts_txt)?;

    let mut pairs_txt = String::from(
        "# kind: evidence  vertex / pixel shader pairs within variations: vertex key <TAB> pixel key\n",
    );
    for (a, b) in &pairs {
        pairs_txt.push_str(&format!("{a}\t{b}\n"));
    }
    fs::write(out_pairs_path, pairs_txt)?;

    Ok(ShaderSplitResult {
        shader_count: map_rows.len(),
        compute_facts_count: facts.len(),
        pair_count: pairs.len(),
        packages,
    })
}

fn may_contain_shaders(rel_path: &str, head: &[u8]) -> bool {
    let low = rel_path.to_ascii_lowercase();
    // Skip obvious media/audio formats that never hold NVN shaders
    for skip_ext in [
        ".webm", ".mp4", ".bik", ".bk2", ".usm", ".wav", ".ogg", ".opus", ".bfstm", ".bwav",
        ".bnk", ".wem", ".png", ".jpg", ".jpeg", ".bmp", ".ttf", ".otf",
    ] {
        if low.ends_with(skip_ext) {
            return false;
        }
    }
    if head.len() >= 8 {
        if &head[0..8] == b"BNSH\0\0\0\0" || &head[0..8] == b"UnityFS\0" {
            return true;
        }
    }
    if head.len() >= 4 {
        if &head[0..4] == b"SARC"
            || &head[0..4] == b"Yaz0"
            || &head[0..4] == b"BAHS"
            || &head[0..4] == b"KPKA"
            || &head[0..4] == b"SDF\0"
            || &head[0..4] == b"NDSR"
            || &head[0..4] == b"NDVE"
            || head[0..4] == [0x28, 0xB5, 0x2F, 0xFD]
            || head[0..4] == CTL_MAGIC
            || head[0..4] == GFX_MAGIC
            || head[0..4] == CS_MAGIC
        {
            return true;
        }
    }
    // Check common shader/archive extensions
    for ext in [
        ".bfsha", ".sharcb", ".bnsh", ".glslc", ".zs", ".zst", ".szs", ".sarc", ".pack", ".pak",
        ".blarc", ".esetb", ".ptcl", ".bin", ".dat", ".shader", ".assets", ".bundle", ".unity3d",
    ] {
        if low.ends_with(ext) {
            return true;
        }
    }
    false
}

fn hex_decode_8(hex16: &str) -> Result<[u8; 8]> {
    if hex16.len() != 16 {
        bail!("expected 16-char hex shader key, got '{}'", hex16);
    }
    let mut out = [0u8; 8];
    let b = hex16.as_bytes();
    for i in 0..8 {
        let hi = (b[2 * i] as char).to_digit(16).context("bad hex key")?;
        let lo = (b[2 * i + 1] as char).to_digit(16).context("bad hex key")?;
        out[i] = ((hi << 4) | lo) as u8;
    }
    Ok(out)
}

#[cfg(test)]
pub mod test_helpers {
    use super::*;

    /// Build a minimal valid BNSH containing 1 vertex + 1 pixel + 1 compute NVN1 shader.
    pub fn build_synthetic_bnsh() -> Vec<u8> {
        let mut vs_ctl = vec![0u8; 0x880];
        vs_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        vs_ctl[0x20..0x24].copy_from_slice(&0x880u32.to_le_bytes());
        let mut vs_code = vec![0u8; 0x90];
        vs_code[0..4].copy_from_slice(&GFX_MAGIC);
        // SPH word 0: stage = 1 (vs) in bits 10..13, type 1 in bits 0..4 => 0x0461
        vs_code[0x30..0x34].copy_from_slice(&0x0000_0461u32.to_le_bytes());
        vs_ctl[0x704..0x708].copy_from_slice(&(vs_code.len() as u32).to_le_bytes());

        let mut ps_ctl = vec![0u8; 0x880];
        ps_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        ps_ctl[0x20..0x24].copy_from_slice(&0x880u32.to_le_bytes());
        let mut ps_code = vec![0u8; 0xA0];
        ps_code[0..4].copy_from_slice(&GFX_MAGIC);
        // SPH word 0: stage = 5 (ps) => (5 << 10) | 0x62
        ps_code[0x30..0x34].copy_from_slice(&((5u32 << 10) | 0x62).to_le_bytes());
        ps_ctl[0x704..0x708].copy_from_slice(&(ps_code.len() as u32).to_le_bytes());

        let mut cs_ctl = vec![0u8; 0x880];
        cs_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        cs_ctl[0x20..0x24].copy_from_slice(&0x880u32.to_le_bytes());
        let mut cs_code = vec![0u8; 0x50];
        cs_code[0..4].copy_from_slice(&CS_MAGIC);
        cs_ctl[0x704..0x708].copy_from_slice(&(cs_code.len() as u32).to_le_bytes());
        // Compute local group 8x8x1 at +0x748, shared mem 260 bytes at +0x754 (rounds up to 272)
        cs_ctl[0x748..0x74C].copy_from_slice(&8u32.to_le_bytes());
        cs_ctl[0x74C..0x750].copy_from_slice(&8u32.to_le_bytes());
        cs_ctl[0x750..0x754].copy_from_slice(&1u32.to_le_bytes());
        cs_ctl[0x754..0x758].copy_from_slice(&260u32.to_le_bytes());

        // Layout:
        // 0x000: BNSH header
        // 0x060: grsc (nvar=1 at 0x7C, pvar=0x100 at 0x80)
        // 0x100: variation[0] (0x40B, prog=0x140 at +0x10)
        // 0x140: prog (0x40B: vs_sc at +0x08 -> 0x180, ps_sc at +0x28 -> 0x1A0, cs_sc at +0x30 -> 0x1C0)
        // 0x180: vs_sc (0x20B), 0x1A0: ps_sc (0x20B), 0x1C0: cs_sc (0x20B)
        // 0x200: payloads
        let mut buf = vec![0u8; 0x200];
        buf[0..8].copy_from_slice(b"BNSH\0\0\0\0");
        buf[0x60..0x64].copy_from_slice(b"grsc");
        buf[0x7C..0x80].copy_from_slice(&1u32.to_le_bytes());
        buf[0x80..0x88].copy_from_slice(&0x100u64.to_le_bytes());
        buf[0x110..0x118].copy_from_slice(&0x140u64.to_le_bytes());
        buf[0x148..0x150].copy_from_slice(&0x180u64.to_le_bytes()); // si=0 (vs)
        buf[0x168..0x170].copy_from_slice(&0x1A0u64.to_le_bytes()); // si=4 (ps)
        buf[0x170..0x178].copy_from_slice(&0x1C0u64.to_le_bytes()); // si=5 (cs)

        let mut append_stage = |sc_off: usize, ctl: &[u8], code: &[u8]| {
            let pctl = buf.len() as u64;
            buf.extend_from_slice(ctl);
            let pcode = buf.len() as u64;
            buf.extend_from_slice(code);
            buf[sc_off + 8..sc_off + 16].copy_from_slice(&pctl.to_le_bytes());
            buf[sc_off + 16..sc_off + 24].copy_from_slice(&pcode.to_le_bytes());
            buf[sc_off + 24..sc_off + 28].copy_from_slice(&(code.len() as u32).to_le_bytes());
            buf[sc_off + 28..sc_off + 32].copy_from_slice(&(ctl.len() as u32).to_le_bytes());
        };
        append_stage(0x180, &vs_ctl, &vs_code);
        append_stage(0x1A0, &ps_ctl, &ps_code);
        append_stage(0x1C0, &cs_ctl, &cs_code);
        buf
    }
}

#[cfg(test)]
mod tests {
    use super::test_helpers::*;
    use super::*;
    use crate::romfs_img::{HEAD_SIZE, MAGIC1};

    #[test]
    fn splits_bnsh_to_btcdbtcd_map_facts_and_pairs() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_shader_split_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let bnsh = build_synthetic_bnsh();
        // Pack into DMROMFS1 romfs.img
        let romfs_path = dir.join("romfs.img");
        let mut img_bytes = vec![0u8; HEAD_SIZE];
        let off = img_bytes.len() as u64;
        img_bytes.extend_from_slice(&bnsh);
        while img_bytes.len() % 16 != 0 {
            img_bytes.push(0);
        }
        let idx_off = img_bytes.len() as u64;
        let (cnt, idx) = RomfsImage::encode_tree_index(&[(
            "Shader/Test.bfsha".to_string(),
            off,
            bnsh.len() as u64,
            0,
        )])
        .unwrap();
        img_bytes.extend_from_slice(&idx);
        img_bytes[0..8].copy_from_slice(MAGIC1);
        img_bytes[8..16].copy_from_slice(&idx_off.to_le_bytes());
        img_bytes[16..24].copy_from_slice(&(idx.len() as u64).to_le_bytes());
        img_bytes[24..32].copy_from_slice(&cnt.to_le_bytes());
        fs::write(&romfs_path, &img_bytes).unwrap();

        let pkg_dir = dir.join("raw_shaders");
        let map_p = dir.join("shader_map.tsv");
        let facts_p = dir.join("shader_facts.tsv");
        let pairs_p = dir.join("shader_pairs.tsv");

        let res = split_shaders_from_image(
            &romfs_path,
            None,
            &pkg_dir,
            &map_p,
            &facts_p,
            &pairs_p,
            (0, 0),
        )
        .unwrap();
        assert_eq!(res.shader_count, 3);
        assert_eq!(res.compute_facts_count, 1);
        assert_eq!(res.pair_count, 1);

        // Verify BTCDBTCD record binary layout
        let vs_bin = fs::read(pkg_dir.join("vs_romfs.bin")).unwrap();
        assert_eq!(&vs_bin[0..8], b"BTCDBTCD");
        let nctl = u32::from_le_bytes(vs_bin[0x28..0x2C].try_into().unwrap()) as usize;
        let ncode = u32::from_le_bytes(vs_bin[0x2C..0x30].try_into().unwrap()) as usize;
        assert_eq!(nctl, 0x880);
        assert_eq!(ncode, 0x90);
        assert_eq!(vs_bin.len(), 0x38 + ncode + nctl);
        assert_eq!(&vs_bin[0x38..0x3C], &GFX_MAGIC);
        assert_eq!(&vs_bin[0x38 + ncode..0x38 + ncode + 4], &CTL_MAGIC);

        let facts_txt = fs::read_to_string(&facts_p).unwrap();
        assert!(facts_txt.contains(r#"{"local":[8,8,1],"shared":272}"#));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn malformed_sarc_and_sdf_do_not_panic() {
        // SARC with overflowing node_count * 16 / sfat_hdr_len
        let mut sarc = vec![0u8; 0x30];
        sarc[0..4].copy_from_slice(b"SARC");
        sarc[4..6].copy_from_slice(&0x14u16.to_le_bytes());
        sarc[6..8].copy_from_slice(&0xFEFFu16.to_le_bytes());
        sarc[0x14..0x18].copy_from_slice(b"SFAT");
        sarc[0x18..0x1A].copy_from_slice(&0xFFFFu16.to_le_bytes());
        sarc[0x1A..0x1C].copy_from_slice(&0xFFFFu16.to_le_bytes());
        assert!(unpack_sarc(&sarc).is_none());

        // SDF with overflowing stage offset (u64::MAX - 4)
        let mut sdf = vec![0u8; 0x120];
        sdf[0..4].copy_from_slice(b"SDF\0");
        sdf[4..6].copy_from_slice(&1u16.to_le_bytes());
        sdf[6..8].copy_from_slice(&1u16.to_le_bytes());
        sdf[0x20..0x28].copy_from_slice(&(u64::MAX - 4).to_le_bytes());
        let mut out = Vec::new();
        extract_sdf(&sdf, "malformed", &mut out);
        assert!(out.is_empty());
    }

    fn build_synthetic_ndsr(entries: &[(Vec<u8>, Vec<u8>)]) -> Vec<u8> {
        let mut buf = vec![0u8; 0x10 + (entries.len() + 1) * 16];
        buf[0..4].copy_from_slice(b"NDSR");
        for (i, (ctl, code)) in entries.iter().enumerate() {
            while buf.len() % 16 != 0 {
                buf.push(0);
            }
            let c_off = buf.len() as u32;
            buf.extend_from_slice(ctl);
            while buf.len() % 16 != 0 {
                buf.push(0);
            }
            let k_off = buf.len() as u32;
            buf.extend_from_slice(code);
            let rec = 0x10 + i * 16;
            buf[rec..rec + 4].copy_from_slice(&c_off.to_le_bytes());
            buf[rec + 4..rec + 8].copy_from_slice(&((ctl.len() as u32) << 4).to_le_bytes());
            buf[rec + 8..rec + 12].copy_from_slice(&k_off.to_le_bytes());
            buf[rec + 12..rec + 16].copy_from_slice(&((code.len() as u32) << 4).to_le_bytes());
        }
        buf
    }

    fn write_dmromfs1(path: &Path, files: &[(&str, &[u8])]) {
        let mut img_bytes = vec![0u8; HEAD_SIZE];
        let mut recs = Vec::with_capacity(files.len());
        for (rel, data) in files {
            let off = img_bytes.len() as u64;
            img_bytes.extend_from_slice(data);
            while img_bytes.len() % 16 != 0 {
                img_bytes.push(0);
            }
            recs.push((rel.to_string(), off, data.len() as u64, 0u8));
        }
        let idx_off = img_bytes.len() as u64;
        let (cnt, idx) = RomfsImage::encode_tree_index(&recs).unwrap();
        img_bytes.extend_from_slice(&idx);
        img_bytes[0..8].copy_from_slice(MAGIC1);
        img_bytes[8..16].copy_from_slice(&idx_off.to_le_bytes());
        img_bytes[16..24].copy_from_slice(&(idx.len() as u64).to_le_bytes());
        img_bytes[24..32].copy_from_slice(&cnt.to_le_bytes());
        fs::write(path, &img_bytes).unwrap();
    }

    #[test]
    fn splits_ndsr_and_filters_sibling_romfs_to_nvn2_only() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_shader_ndsr_sib_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        // Build NVN2 VS + PS inside an NDSR pack for aoc/3.img
        let mut vs2_ctl = vec![0u8; 0x80];
        vs2_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        vs2_ctl[4..8].copy_from_slice(&[0xC9, 0, 0, 0]);
        let mut vs2_code = vec![0u8; 0x40];
        vs2_code[0..4].copy_from_slice(&0x0000_0461u32.to_le_bytes()); // stage 1 (vs)
        vs2_ctl[0x44..0x48].copy_from_slice(&(vs2_code.len() as u32).to_le_bytes());

        let mut ps2_ctl = vec![0u8; 0x80];
        ps2_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        ps2_ctl[4..8].copy_from_slice(&[0xC9, 0, 0, 0]);
        let mut ps2_code = vec![0u8; 0x50];
        ps2_code[0..4].copy_from_slice(&((5u32 << 10) | 0x62).to_le_bytes()); // stage 5 (ps)
        ps2_ctl[0x44..0x48].copy_from_slice(&(ps2_code.len() as u32).to_le_bytes());

        let ndsr_aoc = build_synthetic_ndsr(&[(vs2_ctl, vs2_code), (ps2_ctl, ps2_code)]);
        let aoc3_path = dir.join("3.img");
        write_dmromfs1(&aoc3_path, &[("System/Rouleau/rouleau.bin", &ndsr_aoc)]);

        // Build NVN2 CS + NVN1 BNSH inside sibling romfs_programs/0.img
        let mut cs2_ctl = vec![0u8; 0x80];
        cs2_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        cs2_ctl[4..8].copy_from_slice(&[0xC9, 0, 0, 0]);
        cs2_ctl[0x56] = 5; // compute stage
        let cs2_code = vec![0xAAu8; 0x30];
        cs2_ctl[0x44..0x48].copy_from_slice(&(cs2_code.len() as u32).to_le_bytes());
        cs2_ctl[0x58..0x5C].copy_from_slice(&16u32.to_le_bytes());
        cs2_ctl[0x5C..0x60].copy_from_slice(&4u32.to_le_bytes());
        cs2_ctl[0x60..0x64].copy_from_slice(&1u32.to_le_bytes());
        cs2_ctl[0x64..0x68].copy_from_slice(&512u32.to_le_bytes());
        let ndsr_sib = build_synthetic_ndsr(&[(cs2_ctl, cs2_code)]);
        let bnsh_nvn1 = build_synthetic_bnsh();

        let sib0_path = dir.join("0.img");
        write_dmromfs1(
            &sib0_path,
            &[
                ("Shader/Sw1Legacy.bfsha", &bnsh_nvn1),
                ("Shader/Sw2Compute.bin", &ndsr_sib),
            ],
        );

        let pkg_dir = dir.join("raw_shaders");
        let map_p = dir.join("shader_map.tsv");
        let facts_p = dir.join("shader_facts.tsv");
        let pairs_p = dir.join("shader_pairs.tsv");

        let res = split_shaders_from_sources(
            &[aoc3_path],
            &[sib0_path],
            true, // Switch 2 mode: filter sibling romfs_programs to NVN2 only
            &[],
            &pkg_dir,
            &map_p,
            &facts_p,
            &pairs_p,
            (0, 0),
        )
        .unwrap();
        assert_eq!(res.shader_count, 3, "expected VS+PS from aoc/3.img NDSR + CS from 0.img NVN2 only");
        assert_eq!(res.pair_count, 1, "expected 1 NDSR (vs, ps) pair");
        assert_eq!(res.compute_facts_count, 1, "expected 1 NVN2 compute fact");

        let map_txt = fs::read_to_string(&map_p).unwrap();
        assert!(map_txt.contains("aoc/3.img:System/Rouleau/rouleau.bin#NDSR"));
        assert!(map_txt.contains("romfs_programs/0.img:Shader/Sw2Compute.bin#NDSR"));
        assert!(!map_txt.contains("Sw1Legacy.bfsha"), "Switch 1 NVN1 shader in sibling must be skipped");

        let facts_txt = fs::read_to_string(&facts_p).unwrap();
        assert!(facts_txt.contains(r#"{"local":[16,4,1],"shared":512}"#));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn bahs_skips_sharcfb_filters_strays_and_pairs_variations() {
        // 1. Reflection-only .sharcfb with matching file size and no CTL_MAGIC is skipped
        let mut sharcfb = vec![0u8; 0x40];
        let sharcfb_len = sharcfb.len() as u32;
        sharcfb[0..4].copy_from_slice(b"BAHS");
        sharcfb[8..12].copy_from_slice(&sharcfb_len.to_le_bytes());
        let mut out_fb = Vec::new();
        extract_bahs(&sharcfb, "test.sharcfb", &mut out_fb);
        assert!(out_fb.is_empty());

        // 2. Validated binary array keeps VS (kind 0) + PS (kind 1), assigns prog0#var0, and drops stray outside records
        let mut vs_ctl = vec![0u8; 0x80];
        vs_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        vs_ctl[4..8].copy_from_slice(&[0xC9, 0, 0, 0]);
        let mut vs_code = vec![0u8; 0x40];
        vs_code[0..4].copy_from_slice(&0x0000_0461u32.to_le_bytes()); // stage 1 (vs)
        vs_ctl[0x44..0x48].copy_from_slice(&(vs_code.len() as u32).to_le_bytes());

        let mut ps_ctl = vec![0u8; 0x80];
        ps_ctl[0..4].copy_from_slice(&CTL_MAGIC);
        ps_ctl[4..8].copy_from_slice(&[0xC9, 0, 0, 0]);
        let mut ps_code = vec![0u8; 0x40];
        ps_code[0..4].copy_from_slice(&((5u32 << 10) | 0x62).to_le_bytes()); // stage 5 (ps)
        ps_ctl[0x44..0x48].copy_from_slice(&(ps_code.len() as u32).to_le_bytes());

        // Layout:
        // 0x00..0x20: BAHS header
        // 0x20..0x68: binary array (asz=0x48, acnt=2, 2 * 0x20 records)
        //   rec0 @ 0x28: entry @ 0x38 (vs, code off 0x000)
        //   rec1 @ 0x48: entry @ 0x58 (ps, code off 0x100)
        // 0x68..0x80: program array (psz=0x18, pcnt=1, rec rs=0x10, base=0)
        // 0x80..0x90: stray false-positive descriptor-shaped entry pointing to vs_ctl
        // 0x90..0x110: vs_ctl
        // 0x110..0x190: ps_ctl
        // 0x190..0x2d0: code region (rsz=0x140; vs @ +0x000, ps @ +0x100)
        let region = 0x190usize;
        let rsz = 0x140usize;
        let mut d = vec![0u8; region + rsz];
        d[0..4].copy_from_slice(b"BAHS");
        d[0x18..0x1C].copy_from_slice(&(rsz as u32).to_le_bytes());
        d[0x1C..0x20].copy_from_slice(&(region as u32).to_le_bytes());

        // Binary array header
        d[0x20..0x24].copy_from_slice(&0x48u32.to_le_bytes());
        d[0x24..0x28].copy_from_slice(&2u32.to_le_bytes());
        // rec0 (vs, kind=0)
        d[0x28..0x2C].copy_from_slice(&0x20u32.to_le_bytes());
        d[0x2C..0x30].copy_from_slice(&0u32.to_le_bytes());
        d[0x38..0x3C].copy_from_slice(&0x000u32.to_le_bytes());
        d[0x40..0x44].copy_from_slice(&(vs_ctl.len() as u32).to_le_bytes());
        d[0x44..0x48].copy_from_slice(&((0x90i32 - 0x38i32)).to_le_bytes());
        // rec1 (ps, kind=1)
        d[0x48..0x4C].copy_from_slice(&0x20u32.to_le_bytes());
        d[0x4C..0x50].copy_from_slice(&1u32.to_le_bytes());
        d[0x58..0x5C].copy_from_slice(&0x100u32.to_le_bytes());
        d[0x60..0x64].copy_from_slice(&(ps_ctl.len() as u32).to_le_bytes());
        d[0x64..0x68].copy_from_slice(&((0x110i32 - 0x58i32)).to_le_bytes());

        // Program array header
        d[0x68..0x6C].copy_from_slice(&0x18u32.to_le_bytes());
        d[0x6C..0x70].copy_from_slice(&1u32.to_le_bytes());
        d[0x70..0x74].copy_from_slice(&0x10u32.to_le_bytes());
        d[0x7C..0x80].copy_from_slice(&0u32.to_le_bytes());

        // Stray false-positive entry @ 0x80 pointing to vs_ctl
        d[0x80..0x84].copy_from_slice(&0x000u32.to_le_bytes());
        d[0x88..0x8C].copy_from_slice(&(vs_ctl.len() as u32).to_le_bytes());
        d[0x8C..0x90].copy_from_slice(&((0x90i32 - 0x80i32)).to_le_bytes());

        d[0x90..0x110].copy_from_slice(&vs_ctl);
        d[0x110..0x190].copy_from_slice(&ps_ctl);
        d[region..region + vs_code.len()].copy_from_slice(&vs_code);
        d[region + 0x100..region + 0x100 + ps_code.len()].copy_from_slice(&ps_code);

        let mut out = Vec::new();
        extract_bahs(&d, "test.sharcb", &mut out);
        assert_eq!(out.len(), 2, "stray entry outside validated binary array must be dropped");
        assert_eq!(out[0].stage, "vs");
        assert_eq!(out[1].stage, "ps");
        assert_eq!(out[0].var_group.as_deref(), Some("test.sharcb#BAHS#prog0#var0"));
        assert_eq!(out[1].var_group.as_deref(), Some("test.sharcb#BAHS#prog0#var0"));
    }
}
