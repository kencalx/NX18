use anyhow::{anyhow, bail, Context, Result};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File};
use std::io::{BufWriter, Seek, SeekFrom, Write};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

const PG: u64 = 0x4000; // 16 KiB ARM64 page size
const COPY_BUF_LEN: usize = 4 << 20;

// Mach-O 64-bit constants
const MH_MAGIC_64: u32 = 0xFEED_FACF;
const CPU_TYPE_ARM64: u32 = 0x0100_000C;
const CPU_SUBTYPE_ARM64_ALL: u32 = 0x0000_0000;
const MH_DYLIB: u32 = 6;
const MH_NOUNDEFS: u32 = 0x0000_0001;
const MH_DYLDLINK: u32 = 0x0000_0004;
const MH_TWOLEVEL: u32 = 0x0000_0080;

const LC_SYMTAB: u32 = 0x02;
const LC_DYSYMTAB: u32 = 0x0B;
const LC_LOAD_DYLIB: u32 = 0x0C;
const LC_ID_DYLIB: u32 = 0x0D;
const LC_SEGMENT_64: u32 = 0x19;
const LC_UUID: u32 = 0x1B;
const LC_BUILD_VERSION: u32 = 0x32;

const PLATFORM_IOS: u32 = 2;

const VM_PROT_READ: u32 = 1;
const VM_PROT_WRITE: u32 = 2;
const VM_PROT_EXECUTE: u32 = 4;

fn default_min_ios() -> String {
    "27.2".to_string()
}

#[derive(Debug, Deserialize)]
pub struct CartridgeSpec {
    pub patched_dir: String,
    pub modules: Vec<String>,
    #[serde(default)]
    pub tag: String,
    #[serde(default)]
    pub jit_path: Option<String>,
    pub install_name: String,
    pub out_dylib_path: String,
    #[serde(default = "default_min_ios")]
    pub min_ios: String,
}

#[inline]
fn r16(x: u64) -> u64 {
    (x + PG - 1) & !(PG - 1)
}

#[inline]
fn align8(x: u64) -> u64 {
    (x + 7) & !7
}

fn parse_hex_u64(s: &str) -> Result<u64> {
    let tok = s.split_whitespace().next().unwrap_or("");
    let stripped = tok
        .strip_prefix("0x")
        .or_else(|| tok.strip_prefix("0X"))
        .unwrap_or(tok);
    u64::from_str_radix(stripped, 16).with_context(|| format!("invalid hex u64 '{s}'"))
}

fn parse_hex_i64(s: &str) -> Result<i64> {
    let tok = s.split_whitespace().next().unwrap_or("");
    let (neg, rest) = if let Some(r) = tok.strip_prefix('-') {
        (true, r)
    } else if let Some(r) = tok.strip_prefix('+') {
        (false, r)
    } else {
        (false, tok)
    };
    let stripped = rest
        .strip_prefix("0x")
        .or_else(|| rest.strip_prefix("0X"))
        .unwrap_or(rest);
    let mag = u64::from_str_radix(stripped, 16).with_context(|| format!("invalid hex i64 '{s}'"))?;
    if neg {
        if mag == (i64::MAX as u64) + 1 {
            Ok(i64::MIN)
        } else if mag <= i64::MAX as u64 {
            Ok(-(mag as i64))
        } else {
            bail!("signed hex overflow '{s}'")
        }
    } else if mag <= i64::MAX as u64 {
        Ok(mag as i64)
    } else {
        bail!("signed hex overflow '{s}'")
    }
}

fn parse_int_auto_i64(s: &str) -> Result<i64> {
    let tok = s.trim();
    let (neg, rest) = if let Some(r) = tok.strip_prefix('-') {
        (true, r)
    } else if let Some(r) = tok.strip_prefix('+') {
        (false, r)
    } else {
        (false, tok)
    };
    let mag = if let Some(h) = rest.strip_prefix("0x").or_else(|| rest.strip_prefix("0X")) {
        u64::from_str_radix(h, 16)
    } else if let Some(o) = rest.strip_prefix("0o").or_else(|| rest.strip_prefix("0O")) {
        u64::from_str_radix(o, 8)
    } else if let Some(b) = rest.strip_prefix("0b").or_else(|| rest.strip_prefix("0B")) {
        u64::from_str_radix(b, 2)
    } else {
        rest.parse::<u64>()
    }
    .with_context(|| format!("invalid integer '{s}'"))?;
    if neg {
        if mag == (i64::MAX as u64) + 1 {
            Ok(i64::MIN)
        } else if mag <= i64::MAX as u64 {
            Ok(-(mag as i64))
        } else {
            bail!("i64 overflow '{s}'")
        }
    } else if mag <= i64::MAX as u64 {
        Ok(mag as i64)
    } else {
        bail!("i64 overflow '{s}'")
    }
}

