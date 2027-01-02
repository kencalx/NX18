// Dedicated Apple Neural Engine (ANE) runtime implementation for NX 18.
// Uses CoreML with MLComputeUnitsCPUAndNeuralEngine (0% GPU execution) and zero-copy
// MLMultiArray input/output backings over Metal MTLResourceStorageModeShared buffers.
#import <Foundation/Foundation.h>
#import <CoreML/CoreML.h>
#include <TargetConditionals.h>
#if !TARGET_OS_IPHONE
#include <dlfcn.h>
#endif
#include <limits.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

@protocol NvnAneAllocMeta <NSObject>
+ (id)alloc;
@end

@protocol NvnAneMLModelMeta <NSObject>
+ (nullable MLModel *)modelWithContentsOfURL:(NSURL *)url
                               configuration:(MLModelConfiguration *)configuration
                                       error:(NSError **)error;
+ (void)compileModelAtURL:(NSURL *)modelURL
        completionHandler:(void (^)(NSURL * _Nullable, NSError * _Nullable))handler;
@end

static Class g_cls_MLModel;
static Class g_cls_MLModelConfiguration;
static Class g_cls_MLMultiArray;
static Class g_cls_MLPredictionOptions;
static Class g_cls_MLDictionaryFeatureProvider;

static int ane_resolve_classes(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_cls_MLModel = NSClassFromString(@"MLModel");
#if !TARGET_OS_IPHONE
        if (!g_cls_MLModel) {
            dlopen("/System/Library/Frameworks/CoreML.framework/CoreML", RTLD_LAZY | RTLD_LOCAL);
            g_cls_MLModel = NSClassFromString(@"MLModel");
        }
#endif
        if (g_cls_MLModel) {
            g_cls_MLModelConfiguration = NSClassFromString(@"MLModelConfiguration");
            g_cls_MLMultiArray = NSClassFromString(@"MLMultiArray");
            g_cls_MLPredictionOptions = NSClassFromString(@"MLPredictionOptions");
            g_cls_MLDictionaryFeatureProvider = NSClassFromString(@"MLDictionaryFeatureProvider");
        }
    });
    return (g_cls_MLModel && g_cls_MLModelConfiguration && g_cls_MLMultiArray &&
            g_cls_MLPredictionOptions && g_cls_MLDictionaryFeatureProvider) ? 1 : 0;
}

#include "nvn_ane.h"
#if __has_include("nvn_ndve_ane_tpl.h")
#include "nvn_ndve_ane_tpl.h"
#define NVN_ANE_HAVE_NDVE_TPL 1
#else
#define NVN_ANE_HAVE_NDVE_TPL 0
#endif
#if __has_include("nvn_artcnn_ane_tpl.h")
#include "nvn_artcnn_ane_tpl.h"
#define NVN_ANE_HAVE_ARTCNN_TPL 1
#else
#define NVN_ANE_HAVE_ARTCNN_TPL 0
#endif

enum { NVN_ANE_SLOT_CACHE = 4 };

typedef struct {
    const void *in_ptr;
    void *out_ptr;
    size_t out_backing_bytes;
    uint32_t in_row_stride;
    uint32_t out_row_stride;
    int can_zc;
    int in_packed;
    int in_shape[4];
    int out_shape[4];
    __strong MLDictionaryFeatureProvider *feat;
    __strong MLPredictionOptions *opts;
    __strong MLMultiArray *out_arr;
    void *in_bounce;
    size_t in_bounce_bytes;
    void *zc_bounce;
    size_t zc_bounce_bytes;
    uint64_t last_use_seq;
} nvn_ane_cached_io_t;

struct nvn_ane_model {
    os_unfair_lock lk;
    __strong MLModel *model;
    __strong NSURL *temp_url;
    nvn_ane_cached_io_t cache[NVN_ANE_SLOT_CACHE];
    uint64_t cache_use_seq;
    _Atomic uint64_t eval_count;
    _Atomic uint64_t in_zc_hits;
    _Atomic uint64_t out_zc_hits;
};

static uint64_t ane_stamp_ns(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    return mach_absolute_time() * tb.numer / tb.denom;
}

static inline uint32_t ane_rotr32(uint32_t x, unsigned int n) { return (x >> n) | (x << (32u - n)); }

static void ane_sha256_block(uint32_t st[8], const uint8_t blk[64]) {
    static const uint32_t k[64] = {
        0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
        0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
        0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
        0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
        0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
        0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
        0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
        0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u,
    };
    uint32_t w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)blk[i * 4] << 24) | ((uint32_t)blk[i * 4 + 1] << 16) |
               ((uint32_t)blk[i * 4 + 2] << 8) | (uint32_t)blk[i * 4 + 3];
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = ane_rotr32(w[i - 15], 7) ^ ane_rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = ane_rotr32(w[i - 2], 17) ^ ane_rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = st[0], b = st[1], c = st[2], d = st[3], e = st[4], f = st[5], g = st[6], h = st[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = ane_rotr32(e, 6) ^ ane_rotr32(e, 11) ^ ane_rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + k[i] + w[i];
        uint32_t S0 = ane_rotr32(a, 2) ^ ane_rotr32(a, 13) ^ ane_rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    st[0] += a; st[1] += b; st[2] += c; st[3] += d; st[4] += e; st[5] += f; st[6] += g; st[7] += h;
}

static void ane_sha256(const void *data, size_t len, uint8_t out[32]) {
    uint32_t st[8] = {
        0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
        0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u,
    };
    const uint8_t *p = (const uint8_t *)data;
    size_t off = 0;
    while (off + 64u <= len) { ane_sha256_block(st, p + off); off += 64u; }
    uint8_t tail[128];
    memset(tail, 0, sizeof tail);
    size_t rem = len - off;
    if (rem) memcpy(tail, p + off, rem);
    tail[rem] = 0x80u;
    size_t total = (rem < 56u) ? 64u : 128u;
    uint64_t bits = (uint64_t)len * 8u;
    for (int i = 0; i < 8; i++) tail[total - 1u - (size_t)i] = (uint8_t)(bits >> (i * 8));
    ane_sha256_block(st, tail);
    if (total == 128u) ane_sha256_block(st, tail + 64);
    for (int i = 0; i < 8; i++) {
        out[i * 4] = (uint8_t)(st[i] >> 24); out[i * 4 + 1] = (uint8_t)(st[i] >> 16);
        out[i * 4 + 2] = (uint8_t)(st[i] >> 8); out[i * 4 + 3] = (uint8_t)st[i];
    }
}

