// Wave 37 Track 3: Metal 4 Pipeline Archive Coalesced Read-Ahead & Post-Open
// __TEXT,__metallib Cold-Page Deactivation (arch_reads / arch_open_read_on) and
// Fence-Safe 16-Slot Live Present MTLTextureViewPool (g_present_tvp / present_direct_srgb_rid).
// Build & run (macOS 26+/27+):
//   clang -O2 -g -Wall -Wextra -fobjc-arc -o t_w37_archive_and_viewpool t_w37_archive_and_viewpool.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef MH_GPU_EXECUTE
#define MH_GPU_EXECUTE 0x10
#endif

static int g_checks = 0, g_fails = 0;
#define CHECK(cond, ...) do { \
    g_checks++; \
    if (!(cond)) { \
        g_fails++; \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
    } \
} while (0)

static double mach_ns_scale(void) {
    mach_timebase_info_data_t tb = {0, 0};
    mach_timebase_info(&tb);
    return tb.denom ? (double)tb.numer / (double)tb.denom : 1.0;
}

// =============================================================================
// Mirror of W37-3 arch_reads + arch_macho_ok + arch_container_ok + arch_open_read_on
// =============================================================================
typedef struct {
    uint64_t off[64], len[64]; int n;
    uint64_t coff[64], clen[64]; int cn;
    uint64_t moff[64], mlen[64]; int mn;
} arch_reads;

static void arch_reads_push(uint64_t *offs, uint64_t *lens, int *cnt, uint64_t off, uint64_t len) {
    if (!len) return;
    if (*cnt > 0) {
        uint64_t po = offs[*cnt - 1], pe = po + lens[*cnt - 1];
        const uint64_t pg_mask = 16383ull;
        if (off >= po && (off & ~pg_mask) <= ((pe + pg_mask) & ~pg_mask)) {
            uint64_t ne = off + len;
            if (ne > pe) lens[*cnt - 1] = ne - po;
            return;
        }
    }
    if (*cnt < 64) { offs[*cnt] = off; lens[*cnt] = len; (*cnt)++; }
}

static void arch_reads_add(arch_reads *rd, uint64_t off, uint64_t len) {
    if (rd) arch_reads_push(rd->off, rd->len, &rd->n, off, len);
}
static void arch_reads_code(arch_reads *rd, uint64_t off, uint64_t len) {
    if (rd) arch_reads_push(rd->coff, rd->clen, &rd->cn, off, len);
}
static void arch_reads_mlib(arch_reads *rd, uint64_t off, uint64_t len) {
    if (rd) arch_reads_push(rd->moff, rd->mlen, &rd->mn, off, len);
}

static int arch_macho_ok(int fd, uint64_t off, uint64_t size, arch_reads *rd) {
    struct mach_header_64 h;
    if (size < sizeof h || pread(fd, &h, sizeof h, (off_t)off) != (ssize_t)sizeof h || h.magic != MH_MAGIC_64 || h.filetype != MH_GPU_EXECUTE ||
        !h.ncmds || h.sizeofcmds > size - sizeof h || h.ncmds > h.sizeofcmds / sizeof(struct load_command)) return 0;
    uint64_t pos = sizeof h, end = pos + h.sizeofcmds;
    int pipeline = 0;
    for (uint32_t i = 0; i < h.ncmds; i++) {
        struct load_command lc;
        if (end - pos < sizeof lc || pread(fd, &lc, sizeof lc, (off_t)(off + pos)) != (ssize_t)sizeof lc || lc.cmdsize < sizeof lc || lc.cmdsize > end - pos) return 0;
        if (lc.cmd == LC_SEGMENT_64) {
            struct segment_command_64 s;
            if (lc.cmdsize < sizeof s || pread(fd, &s, sizeof s, (off_t)(off + pos)) != (ssize_t)sizeof s || s.fileoff > size || s.filesize > size - s.fileoff ||
                s.nsects > (lc.cmdsize - sizeof s) / sizeof(struct section_64)) return 0;
            if (strncmp(s.segname, "__TEXT", sizeof s.segname)) arch_reads_add(rd, off + s.fileoff, s.filesize);
            else for (uint32_t j = 0; rd && j < s.nsects; j++) {
                struct section_64 sc;
                if (pread(fd, &sc, sizeof sc, (off_t)(off + pos + sizeof s + j * sizeof sc)) != (ssize_t)sizeof sc) return 0;
                if (sc.offset > size || sc.size > size - sc.offset) continue;
                if (!strncmp(sc.sectname, "__metallib", sizeof sc.sectname)) { arch_reads_add(rd, off + sc.offset, sc.size); arch_reads_mlib(rd, off + sc.offset, sc.size); }
                else arch_reads_code(rd, off + sc.offset, sc.size);
            }
        } else if (lc.cmd == LC_NOTE) {
            struct note_command n;
            if (lc.cmdsize < sizeof n || pread(fd, &n, sizeof n, (off_t)(off + pos)) != (ssize_t)sizeof n || n.offset > size || n.size > size - n.offset) return 0;
            if (n.size && !memcmp(n.data_owner, "AIR_PIPELINE", sizeof "AIR_PIPELINE")) pipeline = 1;
        }
        pos += lc.cmdsize;
    }
    return pos == end && pipeline;
}

static int arch_container_ok(int fd, uint64_t size, arch_reads *rd) {
    struct fat_header h;
    if (size < sizeof h || pread(fd, &h, sizeof h, 0) != (ssize_t)sizeof h) return 0;
    if (h.magic == MH_MAGIC_64) return arch_macho_ok(fd, 0, size, rd);
    int metal = h.magic == OSSwapBigToHostInt32(0xcbfebabe), wide = h.magic == OSSwapBigToHostInt32(FAT_MAGIC_64);
    if (!metal && !wide && h.magic != OSSwapBigToHostInt32(FAT_MAGIC)) return 0;
    uint32_t n = OSSwapBigToHostInt32(h.nfat_arch);
    uint64_t ent = wide ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
    if (!n || n > (size - sizeof h) / ent) return 0;
    uint64_t table = sizeof h + n * ent;
    int gpu = 0;
    for (uint32_t i = 0; i < n; i++) {
        uint64_t off, len;
        if (wide) {
            struct fat_arch_64 a;
            if (pread(fd, &a, sizeof a, (off_t)(sizeof h + i * ent)) != (ssize_t)sizeof a) return 0;
            off = OSSwapBigToHostInt64(a.offset); len = OSSwapBigToHostInt64(a.size);
        } else {
            struct fat_arch a;
            if (pread(fd, &a, sizeof a, (off_t)(sizeof h + i * ent)) != (ssize_t)sizeof a) return 0;
            off = OSSwapBigToHostInt32(a.offset); len = OSSwapBigToHostInt32(a.size);
        }
        if (off < table || off > size || len > size - off) return 0;
        uint32_t magic;
        if (len < sizeof magic || pread(fd, &magic, sizeof magic, (off_t)off) != (ssize_t)sizeof magic) return 0;
        if (metal && magic == 0x424c544d) {
            uint64_t lib[11];
            if (len < sizeof lib || pread(fd, lib, sizeof lib, (off_t)off) != (ssize_t)sizeof lib || lib[2] != len) return 0;
            for (int j = 3; j < 11; j += 2) if (lib[j] > len || lib[j + 1] > len - lib[j]) return 0;
            arch_reads_add(rd, off, len);
            arch_reads_mlib(rd, off, len);
        } else {
            if (!arch_macho_ok(fd, off, len, rd)) return 0;
            gpu = 1;
        }
    }
    return gpu;
}

