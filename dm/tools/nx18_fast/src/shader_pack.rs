use crate::ffi;
use crate::par::{default_threads, par_try_map};
use crate::romfs_img::{self, RomfsImage, ALIGN, HEAD2_SIZE, HEAD_SIZE, IMG_ENT_ZSTD, IMG_ENT_ZSTD_DICT};
use anyhow::{bail, Context, Result};
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const ZSTD_MIN: usize = 64;
const ZDICT_MIN_FILES: usize = 32;
const ZDICT_MAX_SAMPLES: usize = 256;
const ZDICT_MAX_SAMPLE_BYTES: usize = 8 << 20;
const ZDICT_SIZE: usize = 65536;

const APP_SUFFIXES: &[&str] = &[".metallib", ".json", ".tsv"];
const APP_LEAVE_OUT: &[&str] = &["_b_build.json"];

struct TempFileGuard {
    path: PathBuf,
    active: bool,
}

impl TempFileGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, active: true }
    }
    fn disarm(&mut self) {
        self.active = false;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if self.active {
            let _ = fs::remove_file(&self.path);
        }
    }
}

#[derive(Deserialize)]
pub struct PackSpec {
    pub dst: String,
    #[serde(default = "default_true")]
    pub compress: bool,
    #[serde(default = "default_level")]
    pub level: i32,
    #[serde(default)]
    pub cas_db: Option<String>,
    #[serde(default)]
    pub cas_dbs: Vec<String>,
    #[serde(default)]
    pub chain_rewrite: Option<String>,
    #[serde(default)]
    pub old_image: Option<String>,
    #[serde(default)]
    pub progress_file: Option<String>,
    /// Entries: name -> Source
    pub entries: HashMap<String, PackEntry>,
}

fn default_true() -> bool {
    true
}
fn default_level() -> i32 {
    3
}

#[derive(Deserialize)]
pub struct PackEntry {
    #[serde(default)]
    pub file: Option<String>,
    #[serde(default)]
    pub cas: Option<String>,
    #[serde(default)]
    pub db: Option<usize>,
    #[serde(default)]
    pub old: Option<String>,
    #[serde(default)]
    pub share: Option<String>,
}

fn write_progress(path: &Option<String>, done: usize, total: usize, bytes: u64, force: bool, last: &mut f64) {
    let Some(p) = path.as_deref() else { return };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0);
    if !force && now - *last < 0.5 {
        return;
    }
    *last = now;
    let payload = format!(
        "{{\"step\":\"writing library image\",\"done\":{done},\"total\":{total},\"bytes\":{bytes}}}"
    );
    let tmp = format!("{p}.tmp");
    if fs::write(&tmp, payload).is_ok() {
        if fs::rename(&tmp, p).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }
}

fn read_cas_blob(stmt: &ffi::SqliteStmt<'_>, key: &str) -> Result<Vec<u8>> {
    stmt.reset();
    stmt.bind_text(1, key)?;
    if stmt.step()? != ffi::SQLITE_ROW {
        bail!("cas entry missing: {key}");
    }
    let codec = stmt.col_int(0);
    let payload = stmt.col_blob(1);
    match codec {
        0 => Ok(payload),
        #[cfg(has_zstd)]
        1 => {
            let mut dctx = ffi::ZstdDCtx::new()?;
            dctx.decompress_frame(&payload)
        }
        _ => bail!("unsupported cas blob codec {codec} for {key}"),
    }
}

struct LoadedItem {
    name: String,
    raw_len: usize,
    data: Vec<u8>,
}

fn compress_item(
    name: &str,
    data: Vec<u8>,
    use_v2: bool,
    level: i32,
    #[cfg(has_zstd)] cdict: Option<&ffi::ZstdCDict>,
) -> Result<(Vec<u8>, u64, u8)> {
    let n = data.len();
    #[cfg(has_zstd)]
    if use_v2 && n >= ZSTD_MIN {
        let use_d = cdict.is_some() && name.ends_with(".metallib");
        let mut cctx = ffi::ZstdCCtx::new()?;
        let packed = if use_d {
            cctx.compress_dict(&data, cdict.unwrap())?
        } else {
            cctx.compress(&data, level)?
        };
        if packed.len() + 4 <= (n * 9) / 10 {
            let mut out = Vec::with_capacity(4 + packed.len());
            out.extend_from_slice(&(packed.len() as u32).to_le_bytes());
            out.extend_from_slice(&packed);
            let fl = if use_d { IMG_ENT_ZSTD_DICT } else { IMG_ENT_ZSTD };
            return Ok((out, n as u64, fl));
        }
    }
    let _ = (name, use_v2, level);
    Ok((data, n as u64, 0))
}

