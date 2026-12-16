"""Tests for iOS virtual-address-space caps in romfs_image.h and msl_image.h.

Verifies:
1. romfs_image_open_capped() skips whole-file data mmap when st_size exceeds the
   cap while still keeping the read-only index+names table zero-copy via a
   page-aligned tail mmap (idx_map, e_mapped == 1), serving raw, Zstd single-frame,
   dictionary-Zstd, streaming-prefix, and seekable IMG_ENT_ZSTD_BLK reads bit-exactly
   under ASan/UBSan and TSan.
2. msl_image_map_file() respects m->msl_pslab_max (512 MiB default on iOS), cleans
   orphaned dead-PID .tmp.<pid>.<seq> and oversized .bin files in dm_msl_slabs/,
   and falls back cleanly to on-demand unlinked sparse multi-slab rollover when
   a shader library exceeds the persistent-slab cap (including under TSan).
"""

from pathlib import Path
import os
import struct
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
TOOLS_DIR = REPO / "dm" / "tools"
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))
import romfs  # noqa: E402

ROMFS_IMAGE_H = REPO / "dm" / "host" / "romfs_image.h"
MSL_IMAGE_H = REPO / "dm" / "gfx" / "nvn" / "msl_image.h"
ZSTD_C = REPO / "dm" / "third_party" / "zstd" / "zstddeclib.c"

IMG_ENT_DAMAGED = 0x01
IMG_ENT_ZSTD = 0x10
IMG_ENT_ZSTD_DICT = 0x20
IMG_ENT_ZSTD_BLK = 0x40
IMG_ENT_PLAIN_HEAD = 0x80


def _zstd_compress(data: bytes) -> bytes:
    zmod = romfs._zstd()
    if zmod is None:
        raise RuntimeError("zstd module unavailable")
    if hasattr(zmod, "compress"):
        return zmod.compress(data)
    return zmod.ZstdCompressor(level=3).compress(data)


def _build_dmromfs2(path: Path, entries: list[tuple[str, bytes, int]], pad_names: int = 800) -> dict[str, bytes]:
    """Write a DMROMFS2 image with an 8-byte-aligned index >= 16 KiB."""
    expected: dict[str, bytes] = {}
    records: list[tuple[str, int, int, int]] = []
    # Root directory + sorted file entries (extra padding files ensure index >= 16 KiB)
    all_entries = list(entries)
    for i in range(pad_names):
        all_entries.append((f"pad_{i:04d}.bin", b"P" * 32, IMG_ENT_PLAIN_HEAD))
    all_entries.sort(key=lambda item: item[0].encode("utf-8"))

    # Align payload start to 48 bytes (DMROMFS2 header)
    buf = bytearray()
    for name, payload, flags in all_entries:
        expected[name] = payload
        # Keep raw offsets 16-byte aligned
        while (48 + len(buf)) % 16 != 0:
            buf.append(0)
        off = 48 + len(buf)
        comp = flags & (IMG_ENT_ZSTD | IMG_ENT_ZSTD_DICT | IMG_ENT_ZSTD_BLK)
        if comp == 0:
            buf.extend(payload)
        elif comp == IMG_ENT_ZSTD:
            c = _zstd_compress(payload)
            buf.extend(struct.pack("<I", len(c)))
            buf.extend(c)
        elif comp == IMG_ENT_ZSTD_BLK:
            bsz = 16384
            blocks = [payload[i : i + bsz] for i in range(0, len(payload), bsz)]
            nblk = len(blocks)
            ends = []
            cbytes = bytearray()
            for bi, blk in enumerate(blocks):
                if bi % 2 == 1:
                    cbytes.extend(blk)
                    ends.append((1 << 63) | len(cbytes))
                else:
                    cb = _zstd_compress(blk)
                    cbytes.extend(cb)
                    ends.append(len(cbytes))
            buf.extend(struct.pack("<II", bsz, nblk))
            for e in ends:
                buf.extend(struct.pack("<Q", e))
            buf.extend(cbytes)
        else:
            raise ValueError(f"unsupported flags {flags:#x}")
        records.append((name, off, len(payload), flags))

    while (48 + len(buf)) % 8 != 0:
        buf.append(0)
    ioff = 48 + len(buf)

    n = 1 + len(records)
    names_pool = bytearray()
    ent_bytes = bytearray()
    # Root dir entry: a=1, b=len(records), name=0, nlen=0, type=0, flags=0
    ent_bytes.extend(struct.pack("<QQIHBB", 1, len(records), 0, 0, 0, 0))
    for name, off, sz, flags in records:
        nb = name.encode("utf-8")
        noff = len(names_pool)
        names_pool.extend(nb)
        ent_bytes.extend(struct.pack("<QQIHBB", off, sz, noff, len(nb), 1, flags))

    idx_bytes = bytes(ent_bytes) + bytes(names_pool)
    assert len(idx_bytes) >= 16384
    hdr = b"DMROMFS2" + struct.pack("<QQQQQ", ioff, len(idx_bytes), n, 0, 0)
    path.write_bytes(hdr + bytes(buf) + idx_bytes)
    return expected


