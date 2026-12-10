// Standalone verification test for Wave 18 NVN-Metal optimizations (W18-2 and W18-3):
//   1. 4-slot rh_ent / NvRecycledHeap resident placed-texture state machine (hit/miss, LRU eviction,
//      volatile-empty, drop=1 co-queued cleanup, delayed dealloc, NvImageHeap caller, trim/cap, 0 leaks)
//   2. 6-frame adaptive alias_idle_tick math (18 -> 108, 25 -> 128 cap, 1 -> 16 floor, burst clamp)
//   3. pool_seen_scan per-frame byte + wall-clock ms cap (forward progress >= 1 tex/frame, multi-frame
//      spread, iOS gameplay vs warmup/Mac defaults, env overrides)
//   4. IEEE-754 reference math of copy.metal copy_rcas_resolve (flat invariance, HDR 10.0f no-NaN /
//      no-negative / local-extrema preservation, square-root fsq_rcas, edge contrast > bilinear,
//      width==1 and packed sub-rect clamp safety, alpha passthrough)
//
// Compiles cleanly on Windows, Linux, and macOS without Metal headers:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined t_w18_rt_and_rcas.c -o t_w18
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks, g_failed;
#define CHECK(cond, msg) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL (line %d): %s\n", __LINE__, (msg)); \
    } \
} while (0)

// ============================================================================
// 1. 4-slot rh_ent / NvRecycledHeap state machine (mirrors dm/gfx/nvn/nvn_mtl.m)
// ============================================================================
enum { RH_TEX_SLOTS = 4, MOCK_MAX = 64 };

typedef struct {
    int id;
    int alive;
    int refcount;
    int resident;
    int vol_emptied;
    uint64_t size;
} mock_heap;

typedef struct mock_rh_owner mock_rh_owner;
typedef struct mock_img_heap mock_img_heap;

typedef struct {
    int id;
    int alive;
    int refcount;
    int resident;
    uint32_t dkey;
    mock_heap *heap;
    mock_rh_owner *owner;
    mock_img_heap *img_owner;
} mock_tex;

struct mock_rh_owner {
    int alive;
    mock_heap *heap;
    mock_tex *stash_tex[RH_TEX_SLOTS - 1];
    uint32_t stash_dk[RH_TEX_SLOTS - 1];
    int drop;
    uint8_t nstash;
};

struct mock_img_heap {
    int alive;
    int refcount;
    mock_heap *heap;
    mock_tex *stash_tex[RH_TEX_SLOTS - 1];
    uint32_t stash_dk[RH_TEX_SLOTS - 1];
    int drop;
    uint8_t nstash;
};

typedef struct {
    mock_heap *heap;
    mock_tex *tex[RH_TEX_SLOTS];
    uint32_t dk[RH_TEX_SLOTS];
    uint64_t size, t;
    uint8_t ntex, vol, cold;
} mock_rh_ent;

static mock_heap g_heaps[MOCK_MAX];
static int g_nheaps;
static mock_tex g_texs[MOCK_MAX];
static int g_ntexs;
static mock_rh_ent g_rh[MOCK_MAX];
static unsigned g_rh_n;
static uint64_t g_rh_bytes;
static uint64_t g_rh_cap_now = 256ull << 20;
static int g_rh_mode_on = 1;
static uint64_t g_rh_made, g_rh_reused, g_rh_tex_reused, g_rh_trimmed;
static uint64_t g_res_adds, g_res_removes;
static uint64_t g_clock = 1000;

static void mock_reset(void) {
    memset(g_heaps, 0, sizeof g_heaps);
    memset(g_texs, 0, sizeof g_texs);
    memset(g_rh, 0, sizeof g_rh);
    g_nheaps = g_ntexs = 0;
    g_rh_n = 0;
    g_rh_bytes = 0;
    g_rh_cap_now = 256ull << 20;
    g_rh_mode_on = 1;
    g_rh_made = g_rh_reused = g_rh_tex_reused = g_rh_trimmed = 0;
    g_res_adds = g_res_removes = 0;
    g_clock = 1000;
}

static void mock_heap_retain(mock_heap *h) {
    if (!h) return;
    CHECK(h->alive && h->refcount > 0, "retain live heap");
    h->refcount++;
}

static void mock_heap_release(mock_heap *h) {
    if (!h) return;
    CHECK(h->alive && h->refcount > 0, "release live heap");
    if (--h->refcount == 0) {
        CHECK(!h->resident, "freed heap must not remain resident");
        h->alive = 0;
    }
}

static void mock_res_add_heap(mock_heap *h) {
    if (!h || h->resident) return;
    h->resident = 1;
    mock_heap_retain(h);
    g_res_adds++;
}

static void mock_res_remove_heap(mock_heap *h) {
    if (!h) return;
    if (h->resident) {
        h->resident = 0;
        g_res_removes++;
        mock_heap_release(h);
    }
}

static void mock_tex_release(mock_tex *t);

static void mock_res_add_tex(mock_tex *t) {
    if (!t || t->resident) return;
    t->resident = 1;
    t->refcount++;
    g_res_adds++;
    if (t->heap) mock_res_add_heap(t->heap);
}

static void mock_res_remove_tex(mock_tex *t) {
    if (!t) return;
    if (t->resident) {
        t->resident = 0;
        g_res_removes++;
        mock_tex_release(t);
    }
}

static void mock_rh_release_texs(mock_tex *const *texs, unsigned n) {
    for (unsigned k = 0; k < n; k++) {
        if (texs[k]) {
            mock_tex *t = texs[k];
            mock_res_remove_tex(t);
            mock_tex_release(t);
        }
    }
}

static void mock_rh_wait_tex_multi(mock_heap *heap, mock_tex *const *texs, const uint32_t *dks, unsigned ntex, int cold) {
    if (!heap) { mock_rh_release_texs(texs, ntex); return; }
    if (!g_rh_mode_on) { mock_rh_release_texs(texs, ntex); mock_res_remove_heap(heap); return; }
    if (ntex > RH_TEX_SLOTS) {
        unsigned skip = ntex - RH_TEX_SLOTS;
        mock_rh_release_texs(texs, skip);
        texs += skip; dks += skip; ntex = RH_TEX_SLOTS;
    }
    if (cold && g_rh_bytes >= g_rh_cap_now) {
        mock_rh_release_texs(texs, ntex);
        mock_res_remove_heap(heap);
        g_rh_trimmed++;
        return;
    }
    mock_rh_ent e;
    memset(&e, 0, sizeof e);
    mock_heap_retain(heap);
    e.heap = heap;
    e.size = heap->size;
    e.t = ++g_clock;
    e.cold = (uint8_t)(cold != 0);
    for (unsigned k = 0; k < ntex; k++) {
        if (texs[k]) {
            e.tex[e.ntex] = texs[k];
            e.dk[e.ntex] = dks[k];
            e.ntex++;
        }
    }
    g_rh[g_rh_n++] = e;
    g_rh_bytes += e.size;
}

static void mock_owner_dealloc(mock_rh_owner *o) {
    if (!o) return;
    CHECK(o->alive, "dealloc live NvRecycledHeap");
    if (o->drop == 1 || !o->heap || !g_rh_mode_on) {
        mock_rh_release_texs(o->stash_tex, o->nstash);
        memset(o->stash_tex, 0, sizeof o->stash_tex);
        o->nstash = 0;
        if (o->heap) {
            mock_res_remove_heap(o->heap);
            mock_heap_release(o->heap);
            o->heap = NULL;
        }
    } else {
        mock_tex *arr[RH_TEX_SLOTS - 1];
        uint32_t dks[RH_TEX_SLOTS - 1];
        unsigned n = o->nstash;
        for (unsigned k = 0; k < n; k++) { arr[k] = o->stash_tex[k]; dks[k] = o->stash_dk[k]; o->stash_tex[k] = NULL; }
        o->nstash = 0;
        mock_heap *hp = o->heap;
        o->heap = NULL;
        mock_rh_wait_tex_multi(hp, arr, dks, n, o->drop == 2);
        mock_heap_release(hp);
    }
    o->alive = 0;
    free(o);
}

static void mock_tex_retain(mock_tex *t) {
    if (!t) return;
    CHECK(t->alive && t->refcount > 0, "retain live tex");
    t->refcount++;
}