int nvn_ane_available(void) {
    @autoreleasepool {
        if (!ane_resolve_classes()) return 0;
        if (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateCritical) return 0;
        return 1;
    }
}

static MLModel *ane_load_url(NSURL *url, NSError **err_out) {
    if (!ane_resolve_classes()) return nil;
    MLModelConfiguration *cfg = [(MLModelConfiguration *)[(id<NvnAneAllocMeta>)g_cls_MLModelConfiguration alloc] init];
    cfg.computeUnits = MLComputeUnitsCPUAndNeuralEngine;
    return [(id<NvnAneMLModelMeta>)g_cls_MLModel modelWithContentsOfURL:url configuration:cfg error:err_out];
}

static nvn_ane_model_t *ane_wrap_model(MLModel *model) {
    if (!model) return NULL;
    nvn_ane_model_t *m = (nvn_ane_model_t *)calloc(1, sizeof *m);
    if (!m) return NULL;
    m->lk = OS_UNFAIR_LOCK_INIT;
    m->model = model;
    return m;
}

static NSString *ane_temp_dir_canonical(void) {
    static NSString *s_dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *raw = NSTemporaryDirectory();
        char resolved[PATH_MAX];
        const char *fs = raw ? raw.fileSystemRepresentation : NULL;
        if (fs && realpath(fs, resolved)) {
            s_dir = [NSString stringWithUTF8String:resolved];
        }
        if (!s_dir.length) {
            s_dir = (raw != nil && raw.length > 0) ? [raw stringByStandardizingPath] : @"/private/tmp";
        }
    });
    return s_dir;
}

static int ane_bundle_valid(NSFileManager *fm,
                            NSString *dst,
                            const nvn_ane_file_t *files,
                            unsigned int nfiles) {
    if (!dst.length || !files || !nfiles) return 0;
    BOOL dst_is_dir = NO;
    if (![fm fileExistsAtPath:dst isDirectory:&dst_is_dir] || !dst_is_dir) return 0;
    for (unsigned int i = 0; i < nfiles; i++) {
        if (!files[i].rel_path) return 0;
        if (files[i].len > 0u && !files[i].data) return 0;
        NSString *rel = [NSString stringWithUTF8String:files[i].rel_path];
        if (!rel.length) return 0;
        NSString *full = [dst stringByAppendingPathComponent:rel];
        BOOL is_dir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&is_dir] || is_dir) return 0;
        NSData *existing = [NSData dataWithContentsOfFile:full options:0 error:nil];
        if (!existing || existing.length != (NSUInteger)files[i].len) return 0;
        if (files[i].len > 0u && memcmp(existing.bytes, files[i].data, files[i].len) != 0) {
            return 0;
        }
    }
    return 1;
}

static int ane_unpack_bundle(NSString *dst, const nvn_ane_file_t *files, unsigned int nfiles) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (ane_bundle_valid(fm, dst, files, nfiles)) return 1;

    NSString *tmp = [NSString stringWithFormat:@"%@.tmp.%d.%llu",
                     dst, (int)getpid(), (unsigned long long)ane_stamp_ns()];
    NSError *e = nil;
    BOOL ok = [fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:&e];
    for (unsigned int i = 0; ok && i < nfiles; i++) {
        if (!files[i].rel_path || (files[i].len > 0u && !files[i].data)) {
            ok = NO;
            break;
        }
        NSString *rel = [NSString stringWithUTF8String:files[i].rel_path];
        if (!rel.length) {
            ok = NO;
            break;
        }
        NSString *full = [tmp stringByAppendingPathComponent:rel];
        NSString *parent = [full stringByDeletingLastPathComponent];
        if (!parent.length) {
            ok = NO;
            break;
        }
        ok = [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&e];
        if (ok) {
            NSData *d = [NSData dataWithBytesNoCopy:(void *)files[i].data
                                             length:files[i].len
                                       freeWhenDone:NO];
            ok = [d writeToFile:full options:0 error:&e];
        }
    }
    if (ok) {
        [fm removeItemAtPath:dst error:nil];
        if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
            [fm removeItemAtPath:tmp error:nil];
            ok = ane_bundle_valid(fm, dst, files, nfiles) ? YES : NO;
        }
    } else {
        [fm removeItemAtPath:tmp error:nil];
    }
    return ok ? 1 : 0;
}

nvn_ane_model_t *nvn_ane_load_mlmodelc(const char *tag,
                                       const char *hash,
                                       const nvn_ane_file_t *files,
                                       unsigned int nfiles) {
    if (!tag || !hash || !files || !nfiles) return NULL;
    @autoreleasepool {
        if (!nvn_ane_available()) return NULL;
        NSString *name = [NSString stringWithFormat:@"nx18_ane_%s_%s.mlmodelc", tag, hash];
        NSString *dst = [ane_temp_dir_canonical() stringByAppendingPathComponent:name];
        if (!ane_unpack_bundle(dst, files, nfiles)) return NULL;
        NSError *e = nil;
        MLModel *model = ane_load_url([NSURL fileURLWithPath:dst isDirectory:YES], &e);
        if (!model) {
            // Recover once if iOS /tmp eviction left coremldata.bin intact while purging model.mil or weight.bin.
            [[NSFileManager defaultManager] removeItemAtPath:dst error:nil];
            if (ane_unpack_bundle(dst, files, nfiles)) {
                e = nil;
                model = ane_load_url([NSURL fileURLWithPath:dst isDirectory:YES], &e);
            }
        }
        if (!model) return NULL;
        return ane_wrap_model(model);
    }
}

