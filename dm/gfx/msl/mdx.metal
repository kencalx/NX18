// Indirect draw records copied on the GPU (nvn_mtl.m mdx_run): indirect-count multi-draws masked by their count, and (DM_NVN_IND_CLAMP) every other plain indirect draw, its
// arguments clamped. Adapted from S2Arm ef78c5a0c (Apache-2.0), its copy-and-clamp kernel; t_ind_clamp runs this kernel and compares the copies word by word
#include <metal_stdlib>
using namespace metal;
// i: the draw's index in its multi-draw (cnt null: a plain indirect draw, always live); for an indirect mesh draw (words 0) the mesh grid's limit. st (null: no clamp), id, lim: the clamp.
// lim: the indices the index buffer's storage holds from its address on (0: no limit, or not indexed). Layout as nvn_mtl.m's mjob (56 bytes)
struct mjob { device const uint *rec; device const uint *cnt; device uint *out; device atomic_uint *st; uint i, words, id, pad; ulong lim; };
kernel void mdx_mask(device const mjob *j [[buffer(0)]], uint t [[thread_position_in_grid]]) {
  mjob m = j[t]; if (!m.out) return;
  // An indirect mesh draw: NVN's {count, first} as Metal's threadgroups {x, y, z}: {count, 1, 1} at +0 for a task shader's, and at +16 {ceil(count / limit), 1, 1} for the object
  // function of a mesh shader with no task, which launches the workgroups in blocks of the limit (dmsh_meshstage.py main0_o, nvn_geometry.inc mtk_encode)
  if (!m.words) { uint c = m.rec[0]; m.out[0] = c; m.out[1] = 1u; m.out[2] = 1u; m.out[4] = c / m.i + (c % m.i != 0u); m.out[5] = 1u; m.out[6] = 1u; return; }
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
