// DMROMFS1 / DMROMFS2 / DMROMFSN index loader, shared by the host mount, shader library images, and iOS startup.
// Startup must validate the same index before replacing a working folder.
// DMROMFS1 (32 B header): raw entries only.
// DMROMFS2 (48 B header): adds optional trained Zstd dictionary (dict_off, dict_size) and per-entry Zstd flags:
//   IMG_ENT_ZSTD      (0x10): single Zstd frame at x->a: [u32 stored_len][frame bytes]; x->b = logical size.
//   IMG_ENT_ZSTD_DICT (0x20): same as IMG_ENT_ZSTD, decoded with the image's pre-digested ZSTD_DDict.
//   IMG_ENT_ZSTD_BLK  (0x40): seekable multi-block Zstd at x->a:
//                             [u32 block_size][u32 num_blocks][u64 block_end[num_blocks]][payloads...]
//                             block_end bit 63 = 1 for RAW (uncompressed) block; bits 0..62 = end offset relative to payload start.
//   IMG_ENT_LZ4_BLK   (0x50): seekable multi-block raw LZ4 (same block table layout as IMG_ENT_ZSTD_BLK, decoded via Apple libcompression COMPRESSION_LZ4_RAW).
// DMROMFSN (512 B header, version 4): direct-archive RomFS index over an external NXFormat (.nx) archive (or direct .nx open).
#pragma once
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif
#ifndef _WIN32
#include <sys/mman.h>
#if !defined(MAP_ANON) && defined(MAP_ANONYMOUS)
#define MAP_ANON MAP_ANONYMOUS
#endif
#endif
#ifdef __APPLE__
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonDigest.h>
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
    ROMFS_PAR_GROUPS_MAX = 16,
    ROMFS_NX_BLK_MAX = 1048576,
    ROMFS_NX_STORED_MAX = 1048576 + 65536,
    ROMFS_NX_CHECK_SIZE = 16384,
    ROMFS_NX_PAGE = 4096,
    ROMFS_NX_DATA_START = 8192,
    ROMFS_NX_FLAG_VERIFY_CRC = 1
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

typedef struct {
    uint64_t data_off;
    uint32_t stored_size;
    uint32_t logical_size;
    uint8_t codec;
    uint8_t flags;
    uint16_t r0;
    uint32_t first_check;
} __attribute__((packed)) dm_nx_blk;
_Static_assert(sizeof(dm_nx_blk) == 24, "DMROMFSN block descriptor layout");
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

typedef struct {
    uint8_t active;
    uint8_t key[16];
    uint8_t iv_prefix[8];
} romfs_nx18_seal_t;

typedef struct romfs_img {
    int fd;
    int part_fds[ROMFS_MAX_PARTS];            // multi-part directory fds (0..part_count-1; -1 when unused)
    uint32_t part_count;                      // 0 = single-file image (m->fd); >0 = 1 GiB split directory
    uint64_t total_size;                      // logical image size in bytes
    uint8_t version;                          // 1 = DMROMFS1, 2 = DMROMFS2, 4 = DMROMFSN (NXFormat)
    uint8_t e_mapped;                         // 1 = m->e & m->names point zero-copy into PROT_READ m->map
    uint64_t n, damaged;
    img_ent *e;
    const char *names;
    uint64_t data_end;                        // end of immutable file data region (= ioff for v1/v2, nx_data_end for v4)
    uint64_t dict_off, dict_size;             // DMROMFS2 optional Zstd dictionary range (0, 0 when absent)
    dm_nx_blk *nx_blocks;                     // DMROMFSN (v4): physical block table
    uint32_t nx_nblocks;                      // DMROMFSN (v4): physical block count
    uint32_t *nx_refs;                        // DMROMFSN (v4): file chunk -> block ID table
    uint32_t nx_nrefs;                        // DMROMFSN (v4): block reference count
    uint32_t *nx_checks;                      // DMROMFSN (v4): 16 KiB Castagnoli CRC-32C slices (optional)
    uint32_t nx_nchecks;                      // DMROMFSN (v4): CRC-32C slice count
    uint32_t nx_flags;                        // DMROMFSN (v4): header nx_flags
    uint8_t nx_verify_crc;                    // DMROMFSN (v4): 1 when CRC-32C verification is active on read/decode
    uint8_t nx_has_zstd;                      // DMROMFSN (v4): 1 when any block uses codec == 1 (Zstd)
    romfs_nx18_seal_t nx_seal;                // N18C NX18-Exclusive Virtual Cart AES-128-CTR seal state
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
    int prefetch_depth;                       // 1..4 sequential chunks to prefetch ahead (DM_ROMFS_PREFETCH_DEPTH on DMROMFSN v4; default 1)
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
        free(m->nx_blocks);
        free(m->nx_refs);
        free(m->nx_checks);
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
    int use_scratch = stored_len > sizeof sbuf;
    uint8_t *cbuf = use_scratch ? dm_zstd_scratch(stored_len, &owned) : sbuf;
    if (!cbuf) { errno = ENOMEM; return 0; }
    int ok = romfs_image_meta_read(m, cbuf, stored_len, file_off);
    if (ok) {
        size_t got = is_lz4 ? romfs_lz4_decode_raw(dst, dst_len, cbuf, stored_len)
                            : dm_zstd_decompress(dst, dst_len, cbuf, stored_len, ddict);
        if (got != dst_len) { errno = EIO; ok = 0; }
    }
    if (owned) free(cbuf);
    else if (use_scratch) dm_zstd_scratch_release();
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
    uint32_t nx_bid;
    dm_nx_blk nx_blk;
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
    uint8_t is_nx;
    uint32_t count;
    _Atomic uint32_t next_idx;
    uint32_t active_workers;
    int queued;
    romfs_par_item_t items[ROMFS_PAR_BATCH_MAX];
} romfs_par_group_t;

static int romfs_nx_decode_zstd_blk(romfs_img *m, uint32_t bid, const dm_nx_blk *blk,
                                    size_t in_blk, size_t copy, uint8_t *dst);

static int romfs_par_exec_item(romfs_par_group_t *grp, romfs_par_item_t *it, int is_worker) {
    if (grp->is_nx) {
        int ok = romfs_nx_decode_zstd_blk(grp->m, it->nx_bid, &it->nx_blk,
                                          it->in_blk, it->copy, it->user_dst);
        if (ok && is_worker) atomic_fetch_add_explicit(&grp->m->par_decoded, 1, memory_order_relaxed);
        return ok;
    }
    return romfs_decode_blk_slice(grp->m, grp->ent_off, it->bi, it->file_off,
                                  it->stored_len, it->blk_len, grp->is_lz4,
                                  it->in_blk, it->copy, it->user_dst, is_worker);
}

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
            int ok = romfs_par_exec_item(grp, it, 1);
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
        return romfs_par_exec_item(grp, &grp->items[0], 0);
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
        int ok = romfs_par_exec_item(grp, it, 0);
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
        else dm_zstd_dctx_reset(ctx);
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
    else if (in_buf) dm_zstd_scratch_release();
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

// ---- NXFormat (.nx / DMROMFSN v4) helpers: Castagnoli CRC-32C, SHA-256, validation, and block reader ----

static inline uint32_t romfs_crc32c_update(uint32_t crc, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint32_t c = crc ^ 0xFFFFFFFFu;
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
    while (len >= 8u) {
        uint64_t v;
        memcpy(&v, p, 8);
        c = __crc32cd(c, v);
        p += 8;
        len -= 8;
    }
    if (len >= 4u) {
        uint32_t v;
        memcpy(&v, p, 4);
        c = __crc32cw(c, v);
        p += 4;
        len -= 4;
    }
    if (len >= 2u) {
        uint16_t v;
        memcpy(&v, p, 2);
        c = __crc32ch(c, v);
        p += 2;
        len -= 2;
    }
    if (len) {
        c = __crc32cb(c, *p);
    }
#else
    static const uint32_t tbl[16] = {
        0x00000000u, 0x105ec76fu, 0x20bd8edeu, 0x30e349b1u,
        0x417b1dbcu, 0x5125dad3u, 0x61c69362u, 0x7198540du,
        0x82f63b78u, 0x92a8fc17u, 0xa24bb5a6u, 0xb21572c9u,
        0xc38d26c4u, 0xd3d3e1abu, 0xe330a81au, 0xf36e6f75u
    };
    while (len--) {
        c ^= (uint32_t)(*p++);
        c = (c >> 4) ^ tbl[c & 0xFu];
        c = (c >> 4) ^ tbl[c & 0xFu];
    }
#endif
    return c ^ 0xFFFFFFFFu;
}

static inline uint32_t romfs_crc32c(const void *data, size_t len) {
    return romfs_crc32c_update(0u, data, len);
}

static inline uint16_t romfs_le16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static inline uint32_t romfs_le32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static inline uint64_t romfs_le64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }

static inline int romfs_is_zero(const uint8_t *p, size_t len) {
    for (size_t i = 0; i < len; i++) if (p[i] != 0) return 0;
    return 1;
}

static inline int romfs_utf8_valid(const uint8_t *s, size_t len, int allow_nul) {
    size_t i = 0;
    while (i < len) {
        uint8_t b = s[i];
        if (b < 0x80u) {
            if (!allow_nul && b == 0) return 0;
            i++;
        } else if (b >= 0xC2u && b <= 0xDFu) {
            if (i + 1u >= len || (s[i + 1u] & 0xC0u) != 0x80u) return 0;
            i += 2u;
        } else if (b == 0xE0u) {
            if (i + 2u >= len || s[i + 1u] < 0xA0u || s[i + 1u] > 0xBFu || (s[i + 2u] & 0xC0u) != 0x80u) return 0;
            i += 3u;
        } else if ((b >= 0xE1u && b <= 0xECu) || (b >= 0xEEu && b <= 0xEFu)) {
            if (i + 2u >= len || (s[i + 1u] & 0xC0u) != 0x80u || (s[i + 2u] & 0xC0u) != 0x80u) return 0;
            i += 3u;
        } else if (b == 0xEDu) {
            if (i + 2u >= len || s[i + 1u] < 0x80u || s[i + 1u] > 0x9Fu || (s[i + 2u] & 0xC0u) != 0x80u) return 0;
            i += 3u;
        } else if (b == 0xF0u) {
            if (i + 3u >= len || s[i + 1u] < 0x90u || s[i + 1u] > 0xBFu || (s[i + 2u] & 0xC0u) != 0x80u || (s[i + 3u] & 0xC0u) != 0x80u) return 0;
            i += 4u;
        } else if (b >= 0xF1u && b <= 0xF3u) {
            if (i + 3u >= len || (s[i + 1u] & 0xC0u) != 0x80u || (s[i + 2u] & 0xC0u) != 0x80u || (s[i + 3u] & 0xC0u) != 0x80u) return 0;
            i += 4u;
        } else if (b == 0xF4u) {
            if (i + 3u >= len || s[i + 1u] < 0x80u || s[i + 1u] > 0x8Fu || (s[i + 2u] & 0xC0u) != 0x80u || (s[i + 3u] & 0xC0u) != 0x80u) return 0;
            i += 4u;
        } else {
            return 0;
        }
    }
    return 1;
}

static inline int romfs_nx_pread_exact(int fd, void *buf, size_t size, uint64_t off) {
    size_t got = 0;
    while (got < size) {
        if (off > (uint64_t)INT64_MAX - (uint64_t)got) { errno = EIO; return 0; }
        ssize_t n = pread(fd, (char *)buf + got, size - got, (off_t)(off + (uint64_t)got));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return 0;
        if (n == 0) { errno = EIO; return 0; }   // truncated archive -> EIO (never SIGBUS)
        got += (size_t)n;
    }
    return 1;
}

