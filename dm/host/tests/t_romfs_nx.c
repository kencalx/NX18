// Unit, concurrency, and conformance tests for DMROMFSN (version 4) and direct NXFormat (.nx)
// RomFS loading in dm/host/romfs_image.h.
// Covers:
//   - Castagnoli CRC-32C vectors
//   - Synthetic .nx builder with RAW + Zstd blocks, chunk sizes 64 KiB / 256 KiB / 1 MiB,
//     cross-file block dedup, empty files, nested dirs, multi-snapshot (base/update/DLC) selection
//   - Direct romfs_image_open("*.nx") and DMROMFSN index open (relative & absolute paths, CRC on/off)
//   - Dual-header generation fallback (damaged slot B -> valid slot A; damaged slot A -> valid slot B)
//   - CRC-32C corruption rejection with EIO (RAW and Zstd)
//   - Truncated .nx returning EIO without SIGBUS (RAW and Zstd)
//   - Zstd SPEC §7 single-frame violation rejection (trailing bytes, bad magic)
//   - 8-thread concurrent read stress test (RAW + Zstd + dedup + zcache + inflight dedup)
//   - Negative malformed DMROMFSN tests
//   - Full conformance pass over dm/tools/tests/fixtures/nx/fixture_index.json
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif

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

#include "romfs_image.h"

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d, errno=%d)\n", (label), __LINE__, errno); \
    } \
} while (0)

static void put_le16(uint8_t *p, uint16_t v) { memcpy(p, &v, 2); }
static void put_le32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void put_le64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

static uint64_t rng_next(uint64_t *s) {
    uint64_t x = *s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *s = x;
    return x * UINT64_C(0x2545F4914F6CDD1D);
}

static int write_all(const char *path, const void *buf, size_t len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return 0;
    const uint8_t *p = (const uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = write(fd, p + done, len - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { close(fd); return 0; }
        done += (size_t)n;
    }
    return close(fd) == 0;
}

static uint8_t *read_all(const char *path, size_t *out_len) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0) { close(fd); return NULL; }
    size_t sz = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(sz ? sz : 1);
    if (!buf) { close(fd); return NULL; }
    size_t got = 0;
    while (got < sz) {
        ssize_t n = read(fd, buf + got, sz - got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { free(buf); close(fd); return NULL; }
        got += (size_t)n;
    }
    close(fd);
    *out_len = sz;
    return buf;
}

// Find a path like "a.bin" or "sub/deep.bin" inside an opened romfs_img.
static const img_ent *find_ent(const romfs_img *m, const char *rel_path) {
    if (!m || !m->e || !m->n) return NULL;
    uint64_t cur = 0;
    const char *p = rel_path;
    while (*p == '/') p++;
    while (*p) {
        const char *sl = strchr(p, '/');
        size_t nlen = sl ? (size_t)(sl - p) : strlen(p);
        const img_ent *dir = &m->e[cur];
        if (dir->type != 0) return NULL;
        uint64_t lo = dir->a, hi = dir->a + dir->b;
        uint64_t found = UINT64_MAX;
        for (uint64_t k = lo; k < hi; k++) {
            if (m->e[k].nlen == nlen && memcmp(m->names + m->e[k].name, p, nlen) == 0) {
                found = k;
                break;
            }
        }
        if (found == UINT64_MAX) return NULL;
        cur = found;
        if (!sl) break;
        p = sl + 1;
        while (*p == '/') p++;
    }
    return &m->e[cur];
}

// ---- Minimal synthetic NX 0.2 archive builder ----

typedef struct {
    uint8_t *data;
    size_t len, cap;
} byte_buf;

static void bb_free(byte_buf *b) { free(b->data); b->data = NULL; b->len = b->cap = 0; }

static int bb_reserve(byte_buf *b, size_t extra) {
    if (b->len + extra <= b->cap) return 1;
    size_t nc = b->cap ? b->cap * 2u : 4096u;
    while (nc < b->len + extra) nc *= 2u;
    uint8_t *nd = (uint8_t *)realloc(b->data, nc);
    if (!nd) return 0;
    b->data = nd; b->cap = nc;
    return 1;
}

static int bb_append(byte_buf *b, const void *src, size_t n) {
    if (!n) return 1;
    if (!bb_reserve(b, n)) return 0;
    memcpy(b->data + b->len, src, n);
    b->len += n;
    return 1;
}

static int bb_zero(byte_buf *b, size_t n) {
    if (!n) return 1;
    if (!bb_reserve(b, n)) return 0;
    memset(b->data + b->len, 0, n);
    b->len += n;
    return 1;
}

static int bb_align(byte_buf *b, size_t a) {
    size_t rem = b->len % a;
    return rem ? bb_zero(b, a - rem) : 1;
}

typedef struct {
    const char *path;     // e.g. "romfs/a_raw.bin" or "romfs/sub/deep.bin"
    const uint8_t *data;
    size_t size;
    uint8_t log2;         // 16..20
    uint8_t codec;        // 0 = RAW, 1 = ZSTD, 2 = alternating RAW/ZSTD per chunk
    int share_with;       // >= 0: reuse exact block refs from file index `share_with`
} syn_file_spec;

typedef struct {
    uint8_t snap_type;    // 0=base, 1=update, 2=DLC, 3=standalone
    uint32_t version;
    const syn_file_spec *files;
    size_t nfiles;
    int include_empty_dir; // if 1, adds "romfs/empty_dir"
} syn_snap_spec;

typedef struct {
    char name[64];
    int is_dir;
    uint32_t target;      // dir index or file index
} tmp_ent;

typedef struct {
    tmp_ent *ents;
    size_t n, cap;
} tmp_dir;

static int tmp_dir_add(tmp_dir *d, const char *name, int is_dir, uint32_t target) {
    if (d->n == d->cap) {
        size_t nc = d->cap ? d->cap * 2u : 8u;
        tmp_ent *ne = (tmp_ent *)realloc(d->ents, nc * sizeof *ne);
        if (!ne) return 0;
        d->ents = ne; d->cap = nc;
    }
    tmp_ent *e = &d->ents[d->n++];
    memset(e, 0, sizeof *e);
    snprintf(e->name, sizeof e->name, "%s", name);
    e->is_dir = is_dir;
    e->target = target;
    return 1;
}

static int tmp_ent_cmp(const void *pa, const void *pb) {
    const tmp_ent *a = (const tmp_ent *)pa;
    const tmp_ent *b = (const tmp_ent *)pb;
    return strcmp(a->name, b->name);
}

static uint32_t ensure_dir_path(tmp_dir **dirs_io, size_t *ndirs_io, uint32_t root, const char *dir_path) {
    uint32_t cur = root;
    const char *p = dir_path;
    while (*p) {
        const char *sl = strchr(p, '/');
        size_t len = sl ? (size_t)(sl - p) : strlen(p);
        char comp[64];
        memcpy(comp, p, len); comp[len] = 0;
        uint32_t found = UINT32_MAX;
        for (size_t i = 0; i < (*dirs_io)[cur].n; i++) {
            if ((*dirs_io)[cur].ents[i].is_dir && strcmp((*dirs_io)[cur].ents[i].name, comp) == 0) {
                found = (*dirs_io)[cur].ents[i].target;
                break;
            }
        }
        if (found == UINT32_MAX) {
            uint32_t ni = (uint32_t)(*ndirs_io);
            tmp_dir *nd = (tmp_dir *)realloc(*dirs_io, (*ndirs_io + 1u) * sizeof *nd);
            if (!nd) return UINT32_MAX;
            *dirs_io = nd;
            memset(&(*dirs_io)[ni], 0, sizeof(tmp_dir));
            (*ndirs_io)++;
            if (!tmp_dir_add(&(*dirs_io)[cur], comp, 1, ni)) return UINT32_MAX;
            found = ni;
        }
        cur = found;
        if (!sl) break;
        p = sl + 1;
    }
    return cur;
}

typedef struct {
    char *path;
    uint8_t kind;
    uint32_t file_idx;
} id_node;

static int id_node_cmp(const void *pa, const void *pb) {
    const id_node *a = (const id_node *)pa;
    const id_node *b = (const id_node *)pb;
    return strcmp(a->path, b->path);
}

static void collect_id_nodes(const tmp_dir *dirs, uint32_t d, const char *pre,
                             id_node **arr, size_t *n, size_t *cap) {
    for (size_t i = 0; i < dirs[d].n; i++) {
        const tmp_ent *e = &dirs[d].ents[i];
        size_t plen = strlen(pre);
        size_t elen = strlen(e->name);
        size_t need = plen + (plen ? 1u : 0u) + elen + 1u;
        char *p = (char *)malloc(need);
        if (plen) snprintf(p, need, "%s/%s", pre, e->name);
        else memcpy(p, e->name, elen + 1u);
        if (*n == *cap) {
            *cap = *cap ? (*cap * 2u) : 32u;
            *arr = (id_node *)realloc(*arr, *cap * sizeof **arr);
        }
        (*arr)[(*n)++] = (id_node){ p, e->is_dir ? 1u : 2u, e->is_dir ? 0u : e->target };
        if (e->is_dir) collect_id_nodes(dirs, e->target, p, arr, n, cap);
    }
}

typedef struct {
    uint64_t data_end;
    uint64_t generation;
    dm_nx_blk *blocks;
    uint32_t nblocks;
    uint32_t *refs;
    uint32_t nrefs;
    uint32_t *checks;
    uint32_t nchecks;
    uint8_t snap_identity[32];
    uint32_t *file_first_ref;
    uint32_t file_count;
} built_nx_info;

static void built_nx_info_free(built_nx_info *info) {
    free(info->blocks);
    free(info->refs);
    free(info->checks);
    free(info->file_first_ref);
    memset(info, 0, sizeof *info);
}

