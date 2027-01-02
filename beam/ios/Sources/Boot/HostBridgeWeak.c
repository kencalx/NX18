// Weak fallback implementations of NX 18 dynamic host and libnx18_ios_core.a C ABI symbols.
// When beam/ios is built standalone (without libnx18_ios_core.a or the linked dynamic host),
// these weak symbols allow clean compilation and linking. During Phase C integration, strong
// definitions in the dynamic host and libnx18_ios_core.a automatically override every symbol.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "save_sync.h"

static void write_err(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) return;
    snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

__attribute__((weak))
int dm_runtime_profile_load(const char *json_path) {
    fprintf(stderr, "beam-ios(weak): dm_runtime_profile_load(%s)\n", json_path ? json_path : "(null)");
    return -1;
}

__attribute__((weak))
int dm_runtime_profile_loaded(void) {
    return 0;
}

__attribute__((weak))
void dm_runtime_profile_reset(void) {}

__attribute__((weak))
void dm_memory_reports_start(void) {}

__attribute__((weak))
void dm_set_game_image_header(const void *mh) {
    fprintf(stderr, "beam-ios(weak): dm_set_game_image_header(%p)\n", mh);
}

__attribute__((weak))
void dm_host_preload_start(int argc, char **argv) {
    fprintf(stderr, "beam-ios(weak): dm_host_preload_start(argc=%d, dm=%s)\n",
            argc, (argc > 1 && argv && argv[1]) ? argv[1] : "(none)");
}

__attribute__((weak))
int dm_main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    fprintf(stderr, "beam-ios(weak): dm_main stub called (dynamic host not linked)\n");
    return 0;
}

__attribute__((weak))
void *front_ios_root(void) {
    return NULL;
}

__attribute__((weak))
void front_ios_scene(void *scene) {
    (void)scene;
}

__attribute__((weak))
void front_ios_focus_event(int ev) {
    (void)ev;
}

__attribute__((weak))
int beam_ios_has_real_host(void) {
    return 0;
}

__attribute__((weak))
int dm_apply_saved_game_settings(const char *title_id, const char *dm_dir) {
    (void)title_id;
    (void)dm_dir;
    return 0;
}

__attribute__((weak))
const char *dm_save_title(void) {
    return NULL;
}

__attribute__((weak))
int save_sync_move(const char *save, const char *from, const char *to, const char *title, ss_move how, int wait_ms, char *out, size_t n) {
    (void)save;
    (void)from;
    (void)to;
    (void)title;
    (void)how;
    (void)wait_ms;
    if (out && n > 0) out[0] = '\0';
    return SS_MOVE_FAIL;
}

__attribute__((weak))
int dm_zt_compiled(void) {
    return 0;
}

__attribute__((weak))
int dm_zt_provision_identity(const char *storage_dir, char *out_node_id, int generate_if_missing) {
    (void)storage_dir;
    (void)generate_if_missing;
    if (out_node_id) out_node_id[0] = '\0';
    return -1;
}

__attribute__((weak))
_Bool dm_menu_net_status(char *out_title, int title_cap, char *out_subtitle, int sub_cap) {
    if (out_title && title_cap > 0) out_title[0] = '\0';
    if (out_subtitle && sub_cap > 0) out_subtitle[0] = '\0';
    return 0;
}

__attribute__((weak))
_Bool dm_replay_clip_available(void) { return 0; }

__attribute__((weak))
void dm_menu_save_clip(void *anchor) { (void)anchor; }

__attribute__((weak))
int dm_menu_social_friend_count(void) { return 0; }

__attribute__((weak))
_Bool dm_menu_social_friend_at(int idx, char *out_code, int code_cap, char *out_name, int name_cap, char *out_status, int status_cap, _Bool *out_online) {
    (void)idx;
    if (out_code && code_cap > 0) out_code[0] = '\0';
    if (out_name && name_cap > 0) out_name[0] = '\0';
    if (out_status && status_cap > 0) out_status[0] = '\0';
    if (out_online) *out_online = 0;
    return 0;
}

__attribute__((weak))
_Bool dm_menu_social_room_url(char *out_url, int cap) {
    if (out_url && cap > 0) out_url[0] = '\0';
    return 0;
}