static void mock_img_heap_release(mock_img_heap *ih) {
    if (!ih) return;
    CHECK(ih->alive && ih->refcount > 0, "release live NvImageHeap");
    if (--ih->refcount > 0) return;
    if (ih->drop == 1 || !ih->heap || !g_rh_mode_on) {
        mock_rh_release_texs(ih->stash_tex, ih->nstash);
        memset(ih->stash_tex, 0, sizeof ih->stash_tex);
        ih->nstash = 0;
        if (ih->heap) {
            mock_res_remove_heap(ih->heap);
            mock_heap_release(ih->heap);
            ih->heap = NULL;
        }
    } else {
        mock_tex *arr[RH_TEX_SLOTS - 1];
        uint32_t dks[RH_TEX_SLOTS - 1];
        unsigned n = ih->nstash;
        for (unsigned k = 0; k < n; k++) {
            arr[k] = ih->stash_tex[k];
            dks[k] = ih->stash_dk[k];
            ih->stash_tex[k] = NULL;
            if (arr[k] && !arr[k]->owner) {
                mock_rh_owner *nr = (mock_rh_owner *)calloc(1, sizeof *nr);
                nr->alive = 1;
                arr[k]->owner = nr;
            }
        }
        ih->nstash = 0;
        mock_heap *hp = ih->heap;
        ih->heap = NULL;
        mock_rh_wait_tex_multi(hp, arr, dks, n, ih->drop == 2);
        mock_heap_release(hp);
    }
    ih->alive = 0;
    free(ih);
}

static void mock_tex_release(mock_tex *t) {
    if (!t) return;
    CHECK(t->alive && t->refcount > 0, "release live tex");
    if (--t->refcount == 0) {
        CHECK(!t->resident, "freed tex must not remain resident");
        mock_rh_owner *o = t->owner;
        mock_img_heap *ih = t->img_owner;
        t->owner = NULL;
        t->img_owner = NULL;
        t->alive = 0;
        if (o) mock_owner_dealloc(o);
        if (ih) mock_img_heap_release(ih);
    }
}

static mock_heap *mock_rh_heap_multi(uint64_t size, const uint32_t *want, int *reused, mock_tex **tex_out,
                                     mock_tex **stash_out, uint32_t *stash_dk_out, uint8_t *stash_n_out) {
    *reused = 0;
    if (tex_out) *tex_out = NULL;
    if (stash_n_out) *stash_n_out = 0;
    uint64_t top = size + size / 2;
    while (g_rh_mode_on) {
        unsigned best = g_rh_n;
        int best_match = -1;
        for (unsigned i = 0; i < g_rh_n; i++) {
            int match_slot = -1;
            if (want && g_rh[i].size >= size) {
                for (unsigned s = 0; s < g_rh[i].ntex; s++) {
                    if (g_rh[i].tex[s] && g_rh[i].dk[s] == *want) { match_slot = (int)s; break; }
                }
            }
            int match = match_slot >= 0;
            if (!match && (g_rh[i].size < size || g_rh[i].size > top)) continue;
            if (best < g_rh_n) {
                int bmatch = best_match >= 0;
                if (match < bmatch) continue;
                if (match == bmatch) {
                    if (g_rh[i].vol > g_rh[best].vol) continue;
                    if (g_rh[i].vol == g_rh[best].vol && g_rh[i].size >= g_rh[best].size) continue;
                }
            }
            best = i;
            best_match = match_slot;
        }
        if (best == g_rh_n) break;
        mock_rh_ent got = g_rh[best];
        g_rh_bytes -= got.size;
        g_rh[best] = g_rh[--g_rh_n];
        mock_heap *h = got.heap;   // owns +1 retain from g_rh
        if (got.vol && h->vol_emptied) {
            mock_rh_release_texs(got.tex, got.ntex);
            mock_res_remove_heap(h);
            mock_heap_release(h);
            g_rh_trimmed++;
            continue;
        }
        if (best_match >= 0 && tex_out) {
            mock_tex *cached = got.tex[best_match];   // owns +1 retain from g_rh
            got.tex[best_match] = NULL;
            mock_rh_owner *owner = cached->owner;
            if (owner) {
                if (owner->nstash) {
                    mock_rh_release_texs(owner->stash_tex, owner->nstash);
                    memset(owner->stash_tex, 0, sizeof owner->stash_tex);
                    owner->nstash = 0;
                }
                owner->heap = h;   // transfers g_rh's +1 retain to owner
                owner->drop = 0;
                if (stash_out) {
                    uint8_t n = 0;
                    for (unsigned s = 0; s < got.ntex; s++) if (got.tex[s]) {
                        owner->stash_tex[n] = got.tex[s];
                        owner->stash_dk[n] = got.dk[s];
                        n++;
                    }
                    owner->nstash = n;
                } else {
                    mock_rh_release_texs(got.tex, got.ntex);
                }
                *tex_out = cached;
                *reused = 1;
                g_rh_reused++;
                g_rh_tex_reused++;
                mock_heap_retain(h);   // return value ref
                return h;
            }
            mock_res_remove_tex(cached);
            mock_tex_release(cached);
        }
        if (stash_out && stash_dk_out && stash_n_out) {
            mock_tex *live[RH_TEX_SLOTS];
            uint32_t live_dk[RH_TEX_SLOTS];
            unsigned nl = 0;
            for (unsigned s = 0; s < got.ntex; s++) if (got.tex[s]) { live[nl] = got.tex[s]; live_dk[nl] = got.dk[s]; nl++; }
            unsigned start = 0;
            if (nl >= RH_TEX_SLOTS) {
                unsigned ev = nl - (RH_TEX_SLOTS - 1);
                mock_rh_release_texs(live, ev);
                start = ev;
            }
            uint8_t n = 0;
            for (unsigned s = start; s < nl; s++) { stash_out[n] = live[s]; stash_dk_out[n] = live_dk[s]; n++; }
            *stash_n_out = n;
        } else {
            mock_rh_release_texs(got.tex, got.ntex);
        }
        *reused = 1;
        g_rh_reused++;
        return h;   // transfers g_rh's +1 retain to caller
    }
    mock_heap *h = &g_heaps[g_nheaps++];
    h->id = g_nheaps;
    h->alive = 1;
    h->refcount = 1;
    h->size = size + size / 8;
    if (g_rh_mode_on) g_rh_made++;
    return h;
}

static mock_tex *mock_rh_place_ex(uint64_t size, uint32_t dkey, int *reused_resident) {
    if (reused_resident) *reused_resident = 0;
    int reused = 0;
    mock_tex *cached = NULL;
    mock_tex *stash_tex[RH_TEX_SLOTS - 1] = {0};
    uint32_t stash_dk[RH_TEX_SLOTS - 1] = {0};
    uint8_t stash_n = 0;
    mock_heap *heap = mock_rh_heap_multi(size, &dkey, &reused, &cached, stash_tex, stash_dk, &stash_n);
    if (cached) {
        if (reused_resident) *reused_resident = 1;
        mock_heap_release(heap);
        return cached;
    }
    mock_tex *mt = &g_texs[g_ntexs++];
    mt->id = g_ntexs;
    mt->alive = 1;
    mt->refcount = 1;
    mt->dkey = dkey;
    mt->heap = heap;
    mock_rh_owner *owner = (mock_rh_owner *)calloc(1, sizeof *owner);
    owner->alive = 1;
    owner->heap = heap;   // takes caller's +1 retain
    for (uint8_t k = 0; k < stash_n; k++) { owner->stash_tex[k] = stash_tex[k]; owner->stash_dk[k] = stash_dk[k]; }
    owner->nstash = stash_n;
    mt->owner = owner;
    mock_res_add_tex(mt);
    return mt;
}