// Build a valid NX 0.2 archive on disk with one application and `nsnaps` snapshots.
static int build_synthetic_nx(
    const char *out_path,
    uint64_t app_id,
    uint64_t generation,
    const syn_snap_spec *snaps,
    size_t nsnaps,
    built_nx_info *out_info
) {
    memset(out_info, 0, sizeof *out_info);
    byte_buf img = {0};
    if (!bb_zero(&img, ROMFS_NX_DATA_START)) return 0;

    dm_nx_blk *blocks = NULL;
    uint32_t nblocks = 0, bcap = 0;
    uint32_t *checks = NULL;
    uint32_t nchecks = 0, ccap = 0;
    uint32_t *refs = NULL;
    uint32_t nrefs = 0, rcap = 0;

    typedef struct {
        uint64_t size;
        uint32_t first_ref, count;
        uint8_t log2;
        uint8_t sha256[32];
    } b_file;
    b_file *files = NULL;
    uint32_t nfiles = 0, fcap = 0;

    tmp_dir *dirs = NULL;
    size_t ndirs = 0;

    uint32_t snap_roots[16];
    uint64_t snap_logical[16];
    uint8_t snap_ids[16][32];
    int has_base = 0, has_dlc = 0, any_prog = 0;

    for (size_t si = 0; si < nsnaps; si++) {
        if (snaps[si].snap_type == 0) has_base = 1;
        if (snaps[si].snap_type == 2) has_dlc = 1;
        if (snaps[si].snap_type != 2) any_prog = 1;

        uint32_t root_d = (uint32_t)ndirs;
        dirs = (tmp_dir *)realloc(dirs, (ndirs + 1u) * sizeof *dirs);
        memset(&dirs[root_d], 0, sizeof(tmp_dir));
        ndirs++;
        snap_roots[si] = root_d;
        snap_logical[si] = 0;

        if (snaps[si].include_empty_dir) {
            (void)ensure_dir_path(&dirs, &ndirs, root_d, "romfs/empty_dir");
        }

        uint32_t base_fidx = nfiles;
        for (size_t fi = 0; fi < snaps[si].nfiles; fi++) {
            const syn_file_spec *fs = &snaps[si].files[fi];
            uint32_t fidx = nfiles++;
            if (nfiles > fcap) {
                fcap = fcap ? fcap * 2u : 16u;
                files = (b_file *)realloc(files, fcap * sizeof *files);
            }
            b_file *bf = &files[fidx];
            memset(bf, 0, sizeof *bf);
            bf->size = fs->size;
            bf->log2 = fs->log2;
            bf->first_ref = nrefs;
            romfs_sha256(fs->data, fs->size, bf->sha256);
            snap_logical[si] += fs->size;

            uint64_t chunk_sz = UINT64_C(1) << fs->log2;
            uint32_t nchunks = fs->size ? (uint32_t)(((fs->size - 1u) >> fs->log2) + 1u) : 0u;
            bf->count = nchunks;

            if (fs->share_with >= 0) {
                const b_file *srcf = &files[base_fidx + (uint32_t)fs->share_with];
                for (uint32_t k = 0; k < srcf->count; k++) {
                    if (nrefs == rcap) { rcap = rcap ? rcap * 2u : 32u; refs = (uint32_t *)realloc(refs, rcap * sizeof(uint32_t)); }
                    refs[nrefs++] = refs[srcf->first_ref + k];
                }
            } else {
                for (uint32_t k = 0; k < nchunks; k++) {
                    size_t off = (size_t)((uint64_t)k * chunk_sz);
                    size_t clen = fs->size - off;
                    if (clen > (size_t)chunk_sz) clen = (size_t)chunk_sz;

                    if (!bb_align(&img, 16u)) return 0;
                    uint64_t blk_off = (uint64_t)img.len;
                    uint8_t use_codec = (fs->codec == 2u) ? (uint8_t)(k & 1u) : fs->codec;
                    uint32_t stored_sz = (uint32_t)clen;
                    if (use_codec == 1u) {
#ifdef DM_ZSTD
                        size_t bound = ZSTD_compressBound(clen);
                        uint8_t *cb = (uint8_t *)malloc(bound);
                        size_t cs = ZSTD_compress(cb, bound, fs->data + off, clen, 3);
                        if (ZSTD_isError(cs) || cs == 0 || cs > (size_t)ROMFS_NX_STORED_MAX) { free(cb); return 0; }
                        if (!bb_append(&img, cb, cs)) { free(cb); return 0; }
                        stored_sz = (uint32_t)cs;
                        free(cb);
#else
                        use_codec = 0;
                        if (!bb_append(&img, fs->data + off, clen)) return 0;
#endif
                    } else {
                        if (!bb_append(&img, fs->data + off, clen)) return 0;
                    }

                    uint32_t first_chk = nchecks;
                    uint32_t nslices = (uint32_t)((clen + ROMFS_NX_CHECK_SIZE - 1u) >> 14);
                    for (uint32_t s = 0; s < nslices; s++) {
                        size_t so = (size_t)s << 14;
                        size_t sl = clen - so;
                        if (sl > (size_t)ROMFS_NX_CHECK_SIZE) sl = (size_t)ROMFS_NX_CHECK_SIZE;
                        if (nchecks == ccap) { ccap = ccap ? ccap * 2u : 64u; checks = (uint32_t *)realloc(checks, ccap * sizeof(uint32_t)); }
                        checks[nchecks++] = romfs_crc32c(fs->data + off + so, sl);
                    }
                    uint32_t bid = nblocks++;
                    if (nblocks > bcap) { bcap = bcap ? bcap * 2u : 32u; blocks = (dm_nx_blk *)realloc(blocks, bcap * sizeof *blocks); }
                    blocks[bid] = (dm_nx_blk){ blk_off, stored_sz, (uint32_t)clen, use_codec, 0, 0, first_chk };
                    if (nrefs == rcap) { rcap = rcap ? rcap * 2u : 32u; refs = (uint32_t *)realloc(refs, rcap * sizeof(uint32_t)); }
                    refs[nrefs++] = bid;
                }
            }

            // Insert file into snapshot directory tree
            const char *last_sl = strrchr(fs->path, '/');
            uint32_t parent_d = root_d;
            const char *fname = fs->path;
            if (last_sl) {
                char dpath[256];
                size_t dl = (size_t)(last_sl - fs->path);
                memcpy(dpath, fs->path, dl); dpath[dl] = 0;
                parent_d = ensure_dir_path(&dirs, &ndirs, root_d, dpath);
                fname = last_sl + 1;
            }
            tmp_dir_add(&dirs[parent_d], fname, 0, fidx);
        }
    }

    for (size_t d = 0; d < ndirs; d++) {
        if (dirs[d].n > 1u) qsort(dirs[d].ents, dirs[d].n, sizeof(tmp_ent), tmp_ent_cmp);
    }

    uint64_t data_off = nblocks ? (uint64_t)ROMFS_NX_DATA_START : 0u;
    uint64_t data_size = nblocks ? ((uint64_t)img.len - (uint64_t)ROMFS_NX_DATA_START) : 0u;
    uint64_t data_end = nblocks ? (data_off + data_size) : (uint64_t)ROMFS_NX_DATA_START;

    // Compute snapshot identities
    for (size_t si = 0; si < nsnaps; si++) {
        id_node *nodes = NULL;
        size_t nn = 0, nc = 0;
        nc = 32;
        nodes = (id_node *)malloc(nc * sizeof *nodes);
        nodes[nn++] = (id_node){ strdup(""), 1u, 0u };
        collect_id_nodes(dirs, snap_roots[si], "", &nodes, &nn, &nc);
        qsort(nodes, nn, sizeof *nodes, id_node_cmp);

        romfs_sha256_ctx sc;
        romfs_sha256_init(&sc);
        uint8_t pre[15 + 44];
        memset(pre, 0, sizeof pre);
        memcpy(pre, "NX-SNAPSHOT-ID\0", 15);
        put_le16(pre + 15, 3u);
        pre[17] = 1u;   // Switch 1
        put_le64(pre + 18, app_id);
        uint64_t pid = (snaps[si].snap_type == 2u) ? UINT64_MAX : app_id;
        put_le64(pre + 26, pid);
        pre[34] = snaps[si].snap_type;
        put_le32(pre + 35, snaps[si].version);
        put_le32(pre + 55, (uint32_t)nn);
        romfs_sha256_update(&sc, pre, sizeof pre);
        for (size_t i = 0; i < nn; i++) {
            uint8_t nh[5];
            uint32_t pl = (uint32_t)strlen(nodes[i].path);
            nh[0] = nodes[i].kind;
            put_le32(nh + 1, pl);
            romfs_sha256_update(&sc, nh, 5);
            if (pl) romfs_sha256_update(&sc, nodes[i].path, pl);
            if (nodes[i].kind == 2u) {
                uint8_t fb[8];
                put_le64(fb, files[nodes[i].file_idx].size);
                romfs_sha256_update(&sc, fb, 8);
                romfs_sha256_update(&sc, files[nodes[i].file_idx].sha256, 32);
            }
            free(nodes[i].path);
        }
        free(nodes);
        romfs_sha256_final(snap_ids[si], &sc);
    }

    // Build Catalog (NXCT)
    byte_buf cat = {0};
    bb_zero(&cat, 128);
    uint64_t app_off = cat.len;
    uint32_t nprogs = any_prog ? 1u : 0u;
    uint8_t app_rec[80];
    memset(app_rec, 0, sizeof app_rec);
    put_le64(app_rec + 0, app_id);
    app_rec[8] = 1u;   // Switch 1
    app_rec[9] = (uint8_t)((has_base ? 1u : 0u) | (has_dlc ? 2u : 0u));
    put_le32(app_rec + 12, nprogs ? 0u : ROMFS_NX_NO);
    put_le32(app_rec + 16, nprogs);
    put_le32(app_rec + 20, 0u);
    put_le32(app_rec + 24, (uint32_t)nsnaps);
    put_le32(app_rec + 28, ROMFS_NX_NO);   // title
    put_le32(app_rec + 36, ROMFS_NX_NO);   // pub
    put_le32(app_rec + 44, ROMFS_NX_NO);   // icon
    put_le32(app_rec + 56, ROMFS_NX_NO);   // nacp
    put_le32(app_rec + 60, ROMFS_NX_NO);   // opaque_first
    put_le32(app_rec + 68, ROMFS_NX_NO);   // meta_snap
    bb_append(&cat, app_rec, sizeof app_rec);

    uint64_t prog_off = 0;
    if (nprogs) {
        bb_align(&cat, 8);
        prog_off = cat.len;
        uint32_t p_nsnaps = 0;
        for (size_t si = 0; si < nsnaps; si++) if (snaps[si].snap_type != 2u) p_nsnaps++;
        uint8_t prog_rec[64];
        memset(prog_rec, 0, sizeof prog_rec);
        put_le64(prog_rec + 0, app_id);
        put_le32(prog_rec + 8, 0u);
        put_le32(prog_rec + 32, 0u);
        put_le32(prog_rec + 36, p_nsnaps);
        put_le32(prog_rec + 40, ROMFS_NX_NO);
        bb_append(&cat, prog_rec, sizeof prog_rec);
    }

    bb_align(&cat, 8);
    uint64_t snap_off = cat.len;
    for (size_t si = 0; si < nsnaps; si++) {
        uint8_t srec[120];
        memset(srec, 0, sizeof srec);
        put_le32(srec + 0, snaps[si].snap_type == 2u ? ROMFS_NX_NO : 0u);
        srec[4] = snaps[si].snap_type;
        put_le32(srec + 8, snaps[si].version);
        put_le32(srec + 12, snap_roots[si]);
        put_le64(srec + 16, snap_logical[si]);
        put_le32(srec + 24, ROMFS_NX_NO);   // display_version
        memcpy(srec + 56, snap_ids[si], 32);
        bb_append(&cat, srec, sizeof srec);
    }
    bb_align(&cat, 8);
    uint64_t pool_off = cat.len;
    // Patch Catalog header
    memcpy(cat.data + 0, "NXCT", 4);
    put_le16(cat.data + 4, 1u);
    put_le16(cat.data + 6, 128u);
    put_le64(cat.data + 8, (uint64_t)cat.len);
    put_le32(cat.data + 20, 1u);
    put_le32(cat.data + 24, nprogs);
    put_le32(cat.data + 28, (uint32_t)nsnaps);
    put_le64(cat.data + 48, app_off);
    put_le64(cat.data + 56, prog_off);
    put_le64(cat.data + 64, snap_off);
    put_le64(cat.data + 96, pool_off);
    put_le64(cat.data + 104, 0u);

    // Build Manifest (NXMF)
    uint32_t total_ents = 0;
    for (size_t d = 0; d < ndirs; d++) total_ents += (uint32_t)dirs[d].n;
    byte_buf man = {0};
    bb_zero(&man, 96);
    uint64_t dir_off = man.len;
    uint32_t ecur = 0;
    for (size_t d = 0; d < ndirs; d++) {
        uint8_t dr[16] = {0};
        put_le32(dr + 0, ecur);
        put_le32(dr + 4, (uint32_t)dirs[d].n);
        bb_append(&man, dr, 16);
        ecur += (uint32_t)dirs[d].n;
    }
    uint64_t file_off = 0;
    if (nfiles) {
        bb_align(&man, 8);
        file_off = man.len;
        for (uint32_t i = 0; i < nfiles; i++) {
            uint8_t fr[64] = {0};
            put_le64(fr + 0, files[i].size);
            put_le32(fr + 8, files[i].first_ref);
            put_le32(fr + 12, files[i].count);
            fr[16] = files[i].log2;
            memcpy(fr + 20, files[i].sha256, 32);
            bb_append(&man, fr, 64);
        }
    }
    uint64_t ent_off = 0;
    if (total_ents) {
        bb_align(&man, 8);
        ent_off = man.len;
        bb_zero(&man, (size_t)total_ents * 24u);
    }
    uint64_t ref_off = 0;
    if (nrefs) {
        bb_align(&man, 4);
        ref_off = man.len;
        bb_append(&man, refs, (size_t)nrefs * sizeof(uint32_t));
    }
    bb_align(&man, 8);
    uint64_t path_off = man.len;
    uint32_t ei = 0;
    for (size_t d = 0; d < ndirs; d++) {
        for (size_t j = 0; j < dirs[d].n; j++) {
            const tmp_ent *e = &dirs[d].ents[j];
            uint64_t noff = (uint64_t)man.len;
            uint32_t nlen = (uint32_t)strlen(e->name);
            bb_append(&man, e->name, nlen);
            uint8_t *er = man.data + ent_off + (uint64_t)ei * 24u;
            put_le64(er + 0, noff);
            put_le32(er + 8, nlen);
            put_le32(er + 12, e->target);
            er[16] = e->is_dir ? 1u : 2u;
            ei++;
        }
    }
    uint64_t path_size = (uint64_t)man.len - path_off;
    memcpy(man.data + 0, "NXMF", 4);
    put_le16(man.data + 4, 1u);
    put_le16(man.data + 6, 96u);
    put_le64(man.data + 8, (uint64_t)man.len);
    put_le32(man.data + 16, (uint32_t)ndirs);
    put_le32(man.data + 20, nfiles);
    put_le32(man.data + 24, total_ents);
    put_le32(man.data + 28, nrefs);
    put_le64(man.data + 32, dir_off);
    put_le64(man.data + 40, file_off);
    put_le64(man.data + 48, ent_off);
    put_le64(man.data + 56, ref_off);
    put_le64(man.data + 64, path_off);
    put_le64(man.data + 72, path_size);

    // Append tail: Catalog -> Manifest -> BlockIndex -> Integrity
    bb_align(&img, 16);
    uint64_t cat_off = img.len;
    bb_append(&img, cat.data, cat.len);
    bb_align(&img, 16);
    uint64_t man_off = img.len;
    bb_append(&img, man.data, man.len);
    uint64_t idx_off = 0, integ_off = 0, integ_size = 0;
    if (nblocks) {
        bb_align(&img, 16);
        idx_off = img.len;
        bb_append(&img, blocks, (size_t)nblocks * sizeof(dm_nx_blk));
        bb_align(&img, 16);
        integ_off = img.len;
        integ_size = (uint64_t)nchecks * sizeof(uint32_t);
        bb_append(&img, checks, (size_t)integ_size);
    }
    uint64_t archive_size = img.len;

    uint8_t cat_sha[32], man_sha[32], idx_sha[32];
    romfs_sha256(cat.data, cat.len, cat_sha);
    romfs_sha256(man.data, man.len, man_sha);
    {
        romfs_sha256_ctx sc;
        romfs_sha256_init(&sc);
        if (nblocks) romfs_sha256_update(&sc, blocks, (size_t)nblocks * sizeof(dm_nx_blk));
        if (nchecks) romfs_sha256_update(&sc, checks, (size_t)nchecks * sizeof(uint32_t));
        romfs_sha256_final(idx_sha, &sc);
    }

    uint8_t hdr[256] = {0};
    memcpy(hdr + 0, "NXAR", 4);
    put_le16(hdr + 4, 0u);
    put_le16(hdr + 6, 2u);
    put_le32(hdr + 8, 256u);
    put_le16(hdr + 12, 1u);
    put_le16(hdr + 14, 0u);
    put_le64(hdr + 16, archive_size);
    put_le64(hdr + 24, cat_off);
    put_le64(hdr + 32, (uint64_t)cat.len);
    put_le64(hdr + 40, 0u);
    put_le64(hdr + 48, 0u);
    put_le64(hdr + 56, data_off);
    put_le64(hdr + 64, data_size);
    put_le64(hdr + 72, man_off);
    put_le64(hdr + 80, (uint64_t)man.len);
    put_le64(hdr + 88, idx_off);
    put_le64(hdr + 96, (uint64_t)nblocks);
    put_le64(hdr + 104, integ_off);
    put_le64(hdr + 112, integ_size);
    memcpy(hdr + 120, cat_sha, 32);
    memcpy(hdr + 152, man_sha, 32);
    memcpy(hdr + 184, idx_sha, 32);
    put_le64(hdr + 216, generation);
    put_le32(hdr + 224, ROMFS_NX_CHECK_SIZE);
    put_le32(hdr + 252, romfs_crc32c(hdr, 252));

    memcpy(img.data + 0, hdr, 256);
    memcpy(img.data + ROMFS_NX_PAGE, hdr, 256);

    int wrote = write_all(out_path, img.data, img.len);

    out_info->data_end = data_end;
    out_info->generation = generation;
    out_info->blocks = blocks;
    out_info->nblocks = nblocks;
    out_info->refs = refs;
    out_info->nrefs = nrefs;
    out_info->checks = checks;
    out_info->nchecks = nchecks;
    memcpy(out_info->snap_identity, snap_ids[nsnaps - 1u], 32);
    out_info->file_first_ref = nfiles ? (uint32_t *)malloc(nfiles * sizeof(uint32_t)) : NULL;
    out_info->file_count = nfiles;
    for (uint32_t i = 0; i < nfiles; i++) out_info->file_first_ref[i] = files[i].first_ref;

    for (size_t d = 0; d < ndirs; d++) free(dirs[d].ents);
    free(dirs);
    free(files);
    bb_free(&cat);
    bb_free(&man);
    bb_free(&img);
    return wrote;
}

