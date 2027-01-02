// SPDX-License-Identifier: Apache-2.0
// ZeroFG 1.4 Metal 4.1 kernels (canonical source in dm/gfx/msl/zerofg.metal) plus
// Beam Stream NV12 / P010 -> RGB compute conversion for iOS/iPadOS streaming.

#if __has_include("../../../../dm/gfx/msl/zerofg.metal")
#include "../../../../dm/gfx/msl/zerofg.metal"
#elif __has_include("zerofg_shared.h")
#include "zerofg_shared.h"
#else
#include "zerofg.metal"
#endif

// ---- Beam Stream NV12 / P010 -> RGB compute conversion for ZeroFG 1.4 ----
struct BeamZfgYuvParams {
    uint2 size;
    int matrixMode; // 0 = BT.709, 1 = BT.601, 2 = BT.2020
    int fullRange;  // 0 = video range, 1 = full range
    int isHDR;      // 0 = SDR [0,1], 1 = HDR10 PQ (>=0)
    int isP010;     // 0 = 8-bit NV12, 1 = 10-bit P010 (MSB-aligned in r16Unorm/rg16Unorm)
};

kernel void zfg_yuv_to_rgb(
    texture2d<float, access::read> yTex [[texture(0)]],
    texture2d<float, access::sample> uvTex [[texture(1)]],
    texture2d<float, access::write> outRGB [[texture(2)]],
    constant BeamZfgYuvParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.size.x || gid.y >= p.size.y) return;
    constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uvCoord = (float2(gid) + 0.5f) / float2(p.size);
    float y = yTex.read(gid).r;
    float2 uv = uvTex.sample(s_lin, uvCoord, level(0)).rg;
    float cb, cr;
    if (p.fullRange == 0) {
        if (p.isP010 != 0) {
            y = (y - 4096.0f / 65535.0f) * (65535.0f / 56064.0f);
            cb = (uv.x - 32768.0f / 65535.0f) * (65535.0f / 57344.0f);
            cr = (uv.y - 32768.0f / 65535.0f) * (65535.0f / 57344.0f);
        } else {
            y = (y - 16.0f / 255.0f) * (255.0f / 219.0f);
            cb = (uv.x - 128.0f / 255.0f) * (255.0f / 224.0f);
            cr = (uv.y - 128.0f / 255.0f) * (255.0f / 224.0f);
        }
    } else {
        if (p.isP010 != 0) {
            y = y * (65535.0f / 65472.0f);
            cb = (uv.x - 32768.0f / 65535.0f) * (65535.0f / 65472.0f);
            cr = (uv.y - 32768.0f / 65535.0f) * (65535.0f / 65472.0f);
        } else {
            cb = uv.x - 128.0f / 255.0f;
            cr = uv.y - 128.0f / 255.0f;
        }
    }
    float r, g, b;
    if (p.matrixMode == 1) {
        r = y + 1.402f * cr;
        g = y - 0.344136f * cb - 0.714136f * cr;
        b = y + 1.772f * cb;
    } else if (p.matrixMode == 2) {
        r = y + 1.4746f * cr;
        g = y - 0.164553f * cb - 0.571353f * cr;
        b = y + 1.8814f * cb;
    } else {
        r = y + 1.5748f * cr;
        g = y - 0.187324f * cb - 0.468124f * cr;
        b = y + 1.8556f * cb;
    }
    float3 rgb = (p.isHDR != 0) ? max(float3(r, g, b), float3(0.0f)) : saturate(float3(r, g, b));
    outRGB.write(float4(rgb, 1.0f), gid);
}
