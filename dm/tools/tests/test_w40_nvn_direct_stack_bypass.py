"""Wave 40 Track 4 (W40-4): Direct guest-stack bypass for audited pure-leaf NVN entry points.

Static audit (all platforms):
  - Parses g_nvn_direct_prefixes and g_nvn_direct_exact directly from dm/gfx/nvn/hle_nvn.c.
  - Verifies every NVN(...) / NVN_NOPROTO(...) matched by nvn_is_direct_leaf is a pure C leaf
    (no Metal/ObjC, no pool_null / dm_bigstack_caller, no locks/allocs/snprintf, no large local
    stack arrays > 128 B, and no transitive static helper calls into forbidden operations).
  - Verifies critical heavy / Metal / dm_bigstack_caller functions remain on nvn_big_entry.
  - Verifies nvn_prof_install still wraps all implemented direct-leaf functions under DM_NVN_PROF=1.

Hardware execution + benchmark (macOS Darwin ARM64 with clang):
  - Compiles real nvn_tex.c + representative direct-leaf NVN operations with -O2 -fstack-usage
    and asserts leaf stack usage <= 128 B (and layout helpers <= 256 B).
  - Maps a 4 KiB guest stack directly above a PROT_NONE guard page, executes direct-leaf
    operations directly on that guest stack without pivoting (asserting SP stayed inside the
    4 KiB guest stack and return values are exact), and benchmarks 10,000,000 direct calls vs
    _dm_bigstack_enter.
"""

from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
HLE_NVN_C = REPO_ROOT / "dm" / "gfx" / "nvn" / "hle_nvn.c"
NVN_TEX_C = REPO_ROOT / "dm" / "gfx" / "nvn" / "nvn_tex.c"
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"

FORBIDDEN_TOKENS = (
    "mtl_",
    "pool_null",
    "dm_bigstack_caller",
    "pthread_",
    "os_unfair_",
    "malloc(",
    "calloc(",
    "realloc(",
    "free(",
    "snprintf",
    "vsnprintf",
    "sscanf",
    "wa_change",
    "itv_note",
    "buf_mark_addressed",
    "write_texels",
    "nvn_queue_",
    "sub_lock",
    "nq_",
)

TRANSITIVE_FORBIDDEN_TOKENS = (
    "mtl_",
    "pool_null",
    "dm_bigstack_caller",
    "pthread_mutex_",
    "pthread_cond_",
    "os_unfair_",
    "malloc(",
    "calloc(",
    "realloc(",
    "free(",
    "snprintf",
    "vsnprintf",
    "sscanf",
    "wa_change",
    "itv_note",
    "buf_mark_addressed",
    "write_texels",
    "nvn_queue_",
    "sub_lock",
    "nq_",
)

MUST_STAY_BIGSTACK = (
    "nvnWindowSetPresentInterval",
    "nvnWindowSetNumActiveTextures",
    "nvnWindowGetPresentInterval",
    "nvnBufferInitialize",
    "nvnBufferGetAddress",
    "nvnMemoryPoolGetSize",
    "nvnMemoryPoolGetFlags",
    "nvnMemoryPoolGetBufferAddress",
    "nvnDeviceGetInteger",
    "nvnQueueSubmitCommands",
    "nvnQueuePresentTexture",
    "nvnWindowAcquireTexture",
    "nvnTextureInitialize",
    "nvnProgramSetShaders",
)

TYPE_SIZES = {
    "char": 1,
    "signed char": 1,
    "unsigned char": 1,
    "int8_t": 1,
    "uint8_t": 1,
    "NVNboolean": 1,
    "short": 2,
    "int16_t": 2,
    "uint16_t": 2,
    "int": 4,
    "unsigned": 4,
    "unsigned int": 4,
    "int32_t": 4,
    "uint32_t": 4,
    "float": 4,
    "long": 8,
    "int64_t": 8,
    "uint64_t": 8,
    "size_t": 8,
    "ptrdiff_t": 8,
    "uintptr_t": 8,
    "double": 8,
    "void*": 8,
}


