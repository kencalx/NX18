// Unit test & bulk verifier for DM_GAME_DYNAMIC (runtime_profile.h / runtime_profile.c + game.py runtime_header).
// Compiled with -DDM_GAME_DYNAMIC=1 and -I<dir containing generated runtime_header game_profile.h>.
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "game_profile.h"

#ifndef DM_GAME_DYNAMIC
#error "t_runtime_profile.c must be compiled with runtime_header (DM_GAME_DYNAMIC=1)"
#endif
#ifdef DM_GAME_SHARED_FONT_TTF
#error "runtime_header must NOT define DM_GAME_SHARED_FONT_TTF"
#endif
#ifdef DM_GAME_NVN_API_MAJOR
#error "runtime_header must NOT define DM_GAME_NVN_API_MAJOR"
#endif
#ifdef DM_GAME_NVN_API_MINOR
#error "runtime_header must NOT define DM_GAME_NVN_API_MINOR"
#endif

static void print_json_str(const char *s) {
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        unsigned char c = *p;
        if (c == '"') fputs("\\\"", stdout);
        else if (c == '\\') fputs("\\\\", stdout);
        else if (c == '\b') fputs("\\b", stdout);
        else if (c == '\f') fputs("\\f", stdout);
        else if (c == '\n') fputs("\\n", stdout);
        else if (c == '\r') fputs("\\r", stdout);
        else if (c == '\t') fputs("\\t", stdout);
        else if (c < 0x20) printf("\\u%04x", c);
        else putchar((int)c);
    }
    putchar('"');
}

