//! Pure-Rust GPU mesh index optimization and strip unrolling powered by `meshopt-rs`.
//!
//! Used for:
//! - Automatic GPU post-transform vertex-cache optimization of Switch 3D MiiModel
//!   `ShapeMid.dat` / `ShapeHigh.dat` submeshes during `extract-mii-model`,
//! - Triangle strip unrolling with arbitrary primitive-restart indices (`unstripify`),
//! - Offline/in-process `u16` and `u32` triangle list optimization (`nx18-fast mesh-opt`
//!   and `libnx18_ios_core` C-ABI).

use anyhow::{anyhow, bail, Context, Result};
use flate2::read::ZlibDecoder;
use flate2::write::ZlibEncoder;
use flate2::Compression;
use meshopt_rs::stripify::unstripify;
use meshopt_rs::vertex::cache::{analyze_vertex_cache, optimize_vertex_cache};
use std::collections::HashMap;
use std::io::{Read, Write};

const DEFAULT_GPU_CACHE_SIZE: usize = 16;
const MAX_CACHE_SIZE: usize = 1024;
const MAX_VERTEX_COUNT: usize = 16_777_216;
const MII_SHAPE_HEADER_END: usize = 0x14de0;
const MII_SHAPE_TABLE_OFFSET: usize = 0x6c;
const MII_SHAPE_ENTRY_SIZE: usize = 0x58;
const MII_SHAPE_ENTRY_COUNT: usize = 857;
const MII_SHAPE_STANDIN_INFLATED: usize = 0x20;
const MII_SHAPE_STANDIN_SIZE: usize = MII_SHAPE_HEADER_END + 43;
const MII_SHAPE_MAX_INFLATED: usize = 32 * 1024 * 1024;
const MII_SHAPE_BLOB_ALIGN: usize = 16;

/// Compute FIFO post-transform Average Cache Miss Ratio (misses per triangle).
pub fn compute_acmr(indices: &[u32], vertex_count: usize, cache_size: usize) -> f32 {
    if indices.len() < 3 || indices.len() % 3 != 0 || vertex_count == 0 {
        return 0.0;
    }
    let max_idx = indices.iter().copied().max().unwrap_or(0) as usize;
    if max_idx >= vertex_count {
        return 0.0;
    }
    let Some(eff_vcount) = max_idx.checked_add(1) else {
        return 0.0;
    };
    if eff_vcount > MAX_VERTEX_COUNT {
        return 0.0;
    }
    let cs = cache_size.clamp(3, MAX_CACHE_SIZE);
    analyze_vertex_cache(indices, eff_vcount, cs, 0, 0).acmr
}

/// Optimize a `u32` triangle-list index buffer for the GPU post-transform vertex cache.
pub fn optimize_vertex_cache_u32(indices: &[u32], vertex_count: usize) -> Result<Vec<u32>> {
    if indices.is_empty() {
        return Ok(Vec::new());
    }
    if indices.len() % 3 != 0 {
        bail!(
            "triangle index count {} is not a multiple of 3",
            indices.len()
        );
    }
    if indices.len() > u32::MAX as usize {
        bail!(
            "triangle index count {} exceeds u32::MAX",
            indices.len()
        );
    }
    let max_idx = indices.iter().copied().max().unwrap_or(0) as usize;
    if vertex_count <= max_idx {
        bail!(
            "vertex_count {} must exceed max index {}",
            vertex_count,
            max_idx
        );
    }
    let eff_vcount = max_idx
        .checked_add(1)
        .ok_or_else(|| anyhow!("max index {} overflowed vertex count", max_idx))?;
    if eff_vcount > MAX_VERTEX_COUNT {
        bail!(
            "effective vertex count {} exceeds maximum supported {}",
            eff_vcount,
            MAX_VERTEX_COUNT
        );
    }
    let mut dst = Vec::new();
    dst.try_reserve_exact(indices.len())
        .with_context(|| format!("failed to allocate {} u32 output indices", indices.len()))?;
    dst.resize(indices.len(), 0u32);
    optimize_vertex_cache(&mut dst, indices, eff_vcount);
    Ok(dst)
}

/// Optimize a `u16` triangle-list index buffer for the GPU post-transform vertex cache.
pub fn optimize_vertex_cache_u16(indices: &[u16], vertex_count: usize) -> Result<Vec<u16>> {
    if indices.is_empty() {
        return Ok(Vec::new());
    }
    if indices.len() % 3 != 0 {
        bail!(
            "triangle index count {} is not a multiple of 3",
            indices.len()
        );
    }
    if indices.len() > u32::MAX as usize {
        bail!(
            "triangle index count {} exceeds u32::MAX",
            indices.len()
        );
    }
    let max_idx = indices.iter().copied().max().unwrap_or(0) as usize;
    if vertex_count <= max_idx {
        bail!(
            "vertex_count {} must exceed max index {}",
            vertex_count,
            max_idx
        );
    }
    // u16 indices can never address beyond 65535; clamp effective vertex count to avoid OOM
    // if a caller passes a huge vertex_count across FFI.
    let eff_vcount = max_idx + 1;
    let mut u32_indices = Vec::new();
    u32_indices
        .try_reserve_exact(indices.len())
        .with_context(|| format!("failed to allocate {} scratch u32 indices", indices.len()))?;
    u32_indices.extend(indices.iter().map(|&v| v as u32));
    let opt = optimize_vertex_cache_u32(&u32_indices, eff_vcount)?;
    let mut out = Vec::new();
    out.try_reserve_exact(opt.len())
        .with_context(|| format!("failed to allocate {} u16 output indices", opt.len()))?;
    for v in opt {
        out.push(u16::try_from(v).context("optimized index overflowed u16")?);
    }
    Ok(out)
}