#ifdef __APPLE__
typedef CC_SHA256_CTX romfs_sha256_ctx;
static inline void romfs_sha256_init(romfs_sha256_ctx *ctx) { CC_SHA256_Init(ctx); }
static inline void romfs_sha256_update(romfs_sha256_ctx *ctx, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    while (len > 0) {
        CC_LONG chunk = len > 0x40000000u ? 0x40000000u : (CC_LONG)len;
        CC_SHA256_Update(ctx, p, chunk);
        p += chunk;
        len -= chunk;
    }
}
static inline void romfs_sha256_final(uint8_t out[32], romfs_sha256_ctx *ctx) { CC_SHA256_Final(out, ctx); }
#else
typedef struct {
    uint32_t st[8];
    uint64_t bits;
    uint8_t buf[64];
    size_t idx;
} romfs_sha256_ctx;
static inline uint32_t romfs_rotr32_(uint32_t x, unsigned n) { return (x >> n) | (x << (32u - n)); }
static void romfs_sha256_block_(romfs_sha256_ctx *c, const uint8_t blk[64]) {
    static const uint32_t K[64] = {
        0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
        0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
        0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
        0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
        0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
        0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
        0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
        0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
    };
    uint32_t w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)blk[i * 4] << 24) | ((uint32_t)blk[i * 4 + 1] << 16) |
               ((uint32_t)blk[i * 4 + 2] << 8) | (uint32_t)blk[i * 4 + 3];
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = romfs_rotr32_(w[i - 15], 7) ^ romfs_rotr32_(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = romfs_rotr32_(w[i - 2], 17) ^ romfs_rotr32_(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a=c->st[0], b=c->st[1], cc=c->st[2], d=c->st[3], e=c->st[4], f=c->st[5], g=c->st[6], h=c->st[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = romfs_rotr32_(e, 6) ^ romfs_rotr32_(e, 11) ^ romfs_rotr32_(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + K[i] + w[i];
        uint32_t S0 = romfs_rotr32_(a, 2) ^ romfs_rotr32_(a, 13) ^ romfs_rotr32_(a, 22);
        uint32_t maj = (a & b) ^ (a & cc) ^ (b & cc);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1; d = cc; cc = b; b = a; a = t1 + t2;
    }
    c->st[0]+=a; c->st[1]+=b; c->st[2]+=cc; c->st[3]+=d; c->st[4]+=e; c->st[5]+=f; c->st[6]+=g; c->st[7]+=h;
}
static inline void romfs_sha256_init(romfs_sha256_ctx *c) {
    c->st[0]=0x6a09e667u; c->st[1]=0xbb67ae85u; c->st[2]=0x3c6ef372u; c->st[3]=0xa54ff53au;
    c->st[4]=0x510e527fu; c->st[5]=0x9b05688cu; c->st[6]=0x1f83d9abu; c->st[7]=0x5be0cd19u;
    c->bits = 0; c->idx = 0;
}
static inline void romfs_sha256_update(romfs_sha256_ctx *c, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    c->bits += (uint64_t)len * 8u;
    while (len > 0) {
        size_t take = 64u - c->idx;
        if (take > len) take = len;
        memcpy(c->buf + c->idx, p, take);
        c->idx += take; p += take; len -= take;
        if (c->idx == 64u) { romfs_sha256_block_(c, c->buf); c->idx = 0; }
    }
}
static inline void romfs_sha256_final(uint8_t out[32], romfs_sha256_ctx *c) {
    uint64_t bits = c->bits;
    c->buf[c->idx++] = 0x80u;
    if (c->idx > 56u) {
        memset(c->buf + c->idx, 0, 64u - c->idx);
        romfs_sha256_block_(c, c->buf);
        c->idx = 0;
    }
    memset(c->buf + c->idx, 0, 56u - c->idx);
    for (int i = 0; i < 8; i++) c->buf[56 + i] = (uint8_t)(bits >> (56 - i * 8));
    romfs_sha256_block_(c, c->buf);
    for (int i = 0; i < 8; i++) {
        out[i*4] = (uint8_t)(c->st[i] >> 24); out[i*4+1] = (uint8_t)(c->st[i] >> 16);
        out[i*4+2] = (uint8_t)(c->st[i] >> 8); out[i*4+3] = (uint8_t)(c->st[i]);
    }
}
#endif

static inline void romfs_sha256(const void *data, size_t len, uint8_t out[32]) {
    romfs_sha256_ctx ctx;
    romfs_sha256_init(&ctx);
    if (len) romfs_sha256_update(&ctx, data, len);
    romfs_sha256_final(out, &ctx);
}

static inline int romfs_nx18_seal_apply(const romfs_nx18_seal_t *seal, uint64_t file_off, uint8_t *buf, size_t len) {
    if (!seal || !seal->active || len == 0) return 1;
    uint64_t end_off = file_off + (uint64_t)len;
    if (end_off <= (uint64_t)ROMFS_NX_DATA_START) return 1;
    if (file_off < (uint64_t)ROMFS_NX_DATA_START) {
        size_t skip = (size_t)((uint64_t)ROMFS_NX_DATA_START - file_off);
        file_off += (uint64_t)skip;
        buf += skip;
        len -= skip;
    }
#ifdef __APPLE__
    size_t rem = (size_t)(file_off & 15u);
    uint64_t blk = file_off >> 4;
    if (rem != 0) {
        uint8_t ctr_blk[16];
        memcpy(ctr_blk, seal->iv_prefix, 8);
        for (int i = 0; i < 8; i++) ctr_blk[8 + i] = (uint8_t)(blk >> (56 - 8 * i));
        uint8_t ks[16];
        size_t moved = 0;
        CCCryptorStatus st = CCCrypt(
            kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode,
            seal->key, 16, NULL, ctr_blk, 16, ks, 16, &moved);
        if (st != kCCSuccess || moved != 16) { errno = EIO; return 0; }
        size_t first = 16u - rem;
        if (first > len) first = len;
        for (size_t i = 0; i < first; i++) buf[i] ^= ks[rem + i];
        buf += first;
        len -= first;
        blk++;
    }
    if (len > 0) {
        uint8_t iv[16];
        memcpy(iv, seal->iv_prefix, 8);
        for (int i = 0; i < 8; i++) iv[8 + i] = (uint8_t)(blk >> (56 - 8 * i));
        CCCryptorRef cref = NULL;
        CCCryptorStatus st = CCCryptorCreateWithMode(
            kCCEncrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding,
            iv, seal->key, 16, NULL, 0, 0, kCCModeOptionCTR_BE, &cref);
        if (st != kCCSuccess || !cref) { errno = EIO; return 0; }
        size_t moved = 0;
        CCCryptorStatus ust = CCCryptorUpdate(cref, buf, len, buf, len, &moved);
        CCCryptorRelease(cref);
        if (ust != kCCSuccess || moved != len) { errno = EIO; return 0; }
    }
    return 1;
#else
    (void)seal; (void)file_off; (void)buf; (void)len;
    errno = ENOTSUP;
    return 0;
#endif
}

static inline int romfs_nx_nocache_on(void) {
#ifdef __APPLE__
    static _Atomic int v = -1;
    int r = atomic_load_explicit(&v, memory_order_relaxed);
    if (r < 0) {
        const char *e = getenv("DM_ROMFS_NX_NOCACHE");
        r = !(e && e[0] == '0' && e[1] == '\0');
        atomic_store_explicit(&v, r, memory_order_relaxed);
    }
    return r;
#else
    return 0;
#endif
}

static inline int romfs_nx_data_fd(romfs_img *m, int nocache) {
#ifdef __APPLE__
    if (!nocache || !m || !m->path_copy || !romfs_nx_nocache_on()) return m->fd;
    int sfd = atomic_load_explicit(&m->stream_fd, memory_order_acquire);
    if (sfd >= 0) return sfd;
    if (sfd == -2) return m->fd;
    int nfd = open(m->path_copy, O_RDONLY | O_CLOEXEC);
    if (nfd >= 0) {
#ifdef F_NOCACHE
        (void)fcntl(nfd, F_NOCACHE, 1);
#endif
        int exp = -1;
        if (atomic_compare_exchange_strong_explicit(&m->stream_fd, &exp, nfd, memory_order_acq_rel, memory_order_acquire)) {
            return nfd;
        }
        close(nfd);
        return exp >= 0 ? exp : m->fd;
    }
    int exp = -1;
    (void)atomic_compare_exchange_strong_explicit(&m->stream_fd, &exp, -2, memory_order_acq_rel, memory_order_acquire);
#else
    (void)nocache;
#endif
    return m->fd;
}

static inline int romfs_nx_pread_payload(int fd, const romfs_nx18_seal_t *seal, void *buf, size_t size, uint64_t off) {
    if (!romfs_nx_pread_exact(fd, buf, size, off)) return 0;
    return romfs_nx18_seal_apply(seal, off, (uint8_t *)buf, size);
}

#ifdef DM_ZSTD
static int romfs_nx_decode_zstd_blk(romfs_img *m, uint32_t bid, const dm_nx_blk *blk,
                                    size_t in_blk, size_t copy, uint8_t *dst) {
    uint64_t key_ent = (uint64_t)bid + 1u;
    const uint32_t key_bi = 0u;
    for (int attempt = 0; attempt < 2; attempt++) {
        if (romfs_zcache_get(m, key_ent, key_bi, in_blk, copy, dst)) return 1;
        int slot = -1;
        int acq = romfs_inflight_acquire(m, key_ent, key_bi, &slot);
        if (acq == 0) {
            if (attempt == 0) continue;
            if (romfs_zcache_get(m, key_ent, key_bi, in_blk, copy, dst)) return 1;
        }
        int c_owned = 0;
        uint8_t *cbuf = dm_zstd_scratch(blk->stored_size, &c_owned);
        if (!cbuf) {
            romfs_inflight_release(m, slot);
            errno = ENOMEM;
            return 0;
        }
        if (!romfs_nx_pread_payload(romfs_nx_data_fd(m, 1), &m->nx_seal, cbuf, blk->stored_size, blk->data_off)) {
            int e = errno ? errno : EIO;
            if (c_owned) free(cbuf); else dm_zstd_scratch_release();
            romfs_inflight_release(m, slot);
            errno = e;
            return 0;
        }
        // SPEC §7 single-frame Zstd validation: magic, window <= 1 MiB, no dict, exact content & frame size.
        int valid_frame = 0;
        if (blk->stored_size >= 6u && romfs_le32(cbuf) == 0xFD2FB528u) {
            int win_ok = 1;
            if ((cbuf[4] & 0x20u) == 0) {
                uint8_t wd = cbuf[5];
                uint32_t exp = wd >> 3;
                if (exp > 10u) {
                    win_ok = 0;
                } else {
                    uint64_t wb = UINT64_C(1) << (10u + exp);
                    uint64_t wsz = wb + (wb >> 3) * (uint64_t)(wd & 7u);
                    if (wsz > (uint64_t)ROMFS_NX_BLK_MAX) win_ok = 0;
                }
            }
            if (win_ok && ZSTD_getDictID_fromFrame(cbuf, blk->stored_size) == 0) {
                unsigned long long fcs = ZSTD_getFrameContentSize(cbuf, blk->stored_size);
                size_t fsz = ZSTD_findFrameCompressedSize(cbuf, blk->stored_size);
                if (fcs != ZSTD_CONTENTSIZE_UNKNOWN && fcs != ZSTD_CONTENTSIZE_ERROR &&
                    fcs == (unsigned long long)blk->logical_size &&
                    !ZSTD_isError(fsz) && fsz == (size_t)blk->stored_size) {
                    valid_frame = 1;
                }
            }
        }
        if (!valid_frame) {
            if (c_owned) free(cbuf); else dm_zstd_scratch_release();
            romfs_inflight_release(m, slot);
            errno = EIO;
            return 0;
        }
        uint32_t dec_cap = 0;
        uint8_t *dec = dm_zstd_take_blk(blk->logical_size, &dec_cap);
        if (!dec) {
            if (c_owned) free(cbuf); else dm_zstd_scratch_release();
            romfs_inflight_release(m, slot);
            errno = ENOMEM;
            return 0;
        }
        ZSTD_DCtx *ctx = dm_zstd_tls_dctx_acquire();
        int own_ctx = 0;
        if (!ctx) { ctx = ZSTD_createDCtx(); own_ctx = 1; }
        size_t got = (size_t)-1;
        if (ctx) {
            if (!ZSTD_isError(ZSTD_DCtx_reset(ctx, ZSTD_reset_session_and_parameters)) &&
                !ZSTD_isError(ZSTD_DCtx_setParameter(ctx, ZSTD_d_windowLogMax, 20))) {
                got = ZSTD_decompressDCtx(ctx, dec, blk->logical_size, cbuf, blk->stored_size);
            }
            if (own_ctx) {
                ZSTD_freeDCtx(ctx);
                if (!c_owned) dm_zstd_scratch_release();
            } else {
                dm_zstd_dctx_reset(ctx);   // releases TLS dctx and TLS scratch
            }
        } else {
            if (!c_owned) dm_zstd_scratch_release();
        }
        if (c_owned) free(cbuf);
        if (ZSTD_isError(got) || got != (size_t)blk->logical_size) {
            dm_zstd_give_blk(dec, dec_cap);
            romfs_inflight_release(m, slot);
            errno = EIO;
            return 0;
        }
        if (m->nx_verify_crc) {
            uint32_t nslices = (blk->logical_size + (uint32_t)ROMFS_NX_CHECK_SIZE - 1u) >> 14;
            int crc_ok = (m->nx_checks != NULL && blk->first_check <= m->nx_nchecks &&
                          nslices <= m->nx_nchecks - blk->first_check);
            for (uint32_t s = 0; crc_ok && s < nslices; s++) {
                uint32_t soff = s << 14;
                uint32_t slen = blk->logical_size - soff;
                if (slen > (uint32_t)ROMFS_NX_CHECK_SIZE) slen = (uint32_t)ROMFS_NX_CHECK_SIZE;
                if (romfs_crc32c(dec + soff, slen) != m->nx_checks[blk->first_check + s]) crc_ok = 0;
            }
            if (!crc_ok) {
                dm_zstd_give_blk(dec, dec_cap);
                romfs_inflight_release(m, slot);
                errno = EIO;
                return 0;
            }
        }
        if (dst && copy) memcpy(dst, dec + in_blk, copy);
        romfs_zcache_put(m, key_ent, key_bi, &dec, blk->logical_size, dec_cap);
        if (dec) dm_zstd_give_blk(dec, dec_cap);
        romfs_inflight_release(m, slot);
        return 1;
    }
    errno = EIO;
    return 0;
}
#endif

#if defined(__APPLE__) && defined(DM_ZSTD)
typedef struct {
    romfs_img *m;
    uint32_t bid;
    dm_nx_blk blk;
} romfs_nx_pf_job_t;

static void romfs_nx_prefetch_run(void *arg) {
    romfs_nx_pf_job_t *j = (romfs_nx_pf_job_t *)arg;
    romfs_img *m = j->m;
    if (!__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED)) {
        (void)romfs_nx_decode_zstd_blk(m, j->bid, &j->blk, 0, 0, NULL);
    }
    pthread_mutex_lock(&m->pf_mu);
    m->pf_inflight--;
    if (m->pf_inflight == 0 && m->pf_closing) pthread_cond_broadcast(&m->pf_cv);
    pthread_mutex_unlock(&m->pf_mu);
    free(j);
}
#endif

static int romfs_nx_read_raw_slice(romfs_img *m, const dm_nx_blk *blk, size_t in_blk, size_t copy, uint8_t *dst) {
    if (m->nx_verify_crc) {
        uint32_t s0 = (uint32_t)(in_blk >> 14);
        uint32_t s1 = (uint32_t)((in_blk + copy - 1u) >> 14);
        if (!m->nx_checks || blk->first_check > m->nx_nchecks ||
            (s1 + 1u) > m->nx_nchecks - blk->first_check) {
            errno = EIO;
            return 0;
        }
#ifdef DM_ZSTD
        int s_owned = 0;
        uint8_t *sbuf = dm_zstd_scratch((size_t)ROMFS_NX_CHECK_SIZE, &s_owned);
#else
        uint8_t *sbuf = (uint8_t *)malloc((size_t)ROMFS_NX_CHECK_SIZE);
#endif
        if (!sbuf) { errno = ENOMEM; return 0; }
        int ok = 1, err = 0;
        size_t pos = in_blk;
        size_t rem_copy = copy;
        uint8_t *dst_p = dst;
        for (uint32_t s = s0; s <= s1; s++) {
            size_t soff = (size_t)s << 14;
            size_t slen = (size_t)blk->logical_size - soff;
            if (slen > (size_t)ROMFS_NX_CHECK_SIZE) slen = (size_t)ROMFS_NX_CHECK_SIZE;
            if (!romfs_nx_pread_payload(romfs_nx_data_fd(m, 1), &m->nx_seal, sbuf, slen, blk->data_off + (uint64_t)soff)) {
                err = errno ? errno : EIO;
                ok = 0;
                break;
            }
            if (romfs_crc32c(sbuf, slen) != m->nx_checks[blk->first_check + s]) {
                err = EIO;
                ok = 0;
                break;
            }
            size_t in_s = pos - soff;
            size_t take = slen - in_s;
            if (take > rem_copy) take = rem_copy;
            memcpy(dst_p, sbuf + in_s, take);
            dst_p += take;
            pos += take;
            rem_copy -= take;
        }
#ifdef DM_ZSTD
        if (s_owned) free(sbuf); else dm_zstd_scratch_release();
#else
        free(sbuf);
#endif
        if (!ok) { errno = err; return 0; }
        return 1;
    }
    return romfs_nx_pread_payload(romfs_nx_data_fd(m, copy >= 16384u), &m->nx_seal, dst, copy, blk->data_off + (uint64_t)in_blk);
}

static void romfs_nx_maybe_prefetch(romfs_img *m, uint32_t first_ref, uint64_t num_chunks, uint64_t ci, int is_batch) {
    if (!__atomic_load_n(&m->async_prefetch, __ATOMIC_ACQUIRE)) return;
    uint64_t ent_key = (uint64_t)first_ref + 1u;
    uint64_t pe = atomic_exchange_explicit(&m->seq_ent, ent_key, memory_order_relaxed);
    uint32_t pci = atomic_exchange_explicit(&m->seq_bi, (uint32_t)ci, memory_order_relaxed);
    uint32_t run;
    if (pe == ent_key && (is_batch ? ((uint32_t)ci >= pci + 1u) : ((uint32_t)ci == pci + 1u))) {
        run = atomic_fetch_add_explicit(&m->seq_run, 1, memory_order_relaxed) + 1u;
    } else {
        uint32_t base = is_batch ? 1u : 0u;
        atomic_store_explicit(&m->seq_run, base, memory_order_relaxed);
        run = base;
    }
    if (run >= 1u) {
        uint32_t depth = (m->prefetch_depth >= 1 && m->prefetch_depth <= 4) ? (uint32_t)m->prefetch_depth : 1u;
        int max_inflight = (int)depth + 1;
        if (max_inflight < 2) max_inflight = 2;
        for (uint32_t ahead = 1u; ahead <= depth && ci + (uint64_t)ahead < num_chunks; ahead++) {
            uint32_t nbid = m->nx_refs[first_ref + (uint32_t)ci + ahead];
            if (nbid >= m->nx_nblocks) continue;
            dm_nx_blk nblk = m->nx_blocks[nbid];
            romfs_image_radvise(m, nblk.data_off, nblk.stored_size);
#if defined(__APPLE__) && defined(DM_ZSTD)
            // [HOST-12] Bounded async Zstd prefetch on DMROMFSN v4 sequential chunk runs.
            if (nblk.codec == 1 && m->pf_mu_init &&
                !__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) &&
                !romfs_zcache_has(m, (uint64_t)nbid + 1u, 0u)) {
                int go = 0;
                pthread_mutex_lock(&m->pf_mu);
                if (!m->pf_closing && m->pf_inflight < max_inflight) { m->pf_inflight++; go = 1; }
                pthread_mutex_unlock(&m->pf_mu);
                if (go) {
                    romfs_nx_pf_job_t *job = (romfs_nx_pf_job_t *)malloc(sizeof *job);
                    if (job) {
                        *job = (romfs_nx_pf_job_t){ m, nbid, nblk };
                        atomic_fetch_add_explicit(&m->pf_dispatched, 1, memory_order_relaxed);
                        dispatch_async_f(romfs_prefetch_q(), job, romfs_nx_prefetch_run);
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

static ssize_t romfs_nx_read_ent_ex(romfs_img *m, const img_ent *x, void *buf, size_t want, uint64_t off, int *out_did_zstd) {
    if (out_did_zstd) *out_did_zstd = 0;
    if ((x->a >> 40) != 0) { errno = EINVAL; return -1; }
    uint32_t first_ref = (uint32_t)(x->a & 0xFFFFFFFFull);
    uint32_t log2 = (uint32_t)((x->a >> 32) & 0xFFu);
    if (log2 < 16u || log2 > 20u) { errno = EINVAL; return -1; }
    uint64_t chunk_sz = UINT64_C(1) << log2;
    uint64_t chunk_mask = chunk_sz - 1u;
    uint64_t num_chunks = x->b ? (((x->b - 1u) >> log2) + 1u) : 0u;
    if (first_ref > m->nx_nrefs || num_chunks > (uint64_t)(m->nx_nrefs - first_ref)) { errno = EINVAL; return -1; }
#ifdef DM_ZSTD
    uint64_t first_ci = off >> log2;
    uint64_t last_ci = (off + (uint64_t)want - 1u) >> log2;
    int allow_par = (last_ci > first_ci) &&
                    __atomic_load_n(&m->async_prefetch, __ATOMIC_ACQUIRE) &&
                    !__atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED);
    if (allow_par) {
        size_t done = 0;
        uint64_t last_dec_ci = UINT64_MAX;
        while (done < want) {
            romfs_par_group_t grp;
            grp.m = m;
            grp.ent_off = 0;
            grp.is_lz4 = 0;
            grp.is_nx = 1;
            grp.count = 0;
            while (done < want && grp.count < ROMFS_PAR_BATCH_MAX) {
                uint64_t cur = off + (uint64_t)done;
                uint64_t ci = cur >> log2;
                size_t in_blk = (size_t)(cur & chunk_mask);
                if (ci >= num_chunks) { errno = EINVAL; return -1; }
                uint32_t bid = m->nx_refs[first_ref + (uint32_t)ci];
                if (bid >= m->nx_nblocks) { errno = EINVAL; return -1; }
                dm_nx_blk blk = m->nx_blocks[bid];
                uint64_t blk_rem = x->b - (ci << log2);
                uint32_t expect_len = blk_rem < chunk_sz ? (uint32_t)blk_rem : (uint32_t)chunk_sz;
                if (blk.logical_size != expect_len || in_blk >= blk.logical_size) { errno = EINVAL; return -1; }
                size_t copy = want - done;
                if (copy > (size_t)blk.logical_size - in_blk) copy = (size_t)blk.logical_size - in_blk;
                if (blk.codec == 0) {
                    if (!romfs_nx_read_raw_slice(m, &blk, in_blk, copy, (uint8_t *)buf + done)) return -1;
                } else if (blk.codec == 1) {
                    if (out_did_zstd) *out_did_zstd = 1;
                    if (romfs_zcache_get(m, (uint64_t)bid + 1u, 0u, in_blk, copy, (uint8_t *)buf + done)) {
                        done += copy;
                        continue;
                    }
                    romfs_par_item_t *it = &grp.items[grp.count++];
                    it->bi = (uint32_t)ci;
                    it->file_off = 0;
                    it->stored_len = 0;
                    it->blk_len = 0;
                    it->nx_bid = bid;
                    it->nx_blk = blk;
                    it->in_blk = in_blk;
                    it->copy = copy;
                    it->user_dst = (uint8_t *)buf + done;
                    last_dec_ci = ci;
                } else {
                    errno = EINVAL;
                    return -1;
                }
                done += copy;
            }
            if (grp.count > 0 && !romfs_par_run_batch(&grp)) return -1;
        }
        if (last_dec_ci != UINT64_MAX) {
            romfs_nx_maybe_prefetch(m, first_ref, num_chunks, last_dec_ci, 1);
        }
        return (ssize_t)done;
    }
#endif
    size_t done = 0;
    while (done < want) {
        uint64_t cur = off + (uint64_t)done;
        uint64_t ci = cur >> log2;
        size_t in_blk = (size_t)(cur & chunk_mask);
        if (ci >= num_chunks) { errno = EINVAL; return -1; }
        uint32_t bid = m->nx_refs[first_ref + (uint32_t)ci];
        if (bid >= m->nx_nblocks) { errno = EINVAL; return -1; }
        dm_nx_blk blk = m->nx_blocks[bid];
        uint64_t blk_rem = x->b - (ci << log2);
        uint32_t expect_len = blk_rem < chunk_sz ? (uint32_t)blk_rem : (uint32_t)chunk_sz;
        if (blk.logical_size != expect_len || in_blk >= blk.logical_size) { errno = EINVAL; return -1; }
        size_t copy = want - done;
        if (copy > (size_t)blk.logical_size - in_blk) copy = (size_t)blk.logical_size - in_blk;
        if (blk.codec == 0) {
            if (!romfs_nx_read_raw_slice(m, &blk, in_blk, copy, (uint8_t *)buf + done)) return -1;
        } else if (blk.codec == 1) {
#ifdef DM_ZSTD
            if (!romfs_nx_decode_zstd_blk(m, bid, &blk, in_blk, copy, (uint8_t *)buf + done)) return -1;
            if (out_did_zstd) *out_did_zstd = 1;
#else
            errno = ENOTSUP;
            return -1;
#endif
        } else {
            errno = EINVAL;
            return -1;
        }
        romfs_nx_maybe_prefetch(m, first_ref, num_chunks, ci, 0);
        done += copy;
    }
    return (ssize_t)done;
}

// Read [off .. off+sz) of file entry x (raw, DMROMFS2 Zstd/LZ4, or DMROMFSN v4).
// When out_did_zstd != NULL, sets *out_did_zstd = 1 iff Zstd decompression was performed.
// Returns bytes read (>= 0) or -1 on error (errno set). Safe to call from multiple threads concurrently.
__attribute__((unused)) static ssize_t romfs_image_read_ent_ex(romfs_img *m, const img_ent *x, void *buf, size_t sz, uint64_t off, int *out_did_zstd) {
    if (out_did_zstd) *out_did_zstd = 0;
    if (!m || !x || !x->type || (sz && !buf)) { errno = EINVAL; return -1; }
    if (off >= x->b || !sz) return 0;
    size_t want = (uint64_t)sz < (x->b - off) ? sz : (size_t)(x->b - off);
    if (m->version == 4) {
        return romfs_nx_read_ent_ex(m, x, buf, want, off, out_did_zstd);
    }
    uint8_t comp = __atomic_load_n(&x->flags, __ATOMIC_RELAXED) & IMG_ENT_COMP_MASK;
    if (out_did_zstd && (comp == IMG_ENT_ZSTD || comp == IMG_ENT_ZSTD_DICT || comp == IMG_ENT_ZSTD_BLK)) {
        *out_did_zstd = 1;
    }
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
                grp.is_nx = 0;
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

static romfs_img *romfs_img_alloc_base(void) {
    romfs_img *m = NULL;
#ifndef _WIN32
    void *mp_img = NULL;
    if (posix_memalign(&mp_img, 128, sizeof *m) != 0 || !mp_img) { errno = ENOMEM; return NULL; }
    m = (romfs_img *)mp_img;
    memset(m, 0, sizeof *m);
#else
    if (!(m = (romfs_img *)calloc(1, sizeof *m))) { errno = ENOMEM; return NULL; }
#endif
    m->fd = -1;
    for (int i = 0; i < ROMFS_MAX_PARTS; i++) m->part_fds[i] = -1;
    atomic_init(&m->stream_fd, -2);
    if (pthread_mutex_init(&m->pf_mu, NULL) != 0) goto fail;
    if (pthread_cond_init(&m->pf_cv, NULL) != 0) { pthread_mutex_destroy(&m->pf_mu); goto fail; }
    m->pf_mu_init = 1;
#ifdef __APPLE__
    atomic_init(&m->msl_slab_fd, -1);
    if (pthread_mutex_init(&m->msl_slab_mu, NULL) != 0) goto fail;
    m->msl_slab_mu_init = 1;
#endif
    for (int w = 0; w < ROMFS_CACHE_WAYS; w++) { m->cache_blk_off[w] = UINT64_MAX; m->cache_way_pending[w] = UINT64_MAX; }
    if (pthread_mutex_init(&m->cache_mu, NULL) != 0) goto fail;
    if (pthread_cond_init(&m->cache_cv, NULL) != 0) { pthread_mutex_destroy(&m->cache_mu); goto fail; }
    m->cache_mu_init = 1;
#ifdef DM_ZSTD
    if (pthread_mutex_init(&m->inflight_mu, NULL) != 0) goto fail;
    if (pthread_cond_init(&m->inflight_cv, NULL) != 0) { pthread_mutex_destroy(&m->inflight_mu); goto fail; }
    m->inflight_init = 1;
    if (pthread_mutex_init(&m->ddict_mu, NULL) != 0) goto fail;
    m->ddict_mu_init = 1;
    if (pthread_mutex_init(&m->zblk_mu, NULL) != 0) goto fail;
    m->zblk_mu_init = 1;
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
        if (pthread_mutex_init(&m->zcache[b].mu, NULL) != 0) goto fail;
        m->zcache[b].mu_init = 1;
    }
#endif
    return m;
fail:
    romfs_image_close(m);
    errno = ENOMEM;
    return NULL;
}

// ---- Loader B: direct NXFormat 1.0.4 (.nx, wire versions 0.2 and 0.3) parser & RomFS mounter ----

enum {
    ROMFS_NX_NO = 0xFFFFFFFFu,
    ROMFS_NX_EXT_FIRMWARE  = 0x00010001u,
    ROMFS_NX_EXT_LANGUAGES = 0x00010002u,
    ROMFS_NX_EXT_REGIONS   = 0x00010003u,
    ROMFS_NX_EXT_HISTORY   = 0x00010004u,
    ROMFS_NX_EXT_NATIVE    = 0x00010005u,
    ROMFS_NX_EXT_RECIPES   = 0x00010006u,
    ROMFS_NX_EXT_RESOURCES = 0x00010008u,
    ROMFS_NX_EXT_EXTRA     = 0x00010009u
};

static inline uint64_t romfs_nx_align_up(uint64_t x, uint64_t a) {
    uint64_t rem = x % a;
    if (!rem) return x;
    if (x > UINT64_MAX - (a - rem)) return UINT64_MAX;
    return x + (a - rem);
}

static inline int romfs_nx_range_ok(uint64_t off, uint64_t len, uint64_t limit) {
    return off <= limit && len <= limit - off;
}

static int romfs_nx_slot_valid_and_seal(const uint8_t page[ROMFS_NX_PAGE], uint64_t *out_gen, romfs_nx18_seal_t *out_seal) {
    if (out_seal) memset(out_seal, 0, sizeof *out_seal);
    int is_n18c = (memcmp(page, "N18C", 4) == 0);
    int is_nxar = (memcmp(page, "NXAR", 4) == 0);
    if (!is_n18c && !is_nxar) return 0;
    uint32_t expected_crc = romfs_crc32c(page, 252);
    if (is_n18c) expected_crc ^= UINT32_C(0x4E583138);
    if (expected_crc != romfs_le32(page + 252)) return 0;
    if (!romfs_is_zero(page + 256, ROMFS_NX_PAGE - 256)) return 0;
    if (is_n18c) {
        if (memcmp(page + 228, "NX18S001", 8) != 0 || romfs_is_zero(page + 236, 16)) return 0;
        if (out_seal) {
            uint8_t kdf_in[48];
            memcpy(kdf_in, "NX18-EXCLUSIVE-VIRTUAL-CART-V01!", 32);
            memcpy(kdf_in + 32, page + 236, 16);
            uint8_t dk[32];
            romfs_sha256(kdf_in, 48, dk);
            out_seal->active = 1;
            memcpy(out_seal->key, dk, 16);
            memcpy(out_seal->iv_prefix, dk + 16, 8);
        }
    }
    if (out_gen) *out_gen = romfs_le64(page + 216);
    return 1;
}

static int romfs_nx_file_is_zero(int fd, const romfs_nx18_seal_t *seal, uint64_t off, uint64_t len) {
    uint8_t buf[64];
    while (len > 0) {
        size_t take = len > sizeof buf ? sizeof buf : (size_t)len;
        if (!romfs_nx_pread_payload(fd, seal, buf, take, off)) return 0;
        if (!romfs_is_zero(buf, take)) return 0;
        off += take;
        len -= take;
    }
    return 1;
}

static int romfs_nx_valid_bcp47(const uint8_t *s, size_t len) {
    if (len == 0 || len > 63u) return 0;
    size_t sub = 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t c = s[i];
        if (c == '-') {
            if (sub == 0 || sub > 8u) return 0;
            sub = 0;
        } else if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            if (++sub > 8u) return 0;
        } else {
            return 0;
        }
    }
    return sub >= 1u && sub <= 8u;
}

static int romfs_nx_str_valid(const uint8_t *pool, size_t pool_sz, uint32_t off, uint32_t len,
                              int required, size_t max_len, int *out_present) {
    if (out_present) *out_present = 0;
    if (off == ROMFS_NX_NO) {
        if (len != 0 || required) return 0;
        return 1;
    }
    if (len == 0 || len > max_len || (size_t)off > pool_sz || (size_t)len > pool_sz - (size_t)off) return 0;
    if (!romfs_utf8_valid(pool + off, len, 0)) return 0;
    if (out_present) *out_present = 1;
    return 1;
}

typedef struct { uint32_t idx; uint8_t mask; } romfs_nx_mref;
typedef struct { uint32_t lo, hi; } romfs_nx_span;
typedef struct {
    romfs_nx_mref *v;
    size_t n, cap;
} romfs_nx_mref_vec;
typedef struct {
    romfs_nx_span *v;
    size_t n, cap;
} romfs_nx_span_vec;

static int romfs_nx_mref_push(romfs_nx_mref_vec *vec, uint32_t idx, uint8_t mask) {
    if (vec->n == vec->cap) {
        size_t nc = vec->cap ? vec->cap * 2u : 32u;
        if (nc > (1u << 22)) return 0;
        romfs_nx_mref *nv = (romfs_nx_mref *)realloc(vec->v, nc * sizeof *nv);
        if (!nv) return 0;
        vec->v = nv; vec->cap = nc;
    }
    vec->v[vec->n++] = (romfs_nx_mref){ idx, mask };
    return 1;
}

static int romfs_nx_span_push(romfs_nx_span_vec *vec, uint32_t lo, uint32_t hi) {
    if (vec->n == vec->cap) {
        size_t nc = vec->cap ? vec->cap * 2u : 16u;
        if (nc > (1u << 20)) return 0;
        romfs_nx_span *nv = (romfs_nx_span *)realloc(vec->v, nc * sizeof *nv);
        if (!nv) return 0;
        vec->v = nv; vec->cap = nc;
    }
    vec->v[vec->n++] = (romfs_nx_span){ lo, hi };
    return 1;
}

static int romfs_nx_span_cmp(const void *pa, const void *pb) {
    const romfs_nx_span *a = (const romfs_nx_span *)pa;
    const romfs_nx_span *b = (const romfs_nx_span *)pb;
    if (a->lo != b->lo) return (a->lo > b->lo) - (a->lo < b->lo);
    return (a->hi > b->hi) - (a->hi < b->hi);
}

static int romfs_nx_id32_cmp(const void *pa, const void *pb) {
    return memcmp(pa, pb, 32);
}

typedef struct {
    uint64_t id;
    uint8_t platform, flags;
    uint32_t first_prog, nprogs, first_snap, nsnaps, first_local, nlocal, meta_snap;
} romfs_nx_app;

typedef struct {
    uint64_t id;
    uint32_t app, first_snap, nsnaps, npdm;
    uint8_t kind, flags;
} romfs_nx_prog;

typedef struct {
    uint32_t prog, version, root, first_dep, ndeps, app_idx;
    uint8_t type, flags;
    uint64_t logical_size;
    uint8_t content_id[16];
    uint8_t identity[32];
    uint8_t build_id[32];
    uint32_t romfs_dir;
    uint8_t is_tree;
} romfs_nx_snap;

typedef struct { uint32_t kind, root; } romfs_nx_resdir;
typedef struct { uint32_t first, count; } romfs_nx_dir;
typedef struct { uint64_t n_off; uint32_t n_len, target; uint8_t is_dir; } romfs_nx_ent;
typedef struct { uint64_t size; uint32_t first_ref, count; uint8_t log2; uint8_t sha256[32]; } romfs_nx_file;

typedef struct {
    uint32_t path_off, path_len, file_idx;
    uint8_t kind;
    const uint8_t *path;
} romfs_nx_snode;

static int romfs_nx_snode_cmp(const void *pa, const void *pb) {
    const romfs_nx_snode *a = (const romfs_nx_snode *)pa;
    const romfs_nx_snode *b = (const romfs_nx_snode *)pb;
    uint32_t m = a->path_len < b->path_len ? a->path_len : b->path_len;
    if (m) {
        int c = memcmp(a->path, b->path, m);
        if (c) return c;
    }
    return (a->path_len > b->path_len) - (a->path_len < b->path_len);
}

static int romfs_nx_check_localized(const uint8_t *pool, size_t pool_sz, const uint8_t *rec24,
                                    const uint8_t **prev_lang, size_t *prev_len, romfs_nx_mref_vec *mrefs) {
    uint32_t loff = romfs_le32(rec24 + 0), llen = romfs_le32(rec24 + 4);
    uint32_t toff = romfs_le32(rec24 + 8), tlen = romfs_le32(rec24 + 12);
    uint32_t icon = romfs_le32(rec24 + 16), flags = romfs_le32(rec24 + 20);
    int lang_p = 0, title_p = 0;
    if (!romfs_nx_str_valid(pool, pool_sz, loff, llen, 1, 63, &lang_p)) return 0;
    const uint8_t *lang = pool + loff;
    if (!romfs_nx_valid_bcp47(lang, llen) || flags != 0) return 0;
    if (*prev_lang) {
        size_t m = *prev_len < (size_t)llen ? *prev_len : (size_t)llen;
        int c = memcmp(*prev_lang, lang, m);
        if (c > 0 || (c == 0 && *prev_len >= (size_t)llen)) return 0;
    }
    *prev_lang = lang; *prev_len = (size_t)llen;
    if (!romfs_nx_str_valid(pool, pool_sz, toff, tlen, 0, 4096, &title_p)) return 0;
    if (!title_p && icon == ROMFS_NX_NO) return 0;
    if (icon != ROMFS_NX_NO) {
        if (!romfs_nx_mref_push(mrefs, icon, (uint8_t)((1u << 1) | (1u << 2)))) return 0;
    }
    return 1;
}

static int romfs_prefetch_depth_env(void) {
    int pf_depth = 1;
    const char *pf_env = getenv("DM_ROMFS_PREFETCH_DEPTH");
    if (pf_env && *pf_env) {
        int parsed = atoi(pf_env);
        if (parsed < 1) parsed = 1;
        if (parsed > 4) parsed = 4;
        pf_depth = parsed;
    }
    return pf_depth;
}

static int romfs_nx_try_mount(int fd, uint64_t file_size, const char *path, const uint8_t hdr[256],
                              int require_romfs_subdir, int *out_is_damage, romfs_img **out_img) {
    *out_is_damage = 0;
    *out_img = NULL;

    uint16_t major = romfs_le16(hdr + 4), minor = romfs_le16(hdr + 6);
    uint32_t hsize = romfs_le32(hdr + 8);
    uint16_t required = romfs_le16(hdr + 12), optional = romfs_le16(hdr + 14);
    uint64_t archive_size = romfs_le64(hdr + 16);
    uint64_t cat_off = romfs_le64(hdr + 24), cat_size = romfs_le64(hdr + 32);
    uint64_t media_off = romfs_le64(hdr + 40), media_size = romfs_le64(hdr + 48);
    uint64_t data_off = romfs_le64(hdr + 56), data_size = romfs_le64(hdr + 64);
    uint64_t man_off = romfs_le64(hdr + 72), man_size = romfs_le64(hdr + 80);
    uint64_t idx_off = romfs_le64(hdr + 88), nblocks64 = romfs_le64(hdr + 96);
    uint64_t integ_off = romfs_le64(hdr + 104), integ_size = romfs_le64(hdr + 112);
    const uint8_t *cat_sha = hdr + 120, *man_sha = hdr + 152, *idx_sha = hdr + 184;
    uint32_t check_size = romfs_le32(hdr + 224);

    if (major != 0 || (minor != 2 && minor != 3) || hsize != 256u) return 0;
    if (required != 1u || optional != 0u) return 0;
    if (check_size != (uint32_t)ROMFS_NX_CHECK_SIZE) return 0;
    romfs_nx18_seal_t seal;
    memset(&seal, 0, sizeof seal);
    if (memcmp(hdr, "N18C", 4) == 0) {
        if (memcmp(hdr + 228, "NX18S001", 8) != 0 || romfs_is_zero(hdr + 236, 16)) return 0;
        uint8_t kdf_in[48];
        memcpy(kdf_in, "NX18-EXCLUSIVE-VIRTUAL-CART-V01!", 32);
        memcpy(kdf_in + 32, hdr + 236, 16);
        uint8_t dk[32];
        romfs_sha256(kdf_in, 48, dk);
        seal.active = 1;
        memcpy(seal.key, dk, 16);
        memcpy(seal.iv_prefix, dk + 16, 8);
    } else if (!romfs_is_zero(hdr + 228, 24)) {
        return 0;
    }

    if (archive_size > file_size) { *out_is_damage = 1; return 0; }
    if (archive_size > (uint64_t)INT64_MAX || cat_size > (16u << 20)) return 0;
    if (nblocks64 > (UINT64_C(1) << 32) || (integ_size % 4u) != 0) { *out_is_damage = 1; return 0; }
    if (nblocks64 == 0) {
        if (idx_off || integ_off || data_off || data_size || integ_size) { *out_is_damage = 1; return 0; }
    } else {
        if (data_off != (uint64_t)ROMFS_NX_DATA_START || !idx_off || !integ_off || !data_size || !integ_size) { *out_is_damage = 1; return 0; }
    }
    if (!romfs_nx_range_ok(cat_off, cat_size, archive_size) || cat_size < 128u) { *out_is_damage = 1; return 0; }

    uint8_t *cat = NULL, *man = NULL, *idx_raw = NULL, *integ_raw = NULL;
    romfs_nx_app *apps = NULL;
    romfs_nx_prog *progs = NULL;
    romfs_nx_snap *snaps = NULL;
    uint32_t *snap_owner = NULL;
    uint32_t *prog_snap_cnt = NULL;
    uint8_t *app_has_hist = NULL;
    romfs_nx_mref_vec mrefs = {0};
    romfs_nx_span_vec opaques = {0};
    romfs_nx_resdir *res_dirs = NULL;
    size_t nres_dirs = 0;
    uint32_t extra_root = ROMFS_NX_NO;
    uint8_t *media_types = NULL;
    uint32_t *media_counts = NULL;
    uint32_t nmedia = 0;
    romfs_nx_dir *dirs = NULL;
    romfs_nx_ent *ents = NULL;
    romfs_nx_file *files = NULL;
    uint32_t *refs = NULL;
    dm_nx_blk *blocks = NULL;
    uint32_t *checks = NULL;
    uint8_t *tree_dirs = NULL, *tree_files = NULL, *seen_d = NULL, *seen_f = NULL, *kid_dirs = NULL;
    romfs_img *m = NULL;
    int ok = 0;

    cat = (uint8_t *)malloc((size_t)cat_size);
    if (!cat) goto cleanup;
    if (!romfs_nx_pread_payload(fd, &seal, cat, (size_t)cat_size, cat_off)) { *out_is_damage = 1; goto cleanup; }
    {
        uint8_t dig[32];
        romfs_sha256(cat, (size_t)cat_size, dig);
        if (memcmp(dig, cat_sha, 32) != 0) { *out_is_damage = 1; goto cleanup; }
    }
    if (man_size < 96u || man_size > (UINT64_C(4) << 30)) goto cleanup;
    if (media_size == 0 && media_off != 0) { *out_is_damage = 1; goto cleanup; }

    // Validate tail region layout & zero padding between tail regions.
    uint64_t data_end = (uint64_t)ROMFS_NX_DATA_START;
    if (nblocks64) {
        if (data_off > archive_size || data_size > archive_size - data_off) { *out_is_damage = 1; goto cleanup; }
        data_end = data_off + data_size;
    }
    {
        uint64_t tail_off[5], tail_sz[5];
        int ntail = 0;
        if (media_size) { tail_off[ntail] = media_off; tail_sz[ntail] = media_size; ntail++; }
        tail_off[ntail] = cat_off; tail_sz[ntail] = cat_size; ntail++;
        tail_off[ntail] = man_off; tail_sz[ntail] = man_size; ntail++;
        if (nblocks64) {
            tail_off[ntail] = idx_off; tail_sz[ntail] = nblocks64 * sizeof(dm_nx_blk); ntail++;
            tail_off[ntail] = integ_off; tail_sz[ntail] = integ_size; ntail++;
        }
        uint64_t min_start = romfs_nx_align_up(data_end, 16u);
        if ((tail_off[0] & 15u) != 0 || tail_off[0] < min_start) { *out_is_damage = 1; goto cleanup; }
        uint64_t end = tail_off[0];
        for (int k = 0; k < ntail; k++) {
            uint64_t at = tail_off[k], sz = tail_sz[k];
            if (k > 0) {
                uint64_t want_at = romfs_nx_align_up(end, 16u);
                if (at != want_at) { *out_is_damage = 1; goto cleanup; }
                if (at > end && !romfs_nx_file_is_zero(fd, &seal, end, at - end)) { *out_is_damage = 1; goto cleanup; }
            }
            if (!romfs_nx_range_ok(at, sz, archive_size)) { *out_is_damage = 1; goto cleanup; }
            end = at + sz;
        }
        if (end != archive_size) { *out_is_damage = 1; goto cleanup; }
    }

    // Read & verify block index + integrity table SHA-256.
    uint64_t idx_bytes = nblocks64 * sizeof(dm_nx_blk);
    if (idx_bytes > (256u << 20) || integ_size > (256u << 20) - idx_bytes) goto cleanup;
    if (idx_bytes) {
        idx_raw = (uint8_t *)malloc((size_t)idx_bytes);
        if (!idx_raw) goto cleanup;
        if (!romfs_nx_pread_payload(fd, &seal, idx_raw, (size_t)idx_bytes, idx_off)) { *out_is_damage = 1; goto cleanup; }
    }
    if (integ_size) {
        integ_raw = (uint8_t *)malloc((size_t)integ_size);
        if (!integ_raw) goto cleanup;
        if (!romfs_nx_pread_payload(fd, &seal, integ_raw, (size_t)integ_size, integ_off)) { *out_is_damage = 1; goto cleanup; }
    }
    {
        romfs_sha256_ctx sc;
        uint8_t dig[32];
        romfs_sha256_init(&sc);
        if (idx_bytes) romfs_sha256_update(&sc, idx_raw, (size_t)idx_bytes);
        if (integ_size) romfs_sha256_update(&sc, integ_raw, (size_t)integ_size);
        romfs_sha256_final(dig, &sc);
        if (memcmp(dig, idx_sha, 32) != 0) { *out_is_damage = 1; goto cleanup; }
    }

    // ---- Catalog (NXCT) ----
    if (memcmp(cat, "NXCT", 4) != 0 || romfs_le16(cat + 4) != 1u || romfs_le16(cat + 6) != 128u ||
        romfs_le64(cat + 8) != cat_size || romfs_le32(cat + 16) != 0u || romfs_le32(cat + 44) != 0u ||
        !romfs_is_zero(cat + 112, 16)) goto cleanup;
    uint32_t napps = romfs_le32(cat + 20), nprogs = romfs_le32(cat + 24), nsnaps = romfs_le32(cat + 28);
    uint32_t nlocal = romfs_le32(cat + 32), ndeps = romfs_le32(cat + 36), nexts = romfs_le32(cat + 40);
    if (napps < 1u || napps > 4096u || nprogs > 16384u || nsnaps < 1u || nsnaps > 65536u ||
        nlocal > 16384u || ndeps > 32768u || nexts > 4096u) goto cleanup;
    uint64_t app_off = romfs_le64(cat + 48), prog_off = romfs_le64(cat + 56), snap_off = romfs_le64(cat + 64);
    uint64_t local_off = romfs_le64(cat + 72), dep_off = romfs_le64(cat + 80), ext_off = romfs_le64(cat + 88);
    uint64_t pool_off = romfs_le64(cat + 96), pool_size = romfs_le64(cat + 104);
    uint64_t ccur = 128u;
    {
        const struct { uint64_t at; uint32_t cnt; uint64_t esz; } ctabs[6] = {
            { app_off, napps, 80u }, { prog_off, nprogs, 64u }, { snap_off, nsnaps, 120u },
            { local_off, nlocal, 24u }, { dep_off, ndeps, 56u }, { ext_off, nexts, 32u }
        };
        for (int i = 0; i < 6; i++) {
            if (ctabs[i].cnt) {
                uint64_t want = romfs_nx_align_up(ccur, 8u);
                if (ctabs[i].at != want || !romfs_nx_range_ok(ctabs[i].at, (uint64_t)ctabs[i].cnt * ctabs[i].esz, cat_size)) goto cleanup;
                if (want > ccur && !romfs_is_zero(cat + ccur, (size_t)(want - ccur))) goto cleanup;
                ccur = ctabs[i].at + (uint64_t)ctabs[i].cnt * ctabs[i].esz;
            } else if (ctabs[i].at != 0) goto cleanup;
        }
        uint64_t want_pool = romfs_nx_align_up(ccur, 8u);
        if ((pool_off & 7u) != 0 || pool_off != want_pool || !romfs_nx_range_ok(pool_off, pool_size, cat_size)) goto cleanup;
        if (want_pool > ccur && !romfs_is_zero(cat + ccur, (size_t)(want_pool - ccur))) goto cleanup;
        ccur = pool_off + pool_size;
    }
    const uint8_t *pool = cat + pool_off;
    size_t pool_sz = (size_t)pool_size;

    apps = (romfs_nx_app *)calloc(napps, sizeof *apps);
    progs = nprogs ? (romfs_nx_prog *)calloc(nprogs, sizeof *progs) : NULL;
    snaps = (romfs_nx_snap *)calloc(nsnaps, sizeof *snaps);
    snap_owner = (uint32_t *)malloc(nsnaps * sizeof(uint32_t));
    prog_snap_cnt = nprogs ? (uint32_t *)calloc(nprogs, sizeof(uint32_t)) : NULL;
    app_has_hist = (uint8_t *)calloc(napps, 1);
    if (!apps || (nprogs && (!progs || !prog_snap_cnt)) || !snaps || !snap_owner || !app_has_hist) goto cleanup;

    uint32_t pcur = 0, scur = 0, lcur = 0;
    for (uint32_t i = 0; i < napps; i++) {
        const uint8_t *r = cat + app_off + (uint64_t)i * 80u;
        romfs_nx_app *a = &apps[i];
        a->id = romfs_le64(r + 0);
        a->platform = r[8]; a->flags = r[9];
        uint16_t r0 = romfs_le16(r + 10);
        a->first_prog = romfs_le32(r + 12); a->nprogs = romfs_le32(r + 16);
        a->first_snap = romfs_le32(r + 20); a->nsnaps = romfs_le32(r + 24);
        uint32_t toff = romfs_le32(r + 28), tlen = romfs_le32(r + 32);
        uint32_t poff = romfs_le32(r + 36), plen = romfs_le32(r + 40);
        uint32_t icon = romfs_le32(r + 44);
        a->first_local = romfs_le32(r + 48); a->nlocal = romfs_le32(r + 52);
        uint32_t nacp = romfs_le32(r + 56);
        uint32_t opq_first = romfs_le32(r + 60), opq_cnt = romfs_le32(r + 64);
        a->meta_snap = romfs_le32(r + 68);
        if (!a->id || a->platform > 2u || (a->flags & ~3u) != 0 || r0 != 0 || !romfs_is_zero(r + 72, 8)) goto cleanup;
        if (i > 0) {
            if (a->platform < apps[i - 1].platform ||
                (a->platform == apps[i - 1].platform && a->id <= apps[i - 1].id)) goto cleanup;
        }
        if (a->nprogs) {
            if (a->first_prog != pcur || a->nprogs > nprogs - a->first_prog) goto cleanup;
            pcur += a->nprogs;
        } else if (a->first_prog != ROMFS_NX_NO) goto cleanup;
        if (a->first_snap != scur || a->nsnaps == 0 || a->nsnaps > nsnaps - a->first_snap) goto cleanup;
        scur += a->nsnaps;
        int tp = 0, pp = 0;
        if (!romfs_nx_str_valid(pool, pool_sz, toff, tlen, 0, 4096, &tp)) goto cleanup;
        if (!romfs_nx_str_valid(pool, pool_sz, poff, plen, 0, 4096, &pp)) goto cleanup;
        if (icon != ROMFS_NX_NO && !romfs_nx_mref_push(&mrefs, icon, (uint8_t)((1u << 1) | (1u << 2)))) goto cleanup;
        if (nacp != ROMFS_NX_NO && !romfs_nx_mref_push(&mrefs, nacp, (uint8_t)(1u << 4))) goto cleanup;
        if (a->first_local != lcur || a->nlocal > nlocal - a->first_local) goto cleanup;
        lcur += a->nlocal;
        int has_meta = tp || pp || icon != ROMFS_NX_NO || nacp != ROMFS_NX_NO || a->nlocal != 0 || opq_cnt != 0;
        if (a->meta_snap == ROMFS_NX_NO) {
            if (has_meta) goto cleanup;
        } else {
            if (a->meta_snap < a->first_snap || a->meta_snap >= a->first_snap + a->nsnaps || !has_meta) goto cleanup;
        }
        if (opq_cnt) {
            if (opq_cnt > 65535u || opq_first > 65535u - opq_cnt) goto cleanup;
            for (uint32_t j = 0; j < opq_cnt; j++) {
                if (!romfs_nx_mref_push(&mrefs, opq_first + j, (uint8_t)(1u << 5))) goto cleanup;
            }
            if (!romfs_nx_span_push(&opaques, opq_first, opq_first + opq_cnt)) goto cleanup;
        } else if (opq_first != 0 && opq_first != ROMFS_NX_NO) goto cleanup;
        for (uint32_t s = a->first_snap; s < a->first_snap + a->nsnaps; s++) snap_owner[s] = i;
    }
    if (pcur != nprogs || scur != nsnaps || lcur != nlocal) goto cleanup;

    for (uint32_t i = 0; i < nsnaps; i++) {
        const uint8_t *r = cat + snap_off + (uint64_t)i * 120u;
        romfs_nx_snap *s = &snaps[i];
        s->prog = romfs_le32(r + 0);
        s->type = r[4]; s->flags = r[5];
        if (romfs_le16(r + 6) != 0) goto cleanup;
        s->version = romfs_le32(r + 8);
        s->root = romfs_le32(r + 12);
        s->logical_size = romfs_le64(r + 16);
        uint32_t dv_off = romfs_le32(r + 24), dv_len = romfs_le32(r + 28);
        memcpy(s->content_id, r + 32, 16);
        s->first_dep = romfs_le32(r + 48); s->ndeps = romfs_le32(r + 52);
        memcpy(s->identity, r + 56, 32);
        memcpy(s->build_id, r + 88, 32);
        s->app_idx = snap_owner[i];
        s->romfs_dir = ROMFS_NX_NO;
        if (!romfs_nx_str_valid(pool, pool_sz, dv_off, dv_len, 0, 256, NULL)) goto cleanup;
        if (s->prog != ROMFS_NX_NO && s->prog < nprogs) prog_snap_cnt[s->prog]++;
    }

    for (uint32_t i = 0; i < nprogs; i++) {
        const uint8_t *r = cat + prog_off + (uint64_t)i * 64u;
        romfs_nx_prog *p = &progs[i];
        p->id = romfs_le64(r + 0);
        p->app = romfs_le32(r + 8);
        p->kind = r[12]; p->flags = r[13];
        uint16_t r0 = romfs_le16(r + 14);
        p->first_snap = romfs_le32(r + 32); p->nsnaps = romfs_le32(r + 36);
        p->npdm = romfs_le32(r + 40);
        uint32_t r1 = romfs_le32(r + 44);
        if (!p->id || p->app >= napps || p->kind > 2u || (p->flags & ~1u) != 0 || r0 != 0 || r1 != 0 ||
            !romfs_is_zero(r + 48, 16)) goto cleanup;
        int cid_nz = !romfs_is_zero(r + 16, 16);
        if (((p->flags & 1u) != 0) != cid_nz) goto cleanup;
        if (i > 0) {
            if (p->app < progs[i - 1].app || (p->app == progs[i - 1].app && p->id <= progs[i - 1].id)) goto cleanup;
        }
        if (p->nsnaps == 0 || p->first_snap > nsnaps || p->nsnaps > nsnaps - p->first_snap) goto cleanup;
        if (prog_snap_cnt[i] != p->nsnaps) goto cleanup;
        for (uint32_t si = p->first_snap; si < p->first_snap + p->nsnaps; si++) {
            if (snaps[si].prog != i) goto cleanup;
        }
        if (p->npdm != ROMFS_NX_NO) {
            if (p->nsnaps != 1u) goto cleanup;
            if (!romfs_nx_mref_push(&mrefs, p->npdm, (uint8_t)(1u << 3))) goto cleanup;
        }
    }

    for (uint32_t ai = 0; ai < napps; ai++) {
        const romfs_nx_app *a = &apps[ai];
        for (uint32_t pi = a->first_prog; pi < a->first_prog + a->nprogs; pi++) {
            if (progs[pi].app != ai) goto cleanup;
        }
        int dlc_seen = 0;
        int64_t last_prog = -1;
        for (uint32_t si = a->first_snap; si < a->first_snap + a->nsnaps; si++) {
            const romfs_nx_snap *s = &snaps[si];
            if (s->prog == ROMFS_NX_NO) {
                if (s->type != 2u) goto cleanup;
                dlc_seen = 1;
            } else {
                if (dlc_seen || a->nprogs == 0 || s->prog < a->first_prog || s->prog >= a->first_prog + a->nprogs ||
                    (int64_t)s->prog < last_prog) goto cleanup;
                last_prog = (int64_t)s->prog;
            }
        }
        const uint8_t *prev_lang = NULL;
        size_t prev_llen = 0;
        for (uint32_t li = a->first_local; li < a->first_local + a->nlocal; li++) {
            if (!romfs_nx_check_localized(pool, pool_sz, cat + local_off + (uint64_t)li * 24u,
                                          &prev_lang, &prev_llen, &mrefs)) goto cleanup;
        }
        if (a->meta_snap != ROMFS_NX_NO && snaps[a->meta_snap].type == 2u) goto cleanup;
    }

    // Validate snapshot records, sort order, unique nonzero identities, and dependency ranges.
    {
        uint32_t dcur = 0;
        uint8_t *ids_sorted = (uint8_t *)malloc((size_t)nsnaps * 32u);
        if (!ids_sorted) goto cleanup;
        for (uint32_t i = 0; i < nsnaps; i++) {
            const romfs_nx_snap *s = &snaps[i];
            if ((s->flags & 2u) != 0) {
                if (s->type != 2u || s->prog != ROMFS_NX_NO ||
                    romfs_is_zero(s->content_id, 8) || !romfs_is_zero(s->content_id + 8, 8)) {
                    free(ids_sorted); goto cleanup;
                }
            }
            int bid_nz = !romfs_is_zero(s->build_id, 32);
            if (s->type > 4u || (s->flags & ~3u) != 0 ||
                (s->prog == ROMFS_NX_NO && s->type != 2u) ||
                (s->prog != ROMFS_NX_NO && s->prog >= nprogs) ||
                (((s->flags & 1u) != 0) != bid_nz) ||
                romfs_is_zero(s->identity, 32)) {
                free(ids_sorted); goto cleanup;
            }
            memcpy(ids_sorted + (size_t)i * 32u, s->identity, 32);
            if (i > 0) {
                const romfs_nx_snap *p = &snaps[i - 1];
                uint32_t sp = s->prog == ROMFS_NX_NO ? nprogs : s->prog;
                uint32_t pp = p->prog == ROMFS_NX_NO ? nprogs : p->prog;
                int cmp = 0;
                if (s->app_idx != p->app_idx) cmp = s->app_idx > p->app_idx ? 1 : -1;
                else if (sp != pp) cmp = sp > pp ? 1 : -1;
                else if (s->type != p->type) cmp = s->type > p->type ? 1 : -1;
                else if (s->version != p->version) cmp = s->version > p->version ? 1 : -1;
                else if ((cmp = memcmp(s->content_id, p->content_id, 16)) == 0) cmp = memcmp(s->build_id, p->build_id, 32);
                if (cmp <= 0) { free(ids_sorted); goto cleanup; }
            }
            if (s->first_dep != dcur || s->ndeps > ndeps - s->first_dep) { free(ids_sorted); goto cleanup; }
            dcur += s->ndeps;
        }
        qsort(ids_sorted, nsnaps, 32u, romfs_nx_id32_cmp);
        for (uint32_t i = 1; i < nsnaps; i++) {
            if (memcmp(ids_sorted + (size_t)(i - 1u) * 32u, ids_sorted + (size_t)i * 32u, 32) == 0) {
                free(ids_sorted); goto cleanup;
            }
        }
        free(ids_sorted);
        if (dcur != ndeps) goto cleanup;
    }

    for (uint32_t i = 0; i < ndeps; i++) {
        const uint8_t *r = cat + dep_off + (uint64_t)i * 56u;
        uint8_t kind = r[0], flags = r[1];
        uint16_t r0 = romfs_le16(r + 2);
        uint32_t r1 = romfs_le32(r + 52);
        if (kind < 1u || kind > 3u || (flags & ~1u) != 0 || r0 != 0 || r1 != 0 || romfs_is_zero(r + 20, 32)) goto cleanup;
        int cid_nz = !romfs_is_zero(r + 4, 16);
        if (((flags & 1u) != 0) != cid_nz) goto cleanup;
    }

    // Validate Catalog extensions.
    {
        uint32_t prev_tid = 0, prev_oidx = 0;
        uint16_t prev_okind = 0;
        int has_prev = 0;
        for (uint32_t e = 0; e < nexts; e++) {
            const uint8_t *r = cat + ext_off + (uint64_t)e * 32u;
            uint32_t tid = romfs_le32(r + 0), flags = romfs_le32(r + 4);
            uint16_t okind = romfs_le16(r + 8), r0 = romfs_le16(r + 10);
            uint32_t oidx = romfs_le32(r + 12);
            uint64_t p_off = romfs_le64(r + 16), p_size = romfs_le64(r + 24);
            if ((flags & ~1u) != 0 || okind > 3u || r0 != 0) goto cleanup;
            if ((okind == 0 && oidx != ROMFS_NX_NO) || (okind == 1 && oidx >= napps) ||
                (okind == 2 && oidx >= nprogs) || (okind == 3 && oidx >= nsnaps)) goto cleanup;
            if (has_prev) {
                int cmp = 0;
                if (tid != prev_tid) cmp = tid > prev_tid ? 1 : -1;
                else if (okind != prev_okind) cmp = okind > prev_okind ? 1 : -1;
                else if (oidx != prev_oidx) cmp = oidx > prev_oidx ? 1 : -1;
                if (cmp <= 0) goto cleanup;
            }
            prev_tid = tid; prev_okind = okind; prev_oidx = oidx; has_prev = 1;
            if (!romfs_nx_range_ok(p_off, p_size, cat_size) || p_off < pool_off + pool_size) goto cleanup;
            uint64_t want = romfs_nx_align_up(ccur, 8u);
            if (want > cat_size || (want > ccur && !romfs_is_zero(cat + ccur, (size_t)(want - ccur)))) goto cleanup;
            if (p_off != want) goto cleanup;
            ccur = p_off + p_size;
            const uint8_t *pay = cat + p_off;

            if ((tid == ROMFS_NX_EXT_FIRMWARE || tid == ROMFS_NX_EXT_LANGUAGES || tid == ROMFS_NX_EXT_REGIONS) &&
                (okind != 1u || apps[oidx].meta_snap == ROMFS_NX_NO)) goto cleanup;

            if (tid == ROMFS_NX_EXT_FIRMWARE) {
                if (p_size != 4u) goto cleanup;
            } else if (tid == ROMFS_NX_EXT_LANGUAGES) {
                if (p_size < 3u) goto cleanup;
                uint16_t cnt = romfs_le16(pay);
                if (cnt < 1u || cnt > 64u) goto cleanup;
                size_t pos = 2u;
                const uint8_t *pl = NULL; size_t pln = 0;
                for (uint16_t j = 0; j < cnt; j++) {
                    if (pos >= p_size) goto cleanup;
                    uint8_t ln = pay[pos++];
                    if (ln < 1u || ln > 63u || (uint64_t)ln > p_size - pos) goto cleanup;
                    if (!romfs_nx_valid_bcp47(pay + pos, ln)) goto cleanup;
                    if (pl) {
                        size_t mm = pln < ln ? pln : ln;
                        int c = memcmp(pl, pay + pos, mm);
                        if (c > 0 || (c == 0 && pln >= ln)) goto cleanup;
                    }
                    pl = pay + pos; pln = ln; pos += ln;
                }
                if (pos != p_size) goto cleanup;
            } else if (tid == ROMFS_NX_EXT_REGIONS) {
                if (p_size < 4u) goto cleanup;
                uint16_t cnt = romfs_le16(pay);
                if (cnt < 1u || cnt > 249u || p_size != 2u + 2u * (uint64_t)cnt) goto cleanup;
                for (uint16_t j = 0; j < cnt; j++) {
                    const uint8_t *rc = pay + 2u + 2u * j;
                    if (rc[0] < 'A' || rc[0] > 'Z' || rc[1] < 'A' || rc[1] > 'Z') goto cleanup;
                    if (j > 0 && memcmp(rc - 2, rc, 2) >= 0) goto cleanup;
                }
            } else if (tid == ROMFS_NX_EXT_HISTORY) {
                if (okind != 1u || flags != 1u || p_size < 24u) goto cleanup;
                const romfs_nx_app *a = &apps[oidx];
                uint32_t nrec = romfs_le32(pay + 8), nloc = romfs_le32(pay + 12), nopq = romfs_le32(pay + 16), rr = romfs_le32(pay + 20);
                if (memcmp(pay, "NXSM", 4) != 0 || romfs_le16(pay + 4) != 1u || romfs_le16(pay + 6) != 24u || rr != 0 ||
                    nrec == 0 || a->meta_snap == ROMFS_NX_NO || a->nsnaps < 2u || nrec > a->nsnaps - 1u || nloc > 16384u) goto cleanup;
                uint64_t expect_sz = 24u + (uint64_t)nrec * 48u + (uint64_t)nloc * 24u + (uint64_t)nopq * 4u;
                if (p_size != expect_sz) goto cleanup;
                uint64_t lbase = 24u + (uint64_t)nrec * 48u;
                uint64_t obase = lbase + (uint64_t)nloc * 24u;
                uint32_t hlcur = 0, hocur = 0;
                int64_t prior_si = -1;
                for (uint32_t ri = 0; ri < nrec; ri++) {
                    const uint8_t *hr = pay + 24u + (uint64_t)ri * 48u;
                    uint32_t si = romfs_le32(hr + 0), toff = romfs_le32(hr + 4), tlen = romfs_le32(hr + 8);
                    uint32_t poff = romfs_le32(hr + 12), plen = romfs_le32(hr + 16);
                    uint32_t icon = romfs_le32(hr + 20), nacp = romfs_le32(hr + 24);
                    uint32_t fl = romfs_le32(hr + 28), nl = romfs_le32(hr + 32);
                    uint32_t fo = romfs_le32(hr + 36), no = romfs_le32(hr + 40), hrr = romfs_le32(hr + 44);
                    if (hrr != 0 || si < a->first_snap || si >= a->first_snap + a->nsnaps || si == a->meta_snap ||
                        (int64_t)si <= prior_si || snap_owner[si] != oidx ||
                        fl != hlcur || nl > nloc - hlcur || fo != hocur || no > nopq - hocur) goto cleanup;
                    int tp = 0, pp = 0;
                    if (!romfs_nx_str_valid(pool, pool_sz, toff, tlen, 0, 4096, &tp)) goto cleanup;
                    if (!romfs_nx_str_valid(pool, pool_sz, poff, plen, 0, 4096, &pp)) goto cleanup;
                    if (!tp && !pp && icon == ROMFS_NX_NO && nacp == ROMFS_NX_NO && nl == 0 && no == 0) goto cleanup;
                    if (icon != ROMFS_NX_NO && !romfs_nx_mref_push(&mrefs, icon, (uint8_t)((1u << 1) | (1u << 2)))) goto cleanup;
                    if (nacp != ROMFS_NX_NO && !romfs_nx_mref_push(&mrefs, nacp, (uint8_t)(1u << 4))) goto cleanup;
                    const uint8_t *pl = NULL; size_t pln = 0;
                    for (uint32_t li = fl; li < fl + nl; li++) {
                        if (!romfs_nx_check_localized(pool, pool_sz, pay + lbase + (uint64_t)li * 24u, &pl, &pln, &mrefs)) goto cleanup;
                    }
                    for (uint32_t oi = fo; oi < fo + no; oi++) {
                        uint32_t om = romfs_le32(pay + obase + (uint64_t)oi * 4u);
                        if (!romfs_nx_mref_push(&mrefs, om, (uint8_t)(1u << 5))) goto cleanup;
                    }
                    prior_si = (int64_t)si; hlcur += nl; hocur += no;
                }
                if (hlcur != nloc || hocur != nopq) goto cleanup;
                app_has_hist[oidx] = 1;
            } else if (tid == ROMFS_NX_EXT_NATIVE) {
                if (okind != 1u || flags != 1u || p_size < 16u) goto cleanup;
                const romfs_nx_app *a = &apps[oidx];
                uint32_t cnt = romfs_le32(pay + 8), rr = romfs_le32(pay + 12);
                if (memcmp(pay, "NXNM", 4) != 0 || romfs_le16(pay + 4) != 1u || romfs_le16(pay + 6) != 16u ||
                    rr != 0 || cnt == 0 || cnt > a->nsnaps || p_size != 16u + 16u * (uint64_t)cnt) goto cleanup;
                int64_t prior_si = -1;
                for (uint32_t ni = 0; ni < cnt; ni++) {
                    const uint8_t *nr = pay + 16u + (uint64_t)ni * 16u;
                    uint32_t si = romfs_le32(nr + 0), npdm = romfs_le32(nr + 4), fw = romfs_le32(nr + 8), nf = romfs_le32(nr + 12);
                    if (si >= nsnaps || snap_owner[si] != oidx || (int64_t)si <= prior_si ||
                        (nf & ~1u) != 0 || (!(nf & 1u) && fw != 0) || (npdm == ROMFS_NX_NO && !(nf & 1u))) goto cleanup;
                    if (npdm != ROMFS_NX_NO) {
                        uint32_t sp = snaps[si].prog;
                        if (sp == ROMFS_NX_NO || progs[sp].npdm != ROMFS_NX_NO) goto cleanup;
                        if (!romfs_nx_mref_push(&mrefs, npdm, (uint8_t)(1u << 3))) goto cleanup;
                    }
                    prior_si = (int64_t)si;
                }
            } else if (tid == ROMFS_NX_EXT_RESOURCES) {
                if (okind != 1u || flags != 1u || p_size < 16u) goto cleanup;
                uint32_t cnt = romfs_le32(pay + 8), rr = romfs_le32(pay + 12);
                if (memcmp(pay, "NXSR", 4) != 0 || romfs_le16(pay + 4) != 1u || romfs_le16(pay + 6) != 16u ||
                    rr != 0 || cnt < 1u || cnt > 4096u || p_size != 16u + 8u * (uint64_t)cnt) goto cleanup;
                if (nres_dirs + cnt > 4096u) goto cleanup;
                romfs_nx_resdir *nr = (romfs_nx_resdir *)realloc(res_dirs, (nres_dirs + cnt) * sizeof *nr);
                if (!nr) goto cleanup;
                res_dirs = nr;
                uint32_t pr_k = 0, pr_r = 0;
                for (uint32_t ri = 0; ri < cnt; ri++) {
                    uint32_t rk = romfs_le32(pay + 16u + (uint64_t)ri * 8u);
                    uint32_t rd = romfs_le32(pay + 20u + (uint64_t)ri * 8u);
                    if (rk > 1u) goto cleanup;
                    if (ri > 0 && (rk < pr_k || (rk == pr_k && rd <= pr_r))) goto cleanup;
                    pr_k = rk; pr_r = rd;
                    res_dirs[nres_dirs++] = (romfs_nx_resdir){ rk, rd };
                }
            } else if (tid == ROMFS_NX_EXT_RECIPES) {
                if (okind != 1u || flags != 0 || p_size < 16u) goto cleanup;
                uint32_t cnt = romfs_le32(pay + 8), rr = romfs_le32(pay + 12);
                if (memcmp(pay, "NXRC", 4) != 0 || romfs_le16(pay + 4) != 1u || romfs_le16(pay + 6) != 16u ||
                    rr != 0 || cnt < 1u || cnt > 4096u) goto cleanup;
                uint64_t rat = 16u;
                uint8_t prev_sha[32] = {0};
                int has_ps = 0;
                for (uint32_t ri = 0; ri < cnt; ri++) {
                    if (rat + 8u > p_size) goto cleanup;
                    uint64_t ln = romfs_le64(pay + rat);
                    if (ln < 104u || ln > p_size - (rat + 8u)) goto cleanup;
                    const uint8_t *rec = pay + rat + 8u;
                    uint8_t dig[32];
                    if (memcmp(rec, "NXRECIPE", 8) != 0) goto cleanup;
                    romfs_sha256(rec, (size_t)(ln - 32u), dig);
                    if (memcmp(dig, rec + ln - 32u, 32) != 0) goto cleanup;
                    if (has_ps && memcmp(rec + ln - 32u, prev_sha, 32) <= 0) goto cleanup;
                    memcpy(prev_sha, rec + ln - 32u, 32); has_ps = 1;
                    uint64_t rend = rat + 8u + ln;
                    uint64_t rnext = romfs_nx_align_up(rend, 8u);
                    if (rnext > p_size || (rnext > rend && !romfs_is_zero(pay + rend, (size_t)(rnext - rend)))) goto cleanup;
                    rat = rnext;
                }
                if (rat != p_size) goto cleanup;
            } else if (tid == ROMFS_NX_EXT_EXTRA) {
                if (okind != 0 || flags != 0 || p_size != 16u) goto cleanup;
                if (memcmp(pay, "NXEX", 4) != 0 || romfs_le16(pay + 4) != 1u || romfs_le16(pay + 6) != 16u ||
                    romfs_le32(pay + 12) != 0) goto cleanup;
                extra_root = romfs_le32(pay + 8);
            } else if (flags & 1u) {
                goto cleanup;   // unknown required extension
            }
        }
        if ((minor == 3u) != (nres_dirs > 0)) goto cleanup;
        if (ccur != cat_size) goto cleanup;
        for (uint32_t ai = 0; ai < napps; ai++) {
            if (app_has_hist[ai] && apps[ai].meta_snap == ROMFS_NX_NO) goto cleanup;
        }
    }

    // ---- Media (NXMD) ----
    if (media_size) {
        if ((media_off & 15u) != 0 || media_size < 32u || media_size > (UINT64_C(4) << 30)) { *out_is_damage = 1; goto cleanup; }
        uint8_t mh[32];
        if (!romfs_nx_pread_payload(fd, &seal, mh, 32, media_off)) { *out_is_damage = 1; goto cleanup; }
        uint32_t mn = romfs_le32(mh + 16), rec_off = romfs_le32(mh + 24), pay_off = romfs_le32(mh + 28);
        if (memcmp(mh, "NXMD", 4) != 0 || romfs_le16(mh + 4) != 1u || romfs_le16(mh + 6) != 32u ||
            romfs_le64(mh + 8) != media_size || romfs_le16(mh + 20) != 64u || romfs_le16(mh + 22) != 0u ||
            rec_off != 32u || mn < 1u || mn > 65535u ||
            pay_off != (uint32_t)romfs_nx_align_up(32u + (uint64_t)mn * 64u, 16u)) { *out_is_damage = 1; goto cleanup; }
        if (!romfs_nx_range_ok(32u, (uint64_t)mn * 64u, media_size)) { *out_is_damage = 1; goto cleanup; }
        if (pay_off > 32u + mn * 64u && !romfs_nx_file_is_zero(fd, &seal, media_off + 32u + (uint64_t)mn * 64u, pay_off - (32u + mn * 64u))) {
            *out_is_damage = 1; goto cleanup;
        }
        uint8_t *mrecs = (uint8_t *)malloc((size_t)mn * 64u);
        media_types = (uint8_t *)calloc(mn, 1);
        media_counts = (uint32_t *)calloc(mn, sizeof(uint32_t));
        if (!mrecs || !media_types || !media_counts) { free(mrecs); goto cleanup; }
        if (!romfs_nx_pread_payload(fd, &seal, mrecs, (size_t)mn * 64u, media_off + 32u)) { free(mrecs); *out_is_damage = 1; goto cleanup; }
        uint64_t mcur = pay_off;
        for (uint32_t i = 0; i < mn; i++) {
            const uint8_t *mr = mrecs + (size_t)i * 64u;
            uint16_t mtype = romfs_le16(mr + 0);
            uint8_t codec = mr[2], flags = mr[3];
            uint64_t stored = romfs_le64(mr + 4), logical = romfs_le64(mr + 12), doff = romfs_le64(mr + 20);
            uint32_t rr = romfs_le32(mr + 60);
            if (mtype < 1u || mtype > 5u || codec != 0 || flags != 0 || rr != 0) { free(mrecs); *out_is_damage = 1; goto cleanup; }
            if (stored == 0 || stored > (64u << 20) || logical != stored || (doff & 15u) != 0) { free(mrecs); goto cleanup; }
            uint64_t want = romfs_nx_align_up(mcur, 16u);
            if (doff != want || !romfs_nx_range_ok(doff, stored, media_size)) { free(mrecs); *out_is_damage = 1; goto cleanup; }
            if (doff > mcur && !romfs_nx_file_is_zero(fd, &seal, media_off + mcur, doff - mcur)) { free(mrecs); *out_is_damage = 1; goto cleanup; }
            media_types[i] = (uint8_t)mtype;
            mcur = doff + stored;
        }
        free(mrecs);
        if (mcur != media_size) { *out_is_damage = 1; goto cleanup; }
        nmedia = mn;
    }
    for (size_t i = 0; i < mrefs.n; i++) {
        uint32_t mi = mrefs.v[i].idx;
        if (mi >= nmedia || ((1u << media_types[mi]) & mrefs.v[i].mask) == 0) goto cleanup;
        media_counts[mi]++;
    }
    for (uint32_t i = 0; i < nmedia; i++) {
        if (media_counts[i] == 0) goto cleanup;
        if (media_types[i] != 1u && media_types[i] != 2u && media_counts[i] != 1u) goto cleanup;
    }
    if (opaques.n > 1u) {
        qsort(opaques.v, opaques.n, sizeof *opaques.v, romfs_nx_span_cmp);
        for (size_t i = 1; i < opaques.n; i++) {
            if (opaques.v[i].lo < opaques.v[i - 1].hi) goto cleanup;
        }
    }

    // ---- Manifest (NXMF) ----
    if (man_size > (256u << 20)) goto cleanup;
    man = (uint8_t *)malloc((size_t)man_size);
    if (!man) goto cleanup;
    if (!romfs_nx_pread_payload(fd, &seal, man, (size_t)man_size, man_off)) { *out_is_damage = 1; goto cleanup; }
    {
        uint8_t dig[32];
        romfs_sha256(man, (size_t)man_size, dig);
        if (memcmp(dig, man_sha, 32) != 0) { *out_is_damage = 1; goto cleanup; }
    }
    if (memcmp(man, "NXMF", 4) != 0 || romfs_le16(man + 4) != 1u || romfs_le16(man + 6) != 96u ||
        romfs_le64(man + 8) != man_size || !romfs_is_zero(man + 80, 16)) goto cleanup;
    uint32_t ndirs = romfs_le32(man + 16), nfiles = romfs_le32(man + 20);
    uint32_t nents = romfs_le32(man + 24), nrefs = romfs_le32(man + 28);
    uint64_t dir_off = romfs_le64(man + 32), file_off = romfs_le64(man + 40);
    uint64_t ent_off = romfs_le64(man + 48), ref_off = romfs_le64(man + 56);
    uint64_t path_off = romfs_le64(man + 64), path_size = romfs_le64(man + 72);
    if (ndirs < 1u || ndirs > (1u << 20) || nfiles > (1u << 21) || nents > (1u << 22) ||
        nrefs > (1u << 24) || path_size > (UINT64_C(2) << 30)) goto cleanup;
    {
        uint64_t mcur = 96u;
        const struct { uint64_t at; uint32_t cnt; uint64_t esz, aln; } mtabs[4] = {
            { dir_off, ndirs, 16u, 8u }, { file_off, nfiles, 64u, 8u },
            { ent_off, nents, 24u, 8u }, { ref_off, nrefs, 4u, 4u }
        };
        for (int i = 0; i < 4; i++) {
            if (mtabs[i].cnt) {
                uint64_t want = romfs_nx_align_up(mcur, mtabs[i].aln);
                if (mtabs[i].at != want || !romfs_nx_range_ok(mtabs[i].at, (uint64_t)mtabs[i].cnt * mtabs[i].esz, man_size)) goto cleanup;
                if (want > mcur && !romfs_is_zero(man + mcur, (size_t)(want - mcur))) goto cleanup;
                mcur = mtabs[i].at + (uint64_t)mtabs[i].cnt * mtabs[i].esz;
            } else if (mtabs[i].at != 0) goto cleanup;
        }
        uint64_t want_path = romfs_nx_align_up(mcur, 8u);
        if (path_off != want_path || !romfs_nx_range_ok(path_off, path_size, man_size)) goto cleanup;
        if (want_path > mcur && !romfs_is_zero(man + mcur, (size_t)(want_path - mcur))) goto cleanup;
        if (path_off + path_size != man_size) goto cleanup;
    }

    dirs = (romfs_nx_dir *)malloc(ndirs * sizeof *dirs);
    ents = nents ? (romfs_nx_ent *)malloc(nents * sizeof *ents) : NULL;
    files = nfiles ? (romfs_nx_file *)malloc(nfiles * sizeof *files) : NULL;
    refs = nrefs ? (uint32_t *)malloc(nrefs * sizeof(uint32_t)) : NULL;
    kid_dirs = (uint8_t *)calloc(ndirs, 1);
    if (!dirs || (nents && !ents) || (nfiles && !files) || (nrefs && !refs) || !kid_dirs) goto cleanup;

    {
        uint32_t ecur = 0;
        uint64_t pool_end = path_off + path_size;
        for (uint32_t d = 0; d < ndirs; d++) {
            const uint8_t *dr = man + dir_off + (uint64_t)d * 16u;
            uint32_t first = romfs_le32(dr + 0), cnt = romfs_le32(dr + 4);
            if (first != ecur || cnt > nents - first || romfs_le32(dr + 8) != 0 || romfs_le32(dr + 12) != 0) goto cleanup;
            dirs[d] = (romfs_nx_dir){ first, cnt };
            const uint8_t *prev_n = NULL;
            uint32_t prev_l = 0;
            for (uint32_t e = first; e < first + cnt; e++) {
                const uint8_t *er = man + ent_off + (uint64_t)e * 24u;
                uint64_t n_off = romfs_le64(er + 0);
                uint32_t n_len = romfs_le32(er + 8), target = romfs_le32(er + 12);
                uint8_t kind = er[16], eflags = er[17];
                if ((kind != 1u && kind != 2u) || eflags != 0 || romfs_le16(er + 18) != 0 || romfs_le32(er + 20) != 0 ||
                    n_len < 1u || n_len > 4096u || n_off < path_off || n_off > pool_end || n_len > pool_end - n_off) goto cleanup;
                const uint8_t *nm = man + n_off;
                if (!romfs_utf8_valid(nm, n_len, 0)) goto cleanup;
                if (memchr(nm, '/', n_len) || memchr(nm, '\\', n_len) ||
                    (n_len == 1u && nm[0] == '.') || (n_len == 2u && nm[0] == '.' && nm[1] == '.')) goto cleanup;
                if (prev_n) {
                    uint32_t mm = prev_l < n_len ? prev_l : n_len;
                    int c = memcmp(prev_n, nm, mm);
                    if (c > 0 || (c == 0 && prev_l >= n_len)) goto cleanup;
                }
                prev_n = nm; prev_l = n_len;
                if (kind == 1u) {
                    if (target >= ndirs) goto cleanup;
                    kid_dirs[target] = 1;
                } else {
                    if (target >= nfiles) goto cleanup;
                }
                ents[e] = (romfs_nx_ent){ n_off, n_len, target, (uint8_t)(kind == 1u) };
            }
            ecur += cnt;
        }
        if (ecur != nents) goto cleanup;
    }

    if (nrefs) memcpy(refs, man + ref_off, (size_t)nrefs * sizeof(uint32_t));
    {
        uint32_t rcur = 0;
        for (uint32_t i = 0; i < nfiles; i++) {
            const uint8_t *fr = man + file_off + (uint64_t)i * 64u;
            uint64_t fsz = romfs_le64(fr + 0);
            uint32_t first = romfs_le32(fr + 8), cnt = romfs_le32(fr + 12);
            uint8_t log2 = fr[16], fflags = fr[17];
            uint16_t r0 = romfs_le16(fr + 18);
            if (fsz > (uint64_t)INT64_MAX || log2 < 16u || log2 > 20u || fflags != 0 || r0 != 0 || !romfs_is_zero(fr + 52, 12)) goto cleanup;
            uint64_t expect_cnt = fsz ? (((fsz - 1u) >> log2) + 1u) : 0u;
            if ((uint64_t)cnt != expect_cnt || first != rcur || cnt > nrefs - first) goto cleanup;
            for (uint32_t k = 0; k < cnt; k++) {
                if ((uint64_t)refs[first + k] >= nblocks64) goto cleanup;
            }
            rcur += cnt;
            files[i].size = fsz; files[i].first_ref = first; files[i].count = cnt; files[i].log2 = log2;
            memcpy(files[i].sha256, fr + 20, 32);
        }
        if (rcur != nrefs) goto cleanup;
    }

    // ---- Blocks & Integrity Table ----
    uint32_t nblocks = (uint32_t)nblocks64;
    uint32_t nchecks = (uint32_t)(integ_size / 4u);
    if (nblocks) {
        blocks = (dm_nx_blk *)malloc((size_t)nblocks * sizeof(dm_nx_blk));
        if (!blocks) goto cleanup;
        memcpy(blocks, idx_raw, (size_t)nblocks * sizeof(dm_nx_blk));
        uint64_t last = data_off;
        uint64_t chk = 0;
        for (uint32_t i = 0; i < nblocks; i++) {
            dm_nx_blk b = blocks[i];
            if (b.flags != 0 || b.r0 != 0 || b.codec > 1u ||
                b.logical_size < 1u || b.logical_size > (uint32_t)ROMFS_NX_BLK_MAX ||
                b.stored_size < 1u || b.stored_size > (uint32_t)ROMFS_NX_STORED_MAX) goto cleanup;
            if ((uint64_t)b.first_check != chk) goto cleanup;
            chk += ((uint64_t)b.logical_size + (uint64_t)ROMFS_NX_CHECK_SIZE - 1u) >> 14;
            if (chk > (uint64_t)nchecks) goto cleanup;
            uint64_t want = romfs_nx_align_up(last, 16u);
            if ((b.data_off & 15u) != 0 || b.data_off < want || !romfs_nx_range_ok(b.data_off, b.stored_size, data_end)) goto cleanup;
            if (b.codec == 0 && b.stored_size != b.logical_size) goto cleanup;
            last = b.data_off + b.stored_size;
        }
        if (last != data_end || chk != (uint64_t)nchecks) goto cleanup;
    }
    if (nchecks) {
        checks = (uint32_t *)malloc((size_t)nchecks * sizeof(uint32_t));
        if (!checks) goto cleanup;
        memcpy(checks, integ_raw, (size_t)nchecks * sizeof(uint32_t));
    }
    for (uint32_t i = 0; i < nfiles; i++) {
        uint64_t chunk = UINT64_C(1) << files[i].log2;
        for (uint32_t k = 0; k < files[i].count; k++) {
            uint64_t rem = files[i].size - (uint64_t)k * chunk;
            uint32_t expect_len = rem < chunk ? (uint32_t)rem : (uint32_t)chunk;
            if (blocks[refs[files[i].first_ref + k]].logical_size != expect_len) goto cleanup;
        }
    }

    // ---- Source Resources (0.3) ----
    if (nres_dirs) {
        uint8_t *res_seen = (uint8_t *)calloc(ndirs, 1);
        uint8_t *f_seen = nfiles ? (uint8_t *)calloc(nfiles, 1) : NULL;
        if (!res_seen || (nfiles && !f_seen)) { free(res_seen); free(f_seen); goto cleanup; }
        for (size_t i = 0; i < nres_dirs; i++) {
            uint32_t r = res_dirs[i].root;
            if (r >= ndirs || res_seen[r] || kid_dirs[r]) { free(res_seen); free(f_seen); goto cleanup; }
            for (uint32_t si = 0; si < nsnaps; si++) {
                if (snaps[si].root == r) { free(res_seen); free(f_seen); goto cleanup; }
            }
            res_seen[r] = 1;
            if (dirs[r].count == 0) { free(res_seen); free(f_seen); goto cleanup; }
            for (uint32_t e = dirs[r].first; e < dirs[r].first + dirs[r].count; e++) {
                if (ents[e].is_dir || f_seen[ents[e].target]) { free(res_seen); free(f_seen); goto cleanup; }
                f_seen[ents[e].target] = 1;
            }
            for (uint32_t e = dirs[r].first; e < dirs[r].first + dirs[r].count; e++) f_seen[ents[e].target] = 0;
            if (res_dirs[i].kind == 1u) {
                const romfs_nx_ent *e0 = &ents[dirs[r].first];
                if (dirs[r].count != 1u || e0->n_len != 14u || memcmp(man + e0->n_off, "partition.hfs0", 14) != 0) {
                    free(res_seen); free(f_seen); goto cleanup;
                }
            }
        }
        free(res_seen); free(f_seen);
    }

    // ---- Snapshot Trees & Identities ----
    tree_dirs = (uint8_t *)calloc(ndirs, 1);
    tree_files = nfiles ? (uint8_t *)calloc(nfiles, 1) : NULL;
    seen_d = (uint8_t *)calloc(ndirs, 1);
    seen_f = nfiles ? (uint8_t *)calloc(nfiles, 1) : NULL;
    if (!tree_dirs || (nfiles && !tree_files) || !seen_d || (nfiles && !seen_f)) goto cleanup;

    {
        uint64_t total_visits = 0, total_pbytes = 0;
        typedef struct { uint32_t dir, pre_off, pre_len, depth; } dfs_item;
        for (uint32_t si = 0; si < nsnaps; si++) {
            romfs_nx_snap *s = &snaps[si];
            if (s->root >= ndirs) goto cleanup;
            size_t node_cap = 64u, node_n = 0;
            size_t arena_cap = 1024u, arena_n = 0;
            size_t st_cap = 64u, st_n = 0;
            romfs_nx_snode *nodes = (romfs_nx_snode *)malloc(node_cap * sizeof *nodes);
            uint8_t *arena = (uint8_t *)malloc(arena_cap);
            dfs_item *st = (dfs_item *)malloc(st_cap * sizeof *st);
            uint32_t *d_list = (uint32_t *)malloc(64u * sizeof(uint32_t));
            uint32_t *f_list = (uint32_t *)malloc(64u * sizeof(uint32_t));
            size_t d_cap = 64u, d_n = 0, f_cap = 64u, f_n = 0;
            int tree_ok = 1;
            uint64_t sum_bytes = 0;
            if (!nodes || !arena || !st || !d_list || !f_list) tree_ok = 0;
            if (tree_ok) {
                seen_d[s->root] = 1; d_list[d_n++] = s->root;
                nodes[node_n++] = (romfs_nx_snode){ 0, 0, 0, 1u, NULL };
                st[st_n++] = (dfs_item){ s->root, 0, 0, 0 };
            }
            while (tree_ok && st_n > 0) {
                dfs_item cur = st[--st_n];
                uint32_t first = dirs[cur.dir].first, cnt = dirs[cur.dir].count;
                for (uint32_t e = first; e < first + cnt; e++) {
                    const romfs_nx_ent *en = &ents[e];
                    uint32_t plen = cur.pre_len ? (cur.pre_len + 1u + en->n_len) : en->n_len;
                    total_pbytes += plen;
                    if (total_pbytes > (UINT64_C(1) << 30)) { tree_ok = 0; break; }
                    if (arena_n + plen > arena_cap) {
                        size_t nc = arena_cap;
                        while (nc < arena_n + plen) nc *= 2u;
                        uint8_t *na = (uint8_t *)realloc(arena, nc);
                        if (!na) { tree_ok = 0; break; }
                        arena = na; arena_cap = nc;
                    }
                    uint32_t poff = (uint32_t)arena_n;
                    if (cur.pre_len) {
                        memcpy(arena + arena_n, arena + cur.pre_off, cur.pre_len);
                        arena[arena_n + cur.pre_len] = '/';
                        memcpy(arena + arena_n + cur.pre_len + 1u, man + en->n_off, en->n_len);
                    } else {
                        memcpy(arena + arena_n, man + en->n_off, en->n_len);
                    }
                    arena_n += plen;
                    if (node_n == node_cap) {
                        size_t nc = node_cap * 2u;
                        romfs_nx_snode *nn = (romfs_nx_snode *)realloc(nodes, nc * sizeof *nn);
                        if (!nn) { tree_ok = 0; break; }
                        nodes = nn; node_cap = nc;
                    }
                    if (en->is_dir) {
                        if (cur.depth + 1u > 256u || seen_d[en->target]) { tree_ok = 0; break; }
                        seen_d[en->target] = 1;
                        if (d_n == d_cap) {
                            uint32_t *nd = (uint32_t *)realloc(d_list, d_cap * 2u * sizeof(uint32_t));
                            if (!nd) { tree_ok = 0; break; }
                            d_list = nd; d_cap *= 2u;
                        }
                        d_list[d_n++] = en->target;
                        nodes[node_n++] = (romfs_nx_snode){ poff, plen, 0, 1u, NULL };
                        if (st_n == st_cap) {
                            dfs_item *ns = (dfs_item *)realloc(st, st_cap * 2u * sizeof *ns);
                            if (!ns) { tree_ok = 0; break; }
                            st = ns; st_cap *= 2u;
                        }
                        st[st_n++] = (dfs_item){ en->target, poff, plen, cur.depth + 1u };
                    } else {
                        if (seen_f[en->target]) { tree_ok = 0; break; }
                        seen_f[en->target] = 1;
                        if (f_n == f_cap) {
                            uint32_t *nf = (uint32_t *)realloc(f_list, f_cap * 2u * sizeof(uint32_t));
                            if (!nf) { tree_ok = 0; break; }
                            f_list = nf; f_cap *= 2u;
                        }
                        f_list[f_n++] = en->target;
                        nodes[node_n++] = (romfs_nx_snode){ poff, plen, en->target, 2u, NULL };
                        if (sum_bytes > UINT64_MAX - files[en->target].size) { tree_ok = 0; break; }
                        sum_bytes += files[en->target].size;
                    }
                    if (node_n > (1u << 22)) { tree_ok = 0; break; }
                }
            }
            for (size_t i = 0; i < d_n; i++) { tree_dirs[d_list[i]] = 1; seen_d[d_list[i]] = 0; }
            for (size_t i = 0; i < f_n; i++) { tree_files[f_list[i]] = 1; seen_f[f_list[i]] = 0; }
            free(d_list); free(f_list); free(st);

            total_visits += node_n;
            if (!tree_ok || total_visits > (1u << 26) || sum_bytes != s->logical_size) {
                free(nodes); free(arena); goto cleanup;
            }
            for (size_t i = 0; i < node_n; i++) nodes[i].path = arena + nodes[i].path_off;
            qsort(nodes, node_n, sizeof *nodes, romfs_nx_snode_cmp);

            romfs_sha256_ctx sc;
            romfs_sha256_init(&sc);
            const romfs_nx_app *a = &apps[s->app_idx];
            uint64_t pid = (s->prog == ROMFS_NX_NO) ? UINT64_MAX : progs[s->prog].id;
            uint8_t prefix[15 + 44];
            memcpy(prefix, "NX-SNAPSHOT-ID\0", 15);
            uint16_t ver3 = 3u;
            uint32_t ncnt32 = (uint32_t)node_n;
            memcpy(prefix + 15, &ver3, 2);
            prefix[17] = a->platform;
            memcpy(prefix + 18, &a->id, 8);
            memcpy(prefix + 26, &pid, 8);
            prefix[34] = s->type;
            memcpy(prefix + 35, &s->version, 4);
            memcpy(prefix + 39, s->content_id, 16);
            memcpy(prefix + 55, &ncnt32, 4);
            romfs_sha256_update(&sc, prefix, sizeof prefix);
            for (size_t i = 0; i < node_n; i++) {
                uint8_t nh[5];
                nh[0] = nodes[i].kind;
                memcpy(nh + 1, &nodes[i].path_len, 4);
                romfs_sha256_update(&sc, nh, 5);
                if (nodes[i].path_len) romfs_sha256_update(&sc, nodes[i].path, nodes[i].path_len);
                if (nodes[i].kind == 2u) {
                    const romfs_nx_file *fl = &files[nodes[i].file_idx];
                    uint8_t fb[8];
                    memcpy(fb, &fl->size, 8);
                    romfs_sha256_update(&sc, fb, 8);
                    romfs_sha256_update(&sc, fl->sha256, 32);
                }
            }
            uint8_t dig[32];
            romfs_sha256_final(dig, &sc);
            free(nodes); free(arena);
            if (memcmp(dig, s->identity, 32) != 0) goto cleanup;

            // Detect romfs/ or exefs/ subdirectories at snapshot root.
            uint32_t rf = dirs[s->root].first, rc = dirs[s->root].count;
            int has_exefs = 0;
            for (uint32_t e = rf; e < rf + rc; e++) {
                if (ents[e].is_dir) {
                    if (ents[e].n_len == 5u && memcmp(man + ents[e].n_off, "romfs", 5) == 0) s->romfs_dir = ents[e].target;
                    else if (ents[e].n_len == 5u && memcmp(man + ents[e].n_off, "exefs", 5) == 0) has_exefs = 1;
                }
            }
            s->is_tree = (uint8_t)(has_exefs || s->romfs_dir != ROMFS_NX_NO);
        }
        for (uint32_t ai = 0; ai < napps; ai++) {
            int has_base = 0, has_dlc = 0;
            for (uint32_t si = apps[ai].first_snap; si < apps[ai].first_snap + apps[ai].nsnaps; si++) {
                if (snaps[si].type == 0u) has_base = 1;
                else if (snaps[si].type == 2u) has_dlc = 1;
            }
            if ((((apps[ai].flags & 1u) != 0) != has_base) || (((apps[ai].flags & 2u) != 0) != has_dlc)) goto cleanup;
        }
    }

    // ---- Optional Extra Files tree (1.0.4) ----
    if (extra_root != ROMFS_NX_NO) {
        if (extra_root >= ndirs || kid_dirs[extra_root] || tree_dirs[extra_root] || dirs[extra_root].count == 0) goto cleanup;
        uint8_t *res_d = (uint8_t *)calloc(ndirs, 1);
        uint8_t *res_f = nfiles ? (uint8_t *)calloc(nfiles, 1) : NULL;
        if (!res_d || (nfiles && !res_f)) { free(res_d); free(res_f); goto cleanup; }
        for (size_t i = 0; i < nres_dirs; i++) {
            uint32_t r = res_dirs[i].root;
            res_d[r] = 1;
            for (uint32_t e = dirs[r].first; e < dirs[r].first + dirs[r].count; e++) res_f[ents[e].target] = 1;
        }
        if (res_d[extra_root]) { free(res_d); free(res_f); goto cleanup; }
        typedef struct { uint32_t dir, depth, plen; } ex_item;
        size_t st_cap = 64u, st_n = 0, cnt_n = 1u;
        uint64_t pbytes = 0;
        ex_item *st = (ex_item *)malloc(st_cap * sizeof *st);
        int ex_ok = (st != NULL);
        if (ex_ok) { seen_d[extra_root] = 1; st[st_n++] = (ex_item){ extra_root, 0, 0 }; }
        while (ex_ok && st_n > 0) {
            ex_item cur = st[--st_n];
            for (uint32_t e = dirs[cur.dir].first; e < dirs[cur.dir].first + dirs[cur.dir].count; e++) {
                const romfs_nx_ent *en = &ents[e];
                pbytes += (uint64_t)cur.plen + en->n_len + 1u;
                if (++cnt_n > (1u << 22) || pbytes > (UINT64_C(1) << 30)) { ex_ok = 0; break; }
                if (en->is_dir) {
                    if (cur.depth + 1u > 256u || seen_d[en->target] || tree_dirs[en->target] || res_d[en->target]) { ex_ok = 0; break; }
                    seen_d[en->target] = 1;
                    if (st_n == st_cap) {
                        ex_item *ns = (ex_item *)realloc(st, st_cap * 2u * sizeof *ns);
                        if (!ns) { ex_ok = 0; break; }
                        st = ns; st_cap *= 2u;
                    }
                    st[st_n++] = (ex_item){ en->target, cur.depth + 1u, cur.plen + en->n_len + 1u };
                } else {
                    if (seen_f[en->target] || tree_files[en->target] || res_f[en->target]) { ex_ok = 0; break; }
                    seen_f[en->target] = 1;
                }
            }
        }
        free(st); free(res_d); free(res_f);
        if (!ex_ok) goto cleanup;
    }

    // ---- Select snapshot to mount ----
    uint32_t chosen_snap = ROMFS_NX_NO;
    uint32_t mount_dir = ROMFS_NX_NO;
    for (int pass = 0; pass < 2 && chosen_snap == ROMFS_NX_NO; pass++) {
        for (uint32_t si = 0; si < nsnaps; si++) {
            const romfs_nx_snap *s = &snaps[si];
            int type_ok = (pass == 0) ? (s->type == 0u || s->type == 1u || s->type == 3u) : (s->type == 2u);
            if (!type_ok || s->romfs_dir == ROMFS_NX_NO) continue;
            if (chosen_snap == ROMFS_NX_NO || s->version >= snaps[chosen_snap].version) {
                chosen_snap = si;
                mount_dir = s->romfs_dir;
            }
        }
    }
    if (chosen_snap == ROMFS_NX_NO && !require_romfs_subdir) {
        for (int pass = 0; pass < 2 && chosen_snap == ROMFS_NX_NO; pass++) {
            for (uint32_t si = 0; si < nsnaps; si++) {
                const romfs_nx_snap *s = &snaps[si];
                int type_ok = (pass == 0) ? (s->type == 0u || s->type == 1u || s->type == 3u) : (s->type == 2u);
                if (!type_ok) continue;
                if (chosen_snap == ROMFS_NX_NO || s->version >= snaps[chosen_snap].version) {
                    chosen_snap = si;
                    mount_dir = s->root;
                }
            }
        }
    }
    if (chosen_snap == ROMFS_NX_NO || mount_dir == ROMFS_NX_NO) {
        errno = ENOENT;
        goto cleanup;
    }

    // ---- Build breadth-first img_ent[] + names in memory ----
    uint64_t total_n = 1u, total_names = 0;
    {
        uint32_t *q = (uint32_t *)malloc(64u * sizeof(uint32_t));
        size_t qcap = 64u, qh = 0, qt = 0;
        if (!q) goto cleanup;
        q[qt++] = mount_dir;
        while (qh < qt) {
            uint32_t d = q[qh++];
            uint32_t first = dirs[d].first, cnt = dirs[d].count;
            total_n += cnt;
            if (total_n > UINT32_MAX) { free(q); goto cleanup; }
            for (uint32_t e = first; e < first + cnt; e++) {
                if (ents[e].n_len > 0x300u) { free(q); goto cleanup; }
                total_names += ents[e].n_len;
                if (ents[e].is_dir) {
                    if (qt == qcap) {
                        uint32_t *nq = (uint32_t *)realloc(q, qcap * 2u * sizeof(uint32_t));
                        if (!nq) { free(q); goto cleanup; }
                        q = nq; qcap *= 2u;
                    }
                    q[qt++] = ents[e].target;
                }
            }
        }
        free(q);
    }
    uint64_t isz = total_n * sizeof(img_ent) + total_names;
    if (isz > SIZE_MAX) goto cleanup;

    m = romfs_img_alloc_base();
    if (!m) goto cleanup;
    m->e = (img_ent *)malloc((size_t)isz);
    uint32_t *dir_for_ent = (uint32_t *)malloc((size_t)total_n * sizeof(uint32_t));
    if (!m->e || !dir_for_ent) { free(dir_for_ent); goto cleanup; }
    memset(m->e, 0, (size_t)total_n * sizeof(img_ent));
    char *names_out = (char *)m->e + (size_t)(total_n * sizeof(img_ent));
    m->names = names_out;
    m->e_mapped = 0;
    m->n = total_n;
    dir_for_ent[0] = mount_dir;
    uint64_t next_child = 1u;
    uint32_t noff = 0;
    for (uint64_t k = 0; k < next_child; k++) {
        if (m->e[k].type != 0) continue;
        uint32_t d = dir_for_ent[k];
        uint32_t first = dirs[d].first, cnt = dirs[d].count;
        m->e[k].a = next_child;
        m->e[k].b = cnt;
        for (uint32_t i = 0; i < cnt; i++) {
            const romfs_nx_ent *en = &ents[first + i];
            uint64_t ci = next_child++;
            memcpy(names_out + noff, man + en->n_off, en->n_len);
            m->e[ci].name = noff;
            m->e[ci].nlen = (uint16_t)en->n_len;
            noff += en->n_len;
            if (en->is_dir) {
                m->e[ci].type = 0;
                m->e[ci].flags = 0;
                dir_for_ent[ci] = en->target;
            } else {
                const romfs_nx_file *fl = &files[en->target];
                m->e[ci].type = 1;
                m->e[ci].flags = 0;
                m->e[ci].a = ((uint64_t)fl->first_ref) | (((uint64_t)fl->log2) << 32);
                m->e[ci].b = fl->size;
            }
        }
    }
    free(dir_for_ent);

    m->version = 4;
    m->fd = fd;
    m->data_end = data_end;
    m->total_size = data_end;
    m->path_copy = strdup(path);
    atomic_store_explicit(&m->stream_fd, (m->path_copy && romfs_nx_nocache_on()) ? -1 : -2, memory_order_relaxed);
    m->nx_blocks = blocks; blocks = NULL;
    m->nx_nblocks = nblocks;
    m->nx_refs = refs; refs = NULL;
    m->nx_nrefs = nrefs;
    m->nx_checks = checks; checks = NULL;
    m->nx_nchecks = nchecks;
    m->nx_flags = ROMFS_NX_FLAG_VERIFY_CRC;
    m->nx_verify_crc = (m->nx_checks != NULL && m->nx_nchecks > 0) ? 1u : 0u;
    m->nx_seal = seal;
    for (uint32_t i = 0; i < m->nx_nblocks; i++) {
        if (m->nx_blocks[i].codec == 1) { m->nx_has_zstd = 1u; break; }
    }

    // Deterministic 64-bit content fingerprint over NX header, snapshot identity, and entries.
    {
        uint64_t fp = UINT64_C(0xcbf29ce484222325);
        const uint64_t prime = UINT64_C(0x100000001b3);
        for (size_t i = 0; i < 256; i++) { fp ^= (uint64_t)hdr[i]; fp *= prime; }
        for (size_t i = 0; i < 32; i++) { fp ^= (uint64_t)snaps[chosen_snap].identity[i]; fp *= prime; }
        for (uint64_t k = 0; k < m->n; k++) {
            const uint8_t *xb = (const uint8_t *)&m->e[k];
            for (size_t i = 0; i < sizeof(img_ent); i += 8u) {
                uint64_t w = 0; memcpy(&w, xb + i, 8); fp ^= w; fp *= prime;
            }
        }
        fp ^= fp >> 30; fp *= UINT64_C(0xbf58476d1ce4e5b9);
        fp ^= fp >> 27; fp *= UINT64_C(0x94d049bb133111eb);
        fp ^= fp >> 31;
        m->fingerprint = fp ? fp : UINT64_C(1);
    }
    m->prefetch_depth = romfs_prefetch_depth_env();
    m->head_memo = (_Atomic uint8_t *)calloc((size_t)m->n, sizeof(_Atomic uint8_t));
    *out_img = m;
    m = NULL;
    ok = 1;

cleanup:
    if (m) { m->fd = -1; romfs_image_close(m); }
    free(cat); free(man); free(idx_raw); free(integ_raw);
    free(apps); free(progs); free(snaps); free(snap_owner); free(prog_snap_cnt); free(app_has_hist);
    free(mrefs.v); free(opaques.v); free(res_dirs);
    free(media_types); free(media_counts);
    free(dirs); free(ents); free(files); free(refs); free(blocks); free(checks);
    free(tree_dirs); free(tree_files); free(seen_d); free(seen_f); free(kid_dirs);
    return ok;
}

__attribute__((unused)) static romfs_img *romfs_nx_open_direct_opts(const char *path, int require_romfs_subdir) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < (off_t)ROMFS_NX_DATA_START) {
        close(fd);
        errno = EINVAL;
        return NULL;
    }
    uint64_t file_size = (uint64_t)st.st_size;
    uint8_t pages[2][ROMFS_NX_PAGE];
    if (!romfs_nx_pread_exact(fd, pages[0], ROMFS_NX_PAGE, 0) ||
        !romfs_nx_pread_exact(fd, pages[1], ROMFS_NX_PAGE, ROMFS_NX_PAGE)) {
        int e = errno ? errno : EIO;
        close(fd);
        errno = e;
        return NULL;
    }
    int valid[2] = {0, 0};
    uint64_t gens[2] = {0, 0};
    for (int s = 0; s < 2; s++) {
        if (romfs_nx_slot_valid_and_seal(pages[s], &gens[s], NULL)) {
            valid[s] = 1;
        }
    }
    if (!valid[0] && !valid[1]) { close(fd); errno = EINVAL; return NULL; }
    if (valid[0] && valid[1] && gens[0] == gens[1] && memcmp(pages[0], pages[1], 256) != 0) {
        close(fd); errno = EINVAL; return NULL;
    }
    int order[2];
    int norder = 0;
    if (valid[0] && valid[1]) {
        if (gens[1] > gens[0]) { order[0] = 1; order[1] = 0; }
        else { order[0] = 0; order[1] = 1; }
        norder = 2;
    } else {
        order[0] = valid[0] ? 0 : 1;
        norder = 1;
    }

    int is_damage = 0;
    romfs_img *img = NULL;
    errno = EINVAL;
    if (romfs_nx_try_mount(fd, file_size, path, pages[order[0]], require_romfs_subdir, &is_damage, &img)) {
        return img;
    }
    int saved_err = errno ? errno : EINVAL;
    if (is_damage && norder == 2 && gens[order[0]] != gens[order[1]]) {
        int is_damage2 = 0;
        errno = EINVAL;
        if (romfs_nx_try_mount(fd, file_size, path, pages[order[1]], require_romfs_subdir, &is_damage2, &img)) {
            return img;
        }
    }
    close(fd);
    errno = saved_err;
    return NULL;
}

__attribute__((unused)) static romfs_img *romfs_nx_open_direct(const char *path) {
    return romfs_nx_open_direct_opts(path, 1);
}

// NULL for an incomplete or invalid image (errno EINVAL), an I/O error, or allocation failure. The caller owns the descriptor and index on success.
// Whole-file data mmap is capped at max_data_mmap (256 MiB on iOS to preserve the 64 GiB extended-VA ceiling for guest AS + Metal + PSO archives);
// larger images keep the read-only index+names table zero-copy via a page-aligned tail mmap (idx_map) and read data via pread + block/Zstd caches.
static romfs_img *romfs_image_open_capped(const char *path, uint64_t max_data_mmap) {
    struct stat st; uint8_t h[512]; romfs_img *m = NULL; uint64_t ioff, isz, n, dict_off = 0, dict_size = 0;
    uint64_t nx_gen = 0, nx_data_end = 0, nx_blocks_off = 0, nx_refs_off = 0, nx_checks_off = 0;
    uint32_t nx_block_count = 0, nx_ref_count = 0, nx_check_count = 0, nx_path_len = 0, nx_flags = 0;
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
        if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size < 32) goto bad;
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
    } else if (!memcmp(h, "DMROMFSN", 8)) {
        if (part_count > 0) goto bad;
        ver = 4; hdr_sz = 512;
        if (total_size < 512 || !romfs_image_pread(&tmp_m, h + 32, 480, 32)) goto bad;
        memcpy(&nx_gen, h + 32, 8);
        memcpy(&nx_data_end, h + 40, 8);
        memcpy(&nx_block_count, h + 48, 4);
        memcpy(&nx_ref_count, h + 52, 4);
        memcpy(&nx_check_count, h + 56, 4);
        memcpy(&nx_path_len, h + 60, 4);
        memcpy(&nx_blocks_off, h + 64, 8);
        memcpy(&nx_refs_off, h + 72, 8);
        memcpy(&nx_checks_off, h + 80, 8);
        memcpy(&nx_flags, h + 120, 4);
        uint32_t nx_reserved0 = 0;
        memcpy(&nx_reserved0, h + 124, 4);
        if (nx_data_end < (uint64_t)ROMFS_NX_DATA_START || nx_data_end > (uint64_t)INT64_MAX) goto bad;
        if ((nx_flags & ~ROMFS_NX_FLAG_VERIFY_CRC) != 0 || nx_reserved0 != 0) goto bad;
        if (nx_path_len < 1u || nx_path_len > 383u) goto bad;
        if (!romfs_utf8_valid(h + 128, nx_path_len, 0)) goto bad;
        if (!romfs_is_zero(h + 128 + nx_path_len, 512u - (128u + nx_path_len))) goto bad;
        if (nx_block_count == 0 && (nx_ref_count != 0 || nx_check_count != 0)) goto bad;
        // [HOST-5] Reject headers claiming CRC verification is active when no check slices exist.
        if ((nx_flags & ROMFS_NX_FLAG_VERIFY_CRC) != 0 && nx_block_count > 0 && nx_check_count == 0) goto bad;
    } else {
        if (part_count == 0 && total_size >= (uint64_t)ROMFS_NX_DATA_START) {
            uint8_t slot_b_magic[4] = {0};
            int is_nx = (memcmp(h, "N18C", 4) == 0 || memcmp(h, "NXAR", 4) == 0);
            if (!is_nx && romfs_nx_pread_exact(fd, slot_b_magic, 4, ROMFS_NX_PAGE)) {
                is_nx = (memcmp(slot_b_magic, "N18C", 4) == 0 || memcmp(slot_b_magic, "NXAR", 4) == 0);
            }
            if (is_nx) {
                close(fd);
                return romfs_nx_open_direct(path);
            }
        }
        goto bad;
    }
    memcpy(&ioff, h + 8, 8); memcpy(&isz, h + 16, 8); memcpy(&n, h + 24, 8);
    if (!n || n > UINT32_MAX || ioff < hdr_sz || ioff > total_size || isz != total_size - ioff || isz > SIZE_MAX || n > isz / sizeof(img_ent)) goto bad;
    if (ver == 4 && (ioff & 15u) != 0) goto bad;
    if (ver == 4) {
        uint64_t cur = 512u;
        if (nx_block_count > 0) {
            uint64_t bsz = (uint64_t)nx_block_count * sizeof(dm_nx_blk);
            if ((nx_blocks_off & 15u) != 0 || nx_blocks_off < cur || nx_blocks_off > total_size || bsz > total_size - nx_blocks_off || bsz > SIZE_MAX) goto bad;
            cur = nx_blocks_off + bsz;
        } else if (nx_blocks_off != 0) goto bad;
        if (nx_ref_count > 0) {
            uint64_t rsz = (uint64_t)nx_ref_count * sizeof(uint32_t);
            if ((nx_refs_off & 15u) != 0 || nx_refs_off < cur || nx_refs_off > total_size || rsz > total_size - nx_refs_off || rsz > SIZE_MAX) goto bad;
            cur = nx_refs_off + rsz;
        } else if (nx_refs_off != 0) goto bad;
        if (nx_check_count > 0) {
            uint64_t csz = (uint64_t)nx_check_count * sizeof(uint32_t);
            if ((nx_checks_off & 15u) != 0 || nx_checks_off < cur || nx_checks_off > total_size || csz > total_size - nx_checks_off || csz > SIZE_MAX) goto bad;
            cur = nx_checks_off + csz;
        } else if (nx_checks_off != 0) goto bad;
        if (ioff < cur) goto bad;
    }
    if (dict_size) {
        if (dict_size > ROMFS_ZDICT_MAX || dict_off < hdr_sz || dict_off > ioff || dict_size > ioff - dict_off) goto bad;
    } else if (dict_off) goto bad;
    if (!(m = romfs_img_alloc_base())) goto bad;
    m->fd = fd;
    m->part_count = part_count;
    m->total_size = (ver == 4) ? nx_data_end : total_size;
    for (int i = 0; i < ROMFS_MAX_PARTS; i++) m->part_fds[i] = part_fds[i];
    m->path_copy = strdup(path);
    atomic_store_explicit(&m->stream_fd, (part_count > 0 || ver == 4) ? -2 : -1, memory_order_relaxed);
    m->version = ver;
    m->data_end = (ver == 4) ? nx_data_end : ioff;
    m->dict_off = dict_off;
    m->dict_size = dict_size;
    if (ver == 4) {
        m->nx_flags = nx_flags;
        if (nx_block_count > 0) {
            size_t bsz = (size_t)nx_block_count * sizeof(dm_nx_blk);
            if (!(m->nx_blocks = (dm_nx_blk *)malloc(bsz)) || !romfs_image_read(fd, m->nx_blocks, bsz, (off_t)nx_blocks_off)) goto bad;
            m->nx_nblocks = nx_block_count;
        }
        if (nx_ref_count > 0) {
            size_t rsz = (size_t)nx_ref_count * sizeof(uint32_t);
            if (!(m->nx_refs = (uint32_t *)malloc(rsz)) || !romfs_image_read(fd, m->nx_refs, rsz, (off_t)nx_refs_off)) goto bad;
            m->nx_nrefs = nx_ref_count;
        }
        if (nx_check_count > 0) {
            size_t csz = (size_t)nx_check_count * sizeof(uint32_t);
            if (!(m->nx_checks = (uint32_t *)malloc(csz)) || !romfs_image_read(fd, m->nx_checks, csz, (off_t)nx_checks_off)) goto bad;
            m->nx_nchecks = nx_check_count;
        }
        m->nx_verify_crc = ((nx_flags & ROMFS_NX_FLAG_VERIFY_CRC) != 0 && m->nx_checks != NULL && m->nx_nchecks > 0) ? 1u : 0u;
        errno = EINVAL;
        for (uint32_t i = 0; i < m->nx_nblocks; i++) {
            dm_nx_blk b = m->nx_blocks[i];
            if (b.data_off < (uint64_t)ROMFS_NX_DATA_START || (b.data_off & 15u) != 0 ||
                b.data_off > nx_data_end ||
                b.stored_size < 1u || b.stored_size > (uint32_t)ROMFS_NX_STORED_MAX ||
                (uint64_t)b.stored_size > nx_data_end - b.data_off ||
                b.logical_size < 1u || b.logical_size > (uint32_t)ROMFS_NX_BLK_MAX ||
                b.codec > 1u || b.flags != 0 || b.r0 != 0) goto bad;
            if (b.codec == 0 && b.stored_size != b.logical_size) goto bad;
            if (b.codec == 1) m->nx_has_zstd = 1u;
            if (m->nx_nchecks > 0) {
                uint32_t nslices = (b.logical_size + (uint32_t)ROMFS_NX_CHECK_SIZE - 1u) >> 14;
                if (b.first_check > m->nx_nchecks || nslices > m->nx_nchecks - b.first_check) goto bad;
            }
        }
        for (uint32_t i = 0; i < m->nx_nrefs; i++) {
            if (m->nx_refs[i] >= m->nx_nblocks) goto bad;
        }
    }
    if (ver == 4) {
        if (!(m->e = (img_ent *)malloc((size_t)isz)) || !romfs_image_read(fd, m->e, (size_t)isz, (off_t)ioff)) goto bad;
        m->e_mapped = 0;
        m->map = NULL;
        m->idx_map = NULL;
    } else {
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
            if (ver == 1 || ver == 4) {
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
            if (ver == 4) {
                if ((x->a >> 40) != 0) goto bad;
                uint32_t first_ref = (uint32_t)(x->a & 0xFFFFFFFFull);
                uint32_t log2 = (uint32_t)((x->a >> 32) & 0xFFu);
                if (log2 < 16u || log2 > 20u) goto bad;
                uint64_t num_chunks = x->b ? (((x->b - 1u) >> log2) + 1u) : 0u;
                if (first_ref > m->nx_nrefs || num_chunks > (uint64_t)(m->nx_nrefs - first_ref)) goto bad;
                uint64_t chunk_sz = UINT64_C(1) << log2;
                for (uint64_t c = 0; c < num_chunks; c++) {
                    uint32_t bid = m->nx_refs[first_ref + (uint32_t)c];
                    uint64_t rem = x->b - c * chunk_sz;
                    uint32_t expect_len = rem < chunk_sz ? (uint32_t)rem : (uint32_t)chunk_sz;
                    if (m->nx_blocks[bid].logical_size != expect_len) goto bad;
                }
            } else if (!comp) {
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
    if (ver == 4) {
        m->prefetch_depth = romfs_prefetch_depth_env();
        // Close index fd and open the referenced target .nx archive.
        close(m->fd);
        m->fd = -1;
        fd = -1;
        const uint8_t *raw_rel = h + 128;
        uint32_t raw_plen = nx_path_len;
        char rel_path[384];
        memcpy(rel_path, raw_rel, raw_plen);
        rel_path[raw_plen] = '\0';
        char resolved_path[4096];
        const char *nx_override = getenv("DM_NX_ARCHIVE_OVERRIDE");
        if (nx_override && *nx_override) {
            size_t olen = strlen(nx_override);
            if (olen >= sizeof resolved_path) { errno = ENAMETOOLONG; goto bad; }
            memcpy(resolved_path, nx_override, olen + 1);
        } else if (rel_path[0] == '/') {
            if (raw_plen >= sizeof resolved_path) { errno = ENAMETOOLONG; goto bad; }
            memcpy(resolved_path, rel_path, raw_plen + 1);
        } else {
            const char *slash = strrchr(path, '/');
            if (slash) {
                size_t dir_len = (size_t)(slash - path);
                int pn = (dir_len == 0)
                    ? snprintf(resolved_path, sizeof resolved_path, "/%s", rel_path)
                    : snprintf(resolved_path, sizeof resolved_path, "%.*s/%s", (int)dir_len, path, rel_path);
                if (pn < 0 || (size_t)pn >= sizeof resolved_path) { errno = ENAMETOOLONG; goto bad; }
            } else {
                if (raw_plen >= sizeof resolved_path) { errno = ENAMETOOLONG; goto bad; }
                memcpy(resolved_path, rel_path, raw_plen + 1);
            }
        }
        // [HOST-7] Canonicalize backing .nx path and enforce DM_NX_ALLOWED_ROOT when configured.
        char canon_path[PATH_MAX];
        if (!realpath(resolved_path, canon_path)) goto bad;
        const char *allowed_root = getenv("DM_NX_ALLOWED_ROOT");
        if (allowed_root && *allowed_root) {
            char canon_root[PATH_MAX];
            if (!realpath(allowed_root, canon_root)) {
                errno = EPERM;
                goto bad;
            }
            size_t rlen = strlen(canon_root);
            int inside = (strcmp(canon_path, canon_root) == 0) ||
                         (strncmp(canon_path, canon_root, rlen) == 0 &&
                          (canon_root[rlen - 1u] == '/' || canon_path[rlen] == '/'));
            if (!inside) {
                errno = EPERM;
                goto bad;
            }
        }
        int archive_fd = open(canon_path, O_RDONLY);
        if (archive_fd < 0) goto bad;
        struct stat ast;
        if (fstat(archive_fd, &ast) != 0 || !S_ISREG(ast.st_mode) || ast.st_size < 0) {
            close(archive_fd);
            errno = EINVAL;
            goto bad;
        }
        uint64_t archive_sz = (uint64_t)ast.st_size;
        if (archive_sz < (uint64_t)ROMFS_NX_DATA_START || archive_sz < nx_data_end) {
            close(archive_fd);
            errno = EINVAL;
            goto bad;
        }
        // [HOST-3] Validate slot A/B header pages (magic, CRC-32C, zero padding) and active generation == nx_gen.
        uint8_t pages[2][ROMFS_NX_PAGE];
        if (!romfs_nx_pread_exact(archive_fd, pages[0], ROMFS_NX_PAGE, 0) ||
            !romfs_nx_pread_exact(archive_fd, pages[1], ROMFS_NX_PAGE, ROMFS_NX_PAGE)) {
            int e = errno ? errno : EIO;
            close(archive_fd);
            errno = e;
            goto bad;
        }
        int valid[2] = {0, 0};
        uint64_t gens[2] = {0, 0};
        romfs_nx18_seal_t seals[2];
        memset(seals, 0, sizeof seals);
        for (int s = 0; s < 2; s++) {
            if (romfs_nx_slot_valid_and_seal(pages[s], &gens[s], &seals[s])) {
                valid[s] = 1;
            }
        }
        if ((!valid[0] && !valid[1]) ||
            (valid[0] && valid[1] && gens[0] == gens[1] && memcmp(pages[0], pages[1], 256) != 0)) {
            close(archive_fd);
            errno = EINVAL;
            goto bad;
        }
        int active_slot = (valid[0] && valid[1])
            ? (gens[1] > gens[0] ? 1 : 0)
            : (valid[0] ? 0 : 1);
        uint64_t active_gen = gens[active_slot];
        if (active_gen != nx_gen) {
            close(archive_fd);
            errno = EINVAL;
            goto bad;
        }
        m->nx_seal = seals[active_slot];
        m->fd = archive_fd;
        free(m->path_copy);
        m->path_copy = strdup(canon_path);
        atomic_store_explicit(&m->stream_fd, (m->path_copy && romfs_nx_nocache_on()) ? -1 : -2, memory_order_relaxed);
    }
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

__attribute__((unused)) static ssize_t romfs_image_read_ent(romfs_img *m, const img_ent *x, void *buf, size_t sz, uint64_t off) {
    return romfs_image_read_ent_ex(m, x, buf, sz, off, NULL);
}