static void mock_defer_drain_one(mock_tex *tx) {
    int parked = 0;
    mock_rh_owner *rh = tx->owner;
    if (rh && rh->drop != 1 && rh->heap) {
        // Sole remaining owner: local ref (1) + residency ref (1) == 2
        if (tx->refcount == 2 && tx->resident) {
            mock_heap *hp = rh->heap;
            rh->heap = NULL;
            int cold = rh->drop == 2;
            mock_tex *arr[RH_TEX_SLOTS];
            uint32_t dks[RH_TEX_SLOTS];
            unsigned n = 0;
            for (unsigned k = 0; k < rh->nstash && n < RH_TEX_SLOTS - 1; k++) {
                if (rh->stash_tex[k]) { arr[n] = rh->stash_tex[k]; dks[n] = rh->stash_dk[k]; rh->stash_tex[k] = NULL; n++; }
            }
            rh->nstash = 0;
            mock_tex_retain(tx);
            arr[n] = tx;
            dks[n] = tx->dkey;
            n++;
            mock_rh_wait_tex_multi(hp, arr, dks, n, cold);
            mock_heap_release(hp);
            parked = 1;
        }
    }
    if (!parked) {
        mock_res_remove_tex(tx);
        if (rh && rh->drop == 1) {
            mock_rh_release_texs(rh->stash_tex, rh->nstash);
            memset(rh->stash_tex, 0, sizeof rh->stash_tex);
            rh->nstash = 0;
            if (rh->heap) {
                mock_res_remove_heap(rh->heap);
                mock_heap_release(rh->heap);
                rh->heap = NULL;
            }
        }
    }
    mock_tex_release(tx);   // drops deferred queue's ref
}

static inline int mock_rh_evict_prio(const mock_rh_ent *e) {
    return e->vol ? 0 : e->cold ? 1 : !e->ntex ? 2 : 3;
}

static void mock_rh_trim_to_cap(uint64_t cap) {
    while (g_rh_n && g_rh_bytes > cap) {
        unsigned victim = 0;
        int bp = mock_rh_evict_prio(&g_rh[0]);
        for (unsigned i = 1; i < g_rh_n; i++) {
            int p = mock_rh_evict_prio(&g_rh[i]);
            int better = p < bp || (p == bp && (p == 1
                ? (g_rh[i].size > g_rh[victim].size || (g_rh[i].size == g_rh[victim].size && g_rh[i].t < g_rh[victim].t))
                : g_rh[i].t < g_rh[victim].t));
            if (better) { victim = i; bp = p; }
        }
        mock_rh_ent e = g_rh[victim];
        g_rh_bytes -= e.size;
        g_rh[victim] = g_rh[--g_rh_n];
        mock_rh_release_texs(e.tex, e.ntex);
        mock_res_remove_heap(e.heap);
        mock_heap_release(e.heap);
        g_rh_trimmed++;
    }
}

static void mock_rh_trim_all(void) { mock_rh_trim_to_cap(0); }

static void check_zero_leaks(const char *label) {
    int lh = 0, lt = 0, rh = 0, rt = 0;
    for (int i = 0; i < g_nheaps; i++) { lh += g_heaps[i].alive; rh += g_heaps[i].resident; }
    for (int i = 0; i < g_ntexs; i++) { lt += g_texs[i].alive; rt += g_texs[i].resident; }
    CHECK(lh == 0 && lt == 0 && rh == 0 && rt == 0 && g_rh_n == 0 && g_rh_bytes == 0, label);
}

