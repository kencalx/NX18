// DMROMFS1 / DMROMFS2 index loader, shared by the host mount, shader library images, and iOS startup.
// Startup must validate the same index before replacing a working folder.
// DMROMFS1 (32 B header): raw entries only.
// DMROMFS2 (48 B header): adds optional trained Zstd dictionary (dict_off, dict_size) and per-entry Zstd flags:
//   IMG_ENT_ZSTD      (0x10): single Zstd frame at x->a: [u32 stored_len][frame bytes]; x->b = logical size.
//   IMG_ENT_ZSTD_DICT (0x20): same as IMG_ENT_ZSTD, decoded with the image's pre-digested ZSTD_DDict.
//   IMG_ENT_ZSTD_BLK  (0x40): seekable multi-block Zstd at x->a:
//                             [u32 block_size][u32 num_blocks][u64 block_end[num_blocks]][payloads...]
//                             block_end bit 63 = 1 for RAW (uncompressed) block; bits 0..62 = end offset relative to payload start.
//   IMG_ENT_LZ4_BLK   (0x50): seekable multi-block raw LZ4 (same block table layout as IMG_ENT_ZSTD_BLK, decoded via Apple libcompression COMPRESSION_LZ4_RAW).
#pragma once
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifndef _WIN32
#include <sys/mman.h>
#if !defined(MAP_ANON) && defined(MAP_ANONYMOUS)
#define MAP_ANON MAP_ANONYMOUS
#endif
#endif
#ifdef __APPLE__
#include <TargetConditionals.h>
#include <compression.h>
#include <dispatch/dispatch.h>
#include <pthread/qos.h>
__asm__(".linker_option \"-lcompression\"");
#endif
#ifdef DM_ZSTD
#include "dm_zstd.h"
#endif
#if defined(__has_include) && __has_include("romfs_identity.h")
#include "romfs_identity.h"
#define ROMFS_HAS_IDENTITY_PARSE 1
#endif

enum {
    ROMFS_CACHE_WAYS = 4,
    ROMFS_CACHE_BLK = 65536,
    ROMFS_CACHE_MAX_READ = 4096,
    ROMFS_ZCACHE_BUCKETS = 8,
    ROMFS_ZCACHE_WAYS = 4,
    ROMFS_ZBLK_MIN = 4096,
    ROMFS_ZBLK_MAX = 1048576,
    ROMFS_ZBLK_META_SLOTS = 8,
    ROMFS_ZBLK_META_MAX_NBLK = 262144,
    ROMFS_ZPREFIX_MAX = 65536,
    ROMFS_ZDICT_MAX = 4 * 1024 * 1024,
    ROMFS_MSL_MAX_SLABS = 512,
    ROMFS_IDX_MMAP_MIN = 16384,
    ROMFS_INFLIGHT_SLOTS = 16,
    ROMFS_PAR_BATCH_MAX = 16,
    ROMFS_DEC_WORKERS = 2,
    ROMFS_PAR_GROUPS_MAX = 16
};
#define ROMFS_DATA_MMAP_MAX_IOS (UINT64_C(256) << 20)

#ifndef ROMFS_PART_SHIFT
#define ROMFS_PART_SHIFT 30
#endif
#ifndef ROMFS_PART_BYTES
#define ROMFS_PART_BYTES (UINT64_C(1) << ROMFS_PART_SHIFT)
#endif
#ifndef ROMFS_MAX_PARTS
#define ROMFS_MAX_PARTS 64
#endif

#define ROMFS_HEAD_MEMO_MASK 0x03u
#define ROMFS_MEMO_REPORTED  0x10u

typedef struct { uint64_t a, b; uint32_t name; uint16_t nlen; uint8_t type, flags; } __attribute__((packed)) img_ent;   // directory: a = first child, b = children; file: a = offset, b = size
_Static_assert(sizeof(img_ent) == 24, "RomFS image entry layout");
#define IMG_ENT_DAMAGED   0x01   // in the image: this file failed the NCA's hash check and was written as read (nx_extract --allow-damaged)
#define IMG_ENT_REPORTED  0x02   // in memory only: the host has named this damaged file in its log
#define IMG_ENT_HEAD_READ 0x04   // in memory only: the host has read the first bytes of this file, whose name promises a format (hle_fs.c img_head_check)
#define IMG_ENT_BAD_HEAD  0x08   // in memory only: those bytes do not start as the name promises (a .zs file that is not a zstd stream)
#define IMG_ENT_ZSTD      0x10   // in DMROMFS2: single Zstd frame ([u32 stored_len][frame])
#define IMG_ENT_ZSTD_DICT 0x20   // in DMROMFS2: single Zstd frame using image's dictionary ([u32 stored_len][frame])
#define IMG_ENT_ZSTD_BLK   0x40   // in DMROMFS2: seekable block-Zstd ([u32 blk_sz][u32 n_blk][u64 end_off[n_blk]][blocks])
#define IMG_ENT_LZ4_BLK    0x50   // in DMROMFS2: seekable block-LZ4 (same table layout as IMG_ENT_ZSTD_BLK, raw LZ4 blocks)
#define IMG_ENT_PLAIN_HEAD 0x80   // in DMROMFS1/DMROMFS2: pack-time verified plain/valid header (skip runtime img_head_check)
#define IMG_ENT_COMP_MASK (IMG_ENT_ZSTD | IMG_ENT_ZSTD_DICT | IMG_ENT_ZSTD_BLK)
#define IMG_ZBLK_RAW_BIT  (1ull << 63)
static inline int romfs_comp_valid(uint8_t comp) {
    return comp == 0 || comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT || comp == IMG_ENT_ZSTD_BLK || comp == IMG_ENT_LZ4_BLK;
}

#ifdef DM_ZSTD
typedef struct {
    uint64_t ent_off;
    uint32_t blk_idx;
    uint32_t len;       // valid decoded byte count (prefix length when is_prefix == 1, else full entry/block length)
    uint32_t cap;
    uint8_t is_prefix;  // 1 = cached streaming prefix (<= ROMFS_ZPREFIX_MAX), 0 = full entry/block
    uint64_t lru;
    uint8_t *data;
} romfs_zslot;

typedef struct romfs_zbucket {
    _Alignas(128) pthread_mutex_t mu;
    int mu_init;
    uint64_t tick;
    romfs_zslot ways[ROMFS_ZCACHE_WAYS];
    uint64_t trimmed_ent[ROMFS_ZCACHE_WAYS];
    uint32_t trimmed_blk[ROMFS_ZCACHE_WAYS];
    uint8_t trimmed_valid[ROMFS_ZCACHE_WAYS];
    uint32_t trimmed_w;
} romfs_zbucket;
_Static_assert(_Alignof(romfs_zbucket) == 128 && (sizeof(romfs_zbucket) % 128) == 0,
               "romfs_zbucket must be 128 B aligned for Apple Silicon Shared LL isolation");

typedef struct {
    uint64_t ent_off;
    uint32_t bsz;
    uint32_t nblk;
    uint64_t lru;
    uint64_t *ends;
} romfs_zblk_meta;

typedef struct {
    uint64_t ent_off;
    uint32_t blk_idx;
    uint32_t waiters;
    uint8_t busy;
} romfs_inflight_slot_t;
#endif

typedef struct romfs_img {
    int fd;
    int part_fds[ROMFS_MAX_PARTS];            // multi-part directory fds (0..part_count-1; -1 when unused)
    uint32_t part_count;                      // 0 = single-file image (m->fd); >0 = 1 GiB split directory
    uint64_t total_size;                      // logical image size in bytes
    uint8_t version;                          // 1 = DMROMFS1, 2 = DMROMFS2
    uint8_t e_mapped;                         // 1 = m->e & m->names point zero-copy into PROT_READ m->map
    uint64_t n, damaged;
    img_ent *e;
    const char *names;
    uint64_t data_end;                        // end of immutable file data region (= ioff)
    uint64_t dict_off, dict_size;             // DMROMFS2 optional Zstd dictionary range (0, 0 when absent)
    const uint8_t *map;                       // read-only PROT_READ MAP_SHARED image mapping (NULL => pread + cache_mu fallback)
    size_t map_len;                           // length of map in bytes
    const uint8_t *idx_map;                   // PROT_READ MAP_SHARED tail mapping for index+names when whole-file map is skipped
    size_t idx_map_len;                       // length of idx_map in bytes
    uint64_t fingerprint;                     // deterministic 64-bit content fingerprint (header + st_size + index table)
    _Atomic uint8_t *head_memo;               // per-entry img_head_check memo (0=unchecked, 1=plain/valid, 2=bad_head)
    pthread_mutex_t cache_mu;                 // protects the 4 x 64 KiB small-read block cache
    pthread_cond_t cache_cv;                  // wakes waiters when an in-flight way fill finishes (for dedup & trim)
    int cache_mu_init;
    int cache_disabled;                       // 0 = cache enabled; 1 = bypass cache (A/B benchmark/test toggle)
    uint8_t *cache_slab;                      // lazily allocated ROMFS_CACHE_WAYS * ROMFS_CACHE_BLK (256 KiB) on first small read
    uint8_t cache_slab_mmap;                  // 1 = cache_slab backed by MAP_ANON mmap (supports MADV_FREE_REUSABLE)
    uint8_t cache_slab_reusable;              // 1 = currently advised MADV_FREE_REUSABLE; all ways invalidated
    uint8_t cache_way_busy[ROMFS_CACHE_WAYS]; // 1 while a thread preads directly into that way with cache_mu unlocked
    int cache_busy_count;                     // number of ways with cache_way_busy[w] == 1
    uint64_t cache_way_pending[ROMFS_CACHE_WAYS]; // block offset being filled into busy way w (else UINT64_MAX)
    uint32_t cache_slab_rebuilt_rem;          // remaining bytes to count into trim_rebuilt_bytes after proactive trim
    _Atomic uint64_t trim_retired_bytes;      // bytes evicted/advised by trim
    _Atomic uint64_t trim_released_bytes;     // bytes freed or made MADV_FREE_REUSABLE
    _Atomic uint64_t trim_rebuilt_bytes;      // bytes repopulated after a trim
    uint64_t cache_blk_off[ROMFS_CACHE_WAYS]; // aligned block start offset, or UINT64_MAX when empty
    uint32_t cache_blk_len[ROMFS_CACHE_WAYS]; // valid bytes populated in the block
    uint64_t cache_lru[ROMFS_CACHE_WAYS];
    uint64_t cache_tick;
    char *path_copy;                          // strdup(path) for lazy F_NOCACHE streaming fd (only used when !m->map)
    _Atomic int stream_fd;                    // separate F_NOCACHE + F_RDAHEAD fd for >= 1 MiB 16 KiB-aligned one-shot raw reads (-1 uninit, -2 unavailable)
    int async_prefetch;                       // 0 by default (deterministic raw open); enabled on mounted game RomFS images via romfs_image_set_prefetch(m, 1)
    _Atomic uint64_t seq_ent;                 // sequential seekable-block detector: last entry offset
    _Atomic uint32_t seq_bi;                  // sequential seekable-block detector: last block index
    _Atomic uint32_t seq_run;                 // consecutive bi -> bi+1 transitions observed
    _Atomic uint64_t pf_dispatched;           // async prefetch jobs queued
    _Atomic uint64_t stream_reads;            // aligned F_NOCACHE streaming reads served
    _Atomic uint64_t par_decoded;             // demand blocks decoded by bounded QOS_CLASS_UTILITY workers
    _Atomic uint64_t dedup_hits;              // concurrent duplicate misses satisfied by waiting on an in-flight decode
    pthread_mutex_t pf_mu;
    pthread_cond_t pf_cv;
    int pf_mu_init;
    int pf_inflight;
    int pf_closing;
#ifdef DM_ZSTD
    pthread_mutex_t inflight_mu;              // leaf lock for per-archive (ent_off, blk_idx) miss deduplication
    pthread_cond_t inflight_cv;
    int inflight_init;
    romfs_inflight_slot_t inflight[ROMFS_INFLIGHT_SLOTS];
    pthread_mutex_t ddict_mu;
    int ddict_mu_init;
    int ddict_state;                          // atomic: 0 = not loaded, 1 = loaded, -1 = failed
    ZSTD_DDict *ddict;                        // pre-digested read-only ZSTD_DDict (shared lock-free after load)
    int zcache_used;                          // atomic: 0 = no zcache slot populated yet (skip zcache lock), 1 = populated
    romfs_zbucket zcache[ROMFS_ZCACHE_BUCKETS];
    pthread_mutex_t zblk_mu;                  // protects 8-slot IMG_ENT_ZSTD_BLK header + offset-table cache (used when !m->map)
    int zblk_mu_init;
    uint64_t zblk_tick;
    romfs_zblk_meta zblk_cache[ROMFS_ZBLK_META_SLOTS];
#endif
#ifdef __APPLE__
    pthread_mutex_t msl_slab_mu;
    int msl_slab_mu_init;
    _Atomic int msl_slab_fd;                  // open fd ONLY for currently-filling slab (-1 when none; closed on rollover)
    uint32_t msl_slab_n;
    size_t msl_slab_cur_off;
    size_t msl_slab_unit;                     // 0 => default 64 MiB; unit tests may set before first load
    void *msl_slab_maps[ROMFS_MSL_MAX_SLABS]; // fixed inline array: zero realloc, TSan-safe for lock-free readers
    size_t msl_slab_lens[ROMFS_MSL_MAX_SLABS];
    _Atomic(void *) msl_slots_ptr;            // lazily allocated calloc(m->n, sizeof(_Atomic uint64_t)), release-published
    _Atomic int msl_pslab_state;              // 0=uninit, 1=warm/complete persistent slab, 2=cold persistent slab filling, -1=fallback
    uint64_t *msl_pslab_offs;                 // deterministic per-entry slab byte offsets (>= 4096, 16-byte aligned; 0 for raw/dirs)
    _Atomic uint8_t *msl_pslab_entry;         // per-entry state in cold build (0=empty, 1=populating, 2=ready)
    uint64_t msl_pslab_comp_total;            // total compressed entries expected in persistent slab
    _Atomic uint64_t msl_pslab_comp_done;     // number of compressed entries written & published
    uint64_t msl_pslab_fp;                    // chain-stamped 64-bit slab fingerprint
    size_t msl_pslab_total_size;              // page-aligned total persistent slab byte size
    size_t msl_pslab_max;                     // 0 => platform default (512 MiB on iOS, unlimited on macOS); tests may override
    int msl_pslab_published;                  // 1 once atomically renamed to final persistent path
    char *msl_pslab_tmp_path;                 // temporary file path while building (unlinked on incomplete close)
    char *msl_pslab_final_path;               // final persistent slab path
#endif
} romfs_img;

