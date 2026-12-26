use anyhow::{bail, Context, Result};
use std::collections::HashMap;
use std::fs::File;
use std::os::unix::fs::FileExt;
use std::path::Path;

pub const HEAD_SIZE: usize = 32; // <8sQQQ
pub const HEAD2_SIZE: usize = 48; // <8sQQQQQ
pub const ENT_SIZE: usize = 24; // <QQIHBB
pub const MAGIC1: &[u8; 8] = b"DMROMFS1";
pub const MAGIC2: &[u8; 8] = b"DMROMFS2";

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

#[derive(Clone, Debug)]
pub struct ImageEntry {
    pub name: String,
    pub offset: u64,
    pub size: u64,
    pub flags: u8,
    pub kind: u8,
}

#[allow(dead_code)]
pub struct RomfsImage {
    file: File,
    pub version: u8,
    pub dict_bytes: Vec<u8>,
    #[cfg(has_zstd)]
    ddict: Option<crate::ffi::ZstdDDict>,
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

        let (version, hdr_sz, dict_off, dict_size) = if magic == MAGIC1 {
            (1u8, HEAD_SIZE as u64, 0u64, 0u64)
        } else if magic == MAGIC2 {
            if file_len < HEAD2_SIZE as u64 {
                bail!("invalid DMROMFS2 header: {}", path.display());
            }
            let mut h2 = [0u8; 16];
            file.read_exact_at(&mut h2, HEAD_SIZE as u64)?;
            let doff = u64::from_le_bytes(h2[0..8].try_into().unwrap());
            let dsz = u64::from_le_bytes(h2[8..16].try_into().unwrap());
            (2u8, HEAD2_SIZE as u64, doff, dsz)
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

        let mut dict_bytes = vec![0u8; dict_size as usize];
        if dict_size > 0 {
            file.read_exact_at(&mut dict_bytes, dict_off)?;
        }
        #[cfg(has_zstd)]
        let ddict = if !dict_bytes.is_empty() {
            Some(crate::ffi::ZstdDDict::new(&dict_bytes)?)
        } else {
            None
        };

        let mut idx = vec![0u8; idx_size as usize];
        file.read_exact_at(&mut idx, idx_off)?;
        let pool_off = (count as usize) * ENT_SIZE;
        let pool = &idx[pool_off..];

        let mut entries = Vec::with_capacity(count as usize);
        let mut by_name = HashMap::with_capacity(count as usize);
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
            if kind == 1 && !name.is_empty() {
                by_name.insert(name.clone(), i);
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
            version,
            dict_bytes,
            #[cfg(has_zstd)]
            ddict,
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

    pub fn read_entry_by_name(&self, name: &str) -> Result<Vec<u8>> {
        let Some(&idx) = self.by_name.get(name) else {
            bail!("entry not found in image: {name}");
        };
        self.read_entry(&self.entries[idx])
    }

    #[allow(dead_code)]
    pub fn read_raw_stored(&self, ent: &ImageEntry) -> Result<Vec<u8>> {
        let comp = ent.flags & IMG_ENT_COMP_MASK;
        if comp == 0 {
            let mut buf = vec![0u8; ent.size as usize];
            if !buf.is_empty() {
                self.file.read_exact_at(&mut buf, ent.offset)?;
            }
            return Ok(buf);
        }
        if comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT {
            let mut len_buf = [0u8; 4];
            self.file.read_exact_at(&mut len_buf, ent.offset)?;
            let clen = u32::from_le_bytes(len_buf) as usize;
            let mut buf = vec![0u8; 4 + clen];
            buf[..4].copy_from_slice(&len_buf);
            if clen > 0 {
                self.file.read_exact_at(&mut buf[4..], ent.offset + 4)?;
            }
            return Ok(buf);
        }
        bail!("unsupported block-compressed entry {}", ent.name);
    }

    pub fn read_entry(&self, ent: &ImageEntry) -> Result<Vec<u8>> {
        let comp = ent.flags & IMG_ENT_COMP_MASK;
        if comp == 0 {
            let mut buf = vec![0u8; ent.size as usize];
            if !buf.is_empty() {
                self.file.read_exact_at(&mut buf, ent.offset)?;
            }
            return Ok(buf);
        }
        #[cfg(has_zstd)]
        if comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT {
            let mut len_buf = [0u8; 4];
            self.file.read_exact_at(&mut len_buf, ent.offset)?;
            let clen = u32::from_le_bytes(len_buf) as usize;
            let mut cbuf = vec![0u8; clen];
            if clen > 0 {
                self.file.read_exact_at(&mut cbuf, ent.offset + 4)?;
            }
            let mut dctx = crate::ffi::ZstdDCtx::new()?;
            let dict = if comp == IMG_ENT_ZSTD_DICT {
                self.ddict.as_ref()
            } else {
                None
            };
            return dctx.decompress_exact(&cbuf, ent.size as usize, dict);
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
}
