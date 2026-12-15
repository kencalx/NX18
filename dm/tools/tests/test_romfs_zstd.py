#!/usr/bin/env python3
"""End-to-end verification of DMROMFS2 Zstd support across Python (romfs_image.py, romfs.py) and C (romfs_image.h, romfs_identity.h, dm_zstd.h)."""
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import romfs
import romfs_image

C_CHECK = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "romfs_image.h"
#include "romfs_identity.h"

static const img_ent *find_path(const romfs_img *m, const char *p) {
    uint64_t k = 0;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *e = strchr(p, '/');
        size_t len = e ? (size_t)(e - p) : strlen(p);
        if (m->e[k].type) return NULL;
        uint64_t lo = m->e[k].a, hi = lo + m->e[k].b;
        int ok = 0;
        while (lo < hi) {
            uint64_t mid = lo + (hi - lo) / 2;
            const img_ent *x = &m->e[mid];
            int c = memcmp(m->names + x->name, p, x->nlen < len ? x->nlen : len);
            if (!c) c = (x->nlen > len) - (x->nlen < len);
            if (!c) { k = mid; ok = 1; break; }
            if (c < 0) lo = mid + 1; else hi = mid;
        }
        if (!ok) return NULL;
        p = e ? e + 1 : p + len;
    }
    return &m->e[k];
}

typedef struct {
    romfs_img *img;
    const img_ent *ent;
    const uint8_t *ref;
    size_t len;
    uint32_t seed;
    int fails;
} worker_arg;

