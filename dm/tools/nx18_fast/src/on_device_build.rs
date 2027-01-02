//! End-to-end on-device Switch archive -> Single-App iOS Cartridge builder.
//! Orchestrates `nx_archive`, `nso_rewrite`, `cartridge_macho`, `cms_sign`,
//! `shader_split_rs`, and `shader_job.zip` packaging.

use crate::cartridge_macho::{emit_cartridge_dylib, CartridgeSpec};
use crate::cms_sign::{apply_nxcspat2_to_framework, sign_macho_in_place, NxcsVerifySpec};
use crate::nro_collect_rs::{collect_and_rewrite_nros, CollectedNro};
use crate::nso_rewrite::{
    apply_computed_mem_used, load_nso_or_nro, read_npdm_sys_resource, rewrite_loaded_module,
    write_profile_and_launcher_with_sysres, BundledProfiles, RewriteResult,
};
use crate::nx_archive::{extract_archive_to_cartridge, extract_dlc_packages_to_aoc};
use crate::nx_format::{
    extract_nx_to_cartridge, is_nx_file, peek_nx_title_id, NxArchive, NxPlayableManifest,
    NxVersionSummary, NX_NO,
};
use anyhow::{anyhow, bail, Context, Result};
use crc32fast::Hasher as Crc32;
use flate2::read::GzDecoder;
use flate2::write::DeflateEncoder;
use flate2::Compression;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Component, Path, PathBuf};

fn count_shader_map_rows(map_path: &Path) -> usize {
    if !map_path.is_file() {
        return 0;
    }
    fs::read_to_string(map_path)
        .ok()
        .map(|txt| {
            txt.lines()
                .filter(|l| {
                    let t = l.trim();
                    !t.is_empty() && !t.starts_with('#') && !t.starts_with("package\t")
                })
                .count()
        })
        .unwrap_or(0)
}

pub fn current_dmsh_chain() -> &'static str {
    env!("NX18_DMSH_CHAIN")
}

fn default_storage_mode() -> String {
    "romfs_img".to_string()
}

