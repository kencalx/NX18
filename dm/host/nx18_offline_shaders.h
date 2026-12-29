// C ABI for 100% offline on-device Switch shader translation (Maxwell/Ampere -> SPIR-V -> MSL 3.2/4.1)
// and optional Metal 4 PSO archive pre-baking on iOS / iPadOS.
#pragma once
#include <stddef.h>
#include "nx18_ios_core.h"

#ifdef __cplusplus
extern "C" {
#endif

// Returns 1 if the offline on-device shader toolchain (libdmsh_xlate_ios.a + libspirv_cross_ios.a
// + embedded libpython3.13.a) is compiled and linked into this binary, else 0.
int nx18_offline_shaders_available(void);

// Translates a shader_job.zip produced by nx18_build_cartridge_from_archive into Metal shaders
// (<game_dir>/msl/b-<DMSH_CHAIN>.img + <game_dir>/dm/{c1_full.tsv,cb_extent.tsv,shader_pairs.tsv})
// 100% offline on device, and when prebake_mtl4 != 0 pre-bakes unspecialized Metal 4 pulling
// render pipeline states into <game_dir>/pso_archive/pb0_offline.bin (and .mtl4a hardlink).
//
// `bundle_offline_res_dir` points to `<AppBundle>/OfflineShaders` containing `python313.zip`
// and `dmsh_py/{tools,nvn}`.
// Returns 0 on success, non-zero on failure with a NUL-terminated diagnostic written to err_buf.
int nx18_compile_shaders_offline_ios(const char *shader_job_zip,
                                     const char *game_dir,
                                     const char *bundle_offline_res_dir,
                                     int prebake_mtl4,
                                     nx18_progress_cb progress_cb,
                                     void *progress_ctx,
                                     char *err_buf,
                                     size_t err_cap);

// Runs the unmodified NX18 Python toolchain (nro_collect.py, patch_nso.py, profile_guess.py,
// game.runtime_dict, settings.py, shader_split.py) in-process via embedded CPython 3.13
// using spec_json_path produced by Rust staging.
// Returns 0 on success, non-zero on failure with a NUL-terminated diagnostic in err_buf.
int nx18_ios_run_canonical_prep(const char *spec_json_path,
                                const char *bundle_offline_res_dir,
                                nx18_progress_cb progress_cb,
                                void *progress_ctx,
                                char *err_buf,
                                size_t err_cap);

// Regenerates <dm_dir>/launcher.json (via unmodified dm/games/settings.py + settings.tsv,
// SETTINGS_PLATFORM=ios) and <dm_dir>/facts.json (when missing and profile/control data exists)
// in-process so both newly built and already-installed cartridges get full per-game settings.
// Returns 0 on success, non-zero on failure with a NUL-terminated diagnostic in err_buf.
int nx18_ios_refresh_launcher_json(const char *title_id,
                                   const char *game_dir,
                                   const char *dm_dir,
                                   const char *bundle_offline_res_dir,
                                   char *err_buf,
                                   size_t err_cap);

// Writes a sanitized lowercase GPU family tag (e.g. "apple-a18-pro", "apple-m4") into out_buf.
// Returns 0 on success, non-zero if Metal device is unavailable or buffer is too small.
int nx18_ios_gpu_family_tag(char *out_buf, size_t cap);

// Pre-bakes Metal 4 PSOs directly from an already-installed game directory's msl/b-<chain>.img
// and dm/shader_pairs.tsv (no shader_job.zip needed). When cancel_flag != NULL and *cancel_flag != 0,
// baking aborts cleanly without writing a partial archive. Returns 0 on success, non-zero on error.
int nx18_ios_prebake_mtl4_for_game(const char *game_dir,
                                   const volatile int *cancel_flag,
                                   nx18_progress_cb progress_cb,
                                   void *progress_ctx);

#ifdef __cplusplus
}
#endif
