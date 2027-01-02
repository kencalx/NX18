use anyhow::{anyhow, bail, Context, Result};
use serde::Deserialize;
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::fs;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;

static VERSION_CSTR: &[u8] = concat!("nx18_ios_core ", env!("NX18_FAST_SOURCE_SHA"), "\0").as_bytes();

fn write_err(err_buf: *mut c_char, err_cap: usize, msg: &str) {
    if err_buf.is_null() || err_cap == 0 {
        return;
    }
    let max = err_cap - 1;
    let bytes = msg.as_bytes();
    let n = bytes.len().min(max);
    unsafe {
        for i in 0..n {
            let b = bytes[i];
            *err_buf.add(i) = if b == 0 { b'?' as c_char } else { b as c_char };
        }
        *err_buf.add(n) = 0;
    }
}

fn cstr_opt<'a>(ptr: *const c_char, label: &str) -> Result<Option<&'a str>> {
    if ptr.is_null() {
        return Ok(None);
    }
    let s = unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .with_context(|| format!("{label} is not valid UTF-8"))?;
    Ok(Some(s))
}

fn cstr_req<'a>(ptr: *const c_char, label: &str) -> Result<&'a str> {
    cstr_opt(ptr, label)?.ok_or_else(|| anyhow!("{label} is null"))
}

/// Wraps a pure in-memory C-ABI entry point (no archive/NCZ cache side effects),
/// turning `Err` into a NUL-terminated message in `err_buf`.
/// Note: `[profile.release]` builds with `panic = "abort"`, where `catch_unwind` is a no-op;
/// it only catches panics in unwind builds (e.g. `cargo test`). All FFI-reachable paths must
/// remain panic-free via checked arithmetic, bounds checks, and bounded fallible allocations.
fn ffi_trap_pure<F>(err_buf: *mut c_char, err_cap: usize, f: F) -> c_int
where
    F: FnOnce() -> Result<()>,
{
    if !err_buf.is_null() && err_cap > 0 {
        unsafe { *err_buf = 0 };
    }
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => {
            write_err(err_buf, err_cap, &format!("{e:#}"));
            -1
        }
        Err(payload) => {
            let msg = if let Some(s) = payload.downcast_ref::<&str>() {
                (*s).to_string()
            } else if let Some(s) = payload.downcast_ref::<String>() {
                s.clone()
            } else {
                "Rust panic across FFI".to_string()
            };
            write_err(err_buf, err_cap, &msg);
            -1
        }
    }
}

/// Wraps an archive/I/O C-ABI entry point, clearing any temporary NCZ cache on exit.
fn ffi_trap<F>(err_buf: *mut c_char, err_cap: usize, f: F) -> c_int
where
    F: FnOnce() -> Result<()>,
{
    let _ncz_cache_guard = crate::nx_archive::NczCacheGuard;
    ffi_trap_pure(err_buf, err_cap, f)
}

#[no_mangle]
pub extern "C" fn nx18_ios_core_version() -> *const c_char {
    VERSION_CSTR.as_ptr() as *const c_char
}

#[no_mangle]
pub extern "C" fn nx18_cartridge_emit_dylib(
    spec_json_path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let p = cstr_req(spec_json_path, "spec_json_path")?;
        crate::cartridge_macho::cmd_cartridge_dylib(Path::new(p))
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_cms_sign_macho(
    macho_path: *const c_char,
    p12_bytes: *const u8,
    p12_len: usize,
    p12_password: *const c_char,
    entitlements_xml: *const c_char,
    bundle_id: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let mp = cstr_req(macho_path, "macho_path")?;
        let p12 = if !p12_bytes.is_null() && p12_len > 0 {
            Some(unsafe { std::slice::from_raw_parts(p12_bytes, p12_len) })
        } else {
            None
        };
        let pw = cstr_opt(p12_password, "p12_password")?.unwrap_or("");
        let ent = cstr_opt(entitlements_xml, "entitlements_xml")?.filter(|s| !s.is_empty());
        let bid = cstr_opt(bundle_id, "bundle_id")?.unwrap_or("");
        crate::cms_sign::sign_macho_in_place(Path::new(mp), p12, pw, ent, bid)
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_inspect_p12_identity(
    p12_bytes: *const u8,
    p12_len: usize,
    p12_password: *const c_char,
    out_json_path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        if p12_bytes.is_null() || p12_len == 0 {
            bail!("p12_bytes is empty");
        }
        let raw = unsafe { std::slice::from_raw_parts(p12_bytes, p12_len) };
        let pw = cstr_opt(p12_password, "p12_password")?.unwrap_or("");
        let out_p = cstr_req(out_json_path, "out_json_path")?;
        crate::cms_sign::inspect_p12_identity_to_json(raw, pw, Path::new(out_p))
    })
}

#[derive(Deserialize)]
struct PackIpaJsonSpec {
    out: String,
    #[serde(default)]
    store: String,
    #[serde(default)]
    skip: Vec<String>,
    #[serde(default)]
    skip_suffix: Vec<String>,
    #[serde(default)]
    no_reuse: bool,
    maps: Vec<String>,
}

