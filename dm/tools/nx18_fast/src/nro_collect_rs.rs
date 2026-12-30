//! Pure-Rust on-device NRR/NRO collector and rewriter (works on iOS and macOS).
//! Mirrors `dm/tools/nro_collect.py` and extends it with Yaz0 `.snro` decompression
//! (Breath of the Wild – Nintendo Switch 2 Edition's `.nro/libPorterDll.Nin_Ounce_NVN2.snro`
//! inside `aoc/3.img`) and multi-image scanning (`romfs.img`, `romfs_programs/*.img`, `aoc/*.img`).

use crate::ffi;
use crate::nso_rewrite::{
    load_nso_or_nro, module_defines_export, rewrite_loaded_module, BundledProfiles,
};
use crate::romfs_img::RomfsImage;
use anyhow::Result;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};

const ZSTD_MAGIC: [u8; 4] = [0x28, 0xB5, 0x2F, 0xFD];
const MAX_NRO_DECOMP_BYTES: usize = 256 << 20;
#[cfg(target_os = "ios")]
const MAX_ARCHIVE_SCAN_BYTES: u64 = 512 << 20;
#[cfg(not(target_os = "ios"))]
const MAX_ARCHIVE_SCAN_BYTES: u64 = 1536 << 20;

const ONLINE_SDKS: [(&str, &str); 1] = [("EOS_Platform_Create", "Epic Online Services SDK")];

#[derive(Debug, Clone)]
pub struct CollectedNro {
    pub name: String,
    pub sha256_hex: String,
    pub body: Vec<u8>,
    pub nrr_name: String,
    pub where_desc: String,
}

#[derive(Debug, Clone, Default)]
pub struct NroCollectOutcome {
    pub rewritten_nros: Vec<CollectedNro>,
    pub refused_count: usize,
    pub missing_hashes: Vec<String>,
}

/// Decompress up to `max_prefix` bytes of a Yaz0 stream (or the entire stream if `max_prefix >= out_len`).
/// Returns `Some((declared_out_len, bytes))` when the stream header is valid.
pub fn decompress_yaz0_prefix(data: &[u8], max_prefix: usize) -> Option<(usize, Vec<u8>)> {
    if data.len() < 16 || &data[0..4] != b"Yaz0" {
        return None;
    }
    let out_len = u32::from_be_bytes(data[4..8].try_into().unwrap()) as usize;
    if out_len == 0 || out_len > MAX_NRO_DECOMP_BYTES {
        return None;
    }
    let target = out_len.min(max_prefix);
    let mut out = Vec::with_capacity(target);
    let mut src = 16usize;
    let mut mask = 0u8;
    let mut header = 0u8;
    while out.len() < target && src < data.len() {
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
                if out.len() >= target {
                    break;
                }
                let b = out[out.len() - dist];
                out.push(b);
            }
        }
        mask >>= 1;
    }
    if out.len() == target {
        Some((out_len, out))
    } else {
        None
    }
}

/// Decompress a complete Yaz0 stream.
pub fn decompress_yaz0(data: &[u8]) -> Option<Vec<u8>> {
    if data.len() < 16 || &data[0..4] != b"Yaz0" {
        return None;
    }
    let out_len = u32::from_be_bytes(data[4..8].try_into().unwrap()) as usize;
    if out_len == 0 || out_len > MAX_NRO_DECOMP_BYTES {
        return None;
    }
    let (_, out) = decompress_yaz0_prefix(data, out_len)?;
    if out.len() == out_len {
        Some(out)
    } else {
        None
    }
}

/// Return the declared total size of an `NRO0` image header, or `0` if `h` is not an `NRO0` header.
#[inline]
pub fn nro_size(h: &[u8]) -> usize {
    if h.len() < 0x40 || &h[0x10..0x14] != b"NRO0" {
        return 0;
    }
    let n = u32::from_le_bytes(h[0x18..0x1C].try_into().unwrap()) as usize;
    if n > 0x40 && n < (1usize << 30) {
        n
    } else {
        0
    }
}

fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize().into()
}

fn hex_lower(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Parse an `NRR0` file (both Switch 1 v0 `0x340` and Switch 2 v1 `0x4c0` hash tables)
/// and insert `(sha256 -> nrr_basename)` into `out` (keeping the first NRR that named a hash).
pub fn parse_nrr_hashes(d: &[u8], nrr_basename: &str, out: &mut BTreeMap<[u8; 32], String>) {
    if d.len() < 6 || &d[0..4] != b"NRR0" {
        return;
    }
    // Version 1 (Switch 2 Ounce) adds 0x180 bytes to the NRR0 header.
    let hdr_off: usize = if d[5] == 1 { 0x4C0 } else { 0x340 };
    if d.len() < hdr_off + 8 {
        return;
    }
    let off = u32::from_le_bytes(d[hdr_off..hdr_off + 4].try_into().unwrap()) as usize;
    let cnt = u32::from_le_bytes(d[hdr_off + 4..hdr_off + 8].try_into().unwrap()) as usize;
    if off > d.len() {
        return;
    }
    let max_cnt = cnt.min((d.len() - off) / 32);
    for i in 0..max_cnt {
        let mut h = [0u8; 32];
        h.copy_from_slice(&d[off + 32 * i..off + 32 * i + 32]);
        out.entry(h).or_insert_with(|| nrr_basename.to_string());
    }
}

fn online_sdk_name(body: &[u8]) -> Option<&'static str> {
    for &(sym, label) in &ONLINE_SDKS {
        if module_defines_export(body, sym) {
            return Some(label);
        }
    }
    None
}

