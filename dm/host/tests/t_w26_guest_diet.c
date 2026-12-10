// Standalone C11 verification for Wave 26-C (guest nn::diag, nn::lm, and nn::prepo diet):
// portable across Windows Clang and Apple Clang with -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined.
#ifdef _WIN32
#define _CRT_SECURE_NO_WARNINGS
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <limits.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint32_t Result;
#define RES_OK 0u

static int g_checks = 0;
static int g_fails = 0;
#define CHECK(cond, msg)                                                           \
    do {                                                                           \
        g_checks++;                                                                \
        if (!(cond)) {                                                             \
            g_fails++;                                                             \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, (msg));        \
        }                                                                          \
    } while (0)

static void test_setenv(const char *k, const char *v) {
#ifdef _WIN32
    if (v) {
        (void)_putenv_s(k, v);
    } else {
        (void)_putenv_s(k, "");
    }
#else
    if (v) {
        (void)setenv(k, v, 1);
    } else {
        (void)unsetenv(k);
    }
#endif
}

// ---------- Mirror of hle_sdk16.c dm_game_log_on() + nn::diag / nn::lm hooks ----------
static _Atomic int g_game_log_on = -1;
static int g_log_lines = 0;
static char g_last_log[256];

static int diag_env_enabled(const char *e) {
    return e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
}

static int dm_game_log_on(void) {
    int v = atomic_load_explicit(&g_game_log_on, memory_order_relaxed);
    if (v >= 0) return v;
    v = diag_env_enabled(getenv("DM_GAME_LOG")) || diag_env_enabled(getenv("DM_DIAG"));
    atomic_store_explicit(&g_game_log_on, v, memory_order_relaxed);
    return v;
}

static void reset_game_log_cache(void) {
    atomic_store_explicit(&g_game_log_on, -1, memory_order_relaxed);
}

static void h_diag_Put(const void *meta, const char *s, size_t n) {
    (void)meta;
    if (!dm_game_log_on()) return;
    if (!s || !n) return;
    if (n > 0x100000u) n = 0x100000u;
    while (n && (s[n - 1] == '\n' || s[n - 1] == '\0')) n--;
    if (n) {
        g_log_lines++;
        (void)snprintf(g_last_log, sizeof g_last_log, "[game] %.*s", (int)n, s);
    }
}

static void h_diag_Log(void) {}
static void h_diag_VLog(void) {}
static void h_diag_VLogR(void) {}
static void h_diag_CallObs(void) {}
static int h_diag_IsDbg(void) { return 0; }
static void h_lm_Init(void) {}
static void h_lm_PushText(void) {}
static unsigned h_lm_Flush(void) { return 1u; }
static void h_diag_Abort0(void) {}
static void h_diag_VAbort(void) {}

// ---------- Mirror of hle_offline.c nn::prepo hooks ----------
static Result h_prepo_Save(void) { return RES_OK; }
static Result h_prepo_SaveU(void) { return RES_OK; }
static Result h_prepo_SetEventId(void) { return RES_OK; }
static Result h_prepo_AddI64(void) { return RES_OK; }
static Result h_prepo_AddStr(void) { return RES_OK; }
static Result h_prepo_AddId(void) { return RES_OK; }
static Result h_prepo_AddF64(void) { return RES_OK; }
static Result h_prepo_AddBool(void) { return RES_OK; }
static Result h_prepo_AddBytes(void) { return RES_OK; }
static Result h_prepo_AddF32(void) { return RES_OK; }
static Result h_prepo_AddStruct(void) { return RES_OK; }
static Result h_prepo_AddArray(void) { return RES_OK; }
static Result h_prepo_SysSave(void) { return RES_OK; }
static Result h_prepo_SysSaveU(void) { return RES_OK; }
static Result h_prepo_SysSetEventId(void) { return RES_OK; }
static Result h_prepo_SysAddI64(void) { return RES_OK; }
static Result h_prepo_SysAddF64(void) { return RES_OK; }
static Result h_prepo_SysAddStr(void) { return RES_OK; }
static Result h_prepo_SysAddId(void) { return RES_OK; }
static Result h_prepo_SysAddBool(void) { return RES_OK; }
static Result h_prepo_SysAddBytes(void) { return RES_OK; }

