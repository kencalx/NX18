"""A one-triangle render pass as one compute dispatch (<vertex key>_<pixel key>_pc).

On Apple GPUs a render pass costs a fixed 25-40 us however little it draws, a compute dispatch 3-7 us (NX18-X2.0 tinybench). Breath of the
Wild and Tears of the Kingdom run about 80 passes a frame that hold one full-screen triangle into a colour target (blur, luminance and mip
ladders). The host runs such a pass as this kernel instead (nvn_mtl.m pcm_*):

- every lane runs the vertex shader's pulling entry (dmsh_pull) for the three vertices (cheap: a full-screen triangle's vertex shader is a
  few instructions), maps their positions through the viewport, and takes its pixel's barycentrics, perspective-correct for the
  perspective inputs, linear for center_no_perspective ones, vertex 0's for flat ones;
- a threadgroup is 64 lanes over an 8x8 block of pixels, each quad of lanes a 2x2 block (bit 0: x, bit 1: y), so a quad shuffle gives the
  neighbour's value as the fragment stage's derivative would. Every implicit-LOD sample in the pixel shader (its own and the border
  helper's) goes through dm_qs, which takes its gradients so; only their size matters for the level and anisotropy, so the sign is not
  needed. A pixel shader that takes derivatives itself (dfdx, dfdy, fwidth) or calls a sampling function this does not cover is refused;
- the pixel shader's body (dm_body_main0, dmsh_side.shared_body) runs in every lane, a lane off the pass's rectangle or the triangle as
  a helper, and the lanes that cover a pixel write their colour outputs to the attachments, bound as textures 0 and 1.

Buffers: the vertex entry's own (its argument buffer at 0, the layout block at dmsh_pull.SLOT), the pixel shader's argument buffer at
FS_SLOT, its blend state at 28 (dmsh_abi.h DMSH_BLEND_BUFFER) and the draw record at DRAW_SLOT. Usage: compose(vs_src, fs_src) -> MSL,
raises ValueError with the reason a pair is refused.
"""
import collections, re
import dmsh_pull, dmsh_side

DRAW_SLOT, FS_SLOT = 12, 13   # argument-table slots a pulling vertex entry leaves free (dmsh_mesh.py takes the same two)
BLEND_SLOT = 28
ENTRY = 'dm_pc'
_PARAMS = re.compile(r'(.+?) (\w+) \[\[(\w+)(?:\((\d+)\))?\]\]')
_BUILTIN_V = {'vertex_id': 'dm_vid', 'instance_id': 'dm_iid', 'base_instance': 'dm_bi', 'base_vertex': 'dm_bv'}
_DERIV_RE = re.compile(r'(?<![.\w])(dfdx|dfdy|fwidth)\s*\(')
_SAMPLE_POS_RE = re.compile(r'(?<![.\w])get_sample_position\s*\(')
_POOL_MARK_RE = re.compile(
    r'^template<typename P> static inline __attribute__\(\(always_inline\)\) uint dm_pool_mark\(constant P\* p, uint i\)\n'
    r'\{\n'
    r'    if \(dm_pool_mark_live\) \{\n'
    r'        device uint\* w = reinterpret_cast<device uint\*>\(p->seen\) \+ \(i >> 5\);\n'
    r'        uint b = 1u << \(i & 31u\);\n'
    r'        if \(!\(\*w & b\)\) atomic_fetch_or_explicit\(reinterpret_cast<device atomic_uint\*>\(w\), b, memory_order_relaxed\);\n'
    r'    \}\n'
    r'    return i;\n'
    r'\}',
    re.M,
)
_VARYING_INFO = {
    'float': ('float', 1, '0.0'), 'float2': ('float', 2, '0.0'), 'float3': ('float', 3, '0.0'), 'float4': ('float', 4, '0.0'),
    'int': ('int', 1, '0'), 'int2': ('int', 2, '0'), 'int3': ('int', 3, '0'), 'int4': ('int', 4, '0'),
    'uint': ('uint', 1, '0u'), 'uint2': ('uint', 2, '0u'), 'uint3': ('uint', 3, '0u'), 'uint4': ('uint', 4, '0u'),
}
_VEC_NAME = {('float', 1): 'float', ('float', 2): 'float2', ('float', 3): 'float3', ('float', 4): 'float4',
             ('int', 1): 'int', ('int', 2): 'int2', ('int', 3): 'int3', ('int', 4): 'int4',
             ('uint', 1): 'uint', ('uint', 2): 'uint2', ('uint', 3): 'uint3', ('uint', 4): 'uint4'}
_SWIZ = {1: '.x', 2: '.xy', 3: '.xyz'}

# Gradient sampling for the lanes of a 2x2 quad (see the module comment); one overload per coordinate kind the translator emits
BLEND = r'''
// A target's blending and write mask, as the render pipeline's colour attachment would apply them (nvn_mtl.m pso_desc): a: source and destination colour factors, colour operation,
// source alpha factor; b: destination alpha factor, alpha operation, write mask (bit 0 red .. 3 alpha), flags (1 blending, 2 unorm target, 4 snorm target, 8 unsigned float target). Factors and operations in
// Metal's numbering (MTLBlendFactor, MTLBlendOperation)
struct dm_pc_blend { uint4 a; uint4 b; };
static inline float4 dm_bf(uint f, float4 s, float4 d, float4 c) {
    switch (f) {
        case 0u: return float4(0.0); case 1u: return float4(1.0); case 2u: return s; case 3u: return 1.0 - s; case 4u: return float4(s.a); case 5u: return float4(1.0 - s.a);
        case 6u: return d; case 7u: return 1.0 - d; case 8u: return float4(d.a); case 9u: return float4(1.0 - d.a); case 10u: return float4(float3(min(s.a, 1.0 - d.a)), 1.0);
        case 11u: return c; case 12u: return 1.0 - c; case 13u: return float4(c.a); case 14u: return float4(1.0 - c.a); default: return float4(1.0);
    }
}
template<typename T> static inline T dm_bo(uint o, T s, T d, T sf, T df) {
    switch (o) { case 1u: return s * sf - d * df; case 2u: return d * df - s * sf; case 3u: return min(s, d); case 4u: return max(s, d); default: return s * sf + d * df; }
}
static inline void dm_put(texture2d<float, access::write> t, texture2d<float, access::read> r, dm_pc_blend b, float4 bc, float4 s, uint2 p) {
    uint m = b.b.z, fl = b.b.w;
    if (!m) return;
    if (fl & 8u) s = max(s, 0.0);   // an unsigned float target (RG11B10, RGB9E5): the render pipeline stores a negative value or a NaN as 0, a compute write promises nothing
    if (!(fl & 1u) && m == 15u) { t.write(s, p); return; }
    float4 d = r.read(p);
    if (fl & 1u) {
        if (fl & 2u) s = saturate(s); else if (fl & 4u) s = clamp(s, -1.0, 1.0);
        float4 c = float4(dm_bo(b.a.z, s.rgb, d.rgb, dm_bf(b.a.x, s, d, bc).rgb, dm_bf(b.a.y, s, d, bc).rgb), dm_bo(b.b.y, s.a, d.a, dm_bf(b.a.w, s, d, bc).a, dm_bf(b.b.x, s, d, bc).a));
        s = (fl & 2u) ? saturate(c) : (fl & 4u) ? clamp(c, -1.0, 1.0) : (fl & 8u) ? max(c, 0.0) : c;
    }
    t.write(select(d, s, bool4((m & 1u) != 0u, (m & 2u) != 0u, (m & 4u) != 0u, (m & 8u) != 0u)), p);
}
'''

