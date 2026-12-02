// A game's own switches in the loader (../loader.c read_layout ENV:<name> rows, install_fps_state, state_env_apply; patch_nso.py ctx.env): each row's default is in the state
// page once it is installed, the environment's value when the game starts (0 or lo..hi), the default for an unset or empty variable (a preset clears it to "") and for a value
// out of range, and a bad row stops the load. Breath of the Wild 1.9.0's rows (its patches.py); synthetic pages, no game files
#include "../loader.c"
#include <assert.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/wait.h>
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; }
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
static const char *ROWS = "# ENV:DM_BOTW_CUBE_RATE:0:1:1\t0x30c\n# ENV:DM_BOTW_SHADOW:0:480:896\t0x314\n# ENV:DM_BOTW_TEX_LODBIAS:0:1:1\t0x318\n"
                          "# ENV:DM_BOTW_YIELD_EVERY:32:1:4096\t0x300\n# ENV:DM_BOTW_ZPREPASS:1:1:1\t0x310\n";   // as patch_nso.py writes them
static const char *NAMES[] = {"DM_BOTW_CUBE_RATE", "DM_BOTW_SHADOW", "DM_BOTW_TEX_LODBIAS", "DM_BOTW_YIELD_EVERY", "DM_BOTW_ZPREPASS"};

static const char *PAGE_ROW = "# FPS_STATE_OFF\t0x8000\n";   // the page the rows are for: the frame step's state page, or a switch page (SWITCH_STATE_OFF)
static int layout(const char *rows) {   // read_layout of a fixups table with these rows; 0 when it stopped the load (a child process)
    char dir[] = "/tmp/dm-stateenv-XXXXXX"; assert(mkdtemp(dir));
    char path[128]; snprintf(path, sizeof path, "%s/main.fixups.tsv", dir);
    FILE *f = fopen(path, "w"); assert(f);
    fprintf(f, "# PATCH_OFF\t0xc000\n# KEY_PAGE_OFF\t0x4000\n# KEY_PAGE_SIZE\t0x4000\n# KEY_K18_IDX\t0\n# KEY_KTLS_IDX\t1\n# KEY_KTLR_IDX\t2\n# KEY_KGATE_IDX\t3\n"
               "%s%s# BUILD_ID\tcd57b23fa4bbad65803d9788c01821ee\n", PAGE_ROW, rows);
    fclose(f);
    pid_t child = fork(); assert(child >= 0);   // die() aborts: the child's normal exit says the rows were taken
    if (!child) { struct rlimit lim = {0, 0}; setrlimit(RLIMIT_CORE, &lim); int fd = open("/dev/null", O_WRONLY); if (fd >= 0) dup2(fd, 2); module_t m = {0}; strcpy(m.name, "main"); read_layout(&m, dir); _exit(0); }
    int status; assert(waitpid(child, &status, 0) == child);
    int ok = WIFEXITED(status) && WEXITSTATUS(status) == 0;
    memset(&module, 0, sizeof module); strcpy(module.name, "main");
    if (ok) read_layout(&module, dir);
    unlink(path); rmdir(dir);
    return ok;
}
static uint32_t at(unsigned off) { uint32_t v; memcpy(&v, image + 0x8000 + off, sizeof v); return v; }
static void install(void) {
    memset(image, 0, sizeof image); dm_fps_state = NULL; g_env_mod = NULL; g_env_page = NULL;
    module.base = image; module.size = sizeof image; strcpy(module.name, "main");
    for (unsigned k = 0; k < sizeof NAMES / sizeof *NAMES; k++) unsetenv(NAMES[k]);
    setenv("DM_FPS_TARGET", "60", 1); unsetenv("DM_RENDER_SCALE"); unsetenv("DM_DYNAMIC_RESOLUTION"); unsetenv("DM_SCREEN_ASPECT"); unsetenv("DM_MOD_ULTRAWIDE");
    install_fps_state(&module);
}

