// C ABI exported by the Rust static library libnx18_ios_core.a (dm/tools/nx18_fast).
// Used by NX 18 Beam for iOS (aarch64-apple-ios / aarch64-apple-ios-sim) and macOS tests.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns a static NUL-terminated version/source-sha string for libnx18_ios_core.
const char *nx18_ios_core_version(void);

// Emits a 16 KB page-aligned arm64-apple-ios MH_DYLIB cartridge from a JSON spec file:
//   {
//     "patched_dir": "/path/to/patched",
//     "modules": ["main", "sdk"],
//     "tag": "",
//     "jit_path": null,
//     "install_name": "@rpath/Game_0100....framework/Game_0100...",
//     "out_dylib_path": "/path/to/Game_0100...",
//     "min_ios": "27.2"
//   }
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_cartridge_emit_dylib(const char *spec_json_path, char *err_buf, size_t err_cap);

// Signs a Mach-O dylib or executable in place with LC_CODE_SIGNATURE (CodeDirectory v2.0400,
// SHA-256 page hashes, XML + DER entitlements).
// - When p12_bytes == NULL or p12_len == 0: writes an ad-hoc signature (CS_ADHOC).
// - When p12_bytes != NULL: imports the PKCS#12 identity via Security.framework and writes a
//   detached RFC 5652 CMS SignedData signature over the CodeDirectory.
// entitlements_xml may be NULL or empty for no entitlements.
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_cms_sign_macho(const char *macho_path,
                        const uint8_t *p12_bytes,
                        size_t p12_len,
                        const char *p12_password,
                        const char *entitlements_xml,
                        const char *bundle_id,
                        char *err_buf,
                        size_t err_cap);

// Validates a PKCS#12 (.p12) signing identity with its passphrase and writes structured JSON
// (common_name, team_id, sha1, expires_unix, expires_iso, is_expired, cert_chain_count)
// to out_json_path.
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_inspect_p12_identity(const uint8_t *p12_bytes,
                              size_t p12_len,
                              const char *p12_password,
                              const char *out_json_path,
                              char *err_buf,
                              size_t err_cap);

// Packs a Zip64 IPA from a JSON spec file:
//   {
//     "out": "/path/to/output.ipa",
//     "store": "png,jpg,metallib,img",
//     "skip": [],
//     "skip_suffix": [],
//     "no_reuse": false,
//     "maps": ["Payload/NX 18 Beam.app=/path/to/staged.app"]
//   }
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_pack_ipa_from_json(const char *spec_json_path, char *err_buf, size_t err_cap);

// Progress callback for on-device archive -> cartridge builds.
// `stage` is a NUL-terminated human-readable stage name; `fraction` is in [0.0, 1.0].
typedef void (*nx18_progress_cb)(const char *stage, double fraction, void *ctx);

// Builds an on-device Single-App Cartridge (Documents/Games/<TITLE_ID>/) directly from a Switch
// .nx / .nsp / .xci / .nsz archive (+ optional update & DLCs) on iOS or macOS.
// Input spec JSON fields:
//   "base_path", "update_path" (nullable), "dlc_paths" (array, default []),
//   "prod_keys_path" (optional/empty when base_path is an .nx archive),
//   "bundled_profiles_path" (nullable), "games_root_dir",
//   "storage_mode" ("romfs_img" | "nx_virtual"),
//   "nx_archive_path" (nullable, optional staged .nx path for nx_virtual),
//   "nx_title_id" (nullable, optional selector for multi-app .nx archives),
//   "nx_version" (nullable uint32, optional snapshot version selector for .nx archives),
//   "p12_path" (nullable), "p12_password" (default ""), "out_result_json".
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_build_cartridge_from_archive(const char *spec_json_path,
                                      nx18_progress_cb progress_cb,
                                      void *progress_ctx,
                                      char *err_buf,
                                      size_t err_cap);

// Validates and inspects an NXFormat (.nx) archive without requiring prod.keys and writes
// structured JSON (applications, versions/snapshots, bundled DLCs) to out_json_path.
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_inspect_nx_archive(const char *nx_path,
                            const char *out_json_path,
                            char *err_buf,
                            size_t err_cap);