static void romfs_image_close(romfs_img *m) {
    if (m) {
        if (m->pf_mu_init) {
            pthread_mutex_lock(&m->pf_mu);
            m->pf_closing = 1;
            while (m->pf_inflight > 0) pthread_cond_wait(&m->pf_cv, &m->pf_mu);
            pthread_mutex_unlock(&m->pf_mu);
            pthread_cond_destroy(&m->pf_cv);
            pthread_mutex_destroy(&m->pf_mu);
        }
        {
            int sfd = atomic_exchange_explicit(&m->stream_fd, -2, memory_order_acq_rel);
            if (sfd >= 0) close(sfd);
        }
        free(m->path_copy);
#ifdef __APPLE__
        {
            int sfd = atomic_exchange_explicit(&m->msl_slab_fd, -1, memory_order_acq_rel);
            if (sfd >= 0) close(sfd);
        }
        for (uint32_t s = 0; s < m->msl_slab_n; s++) {
            if (m->msl_slab_maps[s] && m->msl_slab_lens[s]) munmap(m->msl_slab_maps[s], m->msl_slab_lens[s]);
        }
        if (m->msl_pslab_tmp_path && !m->msl_pslab_published) (void)unlink(m->msl_pslab_tmp_path);
        free(m->msl_pslab_tmp_path);
        free(m->msl_pslab_final_path);
        free(m->msl_pslab_offs);
        free(m->msl_pslab_entry);
        free(atomic_load_explicit(&m->msl_slots_ptr, memory_order_relaxed));
        if (m->msl_slab_mu_init) pthread_mutex_destroy(&m->msl_slab_mu);
#endif
#ifdef DM_ZSTD
        if (m->inflight_init) {
            pthread_cond_destroy(&m->inflight_cv);
            pthread_mutex_destroy(&m->inflight_mu);
        }
        for (int i = 0; i < ROMFS_ZBLK_META_SLOTS; i++) free(m->zblk_cache[i].ends);
        if (m->zblk_mu_init) pthread_mutex_destroy(&m->zblk_mu);
        for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
            for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) free(m->zcache[b].ways[w].data);
            if (m->zcache[b].mu_init) pthread_mutex_destroy(&m->zcache[b].mu);
        }
        dm_zstd_ddict_free(m->ddict);
        if (m->ddict_mu_init) pthread_mutex_destroy(&m->ddict_mu);
#endif
#ifndef _WIN32
        if (m->idx_map && m->idx_map_len) munmap((void *)m->idx_map, m->idx_map_len);
        if (m->map && m->map_len) munmap((void *)m->map, m->map_len);
#endif
        free(m->head_memo);
        if (m->cache_mu_init) {
            pthread_cond_destroy(&m->cache_cv);
            pthread_mutex_destroy(&m->cache_mu);
        }
#ifndef _WIN32
        if (m->cache_slab && m->cache_slab_mmap) munmap(m->cache_slab, (size_t)ROMFS_CACHE_WAYS * (size_t)ROMFS_CACHE_BLK);
        else
#endif
        free(m->cache_slab);
        if (m->part_count > 0) {
            for (uint32_t i = 0; i < m->part_count && i < ROMFS_MAX_PARTS; i++) {
                if (m->part_fds[i] >= 0) close(m->part_fds[i]);
            }
        } else if (m->fd >= 0) {
            close(m->fd);
        }
        if (!m->e_mapped) free(m->e);
        free(m);
    }
}

// Runtime entry-flag and head-memo helpers: when m->e_mapped == 1, m->e lies on PROT_READ pages and MUST NEVER be written.
// Runtime flag bits (HEAD_READ=0x04, BAD_HEAD=0x08, REPORTED->0x10, PLAIN_HEAD=0x80) live atomically in m->head_memo[k],
// disjoint from the 2-bit memo state (0=unchecked, 1=plain/valid, 2=bad_head) in bits 0..1.
static inline uint8_t romfs_head_memo_get(const romfs_img *im, uint64_t k) {
    if (!im || !im->head_memo || k >= im->n) return 0;
    return (uint8_t)(atomic_load_explicit(&im->head_memo[k], memory_order_acquire) & ROMFS_HEAD_MEMO_MASK);
}
static inline void romfs_head_memo_set(romfs_img *im, uint64_t k, uint8_t state) {
    if (!im || !im->head_memo || k >= im->n) return;
    uint8_t nv = (uint8_t)(state & ROMFS_HEAD_MEMO_MASK);
    if (!im->e_mapped) {
        atomic_store_explicit(&im->head_memo[k], nv, memory_order_relaxed);
        return;
    }
    uint8_t cur = atomic_load_explicit(&im->head_memo[k], memory_order_relaxed);
    for (;;) {
        uint8_t next = (uint8_t)((cur & ~ROMFS_HEAD_MEMO_MASK) | nv);
        if (cur == next || atomic_compare_exchange_weak_explicit(&im->head_memo[k], &cur, next, memory_order_acq_rel, memory_order_relaxed)) break;
    }
}
static inline uint8_t romfs_memo_to_ent_flags_(uint8_t m) {
    uint8_t f = (uint8_t)(m & (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD | IMG_ENT_PLAIN_HEAD));
    if (m & ROMFS_MEMO_REPORTED) f |= IMG_ENT_REPORTED;
    return f;
}
static inline uint8_t romfs_ent_to_memo_flags_(uint8_t bits) {
    uint8_t m = (uint8_t)(bits & (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD | IMG_ENT_PLAIN_HEAD));
    if (bits & IMG_ENT_REPORTED) m |= ROMFS_MEMO_REPORTED;
    return m;
}
static inline uint8_t romfs_entry_flags_load(const romfs_img *im, uint64_t k) {
    if (!im || !im->e || k >= im->n) return 0;
    if (!im->e_mapped) return __atomic_load_n(&im->e[k].flags, __ATOMIC_RELAXED);
    uint8_t fl = im->e[k].flags;
    if (im->head_memo) fl |= romfs_memo_to_ent_flags_(atomic_load_explicit(&im->head_memo[k], memory_order_acquire));
    return fl;
}
static inline uint8_t romfs_entry_flags_fetch_or(romfs_img *im, uint64_t k, uint8_t bits) {
    if (!im || !im->e || k >= im->n) return 0;
    if (!im->e_mapped) return __atomic_fetch_or(&im->e[k].flags, bits, __ATOMIC_RELAXED);
    uint8_t base = im->e[k].flags;
    if (!im->head_memo) return base;
    uint8_t mb = romfs_ent_to_memo_flags_(bits);
    uint8_t prev = mb ? atomic_fetch_or_explicit(&im->head_memo[k], mb, memory_order_acq_rel)
                      : atomic_load_explicit(&im->head_memo[k], memory_order_acquire);
    return (uint8_t)(base | romfs_memo_to_ent_flags_(prev));
}
static inline uint8_t romfs_entry_flags_or_fetch(romfs_img *im, uint64_t k, uint8_t bits) {
    return (uint8_t)(romfs_entry_flags_fetch_or(im, k, bits) | bits);
}
#ifdef DM_ZSTD
static inline void romfs_zbucket_note_trimmed_locked(romfs_zbucket *b, uint64_t ent_off, uint32_t blk_idx) {
    uint32_t slot = b->trimmed_w++ & (uint32_t)(ROMFS_ZCACHE_WAYS - 1);
    b->trimmed_ent[slot] = ent_off;
    b->trimmed_blk[slot] = blk_idx;
    b->trimmed_valid[slot] = 1;
}
#endif
// Proactive frame-boundary trim: marks cache_slab MADV_FREE_REUSABLE (explicitly invalidating ways) and evicts LRU zcache
// entries up to budget_bytes without destroying reusable backing storage. Tracks retired/released separately.
static inline size_t romfs_image_trim_proactive(romfs_img *m, size_t budget_bytes) {
    if (!m || budget_bytes == 0) return 0;
    const size_t slab_sz = (size_t)ROMFS_CACHE_WAYS * (size_t)ROMFS_CACHE_BLK;
    size_t released = 0;
    if (m->cache_mu_init) {
        pthread_mutex_lock(&m->cache_mu);
        while (m->cache_busy_count > 0) pthread_cond_wait(&m->cache_cv, &m->cache_mu);
        if (m->cache_slab && !m->cache_slab_reusable) {
            for (int w = 0; w < ROMFS_CACHE_WAYS; w++) {
                m->cache_blk_off[w] = UINT64_MAX;
                m->cache_blk_len[w] = 0;
                m->cache_lru[w] = 0;
            }
#if !defined(_WIN32) && defined(MADV_FREE_REUSABLE)
            if (m->cache_slab_mmap) {
                (void)madvise(m->cache_slab, slab_sz, MADV_FREE_REUSABLE);
            }
#endif
            m->cache_slab_reusable = 1;
            m->cache_slab_rebuilt_rem = (uint32_t)slab_sz;
            released += slab_sz;
            atomic_fetch_add_explicit(&m->trim_retired_bytes, (uint64_t)slab_sz, memory_order_relaxed);
            atomic_fetch_add_explicit(&m->trim_released_bytes, (uint64_t)slab_sz, memory_order_relaxed);
        }
        pthread_mutex_unlock(&m->cache_mu);
    }
#ifdef DM_ZSTD
    int any_left = 0;
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
        if (!m->zcache[b].mu_init) continue;
        uint8_t *ev[ROMFS_ZCACHE_WAYS];
        int nev = 0;
        pthread_mutex_lock(&m->zcache[b].mu);
        while (released < budget_bytes) {
            int victim = -1;
            for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
                romfs_zslot *s = &m->zcache[b].ways[w];
                if (!s->data) continue;
                if (victim < 0 || s->lru < m->zcache[b].ways[victim].lru) victim = w;
            }
            if (victim < 0) break;
            romfs_zslot *s = &m->zcache[b].ways[victim];
            size_t sz = s->cap ? (size_t)s->cap : (size_t)s->len;
            ev[nev++] = s->data;
            romfs_zbucket_note_trimmed_locked(&m->zcache[b], s->ent_off, s->blk_idx);
            released += sz;
            atomic_fetch_add_explicit(&m->trim_retired_bytes, (uint64_t)sz, memory_order_relaxed);
            atomic_fetch_add_explicit(&m->trim_released_bytes, (uint64_t)sz, memory_order_relaxed);
            s->data = NULL;
            s->len = 0;
            s->cap = 0;
            s->ent_off = 0;
            s->blk_idx = 0;
            s->is_prefix = 0;
            s->lru = 0;
        }
        for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
            if (m->zcache[b].ways[w].data) { any_left = 1; break; }
        }
        pthread_mutex_unlock(&m->zcache[b].mu);
        for (int i = 0; i < nev; i++) free(ev[i]);
    }
    if (!any_left) __atomic_store_n(&m->zcache_used, 0, __ATOMIC_RELAXED);
#endif
    return released;
}
// Free idle decompressed block caches and seekable offset-table caches under their locks (safe concurrently with readers).
static inline size_t romfs_image_trim(romfs_img *m) {
    if (!m) return 0;
    const size_t slab_sz = (size_t)ROMFS_CACHE_WAYS * (size_t)ROMFS_CACHE_BLK;
    size_t freed = 0;
    if (m->cache_mu_init) {
        uint8_t *slab = NULL;
        uint8_t was_mmap = 0;
        uint8_t was_reusable = 0;
        pthread_mutex_lock(&m->cache_mu);
        while (m->cache_busy_count > 0) pthread_cond_wait(&m->cache_cv, &m->cache_mu);
        if (m->cache_slab) {
            slab = m->cache_slab;
            was_mmap = m->cache_slab_mmap;
            was_reusable = m->cache_slab_reusable;
            m->cache_slab = NULL;
            m->cache_slab_mmap = 0;
            m->cache_slab_reusable = 0;
            m->cache_slab_rebuilt_rem = 0;
            if (!was_reusable) freed += slab_sz;
            for (int w = 0; w < ROMFS_CACHE_WAYS; w++) {
                m->cache_blk_off[w] = UINT64_MAX;
                m->cache_blk_len[w] = 0;
                m->cache_lru[w] = 0;
            }
        }
        pthread_mutex_unlock(&m->cache_mu);
        if (slab) {
#ifndef _WIN32
            if (was_mmap) munmap(slab, slab_sz);
            else
#endif
            free(slab);
        }
    }
#ifdef DM_ZSTD
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
        if (!m->zcache[b].mu_init) continue;
        uint8_t *ev[ROMFS_ZCACHE_WAYS];
        int nev = 0;
        pthread_mutex_lock(&m->zcache[b].mu);
        for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
            romfs_zslot *s = &m->zcache[b].ways[w];
            if (s->data) {
                ev[nev++] = s->data;
                romfs_zbucket_note_trimmed_locked(&m->zcache[b], s->ent_off, s->blk_idx);
                freed += s->cap ? (size_t)s->cap : (size_t)s->len;
                s->data = NULL;
                s->len = 0;
                s->cap = 0;
                s->ent_off = 0;
                s->blk_idx = 0;
                s->is_prefix = 0;
                s->lru = 0;
            }
        }
        pthread_mutex_unlock(&m->zcache[b].mu);
        for (int i = 0; i < nev; i++) free(ev[i]);
    }
    __atomic_store_n(&m->zcache_used, 0, __ATOMIC_RELAXED);
    if (m->zblk_mu_init) {
        uint64_t *ends[ROMFS_ZBLK_META_SLOTS];
        int nends = 0;
        pthread_mutex_lock(&m->zblk_mu);
        for (int i = 0; i < ROMFS_ZBLK_META_SLOTS; i++) {
            romfs_zblk_meta *s = &m->zblk_cache[i];
            if (s->ends) {
                ends[nends++] = s->ends;
                freed += (size_t)s->nblk * sizeof(uint64_t);
                s->ends = NULL;
                s->ent_off = 0;
                s->bsz = 0;
                s->nblk = 0;
                s->lru = 0;
            }
        }
        pthread_mutex_unlock(&m->zblk_mu);
        for (int i = 0; i < nends; i++) free(ends[i]);
    }
