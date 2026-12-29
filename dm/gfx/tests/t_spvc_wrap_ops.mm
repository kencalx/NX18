// Standalone macOS Metal 4 test for nx18_spvc (in-process SPIRV-Cross + emit_wrap_ops):
//   1. Builds a valid SPIR-V compute kernel implementing all 3 signed-overflow idioms from
//      test_dmsh_wrapv.py plus OpISub and OpSNegate overflow checks.
//   2. Translates via nx18_spvc_compile_msl(..., pad_fragment_output=1, emit_wrap_ops=1).
//   3. Compiles on-device via [MTLDevice newLibraryWithSource:options:error:] with
//      MTLLanguageVersion4_1, MTLMathModeRelaxed, preserveInvariance=YES (NO -fwrapv).
//   4. Dispatches all 65,536 edge-case + PRNG inputs on Metal 4 (t_mtl4.h) and checks 0 mismatches.
//   5. Also verifies vector/narrow/64-bit/mixed-sign wrapping ops (int2/int3/int4, short/short4,
//      char/char4, long/long2) on Metal 4 and nx18_spvc_compile_glsl450.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "nx18_spvc.h"
#include "t_mtl4.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vector>

namespace {

// Minimal SPIR-V 1.3 binary assembler for test compute kernels.
struct SpvBuilder {
	std::vector<uint32_t> caps;
	std::vector<uint32_t> entry_modes;
	std::vector<uint32_t> decors;
	std::vector<uint32_t> types_consts_vars;
	std::vector<uint32_t> func_body;
	uint32_t next_id = 1;

	uint32_t alloc_id() { return next_id++; }

	static void emit(std::vector<uint32_t> &dst, uint16_t op, const std::vector<uint32_t> &ops)
	{
		uint32_t wc = static_cast<uint32_t>(ops.size() + 1);
		dst.push_back((wc << 16) | op);
		for (uint32_t w : ops)
			dst.push_back(w);
	}

