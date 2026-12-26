#![allow(non_camel_case_types, dead_code)]

use anyhow::{bail, Context, Result};
use std::ffi::{c_char, c_int, c_void, CString};
use std::path::Path;
use std::ptr;

// ---------- SQLite3 ----------

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;
pub const SQLITE_OPEN_READONLY: c_int = 0x0000_0001;
pub const SQLITE_OPEN_URI: c_int = 0x0000_0040;
pub const SQLITE_TRANSIENT: isize = -1;

pub enum sqlite3 {}
pub enum sqlite3_stmt {}

extern "C" {
    fn sqlite3_open_v2(
        filename: *const c_char,
        pp_db: *mut *mut sqlite3,
        flags: c_int,
        z_vfs: *const c_char,
    ) -> c_int;
    fn sqlite3_close(db: *mut sqlite3) -> c_int;
    fn sqlite3_busy_timeout(db: *mut sqlite3, ms: c_int) -> c_int;
    fn sqlite3_errmsg(db: *mut sqlite3) -> *const c_char;
    fn sqlite3_prepare_v2(
        db: *mut sqlite3,
        z_sql: *const c_char,
        n_byte: c_int,
        pp_stmt: *mut *mut sqlite3_stmt,
        pz_tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_step(stmt: *mut sqlite3_stmt) -> c_int;
    fn sqlite3_finalize(stmt: *mut sqlite3_stmt) -> c_int;
    fn sqlite3_reset(stmt: *mut sqlite3_stmt) -> c_int;
    fn sqlite3_bind_text(
        stmt: *mut sqlite3_stmt,
        idx: c_int,
        val: *const c_char,
        n: c_int,
        destructor: isize,
    ) -> c_int;
    fn sqlite3_column_int(stmt: *mut sqlite3_stmt, col: c_int) -> c_int;
    fn sqlite3_column_int64(stmt: *mut sqlite3_stmt, col: c_int) -> i64;
    fn sqlite3_column_blob(stmt: *mut sqlite3_stmt, col: c_int) -> *const c_void;
    fn sqlite3_column_bytes(stmt: *mut sqlite3_stmt, col: c_int) -> c_int;
    fn sqlite3_column_text(stmt: *mut sqlite3_stmt, col: c_int) -> *const u8;
}

pub struct SqliteDb {
    raw: *mut sqlite3,
}

unsafe impl Send for SqliteDb {}

impl SqliteDb {
    pub fn open_readonly(path: &Path) -> Result<Self> {
        let abs = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        let s = abs.to_str().context("non-UTF8 sqlite path")?;
        let cpath = CString::new(s)?;
        let mut raw: *mut sqlite3 = ptr::null_mut();
        let rc = unsafe { sqlite3_open_v2(cpath.as_ptr(), &mut raw, SQLITE_OPEN_READONLY, ptr::null()) };
        if rc != SQLITE_OK {
            let msg = if !raw.is_null() {
                let m = unsafe { std::ffi::CStr::from_ptr(sqlite3_errmsg(raw)) }
                    .to_string_lossy()
                    .into_owned();
                unsafe { sqlite3_close(raw) };
                m
            } else {
                format!("sqlite error {rc}")
            };
            bail!("sqlite open failed for {}: {msg}", path.display());
        }
        unsafe { sqlite3_busy_timeout(raw, 600_000) };
        // Probe readability; macOS SQLite returns SQLITE_CANTOPEN on a checkpointed WAL file
        // with no -shm beside it when opened strictly read-only. Re-open with immutable=1 if so.
        let mut probe_stmt: *mut sqlite3_stmt = ptr::null_mut();
        let csql = CString::new("SELECT 1 FROM sqlite_master LIMIT 1")?;
        let prc = unsafe { sqlite3_prepare_v2(raw, csql.as_ptr(), -1, &mut probe_stmt, ptr::null_mut()) };
        if !probe_stmt.is_null() {
            unsafe { sqlite3_finalize(probe_stmt) };
        }
        if prc == SQLITE_OK {
            return Ok(Self { raw });
        }
        unsafe { sqlite3_close(raw) };
        let uri = format!("file://{}?mode=ro&immutable=1", s.replace(' ', "%20").replace('#', "%23").replace('?', "%3F"));
        let curi = CString::new(uri)?;
        let mut raw2: *mut sqlite3 = ptr::null_mut();
        let rc2 = unsafe { sqlite3_open_v2(curi.as_ptr(), &mut raw2, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, ptr::null()) };
        if rc2 != SQLITE_OK {
            let msg = if !raw2.is_null() {
                let m = unsafe { std::ffi::CStr::from_ptr(sqlite3_errmsg(raw2)) }
                    .to_string_lossy()
                    .into_owned();
                unsafe { sqlite3_close(raw2) };
                m
            } else {
                format!("sqlite error {rc2}")
            };
            bail!("sqlite open failed for {}: {msg}", path.display());
        }
        unsafe { sqlite3_busy_timeout(raw2, 600_000) };
        Ok(Self { raw: raw2 })
    }

    pub fn prepare(&self, sql: &str) -> Result<SqliteStmt<'_>> {
        let csql = CString::new(sql)?;
        let mut stmt: *mut sqlite3_stmt = ptr::null_mut();
        let rc = unsafe { sqlite3_prepare_v2(self.raw, csql.as_ptr(), -1, &mut stmt, ptr::null_mut()) };
        if rc != SQLITE_OK || stmt.is_null() {
            let msg = unsafe { std::ffi::CStr::from_ptr(sqlite3_errmsg(self.raw)) }
                .to_string_lossy()
                .into_owned();
            bail!("sqlite prepare failed: {msg}");
        }
        Ok(SqliteStmt { db: self, raw: stmt })
    }

    pub fn errmsg(&self) -> String {
        unsafe { std::ffi::CStr::from_ptr(sqlite3_errmsg(self.raw)) }
            .to_string_lossy()
            .into_owned()
    }
}