// ---------- Mirror of loader.c force_skip_entry() & k_force_disabled table ----------
static const unsigned k_force_disabled = UINT_MAX;

typedef struct {
    const char *name;
    uintptr_t tag;
} force_ent_t;

static unsigned sym_hash(const char *s) {
    unsigned h = 2166136261u;
    for (; *s; s++) h = (h ^ (unsigned char)*s) * 16777619u;
    return h;
}

static int loader_env_on(const char *e) {
    return e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
}

static int loader_game_log_on(void) {
    return loader_env_on(getenv("DM_GAME_LOG")) || loader_env_on(getenv("DM_DIAG"));
}

static int loader_prepo_cut_on(void) {
    const char *e = getenv("DM_PREPO_CUT");
    if (!e || !*e) return 1;
    return strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
}

static const char *const k_diag_lm_gated[] = {
    "_ZN2nn4diag6detail7LogImplERKNS0_11LogMetaDataEPKcz",
    "_ZN2nn4diag6detail8VLogImplERKNS0_11LogMetaDataEPKcSt9__va_list",
    "_ZN2nn4diag6detail8VLogImplERKNS0_11LogMetaDataEPKcRSt9__va_list",
    "_ZN2nn4diag6detail18CallAllLogObserverERKNS0_11LogMetaDataERKNS0_7LogBodyE",
    "_ZN2nn2lm6detail20LogPacketTransmitter11PushTextLogEPKcm",
    "_ZN2nn2lm6detail24LogPacketTransmitterBase5FlushEb",
};
_Static_assert(sizeof k_diag_lm_gated / sizeof *k_diag_lm_gated == 6, "6 diag/lm entries gated by DM_GAME_LOG/DM_DIAG");

static const char *const k_prepo_ser_gated[] = {
    "_ZN2nn5prepo10PlayReport10SetEventIdEPKc",
    "_ZN2nn5prepo10PlayReport3AddEPKcl",
    "_ZN2nn5prepo10PlayReport3AddEPKcS3_",
    "_ZN2nn5prepo10PlayReport3AddEPKcRKNS0_10Any64BitIdE",
    "_ZN2nn5prepo10PlayReport3AddEPKcd",
    "_ZN2nn5prepo10PlayReport3AddEPKcb",
    "_ZN2nn5prepo10PlayReport3AddEPKcPKvm",
    "_ZN2nn5prepo10PlayReport3AddEPKcf",
    "_ZN2nn5prepo10PlayReport3AddEPKcRKNS0_6StructE",
    "_ZN2nn5prepo10PlayReport3AddEPKcRKNS0_5ArrayE",
    "_ZN2nn5prepo16SystemPlayReport10SetEventIdEPKc",
    "_ZN2nn5prepo16SystemPlayReport3AddEPKcl",
    "_ZN2nn5prepo16SystemPlayReport3AddEPKcd",
    "_ZN2nn5prepo16SystemPlayReport3AddEPKcS3_",
    "_ZN2nn5prepo16SystemPlayReport3AddEPKcRKNS0_10Any64BitIdE",
    "_ZN2nn5prepo16SystemPlayReport3AddEPKcb",
    "_ZN2nn5prepo16SystemPlayReport3AddEPKcPKvm",
};
_Static_assert(sizeof k_prepo_ser_gated / sizeof *k_prepo_ser_gated == 17, "17 prepo serialization entries gated by DM_PREPO_CUT");