HELPERS = r'''
template<typename C> static inline __attribute__((always_inline)) C dm_ddx(C c) { return quad_shuffle_xor(c, 1u) - c; }
template<typename C> static inline __attribute__((always_inline)) C dm_ddy(C c) { return quad_shuffle_xor(c, 2u) - c; }
template<typename C> static inline __attribute__((always_inline)) C dm_dfdx(C v, uint qi) { return quad_shuffle(v, ushort((qi & 2u) | 1u)) - quad_shuffle(v, ushort(qi & 2u)); }
template<typename C> static inline __attribute__((always_inline)) C dm_dfdy(C v, uint qi) { return quad_shuffle(v, ushort((qi & 1u) | 2u)) - quad_shuffle(v, ushort(qi & 1u)); }
template<typename C> static inline __attribute__((always_inline)) C dm_fwidth(C v, uint qi) { return abs(dm_dfdx(v, qi)) + abs(dm_dfdy(v, qi)); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c) { return t.sample(s, c, gradient2d(dm_ddx(c), dm_ddy(c))); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c, int2 o) { return t.sample(s, c, gradient2d(dm_ddx(c), dm_ddy(c)), o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k)); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c, level l) { return t.sample(s, c, l); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c, level l, int2 o) { return t.sample(s, c, l, o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c, gradient2d g) { return t.sample(s, c, g); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c, gradient2d g, int2 o) { return t.sample(s, c, g, o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a) { return t.sample(s, c, a, gradient2d(dm_ddx(c), dm_ddy(c))); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a, level l) { return t.sample(s, c, a, l); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c) { return t.sample(s, c, gradient3d(dm_ddx(c), dm_ddy(c))); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c, level l) { return t.sample(s, c, l); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube<T> t, sampler s, float3 c) { return t.sample(s, c, gradientcube(dm_ddx(c), dm_ddy(c))); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube<T> t, sampler s, float3 c, level l) { return t.sample(s, c, l); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube<T> t, sampler s, float3 c, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, gradientcube(dm_ddx(c) * k, dm_ddy(c) * k)); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube_array<T> t, sampler s, float3 c, uint a) { return t.sample(s, c, a, gradientcube(dm_ddx(c), dm_ddy(c))); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube_array<T> t, sampler s, float3 c, uint a, level l) { return t.sample(s, c, a, l); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube_array<T> t, sampler s, float3 c, uint a, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, a, gradientcube(dm_ddx(c) * k, dm_ddy(c) * k)); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, a, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k)); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a, int2 o) { return t.sample(s, c, a, gradient2d(dm_ddx(c), dm_ddy(c)), o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a, level l, int2 o) { return t.sample(s, c, a, l, o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d<T> t, sampler s, float2 c, bias b, int2 o) { float k = exp2(float(b.value)); return t.sample(s, c, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k), o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c, int3 o) { return t.sample(s, c, gradient3d(dm_ddx(c), dm_ddy(c)), o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c, level l, int3 o) { return t.sample(s, c, l, o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, gradient3d(dm_ddx(c) * k, dm_ddy(c) * k)); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c, bias b, int3 o) { float k = exp2(float(b.value)); return t.sample(s, c, gradient3d(dm_ddx(c) * k, dm_ddy(c) * k), o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c, gradient3d g) { return t.sample(s, c, g); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture3d<T> t, sampler s, float3 c, gradient3d g, int3 o) { return t.sample(s, c, g, o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a, bias b, int2 o) { float k = exp2(float(b.value)); return t.sample(s, c, a, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k), o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a, gradient2d g) { return t.sample(s, c, a, g); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture2d_array<T> t, sampler s, float2 c, uint a, gradient2d g, int2 o) { return t.sample(s, c, a, g, o); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube<T> t, sampler s, float3 c, gradientcube g) { return t.sample(s, c, g); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texturecube_array<T> t, sampler s, float3 c, uint a, gradientcube g) { return t.sample(s, c, a, g); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture1d<T> t, sampler s, float c) { return t.sample(s, c); }
template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_qs(texture1d_array<T> t, sampler s, float c, uint a) { return t.sample(s, c, a); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c) { return t.sample(s, c, gradient2d(dm_ddx(c), dm_ddy(c))); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c, int2 o) { return t.sample(s, c, gradient2d(dm_ddx(c), dm_ddy(c)), o); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k)); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c, bias b, int2 o) { float k = exp2(float(b.value)); return t.sample(s, c, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k), o); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c, level l) { return t.sample(s, c, l); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c, level l, int2 o) { return t.sample(s, c, l, o); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c, gradient2d g) { return t.sample(s, c, g); }
static inline __attribute__((always_inline)) float dm_qs(depth2d<float> t, sampler s, float2 c, gradient2d g, int2 o) { return t.sample(s, c, g, o); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a) { return t.sample(s, c, a, gradient2d(dm_ddx(c), dm_ddy(c))); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, int2 o) { return t.sample(s, c, a, gradient2d(dm_ddx(c), dm_ddy(c)), o); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, a, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k)); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, bias b, int2 o) { float k = exp2(float(b.value)); return t.sample(s, c, a, gradient2d(dm_ddx(c) * k, dm_ddy(c) * k), o); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, level l) { return t.sample(s, c, a, l); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, level l, int2 o) { return t.sample(s, c, a, l, o); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, gradient2d g) { return t.sample(s, c, a, g); }
static inline __attribute__((always_inline)) float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, gradient2d g, int2 o) { return t.sample(s, c, a, g, o); }
static inline __attribute__((always_inline)) float dm_qs(depthcube<float> t, sampler s, float3 c) { return t.sample(s, c, gradientcube(dm_ddx(c), dm_ddy(c))); }
static inline __attribute__((always_inline)) float dm_qs(depthcube<float> t, sampler s, float3 c, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, gradientcube(dm_ddx(c) * k, dm_ddy(c) * k)); }
static inline __attribute__((always_inline)) float dm_qs(depthcube<float> t, sampler s, float3 c, level l) { return t.sample(s, c, l); }
static inline __attribute__((always_inline)) float dm_qs(depthcube<float> t, sampler s, float3 c, gradientcube g) { return t.sample(s, c, g); }
static inline __attribute__((always_inline)) float dm_qs(depthcube_array<float> t, sampler s, float3 c, uint a) { return t.sample(s, c, a, gradientcube(dm_ddx(c), dm_ddy(c))); }
static inline __attribute__((always_inline)) float dm_qs(depthcube_array<float> t, sampler s, float3 c, uint a, bias b) { float k = exp2(float(b.value)); return t.sample(s, c, a, gradientcube(dm_ddx(c) * k, dm_ddy(c) * k)); }
static inline __attribute__((always_inline)) float dm_qs(depthcube_array<float> t, sampler s, float3 c, uint a, level l) { return t.sample(s, c, a, l); }
static inline __attribute__((always_inline)) float dm_qs(depthcube_array<float> t, sampler s, float3 c, uint a, gradientcube g) { return t.sample(s, c, a, g); }
template<typename T> static inline __attribute__((always_inline)) float dm_calc_unclamped_lod(texture2d<T> t, sampler s, float2 c) { (void)s; float2 dims = float2(float(t.get_width()), float(t.get_height())); float2 gx = dm_ddx(c) * dims, gy = dm_ddy(c) * dims; return 0.5f * log2(max(max(dot(gx, gx), dot(gy, gy)), 1e-20f)); }
template<typename T> static inline __attribute__((always_inline)) float dm_calc_clamped_lod(texture2d<T> t, sampler s, float2 c) { return clamp(dm_calc_unclamped_lod(t, s, c), 0.0f, float(max(t.get_num_mip_levels(), 1u) - 1u)); }
template<typename T> static inline __attribute__((always_inline)) float dm_calc_unclamped_lod(texture2d_array<T> t, sampler s, float2 c) { (void)s; float2 dims = float2(float(t.get_width()), float(t.get_height())); float2 gx = dm_ddx(c) * dims, gy = dm_ddy(c) * dims; return 0.5f * log2(max(max(dot(gx, gx), dot(gy, gy)), 1e-20f)); }
template<typename T> static inline __attribute__((always_inline)) float dm_calc_clamped_lod(texture2d_array<T> t, sampler s, float2 c) { return clamp(dm_calc_unclamped_lod(t, s, c), 0.0f, float(max(t.get_num_mip_levels(), 1u) - 1u)); }
static inline __attribute__((always_inline)) float dm_calc_unclamped_lod(depth2d<float> t, sampler s, float2 c) { (void)s; float2 dims = float2(float(t.get_width()), float(t.get_height())); float2 gx = dm_ddx(c) * dims, gy = dm_ddy(c) * dims; return 0.5f * log2(max(max(dot(gx, gx), dot(gy, gy)), 1e-20f)); }
static inline __attribute__((always_inline)) float dm_calc_clamped_lod(depth2d<float> t, sampler s, float2 c) { return clamp(dm_calc_unclamped_lod(t, s, c), 0.0f, float(max(t.get_num_mip_levels(), 1u) - 1u)); }
static inline __attribute__((always_inline)) float dm_calc_unclamped_lod(depth2d_array<float> t, sampler s, float2 c) { (void)s; float2 dims = float2(float(t.get_width()), float(t.get_height())); float2 gx = dm_ddx(c) * dims, gy = dm_ddy(c) * dims; return 0.5f * log2(max(max(dot(gx, gx), dot(gy, gy)), 1e-20f)); }
static inline __attribute__((always_inline)) float dm_calc_clamped_lod(depth2d_array<float> t, sampler s, float2 c) { return clamp(dm_calc_unclamped_lod(t, s, c), 0.0f, float(max(t.get_num_mip_levels(), 1u) - 1u)); }
template<typename T> static inline __attribute__((always_inline)) float dm_calc_unclamped_lod(texture3d<T> t, sampler s, float3 c) { (void)s; float3 dims = float3(float(t.get_width()), float(t.get_height()), float(t.get_depth())); float3 gx = dm_ddx(c) * dims, gy = dm_ddy(c) * dims; return 0.5f * log2(max(max(dot(gx, gx), dot(gy, gy)), 1e-20f)); }
template<typename T> static inline __attribute__((always_inline)) float dm_calc_clamped_lod(texture3d<T> t, sampler s, float3 c) { return clamp(dm_calc_unclamped_lod(t, s, c), 0.0f, float(max(t.get_num_mip_levels(), 1u) - 1u)); }
'''


