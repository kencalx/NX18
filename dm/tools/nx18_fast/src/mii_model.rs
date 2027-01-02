//! MiiModel (0100000000000802) system data extractor and validator.
//! Accepts:
//!   1. A pre-extracted folder containing the 6 `.dat` files (zero `prod.keys` needed),
//!   2. A single `.nca` file (or `<id>.nca/00` directory) or `.nsp` (PFS0),
//!   3. A Switch firmware directory of NCAs, or
//!   4. A Switch firmware `.zip` archive (Stored or Deflate entries).
//! Security rule: NEVER include `prod.keys` values or hex key material in logs or error messages.

use crate::ffi;
use crate::nx_archive::{
    enumerate_switch_romfs, FileStorage, NcaReader, Pfs0Reader, ProdKeys, ReadAt, SubStorage,
    VecStorage,
};
use anyhow::{anyhow, bail, Context, Result};
use flate2::read::DeflateDecoder;
use serde::Serialize;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub const MIIMODEL_TITLE_ID: u64 = 0x0100_0000_0000_0802;

pub const MIIMODEL_TEX_FILES: [&str; 4] = [
    "NXTextureLowLinear.dat",
    "NXTextureLowSRGB.dat",
    "NXTextureMidLinear.dat",
    "NXTextureMidSRGB.dat",
];
pub const MIIMODEL_SHAPE_FILES: [&str; 2] = ["ShapeMid.dat", "ShapeHigh.dat"];
pub const MIIMODEL_ALL_FILES: [&str; 6] = [
    "NXTextureLowLinear.dat",
    "NXTextureLowSRGB.dat",
    "NXTextureMidLinear.dat",
    "NXTextureMidSRGB.dat",
    "ShapeMid.dat",
    "ShapeHigh.dat",
];

const MII_TEX_HDR_SIZE: usize = 0x64 + 0x1c * 327; // 0x2428
const MII_SHAPE_STANDIN_SIZE: u64 = 0x14de0 + 43; // 0x14e0b
const MII_MESH_STANDIN: u32 = 0x20;
const MAX_ZIP_NCA_BYTES: usize = 128 << 20;
const MAX_ZIP_DAT_BYTES: usize = 64 << 20;

#[derive(Debug, Clone, Serialize)]
pub struct MiiModelExtractReport {
    pub source_kind: String,
    pub out_dir: String,
    pub file_count: usize,
    pub total_bytes: u64,
    pub optimized_submeshes: usize,
}

fn validate_tex_dat(path: &Path) -> Result<u64> {
    let meta = fs::metadata(path).with_context(|| format!("stat {}", path.display()))?;
    let file_len = meta.len();
    if file_len <= MII_TEX_HDR_SIZE as u64 {
        bail!(
            "{} is a stand-in or empty MiiModel texture file ({} bytes)",
            path.file_name().and_then(|s| s.to_str()).unwrap_or("texture"),
            file_len
        );
    }
    let mut f = File::open(path).with_context(|| format!("open {}", path.display()))?;
    let mut hdr = vec![0u8; MII_TEX_HDR_SIZE];
    f.read_exact(&mut hdr)?;
    let mut valid_entries = 0usize;
    for i in 0..327 {
        let e = &hdr[0x64 + i * 0x1c..0x64 + (i + 1) * 0x1c];
        let off = u32::from_le_bytes(e[0..4].try_into().unwrap()) as u64;
        let inf = u32::from_le_bytes(e[4..8].try_into().unwrap());
        let sto = u32::from_le_bytes(e[8..12].try_into().unwrap()) as u64;
        let w = u16::from_le_bytes(e[0x14..0x16].try_into().unwrap());
        let h = u16::from_le_bytes(e[0x16..0x18].try_into().unwrap());
        if sto == 0 {
            continue;
        }
        if off < MII_TEX_HDR_SIZE as u64 || off.saturating_add(sto) > file_len {
            bail!(
                "{} has out-of-bounds texture entry {i}",
                path.file_name().and_then(|s| s.to_str()).unwrap_or("texture")
            );
        }
        if w > 0 && h > 0 && inf > 0 {
            valid_entries += 1;
        }
    }
    if valid_entries == 0 {
        bail!(
            "{} is a stand-in or empty MiiModel texture archive (0 populated entries)",
            path.file_name().and_then(|s| s.to_str()).unwrap_or("texture")
        );
    }
    Ok(file_len)
}

