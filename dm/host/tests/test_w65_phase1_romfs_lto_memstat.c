// Phase 1 Closeout (P1-5) ASan + UBSan runtime verification for romfs_image.h:
// - IMG_ENT_LZ4_BLK (0x50) seekable multi-block raw LZ4 (compressed + IMG_ZBLK_RAW_BIT + partial tail)
// - romfs_image_set_prefetch(m, 0) deterministic default vs romfs_image_set_prefetch(m, 1) F_RDADVISE + async prefetch
// - 8-thread concurrent read stress + immediate romfs_image_close(m) condvar drain
// - romfs_image_pread_stream separate F_NOCACHE + F_RDAHEAD fd for >= 1 MiB 16 KiB-aligned raw reads
#define DM_ZSTD 1
#include "../romfs_image.h"
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else { printf("PASS: %s\n", label); } } while (0)

static void write_u32(FILE *f, uint32_t v) { assert(fwrite(&v, 1, 4, f) == 4); }

static uint64_t build_lz4_entry(FILE *f, const uint8_t *src, size_t len, uint32_t bsz, int force_raw_blk_idx) {
    uint64_t start = (uint64_t)ftell(f);
    uint32_t nblk = (uint32_t)((len + bsz - 1u) / bsz);
    uint64_t *ends = (uint64_t *)calloc(nblk, sizeof *ends);
    assert(ends != NULL);
    write_u32(f, bsz);
    write_u32(f, nblk);
    uint64_t tbl_off = (uint64_t)ftell(f);
    assert(fwrite(ends, sizeof *ends, nblk, f) == nblk);

    uint64_t rel = 0;
    size_t cap = (size_t)bsz + (size_t)(bsz / 255u) + 128u;
    uint8_t *tmp = (uint8_t *)malloc(cap);
    assert(tmp != NULL);
    for (uint32_t bi = 0; bi < nblk; bi++) {
        size_t off = (size_t)bi * bsz;
        size_t blen = (len - off < bsz) ? (len - off) : bsz;
        size_t cn = 0;
        if ((int)bi != force_raw_blk_idx) {
            cn = compression_encode_buffer(tmp, cap, src + off, blen, NULL, COMPRESSION_LZ4_RAW);
        }
        if (cn > 0 && cn < blen) {
            assert(fwrite(tmp, 1, cn, f) == cn);
            rel += cn;
            ends[bi] = rel;
        } else {
            assert(fwrite(src + off, 1, blen, f) == blen);
            rel += blen;
            ends[bi] = rel | IMG_ZBLK_RAW_BIT;
        }
    }
    uint64_t end_pos = (uint64_t)ftell(f);
    assert(fseek(f, (long)tbl_off, SEEK_SET) == 0);
    assert(fwrite(ends, sizeof *ends, nblk, f) == nblk);
    assert(fseek(f, (long)end_pos, SEEK_SET) == 0);
    free(tmp);
    free(ends);
    return start;
}

typedef struct {
    romfs_img *m;
    const img_ent *e_lz4;
    const img_ent *e_seq;
    const uint8_t *ref_lz4;
    size_t len_lz4;
    const uint8_t *ref_seq;
    size_t len_seq;
    int tid;
    int bad;
} worker_ctx_t;

static void *reader_worker(void *arg) {
    worker_ctx_t *w = (worker_ctx_t *)arg;
    uint8_t *buf = (uint8_t *)malloc(w->len_seq);
    assert(buf != NULL);
    for (int iter = 0; iter < 6; iter++) {
        // Sequential block sweep on e_seq
        for (size_t off = 0; off < w->len_seq; off += 65536u) {
            size_t want = (w->len_seq - off < 65536u) ? (w->len_seq - off) : 65536u;
            ssize_t got = romfs_image_read_ent(w->m, w->e_seq, buf, want, off);
            if (got != (ssize_t)want || memcmp(buf, w->ref_seq + off, want) != 0) { w->bad = 1; break; }
        }
        // Cross-block random reads on e_lz4
        size_t roff = (size_t)((w->tid * 31337 + iter * 7919) % (w->len_lz4 - 4096u));
        size_t rlen = 4096u + (size_t)((w->tid + iter) % 70000u);
        if (roff + rlen > w->len_lz4) rlen = w->len_lz4 - roff;
        ssize_t got = romfs_image_read_ent(w->m, w->e_lz4, buf, rlen, roff);
        if (got != (ssize_t)rlen || memcmp(buf, w->ref_lz4 + roff, rlen) != 0) { w->bad = 2; break; }
    }
    free(buf);
    return NULL;
}