#if NVN_ANE_HAVE_NDVE_TPL
static int ndve_nvn_layer_offsets(uint32_t w_off[13], uint32_t b_off[13]) {
    // Matches dm/gfx/nvn/nvn_ndve.inc k_ndve_shape / ndve_offsets() exactly (0x3c320 bytes).
    static const int sh[12][3] = {
        {9, 16, 16}, {9, 16, 16}, {4, 16, 32}, {9, 32, 32},
        {4, 32, 64}, {9, 64, 64}, {9, 64, 64}, {4, 64, 32},
        {9, 32, 32}, {4, 32, 16}, {9, 16, 16}, {9, 16, 16},
    };
    uint32_t o = 0;
    for (int i = 0; i < 12; i++) {
        int p = i + 1;
        w_off[p] = o;
        o += ((uint32_t)(sh[i][0] * sh[i][1] * sh[i][2] * 2) + 255u) & ~255u;
        b_off[p] = o;
        o += (i == 11) ? (uint32_t)(sh[i][2] * 2) : (((uint32_t)(sh[i][2] * 2) + 255u) & ~255u);
    }
    return o == 0x3c320u;
}
#endif

nvn_ane_model_t *nvn_ane_compile_ndve(const void *nvn_w_0x3c320,
                                      size_t len,
                                      int *out_cache_hit) {
    if (out_cache_hit) *out_cache_hit = 0;
#if !NVN_ANE_HAVE_NDVE_TPL
    (void)nvn_w_0x3c320;
    (void)len;
    return NULL;
#else
    if (!nvn_w_0x3c320 || len < 0x3c320u) return NULL;
    @autoreleasepool {
        if (!nvn_ane_available()) return NULL;
        uint32_t w_off[13] = {0}, b_off[13] = {0};
        if (!ndve_nvn_layer_offsets(w_off, b_off)) return NULL;

        unsigned char digest[32];
        ane_sha256(nvn_w_0x3c320, 0x3c320u, digest);
        char sha16[17];
        for (int i = 0; i < 8; i++) snprintf(sha16 + i * 2, 3, "%02x", digest[i]);
        sha16[16] = 0;

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *cache_name = [NSString stringWithFormat:@"nx18_ndve_ane_%s_%s.mlmodelc",
                                NDVE_ANE_TPL_HASH, sha16];
        NSString *cache_path = [ane_temp_dir_canonical() stringByAppendingPathComponent:cache_name];
        NSString *sentinel = [cache_path stringByAppendingPathComponent:@"coremldata.bin"];

        if ([fm fileExistsAtPath:sentinel]) {
            NSError *e = nil;
            MLModel *cached = ane_load_url([NSURL fileURLWithPath:cache_path isDirectory:YES], &e);
            if (cached) {
                if (out_cache_hit) *out_cache_hit = 1;
                return ane_wrap_model(cached);
            }
            [fm removeItemAtPath:cache_path error:nil];
        }

        // Build temporary .mlpackage from zero-weight template + transposed runtime 0x3c320 weights
        NSString *pkg_path = [NSString stringWithFormat:@"%@/nx18_ndve_pkg_%s_%d_%llu.mlpackage",
                              ane_temp_dir_canonical(), sha16, (int)getpid(), (unsigned long long)ane_stamp_ns()];
        NSError *e = nil;
        BOOL ok = [fm createDirectoryAtPath:pkg_path withIntermediateDirectories:YES attributes:nil error:&e];
        for (unsigned int i = 0; ok && i < NDVE_ANE_TPL_FILE_COUNT; i++) {
            NSString *rel = [NSString stringWithUTF8String:k_ndve_ane_tpl_files[i].rel_path];
            NSString *full = [pkg_path stringByAppendingPathComponent:rel];
            NSString *parent = [full stringByDeletingLastPathComponent];
            ok = [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&e];
            if (ok) {
                NSData *d = [NSData dataWithBytesNoCopy:(void *)k_ndve_ane_tpl_files[i].data
                                                 length:k_ndve_ane_tpl_files[i].len
                                           freeWhenDone:NO];
                ok = [d writeToFile:full options:0 error:&e];
            }
        }
        if (!ok) {
            [fm removeItemAtPath:pkg_path error:nil];
            return NULL;
        }

        uint8_t *wbin = (uint8_t *)calloc(1, NDVE_ANE_WBIN_SIZE);
        if (!wbin) {
            [fm removeItemAtPath:pkg_path error:nil];
            return NULL;
        }
        for (unsigned int i = 0; i < NDVE_ANE_WMETA_COUNT; i++) {
            const ndve_ane_wmeta_t *wm = &k_ndve_ane_wmeta[i];
            if ((size_t)wm->offset + wm->len <= NDVE_ANE_WBIN_SIZE) {
                memcpy(wbin + wm->offset, wm->data, wm->len);
            }
        }

        const uint8_t *src_base = (const uint8_t *)nvn_w_0x3c320;
        for (unsigned int i = 0; i < NDVE_ANE_PATCH_COUNT; i++) {
            const ndve_ane_patch_t *pt = &k_ndve_ane_patches[i];
            if (pt->layer < 1 || pt->layer > 12 || (size_t)pt->wbin_off + pt->nbytes > NDVE_ANE_WBIN_SIZE) continue;
            uint16_t *dst = (uint16_t *)(wbin + pt->wbin_off);
            if (pt->kind == 2) {
                memcpy(dst, src_base + b_off[pt->layer], (size_t)pt->n_out * 2u);
            } else {
                const uint16_t *src = (const uint16_t *)(src_base + w_off[pt->layer]);
                unsigned int K = pt->k_in, N = pt->n_out, ks = pt->ks;
                if (pt->kind == 0) {
                    // NVN HWIO [tap=dy*ks+dx][k][n] -> CoreML Conv2d OIHW [n][k][dy][dx]
                    for (unsigned int dy = 0; dy < ks; dy++) {
                        for (unsigned int dx = 0; dx < ks; dx++) {
                            unsigned int tap = dy * ks + dx;
                            for (unsigned int k = 0; k < K; k++) {
                                const uint16_t *srow = src + ((size_t)tap * K + k) * N;
                                for (unsigned int n = 0; n < N; n++) {
                                    dst[(((size_t)n * K + k) * ks + dy) * ks + dx] = srow[n];
                                }
                            }
                        }
                    }
                } else {
                    // NVN HWIO [tap=dy*ks+dx][k][n] -> CoreML ConvTranspose2d IOHW [k][n][dy][dx]
                    for (unsigned int dy = 0; dy < ks; dy++) {
                        for (unsigned int dx = 0; dx < ks; dx++) {
                            unsigned int tap = dy * ks + dx;
                            for (unsigned int k = 0; k < K; k++) {
                                const uint16_t *srow = src + ((size_t)tap * K + k) * N;
                                for (unsigned int n = 0; n < N; n++) {
                                    dst[(((size_t)k * N + n) * ks + dy) * ks + dx] = srow[n];
                                }
                            }
                        }
                    }
                }
            }
        }

        NSString *wbin_full = [pkg_path stringByAppendingPathComponent:@NDVE_ANE_WBIN_REL];
        ok = [fm createDirectoryAtPath:[wbin_full stringByDeletingLastPathComponent]
           withIntermediateDirectories:YES attributes:nil error:&e];
        if (ok) {
            NSData *wd = [NSData dataWithBytesNoCopy:wbin length:NDVE_ANE_WBIN_SIZE freeWhenDone:YES];
            ok = [wd writeToFile:wbin_full options:0 error:&e];
        } else {
            free(wbin);
        }
        if (!ok) {
            [fm removeItemAtPath:pkg_path error:nil];
            return NULL;
        }

        // Compile via non-deprecated async API + semaphore (zero -Wdeprecated-declarations on iOS 27.2 / macOS 27.3)
        __block NSURL *compiled_url = nil;
        __block NSError *comp_err = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [(id<NvnAneMLModelMeta>)g_cls_MLModel compileModelAtURL:[NSURL fileURLWithPath:pkg_path isDirectory:YES]
                 completionHandler:^(NSURL *url, NSError *err) {
                     compiled_url = url;
                     comp_err = err;
                     dispatch_semaphore_signal(sem);
                 }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        [fm removeItemAtPath:pkg_path error:nil];

        if (!compiled_url || comp_err) {
            if (compiled_url) [fm removeItemAtURL:compiled_url error:nil];
            return NULL;
        }

        // Atomically move compiled .mlmodelc into SHA-256 disk cache
        NSURL *cache_url = [NSURL fileURLWithPath:cache_path isDirectory:YES];
        NSURL *load_url = compiled_url;
        int cached_on_disk = 0;
        if (rename(compiled_url.fileSystemRepresentation, cache_path.fileSystemRepresentation) == 0) {
            load_url = cache_url;
            cached_on_disk = 1;
        } else if ([fm moveItemAtURL:compiled_url toURL:cache_url error:nil]) {
            load_url = cache_url;
            cached_on_disk = 1;
        } else if ([fm fileExistsAtPath:sentinel]) {
            [fm removeItemAtURL:compiled_url error:nil];
            load_url = cache_url;
            cached_on_disk = 1;
        }

        MLModel *model = ane_load_url(load_url, &e);
        nvn_ane_model_t *wrapped = ane_wrap_model(model);
        if (!wrapped) {
            if (!cached_on_disk) [fm removeItemAtURL:load_url error:nil];
            return NULL;
        }
        if (!cached_on_disk) wrapped->temp_url = load_url;
        return wrapped;
    }
#endif
}

nvn_ane_model_t *nvn_ane_compile_artcnn_luma(int *out_cache_hit) {
    if (out_cache_hit) *out_cache_hit = 0;
#if !NVN_ANE_HAVE_ARTCNN_TPL
    return NULL;
#else
    @autoreleasepool {
        if (!nvn_ane_available()) return NULL;
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *cache_name = [NSString stringWithFormat:@"nx18_artcnn_ane_%s.mlmodelc", ARTCNN_ANE_TPL_HASH];
        NSString *cache_path = [ane_temp_dir_canonical() stringByAppendingPathComponent:cache_name];
        NSString *sentinel = [cache_path stringByAppendingPathComponent:@"coremldata.bin"];

        if ([fm fileExistsAtPath:sentinel]) {
            NSError *e = nil;
            MLModel *cached = ane_load_url([NSURL fileURLWithPath:cache_path isDirectory:YES], &e);
            if (cached) {
                if (out_cache_hit) *out_cache_hit = 1;
                return ane_wrap_model(cached);
            }
            [fm removeItemAtPath:cache_path error:nil];
        }

        NSString *pkg_path = [NSString stringWithFormat:@"%@/nx18_artcnn_pkg_%s_%d_%llu.mlpackage",
                              ane_temp_dir_canonical(), ARTCNN_ANE_TPL_HASH, (int)getpid(), (unsigned long long)ane_stamp_ns()];
        NSError *e = nil;
        BOOL ok = [fm createDirectoryAtPath:pkg_path withIntermediateDirectories:YES attributes:nil error:&e];
        for (unsigned int i = 0; ok && i < ARTCNN_ANE_TPL_FILE_COUNT; i++) {
            NSString *rel = [NSString stringWithUTF8String:k_artcnn_ane_tpl_files[i].rel_path];
            NSString *full = [pkg_path stringByAppendingPathComponent:rel];
            NSString *parent = [full stringByDeletingLastPathComponent];
            ok = [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&e];
            if (ok) {
                NSData *d = [NSData dataWithBytesNoCopy:(void *)k_artcnn_ane_tpl_files[i].data
                                                 length:k_artcnn_ane_tpl_files[i].len
                                           freeWhenDone:NO];
                ok = [d writeToFile:full options:0 error:&e];
            }
        }
        if (!ok) { [fm removeItemAtPath:pkg_path error:nil]; return NULL; }

        __block NSURL *compiled_url = nil;
        __block NSError *comp_err = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [(id<NvnAneMLModelMeta>)g_cls_MLModel compileModelAtURL:[NSURL fileURLWithPath:pkg_path isDirectory:YES]
                 completionHandler:^(NSURL *url, NSError *err) {
                     compiled_url = url;
                     comp_err = err;
                     dispatch_semaphore_signal(sem);
                 }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        [fm removeItemAtPath:pkg_path error:nil];
        if (!compiled_url || comp_err) {
            if (compiled_url) [fm removeItemAtURL:compiled_url error:nil];
            return NULL;
        }

        NSURL *cache_url = [NSURL fileURLWithPath:cache_path isDirectory:YES];
        NSURL *load_url = compiled_url;
        int cached_on_disk = 0;
        if (rename(compiled_url.fileSystemRepresentation, cache_path.fileSystemRepresentation) == 0) {
            load_url = cache_url;
            cached_on_disk = 1;
        } else if ([fm moveItemAtURL:compiled_url toURL:cache_url error:nil]) {
            load_url = cache_url;
            cached_on_disk = 1;
        } else if ([fm fileExistsAtPath:sentinel]) {
            [fm removeItemAtURL:compiled_url error:nil];
            load_url = cache_url;
            cached_on_disk = 1;
        }
        MLModel *model = ane_load_url(load_url, &e);
        nvn_ane_model_t *wrapped = ane_wrap_model(model);
        if (!wrapped) {
            if (!cached_on_disk) [fm removeItemAtURL:load_url error:nil];
            return NULL;
        }
        if (!cached_on_disk) wrapped->temp_url = load_url;
        return wrapped;
    }
#endif
}

static int ane_eval_f16_impl(nvn_ane_model_t *m,
                             const void *in_f16,
                             const int in_shape[4],
                             uint32_t in_row_stride,
                             void *out_f16,
                             const int out_shape[4],
                             uint32_t out_row_stride,
                             size_t out_backing_bytes,
                             int *out_was_zc) {
    if (out_was_zc) *out_was_zc = 0;
    if (!m || !m->model || !in_f16 || !out_f16 || !in_shape || !out_shape) return 0;
    for (int i = 0; i < 4; i++) {
        if (in_shape[i] <= 0 || out_shape[i] <= 0) return 0;
    }
    const uint32_t in_rs = in_row_stride ? in_row_stride : (uint32_t)in_shape[3];
    const uint32_t out_rs = out_row_stride ? out_row_stride : (uint32_t)out_shape[3];
    if (in_rs < (uint32_t)in_shape[3] || out_rs < (uint32_t)out_shape[3]) return 0;
    const size_t in_bytes = (size_t)in_shape[0] * (size_t)in_shape[1] *
                            (size_t)in_shape[2] * (size_t)in_rs * 2u;
    const size_t out_bytes = (size_t)out_shape[0] * (size_t)out_shape[1] *
                             (size_t)out_shape[2] * (size_t)out_rs * 2u;
    const int in_row_aligned = (((size_t)in_rs * 2u) % 64u) == 0u;
    const int in_aligned = (((uintptr_t)in_f16 & 63u) == 0u);
    int used_in_zc = in_aligned && ((in_rs == (uint32_t)in_shape[3]) || in_row_aligned);
    const int out_row_aligned = (((size_t)out_rs * 2u) % 64u) == 0u;
    const int can_zc = (((uintptr_t)out_f16 & 63u) == 0u) &&
                       (out_backing_bytes >= 64u) &&
                       (out_backing_bytes >= out_bytes) &&
                       ((out_rs == (uint32_t)out_shape[3]) || out_row_aligned);

    @autoreleasepool {
        os_unfair_lock_lock(&m->lk);
        MLDictionaryFeatureProvider *feat = nil;
        MLPredictionOptions *opts = nil;
        nvn_ane_cached_io_t *cached = NULL;
        for (int i = 0; i < NVN_ANE_SLOT_CACHE; i++) {
            nvn_ane_cached_io_t *c = &m->cache[i];
            if (c->feat && c->in_ptr == in_f16 && c->out_ptr == out_f16 &&
                c->out_backing_bytes == out_backing_bytes &&
                c->in_row_stride == in_rs && c->out_row_stride == out_rs &&
                c->can_zc == can_zc &&
                !memcmp(c->in_shape, in_shape, sizeof c->in_shape) &&
                !memcmp(c->out_shape, out_shape, sizeof c->out_shape)) {
                c->last_use_seq = ++m->cache_use_seq;
                feat = c->feat;
                opts = c->opts;
                cached = c;
                if (c->in_packed && c->in_bounce) {
                    const size_t n_rows = (size_t)in_shape[0] * (size_t)in_shape[1] * (size_t)in_shape[2];
                    const size_t w_el = (size_t)in_shape[3];
                    const size_t in_packed_bytes = n_rows * w_el * 2u;
                    if (c->in_bounce_bytes >= in_packed_bytes) {
                        const uint16_t *isrc = (const uint16_t *)in_f16;
                        uint16_t *idst = (uint16_t *)c->in_bounce;
                        for (size_t r = 0; r < n_rows; r++) {
                            memcpy(idst + r * w_el, isrc + r * (size_t)in_rs, w_el * 2u);
                        }
                        used_in_zc = 0;
                    }
                } else if (!in_aligned && c->in_bounce && c->in_bounce_bytes >= in_bytes) {
                    memcpy(c->in_bounce, in_f16, in_bytes);
                }
                break;
            }
        }
        if (!feat) {
            int victim = 0;
            for (int i = 0; i < NVN_ANE_SLOT_CACHE; i++) {
                if (!m->cache[i].feat) {
                    victim = i;
                    break;
                }
                if (m->cache[i].last_use_seq < m->cache[victim].last_use_seq) {
                    victim = i;
                }
            }
            nvn_ane_cached_io_t *slot = &m->cache[victim];
            slot->feat = nil;
            slot->opts = nil;
            slot->out_arr = nil;
            slot->last_use_seq = 0;
            void *in_backing_ptr = NULL;
            if (in_aligned) {
                in_backing_ptr = (void *)in_f16;
            } else {
                const size_t ib_bytes = (in_bytes < 64u) ? 64u : ((in_bytes + 63u) & ~(size_t)63u);
                if (slot->in_bounce && slot->in_bounce_bytes < ib_bytes) {
                    free(slot->in_bounce);
                    slot->in_bounce = NULL;
                    slot->in_bounce_bytes = 0;
                }
                if (!slot->in_bounce) {
                    void *ibp = NULL;
                    if (posix_memalign(&ibp, 64u, ib_bytes) == 0 && ibp) {
                        slot->in_bounce = ibp;
                        slot->in_bounce_bytes = ib_bytes;
                    }
                }
                if (!slot->in_bounce) {
                    os_unfair_lock_unlock(&m->lk);
                    return 0;
                }
                memcpy(slot->in_bounce, in_f16, in_bytes);
                in_backing_ptr = slot->in_bounce;
            }
            NSArray<NSNumber *> *ish = @[@(in_shape[0]), @(in_shape[1]), @(in_shape[2]), @(in_shape[3])];
            NSArray<NSNumber *> *ist = @[
                @((NSInteger)in_shape[1] * in_shape[2] * (NSInteger)in_rs),
                @((NSInteger)in_shape[2] * (NSInteger)in_rs),
                @((NSInteger)in_rs), @1
            ];
            NSError *e = nil;
            MLMultiArray *in_arr = [(MLMultiArray *)[(id<NvnAneAllocMeta>)g_cls_MLMultiArray alloc] initWithDataPointer:in_backing_ptr
                                                                       shape:ish
                                                                    dataType:MLMultiArrayDataTypeFloat16
                                                                     strides:ist
                                                                 deallocator:nil
                                                                       error:&e];
            if (!in_arr) {
                os_unfair_lock_unlock(&m->lk);
                return 0;
            }
            feat = [(MLDictionaryFeatureProvider *)[(id<NvnAneAllocMeta>)g_cls_MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"x": in_arr} error:&e];
            opts = [(MLPredictionOptions *)[(id<NvnAneAllocMeta>)g_cls_MLPredictionOptions alloc] init];
            if (!feat || !opts) {
                os_unfair_lock_unlock(&m->lk);
                return 0;
            }
            void *backing_ptr = NULL;
            if (can_zc) {
                backing_ptr = out_f16;
            } else {
                const size_t bounce_bytes = (out_bytes < 64u) ? 64u : ((out_bytes + 63u) & ~(size_t)63u);
                if (slot->zc_bounce && slot->zc_bounce_bytes < bounce_bytes) {
                    free(slot->zc_bounce);
                    slot->zc_bounce = NULL;
                    slot->zc_bounce_bytes = 0;
                }
                if (!slot->zc_bounce) {
                    void *bp = NULL;
                    if (posix_memalign(&bp, 64u, bounce_bytes) == 0 && bp) {
                        slot->zc_bounce = bp;
                        slot->zc_bounce_bytes = bounce_bytes;
                    }
                }
                backing_ptr = slot->zc_bounce;
            }
            MLMultiArray *out_arr = nil;
            if (backing_ptr) {
                NSArray<NSNumber *> *osh = @[@(out_shape[0]), @(out_shape[1]), @(out_shape[2]), @(out_shape[3])];
                NSArray<NSNumber *> *ost = @[
                    @((NSInteger)out_shape[1] * out_shape[2] * (NSInteger)out_rs),
                    @((NSInteger)out_shape[2] * (NSInteger)out_rs),
                    @((NSInteger)out_rs), @1
                ];
                out_arr = [(MLMultiArray *)[(id<NvnAneAllocMeta>)g_cls_MLMultiArray alloc] initWithDataPointer:backing_ptr
                                                                            shape:osh
                                                                         dataType:MLMultiArrayDataTypeFloat16
                                                                          strides:ost
                                                                      deallocator:nil
                                                                            error:&e];
                if (out_arr) {
                    opts.outputBackings = @{@"y": out_arr};
                }
            }
            slot->in_ptr = in_f16;
            slot->out_ptr = out_f16;
            slot->out_backing_bytes = out_backing_bytes;
            slot->in_row_stride = in_rs;
            slot->out_row_stride = out_rs;
            slot->can_zc = can_zc;
            slot->in_packed = 0;
            memcpy(slot->in_shape, in_shape, sizeof slot->in_shape);
            memcpy(slot->out_shape, out_shape, sizeof slot->out_shape);
            slot->feat = feat;
            slot->opts = opts;
            slot->out_arr = out_arr;
            slot->last_use_seq = ++m->cache_use_seq;
            cached = slot;
        }

        NSError *e = nil;
        id<MLFeatureProvider> res = [m->model predictionFromFeatures:feat options:opts error:&e];
        if (!res && opts && opts.outputBackings.count > 0) {
            // CoreML/ANE runtimes that enforce 64-byte row alignment on outputBackings (e.g. W=240 -> 480 B)
            // may reject packed outputBackings; retry without outputBackings and unpack strided rows below.
            MLPredictionOptions *plain = [(MLPredictionOptions *)[(id<NvnAneAllocMeta>)g_cls_MLPredictionOptions alloc] init];
            e = nil;
            res = [m->model predictionFromFeatures:feat options:plain error:&e];
            if (res && cached) {
                cached->opts = plain;
                cached->out_arr = nil;
            }
        }
        if (!res && in_rs != (uint32_t)in_shape[3]) {
            // Defensive fallback if CoreML rejects strided input MLMultiArray: pack rows contiguously
            // into slot->in_bounce and cache feat_p so subsequent frames stay zero-alloc.
            used_in_zc = 0;
            const size_t n_rows = (size_t)in_shape[0] * (size_t)in_shape[1] * (size_t)in_shape[2];
            const size_t w_el = (size_t)in_shape[3];
            const size_t in_packed_bytes = n_rows * w_el * 2u;
            const size_t ib_bytes = (in_packed_bytes < 64u) ? 64u : ((in_packed_bytes + 63u) & ~(size_t)63u);
            if (cached && cached->in_bounce && cached->in_bounce_bytes < ib_bytes) {
                feat = nil;
                cached->feat = nil;
                cached->in_packed = 0;
                free(cached->in_bounce);
                cached->in_bounce = NULL;
                cached->in_bounce_bytes = 0;
            }
            if (cached && !cached->in_bounce) {
                void *ibp = NULL;
                if (posix_memalign(&ibp, 64u, ib_bytes) == 0 && ibp) {
                    cached->in_bounce = ibp;
                    cached->in_bounce_bytes = ib_bytes;
                }
            }
            void *in_tmp = (cached && cached->in_bounce) ? cached->in_bounce : NULL;
            if (in_tmp) {
                const uint16_t *isrc = (const uint16_t *)in_f16;
                uint16_t *idst = (uint16_t *)in_tmp;
                for (size_t r = 0; r < n_rows; r++) {
                    memcpy(idst + r * w_el, isrc + r * (size_t)in_rs, w_el * 2u);
                }
                NSArray<NSNumber *> *ish = @[@(in_shape[0]), @(in_shape[1]), @(in_shape[2]), @(in_shape[3])];
                NSArray<NSNumber *> *ist_p = @[
                    @((NSInteger)in_shape[1] * in_shape[2] * in_shape[3]),
                    @((NSInteger)in_shape[2] * in_shape[3]),
                    @(in_shape[3]), @1
                ];
                e = nil;
                MLMultiArray *in_p = [(MLMultiArray *)[(id<NvnAneAllocMeta>)g_cls_MLMultiArray alloc] initWithDataPointer:in_tmp
                                                                       shape:ish
                                                                    dataType:MLMultiArrayDataTypeFloat16
                                                                     strides:ist_p
                                                                 deallocator:nil
                                                                       error:&e];
                MLDictionaryFeatureProvider *feat_p = in_p
                    ? [(MLDictionaryFeatureProvider *)[(id<NvnAneAllocMeta>)g_cls_MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"x": in_p} error:&e]
                    : nil;
                if (feat_p) {
                    e = nil;
                    res = [m->model predictionFromFeatures:feat_p options:opts error:&e];
                    if (!res && opts && opts.outputBackings.count > 0) {
                        MLPredictionOptions *plain = [(MLPredictionOptions *)[(id<NvnAneAllocMeta>)g_cls_MLPredictionOptions alloc] init];
                        e = nil;
                        res = [m->model predictionFromFeatures:feat_p options:plain error:&e];
                        if (res && cached) {
                            cached->opts = plain;
                            cached->out_arr = nil;
                        }
                    }
                    if (res && cached) {
                        cached->feat = feat_p;
                        cached->in_packed = 1;
                    }
                }
            }
        }
        if (!res) {
            os_unfair_lock_unlock(&m->lk);
            return 0;
        }
        MLMultiArray *y = [res featureValueForName:@"y"].multiArrayValue;
        if (!y || y.dataType != MLMultiArrayDataTypeFloat16) {
            os_unfair_lock_unlock(&m->lk);
            return 0;
        }
        __block int zc = 0;
        __block int copied = 0;
        if (cached && cached->out_arr && y == cached->out_arr) {
            if (can_zc) {
                zc = 1;
                copied = 1;
            } else if (cached->zc_bounce && cached->zc_bounce_bytes >= out_bytes) {
                memcpy(out_f16, cached->zc_bounce, out_bytes);
                zc = 0;
                copied = 1;
            }
        }
        if (!copied) {
            NSArray<NSNumber *> *yst = y.strides;
            const NSInteger n0 = (NSInteger)out_shape[0];
            const NSInteger n1 = (NSInteger)out_shape[1];
            const NSInteger n2 = (NSInteger)out_shape[2];
            const NSInteger n3 = (NSInteger)out_shape[3];
            const NSInteger dst_rs = (NSInteger)out_rs;
            const NSInteger p3 = 1;
            const NSInteger p2 = dst_rs;
            const NSInteger p1 = n2 * p2;
            const NSInteger p0 = n1 * p1;
            const NSInteger s0 = (yst.count >= 4) ? yst[0].integerValue : (n1 * n2 * n3);
            const NSInteger s1 = (yst.count >= 4) ? yst[1].integerValue : (n2 * n3);
            const NSInteger s2 = (yst.count >= 4) ? yst[2].integerValue : n3;
            const NSInteger s3 = (yst.count >= 4) ? yst[3].integerValue : 1;
            const int packed = (s0 == p0 && s1 == p1 && s2 == p2 && s3 == p3);
            const size_t nbytes = (size_t)p0 * 2u;
            [y getBytesWithHandler:^(const void *bytes, NSInteger size) {
                if (!bytes || size <= 0) return;
                if (bytes == out_f16 && packed) {
                    zc = 1;
                    copied = 1;
                } else if (packed) {
                    if ((size_t)size >= nbytes) {
                        memcpy(out_f16, bytes, nbytes);
                        copied = 1;
                    }
                } else if (s0 >= 0 && s1 >= 0 && s2 >= 0 && s3 >= 1) {
                    const size_t max_el = (size_t)(n0 - 1) * (size_t)s0 +
                                          (size_t)(n1 - 1) * (size_t)s1 +
                                          (size_t)(n2 - 1) * (size_t)s2 +
                                          (size_t)(n3 - 1) * (size_t)s3 + 1u;
                    if (max_el * 2u <= (size_t)size) {
                        const uint16_t *src = (const uint16_t *)bytes;
                        uint16_t *dst = (uint16_t *)out_f16;
                        if (s3 == 1) {
                            const size_t row_bytes = (size_t)n3 * 2u;
                            for (NSInteger b = 0; b < n0; b++) {
                                for (NSInteger c = 0; c < n1; c++) {
                                    for (NSInteger h = 0; h < n2; h++) {
                                        const uint16_t *sr = src + (size_t)b * (size_t)s0 + (size_t)c * (size_t)s1 + (size_t)h * (size_t)s2;
                                        uint16_t *dr = dst + ((size_t)b * (size_t)n1 + (size_t)c) * (size_t)n2 * (size_t)dst_rs + (size_t)h * (size_t)dst_rs;
                                        memmove(dr, sr, row_bytes);
                                    }
                                }
                            }
                        } else {
                            for (NSInteger b = 0; b < n0; b++) {
                                for (NSInteger c = 0; c < n1; c++) {
                                    for (NSInteger h = 0; h < n2; h++) {
                                        uint16_t *dr = dst + ((size_t)b * (size_t)n1 + (size_t)c) * (size_t)n2 * (size_t)dst_rs + (size_t)h * (size_t)dst_rs;
                                        const size_t base = (size_t)b * (size_t)s0 + (size_t)c * (size_t)s1 + (size_t)h * (size_t)s2;
                                        for (NSInteger w = 0; w < n3; w++) {
                                            dr[w] = src[base + (size_t)w * (size_t)s3];
                                        }
                                    }
                                }
                            }
                        }
                        copied = 1;
                    }
                }
            }];
        }
        if (copied) {
            atomic_fetch_add_explicit(&m->eval_count, 1u, memory_order_relaxed);
            if (used_in_zc) atomic_fetch_add_explicit(&m->in_zc_hits, 1u, memory_order_relaxed);
            if (zc) atomic_fetch_add_explicit(&m->out_zc_hits, 1u, memory_order_relaxed);
        }
        os_unfair_lock_unlock(&m->lk);
        if (!copied) return 0;
        if (out_was_zc) *out_was_zc = zc;
        return 1;
    }
}

int nvn_ane_eval_f16_strided(nvn_ane_model_t *m,
                             const void *in_f16,
                             const uint32_t in_shape[4],
                             uint32_t in_row_stride,
                             void *out_f16,
                             const uint32_t out_shape[4],
                             uint32_t out_row_stride,
                             size_t out_backing_bytes,
                             int *out_zero_copy) {
    if (out_zero_copy) *out_zero_copy = 0;
    if (!in_shape || !out_shape) return 0;
    int ish[4], osh[4];
    for (int i = 0; i < 4; i++) {
        if (in_shape[i] == 0u || in_shape[i] > (uint32_t)INT32_MAX ||
            out_shape[i] == 0u || out_shape[i] > (uint32_t)INT32_MAX) {
            return 0;
        }
        ish[i] = (int)in_shape[i];
        osh[i] = (int)out_shape[i];
    }
    return ane_eval_f16_impl(m, in_f16, ish, in_row_stride, out_f16, osh, out_row_stride, out_backing_bytes, out_zero_copy);
}

int nvn_ane_eval_f16_zero_copy(nvn_ane_model_t *m,
                               const void *in_f16,
                               const int in_shape[4],
                               void *out_f16,
                               const int out_shape[4],
                               int *out_was_zc) {
    if (!in_shape || !out_shape || in_shape[3] <= 0 ||
        out_shape[0] <= 0 || out_shape[1] <= 0 || out_shape[2] <= 0 || out_shape[3] <= 0) {
        if (out_was_zc) *out_was_zc = 0;
        return 0;
    }
    const size_t out_bytes = (size_t)out_shape[0] * (size_t)out_shape[1] *
                             (size_t)out_shape[2] * (size_t)out_shape[3] * 2u;
    return ane_eval_f16_impl(m, in_f16, in_shape, (uint32_t)in_shape[3],
                             out_f16, out_shape, (uint32_t)out_shape[3], out_bytes, out_was_zc);
}

int nvn_ane_eval_f16_aligned(nvn_ane_model_t *m,
                             const void *in_f16,
                             const int in_shape[4],
                             void *out_f16,
                             const int out_shape[4],
                             size_t out_backing_bytes) {
    if (!in_shape || !out_shape || in_shape[3] <= 0 || out_shape[3] <= 0) return 0;
    return ane_eval_f16_impl(m, in_f16, in_shape, (uint32_t)in_shape[3],
                             out_f16, out_shape, (uint32_t)out_shape[3], out_backing_bytes, NULL);
}

int nvn_ane_eval_f16(nvn_ane_model_t *m,
                     const void *in_f16,
                     const int in_shape[4],
                     void *out_f16,
                     const int out_shape[4]) {
    if (!in_shape || !out_shape || in_shape[3] <= 0 ||
        out_shape[0] <= 0 || out_shape[1] <= 0 || out_shape[2] <= 0 || out_shape[3] <= 0)
        return 0;
    const size_t out_bytes = (size_t)out_shape[0] * (size_t)out_shape[1] *
                             (size_t)out_shape[2] * (size_t)out_shape[3] * 2u;
    return nvn_ane_eval_f16_aligned(m, in_f16, in_shape, out_f16, out_shape, out_bytes);
}

void nvn_ane_clear_cache(nvn_ane_model_t *m) {
    if (!m) return;
    @autoreleasepool {
        os_unfair_lock_lock(&m->lk);
        for (int i = 0; i < NVN_ANE_SLOT_CACHE; i++) {
            m->cache[i].in_ptr = NULL;
            m->cache[i].out_ptr = NULL;
            m->cache[i].out_backing_bytes = 0;
            m->cache[i].in_row_stride = 0;
            m->cache[i].out_row_stride = 0;
            m->cache[i].can_zc = 0;
            m->cache[i].in_packed = 0;
            memset(m->cache[i].in_shape, 0, sizeof m->cache[i].in_shape);
            memset(m->cache[i].out_shape, 0, sizeof m->cache[i].out_shape);
            m->cache[i].feat = nil;
            m->cache[i].opts = nil;
            m->cache[i].out_arr = nil;
            free(m->cache[i].in_bounce);
            m->cache[i].in_bounce = NULL;
            m->cache[i].in_bounce_bytes = 0;
            free(m->cache[i].zc_bounce);
            m->cache[i].zc_bounce = NULL;
            m->cache[i].zc_bounce_bytes = 0;
            m->cache[i].last_use_seq = 0;
        }
        m->cache_use_seq = 0;
        os_unfair_lock_unlock(&m->lk);
    }
}

void nvn_ane_get_stats(const nvn_ane_model_t *m,
                       uint64_t *evals,
                       uint64_t *in_zc,
                       uint64_t *out_zc) {
    if (evals) *evals = m ? atomic_load_explicit(&m->eval_count, memory_order_relaxed) : 0u;
    if (in_zc) *in_zc = m ? atomic_load_explicit(&m->in_zc_hits, memory_order_relaxed) : 0u;
    if (out_zc) *out_zc = m ? atomic_load_explicit(&m->out_zc_hits, memory_order_relaxed) : 0u;
}

void nvn_ane_free(nvn_ane_model_t *m) {
    if (!m) return;
    @autoreleasepool {
        os_unfair_lock_lock(&m->lk);
        for (int i = 0; i < NVN_ANE_SLOT_CACHE; i++) {
            m->cache[i].feat = nil;
            m->cache[i].opts = nil;
            m->cache[i].out_arr = nil;
            free(m->cache[i].in_bounce);
            m->cache[i].in_bounce = NULL;
            m->cache[i].in_bounce_bytes = 0;
            free(m->cache[i].zc_bounce);
            m->cache[i].zc_bounce = NULL;
            m->cache[i].zc_bounce_bytes = 0;
        }
        NSURL *temp_url = m->temp_url;
        m->temp_url = nil;
        m->model = nil;
        os_unfair_lock_unlock(&m->lk);
        if (temp_url) [[NSFileManager defaultManager] removeItemAtURL:temp_url error:nil];
        free(m);
    }
}
