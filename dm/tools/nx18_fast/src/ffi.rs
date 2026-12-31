#![allow(non_camel_case_types, dead_code)]

#[cfg(target_vendor = "apple")]
use anyhow::Context;
use anyhow::{bail, Result};
#[cfg(target_vendor = "apple")]
use std::ffi::{c_char, CString};
use std::ffi::{c_int, c_void};
use std::path::Path;
#[cfg(target_vendor = "apple")]
use std::ptr;

// ---------- SQLite3 (Unix/Apple only) ----------

#[cfg(target_vendor = "apple")]
pub const SQLITE_OK: c_int = 0;
#[cfg(target_vendor = "apple")]
pub const SQLITE_ROW: c_int = 100;
#[cfg(target_vendor = "apple")]
pub const SQLITE_DONE: c_int = 101;
#[cfg(target_vendor = "apple")]
pub const SQLITE_OPEN_READONLY: c_int = 0x0000_0001;
#[cfg(target_vendor = "apple")]
pub const SQLITE_OPEN_URI: c_int = 0x0000_0040;
#[cfg(target_vendor = "apple")]
pub const SQLITE_TRANSIENT: isize = -1;

#[cfg(target_vendor = "apple")]
pub enum sqlite3 {}
#[cfg(target_vendor = "apple")]
pub enum sqlite3_stmt {}

#[cfg(target_vendor = "apple")]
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

#[cfg(target_vendor = "apple")]
pub struct SqliteDb {
    raw: *mut sqlite3,
}

#[cfg(target_vendor = "apple")]
unsafe impl Send for SqliteDb {}

#[cfg(target_vendor = "apple")]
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

#[cfg(target_vendor = "apple")]
impl Drop for SqliteDb {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { sqlite3_close(self.raw) };
        }
    }
}

#[cfg(target_vendor = "apple")]
pub struct SqliteStmt<'a> {
    db: &'a SqliteDb,
    raw: *mut sqlite3_stmt,
}

#[cfg(target_vendor = "apple")]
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
        let n_i32 = unsafe { sqlite3_column_bytes(self.raw, col) };
        if n_i32 <= 0 {
            return Some(String::new());
        }
        let bytes = unsafe { std::slice::from_raw_parts(p, n_i32 as usize) };
        Some(String::from_utf8_lossy(bytes).into_owned())
    }

    pub fn col_blob(&self, col: c_int) -> Vec<u8> {
        let p = unsafe { sqlite3_column_blob(self.raw, col) };
        let n_i32 = unsafe { sqlite3_column_bytes(self.raw, col) };
        if p.is_null() || n_i32 <= 0 {
            return Vec::new();
        }
        unsafe { std::slice::from_raw_parts(p as *const u8, n_i32 as usize) }.to_vec()
    }
}

#[cfg(target_vendor = "apple")]
impl Drop for SqliteStmt<'_> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { sqlite3_finalize(self.raw) };
        }
    }
}

// ---------- libzstd (statically linked when has_zstd) ----------

#[cfg(all(has_zstd, not(target_vendor = "apple")))]
extern crate zstd_sys as zstd_sys_crate;

#[cfg(has_zstd)]
mod zstd_sys {
    use std::ffi::c_void;
    pub enum ZSTD_DCtx {}
    pub enum ZSTD_DDict {}
    pub enum ZSTD_DStream {}

    #[repr(C)]
    pub struct ZSTD_inBuffer {
        pub src: *const c_void,
        pub size: usize,
        pub pos: usize,
    }

    #[repr(C)]
    pub struct ZSTD_outBuffer {
        pub dst: *mut c_void,
        pub size: usize,
        pub pos: usize,
    }

    extern "C" {
        pub fn ZSTD_createDCtx() -> *mut ZSTD_DCtx;
        pub fn ZSTD_freeDCtx(dctx: *mut ZSTD_DCtx) -> usize;
        pub fn ZSTD_createDStream() -> *mut ZSTD_DStream;
        pub fn ZSTD_freeDStream(zds: *mut ZSTD_DStream) -> usize;
        pub fn ZSTD_initDStream(zds: *mut ZSTD_DStream) -> usize;
        pub fn ZSTD_initDStream_usingDict(
            zds: *mut ZSTD_DStream,
            dict: *const c_void,
            dict_size: usize,
        ) -> usize;
        pub fn ZSTD_decompressStream(
            zds: *mut ZSTD_DStream,
            output: *mut ZSTD_outBuffer,
            input: *mut ZSTD_inBuffer,
        ) -> usize;
        pub fn ZSTD_createDDict(dict_buffer: *const c_void, dict_size: usize) -> *mut ZSTD_DDict;
        pub fn ZSTD_freeDDict(ddict: *mut ZSTD_DDict) -> usize;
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
        pub fn ZSTD_findFrameCompressedSize(src: *const c_void, src_size: usize) -> usize;
    }

    #[cfg(not(target_os = "ios"))]
    pub enum ZSTD_CCtx {}
    #[cfg(not(target_os = "ios"))]
    pub enum ZSTD_CDict {}