static int force_skip_entry(const char *name, int game_log, int prepo_cut) {
    if (game_log) {
        for (size_t k = 0; k < sizeof k_diag_lm_gated / sizeof *k_diag_lm_gated; k++)
            if (!strcmp(name, k_diag_lm_gated[k])) return 1;
    }
    if (!prepo_cut) {
        for (size_t k = 0; k < sizeof k_prepo_ser_gated / sizeof *k_prepo_ser_gated; k++)
            if (!strcmp(name, k_prepo_ser_gated[k])) return 1;
    }
    return 0;
}

static const force_ent_t k_all_table[] = {
    {"_ZN2nn4diag6detail7PutImplERKNS0_11LogMetaDataEPKcm", 1},
    {"_ZN2nn4diag6detail7LogImplERKNS0_11LogMetaDataEPKcz", 2},
    {"_ZN2nn4diag6detail8VLogImplERKNS0_11LogMetaDataEPKcSt9__va_list", 3},
    {"_ZN2nn4diag6detail8VLogImplERKNS0_11LogMetaDataEPKcRSt9__va_list", 4},
    {"_ZN2nn4diag6detail18CallAllLogObserverERKNS0_11LogMetaDataERKNS0_7LogBodyE", 5},
    {"_ZN2nn4diag18IsDebuggerAttachedEv", 6},
    {"_ZN2nn2lm10InitializeEv", 7},
    {"_ZN2nn2lm6detail20LogPacketTransmitter11PushTextLogEPKcm", 8},
    {"_ZN2nn2lm6detail24LogPacketTransmitterBase5FlushEb", 9},
    {"_ZN2nn4diag6detail9AbortImplEv", 10},
    {"_ZN2nn4diag6detail10VAbortImplEPKcS3_S3_iPKNS_6ResultEPKNS_2os17UserExceptionInfoES3_RSt9__va_list", 11},
    {"_ZN2nn5prepo10PlayReport4SaveEv", 12},
    {"_ZN2nn5prepo10PlayReport4SaveERKNS_7account3UidE", 13},
    {"_ZN2nn5prepo10PlayReport10SetEventIdEPKc", 14},
    {"_ZN2nn5prepo10PlayReport3AddEPKcl", 15},
    {"_ZN2nn5prepo10PlayReport3AddEPKcS3_", 16},
    {"_ZN2nn5prepo10PlayReport3AddEPKcRKNS0_10Any64BitIdE", 17},
    {"_ZN2nn5prepo10PlayReport3AddEPKcd", 18},
    {"_ZN2nn5prepo10PlayReport3AddEPKcb", 19},
    {"_ZN2nn5prepo10PlayReport3AddEPKcPKvm", 20},
    {"_ZN2nn5prepo10PlayReport3AddEPKcf", 21},
    {"_ZN2nn5prepo10PlayReport3AddEPKcRKNS0_6StructE", 22},
    {"_ZN2nn5prepo10PlayReport3AddEPKcRKNS0_5ArrayE", 23},
    {"_ZN2nn5prepo16SystemPlayReport4SaveEv", 24},
    {"_ZN2nn5prepo16SystemPlayReport4SaveERKNS_7account3UidE", 25},
    {"_ZN2nn5prepo16SystemPlayReport10SetEventIdEPKc", 26},
    {"_ZN2nn5prepo16SystemPlayReport3AddEPKcl", 27},
    {"_ZN2nn5prepo16SystemPlayReport3AddEPKcd", 28},
    {"_ZN2nn5prepo16SystemPlayReport3AddEPKcS3_", 29},
    {"_ZN2nn5prepo16SystemPlayReport3AddEPKcRKNS0_10Any64BitIdE", 30},
    {"_ZN2nn5prepo16SystemPlayReport3AddEPKcb", 31},
    {"_ZN2nn5prepo16SystemPlayReport3AddEPKcPKvm", 32},
};

typedef struct {
    unsigned hits[64];
    unsigned idx[128];
    unsigned mask;
    unsigned n;
    unsigned duplicates;
    unsigned disabled;
} force_table_t;

