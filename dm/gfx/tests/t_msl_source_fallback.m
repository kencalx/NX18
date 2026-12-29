// Transparent <name>.metal runtime source compilation fallback in nvn_mtl.m (lib_from_file, msl_has, lib_sum).
// Checks:
// 1. Loose <name>.metal fallback when <name>.metallib is absent: msl_has returns 1 for the .metallib path,
//    lib_from_file compiles it from source (MTLLanguageVersion4_1, MTLMathModeRelaxed, preserveInvariance = YES),
//    lib_tag preserves the logical .metallib name, lib_sum returns a deterministic non-zero 64-bit SHA-256 digest
//    of the backing .metal bytes, and Metal 4 compute dispatch succeeds.
// 2. Packed DMROMFS1 b-<chain>.img archive containing only test_b.metal (no loose folder): msl_has returns 1 for
//    test_b.metallib, pre_lib_absent returns 0, lib_from_file compiles it from the archive, lib_tag preserves the
//    logical .metallib name, lib_sum matches the loose .metal digest exactly, and Metal 4 compute dispatch succeeds.
// 3. Error handling: invalid MSL source surfaces the compiler NSError; missing .metallib and .metal returns nil
//    with a non-nil NSError.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod;
int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define EXPECT(name, want, ...) do { \
    uint64_t w_ = (uint64_t)(want), g_ = (uint64_t)(__VA_ARGS__); \
    checks++; \
    if (w_ != g_) { \
        fprintf(stderr, "FAIL %s: expected %llu, got %llu\n", name, (unsigned long long)w_, (unsigned long long)g_); \
        failed++; \
    } \
} while (0)

static void write_dmromfs1_single(NSString *img_path, const char *entry_name, const void *data, size_t data_len) {
    size_t name_len = strlen(entry_name);
    uint64_t hdr_sz = 32;
    uint64_t ioff = (hdr_sz + (uint64_t)data_len + 7ull) & ~7ull;
    uint64_t n = 2;
    uint64_t isz = n * sizeof(img_ent) + (uint64_t)name_len;
    uint64_t total = ioff + isz;

    NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)total];
    uint8_t *p = (uint8_t *)buf.mutableBytes;
    memcpy(p, "DMROMFS1", 8);
    memcpy(p + 8, &ioff, 8);
    memcpy(p + 16, &isz, 8);
    memcpy(p + 24, &n, 8);
    memcpy(p + hdr_sz, data, data_len);

    img_ent ents[2];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1;
    ents[0].b = 1;
    ents[0].type = 0;

    ents[1].a = hdr_sz;
    ents[1].b = (uint64_t)data_len;
    ents[1].name = 0;
    ents[1].nlen = (uint16_t)name_len;
    ents[1].type = 1;
    ents[1].flags = 0;

    memcpy(p + ioff, ents, sizeof ents);
    memcpy(p + ioff + sizeof ents, entry_name, name_len);

    [NSFileManager.defaultManager createDirectoryAtPath:img_path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSError *werr = nil;
    BOOL ok = [buf writeToFile:img_path options:NSDataWritingAtomic error:&werr];
    if (!ok) {
        fprintf(stderr, "FAIL write_dmromfs1_single(%s): %s\n", img_path.UTF8String, werr.localizedDescription.UTF8String);
        exit(1);
    }
}

static void reset_msl_dir_cache(NSString *dir) {
    romfs_img *old = atomic_exchange_explicit(&g_msl_img, NULL, memory_order_acq_rel);
    if (old) romfs_image_close(old);
    g_msl_dir = dir;
    atomic_store_explicit(&g_msl_dir_state, 0, memory_order_release);
    atomic_store_explicit(&g_msl_dir_check_ns, 0, memory_order_relaxed);
}

