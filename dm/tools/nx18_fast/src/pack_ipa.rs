use crate::ffi;
use crate::par::{default_threads, par_try_map};
use anyhow::{bail, Context, Result};
use crc32fast::Hasher as Crc32;
use flate2::{Compress, Compression, FlushCompress};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{BufWriter, Seek, SeekFrom, Write};
use std::os::unix::fs::{FileExt, MetadataExt};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::time::Instant;

const LEVEL: u32 = 6;
const IDX_VERSION: u32 = 4;
const BIG: u64 = 256 << 20;
const BLOCK: usize = 8 << 20;
const WINDOW_DICT: usize = 32 << 10;
const CHUNK: usize = 16 << 20;
const L32: u64 = 0xFFFF_FFFF;
const L16: usize = 0xFFFF;
const DIR_MODE: u32 = 0o040755;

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

#[derive(Clone)]
struct Entry {
    name: String,
    path: Option<PathBuf>,
    size: u64,
    mode: u32,
    mtime_sec: i64,
    mtime_nsec: i64,
    ctime_nsec: i64,
    ino: u64,
    is_dir: bool,
    is_reg: bool,
    is_lnk: bool,
    root: PathBuf,
}

#[derive(Serialize, Deserialize)]
struct IdxFile {
    version: u32,
    level: u32,
    zlib: String,
    ipa: (u64, i64),
    files: HashMap<String, (u64, i64, i64, u64, bool)>,
}

struct ZipInfo {
    header_offset: u64,
    compress_type: u16,
    crc: u32,
    compress_size: u64,
    file_size: u64,
}

fn dos_time(sec: i64) -> (u16, u16) {
    let t = sec as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::localtime_r(&t, &mut tm) };
    let (y, mo, d, h, mi, s) = (
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec,
    );
    let (y, mo, d, h, mi, s) = if y < 1980 {
        (1980, 1, 1, 0, 0, 0)
    } else {
        (y, mo, d, h, mi, s)
    };
    let time = ((h as u16) << 11) | ((mi as u16) << 5) | ((s / 2) as u16);
    let date = (((y - 1980) as u16) << 9) | ((mo as u16) << 5) | (d as u16);
    (time, date)
}

fn local_header(e: &Entry, method: u16, crc: u32, csize: u64, usize: u64, z64: bool) -> Vec<u8> {
    let nb = e.name.as_bytes();
    let fl: u16 = if e.name.is_ascii() { 0 } else { 0x800 };
    let (t, d) = dos_time(if e.path.is_some() { e.mtime_sec } else { 0 });
    let ver: u16 = if z64 {
        45
    } else if method == 8 {
        20
    } else {
        10
    };
    let ext_len: u16 = if z64 { 20 } else { 0 };
    let mut buf = Vec::with_capacity(30 + nb.len() + ext_len as usize);
    buf.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
    buf.extend_from_slice(&ver.to_le_bytes());
    buf.extend_from_slice(&fl.to_le_bytes());
    buf.extend_from_slice(&method.to_le_bytes());
    buf.extend_from_slice(&t.to_le_bytes());
    buf.extend_from_slice(&d.to_le_bytes());
    buf.extend_from_slice(&crc.to_le_bytes());
    buf.extend_from_slice(&((if z64 { L32 } else { csize }) as u32).to_le_bytes());
    buf.extend_from_slice(&((if z64 { L32 } else { usize }) as u32).to_le_bytes());
    buf.extend_from_slice(&(nb.len() as u16).to_le_bytes());
    buf.extend_from_slice(&ext_len.to_le_bytes());
    buf.extend_from_slice(nb);
    if z64 {
        buf.extend_from_slice(&1u16.to_le_bytes());
        buf.extend_from_slice(&16u16.to_le_bytes());
        buf.extend_from_slice(&usize.to_le_bytes());
        buf.extend_from_slice(&csize.to_le_bytes());
    }
    buf
}