fn parse_hex_bytes(s: &str) -> Result<Vec<u8>> {
    let s = s.trim();
    if s.len() % 2 != 0 {
        bail!("odd hex string length: {}", s.len());
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let b = s.as_bytes();
    for i in (0..b.len()).step_by(2) {
        let hi = (b[i] as char)
            .to_digit(16)
            .ok_or_else(|| anyhow!("invalid hex char '{}'", b[i] as char))?;
        let lo = (b[i + 1] as char)
            .to_digit(16)
            .ok_or_else(|| anyhow!("invalid hex char '{}'", b[i + 1] as char))?;
        out.push(((hi << 4) | lo) as u8);
    }
    Ok(out)
}

fn parse_ios_version(s: &str) -> Result<u32> {
    let parts: Vec<&str> = s.trim().split('.').collect();
    if parts.is_empty() || parts.len() > 3 {
        bail!("invalid iOS version '{s}'");
    }
    let maj: u32 = parts[0]
        .parse()
        .with_context(|| format!("invalid major version in '{s}'"))?;
    let min: u32 = if parts.len() >= 2 {
        parts[1]
            .parse()
            .with_context(|| format!("invalid minor version in '{s}'"))?
    } else {
        0
    };
    let pat: u32 = if parts.len() >= 3 {
        parts[2]
            .parse()
            .with_context(|| format!("invalid patch version in '{s}'"))?
    } else {
        0
    };
    if maj > 0xFFFF || min > 0xFF || pat > 0xFF {
        bail!("iOS version out of range '{s}'");
    }
    Ok((maj << 16) | (min << 8) | pat)
}

struct ModulePieces {
    bin_path: PathBuf,
    file_size: u64,
    parts: Vec<(u64, u64)>, // (x0, W, x1[, x2])
}

/// Exact match of `gen_embed.py` `pieces(n)` layout and assertions.
fn read_module_pieces(patched_dir: &Path, name: &str) -> Result<ModulePieces> {
    let fixups_path = patched_dir.join(format!("{name}.fixups.tsv"));
    let fixups_text = fs::read_to_string(&fixups_path)
        .with_context(|| format!("read {}", fixups_path.display()))?;
    let mut hdr: HashMap<String, String> = HashMap::new();
    for line in fixups_text.lines() {
        if let Some(rest) = line.strip_prefix("# ") {
            let trimmed = rest.trim_start();
            if let Some(pos) = trimmed.find(char::is_whitespace) {
                let k = &trimmed[..pos];
                let v = trimmed[pos..].trim_start();
                hdr.insert(k.to_string(), v.to_string());
            }
        }
    }
    let get = |k: &str| -> Result<&str> {
        hdr.get(k)
            .map(String::as_str)
            .ok_or_else(|| anyhow!("{}: missing header key {k}", fixups_path.display()))
    };
    let te = parse_hex_u64(get("TEXT_END")?)?;
    let po = parse_hex_i64(get("PATCH_OFF")?)?;
    let ko = parse_hex_u64(get("KEY_PAGE_OFF")?)?;
    let ks = parse_hex_u64(get("KEY_PAGE_SIZE")?)?;

    let bin_path = patched_dir.join(format!("{name}.patched.bin"));
    let sz = fs::metadata(&bin_path)
        .with_context(|| format!("stat {}", bin_path.display()))?
        .len();
    let a = r16(te);
    let end = r16(sz);

    let parts = if po < 0 {
        let fl = parse_hex_u64(get("FILE_IMAGE_LEN")?)?;
        let bl = match hdr.get("BACK_LEN") {
            Some(v) => parse_hex_u64(v)?,
            None => 0,
        };
        if !(fl % PG == 0
            && a <= fl
            && ko % PG == 0
            && ks == PG
            && ko >= fl
            && bl % PG == 0
            && (bl == 0 || sz % PG == 0)
            && end >= bl
            && fl <= end - bl)
        {
            bail!(
                "{name}: invalid FAR layout (TEXT_END={te:#x}, FILE_IMAGE_LEN={fl:#x}, KEY_PAGE_OFF={ko:#x}, KEY_PAGE_SIZE={ks:#x}, BACK_LEN={bl:#x}, sz={sz:#x})"
            );
        }
        let mut p = vec![(0, a), (a, fl), (fl, end - bl)];
        if bl > 0 {
            p.push((end - bl, end));
        }
        p
    } else {
        let po_u = po as u64;
        if !(po_u % PG == 0 && a <= ko && ko + ks <= po_u && ko % PG == 0 && ks == PG && po_u <= end)
        {
            bail!(
                "{name}: invalid layout (TEXT_END={te:#x}, PATCH_OFF={po_u:#x}, KEY_PAGE_OFF={ko:#x}, KEY_PAGE_SIZE={ks:#x}, sz={sz:#x})"
            );
        }
        vec![(0, a), (a, po_u), (po_u, end)]
    };

    Ok(ModulePieces {
        bin_path,
        file_size: sz,
        parts,
    })
}

fn read_exact_or_zero_at(f: &File, file_size: u64, offset: u64, buf: &mut [u8]) -> Result<()> {
    buf.fill(0);
    if offset >= file_size {
        return Ok(());
    }
    let avail = (file_size - offset).min(buf.len() as u64) as usize;
    let mut done = 0usize;
    while done < avail {
        let n = f.read_at(&mut buf[done..avail], offset + done as u64)?;
        if n == 0 {
            break;
        }
        done += n;
    }
    Ok(())
}

/// Exact match of `gen_embed.py` `variants(n)` builder.
/// Returns `Ok(Some((v_blob_padded_16k, vt_table_bytes)))` when `<name>.variants` has entries.
fn build_variants(patched_dir: &Path, name: &str, bin_path: &Path, file_size: u64) -> Result<Option<(Vec<u8>, Vec<u8>)>> {
    let vpath = patched_dir.join(format!("{name}.variants"));
    if !vpath.exists() {
        return Ok(None);
    }
    let text = fs::read_to_string(&vpath)
        .with_context(|| format!("read {}", vpath.display()))?;

    struct VarRow {
        bit: u32,
        kind: char,
        fo: u64,
        io: i64,
        data: Vec<u8>,
    }

    let mut rows = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let cols: Vec<&str> = line.trim_end_matches('\r').split('\t').collect();
        if cols.len() != 5 {
            bail!("{}: expected 5 tab-separated fields, got {}", vpath.display(), cols.len());
        }
        let bit = match cols[0] {
            "fps" => 1u32,
            "ultrawide" => 2u32,
            other => bail!("{}: unknown variant role '{other}'", vpath.display()),
        };
        let kind = cols[1]
            .chars()
            .next()
            .filter(|_| cols[1].len() == 1)
            .ok_or_else(|| anyhow!("{}: invalid variant kind '{}'", vpath.display(), cols[1]))?;
        let fo = parse_hex_u64(cols[2])?;
        let io = parse_int_auto_i64(cols[3])?;
        let data = parse_hex_bytes(cols[4])?;
        rows.push(VarRow { bit, kind, fo, io, data });
    }

    let mut pages: BTreeMap<u64, BTreeSet<u32>> = BTreeMap::new();
    for r in &rows {
        if r.kind != 'c' {
            continue;
        }
        let start = r.fo & !(PG - 1);
        let end = r.fo + r.data.len() as u64;
        let mut q = start;
        while q < end {
            pages.entry(q).or_default().insert(r.bit);
            q += PG;
        }
    }

    let base_file = File::open(bin_path)
        .with_context(|| format!("open {}", bin_path.display()))?;
    let mut blob: Vec<u8> = Vec::new();
    let mut tab: Vec<(u32, u32, u32, i64, u64, u64)> = Vec::new();

    for (&q, role_set) in &pages {
        let mut touch = 0u32;
        for &b in role_set {
            touch |= b;
        }
        let mut base_page = vec![0u8; PG as usize];
        read_exact_or_zero_at(&base_file, file_size, q, &mut base_page)?;

        let io0 = rows
            .iter()
            .find(|r| r.kind == 'c' && r.fo < q + PG && r.fo + r.data.len() as u64 > q)
            .map(|r| r.io - (r.fo as i64 - q as i64))
            .ok_or_else(|| anyhow!("{name}: no code variant row covers page {q:#x}"))?;

        for combo in 1u32..4u32 {
            if (combo & !touch) != 0 {
                continue;
            }
            let mut page = base_page.clone();
            for r in &rows {
                if r.kind == 'c'
                    && (r.bit & combo) != 0
                    && r.fo < q + PG
                    && r.fo + r.data.len() as u64 > q
                {
                    let lo = r.fo.max(q);
                    let hi = (r.fo + r.data.len() as u64).min(q + PG);
                    let dst_lo = (lo - q) as usize;
                    let dst_hi = (hi - q) as usize;
                    let src_lo = (lo - r.fo) as usize;
                    let src_hi = (hi - r.fo) as usize;
                    page[dst_lo..dst_hi].copy_from_slice(&r.data[src_lo..src_hi]);
                }
            }
            tab.push((0, combo, touch, io0, PG, blob.len() as u64));
            blob.extend_from_slice(&page);
        }
    }

    for r in &rows {
        if r.kind == 'w' {
            tab.push((1, r.bit, 0, r.io, r.data.len() as u64, blob.len() as u64));
            blob.extend_from_slice(&r.data);
        }
    }

    if tab.is_empty() {
        return Ok(None);
    }

    let padded_len = r16(blob.len() as u64) as usize;
    blob.resize(padded_len, 0);

    let mut vt = Vec::with_capacity(tab.len() * 40);
    for (kind, roles, touch, io, ln, at) in tab {
        vt.extend_from_slice(&kind.to_le_bytes());
        vt.extend_from_slice(&roles.to_le_bytes());
        vt.extend_from_slice(&touch.to_le_bytes());
        vt.extend_from_slice(&0u32.to_le_bytes());
        vt.extend_from_slice(&(io as u64).to_le_bytes());
        vt.extend_from_slice(&ln.to_le_bytes());
        vt.extend_from_slice(&at.to_le_bytes());
    }

    Ok(Some((blob, vt)))
}