	std::vector<uint32_t> finish() const
	{
		std::vector<uint32_t> out;
		out.push_back(0x07230203u); // SPIR-V magic
		out.push_back(0x00010300u); // SPIR-V 1.3
		out.push_back(0u);          // generator
		out.push_back(next_id);     // bound
		out.push_back(0u);          // schema
		out.insert(out.end(), caps.begin(), caps.end());
		// OpMemoryModel Logical GLSL450
		emit(out, 14, { 0u, 1u });
		out.insert(out.end(), entry_modes.begin(), entry_modes.end());
		out.insert(out.end(), decors.begin(), decors.end());
		out.insert(out.end(), types_consts_vars.begin(), types_consts_vars.end());
		out.insert(out.end(), func_body.begin(), func_body.end());
		return out;
	}
};

// SPIR-V opcodes & constants used below
enum : uint16_t {
	OpEntryPoint = 15,
	OpExecutionMode = 16,
	OpCapability = 17,
	OpTypeVoid = 19,
	OpTypeBool = 20,
	OpTypeInt = 21,
	OpTypeVector = 23,
	OpTypeRuntimeArray = 29,
	OpTypeStruct = 30,
	OpTypePointer = 32,
	OpTypeFunction = 33,
	OpConstant = 43,
	OpConstantComposite = 44,
	OpFunction = 54,
	OpFunctionEnd = 56,
	OpVariable = 59,
	OpLoad = 61,
	OpStore = 62,
	OpAccessChain = 65,
	OpDecorate = 71,
	OpMemberDecorate = 72,
	OpCompositeConstruct = 80,
	OpCompositeExtract = 81,
	OpUConvert = 113,
	OpSConvert = 114,
	OpBitcast = 124,
	OpSNegate = 126,
	OpIAdd = 128,
	OpISub = 130,
	OpIMul = 132,
	OpSDiv = 135,
	OpLogicalAnd = 167,
	OpSelect = 169,
	OpSGreaterThan = 173,
	OpSLessThan = 177,
	OpShiftRightLogical = 194,
	OpShiftRightArithmetic = 195,
	OpShiftLeftLogical = 196,
	OpBitwiseOr = 197,
	OpLabel = 248,
	OpReturn = 253,
};

// Build SPIR-V compute kernel with:
//   o[5*i + 0]: a = int(w) * 65536; lo = ((a >> 31) << 16) | int(uint(a) >> 16)
//   o[5*i + 1]: b = int(w) + 2147483647; b < int(w) ? 1u : 0u
//   o[5*i + 2]: c = (int(w) * 2) / 2
//   o[5*i + 3]: d = int(w) - 2147483647; d > int(w) ? 1u : 0u
//   o[5*i + 4]: e = -int(w); (e < 0 && int(w) < 0) ? 1u : 0u   (INT_MIN wrap check)
std::vector<uint32_t> build_wrap_idioms_spv()
{
	SpvBuilder b;
	SpvBuilder::emit(b.caps, OpCapability, { 1u }); // Shader

	uint32_t t_void = b.alloc_id();
	uint32_t t_bool = b.alloc_id();
	uint32_t t_u32 = b.alloc_id();
	uint32_t t_s32 = b.alloc_id();
	uint32_t t_uvec3 = b.alloc_id();
	uint32_t t_ptr_in_uvec3 = b.alloc_id();
	uint32_t t_ptr_in_u32 = b.alloc_id();
	uint32_t t_rta_u32 = b.alloc_id();
	uint32_t t_buf_struct = b.alloc_id();
	uint32_t t_ptr_sb_struct = b.alloc_id();
	uint32_t t_ptr_sb_u32 = b.alloc_id();
	uint32_t t_fn = b.alloc_id();

	uint32_t var_gid = b.alloc_id();
	uint32_t var_in = b.alloc_id();
	uint32_t var_out = b.alloc_id();
	uint32_t fn_main = b.alloc_id();

	// EntryPoint GLCompute(5) %main "main" %var_gid
	SpvBuilder::emit(b.entry_modes, OpEntryPoint, { 5u, fn_main, 0x6e69616du, 0u, var_gid });
	// ExecutionMode %main LocalSize(17) 64 1 1
	SpvBuilder::emit(b.entry_modes, OpExecutionMode, { fn_main, 17u, 64u, 1u, 1u });

	// Decorations
	SpvBuilder::emit(b.decors, OpDecorate, { var_gid, 11u, 28u }); // BuiltIn GlobalInvocationId
	SpvBuilder::emit(b.decors, OpDecorate, { t_rta_u32, 6u, 4u }); // ArrayStride 4
	SpvBuilder::emit(b.decors, OpMemberDecorate, { t_buf_struct, 0u, 35u, 0u }); // Offset 0
	SpvBuilder::emit(b.decors, OpDecorate, { t_buf_struct, 2u }); // Block
	SpvBuilder::emit(b.decors, OpDecorate, { var_in, 34u, 0u });  // DescriptorSet 0
	SpvBuilder::emit(b.decors, OpDecorate, { var_in, 33u, 0u });  // Binding 0
	SpvBuilder::emit(b.decors, OpDecorate, { var_in, 24u });      // NonWritable
	SpvBuilder::emit(b.decors, OpDecorate, { var_out, 34u, 0u }); // DescriptorSet 0
	SpvBuilder::emit(b.decors, OpDecorate, { var_out, 33u, 1u }); // Binding 1

	// Types
	SpvBuilder::emit(b.types_consts_vars, OpTypeVoid, { t_void });
	SpvBuilder::emit(b.types_consts_vars, OpTypeBool, { t_bool });
	SpvBuilder::emit(b.types_consts_vars, OpTypeInt, { t_u32, 32u, 0u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeInt, { t_s32, 32u, 1u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_uvec3, t_u32, 3u });
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_in_uvec3, 1u, t_uvec3 }); // Input
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_in_u32, 1u, t_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypeRuntimeArray, { t_rta_u32, t_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypeStruct, { t_buf_struct, t_rta_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_sb_struct, 12u, t_buf_struct }); // StorageBuffer
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_sb_u32, 12u, t_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypeFunction, { t_fn, t_void });

	// Constants
	auto const_u32 = [&](uint32_t v) {
		uint32_t id = b.alloc_id();
		SpvBuilder::emit(b.types_consts_vars, OpConstant, { t_u32, id, v });
		return id;
	};
	auto const_s32 = [&](int32_t v) {
		uint32_t id = b.alloc_id();
		SpvBuilder::emit(b.types_consts_vars, OpConstant, { t_s32, id, static_cast<uint32_t>(v) });
		return id;
	};

	uint32_t c_u0 = const_u32(0u);
	uint32_t c_u1 = const_u32(1u);
	uint32_t c_u2 = const_u32(2u);
	uint32_t c_u3 = const_u32(3u);
	uint32_t c_u4 = const_u32(4u);
	uint32_t c_u5 = const_u32(5u);
	uint32_t c_u16 = const_u32(16u);
	uint32_t c_s0 = const_s32(0);
	uint32_t c_s2 = const_s32(2);
	uint32_t c_s16 = const_s32(16);
	uint32_t c_s31 = const_s32(31);
	uint32_t c_s65536 = const_s32(65536);
	uint32_t c_smax = const_s32(2147483647);

	// Variables
	SpvBuilder::emit(b.types_consts_vars, OpVariable, { t_ptr_in_uvec3, var_gid, 1u });
	SpvBuilder::emit(b.types_consts_vars, OpVariable, { t_ptr_sb_struct, var_in, 12u });
	SpvBuilder::emit(b.types_consts_vars, OpVariable, { t_ptr_sb_struct, var_out, 12u });

	// Function body
	SpvBuilder::emit(b.func_body, OpFunction, { t_void, fn_main, 0u, t_fn });
	SpvBuilder::emit(b.func_body, OpLabel, { b.alloc_id() });

	// i = gl_GlobalInvocationID.x
	uint32_t ptr_gidx = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpAccessChain, { t_ptr_in_u32, ptr_gidx, var_gid, c_u0 });
	uint32_t v_i = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpLoad, { t_u32, v_i, ptr_gidx });

	// w = input[i]
	uint32_t ptr_w = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpAccessChain, { t_ptr_sb_u32, ptr_w, var_in, c_u0, v_i });
	uint32_t v_w = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpLoad, { t_u32, v_w, ptr_w });

	// sw = int(w)
	uint32_t v_sw = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_s32, v_sw, v_w });

	// Idiom 0: a = sw * 65536; lo = ((a >> 31) << 16) | int(uint(a) >> 16)
	uint32_t v_a = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIMul, { t_s32, v_a, v_sw, c_s65536 });
	uint32_t v_a_asr31 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpShiftRightArithmetic, { t_s32, v_a_asr31, v_a, c_s31 });
	uint32_t v_hi_sign = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpShiftLeftLogical, { t_s32, v_hi_sign, v_a_asr31, c_s16 });
	uint32_t v_ua = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, v_ua, v_a });
	uint32_t v_ua_lsr16 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpShiftRightLogical, { t_u32, v_ua_lsr16, v_ua, c_u16 });
	uint32_t v_lo_bits = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_s32, v_lo_bits, v_ua_lsr16 });
	uint32_t v_lo = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitwiseOr, { t_s32, v_lo, v_hi_sign, v_lo_bits });
	uint32_t v_out0 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, v_out0, v_lo });

	// Idiom 1: b = sw + 2147483647; out1 = (b < sw) ? 1u : 0u
	uint32_t v_b = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s32, v_b, v_sw, c_smax });
	uint32_t v_b_lt = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSLessThan, { t_bool, v_b_lt, v_b, v_sw });
	uint32_t v_out1 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSelect, { t_u32, v_out1, v_b_lt, c_u1, c_u0 });

	// Idiom 2: c = (sw * 2) / 2
	uint32_t v_sw2 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIMul, { t_s32, v_sw2, v_sw, c_s2 });
	uint32_t v_c = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSDiv, { t_s32, v_c, v_sw2, c_s2 });
	uint32_t v_out2 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, v_out2, v_c });

	// Idiom 3 (OpISub): d = sw - 2147483647; out3 = (d > sw) ? 1u : 0u
	uint32_t v_d = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpISub, { t_s32, v_d, v_sw, c_smax });
	uint32_t v_d_gt = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSGreaterThan, { t_bool, v_d_gt, v_d, v_sw });
	uint32_t v_out3 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSelect, { t_u32, v_out3, v_d_gt, c_u1, c_u0 });

	// Idiom 4 (OpSNegate): e = -sw; out4 = (e < 0 && sw < 0) ? 1u : 0u
	uint32_t v_e = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSNegate, { t_s32, v_e, v_sw });
	uint32_t v_e_neg = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSLessThan, { t_bool, v_e_neg, v_e, c_s0 });
	uint32_t v_sw_neg = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSLessThan, { t_bool, v_sw_neg, v_sw, c_s0 });
	uint32_t v_both_neg = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpLogicalAnd, { t_bool, v_both_neg, v_e_neg, v_sw_neg });
	uint32_t v_out4 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSelect, { t_u32, v_out4, v_both_neg, c_u1, c_u0 });

	// Store outputs at base = i * 5
	uint32_t v_base = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIMul, { t_u32, v_base, v_i, c_u5 });
	auto store_at = [&](uint32_t off_const, uint32_t val_id) {
		uint32_t idx = b.alloc_id();
		SpvBuilder::emit(b.func_body, OpIAdd, { t_u32, idx, v_base, off_const });
		uint32_t ptr = b.alloc_id();
		SpvBuilder::emit(b.func_body, OpAccessChain, { t_ptr_sb_u32, ptr, var_out, c_u0, idx });
		SpvBuilder::emit(b.func_body, OpStore, { ptr, val_id });
	};
	store_at(c_u0, v_out0);
	store_at(c_u1, v_out1);
	store_at(c_u2, v_out2);
	store_at(c_u3, v_out3);
	store_at(c_u4, v_out4);

	SpvBuilder::emit(b.func_body, OpReturn, {});
	SpvBuilder::emit(b.func_body, OpFunctionEnd, {});
	return b.finish();
}