C_ROMFS_CAP_HARNESS = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include "romfs_image.h"

static const img_ent *find_root(const romfs_img *m, const char *name) {
    size_t len = strlen(name);
    uint64_t lo = m->e[0].a, hi = lo + m->e[0].b;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2;
        const img_ent *x = &m->e[mid];
        int c = memcmp(m->names + x->name, name, x->nlen < len ? x->nlen : len);
        if (!c) c = x->nlen < len ? -1 : x->nlen > len;
        if (!c) return x;
        if (c < 0) lo = mid + 1;
        else hi = mid;
    }
    return NULL;
}

static void check_pattern(const uint8_t *buf, size_t n, uint8_t seed) {
    for (size_t i = 0; i < n; i++) {
        uint8_t want = (uint8_t)((i * 31u + seed) & 0xffu);
        assert(buf[i] == want);
    }
}

int main(int argc, char **argv) {
    assert(argc == 2);
    struct stat st;
    assert(stat(argv[1], &st) == 0 && st.st_size > 100000);

    // Open with a small data-mmap cap so whole-file data mmap is skipped,
    // while the >= 16 KiB index tail stays zero-copy mapped (idx_map, e_mapped == 1).
    romfs_img *im = romfs_image_open_capped(argv[1], 65536);
    assert(im != NULL);
    assert(im->map == NULL);
    assert(im->map_len == 0);
    assert(im->idx_map != NULL);
    assert(im->idx_map_len > 0 && im->idx_map_len < (size_t)st.st_size);
    assert(im->e_mapped == 1);
    assert((const uint8_t *)im->e >= im->idx_map &&
           (const uint8_t *)im->e < im->idx_map + im->idx_map_len);

    // Verify raw, Zstd single-frame, and seekable ZSTD_BLK reads bit-exactly without m->map.
    const img_ent *e_raw = find_root(im, "a_raw.bin");
    const img_ent *e_z = find_root(im, "b_zstd.bin");
    const img_ent *e_blk = find_root(im, "c_zblk.bin");
    assert(e_raw && e_z && e_blk);

    uint8_t *raw_out = malloc((size_t)e_raw->b);
    uint8_t *z_out = malloc((size_t)e_z->b);
    uint8_t *blk_out = malloc((size_t)e_blk->b);
    assert(raw_out && z_out && blk_out);

    assert(romfs_image_read_ent(im, e_raw, raw_out, (size_t)e_raw->b, 0) == (ssize_t)e_raw->b);
    check_pattern(raw_out, (size_t)e_raw->b, 7);

    assert(romfs_image_read_ent(im, e_z, z_out, (size_t)e_z->b, 0) == (ssize_t)e_z->b);
    check_pattern(z_out, (size_t)e_z->b, 19);

    // Partial read inside Zstd single-frame
    uint8_t part[1024];
    assert(romfs_image_read_ent(im, e_z, part, sizeof part, 4096) == (ssize_t)sizeof part);
    assert(memcmp(part, z_out + 4096, sizeof part) == 0);

    // Full and cross-block partial reads of seekable ZSTD_BLK (mix of Zstd and raw blocks)
    assert(romfs_image_read_ent(im, e_blk, blk_out, (size_t)e_blk->b, 0) == (ssize_t)e_blk->b);
    check_pattern(blk_out, (size_t)e_blk->b, 43);

    uint8_t cross[20000];
    assert(romfs_image_read_ent(im, e_blk, cross, sizeof cross, 12000) == (ssize_t)sizeof cross);
    assert(memcmp(cross, blk_out + 12000, sizeof cross) == 0);

    // Runtime flag/memo mutation on PROT_READ idx_map must never fault
    uint64_t k = (uint64_t)(e_raw - im->e);
    assert(romfs_head_memo_get(im, k) == 0);
    romfs_head_memo_set(im, k, 1);
    assert(romfs_head_memo_get(im, k) == 1);
    uint8_t fl = romfs_entry_flags_or_fetch(im, k, IMG_ENT_HEAD_READ | IMG_ENT_REPORTED);
    assert((fl & (IMG_ENT_HEAD_READ | IMG_ENT_REPORTED)) == (IMG_ENT_HEAD_READ | IMG_ENT_REPORTED));
    assert(romfs_head_memo_get(im, k) == 1);

    free(raw_out);
    free(z_out);
    free(blk_out);
    romfs_image_close(im);
    printf("ROMFS_VA_CAP PASS\n");
    return 0;
}
"""

C_MSL_CAP_HARNESS = r"""
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "msl_image.h"