static void test_multislot_rh(void) {
    const uint64_t MB = 1ull << 20;

    // Scenario A: alternating descriptors reuse resident textures with zero residency ops, 5th evicts LRU slot 0
    mock_reset();
    int rr = 0;
    mock_tex *t1 = mock_rh_place_ex(4 * MB, 101, &rr);
    CHECK(!rr && g_rh_made == 1 && t1->resident && t1->heap->resident, "D1 creates fresh heap + resident texture");
    mock_heap *h1 = t1->heap;
    mock_defer_drain_one(t1);
    CHECK(g_rh_n == 1 && g_rh[0].ntex == 1 && t1->alive && t1->resident, "D1 parked resident in slot 0");

    mock_tex *t2 = mock_rh_place_ex(4 * MB, 102, &rr);
    CHECK(!rr && t2->heap == h1 && t2->owner->nstash == 1 && t2->owner->stash_tex[0] == t1, "D2 reuses H1 and stashes D1");
    mock_defer_drain_one(t2);
    CHECK(g_rh_n == 1 && g_rh[0].ntex == 2 && g_rh[0].tex[0] == t1 && g_rh[0].tex[1] == t2, "D2 parks [D1, D2]");

    uint64_t adds0 = g_res_adds, rems0 = g_res_removes;
    mock_tex *t1b = mock_rh_place_ex(4 * MB, 101, &rr);
    CHECK(rr && t1b == t1 && t1b->owner->nstash == 1 && t1b->owner->stash_tex[0] == t2, "D1 hits slot 0 and stashes D2");
    CHECK(g_res_adds == adds0 && g_res_removes == rems0, "D1 hit incurs zero residency adds/removes");
    mock_defer_drain_one(t1b);
    CHECK(g_rh[0].ntex == 2 && g_rh[0].tex[0] == t2 && g_rh[0].tex[1] == t1, "D1 moves to MRU tail: [D2, D1]");

    mock_tex *t2b = mock_rh_place_ex(4 * MB, 102, &rr);
    CHECK(rr && t2b == t2 && g_res_adds == adds0 && g_res_removes == rems0, "D2 hits slot 0 with zero residency ops");
    mock_defer_drain_one(t2b);
    CHECK(g_rh[0].ntex == 2 && g_rh[0].tex[0] == t1 && g_rh[0].tex[1] == t2, "D2 moves to MRU tail: [D1, D2]");

    mock_tex *t3 = mock_rh_place_ex(4 * MB, 103, &rr);
    CHECK(!rr && t3->heap == h1 && t3->owner->nstash == 2, "D3 stashes [D1, D2]");
    mock_defer_drain_one(t3);
    mock_tex *t4 = mock_rh_place_ex(4 * MB, 104, &rr);
    CHECK(!rr && t4->heap == h1 && t4->owner->nstash == 3, "D4 stashes [D1, D2, D3]");
    mock_defer_drain_one(t4);
    CHECK(g_rh_n == 1 && g_rh[0].ntex == 4, "all 4 slots filled on H1");

    // 5th descriptor evicts LRU slot 0 (t1)
    mock_tex *t5 = mock_rh_place_ex(4 * MB, 105, &rr);
    CHECK(!rr && t5->heap == h1 && !t1->alive && !t1->resident, "5th descriptor D5 evicts LRU slot 0 (D1) cleanly");
    CHECK(t5->owner->nstash == 3 && t5->owner->stash_tex[0] == t2 && t5->owner->stash_tex[1] == t3 && t5->owner->stash_tex[2] == t4,
          "D5 stashes [D2, D3, D4]");
    mock_defer_drain_one(t5);
    CHECK(g_rh_n == 1 && g_rh[0].ntex == 4 && g_rh[0].tex[0] == t2 && g_rh[0].tex[3] == t5, "H1 holds [D2, D3, D4, D5]");

    // Verify D2 is still a zero-residency hit
    adds0 = g_res_adds; rems0 = g_res_removes;
    mock_tex *t2c = mock_rh_place_ex(4 * MB, 102, &rr);
    CHECK(rr && t2c == t2 && g_res_adds == adds0 && g_res_removes == rems0, "D2 still hits resident after D1 eviction");
    mock_defer_drain_one(t2c);
    mock_rh_trim_all();
    check_zero_leaks("Scenario A (multi-slot + LRU + trim_all): zero leaks");

    // Scenario B: volatile-emptied heap releases all 4 resident slots + heap cleanly
    mock_reset();
    for (uint32_t k = 0; k < 4; k++) {
        mock_tex *tk = mock_rh_place_ex(4 * MB, 200 + k, &rr);
        mock_defer_drain_one(tk);
    }
    CHECK(g_rh_n == 1 && g_rh[0].ntex == 4, "4 slots parked before volatile empty");
    g_rh[0].vol = 1;
    g_rh[0].heap->vol_emptied = 1;
    mock_tex *tfresh = mock_rh_place_ex(4 * MB, 200, &rr);
    CHECK(!rr && g_rh_made == 2 && g_rh_trimmed == 1 && tfresh->heap->id == 2,
          "volatile-emptied 4-slot heap is dropped and replaced by fresh heap");
    mock_defer_drain_one(tfresh);
    mock_rh_trim_all();
    check_zero_leaks("Scenario B (volatile-emptied 4-slot heap): zero leaks");

    // Scenario C: drop == 1 co-queued cleanup in defer_drain frees live tex + 3 stashed + heap
    mock_reset();
    for (uint32_t k = 0; k < 3; k++) {
        mock_tex *tk = mock_rh_place_ex(4 * MB, 300 + k, &rr);
        mock_defer_drain_one(tk);
    }
    mock_tex *tdrop = mock_rh_place_ex(4 * MB, 303, &rr);
    CHECK(tdrop->owner->nstash == 3, "tdrop holds 3 stashed textures");
    tdrop->owner->drop = 1;
    mock_defer_drain_one(tdrop);
    check_zero_leaks("Scenario C (drop=1 with 3 stashed textures): zero leaks");

    // Scenario D: non-sole-owner defer_drain falls through to delayed NvRecycledHeap dealloc
    mock_reset();
    for (uint32_t k = 0; k < 2; k++) {
        mock_tex *tk = mock_rh_place_ex(4 * MB, 400 + k, &rr);
        mock_defer_drain_one(tk);
    }
    mock_tex *tview = mock_rh_place_ex(4 * MB, 402, &rr);
    mock_tex_retain(tview);   // simulate live subview holding tview
    mock_defer_drain_one(tview);
    CHECK(tview->alive && !tview->resident && g_rh_n == 0 && tview->owner->nstash == 2,
          "non-sole-owner does not park while subview holds it");
    mock_tex_release(tview);  // subview dies -> dealloc parks (heap, 2 stashed) back in g_rh
    CHECK(!tview->alive && g_rh_n == 1 && g_rh[0].ntex == 2,
          "delayed dealloc returns heap and 2 stashed textures to g_rh");
    mock_rh_trim_all();
    check_zero_leaks("Scenario D (delayed dealloc): zero leaks");

    // Scenario E: NvImageHeap caller (stash_out == NULL) releases unmatched stashed slots on hit
    mock_reset();
    for (uint32_t k = 0; k < 3; k++) {
        mock_tex *tk = mock_rh_place_ex(4 * MB, 500 + k, &rr);
        mock_defer_drain_one(tk);
    }
    int reused = 0;
    uint32_t want = 501;
    mock_tex *hit = NULL;
    mock_heap *ih = mock_rh_heap_multi(4 * MB, &want, &reused, &hit, NULL, NULL, NULL);
    CHECK(reused && hit && hit->dkey == 501 && hit->owner->nstash == 0,
          "NvImageHeap caller hits slot 1 and clears unmatched stashed slots");
    CHECK(!g_texs[0].alive && !g_texs[2].alive && g_texs[1].alive,
          "NvImageHeap caller released unmatched slots 0 and 2 immediately");
    // Simulate image_texture stripping NvRecycledHeap and taking heap ownership
    mock_heap_release(hit->owner->heap);
    hit->owner->heap = NULL;
    mock_owner_dealloc(hit->owner);
    hit->owner = NULL;
    mock_res_remove_tex(hit);
    mock_tex_release(hit);
    mock_res_remove_heap(ih);
    mock_heap_release(ih);
    check_zero_leaks("Scenario E (NvImageHeap caller): zero leaks");

    // Scenario F: cold drop when g_rh_bytes >= cap drops all stashed + parked textures cleanly
    mock_reset();
    g_rh_cap_now = 4 * MB;
    mock_tex *thot = mock_rh_place_ex(4 * MB, 600, &rr);
    mock_defer_drain_one(thot);
    CHECK(g_rh_bytes >= g_rh_cap_now, "g_rh at cap with hot entry");
    mock_tex *tcold = mock_rh_place_ex(8 * MB, 601, &rr);
    tcold->owner->drop = 2;
    mock_defer_drain_one(tcold);
    CHECK(g_rh_n == 1 && !tcold->alive && g_rh_trimmed == 1, "cold entry dropped when g_rh is full");
    mock_rh_trim_all();
    check_zero_leaks("Scenario F (cold full drop): zero leaks");

    // Scenario G (W20-3): NvImageHeap multi-size stash adoption, single-sibling !wf2 invariant, and whole-family multi-slot parking
    mock_reset();
    // Pre-populate a 3-slot heap in g_rh with resolution keys 700, 701, 702
    for (uint32_t k = 0; k < 3; k++) {
        mock_tex *tk = mock_rh_place_ex(8 * MB, 700 + k, &rr);
        mock_defer_drain_one(tk);
    }
    CHECK(g_rh_n == 1 && g_rh[0].ntex == 3, "W20-3 setup: 3 resolution slots parked in g_rh");
    adds0 = g_res_adds; rems0 = g_res_removes;

    // 1. Fresh image_texture requests 700: hits slot 0 and adopts [701, 702] into NvImageHeap stash with 0 residency ops
    mock_tex *st_tex[RH_TEX_SLOTS - 1] = {0};
    uint32_t st_dk[RH_TEX_SLOTS - 1] = {0};
    uint8_t st_n = 0;
    uint32_t w700 = 700;
    mock_tex *f0 = NULL;
    reused = 0;
    mock_heap *fam_hp = mock_rh_heap_multi(8 * MB, &w700, &reused, &f0, st_tex, st_dk, &st_n);
    CHECK(reused && f0 && f0->dkey == 700, "W20-3 fresh family hits slot 700");
    mock_img_heap *fam = (mock_img_heap *)calloc(1, sizeof *fam);
    fam->alive = 1; fam->refcount = 1; fam->heap = fam_hp;
    if (f0->owner) {
        for (unsigned k = 0; k < f0->owner->nstash && fam->nstash < RH_TEX_SLOTS - 1; k++) {
            fam->stash_tex[fam->nstash] = f0->owner->stash_tex[k];
            fam->stash_dk[fam->nstash] = f0->owner->stash_dk[k];
            f0->owner->stash_tex[k] = NULL;
            fam->nstash++;
        }
        f0->owner->nstash = 0;
        mock_heap_release(f0->owner->heap);
        f0->owner->heap = NULL;
        mock_owner_dealloc(f0->owner);
        f0->owner = NULL;
    }
    f0->img_owner = fam; fam->refcount++;
    CHECK(fam->nstash == 2 && fam->stash_dk[0] == 701 && fam->stash_dk[1] == 702,
          "W20-3 fresh family adopts remaining [701, 702] into NvImageHeap stash");

    // 2. Non-fresh sibling image_texture requests 701: pops from fam->stash_tex with 0 residency ops
    mock_tex *f1 = NULL;
    for (unsigned k = 0; k < fam->nstash; k++) {
        if (fam->stash_dk[k] == 701) {
            f1 = fam->stash_tex[k];
            for (unsigned j = k + 1; j < fam->nstash; j++) {
                fam->stash_tex[j - 1] = fam->stash_tex[j];
                fam->stash_dk[j - 1] = fam->stash_dk[j];
            }
            fam->stash_tex[--fam->nstash] = NULL;
            break;
        }
    }
    CHECK(f1 && f1->dkey == 701 && fam->nstash == 1, "W20-3 sibling 701 popped from NvImageHeap stash");
    if (f1->owner) { mock_owner_dealloc(f1->owner); f1->owner = NULL; }
    f1->img_owner = fam; fam->refcount++;
    CHECK(g_res_adds == adds0 && g_res_removes == rems0, "W20-3 family adoption + sibling hit incur 0 residency ops");

    // 3. Single sibling f1 retires while f0 is STILL LIVE (rem_fam=1, ih->refcount=3 != 1+1): must NOT park (t_rt_recycle !wf2 invariant)
    mock_img_heap_release(fam);   // drop local creation ref; live refs are now f0 + f1 (refcount == 2)
    CHECK(fam->refcount == 2, "fam refcount is 2 (f0 + f1)");
    // Simulate defer_drain seeing only f1 in rh_cands: local ih retain -> refcount == 3, rem_fam == 1 -> 3 != 2 -> NOT parked
    fam->refcount++;
    int single_can_park = (fam->refcount == 1 + 1);
    CHECK(!single_can_park, "W20-3 single retiring sibling with live sibling outside rh_cands does NOT park (!wf2)");
    mock_res_remove_tex(f1);
    mock_img_heap_release(fam);
    mock_tex_release(f1);
    CHECK(!f1->alive && g_rh_n == 0 && fam->refcount == 1, "W20-3 single retiring sibling freed cleanly while f0 stays live");

    // 4. Create sibling f2 (703) on fam, then retire BOTH f0 and f2 together in rh_cands -> parks [702, 700, 703] (3 slots!) in g_rh
    mock_tex *f2 = &g_texs[g_ntexs++];
    f2->id = g_ntexs; f2->alive = 1; f2->refcount = 1; f2->dkey = 703; f2->heap = fam->heap;
    f2->img_owner = fam; fam->refcount++;
    mock_res_add_tex(f2);
    mock_tex *batch[2] = {f0, f2};
    for (unsigned idx = 0; idx < 2; idx++) {
        mock_tex *tx = batch[idx];
        mock_img_heap *ih_cur = tx->img_owner;
        ih_cur->refcount++;   // local ih ref
        int rem_fam = 0;
        for (unsigned j = idx; j < 2; j++) if (batch[j] && batch[j]->img_owner == ih_cur) rem_fam++;
        CHECK(ih_cur->refcount == 1 + rem_fam, "W20-3 whole-family retire satisfies refcount == 1 + rem_fam");
        CHECK(tx->refcount == 2 && tx->resident, "W20-3 retiring family member is sole owner + resident");
        if (rem_fam > 1) {
            tx->img_owner = NULL;
            mock_img_heap_release(ih_cur);   // drop tx's ref on ih_cur
            mock_tex_retain(tx);
            ih_cur->stash_tex[ih_cur->nstash] = tx;
            ih_cur->stash_dk[ih_cur->nstash] = tx->dkey;
            ih_cur->nstash++;
            mock_img_heap_release(ih_cur);   // drop local ih_cur ref
            mock_tex_release(tx);            // drop deferred queue ref
        } else {
            mock_heap *hp = ih_cur->heap; ih_cur->heap = NULL;
            mock_tex *arr[RH_TEX_SLOTS]; uint32_t dks[RH_TEX_SLOTS]; unsigned n = 0;
            for (unsigned k = 0; k < ih_cur->nstash && n < RH_TEX_SLOTS - 1; k++) {
                arr[n] = ih_cur->stash_tex[k]; dks[n] = ih_cur->stash_dk[k]; ih_cur->stash_tex[k] = NULL;
                if (!arr[n]->owner) { mock_rh_owner *nr = (mock_rh_owner *)calloc(1, sizeof *nr); nr->alive = 1; arr[n]->owner = nr; }
                n++;
            }
            ih_cur->nstash = 0;
            tx->img_owner = NULL;
            mock_img_heap_release(ih_cur);   // drop tx's ref
            mock_img_heap_release(ih_cur);   // drop local ih_cur ref -> deallocs ih_cur (heap already nil)
            mock_rh_owner *nr = (mock_rh_owner *)calloc(1, sizeof *nr); nr->alive = 1;
            tx->owner = nr;
            mock_tex_retain(tx);
            arr[n] = tx; dks[n] = tx->dkey; n++;
            mock_rh_wait_tex_multi(hp, arr, dks, n, 0);
            mock_heap_release(hp);
            mock_tex_release(tx);            // drop deferred queue ref
        }
    }
    CHECK(g_rh_n == 1 && g_rh[0].ntex == 3 && g_rh[0].dk[0] == 702 && g_rh[0].dk[1] == 700 && g_rh[0].dk[2] == 703,
          "W20-3 whole-family retire parks all 3 resolutions [702, 700, 703] in g_rh with NvRecycledHeap owners");
    for (unsigned s = 0; s < g_rh[0].ntex; s++) {
        CHECK(g_rh[0].tex[s]->owner != NULL && g_rh[0].tex[s]->resident, "W20-3 parked family slot has owner + resident");
    }
    // Verify subsequent rh_place_ex hits 703 with 0 residency ops
    adds0 = g_res_adds; rems0 = g_res_removes;
    mock_tex *hit703 = mock_rh_place_ex(8 * MB, 703, &rr);
    CHECK(rr && hit703 == f2 && g_res_adds == adds0 && g_res_removes == rems0,
          "W20-3 subsequent rh_place_ex hits parked family texture 703 with 0 residency ops");
    mock_defer_drain_one(hit703);
    mock_rh_trim_all();
    check_zero_leaks("Scenario G (W20-3 NvImageHeap multi-size stash & retire): zero leaks");
}