#endif
    if (freed) {
        atomic_fetch_add_explicit(&m->trim_retired_bytes, (uint64_t)freed, memory_order_relaxed);
        atomic_fetch_add_explicit(&m->trim_released_bytes, (uint64_t)freed, memory_order_relaxed);
    }
    return freed;
}
static int romfs_image_read(int fd, void *buf, size_t size, off_t off) {
    size_t got = 0;
    while (got < size) {
        ssize_t n = pread(fd, (char *)buf + got, size - got, off + (off_t)got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { if (!n) errno = EINVAL; return 0; }
        got += (size_t)n;
    }
    return 1;
}
static int romfs_image_pread(const romfs_img *m, void *buf, size_t size, uint64_t off) {
    if (!m || !size) return size == 0;
    if (m->part_count == 0) return romfs_image_read(m->fd, buf, size, (off_t)off);
    if (off > m->total_size || (uint64_t)size > m->total_size - off) { errno = EINVAL; return 0; }
    uint8_t *dst = (uint8_t *)buf;
    while (size > 0) {
        uint32_t pi = (uint32_t)(off >> ROMFS_PART_SHIFT);
        uint64_t po = off & (ROMFS_PART_BYTES - 1);
        size_t take = ROMFS_PART_BYTES - po < (uint64_t)size ? (size_t)(ROMFS_PART_BYTES - po) : size;
        if (pi >= m->part_count || m->part_fds[pi] < 0) { errno = EINVAL; return 0; }
        if (!romfs_image_read(m->part_fds[pi], dst, take, (off_t)po)) return 0;
        dst += take;
        off += take;
        size -= take;
    }
    return 1;
}
static inline void romfs_image_radvise(const romfs_img *m, uint64_t off, uint64_t len) {
#if defined(__APPLE__) && defined(F_RDADVISE)
    if (!m || m->map || !len) return;
    int fd = m->fd;
    uint64_t po = off;
    if (m->part_count > 0) {
        uint32_t pi = (uint32_t)(off >> ROMFS_PART_SHIFT);
        if (pi >= m->part_count || m->part_fds[pi] < 0) return;
        fd = m->part_fds[pi];
        po = off & (ROMFS_PART_BYTES - 1);
        if (len > ROMFS_PART_BYTES - po) len = ROMFS_PART_BYTES - po;
    }
    if (len > (512u << 10)) len = (512u << 10);
    struct radvisory ra = { (off_t)po, (int)len };
    (void)fcntl(fd, F_RDADVISE, &ra);
#else
    (void)m; (void)off; (void)len;
#endif
}
static int romfs_parts_parse_total_size(const char *dir, uint64_t *out_size) {
    char pbuf[1280], text[512];
    int pn = snprintf(pbuf, sizeof pbuf, "%s/romfs.id", dir);
    if (pn < 0 || (size_t)pn >= sizeof pbuf) { errno = ENAMETOOLONG; return 0; }
    FILE *f = fopen(pbuf, "r");
    if (!f) { errno = EINVAL; return 0; }
    size_t tn = fread(text, 1, sizeof text - 1, f);
    fclose(f);
    text[tn] = 0;
#ifdef ROMFS_HAS_IDENTITY_PARSE
    romfs_id meta;
    if (!romfs_id_parse(text, &meta) || meta.size < 32) {
        errno = EINVAL;
        return 0;
    }
    *out_size = meta.size;
    return 1;
#else
    if (strncmp(text, "DMROMFSID1", 10) || (text[10] != ' ' && text[10] != '\n' && text[10])) {
        errno = EINVAL;
        return 0;
    }
    int have = 0;
    uint64_t sz = 0;
    const char *p = text + 10;
    while (*p && *p != '\n') {
        while (*p == ' ') p++;
        const char *e = p;
        while (*e && *e != ' ' && *e != '\n') e++;
        const char *eq = memchr(p, '=', (size_t)(e - p));
        if (eq) {
            size_t kn = (size_t)(eq - p), vn = (size_t)(e - eq - 1);
            const char *v = eq + 1;
            if ((kn == 4 && !strncmp(p, "size", 4)) || (kn == 5 && !strncmp(p, "index", 5))) {
                char num[24];
                if (!vn || vn >= sizeof num) { errno = EINVAL; return 0; }
                memcpy(num, v, vn); num[vn] = 0;
                char *end = NULL;
                errno = 0;
                unsigned long long x = strtoull(num, &end, kn == 5 ? 16 : 10);
                if (*end || errno) { errno = EINVAL; return 0; }
                if (kn == 5) have |= 2;
                else { sz = (uint64_t)x; have |= 1; }
            }
        }
        p = e;
    }
    if (have != 3 || sz < 32) { errno = EINVAL; return 0; }
    *out_size = sz;
    return 1;
#endif
}
static inline void romfs_image_set_prefetch(romfs_img *m, int on) {
    if (m) __atomic_store_n(&m->async_prefetch, on ? 1 : 0, __ATOMIC_RELEASE);
}
static int romfs_image_pread_stream(romfs_img *m, void *buf, size_t want, uint64_t file_off) {
#ifdef __APPLE__
    if (!m || m->map || !m->path_copy || __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) return 0;
    if (!__atomic_load_n(&m->async_prefetch, __ATOMIC_ACQUIRE)) return 0;
    if (want < (1u << 20)) return 0;
    if (((file_off | (uint64_t)want | (uint64_t)(uintptr_t)buf) & 0x3FFFull) != 0) return 0;
    int sfd = atomic_load_explicit(&m->stream_fd, memory_order_acquire);
    if (sfd == -2) return 0;
    if (sfd == -1) {
        int nfd = open(m->path_copy, O_RDONLY | O_CLOEXEC);
        if (nfd >= 0) {
#ifdef F_NOCACHE
            (void)fcntl(nfd, F_NOCACHE, 1);
#endif
#ifdef F_RDAHEAD
            (void)fcntl(nfd, F_RDAHEAD, 1);
#endif
            int exp = -1;
            if (!atomic_compare_exchange_strong_explicit(&m->stream_fd, &exp, nfd, memory_order_acq_rel, memory_order_acquire)) {
                close(nfd);
                sfd = exp;
            } else {
                sfd = nfd;
            }
        } else {
            int exp = -1;
            (void)atomic_compare_exchange_strong_explicit(&m->stream_fd, &exp, -2, memory_order_acq_rel, memory_order_acquire);
            return 0;
        }
    }
    if (sfd < 0) return 0;
    if (romfs_image_read(sfd, buf, want, (off_t)file_off)) {
        atomic_fetch_add_explicit(&m->stream_reads, 1, memory_order_relaxed);
        return 1;
    }
#else
    (void)m; (void)buf; (void)want; (void)file_off;
#endif
    return 0;
}
// Ensure 64 KiB block blk (< m->data_end, ROMFS_CACHE_BLK-aligned) is resident in m->cache_slab.
// Caller must hold m->cache_mu; reserves an unbusy way and preads directly into m->cache_slab with cache_mu unlocked
// (zero per-miss malloc/free/memcpy, and deduplicates concurrent misses on the same block).
// Returns way index [0 .. ROMFS_CACHE_WAYS-1], -1 on pread error (errno set), or -2 on slab OOM / all ways busy.
static inline int romfs_cache_fill_locked(romfs_img *m, uint64_t blk) {
    const size_t slab_sz = (size_t)ROMFS_CACHE_WAYS * (size_t)ROMFS_CACHE_BLK;
    for (;;) {
        if (m->cache_slab && !m->cache_slab_reusable) {
            for (int w = 0; w < ROMFS_CACHE_WAYS; w++) {
                if (!m->cache_way_busy[w] && m->cache_blk_off[w] == blk) {
                    m->cache_lru[w] = ++m->cache_tick;
                    return w;
                }
            }
            int waiting = 0;
            for (int w = 0; w < ROMFS_CACHE_WAYS; w++) {
                if (m->cache_way_busy[w] && m->cache_way_pending[w] == blk) { waiting = 1; break; }
            }
            if (waiting) {
                pthread_cond_wait(&m->cache_cv, &m->cache_mu);
                continue;
            }
        }
        if (!m->cache_slab) {
#if !defined(_WIN32) && defined(MAP_ANON)
            void *mp = mmap(NULL, slab_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (mp != MAP_FAILED) {
                m->cache_slab = (uint8_t *)mp;
                m->cache_slab_mmap = 1;
            } else
#endif
            {
                m->cache_slab = (uint8_t *)malloc(slab_sz);
                m->cache_slab_mmap = 0;
            }
            if (!m->cache_slab) return -2;
            m->cache_slab_reusable = 0;
            for (int w = 0; w < ROMFS_CACHE_WAYS; w++) {
                m->cache_blk_off[w] = UINT64_MAX;
                m->cache_blk_len[w] = 0;
                m->cache_lru[w] = 0;
                m->cache_way_busy[w] = 0;
                m->cache_way_pending[w] = UINT64_MAX;
            }
        } else if (m->cache_slab_reusable) {
#if !defined(_WIN32) && defined(MADV_FREE_REUSE)
            if (m->cache_slab_mmap) (void)madvise(m->cache_slab, slab_sz, MADV_FREE_REUSE);
#endif
            m->cache_slab_reusable = 0;
            for (int w = 0; w < ROMFS_CACHE_WAYS; w++) {
                m->cache_blk_off[w] = UINT64_MAX;
                m->cache_blk_len[w] = 0;
                m->cache_lru[w] = 0;
            }
        }
        int victim = -1;
        for (int w = 0; w < ROMFS_CACHE_WAYS; w++) {
            if (m->cache_way_busy[w]) continue;
            if (m->cache_blk_off[w] == UINT64_MAX) { victim = w; break; }
            if (victim < 0 || m->cache_lru[w] < m->cache_lru[victim]) victim = w;
        }
        if (victim < 0) return -2;   // all 4 ways concurrently filling other blocks: bypass cache without stalling

        uint64_t avail = m->data_end - blk;
        size_t fill_want = avail < (uint64_t)ROMFS_CACHE_BLK ? (size_t)avail : (size_t)ROMFS_CACHE_BLK;
        uint8_t *slot = m->cache_slab + (size_t)victim * (size_t)ROMFS_CACHE_BLK;
        m->cache_way_busy[victim] = 1;
        m->cache_way_pending[victim] = blk;
        m->cache_blk_off[victim] = UINT64_MAX;
        m->cache_blk_len[victim] = 0;
        m->cache_busy_count++;
        pthread_mutex_unlock(&m->cache_mu);

        size_t filled = 0;
        int err = 0;
        if (romfs_image_pread(m, slot, fill_want, blk)) {
            filled = fill_want;
        } else {
            err = errno ? errno : EIO;
        }

        pthread_mutex_lock(&m->cache_mu);
        m->cache_way_busy[victim] = 0;
        m->cache_way_pending[victim] = UINT64_MAX;
        m->cache_busy_count--;
        if (err) {
            m->cache_blk_off[victim] = UINT64_MAX;
            m->cache_blk_len[victim] = 0;
            pthread_cond_broadcast(&m->cache_cv);
            errno = err;
            return -1;
        }
        if (filled && m->cache_slab_rebuilt_rem > 0u) {
            uint32_t take = (uint32_t)(filled < m->cache_slab_rebuilt_rem ? filled : m->cache_slab_rebuilt_rem);
            m->cache_slab_rebuilt_rem -= take;
            atomic_fetch_add_explicit(&m->trim_rebuilt_bytes, (uint64_t)take, memory_order_relaxed);
        }
        m->cache_blk_off[victim] = blk;
        m->cache_blk_len[victim] = (uint32_t)filled;
        m->cache_lru[victim] = ++m->cache_tick;
        pthread_cond_broadcast(&m->cache_cv);
        return victim;
    }
}

// Thread-safe 4 x 64 KiB small-read cache for immutable DMROMFS1/2 raw data blocks (eliminates kernel pread traps on small BYML/SARC/BFRES/.pak/.utoc header reads).
// Returns >= 0 (bytes copied), -1 on underlying pread error (errno preserved), or -2 to signal bypass (size > ROMFS_CACHE_MAX_READ, disabled, out of data_end, or slab OOM).
static inline ssize_t romfs_image_pread_cached(romfs_img *m, void *buf, size_t sz, uint64_t off) {
    if (!m || !buf || !sz || sz > ROMFS_CACHE_MAX_READ ||
        __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) ||
        off >= m->data_end)
        return -2;
    uint64_t rem = m->data_end - off;
    size_t want = (uint64_t)sz < rem ? sz : (size_t)rem;
    size_t done = 0;
    while (done < want) {
        uint64_t cur = off + (uint64_t)done;
        uint64_t blk = cur & ~(uint64_t)(ROMFS_CACHE_BLK - 1);
        size_t in_blk = (size_t)(cur - blk);
        size_t take = want - done;
        if (take > (size_t)ROMFS_CACHE_BLK - in_blk) take = (size_t)ROMFS_CACHE_BLK - in_blk;
        pthread_mutex_lock(&m->cache_mu);
        int hit = romfs_cache_fill_locked(m, blk);
        if (hit < 0) {
            int e = errno;
            pthread_mutex_unlock(&m->cache_mu);
            if (hit == -2 && done > 0) {
                if (!romfs_image_pread(m, (uint8_t *)buf + done, take, cur)) return -1;
                done += take;
                continue;
            }
            if (hit == -1) errno = e;
            return hit;
        }
        uint32_t blen = m->cache_blk_len[hit];
        if (in_blk >= blen) {
            pthread_mutex_unlock(&m->cache_mu);
            break;
        }
        size_t can = (size_t)blen - in_blk;
        size_t copy = take < can ? take : can;
        memcpy((uint8_t *)buf + done, m->cache_slab + (size_t)hit * (size_t)ROMFS_CACHE_BLK + in_blk, copy);
        pthread_mutex_unlock(&m->cache_mu);
        done += copy;
        if (copy < take) break;
    }
    return (ssize_t)done;
}

// Lock-free pointer into the whole-image PROT_READ mmap when mapped and caching is enabled.
static inline const uint8_t *romfs_image_mapped(const romfs_img *m, uint64_t off, size_t sz) {
    if (!m || !m->map || __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) return NULL;
    if (off > m->data_end || (uint64_t)sz > m->data_end - off) return NULL;
    return m->map + off;
}

// Read immutable image metadata or small payloads through mmap (lock-free), else 4 x 64 KiB cache, else pread.
static inline int romfs_image_meta_read(romfs_img *m, void *buf, size_t sz, uint64_t off) {
    const uint8_t *mp = romfs_image_mapped(m, off, sz);
    if (mp) {
        if (sz) memcpy(buf, mp, sz);
        return 1;
    }
    if (sz > 0 && sz <= ROMFS_CACHE_MAX_READ) {
        ssize_t cr = romfs_image_pread_cached(m, buf, sz, off);
        if (cr == (ssize_t)sz) return 1;
        if (cr >= 0) { errno = EINVAL; return 0; }
        if (cr == -1) return 0;
    }
    return romfs_image_pread(m, buf, sz, off);
}

#ifdef DM_ZSTD
static const ZSTD_DDict *romfs_image_ddict(romfs_img *m) {
    if (!m || !m->dict_size) return NULL;
    int st = __atomic_load_n(&m->ddict_state, __ATOMIC_ACQUIRE);
    if (st != 0) return st > 0 ? m->ddict : NULL;
    pthread_mutex_lock(&m->ddict_mu);
    st = __atomic_load_n(&m->ddict_state, __ATOMIC_RELAXED);
    if (st == 0) {
        ZSTD_DDict *dd = NULL;
        const uint8_t *mp = romfs_image_mapped(m, m->dict_off, (size_t)m->dict_size);
        if (mp) {
            dd = dm_zstd_ddict_create(mp, (size_t)m->dict_size);
        } else {
            uint8_t *raw = (uint8_t *)malloc((size_t)m->dict_size);
            if (raw && romfs_image_pread(m, raw, (size_t)m->dict_size, m->dict_off)) {
                dd = dm_zstd_ddict_create(raw, (size_t)m->dict_size);
            }
            free(raw);
        }
        m->ddict = dd;
        __atomic_store_n(&m->ddict_state, dd ? 1 : -1, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&m->ddict_mu);
    return m->ddict;
}

// Look up (ent_off, blk_idx) in the 8-way lock-striped Zstd block cache. Returns 1 on hit and copies [in_blk .. in_blk+copy) into dst.
// Prefix entries (is_prefix == 1) only hit when the requested range lies completely within s->len.
static int romfs_zcache_get(romfs_img *m, uint64_t ent_off, uint32_t blk_idx, size_t in_blk, size_t copy, void *dst) {
    if (!__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) || __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) return 0;
    romfs_zbucket *b = &m->zcache[((ent_off >> 4) ^ (uint64_t)blk_idx) & (ROMFS_ZCACHE_BUCKETS - 1)];
    pthread_mutex_lock(&b->mu);
    for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
        romfs_zslot *s = &b->ways[w];
        if (s->data && s->ent_off == ent_off && s->blk_idx == blk_idx) {
            if (in_blk > s->len || copy > (size_t)(s->len - in_blk)) { pthread_mutex_unlock(&b->mu); return 0; }
            s->lru = ++b->tick;
            memcpy(dst, s->data + in_blk, copy);
            pthread_mutex_unlock(&b->mu);
            return 1;
        }
    }
    pthread_mutex_unlock(&b->mu);
    return 0;
}