fn normalize_store_arg(raw: &str) -> String {
    if raw.contains(',') && !raw.contains(':') {
        raw.split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| {
                if s.starts_with('.') || s.contains('/') {
                    s.to_string()
                } else {
                    format!(".{s}")
                }
            })
            .collect::<Vec<_>>()
            .join(":")
    } else {
        raw.to_string()
    }
}

#[no_mangle]
pub extern "C" fn nx18_pack_ipa_from_json(
    spec_json_path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let p = cstr_req(spec_json_path, "spec_json_path")?;
        let text = fs::read_to_string(p).with_context(|| format!("read {p}"))?;
        let spec: PackIpaJsonSpec =
            serde_json::from_str(&text).with_context(|| format!("parse {p}"))?;
        if spec.out.is_empty() {
            bail!("pack_ipa spec missing 'out'");
        }
        let store = normalize_store_arg(&spec.store);
        crate::pack_ipa::cmd_pack_ipa(
            Path::new(&spec.out),
            &store,
            &spec.skip,
            &spec.skip_suffix,
            spec.no_reuse,
            &spec.maps,
        )
    })
}

pub type Nx18ProgressCb = Option<extern "C" fn(*const c_char, f64, *mut c_void)>;

#[no_mangle]
pub extern "C" fn nx18_build_cartridge_from_archive(
    spec_json_path: *const c_char,
    progress_cb: Nx18ProgressCb,
    progress_ctx: *mut c_void,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let p = cstr_req(spec_json_path, "spec_json_path")?;
        let text = fs::read_to_string(p).with_context(|| format!("read {p}"))?;
        let spec: crate::on_device_build::BuildCartridgeSpec =
            serde_json::from_str(&text).with_context(|| format!("parse {p}"))?;
        let _ = crate::on_device_build::build_cartridge_from_archive(&spec, |stage, frac| {
            if let Some(cb) = progress_cb {
                if let Ok(cstage) = CString::new(stage) {
                    cb(cstage.as_ptr(), frac, progress_ctx);
                }
            }
        })?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_inspect_nx_archive(
    nx_path: *const c_char,
    out_json_path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let np = cstr_req(nx_path, "nx_path")?;
        let op = cstr_req(out_json_path, "out_json_path")?;
        let _ = crate::nx_format::inspect_nx_archive_to_json(Path::new(np), Path::new(op))?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_verify_nx_archive(
    nx_path: *const c_char,
    out_json_path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let np = cstr_req(nx_path, "nx_path")?;
        let op = cstr_req(out_json_path, "out_json_path")?;
        let _ = crate::nx_format::inspect_nx_archive_to_json_ex(Path::new(np), Path::new(op), true)?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_switch_nx_cartridge_version(
    spec_json_path: *const c_char,
    progress_cb: Nx18ProgressCb,
    progress_ctx: *mut c_void,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let p = cstr_req(spec_json_path, "spec_json_path")?;
        let text = fs::read_to_string(p).with_context(|| format!("read {p}"))?;
        let spec: crate::on_device_build::SwitchNxVersionSpec =
            serde_json::from_str(&text).with_context(|| format!("parse {p}"))?;
        let _ = crate::on_device_build::switch_nx_cartridge_version(&spec, |stage, frac| {
            if let Some(cb) = progress_cb {
                if let Ok(cstage) = CString::new(stage) {
                    cb(cstage.as_ptr(), frac, progress_ctx);
                }
            }
        })?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_convert_to_nx_archive(
    spec_json_path: *const c_char,
    progress_cb: Nx18ProgressCb,
    progress_ctx: *mut c_void,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let p = cstr_req(spec_json_path, "spec_json_path")?;
        let text = fs::read_to_string(p).with_context(|| format!("read {p}"))?;
        let spec: crate::nx_format::ConvertToNxSpec =
            serde_json::from_str(&text).with_context(|| format!("parse {p}"))?;
        let _ = crate::nx_format::convert_archives_to_nx(&spec, |stage, frac| {
            if let Some(cb) = progress_cb {
                if let Ok(cstage) = CString::new(stage) {
                    cb(cstage.as_ptr(), frac, progress_ctx);
                }
            }
        })?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_enrich_nx_archive(
    spec_json_path: *const c_char,
    progress_cb: Nx18ProgressCb,
    progress_ctx: *mut c_void,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let p = cstr_req(spec_json_path, "spec_json_path")?;
        let text = fs::read_to_string(p).with_context(|| format!("read {p}"))?;
        let spec: crate::nx_format::EnrichNxSpec =
            serde_json::from_str(&text).with_context(|| format!("parse {p}"))?;
        let _ = crate::nx_format::enrich_nx_archive(&spec, |stage, frac| {
            if let Some(cb) = progress_cb {
                if let Ok(cstage) = CString::new(stage) {
                    cb(cstage.as_ptr(), frac, progress_ctx);
                }
            }
        })?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_encode_nxcspat2(
    framework_dir: *const c_char,
    signed_mode: *const c_char,
    out_nxcs_path: *const c_char,
    out_meta_json_path: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let fw = cstr_req(framework_dir, "framework_dir")?;
        let mode = cstr_opt(signed_mode, "signed_mode")?
            .filter(|s| !s.is_empty())
            .unwrap_or("cms-p12");
        let out_nxcs = cstr_req(out_nxcs_path, "out_nxcs_path")?;
        let out_meta = cstr_opt(out_meta_json_path, "out_meta_json_path")?
            .filter(|s| !s.is_empty());
        let meta = crate::cms_sign::encode_nxcspat2_from_framework(
            Path::new(fw),
            mode,
            Path::new(out_nxcs),
        )?;
        if let Some(mp) = out_meta {
            let mp_path = Path::new(mp);
            if let Some(parent) = mp_path.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent)?;
                }
            }
            fs::write(mp_path, serde_json::to_vec_pretty(&meta)?)
                .with_context(|| format!("write {mp}"))?;
        }
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_refresh_nx_virtual_mounts(
    nx_path: *const c_char,
    game_dir: *const c_char,
    nx_title_id: *const c_char,
    nx_version: i64,
    romfs_rel_override: *const c_char,
    aoc_rel_override: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let np = cstr_req(nx_path, "nx_path")?;
        let gd = cstr_req(game_dir, "game_dir")?;
        let tid = cstr_opt(nx_title_id, "nx_title_id")?.filter(|s| !s.is_empty());
        let ver = if nx_version >= 0 {
            Some(u32::try_from(nx_version).context("nx_version out of u32 range")?)
        } else {
            None
        };
        let r_ov = cstr_opt(romfs_rel_override, "romfs_rel_override")?.filter(|s| !s.is_empty());
        let a_ov = cstr_opt(aoc_rel_override, "aoc_rel_override")?.filter(|s| !s.is_empty());
        let _ = crate::nx_format::refresh_nx_virtual_mounts(
            Path::new(np),
            Path::new(gd),
            tid,
            ver,
            r_ov,
            a_ov,
        )?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_free_bytes(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    unsafe {
        let _ = Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len));
    }
}

unsafe fn raw_bytes_slice<'a>(
    ptr: *const u8,
    len: usize,
    label: &str,
    allow_empty: bool,
) -> Result<&'a [u8]> {
    if len == 0 {
        if allow_empty {
            return Ok(&[]);
        }
        bail!("{label} is empty");
    }
    if ptr.is_null() {
        bail!("{label} is null");
    }
    if len > isize::MAX as usize {
        bail!("{label} length exceeds isize::MAX");
    }
    Ok(unsafe { std::slice::from_raw_parts(ptr, len) })
}

fn export_owned_bytes(data: Vec<u8>, out_buf: *mut *mut u8, out_len: *mut usize) {
    if data.is_empty() {
        unsafe {
            *out_buf = std::ptr::null_mut();
            *out_len = 0;
        }
        return;
    }
    let mut boxed = data.into_boxed_slice();
    let len = boxed.len();
    let ptr = boxed.as_mut_ptr();
    std::mem::forget(boxed);
    unsafe {
        *out_buf = ptr;
        *out_len = len;
    }
}

#[no_mangle]
pub unsafe extern "C" fn nx18_nso_scan_in_process(
    text_bytes: *const u8,
    text_len: usize,
    out_json_buf: *mut *mut u8,
    out_json_len: *mut usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_json_buf.is_null() {
                *out_json_buf = std::ptr::null_mut();
            }
            if !out_json_len.is_null() {
                *out_json_len = 0;
            }
        }
        if out_json_buf.is_null() || out_json_len.is_null() {
            bail!("out_json_buf or out_json_len is null");
        }
        let slice = unsafe { raw_bytes_slice(text_bytes, text_len, "text_bytes", true)? };
        let end = u32::try_from(slice.len()).context("text_len exceeds u32")?;
        let ranges = if end > 0 { vec![(0u32, end)] } else { Vec::new() };
        let json = crate::nso_scan::scan_nso_ranges_to_json(slice, &ranges)?;
        export_owned_bytes(json, out_json_buf, out_json_len);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_spv_single_lane_in_process(
    spv_bytes: *const u8,
    spv_len: usize,
    out_spv_buf: *mut *mut u8,
    out_spv_len: *mut usize,
    out_changed: *mut c_int,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_spv_buf.is_null() {
                *out_spv_buf = std::ptr::null_mut();
            }
            if !out_spv_len.is_null() {
                *out_spv_len = 0;
            }
            if !out_changed.is_null() {
                *out_changed = 0;
            }
        }
        if out_spv_buf.is_null() || out_spv_len.is_null() || out_changed.is_null() {
            bail!("out_spv_buf, out_spv_len, or out_changed is null");
        }
        let slice = unsafe { raw_bytes_slice(spv_bytes, spv_len, "spv_bytes", false)? };
        if let Some(rewritten) = crate::spv_tools::spv_single_lane(slice)? {
            export_owned_bytes(rewritten, out_spv_buf, out_spv_len);
            unsafe {
                *out_changed = 1;
            }
        }
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_spv_flatten_sets_in_process(
    spv_bytes: *const u8,
    spv_len: usize,
    out_spv_buf: *mut *mut u8,
    out_spv_len: *mut usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_spv_buf.is_null() {
                *out_spv_buf = std::ptr::null_mut();
            }
            if !out_spv_len.is_null() {
                *out_spv_len = 0;
            }
        }
        if out_spv_buf.is_null() || out_spv_len.is_null() {
            bail!("out_spv_buf or out_spv_len is null");
        }
        let slice = unsafe { raw_bytes_slice(spv_bytes, spv_len, "spv_bytes", false)? };
        let rewritten = crate::spv_tools::spv_flatten_sets(slice)?;
        export_owned_bytes(rewritten, out_spv_buf, out_spv_len);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_spv_dce_in_process(
    spv_bytes: *const u8,
    spv_len: usize,
    out_spv_buf: *mut *mut u8,
    out_spv_len: *mut usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_spv_buf.is_null() {
                *out_spv_buf = std::ptr::null_mut();
            }
            if !out_spv_len.is_null() {
                *out_spv_len = 0;
            }
        }
        if out_spv_buf.is_null() || out_spv_len.is_null() {
            bail!("out_spv_buf or out_spv_len is null");
        }
        let slice = unsafe { raw_bytes_slice(spv_bytes, spv_len, "spv_bytes", false)? };
        let optimized = crate::spv_tools::spv_dce(slice)?;
        export_owned_bytes(optimized, out_spv_buf, out_spv_len);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_mesh_optimize_u16_in_process(
    idx_bytes: *const u8,
    idx_byte_len: usize,
    vertex_count: usize,
    out_idx_buf: *mut *mut u8,
    out_idx_len: *mut usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_idx_buf.is_null() {
                *out_idx_buf = std::ptr::null_mut();
            }
            if !out_idx_len.is_null() {
                *out_idx_len = 0;
            }
        }
        if out_idx_buf.is_null() || out_idx_len.is_null() {
            bail!("out_idx_buf or out_idx_len is null");
        }
        let slice = unsafe { raw_bytes_slice(idx_bytes, idx_byte_len, "idx_bytes", true)? };
        let optimized = crate::mesh_tools::optimize_u16_bytes(slice, vertex_count)?;
        export_owned_bytes(optimized, out_idx_buf, out_idx_len);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_mesh_unstripify_u32_in_process(
    strip_bytes: *const u8,
    strip_byte_len: usize,
    restart_index: u32,
    out_tri_buf: *mut *mut u8,
    out_tri_len: *mut usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_tri_buf.is_null() {
                *out_tri_buf = std::ptr::null_mut();
            }
            if !out_tri_len.is_null() {
                *out_tri_len = 0;
            }
        }
        if out_tri_buf.is_null() || out_tri_len.is_null() {
            bail!("out_tri_buf or out_tri_len is null");
        }
        let slice = unsafe { raw_bytes_slice(strip_bytes, strip_byte_len, "strip_bytes", true)? };
        let tris = crate::mesh_tools::unstripify_u32_bytes(slice, restart_index)?;
        export_owned_bytes(tris, out_tri_buf, out_tri_len);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_arm64_disasm_in_process(
    code_bytes: *const u8,
    code_len: usize,
    base_addr: u64,
    out_json_buf: *mut *mut u8,
    out_json_len: *mut usize,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_json_buf.is_null() {
                *out_json_buf = std::ptr::null_mut();
            }
            if !out_json_len.is_null() {
                *out_json_len = 0;
            }
        }
        if out_json_buf.is_null() || out_json_len.is_null() {
            bail!("out_json_buf or out_json_len is null");
        }
        let slice = unsafe { raw_bytes_slice(code_bytes, code_len, "code_bytes", true)? };
        let json = crate::arm64_tools::disasm_words_json(slice, base_addr)?;
        export_owned_bytes(json, out_json_buf, out_json_len);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn nx18_arm64_rename_x18_word(
    word: u32,
    new_reg_index: u8,
    out_word: *mut u32,
    out_changed: *mut c_int,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap_pure(err_buf, err_cap, || {
        unsafe {
            if !out_word.is_null() {
                *out_word = word;
            }
            if !out_changed.is_null() {
                *out_changed = 0;
            }
        }
        if out_word.is_null() || out_changed.is_null() {
            bail!("out_word or out_changed is null");
        }
        if let Some(rewritten) = crate::arm64_tools::rename_gpr18_word(word, new_reg_index)? {
            unsafe {
                *out_word = rewritten;
                *out_changed = 1;
            }
        }
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_finalize_prepared_cartridge(
    spec_json_path: *const c_char,
    progress_cb: Nx18ProgressCb,
    progress_ctx: *mut c_void,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let p = cstr_req(spec_json_path, "spec_json_path")?;
        let text = fs::read_to_string(p).with_context(|| format!("read {p}"))?;
        let spec: crate::on_device_build::FinalizeCartridgeSpec =
            serde_json::from_str(&text).with_context(|| format!("parse {p}"))?;
        let _ = crate::on_device_build::finalize_prepared_cartridge(&spec, |stage, frac| {
            if let Some(cb) = progress_cb {
                if let Ok(cstage) = CString::new(stage) {
                    cb(cstage.as_ptr(), frac, progress_ctx);
                }
            }
        })?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_extract_mii_model(
    source_path: *const c_char,
    prod_keys_path: *const c_char,
    out_dir: *const c_char,
    err_buf: *mut c_char,
    err_cap: usize,
) -> c_int {
    ffi_trap(err_buf, err_cap, || {
        let src = cstr_req(source_path, "source_path")?;
        let keys = cstr_opt(prod_keys_path, "prod_keys_path")?.filter(|s| !s.is_empty());
        let out = cstr_req(out_dir, "out_dir")?;
        let _ = crate::mii_model::extract_mii_model_assets(
            Path::new(src),
            keys.map(Path::new),
            Path::new(out),
        )?;
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx18_ios_extract_pso_seed(
    nx_path: *const c_char,
    out_tsv_path: *const c_char,
) -> i32 {
    let _ncz_cache_guard = crate::nx_archive::NczCacheGuard;
    match catch_unwind(AssertUnwindSafe(|| -> Result<i32> {
        let np = cstr_req(nx_path, "nx_path")?;
        let op = cstr_req(out_tsv_path, "out_tsv_path")?;
        match crate::nx_format::extract_pso_seed_from_nx(Path::new(np))? {
            Some(text) => {
                let rows = crate::pso_seed::count_pso_rows(&text);
                crate::pso_seed::write_atomic_text(Path::new(op), &text)?;
                Ok(i32::try_from(rows).context("PSO row count exceeds i32")?)
            }
            None => Ok(0),
        }
    })) {
        Ok(Ok(n)) => n,
        Ok(Err(_)) | Err(_) => -1,
    }
}

#[no_mangle]
pub extern "C" fn nx18_ios_merge_pso_seed(
    existing_tsv_path: *const c_char,
    incoming_tsv_path: *const c_char,
    out_tsv_path: *const c_char,
) -> i32 {
    match catch_unwind(AssertUnwindSafe(|| -> Result<i32> {
        let existing_opt =
            cstr_opt(existing_tsv_path, "existing_tsv_path")?.filter(|s| !s.is_empty());
        let incoming_p = cstr_req(incoming_tsv_path, "incoming_tsv_path")?;
        let out_p = cstr_req(out_tsv_path, "out_tsv_path")?;
        let incoming_bytes = fs::read(incoming_p)
            .with_context(|| format!("read {incoming_p}"))?;
        let incoming_text = String::from_utf8(incoming_bytes)
            .with_context(|| format!("{incoming_p}: not valid UTF-8"))?;
        let (total, _) = crate::pso_seed::merge_pso_seed_into_file(
            existing_opt.map(Path::new),
            &incoming_text,
            Path::new(out_p),
        )?;
        Ok(i32::try_from(total).context("PSO row count exceeds i32")?)
    })) {
        Ok(Ok(n)) => n,
        Ok(Err(_)) | Err(_) => -1,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::ptr;

    #[test]
    fn c_abi_end_to_end_cartridge_sign_and_pack() {
        let ver = unsafe { CStr::from_ptr(nx18_ios_core_version()) }
            .to_str()
            .unwrap();
        assert!(ver.starts_with("nx18_ios_core "), "unexpected version: {ver}");

        let dir = std::env::temp_dir().join(format!(
            "nx18_cabi_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let patched = dir.join("patched");
        let app_dir = dir.join("NX 18 Beam.app");
        fs::create_dir_all(&patched).unwrap();
        fs::create_dir_all(&app_dir).unwrap();

        let main_bin = vec![0x5Au8; 0x10000];
        fs::write(patched.join("main.patched.bin"), &main_bin).unwrap();
        fs::write(
            patched.join("main.fixups.tsv"),
            "# TEXT_END 3000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n",
        )
        .unwrap();

        let dylib = app_dir.join("Game_CABI");
        let cart_spec = dir.join("cart.json");
        fs::write(
            &cart_spec,
            serde_json::json!({
                "patched_dir": patched,
                "modules": ["main"],
                "tag": "",
                "jit_path": null,
                "install_name": "@rpath/Game_CABI.framework/Game_CABI",
                "out_dylib_path": dylib,
                "min_ios": "27.2"
            })
            .to_string(),
        )
        .unwrap();

        let mut err = [0 as c_char; 512];
        let c_cart_spec = CString::new(cart_spec.to_str().unwrap()).unwrap();
        let rc1 = nx18_cartridge_emit_dylib(c_cart_spec.as_ptr(), err.as_mut_ptr(), err.len());
        assert_eq!(
            rc1,
            0,
            "nx18_cartridge_emit_dylib failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );

        let c_dylib = CString::new(dylib.to_str().unwrap()).unwrap();
        let c_bid = CString::new("com.nx18.cabi").unwrap();
        let rc2 = unsafe {
            nx18_cms_sign_macho(
                c_dylib.as_ptr(),
                ptr::null(),
                0,
                ptr::null(),
                ptr::null(),
                c_bid.as_ptr(),
                err.as_mut_ptr(),
                err.len(),
            )
        };
        assert_eq!(
            rc2,
            0,
            "nx18_cms_sign_macho failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );

        let ipa = dir.join("out.ipa");
        let pack_spec = dir.join("pack.json");
        fs::write(
            &pack_spec,
            serde_json::json!({
                "out": ipa,
                "store": "png,jpg,metallib,img",
                "skip": [],
                "skip_suffix": [],
                "no_reuse": true,
                "maps": [format!("Payload/NX 18 Beam.app={}", app_dir.display())]
            })
            .to_string(),
        )
        .unwrap();
        let c_pack_spec = CString::new(pack_spec.to_str().unwrap()).unwrap();
        let rc3 = nx18_pack_ipa_from_json(c_pack_spec.as_ptr(), err.as_mut_ptr(), err.len());
        assert_eq!(
            rc3,
            0,
            "nx18_pack_ipa_from_json failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );
        assert!(ipa.is_file() && fs::metadata(&ipa).unwrap().len() > 0);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn c_abi_build_cartridge_from_archive_with_progress_cb() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        extern "C" fn on_prog(stage: *const c_char, frac: f64, ctx: *mut c_void) {
            assert!(!stage.is_null());
            assert!((0.0..=1.0).contains(&frac));
            let cnt = unsafe { &*(ctx as *const AtomicUsize) };
            cnt.fetch_add(1, Ordering::Relaxed);
        }

        let dir = std::env::temp_dir().join(format!(
            "nx18_cabi_build_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x12u8; 32];
        let kak_app_00 = [0x34u8; 16];
        let ctr_key = [0x56u8; 16];
        let tid = 0x0100_9999_8888_0000u64;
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
        let main_nso = crate::nso_rewrite::test_helpers::build_nso0(
            &text,
            &vec![0u8; 0x1000],
            &vec![0u8; 0x1000],
            0x1000,
            true,
        );
        let exefs = crate::nx_archive::test_helpers::build_pfs0(&[("main", &main_nso)]);
        let bnsh = crate::shader_split_rs::test_helpers::build_synthetic_bnsh();
        let romfs = crate::nx_archive::test_helpers::build_switch_romfs(&[("s.bfsha", &bnsh)]);
        let prog_nca = crate::nx_archive::test_helpers::build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );
        let nsp_path = dir.join("cabi.nsp");
        fs::write(
            &nsp_path,
            crate::nx_archive::test_helpers::build_pfs0(&[("prog.nca", &prog_nca)]),
        )
        .unwrap();

        let out_res = dir.join("res.json");
        let spec_path = dir.join("build_spec.json");
        fs::write(
            &spec_path,
            serde_json::json!({
                "base_path": nsp_path,
                "update_path": null,
                "dlc_paths": [],
                "prod_keys_path": keys_path,
                "bundled_profiles_path": null,
                "games_root_dir": dir.join("Games"),
                "storage_mode": "romfs_img",
                "nx_archive_path": null,
                "p12_path": null,
                "p12_password": "",
                "out_result_json": out_res
            })
            .to_string(),
        )
        .unwrap();

        let calls = AtomicUsize::new(0);
        let mut err = [0 as c_char; 512];
        let c_spec = CString::new(spec_path.to_str().unwrap()).unwrap();
        let rc = nx18_build_cartridge_from_archive(
            c_spec.as_ptr(),
            Some(on_prog),
            &calls as *const AtomicUsize as *mut c_void,
            err.as_mut_ptr(),
            err.len(),
        );
        assert_eq!(
            rc,
            0,
            "nx18_build_cartridge_from_archive failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );
        assert!(calls.load(Ordering::Relaxed) >= 6);
        let res_json: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&out_res).unwrap()).unwrap();
        assert_eq!(res_json["title_id"], "0100999988880000");
        assert_eq!(res_json["shader_count"], 3);
        assert_eq!(res_json["signed_mode"], "adhoc");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn c_abi_nx_convert_inspect_build_and_switch_version() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        extern "C" fn on_prog(stage: *const c_char, frac: f64, ctx: *mut c_void) {
            assert!(!stage.is_null());
            assert!((0.0..=1.0).contains(&frac));
            let cnt = unsafe { &*(ctx as *const AtomicUsize) };
            cnt.fetch_add(1, Ordering::Relaxed);
        }

        let dir = std::env::temp_dir().join(format!(
            "nx18_cabi_nx_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let header_key = [0x15u8; 32];
        let kak_app_00 = [0x25u8; 16];
        let ctr_key = [0x35u8; 16];
        let tid = 0x0100_7777_8888_0000u64;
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
        let main_nso = crate::nso_rewrite::test_helpers::build_nso0(
            &text,
            &vec![0u8; 0x1000],
            &vec![0u8; 0x1000],
            0x1000,
            true,
        );
        let exefs = crate::nx_archive::test_helpers::build_pfs0(&[("main", &main_nso)]);
        let bnsh = crate::shader_split_rs::test_helpers::build_synthetic_bnsh();
        let romfs0 = crate::nx_archive::test_helpers::build_switch_romfs(&[
            ("s.bfsha", &bnsh),
            ("tag.txt", b"V0"),
        ]);
        let prog0 = crate::nx_archive::test_helpers::build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs0),
        );
        let romfs1 = crate::nx_archive::test_helpers::build_switch_romfs(&[("tag.txt", b"V1")]);
        let prog1 = crate::nx_archive::test_helpers::build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs1),
        );
        let base_nsp = dir.join("base.nsp");
        let upd_nsp = dir.join("upd.nsp");
        fs::write(
            &base_nsp,
            crate::nx_archive::test_helpers::build_pfs0(&[("prog.nca", &prog0)]),
        )
        .unwrap();
        fs::write(
            &upd_nsp,
            crate::nx_archive::test_helpers::build_pfs0(&[("prog.nca", &prog1)]),
        )
        .unwrap();

        let out_nx = dir.join("Archives").join("cabi.nx");
        let conv_res = dir.join("conv.json");
        let conv_spec = dir.join("conv_spec.json");
        fs::write(
            &conv_spec,
            serde_json::json!({
                "base_path": base_nsp,
                "update_path": upd_nsp,
                "dlc_paths": [],
                "prod_keys_path": keys_path,
                "compress_zstd": true,
                "out_nx_path": out_nx,
                "out_result_json": conv_res
            })
            .to_string(),
        )
        .unwrap();

        let calls = AtomicUsize::new(0);
        let mut err = [0 as c_char; 512];
        let c_conv = CString::new(conv_spec.to_str().unwrap()).unwrap();
        let rc = nx18_convert_to_nx_archive(
            c_conv.as_ptr(),
            Some(on_prog),
            &calls as *const AtomicUsize as *mut c_void,
            err.as_mut_ptr(),
            err.len(),
        );
        assert_eq!(
            rc,
            0,
            "nx18_convert_to_nx_archive failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );
        assert!(calls.load(Ordering::Relaxed) >= 3);

        // Inspect via C-ABI
        let insp_json = dir.join("inspect.json");
        let c_nx = CString::new(out_nx.to_str().unwrap()).unwrap();
        let c_insp = CString::new(insp_json.to_str().unwrap()).unwrap();
        let rc2 = nx18_inspect_nx_archive(c_nx.as_ptr(), c_insp.as_ptr(), err.as_mut_ptr(), err.len());
        assert_eq!(
            rc2,
            0,
            "nx18_inspect_nx_archive failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );
        let insp_val: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&insp_json).unwrap()).unwrap();
        assert_eq!(insp_val["format_version"], "0.2");
        assert_eq!(insp_val["applications"][0]["versions"].as_array().unwrap().len(), 2);

        // Full integrity verify via C-ABI (valid sealed N18C cart succeeds with verified_integrity: true)
        let verify_json = dir.join("verify.json");
        let c_ver = CString::new(verify_json.to_str().unwrap()).unwrap();
        let rc_v1 = nx18_verify_nx_archive(c_nx.as_ptr(), c_ver.as_ptr(), err.as_mut_ptr(), err.len());
        assert_eq!(
            rc_v1,
            0,
            "nx18_verify_nx_archive failed on valid cart: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );
        let ver_val: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&verify_json).unwrap()).unwrap();
        assert_eq!(ver_val["verified_integrity"], true);

        // Full integrity verify rejects a corrupted payload byte
        let bad_nx = dir.join("corrupt.nx");
        let mut bad_bytes = fs::read(&out_nx).unwrap();
        assert!(bad_bytes.len() > 8200);
        bad_bytes[8192 + 16] ^= 0xFF;
        fs::write(&bad_nx, &bad_bytes).unwrap();
        let bad_ver_json = dir.join("verify_bad.json");
        let c_bad_nx = CString::new(bad_nx.to_str().unwrap()).unwrap();
        let c_bad_ver = CString::new(bad_ver_json.to_str().unwrap()).unwrap();
        let rc_v2 = nx18_verify_nx_archive(c_bad_nx.as_ptr(), c_bad_ver.as_ptr(), err.as_mut_ptr(), err.len());
        assert_ne!(rc_v2, 0, "nx18_verify_nx_archive must reject corrupted payload");

        // Build virtual cartridge via C-ABI (no prod_keys_path)
        let games_root = dir.join("Games");
        let build_res = dir.join("build_res.json");
        let build_spec = dir.join("build_spec.json");
        fs::write(
            &build_spec,
            serde_json::json!({
                "base_path": out_nx,
                "games_root_dir": games_root,
                "storage_mode": "nx_virtual",
                "out_result_json": build_res
            })
            .to_string(),
        )
        .unwrap();
        let c_bspec = CString::new(build_spec.to_str().unwrap()).unwrap();
        let rc3 = nx18_build_cartridge_from_archive(
            c_bspec.as_ptr(),
            Some(on_prog),
            &calls as *const AtomicUsize as *mut c_void,
            err.as_mut_ptr(),
            err.len(),
        );
        assert_eq!(
            rc3,
            0,
            "nx18_build_cartridge_from_archive (.nx) failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );
        let bval: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&build_res).unwrap()).unwrap();
        assert_eq!(bval["nx_active_version"], 65536);

        // Switch version to 0 via C-ABI
        let sw_res = dir.join("sw_res.json");
        let sw_spec = dir.join("sw_spec.json");
        fs::write(
            &sw_spec,
            serde_json::json!({
                "game_dir": bval["game_dir"],
                "nx_version": 0,
                "out_result_json": sw_res
            })
            .to_string(),
        )
        .unwrap();
        let c_sw = CString::new(sw_spec.to_str().unwrap()).unwrap();
        let rc4 = nx18_switch_nx_cartridge_version(
            c_sw.as_ptr(),
            Some(on_prog),
            &calls as *const AtomicUsize as *mut c_void,
            err.as_mut_ptr(),
            err.len(),
        );
        assert_eq!(
            rc4,
            0,
            "nx18_switch_nx_cartridge_version failed: {}",
            unsafe { CStr::from_ptr(err.as_ptr()) }.display()
        );
        let sval: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&sw_res).unwrap()).unwrap();
        assert_eq!(sval["nx_active_version"], 0);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn c_abi_pso_seed_merge_and_extract() {
        let dir = std::env::temp_dir().join(format!(
            "nx18_cabi_pso_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();

        let incoming = dir.join("incoming.tsv");
        let merged = dir.join("merged.tsv");
        fs::write(&incoming, "# hdr\nS\tk1\t0\nR\tk2\t1\n").unwrap();
        let c_inc = CString::new(incoming.to_str().unwrap()).unwrap();
        let c_out = CString::new(merged.to_str().unwrap()).unwrap();

        // NULL existing_tsv_path allowed
        assert_eq!(nx18_ios_merge_pso_seed(ptr::null(), c_inc.as_ptr(), c_out.as_ptr()), 2);

        // Merge again with overlapping incoming
        let incoming2 = dir.join("incoming2.tsv");
        fs::write(&incoming2, "R\tk2\t1\nC\tk3\t2\n").unwrap();
        let c_inc2 = CString::new(incoming2.to_str().unwrap()).unwrap();
        assert_eq!(
            nx18_ios_merge_pso_seed(c_out.as_ptr(), c_inc2.as_ptr(), c_out.as_ptr()),
            3
        );
        assert_eq!(
            fs::read_to_string(&merged).unwrap(),
            "# hdr\nS\tk1\t0\nR\tk2\t1\nC\tk3\t2\n"
        );

        // Reject shader source in incoming
        let bad = dir.join("bad.tsv");
        fs::write(&bad, "S\t#include <metal_stdlib>\n").unwrap();
        let c_bad = CString::new(bad.to_str().unwrap()).unwrap();
        assert!(nx18_ios_merge_pso_seed(ptr::null(), c_bad.as_ptr(), c_out.as_ptr()) < 0);

        // Missing/invalid nx_path returns < 0
        let c_missing = CString::new(dir.join("missing.nx").to_str().unwrap()).unwrap();
        let ext_out = dir.join("ext.tsv");
        let c_ext = CString::new(ext_out.to_str().unwrap()).unwrap();
        assert!(nx18_ios_extract_pso_seed(c_missing.as_ptr(), c_ext.as_ptr()) < 0);

        // Build minimal sealed .nx with embedded PSO seed and extract via C-ABI
        let header_key = [0x51u8; 32];
        let kak_app_00 = [0x52u8; 16];
        let ctr_key = [0x53u8; 16];
        let tid = 0x0100_1234_5678_0000u64;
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
        let main_nso = crate::nso_rewrite::test_helpers::build_nso0(
            &text,
            &vec![0u8; 0x1000],
            &vec![0u8; 0x1000],
            0x1000,
            true,
        );
        let exefs = crate::nx_archive::test_helpers::build_pfs0(&[("main", &main_nso)]);
        let romfs = crate::nx_archive::test_helpers::build_switch_romfs(&[("a.txt", b"ok")]);
        let prog = crate::nx_archive::test_helpers::build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );
        let nsp = dir.join("base.nsp");
        fs::write(&nsp, crate::nx_archive::test_helpers::build_pfs0(&[("prog.nca", &prog)])).unwrap();
        let nx_path = dir.join("seed.nx");
        crate::nx_format::convert_archives_to_nx(
            &crate::nx_format::ConvertToNxSpec {
                base_path: nsp.to_string_lossy().into_owned(),
                update_path: None,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                include_versions: None,
                include_dlc_ids: None,
                title_id: None,
                program_index: None,
                prod_keys_path: keys_path.to_string_lossy().into_owned(),
                compress_zstd: true,
                out_nx_path: nx_path.to_string_lossy().into_owned(),
                out_result_json: String::new(),
                extra_tree_dir: None,
            },
            |_, _| {},
        )
        .unwrap();
        let c_nx = CString::new(nx_path.to_str().unwrap()).unwrap();
        // Absent seed -> 0
        assert_eq!(nx18_ios_extract_pso_seed(c_nx.as_ptr(), c_ext.as_ptr()), 0);
        // Enrich with merged.tsv (3 rows) -> 3
        crate::nx_format::enrich_nx_archive(
            &crate::nx_format::EnrichNxSpec {
                nx_path: nx_path.to_string_lossy().into_owned(),
                extra_tree_dir: None,
                pso_seed_tsv_path: Some(merged.to_string_lossy().into_owned()),
                add_update_paths: Vec::new(),
                add_dlc_paths: Vec::new(),
                prod_keys_path: None,
                compress_zstd: true,
                out_result_json: None,
            },
            |_, _| {},
        )
        .unwrap();
        assert_eq!(nx18_ios_extract_pso_seed(c_nx.as_ptr(), c_ext.as_ptr()), 3);
        assert_eq!(
            fs::read_to_string(&ext_out).unwrap(),
            "# hdr\nS\tk1\t0\nR\tk2\t1\nC\tk3\t2\n"
        );

        let _ = fs::remove_dir_all(&dir);
    }
}