static void *worker_fn(void *arg) {
    worker_arg *w = (worker_arg *)arg;
    uint8_t *buf = (uint8_t *)malloc(200000);
    uint32_t st = w->seed;
    for (int it = 0; it < 1500; it++) {
        st = st * 1664525u + 1013904223u;
        size_t off = st % w->len;
        st = st * 1664525u + 1013904223u;
        size_t sz = 1 + (st % 180000);
        if (off + sz > w->len) sz = w->len - off;
        ssize_t got = romfs_image_read_ent(w->img, w->ent, buf, sz, off);
        if (got != (ssize_t)sz || memcmp(buf, w->ref + off, sz) != 0) {
            w->fails++;
            break;
        }
    }
    free(buf);
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 4) { fprintf(stderr, "usage: c_check <img_path> <entry_path> <ref_file>\n"); return 2; }
    romfs_id id;
    if (!romfs_id_of_image(argv[1], &id)) { fprintf(stderr, "romfs_id_of_image failed\n"); return 1; }
    printf("ID %llu %016llx\n", (unsigned long long)id.size, (unsigned long long)id.index);

    romfs_img *m = romfs_image_open(argv[1]);
    if (!m) { fprintf(stderr, "romfs_image_open failed errno=%d\n", errno); return 1; }
    const img_ent *x = find_path(m, argv[2]);
    if (!x || !x->type) { fprintf(stderr, "entry not found: %s\n", argv[2]); romfs_image_close(m); return 1; }

    FILE *rf = fopen(argv[3], "rb");
    if (!rf) { fprintf(stderr, "open ref failed\n"); romfs_image_close(m); return 1; }
    fseek(rf, 0, SEEK_END); size_t rlen = (size_t)ftell(rf); fseek(rf, 0, SEEK_SET);
    uint8_t *ref = (uint8_t *)malloc(rlen ? rlen : 1);
    if (rlen && fread(ref, 1, rlen, rf) != rlen) { fprintf(stderr, "read ref failed\n"); return 1; }
    fclose(rf);

    if (x->b != rlen) { fprintf(stderr, "size mismatch: img=%llu ref=%zu\n", (unsigned long long)x->b, rlen); return 1; }
    uint8_t *full = (uint8_t *)malloc(rlen ? rlen : 1);
    ssize_t got = romfs_image_read_ent(m, x, full, rlen, 0);
    if (got != (ssize_t)rlen || (rlen && memcmp(full, ref, rlen) != 0)) { fprintf(stderr, "full read mismatch\n"); return 1; }
    free(full);

    // 8 concurrent threads doing 1,500 random cross-block reads each (12,000 total reads).
    if (rlen > 0) {
        pthread_t th[8];
        worker_arg wa[8];
        for (int i = 0; i < 8; i++) {
            wa[i] = (worker_arg){m, x, ref, rlen, (uint32_t)(0x12345678u + i * 7919u), 0};
            pthread_create(&th[i], NULL, worker_fn, &wa[i]);
        }
        int total_fails = 0;
        for (int i = 0; i < 8; i++) { pthread_join(th[i], NULL); total_fails += wa[i].fails; }
        if (total_fails) { fprintf(stderr, "concurrent worker failures: %d\n", total_fails); return 1; }
    }
    free(ref);
    romfs_image_close(m);
    puts("OK");
    return 0;
}
'''


class RomFSZstdTests(unittest.TestCase):
    def test_seekable_block_and_single_frame_zstd_roundtrip_python_and_c(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / 'romfs'
            (src / 'sub').mkdir(parents=True)
            rng = random.Random(42)
            # 1. Large mixed file (> 128 KiB): compressible block 0, incompressible random block 1, compressible tail block 2.
            blk0 = (b'LEVEL_GEOMETRY_VERTEX_TABLE_0123456789ABCDEF' * 3000)[:131072]
            blk1 = rng.randbytes(131072)
            blk2 = (b'AUDIO_PCM_SILENCE_FRAME_' * 2500)[:50000]
            mixed = blk0 + blk1 + blk2
            (src / 'sub/mixed.bin').write_bytes(mixed)
            # 2. Small compressible file (<= 128 KiB -> IMG_ENT_ZSTD)
            small_c = b'{"dialog":"hello world","index":12345}\n' * 400
            (src / 'sub/small.json').write_bytes(small_c)
            # 3. Already-compressed .zs file (must stay RAW, flags == 0)
            z = romfs._zstd()
            assert z is not None
            zs_data = z.compress(b'already compressed asset' * 1000)
            (src / 'sub/already.zs').write_bytes(zs_data)
            # 4. Incompressible random file (must stay RAW, flags == 0)
            rand_data = rng.randbytes(200000)
            (src / 'sub/random.dat').write_bytes(rand_data)
            # 5. Tiny file (< 256 B -> RAW)
            (src / 'tiny.txt').write_bytes(b'hi')

            img_path = root / 'romfs.img'
            romfs_image.pack(src, img_path, zstd=True)
            img = romfs.Image(img_path)
            self.assertEqual(img.version, 2)
            # Verify flags for each entry
            self.assertEqual(img.entry(img.find('sub/mixed.bin'))[5], romfs.IMG_ENT_ZSTD_BLK)
            self.assertEqual(img.entry(img.find('sub/small.json'))[5], romfs.IMG_ENT_ZSTD)
            self.assertEqual(img.entry(img.find('sub/already.zs'))[5], 0)
            self.assertEqual(img.entry(img.find('sub/random.dat'))[5], 0)
            self.assertEqual(img.entry(img.find('tiny.txt'))[5], 0)
            # Verify real compression savings
            raw_sum = len(mixed) + len(small_c) + len(zs_data) + len(rand_data) + 2
            self.assertLess(img_path.stat().st_size, raw_sum - 150000)

            # Verify Python romfs.Path full & random seek/read + mmap
            rp = romfs.Path(img_path)
            self.assertEqual((rp / 'sub/mixed.bin').read_bytes(), mixed)
            self.assertEqual((rp / 'sub/small.json').read_bytes(), small_c)
            self.assertEqual((rp / 'sub/already.zs').read_bytes(), zs_data)
            self.assertEqual((rp / 'sub/random.dat').read_bytes(), rand_data)
            self.assertEqual((rp / 'tiny.txt').read_bytes(), b'hi')
            with romfs.open(rp / 'sub/mixed.bin', 'rb') as f:
                f.seek(131000)
                self.assertEqual(f.read(200), mixed[131000:131200])
                with romfs.mmap.mmap(f.fileno(), 0) as mm:
                    self.assertEqual(mm[131000:131200], mixed[131000:131200])
            self.assertEqual(romfs_image.format_mismatches(img_path), [])

            # Compile and run the C host reader + concurrent 8-thread stress test + romfs_id parity
            exe = root / 'c_check'
            c_src = root / 'c_check.c'
            c_src.write_text(C_CHECK)
            subprocess.run(['clang', '-O2', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-DDM_ZSTD=1',
                            '-I', str(REPO / 'dm/host'), '-I', str(REPO / 'dm/third_party/zstd'),
                            '-o', exe, c_src, str(REPO / 'dm/third_party/zstd/zstddeclib.c'), '-lpthread'], check=True)

            py_id = romfs_image.parse_identity(romfs_image.identity(img_path))
            for rel in ('sub/mixed.bin', 'sub/small.json', 'sub/already.zs', 'sub/random.dat', 'tiny.txt'):
                r = subprocess.run([exe, img_path, rel, src / rel], capture_output=True, text=True, check=True)
                self.assertIn('OK', r.stdout)
                id_line = r.stdout.splitlines()[0].split()
                self.assertEqual(int(id_line[1]), py_id['size'])
                self.assertEqual(id_line[2], py_id['index'])


if __name__ == '__main__':
    unittest.main()
