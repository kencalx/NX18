// Self-contained C11 JSON loader for dm_runtime_profile_t (DM_GAME_DYNAMIC universal host).
// Zero external dependencies; compiles cleanly in both static and dynamic host builds.
#include "runtime_profile.h"
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void rp_init_defaults(dm_runtime_profile_t *p) {
    memset(p, 0, sizeof *p);
    snprintf(p->ue_fps_cvar, sizeof p->ue_fps_cvar, "t.MaxFPS");
    snprintf(p->post_aa, sizeof p->post_aa, "off");
    snprintf(p->present_upscale, sizeof p->present_upscale, "off");
    snprintf(p->ultrawide_cost, sizeof p->ultrawide_cost, "none");
    p->mem_used = 0x4000000ull;
    p->sys_resource = 0x2000000ull;
    p->snowdrop_large = 2048ull << 20;
    p->snowdrop_512k = 512ull << 20;
    p->snowdrop_64k = 1280ull << 20;
    p->fps_max = 60;
    p->fps_hold = 1;
    p->ghost_table = 512;
    p->upload_slots = 3;
    p->present_trim = -1;
    p->shared_font_mode = -1;
    p->opmode = 1;
    p->gpu_time_scale = 1.0;
    p->pass_compute = 1;
    p->signal_events_node = 1;
    p->vi_bufmax_handheld = -1;
    p->vi_bufmax_docked = -1;
}

static dm_runtime_profile_t g_rp;
static _Atomic int g_rp_inited = 0;
static _Atomic int g_rp_loaded = 0;

static void rp_ensure_init(void) {
    if (__builtin_expect(atomic_load_explicit(&g_rp_inited, memory_order_acquire), 1)) return;
    static int zero_init_lock;
    while (__atomic_test_and_set(&zero_init_lock, __ATOMIC_ACQUIRE)) {}
    if (!atomic_load_explicit(&g_rp_inited, memory_order_relaxed)) {
        rp_init_defaults(&g_rp);
        atomic_store_explicit(&g_rp_inited, 1, memory_order_release);
    }
    __atomic_clear(&zero_init_lock, __ATOMIC_RELEASE);
}

const dm_runtime_profile_t *dm_runtime_profile(void) {
    rp_ensure_init();
    return &g_rp;
}

int dm_runtime_profile_loaded(void) {
    return atomic_load_explicit(&g_rp_loaded, memory_order_acquire) ? 1 : 0;
}

void dm_runtime_profile_reset(void) {
    rp_init_defaults(&g_rp);
    atomic_store_explicit(&g_rp_inited, 1, memory_order_release);
    atomic_store_explicit(&g_rp_loaded, 0, memory_order_release);
}

// ---------- Minimal strict RFC 8259 JSON cursor ----------
typedef struct {
    const char *start;
    const char *p;
    const char *end;
} jcur_t;

static void j_ws(jcur_t *c) {
    while (c->p < c->end) {
        unsigned char ch = (unsigned char)*c->p;
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') c->p++;
        else break;
    }
}

static int j_peek(jcur_t *c) {
    j_ws(c);
    return c->p < c->end ? (unsigned char)*c->p : -1;
}

static int j_consume(jcur_t *c, char ch) {
    j_ws(c);
    if (c->p < c->end && *c->p == ch) { c->p++; return 1; }
    return 0;
}

static int j_hex4(const char *s, uint32_t *out) {
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        unsigned char ch = (unsigned char)s[i];
        v <<= 4;
        if (ch >= '0' && ch <= '9') v |= (uint32_t)(ch - '0');
        else if (ch >= 'a' && ch <= 'f') v |= (uint32_t)(ch - 'a' + 10);
        else if (ch >= 'A' && ch <= 'F') v |= (uint32_t)(ch - 'A' + 10);
        else return 0;
    }
    *out = v;
    return 1;
}

static size_t j_utf8_seq_len(unsigned char lead) {
    if (lead >= 0xc2u && lead <= 0xdfu) return 2;
    if (lead >= 0xe0u && lead <= 0xefu) return 3;
    if (lead >= 0xf0u && lead <= 0xf4u) return 4;
    return 1;
}