def strip_comments_and_strings(text: str) -> str:
    """Replace C comments and string/char literals with spaces while preserving line structure."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif c == "/" and i + 1 < n and text[i + 1] == "*":
            out.append(" ")
            out.append(" ")
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            if i + 1 < n:
                out.append(" ")
                out.append(" ")
                i += 2
        elif c in ('"', "'"):
            q = c
            out.append(" ")
            i += 1
            while i < n and text[i] != q:
                if text[i] == "\\" and i + 1 < n:
                    out.append(" ")
                    out.append(" ")
                    i += 2
                else:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
            if i < n:
                out.append(" ")
                i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def extract_string_array(src: str, array_name: str) -> list[str]:
    """Extract a `static const char *const <array_name>[] = { ... };` string list from C source."""
    pat = re.compile(
        rf"static\s+const\s+char\s*\*\s*const\s+{re.escape(array_name)}\s*\[\s*\]\s*=\s*\{{(.*?)\}};",
        re.DOTALL,
    )
    m = pat.search(src)
    if not m:
        raise AssertionError(f"Could not find static string array {array_name} in {HLE_NVN_C}")
    # Remove C comments inside initializer before pulling string literals
    body = re.sub(r"//[^\n]*", "", m.group(1))
    body = re.sub(r"/\*.*?\*/", "", body, flags=re.DOTALL)
    return re.findall(r'"([^"]+)"', body)


def parse_nvn_definitions(src: str, clean: str) -> dict[str, tuple[int, str, str]]:
    """Return {func_name: (line_no, raw_body, clean_body)} for all NVN / NVN_NOPROTO definitions."""
    funcs: dict[str, tuple[int, str, str]] = {}
    pat = re.compile(r"(?m)^[ \t]*NVN(?:_NOPROTO)?\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,")
    for m in pat.finditer(clean):
        name = m.group(1)
        j = clean.index("(", m.start())
        depth = 0
        while j < len(clean):
            if clean[j] == "(":
                depth += 1
            elif clean[j] == ")":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        k = j + 1
        while k < len(clean) and clean[k].isspace():
            k += 1
        if k >= len(clean) or clean[k] != "{":
            continue
        bdepth = 0
        end = k
        while end < len(clean):
            if clean[end] == "{":
                bdepth += 1
            elif clean[end] == "}":
                bdepth -= 1
                if bdepth == 0:
                    break
            end += 1
        line_no = src.count("\n", 0, m.start()) + 1
        funcs[name] = (line_no, src[k : end + 1], clean[k : end + 1])
    return funcs


def parse_static_helpers(clean: str) -> dict[str, str]:
    """Return {helper_name: clean_body} for top-level static C helper functions in hle_nvn.c."""
    helpers: dict[str, str] = {}
    pat = re.compile(
        r"(?m)^static\s+(?:inline\s+)?[A-Za-z_][A-Za-z0-9_\s\*]*?\b([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{}]*\)\s*\{"
    )
    for m in pat.finditer(clean):
        name = m.group(1)
        k = m.end() - 1
        bdepth = 0
        end = k
        while end < len(clean):
            if clean[end] == "{":
                bdepth += 1
            elif clean[end] == "}":
                bdepth -= 1
                if bdepth == 0:
                    break
            end += 1
        helpers[name] = clean[k : end + 1]
    return helpers


def find_large_local_arrays(clean_body: str, limit_bytes: int = 128) -> list[tuple[str, int]]:
    """Detect local non-static array declarations whose estimated size exceeds limit_bytes."""
    hits: list[tuple[str, int]] = []
    # Match declarations like `char buf[256]`, `uint32_t *o[4]`, `float v[16][6]`
    decl_pat = re.compile(
        r"(?m)(?:^|[;{}])\s*(?!static\b)(?:const\s+)?([A-Za-z_][A-Za-z0-9_]*(?:\s+\*)?)\s*\*?\s*([A-Za-z_][A-Za-z0-9_]*)\s*((?:\[[^\]]+\])+)"
    )
    for m in decl_pat.finditer(clean_body):
        ctype = m.group(1).strip()
        if ctype in ("return", "else", "case", "typedef", "sizeof"):
            continue
        dims_raw = re.findall(r"\[([^\]]+)\]", m.group(3))
        total_elems = 1
        for dim in dims_raw:
            dim_s = dim.strip()
            if re.fullmatch(r"(?:0x[0-9a-fA-F]+|\d+)[uUlL]*", dim_s):
                total_elems *= int(dim_s.rstrip("uUlL"), 0)
            else:
                # Non-literal dimension (macro/VLA): conservatively flag if > 1
                total_elems *= 1024
        is_ptr = "*" in m.group(0).split("[")[0]
        elem_sz = 8 if is_ptr else TYPE_SIZES.get(ctype, 16)
        est_bytes = total_elems * elem_sz
        if est_bytes > limit_bytes:
            hits.append((m.group(0).strip(), est_bytes))
    return hits


class TestW40NvnDirectStackBypass(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.src = HLE_NVN_C.read_text(encoding="utf-8")
        cls.clean = strip_comments_and_strings(cls.src)
        cls.prefixes = extract_string_array(cls.src, "g_nvn_direct_prefixes")
        cls.exact = extract_string_array(cls.src, "g_nvn_direct_exact")
        cls.funcs = parse_nvn_definitions(cls.src, cls.clean)
        cls.helpers = parse_static_helpers(cls.clean)
        cls.non_cmd = {
            k: v for k, v in cls.funcs.items() if not k.startswith("nvnCommandBuffer")
        }

    def is_direct_leaf(self, name: str) -> bool:
        return any(name.startswith(p) for p in self.prefixes) or name in self.exact

    def test_wiring_and_prof_compatibility(self) -> None:
        self.assertIn("static int nvn_is_direct_leaf(const char *name)", self.src)
        self.assertIn("if (nvn_is_direct_leaf(nvn_names[i])) { ndirect++; continue; }", self.src)
        # Verify nvn_prof_install wraps every non-unimpl slot (except nvnQueuePresentTexture),
        # so direct-leaf functions that skip nvn_big_entry are still wrapped when DM_NVN_PROF=1.
        prof_m = re.search(
            r"static\s+void\s+nvn_prof_install\s*\(void\)\s*\{(.*?)\n\}",
            self.src,
            re.DOTALL,
        )
        self.assertIsNotNone(prof_m, "nvn_prof_install not found")
        prof_body = prof_m.group(1)
        self.assertIn("nvn_slot[i].fn != (void *)nvn_unimpl_entry", prof_body)
        self.assertIn("nvn_real[i] = nvn_slot[i].fn", prof_body)
        self.assertIn("nvn_slot[i].fn = (void *)nvn_prof_entry", prof_body)

    def test_allowlist_hygiene_and_minimum_count(self) -> None:
        # No duplicate exact entries and no overlap with prefixes
        self.assertEqual(len(self.exact), len(set(self.exact)), "Duplicate entries in g_nvn_direct_exact")
        self.assertEqual(len(self.prefixes), len(set(self.prefixes)), "Duplicate entries in g_nvn_direct_prefixes")
        overlapping = [e for e in self.exact if any(e.startswith(p) for p in self.prefixes)]
        self.assertEqual(overlapping, [], f"Exact entries already covered by prefixes: {overlapping}")

        # Every exact entry must correspond to a real implemented NVN function in hle_nvn.c
        missing = [e for e in self.exact if e not in self.non_cmd]
        self.assertEqual(missing, [], f"Exact entries not implemented in hle_nvn.c: {missing}")

        # Every prefix must match at least one implemented non-CommandBuffer NVN function
        unused = [p for p in self.prefixes if not any(n.startswith(p) for n in self.non_cmd)]
        self.assertEqual(unused, [], f"Unused prefixes in g_nvn_direct_prefixes: {unused}")

        matched = [n for n in sorted(self.non_cmd) if self.is_direct_leaf(n)]
        self.assertGreaterEqual(
            len(matched),
            250,
            f"Expected at least 250 direct-leaf non-CommandBuffer NVN functions, got {len(matched)}",
        )

    def test_matched_functions_have_no_forbidden_tokens_or_large_arrays(self) -> None:
        matched = [n for n in sorted(self.non_cmd) if self.is_direct_leaf(n)]
        token_violations = []
        array_violations = []
        for name in matched:
            line_no, _raw, cln = self.non_cmd[name]
            hits = [tok for tok in FORBIDDEN_TOKENS if tok in cln]
            if hits:
                token_violations.append((name, line_no, hits))
            arrs = find_large_local_arrays(cln, limit_bytes=128)
            if arrs:
                array_violations.append((name, line_no, arrs))

        self.assertEqual(
            token_violations,
            [],
            f"Forbidden tokens found in direct-leaf functions: {token_violations}",
        )
        self.assertEqual(
            array_violations,
            [],
            f"Large local stack arrays (>128 B) found in direct-leaf functions: {array_violations}",
        )

    def test_transitive_static_helpers_are_pure_and_small(self) -> None:
        call_pat = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\(")
        matched = [n for n in sorted(self.non_cmd) if self.is_direct_leaf(n)]
        violations = []
        for name in matched:
            line_no, _raw, cln = self.non_cmd[name]
            visited = set()
            queue = [m.group(1) for m in call_pat.finditer(cln)]
            while queue:
                callee = queue.pop()
                if callee in visited or callee not in self.helpers:
                    continue
                visited.add(callee)
                hbody = self.helpers[callee]
                hits = [tok for tok in TRANSITIVE_FORBIDDEN_TOKENS if tok in hbody]
                if hits:
                    violations.append((name, line_no, callee, hits))
                arrs = find_large_local_arrays(hbody, limit_bytes=256)
                if arrs:
                    violations.append((name, line_no, callee, f"large_array:{arrs}"))
                for m in call_pat.finditer(hbody):
                    nxt = m.group(1)
                    if nxt in self.helpers and nxt not in visited:
                        queue.append(nxt)
        self.assertEqual(
            violations,
            [],
            f"Direct-leaf functions transitively call unsafe static helpers: {violations}",
        )

    def test_heavy_and_bigstack_caller_functions_not_bypassed(self) -> None:
        wrongly_matched = [name for name in MUST_STAY_BIGSTACK if self.is_direct_leaf(name)]
        self.assertEqual(
            wrongly_matched,
            [],
            f"Heavy / Metal / dm_bigstack_caller functions MUST NOT match nvn_is_direct_leaf: {wrongly_matched}",
        )
        # Also confirm every function in MUST_STAY_BIGSTACK actually exists in hle_nvn.c
        for name in MUST_STAY_BIGSTACK:
            self.assertIn(name, self.non_cmd, f"Expected heavy function {name} in hle_nvn.c")

    @unittest.skipUnless(
        sys.platform == "darwin" and platform.machine() == "arm64" and shutil.which("clang"),
        "Hardware ARM64 -fstack-usage, 4 KiB guard-page guest stack, and benchmark run on macOS ARM64",
    )
    def test_darwin_arm64_stack_usage_guard_page_and_benchmark(self) -> None:
        leaf_c = r'''
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "nvn_tex.h"

typedef struct {
    uint64_t target : 3, src_rgb : 7, dst_rgb : 7, src_a : 7, dst_a : 7,
             eq_rgb : 3, eq_a : 3, adv : 6, adv_npm : 1, adv_ovl : 2, adv_dst_free : 1, pad : 17;
} blend_st;

typedef struct {
    uint64_t dt : 1, dw : 1, df : 4, st : 1, sf_f : 4, sf_b : 4,
             fail_f : 4, zfail_f : 4, zpass_f : 4, fail_b : 4, zfail_b : 4, zpass_b : 4;
} ds_st;

typedef struct {
    uint8_t set_levels : 1, set_layers : 1, set_format : 1, set_target : 1, set_swizzle : 1, set_dsmode : 1, dsmode : 2;
    uint8_t target, base_level, nlevels;
    uint16_t format, min_layer, nlayers;
    uint8_t swz[4];
    uint16_t _rsv;
} view_t;

typedef struct {
    void *dev;
    nvn_texdesc d;
    void *pool;
    int64_t off;
    uint8_t has_layout, layout[8];
    const void *pkg_data;
    uint8_t set_swz : 1, stencil : 1;
    uint16_t swz;
} tex_builder_t;

typedef struct {
    int numTiledLevels, tileWidth, tileHeight, tileDepth;
} sparse_tile_layout_t;

__attribute__((noinline))
void leaf_blend_defaults(blend_st *s) {
    *s = (blend_st){0, 2, 1, 2, 1, 0, 0, 0, 0, 0, 0, 0};
}

__attribute__((noinline))
void leaf_blend_set_func(blend_st *s, uint32_t sr, uint32_t dr, uint32_t sa, uint32_t da) {
    s->src_rgb = sr; s->dst_rgb = dr; s->src_a = sa; s->dst_a = da;
}

__attribute__((noinline))
void leaf_ds_defaults(ds_st *s) {
    *s = (ds_st){0, 1, 2, 0, 8, 8, 1, 1, 1, 1, 1, 1};
}

__attribute__((noinline))
uint64_t leaf_device_get_texture_handle(const void *dev, int tex, int samp) {
    (void)dev;
    return (uint64_t)(uint32_t)tex | ((uint64_t)(uint32_t)samp << 20);
}

__attribute__((noinline))
int leaf_texture_view_compare(const view_t *x, const view_t *y) {
    return x->set_levels == y->set_levels && x->set_layers == y->set_layers &&
           x->set_format == y->set_format && x->set_target == y->set_target &&
           x->set_swizzle == y->set_swizzle && x->set_dsmode == y->set_dsmode &&
           (!x->set_levels || (x->base_level == y->base_level && x->nlevels == y->nlevels)) &&
           (!x->set_layers || (x->min_layer == y->min_layer && x->nlayers == y->nlayers)) &&
           (!x->set_format || x->format == y->format) &&
           (!x->set_target || x->target == y->target) &&
           (!x->set_swizzle || !memcmp(x->swz, y->swz, sizeof x->swz)) &&
           (!x->set_dsmode || x->dsmode == y->dsmode);
}

__attribute__((noinline))
size_t leaf_texture_builder_get_storage_size(const tex_builder_t *b) {
    nvn_texlayout L;
    nvn_tex_layout(&b->d, &L);
    return (size_t)L.size;
}

__attribute__((noinline))
void leaf_texture_get_sparse_tile_layout(const nvn_texdesc *d, sparse_tile_layout_t *o) {
    uint32_t tw, th, td;
    memset(o, 0, sizeof *o);
    o->numTiledLevels = nvn_tex_sparse_tiles(d, &tw, &th, &td);
    o->tileWidth = (int)tw;
    o->tileHeight = (int)th;
    o->tileDepth = (int)td;
}

__attribute__((noinline))
size_t leaf_texture_get_zcull_size(const nvn_texdesc *d) {
    uint64_t wt = ((uint64_t)d->width + 31) / 32;
    uint64_t ht = ((uint64_t)d->height + 31) / 32;
    uint64_t dt = d->depth ? d->depth : 1;
    uint64_t tiles = 0;
    if (__builtin_mul_overflow(wt, ht, &tiles) ||
        __builtin_mul_overflow(tiles, dt, &tiles) ||
        tiles > (UINT64_MAX - 0xff) / 8)
        return 0x100;
    return tiles ? (size_t)((tiles * 8 + 0xff) & ~0xffull) : 0x100;
}

__attribute__((noinline))
uintptr_t leaf_observe_sp_and_handle(const void *dev, int tex, int samp, uintptr_t *sp_out) {
    uintptr_t sp_val;
    __asm__ volatile("mov %0, sp" : "=r"(sp_val));
    *sp_out = sp_val;
    return (uintptr_t)leaf_device_get_texture_handle(dev, tex, samp);
}
'''

        harness_c = r'''
#include <assert.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "nvn_tex.h"

typedef struct {
    uint64_t target : 3, src_rgb : 7, dst_rgb : 7, src_a : 7, dst_a : 7,
             eq_rgb : 3, eq_a : 3, adv : 6, adv_npm : 1, adv_ovl : 2, adv_dst_free : 1, pad : 17;
} blend_st;
typedef struct {
    uint64_t dt : 1, dw : 1, df : 4, st : 1, sf_f : 4, sf_b : 4,
             fail_f : 4, zfail_f : 4, zpass_f : 4, fail_b : 4, zfail_b : 4, zpass_b : 4;
} ds_st;
typedef struct {
    uint8_t set_levels : 1, set_layers : 1, set_format : 1, set_target : 1, set_swizzle : 1, set_dsmode : 1, dsmode : 2;
    uint8_t target, base_level, nlevels;
    uint16_t format, min_layer, nlayers;
    uint8_t swz[4];
    uint16_t _rsv;
} view_t;
typedef struct {
    void *dev;
    nvn_texdesc d;
    void *pool;
    int64_t off;
    uint8_t has_layout, layout[8];
    const void *pkg_data;
    uint8_t set_swz : 1, stencil : 1;
    uint16_t swz;
} tex_builder_t;
typedef struct {
    int numTiledLevels, tileWidth, tileHeight, tileDepth;
} sparse_tile_layout_t;

extern void leaf_blend_defaults(blend_st *s);
extern void leaf_blend_set_func(blend_st *s, uint32_t sr, uint32_t dr, uint32_t sa, uint32_t da);
extern void leaf_ds_defaults(ds_st *s);
extern uint64_t leaf_device_get_texture_handle(const void *dev, int tex, int samp);
extern int leaf_texture_view_compare(const view_t *x, const view_t *y);
extern size_t leaf_texture_builder_get_storage_size(const tex_builder_t *b);
extern void leaf_texture_get_sparse_tile_layout(const nvn_texdesc *d, sparse_tile_layout_t *o);
extern size_t leaf_texture_get_zcull_size(const nvn_texdesc *d);
extern uintptr_t leaf_observe_sp_and_handle(const void *dev, int tex, int samp, uintptr_t *sp_out);

static uintptr_t g_guest_lo, g_guest_hi;
static pthread_key_t g_bs_key;
static pthread_once_t g_bs_once = PTHREAD_ONCE_INIT;

#define BS_SIZE (512u << 10)
#define BS_GUARD 16384u
static void bs_free(void *top) { if (top) munmap((uint8_t *)top - BS_SIZE - BS_GUARD, BS_SIZE + BS_GUARD); }
static void bs_init(void) { pthread_key_create(&g_bs_key, bs_free); }

uintptr_t dm_bigstack_top(uintptr_t sp) {
    if (sp < g_guest_lo || sp >= g_guest_hi) return 0;
    pthread_once(&g_bs_once, bs_init);
    uint8_t *top = pthread_getspecific(g_bs_key);
    if (!top) {
        uint8_t *m = mmap(NULL, BS_SIZE + BS_GUARD, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (m == MAP_FAILED) abort();
        mprotect(m, BS_GUARD, PROT_NONE);
        top = m + BS_GUARD + BS_SIZE;
        pthread_setspecific(g_bs_key, top);
    }
    return (uintptr_t)top;
}

__asm__(
    ".text\n"
    ".p2align 2\n"
    ".globl _dm_bigstack_enter\n"
    "_dm_bigstack_enter:\n"
    "    sub sp, sp, #0xa0\n"
    "    stp x29, x30, [sp, #0x90]\n"
    "    add x29, sp, #0x90\n"
    "    stp x0, x1, [sp, #0x00]\n"
    "    stp x2, x3, [sp, #0x10]\n"
    "    stp x4, x5, [sp, #0x20]\n"
    "    stp x6, x7, [sp, #0x30]\n"
    "    stp x8, x16, [sp, #0x40]\n"
    "    stp d0, d1, [sp, #0x50]\n"
    "    stp d2, d3, [sp, #0x60]\n"
    "    stp d4, d5, [sp, #0x70]\n"
    "    stp d6, d7, [sp, #0x80]\n"
    "    mov x0, sp\n"
    "    bl _dm_bigstack_top\n"
    "    mov x17, x0\n"
    "    ldp x0, x1, [sp, #0x00]\n"
    "    ldp x2, x3, [sp, #0x10]\n"
    "    ldp x4, x5, [sp, #0x20]\n"
    "    ldp x6, x7, [sp, #0x30]\n"
    "    ldp x8, x16, [sp, #0x40]\n"
    "    ldp d0, d1, [sp, #0x50]\n"
    "    ldp d2, d3, [sp, #0x60]\n"
    "    ldp d4, d5, [sp, #0x70]\n"
    "    ldp d6, d7, [sp, #0x80]\n"
    "    cbz x17, 1f\n"
    "    mov x9, sp\n"
    "    ldr x10, [x9, #0x98]\n"
    "    mov sp, x17\n"
    "    stp x9, x10, [sp, #-16]!\n"
    "    blr x16\n"
    "    ldr x9, [sp]\n"
    "    mov sp, x9\n"
    "    ldp x29, x30, [sp, #0x90]\n"
    "    add sp, sp, #0xa0\n"
    "    ret\n"
    "1:\n"
    "    ldp x29, x30, [sp, #0x90]\n"
    "    add sp, sp, #0xa0\n"
    "    br x16\n"
);

extern uint64_t run_on_guest_stack(uintptr_t guest_sp_top, uint64_t (*fn)(uint64_t), uint64_t arg);
__asm__(
    ".text\n"
    ".p2align 2\n"
    ".globl _run_on_guest_stack\n"
    "_run_on_guest_stack:\n"
    "    stp x29, x30, [sp, #-32]!\n"
    "    mov x29, sp\n"
    "    str x19, [sp, #16]\n"
    "    mov x19, sp\n"
    "    mov sp, x0\n"
    "    mov x9, x1\n"
    "    mov x0, x2\n"
    "    blr x9\n"
    "    mov sp, x19\n"
    "    ldr x19, [sp, #16]\n"
    "    ldp x29, x30, [sp], #32\n"
    "    ret\n"
);

extern uint64_t call_via_bigstack(void *target, uint64_t a0, uint64_t a1, uint64_t a2);
__asm__(
    ".text\n"
    ".p2align 2\n"
    ".globl _call_via_bigstack\n"
    "_call_via_bigstack:\n"
    "    mov x16, x0\n"
    "    mov x0, x1\n"
    "    mov x1, x2\n"
    "    mov x2, x3\n"
    "    b _dm_bigstack_enter\n"
);

static uint64_t now_ns(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom);
}

typedef struct {
    uintptr_t observed_sp;
    uint64_t handle;
    size_t storage_size;
    size_t zcull_size;
    int sparse_levels;
    int view_eq;
    uint32_t blend_src_rgb;
    uint64_t direct_sum;
    uint64_t bigstack_sum;
    uint64_t direct_ns;
    uint64_t bigstack_ns;
} results_t;

static uint64_t guest_workload(uint64_t arg) {
    results_t *res = (results_t *)(uintptr_t)arg;

    blend_st bs;
    leaf_blend_defaults(&bs);
    leaf_blend_set_func(&bs, 6, 7, 2, 1);
    res->blend_src_rgb = bs.src_rgb;

    ds_st ds;
    leaf_ds_defaults(&ds);
    (void)ds;

    view_t va = {0}, vb = {0};
    va.set_levels = vb.set_levels = 1;
    va.base_level = vb.base_level = 2;
    va.nlevels = vb.nlevels = 4;
    res->view_eq = leaf_texture_view_compare(&va, &vb);

    tex_builder_t tb;
    memset(&tb, 0, sizeof tb);
    tb.d.target = 1;
    tb.d.format = 0x25; /* RGBA8 */
    tb.d.flags = 0x20;  /* SPARSE */
    tb.d.width = 1024;
    tb.d.height = 1024;
    tb.d.depth = 1;
    tb.d.levels = 8;
    res->storage_size = leaf_texture_builder_get_storage_size(&tb);
    res->zcull_size = leaf_texture_get_zcull_size(&tb.d);

    sparse_tile_layout_t stl;
    leaf_texture_get_sparse_tile_layout(&tb.d, &stl);
    res->sparse_levels = stl.numTiledLevels;

    res->handle = (uint64_t)leaf_observe_sp_and_handle(NULL, 0x123, 0x45, &res->observed_sp);

    /* Benchmark 10,000,000 calls: direct on 4 KiB guest stack vs _dm_bigstack_enter */
    const int N = 10000000;
    uint64_t (*volatile direct_fn)(const void *, int, int) = leaf_device_get_texture_handle;
    void *volatile target_ptr = (void *)leaf_device_get_texture_handle;

    /* Warm up bigstack TLS mapping once */
    (void)call_via_bigstack(target_ptr, 0, 1, 1);

    uint64_t t0 = now_ns();
    uint64_t s_dir = 0;
    for (int i = 0; i < N; i++) {
        s_dir += direct_fn(NULL, i & 0xfffff, (i >> 3) & 0xfff);
    }
    uint64_t t1 = now_ns();

    uint64_t s_big = 0;
    for (int i = 0; i < N; i++) {
        s_big += call_via_bigstack(target_ptr, 0, (uint64_t)(i & 0xfffff), (uint64_t)((i >> 3) & 0xfff));
    }
    uint64_t t2 = now_ns();

    res->direct_sum = s_dir;
    res->bigstack_sum = s_big;
    res->direct_ns = t1 - t0;
    res->bigstack_ns = t2 - t1;
    return 0;
}

int main(void) {
    size_t pg = (size_t)sysconf(_SC_PAGESIZE);
    uint8_t *m = mmap(NULL, 2 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (m == MAP_FAILED) { perror("mmap"); return 2; }
    if (mprotect(m, pg, PROT_NONE) != 0) { perror("mprotect"); return 3; }

    /* 4 KiB guest stack directly above the PROT_NONE guard page */
    g_guest_lo = (uintptr_t)(m + pg);
    g_guest_hi = g_guest_lo + 4096u;

    results_t res;
    memset(&res, 0, sizeof res);
    run_on_guest_stack(g_guest_hi, guest_workload, (uint64_t)(uintptr_t)&res);

    assert(res.observed_sp >= g_guest_lo && res.observed_sp <= g_guest_hi);
    assert(res.handle == (0x123ull | (0x45ull << 20)));
    assert(res.blend_src_rgb == 6);
    assert(res.view_eq == 1);
    assert(res.storage_size > 0);
    assert(res.zcull_size >= 0x100);
    assert(res.sparse_levels > 0);
    assert(res.direct_sum == res.bigstack_sum);

    double dir_per = (double)res.direct_ns / 10000000.0;
    double big_per = (double)res.bigstack_ns / 10000000.0;
    double speedup = dir_per > 0.0 ? big_per / dir_per : 0.0;
    printf("GUARD_PAGE_OK sp=0x%llx guest=[0x%llx,0x%llx) storage=%zu zcull=%zu sparse_levels=%d\n",
           (unsigned long long)res.observed_sp, (unsigned long long)g_guest_lo,
           (unsigned long long)g_guest_hi, res.storage_size, res.zcull_size, res.sparse_levels);
    printf("BENCH_10M direct=%.3f ns/call bigstack=%.3f ns/call speedup=%.2fx\n",
           dir_per, big_per, speedup);

    munmap(m, 2 * pg);
    return 0;
}
'''

        with tempfile.TemporaryDirectory(prefix="w40_nvn_direct_") as td:
            tdir = Path(td)
            leaf_path = tdir / "leaf.c"
            harness_path = tdir / "harness.c"
            leaf_obj = tdir / "leaf.o"
            tex_obj = tdir / "nvn_tex.o"
            bin_path = tdir / "harness"

            leaf_path.write_text(leaf_c, encoding="utf-8")
            harness_path.write_text(harness_c, encoding="utf-8")

            # 1. Compile leaf.c and real nvn_tex.c with -O2 -fstack-usage
            subprocess.run(
                [
                    "clang", "-O2", "-fstack-usage", "-Wall", "-Wextra",
                    f"-I{NVN_DIR}", "-c", str(leaf_path), "-o", str(leaf_obj),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            subprocess.run(
                [
                    "clang", "-O2", "-fstack-usage", "-Wall", "-Wextra",
                    f"-I{NVN_DIR}", "-c", str(NVN_TEX_C), "-o", str(tex_obj),
                ],
                check=True,
                capture_output=True,
                text=True,
            )

            # Parse .su stack usage files
            leaf_su = leaf_obj.with_suffix(".su").read_text(encoding="utf-8")
            tex_su = tex_obj.with_suffix(".su").read_text(encoding="utf-8")

            leaf_frames = {}
            for line in leaf_su.splitlines():
                parts = line.split("\t")
                if len(parts) >= 2:
                    fn = parts[0].split(":")[-1].strip()
                    sz = int(parts[1].strip())
                    leaf_frames[fn] = sz
            self.assertGreaterEqual(len(leaf_frames), 8, f"Unexpected leaf.su output:\n{leaf_su}")
            for fn, sz in leaf_frames.items():
                self.assertLessEqual(
                    sz, 128, f"Direct-leaf function {fn} stack frame {sz} B exceeds 128 B"
                )

            for line in tex_su.splitlines():
                parts = line.split("\t")
                if len(parts) >= 2:
                    fn = parts[0].split(":")[-1].strip()
                    sz = int(parts[1].strip())
                    self.assertLessEqual(
                        sz, 256, f"nvn_tex.c helper {fn} stack frame {sz} B exceeds 256 B"
                    )

            # 2. Link and run 4 KiB guard-page guest-stack execution + 10M-call benchmark
            subprocess.run(
                [
                    "clang", "-O2", "-Wall", "-Wextra",
                    f"-I{NVN_DIR}", str(harness_path), str(leaf_obj), str(tex_obj),
                    "-o", str(bin_path),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            run = subprocess.run([str(bin_path)], check=True, capture_output=True, text=True)
            self.assertIn("GUARD_PAGE_OK", run.stdout)
            self.assertIn("BENCH_10M", run.stdout)
            print(run.stdout.strip())


if __name__ == "__main__":
    unittest.main()