#[derive(Debug, Clone, Deserialize)]
pub struct BuildCartridgeSpec {
    pub base_path: String,
    #[serde(default)]
    pub update_path: Option<String>,
    #[serde(default)]
    pub dlc_paths: Vec<String>,
    #[serde(default)]
    pub prod_keys_path: String,
    #[serde(default)]
    pub bundled_profiles_path: Option<String>,
    pub games_root_dir: String,
    #[serde(default = "default_storage_mode")]
    pub storage_mode: String,
    #[serde(default, alias = "direct_archive_path")]
    pub nx_archive_path: Option<String>,
    #[serde(default)]
    pub nx_title_id: Option<String>,
    #[serde(default)]
    pub nx_version: Option<u32>,
    #[serde(default)]
    pub p12_path: Option<String>,
    #[serde(default)]
    pub p12_password: String,
    #[serde(default)]
    pub host_team_id: Option<String>,
    #[serde(default)]
    pub prefer_python_canonical_prep: bool,
    pub out_result_json: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct SwitchNxVersionSpec {
    pub game_dir: String,
    pub nx_version: u32,
    #[serde(default)]
    pub bundled_profiles_path: Option<String>,
    #[serde(default)]
    pub p12_path: Option<String>,
    #[serde(default)]
    pub p12_password: String,
    #[serde(default)]
    pub host_team_id: Option<String>,
    #[serde(default)]
    pub prefer_python_canonical_prep: bool,
    pub out_result_json: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct FinalizeCartridgeSpec {
    pub canonical_prep_spec_json: String,
    pub out_result_json: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CanonicalFinalizeContext {
    title_id: String,
    game_name: String,
    version: String,
    is_switch2: bool,
    game_dir: String,
    dm_dir: String,
    patched_dir: String,
    fw_dir: String,
    fw_relpath: String,
    fw_bin: String,
    storage_mode_used: String,
    nx_archive_path: Option<String>,
    nx_archive_relpath: Option<String>,
    nx_active_version: Option<u32>,
    nx_available_versions: Vec<NxVersionSummary>,
    dlc_count: usize,
    prebaked_shaders_loaded: bool,
    prebaked_ios_shader_rel: Option<String>,
    prebaked_nxcs_rel: Option<String>,
    expected_lc_uuid: Option<String>,
    expected_signed_sha256: Option<String>,
    p12_path: Option<String>,
    p12_password: String,
    host_team_id: Option<String>,
    existing_last_played: serde_json::Value,
    prep_result_json: String,
    prep_work_dir: String,
    #[serde(default)]
    bundled_profiles_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BuildCartridgeResult {
    pub title_id: String,
    pub name: String,
    pub version: String,
    pub build_id: String,
    pub is_switch2: bool,
    pub game_dir: String,
    pub framework_binary: String,
    pub signed_mode: String,
    pub storage_mode_used: String,
    pub shader_count: usize,
    pub shader_job_zip: String,
    pub nx_archive_relpath: Option<String>,
    pub nx_active_version: Option<u32>,
    pub nx_available_versions: Vec<NxVersionSummary>,
    pub dlc_count: usize,
    #[serde(default)]
    pub prebaked_shaders_loaded: bool,
    #[serde(default)]
    pub needs_python_canonical_prep: bool,
    #[serde(default)]
    pub canonical_prep_spec_json: Option<String>,
}

pub fn cmd_build_cartridge(spec_json_path: &Path) -> Result<BuildCartridgeResult> {
    let text = fs::read_to_string(spec_json_path)
        .with_context(|| format!("read spec {}", spec_json_path.display()))?;
    let spec: BuildCartridgeSpec = serde_json::from_str(&text)
        .with_context(|| format!("parse spec {}", spec_json_path.display()))?;
    build_cartridge_from_archive(&spec, |_, _| {})
}

fn write_framework_plist(fw_dir: &Path, title_id: &str, version: &str) -> Result<()> {
    let fw_name = format!("Game_{title_id}");
    let plist = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
         <plist version=\"1.0\">\n\
         <dict>\n\
           <key>CFBundleExecutable</key><string>{fw_name}</string>\n\
           <key>CFBundleIdentifier</key><string>com.nx18.cartridge.{title_id}</string>\n\
           <key>CFBundleName</key><string>{fw_name}</string>\n\
           <key>CFBundlePackageType</key><string>FMWK</string>\n\
           <key>CFBundleShortVersionString</key><string>{version}</string>\n\
           <key>CFBundleVersion</key><string>1</string>\n\
           <key>MinimumOSVersion</key><string>27.2</string>\n\
         </dict>\n\
         </plist>\n"
    );
    fs::write(fw_dir.join("Info.plist"), plist)?;
    Ok(())
}

fn pso_manifest_has_prewarm_rows(path: &Path) -> bool {
    let Ok(f) = File::open(path) else {
        return false;
    };
    let reader = BufReader::new(f);
    for line in reader.lines().map_while(Result::ok) {
        if line.starts_with("R\t") || line.starts_with("C\t") || line.starts_with("M\t") {
            return true;
        }
    }
    false
}

fn resolve_bundled_pso_seed(tid: &str, bundled_profiles_path: Option<&str>) -> Option<PathBuf> {
    let file_name = format!("{tid}.tsv.gz");
    if let Some(bp) = bundled_profiles_path {
        let p = Path::new(bp);
        if let Some(res_root) = p.parent().and_then(Path::parent) {
            let cand = res_root.join("OfflineShaders").join("pso_seeds").join(&file_name);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    let repo_cand = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../beam/ios/Resources/OfflineShaders/pso_seeds")
        .join(&file_name);
    if repo_cand.is_file() {
        return Some(repo_cand);
    }
    None
}

fn stage_bundled_pso_seed(tid: &str, dm_dir: &Path, bundled_profiles_path: Option<&str>) -> bool {
    let dst = dm_dir.join("pso_manifest.tsv");
    if pso_manifest_has_prewarm_rows(&dst) {
        return false;
    }
    let Some(seed_gz) = resolve_bundled_pso_seed(tid, bundled_profiles_path) else {
        return false;
    };
    if fs::create_dir_all(dm_dir).is_err() {
        return false;
    }
    let Ok(src) = File::open(&seed_gz) else {
        return false;
    };
    let tmp = dm_dir.join(format!(".pso_manifest.tsv.tmp-{}", std::process::id()));
    let res = (|| -> Result<()> {
        let mut dec = GzDecoder::new(BufReader::new(src));
        let mut out = BufWriter::new(File::create(&tmp)?);
        std::io::copy(&mut dec, &mut out)?;
        out.flush()?;
        drop(out);
        fs::rename(&tmp, &dst)?;
        Ok(())
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    true
}

fn iso8601_utc_now() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as libc::time_t)
        .unwrap_or(0);
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::gmtime_r(&secs, &mut tm) };
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec
    )
}

fn synthesize_game_tsv(
    title_id: &str,
    name: &str,
    modules: &[String],
    is_switch2: bool,
) -> String {
    let clean_name = name.replace(['\t', '\n', '\r'], " ");
    let mem_reserve = if is_switch2 { "0x280000000" } else { "0x140000000" };
    let mem_alias = if is_switch2 { "0x140000000" } else { "0xB8000000" };
    let app_pool = if is_switch2 { "0x240000000" } else { "0xCD500000" };
    format!(
        "title_id\t{title_id}\n\
         program_id\t{title_id}\n\
         name\t{clean_name}\n\
         modules\t{}\n\
         romfs_marker\t.\n\
         mem_reserve\t{mem_reserve}\n\
         mem_alias\t{mem_alias}\n\
         mem_stack\t0x10000000\n\
         app_pool\t{app_pool}\n\
         sw2_mode\t{}\n",
        modules.join(" "),
        if is_switch2 { 1 } else { 0 }
    )
}

/// Stream a Zip64-capable ZIP archive from in-memory metadata entries + on-disk files.
/// Never buffers all shader packages in RAM simultaneously and never truncates >4 GiB / >65535 entries.
fn write_shader_job_zip(
    out_zip: &Path,
    mem_entries: &[(String, Vec<u8>)],
    file_entries: &[(String, PathBuf)],
) -> Result<()> {
    const L32: u64 = 0xFFFF_FFFF;
    const L16: usize = 0xFFFF;
    const IO_CHUNK: usize = 1 << 20;

    if let Some(p) = out_zip.parent() {
        fs::create_dir_all(p)?;
    }
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_zip = out_zip.parent().unwrap_or_else(|| Path::new(".")).join(format!(
        ".shader_job.zip.tmp.{}.{}",
        std::process::id(),
        nonce
    ));
    struct ZipGuard(PathBuf, bool);
    impl Drop for ZipGuard {
        fn drop(&mut self) {
            if self.1 {
                let _ = fs::remove_file(&self.0);
            }
        }
    }
    let mut guard = ZipGuard(tmp_zip.clone(), true);

    let f = File::create(&tmp_zip).with_context(|| format!("create {}", tmp_zip.display()))?;
    let mut w = BufWriter::with_capacity(IO_CHUNK, f);
    let mut cd: Vec<Vec<u8>> = Vec::with_capacity(mem_entries.len() + file_entries.len());
    let mut pos = 0u64;

    let build_lh = |arc_name: &str, method: u16, crc: u32, csize: u64, usize_len: u64, z64: bool| -> Vec<u8> {
        let nb = arc_name.as_bytes();
        let ver: u16 = if z64 {
            45
        } else if method == 8 {
            20
        } else {
            10
        };
        let fl: u16 = if arc_name.is_ascii() { 0 } else { 0x0800 };
        let ext_len: u16 = if z64 { 20 } else { 0 };
        let mut lh = Vec::with_capacity(30 + nb.len() + ext_len as usize);
        lh.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
        lh.extend_from_slice(&ver.to_le_bytes());
        lh.extend_from_slice(&fl.to_le_bytes());
        lh.extend_from_slice(&method.to_le_bytes());
        lh.extend_from_slice(&0u16.to_le_bytes()); // dos time
        lh.extend_from_slice(&0x0021u16.to_le_bytes()); // dos date 1980-01-01
        lh.extend_from_slice(&crc.to_le_bytes());
        lh.extend_from_slice(&((if z64 { L32 } else { csize }) as u32).to_le_bytes());
        lh.extend_from_slice(&((if z64 { L32 } else { usize_len }) as u32).to_le_bytes());
        lh.extend_from_slice(&(nb.len() as u16).to_le_bytes());
        lh.extend_from_slice(&ext_len.to_le_bytes());
        lh.extend_from_slice(nb);
        if z64 {
            lh.extend_from_slice(&1u16.to_le_bytes());
            lh.extend_from_slice(&16u16.to_le_bytes());
            lh.extend_from_slice(&usize_len.to_le_bytes());
            lh.extend_from_slice(&csize.to_le_bytes());
        }
        lh
    };

    let build_cr = |arc_name: &str, off: u64, method: u16, crc: u32, csize: u64, usize_len: u64| -> Vec<u8> {
        let nb = arc_name.as_bytes();
        let fl: u16 = if arc_name.is_ascii() { 0 } else { 0x0800 };
        let mut z = Vec::new();
        if usize_len >= L32 {
            z.push(usize_len);
        }
        if csize >= L32 {
            z.push(csize);
        }
        if off >= L32 {
            z.push(off);
        }
        let ext_len = (if z.is_empty() { 0 } else { 4 + 8 * z.len() }) as u16;
        let ver: u16 = if !z.is_empty() {
            45
        } else if method == 8 {
            20
        } else {
            10
        };
        let mut cr = Vec::with_capacity(46 + nb.len() + ext_len as usize);
        cr.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
        cr.extend_from_slice(&0x031Eu16.to_le_bytes());
        cr.extend_from_slice(&ver.to_le_bytes());
        cr.extend_from_slice(&fl.to_le_bytes());
        cr.extend_from_slice(&method.to_le_bytes());
        cr.extend_from_slice(&0u16.to_le_bytes());
        cr.extend_from_slice(&0x0021u16.to_le_bytes());
        cr.extend_from_slice(&crc.to_le_bytes());
        cr.extend_from_slice(&(csize.min(L32) as u32).to_le_bytes());
        cr.extend_from_slice(&(usize_len.min(L32) as u32).to_le_bytes());
        cr.extend_from_slice(&(nb.len() as u16).to_le_bytes());
        cr.extend_from_slice(&ext_len.to_le_bytes());
        cr.extend_from_slice(&0u16.to_le_bytes()); // comment len
        cr.extend_from_slice(&0u16.to_le_bytes()); // disk start
        cr.extend_from_slice(&0u16.to_le_bytes()); // int attr
        cr.extend_from_slice(&((0o100644u32) << 16).to_le_bytes()); // ext attr
        cr.extend_from_slice(&(off.min(L32) as u32).to_le_bytes());
        cr.extend_from_slice(nb);
        if !z.is_empty() {
            cr.extend_from_slice(&1u16.to_le_bytes());
            cr.extend_from_slice(&((8 * z.len()) as u16).to_le_bytes());
            for v in z {
                cr.extend_from_slice(&v.to_le_bytes());
            }
        }
        cr
    };

    let threads = crate::par::default_threads();
    let mem_packed: Vec<(u32, Option<Vec<u8>>)> = crate::par::par_map(mem_entries, threads, |_, (_, raw)| {
        let mut h = Crc32::new();
        h.update(raw);
        let crc = h.finalize();
        let compressed: Option<Vec<u8>> = if !raw.is_empty() {
            let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
            if enc.write_all(raw).is_ok() {
                enc.finish().ok().filter(|comp| comp.len() < raw.len())
            } else {
                None
            }
        } else {
            None
        };
        (crc, compressed)
    });

    for ((arc_name, raw), (crc, compressed)) in mem_entries.iter().zip(mem_packed.into_iter()) {
        let usize_len = raw.len() as u64;
        let (method, bytes): (u16, &[u8]) = match compressed.as_deref() {
            Some(c) => (8, c),
            None => (0, raw.as_slice()),
        };
        let csize_len = bytes.len() as u64;
        let z64 = usize_len >= L32 || csize_len >= L32;
        let off = pos;
        let lh = build_lh(arc_name, method, crc, csize_len, usize_len, z64);
        w.write_all(&lh)?;
        w.write_all(bytes)?;
        pos += lh.len() as u64 + csize_len;
        cd.push(build_cr(arc_name, off, method, crc, csize_len, usize_len));
    }

    // Parallelize deflate for bounded batches of small/medium file_entries (<= 16 MiB);
    // stream larger files directly so peak memory stays bounded.
    const PAR_FILE_MAX_BYTES: u64 = 16 << 20;
    const PAR_FILE_BATCH_BYTES: u64 = 64 << 20;
    let mut io_buf = vec![0u8; IO_CHUNK];
    let mut fi = 0usize;
    while fi < file_entries.len() {
        let fsize = fs::metadata(&file_entries[fi].1)
            .with_context(|| format!("stat {}", file_entries[fi].1.display()))?
            .len();
        if fsize <= PAR_FILE_MAX_BYTES {
            let mut batch_end = fi;
            let mut batch_bytes = 0u64;
            while batch_end < file_entries.len() && batch_end - fi < threads * 4 {
                let sz = fs::metadata(&file_entries[batch_end].1)
                    .with_context(|| format!("stat {}", file_entries[batch_end].1.display()))?
                    .len();
                if sz > PAR_FILE_MAX_BYTES || (batch_bytes > 0 && batch_bytes + sz > PAR_FILE_BATCH_BYTES) {
                    break;
                }
                batch_bytes += sz;
                batch_end += 1;
            }
            let batch_slice = &file_entries[fi..batch_end];
            let packed = crate::par::par_try_map(batch_slice, threads, |_, (_, src_path)| -> Result<(u16, u32, Vec<u8>, u64)> {
                let raw = fs::read(src_path).with_context(|| format!("read {}", src_path.display()))?;
                let usize_len = raw.len() as u64;
                let mut crc_h = Crc32::new();
                crc_h.update(&raw);
                let crc = crc_h.finalize();
                if !raw.is_empty() {
                    let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
                    enc.write_all(&raw)?;
                    let comp = enc.finish()?;
                    if comp.len() < raw.len() {
                        return Ok((8, crc, comp, usize_len));
                    }
                }
                Ok((0, crc, raw, usize_len))
            })?;
            for ((arc_name, _), (method, crc, payload, usize_len)) in batch_slice.iter().zip(packed.into_iter()) {
                let csize_len = payload.len() as u64;
                let z64 = usize_len >= L32 || csize_len >= L32;
                let off = pos;
                let lh = build_lh(arc_name, method, crc, csize_len, usize_len, z64);
                w.write_all(&lh)?;
                w.write_all(&payload)?;
                pos += lh.len() as u64 + csize_len;
                cd.push(build_cr(arc_name, off, method, crc, csize_len, usize_len));
            }
            fi = batch_end;
            continue;
        }

        let (arc_name, src_path) = &file_entries[fi];
        let usize_len = fsize;
        let z64 = usize_len >= L32;
        let off = pos;
        let lh = build_lh(arc_name, 8, 0, 0, usize_len, z64);
        w.write_all(&lh)?;
        pos += lh.len() as u64;

        let mut src = File::open(src_path).with_context(|| format!("open {}", src_path.display()))?;
        let mut crc_h = Crc32::new();
        let mut csize = 0u64;
        if usize_len > 0 {
            let mut inner = w.into_inner()?;
            let mut enc = DeflateEncoder::new(&mut inner, Compression::default());
            let mut remaining = usize_len;
            while remaining > 0 {
                let want = (remaining as usize).min(io_buf.len());
                let n = src.read(&mut io_buf[..want])?;
                if n == 0 {
                    bail!("unexpected EOF reading {}", src_path.display());
                }
                crc_h.update(&io_buf[..n]);
                enc.write_all(&io_buf[..n])?;
                remaining -= n as u64;
            }
            let inner_ref = enc.finish()?;
            let end_pos = inner_ref.stream_position()?;
            csize = end_pos - pos;
            pos = end_pos;
            w = BufWriter::with_capacity(IO_CHUNK, inner);
        }
        let crc = crc_h.finalize();

        let method = if usize_len > 0 && csize < usize_len {
            8u16
        } else {
            // Deflate did not shrink the payload; rewrite uncompressed (STORE).
            let mut inner = w.into_inner()?;
            inner.set_len(off)?;
            inner.seek(SeekFrom::Start(off))?;
            let lh_store = build_lh(arc_name, 0, crc, usize_len, usize_len, z64);
            inner.write_all(&lh_store)?;
            pos = off + lh_store.len() as u64;
            let mut src2 = File::open(src_path)?;
            loop {
                let n = src2.read(&mut io_buf)?;
                if n == 0 {
                    break;
                }
                inner.write_all(&io_buf[..n])?;
                pos += n as u64;
            }
            csize = usize_len;
            w = BufWriter::with_capacity(IO_CHUNK, inner);
            0u16
        };

        if method == 8 {
            let mut inner = w.into_inner()?;
            inner.seek(SeekFrom::Start(off + 14))?;
            inner.write_all(&crc.to_le_bytes())?;
            if z64 {
                inner.seek(SeekFrom::Start(off + 30 + arc_name.len() as u64 + 4))?;
                inner.write_all(&usize_len.to_le_bytes())?;
                inner.write_all(&csize.to_le_bytes())?;
            } else {
                inner.write_all(&(csize as u32).to_le_bytes())?;
                inner.write_all(&(usize_len as u32).to_le_bytes())?;
            }
            inner.seek(SeekFrom::Start(pos))?;
            w = BufWriter::with_capacity(IO_CHUNK, inner);
        }
        cd.push(build_cr(arc_name, off, method, crc, csize, usize_len));
        fi += 1;
    }

    let cd_off = pos;
    let cd_count = cd.len();
    let cd_size: u64 = cd.iter().map(|r| r.len() as u64).sum();
    for r in &cd {
        w.write_all(r)?;
        pos += r.len() as u64;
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
        w.write_all(&z)?;
        let mut loc = Vec::with_capacity(20);
        loc.extend_from_slice(&0x0706_4B50u32.to_le_bytes());
        loc.extend_from_slice(&0u32.to_le_bytes());
        loc.extend_from_slice(&z64_off.to_le_bytes());
        loc.extend_from_slice(&1u32.to_le_bytes());
        w.write_all(&loc)?;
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
    w.write_all(&eocd)?;
    w.flush()?;
    drop(w);

    fs::rename(&tmp_zip, out_zip)
        .with_context(|| format!("commit {} -> {}", tmp_zip.display(), out_zip.display()))?;
    guard.1 = false;
    Ok(())
}

fn canonicalize_best_effort(path: &Path) -> PathBuf {
    if let Ok(c) = fs::canonicalize(path) {
        return c;
    }
    let mut tail = Vec::new();
    let mut cur = path;
    loop {
        if let Ok(c) = fs::canonicalize(cur) {
            let mut out = c;
            for seg in tail.into_iter().rev() {
                out.push(seg);
            }
            return out;
        }
        match cur.file_name() {
            Some(name) => {
                tail.push(name.to_os_string());
                match cur.parent() {
                    Some(p) if p != cur => cur = p,
                    _ => break,
                }
            }
            None => break,
        }
    }
    path.to_path_buf()
}

fn compute_backing_relpath(from_dir: &Path, target_file: &Path) -> String {
    let from = canonicalize_best_effort(from_dir);
    let target = canonicalize_best_effort(target_file);
    let f_comps: Vec<Component<'_>> = from.components().collect();
    let t_comps: Vec<Component<'_>> = target.components().collect();

    let mut common = 0usize;
    while common < f_comps.len() && common < t_comps.len() && f_comps[common] == t_comps[common] {
        common += 1;
    }
    let up = f_comps.len().saturating_sub(common);
    // Prefer a clean relative path when sharing a common ancestor (e.g. app Documents dir)
    if common >= 2 && up <= 4 {
        let mut rel = PathBuf::new();
        for _ in 0..up {
            rel.push("..");
        }
        for c in &t_comps[common..] {
            rel.push(c.as_os_str());
        }
        let s = rel.to_string_lossy().into_owned();
        if !s.is_empty() && s.len() <= 383 {
            return s;
        }
    }
    target.to_string_lossy().into_owned()
}

pub fn build_cartridge_from_archive<F>(
    spec: &BuildCartridgeSpec,
    progress: F,
) -> Result<BuildCartridgeResult>
where
    F: FnMut(&str, f64),
{
    build_cartridge_internal(spec, None, progress)
}

pub fn switch_nx_cartridge_version<F>(
    spec: &SwitchNxVersionSpec,
    progress: F,
) -> Result<BuildCartridgeResult>
where
    F: FnMut(&str, f64),
{
    if spec.game_dir.is_empty() {
        bail!("switch_nx_cartridge_version spec missing 'game_dir'");
    }
    if spec.out_result_json.is_empty() {
        bail!("switch_nx_cartridge_version spec missing 'out_result_json'");
    }
    let game_dir = PathBuf::from(&spec.game_dir);
    let meta_path = game_dir.join("cartridge.json");
    let meta_txt = fs::read_to_string(&meta_path)
        .with_context(|| format!("read {}", meta_path.display()))?;
    let meta: serde_json::Value = serde_json::from_str(&meta_txt)
        .with_context(|| format!("parse {}", meta_path.display()))?;
    let title_id = meta["title_id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("cartridge.json missing 'title_id'"))?
        .to_string();
    let nx_rel = meta["nx_archive_relpath"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("cartridge.json is not backed by an .nx archive (missing nx_archive_relpath)"))?;
    let backing_nx = {
        let p = Path::new(nx_rel);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            game_dir.join(p)
        }
    };
    if !backing_nx.is_file() {
        bail!(
            "backing .nx archive not found at {} (from {})",
            backing_nx.display(),
            meta_path.display()
        );
    }
    let storage_mode = meta["storage_mode"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap_or("nx_virtual")
        .to_string();
    let games_root_dir = game_dir
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .to_string_lossy()
        .into_owned();

    let build_spec = BuildCartridgeSpec {
        base_path: backing_nx.to_string_lossy().into_owned(),
        update_path: None,
        dlc_paths: Vec::new(),
        prod_keys_path: String::new(),
        bundled_profiles_path: spec.bundled_profiles_path.clone(),
        games_root_dir,
        storage_mode,
        nx_archive_path: None,
        nx_title_id: Some(title_id),
        nx_version: Some(spec.nx_version),
        p12_path: spec.p12_path.clone(),
        p12_password: spec.p12_password.clone(),
        host_team_id: spec.host_team_id.clone(),
        prefer_python_canonical_prep: spec.prefer_python_canonical_prep,
        out_result_json: spec.out_result_json.clone(),
    };

    build_cartridge_internal(&build_spec, Some(game_dir), progress)
}

struct UnifiedExtraction {
    title_id: String,
    program_id: u64,
    name: String,
    version: String,
    is_switch2_hint: bool,
    exefs_dir: PathBuf,
    modules: Vec<String>,
    storage_mode_used: String,
    icon_jpg: Option<Vec<u8>>,
    nx_archive_relpath: Option<String>,
    nx_active_version: Option<u32>,
    nx_available_versions: Vec<NxVersionSummary>,
    dlc_count: usize,
    staged_aoc_dir: Option<PathBuf>,
    staged_romfs_programs_dir: Option<PathBuf>,
}

fn build_cartridge_internal<F>(
    spec: &BuildCartridgeSpec,
    explicit_game_dir: Option<PathBuf>,
    mut progress: F,
) -> Result<BuildCartridgeResult>
where
    F: FnMut(&str, f64),
{
    if spec.base_path.is_empty() {
        bail!("spec missing 'base_path'");
    }
    if spec.games_root_dir.is_empty() {
        bail!("spec missing 'games_root_dir'");
    }
    if spec.out_result_json.is_empty() {
        bail!("spec missing 'out_result_json'");
    }
    if spec.storage_mode != "romfs_img" && spec.storage_mode != "nx_virtual" {
        bail!(
            "unsupported storage_mode '{}' (expected \"romfs_img\" or \"nx_virtual\")",
            spec.storage_mode
        );
    }

    progress("Loading bundled game profiles", 0.02);
    let bundled = BundledProfiles::load_optional(
        spec.bundled_profiles_path
            .as_deref()
            .filter(|s| !s.is_empty())
            .map(Path::new),
    )?;

    let games_root = PathBuf::from(&spec.games_root_dir);
    fs::create_dir_all(&games_root)?;

    let work_dir = games_root.join(format!(
        ".build_tmp_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    fs::create_dir_all(&work_dir)?;

    struct WorkGuard(PathBuf, bool);
    impl Drop for WorkGuard {
        fn drop(&mut self) {
            if self.1 {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
    }
    let mut _work_guard = WorkGuard(work_dir.clone(), true);

    // 1. Extract Switch archive (.nx auto-detected without prod.keys, or .nsp/.xci/.nsz)
    let base_p = Path::new(&spec.base_path);
    let tmp_romfs = work_dir.join("romfs.img");
    let extracted: UnifiedExtraction = if is_nx_file(base_p) {
        progress("Inspecting & indexing NXFormat (.nx) Virtual Cartridge", 0.10);
        let peeked_tid = peek_nx_title_id(base_p, spec.nx_title_id.as_deref())?;
        let target_game_dir = explicit_game_dir
            .clone()
            .unwrap_or_else(|| games_root.join(&peeked_tid));
        let nx_target = spec
            .nx_archive_path
            .as_deref()
            .filter(|s| !s.is_empty())
            .map(Path::new)
            .unwrap_or(base_p);
        let romfs_rel = compute_backing_relpath(&target_game_dir, nx_target);
        let aoc_rel = compute_backing_relpath(&target_game_dir.join("aoc"), nx_target);
        let tmp_aoc = work_dir.join("aoc");
        let nx_ext = extract_nx_to_cartridge(
            base_p,
            spec.nx_title_id.as_deref(),
            spec.nx_version,
            &work_dir,
            &tmp_romfs,
            &tmp_aoc,
            &spec.storage_mode,
            &romfs_rel,
            &aoc_rel,
        )?;
        UnifiedExtraction {
            title_id: nx_ext.title_id,
            program_id: nx_ext.program_id,
            name: nx_ext.name,
            version: nx_ext.version,
            is_switch2_hint: nx_ext.is_switch2_hint,
            exefs_dir: nx_ext.exefs_dir,
            modules: nx_ext.modules,
            storage_mode_used: nx_ext.storage_mode_used,
            icon_jpg: nx_ext.icon_jpg,
            nx_archive_relpath: Some(romfs_rel),
            nx_active_version: Some(nx_ext.nx_active_version),
            nx_available_versions: nx_ext.nx_available_versions,
            dlc_count: nx_ext.dlc_count,
            staged_aoc_dir: if tmp_aoc.is_dir() { Some(tmp_aoc) } else { None },
            staged_romfs_programs_dir: nx_ext.romfs_programs_dir,
        }
    } else {
        progress("Decrypting & extracting Switch archive", 0.10);
        let ext = extract_archive_to_cartridge(
            base_p,
            spec.update_path
                .as_deref()
                .filter(|s| !s.is_empty())
                .map(Path::new),
            Path::new(&spec.prod_keys_path),
            &work_dir,
            &tmp_romfs,
        )?;
        let tmp_aoc = work_dir.join("aoc");
        let dlc_count = extract_dlc_packages_to_aoc(
            &spec.dlc_paths,
            ext.program_id,
            Path::new(&spec.prod_keys_path),
            &work_dir,
            &tmp_aoc,
        )?;
        UnifiedExtraction {
            title_id: ext.title_id,
            program_id: ext.program_id,
            name: ext.name,
            version: ext.version,
            is_switch2_hint: false,
            exefs_dir: ext.exefs_dir,
            modules: ext.modules,
            storage_mode_used: ext.storage_mode_used,
            icon_jpg: ext.icon_jpg,
            nx_archive_relpath: None,
            nx_active_version: None,
            nx_available_versions: Vec::new(),
            dlc_count,
            staged_aoc_dir: if dlc_count > 0 { Some(tmp_aoc) } else { None },
            staged_romfs_programs_dir: None,
        }
    };

    let tid = extracted.title_id.to_ascii_uppercase();
    let game_name = {
        let trimmed = extracted.name.trim();
        if crate::nx_archive::is_clean_display_name(trimmed) && !trimmed.eq_ignore_ascii_case(&tid) {
            crate::nx_archive::sanitize_display_name(trimmed, &tid)
        } else {
            let fallback = bundled
                .as_ref()
                .and_then(|bp| bp.games.get(&tid))
                .map(|g| g.name.trim())
                .filter(|s| crate::nx_archive::is_clean_display_name(s) && !s.eq_ignore_ascii_case(&tid))
                .unwrap_or(tid.as_str());
            crate::nx_archive::sanitize_display_name(fallback, &tid)
        }
    };
    if let Some(ref bp) = bundled {
        if let Some(ge) = bp.games.get(&tid) {
            if !ge.unsupported.trim().is_empty() {
                bail!("Title {tid} ({game_name}) is unsupported: {}", ge.unsupported);
            }
        }
    }

    progress("Staging cartridge layout", 0.35);
    let is_version_switch = explicit_game_dir.is_some();
    let game_dir = explicit_game_dir.unwrap_or_else(|| games_root.join(&tid));
    let existing_last_played: serde_json::Value = fs::read_to_string(game_dir.join("cartridge.json"))
        .ok()
        .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
        .and_then(|v| v.get("last_played").cloned())
        .unwrap_or(serde_json::Value::Null);

    let dm_dir = game_dir.join("dm");
    let msl_dir = game_dir.join("msl");
    let pso_dir = game_dir.join("pso_archive");
    let art_dir = game_dir.join("art");
    let fw_name = format!("Game_{tid}");
    let fw_dir = game_dir.join(format!("{fw_name}.framework"));
    let fw_relpath = format!("{fw_name}.framework/{fw_name}");
    let fw_bin = fw_dir.join(&fw_name);

    // On version switches, clear stale compiled shaders, PSO archives, and old module metadata
    // so the switched version never runs against shaders/metadata from the previous snapshot.
    if is_version_switch {
        for stale_dir in [&msl_dir, &pso_dir] {
            if stale_dir.is_dir() {
                let _ = fs::remove_dir_all(stale_dir);
            }
        }
        for stale_file in [
            "c1_full.tsv",
            "cb_extent.tsv",
            "pso_manifest.tsv",
            "pso_pairs.tsv",
            "nro.tsv",
            "mods.tsv",
            "runtime_profile.json",
        ] {
            let p = dm_dir.join(stale_file);
            if p.is_file() {
                let _ = fs::remove_file(&p);
            }
        }
        let active_mods: HashSet<&str> = extracted.modules.iter().map(String::as_str).collect();
        if let Ok(rd) = fs::read_dir(&dm_dir) {
            for ent in rd.flatten() {
                let p = ent.path();
                let Some(fname) = p.file_name().and_then(|s| s.to_str()) else {
                    continue;
                };
                for ext in [
                    ".fixups.tsv",
                    ".gates.bin",
                    ".gates.tsv",
                    ".cuts.tsv",
                    ".obs.tsv",
                    ".changed.tsv",
                ] {
                    if let Some(stem) = fname.strip_suffix(ext) {
                        if !active_mods.contains(stem) {
                            let _ = fs::remove_file(&p);
                        }
                        break;
                    }
                }
            }
        }
    }

    for d in [
        &game_dir,
        &dm_dir,
        &msl_dir,
        &art_dir,
        &fw_dir,
        &game_dir.join("save"),
        &game_dir.join("cheats"),
        &game_dir.join("Companion"),
        &game_dir.join("captures"),
    ] {
        fs::create_dir_all(d)?;
    }

    if let Some(ref icon_bytes) = extracted.icon_jpg {
        fs::write(art_dir.join("icon.jpg"), icon_bytes)?;
    }

    // Replace romfs.img atomically via a sibling temp file so a failed move/copy never destroys the old image.
    let final_romfs = game_dir.join("romfs.img");
    let stage_romfs = game_dir.join(format!(
        ".romfs.img.tmp.{}.{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    if fs::rename(&tmp_romfs, &stage_romfs).is_err() {
        if let Err(e) = fs::copy(&tmp_romfs, &stage_romfs) {
            let _ = fs::remove_file(&stage_romfs);
            return Err(e.into());
        }
    }
    if let Err(e) = fs::rename(&stage_romfs, &final_romfs) {
        let _ = fs::remove_file(&stage_romfs);
        return Err(e.into());
    }

    // Stage AOC/DLC images into <game_dir>/aoc/, always clearing stale *.img files even when the new build has 0 DLCs.
    let final_aoc_dir = game_dir.join("aoc");
    if final_aoc_dir.is_dir() {
        if let Ok(rd) = fs::read_dir(&final_aoc_dir) {
            for ent in rd.flatten() {
                if ent.path().extension().and_then(|e| e.to_str()) == Some("img") {
                    let _ = fs::remove_file(ent.path());
                }
            }
        }
    }
    if let Some(ref tmp_aoc) = extracted.staged_aoc_dir {
        fs::create_dir_all(&final_aoc_dir)?;
        if let Ok(rd) = fs::read_dir(tmp_aoc) {
            for ent in rd.flatten() {
                let src = ent.path();
                if src.is_file() {
                    let dst = final_aoc_dir.join(ent.file_name());
                    fs::rename(&src, &dst).or_else(|_| fs::copy(&src, &dst).map(|_| ()))?;
                }
            }
        }
    }

    // Stage sibling program RomFS images into <game_dir>/romfs_programs/ (clearing stale *.img files first).
    let final_romfs_programs_dir = game_dir.join("romfs_programs");
    if final_romfs_programs_dir.is_dir() {
        if let Ok(rd) = fs::read_dir(&final_romfs_programs_dir) {
            for ent in rd.flatten() {
                if ent.path().extension().and_then(|e| e.to_str()) == Some("img") {
                    let _ = fs::remove_file(ent.path());
                }
            }
        }
    }
    if let Some(ref tmp_progs) = extracted.staged_romfs_programs_dir {
        fs::create_dir_all(&final_romfs_programs_dir)?;
        if let Ok(rd) = fs::read_dir(tmp_progs) {
            for ent in rd.flatten() {
                let src = ent.path();
                if src.is_file() {
                    let dst = final_romfs_programs_dir.join(ent.file_name());
                    fs::rename(&src, &dst).or_else(|_| fs::copy(&src, &dst).map(|_| ()))?;
                }
            }
        }
    }

    let collect_sorted_imgs = |dir: &Path| -> Vec<PathBuf> {
        let mut out: Vec<PathBuf> = fs::read_dir(dir)
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_file() && p.extension().and_then(|s| s.to_str()) == Some("img"))
            .collect();
        out.sort();
        out
    };
    let staged_aoc_imgs = collect_sorted_imgs(&final_aoc_dir);
    let staged_prog_imgs = collect_sorted_imgs(&final_romfs_programs_dir);

    // 1b. If backed by an .nx archive, inspect optional nx18/ extra payload (media, cheats, prebaked version).
    let nx_payload_handle: Option<(NxArchive, Option<NxPlayableManifest>)> = if is_nx_file(base_p) {
        if let Ok(nx) = NxArchive::open(base_p) {
            if nx.extra_root != NX_NO {
                // Extract nx18/media/*
                if let Some((true, media_dir)) = nx.find_path(nx.extra_root, "nx18/media") {
                    for ent in nx.children(media_dir) {
                        let Ok(name) = std::str::from_utf8(&ent.name) else {
                            continue;
                        };
                        if name.is_empty()
                            || name == "."
                            || name == ".."
                            || name.contains('/')
                            || name.contains('\\')
                        {
                            continue;
                        }
                        if ent.is_dir {
                            if name == "controls" {
                                let _ = nx.extract_subtree(ent.target, &dm_dir.join("controls"));
                            }
                        } else {
                            let dst = match name {
                                "manual.pdf" => game_dir.join("Companion/manual.pdf"),
                                "art_focus.json" | "about.json" | "facts.json" => dm_dir.join(name),
                                _ => art_dir.join(name),
                            };
                            let _ = nx.extract_file_to_path(ent.target, &dst);
                        }
                    }
                }
                // Extract nx18/cheats/*
                if let Some((true, cheats_dir)) = nx.find_path(nx.extra_root, "nx18/cheats") {
                    let _ = nx.extract_subtree(cheats_dir, &game_dir.join("cheats"));
                }
                // Extract nx18/presets/* -> dm/cart_presets/*
                if let Some((true, presets_dir)) = nx.find_path(nx.extra_root, "nx18/presets") {
                    let _ = nx.extract_subtree(presets_dir, &dm_dir.join("cart_presets"));
                }
                // Extract nx18/mods/* -> mods/*
                if let Some((true, mods_dir)) = nx.find_path(nx.extra_root, "nx18/mods") {
                    let _ = nx.extract_subtree(mods_dir, &game_dir.join("mods"));
                }
                // Extract optional GPU-family-keyed pre-compiled Metal 4 PSO archive if present
                let chain_now = current_dmsh_chain();
                if let Some(vk_num) = extracted.nx_active_version {
                    let pso_root_rel = format!("nx18/versions/v{vk_num}/pso");
                    if let Some((true, pso_root_idx)) = nx.find_path(nx.extra_root, &pso_root_rel) {
                        let pso_tmp = work_dir.join("pso_prebaked");
                        if nx.extract_subtree(pso_root_idx, &pso_tmp).is_ok() {
                            if let Ok(rd) = fs::read_dir(&pso_tmp) {
                                let dst_dir = game_dir.join("pso_archive");
                                for ent in rd.flatten() {
                                    let gpu_dir = ent.path();
                                    if !gpu_dir.is_dir() {
                                        continue;
                                    }
                                    let stamp = fs::read_to_string(gpu_dir.join("dmsh_chain.txt"))
                                        .unwrap_or_default();
                                    let src_mtl4 = gpu_dir.join("pb00000_offline.mtl4a");
                                    if !chain_now.is_empty()
                                        && stamp.trim() == chain_now
                                        && src_mtl4.is_file()
                                    {
                                        let gpu_name = ent.file_name().to_string_lossy().into_owned();
                                        let staged_dir = dst_dir.join("candidates").join(gpu_name);
                                        if fs::create_dir_all(&staged_dir).is_ok() {
                                            let _ = fs::copy(
                                                &src_mtl4,
                                                staged_dir.join("pb00000_offline.mtl4a"),
                                            );
                                            let _ = fs::write(
                                                staged_dir.join("dmsh_chain.txt"),
                                                chain_now.as_bytes(),
                                            );
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                let manifest = nx.read_playable_manifest().ok().flatten();
                Some((nx, manifest))
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    };

    let chain_ver = current_dmsh_chain();
    let active_ver_key = extracted.nx_active_version.map(|v| format!("v{v}"));
    let prebaked_ver_info = nx_payload_handle
        .as_ref()
        .and_then(|(_, m)| m.as_ref())
        .filter(|m| !chain_ver.is_empty() && m.dmsh_chain == chain_ver)
        .and_then(|m| active_ver_key.as_deref().and_then(|vk| m.versions.get(vk).cloned()));

    let mut used_prebaked_patched = false;
    let mut patched_dir = work_dir.join("patched");
    fs::create_dir_all(&patched_dir)?;
    let mut active_modules = extracted.modules.clone();
    let mut main_build_id = String::new();
    let mut any_ounce = false;
    let mut profile_val = serde_json::json!({});
    let mut prebaked_jit_file: Option<PathBuf> = None;

    if let (Some((nx, _)), Some(ref vk), Some(ref vinfo)) = (
        nx_payload_handle.as_ref(),
        active_ver_key.as_ref(),
        prebaked_ver_info.as_ref(),
    ) {
        if vinfo.has_patched {
            let rel_patched = format!("nx18/versions/{vk}/patched");
            if let Some((true, p_dir_idx)) = nx.find_path(nx.extra_root, &rel_patched) {
                let pre_dir = work_dir.join("patched_prebaked");
                if nx.extract_subtree(p_dir_idx, &pre_dir).is_ok() {
                    let mods_cand = if !vinfo.modules.is_empty() {
                        vinfo.modules.clone()
                    } else {
                        extracted.modules.clone()
                    };
                    let all_mods_present = !mods_cand.is_empty()
                        && mods_cand.iter().all(|m| {
                            pre_dir.join(format!("{m}.patched.bin")).is_file()
                                && pre_dir.join(format!("{m}.fixups.tsv")).is_file()
                        });
                    if all_mods_present {
                        used_prebaked_patched = true;
                        patched_dir = pre_dir;
                        active_modules = mods_cand;
                        main_build_id = vinfo.build_id.clone();

                        // Copy patched metadata files into dm_dir.
                        // Always copy *.gates.tsv BEFORE *.gates.bin because dm/host/loader.c
                        // ignores fast binary DMG1 *.gates.bin if *.gates.tsv has a newer mtime.
                        if let Ok(rd) = fs::read_dir(&patched_dir) {
                            let mut meta_files: Vec<(String, PathBuf)> = Vec::new();
                            for ent in rd.flatten() {
                                let p = ent.path();
                                if !p.is_file() {
                                    continue;
                                }
                                let Some(fname) = p.file_name().and_then(|s| s.to_str()) else {
                                    continue;
                                };
                                let keep = fname == "nro.tsv"
                                    || fname == "mods.tsv"
                                    || fname.ends_with(".fixups.tsv")
                                    || fname.contains(".gates.")
                                    || fname.ends_with(".cuts.tsv")
                                    || fname.ends_with(".obs.tsv")
                                    || fname.ends_with(".changed.tsv")
                                    || fname.ends_with(".variants");
                                if keep {
                                    meta_files.push((fname.to_string(), p));
                                }
                            }
                            meta_files.sort_by(|(a, _), (b, _)| {
                                let a_bin = a.ends_with(".gates.bin");
                                let b_bin = b.ends_with(".gates.bin");
                                a_bin.cmp(&b_bin).then_with(|| a.cmp(b))
                            });
                            for (fname, p) in meta_files {
                                fs::copy(&p, dm_dir.join(&fname))?;
                            }
                        }

                        // Extract and copy all runtime/shader profile files into dm_dir
                        let rel_profile = format!("nx18/versions/{vk}/profile");
                        if let Some((true, prof_dir_idx)) = nx.find_path(nx.extra_root, &rel_profile) {
                            let prof_pre = work_dir.join("profile_prebaked");
                            if nx.extract_subtree(prof_dir_idx, &prof_pre).is_ok() {
                                if let Ok(rd) = fs::read_dir(&prof_pre) {
                                    for ent in rd.flatten() {
                                        let p = ent.path();
                                        if !p.is_file() {
                                            continue;
                                        }
                                        let Some(fname) = p.file_name().and_then(|s| s.to_str()) else {
                                            continue;
                                        };
                                        if fname == ".DS_Store" || fname.starts_with("._") {
                                            continue;
                                        }
                                        let keep = matches!(
                                            fname,
                                            "game.tsv"
                                                | "patches.py"
                                                | "runtime_profile.json"
                                                | "profile.json"
                                                | "launcher.json"
                                        ) || fname.ends_with(".tsv")
                                            || fname.ends_with(".tsv.gz");
                                        if keep {
                                            fs::copy(&p, dm_dir.join(fname))?;
                                        }
                                    }
                                }
                            }
                        }

                        // Extract optional offline applet HTML docs into <game_dir>/html
                        let rel_html = format!("nx18/versions/{vk}/html");
                        if let Some((true, html_dir_idx)) = nx.find_path(nx.extra_root, &rel_html) {
                            let _ = nx.extract_subtree(html_dir_idx, &game_dir.join("html"));
                        }

                        // Read pre-baked dm/profile.json if genuinely present (never copy
                        // virtual_cart_tool.py's game.tsv-wrapper runtime_profile.json onto it,
                        // as dm/host/runtime_profile.c requires mem_reserve/mem_alias/app_pool).
                        let prof_json = dm_dir.join("profile.json");
                        if prof_json.is_file() {
                            if let Ok(txt) = fs::read_to_string(&prof_json) {
                                if let Ok(v) = serde_json::from_str::<serde_json::Value>(&txt) {
                                    profile_val = v;
                                }
                            }
                        }

                        // Optional prebaked JIT image
                        if vinfo.has_jit {
                            let rel_jit = format!("nx18/versions/{vk}/jit");
                            if let Some((true, jit_dir_idx)) = nx.find_path(nx.extra_root, &rel_jit) {
                                let jit_pre = work_dir.join("jit_prebaked");
                                if nx.extract_subtree(jit_dir_idx, &jit_pre).is_ok() {
                                    let mut files: Vec<PathBuf> = fs::read_dir(&jit_pre)
                                        .into_iter()
                                        .flatten()
                                        .flatten()
                                        .map(|e| e.path())
                                        .filter(|p| p.is_file())
                                        .collect();
                                    files.sort();
                                    prebaked_jit_file = files.into_iter().next();
                                }
                            }
                        }
                        progress("Loaded prebaked patched modules from .nx", 0.60);
                    }
                }
            }
        }
    }

    // 2. If caller prefers the canonical in-process Python toolchain (iOS), hand off staged inputs
    //    now so unmodified nro_collect.py, patch_nso.py, profile_guess.py, settings.py, and
    //    shader_split.py produce 100%-parity outputs before finalize_prepared_cartridge runs.
    if spec.prefer_python_canonical_prep && !used_prebaked_patched {
        let prep_work_dir = game_dir.join(".canonical_prep_work");
        let _ = fs::remove_dir_all(&prep_work_dir);
        fs::create_dir_all(&prep_work_dir)?;

        let staged_exefs = prep_work_dir.join("exefs");
        fs::create_dir_all(&staged_exefs)?;
        if let Ok(rd) = fs::read_dir(&extracted.exefs_dir) {
            for ent in rd.flatten() {
                let src = ent.path();
                if src.is_file() {
                    let dst = staged_exefs.join(ent.file_name());
                    fs::rename(&src, &dst).or_else(|_| fs::copy(&src, &dst).map(|_| ()))?;
                }
            }
        }
        let staged_patched = prep_work_dir.join("patched");
        fs::create_dir_all(&staged_patched)?;

        let control_nacp = {
            let p = work_dir.join("control.nacp");
            if p.is_file() {
                let dst = prep_work_dir.join("control.nacp");
                let _ = fs::copy(&p, &dst);
                Some(dst.to_string_lossy().into_owned())
            } else {
                None
            }
        };

        let is_switch2 = tid.starts_with("04") || extracted.is_switch2_hint;
        let prebaked_ios_shader_rel = if let (Some((nx, _)), Some(ref vk), Some(ref vinfo)) = (
            nx_payload_handle.as_ref(),
            active_ver_key.as_ref(),
            prebaked_ver_info.as_ref(),
        ) {
            if vinfo.has_ios_shaders && !chain_ver.is_empty() {
                let rel = format!("nx18/versions/{vk}/msl_ios/b-{chain_ver}.img");
                if nx.find_path(nx.extra_root, &rel).is_some() {
                    Some(rel)
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };
        let has_prebaked_shaders = prebaked_ios_shader_rel.is_some();

        let (prebaked_nxcs_rel, expected_lc_uuid, expected_signed_sha256) =
            if let (Some(team_id), Some((_, manifest_opt)), Some(ref vk)) = (
                spec.host_team_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| s.to_ascii_uppercase()),
                nx_payload_handle.as_ref(),
                active_ver_key.as_ref(),
            ) {
                let sig_entry = manifest_opt
                    .as_ref()
                    .and_then(|m| m.versions.get(vk.as_str()))
                    .and_then(|vi| vi.ios_signatures.get(&team_id));
                (
                    Some(format!("nx18/versions/{vk}/signatures/{team_id}.nxcs")),
                    sig_entry.map(|e| e.lc_uuid.clone()).filter(|s| !s.is_empty()),
                    sig_entry.map(|e| e.signed_sha256.clone()).filter(|s| !s.is_empty()),
                )
            } else {
                (None, None, None)
            };

        let prep_result_json = prep_work_dir.join("prep_result.json");
        let prep_spec_path = prep_work_dir.join("canonical_prep_spec.json");
        let fin_ctx_path = prep_work_dir.join("finalize_context.json");

        let prep_spec = serde_json::json!({
            "title_id": tid,
            "program_id": extracted.program_id,
            "game_name": game_name,
            "version": extracted.version,
            "is_switch2": is_switch2,
            "exefs_dir": staged_exefs.to_string_lossy(),
            "modules": active_modules,
            "game_dir": game_dir.to_string_lossy(),
            "dm_dir": dm_dir.to_string_lossy(),
            "patched_dir": staged_patched.to_string_lossy(),
            "romfs_img": final_romfs.to_string_lossy(),
            "romfs_programs_imgs": staged_prog_imgs.iter().map(|p| p.to_string_lossy().into_owned()).collect::<Vec<_>>(),
            "aoc_imgs": staged_aoc_imgs.iter().map(|p| p.to_string_lossy().into_owned()).collect::<Vec<_>>(),
            "prebaked_shaders_loaded": has_prebaked_shaders,
            "control_nacp": control_nacp,
            "out_prep_result_json": prep_result_json.to_string_lossy(),
        });
        fs::write(&prep_spec_path, serde_json::to_string_pretty(&prep_spec)? + "\n")?;

        let fin_ctx = CanonicalFinalizeContext {
            title_id: tid.clone(),
            game_name: game_name.clone(),
            version: extracted.version.clone(),
            is_switch2,
            game_dir: game_dir.to_string_lossy().into_owned(),
            dm_dir: dm_dir.to_string_lossy().into_owned(),
            patched_dir: staged_patched.to_string_lossy().into_owned(),
            fw_dir: fw_dir.to_string_lossy().into_owned(),
            fw_relpath: fw_relpath.clone(),
            fw_bin: fw_bin.to_string_lossy().into_owned(),
            storage_mode_used: extracted.storage_mode_used.clone(),
            nx_archive_path: if is_nx_file(base_p) {
                Some(base_p.to_string_lossy().into_owned())
            } else {
                None
            },
            nx_archive_relpath: extracted.nx_archive_relpath.clone(),
            nx_active_version: extracted.nx_active_version,
            nx_available_versions: extracted.nx_available_versions.clone(),
            dlc_count: extracted.dlc_count,
            prebaked_shaders_loaded: has_prebaked_shaders,
            prebaked_ios_shader_rel,
            prebaked_nxcs_rel,
            expected_lc_uuid,
            expected_signed_sha256,
            p12_path: spec.p12_path.clone(),
            p12_password: spec.p12_password.clone(),
            host_team_id: spec.host_team_id.clone(),
            existing_last_played,
            prep_result_json: prep_result_json.to_string_lossy().into_owned(),
            prep_work_dir: prep_work_dir.to_string_lossy().into_owned(),
            bundled_profiles_path: spec.bundled_profiles_path.clone(),
        };
        fs::write(&fin_ctx_path, serde_json::to_string_pretty(&fin_ctx)? + "\n")?;

        // Clean up temporary extraction work_dir (we already moved ExeFS into prep_work_dir).
        _work_guard.1 = true;

        let res = BuildCartridgeResult {
            title_id: tid,
            name: game_name,
            version: extracted.version,
            build_id: String::new(),
            is_switch2,
            game_dir: game_dir.to_string_lossy().into_owned(),
            framework_binary: fw_bin.to_string_lossy().into_owned(),
            signed_mode: "pending".to_string(),
            storage_mode_used: extracted.storage_mode_used,
            shader_count: 0,
            shader_job_zip: String::new(),
            nx_archive_relpath: extracted.nx_archive_relpath,
            nx_active_version: extracted.nx_active_version,
            nx_available_versions: extracted.nx_available_versions,
            dlc_count: extracted.dlc_count,
            prebaked_shaders_loaded: has_prebaked_shaders,
            needs_python_canonical_prep: true,
            canonical_prep_spec_json: Some(prep_spec_path.to_string_lossy().into_owned()),
        };
        let out_res_p = Path::new(&spec.out_result_json);
        if let Some(p) = out_res_p.parent() {
            fs::create_dir_all(p)?;
        }
        fs::write(out_res_p, serde_json::to_string_pretty(&res)? + "\n")?;
        progress("Staged for canonical NX18 preparation", 0.50);
        return Ok(res);
    }

    // 2. Rewrite ARM64 NSO modules (when not loaded from prebaked payload)
    let mut cached_main_image: Option<Vec<u8>> = None;
    let may_need_local_shader_split = !prebaked_ver_info
        .as_ref()
        .map(|v| v.has_ios_shaders && !chain_ver.is_empty())
        .unwrap_or(false);
    if !used_prebaked_patched {
        fs::create_dir_all(&patched_dir)?;
        fs::create_dir_all(&dm_dir)?;
        let threads = crate::par::default_threads().min(4);
        let total_mods = extracted.modules.len();
        progress(
            &format!("Rewriting ARM64 modules · 0 / {total_mods}"),
            0.40,
        );
        let mut rewrite_results: Vec<(String, RewriteResult, Option<Vec<u8>>)> =
            Vec::with_capacity(total_mods);
        let mut done_mods = 0usize;
        for chunk in extracted.modules.chunks(threads.max(1)) {
            let chunk_res: Vec<(String, RewriteResult, Option<Vec<u8>>)> =
                crate::par::par_try_map(chunk, threads, |_, mod_name| -> Result<_> {
                    let src_mod = extracted.exefs_dir.join(mod_name);
                    let raw = fs::read(&src_mod)
                        .with_context(|| format!("read {}", src_mod.display()))?;
                    let loaded = load_nso_or_nro(&raw, mod_name)?;
                    let saved_main = if mod_name == "main" && may_need_local_shader_split {
                        Some(loaded.image.clone())
                    } else {
                        None
                    };
                    let rr = rewrite_loaded_module(
                        loaded,
                        &patched_dir,
                        mod_name,
                        &tid,
                        bundled.as_ref(),
                    )?;
                    // Copy *.gates.tsv before *.gates.bin so loader.c accepts the fast binary table.
                    for ext in [
                        "fixups.tsv",
                        "gates.tsv",
                        "gates.bin",
                        "cuts.tsv",
                        "obs.tsv",
                        "changed.tsv",
                    ] {
                        let src = patched_dir.join(format!("{mod_name}.{ext}"));
                        if src.is_file() {
                            fs::copy(&src, dm_dir.join(format!("{mod_name}.{ext}")))?;
                        }
                    }
                    Ok((mod_name.clone(), rr, saved_main))
                })?;
            done_mods += chunk_res.len();
            let last_name = chunk_res.last().map(|(n, _, _)| n.as_str()).unwrap_or("");
            let frac = 0.40 + 0.20 * (done_mods as f64 / total_mods.max(1) as f64);
            progress(
                &format!("Rewriting ARM64 modules · {done_mods} / {total_mods} ({last_name})"),
                frac,
            );
            rewrite_results.extend(chunk_res);
        }
        for (mod_name, rr, saved_main) in rewrite_results {
            if mod_name == "main" {
                main_build_id = rr.build_id.clone();
            }
            if rr.is_ounce_sdk {
                any_ounce = true;
            }
            if saved_main.is_some() {
                cached_main_image = saved_main;
            }
            if main_build_id.is_empty() {
                main_build_id = rr.build_id;
            }
        }
    }

    // 2b. Collect & rewrite registered NRO dynamic modules (.nrr -> .nro/.snro/.nro.zs/.nrolz)
    let mut collected_nros: Vec<CollectedNro> = Vec::new();
    if !used_prebaked_patched || !patched_dir.join("nro.tsv").is_file() {
        progress("Scanning & rewriting NRO dynamic modules", 0.62);
        let mut all_nro_scan_imgs = Vec::with_capacity(1 + staged_prog_imgs.len() + staged_aoc_imgs.len());
        all_nro_scan_imgs.push(final_romfs.clone());
        all_nro_scan_imgs.extend(staged_prog_imgs.iter().cloned());
        all_nro_scan_imgs.extend(staged_aoc_imgs.iter().cloned());
        let nro_out = collect_and_rewrite_nros(
            &all_nro_scan_imgs,
            &patched_dir,
            &dm_dir,
            &tid,
            bundled.as_ref(),
        )?;
        collected_nros = nro_out.rewritten_nros;
    }

    let is_registered_game = bundled
        .as_ref()
        .and_then(|bp| bp.games.get(&tid))
        .is_some();
    let bundled_sw2 = bundled
        .as_ref()
        .and_then(|bp| bp.games.get(&tid))
        .and_then(|g| g.profile.get("sw2_mode"))
        .and_then(|v| v.as_i64())
        .map(|v| v != 0)
        .unwrap_or(false);
    let profile_sw2 = profile_val
        .get("sw2_mode")
        .and_then(|v| v.as_i64())
        .map(|v| v != 0)
        .unwrap_or(false);
    let is_switch2 =
        tid.starts_with("04") || any_ounce || bundled_sw2 || profile_sw2 || extracted.is_switch2_hint;

    let has_valid_runtime_profile = dm_dir.join("profile.json").is_file()
        && profile_val
            .get("mem_reserve")
            .and_then(|v| v.as_u64())
            .unwrap_or(0)
            > 0;
    if !has_valid_runtime_profile {
        let npdm_sysres = read_npdm_sys_resource(&extracted.exefs_dir);
        profile_val = write_profile_and_launcher_with_sysres(
            &dm_dir,
            &tid,
            &game_name,
            extracted.program_id,
            &active_modules,
            is_switch2,
            bundled.as_ref(),
            npdm_sysres,
        )?;
    }
    if !(used_prebaked_patched && has_valid_runtime_profile) {
        apply_computed_mem_used(
            &dm_dir,
            &mut profile_val,
            &patched_dir,
            &active_modules,
            is_registered_game,
        )?;
    }
    stage_bundled_pso_seed(&tid, &dm_dir, spec.bundled_profiles_path.as_deref());

    // 3. Emit arm64-apple-ios MH_DYLIB cartridge framework
    progress("Assembling iOS cartridge framework", 0.65);
    let cart_spec = CartridgeSpec {
        patched_dir: patched_dir
            .to_str()
            .ok_or_else(|| anyhow!("non-UTF8 patched_dir"))?
            .to_string(),
        modules: active_modules.clone(),
        tag: String::new(),
        jit_path: prebaked_jit_file
            .as_ref()
            .and_then(|p| p.to_str())
            .map(str::to_string),
        install_name: format!("@rpath/{fw_relpath}"),
        out_dylib_path: fw_bin
            .to_str()
            .ok_or_else(|| anyhow!("non-UTF8 framework binary path"))?
            .to_string(),
        min_ios: "27.2".to_string(),
    };
    emit_cartridge_dylib(&cart_spec)?;
    write_framework_plist(&fw_dir, &tid, &extracted.version)?;

    // 4. Code-sign cartridge framework binary:
    //    Priority 1: Embedded public team signature envelope (`nx18/versions/<vk>/signatures/<TEAM>.nxcs`)
    //                verified cryptographically (LC_UUID, signed_sha256, CodeDirectory pages & bundle seals)
    //    Priority 2: Local PKCS#12 (.p12) CMS signing
    //    Priority 3: Ad-hoc signature (CS_ADHOC)
    progress("Signing cartridge binary", 0.72);
    let bundle_id = format!("com.nx18.cartridge.{tid}");
    let mut signed_mode: Option<String> = None;

    if let Some(team_id) = spec
        .host_team_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.to_ascii_uppercase())
    {
        if let (Some((nx, manifest_opt)), Some(ref vk)) =
            (nx_payload_handle.as_ref(), active_ver_key.as_ref())
        {
            let rel_nxcs = format!("nx18/versions/{vk}/signatures/{team_id}.nxcs");
            if let Some((false, sig_fid)) = nx.find_path(nx.extra_root, &rel_nxcs) {
                match nx.read_file(sig_fid, false) {
                    Ok(nxcs_bytes) => {
                        let sig_entry = manifest_opt
                            .as_ref()
                            .and_then(|m| m.versions.get(vk.as_str()))
                            .and_then(|vi| vi.ios_signatures.get(&team_id));
                        let verify = NxcsVerifySpec {
                            expected_team_id: Some(team_id.as_str()),
                            expected_lc_uuid: sig_entry
                                .map(|e| e.lc_uuid.as_str())
                                .filter(|s| !s.is_empty()),
                            expected_signed_sha256: sig_entry
                                .map(|e| e.signed_sha256.as_str())
                                .filter(|s| !s.is_empty()),
                        };
                        match apply_nxcspat2_to_framework(&nxcs_bytes, &fw_dir, &verify) {
                            Ok(mode) => {
                                signed_mode = Some(mode);
                            }
                            Err(e) => {
                                eprintln!(
                                    "[nx] embedded {team_id}.nxcs rejected ({e:#}); falling back to local signing"
                                );
                            }
                        }
                    }
                    Err(e) => {
                        eprintln!(
                            "[nx] failed reading embedded {rel_nxcs} ({e:#}); falling back to local signing"
                        );
                    }
                }
            }
        }
    }

    let signed_mode = if let Some(m) = signed_mode {
        m
    } else {
        let p12_opt = spec
            .p12_path
            .as_deref()
            .filter(|s| !s.is_empty())
            .map(Path::new)
            .filter(|p| p.is_file());
        if let Some(p12_p) = p12_opt {
            let p12_bytes = fs::read(p12_p).context("read signing certificate")?;
            sign_macho_in_place(&fw_bin, Some(&p12_bytes), &spec.p12_password, None, &bundle_id)?;
            "cms-p12".to_string()
        } else {
            sign_macho_in_place(&fw_bin, None, "", None, &bundle_id)?;
            "adhoc".to_string()
        }
    };

    // 5. Shaders: fast-path extract prebaked msl_ios/b-<DMSH_CHAIN>.img whenever available & chain matches
    //    (decoupled from used_prebaked_patched so prebaked shaders still load even if NSOs were rewritten locally).
    let mut prebaked_shaders_loaded = false;
    let mut shader_count = 0usize;
    let mut shader_job_zip_str = String::new();
    let shader_job_zip = game_dir.join("shader_job.zip");

    if let (Some((nx, _)), Some(ref vk), Some(ref vinfo)) = (
        nx_payload_handle.as_ref(),
        active_ver_key.as_ref(),
        prebaked_ver_info.as_ref(),
    ) {
        if vinfo.has_ios_shaders && !chain_ver.is_empty() {
            let msl_img_name = format!("b-{chain_ver}.img");
            let rel_msl = format!("nx18/versions/{vk}/msl_ios/{msl_img_name}");
            if let Some((false, msl_fid)) = nx.find_path(nx.extra_root, &rel_msl) {
                progress("Extracting prebaked iOS shaders from .nx", 0.85);
                let dst_img = msl_dir.join(&msl_img_name);
                nx.extract_file_to_path(msl_fid, &dst_img)?;
                prebaked_shaders_loaded = true;
                let map_path = dm_dir.join("shader_map.tsv");
                if !map_path.is_file() {
                    let rel_profile = format!("nx18/versions/{vk}/profile");
                    if let Some((true, prof_dir_idx)) = nx.find_path(nx.extra_root, &rel_profile) {
                        let prof_pre = work_dir.join("profile_shaders_prebaked");
                        if nx.extract_subtree(prof_dir_idx, &prof_pre).is_ok() {
                            if let Ok(rd) = fs::read_dir(&prof_pre) {
                                for ent in rd.flatten() {
                                    let p = ent.path();
                                    if !p.is_file() {
                                        continue;
                                    }
                                    let Some(fname) = p.file_name().and_then(|s| s.to_str()) else {
                                        continue;
                                    };
                                    if fname == ".DS_Store" || fname.starts_with("._") {
                                        continue;
                                    }
                                    let is_shader_tsv = fname.starts_with("shader")
                                        && (fname.ends_with(".tsv") || fname.ends_with(".tsv.gz"));
                                    if is_shader_tsv && !dm_dir.join(fname).is_file() {
                                        let _ = fs::copy(&p, dm_dir.join(fname));
                                    }
                                }
                            }
                        }
                    }
                }
                shader_count = count_shader_map_rows(&map_path);
            }
        }
    }

    if !prebaked_shaders_loaded {
        // Fallback: Split NVN1/NVN2 shaders in parallel & pack shader_job.zip
        progress("Extracting NVN shaders from RomFS & ExeFS", 0.78);
        let raw_shaders_dir = work_dir.join("raw_shaders");
        let map_path = dm_dir.join("shader_map.tsv");
        let facts_path = dm_dir.join("shader_facts.tsv");
        let pairs_path = dm_dir.join("shader_pairs.tsv");

        let key_skip_off = profile_val
            .get("shader_key_skip_off")
            .and_then(|v| v.as_u64())
            .unwrap_or(0) as usize;
        let key_skip_len = profile_val
            .get("shader_key_skip_len")
            .and_then(|v| v.as_u64())
            .unwrap_or(0) as usize;

        let exefs_main = extracted.exefs_dir.join("main");
        if cached_main_image.is_none() && exefs_main.is_file() {
            let raw = fs::read(&exefs_main)
                .with_context(|| format!("read {}", exefs_main.display()))?;
            let img_bytes = if raw.len() >= 4 && &raw[0..4] == b"NSO0" {
                load_nso_or_nro(&raw, "main")?.image
            } else {
                raw
            };
            cached_main_image = Some(img_bytes);
        }
        let mut module_images: Vec<(&str, &[u8])> = Vec::with_capacity(1 + collected_nros.len());
        if let Some(ref main_img) = cached_main_image {
            module_images.push(("main", main_img.as_slice()));
        }
        for nro in &collected_nros {
            module_images.push((nro.name.as_str(), nro.body.as_slice()));
        }

        let mut primary_shader_imgs = Vec::with_capacity(1 + staged_aoc_imgs.len());
        primary_shader_imgs.push(final_romfs.clone());
        primary_shader_imgs.extend(staged_aoc_imgs.iter().cloned());

        let split = crate::shader_split_rs::split_shaders_from_sources_with_progress(
            &primary_shader_imgs,
            &staged_prog_imgs,
            is_switch2,
            &module_images,
            &raw_shaders_dir,
            &map_path,
            &facts_path,
            &pairs_path,
            (key_skip_off, key_skip_len),
            |step, sub_f| {
                progress(step, 0.78 + 0.13 * sub_f.clamp(0.0, 1.0));
            },
        )?;
        shader_count = split.shader_count;

        // 6. Pack shader_job.zip matching Worker 3's split_cloud_worker.py
        progress("Packing shader_job.zip", 0.92);
        let mut zip_entries: Vec<(String, Vec<u8>)> = Vec::new();
        let job_meta = serde_json::json!({
            "title_id": tid,
            "name": game_name,
            "is_switch2": is_switch2,
        });
        zip_entries.push((
            "job_meta.json".to_string(),
            serde_json::to_vec_pretty(&job_meta)?,
        ));

        let game_tsv_text = bundled
            .as_ref()
            .and_then(|bp| bp.games.get(&tid))
            .map(|g| g.game_tsv.clone())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                synthesize_game_tsv(&tid, &game_name, &active_modules, is_switch2)
            });
        zip_entries.push((format!("profile/{tid}/game.tsv"), game_tsv_text.into_bytes()));
        zip_entries.push((
            format!("profile/{tid}/shader_map.tsv"),
            fs::read(&map_path)?,
        ));
        zip_entries.push((
            format!("profile/{tid}/shader_facts.tsv"),
            fs::read(&facts_path)?,
        ));
        zip_entries.push((
            format!("profile/{tid}/shader_pairs.tsv"),
            fs::read(&pairs_path)?,
        ));

        let mut zip_files: Vec<(String, PathBuf)> = Vec::new();
        for pkg_name in &split.packages {
            let p = raw_shaders_dir.join(pkg_name);
            if p.is_file() {
                zip_files.push((format!("raw_shaders/{pkg_name}"), p));
            }
        }
        write_shader_job_zip(&shader_job_zip, &zip_entries, &zip_files)?;
        shader_job_zip_str = shader_job_zip.to_string_lossy().into_owned();
    }

    // 7. Write cartridge.json and out_result_json
    progress("Writing cartridge metadata", 0.97);
    let installed_at = iso8601_utc_now();
    let cart_meta = serde_json::json!({
        "schema": 1,
        "title_id": tid,
        "name": game_name,
        "version": extracted.version,
        "build_id": main_build_id,
        "is_switch2": is_switch2,
        "framework_relpath": fw_relpath,
        "signed_mode": signed_mode,
        "romfs_relpath": "romfs.img",
        "msl_relpath": "msl",
        "pso_relpath": null,
        "storage_mode": extracted.storage_mode_used,
        "nx_archive_relpath": extracted.nx_archive_relpath,
        "nx_active_version": extracted.nx_active_version,
        "nx_available_versions": extracted.nx_available_versions,
        "dlc_count": extracted.dlc_count,
        "prebaked_shaders_loaded": prebaked_shaders_loaded,
        "last_played": existing_last_played,
        "installed_at": installed_at,
    });
    fs::write(
        game_dir.join("cartridge.json"),
        serde_json::to_string_pretty(&cart_meta)? + "\n",
    )?;

    let res = BuildCartridgeResult {
        title_id: tid,
        name: game_name,
        version: extracted.version,
        build_id: main_build_id,
        is_switch2,
        game_dir: game_dir.to_string_lossy().into_owned(),
        framework_binary: fw_bin.to_string_lossy().into_owned(),
        signed_mode,
        storage_mode_used: extracted.storage_mode_used,
        shader_count,
        shader_job_zip: shader_job_zip_str,
        nx_archive_relpath: extracted.nx_archive_relpath,
        nx_active_version: extracted.nx_active_version,
        nx_available_versions: extracted.nx_available_versions,
        dlc_count: extracted.dlc_count,
        prebaked_shaders_loaded,
        needs_python_canonical_prep: false,
        canonical_prep_spec_json: None,
    };
    let out_res_p = Path::new(&spec.out_result_json);
    if let Some(p) = out_res_p.parent() {
        fs::create_dir_all(p)?;
    }
    fs::write(out_res_p, serde_json::to_string_pretty(&res)? + "\n")?;
    progress("Complete", 1.0);
    Ok(res)
}

pub fn finalize_prepared_cartridge<F>(
    spec: &FinalizeCartridgeSpec,
    mut progress: F,
) -> Result<BuildCartridgeResult>
where
    F: FnMut(&str, f64),
{
    let prep_spec_path = Path::new(&spec.canonical_prep_spec_json);
    let prep_work_dir = prep_spec_path
        .parent()
        .ok_or_else(|| anyhow!("invalid canonical_prep_spec_json path"))?;
    let ctx_path = prep_work_dir.join("finalize_context.json");
    let ctx_txt = fs::read_to_string(&ctx_path)
        .with_context(|| format!("read {}", ctx_path.display()))?;
    let ctx: CanonicalFinalizeContext = serde_json::from_str(&ctx_txt)
        .with_context(|| format!("parse {}", ctx_path.display()))?;

    let prep_res_txt = fs::read_to_string(&ctx.prep_result_json)
        .with_context(|| format!("read {}", ctx.prep_result_json))?;
    let prep_res: serde_json::Value = serde_json::from_str(&prep_res_txt)
        .with_context(|| format!("parse {}", ctx.prep_result_json))?;

    let game_dir = PathBuf::from(&ctx.game_dir);
    let dm_dir = PathBuf::from(&ctx.dm_dir);
    let patched_dir = PathBuf::from(&ctx.patched_dir);
    let fw_dir = PathBuf::from(&ctx.fw_dir);
    let fw_bin = PathBuf::from(&ctx.fw_bin);
    let msl_dir = game_dir.join("msl");
    fs::create_dir_all(&fw_dir)?;
    fs::create_dir_all(&msl_dir)?;

    let active_modules: Vec<String> = prep_res["modules"]
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    if active_modules.is_empty() {
        bail!("canonical prep produced no active modules");
    }
    let main_build_id = prep_res["build_id"].as_str().unwrap_or("").to_string();
    let mut shader_count = prep_res["shader_count"].as_u64().unwrap_or(0) as usize;
    let shader_job_zip_str = prep_res["shader_job_zip"]
        .as_str()
        .unwrap_or("")
        .to_string();

    // Emit arm64-apple-ios MH_DYLIB cartridge framework
    progress("Assembling iOS cartridge framework", 0.65);
    let cart_spec = CartridgeSpec {
        patched_dir: patched_dir
            .to_str()
            .ok_or_else(|| anyhow!("non-UTF8 patched_dir"))?
            .to_string(),
        modules: active_modules,
        tag: String::new(),
        jit_path: None,
        install_name: format!("@rpath/{}", ctx.fw_relpath),
        out_dylib_path: fw_bin
            .to_str()
            .ok_or_else(|| anyhow!("non-UTF8 framework binary path"))?
            .to_string(),
        min_ios: "27.2".to_string(),
    };
    emit_cartridge_dylib(&cart_spec)?;
    write_framework_plist(&fw_dir, &ctx.title_id, &ctx.version)?;

    // Code-sign (.nxcs -> .p12 -> ad-hoc)
    progress("Signing cartridge binary", 0.78);
    let bundle_id = format!("com.nx18.cartridge.{}", ctx.title_id);
    let mut signed_mode: Option<String> = None;
    let nx_open = ctx
        .nx_archive_path
        .as_deref()
        .map(Path::new)
        .filter(|p| p.is_file())
        .and_then(|p| NxArchive::open(p).ok());

    if let (Some(nx), Some(ref rel_nxcs)) = (nx_open.as_ref(), ctx.prebaked_nxcs_rel.as_ref()) {
        if let Some((false, sig_fid)) = nx.find_path(nx.extra_root, rel_nxcs) {
            if let Ok(nxcs_bytes) = nx.read_file(sig_fid, false) {
                let team_upper = ctx
                    .host_team_id
                    .as_deref()
                    .map(|s| s.trim().to_ascii_uppercase());
                let verify = NxcsVerifySpec {
                    expected_team_id: team_upper.as_deref().filter(|s| !s.is_empty()),
                    expected_lc_uuid: ctx.expected_lc_uuid.as_deref().filter(|s| !s.is_empty()),
                    expected_signed_sha256: ctx
                        .expected_signed_sha256
                        .as_deref()
                        .filter(|s| !s.is_empty()),
                };
                if let Ok(mode) = apply_nxcspat2_to_framework(&nxcs_bytes, &fw_dir, &verify) {
                    signed_mode = Some(mode);
                }
            }
        }
    }

    let signed_mode = if let Some(m) = signed_mode {
        m
    } else if let Some(p12_p) = ctx
        .p12_path
        .as_deref()
        .filter(|s| !s.is_empty())
        .map(Path::new)
        .filter(|p| p.is_file())
    {
        let p12_bytes = fs::read(p12_p).context("read signing certificate")?;
        sign_macho_in_place(&fw_bin, Some(&p12_bytes), &ctx.p12_password, None, &bundle_id)?;
        "cms-p12".to_string()
    } else {
        sign_macho_in_place(&fw_bin, None, "", None, &bundle_id)?;
        "adhoc".to_string()
    };

    // Extract prebaked iOS shaders if present in backing .nx
    let mut prebaked_shaders_loaded = false;
    if let (Some(nx), Some(ref rel_msl)) =
        (nx_open.as_ref(), ctx.prebaked_ios_shader_rel.as_ref())
    {
        if let Some((false, msl_fid)) = nx.find_path(nx.extra_root, rel_msl) {
            progress("Extracting prebaked iOS shaders from .nx", 0.88);
            let msl_img_name = format!("b-{}.img", current_dmsh_chain());
            nx.extract_file_to_path(msl_fid, &msl_dir.join(&msl_img_name))?;
            prebaked_shaders_loaded = true;
            let map_path = dm_dir.join("shader_map.tsv");
            if shader_count == 0 {
                shader_count = count_shader_map_rows(&map_path);
            }
        }
    }

    stage_bundled_pso_seed(
        &ctx.title_id,
        Path::new(&ctx.dm_dir),
        ctx.bundled_profiles_path.as_deref(),
    );

    // Write cartridge.json and out_result_json
    progress("Writing cartridge metadata", 0.96);
    let installed_at = iso8601_utc_now();
    let cart_meta = serde_json::json!({
        "schema": 1,
        "title_id": ctx.title_id,
        "name": ctx.game_name,
        "version": ctx.version,
        "build_id": main_build_id,
        "is_switch2": ctx.is_switch2,
        "framework_relpath": ctx.fw_relpath,
        "signed_mode": signed_mode,
        "romfs_relpath": "romfs.img",
        "msl_relpath": "msl",
        "pso_relpath": null,
        "storage_mode": ctx.storage_mode_used,
        "nx_archive_relpath": ctx.nx_archive_relpath,
        "nx_active_version": ctx.nx_active_version,
        "nx_available_versions": ctx.nx_available_versions,
        "dlc_count": ctx.dlc_count,
        "prebaked_shaders_loaded": prebaked_shaders_loaded,
        "last_played": ctx.existing_last_played,
        "installed_at": installed_at,
    });
    fs::write(
        game_dir.join("cartridge.json"),
        serde_json::to_string_pretty(&cart_meta)? + "\n",
    )?;

    let res = BuildCartridgeResult {
        title_id: ctx.title_id,
        name: ctx.game_name,
        version: ctx.version,
        build_id: main_build_id,
        is_switch2: ctx.is_switch2,
        game_dir: ctx.game_dir,
        framework_binary: ctx.fw_bin,
        signed_mode,
        storage_mode_used: ctx.storage_mode_used,
        shader_count,
        shader_job_zip: shader_job_zip_str,
        nx_archive_relpath: ctx.nx_archive_relpath,
        nx_active_version: ctx.nx_active_version,
        nx_available_versions: ctx.nx_available_versions,
        dlc_count: ctx.dlc_count,
        prebaked_shaders_loaded,
        needs_python_canonical_prep: false,
        canonical_prep_spec_json: None,
    };
    let out_res_p = Path::new(&spec.out_result_json);
    if let Some(p) = out_res_p.parent() {
        fs::create_dir_all(p)?;
    }
    fs::write(out_res_p, serde_json::to_string_pretty(&res)? + "\n")?;

    // Clean up staged canonical prep work folder
    let _ = fs::remove_dir_all(&ctx.prep_work_dir);
    progress("Complete", 1.0);
    Ok(res)
}

pub fn cmd_finalize_prepared_cartridge(spec_json_path: &Path) -> Result<BuildCartridgeResult> {
    let text = fs::read_to_string(spec_json_path)
        .with_context(|| format!("read spec {}", spec_json_path.display()))?;
    let spec: FinalizeCartridgeSpec = serde_json::from_str(&text)
        .with_context(|| format!("parse spec {}", spec_json_path.display()))?;
    finalize_prepared_cartridge(&spec, |_, _| {})
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nso_rewrite::rewrite_module;
    use crate::nso_rewrite::test_helpers::build_nso0;
    use crate::nx_archive::test_helpers::{
        build_encrypted_nca3, build_pfs0, build_switch_romfs,
    };
    use crate::shader_split_rs::test_helpers::build_synthetic_bnsh;

    #[test]
    fn end_to_end_build_cartridge_from_archive() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_on_device_e2e_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x33u8; 32];
        let kak_app_00 = [0x44u8; 16];
        let ctr_key = [0x66u8; 16];
        let tid = 0x0100_ABCD_EF01_0000u64;

        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        // Synthetic main NSO with real ARM64 instructions (svc + x18 + tpidr)
        let mut text = vec![0u8; 0x1000];
        let insns: [u32; 4] = [0xD400_04E1, 0xD53B_D040, 0xF940_0640, 0xD503_201F];
        for (i, w) in insns.iter().enumerate() {
            text[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);

        let bnsh = build_synthetic_bnsh();
        let romfs = build_switch_romfs(&[("test.bfsha", &bnsh)]);
        let prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );

        let mut nacp = vec![0u8; 0x4000];
        nacp[0..11].copy_from_slice(b"E2E Builder");
        nacp[0x3060..0x3065].copy_from_slice(b"2.0.1");
        let ctrl_romfs = build_switch_romfs(&[
            ("control.nacp", &nacp),
            ("icon_AmericanEnglish.dat", b"\xFF\xD8\xFF\xE0ICON"),
        ]);
        let ctrl_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            2,
            tid,
            None,
            Some(&ctrl_romfs),
        );

        let nsp_path = dir.join("e2e.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca), ("ctrl.nca", &ctrl_nca)])).unwrap();

        let games_root = dir.join("Games");
        let out_res = dir.join("result.json");
        let spec = BuildCartridgeSpec {
            base_path: nsp_path.to_string_lossy().into_owned(),
            update_path: None,
            dlc_paths: vec![],
            prod_keys_path: keys_path.to_string_lossy().into_owned(),
            bundled_profiles_path: None,
            games_root_dir: games_root.to_string_lossy().into_owned(),
            storage_mode: "romfs_img".to_string(),
            nx_archive_path: None,
            nx_title_id: None,
            nx_version: None,
            p12_path: None,
            p12_password: String::new(),
            host_team_id: None,
            out_result_json: out_res.to_string_lossy().into_owned(),
            prefer_python_canonical_prep: false,
        };

        let mut stages = Vec::new();
        let res = build_cartridge_from_archive(&spec, |st, f| {
            stages.push((st.to_string(), f));
        })
        .unwrap();

        assert_eq!(res.title_id, "0100ABCDEF010000");
        assert_eq!(res.name, "E2E Builder");
        assert_eq!(res.version, "2.0.1");
        assert_eq!(res.signed_mode, "adhoc");
        assert_eq!(res.storage_mode_used, "romfs_img");
        assert_eq!(res.shader_count, 3);
        assert!(stages.len() >= 6);
        assert!(Path::new(&res.framework_binary).is_file());
        assert!(Path::new(&res.shader_job_zip).is_file());
        assert!(Path::new(&res.game_dir).join("cartridge.json").is_file());
        assert!(Path::new(&res.game_dir).join("dm/profile.json").is_file());
        assert!(Path::new(&res.game_dir).join("dm/launcher.json").is_file());
        assert!(Path::new(&res.game_dir).join("dm/main.gates.bin").is_file());
        assert!(Path::new(&res.game_dir).join("art/icon.jpg").is_file());
        assert!(out_res.is_file());

        // Check shader_job.zip contains required entries
        let zip_bytes = fs::read(&res.shader_job_zip).unwrap();
        let zip_str = String::from_utf8_lossy(&zip_bytes);
        assert!(zip_str.contains("job_meta.json"));
        assert!(zip_str.contains("profile/0100ABCDEF010000/game.tsv"));
        assert!(zip_str.contains("profile/0100ABCDEF010000/shader_map.tsv"));
        assert!(zip_str.contains("raw_shaders/vs_romfs.bin"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn end_to_end_nsp_update_dlc_to_nx_virtual_cartridge_and_version_switch() {
        use crate::nx_format::{
            convert_archives_to_nx, inspect_nx_archive, ConvertToNxSpec, NxArchive,
        };
        use crate::romfs_img::RomfsImage;

        let dir = std::env::temp_dir().join(format!(
            "nx18_nx_virtual_e2e_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let archives_dir = dir.join("Archives");
        let games_root = dir.join("Games");
        fs::create_dir_all(&archives_dir).unwrap();
        fs::create_dir_all(&games_root).unwrap();

        let header_key = [0x21u8; 32];
        let kak_app_00 = [0x32u8; 16];
        let ctr_key = [0x43u8; 16];
        let tid = 0x0100_5555_6666_0000u64;
        let dlc_tid = tid + 0x1001; // AOC index 1

        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        // Shared 300 KiB payload so Base + Update deduplicate chunks!
        let shared_blob = vec![0x5Au8; 300_000];
        let bnsh = build_synthetic_bnsh();

        // Base NSP (v0, NACP 1.0.0)
        let mut base_text = vec![0u8; 0x1000];
        for (i, w) in [0xD400_04E1u32, 0xD53B_D040, 0xF940_0640, 0xD503_201F]
            .iter()
            .enumerate()
        {
            base_text[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        let base_nso = build_nso0(
            &base_text,
            &vec![0u8; 0x1000],
            &vec![0u8; 0x1000],
            0x1000,
            true,
        );
        let base_exefs = build_pfs0(&[("main", &base_nso)]);
        let base_romfs = build_switch_romfs(&[
            ("shared.bin", &shared_blob),
            ("version.txt", b"BASE_1_0_0"),
            ("test.bfsha", &bnsh),
        ]);
        let base_prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&base_exefs),
            Some(&base_romfs),
        );
        let mut base_nacp = vec![0u8; 0x4000];
        base_nacp[0..11].copy_from_slice(b"NX Virt E2E");
        base_nacp[0x200..0x209].copy_from_slice(b"NX Studio");
        base_nacp[0x3060..0x3065].copy_from_slice(b"1.0.0");
        let base_ctrl_romfs = build_switch_romfs(&[
            ("control.nacp", &base_nacp),
            ("icon_AmericanEnglish.dat", b"\xFF\xD8\xFF\xE0BASEICON"),
        ]);
        let base_ctrl_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            2,
            tid,
            None,
            Some(&base_ctrl_romfs),
        );
        let base_nsp = dir.join("base.nsp");
        fs::write(
            &base_nsp,
            build_pfs0(&[("prog.nca", &base_prog_nca), ("ctrl.nca", &base_ctrl_nca)]),
        )
        .unwrap();

        // Update NSP (v65536, NACP 1.1.0, overrides version.txt & keeps shared.bin)
        let mut upd_text = base_text.clone();
        upd_text[16..20].copy_from_slice(&0xD503_201Fu32.to_le_bytes());
        let upd_nso = build_nso0(
            &upd_text,
            &vec![1u8; 0x1000],
            &vec![0u8; 0x1000],
            0x1000,
            true,
        );
        let upd_exefs = build_pfs0(&[("main", &upd_nso)]);
        let upd_romfs = build_switch_romfs(&[("version.txt", b"UPDATE_1_1_0")]);
        let upd_prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&upd_exefs),
            Some(&upd_romfs),
        );
        let mut upd_nacp = base_nacp.clone();
        upd_nacp[0x3060..0x3065].copy_from_slice(b"1.1.0");
        let upd_ctrl_romfs = build_switch_romfs(&[
            ("control.nacp", &upd_nacp),
            ("icon_AmericanEnglish.dat", b"\xFF\xD8\xFF\xE0UPDICON"),
        ]);
        let upd_ctrl_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            2,
            tid,
            None,
            Some(&upd_ctrl_romfs),
        );
        let upd_nsp = dir.join("upd.nsp");
        fs::write(
            &upd_nsp,
            build_pfs0(&[("prog.nca", &upd_prog_nca), ("ctrl.nca", &upd_ctrl_nca)]),
        )
        .unwrap();

        // DLC NSP (Data NCA with addon tid = tid + 0x1001)
        let dlc_romfs = build_switch_romfs(&[("dlc_pack.txt", b"BONUS_DLC_CONTENT")]);
        let dlc_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            5, // PublicData
            dlc_tid,
            None,
            Some(&dlc_romfs),
        );
        let dlc_nsp = dir.join("dlc1.nsp");
        fs::write(&dlc_nsp, build_pfs0(&[("dlc.nca", &dlc_nca)])).unwrap();

        // 1. Convert Base + Update + DLC -> .nx
        let out_nx = archives_dir.join("game.nx");
        let conv_res_json = dir.join("conv_res.json");
        let conv_spec = ConvertToNxSpec {
            base_path: base_nsp.to_string_lossy().into_owned(),
            update_path: Some(upd_nsp.to_string_lossy().into_owned()),
            update_paths: Vec::new(),
            dlc_paths: vec![dlc_nsp.to_string_lossy().into_owned()],
            include_versions: None,
            include_dlc_ids: None,
            title_id: None,
            program_index: None,
            prod_keys_path: keys_path.to_string_lossy().into_owned(),
            compress_zstd: true,
            out_nx_path: out_nx.to_string_lossy().into_owned(),
            out_result_json: conv_res_json.to_string_lossy().into_owned(),
            extra_tree_dir: None,
        };
        let conv = convert_archives_to_nx(&conv_spec, |_, _| {}).unwrap();
        assert_eq!(conv.title_id, "0100555566660000");
        assert_eq!(conv.version_count, 2);
        assert_eq!(conv.dlc_count, 1);
        assert!(conv.dedup_saved_bytes >= 300_000, "expected shared chunks to deduplicate");

        // Validate generated .nx archive strictly (levels 1-4)
        let opened = NxArchive::open(&out_nx).unwrap();
        opened.verify_all().unwrap();
        let insp = inspect_nx_archive(&out_nx).unwrap();
        assert_eq!(insp.format_version, "0.2");
        assert_eq!(insp.applications.len(), 1);
        assert_eq!(insp.applications[0].versions.len(), 2);
        assert_eq!(insp.applications[0].dlcs.len(), 1);
        assert_eq!(insp.applications[0].dlcs[0].index, 1);
        assert_eq!(insp.applications[0].dlcs[0].addon_title_id, format!("{dlc_tid:016X}"));

        // 2. Build Virtual Cartridge from .nx with EMPTY prod_keys_path and storage_mode="nx_virtual"
        let build_res_json = dir.join("build_res.json");
        let build_spec = BuildCartridgeSpec {
            base_path: out_nx.to_string_lossy().into_owned(),
            update_path: None,
            dlc_paths: vec![],
            prod_keys_path: String::new(),
            bundled_profiles_path: None,
            games_root_dir: games_root.to_string_lossy().into_owned(),
            storage_mode: "nx_virtual".to_string(),
            nx_archive_path: None,
            nx_title_id: None,
            nx_version: None, // defaults to latest (v65536)
            p12_path: None,
            p12_password: String::new(),
            host_team_id: None,
            out_result_json: build_res_json.to_string_lossy().into_owned(),
            prefer_python_canonical_prep: false,
        };
        let built = build_cartridge_from_archive(&build_spec, |_, _| {}).unwrap();
        assert_eq!(built.title_id, "0100555566660000");
        assert_eq!(built.version, "1.1.0");
        assert_eq!(built.storage_mode_used, "nx_virtual");
        assert_eq!(built.nx_active_version, Some(65536));
        let avail_nums: Vec<u32> = built.nx_available_versions.iter().map(|v| v.version).collect();
        assert_eq!(avail_nums, vec![0, 65536]);
        assert_eq!(built.nx_available_versions[0].display_version, "1.0.0");
        assert_eq!(built.nx_available_versions[0].snapshot_type, "base");
        assert_eq!(built.nx_available_versions[1].display_version, "1.1.0");
        assert_eq!(built.nx_available_versions[1].snapshot_type, "update");
        assert!(built.nx_available_versions[0].logical_size > 0);
        assert_eq!(built.dlc_count, 1);
        assert_eq!(built.shader_count, 3);
        assert!(built.nx_archive_relpath.as_deref().unwrap().contains("game.nx"));
        assert!(Path::new(&built.shader_job_zip).is_file());

        // Verify DMROMFSN romfs.img and aoc/1.img
        let game_dir = PathBuf::from(&built.game_dir);
        let romfs_img = RomfsImage::open(&game_dir.join("romfs.img")).unwrap();
        assert_eq!(romfs_img.version, 4);
        assert_eq!(romfs_img.read_entry_by_name("version.txt").unwrap(), b"UPDATE_1_1_0");
        assert_eq!(romfs_img.read_entry_by_name("shared.bin").unwrap(), shared_blob);

        let aoc_img = RomfsImage::open(&game_dir.join("aoc/1.img")).unwrap();
        assert_eq!(aoc_img.version, 4);
        assert_eq!(aoc_img.read_entry_by_name("dlc_pack.txt").unwrap(), b"BONUS_DLC_CONTENT");

        // Seed stale artifacts that switch_nx_cartridge_version must clean up [RUST-3]
        fs::write(game_dir.join("msl/stale.metallib"), b"OLD").unwrap();
        fs::create_dir_all(game_dir.join("pso_archive")).unwrap();
        fs::write(game_dir.join("pso_archive/pb0_offline.mtl4"), b"OLD").unwrap();
        fs::write(game_dir.join("dm/subsdk9.fixups.tsv"), b"OLD").unwrap();

        // 3. Switch cartridge version to Base (v0) without re-copying .nx
        let switch_res_json = dir.join("switch_res.json");
        let switch_spec = SwitchNxVersionSpec {
            game_dir: built.game_dir.clone(),
            nx_version: 0,
            bundled_profiles_path: None,
            p12_path: None,
            p12_password: String::new(),
            host_team_id: None,
            out_result_json: switch_res_json.to_string_lossy().into_owned(),
            prefer_python_canonical_prep: false,
        };
        let switched = switch_nx_cartridge_version(&switch_spec, |_, _| {}).unwrap();
        assert_eq!(switched.nx_active_version, Some(0));
        assert_eq!(switched.version, "1.0.0");
        assert_eq!(switched.storage_mode_used, "nx_virtual");
        assert_eq!(switched.dlc_count, 1);
        assert!(!game_dir.join("msl/stale.metallib").exists());
        assert!(!game_dir.join("pso_archive").exists());
        assert!(!game_dir.join("dm/subsdk9.fixups.tsv").exists());

        let romfs_base = RomfsImage::open(&game_dir.join("romfs.img")).unwrap();
        assert_eq!(romfs_base.version, 4);
        assert_eq!(romfs_base.read_entry_by_name("version.txt").unwrap(), b"BASE_1_0_0");
        assert_eq!(romfs_base.read_entry_by_name("shared.bin").unwrap(), shared_blob);

        let cart_meta: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(game_dir.join("cartridge.json")).unwrap())
                .unwrap();
        assert_eq!(cart_meta["nx_active_version"], 0);
        assert_eq!(cart_meta["dlc_count"], 1);
        let avail_json = cart_meta["nx_available_versions"].as_array().unwrap();
        assert_eq!(avail_json.len(), 2);
        assert_eq!(avail_json[0]["version"], 0);
        assert_eq!(avail_json[0]["snapshot_type"], "base");
        assert_eq!(avail_json[1]["version"], 65536);
        assert_eq!(avail_json[1]["snapshot_type"], "update");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn non_nx_build_matches_patch_tid_and_extracts_dlc() {
        use crate::romfs_img::RomfsImage;

        let dir = std::env::temp_dir().join(format!(
            "nx18_non_nx_dlc_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x61u8; 32];
        let kak_app_00 = [0x62u8; 16];
        let ctr_key = [0x63u8; 16];
        let tid = 0x0100_3333_4444_0000u64;
        let patch_tid = tid | 0x800;
        let dlc_tid = tid + 0x1001;

        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &nso)]);
        let bnsh = build_synthetic_bnsh();
        let base_romfs = build_switch_romfs(&[("tag.txt", b"BASE"), ("s.bfsha", &bnsh)]);
        let upd_romfs = build_switch_romfs(&[("tag.txt", b"PATCH800"), ("s.bfsha", &bnsh)]);
        let dlc_romfs = build_switch_romfs(&[("addon.txt", b"DLC_NON_NX")]);

        let base_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 0, tid, Some(&exefs), Some(&base_romfs));
        let upd_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 0, patch_tid, Some(&exefs), Some(&upd_romfs));
        let dlc_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 5, dlc_tid, None, Some(&dlc_romfs));

        let base_nsp = dir.join("base.nsp");
        let upd_nsp = dir.join("upd.nsp");
        let dlc_nsp = dir.join("dlc1.nsp");
        fs::write(&base_nsp, build_pfs0(&[("prog.nca", &base_nca)])).unwrap();
        fs::write(&upd_nsp, build_pfs0(&[("prog.nca", &upd_nca)])).unwrap();
        fs::write(&dlc_nsp, build_pfs0(&[("dlc.nca", &dlc_nca)])).unwrap();

        let games_root = dir.join("Games");
        let out_res = dir.join("res.json");
        let spec = BuildCartridgeSpec {
            base_path: base_nsp.to_string_lossy().into_owned(),
            update_path: Some(upd_nsp.to_string_lossy().into_owned()),
            dlc_paths: vec![dlc_nsp.to_string_lossy().into_owned()],
            prod_keys_path: keys_path.to_string_lossy().into_owned(),
            bundled_profiles_path: None,
            games_root_dir: games_root.to_string_lossy().into_owned(),
            storage_mode: "romfs_img".to_string(),
            nx_archive_path: None,
            nx_title_id: None,
            nx_version: None,
            p12_path: None,
            p12_password: String::new(),
            host_team_id: None,
            out_result_json: out_res.to_string_lossy().into_owned(),
            prefer_python_canonical_prep: false,
        };
        let res = build_cartridge_from_archive(&spec, |_, _| {}).unwrap();
        assert_eq!(res.dlc_count, 1);
        let game_dir = PathBuf::from(&res.game_dir);
        let img = RomfsImage::open(&game_dir.join("romfs.img")).unwrap();
        assert_eq!(img.read_entry_by_name("tag.txt").unwrap(), b"PATCH800");
        let aoc = RomfsImage::open(&game_dir.join("aoc/1.img")).unwrap();
        assert_eq!(aoc.read_entry_by_name("addon.txt").unwrap(), b"DLC_NON_NX");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn build_cartridge_prebaked_fast_path_and_fallbacks() {
        use crate::nx_format::{
            convert_archives_to_nx, enrich_nx_archive, ConvertToNxSpec, EnrichNxSpec,
            NxPlayableManifest, NxPlayableVersionInfo,
        };
        use std::collections::BTreeMap;

        let dir = std::env::temp_dir().join(format!(
            "nx18_prebaked_e2e_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let archives_dir = dir.join("Archives");
        let games_root = dir.join("Games");
        fs::create_dir_all(&archives_dir).unwrap();
        fs::create_dir_all(&games_root).unwrap();

        let header_key = [0x91u8; 32];
        let kak_app_00 = [0x92u8; 16];
        let ctr_key = [0x93u8; 16];
        let tid = 0x0100_4444_7777_0000u64;
        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let mut text = vec![0u8; 0x1000];
        for (i, w) in [0xD400_04E1u32, 0xD53B_D040, 0xF940_0640, 0xD503_201F]
            .iter()
            .enumerate()
        {
            text[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let bnsh = build_synthetic_bnsh();
        let base_romfs = build_switch_romfs(&[("tag.txt", b"V0"), ("s.bfsha", &bnsh)]);
        let upd_romfs = build_switch_romfs(&[("tag.txt", b"V65536"), ("s.bfsha", &bnsh)]);
        let base_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 0, tid, Some(&exefs), Some(&base_romfs));
        let upd_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 0, tid, Some(&exefs), Some(&upd_romfs));
        let base_nsp = dir.join("base.nsp");
        let upd_nsp = dir.join("upd.nsp");
        fs::write(&base_nsp, build_pfs0(&[("prog.nca", &base_nca)])).unwrap();
        fs::write(&upd_nsp, build_pfs0(&[("prog.nca", &upd_nca)])).unwrap();

        let out_nx = archives_dir.join("baked.nx");
        convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: base_nsp.to_string_lossy().into_owned(),
                update_path: Some(upd_nsp.to_string_lossy().into_owned()),
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();

        // Pre-rewrite main NSO for v65536 and build extra payload directory
        let chain = current_dmsh_chain();
        assert!(!chain.is_empty());
        let pre_dir = dir.join("extra_bake");
        let v_patched = pre_dir.join("nx18/versions/v65536/patched");
        let v_profile = pre_dir.join("nx18/versions/v65536/profile");
        let v_msl_ios = pre_dir.join("nx18/versions/v65536/msl_ios");
        let media_dir = pre_dir.join("nx18/media");
        let controls_dir = media_dir.join("controls");
        let cheats_dir = pre_dir.join("nx18/cheats");
        let presets_dir = pre_dir.join("nx18/presets");
        let mods_romfs_dir = pre_dir.join("nx18/mods/sample_mod/romfs");
        for d in [&v_patched, &v_profile, &v_msl_ios, &controls_dir, &cheats_dir, &presets_dir, &mods_romfs_dir] {
            fs::create_dir_all(d).unwrap();
        }
        let nso_path = dir.join("main.nso");
        fs::write(&nso_path, &main_nso).unwrap();
        let rr = rewrite_module(&nso_path, &v_patched, "main", &format!("{tid:016X}"), None).unwrap();

        fs::write(
            v_profile.join("game.tsv"),
            synthesize_game_tsv(&format!("{tid:016X}"), "Prebaked Game", &["main".to_string()], false),
        )
        .unwrap();
        fs::write(
            v_profile.join("shader_map.tsv"),
            "vs\t0001\nfp\t0002\n",
        )
        .unwrap();
        fs::write(
            v_profile.join("runtime_profile.json"),
            serde_json::json!({
                "id": format!("{tid:016X}"),
                "name": "Prebaked Game",
                "program_id": tid,
                "modules": ["main"],
                "nmod": 1,
                "sw2_mode": 0
            })
            .to_string(),
        )
        .unwrap();
        let msl_img_name = format!("b-{chain}.img");
        let fake_msl_bytes = b"DMROMFS2_PREBAKED_IOS_SHADERS";
        fs::write(v_msl_ios.join(&msl_img_name), fake_msl_bytes).unwrap();
        fs::write(media_dir.join("art.jpg"), b"PREBAKED_ART").unwrap();
        fs::write(media_dir.join("manual.pdf"), b"%PDF-1.4").unwrap();
        fs::write(media_dir.join("art_focus.json"), b"{\"x\":0.5}").unwrap();
        fs::write(controls_dir.join("touch_layout.txt"), b"default").unwrap();
        fs::write(cheats_dir.join("TEST.txt"), b"[On]").unwrap();
        fs::write(presets_dir.join("defaults.json"), b"{\"launcher.DM_OPMODE\":\"0\"}").unwrap();
        fs::write(mods_romfs_dir.join("patch.bin"), b"MODDATA").unwrap();

        let man_ok = NxPlayableManifest {
            schema: 1,
            dmsh_chain: chain.to_string(),
            built_at: "2026-12-28T04:00:00Z".to_string(),
            default_version: Some("v65536".to_string()),
            versions: BTreeMap::from([(
                "v65536".to_string(),
                NxPlayableVersionInfo {
                    version: 65536,
                    build_id: rr.build_id.clone(),
                    modules: vec!["main".to_string()],
                    has_patched: true,
                    has_profile: true,
                    has_mac_shaders: false,
                    has_ios_shaders: true,
                    has_jit: false,
                    ios_signatures: BTreeMap::new(),
                },
            )]),
            media_files: vec!["art.jpg".to_string(), "manual.pdf".to_string()],
            cheat_files: vec!["TEST.txt".to_string()],
        };
        fs::write(
            pre_dir.join("nx18/manifest.json"),
            serde_json::to_vec_pretty(&man_ok).unwrap(),
        )
        .unwrap();

        enrich_nx_archive(
            &EnrichNxSpec {
                nx_path: out_nx.to_string_lossy().into_owned(),
                extra_tree_dir: Some(pre_dir.to_string_lossy().into_owned()),
                pso_seed_tsv_path: None,
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();

        // 1. Fast-path build at v65536
        let res_fast = build_cartridge_from_archive(
            &BuildCartridgeSpec {
                base_path: out_nx.to_string_lossy().into_owned(),
                update_path: None,
                dlc_paths: Vec::new(),
                prod_keys_path: String::new(),
                bundled_profiles_path: None,
                games_root_dir: games_root.to_string_lossy().into_owned(),
                storage_mode: "nx_virtual".to_string(),
                nx_archive_path: None,
                nx_title_id: None,
                nx_version: Some(65536),
                p12_path: None,
                p12_password: String::new(),
                host_team_id: None,
                out_result_json: dir.join("fast.json").to_string_lossy().into_owned(),
                prefer_python_canonical_prep: false,
            },
            |_, _| {},
        )
        .unwrap();
        assert!(res_fast.prebaked_shaders_loaded);
        assert_eq!(res_fast.shader_count, 2);
        assert!(res_fast.shader_job_zip.is_empty());
        let gdir = PathBuf::from(&res_fast.game_dir);
        assert_eq!(fs::read(gdir.join("msl").join(&msl_img_name)).unwrap(), fake_msl_bytes);
        assert_eq!(fs::read(gdir.join("art/art.jpg")).unwrap(), b"PREBAKED_ART");
        assert_eq!(fs::read(gdir.join("Companion/manual.pdf")).unwrap(), b"%PDF-1.4");
        assert_eq!(fs::read(gdir.join("dm/art_focus.json")).unwrap(), b"{\"x\":0.5}");
        assert_eq!(fs::read(gdir.join("dm/controls/touch_layout.txt")).unwrap(), b"default");
        assert_eq!(fs::read(gdir.join("cheats/TEST.txt")).unwrap(), b"[On]");
        assert_eq!(fs::read(gdir.join("dm/cart_presets/defaults.json")).unwrap(), b"{\"launcher.DM_OPMODE\":\"0\"}");
        assert_eq!(fs::read(gdir.join("mods/sample_mod/romfs/patch.bin")).unwrap(), b"MODDATA");

        // 2. Fallback on unbaked v0 via switch_nx_cartridge_version
        let res_v0 = switch_nx_cartridge_version(
            &SwitchNxVersionSpec {
                game_dir: res_fast.game_dir.clone(),
                nx_version: 0,
                bundled_profiles_path: None,
                p12_path: None,
                p12_password: String::new(),
                host_team_id: None,
                out_result_json: dir.join("v0.json").to_string_lossy().into_owned(),
                prefer_python_canonical_prep: false,
            },
            |_, _| {},
        )
        .unwrap();
        assert!(!res_v0.prebaked_shaders_loaded);
        assert!(!gdir.join("msl").join(&msl_img_name).exists());
        assert!(Path::new(&res_v0.shader_job_zip).is_file());
        assert_eq!(res_v0.shader_count, 3);

        // 3. Fallback on dmsh_chain mismatch at v65536
        let mut man_bad = man_ok.clone();
        man_bad.dmsh_chain = "000000000000".to_string();
        let mismatch_dir = dir.join("extra_mismatch");
        fs::create_dir_all(mismatch_dir.join("nx18")).unwrap();
        fs::write(
            mismatch_dir.join("nx18/manifest.json"),
            serde_json::to_vec_pretty(&man_bad).unwrap(),
        )
        .unwrap();
        enrich_nx_archive(
            &EnrichNxSpec {
                nx_path: out_nx.to_string_lossy().into_owned(),
                extra_tree_dir: Some(mismatch_dir.to_string_lossy().into_owned()),
                pso_seed_tsv_path: None,
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();

        let res_mismatch = switch_nx_cartridge_version(
            &SwitchNxVersionSpec {
                game_dir: res_fast.game_dir.clone(),
                nx_version: 65536,
                bundled_profiles_path: None,
                p12_path: None,
                p12_password: String::new(),
                host_team_id: None,
                out_result_json: dir.join("mismatch.json").to_string_lossy().into_owned(),
                prefer_python_canonical_prep: false,
            },
            |_, _| {},
        )
        .unwrap();
        assert!(!res_mismatch.prebaked_shaders_loaded);
        assert!(!gdir.join("msl").join(&msl_img_name).exists());
        assert!(Path::new(&res_mismatch.shader_job_zip).is_file());
        assert_eq!(res_mismatch.shader_count, 3);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn prebaked_nx_generates_runtime_profile_preserves_launcher_and_resolves_title() {
        use crate::nx_format::{
            convert_archives_to_nx, enrich_nx_archive, ConvertToNxSpec, EnrichNxSpec,
            NxPlayableVersionInfo,
        };
        use std::collections::BTreeMap;

        let dir = std::env::temp_dir().join(format!(
            "nx18_prebaked_profile_test_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let archives_dir = dir.join("Archives");
        let games_root = dir.join("Games");
        fs::create_dir_all(&archives_dir).unwrap();
        fs::create_dir_all(&games_root).unwrap();

        let header_key = [0xA1u8; 32];
        let kak_app_00 = [0xA2u8; 16];
        let ctr_key = [0xA3u8; 16];
        let tid = 0x0400_41E0_212A_E000u64;
        let tid_str = format!("{tid:016X}");
        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let mut text = vec![0u8; 0x1000];
        for (i, w) in [0xD400_04E1u32, 0xD53B_D040, 0xF940_0640, 0xD503_201F]
            .iter()
            .enumerate()
        {
            text[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let romfs = build_switch_romfs(&[("hello.txt", b"sw2")]);
        // Program NCA only (no Control NACP), mirroring Switch 2 .nup-backed .nx archives.
        let prog_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 0, tid, Some(&exefs), Some(&romfs));
        let base_nsp = dir.join("base.nsp");
        fs::write(&base_nsp, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        let out_nx = archives_dir.join("fast_fusion_like.nx");
        convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: base_nsp.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();

        let chain = current_dmsh_chain();
        let pre_dir = dir.join("extra_bake");
        let v_patched = pre_dir.join("nx18/versions/v0/patched");
        let v_profile = pre_dir.join("nx18/versions/v0/profile");
        let v_msl_ios = pre_dir.join("nx18/versions/v0/msl_ios");
        for d in [&v_patched, &v_profile, &v_msl_ios] {
            fs::create_dir_all(d).unwrap();
        }
        let nso_path = dir.join("main.nso");
        fs::write(&nso_path, &main_nso).unwrap();
        let rr = rewrite_module(&nso_path, &v_patched, "main", &tid_str, None).unwrap();

        // Write virtual_cart_tool.py's game.tsv wrapper runtime_profile.json (NO mem_reserve!)
        // and a rich pre-baked launcher.json that must be preserved.
        fs::write(
            v_profile.join("runtime_profile.json"),
            serde_json::json!({
                "schema": 1,
                "title_id": tid_str,
                "name": "Fast Fusion",
                "keys": { "name": "Fast Fusion", "sw2": "1" },
                "rows": []
            })
            .to_string(),
        )
        .unwrap();
        fs::write(
            v_profile.join("launcher.json"),
            serde_json::json!({
                "schema": 1,
                "title_id": tid_str,
                "name": "Fast Fusion",
                "preset_env": { "DM_TEST_PRESET": "1" }
            })
            .to_string(),
        )
        .unwrap();
        fs::write(v_msl_ios.join(format!("b-{chain}.img")), b"DMROMFS2_STUB").unwrap();
        let man = NxPlayableManifest {
            schema: 1,
            dmsh_chain: chain.to_string(),
            built_at: "2026-12-28T04:00:00Z".to_string(),
            default_version: Some("v0".to_string()),
            versions: BTreeMap::from([(
                "v0".to_string(),
                NxPlayableVersionInfo {
                    version: 0,
                    build_id: rr.build_id.clone(),
                    modules: vec!["main".to_string()],
                    has_patched: true,
                    has_profile: true,
                    has_mac_shaders: false,
                    has_ios_shaders: true,
                    has_jit: false,
                    ios_signatures: BTreeMap::new(),
                },
            )]),
            media_files: Vec::new(),
            cheat_files: Vec::new(),
        };
        fs::write(
            pre_dir.join("nx18/manifest.json"),
            serde_json::to_vec_pretty(&man).unwrap(),
        )
        .unwrap();

        enrich_nx_archive(
            &EnrichNxSpec {
                nx_path: out_nx.to_string_lossy().into_owned(),
                extra_tree_dir: Some(pre_dir.to_string_lossy().into_owned()),
                pso_seed_tsv_path: None,
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();

        // 1. Inspector must resolve "Fast Fusion" from embedded nx18/ metadata
        let insp = crate::nx_format::inspect_nx_archive_ex(&out_nx, false).unwrap();
        assert_eq!(insp.applications[0].name, "Fast Fusion");

        // 2. Build must generate a valid dm/profile.json (mem_reserve > 0, sw2_mode == 1)
        //    AND preserve pre-baked dm/launcher.json!
        let catalog_path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../beam/ios/Resources/WidgetSeed/bundled_profiles.json");
        let res = build_cartridge_from_archive(
            &BuildCartridgeSpec {
                base_path: out_nx.to_string_lossy().into_owned(),
                update_path: None,
                dlc_paths: Vec::new(),
                prod_keys_path: String::new(),
                bundled_profiles_path: Some(catalog_path.to_string_lossy().into_owned()),
                games_root_dir: games_root.to_string_lossy().into_owned(),
                storage_mode: "nx_virtual".to_string(),
                nx_archive_path: None,
                nx_title_id: None,
                nx_version: Some(0),
                p12_path: None,
                p12_password: String::new(),
                host_team_id: None,
                out_result_json: dir.join("res.json").to_string_lossy().into_owned(),
                prefer_python_canonical_prep: false,
            },
            |_, _| {},
        )
        .unwrap();

        assert_eq!(res.name, "Fast Fusion");
        assert!(res.prebaked_shaders_loaded);
        assert!(res.is_switch2);

        let gdir = PathBuf::from(&res.game_dir);
        let prof_txt = fs::read_to_string(gdir.join("dm/profile.json")).unwrap();
        let prof: serde_json::Value = serde_json::from_str(&prof_txt).unwrap();
        assert!(
            prof["mem_reserve"].as_u64().unwrap_or(0) > 0,
            "dm/profile.json missing mem_reserve: {prof_txt}"
        );
        assert!(
            prof["mem_alias"].as_u64().unwrap_or(0) > 0,
            "dm/profile.json missing mem_alias: {prof_txt}"
        );
        assert!(
            prof["app_pool"].as_u64().unwrap_or(0) > 0,
            "dm/profile.json missing app_pool: {prof_txt}"
        );
        assert_eq!(prof["sw2_mode"].as_i64(), Some(1));
        assert_eq!(prof["name"].as_str(), Some("Fast Fusion"));

        let launcher_txt = fs::read_to_string(gdir.join("dm/launcher.json")).unwrap();
        let launcher: serde_json::Value = serde_json::from_str(&launcher_txt).unwrap();
        assert_eq!(
            launcher["preset_env"]["DM_TEST_PRESET"].as_str(),
            Some("1"),
            "pre-baked dm/launcher.json was overwritten: {launcher_txt}"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn embedded_team_nxcs_signs_offline_and_mismatched_team_falls_back_to_adhoc() {
        use crate::cms_sign::encode_nxcspat2_from_framework;
        use crate::nx_format::{
            convert_archives_to_nx, enrich_nx_archive, refresh_nx_virtual_mounts, ConvertToNxSpec,
            EnrichNxSpec, NxIosSignatureEntry, NxPlayableManifest, NxPlayableVersionInfo,
        };
        use crate::romfs_img::RomfsImage;
        use std::collections::BTreeMap;
        use std::process::Command;

        let dir = std::env::temp_dir().join(format!(
            "nx18_embedded_nxcs_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let archives_dir = dir.join("Archives");
        let games_root = dir.join("Games");
        fs::create_dir_all(&archives_dir).unwrap();
        fs::create_dir_all(&games_root).unwrap();

        let header_key = [0xB1u8; 32];
        let kak_app_00 = [0xB2u8; 16];
        let ctr_key = [0xB3u8; 16];
        let tid = 0x0100_8888_9999_0000u64;
        let tid_str = format!("{tid:016X}");
        let keys_path = dir.join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let mut text = vec![0u8; 0x1000];
        for (i, w) in [0xD400_04E1u32, 0xD53B_D040, 0xF940_0640, 0xD503_201F]
            .iter()
            .enumerate()
        {
            text[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let romfs = build_switch_romfs(&[("hello.txt", b"EMBED_NXCS")]);
        let prog_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 0, tid, Some(&exefs), Some(&romfs));
        let base_nsp = dir.join("base.nsp");
        fs::write(&base_nsp, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        let out_nx = archives_dir.join("signed_cart.nx");
        convert_archives_to_nx(
            &ConvertToNxSpec {
                base_path: base_nsp.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: true,
                out_nx_path: out_nx.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();

        // Create a self-signed test .p12 with Team ID TEAMNXCS1
        let key_path = dir.join("nxcs.key");
        let crt_path = dir.join("nxcs.crt");
        let p12_path = dir.join("nxcs.p12");
        let pw = "nxcs-embed-pw";
        assert!(Command::new("openssl")
            .args([
                "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", key_path.to_str().unwrap(),
                "-out", crt_path.to_str().unwrap(),
                "-days", "7",
                "-subj", "/CN=NX18 Embedded Signer/OU=TEAMNXCS1/O=NX18",
                "-addext", "basicConstraints=CA:FALSE",
                "-addext", "keyUsage=digitalSignature",
                "-addext", "extendedKeyUsage=codeSigning",
            ])
            .status()
            .unwrap()
            .success());
        assert!(Command::new("openssl")
            .args([
                "pkcs12", "-export",
                "-inkey", key_path.to_str().unwrap(),
                "-in", crt_path.to_str().unwrap(),
                "-out", p12_path.to_str().unwrap(),
                "-passout", &format!("pass:{pw}"),
                "-keypbe", "PBE-SHA1-3DES",
                "-certpbe", "PBE-SHA1-3DES",
                "-macalg", "sha1",
            ])
            .status()
            .unwrap()
            .success());
        let p12_bytes = fs::read(&p12_path).unwrap();

        // Stage prebaked patched/, emit & sign framework, encode TEAMNXCS1.nxcs
        let chain = current_dmsh_chain();
        let pre_dir = dir.join("extra_signed");
        let v_patched = pre_dir.join("nx18/versions/v0/patched");
        let v_sigs = pre_dir.join("nx18/versions/v0/signatures");
        let v_msl = pre_dir.join("nx18/versions/v0/msl_ios");
        for d in [&v_patched, &v_sigs, &v_msl] {
            fs::create_dir_all(d).unwrap();
        }
        let nso_path = dir.join("main.nso");
        fs::write(&nso_path, &main_nso).unwrap();
        let rr = rewrite_module(&nso_path, &v_patched, "main", &tid_str, None).unwrap();
        fs::write(v_msl.join(format!("b-{chain}.img")), b"DMROMFS2_STUB").unwrap();

        let tmp_fw = dir.join("sign_stage").join(format!("Game_{tid_str}.framework"));
        fs::create_dir_all(&tmp_fw).unwrap();
        let tmp_bin = tmp_fw.join(format!("Game_{tid_str}"));
        emit_cartridge_dylib(&CartridgeSpec {
            patched_dir: v_patched.to_string_lossy().into_owned(),
            modules: vec!["main".to_string()],
            tag: String::new(),
            jit_path: None,
            install_name: format!("@rpath/Game_{tid_str}.framework/Game_{tid_str}"),
            out_dylib_path: tmp_bin.to_string_lossy().into_owned(),
            min_ios: "27.2".to_string(),
        })
        .unwrap();
        write_framework_plist(&tmp_fw, &tid_str, "1.0.0").unwrap();
        let _p12_guard = crate::cms_sign::TEST_PKCS12_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        sign_macho_in_place(
            &tmp_bin,
            Some(&p12_bytes),
            pw,
            None,
            &format!("com.nx18.cartridge.{tid_str}"),
        )
        .unwrap();
        drop(_p12_guard);
        let meta = encode_nxcspat2_from_framework(&tmp_fw, "xcode-team", &v_sigs.join("TEAMNXCS1.nxcs"))
            .unwrap();

        let man = NxPlayableManifest {
            schema: 1,
            dmsh_chain: chain.to_string(),
            built_at: "2026-12-28T05:00:00Z".to_string(),
            default_version: Some("v0".to_string()),
            versions: BTreeMap::from([(
                "v0".to_string(),
                NxPlayableVersionInfo {
                    version: 0,
                    build_id: rr.build_id.clone(),
                    modules: vec!["main".to_string()],
                    has_patched: true,
                    has_profile: false,
                    has_mac_shaders: false,
                    has_ios_shaders: true,
                    has_jit: false,
                    ios_signatures: BTreeMap::from([(
                        "TEAMNXCS1".to_string(),
                        NxIosSignatureEntry {
                            team_id: meta.team_id.clone(),
                            authority: meta.authority.clone(),
                            lc_uuid: meta.lc_uuid.clone(),
                            signed_sha256: meta.signed_sha256.clone(),
                            cdhash: meta.cdhash.clone(),
                            expires_unix: meta.expires_unix,
                            signed_mode: "xcode-team".to_string(),
                        },
                    )]),
                },
            )]),
            media_files: Vec::new(),
            cheat_files: Vec::new(),
        };
        fs::write(pre_dir.join("nx18/manifest.json"), serde_json::to_vec_pretty(&man).unwrap())
            .unwrap();

        enrich_nx_archive(
            &EnrichNxSpec {
                nx_path: out_nx.to_string_lossy().into_owned(),
                extra_tree_dir: Some(pre_dir.to_string_lossy().into_owned()),
                pso_seed_tsv_path: None,
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();

        // 1. Build WITHOUT .p12 and WITH matching host_team_id="TEAMNXCS1" -> signs offline!
        let res_ok = build_cartridge_from_archive(
            &BuildCartridgeSpec {
                base_path: out_nx.to_string_lossy().into_owned(),
                update_path: None,
                dlc_paths: Vec::new(),
                prod_keys_path: String::new(),
                bundled_profiles_path: None,
                games_root_dir: games_root.to_string_lossy().into_owned(),
                storage_mode: "nx_virtual".to_string(),
                nx_archive_path: None,
                nx_title_id: None,
                nx_version: Some(0),
                p12_path: None,
                p12_password: String::new(),
                host_team_id: Some("TEAMNXCS1".to_string()),
                out_result_json: dir.join("ok.json").to_string_lossy().into_owned(),
                prefer_python_canonical_prep: false,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(res_ok.signed_mode, "xcode-team");
        assert!(res_ok.prebaked_shaders_loaded);
        let fw_out = PathBuf::from(&res_ok.game_dir).join(format!("Game_{tid_str}.framework"));
        let v = Command::new("/usr/bin/codesign")
            .args(["--verify", "--strict", "-vvvv", fw_out.to_str().unwrap()])
            .output()
            .unwrap();
        assert!(
            v.status.success(),
            "embedded .nxcs signed framework failed codesign --verify:\n{}",
            String::from_utf8_lossy(&v.stderr)
        );

        // 2. Refresh virtual mounts with custom bundle-relative override ("cartridge.nx")
        let refreshed = refresh_nx_virtual_mounts(
            &out_nx,
            Path::new(&res_ok.game_dir),
            Some(&tid_str),
            Some(0),
            Some("cartridge.nx"),
            Some("../cartridge.nx"),
        )
        .unwrap();
        assert_eq!(refreshed, 1);
        // Copy out_nx -> game_dir/cartridge.nx and confirm DMROMFSN reads through it!
        fs::copy(&out_nx, Path::new(&res_ok.game_dir).join("cartridge.nx")).unwrap();
        let img = RomfsImage::open(&Path::new(&res_ok.game_dir).join("romfs.img")).unwrap();
        assert_eq!(img.read_entry_by_name("hello.txt").unwrap(), b"EMBED_NXCS");

        // 3. Build WITHOUT .p12 and WITH mismatched host_team_id="OTHERTEAM" -> falls back to "adhoc"
        let res_other = build_cartridge_from_archive(
            &BuildCartridgeSpec {
                base_path: out_nx.to_string_lossy().into_owned(),
                update_path: None,
                dlc_paths: Vec::new(),
                prod_keys_path: String::new(),
                bundled_profiles_path: None,
                games_root_dir: dir.join("GamesOther").to_string_lossy().into_owned(),
                storage_mode: "nx_virtual".to_string(),
                nx_archive_path: None,
                nx_title_id: None,
                nx_version: Some(0),
                p12_path: None,
                p12_password: String::new(),
                host_team_id: Some("OTHERTEAM".to_string()),
                out_result_json: dir.join("other.json").to_string_lossy().into_owned(),
                prefer_python_canonical_prep: false,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(res_other.signed_mode, "adhoc");

        let _ = fs::remove_dir_all(&dir);
    }
}