__attribute__((weak))
_Bool dm_menu_social_send_invite(const char *friend_code) {
    (void)friend_code;
    return 0;
}

__attribute__((weak))
_Bool dm_menu_social_copy_room_link(void) { return 0; }

__attribute__((weak))
void dm_vitals_bench_start(void) {}

__attribute__((weak))
int dm_vitals_bench_status(char *out_title, int title_cap, char *out_sub, int sub_cap) {
    if (out_title && title_cap > 0) out_title[0] = '\0';
    if (out_sub && sub_cap > 0) out_sub[0] = '\0';
    return 0;
}

__attribute__((weak))
const char *nx18_ios_core_version(void) {
    return "standalone-weak-stub";
}

__attribute__((weak))
int nx18_cartridge_emit_dylib(const char *spec_json_path, char *err_buf, size_t err_cap) {
    (void)spec_json_path;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_cms_sign_macho(const char *macho_path,
                        const uint8_t *p12_bytes,
                        size_t p12_len,
                        const char *p12_password,
                        const char *entitlements_xml,
                        const char *bundle_id,
                        char *err_buf,
                        size_t err_cap) {
    (void)macho_path;
    (void)p12_bytes;
    (void)p12_len;
    (void)p12_password;
    (void)entitlements_xml;
    (void)bundle_id;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_inspect_p12_identity(const uint8_t *p12_bytes,
                              size_t p12_len,
                              const char *p12_password,
                              const char *out_json_path,
                              char *err_buf,
                              size_t err_cap) {
    (void)p12_bytes;
    (void)p12_len;
    (void)p12_password;
    (void)out_json_path;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_pack_ipa_from_json(const char *spec_json_path, char *err_buf, size_t err_cap) {
    (void)spec_json_path;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_inspect_nx_archive(const char *nx_path, const char *out_json_path, char *err_buf, size_t err_cap) {
    (void)nx_path;
    (void)out_json_path;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_verify_nx_archive(const char *nx_path, const char *out_json_path, char *err_buf, size_t err_cap) {
    (void)nx_path;
    (void)out_json_path;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_switch_nx_cartridge_version(const char *spec_json_path,
                                     void (*progress_cb)(const char *, double, void *),
                                     void *progress_ctx,
                                     char *err_buf,
                                     size_t err_cap) {
    (void)spec_json_path;
    (void)progress_cb;
    (void)progress_ctx;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_convert_to_nx_archive(const char *spec_json_path,
                               void (*progress_cb)(const char *, double, void *),
                               void *progress_ctx,
                               char *err_buf,
                               size_t err_cap) {
    (void)spec_json_path;
    (void)progress_cb;
    (void)progress_ctx;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_enrich_nx_archive(const char *spec_json_path,
                           void (*progress_cb)(const char *, double, void *),
                           void *progress_ctx,
                           char *err_buf,
                           size_t err_cap) {
    (void)spec_json_path;
    (void)progress_cb;
    (void)progress_ctx;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_encode_nxcspat2(const char *framework_dir,
                         const char *signed_mode,
                         const char *out_nxcs_path,
                         const char *out_meta_json_path,
                         char *err_buf,
                         size_t err_cap) {
    (void)framework_dir;
    (void)signed_mode;
    (void)out_nxcs_path;
    (void)out_meta_json_path;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_refresh_nx_virtual_mounts(const char *nx_path,
                                   const char *game_dir,
                                   const char *nx_title_id,
                                   int64_t nx_version,
                                   const char *romfs_rel_override,
                                   const char *aoc_rel_override,
                                   char *err_buf,
                                   size_t err_cap) {
    (void)nx_path;
    (void)game_dir;
    (void)nx_title_id;
    (void)nx_version;
    (void)romfs_rel_override;
    (void)aoc_rel_override;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_nso_scan_in_process(const uint8_t *text_bytes,
                             size_t text_len,
                             uint8_t **out_json_buf,
                             size_t *out_json_len,
                             char *err_buf,
                             size_t err_cap) {
    (void)text_bytes;
    (void)text_len;
    if (out_json_buf) *out_json_buf = NULL;
    if (out_json_len) *out_json_len = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_spv_single_lane_in_process(const uint8_t *spv_bytes,
                                    size_t spv_len,
                                    uint8_t **out_spv_buf,
                                    size_t *out_spv_len,
                                    int *out_changed,
                                    char *err_buf,
                                    size_t err_cap) {
    (void)spv_bytes;
    (void)spv_len;
    if (out_spv_buf) *out_spv_buf = NULL;
    if (out_spv_len) *out_spv_len = 0;
    if (out_changed) *out_changed = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_spv_flatten_sets_in_process(const uint8_t *spv_bytes,
                                     size_t spv_len,
                                     uint8_t **out_spv_buf,
                                     size_t *out_spv_len,
                                     char *err_buf,
                                     size_t err_cap) {
    (void)spv_bytes;
    (void)spv_len;
    if (out_spv_buf) *out_spv_buf = NULL;
    if (out_spv_len) *out_spv_len = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_spv_dce_in_process(const uint8_t *spv_bytes,
                            size_t spv_len,
                            uint8_t **out_spv_buf,
                            size_t *out_spv_len,
                            char *err_buf,
                            size_t err_cap) {
    (void)spv_bytes;
    (void)spv_len;
    if (out_spv_buf) *out_spv_buf = NULL;
    if (out_spv_len) *out_spv_len = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_mesh_optimize_u16_in_process(const uint8_t *idx_bytes,
                                      size_t idx_byte_len,
                                      size_t vertex_count,
                                      uint8_t **out_idx_buf,
                                      size_t *out_idx_len,
                                      char *err_buf,
                                      size_t err_cap) {
    (void)idx_bytes;
    (void)idx_byte_len;
    (void)vertex_count;
    if (out_idx_buf) *out_idx_buf = NULL;
    if (out_idx_len) *out_idx_len = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_mesh_unstripify_u32_in_process(const uint8_t *strip_bytes,
                                        size_t strip_byte_len,
                                        uint32_t restart_index,
                                        uint8_t **out_tri_buf,
                                        size_t *out_tri_len,
                                        char *err_buf,
                                        size_t err_cap) {
    (void)strip_bytes;
    (void)strip_byte_len;
    (void)restart_index;
    if (out_tri_buf) *out_tri_buf = NULL;
    if (out_tri_len) *out_tri_len = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_arm64_disasm_in_process(const uint8_t *code_bytes,
                                 size_t code_len,
                                 uint64_t base_addr,
                                 uint8_t **out_json_buf,
                                 size_t *out_json_len,
                                 char *err_buf,
                                 size_t err_cap) {
    (void)code_bytes;
    (void)code_len;
    (void)base_addr;
    if (out_json_buf) *out_json_buf = NULL;
    if (out_json_len) *out_json_len = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_arm64_rename_x18_word(uint32_t word,
                               uint8_t new_reg_index,
                               uint32_t *out_word,
                               int *out_changed,
                               char *err_buf,
                               size_t err_cap) {
    (void)new_reg_index;
    if (out_word) *out_word = word;
    if (out_changed) *out_changed = 0;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
void nx18_free_bytes(uint8_t *ptr, size_t len) {
    (void)ptr;
    (void)len;
}

__attribute__((weak))
int nx18_finalize_prepared_cartridge(const char *spec_json_path,
                                     void (*progress_cb)(const char *, double, void *),
                                     void *progress_ctx,
                                     char *err_buf,
                                     size_t err_cap) {
    (void)spec_json_path;
    (void)progress_cb;
    (void)progress_ctx;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_build_cartridge_from_archive(const char *spec_json_path,
                                      void (*progress_cb)(const char *, double, void *),
                                      void *progress_ctx,
                                      char *err_buf,
                                      size_t err_cap) {
    (void)spec_json_path;
    (void)progress_cb;
    (void)progress_ctx;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

__attribute__((weak))
int nx18_extract_mii_model(const char *source_path,
                           const char *prod_keys_path,
                           const char *out_dir,
                           char *err_buf,
                           size_t err_cap) {
    (void)source_path;
    (void)prod_keys_path;
    (void)out_dir;
    write_err(err_buf, err_cap, "libnx18_ios_core.a is not linked in this standalone preview build.");
    return -1;
}

// Pure C11 wrapper over romfs_image.h so Objective-C++ (OfflineShaderBridge.mm) can read
// b-<DMSH_CHAIN>.img entries without including C11-only headers in C++ translation units.
#include "romfs_image.h"

void *nx18_offline_romfs_open(const char *path) {
    if (!path || !path[0]) return NULL;
    return (void *)romfs_image_open(path);
}

void nx18_offline_romfs_close(void *handle) {
    if (handle) romfs_image_close((romfs_img *)handle);
}

int nx18_offline_romfs_read_file(void *handle, const char *name, void **out_buf, size_t *out_len) {
    romfs_img *m = (romfs_img *)handle;
    if (!m || !m->e || m->n == 0 || !name || !out_buf || !out_len) return -1;
    size_t len = strlen(name);
    uint64_t lo = m->e[0].a;
    uint64_t hi = lo + m->e[0].b;
    const img_ent *found = NULL;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2;
        const img_ent *x = &m->e[mid];
        size_t cmp_len = x->nlen < len ? x->nlen : len;
        int c = memcmp(m->names + x->name, name, cmp_len);
        if (!c) c = x->nlen < len ? -1 : (x->nlen > len ? 1 : 0);
        if (!c) { found = x->type ? x : NULL; break; }
        if (c < 0) lo = mid + 1;
        else hi = mid;
    }
    if (!found || found->b == 0 || found->b > (uint64_t)SIZE_MAX) return -1;
    void *buf = malloc((size_t)found->b);
    if (!buf) return -1;
    ssize_t got = romfs_image_read_ent(m, found, buf, (size_t)found->b, 0);
    if (got != (ssize_t)found->b) {
        free(buf);
        return -1;
    }
    *out_buf = buf;
    *out_len = (size_t)found->b;
    return 0;
}

__attribute__((weak))
void front_ios_audio_session(void) {}

__attribute__((weak))
void dm_gfx_quit_begin(void) {}

__attribute__((weak))
void dm_capture_follow_set(_Bool on) { (void)on; }

__attribute__((weak))
_Bool dm_capture_recording(void) { return 0; }

__attribute__((weak))
int dm_capture_recording_seconds(void) { return 0; }

__attribute__((weak))
uint64_t dm_fs_last_commit_ns(void) { return 0; }

__attribute__((weak))
void dm_gamepad_panel_closed(void) {}

__attribute__((weak))
int dm_pad_layout(void) { return 0; }

__attribute__((weak))
_Bool dm_pad_layout_offered(int layout) { (void)layout; return 0; }

__attribute__((weak))
void dm_pad_layout_set(int layout) { (void)layout; }

__attribute__((weak))
void dm_gamepad_touch_feedback(_Bool on) { (void)on; }

__attribute__((weak))
void dm_gamepad_touch_look(const char *env, const char *value) {
    (void)env;
    (void)value;
}

__attribute__((weak))
void dm_gamepad_motion_changed(void) {}

__attribute__((weak))
double dm_gamepad_size(void) { return 1.0; }

__attribute__((weak))
_Bool dm_setting_live(const char *env, const char *value) {
    (void)env;
    (void)value;
    return 0;
}

__attribute__((weak))
void dm_setting_env(const char *env, const char *value) {
    (void)env;
    (void)value;
}

__attribute__((weak))
_Bool dm_setting_held(const char *env) { (void)env; return 0; }

__attribute__((weak))
const char *dm_setting_held_value(const char *env) { (void)env; return NULL; }

__attribute__((weak))
const char *dm_setting_why(const char *env) { (void)env; return NULL; }

__attribute__((weak))
_Bool dm_setting_working(const char *env) { (void)env; return 0; }

__attribute__((weak))
void dm_exit_to_gate(void) {}

__attribute__((weak))
_Bool dm_gamepad_panel_open_now(void) { return 0; }

__attribute__((weak))
void dm_gamepad_menu_open(void) {}

__attribute__((weak))
int dm_gamepad_touch_hidden(void) { return 0; }

__attribute__((weak))
int dm_cheats_found(void) { return 0; }

__attribute__((weak))
int dm_cheats_ncheats(void) { return 0; }

__attribute__((weak))
const char *dm_cheats_build(void) { return NULL; }

__attribute__((weak))
const char *dm_cheats_version(void) { return NULL; }

__attribute__((weak))
const char *dm_cheats_dir_path(void) { return NULL; }

__attribute__((weak))
int dm_cheats_nothers(void) { return 0; }

__attribute__((weak))
const char *dm_cheat_name_at(int i) { (void)i; return NULL; }

__attribute__((weak))
const char *dm_cheat_why_at(int i) { (void)i; return NULL; }

__attribute__((weak))
const char *dm_cheat_section_at(int i) { (void)i; return NULL; }

__attribute__((weak))
int dm_cheat_kind_at(int i) { (void)i; return 0; }

__attribute__((weak))
int dm_cheat_flags_at(int i) { (void)i; return 0; }

__attribute__((weak))
int dm_cheat_on_at(int i) { (void)i; return 0; }

__attribute__((weak))
void dm_cheat_toggle(int i) { (void)i; }

__attribute__((weak))
void dm_cheats_reload(void) {}

__attribute__((weak))
int dm_cheats_master(void) { return 0; }

__attribute__((weak))
void dm_cheats_master_set(int on) { (void)on; }

__attribute__((weak))
_Bool dm_menu_has_nfp(void) { return 0; }

__attribute__((weak))
_Bool dm_menu_amiibo_name(char *out, int cap) {
    if (out && cap > 0) out[0] = '\0';
    return 0;
}

__attribute__((weak))
_Bool dm_menu_amiibo_dir(char *out, int cap) {
    if (out && cap > 0) out[0] = '\0';
    return 0;
}

__attribute__((weak))
void dm_menu_amiibo_remove(void) {}

__attribute__((weak))
void dm_menu_amiibo_pick(void) {}

__attribute__((weak))
void dm_menu_amiibo_scan_path(const char *path) { (void)path; }

__attribute__((weak))
void dm_amiibo_picker_teardown(void) {}

__attribute__((weak))
void dm_vitals_set_level(int level) { (void)level; }

__attribute__((weak))
int dm_vitals_get_level(void) { return 0; }

__attribute__((weak))
void dm_vitals_set_expanded(int expanded) { (void)expanded; }

__attribute__((weak))
void dm_vitals_menu_open(int open) { (void)open; }

__attribute__((weak))
void dm_vitals_foreground(int fg) { (void)fg; }

__attribute__((weak))
const char *dm_vitals_compact_text(int drop) { (void)drop; return ""; }

__attribute__((weak))
int dm_vitals_thermal(void) { return -1; }

__attribute__((weak))
int dm_vitals_battery(void) { return -1; }

__attribute__((weak))
int dm_vitals_timer_running(void) { return 0; }

__attribute__((weak))
void dm_vitals_peek(int force_if_off) { (void)force_if_off; }

__attribute__((weak))
void dm_vitals_hide_peek(void) {}

__attribute__((weak))
int dm_vitals_is_peeking(void) { return 0; }

__attribute__((weak))
void dm_gamepad_edit_begin(void) {}

__attribute__((weak))
void dm_gamepad_edit_end(void) {}

__attribute__((weak))
int dm_pad_layout_saved(void) { return 0; }

__attribute__((weak))
int32_t nx18_ios_extract_pso_seed(const char *nx_path, const char *out_tsv_path) {
    (void)nx_path;
    (void)out_tsv_path;
    return -1;
}

__attribute__((weak))
int32_t nx18_ios_merge_pso_seed(const char *existing_tsv_path,
                                const char *incoming_tsv_path,
                                const char *out_tsv_path) {
    (void)existing_tsv_path;
    (void)incoming_tsv_path;
    (void)out_tsv_path;
    return -1;
}

__attribute__((weak))
void dm_duo_touch_set(const float *pts, int count) {
    (void)pts;
    (void)count;
}

__attribute__((weak))
void dm_duo_shake_set(bool on) {
    (void)on;
}

__attribute__((weak))
void dm_duo_turbo_mask_set(uint64_t mask) {
    (void)mask;
}

__attribute__((weak))
void dm_duo_screenshot(void) {}