static void dump_loaded_profile_json(void) {
    const dm_runtime_profile_t *rp = dm_runtime_profile();
    putchar('{');
    // Strings via DM_GAME_* macros
    fputs("\"id\":", stdout); print_json_str(DM_GAME_ID);
    fputs(",\"name\":", stdout); print_json_str(DM_GAME_NAME);
    fputs(",\"romfs_marker\":", stdout); print_json_str(DM_GAME_ROMFS_MARKER);
    fputs(",\"game_args\":", stdout); print_json_str(DM_GAME_ARGS);
    fputs(",\"game_env\":", stdout); print_json_str(DM_GAME_ENV);
    fputs(",\"launch_param\":", stdout); print_json_str(DM_GAME_LAUNCH_PARAM);
    fputs(",\"ue_fps_cvar\":", stdout); print_json_str(DM_GAME_UE_FPS_CVAR);
    fputs(",\"post_aa\":", stdout); print_json_str(DM_GAME_POST_AA);
    fputs(",\"present_upscale\":", stdout); print_json_str(DM_GAME_PRESENT_UPSCALE);
    fputs(",\"ultrawide_cost\":", stdout); print_json_str(DM_GAME_ULTRAWIDE_COST);
    fputs(",\"aspect_ui_prefixes\":", stdout); print_json_str(DM_GAME_ASPECT_UI_PREFIXES);
    fputs(",\"alt_site_build\":", stdout); print_json_str(DM_GAME_ALT_SITE_BUILD);
    fputs(",\"lr_skip_build\":", stdout); print_json_str(DM_GAME_LR_SKIP_BUILD);
    fputs(",\"alloc_lr_build\":", stdout); print_json_str(DM_GAME_ALLOC_LR_BUILD);
    fputs(",\"tex_copy_staging_build\":", stdout); print_json_str(DM_GAME_TEX_COPY_STAGING_BUILD);
    fputs(",\"upscaler_keys\":", stdout); print_json_str(DM_GAME_UPSCALER_KEYS);
    fputs(",\"cvar_file\":", stdout); print_json_str(DM_GAME_CVAR_FILE);
    fputs(",\"cvar_rows\":", stdout); print_json_str(DM_GAME_CVAR_ROWS);

    // Numeric scalars via DM_GAME_* macros + optional fields via rp
    printf(",\"program_id\":%llu", (unsigned long long)DM_GAME_PROGRAM_ID);
    printf(",\"nmod\":%d", DM_GAME_NMOD);
    printf(",\"mem_reserve\":%llu", (unsigned long long)DM_GAME_MEM_RESERVE);
    printf(",\"mem_alias\":%llu", (unsigned long long)DM_GAME_MEM_ALIAS);
    printf(",\"mem_stack\":%llu", (unsigned long long)DM_GAME_MEM_STACK);
    printf(",\"app_pool\":%llu", (unsigned long long)DM_GAME_APP_POOL);
    printf(",\"mem_used\":%llu", (unsigned long long)DM_GAME_MEM_USED);
    printf(",\"app_cores\":%d", DM_GAME_APP_CORES);
    printf(",\"sys_resource\":%llu", (unsigned long long)DM_GAME_SYS_RESOURCE);
    printf(",\"mem_map_limit\":%d", DM_GAME_MEM_MAP_LIMIT);
    printf(",\"mem_39bit\":%d", DM_GAME_MEM_39BIT);
    printf(",\"stdalloc_cap\":%llu", (unsigned long long)DM_GAME_STDALLOC_CAP);
    printf(",\"snowdrop_large\":%llu", (unsigned long long)DM_GAME_SNOWDROP_LARGE);
    printf(",\"snowdrop_512k\":%llu", (unsigned long long)DM_GAME_SNOWDROP_512K);
    printf(",\"snowdrop_64k\":%llu", (unsigned long long)DM_GAME_SNOWDROP_64K);
    printf(",\"screen_aspect\":%d", DM_GAME_SCREEN_ASPECT);
    printf(",\"present_display\":%d", DM_GAME_PRESENT_DISPLAY);
    printf(",\"present_choice\":%d", DM_GAME_PRESENT_CHOICE);
    printf(",\"core_preempt\":%d", DM_GAME_CORE_PREEMPT);
    printf(",\"alloc_big_align\":%d", DM_GAME_ALLOC_BIG_ALIGN);
    printf(",\"movie_restart\":%d", DM_GAME_MOVIE_RESTART);
    printf(",\"fps_target\":%d", DM_GAME_FPS_TARGET);
    printf(",\"fps_max\":%d", DM_GAME_FPS_MAX);
    printf(",\"fps_hold\":%d", DM_GAME_FPS_HOLD);
    printf(",\"fps_hold_backoff\":%d", DM_GAME_FPS_HOLD_BACKOFF);
    printf(",\"fps_resume\":%d", DM_GAME_FPS_RESUME);
    printf(",\"fps_40\":%d", DM_GAME_FPS_40);
    printf(",\"replay_rt\":%d", DM_GAME_REPLAY_RT);
    printf(",\"frame_wg\":%d", DM_GAME_FRAME_WG);
    printf(",\"replay_spares\":%d", DM_GAME_REPLAY_SPARES);
    printf(",\"depth_zero_copy\":%d", DM_GAME_DEPTH_ZERO_COPY);
    printf(",\"depth_lazy\":%d", DM_GAME_DEPTH_LAZY);
    printf(",\"pool_ids_8k\":%d", DM_GAME_POOL_IDS_8K);
    printf(",\"yield_storm\":%d", DM_GAME_YIELD_STORM);
    printf(",\"ghost_table\":%d", DM_GAME_GHOST_TABLE);
    printf(",\"upload_slots\":%d", DM_GAME_UPLOAD_SLOTS);
    printf(",\"rrt_explicit\":%d", DM_GAME_RRT_EXPLICIT);
    printf(",\"fwg_explicit\":%d", DM_GAME_FWG_EXPLICIT);
    printf(",\"upsl_explicit\":%d", DM_GAME_UPSL_EXPLICIT);
    printf(",\"ue_texture_pool\":%d", DM_GAME_UE_TEXTURE_POOL);
    printf(",\"ue_fence_block_ms\":%d", DM_GAME_UE_FENCE_BLOCK_MS);
    printf(",\"present_snap\":%d", DM_GAME_PRESENT_SNAP);
    printf(",\"present_trim\":%d", DM_GAME_PRESENT_TRIM);
    printf(",\"present_sharpen\":%d", DM_GAME_PRESENT_SHARPEN);
    printf(",\"enc_thread\":%d", DM_GAME_ENC_THREAD);
    printf(",\"shared_font_mode\":%d", rp->shared_font_mode);
    printf(",\"pad_layout\":%d", DM_GAME_PAD_LAYOUT);
    printf(",\"opmode\":%d", DM_GAME_OPMODE);
    printf(",\"sw2_mode\":%d", DM_GAME_SW2_MODE);
    printf(",\"perf_boost\":%d", DM_GAME_PERF_BOOST);
    printf(",\"tex_flush_upload\":%d", DM_GAME_TEX_FLUSH_UPLOAD);
    printf(",\"shader_key_skip_off\":%u", (unsigned)DM_GAME_SHADER_KEY_SKIP_OFF);
    printf(",\"shader_key_skip_len\":%u", (unsigned)DM_GAME_SHADER_KEY_SKIP_LEN);
    printf(",\"render_cond\":%d", DM_GAME_RENDER_COND);
    printf(",\"heat_gpu_stretch\":%d", DM_GAME_HEAT_GPU_STRETCH);
    printf(",\"drs_gpu_scale\":%d", DM_GAME_DRS_GPU_SCALE);
    printf(",\"gpu_time_scale\":%.17g", (double)DM_GAME_GPU_TIME_SCALE);
    printf(",\"pass_alt_n\":%d", DM_GAME_PASS_ALT_N);
    printf(",\"alt_site_n\":%d", DM_GAME_ALT_SITE_N);
    printf(",\"lr_skip_n\":%d", DM_GAME_LR_SKIP_N);
    printf(",\"alloc_retry_n\":%d", DM_GAME_ALLOC_RETRY_N);
    printf(",\"alloc_wait_n\":%d", DM_GAME_ALLOC_WAIT_N);
    printf(",\"up_bilinear\":%d", DM_GAME_UP_BILINEAR);
    printf(",\"up_rcas\":%d", DM_GAME_UP_RCAS);
    printf(",\"clock_kick\":%d", DM_GAME_CLOCK_KICK);
    printf(",\"fps_fixed_at_start\":%d", DM_GAME_FPS_FIXED_START);
    printf(",\"present_repeat\":%d", DM_GAME_PRESENT_REPEAT);
    printf(",\"framegen_tested\":%d", DM_GAME_FRAMEGEN_TESTED);
    printf(",\"live_scale_patch\":%d", DM_GAME_LIVE_SCALE_PATCH);
    printf(",\"tex_dirty_upload\":%d", DM_GAME_TEX_DIRTY_UPLOAD);
    printf(",\"invalidate_wait\":%d", DM_GAME_INVALIDATE_WAIT);
    printf(",\"tex_dyn_slots\":%d", DM_GAME_TEX_DYN_SLOTS);
    printf(",\"tex_copy_staging_pc\":%u", (unsigned)DM_GAME_TEX_COPY_STAGING_PC);
    printf(",\"draw_barriers_game\":%d", DM_GAME_DRAW_BARRIERS_GAME);
    printf(",\"pass_compute\":%d", DM_GAME_PASS_COMPUTE);
    printf(",\"signal_events_node\":%d", DM_GAME_SIGNAL_EVENTS_NODE);
    printf(",\"upscaler_n\":%d", DM_GAME_UPSCALER_N);
    printf(",\"vconv_range\":%d", DM_GAME_VCONV_RANGE);
    printf(",\"has_nvn_api\":%d", rp->has_nvn_api);
    printf(",\"nvn_api_major\":%d", rp->nvn_api_major);
    printf(",\"nvn_api_minor\":%d", rp->nvn_api_minor);
    printf(",\"vi_bufmax_handheld\":%d", DM_GAME_VI_BUFMAX_HANDHELD);
    printf(",\"vi_bufmax_docked\":%d", DM_GAME_VI_BUFMAX_DOCKED);

    // Arrays
    fputs(",\"modules\":[", stdout);
    for (int i = 0; i < rp->nmod; i++) {
        if (i) putchar(',');
        print_json_str(rp->modules[i]);
    }
    fputs("],\"build_modules\":[", stdout);
    for (int i = 0; i < rp->n_build_modules; i++) {
        if (i) putchar(',');
        putchar('[');
        print_json_str(rp->build_modules[i].key);
        putchar(',');
        print_json_str(rp->build_modules[i].val);
        putchar(']');
    }
    fputs("],\"display_versions\":[", stdout);
    for (int i = 0; i < rp->n_display_versions; i++) {
        if (i) putchar(',');
        putchar('[');
        print_json_str(rp->display_versions[i].key);
        putchar(',');
        print_json_str(rp->display_versions[i].val);
        putchar(']');
    }
    fputs("],\"pass_alt_shapes\":[", stdout);
    for (int i = 0; i < rp->pass_alt_n; i++) {
        const dm_pa_shape_t *s = &rp->pass_alt_shapes[i];
        if (i) putchar(',');
        printf("[%d,%d,%d,%d,%d]", s->w, s->h, s->cfmt, s->dfmt, s->cube);
    }
    fputs("],\"alt_sites\":[", stdout);
    for (int i = 0; i < rp->alt_site_n; i++) {
        if (i) putchar(',');
        printf("%u", rp->alt_sites[i]);
    }
    fputs("],\"lr_skip\":[", stdout);
    for (int i = 0; i < rp->lr_skip_n * 2; i++) {
        if (i) putchar(',');
        printf("%u", rp->lr_skip[i]);
    }
    fputs("],\"alloc_retry\":[", stdout);
    for (int i = 0; i < rp->alloc_retry_n; i++) {
        if (i) putchar(',');
        printf("%u", rp->alloc_retry[i]);
    }
    fputs("],\"alloc_wait\":[", stdout);
    for (int i = 0; i < rp->alloc_wait_n; i++) {
        if (i) putchar(',');
        printf("%u", rp->alloc_wait[i]);
    }
    puts("]}");
}

