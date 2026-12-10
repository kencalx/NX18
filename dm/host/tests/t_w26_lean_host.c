// Standalone portable C11 unit and regression suite for Wave 26-B (Native iOS/macOS Lean Runtime):
//   1. dm_diag_enabled_str / dm_diag_on edge cases (NULL, "", "0", "off", "1", "yes")
//   2. dm_apply_lean_defaults precedence (unset -> "0", explicit overrides preserved, DM_DIAG=1 bypass)
//   3. dm/ios/Sources/player_env.h (real header): all 6 non-DM_NVN_* Wave 26 switches pass unfiltered; DM_NVN_SUBMIT_PROBES stays filtered on non-dev player IPAs (DM_DIAG=1 re-enables submit probes); diagnostics & DM_SLOWFRAME=0 dropped
//   4. hle_movie MD_TRACE lean silence vs DM_MOVIE_TRACE=1 vs DM_DIAG=1 cadence
//   5. hle_audio stats_log 0-underrun lean silence vs underrun reporting vs unset default (t_audio_stats compat)
//   6. hle_svc monotonic 256 MB alias-mapped peak hysteresis vs DM_DIAG=1 oscillation logging
//   7. hle_bigstack dm_log_env_ready freeze stopping perpetual 256th-line getenv("DM_LOG_COST") polling
//
// Builds cleanly on Windows Clang 23, Linux, and macOS with ASan+UBSan:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -O1 -I dm/ios/Sources dm/host/tests/t_w26_lean_host.c -o t_w26_lean_host

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "player_env.h"

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

// Portable setenv / unsetenv wrappers for real environment variable tests.
static int env_set(const char *k, const char *v, int overwrite) {
    if (!overwrite && getenv(k) != NULL) return 0;
#ifdef _WIN32
    return _putenv_s(k, v);
#else
    return setenv(k, v, overwrite);
#endif
}

static void env_unset(const char *k) {
#ifdef _WIN32
    (void)_putenv_s(k, "");
#else
    (void)unsetenv(k);
#endif
}

// ---------------------------------------------------------------------------
// 1. dm_diag_enabled_str / dm_diag_on / dm_apply_lean_defaults (mirrors dm.h)
// ---------------------------------------------------------------------------
static int sim_dm_diag_enabled_str(const char *e) {
    return e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
}

static _Atomic int g_diag_cache = -1;
static void sim_dm_diag_reset(void) {
    atomic_store_explicit(&g_diag_cache, -1, memory_order_relaxed);
}
static int sim_dm_diag_on(void) {
    int x = atomic_load_explicit(&g_diag_cache, memory_order_relaxed);
    if (x < 0) {
        x = sim_dm_diag_enabled_str(getenv("DM_DIAG"));
        atomic_store_explicit(&g_diag_cache, x, memory_order_relaxed);
    }
    return x;
}

static const char *const k_lean_keys[] = {
    "DM_NVN_SUBMIT_PROBES",
    "DM_POWER_DETAIL",
    "DM_LONGFRAME",
    "DM_AUDIO_STATS",
};

static void sim_dm_apply_lean_defaults(void) {
    if (sim_dm_diag_enabled_str(getenv("DM_DIAG"))) return;
    for (size_t i = 0; i < sizeof k_lean_keys / sizeof *k_lean_keys; i++) {
        (void)env_set(k_lean_keys[i], "0", 0);
    }
}

static void clear_lean_env(void) {
    env_unset("DM_DIAG");
    for (size_t i = 0; i < sizeof k_lean_keys / sizeof *k_lean_keys; i++) {
        env_unset(k_lean_keys[i]);
    }
}

