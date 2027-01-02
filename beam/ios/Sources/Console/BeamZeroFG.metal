// SPDX-License-Identifier: Apache-2.0
// ZeroFG — frame generation for mobile GPUs
// https://github.com/ZeroFGLabs/ZeroFG
// Copyright 2026 hy300leosquizz and the ZeroFG contributors
// Version: 1.4.0
// Used under: Apache-2.0
// Local changes: Cross-compiled prebuilt rc3 SPIR-V compute shaders to Metal 4.1 MSL via spirv-cross --msl --msl-version 30100, amalgamated into dm/gfx/msl/zerofg.metal and beam/ios/Sources/Console/BeamZeroFG.metal with per-stage C++ namespaces, and adapted zfg_fine_apple32 for Apple Silicon 32-lane SIMD-groups.

#pragma clang diagnostic ignored "-Wunused-variable"
#pragma clang diagnostic ignored "-Wunused-parameter"
#pragma clang diagnostic ignored "-Wmissing-prototypes"
#pragma clang diagnostic ignored "-Wmissing-braces"
#pragma clang diagnostic ignored "-Wunused-const-variable"
#pragma clang diagnostic ignored "-Wunused-function"

#include <metal_stdlib>
#include <simd/simd.h>
#include <metal_atomic>

using namespace metal;

constant int DF_DIR_tmp [[function_constant(0)]];
constant int DF_DIR = is_function_constant_defined(DF_DIR_tmp) ? DF_DIR_tmp : 0;
constant int DF_OPTS_tmp [[function_constant(1)]];
constant int DF_OPTS = is_function_constant_defined(DF_OPTS_tmp) ? DF_OPTS_tmp : 0;
constant float DF_TIME0_tmp [[function_constant(3)]];
constant float DF_TIME0 = is_function_constant_defined(DF_TIME0_tmp) ? DF_TIME0_tmp : 0.0;
constant float DF_TIME1_tmp [[function_constant(4)]];
constant float DF_TIME1 = is_function_constant_defined(DF_TIME1_tmp) ? DF_TIME1_tmp : 0.0;
constant float DF_TIME2_tmp [[function_constant(5)]];
constant float DF_TIME2 = is_function_constant_defined(DF_TIME2_tmp) ? DF_TIME2_tmp : 0.0;

// ---- Stage 0: zfg_down ----
namespace zfg_ns_0 {
template<typename T, uint Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    
    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }
    
    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }
    
    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }
    
    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

struct PyrBuf
{
    float pyr[1];
};

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

struct DensBuf
{
    float dens[1];
};

constant int _685 = (DF_OPTS & 4);
constant bool _686 = (_685 == 0);
constant int _761 = (DF_OPTS & 2);
constant bool both = (_761 == 0);
constant int _909 = (DF_OPTS & 1);
constant bool _910 = (_909 != 0);

constant spvUnsafeArray<float, 5> _842 = spvUnsafeArray<float, 5>({ 0.0625, 0.25, 0.375, 0.25, 0.0625 });
}
kernel void zfg_down(device zfg_ns_0::PyrBuf& _47 [[buffer(0)]], constant zfg_ns_0::Push& pc [[buffer(1)]], device zfg_ns_0::DensBuf& _540 [[buffer(2)]], texture2d<float> texB [[texture(0)]], texture2d<float> texA [[texture(1)]], texture2d<float> realB [[texture(2)]], texture2d<float> realA [[texture(3)]], texture2d<float, access::write> outA [[texture(4)]], texture2d<float, access::write> outB [[texture(5)]], sampler texBSmplr [[sampler(0)]], sampler texASmplr [[sampler(1)]], sampler realBSmplr [[sampler(2)]], sampler realASmplr [[sampler(3)]], uint gl_LocalInvocationIndex [[thread_index_in_threadgroup]], uint3 gl_LocalInvocationID [[thread_position_in_threadgroup]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    using namespace zfg_ns_0;

    threadgroup spvUnsafeArray<float4, 64> hud_sig;
    threadgroup spvUnsafeArray<float, 64> hud_n;
    do
    {
        int _667 = int(gl_GlobalInvocationID.x);
        int _671 = int(gl_GlobalInvocationID.y);
        bool _676 = _667 < pc.a.x;
        bool _683;
        if (_676)
        {
            _683 = _671 < pc.a.y;
        }
        else
        {
            _683 = _676;
        }
        bool _692;
        if (_686)
        {
            _692 = pc.c.x == 2;
        }
        else
        {
            _692 = _686;
        }
        bool _698;
        if (_692)
        {
            _698 = pc.c.y != 0;
        }
        else
        {
            _698 = _692;
        }
        if (_698)
        {
            do
            {
                float4 _1717;
                float _1720;
                if (_683)
                {
                    spvUnsafeArray<spvUnsafeArray<float3, 3>, 3> _1032;
                    for (int _1715 = 0; _1715 < 3; _1715++)
                    {
                        for (int _1794 = 0; _1794 < 3; _1794++)
                        {
                            if ((_1794 < 2) || (_1715 < 2))
                            {
                                _1032[_1715][_1794] = realA.read(uint2(min(int2((2 * _667) + _1794, (2 * _671) + _1715), int2(pc.b.x - 1, pc.b.y - 1))), 0).xyz;
                            }
                        }
                    }
                    float4 _1718;
                    float _1721;
                    _1721 = 0.0;
                    _1718 = float4(0.0);
                    float4 _1783;
                    float _1791;
                    for (int _1716 = 0; _1716 < 2; _1721 = _1791, _1718 = _1783, _1716++)
                    {
                        _1791 = _1721;
                        _1783 = _1718;
                        float4 _1817;
                        float _1818;
                        for (int _1778 = 0; _1778 < 2; _1791 = _1818, _1783 = _1817, _1778++)
                        {
                            int _1131 = (2 * _667) + _1778;
                            int _1135 = (2 * _671) + _1716;
                            bool _1140 = _1131 >= pc.b.x;
                            bool _1148;
                            if (!_1140)
                            {
                                _1148 = _1135 >= pc.b.y;
                            }
                            else
                            {
                                _1148 = _1140;
                            }
                            if (_1148)
                            {
                                _1818 = _1791;
                                _1817 = _1783;
                                continue;
                            }
                            float _1161 = dot(_1032[_1716][_1778], float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625));
                            float3 _1167 = abs(_1032[_1716][_1778] - realB.read(uint2(int2(_1131, _1135)), 0).xyz);
                            float4 _1679 = _1783;
                            _1679.x = fast::max(_1783.x, fast::max(_1167.x, fast::max(_1167.y, _1167.z)));
                            float4 _1784;
                            if ((_1131 + 1) < pc.b.x)
                            {
                                float4 _1683 = _1679;
                                _1683.y = fast::max(_1783.y, abs(dot(_1032[_1716][_1778 + 1], float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)) - _1161));
                                _1784 = _1683;
                            }
                            else
                            {
                                _1784 = _1679;
                            }
                            float4 _1787;
                            if ((_1135 + 1) < pc.b.y)
                            {
                                float4 _1687 = _1784;
                                _1687.z = fast::max(_1784.z, abs(dot(_1032[_1716 + 1][_1778], float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)) - _1161));
                                _1787 = _1687;
                            }
                            else
                            {
                                _1787 = _1784;
                            }
                            float4 _1696 = _1787;
                            _1696.w = _1787.w + (fast::max(_1032[_1716][_1778].x, fast::max(_1032[_1716][_1778].y, _1032[_1716][_1778].z)) - fast::min(_1032[_1716][_1778].x, fast::min(_1032[_1716][_1778].y, _1032[_1716][_1778].z)));
                            _1818 = _1791 + 1.0;
                            _1817 = _1696;
                        }
                    }
                    _1720 = _1721;
                    _1717 = _1718;
                }
                else
                {
                    _1720 = 0.0;
                    _1717 = float4(0.0);
                }
                hud_sig[gl_LocalInvocationIndex] = _1717;
                hud_n[gl_LocalInvocationIndex] = _1720;
                threadgroup_barrier(mem_flags::mem_threadgroup);
                int2 _1246 = int2(gl_LocalInvocationID.xy);
                bool _1250 = (_1246.x & 1) != 0;
                bool _1258;
                if (!_1250)
                {
                    _1258 = (_1246.y & 1) != 0;
                }
                else
                {
                    _1258 = _1250;
                }
                if (_1258)
                {
                    break;
                }
                int _1263 = pc.c.y & 65535;
                int _1267 = (pc.c.y >> 16) & 4095;
                int2 _1276 = int2(_667, _671) >> int2(1);
                int _1278 = _1276.x;
                bool _1280 = _1278 >= _1263;
                bool _1288;
                if (!_1280)
                {
                    _1288 = _1276.y >= _1267;
                }
                else
                {
                    _1288 = _1280;
                }
                if (_1288)
                {
                    break;
                }
                int _1723;
                float _1724;
                float4 _1725;
                _1725 = float4(0.0);
                _1724 = 0.0;
                _1723 = 0;
                float4 _1731;
                float _1732;
                for (; _1723 < 2; _1725 = _1731, _1724 = _1732, _1723++)
                {
                    _1732 = _1724;
                    _1731 = _1725;
                    for (int _1729 = 0; _1729 < 2; )
                    {
                        uint _1307 = gl_LocalInvocationIndex + uint((_1723 * 8) + _1729);
                        _1732 += hud_n[_1307];
                        _1731 = float4(fast::max(_1731.x, hud_sig[_1307].x), fast::max(_1731.y, hud_sig[_1307].y), fast::max(_1731.z, hud_sig[_1307].z), _1731.w + hud_sig[_1307].w);
                        _1729++;
                        continue;
                    }
                }
                if (_1724 == 0.0)
                {
                    break;
                }
                int _1351 = _1263 * _1267;
                int _1358 = (_1276.y * _1263) + _1278;
                float _1726;
                if (_1725.x < 0.0199999995529651641845703125)
                {
                    _1726 = fast::min(_540.dens[_1358] + float(max((pc.c.y >> 28), 1)), 8.0);
                }
                else
                {
                    _1726 = 0.0;
                }
                _540.dens[_1358] = _1726;
                float _1378 = _1726 * 0.125;
                int _1380 = 3 * _1351;
                float _1383 = _540.dens[_1380];
                float _1387 = _540.dens[_1380 + 1];
                float _1398 = _540.dens[_1380 + 2];
                float _1407 = _540.dens[_1380 + 3];
                float _1416 = _540.dens[_1380 + 4];
                float _1423 = _540.dens[_1380 + 5];
                float _1434 = _540.dens[_1380 + 6];
                float _1445 = 1.0 / (1.0 + exp(-((((((_1383 + (_1387 * ((log(_1725.x + 0.001000000047497451305389404296875) * 0.14285714924335479736328125) + 1.0))) + ((_1398 * 4.0) * _1725.y)) + ((_1407 * 4.0) * _1725.z)) + (_1416 * _1378)) + (((_1423 * 2.0) * _1725.w) / _1724)) + (_1434 * ((_1725.x < 0.004999999888241291046142578125) ? _1378 : 0.0)))));
                _540.dens[_1351 + _1358] = (_1445 < 0.1500000059604644775390625) ? 0.0 : _1445;
                int _1455 = _1380 + 7;
                _540.dens[(2 * _1351) + _1358] = fast::clamp((_1445 - _540.dens[_1455]) / fast::max(1.0 - _540.dens[_1455], 0.001000000047497451305389404296875), 0.0, 1.0);
                break;
            } while(false);
        }
        if (!_683)
        {
            break;
        }
        float _1747;
        float _1750;
        if (pc.c.x != 0)
        {
            float _723 = float(2 * _667);
            float _727 = float(2 * _671);
            float _1744;
            float _1746;
            _1746 = 0.0;
            _1744 = 0.0;
            float _1759;
            float _1763;
            for (int _1743 = 0; _1743 < 2; _1746 = _1763, _1744 = _1759, _1743++)
            {
                _1763 = _1746;
                _1759 = _1744;
                float _1809;
                float _1814;
                for (int _1755 = 0; _1755 < 2; _1763 = _1814, _1759 = _1809, _1755++)
                {
                    float _749 = (_723 - 0.5) + float(_1755);
                    float _755 = (_727 - 0.5) + float(_1743);
                    if (pc.c.x == 2)
                    {
                        float _1811;
                        if (both)
                        {
                            _1811 = _1759 + dot(realA.sample(realASmplr, ((float2(_749, _755) + float2(0.5)) / float2(int2(realA.get_width(), realA.get_height()))), level(0.0)).xyz, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875));
                        }
                        else
                        {
                            _1811 = _1759;
                        }
                        _1814 = _1763 + dot(realB.sample(realBSmplr, ((float2(_749, _755) + float2(0.5)) / float2(int2(realB.get_width(), realB.get_height()))), level(0.0)).xyz, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875));
                        _1809 = _1811;
                    }
                    else
                    {
                        float _1813;
                        if (both)
                        {
                            _1813 = _1759 + texA.sample(texASmplr, ((float2(_749, _755) + float2(0.5)) / float2(int2(texA.get_width(), texA.get_height()))), level(0.0)).x;
                        }
                        else
                        {
                            _1813 = _1759;
                        }
                        _1814 = _1763 + texB.sample(texBSmplr, ((float2(_749, _755) + float2(0.5)) / float2(int2(texB.get_width(), texB.get_height()))), level(0.0)).x;
                        _1809 = _1813;
                    }
                }
            }
            float _1748;
            if (both)
            {
                _1748 = _1744 * 0.25;
            }
            else
            {
                _1748 = _1744;
            }
            _1750 = _1746 * 0.25;
            _1747 = _1748;
        }
        else
        {
            float _1737;
            float _1742;
            _1742 = 0.0;
            _1737 = 0.0;
            float _1736;
            float _1741;
            for (int _1733 = -2; _1733 <= 2; _1733++, _1742 = _1741, _1737 = _1736)
            {
                _1741 = _1742;
                _1736 = _1737;
                float _904;
                float _1801;
                for (int _1734 = -2; _1734 <= 2; _1741 = _904, _1736 = _1801, _1734++)
                {
                    float _854 = _842[_1734 + 2] * _842[_1733 + 2];
                    if (both)
                    {
                        _1801 = _1736 + (_854 * _47.pyr[(pc.b.z + (clamp((2 * _671) + _1733, 0, pc.b.y - 1) * pc.b.x)) + clamp((2 * _667) + _1734, 0, pc.b.x - 1)]);
                    }
                    else
                    {
                        _1801 = _1736;
                    }
                    _904 = _1741 + (_854 * _47.pyr[(pc.b.w + (clamp((2 * _671) + _1733, 0, pc.b.y - 1) * pc.b.x)) + clamp((2 * _667) + _1734, 0, pc.b.x - 1)]);
                }
            }
            _1750 = _1742;
            _1747 = _1737;
        }
        if (_910)
        {
            if (both)
            {
                _47.pyr[(pc.a.z + (_671 * pc.a.x)) + _667] = _1747;
            }
            _47.pyr[(pc.a.w + (_671 * pc.a.x)) + _667] = _1750;
        }
        if (both)
        {
            outA.write(float4(_1747), uint2(int2(_667, _671)));
        }
        outB.write(float4(_1750), uint2(int2(_667, _671)));
        break;
    } while(false);
}

// ---- Stage 1: zfg_cam_r ----
namespace zfg_ns_1 {
template<typename T, uint Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    
    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }
    
    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }
    
    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }
    
    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

// Implementation of signed integer mod accurate to SPIR-V specification
template<typename Tx, typename Ty>
inline Tx spvSMod(Tx x, Ty y)
{
    Tx remainder = x - y * (x / y);
    return select(Tx(remainder + y), remainder, remainder == 0 || (x >= 0) == (y >= 0));
}

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