static void sim_force_init(force_table_t *ft) {
    memset(ft, 0, sizeof *ft);
    ft->n = (unsigned)(sizeof k_all_table / sizeof *k_all_table);
    ft->mask = 127u;
    int game_log = loader_game_log_on();
    int prepo_cut = loader_prepo_cut_on();
    for (unsigned i = 0; i < ft->n; i++) {
        if (force_skip_entry(k_all_table[i].name, game_log, prepo_cut)) {
            ft->hits[i] = k_force_disabled;
            ft->disabled++;
        }
        for (unsigned j = sym_hash(k_all_table[i].name) & ft->mask;; j = (j + 1u) & ft->mask) {
            if (!ft->idx[j]) { ft->idx[j] = i + 1u; break; }
            if (!strcmp(k_all_table[ft->idx[j] - 1u].name, k_all_table[i].name)) {
                ft->duplicates++;
                break;
            }
        }
    }
}

static uintptr_t sim_force_lookup(force_table_t *ft, const char *name) {
    for (unsigned j = sym_hash(name) & ft->mask; ft->idx[j]; j = (j + 1u) & ft->mask) {
        unsigned i = ft->idx[j] - 1u;
        if (!strcmp(k_all_table[i].name, name)) {
            if (ft->hits[i] == k_force_disabled) return 0u;
            ft->hits[i]++;
            return k_all_table[i].tag;
        }
    }
    return 0u;
}

static void test_dm_game_log_on(void) {
    test_setenv("DM_GAME_LOG", NULL);
    test_setenv("DM_DIAG", NULL);
    reset_game_log_cache();
    CHECK(dm_game_log_on() == 0, "default: dm_game_log_on() == 0");

    // PutImpl must stay silent when off
    g_log_lines = 0;
    h_diag_Put(NULL, "hello\n", 6);
    CHECK(g_log_lines == 0, "h_diag_Put silenced when dm_game_log_on() == 0");

    // DM_GAME_LOG=1 enables logging
    test_setenv("DM_GAME_LOG", "1");
    reset_game_log_cache();
    CHECK(dm_game_log_on() == 1, "DM_GAME_LOG=1 -> dm_game_log_on() == 1");

    // Caching: flipping env without cache reset keeps cached value
    test_setenv("DM_GAME_LOG", "0");
    CHECK(dm_game_log_on() == 1, "dm_game_log_on() stays cached mid-run");

    // PutImpl emits trimmed message when enabled
    g_log_lines = 0;
    g_last_log[0] = '\0';
    h_diag_Put(NULL, "hello diag\n\0", 12);
    CHECK(g_log_lines == 1 && strcmp(g_last_log, "[game] hello diag") == 0,
          "h_diag_Put logs trimmed [game] line when enabled");

    // DM_GAME_LOG=0 and DM_GAME_LOG=off both disable
    reset_game_log_cache();
    CHECK(dm_game_log_on() == 0, "DM_GAME_LOG=0 -> dm_game_log_on() == 0");

    test_setenv("DM_GAME_LOG", "off");
    reset_game_log_cache();
    CHECK(dm_game_log_on() == 0, "DM_GAME_LOG=off -> dm_game_log_on() == 0");

    // DM_DIAG=1 enables even when DM_GAME_LOG=0
    test_setenv("DM_GAME_LOG", "0");
    test_setenv("DM_DIAG", "1");
    reset_game_log_cache();
    CHECK(dm_game_log_on() == 1, "DM_DIAG=1 -> dm_game_log_on() == 1");

    // DM_DIAG=0 and DM_DIAG=off both disable
    test_setenv("DM_GAME_LOG", NULL);
    test_setenv("DM_DIAG", "0");
    reset_game_log_cache();
    CHECK(dm_game_log_on() == 0, "DM_DIAG=0 -> dm_game_log_on() == 0");

    test_setenv("DM_DIAG", "off");
    reset_game_log_cache();
    CHECK(dm_game_log_on() == 0, "DM_DIAG=off -> dm_game_log_on() == 0");

    test_setenv("DM_GAME_LOG", NULL);
    test_setenv("DM_DIAG", NULL);
    reset_game_log_cache();
}