fn is_media_skip(rel_path: &str) -> bool {
    let low = rel_path.to_ascii_lowercase();
    for ext in [
        ".webm", ".mp4", ".bik", ".bk2", ".usm", ".wav", ".ogg", ".opus", ".bfstm", ".bwav",
        ".bnk", ".wem", ".png", ".jpg", ".jpeg", ".bmp", ".ttf", ".otf",
    ] {
        if low.ends_with(ext) {
            return true;
        }
    }
    false
}

/// Load `Pack/ZsDic.pack.zs` zstd dictionaries across any of the provided `RomfsImage`s.
pub fn load_zsdic_from_images(images: &[(&str, RomfsImage)]) -> HashMap<u32, Vec<u8>> {
    let mut dicts: HashMap<u32, Vec<u8>> = HashMap::new();
    for (_, img) in images {
        if let Some(ent_idx) = img.find("Pack/ZsDic.pack.zs") {
            let ent = &img.entries[ent_idx];
            if ent.kind == 1 && ent.size > 0 && ent.size <= (64 << 20) {
                if let Ok(raw) = img.read_entry(ent) {
                    for (did, bytes) in ffi::parse_zsdic_pack_zs(&raw) {
                        dicts.entry(did).or_insert(bytes);
                    }
                }
            }
        }
    }
    dicts
}

