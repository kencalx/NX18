// Indirect draw records copied on the GPU (nvn_mtl.m mdx_run): indirect-count multi-draws masked by their count, and (DM_NVN_IND_CLAMP) every other plain indirect draw, its
// arguments clamped. Adapted from S2Arm ef78c5a0c (Apache-2.0), its copy-and-clamp kernel; t_ind_clamp runs this kernel and compares the copies word by word
#include <metal_stdlib>
using namespace metal;
// i: the draw's index in its multi-draw (cnt null: a plain indirect draw, always live); for an indirect mesh draw (words 0/3) the mesh grid's limit; for words 3 cnt points to c0 + DMSH_C0_MESH_DIM. st (null: no clamp), id, lim: the clamp.
// lim: the indices the index buffer's storage holds from its address on (0: no limit, or not indexed). Layout as nvn_mtl.m's mjob (56 bytes)
struct mjob { device const uint *rec; device uint *cnt; device uint *out; device atomic_uint *st; uint i, words, id, pad; ulong lim; };
kernel void mdx_mask(device const mjob *j [[buffer(0)]], uint t [[thread_position_in_grid]]) {
  mjob m = j[t]; if (!m.out && !(m.words == 3u && m.cnt)) return;
  // An indirect mesh draw: NVN's {count, first} (words 0) or 3D {x, y, z} (words 3) as Metal's threadgroups {x, y, z}: {count, 1, 1} at +0 for a task shader's,
  // {ceil(count / limit), 1, 1} at +16 for the object function of a mesh shader with no task (dmsh_meshstage.py main0_o), and for 3D {count, 0} at +32 for dm_draw (nvn_geometry.inc mtk_encode) + {x, y, z} to c0 + 0x8e0
  if (!m.words) { uint c = m.rec[0]; m.out[0] = c; m.out[1] = 1u; m.out[2] = 1u; m.out[4] = c / m.i + (c % m.i != 0u); m.out[5] = 1u; m.out[6] = 1u; return; }
  if (m.words == 3u) {
    if (m.out) { uint c = m.rec[0] * m.rec[1] * m.rec[2]; m.out[0] = c; m.out[1] = 1u; m.out[2] = 1u; m.out[4] = c / m.i + (c % m.i != 0u); m.out[5] = 1u; m.out[6] = 1u; m.out[8] = c; m.out[9] = 0u; }
    if (m.cnt) { m.cnt[0] = m.rec[0]; m.cnt[1] = m.rec[1]; m.cnt[2] = m.rec[2]; }
    return;
  }
  bool live = !m.cnt || m.i < *m.cnt;
  for (uint k = 0; k < m.words; k++) m.out[k] = live ? m.rec[k] : 0u;
  if (!live || !m.st) return;
  // The clamp: arguments the GPU wrote, which the CPU never sees. One bad record (a shader writing past its array over the next draw's arguments) made a draw the GPU did not finish:
  // a frame stalled 45 s on the Mac, and on iOS the watchdog reset the GPU (S2Arm #2320). An indexed draw reads no index past its index buffer's storage, and a draw of more than
  // 2^28 vertices (count times instances; no game draws one) draws nothing. Each clamp counts in st[0] and leaves its job id in st[1 + n % 64] (nvn_mtl.m icl_report names it)
  uint c = m.out[0], n = m.out[1]; bool bad = false;
  if (m.words == 5 && m.lim) { ulong f = m.out[2]; ulong room = f < m.lim ? m.lim - f : 0ul; if ((ulong)c > room) { c = (uint)room; bad = true; } }
  if ((ulong)c * (ulong)n > (1ul << 28)) { c = 0u; bad = true; }
  if (!bad) return;
  m.out[0] = c; uint k = atomic_fetch_add_explicit(&m.st[0], 1u, memory_order_relaxed);
  atomic_store_explicit(&m.st[1 + (k & 63u)], m.id, memory_order_relaxed); }

