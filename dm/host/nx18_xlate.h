// C ABI exported by the NativeAOT shader translator library (dm/gfx/tools/dmsh_xlate_ios).
// Wraps SwshXlate (dm/gfx/tools/dmsh_xlate/Program.cs + vendored Ryujinx.Graphics.Shader)
// for in-process Maxwell/Ampere -> SPIR-V translation on iOS (arm64-apple-ios) and macOS tests.
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Writes the compiled-in translator source SHA-256 prefix (matching
// `python3 dm/gfx/tools/dmsh_chain.py --xlate-source-sha`) as a NUL-terminated
// UTF-8 string into `out_buf`.
// Returns 0 on success, -1 on invalid arguments (NULL or 0 capacity), or -2 if
// `out_cap` was too small (a NUL-terminated prefix is still written).
int nx18_xlate_source_sha(char *out_buf, size_t out_cap);

// Translates a batch of Switch shaders described by the JSON array at `job_json_path`,
// writing `<key>.spv` (plus `<key>.reader.spv` for geometry-to-compute shaders) and
// `<key>.res.json` into `out_dir`.
// Any stderr diagnostics (including `[RED] ...` failure lines) are captured as a
// NUL-terminated UTF-8 string into `err_log_buf` when `err_log_buf != NULL && err_log_cap > 0`.
// Thread-safe: serialized internally while redirecting standard streams.
// Returns 0 when every job in the batch succeeded, 1 if one or more jobs failed,
// or -1 on invalid arguments or top-level I/O / JSON errors.
int nx18_xlate_batch(const char *job_json_path,
                     const char *out_dir,
                     char *err_log_buf,
                     size_t err_log_cap);

#ifdef __cplusplus
}
#endif
