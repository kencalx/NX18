// Exercise production build gates and frame-limit writes against sparse synthetic module memory; Unreal's rows come from the console variables the rewriter names in main's fixups,
// a target frame rate the game steps by from the field it names there (FPS_TARGET_PTR, FPS_TARGET_FIELD), Unreal's fixed frame rate on GEngine (UE_FIXED_RATE_PTR / _FIELD), and
// Unity's targetFrameRate and vSyncCount from its internal-call table (UNITY_*).
#include "../hle.h"
#undef DM_GAME_FPS_MAX
static int test_fps_max = 120;
#define DM_GAME_FPS_MAX test_fps_max
static int test_high = 120;   // what the frame step's hold allows (hle_nvn.c)
int nvn_fps_high_now(void) { return test_high; }
static const char *test_hold;   // the graphics layer's heat or Low Power Mode hold (hle_nvn.c nvn_fps_hold_why): NULL, or its cause
const char *nvn_fps_hold_why(void) { return test_hold; }
#include "../hle_fpslock.c"
#include <assert.h>
#include <math.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

static module_t test_modules[1];
module_t *g_mod = test_modules;
int g_nmod;
static int writes;
static const float M60 = 1000.0f / (1000.0f / 60 - 0.5f);   // a frame rate float at 60 with the margin (DM_FPSLOCK_MARGIN): 61.86 fps, the frame time less MS_MARGIN
void dm_guest_write_prepare(void *p, size_t n) { (void)p; assert(n == 1 || n == 4 || n == 8); writes++; }

// adrp / add of a module offset into register r, at word i of the text (module offsets: the text at 0)
static void cvar(const char *name, uint64_t off) { strcpy(g_mod[0].ue_cvar[g_mod[0].n_ue_cvar].name, name); g_mod[0].ue_cvar[g_mod[0].n_ue_cvar++].off = off; }

static void adrp_add(uint32_t *t, uint32_t i, int r, uint64_t target) {
    int64_t imm = (int64_t)((target & ~0xfffull) - ((i * 4ull) & ~0xfffull)) >> 12;
    t[i] = 0x90000000u | (uint32_t)(imm & 3) << 29 | (uint32_t)((imm >> 2) & 0x7ffff) << 5 | (uint32_t)r;
    t[i + 1] = 0x91000000u | (uint32_t)(target & 0xfff) << 10 | (uint32_t)r << 5 | (uint32_t)r;
}
// A Frostbite main in miniature: the class name and field names in read-only data, the class record and its field list, the static constructor's registration of the
// type info and a reader's settings lookup in the text, the instance cache word and the instance
static uint8_t *frostbite(uint8_t *base, uint8_t *inst) {
    g_mod[0].text_end = 0x1000; g_mod[0].ro_off = 0x2000; g_mod[0].size = 0x13000000;
    uint64_t b = (uint64_t)(uintptr_t)base, rec = 0x3008, fields = 0x3100, ti = 0x40000, cache = 0x41000;
    static const char names[] = "\0SimulationTimeSettingsX\0SimulationTimeSettings\0ForceSimRate\0MaxSimFps";
    memcpy(base + 0x2000, names, sizeof names);
    *(uint64_t *)(base + 0x3000) = b + 0x2001;   // a record of another class whose name starts the same
    *(uint64_t *)(base + rec) = b + 0x2019; *(uint64_t *)(base + rec + 0x40) = b + fields;
    *(uint64_t *)(base + fields) = b + 0x203d; *(uint32_t *)(base + fields + 0x10) = 0x34;
    *(uint64_t *)(base + fields + 0x20) = b + 0x2030; *(uint32_t *)(base + fields + 0x30) = 0x38;
    uint32_t *t = (uint32_t *)base;
    adrp_add(t, 100, 19, ti); adrp_add(t, 102, 8, rec); t[104] = 0xF9000000u | 19 << 5 | 8;   // str x8, [x19]
    adrp_add(t, 200, 2, 0x42000);   // another word in x2 well before the lookup
    adrp_add(t, 220, 1, ti); adrp_add(t, 222, 2, cache); t[224] = 0x94000000u;   // bl
    *(uint64_t *)(inst + 8) = b + ti; *(uint64_t *)(base + cache) = (uint64_t)(uintptr_t)inst;
    return inst;
}