def _close(s, i, o, c):
    """the index just past the bracket that closes the one opened before i"""
    depth = 1
    while i < len(s) and depth:
        depth += (s[i] == o) - (s[i] == c); i += 1
    if depth: raise ValueError('pc: unbalanced ' + o)
    return i


def _receiver(s, end):
    """the start of the expression that ends at end (an identifier chain with members, indices and a parenthesized dereference)"""
    i = end
    while i > 0:
        ch = s[i - 1]
        if ch.isalnum() or ch in '_.': i -= 1
        elif ch in '])':
            o, c = ('[', ']') if ch == ']' else ('(', ')')
            depth, j = 1, i - 1
            while j > 0 and depth:
                j -= 1; depth += (s[j] == c) - (s[j] == o)
            i = j
        elif ch == '>' and s[i - 2:i] == '->': i -= 2
        else: break
    if i == end: raise ValueError('pc: a sample call with no texture before it')
    return i


def _iter_scmp_calls(src):
    """Yield (args_start, call_end, arg_list) for each .sample_compare(...) call using balanced parentheses."""
    pos = 0
    for m in re.finditer(r'\.sample_compare\s*\(', src):
        if m.start() < pos: continue
        end = _close(src, m.end(), '(', ')')
        yield m.end(), end, dmsh_side_params(src[m.end():end - 1])
        pos = end


def _scmp_has_level(arg_list):
    return any(re.match(r'^level\s*\(', a) for a in arg_list)


def _has_implicit_scmp(src):
    if '.sample_compare' not in src: return False
    return any(not _scmp_has_level(args) for _, _, args in _iter_scmp_calls(src))


def _rewrite_derivs(s):
    """Rewrite dfdx(e) / dfdy(e) / fwidth(e) -> dm_dfdx(e, dm_qi) / dm_dfdy(e, dm_qi) / dm_fwidth(e, dm_qi), including nested calls."""
    out, pos = [], 0
    for m in _DERIV_RE.finditer(s):
        if m.start() < pos: continue
        end = _close(s, m.end(), '(', ')')
        inner = _rewrite_derivs(s[m.end():end - 1])
        out.append(s[pos:m.start()]); out.append(f'dm_{m.group(1)}({inner}, dm_qi)'); pos = end
    out.append(s[pos:])
    return ''.join(out)


def _rewrite_sample_pos(s):
    """Rewrite balanced get_sample_position(<arg>) calls to float2(0.5f, 0.5f) (sampleCount == 1)."""
    out, pos = [], 0
    for m in _SAMPLE_POS_RE.finditer(s):
        if m.start() < pos: continue
        end = _close(s, m.end(), '(', ')')
        out.append(s[pos:m.start()]); out.append('float2(0.5f, 0.5f)'); pos = end
    out.append(s[pos:])
    return ''.join(out)


def _adapt_varying(expr, vt, ft, wrap=False):
    """Adapt a vertex varying expression of type vt to fragment input type ft (same-width, slice, zero-pad, or bitcast)."""
    ve, vw, _ = _VARYING_INFO[vt]
    fe, fw, fzero = _VARYING_INFO[ft]
    if vw > fw:
        cur = f'({expr}){_SWIZ[fw]}' if wrap else f'{expr}{_SWIZ[fw]}'
        return f'as_type<{ft}>({cur})' if ve != fe else cur
    if vw == fw:
        return f'as_type<{ft}>({expr})' if ve != fe else expr
    cur = f'as_type<{_VEC_NAME[(fe, vw)]}>({expr})' if ve != fe else expr
    pad = ', '.join([fzero] * (fw - vw))
    return f'{ft}({cur}, {pad})'


def _parse_uint_lit(tok):
    t = tok.strip().rstrip('uU')
    try: return int(t, 0)
    except ValueError: return None


def _is_quad_only_subgroup_id(fsb):
    """True when gl_SubgroupInvocationID is only used with quad-lane masks (bits 0..1) and no warp-wide simd_*/spvSubgroup* calls occur."""
    if re.search(r'\b(?:simd_\w+|spvSubgroup\w+)\s*\(', fsb):
        return False
    bm = dmsh_side.body(fsb)
    if not bm: return False
    body_open = fsb.index('{', bm[1])
    body_end = _close(fsb, body_open + 1, '{', '}')
    # Reject any use outside dm_body_main0's signature/body
    if re.search(r'\bgl_SubgroupInvocationID\b', fsb[:bm[0]]) or re.search(r'\bgl_SubgroupInvocationID\b', fsb[body_end:]):
        return False
    body = fsb[body_open:body_end]
    # Collect single-assignment aliases of gl_SubgroupInvocationID
    aliases = set()
    alias_spans = []
    for m in re.finditer(r'^[ \t]*(?:uint|int)\s+(_\d+)\s*=\s*(?:(?:uint|int)\()?gl_SubgroupInvocationID\)?\s*;', body, re.M):
        v = m.group(1)
        if len(re.findall(rf'\b{re.escape(v)}\s*(?:[+\-*/%&|^]?=(?!=)|\+\+|--)', body)) == 1:
            aliases.add(v)
            alias_spans.append((m.start(), m.end()))

    def _masked_quad_use(text, start, end):
        # Look immediately around [start, end), stripping matching `(`, `int(`, `uint(` wrappers
        l, r = start, end
        while True:
            ls = text[:l].rstrip()
            rs = text[r:].lstrip()
            if rs.startswith(')'):
                if ls.endswith('('):
                    # Also strip optional `int` / `uint` cast immediately before `(`
                    l_new = len(ls) - 1
                    cm = re.search(r'\b(?:int|uint)\s*$', text[:l_new])
                    l = cm.start() if cm else l_new
                    r = len(text) - len(rs) + 1
                    continue
            break
        after = text[r:]
        before = text[:l]
        # Form 1: <var> & <mask> where (mask & ~3) == 0 (reject `& ~3u` etc.)
        m_and = re.match(r'\s*&(?!&)\s*(~)?\s*(0[xX][0-9a-fA-F]+|0[bB][01]+|\d+)[uU]?\b', after)
        if m_and:
            if m_and.group(1): return False   # bitwise NOT mask like `& ~3u` reads high bits
            val = _parse_uint_lit(m_and.group(2))
            return val is not None and (val & ~3) == 0
        # Form 2: <mask> & <var>
        m_land = re.search(r'(?:^|[^\w~])(~)?\s*(0[xX][0-9a-fA-F]+|0[bB][01]+|\d+)[uU]?\s*&(?!&)\s*$', before)
        if m_land:
            if m_land.group(1): return False
            val = _parse_uint_lit(m_land.group(2))
            return val is not None and (val & ~3) == 0
        # Form 3: (<var> >> 1u) & 1u  (bit 1 of quad lane)
        m_shr = re.match(r'\s*>>\s*1[uU]?\s*\)?\s*&(?!&)\s*(0[xX][0-9a-fA-F]+|\d+)[uU]?\b', after)
        if m_shr:
            val = _parse_uint_lit(m_shr.group(1))
            return val is not None and (val & ~1) == 0
        return False

    # Every occurrence of gl_SubgroupInvocationID (outside alias decls) and every use of aliases must be quad-masked
    for m in re.finditer(r'\bgl_SubgroupInvocationID\b', body):
        if any(a <= m.start() < b for a, b in alias_spans): continue
        if not _masked_quad_use(body, m.start(), m.end()):
            return False
    for v in aliases:
        for m in re.finditer(rf'\b{re.escape(v)}\b', body):
            if any(a <= m.start() < b for a, b in alias_spans): continue
            if not _masked_quad_use(body, m.start(), m.end()):
                return False
    return True