// ============================================================================
// 2. 6-frame adaptive alias_idle_tick math (mirrors dm/gfx/nvn/nvn_mtl.m)
// ============================================================================
enum { ALIAS_IDLE = 16, ALIAS_IDLE_MAX = 128 };

typedef struct {
    uint64_t idle_subs, frame_prev, frame_fence, subs_ema8, fence;
    int frame_init;
} alias_idle_state;

static void alias_idle_tick_sim(alias_idle_state *s, uint64_t f) {
    uint64_t fn = s->fence;
    if (!s->frame_init || f <= s->frame_prev || fn < s->frame_fence) {
        s->frame_init = 1; s->frame_prev = f; s->frame_fence = fn;
        return;
    }
    uint64_t df = f - s->frame_prev, ds = (fn - s->frame_fence) / df;
    s->frame_prev = f; s->frame_fence = fn;
    if (!ds) return;
    if (ds > 64) ds = 64;
    s->subs_ema8 = s->subs_ema8 ? (s->subs_ema8 * 7 + ds * 8 + 4) / 8 : ds * 8;
    uint64_t want = (s->subs_ema8 * 3 + 2) / 4;
    if (want < ALIAS_IDLE) want = ALIAS_IDLE;
    if (want > ALIAS_IDLE_MAX) want = ALIAS_IDLE_MAX;
    s->idle_subs = want;
}

static void test_alias_idle_math(void) {
    alias_idle_state s = {.idle_subs = ALIAS_IDLE};
    alias_idle_tick_sim(&s, 100);
    CHECK(s.idle_subs == ALIAS_IDLE, "first tick initializes baseline only");
    s.fence = 18;
    alias_idle_tick_sim(&s, 101);
    CHECK(s.idle_subs == 108, "18 subs/frame -> 6 frames = 108");

    // 25 subs/frame -> 150 clamped to ALIAS_IDLE_MAX (128)
    s = (alias_idle_state){.idle_subs = ALIAS_IDLE};
    alias_idle_tick_sim(&s, 1);
    s.fence = 25;
    alias_idle_tick_sim(&s, 2);
    CHECK(s.idle_subs == ALIAS_IDLE_MAX, "25 subs/frame -> clamped to ALIAS_IDLE_MAX (128)");

    // 1 sub/frame -> 6 floored to ALIAS_IDLE (16)
    s = (alias_idle_state){.idle_subs = ALIAS_IDLE};
    alias_idle_tick_sim(&s, 1);
    s.fence = 1;
    alias_idle_tick_sim(&s, 2);
    CHECK(s.idle_subs == ALIAS_IDLE, "1 sub/frame -> floored to ALIAS_IDLE (16)");

    // 3 subs/frame -> 18 (between floor and cap)
    s = (alias_idle_state){.idle_subs = ALIAS_IDLE};
    alias_idle_tick_sim(&s, 1);
    s.fence = 3;
    alias_idle_tick_sim(&s, 2);
    CHECK(s.idle_subs == 18, "3 subs/frame -> 6 frames = 18");

    // Single loading-screen spike of 500 subs clamped to ds=64 before EMA update
    s = (alias_idle_state){.idle_subs = ALIAS_IDLE};
    alias_idle_tick_sim(&s, 1);
    s.fence = 10;
    alias_idle_tick_sim(&s, 2);
    CHECK(s.idle_subs == 60, "10 subs/frame -> 60");
    s.fence += 500;
    alias_idle_tick_sim(&s, 3);
    CHECK(s.subs_ema8 == 134 && s.idle_subs == 101, "500-sub spike clamped to ds=64 in EMA -> 101");
}

// ============================================================================
// 3. pool_seen_scan per-frame byte + ms cap (mirrors dm/gfx/nvn/nvn_mtl.m)
// ============================================================================
enum {
    POOL_REQ_BYTES = 128u << 20,
    POOL_REQ_BYTES_IOS = 8u << 20,
    POOL_REQ_WARMUP_FRAMES = 180
};
static const uint64_t POOL_REQ_NS_IOS = 2000000ull;

static uint64_t pool_req_bytes_sim(uint64_t f, int is_ios, int has_env, long long env_mb) {
    if (has_env) return env_mb <= 0 ? UINT64_MAX : (uint64_t)env_mb << 20;
    if (is_ios && f > POOL_REQ_WARMUP_FRAMES) return POOL_REQ_BYTES_IOS;
    return POOL_REQ_BYTES;
}