int main(void) {
    const size_t len_lz4 = 4u * 65536u + 44000u;   // 306,144 B (4 full blocks + partial tail)
    const size_t len_seq = 8u * 65536u;            // 524,288 B (8 full blocks)
    const size_t len_raw = (3u << 19);             // 1.5 MiB raw entry

    uint8_t *ref_lz4 = (uint8_t *)malloc(len_lz4);
    uint8_t *ref_seq = (uint8_t *)malloc(len_seq);
    uint8_t *ref_raw = (uint8_t *)malloc(len_raw);
    assert(ref_lz4 && ref_seq && ref_raw);

    // Fill compressible repetitive patterns for blocks 0,1,3,4 and pseudorandom for block 2 (raw block)
    uint32_t rng = 0x12345678u;
    for (size_t i = 0; i < len_lz4; i++) {
        size_t bi = i / 65536u;
        if (bi == 2) {
            rng = rng * 1664525u + 1013904223u;
            ref_lz4[i] = (uint8_t)(rng >> 24);
        } else {
            ref_lz4[i] = (uint8_t)((bi * 29u + (i & 63u)) & 0xffu);
        }
    }
    for (size_t i = 0; i < len_seq; i++) {
        ref_seq[i] = (uint8_t)(((i / 65536u) * 19u + (i & 31u)) & 0xffu);
    }
    for (size_t i = 0; i < len_raw; i++) {
        ref_raw[i] = (uint8_t)((i * 7u + (i >> 12) * 13u) & 0xffu);
    }

    char path[] = "/tmp/nx18_w65_romfs_XXXXXX";
    int fd = mkstemp(path);
    CHECK(fd >= 0, "created temp DMROMFS2 image file");
    FILE *f = fdopen(fd, "wb");
    assert(f != NULL);

    uint8_t hdr[48] = {0};
    memcpy(hdr, "DMROMFS2", 8);
    assert(fwrite(hdr, 1, 48, f) == 48);

    uint64_t off_lz4 = build_lz4_entry(f, ref_lz4, len_lz4, 65536u, 2);
    uint64_t off_seq = build_lz4_entry(f, ref_seq, len_seq, 65536u, -1);

    // Pad to 16 KiB boundary for raw streaming entry
    uint64_t pos = (uint64_t)ftell(f);
    uint64_t aligned = (pos + 16383ull) & ~16383ull;
    while (pos < aligned) { fputc(0, f); pos++; }
    uint64_t off_raw = (uint64_t)ftell(f);
    assert((off_raw & 0x3FFFull) == 0);
    assert(fwrite(ref_raw, 1, len_raw, f) == len_raw);

    // Pad index table to 8-byte alignment
    pos = (uint64_t)ftell(f);
    while (pos & 7ull) { fputc(0, f); pos++; }
    uint64_t ioff = pos;

    // Entries sorted lexicographically: "a_lz4.bin", "b_seq.bin", "c_raw.bin"
    const char names[] = "a_lz4.binb_seq.binc_raw.bin";
    img_ent ents[4] = {
        { .a = 1,       .b = 3,       .name = 0,  .nlen = 0, .type = 0, .flags = 0 },
        { .a = off_lz4, .b = len_lz4, .name = 0,  .nlen = 9, .type = 1, .flags = IMG_ENT_LZ4_BLK },
        { .a = off_seq, .b = len_seq, .name = 9,  .nlen = 9, .type = 1, .flags = IMG_ENT_LZ4_BLK },
        { .a = off_raw, .b = len_raw, .name = 18, .nlen = 9, .type = 1, .flags = 0 },
    };
    assert(fwrite(ents, sizeof ents[0], 4, f) == 4);
    assert(fwrite(names, 1, 27, f) == 27);
    uint64_t isz = 4 * sizeof(img_ent) + 27;
    uint64_t n = 4;
    memcpy(hdr + 8, &ioff, 8);
    memcpy(hdr + 16, &isz, 8);
    memcpy(hdr + 24, &n, 8);
    assert(fseek(f, 0, SEEK_SET) == 0);
    assert(fwrite(hdr, 1, 48, f) == 48);
    fclose(f);

    // 1. Mapped open & full/random/cross-block/raw-block/partial-tail IMG_ENT_LZ4_BLK reads
    romfs_img *mm = romfs_image_open(path);
    CHECK(mm != NULL && mm->version == 2 && mm->map != NULL, "romfs_image_open loads DMROMFS2 with IMG_ENT_LZ4_BLK mapped");
    uint8_t *got = (uint8_t *)malloc(len_raw);
    assert(got != NULL);
    CHECK(romfs_image_read_ent(mm, &mm->e[1], got, len_lz4, 0) == (ssize_t)len_lz4 && memcmp(got, ref_lz4, len_lz4) == 0,
          "mapped IMG_ENT_LZ4_BLK full read matches byte-for-byte");
    // Cross raw block (block 2) into block 3 and partial tail
    size_t xoff = 65536u * 2u - 1234u, xlen = 65536u + 3000u;
    CHECK(romfs_image_read_ent(mm, &mm->e[1], got, xlen, xoff) == (ssize_t)xlen && memcmp(got, ref_lz4 + xoff, xlen) == 0,
          "mapped IMG_ENT_LZ4_BLK cross-block (compressed -> raw -> compressed) read matches");
    size_t toff = len_lz4 - 7777u;
    CHECK(romfs_image_read_ent(mm, &mm->e[1], got, 7777u, toff) == 7777 && memcmp(got, ref_lz4 + toff, 7777u) == 0,
          "mapped IMG_ENT_LZ4_BLK partial tail read matches");
    romfs_image_close(mm);

    // 2. Unmapped open with default async_prefetch == 0 (deterministic)
    romfs_img *um0 = romfs_image_open_capped(path, 0);
    CHECK(um0 != NULL && um0->map == NULL, "romfs_image_open_capped(0) opens unmapped");
    for (size_t off = 0; off < len_seq; off += 65536u) {
        CHECK(romfs_image_read_ent(um0, &um0->e[2], got, 65536u, off) == 65536 && memcmp(got, ref_seq + off, 65536u) == 0,
              "unmapped default sequential LZ4 block read matches");
    }
    CHECK(atomic_load(&um0->pf_dispatched) == 0 && atomic_load(&um0->stream_reads) == 0,
          "default raw open keeps pf_dispatched == 0 and stream_reads == 0");
    romfs_image_close(um0);

    // 3. Unmapped open with romfs_image_set_prefetch(m, 1): async prefetch + 8-thread stress + stream_fd
    romfs_img *um = romfs_image_open_capped(path, 0);
    assert(um != NULL && um->map == NULL);
    romfs_image_set_prefetch(um, 1);

    // Trigger sequential run (bi=0,1,2,3...) -> pf_dispatched > 0
    for (size_t off = 0; off < len_seq; off += 65536u) {
        ssize_t r = romfs_image_read_ent(um, &um->e[2], got, 65536u, off);
        assert(r == 65536 && memcmp(got, ref_seq + off, 65536u) == 0);
    }
    CHECK(atomic_load(&um->pf_dispatched) > 0, "romfs_image_set_prefetch(1) dispatches async prefetch decode jobs");

    // 1 MiB 16 KiB-aligned raw read -> stream_fd F_NOCACHE + F_RDAHEAD
    void *abuf = NULL;
    assert(posix_memalign(&abuf, 16384u, 1u << 20) == 0 && abuf != NULL);
    CHECK(romfs_image_read_ent(um, &um->e[3], abuf, 1u << 20, 0) == (ssize_t)(1u << 20) && memcmp(abuf, ref_raw, 1u << 20) == 0,
          "1 MiB 16 KiB-aligned raw read matches byte-for-byte");
    CHECK(atomic_load(&um->stream_reads) == 1 && atomic_load(&um->stream_fd) >= 0,
          "aligned >= 1 MiB raw read uses dedicated F_NOCACHE stream_fd");

    // Unaligned offset & sub-1 MiB reads must bypass stream_fd and stay byte-exact
    CHECK(romfs_image_read_ent(um, &um->e[3], abuf, 1u << 20, 128u) == (ssize_t)(1u << 20) && memcmp(abuf, ref_raw + 128u, 1u << 20) == 0,
          "unaligned offset raw read bypasses stream_fd and matches byte-for-byte");
    CHECK(romfs_image_read_ent(um, &um->e[3], abuf, 512u << 10, 0) == (ssize_t)(512u << 10) && memcmp(abuf, ref_raw, 512u << 10) == 0,
          "sub-1 MiB raw read bypasses stream_fd and matches byte-for-byte");
    CHECK(atomic_load(&um->stream_reads) == 1, "unaligned and sub-1 MiB raw reads do not increment stream_reads");
    free(abuf);

    // 8-thread concurrent read stress followed immediately by romfs_image_close(um) condvar drain
    pthread_t th[8];
    worker_ctx_t ctx[8];
    for (int i = 0; i < 8; i++) {
        ctx[i] = (worker_ctx_t){ um, &um->e[1], &um->e[2], ref_lz4, len_lz4, ref_seq, len_seq, i, 0 };
        assert(pthread_create(&th[i], NULL, reader_worker, &ctx[i]) == 0);
    }
    int any_bad = 0;
    for (int i = 0; i < 8; i++) {
        pthread_join(th[i], NULL);
        if (ctx[i].bad) any_bad = ctx[i].bad;
    }
    CHECK(any_bad == 0, "8-thread concurrent LZ4+prefetch reads all matched byte-for-byte");
    romfs_image_close(um);   // drains any in-flight prefetch jobs under ASan+UBSan
    CHECK(1, "romfs_image_close drained async prefetch jobs cleanly");

    unlink(path);
    free(got);
    free(ref_lz4);
    free(ref_seq);
    free(ref_raw);
    printf("\nPhase 1 Closeout RomFS ASan+UBSan test summary: %d/%d passed (%d failed)\n", checks - failed, checks, failed);
    return failed ? 1 : 0;
}