def gradient_samples(src, allow_discard=False, allow_scmp_lvl0=False, allow_calc_lod=False):
    """every X.sample(args) as dm_qs(X, args); refuses derivatives and the sampling calls a kernel cannot take as they are.
    When allow_discard is True, leaves discard_fragment() for compose() to lower via dm_killed.
    When allow_scmp_lvl0 is True, rewrites implicit-LOD .sample_compare(args) to .sample_compare(args, level(0)), placing
    level(0) before any trailing int2/int3 texel offset argument as Metal requires.
    When allow_calc_lod is True, rewrites X.calculate_clamped_lod(args) / X.calculate_unclamped_lod(args) to
    dm_calc_clamped_lod(X, args) / dm_calc_unclamped_lod(X, args) using 2x2 quad gradients."""
    if allow_calc_lod and ('calculate_clamped_lod' in src or 'calculate_unclamped_lod' in src):
        lod_out, lod_pos = [], 0
        for m in re.finditer(r'\.(calculate_(?:un)?clamped_lod)\s*\(', src):
            if m.start() < lod_pos: continue
            r = _receiver(src, m.start())
            fn = 'dm_calc_clamped_lod' if m.group(1) == 'calculate_clamped_lod' else 'dm_calc_unclamped_lod'
            lod_out.append(src[lod_pos:r]); lod_out.append(f'{fn}({src[r:m.start()]}, '); lod_pos = m.end()
        src = ''.join(lod_out) + src[lod_pos:]
    ban = r'\b(dfdx|dfdy|fwidth|calculate_clamped_lod|calculate_unclamped_lod|simd_\w+|(?!quad_(?:shuffle|shuffle_xor|broadcast)\b)quad_\w+)\s*\(' if allow_discard else r'\b(dfdx|dfdy|fwidth|discard_fragment|calculate_clamped_lod|calculate_unclamped_lod|simd_\w+|(?!quad_(?:shuffle|shuffle_xor|broadcast)\b)quad_\w+)\s*\('
    if re.search(ban, src):
        raise ValueError('pc: the pixel shader takes derivatives, discards or uses SIMD-group functions')
    if not allow_scmp_lvl0 and _has_implicit_scmp(src):
        raise ValueError('pc: an implicit-LOD depth compare')
    if allow_scmp_lvl0 and '.sample_compare' in src:
        sc_out, sc_pos = [], 0
        for astart, end, args in _iter_scmp_calls(src):
            if _scmp_has_level(args): continue
            if args and re.match(r'^int[23]\s*\(', args[-1]):
                new_args = ', '.join(args[:-1] + ['level(0)', args[-1]])
            else:
                new_args = ', '.join(args + ['level(0)'])
            sc_out.append(src[sc_pos:astart]); sc_out.append(new_args); sc_out.append(')'); sc_pos = end
        src = ''.join(sc_out) + src[sc_pos:]
    out, pos = [], 0
    for m in re.finditer(r'\.sample\s*\(', src):
        if m.start() < pos: continue
        r = _receiver(src, m.start())
        out.append(src[pos:r]); out.append(f'dm_qs({src[r:m.start()]}, '); pos = m.end()
    out.append(src[pos:])
    return ''.join(out)



def _colour_slot(attr):
    """The digit of a colour output's [[color(N)]] attribute."""
    m = re.fullmatch(r'color\((\d)\)', attr)
    if m is None: raise ValueError('pc: a colour output not understood: ' + attr)
    return m[1]

_STRUCT_MEMBER_RE = re.compile(r'\s*(\w+) (\w+)(?: ?\[(\d+)\])? \[\[([^\]]*)\]\](?: ?\[(\d+)\])?;')


def _struct(src, name):
    m = re.search(r'\nstruct %s\n\{\n(.*?)\n\};' % name, src, re.S)
    if not m: raise ValueError('pc: no struct ' + name)
    rows = []
    for ln in m.group(1).split('\n'):
        a = _STRUCT_MEMBER_RE.fullmatch(ln)
        if not a or (a[3] and a[5]): raise ValueError('pc: a member not understood: ' + ln.strip()[:60])
        rows.append((a[1], a[2], a[3] or a[5], [x.strip() for x in a[4].split(',')]))
    return rows


def _strip_struct_attrs(src, name, drop_attrs):
    """Remove attributes in drop_attrs from members of struct <name> in src, leaving other lines untouched."""
    m = re.search(r'\nstruct %s\n\{\n(.*?)\n\};' % name, src, re.S)
    if not m: return src
    lines = []
    for ln in m.group(1).split('\n'):
        a = _STRUCT_MEMBER_RE.fullmatch(ln)
        if a:
            attrs = [x.strip() for x in a[4].split(',')]
            if any(x in drop_attrs for x in attrs):
                kept = [x for x in attrs if x not in drop_attrs]
                arr = a[3] or a[5]
                if kept:
                    arr_s = f' [{arr}]' if arr else ''
                    lines.append(f'    {a[1]} {a[2]} [[{", ".join(kept)}]]{arr_s};')
                else:
                    arr_s = f' [{arr}]' if arr else ''
                    lines.append(f'    {a[1]} {a[2]}{arr_s};')
                continue
        lines.append(ln)
    return src[:m.start(1)] + '\n'.join(lines) + src[m.end(1):]


_LOCAL_WRITE_RE = re.compile(r'\b(_\d+)\b\s*(?:<<|>>|[-+*/%&|^])?=(?!=)')
_LOCAL_MUT_RE = re.compile(r'(?:\+\+|--)\s*(_\d+)\b|\b(_\d+)\s*(?:\+\+|--)|&(_\d+)\b')
_BI_MUT_RE = re.compile(
    r'\bgl_(?:InstanceIndex|BaseInstance)\b\s*(?:<<|>>|[-+*/%&|^])?=(?!=)'
    r'|(?:\+\+|--)\s*gl_(?:InstanceIndex|BaseInstance)\b'
    r'|\bgl_(?:InstanceIndex|BaseInstance)\s*(?:\+\+|--)'
    r'|&gl_(?:InstanceIndex|BaseInstance)\b'
)
_LOCAL_DECL_RE = re.compile(r'(?m)^\s*(?:const\s+)?(int|uint|float)\s+(_\d+)\s*=\s*([^;\n]+);')
_AS_TYPE_RE = re.compile(r'as_type<\w+>')


def _strip_parens(e):
    e = e.strip()
    while len(e) >= 2 and e[0] == '(':
        try:
            end = _close(e, 1, '(', ')')
        except ValueError:
            break
        if end != len(e):
            break
        e = e[1:-1].strip()
    return e