    #[cfg(not(target_os = "ios"))]
    extern "C" {
        pub fn ZSTD_createCCtx() -> *mut ZSTD_CCtx;
        pub fn ZSTD_freeCCtx(cctx: *mut ZSTD_CCtx) -> usize;
        pub fn ZSTD_createCDict(
            dict_buffer: *const c_void,
            dict_size: usize,
            compression_level: std::ffi::c_int,
        ) -> *mut ZSTD_CDict;
        pub fn ZSTD_freeCDict(cdict: *mut ZSTD_CDict) -> usize;
        pub fn ZSTD_compressBound(src_size: usize) -> usize;
        pub fn ZSTD_compressCCtx(
            cctx: *mut ZSTD_CCtx,
            dst: *mut c_void,
            dst_capacity: usize,
            src: *const c_void,
            src_size: usize,
            compression_level: std::ffi::c_int,
        ) -> usize;
        pub fn ZSTD_compress_usingCDict(
            cctx: *mut ZSTD_CCtx,
            dst: *mut c_void,
            dst_capacity: usize,
            src: *const c_void,
            src_size: usize,
            cdict: *const ZSTD_CDict,
        ) -> usize;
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
    #[cfg(all(has_zstd, not(target_vendor = "apple")))]
    {
        // Keep a direct symbol reference into zstd-sys so MSVC/LLD always links libzstd.
        let _ = unsafe { zstd_sys_crate::ZSTD_versionNumber() };
    }
    cfg!(has_zstd)
}

#[cfg(has_zstd)]
pub fn zstd_find_frame_compressed_size(src: &[u8]) -> Result<usize> {
    let n = unsafe {
        zstd_sys::ZSTD_findFrameCompressedSize(src.as_ptr() as *const c_void, src.len())
    };
    if unsafe { zstd_sys::ZSTD_isError(n) } != 0 {
        let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(n)) };
        bail!("ZSTD_findFrameCompressedSize failed: {}", name.to_string_lossy());
    }
    Ok(n)
}

#[cfg(not(has_zstd))]
pub fn zstd_find_frame_compressed_size(_src: &[u8]) -> Result<usize> {
    bail!("zstd support not compiled in")
}

#[cfg(has_zstd)]
pub fn zstd_frame_content_size(src: &[u8]) -> Result<u64> {
    let content_size = unsafe {
        zstd_sys::ZSTD_getFrameContentSize(src.as_ptr() as *const c_void, src.len())
    };
    if content_size == u64::MAX || content_size == u64::MAX - 1 {
        bail!("zstd frame content size unknown or error");
    }
    Ok(content_size)
}

#[cfg(not(has_zstd))]
pub fn zstd_frame_content_size(_src: &[u8]) -> Result<u64> {
    bail!("zstd support not compiled in")
}

#[cfg(all(has_zstd, not(target_os = "ios")))]
pub struct ZstdCDict {
    raw: *mut zstd_sys::ZSTD_CDict,
}
#[cfg(all(has_zstd, not(target_os = "ios")))]
unsafe impl Send for ZstdCDict {}
#[cfg(all(has_zstd, not(target_os = "ios")))]
unsafe impl Sync for ZstdCDict {}
#[cfg(all(has_zstd, not(target_os = "ios")))]
impl ZstdCDict {
    pub fn new(dict: &[u8], level: i32) -> Result<Self> {
        let raw = unsafe { zstd_sys::ZSTD_createCDict(dict.as_ptr() as *const c_void, dict.len(), level) };
        if raw.is_null() {
            bail!("ZSTD_createCDict failed");
        }
        Ok(Self { raw })
    }
}
#[cfg(all(has_zstd, not(target_os = "ios")))]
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

#[cfg(all(has_zstd, not(target_os = "ios")))]
pub struct ZstdCCtx {
    raw: *mut zstd_sys::ZSTD_CCtx,
}
#[cfg(all(has_zstd, not(target_os = "ios")))]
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
#[cfg(all(has_zstd, not(target_os = "ios")))]
unsafe impl Send for ZstdCCtx {}
#[cfg(all(has_zstd, not(target_os = "ios")))]
impl Drop for ZstdCCtx {
    fn drop(&mut self) {
        unsafe { zstd_sys::ZSTD_freeCCtx(self.raw) };
    }
}