fn write_image_from_sources<F>(
    dst: &Path,
    mut names: Vec<String>,
    share_map: &HashMap<String, String>,
    compress: bool,
    level: i32,
    progress_file: &Option<String>,
    mut loader: F,
) -> Result<usize>
where
    F: FnMut(&str) -> Result<Vec<u8>>,
{
    names.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    let total = names.len();
    let use_v2 = compress && ffi::has_zstd();

    // Determine dedup aliases matching shader_lib.write
    let mut first: HashSet<String> = HashSet::new();
    let mut alias: HashMap<String, String> = HashMap::new();
    for name in &names {
        if let Some(k) = share_map.get(name) {
            if !first.insert(k.clone()) {
                alias.insert(name.clone(), k.clone());
            }
        }
    }

    let mut preloaded: HashMap<String, Vec<u8>> = HashMap::new();
    let mut dict_bytes: Vec<u8> = Vec::new();
    if use_v2 {
        let mlibs: Vec<&String> = names
            .iter()
            .filter(|n| !alias.contains_key(*n) && n.ends_with(".metallib"))
            .collect();
        if mlibs.len() >= ZDICT_MIN_FILES {
            let step = (mlibs.len() / ZDICT_MAX_SAMPLES).max(1);
            let mut samples = Vec::new();
            let mut total_s = 0usize;
            for n in mlibs.iter().step_by(step).take(ZDICT_MAX_SAMPLES) {
                let data = loader(n)?;
                if data.len() >= 256 && total_s + data.len() <= ZDICT_MAX_SAMPLE_BYTES {
                    total_s += data.len();
                    samples.push(data.clone());
                }
                preloaded.insert((*n).clone(), data);
            }
            if samples.len() >= ZDICT_MIN_FILES {
                if let Some(d) = ffi::zdict_train(&samples, ZDICT_SIZE) {
                    if !d.is_empty() && d.len() <= romfs_img::ZDICT_MAX {
                        dict_bytes = d;
                    }
                }
            }
        }
    }

    #[cfg(has_zstd)]
    let cdict = if !dict_bytes.is_empty() {
        Some(ffi::ZstdCDict::new(&dict_bytes, level)?)
    } else {
        None
    };

    let part = PathBuf::from(format!("{}.part", dst.display()));
    if let Some(parent) = dst.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    let mut part_guard = TempFileGuard::new(part.clone());

    let hdr_size = if use_v2 { HEAD2_SIZE } else { HEAD_SIZE };
    let out_file = File::create(&part).with_context(|| format!("create {}", part.display()))?;
    let mut writer = BufWriter::with_capacity(4 << 20, out_file);
    writer.write_all(&vec![0u8; hdr_size])?;

    let mut off = hdr_size as u64;
    let (dict_off, dict_size) = if !dict_bytes.is_empty() {
        let d_off = off;
        let d_sz = dict_bytes.len() as u64;
        writer.write_all(&dict_bytes)?;
        off += d_sz;
        (d_off, d_sz)
    } else {
        (0u64, 0u64)
    };

    let mut last_prog = 0.0f64;
    write_progress(progress_file, 0, total, 0, true, &mut last_prog);

    // Process unique entries in bounded parallel batches to keep peak RAM modest even on 60k-shader games.
    let threads = default_threads();
    let batch_size = (threads * 32).max(128);
    let mut placed: HashMap<String, (u64, u64, u8)> = HashMap::new();
    let mut ents: Vec<(Vec<u8>, u64, u64, u8)> = Vec::with_capacity(total);
    let mut done = 0usize;

    let mut pending_batch: Vec<LoadedItem> = Vec::with_capacity(batch_size);
    let flush_batch = |batch: &mut Vec<LoadedItem>,
                       writer: &mut BufWriter<File>,
                       off: &mut u64,
                       placed: &mut HashMap<String, (u64, u64, u8)>,
                       ents: &mut Vec<(Vec<u8>, u64, u64, u8)>|
     -> Result<()> {
        if batch.is_empty() {
            return Ok(());
        }
        let items = std::mem::take(batch);
        let compressed = par_try_map(&items, threads, |_, it| {
            compress_item(
                &it.name,
                it.data.clone(),
                use_v2,
                level,
                #[cfg(has_zstd)]
                cdict.as_ref(),
            )
        })?;
        for (it, (bytes, orig_len, fl)) in items.into_iter().zip(compressed.into_iter()) {
            let at = if fl == 0 {
                let pad = (ALIGN - ((*off as usize) % ALIGN)) % ALIGN;
                if pad > 0 {
                    writer.write_all(&vec![0u8; pad])?;
                    *off += pad as u64;
                }
                let pos = *off;
                writer.write_all(&bytes)?;
                *off += bytes.len() as u64;
                pos
            } else {
                let pos = *off;
                writer.write_all(&bytes)?;
                *off += bytes.len() as u64;
                pos
            };
            let _ = it.raw_len;
            if let Some(k) = share_map.get(&it.name) {
                placed.insert(k.clone(), (at, orig_len, fl));
            }
            ents.push((it.name.into_bytes(), at, orig_len, fl));
        }
        Ok(())
    };

    // To keep entry order strictly sorted while batching unique items, resolve aliases after flushing when needed.
    // Simple approach: load a window of unique entries, compress in parallel, write them, and place aliases as encountered.
    let mut i = 0usize;
    while i < total {
        let end = (i + batch_size).min(total);
        // Load all unique entries in [i..end]
        let mut raw_slots: Vec<Option<LoadedItem>> = Vec::with_capacity(end - i);
        for name in &names[i..end] {
            if alias.contains_key(name) {
                raw_slots.push(None);
            } else {
                let data = match preloaded.remove(name) {
                    Some(d) => d,
                    None => loader(name)?,
                };
                raw_slots.push(Some(LoadedItem {
                    name: name.clone(),
                    raw_len: data.len(),
                    data,
                }));
            }
        }
        let uniques: Vec<LoadedItem> = raw_slots.iter().filter_map(|o| {
            o.as_ref().map(|x| LoadedItem { name: x.name.clone(), raw_len: x.raw_len, data: x.data.clone() })
        }).collect();
        let mut comp_iter = par_try_map(&uniques, threads, |_, it| {
            compress_item(
                &it.name,
                it.data.clone(),
                use_v2,
                level,
                #[cfg(has_zstd)]
                cdict.as_ref(),
            )
        })?.into_iter();
        drop(uniques);

        for (slot, name) in raw_slots.into_iter().zip(names[i..end].iter()) {
            if slot.is_some() {
                let (bytes, orig_len, fl) = comp_iter.next().unwrap();
                let at = if fl == 0 {
                    let pad = (ALIGN - ((off as usize) % ALIGN)) % ALIGN;
                    if pad > 0 {
                        writer.write_all(&vec![0u8; pad])?;
                        off += pad as u64;
                    }
                    let pos = off;
                    writer.write_all(&bytes)?;
                    off += bytes.len() as u64;
                    pos
                } else {
                    let pos = off;
                    writer.write_all(&bytes)?;
                    off += bytes.len() as u64;
                    pos
                };
                if let Some(k) = share_map.get(name) {
                    placed.insert(k.clone(), (at, orig_len, fl));
                }
                ents.push((name.as_bytes().to_vec(), at, orig_len, fl));
            } else {
                let key = &alias[name];
                let &(at, orig_len, fl) = placed
                    .get(key)
                    .with_context(|| format!("alias {name} referenced unplaced key {key}"))?;
                ents.push((name.as_bytes().to_vec(), at, orig_len, fl));
            }
            done += 1;
        }
        write_progress(progress_file, done, total, off, done == total, &mut last_prog);
        i = end;
    }
    let _ = flush_batch(&mut pending_batch, &mut writer, &mut off, &mut placed, &mut ents);

    let (head, idx) = RomfsImage::encode_index(&ents, off, use_v2, dict_off, dict_size);
    writer.write_all(&idx)?;
    writer.flush()?;
    let mut out_file = writer.into_inner()?;
    use std::io::Seek;
    out_file.seek(std::io::SeekFrom::Start(0))?;
    out_file.write_all(&head)?;
    out_file.flush()?;
    drop(out_file);

    // Self-check exactly like shader_lib.write
    RomfsImage::open(&part)?;
    fs::rename(&part, dst)?;
    part_guard.disarm();
    Ok(total)
}