def _match_unary_call(e):
    """If e is `<fn>(<arg>)` with balanced parens spanning the whole expression, return (fn, arg); else (None, None)."""
    e = _strip_parens(e)
    m = re.match(r'^(int|uint|as_type<int>|as_type<uint>|as_type<float>)\s*\(', e)
    if not m:
        return None, None
    try:
        end = _close(e, m.end(), '(', ')')
    except ValueError:
        return None, None
    if end != len(e):
        return None, None
    return m.group(1), e[m.end():end - 1].strip()


def _top_level_tokens(e):
    """Yield (idx, ch) for characters in e at depth 0 outside (), [], and as_type<...>."""
    depth, i, n = 0, 0, len(e)
    while i < n:
        ch = e[i]
        if ch in '([':
            depth += 1
        elif ch in ')]':
            depth -= 1
            if depth < 0:
                return
        elif depth == 0:
            if ch == 'a':
                m = _AS_TYPE_RE.match(e, i)
                if m:
                    i = m.end()
                    continue
            yield i, ch
        i += 1


def _split_top_sub(e):
    """Split binary `lhs - rhs` at depth 0 only when `-` is the sole top-level operator of equal or looser precedence."""
    e = _strip_parens(e)
    sub_idx = -1
    for i, ch in _top_level_tokens(e):
        if ch in '+&|^?:,<>=':
            return None
        if ch == '-':
            if i + 1 < len(e) and e[i + 1] in '>-=':
                return None
            pre = e[:i].rstrip()
            if not pre or not (pre[-1].isalnum() or pre[-1] in '_)]'):
                continue
            if sub_idx >= 0:
                return None
            sub_idx = i
    if sub_idx < 0:
        return None
    return e[:sub_idx].strip(), e[sub_idx + 1:].strip()


def _split_top_bitand(e):
    """Split binary `lhs & rhs` at depth 0 only when no looser operator (|, ^, &&, ||, ?:, =, ,) appears at depth 0."""
    e = _strip_parens(e)
    and_idx = -1
    for i, ch in _top_level_tokens(e):
        if ch in '|^?:,=':
            return None
        if ch == '&':
            if (i + 1 < len(e) and e[i + 1] in '&=') or (i > 0 and e[i - 1] == '&'):
                return None
            pre = e[:i].rstrip()
            if not pre or not (pre[-1].isalnum() or pre[-1] in '_)]'):
                continue
            and_idx = i
    if and_idx < 0:
        return None
    return e[:and_idx].strip(), e[and_idx + 1:].strip()


def _prove_zero_locals(fn_body, allow_bi=True):
    """Per-function single-assignment SSA prover for locals equal to 0 under gl_InstanceIndex == gl_BaseInstance."""
    writes = collections.Counter(m.group(1) for m in _LOCAL_WRITE_RE.finditer(fn_body))
    mut = {m.group(1) or m.group(2) or m.group(3) for m in _LOCAL_MUT_RE.finditer(fn_body)}
    if allow_bi and _BI_MUT_RE.search(fn_body):
        allow_bi = False
    decls = [
        (m.group(1), m.group(2), m.group(3).strip())
        for m in _LOCAL_DECL_RE.finditer(fn_body)
        if writes[m.group(2)] == 1 and m.group(2) not in mut
    ]
    iid_int, bi_int, iid_fbit, bi_fbit, zero_int = set(), set(), set(), set(), set()

    def is_iid_int(e, d=0):
        if d > 8: return False
        e = _strip_parens(e)
        if allow_bi and e == 'gl_InstanceIndex': return True
        if e in iid_int: return True
        fn, arg = _match_unary_call(e)
        if fn in ('int', 'uint'): return is_iid_int(arg, d + 1)
        if fn in ('as_type<int>', 'as_type<uint>'): return is_iid_int(arg, d + 1) or is_iid_fbit(arg, d + 1)
        return False

    def is_bi_int(e, d=0):
        if d > 8: return False
        e = _strip_parens(e)
        if allow_bi and e == 'gl_BaseInstance': return True
        if e in bi_int: return True
        fn, arg = _match_unary_call(e)
        if fn in ('int', 'uint'): return is_bi_int(arg, d + 1)
        if fn in ('as_type<int>', 'as_type<uint>'): return is_bi_int(arg, d + 1) or is_bi_fbit(arg, d + 1)
        return False

    def is_iid_fbit(e, d=0):
        if d > 8: return False
        e = _strip_parens(e)
        if e in iid_fbit: return True
        fn, arg = _match_unary_call(e)
        if fn == 'as_type<float>': return is_iid_int(arg, d + 1) or is_iid_fbit(arg, d + 1)
        return False

    def is_bi_fbit(e, d=0):
        if d > 8: return False
        e = _strip_parens(e)
        if e in bi_fbit: return True
        fn, arg = _match_unary_call(e)
        if fn == 'as_type<float>': return is_bi_int(arg, d + 1) or is_bi_fbit(arg, d + 1)
        return False

    def is_zero_int(e, d=0):
        if d > 8: return False
        e = _strip_parens(e)
        if re.fullmatch(r'0[uU]?', e): return True
        if e in zero_int: return True
        fn, arg = _match_unary_call(e)
        if fn in ('int', 'uint', 'as_type<int>', 'as_type<uint>'): return is_zero_int(arg, d + 1)
        sub = _split_top_sub(e)
        if sub is not None:
            lhs, rhs = sub
            if ((is_iid_int(lhs, d + 1) and is_bi_int(rhs, d + 1)) or
                (is_bi_int(lhs, d + 1) and is_iid_int(rhs, d + 1)) or
                (is_zero_int(lhs, d + 1) and is_zero_int(rhs, d + 1))):
                return True
        band = _split_top_bitand(e)
        if band is not None:
            lhs, rhs = band
            if is_zero_int(lhs, d + 1) or is_zero_int(rhs, d + 1):
                return True
        return False

    changed = True
    while changed:
        changed = False
        for ty, var, rhs in decls:
            if ty in ('int', 'uint'):
                if var not in zero_int and is_zero_int(rhs):
                    zero_int.add(var); changed = True
                elif var not in iid_int and is_iid_int(rhs):
                    iid_int.add(var); changed = True
                elif var not in bi_int and is_bi_int(rhs):
                    bi_int.add(var); changed = True
            elif ty == 'float':
                if var not in iid_fbit and is_iid_fbit(rhs):
                    iid_fbit.add(var); changed = True
                elif var not in bi_fbit and is_bi_fbit(rhs):
                    bi_fbit.add(var); changed = True

    return is_zero_int


def _iter_top_level_functions(src):
    """Yield (start, end, body) for top-level function `{ ... }` bodies (ignoring `struct ... { ... };`)."""
    pos, n = 0, len(src)
    while pos < n:
        i = src.find('{', pos)
        if i < 0:
            break
        try:
            end = _close(src, i + 1, '{', '}')
        except ValueError:
            break
        after = src[end:].lstrip()
        if not after.startswith(';'):
            yield i, end, src[i:end]
        pos = end


def _is_const_zero_member(src, name):
    """Return True iff every write to .<name> in src assigns a value proven to be 0 (literal 0/0u or gl_InstanceIndex - gl_BaseInstance under instances == 1) and main0_out is never non-empty brace-initialized."""
    body = re.sub(r'\nstruct main0_out\n\{\n.*?\n\};', '', src, flags=re.S)
    if re.search(r'\bmain0_out\s*(?:\w+\s*=\s*)?\{(?!\s*\})', body):
        return False
    fn_provers = [(s, e, _prove_zero_locals(fb)) for s, e, fb in _iter_top_level_functions(body)]
    fallback_prover = _prove_zero_locals('', allow_bi=False)
    for m in re.finditer(rf'\.{re.escape(name)}\b', body):
        rstart = _receiver(body, m.start())
        pre = body[:rstart].rstrip()
        if pre.endswith(('++', '--', '&')):
            return False
        after = body[m.end():]
        if re.match(r'\s*(?:\+\+|--|[+\-*/%&|^]=|<<=|>>=)', after):
            return False
        if re.match(r'\s*=(?!=)', after):
            rhs_m = re.match(r'\s*=\s*([^;\n]+);', after)
            if not rhs_m:
                return False
            prover = fallback_prover
            for s, e, p in fn_provers:
                if s <= m.start() < e:
                    prover = p
                    break
            if not prover(rhs_m.group(1)):
                return False
    return True