static int j_emit_utf8_ex(char *dst, size_t cap, size_t *len, uint32_t cp,
                          int allow_trunc, int *stopped, int *out_trunc) {
    if (allow_trunc && cp < 0x20u && cp != '\t') cp = ' ';
    char tmp[4];
    size_t n = 0;
    if (cp <= 0x7fu) {
        tmp[0] = (char)cp; n = 1;
    } else if (cp <= 0x7ffu) {
        tmp[0] = (char)(0xc0u | (cp >> 6));
        tmp[1] = (char)(0x80u | (cp & 0x3fu));
        n = 2;
    } else if (cp <= 0xffffu) {
        tmp[0] = (char)(0xe0u | (cp >> 12));
        tmp[1] = (char)(0x80u | ((cp >> 6) & 0x3fu));
        tmp[2] = (char)(0x80u | (cp & 0x3fu));
        n = 3;
    } else if (cp <= 0x10ffffu) {
        tmp[0] = (char)(0xf0u | (cp >> 18));
        tmp[1] = (char)(0x80u | ((cp >> 12) & 0x3fu));
        tmp[2] = (char)(0x80u | ((cp >> 6) & 0x3fu));
        tmp[3] = (char)(0x80u | (cp & 0x3fu));
        n = 4;
    } else {
        return 0;
    }
    if (dst && cap > 0) {
        if (stopped && *stopped) return 1;
        if (*len + n >= cap) {
            if (allow_trunc) {
                if (stopped) *stopped = 1;
                if (out_trunc) *out_trunc = 1;
                return 1;
            }
            return 0;   // [HOST-9] Reject overlong UTF-8 strings instead of silently truncating.
        }
        memcpy(dst + *len, tmp, n);
        *len += n;
    }
    return 1;
}

// Parse a JSON string into dst[cap] (if dst != NULL). When allow_trunc is non-zero (used only for
// the cosmetic display field "name"), the entire JSON string is still syntax-validated while output
// stops cleanly at a UTF-8 codepoint boundary and control bytes (except '\t') normalize to ' '.
static int j_string_ex(jcur_t *c, char *dst, size_t cap, int allow_trunc, int *out_trunc) {
    if (out_trunc) *out_trunc = 0;
    if (!j_consume(c, '"')) return 0;
    size_t out_n = 0;
    int stopped = 0;
    while (c->p < c->end) {
        unsigned char ch = (unsigned char)*c->p++;
        if (ch == '"') {
            if (dst && cap > 0) dst[out_n < cap ? out_n : cap - 1] = '\0';
            return 1;
        }
        if (ch < 0x20u) return 0;
        if (ch != '\\') {
            if (dst && cap > 0 && !stopped) {
                if (allow_trunc) {
                    size_t seq = j_utf8_seq_len(ch);
                    int valid_seq = (seq > 1 && (size_t)(c->end - c->p) >= seq - 1);
                    if (valid_seq) {
                        for (size_t i = 0; i < seq - 1; i++) {
                            if (((unsigned char)c->p[i] & 0xc0u) != 0x80u) {
                                valid_seq = 0;
                                break;
                            }
                        }
                    }
                    if (valid_seq) {
                        if (out_n + seq >= cap) {
                            stopped = 1;
                            if (out_trunc) *out_trunc = 1;
                        } else {
                            dst[out_n++] = (char)ch;
                            memcpy(dst + out_n, c->p, seq - 1);
                            out_n += seq - 1;
                        }
                        c->p += seq - 1;
                        continue;
                    }
                    if (out_n + 1 >= cap) {
                        stopped = 1;
                        if (out_trunc) *out_trunc = 1;
                    } else {
                        dst[out_n++] = (char)ch;
                    }
                } else {
                    if (out_n + 1 >= cap) return 0;   // [HOST-9] Reject overflow instead of truncating.
                    dst[out_n++] = (char)ch;
                }
            }
            continue;
        }
        if (c->p >= c->end) return 0;
        unsigned char esc = (unsigned char)*c->p++;
        char lit = 0;
        switch (esc) {
            case '"':  lit = '"';  break;
            case '\\': lit = '\\'; break;
            case '/':  lit = '/';  break;
            case 'b':  lit = '\b'; break;
            case 'f':  lit = '\f'; break;
            case 'n':  lit = '\n'; break;
            case 'r':  lit = '\r'; break;
            case 't':  lit = '\t'; break;
            case 'u': {
                if (c->end - c->p < 4) return 0;
                uint32_t cp = 0;
                if (!j_hex4(c->p, &cp)) return 0;
                c->p += 4;
                if (cp >= 0xd800u && cp <= 0xdbffu && c->end - c->p >= 6 && c->p[0] == '\\' && c->p[1] == 'u') {
                    uint32_t lo = 0;
                    if (j_hex4(c->p + 2, &lo) && lo >= 0xdc00u && lo <= 0xdfffu) {
                        c->p += 6;
                        cp = 0x10000u + (((cp - 0xd800u) << 10) | (lo - 0xdc00u));
                    }
                }
                if (!j_emit_utf8_ex(dst, cap, &out_n, cp, allow_trunc, &stopped, out_trunc)) return 0;
                continue;
            }
            default:
                return 0;
        }
        if (allow_trunc && (unsigned char)lit < 0x20u && lit != '\t') lit = ' ';
        if (dst && cap > 0 && !stopped) {
            if (out_n + 1 >= cap) {
                if (allow_trunc) {
                    stopped = 1;
                    if (out_trunc) *out_trunc = 1;
                    continue;
                }
                return 0;   // [HOST-9] Reject overflow instead of truncating.
            }
            dst[out_n++] = lit;
        }
    }
    return 0;
}