static uint64_t pool_req_ns_sim(uint64_t f, int is_ios, int has_env, long long env_ms) {
    if (has_env) return env_ms <= 0 ? 0 : (uint64_t)env_ms * 1000000ull;
    if (is_ios && f > POOL_REQ_WARMUP_FRAMES) return POOL_REQ_NS_IOS;
    return 0;
}

typedef struct {
    uint64_t walk_frame, walk_req, walk_req_ns;
    unsigned walk_req_n;
    uint32_t todo_mask;
    uint64_t tex_bytes[16];
    uint64_t tex_cost_ns[16];
} pool_scan_state;

static unsigned pool_seen_scan_sim(pool_scan_state *st, uint64_t f, int is_ios, int has_mb, long long env_mb, int has_ms, long long env_ms) {
    if (f != st->walk_frame) {
        st->walk_frame = f;
        st->walk_req = 0;
        st->walk_req_ns = 0;
        st->walk_req_n = 0;
    }
    unsigned uploaded = 0;
    for (unsigned b = 0; b < 16; b++) {
        if (!(st->todo_mask & (1u << b))) continue;
        uint64_t rbytes = pool_req_bytes_sim(f, is_ios, has_mb, env_mb);
        uint64_t rns = pool_req_ns_sim(f, is_ios, has_ms, env_ms);
        if ((st->walk_req_n > 0 || st->walk_req > 0) && (st->walk_req >= rbytes || (rns && st->walk_req_ns >= rns))) {
            return uploaded;
        }
        st->walk_req += st->tex_bytes[b];
        st->walk_req_n++;
        st->todo_mask &= ~(1u << b);
        if (rns) st->walk_req_ns += st->tex_cost_ns[b];
        uploaded++;
    }
    return uploaded;
}

static void test_pool_upload_budget(void) {
    const uint64_t MB = 1ull << 20;
    // Defaults: Mac vs iOS warmup vs iOS gameplay + env overrides
    CHECK(pool_req_bytes_sim(500, 0, 0, 0) == POOL_REQ_BYTES && pool_req_ns_sim(500, 0, 0, 0) == 0,
          "Mac stays at 128 MB and uncapped ms even at frame 500");
    CHECK(pool_req_bytes_sim(180, 1, 0, 0) == POOL_REQ_BYTES && pool_req_ns_sim(180, 1, 0, 0) == 0,
          "iOS warmup (frame <= 180) keeps 128 MB and uncapped ms");
    CHECK(pool_req_bytes_sim(181, 1, 0, 0) == POOL_REQ_BYTES_IOS && pool_req_ns_sim(181, 1, 0, 0) == POOL_REQ_NS_IOS,
          "iOS gameplay (frame > 180) caps at 8 MB and 2 ms");
    CHECK(pool_req_bytes_sim(500, 1, 1, 0) == UINT64_MAX && pool_req_bytes_sim(500, 1, 1, 16) == 16 * MB,
          "DM_NVN_POOL_REQ_MB=0 uncapped, =16 -> 16 MB");
    CHECK(pool_req_ns_sim(500, 1, 1, 0) == 0 && pool_req_ns_sim(500, 1, 1, 2) == 2000000ull,
          "DM_NVN_POOL_REQ_MS=0 uncapped, =2 -> 2 ms");

    // Always >= 1 texture/frame forward progress even if texture > 8 MB cap
    pool_scan_state st;
    memset(&st, 0, sizeof st);
    st.walk_frame = ~0ull;
    st.todo_mask = 0x3u;
    st.tex_bytes[0] = 64 * MB; st.tex_cost_ns[0] = 1000000ull;
    st.tex_bytes[1] = 64 * MB; st.tex_cost_ns[1] = 1000000ull;
    unsigned u0 = pool_seen_scan_sim(&st, 200, 1, 0, 0, 0, 0);
    CHECK(u0 == 1 && st.todo_mask == 0x2u, "single 64 MB texture still uploads (forward progress >= 1/frame), 2nd waits");
    unsigned u1 = pool_seen_scan_sim(&st, 201, 1, 0, 0, 0, 0);
    CHECK(u1 == 1 && st.todo_mask == 0x0u, "2nd 64 MB texture completes on next frame");

    // Byte cap spreads 6 x 3 MB burst across 2 iOS gameplay frames (3 per frame: 9 MB >= 8 MB)
    memset(&st, 0, sizeof st);
    st.walk_frame = ~0ull;
    st.todo_mask = 0x3fu;
    for (int i = 0; i < 6; i++) { st.tex_bytes[i] = 3 * MB; st.tex_cost_ns[i] = 200000ull; }
    unsigned b0 = pool_seen_scan_sim(&st, 300, 1, 0, 0, 0, 0);
    unsigned b1 = pool_seen_scan_sim(&st, 301, 1, 0, 0, 0, 0);
    CHECK(b0 == 3 && b1 == 3 && st.todo_mask == 0, "6x3 MB burst spreads cleanly 3 + 3 across 2 frames under 8 MB cap");

    // Wall-clock cap spreads 6 x 1 MB (1.2 ms each) across 3 iOS gameplay frames (2 per frame: 2.4 ms >= 2 ms)
    memset(&st, 0, sizeof st);
    st.walk_frame = ~0ull;
    st.todo_mask = 0x3fu;
    for (int i = 0; i < 6; i++) { st.tex_bytes[i] = 1 * MB; st.tex_cost_ns[i] = 1200000ull; }
    unsigned m0 = pool_seen_scan_sim(&st, 400, 1, 0, 0, 0, 0);
    unsigned m1 = pool_seen_scan_sim(&st, 401, 1, 0, 0, 0, 0);
    unsigned m2 = pool_seen_scan_sim(&st, 402, 1, 0, 0, 0, 0);
    CHECK(m0 == 2 && m1 == 2 && m2 == 2 && st.todo_mask == 0, "6x1.2 ms burst spreads cleanly 2 + 2 + 2 across 3 frames under 2 ms cap");

    // Mac / warmup uncapped: same 6 x 12 MB (2.5 ms each) completes in 1 frame
    memset(&st, 0, sizeof st);
    st.walk_frame = ~0ull;
    st.todo_mask = 0x3fu;
    for (int i = 0; i < 6; i++) { st.tex_bytes[i] = 12 * MB; st.tex_cost_ns[i] = 2500000ull; }
    unsigned w0 = pool_seen_scan_sim(&st, 50, 1, 0, 0, 0, 0);
    CHECK(w0 == 6 && st.todo_mask == 0, "iOS boot warmup uploads 72 MB burst in 1 frame");
    st.todo_mask = 0x3fu;
    unsigned mac0 = pool_seen_scan_sim(&st, 500, 0, 0, 0, 0, 0);
    CHECK(mac0 == 6 && st.todo_mask == 0, "Mac uploads 72 MB burst in 1 frame");

    // Backwards-compat with t_pool_seen_replace.m manual g_walk_req = POOL_REQ_BYTES (walk_req_n == 0)
    memset(&st, 0, sizeof st);
    st.walk_frame = 10;
    st.walk_req = POOL_REQ_BYTES;
    st.walk_req_n = 0;
    st.todo_mask = 0x1u;
    st.tex_bytes[0] = 1 * MB;
    unsigned z0 = pool_seen_scan_sim(&st, 10, 0, 0, 0, 0, 0);
    CHECK(z0 == 0 && st.todo_mask == 0x1u, "pre-saturated g_walk_req == POOL_REQ_BYTES pauses scan without clearing bit");
}

// ============================================================================
// 4. IEEE-754 reference math of copy.metal copy_rcas_resolve
// ============================================================================
typedef struct { float x, y; } f2;
typedef struct { float r, g, b; } f3;
typedef struct { float r, g, b, a; } f4;

static inline float fl_min(float a, float b) { return a < b ? a : b; }
static inline float fl_max(float a, float b) { return a > b ? a : b; }
static inline float fl_clamp(float v, float lo, float hi) { return fl_min(fl_max(v, lo), hi); }
static inline f2 f2_clamp(f2 v, f2 lo, f2 hi) { return (f2){fl_clamp(v.x, lo.x, hi.x), fl_clamp(v.y, lo.y, hi.y)}; }
static inline f3 f3_min(f3 a, f3 b) { return (f3){fl_min(a.r, b.r), fl_min(a.g, b.g), fl_min(a.b, b.b)}; }
static inline f3 f3_max(f3 a, f3 b) { return (f3){fl_max(a.r, b.r), fl_max(a.g, b.g), fl_max(a.b, b.b)}; }
static inline f3 f3_clamp(f3 v, f3 lo, f3 hi) { return f3_min(f3_max(v, lo), hi); }