def _drop_fragment_entries(src):
    """src without its fragment entry points (a function runs from a line 'fragment ...' to the next line '}')"""
    out, lines, i = [], src.split('\n'), 0
    while i < len(lines):
        if re.match(r'(\[\[[^\]]*\]\] )?fragment ', lines[i]):
            while i < len(lines) and lines[i] != '}': i += 1
            i += 1; continue
        out.append(lines[i]); i += 1
    return '\n'.join(out)


def _strip_head(src):
    return '\n'.join(l for l in src.split('\n') if not re.match(r'\s*#include\b|\s*using namespace metal;|#pragma clang fp\b', l))


def _fconsts(src):
    """the function constant declarations (name -> (index, line)) at the top level"""
    return {m[2]: (int(m[3]), m[0]) for m in re.finditer(r'(?m)^constant (\w+) (\w+) \[\[function_constant\((\d+)\)\]\];$', src)}


def compose(vs_src, fs_src):
    # The vertex side: the pulling entry main0 as a function of its resources and the draw's numbers (or main0 directly for attribute-less [[vertex_id]] VSs)
    pulled, info = dmsh_pull.variant(vs_src)
    if pulled is None or not isinstance(info, dict):
        if info == 'no stage input' and '[[stage_in]]' not in vs_src and not re.search(r'\nstruct main0_in\n\{', vs_src):
            pulled = dmsh_pull._drop_entries(vs_src, ('main0',))
        else:
            raise ValueError(f'pc: no pulling entry: {info}')
    vouts = _struct(pulled, 'main0_out')
    pos = [n for t, n, a, at in vouts if 'position' in at]
    if len(pos) != 1: raise ValueError('pc: no position')
    clip_members = []
    zero_vout_members = []
    drop_vout_attrs = set()
    vloc = {}
    for t, n, a, at in vouts:
        if 'clip_distance' in at:
            if t != 'float': raise ValueError('pc: the vertex shader writes clip distances or a layer')
            clip_members.append((n, int(a) if a else None))
            drop_vout_attrs.add('clip_distance')
        for la in ('viewport_array_index', 'render_target_array_index'):
            if la in at:
                if a: raise ValueError('pc: the vertex shader writes clip distances or a layer')
                zero_vout_members.append((n, la))
        for x in at:
            u = re.fullmatch(r'user\(locn(\d+)\)', x)
            if u:
                if t not in _VARYING_INFO or a: raise ValueError('pc: a vertex output not supported: ' + n)
                vloc[int(u[1])] = (n, t)
    m = re.search(r'\nvertex main0_out main0\(([^\n]*)\)\n\{\n', pulled)
    if not m: raise ValueError('pc: no vertex main0')
    vargs, vparams, vres = [], [], []
    for p in dmsh_side_params(m[1]):
        a = _PARAMS.fullmatch(p)
        if not a: raise ValueError('pc: vertex parameter ' + p)
        vparams.append(f'{a[1]} {a[2]}')
        if a[3] in _BUILTIN_V: vargs.append(_BUILTIN_V[a[3]])
        elif a[3] == 'buffer' and int(a[4]) not in (DRAW_SLOT, FS_SLOT, BLEND_SLOT): vargs.append(a[2]); vres.append(re.sub(r'\b(spvDescriptorSetBuffer0|dm_vlayout)\b', r'dm_v::\1', p))
        else: raise ValueError('pc: vertex parameter ' + p)
    no_contract = '    #pragma clang fp contract(off)\n' if '#pragma clang fp contract(off)' in vs_src else ''
    pulled = pulled[:m.start()] + '\nstatic inline main0_out dm_vs(' + ', '.join(vparams) + ')\n{\n' + no_contract + pulled[m.end():]
    pulled = re.sub(r'\nvertex main0_out main0(?:_z)?_wl\([^\n]*\)\n\{\n.*?\n\}\n', '\n', pulled, flags=re.S)   # the wide-line entries (dmsh_pull.py <entry>_wl, upstream 7eaf79116): a kernel draws no lines
    pulled = re.sub(r'\nvertex main0_out main0_z\([^\n]*\)\n\{\n.*?\n\}\n', '\n', pulled, flags=re.S)
    if re.search(r'(?m)^vertex ', pulled): raise ValueError('pc: a vertex entry left over')
    for n, la in zero_vout_members:
        if not _is_const_zero_member(pulled, n):
            raise ValueError('pc: the vertex shader writes clip distances or a layer')
        drop_vout_attrs.add(la)
    if drop_vout_attrs:
        pulled = _strip_struct_attrs(pulled, 'main0_out', drop_vout_attrs)
    if re.search(r'\[\[(clip_distance|render_target_array_index|viewport_array_index)\]\]', pulled):
        raise ValueError('pc: the vertex shader writes clip distances or a layer')

    # The pixel side: dm_body_main0 with its samples through dm_qs
    fsb = dmsh_side.shared_body(fs_src)
    if fsb is None: raise ValueError('pc: no shared body')
    fins = _struct(fsb, 'main0_in') if re.search(r'\nstruct main0_in\n\{', fsb) else None   # None: the pixel shader takes no inputs
    fouts = _struct(fsb, 'main0_out')
    for t, n, a, at in fouts:
        if t != 'float4' or a or not re.fullmatch(r'color\(\d\)', at[0]) or len(at) != 1: raise ValueError('pc: a colour output not understood: ' + n)
    b = dmsh_side.body(fsb)
    if not b: raise ValueError('pc: no body')
    bparams = dmsh_side_params(fsb[fsb.index('(', b[0]) + 1:b[1] - 1])
    fsb = _drop_fragment_entries(fsb)
    has_discard = 'discard_fragment' in fsb
    if has_discard:
        # Only permit discard_fragment() when every site lies inside dm_body_main0 and the shader performs no side-effect writes (SSBO/image/atomic).
        bm = dmsh_side.body(fsb)
        if not bm: raise ValueError('pc: no body')
        body_open = fsb.index('{', bm[1])
        body_end = _close(fsb, body_open + 1, '{', '}')
        if 'discard_fragment' in fsb[:body_open] or 'discard_fragment' in fsb[body_end:]:
            raise ValueError('pc: discard_fragment outside dm_body_main0')
        own = re.sub(r'^ +device T& operator \[\] \(size_t pos\) device\n *\{\n *return elements\[pos\];\n *\}', '', fsb, flags=re.M)
        own = _POOL_MARK_RE.sub('', own)
        if re.search(r'\.write\(|\batomic_\w+_explicit\b|\.atomic_\w+\(|^\s*device\s', own, re.M):
            raise ValueError('pc: discard_fragment with memory writes')
        # Add `thread bool& dm_killed` parameter to dm_body_main0 and rewrite `discard_fragment();` -> `dm_killed = true;`
        # (keeping the lane alive so sibling quad lanes compute exact dm_ddx/dm_ddy gradients).
        sig_end = bm[1] - 1
        sep = ', ' if bparams else ''
        inner = re.sub(r'\bdiscard_fragment\s*\(\s*\)\s*;', 'dm_killed = true;', fsb[body_open:body_end])
        fsb = fsb[:sig_end] + f'{sep}thread bool& dm_killed' + fsb[sig_end:body_open] + inner + fsb[body_end:]
    has_deriv = bool(_DERIV_RE.search(fsb))
    if has_deriv:
        # Exact signed 2x2 quad derivatives: only permit dfdx/dfdy/fwidth inside dm_body_main0 and pass dm_i as dm_qi.
        bm = dmsh_side.body(fsb)
        if not bm: raise ValueError('pc: no body')
        body_open = fsb.index('{', bm[1])
        body_end = _close(fsb, body_open + 1, '{', '}')
        if _DERIV_RE.search(fsb[:body_open]) or _DERIV_RE.search(fsb[body_end:]):
            raise ValueError('pc: dfdx/dfdy/fwidth outside dm_body_main0')
        sig_end = bm[1] - 1
        sep = ', ' if (bparams or has_discard) else ''
        inner = _rewrite_derivs(fsb[body_open:body_end])
        fsb = fsb[:sig_end] + f'{sep}uint dm_qi' + fsb[sig_end:body_open] + inner + fsb[body_end:]
    if _SAMPLE_POS_RE.search(fsb):
        bm = dmsh_side.body(fsb)
        if not bm: raise ValueError('pc: no body')
        body_open = fsb.index('{', bm[1])
        body_end = _close(fsb, body_open + 1, '{', '}')
        if _SAMPLE_POS_RE.search(fsb[:body_open]) or _SAMPLE_POS_RE.search(fsb[body_end:]):
            raise ValueError('pc: get_sample_position outside dm_body_main0')
        inner = _rewrite_sample_pos(fsb[body_open:body_end])
        fsb = fsb[:body_open] + inner + fsb[body_end:]
    scmp_lvl0 = _has_implicit_scmp(fsb)
    has_calc_lod = bool(re.search(r'\.calculate_(?:un)?clamped_lod\s*\(', fsb))
    fsb = gradient_samples(fsb, allow_discard=has_discard, allow_scmp_lvl0=True, allow_calc_lod=True)
    bargs = []
    has_blend = False
    has_sample_id = False
    has_quad_lane = False
    for p in bparams:
        a = re.fullmatch(r'(.+?)\s*(\w+)', p)
        if a is None: raise ValueError('pc: body parameter ' + p)
        name = a[2]
        if name == 'in': bargs.append('dm_in')
        elif 'spvDescriptorSetBuffer0' in p: bargs.append('dm_fset')
        elif 'dm_blend_state' in p: bargs.append('dm_fblend'); has_blend = True
        elif name == 'gl_FragCoord': bargs.append('dm_fc')
        elif name == 'gl_FrontFacing': bargs.append('dm_front')
        elif name == 'gl_SampleID': bargs.append('0u'); has_sample_id = True
        elif name == 'gl_SubgroupInvocationID':
            if not _is_quad_only_subgroup_id(fsb):
                raise ValueError('pc: non-quad gl_SubgroupInvocationID')
            bargs.append('dm_l & 3u'); has_quad_lane = True
        else: raise ValueError('pc: body parameter ' + p)
    if has_discard: bargs.append('dm_killed')
    if has_deriv: bargs.append('dm_i')

    # Function constants: one declaration per index across both sides (the host sets each once)
    fc_v, fc_f = _fconsts(pulled), _fconsts(fsb)
    hoist = {}
    for d in (fc_v, fc_f):
        for name, (idx, line) in d.items():
            if name in hoist and hoist[name][0] != idx: raise ValueError('pc: function constant ' + name + ' at two indices')
            if any(i == idx and n != name for n, (i, _) in hoist.items()): raise ValueError(f'pc: function constant {idx} under two names')
            hoist[name] = (idx, line)
    for name, (idx, line) in hoist.items():
        pulled = pulled.replace(line + '\n', ''); fsb = fsb.replace(line + '\n', '')

    # The inputs: each from the vertex output at its location
    interp = []
    for t, n, a, at in fins or []:
        u = [re.fullmatch(r'user\(locn(\d+)\)', x) for x in at]; u = [x for x in u if x]
        if t not in _VARYING_INFO or a or len(u) != 1: raise ValueError('pc: an input not understood: ' + n)
        fe, _, fzero = _VARYING_INFO[t]
        kind = 'flat' if 'flat' in at else 'lin' if any('no_perspective' in x for x in at) else 'persp'
        if fe != 'float' and kind != 'flat': raise ValueError('pc: non-flat integer input: ' + n)
        loc = int(u[0][1])
        if loc not in vloc: interp.append(f'    dm_in.{n} = {t}({fzero});'); continue
        vn, vt = vloc[loc]
        if kind == 'flat': interp.append(f'    dm_in.{n} = {_adapt_varying(f"dm_o0.{vn}", vt, t)};')
        else:
            w = 'dm_bp' if kind == 'persp' else 'dm_bl'
            ve, vw, _ = _VARYING_INFO[vt]
            vflt = _VEC_NAME[('float', vw)]
            def _vval(k, ve=ve, vflt=vflt, vn=vn): return f'as_type<{vflt}>(dm_o{k}.{vn})' if ve != 'float' else f'dm_o{k}.{vn}'
            mix = f'{w}.x * {_vval(0)} + {w}.y * {_vval(1)} + {w}.z * {_vval(2)}'
            interp.append(f'    dm_in.{n} = {_adapt_varying(mix, vflt, t, wrap=True)};')
    fin_decl = '\n'.join(f'    {t} {n};' for t, n, a, at in fins or [])
    if fins is not None: fsb = re.sub(r'\nstruct main0_in\n\{\n.*?\n\};', '\nstruct main0_in\n{\n' + fin_decl + '\n};', fsb, count=1, flags=re.S)

    clip_checks = []
    for cname, clen in clip_members:
        if clen is None:
            clip_checks.append(f'    dm_cov = dm_cov && ((dm_bp.x * dm_o0.{cname} + dm_bp.y * dm_o1.{cname} + dm_bp.z * dm_o2.{cname}) >= 0.0f);')
        else:
            clip_checks.append(f'    for (uint dm_ci = 0u; dm_ci < {clen}u; dm_ci++) dm_cov = dm_cov && ((dm_bp.x * dm_o0.{cname}[dm_ci] + dm_bp.y * dm_o1.{cname}[dm_ci] + dm_bp.z * dm_o2.{cname}[dm_ci]) >= 0.0f);')
    clip_block = ('\n' + '\n'.join(clip_checks)) if clip_checks else ''
    ncol = max(int(_colour_slot(at[0])) for t, n, a, at in fouts) + 1
    writes = '\n'.join(f'        dm_put(dm_t{c}, dm_s{c}, dm_d.bl[{c}], dm_d.bc, dm_r.{n}, dm_px);' for t, n, a, at in fouts for c in (_colour_slot(at[0]),))
    tex = ''.join(f', texture2d<float, access::write> dm_t{i} [[texture({i})]], texture2d<float, access::read> dm_s{i} [[texture({8 + i})]]' for i in range(ncol))
    vcall = ', '.join(vargs)
    vlist = (', '.join(vres) + ', ') if vres else ''
    fblend_param = f'constant dm_f::dm_blend_state& dm_fblend [[buffer({BLEND_SLOT})]], ' if has_blend else ''
    out = ['#include <metal_stdlib>', '#include <simd/simd.h>', '#include <metal_atomic>', 'using namespace metal;',
           *[line for _, (_, line) in sorted(hoist.items(), key=lambda kv: kv[1][0])],
           HELPERS,
           'namespace dm_v {', _strip_head(pulled), '}', 'namespace dm_f {', _strip_head(fsb), '}',
           # vp: the viewport (x, y, width, height: a negative height flips it); dr: its depth range; rect: the pixels written (x0, y0, x1, y1);
           # zf: the depth test's compare function + 1 (Metal's numbering; 0 none), zq: the depth format's unorm bits to round the pixel's depth to (0: float); bc: the blend constant; bl: each target's blending and write mask (dm_put);
           # base: the dispatch's first pixel; vtx: first vertex, base vertex, base instance, index type (0 none, 1-3: 8, 16, 32 bits) and buffer; count: 3, 4 (strip) or 6; vis: the occlusion query slot the covered pixels are added to (null: none); face: cull mode (0 none, 1 front, 2 back) and front winding (0 clockwise, 1 counter-clockwise)
           BLEND, 'struct dm_pc_draw { float4 vp; float2 dr; uint4 rect; uint2 base; uint first; int base_vertex; uint base_instance; uint itype; device const uchar* ib; uint cull; uint ccw; uint count; uint strip; device atomic_uint* vis; uint zf; uint zq; float4 bc; dm_pc_blend bl[8]; };',
           f'''kernel void {ENTRY}({vlist}constant dm_f::spvDescriptorSetBuffer0& dm_fset [[buffer({FS_SLOT})]], {fblend_param}
    constant dm_pc_draw& dm_d [[buffer({DRAW_SLOT})]]{tex}, depth2d<float, access::read> dm_dz [[texture(16)]], uint dm_l [[thread_index_in_threadgroup]], uint2 dm_tg [[threadgroup_position_in_grid]])
{{
    uint dm_q = dm_l >> 2, dm_i = dm_l & 3u;
    uint2 dm_px = dm_d.base + dm_tg * 8u + uint2((dm_q & 3u) * 2u + (dm_i & 1u), (dm_q >> 2) * 2u + (dm_i >> 1));
    uint dm_bv = uint(dm_d.base_vertex), dm_bi = dm_d.base_instance, dm_iid = dm_bi;
    // The vertex shader once per vertex: lanes 0 to count - 1, shared through threadgroup memory
    threadgroup dm_v::main0_out dm_ov[6];
    uint dm_n = min(dm_d.count, 6u);
    if (dm_l < dm_n) {{
        uint k = dm_l, dm_ix = dm_d.first + k;
        if (dm_d.itype == 1u) dm_ix = uint(dm_d.ib[dm_ix]); else if (dm_d.itype == 2u) dm_ix = uint(((device const ushort*)dm_d.ib)[dm_ix]); else if (dm_d.itype == 3u) dm_ix = ((device const uint*)dm_d.ib)[dm_ix];
        uint dm_vid = dm_ix + uint(dm_d.base_vertex);
        dm_ov[k] = dm_v::dm_vs({vcall});
    }}
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float2 dm_p = float2(dm_px) + 0.5;
    // The triangle that covers the pixel (the first; a lane no triangle covers runs as a helper with triangle 0's interpolants): a list's 3k..3k+2, a strip's k, k+1, k+2 with odd ones turned to keep the winding
    uint dm_nt = dm_d.strip ? (dm_n >= 3u ? dm_n - 2u : 0u) : dm_n / 3u;
    uint3 dm_tv = uint3(0u, 1u, 2u); bool dm_hit = false;
    float3 dm_bl = float3(1.0, 0.0, 0.0), dm_iw = float3(1.0); float dm_area = 0.0; float4 dm_c0 = float4(0.0), dm_c1 = float4(0.0), dm_c2 = float4(0.0);
    for (uint t = 0u; t < dm_nt && !dm_hit; t++) {{
        uint3 tv = dm_d.strip ? ((t & 1u) ? uint3(t + 1u, t, t + 2u) : uint3(t, t + 1u, t + 2u)) : uint3(3u * t, 3u * t + 1u, 3u * t + 2u);
        float4 c0 = dm_ov[tv.x].{pos[0]}, c1 = dm_ov[tv.y].{pos[0]}, c2 = dm_ov[tv.z].{pos[0]};
        float3 iw = 1.0 / float3(c0.w, c1.w, c2.w);
        float2 w0 = dm_d.vp.xy + (float2(0.5, -0.5) * c0.xy * iw.x + 0.5) * dm_d.vp.zw;
        float2 w1 = dm_d.vp.xy + (float2(0.5, -0.5) * c1.xy * iw.y + 0.5) * dm_d.vp.zw;
        float2 w2 = dm_d.vp.xy + (float2(0.5, -0.5) * c2.xy * iw.z + 0.5) * dm_d.vp.zw;
        float area = (w1.x - w0.x) * (w2.y - w0.y) - (w2.x - w0.x) * (w1.y - w0.y);
        float3 e = float3((w2.x - w1.x) * (dm_p.y - w1.y) - (w2.y - w1.y) * (dm_p.x - w1.x),
                          (w0.x - w2.x) * (dm_p.y - w2.y) - (w0.y - w2.y) * (dm_p.x - w2.x),
                          (w1.x - w0.x) * (dm_p.y - w0.y) - (w1.y - w0.y) * (dm_p.x - w0.x));
        float3 bl = area != 0.0 ? e / area : float3(1.0, 0.0, 0.0);
        bool hit = area != 0.0 && all(bl >= 0.0);
        if (hit || t == 0u) {{ dm_tv = tv; dm_bl = bl; dm_iw = iw; dm_area = area; dm_c0 = c0; dm_c1 = c1; dm_c2 = c2; dm_hit = hit; }}
    }}
    dm_v::main0_out dm_o0 = dm_ov[dm_tv.x], dm_o1 = dm_ov[dm_tv.y], dm_o2 = dm_ov[dm_tv.z];
    bool dm_front = (dm_area < 0.0) == (dm_d.ccw != 0u);
    bool dm_cov = dm_hit && !(dm_d.cull == 1u && dm_front) && !(dm_d.cull == 2u && !dm_front) && all(dm_px >= dm_d.rect.xy) && all(dm_px < dm_d.rect.zw);
    float3 dm_bw = dm_bl * dm_iw; float dm_sw = dm_bw.x + dm_bw.y + dm_bw.z;
    float3 dm_bp = dm_bw / dm_sw;{clip_block}
    float dm_z = dot(dm_bl, float3(dm_c0.z * dm_iw.x, dm_c1.z * dm_iw.y, dm_c2.z * dm_iw.z));
    float4 dm_fc = float4(dm_p, dm_d.dr.x + dm_z * (dm_d.dr.y - dm_d.dr.x), dm_sw);
{'    dm_f::main0_in dm_in;' if fins is not None else ''}
{chr(10).join(interp)}
{'    bool dm_killed = false;' if has_discard else ''}
    dm_f::main0_out dm_r = dm_f::dm_body_main0({', '.join(bargs)});
    bool dm_pass = {'dm_cov && !dm_killed' if has_discard else 'dm_cov'};
    if (dm_d.zf && dm_pass) {{   // the depth test (no write): the pixel's depth, rounded as the target stores it, against the stored one
        float zf = saturate(dm_fc.z), zs = dm_dz.read(dm_px);
        if (dm_d.zq) {{ float q = float((1u << dm_d.zq) - 1u); zf = rint(zf * q) / q; }}
        switch (dm_d.zf - 1u) {{ case 0u: dm_pass = false; break; case 1u: dm_pass = zf < zs; break; case 2u: dm_pass = zf == zs; break; case 3u: dm_pass = zf <= zs; break;
                                 case 4u: dm_pass = zf > zs; break; case 5u: dm_pass = zf != zs; break; case 6u: dm_pass = zf >= zs; break; default: break; }}
    }}
    if (dm_pass) {{
{writes}
    }}
    if (dm_d.vis) {{ uint n = simd_sum(dm_pass ? 1u : 0u); if (simd_is_first() && n) atomic_fetch_add_explicit(dm_d.vis, n, memory_order_relaxed); }}   // samples passed, as the pass's counting mode would count them
}}''']
    meta = {'colors': ncol, 'entry': ENTRY, 'fconsts': sorted(i for i, _ in hoist.values())}
    if scmp_lvl0: meta['scmp_lvl0'] = True
    if has_deriv: meta['deriv'] = True
    if clip_members: meta['clip_distance'] = True
    if zero_vout_members: meta['const_zero_layer'] = True
    if has_calc_lod: meta['calc_lod'] = True
    if has_sample_id: meta['sample_id'] = True
    if has_quad_lane: meta['quad_lane'] = True
    return '\n'.join(out) + '\n', meta


def dmsh_side_params(s):
    """a parameter list split at its top-level commas"""
    out, depth, cur = [], 0, ''
    for ch in s:
        depth += ch in '<([' ; depth -= ch in '>)]'
        if ch == ',' and not depth: out.append(cur.strip()); cur = ''
        else: cur += ch
    return out + ([cur.strip()] if cur.strip() else [])


if __name__ == '__main__':
    import sys
    msl, info = compose(open(sys.argv[1]).read(), open(sys.argv[2]).read())
    open(sys.argv[3], 'w').write(msl); print(info)