fn rewrite_json_chain(data: Vec<u8>, new_chain: &str) -> Vec<u8> {
    let pat = b"\"chain\"";
    let mut i = 0usize;
    while i + pat.len() <= data.len() {
        if &data[i..i + pat.len()] == pat {
            let mut j = i + pat.len();
            while j < data.len() && data[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < data.len() && data[j] == b':' {
                j += 1;
                while j < data.len() && data[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < data.len() && data[j] == b'"' {
                    let val_start = j + 1;
                    if let Some(rel_end) = data[val_start..].iter().position(|&b| b == b'"') {
                        let val_end = val_start + rel_end;
                        if &data[val_start..val_end] == new_chain.as_bytes() {
                            return data;
                        }
                        let mut out = Vec::with_capacity(data.len() + new_chain.len());
                        out.extend_from_slice(&data[..val_start]);
                        out.extend_from_slice(new_chain.as_bytes());
                        out.extend_from_slice(&data[val_end..]);
                        return out;
                    }
                }
            }
        }
        i += 1;
    }
    data
}

fn is_reflection_json(name: &str) -> bool {
    let b = name.as_bytes();
    b.len() > 22
        && name.ends_with(".json")
        && b[..16].iter().all(|c| c.is_ascii_hexdigit())
        && b[16] == b'_'
}

pub fn cmd_shader_pack(spec_path: &Path) -> Result<()> {
    let raw = fs::read(spec_path).with_context(|| format!("read {}", spec_path.display()))?;
    let spec: PackSpec = serde_json::from_slice(&raw)?;

    let db_paths: Vec<String> = if !spec.cas_dbs.is_empty() {
        spec.cas_dbs.clone()
    } else if let Some(p) = &spec.cas_db {
        vec![p.clone()]
    } else {
        Vec::new()
    };
    let used_dbs: HashSet<usize> = spec
        .entries
        .values()
        .filter_map(|ent| ent.cas.as_ref().map(|_| ent.db.unwrap_or(0)))
        .collect();
    let mut open_dbs: Vec<Option<(ffi::SqliteDb, bool)>> = Vec::with_capacity(db_paths.len());
    for (idx, p) in db_paths.iter().enumerate() {
        if !used_dbs.contains(&idx) {
            open_dbs.push(None);
            continue;
        }
        let db = ffi::SqliteDb::open_readonly(Path::new(p))?;
        let stmt = db.prepare("PRAGMA main.table_info(blob)")?;
        let mut has_data = false;
        while stmt.step()? == ffi::SQLITE_ROW {
            if stmt.col_text(1).as_deref() == Some("data") {
                has_data = true;
            }
        }
        drop(stmt);
        open_dbs.push(Some((db, !has_data)));
    }
    let old_img = match &spec.old_image {
        Some(p) => Some(RomfsImage::open(Path::new(p))?),
        None => None,
    };

    let mut cas_stmts: Vec<Option<ffi::SqliteStmt<'_>>> = Vec::with_capacity(open_dbs.len());
    for opt in &open_dbs {
        match opt {
            Some((db, cas_v2)) => {
                let sql = if *cas_v2 {
                    "SELECT b.codec, b.payload FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name=?"
                } else {
                    "SELECT 0, b.data FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name=?"
                };
                cas_stmts.push(Some(db.prepare(sql)?));
            }
            None => cas_stmts.push(None),
        }
    }

    let mut share_map = HashMap::new();
    let names: Vec<String> = spec.entries.keys().cloned().collect();
    for (name, ent) in &spec.entries {
        if let Some(s) = &ent.share {
            share_map.insert(name.clone(), s.clone());
        }
    }

    let entries = &spec.entries;
    let chain_rewrite = spec.chain_rewrite.as_deref();
    let count = write_image_from_sources(
        Path::new(&spec.dst),
        names,
        &share_map,
        spec.compress,
        spec.level,
        &spec.progress_file,
        |name| {
            let ent = &entries[name];
            if let Some(fp) = &ent.file {
                return fs::read(fp).with_context(|| format!("read {fp}"));
            }
            if let Some(ck) = &ent.cas {
                let db_idx = ent.db.unwrap_or(0);
                let stmt = cas_stmts
                    .get(db_idx)
                    .and_then(|s| s.as_ref())
                    .with_context(|| format!("cas_db index {db_idx} required for cas entry {ck}"))?;
                let data = read_cas_blob(stmt, ck)?;
                if let Some(ch) = chain_rewrite {
                    if is_reflection_json(name) {
                        return Ok(rewrite_json_chain(data, ch));
                    }
                }
                return Ok(data);
            }
            if let Some(ok) = &ent.old {
                let img = old_img.as_ref().context("old_image required for old entry")?;
                return img.read_entry_by_name(ok);
            }
            bail!("entry {name} has no source")
        },
    )?;
    let size = fs::metadata(&spec.dst)?.len();
    println!("{}: {count} files, {size} bytes", spec.dst);
    Ok(())
}

pub fn cmd_shader_subset(src: &Path, dst: &Path, skip_suffix: &[String], compress: bool, level: i32) -> Result<()> {
    let keep_name = |name: &str| -> bool {
        if name.starts_with('.') || name.contains(".tmp") || APP_LEAVE_OUT.contains(&name) {
            return false;
        }
        if !APP_SUFFIXES.iter().any(|s| name.ends_with(s)) {
            return false;
        }
        if skip_suffix.iter().any(|s| !s.is_empty() && name.ends_with(s)) {
            return false;
        }
        true
    };

    if src.is_file() {
        let img = RomfsImage::open(src)?;
        let mut names = Vec::new();
        let mut share = HashMap::new();
        for ent in img.file_entries() {
            if keep_name(&ent.name) {
                names.push(ent.name.clone());
                share.insert(ent.name.clone(), format!("{}:{}", ent.offset, ent.size));
            }
        }
        if !names.iter().any(|n| n.ends_with(".metallib")) {
            bail!("no shader libraries at {}", src.display());
        }
        let count = write_image_from_sources(dst, names, &share, compress, level, &None, |name| {
            img.read_entry_by_name(name)
        })?;
        let size = fs::metadata(dst)?.len();
        println!("{}: {count} files, {size} bytes", dst.display());
    } else if src.is_dir() {
        let mut names = Vec::new();
        for rd in fs::read_dir(src)? {
            let e = rd?;
            let n = e.file_name().to_string_lossy().into_owned();
            if keep_name(&n) && e.file_type()?.is_file() {
                names.push(n);
            }
        }
        if !names.iter().any(|n| n.ends_with(".metallib")) {
            bail!("no shader libraries at {}", src.display());
        }
        let share = HashMap::new();
        let count = write_image_from_sources(dst, names, &share, compress, level, &None, |name| {
            fs::read(src.join(name)).with_context(|| format!("read {}", src.join(name).display()))
        })?;
        let size = fs::metadata(dst)?.len();
        println!("{}: {count} files, {size} bytes", dst.display());
    } else {
        bail!("source not found: {}", src.display());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn temp_file_guard_cleans_on_drop_and_respects_disarm() {
        let dir = std::env::temp_dir().join(format!("nx18_guard_{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let p_drop = dir.join("drop.part");
        let p_keep = dir.join("keep.part");
        fs::write(&p_drop, b"a").unwrap();
        fs::write(&p_keep, b"b").unwrap();
        {
            let _g1 = TempFileGuard::new(p_drop.clone());
            let mut g2 = TempFileGuard::new(p_keep.clone());
            g2.disarm();
        }
        assert!(!p_drop.exists());
        assert!(p_keep.exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn write_image_from_sources_removes_part_on_error() {
        let dir = std::env::temp_dir().join(format!("nx18_shpack_err_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let dst = dir.join("out.img");
        let part = dir.join("out.img.part");
        let res = write_image_from_sources(
            &dst,
            vec!["a.metallib".to_string()],
            &HashMap::new(),
            false,
            3,
            &None,
            |_| bail!("simulated read failure"),
        );
        assert!(res.is_err());
        assert!(!part.exists(), "partial shader image leaked: {}", part.display());
        assert!(!dst.exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
