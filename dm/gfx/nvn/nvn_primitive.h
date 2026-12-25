// Expand indexed fans/quads/quad strips into triangle lists, respecting NVN primitive restart.
#pragma once
#include <stdint.h>
#include <string.h>
static inline size_t nvn_quad_strip_triangles(size_t count) {
    return count < 4 ? 0 : (count / 2 - 1) * 2;
}
// Two successive pairs A,B and C,D enclose A,B,D,C. Use NVIDIA's quad-strip
// diagonal A-D and keep A first in both triangles so Metal's first-vertex
// flat shading matches NVN's default FIRST convention and QUADS.
static inline void nvn_quad_strip_emit(uint32_t *out, uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    out[0] = a; out[1] = b; out[2] = d;
    out[3] = a; out[4] = d; out[5] = c;
}
#if defined(__aarch64__)
#include <arm_neon.h>
static inline void nvn_prim_store2_quads_neon(uint32_t *out, uint32x4_t a, uint32x4_t b) {
    uint32x4_t w0 = vsetq_lane_u32(vgetq_lane_u32(a, 0), a, 3);                  // a0, a1, a2, a0
    uint32x4_t w1 = vcombine_u32(vget_high_u32(a), vget_low_u32(b));              // a2, a3, b0, b1
    uint32x2_t b20 = vset_lane_u32(vgetq_lane_u32(b, 0), vdup_laneq_u32(b, 2), 1);// b2, b0
    uint32x4_t w2 = vcombine_u32(b20, vget_high_u32(b));                          // b2, b0, b2, b3
    vst1q_u32(out, w0);
    vst1q_u32(out + 4, w1);
    vst1q_u32(out + 8, w2);
}
#endif
static inline uint32_t nvn_prim_read_idx(const uint8_t *src, uint32_t i, unsigned bytes) {
    if (!src) return i;   // DrawArrays: first is applied as the base vertex
    if (bytes == 1) return src[i];
    if (bytes == 2) { uint16_t v; memcpy(&v, src + (size_t)i * 2, 2); return v; }
    uint32_t v; memcpy(&v, src + (size_t)i * 4, 4); return v;
}
static inline uint32_t nvn_expand_primitive(uint32_t *out, const uint8_t *src, uint32_t count,
                                           unsigned bytes, unsigned primitive, int restart, uint32_t restart_index) {
    uint32_t used = 0;
    if (!restart) {
        if (primitive == 6) {
            if (count < 3) return 0;
            uint32_t first = nvn_prim_read_idx(src, 0, bytes);
            uint32_t i = 1;
#if defined(__aarch64__)
            uint32x4_t vf = vdupq_n_u32(first);
            if (bytes == 1) {
                for (; i + 16 < count; i += 16) {
                    uint8x16_t cur = vld1q_u8(src + i);
                    uint8x16_t nxt = vld1q_u8(src + i + 1);
                    uint16x8_t c0 = vmovl_u8(vget_low_u8(cur)), c1 = vmovl_high_u8(cur);
                    uint16x8_t n0 = vmovl_u8(vget_low_u8(nxt)), n1 = vmovl_high_u8(nxt);
                    uint32x4x3_t t0 = {{vf, vmovl_u16(vget_low_u16(c0)), vmovl_u16(vget_low_u16(n0))}};
                    uint32x4x3_t t1 = {{vf, vmovl_high_u16(c0), vmovl_high_u16(n0)}};
                    uint32x4x3_t t2 = {{vf, vmovl_u16(vget_low_u16(c1)), vmovl_u16(vget_low_u16(n1))}};
                    uint32x4x3_t t3 = {{vf, vmovl_high_u16(c1), vmovl_high_u16(n1)}};
                    vst3q_u32(out + used,      t0);
                    vst3q_u32(out + used + 12, t1);
                    vst3q_u32(out + used + 24, t2);
                    vst3q_u32(out + used + 36, t3);
                    used += 48;
                }
            } else if (bytes == 2) {
                for (; i + 8 < count; i += 8) {
                    uint16x8_t cur = vld1q_u16((const uint16_t *)(const void *)(src + (size_t)i * 2));
                    uint16x8_t nxt = vld1q_u16((const uint16_t *)(const void *)(src + (size_t)(i + 1) * 2));
                    uint32x4x3_t t0 = {{vf, vmovl_u16(vget_low_u16(cur)), vmovl_u16(vget_low_u16(nxt))}};
                    uint32x4x3_t t1 = {{vf, vmovl_high_u16(cur), vmovl_high_u16(nxt)}};
                    vst3q_u32(out + used,      t0);
                    vst3q_u32(out + used + 12, t1);
                    used += 24;
                }
            } else {
                for (; i + 4 < count; i += 4) {
                    uint32x4_t cur = vld1q_u32((const uint32_t *)(const void *)(src + (size_t)i * 4));
                    uint32x4_t nxt = vld1q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 1) * 4));
                    uint32x4x3_t t0 = {{vf, cur, nxt}};
                    vst3q_u32(out + used, t0);
                    used += 12;
                }
            }