// Parse a strict JSON string into dst[cap] (if dst != NULL). Returns 1 on valid string, 0 on syntax error or overflow.
static int j_string(jcur_t *c, char *dst, size_t cap) {
    return j_string_ex(c, dst, cap, 0, NULL);
}

static int j_num_token(jcur_t *c, char *buf, size_t cap) {
    j_ws(c);
    const char *s = c->p;
    if (c->p < c->end && *c->p == '-') c->p++;
    if (c->p >= c->end || !isdigit((unsigned char)*c->p)) return 0;
    if (*c->p == '0') {
        c->p++;
    } else {
        while (c->p < c->end && isdigit((unsigned char)*c->p)) c->p++;
    }
    if (c->p < c->end && *c->p == '.') {
        c->p++;
        if (c->p >= c->end || !isdigit((unsigned char)*c->p)) return 0;
        while (c->p < c->end && isdigit((unsigned char)*c->p)) c->p++;
    }
    if (c->p < c->end && (*c->p == 'e' || *c->p == 'E')) {
        c->p++;
        if (c->p < c->end && (*c->p == '+' || *c->p == '-')) c->p++;
        if (c->p >= c->end || !isdigit((unsigned char)*c->p)) return 0;
        while (c->p < c->end && isdigit((unsigned char)*c->p)) c->p++;
    }
    size_t n = (size_t)(c->p - s);
    if (n == 0 || n >= cap) return 0;
    memcpy(buf, s, n);
    buf[n] = '\0';
    return 1;
}

static int j_bool_or_int(jcur_t *c, int *out) {
    int pk = j_peek(c);
    if (pk == 't' && c->end - c->p >= 4 && !memcmp(c->p, "true", 4)) { c->p += 4; *out = 1; return 1; }
    if (pk == 'f' && c->end - c->p >= 5 && !memcmp(c->p, "false", 5)) { c->p += 5; *out = 0; return 1; }
    char buf[64];
    if (!j_num_token(c, buf, sizeof buf)) return 0;
    errno = 0;
    char *ep = NULL;
    long long v = strtoll(buf, &ep, 10);
    if (errno || !ep || *ep != '\0' || v < INT_MIN || v > INT_MAX) return 0;
    *out = (int)v;
    return 1;
}

static int j_u32(jcur_t *c, uint32_t *out) {
    char buf[64];
    if (!j_num_token(c, buf, sizeof buf)) return 0;
    if (buf[0] == '-') return 0;
    errno = 0;
    char *ep = NULL;
    unsigned long long v = strtoull(buf, &ep, 10);
    if (errno || !ep || *ep != '\0' || v > UINT32_MAX) return 0;
    *out = (uint32_t)v;
    return 1;
}

static int j_u64(jcur_t *c, uint64_t *out) {
    char buf[64];
    if (!j_num_token(c, buf, sizeof buf)) return 0;
    if (buf[0] == '-') return 0;
    errno = 0;
    char *ep = NULL;
    unsigned long long v = strtoull(buf, &ep, 10);
    if (errno || !ep || *ep != '\0') return 0;
    *out = (uint64_t)v;
    return 1;
}

static int j_double(jcur_t *c, double *out) {
    char buf[64];
    if (!j_num_token(c, buf, sizeof buf)) return 0;
    errno = 0;
    char *ep = NULL;
    double v = strtod(buf, &ep);
    if (errno || !ep || *ep != '\0') return 0;
    *out = v;
    return 1;
}