impl Drop for SqliteDb {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { sqlite3_close(self.raw) };
        }
    }
}

pub struct SqliteStmt<'a> {
    db: &'a SqliteDb,
    raw: *mut sqlite3_stmt,
}

impl<'a> SqliteStmt<'a> {
    pub fn reset(&self) {
        unsafe { sqlite3_reset(self.raw) };
    }

    pub fn bind_text(&self, idx: c_int, val: &str) -> Result<()> {
        let rc = unsafe {
            sqlite3_bind_text(
                self.raw,
                idx,
                val.as_ptr() as *const c_char,
                val.len() as c_int,
                SQLITE_TRANSIENT,
            )
        };
        if rc != SQLITE_OK {
            bail!("sqlite bind_text failed: {}", self.db.errmsg());
        }
        Ok(())
    }

    pub fn step(&self) -> Result<c_int> {
        let rc = unsafe { sqlite3_step(self.raw) };
        if rc != SQLITE_ROW && rc != SQLITE_DONE {
            bail!("sqlite step failed ({rc}): {}", self.db.errmsg());
        }
        Ok(rc)
    }

    pub fn col_int(&self, col: c_int) -> i32 {
        unsafe { sqlite3_column_int(self.raw, col) }
    }

    pub fn col_i64(&self, col: c_int) -> i64 {
        unsafe { sqlite3_column_int64(self.raw, col) }
    }

    pub fn col_text(&self, col: c_int) -> Option<String> {
        let p = unsafe { sqlite3_column_text(self.raw, col) };
        if p.is_null() {
            return None;
        }
        let n = unsafe { sqlite3_column_bytes(self.raw, col) } as usize;
        let bytes = unsafe { std::slice::from_raw_parts(p, n) };
        Some(String::from_utf8_lossy(bytes).into_owned())
    }

    pub fn col_blob(&self, col: c_int) -> Vec<u8> {
        let p = unsafe { sqlite3_column_blob(self.raw, col) };
        let n = unsafe { sqlite3_column_bytes(self.raw, col) } as usize;
        if p.is_null() || n == 0 {
            return Vec::new();
        }
        unsafe { std::slice::from_raw_parts(p as *const u8, n) }.to_vec()
    }
}