#[cfg(has_zstd)]
pub struct ZstdDCtx {
    raw: *mut zstd_sys::ZSTD_DCtx,
}
const MAX_DECOMPRESS_BYTES: usize = 512 << 20;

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
        if expected_len > MAX_DECOMPRESS_BYTES {
            bail!("zstd decompress expected_len {expected_len} exceeds limit ({MAX_DECOMPRESS_BYTES})");
        }
        let mut out = Vec::new();
        out.try_reserve_exact(expected_len)
            .map_err(|e| anyhow::anyhow!("zstd decompress alloc failed for {expected_len} bytes: {e}"))?;
        out.resize(expected_len, 0);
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
        if content_size > MAX_DECOMPRESS_BYTES as u64 {
            bail!("zstd frame content size {content_size} exceeds limit ({MAX_DECOMPRESS_BYTES})");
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

#[cfg(all(has_zstd, not(target_os = "ios")))]
pub fn zdict_train(samples: &[Vec<u8>], max_dict: usize) -> Option<Vec<u8>> {
    if samples.is_empty() || max_dict == 0 || max_dict > (16 << 20) {
        return None;
    }
    let nb_samples = u32::try_from(samples.len()).ok()?;
    let mut total = 0usize;
    for s in samples {
        total = total.checked_add(s.len())?;
    }
    let mut buf = Vec::new();
    buf.try_reserve_exact(total).ok()?;
    let mut sizes = Vec::new();
    sizes.try_reserve_exact(samples.len()).ok()?;
    for s in samples {
        buf.extend_from_slice(s);
        sizes.push(s.len());
    }
    let mut dict = Vec::new();
    dict.try_reserve_exact(max_dict).ok()?;
    dict.resize(max_dict, 0);
    let n = unsafe {
        zstd_sys::ZDICT_trainFromBuffer(
            dict.as_mut_ptr() as *mut c_void,
            dict.len(),
            buf.as_ptr() as *const c_void,
            sizes.as_ptr(),
            nb_samples,
        )
    };
    if unsafe { zstd_sys::ZSTD_isError(n) } != 0 || n == 0 {
        return None;
    }
    dict.truncate(n);
    Some(dict)
}

#[cfg(not(all(has_zstd, not(target_os = "ios"))))]
pub fn zdict_train(_samples: &[Vec<u8>], _max_dict: usize) -> Option<Vec<u8>> {
    None
}

#[cfg(has_zstd)]
pub struct ZstdDStream {
    raw: *mut zstd_sys::ZSTD_DStream,
}

#[cfg(has_zstd)]
unsafe impl Send for ZstdDStream {}

#[cfg(has_zstd)]
impl ZstdDStream {
    pub fn new() -> Result<Self> {
        let raw = unsafe { zstd_sys::ZSTD_createDStream() };
        if raw.is_null() {
            bail!("ZSTD_createDStream failed");
        }
        let rc = unsafe { zstd_sys::ZSTD_initDStream(raw) };
        if unsafe { zstd_sys::ZSTD_isError(rc) } != 0 {
            let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(rc)) };
            unsafe { zstd_sys::ZSTD_freeDStream(raw) };
            bail!("ZSTD_initDStream failed: {}", name.to_string_lossy());
        }
        Ok(Self { raw })
    }

    pub fn reset(&mut self) -> Result<()> {
        let rc = unsafe { zstd_sys::ZSTD_initDStream(self.raw) };
        if unsafe { zstd_sys::ZSTD_isError(rc) } != 0 {
            let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(rc)) };
            bail!("ZSTD_initDStream reset failed: {}", name.to_string_lossy());
        }
        Ok(())
    }

    pub fn reset_with_dict(&mut self, dict: &[u8]) -> Result<()> {
        let rc = unsafe {
            zstd_sys::ZSTD_initDStream_usingDict(
                self.raw,
                dict.as_ptr() as *const c_void,
                dict.len(),
            )
        };
        if unsafe { zstd_sys::ZSTD_isError(rc) } != 0 {
            let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(rc)) };
            bail!(
                "ZSTD_initDStream_usingDict failed: {}",
                name.to_string_lossy()
            );
        }
        Ok(())
    }

    pub fn decompress_step(
        &mut self,
        src: &[u8],
        in_pos: &mut usize,
        dst: &mut [u8],
        out_pos: &mut usize,
    ) -> Result<usize> {
        let mut inp = zstd_sys::ZSTD_inBuffer {
            src: src.as_ptr() as *const c_void,
            size: src.len(),
            pos: *in_pos,
        };
        let mut outp = zstd_sys::ZSTD_outBuffer {
            dst: dst.as_mut_ptr() as *mut c_void,
            size: dst.len(),
            pos: *out_pos,
        };
        let ret = unsafe { zstd_sys::ZSTD_decompressStream(self.raw, &mut outp, &mut inp) };
        *in_pos = inp.pos;
        *out_pos = outp.pos;
        if unsafe { zstd_sys::ZSTD_isError(ret) } != 0 {
            let name = unsafe { std::ffi::CStr::from_ptr(zstd_sys::ZSTD_getErrorName(ret)) };
            bail!("ZSTD_decompressStream failed: {}", name.to_string_lossy());
        }
        Ok(ret)
    }

    /// Decompress one or more concatenated zstd frames in memory up to `max_out` bytes.
    pub fn decompress_all(&mut self, src: &[u8], max_out: usize) -> Result<Vec<u8>> {
        self.reset()?;
        let mut out = Vec::new();
        if let Ok(cs) = zstd_frame_content_size(src) {
            let cap = cs.min(max_out as u64).min(512 << 20) as usize;
            if cap > 0 {
                let _ = out.try_reserve(cap);
            }
        }
        let mut scratch = vec![0u8; 64 * 1024];
        let mut in_pos = 0usize;
        while in_pos < src.len() {
            let mut out_pos = 0usize;
            let prev_in = in_pos;
            let ret = self.decompress_step(src, &mut in_pos, &mut scratch, &mut out_pos)?;
            if out_pos > 0 {
                if out.len().saturating_add(out_pos) > max_out {
                    bail!("zstd decompressed output exceeds limit ({max_out} bytes)");
                }
                out.extend_from_slice(&scratch[..out_pos]);
            }
            if ret == 0 && in_pos == src.len() {
                break;
            }
            if in_pos == prev_in && out_pos == 0 {
                if ret == 0 {
                    break;
                }
                bail!("zstd stream stalled without progress");
            }
        }
        Ok(out)
    }

    /// Decompress a zstd stream using a raw dictionary up to `max_out` bytes.
    pub fn decompress_all_with_dict(
        &mut self,
        src: &[u8],
        dict: &[u8],
        max_out: usize,
    ) -> Result<Vec<u8>> {
        self.reset_with_dict(dict)?;
        let mut out = Vec::new();
        let mut scratch = vec![0u8; 64 * 1024];
        let mut in_pos = 0usize;
        while in_pos < src.len() {
            let mut out_pos = 0usize;
            let prev_in = in_pos;
            let ret = self.decompress_step(src, &mut in_pos, &mut scratch, &mut out_pos)?;
            if out_pos > 0 {
                if out.len().saturating_add(out_pos) > max_out {
                    bail!("zstd decompressed output exceeds limit ({max_out} bytes)");
                }
                out.extend_from_slice(&scratch[..out_pos]);
            }
            if ret == 0 && in_pos == src.len() {
                break;
            }
            if in_pos == prev_in && out_pos == 0 {
                if ret == 0 {
                    break;
                }
                bail!("zstd dict stream stalled without progress");
            }
        }
        Ok(out)
    }

    /// Decompress at most `prefix_len` bytes from the start of a zstd frame (optionally with a dictionary).
    pub fn decompress_prefix(
        &mut self,
        src: &[u8],
        dict: Option<&[u8]>,
        prefix_len: usize,
    ) -> Result<Vec<u8>> {
        match dict {
            Some(d) => self.reset_with_dict(d)?,
            None => self.reset()?,
        }
        let mut out = Vec::with_capacity(prefix_len);
        let mut scratch = vec![0u8; prefix_len.clamp(64, 16384)];
        let mut in_pos = 0usize;
        while out.len() < prefix_len && in_pos < src.len() {
            let mut out_pos = 0usize;
            let prev_in = in_pos;
            let want = (prefix_len - out.len()).min(scratch.len());
            let ret = self.decompress_step(src, &mut in_pos, &mut scratch[..want], &mut out_pos)?;
            if out_pos > 0 {
                out.extend_from_slice(&scratch[..out_pos]);
            }
            if ret == 0 || out.len() >= prefix_len {
                break;
            }
            if in_pos == prev_in && out_pos == 0 {
                break;
            }
        }
        Ok(out)
    }
}