/// Expand a `u32` triangle strip with an arbitrary `restart_index` (`0` disables restart)
/// into a non-degenerate `u32` triangle list preserving winding parity.
pub fn unstripify_u32(strip: &[u32], restart_index: u32) -> Result<Vec<u32>> {
    if strip.len() < 3 {
        return Ok(Vec::new());
    }
    let bound = (strip.len() - 2)
        .checked_mul(3)
        .ok_or_else(|| anyhow!("unstripify index bound overflow for {} indices", strip.len()))?;
    let bound_bytes = bound
        .checked_mul(std::mem::size_of::<u32>())
        .ok_or_else(|| anyhow!("unstripify byte size overflow for {} indices", strip.len()))?;
    if bound_bytes > isize::MAX as usize {
        bail!("unstripify allocation ({bound_bytes} bytes) exceeds isize::MAX");
    }
    let mut dst = Vec::new();
    dst.try_reserve_exact(bound)
        .with_context(|| format!("failed to allocate {bound} u32 indices for unstripify"))?;
    dst.resize(bound, 0u32);
    let written = unstripify(&mut dst, strip, restart_index);
    dst.truncate(written);
    Ok(dst)
}

/// Optimize a `u16` little-endian index buffer represented as raw bytes.
pub fn optimize_u16_bytes(idx_bytes: &[u8], vertex_count: usize) -> Result<Vec<u8>> {
    if idx_bytes.len() % 2 != 0 {
        bail!("u16 index byte length {} is odd", idx_bytes.len());
    }
    let mut indices = Vec::new();
    indices
        .try_reserve_exact(idx_bytes.len() / 2)
        .context("failed to allocate u16 index input buffer")?;
    for chunk in idx_bytes.chunks_exact(2) {
        indices.push(u16::from_le_bytes([chunk[0], chunk[1]]));
    }
    let opt = optimize_vertex_cache_u16(&indices, vertex_count)?;
    let out_bytes = opt
        .len()
        .checked_mul(2)
        .ok_or_else(|| anyhow!("u16 output byte length overflow"))?;
    let mut out = Vec::new();
    out.try_reserve_exact(out_bytes)
        .context("failed to allocate u16 output byte buffer")?;
    for v in opt {
        out.extend_from_slice(&v.to_le_bytes());
    }
    Ok(out)
}

/// Unstripify a `u32` little-endian triangle strip represented as raw bytes.
pub fn unstripify_u32_bytes(strip_bytes: &[u8], restart_index: u32) -> Result<Vec<u8>> {
    if strip_bytes.len() % 4 != 0 {
        bail!(
            "u32 strip byte length {} is not a multiple of 4",
            strip_bytes.len()
        );
    }
    let mut strip = Vec::new();
    strip
        .try_reserve_exact(strip_bytes.len() / 4)
        .context("failed to allocate u32 strip input buffer")?;
    for chunk in strip_bytes.chunks_exact(4) {
        strip.push(u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
    }
    let tris = unstripify_u32(&strip, restart_index)?;
    let out_bytes = tris
        .len()
        .checked_mul(4)
        .ok_or_else(|| anyhow!("u32 triangle output byte length overflow"))?;
    if out_bytes > isize::MAX as usize {
        bail!("u32 triangle output allocation ({out_bytes} bytes) exceeds isize::MAX");
    }
    let mut out = Vec::new();
    out.try_reserve_exact(out_bytes)
        .context("failed to allocate u32 triangle output byte buffer")?;
    for v in tris {
        out.extend_from_slice(&v.to_le_bytes());
    }
    Ok(out)
}

#[derive(Copy, Clone)]
struct ShapeTableEntry {
    table_index: usize,
    off: usize,
    end: usize,
    inf: usize,
    sto: usize,
    attrs: [(usize, usize); 5],
    idx_off: usize,
    idx_sz: usize,
}

fn read_u32_le(data: &[u8], off: usize) -> Option<usize> {
    let slice = data.get(off..off.checked_add(4)?)?;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]) as usize)
}

fn is_valid_zlib_header(comp: &[u8]) -> bool {
    if comp.len() < 2 {
        return false;
    }
    let cmf = comp[0];
    let flg = comp[1];
    (cmf & 0x0f) == 8 && (cmf >> 4) <= 7 && ((cmf as u16) * 256 + (flg as u16)) % 31 == 0
}