static void test_loader_force_gating(void) {
    force_table_t ft;

    // 1. Default: DM_GAME_LOG unset, DM_DIAG unset, DM_PREPO_CUT unset -> all active
    test_setenv("DM_GAME_LOG", NULL);
    test_setenv("DM_DIAG", NULL);
    test_setenv("DM_PREPO_CUT", NULL);
    sim_force_init(&ft);
    CHECK(ft.duplicates == 0, "default: 0 duplicates in forced takeover table");
    CHECK(ft.disabled == 0, "default: 0 entries disabled");
    for (unsigned i = 0; i < ft.n; i++) {
        CHECK(sim_force_lookup(&ft, k_all_table[i].name) == k_all_table[i].tag,
              "default: every hook active");
    }

    // 2. DM_GAME_LOG=1: 6 diag/lm entries disabled, PutImpl/IsDbg/lm::Init/Abort/prepo stay active
    test_setenv("DM_GAME_LOG", "1");
    sim_force_init(&ft);
    CHECK(ft.duplicates == 0 && ft.disabled == 6, "DM_GAME_LOG=1: exactly 6 diag/lm entries disabled");
    for (size_t k = 0; k < sizeof k_diag_lm_gated / sizeof *k_diag_lm_gated; k++) {
        CHECK(sim_force_lookup(&ft, k_diag_lm_gated[k]) == 0u,
              "DM_GAME_LOG=1: gated diag/lm entry left to guest");
    }
    CHECK(sim_force_lookup(&ft, "_ZN2nn4diag6detail7PutImplERKNS0_11LogMetaDataEPKcm") == 1u,
          "DM_GAME_LOG=1: PutImpl stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn4diag18IsDebuggerAttachedEv") == 6u,
          "DM_GAME_LOG=1: IsDebuggerAttached stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn2lm10InitializeEv") == 7u,
          "DM_GAME_LOG=1: lm::Initialize stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn4diag6detail9AbortImplEv") == 10u,
          "DM_GAME_LOG=1: AbortImpl stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn5prepo10PlayReport3AddEPKcl") == 15u,
          "DM_GAME_LOG=1: PlayReport::Add stays active");

    // 3. DM_DIAG=1: identical 6 diag/lm entries disabled
    test_setenv("DM_GAME_LOG", NULL);
    test_setenv("DM_DIAG", "1");
    sim_force_init(&ft);
    CHECK(ft.disabled == 6, "DM_DIAG=1: exactly 6 diag/lm entries disabled");
    for (size_t k = 0; k < sizeof k_diag_lm_gated / sizeof *k_diag_lm_gated; k++) {
        CHECK(sim_force_lookup(&ft, k_diag_lm_gated[k]) == 0u,
              "DM_DIAG=1: gated diag/lm entry left to guest");
    }
    CHECK(sim_force_lookup(&ft, "_ZN2nn4diag18IsDebuggerAttachedEv") == 6u,
          "DM_DIAG=1: IsDebuggerAttached stays active");

    // 4. DM_PREPO_CUT=0: exactly 17 PlayReport/SystemPlayReport SetEventId/Add entries disabled; Save* stays active
    test_setenv("DM_DIAG", NULL);
    test_setenv("DM_PREPO_CUT", "0");
    sim_force_init(&ft);
    CHECK(ft.disabled == 17, "DM_PREPO_CUT=0: exactly 17 prepo serialization entries disabled");
    for (size_t k = 0; k < sizeof k_prepo_ser_gated / sizeof *k_prepo_ser_gated; k++) {
        CHECK(sim_force_lookup(&ft, k_prepo_ser_gated[k]) == 0u,
              "DM_PREPO_CUT=0: prepo serialization entry left to guest");
    }
    CHECK(sim_force_lookup(&ft, "_ZN2nn5prepo10PlayReport4SaveEv") == 12u,
          "DM_PREPO_CUT=0: PlayReport::Save stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn5prepo10PlayReport4SaveERKNS_7account3UidE") == 13u,
          "DM_PREPO_CUT=0: PlayReport::Save(Uid) stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn5prepo16SystemPlayReport4SaveEv") == 24u,
          "DM_PREPO_CUT=0: SystemPlayReport::Save stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn5prepo16SystemPlayReport4SaveERKNS_7account3UidE") == 25u,
          "DM_PREPO_CUT=0: SystemPlayReport::Save(Uid) stays active");
    CHECK(sim_force_lookup(&ft, "_ZN2nn4diag6detail7LogImplERKNS0_11LogMetaDataEPKcz") == 2u,
          "DM_PREPO_CUT=0: diag LogImpl stays active");

    // 5. DM_PREPO_CUT=off behaves identically to DM_PREPO_CUT=0
    test_setenv("DM_PREPO_CUT", "off");
    sim_force_init(&ft);
    CHECK(ft.disabled == 17, "DM_PREPO_CUT=off: exactly 17 prepo serialization entries disabled");

    // 6. Combined DM_GAME_LOG=1 + DM_PREPO_CUT=0 -> 23 disabled, 9 always-on hooks remain active
    test_setenv("DM_GAME_LOG", "1");
    test_setenv("DM_PREPO_CUT", "0");
    sim_force_init(&ft);
    CHECK(ft.disabled == 23, "DM_GAME_LOG=1 + DM_PREPO_CUT=0: 23 entries disabled");

    // 7. DM_PREPO_CUT=1 re-enables all 17 prepo hooks
    test_setenv("DM_GAME_LOG", NULL);
    test_setenv("DM_PREPO_CUT", "1");
    sim_force_init(&ft);
    CHECK(ft.disabled == 0, "DM_PREPO_CUT=1: 0 entries disabled");

    test_setenv("DM_PREPO_CUT", NULL);
}