#[cfg(has_zstd)]
pub fn zstd_decompress_with_dict(src: &[u8], dict: &[u8], max_out: usize) -> Result<Vec<u8>> {
    let mut ds = ZstdDStream::new()?;
    ds.decompress_all_with_dict(src, dict, max_out)
}

#[cfg(not(has_zstd))]
pub fn zstd_decompress_with_dict(_src: &[u8], _dict: &[u8], _max_out: usize) -> Result<Vec<u8>> {
    bail!("zstd support not compiled in")
}

#[cfg(has_zstd)]
pub fn zstd_decompress_prefix(
    src: &[u8],
    dict: Option<&[u8]>,
    prefix_len: usize,
) -> Result<Vec<u8>> {
    use std::sync::{Mutex, OnceLock};
    const MAX_POOLED_DSTREAMS: usize = 16;
    static POOL: OnceLock<Mutex<Vec<ZstdDStream>>> = OnceLock::new();
    let pool = POOL.get_or_init(|| Mutex::new(Vec::new()));
    struct Guard<'a> {
        pool: &'a Mutex<Vec<ZstdDStream>>,
        ds: Option<ZstdDStream>,
    }
    impl Drop for Guard<'_> {
        fn drop(&mut self) {
            if let Some(ds) = self.ds.take() {
                if let Ok(mut g) = self.pool.lock() {
                    if g.len() < MAX_POOLED_DSTREAMS {
                        g.push(ds);
                    }
                }
            }
        }
    }
    let reused = pool.lock().ok().and_then(|mut g| g.pop());
    let ds = match reused {
        Some(d) => d,
        None => ZstdDStream::new()?,
    };
    let mut guard = Guard { pool, ds: Some(ds) };
    guard.ds.as_mut().unwrap().decompress_prefix(src, dict, prefix_len)
}

#[cfg(not(has_zstd))]
pub fn zstd_decompress_prefix(
    _src: &[u8],
    _dict: Option<&[u8]>,
    _prefix_len: usize,
) -> Result<Vec<u8>> {
    bail!("zstd support not compiled in")
}

/// Extract the dictionary ID named in a zstd frame header (0 if none or not a zstd frame).
pub fn zstd_frame_dict_id(frame: &[u8]) -> u32 {
    if frame.len() < 6 || frame[0..4] != [0x28, 0xB5, 0x2F, 0xFD] {
        return 0;
    }
    let fhd = frame[4];
    let n = [0usize, 1, 2, 4][(fhd & 3) as usize];
    if n == 0 {
        return 0;
    }
    let o = 6usize - (((fhd >> 5) & 1) as usize);
    if o + n > frame.len() {
        return 0;
    }
    let mut val = 0u32;
    for i in 0..n {
        val |= (frame[o + i] as u32) << (8 * i);
    }
    val
}

