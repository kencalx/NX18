// Dynamic runtime game profile (DM_GAME_DYNAMIC=1): holds every constant that game.py emits into
// game_profile.h, loaded once at launch from a cartridge's dm/profile.json via dm_runtime_profile_load().
#pragma once
#include <stdint.h>
#include "nx18_cartridge.h"

#ifdef __cplusplus
extern "C" {
#endif

enum {
    DM_RP_MAX_MODULES   = 16,
    DM_RP_MAX_BUILDS    = 16,
    DM_RP_MAX_PASS_ALT  = 4,
    DM_RP_MAX_ALT_SITES = 32,
    DM_RP_MAX_LR_SKIP   = 16,   // up to 8 [start, end) offset pairs
    DM_RP_MAX_ALLOC_LR  = 32,
};

// Layout-identical to pa_shape in dm/gfx/nvn/nvn_pass_alt.h
typedef struct {
    int w, h, cfmt, dfmt, cube;
} dm_pa_shape_t;

typedef struct {
    char key[40];
    char val[256];
} dm_kv_pair_t;

typedef struct {
    // String fields
    char id[32];
    char name[256];
    char romfs_marker[256];
    char game_args[512];
    char game_env[512];
    char launch_param[256];
    char ue_fps_cvar[64];
    char post_aa[32];
    char present_upscale[32];
    char ultrawide_cost[32];
    char aspect_ui_prefixes[512];
    char alt_site_build[40];
    char lr_skip_build[40];
    char alloc_lr_build[40];
    char tex_copy_staging_build[40];
    char upscaler_keys[4096];
    char cvar_file[256];
    char cvar_rows[2048];

    // 64-bit unsigned fields
    uint64_t program_id;
    uint64_t mem_reserve;
    uint64_t mem_alias;
    uint64_t mem_stack;
    uint64_t app_pool;
    uint64_t mem_used;
    uint64_t sys_resource;
    uint64_t stdalloc_cap;
    uint64_t snowdrop_large;
    uint64_t snowdrop_512k;
    uint64_t snowdrop_64k;

    // Floating-point fields
    double gpu_time_scale;

    // 32-bit unsigned fields
    uint32_t shader_key_skip_off;
    uint32_t shader_key_skip_len;
    uint32_t tex_copy_staging_pc;

    // Integer fields
    int nmod;
    int app_cores;
    int mem_map_limit;
    int mem_39bit;
    int screen_aspect;
    int present_display;
    int present_choice;
    int core_preempt;
    int alloc_big_align;
    int movie_restart;
    int fps_target;
    int fps_max;
    int fps_hold;
    int fps_hold_backoff;
    int fps_resume;
    int fps_40;
    int replay_rt;
    int frame_wg;
    int replay_spares;
    int depth_zero_copy;
    int depth_lazy;
    int pool_ids_8k;
    int yield_storm;
    int ghost_table;
    int upload_slots;
    int rrt_explicit;
    int fwg_explicit;
    int upsl_explicit;
    int ue_texture_pool;
    int ue_fence_block_ms;
    int present_snap;
    int present_trim;
    int present_sharpen;
    int enc_thread;
    int shared_font_mode;   // -1 unset (SDK detection), 0 bfttf, 1 ttf
    int pad_layout;
    int opmode;
    int sw2_mode;
    int perf_boost;
    int tex_flush_upload;
    int render_cond;
    int heat_gpu_stretch;
    int drs_gpu_scale;
    int pass_alt_n;
    int alt_site_n;
    int lr_skip_n;
    int alloc_retry_n;
    int alloc_wait_n;
    int up_bilinear;
    int up_rcas;
    int clock_kick;
    int fps_fixed_at_start;
    int present_repeat;
    int framegen_tested;
    int live_scale_patch;
    int tex_dirty_upload;
    int invalidate_wait;
    int tex_dyn_slots;
    int draw_barriers_game;
    int pass_compute;
    int signal_events_node;
    int upscaler_n;
    int vconv_range;
    int has_nvn_api;
    int nvn_api_major;
    int nvn_api_minor;
    int vi_bufmax_handheld;
    int vi_bufmax_docked;

    // Array fields
    char modules[DM_RP_MAX_MODULES][32];
    int n_build_modules;
    dm_kv_pair_t build_modules[DM_RP_MAX_BUILDS];
    int n_display_versions;
    dm_kv_pair_t display_versions[DM_RP_MAX_BUILDS];
    dm_pa_shape_t pass_alt_shapes[DM_RP_MAX_PASS_ALT];
    uint32_t alt_sites[DM_RP_MAX_ALT_SITES];
    uint32_t lr_skip[DM_RP_MAX_LR_SKIP];
    uint32_t alloc_retry[DM_RP_MAX_ALLOC_LR];
    uint32_t alloc_wait[DM_RP_MAX_ALLOC_LR];
} dm_runtime_profile_t;

// Returns the active runtime profile (initialized with safe game.py defaults before load).
const dm_runtime_profile_t *dm_runtime_profile(void);

// Reset to safe defaults and mark unloaded (for unit tests).
void dm_runtime_profile_reset(void);

#ifdef __cplusplus
}
#endif
