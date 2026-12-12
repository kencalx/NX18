// Block-linear textures deswizzled on the GPU (nvn_deswizzle_gpu.m)
#include <metal_stdlib>
using namespace metal;
struct P { ulong src_off, dst_off, base, pitch; uint row_bytes, rows, slices, th, td, gobs_x, gob2; };   // gob2: the Switch 2's order inside a GOB (nvn_gob_switch2)
kernel void deswz(device const uchar *src [[buffer(0)]], device uchar *dst [[buffer(1)]], constant P& p [[buffer(2)]], uint3 id [[thread_position_in_grid]]) {
 uint bh = 1u << p.th, bd = 1u << p.td, gobs_x = p.gobs_x, blocks_y = (p.rows + (8u * bh) - 1u) >> (3u + p.th);
 uint tid = id.x & 31u, gob_x = id.x >> 5, gob_y = id.y, z = id.z; uint xseg = p.gob2 ? ((tid >> 4) << 1) | ((tid >> 2) & 1u) : ((tid >> 4) << 1) | ((tid >> 1) & 1u), y = (gob_y << 3) | (p.gob2 ? (((tid >> 3) & 1u) << 2) | (tid & 3u) : (((tid >> 2) & 3u) << 1) | (tid & 1u)), x = (gob_x << 6) | (xseg << 4);
 if (x >= p.row_bytes || y >= p.rows || z >= p.slices) return;
 uint n = min(16u, p.row_bytes - x); ulong block = 512ul * bh * bd; ulong gob_in_block = ((ulong)(z & (bd - 1u)) << p.th) + (gob_y & (bh - 1u)); ulong so = p.src_off + p.base + ((ulong)(z >> p.td) * gobs_x * blocks_y + (gob_y >> p.th) * gobs_x + gob_x) * block + gob_in_block * 512ul + (ulong)tid * 16ul; ulong doff = p.dst_off + ((ulong)z * p.rows + y) * p.pitch + x;
 if (n == 16u && ((so | doff) & 15ul) == 0ul) *(device uint4 *)(dst + doff) = *(device const uint4 *)(src + so);
 else for (uint i = 0; i < n; i++) dst[doff + i] = src[so + i];
}
// Multi-layer 2D array / cube / 1D array single-dispatch deswizzle (64-byte param cell): flags = (th & 15) | ((td & 15) << 4) | ((gob2 & 1) << 8) | ((is_array & 1) << 9)
struct PL { ulong src_off, dst_off, base, src_layer_stride, dst_layer_stride; uint pitch, row_bytes, rows, layers, gobs_x, flags; };
kernel void deswz_layers(device const uchar *src [[buffer(0)]], device uchar *dst [[buffer(1)]], constant PL& p [[buffer(2)]], uint3 id [[thread_position_in_grid]]) {
 uint th = p.flags & 15u, gob2 = (p.flags >> 8) & 1u, bh = 1u << th;
 uint tid = id.x & 31u, gob_x = id.x >> 5, gob_y = id.y, z = id.z;
 uint xseg = gob2 ? ((tid >> 4) << 1) | ((tid >> 2) & 1u) : ((tid >> 4) << 1) | ((tid >> 1) & 1u);
 uint y = (gob_y << 3) | (gob2 ? (((tid >> 3) & 1u) << 2) | (tid & 3u) : (((tid >> 2) & 3u) << 1) | (tid & 1u));
 uint x = (gob_x << 6) | (xseg << 4);
 if (x >= p.row_bytes || y >= p.rows || z >= p.layers) return;
 uint n = min(16u, p.row_bytes - x);
 ulong so, doff;
 if (p.flags & 512u) {
  so = p.src_off + p.base + (ulong)z * p.src_layer_stride + ((ulong)(gob_y >> th) * p.gobs_x + gob_x) * (512ul * bh) + (ulong)(gob_y & (bh - 1u)) * 512ul + (ulong)tid * 16ul;
  doff = p.dst_off + (ulong)z * p.dst_layer_stride + (ulong)y * p.pitch + x;
 } else {
  uint td = (p.flags >> 4) & 15u, bd = 1u << td, blocks_y = (p.rows + (8u * bh) - 1u) >> (3u + th);
  ulong block = 512ul * bh * bd, gob_in_block = ((ulong)(z & (bd - 1u)) << th) + (gob_y & (bh - 1u));
  so = p.src_off + p.base + ((ulong)(z >> td) * p.gobs_x * blocks_y + (gob_y >> th) * p.gobs_x + gob_x) * block + gob_in_block * 512ul + (ulong)tid * 16ul;
  doff = p.dst_off + ((ulong)z * p.rows + y) * p.pitch + x;
 }
 if (n == 16u && ((so | doff) & 15ul) == 0ul) *(device uint4 *)(dst + doff) = *(device const uint4 *)(src + so);
 else for (uint i = 0; i < n; i++) dst[doff + i] = src[so + i];
}
// Batched 64 KB sparse-tile deswizzle (1 compute dispatch for ntiles tiles, including interior and partial edge tiles)
struct ST { uint raw_off, dst_off; ushort row_bytes, rows, tpitch; uchar th, gobs_x; };
struct S { ulong raw_base, dst_base; uint ntiles, gob2; };
kernel void deswz_sparse_tiles(device const uchar *raw [[buffer(0)]], device uchar *dst [[buffer(1)]], constant S& p [[buffer(2)]], device const ST *tiles [[buffer(3)]], uint3 id [[thread_position_in_grid]]) {
 if (id.z >= p.ntiles) return;
 ST t = tiles[id.z];
 uint gob_x = id.x >> 5, gob_y = id.y;
 if (gob_x >= t.gobs_x) return;
 uint tid = id.x & 31u;
 uint xseg = p.gob2 ? ((tid >> 4) << 1) | ((tid >> 2) & 1u) : ((tid >> 4) << 1) | ((tid >> 1) & 1u);
 uint y = (gob_y << 3) | (p.gob2 ? (((tid >> 3) & 1u) << 2) | (tid & 3u) : (((tid >> 2) & 3u) << 1) | (tid & 1u));
 uint x = (gob_x << 6) | (xseg << 4);
 if (x >= t.row_bytes || y >= t.rows) return;
 uint n = min(16u, (uint)t.row_bytes - x);
 ulong so = p.raw_base + (ulong)t.raw_off + ((ulong)gob_x << (9u + t.th)) + ((ulong)gob_y << 9) + ((ulong)tid << 4);
 ulong doff = p.dst_base + (ulong)t.dst_off + (ulong)y * t.tpitch + x;
 if (n == 16u && ((so | doff) & 15ul) == 0ul) *(device uint4 *)(dst + doff) = *(device const uint4 *)(raw + so);
 else for (uint i = 0; i < n; i++) dst[doff + i] = raw[so + i];
}
struct D { ulong src_off, base, layer_stride; uint width, height, layers, level, th, td, blocks_y, gobs_x, gob2; };
static inline ulong deswz_direct_off(constant D& p, uint x, uint y, uint z, bool is3d) {
 uint bh = 1u << p.th, gy = y >> 3;
 ulong off;
 if (is3d) {
  uint bd = 1u << p.td; ulong block = 512ul * bh * bd;
  off = p.src_off + p.base + ((ulong)(z >> p.td) * p.gobs_x * p.blocks_y + (ulong)(gy >> p.th) * p.gobs_x + (x >> 6)) * block + (((ulong)(z & (bd - 1u)) << p.th) + (ulong)(gy & (bh - 1u))) * 512ul;
 } else {
  off = p.src_off + p.base + ulong(z) * p.layer_stride + ((ulong)(gy >> p.th) * p.gobs_x + (x >> 6)) * (512ul * bh) + (ulong)(gy & (bh - 1u)) * 512ul;
 }
 return off + (p.gob2 ? ((x & 63u) >> 5) * 256u + ((y & 7u) >> 2) * 128u + ((x & 31u) >> 4) * 64u + ((y & 3u) >> 1) * 32u + (y & 1u) * 16u + (x & 15u)
                      : ((x & 63u) >> 5) * 256u + ((y & 7u) >> 1) * 64u + ((x & 31u) >> 4) * 32u + (y & 1u) * 16u + (x & 15u));
}
kernel void deswz_direct_1(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture2d_array<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x, id.y, id.z, false);
 dst.write(uint4(uint(src[off]), 0u, 0u, 0u), id.xy, id.z, p.level);
}
kernel void deswz_direct_2(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture2d_array<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 2u, id.y, id.z, false);
 dst.write(uint4(uint(*(device const ushort *)(src + off)), 0u, 0u, 0u), id.xy, id.z, p.level);
}
kernel void deswz_direct(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture2d_array<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 4u, id.y, id.z, false);
 dst.write(uint4(*(device const uint *)(src + off), 0u, 0u, 0u), id.xy, id.z, p.level);
}
kernel void deswz_direct_8(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture2d_array<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 8u, id.y, id.z, false);
 uint2 v = *(device const uint2 *)(src + off);
 dst.write(uint4(v.x, v.y, 0u, 0u), id.xy, id.z, p.level);
}
kernel void deswz_direct_16(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture2d_array<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 16u, id.y, id.z, false);
 dst.write(*(device const uint4 *)(src + off), id.xy, id.z, p.level);
}
kernel void deswz_direct_3d_1(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture3d<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x, id.y, id.z, true);
 dst.write(uint4(uint(src[off]), 0u, 0u, 0u), id, p.level);
}
kernel void deswz_direct_3d_2(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture3d<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 2u, id.y, id.z, true);
 dst.write(uint4(uint(*(device const ushort *)(src + off)), 0u, 0u, 0u), id, p.level);
}
kernel void deswz_direct_3d_4(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture3d<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 4u, id.y, id.z, true);
 dst.write(uint4(*(device const uint *)(src + off), 0u, 0u, 0u), id, p.level);
}
kernel void deswz_direct_3d_8(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture3d<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 8u, id.y, id.z, true);
 uint2 v = *(device const uint2 *)(src + off);
 dst.write(uint4(v.x, v.y, 0u, 0u), id, p.level);
}
kernel void deswz_direct_3d_16(device const uchar *src [[buffer(0)]], constant D& p [[buffer(2)]], texture3d<uint, access::write> dst [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
 if (id.x >= p.width || id.y >= p.height || id.z >= p.layers) return;
 ulong off = deswz_direct_off(p, id.x * 16u, id.y, id.z, true);
 dst.write(*(device const uint4 *)(src + off), id, p.level);
}
// The other way: a region of one level of a texture, linear in src (pitch apart, images img apart, from column x0 & ~15), written into its storage in dst (nvn_mtl.m gsb_store, what
// the GPU wrote into a texture into the storage the game may read or upload from). One thread per 16 bytes of a row: within a GOB they are contiguous, so a whole segment is one 16-byte
// store. Only bytes in [x0, x1) of block rows [y0, y0 + rows) are written: the rest of the storage (other texels, GOB padding, a neighbour's bytes) keeps what it holds. Images are
// layers layer_stride apart, or (d3) a 3D level's depth planes from z0, interleaved by its block depth (td); lin != 0: linear storage, rows lin bytes apart
struct W { ulong src_off, dst_off, base, pitch, img, layer_stride, e0n, e1s, e1n; uint x0, x1, y0, rows, th, gobs_x, gob2, td, z0, blocks_y, d3, lin, src_pad; };
kernel void swz(device const uchar *src [[buffer(0)]], device uchar *dst [[buffer(1)]], constant W& p [[buffer(2)]], device uchar *eb [[buffer(3)]], uint3 id [[thread_position_in_grid]]) {
 uint xs = (p.x0 & ~15u) + (id.x << 4), y = p.y0 + id.y;
 if (xs >= p.x1 || id.y >= p.rows) return;
 ulong o;
 if (p.lin) o = p.dst_off + p.base + (ulong)id.z * p.layer_stride + (ulong)y * p.lin + xs;
 else {
  uint bh = 1u << p.th, bd = 1u << p.td, gy = y >> 3, z = p.z0 + id.z;
  ulong block = 512ul * bh * bd;
  o = p.dst_off + p.base + (p.d3 ? (ulong)(z >> p.td) * p.gobs_x * p.blocks_y * block + (ulong)(z & (bd - 1u)) * bh * 512ul : (ulong)id.z * p.layer_stride)
    + ((ulong)(gy >> p.th) * p.gobs_x + (xs >> 6)) * block + (ulong)(gy & (bh - 1u)) * 512ul;
  o += p.gob2 ? ((xs & 63u) >> 5) * 256u + ((y & 7u) >> 2) * 128u + ((xs & 31u) >> 4) * 64u + ((y & 3u) >> 1) * 32u + (y & 1u) * 16u
              : ((xs & 63u) >> 5) * 256u + ((y & 7u) >> 1) * 64u + ((xs & 31u) >> 4) * 32u + (y & 1u) * 16u;
 }
 ulong row_off = p.src_off + (ulong)id.z * p.img + (ulong)id.y * p.pitch;
 uint col0 = p.src_pad ? p.x0 : (p.x0 & ~15u);
 bool edge = o - p.dst_off < p.e0n || o - p.dst_off + 16ul > p.e1s;
 if (!edge && xs >= p.x0 && xs + 16u <= p.x1) {
  ulong s = row_off + (ulong)(xs - col0);
  if (((o | s) & 15ul) == 0ul) { *(device uint4 *)(dst + o) = *(device const uint4 *)(src + s); return; }
 }
 for (uint i = 0; i < 16u; i++) if (xs + i >= p.x0 && xs + i < p.x1) {
  uchar v = src[row_off + (ulong)(xs + i - col0)]; dst[o + i] = v;
  ulong q = o - p.dst_off + i;   // the byte's offset in the texture's storage: its edge pages' bytes go to eb too
  if (q < p.e0n) eb[q] = v; else if (q >= p.e1s && q - p.e1s < p.e1n) eb[p.e0n + q - p.e1s] = v;
 }
}
