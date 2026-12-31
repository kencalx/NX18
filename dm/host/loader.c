// Multi-module loading (playing the role of Horizon's rtld): mapping, claiming thread slots, gate registration, cross-module relocation, take-over by name, segment permissions.
// The code area (original text and patch area) is set to read-only+execute as soon as it is copied in, and from then on the loader only writes data: on iOS these two blocks must be embedded as is as signed code segments.
#include "dm.h"
#include <TargetConditionals.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#ifdef __APPLE__
#include <dispatch/dispatch.h>
#endif
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include "hle.h"
#include "../gfx/nvn/nvn_fstep.h"   // the state page's target and step unit (FSTEP_UNIT_OFF, nvn_fstep_target_put)
#if TARGET_OS_IPHONE
#include <mach/mach.h>
#endif

module_t *g_mod;
int g_nmod;
// Stable module addresses live in g_mod; lookup order follows activation, including unload/reload.
static module_t **g_loaded; static int g_nloaded, g_mod_capacity;
static pthread_rwlock_t g_modules_mu = PTHREAD_RWLOCK_INITIALIZER;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
enum { KEY_K18, KEY_KTLS, KEY_KTLR, KEY_KGATE, KEY_N };

uint64_t resolve_import(module_t *m, const char *name);
int hle_implements(const char *name);
void gate_register(uint64_t ret_addr, const char *kind, int arg, uint64_t orig);

static pthread_key_t key_value(unsigned i) {
    switch (i) {
    case KEY_K18: return g_key18; case KEY_KTLS: return g_keytls; case KEY_KTLR: return g_keytlr;
    default: return g_keygate;
    }
}
static void create_keys(void) {
    if (pthread_key_create(&g_key18, NULL) || pthread_key_create(&g_keytls, NULL) ||
        pthread_key_create(&g_keytlr, NULL) || pthread_key_create(&g_keygate, NULL)) die("cannot create the host key");
    LOG("key numbers K18=%lu KTLS=%lu KTLR=%lu KGATE=%lu", g_key18, g_keytls, g_keytlr, g_keygate);
}

// K slot check: the pthread TSD layout is fixed, slot = tpidrro_el0 + 8*key
static void tsd_check(void) {
    pthread_setspecific(g_key18, (void *)0x1234);
    uint64_t base; __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(base));
    uint64_t off = *(uint64_t *)(g_mod[0].base + g_mod[0].key_page_off + g_mod[0].key_idx[KEY_K18] * 8);
    if (((uint64_t *)(base & ~7ull))[off / 8] != 0x1234) die("TSD layout mismatch");
    pthread_setspecific(g_key18, 0);
}

#ifndef DT_STRSZ
#define DT_STRSZ 10
#endif
static int mod_span_ok(const module_t *m, uint64_t off, uint64_t len) {
    return m && m->base && off <= m->size && len <= m->size - off;
}
static void build_symhash(module_t *m);
static void parse_dynamic(module_t *m) {
    if (!mod_span_ok(m, 0, 8)) die("%s: module too small for MOD0 header", m->name);
    uint32_t mod0; memcpy(&mod0, m->base + 4, sizeof mod0);
    if ((mod0 & 3) || !mod_span_ok(m, mod0, 8) || memcmp(m->base + mod0, "MOD0", 4)) die("%s: no MOD0", m->name);
    int32_t dyn_rel; memcpy(&dyn_rel, m->base + mod0 + 4, sizeof dyn_rel);
    int64_t dyn_off = (int64_t)mod0 + (int64_t)dyn_rel;
    if (dyn_off < 0 || ((uint64_t)dyn_off & 7) || !mod_span_ok(m, (uint64_t)dyn_off, sizeof(Elf64_Dyn)))
        die("%s: .dynamic out of range", m->name);
    m->dyn = (const Elf64_Dyn *)(m->base + (uint64_t)dyn_off);
    size_t dyn_max = (m->size - (uint64_t)dyn_off) / sizeof(Elf64_Dyn);
    uint64_t sym_off = 0, str_off = 0, str_sz = 0; int has_sym = 0, has_str = 0, has_strsz = 0, term = 0;
    for (size_t i = 0; i < dyn_max; i++) {
        const Elf64_Dyn *d = &m->dyn[i];
        if (!d->d_tag) { term = 1; break; }
        switch (d->d_tag) {
            case DT_SYMTAB: sym_off = d->d_un.d_ptr; has_sym = 1; break;
            case DT_STRTAB: str_off = d->d_un.d_ptr; has_str = 1; break;
            case DT_STRSZ: str_sz = d->d_un.d_val; has_strsz = 1; break;
            case DT_INIT: m->init = d->d_un.d_ptr; break;
            case DT_FINI: m->fini = d->d_un.d_ptr; break;
            case DT_INIT_ARRAY: m->init_array = d->d_un.d_ptr; break;
            case DT_INIT_ARRAYSZ: m->init_arraysz = d->d_un.d_val; break;
        }
    }
    if (!term) die("%s: unterminated .dynamic", m->name);
    if (!has_sym || !has_str || (sym_off & 7) || sym_off > m->size || str_off >= m->size || str_off < sym_off)
        die("%s: invalid DT_SYMTAB / DT_STRTAB", m->name);
    uint64_t nsym64 = (str_off - sym_off) / sizeof(Elf64_Sym);
    if (nsym64 > (1ull << 24)) die("%s: implausible symbol count %llu", m->name, (unsigned long long)nsym64);
    m->symtab = (const Elf64_Sym *)(m->base + sym_off);
    m->strtab = (const char *)(m->base + str_off);
    m->nsym = (unsigned)nsym64;
    uint64_t str_avail = m->size - str_off;
    uint64_t str_lim = (has_strsz && str_sz > 0 && str_sz <= str_avail) ? str_sz : str_avail;
    if (!str_lim) die("%s: empty .dynstr", m->name);
    int tail_nul = m->strtab[str_lim - 1] == '\0';
    for (unsigned i = 1; i < m->nsym; i++) {
        uint32_t noff = m->symtab[i].st_name;
        if (noff >= str_lim || (!tail_nul && !memchr(m->strtab + noff, '\0', (size_t)(str_lim - noff))))
            die("%s: symbol %u name offset %u past .dynstr", m->name, i, noff);
    }
    if (!m->nro) build_symhash(m);
}

static void *module_sym_linear(module_t *m, const char *name) {
    for (unsigned i = 1; i < m->nsym; i++) {
        const Elf64_Sym *s = &m->symtab[i];
        if (s->st_shndx && !strcmp(m->strtab + s->st_name, name)) return m->base + s->st_value;
    }
    return NULL;
}
// Symbol name hash table: inserted in ascending index order, not overwritten if the same name is already there ⇒ lookup results are identical, entry by entry, to a linear scan (the first defined symbol with that name).
// Of the 91–99 ms of ① host loading, relocation + forced take-over took 77–86 ms, mainly because every by-name relocation scanned the symbol tables of two modules linearly
static uint32_t sym_hash(const char *s) { uint32_t h = 2166136261u; while (*s) h = (h ^ (uint8_t)*s++) * 16777619u; return h; }
static void build_symhash(module_t *m) {
    if (m->nsym > (1u << 24)) die("%s: too many symbols (%u)", m->name, m->nsym);
    unsigned cap = 16; while (cap < m->nsym * 2) cap <<= 1;
    m->symh = calloc(cap, sizeof *m->symh);
    if (!m->symh) die("%s: cannot allocate symbol hash (%u)", m->name, cap);
    m->symh_mask = cap - 1;
    for (unsigned i = 1; i < m->nsym; i++) {
        const Elf64_Sym *s = &m->symtab[i]; if (!s->st_shndx) continue;
        const char *nm = m->strtab + s->st_name;
        for (unsigned j = sym_hash(nm) & m->symh_mask;; j = (j + 1) & m->symh_mask) {
            if (!m->symh[j]) { m->symh[j] = i; break; }
            if (!strcmp(m->strtab + m->symtab[m->symh[j]].st_name, nm)) break;   // The same name already exists with a smaller index: keep that one
        }
    }
}
static unsigned long g_symchk_n, g_symchk_bad;
void *module_sym(module_t *m, const char *name) {
    unsigned long nq; (void)nq;
    if (!m->symh) return module_sym_linear(m, name);
    void *r = NULL;
    for (unsigned j = sym_hash(name) & m->symh_mask; m->symh[j]; j = (j + 1) & m->symh_mask) {
        const Elf64_Sym *s = &m->symtab[m->symh[j]];
        if (!strcmp(m->strtab + s->st_name, name)) { r = m->base + s->st_value; break; }
    }
    static int chk = -1; if (chk < 0) chk = getenv("DM_SYMCHECK") != NULL;
    if (chk) { void *l = module_sym_linear(m, name); g_symchk_n++; nq = g_symchk_n;
               if (l != r) { g_symchk_bad++; LOG("[RED] DM_SYMCHECK: %s in %s hash %p ≠ linear %p", name, m->name, r, l); } }
    return r;
}
static void *loaded_sym(const char *name) {   // caller holds g_modules_mu, or is doing startup relocation before guest threads run
    for (int i = 0; i < g_nloaded; i++) { void *p = module_sym(g_loaded[i], name); if (p) return p; }
    return NULL;
}
void *guest_sym(const char *name) {
    pthread_rwlock_rdlock(&g_modules_mu); void *p = loaded_sym(name); pthread_rwlock_unlock(&g_modules_mu);
    return p;
}
// For modules with the patch area before the base (patch_off < 0) addresses in the patch area count too, as for modules whose patch area follows the image (crash reports, the GC pause's "in guest code" test)
typedef struct { uintptr_t lo, hi; int mod_idx; } mod_span_t;
typedef struct mod_span_snap {
    int nspans;
    int nmod;
    struct mod_span_snap *prev;   // keeps retired snapshots immutable & reachable for lock-free / signal-handler readers (no UAF, no LSan leak)
    mod_span_t spans[];
} mod_span_snap_t;
static _Atomic(mod_span_snap_t *) g_mod_snap;
static pthread_mutex_t g_mod_snap_mu = PTHREAD_MUTEX_INITIALIZER;

static int mod_span_cmp(const void *a, const void *b) {
    const mod_span_t *x = a, *y = b;
    if (x->lo != y->lo) return x->lo < y->lo ? -1 : 1;
    if (x->hi != y->hi) return x->hi < y->hi ? -1 : 1;
    return 0;
}
static void mod_spans_rebuild(void) {
    pthread_mutex_lock(&g_mod_snap_mu);
    int nmod = g_nmod, need = nmod * 2;
    mod_span_snap_t *snap = need > 0 ? malloc(sizeof *snap + (size_t)need * sizeof(mod_span_t)) : NULL;
    if (snap) {
        int ns = 0;
        for (int i = 0; i < nmod; i++) {
            const uint8_t *b = g_mod[i].base;
            if (!b) continue;
            if (g_mod[i].size) snap->spans[ns++] = (mod_span_t){ (uintptr_t)b, (uintptr_t)(b + g_mod[i].size), i };
            if (g_mod[i].patch_off < 0 && g_mod[i].patch_len) {
                uintptr_t plo = (uintptr_t)(b + g_mod[i].patch_off);
                snap->spans[ns++] = (mod_span_t){ plo, plo + (uintptr_t)g_mod[i].patch_len, i };
            }
        }
        if (ns > 1) qsort(snap->spans, (size_t)ns, sizeof(mod_span_t), mod_span_cmp);
        snap->nspans = ns;
        snap->nmod = nmod;
        snap->prev = atomic_load_explicit(&g_mod_snap, memory_order_relaxed);
        atomic_store_explicit(&g_mod_snap, snap, memory_order_release);
    }
    pthread_mutex_unlock(&g_mod_snap_mu);
}
#define DM_MODULE_OF_DEFINED 1
module_t *module_of(const void *p) {
    uintptr_t a = (uintptr_t)p;
    const mod_span_snap_t *snap = atomic_load_explicit(&g_mod_snap, memory_order_acquire);
    if (snap && snap->nspans > 0 && snap->nmod == g_nmod) {
        const mod_span_t *sp = snap->spans;
        int lo = 0, hi = snap->nspans;
        while (lo < hi) {
            int mid = lo + (hi - lo) / 2;
            if (a < sp[mid].lo) hi = mid;
            else if (a >= sp[mid].hi) lo = mid + 1;
            else return &g_mod[sp[mid].mod_idx];
        }
        return NULL;
    }
    for (int i = 0; i < g_nmod; i++) {
        const uint8_t *b = g_mod[i].base;
        if ((const uint8_t *)p >= b && (const uint8_t *)p < b + g_mod[i].size) return &g_mod[i];
        if (g_mod[i].patch_off < 0 && (const uint8_t *)p >= b + g_mod[i].patch_off && (const uint8_t *)p < b + g_mod[i].patch_off + g_mod[i].patch_len) return &g_mod[i];
    }
    return NULL;
}

// Whether main imports a symbol whose name starts with prefix (an undefined dynamic symbol: one main calls but another module defines), for behaviour that follows what the game uses
// The NROs count too, loaded or not: main may be only a boot stub that loads the game's code as an NRO (Mario Tennis Fever), and a Source engine game's modules are NROs
int dm_game_imports(const char *prefix) {
    size_t n = strlen(prefix);
    for (int i = 0; i < g_nmod; i++) if (g_mod[i].nro || !strcmp(g_mod[i].name, "main")) {
        module_t *m = &g_mod[i];
        for (unsigned k = 1; k < m->nsym; k++) if (!m->symtab[k].st_shndx && !strncmp(m->strtab + m->symtab[k].st_name, prefix, n)) return 1;
    }
    return 0;
}

// Modules that may hold Nintendo's SDK: sdk first, then subsdk0, subsdk1, ... in numerical order.
// Most games ship an sdk module; some (such as 30XX) ship only subsdk modules with the SDK in subsdk0.
static int subsdk_index(const char *name) {
    if (strncmp(name, "subsdk", 6) || !name[6]) return -1;
    for (const char *p = name + 6; *p; p++) if (*p < '0' || *p > '9') return -1;
    return atoi(name + 6);
}
int dm_sdk_modules(module_t **out, int max) {
    int n = 0;
    for (int i = 0; i < g_nmod && n < max; i++) if (!strcmp(g_mod[i].name, "sdk")) out[n++] = &g_mod[i];
    int first_sub = n;
    for (int i = 0; i < g_nmod && n < max; i++) {
        int idx = subsdk_index(g_mod[i].name);
        if (idx < 0) continue;
        int pos = n++;
        while (pos > first_sub && subsdk_index(out[pos - 1]->name) > idx) { out[pos] = out[pos - 1]; pos--; }
        out[pos] = &g_mod[i];
    }
    return n;
}

// SDK major version, from the version string the SDK's libraries keep in the SDK modules' read-only data ("NintendoSDK_nnSdk-10_4_0"; SDK 12 spells it NintendoSdk_;
// Switch 2 SDKs name a variant first: "NintendoSdk_nnSdk-Generic_20_5_19", Donkey Kong Bananza).
// Behaviour that follows the SDK version is decided by it (the NVN API version, the shared-font layout), not by the game profile. 0 = no SDK module or no version string
int dm_sdk_major(void) {
    static int probed = 0, major = -1;
    if (probed) return major;
    probed = 1;
    module_t *ms[16]; int nms = dm_sdk_modules(ms, 16);
    for (int i = 0; i < nms && major < 0; i++) {
        if (!ms[i]->base || ms[i]->ro_off >= ms[i]->key_page_off || ms[i]->key_page_off > ms[i]->size) continue;
        const char *b = (const char *)ms[i]->base + ms[i]->ro_off, *e = (const char *)ms[i]->base + ms[i]->key_page_off;   // read-only data, data and bss
        for (const char *p = b; (p = memmem(p, (size_t)(e - p), "_nnSdk-", 7)); p += 7) {
            if (p - b < 11 || strncasecmp(p - 11, "NintendoSDK", 11)) continue;
            const char *v = p + 7;
            while (v < e && ((*v >= 'A' && *v <= 'Z') || (*v >= 'a' && *v <= 'z'))) v++;   // a variant name ("Generic") and its '_'
            if (v > p + 7 && v < e && *v == '_') v++;
            if (v < e && *v >= '0' && *v <= '9') { major = atoi(v); LOG("sdk: NintendoSDK nnSdk-%.20s (major %d, in %s)", p + 7, major, ms[i]->name); break; }
        }
    }
    if (!major) LOG("[RED] sdk: no SDK version string in the SDK modules; SDK-dependent behaviour takes the newer SDKs' side");
    return major;
}

// Whether an SDK module was built for the Switch 2 ("Ounce"): its file system access log line names the build spec ("FS_ACCESS: { sdk_version: 20.5.19, spec: Ounce }";
// Switch 1 SDKs say "spec: NX"). The Switch 2's NVN (NVN2) reports another API version (hle_nvn.c nvn_api)
int dm_sdk_ounce(void) {
    static int ounce = -1;
    if (ounce >= 0) return ounce;
    ounce = 0;
    module_t *ms[16]; int nms = dm_sdk_modules(ms, 16);
    for (int i = 0; i < nms && !ounce; i++) {
        if (!ms[i]->base || ms[i]->ro_off >= ms[i]->key_page_off || ms[i]->key_page_off > ms[i]->size) continue;
        const char *b = (const char *)ms[i]->base + ms[i]->ro_off, *e = (const char *)ms[i]->base + ms[i]->key_page_off;
        if (memmem(b, (size_t)(e - b), "spec: Ounce", 11)) ounce = 1;
    }
    if (ounce) LOG("sdk: built for the Switch 2 (spec: Ounce)");
    return ounce;
}