static int j_skip_value(jcur_t *c, int depth) {
    if (depth > 32) return 0;
    int pk = j_peek(c);
    if (pk < 0) return 0;
    if (pk == '"') return j_string(c, NULL, 0);
    if (pk == 't') { if (c->end - c->p >= 4 && !memcmp(c->p, "true", 4)) { c->p += 4; return 1; } return 0; }
    if (pk == 'f') { if (c->end - c->p >= 5 && !memcmp(c->p, "false", 5)) { c->p += 5; return 1; } return 0; }
    if (pk == 'n') { if (c->end - c->p >= 4 && !memcmp(c->p, "null", 4)) { c->p += 4; return 1; } return 0; }
    if (pk == '[') {
        c->p++;
        if (j_consume(c, ']')) return 1;
        for (;;) {
            if (!j_skip_value(c, depth + 1)) return 0;
            if (j_consume(c, ']')) return 1;
            if (!j_consume(c, ',')) return 0;
        }
    }
    if (pk == '{') {
        c->p++;
        if (j_consume(c, '}')) return 1;
        for (;;) {
            if (!j_string(c, NULL, 0)) return 0;
            if (!j_consume(c, ':')) return 0;
            if (!j_skip_value(c, depth + 1)) return 0;
            if (j_consume(c, '}')) return 1;
            if (!j_consume(c, ',')) return 0;
        }
    }
    char buf[64];
    return j_num_token(c, buf, sizeof buf);
}

static int j_parse_str_array(jcur_t *c, char out[][32], int max_n, int *out_n) {
    if (!j_consume(c, '[')) return 0;
    int n = 0;
    if (j_consume(c, ']')) { *out_n = 0; return 1; }
    for (;;) {
        char tmp[32];
        if (!j_string(c, tmp, sizeof tmp)) return 0;
        if (n >= max_n) return 0;   // [HOST-9] Reject array overflow instead of dropping items.
        memcpy(out[n], tmp, sizeof tmp);
        n++;
        if (j_consume(c, ']')) { *out_n = n; return 1; }
        if (!j_consume(c, ',')) return 0;
    }
}

static int j_parse_kv_array(jcur_t *c, dm_kv_pair_t *out, int max_n, int *out_n) {
    if (!j_consume(c, '[')) return 0;
    int n = 0;
    if (j_consume(c, ']')) { *out_n = 0; return 1; }
    for (;;) {
        if (!j_consume(c, '[')) return 0;
        dm_kv_pair_t kv;
        memset(&kv, 0, sizeof kv);
        if (!j_string(c, kv.key, sizeof kv.key)) return 0;
        if (!j_consume(c, ',')) return 0;
        if (!j_string(c, kv.val, sizeof kv.val)) return 0;
        if (!j_consume(c, ']')) return 0;
        if (n >= max_n) return 0;   // [HOST-9] Reject array overflow instead of dropping items.
        out[n++] = kv;
        if (j_consume(c, ']')) { *out_n = n; return 1; }
        if (!j_consume(c, ',')) return 0;
    }
}

static int j_parse_shapes(jcur_t *c, dm_pa_shape_t *out, int max_n, int *out_n) {
    if (!j_consume(c, '[')) return 0;
    int n = 0;
    if (j_consume(c, ']')) { *out_n = 0; return 1; }
    for (;;) {
        if (!j_consume(c, '[')) return 0;
        int vals[5];
        for (int i = 0; i < 5; i++) {
            if (i > 0 && !j_consume(c, ',')) return 0;
            if (!j_bool_or_int(c, &vals[i])) return 0;
        }
        if (!j_consume(c, ']')) return 0;
        if (n >= max_n) return 0;   // [HOST-9] Reject array overflow instead of dropping items.
        out[n].w = vals[0];
        out[n].h = vals[1];
        out[n].cfmt = vals[2];
        out[n].dfmt = vals[3];
        out[n].cube = vals[4];
        n++;
        if (j_consume(c, ']')) { *out_n = n; return 1; }
        if (!j_consume(c, ',')) return 0;
    }
}

static int j_parse_u32_array(jcur_t *c, uint32_t *out, int max_n, int *out_n) {
    if (!j_consume(c, '[')) return 0;
    int n = 0;
    if (j_consume(c, ']')) { *out_n = 0; return 1; }
    for (;;) {
        uint32_t v = 0;
        if (!j_u32(c, &v)) return 0;
        if (n >= max_n) return 0;   // [HOST-9] Reject array overflow instead of dropping items.
        out[n++] = v;
        if (j_consume(c, ']')) { *out_n = n; return 1; }
        if (!j_consume(c, ',')) return 0;
    }
}