fn validate_shape_dat(path: &Path) -> Result<u64> {
    let meta = fs::metadata(path).with_context(|| format!("stat {}", path.display()))?;
    let file_len = meta.len();
    if file_len <= MII_SHAPE_STANDIN_SIZE {
        bail!(
            "{} is a stand-in or empty MiiModel shape file ({} bytes)",
            path.file_name().and_then(|s| s.to_str()).unwrap_or("shape"),
            file_len
        );
    }
    let mut f = File::open(path).with_context(|| format!("open {}", path.display()))?;
    let mut hdr = vec![0u8; 0x6c + 0x58 * 16];
    f.read_exact(&mut hdr)?;
    let face0 = &hdr[0x6c + 4 * 0x58..0x6c + 5 * 0x58];
    let off = u32::from_le_bytes(face0[0..4].try_into().unwrap()) as u64;
    let inf = u32::from_le_bytes(face0[4..8].try_into().unwrap());
    let sto = u32::from_le_bytes(face0[8..12].try_into().unwrap()) as u64;
    if inf <= MII_MESH_STANDIN || sto == 0 || off.saturating_add(sto) > file_len {
        bail!(
            "{} is a stand-in or invalid MiiModel shape archive",
            path.file_name().and_then(|s| s.to_str()).unwrap_or("shape")
        );
    }
    Ok(file_len)
}

pub fn validate_mii_model_dir(dir: &Path) -> Result<u64> {
    let mut total = 0u64;
    for name in MIIMODEL_TEX_FILES {
        let p = dir.join(name);
        if !p.is_file() {
            bail!("missing required MiiModel texture file {name}");
        }
        total = total.saturating_add(validate_tex_dat(&p)?);
    }
    for name in MIIMODEL_SHAPE_FILES {
        let p = dir.join(name);
        if !p.is_file() {
            bail!("missing required MiiModel shape file {name}");
        }
        total = total.saturating_add(validate_shape_dat(&p)?);
    }
    Ok(total)
}

fn find_plain_dat_dir(dir: &Path) -> Option<PathBuf> {
    for cand in [dir.to_path_buf(), dir.join("romfs"), dir.join("RomFS")] {
        if MIIMODEL_ALL_FILES.iter().all(|f| cand.join(f).is_file()) {
            return Some(cand);
        }
    }
    None
}

fn install_staged_dir(stage_dir: &Path, out_dir: &Path) -> Result<(u64, usize)> {
    let _ = validate_mii_model_dir(stage_dir)?;
    fs::create_dir_all(out_dir).with_context(|| format!("create {}", out_dir.display()))?;
    let mut total = 0u64;
    let mut optimized_submeshes = 0usize;
    for name in MIIMODEL_ALL_FILES {
        let src = stage_dir.join(name);
        let dst = out_dir.join(name);
        let tmp = out_dir.join(format!(".{name}.tmp.{}", std::process::id()));
        if MIIMODEL_SHAPE_FILES.contains(&name) {
            let src_len = fs::metadata(&src)
                .with_context(|| format!("stat {name}"))?
                .len();
            if src_len <= MAX_ZIP_DAT_BYTES as u64 {
                let raw = fs::read(&src).with_context(|| format!("read {name}"))?;
                let (final_bytes, count) =
                    match crate::mesh_tools::optimize_mii_shape_dat_bytes(&raw) {
                        Ok((opt_bytes, c)) if opt_bytes.len() > MII_SHAPE_STANDIN_SIZE as usize => {
                            (opt_bytes, c)
                        }
                        _ => (raw, 0),
                    };
                optimized_submeshes += count;
                total = total.saturating_add(final_bytes.len() as u64);
                if let Err(e) = fs::write(&tmp, &final_bytes) {
                    let _ = fs::remove_file(&tmp);
                    return Err(e).with_context(|| format!("stage {name}"));
                }
            } else {
                let copied = match fs::copy(&src, &tmp) {
                    Ok(n) => n,
                    Err(e) => {
                        let _ = fs::remove_file(&tmp);
                        return Err(e).with_context(|| format!("stage {name}"));
                    }
                };
                total = total.saturating_add(copied);
            }
        } else {
            let copied = match fs::copy(&src, &tmp) {
                Ok(n) => n,
                Err(e) => {
                    let _ = fs::remove_file(&tmp);
                    return Err(e).with_context(|| format!("stage {name}"));
                }
            };
            total = total.saturating_add(copied);
        }
        if let Err(e) = fs::rename(&tmp, &dst) {
            let _ = fs::remove_file(&tmp);
            return Err(e).with_context(|| format!("install {name}"));
        }
    }
    Ok((total, optimized_submeshes))
}

fn nca_header_title_id(hdr_raw: &[u8; 0x400], keys: &ProdKeys) -> Option<u64> {
    let magic = &hdr_raw[0x200..0x204];
    if magic == b"DNCA" || magic == b"NCA3" || magic == b"NCA2" {
        return Some(u64::from_le_bytes(hdr_raw[0x210..0x218].try_into().ok()?));
    }
    let hkey = keys.header_key().ok()?;
    let mut dec = hdr_raw.to_vec();
    ffi::aes128_xts_nintendo_decrypt(&hkey, 0, &mut dec).ok()?;
    let dec_magic = &dec[0x200..0x204];
    if dec_magic == b"NCA3" || dec_magic == b"NCA2" {
        return Some(u64::from_le_bytes(dec[0x210..0x218].try_into().ok()?));
    }
    None
}