static void check_defaults_and_errors(const char *bad_json_path) {
    assert(dm_runtime_profile_loaded() == 0);
    const dm_runtime_profile_t *rp = dm_runtime_profile();
    assert(rp->shared_font_mode == -1);
    assert(rp->vi_bufmax_handheld == -1);
    assert(rp->vi_bufmax_docked == -1);
    assert(rp->present_trim == -1);
    assert(fabs(rp->gpu_time_scale - 1.0) < 1e-12);
    assert(rp->ghost_table == 512);
    assert(rp->upload_slots == 3);
    assert(rp->fps_max == 60);
    assert(rp->fps_hold == 1);
    assert(rp->opmode == 1);
    assert(rp->pass_compute == 1);
    assert(rp->signal_events_node == 1);
    assert(rp->mem_used == 0x4000000ull);
    assert(rp->sys_resource == 0x2000000ull);
    assert(rp->snowdrop_large == (2048ull << 20));
    assert(rp->snowdrop_512k == (512ull << 20));
    assert(rp->snowdrop_64k == (1280ull << 20));
    assert(strcmp(rp->ue_fps_cvar, "t.MaxFPS") == 0);
    assert(strcmp(rp->post_aa, "off") == 0);
    assert(strcmp(rp->present_upscale, "off") == 0);
    assert(strcmp(rp->ultrawide_cost, "none") == 0);

    // Invalid paths must fail without marking loaded
    assert(dm_runtime_profile_load(NULL) != 0);
    assert(dm_runtime_profile_load("") != 0);
    assert(dm_runtime_profile_load("/nonexistent/does/not/exist/profile.json") != 0);
    if (bad_json_path) {
        assert(dm_runtime_profile_load(bad_json_path) != 0);
    }
    assert(dm_runtime_profile_loaded() == 0);
}

int main(int argc, char **argv) {
    if (argc >= 2 && !strcmp(argv[1], "--defaults")) {
        check_defaults_and_errors(argc >= 3 ? argv[2] : NULL);
        puts("DEFAULTS_OK");
        return 0;
    }
    if (argc < 2) {
        fprintf(stderr, "usage: t_runtime_profile --defaults [bad.json] | <profile.json>...\n");
        return 2;
    }
    for (int i = 1; i < argc; i++) {
        dm_runtime_profile_reset();
        assert(dm_runtime_profile_loaded() == 0);
        int rc = dm_runtime_profile_load(argv[i]);
        if (rc != 0) {
            fprintf(stderr, "FAIL: dm_runtime_profile_load(%s) returned %d\n", argv[i], rc);
            return 1;
        }
        assert(dm_runtime_profile_loaded() == 1);
        dump_loaded_profile_json();
    }
    return 0;
}