/// Parse Nintendo EPD's `Pack/ZsDic.pack.zs` (plain-zstd SARC of `*.zsdic` files starting with
/// magic `0xEC30A437` followed by little-endian `u32` dictionary ID).
pub fn parse_zsdic_pack_zs(pack_zs_bytes: &[u8]) -> std::collections::HashMap<u32, Vec<u8>> {
    let mut out = std::collections::HashMap::new();
    #[cfg(has_zstd)]
    {
        let Ok(mut ds) = ZstdDStream::new() else {
            return out;
        };
        let Ok(d) = ds.decompress_all(pack_zs_bytes, 64 << 20) else {
            return out;
        };
        if d.len() < 0x20 || &d[0..4] != b"SARC" {
            return out;
        }
        let le = d[6] == 0xFF && d[7] == 0xFE;
        let u16_at = |off: usize| -> u16 {
            if le {
                u16::from_le_bytes(d[off..off + 2].try_into().unwrap())
            } else {
                u16::from_be_bytes(d[off..off + 2].try_into().unwrap())
            }
        };
        let u32_at = |off: usize| -> u32 {
            if le {
                u32::from_le_bytes(d[off..off + 4].try_into().unwrap())
            } else {
                u32::from_be_bytes(d[off..off + 4].try_into().unwrap())
            }
        };
        let hl = u16_at(4) as usize;
        let doff = u32_at(12) as usize;
        if hl + 12 > d.len() || &d[hl..hl + 4] != b"SFAT" {
            return out;
        }
        let n = u16_at(hl + 6) as usize;
        for i in 0..n {
            let p = hl + 12 + 16 * i;
            if p + 16 > d.len() {
                break;
            }
            let s = u32_at(p + 8) as usize;
            let e = u32_at(p + 12) as usize;
            let abs_s = doff.saturating_add(s);
            let abs_e = doff.saturating_add(e);
            if abs_s < abs_e && abs_e <= d.len() {
                let m = &d[abs_s..abs_e];
                if m.len() >= 8 && m[0..4] == [0x37, 0xA4, 0x30, 0xEC] {
                    let did = u32::from_le_bytes(m[4..8].try_into().unwrap());
                    out.insert(did, m.to_vec());
                }
            }
        }
    }
    #[cfg(not(has_zstd))]
    {
        let _ = pack_zs_bytes;
    }
    out
}

#[cfg(has_zstd)]
impl Drop for ZstdDStream {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { zstd_sys::ZSTD_freeDStream(self.raw) };
        }
    }
}

// ---------- Apple CommonCrypto (libSystem) ----------

#[cfg(target_vendor = "apple")]
mod cc_sys {
    use std::ffi::c_void;
    pub const K_CC_ENCRYPT: u32 = 0;
    pub const K_CC_DECRYPT: u32 = 1;
    pub const K_CC_ALGORITHM_AES: u32 = 0;
    pub const K_CC_OPTION_ECB_MODE: u32 = 0x0002;
    pub const K_CC_MODE_ECB: u32 = 1;
    pub const K_CC_MODE_CTR: u32 = 4;
    pub const CC_NO_PADDING: u32 = 0;
    pub const K_CC_MODE_OPTION_CTR_BE: u32 = 2;
    pub const K_CC_SUCCESS: i32 = 0;

    extern "C" {
        pub fn CCCrypt(
            op: u32,
            alg: u32,
            options: u32,
            key: *const c_void,
            key_length: usize,
            iv: *const c_void,
            data_in: *const c_void,
            data_in_length: usize,
            data_out: *mut c_void,
            data_out_available: usize,
            data_out_moved: *mut usize,
        ) -> i32;

        pub fn CCCryptorCreateWithMode(
            op: u32,
            mode: u32,
            alg: u32,
            padding: u32,
            iv: *const c_void,
            key: *const c_void,
            key_length: usize,
            tweak: *const c_void,
            tweak_length: usize,
            num_rounds: i32,
            options: u32,
            cryptor_ref: *mut *mut c_void,
        ) -> i32;

        pub fn CCCryptorUpdate(
            cryptor_ref: *mut c_void,
            data_in: *const c_void,
            data_in_length: usize,
            data_out: *mut c_void,
            data_out_available: usize,
            data_out_moved: *mut usize,
        ) -> i32;

        pub fn CCCryptorRelease(cryptor_ref: *mut c_void) -> i32;
    }
}

#[cfg(target_vendor = "apple")]
fn aes128_ecb_op(op: u32, key: &[u8; 16], data: &mut [u8]) -> Result<()> {
    if data.is_empty() {
        return Ok(());
    }
    if data.len() % 16 != 0 {
        bail!("AES-128-ECB length {} is not a multiple of 16", data.len());
    }
    let mut moved: usize = 0;
    let st = unsafe {
        cc_sys::CCCrypt(
            op,
            cc_sys::K_CC_ALGORITHM_AES,
            cc_sys::K_CC_OPTION_ECB_MODE,
            key.as_ptr() as *const c_void,
            16,
            ptr::null(),
            data.as_ptr() as *const c_void,
            data.len(),
            data.as_mut_ptr() as *mut c_void,
            data.len(),
            &mut moved,
        )
    };
    if st != cc_sys::K_CC_SUCCESS || moved != data.len() {
        bail!("CommonCrypto AES-128-ECB failed (status={st}, moved={moved}/{})", data.len());
    }
    Ok(())
}

pub fn aes128_ecb_encrypt(key: &[u8; 16], data: &mut [u8]) -> Result<()> {
    #[cfg(target_vendor = "apple")]
    {
        aes128_ecb_op(cc_sys::K_CC_ENCRYPT, key, data)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        use aes::cipher::{generic_array::GenericArray, BlockEncrypt, KeyInit};
        if data.is_empty() {
            return Ok(());
        }
        if data.len() % 16 != 0 {
            bail!("AES-128-ECB length {} is not a multiple of 16", data.len());
        }
        let cipher = aes::Aes128::new(GenericArray::from_slice(key));
        for chunk in data.chunks_exact_mut(16) {
            cipher.encrypt_block(GenericArray::from_mut_slice(chunk));
        }
        Ok(())
    }
}

