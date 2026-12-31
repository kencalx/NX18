use crate::par::{default_threads, par_map, par_try_map};
use crate::romfs_img::RomfsImage;
use anyhow::{bail, Context, Result};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::path::Path;

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0xf) as usize] as char);
    }
    s
}

fn is_ignored_name(name: &str) -> bool {
    name.starts_with('.') || name.contains(".tmp")
}

fn is_safe_stem(stem: &str) -> bool {
    !stem.is_empty()
        && !stem.starts_with('.')
        && !stem.contains('/')
        && !stem.contains('\\')
        && !stem.contains("..")
}

fn read_u16_le(b: &[u8], off: usize) -> Option<u16> {
    let slice: [u8; 2] = b.get(off..off + 2)?.try_into().ok()?;
    Some(u16::from_le_bytes(slice))
}

fn read_u32_le(b: &[u8], off: usize) -> Option<u32> {
    let slice: [u8; 4] = b.get(off..off + 4)?.try_into().ok()?;
    Some(u32::from_le_bytes(slice))
}

fn read_u64_le(b: &[u8], off: usize) -> Option<u64> {
    let slice: [u8; 8] = b.get(off..off + 8)?.try_into().ok()?;
    Some(u64::from_le_bytes(slice))
}

fn parse_tags<'a>(b: &'a [u8], mut p: usize, end: usize) -> Option<HashMap<[u8; 4], &'a [u8]>> {
    if end > b.len() || p > end {
        return None;
    }
    let mut out = HashMap::new();
    while p + 4 <= end {
        let tag: [u8; 4] = b[p..p + 4].try_into().ok()?;
        p += 4;
        if &tag == b"ENDT" {
            return Some(out);
        }
        let n = read_u16_le(b, p)? as usize;
        p += 2;
        if p + n > end {
            return None;
        }
        out.insert(tag, &b[p..p + n]);
        p += n;
    }
    None
}

fn parse_constant_names(cnst: &[u8]) -> Option<Vec<String>> {
    let n = read_u16_le(cnst, 0)? as usize;
    let mut p = 2usize;
    let mut out = Vec::with_capacity(n);
    for _ in 0..n {
        let rel = cnst.get(p..)?.iter().position(|&ch| ch == 0)?;
        let end = p + rel;
        let name = std::str::from_utf8(&cnst[p..end]).ok()?.to_string();
        out.push(name);
        p = end.checked_add(5)?; // NUL + type(1) + index(2) + byte(1)
    }
    if p > cnst.len() {
        return None;
    }
    Some(out)
}

type MtlbMeta = (Vec<(String, Vec<String>)>, Vec<(String, String)>);

/// Parse MTLB header matching `pso_offline.py:constants()` exactly, preserving function-list order.
fn parse_mtlb_metadata(bytes: &[u8]) -> Option<MtlbMeta> {
    let b = &bytes[..bytes.len().min(1 << 20)];
    if b.len() < 0x58 || &b[..4] != b"MTLB" {
        return None;
    }
    let fo = usize::try_from(read_u64_le(b, 0x18)?).ok()?;
    let po = usize::try_from(read_u64_le(b, 0x28)?).ok()?;
    let ps = usize::try_from(read_u64_le(b, 0x30)?).ok()?;
    let po_end = po.checked_add(ps)?;
    if po_end > b.len() {
        return None;
    }

    let count = read_u32_le(b, fo)? as usize;
    let mut p = fo.checked_add(4)?;
    let max_fn_entries = b.len().saturating_sub(p) / 4;
    let max_pm_entries = ps / 4;
    if count > max_fn_entries || count > max_pm_entries {
        return None;
    }
    let mut names = Vec::with_capacity(count);
    let mut hashes = Vec::with_capacity(count);
    for _ in 0..count {
        let size = read_u32_le(b, p)? as usize;
        if size < 4 {
            return None;
        }
        let next = p.checked_add(size)?;
        let t = parse_tags(b, p + 4, next)?;
        let mut raw_name = *t.get(b"NAME")?;
        while raw_name.last() == Some(&0) {
            raw_name = &raw_name[..raw_name.len() - 1];
        }
        let name = std::str::from_utf8(raw_name).ok()?.to_string();
        let hash_hex = t.get(b"HASH").map(|h| hex_lower(h)).unwrap_or_default();
        names.push(name);
        hashes.push(hash_hex);
        p = next;
    }

    let mut consts = Vec::with_capacity(count);
    let mut p = po;
    for _ in 0..count {
        let size = read_u32_le(b, p)? as usize;
        let body_start = p.checked_add(4)?;
        let next = body_start.checked_add(size)?;
        if next > po_end {
            return None;
        }
        let t = parse_tags(b, body_start, next)?;
        let c = match t.get(b"CNST") {
            Some(cnst) => parse_constant_names(cnst)?,
            None => Vec::new(),
        };
        consts.push(c);
        p = next;
    }
    if p != po_end {
        return None;
    }

    let mut const_pairs = Vec::with_capacity(count);
    let mut hash_pairs = Vec::with_capacity(count);
    for ((name, c), h) in names.into_iter().zip(consts).zip(hashes) {
        const_pairs.push((name.clone(), c));
        hash_pairs.push((name, h));
    }
    Some((const_pairs, hash_pairs))
}