// Install a freshly-decompressed block or prefix buffer (takes ownership of *data_io, setting *data_io = NULL on adoption).
// If a prefix entry already exists for (ent_off, blk_idx), a full-frame entry or strictly longer prefix replaces it in-place.
static void romfs_zcache_put_ex(romfs_img *m, uint64_t ent_off, uint32_t blk_idx,
                                uint8_t **data_io, uint32_t len, uint32_t cap, uint8_t is_prefix) {
    if (!data_io || !*data_io || __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) return;
    romfs_zbucket *b = &m->zcache[((ent_off >> 4) ^ (uint64_t)blk_idx) & (ROMFS_ZCACHE_BUCKETS - 1)];
    pthread_mutex_lock(&b->mu);
    for (int t = 0; t < ROMFS_ZCACHE_WAYS; t++) {
        if (b->trimmed_valid[t] && b->trimmed_ent[t] == ent_off && b->trimmed_blk[t] == blk_idx) {
            b->trimmed_valid[t] = 0;
            atomic_fetch_add_explicit(&m->trim_rebuilt_bytes, (uint64_t)len, memory_order_relaxed);
            break;
        }
    }
    int victim = 0;
    for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
        romfs_zslot *s = &b->ways[w];
        if (s->data && s->ent_off == ent_off && s->blk_idx == blk_idx) {
            if ((s->is_prefix && !is_prefix) || (s->is_prefix && is_prefix && len > s->len)) {
                uint8_t *evicted = s->data;
                uint32_t evicted_cap = s->cap;
                s->data = *data_io;
                s->cap = cap;
                s->len = len;
                s->is_prefix = is_prefix;
                s->lru = ++b->tick;
                *data_io = NULL;
                pthread_mutex_unlock(&b->mu);
                if (evicted) dm_zstd_give_blk(evicted, evicted_cap);
                return;
            }
            s->lru = ++b->tick;
            pthread_mutex_unlock(&b->mu);
            return;
        }
        if (!s->data) { victim = w; break; }
        if (b->ways[victim].data && s->lru < b->ways[victim].lru) victim = w;
    }
    romfs_zslot *v = &b->ways[victim];
    uint8_t *evicted = v->data;
    uint32_t evicted_cap = v->cap;
    v->data = *data_io;
    v->cap = cap;
    v->len = len;
    v->is_prefix = is_prefix;
    v->ent_off = ent_off;
    v->blk_idx = blk_idx;
    v->lru = ++b->tick;
    *data_io = NULL;
    __atomic_store_n(&m->zcache_used, 1, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&b->mu);
    if (evicted) dm_zstd_give_blk(evicted, evicted_cap);
}
static void romfs_zcache_put(romfs_img *m, uint64_t ent_off, uint32_t blk_idx, uint8_t **data_io, uint32_t len, uint32_t cap) {
    romfs_zcache_put_ex(m, ent_off, blk_idx, data_io, len, cap, 0);
}

static size_t romfs_lz4_decode_raw(void *dst, size_t dst_len, const uint8_t *src, size_t src_len) {
#ifdef __APPLE__
    return compression_decode_buffer((uint8_t *)dst, dst_len, src, src_len, NULL, COMPRESSION_LZ4_RAW);
#else
    const uint8_t *ip = src, *iend = src + src_len;
    uint8_t *op = (uint8_t *)dst, *oend = op + dst_len;
    while (ip < iend) {
        uint8_t tok = *ip++;
        size_t lit = tok >> 4;
        if (lit == 15) { uint8_t s; do { if (ip >= iend) return 0; s = *ip++; lit += s; } while (s == 255); }
        if (lit > (size_t)(iend - ip) || lit > (size_t)(oend - op)) return 0;
        memcpy(op, ip, lit); ip += lit; op += lit;
        if (ip >= iend) break;
        if ((size_t)(iend - ip) < 2) return 0;
        size_t off = (size_t)ip[0] | ((size_t)ip[1] << 8); ip += 2;
        if (!off || off > (size_t)(op - (uint8_t *)dst)) return 0;
        size_t mlen = (tok & 0x0Fu) + 4u;
        if ((tok & 0x0Fu) == 15u) { uint8_t s; do { if (ip >= iend) return 0; s = *ip++; mlen += s; } while (s == 255); }
        if (mlen > (size_t)(oend - op)) return 0;
        const uint8_t *mp = op - off;
        while (mlen--) *op++ = *mp++;
    }
    return (size_t)(op - (uint8_t *)dst);
#endif
}

static inline int romfs_decode_frame_common(romfs_img *m, uint64_t file_off, uint32_t stored_len, void *dst, size_t dst_len, int is_lz4, const ZSTD_DDict *ddict) {
    if (!stored_len || file_off > m->data_end || (uint64_t)stored_len > m->data_end - file_off) { errno = EINVAL; return 0; }
    const uint8_t *mp = romfs_image_mapped(m, file_off, stored_len);
    if (mp) {
        size_t got = is_lz4 ? romfs_lz4_decode_raw(dst, dst_len, mp, stored_len)
                            : dm_zstd_decompress(dst, dst_len, mp, stored_len, ddict);
        if (got != dst_len) { errno = EIO; return 0; }
        return 1;
    }
    uint8_t sbuf[512];
    int owned = 0;
    uint8_t *cbuf = stored_len <= sizeof sbuf ? sbuf : dm_zstd_scratch(stored_len, &owned);
    if (!cbuf) { errno = ENOMEM; return 0; }
    int ok = romfs_image_meta_read(m, cbuf, stored_len, file_off);
    if (ok) {
        size_t got = is_lz4 ? romfs_lz4_decode_raw(dst, dst_len, cbuf, stored_len)
                            : dm_zstd_decompress(dst, dst_len, cbuf, stored_len, ddict);
        if (got != dst_len) { errno = EIO; ok = 0; }
    }
    if (owned) free(cbuf);
    return ok;
}

static int romfs_zstd_decode_frame(romfs_img *m, uint64_t file_off, uint32_t stored_len, void *dst, size_t dst_len, const ZSTD_DDict *ddict) {
    return romfs_decode_frame_common(m, file_off, stored_len, dst, dst_len, 0, ddict);
}

static int romfs_lz4_decode_frame(romfs_img *m, uint64_t file_off, uint32_t stored_len, void *dst, size_t dst_len) {
    return romfs_decode_frame_common(m, file_off, stored_len, dst, dst_len, 1, NULL);
}

static int romfs_zcache_has(romfs_img *m, uint64_t ent_off, uint32_t blk_idx) {
    if (!__atomic_load_n(&m->zcache_used, __ATOMIC_RELAXED) || __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) return 0;
    uint32_t bi = (uint32_t)(((ent_off >> 4) ^ (uint64_t)blk_idx) & (ROMFS_ZCACHE_BUCKETS - 1));
    romfs_zbucket *b = &m->zcache[bi];
    if (!b->mu_init) return 0;
    int hit = 0;
    pthread_mutex_lock(&b->mu);
    for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++) {
        romfs_zslot *s = &b->ways[w];
        if (s->data && !s->is_prefix && s->ent_off == ent_off && s->blk_idx == blk_idx) { hit = 1; break; }
    }
    pthread_mutex_unlock(&b->mu);
    return hit;
}

static int romfs_inflight_acquire(romfs_img *m, uint64_t ent_off, uint32_t blk_idx, int *out_slot) {
    *out_slot = -1;
    if (!m || !m->inflight_init || __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) return 2;
    pthread_mutex_lock(&m->inflight_mu);
    int free_slot = -1;
    for (int i = 0; i < ROMFS_INFLIGHT_SLOTS; i++) {
        romfs_inflight_slot_t *s = &m->inflight[i];
        if (s->busy && s->ent_off == ent_off && s->blk_idx == blk_idx) {
            s->waiters++;
            while (s->busy && s->ent_off == ent_off && s->blk_idx == blk_idx) {
                pthread_cond_wait(&m->inflight_cv, &m->inflight_mu);
            }
            s->waiters--;
            pthread_mutex_unlock(&m->inflight_mu);
            atomic_fetch_add_explicit(&m->dedup_hits, 1, memory_order_relaxed);
            return 0;
        }
        if (!s->busy && s->waiters == 0 && free_slot < 0) free_slot = i;
    }
    if (free_slot >= 0) {
        romfs_inflight_slot_t *s = &m->inflight[free_slot];
        s->ent_off = ent_off;
        s->blk_idx = blk_idx;
        s->busy = 1;
        pthread_mutex_unlock(&m->inflight_mu);
        *out_slot = free_slot;
        return 1;
    }
    pthread_mutex_unlock(&m->inflight_mu);
    return 2;
}

static void romfs_inflight_release(romfs_img *m, int slot) {
    if (!m || !m->inflight_init || slot < 0 || slot >= ROMFS_INFLIGHT_SLOTS) return;
    pthread_mutex_lock(&m->inflight_mu);
    romfs_inflight_slot_t *s = &m->inflight[slot];
    s->busy = 0;
    if (s->waiters > 0) pthread_cond_broadcast(&m->inflight_cv);
    pthread_mutex_unlock(&m->inflight_mu);
}

static int romfs_decode_blk_slice(romfs_img *m, uint64_t ent_off, uint32_t bi, uint64_t file_off,
                                  uint32_t stored_len, uint32_t blk_len, uint8_t is_lz4,
                                  size_t in_blk, size_t copy, uint8_t *dst, int is_worker) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (dst) {
            if (romfs_zcache_get(m, ent_off, bi, in_blk, copy, dst)) return 1;
        } else {
            if (romfs_zcache_has(m, ent_off, bi)) return 1;
        }
        int slot = -1;
        int acq = romfs_inflight_acquire(m, ent_off, bi, &slot);
        if (acq == 0) {
            if (attempt == 0) continue;
            // Peer finished but block was evicted or cache disabled: re-acquire or decode directly.
            if (dst && romfs_zcache_get(m, ent_off, bi, in_blk, copy, dst)) return 1;
            if (!dst && romfs_zcache_has(m, ent_off, bi)) return 1;
        }
        uint32_t dec_cap = 0;
        uint8_t *dec = dm_zstd_take_blk(blk_len, &dec_cap);
        if (!dec) {
            romfs_inflight_release(m, slot);
            errno = ENOMEM;
            return 0;
        }
        int dec_ok = is_lz4
            ? romfs_lz4_decode_frame(m, file_off, stored_len, dec, blk_len)
            : romfs_zstd_decode_frame(m, file_off, stored_len, dec, blk_len, NULL);
        if (!dec_ok) {
            int e = errno;
            dm_zstd_give_blk(dec, dec_cap);
            romfs_inflight_release(m, slot);
            errno = e;
            return 0;
        }
        if (dst && copy) memcpy(dst, dec + in_blk, copy);
        romfs_zcache_put(m, ent_off, bi, &dec, blk_len, dec_cap);
        if (dec) dm_zstd_give_blk(dec, dec_cap);
        romfs_inflight_release(m, slot);
        if (is_worker) atomic_fetch_add_explicit(&m->par_decoded, 1, memory_order_relaxed);
        return 1;
    }
    return 0;
}

