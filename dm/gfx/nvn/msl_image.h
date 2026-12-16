// A file inside a game's shader library image, <DM_MSL_DIR>/b-<chain>.img (dm/tools/shader_lib.py).
// The image is one flat folder in DMROMFS1 (raw mmap) or DMROMFS2 (optional Zstd + trained dictionary) format:
// one descriptor for the whole library, binary search by name, and either page-aligned MAP_SHARED mmap (raw entries)
// or single-lock 4x64 KiB slab-cached full-entry Zstd decode via romfs_image_read_ent (romfs_zstd_decode_ent_full,
// zero zcache mutex contention and zero kernel VM-map lock contention).
#pragma once
#include "../../host/romfs_image.h"
#include <sys/mman.h>
#ifdef __APPLE__
#include <TargetConditionals.h>
#include <dirent.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <sys/mount.h>
#include <sys/statvfs.h>
#ifndef DMSH_CHAIN
#include "dmsh_chain.h"
#endif
#endif

#define MSL_IMAGE_FILE_SLAB 1
#define MSL_PSLAB_MAGIC     UINT64_C(0x424C534C534D4D44) // "DMMSLSLB"
#define MSL_PSLAB_VERSION   1u
#define MSL_PSLAB_HDR_SIZE  4096u
#define MSL_PSLAB_MIN_FREE  (UINT64_C(512) << 20)
#define MSL_PSLAB_MAX_IOS   (UINT64_C(512) << 20)

typedef struct {
    uint64_t magic;
    uint32_t version;
    uint32_t ready_flag;
    uint64_t fingerprint;
    uint64_t n_entries;
    uint64_t total_size;
    uint64_t comp_count;
} msl_pslab_hdr;

// A file by name in the image's root, NULL when it has none. Read only: any thread
static const img_ent *msl_image_find(const romfs_img *m, const char *name) {
    size_t len = strlen(name);
    uint64_t lo = m->e[0].a, hi = lo + m->e[0].b;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2; const img_ent *x = &m->e[mid];
        int c = memcmp(m->names + x->name, name, x->nlen < len ? x->nlen : len);
        if (!c) c = x->nlen < len ? -1 : x->nlen > len;
        if (!c) return x->type ? x : NULL;
        if (c < 0) lo = mid + 1; else hi = mid;
    }
    return NULL;
}

// The file's bytes in memory: data and size are the file's; msl_map_free() releases them
// (free when owned==1, munmap when owned==0 && base_len!=0, persistent slab no-op when owned==0 && base_len==0).
// 0 on failure, with errno set (an empty file maps nothing: EINVAL).
typedef struct { const void *data; size_t size; void *base; size_t base_len; int owned; } msl_map;

static inline void msl_map_free(msl_map *m) {
    if (!m || !m->base) return;
    if (m->owned) free(m->base);
    else if (m->base_len) munmap(m->base, m->base_len);
    m->base = NULL; m->data = NULL; m->size = 0; m->base_len = 0; m->owned = 0;
}

static int msl_image_map(romfs_img *m, const img_ent *x, msl_map *out) {
    if (!m || !x || !x->b || !out) { errno = EINVAL; return 0; }
    if (x->flags & IMG_ENT_COMP_MASK) {
        if (x->b > (uint64_t)SIZE_MAX) { errno = ENOMEM; return 0; }
        size_t alloc_sz = (size_t)x->b < 16 ? 16 : (size_t)x->b;   // keep >= 16-byte malloc alignment even for tiny payloads
        void *p = malloc(alloc_sz);
        if (!p) { errno = ENOMEM; return 0; }
        ssize_t got = romfs_image_read_ent(m, x, p, (size_t)x->b, 0);
        if (got != (ssize_t)x->b) { int e = errno ? errno : EIO; free(p); errno = e; return 0; }
        out->base = p; out->base_len = (size_t)x->b; out->data = p; out->size = (size_t)x->b; out->owned = 1;
        return 1;
    }
#ifdef _WIN32
    uint64_t pg = (uint64_t)getpagesize();
#else
    long pg_s = sysconf(_SC_PAGESIZE);
    uint64_t pg = pg_s > 0 ? (uint64_t)pg_s : 4096u;
#endif
    uint64_t delta = pg ? (x->a % pg) : 0;
    if (x->b > (uint64_t)SIZE_MAX - delta) { errno = ENOMEM; return 0; }
    void *p = mmap(NULL, (size_t)(x->b + delta), PROT_READ, MAP_SHARED, m->fd, (off_t)(x->a - delta));
    if (p == MAP_FAILED) return 0;
    out->base = p; out->base_len = (size_t)(x->b + delta); out->data = (const char *)p + delta; out->size = (size_t)x->b; out->owned = 0;
    return 1;
}