/// Scan all `image_paths` (`romfs.img`, `romfs_programs/*.img`, `aoc/*.img`) for `.nrr` manifests
/// and their registered NRO modules (loose `NRO0`, Yaz0 `.snro`, Zstd+`ZsDic` `.nro.zs`,
/// plain Zstd, LZ4 `.nrolz`, or embedded stored/zstd payloads), rewrite every non-refused NRO
/// into `patched_dir` + copy metadata into `dm_dir`, and emit `nro.tsv` in both directories.
pub fn collect_and_rewrite_nros(
    image_paths: &[PathBuf],
    patched_dir: &Path,
    dm_dir: &Path,
    title_id: &str,
    bundled: Option<&BundledProfiles>,
) -> Result<NroCollectOutcome> {
    let mut opened: Vec<(String, RomfsImage)> = Vec::new();
    for p in image_paths {
        if !p.is_file() {
            continue;
        }
        let Ok(img) = RomfsImage::open(p) else {
            continue;
        };
        let tag = p
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("romfs.img")
            .to_string();
        opened.push((tag, img));
    }
    if opened.is_empty() {
        return Ok(NroCollectOutcome::default());
    }

    // Pass 1: Collect every registered SHA-256 hash from all .nrr files across all images.
    let mut want: BTreeMap<[u8; 32], String> = BTreeMap::new();
    let mut img_files: Vec<Vec<(String, usize)>> = Vec::with_capacity(opened.len());
    for (_, img) in &opened {
        let mut files = img.file_paths();
        files.sort_by(|a, b| a.0.cmp(&b.0));
        for (rel, idx) in &files {
            if !rel.ends_with(".nrr") {
                continue;
            }
            let ent = &img.entries[*idx];
            if ent.size < 6 || ent.size > (16 << 20) {
                continue;
            }
            if let Ok(d) = img.read_entry(ent) {
                let base = rel.rsplit('/').next().unwrap_or(rel.as_str());
                parse_nrr_hashes(&d, base, &mut want);
            }
        }
        img_files.push(files);
    }

    if want.is_empty() {
        return Ok(NroCollectOutcome::default());
    }

    // Pass 2: Load Zstd dictionaries (Pack/ZsDic.pack.zs) if present.
    let zdicts = {
        let refs: Vec<(&str, &RomfsImage)> = opened.iter().map(|(t, i)| (t.as_str(), i)).collect();
        let mut dicts: HashMap<u32, Vec<u8>> = HashMap::new();
        for (_, img) in refs {
            if let Some(ent_idx) = img.find("Pack/ZsDic.pack.zs") {
                let ent = &img.entries[ent_idx];
                if ent.kind == 1 && ent.size > 0 && ent.size <= (64 << 20) {
                    if let Ok(raw) = img.read_entry(ent) {
                        for (did, bytes) in ffi::parse_zsdic_pack_zs(&raw) {
                            dicts.entry(did).or_insert(bytes);
                        }
                    }
                }
            }
        }
        dicts
    };

    // Map sha256 -> (where_path, how, raw_nro_bytes)
    let mut found: BTreeMap<[u8; 32], (String, String, Vec<u8>)> = BTreeMap::new();
    let mut fallback_candidates: Vec<(usize, String, usize)> = Vec::new();
    let threads = crate::par::default_threads().min(4);

    enum Pass3Outcome {
        Skip,
        Found([u8; 32], String, String, Vec<u8>),
        Fallback(usize, String, usize),
    }

    // Pass 3: Direct / single-file wrapper detection across all images (parallelized per batch).
    for (img_i, ((img_tag, img), files)) in opened.iter().zip(img_files.iter()).enumerate() {
        for batch in files.chunks(256) {
            if found.len() >= want.len() {
                break;
            }
            let outcomes = crate::par::par_map(batch, threads, |_, (rel, idx)| -> Pass3Outcome {
                if rel.ends_with(".nrr") || is_media_skip(rel) {
                    return Pass3Outcome::Skip;
                }
                let ent = &img.entries[*idx];
                if ent.size < 0x40 {
                    return Pass3Outcome::Skip;
                }
                let low = rel.to_ascii_lowercase();
                let rel_label = if img_tag == "romfs.img" {
                    rel.clone()
                } else {
                    format!("{img_tag}:{rel}")
                };

                // 3a. NERD Hagi `.nrolz`: big-endian u32 uncompressed size + raw LZ4 block.
                if low.ends_with(".nrolz") && ent.size <= (MAX_NRO_DECOMP_BYTES as u64) {
                    if let Ok(raw) = img.read_entry(ent) {
                        if raw.len() > 4 {
                            let usz = u32::from_be_bytes(raw[0..4].try_into().unwrap()) as usize;
                            if usz > 0x40 && usz <= MAX_NRO_DECOMP_BYTES {
                                if let Ok(body) = ffi::lz4_raw_decompress(&raw[4..], usz) {
                                    if nro_size(&body) == body.len() {
                                        let h = sha256_bytes(&body);
                                        if want.contains_key(&h) {
                                            return Pass3Outcome::Found(
                                                h,
                                                rel_label,
                                                "lz4".to_string(),
                                                body,
                                            );
                                        }
                                    }
                                }
                            }
                        }
                    }
                    return Pass3Outcome::Skip;
                }

                // Avoid double/triple-reading known compressed NRO extensions (.snro, .nro.zs).
                if low.ends_with(".snro") && ent.size <= (MAX_NRO_DECOMP_BYTES as u64) {
                    if let Ok(raw) = img.read_entry(ent) {
                        if raw.len() >= 4 && &raw[0..4] == b"Yaz0" {
                            if let Some(body) = decompress_yaz0(&raw) {
                                if nro_size(&body) == body.len() {
                                    let h = sha256_bytes(&body);
                                    if want.contains_key(&h) {
                                        return Pass3Outcome::Found(
                                            h,
                                            rel_label,
                                            "yaz0".to_string(),
                                            body,
                                        );
                                    }
                                }
                            }
                        }
                    }
                    return Pass3Outcome::Skip;
                }

                if low.ends_with(".nro.zs") && ent.size <= (MAX_NRO_DECOMP_BYTES as u64) {
                    if let Ok(raw) = img.read_entry(ent) {
                        if raw.len() >= 6 && raw[0..4] == ZSTD_MAGIC {
                            let did = ffi::zstd_frame_dict_id(&raw);
                            let dict_opt = if did != 0 {
                                zdicts.get(&did).map(|d| d.as_slice())
                            } else {
                                None
                            };
                            if did == 0 || dict_opt.is_some() {
                                let probe_end = raw.len().min(0x48000);
                                if let Ok(pref) =
                                    ffi::zstd_decompress_prefix(&raw[..probe_end], dict_opt, 0x40)
                                {
                                    let nsz = nro_size(&pref);
                                    if nsz > 0 && nsz <= MAX_NRO_DECOMP_BYTES {
                                        let dec_res = match dict_opt {
                                            Some(d) => ffi::zstd_decompress_with_dict(&raw, d, nsz),
                                            None => {
                                                #[cfg(has_zstd)]
                                                {
                                                    ffi::ZstdDStream::new().and_then(|mut ds| {
                                                        ds.decompress_all(&raw, nsz)
                                                    })
                                                }
                                                #[cfg(not(has_zstd))]
                                                {
                                                    Err(anyhow::anyhow!("no zstd"))
                                                }
                                            }
                                        };
                                        if let Ok(body) = dec_res {
                                            if body.len() == nsz {
                                                let h = sha256_bytes(&body);
                                                if want.contains_key(&h) {
                                                    let how = if did != 0 {
                                                        format!("zstd dictionary {did}")
                                                    } else {
                                                        "zstd".to_string()
                                                    };
                                                    return Pass3Outcome::Found(
                                                        h,
                                                        rel_label,
                                                        how,
                                                        body,
                                                    );
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    return Pass3Outcome::Skip;
                }

                let Ok(head) = img.read_entry_slice(ent, 0, 0x40) else {
                    return Pass3Outcome::Skip;
                };

                // 3b. Loose uncompressed NRO0 file.
                if nro_size(&head) as u64 == ent.size {
                    if let Ok(body) = img.read_entry(ent) {
                        let h = sha256_bytes(&body);
                        if want.contains_key(&h) {
                            return Pass3Outcome::Found(h, rel_label, "loose".to_string(), body);
                        }
                    }
                    return Pass3Outcome::Skip;
                }

                // 3c. Yaz0-compressed NRO (any Yaz0 file whose decompressed header is `NRO0`).
                if &head[0..4] == b"Yaz0" && ent.size <= (MAX_NRO_DECOMP_BYTES as u64) {
                    let probe_slice = if ent.size <= 0x40 {
                        head.clone()
                    } else {
                        img.read_entry_slice(ent, 0, 256.min(ent.size as usize))
                            .unwrap_or_else(|_| head.clone())
                    };
                    let looks_like_nro = match decompress_yaz0_prefix(&probe_slice, 0x40) {
                        Some((usz, pref)) => nro_size(&pref) == usz,
                        None => false,
                    };
                    if looks_like_nro {
                        if let Ok(raw) = img.read_entry(ent) {
                            if let Some(body) = decompress_yaz0(&raw) {
                                if nro_size(&body) == body.len() {
                                    let h = sha256_bytes(&body);
                                    if want.contains_key(&h) {
                                        return Pass3Outcome::Found(
                                            h,
                                            rel_label,
                                            "yaz0".to_string(),
                                            body,
                                        );
                                    }
                                }
                            }
                        }
                        return Pass3Outcome::Skip;
                    }
                }

                // 3d. Zstd-compressed NRO (with or without `Pack/ZsDic.pack.zs` dictionary).
                if head[0..4] == ZSTD_MAGIC && ent.size <= (MAX_NRO_DECOMP_BYTES as u64) {
                    let did = ffi::zstd_frame_dict_id(&head);
                    let dict_opt = if did != 0 {
                        zdicts.get(&did).map(|d| d.as_slice())
                    } else {
                        None
                    };
                    if did == 0 || dict_opt.is_some() {
                        let probe_len = (0x48000usize).min(ent.size as usize);
                        if let Ok(probe) = img.read_entry_slice(ent, 0, probe_len) {
                            if let Ok(pref) = ffi::zstd_decompress_prefix(&probe, dict_opt, 0x40) {
                                let nsz = nro_size(&pref);
                                if nsz > 0 && nsz <= MAX_NRO_DECOMP_BYTES {
                                    let raw_opt = if ent.size <= probe_len as u64 {
                                        Some(probe)
                                    } else {
                                        img.read_entry(ent).ok()
                                    };
                                    if let Some(raw) = raw_opt {
                                        let dec_res = match dict_opt {
                                            Some(d) => ffi::zstd_decompress_with_dict(&raw, d, nsz),
                                            None => {
                                                #[cfg(has_zstd)]
                                                {
                                                    ffi::ZstdDStream::new().and_then(|mut ds| {
                                                        ds.decompress_all(&raw, nsz)
                                                    })
                                                }
                                                #[cfg(not(has_zstd))]
                                                {
                                                    Err(anyhow::anyhow!("no zstd"))
                                                }
                                            }
                                        };
                                        if let Ok(body) = dec_res {
                                            if body.len() == nsz {
                                                let h = sha256_bytes(&body);
                                                if want.contains_key(&h) {
                                                    let how = if did != 0 {
                                                        format!("zstd dictionary {did}")
                                                    } else {
                                                        "zstd".to_string()
                                                    };
                                                    return Pass3Outcome::Found(
                                                        h,
                                                        rel_label,
                                                        how,
                                                        body,
                                                    );
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if &head[0..4] != b"CRA." && ent.size <= MAX_ARCHIVE_SCAN_BYTES {
                    Pass3Outcome::Fallback(img_i, rel_label, *idx)
                } else {
                    Pass3Outcome::Skip
                }
            });

            for o in outcomes {
                match o {
                    Pass3Outcome::Skip => {}
                    Pass3Outcome::Found(h, rel_label, how, body) => {
                        found.entry(h).or_insert((rel_label, how, body));
                    }
                    Pass3Outcome::Fallback(ii, rel_label, idx) => {
                        fallback_candidates.push((ii, rel_label, idx));
                    }
                }
            }
        }
    }

    // Pass 4: Fallback embedded scan inside remaining archive files if any wanted hashes are missing.
    if found.len() < want.len() {
        for batch in fallback_candidates.chunks(16) {
            if found.len() >= want.len() {
                break;
            }
            let per_item: Vec<Vec<([u8; 32], String, String, Vec<u8>)>> =
                crate::par::par_map(batch, threads, |_, (img_i, rel_label, idx)| {
                    let mut hits = Vec::new();
                    let img = &opened[*img_i].1;
                    let ent = &img.entries[*idx];
                    let Ok(buf) = img.read_entry(ent) else {
                        return hits;
                    };

                    // 4a. Embedded stored NRO0 headers
                    let mut pos = 0x10usize;
                    while pos + 4 <= buf.len() {
                        let Some(rel_p) = buf[pos..].windows(4).position(|w| w == b"NRO0") else {
                            break;
                        };
                        let p = pos + rel_p;
                        let s = p - 0x10;
                        pos = p + 4;
                        let n = nro_size(&buf[s..buf.len().min(s + 0x40)]);
                        if n > 0 && s + n <= buf.len() {
                            let body = &buf[s..s + n];
                            let h = sha256_bytes(body);
                            if want.contains_key(&h) {
                                hits.push((
                                    h,
                                    format!("{rel_label}+{s:#x}"),
                                    "stored".to_string(),
                                    body.to_vec(),
                                ));
                            }
                        }
                    }

                    // 4b. Embedded plain Zstd frames inflating to NRO0
                    #[cfg(has_zstd)]
                    {
                        let mut zpos = 0usize;
                        while zpos + 6 <= buf.len() {
                            let Some(rel_z) =
                                buf[zpos..].windows(4).position(|w| w == ZSTD_MAGIC)
                            else {
                                break;
                            };
                            let p = zpos + rel_z;
                            zpos = p + 4;
                            let did = ffi::zstd_frame_dict_id(&buf[p..]);
                            let dict_opt = if did != 0 {
                                match zdicts.get(&did) {
                                    Some(d) => Some(d.as_slice()),
                                    None => continue,
                                }
                            } else {
                                None
                            };
                            let probe_end = (p + 0x48000).min(buf.len());
                            if let Ok(pref) =
                                ffi::zstd_decompress_prefix(&buf[p..probe_end], dict_opt, 0x40)
                            {
                                let nsz = nro_size(&pref);
                                if nsz > 0 && nsz <= MAX_NRO_DECOMP_BYTES {
                                    let dec_res = match dict_opt {
                                        Some(d) => {
                                            ffi::zstd_decompress_with_dict(&buf[p..], d, nsz)
                                        }
                                        None => ffi::ZstdDStream::new()
                                            .and_then(|mut ds| ds.decompress_all(&buf[p..], nsz)),
                                    };
                                    if let Ok(body) = dec_res {
                                        if body.len() == nsz {
                                            let h = sha256_bytes(&body);
                                            if want.contains_key(&h) {
                                                hits.push((
                                                    h,
                                                    format!("{rel_label}+{p:#x}"),
                                                    "zstd".to_string(),
                                                    body,
                                                ));
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    hits
                });

            for hits in per_item {
                for (h, where_s, how, body) in hits {
                    found.entry(h).or_insert((where_s, how, body));
                }
            }
        }
    }

    // Pass 5: Rewrite accepted NROs in deterministic sorted SHA-256 order and emit nro.tsv.
    let missing_hashes: Vec<String> = want
        .keys()
        .filter(|h| !found.contains_key(*h))
        .map(|h| hex_lower(h))
        .collect();
    fs::create_dir_all(patched_dir)?;
    fs::create_dir_all(dm_dir)?;
    let mut refused_count = 0usize;
    let mut nro_idx = 0usize;

    enum Pass5Plan {
        Refused {
            row: String,
        },
        Rewrite {
            name: String,
            h_hex: String,
            nrr_name: String,
            where_str: String,
            how: String,
            body: Vec<u8>,
        },
    }

    let mut plan: Vec<Pass5Plan> = Vec::with_capacity(found.len());
    for (h, (where_str, how, body)) in found {
        let h_hex = hex_lower(&h);
        let nrr_name = want.get(&h).cloned().unwrap_or_default();
        if let Some(sdk_label) = online_sdk_name(&body) {
            plan.push(Pass5Plan::Refused {
                row: format!(
                    "refused\t{h_hex}\t{}\t{nrr_name}\t{how} {where_str} ({sdk_label})",
                    body.len()
                ),
            });
            refused_count += 1;
            continue;
        }
        let name = format!("nro{nro_idx}");
        nro_idx += 1;
        plan.push(Pass5Plan::Rewrite {
            name,
            h_hex,
            nrr_name,
            where_str,
            how,
            body,
        });
    }

    let pass5_out: Vec<(String, Option<CollectedNro>)> =
        crate::par::par_try_map(&plan, threads, |_, item| -> Result<(String, Option<CollectedNro>)> {
            match item {
                Pass5Plan::Refused { row } => Ok((row.clone(), None)),
                Pass5Plan::Rewrite {
                    name,
                    h_hex,
                    nrr_name,
                    where_str,
                    how,
                    body,
                } => {
                    let loaded = load_nso_or_nro(body, name)?;
                    rewrite_loaded_module(loaded, patched_dir, name, title_id, bundled)?;
                    for ext in [
                        "fixups.tsv",
                        "gates.bin",
                        "gates.tsv",
                        "cuts.tsv",
                        "obs.tsv",
                        "changed.tsv",
                    ] {
                        let src = patched_dir.join(format!("{name}.{ext}"));
                        if src.is_file() {
                            fs::copy(&src, dm_dir.join(format!("{name}.{ext}")))?;
                        }
                    }
                    let row = format!(
                        "{name}\t{h_hex}\t{}\t{nrr_name}\t{how} {where_str}",
                        body.len()
                    );
                    Ok((
                        row,
                        Some(CollectedNro {
                            name: name.clone(),
                            sha256_hex: h_hex.clone(),
                            body: body.clone(),
                            nrr_name: nrr_name.clone(),
                            where_desc: format!("{how} {where_str}"),
                        }),
                    ))
                }
            }
        })?;

    let mut rows: Vec<String> = Vec::with_capacity(pass5_out.len());
    let mut rewritten_nros: Vec<CollectedNro> = Vec::new();
    for (row, nro_opt) in pass5_out {
        rows.push(row);
        if let Some(nro) = nro_opt {
            rewritten_nros.push(nro);
        }
    }

    if !rows.is_empty() {
        let mut tsv = String::from("# name\tsha256\tsize\tnrr\twhere\n");
        for r in &rows {
            tsv.push_str(r);
            tsv.push('\n');
        }
        fs::write(patched_dir.join("nro.tsv"), &tsv)?;
        fs::write(dm_dir.join("nro.tsv"), &tsv)?;
    }

    if !missing_hashes.is_empty() {
        eprintln!(
            "[nx] nro_collect_rs: {} of {} registered NROs not found on disk (first {})",
            missing_hashes.len(),
            want.len(),
            missing_hashes[0]
        );
    }

    Ok(NroCollectOutcome {
        rewritten_nros,
        refused_count,
        missing_hashes,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(target_vendor = "apple")]
    use crate::cartridge_macho::{emit_cartridge_dylib, CartridgeSpec};
    use crate::romfs_img::{HEAD_SIZE, MAGIC1};

    /// Build a minimal valid uncompressed NRO0 binary (0x1000 text, 0x1000 ro, 0x1000 data).
    /// Optionally embeds a minimal MOD0 + .dynamic exporting `export_sym`.
    fn build_synthetic_nro0(export_sym: Option<&str>) -> Vec<u8> {
        let text_sz = 0x1000usize;
        let ro_sz = 0x1000usize;
        let data_sz = 0x1000usize;
        let total = text_sz + ro_sz + data_sz;
        let mut img = vec![0u8; total];
        // Branch at +0x00 and MOD0 offset at +0x04
        img[0..4].copy_from_slice(&0x1400_0020u32.to_le_bytes()); // b +0x80
        let mod0_off = if export_sym.is_some() { 0x1000u32 } else { 0u32 };
        img[4..8].copy_from_slice(&mod0_off.to_le_bytes());
        // NRO0 header at +0x10..0x80
        img[0x10..0x14].copy_from_slice(b"NRO0");
        img[0x18..0x1C].copy_from_slice(&(total as u32).to_le_bytes());
        img[0x20..0x24].copy_from_slice(&0u32.to_le_bytes());
        img[0x24..0x28].copy_from_slice(&(text_sz as u32).to_le_bytes());
        img[0x28..0x2C].copy_from_slice(&(text_sz as u32).to_le_bytes());
        img[0x2C..0x30].copy_from_slice(&(ro_sz as u32).to_le_bytes());
        img[0x30..0x34].copy_from_slice(&((text_sz + ro_sz) as u32).to_le_bytes());
        img[0x34..0x38].copy_from_slice(&(data_sz as u32).to_le_bytes());
        img[0x38..0x3C].copy_from_slice(&0x2000u32.to_le_bytes()); // bss
        for i in 0..16 {
            img[0x40 + i] = 0x30 + i as u8;
        }
        // Put an x18-touching instruction and an SVC at +0x80 and +0x84 inside text
        img[0x80..0x84].copy_from_slice(&0xF940_0640u32.to_le_bytes()); // ldr x0, [x18, #8]
        img[0x84..0x88].copy_from_slice(&0xD400_04E1u32.to_le_bytes()); // svc #0x27
        img[0x88..0x8C].copy_from_slice(&0xD65F_03C0u32.to_le_bytes()); // ret

        if let Some(sym) = export_sym {
            // MOD0 at 0x1000, .dynamic at 0x1040, .dynsym at 0x1100 (2 syms), .dynstr at 0x1130
            let m = 0x1000usize;
            img[m..m + 4].copy_from_slice(b"MOD0");
            img[m + 4..m + 8].copy_from_slice(&0x40i32.to_le_bytes());
            let d = 0x1040usize;
            // DT_STRTAB = 5 -> 0x1130
            img[d..d + 8].copy_from_slice(&5i64.to_le_bytes());
            img[d + 8..d + 16].copy_from_slice(&0x1130u64.to_le_bytes());
            // DT_SYMTAB = 6 -> 0x1100
            img[d + 16..d + 24].copy_from_slice(&6i64.to_le_bytes());
            img[d + 24..d + 32].copy_from_slice(&0x1100u64.to_le_bytes());
            // DT_STRSZ = 10 -> 0x100
            img[d + 32..d + 40].copy_from_slice(&10i64.to_le_bytes());
            img[d + 40..d + 48].copy_from_slice(&0x100u64.to_le_bytes());
            // sym[1] at 0x1118: st_name=1, st_shndx=1 (defined)
            let s1 = 0x1118usize;
            img[s1..s1 + 4].copy_from_slice(&1u32.to_le_bytes());
            img[s1 + 6..s1 + 8].copy_from_slice(&1u16.to_le_bytes());
            // dynstr at 0x1130: "\0<sym>\0"
            let sb = sym.as_bytes();
            img[0x1131..0x1131 + sb.len()].copy_from_slice(sb);
        }
        img
    }

    /// Trivial valid Yaz0 encoder using literal-only 8-byte groups (valid Yaz0 stream).
    fn encode_yaz0_literals(plain: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(16 + plain.len() + plain.len() / 8 + 8);
        out.extend_from_slice(b"Yaz0");
        out.extend_from_slice(&(plain.len() as u32).to_be_bytes());
        out.extend_from_slice(&[0u8; 8]);
        for chunk in plain.chunks(8) {
            out.push(0xFF);
            out.extend_from_slice(chunk);
        }
        out
    }

    fn build_nrr(version: u8, hashes: &[[u8; 32]]) -> Vec<u8> {
        let hdr_off = if version == 1 { 0x4C0usize } else { 0x340usize };
        let hash_off = hdr_off + 0x20;
        let mut buf = vec![0u8; hash_off + hashes.len() * 32];
        buf[0..4].copy_from_slice(b"NRR0");
        buf[5] = version;
        buf[hdr_off..hdr_off + 4].copy_from_slice(&(hash_off as u32).to_le_bytes());
        buf[hdr_off + 4..hdr_off + 8].copy_from_slice(&(hashes.len() as u32).to_le_bytes());
        for (i, h) in hashes.iter().enumerate() {
            buf[hash_off + i * 32..hash_off + (i + 1) * 32].copy_from_slice(h);
        }
        buf
    }

    fn write_dmromfs1(path: &Path, files: &[(&str, &[u8])]) {
        let mut img = vec![0u8; HEAD_SIZE];
        let mut ents = Vec::with_capacity(files.len());
        for &(rel, data) in files {
            while img.len() % 16 != 0 {
                img.push(0);
            }
            let off = img.len() as u64;
            img.extend_from_slice(data);
            ents.push((rel.to_string(), off, data.len() as u64, 0u8));
        }
        while img.len() % 16 != 0 {
            img.push(0);
        }
        let idx_off = img.len() as u64;
        let (cnt, idx) = RomfsImage::encode_tree_index(&ents).unwrap();
        img.extend_from_slice(&idx);
        img[0..8].copy_from_slice(MAGIC1);
        img[8..16].copy_from_slice(&idx_off.to_le_bytes());
        img[16..24].copy_from_slice(&(idx.len() as u64).to_le_bytes());
        img[24..32].copy_from_slice(&cnt.to_le_bytes());
        fs::write(path, img).unwrap();
    }

    #[test]
    fn collects_yaz0_snro_from_aoc_refuses_eos_rewrites_and_embeds_in_macho() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_nro_collect_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let porter_nro = build_synthetic_nro0(Some("PorterEntry"));
        let eos_nro = build_synthetic_nro0(Some("EOS_Platform_Create"));
        let porter_hash = sha256_bytes(&porter_nro);
        let eos_hash = sha256_bytes(&eos_nro);

        // Switch 2 v1 NRR in romfs.img registering both NROs; Porter NRO is Yaz0 .snro in aoc/3.img
        let nrr_v1 = build_nrr(1, &[porter_hash, eos_hash]);
        let porter_snro = encode_yaz0_literals(&porter_nro);

        let romfs_path = dir.join("romfs.img");
        let aoc3_path = dir.join("3.img");
        write_dmromfs1(
            &romfs_path,
            &[
                (".nrr/AllDll.Nin_Ounce_NVN2.nrr", &nrr_v1),
                ("nro/EOSSDK.nro", &eos_nro),
            ],
        );
        write_dmromfs1(
            &aoc3_path,
            &[(".nro/libPorterDll.Nin_Ounce_NVN2.snro", &porter_snro)],
        );

        let patched_dir = dir.join("patched");
        let dm_dir = dir.join("dm");
        let out = collect_and_rewrite_nros(
            &[romfs_path, aoc3_path],
            &patched_dir,
            &dm_dir,
            "04007EF00011E001",
            None,
        )
        .unwrap();

        assert_eq!(out.rewritten_nros.len(), 1);
        assert_eq!(out.refused_count, 1);
        assert!(out.missing_hashes.is_empty());
        assert_eq!(out.rewritten_nros[0].name, "nro0");
        assert_eq!(out.rewritten_nros[0].sha256_hex, hex_lower(&porter_hash));

        // Verify NRO0 header at +0x10..0x80 remained intact for loader.c:1158-1160!
        let patched_nro = fs::read(patched_dir.join("nro0.patched.bin")).unwrap();
        assert_eq!(&patched_nro[0x10..0x14], b"NRO0");
        assert_eq!(
            u32::from_le_bytes(patched_nro[0x30..0x34].try_into().unwrap()),
            0x2000
        );
        assert_eq!(
            u32::from_le_bytes(patched_nro[0x34..0x38].try_into().unwrap()),
            0x1000
        );

        let nro_tsv = fs::read_to_string(dm_dir.join("nro.tsv")).unwrap();
        assert!(nro_tsv.contains(&format!("nro0\t{}", hex_lower(&porter_hash))));
        assert!(nro_tsv.contains(&format!("refused\t{}", hex_lower(&eos_hash))));

        // Also build a dummy main module and confirm cartridge_macho emits packed NRO sections!
        #[cfg(target_vendor = "apple")]
        {
            let main_nso = crate::nso_rewrite::test_helpers::build_nso0(
                &vec![0xD503_201Fu32.to_le_bytes(); 1024].concat(),
                &vec![0u8; 0x1000],
                &vec![0u8; 0x1000],
                0x1000,
                false,
            );
            let main_path = dir.join("main");
            fs::write(&main_path, &main_nso).unwrap();
            crate::nso_rewrite::rewrite_module(&main_path, &patched_dir, "main", "04007EF00011E001", None)
                .unwrap();

            let dylib_path = dir.join("Game_04007EF00011E001");
            emit_cartridge_dylib(&CartridgeSpec {
                patched_dir: patched_dir.to_string_lossy().into_owned(),
                modules: vec!["main".to_string()],
                tag: String::new(),
                jit_path: None,
                install_name: "@rpath/Game_04007EF00011E001.framework/Game_04007EF00011E001".to_string(),
                out_dylib_path: dylib_path.to_string_lossy().into_owned(),
                min_ios: "27.2".to_string(),
            })
            .unwrap();

            let dylib = fs::read(&dylib_path).unwrap();
            assert!(dylib.windows(12).any(|w| w == b"__dm_nro_tab"));
            assert!(dylib.windows(11).any(|w| w == b"__dm_nro_x0"));
            assert!(dylib.windows(11).any(|w| w == b"__dm_nro_x1"));
            assert!(dylib.windows(10).any(|w| w == b"__DM_NRO_W"));
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(all(has_zstd, not(target_os = "ios")))]
    #[test]
    fn collects_zstd_dict_nro_zs_from_zsdic_pack() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_nro_zsdic_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let nro = build_synthetic_nro0(Some("TotkPorter"));
        let nro_hash = sha256_bytes(&nro);
        let nrr_v0 = build_nrr(0, &[nro_hash]);

        // Build a synthetic zstd dictionary (magic 0xEC30A437 + dict_id=0x12345678) via zdict_train
        // or raw-content dictionary (use zdict_train with repeated slices of nro).
        let samples: Vec<Vec<u8>> = (0..16)
            .map(|i| {
                let mut v = vec![(i as u8).wrapping_mul(17); 256];
                v.extend_from_slice(&nro[0..256]);
                v
            })
            .collect();
        let dict = ffi::zdict_train(&samples, 4096).expect("zdict_train must produce a dict");
        assert_eq!(&dict[0..4], &[0x37, 0xA4, 0x30, 0xEC]);

        let cdict = ffi::ZstdCDict::new(&dict, 3).unwrap();
        let mut cctx = ffi::ZstdCCtx::new().unwrap();
        let comp_nro = cctx.compress_dict(&nro, &cdict).unwrap();
        assert_ne!(ffi::zstd_frame_dict_id(&comp_nro), 0);

        // Wrap `dict` inside a minimal little-endian SARC and plain-zstd compress it as Pack/ZsDic.pack.zs
        let mut sarc = Vec::new();
        let data_off = 0x50u32;
        sarc.extend_from_slice(b"SARC");
        sarc.extend_from_slice(&0x14u16.to_le_bytes()); // hdr_len
        sarc.extend_from_slice(&0xFEFFu16.to_le_bytes()); // BOM LE
        sarc.extend_from_slice(&(data_off + dict.len() as u32).to_le_bytes());
        sarc.extend_from_slice(&data_off.to_le_bytes());
        sarc.extend_from_slice(&0x0100u16.to_le_bytes());
        sarc.extend_from_slice(&0u16.to_le_bytes());
        // SFAT at 0x14
        sarc.extend_from_slice(b"SFAT");
        sarc.extend_from_slice(&0x0Cu16.to_le_bytes());
        sarc.extend_from_slice(&1u16.to_le_bytes());
        sarc.extend_from_slice(&0x65u32.to_le_bytes());
        // Node 0: hash, attrs, start=0, end=dict.len()
        sarc.extend_from_slice(&0u32.to_le_bytes());
        sarc.extend_from_slice(&0u32.to_le_bytes());
        sarc.extend_from_slice(&0u32.to_le_bytes());
        sarc.extend_from_slice(&(dict.len() as u32).to_le_bytes());
        // SFNT at 0x30
        sarc.extend_from_slice(b"SFNT");
        sarc.extend_from_slice(&8u16.to_le_bytes());
        sarc.extend_from_slice(&0u16.to_le_bytes());
        sarc.resize(data_off as usize, 0);
        sarc.extend_from_slice(&dict);
        let zsdic_pack_zs = cctx.compress(&sarc, 3).unwrap();

        let romfs_path = dir.join("romfs.img");
        write_dmromfs1(
            &romfs_path,
            &[
                (".nrr/AllDll.nrr", &nrr_v0),
                ("Pack/ZsDic.pack.zs", &zsdic_pack_zs),
                (".nro/libPorterDll.Nin_Ounce_NVN2.nro.zs", &comp_nro),
            ],
        );

        let patched_dir = dir.join("patched");
        let dm_dir = dir.join("dm");
        let out = collect_and_rewrite_nros(
            &[romfs_path],
            &patched_dir,
            &dm_dir,
            "0400F2C0115B6001",
            None,
        )
        .unwrap();

        assert_eq!(out.rewritten_nros.len(), 1);
        assert!(out.missing_hashes.is_empty());
        assert_eq!(out.rewritten_nros[0].sha256_hex, hex_lower(&nro_hash));

        let _ = fs::remove_dir_all(&dir);
    }
}