static int arch_file_state_rd(NSString *path, arch_reads *rd) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    int r = fstat(fd, &st) ? -1 : !S_ISREG(st.st_mode) || st.st_size <= 0 ? 0 : arch_container_ok(fd, (uint64_t)st.st_size, rd) ? 1 : 0;
    close(fd);
    return r;
}

static _Atomic uint64_t g_arch_mlib_cooled_bytes;

static id<MTL4Archive> arch_open_read_on(id<MTLDevice> dev, NSString *path, const arch_reads *r, NSError **err) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd >= 0) {
        (void)fcntl(fd, F_RDAHEAD, 1);
        if (r && r->n > 0) {
            enum { CH = 8 << 20 };
            size_t first[65] = {0}, *fp = first;
            for (int i = 0; i < r->n; i++) first[i + 1] = first[i] + (size_t)((r->len[i] + CH - 1) / CH);
            dispatch_apply(first[r->n], dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t k) {
                int i = 0; while (k >= fp[i + 1]) i++;
                uint64_t at = r->off[i] + (uint64_t)(k - fp[i]) * CH, len = MIN((uint64_t)CH, r->len[i] - (uint64_t)(k - fp[i]) * CH);
                uint64_t pg = (uint64_t)getpagesize(), a0 = at / pg * pg; size_t ml = (size_t)(len + (at - a0));
                void *w = mmap(NULL, ml, PROT_READ, MAP_SHARED, fd, (off_t)a0);
                if (w != MAP_FAILED) { (void)madvise(w, ml, MADV_WILLNEED); munmap(w, ml); }
            });
        }
    }
    id<MTL4Archive> a = [dev newArchiveWithURL:[NSURL fileURLWithPath:path] error:err];
    if (a && fd >= 0 && r && r->mn > 0) {
        enum { CH = 8 << 20 };
        uint64_t pg = (uint64_t)getpagesize(), cooled = 0;
        for (int i = 0; i < r->mn; i++) {
            for (uint64_t done = 0; done < r->mlen[i]; done += CH) {
                uint64_t at = r->moff[i] + done, len = MIN((uint64_t)CH, r->mlen[i] - done);
                uint64_t a0 = at / pg * pg; size_t ml = (size_t)(len + (at - a0));
                void *w = mmap(NULL, ml, PROT_READ, MAP_SHARED, fd, (off_t)a0);
                if (w != MAP_FAILED) { (void)madvise(w, ml, MADV_DONTNEED); munmap(w, ml); cooled += ml; }
            }
        }
        if (cooled) atomic_fetch_add_explicit(&g_arch_mlib_cooled_bytes, cooled, memory_order_relaxed);
    }
    if (fd >= 0) close(fd);
    return a;
}

// =============================================================================
// Mirror of W37-3 16-slot live present MTLTextureViewPool (g_present_tvp)
// =============================================================================
static id<MTLDevice> g_dev;
static id<MTLTextureViewPool> g_present_tvp;
static MTLTextureViewDescriptor *g_present_tvp_desc;
static os_unfair_lock g_present_tvp_lk = OS_UNFAIR_LOCK_INIT;
typedef struct {
    const void *uvb;
    const void *src;
    uint64_t src_rid;
    MTLPixelFormat pf;
    uint64_t view_rid;
} present_tvp_slot;
static present_tvp_slot g_present_tvp_slot[16];
static int g_present_tvp_n;
static _Atomic uint64_t g_present_tvp_hits, g_present_tvp_sets;

static void present_tvp_reset(void) {
    os_unfair_lock_lock(&g_present_tvp_lk);
    g_present_tvp = nil;
    g_present_tvp_desc = nil;
    memset(g_present_tvp_slot, 0, sizeof g_present_tvp_slot);
    g_present_tvp_n = 0;
    atomic_store_explicit(&g_present_tvp_hits, 0, memory_order_relaxed);
    atomic_store_explicit(&g_present_tvp_sets, 0, memory_order_relaxed);
    os_unfair_lock_unlock(&g_present_tvp_lk);
}

static int present_direct_srgb_rid(id<MTLTexture> src, id<MTLBuffer> uvb, MTLPixelFormat *out_pf, MTLResourceID *out_rid) {
    MTLPixelFormat pf = src.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ? MTLPixelFormatRGBA8Unorm
                      : src.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ? MTLPixelFormatBGRA8Unorm
                      : MTLPixelFormatInvalid;
    if (pf == MTLPixelFormatInvalid) { *out_pf = src.pixelFormat; *out_rid = src.gpuResourceID; return 1; }
    if (!uvb) return 0;
    const void *ukey = (__bridge const void *)uvb, *skey = (__bridge const void *)src;
    uint64_t srid = src.gpuResourceID._impl;
    os_unfair_lock_lock(&g_present_tvp_lk);
    if (!g_present_tvp && g_dev) {
        MTLResourceViewPoolDescriptor *vpd = [MTLResourceViewPoolDescriptor new];
        vpd.resourceViewCount = 16;
        vpd.label = @"present srgb tvp";
        NSError *e = nil;
        g_present_tvp = [g_dev newTextureViewPoolWithDescriptor:vpd error:&e];
    }
    if (!g_present_tvp) { os_unfair_lock_unlock(&g_present_tvp_lk); return 0; }
    if (!g_present_tvp_desc) g_present_tvp_desc = [MTLTextureViewDescriptor new];
    int idx = -1;
    for (int i = 0; i < g_present_tvp_n; i++) if (g_present_tvp_slot[i].uvb == ukey) { idx = i; break; }
    if (idx < 0) {
        if (g_present_tvp_n >= 16) { os_unfair_lock_unlock(&g_present_tvp_lk); return 0; }
        idx = g_present_tvp_n++;
        g_present_tvp_slot[idx] = (present_tvp_slot){ .uvb = ukey };
    }
    present_tvp_slot *sl = &g_present_tvp_slot[idx];
    if (sl->src == skey && sl->src_rid == srid && sl->pf == pf && sl->view_rid != 0) {
        *out_pf = pf;
        *out_rid = (MTLResourceID){sl->view_rid};
        atomic_fetch_add_explicit(&g_present_tvp_hits, 1, memory_order_relaxed);
        os_unfair_lock_unlock(&g_present_tvp_lk);
        return 1;
    }
    g_present_tvp_desc.pixelFormat = pf;
    g_present_tvp_desc.textureType = src.textureType;
    g_present_tvp_desc.levelRange = NSMakeRange(0, src.mipmapLevelCount);
    g_present_tvp_desc.sliceRange = NSMakeRange(0, src.arrayLength);
    g_present_tvp_desc.swizzle = MTLTextureSwizzleChannelsDefault;
    MTLResourceID rid = [g_present_tvp setTextureView:src descriptor:g_present_tvp_desc atIndex:(NSUInteger)idx];
    sl->src = skey; sl->src_rid = srid; sl->pf = pf; sl->view_rid = rid._impl;
    atomic_fetch_add_explicit(&g_present_tvp_sets, 1, memory_order_relaxed);
    *out_pf = pf; *out_rid = rid;
    os_unfair_lock_unlock(&g_present_tvp_lk);
    return 1;
}

// =============================================================================
// Metal 4 helpers & shaders
// =============================================================================
static int commit_and_wait(id<MTL4CommandQueue> q4, id<MTL4CommandBuffer> cb) {
    [cb endCommandBuffer];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int ok = 1;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        if (f.error) {
            fprintf(stderr, "FAIL: GPU commit error: %s\n", f.error.description.UTF8String);
            ok = 0;
        }
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q4 commit:cbs count:1 options:opt];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return ok;
}