typedef struct {
    uint32_t bi;
    uint64_t file_off;
    uint32_t stored_len;
    uint32_t blk_len;
    size_t in_blk;
    size_t copy;
    uint8_t *user_dst;
    _Atomic int status;   // 0 = pending, 1 = ok, -1 = error
    int err;
} romfs_par_item_t;

typedef struct {
    romfs_img *m;
    uint64_t ent_off;
    uint8_t is_lz4;
    uint32_t count;
    _Atomic uint32_t next_idx;
    uint32_t active_workers;
    int queued;
    romfs_par_item_t items[ROMFS_PAR_BATCH_MAX];
} romfs_par_group_t;

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t work_cv;
    pthread_cond_t done_cv;
    romfs_par_group_t *groups[ROMFS_PAR_GROUPS_MAX];
    int ngroups;
    int started;
} romfs_par_pool_t;

static romfs_par_pool_t g_romfs_par = {
    .mu = PTHREAD_MUTEX_INITIALIZER,
    .work_cv = PTHREAD_COND_INITIALIZER,
    .done_cv = PTHREAD_COND_INITIALIZER,
};
static pthread_once_t g_romfs_par_once = PTHREAD_ONCE_INIT;

static void *romfs_par_worker_main(void *arg) {
    (void)arg;
#if defined(__APPLE__) && (!defined(__STRICT_ANSI__) || defined(_DARWIN_C_SOURCE))
    (void)pthread_setname_np("dm.romfs.dec");
#endif
    for (;;) {
        pthread_mutex_lock(&g_romfs_par.mu);
        romfs_par_group_t *grp = NULL;
        for (;;) {
            for (int i = 0; i < g_romfs_par.ngroups; i++) {
                romfs_par_group_t *cand = g_romfs_par.groups[i];
                if (cand && atomic_load_explicit(&cand->next_idx, memory_order_relaxed) < cand->count) {
                    grp = cand;
                    break;
                }
            }
            if (grp) {
                grp->active_workers++;
                break;
            }
            pthread_cond_wait(&g_romfs_par.work_cv, &g_romfs_par.mu);
        }
        pthread_mutex_unlock(&g_romfs_par.mu);

        for (;;) {
            uint32_t idx = atomic_fetch_add_explicit(&grp->next_idx, 1, memory_order_acq_rel);
            if (idx >= grp->count) break;
            romfs_par_item_t *it = &grp->items[idx];
            int ok = romfs_decode_blk_slice(grp->m, grp->ent_off, it->bi, it->file_off,
                                            it->stored_len, it->blk_len, grp->is_lz4,
                                            it->in_blk, it->copy, it->user_dst, 1);
            if (!ok) it->err = errno ? errno : EIO;
            atomic_store_explicit(&it->status, ok ? 1 : -1, memory_order_release);
        }

        pthread_mutex_lock(&g_romfs_par.mu);
        grp->active_workers--;
        if (grp->active_workers == 0 && !grp->queued) {
            pthread_cond_broadcast(&g_romfs_par.done_cv);
        }
        pthread_mutex_unlock(&g_romfs_par.mu);
    }
    return NULL;
}

static void romfs_par_pool_init(void) {
    pthread_attr_t attr;
    if (pthread_attr_init(&attr) != 0) return;
    (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
#if defined(__APPLE__) && (!defined(__STRICT_ANSI__) || defined(_DARWIN_C_SOURCE))
    (void)pthread_attr_set_qos_class_np(&attr, QOS_CLASS_UTILITY, 0);
#endif
    int spawned = 0;
    for (int i = 0; i < ROMFS_DEC_WORKERS; i++) {
        pthread_t tid;
        if (pthread_create(&tid, &attr, romfs_par_worker_main, NULL) == 0) spawned++;
    }
    (void)pthread_attr_destroy(&attr);
    pthread_mutex_lock(&g_romfs_par.mu);
    g_romfs_par.started = spawned;
    pthread_mutex_unlock(&g_romfs_par.mu);
}

static int romfs_par_run_batch(romfs_par_group_t *grp) {
    if (!grp || grp->count == 0) return 1;
    if (grp->count == 1) {
        romfs_par_item_t *it = &grp->items[0];
        return romfs_decode_blk_slice(grp->m, grp->ent_off, it->bi, it->file_off,
                                      it->stored_len, it->blk_len, grp->is_lz4,
                                      it->in_blk, it->copy, it->user_dst, 0);
    }
    (void)pthread_once(&g_romfs_par_once, romfs_par_pool_init);
    atomic_init(&grp->next_idx, 0);
    grp->active_workers = 0;
    grp->queued = 0;
    for (uint32_t i = 0; i < grp->count; i++) {
        atomic_init(&grp->items[i].status, 0);
        grp->items[i].err = 0;
    }
    pthread_mutex_lock(&g_romfs_par.mu);
    if (g_romfs_par.started > 0 && g_romfs_par.ngroups < ROMFS_PAR_GROUPS_MAX) {
        g_romfs_par.groups[g_romfs_par.ngroups++] = grp;
        grp->queued = 1;
        if (grp->count >= 3u) pthread_cond_broadcast(&g_romfs_par.work_cv);
        else pthread_cond_signal(&g_romfs_par.work_cv);
    }
    pthread_mutex_unlock(&g_romfs_par.mu);

    // Caller immediately steals work alongside QOS_CLASS_UTILITY workers (zero priority inversion).
    for (;;) {
        uint32_t idx = atomic_fetch_add_explicit(&grp->next_idx, 1, memory_order_acq_rel);
        if (idx >= grp->count) break;
        romfs_par_item_t *it = &grp->items[idx];
        int ok = romfs_decode_blk_slice(grp->m, grp->ent_off, it->bi, it->file_off,
                                        it->stored_len, it->blk_len, grp->is_lz4,
                                        it->in_blk, it->copy, it->user_dst, 0);
        if (!ok) it->err = errno ? errno : EIO;
        atomic_store_explicit(&it->status, ok ? 1 : -1, memory_order_release);
    }

    if (grp->queued) {
        pthread_mutex_lock(&g_romfs_par.mu);
        for (int i = 0; i < g_romfs_par.ngroups; i++) {
            if (g_romfs_par.groups[i] == grp) {
                g_romfs_par.groups[i] = g_romfs_par.groups[--g_romfs_par.ngroups];
                g_romfs_par.groups[g_romfs_par.ngroups] = NULL;
                break;
            }
        }
        grp->queued = 0;
        while (grp->active_workers > 0) {
            pthread_cond_wait(&g_romfs_par.done_cv, &g_romfs_par.mu);
        }
        pthread_mutex_unlock(&g_romfs_par.mu);
    }

    for (uint32_t i = 0; i < grp->count; i++) {
        if (atomic_load_explicit(&grp->items[i].status, memory_order_acquire) != 1) {
            errno = grp->items[i].err ? grp->items[i].err : EIO;
            return 0;
        }
    }
    return 1;
}

#ifdef __APPLE__
typedef struct {
    romfs_img *m;
    uint64_t ent_off;
    uint64_t file_off;
    uint32_t blk_idx;
    uint32_t stored_len;
    uint32_t blk_len;
    uint8_t is_lz4;
} romfs_pf_job_t;

static dispatch_queue_t romfs_prefetch_q(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t a = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, -4);
        q = dispatch_queue_create("dm.romfs.prefetch", a);
    });
    return q;
}

static void romfs_prefetch_run(void *arg) {
    romfs_pf_job_t *j = (romfs_pf_job_t *)arg;
    romfs_img *m = j->m;
    if (!__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) {
        (void)romfs_decode_blk_slice(m, j->ent_off, j->blk_idx, j->file_off,
                                     j->stored_len, j->blk_len, j->is_lz4,
                                     0, 0, NULL, 0);
    }
    pthread_mutex_lock(&m->pf_mu);
    m->pf_inflight--;
    if (m->pf_inflight == 0 && m->pf_closing) pthread_cond_broadcast(&m->pf_cv);
    pthread_mutex_unlock(&m->pf_mu);
    free(j);
}
#endif

// Fused full-entry single-frame Zstd decode: lock-free direct decompress from mmap when mapped,
// else reads [u32 stored_len][frame] under one cache_mu lock when within a 64 KiB slab block.
static int romfs_zstd_decode_ent_full(romfs_img *m, uint64_t ent_off, void *dst, size_t dst_len, const ZSTD_DDict *ddict) {
    if (ent_off > m->data_end || m->data_end - ent_off < 4) { errno = EINVAL; return 0; }
    const uint8_t *mp = romfs_image_mapped(m, ent_off, 4);
    if (mp) {
        uint32_t slen = 0;
        memcpy(&slen, mp, 4);
        return romfs_zstd_decode_frame(m, ent_off + 4, slen, dst, dst_len, ddict);
    }
    if (!__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) && m->cache_mu_init) {
        uint64_t blk = ent_off & ~((uint64_t)ROMFS_CACHE_BLK - 1);
        size_t in_blk = (size_t)(ent_off - blk);
        if (in_blk + 4 <= (size_t)ROMFS_CACHE_BLK) {
            pthread_mutex_lock(&m->cache_mu);
            int hit = romfs_cache_fill_locked(m, blk);
            if (hit == -1) {
                int e = errno;
                pthread_mutex_unlock(&m->cache_mu);
                errno = e;
                return 0;
            }
            if (hit >= 0) {
                uint32_t blen = m->cache_blk_len[hit];
                if (in_blk + 4 > (size_t)blen) {
                    pthread_mutex_unlock(&m->cache_mu);
                    errno = EINVAL;
                    return 0;
                }
                const uint8_t *slot = m->cache_slab + (size_t)hit * (size_t)ROMFS_CACHE_BLK;
                uint32_t slen = 0;
                memcpy(&slen, slot + in_blk, 4);
                if (!slen || (uint64_t)slen > m->data_end - (ent_off + 4)) {
                    pthread_mutex_unlock(&m->cache_mu);
                    errno = EINVAL;
                    return 0;
                }
                if ((uint64_t)slen <= (uint64_t)((size_t)blen - (in_blk + 4))) {
                    uint8_t sbuf[512];
                    int owned = 0;
                    uint8_t *cbuf = slen <= sizeof sbuf ? sbuf : dm_zstd_scratch(slen, &owned);
                    if (!cbuf) {
                        pthread_mutex_unlock(&m->cache_mu);
                        errno = ENOMEM;
                        return 0;
                    }
                    memcpy(cbuf, slot + in_blk + 4, slen);
                    pthread_mutex_unlock(&m->cache_mu);
                    size_t got = dm_zstd_decompress(dst, dst_len, cbuf, slen, ddict);
                    if (owned) free(cbuf);
                    if (got != dst_len) { errno = EIO; return 0; }
                    return 1;
                }
                pthread_mutex_unlock(&m->cache_mu);
                return romfs_zstd_decode_frame(m, ent_off + 4, slen, dst, dst_len, ddict);
            }
            pthread_mutex_unlock(&m->cache_mu);
        }
    }
    uint32_t slen = 0;
    if (!romfs_image_meta_read(m, &slen, 4, ent_off)) return 0;
    return romfs_zstd_decode_frame(m, ent_off + 4, slen, dst, dst_len, ddict);
}

// Streaming prefix decode for large (> ROMFS_ZBLK_MAX) single-frame Zstd / dictionary-Zstd entries.
// Reads compressed input in chunks (starting with a 4 KiB cached read) and stops as soon as
// [off .. off + want) is produced, without allocating or decompressing the full multi-MB frame.
// Always resets the TLS ZSTD_DCtx session and parameters on exit so subsequent one-shot decodes see a clean context.
static int romfs_zstd_decode_prefix(romfs_img *m, uint64_t file_off, uint32_t stored_len, void *dst, uint64_t off, size_t want, const ZSTD_DDict *ddict) {
    if (!m || !dst || !want ||
        off > (uint64_t)ROMFS_ZPREFIX_MAX || want > (size_t)ROMFS_ZPREFIX_MAX - (size_t)off ||
        !stored_len || file_off > m->data_end || (uint64_t)stored_len > m->data_end - file_off) {
        errno = EINVAL;
        return 0;
    }
    ZSTD_DCtx *ctx = dm_zstd_dctx();
    int own_ctx = 0;
    if (!ctx) {
        ctx = ZSTD_createDCtx();
        own_ctx = 1;
    }
    if (!ctx) { errno = ENOMEM; return 0; }
    if (!dm_zstd_stream_begin(ctx, ddict)) {
        if (own_ctx) ZSTD_freeDCtx(ctx);
        errno = EIO;
        return 0;
    }
    size_t target = (size_t)off + want;
    int do_cache = (file_off >= 4 && !__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED));
    size_t req = (do_cache && target < 4096u) ? 4096u : target;
    uint32_t out_cap = 0;
    uint8_t *out_buf = dm_zstd_take_blk((uint32_t)req, &out_cap);
    if (!out_buf) {
        if (own_ctx) ZSTD_freeDCtx(ctx);
        else dm_zstd_dctx_reset(ctx);
        errno = ENOMEM;
        return 0;
    }
    size_t out_lim = do_cache
        ? (out_cap < (uint32_t)ROMFS_ZPREFIX_MAX ? (size_t)out_cap : (size_t)ROMFS_ZPREFIX_MAX)
        : target;
    ZSTD_outBuffer out = { out_buf, out_lim, 0 };
    int ok = 0, err = 0;
    uint8_t *in_buf = NULL;
    int in_owned = 0;
    const uint8_t *mp = romfs_image_mapped(m, file_off, stored_len);
    if (mp) {
        ZSTD_inBuffer in = { mp, stored_len, 0 };
        while (out.pos < target) {
            size_t prev_in = in.pos, prev_out = out.pos;
            size_t ret = ZSTD_decompressStream(ctx, &out, &in);
            if (ZSTD_isError(ret)) { err = EIO; break; }
            if (out.pos >= target) { ok = 1; break; }
            if (ret == 0 || (in.pos == prev_in && out.pos == prev_out)) { err = EIO; break; }
        }
        goto done;
    }
    size_t in_cap = stored_len < 16384u ? (size_t)stored_len : 16384u;
    in_buf = dm_zstd_scratch(in_cap, &in_owned);
    if (!in_buf) {
        err = ENOMEM;
        goto done;
    }
    ZSTD_inBuffer in = { in_buf, 0, 0 };
    uint32_t pos_in = 0;
    while (out.pos < target) {
        if (in.pos == in.size) {
            if (pos_in >= stored_len) { err = EIO; break; }
            uint32_t rem = stored_len - pos_in;
            size_t chunk = (pos_in == 0 && rem > (uint32_t)ROMFS_CACHE_MAX_READ)
                ? (size_t)ROMFS_CACHE_MAX_READ
                : (rem < in_cap ? (size_t)rem : in_cap);
            int rd = (chunk <= (size_t)ROMFS_CACHE_MAX_READ)
                ? romfs_image_meta_read(m, in_buf, chunk, file_off + (uint64_t)pos_in)
                : romfs_image_pread(m, in_buf, chunk, file_off + (uint64_t)pos_in);
            if (!rd) { err = errno ? errno : EIO; break; }
            in.src = in_buf;
            in.size = chunk;
            in.pos = 0;
            pos_in += (uint32_t)chunk;
        }
        size_t prev_in = in.pos, prev_out = out.pos;
        size_t ret = ZSTD_decompressStream(ctx, &out, &in);
        if (ZSTD_isError(ret)) { err = EIO; break; }
        if (out.pos >= target) { ok = 1; break; }
        if (ret == 0 || (in.pos == prev_in && out.pos == prev_out)) { err = EIO; break; }
    }