impl Drop for SqliteStmt<'_> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { sqlite3_finalize(self.raw) };
        }
    }
}

// ---------- libzstd (statically linked when has_zstd) ----------

#[cfg(has_zstd)]
mod zstd_sys {
    use std::ffi::{c_int, c_void};
    pub enum ZSTD_CCtx {}
    pub enum ZSTD_DCtx {}
    pub enum ZSTD_CDict {}
    pub enum ZSTD_DDict {}

    extern "C" {
        pub fn ZSTD_createCCtx() -> *mut ZSTD_CCtx;
        pub fn ZSTD_freeCCtx(cctx: *mut ZSTD_CCtx) -> usize;
        pub fn ZSTD_createDCtx() -> *mut ZSTD_DCtx;
        pub fn ZSTD_freeDCtx(dctx: *mut ZSTD_DCtx) -> usize;
        pub fn ZSTD_createCDict(
            dict_buffer: *const c_void,
            dict_size: usize,
            compression_level: c_int,
        ) -> *mut ZSTD_CDict;
        pub fn ZSTD_freeCDict(cdict: *mut ZSTD_CDict) -> usize;
        pub fn ZSTD_createDDict(dict_buffer: *const c_void, dict_size: usize) -> *mut ZSTD_DDict;
        pub fn ZSTD_freeDDict(ddict: *mut ZSTD_DDict) -> usize;
        pub fn ZSTD_compressBound(src_size: usize) -> usize;
        pub fn ZSTD_compressCCtx(
            cctx: *mut ZSTD_CCtx,
            dst: *mut c_void,
            dst_capacity: usize,
            src: *const c_void,
            src_size: usize,
            compression_level: c_int,
        ) -> usize;
        pub fn ZSTD_compress_usingCDict(
            cctx: *mut ZSTD_CCtx,
            dst: *mut c_void,
            dst_capacity: usize,
            src: *const c_void,
            src_size: usize,
            cdict: *const ZSTD_CDict,
        ) -> usize;
        pub fn ZSTD_decompressDCtx(
            dctx: *mut ZSTD_DCtx,
            dst: *mut c_void,
            dst_capacity: usize,
            src: *const c_void,
            src_size: usize,
        ) -> usize;
        pub fn ZSTD_decompress_usingDDict(
            dctx: *mut ZSTD_DCtx,
            dst: *mut c_void,
            dst_capacity: usize,
            src: *const c_void,
            src_size: usize,
            ddict: *const ZSTD_DDict,
        ) -> usize;
        pub fn ZSTD_isError(code: usize) -> u32;
        pub fn ZSTD_getErrorName(code: usize) -> *const std::ffi::c_char;
        pub fn ZSTD_getFrameContentSize(src: *const c_void, src_size: usize) -> u64;
        pub fn ZDICT_trainFromBuffer(
            dict_buffer: *mut c_void,
            dict_buffer_capacity: usize,
            samples_buffer: *const c_void,
            samples_sizes: *const usize,
            nb_samples: u32,
        ) -> usize;
    }
}

pub fn has_zstd() -> bool {
    cfg!(has_zstd)
}

#[cfg(has_zstd)]
pub struct ZstdCDict {
    raw: *mut zstd_sys::ZSTD_CDict,
}
#[cfg(has_zstd)]
unsafe impl Send for ZstdCDict {}
#[cfg(has_zstd)]
unsafe impl Sync for ZstdCDict {}
#[cfg(has_zstd)]
impl ZstdCDict {
    pub fn new(dict: &[u8], level: i32) -> Result<Self> {
        let raw = unsafe { zstd_sys::ZSTD_createCDict(dict.as_ptr() as *const c_void, dict.len(), level) };
        if raw.is_null() {
            bail!("ZSTD_createCDict failed");
        }
        Ok(Self { raw })
    }
}
#[cfg(has_zstd)]
impl Drop for ZstdCDict {
    fn drop(&mut self) {
        unsafe { zstd_sys::ZSTD_freeCDict(self.raw) };
    }
}