fn central_record(e: &Entry, off: u64, method: u16, crc: u32, csize: u64, usize: u64) -> Vec<u8> {
    let nb = e.name.as_bytes();
    let fl: u16 = if e.name.is_ascii() { 0 } else { 0x800 };
    let (t, d) = dos_time(if e.path.is_some() { e.mtime_sec } else { 0 });
    let mut z = Vec::new();
    if usize >= L32 {
        z.push(usize);
    }
    if csize >= L32 {
        z.push(csize);
    }
    if off >= L32 {
        z.push(off);
    }
    let ext_len = (if z.is_empty() { 0 } else { 4 + 8 * z.len() }) as u16;
    let ver_need: u16 = if !z.is_empty() {
        45
    } else if method == 8 {
        20
    } else {
        10
    };
    let mode = if e.path.is_some() { e.mode } else { DIR_MODE };
    let ext_attr = (mode << 16) | (if e.is_dir { 0x10 } else { 0 });

    let mut buf = Vec::with_capacity(46 + nb.len() + ext_len as usize);
    buf.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
    buf.extend_from_slice(&0x031Eu16.to_le_bytes());
    buf.extend_from_slice(&ver_need.to_le_bytes());
    buf.extend_from_slice(&fl.to_le_bytes());
    buf.extend_from_slice(&method.to_le_bytes());
    buf.extend_from_slice(&t.to_le_bytes());
    buf.extend_from_slice(&d.to_le_bytes());
    buf.extend_from_slice(&crc.to_le_bytes());
    buf.extend_from_slice(&(csize.min(L32) as u32).to_le_bytes());
    buf.extend_from_slice(&(usize.min(L32) as u32).to_le_bytes());
    buf.extend_from_slice(&(nb.len() as u16).to_le_bytes());
    buf.extend_from_slice(&ext_len.to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes()); // comment len
    buf.extend_from_slice(&0u16.to_le_bytes()); // disk start
    buf.extend_from_slice(&0u16.to_le_bytes()); // internal attr
    buf.extend_from_slice(&ext_attr.to_le_bytes());
    buf.extend_from_slice(&(off.min(L32) as u32).to_le_bytes());
    buf.extend_from_slice(nb);
    if !z.is_empty() {
        buf.extend_from_slice(&1u16.to_le_bytes());
        buf.extend_from_slice(&((8 * z.len()) as u16).to_le_bytes());
        for v in z {
            buf.extend_from_slice(&v.to_le_bytes());
        }
    }
    buf
}

fn crc32_of(data: &[u8]) -> u32 {
    let mut h = Crc32::new();
    h.update(data);
    h.finalize()
}

fn raw_deflate_whole(data: &[u8]) -> Result<Vec<u8>> {
    let mut c = Compress::new(Compression::new(LEVEL), false);
    let mut out = Vec::with_capacity(data.len() / 2 + 64);
    let mut buf = vec![0u8; (data.len() / 2 + 128).clamp(4096, 1 << 20)];
    let mut in_pos = 0usize;
    loop {
        let before_in = c.total_in();
        let before_out = c.total_out();
        let st = c.compress(&data[in_pos..], &mut buf, FlushCompress::Finish)?;
        in_pos += (c.total_in() - before_in) as usize;
        let wrote = (c.total_out() - before_out) as usize;
        out.extend_from_slice(&buf[..wrote]);
        if st == flate2::Status::StreamEnd {
            break;
        }
        if wrote == 0 && in_pos == data.len() {
            buf.resize(buf.len() * 2, 0);
        }
    }
    Ok(out)
}

fn raw_deflate_block(dict: &[u8], raw: &[u8], last: bool) -> Result<Vec<u8>> {
    let mut c = Compress::new(Compression::new(LEVEL), false);
    if !dict.is_empty() {
        c.set_dictionary(dict)?;
    }
    let flush = if last {
        FlushCompress::Finish
    } else {
        FlushCompress::Sync
    };
    let mut out = Vec::with_capacity(raw.len() / 2 + 64);
    let mut buf = vec![0u8; (raw.len() / 2 + 128).max(65536)];
    let mut in_pos = 0usize;
    loop {
        let before_in = c.total_in();
        let before_out = c.total_out();
        let st = c.compress(&raw[in_pos..], &mut buf, flush)?;
        in_pos += (c.total_in() - before_in) as usize;
        let wrote = (c.total_out() - before_out) as usize;
        out.extend_from_slice(&buf[..wrote]);
        if last {
            if st == flate2::Status::StreamEnd {
                break;
            }
        } else if in_pos >= raw.len() && wrote < buf.len() {
            break;
        }
        if wrote == 0 && in_pos >= raw.len() {
            break;
        }
    }
    Ok(out)
}