done:
    if (own_ctx) ZSTD_freeDCtx(ctx);
    else dm_zstd_dctx_reset(ctx);
    if (in_owned) free(in_buf);
    if (ok) {
        memcpy(dst, out_buf + off, want);
        if (do_cache && out.pos > 0 && out.pos <= (size_t)ROMFS_ZPREFIX_MAX) {
            if (out_cap <= (uint32_t)ROMFS_ZPREFIX_MAX) {
                romfs_zcache_put_ex(m, file_off - 4, 0, &out_buf, (uint32_t)out.pos, out_cap, 1);
            } else {
                uint8_t *p = (uint8_t *)malloc(out.pos);
                if (p) {
                    memcpy(p, out_buf, out.pos);
                    romfs_zcache_put_ex(m, file_off - 4, 0, &p, (uint32_t)out.pos, (uint32_t)out.pos, 1);
                    free(p);
                }
            }
        }
    }
    if (out_buf) dm_zstd_give_blk(out_buf, out_cap);
    if (!ok) errno = err ? err : EIO;
    return ok;
}

// Lookup or populate the 8-slot IMG_ENT_ZSTD_BLK header + offset-table cache (used when !m->map).
// All file I/O runs outside zblk_mu; evicted ends[] pointers are freed only after unlock.
static int romfs_zblk_meta_load(romfs_img *m, const img_ent *x, uint32_t *out_bsz, uint32_t *out_nblk) {
    pthread_mutex_lock(&m->zblk_mu);
    for (int i = 0; i < ROMFS_ZBLK_META_SLOTS; i++) {
        romfs_zblk_meta *s = &m->zblk_cache[i];
        if (s->ends && s->ent_off == x->a) {
            s->lru = ++m->zblk_tick;
            *out_bsz = s->bsz;
            *out_nblk = s->nblk;
            pthread_mutex_unlock(&m->zblk_mu);
            return 1;
        }
    }
    pthread_mutex_unlock(&m->zblk_mu);

    uint32_t hdr[2] = {0, 0};
    if (x->a > m->data_end || m->data_end - x->a < 8) { errno = EINVAL; return -1; }
    if (!romfs_image_meta_read(m, hdr, 8, x->a)) return -1;
    uint32_t bsz = hdr[0], nblk = hdr[1];
    if (bsz < ROMFS_ZBLK_MIN || bsz > ROMFS_ZBLK_MAX || (bsz & (bsz - 1)) != 0 || !nblk) { errno = EINVAL; return -1; }
    uint64_t expect_nblk = (x->b - 1) / (uint64_t)bsz + 1;
    if ((uint64_t)nblk != expect_nblk) { errno = EINVAL; return -1; }
    uint64_t tbl_off = x->a + 8;
    uint64_t tbl_bytes = (uint64_t)nblk * 8;
    if (tbl_off > m->data_end || tbl_bytes > m->data_end - tbl_off) { errno = EINVAL; return -1; }

    *out_bsz = bsz;
    *out_nblk = nblk;
    if (nblk <= ROMFS_ZBLK_META_MAX_NBLK && tbl_bytes <= (uint64_t)SIZE_MAX) {
        uint64_t *ends = (uint64_t *)malloc((size_t)tbl_bytes);
        if (ends) {
            if (!romfs_image_meta_read(m, ends, (size_t)tbl_bytes, tbl_off)) {
                int e = errno;
                free(ends);
                errno = e;
                return -1;
            }
            uint64_t *evicted = NULL;
            pthread_mutex_lock(&m->zblk_mu);
            int dup = -1, victim = 0;
            for (int i = 0; i < ROMFS_ZBLK_META_SLOTS; i++) {
                romfs_zblk_meta *s = &m->zblk_cache[i];
                if (s->ends && s->ent_off == x->a) { dup = i; break; }
                if (!s->ends) { victim = i; break; }
                if (m->zblk_cache[victim].ends && s->lru < m->zblk_cache[victim].lru) victim = i;
            }
            if (dup >= 0) {
                m->zblk_cache[dup].lru = ++m->zblk_tick;
                evicted = ends;
            } else {
                romfs_zblk_meta *v = &m->zblk_cache[victim];
                evicted = v->ends;
                v->ent_off = x->a;
                v->bsz = bsz;
                v->nblk = nblk;
                v->lru = ++m->zblk_tick;
                v->ends = ends;
            }
            pthread_mutex_unlock(&m->zblk_mu);
            free(evicted);
        }
    }
    return 1;
}

static int romfs_zblk_meta_span(romfs_img *m, uint64_t ent_off, uint32_t bi, uint64_t *out_prev_end, uint64_t *out_raw_word) {
    if (__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) || !m->zblk_mu_init) return 0;
    pthread_mutex_lock(&m->zblk_mu);
    for (int i = 0; i < ROMFS_ZBLK_META_SLOTS; i++) {
        romfs_zblk_meta *s = &m->zblk_cache[i];
        if (s->ends && s->ent_off == ent_off && bi < s->nblk) {
            s->lru = ++m->zblk_tick;
            *out_prev_end = bi ? (s->ends[bi - 1] & ~IMG_ZBLK_RAW_BIT) : 0;
            *out_raw_word = s->ends[bi];
            pthread_mutex_unlock(&m->zblk_mu);
            return 1;
        }
    }
    pthread_mutex_unlock(&m->zblk_mu);
    return 0;
}

static int romfs_zblk_meta_prefetch(romfs_img *m, uint64_t ent_off, uint32_t nbi, uint32_t look,
                                    uint64_t *out_prev_end, uint64_t *out_raw_word, uint64_t *out_look_end) {
    if (__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) || !m->zblk_mu_init) return 0;
    pthread_mutex_lock(&m->zblk_mu);
    for (int i = 0; i < ROMFS_ZBLK_META_SLOTS; i++) {
        romfs_zblk_meta *s = &m->zblk_cache[i];
        if (s->ends && s->ent_off == ent_off && nbi < s->nblk) {
            s->lru = ++m->zblk_tick;
            *out_prev_end = nbi ? (s->ends[nbi - 1] & ~IMG_ZBLK_RAW_BIT) : 0;
            *out_raw_word = s->ends[nbi];
            if (out_look_end) {
                uint32_t l = (look > nbi && look < s->nblk) ? look : nbi;
                *out_look_end = s->ends[l] & ~IMG_ZBLK_RAW_BIT;
            }
            pthread_mutex_unlock(&m->zblk_mu);
            return 1;
        }
    }
    pthread_mutex_unlock(&m->zblk_mu);
    return 0;
}
#endif