#[derive(Clone)]
struct FilePiece {
    path: PathBuf,
    file_size: u64,
    lo: u64,
    hi: u64,
}

enum SectionPayload {
    FilePieces(Vec<FilePiece>),
    Memory(Vec<u8>),
}

impl SectionPayload {
    fn len(&self) -> u64 {
        match self {
            SectionPayload::FilePieces(v) => v.iter().map(|p| p.hi - p.lo).sum(),
            SectionPayload::Memory(b) => b.len() as u64,
        }
    }
}

struct PlannedSection {
    segname: String,
    sectname: String,
    align_pow2: u32,
    payload: SectionPayload,
    addr: u64,
    offset: u64,
    size: u64,
}

struct PlannedSegment {
    segname: String,
    maxprot: u32,
    initprot: u32,
    sections: Vec<PlannedSection>,
    vmaddr: u64,
    vmsize: u64,
    fileoff: u64,
    filesize: u64,
}

fn check_name16(label: &str, name: &str) -> Result<()> {
    if name.len() > 16 {
        bail!("{label} '{name}' exceeds Mach-O 16-byte limit ({} bytes)", name.len());
    }
    Ok(())
}

fn fixed16(s: &str) -> [u8; 16] {
    let mut out = [0u8; 16];
    let b = s.as_bytes();
    let n = b.len().min(16);
    out[..n].copy_from_slice(&b[..n]);
    out
}

fn push_segment_cmd(buf: &mut Vec<u8>, seg: &PlannedSegment) {
    let cmdsize = (72 + seg.sections.len() * 80) as u32;
    buf.extend_from_slice(&LC_SEGMENT_64.to_le_bytes());
    buf.extend_from_slice(&cmdsize.to_le_bytes());
    buf.extend_from_slice(&fixed16(&seg.segname));
    buf.extend_from_slice(&seg.vmaddr.to_le_bytes());
    buf.extend_from_slice(&seg.vmsize.to_le_bytes());
    buf.extend_from_slice(&seg.fileoff.to_le_bytes());
    buf.extend_from_slice(&seg.filesize.to_le_bytes());
    buf.extend_from_slice(&seg.maxprot.to_le_bytes());
    buf.extend_from_slice(&seg.initprot.to_le_bytes());
    buf.extend_from_slice(&(seg.sections.len() as u32).to_le_bytes());
    buf.extend_from_slice(&0u32.to_le_bytes()); // flags

    for sect in &seg.sections {
        buf.extend_from_slice(&fixed16(&sect.sectname));
        buf.extend_from_slice(&fixed16(&sect.segname));
        buf.extend_from_slice(&sect.addr.to_le_bytes());
        buf.extend_from_slice(&sect.size.to_le_bytes());
        buf.extend_from_slice(&(sect.offset as u32).to_le_bytes());
        buf.extend_from_slice(&sect.align_pow2.to_le_bytes());
        buf.extend_from_slice(&0u32.to_le_bytes()); // reloff
        buf.extend_from_slice(&0u32.to_le_bytes()); // nreloc
        buf.extend_from_slice(&0u32.to_le_bytes()); // flags (S_REGULAR)
        buf.extend_from_slice(&0u32.to_le_bytes()); // reserved1
        buf.extend_from_slice(&0u32.to_le_bytes()); // reserved2
        buf.extend_from_slice(&0u32.to_le_bytes()); // reserved3
    }
}