// Build a DMROMFSN (v4) index file from a built_nx_info + flat sorted file list.
typedef struct {
    const char *name;
    uint64_t size;
    uint32_t first_ref;
    uint8_t log2;
    uint8_t flags;
} nx_idx_file;

static int write_dmromfsn(
    const char *idx_path,
    const char *nx_rel_or_abs,
    uint64_t nx_generation,
    uint64_t nx_data_end,
    const dm_nx_blk *blocks, uint32_t nblocks,
    const uint32_t *refs, uint32_t nrefs,
    const uint32_t *checks, uint32_t nchecks,
    const uint8_t snap_id[32],
    uint32_t nx_flags,
    const nx_idx_file *files, size_t nfiles
) {
    byte_buf out = {0};
    bb_zero(&out, 512);
    uint64_t blocks_off = 0, refs_off = 0, checks_off = 0;
    if (nblocks) {
        bb_align(&out, 16);
        blocks_off = out.len;
        bb_append(&out, blocks, (size_t)nblocks * sizeof(dm_nx_blk));
    }
    if (nrefs) {
        bb_align(&out, 16);
        refs_off = out.len;
        bb_append(&out, refs, (size_t)nrefs * sizeof(uint32_t));
    }
    if (nchecks) {
        bb_align(&out, 16);
        checks_off = out.len;
        bb_append(&out, checks, (size_t)nchecks * sizeof(uint32_t));
    }
    bb_align(&out, 16);
    uint64_t idx_off = out.len;
    uint64_t count = 1u + (uint64_t)nfiles;
    size_t pool_len = 0;
    for (size_t i = 0; i < nfiles; i++) pool_len += strlen(files[i].name);
    size_t idx_size = (size_t)(count * sizeof(img_ent)) + pool_len;
    bb_zero(&out, idx_size);

    img_ent *ents = (img_ent *)(out.data + idx_off);
    char *names = (char *)(out.data + idx_off + count * sizeof(img_ent));
    ents[0].a = 1u; ents[0].b = (uint64_t)nfiles; ents[0].type = 0; ents[0].flags = 0;
    uint32_t noff = 0;
    for (size_t i = 0; i < nfiles; i++) {
        size_t nl = strlen(files[i].name);
        memcpy(names + noff, files[i].name, nl);
        ents[1u + i].a = ((uint64_t)files[i].first_ref) | (((uint64_t)files[i].log2) << 32);
        ents[1u + i].b = files[i].size;
        ents[1u + i].name = noff;
        ents[1u + i].nlen = (uint16_t)nl;
        ents[1u + i].type = 1;
        ents[1u + i].flags = files[i].flags;
        noff += (uint32_t)nl;
    }

    size_t plen = strlen(nx_rel_or_abs);
    memcpy(out.data + 0, "DMROMFSN", 8);
    put_le64(out.data + 8, idx_off);
    put_le64(out.data + 16, (uint64_t)idx_size);
    put_le64(out.data + 24, count);
    put_le64(out.data + 32, nx_generation);
    put_le64(out.data + 40, nx_data_end);
    put_le32(out.data + 48, nblocks);
    put_le32(out.data + 52, nrefs);
    put_le32(out.data + 56, nchecks);
    put_le32(out.data + 60, (uint32_t)plen);
    put_le64(out.data + 64, blocks_off);
    put_le64(out.data + 72, refs_off);
    put_le64(out.data + 80, checks_off);
    if (snap_id) memcpy(out.data + 88, snap_id, 32);
    put_le32(out.data + 120, nx_flags);
    put_le32(out.data + 124, 0u);
    if (plen <= 383u) memcpy(out.data + 128, nx_rel_or_abs, plen);

    int ok = write_all(idx_path, out.data, out.len);
    bb_free(&out);
    return ok;
}

typedef struct {
    romfs_img *m;
    const img_ent *ents[5];
    const uint8_t *expect[5];
    size_t sizes[5];
    int nents;
    uint32_t tid;
    int ok;
} stress_ctx;

static void *stress_worker(void *arg) {
    stress_ctx *c = (stress_ctx *)arg;
    uint64_t seed = UINT64_C(0x9e3779b97f4a7c15) ^ ((uint64_t)c->tid << 32);
    uint8_t *buf = (uint8_t *)malloc(300000);
    if (!buf) { c->ok = 0; return NULL; }
    c->ok = 1;
    for (int iter = 0; iter < 250; iter++) {
        int fi = (int)(rng_next(&seed) % (uint64_t)c->nents);
        size_t fsz = c->sizes[fi];
        if (fsz == 0) {
            ssize_t r = romfs_image_read_ent(c->m, c->ents[fi], buf, 16, 0);
            if (r != 0) { c->ok = 0; break; }
            continue;
        }
        uint64_t off = rng_next(&seed) % (uint64_t)fsz;
        size_t max_len = fsz - (size_t)off;
        size_t req = (iter % 4 == 0) ? (1u + (size_t)(rng_next(&seed) % 270000u))
                                     : (1u + (size_t)(rng_next(&seed) % 8192u));
        if (req > 300000u) req = 300000u;
        if (req > max_len) req = max_len;
        ssize_t got = romfs_image_read_ent(c->m, c->ents[fi], buf, req, off);
        if (got != (ssize_t)req || memcmp(buf, c->expect[fi] + off, req) != 0) {
            c->ok = 0;
            break;
        }
    }
    free(buf);
    return NULL;
}

typedef struct {
    romfs_img *m;
    const img_ent *ent;
    const uint8_t *expect;
    uint64_t off;
    size_t len;
    int ok;
} par8_ctx;

static void *par8_worker(void *arg) {
    par8_ctx *c = (par8_ctx *)arg;
    uint8_t *buf = (uint8_t *)malloc(c->len);
    if (!buf) { c->ok = 0; return NULL; }
    c->ok = 1;
    for (int iter = 0; iter < 8; iter++) {
        ssize_t got = romfs_image_read_ent(c->m, c->ent, buf, c->len, c->off);
        if (got != (ssize_t)c->len || memcmp(buf, c->expect + c->off, c->len) != 0) {
            c->ok = 0;
            break;
        }
        // Exercise cross-chunk overlapping reads starting mid-chunk.
        if (c->len > 65540u) {
            uint64_t o2 = c->off + 32761u;
            size_t l2 = c->len - 32761u;
            got = romfs_image_read_ent(c->m, c->ent, buf, l2, o2);
            if (got != (ssize_t)l2 || memcmp(buf, c->expect + o2, l2) != 0) {
                c->ok = 0;
                break;
            }
        }
    }
    free(buf);
    return NULL;
}

