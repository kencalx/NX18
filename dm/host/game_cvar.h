// The game's own cvar overlay served from the profile (hle_fs.c game_cvar_mount): a game that reads its console variables at start from a JSON object in its RomFS (Star Fox:
// rom:/veclipse_build.cvar, loaded by main+0xb669380 before the platform's data cvars, and the first file to set a variable wins) gets that file with the profile's variables
// for the preset's set (game.py cvar rows, DM_GAME_CVAR_ROWS) and DM_GAME_CVARS's on top. Only what the rows and the switch name changes: the file's other entries are kept as
// they are, in their order. Pure functions over strings, so dm/host/tests/t_game_cvar.c runs them without a game
#pragma once
#include <stddef.h>
#include <stdio.h>
#include <string.h>

enum { CVAR_MAX = 64, CVAR_NAME = 96, CVAR_VALUE = 64 };
typedef struct { int n; struct { char name[CVAR_NAME], value[CVAR_VALUE]; char from; } v[CVAR_MAX]; } cvar_list;   // from: 'p' a profile row, 'e' DM_GAME_CVARS

// A JSON literal the overlay may write: true, false, a number, or a string without a quote, backslash, space or ';'
static inline int cvar_value_ok(const char *v) {
    if (!strcmp(v, "true") || !strcmp(v, "false")) return 1;
    size_t n = strlen(v);
    if (n >= 2 && v[0] == '"' && v[n - 1] == '"') { for (size_t i = 1; i + 1 < n; i++) if (v[i] == '"' || v[i] == '\\' || v[i] <= ' ' || v[i] == ';') return 0; return 1; }
    const char *p = v; if (*p == '-') p++;
    if (*p < '0' || *p > '9') return 0;
    while (*p >= '0' && *p <= '9') p++;
    if (*p == '.') { p++; if (*p < '0' || *p > '9') return 0; while (*p >= '0' && *p <= '9') p++; }
    if (*p == 'e' || *p == 'E') { p++; if (*p == '+' || *p == '-') p++; if (*p < '0' || *p > '9') return 0; while (*p >= '0' && *p <= '9') p++; }
    return !*p;
}
static inline int cvar_name_ok(const char *s) {
    if (!*s || !((*s >= 'a' && *s <= 'z'))) return 0;
    int dot = 0;
    for (; *s; s++) { if (*s == '.') dot = 1; else if (!((*s >= 'a' && *s <= 'z') || (*s >= '0' && *s <= '9') || *s == '_')) return 0; }
    return dot;
}
// Sets name to value (a later one replaces an earlier one of the same name); 0 when the name or value is not one the overlay writes, or the list is full
static inline int cvar_put(cvar_list *l, const char *name, size_t nn, const char *value, size_t vn, char from) {
    if (!nn || nn >= CVAR_NAME || !vn || vn >= CVAR_VALUE) return 0;
    char n[CVAR_NAME], v[CVAR_VALUE]; memcpy(n, name, nn); n[nn] = 0; memcpy(v, value, vn); v[vn] = 0;
    if (!cvar_name_ok(n) || !cvar_value_ok(v)) return 0;
    int k = 0; while (k < l->n && strcmp(l->v[k].name, n)) k++;
    if (k == l->n) { if (l->n == CVAR_MAX) return 0; l->n++; }
    strcpy(l->v[k].name, n); strcpy(l->v[k].value, v); l->v[k].from = from;
    return 1;
}
// The rows of one set from the profile's "<set> <name> <value>;..." (game.py checked them); a NULL or empty set takes none
static inline void cvar_rows(cvar_list *l, const char *rows, const char *set) {
    if (!rows || !set || !*set) return;
    size_t sl = strlen(set);
    for (const char *r = rows; *r; ) {
        const char *end = strchr(r, ';'); if (!end) end = r + strlen(r);
        const char *a = memchr(r, ' ', (size_t)(end - r)), *b = a ? memchr(a + 1, ' ', (size_t)(end - a - 1)) : NULL;
        if (a && b && (size_t)(a - r) == sl && !memcmp(r, set, sl)) cvar_put(l, a + 1, (size_t)(b - a - 1), b + 1, (size_t)(end - b - 1), 'p');
        r = *end ? end + 1 : end;
    }
}
// DM_GAME_CVARS: <name>=<value>[,<name>=<value>...] on top of the set's rows; returns the number of items it could not take (each a red line for the caller), and the first in bad
static inline int cvar_env(cvar_list *l, const char *e, char *bad, size_t bn) {
    int fails = 0; if (bn) bad[0] = 0;
    for (const char *r = e; r && *r; ) {
        const char *end = strchr(r, ','); if (!end) end = r + strlen(r);
        const char *eq = memchr(r, '=', (size_t)(end - r));
        if (end > r && !(eq && cvar_put(l, r, (size_t)(eq - r), eq + 1, (size_t)(end - eq - 1), 'e'))) {
            if (!fails++ && bn) snprintf(bad, bn, "%.*s", (int)(end - r), r);
        }
        r = *end ? end + 1 : end;
    }
    return fails;
}