/// Match `pso_offline.py:user_locations()`: None if `b"air."` is absent, else sorted unique `user(locnN)` values.
fn scan_user_locations(bytes: &[u8]) -> Option<Vec<u64>> {
    if !bytes.windows(4).any(|w| w == b"air.") {
        return None;
    }
    const NEEDLE: &[u8] = b"user(locn";
    let mut locs = BTreeSet::new();
    let mut i = 0usize;
    while i + NEEDLE.len() < bytes.len() {
        if let Some(rel) = bytes[i..].windows(NEEDLE.len()).position(|w| w == NEEDLE) {
            let start = i + rel + NEEDLE.len();
            let mut j = start;
            while j < bytes.len() && bytes[j].is_ascii_digit() {
                j += 1;
            }
            if j > start && j < bytes.len() && bytes[j] == b')' {
                if let Ok(s) = std::str::from_utf8(&bytes[start..j]) {
                    if let Ok(n) = s.parse::<u64>() {
                        locs.insert(n);
                    }
                }
            }
            i = start;
        } else {
            break;
        }
    }
    Some(locs.into_iter().collect())
}

#[derive(Serialize)]
struct MetallibIndexEntry {
    sha256: String,
    constants: Option<Vec<(String, Vec<String>)>>,
    hashes: Option<Vec<(String, String)>>,
    user_locs: Option<Vec<u64>>,
}

#[derive(Serialize)]
struct PsoIndexOutput {
    metallibs: HashMap<String, MetallibIndexEntry>,
    reflections: HashMap<String, serde_json::Value>,
}

fn index_metallib(bytes: &[u8]) -> MetallibIndexEntry {
    let mut h = Sha256::new();
    h.update(bytes);
    let sha256 = hex_lower(&h.finalize());
    let (constants, hashes) = match parse_mtlb_metadata(bytes) {
        Some((c, hs)) => (Some(c), Some(hs)),
        None => (None, None),
    };
    let user_locs = scan_user_locations(bytes);
    MetallibIndexEntry {
        sha256,
        constants,
        hashes,
        user_locs,
    }
}

