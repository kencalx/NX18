#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Compile a SPIR-V binary to Metal Shading Language (MSL 3.2 with argument buffers
 * and native texture buffers, matching spirv-cross --msl --msl-version 30200
 * --msl-argument-buffers --msl-texture-buffer-native [--msl-pad-fragment-output]).
 *
 * When emit_wrap_ops != 0, lowers signed integer OpIAdd/OpISub/OpIMul/OpSNegate/
 * OpShiftLeftLogical to unsigned wrapping arithmetic with as_type<signed_T>(...)
 * so on-device Metal compilation via [MTLDevice newLibraryWithSource:options:error:]
 * (without -fwrapv) has zero signed integer overflow UB.
 *
 * Returns 0 on success (caller frees *out_msl via nx18_spvc_free), non-zero on error
 * with a NUL-terminated message written to err_buf (when err_buf && err_cap > 0).
 */
int nx18_spvc_compile_msl(const uint8_t *spv_bytes, size_t spv_len,
                          int pad_fragment_output, int emit_wrap_ops,
                          char **out_msl, size_t *out_msl_len,
                          char *err_buf, size_t err_cap);

/* Compile a SPIR-V binary to desktop GLSL 450 (matching spirv-cross <spv> --version 450).
 *
 * Returns 0 on success (caller frees *out_glsl via nx18_spvc_free), non-zero on error
 * with a NUL-terminated message written to err_buf (when err_buf && err_cap > 0).
 */
int nx18_spvc_compile_glsl450(const uint8_t *spv_bytes, size_t spv_len,
                              char **out_glsl, size_t *out_glsl_len,
                              char *err_buf, size_t err_cap);

/* Free a string buffer returned by nx18_spvc_compile_msl or nx18_spvc_compile_glsl450. */
void nx18_spvc_free(char *ptr);

#ifdef __cplusplus
}
#endif