#[cfg(has_zstd)]
pub struct ZstdDDict {
    raw: *mut zstd_sys::ZSTD_DDict,
}
#[cfg(has_zstd)]
unsafe impl Send for ZstdDDict {}
#[cfg(has_zstd)]
unsafe impl Sync for ZstdDDict {}
#[cfg(has_zstd)]
impl ZstdDDict {
    pub fn new(dict: &[u8]) -> Result<Self> {
        let raw = unsafe { zstd_sys::ZSTD_createDDict(dict.as_ptr() as *const c_void, dict.len()) };
        if raw.is_null() {
            bail!("ZSTD_createDDict failed");
        }
        Ok(Self { raw })
    }
}
#[cfg(has_zstd)]
impl Drop for ZstdDDict {
    fn drop(&mut self) {
        unsafe { zstd_sys::ZSTD_freeDDict(self.raw) };
    }
}

#[cfg(has_zstd)]
pub struct ZstdCCtx {
    raw: *mut zstd_sys::ZSTD_CCtx,
}
#[cfg(has_zstd)]
impl ZstdCCtx {
    pub fn new() -> Result<Self> {
        let raw = unsafe { zstd_sys::ZSTD_createCCtx() };
        if raw.is_null() {
            bail!("ZSTD_createCCtx failed");
        }
        Ok(Self { raw })
    }

    pub fn compress(&mut self, src: &[u8], level: i32) -> Result<Vec<u8>> {
        let cap = unsafe { zstd_sys::ZSTD_compressBound(src.len()) };
        let mut out = vec![0u8; cap];
        let n = unsafe {
            zstd_sys::ZSTD_compressCCtx(
                self.raw,
                out.as_mut_ptr() as *mut c_void,
                cap,
                src.as_ptr() as *const c_void,
                src.len(),
                level,
            )
        };
        if unsafe { zstd_sys::ZSTD_isError(n) } != 0 {
            let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(n)) };
            bail!("zstd compress failed: {}", name.to_string_lossy());
        }
        out.truncate(n);
        Ok(out)
    }

    pub fn compress_dict(&mut self, src: &[u8], dict: &ZstdCDict) -> Result<Vec<u8>> {
        let cap = unsafe { zstd_sys::ZSTD_compressBound(src.len()) };
        let mut out = vec![0u8; cap];
        let n = unsafe {
            zstd_sys::ZSTD_compress_usingCDict(
                self.raw,
                out.as_mut_ptr() as *mut c_void,
                cap,
                src.as_ptr() as *const c_void,
                src.len(),
                dict.raw,
            )
        };
        if unsafe { zstd_sys::ZSTD_isError(n) } != 0 {
            let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(n)) };
            bail!("zstd dict compress failed: {}", name.to_string_lossy());
        }
        out.truncate(n);
        Ok(out)
    }
}
#[cfg(has_zstd)]
impl Drop for ZstdCCtx {
    fn drop(&mut self) {
        unsafe { zstd_sys::ZSTD_freeCCtx(self.raw) };
    }
}

#[cfg(has_zstd)]
pub struct ZstdDCtx {
    raw: *mut zstd_sys::ZSTD_DCtx,
}
#[cfg(has_zstd)]
impl ZstdDCtx {
    pub fn new() -> Result<Self> {
        let raw = unsafe { zstd_sys::ZSTD_createDCtx() };
        if raw.is_null() {
            bail!("ZSTD_createDCtx failed");
        }
        Ok(Self { raw })
    }