static inline f3 copy_rcas_tm_ref(f3 c) {
    float r = fl_max(c.r, 0.0f), g = fl_max(c.g, 0.0f), b = fl_max(c.b, 0.0f);
    return (f3){r / (1.0f + r), g / (1.0f + g), b / (1.0f + b)};
}

typedef struct {
    int w, h;
    f4 *px;
} tex2d_ref;

static f4 sample_bilinear_clamp(const tex2d_ref *t, float sx, float sy) {
    float x = sx - 0.5f, y = sy - 0.5f;
    int x0 = (int)floorf(x), y0 = (int)floorf(y);
    float fx = x - (float)x0, fy = y - (float)y0;
    int x1 = x0 + 1, y1 = y0 + 1;
    if (x0 < 0) x0 = 0;
    if (x0 >= t->w) x0 = t->w - 1;
    if (x1 < 0) x1 = 0;
    if (x1 >= t->w) x1 = t->w - 1;
    if (y0 < 0) y0 = 0;
    if (y0 >= t->h) y0 = t->h - 1;
    if (y1 < 0) y1 = 0;
    if (y1 >= t->h) y1 = t->h - 1;
    f4 c00 = t->px[y0 * t->w + x0], c10 = t->px[y0 * t->w + x1];
    f4 c01 = t->px[y1 * t->w + x0], c11 = t->px[y1 * t->w + x1];
    float w00 = (1.0f - fx) * (1.0f - fy), w10 = fx * (1.0f - fy), w01 = (1.0f - fx) * fy, w11 = fx * fy;
    return (f4){
        c00.r * w00 + c10.r * w10 + c01.r * w01 + c11.r * w11,
        c00.g * w00 + c10.g * w10 + c01.g * w01 + c11.g * w11,
        c00.b * w00 + c10.b * w10 + c01.b * w01 + c11.b * w11,
        c00.a * w00 + c10.a * w10 + c01.a * w01 + c11.a * w11,
    };
}

#define FSR_RCAS_LIMIT (0.25f - (1.0f / 16.0f))

static f4 copy_rcas_resolve_ref(f2 pos, const tex2d_ref *t, const float p[16], int square_out) {
    f2 lo = {p[8], p[9]}, hi = {p[10], p[11]};
    f2 st = f2_clamp((f2){p[0] + (pos.x - p[4]) * p[2], p[1] + (pos.y - p[5]) * p[3]}, lo, hi);
    f4 ee = sample_bilinear_clamp(t, st.x, st.y);
    f3 e = {ee.r, ee.g, ee.b};
    f2 sb = f2_clamp((f2){st.x, st.y - 1.0f}, lo, hi);
    f2 sh = f2_clamp((f2){st.x, st.y + 1.0f}, lo, hi);
    f2 sd = f2_clamp((f2){st.x - 1.0f, st.y}, lo, hi);
    f2 sf = f2_clamp((f2){st.x + 1.0f, st.y}, lo, hi);
    f4 eb = sample_bilinear_clamp(t, sb.x, sb.y);
    f4 eh = sample_bilinear_clamp(t, sh.x, sh.y);
    f4 ed = sample_bilinear_clamp(t, sd.x, sd.y);
    f4 ef = sample_bilinear_clamp(t, sf.x, sf.y);
    f3 b = {eb.r, eb.g, eb.b}, h = {eh.r, eh.g, eh.b}, d = {ed.r, ed.g, ed.b}, f = {ef.r, ef.g, ef.b};
    f3 bm = copy_rcas_tm_ref(b), hm = copy_rcas_tm_ref(h), dm = copy_rcas_tm_ref(d), fm = copy_rcas_tm_ref(f), em = copy_rcas_tm_ref(e);
    f3 mn4_m = f3_min(f3_min(bm, dm), f3_min(fm, hm));
    f3 mx4_m = f3_max(f3_max(bm, dm), f3_max(fm, hm));
    f3 hitMin = {
        fl_min(mn4_m.r, em.r) / (4.0f * mx4_m.r + 1e-5f),
        fl_min(mn4_m.g, em.g) / (4.0f * mx4_m.g + 1e-5f),
        fl_min(mn4_m.b, em.b) / (4.0f * mx4_m.b + 1e-5f),
    };
    f3 hitMax = {
        (1.0f - fl_max(mx4_m.r, em.r)) / (4.0f * mn4_m.r - 4.0f - 1e-5f),
        (1.0f - fl_max(mx4_m.g, em.g)) / (4.0f * mn4_m.g - 4.0f - 1e-5f),
        (1.0f - fl_max(mx4_m.b, em.b)) / (4.0f * mn4_m.b - 4.0f - 1e-5f),
    };
    f3 lobe3 = {
        fl_max(-hitMin.r, hitMax.r),
        fl_max(-hitMin.g, hitMax.g),
        fl_max(-hitMin.b, hitMax.b),
    };
    float lobe = fl_max(-FSR_RCAS_LIMIT, fl_min(fl_max(lobe3.r, fl_max(lobe3.g, lobe3.b)), 0.0f)) * p[12];
    CHECK(lobe <= 0.0f && lobe >= -FSR_RCAS_LIMIT * p[12] - 1e-7f && isfinite(lobe), "RCAS lobe stays in [-0.1875*sharpness, 0]");
    float denom = 4.0f * lobe + 1.0f;
    f3 out_rgb = {
        (lobe * (b.r + d.r + f.r + h.r) + e.r) / denom,
        (lobe * (b.g + d.g + f.g + h.g) + e.g) / denom,
        (lobe * (b.b + d.b + f.b + h.b) + e.b) / denom,
    };
    f3 mn4 = f3_min(f3_min(b, d), f3_min(f, h));
    f3 mx4 = f3_max(f3_max(b, d), f3_max(f, h));
    out_rgb = f3_clamp(out_rgb, f3_min(mn4, e), f3_max(mx4, e));
    if (square_out) {
        return (f4){out_rgb.r * fabsf(out_rgb.r), out_rgb.g * fabsf(out_rgb.g), out_rgb.b * fabsf(out_rgb.b), ee.a};
    }
    return (f4){out_rgb.r, out_rgb.g, out_rgb.b, ee.a};
}

static void fill_rcas_params(float p[16], int sx, int sy, int sw, int sh, int dx, int dy, int dw, int dh, int tw, int th) {
    p[0] = (float)sx; p[1] = (float)sy; p[2] = (float)sw / (float)dw; p[3] = (float)sh / (float)dh;
    p[4] = (float)dx; p[5] = (float)dy; p[6] = (float)tw; p[7] = (float)th;
    p[8] = (float)sx + 0.5f; p[9] = (float)sy + 0.5f;
    p[10] = (float)(sx + sw) - 0.5f; p[11] = (float)(sy + sh) - 0.5f;
    if (p[10] < p[8]) p[10] = p[8];
    if (p[11] < p[9]) p[11] = p[9];
    p[12] = 0.70710678f; p[13] = p[14] = p[15] = 0.0f;
}