/// Single-pass parallel indexer of `.metallib` metadata/digests/AIR-locations and `.json` reflections.
pub fn cmd_pso_index(msl: &Path, out: &Path) -> Result<()> {
    enum Item {
        Metallib(String, MetallibIndexEntry),
        Reflection(String, serde_json::Value),
    }

    let threads = default_threads();
    let items: Vec<Option<Item>> = if msl.is_file() {
        let img = RomfsImage::open(msl)?;
        let names: Vec<String> = img
            .file_entries()
            .into_iter()
            .filter(|e| {
                !is_ignored_name(&e.name)
                    && (e.name.ends_with(".metallib") || e.name.ends_with(".json"))
            })
            .map(|e| e.name.clone())
            .collect();
        par_map(&names, threads, |_, name| {
            let data = img.read_entry_by_name(name).ok()?;
            if let Some(stem) = name.strip_suffix(".metallib") {
                Some(Item::Metallib(stem.to_string(), index_metallib(&data)))
            } else {
                let val: serde_json::Value = serde_json::from_slice(&data).ok()?;
                val.is_object().then(|| Item::Reflection(name.clone(), val))
            }
        })
    } else if msl.is_dir() {
        let paths: Vec<(String, std::path::PathBuf)> = fs::read_dir(msl)?
            .filter_map(|e| e.ok())
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                if is_ignored_name(&name)
                    || !(name.ends_with(".metallib") || name.ends_with(".json"))
                {
                    return None;
                }
                let p = e.path();
                p.is_file().then_some((name, p))
            })
            .collect();
        par_map(&paths, threads, |_, (name, p)| {
            let data = fs::read(p).ok()?;
            if let Some(stem) = name.strip_suffix(".metallib") {
                Some(Item::Metallib(stem.to_string(), index_metallib(&data)))
            } else {
                let val: serde_json::Value = serde_json::from_slice(&data).ok()?;
                val.is_object().then(|| Item::Reflection(name.clone(), val))
            }
        })
    } else {
        bail!("msl path not found: {}", msl.display());
    };

    let mut metallibs = HashMap::new();
    let mut reflections = HashMap::new();
    for item in items.into_iter().flatten() {
        match item {
            Item::Metallib(stem, entry) => {
                metallibs.insert(stem, entry);
            }
            Item::Reflection(name, val) => {
                reflections.insert(name, val);
            }
        }
    }

    if let Some(parent) = out.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = out.with_file_name(format!(
        ".{}.{}.tmp",
        out.file_name().and_then(|s| s.to_str()).unwrap_or("idx"),
        std::process::id()
    ));
    let output = PsoIndexOutput {
        metallibs,
        reflections,
    };
    let write_res: Result<()> = (|| {
        let f = File::create(&tmp).with_context(|| format!("create {}", tmp.display()))?;
        let mut w = BufWriter::new(f);
        serde_json::to_writer(&mut w, &output)?;
        w.flush().with_context(|| format!("flush {}", tmp.display()))?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    if let Err(err) = fs::rename(&tmp, out).with_context(|| format!("rename {} -> {}", tmp.display(), out.display())) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

/// Parallel by-name extraction of requested `<stem>.metallib` entries into `out_dir`.
pub fn cmd_pso_extract(msl: &Path, names_json: &Path, out_dir: &Path) -> Result<()> {
    let want_list: Vec<String> = serde_json::from_slice(&fs::read(names_json)?)?;
    fs::create_dir_all(out_dir)?;

    let mut seen = HashSet::new();
    let missing: Vec<String> = want_list
        .into_iter()
        .filter(|stem| {
            if !is_safe_stem(stem) || !seen.insert(stem.clone()) {
                return false;
            }
            let p = out_dir.join(format!("{stem}.metallib"));
            !p.is_file() || fs::metadata(&p).map(|m| m.len() == 0).unwrap_or(true)
        })
        .collect();

    if missing.is_empty() {
        println!("{{\"extracted\":0}}");
        return Ok(());
    }

    let threads = default_threads();
    let pid = std::process::id();
    let extracted: usize = if msl.is_file() {
        let img = RomfsImage::open(msl)?;
        par_map(&missing, threads, |idx, stem| -> usize {
            let fname = format!("{stem}.metallib");
            let Ok(data) = img.read_entry_by_name(&fname) else {
                return 0;
            };
            let dst = out_dir.join(&fname);
            let tmp = out_dir.join(format!(".{stem}.{pid}.{idx}.tmp"));
            if fs::write(&tmp, &data).is_ok() && fs::rename(&tmp, &dst).is_ok() {
                1
            } else {
                let _ = fs::remove_file(&tmp);
                0
            }
        })
        .into_iter()
        .sum()
    } else if msl.is_dir() {
        par_map(&missing, threads, |idx, stem| -> usize {
            let fname = format!("{stem}.metallib");
            let src = msl.join(&fname);
            if !src.is_file() {
                return 0;
            }
            let dst = out_dir.join(&fname);
            if crate::ffi::mac_clonefile(&src, &dst) {
                return 1;
            }
            let tmp = out_dir.join(format!(".{stem}.{pid}.{idx}.tmp"));
            if fs::copy(&src, &tmp).is_ok() && fs::rename(&tmp, &dst).is_ok() {
                1
            } else {
                let _ = fs::remove_file(&tmp);
                0
            }
        })
        .into_iter()
        .sum()
    } else {
        bail!("msl path not found: {}", msl.display());
    };

    println!("{{\"extracted\":{extracted}}}");
    Ok(())
}

/// Parallel SHA-256 digest of requested `.metallib` entries from a folder or DMROMFS1/2 `.img`.
pub fn cmd_pso_digest(msl: &Path, libs_json: &Path, out: &Path) -> Result<()> {
    let want: Vec<String> = serde_json::from_slice(&fs::read(libs_json)?)?;
    let threads = default_threads();
    let results: Vec<(String, String)> = if msl.is_file() {
        let img = RomfsImage::open(msl)?;
        par_try_map(&want, threads, |_, name| -> Result<(String, String)> {
            let fname = format!("{name}.metallib");
            let data = img.read_entry_by_name(&fname)?;
            let mut h = Sha256::new();
            h.update(&data);
            Ok((name.clone(), hex_lower(&h.finalize())))
        })?
    } else {
        par_try_map(&want, threads, |_, name| -> Result<(String, String)> {
            let p = msl.join(format!("{name}.metallib"));
            let data = fs::read(&p).with_context(|| format!("read {}", p.display()))?;
            let mut h = Sha256::new();
            h.update(&data);
            Ok((name.clone(), hex_lower(&h.finalize())))
        })?
    };
    let map: HashMap<String, String> = results.into_iter().collect();
    if let Some(parent) = out.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    let tmp = out.with_file_name(format!(
        ".{}.{}.tmp",
        out.file_name().and_then(|s| s.to_str()).unwrap_or("digest"),
        std::process::id()
    ));
    let payload = serde_json::to_vec(&map)?;
    if let Err(err) = fs::write(&tmp, &payload) {
        let _ = fs::remove_file(&tmp);
        return Err(err).with_context(|| format!("write {}", tmp.display()));
    }
    if let Err(err) = fs::rename(&tmp, out) {
        let _ = fs::remove_file(&tmp);
        return Err(err).with_context(|| format!("rename {} -> {}", tmp.display(), out.display()));
    }
    Ok(())
}

/// Single-pass parallel hash-indexed extraction of `.metallib` entries needed by `pso_offline.py` prewarm batches.
pub fn cmd_pso_materialize(msl: &Path, want_hashes_json: &Path, out_dir: &Path) -> Result<()> {
    let want_list: Vec<String> = serde_json::from_slice(&fs::read(want_hashes_json)?)?;
    let want: HashSet<String> = want_list.into_iter().map(|s| s.to_uppercase()).collect();
    fs::create_dir_all(out_dir)?;

    // Skip hashes already materialized on disk with non-zero size.
    let missing: HashSet<String> = want
        .into_iter()
        .filter(|h| {
            let p = out_dir.join(format!("{h}.metallib"));
            !p.is_file() || fs::metadata(&p).map(|m| m.len() == 0).unwrap_or(true)
        })
        .collect();
    if missing.is_empty() {
        println!("{{\"found\":0,\"skipped\":true}}");
        return Ok(());
    }

    let threads = default_threads();
    let pid = std::process::id();
    let found_count = if msl.is_file() {
        let img = RomfsImage::open(msl)?;
        let mlibs: Vec<String> = img
            .file_entries()
            .into_iter()
            .filter(|e| !is_ignored_name(&e.name) && e.name.ends_with(".metallib"))
            .map(|e| e.name.clone())
            .collect();
        let hits = par_map(&mlibs, threads, |idx, name| -> Option<String> {
            let data = img.read_entry_by_name(name).ok()?;
            let mut h = Sha256::new();
            h.update(&data);
            let hex = hex_lower(&h.finalize()).to_uppercase();
            if missing.contains(&hex) {
                let dst = out_dir.join(format!("{hex}.metallib"));
                let tmp = out_dir.join(format!(".{hex}.{pid}.{idx}.tmp"));
                if fs::write(&tmp, &data).is_ok() && fs::rename(&tmp, &dst).is_ok() {
                    Some(hex)
                } else {
                    let _ = fs::remove_file(&tmp);
                    None
                }
            } else {
                None
            }
        });
        hits.into_iter().flatten().collect::<HashSet<_>>().len()
    } else if msl.is_dir() {
        let mlibs: Vec<_> = fs::read_dir(msl)?
            .filter_map(|e| e.ok())
            .filter(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                !is_ignored_name(&name) && name.ends_with(".metallib")
            })
            .map(|e| e.path())
            .collect();
        let hits = par_map(&mlibs, threads, |idx, p| -> Option<String> {
            let data = fs::read(p).ok()?;
            let mut h = Sha256::new();
            h.update(&data);
            let hex = hex_lower(&h.finalize()).to_uppercase();
            if missing.contains(&hex) {
                let dst = out_dir.join(format!("{hex}.metallib"));
                if crate::ffi::mac_clonefile(p, &dst) {
                    return Some(hex);
                }
                let tmp = out_dir.join(format!(".{hex}.{pid}.{idx}.tmp"));
                if fs::write(&tmp, &data).is_ok() && fs::rename(&tmp, &dst).is_ok() {
                    Some(hex)
                } else {
                    let _ = fs::remove_file(&tmp);
                    None
                }
            } else {
                None
            }
        });
        hits.into_iter().flatten().collect::<HashSet<_>>().len()
    } else {
        bail!("msl path not found: {}", msl.display());
    };
    println!("{{\"found\":{found_count}}}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::parse_mtlb_metadata;

    #[test]
    fn corrupt_mtlb_huge_count_returns_none_without_allocating() {
        let mut head = vec![0u8; 0x58 + 4];
        head[0..4].copy_from_slice(b"MTLB");
        head[0x18..0x20].copy_from_slice(&(0x58u64).to_le_bytes());
        head[0x28..0x30].copy_from_slice(&(0x5cu64).to_le_bytes());
        head[0x30..0x38].copy_from_slice(&(0u64).to_le_bytes());
        head[0x58..0x5c].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(parse_mtlb_metadata(&head).is_none());
    }
}