static NSString *const kTestMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void w37_compute_kern(const device uint *in_buf [[buffer(0)]],\n"
     "                             device uint *out_buf [[buffer(1)]],\n"
     "                             uint gid [[thread_position_in_grid]]) {\n"
     "    if (gid >= 64u) return;\n"
     "    uint v = in_buf[gid];\n"
     "    out_buf[gid] = (v * 2654435761u) ^ (gid * 0x9e3779b9u) ^ (v >> 7);\n"
     "}\n"
     "struct PV { float4 p [[position]]; float2 uv; };\n"
     "vertex PV present_vs(uint id [[vertex_id]]) {\n"
     "    float2 uv = float2((id << 1) & 2, id & 2);\n"
     "    PV o;\n"
     "    o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);\n"
     "    o.uv = uv;\n"
     "    return o;\n"
     "}\n"
     "fragment float4 present_fs(PV in [[stage_in]],\n"
     "                           texture2d<float> t [[texture(0)]],\n"
     "                           sampler s [[sampler(0)]],\n"
     "                           constant float4 &rect [[buffer(0)]]) {\n"
     "    float2 uv = in.uv * rect.zw + rect.xy;\n"
     "    return t.sample(s, uv);\n"
     "}\n";

static void fill_solid_4b(id<MTLTexture> tex, uint8_t b0, uint8_t b1, uint8_t b2, uint8_t b3) {
    NSUInteger w = tex.width, h = tex.height;
    size_t n = (size_t)w * (size_t)h * 4;
    uint8_t *px = (uint8_t *)malloc(n);
    if (!px) abort();
    for (NSUInteger i = 0; i < w * h; i++) {
        px[4 * i + 0] = b0; px[4 * i + 1] = b1; px[4 * i + 2] = b2; px[4 * i + 3] = b3;
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 4];
    free(px);
}

// =============================================================================
// Test 1a: arch_reads_push 16 KB page-aligned coalescing unit tests
// =============================================================================
static void test_arch_reads_coalescing(void) {
    arch_reads rd = {0};

    // Zero-length ignored
    arch_reads_add(&rd, 0x4000, 0);
    CHECK(rd.n == 0, "Test 1a: zero-length range ignored");

    // Contiguous ranges collapse
    arch_reads_add(&rd, 0x4000, 0x4000);
    arch_reads_add(&rd, 0x8000, 0x4000);
    CHECK(rd.n == 1 && rd.off[0] == 0x4000 && rd.len[0] == 0x8000,
          "Test 1a: contiguous ranges coalesced (n=%d off=%#llx len=%#llx)",
          rd.n, (unsigned long long)rd.off[0], (unsigned long long)rd.len[0]);

    // Contained and overlapping ranges collapse
    arch_reads_add(&rd, 0x5000, 0x1000);
    arch_reads_add(&rd, 0x9000, 0x5000);
    CHECK(rd.n == 1 && rd.off[0] == 0x4000 && rd.len[0] == 0xA000,
          "Test 1a: contained/overlapping ranges coalesced (n=%d off=%#llx len=%#llx)",
          rd.n, (unsigned long long)rd.off[0], (unsigned long long)rd.len[0]);

    // Same 16 KB page and adjacent 16 KB page collapse; disjoint stays separate
    memset(&rd, 0, sizeof rd);
    arch_reads_mlib(&rd, 0x100, 0x200);    // [0x100, 0x300), page ceil = 0x4000
    arch_reads_mlib(&rd, 0x3000, 0x500);   // same 16 KB page -> [0x100, 0x3500)
    arch_reads_mlib(&rd, 0x4000, 0x1000);  // adjacent 16 KB page -> [0x100, 0x5000)
    CHECK(rd.mn == 1 && rd.moff[0] == 0x100 && rd.mlen[0] == 0x4F00,
          "Test 1a: same+adjacent 16 KB page ranges coalesced (mn=%d moff=%#llx mlen=%#llx)",
          rd.mn, (unsigned long long)rd.moff[0], (unsigned long long)rd.mlen[0]);

    // Disjoint across page gap stays separate (prev end 0x5000 -> ceil 0x8000; 0xC000 > 0x8000)
    arch_reads_mlib(&rd, 0xC000, 0x2000);
    CHECK(rd.mn == 2 && rd.moff[1] == 0xC000 && rd.mlen[1] == 0x2000,
          "Test 1a: disjoint 16 KB ranges stay separate (mn=%d moff1=%#llx mlen1=%#llx)",
          rd.mn, (unsigned long long)rd.moff[1], (unsigned long long)rd.mlen[1]);

    // Out-of-order earlier offset stays separate (never corrupts prior entry)
    arch_reads_mlib(&rd, 0x1000, 0x1000);
    CHECK(rd.mn == 3 && rd.moff[1] == 0xC000 && rd.moff[2] == 0x1000 && rd.mlen[2] == 0x1000,
          "Test 1a: out-of-order earlier offset stays separate (mn=%d)", rd.mn);

    // 64-entry capacity cap (never overflows)
    memset(&rd, 0, sizeof rd);
    for (int i = 0; i < 80; i++) arch_reads_code(&rd, (uint64_t)i * 0x10000ull, 0x1000ull);
    CHECK(rd.cn == 64 && rd.coff[63] == 63ull * 0x10000ull,
          "Test 1a: capacity cap clamps cleanly at 64 entries (cn=%d)", rd.cn);
}

// =============================================================================
// Test 1b: Synthetic MH_GPU_EXECUTE & 0xcbfebabe fat container parsing
// =============================================================================
static int build_synthetic_gpu_macho(uint8_t *buf, size_t cap, uint64_t *out_size) {
    // Layout inside slice (total 0x68000 bytes):
    //   0x0000..0x0FFF: mach_header_64 + 3 load commands
    //   0x4000..0x7FFF: __AIR_DATA segment (0x4000)
    //   0x20000..0x24FFF: __TEXT,__metallib #0 (0x5000)
    //   0x26000..0x28FFF: __TEXT,__metallib #1 (0x3000, adjacent 16 KB page -> coalesces with #0)
    //   0x40000..0x47FFF: __TEXT,__text GPU code (0x8000)
    //   0x60000..0x63FFF: __TEXT,__metallib #2 (0x4000, disjoint)
    //   0x64000..0x6400F: LC_NOTE AIR_PIPELINE payload (16 bytes)
    const uint64_t total = 0x68000;
    if (cap < total) return 0;
    memset(buf, 0, (size_t)total);

    struct segment_command_64 seg_air = {0};
    seg_air.cmd = LC_SEGMENT_64;
    seg_air.cmdsize = sizeof seg_air;
    memcpy(seg_air.segname, "__AIR_DATA", 10);
    seg_air.fileoff = 0x4000;
    seg_air.filesize = 0x4000;

    struct segment_command_64 seg_text = {0};
    seg_text.cmd = LC_SEGMENT_64;
    seg_text.cmdsize = (uint32_t)(sizeof seg_text + 4 * sizeof(struct section_64));
    memcpy(seg_text.segname, "__TEXT", 6);
    seg_text.fileoff = 0x20000;
    seg_text.filesize = 0x44000;
    seg_text.nsects = 4;

    struct section_64 sects[4];
    memset(sects, 0, sizeof sects);
    memcpy(sects[0].sectname, "__metallib", 10);
    memcpy(sects[0].segname, "__TEXT", 6);
    sects[0].offset = 0x20000; sects[0].size = 0x5000;

    memcpy(sects[1].sectname, "__metallib", 10);
    memcpy(sects[1].segname, "__TEXT", 6);
    sects[1].offset = 0x26000; sects[1].size = 0x3000;

    memcpy(sects[2].sectname, "__text", 6);
    memcpy(sects[2].segname, "__TEXT", 6);
    sects[2].offset = 0x40000; sects[2].size = 0x8000;

    memcpy(sects[3].sectname, "__metallib", 10);
    memcpy(sects[3].segname, "__TEXT", 6);
    sects[3].offset = 0x60000; sects[3].size = 0x4000;

    struct note_command note = {0};
    note.cmd = LC_NOTE;
    note.cmdsize = sizeof note;
    memcpy(note.data_owner, "AIR_PIPELINE", sizeof "AIR_PIPELINE");
    note.offset = 0x64000;
    note.size = 16;

    struct mach_header_64 mh = {0};
    mh.magic = MH_MAGIC_64;
    mh.filetype = MH_GPU_EXECUTE;
    mh.ncmds = 3;
    mh.sizeofcmds = seg_air.cmdsize + seg_text.cmdsize + note.cmdsize;

    uint64_t pos = 0;
    memcpy(buf + pos, &mh, sizeof mh); pos += sizeof mh;
    memcpy(buf + pos, &seg_air, sizeof seg_air); pos += sizeof seg_air;
    memcpy(buf + pos, &seg_text, sizeof seg_text); pos += sizeof seg_text;
    memcpy(buf + pos, sects, sizeof sects); pos += sizeof sects;
    memcpy(buf + pos, &note, sizeof note); pos += sizeof note;
    (void)pos;

    *out_size = total;
    return 1;
}

static void test_synthetic_containers(NSString *tmpDir) {
    uint64_t macho_sz = 0;
    uint8_t *macho = (uint8_t *)malloc(0x68000);
    if (!macho) abort();
    CHECK(build_synthetic_gpu_macho(macho, 0x68000, &macho_sz) == 1, "Test 1b: built synthetic MH_GPU_EXECUTE");

    // 1. Standalone MH_GPU_EXECUTE file
    NSString *p1 = [tmpDir stringByAppendingPathComponent:@"synth_gpu.mtl4a"];
    int fd = open(p1.fileSystemRepresentation, O_CREAT | O_TRUNC | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, macho, (size_t)macho_sz) == (ssize_t)macho_sz, "Test 1b: wrote standalone MH_GPU_EXECUTE");
    if (fd >= 0) close(fd);

    arch_reads rd = {0};
    int st = arch_file_state_rd(p1, &rd);
    CHECK(st == 1, "Test 1b: arch_file_state_rd accepted standalone MH_GPU_EXECUTE (st=%d)", st);
    CHECK(rd.n == 3 && rd.off[0] == 0x4000 && rd.len[0] == 0x4000 &&
          rd.off[1] == 0x20000 && rd.len[1] == 0x9000 &&
          rd.off[2] == 0x60000 && rd.len[2] == 0x4000,
          "Test 1b: standalone rd.off separated & coalesced __AIR_DATA + __metallib (n=%d)", rd.n);
    CHECK(rd.mn == 2 && rd.moff[0] == 0x20000 && rd.mlen[0] == 0x9000 &&
          rd.moff[1] == 0x60000 && rd.mlen[1] == 0x4000,
          "Test 1b: standalone rd.moff tracked only __TEXT,__metallib (mn=%d)", rd.mn);
    CHECK(rd.cn == 1 && rd.coff[0] == 0x40000 && rd.clen[0] == 0x8000,
          "Test 1b: standalone rd.coff tracked only GPU code section (cn=%d)", rd.cn);

    // 2. 0xcbfebabe fat wrapper with top-level MTLB slice + MH_GPU_EXECUTE slice
    const uint64_t fat_sz = 0x10000 + macho_sz;
    uint8_t *fat = (uint8_t *)calloc(1, (size_t)fat_sz);
    if (!fat) abort();
    struct fat_header fh = {0};
    fh.magic = OSSwapHostToBigInt32(0xcbfebabe);
    fh.nfat_arch = OSSwapHostToBigInt32(2);
    struct fat_arch fa[2];
    memset(fa, 0, sizeof fa);
    fa[0].offset = OSSwapHostToBigInt32(0x1000);
    fa[0].size   = OSSwapHostToBigInt32(0x2000);
    fa[1].offset = OSSwapHostToBigInt32(0x10000);
    fa[1].size   = OSSwapHostToBigInt32((uint32_t)macho_sz);
    memcpy(fat, &fh, sizeof fh);
    memcpy(fat + sizeof fh, fa, sizeof fa);
    // Valid MTLB header at 0x1000 (len = 0x2000)
    uint64_t mtlb[11] = {0};
    uint32_t magic_mtlb = 0x424c544d; // 'MTLB'
    memcpy(&mtlb[0], &magic_mtlb, sizeof magic_mtlb);
    mtlb[2] = 0x2000; // full slice length
    mtlb[3] = 0x100; mtlb[4] = 0x200;
    mtlb[5] = 0x300; mtlb[6] = 0x200;
    mtlb[7] = 0x500; mtlb[8] = 0x200;
    mtlb[9] = 0x700; mtlb[10] = 0x200;
    memcpy(fat + 0x1000, mtlb, sizeof mtlb);
    memcpy(fat + 0x10000, macho, (size_t)macho_sz);

    NSString *p2 = [tmpDir stringByAppendingPathComponent:@"synth_fat.mtl4a"];
    fd = open(p2.fileSystemRepresentation, O_CREAT | O_TRUNC | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, fat, (size_t)fat_sz) == (ssize_t)fat_sz, "Test 1b: wrote 0xcbfebabe fat archive");
    if (fd >= 0) close(fd);

    memset(&rd, 0, sizeof rd);
    st = arch_file_state_rd(p2, &rd);
    CHECK(st == 1, "Test 1b: arch_file_state_rd accepted 0xcbfebabe fat archive (st=%d)", st);
    CHECK(rd.n == 4 && rd.off[0] == 0x1000 && rd.len[0] == 0x2000 && rd.off[1] == 0x14000 && rd.off[2] == 0x30000 && rd.off[3] == 0x70000,
          "Test 1b: fat archive rd.off includes top-level MTLB + GPU __AIR_DATA + __metallib (n=%d)", rd.n);
    CHECK(rd.mn == 3 && rd.moff[0] == 0x1000 && rd.mlen[0] == 0x2000 &&
          rd.moff[1] == 0x30000 && rd.mlen[1] == 0x9000 &&
          rd.moff[2] == 0x70000 && rd.mlen[2] == 0x4000,
          "Test 1b: fat archive rd.moff includes top-level MTLB + GPU __metallib (mn=%d)", rd.mn);
    CHECK(rd.cn == 1 && rd.coff[0] == 0x50000 && rd.clen[0] == 0x8000,
          "Test 1b: fat archive rd.coff holds GPU code at slice offset 0x50000 (cn=%d)", rd.cn);

    // 3. Corrupt MTLB slice length rejected cleanly
    mtlb[2] = 0x9999;
    memcpy(fat + 0x1000, mtlb, sizeof mtlb);
    NSString *p3 = [tmpDir stringByAppendingPathComponent:@"synth_bad.mtl4a"];
    fd = open(p3.fileSystemRepresentation, O_CREAT | O_TRUNC | O_RDWR, 0600);
    if (fd >= 0) { (void)write(fd, fat, (size_t)fat_sz); close(fd); }
    CHECK(arch_file_state_rd(p3, NULL) == 0, "Test 1b: malformed MTLB slice length rejected");

    free(fat);
    free(macho);
}