// The end of a JSON value at p (a string, an object or array with what they hold, or a literal up to the next ',' '}' ']' or space at its level); NULL when it does not end
static inline const char *cvar_json_skip(const char *p, const char *end) {
    int depth = 0;
    while (p < end) {
        char c = *p;
        if (c == '"') { p++; while (p < end && *p != '"') { if (*p == '\\') p++; p++; } if (p >= end) return NULL; p++; if (!depth) return p; continue; }
        if (c == '{' || c == '[') depth++;
        else if (c == '}' || c == ']') { if (!depth) return p; if (!--depth) return p + 1; }
        else if (!depth && (c == ',' || c == ' ' || c == '\t' || c == '\r' || c == '\n')) return p;
        p++;
    }
    return depth ? NULL : p;
}
static inline const char *cvar_ws(const char *p, const char *end) { while (p < end && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++; return p; }

// The file the game reads: orig's top-level entries in their order, each the list sets replaced in place by the list's value, then the list's others; orig NULL (no such file) or
// empty: the list's alone. Returns its length, or -1 when orig is not a JSON object this can split, or out is too small (the caller then serves nothing and the game reads its own)
static inline long cvar_merge(const char *orig, size_t on, const cvar_list *l, char *out, size_t cap) {
    size_t o = 0; int used[CVAR_MAX] = {0}, first = 1;
#define CVAR_PUT(...) do { int w_ = snprintf(out + o, cap - o, __VA_ARGS__); if (w_ < 0 || (size_t)w_ >= cap - o) return -1; o += (size_t)w_; } while (0)
    CVAR_PUT("{");
    const char *p = orig, *end = orig ? orig + on : NULL;
    if (p && on >= 3 && (unsigned char)p[0] == 0xef && (unsigned char)p[1] == 0xbb && (unsigned char)p[2] == 0xbf) p += 3;   // a UTF-8 byte order mark
    if (p) p = cvar_ws(p, end);
    if (p && p < end) {
        if (*p++ != '{') return -1;
        for (;;) {
            p = cvar_ws(p, end); if (p >= end) return -1;
            if (*p == '}') break;
            if (*p != '"') return -1;
            const char *k0 = p + 1, *k1 = cvar_json_skip(p, end); if (!k1) return -1;
            p = cvar_ws(k1, end); if (p >= end || *p++ != ':') return -1;
            p = cvar_ws(p, end); const char *v0 = p, *v1 = cvar_json_skip(p, end); if (!v1 || v1 == v0) return -1;
            size_t kn = (size_t)(k1 - 1 - k0); int hit = -1;
            for (int k = 0; k < l->n; k++) if (strlen(l->v[k].name) == kn && !memcmp(l->v[k].name, k0, kn)) hit = k;
            if (hit >= 0) { used[hit] = 1; CVAR_PUT("%s\n\t\"%s\": %s", first ? "" : ",", l->v[hit].name, l->v[hit].value); }
            else CVAR_PUT("%s\n\t%.*s: %.*s", first ? "" : ",", (int)(k1 - k0 + 1), k0 - 1, (int)(v1 - v0), v0);
            first = 0;
            p = cvar_ws(v1, end); if (p >= end) return -1;
            if (*p == ',') { p++; continue; }
            if (*p != '}') return -1;
            break;
        }
    }
    for (int k = 0; k < l->n; k++) if (!used[k]) { CVAR_PUT("%s\n\t\"%s\": %s", first ? "" : ",", l->v[k].name, l->v[k].value); first = 0; }
    CVAR_PUT("\n}\n");
#undef CVAR_PUT
    return (long)o;
}