// The constants NVN2's own nvnDeviceGetInteger answers: the driver is compiled into the game's sdk, and its API and GPU code versions move with the SDK (20.5.19: API 231.30, GPU code minor 17;
// 21.4.4: 231.39 and 20). Games check them: Splatoon Raiders requires minor >= 39 and otherwise creates no graphics system (main+0x31b86b0). The driver's switch over the items loads w0 with the
// major first, then jumps through a byte table: mov w0, #231 / adr / adrp + add (the table) / ldrb / add, lsl #2 / br, with cmp wN, #<last item> before it. A case that is a constant is mov w0, #v; b.
// Returns 1 with *out set when item has such a case; 0 for a case that reads something else (most items go through the driver's table lookup or read the GPU's description), or no such switch
int dm_sdk_nvn2_item(unsigned item, int *out) {
    static const uint8_t *table; static const uint32_t *cases, *cases_hi; static unsigned last; static int found = -1;
    if (found < 0) {
        found = 0;
        module_t *ms[16]; int nms = dm_sdk_modules(ms, 16);
        for (int i = 0; i < nms && !found; i++) {
            if (!ms[i]->base || ms[i]->ro_off > ms[i]->size || ms[i]->key_page_off > ms[i]->size || ms[i]->ro_off >= ms[i]->key_page_off) continue;
            const uint32_t *t = (const uint32_t *)ms[i]->base; size_t n = ms[i]->ro_off / 4;
            for (size_t p = 8; p + 9 < n && !found; p++) if (t[p] == 0x52801CE0) {   // mov w0, #231
                const uint8_t *tb = NULL; const uint32_t *adr = NULL; int lim = -1, ldrb = 0, br = 0;
                for (size_t q = p - 8; q <= p + 8; q++) {
                    uint32_t w = t[q];
                    if ((w & 0xFFC0001F) == 0x7100001F) lim = (w >> 10) & 0xFFF;   // cmp wN, #imm
                    else if ((w & 0x9F000000) == 0x90000000 && (t[q + 1] & 0xFFC00000) == 0x91000000) {   // adrp + add
                        int64_t pg = (int64_t)(((w >> 3) & 0x1FFFFC) | ((w >> 29) & 3)); if (pg & 0x100000) pg -= 0x200000;
                        tb = (const uint8_t *)(((uintptr_t)&t[q] & ~(uintptr_t)0xFFF) + (uintptr_t)(pg * 4096) + ((t[q + 1] >> 10) & 0xFFF));
                    } else if ((w & 0x9F000000) == 0x10000000) {   // adr
                        int64_t off = (int64_t)(((w >> 3) & 0x1FFFFC) | ((w >> 29) & 3)); if (off & 0x100000) off -= 0x200000;
                        adr = (const uint32_t *)((const char *)&t[q] + off);
                    } else if ((w & 0xFFE0FC00) == 0x38606800) ldrb = 1;   // ldrb wK, [xT, xI]
                    else if ((w & 0xFFFFFC1F) == 0xD61F0000) br = 1;       // br
                }
                if (!tb || !adr || lim <= 1 || !ldrb || !br) continue;
                const char *ro = (const char *)ms[i]->base + ms[i]->ro_off, *ro_end = (const char *)ms[i]->base + ms[i]->key_page_off;
                if ((const char *)tb < ro || (const char *)tb + lim >= ro_end) continue;
                if (adr < t || adr >= t + n || ((uintptr_t)adr & 3)) continue;
                table = tb; cases = adr; cases_hi = t + n; last = (unsigned)lim; found = 1;
            }
        }
        if (dm_sdk_ounce() && !found) LOG("[RED] sdk: NVN2's nvnDeviceGetInteger switch not found; the device answers the newest versions known");
    }
    if (!found || item > last) return 0;
    size_t step = table[item];
    if (step > (size_t)(cases_hi - cases) || (size_t)(cases_hi - (cases + step)) < 2) return 0;
    const uint32_t *c = cases + step;
    if ((c[0] & 0xFFE0001F) != 0x52800000 || (c[1] & 0xFC000000) != 0x14000000) return 0;   // mov w0, #imm16; b
    *out = (int)((c[0] >> 5) & 0xFFFF);
    return 1;
}

// A module's exported definition of name (not a local one of the same name), or NULL: the symbol itself, for a caller that needs its size. NX 18's own form of
// upstream's module_find_export: a scan of the table, since module_sym's index gives addresses only and this runs once
static const Elf64_Sym *module_find_export(module_t *m, const char *name) {
    for (unsigned i = 1; i < m->nsym; i++) {
        const Elf64_Sym *s = &m->symtab[i];
        if (s->st_shndx && ELF64_ST_BIND(s->st_info) != STB_LOCAL && !strcmp(m->strtab + s->st_name, name)) return s;
    }
    return NULL;
}


// Decode ShowKeyboardArg.workBuf's byte offset from one of the SDK's initial-text helpers (SetInitialText / SetInitialTextUtf8).
// Both functions write initialStringOffset (+0x3c0) and initialStringLength (+0x3c4) through the same ShowKeyboardArg* register,
// then load workBuf with a 64-bit unsigned-offset LDR from that register at an offset >= 0x3c8 (verified across 162 SDK binaries,
// SDK 1.3.1–22.2.8: +0x3e0 on SDK 1, +0x400 on SDK 3–5, +0x4d0 on SDK 6–16, +0x518 on SDK 18–22). Returns 0 if ambiguous or unrecognized.
static size_t swkbd_fn_workbuf_offset(const module_t *m, const Elf64_Sym *s) {
    if (!s || !s->st_shndx || (s->st_value & 3) || s->st_size < 16 || s->st_size > 0x1000 ||
        s->st_value > m->text_end || s->st_size > m->text_end - s->st_value) return 0;
    size_t n = (size_t)(s->st_size / 4);
    int reg_off = -1, reg_len = -1;
    for (size_t i = 0; i < n; i++) {
        uint32_t w; memcpy(&w, m->base + s->st_value + i * 4, sizeof w);
        if ((w & 0xFFC00000u) != 0xB9000000u) continue;   // str wRt, [xRn, #imm]
        int rn = (int)((w >> 5) & 31u);
        if (rn == 31) continue;
        size_t imm = (size_t)((w >> 10) & 0xFFFu) * 4;
        if (imm == 0x3c0) { if (reg_off >= 0 && reg_off != rn) return 0; reg_off = rn; }
        else if (imm == 0x3c4) { if (reg_len >= 0 && reg_len != rn) return 0; reg_len = rn; }
    }
    if (reg_off < 0 || reg_off != reg_len) return 0;
    size_t work_off = 0;
    for (size_t i = 0; i < n; i++) {
        uint32_t w; memcpy(&w, m->base + s->st_value + i * 4, sizeof w);
        if ((w & 0xFFC00000u) != 0xF9400000u) continue;   // ldr xRt, [xRn, #imm]
        if ((int)((w >> 5) & 31u) != reg_off) continue;
        size_t imm = (size_t)((w >> 10) & 0xFFFu) * 8;
        if (imm < 0x3c8 || imm > 0x1000) continue;
        if (work_off && work_off != imm) return 0;
        work_off = imm;
    }
    return work_off;
}

size_t dm_sdk_swkbd_workbuf_offset(void) {
    static const char k_set_u16[] = "_ZN2nn5swkbd14SetInitialTextEPNS0_15ShowKeyboardArgEPKDs";
    static const char k_set_u8[] = "_ZN2nn5swkbd18SetInitialTextUtf8EPNS0_15ShowKeyboardArgEPKc";
    module_t *ms[16]; int nms = dm_sdk_modules(ms, 16);
    for (int i = 0; i < nms; i++) {
        module_t *m = ms[i];
        if (!m->base || !m->symtab || !m->strtab || m->nsym < 2 || !m->text_end) continue;
        const Elf64_Sym *s16 = module_find_export(m, k_set_u16);
        const Elf64_Sym *s8 = module_find_export(m, k_set_u8);
        if (!s16 && !s8) continue;
        size_t o16 = s16 ? swkbd_fn_workbuf_offset(m, s16) : 0;
        size_t o8 = s8 ? swkbd_fn_workbuf_offset(m, s8) : 0;
        if (s16 && s8) return o16 && o16 == o8 ? o16 : 0;
        return o16 ? o16 : o8;
    }
    return 0;
}

// Cross-module symbol resolution: first look for a definition in the loaded modules, and only if not found hand over to HLE / stubs
static uint64_t resolve_sym(module_t *m, const char *name) {
    void *p = loaded_sym(name); if (p) return (uint64_t)p;
    return resolve_import(m, name);
}

static const char k_language_list[] = "_ZN2nn8settings25GetAvailableLanguageCodesEPNS0_12LanguageCodeEi";
static const char k_language_count[] = "_ZN2nn8settings29GetAvailableLanguageCodeCountEv";
// The language list and count exports of these Ounce SDKs only read the SDK's own table (Polish and Thai included), so they stay bound to the guest; an unknown SDK, or one without
// both exports, keeps both host fallbacks (hle_sdk16.c). Known by the SDK's revision stamp in its read-only data (upstream PR #1508; docs/reference/services.md)
static int sdk_has_local_language_list(void) {
    static const char prefix[] = "FS_ACCESS: { sdk_version: ";
    static const char *const reviewed[] = {
        "20.5.19, spec: Ounce }", "20.5.25, spec: Ounce }", "21.4.0, spec: Ounce }",
        "21.4.1, spec: Ounce }", "22.2.8, spec: Ounce }", "22.2.10, spec: Ounce }",
    };
    module_t *ms[16]; int nms = dm_sdk_modules(ms, 16);
    for (int i = 0; i < nms; i++) {
        module_t *m = ms[i];
        if (m->ro_off >= m->data_off || m->data_off > m->size ||
            !module_sym(m, k_language_list) || !module_sym(m, k_language_count)) continue;
        const uint8_t *p = m->base + m->ro_off, *end = m->base + m->data_off;
        while ((p = memmem(p, (size_t)(end - p), prefix, sizeof prefix - 1))) {
            p += sizeof prefix - 1;
            for (size_t j = 0; j < sizeof reviewed / sizeof *reviewed; j++) {
                size_t len = strlen(reviewed[j]);
                if ((size_t)(end - p) >= len && !memcmp(p, reviewed[j], len)) return 1;
            }
        }
    }
    return 0;
}