fn push_dylib_cmd(buf: &mut Vec<u8>, cmd: u32, name: &str, timestamp: u32, cur_ver: u32, compat_ver: u32) {
    let raw_len = 24 + name.len() + 1;
    let cmdsize = align8(raw_len as u64) as usize;
    buf.extend_from_slice(&cmd.to_le_bytes());
    buf.extend_from_slice(&(cmdsize as u32).to_le_bytes());
    buf.extend_from_slice(&24u32.to_le_bytes()); // name.offset
    buf.extend_from_slice(&timestamp.to_le_bytes());
    buf.extend_from_slice(&cur_ver.to_le_bytes());
    buf.extend_from_slice(&compat_ver.to_le_bytes());
    buf.extend_from_slice(name.as_bytes());
    buf.push(0);
    while buf.len() % 8 != 0 {
        buf.push(0);
    }
}

fn write_zeros<W: Write>(w: &mut W, hasher: &mut Sha256, mut count: u64) -> Result<()> {
    let zero = [0u8; 65536];
    while count > 0 {
        let n = count.min(zero.len() as u64) as usize;
        w.write_all(&zero[..n])?;
        hasher.update(&zero[..n]);
        count -= n as u64;
    }
    Ok(())
}

fn stream_file_piece<W: Write>(
    w: &mut W,
    hasher: &mut Sha256,
    piece: &FilePiece,
    buf: &mut [u8],
) -> Result<()> {
    let total = piece.hi - piece.lo;
    if total == 0 {
        return Ok(());
    }
    let fill = piece.hi.min(piece.file_size).saturating_sub(piece.lo);
    if fill > 0 {
        let f = File::open(&piece.path)
            .with_context(|| format!("open {}", piece.path.display()))?;
        let mut done = 0u64;
        while done < fill {
            let want = (fill - done).min(buf.len() as u64) as usize;
            let n = f.read_at(&mut buf[..want], piece.lo + done)?;
            if n == 0 {
                bail!("unexpected EOF reading {}", piece.path.display());
            }
            w.write_all(&buf[..n])?;
            hasher.update(&buf[..n]);
            done += n as u64;
        }
    }
    if total > fill {
        write_zeros(w, hasher, total - fill)?;
    }
    Ok(())
}