/// Optimize all populated 3D submeshes in a Switch MiiModel `ShapeMid.dat` / `ShapeHigh.dat`
/// archive for GPU post-transform vertex cache locality (`meshopt-rs`).
///
/// Preserves the `[0..0x14de0]` header (including faceline transforms at `0x14c24`),
/// `inflatedSize`, vertex positions, normals, and UVs verbatim, updating only the
/// reordered `u16` index triples inside each submesh, each entry's 16-byte-aligned
/// `(offset, storedSize)`, and `fileSize` at `0x08..0x0c` when present.
///
/// If the file does not contain real RFC-1950 zlib submesh streams (e.g. synthetic test
/// fixtures), or optimization would shrink the file to or below the stand-in size threshold,
/// returns the original bytes unchanged with `0` optimized submeshes.
pub fn optimize_mii_shape_dat_bytes(dat: &[u8]) -> Result<(Vec<u8>, usize)> {
    if dat.len() <= MII_SHAPE_HEADER_END {
        return Ok((dat.to_vec(), 0));
    }

    let mut entries: Vec<ShapeTableEntry> = Vec::new();
    for idx in 0..MII_SHAPE_ENTRY_COUNT {
        let Some(base_rel) = idx.checked_mul(MII_SHAPE_ENTRY_SIZE) else {
            return Ok((dat.to_vec(), 0));
        };
        let Some(base) = MII_SHAPE_TABLE_OFFSET.checked_add(base_rel) else {
            return Ok((dat.to_vec(), 0));
        };
        let Some(entry_end) = base.checked_add(MII_SHAPE_ENTRY_SIZE) else {
            return Ok((dat.to_vec(), 0));
        };
        if entry_end > MII_SHAPE_HEADER_END {
            break;
        }
        let (Some(off), Some(inf), Some(sto), Some(idx_off), Some(idx_sz)) = (
            read_u32_le(dat, base + 0x00),
            read_u32_le(dat, base + 0x04),
            read_u32_le(dat, base + 0x08),
            read_u32_le(dat, base + 0x38),
            read_u32_le(dat, base + 0x3c),
        ) else {
            return Ok((dat.to_vec(), 0));
        };
        let mut attrs = [(0usize, 0usize); 5];
        for (k, slot) in attrs.iter_mut().enumerate() {
            let (Some(a_off), Some(a_sz)) = (
                read_u32_le(dat, base + 0x10 + k * 4),
                read_u32_le(dat, base + 0x24 + k * 4),
            ) else {
                return Ok((dat.to_vec(), 0));
            };
            *slot = (a_off, a_sz);
        }
        if sto == 0 {
            continue;
        }
        let Some(end) = off.checked_add(sto) else {
            return Ok((dat.to_vec(), 0));
        };
        if off < MII_SHAPE_HEADER_END || end > dat.len() || inf == 0 || inf > MII_SHAPE_MAX_INFLATED
        {
            return Ok((dat.to_vec(), 0));
        }
        entries.push(ShapeTableEntry {
            table_index: idx,
            off,
            end,
            inf,
            sto,
            attrs,
            idx_off,
            idx_sz,
        });
    }

    if entries.is_empty() {
        return Ok((dat.to_vec(), 0));
    }

    // Deduplicate blobs keyed by (off, sto, inf, pos_off, pos_sz, idx_off, idx_sz)
    // so identical shared submeshes stay shared without aliasing mismatched metadata.
    let mut new_blobs: HashMap<(usize, usize, usize, usize, usize, usize, usize), (u32, u32)> =
        HashMap::new();
    let mut out = dat[..MII_SHAPE_HEADER_END].to_vec();
    let mut optimized_count = 0usize;

    for ent in &entries {
        let (pos_off, pos_sz) = ent.attrs[0];
        let blob_key = (
            ent.off,
            ent.sto,
            ent.inf,
            pos_off,
            pos_sz,
            ent.idx_off,
            ent.idx_sz,
        );
        if let Some(&(new_off_u32, new_sto_u32)) = new_blobs.get(&blob_key) {
            let base = MII_SHAPE_TABLE_OFFSET + ent.table_index * MII_SHAPE_ENTRY_SIZE;
            out[base..base + 4].copy_from_slice(&new_off_u32.to_le_bytes());
            out[base + 8..base + 12].copy_from_slice(&new_sto_u32.to_le_bytes());
            continue;
        }

        let comp = &dat[ent.off..ent.end];
        if !is_valid_zlib_header(comp) {
            // Non-zlib fixture or unknown compression layout: preserve input verbatim.
            return Ok((dat.to_vec(), 0));
        }

        // Only recompress entries whose original zlib stream uses a 15-bit window
        // (CMF high nibble == 7); smaller windowBits streams must stay verbatim so
        // nn::mii's fixed-size inflate scratch buffer never rejects them.
        let can_recompress_15bit = (comp[0] >> 4) == 7;
        let mut did_opt = false;
        let mut raw = Vec::new();

        if can_recompress_15bit {
            let cap_limit = (ent.inf as u64).saturating_add(1);
            let mut decoder = ZlibDecoder::new(comp).take(cap_limit);
            if raw.try_reserve_exact(ent.inf).is_err()
                || decoder.read_to_end(&mut raw).is_err()
                || raw.len() != ent.inf
            {
                // Corrupt stream, zlib bomb, or mismatched inflated size: preserve input verbatim.
                return Ok((dat.to_vec(), 0));
            }

            if ent.inf > MII_SHAPE_STANDIN_INFLATED
                && pos_sz >= 24
                && pos_sz % 8 == 0
                && ent.idx_sz >= 6
                && ent.idx_sz % 6 == 0
            {
                if let (Some(pos_end), Some(idx_end)) =
                    (pos_off.checked_add(pos_sz), ent.idx_off.checked_add(ent.idx_sz))
                {
                    let attrs_valid_and_disjoint = ent.attrs.iter().all(|&(a_off, a_sz)| {
                        if a_sz == 0 {
                            return true;
                        }
                        let Some(a_end) = a_off.checked_add(a_sz) else {
                            return false;
                        };
                        a_end <= raw.len() && (idx_end <= a_off || a_end <= ent.idx_off)
                    });
                    if pos_end <= raw.len() && idx_end <= raw.len() && attrs_valid_and_disjoint {
                        let vcount = pos_sz / 8;
                        let icount = ent.idx_sz / 2;
                        let mut indices = Vec::new();
                        if indices.try_reserve_exact(icount).is_ok() {
                            let mut valid_indices = true;
                            for c in raw[ent.idx_off..idx_end].chunks_exact(2) {
                                let v = u16::from_le_bytes([c[0], c[1]]);
                                if (v as usize) >= vcount {
                                    valid_indices = false;
                                    break;
                                }
                                indices.push(v);
                            }
                            if valid_indices {
                                if let Ok(opt) = optimize_vertex_cache_u16(&indices, vcount) {
                                    if opt != indices {
                                        for (slot, v) in raw[ent.idx_off..idx_end]
                                            .chunks_exact_mut(2)
                                            .zip(opt.into_iter())
                                        {
                                            slot.copy_from_slice(&v.to_le_bytes());
                                        }
                                        did_opt = true;
                                        optimized_count += 1;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let recompressed: Vec<u8> = if did_opt {
            let mut enc = ZlibEncoder::new(Vec::new(), Compression::default());
            enc.write_all(&raw)
                .map_err(|e| anyhow!("zlib encode failed: {e}"))?;
            enc.finish()
                .map_err(|e| anyhow!("zlib finish failed: {e}"))?
        } else {
            comp.to_vec()
        };

        let pad = (MII_SHAPE_BLOB_ALIGN - (out.len() % MII_SHAPE_BLOB_ALIGN)) % MII_SHAPE_BLOB_ALIGN;
        if pad > 0 {
            out.resize(out.len() + pad, 0u8);
        }

        let new_off = out.len();
        let new_sto = recompressed.len();
        let new_off_u32 = u32::try_from(new_off).context("Shape.dat offset overflowed u32")?;
        let new_sto_u32 = u32::try_from(new_sto).context("Shape.dat size overflowed u32")?;
        out.extend_from_slice(&recompressed);

        let base = MII_SHAPE_TABLE_OFFSET + ent.table_index * MII_SHAPE_ENTRY_SIZE;
        out[base..base + 4].copy_from_slice(&new_off_u32.to_le_bytes());
        out[base + 8..base + 12].copy_from_slice(&new_sto_u32.to_le_bytes());
        new_blobs.insert(blob_key, (new_off_u32, new_sto_u32));
    }

    if optimized_count == 0 || out.len() <= MII_SHAPE_STANDIN_SIZE {
        return Ok((dat.to_vec(), 0));
    }
    if read_u32_le(dat, 0x08) == Some(dat.len()) {
        let file_sz_u32 = u32::try_from(out.len()).context("Shape.dat fileSize overflowed u32")?;
        out[0x08..0x0c].copy_from_slice(&file_sz_u32.to_le_bytes());
    }
    Ok((out, optimized_count))
}

/// Default GPU FIFO vertex-cache size used for ACMR reporting.
pub const fn default_cache_size() -> usize {
    DEFAULT_GPU_CACHE_SIZE
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_shuffled_grid_mesh(grid: usize) -> (Vec<u16>, usize) {
        let mut tris: Vec<[u16; 3]> = Vec::new();
        let stride = grid + 1;
        for y in 0..grid {
            for x in 0..grid {
                let v00 = (y * stride + x) as u16;
                let v10 = (y * stride + x + 1) as u16;
                let v01 = ((y + 1) * stride + x) as u16;
                let v11 = ((y + 1) * stride + x + 1) as u16;
                tris.push([v00, v10, v11]);
                tris.push([v00, v11, v01]);
            }
        }
        // Deterministically scramble triangle order to simulate a cache-hostile index buffer.
        let n = tris.len();
        let mut scrambled = Vec::with_capacity(n * 3);
        let mut idx = 0usize;
        for _ in 0..n {
            let t = tris[idx];
            scrambled.extend_from_slice(&t);
            idx = (idx + 37) % n;
        }
        (scrambled, stride * stride)
    }

    #[test]
    fn optimize_vertex_cache_improves_acmr_and_preserves_triangles() {
        let (indices, vcount) = build_shuffled_grid_mesh(20);
        let u32_before: Vec<u32> = indices.iter().map(|&v| v as u32).collect();
        let acmr_before = compute_acmr(&u32_before, vcount, DEFAULT_GPU_CACHE_SIZE);

        let opt_u16 = optimize_vertex_cache_u16(&indices, vcount).expect("optimize ok");
        let u32_after: Vec<u32> = opt_u16.iter().map(|&v| v as u32).collect();
        let acmr_after = compute_acmr(&u32_after, vcount, DEFAULT_GPU_CACHE_SIZE);

        assert!(
            acmr_after < acmr_before,
            "expected lower ACMR: before={acmr_before}, after={acmr_after}"
        );
        assert!(acmr_after < 1.1, "expected tight ACMR < 1.1, got {acmr_after}");

        // Exact multiset of triangles (including winding order) must be preserved.
        let mut set_before: Vec<[u16; 3]> =
            indices.chunks_exact(3).map(|c| [c[0], c[1], c[2]]).collect();
        let mut set_after: Vec<[u16; 3]> =
            opt_u16.chunks_exact(3).map(|c| [c[0], c[1], c[2]]).collect();
        set_before.sort_unstable();
        set_after.sort_unstable();
        assert_eq!(set_before, set_after);
    }

    #[test]
    fn unstripify_handles_disabled_and_custom_restart_indices() {
        // restart_index = 0 disables restart: vertex 0 is a real vertex, not a restart marker.
        let strip_no_restart = [0u32, 1, 2, 3];
        let tris = unstripify_u32(&strip_no_restart, 0).expect("unstripify ok");
        assert_eq!(tris, vec![0, 1, 2, 2, 1, 3]);

        // 8-bit NVN restart index 0xFF splits two independent strips.
        let strip_u8_restart = [0u32, 1, 2, 3, 0xFF, 4, 5, 6, 7];
        let tris_ff = unstripify_u32(&strip_u8_restart, 0xFF).expect("unstripify ok");
        assert_eq!(tris_ff, vec![0, 1, 2, 2, 1, 3, 4, 5, 6, 6, 5, 7]);

        // 16-bit restart index 0xFFFF splits strips and drops degenerates.
        let strip_u16 = [10u32, 11, 12, 12, 0xFFFF, 20, 21, 22];
        let tris_ffff = unstripify_u32(&strip_u16, 0xFFFF).expect("unstripify ok");
        assert_eq!(tris_ffff, vec![10, 11, 12, 20, 21, 22]);

        // Short strips (< 3 indices) never panic.
        assert!(unstripify_u32(&[], 0).unwrap().is_empty());
        assert!(unstripify_u32(&[0, 1], 0).unwrap().is_empty());
    }

    #[test]
    fn optimize_mii_shape_dat_optimizes_real_zlib_and_skips_synthetic_zeroes() {
        let (indices, vcount) = build_shuffled_grid_mesh(12);
        let pos_sz = vcount * 8;
        let idx_sz = indices.len() * 2;
        let mut raw_submesh = vec![0u8; pos_sz + idx_sz];
        for i in 0..vcount {
            let o = i * 8;
            raw_submesh[o..o + 2].copy_from_slice(&0x3c00u16.to_le_bytes()); // 1.0f16
        }
        for (slot, &idx) in raw_submesh[pos_sz..].chunks_exact_mut(2).zip(indices.iter()) {
            slot.copy_from_slice(&idx.to_le_bytes());
        }

        let mut enc = ZlibEncoder::new(Vec::new(), Compression::default());
        enc.write_all(&raw_submesh).unwrap();
        let comp = enc.finish().unwrap();

        let mut shape_dat = vec![0u8; MII_SHAPE_HEADER_END];
        // Stamp distinctive faceline transform bytes at 0x14c24 to ensure they survive untouched.
        shape_dat[0x14c24..0x14c28].copy_from_slice(&42.5f32.to_le_bytes());
        let face0 = MII_SHAPE_TABLE_OFFSET + 4 * MII_SHAPE_ENTRY_SIZE;
        shape_dat[face0..face0 + 4].copy_from_slice(&(MII_SHAPE_HEADER_END as u32).to_le_bytes());
        shape_dat[face0 + 4..face0 + 8].copy_from_slice(&(raw_submesh.len() as u32).to_le_bytes());
        shape_dat[face0 + 8..face0 + 12].copy_from_slice(&(comp.len() as u32).to_le_bytes());
        shape_dat[face0 + 0x10..face0 + 0x14].copy_from_slice(&0u32.to_le_bytes());
        shape_dat[face0 + 0x24..face0 + 0x28].copy_from_slice(&(pos_sz as u32).to_le_bytes());
        shape_dat[face0 + 0x38..face0 + 0x3c].copy_from_slice(&(pos_sz as u32).to_le_bytes());
        shape_dat[face0 + 0x3c..face0 + 0x40].copy_from_slice(&(idx_sz as u32).to_le_bytes());
        shape_dat.extend_from_slice(&comp);

        let (opt_dat, opt_n) = optimize_mii_shape_dat_bytes(&shape_dat).expect("optimize ok");
        assert_eq!(opt_n, 1);
        assert_eq!(&opt_dat[0x14c24..0x14c28], &42.5f32.to_le_bytes());

        // Inflate optimized submesh and verify positions unchanged + ACMR improved.
        let new_off = read_u32_le(&opt_dat, face0).unwrap();
        let new_inf = read_u32_le(&opt_dat, face0 + 4).unwrap();
        let new_sto = read_u32_le(&opt_dat, face0 + 8).unwrap();
        assert_eq!(new_inf, raw_submesh.len());
        let mut dec = ZlibDecoder::new(&opt_dat[new_off..new_off + new_sto]);
        let mut out_raw = Vec::new();
        dec.read_to_end(&mut out_raw).unwrap();
        assert_eq!(out_raw.len(), raw_submesh.len());
        assert_eq!(&out_raw[..pos_sz], &raw_submesh[..pos_sz]);

        let before_u32: Vec<u32> = indices.iter().map(|&v| v as u32).collect();
        let after_u32: Vec<u32> = out_raw[pos_sz..]
            .chunks_exact(2)
            .map(|c| u16::from_le_bytes([c[0], c[1]]) as u32)
            .collect();
        assert!(
            compute_acmr(&after_u32, vcount, DEFAULT_GPU_CACHE_SIZE)
                < compute_acmr(&before_u32, vcount, DEFAULT_GPU_CACHE_SIZE)
        );

        // Synthetic zero-filled fixture must pass through untouched.
        let mut synth = vec![0u8; MII_SHAPE_HEADER_END + 192];
        synth[face0..face0 + 4].copy_from_slice(&(MII_SHAPE_HEADER_END as u32).to_le_bytes());
        synth[face0 + 4..face0 + 8].copy_from_slice(&0x100u32.to_le_bytes());
        synth[face0 + 8..face0 + 12].copy_from_slice(&64u32.to_le_bytes());
        let (unchanged, count0) = optimize_mii_shape_dat_bytes(&synth).expect("skip ok");
        assert_eq!(count0, 0);
        assert_eq!(unchanged, synth);
    }

    #[test]
    fn huge_vertex_count_and_u32_max_index_never_oom_or_panic() {
        // Huge vertex_count with small indices succeeds safely by clamping effective vertex count.
        let u16_tris = [0u16, 1, 2, 2, 1, 3];
        let opt16 = optimize_vertex_cache_u16(&u16_tris, usize::MAX).expect("u16 huge vcount ok");
        assert_eq!(opt16.len(), 6);
        let opt16_b = optimize_u16_bytes(
            &u16_tris
                .iter()
                .flat_map(|v| v.to_le_bytes())
                .collect::<Vec<_>>(),
            1usize << 40,
        )
        .expect("u16 bytes huge vcount ok");
        assert_eq!(opt16_b.len(), 12);

        let u32_tris = [0u32, 1, 2, 2, 1, 3];
        let opt32 = optimize_vertex_cache_u32(&u32_tris, usize::MAX).expect("u32 huge vcount ok");
        assert_eq!(opt32.len(), 6);

        // compute_acmr tolerates huge vertex_count and cache_size == usize::MAX without overflow/OOM.
        let acmr = compute_acmr(&u32_tris, usize::MAX, usize::MAX);
        assert!(acmr > 0.0 && acmr.is_finite());

        // u32::MAX index exceeds MAX_VERTEX_COUNT and returns Err instead of allocating 64 GiB.
        assert!(optimize_vertex_cache_u32(&[0, 1, u32::MAX], usize::MAX).is_err());
        assert_eq!(compute_acmr(&[0, 1, u32::MAX], usize::MAX, 16), 0.0);

        // Out-of-bounds vertex_count and non-multiple-of-3 indices return Err cleanly.
        assert!(optimize_vertex_cache_u16(&[0, 1, 2], 0).is_err());
        assert!(optimize_vertex_cache_u16(&[0, 1, 2], 2).is_err());
        assert!(optimize_vertex_cache_u16(&[0, 1], 4).is_err());
        assert!(optimize_vertex_cache_u32(&[0, 1, 5], 5).is_err());
        assert!(optimize_vertex_cache_u32(&[], 0).unwrap().is_empty());
    }

    #[test]
    fn unstripify_restart_and_parity_edge_cases() {
        // Leading, trailing, consecutive, and all-restart sequences.
        assert_eq!(
            unstripify_u32(&[0xFF, 0, 1, 2, 3], 0xFF).unwrap(),
            vec![0, 1, 2, 2, 1, 3]
        );
        assert_eq!(
            unstripify_u32(&[0, 1, 2, 0xFF], 0xFF).unwrap(),
            vec![0, 1, 2]
        );
        assert_eq!(
            unstripify_u32(&[0, 1, 2, 0xFF, 0xFF, 3, 4, 5], 0xFF).unwrap(),
            vec![0, 1, 2, 3, 4, 5]
        );
        assert!(unstripify_u32(&[0xFF, 0xFF, 0xFF], 0xFF).unwrap().is_empty());

        // < 3 vertices between restarts produce no triangles.
        assert_eq!(
            unstripify_u32(&[0, 1, 0xFF, 2, 0xFF, 3, 4, 5], 0xFF).unwrap(),
            vec![3, 4, 5]
        );

        // Parity resets cleanly after both even-triangle (4 verts) and odd-triangle (5 verts) strips.
        assert_eq!(
            unstripify_u32(&[0, 1, 2, 3, 4, 0xFF, 5, 6, 7, 8], 0xFF).unwrap(),
            vec![0, 1, 2, 2, 1, 3, 2, 3, 4, 5, 6, 7, 7, 6, 8]
        );

        // u32::MAX restart index works identically.
        assert_eq!(
            unstripify_u32(&[0, 1, 2, 3, u32::MAX, 4, 5, 6, 7], u32::MAX).unwrap(),
            vec![0, 1, 2, 2, 1, 3, 4, 5, 6, 6, 5, 7]
        );

        // Degenerate triangles are skipped without perturbing parity of subsequent triangles.
        assert_eq!(
            unstripify_u32(&[10, 11, 12, 12, 13, 14], 0).unwrap(),
            vec![10, 11, 12, 13, 12, 14]
        );

        // Matches meshopt_rs::stripify::unstripify_bound for valid lengths.
        assert_eq!((10usize - 2) * 3, meshopt_rs::stripify::unstripify_bound(10));
    }

    fn build_raw_submesh(indices: &[u16], vcount: usize) -> (Vec<u8>, usize, usize) {
        let pos_sz = vcount * 8;
        let idx_sz = indices.len() * 2;
        let mut raw = vec![0u8; pos_sz + idx_sz];
        for i in 0..vcount {
            let o = i * 8;
            raw[o..o + 2].copy_from_slice(&0x3c00u16.to_le_bytes());
        }
        for (slot, &idx) in raw[pos_sz..].chunks_exact_mut(2).zip(indices.iter()) {
            slot.copy_from_slice(&idx.to_le_bytes());
        }
        (raw, pos_sz, idx_sz)
    }

    fn write_shape_entry(
        dat: &mut [u8],
        entry_idx: usize,
        off: u32,
        inf: u32,
        sto: u32,
        pos_off: u32,
        pos_sz: u32,
        idx_off: u32,
        idx_sz: u32,
    ) {
        let base = MII_SHAPE_TABLE_OFFSET + entry_idx * MII_SHAPE_ENTRY_SIZE;
        dat[base..base + 4].copy_from_slice(&off.to_le_bytes());
        dat[base + 4..base + 8].copy_from_slice(&inf.to_le_bytes());
        dat[base + 8..base + 12].copy_from_slice(&sto.to_le_bytes());
        dat[base + 0x10..base + 0x14].copy_from_slice(&pos_off.to_le_bytes());
        dat[base + 0x24..base + 0x28].copy_from_slice(&pos_sz.to_le_bytes());
        dat[base + 0x38..base + 0x3c].copy_from_slice(&idx_off.to_le_bytes());
        dat[base + 0x3c..base + 0x40].copy_from_slice(&idx_sz.to_le_bytes());
    }

    fn compress_stored_zlib(raw: &[u8]) -> Vec<u8> {
        let mut out = vec![0x78u8, 0x01];
        let mut pos = 0usize;
        while pos < raw.len() || (raw.is_empty() && pos == 0) {
            let chunk = (raw.len() - pos).min(65535);
            let is_last = if pos + chunk >= raw.len() { 1u8 } else { 0u8 };
            out.push(is_last);
            let len = chunk as u16;
            let nlen = !len;
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(&nlen.to_le_bytes());
            out.extend_from_slice(&raw[pos..pos + chunk]);
            pos += chunk;
            if raw.is_empty() {
                break;
            }
        }
        let mut s1: u32 = 1;
        let mut s2: u32 = 0;
        for &b in raw {
            s1 = (s1 + b as u32) % 65521;
            s2 = (s2 + s1) % 65521;
        }
        let adler = (s2 << 16) | s1;
        out.extend_from_slice(&adler.to_be_bytes());
        out
    }

    #[test]
    fn optimize_mii_shape_dat_rejects_zlib_bomb_and_overlapping_attrs() {
        // 1. Zlib bomb: header claims inf=128, but stream inflates to 8 MiB of zeros.
        let bomb_payload = vec![0u8; 8 * 1024 * 1024];
        let mut enc = ZlibEncoder::new(Vec::new(), Compression::best());
        enc.write_all(&bomb_payload).unwrap();
        let bomb_comp = enc.finish().unwrap();

        let mut bomb_dat = vec![0u8; MII_SHAPE_HEADER_END];
        write_shape_entry(
            &mut bomb_dat,
            4,
            MII_SHAPE_HEADER_END as u32,
            128,
            bomb_comp.len() as u32,
            0,
            64,
            64,
            60,
        );
        bomb_dat.extend_from_slice(&bomb_comp);
        let (out_bomb, cnt_bomb) = optimize_mii_shape_dat_bytes(&bomb_dat).expect("bomb fallback");
        assert_eq!(cnt_bomb, 0);
        assert_eq!(out_bomb, bomb_dat);

        // 2. Overlapping pos and idx ranges must NOT mutate vertex position bytes.
        let (indices, vcount) = build_shuffled_grid_mesh(6);
        let pos_sz = vcount * 8;
        let idx_sz = indices.len() * 2;
        let mut raw = vec![0u8; pos_sz + idx_sz];
        // Fill indices starting at offset 0 (overlapping pos at 0..pos_sz).
        for (slot, &idx) in raw[..idx_sz].chunks_exact_mut(2).zip(indices.iter()) {
            slot.copy_from_slice(&idx.to_le_bytes());
        }
        let mut enc2 = ZlibEncoder::new(Vec::new(), Compression::default());
        enc2.write_all(&raw).unwrap();
        let comp2 = enc2.finish().unwrap();

        let mut overlap_dat = vec![0u8; MII_SHAPE_HEADER_END];
        write_shape_entry(
            &mut overlap_dat,
            4,
            MII_SHAPE_HEADER_END as u32,
            raw.len() as u32,
            comp2.len() as u32,
            0,
            pos_sz as u32,
            0, // overlaps pos!
            idx_sz as u32,
        );
        overlap_dat.extend_from_slice(&comp2);
        let (out_ov, cnt_ov) = optimize_mii_shape_dat_bytes(&overlap_dat).expect("overlap fallback");
        assert_eq!(cnt_ov, 0);
        assert_eq!(out_ov, overlap_dat);
    }

    #[test]
    fn optimize_mii_shape_dat_updates_filesize_aligns_16b_and_skips_non15bit_cmf() {
        let (indices_a, vcount_a) = build_shuffled_grid_mesh(10);
        let (raw_a, pos_sz_a, idx_sz_a) = build_raw_submesh(&indices_a, vcount_a);
        let mut enc_a = ZlibEncoder::new(Vec::new(), Compression::default());
        enc_a.write_all(&raw_a).unwrap();
        let comp_a = enc_a.finish().unwrap();

        let (indices_b, vcount_b) = build_shuffled_grid_mesh(8);
        let (raw_b, pos_sz_b, idx_sz_b) = build_raw_submesh(&indices_b, vcount_b);
        let mut enc_b = ZlibEncoder::new(Vec::new(), Compression::default());
        enc_b.write_all(&raw_b).unwrap();
        let comp_b = enc_b.finish().unwrap();

        // Synthetic non-15-bit zlib CMF (0x48 = windowBits 12, valid header check with flg=0x0d: 0x480d % 31 == 0).
        let mut comp_12bit = comp_b.clone();
        comp_12bit[0] = 0x48;
        comp_12bit[1] = 0x0d;
        assert!(is_valid_zlib_header(&comp_12bit));

        let mut dat = vec![0u8; MII_SHAPE_HEADER_END];
        let off_a = dat.len() as u32;
        dat.extend_from_slice(&comp_a);
        let off_b = dat.len() as u32;
        dat.extend_from_slice(&comp_b);
        let off_c = dat.len() as u32;
        dat.extend_from_slice(&comp_12bit);

        // Stamp NFSR fileSize at 0x08..0x0c matching dat.len().
        let orig_dat_len = dat.len() as u32;
        dat[0x00..0x04].copy_from_slice(b"NFSR");
        dat[0x08..0x0c].copy_from_slice(&orig_dat_len.to_le_bytes());

        write_shape_entry(
            &mut dat,
            4,
            off_a,
            raw_a.len() as u32,
            comp_a.len() as u32,
            0,
            pos_sz_a as u32,
            pos_sz_a as u32,
            idx_sz_a as u32,
        );
        write_shape_entry(
            &mut dat,
            5,
            off_b,
            raw_b.len() as u32,
            comp_b.len() as u32,
            0,
            pos_sz_b as u32,
            pos_sz_b as u32,
            idx_sz_b as u32,
        );
        write_shape_entry(
            &mut dat,
            6,
            off_c,
            raw_b.len() as u32,
            comp_12bit.len() as u32,
            0,
            pos_sz_b as u32,
            pos_sz_b as u32,
            idx_sz_b as u32,
        );

        let (opt_dat, opt_n) = optimize_mii_shape_dat_bytes(&dat).expect("optimize ok");
        // Entries 4 and 5 optimized; entry 6 (12-bit CMF) preserved verbatim without recompression.
        assert_eq!(opt_n, 2);
        assert_eq!(read_u32_le(&opt_dat, 0x08), Some(opt_dat.len()));

        for eidx in [4usize, 5, 6] {
            let base = MII_SHAPE_TABLE_OFFSET + eidx * MII_SHAPE_ENTRY_SIZE;
            let o = read_u32_le(&opt_dat, base).unwrap();
            let s = read_u32_le(&opt_dat, base + 8).unwrap();
            assert_eq!(o % MII_SHAPE_BLOB_ALIGN, 0, "entry {eidx} offset not 16B aligned");
            assert!(o + s <= opt_dat.len());
            if eidx == 6 {
                assert_eq!(&opt_dat[o..o + s], comp_12bit.as_slice());
            }
        }
    }

    #[test]
    fn optimize_mii_shape_dat_guards_standin_size_and_unchanged_submeshes() {
        // 1. Small stored-zlib submesh (> MII_SHAPE_STANDIN_SIZE uncompressed) that would
        //    shrink below MII_SHAPE_STANDIN_SIZE when deflated must fall back to original bytes.
        let indices: Vec<u16> = vec![0, 1, 2, 3, 4, 5, 0, 2, 4, 1, 3, 5];
        let vcount = 6usize;
        let (raw, pos_sz, idx_sz) = build_raw_submesh(&indices, vcount);
        let stored_z = compress_stored_zlib(&raw);
        assert!(MII_SHAPE_HEADER_END + stored_z.len() > MII_SHAPE_STANDIN_SIZE);

        let mut dat = vec![0u8; MII_SHAPE_HEADER_END];
        write_shape_entry(
            &mut dat,
            4,
            MII_SHAPE_HEADER_END as u32,
            raw.len() as u32,
            stored_z.len() as u32,
            0,
            pos_sz as u32,
            pos_sz as u32,
            idx_sz as u32,
        );
        dat.extend_from_slice(&stored_z);

        // Verify recompression would shrink to <= MII_SHAPE_STANDIN_SIZE and trigger fallback.
        let opt_check = optimize_vertex_cache_u16(&indices, vcount).unwrap();
        assert_ne!(opt_check, indices, "fixture must trigger index reordering");
        let (opt_dat, opt_n) = optimize_mii_shape_dat_bytes(&dat).expect("standin guard ok");
        assert!(
            opt_dat.len() > MII_SHAPE_STANDIN_SIZE,
            "optimized Shape.dat must never shrink to stand-in size ({})",
            opt_dat.len()
        );
        assert_eq!(opt_n, 0);
        assert_eq!(opt_dat, dat);

        // 2. Already-optimal 1-triangle submesh (opt == indices) must not count as optimized.
        let tri1 = [0u16, 1, 2];
        let (raw1, pos_sz1, idx_sz1) = build_raw_submesh(&tri1, 3);
        let stored1 = compress_stored_zlib(&raw1);
        let mut dat1 = vec![0u8; MII_SHAPE_HEADER_END];
        write_shape_entry(
            &mut dat1,
            4,
            MII_SHAPE_HEADER_END as u32,
            raw1.len() as u32,
            stored1.len() as u32,
            0,
            pos_sz1 as u32,
            pos_sz1 as u32,
            idx_sz1 as u32,
        );
        dat1.extend_from_slice(&stored1);
        let (out1, cnt1) = optimize_mii_shape_dat_bytes(&dat1).expect("unchanged ok");
        assert_eq!(cnt1, 0);
        assert_eq!(out1, dat1);

        // 3. Secondary attribute (norm) overlapping idx must skip optimization without mutating data.
        let (indices_ov, vcount_ov) = build_shuffled_grid_mesh(6);
        let (raw_ov, pos_sz_ov, idx_sz_ov) = build_raw_submesh(&indices_ov, vcount_ov);
        let mut enc_ov = ZlibEncoder::new(Vec::new(), Compression::default());
        enc_ov.write_all(&raw_ov).unwrap();
        let comp_ov = enc_ov.finish().unwrap();
        let mut dat_norm_ov = vec![0u8; MII_SHAPE_HEADER_END];
        write_shape_entry(
            &mut dat_norm_ov,
            4,
            MII_SHAPE_HEADER_END as u32,
            raw_ov.len() as u32,
            comp_ov.len() as u32,
            0,
            pos_sz_ov as u32,
            pos_sz_ov as u32,
            idx_sz_ov as u32,
        );
        // Set norm attr (base+0x14 / base+0x28) to overlap idx at pos_sz_ov.
        let base4 = MII_SHAPE_TABLE_OFFSET + 4 * MII_SHAPE_ENTRY_SIZE;
        dat_norm_ov[base4 + 0x14..base4 + 0x18].copy_from_slice(&(pos_sz_ov as u32).to_le_bytes());
        dat_norm_ov[base4 + 0x28..base4 + 0x2c].copy_from_slice(&16u32.to_le_bytes());
        dat_norm_ov.extend_from_slice(&comp_ov);
        let (out_nov, cnt_nov) = optimize_mii_shape_dat_bytes(&dat_norm_ov).expect("norm overlap ok");
        assert_eq!(cnt_nov, 0);
        assert_eq!(out_nov, dat_norm_ov);
    }
}