static void test_hook_return_values(void) {
    h_diag_Log();
    h_diag_VLog();
    h_diag_VLogR();
    h_diag_CallObs();
    h_lm_Init();
    h_lm_PushText();
    h_diag_Abort0();
    h_diag_VAbort();

    CHECK(h_diag_IsDbg() == 0, "h_diag_IsDbg() == 0");
    CHECK(h_lm_Flush() == 1u, "h_lm_Flush() == 1 (true)");

    typedef Result (*prepo_fn_t)(void);
    static const prepo_fn_t k_prepo_fns[] = {
        h_prepo_Save,
        h_prepo_SaveU,
        h_prepo_SetEventId,
        h_prepo_AddI64,
        h_prepo_AddStr,
        h_prepo_AddId,
        h_prepo_AddF64,
        h_prepo_AddBool,
        h_prepo_AddBytes,
        h_prepo_AddF32,
        h_prepo_AddStruct,
        h_prepo_AddArray,
        h_prepo_SysSave,
        h_prepo_SysSaveU,
        h_prepo_SysSetEventId,
        h_prepo_SysAddI64,
        h_prepo_SysAddF64,
        h_prepo_SysAddStr,
        h_prepo_SysAddId,
        h_prepo_SysAddBool,
        h_prepo_SysAddBytes,
    };
    _Static_assert(sizeof k_prepo_fns / sizeof *k_prepo_fns == 21, "2 existing + 19 new prepo hooks");
    for (size_t i = 0; i < sizeof k_prepo_fns / sizeof *k_prepo_fns; i++) {
        CHECK(k_prepo_fns[i]() == RES_OK, "h_prepo_* returns RES_OK (0)");
    }
}

int main(void) {
    test_dm_game_log_on();
    test_loader_force_gating();
    test_hook_return_values();
    printf("t_w26_guest_diet: %d checks, %d failed\n", g_checks, g_fails);
    return g_fails != 0 ? 1 : 0;
}