static void test_diag_parsing_and_cache(void) {
    CHECK(sim_dm_diag_enabled_str(NULL) == 0, "DM_DIAG NULL is off");
    CHECK(sim_dm_diag_enabled_str("") == 0, "DM_DIAG empty is off");
    CHECK(sim_dm_diag_enabled_str("0") == 0, "DM_DIAG '0' is off");
    CHECK(sim_dm_diag_enabled_str("off") == 0, "DM_DIAG 'off' is off");
    CHECK(sim_dm_diag_enabled_str("1") == 1, "DM_DIAG '1' is on");
    CHECK(sim_dm_diag_enabled_str("yes") == 1, "DM_DIAG 'yes' is on");
    CHECK(sim_dm_diag_enabled_str("full") == 1, "DM_DIAG 'full' is on");

    // Verify cached behavior of dm_diag_on()
    clear_lean_env();
    sim_dm_diag_reset();
    CHECK(sim_dm_diag_on() == 0, "dm_diag_on unset caches 0");
    env_set("DM_DIAG", "1", 1);
    CHECK(sim_dm_diag_on() == 0, "dm_diag_on stays cached after env mutation");

    sim_dm_diag_reset();
    CHECK(sim_dm_diag_on() == 1, "dm_diag_on with DM_DIAG=1 caches 1");

    env_set("DM_DIAG", "off", 1);
    sim_dm_diag_reset();
    CHECK(sim_dm_diag_on() == 0, "dm_diag_on with DM_DIAG=off caches 0");

    env_set("DM_DIAG", "yes", 1);
    sim_dm_diag_reset();
    CHECK(sim_dm_diag_on() == 1, "dm_diag_on with DM_DIAG=yes caches 1");
    clear_lean_env();
}

static void test_apply_lean_defaults_precedence(void) {
    // Case A: unset DM_DIAG -> all 4 lean keys set to "0"
    clear_lean_env();
    sim_dm_apply_lean_defaults();
    for (size_t i = 0; i < sizeof k_lean_keys / sizeof *k_lean_keys; i++) {
        const char *v = getenv(k_lean_keys[i]);
        CHECK(v != NULL && strcmp(v, "0") == 0, "lean default sets unset switch to '0'");
    }

    // Case B: explicit overrides ("1", "full") are preserved (overwrite=0)
    clear_lean_env();
    env_set("DM_NVN_SUBMIT_PROBES", "1", 1);
    env_set("DM_LONGFRAME", "full", 1);
    sim_dm_apply_lean_defaults();
    CHECK(getenv("DM_NVN_SUBMIT_PROBES") && strcmp(getenv("DM_NVN_SUBMIT_PROBES"), "1") == 0,
          "explicit DM_NVN_SUBMIT_PROBES=1 preserved");
    CHECK(getenv("DM_LONGFRAME") && strcmp(getenv("DM_LONGFRAME"), "full") == 0,
          "explicit DM_LONGFRAME=full preserved");
    CHECK(getenv("DM_POWER_DETAIL") && strcmp(getenv("DM_POWER_DETAIL"), "0") == 0,
          "unset DM_POWER_DETAIL still defaulted to '0'");
    CHECK(getenv("DM_AUDIO_STATS") && strcmp(getenv("DM_AUDIO_STATS"), "0") == 0,
          "unset DM_AUDIO_STATS still defaulted to '0'");

    // Case C: DM_DIAG=1 leaves unset keys untouched
    clear_lean_env();
    env_set("DM_DIAG", "1", 1);
    sim_dm_apply_lean_defaults();
    for (size_t i = 0; i < sizeof k_lean_keys / sizeof *k_lean_keys; i++) {
        const char *v = getenv(k_lean_keys[i]);
        CHECK(v == NULL || *v == '\0', "DM_DIAG=1 leaves unset lean keys untouched");
    }

    // Case D: DM_DIAG=0 or DM_DIAG=off still applies lean defaults
    clear_lean_env();
    env_set("DM_DIAG", "off", 1);
    sim_dm_apply_lean_defaults();
    for (size_t i = 0; i < sizeof k_lean_keys / sizeof *k_lean_keys; i++) {
        const char *v = getenv(k_lean_keys[i]);
        CHECK(v != NULL && strcmp(v, "0") == 0, "DM_DIAG=off applies lean defaults");
    }
    clear_lean_env();
}