// Full integrity check of an NXFormat (.nx) archive: verifies header slots, seal, catalog,
// and Castagnoli CRC-32C of every stored block, writing verified JSON (verified_integrity: true).
// Returns 0 when intact; on corruption or error writes a NUL-terminated message to err_buf.
int nx18_verify_nx_archive(const char *nx_path,
                           const char *out_json_path,
                           char *err_buf,
                           size_t err_cap);

// Switches an installed .nx-backed Virtual Cartridge (Documents/Games/<TITLE_ID>/) to another
// snapshot version inside its backing .nx archive without re-copying the .nx file.
// Input spec JSON fields:
//   "game_dir", "nx_version" (uint32), "bundled_profiles_path" (nullable),
//   "p12_path" (nullable), "p12_password" (default ""), "out_result_json".
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_switch_nx_cartridge_version(const char *spec_json_path,
                                     nx18_progress_cb progress_cb,
                                     void *progress_ctx,
                                     char *err_buf,
                                     size_t err_cap);

// Converts Switch .nsp / .xci / .nsz archive(s) (+ optional update & DLCs) into a single
// deduplicated NXFormat 0.2 (.nx) Virtual Cartridge archive.
// Input spec JSON fields:
//   "base_path", "update_path" (nullable), "dlc_paths" (array, default []),
//   "prod_keys_path", "compress_zstd" (bool, default true), "out_nx_path", "out_result_json".
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_convert_to_nx_archive(const char *spec_json_path,
                               nx18_progress_cb progress_cb,
                               void *progress_ctx,
                               char *err_buf,
                               size_t err_cap);

// Enriches an existing NXFormat (.nx) archive with optional extra_tree_dir files (nx18/ payload,
// media, cheats, prebaked patched/profile/shader images) and/or additional update/DLC snapshots,
// incrementing generation and atomically replacing the archive.
// Input spec JSON fields:
//   "nx_path", "extra_tree_dir" (nullable), "add_update_paths" (array, default []),
//   "add_dlc_paths" (array, default []), "prod_keys_path" (nullable),
//   "compress_zstd" (bool, default true), "out_result_json" (nullable).
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_enrich_nx_archive(const char *spec_json_path,
                           nx18_progress_cb progress_cb,
                           void *progress_ctx,
                           char *err_buf,
                           size_t err_cap);

// Encodes a signed .framework bundle into a compact public NXCSPAT2 detached signature delta
// (.nxcs) containing zero private keys, passphrases, or provisioning profiles.
// Optionally writes NxcsMetadata JSON to out_meta_json_path (nullable).
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_encode_nxcspat2(const char *framework_dir,
                         const char *signed_mode,
                         const char *out_nxcs_path,
                         const char *out_meta_json_path,
                         char *err_buf,
                         size_t err_cap);

// Regenerates DMROMFSN v4 virtual mount stubs (romfs.img and aoc/*.img) in game_dir pinned to
// nx_path's current generation and data_end. Pass nx_version < 0 to select the latest snapshot.
// Optional romfs_rel_override / aoc_rel_override allow bundle-relative paths (e.g. "cartridge.nx").
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_refresh_nx_virtual_mounts(const char *nx_path,
                                   const char *game_dir,
                                   const char *nx_title_id,
                                   int64_t nx_version,
                                   const char *romfs_rel_override,
                                   const char *aoc_rel_override,
                                   char *err_buf,
                                   size_t err_cap);

// In-process equivalent of `nx18-fast nso-scan`. Caller frees *out_json_buf via nx18_free_bytes().
int nx18_nso_scan_in_process(const uint8_t *text_bytes,
                             size_t text_len,
                             uint8_t **out_json_buf,
                             size_t *out_json_len,
                             char *err_buf,
                             size_t err_cap);

// In-process rspirv single-lane subgroup lowering for vertex/domain shaders.
// Sets *out_changed = 1 and allocates *out_spv_buf (freed via nx18_free_bytes) when rewritten,
// or *out_changed = 0 and *out_spv_buf = NULL when unchanged. Returns 0 on success.
int nx18_spv_single_lane_in_process(const uint8_t *spv_bytes,
                                    size_t spv_len,
                                    uint8_t **out_spv_buf,
                                    size_t *out_spv_len,
                                    int *out_changed,
                                    char *err_buf,
                                    size_t err_cap);