static int rp_parse_root(jcur_t *c, dm_runtime_profile_t *p) {
    if (!j_consume(c, '{')) {
        fprintf(stderr, "[RED] runtime_profile: expected '{' at offset %zu\n", (size_t)(c->p - c->start));
        return 0;
    }
    if (j_consume(c, '}')) return 1;

    int parsed_mods = -1;
    int parsed_shapes = -1;
    int parsed_alt_sites = -1;
    int parsed_lr_skip = -1;
    int parsed_alloc_retry = -1;
    int parsed_alloc_wait = -1;

    for (;;) {
        char key[64];
        size_t key_off = (size_t)(c->p - c->start);
        if (!j_string(c, key, sizeof key)) {
            fprintf(stderr, "[RED] runtime_profile: invalid key at offset %zu\n", key_off);
            return 0;
        }
        if (!j_consume(c, ':')) {
            fprintf(stderr, "[RED] runtime_profile: expected ':' after key '%s' at offset %zu\n",
                    key, (size_t)(c->p - c->start));
            return 0;
        }

        int ok = 1;
        // Strings
        if (!strcmp(key, "id")) ok = j_string(c, p->id, sizeof p->id);
        else if (!strcmp(key, "name")) {
            int trunc = 0;
            ok = j_string_ex(c, p->name, sizeof p->name, 1, &trunc);
            if (ok && trunc) {
                fprintf(stderr, "runtime_profile: truncated overlong name field\n");
            }
        }
        else if (!strcmp(key, "romfs_marker")) ok = j_string(c, p->romfs_marker, sizeof p->romfs_marker);
        else if (!strcmp(key, "game_args")) ok = j_string(c, p->game_args, sizeof p->game_args);
        else if (!strcmp(key, "game_env")) ok = j_string(c, p->game_env, sizeof p->game_env);
        else if (!strcmp(key, "launch_param")) ok = j_string(c, p->launch_param, sizeof p->launch_param);
        else if (!strcmp(key, "ue_fps_cvar")) ok = j_string(c, p->ue_fps_cvar, sizeof p->ue_fps_cvar);
        else if (!strcmp(key, "post_aa")) ok = j_string(c, p->post_aa, sizeof p->post_aa);
        else if (!strcmp(key, "present_upscale")) ok = j_string(c, p->present_upscale, sizeof p->present_upscale);
        else if (!strcmp(key, "ultrawide_cost")) ok = j_string(c, p->ultrawide_cost, sizeof p->ultrawide_cost);
        else if (!strcmp(key, "aspect_ui_prefixes")) ok = j_string(c, p->aspect_ui_prefixes, sizeof p->aspect_ui_prefixes);
        else if (!strcmp(key, "alt_site_build")) ok = j_string(c, p->alt_site_build, sizeof p->alt_site_build);
        else if (!strcmp(key, "lr_skip_build")) ok = j_string(c, p->lr_skip_build, sizeof p->lr_skip_build);
        else if (!strcmp(key, "alloc_lr_build")) ok = j_string(c, p->alloc_lr_build, sizeof p->alloc_lr_build);
        else if (!strcmp(key, "tex_copy_staging_build")) ok = j_string(c, p->tex_copy_staging_build, sizeof p->tex_copy_staging_build);
        else if (!strcmp(key, "upscaler_keys")) ok = j_string(c, p->upscaler_keys, sizeof p->upscaler_keys);
        else if (!strcmp(key, "cvar_file")) ok = j_string(c, p->cvar_file, sizeof p->cvar_file);
        else if (!strcmp(key, "cvar_rows")) ok = j_string(c, p->cvar_rows, sizeof p->cvar_rows);
        // u64
        else if (!strcmp(key, "program_id")) ok = j_u64(c, &p->program_id);
        else if (!strcmp(key, "mem_reserve")) ok = j_u64(c, &p->mem_reserve);
        else if (!strcmp(key, "mem_alias")) ok = j_u64(c, &p->mem_alias);
        else if (!strcmp(key, "mem_stack")) ok = j_u64(c, &p->mem_stack);
        else if (!strcmp(key, "app_pool")) ok = j_u64(c, &p->app_pool);
        else if (!strcmp(key, "mem_used")) ok = j_u64(c, &p->mem_used);
        else if (!strcmp(key, "sys_resource")) ok = j_u64(c, &p->sys_resource);
        else if (!strcmp(key, "stdalloc_cap")) ok = j_u64(c, &p->stdalloc_cap);
        else if (!strcmp(key, "snowdrop_large")) ok = j_u64(c, &p->snowdrop_large);
        else if (!strcmp(key, "snowdrop_512k")) ok = j_u64(c, &p->snowdrop_512k);
        else if (!strcmp(key, "snowdrop_64k")) ok = j_u64(c, &p->snowdrop_64k);
        // double
        else if (!strcmp(key, "gpu_time_scale")) ok = j_double(c, &p->gpu_time_scale);
        // u32
        else if (!strcmp(key, "shader_key_skip_off")) ok = j_u32(c, &p->shader_key_skip_off);
        else if (!strcmp(key, "shader_key_skip_len")) ok = j_u32(c, &p->shader_key_skip_len);
        else if (!strcmp(key, "tex_copy_staging_pc")) ok = j_u32(c, &p->tex_copy_staging_pc);
        // int
        else if (!strcmp(key, "nmod")) ok = j_bool_or_int(c, &p->nmod);
        else if (!strcmp(key, "app_cores")) ok = j_bool_or_int(c, &p->app_cores);
        else if (!strcmp(key, "mem_map_limit")) ok = j_bool_or_int(c, &p->mem_map_limit);
        else if (!strcmp(key, "mem_39bit")) ok = j_bool_or_int(c, &p->mem_39bit);
        else if (!strcmp(key, "screen_aspect")) ok = j_bool_or_int(c, &p->screen_aspect);
        else if (!strcmp(key, "present_display")) ok = j_bool_or_int(c, &p->present_display);
        else if (!strcmp(key, "present_choice")) ok = j_bool_or_int(c, &p->present_choice);
        else if (!strcmp(key, "core_preempt")) ok = j_bool_or_int(c, &p->core_preempt);
        else if (!strcmp(key, "alloc_big_align")) ok = j_bool_or_int(c, &p->alloc_big_align);
        else if (!strcmp(key, "movie_restart")) ok = j_bool_or_int(c, &p->movie_restart);
        else if (!strcmp(key, "fps_target")) ok = j_bool_or_int(c, &p->fps_target);
        else if (!strcmp(key, "fps_max")) ok = j_bool_or_int(c, &p->fps_max);
        else if (!strcmp(key, "fps_hold")) ok = j_bool_or_int(c, &p->fps_hold);
        else if (!strcmp(key, "fps_hold_backoff")) ok = j_bool_or_int(c, &p->fps_hold_backoff);
        else if (!strcmp(key, "fps_resume")) ok = j_bool_or_int(c, &p->fps_resume);
        else if (!strcmp(key, "fps_40")) ok = j_bool_or_int(c, &p->fps_40);
        else if (!strcmp(key, "replay_rt")) ok = j_bool_or_int(c, &p->replay_rt);
        else if (!strcmp(key, "frame_wg")) ok = j_bool_or_int(c, &p->frame_wg);
        else if (!strcmp(key, "replay_spares")) ok = j_bool_or_int(c, &p->replay_spares);
        else if (!strcmp(key, "depth_zero_copy")) ok = j_bool_or_int(c, &p->depth_zero_copy);
        else if (!strcmp(key, "depth_lazy")) ok = j_bool_or_int(c, &p->depth_lazy);
        else if (!strcmp(key, "pool_ids_8k")) ok = j_bool_or_int(c, &p->pool_ids_8k);
        else if (!strcmp(key, "yield_storm")) ok = j_bool_or_int(c, &p->yield_storm);
        else if (!strcmp(key, "ghost_table")) ok = j_bool_or_int(c, &p->ghost_table);
        else if (!strcmp(key, "upload_slots")) ok = j_bool_or_int(c, &p->upload_slots);
        else if (!strcmp(key, "rrt_explicit")) ok = j_bool_or_int(c, &p->rrt_explicit);
        else if (!strcmp(key, "fwg_explicit")) ok = j_bool_or_int(c, &p->fwg_explicit);
        else if (!strcmp(key, "upsl_explicit")) ok = j_bool_or_int(c, &p->upsl_explicit);
        else if (!strcmp(key, "ue_texture_pool")) ok = j_bool_or_int(c, &p->ue_texture_pool);
        else if (!strcmp(key, "ue_fence_block_ms")) ok = j_bool_or_int(c, &p->ue_fence_block_ms);
        else if (!strcmp(key, "present_snap")) ok = j_bool_or_int(c, &p->present_snap);
        else if (!strcmp(key, "present_trim")) ok = j_bool_or_int(c, &p->present_trim);
        else if (!strcmp(key, "present_sharpen")) ok = j_bool_or_int(c, &p->present_sharpen);
        else if (!strcmp(key, "enc_thread")) ok = j_bool_or_int(c, &p->enc_thread);
        else if (!strcmp(key, "shared_font_mode")) ok = j_bool_or_int(c, &p->shared_font_mode);
        else if (!strcmp(key, "pad_layout")) ok = j_bool_or_int(c, &p->pad_layout);
        else if (!strcmp(key, "opmode")) ok = j_bool_or_int(c, &p->opmode);
        else if (!strcmp(key, "sw2_mode")) ok = j_bool_or_int(c, &p->sw2_mode);
        else if (!strcmp(key, "perf_boost")) ok = j_bool_or_int(c, &p->perf_boost);
        else if (!strcmp(key, "tex_flush_upload")) ok = j_bool_or_int(c, &p->tex_flush_upload);
        else if (!strcmp(key, "render_cond")) ok = j_bool_or_int(c, &p->render_cond);
        else if (!strcmp(key, "heat_gpu_stretch")) ok = j_bool_or_int(c, &p->heat_gpu_stretch);
        else if (!strcmp(key, "drs_gpu_scale")) ok = j_bool_or_int(c, &p->drs_gpu_scale);
        else if (!strcmp(key, "pass_alt_n")) ok = j_bool_or_int(c, &p->pass_alt_n);
        else if (!strcmp(key, "alt_site_n")) ok = j_bool_or_int(c, &p->alt_site_n);
        else if (!strcmp(key, "lr_skip_n")) ok = j_bool_or_int(c, &p->lr_skip_n);
        else if (!strcmp(key, "alloc_retry_n")) ok = j_bool_or_int(c, &p->alloc_retry_n);
        else if (!strcmp(key, "alloc_wait_n")) ok = j_bool_or_int(c, &p->alloc_wait_n);
        else if (!strcmp(key, "up_bilinear")) ok = j_bool_or_int(c, &p->up_bilinear);
        else if (!strcmp(key, "up_rcas")) ok = j_bool_or_int(c, &p->up_rcas);
        else if (!strcmp(key, "clock_kick")) ok = j_bool_or_int(c, &p->clock_kick);
        else if (!strcmp(key, "fps_fixed_at_start")) ok = j_bool_or_int(c, &p->fps_fixed_at_start);
        else if (!strcmp(key, "present_repeat")) ok = j_bool_or_int(c, &p->present_repeat);
        else if (!strcmp(key, "framegen_tested")) ok = j_bool_or_int(c, &p->framegen_tested);
        else if (!strcmp(key, "live_scale_patch")) ok = j_bool_or_int(c, &p->live_scale_patch);
        else if (!strcmp(key, "tex_dirty_upload")) ok = j_bool_or_int(c, &p->tex_dirty_upload);
        else if (!strcmp(key, "invalidate_wait")) ok = j_bool_or_int(c, &p->invalidate_wait);
        else if (!strcmp(key, "tex_dyn_slots")) ok = j_bool_or_int(c, &p->tex_dyn_slots);
        else if (!strcmp(key, "draw_barriers_game")) ok = j_bool_or_int(c, &p->draw_barriers_game);
        else if (!strcmp(key, "pass_compute")) ok = j_bool_or_int(c, &p->pass_compute);
        else if (!strcmp(key, "signal_events_node")) ok = j_bool_or_int(c, &p->signal_events_node);
        else if (!strcmp(key, "upscaler_n")) ok = j_bool_or_int(c, &p->upscaler_n);
        else if (!strcmp(key, "vconv_range")) ok = j_bool_or_int(c, &p->vconv_range);
        else if (!strcmp(key, "has_nvn_api")) ok = j_bool_or_int(c, &p->has_nvn_api);
        else if (!strcmp(key, "nvn_api_major")) ok = j_bool_or_int(c, &p->nvn_api_major);
        else if (!strcmp(key, "nvn_api_minor")) ok = j_bool_or_int(c, &p->nvn_api_minor);
        else if (!strcmp(key, "vi_bufmax_handheld")) ok = j_bool_or_int(c, &p->vi_bufmax_handheld);
        else if (!strcmp(key, "vi_bufmax_docked")) ok = j_bool_or_int(c, &p->vi_bufmax_docked);
        // Arrays
        else if (!strcmp(key, "modules")) ok = j_parse_str_array(c, p->modules, DM_RP_MAX_MODULES, &parsed_mods);
        else if (!strcmp(key, "build_modules")) ok = j_parse_kv_array(c, p->build_modules, DM_RP_MAX_BUILDS, &p->n_build_modules);
        else if (!strcmp(key, "display_versions")) ok = j_parse_kv_array(c, p->display_versions, DM_RP_MAX_BUILDS, &p->n_display_versions);
        else if (!strcmp(key, "pass_alt_shapes")) ok = j_parse_shapes(c, p->pass_alt_shapes, DM_RP_MAX_PASS_ALT, &parsed_shapes);
        else if (!strcmp(key, "alt_sites")) ok = j_parse_u32_array(c, p->alt_sites, DM_RP_MAX_ALT_SITES, &parsed_alt_sites);
        else if (!strcmp(key, "lr_skip")) ok = j_parse_u32_array(c, p->lr_skip, DM_RP_MAX_LR_SKIP, &parsed_lr_skip);
        else if (!strcmp(key, "alloc_retry")) ok = j_parse_u32_array(c, p->alloc_retry, DM_RP_MAX_ALLOC_LR, &parsed_alloc_retry);
        else if (!strcmp(key, "alloc_wait")) ok = j_parse_u32_array(c, p->alloc_wait, DM_RP_MAX_ALLOC_LR, &parsed_alloc_wait);
        else ok = j_skip_value(c, 0);

        if (!ok) {
            fprintf(stderr, "[RED] runtime_profile: invalid value for key '%s' at offset %zu\n",
                    key, (size_t)(c->p - c->start));
            return 0;
        }
        if (j_consume(c, '}')) break;
        if (!j_consume(c, ',')) {
            fprintf(stderr, "[RED] runtime_profile: expected ',' or '}' after key '%s' at offset %zu\n",
                    key, (size_t)(c->p - c->start));
            return 0;
        }
    }

    // Clamp array counts to parsed array lengths and struct capacities so readers can never over-read
    if (parsed_mods >= 0) p->nmod = parsed_mods;
    else if (p->nmod < 0 || p->nmod > DM_RP_MAX_MODULES) p->nmod = 0;

    if (parsed_shapes >= 0) p->pass_alt_n = parsed_shapes;
    else if (p->pass_alt_n < 0 || p->pass_alt_n > DM_RP_MAX_PASS_ALT) p->pass_alt_n = 0;

    if (parsed_alt_sites >= 0) p->alt_site_n = parsed_alt_sites;
    else if (p->alt_site_n < 0 || p->alt_site_n > DM_RP_MAX_ALT_SITES) p->alt_site_n = 0;

    if (parsed_lr_skip >= 0) p->lr_skip_n = parsed_lr_skip / 2;
    else if (p->lr_skip_n < 0 || p->lr_skip_n > DM_RP_MAX_LR_SKIP / 2) p->lr_skip_n = 0;

    if (parsed_alloc_retry >= 0) p->alloc_retry_n = parsed_alloc_retry;
    else if (p->alloc_retry_n < 0 || p->alloc_retry_n > DM_RP_MAX_ALLOC_LR) p->alloc_retry_n = 0;

    if (parsed_alloc_wait >= 0) p->alloc_wait_n = parsed_alloc_wait;
    else if (p->alloc_wait_n < 0 || p->alloc_wait_n > DM_RP_MAX_ALLOC_LR) p->alloc_wait_n = 0;

    return 1;
}