// ---------------------------------------------------------------------------
// 2. dm/ios/Sources/player_env.h real header assertions
// ---------------------------------------------------------------------------
static void test_player_env_header(void) {
    // Non-DM_NVN_* Wave 26 switches pass through player_env.h unfiltered without modifying dm_player_kept_keys[]
    static const char *const wave26_unfiltered[] = {
        "DM_DIAG",
        "DM_LONGFRAME",
        "DM_GAME_LOG",
        "DM_AUDIO_STATS",
        "DM_MOVIE_TRACE",
        "DM_PREPO_CUT",
    };
    for (size_t i = 0; i < sizeof wave26_unfiltered / sizeof *wave26_unfiltered; i++) {
        CHECK(!dm_player_diagnostic_key(wave26_unfiltered[i]), "Wave 26 switch not treated as diagnostic key");
        CHECK(!dm_player_env_dropped(wave26_unfiltered[i], "1"), "Wave 26 switch=1 kept in player env.txt");
        CHECK(!dm_player_env_dropped(wave26_unfiltered[i], "0"), "Wave 26 switch=0 kept in player env.txt");
    }
    // DM_NVN_SUBMIT_PROBES stays filtered on non-dev player builds (DM_DIAG=1 re-enables submit probes on player IPAs)
    CHECK(dm_player_diagnostic_key("DM_NVN_SUBMIT_PROBES") == 1, "DM_NVN_SUBMIT_PROBES stays filtered on non-dev player builds");
    CHECK(dm_player_env_dropped("DM_NVN_SUBMIT_PROBES", "1") == 1, "DM_NVN_SUBMIT_PROBES=1 stays dropped on non-dev player builds");
    CHECK(dm_player_diagnostic_key("DM_NVN_PROF"), "DM_NVN_PROF stays dropped");
    CHECK(dm_player_env_dropped("DM_NVN_PROF", "1"), "DM_NVN_PROF=1 stays dropped");
    CHECK(dm_player_diagnostic_key("DM_TEST_KEYRACE"), "DM_TEST_* stays dropped");
    CHECK(dm_player_diagnostic_key("MTL_DEBUG_LAYER"), "MTL_DEBUG_* stays dropped");
    CHECK(dm_player_diagnostic_key("MTL_SHADER_VALIDATION"), "MTL_SHADER_VALIDATION stays dropped");
    CHECK(dm_player_env_dropped("DM_SLOWFRAME", "0"), "DM_SLOWFRAME=0 stays dropped");
    CHECK(dm_player_env_dropped("DM_SLOWFRAME", ""), "DM_SLOWFRAME='' stays dropped");
    CHECK(!dm_player_env_dropped("DM_SLOWFRAME", "1"), "DM_SLOWFRAME=1 stays kept");
}

// ---------------------------------------------------------------------------
// 3. hle_movie MD_TRACE cadence model (mirrors dm/host/hle_movie.c)
// ---------------------------------------------------------------------------
typedef struct {
    unsigned long ncall[4];
} sim_mdec_t;

static int sim_md_trace_all_str(const char *e) {
    return e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
}

static int sim_md_trace_step(sim_mdec_t *d, int slot, int trace_all, int diag_on) {
    unsigned long n_ = ++d->ncall[slot];
    if (trace_all) return 2;   // verbose thread+decoder trace
    if (diag_on && (n_ <= 12 || !(n_ & (n_ - 1)))) return 1;   // legacy cadence
    return 0;   // lean silence
}

static void test_movie_trace_cadence(void) {
    CHECK(sim_md_trace_all_str(NULL) == 0, "DM_MOVIE_TRACE NULL is off");
    CHECK(sim_md_trace_all_str("") == 0, "DM_MOVIE_TRACE empty is off");
    CHECK(sim_md_trace_all_str("0") == 0, "DM_MOVIE_TRACE '0' is off");
    CHECK(sim_md_trace_all_str("off") == 0, "DM_MOVIE_TRACE 'off' is off");
    CHECK(sim_md_trace_all_str("1") == 1, "DM_MOVIE_TRACE '1' is on");

    // Lean default: 256 calls -> 0 logs, counter still reaches 256
    sim_mdec_t d = {0};
    int logs = 0;
    for (int i = 0; i < 256; i++) logs += sim_md_trace_step(&d, 0, 0, 0) != 0;
    CHECK(logs == 0, "MD_TRACE lean default emits 0 log lines over 256 calls");
    CHECK(d.ncall[0] == 256, "MD_TRACE lean default still increments ncall");

    // DM_DIAG=1: first 12 calls + powers of 2 (16, 32, 64, 128, 256) = 17 logs
    memset(&d, 0, sizeof d);
    logs = 0;
    for (int i = 0; i < 256; i++) logs += sim_md_trace_step(&d, 0, 0, 1) == 1;
    CHECK(logs == 17, "MD_TRACE under DM_DIAG=1 restores first-12 + 2^k cadence (17 of 256)");

    // DM_MOVIE_TRACE=1: logs every single call (256 of 256)
    memset(&d, 0, sizeof d);
    logs = 0;
    for (int i = 0; i < 256; i++) logs += sim_md_trace_step(&d, 0, 1, 0) == 2;
    CHECK(logs == 256, "MD_TRACE under DM_MOVIE_TRACE=1 logs every call (256 of 256)");
}