pub fn aes128_ecb_decrypt(key: &[u8; 16], data: &mut [u8]) -> Result<()> {
    #[cfg(target_vendor = "apple")]
    {
        aes128_ecb_op(cc_sys::K_CC_DECRYPT, key, data)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        use aes::cipher::{generic_array::GenericArray, BlockDecrypt, KeyInit};
        if data.is_empty() {
            return Ok(());
        }
        if data.len() % 16 != 0 {
            bail!("AES-128-ECB length {} is not a multiple of 16", data.len());
        }
        let cipher = aes::Aes128::new(GenericArray::from_slice(key));
        for chunk in data.chunks_exact_mut(16) {
            cipher.decrypt_block(GenericArray::from_mut_slice(chunk));
        }
        Ok(())
    }
}

pub fn aes128_ctr_crypt(key: &[u8; 16], iv: &[u8; 16], data: &mut [u8]) -> Result<()> {
    if data.is_empty() {
        return Ok(());
    }
    #[cfg(target_vendor = "apple")]
    {
        let mut cref: *mut c_void = ptr::null_mut();
        let st = unsafe {
            cc_sys::CCCryptorCreateWithMode(
                cc_sys::K_CC_ENCRYPT,
                cc_sys::K_CC_MODE_CTR,
                cc_sys::K_CC_ALGORITHM_AES,
                cc_sys::CC_NO_PADDING,
                iv.as_ptr() as *const c_void,
                key.as_ptr() as *const c_void,
                16,
                ptr::null(),
                0,
                0,
                cc_sys::K_CC_MODE_OPTION_CTR_BE,
                &mut cref,
            )
        };
        if st != cc_sys::K_CC_SUCCESS || cref.is_null() {
            bail!("CCCryptorCreateWithMode(CTR) failed (status={st})");
        }
        let mut moved: usize = 0;
        let ust = unsafe {
            cc_sys::CCCryptorUpdate(
                cref,
                data.as_ptr() as *const c_void,
                data.len(),
                data.as_mut_ptr() as *mut c_void,
                data.len(),
                &mut moved,
            )
        };
        unsafe { cc_sys::CCCryptorRelease(cref) };
        if ust != cc_sys::K_CC_SUCCESS || moved != data.len() {
            bail!("CCCryptorUpdate(CTR) failed (status={ust}, moved={moved}/{})", data.len());
        }
        Ok(())
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        use aes::cipher::{generic_array::GenericArray, BlockEncrypt, KeyInit};
        let cipher = aes::Aes128::new(GenericArray::from_slice(key));
        let mut ctr = u128::from_be_bytes(*iv);
        let mut pos = 0usize;
        // Batch 8 blocks at a time so AES-NI pipelines full 8-way encryption.
        while pos + 128 <= data.len() {
            let mut blks = [
                GenericArray::from(ctr.to_be_bytes()),
                GenericArray::from(ctr.wrapping_add(1).to_be_bytes()),
                GenericArray::from(ctr.wrapping_add(2).to_be_bytes()),
                GenericArray::from(ctr.wrapping_add(3).to_be_bytes()),
                GenericArray::from(ctr.wrapping_add(4).to_be_bytes()),
                GenericArray::from(ctr.wrapping_add(5).to_be_bytes()),
                GenericArray::from(ctr.wrapping_add(6).to_be_bytes()),
                GenericArray::from(ctr.wrapping_add(7).to_be_bytes()),
            ];
            cipher.encrypt_blocks(&mut blks);
            for (b_idx, blk) in blks.iter().enumerate() {
                let slice = &mut data[pos + b_idx * 16..pos + (b_idx + 1) * 16];
                for i in 0..16 {
                    slice[i] ^= blk[i];
                }
            }
            ctr = ctr.wrapping_add(8);
            pos += 128;
        }
        while pos < data.len() {
            let mut blk = GenericArray::from(ctr.to_be_bytes());
            cipher.encrypt_block(&mut blk);
            let take = (data.len() - pos).min(16);
            for i in 0..take {
                data[pos + i] ^= blk[i];
            }
            ctr = ctr.wrapping_add(1);
            pos += take;
        }
        Ok(())
    }
}

/// AES-128-CTR at an arbitrary byte offset using Switch NCA counter layout:
/// 16-byte counter block = `[ctr_upper[0..8], (byte_offset >> 4).to_be_bytes()]`.
pub fn aes128_ctr_crypt_offset(
    key: &[u8; 16],
    ctr_upper: &[u8; 8],
    byte_offset: u64,
    data: &mut [u8],
) -> Result<()> {
    if data.is_empty() {
        return Ok(());
    }
    let rem = (byte_offset & 0xF) as usize;
    let blk = byte_offset >> 4;
    if rem == 0 {
        let mut iv = [0u8; 16];
        iv[0..8].copy_from_slice(ctr_upper);
        iv[8..16].copy_from_slice(&blk.to_be_bytes());
        return aes128_ctr_crypt(key, &iv, data);
    }
    let mut ks = [0u8; 16];
    ks[0..8].copy_from_slice(ctr_upper);
    ks[8..16].copy_from_slice(&blk.to_be_bytes());
    aes128_ecb_encrypt(key, &mut ks)?;
    let first = (16 - rem).min(data.len());
    for i in 0..first {
        data[i] ^= ks[rem + i];
    }
    if first < data.len() {
        let mut iv = [0u8; 16];
        iv[0..8].copy_from_slice(ctr_upper);
        iv[8..16].copy_from_slice(&blk.wrapping_add(1).to_be_bytes());
        aes128_ctr_crypt(key, &iv, &mut data[first..])?;
    }
    Ok(())
}

#[inline]
fn gf128_mul_alpha(tweak: &mut [u8; 16]) {
    let mut carry = 0u8;
    for b in tweak.iter_mut() {
        let next = (*b & 0x80) >> 7;
        *b = (*b << 1) | carry;
        carry = next;
    }
    if carry != 0 {
        tweak[0] ^= 0x87;
    }
}