// =============================================================================
// Test 1c: Real Metal 4 .mtl4a Archive Open + MADV_DONTNEED Cooling + Live GPU Parity
// =============================================================================
static void test_live_archive_cooling(id<MTLDevice> dev, id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                                      id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb,
                                      id<MTLLibrary> lib, NSString *tmpDir) {
    NSError *err = nil;
    MTL4PipelineDataSetSerializerDescriptor *sd = [MTL4PipelineDataSetSerializerDescriptor new];
    sd.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    id<MTL4PipelineDataSetSerializer> ser = [dev newPipelineDataSetSerializerWithDescriptor:sd];
    CHECK(ser != nil, "Test 1c: MTL4PipelineDataSetSerializer created");
    if (!ser) return;

    MTL4CompilerDescriptor *cd = [MTL4CompilerDescriptor new];
    cd.pipelineDataSetSerializer = ser;
    id<MTL4Compiler> serComp = [dev newCompilerWithDescriptor:cd error:&err];
    CHECK(serComp != nil, "Test 1c: serializer MTL4Compiler created: %s", err ? err.localizedDescription.UTF8String : "nil");
    if (!serComp) return;

    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = @"w37_compute_kern";
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    id<MTLComputePipelineState> psRef = [serComp newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    CHECK(psRef != nil, "Test 1c: reference compute PSO compiled & captured: %s", err ? err.localizedDescription.UTF8String : "nil");
    if (!psRef) return;

    NSString *archPath = [tmpDir stringByAppendingPathComponent:@"w37_live.mtl4a"];
    BOOL serOk = [ser serializeAsArchiveAndFlushToURL:[NSURL fileURLWithPath:archPath] error:nil];
    CHECK(serOk, "Test 1c: serializeAsArchiveAndFlushToURL wrote %s", archPath.UTF8String);
    if (!serOk) return;

    arch_reads rd = {0};
    int st = arch_file_state_rd(archPath, &rd);
    CHECK(st == 1, "Test 1c: arch_file_state_rd validated real .mtl4a container (st=%d)", st);
    CHECK(rd.n > 0 && rd.mn > 0,
          "Test 1c: real .mtl4a container extracted pre-open ranges (n=%d) and metallib ranges (mn=%d, cn=%d)",
          rd.n, rd.mn, rd.cn);

    uint64_t cooled_before = atomic_load_explicit(&g_arch_mlib_cooled_bytes, memory_order_relaxed);
    id<MTL4Archive> arch = arch_open_read_on(dev, archPath, &rd, &err);
    uint64_t cooled_after = atomic_load_explicit(&g_arch_mlib_cooled_bytes, memory_order_relaxed);
    uint64_t cooled_delta = cooled_after - cooled_before;
    CHECK(arch != nil, "Test 1c: arch_open_read_on opened real .mtl4a archive: %s", err ? err.localizedDescription.UTF8String : "nil");
    CHECK(cooled_delta > 0, "Test 1c: post-open MADV_DONTNEED cooled %llu metallib bytes (> 0)", (unsigned long long)cooled_delta);
    printf("Test 1c live .mtl4a: ranges n=%d mn=%d cn=%d, cooled=%llu bytes\n",
           rd.n, rd.mn, rd.cn, (unsigned long long)cooled_delta);
    if (!arch) return;

    // Lookup compute PSO from archive AFTER MADV_DONTNEED cold-page deactivation
    err = nil;
    id<MTLComputePipelineState> psArch = [arch newComputePipelineStateWithDescriptor:cpd error:&err];
    CHECK(psArch != nil, "Test 1c: [MTL4Archive newComputePipelineStateWithDescriptor:] succeeded after cooling: %s",
          err ? err.localizedDescription.UTF8String : "nil");
    if (!psArch) return;

    // Execute both reference PSO and cooled-archive PSO on real Metal 4 GPU and verify bit-exact parity
    enum { N = 64 };
    id<MTLBuffer> inBuf = [dev newBufferWithLength:N * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLBuffer> outRef = [dev newBufferWithLength:N * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLBuffer> outArch = [dev newBufferWithLength:N * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    uint32_t *ip = (uint32_t *)inBuf.contents;
    for (uint32_t i = 0; i < N; i++) ip[i] = 0x10203040u + i * 17u;
    memset(outRef.contents, 0, N * sizeof(uint32_t));
    memset(outArch.contents, 0, N * sizeof(uint32_t));

    [res addAllocation:inBuf];
    [res addAllocation:outRef];
    [res addAllocation:outArch];
    [res commit];

    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxBufferBindCount = 2;
    atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK(at != nil, "Test 1c: compute argument table created");
    if (!at) return;

    id<MTLComputePipelineState> psos[2] = {psRef, psArch};
    id<MTLBuffer> outs[2] = {outRef, outArch};
    for (int k = 0; k < 2; k++) {
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setAddress:inBuf.gpuAddress atIndex:0];
        [at setAddress:outs[k].gpuAddress atIndex:1];
        [ce setComputePipelineState:psos[k]];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb), "Test 1c: GPU compute execution k=%d succeeded", k);
    }

    const uint32_t *r0 = (const uint32_t *)outRef.contents;
    const uint32_t *r1 = (const uint32_t *)outArch.contents;
    int diff = 0;
    for (uint32_t i = 0; i < N; i++) {
        uint32_t v = ip[i];
        uint32_t expect = (v * 2654435761u) ^ (i * 0x9e3779b9u) ^ (v >> 7);
        if (r0[i] != expect || r1[i] != expect) diff++;
    }
    CHECK(diff == 0, "Test 1c: cooled-archive PSO matched reference & CPU golden across %d lanes (%d diff)", N, diff);
}

// =============================================================================
// Test 2: 16-Slot Fence-Safe Live Present MTLTextureViewPool (g_present_tvp)
// =============================================================================
static void encode_present_pass(id<MTL4CommandBuffer> cb, id<MTLRenderPipelineState> ps,
                                id<MTL4ArgumentTable> pat, id<MTLTexture> dst,
                                MTLResourceID trid, MTLResourceID srid, id<MTLBuffer> uvb,
                                NSUInteger w, NSUInteger h) {
    float *uv = (float *)uvb.contents;
    uv[0] = 0.0f; uv[1] = 0.0f; uv[2] = 1.0f; uv[3] = 1.0f;
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
    [en barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
    [en setArgumentTable:pat atStages:MTLRenderStageFragment];
    [pat setTexture:trid atIndex:0];
    [pat setSamplerState:srid atIndex:0];
    [pat setAddress:uvb.gpuAddress atIndex:0];
    [en setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0, 1}];
    [en setRenderPipelineState:ps];
    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [en barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [en endEncoding];
}

static void test_present_tvp(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                             id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                             id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb, int bench) {
    g_dev = dev;
    present_tvp_reset();

    NSError *err = nil;
    MTL4LibraryFunctionDescriptor *vfd = [MTL4LibraryFunctionDescriptor new];
    vfd.library = lib; vfd.name = @"present_vs";
    MTL4LibraryFunctionDescriptor *ffd = [MTL4LibraryFunctionDescriptor new];
    ffd.library = lib; ffd.name = @"present_fs";
    MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
    rpd.vertexFunctionDescriptor = vfd;
    rpd.fragmentFunctionDescriptor = ffd;
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> ps = [comp newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
    CHECK(ps != nil, "Test 2: present render pipeline created: %s", err ? err.localizedDescription.UTF8String : "nil");
    if (!ps) return;

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];

    MTL4ArgumentTableDescriptor *pad = [MTL4ArgumentTableDescriptor new];
    pad.maxTextureBindCount = 1;
    pad.maxSamplerStateBindCount = 1;
    pad.maxBufferBindCount = 1;
    pad.initializeBindings = YES;
    id<MTL4ArgumentTable> pat = [dev newArgumentTableWithDescriptor:pad error:&err];
    CHECK(samp && pat, "Test 2: sampler and present argument table created");
    if (!samp || !pat) return;

    enum { W = 16, H = 16 };
    MTLTextureDescriptor *srgbTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                                                      width:W height:H mipmapped:NO];
    srgbTd.storageMode = MTLStorageModeShared;
    srgbTd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;

    MTLTextureDescriptor *bgraSrgbTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                          width:W height:H mipmapped:NO];
    bgraSrgbTd.storageMode = MTLStorageModeShared;
    bgraSrgbTd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;

    MTLTextureDescriptor *linTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:W height:H mipmapped:NO];
    linTd.storageMode = MTLStorageModeShared;
    linTd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;

    MTLTextureDescriptor *dstTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:W height:H mipmapped:NO];
    dstTd.storageMode = MTLStorageModeShared;
    dstTd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

    // 2a: Non-sRGB passthrough
    id<MTLTexture> linTex = [dev newTextureWithDescriptor:linTd];
    id<MTLBuffer> uvbPassthrough = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    MTLPixelFormat outPf = MTLPixelFormatInvalid;
    MTLResourceID outRid = {0};
    int ok = present_direct_srgb_rid(linTex, uvbPassthrough, &outPf, &outRid);
    CHECK(ok == 1 && outPf == MTLPixelFormatRGBA8Unorm && outRid._impl == linTex.gpuResourceID._impl &&
          atomic_load(&g_present_tvp_sets) == 0 && g_present_tvp_n == 0,
          "Test 2a: non-sRGB texture passes through without touching g_present_tvp");
    CHECK(present_direct_srgb_rid([dev newTextureWithDescriptor:srgbTd], nil, &outPf, &outRid) == 0,
          "Test 2a: nil uvb returns 0 for safe present_raw_src fallback");

    // 2b: Live Metal 4 render pass proof: RGBA8Unorm_sRGB byte 128 via g_present_tvp == 128
    //     (exact match to present_raw_src view, NOT sRGB-decoded ~55)
    id<MTLTexture> srgb128 = [dev newTextureWithDescriptor:srgbTd];
    fill_solid_4b(srgb128, 128, 128, 128, 255);
    id<MTLTexture> rawView128 = [srgb128 newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm];
    id<MTLTexture> bgraSrgb = [dev newTextureWithDescriptor:bgraSrgbTd];
    // BGRA memory order: B=64, G=128, R=192, A=255 -> sampled RGBA = (192, 128, 64, 255)
    fill_solid_4b(bgraSrgb, 64, 128, 192, 255);
    id<MTLTexture> rawViewBgra = [bgraSrgb newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
    CHECK(srgb128 && rawView128 && bgraSrgb && rawViewBgra, "Test 2b: sRGB sources and legacy views created");
    if (!srgb128 || !rawView128 || !bgraSrgb || !rawViewBgra) return;

    id<MTLTexture> outRawSrgb = [dev newTextureWithDescriptor:dstTd];
    id<MTLTexture> outLegacy  = [dev newTextureWithDescriptor:dstTd];
    id<MTLTexture> outTvp     = [dev newTextureWithDescriptor:dstTd];
    id<MTLTexture> outBgraLeg = [dev newTextureWithDescriptor:dstTd];
    id<MTLTexture> outBgraTvp = [dev newTextureWithDescriptor:dstTd];
    id<MTLBuffer> uvb0 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> uvb1 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];

    [res addAllocation:srgb128]; [res addAllocation:rawView128];
    [res addAllocation:bgraSrgb]; [res addAllocation:rawViewBgra];
    [res addAllocation:outRawSrgb]; [res addAllocation:outLegacy]; [res addAllocation:outTvp];
    [res addAllocation:outBgraLeg]; [res addAllocation:outBgraTvp];
    [res addAllocation:uvb0]; [res addAllocation:uvb1];
    [res commit];

    MTLPixelFormat pfTvp = MTLPixelFormatInvalid, pfBgraTvp = MTLPixelFormatInvalid;
    MTLResourceID ridTvp = {0}, ridBgraTvp = {0};
    CHECK(present_direct_srgb_rid(srgb128, uvb0, &pfTvp, &ridTvp) == 1 && pfTvp == MTLPixelFormatRGBA8Unorm && ridTvp._impl != 0,
          "Test 2b: present_direct_srgb_rid mapped RGBA8Unorm_sRGB -> RGBA8Unorm");
    CHECK(present_direct_srgb_rid(bgraSrgb, uvb1, &pfBgraTvp, &ridBgraTvp) == 1 && pfBgraTvp == MTLPixelFormatBGRA8Unorm && ridBgraTvp._impl != 0,
          "Test 2b: present_direct_srgb_rid mapped BGRA8Unorm_sRGB -> BGRA8Unorm");

    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    encode_present_pass(cb, ps, pat, outRawSrgb, srgb128.gpuResourceID, samp.gpuResourceID, uvb0, W, H);
    encode_present_pass(cb, ps, pat, outLegacy,  rawView128.gpuResourceID, samp.gpuResourceID, uvb0, W, H);
    encode_present_pass(cb, ps, pat, outTvp,     ridTvp, samp.gpuResourceID, uvb0, W, H);
    encode_present_pass(cb, ps, pat, outBgraLeg, rawViewBgra.gpuResourceID, samp.gpuResourceID, uvb1, W, H);
    encode_present_pass(cb, ps, pat, outBgraTvp, ridBgraTvp, samp.gpuResourceID, uvb1, W, H);
    CHECK(commit_and_wait(q4, cb), "Test 2b: live sRGB comparison passes succeeded");

    uint8_t pxRaw[W * H * 4], pxLeg[W * H * 4], pxTvp[W * H * 4], pxBLeg[W * H * 4], pxBTvp[W * H * 4];
    [outRawSrgb getBytes:pxRaw  bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    [outLegacy  getBytes:pxLeg  bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    [outTvp     getBytes:pxTvp  bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    [outBgraLeg getBytes:pxBLeg bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    [outBgraTvp getBytes:pxBTvp bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

    CHECK(pxRaw[0] >= 53 && pxRaw[0] <= 57,
          "Test 2b: raw sRGB texture decoded byte 128 to linear ~55 (got %u)", pxRaw[0]);
    CHECK(pxLeg[0] == 128 && pxLeg[1] == 128 && pxLeg[2] == 128 && pxLeg[3] == 255,
          "Test 2b: present_raw_src view preserved raw byte 128 (got %u,%u,%u,%u)", pxLeg[0], pxLeg[1], pxLeg[2], pxLeg[3]);
    CHECK(pxTvp[0] == 128 && pxTvp[1] == 128 && pxTvp[2] == 128 && pxTvp[3] == 255 && memcmp(pxTvp, pxLeg, sizeof pxTvp) == 0,
          "Test 2b: g_present_tvp output exact raw byte 128 and matched present_raw_src pixel-for-pixel (got %u,%u,%u,%u)",
          pxTvp[0], pxTvp[1], pxTvp[2], pxTvp[3]);
    CHECK(pxBTvp[0] == 192 && pxBTvp[1] == 128 && pxBTvp[2] == 64 && pxBTvp[3] == 255 && memcmp(pxBTvp, pxBLeg, sizeof pxBTvp) == 0,
          "Test 2b: BGRA8Unorm_sRGB via g_present_tvp output exact (192,128,64,255) and matched present_raw_src (got %u,%u,%u,%u)",
          pxBTvp[0], pxBTvp[1], pxBTvp[2], pxBTvp[3]);

    // 2c: Steady swapchain reuse (0 redundant setTextureView calls) + automatic refresh on texture replacement
    uint64_t sets0 = atomic_load(&g_present_tvp_sets);
    uint64_t hits0 = atomic_load(&g_present_tvp_hits);
    for (int i = 0; i < 60; i++) {
        MTLPixelFormat pf = MTLPixelFormatInvalid;
        MTLResourceID rid = {0};
        int r = present_direct_srgb_rid(srgb128, uvb0, &pf, &rid);
        if (!r || pf != MTLPixelFormatRGBA8Unorm || rid._impl != ridTvp._impl) {
            CHECK(0, "Test 2c: cache hit mismatch at iter %d", i);
            break;
        }
    }
    CHECK(atomic_load(&g_present_tvp_sets) == sets0 && atomic_load(&g_present_tvp_hits) == hits0 + 60,
          "Test 2c: 60 steady swapchain reuses produced 0 redundant setTextureView calls (sets +%llu, hits +%llu)",
          (unsigned long long)(atomic_load(&g_present_tvp_sets) - sets0),
          (unsigned long long)(atomic_load(&g_present_tvp_hits) - hits0));

    // Replace texture on the SAME uvb0 (new gpuResourceID) and verify live GPU picks up byte 200
    // even if g_present_args keeps rid._impl cached!
    id<MTLTexture> srgb200 = [dev newTextureWithDescriptor:srgbTd];
    fill_solid_4b(srgb200, 200, 90, 45, 255);
    [res addAllocation:srgb200];
    [res commit];

    uint64_t setsBeforeRep = atomic_load(&g_present_tvp_sets);
    MTLResourceID rid200 = {0};
    MTLPixelFormat pf200 = MTLPixelFormatInvalid;
    CHECK(present_direct_srgb_rid(srgb200, uvb0, &pf200, &rid200) == 1 && pf200 == MTLPixelFormatRGBA8Unorm &&
          atomic_load(&g_present_tvp_sets) == setsBeforeRep + 1,
          "Test 2c: replaced texture triggered slot refresh (sets +%llu)",
          (unsigned long long)(atomic_load(&g_present_tvp_sets) - setsBeforeRep));

    // Render using cached argument table (skipping setTexture when rid200._impl == ridTvp._impl, just like g_present_args)
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    float *uvp = (float *)uvb0.contents;
    uvp[0] = 0.0f; uvp[1] = 0.0f; uvp[2] = 1.0f; uvp[3] = 1.0f;
    MTL4RenderPassDescriptor *rpRep = [MTL4RenderPassDescriptor new];
    rpRep.colorAttachments[0].texture = outTvp;
    rpRep.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rpRep.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> enRep = [cb renderCommandEncoderWithDescriptor:rpRep];
    [enRep setArgumentTable:pat atStages:MTLRenderStageFragment];
    // Always re-bind pat to ridTvp first to ensure pat currently holds slot 0's RID, then bind rid200 only if different
    [pat setTexture:ridTvp atIndex:0];
    if (rid200._impl != ridTvp._impl) [pat setTexture:rid200 atIndex:0];
    [pat setSamplerState:samp.gpuResourceID atIndex:0];
    [pat setAddress:uvb0.gpuAddress atIndex:0];
    [enRep setViewport:(MTLViewport){0, 0, W, H, 0, 1}];
    [enRep setRenderPipelineState:ps];
    [enRep drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enRep endEncoding];
    CHECK(commit_and_wait(q4, cb), "Test 2c: replacement texture GPU render succeeded");
    [outTvp getBytes:pxTvp bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    CHECK(pxTvp[0] == 200 && pxTvp[1] == 90 && pxTvp[2] == 45 && pxTvp[3] == 255,
          "Test 2c: replaced texture sampled exact (200,90,45,255) on same slot (got %u,%u,%u,%u)",
          pxTvp[0], pxTvp[1], pxTvp[2], pxTvp[3]);

    // 2d: 9-slot concurrent isolation (3 real + 3 framegen + 3 repeat uvb buffers in flight together)
    present_tvp_reset();
    enum { N9 = 9 };
    id<MTLBuffer> uv9[N9];
    id<MTLTexture> src9[N9], dst9[N9];
    uint8_t exp9[N9][4];
    for (int k = 0; k < N9; k++) {
        uv9[k] = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        BOOL useBgra = (k % 2) != 0;
        src9[k] = [dev newTextureWithDescriptor:useBgra ? bgraSrgbTd : srgbTd];
        dst9[k] = [dev newTextureWithDescriptor:dstTd];
        uint8_t r = (uint8_t)(30 + 20 * k);
        uint8_t g = (uint8_t)(220 - 15 * k);
        uint8_t b = (uint8_t)(50 + 18 * k);
        exp9[k][0] = r; exp9[k][1] = g; exp9[k][2] = b; exp9[k][3] = 255;
        if (useBgra) fill_solid_4b(src9[k], b, g, r, 255);
        else         fill_solid_4b(src9[k], r, g, b, 255);
        [res addAllocation:uv9[k]];
        [res addAllocation:src9[k]];
        [res addAllocation:dst9[k]];
    }
    [res commit];

    // Concurrent multithreaded population of all 9 slots under g_present_tvp_lk
    NSArray<id<MTLBuffer>> *uv9Arr = [NSArray arrayWithObjects:uv9 count:N9];
    NSArray<id<MTLTexture>> *src9Arr = [NSArray arrayWithObjects:src9 count:N9];
    MTLResourceID rids9[N9];
    MTLPixelFormat pfs9[N9];
    MTLResourceID *rids9_p = rids9;
    MTLPixelFormat *pfs9_p = pfs9;
    _Atomic int mt_bad = 0;
    _Atomic int *mt_bad_p = &mt_bad;
    dispatch_apply(N9, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t k) {
        MTLPixelFormat pf = MTLPixelFormatInvalid;
        MTLResourceID rid = {0};
        if (!present_direct_srgb_rid(src9Arr[k], uv9Arr[k], &pf, &rid) || rid._impl == 0) {
            atomic_fetch_add(mt_bad_p, 1);
            return;
        }
        pfs9_p[k] = pf;
        rids9_p[k] = rid;
        // Second immediate call on same (src, uvb) must hit cache
        MTLPixelFormat pf2 = MTLPixelFormatInvalid;
        MTLResourceID rid2 = {0};
        if (!present_direct_srgb_rid(src9Arr[k], uv9Arr[k], &pf2, &rid2) || rid2._impl != rid._impl || pf2 != pf) {
            atomic_fetch_add(mt_bad_p, 1);
        }
    });
    int pf9_bad = 0;
    for (int k = 0; k < N9; k++) {
        MTLPixelFormat want_pf = (k % 2) != 0 ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
        if (pfs9[k] != want_pf) pf9_bad++;
    }
    CHECK(atomic_load(&mt_bad) == 0 && pf9_bad == 0 && g_present_tvp_n == N9 &&
          atomic_load(&g_present_tvp_sets) == N9 && atomic_load(&g_present_tvp_hits) == N9,
          "Test 2d: 9-slot concurrent setup allocated 9 distinct slots with 9 sets + 9 hits (n=%d sets=%llu hits=%llu bad=%d pf_bad=%d)",
          g_present_tvp_n, (unsigned long long)atomic_load(&g_present_tvp_sets),
          (unsigned long long)atomic_load(&g_present_tvp_hits), atomic_load(&mt_bad), pf9_bad);

    // Encode ALL 9 live slots into ONE command buffer (all 9 in flight simultaneously!)
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    for (int k = 0; k < N9; k++) {
        encode_present_pass(cb, ps, pat, dst9[k], rids9[k], samp.gpuResourceID, uv9[k], W, H);
    }
    CHECK(commit_and_wait(q4, cb), "Test 2d: 9-slot simultaneous in-flight GPU render succeeded");

    int bad9 = 0;
    for (int k = 0; k < N9; k++) {
        uint8_t px[W * H * 4];
        [dst9[k] getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        if (px[0] != exp9[k][0] || px[1] != exp9[k][1] || px[2] != exp9[k][2] || px[3] != exp9[k][3]) {
            fprintf(stderr, "FAIL: slot %d expected (%u,%u,%u,%u) got (%u,%u,%u,%u)\n",
                    k, exp9[k][0], exp9[k][1], exp9[k][2], exp9[k][3], px[0], px[1], px[2], px[3]);
            bad9++;
        }
    }
    CHECK(bad9 == 0, "Test 2d: all 9 in-flight live slots isolated pixel-for-pixel (%d bad)", bad9);

    // Rotate textures across all 9 fenced slots (wave 2) and re-verify
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    for (int k = 0; k < N9; k++) {
        int sk = (k + 3) % N9;
        MTLPixelFormat pf = MTLPixelFormatInvalid;
        MTLResourceID rid = {0};
        CHECK(present_direct_srgb_rid(src9[sk], uv9[k], &pf, &rid) == 1, "Test 2d: wave 2 slot %d updated", k);
        encode_present_pass(cb, ps, pat, dst9[k], rid, samp.gpuResourceID, uv9[k], W, H);
    }
    CHECK(commit_and_wait(q4, cb), "Test 2d: wave 2 rotated 9-slot GPU render succeeded");
    int bad9_rot = 0;
    for (int k = 0; k < N9; k++) {
        int sk = (k + 3) % N9;
        uint8_t px[W * H * 4];
        [dst9[k] getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        if (px[0] != exp9[sk][0] || px[1] != exp9[sk][1] || px[2] != exp9[sk][2] || px[3] != exp9[sk][3]) bad9_rot++;
    }
    CHECK(bad9_rot == 0, "Test 2d: wave 2 rotated textures across all 9 slots pixel-exact (%d bad)", bad9_rot);

    // 2e: Fill up to 16 slots and verify 17th uvb cleanly returns 0 (fallback to present_raw_src)
    id<MTLBuffer> extraUv[8];
    for (int i = 0; i < 8; i++) extraUv[i] = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    int extraOk = 0;
    for (int i = 0; i < 7; i++) {
        MTLPixelFormat pf = MTLPixelFormatInvalid;
        MTLResourceID rid = {0};
        if (present_direct_srgb_rid(src9[0], extraUv[i], &pf, &rid) == 1) extraOk++;
    }
    CHECK(extraOk == 7 && g_present_tvp_n == 16,
          "Test 2e: slots 9..15 allocated cleanly up to 16-slot capacity (extraOk=%d n=%d)", extraOk, g_present_tvp_n);
    MTLPixelFormat pf17 = MTLPixelFormatInvalid;
    MTLResourceID rid17 = {0};
    CHECK(present_direct_srgb_rid(src9[0], extraUv[7], &pf17, &rid17) == 0,
          "Test 2e: 17th distinct uvb returns 0 for clean present_raw_src fallback");

    // 2f: Throughput benchmark (--bench runs 50k iters; default runs 2k iters)
    const int iters = bench ? 50000 : 2000;
    double ns_scale = mach_ns_scale();
    volatile uint64_t sink = 0;

    // Warm slot 0
    MTLPixelFormat bpf = MTLPixelFormatInvalid;
    MTLResourceID brid = {0};
    present_direct_srgb_rid(srgb128, uv9[0], &bpf, &brid);

    uint64_t t0 = mach_absolute_time();
    for (int i = 0; i < iters; i++) {
        present_direct_srgb_rid(srgb128, uv9[0], &bpf, &brid);
        sink += brid._impl;
    }
    double tvp_hit_ns = (double)(mach_absolute_time() - t0) * ns_scale / (double)iters;

    t0 = mach_absolute_time();
    for (int i = 0; i < iters; i++) {
        id<MTLTexture> s = (i & 1) ? srgb128 : srgb200;
        present_direct_srgb_rid(s, uv9[0], &bpf, &brid);
        sink += brid._impl;
    }
    double tvp_miss_ns = (double)(mach_absolute_time() - t0) * ns_scale / (double)iters;

    const int view_iters = bench ? 10000 : 1000;
    t0 = mach_absolute_time();
    for (int i = 0; i < view_iters; i++) {
        @autoreleasepool {
            id<MTLTexture> v = [srgb128 newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm];
            sink += v.gpuResourceID._impl;
        }
    }
    double legacy_view_ns = (double)(mach_absolute_time() - t0) * ns_scale / (double)view_iters;
    (void)sink;

    printf("Test 2f throughput (%s): tvp_cached=%.1f ns/call, tvp_uncached=%.1f ns/call, newTextureView=%.1f ns/call (cached %.1fx, uncached %.1fx faster)\n",
           bench ? "--bench" : "quick", tvp_hit_ns, tvp_miss_ns, legacy_view_ns,
           tvp_hit_ns > 0.0 ? legacy_view_ns / tvp_hit_ns : 0.0,
           tvp_miss_ns > 0.0 ? legacy_view_ns / tvp_miss_ns : 0.0);
}

static void cleanup_tmp_dir(NSString *tmpDir) {
    if (tmpDir.length) {
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
    }
}

int main(int argc, char **argv) {
    int bench = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--bench")) bench = 1;
    }
    @autoreleasepool {
        // Pure CPU tests run even without a Metal device
        test_arch_reads_coalescing();

        char tmpl[] = "/tmp/w37_arch_XXXXXX";
        char *dir_c = mkdtemp(tmpl);
        CHECK(dir_c != NULL, "created temporary directory in /tmp");
        NSString *tmpDir = dir_c ? [NSString stringWithUTF8String:dir_c] : nil;
        if (tmpDir) {
            test_synthetic_containers(tmpDir);
        }

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w37_archive_and_viewpool: no Metal device, skipping GPU tests\n");
            cleanup_tmp_dir(tmpDir);
            printf("t_w37_archive_and_viewpool: %d checks, %d failed\n", g_checks, g_fails);
            return g_fails != 0;
        }
        BOOL metal4 = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Metal4=%d)\n", dev.name.UTF8String, (int)metal4);
        if (!metal4) {
            printf("t_w37_archive_and_viewpool: no Metal 4 support on %s, skipping GPU tests\n", dev.name.UTF8String);
            cleanup_tmp_dir(tmpDir);
            printf("t_w37_archive_and_viewpool: %d checks, %d failed\n", g_checks, g_fails);
            return g_fails != 0;
        }

        NSError *err = nil;
        id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = kTestMSL;
        id<MTLLibrary> lib = comp ? [comp newLibraryWithDescriptor:ld error:&err] : nil;
        MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
        qd.label = @"w37-arch-tvp-q4";
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 128;
        rd.label = @"w37-arch-tvp-res";
        id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rd error:&err];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        CHECK(comp && lib && q4 && res && alloc && cb, "Metal 4 compiler/library/queue/residency/allocator/cb created");
        if (comp && lib && q4 && res && alloc && cb) {
            [res requestResidency];
            [q4 addResidencySet:res];
            if (tmpDir) {
                test_live_archive_cooling(dev, q4, res, alloc, cb, lib, tmpDir);
            }
            test_present_tvp(dev, comp, lib, q4, res, alloc, cb, bench);
        }

        cleanup_tmp_dir(tmpDir);
        printf("t_w37_archive_and_viewpool: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