// Read [off .. off+sz) of file entry x (raw or DMROMFS2 Zstd single-frame / dictionary / seekable-block).
// Returns bytes read (>= 0) or -1 on error (errno set). Safe to call from multiple threads concurrently.
__attribute__((unused)) static ssize_t romfs_image_read_ent(romfs_img *m, const img_ent *x, void *buf, size_t sz, uint64_t off) {
    if (!m || !x || !x->type || (sz && !buf)) { errno = EINVAL; return -1; }
    if (off >= x->b || !sz) return 0;
    size_t want = (uint64_t)sz < (x->b - off) ? sz : (size_t)(x->b - off);
    uint8_t comp = __atomic_load_n(&x->flags, __ATOMIC_RELAXED) & IMG_ENT_COMP_MASK;
    if (!comp) {
        const uint8_t *mp = romfs_image_mapped(m, x->a + off, want);
        if (mp) {
            memcpy(buf, mp, want);
            return (ssize_t)want;
        }
        if (want <= ROMFS_CACHE_MAX_READ) {
            ssize_t cr = romfs_image_pread_cached(m, buf, want, x->a + off);
            if (cr >= 0) return cr;
            if (cr == -1) return -1;
        }
        if (romfs_image_pread_stream(m, buf, want, x->a + off)) return (ssize_t)want;
        return romfs_image_pread(m, buf, want, x->a + off) ? (ssize_t)want : -1;
    }
#ifndef DM_ZSTD
    errno = ENOTSUP;
    return -1;
#else
    if (comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT) {
        if (off <= (uint64_t)ROMFS_ZBLK_MAX && want <= (size_t)ROMFS_ZBLK_MAX - (size_t)off &&
            romfs_zcache_get(m, x->a, 0, (size_t)off, want, buf))
            return (ssize_t)want;
        const ZSTD_DDict *dd = (comp == IMG_ENT_ZSTD_DICT) ? romfs_image_ddict(m) : NULL;
        if (comp == IMG_ENT_ZSTD_DICT && !dd) { errno = EIO; return -1; }
        if (off == 0 && want == x->b) {
            return romfs_zstd_decode_ent_full(m, x->a, buf, want, dd) ? (ssize_t)want : -1;
        }
        uint32_t slen = 0;
        if (x->a > m->data_end || m->data_end - x->a < 4) { errno = EINVAL; return -1; }
        if (!romfs_image_meta_read(m, &slen, 4, x->a)) return -1;
        if (x->b > (uint64_t)ROMFS_ZBLK_MAX &&
            off <= (uint64_t)ROMFS_ZPREFIX_MAX &&
            want <= (size_t)ROMFS_ZPREFIX_MAX - (size_t)off) {
            return romfs_zstd_decode_prefix(m, x->a + 4, slen, buf, off, want, dd) ? (ssize_t)want : -1;
        }
        // Partial read of a single-frame compressed file: serve through the 8-way lock-striped block cache.
        if (x->b > SIZE_MAX) { errno = ENOMEM; return -1; }
        int cacheable = x->b <= (uint64_t)ROMFS_ZBLK_MAX;
        uint32_t tmp_cap = 0;
        uint8_t *tmp = cacheable ? dm_zstd_take_blk((uint32_t)x->b, &tmp_cap) : (uint8_t *)malloc((size_t)x->b);
        if (!tmp) { errno = ENOMEM; return -1; }
        if (!romfs_zstd_decode_frame(m, x->a + 4, slen, tmp, (size_t)x->b, dd)) {
            int e = errno;
            if (cacheable) dm_zstd_give_blk(tmp, tmp_cap); else free(tmp);
            errno = e;
            return -1;
        }
        memcpy(buf, tmp + off, want);
        if (cacheable) {
            romfs_zcache_put(m, x->a, 0, &tmp, (uint32_t)x->b, tmp_cap);
            if (tmp) dm_zstd_give_blk(tmp, tmp_cap);
        } else {
            free(tmp);
        }
        return (ssize_t)want;
    }
    if (comp == IMG_ENT_ZSTD_BLK || comp == IMG_ENT_LZ4_BLK) {
        const uint8_t is_lz4 = (comp == IMG_ENT_LZ4_BLK);
        uint32_t bsz = 0, nblk = 0;
        const uint8_t *tbl_mp = NULL;
        const uint8_t *hdr_mp = romfs_image_mapped(m, x->a, 8);
        if (hdr_mp) {
            memcpy(&bsz, hdr_mp, 4);
            memcpy(&nblk, hdr_mp + 4, 4);
            if (bsz < ROMFS_ZBLK_MIN || bsz > ROMFS_ZBLK_MAX || (bsz & (bsz - 1)) != 0 || !nblk) { errno = EINVAL; return -1; }
            uint64_t expect_nblk = (x->b - 1) / (uint64_t)bsz + 1;
            if ((uint64_t)nblk != expect_nblk) { errno = EINVAL; return -1; }
            uint64_t tbl_bytes_chk = (uint64_t)nblk * 8;
            if (tbl_bytes_chk > (uint64_t)SIZE_MAX) { errno = EINVAL; return -1; }
            tbl_mp = romfs_image_mapped(m, x->a + 8, (size_t)tbl_bytes_chk);
            if (!tbl_mp) { errno = EINVAL; return -1; }
        } else if (!__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) && m->zblk_mu_init) {
            if (romfs_zblk_meta_load(m, x, &bsz, &nblk) < 0) return -1;
        } else {
            uint32_t hdr[2] = {0, 0};
            if (x->a > m->data_end || m->data_end - x->a < 8) { errno = EINVAL; return -1; }
            if (!romfs_image_meta_read(m, hdr, 8, x->a)) return -1;
            bsz = hdr[0]; nblk = hdr[1];
            if (bsz < ROMFS_ZBLK_MIN || bsz > ROMFS_ZBLK_MAX || (bsz & (bsz - 1)) != 0 || !nblk) { errno = EINVAL; return -1; }
            uint64_t expect_nblk = (x->b - 1) / (uint64_t)bsz + 1;
            if ((uint64_t)nblk != expect_nblk) { errno = EINVAL; return -1; }
            uint64_t tbl_off_chk = x->a + 8;
            uint64_t tbl_bytes_chk = (uint64_t)nblk * 8;
            if (tbl_off_chk > m->data_end || tbl_bytes_chk > m->data_end - tbl_off_chk) { errno = EINVAL; return -1; }
        }
        uint64_t tbl_off = x->a + 8;
        uint64_t tbl_bytes = (uint64_t)nblk * 8;
        uint64_t data_start = tbl_off + tbl_bytes;
        uint32_t first_blk = (uint32_t)(off / bsz);
        uint32_t last_blk = (uint32_t)((off + (uint64_t)want - 1u) / bsz);
        int allow_par = (last_blk > first_blk) &&
                        __atomic_load_n(&m->async_prefetch, __ATOMIC_ACQUIRE) &&
                        !__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED);
        size_t done = 0;
        uint32_t last_dec_bi = UINT32_MAX;
        if (allow_par) {
            while (done < want) {
                romfs_par_group_t grp;
                grp.m = m;
                grp.ent_off = x->a;
                grp.is_lz4 = is_lz4;
                grp.count = 0;
                while (done < want && grp.count < ROMFS_PAR_BATCH_MAX) {
                    uint64_t cur = off + (uint64_t)done;
                    uint32_t bi = (uint32_t)(cur / bsz);
                    size_t in_blk = (size_t)(cur % bsz);
                    uint64_t blk_logical_start = (uint64_t)bi * bsz;
                    uint32_t blk_len = (x->b - blk_logical_start) < bsz ? (uint32_t)(x->b - blk_logical_start) : bsz;
                    size_t copy = want - done;
                    if (copy > (size_t)blk_len - in_blk) copy = (size_t)blk_len - in_blk;
                    if (romfs_zcache_get(m, x->a, bi, in_blk, copy, (uint8_t *)buf + done)) {
                        done += copy;
                        continue;
                    }
                    uint64_t prev_end = 0, raw_word = 0;
                    if (tbl_mp) {
                        if (bi > 0) {
                            uint64_t prev_word = 0;
                            memcpy(&prev_word, tbl_mp + (size_t)(bi - 1) * 8, 8);
                            prev_end = prev_word & ~IMG_ZBLK_RAW_BIT;
                        }
                        memcpy(&raw_word, tbl_mp + (size_t)bi * 8, 8);
                    } else if (!romfs_zblk_meta_span(m, x->a, bi, &prev_end, &raw_word)) {
                        uint64_t ends[2] = {0, 0};
                        if (bi == 0) {
                            if (!romfs_image_meta_read(m, &raw_word, 8, tbl_off)) return -1;
                        } else {
                            if (!romfs_image_meta_read(m, ends, 16, tbl_off + (uint64_t)(bi - 1) * 8)) return -1;
                            prev_end = ends[0] & ~IMG_ZBLK_RAW_BIT;
                            raw_word = ends[1];
                        }
                    }
                    uint64_t cur_end = raw_word & ~IMG_ZBLK_RAW_BIT;
                    int is_raw = (raw_word & IMG_ZBLK_RAW_BIT) != 0;
                    if (cur_end < prev_end || data_start > m->data_end || cur_end > m->data_end - data_start) { errno = EINVAL; return -1; }
                    uint64_t b_stored = cur_end - prev_end;
                    if (is_raw) {
                        if (b_stored != (uint64_t)blk_len) { errno = EINVAL; return -1; }
                        uint64_t raw_off = data_start + prev_end + (uint64_t)in_blk;
                        const uint8_t *mp = romfs_image_mapped(m, raw_off, copy);
                        if (mp) {
                            memcpy((uint8_t *)buf + done, mp, copy);
                            done += copy;
                            continue;
                        }
                        if (copy <= ROMFS_CACHE_MAX_READ) {
                            ssize_t cr = romfs_image_pread_cached(m, (uint8_t *)buf + done, copy, raw_off);
                            if (cr == (ssize_t)copy) { done += copy; continue; }
                            if (cr == -1) return -1;
                        }
                        if (!romfs_image_pread(m, (uint8_t *)buf + done, copy, raw_off)) return -1;
                        done += copy;
                        continue;
                    }
                    if (b_stored == 0 || b_stored > UINT32_MAX) { errno = EINVAL; return -1; }
                    romfs_par_item_t *it = &grp.items[grp.count++];
                    it->bi = bi;
                    it->file_off = data_start + prev_end;
                    it->stored_len = (uint32_t)b_stored;
                    it->blk_len = blk_len;
                    it->in_blk = in_blk;
                    it->copy = copy;
                    it->user_dst = (uint8_t *)buf + done;
                    last_dec_bi = bi;
                    done += copy;
                }
                if (grp.count > 0 && !romfs_par_run_batch(&grp)) return -1;
            }
            if (last_dec_bi != UINT32_MAX) {
                uint32_t bi = last_dec_bi;
                uint64_t pe = atomic_exchange_explicit(&m->seq_ent, x->a, memory_order_relaxed);
                uint32_t pbi = atomic_exchange_explicit(&m->seq_bi, bi, memory_order_relaxed);
                uint32_t run = (pe == x->a && bi >= pbi + 1u)
                    ? (atomic_fetch_add_explicit(&m->seq_run, 1, memory_order_relaxed) + 1u)
                    : (atomic_store_explicit(&m->seq_run, 1, memory_order_relaxed), 1u);
                if (run >= 1u && bi + 1u < nblk) {
                    uint32_t nbi = bi + 1u;
                    uint32_t look = nbi + 3u < nblk ? nbi + 3u : nblk - 1u;
                    uint64_t nprev = 0, nword = 0, look_end = 0;
                    int have_next = 0;
                    if (tbl_mp) {
                        uint64_t pw = 0;
                        memcpy(&pw, tbl_mp + (size_t)bi * 8, 8);
                        nprev = pw & ~IMG_ZBLK_RAW_BIT;
                        memcpy(&nword, tbl_mp + (size_t)nbi * 8, 8);
                        look_end = nword & ~IMG_ZBLK_RAW_BIT;
                        have_next = 1;
                    } else if (romfs_zblk_meta_prefetch(m, x->a, nbi, look, &nprev, &nword, &look_end)) {
                        have_next = 1;
                    }
                    if (have_next) {
                        uint64_t nend = nword & ~IMG_ZBLK_RAW_BIT;
                        int nraw = (nword & IMG_ZBLK_RAW_BIT) != 0;
                        if (nend > nprev && data_start <= m->data_end && nend <= m->data_end - data_start) {
#if defined(__APPLE__) && defined(F_RDADVISE)
                            if (!m->map) {
                                uint64_t ra_end = nend;
                                if (look_end > ra_end && look_end <= m->data_end - data_start) ra_end = look_end;
                                uint64_t ra_len = ra_end - nprev;
                                romfs_image_radvise(m, data_start + nprev, ra_len);
                            }
#endif
#ifdef __APPLE__
                            if (!nraw && (nend - nprev) <= UINT32_MAX && m->pf_mu_init && !romfs_zcache_has(m, x->a, nbi)) {
                                int go = 0;
                                pthread_mutex_lock(&m->pf_mu);
                                if (!m->pf_closing && m->pf_inflight < 2) { m->pf_inflight++; go = 1; }
                                pthread_mutex_unlock(&m->pf_mu);
                                if (go) {
                                    uint64_t nlog = (uint64_t)nbi * bsz;
                                    uint32_t nblen = (x->b - nlog) < bsz ? (uint32_t)(x->b - nlog) : bsz;
                                    romfs_pf_job_t *job = (romfs_pf_job_t *)malloc(sizeof *job);
                                    if (job) {
                                        *job = (romfs_pf_job_t){ m, x->a, data_start + nprev, nbi, (uint32_t)(nend - nprev), nblen, is_lz4 };
                                        atomic_fetch_add_explicit(&m->pf_dispatched, 1, memory_order_relaxed);
                                        dispatch_async_f(romfs_prefetch_q(), job, romfs_prefetch_run);
                                    } else {
                                        pthread_mutex_lock(&m->pf_mu);
                                        m->pf_inflight--;
                                        if (m->pf_inflight == 0 && m->pf_closing) pthread_cond_broadcast(&m->pf_cv);
                                        pthread_mutex_unlock(&m->pf_mu);
                                    }
                                }
                            }
#endif
                        }
                    }
                }
            }
            return (ssize_t)done;
        }
        while (done < want) {
            uint64_t cur = off + (uint64_t)done;
            uint32_t bi = (uint32_t)(cur / bsz);
            size_t in_blk = (size_t)(cur % bsz);
            uint64_t blk_logical_start = (uint64_t)bi * bsz;
            uint32_t blk_len = (x->b - blk_logical_start) < bsz ? (uint32_t)(x->b - blk_logical_start) : bsz;
            size_t copy = want - done;
            if (copy > (size_t)blk_len - in_blk) copy = (size_t)blk_len - in_blk;
            if (romfs_zcache_get(m, x->a, bi, in_blk, copy, (uint8_t *)buf + done)) {
                done += copy;
                continue;
            }
            uint64_t prev_end = 0, raw_word = 0;
            if (tbl_mp) {
                if (bi > 0) {
                    uint64_t prev_word = 0;
                    memcpy(&prev_word, tbl_mp + (size_t)(bi - 1) * 8, 8);
                    prev_end = prev_word & ~IMG_ZBLK_RAW_BIT;
                }
                memcpy(&raw_word, tbl_mp + (size_t)bi * 8, 8);
            } else if (!romfs_zblk_meta_span(m, x->a, bi, &prev_end, &raw_word)) {
                uint64_t ends[2] = {0, 0};
                if (bi == 0) {
                    if (!romfs_image_meta_read(m, &raw_word, 8, tbl_off)) return -1;
                } else {
                    if (!romfs_image_meta_read(m, ends, 16, tbl_off + (uint64_t)(bi - 1) * 8)) return -1;
                    prev_end = ends[0] & ~IMG_ZBLK_RAW_BIT;
                    raw_word = ends[1];
                }
            }
            uint64_t cur_end = raw_word & ~IMG_ZBLK_RAW_BIT;
            int is_raw = (raw_word & IMG_ZBLK_RAW_BIT) != 0;
            if (cur_end < prev_end || data_start > m->data_end || cur_end > m->data_end - data_start) { errno = EINVAL; return -1; }
            uint64_t b_stored = cur_end - prev_end;
            if (is_raw) {
                if (b_stored != (uint64_t)blk_len) { errno = EINVAL; return -1; }
                uint64_t raw_off = data_start + prev_end + (uint64_t)in_blk;
                const uint8_t *mp = romfs_image_mapped(m, raw_off, copy);
                if (mp) {
                    memcpy((uint8_t *)buf + done, mp, copy);
                    done += copy;
                    continue;
                }
                if (copy <= ROMFS_CACHE_MAX_READ) {
                    ssize_t cr = romfs_image_pread_cached(m, (uint8_t *)buf + done, copy, raw_off);
                    if (cr == (ssize_t)copy) { done += copy; continue; }
                    if (cr == -1) return -1;
                }
                if (!romfs_image_pread(m, (uint8_t *)buf + done, copy, raw_off)) return -1;
                done += copy;
                continue;
            }
            if (b_stored == 0 || b_stored > UINT32_MAX) { errno = EINVAL; return -1; }
            if (!romfs_decode_blk_slice(m, x->a, bi, data_start + prev_end, (uint32_t)b_stored,
                                        blk_len, is_lz4, in_blk, copy, (uint8_t *)buf + done, 0)) {
                return -1;
            }
            // P1-5: Sequential block run detection -> F_RDADVISE read-ahead + bounded async prefetch decode of bi+1.
            if (__atomic_load_n(&m->async_prefetch, __ATOMIC_ACQUIRE) && !__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) {
                uint64_t pe = atomic_exchange_explicit(&m->seq_ent, x->a, memory_order_relaxed);
                uint32_t pbi = atomic_exchange_explicit(&m->seq_bi, bi, memory_order_relaxed);
                uint32_t run = (pe == x->a && bi == pbi + 1u)
                    ? (atomic_fetch_add_explicit(&m->seq_run, 1, memory_order_relaxed) + 1u)
                    : (atomic_store_explicit(&m->seq_run, 0, memory_order_relaxed), 0u);
                if (run >= 1u && bi + 1u < nblk) {
                    uint32_t nbi = bi + 1u;
                    uint32_t look = nbi + 3u < nblk ? nbi + 3u : nblk - 1u;
                    uint64_t nprev = 0, nword = 0, look_end = 0;
                    int have_next = 0;
                    if (tbl_mp) {
                        uint64_t pw = 0;
                        memcpy(&pw, tbl_mp + (size_t)bi * 8, 8);
                        nprev = pw & ~IMG_ZBLK_RAW_BIT;
                        memcpy(&nword, tbl_mp + (size_t)nbi * 8, 8);
                        look_end = nword & ~IMG_ZBLK_RAW_BIT;
                        have_next = 1;
                    } else if (romfs_zblk_meta_prefetch(m, x->a, nbi, look, &nprev, &nword, &look_end)) {
                        have_next = 1;
                    }
                    if (have_next) {
                        uint64_t nend = nword & ~IMG_ZBLK_RAW_BIT;
                        int nraw = (nword & IMG_ZBLK_RAW_BIT) != 0;
                        if (nend > nprev && data_start <= m->data_end && nend <= m->data_end - data_start) {
#if defined(__APPLE__) && defined(F_RDADVISE)
                            if (!m->map) {
                                uint64_t ra_end = nend;
                                if (look_end > ra_end && look_end <= m->data_end - data_start) ra_end = look_end;
                                uint64_t ra_len = ra_end - nprev;
                                romfs_image_radvise(m, data_start + nprev, ra_len);
                            }
#endif
#ifdef __APPLE__
                            if (!nraw && (nend - nprev) <= UINT32_MAX && m->pf_mu_init && !romfs_zcache_has(m, x->a, nbi)) {
                                int go = 0;
                                pthread_mutex_lock(&m->pf_mu);
                                if (!m->pf_closing && m->pf_inflight < 2) { m->pf_inflight++; go = 1; }
                                pthread_mutex_unlock(&m->pf_mu);
                                if (go) {
                                    uint64_t nlog = (uint64_t)nbi * bsz;
                                    uint32_t nblen = (x->b - nlog) < bsz ? (uint32_t)(x->b - nlog) : bsz;
                                    romfs_pf_job_t *job = (romfs_pf_job_t *)malloc(sizeof *job);
                                    if (job) {
                                        *job = (romfs_pf_job_t){ m, x->a, data_start + nprev, nbi, (uint32_t)(nend - nprev), nblen, is_lz4 };
                                        atomic_fetch_add_explicit(&m->pf_dispatched, 1, memory_order_relaxed);
                                        dispatch_async_f(romfs_prefetch_q(), job, romfs_prefetch_run);
                                    } else {
                                        pthread_mutex_lock(&m->pf_mu);
                                        m->pf_inflight--;
                                        if (m->pf_inflight == 0 && m->pf_closing) pthread_cond_broadcast(&m->pf_cv);
                                        pthread_mutex_unlock(&m->pf_mu);
                                    }
                                }
                            }
#endif
                        }
                    }
                }
            }
            done += copy;
        }
        return (ssize_t)done;
    }
    errno = EINVAL;
    return -1;