// In-process rspirv geometry auxiliary descriptor set flattening (sets 1/2 -> set 0 +10000/+11000).
// Caller frees *out_spv_buf via nx18_free_bytes(). Returns 0 on success.
int nx18_spv_flatten_sets_in_process(const uint8_t *spv_bytes,
                                     size_t spv_len,
                                     uint8_t **out_spv_buf,
                                     size_t *out_spv_len,
                                     char *err_buf,
                                     size_t err_cap);

// In-process rspirv zero-CFG invariant-safe dead-instruction elimination pass.
// Caller frees *out_spv_buf via nx18_free_bytes(). Returns 0 on success.
int nx18_spv_dce_in_process(const uint8_t *spv_bytes,
                            size_t spv_len,
                            uint8_t **out_spv_buf,
                            size_t *out_spv_len,
                            char *err_buf,
                            size_t err_cap);

// In-process meshopt-rs GPU post-transform vertex-cache optimizer over little-endian u16 triangles.
// Caller frees *out_idx_buf via nx18_free_bytes(). Returns 0 on success.
int nx18_mesh_optimize_u16_in_process(const uint8_t *idx_bytes,
                                      size_t idx_byte_len,
                                      size_t vertex_count,
                                      uint8_t **out_idx_buf,
                                      size_t *out_idx_len,
                                      char *err_buf,
                                      size_t err_cap);

// In-process meshopt-rs triangle-strip unroller over little-endian u32 strip indices.
// Pass restart_index = 0 when primitive restart is disabled. Caller frees *out_tri_buf via nx18_free_bytes().
int nx18_mesh_unstripify_u32_in_process(const uint8_t *strip_bytes,
                                        size_t strip_byte_len,
                                        uint32_t restart_index,
                                        uint8_t **out_tri_buf,
                                        size_t *out_tri_len,
                                        char *err_buf,
                                        size_t err_cap);

// In-process fARM64 AArch64 disassembler emitting structured JSON.
// Caller frees *out_json_buf via nx18_free_bytes(). Returns 0 on success.
int nx18_arm64_disasm_in_process(const uint8_t *code_bytes,
                                 size_t code_len,
                                 uint64_t base_addr,
                                 uint8_t **out_json_buf,
                                 size_t *out_json_len,
                                 char *err_buf,
                                 size_t err_cap);

// In-process fARM64 semantic single-instruction GPR x18/w18 renamer.
// Sets *out_changed = 1 and *out_word = renamed instruction when modified, or *out_changed = 0 when unchanged.
int nx18_arm64_rename_x18_word(uint32_t word,
                               uint8_t new_reg_index,
                               uint32_t *out_word,
                               int *out_changed,
                               char *err_buf,
                               size_t err_cap);

void nx18_free_bytes(uint8_t *ptr, size_t len);

// Finalizes a cartridge staged with prefer_python_canonical_prep=true after
// nx18_ios_run_canonical_prep finishes: emits framework dylib, signs (.nxcs -> .p12 -> adhoc),
// extracts prebaked iOS shaders if present, writes cartridge.json & out_result_json.
int nx18_finalize_prepared_cartridge(const char *spec_json_path,
                                     nx18_progress_cb progress_cb,
                                     void *progress_ctx,
                                     char *err_buf,
                                     size_t err_cap);

// Extracts and validates MiiModel (0100000000000802) 3D assets from a pre-extracted folder,
// a single .nca/.nsp, a Switch firmware directory, or a firmware .zip archive into out_dir.
// prod_keys_path may be NULL/empty for pre-extracted folders.
// Returns 0 on success; on failure writes a NUL-terminated message into err_buf and returns non-zero.
int nx18_extract_mii_model(const char *source_path,
                           const char *prod_keys_path,
                           const char *out_dir,
                           char *err_buf,
                           size_t err_cap);

// Extracts and validates pure-descriptor `nx18_pso/pso_user.tsv` from a sealed N18C (or read-only
// NXAR) cartridge into out_tsv_path.
// Returns data row count >= 0 (0 if absent in cart), or < 0 on error.
int32_t nx18_ios_extract_pso_seed(const char *nx_path, const char *out_tsv_path);

// Validates and deterministically merges existing_tsv_path (may be NULL, empty, or absent) with
// incoming_tsv_path into out_tsv_path.
// Returns total merged data row count >= 0, or < 0 on error.
int32_t nx18_ios_merge_pso_seed(const char *existing_tsv_path,
                                const char *incoming_tsv_path,
                                const char *out_tsv_path);

#ifdef __cplusplus
}
#endif