// Must be called single-threaded before dm_host_preload_start() spawns readers (g_rp is written once prior to publication).
int dm_runtime_profile_load(const char *json_path) {
    if (!json_path || !*json_path) {
        fprintf(stderr, "[RED] runtime_profile: empty path\n");
        return -1;
    }
    FILE *f = fopen(json_path, "rb");
    if (!f) {
        fprintf(stderr, "[RED] runtime_profile: cannot open '%s': %s\n", json_path, strerror(errno));
        return -1;
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        fprintf(stderr, "[RED] runtime_profile: fseek failed on '%s'\n", json_path);
        fclose(f);
        return -1;
    }
    long sz = ftell(f);
    if (sz <= 0 || sz > (4 << 20)) {
        fprintf(stderr, "[RED] runtime_profile: invalid size %ld for '%s'\n", sz, json_path);
        fclose(f);
        return -1;
    }
    if (fseek(f, 0, SEEK_SET) != 0) {
        fprintf(stderr, "[RED] runtime_profile: rewind failed on '%s'\n", json_path);
        fclose(f);
        return -1;
    }

    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) {
        fprintf(stderr, "[RED] runtime_profile: OOM allocating %ld bytes for '%s'\n", sz, json_path);
        fclose(f);
        return -1;
    }
    size_t got = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    if (got != (size_t)sz) {
        fprintf(stderr, "[RED] runtime_profile: short read (%zu/%ld) on '%s'\n", got, sz, json_path);
        free(buf);
        return -1;
    }
    buf[sz] = '\0';

    dm_runtime_profile_t *tmp = (dm_runtime_profile_t *)calloc(1, sizeof *tmp);
    if (!tmp) {
        fprintf(stderr, "[RED] runtime_profile: OOM allocating profile struct\n");
        free(buf);
        return -1;
    }
    rp_init_defaults(tmp);

    jcur_t cur = { buf, buf, buf + sz };
    int ok = rp_parse_root(&cur, tmp);
    if (ok && j_peek(&cur) >= 0) {
        fprintf(stderr, "[RED] runtime_profile: trailing data at offset %zu in '%s'\n",
                (size_t)(cur.p - cur.start), json_path);
        ok = 0;
    }
    free(buf);
    if (!ok) { free(tmp); return -1; }

    g_rp = *tmp;
    free(tmp);
    atomic_store_explicit(&g_rp_inited, 1, memory_order_release);
    atomic_store_explicit(&g_rp_loaded, 1, memory_order_release);
    return 0;
}
