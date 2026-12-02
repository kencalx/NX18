// The game's own cvar overlay from the profile (../game_cvar.h; hle_fs.c game_cvar_mount): a set's rows, DM_GAME_CVARS on top, the values the overlay writes, and the merge
// with the game's file (its entries kept in order, a variable the list sets replaced in place, the list's others after them; a file it cannot split refused). Synthetic text,
// no game files
#include "../game_cvar.h"
#include <assert.h>
#include <stdio.h>

static const char *ROWS = "balanced render.a_handheld 0.6;battery render.a_handheld 0.5;battery render.b_enabled false;battery render.c_size 1024";

static long merge(const char *orig, const cvar_list *l, char *out, size_t cap) { return cvar_merge(orig, orig ? strlen(orig) : 0, l, out, cap); }

static void sets(void) {
    cvar_list l = {0};
    cvar_rows(&l, ROWS, "balanced"); assert(l.n == 1 && !strcmp(l.v[0].name, "render.a_handheld") && !strcmp(l.v[0].value, "0.6") && l.v[0].from == 'p');
    memset(&l, 0, sizeof l); cvar_rows(&l, ROWS, "battery"); assert(l.n == 3 && !strcmp(l.v[0].value, "0.5") && !strcmp(l.v[1].value, "false") && !strcmp(l.v[2].value, "1024"));
    memset(&l, 0, sizeof l); cvar_rows(&l, ROWS, NULL); assert(l.n == 0);   // off: none
    memset(&l, 0, sizeof l); cvar_rows(&l, ROWS, "bat"); assert(l.n == 0);   // a set's whole name only
    memset(&l, 0, sizeof l); cvar_rows(&l, "", "balanced"); assert(l.n == 0);
}
static void environment(void) {
    cvar_list l = {0}; char bad[64];
    cvar_rows(&l, ROWS, "battery");
    assert(cvar_env(&l, "render.c_size=512,render.d_scale=0.25", bad, sizeof bad) == 0);
    assert(l.n == 4 && !strcmp(l.v[2].value, "512") && l.v[2].from == 'e' && !strcmp(l.v[3].name, "render.d_scale"));   // replaces the row's value in its place; a new one after
    assert(cvar_env(&l, "render.e=yes,nodot=1,render.f=\"ice\",,render.g", bad, sizeof bad) == 3 && !strcmp(bad, "render.e=yes"));   // a bare word, a name without a dot, no value
    assert(l.n == 5 && !strcmp(l.v[4].value, "\"ice\""));
    assert(cvar_env(&l, NULL, bad, sizeof bad) == 0 && cvar_env(&l, "", bad, sizeof bad) == 0);
}
static void values(void) {
    const char *ok[] = {"true", "false", "0", "-3", "0.6", "1024", "1e3", "2.5E-2", "\"ice\"", "\"\""};
    const char *no[] = {"True", "yes", ".5", "5.", "1e", "\"a b\"", "\"a\\\"", "\"a;b\"", "0x10", "", "--1"};
    for (unsigned i = 0; i < sizeof ok / sizeof *ok; i++) assert(cvar_value_ok(ok[i]));
    for (unsigned i = 0; i < sizeof no / sizeof *no; i++) assert(!cvar_value_ok(no[i]));
    assert(cvar_name_ok("render.shadow_cascade_max_count") && !cvar_name_ok("Render.x") && !cvar_name_ok("render") && !cvar_name_ok("render.a-b"));
}
static void merging(void) {
    cvar_list l = {0}; char out[2048];
    cvar_rows(&l, ROWS, "battery");
    // the shipped file's one entry kept, the list after it
    long n = merge("{\"system.is_shipping_build\": true}", &l, out, sizeof out);
    assert(n > 0 && !strcmp(out, "{\n\t\"system.is_shipping_build\": true,\n\t\"render.a_handheld\": 0.5,\n\t\"render.b_enabled\": false,\n\t\"render.c_size\": 1024\n}\n"));
    // a variable the file sets is replaced in place; nested values, strings with commas and braces, a byte order mark and other spacing pass through as they are
    n = merge("\xef\xbb\xbf{\n  \"net.x\": [ {\"value\": \"a,}\"}, {\"platform\": \"switch2\", \"value\": 0} ],\r\n  \"render.c_size\" : 4096 ,\"s\":\"q\\\"r\"\n}\n", &l, out, sizeof out);
    assert(n > 0 && !strcmp(out, "{\n\t\"net.x\": [ {\"value\": \"a,}\"}, {\"platform\": \"switch2\", \"value\": 0} ],\n\t\"render.c_size\": 1024,\n\t\"s\": \"q\\\"r\",\n"
                                 "\t\"render.a_handheld\": 0.5,\n\t\"render.b_enabled\": false\n}\n"));
    // no file, or an empty one: the list alone; an empty object too
    assert(merge(NULL, &l, out, sizeof out) > 0 && !strncmp(out, "{\n\t\"render.a_handheld\": 0.5,", 28));
    assert(merge("", &l, out, sizeof out) > 0 && merge("  {}  ", &l, out, sizeof out) > 0 && !strncmp(out, "{\n\t\"render.a_handheld\"", 22));
    // what it cannot split: refused, so the game reads its own
    const char *bad[] = {"[1]", "{\"a\" 1}", "{\"a\": 1", "{\"a\": }", "{a: 1}", "{\"a\": 1,", "{\"a\": \"x}", "{\"a\": {\"b\": 1}"};
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) assert(merge(bad[i], &l, out, sizeof out) < 0);
    assert(merge("{\"system.is_shipping_build\": true}", &l, out, 40) < 0);   // too small an output
    // an empty list keeps the file's entries
    cvar_list none = {0};
    assert(merge("{\"a.b\": 1, \"c.d\": [2]}", &none, out, sizeof out) > 0 && !strcmp(out, "{\n\t\"a.b\": 1,\n\t\"c.d\": [2]\n}\n"));
}
int main(void) {
    sets(); environment(); values(); merging();
    puts("game cvar overlay: a set's rows, DM_GAME_CVARS on top, values, the merge with the game's file and what it refuses: OK");
    return 0;
}