#endif
}

static inline uint64_t romfs_default_data_mmap_max(void) {
#if defined(__APPLE__) && TARGET_OS_IPHONE
    return ROMFS_DATA_MMAP_MAX_IOS;
#else
    return UINT64_MAX;
#endif
}

// NULL for an incomplete or invalid image (errno EINVAL), an I/O error, or allocation failure. The caller owns the descriptor and index on success.
// Whole-file data mmap is capped at max_data_mmap (256 MiB on iOS to preserve the 64 GiB extended-VA ceiling for guest AS + Metal + PSO archives);
// larger images keep the read-only index+names table zero-copy via a page-aligned tail mmap (idx_map) and read data via pread + block/Zstd caches.
static romfs_img *romfs_image_open_capped(const char *path, uint64_t max_data_mmap) {
    struct stat st; uint8_t h[48]; romfs_img *m = NULL; uint64_t ioff, isz, n, dict_off = 0, dict_size = 0;
    int fd = -1; int part_fds[ROMFS_MAX_PARTS]; uint32_t part_count = 0; uint64_t total_size = 0;
    for (int i = 0; i < ROMFS_MAX_PARTS; i++) part_fds[i] = -1;
    if (stat(path, &st) != 0) return NULL;
    if (S_ISDIR(st.st_mode)) {
        if (!romfs_parts_parse_total_size(path, &total_size)) goto bad;
        uint64_t pc = (total_size + ROMFS_PART_BYTES - 1) / ROMFS_PART_BYTES;
        if (!pc || pc > ROMFS_MAX_PARTS) { errno = EINVAL; goto bad; }
        part_count = (uint32_t)pc;
        for (uint32_t i = 0; i < part_count; i++) {
            char pbuf[1280];
            int pn = snprintf(pbuf, sizeof pbuf, "%s/%04u.part", path, i);
            if (pn < 0 || (size_t)pn >= sizeof pbuf) { errno = ENAMETOOLONG; goto bad; }
            int pfd = open(pbuf, O_RDONLY);
            struct stat pst;
            uint64_t expect = (i + 1u < part_count) ? ROMFS_PART_BYTES : (total_size - (uint64_t)i * ROMFS_PART_BYTES);
            if (pfd < 0 || fstat(pfd, &pst) != 0 || !S_ISREG(pst.st_mode) || (uint64_t)pst.st_size != expect) {
                if (pfd >= 0) close(pfd);
                errno = EINVAL; goto bad;
            }
            part_fds[i] = pfd;
        }
        fd = part_fds[0];
    } else {
        fd = open(path, O_RDONLY);
        if (fd < 0) return NULL;
        if (fstat(fd, &st) || st.st_size < 32) goto bad;
        total_size = (uint64_t)st.st_size;
    }
    romfs_img tmp_m;
    memset(&tmp_m, 0, sizeof tmp_m);
    tmp_m.fd = fd; tmp_m.part_count = part_count; tmp_m.total_size = total_size;
    for (int i = 0; i < ROMFS_MAX_PARTS; i++) tmp_m.part_fds[i] = part_fds[i];
    if (!romfs_image_pread(&tmp_m, h, 32, 0)) goto bad;
    errno = EINVAL;
    uint8_t ver = 0; size_t hdr_sz = 32;
    if (!memcmp(h, "DMROMFS1", 8)) ver = 1;
    else if (!memcmp(h, "DMROMFS2", 8)) {
        ver = 2; hdr_sz = 48;
        if (total_size < 48 || !romfs_image_pread(&tmp_m, h + 32, 16, 32)) goto bad;
        memcpy(&dict_off, h + 32, 8); memcpy(&dict_size, h + 40, 8);
    } else goto bad;
    memcpy(&ioff, h + 8, 8); memcpy(&isz, h + 16, 8); memcpy(&n, h + 24, 8);
    if (!n || n > UINT32_MAX || ioff < hdr_sz || ioff > total_size || isz != total_size - ioff || isz > SIZE_MAX || n > isz / sizeof(img_ent)) goto bad;
    if (dict_size) {
        if (dict_size > ROMFS_ZDICT_MAX || dict_off < hdr_sz || dict_off > ioff || dict_size > ioff - dict_off) goto bad;
    } else if (dict_off) goto bad;
#ifndef _WIN32
    {
        void *mp_img = NULL;
        if (posix_memalign(&mp_img, 128, sizeof *m) != 0 || !mp_img) { errno = ENOMEM; goto bad; }
        m = (romfs_img *)mp_img;
        memset(m, 0, sizeof *m);
    }
#else
    if (!(m = calloc(1, sizeof *m))) goto bad;
#endif
    m->fd = fd;
    m->part_count = part_count;
    m->total_size = total_size;
    for (int i = 0; i < ROMFS_MAX_PARTS; i++) m->part_fds[i] = part_fds[i];
    m->path_copy = strdup(path);
    atomic_init(&m->stream_fd, part_count > 0 ? -2 : -1);
    if (pthread_mutex_init(&m->pf_mu, NULL) != 0) goto bad;
    if (pthread_cond_init(&m->pf_cv, NULL) != 0) { pthread_mutex_destroy(&m->pf_mu); goto bad; }
    m->pf_mu_init = 1;
#ifdef __APPLE__
    atomic_init(&m->msl_slab_fd, -1);
#endif
    m->version = ver;
    m->data_end = ioff;
    m->dict_off = dict_off;
    m->dict_size = dict_size;
    for (int w = 0; w < ROMFS_CACHE_WAYS; w++) { m->cache_blk_off[w] = UINT64_MAX; m->cache_way_pending[w] = UINT64_MAX; }
    if (pthread_mutex_init(&m->cache_mu, NULL) != 0) goto bad;
    if (pthread_cond_init(&m->cache_cv, NULL) != 0) { pthread_mutex_destroy(&m->cache_mu); goto bad; }
    m->cache_mu_init = 1;
#ifdef __APPLE__
    if (pthread_mutex_init(&m->msl_slab_mu, NULL) != 0) goto bad;
    m->msl_slab_mu_init = 1;
#endif
#ifdef DM_ZSTD
    if (pthread_mutex_init(&m->inflight_mu, NULL) != 0) goto bad;
    if (pthread_cond_init(&m->inflight_cv, NULL) != 0) { pthread_mutex_destroy(&m->inflight_mu); goto bad; }
    m->inflight_init = 1;
    if (pthread_mutex_init(&m->ddict_mu, NULL) != 0) goto bad;
    m->ddict_mu_init = 1;
    if (pthread_mutex_init(&m->zblk_mu, NULL) != 0) goto bad;
    m->zblk_mu_init = 1;
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
        if (pthread_mutex_init(&m->zcache[b].mu, NULL) != 0) goto bad;
        m->zcache[b].mu_init = 1;
    }
#endif
#ifndef _WIN32
    if (!m->part_count && total_size > 0 && total_size <= (uint64_t)SIZE_MAX && total_size <= max_data_mmap) {
        void *mp = mmap(NULL, (size_t)total_size, PROT_READ, MAP_SHARED, fd, 0);
        if (mp != MAP_FAILED) {
            m->map = (const uint8_t *)mp;
            m->map_len = (size_t)total_size;
        }
    }
#endif
    if (m->map && isz >= (uint64_t)ROMFS_IDX_MMAP_MIN && ioff <= (uint64_t)m->map_len && isz <= (uint64_t)m->map_len - ioff && (((uintptr_t)(m->map + ioff)) & 7u) == 0) {
        m->e = (img_ent *)(uintptr_t)(m->map + ioff);
        m->e_mapped = 1;
    } else {
#ifndef _WIN32
        if (!m->part_count && !m->map && isz >= (uint64_t)ROMFS_IDX_MMAP_MIN && (ioff & 7u) == 0) {
            long pg_s = sysconf(_SC_PAGESIZE);
            uint64_t pg = pg_s > 0 ? (uint64_t)pg_s : 16384u;
            uint64_t map_off = ioff & ~(pg - 1u);
            uint64_t map_sz = total_size - map_off;
            if (map_sz > 0 && map_sz <= (uint64_t)SIZE_MAX) {
                void *imp = mmap(NULL, (size_t)map_sz, PROT_READ, MAP_SHARED, fd, (off_t)map_off);
                if (imp != MAP_FAILED) {
                    m->idx_map = (const uint8_t *)imp;
                    m->idx_map_len = (size_t)map_sz;
                    m->e = (img_ent *)(uintptr_t)(m->idx_map + (ioff - map_off));
                    m->e_mapped = 1;
                }
            }
        }
#endif
        if (!m->e) {
            if (!(m->e = (img_ent *)malloc((size_t)isz)) || !romfs_image_pread(m, m->e, (size_t)isz, ioff)) goto bad;
            m->e_mapped = 0;
        }
    }
    m->n = n; m->names = (const char *)m->e + n * sizeof(img_ent);
    uint64_t pool = isz - n * sizeof(img_ent), next_child = 1;
    uint64_t run_dir = 0, run_start = 1, run_end = 1;
    uint64_t fp = UINT64_C(0xcbf29ce484222325);
    const uint64_t prime = UINT64_C(0x100000001b3);
    for (size_t i = 0; i < hdr_sz; i++) { fp ^= (uint64_t)h[i]; fp *= prime; }
    {
        uint64_t fsz = total_size;
        fp ^= fsz; fp *= prime;
    }
    errno = EINVAL;
    if (m->e[0].type || m->e[0].nlen) goto bad;
    for (uint64_t k = 0; k < n; k++) {
        const img_ent *x = &m->e[k];
        if ((uint64_t)x->name + x->nlen > pool || x->type > 1) goto bad;
        if (!x->type) {
            if (x->flags) goto bad;
        } else {
            uint8_t comp = x->flags & IMG_ENT_COMP_MASK;
            if (ver == 1) {
                if (x->flags & ~(IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD)) goto bad;
            } else {
                if (x->flags & ~(IMG_ENT_DAMAGED | IMG_ENT_COMP_MASK | IMG_ENT_PLAIN_HEAD)) goto bad;
                if (!romfs_comp_valid(comp)) goto bad;
#ifndef DM_ZSTD
                if (comp) { errno = ENOTSUP; goto bad; }
#endif
                if (comp == IMG_ENT_ZSTD_DICT && !dict_size) goto bad;
            }
            if (x->flags & IMG_ENT_DAMAGED) m->damaged++;
        }
        const char *name = m->names + x->name;
        if (k && (!x->nlen || x->nlen > 0x300 || memchr(name, 0, x->nlen) || memchr(name, '/', x->nlen) || (x->nlen == 1 && name[0] == '.') || (x->nlen == 2 && !memcmp(name, "..", 2)))) goto bad;
        if (x->type) {
            uint8_t comp = x->flags & IMG_ENT_COMP_MASK;
            if (!comp) {
                if (x->a < hdr_sz || x->a > ioff || x->b > ioff - x->a) goto bad;
            } else if (comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT) {
                if (!x->b || x->a < hdr_sz || x->a > ioff || ioff - x->a < 4) goto bad;
            } else {   // IMG_ENT_ZSTD_BLK
                if (!x->b || x->a < hdr_sz || x->a > ioff || ioff - x->a < 8) goto bad;
            }
        } else {
            // Breadth-first child runs partition entries 1..n-1; reject cycles, aliases and unreachable entries.
            if (x->a != next_child || x->a <= k || x->a > n || x->b > n - x->a) goto bad;
            next_child += x->b;
        }
        if (k) {
            if (k >= run_end) {
                while (m->e[run_dir].type || !m->e[run_dir].b) run_dir++;
                run_start = m->e[run_dir].a;
                run_end = run_start + m->e[run_dir].b;
                run_dir++;
            }
            if (k > run_start) {
                const img_ent *a = &m->e[k - 1];
                size_t len = a->nlen < x->nlen ? a->nlen : x->nlen;
                int c = memcmp(m->names + a->name, name, len);
                if (c > 0 || (!c && a->nlen >= x->nlen)) goto bad;
            }
        }
        const uint8_t *xb = (const uint8_t *)x;
        for (size_t i = 0; i < sizeof(img_ent); i += 8u) {
            uint64_t w = 0;
            memcpy(&w, xb + i, 8);
            fp ^= w;
            fp *= prime;
        }
    }
    if (next_child != n) goto bad;
    // Deterministic 64-bit content fingerprint (FNV-1a / splitmix64 over header, st_size, and index table)
    {
        const uint8_t *nb = (const uint8_t *)m->names;
        size_t i = 0, nlen = (size_t)pool;
        for (; i + 8u <= nlen; i += 8u) {
            uint64_t w = 0;
            memcpy(&w, nb + i, 8);
            fp ^= w;
            fp *= prime;
        }
        for (; i < nlen; i++) { fp ^= (uint64_t)nb[i]; fp *= prime; }
        fp ^= fp >> 30;
        fp *= UINT64_C(0xbf58476d1ce4e5b9);
        fp ^= fp >> 27;
        fp *= UINT64_C(0x94d049bb133111eb);
        fp ^= fp >> 31;
        m->fingerprint = fp ? fp : UINT64_C(1);
    }
    m->head_memo = (_Atomic uint8_t *)calloc((size_t)n, sizeof(_Atomic uint8_t));
    if (m->e_mapped && !m->head_memo) { errno = ENOMEM; goto bad; }
    return m;
bad: {
    int e = errno ? errno : EINVAL;
    if (m) romfs_image_close(m);
    else if (part_count > 0) { for (uint32_t i = 0; i < part_count && i < ROMFS_MAX_PARTS; i++) if (part_fds[i] >= 0) close(part_fds[i]); }
    else if (fd >= 0) close(fd);
    errno = e; return NULL;
    }
}

static romfs_img *romfs_image_open(const char *path) {
    return romfs_image_open_capped(path, romfs_default_data_mmap_max());
}