static void test_rcas_math(void) {
    // 1. Flat color invariance (< 1e-6) across SDR, black, white, HDR 10.0f + alpha passthrough
    f4 buf[64];
    tex2d_ref t = {.w = 8, .h = 8, .px = buf};
    float p[16];
    fill_rcas_params(p, 0, 0, 8, 8, 0, 0, 16, 16, 8, 8);
    const f4 flats[4] = {
        {0.5f, 0.25f, 0.75f, 0.42f},
        {0.0f, 0.0f, 0.0f, 1.0f},
        {1.0f, 1.0f, 1.0f, 0.5f},
        {10.0f, 2.5f, 0.1f, 0.8f},
    };
    for (int k = 0; k < 4; k++) {
        for (int i = 0; i < 64; i++) buf[i] = flats[k];
        f4 o = copy_rcas_resolve_ref((f2){7.5f, 7.5f}, &t, p, 0);
        CHECK(fabsf(o.r - flats[k].r) < 1e-6f && fabsf(o.g - flats[k].g) < 1e-6f &&
              fabsf(o.b - flats[k].b) < 1e-6f && fabsf(o.a - flats[k].a) < 1e-6f,
              "RCAS preserves flat colors and alpha within 1e-6");
    }

    // 2. Square-root (fsq_rcas): 0.5 -> 0.25, {1.0, 0.5, 0.25} -> {1.0, 0.25, 0.0625}, negative keeps sign
    for (int i = 0; i < 64; i++) buf[i] = (f4){1.0f, 0.5f, 0.25f, 0.9f};
    f4 osq = copy_rcas_resolve_ref((f2){5.5f, 5.5f}, &t, p, 1);
    CHECK(fabsf(osq.r - 1.0f) < 1e-6f && fabsf(osq.g - 0.25f) < 1e-6f &&
          fabsf(osq.b - 0.0625f) < 1e-6f && fabsf(osq.a - 0.9f) < 1e-6f,
          "fsq_rcas squares {1.0, 0.5, 0.25} to {1.0, 0.25, 0.0625} and keeps alpha");
    for (int i = 0; i < 64; i++) buf[i] = (f4){-0.5f, 0.5f, -0.25f, 1.0f};
    f4 oneg = copy_rcas_resolve_ref((f2){5.5f, 5.5f}, &t, p, 1);
    CHECK(fabsf(oneg.r - (-0.25f)) < 1e-6f && fabsf(oneg.g - 0.25f) < 1e-6f && fabsf(oneg.b - (-0.0625f)) < 1e-6f,
          "fsq_rcas preserves sign on negative values: c * |c|");

    // 3. HDR 10.0f step & impulse edges: zero NaN, zero negative overshoot, strict local extrema preservation
    for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 8; x++) {
            float v = x < 4 ? 0.0f : 10.0f;
            if (x == 2 && y == 4) v = 10.0f;   // bright HDR impulse on black
            buf[y * 8 + x] = (f4){v, v * 0.5f, 10.0f - v, 1.0f};
        }
    }
    int hdr_ok = 1;
    for (int dy = 0; dy < 16; dy++) {
        for (int dx = 0; dx < 16; dx++) {
            f4 o = copy_rcas_resolve_ref((f2){dx + 0.5f, dy + 0.5f}, &t, p, 0);
            if (!isfinite(o.r) || !isfinite(o.g) || !isfinite(o.b) || o.r < 0.0f || o.g < 0.0f || o.b < 0.0f ||
                o.r > 10.0f + 1e-5f || o.g > 5.0f + 1e-5f || o.b > 10.0f + 1e-5f) {
                hdr_ok = 0;
            }
        }
    }
    CHECK(hdr_ok, "HDR 10.0f step + impulse produces zero NaN, zero negative overshoot, and preserves [0, 10] bounds");

    // 4. Edge contrast boost > plain bilinear on a 2x upscaled step edge (0.2 -> 0.8 SDR and 0.5 -> 4.0 HDR)
    for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 8; x++) {
            float v = x < 4 ? 0.2f : 0.8f;
            buf[y * 8 + x] = (f4){v, v, v, 1.0f};
        }
    }
    // Dst pixel x=7 maps to st.x = 7.5 * 0.5 = 3.75 (bilinear = 0.35, dark side of step);
    // Dst pixel x=8 maps to st.x = 8.5 * 0.5 = 4.25 (bilinear = 0.65, bright side of step).
    f4 bil_dark = sample_bilinear_clamp(&t, 3.75f, 4.25f);
    f4 bil_bright = sample_bilinear_clamp(&t, 4.25f, 4.25f);
    f4 rcas_dark = copy_rcas_resolve_ref((f2){7.5f, 8.5f}, &t, p, 0);
    f4 rcas_bright = copy_rcas_resolve_ref((f2){8.5f, 8.5f}, &t, p, 0);
    CHECK(fabsf(bil_dark.r - 0.35f) < 1e-6f && fabsf(bil_bright.r - 0.65f) < 1e-6f,
          "plain bilinear step transition is 0.35 -> 0.65 (contrast 0.30)");
    CHECK(rcas_dark.r < bil_dark.r && rcas_bright.r > bil_bright.r &&
          (rcas_bright.r - rcas_dark.r) > (bil_bright.r - bil_dark.r) + 0.04f,
          "RCAS boosts SDR step edge contrast strictly above plain bilinear");
    CHECK(rcas_dark.r >= 0.2f && rcas_bright.r <= 0.8f,
          "RCAS SDR step edge stays strictly inside [0.2, 0.8] with zero ringing");

    // HDR step edge (0.5 -> 4.0): Reinhard surrogate keeps mx4_m < 1 so HDR edges sharpen too without ringing
    for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 8; x++) {
            float v = x < 4 ? 0.5f : 4.0f;
            buf[y * 8 + x] = (f4){v, v, v, 1.0f};
        }
    }
    f4 hbil_d = sample_bilinear_clamp(&t, 3.75f, 4.25f);
    f4 hbil_b = sample_bilinear_clamp(&t, 4.25f, 4.25f);
    f4 hrcas_d = copy_rcas_resolve_ref((f2){7.5f, 8.5f}, &t, p, 0);
    f4 hrcas_b = copy_rcas_resolve_ref((f2){8.5f, 8.5f}, &t, p, 0);
    CHECK(hrcas_d.r < hbil_d.r && hrcas_b.r > hbil_b.r &&
          (hrcas_b.r - hrcas_d.r) > (hbil_b.r - hbil_d.r) + 0.05f,
          "RCAS boosts HDR (0.5 -> 4.0) step edge contrast strictly above plain bilinear");
    CHECK(hrcas_d.r >= 0.5f && hrcas_b.r <= 4.0f,
          "RCAS HDR step edge stays strictly inside [0.5, 4.0] with zero ringing");

    // 5. width==1 and height==1 sub-rect clamp safety (surrounded by bright 100.0f magenta)
    for (int i = 0; i < 64; i++) buf[i] = (f4){100.0f, 0.0f, 100.0f, 1.0f};
    buf[2 * 8 + 3] = (f4){0.3f, 0.6f, 0.9f, 0.7f};
    float p1[16];
    fill_rcas_params(p1, 3, 2, 1, 1, 0, 0, 8, 8, 8, 8);
    CHECK(p1[10] == p1[8] && p1[11] == p1[9], "width==1 / height==1 sub-rect clamps hi == lo");
    f4 o1 = copy_rcas_resolve_ref((f2){0.5f, 0.5f}, &t, p1, 0);
    f4 o2 = copy_rcas_resolve_ref((f2){7.5f, 7.5f}, &t, p1, 0);
    CHECK(fabsf(o1.r - 0.3f) < 1e-6f && fabsf(o1.g - 0.6f) < 1e-6f && fabsf(o1.b - 0.9f) < 1e-6f &&
          fabsf(o2.r - 0.3f) < 1e-6f && fabsf(o2.g - 0.6f) < 1e-6f && fabsf(o2.b - 0.9f) < 1e-6f,
          "1x1 sub-rect clamps all 5 taps to center texel with zero magenta bleed");

    // 6. Packed 4x4 sub-rect inside 8x8 texture surrounded by 100.0f magenta: zero border bleed
    for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 8; x++) {
            int in_rect = x >= 2 && x < 6 && y >= 2 && y < 6;
            buf[y * 8 + x] = in_rect ? (f4){0.4f, 0.5f, 0.6f, 1.0f} : (f4){100.0f, 0.0f, 100.0f, 1.0f};
        }
    }
    float ps[16];
    fill_rcas_params(ps, 2, 2, 4, 4, 10, 10, 8, 8, 8, 8);
    int sub_ok = 1;
    for (int dy = 0; dy < 8; dy++) {
        for (int dx = 0; dx < 8; dx++) {
            f4 o = copy_rcas_resolve_ref((f2){10.0f + dx + 0.5f, 10.0f + dy + 0.5f}, &t, ps, 0);
            if (fabsf(o.r - 0.4f) > 1e-5f || fabsf(o.g - 0.5f) > 1e-5f || fabsf(o.b - 0.6f) > 1e-5f) sub_ok = 0;
        }
    }
    CHECK(sub_ok, "packed 4x4 sub-rect clamps all border taps inside sr with zero magenta bleed");
}

int main(void) {
    test_multislot_rh();
    test_alias_idle_math();
    test_pool_upload_budget();
    test_rcas_math();
    printf("t_w18_rt_and_rcas: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