fn parse_old_zip(path: &Path) -> Option<(File, HashMap<String, ZipInfo>)> {
    let f = File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    if len < 22 {
        return None;
    }
    let tail_len = len.min(65557) as usize;
    let mut tail = vec![0u8; tail_len];
    f.read_exact_at(&mut tail, len - tail_len as u64).ok()?;
    let mut eocd_pos = None;
    for i in (0..=tail_len - 22).rev() {
        if &tail[i..i + 4] == b"PK\x05\x06" {
            eocd_pos = Some(i);
            break;
        }
    }
    let ep = eocd_pos?;
    let mut count = u16::from_le_bytes(tail[ep + 10..ep + 12].try_into().ok()?) as u64;
    let mut cd_size = u32::from_le_bytes(tail[ep + 12..ep + 16].try_into().ok()?) as u64;
    let mut cd_off = u32::from_le_bytes(tail[ep + 16..ep + 20].try_into().ok()?) as u64;

    if count == L16 as u64 || cd_size == L32 || cd_off == L32 {
        if ep >= 20 && &tail[ep - 20..ep - 16] == b"PK\x06\x07" {
            let z64_off = u64::from_le_bytes(tail[ep - 12..ep - 4].try_into().ok()?);
            let mut z64 = [0u8; 56];
            f.read_exact_at(&mut z64, z64_off).ok()?;
            if &z64[0..4] != b"PK\x06\x06" {
                return None;
            }
            count = u64::from_le_bytes(z64[32..40].try_into().ok()?);
            cd_size = u64::from_le_bytes(z64[40..48].try_into().ok()?);
            cd_off = u64::from_le_bytes(z64[48..56].try_into().ok()?);
        }
    }
    if cd_off.checked_add(cd_size).map_or(true, |end| end > len) || cd_size > (256 << 20) {
        return None;
    }
    let mut cd = vec![0u8; cd_size as usize];
    f.read_exact_at(&mut cd, cd_off).ok()?;
    let mut infos = HashMap::with_capacity(count as usize);
    let mut p = 0usize;
    for _ in 0..count {
        if p + 46 > cd.len() || &cd[p..p + 4] != b"PK\x01\x02" {
            return None;
        }
        let method = u16::from_le_bytes(cd[p + 10..p + 12].try_into().ok()?);
        let crc = u32::from_le_bytes(cd[p + 16..p + 20].try_into().ok()?);
        let mut csize = u32::from_le_bytes(cd[p + 20..p + 24].try_into().ok()?) as u64;
        let mut usize = u32::from_le_bytes(cd[p + 24..p + 28].try_into().ok()?) as u64;
        let nl = u16::from_le_bytes(cd[p + 28..p + 30].try_into().ok()?) as usize;
        let el = u16::from_le_bytes(cd[p + 30..p + 32].try_into().ok()?) as usize;
        let cl = u16::from_le_bytes(cd[p + 32..p + 34].try_into().ok()?) as usize;
        let mut off = u32::from_le_bytes(cd[p + 42..p + 46].try_into().ok()?) as u64;
        let name = String::from_utf8_lossy(&cd[p + 46..p + 46 + nl]).into_owned();
        let extra = &cd[p + 46 + nl..p + 46 + nl + el];
        let mut ep2 = 0usize;
        while ep2 + 4 <= extra.len() {
            let tag = u16::from_le_bytes(extra[ep2..ep2 + 2].try_into().ok()?);
            let sz = u16::from_le_bytes(extra[ep2 + 2..ep2 + 4].try_into().ok()?) as usize;
            if ep2 + 4 + sz > extra.len() {
                break;
            }
            if tag == 1 {
                let mut q = ep2 + 4;
                if usize == L32 && q + 8 <= ep2 + 4 + sz {
                    usize = u64::from_le_bytes(extra[q..q + 8].try_into().ok()?);
                    q += 8;
                }
                if csize == L32 && q + 8 <= ep2 + 4 + sz {
                    csize = u64::from_le_bytes(extra[q..q + 8].try_into().ok()?);
                    q += 8;
                }
                if off == L32 && q + 8 <= ep2 + 4 + sz {
                    off = u64::from_le_bytes(extra[q..q + 8].try_into().ok()?);
                }
            }
            ep2 += 4 + sz;
        }
        infos.insert(
            name,
            ZipInfo {
                header_offset: off,
                compress_type: method,
                crc,
                compress_size: csize,
                file_size: usize,
            },
        );
        p += 46 + nl + el + cl;
    }
    Some((f, infos))
}

