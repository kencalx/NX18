// Ultrawide's camera in the loader (../loader.c dm_camera_aspect_screen, dm_fps_state_apply, dm_game_aspect): the fixups table's CAMERA_ASPECT, the build gate, the ratio the host
// asks for at state +0x64 only under Ultrawide on a wider screen, and the ratio read back only from the camera stub's acknowledgement at +0x68; and Ocarina of Time's present
// without the GPU wait (DM_OOT_PRESENT_NOWAIT at state +0x2a0, a game switch: its fixups table's ENV row). Synthetic pages, no game files.
// Adapted from ComicBit/nxnative eb9a42ba4 (MIT)
#include "../loader.c"
#include <assert.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/wait.h>
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; }   // loader.c: a screen taller than 16:9; no renderer here
int front_env_copy(const char *name, char *out, size_t cap) { const char *e = getenv(name); if (cap) snprintf(out, cap, "%s", e ? e : ""); return e != NULL; }   // loader.c state_env_apply: front.h's copy under the in-game menu's lock; getenv here, as hle_fctl.c's weak one

struct dm_flags g_flag;
uint64_t now_ns(void) { return 0; }
void gate_register(uint64_t a, const char *k, int n, uint64_t o) { (void)a; (void)k; (void)n; (void)o; }
void hlecount_seal(void) {}
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }
uint64_t resolve_import(module_t *m, const char *name) { (void)m; (void)name; return 0; }
int hle_implements(const char *name) { (void)name; return 0; }
int svc_nro_deactivate(module_t *m) { m->loaded = 0; return 1; }

static _Alignas(0x4000) uint8_t image[0xc000];
static module_t module;
static const char *build = "cd57b23fa4bbad65803d9788c01821ee";
static const float SCREEN = 2868.0f / 1320;   // an iPhone 18 Pro Max in landscape

static void reset(void) {
    atomic_store(&g_cam_state, NULL); g_cam_screen = 0; dm_fps_state = NULL; g_env_mod = NULL;
    memset(image, 0, sizeof image);
    module = (module_t){.base = image, .size = sizeof image, .fps_state_off = 0x8000, .key_page_off = 0x4000, .key_page_size = 0x4000, .camera_aspect = 1};
    strcpy(module.name, "main"); strcpy(module.build_id, build);
    setenv("DM_FPS_TARGET", "0", 1); unsetenv("DM_RENDER_SCALE"); unsetenv("DM_DYNAMIC_RESOLUTION"); unsetenv("DM_SCREEN_ASPECT"); unsetenv("DM_MOD_ULTRAWIDE"); unsetenv("DM_OOT_PRESENT_NOWAIT");
}
static float at(unsigned off) { float f; memcpy(&f, image + 0x8000 + off, sizeof f); return f; }
static void acknowledge(void) {   // what the camera stub does after the projection's store
    uint32_t bits = atomic_load((_Atomic uint32_t *)(void *)(image + 0x8064));
    atomic_store_explicit((_Atomic uint32_t *)(void *)(image + 0x8068), bits, memory_order_release);
}
static void start(int ultrawide, float screen) {
    reset(); install_fps_state(&module);
    if (screen) dm_camera_aspect_screen(screen);   // the front end, after the loading began
    if (ultrawide) setenv("DM_MOD_ULTRAWIDE", "1", 1);
    dm_fps_state_apply();
}