struct CleanBuf
{
    uint4 c_args;
    uint c_count;
    uint c_pad[3];
    uint c_corr[6];
    int c_cut;
    uint c_pad2;
    uint c_words[1];
};
}
kernel void zfg_cam_r(constant zfg_ns_1::Push& pc [[buffer(0)]], device zfg_ns_1::CleanBuf& _307 [[buffer(1)]], texture2d<float> texA [[texture(0)]], texture2d<float> texB [[texture(1)]], sampler texASmplr [[sampler(0)]], sampler texBSmplr [[sampler(1)]], uint3 gl_WorkGroupID [[threadgroup_position_in_grid]], uint gl_LocalInvocationIndex [[thread_index_in_threadgroup]])
{
    using namespace zfg_ns_1;

    threadgroup spvUnsafeArray<float2, 64> cam_sum;
    do
    {
        int _17 = int(gl_WorkGroupID.x);
        int _23 = spvSMod(_17, 25) - 12;
        int _27 = (_17 / 25) - 12;
        int _65 = pc.a.x * pc.a.y;
        if (((2 * (pc.a.x - abs(_23))) * (pc.a.y - abs(_27))) < _65)
        {
            break;
        }
        int _75 = (pc.a.x + 1) / 2;
        int _79 = (pc.a.y + 1) / 2;
        int _82 = int(gl_LocalInvocationIndex);
        float2 _392;
        _392 = float2(0.0);
        float2 _230;
        for (int _391 = _82; _391 < (_75 * _79); _392 = _230, _391 += 64)
        {
            int2 _104 = int2(2) * int2(spvSMod(_391, _75), _391 / _75);
            int2 _110 = _104 + int2(_23, _27);
            float2 _127 = float2(float(pc.a.x), float(pc.a.y));
            int2 _147 = min(_104, _110);
            int2 _151 = max(_104, _110);
            int _155 = _147.x;
            bool _156 = _155 >= 0;
            bool _163;
            if (_156)
            {
                _163 = _151.x < pc.a.x;
            }
            else
            {
                _163 = _156;
            }
            bool _168 = (_155 + 1) >= 0;
            bool _176;
            if (_168)
            {
                _176 = (_151.x + 1) < pc.a.x;
            }
            else
            {
                _176 = _168;
            }
            int _179 = _147.y;
            bool _180 = _179 >= 0;
            bool _187;
            if (_180)
            {
                _187 = _151.y < pc.a.y;
            }
            else
            {
                _187 = _180;
            }
            bool _192 = (_179 + 1) >= 0;
            bool _200;
            if (_192)
            {
                _200 = (_151.y + 1) < pc.a.y;
            }
            else
            {
                _200 = _192;
            }
            float4 _218 = float4(float(_163 && _200), float(_176 && _200), float(_176 && _187), float(_163 && _187));
            _230 = _392 + float2(dot(_218, abs(texA.gather(texASmplr, ((float2(_104) + float2(1.0)) / _127), int2(0), component::x) - texB.gather(texBSmplr, ((float2(_110) + float2(1.0)) / _127), int2(0), component::x))), dot(_218, float4(1.0)));
        }
        cam_sum[gl_LocalInvocationIndex] = _392;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint _393 = 32u; _393 != 0u; _393 = _393 >> 1u)
        {
            if (gl_LocalInvocationIndex < _393)
            {
                cam_sum[gl_LocalInvocationIndex] += cam_sum[gl_LocalInvocationIndex + _393];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (gl_LocalInvocationIndex != 0u)
        {
            break;
        }
        if ((((threadgroup float*)&cam_sum[0])[1u] * 2.0) < float(_65))
        {
            break;
        }
        uint _317 = atomic_fetch_max_explicit((device atomic_uint*)&_307.c_pad[0], ~((min(uint((((threadgroup float*)&cam_sum[0])[0u] / ((threadgroup float*)&cam_sum[0])[1u]) * 256.0), 4194303u) << uint(10)) | gl_WorkGroupID.x), memory_order_relaxed);
        break;
    } while(false);
}

// ---- Stage 2: zfg_patch_r ----
namespace zfg_ns_2 {
// Implementation of signed integer mod accurate to SPIR-V specification
template<typename Tx, typename Ty>
inline Tx spvSMod(Tx x, Ty y)
{
    Tx remainder = x - y * (x / y);
    return select(Tx(remainder + y), remainder, remainder == 0 || (x >= 0) == (y >= 0));
}

template<typename T>
inline T spvSubgroupShuffleXor(T value, ushort mask)
{
    return simd_shuffle_xor(value, mask);
}

template<>
inline bool spvSubgroupShuffleXor(bool value, ushort mask)
{
    return !!simd_shuffle_xor((ushort)value, mask);
}

template<uint N>
inline vec<bool, N> spvSubgroupShuffleXor(vec<bool, N> value, ushort mask)
{
    return (vec<bool, N>)simd_shuffle_xor((vec<ushort, N>)value, mask);
}

struct FlowBuf
{
    float2 flow[1];
};

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};


struct PatchBuf
{
    float2 pflow[1];
};

constant bool kOnB = (DF_DIR != 0);
constant bool _789 = (DF_DIR == 0);
constant float _791 = _789 ? (-1.0) : 1.0;
constant bool kOther = (DF_DIR == 0);

struct CleanBuf
{
    uint4 c_args;
    uint c_count;
    uint c_pad[3];
    uint c_corr[6];
    int c_cut;
    uint c_pad2;
    uint c_words[1];
};

constant bool _2322 = (DF_DIR == 0);
constant float _2323 = _2322 ? 1.0 : (-1.0);
constant float2 _5788 = {};
}
kernel void zfg_patch_r(device zfg_ns_2::FlowBuf& _172 [[buffer(0)]], constant zfg_ns_2::Push& pc [[buffer(1)]], device zfg_ns_2::PatchBuf& _233 [[buffer(2)]], device zfg_ns_2::CleanBuf& _2289 [[buffer(3)]], texture2d<float> texB [[texture(0)]], texture2d<float> texA [[texture(1)]], texture2d<float> flowT1 [[texture(2)]], sampler texBSmplr [[sampler(0)]], sampler texASmplr [[sampler(1)]], sampler flowT1Smplr [[sampler(2)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]], uint3 gl_WorkGroupID [[threadgroup_position_in_grid]], uint3 gl_LocalInvocationID [[thread_position_in_threadgroup]])
{
    using namespace zfg_ns_2;

    do
    {
        int _268 = pc.b.x * pc.b.y;
        uint _275 = gl_SubgroupInvocationID & 7u;
        int _291 = (int(gl_WorkGroupID.x) * 8) + int(gl_LocalInvocationID.x >> uint(3));
        bool _297 = _291 < _268;
        int _301 = _297 ? _291 : 0;
        int _311 = int((float(_301) + 0.5) * (1.0 / float(pc.b.x)));
        int _324 = min((4 * (_301 - (_311 * pc.b.x))), (pc.a.x - 8));
        int _330 = min((4 * _311), (pc.a.y - 8));
        float _333 = float(pc.a.x);
        float2 _336 = float2(_333, float(pc.a.y));
        float2 _338 = float2(1.0) / _336;
        float2 _356 = float2(float(_324 + (4 * int(gl_SubgroupInvocationID & 1u))), float(_330 + (2 * int(_275 >> uint(1))))) * _338;
        float2 _361 = _356 + (_338 * 0.5);
        float4 _5733;
        float4 _5734;
        float4 _5735;
        float4 _5736;
        float4 _5737;
        float4 _5738;
        if (kOnB)
        {
            _5738 = texB.gather(texBSmplr, (_356 + (float2(4.0, 2.0) / _336)), int2(0), component::x);
            _5737 = texB.gather(texBSmplr, (_356 + (float2(2.0) / _336)), int2(0), component::x);
            _5736 = texB.gather(texBSmplr, (_356 + (float2(0.0, 2.0) / _336)), int2(0), component::x);
            _5735 = texB.gather(texBSmplr, (_356 + (float2(4.0, 0.0) / _336)), int2(0), component::x);
            _5734 = texB.gather(texBSmplr, (_356 + (float2(2.0, 0.0) / _336)), int2(0), component::x);
            _5733 = texB.gather(texBSmplr, _356, int2(0), component::x);
        }
        else
        {
            _5738 = texA.gather(texASmplr, (_356 + (float2(4.0, 2.0) / _336)), int2(0), component::x);
            _5737 = texA.gather(texASmplr, (_356 + (float2(2.0) / _336)), int2(0), component::x);
            _5736 = texA.gather(texASmplr, (_356 + (float2(0.0, 2.0) / _336)), int2(0), component::x);
            _5735 = texA.gather(texASmplr, (_356 + (float2(4.0, 0.0) / _336)), int2(0), component::x);
            _5734 = texA.gather(texASmplr, (_356 + (float2(2.0, 0.0) / _336)), int2(0), component::x);
            _5733 = texA.gather(texASmplr, _356, int2(0), component::x);
        }
        float4 _458 = float4(_5733.y, _5734.xy, _5735.x);
        float4 _468 = float4(_5736.z, _5737.wz, _5738.w);
        float4 _489 = (float4(_5734.xy, _5735.xy) - float4(_5733.xy, _5734.xy)) * 0.5;
        float4 _510 = (float4(_5737.wz, _5738.wz) - float4(_5736.wz, _5737.wz)) * 0.5;
        float4 _523 = (_468 - float4(_5733.z, _5734.wz, _5735.w)) * 0.5;
        float4 _536 = (float4(_5736.y, _5737.xy, _5738.x) - _458) * 0.5;
        float2 _584 = float2(((((((_489.x + _489.y) + _489.z) + _489.w) + _510.x) + _510.y) + _510.z) + _510.w, ((((((_523.x + _523.y) + _523.z) + _523.w) + _536.x) + _536.y) + _536.z) + _536.w);
        float2 _4393 = _584 + spvSubgroupShuffleXor(_584, 1u);
        float2 _4395 = spvSubgroupShuffleXor(_4393, 2u);
        float2 _4397 = _4393 + _4395;
        float2 _4399 = spvSubgroupShuffleXor(_4397, 4u);
        float2 _588 = (_4397 + _4399) * 0.015625;
        float4 _592 = float4(_588.x);
        float4 _593 = _489 - _592;
        float4 _598 = _510 - _592;
        float4 _602 = float4(_588.y);
        float4 _603 = _523 - _602;
        float4 _608 = _536 - _602;
        float3 _631 = float3(dot(_593, _593) + dot(_598, _598), dot(_593, _603) + dot(_598, _608), dot(_603, _603) + dot(_608, _608));
        float3 _4408 = _631 + spvSubgroupShuffleXor(_631, 1u);
        float3 _4412 = _4408 + spvSubgroupShuffleXor(_4408, 2u);
        float3 _4414 = spvSubgroupShuffleXor(_4412, 4u);
        float3 _4416 = _4412 + _4414;
        float _636 = _4416.x;
        float _638 = _4416.z;
        float _641 = _4416.y;
        float _645 = (_636 * _638) - (_641 * _641);
        float2 _651 = float2(float(_324), float(_330));
        float2 _654 = _651 + float2(3.5);
        bool _667 = pc.p.y != 0.0;
        float _5848;
        float2 _6030;
        bool _6427;
        if (_667)
        {
            float2 _675 = (_651 + float2(4.0)) * _338;
            float2 _679 = _338 * 8.0;
            float2 _685 = flowT1.sample(flowT1Smplr, _675, level(0.0)).xy;
            float _689 = _675.x;
            float _691 = _679.x;
            float _694 = _675.y;
            float2 _697 = flowT1.sample(flowT1Smplr, float2(_689 + _691, _694), level(0.0)).xy;
            float2 _709 = flowT1.sample(flowT1Smplr, float2(_689 - _691, _694), level(0.0)).xy;
            float _717 = _679.y;
            float2 _721 = flowT1.sample(flowT1Smplr, float2(_689, _694 + _717), level(0.0)).xy;
            float2 _733 = flowT1.sample(flowT1Smplr, float2(_689, _694 - _717), level(0.0)).xy;
            float _737 = dot(_685, _685);
            float _741 = dot(_697, _697);
            float _745 = dot(_709, _709);
            float _749 = dot(_721, _721);
            float _753 = dot(_733, _733);
            bool _763 = fast::max(fast::max(_741, _745), fast::max(_749, _753)) > 256.0;
            bool _785;
            if (_763)
            {
                _785 = fast::min(_737, fast::min(fast::min(_741, _745), fast::min(_749, _753))) < 16.0;
            }
            else
            {
                _785 = _763;
            }
            _6427 = _785;
            _6030 = _685 * (pc.p.z * _791);
            _5848 = ((_737 < 16.0) && _763) ? 0.4000000059604644775390625 : 1.0;
        }
        else
        {
            _6427 = false;
            _6030 = float2(0.0);
            _5848 = 1.0;
        }
        int _797 = (pc.a.x + 1) / 2;
        int _801 = (pc.a.y + 1) / 2;
        int _809 = pc.b.z + ((DF_DIR * _797) * _801);
        bool _813 = pc.b.z >= 0;
        float2 _5739;
        if (_813)
        {
            float2 _4427 = fast::clamp(_654 * 0.5, float2(0.0), float2(float(_797), float(_801)) - float2(1.00100004673004150390625));
            int2 _4429 = int2(_4427);
            float2 _4433 = _4427 - float2(_4429);
            int _4442 = (_809 + (_4429.y * _797)) + _4429.x;
            float2 _4452 = float2(_4433.x);
            int _4456 = _4442 + _797;
            _5739 = mix(mix(_172.flow[_4442], _172.flow[_4442 + 1], _4452), mix(_172.flow[_4456], _172.flow[_4456 + 1], _4452), float2(_4433.y)) * 2.0;
        }
        else
        {
            _5739 = float2(0.0);
        }
        float2 _5743;
        float2 _5784;
        float2 _5800;
        float2 _5815;
        float2 _5830;
        if (_813)
        {
            float2 _848 = float2(float(_797), float(_801)) - float2(1.00100004673004150390625);
            float _850 = _654.x;
            float _854 = _654.y;
            float2 _4485 = fast::clamp(float2(_850 + 12.0, _854) * 0.5, float2(0.0), _848);
            int2 _4487 = int2(_4485);
            float2 _4491 = _4485 - float2(_4487);
            int _4500 = (_809 + (_4487.y * _797)) + _4487.x;
            float2 _4510 = float2(_4491.x);
            int _4514 = _4500 + _797;
            float2 _4533 = mix(mix(_172.flow[_4500], _172.flow[_4500 + 1], _4510), mix(_172.flow[_4514], _172.flow[_4514 + 1], _4510), float2(_4491.y)) * 2.0;
            float2 _4543 = fast::clamp(float2(_850 - 12.0, _854) * 0.5, float2(0.0), _848);
            int2 _4545 = int2(_4543);
            float2 _4549 = _4543 - float2(_4545);
            int _4558 = (_809 + (_4545.y * _797)) + _4545.x;
            float2 _4568 = float2(_4549.x);
            int _4572 = _4558 + _797;
            float2 _4591 = mix(mix(_172.flow[_4558], _172.flow[_4558 + 1], _4568), mix(_172.flow[_4572], _172.flow[_4572 + 1], _4568), float2(_4549.y)) * 2.0;
            float2 _4601 = fast::clamp(float2(_850, _854 + 12.0) * 0.5, float2(0.0), _848);
            int2 _4603 = int2(_4601);
            float2 _4607 = _4601 - float2(_4603);
            int _4616 = (_809 + (_4603.y * _797)) + _4603.x;
            float2 _4626 = float2(_4607.x);
            int _4630 = _4616 + _797;
            float2 _4649 = mix(mix(_172.flow[_4616], _172.flow[_4616 + 1], _4626), mix(_172.flow[_4630], _172.flow[_4630 + 1], _4626), float2(_4607.y)) * 2.0;
            float2 _4659 = fast::clamp(float2(_850, _854 - 12.0) * 0.5, float2(0.0), _848);
            int2 _4661 = int2(_4659);
            float2 _4665 = _4659 - float2(_4661);
            int _4674 = (_809 + (_4661.y * _797)) + _4661.x;
            float2 _4684 = float2(_4665.x);
            int _4688 = _4674 + _797;
            float2 _4707 = mix(mix(_172.flow[_4674], _172.flow[_4674 + 1], _4684), mix(_172.flow[_4688], _172.flow[_4688 + 1], _4684), float2(_4665.y)) * 2.0;
            float2 _935 = (_4533 - _4591) * 0.0416666679084300994873046875;
            float2 _940 = (_4649 - _4707) * 0.0416666679084300994873046875;
            float2 _946 = _5739 * 2.0;
            float2 _948 = abs((_4533 + _4591) - _946);
            float2 _956 = abs((_4649 + _4707) - _946);
            float _971 = _935.x;
            float _974 = _935.y;
            float _978 = _940.x;
            float _981 = _940.y;
            float _984 = fast::max(fast::max(abs(_971), abs(_974)), fast::max(abs(_978), abs(_981)));
            float2 _5748;
            if ((fast::max(fast::max(_948.x, _948.y), fast::max(_956.x, _956.y)) < (4.0 + (24.0 * _984))) && (_984 < 0.300000011920928955078125))
            {
                _5748 = float2(_971 + _981, _974 - _978) * 0.5;
            }
            else
            {
                _5748 = float2(0.0);
            }
            _5830 = _4707;
            _5815 = _4649;
            _5800 = _4591;
            _5784 = _4533;
            _5743 = _5748;
        }
        else
        {
            _5830 = _5788;
            _5815 = _5788;
            _5800 = _5788;
            _5784 = _5788;
            _5743 = float2(0.0);
        }
        float2 _1016 = float2(-4.0) + ((_361 / _338) - _651);
        float _1020 = 1.0 + _5743.x;
        float2 _1025 = float2(_1020, _5743.y) * _338;
        float2 _1035 = float2(-_5743.y, _1020) * _338;
        float _1041 = _1016.x;
        float _1046 = _1016.y;
        float2 _1063 = _361 + (float2((_5743.x * _1041) - (_5743.y * _1046), (_5743.y * _1041) + (_5743.x * _1046)) * _338);
        float _5751;
        if (kOther)
        {
            _5751 = texB.sample(texBSmplr, (_1063 + (_5739 * _338)), level(0.0)).x;
        }
        else
        {
            _5751 = texA.sample(texASmplr, (_1063 + (_5739 * _338)), level(0.0)).x;
        }
        float _5755;
        if (kOther)
        {
            _5755 = texB.sample(texBSmplr, ((_1063 + (_5739 * _338)) + (_1025 * 2.0)), level(0.0)).x;
        }
        else
        {
            _5755 = texA.sample(texASmplr, ((_1063 + (_5739 * _338)) + (_1025 * 2.0)), level(0.0)).x;
        }
        float2 _1116 = _458.xz;
        float2 _1117 = float2(_5751, _5755) - _1116;
        float _5760;
        if (kOther)
        {
            _5760 = texB.sample(texBSmplr, ((_1063 + (_5739 * _338)) + _1035), level(0.0)).x;
        }
        else
        {
            _5760 = texA.sample(texASmplr, ((_1063 + (_5739 * _338)) + _1035), level(0.0)).x;
        }
        float _5766;
        if (kOther)
        {
            _5766 = texB.sample(texBSmplr, (((_1063 + (_5739 * _338)) + _1035) + (_1025 * 2.0)), level(0.0)).x;
        }
        else
        {
            _5766 = texA.sample(texASmplr, (((_1063 + (_5739 * _338)) + _1035) + (_1025 * 2.0)), level(0.0)).x;
        }
        float2 _1176 = _468.xz;
        float2 _1177 = float2(_5760, _5766) - _1176;
        float _1178 = _1117.x;
        float _1180 = _1177.x;
        float4 _1182 = float4(_1178, _1117.y, _1180, _1177.y);
        float _5767;
        if (kOther)
        {
            _5767 = texB.sample(texBSmplr, _361, level(0.0)).x;
        }
        else
        {
            _5767 = texA.sample(texASmplr, _361, level(0.0)).x;
        }
        float _5768;
        if (kOther)
        {
            _5768 = texB.sample(texBSmplr, (_361 + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
        }
        else
        {
            _5768 = texA.sample(texASmplr, (_361 + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
        }
        float2 _1228 = float2(_5767, _5768) - _1116;
        float _5769;
        if (kOther)
        {
            _5769 = texB.sample(texBSmplr, (_361 + float2(0.0, _338.y)), level(0.0)).x;
        }
        else
        {
            _5769 = texA.sample(texASmplr, (_361 + float2(0.0, _338.y)), level(0.0)).x;
        }
        float _5770;
        if (kOther)
        {
            _5770 = texB.sample(texBSmplr, (_361 + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
        }
        else
        {
            _5770 = texA.sample(texASmplr, (_361 + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
        }
        float2 _1290 = float2(_5769, _5770) - _1176;
        float _1291 = _1228.x;
        float _1293 = _1290.x;
        float4 _1295 = float4(_1291, _1228.y, _1293, _1290.y);
        float4 _4724 = float4(((_1178 + _1117.y) + _1180) + _1177.y, dot(_1182, _1182), ((_1291 + _1228.y) + _1293) + _1290.y, dot(_1295, _1295));
        float4 _4764 = spvSubgroupShuffleXor(_4724, 1u);
        float4 _4766 = _4724 + _4764;
        float4 _4768 = spvSubgroupShuffleXor(_4766, 2u);
        float4 _4770 = _4766 + _4768;
        float4 _4772 = spvSubgroupShuffleXor(_4770, 4u);
        float4 _4774 = _4770 + _4772;
        float2 _4729 = _4774.xz;
        float2 _4734 = _4774.yw - ((_4729 * _4729) * 0.03125);
        float _1303 = _4734.x * pc.p.w;
        float _1305 = _4734.y;
        float _1307 = fast::max(_1305, 0.0) * 0.03125;
        bool _1312 = _813 && (_1307 < 0.00999999977648258209228515625);
        bool _1336;
        if (_1312)
        {
            _1336 = fast::max(dot(_5739, _5739), fast::max(fast::max(dot(_5784, _5784), dot(_5800, _5800)), fast::max(dot(_5815, _5815), dot(_5830, _5830)))) < 0.00039999998989515006542205810546875;
        }
        else
        {
            _1336 = _1312;
        }
        if (simd_all(_1336 || (!_297)))
        {
            if (_297 && (_275 == 0u))
            {
                int _4787 = (DF_DIR * _268) + _301;
                _233.pflow[_4787] = float2(0.0);
                _233.pflow[(2 * _268) + _4787] = float2(sqrt(fast::max(_1307, 0.0)), as_type<float>(as_type<uint>(half2(float2(1.0)))));
            }
            break;
        }
        float _5977;
        float2 _6137;
        float2 _6189;
        if (pc.p.x != 0.0)
        {
            float _1367 = _5848 * _1305;
            bool _1370 = _1367 < _1303;
            bool2 _6840 = bool2(_1370);
            _6189 = select(_5739, float2(0.0), _6840);
            _6137 = select(_5743, float2(0.0), _6840);
            _5977 = _1370 ? _1367 : _1303;
        }
        else
        {
            _6189 = _5739;
            _6137 = _5743;
            _5977 = _1303;
        }
        float _6120;
        float2 _6136;
        float2 _6188;
        if (_813)
        {
            float2 _1384 = float2(float(_797), float(_801)) - float2(1.00100004673004150390625);
            float _1386 = _654.x;
            float _1389 = _654.y;
            float2 _4814 = fast::clamp(float2(_1386 + 24.0, _1389) * 0.5, float2(0.0), _1384);
            int2 _4816 = int2(_4814);
            float2 _4820 = _4814 - float2(_4816);
            int _4829 = (_809 + (_4816.y * _797)) + _4816.x;
            float2 _4839 = float2(_4820.x);
            int _4843 = _4829 + _797;
            float2 _4872 = fast::clamp(float2(_1386 - 24.0, _1389) * 0.5, float2(0.0), _1384);
            int2 _4874 = int2(_4872);
            float2 _4878 = _4872 - float2(_4874);
            int _4887 = (_809 + (_4874.y * _797)) + _4874.x;
            float2 _4897 = float2(_4878.x);
            int _4901 = _4887 + _797;
            float2 _4930 = fast::clamp(float2(_1386, _1389 + 24.0) * 0.5, float2(0.0), _1384);
            int2 _4932 = int2(_4930);
            float2 _4936 = _4930 - float2(_4932);
            int _4945 = (_809 + (_4932.y * _797)) + _4932.x;
            float2 _4955 = float2(_4936.x);
            int _4959 = _4945 + _797;
            float2 _1452 = ((mix(mix(_172.flow[_4945], _172.flow[_4945 + 1], _4955), mix(_172.flow[_4959], _172.flow[_4959 + 1], _4955), float2(_4936.y)) * 2.0) - _5815) * 0.083333335816860198974609375;
            float2 _4988 = fast::clamp(float2(_1386, _1389 - 24.0) * 0.5, float2(0.0), _1384);
            int2 _4990 = int2(_4988);
            float2 _4994 = _4988 - float2(_4990);
            int _5003 = (_809 + (_4990.y * _797)) + _4990.x;
            float2 _5013 = float2(_4994.x);
            int _5017 = _5003 + _797;
            float2 _1477 = (_5830 - (mix(mix(_172.flow[_5003], _172.flow[_5003 + 1], _5013), mix(_172.flow[_5017], _172.flow[_5017 + 1], _5013), float2(_4994.y)) * 2.0)) * 0.083333335816860198974609375;
            float2 _1483 = fast::clamp(((mix(mix(_172.flow[_4829], _172.flow[_4829 + 1], _4839), mix(_172.flow[_4843], _172.flow[_4843 + 1], _4839), float2(_4820.y)) * 2.0) - _5784) * 0.083333335816860198974609375, float2(-0.300000011920928955078125), float2(0.300000011920928955078125));
            float2 _1486 = fast::clamp((_5800 - (mix(mix(_172.flow[_4887], _172.flow[_4887 + 1], _4897), mix(_172.flow[_4901], _172.flow[_4901 + 1], _4897), float2(_4878.y)) * 2.0)) * 0.083333335816860198974609375, float2(-0.300000011920928955078125), float2(0.300000011920928955078125));
            float2 _1494 = fast::clamp(float2(_1452.y, -_1452.x), float2(-0.300000011920928955078125), float2(0.300000011920928955078125));
            float2 _1502 = fast::clamp(float2(_1477.y, -_1477.x), float2(-0.300000011920928955078125), float2(0.300000011920928955078125));
            float2 _1506 = _5784 - (_1483 * 12.0);
            float2 _1510 = _5800 + (_1486 * 12.0);
            float _1512 = _1494.y;
            float _1513 = -_1512;
            float _1515 = _1494.x;
            float2 _1519 = _5815 - (float2(_1513, _1515) * 12.0);
            float _1521 = _1502.y;
            float _1522 = -_1521;
            float _1524 = _1502.x;
            float2 _1528 = _5830 + (float2(_1522, _1524) * 12.0);
            float _1538 = _1483.x;
            float _1539 = 1.0 + _1538;
            float _1541 = _1483.y;
            float2 _1544 = float2(_1539, _1541) * _338;
            float2 _1553 = float2(-_1541, _1539) * _338;
            float2 _1580 = _361 + (float2((_1538 * _1041) - (_1541 * _1046), (_1541 * _1041) + (_1538 * _1046)) * _338);
            float _5865;
            if (kOther)
            {
                _5865 = texB.sample(texBSmplr, (_1580 + (_1506 * _338)), level(0.0)).x;
            }
            else
            {
                _5865 = texA.sample(texASmplr, (_1580 + (_1506 * _338)), level(0.0)).x;
            }
            float _5869;
            if (kOther)
            {
                _5869 = texB.sample(texBSmplr, ((_1580 + (_1506 * _338)) + (_1544 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5869 = texA.sample(texASmplr, ((_1580 + (_1506 * _338)) + (_1544 * 2.0)), level(0.0)).x;
            }
            float2 _1633 = float2(_5865, _5869) - _1116;
            float _5874;
            if (kOther)
            {
                _5874 = texB.sample(texBSmplr, ((_1580 + (_1506 * _338)) + _1553), level(0.0)).x;
            }
            else
            {
                _5874 = texA.sample(texASmplr, ((_1580 + (_1506 * _338)) + _1553), level(0.0)).x;
            }
            float _5880;
            if (kOther)
            {
                _5880 = texB.sample(texBSmplr, (((_1580 + (_1506 * _338)) + _1553) + (_1544 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5880 = texA.sample(texASmplr, (((_1580 + (_1506 * _338)) + _1553) + (_1544 * 2.0)), level(0.0)).x;
            }
            float2 _1693 = float2(_5874, _5880) - _1176;
            float _1694 = _1633.x;
            float _1696 = _1693.x;
            float4 _1698 = float4(_1694, _1633.y, _1696, _1693.y);
            float _1708 = _1486.x;
            float _1709 = 1.0 + _1708;
            float _1711 = _1486.y;
            float2 _1714 = float2(_1709, _1711) * _338;
            float2 _1723 = float2(-_1711, _1709) * _338;
            float2 _1750 = _361 + (float2((_1708 * _1041) - (_1711 * _1046), (_1711 * _1041) + (_1708 * _1046)) * _338);
            float _5885;
            if (kOther)
            {
                _5885 = texB.sample(texBSmplr, (_1750 + (_1510 * _338)), level(0.0)).x;
            }
            else
            {
                _5885 = texA.sample(texASmplr, (_1750 + (_1510 * _338)), level(0.0)).x;
            }
            float _5889;
            if (kOther)
            {
                _5889 = texB.sample(texBSmplr, ((_1750 + (_1510 * _338)) + (_1714 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5889 = texA.sample(texASmplr, ((_1750 + (_1510 * _338)) + (_1714 * 2.0)), level(0.0)).x;
            }
            float2 _1803 = float2(_5885, _5889) - _1116;
            float _5894;
            if (kOther)
            {
                _5894 = texB.sample(texBSmplr, ((_1750 + (_1510 * _338)) + _1723), level(0.0)).x;
            }
            else
            {
                _5894 = texA.sample(texASmplr, ((_1750 + (_1510 * _338)) + _1723), level(0.0)).x;
            }
            float _5900;
            if (kOther)
            {
                _5900 = texB.sample(texBSmplr, (((_1750 + (_1510 * _338)) + _1723) + (_1714 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5900 = texA.sample(texASmplr, (((_1750 + (_1510 * _338)) + _1723) + (_1714 * 2.0)), level(0.0)).x;
            }
            float2 _1863 = float2(_5894, _5900) - _1176;
            float _1864 = _1803.x;
            float _1866 = _1863.x;
            float4 _1868 = float4(_1864, _1803.y, _1866, _1863.y);
            float4 _5053 = float4(((_1694 + _1633.y) + _1696) + _1693.y, dot(_1698, _1698), ((_1864 + _1803.y) + _1866) + _1863.y, dot(_1868, _1868));
            float4 _5093 = spvSubgroupShuffleXor(_5053, 1u);
            float4 _5095 = _5053 + _5093;
            float4 _5097 = spvSubgroupShuffleXor(_5095, 2u);
            float4 _5099 = _5095 + _5097;
            float4 _5101 = spvSubgroupShuffleXor(_5099, 4u);
            float4 _5103 = _5099 + _5101;
            float2 _5058 = _5103.xz;
            float2 _5063 = _5103.yw - ((_5058 * _5058) * 0.03125);
            float _1885 = 1.0 + _1515;
            float2 _1890 = float2(_1885, _1512) * _338;
            float2 _1899 = float2(_1513, _1885) * _338;
            float2 _1926 = _361 + (float2((_1515 * _1041) - (_1512 * _1046), (_1512 * _1041) + (_1515 * _1046)) * _338);
            float _5913;
            if (kOther)
            {
                _5913 = texB.sample(texBSmplr, (_1926 + (_1519 * _338)), level(0.0)).x;
            }
            else
            {
                _5913 = texA.sample(texASmplr, (_1926 + (_1519 * _338)), level(0.0)).x;
            }
            float _5917;
            if (kOther)
            {
                _5917 = texB.sample(texBSmplr, ((_1926 + (_1519 * _338)) + (_1890 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5917 = texA.sample(texASmplr, ((_1926 + (_1519 * _338)) + (_1890 * 2.0)), level(0.0)).x;
            }
            float2 _1978 = float2(_5913, _5917) - _1116;
            float _5922;
            if (kOther)
            {
                _5922 = texB.sample(texBSmplr, ((_1926 + (_1519 * _338)) + _1899), level(0.0)).x;
            }
            else
            {
                _5922 = texA.sample(texASmplr, ((_1926 + (_1519 * _338)) + _1899), level(0.0)).x;
            }
            float _5928;
            if (kOther)
            {
                _5928 = texB.sample(texBSmplr, (((_1926 + (_1519 * _338)) + _1899) + (_1890 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5928 = texA.sample(texASmplr, (((_1926 + (_1519 * _338)) + _1899) + (_1890 * 2.0)), level(0.0)).x;
            }
            float2 _2038 = float2(_5922, _5928) - _1176;
            float _2039 = _1978.x;
            float _2041 = _2038.x;
            float4 _2043 = float4(_2039, _1978.y, _2041, _2038.y);
            float _2054 = 1.0 + _1524;
            float2 _2059 = float2(_2054, _1521) * _338;
            float2 _2068 = float2(_1522, _2054) * _338;
            float2 _2095 = _361 + (float2((_1524 * _1041) - (_1521 * _1046), (_1521 * _1041) + (_1524 * _1046)) * _338);
            float _5941;
            if (kOther)
            {
                _5941 = texB.sample(texBSmplr, (_2095 + (_1528 * _338)), level(0.0)).x;
            }
            else
            {
                _5941 = texA.sample(texASmplr, (_2095 + (_1528 * _338)), level(0.0)).x;
            }
            float _5945;
            if (kOther)
            {
                _5945 = texB.sample(texBSmplr, ((_2095 + (_1528 * _338)) + (_2059 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5945 = texA.sample(texASmplr, ((_2095 + (_1528 * _338)) + (_2059 * 2.0)), level(0.0)).x;
            }
            float2 _2147 = float2(_5941, _5945) - _1116;
            float _5950;
            if (kOther)
            {
                _5950 = texB.sample(texBSmplr, ((_2095 + (_1528 * _338)) + _2068), level(0.0)).x;
            }
            else
            {
                _5950 = texA.sample(texASmplr, ((_2095 + (_1528 * _338)) + _2068), level(0.0)).x;
            }
            float _5956;
            if (kOther)
            {
                _5956 = texB.sample(texBSmplr, (((_2095 + (_1528 * _338)) + _2068) + (_2059 * 2.0)), level(0.0)).x;
            }
            else
            {
                _5956 = texA.sample(texASmplr, (((_2095 + (_1528 * _338)) + _2068) + (_2059 * 2.0)), level(0.0)).x;
            }
            float2 _2207 = float2(_5950, _5956) - _1176;
            float _2208 = _2147.x;
            float _2210 = _2207.x;
            float4 _2212 = float4(_2208, _2147.y, _2210, _2207.y);
            float4 _5121 = float4(((_2039 + _1978.y) + _2041) + _2038.y, dot(_2043, _2043), ((_2208 + _2147.y) + _2210) + _2207.y, dot(_2212, _2212));
            float4 _5161 = spvSubgroupShuffleXor(_5121, 1u);
            float4 _5163 = _5121 + _5161;
            float4 _5165 = spvSubgroupShuffleXor(_5163, 2u);
            float4 _5167 = _5163 + _5165;
            float4 _5169 = spvSubgroupShuffleXor(_5167, 4u);
            float4 _5171 = _5167 + _5169;
            float2 _5126 = _5171.xz;
            float2 _5131 = _5171.yw - ((_5126 * _5126) * 0.03125);
            float _2221 = _5063.x;
            bool _2224 = _2221 < _5977;
            bool2 _6845 = bool2(_2224);
            float _6849 = _2224 ? _2221 : _5977;
            float _2232 = _5063.y;
            bool _2235 = _2232 < _6849;
            bool2 _6850 = bool2(_2235);
            float _6854 = _2235 ? _2232 : _6849;
            float _2243 = _5131.x;
            bool _2246 = _2243 < _6854;
            bool2 _6855 = bool2(_2246);
            float _6859 = _2246 ? _2243 : _6854;
            float _2254 = _5131.y;
            bool _2257 = _2254 < _6859;
            bool2 _6860 = bool2(_2257);
            _6188 = select(select(select(select(_6189, _1506, _6845), _1510, _6850), _1519, _6855), _1528, _6860);
            _6136 = select(select(select(select(_6137, _1483, _6845), _1486, _6850), _1494, _6855), _1502, _6860);
            _6120 = _2257 ? _2254 : _6859;
        }
        else
        {
            _6188 = _6189;
            _6136 = _6137;
            _6120 = _5977;
        }
        bool _2272;
        if (!_667)
        {
            _2272 = pc.c.w > 0;
        }
        else
        {
            _2272 = _667;
        }
        float2 _6134;
        float _6183;
        float2 _6186;
        if (_2272)
        {
            bool _2279 = pc.c.w > 0;
            bool _2294;
            if (_2279)
            {
                _2294 = _2289.c_pad[0] != 0u;
            }
            else
            {
                _2294 = _2279;
            }
            float2 _6066;
            if (_2294)
            {
                int _2303 = int((~_2289.c_pad[0]) & 1023u);
                _6066 = (float2(float(spvSMod(_2303, 25) - 12), float((_2303 / 25) - 12)) * (_333 / float(pc.c.w))) * _2323;
            }
            else
            {
                _6066 = _6030;
            }
            float _6055;
            if (kOther)
            {
                _6055 = texB.sample(texBSmplr, (_361 + (_6030 * _338)), level(0.0)).x;
            }
            else
            {
                _6055 = texA.sample(texASmplr, (_361 + (_6030 * _338)), level(0.0)).x;
            }
            float _6057;
            if (kOther)
            {
                _6057 = texB.sample(texBSmplr, ((_361 + (_6030 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
            }
            else
            {
                _6057 = texA.sample(texASmplr, ((_361 + (_6030 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
            }
            float2 _2387 = float2(_6055, _6057) - _1116;
            float _6059;
            if (kOther)
            {
                _6059 = texB.sample(texBSmplr, ((_361 + (_6030 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
            }
            else
            {
                _6059 = texA.sample(texASmplr, ((_361 + (_6030 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
            }
            float _6061;
            if (kOther)
            {
                _6061 = texB.sample(texBSmplr, ((_361 + (_6030 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
            }
            else
            {
                _6061 = texA.sample(texASmplr, ((_361 + (_6030 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
            }
            float2 _2465 = float2(_6059, _6061) - _1176;
            float _2466 = _2387.x;
            float _2468 = _2465.x;
            float4 _2470 = float4(_2466, _2387.y, _2468, _2465.y);
            float _6068;
            if (kOther)
            {
                _6068 = texB.sample(texBSmplr, (_361 + (_6066 * _338)), level(0.0)).x;
            }
            else
            {
                _6068 = texA.sample(texASmplr, (_361 + (_6066 * _338)), level(0.0)).x;
            }
            float _6070;
            if (kOther)
            {
                _6070 = texB.sample(texBSmplr, ((_361 + (_6066 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
            }
            else
            {
                _6070 = texA.sample(texASmplr, ((_361 + (_6066 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
            }
            float2 _2532 = float2(_6068, _6070) - _1116;
            float _6072;
            if (kOther)
            {
                _6072 = texB.sample(texBSmplr, ((_361 + (_6066 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
            }
            else
            {
                _6072 = texA.sample(texASmplr, ((_361 + (_6066 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
            }
            float _6074;
            if (kOther)
            {
                _6074 = texB.sample(texBSmplr, ((_361 + (_6066 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
            }
            else
            {
                _6074 = texA.sample(texASmplr, ((_361 + (_6066 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
            }
            float2 _2610 = float2(_6072, _6074) - _1176;
            float _2611 = _2532.x;
            float _2613 = _2610.x;
            float4 _2615 = float4(_2611, _2532.y, _2613, _2610.y);
            float4 _5189 = float4(((_2466 + _2387.y) + _2468) + _2465.y, dot(_2470, _2470), ((_2611 + _2532.y) + _2613) + _2610.y, dot(_2615, _2615));
            float4 _5229 = spvSubgroupShuffleXor(_5189, 1u);
            float4 _5231 = _5189 + _5229;
            float4 _5233 = spvSubgroupShuffleXor(_5231, 2u);
            float4 _5235 = _5231 + _5233;
            float4 _5237 = spvSubgroupShuffleXor(_5235, 4u);
            float4 _5239 = _5235 + _5237;
            float2 _5194 = _5239.xz;
            float2 _5199 = _5239.yw - ((_5194 * _5194) * 0.03125);
            float _6128;
            float2 _6170;
            float2 _6214;
            if (_667)
            {
                float _2628 = _5848 * _5199.x;
                bool _2631 = _2628 < _6120;
                bool2 _6865 = bool2(_2631);
                _6214 = select(_6188, _6030, _6865);
                _6170 = select(_6136, float2(0.0), _6865);
                _6128 = _2631 ? _2628 : _6120;
            }
            else
            {
                _6214 = _6188;
                _6170 = _6136;
                _6128 = _6120;
            }
            bool _2644;
            if (_2279)
            {
                _2644 = _2289.c_pad[0] != 0u;
            }
            else
            {
                _2644 = _2279;
            }
            float2 _6168;
            float _6184;
            float2 _6212;
            if (_2644)
            {
                float _2649 = _5199.y;
                bool _2652 = _2649 < _6128;
                bool2 _6870 = bool2(_2652);
                _6212 = select(_6214, _6066, _6870);
                _6184 = _2652 ? _2649 : _6128;
                _6168 = select(_6170, float2(0.0), _6870);
            }
            else
            {
                _6212 = _6214;
                _6184 = _6128;
                _6168 = _6170;
            }
            _6186 = _6212;
            _6183 = _6184;
            _6134 = _6168;
        }
        else
        {
            _6186 = _6188;
            _6183 = _6120;
            _6134 = _6136;
        }
        float _2667 = 1.0 + _6134.x;
        float2 _2672 = float2(_2667, _6134.y) * _338;
        float2 _2681 = float2(-_6134.y, _2667) * _338;
        float2 _2708 = _361 + (float2((_6134.x * _1041) - (_6134.y * _1046), (_6134.y * _1041) + (_6134.x * _1046)) * _338);
        float2 _6668;
        float _6683;
        float2 _6699;
        if (_645 > 0.001000000047497451305389404296875)
        {
            float3 _2730 = float3(_638, -_641, _636) / float3(_645);
            float _6227;
            if (kOther)
            {
                _6227 = texB.sample(texBSmplr, (_2708 + (_6186 * _338)), level(0.0)).x;
            }
            else
            {
                _6227 = texA.sample(texASmplr, (_2708 + (_6186 * _338)), level(0.0)).x;
            }
            float _6231;
            if (kOther)
            {
                _6231 = texB.sample(texBSmplr, ((_2708 + (_6186 * _338)) + _2672), level(0.0)).x;
            }
            else
            {
                _6231 = texA.sample(texASmplr, ((_2708 + (_6186 * _338)) + _2672), level(0.0)).x;
            }
            float _6235;
            if (kOther)
            {
                _6235 = texB.sample(texBSmplr, ((_2708 + (_6186 * _338)) + (_2672 * 2.0)), level(0.0)).x;
            }
            else
            {
                _6235 = texA.sample(texASmplr, ((_2708 + (_6186 * _338)) + (_2672 * 2.0)), level(0.0)).x;
            }
            float _6239;
            if (kOther)
            {
                _6239 = texB.sample(texBSmplr, ((_2708 + (_6186 * _338)) + (_2672 * 3.0)), level(0.0)).x;
            }
            else
            {
                _6239 = texA.sample(texASmplr, ((_2708 + (_6186 * _338)) + (_2672 * 3.0)), level(0.0)).x;
            }
            float4 _2835 = float4(_6227, _6231, _6235, _6239) - _458;
            float _6246;
            if (kOther)
            {
                _6246 = texB.sample(texBSmplr, ((_2708 + (_6186 * _338)) + _2681), level(0.0)).x;
            }
            else
            {
                _6246 = texA.sample(texASmplr, ((_2708 + (_6186 * _338)) + _2681), level(0.0)).x;
            }
            float _6252;
            if (kOther)
            {
                _6252 = texB.sample(texBSmplr, (((_2708 + (_6186 * _338)) + _2681) + _2672), level(0.0)).x;
            }
            else
            {
                _6252 = texA.sample(texASmplr, (((_2708 + (_6186 * _338)) + _2681) + _2672), level(0.0)).x;
            }
            float _6257;
            if (kOther)
            {
                _6257 = texB.sample(texBSmplr, (((_2708 + (_6186 * _338)) + _2681) + (_2672 * 2.0)), level(0.0)).x;
            }
            else
            {
                _6257 = texA.sample(texASmplr, (((_2708 + (_6186 * _338)) + _2681) + (_2672 * 2.0)), level(0.0)).x;
            }
            float _6262;
            if (kOther)
            {
                _6262 = texB.sample(texBSmplr, (((_2708 + (_6186 * _338)) + _2681) + (_2672 * 3.0)), level(0.0)).x;
            }
            else
            {
                _6262 = texA.sample(texASmplr, (((_2708 + (_6186 * _338)) + _2681) + (_2672 * 3.0)), level(0.0)).x;
            }
            float4 _2955 = float4(_6246, _6252, _6257, _6262) - _468;
            float4 _3001 = float4(dot(_593, _2835) + dot(_598, _2955), dot(_603, _2835) + dot(_608, _2955), ((((((_2835.x + _2835.y) + _2835.z) + _2835.w) + _2955.x) + _2955.y) + _2955.z) + _2955.w, dot(_2835, _2835) + dot(_2955, _2955));
            float4 _5246 = _3001 + spvSubgroupShuffleXor(_3001, 1u);
            float4 _5248 = spvSubgroupShuffleXor(_5246, 2u);
            float4 _5250 = _5246 + _5248;
            float4 _5252 = spvSubgroupShuffleXor(_5250, 4u);
            float4 _5254 = _5250 + _5252;
            float _3008 = _5254.z;
            float _3013 = _5254.w - ((_3008 * _3008) * 0.015625);
            float2 _6267;
            float2 _6268;
            _6268 = _6186;
            _6267 = _5254.xy;
            float _3024;
            float _3029;
            float _3040;
            float2 _3049;
            float2 _5269;
            float2 _6340;
            int _6279 = 1;
            for (;;)
            {
                _3024 = _2730.x;
                _3029 = _2730.y;
                _3040 = _2730.z;
                float2 _3045 = float2((_3024 * _6267.x) + (_3029 * _6267.y), (_3029 * _6267.x) + (_3040 * _6267.y));
                _3049 = _6268 - _3045;
                if (fast::max(abs(_3049.x - _6186.x), abs(_3049.y - _6186.y)) > 16.0)
                {
                    _6340 = _6186;
                    break;
                }
                bool _3072 = _6279 >= pc.c.y;
                bool _3081;
                if (!_3072)
                {
                    _3081 = dot(_3045, _3045) < 9.9999997473787516355514526367188e-05;
                }
                else
                {
                    _3081 = _3072;
                }
                if (_3081)
                {
                    _6340 = _3049;
                    break;
                }
                float _6284;
                if (kOther)
                {
                    _6284 = texB.sample(texBSmplr, (_2708 + (_3049 * _338)), level(0.0)).x;
                }
                else
                {
                    _6284 = texA.sample(texASmplr, (_2708 + (_3049 * _338)), level(0.0)).x;
                }
                float _6291;
                if (kOther)
                {
                    _6291 = texB.sample(texBSmplr, ((_2708 + (_3049 * _338)) + _2672), level(0.0)).x;
                }
                else
                {
                    _6291 = texA.sample(texASmplr, ((_2708 + (_3049 * _338)) + _2672), level(0.0)).x;
                }
                float _6295;
                if (kOther)
                {
                    _6295 = texB.sample(texBSmplr, ((_2708 + (_3049 * _338)) + (_2672 * 2.0)), level(0.0)).x;
                }
                else
                {
                    _6295 = texA.sample(texASmplr, ((_2708 + (_3049 * _338)) + (_2672 * 2.0)), level(0.0)).x;
                }
                float _6299;
                if (kOther)
                {
                    _6299 = texB.sample(texBSmplr, ((_2708 + (_3049 * _338)) + (_2672 * 3.0)), level(0.0)).x;
                }
                else
                {
                    _6299 = texA.sample(texASmplr, ((_2708 + (_3049 * _338)) + (_2672 * 3.0)), level(0.0)).x;
                }
                float4 _3187 = float4(_6284, _6291, _6295, _6299) - _458;
                float _6309;
                if (kOther)
                {
                    _6309 = texB.sample(texBSmplr, ((_2708 + (_3049 * _338)) + _2681), level(0.0)).x;
                }
                else
                {
                    _6309 = texA.sample(texASmplr, ((_2708 + (_3049 * _338)) + _2681), level(0.0)).x;
                }
                float _6315;
                if (kOther)
                {
                    _6315 = texB.sample(texBSmplr, (((_2708 + (_3049 * _338)) + _2681) + _2672), level(0.0)).x;
                }
                else
                {
                    _6315 = texA.sample(texASmplr, (((_2708 + (_3049 * _338)) + _2681) + _2672), level(0.0)).x;
                }
                float _6320;
                if (kOther)
                {
                    _6320 = texB.sample(texBSmplr, (((_2708 + (_3049 * _338)) + _2681) + (_2672 * 2.0)), level(0.0)).x;
                }
                else
                {
                    _6320 = texA.sample(texASmplr, (((_2708 + (_3049 * _338)) + _2681) + (_2672 * 2.0)), level(0.0)).x;
                }
                float _6325;
                if (kOther)
                {
                    _6325 = texB.sample(texBSmplr, (((_2708 + (_3049 * _338)) + _2681) + (_2672 * 3.0)), level(0.0)).x;
                }
                else
                {
                    _6325 = texA.sample(texASmplr, (((_2708 + (_3049 * _338)) + _2681) + (_2672 * 3.0)), level(0.0)).x;
                }
                float4 _3306 = float4(_6309, _6315, _6320, _6325) - _468;
                float2 _3321 = float2(dot(_593, _3187) + dot(_598, _3306), dot(_603, _3187) + dot(_608, _3306));
                float2 _5261 = _3321 + spvSubgroupShuffleXor(_3321, 1u);
                float2 _5265 = _5261 + spvSubgroupShuffleXor(_5261, 2u);
                _5269 = _5265 + spvSubgroupShuffleXor(_5265, 4u);
                _6279++;
                _6268 = _3049;
                _6267 = _5269;
                continue;
            }
            float _6341;
            if (kOther)
            {
                _6341 = texB.sample(texBSmplr, (_2708 + (_6340 * _338)), level(0.0)).x;
            }
            else
            {
                _6341 = texA.sample(texASmplr, (_2708 + (_6340 * _338)), level(0.0)).x;
            }
            float _6346;
            if (kOther)
            {
                _6346 = texB.sample(texBSmplr, ((_2708 + (_6340 * _338)) + _2672), level(0.0)).x;
            }
            else
            {
                _6346 = texA.sample(texASmplr, ((_2708 + (_6340 * _338)) + _2672), level(0.0)).x;
            }
            float _6350;
            if (kOther)
            {
                _6350 = texB.sample(texBSmplr, ((_2708 + (_6340 * _338)) + (_2672 * 2.0)), level(0.0)).x;
            }
            else
            {
                _6350 = texA.sample(texASmplr, ((_2708 + (_6340 * _338)) + (_2672 * 2.0)), level(0.0)).x;
            }
            float _6354;
            if (kOther)
            {
                _6354 = texB.sample(texBSmplr, ((_2708 + (_6340 * _338)) + (_2672 * 3.0)), level(0.0)).x;
            }
            else
            {
                _6354 = texA.sample(texASmplr, ((_2708 + (_6340 * _338)) + (_2672 * 3.0)), level(0.0)).x;
            }
            float4 _3428 = float4(_6341, _6346, _6350, _6354) - _458;
            float _6362;
            if (kOther)
            {
                _6362 = texB.sample(texBSmplr, ((_2708 + (_6340 * _338)) + _2681), level(0.0)).x;
            }
            else
            {
                _6362 = texA.sample(texASmplr, ((_2708 + (_6340 * _338)) + _2681), level(0.0)).x;
            }
            float _6368;
            if (kOther)
            {
                _6368 = texB.sample(texBSmplr, (((_2708 + (_6340 * _338)) + _2681) + _2672), level(0.0)).x;
            }
            else
            {
                _6368 = texA.sample(texASmplr, (((_2708 + (_6340 * _338)) + _2681) + _2672), level(0.0)).x;
            }
            float _6373;
            if (kOther)
            {
                _6373 = texB.sample(texBSmplr, (((_2708 + (_6340 * _338)) + _2681) + (_2672 * 2.0)), level(0.0)).x;
            }
            else
            {
                _6373 = texA.sample(texASmplr, (((_2708 + (_6340 * _338)) + _2681) + (_2672 * 2.0)), level(0.0)).x;
            }
            float _6378;
            if (kOther)
            {
                _6378 = texB.sample(texBSmplr, (((_2708 + (_6340 * _338)) + _2681) + (_2672 * 3.0)), level(0.0)).x;
            }
            else
            {
                _6378 = texA.sample(texASmplr, (((_2708 + (_6340 * _338)) + _2681) + (_2672 * 3.0)), level(0.0)).x;
            }
            float4 _3547 = float4(_6362, _6368, _6373, _6378) - _468;
            float2 _3579 = float2(((((((_3428.x + _3428.y) + _3428.z) + _3428.w) + _3547.x) + _3547.y) + _3547.z) + _3547.w, dot(_3428, _3428) + dot(_3547, _3547));
            float2 _5274 = spvSubgroupShuffleXor(_3579, 1u);
            float2 _5276 = _3579 + _5274;
            float2 _5278 = spvSubgroupShuffleXor(_5276, 2u);
            float2 _5280 = _5276 + _5278;
            float2 _5282 = spvSubgroupShuffleXor(_5280, 4u);
            float2 _5284 = _5280 + _5282;
            float _3586 = _5284.x;
            float _3591 = _5284.y - ((_3586 * _3586) * 0.015625);
            float _3595 = fast::min(_3013, _3591);
            float2 _6876 = select(_6340, _6186, bool2(_3591 > _3013));
            float _3603 = _3595 * 0.015625;
            bool _3611;
            if (_6427)
            {
                _3611 = pc.p.z >= 1.0;
            }
            else
            {
                _3611 = _6427;
            }
            bool _3615 = _3611 && (_3595 > 1024.0);
            bool _3622;
            if (_3615)
            {
                _3622 = dot(_6876, _6876) > 4.0;
            }
            else
            {
                _3622 = _3615;
            }
            float2 _6669;
            float _6684;
            float2 _6700;
            if (simd_any(_3622))
            {
                float2 _6478;
                _6478 = float2(0.0);
                float2 _3967;
                for (int _6477 = 0; _6477 < 3; _6478 = _3967, _6477++)
                {
                    float _6742;
                    if (kOther)
                    {
                        _6742 = texB.sample(texBSmplr, (_361 + (_6478 * _338)), level(0.0)).x;
                    }
                    else
                    {
                        _6742 = texA.sample(texASmplr, (_361 + (_6478 * _338)), level(0.0)).x;
                    }
                    float _6744;
                    if (kOther)
                    {
                        _6744 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(_338.x, 0.0)), level(0.0)).x;
                    }
                    else
                    {
                        _6744 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(_338.x, 0.0)), level(0.0)).x;
                    }
                    float _6746;
                    if (kOther)
                    {
                        _6746 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
                    }
                    else
                    {
                        _6746 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
                    }
                    float _6748;
                    if (kOther)
                    {
                        _6748 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, 0.0)), level(0.0)).x;
                    }
                    else
                    {
                        _6748 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, 0.0)), level(0.0)).x;
                    }
                    float4 _3770 = float4(_6742, _6744, _6746, _6748) - _458;
                    float _6750;
                    if (kOther)
                    {
                        _6750 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
                    }
                    else
                    {
                        _6750 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
                    }
                    float _6752;
                    if (kOther)
                    {
                        _6752 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + _338), level(0.0)).x;
                    }
                    else
                    {
                        _6752 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + _338), level(0.0)).x;
                    }
                    float _6754;
                    if (kOther)
                    {
                        _6754 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
                    }
                    else
                    {
                        _6754 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
                    }
                    float _6756;
                    if (kOther)
                    {
                        _6756 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, _338.y)), level(0.0)).x;
                    }
                    else
                    {
                        _6756 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, _338.y)), level(0.0)).x;
                    }
                    float4 _3921 = float4(_6750, _6752, _6754, _6756) - _468;
                    float2 _3936 = float2(dot(_593, _3770) + dot(_598, _3921), dot(_603, _3770) + dot(_608, _3921));
                    float2 _5291 = _3936 + spvSubgroupShuffleXor(_3936, 1u);
                    float2 _5295 = _5291 + spvSubgroupShuffleXor(_5291, 2u);
                    float2 _5299 = _5295 + spvSubgroupShuffleXor(_5295, 4u);
                    float _3943 = _5299.x;
                    float _3948 = _5299.y;
                    _3967 = fast::clamp(_6478 - float2((_3024 * _3943) + (_3029 * _3948), (_3029 * _3943) + (_3040 * _3948)), float2(-8.0), float2(8.0));
                }
                float _6479;
                if (kOther)
                {
                    _6479 = texB.sample(texBSmplr, (_361 + (_6478 * _338)), level(0.0)).x;
                }
                else
                {
                    _6479 = texA.sample(texASmplr, (_361 + (_6478 * _338)), level(0.0)).x;
                }
                float _6481;
                if (kOther)
                {
                    _6481 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(_338.x, 0.0)), level(0.0)).x;
                }
                else
                {
                    _6481 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(_338.x, 0.0)), level(0.0)).x;
                }
                float _6483;
                if (kOther)
                {
                    _6483 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
                }
                else
                {
                    _6483 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, 0.0)), level(0.0)).x;
                }
                float _6485;
                if (kOther)
                {
                    _6485 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, 0.0)), level(0.0)).x;
                }
                else
                {
                    _6485 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, 0.0)), level(0.0)).x;
                }
                float4 _4104 = float4(_6479, _6481, _6483, _6485) - _458;
                float _6487;
                if (kOther)
                {
                    _6487 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
                }
                else
                {
                    _6487 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(0.0, _338.y)), level(0.0)).x;
                }
                float _6489;
                if (kOther)
                {
                    _6489 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + _338), level(0.0)).x;
                }
                else
                {
                    _6489 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + _338), level(0.0)).x;
                }
                float _6491;
                if (kOther)
                {
                    _6491 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
                }
                else
                {
                    _6491 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(2.0 * _338.x, _338.y)), level(0.0)).x;
                }
                float _6493;
                if (kOther)
                {
                    _6493 = texB.sample(texBSmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, _338.y)), level(0.0)).x;
                }
                else
                {
                    _6493 = texA.sample(texASmplr, ((_361 + (_6478 * _338)) + float2(3.0 * _338.x, _338.y)), level(0.0)).x;
                }
                float4 _4255 = float4(_6487, _6489, _6491, _6493) - _468;
                float2 _4287 = float2(((((((_4104.x + _4104.y) + _4104.z) + _4104.w) + _4255.x) + _4255.y) + _4255.z) + _4255.w, dot(_4104, _4104) + dot(_4255, _4255));
                float2 _5304 = spvSubgroupShuffleXor(_4287, 1u);
                float2 _5306 = _4287 + _5304;
                float2 _5308 = spvSubgroupShuffleXor(_5306, 2u);
                float2 _5310 = _5306 + _5308;
                float2 _5312 = spvSubgroupShuffleXor(_5310, 4u);
                float2 _5314 = _5310 + _5312;
                float _4294 = _5314.x;
                float _4299 = _5314.y - ((_4294 * _4294) * 0.015625);
                bool _4308;
                if (_3622)
                {
                    _4308 = _4299 < (0.800000011920928955078125 * _3595);
                }
                else
                {
                    _4308 = _3622;
                }
                float _6687;
                if (_4308)
                {
                    _6687 = _4299 * 0.015625;
                }
                else
                {
                    _6687 = _3603;
                }
                bool2 _6877 = bool2(_4308);
                _6700 = select(_6134, float2(0.0), _6877);
                _6684 = _6687;
                _6669 = select(_6876, _6478, _6877);
            }
            else
            {
                _6700 = _6134;
                _6684 = _3603;
                _6669 = _6876;
            }
            _6699 = _6700;
            _6683 = _6684;
            _6668 = _6669;
        }
        else
        {
            _6699 = _6134;
            _6683 = _6183 * 0.03125;
            _6668 = _6186;
        }
        bool2 _6881 = bool2(_1336);
        if (_297 && (_275 == 0u))
        {
            int _5327 = (DF_DIR * _268) + _301;
            _233.pflow[_5327] = select(_6668, float2(0.0), _6881);
            _233.pflow[(2 * _268) + _5327] = float2(sqrt(fast::max(_1336 ? _1307 : _6683, 0.0)), as_type<float>(as_type<uint>(half2(float2(1.0) + select(_6699, float2(0.0), _6881)))));
        }
        break;
    } while(false);
}

// ---- Stage 3: zfg_dense_r ----
namespace zfg_ns_3 {
struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};


struct PatchBuf
{
    float2 pflow[1];
};

constant bool _151 = (DF_OPTS == 0);
constant bool _217 = (DF_OPTS == 0);
constant bool _232 = (DF_OPTS == 0);
constant bool _245 = (DF_OPTS == 0);
constant bool _258 = (DF_OPTS == 0);
constant bool kOnB = (DF_DIR != 0);
constant bool kOther = (DF_DIR == 0);

struct FlowBuf
{
    float2 flow[1];
};
}
kernel void zfg_dense_r(constant zfg_ns_3::Push& pc [[buffer(0)]], device zfg_ns_3::PatchBuf& _119 [[buffer(1)]], device zfg_ns_3::FlowBuf& _734 [[buffer(2)]], texture2d<float> texB [[texture(0)]], texture2d<float> texA [[texture(1)]], texture2d<float, access::write> flowO1 [[texture(2)]], texture2d<float, access::write> flowO0 [[texture(3)]], sampler texBSmplr [[sampler(0)]], sampler texASmplr [[sampler(1)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    using namespace zfg_ns_3;

    do
    {
        int2 _17 = int2(gl_GlobalInvocationID.xy);
        int _22 = _17.x;
        bool _33 = _22 >= pc.a.x;
        bool _43;
        if (!_33)
        {
            _43 = _17.y >= pc.a.y;
        }
        else
        {
            _43 = _33;
        }
        if (_43)
        {
            break;
        }
        int _55 = pc.b.x * pc.b.y;
        int2 _60 = _17 >> int2(2);
        int2 _67 = min(_60, (pc.b.xy - int2(1)));
        int2 _75 = max((_60 - int2(1)), int2(0));
        int _79 = DF_DIR * _55;
        int _84 = _79 + (_75.y * pc.b.x);
        int _92 = _79 + (_67.y * pc.b.x);
        int _96 = _75.x;
        int _97 = _84 + _96;
        int _101 = _67.x;
        int _102 = _84 + _101;
        int _107 = _92 + _96;
        int _112 = _92 + _101;
        int _121 = 2 * _55;
        int _123 = _121 + _97;
        int _131 = _121 + _102;
        int _138 = _121 + _107;
        int _145 = _121 + _112;
        float4 _890;
        if (_151)
        {
            _890 = float4(0.0);
        }
        else
        {
            _890 = float4(_119.pflow[_123].x, _119.pflow[_131].x, _119.pflow[_138].x, _119.pflow[_145].x);
        }
        float2 _171 = float2(_17);
        float2 _174 = _171 - float2(3.5);
        int2 _184 = pc.a.xy - int2(8);
        float2 _187 = _174 - float2(min((int2(4) * _75), _184));
        float2 _203 = _174 - float2(min((int2(4) * _67), _184));
        float _206 = _203.x;
        float _208 = _187.y;
        float _212 = _187.x;
        float _214 = _203.y;
        float2 _891;
        if (_217)
        {
            _891 = float2(0.0);
        }
        else
        {
            _891 = float2(as_type<half2>(as_type<uint>(_119.pflow[_123].y))) - float2(1.0);
        }
        float2 _892;
        if (_232)
        {
            _892 = float2(0.0);
        }
        else
        {
            _892 = float2(as_type<half2>(as_type<uint>(_119.pflow[_131].y))) - float2(1.0);
        }
        float2 _893;
        if (_245)
        {
            _893 = float2(0.0);
        }
        else
        {
            _893 = float2(as_type<half2>(as_type<uint>(_119.pflow[_138].y))) - float2(1.0);
        }
        float2 _894;
        if (_258)
        {
            _894 = float2(0.0);
        }
        else
        {
            _894 = float2(as_type<half2>(as_type<uint>(_119.pflow[_145].y))) - float2(1.0);
        }
        float2 _297 = _119.pflow[_97] + float2((_891.x * _212) - (_891.y * _208), (_891.y * _212) + (_891.x * _208));
        float2 _325 = _119.pflow[_102] + float2((_892.x * _206) - (_892.y * _208), (_892.y * _206) + (_892.x * _208));
        float2 _353 = _119.pflow[_107] + float2((_893.x * _212) - (_893.y * _214), (_893.y * _212) + (_893.x * _214));
        float2 _381 = _119.pflow[_112] + float2((_894.x * _206) - (_894.y * _214), (_894.y * _206) + (_894.x * _214));
        float2 _388 = float2(1.0) / float2(pc.a.xy);
        float2 _396 = (_171 + float2(0.5)) * _388;
        float _895;
        if (kOnB)
        {
            _895 = texB.read(uint2(_17), 0).x;
        }
        else
        {
            _895 = texA.read(uint2(_17), 0).x;
        }
        float _896;
        if (kOther)
        {
            _896 = texB.sample(texBSmplr, (_396 + (_297 * _388)), level(0.0)).x;
        }
        else
        {
            _896 = texA.sample(texASmplr, (_396 + (_297 * _388)), level(0.0)).x;
        }
        float _897;
        if (kOther)
        {
            _897 = texB.sample(texBSmplr, (_396 + (_325 * _388)), level(0.0)).x;
        }
        else
        {
            _897 = texA.sample(texASmplr, (_396 + (_325 * _388)), level(0.0)).x;
        }
        float _898;
        if (kOther)
        {
            _898 = texB.sample(texBSmplr, (_396 + (_353 * _388)), level(0.0)).x;
        }
        else
        {
            _898 = texA.sample(texASmplr, (_396 + (_353 * _388)), level(0.0)).x;
        }
        float _899;
        if (kOther)
        {
            _899 = texB.sample(texBSmplr, (_396 + (_381 * _388)), level(0.0)).x;
        }
        else
        {
            _899 = texA.sample(texASmplr, (_396 + (_381 * _388)), level(0.0)).x;
        }
        float4 _520 = float4(1.0) / (fast::max(float4(1.0), abs(float4(_896, _897, _898, _899) - float4(_895))) * (float4(2.0) + _890));
        float _523 = _520.x;
        float _527 = _520.y;
        float _533 = _520.z;
        float _539 = _520.w;
        float2 _555 = ((((_297 * _523) + (_325 * _527)) + (_353 * _533)) + (_381 * _539)) / float2(((_523 + _527) + _533) + _539);
        float2 _558 = _297 - _555;
        float2 _565 = _325 - _555;
        float2 _573 = _353 - _555;
        float2 _580 = _381 - _555;
        float2 _901;
        if (fast::max(fast::max(dot(_558, _558), dot(_565, _565)), fast::max(dot(_573, _573), dot(_580, _580))) > 1.0)
        {
            float _595 = fast::min(distance(_297, _325), 16.0);
            float _600 = fast::min(distance(_297, _353), 16.0);
            float _605 = fast::min(distance(_297, _381), 16.0);
            float _610 = fast::min(distance(_325, _353), 16.0);
            float _615 = fast::min(distance(_325, _381), 16.0);
            float _620 = fast::min(distance(_353, _381), 16.0);
            float _635 = ((_527 * _595) + (_533 * _600)) + (_539 * _605);
            float _650 = ((_523 * _595) + (_533 * _610)) + (_539 * _615);
            float _665 = ((_523 * _600) + (_527 * _610)) + (_539 * _620);
            float _684 = fast::min(_635, _650);
            bool _693 = _665 < _684;
            _901 = select(select((_650 < _635) ? _325 : _297, _353, bool2(_693)), _381, bool2((((_523 * _605) + (_527 * _615)) + (_533 * _620)) < (_693 ? _665 : _684)));
        }
        else
        {
            _901 = _555;
        }
        if (pc.c.y != 0)
        {
            if (kOnB)
            {
                flowO1.write(float4(_901, _895, 0.0), uint2(_17));
            }
            else
            {
                flowO0.write(float4(_901, _895, 0.0), uint2(_17));
            }
        }
        else
        {
            _734.flow[((pc.b.z + ((DF_DIR * pc.a.x) * pc.a.y)) + (_17.y * pc.a.x)) + _22] = _901;
        }
        break;
    } while(false);
}

// ---- Stage 4: zfg_fine_apple32 ----
namespace zfg_ns_4 {
template<typename T>
inline T spvSubgroupShuffleXor(T value, ushort mask)
{
    return simd_shuffle_xor(value, mask);
}

template<>
inline bool spvSubgroupShuffleXor(bool value, ushort mask)
{
    return !!simd_shuffle_xor((ushort)value, mask);
}

template<uint N>
inline vec<bool, N> spvSubgroupShuffleXor(vec<bool, N> value, ushort mask)
{
    return (vec<bool, N>)simd_shuffle_xor((vec<ushort, N>)value, mask);
}

template <typename ImageT>
void spvImageFence(ImageT img) { img.fence(); }

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};


struct PatchBuf
{
    float2 pflow[1];
};

constant bool kOnB = (DF_DIR != 0);
constant bool kOther = (DF_DIR == 0);
constant bool _1331 = (DF_DIR == 0);
constant float _1333 = _1331 ? (-2.0) : 2.0;
constant bool _2905 = (DF_DIR == 0);
constant bool _3259 = (DF_DIR == 0);
}
kernel void zfg_fine_apple32(constant zfg_ns_4::Push& pc [[buffer(0)]], const device zfg_ns_4::PatchBuf& _213 [[buffer(1)]], texture2d<float> realB [[texture(0)]], texture2d<float> texB [[texture(1)]], texture2d<float> texA [[texture(2)]], texture2d<float, access::read_write> flowO0 [[texture(3)]], texture2d<float, access::read_write> flowO1 [[texture(4)]], sampler realBSmplr [[sampler(0)]], sampler texBSmplr [[sampler(1)]], sampler texASmplr [[sampler(2)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]], uint3 gl_LocalInvocationID [[thread_position_in_threadgroup]], uint3 gl_WorkGroupID [[threadgroup_position_in_grid]], uint gl_SubgroupSize [[threads_per_simdgroup]])
{
    using namespace zfg_ns_4;

    threadgroup float4 zfg_s_lanes[64];
    do
    {
        int _100 = pc.b.x * pc.b.y;
        int _104 = _100 * DF_DIR;
        int _111 = (pc.b.z + 3) / 4;
        uint _118 = gl_SubgroupInvocationID & 7u;
        int _126 = int(gl_LocalInvocationID.x >> uint(3));
        int _131 = int(gl_WorkGroupID.x);
        int _142 = int((float(_131) + 0.5) * (1.0 / float(_111)));
        int _153 = _126 & 3;
        int _154 = (4 * (_131 - (_142 * _111))) + _153;
        int _160 = (2 * _142) + (_126 >> 2);
        bool _169 = _154 < pc.b.z;
        bool _177;
        if (_169)
        {
            _177 = _160 < pc.b.w;
        }
        else
        {
            _177 = _169;
        }
        int2 _182 = _177 ? int2(_154, _160) : int2(0);
        int _185 = _182.x;
        int _187 = pc.b.x - 1;
        int _188 = clamp(_185, 1, _187);
        int _191 = _182.y;
        int _193 = pc.b.y - 1;
        int _194 = clamp(_191, 1, _193);
        int _201 = _104 + ((_194 - 1) * pc.b.x);
        int _203 = _201 + _188;
        int _204 = _203 - 1;
        int _208 = _204 + pc.b.x;
        int _215 = 2 * _100;
        int _217 = _215 + _204;
        int _226 = _217 + 1;
        int _233 = _215 + _208;
        int _241 = _233 + 1;
        float2 _261 = float2(as_type<half2>(as_type<uint>(_213.pflow[_217].y))) - float2(1.0);
        float2 _268 = float2(as_type<half2>(as_type<uint>(_213.pflow[_226].y))) - float2(1.0);
        float2 _275 = float2(as_type<half2>(as_type<uint>(_213.pflow[_233].y))) - float2(1.0);
        float2 _282 = float2(as_type<half2>(as_type<uint>(_213.pflow[_241].y))) - float2(1.0);
        int2 _286 = int2(4) * _182;
        float2 _297 = float2(_286 + int2(2)) - float2(float(4 * _188), float(4 * _194));
        float _303 = _261.x;
        float _305 = _297.x;
        float _308 = _261.y;
        float _310 = _297.y;
        float2 _325 = _213.pflow[_204] + float2((_303 * _305) - (_308 * _310), (_308 * _305) + (_303 * _310));
        float _332 = _268.x;
        float2 _337 = _297 - float2(4.0, 0.0);
        float _338 = _337.x;
        float _341 = _268.y;
        float _344 = _337.y;
        float2 _361 = _213.pflow[_203] + float2((_332 * _338) - (_341 * _344), (_341 * _338) + (_332 * _344));
        float _367 = _275.x;
        float2 _370 = _297 - float2(0.0, 4.0);
        float _371 = _370.x;
        float _374 = _275.y;
        float _377 = _370.y;
        float2 _394 = _213.pflow[_208] + float2((_367 * _371) - (_374 * _377), (_374 * _371) + (_367 * _377));
        float _401 = _282.x;
        float2 _404 = _297 - float2(4.0);
        float _405 = _404.x;
        float _408 = _282.y;
        float _412 = _404.y;
        float2 _431 = _213.pflow[_208 + 1] + float2((_401 * _405) - (_408 * _412), (_408 * _405) + (_401 * _412));
        float _443 = fast::min(fast::min(_213.pflow[_217].x, _213.pflow[_226].x), fast::min(_213.pflow[_233].x, _213.pflow[_241].x));
        float2 _3801;
        if (_213.pflow[_217].x == _443)
        {
            _3801 = _261;
        }
        else
        {
            float2 _3800;
            if (_213.pflow[_226].x == _443)
            {
                _3800 = _268;
            }
            else
            {
                _3800 = (_213.pflow[_233].x == _443) ? _275 : _282;
            }
            _3801 = _3800;
        }
        float2 _477 = float2(float(pc.a.x), float(pc.a.y));
        float2 _479 = float2(1.0) / _477;
        int _487 = min((8 * _185), (pc.a.x - 8));
        int _494 = min((8 * _191), (pc.a.y - 8));
        bool _498 = pc.c.z != 0;
        float2 _3802;
        if (_498)
        {
            _3802 = realB.sample(realBSmplr, ((float2(float(_487), float(_494)) + float2(4.0)) * _479), level(0.0)).xy;
        }
        else
        {
            _3802 = float2(0.0);
        }
        float _538 = (0.25 * (((_213.pflow[_217].x + _213.pflow[_226].x) + _213.pflow[_233].x) + _213.pflow[_241].x)) - 3.0;
        float _554 = fast::min(fast::min(dot(_325, _325), dot(_361, _361)), fast::min(dot(_394, _394), dot(_431, _431)));
        float _3803;
        if (_498)
        {
            _3803 = fast::min(_554, dot(_3802, _3802));
        }
        else
        {
            _3803 = _554;
        }
        bool _569 = _177 && (_538 > 0.0);
        bool _578;
        if (_569)
        {
            _578 = (_538 * _538) > (0.25 * _3803);
        }
        else
        {
            _578 = _569;
        }
        if (!simd_any(_578))
        {
            break;
        }
        uint _588 = gl_SubgroupInvocationID & 1u;
        int _589 = int(_588);
        int _596 = int(_118 >> uint(1));
        float2 _602 = float2(float(_487 + (4 * _589)), float(_494 + (2 * _596))) * _479;
        float2 _607 = _602 + (_479 * 0.5);
        float4 _3804;
        float4 _3805;
        float4 _3806;
        float4 _3807;
        float4 _3808;
        float4 _3809;
        if (kOnB)
        {
            _3809 = texB.gather(texBSmplr, (_602 + (float2(4.0, 2.0) / _477)), int2(0), component::x);
            _3808 = texB.gather(texBSmplr, (_602 + (float2(2.0) / _477)), int2(0), component::x);
            _3807 = texB.gather(texBSmplr, (_602 + (float2(0.0, 2.0) / _477)), int2(0), component::x);
            _3806 = texB.gather(texBSmplr, (_602 + (float2(4.0, 0.0) / _477)), int2(0), component::x);
            _3805 = texB.gather(texBSmplr, (_602 + (float2(2.0, 0.0) / _477)), int2(0), component::x);
            _3804 = texB.gather(texBSmplr, _602, int2(0), component::x);
        }
        else
        {
            _3809 = texA.gather(texASmplr, (_602 + (float2(4.0, 2.0) / _477)), int2(0), component::x);
            _3808 = texA.gather(texASmplr, (_602 + (float2(2.0) / _477)), int2(0), component::x);
            _3807 = texA.gather(texASmplr, (_602 + (float2(0.0, 2.0) / _477)), int2(0), component::x);
            _3806 = texA.gather(texASmplr, (_602 + (float2(4.0, 0.0) / _477)), int2(0), component::x);
            _3805 = texA.gather(texASmplr, (_602 + (float2(2.0, 0.0) / _477)), int2(0), component::x);
            _3804 = texA.gather(texASmplr, _602, int2(0), component::x);
        }
        float4 _700 = float4(_3804.y, _3805.xy, _3806.x);
        float4 _710 = float4(_3807.z, _3808.wz, _3809.w);
        float4 _731 = (float4(_3805.xy, _3806.xy) - float4(_3804.xy, _3805.xy)) * 0.5;
        float4 _752 = (float4(_3808.wz, _3809.wz) - float4(_3807.wz, _3808.wz)) * 0.5;
        float4 _765 = (_710 - float4(_3804.z, _3805.wz, _3806.w)) * 0.5;
        float4 _778 = (float4(_3807.y, _3808.xy, _3809.x) - _700) * 0.5;
        float2 _826 = float2(((((((_731.x + _731.y) + _731.z) + _731.w) + _752.x) + _752.y) + _752.z) + _752.w, ((((((_765.x + _765.y) + _765.z) + _765.w) + _778.x) + _778.y) + _778.z) + _778.w);
        float2 _3339 = _826 + spvSubgroupShuffleXor(_826, 1u);
        float2 _3341 = spvSubgroupShuffleXor(_3339, 2u);
        float2 _3343 = _3339 + _3341;
        float2 _3345 = spvSubgroupShuffleXor(_3343, 4u);
        float2 _830 = (_3343 + _3345) * 0.015625;
        float4 _834 = float4(_830.x);
        float4 _835 = _731 - _834;
        float4 _840 = _752 - _834;
        float4 _844 = float4(_830.y);
        float4 _845 = _765 - _844;
        float4 _850 = _778 - _844;
        float3 _873 = float3(dot(_835, _835) + dot(_840, _840), dot(_835, _845) + dot(_840, _850), dot(_845, _845) + dot(_850, _850));
        float3 _3354 = _873 + spvSubgroupShuffleXor(_873, 1u);
        float3 _3358 = _3354 + spvSubgroupShuffleXor(_3354, 2u);
        float3 _3360 = spvSubgroupShuffleXor(_3358, 4u);
        float3 _3362 = _3358 + _3360;
        float _878 = _3362.x;
        float _880 = _3362.z;
        float _883 = _3362.y;
        float _887 = (_878 * _880) - (_883 * _883);
        float3 _3810;
        if (_887 > 0.001000000047497451305389404296875)
        {
            _3810 = float3(_880, -_883, _878) / float3(_887);
        }
        else
        {
            _3810 = float3(0.0);
        }
        float2 _916 = _325 * 2.0;
        float2 _927 = _607 + (_916 * _479);
        float _3811;
        if (kOther)
        {
            _3811 = texB.sample(texBSmplr, _607, level(0.0)).x;
        }
        else
        {
            _3811 = texA.sample(texASmplr, _607, level(0.0)).x;
        }
        float _3812;
        if (kOther)
        {
            _3812 = texB.sample(texBSmplr, (_607 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3812 = texA.sample(texASmplr, (_607 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float _3813;
        if (kOther)
        {
            _3813 = texB.sample(texBSmplr, _927, level(0.0)).x;
        }
        else
        {
            _3813 = texA.sample(texASmplr, _927, level(0.0)).x;
        }
        float _3814;
        if (kOther)
        {
            _3814 = texB.sample(texBSmplr, (_927 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3814 = texA.sample(texASmplr, (_927 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float4 _1023 = float4(_3804.y, _3808.z, _3804.y, _3808.z);
        float4 _1024 = float4(_3811, _3812, _3813, _3814) - _1023;
        float _1027 = _1024.x;
        float _1029 = _1024.y;
        float _1043 = _1024.z;
        float _1045 = _1024.w;
        float4 _1058 = float4(_1027 + _1029, (_1027 * _1027) + (_1029 * _1029), _1043 + _1045, (_1043 * _1043) + (_1045 * _1045));
        float4 _3367 = spvSubgroupShuffleXor(_1058, 1u);
        float4 _3369 = _1058 + _3367;
        float4 _3371 = spvSubgroupShuffleXor(_3369, 2u);
        float4 _3373 = _3369 + _3371;
        float4 _3375 = spvSubgroupShuffleXor(_3373, 4u);
        float4 _3377 = _3373 + _3375;
        float2 _1065 = _3377.xz;
        float2 _1071 = _3377.yw - ((_1065 * _1065) * 0.0625);
        float _1073 = _1071.x;
        float _5233 = (_1073 < 1000000015047466219876688855040.0) ? _1073 : 1000000015047466219876688855040.0;
        float _1091 = _1071.y;
        bool _1093 = _1091 < _5233;
        float _5238 = _1093 ? _1091 : _5233;
        bool _1110;
        if (_1093)
        {
            _1110 = dot(_916, _916) < 64.0;
        }
        else
        {
            _1110 = _1093;
        }
        float _5241 = _1110 ? _1091 : _5233;
        float2 _1118 = _361 * 2.0;
        float2 _1121 = _394 * 2.0;
        float2 _1127 = _607 + (_1118 * _479);
        float2 _1133 = _607 + (_1121 * _479);
        float _3828;
        if (kOther)
        {
            _3828 = texB.sample(texBSmplr, _1127, level(0.0)).x;
        }
        else
        {
            _3828 = texA.sample(texASmplr, _1127, level(0.0)).x;
        }
        float _3829;
        if (kOther)
        {
            _3829 = texB.sample(texBSmplr, (_1127 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3829 = texA.sample(texASmplr, (_1127 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float _3830;
        if (kOther)
        {
            _3830 = texB.sample(texBSmplr, _1133, level(0.0)).x;
        }
        else
        {
            _3830 = texA.sample(texASmplr, _1133, level(0.0)).x;
        }
        float _3831;
        if (kOther)
        {
            _3831 = texB.sample(texBSmplr, (_1133 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3831 = texA.sample(texASmplr, (_1133 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float4 _1229 = float4(_3828, _3829, _3830, _3831) - _1023;
        float _1232 = _1229.x;
        float _1234 = _1229.y;
        float _1248 = _1229.z;
        float _1250 = _1229.w;
        float4 _1263 = float4(_1232 + _1234, (_1232 * _1232) + (_1234 * _1234), _1248 + _1250, (_1248 * _1248) + (_1250 * _1250));
        float4 _3382 = spvSubgroupShuffleXor(_1263, 1u);
        float4 _3384 = _1263 + _3382;
        float4 _3386 = spvSubgroupShuffleXor(_3384, 2u);
        float4 _3388 = _3384 + _3386;
        float4 _3390 = spvSubgroupShuffleXor(_3388, 4u);
        float4 _3392 = _3388 + _3390;
        float2 _1270 = _3392.xz;
        float2 _1275 = _3392.yw - ((_1270 * _1270) * 0.0625);
        float _1277 = _1275.x;
        bool _1279 = _1277 < _5238;
        float _5244 = _1279 ? _1277 : _5238;
        bool _1288 = _1277 < _5241;
        bool _1295;
        if (_1288)
        {
            _1295 = dot(_1118, _1118) < 64.0;
        }
        else
        {
            _1295 = _1288;
        }
        float _5247 = _1295 ? _1277 : _5241;
        float _1302 = _1275.y;
        bool _1304 = _1302 < _5244;
        float _5250 = _1304 ? _1302 : _5244;
        bool _1313 = _1302 < _5247;
        bool _1320;
        if (_1313)
        {
            _1320 = dot(_1121, _1121) < 64.0;
        }
        else
        {
            _1320 = _1313;
        }
        float _5253 = _1320 ? _1302 : _5247;
        float2 _1328 = _431 * 2.0;
        float2 _1334 = _3802 * _1333;
        float2 _1340 = _607 + (_1328 * _479);
        float2 _1346 = _607 + (_1334 * _479);
        float _3852;
        if (kOther)
        {
            _3852 = texB.sample(texBSmplr, _1340, level(0.0)).x;
        }
        else
        {
            _3852 = texA.sample(texASmplr, _1340, level(0.0)).x;
        }
        float _3853;
        if (kOther)
        {
            _3853 = texB.sample(texBSmplr, (_1340 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3853 = texA.sample(texASmplr, (_1340 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float _3854;
        if (kOther)
        {
            _3854 = texB.sample(texBSmplr, _1346, level(0.0)).x;
        }
        else
        {
            _3854 = texA.sample(texASmplr, _1346, level(0.0)).x;
        }
        float _3855;
        if (kOther)
        {
            _3855 = texB.sample(texBSmplr, (_1346 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3855 = texA.sample(texASmplr, (_1346 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float4 _1442 = float4(_3852, _3853, _3854, _3855) - _1023;
        float _1445 = _1442.x;
        float _1447 = _1442.y;
        float _1461 = _1442.z;
        float _1463 = _1442.w;
        float4 _1476 = float4(_1445 + _1447, (_1445 * _1445) + (_1447 * _1447), _1461 + _1463, (_1461 * _1461) + (_1463 * _1463));
        float4 _3397 = spvSubgroupShuffleXor(_1476, 1u);
        float4 _3399 = _1476 + _3397;
        float4 _3401 = spvSubgroupShuffleXor(_3399, 2u);
        float4 _3403 = _3399 + _3401;
        float4 _3405 = spvSubgroupShuffleXor(_3403, 4u);
        float4 _3407 = _3403 + _3405;
        float2 _1483 = _3407.xz;
        float2 _1488 = _3407.yw - ((_1483 * _1483) * 0.0625);
        float _1490 = _1488.x;
        bool _1492 = _1490 < _5250;
        float _5256 = _1492 ? _1490 : _5250;
        bool _1501 = _1490 < _5253;
        bool _1508;
        if (_1501)
        {
            _1508 = dot(_1328, _1328) < 64.0;
        }
        else
        {
            _1508 = _1501;
        }
        float _5259 = _1508 ? _1490 : _5253;
        float _1515 = _1488.y;
        bool _1517 = _1515 < _5256;
        float _5262 = _1517 ? _1515 : _5256;
        bool _1526 = _1515 < _5259;
        bool _1533;
        if (_1526)
        {
            _1533 = dot(_1334, _1334) < 64.0;
        }
        else
        {
            _1533 = _1526;
        }
        float _5265 = _1533 ? _1515 : _5259;
        float2 _1552 = _213.pflow[_201 + max((_188 - 2), 0)] * 2.0;
        float2 _1567 = _213.pflow[(_104 + (_194 * pc.b.x)) + min((_188 + 1), _187)] * 2.0;
        float2 _1573 = _607 + (_1552 * _479);
        float2 _1579 = _607 + (_1567 * _479);
        float _3876;
        if (kOther)
        {
            _3876 = texB.sample(texBSmplr, _1573, level(0.0)).x;
        }
        else
        {
            _3876 = texA.sample(texASmplr, _1573, level(0.0)).x;
        }
        float _3877;
        if (kOther)
        {
            _3877 = texB.sample(texBSmplr, (_1573 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3877 = texA.sample(texASmplr, (_1573 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float _3878;
        if (kOther)
        {
            _3878 = texB.sample(texBSmplr, _1579, level(0.0)).x;
        }
        else
        {
            _3878 = texA.sample(texASmplr, _1579, level(0.0)).x;
        }
        float _3879;
        if (kOther)
        {
            _3879 = texB.sample(texBSmplr, (_1579 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3879 = texA.sample(texASmplr, (_1579 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float4 _1675 = float4(_3876, _3877, _3878, _3879) - _1023;
        float _1678 = _1675.x;
        float _1680 = _1675.y;
        float _1694 = _1675.z;
        float _1696 = _1675.w;
        float4 _1709 = float4(_1678 + _1680, (_1678 * _1678) + (_1680 * _1680), _1694 + _1696, (_1694 * _1694) + (_1696 * _1696));
        float4 _3412 = spvSubgroupShuffleXor(_1709, 1u);
        float4 _3414 = _1709 + _3412;
        float4 _3416 = spvSubgroupShuffleXor(_3414, 2u);
        float4 _3418 = _3414 + _3416;
        float4 _3420 = spvSubgroupShuffleXor(_3418, 4u);
        float4 _3422 = _3418 + _3420;
        float2 _1716 = _3422.xz;
        float2 _1721 = _3422.yw - ((_1716 * _1716) * 0.0625);
        float _1723 = _1721.x;
        bool _1725 = _1723 < _5262;
        float _5268 = _1725 ? _1723 : _5262;
        bool _1734 = _1723 < _5265;
        bool _1741;
        if (_1734)
        {
            _1741 = dot(_1552, _1552) < 64.0;
        }
        else
        {
            _1741 = _1734;
        }
        float _5271 = _1741 ? _1723 : _5265;
        float _1748 = _1721.y;
        bool _1750 = _1748 < _5268;
        float _5274 = _1750 ? _1748 : _5268;
        bool _1759 = _1748 < _5271;
        bool _1766;
        if (_1759)
        {
            _1766 = dot(_1567, _1567) < 64.0;
        }
        else
        {
            _1766 = _1759;
        }
        float _5277 = _1766 ? _1748 : _5271;
        float2 _1784 = _213.pflow[(_104 + (max((_194 - 2), 0) * pc.b.x)) + _188] * 2.0;
        float2 _1800 = _213.pflow[((_104 + (min((_194 + 1), _193) * pc.b.x)) + _188) - 1] * 2.0;
        float2 _1806 = _607 + (_1784 * _479);
        float2 _1812 = _607 + (_1800 * _479);
        float _3900;
        if (kOther)
        {
            _3900 = texB.sample(texBSmplr, _1806, level(0.0)).x;
        }
        else
        {
            _3900 = texA.sample(texASmplr, _1806, level(0.0)).x;
        }
        float _3901;
        if (kOther)
        {
            _3901 = texB.sample(texBSmplr, (_1806 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3901 = texA.sample(texASmplr, (_1806 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float _3902;
        if (kOther)
        {
            _3902 = texB.sample(texBSmplr, _1812, level(0.0)).x;
        }
        else
        {
            _3902 = texA.sample(texASmplr, _1812, level(0.0)).x;
        }
        float _3903;
        if (kOther)
        {
            _3903 = texB.sample(texBSmplr, (_1812 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        else
        {
            _3903 = texA.sample(texASmplr, (_1812 + float2(2.0 * _479.x, _479.y)), level(0.0)).x;
        }
        float4 _1908 = float4(_3900, _3901, _3902, _3903) - _1023;
        float _1911 = _1908.x;
        float _1913 = _1908.y;
        float _1927 = _1908.z;
        float _1929 = _1908.w;
        float4 _1942 = float4(_1911 + _1913, (_1911 * _1911) + (_1913 * _1913), _1927 + _1929, (_1927 * _1927) + (_1929 * _1929));
        float4 _3427 = spvSubgroupShuffleXor(_1942, 1u);
        float4 _3429 = _1942 + _3427;
        float4 _3431 = spvSubgroupShuffleXor(_3429, 2u);
        float4 _3433 = _3429 + _3431;
        float4 _3435 = spvSubgroupShuffleXor(_3433, 4u);
        float4 _3437 = _3433 + _3435;
        float2 _1949 = _3437.xz;
        float2 _1954 = _3437.yw - ((_1949 * _1949) * 0.0625);
        float _1956 = _1954.x;
        bool _1958 = _1956 < _5274;
        bool _1967 = _1956 < _5277;
        bool _1974;
        if (_1967)
        {
            _1974 = dot(_1784, _1784) < 64.0;
        }
        else
        {
            _1974 = _1967;
        }
        float _1981 = _1954.y;
        float2 _5285 = select(select(select(select(select(select(select(select(select(float2(0.0), _916, bool2(_1093)), _1118, bool2(_1279)), _1121, bool2(_1304)), _1328, bool2(_1492)), _1334, bool2(_1517)), _1552, bool2(_1725)), _1567, bool2(_1750)), _1784, bool2(_1958)), _1800, bool2(_1981 < (_1958 ? _1956 : _5274)));
        bool _1992 = _1981 < (_1974 ? _1956 : _5277);
        bool _1999;
        if (_1992)
        {
            _1999 = dot(_1800, _1800) < 64.0;
        }
        else
        {
            _1999 = _1992;
        }
        float2 _5287 = select(select(select(select(select(select(select(select(select(float2(0.0), _916, bool2(_1110)), _1118, bool2(_1295)), _1121, bool2(_1320)), _1328, bool2(_1508)), _1334, bool2(_1533)), _1552, bool2(_1741)), _1567, bool2(_1766)), _1784, bool2(_1974)), _1800, bool2(_1999));
        float2 _2014 = (dot(_5285, _5285) > 0.0) ? _3801 : float2(0.0);
        float2 _2026 = ((_607 / _479) - float2(4.0)) - float2(float(_487), float(_494));
        float _2029 = _2014.x;
        float _2030 = 1.0 + _2029;
        float _2032 = _2014.y;
        float2 _2035 = float2(_2030, _2032) * _479;
        float2 _2045 = float2(-_2032, _2030) * _479;
        float2 _2073 = _607 + (float2((_2029 * _2026.x) - (_2032 * _2026.y), (_2032 * _2026.x) + (_2029 * _2026.y)) * _479);
        float2 _2078 = _5285 - float2(16.0);
        float2 _2082 = _5285 + float2(16.0);
        float2 _2098 = _2073 + (_5285 * _479);
        float _4170;
        if (kOther)
        {
            _4170 = texB.sample(texBSmplr, _2098, level(0.0)).x;
        }
        else
        {
            _4170 = texA.sample(texASmplr, _2098, level(0.0)).x;
        }
        float _4173;
        if (kOther)
        {
            _4173 = texB.sample(texBSmplr, (_2098 + _2035), level(0.0)).x;
        }
        else
        {
            _4173 = texA.sample(texASmplr, (_2098 + _2035), level(0.0)).x;
        }
        float _4175;
        if (kOther)
        {
            _4175 = texB.sample(texBSmplr, (_2098 + (_2035 * 2.0)), level(0.0)).x;
        }
        else
        {
            _4175 = texA.sample(texASmplr, (_2098 + (_2035 * 2.0)), level(0.0)).x;
        }
        float _4177;
        if (kOther)
        {
            _4177 = texB.sample(texBSmplr, (_2098 + (_2035 * 3.0)), level(0.0)).x;
        }
        else
        {
            _4177 = texA.sample(texASmplr, (_2098 + (_2035 * 3.0)), level(0.0)).x;
        }
        float4 _2170 = float4(_4170, _4173, _4175, _4177) - _700;
        float _4183;
        if (kOther)
        {
            _4183 = texB.sample(texBSmplr, (_2098 + _2045), level(0.0)).x;
        }
        else
        {
            _4183 = texA.sample(texASmplr, (_2098 + _2045), level(0.0)).x;
        }
        float _4187;
        if (kOther)
        {
            _4187 = texB.sample(texBSmplr, ((_2098 + _2045) + _2035), level(0.0)).x;
        }
        else
        {
            _4187 = texA.sample(texASmplr, ((_2098 + _2045) + _2035), level(0.0)).x;
        }
        float _4190;
        if (kOther)
        {
            _4190 = texB.sample(texBSmplr, ((_2098 + _2045) + (_2035 * 2.0)), level(0.0)).x;
        }
        else
        {
            _4190 = texA.sample(texASmplr, ((_2098 + _2045) + (_2035 * 2.0)), level(0.0)).x;
        }
        float _4193;
        if (kOther)
        {
            _4193 = texB.sample(texBSmplr, ((_2098 + _2045) + (_2035 * 3.0)), level(0.0)).x;
        }
        else
        {
            _4193 = texA.sample(texASmplr, ((_2098 + _2045) + (_2035 * 3.0)), level(0.0)).x;
        }
        float4 _2258 = float4(_4183, _4187, _4190, _4193) - _710;
        float4 _2304 = float4(dot(_835, _2170) + dot(_840, _2258), dot(_845, _2170) + dot(_850, _2258), ((((((_2170.x + _2170.y) + _2170.z) + _2170.w) + _2258.x) + _2258.y) + _2258.z) + _2258.w, dot(_2170, _2170) + dot(_2258, _2258));
        float4 _3444 = _2304 + spvSubgroupShuffleXor(_2304, 1u);
        float4 _3446 = spvSubgroupShuffleXor(_3444, 2u);
        float4 _3448 = _3444 + _3446;
        float4 _3450 = spvSubgroupShuffleXor(_3448, 4u);
        float4 _3452 = _3448 + _3450;
        float _2311 = _3452.z;
        float _2316 = _3452.w - ((_2311 * _2311) * 0.015625);
        float _5288 = (_2316 < 1000000015047466219876688855040.0) ? _2316 : 1000000015047466219876688855040.0;
        float _2328 = _3452.x;
        float _2333 = _3452.y;
        float2 _2351 = fast::clamp(_5285 - float2((_3810.x * _2328) + (_3810.y * _2333), (_3810.y * _2328) + (_3810.z * _2333)), _2078, _2082);
        float2 _4873 = _2073 + (_2351 * _479);
        float _4883;
        if (kOther)
        {
            _4883 = texB.sample(texBSmplr, _4873, level(0.0)).x;
        }
        else
        {
            _4883 = texA.sample(texASmplr, _4873, level(0.0)).x;
        }
        float _4895;
        if (kOther)
        {
            _4895 = texB.sample(texBSmplr, (_4873 + _2035), level(0.0)).x;
        }
        else
        {
            _4895 = texA.sample(texASmplr, (_4873 + _2035), level(0.0)).x;
        }
        float _4909;
        if (kOther)
        {
            _4909 = texB.sample(texBSmplr, (_4873 + (_2035 * 2.0)), level(0.0)).x;
        }
        else
        {
            _4909 = texA.sample(texASmplr, (_4873 + (_2035 * 2.0)), level(0.0)).x;
        }
        float _4923;
        if (kOther)
        {
            _4923 = texB.sample(texBSmplr, (_4873 + (_2035 * 3.0)), level(0.0)).x;
        }
        else
        {
            _4923 = texA.sample(texASmplr, (_4873 + (_2035 * 3.0)), level(0.0)).x;
        }
        float4 _4925 = float4(_4883, _4895, _4909, _4923) - _700;
        float _4937;
        if (kOther)
        {
            _4937 = texB.sample(texBSmplr, (_4873 + _2045), level(0.0)).x;
        }
        else
        {
            _4937 = texA.sample(texASmplr, (_4873 + _2045), level(0.0)).x;
        }
        float _4951;
        if (kOther)
        {
            _4951 = texB.sample(texBSmplr, ((_4873 + _2045) + _2035), level(0.0)).x;
        }
        else
        {
            _4951 = texA.sample(texASmplr, ((_4873 + _2045) + _2035), level(0.0)).x;
        }
        float _4967;
        if (kOther)
        {
            _4967 = texB.sample(texBSmplr, ((_4873 + _2045) + (_2035 * 2.0)), level(0.0)).x;
        }
        else
        {
            _4967 = texA.sample(texASmplr, ((_4873 + _2045) + (_2035 * 2.0)), level(0.0)).x;
        }
        float _4983;
        if (kOther)
        {
            _4983 = texB.sample(texBSmplr, ((_4873 + _2045) + (_2035 * 3.0)), level(0.0)).x;
        }
        else
        {
            _4983 = texA.sample(texASmplr, ((_4873 + _2045) + (_2035 * 3.0)), level(0.0)).x;
        }
        float4 _4985 = float4(_4937, _4951, _4967, _4983) - _710;
        float4 _5010 = float4(dot(_835, _4925) + dot(_840, _4985), dot(_845, _4925) + dot(_850, _4985), ((((((_4925.x + _4925.y) + _4925.z) + _4925.w) + _4985.x) + _4985.y) + _4985.z) + _4985.w, dot(_4925, _4925) + dot(_4985, _4985));
        float4 _5012 = _5010 + spvSubgroupShuffleXor(_5010, 1u);
        float4 _5013 = spvSubgroupShuffleXor(_5012, 2u);
        float4 _5014 = _5012 + _5013;
        float4 _5015 = spvSubgroupShuffleXor(_5014, 4u);
        float4 _5016 = _5014 + _5015;
        float _5018 = _5016.z;
        float _5022 = _5016.w - ((_5018 * _5018) * 0.015625);
        bool _5023 = _5022 < _5288;
        float _5291 = _5023 ? _5022 : _5288;
        float _5029 = _5016.x;
        float _5032 = _5016.y;
        float2 _5044 = fast::clamp(_2351 - float2((_3810.x * _5029) + (_3810.y * _5032), (_3810.y * _5029) + (_3810.z * _5032)), _2078, _2082);
        float2 _5056 = _2073 + (_5044 * _479);
        float _5066;
        if (kOther)
        {
            _5066 = texB.sample(texBSmplr, _5056, level(0.0)).x;
        }
        else
        {
            _5066 = texA.sample(texASmplr, _5056, level(0.0)).x;
        }
        float _5078;
        if (kOther)
        {
            _5078 = texB.sample(texBSmplr, (_5056 + _2035), level(0.0)).x;
        }
        else
        {
            _5078 = texA.sample(texASmplr, (_5056 + _2035), level(0.0)).x;
        }
        float _5092;
        if (kOther)
        {
            _5092 = texB.sample(texBSmplr, (_5056 + (_2035 * 2.0)), level(0.0)).x;
        }
        else
        {
            _5092 = texA.sample(texASmplr, (_5056 + (_2035 * 2.0)), level(0.0)).x;
        }
        float _5106;
        if (kOther)
        {
            _5106 = texB.sample(texBSmplr, (_5056 + (_2035 * 3.0)), level(0.0)).x;
        }
        else
        {
            _5106 = texA.sample(texASmplr, (_5056 + (_2035 * 3.0)), level(0.0)).x;
        }
        float4 _5108 = float4(_5066, _5078, _5092, _5106) - _700;
        float _5120;
        if (kOther)
        {
            _5120 = texB.sample(texBSmplr, (_5056 + _2045), level(0.0)).x;
        }
        else
        {
            _5120 = texA.sample(texASmplr, (_5056 + _2045), level(0.0)).x;
        }
        float _5134;
        if (kOther)
        {
            _5134 = texB.sample(texBSmplr, ((_5056 + _2045) + _2035), level(0.0)).x;
        }
        else
        {
            _5134 = texA.sample(texASmplr, ((_5056 + _2045) + _2035), level(0.0)).x;
        }
        float _5150;
        if (kOther)
        {
            _5150 = texB.sample(texBSmplr, ((_5056 + _2045) + (_2035 * 2.0)), level(0.0)).x;
        }
        else
        {
            _5150 = texA.sample(texASmplr, ((_5056 + _2045) + (_2035 * 2.0)), level(0.0)).x;
        }
        float _5166;
        if (kOther)
        {
            _5166 = texB.sample(texBSmplr, ((_5056 + _2045) + (_2035 * 3.0)), level(0.0)).x;
        }
        else
        {
            _5166 = texA.sample(texASmplr, ((_5056 + _2045) + (_2035 * 3.0)), level(0.0)).x;
        }
        float4 _5168 = float4(_5120, _5134, _5150, _5166) - _710;
        float4 _5193 = float4(dot(_835, _5108) + dot(_840, _5168), dot(_845, _5108) + dot(_850, _5168), ((((((_5108.x + _5108.y) + _5108.z) + _5108.w) + _5168.x) + _5168.y) + _5168.z) + _5168.w, dot(_5108, _5108) + dot(_5168, _5168));
        float4 _5195 = _5193 + spvSubgroupShuffleXor(_5193, 1u);
        float4 _5196 = spvSubgroupShuffleXor(_5195, 2u);
        float4 _5197 = _5195 + _5196;
        float4 _5198 = spvSubgroupShuffleXor(_5197, 4u);
        float4 _5199 = _5197 + _5198;
        float _5201 = _5199.z;
        float _5205 = _5199.w - ((_5201 * _5201) * 0.015625);
        bool _5206 = _5205 < _5291;
        float2 _5293 = select(select(_5285, _2351, bool2(_5023)), _5044, bool2(_5206));
        float _5294 = _5206 ? _5205 : _5291;
        bool _2359 = _578 && (_5294 > 1024.0);
        bool _2366;
        if (_2359)
        {
            _2366 = dot(_5293, _5293) > 64.0;
        }
        else
        {
            _2366 = _2359;
        }
        float2 _4039;
        float _4049;
        if (simd_any(_2366))
        {
            float2 _2385 = float2(1.0, 0.0) / _477;
            float2 _2389 = float2(-0.0, 1.0) / _477;
            float2 _2416 = _5287 - float2(8.0);
            float2 _2420 = _5287 + float2(8.0);
            float2 _2436 = _607 + (_5287 * _479);
            float _4118;
            if (kOther)
            {
                _4118 = texB.sample(texBSmplr, _2436, level(0.0)).x;
            }
            else
            {
                _4118 = texA.sample(texASmplr, _2436, level(0.0)).x;
            }
            float _4121;
            if (kOther)
            {
                _4121 = texB.sample(texBSmplr, (_2436 + _2385), level(0.0)).x;
            }
            else
            {
                _4121 = texA.sample(texASmplr, (_2436 + _2385), level(0.0)).x;
            }
            float _4123;
            if (kOther)
            {
                _4123 = texB.sample(texBSmplr, (_2436 + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4123 = texA.sample(texASmplr, (_2436 + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4125;
            if (kOther)
            {
                _4125 = texB.sample(texBSmplr, (_2436 + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4125 = texA.sample(texASmplr, (_2436 + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _2508 = float4(_4118, _4121, _4123, _4125) - _700;
            float _4131;
            if (kOther)
            {
                _4131 = texB.sample(texBSmplr, (_2436 + _2389), level(0.0)).x;
            }
            else
            {
                _4131 = texA.sample(texASmplr, (_2436 + _2389), level(0.0)).x;
            }
            float _4135;
            if (kOther)
            {
                _4135 = texB.sample(texBSmplr, ((_2436 + _2389) + _2385), level(0.0)).x;
            }
            else
            {
                _4135 = texA.sample(texASmplr, ((_2436 + _2389) + _2385), level(0.0)).x;
            }
            float _4138;
            if (kOther)
            {
                _4138 = texB.sample(texBSmplr, ((_2436 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4138 = texA.sample(texASmplr, ((_2436 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4141;
            if (kOther)
            {
                _4141 = texB.sample(texBSmplr, ((_2436 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4141 = texA.sample(texASmplr, ((_2436 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _2596 = float4(_4131, _4135, _4138, _4141) - _710;
            float4 _2642 = float4(dot(_835, _2508) + dot(_840, _2596), dot(_845, _2508) + dot(_850, _2596), ((((((_2508.x + _2508.y) + _2508.z) + _2508.w) + _2596.x) + _2596.y) + _2596.z) + _2596.w, dot(_2508, _2508) + dot(_2596, _2596));
            float4 _3459 = _2642 + spvSubgroupShuffleXor(_2642, 1u);
            float4 _3461 = spvSubgroupShuffleXor(_3459, 2u);
            float4 _3463 = _3459 + _3461;
            float4 _3465 = spvSubgroupShuffleXor(_3463, 4u);
            float4 _3467 = _3463 + _3465;
            float _2649 = _3467.z;
            float _2654 = _3467.w - ((_2649 * _2649) * 0.015625);
            float _5295 = (_2654 < 1000000015047466219876688855040.0) ? _2654 : 1000000015047466219876688855040.0;
            float _2666 = _3467.x;
            float _2671 = _3467.y;
            float2 _2689 = fast::clamp(_5287 - float2((_3810.x * _2666) + (_3810.y * _2671), (_3810.y * _2666) + (_3810.z * _2671)), _2416, _2420);
            float2 _4324 = _607 + (_2689 * _479);
            float _4334;
            if (kOther)
            {
                _4334 = texB.sample(texBSmplr, _4324, level(0.0)).x;
            }
            else
            {
                _4334 = texA.sample(texASmplr, _4324, level(0.0)).x;
            }
            float _4346;
            if (kOther)
            {
                _4346 = texB.sample(texBSmplr, (_4324 + _2385), level(0.0)).x;
            }
            else
            {
                _4346 = texA.sample(texASmplr, (_4324 + _2385), level(0.0)).x;
            }
            float _4360;
            if (kOther)
            {
                _4360 = texB.sample(texBSmplr, (_4324 + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4360 = texA.sample(texASmplr, (_4324 + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4374;
            if (kOther)
            {
                _4374 = texB.sample(texBSmplr, (_4324 + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4374 = texA.sample(texASmplr, (_4324 + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _4376 = float4(_4334, _4346, _4360, _4374) - _700;
            float _4388;
            if (kOther)
            {
                _4388 = texB.sample(texBSmplr, (_4324 + _2389), level(0.0)).x;
            }
            else
            {
                _4388 = texA.sample(texASmplr, (_4324 + _2389), level(0.0)).x;
            }
            float _4402;
            if (kOther)
            {
                _4402 = texB.sample(texBSmplr, ((_4324 + _2389) + _2385), level(0.0)).x;
            }
            else
            {
                _4402 = texA.sample(texASmplr, ((_4324 + _2389) + _2385), level(0.0)).x;
            }
            float _4418;
            if (kOther)
            {
                _4418 = texB.sample(texBSmplr, ((_4324 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4418 = texA.sample(texASmplr, ((_4324 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4434;
            if (kOther)
            {
                _4434 = texB.sample(texBSmplr, ((_4324 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4434 = texA.sample(texASmplr, ((_4324 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _4436 = float4(_4388, _4402, _4418, _4434) - _710;
            float4 _4461 = float4(dot(_835, _4376) + dot(_840, _4436), dot(_845, _4376) + dot(_850, _4436), ((((((_4376.x + _4376.y) + _4376.z) + _4376.w) + _4436.x) + _4436.y) + _4436.z) + _4436.w, dot(_4376, _4376) + dot(_4436, _4436));
            float4 _4463 = _4461 + spvSubgroupShuffleXor(_4461, 1u);
            float4 _4464 = spvSubgroupShuffleXor(_4463, 2u);
            float4 _4465 = _4463 + _4464;
            float4 _4466 = spvSubgroupShuffleXor(_4465, 4u);
            float4 _4467 = _4465 + _4466;
            float _4469 = _4467.z;
            float _4473 = _4467.w - ((_4469 * _4469) * 0.015625);
            bool _4474 = _4473 < _5295;
            float _5298 = _4474 ? _4473 : _5295;
            float _4480 = _4467.x;
            float _4483 = _4467.y;
            float2 _4495 = fast::clamp(_2689 - float2((_3810.x * _4480) + (_3810.y * _4483), (_3810.y * _4480) + (_3810.z * _4483)), _2416, _2420);
            float2 _4507 = _607 + (_4495 * _479);
            float _4517;
            if (kOther)
            {
                _4517 = texB.sample(texBSmplr, _4507, level(0.0)).x;
            }
            else
            {
                _4517 = texA.sample(texASmplr, _4507, level(0.0)).x;
            }
            float _4529;
            if (kOther)
            {
                _4529 = texB.sample(texBSmplr, (_4507 + _2385), level(0.0)).x;
            }
            else
            {
                _4529 = texA.sample(texASmplr, (_4507 + _2385), level(0.0)).x;
            }
            float _4543;
            if (kOther)
            {
                _4543 = texB.sample(texBSmplr, (_4507 + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4543 = texA.sample(texASmplr, (_4507 + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4557;
            if (kOther)
            {
                _4557 = texB.sample(texBSmplr, (_4507 + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4557 = texA.sample(texASmplr, (_4507 + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _4559 = float4(_4517, _4529, _4543, _4557) - _700;
            float _4571;
            if (kOther)
            {
                _4571 = texB.sample(texBSmplr, (_4507 + _2389), level(0.0)).x;
            }
            else
            {
                _4571 = texA.sample(texASmplr, (_4507 + _2389), level(0.0)).x;
            }
            float _4585;
            if (kOther)
            {
                _4585 = texB.sample(texBSmplr, ((_4507 + _2389) + _2385), level(0.0)).x;
            }
            else
            {
                _4585 = texA.sample(texASmplr, ((_4507 + _2389) + _2385), level(0.0)).x;
            }
            float _4601;
            if (kOther)
            {
                _4601 = texB.sample(texBSmplr, ((_4507 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4601 = texA.sample(texASmplr, ((_4507 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4617;
            if (kOther)
            {
                _4617 = texB.sample(texBSmplr, ((_4507 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4617 = texA.sample(texASmplr, ((_4507 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _4619 = float4(_4571, _4585, _4601, _4617) - _710;
            float4 _4644 = float4(dot(_835, _4559) + dot(_840, _4619), dot(_845, _4559) + dot(_850, _4619), ((((((_4559.x + _4559.y) + _4559.z) + _4559.w) + _4619.x) + _4619.y) + _4619.z) + _4619.w, dot(_4559, _4559) + dot(_4619, _4619));
            float4 _4646 = _4644 + spvSubgroupShuffleXor(_4644, 1u);
            float4 _4647 = spvSubgroupShuffleXor(_4646, 2u);
            float4 _4648 = _4646 + _4647;
            float4 _4649 = spvSubgroupShuffleXor(_4648, 4u);
            float4 _4650 = _4648 + _4649;
            float _4652 = _4650.z;
            float _4656 = _4650.w - ((_4652 * _4652) * 0.015625);
            bool _4657 = _4656 < _5298;
            float _5301 = _4657 ? _4656 : _5298;
            float _4663 = _4650.x;
            float _4666 = _4650.y;
            float2 _4678 = fast::clamp(_4495 - float2((_3810.x * _4663) + (_3810.y * _4666), (_3810.y * _4663) + (_3810.z * _4666)), _2416, _2420);
            float2 _4690 = _607 + (_4678 * _479);
            float _4700;
            if (kOther)
            {
                _4700 = texB.sample(texBSmplr, _4690, level(0.0)).x;
            }
            else
            {
                _4700 = texA.sample(texASmplr, _4690, level(0.0)).x;
            }
            float _4712;
            if (kOther)
            {
                _4712 = texB.sample(texBSmplr, (_4690 + _2385), level(0.0)).x;
            }
            else
            {
                _4712 = texA.sample(texASmplr, (_4690 + _2385), level(0.0)).x;
            }
            float _4726;
            if (kOther)
            {
                _4726 = texB.sample(texBSmplr, (_4690 + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4726 = texA.sample(texASmplr, (_4690 + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4740;
            if (kOther)
            {
                _4740 = texB.sample(texBSmplr, (_4690 + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4740 = texA.sample(texASmplr, (_4690 + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _4742 = float4(_4700, _4712, _4726, _4740) - _700;
            float _4754;
            if (kOther)
            {
                _4754 = texB.sample(texBSmplr, (_4690 + _2389), level(0.0)).x;
            }
            else
            {
                _4754 = texA.sample(texASmplr, (_4690 + _2389), level(0.0)).x;
            }
            float _4768;
            if (kOther)
            {
                _4768 = texB.sample(texBSmplr, ((_4690 + _2389) + _2385), level(0.0)).x;
            }
            else
            {
                _4768 = texA.sample(texASmplr, ((_4690 + _2389) + _2385), level(0.0)).x;
            }
            float _4784;
            if (kOther)
            {
                _4784 = texB.sample(texBSmplr, ((_4690 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            else
            {
                _4784 = texA.sample(texASmplr, ((_4690 + _2389) + (_2385 * 2.0)), level(0.0)).x;
            }
            float _4800;
            if (kOther)
            {
                _4800 = texB.sample(texBSmplr, ((_4690 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            else
            {
                _4800 = texA.sample(texASmplr, ((_4690 + _2389) + (_2385 * 3.0)), level(0.0)).x;
            }
            float4 _4802 = float4(_4754, _4768, _4784, _4800) - _710;
            float4 _4827 = float4(dot(_835, _4742) + dot(_840, _4802), dot(_845, _4742) + dot(_850, _4802), ((((((_4742.x + _4742.y) + _4742.z) + _4742.w) + _4802.x) + _4802.y) + _4802.z) + _4802.w, dot(_4742, _4742) + dot(_4802, _4802));
            float4 _4829 = _4827 + spvSubgroupShuffleXor(_4827, 1u);
            float4 _4830 = spvSubgroupShuffleXor(_4829, 2u);
            float4 _4831 = _4829 + _4830;
            float4 _4832 = spvSubgroupShuffleXor(_4831, 4u);
            float4 _4833 = _4831 + _4832;
            float _4835 = _4833.z;
            float _4839 = _4833.w - ((_4835 * _4835) * 0.015625);
            bool _4840 = _4839 < _5301;
            float _5304 = _4840 ? _4839 : _5301;
            bool _2700;
            if (_2366)
            {
                _2700 = _5304 < (0.800000011920928955078125 * _5294);
            }
            else
            {
                _2700 = _2366;
            }
            _4049 = _2700 ? _5304 : _5294;
            _4039 = select(_5293, select(select(select(_5287, _2689, bool2(_4474)), _4495, bool2(_4657)), _4678, bool2(_4840)), bool2(_2700));
        }
        else
        {
            _4049 = _5294;
            _4039 = _5293;
        }
        int _2708 = int(gl_LocalInvocationID.x >> uint(3));
        int _2713 = 8;
        int _2719 = (_588 == 0u) ? (-1) : 1;
        bool _2722 = _126 < 4;
        int _2724 = _2722 ? 4 : (-4);
        int _2729 = _153 + _2719;
        bool _2730 = _2729 >= 0;
        bool _2738;
        if (_2730)
        {
            _2738 = _2729 <= 3;
        }
        else
        {
            _2738 = _2730;
        }
        bool _2745;
        if (_2738)
        {
            _2745 = (_2708 + _2719) >= 0;
        }
        else
        {
            _2745 = _2738;
        }
        bool _2753;
        if (_2745)
        {
            _2753 = (_2708 + _2719) < _2713;
        }
        else
        {
            _2753 = _2745;
        }
        bool _2759 = _2722 != (_118 < 4u);
        bool _2766;
        if (_2759)
        {
            _2766 = (_2708 + _2724) >= 0;
        }
        else
        {
            _2766 = _2759;
        }
        bool _2774;
        if (_2766)
        {
            _2774 = (_2708 + _2724) < _2713;
        }
        else
        {
            _2774 = _2766;
        }
        float _2782 = 1.0 / (2.0 + sqrt(fast::max(_4049 * 0.015625, 0.0)));
        float4 _2787 = float4(_4039, _2782, float(_578));
        float4 _2791 = spvSubgroupShuffleXor(_2787, 8u);
        float4 _2795 = spvSubgroupShuffleXor(_2787, 24u);
        zfg_s_lanes[gl_LocalInvocationID.x] = _2787;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float4 _2799 = zfg_s_lanes[gl_LocalInvocationID.x ^ 32u];
        float4 _4053;
        if (!_2753)
        {
            _4053 = float4(_4039, _2782, 0.0);
        }
        else
        {
            _4053 = (((_126 & 1) == 0) == (_588 != 0u)) ? _2791 : _2795;
        }
        float4 _4054;
        if (!_2774)
        {
            _4054 = float4(_4039, _2782, 0.0);
        }
        else
        {
            _4054 = _2799;
        }
        if (!_578)
        {
            break;
        }
        float4 _2863 = float4(_2782, 0.25 / (2.0 + _443), _4053.z * _4053.w, _4054.z * _4054.w);
        for (int _4056 = 0; _4056 < 2; _4056++)
        {
            int2 _2886 = _286 + int2((2 * _589) + _4056, _596);
            bool _2891 = (2 * _2886.x) >= pc.a.x;
            bool _2900;
            if (!_2891)
            {
                _2900 = (2 * _2886.y) >= pc.a.y;
            }
            else
            {
                _2900 = _2891;
            }
            if (_2900)
            {
                continue;
            }
            float4 _4057;
            if (_2905)
            {
                spvImageFence(flowO0);
                _4057 = flowO0.read(uint2(_2886));
            }
            else
            {
                spvImageFence(flowO1);
                _4057 = flowO1.read(uint2(_2886));
            }
            float2 _2924 = _4057.xy * 2.0;
            float2 _2933 = (float2(int2(2) * _2886) + float2(1.0)) * _479;
            float _4063;
            if (kOther)
            {
                _4063 = texB.sample(texBSmplr, (_2933 + (_4039 * _479)), level(0.0)).x;
            }
            else
            {
                _4063 = texA.sample(texASmplr, (_2933 + (_4039 * _479)), level(0.0)).x;
            }
            float _4064;
            if (kOther)
            {
                _4064 = texB.sample(texBSmplr, (_2933 + (_2924 * _479)), level(0.0)).x;
            }
            else
            {
                _4064 = texA.sample(texASmplr, (_2933 + (_2924 * _479)), level(0.0)).x;
            }
            float _4070;
            if (kOther)
            {
                _4070 = texB.sample(texBSmplr, (_2933 + (_4053.xy * _479)), level(0.0)).x;
            }
            else
            {
                _4070 = texA.sample(texASmplr, (_2933 + (_4053.xy * _479)), level(0.0)).x;
            }
            float _4077;
            if (kOther)
            {
                _4077 = texB.sample(texBSmplr, (_2933 + (_4054.xy * _479)), level(0.0)).x;
            }
            else
            {
                _4077 = texA.sample(texASmplr, (_2933 + (_4054.xy * _479)), level(0.0)).x;
            }
            float4 _3030 = fast::max(abs(float4(_4063, _4064, _4070, _4077) - float4(_4057.z)), float4(1.0));
            float4 _3036 = _2863 / (_3030 * _3030);
            float _3039 = _3036.x;
            float _3043 = _3036.y;
            float _3048 = _3036.z;
            float _3054 = _3036.w;
            float2 _3071 = ((((_4039 * _3039) + (_2924 * _3043)) + (_4053.xy * _3048)) + (_4054.xy * _3054)) / float2(((_3039 + _3043) + _3048) + _3054);
            float2 _3074 = _4039 - _3071;
            float2 _3081 = _2924 - _3071;
            float2 _3092 = _4053.xy - _3071;
            float2 _3104 = _4054.xy - _3071;
            float2 _4098;
            if (fast::max(fast::max(dot(_3074, _3074), dot(_3081, _3081)), fast::max(_4053.w * dot(_3092, _3092), _4054.w * dot(_3104, _3104))) > 1.0)
            {
                float _3120 = fast::min(distance(_4039, _2924), 16.0);
                float _3126 = fast::min(distance(_4039, _4053.xy), 16.0);
                float _3132 = fast::min(distance(_4039, _4054.xy), 16.0);
                float _3138 = fast::min(distance(_2924, _4053.xy), 16.0);
                float _3144 = fast::min(distance(_2924, _4054.xy), 16.0);
                float _3151 = fast::min(distance(_4053.xy, _4054.xy), 16.0);
                float _3166 = ((_3039 * _3120) + (_3048 * _3138)) + (_3054 * _3144);
                float _4085;
                if (_4053.w > 0.0)
                {
                    _4085 = ((_3039 * _3126) + (_3043 * _3138)) + (_3054 * _3151);
                }
                else
                {
                    _4085 = 1000000015047466219876688855040.0;
                }
                float _4087;
                if (_4054.w > 0.0)
                {
                    _4087 = ((_3039 * _3132) + (_3043 * _3144)) + (_3048 * _3151);
                }
                else
                {
                    _4087 = 1000000015047466219876688855040.0;
                }
                float _3227 = ((_3043 * _3120) + (_3048 * _3126)) + (_3054 * _3132);
                bool _3231 = _3166 < _3227;
                float _5310 = _3231 ? _3166 : _3227;
                bool _3238 = _4085 < _5310;
                _4098 = select(select(select(_4039, _2924, bool2(_3231)), _4053.xy, bool2(_3238)), _4054.xy, bool2(_4087 < (_3238 ? _4085 : _5310)));
            }
            else
            {
                _4098 = _3071;
            }
            float4 _3258 = float4(_4098 * 0.5, _4057.z, 0.0);
            if (_3259)
            {
                flowO0.write(_3258, uint2(_2886));
            }
            else
            {
                flowO1.write(_3258, uint2(_2886));
            }
        }
        break;
    } while(false);
}

// ---- Stage 5: zfg_cut ----
namespace zfg_ns_5 {
template<typename T, uint Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    
    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }
    
    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }
    
    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }
    
    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

struct CleanBuf
{
    uint4 c_args;
    uint c_count;
    uint c_pad[3];
    uint c_corr[6];
    int c_cut;
    uint c_pad2;
    uint c_words[1];
};
}
kernel void zfg_cut(constant zfg_ns_5::Push& pc [[buffer(0)]], device zfg_ns_5::CleanBuf& _149 [[buffer(1)]], texture2d<float> texB [[texture(0)]], texture2d<float> texA [[texture(1)]], texture2d<float> flowT0 [[texture(2)]], texture2d<float> flowT1 [[texture(3)]], sampler texBSmplr [[sampler(0)]], sampler texASmplr [[sampler(1)]], sampler flowT0Smplr [[sampler(2)]], sampler flowT1Smplr [[sampler(3)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]], uint gl_LocalInvocationIndex [[thread_index_in_threadgroup]])
{
    using namespace zfg_ns_5;

    threadgroup spvUnsafeArray<uint, 64> counts;
    do
    {
        int2 _125 = int2(gl_GlobalInvocationID.xy);
        if (pc.a.z != 0)
        {
            if (any(_125 != int2(0)))
            {
                break;
            }
            bool _158 = (4u * _149.c_corr[2]) >= _149.c_corr[0];
            uint _1041;
            if (_158)
            {
                _1041 = _149.c_corr[2];
            }
            else
            {
                _1041 = 0u;
            }
            uint _171 = _149.c_corr[0] + _1041;
            uint _1042;
            if (_158)
            {
                _1042 = _149.c_corr[3];
            }
            else
            {
                _1042 = 0u;
            }
            bool _194 = (_171 * 64u) > uint(pc.a.x * pc.a.y);
            bool _204;
            if (_194)
            {
                _204 = ((_149.c_corr[1] + _1042) * 1000u) < (490u * _171);
            }
            else
            {
                _204 = _194;
            }
            _149.c_cut = int(_204);
            break;
        }
        int _211 = _125.x;
        bool _215 = _211 < (pc.a.x - 1);
        bool _224;
        if (_215)
        {
            _224 = _125.y < (pc.a.y - 1);
        }
        else
        {
            _224 = _215;
        }
        uint _1024;
        if (_224)
        {
            float _234 = float(pc.a.x) / float(pc.b.y);
            float2 _240 = float2(_125);
            float2 _247 = float2(pc.a.xy);
            float2 _252 = flowT0.sample(flowT0Smplr, ((_240 + float2(0.5)) / _247), level(0.0)).xy * _234;
            float2 _257 = _240 + _252;
            float _259 = _257.x;
            bool _260 = _259 >= 0.0;
            bool _266;
            if (_260)
            {
                _266 = _257.y >= 0.0;
            }
            else
            {
                _266 = _260;
            }
            bool _276;
            if (_266)
            {
                _276 = _259 <= float(pc.a.x - 2);
            }
            else
            {
                _276 = _266;
            }
            bool _286;
            if (_276)
            {
                _286 = _257.y <= float(pc.a.y - 2);
            }
            else
            {
                _286 = _276;
            }
            uint _1026;
            if (_286)
            {
                int _297 = _125.y;
                int2 _656 = int2(pc.a.x, pc.a.y);
                int2 _658 = _656 - int2(1);
                int2 _659 = clamp(_125, int2(0), _658);
                float4 _661 = texA.read(uint2(_659), 0);
                float _662 = _661.x;
                int2 _699 = clamp(int2(_211 + 1, _297), int2(0), _658);
                int2 _739 = clamp(int2(_211, _297 + 1), int2(0), _658);
                float2 _321 = float2(texA.read(uint2(_699), 0).x, texA.read(uint2(_739), 0).x) - float2(_662);
                float _332 = _257.y;
                float2 _763 = float2(_656);
                float2 _837 = _257 + float2(0.5);
                float2 _353 = float2(texB.sample(texBSmplr, ((float2(_259 + 1.0, _332) + float2(0.5)) / _763), level(0.0)).x, texB.sample(texBSmplr, ((float2(_259, _332 + 1.0) + float2(0.5)) / _763), level(0.0)).x) - float2(texB.sample(texBSmplr, (_837 / _763), level(0.0)).x);
                float _357 = dot(_321, _321);
                float _361 = fast::max(_357, dot(_353, _353));
                uint _1030;
                if (_361 > 144.0)
                {
                    float2 _369 = _321 - _353;
                    uint _1023;
                    if (dot(_369, _369) < (0.4900000095367431640625 * _361))
                    {
                        _1023 = (distance(_252, -(flowT1.sample(flowT1Smplr, (_837 / _247), level(0.0)).xy * _234)) < (1.0 + (0.100000001490116119384765625 * length(_252)))) ? 513u : 257u;
                    }
                    else
                    {
                        _1023 = 1u;
                    }
                    float4 _885 = texB.read(uint2(_659), 0);
                    float _886 = _885.x;
                    float2 _441 = float2(texB.read(uint2(_699), 0).x, texB.read(uint2(_739), 0).x) - float2(_886);
                    bool _447 = abs(_662 - _886) < 10.0;
                    bool _467;
                    if (_447)
                    {
                        float2 _452 = _321 - _441;
                        _467 = dot(_452, _452) < (0.0900000035762786865234375 * fast::max(_357, dot(_441, _441)));
                    }
                    else
                    {
                        _467 = _447;
                    }
                    bool _478;
                    if (_467)
                    {
                        _478 = fast::max(_357, dot(_441, _441)) > 144.0;
                    }
                    else
                    {
                        _478 = _467;
                    }
                    uint _1037;
                    if (_478)
                    {
                        _1037 = _1023 << uint(16);
                    }
                    else
                    {
                        _1037 = _1023;
                    }
                    _1030 = _1037;
                }
                else
                {
                    _1030 = 0u;
                }
                _1026 = _1030;
            }
            else
            {
                _1026 = 0u;
            }
            _1024 = _1026;
        }
        else
        {
            _1024 = 0u;
        }
        counts[gl_LocalInvocationIndex] = _1024;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint _1038 = 32u; _1038 != 0u; _1038 = _1038 >> 1u)
        {
            if (gl_LocalInvocationIndex < _1038)
            {
                counts[gl_LocalInvocationIndex] += counts[gl_LocalInvocationIndex + _1038];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        bool _523 = gl_LocalInvocationIndex == 0u;
        bool _529;
        if (_523)
        {
            _529 = counts[0] != 0u;
        }
        else
        {
            _529 = _523;
        }
        if (_529)
        {
            for (int _1039 = 0; _1039 < 4; )
            {
                uint _548 = atomic_fetch_add_explicit((device atomic_uint*)&_149.c_corr[_1039], extract_bits(counts[0], uint(8 * _1039), uint(8)), memory_order_relaxed);
                _1039++;
                continue;
            }
        }
        break;
    } while(false);
}

// ---- Stage 6: zfg_fill ----
namespace zfg_ns_6 {
template <typename ImageT>
void spvImageFence(ImageT img) { img.fence(); }

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};
}
kernel void zfg_fill(constant zfg_ns_6::Push& pc [[buffer(0)]], texture2d<float> flowT0 [[texture(0)]], texture2d<float> flowT1 [[texture(1)]], texture2d<float, access::read_write> flowO1 [[texture(2)]], texture2d<float, access::write> flowO0 [[texture(3)]], sampler flowT0Smplr [[sampler(0)]], sampler flowT1Smplr [[sampler(1)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    using namespace zfg_ns_6;

    do
    {
        int2 _254 = int2(gl_GlobalInvocationID.xy);
        int2 _260 = pc.a.xy - int2(1);
        bool _266 = _254.x > _260.x;
        bool _275;
        if (!_266)
        {
            _275 = _254.y > _260.y;
        }
        else
        {
            _275 = _266;
        }
        if (_275)
        {
            break;
        }
        float4 _284 = flowT0.read(uint2(_254), 0);
        float4 _289 = flowT1.read(uint2(_254), 0);
        float2 _292 = float2(_254);
        float2 _294 = _284.xy;
        float2 _295 = _292 + _294;
        float2 _300 = _289.xy;
        float2 _301 = _292 + _300;
        float2 _1129 = float2(2.0) / float2(_260);
        float2 _1133 = abs((_295 * _1129) - float2(1.0));
        bool _1139 = fast::max(_1133.x, _1133.y) <= 1.0;
        bool _322;
        if (_1139)
        {
            float2 _1147 = float2(pc.a.xy);
            float2 _314 = flowT1.sample(flowT1Smplr, ((_295 * (float2(1.0) / _1147)) + (float2(0.5) / _1147)), level(0.0)).xy + _294;
            _322 = dot(_314, _314) <= fast::max(25.0 / float(pc.a.z * pc.a.z), 0.00999999977648258209228515625 * dot(_294, _294));
        }
        else
        {
            _322 = _1139;
        }
        float2 _1193 = abs((_301 * _1129) - float2(1.0));
        bool _1199 = fast::max(_1193.x, _1193.y) <= 1.0;
        bool _343;
        if (_1199)
        {
            float2 _1207 = float2(pc.a.xy);
            float2 _335 = flowT0.sample(flowT0Smplr, ((_301 * (float2(1.0) / _1207)) + (float2(0.5) / _1207)), level(0.0)).xy + _300;
            _343 = dot(_335, _335) <= fast::max(25.0 / float(pc.a.z * pc.a.z), 0.00999999977648258209228515625 * dot(_300, _300));
        }
        else
        {
            _343 = _1199;
        }
        float3 _351 = float3(_284.xy, float(_322));
        float3 _359 = float3(_289.xy, float(_343));
        bool _365 = (!_322) && (!_343);
        bool _3500;
        float3 _3580;
        float3 _3622;
        if (_322 != _343)
        {
            float2 _3484;
            if (_322)
            {
                _3484 = -_294;
            }
            else
            {
                _3484 = -_300;
            }
            float2 _388 = _292 + _3484;
            float2 _1253 = abs((_388 * _1129) - float2(1.0));
            float _1258 = fast::max(_1253.x, _1253.y);
            bool _393 = (isunordered(_1258, 1.0) || _1258 > 1.0);
            bool _3488;
            float2 _3491;
            float _3495;
            if (!_393)
            {
                float4 _3485;
                if (_322)
                {
                    float2 _1267 = float2(pc.a.xy);
                    _3485 = flowT0.sample(flowT0Smplr, ((_388 * (float2(1.0) / _1267)) + (float2(0.5) / _1267)), level(0.0));
                }
                else
                {
                    float2 _1286 = float2(pc.a.xy);
                    _3485 = flowT1.sample(flowT1Smplr, ((_388 * (float2(1.0) / _1286)) + (float2(0.5) / _1286)), level(0.0));
                }
                float2 _416 = _3485.xy + _3484;
                float _1302 = dot(_416, _416);
                float _1316 = fast::max(25.0 / float(pc.a.z * pc.a.z), 0.00999999977648258209228515625 * dot(_3484, _3484));
                bool _425 = _1302 > _1316;
                bool _427 = !_425;
                bool _3490;
                if (_427)
                {
                    float _3487;
                    if (_322)
                    {
                        _3487 = _289.z;
                    }
                    else
                    {
                        _3487 = _284.z;
                    }
                    _3490 = abs(_3485.z - _3487) <= 10.0;
                }
                else
                {
                    _3490 = _425;
                }
                float2 _3492;
                if (_1302 <= (16.0 * _1316))
                {
                    _3492 = -_3485.xy;
                }
                else
                {
                    _3492 = _3484;
                }
                _3495 = float(_427);
                _3491 = _3492;
                _3488 = _3490;
            }
            else
            {
                _3495 = 0.0;
                _3491 = _3484;
                _3488 = _393;
            }
            bool _457 = !_3488;
            float3 _3581;
            float3 _3623;
            if (_457)
            {
                _3623 = _359;
                _3581 = _351;
            }
            else
            {
                float3 _3588;
                float3 _3630;
                if (_322)
                {
                    _3630 = float3(_3491, _3495);
                    _3588 = _351;
                }
                else
                {
                    _3630 = _359;
                    _3588 = float3(_3491, _3495);
                }
                _3623 = _3630;
                _3581 = _3588;
            }
            _3622 = _3623;
            _3580 = _3581;
            _3500 = _457 ? true : _365;
        }
        else
        {
            _3622 = _359;
            _3580 = _351;
            _3500 = _365;
        }
        float3 _3579;
        float3 _3621;
        if (_3500)
        {
            float2 _1380 = float2(pc.a.xy);
            float2 _1382 = float2(1.0) / _1380;
            float2 _1389 = float2(0.5) / _1380;
            float2 _1390 = ((_292 + float2(0.0, -1.0)) * _1382) + _1389;
            float4 _1391 = flowT0.sample(flowT0Smplr, _1390, level(0.0));
            float _1351 = _1391.z;
            float2 _1444 = ((_292 + float2(-1.0, 1.0)) * _1382) + _1389;
            float4 _1445 = flowT0.sample(flowT0Smplr, _1444, level(0.0));
            float _1405 = _1445.z;
            float2 _1498 = ((_292 + float2(1.0)) * _1382) + _1389;
            float4 _1499 = flowT0.sample(flowT0Smplr, _1498, level(0.0));
            float _1459 = _1499.z;
            float4 _1555 = flowT1.sample(flowT1Smplr, _1390, level(0.0));
            float _1530 = _1555.z;
            float4 _1609 = flowT1.sample(flowT1Smplr, _1444, level(0.0));
            float _1584 = _1609.z;
            float4 _1663 = flowT1.sample(flowT1Smplr, _1498, level(0.0));
            float _1638 = _1663.z;
            float2 _503 = _294 + _300;
            float _1696 = 25.0 / float(pc.a.z * pc.a.z);
            float _1699 = dot(_294, _294);
            float _3550;
            float2 _3556;
            if (dot(_503, _503) <= (16.0 * fast::max(_1696, 0.00999999977648258209228515625 * _1699)))
            {
                float _3534;
                if (_1139)
                {
                    _3534 = ((fast::min(abs(_1351 - flowT1.sample(flowT1Smplr, (((_295 + float2(0.0, -1.0)) * _1382) + _1389), level(0.0)).z), 60.0) + fast::min(abs(_1405 - flowT1.sample(flowT1Smplr, (((_295 + float2(-1.0, 1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) + fast::min(abs(_1459 - flowT1.sample(flowT1Smplr, (((_295 + float2(1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) * 0.27777779102325439453125;
                }
                else
                {
                    _3534 = 1000.0;
                }
                float _3538;
                if (_1199)
                {
                    _3538 = ((fast::min(abs(_1530 - flowT0.sample(flowT0Smplr, (((_301 + float2(0.0, -1.0)) * _1382) + _1389), level(0.0)).z), 60.0) + fast::min(abs(_1584 - flowT0.sample(flowT0Smplr, (((_301 + float2(-1.0, 1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) + fast::min(abs(_1638 - flowT0.sample(flowT0Smplr, (((_301 + float2(1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) * 0.27777779102325439453125;
                }
                else
                {
                    _3538 = 1000.0;
                }
                bool _547 = _3534 < 30.0;
                float _3810 = _547 ? _3534 : 30.0;
                bool _555 = _3538 < _3810;
                float2 _3557;
                if (_555)
                {
                    _3557 = -_300;
                }
                else
                {
                    _3557 = select(float2(0.0), _294, bool2(_547));
                }
                _3556 = _3557;
                _3550 = _555 ? _3538 : _3810;
            }
            else
            {
                float _3552;
                float2 _3567;
                if (pc.c.z != 0)
                {
                    spvImageFence(flowO1);
                    float2 _576 = flowO1.read(uint2(_254)).xy;
                    float _588 = dot(_300, _300);
                    bool _594 = _1699 < (0.25 * _588);
                    bool _604 = dot(_576, _576) < 9.0;
                    bool _610;
                    if (_604)
                    {
                        _610 = _594 || (_588 < (0.25 * _1699));
                    }
                    else
                    {
                        _610 = _604;
                    }
                    bool _619;
                    if (_610)
                    {
                        float2 _2203 = abs(((_594 ? _295 : _301) * _1129) - float2(1.0));
                        _619 = fast::max(_2203.x, _2203.y) <= 1.0;
                    }
                    else
                    {
                        _619 = _610;
                    }
                    float _3553;
                    float2 _3568;
                    if (_619)
                    {
                        float2 _3515;
                        if (_594)
                        {
                            _3515 = _294;
                        }
                        else
                        {
                            _3515 = -_300;
                        }
                        float2 _638 = _292 + _3515;
                        float2 _647 = _292 - _3515;
                        float _654 = 0.5 * fast::max(((fast::min(abs(_1351 - flowT1.sample(flowT1Smplr, (((_638 + float2(0.0, -1.0)) * _1382) + _1389), level(0.0)).z), 60.0) + fast::min(abs(_1405 - flowT1.sample(flowT1Smplr, (((_638 + float2(-1.0, 1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) + fast::min(abs(_1459 - flowT1.sample(flowT1Smplr, (((_638 + float2(1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) * 0.27777779102325439453125, ((fast::min(abs(_1530 - flowT0.sample(flowT0Smplr, (((_647 + float2(0.0, -1.0)) * _1382) + _1389), level(0.0)).z), 60.0) + fast::min(abs(_1584 - flowT0.sample(flowT0Smplr, (((_647 + float2(-1.0, 1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) + fast::min(abs(_1638 - flowT0.sample(flowT0Smplr, (((_647 + float2(1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) * 0.27777779102325439453125);
                        bool _657 = _654 < 30.0;
                        _3568 = select(float2(0.0), _3515, bool2(_657));
                        _3553 = _657 ? _654 : 30.0;
                    }
                    else
                    {
                        _3568 = float2(0.0);
                        _3553 = 30.0;
                    }
                    _3567 = _3568;
                    _3552 = _3553;
                }
                else
                {
                    _3567 = float2(0.0);
                    _3552 = 30.0;
                }
                _3556 = _3567;
                _3550 = _3552;
            }
            float _3549;
            float2 _3555;
            float2 _3679;
            _3679 = float2(10000.0);
            _3555 = _3556;
            _3549 = _3550;
            float _3747;
            float2 _3749;
            float2 _3788;
            for (int _3548 = 0; _3548 < 2; _3679 = _3788, _3555 = _3749, _3549 = _3747, _3548++)
            {
                int2 _678 = _254 + int2((_3548 == 0) ? 7 : (-7), 0);
                float2 _680 = float2(_678);
                float2 _2667 = abs((_680 * _1129) - float2(1.0));
                float _2672 = fast::max(_2667.x, _2667.y);
                if ((isunordered(_2672, 1.0) || _2672 > 1.0))
                {
                    _3788 = _3679;
                    _3749 = _3555;
                    _3747 = _3549;
                    continue;
                }
                float2 _692 = flowT0.read(uint2(_678), 0).xy;
                float2 _697 = _680 + _692;
                float2 _2689 = abs((_697 * _1129) - float2(1.0));
                bool _2695 = fast::max(_2689.x, _2689.y) <= 1.0;
                bool _717;
                if (_2695)
                {
                    float2 _710 = flowT1.sample(flowT1Smplr, ((_697 * _1382) + _1389), level(0.0)).xy + _692;
                    _717 = dot(_710, _710) <= fast::max(_1696, 0.00999999977648258209228515625 * dot(_692, _692));
                }
                else
                {
                    _717 = _2695;
                }
                bool _719 = !_717;
                bool _3674;
                float2 _3675;
                if (_719)
                {
                    float2 _726 = flowT1.read(uint2(_678), 0).xy;
                    float2 _730 = _680 + _726;
                    float2 _2749 = abs((_730 * _1129) - float2(1.0));
                    bool _2755 = fast::max(_2749.x, _2749.y) <= 1.0;
                    bool _748;
                    if (_2755)
                    {
                        float2 _741 = flowT0.sample(flowT0Smplr, ((_730 * _1382) + _1389), level(0.0)).xy + _726;
                        _748 = dot(_741, _741) <= fast::max(_1696, 0.00999999977648258209228515625 * dot(_726, _726));
                    }
                    else
                    {
                        _748 = _2755;
                    }
                    _3675 = -_726;
                    _3674 = _748;
                }
                else
                {
                    _3675 = _692;
                    _3674 = _717;
                }
                bool _766;
                if (_3674)
                {
                    float2 _758 = _3675 - _3679;
                    _766 = dot(_758, _758) <= (0.25 * fast::max(_1696, 0.00999999977648258209228515625 * dot(_3675, _3675)));
                }
                else
                {
                    _766 = !_3674;
                }
                if (_766)
                {
                    _3788 = _3679;
                    _3749 = _3555;
                    _3747 = _3549;
                    continue;
                }
                float _3715;
                if (_719)
                {
                    float2 _779 = _292 - _3675;
                    _3715 = ((fast::min(abs(_1530 - flowT0.sample(flowT0Smplr, (((_779 + float2(0.0, -1.0)) * _1382) + _1389), level(0.0)).z), 60.0) + fast::min(abs(_1584 - flowT0.sample(flowT0Smplr, (((_779 + float2(-1.0, 1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) + fast::min(abs(_1638 - flowT0.sample(flowT0Smplr, (((_779 + float2(1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) * 0.27777779102325439453125;
                }
                else
                {
                    float2 _789 = _292 + _3675;
                    _3715 = ((fast::min(abs(_1351 - flowT1.sample(flowT1Smplr, (((_789 + float2(0.0, -1.0)) * _1382) + _1389), level(0.0)).z), 60.0) + fast::min(abs(_1405 - flowT1.sample(flowT1Smplr, (((_789 + float2(-1.0, 1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) + fast::min(abs(_1459 - flowT1.sample(flowT1Smplr, (((_789 + float2(1.0)) * _1382) + _1389), level(0.0)).z), 60.0)) * 0.27777779102325439453125;
                }
                bool _798 = _3715 < _3549;
                _3788 = _3675;
                _3749 = select(_3555, _3675, bool2(_798));
                _3747 = _798 ? _3715 : _3549;
            }
            float3 _3589;
            float3 _3631;
            if (_3549 < 30.0)
            {
                _3631 = float3(-_3555, 1.0);
                _3589 = float3(_3555, 1.0);
            }
            else
            {
                _3631 = _3622;
                _3589 = _3580;
            }
            _3621 = _3631;
            _3579 = _3589;
        }
        else
        {
            _3621 = _3622;
            _3579 = _3580;
        }
        float3 _3665;
        if (_3579.z > 0.5)
        {
            float3 _3666;
            if (any(_3579.xy != _294))
            {
                float3 _3452 = _3579;
                _3452.z = 0.75;
                _3666 = _3452;
            }
            else
            {
                float2 _3262 = float2(pc.a.xy);
                float2 _3264 = float2(1.0) / _3262;
                float2 _3271 = float2(0.5) / _3262;
                float2 _849 = abs(flowT0.sample(flowT0Smplr, (((_292 + float2(1.0, 0.0)) * _3264) + _3271), level(0.0)).xy - _3579.xy);
                float2 _867 = abs(flowT0.sample(flowT0Smplr, (((_292 + float2(-1.0, 0.0)) * _3264) + _3271), level(0.0)).xy - _3579.xy);
                float2 _885 = abs(flowT0.sample(flowT0Smplr, (((_292 + float2(0.0, 1.0)) * _3264) + _3271), level(0.0)).xy - _3579.xy);
                float2 _902 = abs(flowT0.sample(flowT0Smplr, (((_292 + float2(0.0, -1.0)) * _3264) + _3271), level(0.0)).xy - _3579.xy);
                float3 _3667;
                if (fast::max(fast::max(fast::max(fast::max(0.0, fast::max(_849.x, _849.y)), fast::max(_867.x, _867.y)), fast::max(_885.x, _885.y)), fast::max(_902.x, _902.y)) > (1.0 + (0.02999999932944774627685546875 * fast::max(abs(_3579.x), abs(_3579.y)))))
                {
                    float3 _3464 = _3579;
                    _3464.z = 0.75;
                    _3667 = _3464;
                }
                else
                {
                    _3667 = _3579;
                }
                _3666 = _3667;
            }
            _3665 = _3666;
        }
        else
        {
            _3665 = _3579;
        }
        float3 _3670;
        if (_3621.z > 0.5)
        {
            float3 _3671;
            if (any(_3621.xy != _300))
            {
                float3 _3467 = _3621;
                _3467.z = 0.75;
                _3671 = _3467;
            }
            else
            {
                float2 _3338 = float2(pc.a.xy);
                float2 _3340 = float2(1.0) / _3338;
                float2 _3347 = float2(0.5) / _3338;
                float2 _953 = abs(flowT1.sample(flowT1Smplr, (((_292 + float2(1.0, 0.0)) * _3340) + _3347), level(0.0)).xy - _3621.xy);
                float2 _970 = abs(flowT1.sample(flowT1Smplr, (((_292 + float2(-1.0, 0.0)) * _3340) + _3347), level(0.0)).xy - _3621.xy);
                float2 _987 = abs(flowT1.sample(flowT1Smplr, (((_292 + float2(0.0, 1.0)) * _3340) + _3347), level(0.0)).xy - _3621.xy);
                float2 _1004 = abs(flowT1.sample(flowT1Smplr, (((_292 + float2(0.0, -1.0)) * _3340) + _3347), level(0.0)).xy - _3621.xy);
                float3 _3672;
                if (fast::max(fast::max(fast::max(fast::max(0.0, fast::max(_953.x, _953.y)), fast::max(_970.x, _970.y)), fast::max(_987.x, _987.y)), fast::max(_1004.x, _1004.y)) > (1.0 + (0.02999999932944774627685546875 * fast::max(abs(_3621.x), abs(_3621.y)))))
                {
                    float3 _3479 = _3621;
                    _3479.z = 0.75;
                    _3672 = _3479;
                }
                else
                {
                    _3672 = _3621;
                }
                _3671 = _3672;
            }
            _3670 = _3671;
        }
        else
        {
            _3670 = _3621;
        }
        flowO0.write(float4(_3665.xy, _284.z, _3665.z), uint2(_254));
        flowO1.write(float4(_3670.xy, _289.z, _3670.z), uint2(_254));
        break;
    } while(false);
}

// ---- Stage 7: zfg_vote ----
namespace zfg_ns_7 {
struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

struct DensBuf
{
    float dens[1];
};
}
kernel void zfg_vote(constant zfg_ns_7::Push& pc [[buffer(0)]], device zfg_ns_7::DensBuf& _1109 [[buffer(1)]], texture2d<float> texA [[texture(0)]], texture2d<float> texB [[texture(1)]], texture2d<float> flowT0 [[texture(2)]], texture2d<float> flowT1 [[texture(3)]], texture2d<float, access::write> flowO0 [[texture(4)]], texture2d<float, access::write> flowO1 [[texture(5)]], sampler texASmplr [[sampler(0)]], sampler texBSmplr [[sampler(1)]], sampler flowT0Smplr [[sampler(2)]], sampler flowT1Smplr [[sampler(3)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    using namespace zfg_ns_7;

    do
    {
        int2 _1266 = int2(gl_GlobalInvocationID.xy);
        int _1268 = _1266.x;
        bool _1271 = _1268 >= pc.a.x;
        bool _1280;
        if (!_1271)
        {
            _1280 = _1266.y >= pc.a.y;
        }
        else
        {
            _1280 = _1271;
        }
        if (_1280)
        {
            break;
        }
        float4 _1289 = flowT0.read(uint2(_1266), 0);
        float4 _1295 = flowT1.read(uint2(_1266), 0);
        bool _1300 = pc.c.x != 0;
        float _4413;
        if (pc.c.w != 0)
        {
            float4 _1309 = _1300 ? _1295 : _1289;
            float4 _1313 = _1300 ? _1289 : _1295;
            float2 _2640 = float2(1.0) / float2(int2(texA.get_width(), texA.get_height()));
            int _2644 = pc.a.z / 2;
            float2 _2647 = float2(_1266 * int2(_2644));
            float2 _2651 = _2647 * _2640;
            float4 _2652 = texA.gather(texASmplr, _2651, int2(0), component::x);
            float2 _2657 = (_2647 + float2(2.0, 0.0)) * _2640;
            float4 _2658 = texA.gather(texASmplr, _2657, int2(0), component::x);
            float2 _2663 = (_2647 + float2(0.0, 2.0)) * _2640;
            float4 _2664 = texA.gather(texASmplr, _2663, int2(0), component::x);
            float2 _2669 = (_2647 + float2(2.0)) * _2640;
            float4 _2670 = texA.gather(texASmplr, _2669, int2(0), component::x);
            float4 _2723 = float4(_2652.wz, _2658.wz);
            float4 _2724 = float4(_2652.xy, _2658.xy);
            float4 _2725 = float4(_2664.wz, _2670.wz);
            float4 _2726 = float4(_2664.xy, _2670.xy);
            float4 _2732 = texB.gather(texBSmplr, _2651, int2(0), component::x);
            float4 _2738 = texB.gather(texBSmplr, _2657, int2(0), component::x);
            float4 _2744 = texB.gather(texBSmplr, _2663, int2(0), component::x);
            float4 _2750 = texB.gather(texBSmplr, _2669, int2(0), component::x);
            float4 _2803 = float4(_2732.wz, _2738.wz);
            float4 _2804 = float4(_2732.xy, _2738.xy);
            float4 _2805 = float4(_2744.wz, _2750.wz);
            float4 _2806 = float4(_2744.xy, _2750.xy);
            float3 _2814 = _2723.yzw - _2723.xyz;
            float3 _2821 = _2724.yzw - _2724.xyz;
            float3 _2828 = _2725.yzw - _2725.xyz;
            float3 _2835 = _2726.yzw - _2726.xyz;
            float3 _2857 = _2803.yzw - _2803.xyz;
            float3 _2864 = _2804.yzw - _2804.xyz;
            float3 _2871 = _2805.yzw - _2805.xyz;
            float3 _2878 = _2806.yzw - _2806.xyz;
            float _2895 = _2814.x;
            float4 _2912 = abs(_2724 - _2723);
            float _2915 = _2857.x;
            float4 _2932 = abs(_2804 - _2803);
            float4 _2934 = fast::min(fast::max(fast::max(abs(float4(_2895, _2895, _2814.yz)), abs(float4(_2895, _2814.yzz))), _2912), fast::max(fast::max(abs(float4(_2915, _2915, _2857.yz)), abs(float4(_2915, _2857.yzz))), _2932));
            float4 _2948 = _2934 * 0.300000011920928955078125;
            float4 _2952 = float4(_2934 > float4(25.0)) * float4(abs(_2723 - _2803) < fast::min(_2948, float4(30.0)));
            float _2955 = _2821.x;
            float4 _2974 = abs(_2725 - _2724);
            float _2978 = _2864.x;
            float4 _2997 = abs(_2805 - _2804);
            float4 _3000 = fast::min(fast::max(fast::max(abs(float4(_2955, _2955, _2821.yz)), abs(float4(_2955, _2821.yzz))), fast::max(_2912, _2974)), fast::max(fast::max(abs(float4(_2978, _2978, _2864.yz)), abs(float4(_2978, _2864.yzz))), fast::max(_2932, _2997)));
            float4 _3014 = _3000 * 0.300000011920928955078125;
            float4 _3018 = float4(_3000 > float4(25.0)) * float4(abs(_2724 - _2804) < fast::min(_3014, float4(30.0)));
            float _3021 = _2828.x;
            float4 _3040 = abs(_2726 - _2725);
            float _3044 = _2871.x;
            float4 _3063 = abs(_2806 - _2805);
            float4 _3066 = fast::min(fast::max(fast::max(abs(float4(_3021, _3021, _2828.yz)), abs(float4(_3021, _2828.yzz))), fast::max(_2974, _3040)), fast::max(fast::max(abs(float4(_3044, _3044, _2871.yz)), abs(float4(_3044, _2871.yzz))), fast::max(_2997, _3063)));
            float4 _3080 = _3066 * 0.300000011920928955078125;
            float4 _3084 = float4(_3066 > float4(25.0)) * float4(abs(_2725 - _2805) < fast::min(_3080, float4(30.0)));
            float _3087 = _2835.x;
            float _3107 = _2878.x;
            float4 _3126 = fast::min(fast::max(fast::max(abs(float4(_3087, _3087, _2835.yz)), abs(float4(_3087, _2835.yzz))), _3040), fast::max(fast::max(abs(float4(_3107, _3107, _2878.yz)), abs(float4(_3107, _2878.yzz))), _3063));
            float4 _3140 = _3126 * 0.300000011920928955078125;
            float4 _3144 = float4(_3126 > float4(25.0)) * float4(abs(_2726 - _2806) < fast::min(_3140, float4(30.0)));
            float _3157 = dot(((_2952 + _3018) + _3084) + _3144, float4(1.0));
            float _3161 = float(pc.a.z);
            float2 _3163 = _1309.xy;
            float _3165 = _3161 * length(_3163);
            float2 _3170 = _1313.xy;
            float _3172 = _3161 * length(_3170);
            bool _3174 = _3157 > 0.0;
            bool _3181;
            if (_3174)
            {
                _3181 = fast::max(_3165, _3172) > 3.0;
            }
            else
            {
                _3181 = _3174;
            }
            float _4407;
            if (_3181)
            {
                float _3190 = float(_2644);
                float2 _3193 = _2647 + round(_3163 * _3190);
                float4 _3196 = texB.gather(texBSmplr, (_3193 * _2640), int2(0), component::x);
                float4 _3211 = texB.gather(texBSmplr, ((_3193 + float2(2.0, 0.0)) * _2640), int2(0), component::x);
                float4 _3226 = texB.gather(texBSmplr, ((_3193 + float2(0.0, 2.0)) * _2640), int2(0), component::x);
                float4 _3241 = texB.gather(texBSmplr, ((_3193 + float2(2.0)) * _2640), int2(0), component::x);
                float2 _3309 = _2647 + round(_3170 * _3190);
                float4 _3312 = texA.gather(texASmplr, (_3309 * _2640), int2(0), component::x);
                float4 _3327 = texA.gather(texASmplr, ((_3309 + float2(2.0, 0.0)) * _2640), int2(0), component::x);
                float4 _3342 = texA.gather(texASmplr, ((_3309 + float2(0.0, 2.0)) * _2640), int2(0), component::x);
                float4 _3357 = texA.gather(texASmplr, ((_3309 + float2(2.0)) * _2640), int2(0), component::x);
                float _3417 = float(_3165 > 3.0);
                float _3420 = float(_3172 > 3.0);
                float4 _3433 = fast::max(_2948, float4(6.0));
                float4 _3470 = fast::max(_3014, float4(6.0));
                float4 _3507 = fast::max(_3080, float4(6.0));
                float4 _3544 = fast::max(_3140, float4(6.0));
                float _3568 = ((dot(_2952 * (float4(1.0) - fast::max(float4(abs(_2723 - float4(_3196.wz, _3211.wz)) < _3433) * _3417, float4(abs(_2803 - float4(_3312.wz, _3327.wz)) < _3433) * _3420)), float4(1.0)) + dot(_3018 * (float4(1.0) - fast::max(float4(abs(_2724 - float4(_3196.xy, _3211.xy)) < _3470) * _3417, float4(abs(_2804 - float4(_3312.xy, _3327.xy)) < _3470) * _3420)), float4(1.0))) + dot(_3084 * (float4(1.0) - fast::max(float4(abs(_2725 - float4(_3226.wz, _3241.wz)) < _3507) * _3417, float4(abs(_2805 - float4(_3342.wz, _3357.wz)) < _3507) * _3420)), float4(1.0))) + dot(_3144 * (float4(1.0) - fast::max(float4(abs(_2726 - float4(_3226.xy, _3241.xy)) < _3544) * _3417, float4(abs(_2806 - float4(_3342.xy, _3357.xy)) < _3544) * _3420)), float4(1.0));
                _4407 = _3568;
            }
            else
            {
                _4407 = _3157;
            }
            bool _3571 = _3157 >= 8.0;
            bool _3578;
            if (_3571)
            {
                _3578 = _4407 <= (0.25 * _3157);
            }
            else
            {
                _3578 = _3571;
            }
            float _4410;
            if (_3578)
            {
                _4410 = _1109.dens[(_1266.y * pc.a.x) + _1268];
            }
            else
            {
                _4410 = (0.75 * _1109.dens[(_1266.y * pc.a.x) + _1268]) + fast::min(_4407, 8.0);
            }
            _1109.dens[(_1266.y * pc.a.x) + _1268] = _4410;
            float _3630 = fast::clamp(3.5 * fast::max(_3165, _3172), 2.0, 10.0) * ((fast::min(_1309.w, _1313.w) > 0.9900000095367431640625) ? 2.7000000476837158203125 : 1.0);
            float _4412;
            if (((_4407 > 0.0) || _3578) && (_4410 >= _3630))
            {
                _4412 = 2.0;
            }
            else
            {
                _4412 = fast::min((2.0 * _4410) / _3630, 1.0);
            }
            _4413 = _4412;
        }
        else
        {
            _4413 = 0.0;
        }
        float _1322 = _1289.w;
        bool _1323 = _1322 > 0.9900000095367431640625;
        bool _1335;
        if (!_1323)
        {
            bool _1328 = _4413 > 1.0;
            bool _1334;
            if (_1328)
            {
                bool _3652 = _1322 >= 0.5;
                bool _3661;
                if (_3652)
                {
                    float2 _3655 = _1289.xy;
                    _3661 = dot(_3655, _3655) <= 1.0;
                }
                else
                {
                    _3661 = _3652;
                }
                _1334 = _3661;
            }
            else
            {
                _1334 = _1328;
            }
            _1335 = _1334;
        }
        else
        {
            _1335 = _1323;
        }
        if (_1335)
        {
            flowO0.write(float4(_1289.xy, _4413, _1322), uint2(_1266));
        }
        else
        {
            int2 _1364 = pc.a.xy - int2(1);
            float4 _1367 = flowT0.read(uint2(clamp(_1266 + int2(-2), int2(0), _1364)), 0);
            float4 _1380 = flowT0.read(uint2(clamp(_1266 + int2(0, -2), int2(0), _1364)), 0);
            float4 _1393 = flowT0.read(uint2(clamp(_1266 + int2(2, -2), int2(0), _1364)), 0);
            float4 _1406 = flowT0.read(uint2(clamp(_1266 + int2(-2, 0), int2(0), _1364)), 0);
            float4 _1419 = flowT0.read(uint2(clamp(_1266 + int2(2, 0), int2(0), _1364)), 0);
            float4 _1432 = flowT0.read(uint2(clamp(_1266 + int2(-2, 2), int2(0), _1364)), 0);
            float4 _1445 = flowT0.read(uint2(clamp(_1266 + int2(0, 2), int2(0), _1364)), 0);
            float4 _1458 = flowT0.read(uint2(clamp(_1266 + int2(2), int2(0), _1364)), 0);
            bool _1461 = _1322 > 0.5;
            bool _1492;
            if (_1461)
            {
                float2 _1466 = _1289.xy;
                float2 _3735 = _1380.xy - _1466;
                float2 _3743 = _1445.xy - _1466;
                float2 _3751 = _1406.xy - _1466;
                float2 _3759 = _1419.xy - _1466;
                float2 _3767 = _1367.xy - _1466;
                float2 _3775 = _1458.xy - _1466;
                float2 _3783 = _1393.xy - _1466;
                float2 _3791 = _1432.xy - _1466;
                _1492 = fast::min(fast::min(fast::max(dot(_3735, _3735), dot(_3743, _3743)), fast::max(dot(_3751, _3751), dot(_3759, _3759))), fast::min(fast::max(dot(_3767, _3767), dot(_3775, _3775)), fast::max(dot(_3783, _3783), dot(_3791, _3791)))) <= fast::max(9.0 / float(pc.a.z * pc.a.z), 0.00999999977648258209228515625 * dot(_1466, _1466));
            }
            else
            {
                _1492 = _1461;
            }
            if (_1492)
            {
                flowO0.write(float4(_1289.xy, _4413, _1322), uint2(_1266));
            }
            else
            {
                float2 _1508 = _1367.xy;
                float2 _1511 = _1380.xy;
                float2 _1514 = _1393.xy;
                float2 _1517 = _1406.xy;
                float2 _1520 = _1289.xy;
                float2 _1523 = _1419.xy;
                float2 _1526 = _1432.xy;
                float2 _1529 = _1445.xy;
                float2 _1532 = _1458.xy;
                float2 _1536 = fast::min(_1511, _1514);
                float2 _1539 = fast::max(_1511, _1514);
                float2 _1543 = fast::min(_1520, _1523);
                float2 _1546 = fast::max(_1520, _1523);
                float2 _1550 = fast::min(_1529, _1532);
                float2 _1553 = fast::max(_1529, _1532);
                float2 _1560 = fast::max(_1508, _1536);
                float2 _1567 = fast::max(_1517, _1543);
                float2 _1574 = fast::max(_1526, _1550);
                float2 _1585 = fast::min(_1567, _1546);
                float2 _1592 = fast::min(_1574, _1553);
                float2 _1618 = fast::min(fast::max(_1560, _1539), fast::min(fast::max(_1567, _1546), fast::max(_1574, _1553)));
                float2 _1621 = fast::min(fast::max(fast::min(_1560, _1539), fast::min(_1585, _1592)), fast::max(_1585, _1592));
                float2 _1634 = fast::min(fast::max(fast::max(fast::max(fast::min(_1508, _1536), fast::min(_1517, _1543)), fast::min(_1526, _1550)), fast::min(_1621, _1618)), fast::max(_1621, _1618));
                float2 _3799 = _1520 - _1634;
                float _1643 = 0.999000012874603271484375 * dot(_3799, _3799);
                float2 _3807 = _1508 - _1634;
                float _3810 = dot(_3807, _3807);
                bool _1656 = _3810 < _1643;
                float _4536 = _1656 ? _3810 : _1643;
                float2 _3815 = _1511 - _1634;
                float _3818 = dot(_3815, _3815);
                bool _1671 = _3818 < _4536;
                float _4539 = _1671 ? _3818 : _4536;
                float2 _3823 = _1514 - _1634;
                float _3826 = dot(_3823, _3823);
                bool _1686 = _3826 < _4539;
                float _4542 = _1686 ? _3826 : _4539;
                float2 _3831 = _1517 - _1634;
                float _3834 = dot(_3831, _3831);
                bool _1701 = _3834 < _4542;
                float _4545 = _1701 ? _3834 : _4542;
                float2 _3839 = _1523 - _1634;
                float _3842 = dot(_3839, _3839);
                bool _1716 = _3842 < _4545;
                float _4548 = _1716 ? _3842 : _4545;
                float2 _3847 = _1526 - _1634;
                float _3850 = dot(_3847, _3847);
                bool _1731 = _3850 < _4548;
                float _4551 = _1731 ? _3850 : _4548;
                float2 _3855 = _1529 - _1634;
                float _3858 = dot(_3855, _3855);
                bool _1746 = _3858 < _4551;
                float2 _3863 = _1532 - _1634;
                float2 _4556 = select(select(select(select(select(select(select(select(_1520, _1508, bool2(_1656)), _1511, bool2(_1671)), _1514, bool2(_1686)), _1517, bool2(_1701)), _1523, bool2(_1716)), _1526, bool2(_1731)), _1529, bool2(_1746)), _1532, bool2(dot(_3863, _3863) < (_1746 ? _3858 : _4551)));
                float _3880 = fast::max(9.0 / float(pc.a.z * pc.a.z), 0.00999999977648258209228515625 * dot(_4556, _4556));
                float2 _3885 = _1508 - _4556;
                float _4430;
                if (dot(_3885, _3885) <= _3880)
                {
                    _4430 = (_1367.w > 0.5) ? 1.0 : (-1.0);
                }
                else
                {
                    _4430 = 0.0;
                }
                float2 _3893 = _1511 - _4556;
                float _4432;
                if (dot(_3893, _3893) <= _3880)
                {
                    _4432 = _4430 + ((_1380.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4432 = _4430;
                }
                float2 _3901 = _1514 - _4556;
                float _4434;
                if (dot(_3901, _3901) <= _3880)
                {
                    _4434 = _4432 + ((_1393.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4434 = _4432;
                }
                float2 _3909 = _1517 - _4556;
                float _4436;
                if (dot(_3909, _3909) <= _3880)
                {
                    _4436 = _4434 + ((_1406.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4436 = _4434;
                }
                float2 _3917 = _1520 - _4556;
                float _4438;
                if (dot(_3917, _3917) <= _3880)
                {
                    _4438 = _4436 + (_1461 ? 1.0 : (-1.0));
                }
                else
                {
                    _4438 = _4436;
                }
                float2 _3925 = _1523 - _4556;
                float _4440;
                if (dot(_3925, _3925) <= _3880)
                {
                    _4440 = _4438 + ((_1419.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4440 = _4438;
                }
                float2 _3933 = _1526 - _4556;
                float _4442;
                if (dot(_3933, _3933) <= _3880)
                {
                    _4442 = _4440 + ((_1432.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4442 = _4440;
                }
                float2 _3941 = _1529 - _4556;
                float _4444;
                if (dot(_3941, _3941) <= _3880)
                {
                    _4444 = _4442 + ((_1445.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4444 = _4442;
                }
                float2 _3949 = _1532 - _4556;
                float _4467;
                if (dot(_3949, _3949) <= _3880)
                {
                    _4467 = _4444 + ((_1458.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4467 = _4444;
                }
                flowO0.write(float4(_4556, _4413, (_4467 > 0.0) ? 0.75 : 0.0), uint2(_1266));
            }
        }
        float _1930 = _1295.w;
        bool _1931 = _1930 > 0.9900000095367431640625;
        bool _1943;
        if (!_1931)
        {
            bool _1936 = _4413 > 1.0;
            bool _1942;
            if (_1936)
            {
                bool _3957 = _1930 >= 0.5;
                bool _3966;
                if (_3957)
                {
                    float2 _3960 = _1295.xy;
                    _3966 = dot(_3960, _3960) <= 1.0;
                }
                else
                {
                    _3966 = _3957;
                }
                _1942 = _3966;
            }
            else
            {
                _1942 = _1936;
            }
            _1943 = _1942;
        }
        else
        {
            _1943 = _1931;
        }
        if (_1943)
        {
            flowO1.write(float4(_1295.xy, _4413, _1930), uint2(_1266));
        }
        else
        {
            int2 _1966 = pc.a.xy - int2(1);
            float4 _1969 = flowT1.read(uint2(clamp(_1266 + int2(-2), int2(0), _1966)), 0);
            float4 _1981 = flowT1.read(uint2(clamp(_1266 + int2(0, -2), int2(0), _1966)), 0);
            float4 _1993 = flowT1.read(uint2(clamp(_1266 + int2(2, -2), int2(0), _1966)), 0);
            float4 _2005 = flowT1.read(uint2(clamp(_1266 + int2(-2, 0), int2(0), _1966)), 0);
            float4 _2017 = flowT1.read(uint2(clamp(_1266 + int2(2, 0), int2(0), _1966)), 0);
            float4 _2029 = flowT1.read(uint2(clamp(_1266 + int2(-2, 2), int2(0), _1966)), 0);
            float4 _2041 = flowT1.read(uint2(clamp(_1266 + int2(0, 2), int2(0), _1966)), 0);
            float4 _2053 = flowT1.read(uint2(clamp(_1266 + int2(2), int2(0), _1966)), 0);
            bool _2056 = _1930 > 0.5;
            bool _2087;
            if (_2056)
            {
                float2 _2061 = _1295.xy;
                float2 _4040 = _1981.xy - _2061;
                float2 _4048 = _2041.xy - _2061;
                float2 _4056 = _2005.xy - _2061;
                float2 _4064 = _2017.xy - _2061;
                float2 _4072 = _1969.xy - _2061;
                float2 _4080 = _2053.xy - _2061;
                float2 _4088 = _1993.xy - _2061;
                float2 _4096 = _2029.xy - _2061;
                _2087 = fast::min(fast::min(fast::max(dot(_4040, _4040), dot(_4048, _4048)), fast::max(dot(_4056, _4056), dot(_4064, _4064))), fast::min(fast::max(dot(_4072, _4072), dot(_4080, _4080)), fast::max(dot(_4088, _4088), dot(_4096, _4096)))) <= fast::max(9.0 / float(pc.a.z * pc.a.z), 0.00999999977648258209228515625 * dot(_2061, _2061));
            }
            else
            {
                _2087 = _2056;
            }
            if (_2087)
            {
                flowO1.write(float4(_1295.xy, _4413, _1930), uint2(_1266));
            }
            else
            {
                float2 _2103 = _1969.xy;
                float2 _2106 = _1981.xy;
                float2 _2109 = _1993.xy;
                float2 _2112 = _2005.xy;
                float2 _2115 = _1295.xy;
                float2 _2118 = _2017.xy;
                float2 _2121 = _2029.xy;
                float2 _2124 = _2041.xy;
                float2 _2127 = _2053.xy;
                float2 _2131 = fast::min(_2106, _2109);
                float2 _2134 = fast::max(_2106, _2109);
                float2 _2138 = fast::min(_2115, _2118);
                float2 _2141 = fast::max(_2115, _2118);
                float2 _2145 = fast::min(_2124, _2127);
                float2 _2148 = fast::max(_2124, _2127);
                float2 _2155 = fast::max(_2103, _2131);
                float2 _2162 = fast::max(_2112, _2138);
                float2 _2169 = fast::max(_2121, _2145);
                float2 _2180 = fast::min(_2162, _2141);
                float2 _2187 = fast::min(_2169, _2148);
                float2 _2213 = fast::min(fast::max(_2155, _2134), fast::min(fast::max(_2162, _2141), fast::max(_2169, _2148)));
                float2 _2216 = fast::min(fast::max(fast::min(_2155, _2134), fast::min(_2180, _2187)), fast::max(_2180, _2187));
                float2 _2229 = fast::min(fast::max(fast::max(fast::max(fast::min(_2103, _2131), fast::min(_2112, _2138)), fast::min(_2121, _2145)), fast::min(_2216, _2213)), fast::max(_2216, _2213));
                float2 _4104 = _2115 - _2229;
                float _2237 = 0.999000012874603271484375 * dot(_4104, _4104);
                float2 _4112 = _2103 - _2229;
                float _4115 = dot(_4112, _4112);
                bool _2250 = _4115 < _2237;
                float _4559 = _2250 ? _4115 : _2237;
                float2 _4120 = _2106 - _2229;
                float _4123 = dot(_4120, _4120);
                bool _2265 = _4123 < _4559;
                float _4562 = _2265 ? _4123 : _4559;
                float2 _4128 = _2109 - _2229;
                float _4131 = dot(_4128, _4128);
                bool _2280 = _4131 < _4562;
                float _4565 = _2280 ? _4131 : _4562;
                float2 _4136 = _2112 - _2229;
                float _4139 = dot(_4136, _4136);
                bool _2295 = _4139 < _4565;
                float _4568 = _2295 ? _4139 : _4565;
                float2 _4144 = _2118 - _2229;
                float _4147 = dot(_4144, _4144);
                bool _2310 = _4147 < _4568;
                float _4571 = _2310 ? _4147 : _4568;
                float2 _4152 = _2121 - _2229;
                float _4155 = dot(_4152, _4152);
                bool _2325 = _4155 < _4571;
                float _4574 = _2325 ? _4155 : _4571;
                float2 _4160 = _2124 - _2229;
                float _4163 = dot(_4160, _4160);
                bool _2340 = _4163 < _4574;
                float2 _4168 = _2127 - _2229;
                float2 _4579 = select(select(select(select(select(select(select(select(_2115, _2103, bool2(_2250)), _2106, bool2(_2265)), _2109, bool2(_2280)), _2112, bool2(_2295)), _2118, bool2(_2310)), _2121, bool2(_2325)), _2124, bool2(_2340)), _2127, bool2(dot(_4168, _4168) < (_2340 ? _4163 : _4574)));
                float _4185 = fast::max(9.0 / float(pc.a.z * pc.a.z), 0.00999999977648258209228515625 * dot(_4579, _4579));
                float2 _4190 = _2103 - _4579;
                float _4486;
                if (dot(_4190, _4190) <= _4185)
                {
                    _4486 = (_1969.w > 0.5) ? 1.0 : (-1.0);
                }
                else
                {
                    _4486 = 0.0;
                }
                float2 _4198 = _2106 - _4579;
                float _4488;
                if (dot(_4198, _4198) <= _4185)
                {
                    _4488 = _4486 + ((_1981.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4488 = _4486;
                }
                float2 _4206 = _2109 - _4579;
                float _4490;
                if (dot(_4206, _4206) <= _4185)
                {
                    _4490 = _4488 + ((_1993.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4490 = _4488;
                }
                float2 _4214 = _2112 - _4579;
                float _4492;
                if (dot(_4214, _4214) <= _4185)
                {
                    _4492 = _4490 + ((_2005.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4492 = _4490;
                }
                float2 _4222 = _2115 - _4579;
                float _4494;
                if (dot(_4222, _4222) <= _4185)
                {
                    _4494 = _4492 + (_2056 ? 1.0 : (-1.0));
                }
                else
                {
                    _4494 = _4492;
                }
                float2 _4230 = _2118 - _4579;
                float _4496;
                if (dot(_4230, _4230) <= _4185)
                {
                    _4496 = _4494 + ((_2017.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4496 = _4494;
                }
                float2 _4238 = _2121 - _4579;
                float _4498;
                if (dot(_4238, _4238) <= _4185)
                {
                    _4498 = _4496 + ((_2029.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4498 = _4496;
                }
                float2 _4246 = _2124 - _4579;
                float _4500;
                if (dot(_4246, _4246) <= _4185)
                {
                    _4500 = _4498 + ((_2041.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4500 = _4498;
                }
                float2 _4254 = _2127 - _4579;
                float _4523;
                if (dot(_4254, _4254) <= _4185)
                {
                    _4523 = _4500 + ((_2053.w > 0.5) ? 1.0 : (-1.0));
                }
                else
                {
                    _4523 = _4500;
                }
                flowO1.write(float4(_4579, _4413, (_4523 > 0.0) ? 0.75 : 0.0), uint2(_1266));
            }
        }
        break;
    } while(false);
}

// ---- Stage 8: zfg_ends ----
namespace zfg_ns_8 {
struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

struct FlowBuf
{
    float2 flow[1];
};
}
kernel void zfg_ends(constant zfg_ns_8::Push& pc [[buffer(0)]], device zfg_ns_8::FlowBuf& _371 [[buffer(1)]], texture2d<float> flowT0 [[texture(0)]], texture2d<float> flowT1 [[texture(1)]], sampler flowT0Smplr [[sampler(0)]], sampler flowT1Smplr [[sampler(1)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    using namespace zfg_ns_8;

    do
    {
        int2 _45 = int2(gl_GlobalInvocationID.xy);
        int _49 = _45.x;
        bool _59 = _49 >= pc.a.x;
        bool _69;
        if (!_59)
        {
            _69 = _45.y >= pc.a.y;
        }
        else
        {
            _69 = _59;
        }
        if (_69)
        {
            break;
        }
        float2 _84 = (float2(_45) + float2(1.0)) / float2(pc.a.xy);
        float4 _102 = fast::min(flowT0.gather(flowT0Smplr, _84, int2(0), component::w), flowT1.gather(flowT1Smplr, _84, int2(0), component::w));
        uint2 _671;
        if (fast::min(fast::min(_102.x, _102.y), fast::min(_102.z, _102.w)) <= 0.99800002574920654296875)
        {
            float _123 = float(pc.a.z);
            float4 _129 = flowT0.gather(flowT0Smplr, _84, int2(0), component::x) * _123;
            float4 _136 = flowT0.gather(flowT0Smplr, _84, int2(0), component::y) * _123;
            float _139 = -_123;
            float4 _143 = flowT1.gather(flowT1Smplr, _84, int2(0), component::x) * _139;
            float4 _150 = flowT1.gather(flowT1Smplr, _84, int2(0), component::y) * _139;
            float4 _158 = (_129 * _129) + (_136 * _136);
            float4 _166 = (_143 * _143) + (_150 * _150);
            float2 _179 = float2(_129.x, _136.x);
            float _183 = _158.x;
            bool _461 = _183 < 1000000015047466219876688855040.0;
            float _690 = _461 ? _183 : 1000000015047466219876688855040.0;
            bool _468 = _183 > (-1.0);
            float _694 = _468 ? _183 : (-1.0);
            float2 _201 = float2(_129.y, _136.y);
            float _205 = _158.y;
            bool _476 = _205 < _690;
            float _697 = _476 ? _205 : _690;
            bool _483 = _205 > _694;
            float _700 = _483 ? _205 : _694;
            float2 _223 = float2(_129.z, _136.z);
            float _227 = _158.z;
            bool _491 = _227 < _697;
            float _703 = _491 ? _227 : _697;
            bool _498 = _227 > _700;
            float _706 = _498 ? _227 : _700;
            float2 _245 = float2(_129.w, _136.w);
            float _249 = _158.w;
            bool _506 = _249 < _703;
            float _709 = _506 ? _249 : _703;
            bool _513 = _249 > _706;
            float _712 = _513 ? _249 : _706;
            float2 _267 = float2(_143.x, _150.x);
            float _271 = _166.x;
            bool _521 = _271 < _709;
            float _715 = _521 ? _271 : _709;
            bool _528 = _271 > _712;
            float _718 = _528 ? _271 : _712;
            float2 _289 = float2(_143.y, _150.y);
            float _293 = _166.y;
            bool _536 = _293 < _715;
            float _721 = _536 ? _293 : _715;
            bool _543 = _293 > _718;
            float _724 = _543 ? _293 : _718;
            float2 _311 = float2(_143.z, _150.z);
            float _315 = _166.z;
            bool _551 = _315 < _721;
            bool _558 = _315 > _724;
            float2 _333 = float2(_143.w, _150.w);
            float _337 = _166.w;
            float2 _734 = select(select(select(select(select(select(select(select(float2(0.0), _179, bool2(_461)), _201, bool2(_476)), _223, bool2(_491)), _245, bool2(_506)), _267, bool2(_521)), _289, bool2(_536)), _311, bool2(_551)), _333, bool2(_337 < (_551 ? _315 : _721)));
            float2 _736 = select(select(select(select(select(select(select(select(float2(0.0), _179, bool2(_468)), _201, bool2(_483)), _223, bool2(_498)), _245, bool2(_513)), _267, bool2(_528)), _289, bool2(_543)), _311, bool2(_558)), _333, bool2(_337 > (_558 ? _315 : _724)));
            uint2 _672;
            if (distance(_736, _734) > fast::max(3.0, 0.25 * length(_736)))
            {
                _672 = uint2(as_type<uint>(half2(_734)), as_type<uint>(half2(_736)));
            }
            else
            {
                _672 = uint2(0u);
            }
            _671 = _672;
        }
        else
        {
            _671 = uint2(0u);
        }
        _371.flow[(pc.b.x + (_45.y * pc.a.x)) + _49] = as_type<float2>(_671);
        break;
    } while(false);
}

// ---- Stage 9: zfg_final_r ----
namespace zfg_ns_9 {
// Implementation of the signed GLSL findMSB() function
template<typename T>
inline T spvFindSMSB(T x)
{
    T v = select(x, T(-1) - x, x < T(0));
    return select(clz(T(0)) - (clz(v) + T(1)), T(-1), v == T(0));
}

inline uint4 spvSubgroupBallot(bool value)
{
    simd_vote vote = simd_ballot(value);
    // simd_ballot() returns a 64-bit integer-like object, but
    // SPIR-V callers expect a uint4. We must convert.
    // FIXME: This won't include higher bits if Apple ever supports
    // 128 lanes in an SIMD-group.
    return uint4(as_type<uint2>((simd_vote::vote_t)vote), 0, 0);
}

inline uint spvPopCount4(uint4 ballot)
{
    return popcount(ballot.x) + popcount(ballot.y) + popcount(ballot.z) + popcount(ballot.w);
}

inline uint spvSubgroupBallotBitCount(uint4 ballot, uint gl_SubgroupSize)
{
    uint4 mask = uint4(extract_bits(0xFFFFFFFF, 0, min(gl_SubgroupSize, 32u)), extract_bits(0xFFFFFFFF, 0, (uint)max((int)gl_SubgroupSize - 32, 0)), uint2(0));
    return spvPopCount4(ballot & mask);
}

inline uint spvSubgroupBallotInclusiveBitCount(uint4 ballot, uint gl_SubgroupInvocationID)
{
    uint4 mask = uint4(extract_bits(0xFFFFFFFF, 0, min(gl_SubgroupInvocationID + 1, 32u)), extract_bits(0xFFFFFFFF, 0, (uint)max((int)gl_SubgroupInvocationID + 1 - 32, 0)), uint2(0));
    return spvPopCount4(ballot & mask);
}

inline uint spvSubgroupBallotExclusiveBitCount(uint4 ballot, uint gl_SubgroupInvocationID)
{
    uint4 mask = uint4(extract_bits(0xFFFFFFFF, 0, min(gl_SubgroupInvocationID, 32u)), extract_bits(0xFFFFFFFF, 0, (uint)max((int)gl_SubgroupInvocationID - 32, 0)), uint2(0));
    return spvPopCount4(ballot & mask);
}

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

constant int _319 = (DF_OPTS & 8192);
constant bool _320 = (_319 != 0);

struct CleanBuf
{
    uint4 c_args;
    uint c_count;
    uint c_pad[3];
    uint c_corr[6];
    int c_cut;
    uint c_pad2;
    uint c_words[1];
};

struct FlowBuf
{
    float2 flow[1];
};
}
kernel void zfg_final_r(constant zfg_ns_9::Push& pc [[buffer(0)]], device zfg_ns_9::CleanBuf& _331 [[buffer(1)]], device zfg_ns_9::FlowBuf& _430 [[buffer(2)]], texture2d<float> realA [[texture(0)]], texture2d<float> realB [[texture(1)]], texture2d<float, access::write> out_image [[texture(2)]], texture2d<float> flowT0 [[texture(3)]], texture2d<float> flowT1 [[texture(4)]], texture2d<float> texA [[texture(5)]], texture2d<float> texB [[texture(6)]], texture2d<float, access::write> middle_image [[texture(7)]], sampler realASmplr [[sampler(0)]], sampler realBSmplr [[sampler(1)]], sampler flowT0Smplr [[sampler(2)]], sampler flowT1Smplr [[sampler(3)]], sampler texASmplr [[sampler(4)]], sampler texBSmplr [[sampler(5)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]], uint gl_NumSubgroups [[simdgroups_per_threadgroup]], uint gl_SubgroupSize [[threads_per_simdgroup]])
{
    using namespace zfg_ns_9;

    do
    {
        uint2 _298 = uint2(pc.a.xy);
        uint _303 = _298.x;
        bool _304 = gl_GlobalInvocationID.x >= _303;
        bool _313;
        if (!_304)
        {
            _313 = gl_GlobalInvocationID.y >= _298.y;
        }
        else
        {
            _313 = _304;
        }
        if (_313)
        {
            break;
        }
        bool _336;
        if (_320)
        {
            _336 = _331.c_cut != 0;
        }
        else
        {
            _336 = _320;
        }
        if (_336)
        {
            int2 _344 = int2(gl_GlobalInvocationID.xy);
            out_image.write(float4(realB.read(uint2(_344), 0).xyz, 1.0), uint2(_344));
            break;
        }
        float _360 = float(pc.a.w);
        float2 _365 = float2(1.0) / float2(_298);
        float2 _374 = float2(1.0) / (float2(pc.b.xy) * _360);
        float2 _378 = _365 * (-0.5);
        float2 _381 = _365 * 0.5;
        float2 _384 = _374 * (-0.5);
        float2 _387 = _374 * 0.5;
        float2 _390 = float2(gl_GlobalInvocationID.xy);
        float2 _397 = (_390 * _365) + _381;
        float _403 = 0.5 * _360;
        float2 _406 = (_390 * _374) + (_374 * _403);
        float4 _412 = flowT0.sample(flowT0Smplr, _406, level(0.0));
        float4 _417 = flowT1.sample(flowT1Smplr, _406, level(0.0));
        uint2 _425 = gl_GlobalInvocationID.xy >> uint2(uint(spvFindSMSB(pc.a.w)));
        uint _443 = (uint(pc.b.z) + (_425.y * uint(pc.b.x))) + _425.x;
        float2 _458 = (_412.xy * _403) - (_417.xy * _403);
        float _461 = _412.z;
        float _469 = fast::max(abs(_458.x), abs(_458.y));
        bool _473 = _469 < 0.125;
        float2 _2520 = select(_458, float2(0.0), bool2(_473));
        bool _480 = _461 > 0.0;
        float _2468;
        if ((_480 && (_461 < 1.0099999904632568359375)) && (_469 > 12.0))
        {
            int2 _494 = int2(gl_GlobalInvocationID.xy);
            float2 _501 = _2520 * _365;
            float3 _506 = abs(realA.read(uint2(_494), 0).xyz - realB.sample(realBSmplr, (_397 + _501), level(0.0)).xyz);
            float3 _522 = abs(realB.read(uint2(_494), 0).xyz - realA.sample(realASmplr, (_397 - _501), level(0.0)).xyz);
            _2468 = smoothstep(0.0199999995529651641845703125, 0.07999999821186065673828125, fast::min(fast::max(_506.x, fast::max(_506.y, _506.z)), fast::max(_522.x, fast::max(_522.y, _522.z))));
        }
        else
        {
            _2468 = 1.0;
        }
        float2 _539 = _397 + (_2520 * _378);
        float3 _1451 = realA.sample(realASmplr, _539, level(0.0)).xyz;
        float2 _547 = _397 + (_2520 * _381);
        float3 _1457 = realB.sample(realBSmplr, _547, level(0.0)).xyz;
        float3 _553 = _1451 - _1457;
        float4 _561 = flowT0.sample(flowT0Smplr, (_406 + (_2520 * _384)), level(0.0));
        float4 _569 = flowT1.sample(flowT1Smplr, (_406 + (_2520 * _387)), level(0.0));
        float _574 = float(pc.c.x >> 1);
        float2 _579 = _390 + (_2520 * (-0.5));
        float2 _585 = float2(int2(texA.get_width(), texA.get_height()));
        float _589 = 2.0 * _574;
        float2 _596 = (_579 / (_585 * _589)) + (float2(0.5) / _585);
        float _2169;
        if ((pc.c.x & 1) != 0)
        {
            _2169 = texB.sample(texBSmplr, _596, level(0.0)).x;
        }
        else
        {
            _2169 = texA.sample(texASmplr, _596, level(0.0)).x;
        }
        float _619 = dot(_553, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875));
        float3 _622 = abs(_553);
        float _1467 = fast::max(_622.x, fast::max(_622.y, _622.z));
        float3 _629 = _1451 - (_553 * 0.5);
        bool _636 = abs(_619) > pc.p.y;
        bool _638 = !_473;
        bool _2436;
        bool _2456;
        float3 _2461;
        if (_638)
        {
            bool _647 = (!_636) && (_469 < 48.0);
            float2 _656 = _561.xy * _360;
            float2 _662 = _569.xy * (-_360);
            float2 _666 = _656 - _2520;
            float _1472 = dot(_666, _666);
            float2 _672 = _662 - _2520;
            float _1477 = dot(_672, _672);
            float _680 = pc.p.z * pc.p.z;
            bool _685 = fast::min(_1472, _1477) > _680;
            bool _2249;
            bool _2263;
            float3 _2297;
            float _2314;
            bool _2320;
            float _2323;
            bool _2350;
            bool _2364;
            float2 _2378;
            float2 _2383;
            if (_1467 >= 0.0199999995529651641845703125)
            {
                float _1482 = dot(_2520, _2520);
                bool _700 = fast::min(_412.w, _417.w) <= 0.99800002574920654296875;
                bool _707;
                if (_700)
                {
                    _707 = as_type<uint>(_430.flow[_443].y) != 0u;
                }
                else
                {
                    _707 = _700;
                }
                float _710 = _561.w;
                float _712 = _569.w;
                float _2193;
                if (fast::min(_710, _712) < 0.5)
                {
                    float2 _721 = float2(_298 - uint2(1u));
                    float2 _726 = _390 - (_2520 * 0.5);
                    float2 _730 = _726 + _2520;
                    bool _741 = all(fast::clamp(_726, float2(0.0), _721) == _726);
                    bool _747 = all(fast::clamp(_730, float2(0.0), _721) == _730);
                    float _753 = fast::max(3.0, 0.100000001490116119384765625 * sqrt(_1482));
                    float _1499 = smoothstep(0.5, 2.0, sqrt(_1472) / _753);
                    float _1504 = smoothstep(0.5, 2.0, sqrt(_1477) / _753);
                    float _1509 = fast::clamp((4.0 * _710) - 1.0, 0.0, 1.0);
                    float _1513 = fast::clamp((4.0 * _712) - 1.0, 0.0, 1.0);
                    float _2173;
                    if (_741)
                    {
                        float _2172;
                        if (_747)
                        {
                            _2172 = _1513 * _1504;
                        }
                        else
                        {
                            _2172 = 1.0;
                        }
                        _2173 = ((1.0 - _1499) * (1.0 - _1509)) * _2172;
                    }
                    else
                    {
                        _2173 = 0.0;
                    }
                    float _2175;
                    if (_747)
                    {
                        float _2174;
                        if (_741)
                        {
                            _2174 = _1509 * _1499;
                        }
                        else
                        {
                            _2174 = 1.0;
                        }
                        _2175 = ((1.0 - _1504) * (1.0 - _1513)) * _2174;
                    }
                    else
                    {
                        _2175 = 0.0;
                    }
                    float _2176;
                    if (fast::max(_2173, _2175) > 0.0199999995529651641845703125)
                    {
                        _2176 = fast::clamp((0.5 + (_2175 * 0.5)) - (_2173 * 0.5), 0.0, 1.0);
                    }
                    else
                    {
                        _2176 = -1.0;
                    }
                    _2193 = _2176;
                }
                else
                {
                    _2193 = -1.0;
                }
                bool _769 = _561.z > 1.0;
                bool _773 = _569.z > 1.0;
                float _2192;
                float _2197;
                bool _2200;
                float2 _2204;
                float2 _2215;
                float3 _2302;
                float _2328;
                if (_769 != _773)
                {
                    float3 _2183;
                    if (_769)
                    {
                        _2183 = realB.sample(realBSmplr, _539, level(0.0)).xyz;
                    }
                    else
                    {
                        _2183 = realA.sample(realASmplr, _547, level(0.0)).xyz;
                    }
                    float3 _807 = abs((_769 ? _1451 : _1457) - _2183);
                    bool _812 = fast::max(_807.x, fast::max(_807.y, _807.z)) < (0.5 * _1467);
                    float _2198;
                    float2 _2212;
                    float2 _2223;
                    float3 _2310;
                    if (_812)
                    {
                        bool2 _2521 = bool2(_769);
                        _2310 = _769 ? _1457 : _1451;
                        _2223 = select(float2(0.0), _662, _2521);
                        _2212 = select(_656, float2(0.0), _2521);
                        _2198 = fast::min(_1467, 0.20000000298023223876953125);
                    }
                    else
                    {
                        _2310 = _629;
                        _2223 = _662;
                        _2212 = _656;
                        _2198 = _1467;
                    }
                    _2328 = _812 ? 0.0 : _619;
                    _2302 = _2310;
                    _2215 = _2223;
                    _2204 = _2212;
                    _2200 = _812;
                    _2197 = _2198;
                    _2192 = _812 ? (-1.0) : _2193;
                }
                else
                {
                    _2328 = _619;
                    _2302 = _629;
                    _2215 = _662;
                    _2204 = _656;
                    _2200 = false;
                    _2197 = _1467;
                    _2192 = _2193;
                }
                bool _2250;
                bool _2264;
                float3 _2298;
                bool _2321;
                bool _2351;
                bool _2365;
                float2 _2379;
                if (_2192 < 0.0)
                {
                    float _835 = fast::max(1.0, 0.000899999984540045261383056640625 * _1482);
                    bool _842 = (_2200 && _769) || (_1472 > _835);
                    bool _849 = (_2200 && _773) || (_1477 > _835);
                    bool _852 = _842 && _849;
                    bool _865;
                    if (_852)
                    {
                        float2 _857 = _2204 - _2215;
                        _865 = dot(_857, _857) < fast::max(1.0, 0.0024999999441206455230712890625 * _1482);
                    }
                    else
                    {
                        _865 = _852;
                    }
                    float2 _2381;
                    if (_865)
                    {
                        _2381 = (_2204 + _2215) * 0.5;
                    }
                    else
                    {
                        _2381 = _2204;
                    }
                    bool _2528 = _865 ? false : _849;
                    bool _2529 = _2200 ? false : _707;
                    _2379 = _2381;
                    _2365 = _2528;
                    _2351 = _842;
                    _2321 = _2529;
                    _2298 = _2302;
                    _2264 = _647;
                    _2250 = (_842 || _2528) || _2529;
                }
                else
                {
                    bool _883 = _2197 > 0.0470588244497776031494140625;
                    float3 _2313;
                    if (_883)
                    {
                        _2313 = mix(_1451, _1457, float3(_2192));
                    }
                    else
                    {
                        _2313 = _2302;
                    }
                    _2379 = _2204;
                    _2365 = false;
                    _2351 = false;
                    _2321 = _707;
                    _2298 = _2313;
                    _2264 = _883 ? false : _647;
                    _2250 = false;
                }
                _2383 = _2215;
                _2378 = _2379;
                _2364 = _2365;
                _2350 = _2351;
                _2323 = _2328;
                _2320 = _2321;
                _2314 = _2197;
                _2297 = _2298;
                _2263 = _2264;
                _2249 = _2250;
            }
            else
            {
                _2383 = _662;
                _2378 = _656;
                _2364 = false;
                _2350 = false;
                _2323 = _619;
                _2320 = false;
                _2314 = _1467;
                _2297 = _629;
                _2263 = _647;
                _2249 = false;
            }
            bool _2437;
            bool _2458;
            float3 _2462;
            if (_2249)
            {
                float _896 = _2314 + 0.0500000007450580596923828125;
                float _904 = (_2320 ? 0.25 : 1.0) / (_896 * _896);
                float3 _909 = _2297 * _904;
                float _914 = _904 * _2323;
                float _920 = _909.y * _2297.y;
                float2 _2414;
                float _2416;
                float _2418;
                float _2420;
                float _2422;
                float3 _2424;
                if (_2350 || _2364)
                {
                    bool _935 = _2350 && _2364;
                    float2 _940 = _2350 ? _2378 : _2383;
                    float3 _1599 = realA.sample(realASmplr, (_397 + (_940 * _378)), level(0.0)).xyz;
                    float3 _1605 = realB.sample(realBSmplr, (_397 + (_940 * _381)), level(0.0)).xyz;
                    float3 _2399;
                    float3 _2401;
                    if (_935)
                    {
                        _2401 = realB.sample(realBSmplr, (_397 + (_2383 * _381)), level(0.0)).xyz;
                        _2399 = realA.sample(realASmplr, (_397 + (_2383 * _378)), level(0.0)).xyz;
                    }
                    else
                    {
                        _2401 = float3(0.0);
                        _2399 = float3(0.0);
                    }
                    float3 _1626 = _1599 - _1605;
                    float3 _1628 = abs(_1626);
                    float _1630 = fast::max(_1628.x, fast::max(_1628.y, _1628.z)) + 0.0500000007450580596923828125;
                    float _1635 = 1.0 / (_1630 * _1630);
                    float3 _1639 = mix(_1599, _1605, float3(0.5));
                    float3 _1645 = _909 + (_1639 * _1635);
                    float _1653 = _914 + (_1635 * dot(_1626, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                    float _1657 = _1639.y;
                    float _1664 = _920 + ((_1635 * _1657) * _1657);
                    float _1669 = _904 + _1635;
                    bool _1674 = _1635 > _904;
                    float _2531 = _1674 ? _1635 : _904;
                    float2 _2533 = select(_2520, _940, bool2(_1674));
                    float2 _2415;
                    float _2417;
                    float _2419;
                    float _2421;
                    float _2423;
                    float3 _2425;
                    if (_935)
                    {
                        float3 _1699 = _2399 - _2401;
                        float3 _1701 = abs(_1699);
                        float _1703 = fast::max(_1701.x, fast::max(_1701.y, _1701.z)) + 0.0500000007450580596923828125;
                        float _1708 = 1.0 / (_1703 * _1703);
                        float3 _1712 = mix(_2399, _2401, float3(0.5));
                        float _1730 = _1712.y;
                        bool _1747 = _1708 > _2531;
                        _2425 = _1645 + (_1712 * _1708);
                        _2423 = _1653 + (_1708 * dot(_1699, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                        _2421 = _1664 + ((_1708 * _1730) * _1730);
                        _2419 = _1669 + _1708;
                        _2417 = _1747 ? _1708 : _2531;
                        _2415 = select(_2533, _2383, bool2(_1747));
                    }
                    else
                    {
                        _2425 = _1645;
                        _2423 = _1653;
                        _2421 = _1664;
                        _2419 = _1669;
                        _2417 = _2531;
                        _2415 = _2533;
                    }
                    _2424 = _2425;
                    _2422 = _2423;
                    _2420 = _2421;
                    _2418 = _2419;
                    _2416 = _2417;
                    _2414 = _2415;
                }
                else
                {
                    _2424 = _909;
                    _2422 = _914;
                    _2420 = _920;
                    _2418 = _904;
                    _2416 = _904;
                    _2414 = _2520;
                }
                float3 _2430;
                float _2431;
                float _2432;
                float _2433;
                float2 _2435;
                if (_2320)
                {
                    float2 _1009 = float2(as_type<half2>(as_type<uint>(_430.flow[_443].x)));
                    float2 _1014 = float2(as_type<half2>(as_type<uint>(_430.flow[_443].y)));
                    float2 _1018 = _1014 - _1009;
                    float _1030 = 2.0 * fast::clamp(dot(_2520 - _1009, _1018) / dot(_1018, _1018), 0.0, 1.0);
                    float3 _1774 = realA.sample(realASmplr, (_397 + (_1009 * _378)), level(0.0)).xyz;
                    float3 _1780 = realB.sample(realBSmplr, (_397 + (_1009 * _381)), level(0.0)).xyz;
                    float3 _1786 = realA.sample(realASmplr, (_397 + (_1014 * _378)), level(0.0)).xyz;
                    float3 _1792 = realB.sample(realBSmplr, (_397 + (_1014 * _381)), level(0.0)).xyz;
                    float3 _1801 = _1774 - _1780;
                    float3 _1803 = abs(_1801);
                    float _1805 = fast::max(_1803.x, fast::max(_1803.y, _1803.z)) + 0.0500000007450580596923828125;
                    float _1810 = (1.0 / (_1030 + 0.2999999523162841796875)) / (_1805 * _1805);
                    float3 _1814 = mix(_1774, _1780, float3(0.5));
                    float _1832 = _1814.y;
                    bool _1849 = _1810 > _2416;
                    float3 _1874 = _1786 - _1792;
                    float3 _1876 = abs(_1874);
                    float _1878 = fast::max(_1876.x, fast::max(_1876.y, _1876.z)) + 0.0500000007450580596923828125;
                    float _1883 = (1.0 / (2.2999999523162841796875 - _1030)) / (_1878 * _1878);
                    float3 _1887 = mix(_1786, _1792, float3(0.5));
                    float _1905 = _1887.y;
                    _2435 = select(select(_2414, _1009, bool2(_1849)), _1014, bool2(_1883 > (_1849 ? _1810 : _2416)));
                    _2433 = (_2420 + ((_1810 * _1832) * _1832)) + ((_1883 * _1905) * _1905);
                    _2432 = (_2422 + (_1810 * dot(_1801, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)))) + (_1883 * dot(_1874, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                    _2431 = (_2418 + _1810) + _1883;
                    _2430 = (_2424 + (_1814 * _1810)) + (_1887 * _1883);
                }
                else
                {
                    _2435 = _2414;
                    _2433 = _2420;
                    _2432 = _2422;
                    _2431 = _2418;
                    _2430 = _2424;
                }
                float3 _1099 = _2430 / float3(_2431);
                bool _1108 = abs(_2432) > (pc.p.y * _2431);
                bool _1125;
                if (!_1108)
                {
                    float _1115 = _1099.y;
                    _1125 = _2433 > (((_1115 * _1115) + 0.001537870033644139766693115234375) * _2431);
                }
                else
                {
                    _1125 = _1108;
                }
                float2 _1139 = (flowT0.sample(flowT0Smplr, (_406 + (_2435 * _384)), level(0.0)).xy * _360) - _2435;
                float2 _1155 = (flowT1.sample(flowT1Smplr, (_406 + (_2435 * _387)), level(0.0)).xy * _360) + _2435;
                _2462 = _1099;
                _2458 = fast::min(dot(_1139, _1139), dot(_1155, _1155)) > _680;
                _2437 = _1125;
            }
            else
            {
                float3 _2464;
                if (_2263 && (!_685))
                {
                    float2 _1170 = fract(_579);
                    float2 _1177 = fract(_579 / float2(_589));
                    float2 _1183 = _1170 - (_1170 * _1170);
                    float2 _1189 = _1177 - (_1177 * _1177);
                    float _1221 = dot(_1451, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)) - (_2169 * 0.0039215688593685626983642578125);
                    _2464 = _2297 + float3((((_1183.x + _1183.y) / (((0.5 + (2.0 * (_1189.x + _1189.y))) * _574) * _574)) * _1221) / (1.0 + (abs(_1221) * 10.0)));
                }
                else
                {
                    _2464 = _2297;
                }
                _2462 = _2464;
                _2458 = _685;
                _2437 = _636;
            }
            _2461 = _2462;
            _2456 = _2458;
            _2436 = _2437;
        }
        else
        {
            _2461 = _629;
            _2456 = false;
            _2436 = _636;
        }
        bool _1236 = _2436 || _2456;
        bool _1237 = simd_any(_1236);
        bool _1246;
        if (!_1237)
        {
            _1246 = gl_NumSubgroups > 1u;
        }
        else
        {
            _1246 = _1237;
        }
        if (_1246)
        {
            middle_image.write(float4(_2461, _480 ? _2468 : 0.0), uint2(int2(gl_GlobalInvocationID.xy)));
        }
        uint _2501;
        if (_1237)
        {
            uint4 _1271 = spvSubgroupBallot(_1236);
            uint _1272 = spvSubgroupBallotBitCount(_1271, gl_SubgroupSize);
            bool _1273 = simd_is_first();
            if (_1273)
            {
                uint _1303 = atomic_fetch_add_explicit((device atomic_uint*)&_331.c_words[((gl_GlobalInvocationID.y >> uint(4)) * ((_303 + 15u) >> uint(4))) + (gl_GlobalInvocationID.x >> uint(4))], _1272 << ((gl_GlobalInvocationID.x & 8u) | ((gl_GlobalInvocationID.y & 8u) << uint(1))), memory_order_relaxed);
            }
            _2501 = _1272;
        }
        else
        {
            _2501 = 0u;
        }
        if (_2501 >= 20u)
        {
            break;
        }
        float3 _2509;
        if (_480 && _638)
        {
            int2 _1320 = int2(gl_GlobalInvocationID.xy);
            float3 _1323 = realA.read(uint2(_1320), 0).xyz;
            float3 _1330 = realB.read(uint2(_1320), 0).xyz;
            float3 _1335 = abs(_1323 - _1330);
            _2509 = _2461 + ((((_1323 + _1330) * 0.5) - _2461) * (_2468 * (fast::min(_461, 1.0) * exp(fast::max(fast::max(_1335.x, fast::max(_1335.y, _1335.z)) - (0.1500000059604644775390625 * fast::clamp(_461 - 1.0, 0.0, 1.0)), 0.0) * (-16.666667938232421875)))));
        }
        else
        {
            _2509 = _2461;
        }
        out_image.write(float4(_2509, 1.0), uint2(int2(gl_GlobalInvocationID.xy)));
        break;
    } while(false);
}

// ---- Stage 10: zfg_final_all_r ----
namespace zfg_ns_10 {
// Implementation of the signed GLSL findMSB() function
template<typename T>
inline T spvFindSMSB(T x)
{
    T v = select(x, T(-1) - x, x < T(0));
    return select(clz(T(0)) - (clz(v) + T(1)), T(-1), v == T(0));
}

inline uint4 spvSubgroupBallot(bool value)
{
    simd_vote vote = simd_ballot(value);
    // simd_ballot() returns a 64-bit integer-like object, but
    // SPIR-V callers expect a uint4. We must convert.
    // FIXME: This won't include higher bits if Apple ever supports
    // 128 lanes in an SIMD-group.
    return uint4(as_type<uint2>((simd_vote::vote_t)vote), 0, 0);
}

inline uint spvPopCount4(uint4 ballot)
{
    return popcount(ballot.x) + popcount(ballot.y) + popcount(ballot.z) + popcount(ballot.w);
}

inline uint spvSubgroupBallotBitCount(uint4 ballot, uint gl_SubgroupSize)
{
    uint4 mask = uint4(extract_bits(0xFFFFFFFF, 0, min(gl_SubgroupSize, 32u)), extract_bits(0xFFFFFFFF, 0, (uint)max((int)gl_SubgroupSize - 32, 0)), uint2(0));
    return spvPopCount4(ballot & mask);
}

inline uint spvSubgroupBallotInclusiveBitCount(uint4 ballot, uint gl_SubgroupInvocationID)
{
    uint4 mask = uint4(extract_bits(0xFFFFFFFF, 0, min(gl_SubgroupInvocationID + 1, 32u)), extract_bits(0xFFFFFFFF, 0, (uint)max((int)gl_SubgroupInvocationID + 1 - 32, 0)), uint2(0));
    return spvPopCount4(ballot & mask);
}

inline uint spvSubgroupBallotExclusiveBitCount(uint4 ballot, uint gl_SubgroupInvocationID)
{
    uint4 mask = uint4(extract_bits(0xFFFFFFFF, 0, min(gl_SubgroupInvocationID, 32u)), extract_bits(0xFFFFFFFF, 0, (uint)max((int)gl_SubgroupInvocationID - 32, 0)), uint2(0));
    return spvPopCount4(ballot & mask);
}


struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};


struct CleanBuf
{
    uint4 c_args;
    uint c_count;
    uint c_pad[3];
    uint c_corr[6];
    int c_cut;
    uint c_pad2;
    uint c_words[1];
};

constant int _1477 = (DF_OPTS & 8192);
constant bool _1478 = (_1477 != 0);

struct FlowBuf
{
    float2 flow[1];
};

constant bool _1804 = (DF_DIR > 2);
}
kernel void zfg_final_all_r(constant zfg_ns_10::Push& pc [[buffer(0)]], device zfg_ns_10::CleanBuf& _1330 [[buffer(1)]], device zfg_ns_10::FlowBuf& _1779 [[buffer(2)]], texture2d<float> realA [[texture(0)]], texture2d<float> realB [[texture(1)]], texture2d<float> flowT0 [[texture(2)]], texture2d<float> flowT1 [[texture(3)]], texture2d<float> texA [[texture(4)]], texture2d<float> texB [[texture(5)]], texture2d<float, access::write> middle_image [[texture(6)]], texture2d<float, access::write> middle_image1 [[texture(7)]], texture2d<float, access::write> middle_image2 [[texture(8)]], texture2d<float, access::write> out_image [[texture(9)]], texture2d<float, access::write> out_image1 [[texture(10)]], texture2d<float, access::write> out_image2 [[texture(11)]], sampler realASmplr [[sampler(0)]], sampler realBSmplr [[sampler(1)]], sampler flowT0Smplr [[sampler(2)]], sampler flowT1Smplr [[sampler(3)]], sampler texASmplr [[sampler(4)]], sampler texBSmplr [[sampler(5)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]], uint gl_NumSubgroups [[simdgroups_per_threadgroup]], uint gl_SubgroupSize [[threads_per_simdgroup]])
{
    using namespace zfg_ns_10;

    do
    {
        uint2 _1457 = uint2(pc.a.xy);
        uint _1461 = _1457.x;
        bool _1462 = gl_GlobalInvocationID.x >= _1461;
        bool _1471;
        if (!_1462)
        {
            _1471 = gl_GlobalInvocationID.y >= _1457.y;
        }
        else
        {
            _1471 = _1462;
        }
        if (_1471)
        {
            break;
        }
        bool _1485;
        if (_1478)
        {
            _1485 = _1330.c_cut != 0;
        }
        else
        {
            _1485 = _1478;
        }
        if (_1485)
        {
            int2 _1491 = int2(gl_GlobalInvocationID.xy);
            float4 _1498 = float4(realB.read(uint2(_1491), 0).xyz, 1.0);
            for (int _8606 = 0; _8606 < DF_DIR; _8606++)
            {
                if (_8606 == 0)
                {
                    out_image.write(_1498, uint2(_1491));
                }
                else
                {
                    if (_8606 == 1)
                    {
                        out_image1.write(_1498, uint2(_1491));
                    }
                    else
                    {
                        out_image2.write(_1498, uint2(_1491));
                    }
                }
            }
            break;
        }
        float _1536 = float(pc.a.w);
        float2 _1545 = float2(1.0) / (float2(pc.b.xy) * _1536);
        float2 _1548 = float2(gl_GlobalInvocationID.xy);
        float2 _1555 = (_1548 * _1545) + (_1545 * (0.5 * _1536));
        uint2 _1563 = gl_GlobalInvocationID.xy >> uint2(uint(spvFindSMSB(pc.a.w)));
        float4 _1566 = flowT0.sample(flowT0Smplr, _1555, level(0.0));
        float4 _1569 = flowT1.sample(flowT1Smplr, _1555, level(0.0));
        float2 _1572 = _1566.xy;
        float2 _1575 = _1569.xy;
        float2 _1577 = fast::max(abs(_1572), abs(_1575));
        if (simd_all((_1536 * fast::max(_1577.x, _1577.y)) < 0.125))
        {
            int2 _1592 = int2(gl_GlobalInvocationID.xy);
            float3 _1595 = realA.read(uint2(_1592), 0).xyz;
            float3 _1604 = _1595 - realB.read(uint2(_1592), 0).xyz;
            bool _1611 = abs(dot(_1604, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875))) > pc.p.y;
            bool _1614 = simd_any(_1611);
            uint _8586;
            if (_1614)
            {
                _8586 = spvSubgroupBallotBitCount(spvSubgroupBallot(_1611), gl_SubgroupSize);
            }
            else
            {
                _8586 = 0u;
            }
            bool _1630;
            if (_1614)
            {
                bool _1629 = simd_is_first();
                _1630 = _1629;
            }
            else
            {
                _1630 = _1614;
            }
            for (int _8587 = 0; _8587 < DF_DIR; _8587++)
            {
                bool _1877 = _8587 == 0;
                float _8592;
                if (_1877)
                {
                    float _8591;
                    if (DF_TIME0 > 0.0)
                    {
                        _8591 = DF_TIME0;
                    }
                    else
                    {
                        _8591 = pc.p.w;
                    }
                    _8592 = _8591;
                }
                else
                {
                    float _8590;
                    if (_8587 == 1)
                    {
                        float _8589;
                        if (DF_TIME0 > 0.0)
                        {
                            _8589 = DF_TIME1;
                        }
                        else
                        {
                            _8589 = pc.p.x;
                        }
                        _8590 = _8589;
                    }
                    else
                    {
                        float _8588;
                        if (DF_TIME0 > 0.0)
                        {
                            _8588 = DF_TIME2;
                        }
                        else
                        {
                            _8588 = as_type<float>(pc.c.y);
                        }
                        _8590 = _8588;
                    }
                    _8592 = _8590;
                }
                float3 _1646 = _1595 - (_1604 * _8592);
                bool _1653;
                if (!_1614)
                {
                    _1653 = gl_NumSubgroups > 1u;
                }
                else
                {
                    _1653 = _1614;
                }
                if (_1653)
                {
                    if (_1877)
                    {
                        middle_image.write(float4(_1646, float(_1566.z > 0.0)), uint2(_1592));
                    }
                    else
                    {
                        if (_8587 == 1)
                        {
                            middle_image1.write(float4(_1646, float(_1566.z > 0.0)), uint2(_1592));
                        }
                        else
                        {
                            middle_image2.write(float4(_1646, float(_1566.z > 0.0)), uint2(_1592));
                        }
                    }
                }
                if (_1630)
                {
                    uint _1734 = atomic_fetch_add_explicit((device atomic_uint*)&_1330.c_words[uint(_8587 * pc.a.z) + (((gl_GlobalInvocationID.y >> uint(4)) * ((_1461 + 15u) >> uint(4))) + (gl_GlobalInvocationID.x >> uint(4)))], _8586 << ((gl_GlobalInvocationID.x & 8u) | ((gl_GlobalInvocationID.y & 8u) << uint(1))), memory_order_relaxed);
                }
                if (_8586 < 20u)
                {
                    if (_1877)
                    {
                        out_image.write(float4(_1646, 1.0), uint2(_1592));
                    }
                    else
                    {
                        if (_8587 == 1)
                        {
                            out_image1.write(float4(_1646, 1.0), uint2(_1592));
                        }
                        else
                        {
                            out_image2.write(float4(_1646, 1.0), uint2(_1592));
                        }
                    }
                }
            }
            break;
        }
        uint _1792 = (uint(pc.b.z) + (_1563.y * uint(pc.b.x))) + _1563.x;
        float2 _1795 = _1779.flow[_1792];
        bool _1920 = DF_TIME0 > 0.0;
        float _7428;
        if (_1920)
        {
            _7428 = DF_TIME0;
        }
        else
        {
            _7428 = pc.p.w;
        }
        float2 _2109;
        float2 _2141;
        float _2168;
        bool _2182;
        bool _2185;
        int _2257;
        float _2259;
        float _2279;
        float _2319;
        do
        {
            _2109 = float2(1.0) / float2(_1457);
            float _2119 = -_7428;
            float2 _2121 = _2109 * _2119;
            float _2123 = 1.0 - _7428;
            float2 _2125 = _2109 * _2123;
            float2 _2129 = _1545 * _2119;
            float2 _2133 = _1545 * _2123;
            _2141 = (_1548 * _2109) + (_2109 * 0.5);
            float2 _2166 = (_1572 * (_1536 * _2123)) - (_1575 * (_1536 * _7428));
            _2168 = _1566.z;
            float _2175 = fast::max(abs(_2166.x), abs(_2166.y));
            bool _2177 = _2175 < 0.125;
            float2 _8618 = select(_2166, float2(0.0), bool2(_2177));
            _2182 = _2168 > 0.0;
            _2185 = _2182 && (_2168 < 1.0099999904632568359375);
            float _7762;
            if (_2185 && (_2175 > 12.0))
            {
                int2 _2192 = int2(gl_GlobalInvocationID.xy);
                float2 _2199 = _8618 * _2109;
                float3 _2203 = abs(realA.read(uint2(_2192), 0).xyz - realB.sample(realBSmplr, (_2141 + _2199), level(0.0)).xyz);
                float3 _2217 = abs(realB.read(uint2(_2192), 0).xyz - realA.sample(realASmplr, (_2141 - _2199), level(0.0)).xyz);
                _7762 = smoothstep(0.0199999995529651641845703125, 0.07999999821186065673828125, fast::min(fast::max(_2203.x, fast::max(_2203.y, _2203.z)), fast::max(_2217.x, fast::max(_2217.y, _2217.z))));
            }
            else
            {
                _7762 = 1.0;
            }
            float2 _2229 = _2141 + (_8618 * _2121);
            float3 _3023 = realA.sample(realASmplr, _2229, level(0.0)).xyz;
            float2 _2235 = _2141 + (_8618 * _2125);
            float3 _3029 = realB.sample(realBSmplr, _2235, level(0.0)).xyz;
            float3 _2239 = _3023 - _3029;
            float4 _2246 = flowT0.sample(flowT0Smplr, (_1555 + (_8618 * _2129)), level(0.0));
            float4 _2253 = flowT1.sample(flowT1Smplr, (_1555 + (_8618 * _2133)), level(0.0));
            bool _2255 = _7428 <= 0.5;
            _2257 = pc.c.x;
            _2259 = float(_2257 >> 1);
            float2 _2272 = _1548 + (_8618 * (_2255 ? _2119 : _2123));
            float2 _2276 = float2(int2(texA.get_width(), texA.get_height()));
            _2279 = 2.0 * _2259;
            float2 _2286 = (_2272 / (_2276 * _2279)) + (float2(0.5) / _2276);
            float _7434;
            if (((_2257 ^ (_2255 ? 0 : 1)) & 1) != 0)
            {
                _7434 = texB.sample(texBSmplr, _2286, level(0.0)).x;
            }
            else
            {
                _7434 = texA.sample(texASmplr, _2286, level(0.0)).x;
            }
            float _2307 = dot(_2239, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875));
            float3 _2309 = abs(_2239);
            float _3039 = fast::max(_2309.x, fast::max(_2309.y, _2309.z));
            float3 _2315 = _3023 - (_2239 * _7428);
            _2319 = pc.p.y;
            bool _2320 = abs(_2307) > _2319;
            bool _2322 = !_2177;
            bool _7728;
            bool _7748;
            float3 _7754;
            if (_2322)
            {
                bool _2328 = (!_2320) && (_2175 < 48.0);
                float2 _2332 = _2246.xy * _1536;
                float2 _2337 = _2253.xy * (-_1536);
                float2 _2340 = _2332 - _8618;
                float _3044 = dot(_2340, _2340);
                float2 _2344 = _2337 - _8618;
                float _3049 = dot(_2344, _2344);
                float _2350 = pc.p.z * pc.p.z;
                bool _2355 = fast::min(_3044, _3049) > _2350;
                bool _7519;
                bool _7533;
                float3 _7567;
                float _7584;
                bool _7590;
                float _7593;
                bool _7620;
                bool _7634;
                float2 _7648;
                float2 _7653;
                if (_3039 >= 0.0199999995529651641845703125)
                {
                    float _3054 = dot(_8618, _8618);
                    bool _2366 = fast::min(_1566.w, _1569.w) <= 0.99800002574920654296875;
                    bool _2373;
                    if (_2366)
                    {
                        _2373 = as_type<uint>(_1795.y) != 0u;
                    }
                    else
                    {
                        _2373 = _2366;
                    }
                    float _2375 = _2246.w;
                    float _2377 = _2253.w;
                    float _7463;
                    if (fast::min(_2375, _2377) < 0.5)
                    {
                        float2 _2384 = float2(_1457 - uint2(1u));
                        float2 _2389 = _1548 - (_8618 * _7428);
                        float2 _2392 = _2389 + _8618;
                        bool _2402 = all(fast::clamp(_2389, float2(0.0), _2384) == _2389);
                        bool _2408 = all(fast::clamp(_2392, float2(0.0), _2384) == _2392);
                        float _2412 = fast::max(3.0, 0.100000001490116119384765625 * sqrt(_3054));
                        float _3073 = smoothstep(0.5, 2.0, sqrt(_3044) / _2412);
                        float _3078 = smoothstep(0.5, 2.0, sqrt(_3049) / _2412);
                        float _3083 = fast::clamp((4.0 * _2375) - 1.0, 0.0, 1.0);
                        float _3087 = fast::clamp((4.0 * _2377) - 1.0, 0.0, 1.0);
                        float _7443;
                        if (_2402)
                        {
                            float _7442;
                            if (_2408)
                            {
                                _7442 = _3087 * _3078;
                            }
                            else
                            {
                                _7442 = 1.0;
                            }
                            _7443 = ((1.0 - _3073) * (1.0 - _3083)) * _7442;
                        }
                        else
                        {
                            _7443 = 0.0;
                        }
                        float _7445;
                        if (_2408)
                        {
                            float _7444;
                            if (_2402)
                            {
                                _7444 = _3083 * _3073;
                            }
                            else
                            {
                                _7444 = 1.0;
                            }
                            _7445 = ((1.0 - _3078) * (1.0 - _3087)) * _7444;
                        }
                        else
                        {
                            _7445 = 0.0;
                        }
                        float _7446;
                        if (fast::max(_7443, _7445) > 0.0199999995529651641845703125)
                        {
                            _7446 = fast::clamp((_7428 + (_7445 * _2123)) - (_7443 * _7428), 0.0, 1.0);
                        }
                        else
                        {
                            _7446 = -1.0;
                        }
                        _7463 = _7446;
                    }
                    else
                    {
                        _7463 = -1.0;
                    }
                    bool _2421 = _2246.z > 1.0;
                    bool _2424 = _2253.z > 1.0;
                    float _7462;
                    float _7467;
                    bool _7470;
                    float2 _7474;
                    float2 _7485;
                    float3 _7572;
                    float _7598;
                    if (_2421 != _2424)
                    {
                        float3 _7453;
                        if (_2421)
                        {
                            _7453 = realB.sample(realBSmplr, _2229, level(0.0)).xyz;
                        }
                        else
                        {
                            _7453 = realA.sample(realASmplr, _2235, level(0.0)).xyz;
                        }
                        float3 _2452 = abs((_2421 ? _3023 : _3029) - _7453);
                        bool _2456 = fast::max(_2452.x, fast::max(_2452.y, _2452.z)) < (0.5 * _3039);
                        float _7468;
                        float2 _7482;
                        float2 _7493;
                        float3 _7580;
                        if (_2456)
                        {
                            bool2 _8620 = bool2(_2421);
                            _7580 = _2421 ? _3029 : _3023;
                            _7493 = select(float2(0.0), _2337, _8620);
                            _7482 = select(_2332, float2(0.0), _8620);
                            _7468 = fast::min(_3039, 0.20000000298023223876953125);
                        }
                        else
                        {
                            _7580 = _2315;
                            _7493 = _2337;
                            _7482 = _2332;
                            _7468 = _3039;
                        }
                        _7598 = _2456 ? 0.0 : _2307;
                        _7572 = _7580;
                        _7485 = _7493;
                        _7474 = _7482;
                        _7470 = _2456;
                        _7467 = _7468;
                        _7462 = _2456 ? (-1.0) : _7463;
                    }
                    else
                    {
                        _7598 = _2307;
                        _7572 = _2315;
                        _7485 = _2337;
                        _7474 = _2332;
                        _7470 = false;
                        _7467 = _3039;
                        _7462 = _7463;
                    }
                    bool _7520;
                    bool _7534;
                    float3 _7568;
                    bool _7591;
                    bool _7621;
                    bool _7635;
                    float2 _7649;
                    if (_7462 < 0.0)
                    {
                        float _2475 = fast::max(1.0, 0.000899999984540045261383056640625 * _3054);
                        bool _2482 = (_7470 && _2421) || (_3044 > _2475);
                        bool _2489 = (_7470 && _2424) || (_3049 > _2475);
                        bool _2492 = _2482 && _2489;
                        bool _2503;
                        if (_2492)
                        {
                            float2 _2496 = _7474 - _7485;
                            _2503 = dot(_2496, _2496) < fast::max(1.0, 0.0024999999441206455230712890625 * _3054);
                        }
                        else
                        {
                            _2503 = _2492;
                        }
                        float2 _7651;
                        if (_2503)
                        {
                            _7651 = (_7474 + _7485) * 0.5;
                        }
                        else
                        {
                            _7651 = _7474;
                        }
                        bool _8628 = _2503 ? false : _2489;
                        bool _8629 = _7470 ? false : _2373;
                        _7649 = _7651;
                        _7635 = _8628;
                        _7621 = _2482;
                        _7591 = _8629;
                        _7568 = _7572;
                        _7534 = _2328;
                        _7520 = (_2482 || _8628) || _8629;
                    }
                    else
                    {
                        bool _2520 = _7467 > 0.0470588244497776031494140625;
                        float3 _7583;
                        if (_2520)
                        {
                            _7583 = mix(_3023, _3029, float3(_7462));
                        }
                        else
                        {
                            _7583 = _7572;
                        }
                        _7649 = _7474;
                        _7635 = false;
                        _7621 = false;
                        _7591 = _2373;
                        _7568 = _7583;
                        _7534 = _2520 ? false : _2328;
                        _7520 = false;
                    }
                    _7653 = _7485;
                    _7648 = _7649;
                    _7634 = _7635;
                    _7620 = _7621;
                    _7593 = _7598;
                    _7590 = _7591;
                    _7584 = _7467;
                    _7567 = _7568;
                    _7533 = _7534;
                    _7519 = _7520;
                }
                else
                {
                    _7653 = _2337;
                    _7648 = _2332;
                    _7634 = false;
                    _7620 = false;
                    _7593 = _2307;
                    _7590 = false;
                    _7584 = _3039;
                    _7567 = _2315;
                    _7533 = _2328;
                    _7519 = false;
                }
                bool _7729;
                bool _7751;
                float3 _7755;
                if (_7519)
                {
                    float _2533 = _7584 + 0.0500000007450580596923828125;
                    float _2539 = (_7590 ? 0.25 : 1.0) / (_2533 * _2533);
                    float3 _2544 = _7567 * _2539;
                    float _2549 = _2539 * _7593;
                    float _2555 = _2544.y * _7567.y;
                    float2 _7702;
                    float _7704;
                    float _7706;
                    float _7708;
                    float _7710;
                    float3 _7712;
                    if (_7620 || _7634)
                    {
                        bool _2568 = _7620 && _7634;
                        float2 _2572 = _7620 ? _7648 : _7653;
                        float3 _3177 = realA.sample(realASmplr, (_2141 + (_2572 * _2121)), level(0.0)).xyz;
                        float3 _3183 = realB.sample(realBSmplr, (_2141 + (_2572 * _2125)), level(0.0)).xyz;
                        float3 _7686;
                        float3 _7688;
                        if (_2568)
                        {
                            _7688 = realB.sample(realBSmplr, (_2141 + (_7653 * _2125)), level(0.0)).xyz;
                            _7686 = realA.sample(realASmplr, (_2141 + (_7653 * _2121)), level(0.0)).xyz;
                        }
                        else
                        {
                            _7688 = float3(0.0);
                            _7686 = float3(0.0);
                        }
                        float3 _3204 = _3177 - _3183;
                        float3 _3206 = abs(_3204);
                        float _3208 = fast::max(_3206.x, fast::max(_3206.y, _3206.z)) + 0.0500000007450580596923828125;
                        float _3213 = 1.0 / (_3208 * _3208);
                        float3 _3217 = float3(_7428);
                        float3 _3218 = mix(_3177, _3183, _3217);
                        float3 _3224 = _2544 + (_3218 * _3213);
                        float _3232 = _2549 + (_3213 * dot(_3204, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                        float _3236 = _3218.y;
                        float _3243 = _2555 + ((_3213 * _3236) * _3236);
                        float _3248 = _2539 + _3213;
                        bool _3253 = _3213 > _2539;
                        float _8630 = _3253 ? _3213 : _2539;
                        float2 _8632 = select(_8618, _2572, bool2(_3253));
                        float2 _7703;
                        float _7705;
                        float _7707;
                        float _7709;
                        float _7711;
                        float3 _7713;
                        if (_2568)
                        {
                            float3 _3278 = _7686 - _7688;
                            float3 _3280 = abs(_3278);
                            float _3282 = fast::max(_3280.x, fast::max(_3280.y, _3280.z)) + 0.0500000007450580596923828125;
                            float _3287 = 1.0 / (_3282 * _3282);
                            float3 _3292 = mix(_7686, _7688, _3217);
                            float _3310 = _3292.y;
                            bool _3327 = _3287 > _8630;
                            _7713 = _3224 + (_3292 * _3287);
                            _7711 = _3232 + (_3287 * dot(_3278, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                            _7709 = _3243 + ((_3287 * _3310) * _3310);
                            _7707 = _3248 + _3287;
                            _7705 = _3327 ? _3287 : _8630;
                            _7703 = select(_8632, _7653, bool2(_3327));
                        }
                        else
                        {
                            _7713 = _3224;
                            _7711 = _3232;
                            _7709 = _3243;
                            _7707 = _3248;
                            _7705 = _8630;
                            _7703 = _8632;
                        }
                        _7712 = _7713;
                        _7710 = _7711;
                        _7708 = _7709;
                        _7706 = _7707;
                        _7704 = _7705;
                        _7702 = _7703;
                    }
                    else
                    {
                        _7712 = _2544;
                        _7710 = _2549;
                        _7708 = _2555;
                        _7706 = _2539;
                        _7704 = _2539;
                        _7702 = _8618;
                    }
                    float3 _7722;
                    float _7723;
                    float _7724;
                    float _7725;
                    float2 _7727;
                    if (_7590)
                    {
                        float2 _2621 = float2(as_type<half2>(as_type<uint>(_1795.x)));
                        float2 _2625 = float2(as_type<half2>(as_type<uint>(_1795.y)));
                        float2 _2628 = _2625 - _2621;
                        float _2638 = 2.0 * fast::clamp(dot(_8618 - _2621, _2628) / dot(_2628, _2628), 0.0, 1.0);
                        float3 _3354 = realA.sample(realASmplr, (_2141 + (_2621 * _2121)), level(0.0)).xyz;
                        float3 _3360 = realB.sample(realBSmplr, (_2141 + (_2621 * _2125)), level(0.0)).xyz;
                        float3 _3366 = realA.sample(realASmplr, (_2141 + (_2625 * _2121)), level(0.0)).xyz;
                        float3 _3372 = realB.sample(realBSmplr, (_2141 + (_2625 * _2125)), level(0.0)).xyz;
                        float3 _3381 = _3354 - _3360;
                        float3 _3383 = abs(_3381);
                        float _3385 = fast::max(_3383.x, fast::max(_3383.y, _3383.z)) + 0.0500000007450580596923828125;
                        float _3390 = (1.0 / (_2638 + 0.2999999523162841796875)) / (_3385 * _3385);
                        float3 _3394 = float3(_7428);
                        float3 _3395 = mix(_3354, _3360, _3394);
                        float _3413 = _3395.y;
                        bool _3430 = _3390 > _7704;
                        float3 _3455 = _3366 - _3372;
                        float3 _3457 = abs(_3455);
                        float _3459 = fast::max(_3457.x, fast::max(_3457.y, _3457.z)) + 0.0500000007450580596923828125;
                        float _3464 = (1.0 / (2.2999999523162841796875 - _2638)) / (_3459 * _3459);
                        float3 _3469 = mix(_3366, _3372, _3394);
                        float _3487 = _3469.y;
                        _7727 = select(select(_7702, _2621, bool2(_3430)), _2625, bool2(_3464 > (_3430 ? _3390 : _7704)));
                        _7725 = (_7708 + ((_3390 * _3413) * _3413)) + ((_3464 * _3487) * _3487);
                        _7724 = (_7710 + (_3390 * dot(_3381, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)))) + (_3464 * dot(_3455, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                        _7723 = (_7706 + _3390) + _3464;
                        _7722 = (_7712 + (_3395 * _3390)) + (_3469 * _3464);
                    }
                    else
                    {
                        _7727 = _7702;
                        _7725 = _7708;
                        _7724 = _7710;
                        _7723 = _7706;
                        _7722 = _7712;
                    }
                    float3 _2688 = _7722 / float3(_7723);
                    bool _2697 = abs(_7724) > (_2319 * _7723);
                    bool _2713;
                    if (!_2697)
                    {
                        float _2703 = _2688.y;
                        _2713 = _7725 > (((_2703 * _2703) + 0.001537870033644139766693115234375) * _7723);
                    }
                    else
                    {
                        _2713 = _2697;
                    }
                    float2 _2727 = (flowT0.sample(flowT0Smplr, (_1555 + (_7727 * _2129)), level(0.0)).xy * _1536) - _7727;
                    float2 _2742 = (flowT1.sample(flowT1Smplr, (_1555 + (_7727 * _2133)), level(0.0)).xy * _1536) + _7727;
                    _7755 = _2688;
                    _7751 = fast::min(dot(_2727, _2727), dot(_2742, _2742)) > _2350;
                    _7729 = _2713;
                }
                else
                {
                    float3 _7757;
                    if (_7533 && (!_2355))
                    {
                        float2 _2754 = fract(_2272);
                        float2 _2760 = fract(_2272 / float2(_2279));
                        float2 _2765 = _2754 - (_2754 * _2754);
                        float2 _2770 = _2760 - (_2760 * _2760);
                        float _2796 = dot(_2255 ? _3023 : _3029, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)) - (_7434 * 0.0039215688593685626983642578125);
                        _7757 = _7567 + float3((((_2765.x + _2765.y) / (((0.5 + (2.0 * (_2770.x + _2770.y))) * _2259) * _2259)) * _2796) / (1.0 + (abs(_2796) * 10.0)));
                    }
                    else
                    {
                        _7757 = _7567;
                    }
                    _7755 = _7757;
                    _7751 = _2355;
                    _7729 = _2320;
                }
                _7754 = _7755;
                _7748 = _7751;
                _7728 = _7729;
            }
            else
            {
                _7754 = _2315;
                _7748 = false;
                _7728 = _2320;
            }
            bool _2813 = _7728 || _7748;
            bool _2814 = simd_any(_2813);
            bool _2821;
            if (!_2814)
            {
                _2821 = gl_NumSubgroups > 1u;
            }
            else
            {
                _2821 = _2814;
            }
            if (_2821)
            {
                middle_image.write(float4(_7754, _2182 ? _7762 : 0.0), uint2(int2(gl_GlobalInvocationID.xy)));
            }
            uint _7799;
            if (_2814)
            {
                uint4 _2875 = spvSubgroupBallot(_2813);
                uint _2876 = spvSubgroupBallotBitCount(_2875, gl_SubgroupSize);
                bool _2877 = simd_is_first();
                if (_2877)
                {
                    uint _2908 = atomic_fetch_add_explicit((device atomic_uint*)&_1330.c_words[((gl_GlobalInvocationID.y >> uint(4)) * ((_1461 + 15u) >> uint(4))) + (gl_GlobalInvocationID.x >> uint(4))], _2876 << ((gl_GlobalInvocationID.x & 8u) | ((gl_GlobalInvocationID.y & 8u) << uint(1))), memory_order_relaxed);
                }
                _7799 = _2876;
            }
            else
            {
                _7799 = 0u;
            }
            if (_7799 >= 20u)
            {
                break;
            }
            float3 _7811;
            if (_2182 && _2322)
            {
                int2 _2923 = int2(gl_GlobalInvocationID.xy);
                float3 _2926 = realA.read(uint2(_2923), 0).xyz;
                float3 _2932 = realB.read(uint2(_2923), 0).xyz;
                float3 _2937 = abs(_2926 - _2932);
                _7811 = _7754 + ((((_2926 + _2932) * 0.5) - _7754) * (_7762 * (fast::min(_2168, 1.0) * exp(fast::max(fast::max(_2937.x, fast::max(_2937.y, _2937.z)) - (0.1500000059604644775390625 * fast::clamp(_2168 - 1.0, 0.0, 1.0)), 0.0) * (-16.666667938232421875)))));
            }
            else
            {
                _7811 = _7754;
            }
            out_image.write(float4(_7811, 1.0), uint2(int2(gl_GlobalInvocationID.xy)));
            break;
        } while(false);
        float _7813;
        if (_1920)
        {
            _7813 = DF_TIME1;
        }
        else
        {
            _7813 = pc.p.x;
        }
        do
        {
            float _3762 = -_7813;
            float2 _3764 = _2109 * _3762;
            float _3766 = 1.0 - _7813;
            float2 _3768 = _2109 * _3766;
            float2 _3772 = _1545 * _3762;
            float2 _3776 = _1545 * _3766;
            float2 _3809 = (_1572 * (_1536 * _3766)) - (_1575 * (_1536 * _7813));
            float _3818 = fast::max(abs(_3809.x), abs(_3809.y));
            bool _3820 = _3818 < 0.125;
            float2 _8642 = select(_3809, float2(0.0), bool2(_3820));
            float _8149;
            if (_2185 && (_3818 > 12.0))
            {
                int2 _3835 = int2(gl_GlobalInvocationID.xy);
                float2 _3842 = _8642 * _2109;
                float3 _3846 = abs(realA.read(uint2(_3835), 0).xyz - realB.sample(realBSmplr, (_2141 + _3842), level(0.0)).xyz);
                float3 _3860 = abs(realB.read(uint2(_3835), 0).xyz - realA.sample(realASmplr, (_2141 - _3842), level(0.0)).xyz);
                _8149 = smoothstep(0.0199999995529651641845703125, 0.07999999821186065673828125, fast::min(fast::max(_3846.x, fast::max(_3846.y, _3846.z)), fast::max(_3860.x, fast::max(_3860.y, _3860.z))));
            }
            else
            {
                _8149 = 1.0;
            }
            float2 _3872 = _2141 + (_8642 * _3764);
            float3 _4666 = realA.sample(realASmplr, _3872, level(0.0)).xyz;
            float2 _3878 = _2141 + (_8642 * _3768);
            float3 _4672 = realB.sample(realBSmplr, _3878, level(0.0)).xyz;
            float3 _3882 = _4666 - _4672;
            float4 _3889 = flowT0.sample(flowT0Smplr, (_1555 + (_8642 * _3772)), level(0.0));
            float4 _3896 = flowT1.sample(flowT1Smplr, (_1555 + (_8642 * _3776)), level(0.0));
            bool _3898 = _7813 <= 0.5;
            float2 _3915 = _1548 + (_8642 * (_3898 ? _3762 : _3766));
            float2 _3919 = float2(int2(texA.get_width(), texA.get_height()));
            float2 _3929 = (_3915 / (_3919 * _2279)) + (float2(0.5) / _3919);
            float _7821;
            if (((_2257 ^ (_3898 ? 0 : 1)) & 1) != 0)
            {
                _7821 = texB.sample(texBSmplr, _3929, level(0.0)).x;
            }
            else
            {
                _7821 = texA.sample(texASmplr, _3929, level(0.0)).x;
            }
            float _3950 = dot(_3882, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875));
            float3 _3952 = abs(_3882);
            float _4682 = fast::max(_3952.x, fast::max(_3952.y, _3952.z));
            float3 _3958 = _4666 - (_3882 * _7813);
            bool _3963 = abs(_3950) > _2319;
            bool _3965 = !_3820;
            bool _8115;
            bool _8135;
            float3 _8141;
            if (_3965)
            {
                bool _3971 = (!_3963) && (_3818 < 48.0);
                float2 _3975 = _3889.xy * _1536;
                float2 _3980 = _3896.xy * (-_1536);
                float2 _3983 = _3975 - _8642;
                float _4687 = dot(_3983, _3983);
                float2 _3987 = _3980 - _8642;
                float _4692 = dot(_3987, _3987);
                float _3993 = pc.p.z * pc.p.z;
                bool _3998 = fast::min(_4687, _4692) > _3993;
                bool _7906;
                bool _7920;
                float3 _7954;
                float _7971;
                bool _7977;
                float _7980;
                bool _8007;
                bool _8021;
                float2 _8035;
                float2 _8040;
                if (_4682 >= 0.0199999995529651641845703125)
                {
                    float _4697 = dot(_8642, _8642);
                    bool _4009 = fast::min(_1566.w, _1569.w) <= 0.99800002574920654296875;
                    bool _4016;
                    if (_4009)
                    {
                        _4016 = as_type<uint>(_1795.y) != 0u;
                    }
                    else
                    {
                        _4016 = _4009;
                    }
                    float _4018 = _3889.w;
                    float _4020 = _3896.w;
                    float _7850;
                    if (fast::min(_4018, _4020) < 0.5)
                    {
                        float2 _4027 = float2(_1457 - uint2(1u));
                        float2 _4032 = _1548 - (_8642 * _7813);
                        float2 _4035 = _4032 + _8642;
                        bool _4045 = all(fast::clamp(_4032, float2(0.0), _4027) == _4032);
                        bool _4051 = all(fast::clamp(_4035, float2(0.0), _4027) == _4035);
                        float _4055 = fast::max(3.0, 0.100000001490116119384765625 * sqrt(_4697));
                        float _4716 = smoothstep(0.5, 2.0, sqrt(_4687) / _4055);
                        float _4721 = smoothstep(0.5, 2.0, sqrt(_4692) / _4055);
                        float _4726 = fast::clamp((4.0 * _4018) - 1.0, 0.0, 1.0);
                        float _4730 = fast::clamp((4.0 * _4020) - 1.0, 0.0, 1.0);
                        float _7830;
                        if (_4045)
                        {
                            float _7829;
                            if (_4051)
                            {
                                _7829 = _4730 * _4721;
                            }
                            else
                            {
                                _7829 = 1.0;
                            }
                            _7830 = ((1.0 - _4716) * (1.0 - _4726)) * _7829;
                        }
                        else
                        {
                            _7830 = 0.0;
                        }
                        float _7832;
                        if (_4051)
                        {
                            float _7831;
                            if (_4045)
                            {
                                _7831 = _4726 * _4716;
                            }
                            else
                            {
                                _7831 = 1.0;
                            }
                            _7832 = ((1.0 - _4721) * (1.0 - _4730)) * _7831;
                        }
                        else
                        {
                            _7832 = 0.0;
                        }
                        float _7833;
                        if (fast::max(_7830, _7832) > 0.0199999995529651641845703125)
                        {
                            _7833 = fast::clamp((_7813 + (_7832 * _3766)) - (_7830 * _7813), 0.0, 1.0);
                        }
                        else
                        {
                            _7833 = -1.0;
                        }
                        _7850 = _7833;
                    }
                    else
                    {
                        _7850 = -1.0;
                    }
                    bool _4064 = _3889.z > 1.0;
                    bool _4067 = _3896.z > 1.0;
                    float _7849;
                    float _7854;
                    bool _7857;
                    float2 _7861;
                    float2 _7872;
                    float3 _7959;
                    float _7985;
                    if (_4064 != _4067)
                    {
                        float3 _7840;
                        if (_4064)
                        {
                            _7840 = realB.sample(realBSmplr, _3872, level(0.0)).xyz;
                        }
                        else
                        {
                            _7840 = realA.sample(realASmplr, _3878, level(0.0)).xyz;
                        }
                        float3 _4095 = abs((_4064 ? _4666 : _4672) - _7840);
                        bool _4099 = fast::max(_4095.x, fast::max(_4095.y, _4095.z)) < (0.5 * _4682);
                        float _7855;
                        float2 _7869;
                        float2 _7880;
                        float3 _7967;
                        if (_4099)
                        {
                            bool2 _8644 = bool2(_4064);
                            _7967 = _4064 ? _4672 : _4666;
                            _7880 = select(float2(0.0), _3980, _8644);
                            _7869 = select(_3975, float2(0.0), _8644);
                            _7855 = fast::min(_4682, 0.20000000298023223876953125);
                        }
                        else
                        {
                            _7967 = _3958;
                            _7880 = _3980;
                            _7869 = _3975;
                            _7855 = _4682;
                        }
                        _7985 = _4099 ? 0.0 : _3950;
                        _7959 = _7967;
                        _7872 = _7880;
                        _7861 = _7869;
                        _7857 = _4099;
                        _7854 = _7855;
                        _7849 = _4099 ? (-1.0) : _7850;
                    }
                    else
                    {
                        _7985 = _3950;
                        _7959 = _3958;
                        _7872 = _3980;
                        _7861 = _3975;
                        _7857 = false;
                        _7854 = _4682;
                        _7849 = _7850;
                    }
                    bool _7907;
                    bool _7921;
                    float3 _7955;
                    bool _7978;
                    bool _8008;
                    bool _8022;
                    float2 _8036;
                    if (_7849 < 0.0)
                    {
                        float _4118 = fast::max(1.0, 0.000899999984540045261383056640625 * _4697);
                        bool _4125 = (_7857 && _4064) || (_4687 > _4118);
                        bool _4132 = (_7857 && _4067) || (_4692 > _4118);
                        bool _4135 = _4125 && _4132;
                        bool _4146;
                        if (_4135)
                        {
                            float2 _4139 = _7861 - _7872;
                            _4146 = dot(_4139, _4139) < fast::max(1.0, 0.0024999999441206455230712890625 * _4697);
                        }
                        else
                        {
                            _4146 = _4135;
                        }
                        float2 _8038;
                        if (_4146)
                        {
                            _8038 = (_7861 + _7872) * 0.5;
                        }
                        else
                        {
                            _8038 = _7861;
                        }
                        bool _8652 = _4146 ? false : _4132;
                        bool _8653 = _7857 ? false : _4016;
                        _8036 = _8038;
                        _8022 = _8652;
                        _8008 = _4125;
                        _7978 = _8653;
                        _7955 = _7959;
                        _7921 = _3971;
                        _7907 = (_4125 || _8652) || _8653;
                    }
                    else
                    {
                        bool _4163 = _7854 > 0.0470588244497776031494140625;
                        float3 _7970;
                        if (_4163)
                        {
                            _7970 = mix(_4666, _4672, float3(_7849));
                        }
                        else
                        {
                            _7970 = _7959;
                        }
                        _8036 = _7861;
                        _8022 = false;
                        _8008 = false;
                        _7978 = _4016;
                        _7955 = _7970;
                        _7921 = _4163 ? false : _3971;
                        _7907 = false;
                    }
                    _8040 = _7872;
                    _8035 = _8036;
                    _8021 = _8022;
                    _8007 = _8008;
                    _7980 = _7985;
                    _7977 = _7978;
                    _7971 = _7854;
                    _7954 = _7955;
                    _7920 = _7921;
                    _7906 = _7907;
                }
                else
                {
                    _8040 = _3980;
                    _8035 = _3975;
                    _8021 = false;
                    _8007 = false;
                    _7980 = _3950;
                    _7977 = false;
                    _7971 = _4682;
                    _7954 = _3958;
                    _7920 = _3971;
                    _7906 = false;
                }
                bool _8116;
                bool _8138;
                float3 _8142;
                if (_7906)
                {
                    float _4176 = _7971 + 0.0500000007450580596923828125;
                    float _4182 = (_7977 ? 0.25 : 1.0) / (_4176 * _4176);
                    float3 _4187 = _7954 * _4182;
                    float _4192 = _4182 * _7980;
                    float _4198 = _4187.y * _7954.y;
                    float2 _8089;
                    float _8091;
                    float _8093;
                    float _8095;
                    float _8097;
                    float3 _8099;
                    if (_8007 || _8021)
                    {
                        bool _4211 = _8007 && _8021;
                        float2 _4215 = _8007 ? _8035 : _8040;
                        float3 _4820 = realA.sample(realASmplr, (_2141 + (_4215 * _3764)), level(0.0)).xyz;
                        float3 _4826 = realB.sample(realBSmplr, (_2141 + (_4215 * _3768)), level(0.0)).xyz;
                        float3 _8073;
                        float3 _8075;
                        if (_4211)
                        {
                            _8075 = realB.sample(realBSmplr, (_2141 + (_8040 * _3768)), level(0.0)).xyz;
                            _8073 = realA.sample(realASmplr, (_2141 + (_8040 * _3764)), level(0.0)).xyz;
                        }
                        else
                        {
                            _8075 = float3(0.0);
                            _8073 = float3(0.0);
                        }
                        float3 _4847 = _4820 - _4826;
                        float3 _4849 = abs(_4847);
                        float _4851 = fast::max(_4849.x, fast::max(_4849.y, _4849.z)) + 0.0500000007450580596923828125;
                        float _4856 = 1.0 / (_4851 * _4851);
                        float3 _4860 = float3(_7813);
                        float3 _4861 = mix(_4820, _4826, _4860);
                        float3 _4867 = _4187 + (_4861 * _4856);
                        float _4875 = _4192 + (_4856 * dot(_4847, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                        float _4879 = _4861.y;
                        float _4886 = _4198 + ((_4856 * _4879) * _4879);
                        float _4891 = _4182 + _4856;
                        bool _4896 = _4856 > _4182;
                        float _8654 = _4896 ? _4856 : _4182;
                        float2 _8656 = select(_8642, _4215, bool2(_4896));
                        float2 _8090;
                        float _8092;
                        float _8094;
                        float _8096;
                        float _8098;
                        float3 _8100;
                        if (_4211)
                        {
                            float3 _4921 = _8073 - _8075;
                            float3 _4923 = abs(_4921);
                            float _4925 = fast::max(_4923.x, fast::max(_4923.y, _4923.z)) + 0.0500000007450580596923828125;
                            float _4930 = 1.0 / (_4925 * _4925);
                            float3 _4935 = mix(_8073, _8075, _4860);
                            float _4953 = _4935.y;
                            bool _4970 = _4930 > _8654;
                            _8100 = _4867 + (_4935 * _4930);
                            _8098 = _4875 + (_4930 * dot(_4921, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                            _8096 = _4886 + ((_4930 * _4953) * _4953);
                            _8094 = _4891 + _4930;
                            _8092 = _4970 ? _4930 : _8654;
                            _8090 = select(_8656, _8040, bool2(_4970));
                        }
                        else
                        {
                            _8100 = _4867;
                            _8098 = _4875;
                            _8096 = _4886;
                            _8094 = _4891;
                            _8092 = _8654;
                            _8090 = _8656;
                        }
                        _8099 = _8100;
                        _8097 = _8098;
                        _8095 = _8096;
                        _8093 = _8094;
                        _8091 = _8092;
                        _8089 = _8090;
                    }
                    else
                    {
                        _8099 = _4187;
                        _8097 = _4192;
                        _8095 = _4198;
                        _8093 = _4182;
                        _8091 = _4182;
                        _8089 = _8642;
                    }
                    float3 _8109;
                    float _8110;
                    float _8111;
                    float _8112;
                    float2 _8114;
                    if (_7977)
                    {
                        float2 _4264 = float2(as_type<half2>(as_type<uint>(_1795.x)));
                        float2 _4268 = float2(as_type<half2>(as_type<uint>(_1795.y)));
                        float2 _4271 = _4268 - _4264;
                        float _4281 = 2.0 * fast::clamp(dot(_8642 - _4264, _4271) / dot(_4271, _4271), 0.0, 1.0);
                        float3 _4997 = realA.sample(realASmplr, (_2141 + (_4264 * _3764)), level(0.0)).xyz;
                        float3 _5003 = realB.sample(realBSmplr, (_2141 + (_4264 * _3768)), level(0.0)).xyz;
                        float3 _5009 = realA.sample(realASmplr, (_2141 + (_4268 * _3764)), level(0.0)).xyz;
                        float3 _5015 = realB.sample(realBSmplr, (_2141 + (_4268 * _3768)), level(0.0)).xyz;
                        float3 _5024 = _4997 - _5003;
                        float3 _5026 = abs(_5024);
                        float _5028 = fast::max(_5026.x, fast::max(_5026.y, _5026.z)) + 0.0500000007450580596923828125;
                        float _5033 = (1.0 / (_4281 + 0.2999999523162841796875)) / (_5028 * _5028);
                        float3 _5037 = float3(_7813);
                        float3 _5038 = mix(_4997, _5003, _5037);
                        float _5056 = _5038.y;
                        bool _5073 = _5033 > _8091;
                        float3 _5098 = _5009 - _5015;
                        float3 _5100 = abs(_5098);
                        float _5102 = fast::max(_5100.x, fast::max(_5100.y, _5100.z)) + 0.0500000007450580596923828125;
                        float _5107 = (1.0 / (2.2999999523162841796875 - _4281)) / (_5102 * _5102);
                        float3 _5112 = mix(_5009, _5015, _5037);
                        float _5130 = _5112.y;
                        _8114 = select(select(_8089, _4264, bool2(_5073)), _4268, bool2(_5107 > (_5073 ? _5033 : _8091)));
                        _8112 = (_8095 + ((_5033 * _5056) * _5056)) + ((_5107 * _5130) * _5130);
                        _8111 = (_8097 + (_5033 * dot(_5024, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)))) + (_5107 * dot(_5098, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                        _8110 = (_8093 + _5033) + _5107;
                        _8109 = (_8099 + (_5038 * _5033)) + (_5112 * _5107);
                    }
                    else
                    {
                        _8114 = _8089;
                        _8112 = _8095;
                        _8111 = _8097;
                        _8110 = _8093;
                        _8109 = _8099;
                    }
                    float3 _4331 = _8109 / float3(_8110);
                    bool _4340 = abs(_8111) > (_2319 * _8110);
                    bool _4356;
                    if (!_4340)
                    {
                        float _4346 = _4331.y;
                        _4356 = _8112 > (((_4346 * _4346) + 0.001537870033644139766693115234375) * _8110);
                    }
                    else
                    {
                        _4356 = _4340;
                    }
                    float2 _4370 = (flowT0.sample(flowT0Smplr, (_1555 + (_8114 * _3772)), level(0.0)).xy * _1536) - _8114;
                    float2 _4385 = (flowT1.sample(flowT1Smplr, (_1555 + (_8114 * _3776)), level(0.0)).xy * _1536) + _8114;
                    _8142 = _4331;
                    _8138 = fast::min(dot(_4370, _4370), dot(_4385, _4385)) > _3993;
                    _8116 = _4356;
                }
                else
                {
                    float3 _8144;
                    if (_7920 && (!_3998))
                    {
                        float2 _4397 = fract(_3915);
                        float2 _4403 = fract(_3915 / float2(_2279));
                        float2 _4408 = _4397 - (_4397 * _4397);
                        float2 _4413 = _4403 - (_4403 * _4403);
                        float _4439 = dot(_3898 ? _4666 : _4672, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)) - (_7821 * 0.0039215688593685626983642578125);
                        _8144 = _7954 + float3((((_4408.x + _4408.y) / (((0.5 + (2.0 * (_4413.x + _4413.y))) * _2259) * _2259)) * _4439) / (1.0 + (abs(_4439) * 10.0)));
                    }
                    else
                    {
                        _8144 = _7954;
                    }
                    _8142 = _8144;
                    _8138 = _3998;
                    _8116 = _3963;
                }
                _8141 = _8142;
                _8135 = _8138;
                _8115 = _8116;
            }
            else
            {
                _8141 = _3958;
                _8135 = false;
                _8115 = _3963;
            }
            bool _4456 = _8115 || _8135;
            bool _4457 = simd_any(_4456);
            bool _4464;
            if (!_4457)
            {
                _4464 = gl_NumSubgroups > 1u;
            }
            else
            {
                _4464 = _4457;
            }
            if (_4464)
            {
                middle_image1.write(float4(_8141, _2182 ? _8149 : 0.0), uint2(int2(gl_GlobalInvocationID.xy)));
            }
            uint _8186;
            if (_4457)
            {
                uint4 _4518 = spvSubgroupBallot(_4456);
                uint _4519 = spvSubgroupBallotBitCount(_4518, gl_SubgroupSize);
                bool _4520 = simd_is_first();
                if (_4520)
                {
                    uint _4551 = atomic_fetch_add_explicit((device atomic_uint*)&_1330.c_words[uint(pc.a.z) + (((gl_GlobalInvocationID.y >> uint(4)) * ((_1461 + 15u) >> uint(4))) + (gl_GlobalInvocationID.x >> uint(4)))], _4519 << ((gl_GlobalInvocationID.x & 8u) | ((gl_GlobalInvocationID.y & 8u) << uint(1))), memory_order_relaxed);
                }
                _8186 = _4519;
            }
            else
            {
                _8186 = 0u;
            }
            if (_8186 >= 20u)
            {
                break;
            }
            float3 _8198;
            if (_2182 && _3965)
            {
                int2 _4566 = int2(gl_GlobalInvocationID.xy);
                float3 _4569 = realA.read(uint2(_4566), 0).xyz;
                float3 _4575 = realB.read(uint2(_4566), 0).xyz;
                float3 _4580 = abs(_4569 - _4575);
                _8198 = _8141 + ((((_4569 + _4575) * 0.5) - _8141) * (_8149 * (fast::min(_2168, 1.0) * exp(fast::max(fast::max(_4580.x, fast::max(_4580.y, _4580.z)) - (0.1500000059604644775390625 * fast::clamp(_2168 - 1.0, 0.0, 1.0)), 0.0) * (-16.666667938232421875)))));
            }
            else
            {
                _8198 = _8141;
            }
            out_image1.write(float4(_8198, 1.0), uint2(int2(gl_GlobalInvocationID.xy)));
            break;
        } while(false);
        if (_1804)
        {
            float _8199;
            if (_1920)
            {
                _8199 = DF_TIME2;
            }
            else
            {
                _8199 = as_type<float>(pc.c.y);
            }
            do
            {
                float _5405 = -_8199;
                float2 _5407 = _2109 * _5405;
                float _5409 = 1.0 - _8199;
                float2 _5411 = _2109 * _5409;
                float2 _5415 = _1545 * _5405;
                float2 _5419 = _1545 * _5409;
                float2 _5452 = (_1572 * (_1536 * _5409)) - (_1575 * (_1536 * _8199));
                float _5461 = fast::max(abs(_5452.x), abs(_5452.y));
                bool _5463 = _5461 < 0.125;
                float2 _8666 = select(_5452, float2(0.0), bool2(_5463));
                float _8536;
                if (_2185 && (_5461 > 12.0))
                {
                    int2 _5478 = int2(gl_GlobalInvocationID.xy);
                    float2 _5485 = _8666 * _2109;
                    float3 _5489 = abs(realA.read(uint2(_5478), 0).xyz - realB.sample(realBSmplr, (_2141 + _5485), level(0.0)).xyz);
                    float3 _5503 = abs(realB.read(uint2(_5478), 0).xyz - realA.sample(realASmplr, (_2141 - _5485), level(0.0)).xyz);
                    _8536 = smoothstep(0.0199999995529651641845703125, 0.07999999821186065673828125, fast::min(fast::max(_5489.x, fast::max(_5489.y, _5489.z)), fast::max(_5503.x, fast::max(_5503.y, _5503.z))));
                }
                else
                {
                    _8536 = 1.0;
                }
                float2 _5515 = _2141 + (_8666 * _5407);
                float3 _6309 = realA.sample(realASmplr, _5515, level(0.0)).xyz;
                float2 _5521 = _2141 + (_8666 * _5411);
                float3 _6315 = realB.sample(realBSmplr, _5521, level(0.0)).xyz;
                float3 _5525 = _6309 - _6315;
                float4 _5532 = flowT0.sample(flowT0Smplr, (_1555 + (_8666 * _5415)), level(0.0));
                float4 _5539 = flowT1.sample(flowT1Smplr, (_1555 + (_8666 * _5419)), level(0.0));
                bool _5541 = _8199 <= 0.5;
                float2 _5558 = _1548 + (_8666 * (_5541 ? _5405 : _5409));
                float2 _5562 = float2(int2(texA.get_width(), texA.get_height()));
                float2 _5572 = (_5558 / (_5562 * _2279)) + (float2(0.5) / _5562);
                float _8208;
                if (((_2257 ^ (_5541 ? 0 : 1)) & 1) != 0)
                {
                    _8208 = texB.sample(texBSmplr, _5572, level(0.0)).x;
                }
                else
                {
                    _8208 = texA.sample(texASmplr, _5572, level(0.0)).x;
                }
                float _5593 = dot(_5525, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875));
                float3 _5595 = abs(_5525);
                float _6325 = fast::max(_5595.x, fast::max(_5595.y, _5595.z));
                float3 _5601 = _6309 - (_5525 * _8199);
                bool _5606 = abs(_5593) > _2319;
                bool _5608 = !_5463;
                bool _8502;
                bool _8522;
                float3 _8528;
                if (_5608)
                {
                    bool _5614 = (!_5606) && (_5461 < 48.0);
                    float2 _5618 = _5532.xy * _1536;
                    float2 _5623 = _5539.xy * (-_1536);
                    float2 _5626 = _5618 - _8666;
                    float _6330 = dot(_5626, _5626);
                    float2 _5630 = _5623 - _8666;
                    float _6335 = dot(_5630, _5630);
                    float _5636 = pc.p.z * pc.p.z;
                    bool _5641 = fast::min(_6330, _6335) > _5636;
                    bool _8293;
                    bool _8307;
                    float3 _8341;
                    float _8358;
                    bool _8364;
                    float _8367;
                    bool _8394;
                    bool _8408;
                    float2 _8422;
                    float2 _8427;
                    if (_6325 >= 0.0199999995529651641845703125)
                    {
                        float _6340 = dot(_8666, _8666);
                        bool _5652 = fast::min(_1566.w, _1569.w) <= 0.99800002574920654296875;
                        bool _5659;
                        if (_5652)
                        {
                            _5659 = as_type<uint>(_1795.y) != 0u;
                        }
                        else
                        {
                            _5659 = _5652;
                        }
                        float _5661 = _5532.w;
                        float _5663 = _5539.w;
                        float _8237;
                        if (fast::min(_5661, _5663) < 0.5)
                        {
                            float2 _5670 = float2(_1457 - uint2(1u));
                            float2 _5675 = _1548 - (_8666 * _8199);
                            float2 _5678 = _5675 + _8666;
                            bool _5688 = all(fast::clamp(_5675, float2(0.0), _5670) == _5675);
                            bool _5694 = all(fast::clamp(_5678, float2(0.0), _5670) == _5678);
                            float _5698 = fast::max(3.0, 0.100000001490116119384765625 * sqrt(_6340));
                            float _6359 = smoothstep(0.5, 2.0, sqrt(_6330) / _5698);
                            float _6364 = smoothstep(0.5, 2.0, sqrt(_6335) / _5698);
                            float _6369 = fast::clamp((4.0 * _5661) - 1.0, 0.0, 1.0);
                            float _6373 = fast::clamp((4.0 * _5663) - 1.0, 0.0, 1.0);
                            float _8217;
                            if (_5688)
                            {
                                float _8216;
                                if (_5694)
                                {
                                    _8216 = _6373 * _6364;
                                }
                                else
                                {
                                    _8216 = 1.0;
                                }
                                _8217 = ((1.0 - _6359) * (1.0 - _6369)) * _8216;
                            }
                            else
                            {
                                _8217 = 0.0;
                            }
                            float _8219;
                            if (_5694)
                            {
                                float _8218;
                                if (_5688)
                                {
                                    _8218 = _6369 * _6359;
                                }
                                else
                                {
                                    _8218 = 1.0;
                                }
                                _8219 = ((1.0 - _6364) * (1.0 - _6373)) * _8218;
                            }
                            else
                            {
                                _8219 = 0.0;
                            }
                            float _8220;
                            if (fast::max(_8217, _8219) > 0.0199999995529651641845703125)
                            {
                                _8220 = fast::clamp((_8199 + (_8219 * _5409)) - (_8217 * _8199), 0.0, 1.0);
                            }
                            else
                            {
                                _8220 = -1.0;
                            }
                            _8237 = _8220;
                        }
                        else
                        {
                            _8237 = -1.0;
                        }
                        bool _5707 = _5532.z > 1.0;
                        bool _5710 = _5539.z > 1.0;
                        float _8236;
                        float _8241;
                        bool _8244;
                        float2 _8248;
                        float2 _8259;
                        float3 _8346;
                        float _8372;
                        if (_5707 != _5710)
                        {
                            float3 _8227;
                            if (_5707)
                            {
                                _8227 = realB.sample(realBSmplr, _5515, level(0.0)).xyz;
                            }
                            else
                            {
                                _8227 = realA.sample(realASmplr, _5521, level(0.0)).xyz;
                            }
                            float3 _5738 = abs((_5707 ? _6309 : _6315) - _8227);
                            bool _5742 = fast::max(_5738.x, fast::max(_5738.y, _5738.z)) < (0.5 * _6325);
                            float _8242;
                            float2 _8256;
                            float2 _8267;
                            float3 _8354;
                            if (_5742)
                            {
                                bool2 _8668 = bool2(_5707);
                                _8354 = _5707 ? _6315 : _6309;
                                _8267 = select(float2(0.0), _5623, _8668);
                                _8256 = select(_5618, float2(0.0), _8668);
                                _8242 = fast::min(_6325, 0.20000000298023223876953125);
                            }
                            else
                            {
                                _8354 = _5601;
                                _8267 = _5623;
                                _8256 = _5618;
                                _8242 = _6325;
                            }
                            _8372 = _5742 ? 0.0 : _5593;
                            _8346 = _8354;
                            _8259 = _8267;
                            _8248 = _8256;
                            _8244 = _5742;
                            _8241 = _8242;
                            _8236 = _5742 ? (-1.0) : _8237;
                        }
                        else
                        {
                            _8372 = _5593;
                            _8346 = _5601;
                            _8259 = _5623;
                            _8248 = _5618;
                            _8244 = false;
                            _8241 = _6325;
                            _8236 = _8237;
                        }
                        bool _8294;
                        bool _8308;
                        float3 _8342;
                        bool _8365;
                        bool _8395;
                        bool _8409;
                        float2 _8423;
                        if (_8236 < 0.0)
                        {
                            float _5761 = fast::max(1.0, 0.000899999984540045261383056640625 * _6340);
                            bool _5768 = (_8244 && _5707) || (_6330 > _5761);
                            bool _5775 = (_8244 && _5710) || (_6335 > _5761);
                            bool _5778 = _5768 && _5775;
                            bool _5789;
                            if (_5778)
                            {
                                float2 _5782 = _8248 - _8259;
                                _5789 = dot(_5782, _5782) < fast::max(1.0, 0.0024999999441206455230712890625 * _6340);
                            }
                            else
                            {
                                _5789 = _5778;
                            }
                            float2 _8425;
                            if (_5789)
                            {
                                _8425 = (_8248 + _8259) * 0.5;
                            }
                            else
                            {
                                _8425 = _8248;
                            }
                            bool _8676 = _5789 ? false : _5775;
                            bool _8677 = _8244 ? false : _5659;
                            _8423 = _8425;
                            _8409 = _8676;
                            _8395 = _5768;
                            _8365 = _8677;
                            _8342 = _8346;
                            _8308 = _5614;
                            _8294 = (_5768 || _8676) || _8677;
                        }
                        else
                        {
                            bool _5806 = _8241 > 0.0470588244497776031494140625;
                            float3 _8357;
                            if (_5806)
                            {
                                _8357 = mix(_6309, _6315, float3(_8236));
                            }
                            else
                            {
                                _8357 = _8346;
                            }
                            _8423 = _8248;
                            _8409 = false;
                            _8395 = false;
                            _8365 = _5659;
                            _8342 = _8357;
                            _8308 = _5806 ? false : _5614;
                            _8294 = false;
                        }
                        _8427 = _8259;
                        _8422 = _8423;
                        _8408 = _8409;
                        _8394 = _8395;
                        _8367 = _8372;
                        _8364 = _8365;
                        _8358 = _8241;
                        _8341 = _8342;
                        _8307 = _8308;
                        _8293 = _8294;
                    }
                    else
                    {
                        _8427 = _5623;
                        _8422 = _5618;
                        _8408 = false;
                        _8394 = false;
                        _8367 = _5593;
                        _8364 = false;
                        _8358 = _6325;
                        _8341 = _5601;
                        _8307 = _5614;
                        _8293 = false;
                    }
                    bool _8503;
                    bool _8525;
                    float3 _8529;
                    if (_8293)
                    {
                        float _5819 = _8358 + 0.0500000007450580596923828125;
                        float _5825 = (_8364 ? 0.25 : 1.0) / (_5819 * _5819);
                        float3 _5830 = _8341 * _5825;
                        float _5835 = _5825 * _8367;
                        float _5841 = _5830.y * _8341.y;
                        float2 _8476;
                        float _8478;
                        float _8480;
                        float _8482;
                        float _8484;
                        float3 _8486;
                        if (_8394 || _8408)
                        {
                            bool _5854 = _8394 && _8408;
                            float2 _5858 = _8394 ? _8422 : _8427;
                            float3 _6463 = realA.sample(realASmplr, (_2141 + (_5858 * _5407)), level(0.0)).xyz;
                            float3 _6469 = realB.sample(realBSmplr, (_2141 + (_5858 * _5411)), level(0.0)).xyz;
                            float3 _8460;
                            float3 _8462;
                            if (_5854)
                            {
                                _8462 = realB.sample(realBSmplr, (_2141 + (_8427 * _5411)), level(0.0)).xyz;
                                _8460 = realA.sample(realASmplr, (_2141 + (_8427 * _5407)), level(0.0)).xyz;
                            }
                            else
                            {
                                _8462 = float3(0.0);
                                _8460 = float3(0.0);
                            }
                            float3 _6490 = _6463 - _6469;
                            float3 _6492 = abs(_6490);
                            float _6494 = fast::max(_6492.x, fast::max(_6492.y, _6492.z)) + 0.0500000007450580596923828125;
                            float _6499 = 1.0 / (_6494 * _6494);
                            float3 _6503 = float3(_8199);
                            float3 _6504 = mix(_6463, _6469, _6503);
                            float3 _6510 = _5830 + (_6504 * _6499);
                            float _6518 = _5835 + (_6499 * dot(_6490, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                            float _6522 = _6504.y;
                            float _6529 = _5841 + ((_6499 * _6522) * _6522);
                            float _6534 = _5825 + _6499;
                            bool _6539 = _6499 > _5825;
                            float _8678 = _6539 ? _6499 : _5825;
                            float2 _8680 = select(_8666, _5858, bool2(_6539));
                            float2 _8477;
                            float _8479;
                            float _8481;
                            float _8483;
                            float _8485;
                            float3 _8487;
                            if (_5854)
                            {
                                float3 _6564 = _8460 - _8462;
                                float3 _6566 = abs(_6564);
                                float _6568 = fast::max(_6566.x, fast::max(_6566.y, _6566.z)) + 0.0500000007450580596923828125;
                                float _6573 = 1.0 / (_6568 * _6568);
                                float3 _6578 = mix(_8460, _8462, _6503);
                                float _6596 = _6578.y;
                                bool _6613 = _6573 > _8678;
                                _8487 = _6510 + (_6578 * _6573);
                                _8485 = _6518 + (_6573 * dot(_6564, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                                _8483 = _6529 + ((_6573 * _6596) * _6596);
                                _8481 = _6534 + _6573;
                                _8479 = _6613 ? _6573 : _8678;
                                _8477 = select(_8680, _8427, bool2(_6613));
                            }
                            else
                            {
                                _8487 = _6510;
                                _8485 = _6518;
                                _8483 = _6529;
                                _8481 = _6534;
                                _8479 = _8678;
                                _8477 = _8680;
                            }
                            _8486 = _8487;
                            _8484 = _8485;
                            _8482 = _8483;
                            _8480 = _8481;
                            _8478 = _8479;
                            _8476 = _8477;
                        }
                        else
                        {
                            _8486 = _5830;
                            _8484 = _5835;
                            _8482 = _5841;
                            _8480 = _5825;
                            _8478 = _5825;
                            _8476 = _8666;
                        }
                        float3 _8496;
                        float _8497;
                        float _8498;
                        float _8499;
                        float2 _8501;
                        if (_8364)
                        {
                            float2 _5907 = float2(as_type<half2>(as_type<uint>(_1795.x)));
                            float2 _5911 = float2(as_type<half2>(as_type<uint>(_1795.y)));
                            float2 _5914 = _5911 - _5907;
                            float _5924 = 2.0 * fast::clamp(dot(_8666 - _5907, _5914) / dot(_5914, _5914), 0.0, 1.0);
                            float3 _6640 = realA.sample(realASmplr, (_2141 + (_5907 * _5407)), level(0.0)).xyz;
                            float3 _6646 = realB.sample(realBSmplr, (_2141 + (_5907 * _5411)), level(0.0)).xyz;
                            float3 _6652 = realA.sample(realASmplr, (_2141 + (_5911 * _5407)), level(0.0)).xyz;
                            float3 _6658 = realB.sample(realBSmplr, (_2141 + (_5911 * _5411)), level(0.0)).xyz;
                            float3 _6667 = _6640 - _6646;
                            float3 _6669 = abs(_6667);
                            float _6671 = fast::max(_6669.x, fast::max(_6669.y, _6669.z)) + 0.0500000007450580596923828125;
                            float _6676 = (1.0 / (_5924 + 0.2999999523162841796875)) / (_6671 * _6671);
                            float3 _6680 = float3(_8199);
                            float3 _6681 = mix(_6640, _6646, _6680);
                            float _6699 = _6681.y;
                            bool _6716 = _6676 > _8478;
                            float3 _6741 = _6652 - _6658;
                            float3 _6743 = abs(_6741);
                            float _6745 = fast::max(_6743.x, fast::max(_6743.y, _6743.z)) + 0.0500000007450580596923828125;
                            float _6750 = (1.0 / (2.2999999523162841796875 - _5924)) / (_6745 * _6745);
                            float3 _6755 = mix(_6652, _6658, _6680);
                            float _6773 = _6755.y;
                            _8501 = select(select(_8476, _5907, bool2(_6716)), _5911, bool2(_6750 > (_6716 ? _6676 : _8478)));
                            _8499 = (_8482 + ((_6676 * _6699) * _6699)) + ((_6750 * _6773) * _6773);
                            _8498 = (_8484 + (_6676 * dot(_6667, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)))) + (_6750 * dot(_6741, float3(76.24500274658203125, 149.68499755859375, 29.06999969482421875)));
                            _8497 = (_8480 + _6676) + _6750;
                            _8496 = (_8486 + (_6681 * _6676)) + (_6755 * _6750);
                        }
                        else
                        {
                            _8501 = _8476;
                            _8499 = _8482;
                            _8498 = _8484;
                            _8497 = _8480;
                            _8496 = _8486;
                        }
                        float3 _5974 = _8496 / float3(_8497);
                        bool _5983 = abs(_8498) > (_2319 * _8497);
                        bool _5999;
                        if (!_5983)
                        {
                            float _5989 = _5974.y;
                            _5999 = _8499 > (((_5989 * _5989) + 0.001537870033644139766693115234375) * _8497);
                        }
                        else
                        {
                            _5999 = _5983;
                        }
                        float2 _6013 = (flowT0.sample(flowT0Smplr, (_1555 + (_8501 * _5415)), level(0.0)).xy * _1536) - _8501;
                        float2 _6028 = (flowT1.sample(flowT1Smplr, (_1555 + (_8501 * _5419)), level(0.0)).xy * _1536) + _8501;
                        _8529 = _5974;
                        _8525 = fast::min(dot(_6013, _6013), dot(_6028, _6028)) > _5636;
                        _8503 = _5999;
                    }
                    else
                    {
                        float3 _8531;
                        if (_8307 && (!_5641))
                        {
                            float2 _6040 = fract(_5558);
                            float2 _6046 = fract(_5558 / float2(_2279));
                            float2 _6051 = _6040 - (_6040 * _6040);
                            float2 _6056 = _6046 - (_6046 * _6046);
                            float _6082 = dot(_5541 ? _6309 : _6315, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)) - (_8208 * 0.0039215688593685626983642578125);
                            _8531 = _8341 + float3((((_6051.x + _6051.y) / (((0.5 + (2.0 * (_6056.x + _6056.y))) * _2259) * _2259)) * _6082) / (1.0 + (abs(_6082) * 10.0)));
                        }
                        else
                        {
                            _8531 = _8341;
                        }
                        _8529 = _8531;
                        _8525 = _5641;
                        _8503 = _5606;
                    }
                    _8528 = _8529;
                    _8522 = _8525;
                    _8502 = _8503;
                }
                else
                {
                    _8528 = _5601;
                    _8522 = false;
                    _8502 = _5606;
                }
                bool _6099 = _8502 || _8522;
                bool _6100 = simd_any(_6099);
                bool _6107;
                if (!_6100)
                {
                    _6107 = gl_NumSubgroups > 1u;
                }
                else
                {
                    _6107 = _6100;
                }
                if (_6107)
                {
                    middle_image2.write(float4(_8528, _2182 ? _8536 : 0.0), uint2(int2(gl_GlobalInvocationID.xy)));
                }
                uint _8573;
                if (_6100)
                {
                    uint4 _6161 = spvSubgroupBallot(_6099);
                    uint _6162 = spvSubgroupBallotBitCount(_6161, gl_SubgroupSize);
                    bool _6163 = simd_is_first();
                    if (_6163)
                    {
                        uint _6194 = atomic_fetch_add_explicit((device atomic_uint*)&_1330.c_words[uint(2 * pc.a.z) + (((gl_GlobalInvocationID.y >> uint(4)) * ((_1461 + 15u) >> uint(4))) + (gl_GlobalInvocationID.x >> uint(4)))], _6162 << ((gl_GlobalInvocationID.x & 8u) | ((gl_GlobalInvocationID.y & 8u) << uint(1))), memory_order_relaxed);
                    }
                    _8573 = _6162;
                }
                else
                {
                    _8573 = 0u;
                }
                if (_8573 >= 20u)
                {
                    break;
                }
                float3 _8585;
                if (_2182 && _5608)
                {
                    int2 _6209 = int2(gl_GlobalInvocationID.xy);
                    float3 _6212 = realA.read(uint2(_6209), 0).xyz;
                    float3 _6218 = realB.read(uint2(_6209), 0).xyz;
                    float3 _6223 = abs(_6212 - _6218);
                    _8585 = _8528 + ((((_6212 + _6218) * 0.5) - _8528) * (_8536 * (fast::min(_2168, 1.0) * exp(fast::max(fast::max(_6223.x, fast::max(_6223.y, _6223.z)) - (0.1500000059604644775390625 * fast::clamp(_2168 - 1.0, 0.0, 1.0)), 0.0) * (-16.666667938232421875)))));
                }
                else
                {
                    _8585 = _8528;
                }
                out_image2.write(float4(_8585, 1.0), uint2(int2(gl_GlobalInvocationID.xy)));
                break;
            } while(false);
        }
        break;
    } while(false);
}

// ---- Stage 11: zfg_clist_r ----
namespace zfg_ns_11 {
template<typename T, uint Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    
    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }
    
    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }
    
    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }
    
    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

struct AllBuf
{
    uint all_words[1];
};

constant int _313 = (DF_OPTS & 4);
constant bool wide = (_313 != 0);
}
kernel void zfg_clist_r(constant zfg_ns_11::Push& pc [[buffer(0)]], device zfg_ns_11::AllBuf& _61 [[buffer(1)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    using namespace zfg_ns_11;

    do
    {
        int _24 = (pc.a.x + 15) / 16;
        int _30 = (pc.a.y + 15) / 16;
        uint _43 = gl_GlobalInvocationID.z * uint(pc.a.z);
        uint _47 = _43 + 16u;
        if (all(gl_GlobalInvocationID.xy == uint2(0u)))
        {
            _61.all_words[_43 + 1u] = 1u;
            _61.all_words[_43 + 2u] = 1u;
            _61.all_words[_43 + 3u] = 0u;
        }
        int2 _78 = int2(gl_GlobalInvocationID.xy);
        int _80 = _78.x;
        bool _82 = _80 >= _24;
        bool _90;
        if (!_82)
        {
            _90 = _78.y >= _30;
        }
        else
        {
            _90 = _82;
        }
        if (_90)
        {
            break;
        }
        int2 _107 = ((pc.a.xy + int2(7)) / int2(8)) - int2(1);
        spvUnsafeArray<uint, 16> n;
        for (int _487 = 0; _487 < 16; )
        {
            int2 _132 = clamp(((int2(2) * _78) - int2(1)) + int2(_487 & 3, _487 >> 2), int2(0), _107);
            int _139 = _132.y;
            int _144 = _132.x;
            n[_487] = min(((_61.all_words[_47 + uint(((_139 >> 1) * _24) + (_144 >> 1))] >> uint(8 * ((_144 & 1) | ((_139 & 1) << 1)))) & 255u), 63u);
            _487++;
            continue;
        }
        spvUnsafeArray<float4, 4> rows;
        for (int _488 = 0; _488 < 4; )
        {
            int _184 = 4 * _488;
            int _189 = _184 + 1;
            int _203 = _184 + 2;
            rows[_488] = float4(0.5 * float(n[_184] + n[_189]), float(n[_189]), float(n[_203]), 0.5 * float(n[_203] + n[_184 + 3]));
            _488++;
            continue;
        }
        float4 _244 = fast::max(fast::max((rows[0] + rows[1]) * 0.5, rows[1]), fast::max(rows[2], (rows[2] + rows[3]) * 0.5));
        if (fast::max(fast::max(_244.x, _244.y), fast::max(_244.z, _244.w)) <= (64.0 * pc.p.x))
        {
            break;
        }
        uint _490;
        _490 = 0u;
        for (int _489 = 0; _489 < 16; )
        {
            _490 |= (uint(n[_489] != 0u) << uint(_489));
            _489++;
            continue;
        }
        if ((_490 & 1632u) == 0u)
        {
            break;
        }
        uint _302 = atomic_fetch_add_explicit((device atomic_uint*)&_61.all_words[_43], 1u, memory_order_relaxed);
        uint _304 = 4u * ((uint((_24 * _30) + 3) / 4u) + _302);
        uint _310 = uint(_80);
        uint _491;
        if (wide)
        {
            _491 = _310 >> uint(8);
        }
        else
        {
            _491 = _490 & 255u;
        }
        uint _328 = uint(_78.y);
        uint _493;
        if (wide)
        {
            _493 = _328 >> uint(8);
        }
        else
        {
            _493 = _490 >> uint(8);
        }
        spvUnsafeArray<uint, 4> _341 = spvUnsafeArray<uint, 4>({ _310 & 255u, _491, _328 & 255u, _493 });
        spvUnsafeArray<uint, 4> place = _341;
        for (int _494 = 0; _494 < 4; )
        {
            int _357 = 4 * _494;
            _61.all_words[(_47 + _304) + uint(_494)] = (((n[_357] | (n[_357 + 1] << uint(6))) | (n[_357 + 2] << uint(12))) | (n[_357 + 3] << uint(18))) | (place[_494] << uint(24));
            _494++;
            continue;
        }
        break;
    } while(false);
}

// ---- Stage 12: zfg_clean_r ----
namespace zfg_ns_12 {
struct Push
{
    int4 a;
    int4 b;
    int4 c;
    float4 p;
};

constant int _118 = (DF_OPTS & 2);
constant bool _120 = (_118 != 0);

struct ListBuf
{
    uint4 c_list[1];
};

constant int _180 = (DF_OPTS & 4);
constant bool wide = (_180 != 0);
}
kernel void zfg_clean_r(constant zfg_ns_12::Push& pc [[buffer(0)]], const device zfg_ns_12::ListBuf& _135 [[buffer(1)]], texture2d<float> texA [[texture(0)]], texture2d<float> flowT0 [[texture(1)]], texture2d<float> realA [[texture(2)]], texture2d<float> realB [[texture(3)]], texture2d<float, access::write> out_image [[texture(4)]], sampler texASmplr [[sampler(0)]], sampler flowT0Smplr [[sampler(1)]], sampler realASmplr [[sampler(2)]], sampler realBSmplr [[sampler(3)]], uint3 gl_WorkGroupID [[threadgroup_position_in_grid]], uint3 gl_LocalInvocationID [[thread_position_in_threadgroup]])
{
    using namespace zfg_ns_12;

    do
    {
        int _105 = (pc.a.x + 15) / 16;
        uint _988;
        if (_120)
        {
            uint _129 = gl_WorkGroupID.x + (gl_WorkGroupID.y * uint(_105));
            if (_129 >= ((device uint*)&_135.c_list[0])[0u])
            {
                break;
            }
            _988 = _129;
        }
        else
        {
            _988 = gl_WorkGroupID.x;
        }
        int _154 = (4 + (((_105 * ((pc.a.y + 15) / 16)) + 3) / 4)) + int(_988);
        int2 _178 = int2(gl_LocalInvocationID.xy) + (int2(8) * int2(int(gl_LocalInvocationID.z & 1u), int(gl_LocalInvocationID.z >> uint(1))));
        uint _989;
        if (wide)
        {
            uint _802 = _135.c_list[_154].x & 16777215u;
            uint _806 = _802 | (_802 >> uint(3));
            uint _814 = ((_806 | (_806 >> uint(1))) | (_806 >> uint(2))) & 266305u;
            uint _829 = _135.c_list[_154].y & 16777215u;
            uint _833 = _829 | (_829 >> uint(3));
            uint _841 = ((_833 | (_833 >> uint(1))) | (_833 >> uint(2))) & 266305u;
            uint _856 = _135.c_list[_154].z & 16777215u;
            uint _860 = _856 | (_856 >> uint(3));
            uint _868 = ((_860 | (_860 >> uint(1))) | (_860 >> uint(2))) & 266305u;
            uint _883 = _135.c_list[_154].w & 16777215u;
            uint _887 = _883 | (_883 >> uint(3));
            uint _895 = ((_887 | (_887 >> uint(1))) | (_887 >> uint(2))) & 266305u;
            _989 = ((((((_814 | (_814 >> uint(5))) | (_814 >> uint(10))) | (_814 >> uint(15))) & 15u) | (((((_841 | (_841 >> uint(5))) | (_841 >> uint(10))) | (_841 >> uint(15))) & 15u) << uint(4))) | (((((_868 | (_868 >> uint(5))) | (_868 >> uint(10))) | (_868 >> uint(15))) & 15u) << uint(8))) | (((((_895 | (_895 >> uint(5))) | (_895 >> uint(10))) | (_895 >> uint(15))) & 15u) << uint(12));
        }
        else
        {
            _989 = (_135.c_list[_154].y >> uint(24)) | ((_135.c_list[_154].w >> uint(24)) << uint(8));
        }
        int _222 = _178.y;
        int _226 = _178.x;
        int _228 = (4 * (_222 >> 3)) + (_226 >> 3);
        if (((_989 >> uint(_228 + 5)) & 1u) == 0u)
        {
            break;
        }
        int2 _990;
        if (wide)
        {
            _990 = int2(int((_135.c_list[_154].x >> uint(24)) | ((_135.c_list[_154].y >> uint(24)) << uint(8))), int((_135.c_list[_154].z >> uint(24)) | ((_135.c_list[_154].w >> uint(24)) << uint(8))));
        }
        else
        {
            _990 = int2(int(_135.c_list[_154].x >> uint(24)), int(_135.c_list[_154].z >> uint(24)));
        }
        int2 _275 = (_990 * int2(16)) + _178;
        int _277 = _275.x;
        bool _279 = _277 >= pc.a.x;
        bool _287;
        if (!_279)
        {
            _287 = _275.y >= pc.a.y;
        }
        else
        {
            _287 = _279;
        }
        if (_287)
        {
            break;
        }
        uint2 _992;
        if (_222 < 4)
        {
            _992 = _135.c_list[_154].xy;
        }
        else
        {
            uint2 _991;
            if (_222 < 12)
            {
                _991 = _135.c_list[_154].yz;
            }
            else
            {
                _991 = _135.c_list[_154].zw;
            }
            _992 = _991;
        }
        int _321 = 6 * ((_226 + 4) >> 3);
        float2 _337 = (float2((_178 + int2(4)) & int2(7)) + float2(0.5)) * float2(0.125);
        int _350 = _321 + 6;
        float _374 = _337.x;
        float _395 = smoothstep(pc.p.x, pc.p.y, mix(mix(float((_992.x >> uint(_321)) & 63u), float((_992.x >> uint(_350)) & 63u), _374), mix(float((_992.y >> uint(_321)) & 63u), float((_992.y >> uint(_350)) & 63u), _374), _337.y) * 0.015625);
        int2 _399 = _178 & int2(7);
        uint _405 = 273u << uint(_228);
        int _993;
        if ((_989 & _405) == _405)
        {
            _993 = 2;
        }
        else
        {
            _993 = min(_399.x, 2);
        }
        uint _421 = 7u << uint(_228);
        int _994;
        if ((_989 & _421) == _421)
        {
            _994 = 2;
        }
        else
        {
            _994 = min(_399.y, 2);
        }
        int2 _437 = max((_275 - int2(_993, _994)), int2(0));
        uint _443 = 1092u << uint(_228);
        int _995;
        if ((_989 & _443) == _443)
        {
            _995 = 2;
        }
        else
        {
            _995 = min((7 - _399.x), 2);
        }
        uint _460 = 1792u << uint(_228);
        int _996;
        if ((_989 & _460) == _460)
        {
            _996 = 2;
        }
        else
        {
            _996 = min((7 - _399.y), 2);
        }
        int2 _481 = min((_275 + int2(_995, _996)), int2(pc.a.x - 1, pc.a.y - 1));
        float4 _490 = texA.read(uint2(_275), 0);
        int _500 = _275.y;
        float3 _504 = texA.read(uint2(int2(max((_277 - 1), _437.x), _500)), 0).xyz;
        float3 _518 = texA.read(uint2(int2(min((_277 + 1), _481.x), _500)), 0).xyz;
        float3 _532 = texA.read(uint2(int2(_277, max((_500 - 1), _437.y))), 0).xyz;
        float3 _546 = texA.read(uint2(int2(_277, min((_500 + 1), _481.y))), 0).xyz;
        float3 _564 = fast::clamp(_490.xyz, fast::min(fast::min(_504, _518), fast::min(_532, _546)), fast::max(fast::max(_504, _518), fast::max(_532, _546)));
        float3 _997;
        if (_395 > 0.0)
        {
            float2 _576 = float2(1.0) / float2(float(pc.a.x), float(pc.a.y));
            float2 _579 = float2(_275);
            float2 _588 = fast::max(_579 - float2(1.0), float2(_437) + float2(0.5)) * _576;
            float2 _601 = fast::min(_579 + float2(2.0), float2(_481) + float2(0.5)) * _576;
            _997 = mix(_564, (((((_564 + _504) + _518) + _532) + _546) * 0.0588235296308994293212890625) + ((((texA.sample(texASmplr, _588, level(0.0)).xyz + texA.sample(texASmplr, float2(_601.x, _588.y), level(0.0)).xyz) + texA.sample(texASmplr, float2(_588.x, _601.y), level(0.0)).xyz) + texA.sample(texASmplr, _601, level(0.0)).xyz) * 0.17647059261798858642578125), float3(_395));
        }
        else
        {
            _997 = _564;
        }
        float _658 = _490.w;
        float3 _998;
        if (_658 != 0.0)
        {
            float4 _681 = flowT0.sample(flowT0Smplr, (((float2(_275) / float2(float(pc.b.x))) + float2(0.5)) / float2(int2(pc.b.z, pc.b.w))), level(0.0));
            float _682 = _681.z;
            float3 _689 = realA.read(uint2(_275), 0).xyz;
            float3 _696 = realB.read(uint2(_275), 0).xyz;
            float3 _702 = abs(_689 - _696);
            _998 = _997 + ((((_689 + _696) * 0.5) - _997) * (_658 * (fast::min(_682, 1.0) * exp(fast::max(fast::max(_702.x, fast::max(_702.y, _702.z)) - (0.1500000059604644775390625 * fast::clamp(_682 - 1.0, 0.0, 1.0)), 0.0) * (-16.666667938232421875)))));
        }
        else
        {
            _998 = _997;
        }
        out_image.write(float4(_998, 1.0), uint2(_275));
        break;
    } while(false);
}

// ---- Beam Stream NV12 / P010 -> RGB compute conversion for ZeroFG 1.4 ----
struct BeamZfgYuvParams {
    uint2 size;
    int matrixMode; // 0 = BT.709, 1 = BT.601, 2 = BT.2020
    int fullRange;  // 0 = video range, 1 = full range
    int isHDR;      // 0 = SDR [0,1], 1 = HDR10 PQ (>=0)
};

kernel void zfg_yuv_to_rgb(
    texture2d<float, access::sample> yTex [[texture(0)]],
    texture2d<float, access::sample> uvTex [[texture(1)]],
    texture2d<float, access::write> outRGB [[texture(2)]],
    constant BeamZfgYuvParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.size.x || gid.y >= p.size.y) return;
    constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uvCoord = (float2(gid) + 0.5f) / float2(p.size);
    float y = yTex.sample(s_lin, uvCoord, level(0)).r;
    float2 uv = uvTex.sample(s_lin, uvCoord, level(0)).rg;
    float cb, cr;
    if (p.fullRange == 0) {
        y = (y - 16.0f / 255.0f) * (255.0f / 219.0f);
        cb = (uv.x - 128.0f / 255.0f) * (255.0f / 224.0f);
        cr = (uv.y - 128.0f / 255.0f) * (255.0f / 224.0f);
    } else {
        cb = uv.x - 0.5f;
        cr = uv.y - 0.5f;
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