fn collect_entries(
    maps: &[(String, PathBuf)],
    skip: &HashSet<String>,
    skip_suffix: &[String],
) -> Result<Vec<Entry>> {
    let roots: HashSet<String> = maps.iter().map(|(a, _)| a.clone()).collect();
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut parents = HashSet::new();

    fn push_entry(
        out: &mut Vec<Entry>,
        seen: &mut HashSet<String>,
        parents: &HashSet<String>,
        name: String,
        path: Option<PathBuf>,
        meta: Option<fs::Metadata>,
        root: &Path,
    ) -> Result<()> {
        if parents.contains(&name) && meta.as_ref().map(|m| m.is_dir()).unwrap_or(false) {
            return Ok(());
        }
        if !seen.insert(name.clone()) {
            bail!("[RED] pack_ipa: {name} twice in the archive");
        }
        let (size, mode, mtime_sec, mtime_nsec, ctime_nsec, ino, is_dir, is_reg, is_lnk) =
            if let Some(m) = meta {
                (
                    m.len(),
                    m.mode(),
                    m.mtime(),
                    m.mtime() * 1_000_000_000 + m.mtime_nsec(),
                    m.ctime() * 1_000_000_000 + m.ctime_nsec(),
                    m.ino(),
                    m.file_type().is_dir(),
                    m.file_type().is_file(),
                    m.file_type().is_symlink(),
                )
            } else {
                (0, DIR_MODE, 0, 0, 0, 0, true, false, false)
            };
        out.push(Entry {
            name,
            path,
            size,
            mode,
            mtime_sec,
            mtime_nsec,
            ctime_nsec,
            ino,
            is_dir,
            is_reg,
            is_lnk,
            root: root.to_path_buf(),
        });
        Ok(())
    }

    fn walk(
        dir: &Path,
        arc: &str,
        root: &Path,
        roots: &HashSet<String>,
        skip: &HashSet<String>,
        skip_suffix: &[String],
        out: &mut Vec<Entry>,
        seen: &mut HashSet<String>,
        parents: &HashSet<String>,
    ) -> Result<()> {
        let mut children: Vec<_> = fs::read_dir(dir)?
            .collect::<std::io::Result<Vec<_>>>()?;
        children.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
        for e in children {
            let fname = e.file_name().to_string_lossy().into_owned();
            let name = format!("{arc}/{fname}");
            if skip.contains(&name) || roots.contains(&name) {
                continue;
            }
            let meta = fs::symlink_metadata(e.path())?;
            if !meta.file_type().is_dir()
                && skip_suffix.iter().any(|s| !s.is_empty() && fname.ends_with(s))
            {
                continue;
            }
            if meta.file_type().is_dir() {
                push_entry(out, seen, parents, format!("{name}/"), Some(e.path()), Some(meta), root)?;
                walk(&e.path(), &name, root, roots, skip, skip_suffix, out, seen, parents)?;
            } else if meta.file_type().is_file() || meta.file_type().is_symlink() {
                push_entry(out, seen, parents, name, Some(e.path()), Some(meta), root)?;
            } else {
                bail!("[RED] pack_ipa: neither a file, a folder nor a symlink: {}", e.path().display());
            }
        }
        Ok(())
    }

    for (arc, src) in maps {
        let parts: Vec<&str> = arc.split('/').collect();
        for i in 1..parts.len() {
            let p = format!("{}/", parts[..i].join("/"));
            if !seen.contains(&p) {
                push_entry(&mut out, &mut seen, &parents, p.clone(), None, None, src)?;
                parents.insert(p);
            }
        }
        let meta = fs::metadata(src).with_context(|| format!("stat {}", src.display()))?;
        if meta.is_file() {
            push_entry(&mut out, &mut seen, &parents, arc.clone(), Some(src.clone()), Some(meta), src)?;
        } else {
            push_entry(&mut out, &mut seen, &parents, format!("{arc}/"), Some(src.clone()), Some(meta), src)?;
            walk(src, arc, src, &roots, skip, skip_suffix, &mut out, &mut seen, &parents)?;
        }
    }
    Ok(out)
}

fn is_zstd_img(path: &Option<PathBuf>) -> bool {
    let Some(p) = path else { return false };
    if p.extension().and_then(|e| e.to_str()).map(|s| s.eq_ignore_ascii_case("img")) != Some(true) {
        return false;
    }
    let Ok(f) = File::open(p) else { return false };
    let mut magic = [0u8; 8];
    f.read_exact_at(&mut magic, 0).is_ok() && &magic == b"DMROMFS2"
}

fn check_match(
    e: &Entry,
    row: Option<&(u64, i64, i64, u64, bool)>,
    info: &ZipInfo,
    old: &File,
    idx: &IdxFile,
    apfs: &HashMap<PathBuf, bool>,
) -> Option<Vec<u8>> {
    if !e.is_dir && !apfs.get(&e.root).copied().unwrap_or(false) {
        return None;
    }
    let mut data = Vec::new();
    let (method, crc, csize, usize) = if e.is_reg {
        let want = row?;
        if idx.files.get(&e.name) != Some(want)
            || info.file_size != e.size
            || (info.compress_type != 0 && info.compress_type != 8)
        {
            return None;
        }
        (info.compress_type, info.crc, info.compress_size, info.file_size)
    } else {
        if e.is_lnk {
            let target = fs::read_link(e.path.as_ref()?).ok()?;
            data = target.as_os_str().as_encoded_bytes().to_vec();
        }
        let crc = crc32_of(&data);
        if (info.compress_type, info.crc, info.compress_size, info.file_size)
            != (0, crc, data.len() as u64, data.len() as u64)
        {
            return None;
        }
        (0u16, crc, data.len() as u64, data.len() as u64)
    };
    let h = local_header(e, method, crc, csize, usize, usize >= L32 || csize >= L32);
    if info.header_offset + h.len() as u64 + csize > idx.ipa.0 {
        return None;
    }
    let mut check = vec![0u8; h.len() + data.len()];
    old.read_exact_at(&mut check, info.header_offset).ok()?;
    if check[..h.len()] != h[..] || check[h.len()..] != data[..] {
        return None;
    }
    Some(h)
}