    pub fn decompress_exact(&mut self, src: &[u8], expected_len: usize, dict: Option<&ZstdDDict>) -> Result<Vec<u8>> {
        let mut out = vec![0u8; expected_len];
        let n = unsafe {
            match dict {
                Some(d) => zstd_sys::ZSTD_decompress_usingDDict(
                    self.raw,
                    out.as_mut_ptr() as *mut c_void,
                    expected_len,
                    src.as_ptr() as *const c_void,
                    src.len(),
                    d.raw,
                ),
                None => zstd_sys::ZSTD_decompressDCtx(
                    self.raw,
                    out.as_mut_ptr() as *mut c_void,
                    expected_len,
                    src.as_ptr() as *const c_void,
                    src.len(),
                ),
            }
        };
        if unsafe { zstd_sys::ZSTD_isError(n) } != 0 {
            let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(n)) };
            bail!("zstd decompress failed: {}", name.to_string_lossy());
        }
        out.truncate(n);
        Ok(out)
    }

    pub fn decompress_frame(&mut self, src: &[u8]) -> Result<Vec<u8>> {
        let content_size = unsafe { zstd_sys::ZSTD_getFrameContentSize(src.as_ptr() as *const c_void, src.len()) };
        if content_size == u64::MAX || content_size == u64::MAX - 1 {
            bail!("zstd frame content size unknown or error");
        }
        self.decompress_exact(src, content_size as usize, None)
    }
}
#[cfg(has_zstd)]
impl Drop for ZstdDCtx {
    fn drop(&mut self) {
        unsafe { zstd_sys::ZSTD_freeDCtx(self.raw) };
    }
}

#[cfg(has_zstd)]
pub fn zdict_train(samples: &[Vec<u8>], max_dict: usize) -> Option<Vec<u8>> {
    if samples.is_empty() || max_dict == 0 {
        return None;
    }
    let total: usize = samples.iter().map(|s| s.len()).sum();
    let mut buf = Vec::with_capacity(total);
    let mut sizes = Vec::with_capacity(samples.len());
    for s in samples {
        buf.extend_from_slice(s);
        sizes.push(s.len());
    }
    let mut dict = vec![0u8; max_dict];
    let n = unsafe {
        zstd_sys::ZDICT_trainFromBuffer(
            dict.as_mut_ptr() as *mut c_void,
            dict.len(),
            buf.as_ptr() as *const c_void,
            sizes.as_ptr(),
            sizes.len() as u32,
        )
    };
    if unsafe { zstd_sys::ZSTD_isError(n) } != 0 || n == 0 {
        return None;
    }
    dict.truncate(n);
    Some(dict)
}

#[cfg(not(has_zstd))]
pub fn zdict_train(_samples: &[Vec<u8>], _max_dict: usize) -> Option<Vec<u8>> {
    None
}

// ---------- macOS clonefile / fclonefileat ----------

#[cfg(target_os = "macos")]
extern "C" {
    fn clonefile(src: *const c_char, dst: *const c_char, flags: u32) -> c_int;
    fn fclonefileat(srcfd: c_int, dst_dirfd: c_int, dst: *const c_char, flags: u32) -> c_int;
}

pub fn mac_clonefile(src: &Path, dst: &Path) -> bool {
    #[cfg(target_os = "macos")]
    {
        let Ok(csrc) = CString::new(src.as_os_str().as_encoded_bytes()) else { return false };
        let Ok(cdst) = CString::new(dst.as_os_str().as_encoded_bytes()) else { return false };
        unsafe { clonefile(csrc.as_ptr(), cdst.as_ptr(), 0) == 0 }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (src, dst);
        false
    }
}

pub fn mac_fclonefileat(src_fd: c_int, dst: &Path) -> bool {
    #[cfg(target_os = "macos")]
    {
        let Ok(cdst) = CString::new(dst.as_os_str().as_encoded_bytes()) else { return false };
        unsafe { fclonefileat(src_fd, -2 /* AT_FDCWD */, cdst.as_ptr(), 0) == 0 }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (src_fd, dst);
        false
    }
}

/// Returns the filesystem type name (e.g. "apfs", "exfat") for `path` on macOS.
pub fn fs_type_name(path: &Path) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        let mut cur = path;
        while !cur.exists() {
            match cur.parent() {
                Some(p) if p != cur => cur = p,
                _ => break,
            }
        }
        let cpath = CString::new(cur.as_os_str().as_encoded_bytes()).ok()?;
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(cpath.as_ptr(), &mut st) } != 0 {
            return None;
        }
        let name = unsafe { std::ffi::CStr::from_ptr(st.f_fstypename.as_ptr()) };
        Some(name.to_string_lossy().into_owned())
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        None
    }
}