pub fn emit_cartridge_dylib(spec: &CartridgeSpec) -> Result<()> {
    let patched_dir = Path::new(&spec.patched_dir);
    if !patched_dir.is_dir() {
        bail!("patched_dir does not exist: {}", patched_dir.display());
    }
    if spec.install_name.is_empty() {
        bail!("install_name must not be empty");
    }
    let minos = parse_ios_version(&spec.min_ios)?;
    let sdk = minos.max((27 << 16) | (3 << 8));

    let tag = &spec.tag;

    let mut text_sections: Vec<PlannedSection> = Vec::new();
    let mut w_segments: Vec<PlannedSegment> = Vec::new();
    let mut data_sections: Vec<PlannedSection> = Vec::new();

    // 1. Main / SDK / subsdk modules
    let mut mod_pieces: Vec<(String, ModulePieces)> = Vec::with_capacity(spec.modules.len());
    for name in &spec.modules {
        let mp = read_module_pieces(patched_dir, name)?;
        let sx0 = format!("__dm{tag}{name}x0");
        let sw = format!("__DM{tag}{name}W");
        let sx1 = format!("__dm{tag}{name}x1");
        let sx2 = format!("__dm{tag}{name}x2");
        check_name16("section", &sx0)?;
        check_name16("segment", &sw)?;
        check_name16("section", &sx1)?;

        // x0 -> __TEXT
        text_sections.push(PlannedSection {
            segname: "__TEXT".to_string(),
            sectname: sx0,
            align_pow2: 14,
            payload: SectionPayload::FilePieces(vec![FilePiece {
                path: mp.bin_path.clone(),
                file_size: mp.file_size,
                lo: mp.parts[0].0,
                hi: mp.parts[0].1,
            }]),
            addr: 0,
            offset: 0,
            size: mp.parts[0].1 - mp.parts[0].0,
        });

        // W -> __DM<tag><name>W,__img
        let w_len = mp.parts[1].1 - mp.parts[1].0;
        w_segments.push(PlannedSegment {
            segname: sw.clone(),
            maxprot: VM_PROT_READ | VM_PROT_WRITE,
            initprot: VM_PROT_READ | VM_PROT_WRITE,
            sections: vec![PlannedSection {
                segname: sw,
                sectname: "__img".to_string(),
                align_pow2: 14,
                payload: SectionPayload::FilePieces(vec![FilePiece {
                    path: mp.bin_path.clone(),
                    file_size: mp.file_size,
                    lo: mp.parts[1].0,
                    hi: mp.parts[1].1,
                }]),
                addr: 0,
                offset: 0,
                size: w_len,
            }],
            vmaddr: 0,
            vmsize: 0,
            fileoff: 0,
            filesize: 0,
        });

        // x1 -> __TEXT
        text_sections.push(PlannedSection {
            segname: "__TEXT".to_string(),
            sectname: sx1,
            align_pow2: 14,
            payload: SectionPayload::FilePieces(vec![FilePiece {
                path: mp.bin_path.clone(),
                file_size: mp.file_size,
                lo: mp.parts[2].0,
                hi: mp.parts[2].1,
            }]),
            addr: 0,
            offset: 0,
            size: mp.parts[2].1 - mp.parts[2].0,
        });

        // optional x2 (back patch area) -> __TEXT
        if mp.parts.len() == 4 {
            check_name16("section", &sx2)?;
            text_sections.push(PlannedSection {
                segname: "__TEXT".to_string(),
                sectname: sx2,
                align_pow2: 14,
                payload: SectionPayload::FilePieces(vec![FilePiece {
                    path: mp.bin_path.clone(),
                    file_size: mp.file_size,
                    lo: mp.parts[3].0,
                    hi: mp.parts[3].1,
                }]),
                addr: 0,
                offset: 0,
                size: mp.parts[3].1 - mp.parts[3].0,
            });
        }

        mod_pieces.push((name.clone(), mp));
    }

    // 2. Switchable mod variants (<name>.variants)
    for (name, mp) in &mod_pieces {
        let sv = format!("__dm{tag}{name}v");
        let svt = format!("__dm{tag}{name}vt");
        check_name16("section", &svt)?;
        if let Some((v_blob, vt_bytes)) = build_variants(patched_dir, name, &mp.bin_path, mp.file_size)? {
            check_name16("section", &sv)?;
            let v_len = v_blob.len() as u64;
            let vt_len = vt_bytes.len() as u64;
            text_sections.push(PlannedSection {
                segname: "__TEXT".to_string(),
                sectname: sv,
                align_pow2: 14,
                payload: SectionPayload::Memory(v_blob),
                addr: 0,
                offset: 0,
                size: v_len,
            });
            data_sections.push(PlannedSection {
                segname: "__DATA".to_string(),
                sectname: svt,
                align_pow2: 3,
                payload: SectionPayload::Memory(vt_bytes),
                addr: 0,
                offset: 0,
                size: vt_len,
            });
        }
    }

    // 3. Packed NROs (nro.tsv)
    let nro_tsv = patched_dir.join("nro.tsv");
    if nro_tsv.exists() {
        let text = fs::read_to_string(&nro_tsv)
            .with_context(|| format!("read {}", nro_tsv.display()))?;
        let nros: Vec<String> = text
            .lines()
            .filter(|ln| {
                !ln.trim().is_empty() && !ln.starts_with('#') && !ln.starts_with("refused\t")
            })
            .filter_map(|ln| ln.split('\t').next().map(str::to_string))
            .collect();

        if !nros.is_empty() {
            let s_x0 = format!("__dm{tag}_nro_x0");
            let s_w = format!("__DM{tag}_NRO_W");
            let s_x1 = format!("__dm{tag}_nro_x1");
            let s_tab = format!("__dm{tag}_nro_tab");
            check_name16("section", &s_x0)?;
            check_name16("segment", &s_w)?;
            check_name16("section", &s_x1)?;
            check_name16("section", &s_tab)?;

            let mut x0_pieces = Vec::with_capacity(nros.len());
            let mut w_pieces = Vec::with_capacity(nros.len());
            let mut x1_pieces = Vec::with_capacity(nros.len());
            let mut at = [0u64; 3];
            let mut nro_tab = Vec::with_capacity(nros.len() * 80);

            for n in &nros {
                if n.len() >= 32 {
                    bail!("NRO name '{n}' must be shorter than 32 bytes");
                }
                let mp = read_module_pieces(patched_dir, n)?;
                if mp.parts.len() != 3 {
                    bail!("NRO {n} has a back patch area, which the packed NRO sections do not hold");
                }
                let mut name_buf = [0u8; 32];
                name_buf[..n.len()].copy_from_slice(n.as_bytes());
                nro_tab.extend_from_slice(&name_buf);

                for (i, &(lo, hi)) in mp.parts.iter().enumerate() {
                    let len = hi - lo;
                    nro_tab.extend_from_slice(&at[i].to_le_bytes());
                    nro_tab.extend_from_slice(&len.to_le_bytes());
                    at[i] += len;
                    let fp = FilePiece {
                        path: mp.bin_path.clone(),
                        file_size: mp.file_size,
                        lo,
                        hi,
                    };
                    match i {
                        0 => x0_pieces.push(fp),
                        1 => w_pieces.push(fp),
                        2 => x1_pieces.push(fp),
                        _ => unreachable!(),
                    }
                }
            }

            text_sections.push(PlannedSection {
                segname: "__TEXT".to_string(),
                sectname: s_x0,
                align_pow2: 14,
                payload: SectionPayload::FilePieces(x0_pieces),
                addr: 0,
                offset: 0,
                size: at[0],
            });
            w_segments.push(PlannedSegment {
                segname: s_w.clone(),
                maxprot: VM_PROT_READ | VM_PROT_WRITE,
                initprot: VM_PROT_READ | VM_PROT_WRITE,
                sections: vec![PlannedSection {
                    segname: s_w,
                    sectname: "__img".to_string(),
                    align_pow2: 14,
                    payload: SectionPayload::FilePieces(w_pieces),
                    addr: 0,
                    offset: 0,
                    size: at[1],
                }],
                vmaddr: 0,
                vmsize: 0,
                fileoff: 0,
                filesize: 0,
            });
            text_sections.push(PlannedSection {
                segname: "__TEXT".to_string(),
                sectname: s_x1,
                align_pow2: 14,
                payload: SectionPayload::FilePieces(x1_pieces),
                addr: 0,
                offset: 0,
                size: at[2],
            });
            let tab_len = nro_tab.len() as u64;
            data_sections.push(PlannedSection {
                segname: "__DATA".to_string(),
                sectname: s_tab,
                align_pow2: 3,
                payload: SectionPayload::Memory(nro_tab),
                addr: 0,
                offset: 0,
                size: tab_len,
            });
        }
    }

    // 4. Optional JIT image
    if let Some(jit_str) = spec.jit_path.as_deref().filter(|s| !s.is_empty()) {
        let jit_p = PathBuf::from(jit_str);
        let jsz = fs::metadata(&jit_p)
            .with_context(|| format!("stat jit_path {}", jit_p.display()))?
            .len();
        let jend = r16(jsz);
        let sj = format!("__dm{tag}_jit");
        check_name16("section", &sj)?;
        text_sections.push(PlannedSection {
            segname: "__TEXT".to_string(),
            sectname: sj,
            align_pow2: 14,
            payload: SectionPayload::FilePieces(vec![FilePiece {
                path: jit_p,
                file_size: jsz,
                lo: 0,
                hi: jend,
            }]),
            addr: 0,
            offset: 0,
            size: jend,
        });
    }

    // Assemble ordered segment list: __TEXT, __DM*W..., [__DATA], __LINKEDIT
    let mut segments: Vec<PlannedSegment> = Vec::new();
    segments.push(PlannedSegment {
        segname: "__TEXT".to_string(),
        maxprot: VM_PROT_READ | VM_PROT_EXECUTE,
        initprot: VM_PROT_READ | VM_PROT_EXECUTE,
        sections: text_sections,
        vmaddr: 0,
        vmsize: 0,
        fileoff: 0,
        filesize: 0,
    });
    segments.extend(w_segments);
    if !data_sections.is_empty() {
        segments.push(PlannedSegment {
            segname: "__DATA".to_string(),
            maxprot: VM_PROT_READ | VM_PROT_WRITE,
            initprot: VM_PROT_READ | VM_PROT_WRITE,
            sections: data_sections,
            vmaddr: 0,
            vmsize: 0,
            fileoff: 0,
            filesize: 0,
        });
    }
    segments.push(PlannedSegment {
        segname: "__LINKEDIT".to_string(),
        maxprot: VM_PROT_READ,
        initprot: VM_PROT_READ,
        sections: Vec::new(),
        vmaddr: 0,
        vmsize: 0,
        fileoff: 0,
        filesize: 0,
    });

    // Mach-O max total sections across all segments is 255
    let total_sections: usize = segments.iter().map(|s| s.sections.len()).sum();
    if total_sections > 255 {
        bail!("too many Mach-O sections ({total_sections} > 255)");
    }

    // Compute exact sizeofcmds first
    let id_dylib_size = align8((24 + spec.install_name.len() + 1) as u64);
    let libsystem = "/usr/lib/libSystem.B.dylib";
    let load_dylib_size = align8((24 + libsystem.len() + 1) as u64);
    let seg_cmds_size: u64 = segments
        .iter()
        .map(|s| 72 + (s.sections.len() as u64) * 80)
        .sum();
    // LC_ID_DYLIB + LC_LOAD_DYLIB + LC_UUID(24) + LC_BUILD_VERSION(24) + LC_SYMTAB(24) + LC_DYSYMTAB(80)
    let sizeofcmds = seg_cmds_size + id_dylib_size + load_dylib_size + 24 + 24 + 24 + 80;
    let ncmds = (segments.len() + 6) as u32;

    // Reserve at least 64 bytes of spare header padding for LC_CODE_SIGNATURE (16 bytes)
    let hdr_pages = r16(32 + sizeofcmds + 64);

    // Assign exact vmaddr / fileoff / size for every segment and section (16 KiB aligned)
    let mut cur_vm: u64 = 0;
    let mut cur_file: u64 = 0;
    let linkedit_idx = segments.len() - 1;

    for (idx, seg) in segments.iter_mut().enumerate() {
        if idx == 0 {
            // __TEXT starts at fileoff 0, vmaddr 0; sections start at hdr_pages
            seg.vmaddr = 0;
            seg.fileoff = 0;
            let mut pos = hdr_pages;
            for sect in &mut seg.sections {
                let align = 1u64 << sect.align_pow2;
                pos = (pos + align - 1) & !(align - 1);
                sect.addr = pos;
                sect.offset = pos;
                sect.size = sect.payload.len();
                pos += sect.size;
            }
            let text_end = r16(pos);
            seg.vmsize = text_end;
            seg.filesize = text_end;
            cur_vm = text_end;
            cur_file = text_end;
        } else if idx == linkedit_idx {
            seg.vmaddr = cur_vm;
            seg.fileoff = cur_file;
            // Minimal 16-byte linkedit (8-byte empty string table + padding), 16 KiB vmsize
            seg.filesize = 16;
            seg.vmsize = PG;
        } else {
            cur_vm = r16(cur_vm);
            cur_file = r16(cur_file);
            seg.vmaddr = cur_vm;
            seg.fileoff = cur_file;
            let mut pos = 0u64;
            for sect in &mut seg.sections {
                let align = 1u64 << sect.align_pow2;
                pos = (pos + align - 1) & !(align - 1);
                sect.addr = seg.vmaddr + pos;
                sect.offset = seg.fileoff + pos;
                sect.size = sect.payload.len();
                pos += sect.size;
            }
            let seg_len = r16(pos).max(PG);
            seg.vmsize = seg_len;
            seg.filesize = seg_len;
            cur_vm += seg_len;
            cur_file += seg_len;
        }
    }

    let linkedit_off = segments[linkedit_idx].fileoff;
    if linkedit_off > u32::MAX as u64 {
        bail!("cartridge dylib exceeds 4 GiB Mach-O 32-bit offset limits ({linkedit_off:#x})");
    }
    for seg in &segments {
        for sect in &seg.sections {
            if sect.offset > u32::MAX as u64 {
                bail!(
                    "section {},{} offset {:#x} exceeds u32::MAX",
                    sect.segname,
                    sect.sectname,
                    sect.offset
                );
            }
        }
    }

    // Build header + load commands buffer (with placeholder 16-byte UUID)
    let mut hdr_buf = Vec::with_capacity(32 + sizeofcmds as usize);
    hdr_buf.extend_from_slice(&MH_MAGIC_64.to_le_bytes());
    hdr_buf.extend_from_slice(&CPU_TYPE_ARM64.to_le_bytes());
    hdr_buf.extend_from_slice(&CPU_SUBTYPE_ARM64_ALL.to_le_bytes());
    hdr_buf.extend_from_slice(&MH_DYLIB.to_le_bytes());
    hdr_buf.extend_from_slice(&ncmds.to_le_bytes());
    hdr_buf.extend_from_slice(&(sizeofcmds as u32).to_le_bytes());
    hdr_buf.extend_from_slice(&(MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL).to_le_bytes());
    hdr_buf.extend_from_slice(&0u32.to_le_bytes()); // reserved

    for seg in &segments {
        push_segment_cmd(&mut hdr_buf, seg);
    }
    push_dylib_cmd(
        &mut hdr_buf,
        LC_ID_DYLIB,
        &spec.install_name,
        1,
        0x0001_0000,
        0x0001_0000,
    );
    push_dylib_cmd(
        &mut hdr_buf,
        LC_LOAD_DYLIB,
        libsystem,
        2,
        0x0001_0000,
        0x0001_0000,
    );

    // LC_UUID (remember exact offset of the 16-byte UUID payload to patch after streaming)
    hdr_buf.extend_from_slice(&LC_UUID.to_le_bytes());
    hdr_buf.extend_from_slice(&24u32.to_le_bytes());
    let uuid_file_offset = hdr_buf.len() as u64;
    hdr_buf.extend_from_slice(&[0u8; 16]);

    // LC_BUILD_VERSION
    hdr_buf.extend_from_slice(&LC_BUILD_VERSION.to_le_bytes());
    hdr_buf.extend_from_slice(&24u32.to_le_bytes());
    hdr_buf.extend_from_slice(&PLATFORM_IOS.to_le_bytes());
    hdr_buf.extend_from_slice(&minos.to_le_bytes());
    hdr_buf.extend_from_slice(&sdk.to_le_bytes());
    hdr_buf.extend_from_slice(&0u32.to_le_bytes()); // ntools

    // LC_SYMTAB (empty valid symtab pointing to 8-byte zero strtab in __LINKEDIT)
    hdr_buf.extend_from_slice(&LC_SYMTAB.to_le_bytes());
    hdr_buf.extend_from_slice(&24u32.to_le_bytes());
    hdr_buf.extend_from_slice(&(linkedit_off as u32).to_le_bytes()); // symoff
    hdr_buf.extend_from_slice(&0u32.to_le_bytes()); // nsyms
    hdr_buf.extend_from_slice(&(linkedit_off as u32).to_le_bytes()); // stroff
    hdr_buf.extend_from_slice(&8u32.to_le_bytes()); // strsize

    // LC_DYSYMTAB (empty valid dysymtab, 80 bytes)
    hdr_buf.extend_from_slice(&LC_DYSYMTAB.to_le_bytes());
    hdr_buf.extend_from_slice(&80u32.to_le_bytes());
    hdr_buf.extend_from_slice(&[0u8; 72]);

    debug_assert_eq!(hdr_buf.len(), 32 + sizeofcmds as usize);

    // Prepare output parent directory & partial file for atomic publish
    let out_path = Path::new(&spec.out_dylib_path);
    if let Some(parent) = out_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent)
            .with_context(|| format!("create_dir_all {}", parent.display()))?;
    }
    let part_path = PathBuf::from(format!("{}.partial", out_path.display()));
    let _ = fs::remove_file(&part_path);

    let write_res = (|| -> Result<()> {
        let f = File::create(&part_path)
            .with_context(|| format!("create {}", part_path.display()))?;
        let mut w = BufWriter::with_capacity(COPY_BUF_LEN, f);
        let mut uuid_hasher = Sha256::new();
        uuid_hasher.update(&hdr_buf);

        w.write_all(&hdr_buf)?;
        let mut written: u64 = hdr_buf.len() as u64;
        let mut copy_buf = vec![0u8; COPY_BUF_LEN];

        for (idx, seg) in segments.iter().enumerate() {
            if idx == linkedit_idx {
                if seg.fileoff > written {
                    write_zeros(&mut w, &mut uuid_hasher, seg.fileoff - written)?;
                    written = seg.fileoff;
                }
                let linkedit_bytes = [0u8; 16];
                w.write_all(&linkedit_bytes)?;
                uuid_hasher.update(&linkedit_bytes);
                written += 16;
                continue;
            }
            for sect in &seg.sections {
                if sect.offset < written {
                    bail!(
                        "internal layout error: section {},{} offset {:#x} < written {:#x}",
                        sect.segname,
                        sect.sectname,
                        sect.offset,
                        written
                    );
                }
                if sect.offset > written {
                    write_zeros(&mut w, &mut uuid_hasher, sect.offset - written)?;
                    written = sect.offset;
                }
                match &sect.payload {
                    SectionPayload::FilePieces(pieces) => {
                        for p in pieces {
                            stream_file_piece(&mut w, &mut uuid_hasher, p, &mut copy_buf)?;
                        }
                    }
                    SectionPayload::Memory(bytes) => {
                        w.write_all(bytes)?;
                        uuid_hasher.update(bytes);
                    }
                }
                written += sect.size;
            }
            let seg_end = seg.fileoff + seg.filesize;
            if seg_end > written {
                write_zeros(&mut w, &mut uuid_hasher, seg_end - written)?;
                written = seg_end;
            }
        }

        w.flush()?;
        let mut inner = w.into_inner()?;

        // Patch deterministic RFC 4122 UUID derived from SHA-256 of the entire dylib
        let digest = uuid_hasher.finalize();
        let mut uuid = [0u8; 16];
        uuid.copy_from_slice(&digest[..16]);
        uuid[6] = (uuid[6] & 0x0F) | 0x40;
        uuid[8] = (uuid[8] & 0x3F) | 0x80;
        inner.seek(SeekFrom::Start(uuid_file_offset))?;
        inner.write_all(&uuid)?;
        inner.flush()?;
        Ok(())
    })();

    if let Err(e) = write_res {
        let _ = fs::remove_file(&part_path);
        return Err(e);
    }

    fs::rename(&part_path, out_path)
        .with_context(|| format!("rename {} -> {}", part_path.display(), out_path.display()))?;
    Ok(())
}