// Metal 4 ICB multi-draw GPU compaction (nvn_mtl.m mdx_icb_draw): compacts active non-empty sub-draws (i < *cnt, count > 0, instances > 0, with DM_NVN_IND_CLAMP clamping)
// into a resident MTLIndirectCommandBuffer in strict NVN draw order, writing MTLIndirectCommandBufferExecutionRange {0, out_count} for [re executeCommandsInBuffer:icb indirectBuffer:range].
struct mdx_icb_arg {
  command_buffer icb [[id(0)]];
};
struct mdx_icb_job {
  device const uchar *rec;
  device const uint *cnt;
  device const uchar *ib;
  device uint *range;
  device atomic_uint *st;
  ulong lim;
  uint max_draws, stride, prim, itype, id_base, pad;
};
static inline primitive_type mdx_prim(uint p) {
  switch (p) {
    case 0u: return primitive_type::point;
    case 1u: return primitive_type::line;
    case 2u: return primitive_type::line_strip;
    case 4u: return primitive_type::triangle_strip;
    default: return primitive_type::triangle;
  }
}
kernel void mdx_icb_fill(device const mdx_icb_job &p [[buffer(0)]], constant mdx_icb_arg &arg [[buffer(1)]],
                         uint lid [[thread_index_in_threadgroup]], uint sid [[simdgroup_index_in_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]], uint nsg [[simdgroups_per_threadgroup]]) {
  threadgroup uint sg_tot[16];
  threadgroup uint sg_off[16];
  uint lim_draws = p.cnt ? min(p.max_draws, *p.cnt) : p.max_draws;
  uint base = 0u;
  primitive_type pt = mdx_prim(p.prim);
  for (uint chunk = 0u; chunk < p.max_draws; chunk += 256u) {
    uint i = chunk + lid;
    bool keep = false;
    uint c = 0u, n = 0u, w2 = 0u, w3 = 0u, w4 = 0u;
    if (i < lim_draws) {
      device const uint *r = (device const uint *)(p.rec + (ulong)i * (ulong)p.stride);
      c = r[0]; n = r[1]; w2 = r[2]; w3 = r[3];
      if (p.itype) w4 = r[4];
      if (c && n) {
        if (p.st) {
          bool bad = false;
          if (p.itype && p.lim) { ulong f = (ulong)w2; ulong room = f < p.lim ? p.lim - f : 0ul; if ((ulong)c > room) { c = (uint)room; bad = true; } }
          if ((ulong)c * (ulong)n > (1ul << 28)) { c = 0u; bad = true; }
          if (bad) {
            uint k = atomic_fetch_add_explicit(&p.st[0], 1u, memory_order_relaxed);
            atomic_store_explicit(&p.st[1 + (k & 63u)], p.id_base + i, memory_order_relaxed);
          }
        }
        keep = (c != 0u);
      }
    }
    uint excl = simd_prefix_exclusive_sum(keep ? 1u : 0u);
    uint tot = simd_sum(keep ? 1u : 0u);
    if (lane == 0u) sg_tot[sid] = tot;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lid == 0u) {
      uint acc = 0u;
      for (uint s = 0u; s < nsg; s++) { sg_off[s] = acc; acc += sg_tot[s]; }
      sg_tot[0] = acc;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (keep) {
      uint slot = base + sg_off[sid] + excl;
      render_command cmd(arg.icb, slot);
      if (p.itype == 1u) {
        cmd.draw_indexed_primitives(pt, c, ((device const ushort *)p.ib) + w2, n, w3, w4);
      } else if (p.itype == 2u) {
        cmd.draw_indexed_primitives(pt, c, ((device const uint *)p.ib) + w2, n, w3, w4);
      } else {
        cmd.draw_primitives(pt, w2, c, n, w3);
      }
    }
    base += sg_tot[0];
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }
  if (lid == 0u) { p.range[0] = 0u; p.range[1] = base; }
}
