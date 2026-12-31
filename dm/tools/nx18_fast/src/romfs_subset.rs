use crate::romfs_img::{
    ALIGN, ENT_SIZE, HEAD2_SIZE, HEAD_SIZE, IMG_ENT_COMP_MASK, IMG_ENT_LZ4_BLK, IMG_ENT_ZSTD,
    IMG_ENT_ZSTD_BLK, IMG_ENT_ZSTD_DICT, IMG_ZBLK_RAW_BIT, MAGIC1, MAGIC2, ZDICT_MAX,
};
use anyhow::{bail, Context, Result};
use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{BufWriter, Seek, SeekFrom, Write};
use crate::io_at::FileReadAt;
use std::path::{Path, PathBuf};

const MAX_INDEX_BYTES: u64 = 256 << 20;

struct PartGuard {
    path: PathBuf,
    armed: bool,
}

impl PartGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }
    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for PartGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

#[derive(Clone)]
struct RawEnt {
    a: u64,
    b: u64,
    name: Vec<u8>,
    kind: u8,
    flags: u8,
}

fn stored_payload_len(file: &File, ent: &RawEnt, data_end: u64) -> Result<u64> {
    let comp = ent.flags & IMG_ENT_COMP_MASK;
    if comp == 0 {
        if ent.offset_plus(ent.b) > data_end {
            bail!("raw entry out of bounds: {:?}", String::from_utf8_lossy(&ent.name));
        }
        return Ok(ent.b);
    }
    if comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT {
        if ent.a + 4 > data_end {
            bail!("zstd entry header out of bounds");
        }
        let mut buf = [0u8; 4];
        file.read_exact_at(&mut buf, ent.a)?;
        let clen = u32::from_le_bytes(buf) as u64;
        let total = 4u64.saturating_add(clen);
        if ent.a.saturating_add(total) > data_end {
            bail!("zstd entry payload out of bounds");
        }
        return Ok(total);
    }
    if comp == IMG_ENT_ZSTD_BLK || comp == IMG_ENT_LZ4_BLK {
        if ent.a + 8 > data_end {
            bail!("block entry header out of bounds");
        }
        let mut hdr = [0u8; 8];
        file.read_exact_at(&mut hdr, ent.a)?;
        let nblk = u32::from_le_bytes(hdr[4..8].try_into().unwrap()) as u64;
        let tbl_bytes = nblk.saturating_mul(8);
        let payload_start = ent.a.saturating_add(8).saturating_add(tbl_bytes);
        if payload_start > data_end {
            bail!("block entry table out of bounds");
        }
        if nblk == 0 {
            return Ok(8);
        }
        let mut last = [0u8; 8];
        file.read_exact_at(&mut last, ent.a + 8 + (nblk - 1) * 8)?;
        let last_end = u64::from_le_bytes(last) & !IMG_ZBLK_RAW_BIT;
        let total = 8u64.saturating_add(tbl_bytes).saturating_add(last_end);
        if ent.a.saturating_add(total) > data_end {
            bail!("block entry payload out of bounds");
        }
        return Ok(total);
    }
    bail!("unsupported compression flags 0x{:02x}", ent.flags)
}

impl RawEnt {
    fn offset_plus(&self, len: u64) -> u64 {
        self.a.saturating_add(len)
    }
}

fn copy_range(src: &File, mut src_off: u64, mut remaining: u64, dst: &mut BufWriter<File>) -> Result<()> {
    let mut buf = vec![0u8; 1 << 20];
    while remaining > 0 {
        let take = remaining.min(buf.len() as u64) as usize;
        src.read_exact_at(&mut buf[..take], src_off)?;
        dst.write_all(&buf[..take])?;
        src_off += take as u64;
        remaining -= take as u64;
    }
    Ok(())
}