#endif
            uint32_t previous = nvn_prim_read_idx(src, i, bytes);
            for (i++; i < count; i++) {
                uint32_t cur = nvn_prim_read_idx(src, i, bytes);
                out[used++] = first; out[used++] = previous; out[used++] = cur;
                previous = cur;
            }
            return used;
        }
        if (primitive == 8) {
            if (count < 4) return 0;
            uint32_t nq = count & ~1u;
            for (uint32_t i = 0; i + 3 < nq; i += 2) {
                nvn_quad_strip_emit(out + used,
                                    nvn_prim_read_idx(src, i, bytes),
                                    nvn_prim_read_idx(src, i + 1, bytes),
                                    nvn_prim_read_idx(src, i + 2, bytes),
                                    nvn_prim_read_idx(src, i + 3, bytes));
                used += 6;
            }
            return used;
        }
        uint32_t nq = count & ~3u, i = 0;
#if defined(__aarch64__)
        if (bytes == 1) {
            for (; i + 16 <= nq; i += 16) {
                uint8x16_t v = vld1q_u8(src + i);
                uint16x8_t lo = vmovl_u8(vget_low_u8(v)), hi = vmovl_high_u8(v);
                nvn_prim_store2_quads_neon(out + used,      vmovl_u16(vget_low_u16(lo)), vmovl_high_u16(lo));
                nvn_prim_store2_quads_neon(out + used + 12, vmovl_u16(vget_low_u16(hi)), vmovl_high_u16(hi));
                used += 24;
            }
        } else if (bytes == 2) {
            for (; i + 8 <= nq; i += 8) {
                uint16x8_t v = vld1q_u16((const uint16_t *)(const void *)(src + (size_t)i * 2));
                nvn_prim_store2_quads_neon(out + used, vmovl_u16(vget_low_u16(v)), vmovl_high_u16(v));
                used += 12;
            }
        } else {
            for (; i + 8 <= nq; i += 8) {
                uint32x4_t a = vld1q_u32((const uint32_t *)(const void *)(src + (size_t)i * 4));
                uint32x4_t b = vld1q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 4) * 4));
                nvn_prim_store2_quads_neon(out + used, a, b);
                used += 12;
            }
        }
#endif
        for (; i < nq; i += 4) {
            uint32_t q0 = nvn_prim_read_idx(src, i, bytes), q1 = nvn_prim_read_idx(src, i + 1, bytes);
            uint32_t q2 = nvn_prim_read_idx(src, i + 2, bytes), q3 = nvn_prim_read_idx(src, i + 3, bytes);
            out[used++] = q0; out[used++] = q1; out[used++] = q2;
            out[used++] = q0; out[used++] = q2; out[used++] = q3;
        }
        return used;
    }
    uint32_t have = 0, first = 0, previous = 0, quad[4];
    for (uint32_t i = 0; i < count; i++) {
        uint32_t index = nvn_prim_read_idx(src, i, bytes);
        if (index == restart_index) { have = 0; continue; }
        if (primitive == 6) {
            if (!have) first = index;
            else if (have >= 2) { out[used++] = first; out[used++] = previous; out[used++] = index; }
            previous = index;
            if (have < 2) have++;
        } else {
            quad[have++] = index;
            if (have == 4 && primitive == 8) {
                nvn_quad_strip_emit(out + used, quad[0], quad[1], quad[2], quad[3]);
                used += 6;
                quad[0] = quad[2]; quad[1] = quad[3]; have = 2;
            } else if (have == 4) {
                out[used++] = quad[0]; out[used++] = quad[1]; out[used++] = quad[2];
                out[used++] = quad[0]; out[used++] = quad[2]; out[used++] = quad[3];
                have = 0;
            }
        }
    }
    return used;
}