#[cfg(target_vendor = "apple")]
fn aes128_xts_nintendo_op(decrypt: bool, key32: &[u8; 32], sector: u64, data: &mut [u8]) -> Result<()> {
    if data.is_empty() {
        return Ok(());
    }
    if data.len() % 16 != 0 {
        bail!("Nintendo AES-XTS length {} is not a multiple of 16", data.len());
    }
    let data_key = &key32[0..16];
    let tweak_key = &key32[16..32];

    let mut tweak_ref: *mut c_void = ptr::null_mut();
    let st1 = unsafe {
        cc_sys::CCCryptorCreateWithMode(
            cc_sys::K_CC_ENCRYPT,
            cc_sys::K_CC_MODE_ECB,
            cc_sys::K_CC_ALGORITHM_AES,
            cc_sys::CC_NO_PADDING,
            ptr::null(),
            tweak_key.as_ptr() as *const c_void,
            16,
            ptr::null(),
            0,
            0,
            0,
            &mut tweak_ref,
        )
    };
    if st1 != cc_sys::K_CC_SUCCESS || tweak_ref.is_null() {
        bail!("CCCryptorCreateWithMode(XTS tweak) failed (status={st1})");
    }

    let mut data_ref: *mut c_void = ptr::null_mut();
    let st2 = unsafe {
        cc_sys::CCCryptorCreateWithMode(
            if decrypt { cc_sys::K_CC_DECRYPT } else { cc_sys::K_CC_ENCRYPT },
            cc_sys::K_CC_MODE_ECB,
            cc_sys::K_CC_ALGORITHM_AES,
            cc_sys::CC_NO_PADDING,
            ptr::null(),
            data_key.as_ptr() as *const c_void,
            16,
            ptr::null(),
            0,
            0,
            0,
            &mut data_ref,
        )
    };
    if st2 != cc_sys::K_CC_SUCCESS || data_ref.is_null() {
        unsafe { cc_sys::CCCryptorRelease(tweak_ref) };
        bail!("CCCryptorCreateWithMode(XTS data) failed (status={st2})");
    }

    let res = (|| -> Result<()> {
        for (s_idx, sec_chunk) in data.chunks_mut(0x200).enumerate() {
            let mut tweak = [0u8; 16];
            tweak[8..16].copy_from_slice(&(sector.wrapping_add(s_idx as u64)).to_be_bytes());
            let mut moved = 0usize;
            let st = unsafe {
                cc_sys::CCCryptorUpdate(
                    tweak_ref,
                    tweak.as_ptr() as *const c_void,
                    16,
                    tweak.as_mut_ptr() as *mut c_void,
                    16,
                    &mut moved,
                )
            };
            if st != cc_sys::K_CC_SUCCESS || moved != 16 {
                bail!("XTS tweak AES-ECB failed (status={st})");
            }
            for blk in sec_chunk.chunks_exact_mut(16) {
                for i in 0..16 {
                    blk[i] ^= tweak[i];
                }
                let mut bmoved = 0usize;
                let bst = unsafe {
                    cc_sys::CCCryptorUpdate(
                        data_ref,
                        blk.as_ptr() as *const c_void,
                        16,
                        blk.as_mut_ptr() as *mut c_void,
                        16,
                        &mut bmoved,
                    )
                };
                if bst != cc_sys::K_CC_SUCCESS || bmoved != 16 {
                    bail!("XTS block AES-ECB failed (status={bst})");
                }
                for i in 0..16 {
                    blk[i] ^= tweak[i];
                }
                gf128_mul_alpha(&mut tweak);
            }
        }
        Ok(())
    })();

    unsafe {
        cc_sys::CCCryptorRelease(data_ref);
        cc_sys::CCCryptorRelease(tweak_ref);
    }
    res
}

#[cfg(not(target_vendor = "apple"))]
fn aes128_xts_nintendo_op_rust(decrypt: bool, key32: &[u8; 32], sector: u64, data: &mut [u8]) -> Result<()> {
    use aes::cipher::{generic_array::GenericArray, BlockDecrypt, BlockEncrypt, KeyInit};
    if data.is_empty() {
        return Ok(());
    }
    if data.len() % 16 != 0 {
        bail!("Nintendo AES-XTS length {} is not a multiple of 16", data.len());
    }
    let data_cipher = aes::Aes128::new(GenericArray::from_slice(&key32[0..16]));
    let tweak_cipher = aes::Aes128::new(GenericArray::from_slice(&key32[16..32]));
    for (s_idx, sec_chunk) in data.chunks_mut(0x200).enumerate() {
        let mut tweak = [0u8; 16];
        tweak[8..16].copy_from_slice(&(sector.wrapping_add(s_idx as u64)).to_be_bytes());
        tweak_cipher.encrypt_block(GenericArray::from_mut_slice(&mut tweak));
        for blk in sec_chunk.chunks_exact_mut(16) {
            for i in 0..16 {
                blk[i] ^= tweak[i];
            }
            if decrypt {
                data_cipher.decrypt_block(GenericArray::from_mut_slice(blk));
            } else {
                data_cipher.encrypt_block(GenericArray::from_mut_slice(blk));
            }
            for i in 0..16 {
                blk[i] ^= tweak[i];
            }
            gf128_mul_alpha(&mut tweak);
        }
    }
    Ok(())
}