static void check(int which) {
    int uc = which >= 32 && which <= 36 ? which + 9 : which >= 38 && which <= 41 ? which + 8 : 0;   // Unity NVN cases, in upstream's numbering (41 to 49) so its test logic reads the same
    size_t len = 0x13000000;
    uint8_t *base = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(base != MAP_FAILED);
    g_nmod = 1; strcpy(g_mod[0].name, "main"); g_mod[0].base = base;
    strcpy(g_mod[0].build_id, "94ceae325c205c4b9d6f7235552f28fd");
    setenv("DM_FPS_TARGET", which == 27 ? "0" : which == 26 ? "120" : which >= 25 ? "60" : which == 22 || which == 24 ? "60" : which >= 19 ? "120" : which == 1 || which == 10 || which == 18 ? "30" : which == 2 || which == 11 ? "0" : "60", 1);
    if (which == 20) test_fps_max = 60;
    if (which == 31) setenv("DM_FPSLOCK_MARGIN", "0", 1); else unsetenv("DM_FPSLOCK_MARGIN");
    int32_t *unity = (int32_t *)(base + 0x4afc868);
    *unity = which == 1 ? 60 : which == 4 ? -1 : which == 5 ? 0 : 30;
    uint8_t object[0x500] = {0};
    float *f = NULL; int32_t *sync = NULL;
    if (which >= 65) {
        // 65..68: Frostbite out-of-line TypeInfo constructor registration (adrp/add x1 = rec, x0 = ti, bl):
        // 65 = mov x0, x20; 66 = direct adrp/add x0, ti; 67 = wrong record pointer in [ti] rejected; 68 = ambiguous two ti rejected.
        uint32_t *t = (uint32_t *)base;
        uint8_t inst[64] = {0};
        frostbite(base, inst);
        memset(t + 100, 0, 5 * sizeof *t);
        g_mod[0].data_off = 0x40000;
        *(uintptr_t *)(base + 0x40000) = (uintptr_t)(base + (which == 67 ? 0x3058 : 0x3008));
        if (which == 66) {
            adrp_add(t, 100, 0, 0x40000);
            adrp_add(t, 102, 1, 0x3008);
            t[104] = 0x94000000u;   // bl
        } else {
            adrp_add(t, 100, 20, 0x40000);
            adrp_add(t, 102, 1, 0x3008);
            t[104] = 0xaa1403e0u;   // mov x0, x20
            t[105] = 0x52801402u;   // mov w2, #0xa0
            t[106] = 0x94000000u;   // bl
        }
        if (which == 68) {
            *(uintptr_t *)(base + 0x40008) = (uintptr_t)(base + 0x3008);
            adrp_add(t, 120, 20, 0x40008);
            adrp_add(t, 122, 1, 0x3008);
            t[124] = 0xaa1403e0u;   // mov x0, x20
            t[125] = 0x94000000u;   // bl
        }
        *(float *)(inst + 0x34) = 30;
        *(int32_t *)(inst + 0x38) = 30;
        setenv("DM_FPS_TARGET", "60", 1);
        int ok = which == 65 || which == 66;
        assert(dm_fps_lock_engine() == ok);
        dm_fps_lock_tick(); dm_fps_lock_tick();
        assert(*(float *)(inst + 0x34) == (ok ? 60 : 30) && *(int32_t *)(inst + 0x38) == (ok ? 60 : 30));
        assert(writes == (ok ? 2 : 0));
        munmap(base, len); return;
    }
    if (which >= 59) {
        // 59..64: Katana int32 FPS table mode enum (1=30, 2=60, 3=120 fps, guard cur <= 8):
        // 59 = 60 fps (1 -> 2, re-applied if game resets to 1); 60 = 30 fps (2 -> 1);
        // 61 = 120 fps (2 -> 3, follows hold 60 -> 2 and 120 -> 3); 62 = 0 (untouched);
        // 63 = invalid (>8) untouched; 64 = out-of-range offset ignored.
        g_mod[0].data_off = 0x6000; g_mod[0].size = len;
        g_mod[0].fps_mode_i32 = which == 64 ? len : 0x6020;
        int32_t *m = (int32_t *)(base + 0x6020);
        m[-1] = 0x55555555; m[1] = (int32_t)0xaaaaaaaa;
        *m = which == 59 ? 1 : which == 63 ? 9 : 2;
        if (which == 60) setenv("DM_FPS_TARGET", "30", 1);
        else if (which == 61) setenv("DM_FPS_TARGET", "120", 1);
        else if (which == 62) setenv("DM_FPS_TARGET", "0", 1);
        else setenv("DM_FPS_TARGET", "60", 1);
        assert(dm_fps_lock_engine() == (which != 64));
        dm_fps_lock_tick(); dm_fps_lock_tick();
        if (which == 59) {
            assert(*m == 2 && writes == 1);
            *m = 1; dm_fps_lock_tick();
            assert(*m == 2 && writes == 2);
        } else if (which == 60) {
            assert(*m == 1 && writes == 1);
        } else if (which == 61) {
            assert(*m == 3 && writes == 1);
            test_high = 60; dm_fps_lock_tick(); assert(*m == 2 && writes == 2);
            test_high = 120; dm_fps_lock_tick(); assert(*m == 3 && writes == 3);
        } else if (which == 62 || which == 64) {
            assert(*m == 2 && writes == 0);
        } else {
            assert(*m == 9 && writes == 0);
        }
        assert(m[-1] == 0x55555555 && m[1] == (int32_t)0xaaaaaaaa);
        munmap(base, len); return;
    }
    if (which >= 54) {
        // 54..58: CryEngine sys_MaxFPS (int32) + Saber render-thread minimum period (float s, CAP_SECS_F32):
        // 54 = 60 fps (30 -> 60, 0.022 -> 16.167 ms; re-applies if cutscene resets sys_MaxFPS to 30);
        // 55 = 30 fps (30 stays 30, 0.022 <= 33.333 ms untouched; 60 -> 30);
        // 56 = 0 (leaves both untouched); 57 = pre-init (-1 / 0.0) untouched until initialized;
        // 58 = out-of-range offsets ignored.
        g_mod[0].data_off = 0x6000; g_mod[0].size = len;
        g_mod[0].cry_maxfps = which == 58 ? len : 0x6100;
        g_mod[0].cry_render_period = which == 58 ? len + 4 : 0x6200;
        int32_t *mx = (int32_t *)(base + 0x6100);
        float *per = (float *)(base + 0x6200);
        *mx = which == 57 ? -1 : which == 55 ? 60 : 30;
        *per = which == 57 ? 0.0f : 0.022f;
        if (which == 55) setenv("DM_FPS_TARGET", "30", 1);
        else if (which == 56) setenv("DM_FPS_TARGET", "0", 1);
        else setenv("DM_FPS_TARGET", "60", 1);
        assert(dm_fps_lock_engine() == (which != 58));
        dm_fps_lock_tick(); dm_fps_lock_tick();
        if (which == 54) {
            assert(*mx == 60 && fabsf(*per - ms_want(60) * 1e-3f) < 1e-6f && writes == 2);
            *mx = 30; dm_fps_lock_tick();
            assert(*mx == 60 && writes == 3);
        } else if (which == 55) {
            assert(*mx == 30 && fabsf(*per - 0.022f) < 1e-6f && writes == 1);
        } else if (which == 56 || which == 58) {
            assert(*mx == 30 && fabsf(*per - 0.022f) < 1e-6f && writes == 0);
        } else {
            assert(*mx == -1 && *per == 0.0f && writes == 0);
            *mx = 30; *per = 0.022f; dm_fps_lock_tick();
            assert(*mx == 60 && fabsf(*per - ms_want(60) * 1e-3f) < 1e-6f && writes == 2);
        }
        munmap(base, len); return;
    }
    if (which >= 48) {
        // 48..53: Katana MaxFPSType uint8 enum (0=30, 1=60, 2=120 fps):
        // 48 = 60 fps (0 -> 1, re-applied if game resets to 0); 49 = 30 fps (1 -> 0);
        // 50 = 120 fps (0 -> 2); 51 = 0 (leaves game's 0 intact);
        // 52 = invalid byte (>2) left untouched; 53 = out-of-range offset ignored.
        g_mod[0].data_off = 0x6000; g_mod[0].size = len;
        g_mod[0].fps_mode_u8 = which == 53 ? len : 0x6018;
        uint8_t *m = base + 0x6018;
        m[-1] = 0x55; m[1] = 0xaa;
        *m = which == 49 ? 1 : which == 52 ? 3 : 0;
        if (which == 49) setenv("DM_FPS_TARGET", "30", 1);
        else if (which == 50) setenv("DM_FPS_TARGET", "120", 1);
        else if (which == 51) setenv("DM_FPS_TARGET", "0", 1);
        else setenv("DM_FPS_TARGET", "60", 1);
        assert(dm_fps_lock_engine() == (which != 53));
        dm_fps_lock_tick(); dm_fps_lock_tick();
        if (which == 48) {
            assert(*m == 1 && writes == 1);
            *m = 0; dm_fps_lock_tick();
            assert(*m == 1 && writes == 2);
        } else if (which == 49) {
            assert(*m == 0 && writes == 1);
        } else if (which == 50) {
            assert(*m == 2 && writes == 1);
        } else if (which == 51 || which == 53) {
            assert(*m == 0 && writes == 0);
        } else {
            assert(*m == 3 && writes == 0);
        }
        assert(m[-1] == 0x55 && m[1] == 0xaa);
        munmap(base, len); return;
    }
    if (which >= 44) {
        // 44..47: Anvil-style float target with 2 copies (active + backup) and <40 fps low-rate flag:
        // 44 = 60 fps (writes both floats with margin + clears low-rate flag to 0); 45 = 30 fps (writes both floats + sets flag to 1);
        // 46 = 0 (leaves game's 30 fps & flag intact); 47 = out-of-range flag ignored safely.
        g_mod[0].data_off = 0x6000; g_mod[0].size = len;
        g_mod[0].fps_target_ptr = 0x6000; g_mod[0].fps_target_field = 0x98;
        g_mod[0].fps_target_f32 = 1; g_mod[0].fps_target_copies = 2;
        g_mod[0].fps_low_rate_flag = which == 47 ? len : 0x6019;
        *(uintptr_t *)(base + 0x6000) = (uintptr_t)object;
        float *rate = (float *)(object + 0x98);
        uint8_t *lrf = base + 0x6019;
        lrf[-1] = 0x55; lrf[1] = 0xaa;
        rate[0] = which == 45 ? 60.0f : 30.0f;
        rate[1] = which == 45 ? 60.0f : 30.0f;
        *lrf = which == 45 ? 0 : 1;
        if (which == 45) setenv("DM_FPS_TARGET", "30", 1);
        else if (which == 46) setenv("DM_FPS_TARGET", "0", 1);
        else setenv("DM_FPS_TARGET", "60", 1);
        assert(dm_fps_lock_engine() == 1);
        dm_fps_lock_tick(); dm_fps_lock_tick();
        if (which == 44) {
            assert(rate[0] == M60 && rate[1] == M60 && *lrf == 0 && writes == 3);
            rate[0] = 30.0f; *lrf = 1;
            dm_fps_lock_tick();
            assert(rate[0] == M60 && rate[1] == M60 && *lrf == 0 && writes == 5);
        } else if (which == 45) {
            assert(rate[0] == 30.0f && rate[1] == 30.0f && *lrf == 1 && writes == 3);
        } else if (which == 46) {
            assert(rate[0] == 30.0f && rate[1] == 30.0f && *lrf == 1 && writes == 0);
        } else {
            assert(rate[0] == M60 && rate[1] == M60 && *lrf == 1 && writes == 2);
        }
        assert(lrf[-1] == 0x55 && lrf[1] == 0xaa);
        munmap(base, len); return;
    }
    if (which <= 5 && which != 3) g_mod[0].unity_target_fps = 0x4afc868;   // 0 to 5: Unity's targetFrameRate where the rewriter found it (Pokémon Brilliant Diamond 1.3.0); 3: nothing found
    if (which >= 42) {
        // 42: DM_FPS_TARGET=0 with the fresh-stamp waiter verified (SONIC PICO PARK 1.0.1a, upstream ea1391a76 case 67): the period is cleared at the game's vSyncCount 1, left
        // at its vSyncCount 2, and cleared again when the game returns to 1. 43: without the verified waiter the period stays at vSyncCount 1 (upstream case 68)
        sync = (int32_t *)(base + 0x6000);
        f = (float *)(base + 0x6010);
        g_mod[0].unity_nvn_count = 0x6000; g_mod[0].unity_nvn_period = 0x6010;
        g_mod[0].unity_nvn_single_vblank = which == 42;
        setenv("DM_FPS_TARGET", "0", 1);
        *sync = 1; *f = 1.0f / 60.0f;
        assert(dm_fps_lock_engine() == 1);
        dm_fps_lock_tick();
        if (which == 42) {
            assert(*sync == 1 && *f == 0.0f && writes == 1);
            dm_fps_lock_tick(); assert(writes == 1);
            *sync = 2; *f = 2.0f / 60.0f;
            dm_fps_lock_tick(); assert(*sync == 2 && *f == 2.0f / 60.0f && writes == 1);
            *sync = 1; *f = 1.0f / 60.0f;
            dm_fps_lock_tick(); assert(*sync == 1 && *f == 0.0f && writes == 2);
        } else {
            assert(*sync == 1 && *f == 1.0f / 60.0f && writes == 0);
        }
        munmap(base, len); return;
    }
    if (which == 6 || which == 31) {   // 31: DM_FPSLOCK_MARGIN=0
        strcpy(g_mod[0].build_id, "c9a3dd7702075ecd90101f4555389582");
        *(uintptr_t *)(base + 0x1295b3f0) = (uintptr_t)object;
        f = (float *)(object + 0x434); *f = 30;
    } else if (which == 7) {
        strcpy(g_mod[0].build_id, "79e5950ffa85acf63e28c9aec051eac2");
        f = (float *)(base + 0x13c94dc); *f = 1000.0f / 30;
    } else if (which == 8) {   // Octopath Traveler 0: the frame limit and the present interval, and a variable the host does not write; FINAL FANTASY RESONANCE / FF7R dynamic-resolution budget and floor
        strcpy(g_mod[0].build_id, "0123456789abcdef0123456789abcdef");
        cvar("r.Streaming.PoolSize", 0x7c71608); cvar(DM_GAME_UE_FPS_CVAR, 0x7c738d0); cvar("rhi.SyncInterval", 0x7b32690); cvar("r.DynamicRes.FrameTimeBudget", 0x8be8118); cvar("r.DynamicRes.MinScreenPercentage", 0x8be8100);
        *(uintptr_t *)(base + 0x7c738d0 + 0x10) = (uintptr_t)object;
        *(uintptr_t *)(base + 0x7b32690 + 0x10) = (uintptr_t)(object + 16);
        *(uintptr_t *)(base + 0x8be8118 + 0x10) = (uintptr_t)(object + 32);
        *(uintptr_t *)(base + 0x8be8100 + 0x10) = (uintptr_t)(object + 48);
        f = (float *)object; f[0] = f[1] = 30;
        sync = (int32_t *)(object + 16); sync[0] = sync[1] = 2;
        float *budget = (float *)(object + 32); budget[0] = budget[1] = 33.33f;
        float *minpct = (float *)(object + 48); minpct[0] = minpct[1] = 67.0f;
    } else if (which == 14) {
        strcpy(g_mod[0].build_id, "a48c0de3bc353efa0e4d359bde05ef24");
        *(uintptr_t *)(base + 0xda20e38) = (uintptr_t)object;
        double *d = (double *)(object + 8); d[0] = d[1] = 30;
    } else if (which == 15 || which == 16) {
        strcpy(g_mod[0].build_id, "0123456789abcdef0123456789abcdef");
        frostbite(base, object);
        if (which == 15) g_mod[0].file_image_len = 0x40800;
        *(float *)(object + 0x34) = 30; *(int32_t *)(object + 0x38) = 30;
        if (which == 16) *(uint64_t *)(object + 8) = 0;   // the cache word holds something else
    } else if (which == 21) {   // Unreal at 120: the frame limit follows, and the present interval stays one vsync (60 / 120 is no interval)
        strcpy(g_mod[0].build_id, "0123456789abcdef0123456789abcdef");
        cvar(DM_GAME_UE_FPS_CVAR, 0x7c738d0); cvar("rhi.SyncInterval", 0x7b32690);
        *(uintptr_t *)(base + 0x7c738d0 + 0x10) = (uintptr_t)object;
        *(uintptr_t *)(base + 0x7b32690 + 0x10) = (uintptr_t)(object + 16);
        f = (float *)object; f[0] = f[1] = 30;
        sync = (int32_t *)(object + 16); sync[0] = sync[1] = 2;
    } else if (which == 22 || which == 23 || which == 24) {   // DRAGON BALL: Sparking! ZERO: GEngine->FixedFrameRate (+0x9c8), which the Switch frame pace sets to 30, and the present interval;
        // bUseFixedFrameRate (bit 0x40 of +0x9c4) set, except in 24 (an engine stepping by the time that passed, Princess Peach: Showtime!)
        strcpy(g_mod[0].build_id, "0123456789abcdef0123456789abcdef");
        cvar(DM_GAME_UE_FPS_CVAR, 0x7c738d0); cvar("rhi.SyncInterval", 0x7b32690);   // t.MaxFPS registered but never set: 0 stays
        *(uintptr_t *)(base + 0x7b32690 + 0x10) = (uintptr_t)(object + 16);
        sync = (int32_t *)(object + 16); sync[0] = sync[1] = 2;
        g_mod[0].ue_fixed_ptr = 0x9aefa30; g_mod[0].ue_fixed_field = 0x9c8;
        *(uintptr_t *)(base + 0x9aefa30) = (uintptr_t)(object + 0x100) - 0x9c8;   // the engine object, placed so its field at +0x9c8 lands inside object
        f = (float *)(object + 0x100); *f = 30;
        g_mod[0].ue_fixed_flag = 0x9c4 << 8 | 0x40;
        if (which != 24) object[0x100 - 4] = 0x47;   // the flag byte at +0x9c4, bit 0x40 set among others (Pikmin 4: 0x47)
        else object[0x100 - 4] = 0x07;
    } else if (which >= 25 && which <= 29) {   // Unity, at the places the rewriter found through the internal-call table (The Rogue Prince of Persia 1.1.0): vSyncCount in quality
        // level 1 of 0x100-byte levels, set to 2 (0 in 29, where the game paces by targetFrameRate), and targetFrameRate (-1; 60 in 26, 30 in 29); 28: Pokémon Brilliant Diamond's
        // targetFrameRate field (found from code registration, Unity 2019.4), set to 30
        if (which != 28) strcpy(g_mod[0].build_id, "0123456789abcdef0123456789abcdef");
        g_mod[0].unity_target_fps = which == 28 ? 0x4afc868 : 0x8d33de8;
        g_mod[0].unity_qs_ptr = 0x90957d8; g_mod[0].unity_qs_idx = 0x64; g_mod[0].unity_qs_arr = 0x20; g_mod[0].unity_qs_size = 0x100; g_mod[0].unity_qs_vsync = 0x88;
        *(uintptr_t *)(base + 0x90957d8) = (uintptr_t)object;
        *(int32_t *)(object + 0x64) = 1; *(uintptr_t *)(object + 0x20) = (uintptr_t)(object + 0x100);   // two levels from object + 0x100: level 1's count at +0x288
        sync = (int32_t *)(object + 0x100 + 0x100 + 0x88); *sync = which == 29 ? 0 : 2; sync[-0x40] = 3;   // and level 0's, which the host must not touch
        if (which != 28) { int32_t *t = (int32_t *)(base + 0x8d33de8); *t = which == 26 ? 60 : which == 29 ? 30 : -1; }
    } else if (which == 17 || which == 18 || which == 19 || which == 20) {   // Fire Emblem Fortune's Weave: the target the rewriter found, 30 in gameplay (17) or 60 in a menu (18, at DM_FPS_TARGET=30)
        strcpy(g_mod[0].build_id, "0123456789abcdef0123456789abcdef");
        g_mod[0].fps_target_ptr = 0x21e60d8; g_mod[0].fps_target_field = 0x1dc;
        *(uintptr_t *)(base + 0x21e60d8) = (uintptr_t)object;
        *(int32_t *)(object + 0x1dc) = which == 17 ? 30 : 60;
    } else if (which == 30) {   // NieR:Automata 1.0.3: the present interval at [display]+0x9c160 (2 = 30 fps) and the interval mode at display+0x504 (1 = 30 fps), both set by the game to 30
        strcpy(g_mod[0].build_id, "3c10ec35c5ef4c3686b4053afb0e58e7");
        *(uintptr_t *)(base + 0x192be00) = (uintptr_t)(base + 0x2000000);
        *(uint32_t *)(base + 0x2000000 + 0x9c160) = 2; *(uint32_t *)(base + 0x192be00 + 0x504) = 1;
    } else if (uc) {   // 32 to 36: Unity's NVN device, the vSyncCount and the vblank wait it caches (Graveyard Keeper 2); 36: only the count found; 38 to 41: with the fresh-vblank wait verified (GRIME II)
        sync = (int32_t *)(base + 0x6000);
        f = (float *)(base + 0x6010);
        g_mod[0].unity_nvn_count = 0x6000;
        if (uc != 45) g_mod[0].unity_nvn_period = 0x6010;
        if (uc >= 46) g_mod[0].unity_nvn_single_vblank = 1;
        if (uc == 42 || uc == 47) setenv("DM_FPS_TARGET", "30", 1);
        if (uc == 43 || uc == 49) setenv("DM_FPS_TARGET", "0", 1);
        *sync = uc == 44 || uc == 48 ? 0 : uc == 42 || uc == 47 ? 1 : 2;
        *f = *sync / 60.0f;
    } else if (which == 37) {   // RE Engine: MaxFps, a float beside the base rate the engine keeps as its time unit (Apollo Justice: Ace Attorney Trilogy)
        g_mod[0].fps_target_ptr = 0x6000; g_mod[0].fps_target_field = 0x43c; g_mod[0].fps_target_f32 = 1;
        *(uintptr_t *)(base + 0x6000) = (uintptr_t)object;
        f = (float *)(object + 0x438); f[0] = f[1] = 30;
    } else if (which >= 9) {   // the present interval alone (UE 4.18's nvn.SyncInterval); 12: a main the rewriter found no variable in
        strcpy(g_mod[0].build_id, "0123456789abcdef0123456789abcdef");
        if (which != 12) cvar("nvn.SyncInterval", 0x8adca10);
        *(uintptr_t *)(base + 0x8adca10 + 0x10) = which == 13 ? 0 : (uintptr_t)object;
        sync = (int32_t *)object; sync[0] = sync[1] = which == 10 ? 1 : 2;
    }
    int engine = which != 3 && which != 12 && which != 36;   // a limiter the host writes: any but a main the rewriter found no Unity field in (3), one it found no Unreal variable in (12) and one with only half of Unity's NVN pair (36)
    if (which & 1) assert(dm_fps_lock_engine() == engine);   // the graphics layer's present cap may ask before the first present (the acquire)
    dm_fps_lock_tick();
    assert(dm_fps_lock_engine() == engine);
    if (which == 37) {
        assert(f[0] == 30 && f[1] == M60 && writes == 1);   // MaxFps changes (with NX 18's 60 fps margin, as the Monster Hunter Rise row), BaseFps remains the engine's time unit
        dm_fps_lock_tick(); assert(writes == 1);
        f[1] = 30; dm_fps_lock_tick(); assert(f[0] == 30 && f[1] == M60 && writes == 2);
        munmap(base, len); return;
    }
    if (uc) {
        int32_t want = uc == 41 || uc == 46 ? 1 : uc == 44 || uc == 48 ? 0 : 2;
        float period = uc == 46 ? 0.0f : want / 60.0f;
        int expected_writes = uc == 41 || uc == 42 || uc == 46 || uc == 47 ? 2 : 0;
        assert(*sync == want && *f == period && writes == expected_writes);
        dm_fps_lock_tick();
        assert(writes == expected_writes);
        if (uc == 41 || uc == 46) {
            *sync = 2; *f = 2 / 60.0f;
            dm_fps_lock_tick();
            assert(*sync == want && *f == period && writes == 4);
        }
        munmap(base, len); return;
    }
    if (which == 19) {   // 120: the target follows the hold, so the game's step stays what the screen shows; the game setting its own 30 again changes nothing
        int32_t *t = (int32_t *)(object + 0x1dc);
        assert(*t == 120);
        test_high = 60; dm_fps_lock_tick(); assert(*t == 60);
        test_high = 120; dm_fps_lock_tick(); assert(*t == 120);
        *t = 30; dm_fps_lock_tick(); assert(*t == 120);
        test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(*t == 120);   // at 120 the hold follows the frame step's hold (high_cap_tick's 60), not this one
        munmap(base, len); return;
    }
    if (which == 20) { assert(*(int32_t *)(object + 0x1dc) == 60); munmap(base, len); return; }   // a game not checked at 120 runs at 60
    if (which == 22) {   // 60: the fixed rate and the interval; the frame pace setting 30 again (a mode change) is raised again
        assert(*f == 60 && sync[0] == 1 && sync[1] == 1 && writes == 3);
        *f = 30; dm_fps_lock_tick(); assert(*f == 60 && writes == 4);
        munmap(base, len); return;
    }
    if (which == 24) { assert(*f == 30 && sync[0] == 1 && sync[1] == 1 && writes == 2); munmap(base, len); return; }   // flag off: the rate is left, the interval written
    if (which == 23) {   // 120: the fixed rate follows the hold, the interval stays one vsync
        assert(*f == 120 && sync[0] == 1 && sync[1] == 1);
        test_high = 60; dm_fps_lock_tick(); assert(*f == 60);
        test_high = 120; dm_fps_lock_tick(); assert(*f == 120);
        munmap(base, len); return;
    }
    if (which >= 25 && which <= 29) {
        int32_t *t = (int32_t *)(base + 0x8d33de8);
        assert(sync[-0x40] == 3);
        if (which == 25) {   // 60: one vsync; targetFrameRate unset (-1) stays; the game setting 2 again (a scene change) is undone
            assert(*sync == 1 && *t == -1 && writes == 1);
            dm_fps_lock_tick(); assert(writes == 1);
            *sync = 2; dm_fps_lock_tick(); assert(*sync == 1 && writes == 2);
            test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(*sync == 2 && *t == -1 && writes == 3);   // two vsyncs a frame at the hold; targetFrameRate unset stays
            test_hold = NULL; dm_fps_lock_tick(); assert(*sync == 1 && writes == 4);
        } else if (which == 26) {   // 120: still one vsync; the target follows the hold
            assert(*sync == 1 && *t == 120);
            test_high = 60; dm_fps_lock_tick(); assert(*sync == 1 && *t == 60);
        } else if (which == 27) assert(*sync == 2 && *t == -1 && writes == 0);   // no target: left as the game sets them, though the engine limit is there
        else if (which == 28) assert(*sync == 1 && *unity == 60 && writes == 2);   // the count and the target, each written once
        else assert(*sync == 0 && *t == 60 && writes == 1);   // 29: a count of 0 is the game's choice to pace by targetFrameRate, which is raised
        munmap(base, len); return;
    }
    if (which == 30) {   // 60, then the hold's 30 (the game's own interval and mode), then 60 again
        uint32_t *itv = (uint32_t *)(base + 0x2000000 + 0x9c160), *mode = (uint32_t *)(base + 0x192be00 + 0x504);
        assert(*itv == 1 && *mode == 0);
        test_hold = "thermal state serious"; dm_fps_lock_tick(); assert(*itv == 2 && *mode == 1);
        test_hold = NULL; dm_fps_lock_tick(); assert(*itv == 1 && *mode == 0);
        munmap(base, len); return;
    }
    if (which == 21) {
        assert(f[0] == 120 && f[1] == 120 && sync[0] == 1 && sync[1] == 1);   // no margin at 120
        test_high = 60; dm_fps_lock_tick(); assert(f[0] == M60 && f[1] == M60 && sync[0] == 1 && sync[1] == 1);
        munmap(base, len); return;
    }
    if (which == 0) {
        assert(*unity == 60 && writes == 1);
        dm_fps_lock_tick(); assert(writes == 1);
        *unity = 30; dm_fps_lock_tick(); assert(*unity == 60 && writes == 2);
        test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(*unity == 30 && writes == 3);   // the hold: 30, and back to 60 when it ends
        test_hold = NULL; dm_fps_lock_tick(); assert(*unity == 60 && writes == 4);
    } else if (which == 1) { assert(*unity == 30 && writes == 1); test_hold = "thermal state serious"; dm_fps_lock_tick(); assert(*unity == 30 && writes == 1); }   // a 30 target: nothing to hold
    else if (which >= 2 && which <= 5) {
        assert(writes == 0);
        assert(*unity == (which == 4 ? -1 : which == 5 ? 0 : 30));
    } else if (which == 6) {   // the 60 fps margin (61.86), none at 30
        assert(*f == M60 && fabsf(*f - 61.86f) < 0.01f && writes == 1);
        dm_fps_lock_tick(); assert(writes == 1);
        test_hold = "thermal state serious"; dm_fps_lock_tick(); assert(*f == 30 && writes == 2);   // RE Engine steps by the time that passed: 30 is the limit alone
        test_hold = NULL; dm_fps_lock_tick(); assert(*f == M60 && writes == 3);
    } else if (which == 31) {   // DM_FPSLOCK_MARGIN=0: exactly 60, as before
        assert(*f == 60 && writes == 1);
    } else if (which == 7) {   // Luigi's Mansion 3: the game's own 33.333 ms at the hold, as at a 30 target (no margin), and the 60 fps time with its margin after it
        assert(fabsf(*f - (1000.0f / 60 - 0.5f)) < 0.001f && writes == 1);
        test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(fabsf(*f - 1000.0f / 30) < 0.001f && writes == 2);
        dm_fps_lock_tick(); assert(writes == 2);
        test_hold = NULL; dm_fps_lock_tick(); assert(fabsf(*f - (1000.0f / 60 - 0.5f)) < 0.001f && writes == 3);
    } else if (which == 8) {   // Unreal: the frame limit, the present interval, the dynamic resolution's budget (ms_want), and its 60-fps floor (clamped down to 50%)
        float *budget = (float *)(object + 32), *minpct = (float *)(object + 48);
        assert(f[0] == M60 && f[1] == M60 && sync[0] == 1 && sync[1] == 1 && fabsf(budget[0] - (1000.0f / 60 - 0.5f)) < 0.001f && budget[1] == budget[0] && minpct[0] == 50.0f && minpct[1] == 50.0f && writes == 8);
        minpct[0] = minpct[1] = 40.0f; dm_fps_lock_tick(); assert(minpct[0] == 40.0f && minpct[1] == 40.0f && writes == 8);   // lower floor untouched
        minpct[0] = minpct[1] = 67.0f;
        test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(f[0] == 30 && f[1] == 30 && sync[0] == 2 && sync[1] == 2 && fabsf(budget[0] - 1000.0f / 30) < 0.001f && minpct[0] == 67.0f && minpct[1] == 67.0f && writes == 14);
        test_hold = NULL; dm_fps_lock_tick(); assert(f[0] == M60 && f[1] == M60 && sync[0] == 1 && sync[1] == 1 && fabsf(budget[1] - (1000.0f / 60 - 0.5f)) < 0.001f && minpct[0] == 50.0f && minpct[1] == 50.0f && writes == 22);
        // Holding back down to 30 fps restores the saved original MIN_PCT_F32 floor (67%) rather than leaving it clamped at 50%.
        test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(f[0] == 30 && f[1] == 30 && sync[0] == 2 && sync[1] == 2 && fabsf(budget[0] - 1000.0f / 30) < 0.001f && minpct[0] == 67.0f && minpct[1] == 67.0f && writes == 30);
        test_hold = NULL; dm_fps_lock_tick(); assert(minpct[0] == 50.0f && minpct[1] == 50.0f && writes == 38);
    }
    else if (which == 9) {
        assert(sync[0] == 1 && sync[1] == 1 && writes == 2);
        dm_fps_lock_tick(); assert(writes == 2);
        sync[0] = sync[1] = 2; dm_fps_lock_tick();
        assert(sync[0] == 1 && sync[1] == 1 && writes == 4);
    } else if (which == 10) assert(sync[0] == 2 && sync[1] == 2 && writes == 2);
    else if (which == 14) {   // EA SPORTS FC 27's regulator: target and reported rate
        double *d = (double *)(object + 8); assert(d[0] == 60 && d[1] == 60 && writes == 2);
        test_hold = "thermal state serious"; dm_fps_lock_tick(); assert(d[0] == 30 && d[1] == 30 && writes == 4);
        test_hold = NULL; dm_fps_lock_tick(); assert(d[0] == 60 && d[1] == 60 && writes == 6);
    }
    else if (which == 15) {
        assert(*(float *)(object + 0x34) == 60 && *(int32_t *)(object + 0x38) == 60 && writes == 2);
        dm_fps_lock_tick(); assert(writes == 2);
        *(int32_t *)(object + 0x38) = 30; dm_fps_lock_tick(); assert(*(int32_t *)(object + 0x38) == 60 && writes == 3);
        test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(*(float *)(object + 0x34) == 30 && *(int32_t *)(object + 0x38) == 30 && writes == 5);   // Frostbite's simulation rate at the hold
        test_hold = NULL; dm_fps_lock_tick(); assert(*(float *)(object + 0x34) == 60 && *(int32_t *)(object + 0x38) == 60 && writes == 7);
    } else if (which == 17) {
        int32_t *t = (int32_t *)(object + 0x1dc);
        assert(*t == 60 && writes == 1);
        dm_fps_lock_tick(); assert(writes == 1);
        *t = 30; dm_fps_lock_tick(); assert(*t == 60 && writes == 2);   // the game sets 30 again where gameplay starts
        // Heat or Low Power Mode: the target the game steps by (60.0 / target a frame) goes to 30, the game's own value, and back to 60 once the hold ends
        test_hold = "Low Power Mode"; dm_fps_lock_tick(); assert(*t == 30 && writes == 3);
        dm_fps_lock_tick(); assert(*t == 30 && writes == 3);
        test_hold = NULL; dm_fps_lock_tick(); assert(*t == 60 && writes == 4);
    } else if (which == 18) {   // a 30 target: the hold changes nothing
        assert(*(int32_t *)(object + 0x1dc) == 30 && writes == 1);
        test_hold = "thermal state serious"; dm_fps_lock_tick(); assert(*(int32_t *)(object + 0x1dc) == 30 && writes == 1);
    }
    else if (which == 16) assert(*(float *)(object + 0x34) == 30 && *(int32_t *)(object + 0x38) == 30 && writes == 0);
    else if (which == 13) {
        assert(sync[0] == 2 && sync[1] == 2 && writes == 0);
        *(uintptr_t *)(base + 0x8adca10 + 0x10) = (uintptr_t)object;
        dm_fps_lock_tick();
        assert(sync[0] == 1 && sync[1] == 1 && writes == 2);
    }
    else assert(sync[0] == 2 && sync[1] == 2 && writes == 0);
    munmap(base, len);
}