fn extract_from_nca_storage(
    storage: Arc<dyn ReadAt>,
    keys: &ProdKeys,
    stage_dir: &Path,
) -> Result<bool> {
    if storage.len() < 0xC00 {
        return Ok(false);
    }
    let mut first = [0u8; 0x400];
    if storage.read_exact_at(0, &mut first).is_err() {
        return Ok(false);
    }
    if nca_header_title_id(&first, keys) != Some(MIIMODEL_TITLE_ID) {
        return Ok(false);
    }
    let nca = NcaReader::open(storage, keys)?;
    if nca.title_id != MIIMODEL_TITLE_ID {
        return Ok(false);
    }
    for sec in &nca.sections {
        if sec.fs_type != 0 {
            continue;
        }
        let romfs = nca.open_section_data(sec)?;
        let files = enumerate_switch_romfs(romfs.as_ref())?;
        let mut by_name: HashMap<String, (u64, u64)> = HashMap::new();
        for f in files {
            let base = f.path.rsplit('/').next().unwrap_or(&f.path).to_string();
            if MIIMODEL_ALL_FILES.contains(&base.as_str()) {
                by_name.insert(base, (f.ivfc_offset, f.size));
            }
        }
        if MIIMODEL_ALL_FILES.iter().all(|n| by_name.contains_key(*n)) {
            fs::create_dir_all(stage_dir)?;
            let mut buf = vec![0u8; 1 << 20];
            for name in MIIMODEL_ALL_FILES {
                let (off, sz) = by_name[name];
                let mut out_f = File::create(stage_dir.join(name))?;
                let mut rem = sz;
                let mut cur = off;
                while rem > 0 {
                    let take = rem.min(buf.len() as u64) as usize;
                    romfs.read_exact_at(cur, &mut buf[..take])?;
                    out_f.write_all(&buf[..take])?;
                    cur += take as u64;
                    rem -= take as u64;
                }
            }
            return Ok(true);
        }
    }
    Ok(false)
}