pub fn aes128_xts_nintendo_decrypt(key32: &[u8; 32], sector: u64, data: &mut [u8]) -> Result<()> {
    #[cfg(target_vendor = "apple")]
    {
        aes128_xts_nintendo_op(true, key32, sector, data)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        aes128_xts_nintendo_op_rust(true, key32, sector, data)
    }
}

pub fn aes128_xts_nintendo_encrypt(key32: &[u8; 32], sector: u64, data: &mut [u8]) -> Result<()> {
    #[cfg(target_vendor = "apple")]
    {
        aes128_xts_nintendo_op(false, key32, sector, data)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        aes128_xts_nintendo_op_rust(false, key32, sector, data)
    }
}

// ---------- Apple libcompression (-lcompression) ----------

pub const COMPRESSION_LZ4_RAW: u32 = 0x0101;
pub const COMPRESSION_ZLIB: u32 = 0x0205;
pub const COMPRESSION_LZMA: u32 = 0x0306;

#[cfg(target_vendor = "apple")]
extern "C" {
    fn compression_decode_buffer(
        dst_buffer: *mut u8,
        dst_size: usize,
        src_buffer: *const u8,
        src_size: usize,
        scratch_buffer: *mut c_void,
        algorithm: u32,
    ) -> usize;
    fn compression_encode_buffer(
        dst_buffer: *mut u8,
        dst_size: usize,
        src_buffer: *const u8,
        src_size: usize,
        scratch_buffer: *mut c_void,
        algorithm: u32,
    ) -> usize;
}

pub fn lz4_raw_decompress(src: &[u8], expected_len: usize) -> Result<Vec<u8>> {
    if expected_len == 0 {
        return Ok(Vec::new());
    }
    if expected_len > MAX_DECOMPRESS_BYTES {
        bail!("LZ4 raw decompress expected_len {expected_len} exceeds limit ({MAX_DECOMPRESS_BYTES})");
    }
    if src.is_empty() {
        bail!("LZ4 raw decompress: empty source for expected_len={expected_len}");
    }
    #[cfg(target_vendor = "apple")]
    {
        let cap = expected_len
            .checked_add(16)
            .ok_or_else(|| anyhow::anyhow!("LZ4 raw decompress capacity overflow"))?;
        let mut out = Vec::new();
        out.try_reserve_exact(cap)
            .map_err(|e| anyhow::anyhow!("LZ4 raw decompress alloc failed for {cap} bytes: {e}"))?;
        out.resize(cap, 0);
        let got = unsafe {
            compression_decode_buffer(
                out.as_mut_ptr(),
                cap,
                src.as_ptr(),
                src.len(),
                ptr::null_mut(),
                COMPRESSION_LZ4_RAW,
            )
        };
        if got != expected_len {
            bail!("LZ4 raw decompress failed: got {got} bytes, expected {expected_len}");
        }
        out.truncate(got);
        Ok(out)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        let mut out = Vec::new();
        out.try_reserve_exact(expected_len)
            .map_err(|e| anyhow::anyhow!("LZ4 raw decompress alloc failed for {expected_len} bytes: {e}"))?;
        out.resize(expected_len, 0);
        let got = lz4_flex::block::decompress_into(src, &mut out)
            .map_err(|e| anyhow::anyhow!("LZ4 raw decompress failed: {e}"))?;
        if got != expected_len {
            bail!("LZ4 raw decompress failed: got {got} bytes, expected {expected_len}");
        }
        Ok(out)
    }
}

pub fn lz4_raw_compress(src: &[u8]) -> Result<Vec<u8>> {
    if src.is_empty() {
        return Ok(Vec::new());
    }
    #[cfg(target_vendor = "apple")]
    {
        let cap = src.len() + (src.len() / 255) + 64;
        let mut out = vec![0u8; cap];
        let got = unsafe {
            compression_encode_buffer(
                out.as_mut_ptr(),
                cap,
                src.as_ptr(),
                src.len(),
                ptr::null_mut(),
                COMPRESSION_LZ4_RAW,
            )
        };
        if got == 0 {
            bail!("LZ4 raw compress failed");
        }
        out.truncate(got);
        Ok(out)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        Ok(lz4_flex::block::compress(src))
    }
}

pub fn lzma_decompress(src: &[u8], expected_len: usize) -> Result<Vec<u8>> {
    if expected_len == 0 {
        return Ok(Vec::new());
    }
    if expected_len > MAX_DECOMPRESS_BYTES {
        bail!("LZMA decompress expected_len {expected_len} exceeds limit ({MAX_DECOMPRESS_BYTES})");
    }
    if src.is_empty() {
        bail!("LZMA decompress: empty source for expected_len={expected_len}");
    }
    #[cfg(target_vendor = "apple")]
    {
        let mut out = Vec::new();
        out.try_reserve_exact(expected_len)
            .map_err(|e| anyhow::anyhow!("LZMA decompress alloc failed for {expected_len} bytes: {e}"))?;
        out.resize(expected_len, 0);
        let got = unsafe {
            compression_decode_buffer(
                out.as_mut_ptr(),
                expected_len,
                src.as_ptr(),
                src.len(),
                ptr::null_mut(),
                COMPRESSION_LZMA,
            )
        };
        if got != expected_len {
            bail!("libcompression LZMA decompress failed: got {got} bytes, expected {expected_len}");
        }
        out.truncate(got);
        Ok(out)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        let _ = (src, expected_len);
        bail!("libcompression LZMA is only supported on Apple targets")
    }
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