// The search for Frostbite's class name stays inside a front-patch module's file image: its .bss is not read (here it cannot be)
static void check_frostbite_bss(void) {
    size_t len = 0x100000; uint8_t *base = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0); assert(base != MAP_FAILED);
    assert(!mprotect(base + 0x8000, len - 0x8000, PROT_NONE));
    g_nmod = 1; strcpy(g_mod[0].name, "main"); g_mod[0].base = base; g_mod[0].size = len;
    g_mod[0].text_end = 0x1000; g_mod[0].ro_off = 0x4000; g_mod[0].file_image_len = 0x8000;
    fb_find(); assert(!fb.n);
    munmap(base, len);
}

int main(void) {
    pid_t bss = fork(); assert(bss >= 0);
    if (!bss) { check_frostbite_bss(); _exit(0); }
    int bss_status; assert(waitpid(bss, &bss_status, 0) == bss); assert(WIFEXITED(bss_status) && WEXITSTATUS(bss_status) == 0);
    // Each process starts the production one-time initialization with a fresh build and target.
    for (int i = 0; i < 69; i++) {
        pid_t p = fork(); assert(p >= 0);
        if (!p) { check(i); _exit(0); }
        int status; assert(waitpid(p, &status, 0) == p); assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    puts("Frame limits: integer/float FPS, milliseconds, vsync copies, build gates, found fields, overrides and the heat / Low Power Mode hold passed");
}