fn collect_candidate_ncas(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    if depth > 4 {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<_> = rd.filter_map(|e| e.ok()).collect();
    entries.sort_by_key(|e| e.file_name());
    for ent in entries {
        let p = ent.path();
        let name = ent.file_name().to_string_lossy().to_lowercase();
        if name.starts_with('.') {
            continue;
        }
        if p.is_file() {
            if name.ends_with(".nca") || name == "00" || name.ends_with(".nsp") {
                out.push(p);
            }
        } else if p.is_dir() {
            if name.ends_with(".nca") && p.join("00").is_file() {
                out.push(p.join("00"));
            } else {
                collect_candidate_ncas(&p, depth + 1, out);
            }
        }
    }
}

struct ZipEntryMeta {
    name: String,
    method: u16,
    comp_size: u64,
    uncomp_size: u64,
    local_header_off: u64,
}

fn read_zip_entries(storage: &Arc<FileStorage>) -> Result<Vec<ZipEntryMeta>> {
    let total = storage.len();
    if total < 22 {
        bail!("file too small to be a ZIP archive");
    }
    let tail_len = (total.min(65_557)) as usize;
    let tail_off = total - tail_len as u64;
    let tail = storage.read_vec(tail_off, tail_len)?;

    let mut eocd_pos = None;
    for i in (0..=tail_len - 22).rev() {
        if &tail[i..i + 4] == b"PK\x05\x06" {
            let comment_len = u16::from_le_bytes(tail[i + 20..i + 22].try_into().unwrap()) as usize;
            if i + 22 + comment_len == tail_len {
                eocd_pos = Some(i);
                break;
            }
        }
    }
    let eocd_rel = eocd_pos.ok_or_else(|| anyhow!("ZIP End of Central Directory not found"))?;
    let eocd = &tail[eocd_rel..eocd_rel + 22];
    let mut cd_count = u16::from_le_bytes(eocd[10..12].try_into().unwrap()) as u64;
    let mut cd_size = u32::from_le_bytes(eocd[12..16].try_into().unwrap()) as u64;
    let mut cd_off = u32::from_le_bytes(eocd[16..20].try_into().unwrap()) as u64;

    // ZIP64 EOCD locator immediately preceding EOCD when 32-bit fields saturate
    if (cd_off == 0xFFFF_FFFF || cd_size == 0xFFFF_FFFF || cd_count == 0xFFFF) && eocd_rel >= 20 {
        let loc = &tail[eocd_rel - 20..eocd_rel];
        if &loc[0..4] == b"PK\x06\x07" {
            let z64_off = u64::from_le_bytes(loc[8..16].try_into().unwrap());
            let z64 = storage.read_vec(z64_off, 56)?;
            if &z64[0..4] == b"PK\x06\x06" {
                cd_count = u64::from_le_bytes(z64[32..40].try_into().unwrap());
                cd_size = u64::from_le_bytes(z64[40..48].try_into().unwrap());
                cd_off = u64::from_le_bytes(z64[48..56].try_into().unwrap());
            }
        }
    }

    if cd_size > 64 << 20 || cd_off.saturating_add(cd_size) > total {
        bail!("invalid ZIP central directory bounds");
    }
    let cd = storage.read_vec(cd_off, cd_size as usize)?;
    let mut pos = 0usize;
    let mut entries = Vec::with_capacity(cd_count.min(16384) as usize);
    while pos + 46 <= cd.len() {
        if &cd[pos..pos + 4] != b"PK\x01\x02" {
            break;
        }
        let method = u16::from_le_bytes(cd[pos + 10..pos + 12].try_into().unwrap());
        let mut comp_size = u32::from_le_bytes(cd[pos + 20..pos + 24].try_into().unwrap()) as u64;
        let mut uncomp_size = u32::from_le_bytes(cd[pos + 24..pos + 28].try_into().unwrap()) as u64;
        let name_len = u16::from_le_bytes(cd[pos + 28..pos + 30].try_into().unwrap()) as usize;
        let extra_len = u16::from_le_bytes(cd[pos + 30..pos + 32].try_into().unwrap()) as usize;
        let comment_len = u16::from_le_bytes(cd[pos + 32..pos + 34].try_into().unwrap()) as usize;
        let mut local_off = u32::from_le_bytes(cd[pos + 42..pos + 46].try_into().unwrap()) as u64;
        let next = pos + 46 + name_len + extra_len + comment_len;
        if next > cd.len() {
            break;
        }
        let name = String::from_utf8_lossy(&cd[pos + 46..pos + 46 + name_len]).to_string();
        // Parse ZIP64 extra field (tag 0x0001) if any field is 0xFFFFFFFF
        if comp_size == 0xFFFF_FFFF || uncomp_size == 0xFFFF_FFFF || local_off == 0xFFFF_FFFF {
            let extra = &cd[pos + 46 + name_len..pos + 46 + name_len + extra_len];
            let mut ep = 0usize;
            while ep + 4 <= extra.len() {
                let tag = u16::from_le_bytes(extra[ep..ep + 2].try_into().unwrap());
                let sz = u16::from_le_bytes(extra[ep + 2..ep + 4].try_into().unwrap()) as usize;
                if ep + 4 + sz > extra.len() {
                    break;
                }
                if tag == 0x0001 {
                    let mut p64 = ep + 4;
                    if uncomp_size == 0xFFFF_FFFF && p64 + 8 <= ep + 4 + sz {
                        uncomp_size = u64::from_le_bytes(extra[p64..p64 + 8].try_into().unwrap());
                        p64 += 8;
                    }
                    if comp_size == 0xFFFF_FFFF && p64 + 8 <= ep + 4 + sz {
                        comp_size = u64::from_le_bytes(extra[p64..p64 + 8].try_into().unwrap());
                        p64 += 8;
                    }
                    if local_off == 0xFFFF_FFFF && p64 + 8 <= ep + 4 + sz {
                        local_off = u64::from_le_bytes(extra[p64..p64 + 8].try_into().unwrap());
                    }
                }
                ep += 4 + sz;
            }
        }
        entries.push(ZipEntryMeta {
            name,
            method,
            comp_size,
            uncomp_size,
            local_header_off: local_off,
        });
        pos = next;
    }
    Ok(entries)
}

fn zip_entry_data_offset(storage: &Arc<FileStorage>, ent: &ZipEntryMeta) -> Result<u64> {
    let lh = storage.read_vec(ent.local_header_off, 30)?;
    if &lh[0..4] != b"PK\x03\x04" {
        bail!("invalid ZIP local header for {}", ent.name);
    }
    let name_len = u16::from_le_bytes(lh[26..28].try_into().unwrap()) as u64;
    let extra_len = u16::from_le_bytes(lh[28..30].try_into().unwrap()) as u64;
    Ok(ent
        .local_header_off
        .checked_add(30)
        .and_then(|v| v.checked_add(name_len))
        .and_then(|v| v.checked_add(extra_len))
        .context("ZIP local header offset overflow")?)
}

fn extract_from_zip(zip_path: &Path, keys: &ProdKeys, stage_dir: &Path) -> Result<bool> {
    let storage = FileStorage::open(zip_path)?;
    let entries = read_zip_entries(&storage)?;

    // Fast path: check if ZIP directly contains the 6 pre-extracted .dat files
    let mut dat_map: HashMap<&str, &ZipEntryMeta> = HashMap::new();
    for ent in &entries {
        let base = ent.name.rsplit('/').next().unwrap_or(&ent.name);
        if let Some(&wanted) = MIIMODEL_ALL_FILES.iter().find(|&&n| n == base) {
            dat_map.insert(wanted, ent);
        }
    }
    if dat_map.len() == MIIMODEL_ALL_FILES.len() {
        fs::create_dir_all(stage_dir)?;
        for name in MIIMODEL_ALL_FILES {
            let ent = dat_map[name];
            if ent.comp_size > MAX_ZIP_DAT_BYTES as u64 || ent.uncomp_size > MAX_ZIP_DAT_BYTES as u64 {
                bail!("ZIP entry {name} exceeds size limit (comp={}, uncomp={})", ent.comp_size, ent.uncomp_size);
            }
            let data_off = zip_entry_data_offset(&storage, ent)?;
            let raw = storage.read_vec(data_off, ent.comp_size as usize)?;
            let out_bytes = match ent.method {
                0 => raw,
                8 => {
                    let mut dec = DeflateDecoder::new(&raw[..]).take((MAX_ZIP_DAT_BYTES + 1) as u64);
                    let mut buf = Vec::new();
                    let cap = (ent.uncomp_size as usize).min(MAX_ZIP_DAT_BYTES);
                    buf.try_reserve_exact(cap)
                        .with_context(|| format!("ZIP entry {name} allocation failed ({cap} B)"))?;
                    dec.read_to_end(&mut buf)?;
                    if buf.len() > MAX_ZIP_DAT_BYTES {
                        bail!("ZIP entry {name} exceeds maximum decompressed size ({MAX_ZIP_DAT_BYTES} B)");
                    }
                    buf
                }
                m => bail!("unsupported ZIP compression method {m} for {name}"),
            };
            fs::write(stage_dir.join(name), out_bytes)?;
        }
        return Ok(true);
    }

    // Firmware ZIP path: scan NCA entries for title_id 0100000000000802
    for ent in &entries {
        let lower = ent.name.to_lowercase();
        if ent.uncomp_size < 0xC00
            || ent.uncomp_size > MAX_ZIP_NCA_BYTES as u64
            || ent.comp_size > MAX_ZIP_NCA_BYTES as u64
        {
            continue;
        }
        if !(lower.ends_with(".nca") || lower.ends_with(".nca/00") || lower.ends_with("/00")) {
            continue;
        }
        let Ok(data_off) = zip_entry_data_offset(&storage, ent) else {
            continue;
        };
        if ent.method == 0 {
            let Ok(sub) = SubStorage::new(storage.clone(), data_off, ent.comp_size) else {
                continue;
            };
            if extract_from_nca_storage(sub, keys, stage_dir)? {
                return Ok(true);
            }
        } else if ent.method == 8 {
            // Peek only the first 0x400 inflated bytes to check Title ID before inflating the full NCA
            let comp_peek_len = (ent.comp_size as usize).min(4096);
            let Ok(comp_peek) = storage.read_vec(data_off, comp_peek_len) else {
                continue;
            };
            let mut dec = DeflateDecoder::new(&comp_peek[..]);
            let mut hdr_peek = [0u8; 0x400];
            if dec.read_exact(&mut hdr_peek).is_err() {
                continue;
            }
            if nca_header_title_id(&hdr_peek, keys) != Some(MIIMODEL_TITLE_ID) {
                continue;
            }
            let comp_all = storage.read_vec(data_off, ent.comp_size as usize)?;
            let mut full_dec = DeflateDecoder::new(&comp_all[..]).take((MAX_ZIP_NCA_BYTES + 1) as u64);
            let mut nca_bytes = Vec::new();
            nca_bytes
                .try_reserve_exact(ent.uncomp_size as usize)
                .with_context(|| format!("ZIP NCA {} allocation failed ({} B)", ent.name, ent.uncomp_size))?;
            full_dec.read_to_end(&mut nca_bytes)?;
            if nca_bytes.len() > MAX_ZIP_NCA_BYTES {
                bail!("ZIP NCA {} exceeds maximum decompressed size ({MAX_ZIP_NCA_BYTES} B)", ent.name);
            }
            let vec_store: Arc<dyn ReadAt> = Arc::new(VecStorage(nca_bytes));
            if extract_from_nca_storage(vec_store, keys, stage_dir)? {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

pub fn extract_mii_model_assets(
    source_path: &Path,
    prod_keys_path: Option<&Path>,
    out_dir: &Path,
) -> Result<MiiModelExtractReport> {
    if !source_path.exists() {
        bail!("MiiModel source does not exist: {}", source_path.display());
    }

    // 1. Pre-extracted folder containing the 6 .dat files (zero prod.keys required)
    if source_path.is_dir() {
        if let Some(plain_dir) = find_plain_dat_dir(source_path) {
            let (total_bytes, optimized_submeshes) = install_staged_dir(&plain_dir, out_dir)?;
            return Ok(MiiModelExtractReport {
                source_kind: "folder".to_string(),
                out_dir: out_dir.display().to_string(),
                file_count: MIIMODEL_ALL_FILES.len(),
                total_bytes,
                optimized_submeshes,
            });
        }
    }

    // 2. Encrypted / archive sources require prod.keys (except ZIP containing plain .dat files)
    let stage_dir = std::env::temp_dir().join(format!(
        "nx18_mii_stage_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    struct StageCleanup(PathBuf);
    impl Drop for StageCleanup {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let _cleanup = StageCleanup(stage_dir.clone());

    let keys = match prod_keys_path {
        Some(kp) if kp.is_file() => ProdKeys::from_file(kp)
            .map_err(|_| anyhow!("could not parse prod.keys (check file format)"))?,
        _ => ProdKeys::parse_str("").unwrap(),
    };

    let lower_name = source_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();

    let (found, kind) = if source_path.is_file() && lower_name.ends_with(".zip") {
        (extract_from_zip(source_path, &keys, &stage_dir)?, "firmware_zip")
    } else if source_path.is_file() && lower_name.ends_with(".nsp") {
        if prod_keys_path.is_none() {
            bail!("prod.keys is required to decrypt MiiModel from an .nsp archive");
        }
        let pfs0 = Pfs0Reader::open(FileStorage::open(source_path)?)?;
        let mut ok = false;
        for ent in &pfs0.entries {
            if ent.name.to_lowercase().ends_with(".nca") {
                let sub = pfs0.open_entry(ent)?;
                if extract_from_nca_storage(sub, &keys, &stage_dir)? {
                    ok = true;
                    break;
                }
            }
        }
        (ok, "nsp")
    } else if source_path.is_file() {
        if prod_keys_path.is_none() {
            bail!("prod.keys is required to decrypt a MiiModel .nca file");
        }
        let storage: Arc<dyn ReadAt> = FileStorage::open(source_path)?;
        (extract_from_nca_storage(storage, &keys, &stage_dir)?, "nca")
    } else if source_path.is_dir() {
        if prod_keys_path.is_none() {
            bail!("folder does not contain the 6 MiiModel .dat files, and prod.keys was not provided to scan firmware NCAs");
        }
        let mut candidates = Vec::new();
        collect_candidate_ncas(source_path, 0, &mut candidates);
        let mut ok = false;
        for cand in candidates {
            if cand
                .file_name()
                .and_then(|s| s.to_str())
                .map(|s| s.to_lowercase().ends_with(".nsp"))
                .unwrap_or(false)
            {
                if let Ok(fs) = FileStorage::open(&cand) {
                    if let Ok(pfs0) = Pfs0Reader::open(fs) {
                        for ent in &pfs0.entries {
                            if ent.name.to_lowercase().ends_with(".nca") {
                                if let Ok(sub) = pfs0.open_entry(ent) {
                                    if extract_from_nca_storage(sub, &keys, &stage_dir).unwrap_or(false) {
                                        ok = true;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
            } else if let Ok(fs) = FileStorage::open(&cand) {
                if extract_from_nca_storage(fs, &keys, &stage_dir).unwrap_or(false) {
                    ok = true;
                }
            }
            if ok {
                break;
            }
        }
        (ok, "firmware_dir")
    } else {
        bail!("unsupported MiiModel source: {}", source_path.display());
    };

    if !found {
        bail!(
            "could not locate MiiModel system data (0100000000000802) in source (check that prod.keys matches the firmware version)"
        );
    }

    let (total_bytes, optimized_submeshes) = install_staged_dir(&stage_dir, out_dir)?;
    Ok(MiiModelExtractReport {
        source_kind: kind.to_string(),
        out_dir: out_dir.display().to_string(),
        file_count: MIIMODEL_ALL_FILES.len(),
        total_bytes,
        optimized_submeshes,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nx_archive::test_helpers::{build_encrypted_nca3, build_switch_romfs};
    use std::fs;
    use std::io::Write;

    const MII_TEX_HDR_SIZE: usize = 0x64 + 0x1c * 327;
    const MII_SHAPE_MESH_AT: usize = 0x14de0;

    fn make_valid_tex_dat() -> Vec<u8> {
        let mut b = vec![0u8; MII_TEX_HDR_SIZE + 64];
        for i in 0..11 {
            b[0x0c + 4 * i..0x0c + 4 * i + 4].copy_from_slice(&0x1000u32.to_le_bytes());
            b[0x38 + 4 * i..0x38 + 4 * i + 4].copy_from_slice(&0x1000u32.to_le_bytes());
        }
        let e = 0x64;
        b[e..e + 4].copy_from_slice(&(MII_TEX_HDR_SIZE as u32).to_le_bytes());
        b[e + 4..e + 8].copy_from_slice(&64u32.to_le_bytes());
        b[e + 8..e + 12].copy_from_slice(&16u32.to_le_bytes());
        b[e + 0x14..e + 0x16].copy_from_slice(&64u16.to_le_bytes());
        b[e + 0x16..e + 0x18].copy_from_slice(&64u16.to_le_bytes());
        b
    }

    fn make_valid_shape_dat() -> Vec<u8> {
        let mut b = vec![0u8; MII_SHAPE_MESH_AT + 192];
        for i in 0..12 {
            b[0x0c + 4 * i..0x0c + 4 * i + 4].copy_from_slice(&0x1000u32.to_le_bytes());
            b[0x3c + 4 * i..0x3c + 4 * i + 4].copy_from_slice(&0x1000u32.to_le_bytes());
        }
        let face0 = 0x6c + 4 * 0x58;
        b[face0..face0 + 4].copy_from_slice(&(MII_SHAPE_MESH_AT as u32).to_le_bytes());
        b[face0 + 4..face0 + 8].copy_from_slice(&0x100u32.to_le_bytes());
        b[face0 + 8..face0 + 12].copy_from_slice(&64u32.to_le_bytes());
        b
    }

    fn make_standin_tex_dat() -> Vec<u8> {
        vec![0u8; MII_TEX_HDR_SIZE]
    }

    fn make_standin_shape_dat() -> Vec<u8> {
        let mut b = vec![0u8; MII_SHAPE_MESH_AT + 43];
        let face0 = 0x6c + 4 * 0x58;
        b[face0..face0 + 4].copy_from_slice(&(MII_SHAPE_MESH_AT as u32).to_le_bytes());
        b[face0 + 4..face0 + 8].copy_from_slice(&0x20u32.to_le_bytes());
        b[face0 + 8..face0 + 12].copy_from_slice(&43u32.to_le_bytes());
        b
    }

    fn build_stored_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();
        for (name, data) in entries {
            let off = out.len() as u32;
            let name_b = name.as_bytes();
            let crc = crc32_ieee(data);
            out.write_all(&0x04034b50u32.to_le_bytes()).unwrap();
            out.write_all(&20u16.to_le_bytes()).unwrap();
            out.write_all(&0u16.to_le_bytes()).unwrap();
            out.write_all(&0u16.to_le_bytes()).unwrap();
            out.write_all(&0u16.to_le_bytes()).unwrap();
            out.write_all(&0u16.to_le_bytes()).unwrap();
            out.write_all(&crc.to_le_bytes()).unwrap();
            out.write_all(&(data.len() as u32).to_le_bytes()).unwrap();
            out.write_all(&(data.len() as u32).to_le_bytes()).unwrap();
            out.write_all(&(name_b.len() as u16).to_le_bytes()).unwrap();
            out.write_all(&0u16.to_le_bytes()).unwrap();
            out.write_all(name_b).unwrap();
            out.write_all(data).unwrap();

            cd.write_all(&0x02014b50u32.to_le_bytes()).unwrap();
            cd.write_all(&20u16.to_le_bytes()).unwrap();
            cd.write_all(&20u16.to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&crc.to_le_bytes()).unwrap();
            cd.write_all(&(data.len() as u32).to_le_bytes()).unwrap();
            cd.write_all(&(data.len() as u32).to_le_bytes()).unwrap();
            cd.write_all(&(name_b.len() as u16).to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&0u16.to_le_bytes()).unwrap();
            cd.write_all(&0u32.to_le_bytes()).unwrap();
            cd.write_all(&off.to_le_bytes()).unwrap();
            cd.write_all(name_b).unwrap();
        }
        let cd_off = out.len() as u32;
        let cd_len = cd.len() as u32;
        out.extend_from_slice(&cd);
        out.write_all(&0x06054b50u32.to_le_bytes()).unwrap();
        out.write_all(&0u16.to_le_bytes()).unwrap();
        out.write_all(&0u16.to_le_bytes()).unwrap();
        out.write_all(&(entries.len() as u16).to_le_bytes()).unwrap();
        out.write_all(&(entries.len() as u16).to_le_bytes()).unwrap();
        out.write_all(&cd_len.to_le_bytes()).unwrap();
        out.write_all(&cd_off.to_le_bytes()).unwrap();
        out.write_all(&0u16.to_le_bytes()).unwrap();
        out
    }

    fn crc32_ieee(data: &[u8]) -> u32 {
        let mut crc = 0xFFFF_FFFFu32;
        for &b in data {
            crc ^= b as u32;
            for _ in 0..8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }

    fn tmp_dir(tag: &str) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!(
            "nx18_mii_model_{tag}_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn key_free_folder_import_and_standin_rejection() {
        let root = tmp_dir("folder");
        let valid_src = root.join("valid_src");
        let standin_src = root.join("standin_src");
        let out_dir = root.join("out");
        fs::create_dir_all(&valid_src).unwrap();
        fs::create_dir_all(&standin_src).unwrap();

        let tex = make_valid_tex_dat();
        let shp = make_valid_shape_dat();
        for f in MIIMODEL_TEX_FILES {
            fs::write(valid_src.join(f), &tex).unwrap();
            fs::write(standin_src.join(f), make_standin_tex_dat()).unwrap();
        }
        for f in MIIMODEL_SHAPE_FILES {
            fs::write(valid_src.join(f), &shp).unwrap();
            fs::write(standin_src.join(f), make_standin_shape_dat()).unwrap();
        }

        let err = extract_mii_model_assets(&standin_src, None, &out_dir).unwrap_err();
        assert!(
            format!("{err:#}").to_lowercase().contains("stand-in"),
            "unexpected standin error: {err:#}"
        );

        let rep = extract_mii_model_assets(&valid_src, None, &out_dir).unwrap();
        assert_eq!(rep.file_count, 6);
        assert!(validate_mii_model_dir(&out_dir).unwrap() > 0);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn encrypted_firmware_folder_and_zip_extraction_plus_key_redaction() {
        let root = tmp_dir("fw");
        let header_key = [0x21u8; 32];
        let kak_app_00 = [0x43u8; 16];
        let ctr_key = [0x65u8; 16];
        let header_hex: String = header_key.iter().map(|b| format!("{b:02x}")).collect();
        let kak_hex: String = kak_app_00.iter().map(|b| format!("{b:02x}")).collect();

        let keys_path = root.join("prod.keys");
        fs::write(
            &keys_path,
            format!("header_key = {header_hex}\nkey_area_key_application_00 = {kak_hex}\n"),
        )
        .unwrap();

        let tex = make_valid_tex_dat();
        let shp = make_valid_shape_dat();
        let mii_romfs = build_switch_romfs(&[
            ("NXTextureLowLinear.dat", &tex),
            ("NXTextureLowSRGB.dat", &tex),
            ("NXTextureMidLinear.dat", &tex),
            ("NXTextureMidSRGB.dat", &tex),
            ("ShapeMid.dat", &shp),
            ("ShapeHigh.dat", &shp),
        ]);
        let mii_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            3,
            MIIMODEL_TITLE_ID,
            None,
            Some(&mii_romfs),
        );
        let decoy_romfs = build_switch_romfs(&[("other.bin", b"decoy")]);
        let decoy_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            3,
            0x0100_0000_0000_0800,
            None,
            Some(&decoy_romfs),
        );

        let fw_dir = root.join("firmware_dir");
        fs::create_dir_all(fw_dir.join("0002.nca")).unwrap();
        fs::write(fw_dir.join("0001.nca"), &decoy_nca).unwrap();
        fs::write(fw_dir.join("0002.nca").join("00"), &mii_nca).unwrap();

        let out_dir = root.join("out_dir");
        let rep = extract_mii_model_assets(&fw_dir, Some(&keys_path), &out_dir).unwrap();
        assert_eq!(rep.file_count, 6);
        assert!(validate_mii_model_dir(&out_dir).is_ok());

        let zip_path = root.join("firmware.zip");
        let zip_bytes = build_stored_zip(&[
            ("fw/0001.nca", &decoy_nca),
            ("fw/0002.nca/00", &mii_nca),
        ]);
        fs::write(&zip_path, &zip_bytes).unwrap();
        let out_zip = root.join("out_zip");
        let rep_zip = extract_mii_model_assets(&zip_path, Some(&keys_path), &out_zip).unwrap();
        assert_eq!(rep_zip.file_count, 6);
        assert!(validate_mii_model_dir(&out_zip).is_ok());

        let bad_keys = root.join("bad.keys");
        let bad_hex = "ab".repeat(32);
        fs::write(&bad_keys, format!("header_key = {bad_hex}\n")).unwrap();
        let err = extract_mii_model_assets(&zip_path, Some(&bad_keys), &root.join("out_bad"))
            .unwrap_err();
        let msg = format!("{err:#}");
        assert!(!msg.contains(&bad_hex), "key hex leaked into error: {msg}");
        assert!(!msg.contains(&header_hex), "header_key leaked: {msg}");

        let _ = fs::remove_dir_all(&root);
    }
}