// Forced take-over table (hle.h HLE_FORCE, the __DATA,swforce section): a hit overrides the definition inside the module
static const hle_force_ent *g_force; static unsigned g_nforce; static unsigned *g_force_hits;
static unsigned *g_fidx, g_fmask;   // name hash over the table: force_lookup runs for every named relocation, and each lookup used to strcmp its way through all 722 entries (the swhle table's scan is hashed the same way, hle.c)
static const unsigned k_force_disabled = UINT_MAX;   // g_force_hits: an entry left to the guest's own definition (sdk_has_local_language_list, DM_GAME_LOG/DM_DIAG, DM_PREPO_CUT=0)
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
static int force_skip_entry(const char *name, int native_language_list, int game_log, int prepo_cut) {
    if (native_language_list && (!strcmp(name, k_language_list) || !strcmp(name, k_language_count)))
        return 1;
    if (game_log) {
        static const char *const k_diag_lm[] = {
            "_ZN2nn4diag6detail7LogImplERKNS0_11LogMetaDataEPKcz",
            "_ZN2nn4diag6detail8VLogImplERKNS0_11LogMetaDataEPKcSt9__va_list",
            "_ZN2nn4diag6detail8VLogImplERKNS0_11LogMetaDataEPKcRSt9__va_list",
            "_ZN2nn4diag6detail18CallAllLogObserverERKNS0_11LogMetaDataERKNS0_7LogBodyE",
            "_ZN2nn2lm6detail20LogPacketTransmitter11PushTextLogEPKcm",
            "_ZN2nn2lm6detail24LogPacketTransmitterBase5FlushEb",
        };
        for (size_t k = 0; k < sizeof k_diag_lm / sizeof *k_diag_lm; k++)
            if (!strcmp(name, k_diag_lm[k])) return 1;
    }
    if (!prepo_cut) {
        static const char *const k_prepo_ser[] = {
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
        for (size_t k = 0; k < sizeof k_prepo_ser / sizeof *k_prepo_ser; k++)
            if (!strcmp(name, k_prepo_ser[k])) return 1;
    }
    return 0;
}
static void force_init(void) {
    unsigned long sz; g_force = (const hle_force_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &sz);
    g_nforce = g_force ? (unsigned)(sz / sizeof *g_force) : 0;
    g_force_hits = calloc(g_nforce + 1, sizeof *g_force_hits);
    unsigned cap = 16; while (cap < g_nforce * 2) cap <<= 1;
    g_fidx = calloc(cap, sizeof *g_fidx); g_fmask = cap - 1;
    int native_language_list = sdk_has_local_language_list();
    int game_log = loader_game_log_on();
    int prepo_cut = loader_prepo_cut_on();
    for (unsigned i = 0; i < g_nforce; i++) {   // insertion doubles as the duplicate check (a wrong list must still fail loudly, at once)
        if (force_skip_entry(g_force[i].name, native_language_list, game_log, prepo_cut))
            g_force_hits[i] = k_force_disabled;
        for (unsigned j = sym_hash(g_force[i].name) & g_fmask;; j = (j + 1) & g_fmask) {
            if (!g_fidx[j]) { g_fidx[j] = i + 1; break; }
            if (!strcmp(g_force[g_fidx[j] - 1].name, g_force[i].name)) die("duplicate entry in the forced takeover list: %s", g_force[i].name);
        }
    }
    if (native_language_list) LOG("force: the sdk's own language list and count are kept (a reviewed Ounce SDK; Polish and Thai included)");
    if (game_log) LOG("force: guest nn::diag / nn::lm log formatting kept active (DM_GAME_LOG / DM_DIAG)");
    if (!prepo_cut) LOG("force: guest nn::prepo PlayReport serialization kept active (DM_PREPO_CUT=0)");
    for (unsigned i = 0; i < g_nforce; i++)   // an alias binds to the guest's definition: a target the host takes over would bypass that take-over
        if (g_force[i].to)
            for (unsigned j = sym_hash(g_force[i].to) & g_fmask; g_fidx[j]; j = (j + 1) & g_fmask)
                if (g_force_hits[g_fidx[j] - 1] != k_force_disabled && !strcmp(g_force[g_fidx[j] - 1].name, g_force[i].to))
                    die("forced alias %s: its target %s is itself taken over", g_force[i].name, g_force[i].to);
}
static void *force_lookup(const char *name) {
    if (!g_fmask) return NULL;
    for (unsigned j = sym_hash(name) & g_fmask; g_fidx[j]; j = (j + 1) & g_fmask) {
        unsigned i = g_fidx[j] - 1;
        if (!strcmp(g_force[i].name, name)) {
            if (g_force_hits[i] == k_force_disabled) return NULL;   // left to the guest's own definition: normal symbol resolution binds it
            if (g_force[i].to) {   // a guest alias (hle.h HLE_FORCE_ALIAS); the caller holds g_modules_mu or is relocating at startup, as for resolve_sym
                void *p = loaded_sym(g_force[i].to);
                if (!g_force_hits[i]++) {
                    if (!p) LOG("[RED] forced alias %s: no loaded module defines %s; bound without the alias", name, g_force[i].to);
                    else if (g_flag.imports) LOG("force %s -> %s  (%s)", name, g_force[i].to, g_force[i].why);
                }
                void *hlecount_wrap(const char *, const char *, void *); return p ? hlecount_wrap("ALIAS", name, p) : NULL;
            }
            if (!g_force_hits[i]++ && g_flag.imports) LOG("force %s  (%s)", name, g_force[i].why);
            void *hlecount_wrap(const char *, const char *, void *); return hlecount_wrap("FORCE", name, g_force[i].fn);   // A counting stub when DM_HLECOUNT is set
        }
    }
    return NULL;
}
// Generic host: the list serves several games, so entries a game does not reference are only noted; with DM_FORCE_STRICT=1 it still fails loudly (for checking a mistyped list)
static void force_check(void) {
    unsigned unused = 0, disabled = 0; int strict = getenv("DM_FORCE_STRICT") != NULL;
    for (unsigned i = 0; i < g_nforce; i++)
        if (g_force_hits[i] == k_force_disabled) disabled++;
        else if (!g_force_hits[i]) { if (strict || g_flag.imports) LOG("forced takeover entry with no reference at all: %s", g_force[i].name); unused++; }
    if (unused && strict) die("forced takeover list is wrong");
    LOG("force: %u entries hit, %u not referenced by this game", g_nforce - unused - disabled, unused);
}

// Read the rewriter table header (segment boundaries, slot numbers); any row beyond the header means an old-format build output (code modified at load time), which is rejected
static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int parse_hex_bytes(const char *s, uint8_t *out, size_t n) {
    for (size_t k = 0; k < n; k++) {
        int hi = hex_nibble(s[2 * k]), lo = hex_nibble(s[2 * k + 1]);
        if (hi < 0 || lo < 0) return 0;
        out[k] = (uint8_t)((hi << 4) | lo);
    }
    return 1;
}

static void read_layout(module_t *m, const char *dir) {
    char path[1024]; snprintf(path, sizeof path, "%s/%s.fixups.tsv", dir, m->name);
    FILE *f = fopen(path, "r");
    if (!f) die("open %s", path);
    static const char *kn[KEY_N] = {"K18", "KTLS", "KTLR", "KGATE"};
    char line[256], key[96]; unsigned long v; unsigned seen = 0;
    while (fgets(line, sizeof line, f)) {
        if (sscanf(line, "# %95s %lx", key, &v) != 2) die("%s: the output comes from an old rewriter; rewrite the modules again with dm/tools/patch_nso.py", path);
        if (!strcmp(key, "PATCH_OFF")) {
            errno = 0; char *end = NULL;
            long long po = strtoll(line + 2 + strlen(key), &end, 16);
            if (errno == ERANGE || end == line + 2 + strlen(key) || po == INT64_MIN) die("%s: bad PATCH_OFF row: %s", path, line);
            m->patch_off = po;   // may be negative (patch area before the base)
        }
        else if (!strcmp(key, "IMAGE_SIZE")) m->image_size = v;
        else if (!strcmp(key, "FILE_IMAGE_LEN")) m->file_image_len = v;
        else if (!strcmp(key, "BACK_OFF")) m->back_off = v;
        else if (!strcmp(key, "BACK_LEN")) m->back_len = v;
        else if (!strcmp(key, "KEY_PAGE_OFF")) m->key_page_off = v;
        else if (!strcmp(key, "KEY_PAGE_SIZE")) m->key_page_size = v;
        else if (!strcmp(key, "TEXT_END")) m->text_end = v;
        else if (!strcmp(key, "RO_OFF")) m->ro_off = v;
        else if (!strcmp(key, "DATA_OFF")) m->data_off = v;
        else if (!strcmp(key, "FPS_STATE_OFF")) m->fps_state_off = v;
        else if (!strcmp(key, "SWITCH_STATE_OFF")) m->switch_state_off = v;   // a switch page: game switches and the interval floor of a main without a frame step (patch_nso.py SW_WANT)
        else if (!strcmp(key, "INTERVAL_FLOOR")) m->interval_floor = (uint32_t)v;   // the interval floor's word in the state or switch page (patch_nso.py "Interval floor"; hle_nvn.c)
        else if (!strcmp(key, "RENDER_SCALE")) m->render_scale_max = (uint32_t)v;
        else if (!strcmp(key, "STEP_MAX")) m->step_max = (uint32_t)v;
        else if (!strcmp(key, "FRAME_STEP_120")) m->fstep_t120 = v != 0;
        else if (!strcmp(key, "LIVE_SCALE")) m->live_scale = (uint32_t)v;
        else if (!strcmp(key, "CAMERA_ASPECT")) m->camera_aspect = (uint32_t)v;
        else if (!strcmp(key, "UE_MALLOC_VT")) m->ue_malloc_vt = v;
        else if (!strcmp(key, "UE_MALLOC_SLOT")) m->ue_malloc_slot = (unsigned)v;
        else if (!strcmp(key, "FPS_TARGET_PTR")) m->fps_target_ptr = v;
        else if (!strcmp(key, "FPS_TARGET_FIELD")) m->fps_target_field = (uint32_t)v;
        else if (!strcmp(key, "FPS_TARGET_F32")) m->fps_target_f32 = v == 1;
        else if (!strcmp(key, "FPS_TARGET_COPIES")) m->fps_target_copies = (v >= 1 && v <= 4) ? (uint8_t)v : 0;
        else if (!strcmp(key, "FPS_LOW_RATE_FLAG")) m->fps_low_rate_flag = v;
        else if (!strcmp(key, "FPS_MODE_U8")) m->fps_mode_u8 = v;
        else if (!strcmp(key, "FPS_MODE_I32")) m->fps_mode_i32 = v;
        else if (!strcmp(key, "FROMSOFT_FLIPPER_TABLE")) m->fromsoft_flipper_table = v;
        else if (!strcmp(key, "FROMSOFT_FLIPPER_COUNT")) m->fromsoft_flipper_count = (uint32_t)v;
        else if (!strcmp(key, "LIQUID_RENDER_PERIOD")) m->liquid_render_period = v;
        else if (!strcmp(key, "CRY_MAXFPS")) m->cry_maxfps = v;
        else if (!strcmp(key, "CRY_RENDER_PERIOD")) m->cry_render_period = v;
        else if (!strcmp(key, "ALIAS_CUT")) {
            char ob[40], nb[40]; size_t n;
            if (m->n_alias_cut == (int)(sizeof m->alias_cut / sizeof *m->alias_cut) || sscanf(line, "# %*s %*s %39s %39s", ob, nb) != 2 || (n = strlen(ob)) != strlen(nb) || !n || n % 2 || n > 32)
                die("%s: bad ALIAS_CUT row: %s", path, line);
            m->alias_cut[m->n_alias_cut].off = v; m->alias_cut[m->n_alias_cut].len = (uint8_t)(n / 2);
            if (!parse_hex_bytes(ob, m->alias_cut[m->n_alias_cut].orig, n / 2) || !parse_hex_bytes(nb, m->alias_cut[m->n_alias_cut].cut, n / 2))
                die("%s: bad ALIAS_CUT hex: %s", path, line);
            m->n_alias_cut++;
        }
        else if (!strcmp(key, "UE_FIXED_RATE_PTR")) m->ue_fixed_ptr = v;
        else if (!strcmp(key, "UE_FIXED_RATE_FIELD")) m->ue_fixed_field = (uint32_t)v;
        else if (!strcmp(key, "UE_FIXED_RATE_FLAG")) m->ue_fixed_flag = (uint32_t)v;
        else if (!strcmp(key, "UNITY_TARGET_FPS")) m->unity_target_fps = v;
        else if (!strcmp(key, "UNITY_NVN_COUNT")) m->unity_nvn_count = (uint32_t)v;
        else if (!strcmp(key, "UNITY_NVN_PERIOD")) m->unity_nvn_period = (uint32_t)v;
        else if (!strcmp(key, "UNITY_NVN_SINGLE_VBLANK")) m->unity_nvn_single_vblank = v != 0;
        else if (!strcmp(key, "UNITY_QS_PTR")) m->unity_qs_ptr = v;
        else if (!strcmp(key, "UNITY_QS_IDX")) m->unity_qs_idx = (uint32_t)v;
        else if (!strcmp(key, "UNITY_QS_ARR")) m->unity_qs_arr = (uint32_t)v;
        else if (!strcmp(key, "UNITY_QS_SIZE")) m->unity_qs_size = (uint32_t)v;
        else if (!strcmp(key, "UNITY_QS_VSYNC")) m->unity_qs_vsync = (uint32_t)v;
        else if (!strncmp(key, "UE_CVAR:", 8)) {
            if (m->n_ue_cvar == (int)(sizeof m->ue_cvar / sizeof *m->ue_cvar) || strlen(key + 8) >= sizeof m->ue_cvar[0].name) die("%s: too many Unreal console variables, or too long a name: %s", path, key);
            strcpy(m->ue_cvar[m->n_ue_cvar].name, key + 8); m->ue_cvar[m->n_ue_cvar++].off = v;
        }
        else if (!strncmp(key, "ENV:", 4)) {   // ENV:<name>:<default>:<lo>:<hi> <state offset>: a game's own switch its frame step stubs read (patch_nso.py ctx.env)
            if (m->n_state_env == (int)(sizeof m->state_env / sizeof *m->state_env)) die("%s: too many game switches: %s", path, key);
            char *c = strchr(key + 4, ':'); unsigned d, lo, hi; int n = 0;
            if (!c || c - (key + 4) >= (long)sizeof m->state_env[0].name || sscanf(c, ":%u:%u:%u%n", &d, &lo, &hi, &n) != 3 || c[n] || v % 4 || v < 0x100 || v > 0x3ffc)
                die("%s: bad game switch row: %s", path, key);
            memcpy(m->state_env[m->n_state_env].name, key + 4, (size_t)(c - (key + 4))); m->state_env[m->n_state_env].name[c - (key + 4)] = 0;
            m->state_env[m->n_state_env].off = (uint32_t)v; m->state_env[m->n_state_env].def = d; m->state_env[m->n_state_env].lo = lo; m->state_env[m->n_state_env++].hi = hi;
        }
        else if (!strcmp(key, "BUILD_ID")) sscanf(line, "# %*s %32s", m->build_id);
        else for (int k = 0; k < KEY_N; k++) {
            size_t n = strlen(kn[k]);
            if (!strncmp(key, "KEY_", 4) && !strncmp(key + 4, kn[k], n) && !strcmp(key + 4 + n, "_IDX")) {
                const char *sep = strrchr(line, '\t');
                if (!sep) sep = strrchr(line, ' ');
                if (!sep) die("%s: bad %s row: %s", path, key, line);
                char *end = NULL; unsigned long idx = strtoul(sep + 1, &end, 10);
                if (end == sep + 1 || idx >= 0x4000 / sizeof(uint64_t)) die("%s: bad %s index: %s", path, key, line);
                m->key_idx[k] = (unsigned)idx; seen |= 1u << k;
            }
        }
    }
    fclose(f);
    if (!m->patch_off || m->key_page_off % 0x4000 || m->key_page_size != 0x4000 || seen != (1u << KEY_N) - 1)
        die("%s: the output comes from an old rewriter; rewrite the modules again with dm/tools/patch_nso.py", path);
    if (m->patch_off < 0 && (!m->image_size || !m->file_image_len || m->file_image_len % 0x4000 || m->file_image_len > m->image_size || m->patch_off % 0x4000 ||
                             m->key_page_off > m->image_size || m->key_page_size > m->image_size - m->key_page_off))
        die("%s: patch area before the base, but IMAGE_SIZE / FILE_IMAGE_LEN missing or wrong", path);
    if ((m->back_off || m->back_len) && (m->patch_off >= 0 || !m->back_len || m->back_off % 0x4000 || m->back_len % 0x4000 || m->back_off < m->key_page_off + m->key_page_size ||
                                         m->back_off > m->image_size || m->back_len != m->image_size - m->back_off))
        die("%s: back patch area, but BACK_OFF / BACK_LEN missing or wrong", path);
}

// Frame step state (the page after the key page, read-write; layout in patch_nso.py FRAME_STEP): the rewriter's stubs step the game by the host's whole vsyncs capped at this
// target, 0 = the game's own interval logic. The profile's fps_target, overridden by DM_FPS_TARGET (0, 30 or 60; 40 for a stub that takes ticks of 1/120 s, FRAME_STEP_120,
// upstream 5fc927d5e); the graphics layer decides the steps and paces presents (hle_nvn.c fstep_tick)
uint8_t *dm_fps_state;
int dm_fps_step_max;   // the largest step the stubs give the game (STEP_MAX in its fixups table; 0 = FSTEP_MAX): the frame step holds frames and pays back within it (hle_nvn.c; upstream 1e3fd031)
static const char *g_fps_mod;   // the module holding the state page (for the log)
static int g_fstep_t120;        // the frame step stub takes ticks of 1/120 s (the FRAME_STEP_120 capability): the page's unit (+0x38) is 120, and 40 fps is taken
// The page a game's own switches live in (ENV rows): the frame step state page, or the switch page of a main without a frame step (SWITCH_STATE_OFF in its fixups table: the
// interval floor's word and the switches of STUBS that asked for one). The host never reads a switch page as a frame step's: dm_fps_state stays NULL there
static uint8_t *g_env_page;
_Atomic(uint32_t *) dm_interval_floor;   // the interval floor's word (INTERVAL_FLOOR: patch_nso.py "Interval floor"), which hle_nvn.c interval_floor_tick writes; NULL: none
static float g_render_scale_max = 1.0f;
static int g_render_scale_stub;   // the game's build has a render-scale stub that reads state +0x10 (every frame in Breath of the Wild and Tears of the Kingdom, once at layer creation in Hades II): hle_nvn.c scale_lever
int dm_render_scale_stub(void) { return g_render_scale_stub; }   // the render-scale stub's largest scale (RENDER_SCALE in its fixups table; 1 for a stub that only lowers the game's size)
// The build's render-scale stubs also read the host's live factor at state +0x14 (LIVE_SCALE in its fixups table: Breath of the Wild's and Tears of the Kingdom's since the
// heat ladder's step 4): the heat ladder's resolution rungs and the GPU clock rescue set it there (hle_nvn.c scale_set), the player's Render scale staying at +0x10
static int g_live_scale_stub;
int dm_live_scale_stub(void) { return g_live_scale_stub; }
// Ultrawide's camera (the CAMERA_ASPECT capability: Breath of the Wild 1.9.0's and Tears of the Kingdom 1.4.3's camera stubs, their patches.py): with Ultrawide on, on a
// screen wider than 16:9, the game's camera draws the screen's ratio into its 16:9 picture, and the front end's Stretch (front_ios.m startGame) widens that picture back over
// the screen, so the world shows more at the sides at its own proportions. State +0x64 float: the ratio the host asks for (0: the game's own), written when the game starts;
// +0x68 float: the ratio the camera stub last wrote, stored by the guest after the projection's store with release order. dm_game_aspect reads +0x68, never +0x64, so the
// HUD squeeze (nvn_mtl.m aspect_ui) begins only once the camera really draws wider. Only the builds whose stubs were checked publish anything.
// Adapted from ComicBit/nxnative eb9a42ba4 / a2f038d3f (MIT)
static _Atomic(uint8_t *) g_cam_state;   // the state page, for a build with the camera stubs; NULL: none
static float g_cam_screen;               // the screen's width / height the iOS front end gave for Native / Ultrawide (dm_camera_aspect_screen); 0: none
void dm_camera_aspect_screen(float r) { g_cam_screen = isfinite(r) && r > 0 ? r : 0; }
int dm_has_camera_aspect(void) { return atomic_load_explicit(&g_cam_state, memory_order_acquire) != NULL; }
float dm_game_aspect(void) {
    uint8_t *st = atomic_load_explicit(&g_cam_state, memory_order_acquire);
    if (!st) return 0;
    uint32_t bits = atomic_load_explicit((_Atomic uint32_t *)(void *)(st + 0x68), memory_order_acquire); float r; memcpy(&r, &bits, sizeof r);
    return isfinite(r) && r > 16.0f / 9.0f * 1.001f && r <= 8.0f ? r : 0;
}
// A game's own switches its stubs read (patches.py ctx.env, ENV:<name>:<default>:<lo>:<hi> rows in the fixups table: Breath of the Wild 1.9.0's DM_BOTW_*, Tears of the Kingdom
// 1.4.3's DM_TOTK_SHADOW_BLUR and DM_TOTK_POSTFX, Ocarina of Time v131072's DM_OOT_PRESENT_NOWAIT): a u32 at state +off each. Written with its default when the page is installed,
// so a stub never reads a zero it was not given; from the environment when the game starts (dm_fps_state_apply: 0 or lo..hi; unset or empty, the value a preset clears a switch
// to: the default; anything else a red line, the default kept), one "game switches" line; and again about once a second from the present (dm_state_env_tick), so a preset picked
// in the in-game menu (launcher.json preset_env) applies while the game runs: a change logs a line, a bad value then keeps the word as it is (its red line was at the start or
// comes once). The environment is read under the in-game menu's lock (front.h front_env_copy; hle_fctl.c has the plain getenv one for builds without a front end)
int front_env_copy(const char *name, char *out, size_t cap);
static module_t *g_env_mod;
static uint32_t g_env_warned;
// Auxiliary switch pages for non-main modules (sdk, subsdk0..9, NROs) that carry SWITCH_STATE_OFF + ENV rows
// without disturbing main's g_env_mod / g_env_page or dm_fps_state.
enum { AUX_ENV_MAX = 24 };
static struct { module_t *mod; uint8_t *page; uint32_t warned; } g_aux_env[AUX_ENV_MAX];
static _Atomic unsigned g_aux_env_n;
static pthread_mutex_t g_aux_env_mu = PTHREAD_MUTEX_INITIALIZER;
enum { ENV_INSTALL, ENV_START, ENV_TICK };
static void state_env_apply_one(module_t *mod, uint8_t *page, uint32_t *warned, int how) {
    if (!mod || !page) return;
    char note[512]; size_t o = 0; note[0] = 0;
    for (int k = 0; k < mod->n_state_env; k++) {
        const __typeof__(mod->state_env[0]) *r = &mod->state_env[k];
        uint32_t *at = (uint32_t *)(void *)(page + r->off), val = r->def;
        char e[24] = ""; int set = how != ENV_INSTALL && front_env_copy(r->name, e, sizeof e) && *e;
        if (set) {
            char *end; unsigned long x = strtoul(e, &end, 10);
            if (end != e && !*end && (!x || (x >= r->lo && x <= r->hi))) val = (uint32_t)x;
            else {   // not 0 or lo..hi: at the start the default, in game the word as it is, with one red line (not one a second)
                uint32_t keep = how == ENV_TICK ? __atomic_load_n(at, __ATOMIC_RELAXED) : r->def;
                if (how != ENV_TICK || !(*warned >> k & 1)) {
                    if (r->lo == r->hi) LOG("[RED] %s=%s: must be 0 or %u; keeping %u", r->name, e, r->lo, keep);
                    else LOG("[RED] %s=%s: must be 0 or %u to %u; keeping %u", r->name, e, r->lo, r->hi, keep);
                    if (how == ENV_TICK) *warned |= 1u << k;
                }
                if (how == ENV_TICK) continue;
                set = 0;
            }
        }
        if (how == ENV_TICK) {
            if (__atomic_load_n(at, __ATOMIC_RELAXED) == val) continue;
            __atomic_store_n(at, val, __ATOMIC_RELAXED);
            LOG("%s: game switch %s=%u%s (in game)", mod->name, r->name, val, set ? "" : " (default)");
            continue;
        }
        __atomic_store_n(at, val, __ATOMIC_RELAXED);
        if (how == ENV_START && o < sizeof note - 64) o += (size_t)snprintf(note + o, sizeof note - o, " %s=%u%s", r->name, val, set ? "" : " (default)");
    }
    if (how == ENV_START && mod->n_state_env) LOG("%s: game switches%s", mod->name, note);
}
static void state_env_apply(int how) {
    state_env_apply_one(g_env_mod, g_env_page, &g_env_warned, how);
    if (atomic_load_explicit(&g_aux_env_n, memory_order_acquire)) {
        pthread_mutex_lock(&g_aux_env_mu);
        unsigned n = atomic_load_explicit(&g_aux_env_n, memory_order_relaxed);
        for (unsigned i = 0; i < n; i++)
            state_env_apply_one(g_aux_env[i].mod, g_aux_env[i].page, &g_aux_env[i].warned, how);
        pthread_mutex_unlock(&g_aux_env_mu);
    }
}
static void aux_env_remove(const module_t *m) {
    if (!m || !atomic_load_explicit(&g_aux_env_n, memory_order_acquire)) return;
    pthread_mutex_lock(&g_aux_env_mu);
    unsigned n = atomic_load_explicit(&g_aux_env_n, memory_order_relaxed);
    for (unsigned i = 0; i < n; i++) {
        if (g_aux_env[i].mod == m) {
            if (i + 1 < n)
                memmove(&g_aux_env[i], &g_aux_env[i + 1], (size_t)(n - i - 1) * sizeof g_aux_env[0]);
            atomic_store_explicit(&g_aux_env_n, n - 1, memory_order_release);
            break;
        }
    }
    pthread_mutex_unlock(&g_aux_env_mu);
}
void dm_state_env_tick(uint64_t presents) {
    if (presents % 60 != 0) return;
    if ((g_env_mod && g_env_mod->n_state_env) || atomic_load_explicit(&g_aux_env_n, memory_order_acquire))
        state_env_apply(ENV_TICK);
}
static void install_fps_state(module_t *m) {
    if ((m->fps_state_off & 3) || m->fps_state_off < m->key_page_off + m->key_page_size || !mod_span_ok(m, m->fps_state_off, 0x100))
        die("%s: frame step state page out of range", m->name);
    dm_fps_state = m->base + m->fps_state_off; g_fps_mod = m->name; dm_fps_step_max = (int)m->step_max; g_fstep_t120 = m->fstep_t120;
    for (int k = 0; k < m->n_state_env; k++)
        if (m->state_env[k].off > m->size - m->fps_state_off || m->size - m->fps_state_off - m->state_env[k].off < 4)
            die("%s: game switch %s past the state page", m->name, m->state_env[k].name);
    g_env_page = dm_fps_state; g_env_mod = m; g_env_warned = 0; state_env_apply_one(m, dm_fps_state, &g_env_warned, ENV_INSTALL);
    if (m->camera_aspect && !strcmp(m->name, "main")) {
        if (!mod_span_ok(m, m->fps_state_off, 0x6c)) die("%s: frame step state page too small for the camera aspect", m->name);
        atomic_store_explicit(&g_cam_state, dm_fps_state, memory_order_release);
    }
    if (m->render_scale_max > 1) g_render_scale_max = (float)m->render_scale_max;
    if (m->render_scale_max) g_render_scale_stub = 1;
    if (m->render_scale_max && m->live_scale) g_live_scale_stub = 1;
}
// Native aspect camera: the screen's ratio while Picture -> Native (or legacy Ultrawide) is on and no taller Picture shape (DM_SCREEN_ASPECT) is active.
// Supports both wider screens (> 16:9, Hor+, e.g. iPhone 19.5:9) and taller screens (1.3..16:9, Vert+, e.g. iPhone Duo 1.43:1 or iPad 4:3).
static void cam_aspect_apply(void) {
    uint8_t *cam = atomic_load_explicit(&g_cam_state, memory_order_relaxed);
    if (!cam) return;
    const char *uw = getenv("DM_MOD_ULTRAWIDE"), *sa = getenv("DM_SCREEN_ASPECT");
    int active = uw && !strcmp(uw, "1") && (!sa || !*sa || !strcmp(sa, "0") || !strcmp(sa, "auto"));
    int valid_ratio = (g_cam_screen > 16.0f / 9.0f * 1.001f && g_cam_screen <= 8.0f) || (g_cam_screen >= 1.3f && g_cam_screen < 16.0f / 9.0f * 0.999f);
    float want = active && valid_ratio ? g_cam_screen : 0;
    uint32_t bits; memcpy(&bits, &want, sizeof bits);
    atomic_store_explicit((_Atomic uint32_t *)(void *)(cam + 0x64), bits, memory_order_release);
    if (want > 0) LOG("%s: Native aspect: the game's camera draws %.3f:1 into its 16:9 picture, stretched over the screen%s", g_fps_mod, want, want > 16.0f / 9.0f ? "; the HUD keeps its shape" : "");
}
// The settings in the state page, written when the game starts (main.c, after host loading): on iOS the loading runs at app launch, before the launcher has set DM_FPS_TARGET and
// DM_RENDER_SCALE (Launcher.swift), and nothing reads the page before the game runs
void dm_fps_state_apply(void) {
    if (!dm_fps_state) {   // a switch page: its game switches and camera aspect only
        // no render-scale stub to read DM_RENDER_SCALE: say so, where it was set silently for nothing (GitHub issue #2: Splatoon Raiders with DM_RENDER_SCALE=0.75)
        const char *rs = getenv("DM_RENDER_SCALE");
        if (rs && strcmp(rs, "1") && strcmp(rs, "1.0")) LOG("[RED] DM_RENDER_SCALE=%s: this game has no render-scale stub (only games whose profile patches one, such as Tears of the Kingdom), so it renders at its own size; the GPU headroom and heat levers still lower a game's own dynamic resolution", rs);
        cam_aspect_apply();
        state_env_apply(ENV_START); return;
    }
    const char *e = getenv("DM_FPS_TARGET"); int t = e ? atoi(e) : DM_GAME_FPS_TARGET;
    // The step's unit, before the target: 120 (ticks of 1/120 s) for a stub that takes them, fixed for the run (nvn_fstep.h FSTEP_UNIT_OFF); 0 = vsyncs of 1/60 s
    uint32_t unit = g_fstep_t120 ? 120 : 0; __atomic_store_n((uint32_t *)(dm_fps_state + FSTEP_UNIT_OFF), unit, __ATOMIC_RELAXED);
    if (t == 40 && !g_fstep_t120) { LOG("[RED] DM_FPS_TARGET=40: this build's frame step takes whole vsyncs of 1/60 s only (no FRAME_STEP_120 stub), so 25 ms frames cannot be stepped; using 30"); t = 30; }
    if (t != 0 && t != 30 && t != 40 && t != 60) { LOG("[RED] DM_FPS_TARGET=%s: must be 0, 30%s or 60; using the game's own frame step", e, g_fstep_t120 ? ", 40" : ""); t = 0; }
    nvn_fstep_target_put(dm_fps_state, (float)t);
    // Render scale of the 3D views (the stubs at Tears of the Kingdom's main+0xd5cc0, Breath of the Wild's main+0x1266880, Hades II's render size): 1.0 keeps the game's own size
    // and dynamic resolution; another factor fixes the size at that fraction (DM_RENDER_SCALE, 0.5 to the stub's largest scale: 1.0, or above for a stub that also raises it,
    // Hades II's 3.0). Independent of the frame step: written at target 0 too
    const char *rs = getenv("DM_RENDER_SCALE"); float sc = 1.0f, hi = g_render_scale_max;
    if (rs) { char *end; sc = strtof(rs, &end); if (end == rs || *end || !(sc >= 0.5f && sc <= hi)) { LOG("[RED] DM_RENDER_SCALE=%s: must be 0.5 to %.1f; keeping the game's size", rs, hi); sc = 1.0f; } else LOG("%s: 3D views rendered at %.2f of the game's size (DM_RENDER_SCALE)", g_fps_mod, sc); }
    memcpy(dm_fps_state + 0x10, &sc, sizeof sc);
    // The game's own dynamic resolution, for builds whose stubs read it (the DYNAMIC_RESOLUTION capability of a frame step stub: Ocarina of Time's level function): 1 lets it
    // run, 0 (the default) holds full resolution. Builds without such a stub ignore the field
    const char *dr = getenv("DM_DYNAMIC_RESOLUTION"); uint32_t dyn = dr && !strcmp(dr, "1");
    if (dr && strcmp(dr, "0") && strcmp(dr, "1")) LOG("[RED] DM_DYNAMIC_RESOLUTION=%s: must be 0 or 1; keeping full resolution", dr);
    memcpy(dm_fps_state + 0x40, &dyn, sizeof dyn);
    // Screen shape: DM_SCREEN_ASPECT, the screen's width / height between 1.3 and 1.77, makes the builds with screen-shape stubs
    // (Breath of the Wild 1.9.0's patches.py) render that shape: the output keeps its width (1920) and takes the height that gives the ratio, a multiple of 48 so the
    // 2/3-size layout space (1280 wide) stays whole: 1.43 → 1920x1344 and 1280x896. State +0x48 u32 output height, +0x4c u32 layout height, +0x50 its float; 0 = 16:9
    const char *as = getenv("DM_SCREEN_ASPECT");
    if (as && *as && strcmp(as, "0") && strcmp(as, "auto")) {   // 0: 16:9; auto: the iOS front end resolves it to the screen's shape (a Mac window has none)
        char *end; float a = strtof(as, &end);
        if (end == as || *end || !(a >= 1.3f && a < 1.77f)) LOG("[RED] DM_SCREEN_ASPECT=%s: a width / height from 1.3 to 1.77; keeping 16:9", as);
        else {
            uint32_t oh = (uint32_t)(1920.0f / a / 48.0f + 0.5f) * 48, lh = oh * 2 / 3; float lf = (float)lh;
            memcpy(dm_fps_state + 0x48, &oh, 4); memcpy(dm_fps_state + 0x4c, &lh, 4); memcpy(dm_fps_state + 0x50, &lf, 4);
            extern void mtl_present_screen(uint32_t w, uint32_t h); mtl_present_screen(1920, oh);   // the picture's shape for a texture that follows it (nvn_mtl.m present_shape)
            const char *ms = getenv("DM_SCREEN_ASPECT_SITES"); uint32_t mask = ms ? (uint32_t)strtoul(ms, NULL, 0) : 0xffffffffu;   // the stubs of the game's own conversions, one bit each (+0x54)
            memcpy(dm_fps_state + 0x54, &mask, 4);
            if (ms) LOG("%s: screen shape: conversion sites %#x (DM_SCREEN_ASPECT_SITES)", g_fps_mod, mask);
            // The field of view: views of the screen's ratio (the scene, the HUD's camera) keep 16:9's sides and show more above and below (patches.py's sead::PerspectiveProjection stubs)
            float r = 1920.0f / (float)oh, k = (16.0f / 9.0f) / r, tol = 0.01f;
            const char *fo = getenv("DM_SCREEN_FOV"); if (fo && !strcmp(fo, "off")) tol = -1.0f;   // trials: the scene keeps the game's vertical angle (no view matches); the HUD camera still widens
            memcpy(dm_fps_state + 0x58, &r, 4); memcpy(dm_fps_state + 0x5c, &k, 4); memcpy(dm_fps_state + 0x60, &tol, 4);
            float wide = 16.0f / 9.0f, wtol = 0.001f, far = 10000.0f;   // the HUD camera's projection: 16:9, near 1, far 10000 (+0x74 / +0x78 / +0x7c)
            memcpy(dm_fps_state + 0x74, &wide, 4); memcpy(dm_fps_state + 0x78, &wtol, 4); memcpy(dm_fps_state + 0x7c, &far, 4);
            // The HUD at the taller edges (patches.py duo_anchor.c, +0x80..+0x98): the shift (half the layout height over 360), the stretch of full-screen panes, the edge rule's
            // distance, the listed corner widgets' distance, a full-screen pane's width and height in the 1280x720 space, and the tallest one still stretched (a menu's
            // background is about 720 tall, the weapon wheel's gradient 1280; the map's tiles are left alone anyway)
            // (Mac, a Master Mode save: an edge distance of 280 takes the menus' title bars (286 to 320), the map's frame pieces (284 to 360) and the bottom guides (-318) along
            // as whole rows; 330 left the title bars and the rupee count in the middle while the hearts moved. Text moves with its widget since the rule runs where global
            // matrices are computed. Only panes as wide and as tall as the screen are stretched: a width of 0 stretched the inventory's half-width side panel past its top
            // and bottom bars). DM_SCREEN_HUD=<edge>,<listed>,<full-screen width>,<full-screen height>[,<tallest>]
            // overrides them for trials
            float anc[7] = {(float)lh / 2 - 360.0f, (float)lh / 720.0f, 280.0f, 100.0f, 1270.0f, 710.0f, 1300.0f};
            const char *hv = getenv("DM_SCREEN_HUD");
            if (hv && sscanf(hv, "%f,%f,%f,%f,%f", &anc[2], &anc[3], &anc[4], &anc[5], &anc[6]) < 4) LOG("[RED] DM_SCREEN_HUD=%s: <edge>,<listed>,<full width>,<full height>[,<tallest>]; keeping the rest", hv);
            memcpy(dm_fps_state + 0x80, anc, sizeof anc);
            LOG("%s: screen shape: HUD moves out by %.0f (edge %.0f, listed widgets %.0f), panes %.0fx%.0f or larger stretched %.3f", g_fps_mod, anc[0], anc[2], anc[3], anc[4], anc[5], anc[1]);
            LOG("%s: screen shape %.3f: output 1920x%u, layout 1280x%u (DM_SCREEN_ASPECT; only builds with screen-shape stubs follow it)", g_fps_mod, a, oh, lh);
        }
    }
    cam_aspect_apply();
    state_env_apply(ENV_START);
    char cap[32]; snprintf(cap, sizeof cap, ", capped at %d fps", t);
    LOG("%s: frame step %s%s (%s)", g_fps_mod, !t ? "as the game sets it" : g_fstep_t120 ? "in ticks of 1/120 s decided by the host" : "in whole vsyncs decided by the host", t ? cap : "", e ? "DM_FPS_TARGET" : "game profile fps_target");
}
// A switch page (SWITCH_STATE_OFF): the ENV rows' words and the interval floor's, nothing a frame step reads. Its switches are written at install, at the start
// (dm_fps_state_apply) and about once a second (dm_state_env_tick), as a state page's are
static void install_switch_page(module_t *m) {
    if ((m->switch_state_off & 3) || m->switch_state_off < m->key_page_off + m->key_page_size || !mod_span_ok(m, m->switch_state_off, 0x100))
        die("%s: switch page out of range", m->name);
    for (int k = 0; k < m->n_state_env; k++)
        if (m->state_env[k].off > m->size - m->switch_state_off || m->size - m->switch_state_off - m->state_env[k].off < 4)
            die("%s: game switch %s past the switch page", m->name, m->state_env[k].name);
    uint8_t *p = m->base + m->switch_state_off;
    if (!strcmp(m->name, "main")) {
        g_env_page = p; g_fps_mod = m->name; g_env_mod = m; g_env_warned = 0;
        state_env_apply_one(m, p, &g_env_warned, ENV_INSTALL);
        if (m->camera_aspect) {
            if (!mod_span_ok(m, m->switch_state_off, 0x6c)) die("%s: switch page too small for the camera aspect", m->name);
            atomic_store_explicit(&g_cam_state, p, memory_order_release);
        }
        return;
    }
    pthread_mutex_lock(&g_aux_env_mu);
    unsigned n = atomic_load_explicit(&g_aux_env_n, memory_order_relaxed);
    for (unsigned i = 0; i < n; i++) {
        if (g_aux_env[i].mod == m) {
            g_aux_env[i].page = p; g_aux_env[i].warned = 0;
            state_env_apply_one(m, p, &g_aux_env[i].warned, ENV_INSTALL);
            pthread_mutex_unlock(&g_aux_env_mu);
            return;
        }
    }
    if (n >= AUX_ENV_MAX) {
        static int once;
        if (!once++) LOG("[RED] %s: too many auxiliary switch pages (max %d)", m->name, AUX_ENV_MAX);
        pthread_mutex_unlock(&g_aux_env_mu);
        return;
    }
    g_aux_env[n].mod = m; g_aux_env[n].page = p; g_aux_env[n].warned = 0;
    state_env_apply_one(m, p, &g_aux_env[n].warned, ENV_INSTALL);
    atomic_store_explicit(&g_aux_env_n, n + 1, memory_order_release);
    pthread_mutex_unlock(&g_aux_env_mu);
}
static void install_interval_floor(module_t *m, uint64_t page_off) {
    if (!page_off || m->interval_floor < 0x40 || m->interval_floor % 4 || page_off > m->size ||
        m->interval_floor > m->size - page_off || m->size - page_off - m->interval_floor < 4)
        die("%s: interval floor outside its page", m->name);
    atomic_store_explicit(&dm_interval_floor, (uint32_t *)(void *)(m->base + page_off + m->interval_floor), memory_order_release);
}
static void install_key_page(module_t *m) {
    if ((m->key_page_off & 7) || !m->key_page_size || !mod_span_ok(m, m->key_page_off, m->key_page_size))
        die("%s: key page out of range", m->name);
    uint64_t max_idx = m->key_page_size / sizeof(uint64_t);
    for (unsigned i = 0; i < KEY_N; i++)
        if (m->key_idx[i] >= max_idx) die("%s: key page index %u out of range", m->name, m->key_idx[i]);
    uint64_t *page = (uint64_t *)(m->base + m->key_page_off);
    memset(page, 0, m->key_page_size);
    for (unsigned i = 0; i < KEY_N; i++) page[m->key_idx[i]] = (uint64_t)key_value(i) * 8;
    for (int k = 0; k < KEY_N; k++) if (!page[m->key_idx[k]]) die("%s: key page entry %d is 0 (host key not created) -- the game would read TSD slot 0", m->name, k);
    if (mprotect(m->base + m->key_page_off, m->key_page_size, PROT_READ)) die("%s key page mprotect", m->name);
    if (m->fps_state_off) install_fps_state(m);
    else if (m->switch_state_off) install_switch_page(m);
    if (m->interval_floor) install_interval_floor(m, m->fps_state_off ? m->fps_state_off : m->switch_state_off);
    if (m->liquid_render_period) {   // the rewritten wait reads its period from the page after the key page: the stock 30 fps period until the frame-rate lock writes the target's
        uint64_t off = m->liquid_render_period;
        uint64_t patch = m->patch_off < 0 ? (m->back_off ? m->back_off : m->image_size) : (uint64_t)m->patch_off;
        if (m->fps_state_off || m->switch_state_off || off != m->key_page_off + m->key_page_size || off > UINT32_MAX || off >= patch || !mod_span_ok(m, off, sizeof(float)))
            die("%s: render period out of range", m->name);
        const float stock = 1000.0f / 30;
        memcpy(m->base + off, &stock, sizeof stock);
    }
}

typedef struct {
    char magic[4];
    uint32_t version;
    uint32_t count;
    uint32_t reserved;
} dmg1_hdr_t;
_Static_assert(sizeof(dmg1_hdr_t) == 16, "DMG1 header size");

typedef struct {
    uint64_t ret;
    uint32_t orig;
    int32_t arg;
    char kind[8];
} dmg1_rec_t;
_Static_assert(sizeof(dmg1_rec_t) == 24, "DMG1 record size");

static int timespec_newer(struct timespec a, struct timespec b) {
    return a.tv_sec > b.tv_sec || (a.tv_sec == b.tv_sec && a.tv_nsec > b.tv_nsec);
}

static int register_gates_bin(module_t *m, const char *bin_path, const char *tsv_path, int *out_ng) {
    int fd = open(bin_path, O_RDONLY);
    if (fd < 0) return 0;
    struct stat bst, tst;
    if (fstat(fd, &bst) != 0 || bst.st_size < (off_t)sizeof(dmg1_hdr_t)) { close(fd); return 0; }
    if (stat(tsv_path, &tst) == 0 && timespec_newer(tst.st_mtimespec, bst.st_mtimespec)) { close(fd); return 0; }
    size_t sz = (size_t)bst.st_size;
    void *mp = mmap(NULL, sz, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (mp == MAP_FAILED) return 0;
    const dmg1_hdr_t *h = (const dmg1_hdr_t *)mp;
    if (memcmp(h->magic, "DMG1", 4) != 0 || h->version != 1u || h->reserved != 0u ||
        (uint64_t)sz != (uint64_t)sizeof(dmg1_hdr_t) + (uint64_t)h->count * sizeof(dmg1_rec_t)) {
        munmap(mp, sz);
        return 0;
    }
    const dmg1_rec_t *recs = (const dmg1_rec_t *)((const uint8_t *)mp + sizeof(dmg1_hdr_t));
    for (uint32_t i = 0; i < h->count; i++) {
        if (recs[i].kind[7] != '\0' || recs[i].kind[0] == '\0') {
            munmap(mp, sz);
            return 0;
        }
    }
    uint64_t base_u = (uint64_t)m->base;
    for (uint32_t i = 0; i < h->count; i++) {
        gate_register(base_u + recs[i].ret, recs[i].kind, recs[i].arg, recs[i].orig);
    }
    int ng = (int)h->count;
    munmap(mp, sz);
    *out_ng = ng;
    return 1;
}

static void register_gates(module_t *m, const char *dir) {
    char tsv_path[1024], bin_path[1024], line[256];
    snprintf(tsv_path, sizeof tsv_path, "%s/%s.gates.tsv", dir, m->name);
    snprintf(bin_path, sizeof bin_path, "%s/%s.gates.bin", dir, m->name);
    int ng = 0;
    if (!register_gates_bin(m, bin_path, tsv_path, &ng)) {
        FILE *f = fopen(tsv_path, "r");
        if (f) {
            unsigned long ret, orig; char kind[16]; int arg;
            while (fgets(line, sizeof line, f))
                if (sscanf(line, "%lx %15s %d %lx", &ret, kind, &arg, &orig) == 4) { gate_register((uint64_t)m->base + ret, kind, arg, orig); ng++; }
            fclose(f);
        }
    }
    LOG("%s: gates %d patch_off %#llx keys %lu/%lu/%lu/%lu", m->name, ng, m->patch_off, g_key18, g_keytls, g_keytlr, g_keygate);
}

// DT_RELR (from SDK 20; all three modules of The Legend of Zelda: Breath of the Wild 1.9.0 have it): a compact table of relative relocations with the addend in the slot (*slot += base).
// Each 8-byte entry: even = a new start offset (relocate it, the pointer moves to the next slot); odd = a bitmap whose bits 1-63 stand for the 63 slots after the pointer, which then moves on by 63 slots.
// Without it main's GOT and vtables hold module offsets (main's RELA keeps only symbol relocations)
static unsigned relr_apply(module_t *m, uint64_t relr, uint64_t relrsz, uint64_t delta) {
    if ((relr & 7) || !mod_span_ok(m, relr, relrsz)) die("%s: DT_RELR table out of range", m->name);
    const uint64_t *e = (const uint64_t *)(m->base + relr);
    uint64_t where_off = 0; int has_where = 0; unsigned n = 0;
    for (uint64_t i = 0; i < relrsz / 8; i++) {
        uint64_t v = e[i];
        if (!(v & 1)) {
            if (!mod_span_ok(m, v, 8)) die("%s: DT_RELR offset %#llx out of range", m->name, (unsigned long long)v);
            uint64_t cur; memcpy(&cur, m->base + v, sizeof cur); cur += delta; memcpy(m->base + v, &cur, sizeof cur);
            where_off = v + 8; has_where = 1; n++; continue;
        }
        if (!has_where) die("%s: DT_RELR bitmap entry with no start before it", m->name);
        for (unsigned b = 0; (v >>= 1); b++) if (v & 1) {
            uint64_t off = where_off + (uint64_t)b * 8;
            if (where_off > m->size || (uint64_t)b * 8 > m->size - where_off || !mod_span_ok(m, off, 8))
                die("%s: DT_RELR bitmap target %#llx out of range", m->name, (unsigned long long)off);
            uint64_t cur; memcpy(&cur, m->base + off, sizeof cur); cur += delta; memcpy(m->base + off, &cur, sizeof cur);
            n++;
        }
        if (where_off > UINT64_MAX - 63ull * 8) die("%s: DT_RELR offset overflow", m->name);
        where_off += 63ull * 8;
    }
    return n;
}

// The address a symbol relocation of module m binds to, as Horizon's rtld would with the modules loaded now (forced take-over, then the loaded modules in load order, then HLE / stub).
// *other: the module's own definition was taken over by an earlier module's; *weak0: an undefined weak symbol nothing defines, bound to 0
static uint64_t bind_sym(module_t *m, const Elf64_Sym *s, int *other, int *weak0) {
    uint64_t v = (uint64_t)force_lookup(m->strtab + s->st_name);
    *other = *weak0 = 0;
    // Symbols the module defines itself are also looked up globally in load order (the ELF default; Horizon's rtld does the same): the definition of an earlier-loaded module overrides a later one; only local / non-default visibility binds to itself.
    // Engage's main defines its own operator new / delete (Unity's memory manager) and sdk has a copy too (forwarding to malloc / free): previously sdk bound its own delete,
    // so blocks from main's new were freed by sdk's libc++ string code into the SDK heap, and CentralHeap::Free reported NotNMallocPtr
    if (!v && s->st_shndx) {
        uint64_t self = (uint64_t)m->base + s->st_value;
        v = ELF64_ST_BIND(s->st_info) == STB_LOCAL || ELF64_ST_VISIBILITY(s->st_other) != STV_DEFAULT ? self : resolve_sym(m, m->strtab + s->st_name);
        if (!v) v = self;
        *other = v != self;
    }
    // An undefined weak symbol that no module defines and the host does not implement is 0, as Horizon's rtld binds it: the code tests its address before calling it.
    // Octopath Traveler 0's main imports the thread_local init function _ZTHN13LowLevelTasks5FTask10ActiveTaskE weakly; a named stub made it look defined and the game called it
    const char *nm = m->strtab + s->st_name;
    *weak0 = !v && !s->st_shndx && ELF64_ST_BIND(s->st_info) == STB_WEAK && !loaded_sym(nm) && !hle_implements(nm);
    if (!v && !*weak0) v = resolve_sym(m, nm);
    return v;
}

typedef struct { const Elf64_Rela *tab[2]; uint64_t n[2]; uint64_t relr, relrsz; } relocs_t;
static relocs_t relocs_of(const module_t *m) {
    uint64_t rela = 0, relasz = 0, jmprel = 0, pltsz = 0; relocs_t r = {0};
    if (!m || !m->base || !m->dyn || (const uint8_t *)m->dyn < m->base || (const uint8_t *)m->dyn > m->base + m->size)
        die("%s: invalid .dynamic pointer", m ? m->name : "?");
    size_t dyn_max = (size_t)((m->base + m->size) - (const uint8_t *)m->dyn) / sizeof(Elf64_Dyn);
    for (size_t i = 0; i < dyn_max && m->dyn[i].d_tag; i++) switch (m->dyn[i].d_tag) {
        case DT_RELA: rela = m->dyn[i].d_un.d_ptr; break;
        case DT_RELASZ: relasz = m->dyn[i].d_un.d_val; break;
        case DT_JMPREL: jmprel = m->dyn[i].d_un.d_ptr; break;
        case DT_PLTRELSZ: pltsz = m->dyn[i].d_un.d_val; break;
        case DT_RELR: r.relr = m->dyn[i].d_un.d_ptr; break;
        case DT_RELRSZ: r.relrsz = m->dyn[i].d_un.d_val; break;
    }
    if (relasz) {
        if ((rela & 7) || !mod_span_ok(m, rela, relasz)) die("%s: DT_RELA table out of range", m->name);
        r.tab[0] = (const Elf64_Rela *)(m->base + rela);
        r.n[0] = relasz / sizeof(Elf64_Rela);
    }
    if (pltsz) {
        if ((jmprel & 7) || !mod_span_ok(m, jmprel, pltsz)) die("%s: DT_JMPREL table out of range", m->name);
        r.tab[1] = (const Elf64_Rela *)(m->base + jmprel);
        r.n[1] = pltsz / sizeof(Elf64_Rela);
    }
    if (r.relrsz && (!r.relr || (r.relr & 7) || !mod_span_ok(m, r.relr, r.relrsz)))
        die("%s: DT_RELR table out of range", m->name);
    return r;
}

#ifdef __APPLE__
typedef struct {
    const Elf64_Rela *tab;
    uint8_t *base;
    uint64_t mod_size;
    uint64_t nrel;
    size_t nchunks;
    _Atomic int bad_idx;
} reloc_rel_ctx_t;

static void reloc_rel_chunk(void *vctx, size_t chunk) {
    reloc_rel_ctx_t *c = (reloc_rel_ctx_t *)vctx;
    uint64_t lo = (c->nrel * (uint64_t)chunk) / (uint64_t)c->nchunks;
    uint64_t hi = (c->nrel * (uint64_t)(chunk + 1u)) / (uint64_t)c->nchunks;
    uint64_t base_u = (uint64_t)c->base;
    uint64_t msz = c->mod_size;
    const Elf64_Rela *tab = c->tab;
    for (uint64_t i = lo; i < hi; i++) {
        uint64_t off = tab[i].r_offset;
        if (off > msz || 8u > msz - off) {
            int prev = atomic_load_explicit(&c->bad_idx, memory_order_relaxed);
            int cur = i > (uint64_t)INT_MAX ? INT_MAX : (int)i;
            while ((prev < 0 || cur < prev) &&
                   !atomic_compare_exchange_weak_explicit(&c->bad_idx, &prev, cur, memory_order_relaxed, memory_order_relaxed)) {}
            return;
        }
        uint64_t val = base_u + (uint64_t)tab[i].r_addend;
        memcpy(c->base + off, &val, sizeof val);
    }
}
#endif

static void relocate(module_t *m) {
    relocs_t rl = relocs_of(m);
    int cnt[3] = {0}, nint = 0, nweak0 = 0;
    unsigned nrelr = rl.relr ? relr_apply(m, rl.relr, rl.relrsz, (uint64_t)m->base) : 0;
    uint64_t t0_start = 0;
#ifdef __APPLE__
    if (rl.n[0] >= 65536u) {
        uint64_t nrel = 0;
        while (nrel < rl.n[0] && ELF64_R_TYPE(rl.tab[0][nrel].r_info) == R_AARCH64_RELATIVE) nrel++;
        if (nrel >= 65536u) {
            size_t nchunks = nrel >= 262144u ? 8u : 4u;
            reloc_rel_ctx_t ctx = { rl.tab[0], m->base, m->size, nrel, nchunks, 0 };
            atomic_init(&ctx.bad_idx, -1);
            dispatch_apply_f(nchunks, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), &ctx, reloc_rel_chunk);
            int bad = atomic_load_explicit(&ctx.bad_idx, memory_order_relaxed);
            if (bad >= 0) die("%s: relocation offset %#llx out of range", m->name, (unsigned long long)rl.tab[0][bad].r_offset);
            cnt[0] += (int)nrel;
            t0_start = nrel;
        }
    }
#endif
    for (int t = 0; t < 2; t++)
        for (uint64_t i = (t == 0 ? t0_start : 0); i < rl.n[t]; i++) {
            const Elf64_Rela *r = &rl.tab[t][i];
            if (!mod_span_ok(m, r->r_offset, 8)) die("%s: relocation offset %#llx out of range", m->name, (unsigned long long)r->r_offset);
            uint8_t *where = m->base + r->r_offset;
            unsigned type = ELF64_R_TYPE(r->r_info), si = ELF64_R_SYM(r->r_info);
            if (type == R_AARCH64_RELATIVE) { uint64_t val = (uint64_t)m->base + r->r_addend; memcpy(where, &val, sizeof val); cnt[0]++; continue; }
            if (si >= m->nsym || !m->symtab) die("%s: relocation symbol index %u out of range (nsym=%u)", m->name, si, m->nsym);
            const Elf64_Sym *s = &m->symtab[si]; int other, weak0;
            uint64_t v = bind_sym(m, s, &other, &weak0);
            if (other && nint++ < 8) LOG("%s: %s bound to an earlier module's definition (%s)", m->name, m->strtab + s->st_name, module_of((void *)v) ? module_of((void *)v)->name : "?");
            if (weak0 && nweak0++ < 8) LOG("%s: undefined weak %s bound to 0", m->name, m->strtab + s->st_name);
            if (type == R_AARCH64_JUMP_SLOT) { memcpy(where, &v, sizeof v); cnt[2]++; }
            else { uint64_t val = v + r->r_addend; memcpy(where, &val, sizeof val); cnt[1]++; }       // ABS64 / GLOB_DAT
        }
    if (!m->nro || m->loads <= 1)
        LOG("%s: reloc relative=%d relr=%u abs/glob=%d jump=%d%s", m->name, cnt[0], nrelr, cnt[1], cnt[2], nint ? " (some bound to an earlier module's definition)" : "");
    if (nint > 8) LOG("%s: %d bound to an earlier module's definition in all", m->name, nint);
}

// ---- NRO modules (nn::ro, hle_ro.c) ----
// A game may load modules at run time: nn::ro::LoadModule hands over an NRO image it read from its files (Super Smash Bros. Ultimate: the fighters' code, 98 NROs in data.arc, whose
// exports main imports: 1,045 lua2cpp::create_agent_* functions). iOS runs no code loaded at run time, so the NROs are rewritten offline like the other modules (dm/tools/nro_collect.py,
// patch_nso.py) and listed in <patched dir>/nro.tsv with their SHA-256. All are mapped at start (code read-only + execute from then on); none takes part in symbol lookups until the game
// loads it. A load restores the NRO's data and bss as rewritten (after the first), relocates it against the modules loaded then, in load order (Horizon's rtld does the same), and binds the
// symbol relocations of the modules loaded before it that it defines and nothing loaded defined (Horizon: BindVariables, and functions bound lazily at their first call): main's lua2cpp
// imports are stubs until then. Only data is written, so the same works with code embedded in the iOS executable. An unload binds every relocation that pointed into the NRO again
static void map_image(module_t *m, const char *dir);
static uint8_t g_refused[16][32]; static int g_nrefused;   // NROs the pack refused (online SDKs, nro.tsv rows named "refused")
int nro_refused(const uint8_t sha256[32]) {
    for (int i = 0; i < g_nrefused && i < 16; i++) if (!memcmp(g_refused[i], sha256, 32)) return 1;
    return 0;
}
static FILE *open_nros(const char *dir) {
    char path[1024]; snprintf(path, sizeof path, "%s/nro.tsv", dir);
    const char *off = getenv("DM_NRO");
    if (off && !atoi(off)) { LOG("NRO: loading off (DM_NRO=0): every LoadModule fails"); return NULL; }
    return fopen(path, "r");
}
// Final Fantasy X/X-2 registers 1,432 NROs, exceeding the old 128-slot array before nnMain. Size both tables from the actual manifest before any module pointer escapes;
// never realloc them, since nn::ro handles and the activation list retain module_t pointers. Refused SDK rows need no slot.
static void allocate_modules(int n, FILE *nros) {
    char line[512], name[16];
    if (n <= 0) die("no modules to load");
    if (nros) {
        while (fgets(line, sizeof line, nros)) {
            if (line[0] == '#' || sscanf(line, "%15s", name) != 1 || !strcmp(name, "refused")) continue;
            if (n == INT_MAX) die("too many modules");
            n++;
        }
        if (ferror(nros) || fseek(nros, 0, SEEK_SET)) die("cannot read NRO manifest");
    }
    g_mod_capacity = n;
    g_mod = calloc((size_t)n, sizeof *g_mod); g_loaded = calloc((size_t)n, sizeof *g_loaded);
    if (!g_mod || !g_loaded) die("cannot allocate %d module slots", n);
}
static void preload_nros(const char *dir, FILE *f) {
    char path[1024], line[512]; snprintf(path, sizeof path, "%s/nro.tsv", dir);
    if (!f) return;
    int n0 = g_nmod; size_t data = 0;
    while (fgets(line, sizeof line, f)) {
        if (line[0] == '#' || line[0] == '\n') continue;
        char name[16], hex[65]; unsigned size;
        if (sscanf(line, "%15s %64s %u", name, hex, &size) != 3 || strlen(hex) != 64) die("%s: bad row %s", path, line);
        if (!strcmp(name, "refused")) {   // an online SDK the pack left out (dm/tools/nro_collect.py ONLINE_SDKS): LoadModule refuses its hash
            if (g_nrefused < (int)(sizeof g_refused / sizeof *g_refused)) for (int k = 0; k < 32; k++) sscanf(hex + 2 * k, "%2hhx", &g_refused[g_nrefused][k]);
            g_nrefused++; continue;
        }
        if (g_nmod >= g_mod_capacity) die("%s: NRO manifest grew while loading", path);
        module_t *m = &g_mod[g_nmod];
        strlcpy(m->name, name, sizeof m->name); m->nro = 1; m->nro_size = size;
        for (int k = 0; k < 32; k++) sscanf(hex + 2 * k, "%2hhx", &m->sha256[k]);
        read_layout(m, dir); map_image(m, dir); parse_dynamic(m); register_gates(m, dir);
        // The NRO header gives initialized data separately from bss. Keep only those bytes: bss is known zero before the first load, even for FFX's 925 MB static heap.
        if (!mod_span_ok(m, 0, 0x38) || m->key_page_off < m->data_off) die("%s: NRO data layout mismatch", m->name);
        m->pristine_len = *(const uint32_t *)(m->base + 0x34);
        if (*(const uint32_t *)(m->base + 0x30) != m->data_off || m->pristine_len > m->key_page_off - m->data_off) die("%s: NRO data layout mismatch", m->name);
        data += m->pristine_len;
        g_nmod++;
    }
    fclose(f);
    mod_spans_rebuild();
    LOG("NRO: %d modules mapped (%s), loaded when the game asks; initialized data %.1f MB, snapshotted on first load", g_nmod - n0, path, data / 1048576.0);
}

module_t *nro_find(const uint8_t sha256[32]) {
    for (int i = 0; i < g_nmod; i++) if (g_mod[i].nro && !memcmp(g_mod[i].sha256, sha256, 32)) return &g_mod[i];
    return NULL;
}

// Bind the symbol relocations of module k again: those whose symbol nm defines (load) or whose slot points into nm (unload). Returns how many changed
static unsigned rebind(module_t *k, module_t *nm, int load) {
    relocs_t rl = relocs_of(k); unsigned n = 0;
    uint64_t lo = (uint64_t)nm->base, hi = lo + nm->size;
    for (int t = 0; t < 2; t++)
        for (uint64_t i = 0; i < rl.n[t]; i++) {
            const Elf64_Rela *r = &rl.tab[t][i];
            unsigned type = ELF64_R_TYPE(r->r_info), si = ELF64_R_SYM(r->r_info);
            if (type == R_AARCH64_RELATIVE) continue;
            if (!mod_span_ok(k, r->r_offset, 8) || si >= k->nsym || !k->symtab)
                die("%s: invalid relocation in rebind", k->name);
            const Elf64_Sym *s = &k->symtab[si];
            uint8_t *where = k->base + r->r_offset;
            uint64_t raw; memcpy(&raw, where, sizeof raw);
            uint64_t add = type == R_AARCH64_JUMP_SLOT ? 0 : (uint64_t)r->r_addend, cur = raw - add;
            if (load ? s->st_shndx || !module_sym(nm, k->strtab + s->st_name) : !(cur >= lo && cur < hi)) continue;
            int other, weak0; uint64_t v = bind_sym(k, s, &other, &weak0);
            if (v != cur) { uint64_t nv = v + add; memcpy(where, &nv, sizeof nv); n++; }
        }
    return n;
}

// Every load of an NRO, linked or alone, starts from its data as rewritten and a zero bss. A module already loaded is not loaded again: resetting its data under a live
// user (a second CreateJitEnvironment for a plugin whose first environment is not destroyed, a LoadModule of a plugin's image) would pull its state from under it. The first load snapshots the initialized data (only those bytes: no guest code can modify
// an inactive NRO before it, and copying FFX/X-2's 1,432 modules eagerly committed 5.8 GB of mostly unused bss); a reload restores it and zeroes the bss. Call with g_modules_mu held
static void nro_reset_data(module_t *m) {
    if (m->loaded) die("NRO %s: loaded again while it is loaded%s", m->name, m->alone ? " alone (a JIT plugin whose environment was not destroyed)" : "");
    if (!m->pristine) {
        if (!(m->pristine = malloc(m->pristine_len ? m->pristine_len : 1))) die("%s: pristine data copy", m->name);
        memcpy(m->pristine, m->base + m->data_off, m->pristine_len);
    }
    if (m->loads) {
        memcpy(m->base + m->data_off, m->pristine, m->pristine_len);
        memset(m->base + m->data_off + m->pristine_len, 0, m->key_page_off - m->data_off - m->pristine_len);
    }
    m->loads++; m->loaded = 1;
}

static void nro_reclaim_unloaded(module_t *m) {
    if (m->symh) {
        free(m->symh);
        m->symh = NULL;
        m->symh_mask = 0;
    }
    if (m->base && m->key_page_off > m->data_off) {
        uint64_t lo = (m->data_off + 0x3fffull) & ~0x3fffull;
        uint64_t hi = m->key_page_off & ~0x3fffull;
        if (hi > lo && hi <= m->size) {
            (void)madvise(m->base + lo, (size_t)(hi - lo), MADV_FREE_REUSABLE);
        }
    }
}

void nro_load(module_t *m) {
    pthread_rwlock_wrlock(&g_modules_mu);
    nro_reset_data(m);
    if (!m->symh && m->symtab && m->nsym) build_symhash(m);
    g_loaded[g_nloaded++] = m;
    if (m->switch_state_off) install_switch_page(m);
    relocate(m);
    unsigned n = 0;
    for (int i = 0; i < g_nmod; i++) if (g_mod[i].loaded && !g_mod[i].alone && &g_mod[i] != m) n += rebind(&g_mod[i], m, 1);   // a module loaded alone binds nothing outside itself
    pthread_rwlock_unlock(&g_modules_mu);
    LOG("NRO %s loaded (load %u, base %p): %u imports of the modules loaded before bound to it", m->name, m->loads, m->base, n);
}

// A JIT plugin (hle_jit.c) runs in the jit service's own process on Horizon, beside the game but not linked with it: it is relocated against itself only (its own definitions,
// undefined weak symbols 0; Super Mario 64's EmuSystemJITPlugin.nro has only those and relative relocations) and never takes part in the game's symbol lookups
void nro_load_alone(module_t *m) {
    pthread_rwlock_wrlock(&g_modules_mu);
    nro_reset_data(m);
    if (!m->symh && m->symtab && m->nsym) build_symhash(m);
    m->alone = 1;
    if (m->switch_state_off) install_switch_page(m);
    relocs_t rl = relocs_of(m);
    unsigned nrel = rl.relr ? relr_apply(m, rl.relr, rl.relrsz, (uint64_t)m->base) : 0, nsym = 0;
    for (int t = 0; t < 2; t++)
        for (uint64_t i = 0; i < rl.n[t]; i++) {
            const Elf64_Rela *r = &rl.tab[t][i];
            if (!mod_span_ok(m, r->r_offset, 8)) die("%s: relocation offset %#llx out of range", m->name, (unsigned long long)r->r_offset);
            uint8_t *where = m->base + r->r_offset;
            unsigned type = ELF64_R_TYPE(r->r_info), si = ELF64_R_SYM(r->r_info);
            if (type == R_AARCH64_RELATIVE) { uint64_t val = (uint64_t)m->base + r->r_addend; memcpy(where, &val, sizeof val); nrel++; continue; }
            if (si >= m->nsym || !m->symtab) die("%s: relocation symbol index %u out of range (nsym=%u)", m->name, si, m->nsym);
            const Elf64_Sym *s = &m->symtab[si];
            if (!s->st_shndx && ELF64_ST_BIND(s->st_info) != STB_WEAK) die("%s: %s is not defined in the module, and a module loaded alone binds nothing outside itself", m->name, m->strtab + s->st_name);
            uint64_t v = s->st_shndx ? (uint64_t)m->base + s->st_value : 0;
            uint64_t val = type == R_AARCH64_JUMP_SLOT ? v : v + r->r_addend;
            memcpy(where, &val, sizeof val); nsym++;
        }
    pthread_rwlock_unlock(&g_modules_mu);
    LOG("NRO %s loaded alone (load %u, base %p): %u relative relocations, %u to its own or undefined weak symbols", m->name, m->loads, m->base, nrel, nsym);
}

// Its fini has run (the caller's). Deactivated as nro_unload deactivates a linked one, under the same locks and with the same check of stacks borrowing its data; nothing to
// unbind, as no other module was bound to it
void nro_unload_alone(module_t *m) {
    pthread_rwlock_wrlock(&g_modules_mu);
    if (!m->alone) die("NRO %s: unloaded alone but not loaded alone", m->name);
    if (!svc_nro_deactivate(m)) die("NRO %s: cannot unload while a mapped stack borrows its data", m->name);
    aux_env_remove(m);
    m->alone = 0;
    nro_reclaim_unloaded(m);
    pthread_rwlock_unlock(&g_modules_mu);
    LOG("NRO %s unloaded (it was loaded alone)", m->name);
}

void nro_unload(module_t *m) {
    pthread_rwlock_wrlock(&g_modules_mu);
    if (!svc_nro_deactivate(m)) die("NRO %s: cannot unload while a mapped stack borrows its data", m->name);
    aux_env_remove(m);
    for (int i = 0; i < g_nloaded; i++) if (g_loaded[i] == m) { memmove(g_loaded + i, g_loaded + i + 1, (size_t)(--g_nloaded - i) * sizeof *g_loaded); break; }
    unsigned n = 0;
    for (int i = 0; i < g_nmod; i++) if (g_mod[i].loaded && !g_mod[i].alone) n += rebind(&g_mod[i], m, 0);
    nro_reclaim_unloaded(m);
    pthread_rwlock_unlock(&g_modules_mu);
    LOG("NRO %s unloaded: %u imports that pointed into it bound again", m->name, n);
}

// DM_LOADHASH=1 (diagnostics): after loading, output an address-independent sha256 per module, to prove that the load results of "early start / no early start" are byte-identical.
// Module base addresses and host ASLR differ every run, and only the values of the relocation slots change with them: copy the image and, using the same relocation table, replace every slot with an address-independent token --
// RELATIVE → (0, addend); symbol target falls in some module → (1 + module number, offset within the module); otherwise (host forced take-over / host symbol) → (name FNV, addend); all other bytes as is.
#include <CommonCrypto/CommonDigest.h>
void loader_hash_log(void) {
    if (!getenv("DM_LOADHASH")) return;
    for (int k = 0; k < g_nmod; k++) {
        module_t *m = &g_mod[k];
        uint8_t *cp = malloc(m->size ? m->size : 1);
        if (!cp) die("%s: DM_LOADHASH malloc %#zx", m->name, m->size);
        memcpy(cp, m->base, m->size);
        relocs_t rl = relocs_of(m);
        // DT_RELR slots: subtracting the base makes them address-independent (done on the copy, reusing relr_apply's walk)
        if (rl.relr) { uint8_t *b = m->base; m->base = cp; relr_apply(m, rl.relr, rl.relrsz, -(uint64_t)b); m->base = b; }
        unsigned nslot = 0;
        for (int t = 0; t < 2; t++)
            for (uint64_t i = 0; i < rl.n[t]; i++) {
                const Elf64_Rela *r = &rl.tab[t][i]; uint64_t tok[1] = {0};
                if (!mod_span_ok(m, r->r_offset, 8)) die("%s: DM_LOADHASH relocation offset out of range", m->name);
                if (ELF64_R_TYPE(r->r_info) != R_AARCH64_RELATIVE) {
                    unsigned si = ELF64_R_SYM(r->r_info);
                    if (si >= m->nsym || !m->symtab) die("%s: DM_LOADHASH symbol index out of range", m->name);
                    uint64_t v; memcpy(&v, m->base + r->r_offset, sizeof v); int hit = 0;
                    for (int j = 0; j < g_nmod; j++) if (v >= (uint64_t)g_mod[j].base && v < (uint64_t)g_mod[j].base + g_mod[j].size) { tok[0] = 1 + j; hit = 1; break; }
                    if (!hit) { const char *nm = m->strtab + m->symtab[si].st_name; uint64_t h = 0xcbf29ce484222325ull;
                                for (; *nm; nm++) h = (h ^ (uint8_t)*nm) * 0x100000001b3ull; tok[0] = h | 1ull << 63; }
                }
                memcpy(cp + r->r_offset, &tok[0], 8);                // The 8 slot bytes are replaced by the token head; the token tail is appended below in slot order
                nslot++;
            }
        CC_SHA256_CTX c; CC_SHA256_Init(&c);
        for (size_t off = 0; off < m->size; ) {
            size_t ch = m->size - off; if (ch > 0x40000000u) ch = 0x40000000u;
            CC_SHA256_Update(&c, cp + off, (CC_LONG)ch); off += ch;
        }
        for (int t = 0; t < 2; t++)                                // Token tails (addend / offset) are appended in slot order, and together with the slot head uniquely determine the slot value
            for (uint64_t i = 0; i < rl.n[t]; i++) {
                const Elf64_Rela *r = &rl.tab[t][i]; uint64_t tail = (uint64_t)r->r_addend;
                if (ELF64_R_TYPE(r->r_info) != R_AARCH64_RELATIVE) {
                    uint64_t v = *(const uint64_t *)(m->base + r->r_offset);
                    for (int j = 0; j < g_nmod; j++) if (v >= (uint64_t)g_mod[j].base && v < (uint64_t)g_mod[j].base + g_mod[j].size) { tail = v - (uint64_t)g_mod[j].base; break; }
                }
                CC_SHA256_Update(&c, &tail, 8);
            }
        uint8_t d[32]; CC_SHA256_Final(d, &c); free(cp);
        char hx[65]; for (int i = 0; i < 32; i++) sprintf(hx + 2 * i, "%02x", d[i]);
        LOG("DM_LOADHASH %s size %#zx relocation slots %u sha256 %s", m->name, m->size, nslot, hx);
    }
}

// ---- A served nn::jit image (hle_jit.c, dm/tools/jit_capture.py) ----
// A host that runs no code made at run time (iOS; the Mac with DM_JIT_SERVE=<dir>) serves the JIT plugin's output from an image built on the Mac. Its code reaches the modules
// with PC-relative addresses, so the modules are mapped at the image's canonical layout: one reservation holding the code memory at 0 and every module at the offset jit.tsv gives
// it (mod rows), the distances the image was built for. Modules the layout does not name are mapped as before
static uint8_t *g_jit_base; static uint64_t g_jit_span;
static struct { char name[16]; uint64_t off, size, pre; } g_jit_mod[256]; static int g_njit_mod;
// Where the image is: DM_JIT_SERVE; on iOS also the folder "jit" beside the RomFS folder (the app's jit/, staged with the RomFS). NULL: the plugin runs (the Mac's default)
const char *dm_jit_serve_dir(void) {
    static int init; static char dir[1024];
    if (!init) {
        init = 1; const char *e = getenv("DM_JIT_SERVE");
        if (e && *e) strlcpy(dir, e, sizeof dir);
#if TARGET_OS_IPHONE
        else if (getenv("DM_ROMFS")) {
            snprintf(dir, sizeof dir, "%s", getenv("DM_ROMFS")); char *sl = strrchr(dir, '/'); if (sl) *sl = 0;
            strlcat(dir, "/jit", sizeof dir);
            char t[1100]; snprintf(t, sizeof t, "%s/jit.tsv", dir); if (access(t, R_OK)) dir[0] = 0;
        }
#endif
    }
    return dir[0] ? dir : NULL;
}
uint8_t *dm_jit_layout_base(void) { return g_jit_base; }
static void jit_layout_init(void) {
    const char *d = dm_jit_serve_dir(); if (!d) return;
    char path[1100], line[512]; snprintf(path, sizeof path, "%s/jit.tsv", d);
    FILE *f = fopen(path, "r"); if (!f) die("DM_JIT_SERVE: no %s", path);
    unsigned long long rx = 0, ro = 0, img = 0;
    while (fgets(line, sizeof line, f)) {
        char nm[32]; unsigned long long off, size, pre;
        if (sscanf(line, "layout	%llx	%llx	%llx", &rx, &ro, &img) == 3) continue;
        if (sscanf(line, "mod	%31s	%llx	%llx	%llx", nm, &off, &size, &pre) == 4 && g_njit_mod < 256) {
            if (off > UINT64_MAX - size) die("%s: mod %s span overflow", path, nm);
            strlcpy(g_jit_mod[g_njit_mod].name, nm, 16); g_jit_mod[g_njit_mod].off = off; g_jit_mod[g_njit_mod].size = size; g_jit_mod[g_njit_mod].pre = pre; g_njit_mod++;
            if (off + size > g_jit_span) g_jit_span = off + size;
        }
        if (!strncmp(line, "req	", 4)) break;
    }
    fclose(f);
    if (!rx || !g_njit_mod) die("%s: no layout", path);
#if TARGET_OS_IPHONE
    vm_address_t a = 0;
    if (vm_allocate(mach_task_self(), &a, g_jit_span, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) die("jit layout: cannot reserve %#llx bytes", (unsigned long long)g_jit_span);
    g_jit_base = (uint8_t *)a;
#else
    g_jit_base = mmap(NULL, g_jit_span, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (g_jit_base == MAP_FAILED) die("jit layout: cannot reserve %#llx bytes", (unsigned long long)g_jit_span);
#endif
    LOG("jit layout (%s): code memory and %d modules in %#llx bytes at %p", path, g_njit_mod, (unsigned long long)g_jit_span, g_jit_base);
}
// The place of module m in the layout (its base), NULL when the layout does not name it. Its size and front patch area must be those the image was built with
static uint8_t *jit_slot(module_t *m, uint64_t size, uint64_t pre) {
    for (int i = 0; g_jit_base && i < g_njit_mod; i++) if (!strcmp(g_jit_mod[i].name, m->name)) {
        if (g_jit_mod[i].size != size || g_jit_mod[i].pre != pre) die("jit layout: %s is %#llx + %#llx bytes here, %#llx + %#llx in the image: rebuild the image (dm/tools/jit_capture.py)", m->name,
            (unsigned long long)size, (unsigned long long)pre, (unsigned long long)g_jit_mod[i].size, (unsigned long long)g_jit_mod[i].pre);
        return g_jit_base + g_jit_mod[i].off;
    }
    return NULL;
}


#if TARGET_OS_IPHONE
// iOS does not allow code loaded at run time to execute, and Apple allows an executable only one segment with execute permission (ITMS-90999): the image is compiled into this executable by dm/ios/tools/gen_embed.py --
// the two code blocks (original text, patch area) are sections in __TEXT, and W (the rest of ro + data + bss) is a separate RW segment. The three blocks are not adjacent in the file; here one contiguous address range is reserved,
// and they are vm_remap'ed back at their original relative positions: code pages with copy=FALSE (sharing the same signed pages with __TEXT, r-x), W with copy=TRUE (copy-on-write, paged only when used).
// The run-time layout is byte-identical to the original image. Remapping signed pages to a new address and then executing them on iOS is exactly what libffi's trampoline table (FFI_EXEC_TRAMPOLINE_TABLE) does
#include <mach/mach.h>
static void remap_at(module_t *m, vm_address_t to, const void *from, unsigned long size, boolean_t copy, vm_prot_t need) {
    vm_address_t a = to; vm_prot_t cur = 0, max = 0;
    kern_return_t kr = vm_remap(mach_task_self(), &a, size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), (vm_address_t)from, copy, &cur, &max, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS || a != to) die("%s vm_remap %p → %#lx (%#lx bytes) failed: %d", m->name, from, (unsigned long)to, size, kr);
    if ((cur & need) != need) die("%s permissions after vm_remap %#x, missing %#x", m->name, cur, need);
}
// The image the module sections are read from (front.h dm_set_game_image_header). getsectiondata takes any loaded image's header and applies its slide
#include "front.h"
static const struct mach_header_64 *g_game_image = &_mh_execute_header;
void dm_set_game_image_header(const void *mh) { g_game_image = mh ? mh : &_mh_execute_header; }
const void *dm_get_game_image_header(void) { return g_game_image; }
#define IMAGE_MH g_game_image
// The NRO modules (loader.c "NRO modules") are packed instead of getting sections of their own: a Mach-O file has at most 255 sections, and Super Smash Bros. Ultimate's 98 NROs would
// take 294. gen_embed.py puts their pieces one after another, each 16K aligned, in __TEXT,__dm_nro_x0 / __DM_NRO_W,__img / __TEXT,__dm_nro_x1, and __DATA,__dm_nro_tab lists them:
// 32 bytes of name, then the offset and length of its x0, W and x1 pieces in their sections (u64 each). A module name never holds an underscore, so these names meet no module's
typedef struct { char name[32]; uint64_t off[3][2]; } nro_ent;
// DM_EMBED_TAG (main.m, an app holding several programs of one game): the running program's sections are tagged (gen_embed.py --tag: __dm<tag><name>x0, …, __dm<tag>_nro_x0)
static const char *embed_tag(void) { const char *t = getenv("DM_EMBED_TAG"); return t ? t : ""; }
static int nro_pieces(const char *name, const uint8_t **x0, unsigned long *z0, const uint8_t **w, unsigned long *zw, const uint8_t **x1, unsigned long *z1) {
    unsigned long zt, s0, sw, s1;
    char st[17], s0n[17], swn[17], s1n[17]; const char *g = embed_tag();
    snprintf(st, sizeof st, "__dm%s_nro_tab", g); snprintf(s0n, sizeof s0n, "__dm%s_nro_x0", g); snprintf(swn, sizeof swn, "__DM%s_NRO_W", g); snprintf(s1n, sizeof s1n, "__dm%s_nro_x1", g);
    const nro_ent *t = (const nro_ent *)getsectiondata(IMAGE_MH, "__DATA", st, &zt);
    const uint8_t *b0 = getsectiondata(IMAGE_MH, "__TEXT", s0n, &s0), *bw = getsectiondata(IMAGE_MH, swn, "__img", &sw), *b1 = getsectiondata(IMAGE_MH, "__TEXT", s1n, &s1);
    if (!t || !b0 || !bw || !b1) return 0;
    for (unsigned long i = 0; i < zt / sizeof *t; i++) if (!strncmp(t[i].name, name, sizeof t[i].name)) {
        *x0 = b0 + t[i].off[0][0]; *z0 = t[i].off[0][1]; *w = bw + t[i].off[1][0]; *zw = t[i].off[1][1]; *x1 = b1 + t[i].off[2][0]; *z1 = t[i].off[2][1];
        return 1;
    }
    return 0;
}
// Switchable mods (dm_mod_variants_apply, below) on the iPhone: the code pages a mod touches come signed, once per combination of the roles touching them (gen_embed.py
// __dm<tag><name>v, its table __dm<tag><name>vt). iOS keeps a mapping of the app's own signed text permanent, and a page vm_remapped from it inherits that: mapping another page
// over it later fails (KERN_PROTECTION_FAILURE; Luigi's Mansion 3's Ultrawide on an iPhone 18 Pro Max stopped the app at main+0x64000). So map_image holds those pages back
// (mod_hole): each gets a readable copy of its own bytes in the reservation's anonymous page, not executable, and the code mapping goes around it; dm_mod_variants_apply then
// remaps one page into each hole, which is an anonymous page and so may be replaced: the mod's page when its toggle is on, the module's own when it is off. No guest code runs in
// between (the holes are filled before front_run); a host read of the text in between sees the module's own bytes
typedef struct { uint32_t kind, roles, touch, pad; int64_t off; uint64_t len, src; } mod_var_ent;
static const mod_var_ent *mod_var_table(const module_t *m, unsigned long *n, const uint8_t **v, unsigned long *zv) {
    char sv[17], st[17]; const char *g = embed_tag(); unsigned long zt = 0;
    snprintf(sv, sizeof sv, "__dm%s%sv", g, m->name); snprintf(st, sizeof st, "__dm%s%svt", g, m->name);
    const mod_var_ent *t = (const mod_var_ent *)getsectiondata(IMAGE_MH, "__DATA", st, &zt);
    *v = getsectiondata(IMAGE_MH, "__TEXT", sv, zv);
    *n = t && *v ? zt / sizeof *t : 0;
    return *n ? t : NULL;
}
#define MOD_HOLES_MAX 512
static struct { module_t *m; int64_t off; const uint8_t *own; } g_hole[MOD_HOLES_MAX]; static int g_nhole;
static int mod_page_switchable(const module_t *m, const mod_var_ent *t, unsigned long n, int64_t off) {
    for (unsigned long i = 0; i < n; i++) if (t[i].kind == 0 && t[i].off == off) return 1;
    return 0;
}
// [img_off, img_off + size) of the module's code from src, around the pages a switchable mod touches (holes: anonymous, read + write, holding their own bytes until
// dm_mod_variants_apply maps the page to run)
static void remap_code(module_t *m, vm_address_t base, int64_t img_off, const uint8_t *src, unsigned long size, const mod_var_ent *t, unsigned long n) {
    unsigned long at = 0;
    for (unsigned long p = 0; p <= size; p += 0x4000) {
        int hole = p < size && n && mod_page_switchable(m, t, n, img_off + (int64_t)p);
        if (p < size && !hole) continue;
        if (p > at) remap_at(m, base + (vm_address_t)(img_off + (int64_t)at), src + at, p - at, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
        if (hole) {
            if (g_nhole == MOD_HOLES_MAX) die("%s: more than %d pages of switchable mods", m->name, MOD_HOLES_MAX);
            memcpy((void *)(base + (vm_address_t)(img_off + (int64_t)p)), src + p, 0x4000);
            g_hole[g_nhole].m = m; g_hole[g_nhole].off = img_off + (int64_t)p; g_hole[g_nhole].own = src + p; g_nhole++;
        }
        at = p + 0x4000;
    }
}
static void map_image(module_t *m, const char *dir) {
    (void)dir;
    char sx0[17], sx1[17], dm[17]; const char *g = embed_tag();
    snprintf(sx0, sizeof sx0, "__dm%s%sx0", g, m->name); snprintf(sx1, sizeof sx1, "__dm%s%sx1", g, m->name); snprintf(dm, sizeof dm, "__DM%s%sW", g, m->name);
    unsigned long z0 = 0, zw = 0, z1 = 0;
    const uint8_t *x0 = NULL, *w = NULL, *x1 = NULL;
    if (m->nro) { if (!nro_pieces(m->name, &x0, &z0, &w, &zw, &x1, &z1)) die("NRO %s: not in the embedded NRO table (__DATA,__dm_nro_tab)", m->name); }
    else { x0 = getsectiondata(IMAGE_MH, "__TEXT", sx0, &z0); w = getsectiondata(IMAGE_MH, dm, "__img", &zw); x1 = getsectiondata(IMAGE_MH, "__TEXT", sx1, &z1); }
    if (!x0 || !w || !x1) die("embedded sections %s / %s / %s missing", sx0, dm, sx1);
    // The back patch area (patch_nso.py TWO) is a fourth section, __dm<name>x2; NROs never have one (nro_pieces holds three pieces)
    unsigned long z2 = 0; const uint8_t *x2 = NULL;
    if (m->back_len) {
        char sx2[17]; snprintf(sx2, sizeof sx2, "__dm%s%sx2", g, m->name);
        if (m->nro || !(x2 = getsectiondata(IMAGE_MH, "__TEXT", sx2, &z2)) || z2 != m->back_len || ((uintptr_t)x2 & 0x3FFF)) die("embedded back patch area %s missing or wrong", sx2);
    }
    // Patch area before the base (patch_off < 0): W ends at the end of data (FILE_IMAGE_LEN); bss and the key page are zero pages from vm_allocate and are not in the executable
    int front = m->patch_off < 0;
    if (z0 + zw != (front ? m->file_image_len : (uint64_t)m->patch_off) || (z0 & 0x3FFF) || (zw & 0x3FFF) || (z1 & 0x3FFF) || ((uintptr_t)x0 & 0x3FFF) || ((uintptr_t)w & 0x3FFF) || ((uintptr_t)x1 & 0x3FFF))
        die("%s embedded section layout mismatch (x0 %#lx w %#lx x1 %#lx, PATCH_OFF %#llx)", m->name, z0, zw, z1, (unsigned long long)m->patch_off);
    m->size = front ? m->image_size : (uint64_t)m->patch_off + z1;
    uint64_t pre = front ? (uint64_t)(-(m->patch_off + 1)) + 1 : 0;
    if (pre > UINT64_MAX - m->size) die("%s address space size overflow", m->name);
    if (front) m->patch_len = z1;
    vm_address_t base = 0; uint8_t *slot = jit_slot(m, m->size, pre);
    if (slot) base = (vm_address_t)slot - pre;   // inside the jit layout's reservation
    else if (vm_allocate(mach_task_self(), &base, pre + m->size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) die("%s failed to reserve %#llx bytes of address space", m->name, (unsigned long long)(pre + m->size));
    base += pre;
    unsigned long nv = 0, zv = 0; const uint8_t *v = NULL;
    const mod_var_ent *t = m->nro ? NULL : mod_var_table(m, &nv, &v, &zv);
    if (t && slot) { LOG("[RED] %s: switchable mods left off: the module lies in the jit layout's reservation", m->name); t = NULL; nv = 0; }
    remap_code(m, base, 0, x0, z0, t, nv);
    remap_at(m, base + z0, w, zw, TRUE, VM_PROT_READ | VM_PROT_WRITE);
    // A module with nothing to rewrite has an empty patch area (87 of Super Smash Bros. Ultimate's 98 NROs: no x18, SVC or TLS register use); vm_remap refuses 0 bytes
    // (KERN_INVALID_ARGUMENT), which stopped the app at launch on an iPhone at the first such NRO (found in PR #94)
    if (z1) remap_code(m, base, m->patch_off, x1, z1, t, nv);
    if (z2) remap_code(m, base, m->back_off, x2, z2, t, nv);
    m->base = (uint8_t *)base;
    if (front && !m->nro && m->key_page_off > m->file_image_len)
        dm_guest_file_map_bss(m->name, m->base + m->file_image_len, m->key_page_off - m->file_image_len);
    install_key_page(m);
}
#else
static void pread_full(int fd, void *dst, size_t n, off_t off, const char *path) {
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, (uint8_t *)dst + got, n - got, off + (off_t)got);
        if (r < 0) { if (errno == EINTR) continue; die("pread %s", path); }
        if (r == 0) die("pread %s: unexpected EOF", path);
        got += (size_t)r;
    }
}

// Rewriter cuts marked ALIAS_CUT only exist to fit an iPhone's small alias region (mem_alias). On the Mac, whose alias region is at least the Switch's 64 GB (DM_SWITCH_ALIAS),
// restore their original bytes while text is still writable so the game keeps its native reservation layout (docs/reference/memory.md). A smaller DM_ALIAS_SIZE (such as
// build_ipa_from_nsp.py's heap check reproducing an iPhone layout) or DM_KEEP_ALIAS_CUTS=1 (region_check measuring the iPhone binary's reservations) keeps the cuts in place.
static void undo_alias_cuts(module_t *m) {
    if (!m->n_alias_cut) return;
    const char *keep = getenv("DM_KEEP_ALIAS_CUTS");
    if (keep && *keep && strcmp(keep, "0") != 0) {
        LOG("%s: %d cuts for a small alias region kept (DM_KEEP_ALIAS_CUTS=%s)", m->name, m->n_alias_cut, keep);
        return;
    }
    if (DM_GAME_MEM_39BIT) {
        LOG("%s: %d cuts for a small alias region kept (mem_39bit keeps the guest block below 2^39)", m->name, m->n_alias_cut);
        return;
    }
    size_t a = dm_alias_size();
    if (a < DM_SWITCH_ALIAS) {
        LOG("%s: %d cuts for a small alias region kept (alias region %#zx, needs %#llx to restore)", m->name, m->n_alias_cut, a, (unsigned long long)DM_SWITCH_ALIAS);
        return;
    }
    for (int i = 0; i < m->n_alias_cut; i++) {
        uint8_t *p = m->base + m->alias_cut[i].off;
        if (m->alias_cut[i].off > m->text_end || m->alias_cut[i].len > m->text_end - m->alias_cut[i].off ||
            memcmp(p, m->alias_cut[i].cut, m->alias_cut[i].len) != 0)
            die("%s: the cut at %#llx does not hold the bytes its ALIAS_CUT row names", m->name, (unsigned long long)m->alias_cut[i].off);
    }
    for (int i = 0; i < m->n_alias_cut; i++) memcpy(m->base + m->alias_cut[i].off, m->alias_cut[i].orig, m->alias_cut[i].len);
    LOG("%s: %d cuts for a small alias region undone (alias region %#zx)", m->name, m->n_alias_cut, a);
}

// Map the module image file-backed (MAP_PRIVATE | MAP_FIXED, 16 KB pages) over a contiguous reservation, reading only partial <16 KB tail pages with pread_full,
// then seal [0, text_end) and the patch area(s) to read-only+execute via mprotect (macOS ARM64 rejects direct file-backed PROT_EXEC in mmap with EPERM, while
// mmap(PROT_READ|PROT_WRITE) + mprotect(PROT_READ|PROT_EXEC) executes cleanly and keeps untouched pages as clean zero-dirty file pages).
static void map_image(module_t *m, const char *dir) {
    char path[1024]; snprintf(path, sizeof path, "%s/%s.patched.bin", dir, m->name);
    int fd = open(path, O_RDONLY);
    if (fd < 0) die("open %s", path);
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0) { close(fd); die("fstat %s", path); }
    size_t sz = (size_t)st.st_size;
    if (m->patch_off < 0) {
        // Patch area before the base: file = the first part of the image (text + ro + data) + patch area; bss and the key page are anonymous zero pages. The gap from the patch area's end to the base is left inaccessible (PROT_NONE)
        // With a back patch area (patch_nso.py TWO) the file ends with it, BACK_LEN bytes, mapped at BACK_OFF in the image
        uint64_t pre = (uint64_t)(-(m->patch_off + 1)) + 1, fl = m->file_image_len, bl = m->back_len;
        if (fl > m->image_size || bl > m->image_size || fl > UINT64_MAX - bl || sz < fl + bl) {
            close(fd);
            die("%s is shorter than FILE_IMAGE_LEN %#llx + BACK_LEN %#llx", path, (unsigned long long)fl, (unsigned long long)bl);
        }
        m->size = m->image_size;
        if (pre > UINT64_MAX - m->size) { close(fd); die("%s mmap size overflow", m->name); }
        uint64_t plen_raw = (uint64_t)sz - bl - fl;
        if (plen_raw > UINT64_MAX - 0x3FFFull) { close(fd); die("%s patch size overflow", m->name); }
        m->patch_len = (plen_raw + 0x3FFFull) & ~0x3FFFull;
        if (m->patch_len > pre) {
            close(fd);
            die("%s patch area of %#llx bytes does not fit in the %#llx before the base", path, (unsigned long long)m->patch_len, (unsigned long long)pre);
        }
        if (bl && (m->back_off > m->size || bl > m->size - m->back_off)) { close(fd); die("%s back patch out of range", m->name); }
        uint8_t *slot = jit_slot(m, m->size, pre);
        uint8_t *a = mmap(slot ? slot - pre : NULL, pre + m->size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | (slot ? MAP_FIXED : 0), -1, 0);
        if (a == MAP_FAILED) { close(fd); die("%s mmap %#llx", m->name, (unsigned long long)(pre + m->size)); }
        m->base = a + pre;
        if (fl > 0 && mmap(m->base, fl, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, 0) == MAP_FAILED) {
            close(fd); die("%s mmap image %#llx", m->name, (unsigned long long)fl);
        }
        uint64_t plen_map = plen_raw & ~0x3FFFull;
        if (plen_map > 0 && mmap(a, plen_map, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, (off_t)fl) == MAP_FAILED) {
            close(fd); die("%s mmap patch %#llx", m->name, (unsigned long long)plen_map);
        }
        if (plen_raw > plen_map)
            pread_full(fd, a + plen_map, (size_t)(plen_raw - plen_map), (off_t)(fl + plen_map), path);
        if (bl > 0) {
            uint64_t back_file_off = (uint64_t)sz - bl;
            if ((back_file_off & 0x3FFFull) == 0) {
                if (mmap(m->base + m->back_off, bl, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, (off_t)back_file_off) == MAP_FAILED) {
                    close(fd); die("%s mmap back patch %#llx", m->name, (unsigned long long)bl);
                }
            } else {
                pread_full(fd, m->base + m->back_off, (size_t)bl, (off_t)back_file_off, path);
            }
        }
        close(fd);
        if (!m->nro && m->key_page_off > m->file_image_len)
            dm_guest_file_map_bss(m->name, m->base + m->file_image_len, m->key_page_off - m->file_image_len);
        install_key_page(m); undo_alias_cuts(m);
        if (bl && mprotect(m->base + m->back_off, bl, PROT_READ | PROT_EXEC)) die("%s mprotect back patch", m->name);
        uint64_t rx = (m->text_end + 0x3FFFull) & ~0x3FFFull;
        if (rx > m->size || mprotect(m->base, rx, PROT_READ | PROT_EXEC)) die("%s mprotect text", m->name);
        if (m->patch_len && mprotect(a, m->patch_len, PROT_READ | PROT_EXEC)) die("%s mprotect patch", m->name);
        if (pre > m->patch_len && mprotect(a + m->patch_len, pre - m->patch_len, PROT_NONE)) die("%s mprotect gap", m->name);
        return;
    }
    if (!sz) { close(fd); die("%s empty image", m->name); }
    if (sz > UINT64_MAX - 0x3FFFull) { close(fd); die("%s image size overflow", m->name); }
    m->size = (sz + 0x3FFFull) & ~0x3FFFull;
    uint8_t *slot = jit_slot(m, m->size, 0);
    m->base = mmap(slot, m->size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | (slot ? MAP_FIXED : 0), -1, 0);
    if (m->base == MAP_FAILED) { close(fd); die("%s mmap", m->name); }
    size_t sz_map = sz & ~(size_t)0x3FFFull;
    if (sz_map > 0 && mmap(m->base, sz_map, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, 0) == MAP_FAILED) {
        close(fd); die("%s mmap image %#zx", m->name, sz_map);
    }
    if (sz > sz_map)
        pread_full(fd, m->base + sz_map, sz - sz_map, (off_t)sz_map, path);
    close(fd);
    install_key_page(m); undo_alias_cuts(m);
    uint64_t rx = (m->text_end + 0x3FFFull) & ~0x3FFFull;
    if (rx > m->size || mprotect(m->base, rx, PROT_READ | PROT_EXEC)) die("%s mprotect text", m->name);
    uint64_t po = (uint64_t)m->patch_off & ~0x3FFFull;
    if (po > m->size || mprotect(m->base + po, m->size - po, PROT_READ | PROT_EXEC)) die("%s mprotect patch", m->name);
}
#endif

static char g_module_dir[1024];   // the folder the modules were loaded from (dm_module_dir)
const char *dm_module_dir(void) { return g_module_dir; }
__attribute__((weak)) int dm_guest_file_map_bss(const char *name, void *base, size_t len) { (void)name; (void)base; (void)len; return 0; }

void load_modules(const char *dir, const char **names, int n) {
    strlcpy(g_module_dir, dir, sizeof g_module_dir);
    // Map everything and parse the symbol tables first, then relocate all at once (cross-module symbols must all be in place first)
    // DM_BOOTPROF: breakdown of ① host loading (milliseconds), to set the upper bound for ③ pre-relocation / mmap
    uint64_t t0 = now_ns(), tm = 0, tp = 0, tg = 0, tr = 0, t;
    FILE *nros = open_nros(dir);
    allocate_modules(n, nros);
    for (int i = 0; i < n; i++) {
        module_t *m = &g_mod[i];
        strlcpy(m->name, names[i], sizeof m->name);
        read_layout(m, dir);
    }
    create_keys();
    jit_layout_init();
    for (int i = 0; i < n; i++) {
        module_t *m = &g_mod[i];
        t = now_ns(); map_image(m, dir); tm += now_ns() - t;   // On return the code area is already read-only+execute; from here on the loader only writes data
        if (!i) tsd_check();
        t = now_ns(); parse_dynamic(m); tp += now_ns() - t;
        t = now_ns(); register_gates(m, dir); tg += now_ns() - t;
        LOG("%s: base %p size %#zx", names[i], m->base, m->size);
        m->loaded = 1; g_loaded[g_nloaded++] = m; g_nmod++;
    }
    mod_spans_rebuild();
    force_init();
    t = now_ns(); for (int i = 0; i < g_nmod; i++) relocate(&g_mod[i]); tr = now_ns() - t;
    force_check();
    preload_nros(dir, nros);   // mapped now, relocated when the game loads them (hle_ro.c)
    { void hlecount_seal(void); hlecount_seal(); }   // DM_HLECOUNT: relocation done, seal the counting stub pages as read-only executable
    if (getenv("DM_SYMCHECK")) LOG("DM_SYMCHECK: %lu symbol lookups at load time, hash and linear disagree %lu", g_symchk_n, g_symchk_bad);
    if (g_flag.bootprof) LOG("① breakdown: mapping (read + copy + seal pages) %.1f ms, dynamic section parsing %.1f ms, gate registration %.1f ms, relocation + forced takeover %.1f ms, total %.1f ms",
                             tm / 1e6, tp / 1e6, tg / 1e6, tr / 1e6, (now_ns() - t0) / 1e6);
}

// Switchable mods (the launcher's High frame rate and Ultrawide: the NSP script's mods folder, dm/tools/game_mods.py): a mod's bytes are put in place when the game starts, after
// the launcher (main.c, beside dm_fps_state_apply), while no guest code has run. DM_MOD_FPS=1 / DM_MOD_ULTRAWIDE=1 turn them on. On the iPhone the code is signed: every code
// page a mod touches is in the executable once per combination of the roles touching it (gen_embed.py __dm<name>v, its table __dm<name>vt). map_image holds those pages back
// (anonymous holes, remap_code above), and here each hole gets one page vm_remapped into it: the page holding exactly the roles turned on among them, or the module's own when
// none is (iOS refuses a remap over a mapping of the signed text); a data run is copied into the module's writable part. A module in the jit layout's reservation gets neither
// (map_image leaves its mods off). On the Mac the bytes come from <module>.variants beside the modules and are written in place, a code page made writable for the moment:
// every row of every module's file is read first (mod_rows.h, mod_variants_read), so a role with a row that cannot be read goes in nowhere, as the iPhone has a role whole or
// not at all.
// A data run never touches a word the loader relocated (variant_runs refuses such a mod). mod_variants_one returns the pieces it put in place, and in *did their roles
#include <libkern/OSCacheControl.h>
static int mod_on(const char *e) { const char *v = getenv(e); return v && !strcmp(v, "1"); }
#if TARGET_OS_IPHONE
static int mod_variants_one(module_t *m, int on, int *did) {
    if (g_jit_base && m->base >= g_jit_base && m->base < g_jit_base + g_jit_span) return 0;   // map_image left its mods off (no holes): no data run goes in either, or a mod would be half applied
    unsigned long nt = 0, zv = 0; const uint8_t *v = NULL;
    const mod_var_ent *t = mod_var_table(m, &nt, &v, &zv);
    int n = 0;
    for (int h = 0; h < g_nhole; h++) {   // each held-back code page: the page holding exactly the roles turned on among those touching it, else the module's own
        if (g_hole[h].m != m) continue;
        const uint8_t *page = g_hole[h].own; int mod = 0;
        for (unsigned long i = 0; i < nt; i++) {
            const mod_var_ent *e = &t[i];
            if (e->kind != 0 || e->off != g_hole[h].off || !(on & e->touch) || (on & e->touch) != e->roles) continue;
            if (e->src + 0x4000 > zv || ((uintptr_t)(v + e->src) & 0x3FFF)) die("%s: switchable mod page at %#llx past its section or not on a page", m->name, (unsigned long long)e->off);
            page = v + e->src; mod = 1; *did |= e->roles; break;
        }
        remap_at(m, (vm_address_t)(m->base + g_hole[h].off), page, 0x4000, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
        sys_icache_invalidate(m->base + g_hole[h].off, 0x4000);
        n += mod;
    }
    for (unsigned long i = 0; i < nt; i++) {   // data runs, into the module's writable part
        const mod_var_ent *e = &t[i];
        if (e->kind != 1 || !(on & e->roles)) continue;
        if (e->src + e->len > zv) die("%s: switchable mod entry %lu past its section", m->name, i);
        memcpy(m->base + e->off, v + e->src, e->len); n++; *did |= on & e->roles;
    }
    return n;
}
#else
#include "mod_rows.h"
static dm_mod_rows *g_mod_rows; static unsigned g_mod_skip;   // every module's rows, and the roles with a row that cannot be read in any module's file (mod_variants_read)
// Before any is put in place: every module's <module>.variants, so a role with a row that cannot be read goes in nowhere, never in one module and not another
static void mod_variants_read(int on) {
    g_mod_skip = 0;
    if (!on) return;
    if (!(g_mod_rows = calloc((size_t)(g_nmod > 0 ? g_nmod : 1), sizeof *g_mod_rows))) { LOG("[RED] switchable mods: out of memory; none put in place"); return; }
    for (int i = 0; i < g_nmod; i++) {
        if (g_mod[i].nro) continue;
        char path[1100]; snprintf(path, sizeof path, "%s/%s.variants", g_module_dir, g_mod[i].name);
        FILE *f = fopen(path, "r"); if (!f) continue;
        dm_mod_rows *rows = &g_mod_rows[i];
        dm_mod_rows_read(f, (unsigned)on, rows); fclose(f);
        unsigned bad = rows->bad & (unsigned)on;
        if (bad) LOG("[RED] %s: line %ld cannot be read: %s%s%s not put in place, in any module", path, rows->bad_line[bad & 1 ? 0 : 1], bad & 1 ? "High frame rate" : "", bad == 3 ? " and " : "", bad & 2 ? "Ultrawide" : "");
        g_mod_skip |= bad;
    }
}
static int mod_variants_one(module_t *m, int on, int *did) {
    if (!on || !g_mod_rows) return 0;
    dm_mod_rows *rows = &g_mod_rows[m - g_mod];
    int n = 0;
    for (size_t i = 0; i < rows->n; i++) {
        const dm_mod_row *r = &rows->row[i];
        if (!(on & (int)r->role) || (g_mod_skip & r->role)) continue;
        uint8_t *p = m->base + r->io;
        if (r->code) {   // code: writable for the copy, then read-only executable again
            uint8_t *lo = (uint8_t *)((uintptr_t)p & ~(uintptr_t)0x3FFF), *hi = (uint8_t *)(((uintptr_t)p + r->len + 0x3FFF) & ~(uintptr_t)0x3FFF);
            if (mprotect(lo, hi - lo, PROT_READ | PROT_WRITE)) die("%s: switchable mod: mprotect %p", m->name, lo);
            memcpy(p, r->bytes, r->len);
            if (mprotect(lo, hi - lo, PROT_READ | PROT_EXEC)) die("%s: switchable mod: mprotect %p", m->name, lo);
            sys_icache_invalidate(p, r->len);
        } else memcpy(p, r->bytes, r->len);
        n++; *did |= (int)r->role;
    }
    dm_mod_rows_free(rows);
    return n;
}
#endif
void dm_mod_variants_apply(void) {
    int on = mod_on("DM_MOD_FPS") | mod_on("DM_MOD_ULTRAWIDE") << 1;   // with none on, still called: the iPhone fills its held-back code pages with the modules' own
#if !TARGET_OS_IPHONE
    mod_variants_read(on);
#endif
    for (int i = 0; i < g_nmod; i++) {
        module_t *m = &g_mod[i];
        if (m->nro) continue;
        int did = 0, n = mod_variants_one(m, on, &did);   // did: the roles of the pieces put in place in this module, which may be fewer than those turned on
        if (n) LOG("%s: switchable mods put in place:%s%s (%d pieces)", m->name, did & 1 ? " High frame rate" : "", did & 2 ? " Ultrawide" : "", n);
    }
#if !TARGET_OS_IPHONE
    free(g_mod_rows); g_mod_rows = NULL;   // each module's rows freed as it was put in place (an NRO's never read)
#endif
}

// Plays the role of rtld's InitModules (rtld+0x830): call each module's DT_INIT. The order is reverse of the load list:
// modules later in the list are the ones the earlier ones depend on, so the sdk module's DT_INIT, which constructs the
// libc++ globals (std::cout and friends), runs before main's static initializers, which already write to them. Forward
// order crashed Little Busters! Converted Edition at its first log line (std::ostream::write on an unconstructed cout; upstream acd6bd022).
// The timing is decided by nn::init::Start: after nninitStartup and _init_libc2, before nnMain (the 4th argument callback of Start).
void run_module_inits(void) {
    for (int i = g_nmod - 1; i >= 0; i--) {
        module_t *m = &g_mod[i];
        if (!m->init || m->nro) continue;   // an NRO's init runs when the game loads it (hle_ro.c)
        LOG("%s: DT_INIT +%#llx (init_array %llu entries)", m->name, m->init, m->init_arraysz / 8);
        ((void (*)(void))(m->base + m->init))();
    }
}

// Global runtime lookup (nn::ro::LookupSymbol, seedds/nxnative e1f2c6e, MIT): honor forced HLE replacements when a loaded module defines the symbol,
// while preserving absent optional probes (returning NULL) and direct host access to original guest symbols via guest_sym().
#define DM_FORCE_LOOKUP_LOADED_DEFINED 1
void *dm_force_lookup_loaded(const char *name) {
    if (!name) return NULL;
    pthread_rwlock_wrlock(&g_modules_mu);
    void *raw = loaded_sym(name);
    if (raw && !g_fmask) force_init();
    void *forced = raw ? force_lookup(name) : NULL;
    pthread_rwlock_unlock(&g_modules_mu);
    return forced ? forced : raw;
}