// Build a second SPIR-V compute kernel exercising:
//   - int2, int3, int4 signed wrapping (+, -, *, <<, unary -)
//   - short (16-bit narrow scalar, incl. ushort*ushort promotion hazard) & short4
//   - char (8-bit narrow scalar) & char4
//   - long (64-bit) & long2
//   - mixed signed/unsigned OpIAdd (signed result + unsigned operand)
//   - mixed signed/unsigned OpShiftLeftLogical (signed base + unsigned shift)
std::vector<uint32_t> build_edge_types_spv()
{
	SpvBuilder b;
	SpvBuilder::emit(b.caps, OpCapability, { 1u });  // Shader
	SpvBuilder::emit(b.caps, OpCapability, { 11u }); // Int64
	SpvBuilder::emit(b.caps, OpCapability, { 22u }); // Int16
	SpvBuilder::emit(b.caps, OpCapability, { 39u }); // Int8

	uint32_t t_void = b.alloc_id();
	uint32_t t_u32 = b.alloc_id();
	uint32_t t_s32 = b.alloc_id();
	uint32_t t_s16 = b.alloc_id();
	uint32_t t_s8 = b.alloc_id();
	uint32_t t_s64 = b.alloc_id();
	uint32_t t_s32v2 = b.alloc_id();
	uint32_t t_s32v3 = b.alloc_id();
	uint32_t t_s32v4 = b.alloc_id();
	uint32_t t_s16v4 = b.alloc_id();
	uint32_t t_s8v4 = b.alloc_id();
	uint32_t t_s64v2 = b.alloc_id();
	uint32_t t_uvec3 = b.alloc_id();
	uint32_t t_ptr_in_uvec3 = b.alloc_id();
	uint32_t t_ptr_in_u32 = b.alloc_id();
	uint32_t t_rta_u32 = b.alloc_id();
	uint32_t t_buf_struct = b.alloc_id();
	uint32_t t_ptr_sb_struct = b.alloc_id();
	uint32_t t_ptr_sb_u32 = b.alloc_id();
	uint32_t t_fn = b.alloc_id();

	uint32_t var_gid = b.alloc_id();
	uint32_t var_in = b.alloc_id();
	uint32_t var_out = b.alloc_id();
	uint32_t fn_main = b.alloc_id();

	SpvBuilder::emit(b.entry_modes, OpEntryPoint, { 5u, fn_main, 0x6e69616du, 0u, var_gid });
	SpvBuilder::emit(b.entry_modes, OpExecutionMode, { fn_main, 17u, 1u, 1u, 1u });

	SpvBuilder::emit(b.decors, OpDecorate, { var_gid, 11u, 28u });
	SpvBuilder::emit(b.decors, OpDecorate, { t_rta_u32, 6u, 4u });
	SpvBuilder::emit(b.decors, OpMemberDecorate, { t_buf_struct, 0u, 35u, 0u });
	SpvBuilder::emit(b.decors, OpDecorate, { t_buf_struct, 2u });
	SpvBuilder::emit(b.decors, OpDecorate, { var_in, 34u, 0u });
	SpvBuilder::emit(b.decors, OpDecorate, { var_in, 33u, 0u });
	SpvBuilder::emit(b.decors, OpDecorate, { var_in, 24u });
	SpvBuilder::emit(b.decors, OpDecorate, { var_out, 34u, 0u });
	SpvBuilder::emit(b.decors, OpDecorate, { var_out, 33u, 1u });

	SpvBuilder::emit(b.types_consts_vars, OpTypeVoid, { t_void });
	SpvBuilder::emit(b.types_consts_vars, OpTypeInt, { t_u32, 32u, 0u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeInt, { t_s32, 32u, 1u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeInt, { t_s16, 16u, 1u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeInt, { t_s8, 8u, 1u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeInt, { t_s64, 64u, 1u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_s32v2, t_s32, 2u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_s32v3, t_s32, 3u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_s32v4, t_s32, 4u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_s16v4, t_s16, 4u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_s8v4, t_s8, 4u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_s64v2, t_s64, 2u });
	SpvBuilder::emit(b.types_consts_vars, OpTypeVector, { t_uvec3, t_u32, 3u });
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_in_uvec3, 1u, t_uvec3 });
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_in_u32, 1u, t_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypeRuntimeArray, { t_rta_u32, t_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypeStruct, { t_buf_struct, t_rta_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_sb_struct, 12u, t_buf_struct });
	SpvBuilder::emit(b.types_consts_vars, OpTypePointer, { t_ptr_sb_u32, 12u, t_u32 });
	SpvBuilder::emit(b.types_consts_vars, OpTypeFunction, { t_fn, t_void });

	auto const_u32 = [&](uint32_t v) {
		uint32_t id = b.alloc_id();
		SpvBuilder::emit(b.types_consts_vars, OpConstant, { t_u32, id, v });
		return id;
	};
	auto const_s32 = [&](int32_t v) {
		uint32_t id = b.alloc_id();
		SpvBuilder::emit(b.types_consts_vars, OpConstant, { t_s32, id, static_cast<uint32_t>(v) });
		return id;
	};
	auto const_s16 = [&](int16_t v) {
		uint32_t id = b.alloc_id();
		SpvBuilder::emit(b.types_consts_vars, OpConstant, { t_s16, id, static_cast<uint16_t>(v) });
		return id;
	};
	auto const_s8 = [&](int8_t v) {
		uint32_t id = b.alloc_id();
		SpvBuilder::emit(b.types_consts_vars, OpConstant, { t_s8, id, static_cast<uint8_t>(v) });
		return id;
	};
	auto const_s64 = [&](int64_t v) {
		uint32_t id = b.alloc_id();
		uint64_t u = static_cast<uint64_t>(v);
		SpvBuilder::emit(b.types_consts_vars, OpConstant,
		                 { t_s64, id, static_cast<uint32_t>(u & 0xffffffffu), static_cast<uint32_t>(u >> 32) });
		return id;
	};

	uint32_t c_u0 = const_u32(0u), c_u1 = const_u32(1u), c_u2 = const_u32(2u), c_u3 = const_u32(3u);
	uint32_t c_u4 = const_u32(4u), c_u5 = const_u32(5u), c_u6 = const_u32(6u), c_u7 = const_u32(7u);
	uint32_t c_u8 = const_u32(8u), c_u9 = const_u32(9u), c_u10 = const_u32(10u), c_u11 = const_u32(11u);
	uint32_t c_u33 = const_u32(33u);
	uint32_t c_s32_1 = const_s32(1);
	uint32_t c_s16_1 = const_s16(1);
	uint32_t c_s16_17 = const_s16(17);
	uint32_t c_s16_300 = const_s16(300);
	uint32_t c_s8_1 = const_s8(1);
	uint32_t c_s8_20 = const_s8(20);
	uint32_t c_s64_1 = const_s64(1);

	uint32_t c_s32v2_1 = b.alloc_id();
	SpvBuilder::emit(b.types_consts_vars, OpConstantComposite, { t_s32v2, c_s32v2_1, c_s32_1, c_s32_1 });
	uint32_t c_s32v3_1 = b.alloc_id();
	SpvBuilder::emit(b.types_consts_vars, OpConstantComposite, { t_s32v3, c_s32v3_1, c_s32_1, c_s32_1, c_s32_1 });
	uint32_t c_s32v4_1 = b.alloc_id();
	SpvBuilder::emit(b.types_consts_vars, OpConstantComposite, { t_s32v4, c_s32v4_1, c_s32_1, c_s32_1, c_s32_1, c_s32_1 });
	uint32_t c_s16v4_1 = b.alloc_id();
	SpvBuilder::emit(b.types_consts_vars, OpConstantComposite, { t_s16v4, c_s16v4_1, c_s16_1, c_s16_1, c_s16_1, c_s16_1 });
	uint32_t c_s8v4_1 = b.alloc_id();
	SpvBuilder::emit(b.types_consts_vars, OpConstantComposite, { t_s8v4, c_s8v4_1, c_s8_1, c_s8_1, c_s8_1, c_s8_1 });
	uint32_t c_s64v2_1 = b.alloc_id();
	SpvBuilder::emit(b.types_consts_vars, OpConstantComposite, { t_s64v2, c_s64v2_1, c_s64_1, c_s64_1 });

	SpvBuilder::emit(b.types_consts_vars, OpVariable, { t_ptr_in_uvec3, var_gid, 1u });
	SpvBuilder::emit(b.types_consts_vars, OpVariable, { t_ptr_sb_struct, var_in, 12u });
	SpvBuilder::emit(b.types_consts_vars, OpVariable, { t_ptr_sb_struct, var_out, 12u });

	SpvBuilder::emit(b.func_body, OpFunction, { t_void, fn_main, 0u, t_fn });
	SpvBuilder::emit(b.func_body, OpLabel, { b.alloc_id() });

	auto load_in = [&](uint32_t idx_c) {
		uint32_t ptr = b.alloc_id();
		SpvBuilder::emit(b.func_body, OpAccessChain, { t_ptr_sb_u32, ptr, var_in, c_u0, idx_c });
		uint32_t v = b.alloc_id();
		SpvBuilder::emit(b.func_body, OpLoad, { t_u32, v, ptr });
		return v;
	};
	auto store_out = [&](uint32_t idx_c, uint32_t val_u32) {
		uint32_t ptr = b.alloc_id();
		SpvBuilder::emit(b.func_body, OpAccessChain, { t_ptr_sb_u32, ptr, var_out, c_u0, idx_c });
		SpvBuilder::emit(b.func_body, OpStore, { ptr, val_u32 });
	};

	uint32_t u0 = load_in(c_u0); // 0x7fffffff
	uint32_t u1 = load_in(c_u1); // 0x80000000
	uint32_t u2 = load_in(c_u2); // 0x00007fff (SHRT_MAX in low 16 bits)
	uint32_t s0 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_s32, s0, u0 });
	uint32_t s1 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_s32, s1, u1 });
	uint32_t s2 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_s32, s2, u2 });

	// 0: int2(INT_MAX, INT_MIN) + int2(1, 1) -> x = INT_MIN
	uint32_t v2 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeConstruct, { t_s32v2, v2, s0, s1 });
	uint32_t v2_add = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s32v2, v2_add, v2, c_s32v2_1 });
	uint32_t v2_x = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeExtract, { t_s32, v2_x, v2_add, 0u });
	uint32_t out0 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, out0, v2_x });
	store_out(c_u0, out0);

	// 1: int3(INT_MIN, INT_MAX, INT_MIN) - int3(1, 1, 1) -> x = INT_MAX
	uint32_t v3 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeConstruct, { t_s32v3, v3, s1, s0, s1 });
	uint32_t v3_sub = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpISub, { t_s32v3, v3_sub, v3, c_s32v3_1 });
	uint32_t v3_x = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeExtract, { t_s32, v3_x, v3_sub, 0u });
	uint32_t out1 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, out1, v3_x });
	store_out(c_u1, out1);

	// 2: -int4(INT_MIN, INT_MAX, INT_MIN, 0) -> x = INT_MIN
	uint32_t v4 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeConstruct, { t_s32v4, v4, s1, s0, s1, s0 });
	uint32_t v4_neg = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSNegate, { t_s32v4, v4_neg, v4 });
	uint32_t v4_x = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeExtract, { t_s32, v4_x, v4_neg, 0u });
	uint32_t out2 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, out2, v4_x });
	store_out(c_u2, out2);

	// 3: short scalar: short(32767)+1 -> -32768, negated -> -32768, + short(300)*short(300) -> 0xdf90
	uint32_t h_in = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSConvert, { t_s16, h_in, s2 }); // 0x7fff = 32767
	uint32_t h_add = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s16, h_add, h_in, c_s16_1 }); // -32768
	uint32_t h_neg = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSNegate, { t_s16, h_neg, h_add }); // -(-32768) = -32768
	uint32_t h_mul = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIMul, { t_s16, h_mul, c_s16_300, c_s16_300 }); // 24464
	uint32_t h_comb = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s16, h_comb, h_neg, h_mul }); // -32768 + 24464 = -8304
	uint32_t out3 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpUConvert, { t_u32, out3, h_comb }); // 0xdf90
	store_out(c_u3, out3);

	// 4: short4 vector: short4(32767, ...) + short4(1, ...) -> x = -32768 (u32 0x8000)
	uint32_t hv4 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeConstruct, { t_s16v4, hv4, h_in, h_in, h_in, h_in });
	uint32_t hv4_add = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s16v4, hv4_add, hv4, c_s16v4_1 });
	uint32_t hv4_x = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeExtract, { t_s16, hv4_x, hv4_add, 0u });
	uint32_t out4 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpUConvert, { t_u32, out4, hv4_x });
	store_out(c_u4, out4);

	// 5: char scalar: char(20) * char(20) = 400 -> wrapped int8_t(400) = -112 (0x90)
	uint32_t ch_in = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSConvert, { t_s8, ch_in, s0 }); // 0xff = -1
	uint32_t ch_mul = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIMul, { t_s8, ch_mul, c_s8_20, c_s8_20 }); // 0x90
	uint32_t ch_sub = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpISub, { t_s8, ch_sub, ch_mul, ch_in }); // 0x90 - (-1) = 0x91
	uint32_t out5 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpUConvert, { t_u32, out5, ch_sub });
	store_out(c_u5, out5);

	// 6: char4 vector: char4(-1, ...) + char4(1, ...) -> 0
	uint32_t chv4 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeConstruct, { t_s8v4, chv4, ch_in, ch_in, ch_in, ch_in });
	uint32_t chv4_add = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s8v4, chv4_add, chv4, c_s8v4_1 });
	uint32_t chv4_x = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeExtract, { t_s8, chv4_x, chv4_add, 0u });
	uint32_t out6 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpUConvert, { t_u32, out6, chv4_x });
	store_out(c_u6, out6);

	// 7: long & long2: LLONG_MAX + 1 -> LLONG_MIN, negated -> LLONG_MIN, >> 32 -> 0x80000000
	uint32_t c_lmax = const_s64(INT64_MAX);
	uint32_t l_add = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s64, l_add, c_lmax, c_s64_1 }); // LLONG_MIN
	uint32_t l_neg = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpSNegate, { t_s64, l_neg, l_add }); // LLONG_MIN
	uint32_t lv2 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeConstruct, { t_s64v2, lv2, l_neg, c_lmax });
	uint32_t lv2_add = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s64v2, lv2_add, lv2, c_s64v2_1 }); // (LLONG_MIN+1, LLONG_MIN)
	uint32_t lv2_y = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpCompositeExtract, { t_s64, lv2_y, lv2_add, 1u }); // LLONG_MIN
	uint32_t c_l32 = const_s64(32);
	uint32_t l_hi = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpShiftRightLogical, { t_s64, l_hi, lv2_y, c_l32 });
	uint32_t out7 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpUConvert, { t_u32, out7, l_hi }); // 0x80000000
	store_out(c_u7, out7);

	// 8: mixed signed/unsigned OpIAdd: s32 = OpIAdd(s32(INT_MAX), u32(1)) -> INT_MIN (0x80000000)
	uint32_t mix_add = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpIAdd, { t_s32, mix_add, s0, c_u1 });
	uint32_t out8 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, out8, mix_add });
	store_out(c_u8, out8);

	// 9: mixed signed/unsigned OpShiftLeftLogical: s32 = OpShiftLeftLogical(s32(INT_MAX), u32(1)) -> 0xfffffffe
	uint32_t mix_shl = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpShiftLeftLogical, { t_s32, mix_shl, s0, c_u1 });
	uint32_t out9 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, out9, mix_shl });
	store_out(c_u9, out9);

	// 10: [HOST-12] OpShiftLeftLogical with shift >= 32 (33 & 31 == 1): s32(INT_MAX) << 33 -> 0xfffffffe
	uint32_t shl33 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpShiftLeftLogical, { t_s32, shl33, s0, c_u33 });
	uint32_t out10 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpBitcast, { t_u32, out10, shl33 });
	store_out(c_u10, out10);

	// 11: [HOST-12] narrow OpShiftLeftLogical with shift >= 16 (17 & 15 == 1): short(0x7fff) << 17 -> 0x0000fffe
	uint32_t h_shl17 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpShiftLeftLogical, { t_s16, h_shl17, h_in, c_s16_17 });
	uint32_t out11 = b.alloc_id();
	SpvBuilder::emit(b.func_body, OpUConvert, { t_u32, out11, h_shl17 });
	store_out(c_u11, out11);

	SpvBuilder::emit(b.func_body, OpReturn, {});
	SpvBuilder::emit(b.func_body, OpFunctionEnd, {});
	return b.finish();
}