pub fn cmd_romfs_subset(src_path: &Path, drop_list_path: &Path, dst_path: &Path) -> Result<()> {
    let drop_text = fs::read_to_string(drop_list_path)
        .with_context(|| format!("read drop list {}", drop_list_path.display()))?;
    let drop_set: HashSet<String> = drop_text
        .lines()
        .map(|l| l.trim_end_matches('\r').trim_start_matches('/').to_string())
        .filter(|l| !l.is_empty())
        .collect();

    let src = File::open(src_path).with_context(|| format!("open {}", src_path.display()))?;
    let orig_file_len = src.metadata()?.len();
    if orig_file_len < HEAD_SIZE as u64 {
        bail!("invalid RomFS image header: {}", src_path.display());
    }
    let mut h1 = [0u8; HEAD_SIZE];
    src.read_exact_at(&mut h1, 0)?;
    let magic = &h1[0..8];
    let idx_off = u64::from_le_bytes(h1[8..16].try_into().unwrap());
    let idx_size = u64::from_le_bytes(h1[16..24].try_into().unwrap());
    let count = u64::from_le_bytes(h1[24..32].try_into().unwrap());

    let (version, hdr_sz, dict_off, dict_size) = if magic == MAGIC1 {
        (1u8, HEAD_SIZE as u64, 0u64, 0u64)
    } else if magic == MAGIC2 {
        if orig_file_len < HEAD2_SIZE as u64 {
            bail!("invalid DMROMFS2 header: {}", src_path.display());
        }
        let mut h2 = [0u8; 16];
        src.read_exact_at(&mut h2, HEAD_SIZE as u64)?;
        let doff = u64::from_le_bytes(h2[0..8].try_into().unwrap());
        let dsz = u64::from_le_bytes(h2[8..16].try_into().unwrap());
        (2u8, HEAD2_SIZE as u64, doff, dsz)
    } else {
        bail!("invalid RomFS magic in {}", src_path.display());
    };

    if count == 0
        || count > 0xffff_ffff
        || idx_off < hdr_sz
        || idx_off > orig_file_len
        || idx_size != orig_file_len - idx_off
        || count > idx_size / ENT_SIZE as u64
    {
        bail!("invalid RomFS index bounds in {}", src_path.display());
    }
    if dict_size == 0 && dict_off != 0 {
        bail!("invalid RomFS dictionary offset with zero size in {}", src_path.display());
    }
    if dict_size > 0
        && (dict_size > ZDICT_MAX as u64
            || dict_off < hdr_sz
            || dict_off > idx_off
            || dict_size > idx_off - dict_off)
    {
        bail!("invalid RomFS dictionary bounds in {}", src_path.display());
    }

    if idx_size > MAX_INDEX_BYTES {
        bail!("RomFS index size {idx_size} exceeds limit ({MAX_INDEX_BYTES}) in {}", src_path.display());
    }
    let mut idx_raw = Vec::new();
    idx_raw
        .try_reserve_exact(idx_size as usize)
        .with_context(|| format!("RomFS index allocation failed ({idx_size} B)"))?;
    idx_raw.resize(idx_size as usize, 0);
    src.read_exact_at(&mut idx_raw, idx_off)?;
    let pool_off = (count as usize) * ENT_SIZE;
    let pool = &idx_raw[pool_off..];

    let mut orig_ents = Vec::new();
    orig_ents
        .try_reserve_exact(count as usize)
        .with_context(|| format!("RomFS entries allocation failed ({count})"))?;
    for i in 0..(count as usize) {
        let base = i * ENT_SIZE;
        let a = u64::from_le_bytes(idx_raw[base..base + 8].try_into().unwrap());
        let b = u64::from_le_bytes(idx_raw[base + 8..base + 16].try_into().unwrap());
        let no = u32::from_le_bytes(idx_raw[base + 16..base + 20].try_into().unwrap()) as usize;
        let nl = u16::from_le_bytes(idx_raw[base + 20..base + 22].try_into().unwrap()) as usize;
        let kind = idx_raw[base + 22];
        let flags = idx_raw[base + 23];
        if no.checked_add(nl).map_or(true, |end| end > pool.len()) || kind > 1 {
            bail!("invalid RomFS entry {i}");
        }
        orig_ents.push(RawEnt {
            a,
            b,
            name: pool[no..no + nl].to_vec(),
            kind,
            flags,
        });
    }

    if orig_ents[0].kind != 0 {
        bail!("RomFS root entry is not a directory in {}", src_path.display());
    }

    // Rebuild breadth-first tree preserving every directory entry (even emptied ones with b == 0)
    // and dropping only matched file entries.
    let mut new_ents: Vec<RawEnt> = Vec::new();
    new_ents
        .try_reserve_exact(orig_ents.len())
        .with_context(|| format!("RomFS output entries allocation failed ({})", orig_ents.len()))?;
    let mut visited = vec![false; orig_ents.len()];
    visited[0] = true;
    let mut queue: VecDeque<(usize, usize, String)> = VecDeque::new();
    new_ents.push(RawEnt {
        a: 1,
        b: 0,
        name: orig_ents[0].name.clone(),
        kind: 0,
        flags: 0,
    });
    queue.push_back((0, 0, String::new()));

    let mut kept_files: u64 = 0;
    let mut dropped_files: u64 = 0;
    let mut need_dict = false;

    while let Some((orig_idx, new_idx, prefix)) = queue.pop_front() {
        let dir = &orig_ents[orig_idx];
        let first_child = new_ents.len() as u64;
        let mut child_count: u64 = 0;
        let start = usize::try_from(dir.a)
            .map_err(|_| anyhow::anyhow!("directory child start overflow at entry {orig_idx}"))?;
        let count_children = usize::try_from(dir.b)
            .map_err(|_| anyhow::anyhow!("directory child count overflow at entry {orig_idx}"))?;
        let end = start
            .checked_add(count_children)
            .ok_or_else(|| anyhow::anyhow!("directory child range overflow at entry {orig_idx}"))?;
        if end > orig_ents.len() {
            bail!("directory child range out of bounds at entry {orig_idx}");
        }
        for c in start..end {
            let child = &orig_ents[c];
            let part = String::from_utf8_lossy(&child.name);
            let full_path = if prefix.is_empty() {
                part.into_owned()
            } else {
                format!("{prefix}/{part}")
            };
            if child.kind == 1 {
                if drop_set.contains(&full_path) {
                    dropped_files += 1;
                    continue;
                }
                kept_files += 1;
                if (child.flags & IMG_ENT_COMP_MASK) == IMG_ENT_ZSTD_DICT {
                    need_dict = true;
                }
                new_ents.push(child.clone());
                child_count += 1;
            } else {
                if visited[c] {
                    bail!("RomFS directory cycle detected at entry {c}");
                }
                visited[c] = true;
                let child_new_idx = new_ents.len();
                new_ents.push(RawEnt {
                    a: 0,
                    b: 0,
                    name: child.name.clone(),
                    kind: 0,
                    flags: 0,
                });
                child_count += 1;
                queue.push_back((c, child_new_idx, full_path));
            }
        }
        // Invariant (romfs_image.h:1966 & romfs_image.py:444):
        // Even when child_count == 0, a MUST equal next_child (= first_child)!
        new_ents[new_idx].a = first_child;
        new_ents[new_idx].b = child_count;
    }

    if need_dict && dict_size == 0 {
        bail!("IMG_ENT_ZSTD_DICT entry present with empty dictionary in {}", src_path.display());
    }

    if let Some(parent) = dst_path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut part_os = OsString::from(dst_path.as_os_str());
    part_os.push(".part");
    let part_path = PathBuf::from(part_os);
    let mut guard = PartGuard::new(part_path.clone());
    let out_file = File::create(&part_path)
        .with_context(|| format!("create {}", part_path.display()))?;
    let mut out = BufWriter::with_capacity(1 << 20, out_file);
    out.write_all(&vec![0u8; hdr_sz as usize])?;
    let mut off = hdr_sz;

    let (new_dict_off, new_dict_size) = if version == 2 && need_dict && dict_size > 0 {
        let pad = (ALIGN as u64 - (off % ALIGN as u64)) % ALIGN as u64;
        if pad > 0 {
            out.write_all(&vec![0u8; pad as usize])?;
            off += pad;
        }
        let doff = off;
        copy_range(&src, dict_off, dict_size, &mut out)?;
        off += dict_size;
        (doff, dict_size)
    } else {
        (0u64, 0u64)
    };

    // Copy each kept file's stored payload verbatim, deduplicating shared (src_off, stored_len, comp) ranges
    let mut copied_map: HashMap<(u64, u64, u8), u64> = HashMap::new();
    for ent in &mut new_ents {
        if ent.kind != 1 {
            continue;
        }
        let stored_len = stored_payload_len(&src, ent, idx_off)?;
        let comp = ent.flags & IMG_ENT_COMP_MASK;
        let key = (ent.a, stored_len, comp);
        if let Some(&existing_off) = copied_map.get(&key) {
            ent.a = existing_off;
            continue;
        }
        if version == 2 {
            let pad = (ALIGN as u64 - (off % ALIGN as u64)) % ALIGN as u64;
            if pad > 0 {
                out.write_all(&vec![0u8; pad as usize])?;
                off += pad;
            }
        }
        let new_off = off;
        copy_range(&src, ent.a, stored_len, &mut out)?;
        off += stored_len;
        copied_map.insert(key, new_off);
        ent.a = new_off;
    }

    let new_idx_off = off;
    let mut new_idx = Vec::with_capacity(new_ents.len() * ENT_SIZE);
    let mut new_pool = Vec::new();
    for ent in &new_ents {
        if ent.name.len() > 0xffff || new_pool.len() > 0xffff_ffff {
            bail!("RomFS entry name or pool exceeds format limits");
        }
        new_idx.extend_from_slice(&ent.a.to_le_bytes());
        new_idx.extend_from_slice(&ent.b.to_le_bytes());
        new_idx.extend_from_slice(&(new_pool.len() as u32).to_le_bytes());
        new_idx.extend_from_slice(&(ent.name.len() as u16).to_le_bytes());
        new_idx.push(ent.kind);
        new_idx.push(ent.flags);
        new_pool.extend_from_slice(&ent.name);
    }
    new_idx.extend_from_slice(&new_pool);
    out.write_all(&new_idx)?;
    let new_file_len = new_idx_off + new_idx.len() as u64;

    let mut head = Vec::with_capacity(hdr_sz as usize);
    if version == 2 {
        head.extend_from_slice(MAGIC2);
        head.extend_from_slice(&new_idx_off.to_le_bytes());
        head.extend_from_slice(&(new_idx.len() as u64).to_le_bytes());
        head.extend_from_slice(&(new_ents.len() as u64).to_le_bytes());
        head.extend_from_slice(&new_dict_off.to_le_bytes());
        head.extend_from_slice(&new_dict_size.to_le_bytes());
    } else {
        head.extend_from_slice(MAGIC1);
        head.extend_from_slice(&new_idx_off.to_le_bytes());
        head.extend_from_slice(&(new_idx.len() as u64).to_le_bytes());
        head.extend_from_slice(&(new_ents.len() as u64).to_le_bytes());
    }
    out.flush()?;
    let mut f = out.into_inner()?;
    f.seek(SeekFrom::Start(0))?;
    f.write_all(&head)?;
    f.flush()?;
    drop(f);

    fs::rename(&part_path, dst_path)
        .with_context(|| format!("rename {} -> {}", part_path.display(), dst_path.display()))?;
    guard.disarm();

    let saved_bytes = orig_file_len.saturating_sub(new_file_len);
    println!(
        "{{\"kept_files\":{kept_files},\"dropped_files\":{dropped_files},\"saved_bytes\":{saved_bytes}}}"
    );
    Ok(())
}
