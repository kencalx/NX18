// Three-component texels (RGB8 / RGB16 / RGB32) widened to the host texture's four components (rgb3_expand: a = one) or packed back to three (rgb3_pack), on the GPU, for copies
// between guest memory and a host texture (nvn_mtl.m rgb3_conv_gpu; ported from upstream NXNative f1600c814). comp: bytes per component (1, 2 or 4). The three-component side may
// sit at any byte offset and stride; the four-component side is the frame arena's, aligned
#include <metal_stdlib>
using namespace metal;
struct P { device const uchar *s; device uchar *d; ulong srow, simg, drow, dimg; uint w, h, comp, one; };
kernel void rgb3_expand(constant P &p [[buffer(0)]], uint3 g [[thread_position_in_grid]]) {
    if (g.x >= p.w || g.y >= p.h) return;
    device const uchar *sp = p.s + ulong(g.z) * p.simg + ulong(g.y) * p.srow + ulong(g.x) * (p.comp * 3u);
    device uchar *dp = p.d + ulong(g.z) * p.dimg + ulong(g.y) * p.drow + ulong(g.x) * (p.comp * 4u);
    if (p.comp == 4u) {
        device uint *q = (device uint *)dp;
        if ((reinterpret_cast<ulong>(sp) & 3ul) == 0ul) { device const uint *r = (device const uint *)sp; q[0] = r[0]; q[1] = r[1]; q[2] = r[2]; }
        else for (uint i = 0; i < 12u; i++) dp[i] = sp[i];
        q[3] = p.one;
    } else if (p.comp == 2u) {
        device ushort *q = (device ushort *)dp;
        if ((reinterpret_cast<ulong>(sp) & 1ul) == 0ul) { device const ushort *r = (device const ushort *)sp; q[0] = r[0]; q[1] = r[1]; q[2] = r[2]; }
        else for (uint i = 0; i < 6u; i++) dp[i] = sp[i];
        q[3] = ushort(p.one);
    } else {
        dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2]; dp[3] = uchar(p.one);
    }
}
kernel void rgb3_pack(constant P &p [[buffer(0)]], uint3 g [[thread_position_in_grid]]) {
    if (g.x >= p.w || g.y >= p.h) return;
    device const uchar *sp = p.s + ulong(g.z) * p.simg + ulong(g.y) * p.srow + ulong(g.x) * (p.comp * 4u);
    device uchar *dp = p.d + ulong(g.z) * p.dimg + ulong(g.y) * p.drow + ulong(g.x) * (p.comp * 3u);
    if (p.comp == 4u) {
        device const uint *r = (device const uint *)sp;
        if ((reinterpret_cast<ulong>(dp) & 3ul) == 0ul) { device uint *q = (device uint *)dp; q[0] = r[0]; q[1] = r[1]; q[2] = r[2]; }
        else for (uint i = 0; i < 12u; i++) dp[i] = sp[i];
    } else if (p.comp == 2u) {
        device const ushort *r = (device const ushort *)sp;
        if ((reinterpret_cast<ulong>(dp) & 1ul) == 0ul) { device ushort *q = (device ushort *)dp; q[0] = r[0]; q[1] = r[1]; q[2] = r[2]; }
        else for (uint i = 0; i < 6u; i++) dp[i] = sp[i];
    } else {
        dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2];
    }
}