id<MTLLibrary> compile_msl_on_device(id<MTLDevice> dev, const char *msl_src, const char *label)
{
	MTLCompileOptions *opts = [MTLCompileOptions new];
	opts.languageVersion = MTLLanguageVersion4_1;
	opts.mathMode = MTLMathModeRelaxed;
	opts.preserveInvariance = YES;
	// Intentionally NO -fwrapv: relies purely on SPIRV-Cross emit_wrap_ops!
	NSError *err = nil;
	NSString *src = [NSString stringWithUTF8String:msl_src];
	id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opts error:&err];
	if (!lib)
	{
		fprintf(stderr, "[FAIL] %s: newLibraryWithSource failed: %s\n--- MSL ---\n%s\n",
		        label, err ? err.localizedDescription.UTF8String : "unknown", msl_src);
	}
	return lib;
}

} // namespace

int main()
{
	@autoreleasepool
	{
		// ---- Test 1: 65,536-input signed-overflow wrapping idioms on Metal 4 ----
		std::vector<uint32_t> spv = build_wrap_idioms_spv();
		const uint8_t *spv_bytes = reinterpret_cast<const uint8_t *>(spv.data());
		size_t spv_len = spv.size() * sizeof(uint32_t);

		char *msl_wrap = nullptr;
		size_t msl_wrap_len = 0;
		char err_buf[1024] = {};
		int rc = nx18_spvc_compile_msl(spv_bytes, spv_len, 1, 1, &msl_wrap, &msl_wrap_len, err_buf, sizeof(err_buf));
		if (rc != 0 || !msl_wrap || msl_wrap_len == 0)
		{
			fprintf(stderr, "[FAIL] nx18_spvc_compile_msl(wrap=1) rc=%d err=%s\n", rc, err_buf);
			return 1;
		}
		if (!strstr(msl_wrap, "as_type<int>("))
		{
			fprintf(stderr, "[FAIL] emit_wrap_ops=1 MSL missing as_type<int>(...):\n%s\n", msl_wrap);
			nx18_spvc_free(msl_wrap);
			return 1;
		}
		printf("[PASS] nx18_spvc_compile_msl(wrap=1): %zu bytes\n", msl_wrap_len);

		// Verify emit_wrap_ops=0 produces standard non-wrapped signed ops
		char *msl_nowrap = nullptr;
		size_t msl_nowrap_len = 0;
		rc = nx18_spvc_compile_msl(spv_bytes, spv_len, 1, 0, &msl_nowrap, &msl_nowrap_len, err_buf, sizeof(err_buf));
		if (rc != 0 || !msl_nowrap || msl_nowrap_len == 0)
		{
			fprintf(stderr, "[FAIL] nx18_spvc_compile_msl(wrap=0) rc=%d err=%s\n", rc, err_buf);
			nx18_spvc_free(msl_wrap);
			return 1;
		}
		if (strcmp(msl_wrap, msl_nowrap) == 0)
		{
			fprintf(stderr, "[FAIL] emit_wrap_ops=1 and emit_wrap_ops=0 produced identical MSL\n");
			nx18_spvc_free(msl_wrap);
			nx18_spvc_free(msl_nowrap);
			return 1;
		}
		nx18_spvc_free(msl_nowrap);
		printf("[PASS] nx18_spvc_compile_msl(wrap=0): %zu bytes (distinct from wrap=1)\n", msl_nowrap_len);

		// ---- Test 2: nx18_spvc_compile_glsl450 ----
		char *glsl = nullptr;
		size_t glsl_len = 0;
		rc = nx18_spvc_compile_glsl450(spv_bytes, spv_len, &glsl, &glsl_len, err_buf, sizeof(err_buf));
		if (rc != 0 || !glsl || strncmp(glsl, "#version 450", 12) != 0 || !strstr(glsl, "void main()"))
		{
			fprintf(stderr, "[FAIL] nx18_spvc_compile_glsl450 rc=%d err=%s\n%s\n", rc, err_buf, glsl ? glsl : "");
			nx18_spvc_free(glsl);
			nx18_spvc_free(msl_wrap);
			return 1;
		}
		printf("[PASS] nx18_spvc_compile_glsl450: %zu bytes (#version 450)\n", glsl_len);
		nx18_spvc_free(glsl);

		// ---- Test 3: error handling on invalid SPIR-V ----
		uint8_t bad_spv[20] = { 0 };
		char *bad_out = nullptr;
		size_t bad_len = 0;
		rc = nx18_spvc_compile_msl(bad_spv, sizeof(bad_spv), 1, 1, &bad_out, &bad_len, err_buf, sizeof(err_buf));
		if (rc == 0 || bad_out != nullptr || err_buf[0] == '\0')
		{
			fprintf(stderr, "[FAIL] invalid SPIR-V should fail with error message (rc=%d, err='%s')\n", rc, err_buf);
			nx18_spvc_free(bad_out);
			nx18_spvc_free(msl_wrap);
			return 1;
		}
		printf("[PASS] invalid SPIR-V error path: rc=%d err=\"%s\"\n", rc, err_buf);

		// ---- Test 4: Compile & run 65,536-input idioms kernel on Metal 4 (NO -fwrapv) ----
		id<MTLDevice> dev = t4_dev();
		id<MTLLibrary> lib = compile_msl_on_device(dev, msl_wrap, "wrap_idioms");
		if (!lib)
		{
			nx18_spvc_free(msl_wrap);
			return 1;
		}

		NSError *err = nil;
		id<MTLComputePipelineState> ps = t4_cps(t4_fn(lib, @"main0"), &err);
		if (!ps)
		{
			fprintf(stderr, "[FAIL] t4_cps(wrap_idioms): %s\n", err.localizedDescription.UTF8String);
			nx18_spvc_free(msl_wrap);
			return 1;
		}

		const unsigned n = 65536;
		id<MTLBuffer> in_buf = [dev newBufferWithLength:n * sizeof(uint32_t) options:MTLResourceStorageModeShared];
		id<MTLBuffer> out_buf = [dev newBufferWithLength:n * 5 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
		uint32_t edge[] = {
			0, 1, 0x7fff, 0x8000, 0xffff, 0x10000, 0x12345678,
			0x3fffffff, 0x40000000, 0x7fffffff, 0x80000000, 0x80000001,
			0xc0000000, 0xfffffffe, 0xffffffff,
		};
		unsigned ne = sizeof(edge) / sizeof(edge[0]);
		uint32_t *a = static_cast<uint32_t *>(in_buf.contents);
		uint32_t state = 0x12345678u;
		for (unsigned i = 0; i < n; i++)
		{
			state ^= state << 13;
			state ^= state >> 17;
			state ^= state << 5;
			a[i] = (i < ne) ? edge[i] : state;
		}
		memset(out_buf.contents, 0, out_buf.length);

		// SPIRV-Cross argument_buffers=true packs descriptor set 0 bindings 0 & 1 into buffer(0).
		uint64_t argbuf[2] = { in_buf.gpuAddress, out_buf.gpuAddress };
		T4 *cb = t4_begin();
		id<MTL4ComputeCommandEncoder> en = t4_compute(cb);
		[en setComputePipelineState:t4_keep(cb, ps)];
		t4_use(cb, in_buf);
		t4_use(cb, out_buf);
		t4_bytes(cb, en, T4_CS, argbuf, sizeof(argbuf), 0);
		[en dispatchThreadgroups:MTLSizeMake(n / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		t4_end(cb, en);
		t4_wait(cb);
		if (cb->status != MTLCommandBufferStatusCompleted)
		{
			fprintf(stderr, "[FAIL] wrap_idioms GPU command buffer error\n");
			nx18_spvc_free(msl_wrap);
			return 1;
		}

		const uint32_t *got = static_cast<const uint32_t *>(out_buf.contents);
		unsigned mismatches = 0;
		for (unsigned i = 0; i < n; i++)
		{
			uint32_t w = a[i];
			uint32_t want[5] = {
				static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(w & 0xffffu))),
				static_cast<uint32_t>(static_cast<int32_t>(w + 0x7fffffffu) < static_cast<int32_t>(w) ? 1u : 0u),
				static_cast<uint32_t>(static_cast<int32_t>(w * 2u) / 2),
				static_cast<uint32_t>(static_cast<int32_t>(w - 0x7fffffffu) > static_cast<int32_t>(w) ? 1u : 0u),
				(w == 0x80000000u) ? 1u : 0u,
			};
			for (unsigned k = 0; k < 5; k++)
			{
				if (got[5 * i + k] != want[k])
				{
					if (mismatches < 10)
						fprintf(stderr, "[FAIL] idiom %u at i=%u (w=%08x): got %08x, want %08x\n",
						        k, i, w, got[5 * i + k], want[k]);
					mismatches++;
				}
			}
		}
		if (mismatches != 0)
		{
			fprintf(stderr, "[FAIL] wrap_idioms: %u mismatches out of %u outputs\n", mismatches, n * 5);
			nx18_spvc_free(msl_wrap);
			return 1;
		}
		printf("[PASS] wrap_idioms Metal 4 GPU (NO -fwrapv): %u inputs x 5 idioms = %u outputs, 0 mismatches\n",
		       n, n * 5);
		nx18_spvc_free(msl_wrap);

		// ---- Test 5: Vector, narrow (8/16-bit), 64-bit, and mixed-sign edge types on Metal 4 ----
		std::vector<uint32_t> edge_spv = build_edge_types_spv();
		char *edge_msl = nullptr;
		size_t edge_msl_len = 0;
		rc = nx18_spvc_compile_msl(reinterpret_cast<const uint8_t *>(edge_spv.data()),
		                           edge_spv.size() * sizeof(uint32_t), 1, 1,
		                           &edge_msl, &edge_msl_len, err_buf, sizeof(err_buf));
		if (rc != 0 || !edge_msl)
		{
			fprintf(stderr, "[FAIL] edge_types compile_msl rc=%d err=%s\n", rc, err_buf);
			return 1;
		}
		id<MTLLibrary> edge_lib = compile_msl_on_device(dev, edge_msl, "edge_types");
		if (!edge_lib)
		{
			nx18_spvc_free(edge_msl);
			return 1;
		}
		id<MTLComputePipelineState> edge_ps = t4_cps(t4_fn(edge_lib, @"main0"), &err);
		if (!edge_ps)
		{
			fprintf(stderr, "[FAIL] t4_cps(edge_types): %s\n", err.localizedDescription.UTF8String);
			nx18_spvc_free(edge_msl);
			return 1;
		}

		id<MTLBuffer> e_in = [dev newBufferWithLength:4 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
		id<MTLBuffer> e_out = [dev newBufferWithLength:12 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
		uint32_t *ei = static_cast<uint32_t *>(e_in.contents);
		ei[0] = 0x7fffffffu;
		ei[1] = 0x80000000u;
		ei[2] = 0x00007fffu;
		memset(e_out.contents, 0, e_out.length);

		uint64_t e_argbuf[2] = { e_in.gpuAddress, e_out.gpuAddress };
		T4 *ecb = t4_begin();
		id<MTL4ComputeCommandEncoder> een = t4_compute(ecb);
		[een setComputePipelineState:t4_keep(ecb, edge_ps)];
		t4_use(ecb, e_in);
		t4_use(ecb, e_out);
		t4_bytes(ecb, een, T4_CS, e_argbuf, sizeof(e_argbuf), 0);
		[een dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		t4_end(ecb, een);
		t4_wait(ecb);
		if (ecb->status != MTLCommandBufferStatusCompleted)
		{
			fprintf(stderr, "[FAIL] edge_types GPU command buffer error\n");
			nx18_spvc_free(edge_msl);
			return 1;
		}

		const uint32_t *eo = static_cast<const uint32_t *>(e_out.contents);
		const uint32_t e_want[12] = {
			0x80000000u, // 0: int2(INT_MAX) + 1
			0x7fffffffu, // 1: int3(INT_MIN) - 1
			0x80000000u, // 2: -int4(INT_MIN)
			0x0000df90u, // 3: short(-(-32768) + short(300)*short(300)) -> 0xdf90
			0x00008000u, // 4: short4(32767) + 1 -> 0x8000
			0x00000091u, // 5: char(20)*char(20) - char(-1) -> 0x91
			0x00000000u, // 6: char4(-1) + 1 -> 0
			0x80000000u, // 7: (long2(-LLONG_MIN, LLONG_MAX) + 1).y >> 32 -> 0x80000000
			0x80000000u, // 8: mixed s32(INT_MAX) + u32(1)
			0xfffffffeu, // 9: mixed s32(INT_MAX) << u32(1)
			0xfffffffeu, // 10: s32(INT_MAX) << 33 (masked & 31 == 1)
			0x0000fffeu, // 11: short(0x7fff) << 17 (masked & 15 == 1)
		};
		for (unsigned k = 0; k < 12; k++)
		{
			if (eo[k] != e_want[k])
			{
				fprintf(stderr, "[FAIL] edge_types[%u]: got %08x, want %08x\n--- MSL ---\n%s\n",
				        k, eo[k], e_want[k], edge_msl);
				nx18_spvc_free(edge_msl);
				return 1;
			}
		}
		printf("[PASS] edge_types Metal 4 GPU (int2/int3/int4/short/short4/char/char4/long/long2/mixed/shift>=width): 12/12 exact\n");
		nx18_spvc_free(edge_msl);

		return 0;
	}
}