static void rows_read(void) {
    assert(layout(ROWS) && module.n_state_env == 5 && module.fps_state_off == 0x8000);
    assert(!strcmp(module.state_env[3].name, "DM_BOTW_YIELD_EVERY") && module.state_env[3].off == 0x300 && module.state_env[3].def == 32 && module.state_env[3].lo == 1 && module.state_env[3].hi == 4096);
    assert(!strcmp(module.state_env[1].name, "DM_BOTW_SHADOW") && module.state_env[1].off == 0x314 && module.state_env[1].lo == 480 && module.state_env[1].hi == 896);
    // bad rows stop the load: an offset in the host's part of the page, unaligned, past the page, a missing column
    assert(!layout("# ENV:DM_X:0:0:1\t0x40\n")); assert(!layout("# ENV:DM_X:0:0:1\t0x302\n")); assert(!layout("# ENV:DM_X:0:0:1\t0x4000\n"));
    assert(!layout("# ENV:DM_X:0:1\t0x300\n")); assert(!layout("# ENV:DM_X:0:1:1x\t0x300\n")); assert(!layout("# ENV:DM_X\t0x300\n"));
    assert(!layout("# ENV:DM_A_NAME_LONGER_THAN_THE_FIELD_HOLDS_IT:0:1:1\t0x300\n"));
    assert(layout(""));   // no rows: none
    assert(module.n_state_env == 0);
}
static void defaults_at_install(void) {
    assert(layout(ROWS)); install();
    assert(at(0x300) == 32 && at(0x30c) == 0 && at(0x310) == 1 && at(0x314) == 0 && at(0x318) == 0);   // before the game starts: never a zero it was not given
    dm_fps_state_apply();
    assert(at(0x300) == 32 && at(0x310) == 1);
}
static void from_the_environment(void) {
    assert(layout(ROWS));
    install(); setenv("DM_BOTW_YIELD_EVERY", "1", 1); setenv("DM_BOTW_SHADOW", "720", 1); setenv("DM_BOTW_TEX_LODBIAS", "1", 1); setenv("DM_BOTW_ZPREPASS", "0", 1); setenv("DM_BOTW_CUBE_RATE", "1", 1);
    dm_fps_state_apply();
    assert(at(0x300) == 1 && at(0x314) == 720 && at(0x318) == 1 && at(0x310) == 0 && at(0x30c) == 1);
    setenv("DM_BOTW_YIELD_EVERY", "0", 1); dm_fps_state_apply(); assert(at(0x300) == 0);    // 0 is always taken (the shipped behaviour)
    setenv("DM_BOTW_SHADOW", "", 1); dm_fps_state_apply(); assert(at(0x314) == 0);          // empty, as a preset clears it: the default
    setenv("DM_BOTW_SHADOW", "400", 1); dm_fps_state_apply(); assert(at(0x314) == 0);       // below lo: the default
    setenv("DM_BOTW_SHADOW", "897", 1); dm_fps_state_apply(); assert(at(0x314) == 0);       // above hi
    setenv("DM_BOTW_ZPREPASS", "off", 1); dm_fps_state_apply(); assert(at(0x310) == 1);     // not a number
    setenv("DM_BOTW_ZPREPASS", "2", 1); dm_fps_state_apply(); assert(at(0x310) == 1);
    setenv("DM_BOTW_YIELD_EVERY", "64x", 1); dm_fps_state_apply(); assert(at(0x300) == 32);
    unsetenv("DM_BOTW_YIELD_EVERY"); dm_fps_state_apply(); assert(at(0x300) == 32);
    setenv("DM_FPS_TARGET", "0", 1); setenv("DM_BOTW_TEX_LODBIAS", "1", 1); dm_fps_state_apply(); assert(at(0x318) == 1);   // independent of the frame step
}
static void other_fields_kept(void) {   // the rows write only their own words
    assert(layout(ROWS)); install(); setenv("DM_RENDER_SCALE", "0.75", 1); setenv("DM_BOTW_SHADOW", "720", 1); dm_fps_state_apply();
    float sc; memcpy(&sc, image + 0x8010, 4); assert(sc == 0.75f);
    for (unsigned o = 0x100; o < 0x300; o += 4) assert(at(o) == 0);
    for (unsigned o = 0x31c; o < 0x4000; o += 4) assert(at(o) == 0);
    // a page too small for a row stops the load
    pid_t child = fork(); assert(child >= 0);
    if (!child) { struct rlimit lim = {0, 0}; setrlimit(RLIMIT_CORE, &lim); int fd = open("/dev/null", O_WRONLY); dup2(fd, 2); module.size = 0x8000 + 0x318; install_fps_state(&module); _exit(0); }
    int status; assert(waitpid(child, &status, 0) == child);
    assert(!(WIFEXITED(status) && WEXITSTATUS(status) == 0));
}
// A switch page (patch_nso.py SW_WANT: a main without a frame step whose STUBS asked for one, or with an interval floor): the same rows and writes, in a page the host never takes
// for a frame step's (dm_fps_state stays NULL), and the interval floor's word (INTERVAL_FLOOR) the graphics layer writes
static void switch_page(void) {
    PAGE_ROW = "# SWITCH_STATE_OFF\t0x8000\n# INTERVAL_FLOOR\t0xf8\n";
    assert(layout("# ENV:DM_FE_FIXED_STEP:1:1:1\t0x300\n# ENV:DM_FE_CLOTH_30HZ:0:1:1\t0x304\n") && module.switch_state_off == 0x8000 && module.fps_state_off == 0 && module.interval_floor == 0xf8 && module.n_state_env == 2);
    memset(image, 0, sizeof image); dm_fps_state = NULL; g_env_mod = NULL; g_env_page = NULL; dm_interval_floor = NULL;
    module.base = image; module.size = sizeof image; strcpy(module.name, "main"); module.key_page_off = 0x4000; module.key_page_size = 0x4000;
    unsetenv("DM_FE_FIXED_STEP"); unsetenv("DM_FE_CLOTH_30HZ");
    install_switch_page(&module); install_interval_floor(&module, module.switch_state_off);
    assert(!dm_fps_state && at(0x300) == 1 && at(0x304) == 0);   // the defaults at install; no frame step state
    assert(dm_interval_floor == (uint32_t *)(void *)(image + 0x8000 + 0xf8) && at(0xf8) == 0);   // the floor's word: 0 until the graphics layer writes it
    setenv("DM_FE_FIXED_STEP", "0", 1); setenv("DM_FE_CLOTH_30HZ", "1", 1); dm_fps_state_apply();
    assert(!dm_fps_state && at(0x300) == 0 && at(0x304) == 1 && at(0) == 0 && at(0x10) == 0);   // the start writes the switches, not the frame step's fields
    setenv("DM_FE_FIXED_STEP", "", 1); dm_state_env_tick(60); assert(at(0x300) == 1);   // and once a second while the game runs
    for (unsigned o = 0; o < 0x300; o += 4) assert(at(o) == 0);
    PAGE_ROW = "# FPS_STATE_OFF\t0x8000\n";
}
// Donkey Kong Bananza v458752's preset trades in a switch page with no interval floor (its STUBS function's switches = True; tr-bananza's stub state page, now this page): its
// switches get the same handling there, dm_fps_state stays NULL (the host keeps the game's own pacing), no other word of the page is written, and a page past the module's end stops the load
static void bananza_switch_page(void) {
    static const char *BNZ = "# ENV:DM_BNZ_CUBE_INTERVAL:0:1:64\t0x304\n# ENV:DM_BNZ_NDSR_RATE:0:1:1\t0x300\n";   // as patch_nso.py writes them
    PAGE_ROW = "# SWITCH_STATE_OFF\t0x8000\n";
    assert(layout(BNZ) && module.switch_state_off == 0x8000 && !module.fps_state_off && !module.interval_floor && module.n_state_env == 2);
    assert(!strcmp(module.state_env[1].name, "DM_BNZ_NDSR_RATE") && module.state_env[1].off == 0x300);
    memset(image, 0, sizeof image); dm_fps_state = NULL; g_env_mod = NULL; g_env_page = NULL; dm_interval_floor = NULL;
    module.base = image; module.size = sizeof image; module.key_page_off = 0x4000; module.key_page_size = 0x4000;
    unsetenv("DM_BNZ_NDSR_RATE"); unsetenv("DM_BNZ_CUBE_INTERVAL"); setenv("DM_FPS_TARGET", "60", 1); setenv("DM_RENDER_SCALE", "0.75", 1);
    install_switch_page(&module);
    assert(!dm_fps_state && !dm_interval_floor && at(0x300) == 0 && at(0x304) == 0);   // the defaults; no frame step page for the host, no floor
    setenv("DM_BNZ_NDSR_RATE", "1", 1); setenv("DM_BNZ_CUBE_INTERVAL", "16", 1);
    dm_fps_state_apply();                                                             // when the game starts: the switches alone
    assert(!dm_fps_state && at(0x300) == 1 && at(0x304) == 16);
    for (unsigned o = 0; o < 0x300; o += 4) assert(at(o) == 0);                     // no target fps, render scale or other frame step field
    for (unsigned o = 0x308; o < 0x4000; o += 4) assert(at(o) == 0);
    setenv("DM_BNZ_NDSR_RATE", "", 1); setenv("DM_BNZ_CUBE_INTERVAL", "65", 1);      // a preset change in game: cleared, and a value out of range keeps the word
    dm_state_env_tick(59); assert(at(0x300) == 1);                                    // only every 60 presents
    dm_state_env_tick(60); assert(at(0x300) == 0 && at(0x304) == 16);
    unsetenv("DM_BNZ_NDSR_RATE"); unsetenv("DM_BNZ_CUBE_INTERVAL"); unsetenv("DM_RENDER_SCALE");
    pid_t child = fork(); assert(child >= 0);                                         // a page past the module's end stops the load
    if (!child) { struct rlimit lim = {0, 0}; setrlimit(RLIMIT_CORE, &lim); int fd = open("/dev/null", O_WRONLY); if (fd >= 0) dup2(fd, 2); module.size = 0x8000 + 0x300; install_switch_page(&module); _exit(0); }
    int status; assert(waitpid(child, &status, 0) == child);
    assert(!(WIFEXITED(status) && WEXITSTATUS(status) == 0));
    module.size = sizeof image; g_env_mod = NULL; g_env_page = NULL;
    PAGE_ROW = "# FPS_STATE_OFF\t0x8000\n";
}
// Star Fox v131072's two switches in its switch page (switches = True on its STUBS; tr-starfox's ENV_STATE_OFF page, now this page): DM_SF_SOCKMON_MS at +0x300 (100 by default)
// and DM_SF_DRS_MARGIN at +0x304 (0 or 1..8, 3 by default), at install, at the start and once a second, with dm_fps_state NULL, so the host keeps the game's own pacing
static void starfox_switch_page(void) {
    PAGE_ROW = "# SWITCH_STATE_OFF\t0x8000\n";
    assert(layout("# ENV:DM_SF_DRS_MARGIN:3:1:8\t0x304\n# ENV:DM_SF_SOCKMON_MS:100:16:1000\t0x300\n") && module.switch_state_off == 0x8000 && !module.fps_state_off && module.n_state_env == 2);
    memset(image, 0, sizeof image); dm_fps_state = NULL; g_env_mod = NULL; g_env_page = NULL; dm_interval_floor = NULL;
    module.base = image; module.size = sizeof image; module.key_page_off = 0x4000; module.key_page_size = 0x4000;
    unsetenv("DM_SF_DRS_MARGIN"); unsetenv("DM_SF_SOCKMON_MS");
    install_switch_page(&module);
    assert(!dm_fps_state && at(0x304) == 3 && at(0x300) == 100);                 // the defaults before the game starts
    setenv("DM_SF_DRS_MARGIN", "4", 1); dm_fps_state_apply(); assert(at(0x304) == 4 && at(0x300) == 100 && !dm_fps_state);
    for (unsigned o = 0; o < 0x300; o += 4) assert(at(o) == 0);                  // no frame step field written (target fps, render scale)
    setenv("DM_SF_DRS_MARGIN", "0", 1); dm_state_env_tick(60); assert(at(0x304) == 0);   // Quality's 0 in game: the game's own target
    setenv("DM_SF_DRS_MARGIN", "", 1); dm_state_env_tick(120); assert(at(0x304) == 3);   // cleared (Balanced): the default
    setenv("DM_SF_DRS_MARGIN", "9", 1); dm_state_env_tick(180); assert(at(0x304) == 3);  // past hi: in game the word stays
    assert(at(0x300) == 100);                                                    // the socket monitor's word untouched by the other switch
    unsetenv("DM_SF_DRS_MARGIN"); g_env_mod = NULL; g_env_page = NULL;
    PAGE_ROW = "# FPS_STATE_OFF\t0x8000\n";
}
int main(void) {
    rows_read(); defaults_at_install(); from_the_environment(); other_fields_kept(); switch_page(); bananza_switch_page(); starfox_switch_page();
    puts("game switches in the state page (ENV rows; Breath of the Wild 1.9.0's DM_BOTW_*): rows, defaults at install, environment values and bounds; in a switch page with the interval floor's word, and Donkey Kong Bananza's DM_BNZ_* and Star Fox's DM_SF_* in one without: OK");
    return 0;
}