static void verify_synthetic_reads(romfs_img *m, const uint8_t *d_raw, size_t s_raw,
                                   const uint8_t *d_zstd, size_t s_zstd,
                                   const uint8_t *d_mix, size_t s_mix,
                                   const uint8_t *d_big, size_t s_big,
                                   const char *prefix_dir, const char *label) {
    CHECK(m != NULL, label);
    if (!m) return;
    CHECK(m->version == 4, "version == 4");
    CHECK(m->map == NULL && m->idx_map == NULL && m->e_mapped == 0, "NX image never mmapped");

    char p_raw[128], p_zstd[128], p_dup[128], p_mix[128], p_big[128], p_empty[128];
    snprintf(p_raw, sizeof p_raw, "%sa_raw.bin", prefix_dir);
    snprintf(p_zstd, sizeof p_zstd, "%sb_zstd.bin", prefix_dir);
    snprintf(p_dup, sizeof p_dup, "%sc_dup_zstd.bin", prefix_dir);
    snprintf(p_mix, sizeof p_mix, "%sd_mix_256k.bin", prefix_dir);
    snprintf(p_big, sizeof p_big, "%se_big_1m.bin", prefix_dir);
    snprintf(p_empty, sizeof p_empty, "%sf_empty.bin", prefix_dir);

    const img_ent *e_raw = find_ent(m, p_raw);
    const img_ent *e_zstd = find_ent(m, p_zstd);
    const img_ent *e_dup = find_ent(m, p_dup);
    const img_ent *e_mix = find_ent(m, p_mix);
    const img_ent *e_big = find_ent(m, p_big);
    const img_ent *e_empty = find_ent(m, p_empty);
    CHECK(e_raw && e_zstd && e_dup && e_mix && e_big && e_empty, "all synthetic entries found");
    if (!e_raw || !e_zstd || !e_dup || !e_mix || !e_big || !e_empty) return;

    // Empty file read
    uint8_t zbuf[16];
    CHECK(romfs_image_read_ent(m, e_empty, zbuf, sizeof zbuf, 0) == 0, "empty file returns 0");

    // Full reads across all files + EOF clamp
    uint8_t *buf = (uint8_t *)malloc(s_big + 1024);
    CHECK(buf != NULL, "malloc read buf");
    if (buf) {
        CHECK(romfs_image_read_ent(m, e_raw, buf, s_raw + 50, 0) == (ssize_t)s_raw &&
              memcmp(buf, d_raw, s_raw) == 0, "RAW multi-chunk full read + EOF clamp");
        CHECK(romfs_image_read_ent(m, e_zstd, buf, s_zstd, 0) == (ssize_t)s_zstd &&
              memcmp(buf, d_zstd, s_zstd) == 0, "Zstd multi-chunk full read");
        CHECK(romfs_image_read_ent(m, e_dup, buf, s_zstd, 0) == (ssize_t)s_zstd &&
              memcmp(buf, d_zstd, s_zstd) == 0, "Deduped Zstd file matches original");
        CHECK(romfs_image_read_ent(m, e_mix, buf, s_mix, 0) == (ssize_t)s_mix &&
              memcmp(buf, d_mix, s_mix) == 0, "Mixed RAW+Zstd 256 KiB chunks full read");
        romfs_image_set_prefetch(m, 1);
        CHECK(romfs_image_read_ent(m, e_big, buf, s_big, 0) == (ssize_t)s_big &&
              memcmp(buf, d_big, s_big) == 0, "1 MiB chunk multi-block read with async_prefetch");
        romfs_image_set_prefetch(m, 0);

        // Cross-16KiB-CRC-slice and cross-64KiB/256KiB/1MiB-chunk unaligned reads
        const struct { const img_ent *e; const uint8_t *exp; uint64_t off; size_t len; } slices[] = {
            { e_raw,  d_raw,  16380, 12 },
            { e_raw,  d_raw,  65530, 32 },
            { e_zstd, d_zstd, 16383, 50000 },
            { e_dup,  d_zstd, 65535, 17 },
            { e_mix,  d_mix,  262140, 20000 },
            { e_big,  d_big,  1048570, 32780 },
        };
        for (size_t i = 0; i < sizeof(slices) / sizeof(slices[0]); i++) {
            ssize_t g = romfs_image_read_ent(m, slices[i].e, buf, slices[i].len, slices[i].off);
            CHECK(g == (ssize_t)slices[i].len && memcmp(buf, slices[i].exp + slices[i].off, slices[i].len) == 0,
                  "cross-boundary unaligned slice matches");
        }
        free(buf);
    }

    // 8-thread concurrent read stress test
    pthread_t th[8];
    stress_ctx ctx[8];
    for (int t = 0; t < 8; t++) {
        ctx[t] = (stress_ctx){
            .m = m,
            .ents = { e_raw, e_zstd, e_dup, e_mix, e_big },
            .expect = { d_raw, d_zstd, d_zstd, d_mix, d_big },
            .sizes = { s_raw, s_zstd, s_zstd, s_mix, s_big },
            .nents = 5,
            .tid = (uint32_t)t,
            .ok = 0,
        };
        CHECK(pthread_create(&th[t], NULL, stress_worker, &ctx[t]) == 0, "pthread_create stress");
    }
    for (int t = 0; t < 8; t++) {
        pthread_join(th[t], NULL);
        CHECK(ctx[t].ok == 1, "8-thread concurrent read worker byte-exact match");
    }
}

// Parse fixture_index.json and test every single conformance fixture.
static void run_conformance_fixtures(void) {
    const char *fdir = "dm/tools/tests/fixtures/nx";
    char jpath[512];
    snprintf(jpath, sizeof jpath, "%s/fixture_index.json", fdir);
    size_t jlen = 0;
    uint8_t *jraw = read_all(jpath, &jlen);
    CHECK(jraw != NULL && jlen > 0, "read fixture_index.json");
    if (!jraw) return;

    char *json = (char *)malloc(jlen + 1u);
    memcpy(json, jraw, jlen);
    json[jlen] = '\0';
    free(jraw);

    int total_fix = 0, accept_ok = 0, reject_ok = 0, full_verify_ok = 0;
    const char *p = json;
    while ((p = strstr(p, "\"file\":")) != NULL) {
        const char *q1 = strchr(p + 7, '"');
        if (!q1) break;
        const char *q2 = strchr(q1 + 1, '"');
        if (!q2) break;
        char fname[128];
        size_t fl = (size_t)(q2 - (q1 + 1));
        if (fl >= sizeof fname) { p = q2 + 1; continue; }
        memcpy(fname, q1 + 1, fl); fname[fl] = '\0';

        const char *ep = strstr(q2, "\"expected\":");
        if (!ep) break;
        const char *eq1 = strchr(ep + 11, '"');
        const char *eq2 = eq1 ? strchr(eq1 + 1, '"') : NULL;
        if (!eq1 || !eq2) break;
        char exp[32];
        size_t el = (size_t)(eq2 - (eq1 + 1));
        if (el >= sizeof exp) el = sizeof(exp) - 1;
        memcpy(exp, eq1 + 1, el); exp[el] = '\0';

        char fpath[512];
        snprintf(fpath, sizeof fpath, "%s/%s", fdir, fname);
        total_fix++;

        // 1. Standard romfs_image_open must never crash/UB; reject fixtures must return NULL.
        romfs_img *m_std = romfs_image_open(fpath);
        if (strcmp(exp, "reject") == 0) {
            if (m_std != NULL) {
                fprintf(stderr, "FAIL: romfs_image_open accepted reject fixture %s\n", fname);
                CHECK(0, "romfs_image_open rejects invalid fixture");
                romfs_image_close(m_std);
            } else {
                CHECK(1, "romfs_image_open rejects invalid fixture");
            }
        } else if (m_std) {
            romfs_image_close(m_std);
        }

        // 2. Full NXFormat validator (allowing root mount when fixture has no romfs/ subdir)
        romfs_img *m = romfs_nx_open_direct_opts(fpath, 0);
        if (strcmp(exp, "accept") == 0) {
            if (!m) {
                fprintf(stderr, "FAIL: romfs_nx_open_direct_opts rejected valid fixture %s (errno=%d)\n", fname, errno);
                CHECK(0, "accept conformance fixture opens");
            } else {
                CHECK(1, "accept conformance fixture opens");
                // Read every file entry completely to verify RAW, Zstd, multi-block, shared-block, empty files!
                int all_read_ok = 1;
                for (uint64_t k = 0; k < m->n; k++) {
                    if (m->e[k].type != 1) continue;
                    size_t fsz = (size_t)m->e[k].b;
                    uint8_t *rb = (uint8_t *)malloc(fsz ? fsz : 1);
                    ssize_t got = romfs_image_read_ent(m, &m->e[k], rb, fsz, 0);
                    if (got != (ssize_t)fsz) {
                        fprintf(stderr, "FAIL: fixture %s entry %llu read got=%zd want=%zu errno=%d\n",
                                fname, (unsigned long long)k, got, fsz, errno);
                        all_read_ok = 0;
                    }
                    free(rb);
                }
                CHECK(all_read_ok, "accept conformance fixture all files read cleanly with CRC-32C");
                if (all_read_ok) accept_ok++;
                romfs_image_close(m);
            }
        } else if (strcmp(exp, "reject") == 0) {
            if (m != NULL) {
                fprintf(stderr, "FAIL: romfs_nx_open_direct_opts accepted invalid fixture %s\n", fname);
                CHECK(0, "reject conformance fixture refused");
                romfs_image_close(m);
            } else {
                CHECK(1, "reject conformance fixture refused");
                reject_ok++;
            }
        } else if (strcmp(exp, "reject_full_verify") == 0) {
            CHECK(m != NULL, "reject_full_verify fixture opens metadata cleanly");
            if (m) {
                if (strcmp(fname, "corrupted_block_payload.nx") == 0) {
                    int saw_eio = 0;
                    for (uint64_t k = 0; k < m->n; k++) {
                        if (m->e[k].type != 1 || m->e[k].b == 0) continue;
                        uint8_t *rb = (uint8_t *)malloc((size_t)m->e[k].b);
                        errno = 0;
                        ssize_t r = romfs_image_read_ent(m, &m->e[k], rb, (size_t)m->e[k].b, 0);
                        if (r == -1 && errno == EIO) saw_eio = 1;
                        free(rb);
                    }
                    CHECK(saw_eio, "corrupted_block_payload.nx fails read with EIO");
                    if (saw_eio) full_verify_ok++;
                } else {
                    // corrupted_orphan_block.nx: referenced block 0 is valid
                    int ref_ok = 1;
                    for (uint64_t k = 0; k < m->n; k++) {
                        if (m->e[k].type != 1 || m->e[k].b == 0) continue;
                        uint8_t *rb = (uint8_t *)malloc((size_t)m->e[k].b);
                        if (romfs_image_read_ent(m, &m->e[k], rb, (size_t)m->e[k].b, 0) != (ssize_t)m->e[k].b) ref_ok = 0;
                        free(rb);
                    }
                    CHECK(ref_ok, "corrupted_orphan_block.nx valid referenced blocks read cleanly");
                    if (ref_ok) full_verify_ok++;
                }
                romfs_image_close(m);
            }
        }
        p = eq2 + 1;
    }
    free(json);
    printf("conformance fixtures: total=%d accept=%d reject=%d reject_full_verify=%d\n",
           total_fix, accept_ok, reject_ok, full_verify_ok);
    CHECK(total_fix >= 55, "parsed all conformance fixtures");
}