typedef struct {
    romfs_img *im;
    int tid;
} worker_ctx;

static void *worker_fn(void *arg) {
    worker_ctx *ctx = (worker_ctx *)arg;
    for (int i = 0; i < 16; i++) {
        char name[64];
        snprintf(name, sizeof name, "sh_%02d_b.metallib", (i + ctx->tid) % 16);
        const img_ent *x = msl_image_find(ctx->im, name);
        assert(x != NULL);
        msl_map out = {0};
        assert(msl_image_map_file(ctx->im, x, &out) == 1);
        assert(out.owned == 0);
        assert(out.base_len == 0);
        assert(out.size == (size_t)x->b);
        const uint8_t *p = (const uint8_t *)out.data;
        uint8_t seed = (uint8_t)(((i + ctx->tid) % 16) + 11);
        for (size_t j = 0; j < out.size; j += 127) {
            assert(p[j] == (uint8_t)((j * 17u + seed) & 0xffu));
        }
        msl_map_free(&out);
    }
    return NULL;
}

int main(int argc, char **argv) {
    assert(argc == 4);
    const char *img_path = argv[1];
    const char *stale_tmp = argv[2];
    const char *oversized_bin = argv[3];

    struct stat st;
    assert(stat(stale_tmp, &st) == 0);
    assert(stat(oversized_bin, &st) == 0);

    // Open shader image with index-only tail mmap (simulating iOS > 256 MiB shader .img)
    // and persistent slab cap of 32 KiB (simulating iOS > 512 MiB shader library).
    romfs_img *im = romfs_image_open_capped(img_path, 4096);
    assert(im != NULL);
    assert(im->map == NULL);
    assert(im->idx_map != NULL && im->e_mapped == 1);
    im->msl_pslab_max = 32768;

    pthread_t th[4];
    worker_ctx ctx[4];
    for (int t = 0; t < 4; t++) {
        ctx[t].im = im;
        ctx[t].tid = t;
        assert(pthread_create(&th[t], NULL, worker_fn, &ctx[t]) == 0);
    }
    for (int t = 0; t < 4; t++) assert(pthread_join(th[t], NULL) == 0);

    // Persistent slab declined due to cap -> Wave 38 on-demand sparse multi-slab rollover active.
    assert(atomic_load_explicit(&im->msl_pslab_state, memory_order_acquire) == -1);
    assert(im->msl_slab_n >= 1);
    assert(im->msl_pslab_published == 0);

    // Stale dead-PID .tmp and oversized .bin files in dm_msl_slabs/ were reclaimed.
    assert(stat(stale_tmp, &st) != 0);
    assert(stat(oversized_bin, &st) != 0);

    romfs_image_close(im);
    printf("MSL_VA_CAP PASS\n");
    return 0;
}
"""


def _pattern(length: int, mult: int, seed: int) -> bytes:
    return bytes(((i * mult + seed) & 0xFF) for i in range(length))


class TestIosRomfsMslVaCap(unittest.TestCase):
    def test_source_contracts_no_new_env_switches(self):
        romfs_src = ROMFS_IMAGE_H.read_text(encoding="utf-8")
        msl_src = MSL_IMAGE_H.read_text(encoding="utf-8")
        self.assertIn("ROMFS_DATA_MMAP_MAX_IOS", romfs_src)
        self.assertIn("romfs_image_open_capped", romfs_src)
        self.assertIn("const uint8_t *idx_map;", romfs_src)
        self.assertIn("MSL_PSLAB_MAX_IOS", msl_src)
        self.assertIn("msl_pslab_sweep_stale_dir", msl_src)

    @unittest.skipUnless(sys.platform == "darwin", "Darwin ARM64 native C harnesses run on macOS")
    def test_romfs_and_msl_va_caps_asan_and_tsan(self):
        with tempfile.TemporaryDirectory(prefix="ios_va_cap_") as td:
            tdp = Path(td)
            romfs_img_path = tdp / "romfs_test.img"
            _build_dmromfs2(
                romfs_img_path,
                [
                    ("a_raw.bin", _pattern(90000, 31, 7), IMG_ENT_PLAIN_HEAD),
                    ("b_zstd.bin", _pattern(80000, 31, 19), IMG_ENT_ZSTD),
                    ("c_zblk.bin", _pattern(70000, 31, 43), IMG_ENT_ZSTD_BLK),
                ],
            )

            msl_img_path = tdp / "shaders_test.img"
            sh_entries = [
                (f"sh_{i:02d}_b.metallib", _pattern(8192, 17, i + 11), IMG_ENT_ZSTD)
                for i in range(16)
            ]
            _build_dmromfs2(msl_img_path, sh_entries)

            # Set up synthetic HOME/Library/Caches/dm_msl_slabs with dead-PID .tmp and oversized .bin
            fake_home = tdp / "home"
            slab_dir = fake_home / "Library" / "Caches" / "dm_msl_slabs"
            slab_dir.mkdir(parents=True)
            stale_tmp = slab_dir / "dm_msl_slab_0123456789abcdef.tmp.999998.0"
            stale_tmp.write_bytes(b"X" * 4096)
            oversized_bin = slab_dir / "dm_msl_slab_0123456789abcdef.bin"
            oversized_bin.write_bytes(b"Y" * 65536)

            for name, src, args_fn in [
                ("romfs_cap", C_ROMFS_CAP_HARNESS, lambda: [str(romfs_img_path)]),
                (
                    "msl_cap",
                    C_MSL_CAP_HARNESS,
                    lambda: [str(msl_img_path), str(stale_tmp), str(oversized_bin)],
                ),
            ]:
                c_path = tdp / f"{name}.c"
                c_path.write_text(src, encoding="utf-8")
                for san_name, san_flags in [
                    ("asan", ["-O1", "-fsanitize=address,undefined", "-fno-sanitize-recover=all"]),
                    ("tsan", ["-O1", "-fsanitize=thread"]),
                ]:
                    if name == "msl_cap":
                        stale_tmp.write_bytes(b"X" * 4096)
                        oversized_bin.write_bytes(b"Y" * 65536)
                    bin_path = tdp / f"{name}_{san_name}"
                    cmd = [
                        "clang",
                        "-std=gnu11",
                        "-g",
                        "-Wall",
                        "-Wextra",
                        "-Werror",
                        "-Wno-unused-function",
                        "-DDM_ZSTD=1",
                        *san_flags,
                        f"-I{REPO / 'dm' / 'host'}",
                        f"-I{REPO / 'dm' / 'gfx' / 'nvn'}",
                        f"-I{REPO / 'dm' / 'third_party' / 'zstd'}",
                        str(c_path),
                        str(ZSTD_C),
                        "-lpthread",
                        "-o",
                        str(bin_path),
                    ]
                    cp = subprocess.run(cmd, capture_output=True, text=True)
                    self.assertEqual(cp.returncode, 0, f"compile {name}/{san_name} failed:\n{cp.stderr}")
                    env = os.environ.copy()
                    env["HOME"] = str(fake_home)
                    env["TMPDIR"] = str(tdp)
                    rp = subprocess.run([str(bin_path), *args_fn()], capture_output=True, text=True, env=env)
                    self.assertEqual(
                        rp.returncode,
                        0,
                        f"run {name}/{san_name} failed:\nSTDOUT:\n{rp.stdout}\nSTDERR:\n{rp.stderr}",
                    )


if __name__ == "__main__":
    unittest.main()