// ---------------------------------------------------------------------------
// 4. hle_audio stats_log gating model (mirrors dm/host/hle_audio.c)
// ---------------------------------------------------------------------------
static int sim_audio_stats_on_str(const char *e) {
    return !(e && (!strcmp(e, "0") || !strcmp(e, "off")));
}

static int sim_audio_should_log(const char *audio_stats_env, const char *diag_env, uint64_t underruns) {
    int stats_on = sim_audio_stats_on_str(audio_stats_env);
    int diag_on = sim_dm_diag_enabled_str(diag_env);
    if (!stats_on && !diag_on && !underruns) return 0;
    return 1;
}

static void test_audio_stats_gating(void) {
    // Lean mode (DM_AUDIO_STATS=0, DM_DIAG unset): silent on 0 underruns, loud on underruns > 0
    CHECK(sim_audio_should_log("0", NULL, 0) == 0, "audio stats silent in lean mode with 0 underruns");
    CHECK(sim_audio_should_log("off", NULL, 0) == 0, "audio stats silent with DM_AUDIO_STATS=off and 0 underruns");
    CHECK(sim_audio_should_log("0", NULL, 1) == 1, "audio stats still logs real underrun in lean mode");
    CHECK(sim_audio_should_log("0", NULL, 42) == 1, "audio stats still logs multiple underruns in lean mode");

    // DM_DIAG=1 overrides DM_AUDIO_STATS=0
    CHECK(sim_audio_should_log("0", "1", 0) == 1, "DM_DIAG=1 logs healthy audio windows");

    // Explicit DM_AUDIO_STATS=1 logs healthy windows
    CHECK(sim_audio_should_log("1", NULL, 0) == 1, "DM_AUDIO_STATS=1 logs healthy audio windows");

    // Standalone t_audio_stats.c (DM_AUDIO_STATS unset, DM_DIAG unset): logs healthy windows
    CHECK(sim_audio_should_log(NULL, NULL, 0) == 1, "unset DM_AUDIO_STATS defaults on for t_audio_stats.c");
}

// ---------------------------------------------------------------------------
// 5. hle_svc monotonic 256 MB alias-mapped peak hysteresis (mirrors hle_svc.c)
// ---------------------------------------------------------------------------
static int sim_svc_alias_mapped_log(int64_t before, int64_t after, int diag_on, _Atomic size_t *peak_slot) {
    if (before >> 28 == after >> 28) return 0;
    int emit = diag_on;
    if (!emit && after > 0) {
        size_t slot = (size_t)(after >> 28);
        size_t prev = atomic_load_explicit(peak_slot, memory_order_relaxed);
        while (slot > prev && !atomic_compare_exchange_weak_explicit(peak_slot, &prev, slot, memory_order_relaxed, memory_order_relaxed)) {}
        emit = slot > prev;
    }
    return emit;
}

static void test_svc_alias_peak_hysteresis(void) {
    const int64_t MB = 1024 * 1024;
    _Atomic size_t peak = 0;

    // Cross 256 MB (0 -> 256 MB): logs once
    CHECK(sim_svc_alias_mapped_log(240 * MB, 256 * MB, 0, &peak) == 1, "lean mode logs first 256 MB peak");
    CHECK(atomic_load(&peak) == 1, "peak_slot updated to 1");

    // Oscillate 40 times across 256 MB boundary (256 -> 240 -> 256 ...): 0 logs!
    int osc_logs = 0;
    for (int i = 0; i < 40; i++) {
        osc_logs += sim_svc_alias_mapped_log(256 * MB, 240 * MB, 0, &peak);
        osc_logs += sim_svc_alias_mapped_log(240 * MB, 256 * MB, 0, &peak);
    }
    CHECK(osc_logs == 0, "lean mode suppresses 40 oscillating 256 MB boundary crossings");

    // Cross new 512 MB peak (256 -> 512 MB): logs once
    CHECK(sim_svc_alias_mapped_log(500 * MB, 512 * MB, 0, &peak) == 1, "lean mode logs new 512 MB peak");
    CHECK(atomic_load(&peak) == 2, "peak_slot updated to 2");

    // Drop to 0 MB and climb back to 512 MB: 0 logs until > 512 MB
    CHECK(sim_svc_alias_mapped_log(512 * MB, 0, 0, &peak) == 0, "lean mode silent on drop to 0");
    CHECK(sim_svc_alias_mapped_log(0, 256 * MB, 0, &peak) == 0, "lean mode silent re-crossing 256 MB");
    CHECK(sim_svc_alias_mapped_log(256 * MB, 512 * MB, 0, &peak) == 0, "lean mode silent re-crossing 512 MB");
    CHECK(sim_svc_alias_mapped_log(512 * MB, 768 * MB, 0, &peak) == 1, "lean mode logs new 768 MB peak");
    CHECK(atomic_load(&peak) == 3, "peak_slot updated to 3");

    // Under DM_DIAG=1, oscillations still log both up and down
    int diag_logs = 0;
    for (int i = 0; i < 5; i++) {
        diag_logs += sim_svc_alias_mapped_log(256 * MB, 240 * MB, 1, &peak);
        diag_logs += sim_svc_alias_mapped_log(240 * MB, 256 * MB, 1, &peak);
    }
    CHECK(diag_logs == 10, "DM_DIAG=1 preserves legacy up/down boundary logging");
}