pub fn cmd_pack_ipa(
    out_path: &Path,
    store_arg: &str,
    skip: &[String],
    skip_suffix: &[String],
    no_reuse: bool,
    raw_maps: &[String],
) -> Result<()> {
    let t0 = Instant::now();
    let mut maps: Vec<(String, PathBuf)> = Vec::new();
    let mut seen_arcs = HashSet::new();
    for m in raw_maps {
        let Some((arc, src)) = m.split_once('=') else {
            bail!("[RED] pack_ipa: not <archive path>=<file or folder>: {m}");
        };
        let arc = arc.trim_matches('/').to_string();
        let src_p = PathBuf::from(src);
        if arc.is_empty() || (!src_p.is_file() && !src_p.is_dir()) {
            bail!("[RED] pack_ipa: not <archive path>=<file or folder>: {m}");
        }
        if !seen_arcs.insert(arc.clone()) {
            bail!("[RED] pack_ipa: mapping twice in the archive");
        }
        maps.push((arc, src_p));
    }

    let store_exts: Vec<String> = store_arg
        .split(':')
        .filter(|s| !s.is_empty())
        .map(|s| s.to_lowercase())
        .collect();
    let skip_set: HashSet<String> = skip.iter().map(|s| s.trim_matches('/').to_string()).collect();

    let es = collect_entries(&maps, &skip_set, skip_suffix)?;
    let total_bytes: u64 = es.iter().filter(|e| e.is_reg).map(|e| e.size).sum();
    println!("pack: {} entries, {} bytes", es.len(), total_bytes);
    let _ = std::io::stdout().flush();

    let mut apfs: HashMap<PathBuf, bool> = HashMap::new();
    for (_, src) in &maps {
        apfs.entry(src.clone()).or_insert_with(|| {
            ffi::fs_type_name(src).as_deref() == Some("apfs")
        });
    }
    let disabled: Vec<String> = maps
        .iter()
        .filter(|(_, src)| !apfs.get(src).copied().unwrap_or(false))
        .map(|(arc, _)| format!("reuse off for {arc}: not APFS"))
        .collect();

    let flags: Vec<bool> = es
        .iter()
        .map(|e| {
            if is_zstd_img(&e.path) {
                false
            } else if !store_exts.is_empty() {
                let low = e.name.to_lowercase();
                !store_exts.iter().any(|s| low.ends_with(s))
            } else {
                true
            }
        })
        .collect();

    let mut files_idx: HashMap<String, (u64, i64, i64, u64, bool)> = HashMap::new();
    for (e, &def) in es.iter().zip(flags.iter()) {
        if e.is_reg {
            files_idx.insert(
                e.name.clone(),
                (e.size, e.mtime_nsec, e.ctime_nsec, e.ino, def),
            );
        }
    }

    let part = PathBuf::from(format!("{}.partial", out_path.display()));
    let tmp_clone = PathBuf::from(format!("{}.clone", out_path.display()));
    let idx_path = PathBuf::from(format!("{}.idx", out_path.display()));
    let idx_part = PathBuf::from(format!("{}.idx.partial", out_path.display()));
    let _ = fs::remove_file(&part);
    let _ = fs::remove_file(&tmp_clone);
    let _ = fs::remove_file(&idx_part);
    let mut part_guard = TempFileGuard::new(part.clone());
    let mut clone_guard = TempFileGuard::new(tmp_clone.clone());
    let mut idx_part_guard = TempFileGuard::new(idx_part.clone());

    let zlib_id = "zlib-rs-nx18-fast";
    let old_state = if !no_reuse && apfs.values().any(|&v| v) {
        (|| -> Option<(File, IdxFile, HashMap<String, ZipInfo>)> {
            let idx: IdxFile = serde_json::from_slice(&fs::read(&idx_path).ok()?).ok()?;
            let meta = fs::metadata(out_path).ok()?;
            if idx.version != IDX_VERSION
                || idx.level != LEVEL
                || idx.zlib != zlib_id
                || idx.ipa != (meta.len(), meta.mtime() * 1_000_000_000 + meta.mtime_nsec())
            {
                return None;
            }
            let (f, infos) = parse_old_zip(out_path)?;
            Some((f, idx, infos))
        })()
    } else {
        None
    };

    let mut keep_count = 0usize;
    let mut kept_bytes = 0u64;
    let mut cd: Vec<Vec<u8>> = Vec::with_capacity(es.len());
    let mut reused_count = 0u64;
    let mut stored_bytes = 0u64;
    let mut deflated_bytes = 0u64;
    let mut wrote_bytes = 0u64;

    if let Some((ref old_f, ref idx, ref infos)) = old_state {
        let mut pos = 0u64;
        let mut keep_tmp = Vec::new();
        for e in &es {
            let Some(info) = infos.get(&e.name) else {
                break;
            };
            if info.header_offset != pos {
                break;
            }
            let Some(h) = check_match(e, files_idx.get(&e.name), info, old_f, idx, &apfs) else {
                break;
            };
            keep_tmp.push((e, info, h));
            pos += (info.compress_size) + keep_tmp.last().unwrap().2.len() as u64;
        }
        if pos > 0 && ffi::mac_fclonefileat(old_f.as_raw_fd(), &tmp_clone) {
            if let Ok(cf) = OpenOptions::new().write(true).open(&tmp_clone) {
                if cf.set_len(pos).is_ok() {
                    drop(cf);
                    fs::rename(&tmp_clone, &part)?;
                    clone_guard.disarm();
                    keep_count = keep_tmp.len();
                    kept_bytes = pos;
                    for (e, info, _) in keep_tmp {
                        cd.push(central_record(
                            e,
                            info.header_offset,
                            info.compress_type,
                            info.crc,
                            info.compress_size,
                            info.file_size,
                        ));
                        if info.compress_type == 8 {
                            deflated_bytes += info.file_size;
                        } else {
                            stored_bytes += info.file_size;
                        }
                        if e.is_reg {
                            reused_count += 1;
                        }
                    }
                }
            }
        }
        let _ = fs::remove_file(&tmp_clone);
    }

    println!("pack: keeping {} bytes", kept_bytes);
    let _ = std::io::stdout().flush();

    let out_file = if kept_bytes > 0 {
        let mut f = OpenOptions::new().read(true).write(true).open(&part)?;
        f.seek(SeekFrom::Start(kept_bytes))?;
        f
    } else {
        File::create(&part)?
    };
    let mut writer = BufWriter::with_capacity(4 << 20, out_file);
    let mut pos = kept_bytes;
    let threads = default_threads();

    // Process remaining entries, batching small regular files for parallel deflate
    let mut i = keep_count;
    while i < es.len() {
        let e = &es[i];
        let deflate = flags[i];

        // Reusable from old IPA?
        if e.is_reg {
            if let Some((ref old_f, ref idx, ref infos)) = old_state {
                if let Some(info) = infos.get(&e.name) {
                    if let Some(old_h) = check_match(e, files_idx.get(&e.name), info, old_f, idx, &apfs) {
                        let nl = u16::from_le_bytes(old_h[26..28].try_into().unwrap()) as u64;
                        let el = u16::from_le_bytes(old_h[28..30].try_into().unwrap()) as u64;
                        let mut left = info.compress_size;
                        let mut at = info.header_offset + 30 + nl + el;
                        let z64 = info.file_size >= L32 || info.compress_size >= L32;
                        let h = local_header(e, info.compress_type, info.crc, info.compress_size, info.file_size, z64);
                        let off = pos;
                        writer.write_all(&h)?;
                        pos += h.len() as u64;
                        wrote_bytes += h.len() as u64;
                        let mut buf = vec![0u8; left.min(CHUNK as u64) as usize];
                        while left > 0 {
                            let n = left.min(buf.len() as u64) as usize;
                            old_f.read_exact_at(&mut buf[..n], at)?;
                            writer.write_all(&buf[..n])?;
                            pos += n as u64;
                            wrote_bytes += n as u64;
                            at += n as u64;
                            left -= n as u64;
                        }
                        cd.push(central_record(e, off, info.compress_type, info.crc, info.compress_size, info.file_size));
                        if info.compress_type == 8 {
                            deflated_bytes += info.file_size;
                        } else {
                            stored_bytes += info.file_size;
                        }
                        reused_count += 1;
                        i += 1;
                        continue;
                    }
                }
            }
        }

        if !e.is_reg {
            let (data, crc) = if e.is_lnk {
                let target = fs::read_link(e.path.as_ref().unwrap())?;
                let bytes = target.as_os_str().as_encoded_bytes().to_vec();
                let c = crc32_of(&bytes);
                (bytes, c)
            } else {
                (Vec::new(), 0)
            };
            let h = local_header(e, 0, crc, data.len() as u64, data.len() as u64, false);
            let off = pos;
            writer.write_all(&h)?;
            if !data.is_empty() {
                writer.write_all(&data)?;
            }
            pos += (h.len() + data.len()) as u64;
            wrote_bytes += (h.len() + data.len()) as u64;
            cd.push(central_record(e, off, 0, crc, data.len() as u64, data.len() as u64));
            stored_bytes += data.len() as u64;
            i += 1;
            continue;
        }

        if e.size > BIG {
            // Stream big file with parallel 8 MiB block deflate primed with 32 KiB dict
            let usize = e.size;
            let z64 = usize >= L32;
            let src_f = File::open(e.path.as_ref().unwrap())?;
            let off = pos;
            let h = local_header(e, if deflate { 8 } else { 0 }, 0, if deflate { 0 } else { usize }, usize, z64);
            writer.write_all(&h)?;
            pos += h.len() as u64;
            wrote_bytes += h.len() as u64;

            let mut crc_h = Crc32::new();
            let mut csize = 0u64;
            if deflate {
                let num_blocks = ((usize + BLOCK as u64 - 1) / BLOCK as u64) as usize;
                let window = (threads * 2).max(4);
                let mut bi = 0usize;
                while bi < num_blocks {
                    let bend = (bi + window).min(num_blocks);
                    let idxs: Vec<usize> = (bi..bend).collect();
                    let results = par_try_map(&idxs, threads, |_, &idx| -> Result<(Vec<u8>, usize, Vec<u8>)> {
                        let boff = (idx as u64) * (BLOCK as u64);
                        let blen = (BLOCK as u64).min(usize - boff) as usize;
                        let pre = boff.min(WINDOW_DICT as u64) as usize;
                        let mut buf = vec![0u8; pre + blen];
                        src_f.read_exact_at(&mut buf, boff - pre as u64)?;
                        let dict = &buf[..pre];
                        let raw = &buf[pre..];
                        let z = raw_deflate_block(dict, raw, idx + 1 == num_blocks)?;
                        Ok((buf, pre, z))
                    })?;
                    for (buf, pre, z) in results {
                        crc_h.update(&buf[pre..]);
                        writer.write_all(&z)?;
                        pos += z.len() as u64;
                        csize += z.len() as u64;
                        wrote_bytes += z.len() as u64;
                    }
                    bi = bend;
                }
            } else {
                let mut buf = vec![0u8; CHUNK];
                let mut boff = 0u64;
                while boff < usize {
                    let n = (usize - boff).min(CHUNK as u64) as usize;
                    src_f.read_exact_at(&mut buf[..n], boff)?;
                    crc_h.update(&buf[..n]);
                    writer.write_all(&buf[..n])?;
                    pos += n as u64;
                    csize += n as u64;
                    wrote_bytes += n as u64;
                    boff += n as u64;
                }
            }
            let crc = crc_h.finalize();
            let method = if deflate && csize < usize {
                8u16
            } else if deflate {
                // Redo stored
                writer.flush()?;
                let mut inner = writer.into_inner()?;
                inner.set_len(off + h.len() as u64)?;
                inner.seek(SeekFrom::Start(off))?;
                let h2 = local_header(e, 0, crc, usize, usize, z64);
                inner.write_all(&h2)?;
                pos = off + h2.len() as u64;
                let mut buf = vec![0u8; CHUNK];
                let mut boff = 0u64;
                while boff < usize {
                    let n = (usize - boff).min(CHUNK as u64) as usize;
                    src_f.read_exact_at(&mut buf[..n], boff)?;
                    inner.write_all(&buf[..n])?;
                    pos += n as u64;
                    wrote_bytes += n as u64;
                    boff += n as u64;
                }
                csize = usize;
                writer = BufWriter::with_capacity(4 << 20, inner);
                0u16
            } else {
                0u16
            };

            if method == 8 || !deflate {
                writer.flush()?;
                let mut inner = writer.into_inner()?;
                inner.seek(SeekFrom::Start(off + 14))?;
                let mut patch = Vec::with_capacity(12);
                patch.extend_from_slice(&crc.to_le_bytes());
                if !z64 {
                    patch.extend_from_slice(&(csize as u32).to_le_bytes());
                    patch.extend_from_slice(&(usize as u32).to_le_bytes());
                }
                inner.write_all(&patch)?;
                wrote_bytes += patch.len() as u64;
                if z64 {
                    inner.seek(SeekFrom::Start(off + 30 + e.name.len() as u64 + 4))?;
                    let mut zp = [0u8; 16];
                    zp[..8].copy_from_slice(&usize.to_le_bytes());
                    zp[8..].copy_from_slice(&csize.to_le_bytes());
                    inner.write_all(&zp)?;
                    wrote_bytes += 16;
                }
                inner.seek(SeekFrom::Start(pos))?;
                writer = BufWriter::with_capacity(4 << 20, inner);
            }
            cd.push(central_record(e, off, method, crc, csize, usize));
            if method == 8 {
                deflated_bytes += usize;
            } else {
                stored_bytes += usize;
            }
            i += 1;
            continue;
        }

        // Batch consecutive small/medium non-reusable regular files for parallel deflate
        let mut batch_end = i;
        let mut batch_bytes = 0u64;
        while batch_end < es.len()
            && es[batch_end].is_reg
            && es[batch_end].size <= BIG
            && (batch_end - i) < 256
            && batch_bytes + es[batch_end].size <= (512 << 20)
        {
            if let Some((_, ref idx, ref infos)) = old_state {
                if infos.contains_key(&es[batch_end].name) && idx.files.get(&es[batch_end].name) == files_idx.get(&es[batch_end].name) {
                    if batch_end > i {
                        break;
                    }
                }
            }
            batch_bytes += es[batch_end].size;
            batch_end += 1;
        }
        let slice: Vec<(Entry, bool)> = (i..batch_end).map(|k| (es[k].clone(), flags[k])).collect();
        let packed = par_try_map(&slice, threads, |_, (ent, def)| -> Result<(u16, u32, Vec<u8>, u64)> {
            let data = fs::read(ent.path.as_ref().unwrap())?;
            let usize = data.len() as u64;
            let crc = crc32_of(&data);
            if *def && !data.is_empty() {
                let z = raw_deflate_whole(&data)?;
                if z.len() < data.len() {
                    return Ok((8, crc, z, usize));
                }
            }
            Ok((0, crc, data, usize))
        })?;
        for ((ent, _), (method, crc, data, usize)) in slice.into_iter().zip(packed.into_iter()) {
            let h = local_header(&ent, method, crc, data.len() as u64, usize, false);
            let off = pos;
            writer.write_all(&h)?;
            if !data.is_empty() {
                writer.write_all(&data)?;
            }
            pos += (h.len() + data.len()) as u64;
            wrote_bytes += (h.len() + data.len()) as u64;
            cd.push(central_record(&ent, off, method, crc, data.len() as u64, usize));
            if method == 8 {
                deflated_bytes += usize;
            } else {
                stored_bytes += usize;
            }
        }
        i = batch_end;
    }

    // Write central directory + Zip64/EOCD
    let cd_off = pos;
    let cd_count = cd.len();
    let cd_size: u64 = cd.iter().map(|r| r.len() as u64).sum();
    for rec in &cd {
        writer.write_all(rec)?;
        pos += rec.len() as u64;
        wrote_bytes += rec.len() as u64;
    }
    if cd_count >= L16 || cd_off >= L32 || cd_size >= L32 {
        let z64_off = pos;
        let mut z = Vec::with_capacity(56);
        z.extend_from_slice(&0x0606_4B50u32.to_le_bytes());
        z.extend_from_slice(&44u64.to_le_bytes());
        z.extend_from_slice(&0x031Eu16.to_le_bytes());
        z.extend_from_slice(&45u16.to_le_bytes());
        z.extend_from_slice(&0u32.to_le_bytes());
        z.extend_from_slice(&0u32.to_le_bytes());
        z.extend_from_slice(&(cd_count as u64).to_le_bytes());
        z.extend_from_slice(&(cd_count as u64).to_le_bytes());
        z.extend_from_slice(&cd_size.to_le_bytes());
        z.extend_from_slice(&cd_off.to_le_bytes());
        writer.write_all(&z)?;
        let mut loc = Vec::with_capacity(20);
        loc.extend_from_slice(&0x0706_4B50u32.to_le_bytes());
        loc.extend_from_slice(&0u32.to_le_bytes());
        loc.extend_from_slice(&z64_off.to_le_bytes());
        loc.extend_from_slice(&1u32.to_le_bytes());
        writer.write_all(&loc)?;
        wrote_bytes += (z.len() + loc.len()) as u64;
    }
    let mut eocd = Vec::with_capacity(22);
    eocd.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&(cd_count.min(L16) as u16).to_le_bytes());
    eocd.extend_from_slice(&(cd_count.min(L16) as u16).to_le_bytes());
    eocd.extend_from_slice(&(cd_size.min(L32) as u32).to_le_bytes());
    eocd.extend_from_slice(&(cd_off.min(L32) as u32).to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    writer.write_all(&eocd)?;
    wrote_bytes += eocd.len() as u64;
    writer.flush()?;
    drop(writer);
    drop(old_state);

    let st = fs::metadata(&part)?;
    fs::rename(&part, out_path)?;
    part_guard.disarm();

    let idx_data = serde_json::to_vec(&IdxFile {
        version: IDX_VERSION,
        level: LEVEL,
        zlib: zlib_id.to_string(),
        ipa: (st.len(), st.mtime() * 1_000_000_000 + st.mtime_nsec()),
        files: files_idx,
    })?;
    if fs::write(&idx_part, &idx_data).is_ok() {
        if fs::rename(&idx_part, &idx_path).is_ok() {
            idx_part_guard.disarm();
        }
        wrote_bytes += idx_data.len() as u64;
    }

    let dt = t0.elapsed().as_secs_f64();
    let suffix = if disabled.is_empty() {
        String::new()
    } else {
        format!("; {}", disabled.join("; "))
    };
    println!(
        "packed: {} entries, stored {:.2} GB, deflated {:.2} GB, archive {:.2} GB, kept {:.2} GB, reused {} files in {:.0} s, wrote {:.2} GB{}",
        es.len(),
        stored_bytes as f64 / (1u64 << 30) as f64,
        deflated_bytes as f64 / (1u64 << 30) as f64,
        st.len() as f64 / (1u64 << 30) as f64,
        kept_bytes as f64 / (1u64 << 30) as f64,
        reused_count,
        dt,
        wrote_bytes as f64 / (1u64 << 30) as f64,
        suffix
    );
    Ok(())
}