#ifdef __APPLE__
static inline uint64_t msl_pslab_fingerprint(const romfs_img *m) {
    uint64_t fp = m->fingerprint ? m->fingerprint : UINT64_C(0xcbf29ce484222325);
    const uint64_t prime = UINT64_C(0x100000001b3);
#ifdef DMSH_CHAIN
    const char *chain = DMSH_CHAIN;
    for (size_t i = 0; chain[i]; i++) {
        fp ^= (uint64_t)(uint8_t)chain[i];
        fp *= prime;
    }
#endif
    fp ^= (uint64_t)m->version;
    fp *= prime;
    fp ^= fp >> 30;
    fp *= UINT64_C(0xbf58476d1ce4e5b9);
    fp ^= fp >> 27;
    fp *= UINT64_C(0x94d049bb133111eb);
    fp ^= fp >> 31;
    return fp ? fp : UINT64_C(1);
}

static inline int msl_pslab_pwrite_all(int fd, const void *buf, size_t len, off_t off) {
    size_t written = 0;
    while (written < len) {
        ssize_t w = pwrite(fd, (const uint8_t *)buf + written, len - written, off + (off_t)written);
        if (w < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (w == 0) return 0;
        written += (size_t)w;
    }
    return 1;
}

static inline int msl_pslab_cache_dir(char *out, size_t cap) {
    const char *home = getenv("HOME");
    if (home && home[0]) {
        size_t hlen = strlen(home);
        while (hlen > 1u && home[hlen - 1u] == '/') hlen--;
        char caches[1024];
        int cw = snprintf(caches, sizeof caches, "%.*s/Library/Caches", (int)hlen, home);
        struct stat st;
        if (cw > 0 && (size_t)cw < sizeof caches && stat(caches, &st) == 0 && S_ISDIR(st.st_mode)) {
            int nw = snprintf(out, cap, "%s/dm_msl_slabs", caches);
            if (nw > 0 && (size_t)nw < cap) {
                if ((mkdir(out, 0700) == 0 || errno == EEXIST) && stat(out, &st) == 0 && S_ISDIR(st.st_mode)) {
                    return 1;
                }
            }
        }
    }
    const char *tmpdir = getenv("TMPDIR");
    if (tmpdir && tmpdir[0]) {
        size_t dlen = strlen(tmpdir);
        while (dlen > 1u && tmpdir[dlen - 1u] == '/') dlen--;
        if (dlen + 1u > cap) return 0;
        memcpy(out, tmpdir, dlen);
        out[dlen] = '\0';
        return 1;
    }
    if (cap < 5u) return 0;
    memcpy(out, "/tmp", 5u);
    return 1;
}

// Reclaim orphaned cold-build .tmp.<pid>.<seq> files left by crashed processes and any .bin slab above max_bin_bytes.
static inline void msl_pslab_sweep_stale_dir(const char *dir, size_t max_bin_bytes) {
    DIR *dp = opendir(dir);
    if (!dp) return;
    long self_pid = (long)getpid();
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        const char *name = de->d_name;
        if (strncmp(name, "dm_msl_slab_", 12) != 0) continue;
        size_t nlen = strlen(name);
        const char *tmp = strstr(name, ".tmp.");
        int remove_file = 0;
        if (tmp) {
            char *endp = NULL;
            long pid = strtol(tmp + 5, &endp, 10);
            if (endp && endp != tmp + 5 && (*endp == '.' || *endp == '\0') &&
                pid > 0 && pid != self_pid && kill((pid_t)pid, 0) != 0 && errno == ESRCH) {
                remove_file = 1;
            }
        } else if (max_bin_bytes > 0 && nlen > 4u && strcmp(name + nlen - 4u, ".bin") == 0) {
            char full[1280];
            int nw = snprintf(full, sizeof full, "%s/%s", dir, name);
            struct stat st;
            if (nw > 0 && (size_t)nw < sizeof full && stat(full, &st) == 0 &&
                S_ISREG(st.st_mode) && (uint64_t)st.st_size > (uint64_t)max_bin_bytes) {
                remove_file = 1;
            }
        }
        if (remove_file) {
            char full[1280];
            int nw = snprintf(full, sizeof full, "%s/%s", dir, name);
            if (nw > 0 && (size_t)nw < sizeof full) (void)unlink(full);
        }
    }
    closedir(dp);
}

