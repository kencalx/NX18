// Open-addressing hash table from fixed-length byte keys -> pointers (linear probing + backward shift on deletion, no tombstones).
// The replay hot path uses it instead of NSDictionary: keys are not boxed, no allocation, a lookup does only one hash + memcmp.
// No locking: callers protect it with their own locks. Ownership of values belongs to the caller (put / del return the replaced / deleted old value). Unit test tests/t_hmap.c.
#pragma once
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#if defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif
#endif

typedef struct { uint8_t *keys; void **vals; uint32_t klen, cap, n; } nvn_hmap;   // vals[i] == NULL means an empty slot

static inline uint64_t nvn_hm_hash(const void *k, uint32_t len) {
    const uint8_t *p = (const uint8_t *)k;
    if (len == 8) {
        uint64_t w; memcpy(&w, p, 8);
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
        uint64_t h = ((uint64_t)__crc32cd(0xffffffffu, w) ^ (w >> 32)) * 0x9e3779b97f4a7c15ull;
        return h ^ (h >> 32);
#else
        w = (w ^ (w >> 30)) * 0xbf58476d1ce4e5b9ull;
        return w ^ (w >> 31);
#endif
    }
    const uint64_t M1 = 0xff51afd7ed558ccdull, M2 = 0xc4ceb9fe1a85ec53ull;
    // 4-lane parallel fold for long keys (e.g. 424-byte pso_key); eliminated at compile time for 8-byte keys
    if (len >= 32) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
        uint32_t c0 = 0xffffffffu ^ len, c1 = 0x9e3779b9u, c2 = 0x85ebca6bu, c3 = 0xc2b2ae35u;
        for (; len >= 32; p += 32, len -= 32) {
            uint64_t w0, w1, w2, w3;
            memcpy(&w0, p, 8); memcpy(&w1, p + 8, 8); memcpy(&w2, p + 16, 8); memcpy(&w3, p + 24, 8);
            c0 = __crc32cd(c0, w0); c1 = __crc32cd(c1, w1); c2 = __crc32cd(c2, w2); c3 = __crc32cd(c3, w3);
        }
        for (; len >= 8; p += 8, len -= 8) { uint64_t w; memcpy(&w, p, 8); c0 = __crc32cd(c0, w); }
        if (len) { uint64_t w = 0; memcpy(&w, p, len); c1 = __crc32cd(c1, w); }
        uint64_t h0 = ((uint64_t)c0 << 32) | c1, h1 = ((uint64_t)c2 << 32) | c3;
        uint64_t h = (h0 * M1) ^ (h1 * M2);
        return h ^ (h >> 33);
#else
        uint64_t h = 0x9e3779b97f4a7c15ull ^ len;
        uint64_t h0 = h, h1 = h ^ M1, h2 = h ^ M2, h3 = h ^ 0x94d049bb133111ebull;
        for (; len >= 32; p += 32, len -= 32) {
            uint64_t w0, w1, w2, w3;
            memcpy(&w0, p, 8); memcpy(&w1, p + 8, 8); memcpy(&w2, p + 16, 8); memcpy(&w3, p + 24, 8);
            h0 = (h0 ^ w0) * M1; h1 = (h1 ^ w1) * M2; h2 = (h2 ^ w2) * M1; h3 = (h3 ^ w3) * M2;
            h0 ^= h0 >> 32; h1 ^= h1 >> 32; h2 ^= h2 >> 32; h3 ^= h3 >> 32;
        }
        h = h0 ^ ((h1 << 13) | (h1 >> 51)) ^ ((h2 << 29) | (h2 >> 35)) ^ ((h3 << 47) | (h3 >> 17));
        for (; len >= 8; p += 8, len -= 8) { uint64_t w; memcpy(&w, p, 8); h = (h ^ w) * M1; h ^= h >> 32; }
        if (len) { uint64_t w = 0; memcpy(&w, p, len); h = (h ^ w) * M1; }
        h ^= h >> 33; h *= M2; h ^= h >> 33;
        return h;
#endif
    }
    uint64_t h = 0x9e3779b97f4a7c15ull ^ len;
    for (; len >= 8; p += 8, len -= 8) { uint64_t w; memcpy(&w, p, 8); h = (h ^ w) * M1; h ^= h >> 32; }
    if (len) { uint64_t w = 0; memcpy(&w, p, len); h = (h ^ w) * M1; }
    h ^= h >> 33; h *= M2; h ^= h >> 33;
    return h;
}
static inline int nvn_hm_eq(const void *a, const void *b, uint32_t len) {
    const uint8_t *pa = (const uint8_t *)a, *pb = (const uint8_t *)b;
#if defined(__aarch64__)
    for (; len >= 128; pa += 128, pb += 128, len -= 128) {
        uint8x16_t d0 = veorq_u8(vld1q_u8(pa),       vld1q_u8(pb));
        uint8x16_t d1 = veorq_u8(vld1q_u8(pa + 16),  vld1q_u8(pb + 16));
        uint8x16_t d2 = veorq_u8(vld1q_u8(pa + 32),  vld1q_u8(pb + 32));
        uint8x16_t d3 = veorq_u8(vld1q_u8(pa + 48),  vld1q_u8(pb + 48));
        uint8x16_t d4 = veorq_u8(vld1q_u8(pa + 64),  vld1q_u8(pb + 64));
        uint8x16_t d5 = veorq_u8(vld1q_u8(pa + 80),  vld1q_u8(pb + 80));
        uint8x16_t d6 = veorq_u8(vld1q_u8(pa + 96),  vld1q_u8(pb + 96));
        uint8x16_t d7 = veorq_u8(vld1q_u8(pa + 112), vld1q_u8(pb + 112));
        uint8x16_t m0 = vorrq_u8(vorrq_u8(d0, d1), vorrq_u8(d2, d3));
        uint8x16_t m1 = vorrq_u8(vorrq_u8(d4, d5), vorrq_u8(d6, d7));
        if (vmaxvq_u8(vorrq_u8(m0, m1))) return 0;
    }
    if (len >= 64) {
        uint8x16_t d0 = veorq_u8(vld1q_u8(pa),      vld1q_u8(pb));
        uint8x16_t d1 = veorq_u8(vld1q_u8(pa + 16), vld1q_u8(pb + 16));
        uint8x16_t d2 = veorq_u8(vld1q_u8(pa + 32), vld1q_u8(pb + 32));
        uint8x16_t d3 = veorq_u8(vld1q_u8(pa + 48), vld1q_u8(pb + 48));
        if (vmaxvq_u32(vreinterpretq_u32_u8(vorrq_u8(vorrq_u8(d0, d1), vorrq_u8(d2, d3))))) return 0;
        pa += 64; pb += 64; len -= 64;
    }
    if (len >= 32) {
        uint8x16_t d0 = veorq_u8(vld1q_u8(pa),      vld1q_u8(pb));
        uint8x16_t d1 = veorq_u8(vld1q_u8(pa + 16), vld1q_u8(pb + 16));
        if (vmaxvq_u32(vreinterpretq_u32_u8(vorrq_u8(d0, d1)))) return 0;
        pa += 32; pb += 32; len -= 32;
    }
    if (len >= 16) {
        uint8x16_t d0 = veorq_u8(vld1q_u8(pa), vld1q_u8(pb));
        if (vmaxvq_u32(vreinterpretq_u32_u8(d0))) return 0;
        pa += 16; pb += 16; len -= 16;
    }
#endif
    for (; len >= 8; pa += 8, pb += 8, len -= 8) {
        uint64_t wa, wb; memcpy(&wa, pa, 8); memcpy(&wb, pb, 8);
        if (wa != wb) return 0;
    }
    if (len >= 4) {
        uint32_t wa, wb; memcpy(&wa, pa, 4); memcpy(&wb, pb, 4);
        if (wa != wb) return 0;
        pa += 4; pb += 4; len -= 4;
    }
    while (len--) if (*pa++ != *pb++) return 0;
    return 1;
}
static inline void nvn_hm_init(nvn_hmap *m, uint32_t klen) { memset(m, 0, sizeof *m); m->klen = klen; }
static inline void *nvn_hm_get(const nvn_hmap *m, const void *k) {
    if (!m->n) return NULL;
    if (m->klen == 8) {   // 8-byte keys (serials, pointers): one word compared per probe instead of a memcmp call with a run-time length (same probes, same answer; MacNativeGames 7431eb7)
        uint64_t kk; memcpy(&kk, k, 8);
        for (uint32_t i = (uint32_t)nvn_hm_hash(k, 8) & (m->cap - 1);; i = (i + 1) & (m->cap - 1)) {
            if (!m->vals[i]) return NULL;
            uint64_t ki; memcpy(&ki, m->keys + (size_t)i * 8, 8);
            if (ki == kk) return m->vals[i];
        }
    }
    for (uint32_t i = (uint32_t)nvn_hm_hash(k, m->klen) & (m->cap - 1);; i = (i + 1) & (m->cap - 1)) {
        if (!m->vals[i]) return NULL;
        if (nvn_hm_eq(m->keys + (size_t)i * m->klen, k, m->klen)) return m->vals[i];
    }
}
// nvn_hm_get with a remembered slot (*hint, the caller's: 0 at first): the slot is tried first, and the entry there is k's only when its key is k (keys are unique), so the answer is
// nvn_hm_get's whatever the table did since (a put, a grow, a delete's shift, a clear: the slot then holds another key or none, and the lookup goes the usual way and notes the new slot).
// A hit costs one key compare and no hash: for long keys (the render pipelines' pso_key, 424 bytes on arm64) the hash is most of a lookup. *hint is slot + 1 (0: none)
static inline void *nvn_hm_get_hint(const nvn_hmap *m, const void *k, uint32_t *hint) {
    if (!m->n) return NULL;
    uint32_t h = *hint;
    if (h && h <= m->cap && m->vals[h - 1] && nvn_hm_eq(m->keys + (size_t)(h - 1) * m->klen, k, m->klen)) return m->vals[h - 1];
    for (uint32_t i = (uint32_t)nvn_hm_hash(k, m->klen) & (m->cap - 1);; i = (i + 1) & (m->cap - 1)) {
        if (!m->vals[i]) return NULL;
        if (nvn_hm_eq(m->keys + (size_t)i * m->klen, k, m->klen)) { *hint = i + 1; return m->vals[i]; }
    }
}
// 4-way MRU slot cache for long keys (e.g. 424-byte pso_key where a shader alternates across 2-4 targets, blend states, or pool_mark_off):
// checks a 32-bit caller tag before touching the key's cache lines, promotes hits to way 0, and always validates via full key equality.
typedef struct { uint32_t slot[4], tag[4]; } nvn_hm_hint4;
static inline void *nvn_hm_get_hint4(const nvn_hmap *m, const void *k, uint32_t tag, nvn_hm_hint4 *h, int *hit) {
    if (hit) *hit = 0;
    if (!m->n) return NULL;
    for (int w = 0; w < 4; w++) {
        uint32_t s = h->slot[w];
        if (!s) break;
        if (h->tag[w] != tag) continue;
        if (s <= m->cap && m->vals[s - 1] && nvn_hm_eq(m->keys + (size_t)(s - 1) * m->klen, k, m->klen)) {
            if (w) {
                for (int j = w; j > 0; j--) { h->slot[j] = h->slot[j - 1]; h->tag[j] = h->tag[j - 1]; }
                h->slot[0] = s; h->tag[0] = tag;
            }
            if (hit) *hit = 1;
            return m->vals[s - 1];
        }
    }
    for (uint32_t i = (uint32_t)nvn_hm_hash(k, m->klen) & (m->cap - 1);; i = (i + 1) & (m->cap - 1)) {
        if (!m->vals[i]) return NULL;
        if (nvn_hm_eq(m->keys + (size_t)i * m->klen, k, m->klen)) {
            uint32_t s = i + 1;
            int pos = 3;
            for (int w = 0; w < 4; w++) if (!h->slot[w] || h->slot[w] == s) { pos = w; break; }
            for (int j = pos; j > 0; j--) { h->slot[j] = h->slot[j - 1]; h->tag[j] = h->tag[j - 1]; }
            h->slot[0] = s; h->tag[0] = tag;
            return m->vals[i];
        }
    }
}
static inline void *nvn_hm_put(nvn_hmap *m, const void *k, void *v);
static inline void nvn_hm_grow(nvn_hmap *m) {
    nvn_hmap o = *m;
    m->cap = o.cap ? o.cap * 2 : 64; m->n = 0;
    m->keys = malloc((size_t)m->cap * m->klen); m->vals = calloc(m->cap, sizeof *m->vals);
    if (!m->keys || !m->vals) abort();
    for (uint32_t i = 0; i < o.cap; i++) if (o.vals[i]) nvn_hm_put(m, o.keys + (size_t)i * o.klen, o.vals[i]);
    free(o.keys); free(o.vals);
}
// v must not be NULL; returns the old value for the same key (NULL if none)
static inline void *nvn_hm_put(nvn_hmap *m, const void *k, void *v) {
    if ((m->n + 1) * 2 > m->cap) nvn_hm_grow(m);   // load factor <= 1/2: linear probing at 3/4 walks about 8 slots on a miss (keys and values in two arrays, two cache lines a probe); at 1/2 about 2.5 (nvn_hm_get was 6% of the replay thread in an Ocarina of Time Mac profile)
    uint32_t mask = m->cap - 1;
    if (m->klen == 8) {
        uint64_t kk; memcpy(&kk, k, 8);
        for (uint32_t i = (uint32_t)nvn_hm_hash(k, 8) & mask;; i = (i + 1) & mask) {
            uint8_t *ki = m->keys + (size_t)i * 8;
            if (!m->vals[i]) { memcpy(ki, &kk, 8); m->vals[i] = v; m->n++; return NULL; }
            uint64_t kv; memcpy(&kv, ki, 8);
            if (kv == kk) { void *old = m->vals[i]; m->vals[i] = v; return old; }
        }
    }
    for (uint32_t i = (uint32_t)nvn_hm_hash(k, m->klen) & mask;; i = (i + 1) & mask) {
        uint8_t *ki = m->keys + (size_t)i * m->klen;
        if (!m->vals[i]) { memcpy(ki, k, m->klen); m->vals[i] = v; m->n++; return NULL; }
        if (nvn_hm_eq(ki, k, m->klen)) { void *old = m->vals[i]; m->vals[i] = v; return old; }
    }
}
// After deletion, shift back later entries on the same probe chain to fill the hole, so that a lookup can stop at the first empty slot
static inline void *nvn_hm_del(nvn_hmap *m, const void *k) {
    if (!m->n) return NULL;
    uint32_t mask = m->cap - 1;
    if (m->klen == 8) {
        uint64_t kk; memcpy(&kk, k, 8);
        uint32_t i = (uint32_t)nvn_hm_hash(k, 8) & mask;
        for (;; i = (i + 1) & mask) {
            if (!m->vals[i]) return NULL;
            uint64_t kv; memcpy(&kv, m->keys + (size_t)i * 8, 8);
            if (kv == kk) break;
        }
        void *old = m->vals[i];
        for (uint32_t j = i;;) {
            m->vals[i] = NULL;
            for (;;) {
                j = (j + 1) & mask;
                if (!m->vals[j]) { m->n--; return old; }
                uint32_t h = (uint32_t)nvn_hm_hash(m->keys + (size_t)j * 8, 8) & mask;
                if (i <= j ? (i < h && h <= j) : (i < h || h <= j)) continue;   // Ideal position is within (i, j]: cannot move forward
                break;
            }
            memcpy(m->keys + (size_t)i * 8, m->keys + (size_t)j * 8, 8); m->vals[i] = m->vals[j];
            i = j;
        }
    }
    uint32_t i = (uint32_t)nvn_hm_hash(k, m->klen) & mask;
    for (;; i = (i + 1) & mask) {
        if (!m->vals[i]) return NULL;
        if (nvn_hm_eq(m->keys + (size_t)i * m->klen, k, m->klen)) break;
    }
    void *old = m->vals[i];
    for (uint32_t j = i;;) {
        m->vals[i] = NULL;
        for (;;) {
            j = (j + 1) & mask;
            if (!m->vals[j]) { m->n--; return old; }
            uint32_t h = (uint32_t)nvn_hm_hash(m->keys + (size_t)j * m->klen, m->klen) & mask;
            if (i <= j ? (i < h && h <= j) : (i < h || h <= j)) continue;   // Ideal position is within (i, j]: cannot move forward
            break;
        }
        memcpy(m->keys + (size_t)i * m->klen, m->keys + (size_t)j * m->klen, m->klen); m->vals[i] = m->vals[j];
        i = j;
    }
}
// Clear; when rel is non-null, call it once for each value (releasing ownership)
static inline void nvn_hm_clear(nvn_hmap *m, void (*rel)(void *)) {
    for (uint32_t i = 0; i < m->cap; i++) if (m->vals[i]) { if (rel) rel(m->vals[i]); m->vals[i] = NULL; }
    m->n = 0;
}