int main(void) {
    // ---- 0. Castagnoli CRC-32C sanity ----
    CHECK(romfs_crc32c("123456789", 9) == 0xE3069283u, "CRC-32C standard vector 123456789");
    CHECK(romfs_crc32c("", 0) == 0x00000000u, "CRC-32C empty");

    char root_dir[256], sub_dir[320];
    snprintf(root_dir, sizeof root_dir, "/tmp/t_romfs_nx_%d", (int)getpid());
    snprintf(sub_dir, sizeof sub_dir, "%s/sub", root_dir);
    CHECK(mkdir(root_dir, 0755) == 0 && mkdir(sub_dir, 0755) == 0, "mkdir temp dirs");

    // Prepare deterministic test payloads
    uint64_t seed = UINT64_C(0xCafeBabe12345678);
    size_t s_raw = 135000;          // > 2 x 64 KiB chunks (log2=16)
    size_t s_zstd = 140000;         // > 2 x 64 KiB chunks (log2=16), compressible
    size_t s_mix = 600000;          // > 2 x 256 KiB chunks (log2=18), alternating RAW + Zstd
    size_t s_big = (1u << 20) + 77777; // > 1 MiB chunk (log2=20), 2 chunks
    uint8_t *d_raw = (uint8_t *)malloc(s_raw);
    uint8_t *d_zstd = (uint8_t *)malloc(s_zstd);
    uint8_t *d_mix = (uint8_t *)malloc(s_mix);
    uint8_t *d_big = (uint8_t *)malloc(s_big);
    for (size_t i = 0; i < s_raw; i++) d_raw[i] = (uint8_t)(rng_next(&seed) & 0xFFu);
    for (size_t i = 0; i < s_zstd; i++) d_zstd[i] = (uint8_t)((i * 7u + (i >> 8)) & 0x3Fu);
    for (size_t i = 0; i < s_mix; i++) d_mix[i] = (uint8_t)((i & 256u) ? (i & 0x1Fu) : (rng_next(&seed) & 0xFFu));
    for (size_t i = 0; i < s_big; i++) d_big[i] = (uint8_t)((i % 251u) ^ ((i >> 12) & 0xFFu));

    const syn_file_spec base_files[] = {
        { "romfs/old.bin", d_raw, 1024, 16, 0, -1 },
    };
    const syn_file_spec upd_files[] = {
        { "romfs/a_raw.bin",      d_raw,  s_raw,  16, 0, -1 },
        { "romfs/b_zstd.bin",     d_zstd, s_zstd, 16, 1, -1 },
        { "romfs/c_dup_zstd.bin", d_zstd, s_zstd, 16, 1,  1 }, // cross-file dedup sharing b_zstd blocks!
        { "romfs/d_mix_256k.bin", d_mix,  s_mix,  18, 2, -1 }, // alternating RAW / Zstd 256 KiB chunks
        { "romfs/e_big_1m.bin",   d_big,  s_big,  20, 1, -1 }, // 1 MiB Zstd chunks
        { "romfs/f_empty.bin",    d_raw,  0,      16, 0, -1 }, // 0-byte file
        { "romfs/sub/deep.bin",   d_raw,  4096,   16, 1, -1 }, // nested directory file
    };
    const syn_snap_spec multi_snaps[] = {
        { 0, 0, base_files, 1, 0 },      // base v0
        { 1, 65536, upd_files, 7, 1 },   // update v65536 (must be selected over base!)
    };

    char nx_path[384], idx_rel[384], idx_abs[384], idx_nocrc[384];
    snprintf(nx_path, sizeof nx_path, "%s/game.nx", root_dir);
    snprintf(idx_rel, sizeof idx_rel, "%s/romfs_rel.nxidx", sub_dir);
    snprintf(idx_abs, sizeof idx_abs, "%s/romfs_abs.nxidx", sub_dir);
    snprintf(idx_nocrc, sizeof idx_nocrc, "%s/romfs_nocrc.nxidx", sub_dir);

    built_nx_info info;
    CHECK(build_synthetic_nx(nx_path, UINT64_C(0x0100123456780000), 7, multi_snaps, 2, &info),
          "build synthetic multi-snapshot .nx");

    // ---- 1. Direct romfs_image_open("game.nx") (Loader B) ----
    romfs_img *m_direct = romfs_image_open(nx_path);
    verify_synthetic_reads(m_direct, d_raw, s_raw, d_zstd, s_zstd, d_mix, s_mix, d_big, s_big, "", "direct romfs_image_open(.nx)");
    if (m_direct) {
        CHECK(find_ent(m_direct, "old.bin") == NULL, "update snapshot selected over base snapshot");
        const img_ent *e_deep = find_ent(m_direct, "sub/deep.bin");
        CHECK(e_deep != NULL && e_deep->type == 1 && e_deep->b == 4096, "nested dir file present");
        if (e_deep) {
            uint8_t db[4096];
            CHECK(romfs_image_read_ent(m_direct, e_deep, db, sizeof db, 0) == 4096 &&
                  memcmp(db, d_raw, 4096) == 0, "nested dir file content matches");
        }
        const img_ent *e_empdir = find_ent(m_direct, "empty_dir");
        CHECK(e_empdir != NULL && e_empdir->type == 0 && e_empdir->b == 0, "empty subdir preserved");
        romfs_image_close(m_direct);
    }

    // ---- 2. DMROMFSN index open (Loader A): relative path, absolute path, CRC on & off ----
    // Update snapshot files start at file index 1 in `info` (index 0 was base_files[0]).
    const nx_idx_file idx_files[] = {
        { "a_raw.bin",      s_raw,  info.file_first_ref[1], 16, IMG_ENT_PLAIN_HEAD },
        { "b_zstd.bin",     s_zstd, info.file_first_ref[2], 16, 0 },
        { "c_dup_zstd.bin", s_zstd, info.file_first_ref[3], 16, 0 },
        { "d_mix_256k.bin", s_mix,  info.file_first_ref[4], 18, 0 },
        { "e_big_1m.bin",   s_big,  info.file_first_ref[5], 20, 0 },
        { "f_empty.bin",    0,      info.file_first_ref[6], 16, 0 },
    };
    CHECK(write_dmromfsn(idx_rel, "../game.nx", info.generation, info.data_end,
                         info.blocks, info.nblocks, info.refs, info.nrefs,
                         info.checks, info.nchecks, info.snap_identity,
                         ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
          "write relative DMROMFSN");
    CHECK(write_dmromfsn(idx_abs, nx_path, info.generation, info.data_end,
                         info.blocks, info.nblocks, info.refs, info.nrefs,
                         info.checks, info.nchecks, info.snap_identity,
                         ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
          "write absolute DMROMFSN");
    CHECK(write_dmromfsn(idx_nocrc, nx_path, info.generation, info.data_end,
                         info.blocks, info.nblocks, info.refs, info.nrefs,
                         NULL, 0, info.snap_identity,
                         0u, idx_files, 6),
          "write CRC-omitted DMROMFSN");

    romfs_img *m_rel = romfs_image_open(idx_rel);
    verify_synthetic_reads(m_rel, d_raw, s_raw, d_zstd, s_zstd, d_mix, s_mix, d_big, s_big, "", "DMROMFSN relative path + CRC");
    if (m_rel) { CHECK(m_rel->nx_verify_crc == 1, "DMROMFSN CRC verify enabled"); romfs_image_close(m_rel); }

    romfs_img *m_abs = romfs_image_open(idx_abs);
    verify_synthetic_reads(m_abs, d_raw, s_raw, d_zstd, s_zstd, d_mix, s_mix, d_big, s_big, "", "DMROMFSN absolute path + CRC");
    if (m_abs) romfs_image_close(m_abs);

    romfs_img *m_nc = romfs_image_open(idx_nocrc);
    verify_synthetic_reads(m_nc, d_raw, s_raw, d_zstd, s_zstd, d_mix, s_mix, d_big, s_big, "", "DMROMFSN no-CRC mode");
    if (m_nc) { CHECK(m_nc->nx_verify_crc == 0, "DMROMFSN CRC verify disabled"); romfs_image_close(m_nc); }

    // Empty-snapshot DMROMFSN (block_count == 0, ref_count == 0, check_count == 0)
    {
        char idx_empty[384];
        snprintf(idx_empty, sizeof idx_empty, "%s/empty.nxidx", sub_dir);
        const nx_idx_file ef[] = { { "zero.bin", 0, 0, 16, 0 } };
        CHECK(write_dmromfsn(idx_empty, "../game.nx", info.generation, ROMFS_NX_DATA_START,
                             NULL, 0, NULL, 0, NULL, 0, info.snap_identity, 0, ef, 1),
              "write empty DMROMFSN (0 blocks)");
        romfs_img *me = romfs_image_open(idx_empty);
        CHECK(me != NULL && me->version == 4 && me->nx_nblocks == 0, "open empty DMROMFSN (0 blocks)");
        if (me) {
            uint8_t b[4];
            CHECK(romfs_image_read_ent(me, &me->e[1], b, 4, 0) == 0, "read 0-byte file in 0-block DMROMFSN");
            romfs_image_close(me);
        }
        unlink(idx_empty);
    }

    // ---- 3. DLC-only .nx fallback selection ----
    {
        char dlc_path[384];
        snprintf(dlc_path, sizeof dlc_path, "%s/dlc.nx", root_dir);
        const syn_file_spec df[] = { { "romfs/dlc_item.bin", d_raw, 2048, 16, 1, -1 } };
        const syn_snap_spec ds[] = { { 2, 1, df, 1, 0 } };
        built_nx_info dinfo;
        CHECK(build_synthetic_nx(dlc_path, UINT64_C(0x0100123456780000), 1, ds, 1, &dinfo), "build DLC-only .nx");
        romfs_img *md = romfs_image_open(dlc_path);
        CHECK(md != NULL && md->version == 4, "DLC-only .nx opens via fallback");
        if (md) {
            const img_ent *e = find_ent(md, "dlc_item.bin");
            uint8_t b[2048];
            CHECK(e && romfs_image_read_ent(md, e, b, sizeof b, 0) == 2048 &&
                  memcmp(b, d_raw, 2048) == 0, "DLC-only .nx file matches");
            romfs_image_close(md);
        }
        built_nx_info_free(&dinfo);
        unlink(dlc_path);
    }

    // ---- 4. Dual-header generation fallback (damaged slot B -> valid slot A) ----
    {
        char fb_path[384];
        snprintf(fb_path, sizeof fb_path, "%s/fallback.nx", root_dir);
        size_t flen = 0;
        uint8_t *raw = read_all(nx_path, &flen);
        CHECK(raw != NULL, "read game.nx for fallback test");
        if (raw) {
            // Slot A stays valid generation 7; Slot B becomes generation 8 with corrupted manifest SHA-256!
            uint8_t sb[256];
            memcpy(sb, raw, 256);
            put_le64(sb + 216, 8u);        // higher generation
            sb[152] ^= 0xFFu;              // damage manifest_sha256 -> DAMAGE fallback!
            put_le32(sb + 252, romfs_crc32c(sb, 252));
            memcpy(raw + ROMFS_NX_PAGE, sb, 256);
            CHECK(write_all(fb_path, raw, flen), "write generation fallback .nx");
            romfs_img *mf = romfs_image_open(fb_path);
            CHECK(mf != NULL && mf->version == 4, "fallback from damaged gen 8 slot B to valid gen 7 slot A");
            if (mf) {
                const img_ent *e = find_ent(mf, "a_raw.bin");
                uint8_t b[64];
                CHECK(e && romfs_image_read_ent(mf, e, b, 64, 0) == 64 && memcmp(b, d_raw, 64) == 0,
                      "fallback .nx reads cleanly");
                romfs_image_close(mf);
            }
            free(raw);
        }
        unlink(fb_path);
    }

    // ---- 5. CRC-32C corruption rejection with EIO (RAW and Zstd) ----
    {
        char cor_path[384], cor_idx[384];
        snprintf(cor_path, sizeof cor_path, "%s/corrupt.nx", root_dir);
        snprintf(cor_idx, sizeof cor_idx, "%s/corrupt.nxidx", sub_dir);
        size_t flen = 0;
        uint8_t *raw = read_all(nx_path, &flen);
        CHECK(raw != NULL, "read game.nx for CRC corruption test");
        if (raw) {
            // Flip 1 byte in first RAW block of a_raw.bin
            uint32_t raw_bid = info.refs[info.file_first_ref[1]];
            raw[info.blocks[raw_bid].data_off + 17] ^= 0x01u;
            CHECK(write_all(cor_path, raw, flen), "write RAW-corrupted .nx");
            romfs_img *mc = romfs_image_open(cor_path);
            CHECK(mc != NULL, "RAW-corrupted .nx opens (header/index valid)");
            if (mc) {
                const img_ent *er = find_ent(mc, "a_raw.bin");
                uint8_t b[256];
                errno = 0;
                ssize_t r = romfs_image_read_ent(mc, er, b, 256, 0);
                CHECK(r == -1 && errno == EIO, "RAW CRC-32C corruption returns -1 with EIO");
                romfs_image_close(mc);
            }
            free(raw);
        }
        // Zstd block CRC corruption via DMROMFSN with flipped check word
        uint32_t *bad_checks = (uint32_t *)malloc((size_t)info.nchecks * sizeof(uint32_t));
        memcpy(bad_checks, info.checks, (size_t)info.nchecks * sizeof(uint32_t));
        uint32_t z_bid = info.refs[info.file_first_ref[2]];
        bad_checks[info.blocks[z_bid].first_check] ^= 0x00010000u;
        CHECK(write_dmromfsn(cor_idx, nx_path, info.generation, info.data_end,
                             info.blocks, info.nblocks, info.refs, info.nrefs,
                             bad_checks, info.nchecks, info.snap_identity,
                             ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
              "write Zstd bad-CRC DMROMFSN");
        romfs_img *mz = romfs_image_open(cor_idx);
        CHECK(mz != NULL, "open Zstd bad-CRC DMROMFSN");
        if (mz) {
            const img_ent *ez = find_ent(mz, "b_zstd.bin");
            uint8_t b[256];
            errno = 0;
            ssize_t r = romfs_image_read_ent(mz, ez, b, 256, 0);
            CHECK(r == -1 && errno == EIO, "Zstd CRC-32C mismatch returns -1 with EIO");
            romfs_image_close(mz);
        }
        free(bad_checks);
        unlink(cor_path);
        unlink(cor_idx);
    }

    // ---- 6. Truncated .nx mid-flight returning EIO without SIGBUS ----
    {
        char tr_path[384], tr_idx[384];
        snprintf(tr_path, sizeof tr_path, "%s/trunc.nx", root_dir);
        snprintf(tr_idx, sizeof tr_idx, "%s/trunc.nxidx", sub_dir);
        size_t flen = 0;
        uint8_t *raw = read_all(nx_path, &flen);
        CHECK(raw != NULL && write_all(tr_path, raw, flen), "copy game.nx for truncation test");
        free(raw);

        // Open both direct and DMROMFSN handles BEFORE truncating the underlying file
        romfs_img *mt_dir = romfs_image_open(tr_path);
        CHECK(write_dmromfsn(tr_idx, tr_path, info.generation, info.data_end,
                             info.blocks, info.nblocks, info.refs, info.nrefs,
                             info.checks, info.nchecks, info.snap_identity,
                             ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
              "write DMROMFSN for truncation test");
        romfs_img *mt_idx = romfs_image_open(tr_idx);
        CHECK(mt_dir != NULL && mt_idx != NULL, "open handles before truncate");

        // Truncate .nx to just header area (8192 bytes) while handles remain open!
        CHECK(truncate(tr_path, ROMFS_NX_DATA_START) == 0, "truncate .nx while open");
        if (mt_dir) {
            uint8_t b[256];
            errno = 0;
            ssize_t r1 = romfs_image_read_ent(mt_dir, find_ent(mt_dir, "a_raw.bin"), b, 256, 0);
            CHECK(r1 == -1 && errno == EIO, "direct truncated RAW read returns EIO (no SIGBUS)");
            errno = 0;
            ssize_t r2 = romfs_image_read_ent(mt_dir, find_ent(mt_dir, "b_zstd.bin"), b, 256, 0);
            CHECK(r2 == -1 && errno == EIO, "direct truncated Zstd read returns EIO (no SIGBUS)");
            romfs_image_close(mt_dir);
        }
        if (mt_idx) {
            uint8_t b[256];
            errno = 0;
            ssize_t r1 = romfs_image_read_ent(mt_idx, find_ent(mt_idx, "a_raw.bin"), b, 256, 0);
            CHECK(r1 == -1 && errno == EIO, "DMROMFSN truncated RAW read returns EIO (no SIGBUS)");
            errno = 0;
            ssize_t r2 = romfs_image_read_ent(mt_idx, find_ent(mt_idx, "b_zstd.bin"), b, 256, 0);
            CHECK(r2 == -1 && errno == EIO, "DMROMFSN truncated Zstd read returns EIO (no SIGBUS)");
            romfs_image_close(mt_idx);
        }
        unlink(tr_path);
        unlink(tr_idx);
    }

    // ---- 7. Zstd SPEC §7 single-frame violation tests (trailing bytes & bad magic) ----
    {
        char zbad_nx[384], zbad_idx[384];
        snprintf(zbad_nx, sizeof zbad_nx, "%s/zbad.nx", root_dir);
        snprintf(zbad_idx, sizeof zbad_idx, "%s/zbad.nxidx", sub_dir);
        uint8_t fake_nx[ROMFS_NX_DATA_START + 256];
        memset(fake_nx, 0, sizeof fake_nx);
        memcpy(fake_nx, "NXAR", 4);
        put_le32(fake_nx + 252, romfs_crc32c(fake_nx, 252));
        memcpy(fake_nx + ROMFS_NX_PAGE, fake_nx, 256);
        uint8_t payload[64];
        memset(payload, 0x42, sizeof payload);
#ifdef DM_ZSTD
        size_t cs = ZSTD_compress(fake_nx + ROMFS_NX_DATA_START, 128, payload, sizeof payload, 1);
        CHECK(!ZSTD_isError(cs) && cs > 0, "compress tiny zstd frame");
        // Append 1 trailing garbage byte after the single frame!
        fake_nx[ROMFS_NX_DATA_START + cs] = 0x99u;
        CHECK(write_all(zbad_nx, fake_nx, sizeof fake_nx), "write zbad.nx");
        dm_nx_blk blks[2] = {
            { ROMFS_NX_DATA_START, (uint32_t)(cs + 1u), sizeof payload, 1, 0, 0, 0 }, // trailing byte
            { ROMFS_NX_DATA_START + 128, 32, sizeof payload, 1, 0, 0, 0 },            // bad magic (zeros)
        };
        uint32_t refs2[2] = { 0, 1 };
        nx_idx_file fs2[2] = {
            { "a_trail.bin", sizeof payload, 0, 16, 0 },
            { "b_magic.bin", sizeof payload, 1, 16, 0 },
        };
        CHECK(write_dmromfsn(zbad_idx, zbad_nx, 0, sizeof fake_nx, blks, 2, refs2, 2, NULL, 0, NULL, 0, fs2, 2),
              "write zbad.nxidx");
        romfs_img *mzb = romfs_image_open(zbad_idx);
        CHECK(mzb != NULL, "open zbad.nxidx");
        if (mzb) {
            uint8_t outb[64];
            errno = 0;
            CHECK(romfs_image_read_ent(mzb, &mzb->e[1], outb, sizeof outb, 0) == -1 && errno == EIO,
                  "Zstd frame with trailing bytes rejected with EIO");
            errno = 0;
            CHECK(romfs_image_read_ent(mzb, &mzb->e[2], outb, sizeof outb, 0) == -1 && errno == EIO,
                  "Zstd frame with bad magic rejected with EIO");
            romfs_image_close(mzb);
        }
#endif
        unlink(zbad_nx);
        unlink(zbad_idx);
    }

    // ---- 8. Negative malformed DMROMFSN header / table / entry tests ----
    {
        char bad_idx[384];
        snprintf(bad_idx, sizeof bad_idx, "%s/bad.nxidx", sub_dir);
        size_t good_sz = 0;
        uint8_t *good = read_all(idx_abs, &good_sz);
        CHECK(good != NULL && good_sz >= 512, "read good DMROMFSN for mutation");
        if (good) {
            // 8a. Truncated (< 512 B)
            CHECK(write_all(bad_idx, good, 256) && romfs_image_open(bad_idx) == NULL, "reject <512 B DMROMFSN");

            // 8b. Unknown nx_flags bit 1
            uint8_t *mut = (uint8_t *)malloc(good_sz);
            memcpy(mut, good, good_sz);
            put_le32(mut + 120, 3u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject unknown nx_flags");

            // 8c. Nonzero reserved0
            memcpy(mut, good, good_sz);
            put_le32(mut + 124, 1u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject nonzero reserved0");

            // 8d. nx_data_end < 8192
            memcpy(mut, good, good_sz);
            put_le64(mut + 40, 4096u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject nx_data_end < 8192");

            // 8e. Nonzero padding after nx_path
            memcpy(mut, good, good_sz);
            mut[511] = 0x01u;
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject nonzero header path padding");

            // 8f. path_len == 0 and path_len == 384
            memcpy(mut, good, good_sz);
            put_le32(mut + 60, 0u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject path_len == 0");
            memcpy(mut, good, good_sz);
            put_le32(mut + 60, 384u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject path_len == 384");

            // 8g. Embedded NUL in nx_path
            memcpy(mut, good, good_sz);
            mut[130] = 0;
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject embedded NUL in nx_path");

            // 8h. Unaligned blocks_off
            memcpy(mut, good, good_sz);
            put_le64(mut + 64, 514u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject unaligned blocks_off");

            // 8i. Overlapping refs_off < blocks_end
            memcpy(mut, good, good_sz);
            put_le64(mut + 72, 512u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject overlapping refs_off");

            // 8j. Invalid codec == 2 in block 0
            memcpy(mut, good, good_sz);
            uint64_t boff = romfs_le64(mut + 64);
            mut[boff + 16] = 2u;
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject block codec == 2");

            // 8k. Invalid ref >= block_count
            memcpy(mut, good, good_sz);
            uint64_t roff = romfs_le64(mut + 72);
            put_le32(mut + roff, info.nblocks + 5u);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject ref >= block_count");

            // 8l. Invalid chunk_size_log2 == 15 in img_ent[1]
            memcpy(mut, good, good_sz);
            uint64_t ioff = romfs_le64(mut + 8);
            img_ent *e1 = (img_ent *)(mut + ioff + sizeof(img_ent));
            e1->a = (e1->a & 0xFFFFFFFFull) | (UINT64_C(15) << 32);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject chunk_size_log2 == 15");

            // 8m. Nonzero upper bits (a >> 40) in img_ent[1]
            memcpy(mut, good, good_sz);
            e1 = (img_ent *)(mut + ioff + sizeof(img_ent));
            e1->a |= (UINT64_C(1) << 40);
            CHECK(write_all(bad_idx, mut, good_sz) && romfs_image_open(bad_idx) == NULL, "reject nonzero (a >> 40)");

            // 8n. Target file missing NXAR magic
            char not_nx[384];
            snprintf(not_nx, sizeof not_nx, "%s/not_nx.bin", root_dir);
            uint8_t *junk = (uint8_t *)calloc(1, (size_t)info.data_end + 64);
            CHECK(write_all(not_nx, junk, (size_t)info.data_end + 64), "write non-NXAR target");
            free(junk);
            CHECK(write_dmromfsn(bad_idx, not_nx, info.generation, info.data_end,
                                 info.blocks, info.nblocks, info.refs, info.nrefs,
                                 info.checks, info.nchecks, info.snap_identity,
                                 ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
                  "write DMROMFSN targeting non-NXAR");
            CHECK(romfs_image_open(bad_idx) == NULL, "reject DMROMFSN targeting non-NXAR file");
            unlink(not_nx);

            // 8o. [HOST-5] Reject VERIFY_CRC=1 with block_count > 0 and check_count == 0
            CHECK(write_dmromfsn(bad_idx, nx_path, info.generation, info.data_end,
                                 info.blocks, info.nblocks, info.refs, info.nrefs,
                                 NULL, 0, info.snap_identity,
                                 ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
                  "write DMROMFSN with VERIFY_CRC=1 and 0 checks");
            CHECK(romfs_image_open(bad_idx) == NULL, "reject DMROMFSN VERIFY_CRC=1 with check_count == 0");

            // 8p. [HOST-3] Reject wrong nx_generation
            CHECK(write_dmromfsn(bad_idx, nx_path, info.generation + 99u, info.data_end,
                                 info.blocks, info.nblocks, info.refs, info.nrefs,
                                 info.checks, info.nchecks, info.snap_identity,
                                 ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
                  "write DMROMFSN with wrong nx_generation");
            CHECK(romfs_image_open(bad_idx) == NULL, "reject DMROMFSN with mismatched nx_generation");

            // 8q. [HOST-3] Reject target .nx with corrupted slot A+B header CRC-32C or nonzero padding
            {
                char bad_nx[384];
                snprintf(bad_nx, sizeof bad_nx, "%s/bad_hdr.nx", root_dir);
                size_t nx_sz = 0;
                uint8_t *nx_bytes = read_all(nx_path, &nx_sz);
                CHECK(nx_bytes != NULL && nx_sz >= ROMFS_NX_DATA_START, "read valid nx for hdr mutation");
                if (nx_bytes && nx_sz >= ROMFS_NX_DATA_START) {
                    uint8_t *nx_mut = (uint8_t *)malloc(nx_sz);
                    memcpy(nx_mut, nx_bytes, nx_sz);
                    nx_mut[252] ^= 0x55u;
                    nx_mut[ROMFS_NX_PAGE + 252] ^= 0x55u;
                    CHECK(write_all(bad_nx, nx_mut, nx_sz), "write bad-CRC nx");
                    CHECK(write_dmromfsn(bad_idx, bad_nx, info.generation, info.data_end,
                                         info.blocks, info.nblocks, info.refs, info.nrefs,
                                         info.checks, info.nchecks, info.snap_identity,
                                         ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
                          "write DMROMFSN targeting bad-CRC nx");
                    CHECK(romfs_image_open(bad_idx) == NULL, "reject DMROMFSN targeting bad-CRC nx");

                    memcpy(nx_mut, nx_bytes, nx_sz);
                    nx_mut[300] = 0x01u;
                    nx_mut[ROMFS_NX_PAGE + 300] = 0x01u;
                    CHECK(write_all(bad_nx, nx_mut, nx_sz), "write nonzero-padding nx");
                    CHECK(romfs_image_open(bad_idx) == NULL, "reject DMROMFSN targeting nonzero-padding nx");
                    free(nx_mut);
                }
                free(nx_bytes);
                unlink(bad_nx);
            }

            // 8r. [HOST-7] DM_NX_ALLOWED_ROOT allows inside-root ../ traversal and rejects escapes
            {
                char outside_dir[384], outside_nx[384];
                snprintf(outside_dir, sizeof outside_dir, "%s_outside", root_dir);
                CHECK(mkdir(outside_dir, 0755) == 0, "mkdir outside dir");
                snprintf(outside_nx, sizeof outside_nx, "%s/ext.nx", outside_dir);
                size_t nx_sz = 0;
                uint8_t *nx_bytes = read_all(nx_path, &nx_sz);
                CHECK(nx_bytes != NULL && write_all(outside_nx, nx_bytes, nx_sz), "copy nx to outside dir");
                free(nx_bytes);

                CHECK(setenv("DM_NX_ALLOWED_ROOT", root_dir, 1) == 0, "setenv DM_NX_ALLOWED_ROOT");
                romfs_img *ok_rel = romfs_image_open(idx_rel);
                CHECK(ok_rel != NULL, "DM_NX_ALLOWED_ROOT allows ../ traversal inside root");
                if (ok_rel) romfs_image_close(ok_rel);

                CHECK(write_dmromfsn(bad_idx, outside_nx, info.generation, info.data_end,
                                     info.blocks, info.nblocks, info.refs, info.nrefs,
                                     info.checks, info.nchecks, info.snap_identity,
                                     ROMFS_NX_FLAG_VERIFY_CRC, idx_files, 6),
                      "write DMROMFSN targeting outside root");
                errno = 0;
                CHECK(romfs_image_open(bad_idx) == NULL && errno == EPERM, "DM_NX_ALLOWED_ROOT rejects escape with EPERM");
                unsetenv("DM_NX_ALLOWED_ROOT");

                unlink(outside_nx);
                rmdir(outside_dir);
            }

            // 8r2. DM_NX_ARCHIVE_OVERRIDE redirects DMROMFSN v4 to an external .nx while still enforcing DM_NX_ALLOWED_ROOT
            {
                char ext_dir[384], ext_nx[384], other_dir[384];
                snprintf(ext_dir, sizeof ext_dir, "%s_ext_override", root_dir);
                snprintf(other_dir, sizeof other_dir, "%s_other_root", root_dir);
                CHECK(mkdir(ext_dir, 0755) == 0 && mkdir(other_dir, 0755) == 0, "mkdir override dirs");
                snprintf(ext_nx, sizeof ext_nx, "%s/external.nx", ext_dir);
                size_t nx_sz = 0;
                uint8_t *nx_bytes = read_all(nx_path, &nx_sz);
                CHECK(nx_bytes != NULL && write_all(ext_nx, nx_bytes, nx_sz), "copy nx to override dir");
                free(nx_bytes);

                CHECK(setenv("DM_NX_ARCHIVE_OVERRIDE", ext_nx, 1) == 0, "setenv DM_NX_ARCHIVE_OVERRIDE");
                CHECK(setenv("DM_NX_ALLOWED_ROOT", ext_nx, 1) == 0, "setenv DM_NX_ALLOWED_ROOT to override file");
                romfs_img *ov_ok = romfs_image_open(idx_rel);
                CHECK(ov_ok != NULL, "DM_NX_ARCHIVE_OVERRIDE opens external .nx when allowed");
                if (ov_ok) {
                    const img_ent *e_raw = find_ent(ov_ok, "a_raw.bin");
                    CHECK(e_raw != NULL && e_raw->b == s_raw, "override mount exposes expected entry");
                    if (e_raw) {
                        uint8_t *got = (uint8_t *)malloc(s_raw);
                        CHECK(got != NULL && romfs_image_read_ent(ov_ok, e_raw, got, s_raw, 0) == (ssize_t)s_raw &&
                              memcmp(got, d_raw, s_raw) == 0, "override mount reads valid data");
                        free(got);
                    }
                    romfs_image_close(ov_ok);
                }

                CHECK(setenv("DM_NX_ALLOWED_ROOT", other_dir, 1) == 0, "setenv DM_NX_ALLOWED_ROOT to unrelated dir");
                errno = 0;
                CHECK(romfs_image_open(idx_rel) == NULL && errno == EPERM, "DM_NX_ARCHIVE_OVERRIDE still enforces DM_NX_ALLOWED_ROOT");

                unsetenv("DM_NX_ARCHIVE_OVERRIDE");
                unsetenv("DM_NX_ALLOWED_ROOT");
                unlink(ext_nx);
                rmdir(ext_dir);
                rmdir(other_dir);
            }

#if defined(__APPLE__) && defined(DM_ZSTD)
            // 8s. [HOST-12] Sequential DMROMFSN v4 Zstd reads dispatch async prefetch when enabled
            {
                romfs_img *pm = romfs_image_open(idx_abs);
                CHECK(pm != NULL, "open idx_abs for v4 prefetch test");
                if (pm) {
                    romfs_image_set_prefetch(pm, 1);
                    const img_ent *e_z = find_ent(pm, "b_zstd.bin");
                    CHECK(e_z != NULL && e_z->b == s_zstd, "find b_zstd.bin for v4 prefetch test");
                    if (e_z) {
                        uint8_t *tmp = (uint8_t *)malloc(65536);
                        for (size_t off = 0; off < s_zstd; off += 65536) {
                            size_t chunk = (s_zstd - off) < 65536 ? (s_zstd - off) : 65536;
                            ssize_t got = romfs_image_read_ent(pm, e_z, tmp, chunk, off);
                            CHECK(got == (ssize_t)chunk && memcmp(tmp, d_zstd + off, chunk) == 0,
                                  "sequential chunk read matches d_zstd with prefetch");
                        }
                        free(tmp);
                        CHECK(atomic_load_explicit(&pm->pf_dispatched, memory_order_relaxed) >= 1u,
                              "v4 async Zstd prefetch dispatched on sequential run");
                    }
                    romfs_image_close(pm);
                }
            }

            // 8s2. External I/O prefetch depth tuning via DM_ROMFS_PREFETCH_DEPTH=3
            {
                CHECK(setenv("DM_ROMFS_PREFETCH_DEPTH", "3", 1) == 0, "setenv DM_ROMFS_PREFETCH_DEPTH=3");
                romfs_img *pm3 = romfs_image_open(idx_abs);
                CHECK(pm3 != NULL && pm3->prefetch_depth == 3, "open idx_abs honors DM_ROMFS_PREFETCH_DEPTH=3");
                if (pm3) romfs_image_close(pm3);
                unsetenv("DM_ROMFS_PREFETCH_DEPTH");
            }
#endif

            // 8t. Multi-core parallel Zstd batch decode for DMROMFSN v4 (8 x 64 KiB Zstd blocks)
            {
                const size_t p_sz = 8u * 65536u;
                uint8_t *p_data = (uint8_t *)malloc(p_sz);
                CHECK(p_data != NULL, "malloc 8x64KiB parallel payload");
                if (p_data) {
                    for (size_t i = 0; i < p_sz; i++) {
                        p_data[i] = (uint8_t)(((i >> 16) * 37u + (i & 0x3Fu) * 5u + ((i >> 8) & 0x0Fu)) & 0xFFu);
                    }
                    char par_nx[384], par_idx[384], par_bad_idx[384];
                    snprintf(par_nx, sizeof par_nx, "%s/par8.nx", root_dir);
                    snprintf(par_idx, sizeof par_idx, "%s/par8.nxidx", sub_dir);
                    snprintf(par_bad_idx, sizeof par_bad_idx, "%s/par8_bad.nxidx", sub_dir);
                    const syn_file_spec pf[] = {
                        { "romfs/par8_zstd.bin", p_data, p_sz, 16, 1, -1 },
                    };
                    const syn_snap_spec ps[] = {
                        { 0, 0, pf, 1, 0 },
                    };
                    built_nx_info pinfo;
                    CHECK(build_synthetic_nx(par_nx, UINT64_C(0x0100123456789000), 1, ps, 1, &pinfo),
                          "build 8x64KiB Zstd .nx");
                    CHECK(pinfo.nblocks == 8u, "par8 has 8 blocks");
                    const nx_idx_file p_idx_files[] = {
                        { "par8_zstd.bin", p_sz, pinfo.file_first_ref[0], 16, 0 },
                    };
                    CHECK(write_dmromfsn(par_idx, par_nx, pinfo.generation, pinfo.data_end,
                                         pinfo.blocks, pinfo.nblocks, pinfo.refs, pinfo.nrefs,
                                         pinfo.checks, pinfo.nchecks, pinfo.snap_identity,
                                         ROMFS_NX_FLAG_VERIFY_CRC, p_idx_files, 1),
                          "write par8 DMROMFSN");

                    romfs_img *pm = romfs_image_open(par_idx);
                    CHECK(pm != NULL && pm->nx_verify_crc == 1, "open par8 DMROMFSN with CRC");
                    if (pm) {
                        romfs_image_set_prefetch(pm, 1);
                        const img_ent *ep = find_ent(pm, "par8_zstd.bin");
                        CHECK(ep != NULL && ep->b == p_sz, "find par8_zstd.bin");
                        if (ep) {
                            const struct { uint64_t off; size_t len; } spans[4] = {
                                { 0u,                p_sz },              // full 8-chunk span
                                { 1000u,             p_sz - 2000u },      // overlapping cross-chunk span 1
                                { 65536u + 7u,       6u * 65536u },       // overlapping cross-chunk span 2
                                { 3u * 65536u - 19u, 5u * 65536u },       // overlapping cross-chunk span 3
                            };
                            pthread_t pth[4];
                            par8_ctx pctx[4];
                            for (int t = 0; t < 4; t++) {
                                pctx[t] = (par8_ctx){ pm, ep, p_data, spans[t].off, spans[t].len, 0 };
                                CHECK(pthread_create(&pth[t], NULL, par8_worker, &pctx[t]) == 0,
                                      "pthread_create par8 worker");
                            }
                            for (int t = 0; t < 4; t++) {
                                pthread_join(pth[t], NULL);
                                CHECK(pctx[t].ok == 1, "par8 concurrent multi-chunk read byte-exact match");
                            }
                        }
                        romfs_image_close(pm);
                    }

                    // Corrupt CRC-32C check for block 5 (6th chunk) and confirm parallel batch rejects with -1 / EIO.
                    uint32_t *bad_chk = (uint32_t *)malloc((size_t)pinfo.nchecks * sizeof(uint32_t));
                    CHECK(bad_chk != NULL, "malloc bad_chk for par8");
                    if (bad_chk) {
                        memcpy(bad_chk, pinfo.checks, (size_t)pinfo.nchecks * sizeof(uint32_t));
                        uint32_t bid5 = pinfo.refs[pinfo.file_first_ref[0] + 5u];
                        bad_chk[pinfo.blocks[bid5].first_check + 1u] ^= 0x00800001u;
                        CHECK(write_dmromfsn(par_bad_idx, par_nx, pinfo.generation, pinfo.data_end,
                                             pinfo.blocks, pinfo.nblocks, pinfo.refs, pinfo.nrefs,
                                             bad_chk, pinfo.nchecks, pinfo.snap_identity,
                                             ROMFS_NX_FLAG_VERIFY_CRC, p_idx_files, 1),
                              "write par8 bad block-5 CRC DMROMFSN");
                        romfs_img *pbm = romfs_image_open(par_bad_idx);
                        CHECK(pbm != NULL && pbm->nx_verify_crc == 1, "open par8 bad block-5 DMROMFSN");
                        if (pbm) {
                            romfs_image_set_prefetch(pbm, 1);
                            uint8_t *rb = (uint8_t *)malloc(p_sz);
                            const img_ent *ep = find_ent(pbm, "par8_zstd.bin");
                            CHECK(rb != NULL && ep != NULL, "alloc buf for par8 bad block-5");
                            if (rb && ep) {
                                errno = 0;
                                ssize_t r = romfs_image_read_ent(pbm, ep, rb, p_sz, 0);
                                CHECK(r == -1 && errno == EIO,
                                      "par8 parallel batch rejects corrupted block 5 with -1/EIO");
                            }
                            free(rb);
                            romfs_image_close(pbm);
                        }
                        free(bad_chk);
                    }

                    // Sequential read of 8-chunk par8.nx with DM_ROMFS_PREFETCH_DEPTH=3 dispatches multi-chunk prefetch ahead.
                    {
                        CHECK(setenv("DM_ROMFS_PREFETCH_DEPTH", "3", 1) == 0, "setenv DM_ROMFS_PREFETCH_DEPTH=3 for par8");
                        romfs_img *pm3 = romfs_image_open(par_idx);
                        CHECK(pm3 != NULL && pm3->prefetch_depth == 3, "par8 honors DM_ROMFS_PREFETCH_DEPTH=3");
                        if (pm3) {
                            romfs_image_set_prefetch(pm3, 1);
                            const img_ent *ep3 = find_ent(pm3, "par8_zstd.bin");
                            CHECK(ep3 != NULL && ep3->b == p_sz, "find par8_zstd.bin for depth=3 prefetch");
                            if (ep3) {
                                uint8_t *tmp = (uint8_t *)malloc(65536);
                                for (size_t off = 0; off < p_sz; off += 65536) {
                                    ssize_t got = romfs_image_read_ent(pm3, ep3, tmp, 65536, off);
                                    CHECK(got == 65536 && memcmp(tmp, p_data + off, 65536) == 0,
                                          "par8 depth=3 sequential chunk matches");
                                }
                                free(tmp);
                                CHECK(atomic_load_explicit(&pm3->pf_dispatched, memory_order_relaxed) >= 3u,
                                      "par8 depth=3 dispatches >= 3 async Zstd prefetches ahead");
                            }
                            romfs_image_close(pm3);
                        }
                        unsetenv("DM_ROMFS_PREFETCH_DEPTH");
                    }

                    built_nx_info_free(&pinfo);
                    unlink(par_bad_idx);
                    unlink(par_nx);
                    unlink(par_idx);
                    free(p_data);
                }
            }

            free(mut);
            free(good);
        }
        unlink(bad_idx);
    }

    // ---- 9. Conformance fixtures pass ----
    run_conformance_fixtures();

    // ---- 10. N18C NX18-Exclusive Virtual Cart Seal (direct + DMROMFSN + unaligned raw + Zstd) ----
    {
        char sealed_nx[1024], sealed_idx[1024], forged_nx[1024];
        snprintf(sealed_nx, sizeof sealed_nx, "%s/sealed_n18c.nx", root_dir);
        snprintf(sealed_idx, sizeof sealed_idx, "%s/sealed_n18c.img", root_dir);
        snprintf(forged_nx, sizeof forged_nx, "%s/forged_nxar.nx", root_dir);
        size_t nx_len = 0;
        uint8_t *nx_raw = read_all(nx_path, &nx_len);
        CHECK(nx_raw != NULL && nx_len > (size_t)ROMFS_NX_DATA_START, "read base nx for N18C seal test");
        if (nx_raw && nx_len > (size_t)ROMFS_NX_DATA_START) {
            uint8_t nonce[16] = {
                0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
                0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x01
            };
            romfs_nx18_seal_t seal;
            memset(&seal, 0, sizeof seal);
            {
                uint8_t kdf_in[48];
                memcpy(kdf_in, "NX18-EXCLUSIVE-VIRTUAL-CART-V01!", 32);
                memcpy(kdf_in + 32, nonce, 16);
                uint8_t dk[32];
                romfs_sha256(kdf_in, 48, dk);
                seal.active = 1;
                memcpy(seal.key, dk, 16);
                memcpy(seal.iv_prefix, dk + 16, 8);
            }
            // Seal payload [8192..nx_len) and rewrite both header slots to N18C
            CHECK(romfs_nx18_seal_apply(&seal, ROMFS_NX_DATA_START,
                                        nx_raw + ROMFS_NX_DATA_START,
                                        nx_len - ROMFS_NX_DATA_START),
                  "seal payload [8192..EOF) with N18C");
            for (int s = 0; s < 2; s++) {
                uint8_t *hp = nx_raw + (size_t)s * ROMFS_NX_PAGE;
                memcpy(hp, "N18C", 4);
                memcpy(hp + 228, "NX18S001", 8);
                memcpy(hp + 236, nonce, 16);
                uint32_t scrc = romfs_crc32c(hp, 252) ^ UINT32_C(0x4E583138);
                put_le32(hp + 252, scrc);
            }
            CHECK(write_all(sealed_nx, nx_raw, nx_len), "write N18C sealed .nx");

            // 10a. Direct romfs_image_open on N18C cart
            romfs_img *sm = romfs_image_open(sealed_nx);
            CHECK(sm != NULL && sm->nx_seal.active == 1, "direct open N18C sealed .nx");
            if (sm) {
                const img_ent *er = find_ent(sm, "a_raw.bin");
                const img_ent *ez = find_ent(sm, "b_zstd.bin");
                CHECK(er != NULL && ez != NULL, "N18C direct finds raw + zstd entries");
                if (er && ez) {
                    // Unaligned sub-slice read from RAW block
                    uint8_t sub_buf[377];
                    ssize_t r1 = romfs_image_read_ent(sm, er, sub_buf, sizeof sub_buf, 137);
                    CHECK(r1 == (ssize_t)sizeof sub_buf && memcmp(sub_buf, d_raw + 137, sizeof sub_buf) == 0,
                          "N18C direct unaligned raw slice read");
                    // Full Zstd file read
                    uint8_t *zb = (uint8_t *)malloc(s_zstd);
                    ssize_t r2 = zb ? romfs_image_read_ent(sm, ez, zb, s_zstd, 0) : -1;
                    CHECK(r2 == (ssize_t)s_zstd && memcmp(zb, d_zstd, s_zstd) == 0,
                          "N18C direct Zstd file read");
                    free(zb);
                }
                romfs_image_close(sm);
            }

            // 10b. DMROMFSN virtual index backed by N18C sealed .nx (both CRC on and CRC off unaligned)
            const nx_idx_file s_files[2] = {
                { "a_raw.bin", s_raw, info.file_first_ref[1], 16, 0 },
                { "b_zstd.bin", s_zstd, info.file_first_ref[2], 16, 0 },
            };
            CHECK(write_dmromfsn(sealed_idx, sealed_nx, info.generation, info.data_end,
                                 info.blocks, info.nblocks, info.refs, info.nrefs,
                                 NULL, 0, info.snap_identity, 0, s_files, 2),
                  "write DMROMFSN backed by N18C");
            romfs_img *vm = romfs_image_open(sealed_idx);
            CHECK(vm != NULL && vm->nx_seal.active == 1 && vm->nx_verify_crc == 0,
                  "DMROMFSN opens N18C backing cart");
            if (vm) {
                const img_ent *er = find_ent(vm, "a_raw.bin");
                const img_ent *ez = find_ent(vm, "b_zstd.bin");
                if (er && ez) {
                    // Direct unaligned raw pread path (nx_verify_crc == 0)
                    uint8_t sub_buf[519];
                    ssize_t r1 = romfs_image_read_ent(vm, er, sub_buf, sizeof sub_buf, 777);
                    CHECK(r1 == (ssize_t)sizeof sub_buf && memcmp(sub_buf, d_raw + 777, sizeof sub_buf) == 0,
                          "N18C DMROMFSN nocrc unaligned raw slice");
                    uint8_t *zb = (uint8_t *)malloc(s_zstd);
                    ssize_t r2 = zb ? romfs_image_read_ent(vm, ez, zb, s_zstd, 0) : -1;
                    CHECK(r2 == (ssize_t)s_zstd && memcmp(zb, d_zstd, s_zstd) == 0,
                          "N18C DMROMFSN Zstd read");
                    free(zb);
                }
                romfs_image_close(vm);
            }

            // 10c. Forged plain NXAR header on N18C sealed payload MUST be rejected
            for (int s = 0; s < 2; s++) {
                uint8_t *hp = nx_raw + (size_t)s * ROMFS_NX_PAGE;
                memcpy(hp, "NXAR", 4);
                memset(hp + 228, 0, 24);
                put_le32(hp + 252, romfs_crc32c(hp, 252));
            }
            CHECK(write_all(forged_nx, nx_raw, nx_len), "write forged NXAR over N18C payload");
            romfs_img *fm = romfs_image_open(forged_nx);
            CHECK(fm == NULL, "forged NXAR over N18C ciphertext is rejected");
            if (fm) romfs_image_close(fm);

            unlink(sealed_idx);
            unlink(sealed_nx);
            unlink(forged_nx);
            free(nx_raw);
        }
    }

    // Cleanup temp files
    unlink(idx_rel);
    unlink(idx_abs);
    unlink(idx_nocrc);
    unlink(nx_path);
    rmdir(sub_dir);
    rmdir(root_dir);
    built_nx_info_free(&info);
    free(d_raw);
    free(d_zstd);
    free(d_mix);
    free(d_big);

    printf("t_romfs_nx: %d/%d checks passed\n", g_checks - g_failed, g_checks);
    return g_failed ? 1 : 0;
}