// Initialize or attach the persistent chain-stamped deterministic-offset shader slab (caller holds m->msl_slab_mu).
// Returns 1 on warm full hit (mmap PROT_READ MAP_SHARED, 0 pwrite/Zstd), 2 on cold build ready, or -1 to fall back.
__attribute__((unused)) static int msl_pslab_init_locked(romfs_img *m) {
    uint64_t *offs = (uint64_t *)calloc((size_t)m->n, sizeof(uint64_t));
    if (!offs) return -1;
    uint64_t cur = (uint64_t)MSL_PSLAB_HDR_SIZE;
    uint64_t comp_count = 0;
    for (uint64_t i = 0; i < m->n; i++) {
        const img_ent *e = &m->e[i];
        if (e->type == 1 && (e->flags & IMG_ENT_COMP_MASK) && e->b > 0) {
            if (e->b > (UINT64_C(1) << 47)) { free(offs); return -1; }
            uint64_t aligned = (e->b + 15u) & ~UINT64_C(15);
            if (aligned < e->b || cur > ((UINT64_C(1) << 48) - 1u) - aligned) { free(offs); return -1; }
            offs[i] = cur;
            cur += aligned;
            comp_count++;
        }
    }
    if (comp_count == 0) { free(offs); return -1; }

    long pg_s = sysconf(_SC_PAGESIZE);
    size_t pg = pg_s > 0 ? (size_t)pg_s : 16384u;
    if (cur > (uint64_t)SIZE_MAX - (uint64_t)(pg - 1u)) { free(offs); return -1; }
    size_t total_size = (size_t)((cur + (uint64_t)(pg - 1u)) & ~(uint64_t)(pg - 1u));
    if ((uint64_t)total_size > ((UINT64_C(1) << 48) - 1u)) { free(offs); return -1; }

    size_t pslab_cap = m->msl_pslab_max;
#if TARGET_OS_IPHONE
    if (!pslab_cap) pslab_cap = (size_t)MSL_PSLAB_MAX_IOS;
#endif

    char dir[1024];
    if (!msl_pslab_cache_dir(dir, sizeof dir)) { free(offs); return -1; }
    msl_pslab_sweep_stale_dir(dir, pslab_cap);
    if (pslab_cap && total_size > pslab_cap) { free(offs); return -1; }

    uint64_t fp = msl_pslab_fingerprint(m);
    char final_path[1200];
    int fw = snprintf(final_path, sizeof final_path, "%s/dm_msl_slab_%016llx.bin", dir, (unsigned long long)fp);
    if (fw <= 0 || (size_t)fw >= sizeof final_path) { free(offs); return -1; }

    // Warm Launch (Launch 2+): validate existing persistent slab and mmap read-only once.
    int rfd = open(final_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (rfd >= 0) {
        struct stat st;
        if (fstat(rfd, &st) == 0 && S_ISREG(st.st_mode) && (uint64_t)st.st_size == (uint64_t)total_size) {
            void *wmap = mmap(NULL, total_size, PROT_READ, MAP_SHARED, rfd, 0);
            if (wmap != MAP_FAILED) {
                msl_pslab_hdr hdr;
                memcpy(&hdr, wmap, sizeof hdr);
                if (hdr.magic == MSL_PSLAB_MAGIC &&
                    hdr.version == MSL_PSLAB_VERSION &&
                    hdr.ready_flag == 1u &&
                    hdr.fingerprint == fp &&
                    hdr.n_entries == m->n &&
                    hdr.total_size == (uint64_t)total_size &&
                    hdr.comp_count == comp_count) {
                    close(rfd);
                    m->msl_slab_maps[0] = wmap;
                    m->msl_slab_lens[0] = total_size;
                    m->msl_slab_n = 1;
                    m->msl_pslab_offs = offs;
                    m->msl_pslab_comp_total = comp_count;
                    atomic_store_explicit(&m->msl_pslab_comp_done, comp_count, memory_order_relaxed);
                    m->msl_pslab_fp = fp;
                    m->msl_pslab_total_size = total_size;
                    m->msl_pslab_published = 1;
                    atomic_store_explicit(&m->msl_pslab_state, 1, memory_order_release);
                    return 1;
                }
                munmap(wmap, total_size);
            }
        }
        close(rfd);
        (void)unlink(final_path);
    }

    // Cold Launch (Launch 1): verify free space >= 512 MiB + total_size via statvfs.
    struct statvfs svfs;
    if (statvfs(dir, &svfs) != 0) { free(offs); return -1; }
    uint64_t bsz = svfs.f_frsize ? (uint64_t)svfs.f_frsize : (uint64_t)svfs.f_bsize;
    if (!bsz || (uint64_t)total_size > UINT64_MAX - MSL_PSLAB_MIN_FREE) { free(offs); return -1; }
    uint64_t req_bytes = MSL_PSLAB_MIN_FREE + (uint64_t)total_size;
    uint64_t req_blocks = req_bytes / bsz + ((req_bytes % bsz) ? 1u : 0u);
    if ((uint64_t)svfs.f_bavail < req_blocks) { free(offs); return -1; }

    _Atomic uint8_t *entry = (_Atomic uint8_t *)calloc((size_t)m->n, sizeof(_Atomic uint8_t));
    if (!entry) { free(offs); return -1; }

    static _Atomic uint32_t g_msl_pslab_seq = 0;
    const int fl = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
    char tmp_path[1280];
    int fd = -1;
    for (int attempt = 0; attempt < 32; attempt++) {
        uint32_t seq = atomic_fetch_add_explicit(&g_msl_pslab_seq, 1u, memory_order_relaxed);
        int tw = snprintf(tmp_path, sizeof tmp_path, "%s/dm_msl_slab_%016llx.tmp.%ld.%u",
                          dir, (unsigned long long)fp, (long)getpid(), seq);
        if (tw <= 0 || (size_t)tw >= sizeof tmp_path) { free(entry); free(offs); return -1; }
#if TARGET_OS_IPHONE
        fd = open_dprotected_np(tmp_path, fl, 3, 0, 0600);
        if (fd < 0 && errno != EEXIST) fd = open(tmp_path, fl, 0600);
#else
        fd = open(tmp_path, fl, 0600);
#endif
        if (fd >= 0) break;
        if (errno != EEXIST) break;
    }
    if (fd < 0) { free(entry); free(offs); return -1; }

    msl_pslab_hdr init_hdr = {
        MSL_PSLAB_MAGIC, MSL_PSLAB_VERSION, 0u, fp, m->n, (uint64_t)total_size, comp_count
    };
    if (ftruncate(fd, (off_t)total_size) != 0 || !msl_pslab_pwrite_all(fd, &init_hdr, sizeof init_hdr, 0)) {
        close(fd);
        (void)unlink(tmp_path);
        free(entry);
        free(offs);
        return -1;
    }
    void *cmap = mmap(NULL, total_size, PROT_READ, MAP_SHARED, fd, 0);
    if (cmap == MAP_FAILED) {
        close(fd);
        (void)unlink(tmp_path);
        free(entry);
        free(offs);
        return -1;
    }
    char *tp_dup = strdup(tmp_path);
    char *fp_dup = strdup(final_path);
    if (!tp_dup || !fp_dup) {
        free(tp_dup);
        free(fp_dup);
        munmap(cmap, total_size);
        close(fd);
        (void)unlink(tmp_path);
        free(entry);
        free(offs);
        return -1;
    }

    {
        int expect = -1;
        if (!atomic_compare_exchange_strong_explicit(&m->msl_slab_fd, &expect, fd, memory_order_release, memory_order_relaxed)) {
            close(fd);
        }
    }
    m->msl_slab_maps[0] = cmap;
    m->msl_slab_lens[0] = total_size;
    m->msl_slab_n = 1;
    m->msl_pslab_offs = offs;
    m->msl_pslab_entry = entry;
    m->msl_pslab_comp_total = comp_count;
    atomic_store_explicit(&m->msl_pslab_comp_done, 0, memory_order_relaxed);
    m->msl_pslab_fp = fp;
    m->msl_pslab_total_size = total_size;
    m->msl_pslab_published = 0;
    m->msl_pslab_tmp_path = tp_dup;
    m->msl_pslab_final_path = fp_dup;
    atomic_store_explicit(&m->msl_pslab_state, 2, memory_order_release);
    return 2;
}

__attribute__((unused)) static void msl_pslab_publish(romfs_img *m) {
    pthread_mutex_lock(&m->msl_slab_mu);
    int fd = atomic_load_explicit(&m->msl_slab_fd, memory_order_acquire);
    if (fd >= 0) {
        msl_pslab_hdr hdr = {
            MSL_PSLAB_MAGIC, MSL_PSLAB_VERSION, 1u,
            m->msl_pslab_fp, m->n, (uint64_t)m->msl_pslab_total_size, m->msl_pslab_comp_total
        };
        if (msl_pslab_pwrite_all(fd, &hdr, sizeof hdr, 0) &&
            m->msl_pslab_tmp_path && m->msl_pslab_final_path &&
            rename(m->msl_pslab_tmp_path, m->msl_pslab_final_path) == 0) {
            m->msl_pslab_published = 1;
        }
        int cur = fd;
        if (atomic_compare_exchange_strong_explicit(&m->msl_slab_fd, &cur, -1, memory_order_acq_rel, memory_order_relaxed)) {
            close(fd);
        }
    }
    atomic_store_explicit(&m->msl_pslab_state, 1, memory_order_release);
    pthread_mutex_unlock(&m->msl_slab_mu);
}
#endif

// Map a compressed shader library entry into a read-only file-backed slab on Apple platforms:
//   - Persistent chain-stamped deterministic-offset slab (default, m->msl_slab_unit == 0):
//       Warm Launch (Launch 2+): single PROT_READ MAP_SHARED mmap -> O(1) lock-free lookup, 0 pwrite, 0 Zstd.
//       Cold Launch (Launch 1): parallel lock-free Zstd decode + direct pwrite to deterministic offset,
//                               atomic rename publish once all compressed entries are populated.
//   - Multi-slab unlinked rollover fallback (when m->msl_slab_unit != 0 or cache dir unavailable/low space),
//     with graceful owned==1 malloc fallback on any I/O failure.
__attribute__((unused)) static int msl_image_map_file(romfs_img *m, const img_ent *x, msl_map *out) {
    if (!m || !x || !x->b || !out) { errno = EINVAL; return 0; }
#ifndef __APPLE__
    return msl_image_map(m, x, out);
#else
    if (!(x->flags & IMG_ENT_COMP_MASK) ||
        __atomic_load_n(&m->cache_disabled, __ATOMIC_RELAXED) ||
        !m->e || x->b > (uint64_t)SIZE_MAX || x->b > (UINT64_C(1) << 47)) {
        return msl_image_map(m, x, out);
    }
    uintptr_t base_addr = (uintptr_t)m->e;
    uintptr_t x_addr = (uintptr_t)x;
    if (x_addr < base_addr ||
        (x_addr - base_addr) % sizeof(img_ent) != 0 ||
        (uint64_t)((x_addr - base_addr) / sizeof(img_ent)) >= m->n) {
        return msl_image_map(m, x, out);
    }
    size_t idx = (size_t)((x_addr - base_addr) / sizeof(img_ent));

    // Persistent chain-stamped deterministic-offset slab fast path (production default when msl_slab_unit == 0)
    if (m->msl_slab_unit == 0) {
        int pstate = atomic_load_explicit(&m->msl_pslab_state, memory_order_acquire);
        if (pstate == 0) {
            pthread_mutex_lock(&m->msl_slab_mu);
            pstate = atomic_load_explicit(&m->msl_pslab_state, memory_order_relaxed);
            if (pstate == 0) {
                pstate = msl_pslab_init_locked(m);
                if (pstate < 0) atomic_store_explicit(&m->msl_pslab_state, -1, memory_order_release);
            }
            pthread_mutex_unlock(&m->msl_slab_mu);
        }
        if (__builtin_expect(pstate == 1, 1)) {
            uint64_t off = m->msl_pslab_offs[idx];
            if (off >= (uint64_t)MSL_PSLAB_HDR_SIZE) {
                uint8_t *p = (uint8_t *)m->msl_slab_maps[0] + off;
                out->data = p;
                out->size = (size_t)x->b;
                out->base = p;
                out->base_len = 0;
                out->owned = 0;
                return 1;
            }
        } else if (pstate == 2) {
            uint64_t off = m->msl_pslab_offs[idx];
            if (off >= (uint64_t)MSL_PSLAB_HDR_SIZE) {
                size_t sz = (size_t)x->b;
                for (;;) {
                    uint8_t st = atomic_load_explicit(&m->msl_pslab_entry[idx], memory_order_acquire);
                    if (st == 2u) {
                        uint8_t *p = (uint8_t *)m->msl_slab_maps[0] + off;
                        out->data = p;
                        out->size = sz;
                        out->base = p;
                        out->base_len = 0;
                        out->owned = 0;
                        return 1;
                    }
                    if (st == 1u) {
                        sched_yield();
                        continue;
                    }
                    uint8_t expect = 0u;
                    if (atomic_compare_exchange_strong_explicit(&m->msl_pslab_entry[idx], &expect, 1u,
                                                                memory_order_acq_rel, memory_order_acquire)) {
                        size_t alloc_sz = sz < 16u ? 16u : sz;
                        void *tmp = malloc(alloc_sz);
                        if (!tmp) {
                            atomic_store_explicit(&m->msl_pslab_entry[idx], 0u, memory_order_release);
                            errno = ENOMEM;
                            return 0;
                        }
                        ssize_t got = romfs_image_read_ent(m, x, tmp, sz, 0);
                        if (got != (ssize_t)sz) {
                            int e = errno ? errno : EIO;
                            free(tmp);
                            atomic_store_explicit(&m->msl_pslab_entry[idx], 0u, memory_order_release);
                            errno = e;
                            return 0;
                        }
                        int fd = atomic_load_explicit(&m->msl_slab_fd, memory_order_acquire);
                        if (fd >= 0 && msl_pslab_pwrite_all(fd, tmp, sz, (off_t)off)) {
                            free(tmp);
                            atomic_store_explicit(&m->msl_pslab_entry[idx], 2u, memory_order_release);
                            uint64_t done = atomic_fetch_add_explicit(&m->msl_pslab_comp_done, 1u, memory_order_acq_rel) + 1u;
                            if (done == m->msl_pslab_comp_total) msl_pslab_publish(m);
                            uint8_t *p = (uint8_t *)m->msl_slab_maps[0] + off;
                            out->data = p;
                            out->size = sz;
                            out->base = p;
                            out->base_len = 0;
                            out->owned = 0;
                            return 1;
                        }
                        atomic_store_explicit(&m->msl_pslab_entry[idx], 0u, memory_order_release);
                        out->base = tmp;
                        out->base_len = sz;
                        out->data = tmp;
                        out->size = sz;
                        out->owned = 1;
                        return 1;
                    }
                }
            }
        }
    }

    // Fast lock-free warm hit (Wave 38 unlinked multi-slab rollover path)
    _Atomic uint64_t *slots = (_Atomic uint64_t *)atomic_load_explicit(&m->msl_slots_ptr, memory_order_acquire);
    if (slots) {
        uint64_t sv = atomic_load_explicit(&slots[idx], memory_order_acquire);
        if (sv & (UINT64_C(1) << 63)) {
            uint32_t sidx = (uint32_t)((sv >> 48) & 0x7fffu);
            size_t off = (size_t)(sv & ((UINT64_C(1) << 48) - 1u));
            uint8_t *p = (uint8_t *)m->msl_slab_maps[sidx] + off;
            out->data = p;
            out->size = (size_t)x->b;
            out->base = p;
            out->base_len = 0;
            out->owned = 0;
            return 1;
        }
    }

    // Parallel Zstd decode OUTSIDE msl_slab_mu
    size_t sz = (size_t)x->b;
    size_t alloc_sz = sz < 16u ? 16u : sz;
    void *tmp = malloc(alloc_sz);
    if (!tmp) { errno = ENOMEM; return 0; }
    ssize_t got = romfs_image_read_ent(m, x, tmp, sz, 0);
    if (got != (ssize_t)sz) {
        int e = errno ? errno : EIO;
        free(tmp);
        errno = e;
        return 0;
    }

    pthread_mutex_lock(&m->msl_slab_mu);
    slots = (_Atomic uint64_t *)atomic_load_explicit(&m->msl_slots_ptr, memory_order_relaxed);
    if (!slots) {
        slots = (_Atomic uint64_t *)calloc((size_t)m->n, sizeof(_Atomic uint64_t));
        if (!slots) goto fallback_malloc;
        atomic_store_explicit(&m->msl_slots_ptr, (void *)slots, memory_order_release);
    }
    {
        uint64_t sv = atomic_load_explicit(&slots[idx], memory_order_relaxed);
        if (sv & (UINT64_C(1) << 63)) {
            uint32_t sidx = (uint32_t)((sv >> 48) & 0x7fffu);
            size_t off = (size_t)(sv & ((UINT64_C(1) << 48) - 1u));
            uint8_t *p = (uint8_t *)m->msl_slab_maps[sidx] + off;
            pthread_mutex_unlock(&m->msl_slab_mu);
            free(tmp);
            out->data = p;
            out->size = sz;
            out->base = p;
            out->base_len = 0;
            out->owned = 0;
            return 1;
        }
    }

    size_t need = (sz + 15u) & ~(size_t)15u;
    if (need < sz) goto fallback_malloc;

    int cur_fd = atomic_load_explicit(&m->msl_slab_fd, memory_order_acquire);
    if (cur_fd < 0 ||
        m->msl_slab_n == 0 ||
        need > m->msl_slab_lens[m->msl_slab_n - 1u] - m->msl_slab_cur_off) {
        if (m->msl_slab_n >= (uint32_t)ROMFS_MSL_MAX_SLABS) goto fallback_malloc;
        char tmpdir_buf[1024];
        const char *tmpdir = getenv("TMPDIR");
        if (!tmpdir || !tmpdir[0]) {
            if (msl_pslab_cache_dir(tmpdir_buf, sizeof tmpdir_buf)) tmpdir = tmpdir_buf;
            else tmpdir = "/tmp";
        }
        struct statfs sfs;
        if (statfs(tmpdir, &sfs) != 0) goto fallback_malloc;
        if ((uint64_t)sfs.f_bavail * (uint64_t)sfs.f_bsize < (UINT64_C(512) << 20)) goto fallback_malloc;
        long pg_s = sysconf(_SC_PAGESIZE);
        size_t pg = pg_s > 0 ? (size_t)pg_s : 16384u;
        size_t unit = m->msl_slab_unit ? m->msl_slab_unit : (64u << 20);
        size_t slab_len = need > unit ? need : unit;
        if (slab_len > SIZE_MAX - (pg - 1u)) goto fallback_malloc;
        slab_len = (slab_len + pg - 1u) & ~(pg - 1u);
        if ((uint64_t)slab_len > ((UINT64_C(1) << 48) - 1u)) goto fallback_malloc;

        size_t dlen = strlen(tmpdir);
        while (dlen > 1u && tmpdir[dlen - 1u] == '/') dlen--;
        char path[1024];
        if (dlen >= sizeof path - 64u) goto fallback_malloc;

        static _Atomic uint32_t g_msl_slab_seq = 0;
        const int fl = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
        int fd = -1;
        for (int attempt = 0; attempt < 32; attempt++) {
            uint32_t seq = atomic_fetch_add_explicit(&g_msl_slab_seq, 1u, memory_order_relaxed);
            int nw = snprintf(path, sizeof path, "%.*s/dm_msl_slab_%ld_%u.bin",
                              (int)dlen, tmpdir, (long)getpid(), seq);
            if (nw <= 0 || (size_t)nw >= sizeof path) goto fallback_malloc;
#if TARGET_OS_IPHONE
            fd = open_dprotected_np(path, fl, 3, 0, 0600);
            if (fd < 0 && errno != EEXIST) fd = open(path, fl, 0600);
#else
            fd = open(path, fl, 0600);
#endif
            if (fd >= 0) {
                (void)unlink(path);
                break;
            }
            if (errno != EEXIST) break;
        }
        if (fd < 0) goto fallback_malloc;
        if (ftruncate(fd, (off_t)slab_len) != 0) {
            close(fd);
            goto fallback_malloc;
        }
        void *map = mmap(NULL, slab_len, PROT_READ, MAP_SHARED, fd, 0);
        if (map == MAP_FAILED) {
            close(fd);
            goto fallback_malloc;
        }
        int old_fd = atomic_load_explicit(&m->msl_slab_fd, memory_order_acquire);
        while (!atomic_compare_exchange_strong_explicit(&m->msl_slab_fd, &old_fd, fd, memory_order_acq_rel, memory_order_acquire)) {}
        if (old_fd >= 0) close(old_fd);
        cur_fd = fd;
        m->msl_slab_maps[m->msl_slab_n] = map;
        m->msl_slab_lens[m->msl_slab_n] = slab_len;
        m->msl_slab_n++;
        m->msl_slab_cur_off = 0;
    }

    size_t off = m->msl_slab_cur_off;
    size_t written = 0;
    while (written < sz) {
        ssize_t w = pwrite(cur_fd, (const uint8_t *)tmp + written,
                           sz - written, (off_t)(off + written));
        if (w < 0) {
            if (errno == EINTR) continue;
            goto fallback_malloc;
        }
        if (w == 0) goto fallback_malloc;
        written += (size_t)w;
    }
    m->msl_slab_cur_off = off + need;
    uint32_t sidx = m->msl_slab_n - 1u;
    uint64_t tag = (UINT64_C(1) << 63) | ((uint64_t)sidx << 48) | (uint64_t)off;
    atomic_store_explicit(&slots[idx], tag, memory_order_release);
    uint8_t *p = (uint8_t *)m->msl_slab_maps[sidx] + off;
    pthread_mutex_unlock(&m->msl_slab_mu);
    free(tmp);
    out->data = p;
    out->size = sz;
    out->base = p;
    out->base_len = 0;
    out->owned = 0;
    return 1;

fallback_malloc:
    pthread_mutex_unlock(&m->msl_slab_mu);
    out->base = tmp;
    out->base_len = sz;
    out->data = tmp;
    out->size = sz;
    out->owned = 1;
    return 1;
#endif
}