// ---------------------------------------------------------------------------
// 6. hle_bigstack dm_log_env_ready freeze model (mirrors dm/host/hle_bigstack.c)
// ---------------------------------------------------------------------------
static _Atomic int g_sim_lc_state = -1;
static _Atomic uint32_t g_sim_lc_n = 0;
static int g_sim_getenv_calls = 0;
static const char *g_sim_lc_env = NULL;

static const char *sim_lc_getenv(void) {
    g_sim_getenv_calls++;
    return g_sim_lc_env;
}

static void sim_dm_log_env_ready(void) {
    const char *e = sim_lc_getenv();
    atomic_store_explicit(&g_sim_lc_state, (e && *e == '1') ? 1 : 2, memory_order_relaxed);
}

static int sim_log_cost_on(void) {
    int x = atomic_load_explicit(&g_sim_lc_state, memory_order_relaxed);
    if (x > 0) return x == 1;
    if (x < 0 || !(atomic_fetch_add_explicit(&g_sim_lc_n, 1, memory_order_relaxed) & 255)) {
        const char *e = sim_lc_getenv();
        x = (e && *e == '1') ? 1 : 0;
        int cur = atomic_load_explicit(&g_sim_lc_state, memory_order_relaxed);
        if (cur <= 0) atomic_compare_exchange_strong_explicit(&g_sim_lc_state, &cur, x, memory_order_relaxed, memory_order_relaxed);
        else return cur == 1;
    }
    return x == 1;
}

static void test_log_cost_freeze(void) {
    // Scenario 1: DM_LOG_COST unset -> early pre-env check, then dm_log_env_ready freezes off permanently
    atomic_store(&g_sim_lc_state, -1);
    atomic_store(&g_sim_lc_n, 0);
    g_sim_getenv_calls = 0;
    g_sim_lc_env = NULL;

    CHECK(sim_log_cost_on() == 0, "pre-env log_cost_on is off when unset");
    CHECK(g_sim_getenv_calls == 1, "first pre-env check reads getenv once");
    sim_dm_log_env_ready();
    CHECK(g_sim_getenv_calls == 2, "dm_log_env_ready reads getenv once");
    for (int i = 0; i < 2000; i++) {
        CHECK(sim_log_cost_on() == 0, "post-freeze log_cost_on stays off");
    }
    CHECK(g_sim_getenv_calls == 2, "0 getenv calls over 2000 log lines after freeze");

    // Scenario 2: env.txt sets DM_LOG_COST=1 after early boot line -> dm_log_env_ready enables permanently
    atomic_store(&g_sim_lc_state, -1);
    atomic_store(&g_sim_lc_n, 0);
    g_sim_getenv_calls = 0;
    g_sim_lc_env = NULL;

    CHECK(sim_log_cost_on() == 0, "early pre-env line sees off");
    g_sim_lc_env = "1";
    sim_dm_log_env_ready();
    int before_loop = g_sim_getenv_calls;
    for (int i = 0; i < 2000; i++) {
        CHECK(sim_log_cost_on() == 1, "post-freeze DM_LOG_COST=1 stays on");
    }
    CHECK(g_sim_getenv_calls == before_loop, "0 getenv calls over 2000 log lines when frozen on");
}

int main(void) {
    test_diag_parsing_and_cache();
    test_apply_lean_defaults_precedence();
    test_player_env_header();
    test_movie_trace_cadence();
    test_audio_stats_gating();
    test_svc_alias_peak_hysteresis();
    test_log_cost_freeze();

    printf("t_w26_lean_host: %d checks, %d failures\n", g_checks, g_failed);
    return g_failed != 0;
}