pub fn cmd_cartridge_dylib(spec_path: &Path) -> Result<()> {
    let text = fs::read_to_string(spec_path)
        .with_context(|| format!("read spec {}", spec_path.display()))?;
    let spec: CartridgeSpec = serde_json::from_str(&text)
        .with_context(|| format!("parse spec {}", spec_path.display()))?;
    emit_cartridge_dylib(&spec)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn make_temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "nx18_cartridge_{label}_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn emits_valid_arm64_ios_dylib_preserving_16k_sections() {
        let dir = make_temp_dir("basic");
        let patched = dir.join("patched");
        fs::create_dir_all(&patched).unwrap();

        // Synthetic module "main":
        // TEXT_END = 0x3200 -> a = 0x4000
        // KEY_PAGE_OFF = 0x8000, KEY_PAGE_SIZE = 0x4000
        // PATCH_OFF = 0xC000
        // file size = 0xE123 -> end = 0x10000
        // x0 = [0, 0x4000), W = [0x4000, 0xC000), x1 = [0xC000, 0x10000)
        let mut main_bin = vec![0u8; 0xE123];
        for (i, b) in main_bin.iter_mut().enumerate() {
            *b = ((i * 31 + 7) & 0xFF) as u8;
        }
        fs::write(patched.join("main.patched.bin"), &main_bin).unwrap();
        fs::write(
            patched.join("main.fixups.tsv"),
            "# TEXT_END 3200\n# KEY_PAGE_OFF 8000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF c000\n# KEY_K18_IDX 1\n# KEY_KTLS_IDX 2\n# KEY_KTLR_IDX 3\n# KEY_KGATE_IDX 4\n",
        )
        .unwrap();

        // Also add a switchable variant on page 0x0 and a data run
        fs::write(
            patched.join("main.variants"),
            "fps\tc\t10\t0x10\tdeadbeef\nultrawide\tw\t4010\t0x4010\tcafebabe\n",
        )
        .unwrap();

        // Also add an NRO module
        let mut nro_bin = vec![0xA5u8; 0xC000];
        nro_bin[0..4].copy_from_slice(&[0x11, 0x22, 0x33, 0x44]);
        fs::write(patched.join("n0.patched.bin"), &nro_bin).unwrap();
        fs::write(
            patched.join("n0.fixups.tsv"),
            "# TEXT_END 2000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n",
        )
        .unwrap();
        fs::write(
            patched.join("nro.tsv"),
            "n0\t0000000000000000000000000000000000000000000000000000000000000000\t49152\n",
        )
        .unwrap();

        let out_dylib = dir.join("Game_0100TEST");
        let spec = CartridgeSpec {
            patched_dir: patched.to_string_lossy().into_owned(),
            modules: vec!["main".to_string()],
            tag: String::new(),
            jit_path: None,
            install_name: "@rpath/Game_0100TEST.framework/Game_0100TEST".to_string(),
            out_dylib_path: out_dylib.to_string_lossy().into_owned(),
            min_ios: "27.2".to_string(),
        };
        emit_cartridge_dylib(&spec).expect("emit_cartridge_dylib failed");

        // Verify with otool -hl on macOS
        let out = Command::new("otool")
            .args(["-hl", out_dylib.to_str().unwrap()])
            .output()
            .expect("otool failed to launch");
        assert!(
            out.status.success(),
            "otool -hl failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(stdout.contains("MH_MAGIC_64") || stdout.contains("0xfeedfacf"));
        assert!(stdout.contains("sectname __dmmainx0"));
        assert!(stdout.contains("segname __DMmainW"));
        assert!(stdout.contains("sectname __dmmainx1"));
        assert!(stdout.contains("sectname __dmmainv"));
        assert!(stdout.contains("sectname __dmmainvt"));
        assert!(stdout.contains("sectname __dm_nro_x0"));
        assert!(stdout.contains("segname __DM_NRO_W"));
        assert!(stdout.contains("sectname __dm_nro_tab"));
        assert!(stdout.contains("LC_BUILD_VERSION"));

        // Verify exact payload bytes and 16 KB alignment in emitted Mach-O
        let bytes = fs::read(&out_dylib).unwrap();
        // __dmmainx0 is the first section in __TEXT, at offset 0x4000
        assert_eq!(&bytes[0x4000..0x8000], &main_bin[0..0x4000]);
        // __dmmainx1 follows at 0x8000..0xC000 (tail zero-padded from 0xE123 to 0x10000)
        assert_eq!(&bytes[0x8000..0x8000 + 0x2123], &main_bin[0xC000..0xE123]);
        assert!(bytes[0x8000 + 0x2123..0xC000].iter().all(|&b| b == 0));

        // Verify __dmmainv at 0xC000..0x10000 has patched bytes 0xdeadbeef at +0x10
        assert_eq!(&bytes[0xC010..0xC014], &[0xDE, 0xAD, 0xBE, 0xEF]);

        let _ = fs::remove_dir_all(&dir);
    }
}