static void asks_only_under_ultrawide(void) {
    start(1, SCREEN);
    assert(dm_has_camera_aspect() && at(0x64) == SCREEN && dm_game_aspect() == 0);   // asked for, not drawn yet: no squeeze
    acknowledge(); assert(dm_game_aspect() == SCREEN);
    start(1, 1.43f);
    assert(at(0x64) == 1.43f && dm_game_aspect() == 0);     // taller screen (iPhone Duo 1.43:1, Vert+): asked for, no horizontal HUD squeeze
    start(0, SCREEN); assert(at(0x64) == 0);                // Ultrawide off: the game's own
    start(1, 0); assert(at(0x64) == 0);                     // no screen ratio (the Mac, or the front end left Ultrawide off)
    start(1, 16.0f / 9); assert(at(0x64) == 0);             // a 16:9 screen
    start(1, NAN); assert(at(0x64) == 0);
    reset(); install_fps_state(&module); dm_camera_aspect_screen(SCREEN); setenv("DM_MOD_ULTRAWIDE", "1", 1); setenv("DM_SCREEN_ASPECT", "1.43", 1);
    dm_fps_state_apply(); assert(at(0x64) == 0);            // a taller Picture shape wins (the front end sets 0 under Ultrawide)
    setenv("DM_SCREEN_ASPECT", "0", 1); dm_fps_state_apply(); assert(at(0x64) == SCREEN);
    // an acknowledgement of 0 (the game's own again) or of 16:9 reads as none
    start(1, SCREEN); acknowledge(); assert(dm_game_aspect() == SCREEN);
    unsetenv("DM_MOD_ULTRAWIDE"); dm_fps_state_apply(); assert(at(0x64) == 0); acknowledge(); assert(dm_game_aspect() == 0);
}
static void other_builds(void) {
    for (int mode = 0; mode < 2; mode++) {
        reset();
        if (mode == 0) module.camera_aspect = 0;
        if (mode == 1) strcpy(module.name, "sdk");
        install_fps_state(&module); dm_camera_aspect_screen(SCREEN); setenv("DM_MOD_ULTRAWIDE", "1", 1); dm_fps_state_apply();
        assert(!dm_has_camera_aspect() && at(0x64) == 0 && dm_game_aspect() == 0);
        float f = SCREEN; memcpy(image + 0x8068, &f, 4); assert(dm_game_aspect() == 0);   // not read either
    }
    // Any main build with CAMERA_ASPECT on a switch page (SWITCH_STATE_OFF, e.g. Unreal Engine) works without a frame step.
    reset();
    module.fps_state_off = 0; module.switch_state_off = 0x8000;
    strcpy(module.build_id, "00000000000000000000000000000000");
    install_switch_page(&module); dm_camera_aspect_screen(SCREEN); setenv("DM_MOD_ULTRAWIDE", "1", 1); dm_fps_state_apply();
    assert(dm_has_camera_aspect() && at(0x64) == SCREEN);
    acknowledge(); assert(dm_game_aspect() == SCREEN);
}
static void fixups_and_bounds(void) {
    reset();
    char dir[] = "/tmp/dm-aspect-XXXXXX"; assert(mkdtemp(dir));
    char path[128]; snprintf(path, sizeof path, "%s/main.fixups.tsv", dir);
    FILE *f = fopen(path, "w"); assert(f);
    fprintf(f, "# PATCH_OFF\t0xc000\n# KEY_PAGE_OFF\t0x4000\n# KEY_PAGE_SIZE\t0x4000\n# KEY_K18_IDX\t0\n# KEY_KTLS_IDX\t1\n# KEY_KTLR_IDX\t2\n# KEY_KGATE_IDX\t3\n"
               "# FPS_STATE_OFF\t0x8000\n# CAMERA_ASPECT\t1\n# BUILD_ID\t%s\n", build);
    fclose(f); module.camera_aspect = 0; module.fps_state_off = 0; module.build_id[0] = 0;
    read_layout(&module, dir);
    assert(module.camera_aspect == 1 && module.fps_state_off == 0x8000 && !strcmp(module.build_id, build));
    unlink(path); rmdir(dir);
    module.size = 0x8100; install_fps_state(&module);   // the exact extent the state page needs
    pid_t child = fork(); assert(child >= 0);
    if (!child) { struct rlimit lim = {0, 0}; setrlimit(RLIMIT_CORE, &lim); int fd = open("/dev/null", O_WRONLY); dup2(fd, 2); module.size--; install_fps_state(&module); _exit(0); }
    int status; assert(waitpid(child, &status, 0) == child);
    assert(!(WIFEXITED(status) && WEXITSTATUS(status) == 0));   // a state page too small for it stops the load
}
// Ocarina of Time's present without the GPU wait (DM_OOT_PRESENT_NOWAIT at state +0x2a0): the v131072 main's ENV:DM_OOT_PRESENT_NOWAIT:0:1:1 row, the loader's game switch
// (state_env_apply): 0 at install, 1 only for "1" at the start, a bad value keeps 0; a main without the row gets nothing written there
static uint32_t nowait_at(void) { uint32_t v; memcpy(&v, image + 0x8000 + 0x2a0, sizeof v); return v; }
static void present_nowait(void) {
    char dir[] = "/tmp/dm-nowait-XXXXXX"; assert(mkdtemp(dir));
    char path[128]; snprintf(path, sizeof path, "%s/main.fixups.tsv", dir);
    FILE *f = fopen(path, "w"); assert(f);
    fprintf(f, "# PATCH_OFF\t0xc000\n# KEY_PAGE_OFF\t0x4000\n# KEY_PAGE_SIZE\t0x4000\n# KEY_K18_IDX\t0\n# KEY_KTLS_IDX\t1\n# KEY_KTLR_IDX\t2\n# KEY_KGATE_IDX\t3\n"
               "# FPS_STATE_OFF\t0x8000\n# ENV:DM_OOT_PRESENT_NOWAIT:0:1:1\t0x2a0\n# BUILD_ID\te0f3ccfaf50065ae4ea01eb5aeb13b1a\n");
    fclose(f);
    static const char *vals[] = {NULL, "0", "1", "2", "on", ""};
    for (int row = 0; row < 2; row++) for (unsigned k = 0; k < sizeof vals / sizeof *vals; k++) {
        reset(); module.camera_aspect = 0;
        if (row) { read_layout(&module, dir); assert(module.n_state_env == 1 && module.state_env[0].off == 0x2a0); }
        memset(image + 0x8000 + 0x2a0, 0xee, 4);   // a word the switch would overwrite: stays as it is where the main does not declare it
        install_fps_state(&module); assert(nowait_at() == (row ? 0 : 0xeeeeeeeeu));   // the default at install
        if (vals[k]) setenv("DM_OOT_PRESENT_NOWAIT", vals[k], 1);
        dm_fps_state_apply();
        assert(nowait_at() == (row ? (uint32_t)(vals[k] && !strcmp(vals[k], "1")) : 0xeeeeeeeeu));
    }
    unlink(path); rmdir(dir); reset();
}
static void *acks(void *unused) { (void)unused; for (int i = 0; i < 20000; i++) acknowledge(); return NULL; }
static void concurrency(void) {
    start(1, SCREEN);
    pthread_t t; assert(!pthread_create(&t, NULL, acks, NULL));
    for (int i = 0; i < 20000; i++) { float r = dm_game_aspect(); assert(r == 0 || r == SCREEN); }
    assert(!pthread_join(t, NULL)); assert(dm_game_aspect() == SCREEN);
}
// The game switches while the game runs (loader.c state_env_apply, dm_state_env_tick; patch_nso.py ctx.env: Tears of the Kingdom 1.4.3's DM_TOTK_SHADOW_BLUR at +0x300, 0 or 1..16,
// and DM_TOTK_POSTFX at +0x304, 0 or 1..15): the ENV rows, each switch's value written at start and again about once a second from the present (dm_state_env_tick), its default
// when unset or empty, a bad value keeping the word as it is in game (the default at the start), a module without switches gets none, and a bad row or offset stops the load
static uint32_t word(unsigned off) { return atomic_load((_Atomic uint32_t *)(void *)(image + 0x8000 + off)); }
static const char *fixups_dir(const char *lines) {   // a fixups table in a new temporary folder (removed by drop)
    static char dir[32]; strcpy(dir, "/tmp/dm-stenv-XXXXXX"); assert(mkdtemp(dir));
    char path[128]; snprintf(path, sizeof path, "%s/main.fixups.tsv", dir);
    FILE *f = fopen(path, "w"); assert(f);
    fprintf(f, "# PATCH_OFF\t0xc000\n# KEY_PAGE_OFF\t0x4000\n# KEY_PAGE_SIZE\t0x4000\n# KEY_K18_IDX\t0\n# KEY_KTLS_IDX\t1\n# KEY_KTLR_IDX\t2\n# KEY_KGATE_IDX\t3\n# FPS_STATE_OFF\t0x8000\n%s", lines); fclose(f);
    return dir;
}
static void drop(const char *dir) { char path[128]; snprintf(path, sizeof path, "%s/main.fixups.tsv", dir); unlink(path); rmdir(dir); }
static int dies(int install, const char *lines) {   // read_layout (or install_fps_state) stops the load
    const char *dir = lines ? fixups_dir(lines) : NULL;
    fflush(stdout); pid_t child = fork(); assert(child >= 0);
    if (!child) {
        struct rlimit lim = {0, 0}; setrlimit(RLIMIT_CORE, &lim); int fd = open("/dev/null", O_WRONLY); dup2(fd, 2);
        if (dir) read_layout(&module, dir);
        if (install) install_fps_state(&module);
        _exit(0);
    }
    int status; assert(waitpid(child, &status, 0) == child);
    if (dir) drop(dir);
    return !(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}
static void state_env(void) {
    reset();
    const char *dir = fixups_dir("# ENV:DM_TOTK_POSTFX:0:1:15\t0x304\n# ENV:DM_TOTK_SHADOW_BLUR:0:1:16\t0x300\n");
    module.fps_state_off = 0; read_layout(&module, dir); drop(dir);
    assert(module.n_state_env == 2 && !strcmp(module.state_env[0].name, "DM_TOTK_POSTFX") && module.state_env[0].off == 0x304 && module.state_env[0].hi == 15);
    assert(!strcmp(module.state_env[1].name, "DM_TOTK_SHADOW_BLUR") && module.state_env[1].off == 0x300 && module.state_env[1].lo == 1 && module.state_env[1].hi == 16);
    unsetenv("DM_TOTK_POSTFX"); setenv("DM_TOTK_SHADOW_BLUR", "1", 1);
    install_fps_state(&module); dm_fps_state_apply();
    assert(word(0x300) == 1 && word(0x304) == 0);                              // at start; unset: its default (the game's own)
    setenv("DM_TOTK_POSTFX", "3", 1); setenv("DM_TOTK_SHADOW_BLUR", "", 1);     // a preset change in game (the menu clears a switch with "")
    dm_state_env_tick(59); assert(word(0x300) == 1 && word(0x304) == 0);       // not before the next second
    dm_state_env_tick(60); assert(word(0x300) == 0 && word(0x304) == 3);
    setenv("DM_TOTK_POSTFX", "2x", 1); setenv("DM_TOTK_SHADOW_BLUR", "17", 1);
    dm_state_env_tick(120); assert(word(0x300) == 0 && word(0x304) == 3);      // not a number, past hi: in game the word stays as it is
    setenv("DM_TOTK_POSTFX", "2", 1); setenv("DM_TOTK_SHADOW_BLUR", "16", 1);
    dm_state_env_tick(180); assert(word(0x300) == 16 && word(0x304) == 2);
    unsetenv("DM_TOTK_POSTFX"); unsetenv("DM_TOTK_SHADOW_BLUR");
    dm_state_env_tick(240); assert(word(0x300) == 0 && word(0x304) == 0);
    setenv("DM_TOTK_POSTFX", "x", 1); dm_fps_state_apply(); assert(word(0x304) == 0);   // at the start a bad value takes the default
    unsetenv("DM_TOTK_POSTFX");
    // a module without switches gets none written
    reset(); install_fps_state(&module); setenv("DM_TOTK_POSTFX", "3", 1); dm_fps_state_apply(); dm_state_env_tick(60); assert(word(0x304) == 0);
    unsetenv("DM_TOTK_POSTFX");
    // offsets in the build's own fields (+0x100..+0x3ffc), 4-aligned; at most 16 switches; a switch past the module's end
    reset(); assert(dies(0, "# ENV:DM_X:0:1:1\t0x302\n") && dies(0, "# ENV:DM_X:0:1:1\t0xfc\n") && dies(0, "# ENV:DM_X:0:1:1\t0x4000\n") && dies(0, "# ENV:DM_X:0:1\t0x300\n"));
    reset(); assert(!dies(0, "# ENV:DM_X:0:1:1\t0x3ffc\n"));
    char rows[1024]; size_t o = 0; for (int k = 0; k < 17; k++) o += (size_t)snprintf(rows + o, sizeof rows - o, "# ENV:DM_S%d:0:1:1\t%#x\n", k, 0x100 + 4 * k);
    reset(); assert(dies(0, rows));
    reset(); module.n_state_env = 1; strcpy(module.state_env[0].name, "DM_X"); module.state_env[0].off = 0x3ffc;
    assert(!dies(1, NULL)); module.size = 0xbffc; assert(dies(1, NULL));   // the page's last word is the module's last word; one short of it stops the load
    reset();
}
int main(void) {
    for (int k = 0; k < 2; k++) {
        asks_only_under_ultrawide(); other_builds(); fixups_and_bounds(); concurrency();
        build = "277178b7dba1b6d4949a84778d4abc58";
    }
    present_nowait();
    puts("Ultrawide's camera (Breath of the Wild 1.9.0, Tears of the Kingdom 1.4.3): fixups key, build gate, Ultrawide and screen conditions, acknowledgement, bounds: OK");
    puts("Ocarina of Time's present without the GPU wait: its ENV row, the default at install, values at the start, a main without the row: OK");
    state_env();
    puts("Game switches while the game runs (ENV rows: Tears of the Kingdom 1.4.3's preset trims): rows, at start, about once a second, defaults, bad values, bounds: OK");
    return 0;
}