static void verify_compute_dispatch(const char *label, id<MTLLibrary> lib) {
    NSError *err = nil;
    id<MTLFunction> fn = t4_fn(lib, @"main0");
    EXPECT(label, 1, fn != nil);
    if (!fn) return;

    id<MTLComputePipelineState> cps = t4_cps(fn, &err);
    EXPECT(label, 1, cps != nil && err == nil);
    if (!cps) {
        fprintf(stderr, "  t4_cps error (%s): %s\n", label, err.localizedDescription.UTF8String);
        return;
    }

    enum { N = 16 };
    id<MTLBuffer> out = [g_dev newBufferWithLength:N * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    memset(out.contents, 0, N * sizeof(uint32_t));

    T4 *t = t4_begin();
    id<MTL4ComputeCommandEncoder> enc = t4_compute(t);
    [enc setComputePipelineState:t4_keep(t, cps)];
    t4_buf(t, enc, T4_CS, out, 0, 0);
    [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
    t4_end(t, enc);
    long st = t4_wait(t);
    EXPECT(label, MTLCommandBufferStatusCompleted, st);

    const uint32_t *vals = (const uint32_t *)out.contents;
    int all_match = 1;
    for (uint32_t i = 0; i < N; i++) {
        if (vals[i] != i * 7u + 3u) {
            fprintf(stderr, "FAIL %s: out[%u] expected %u, got %u\n", label, i, i * 7u + 3u, vals[i]);
            all_match = 0;
        }
    }
    EXPECT(label, 1, all_match);
}

int main(void) {
    @autoreleasepool {
        char tmp[PATH_MAX];
        const char *tdir = getenv("TMPDIR") ?: "/tmp";
        size_t tlen = strlen(tdir);
        while (tlen > 1 && tdir[tlen - 1] == '/') tlen--;
        snprintf(tmp, sizeof tmp, "%.*s/t_msl_source_fallback.XXXXXX", (int)tlen, tdir);
        if (!mkdtemp(tmp)) { perror("mkdtemp"); return 1; }
        NSString *root = @(tmp);
        NSString *arch = [root stringByAppendingPathComponent:@"archive"];
        setenv("DM_PSO_ARCHIVE", arch.UTF8String, 1);
        setenv("DM_PSO_MANIFEST", "off", 1);

        mtl_init();

        NSString *src =
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "kernel void main0(device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
             "    out[i] = i * 7u + 3u;\n"
             "}\n";
        NSData *src_bytes = [src dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(src_bytes.bytes, (CC_LONG)src_bytes.length, digest);
        uint64_t expected_sum = 0;
        memcpy(&expected_sum, digest, sizeof expected_sum);
        if (!expected_sum) expected_sum = 1;

        // ---- Case 1: Loose .metal file fallback ----
        NSString *loose_dir = [root stringByAppendingFormat:@"/loose/b-%s", DMSH_CHAIN];
        [NSFileManager.defaultManager createDirectoryAtPath:loose_dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *loose_metal = [loose_dir stringByAppendingPathComponent:@"test_b.metal"];
        NSString *loose_lib_path = [loose_dir stringByAppendingPathComponent:@"test_b.metallib"];
        [src_bytes writeToFile:loose_metal atomically:YES];
        reset_msl_dir_cache(loose_dir);

        EXPECT("loose: msl_source_fallback_path maps .metallib -> .metal", 1,
               [msl_source_fallback_path(loose_lib_path) isEqualToString:loose_metal]);
        EXPECT("loose: msl_source_fallback_path ignores non-.metallib", 1,
               msl_source_fallback_path([loose_dir stringByAppendingPathComponent:@"test_b.json"]) == nil);
        EXPECT("loose: msl_has returns 1 for .metal-backed .metallib", 1, msl_has(loose_lib_path));
        EXPECT("loose: msl_has returns 0 for missing shader", 0,
               msl_has([loose_dir stringByAppendingPathComponent:@"absent_b.metallib"]));
        EXPECT("loose: pre_lib_absent returns 0 for .metal-backed .metallib", 0,
               pre_lib_absent(@"test", @"_b.metallib"));

        NSError *err1 = nil;
        id<MTLLibrary> lib1 = lib_from_file(loose_lib_path, &err1);
        EXPECT("loose: lib_from_file compiles .metal fallback", 1, lib1 != nil && err1 == nil);
        if (!lib1) fprintf(stderr, "  loose compile error: %s\n", err1.localizedDescription.UTF8String);

        NSString *tag1 = objc_getAssociatedObject(lib1, &g_lib_tag);
        NSString *path1 = objc_getAssociatedObject(lib1, &g_lib_path);
        EXPECT("loose: lib_tag keeps logical .metallib name", 1, [tag1 isEqualToString:@"test_b.metallib"]);
        EXPECT("loose: g_lib_path tracks backing .metal path", 1, [path1 isEqualToString:loose_metal]);

        uint64_t sum1 = lib_sum(lib1);
        EXPECT("loose: lib_sum is non-zero", 1, sum1 != 0);
        EXPECT("loose: lib_sum matches SHA-256 of .metal bytes", expected_sum, sum1);
        EXPECT("loose: lib_sum is deterministic across calls", sum1, lib_sum(lib1));
        verify_compute_dispatch("loose: Metal 4 compute dispatch", lib1);

        // Error reporting: syntax-broken .metal propagates Metal compiler error; missing both returns POSIX error.
        NSString *bad_metal = [loose_dir stringByAppendingPathComponent:@"broken_b.metal"];
        NSString *bad_lib_path = [loose_dir stringByAppendingPathComponent:@"broken_b.metallib"];
        [@"kernel void main0( { syntax error }\n" writeToFile:bad_metal atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSError *bad_err = nil;
        id<MTLLibrary> bad_lib = lib_from_file(bad_lib_path, &bad_err);
        EXPECT("loose: broken .metal returns nil with error", 1, bad_lib == nil && bad_err != nil);
        NSError *miss_err = nil;
        id<MTLLibrary> miss_lib = lib_from_file([loose_dir stringByAppendingPathComponent:@"absent_b.metallib"], &miss_err);
        EXPECT("loose: missing .metallib and .metal returns nil with error", 1, miss_lib == nil && miss_err != nil);

        // ---- Case 2: Packed DMROMFS1 .img archive containing only test_b.metal ----
        NSString *packed_dir = [root stringByAppendingFormat:@"/packed/b-%s", DMSH_CHAIN];
        NSString *packed_img = [packed_dir stringByAppendingString:@".img"];
        write_dmromfs1_single(packed_img, "test_b.metal", src_bytes.bytes, src_bytes.length);
        reset_msl_dir_cache(packed_dir);

        NSString *packed_lib_path = [packed_dir stringByAppendingPathComponent:@"test_b.metallib"];
        NSString *packed_metal_path = [packed_dir stringByAppendingPathComponent:@"test_b.metal"];
        EXPECT("packed: loose folder does not exist", 0, msl_dir_has_folder(packed_lib_path));
        EXPECT("packed: msl_has returns 1 for test_b.metallib via test_b.metal in .img", 1, msl_has(packed_lib_path));
        EXPECT("packed: msl_has returns 0 for absent entry in .img", 0,
               msl_has([packed_dir stringByAppendingPathComponent:@"absent_b.metallib"]));
        EXPECT("packed: pre_lib_absent returns 0 for .img .metal fallback", 0,
               pre_lib_absent(@"test", @"_b.metallib"));

        NSError *err2 = nil;
        id<MTLLibrary> lib2 = lib_from_file(packed_lib_path, &err2);
        EXPECT("packed: lib_from_file compiles test_b.metal from DMROMFS1 .img", 1, lib2 != nil && err2 == nil);
        if (!lib2) fprintf(stderr, "  packed compile error: %s\n", err2.localizedDescription.UTF8String);

        NSString *tag2 = objc_getAssociatedObject(lib2, &g_lib_tag);
        NSString *path2 = objc_getAssociatedObject(lib2, &g_lib_path);
        EXPECT("packed: lib_tag keeps logical .metallib name", 1, [tag2 isEqualToString:@"test_b.metallib"]);
        EXPECT("packed: g_lib_path tracks backing .metal path", 1, [path2 isEqualToString:packed_metal_path]);

        uint64_t sum2 = lib_sum(lib2);
        EXPECT("packed: lib_sum is non-zero", 1, sum2 != 0);
        EXPECT("packed: lib_sum matches loose .metal hash exactly", sum1, sum2);
        verify_compute_dispatch("packed: Metal 4 compute dispatch", lib2);

        // Cleanup
        reset_msl_dir_cache(nil);
        [NSFileManager.defaultManager removeItemAtPath:root error:nil];

        printf("t_msl_source_fallback: %d checks, %d failed (sum=0x%016llx)\n",
               checks, failed, (unsigned long long)sum1);
        return failed != 0;
    }
}
