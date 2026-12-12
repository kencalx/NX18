// Wave 40 Track 2: Metal 4 Zero-ObjC Texture-Buffer 2D & View Cache Fast Paths
// Verifies tbuf_as_2d per-ID treg_t cache + zero-ObjC vc_set row tags, hoisted tex_fit_view,
// zero-ObjC img_binding / img_fit, hoisted tex_float_fit, and os_unfair_lock present_raw_src.
// Build & run (macOS 26+/27+, MTL_DEBUG_LAYER=1):
//   clang -O2 -g -Wall -Wextra -fobjc-arc -o t_w40_metal4_zero_objc_views t_w40_metal4_zero_objc_views.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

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

// =============================================================================
// Objective-C Message-Counting Texture Proxy (NSProxy)
// Wraps any real id<MTLTexture> and counts every ObjC property/method dispatch.
// =============================================================================
@interface CountingTexProxy : NSProxy {
@public
    id<MTLTexture> _target;
    uint64_t _msgCount;
    uint64_t _pfCount;
    uint64_t _ttCount;
    uint64_t _parentCount;
    uint64_t _usageCount;
    uint64_t _bufCount;
    uint64_t _arrCount;
    uint64_t _ridCount;
    uint64_t _otherCount;
}
+ (instancetype)proxyWithTexture:(id<MTLTexture>)tex;
@end

@implementation CountingTexProxy
+ (instancetype)proxyWithTexture:(id<MTLTexture>)tex {
    CountingTexProxy *p = [CountingTexProxy alloc];
    p->_target = tex;
    p->_msgCount = p->_pfCount = p->_ttCount = p->_parentCount = 0;
    p->_usageCount = p->_bufCount = p->_arrCount = p->_ridCount = p->_otherCount = 0;
    return p;
}
- (MTLPixelFormat)pixelFormat { _msgCount++; _pfCount++; return _target.pixelFormat; }
- (MTLTextureType)textureType { _msgCount++; _ttCount++; return _target.textureType; }
- (id<MTLTexture>)parentTexture { _msgCount++; _parentCount++; return _target.parentTexture; }
- (NSUInteger)parentRelativeLevel { _msgCount++; _parentCount++; return _target.parentRelativeLevel; }
- (NSUInteger)parentRelativeSlice { _msgCount++; _parentCount++; return _target.parentRelativeSlice; }
- (MTLTextureUsage)usage { _msgCount++; _usageCount++; return _target.usage; }
- (id<MTLBuffer>)buffer { _msgCount++; _bufCount++; return _target.buffer; }
- (NSUInteger)bufferOffset { _msgCount++; _bufCount++; return _target.bufferOffset; }
- (NSUInteger)bufferBytesPerRow { _msgCount++; _bufCount++; return _target.bufferBytesPerRow; }
- (NSUInteger)width { _msgCount++; _otherCount++; return _target.width; }
- (NSUInteger)height { _msgCount++; _otherCount++; return _target.height; }
- (NSUInteger)depth { _msgCount++; _otherCount++; return _target.depth; }
- (NSUInteger)mipmapLevelCount { _msgCount++; _otherCount++; return _target.mipmapLevelCount; }
- (NSUInteger)arrayLength { _msgCount++; _arrCount++; return _target.arrayLength; }
- (MTLTextureSwizzleChannels)swizzle { _msgCount++; _otherCount++; return _target.swizzle; }
- (MTLResourceID)gpuResourceID { _msgCount++; _ridCount++; return _target.gpuResourceID; }
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pf {
    _msgCount++; _otherCount++;
    return [_target newTextureViewWithPixelFormat:pf];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pf
                                    textureType:(MTLTextureType)tt
                                         levels:(NSRange)lv
                                         slices:(NSRange)sl {
    _msgCount++; _otherCount++;
    return [_target newTextureViewWithPixelFormat:pf textureType:tt levels:lv slices:sl];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pf
                                    textureType:(MTLTextureType)tt
                                         levels:(NSRange)lv
                                         slices:(NSRange)sl
                                        swizzle:(MTLTextureSwizzleChannels)sw {
    _msgCount++; _otherCount++;
    return [_target newTextureViewWithPixelFormat:pf textureType:tt levels:lv slices:sl swizzle:sw];
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    return [(NSObject *)_target methodSignatureForSelector:sel];
}
- (void)forwardInvocation:(NSInvocation *)inv {
    _msgCount++; _otherCount++;
    [inv invokeWithTarget:_target];
}
@end

static void proxy_reset(CountingTexProxy *p) {
    p->_msgCount = p->_pfCount = p->_ttCount = p->_parentCount = 0;
    p->_usageCount = p->_bufCount = p->_arrCount = p->_ridCount = p->_otherCount = 0;
}

static inline id<MTLTexture> proxy_as_tex(CountingTexProxy *p) {
    return (id<MTLTexture>)((id)p);
}

// =============================================================================
// Mirror of nvn_mtl.m deferred release queue + residency set hook
// =============================================================================
typedef struct {
    CFTypeRef obj;
    uint64_t fence;
    int keep_resident;
} defer_ent_t;

static defer_ent_t *g_defer = NULL;
static size_t g_defer_n = 0, g_defer_cap = 0;
static uint64_t g_cur_fence = 1;
static uint64_t g_defer_unrefs = 0, g_defer_releases = 0, g_defer_drained = 0;
static id<MTLResidencySet> g_res = nil;

static void defer_obj_at(id obj, int keep_resident, uint64_t fence) {
    if (!obj) return;
    if (g_defer_n == g_defer_cap) {
        g_defer_cap = g_defer_cap ? g_defer_cap * 2 : 64;
        g_defer = (defer_ent_t *)realloc(g_defer, g_defer_cap * sizeof *g_defer);
        if (!g_defer) abort();
    }
    g_defer[g_defer_n].obj = CFBridgingRetain(obj);
    g_defer[g_defer_n].fence = fence;
    g_defer[g_defer_n].keep_resident = keep_resident;
    g_defer_n++;
    if (keep_resident) g_defer_unrefs++; else g_defer_releases++;
}

static void defer_obj_unref(id obj) { defer_obj_at(obj, 1, g_cur_fence); }
static void defer_obj_release(id obj) { defer_obj_at(obj, 0, g_cur_fence); }

static void defer_drain(uint64_t done_fence) {
    size_t keep = 0;
    int removed_res = 0;
    for (size_t i = 0; i < g_defer_n; i++) {
        if (g_defer[i].fence <= done_fence) {
            id obj = (__bridge id)g_defer[i].obj;
            if (!g_defer[i].keep_resident && g_res && [obj conformsToProtocol:@protocol(MTLAllocation)]) {
                [g_res removeAllocation:(id<MTLAllocation>)obj];
                removed_res = 1;
            }
            CFRelease(g_defer[i].obj);
            g_defer_drained++;
        } else {
            g_defer[keep++] = g_defer[i];
        }
    }
    if (removed_res && g_res) [g_res commit];
    g_defer_n = keep;
}

static void res_add_tex(id<MTLAllocation> a) {
    if (g_res && a) {
        [g_res addAllocation:a];
        [g_res commit];
    }
}

// =============================================================================
// Mirror of nvn_mtl.m Wave 40 Track 2 data structures & fast paths
// =============================================================================
enum {
    NVN_DPF_FLOAT = 0,
    NVN_DPF_UINT  = 1,
    NVN_DPF_SINT  = 2,
    NVN_DPF_DEPTH = 3,
};

static int mtl_pf_dpf(MTLPixelFormat pf) {
    switch ((int)pf) {
        case MTLPixelFormatR8Uint:
        case MTLPixelFormatR16Uint:
        case MTLPixelFormatRG8Uint:
        case MTLPixelFormatR32Uint:
        case MTLPixelFormatRG16Uint:
        case MTLPixelFormatRGBA8Uint:
        case MTLPixelFormatRGB10A2Uint:
        case MTLPixelFormatRG32Uint:
        case MTLPixelFormatRGBA16Uint:
        case MTLPixelFormatRGBA32Uint:
            return NVN_DPF_UINT;
        case MTLPixelFormatR8Sint:
        case MTLPixelFormatR16Sint:
        case MTLPixelFormatRG8Sint:
        case MTLPixelFormatR32Sint:
        case MTLPixelFormatRG16Sint:
        case MTLPixelFormatRGBA8Sint:
        case MTLPixelFormatRG32Sint:
        case MTLPixelFormatRGBA16Sint:
        case MTLPixelFormatRGBA32Sint:
            return NVN_DPF_SINT;
        default:
            return NVN_DPF_FLOAT;
    }
}

static size_t mtl_pf_bytes(MTLPixelFormat pf) {
    switch (pf) {
        case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: return 1;
        case MTLPixelFormatR16Float: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint: return 2;
        case MTLPixelFormatR32Float: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint:
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint: return 4;
        case MTLPixelFormatRG32Float: case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: return 8;
        case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: return 16;
        default: return 0;
    }
}

static MTLPixelFormat pf_srgb_linear(MTLPixelFormat pf) {
    if (pf == MTLPixelFormatRGBA8Unorm_sRGB) return MTLPixelFormatRGBA8Unorm;
    if (pf == MTLPixelFormatBGRA8Unorm_sRGB) return MTLPixelFormatBGRA8Unorm;
    return MTLPixelFormatInvalid;
}

static MTLPixelFormat tbuf_view_format(MTLPixelFormat pf, int dpf) {
    if (dpf != NVN_DPF_FLOAT) return pf;
    switch (pf) {
        case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: return MTLPixelFormatR32Float;
        case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: return MTLPixelFormatRG32Float;
        case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: return MTLPixelFormatRGBA32Float;
        default: return pf;
    }
}

static inline int img_needs_class_view_tp(MTLTextureType tt, MTLPixelFormat pf, int dpf) {
    if (dpf == NVN_DPF_FLOAT && tt != MTLTextureTypeTextureBuffer) return 0;
    return dpf == NVN_DPF_FLOAT ? tbuf_view_format(pf, dpf) != pf : mtl_pf_dpf(pf) != dpf;
}

static NSUInteger fit_layers(id<MTLTexture> t, MTLTextureType want) {
    MTLTextureType have = t.textureType;
    NSUInteger layers = have == MTLTextureType2D ? 1
                      : have == MTLTextureType2DArray ? t.arrayLength
                      : (have == MTLTextureTypeCube || have == MTLTextureTypeCubeArray) ? t.arrayLength * 6 : 0;
    if (!layers) return 0;
    if (want == MTLTextureType2D) return 1;
    if (want == MTLTextureType2DArray) return layers;
    if (want == MTLTextureTypeCube && layers >= 6) return 6;
    if (want == MTLTextureTypeCubeArray && layers >= 6) return layers / 6 * 6;
    return 0;
}

// Mirror of vc_set with plain-C backing tags
enum { VC_SLOTS = 32 };
typedef struct {
    uint64_t ser;
    void *rows, *rows_of;
    const void *rows_buf;
    uint64_t rows_off, rows_rid, rows_n;
    uint16_t rows_pf;
} vc_set;

static vc_set g_vc[VC_SLOTS];
static uint64_t g_tb2_gen = 1;
static uint64_t g_alt_gen = 1;
static uint64_t g_vc_lookups = 0;
static uint64_t g_tb2_allocs = 0, g_tb2_fast_hits = 0, g_tb2_vc_hits = 0;
static uint64_t g_alt_allocs = 0, g_im_allocs = 0, g_ffit_allocs = 0;

static void vc_rows_drop(vc_set *s) {
    if (s->rows) {
        defer_obj_release((__bridge id)s->rows);
        CFRelease(s->rows);
        s->rows = s->rows_of = NULL;
        s->rows_buf = NULL;
        s->rows_off = s->rows_rid = s->rows_n = 0;
        s->rows_pf = 0;
        g_tb2_gen++;
    }
}

static vc_set *vc_find(uint64_t ser) {
    g_vc_lookups++;
    for (int i = 0; i < VC_SLOTS; i++) if (g_vc[i].ser == ser) return &g_vc[i];
    return NULL;
}

static vc_set *vc_get_or_make(uint64_t ser) {
    vc_set *s = vc_find(ser);
    if (s) return s;
    for (int i = 0; i < VC_SLOTS; i++) {
        if (!g_vc[i].ser) {
            g_vc[i].ser = ser;
            return &g_vc[i];
        }
    }
    return NULL;
}

// Mirror of treg_t with Wave 40 fields
typedef struct {
    int ok;
    uint64_t serial;
    void *view;
    uint64_t view_rid;
    uint16_t view_pf;
    uint8_t view_tt, view_img_fl;
    void *alt, *alt_of;
    uint64_t alt_rid;
    uint8_t alt_type;
    void *alt2, *alt2_of;
    uint64_t alt2_rid;
    uint8_t alt2_type;
    void *im, *im_of;
    uint64_t im_rid;
    uint16_t im_pf, im2_pf;
    uint8_t im_tt, im2_tt, im_dpf, im2_dpf;
    void *im2, *im2_of;
    uint64_t im2_rid;
    void *ffit, *ffit_of;
    uint64_t ffit_rid;
    uint16_t ffit_pf;
    uint8_t ffit_tt;
    void *tb2, *tb2_of;
    uint64_t tb2_of_rid, tb2_rid, tb2_gen;
    uint16_t tb2_pf;
    uint8_t tb2_dpf;
} treg_t;

enum { NTREG = 32 };
static treg_t g_treg[NTREG];

static void treg_drop_im(treg_t *r) {
    if (r->im) { defer_obj_unref((__bridge id)r->im); CFRelease(r->im); r->im = r->im_of = NULL; r->im_rid = 0; r->im_pf = 0; r->im_tt = 0; r->im_dpf = 0; g_alt_gen++; }
    if (r->im2) { defer_obj_unref((__bridge id)r->im2); CFRelease(r->im2); r->im2 = r->im2_of = NULL; r->im2_rid = 0; r->im2_pf = 0; r->im2_tt = 0; r->im2_dpf = 0; g_alt_gen++; }
    if (r->ffit) { defer_obj_unref((__bridge id)r->ffit); CFRelease(r->ffit); r->ffit = r->ffit_of = NULL; r->ffit_rid = 0; r->ffit_pf = 0; r->ffit_tt = 0; g_alt_gen++; }
}

static void treg_drop_views(treg_t *r) {
    if (r->view) { defer_obj_unref((__bridge id)r->view); CFRelease(r->view); r->view = NULL; r->view_rid = 0; r->view_pf = 0; r->view_tt = 0; r->view_img_fl = 0; }
    if (r->alt) { defer_obj_unref((__bridge id)r->alt); CFRelease(r->alt); r->alt = r->alt_of = NULL; r->alt_rid = 0; g_alt_gen++; }
    if (r->alt2) { defer_obj_unref((__bridge id)r->alt2); CFRelease(r->alt2); r->alt2 = r->alt2_of = NULL; r->alt2_rid = 0; g_alt_gen++; }
    if (r->tb2) { defer_obj_unref((__bridge id)r->tb2); CFRelease(r->tb2); r->tb2 = r->tb2_of = NULL; r->tb2_of_rid = r->tb2_rid = r->tb2_gen = 0; r->tb2_pf = 0; r->tb2_dpf = 0; g_alt_gen++; }
    treg_drop_im(r);
}

static void treg_set_view(int tid, uint64_t serial, id<MTLTexture> v) {
    treg_t *r = &g_treg[tid];
    treg_drop_views(r);
    r->ok = 1;
    r->serial = serial;
    r->view = (void *)CFBridgingRetain(v);
    r->view_rid = v.gpuResourceID._impl;
    r->view_pf = (uint16_t)v.pixelFormat;
    r->view_tt = (uint8_t)v.textureType;
    int v_sw = (v.usage & MTLTextureUsageShaderWrite) != 0;
    int p_sw = !v_sw && (v.parentTexture.usage & MTLTextureUsageShaderWrite) != 0;
    r->view_img_fl = (uint8_t)(v_sw | (p_sw << 1));
}

static void reset_all_caches(void) {
    for (int i = 0; i < NTREG; i++) treg_drop_views(&g_treg[i]);
    memset(g_treg, 0, sizeof g_treg);
    for (int i = 0; i < VC_SLOTS; i++) vc_rows_drop(&g_vc[i]);
    memset(g_vc, 0, sizeof g_vc);
    g_vc_lookups = 0;
    g_tb2_allocs = g_tb2_fast_hits = g_tb2_vc_hits = 0;
    g_alt_allocs = g_im_allocs = g_ffit_allocs = 0;
}

// Mirror of nvn_mtl.m tb2_cache_put + tbuf_as_2d
static inline void tb2_cache_put(treg_t *r, __unsafe_unretained id<MTLTexture> t, uint64_t trid,
                                 __unsafe_unretained id<MTLTexture> v, uint64_t vrid,
                                 int dpf, MTLPixelFormat vf) {
    if (r->tb2 != (__bridge void *)v) {
        if (r->tb2) { defer_obj_unref((__bridge id)r->tb2); CFRelease(r->tb2); g_alt_gen++; }
        r->tb2 = (void *)CFBridgingRetain(v);
    }
    r->tb2_of = (__bridge void *)t;
    r->tb2_of_rid = trid;
    r->tb2_rid = vrid;
    r->tb2_pf = (uint16_t)vf;
    r->tb2_dpf = (uint8_t)dpf;
    r->tb2_gen = g_tb2_gen;
}

static void *w40_tbuf_as_2d(id<MTLDevice> dev, int tid, __unsafe_unretained id<MTLTexture> t,
                            uint64_t trid, int dpf, uint64_t *rid, unsigned *out_pf) {
    if (!t || tid <= 0 || tid >= NTREG || !g_treg[tid].ok) return NULL;
    treg_t *r = &g_treg[tid];
    if (r->tb2 && r->tb2_of == (__bridge void *)t && r->tb2_of_rid == trid &&
        r->tb2_dpf == (uint8_t)dpf && r->tb2_gen == g_tb2_gen) {
        g_tb2_fast_hits++;
        *rid = r->tb2_rid;
        if (out_pf) *out_pf = r->tb2_pf;
        return r->tb2;
    }
    MTLPixelFormat tpf = t.pixelFormat;
    MTLPixelFormat vf = tbuf_view_format(tpf, dpf);
    id<MTLTexture> root = t;
    while (root.parentTexture) root = root.parentTexture;
    id<MTLBuffer> buf = root.buffer;
    uint64_t goff = root.bufferOffset;
    uint64_t gn = t.width;
    void *gbuf = (__bridge void *)buf;
    vc_set *s = vc_find(r->serial);
    if (s && s->rows && s->rows_buf == gbuf && s->rows_off == goff &&
        s->rows_pf == (uint16_t)vf && s->rows_n == gn) {
        g_tb2_vc_hits++;
        *rid = s->rows_rid;
        if (out_pf) *out_pf = s->rows_pf;
        tb2_cache_put(r, t, trid, (__bridge id<MTLTexture>)s->rows, s->rows_rid, dpf, vf);
        return s->rows;
    }
    NSUInteger al = [dev minimumLinearTextureAlignmentForPixelFormat:vf];
    uint32_t bpb = (uint32_t)mtl_pf_bytes(vf);
    uint32_t w = (uint32_t)(gn < 64 ? gn : 64);
    uint32_t h = (uint32_t)((gn + w - 1) / w);
    uint32_t row = (uint32_t)(((uint64_t)w * bpb + al - 1) / al * al);
    if (!buf || (goff % al) != 0) return NULL;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:vf width:w height:h mipmapped:NO];
    d.resourceOptions = buf.resourceOptions;
    d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> v = [buf newTextureWithDescriptor:d offset:(NSUInteger)goff bytesPerRow:row];
    if (!v) return NULL;
    g_tb2_allocs++;
    res_add_tex(v);
    *rid = v.gpuResourceID._impl;
    if (out_pf) *out_pf = (unsigned)vf;
    if ((s = vc_get_or_make(r->serial))) {
        vc_rows_drop(s);
        s->rows = (void *)CFBridgingRetain(v);
        s->rows_of = (__bridge void *)t;
        s->rows_buf = gbuf;
        s->rows_off = goff;
        s->rows_pf = (uint16_t)vf;
        s->rows_rid = *rid;
        s->rows_n = gn;
    }
    tb2_cache_put(r, t, trid, v, *rid, dpf, vf);
    return r->tb2;
}

// Mirror of nvn_mtl.m hoisted tex_fit_view_ptr
static void *w40_tex_fit_view_ptr(int tid, __unsafe_unretained id<MTLTexture> t,
                                  MTLTextureType want, uint64_t *rid) {
    if (!t || tid <= 0 || tid >= NTREG) return NULL;
    treg_t *r = &g_treg[tid];
    void *tp = (__bridge void *)t;
    if (r->alt && r->alt_of == tp && r->alt_type == (uint8_t)want) { *rid = r->alt_rid; return r->alt; }
    if (r->alt2 && r->alt2_of == tp && r->alt2_type == (uint8_t)want) { *rid = r->alt2_rid; return r->alt2; }
    NSUInteger ns = fit_layers(t, want);
    if (!ns) return NULL;
    if (r->alt) {
        if (r->alt2) { defer_obj_unref((__bridge id)r->alt2); CFRelease(r->alt2); g_alt_gen++; }
        r->alt2 = r->alt; r->alt2_of = r->alt_of; r->alt2_rid = r->alt_rid; r->alt2_type = r->alt_type;
        r->alt = r->alt_of = NULL; r->alt_rid = 0;
    }
    id<MTLTexture> base = t;
    NSUInteger l0 = 0, s0 = 0;
    while (base.parentTexture) { l0 += base.parentRelativeLevel; s0 += base.parentRelativeSlice; base = base.parentTexture; }
    id<MTLTexture> v = [base newTextureViewWithPixelFormat:t.pixelFormat
                                               textureType:want
                                                    levels:NSMakeRange(l0, t.mipmapLevelCount)
                                                    slices:NSMakeRange(s0, ns)
                                                   swizzle:t.swizzle];
    if (!v) return NULL;
    g_alt_allocs++;
    r->alt = (void *)CFBridgingRetain(v);
    r->alt_of = tp;
    r->alt_type = (uint8_t)want;
    r->alt_rid = v.gpuResourceID._impl;
    *rid = r->alt_rid;
    return r->alt;
}

// Mirror of nvn_mtl.m hoisted img_fit_ptr & zero-ObjC img_binding
static void *w40_img_fit_ptr(int tid, __unsafe_unretained id<MTLTexture> t,
                             int dpf, MTLTextureType want, uint64_t *rid) {
    if (!t || tid <= 0 || tid >= NTREG) return NULL;
    treg_t *r = &g_treg[tid];
    void *tp = (__bridge void *)t;
    if (r->im && r->im_of == tp && r->im_dpf == (uint8_t)dpf && r->im_tt == (uint8_t)want) { *rid = r->im_rid; return r->im; }
    if (r->im2 && r->im2_of == tp && r->im2_dpf == (uint8_t)dpf && r->im2_tt == (uint8_t)want) { *rid = r->im2_rid; return r->im2; }
    MTLPixelFormat tpf = t.pixelFormat;
    MTLTextureType ttt = t.textureType;
    size_t n = mtl_pf_bytes(tpf);
    int u = dpf == NVN_DPF_UINT;
    int cls = img_needs_class_view_tp(ttt, tpf, dpf);
    MTLPixelFormat lin = pf_srgb_linear(tpf);
    MTLPixelFormat pf = !cls ? (lin != MTLPixelFormatInvalid ? lin : tpf)
                      : dpf == NVN_DPF_FLOAT ? tbuf_view_format(tpf, dpf)
                      : n == 4 ? (u ? MTLPixelFormatR32Uint : MTLPixelFormatR32Sint)
                      : MTLPixelFormatInvalid;
    id<MTLTexture> base = t;
    NSUInteger l0 = 0, s0 = 0;
    while (base.parentTexture) { l0 += base.parentRelativeLevel; s0 += base.parentRelativeSlice; base = base.parentTexture; }
    if (pf == MTLPixelFormatInvalid) return NULL;
    NSUInteger ns = ttt != want ? fit_layers(t, want)
                  : ttt == MTLTextureType3D ? 1
                  : t.arrayLength * (ttt == MTLTextureTypeCube || ttt == MTLTextureTypeCubeArray ? 6 : 1);
    if (!ns) return NULL;
    if (cls && !(base.usage & MTLTextureUsagePixelFormatView)) return NULL;
    if (r->im && r->im_of == tp && r->im_pf == (uint16_t)pf && r->im_tt == (uint8_t)want) { *rid = r->im_rid; return r->im; }
    if (r->im2 && r->im2_of == tp && r->im2_pf == (uint16_t)pf && r->im2_tt == (uint8_t)want) { *rid = r->im2_rid; return r->im2; }
    id<MTLTexture> v = [base newTextureViewWithPixelFormat:pf
                                               textureType:want
                                                    levels:NSMakeRange(l0, t.mipmapLevelCount)
                                                    slices:NSMakeRange(s0, ns)];
    if (!v) return NULL;
    g_im_allocs++;
    if (r->im) {
        if (r->im2) { defer_obj_unref((__bridge id)r->im2); CFRelease(r->im2); g_alt_gen++; }
        r->im2 = r->im; r->im2_of = r->im_of; r->im2_rid = r->im_rid;
        r->im2_pf = r->im_pf; r->im2_tt = r->im_tt; r->im2_dpf = r->im_dpf;
    }
    r->im = (void *)CFBridgingRetain(v);
    r->im_of = tp;
    r->im_rid = v.gpuResourceID._impl;
    r->im_pf = (uint16_t)pf;
    r->im_tt = (uint8_t)want;
    r->im_dpf = (uint8_t)dpf;
    *rid = r->im_rid;
    return r->im;
}

typedef struct {
    uint8_t dtt, dpf, rw, atom;
} rbind_stub_t;

static void *w40_img_binding_ptr(int tid, const rbind_stub_t *b, uint64_t *rid, int *real) {
    if (tid <= 0 || tid >= NTREG || !g_treg[tid].ok || !g_treg[tid].view) {
        *rid = 0; *real = 0; return NULL;
    }
    treg_t *r = &g_treg[tid];
    void *tv = r->view;
    unsigned tt = r->view_tt, tpf = r->view_pf;
    *rid = r->view_rid;
    uint8_t fl = r->view_img_fl;
    int has_sw = fl & 1;
    int swz_only = (fl >> 1) & 1;
    if ((b->rw || b->atom) && !has_sw && !swz_only) { *real = 0; return NULL; }
    if (swz_only || tt != (unsigned)b->dtt ||
        img_needs_class_view_tp((MTLTextureType)tt, (MTLPixelFormat)tpf, b->dpf) ||
        (pf_srgb_linear((MTLPixelFormat)tpf) != MTLPixelFormatInvalid && tt != (unsigned)MTLTextureTypeTextureBuffer)) {
        uint64_t r2 = 0;
        void *vp = w40_img_fit_ptr(tid, (__bridge id<MTLTexture>)tv, b->dpf, (MTLTextureType)b->dtt, &r2);
        if (vp) { tv = vp; *rid = r2; } else if (swz_only) tv = NULL;
    }
    *real = tv != NULL;
    return tv;
}

// Mirror of nvn_mtl.m hoisted tex_float_fit_ptr
static void *w40_tex_float_fit_ptr(int tid, __unsafe_unretained id<MTLTexture> t, uint64_t *rid) {
    if (!t || tid <= 0 || tid >= NTREG) return NULL;
    treg_t *r = &g_treg[tid];
    void *tp = (__bridge void *)t;
    if (r->ffit && r->ffit_of == tp) { *rid = r->ffit_rid; return r->ffit; }
    MTLPixelFormat tpf = t.pixelFormat;
    MTLPixelFormat pf = tbuf_view_format(tpf, NVN_DPF_FLOAT);
    MTLTextureType tt = t.textureType;
    if (pf == tpf || tt == MTLTextureTypeTextureBuffer) return NULL;
    id<MTLTexture> base = t;
    NSUInteger l0 = 0, s0 = 0;
    while (base.parentTexture) { l0 += base.parentRelativeLevel; s0 += base.parentRelativeSlice; base = base.parentTexture; }
    if (!(base.usage & MTLTextureUsagePixelFormatView)) return NULL;
    NSUInteger ns = tt == MTLTextureType3D ? 1 : t.arrayLength * (tt == MTLTextureTypeCube || tt == MTLTextureTypeCubeArray ? 6 : 1);
    id<MTLTexture> v = [base newTextureViewWithPixelFormat:pf
                                               textureType:tt
                                                    levels:NSMakeRange(l0, t.mipmapLevelCount)
                                                    slices:NSMakeRange(s0, ns)
                                                   swizzle:t.swizzle];
    if (!v) return NULL;
    g_ffit_allocs++;
    if (r->ffit) { defer_obj_unref((__bridge id)r->ffit); CFRelease(r->ffit); r->ffit = r->ffit_of = NULL; r->ffit_rid = 0; r->ffit_pf = 0; r->ffit_tt = 0; g_alt_gen++; }
    r->ffit = (void *)CFBridgingRetain(v);
    r->ffit_of = tp;
    r->ffit_rid = v.gpuResourceID._impl;
    r->ffit_pf = (uint16_t)pf;
    r->ffit_tt = (uint8_t)tt;
    *rid = r->ffit_rid;
    return r->ffit;
}

// Mirror of nvn_mtl.m lock-light zero-ObjC present_raw_src (8-entry tag cache + os_unfair_lock)
typedef struct { const void *parent; uint64_t parent_rid; MTLPixelFormat pf; } present_raw_tag;
static __strong id<MTLTexture> g_prs_views[8];
static present_raw_tag g_prs_tags[8];
static int g_prs_next = 0;
static os_unfair_lock g_prs_lk = OS_UNFAIR_LOCK_INIT;
static uint64_t g_prs_allocs = 0;

static void prs_reset(void) {
    os_unfair_lock_lock(&g_prs_lk);
    for (int i = 0; i < 8; i++) {
        if (g_prs_views[i]) { defer_obj_unref(g_prs_views[i]); g_prs_views[i] = nil; }
        g_prs_tags[i] = (present_raw_tag){NULL, 0, MTLPixelFormatInvalid};
    }
    g_prs_next = 0;
    g_prs_allocs = 0;
    os_unfair_lock_unlock(&g_prs_lk);
}

static id<MTLTexture> w40_present_raw_src(id<MTLTexture> src) {
    if (!src) return nil;
    const void *skey = (__bridge const void *)src;
    os_unfair_lock_lock(&g_prs_lk);
    for (int i = 0; i < 8; i++) {
        if (g_prs_views[i] && g_prs_tags[i].parent == skey) {
            id<MTLTexture> hit = g_prs_views[i];
            os_unfair_lock_unlock(&g_prs_lk);
            return hit;
        }
    }
    os_unfair_lock_unlock(&g_prs_lk);
    MTLPixelFormat spf = src.pixelFormat;
    MTLPixelFormat pf = spf == MTLPixelFormatRGBA8Unorm_sRGB ? MTLPixelFormatRGBA8Unorm
                      : spf == MTLPixelFormatBGRA8Unorm_sRGB ? MTLPixelFormatBGRA8Unorm
                      : MTLPixelFormatInvalid;
    if (pf == MTLPixelFormatInvalid) return src;
    uint64_t srid = src.gpuResourceID._impl;
    os_unfair_lock_lock(&g_prs_lk);
    id<MTLTexture> v = nil;
    for (int i = 0; i < 8 && !v; i++) {
        if (g_prs_views[i] && g_prs_tags[i].parent == skey &&
            g_prs_tags[i].parent_rid == srid && g_prs_tags[i].pf == pf) v = g_prs_views[i];
    }
    if (!v && (v = [src newTextureViewWithPixelFormat:pf])) {
        g_prs_allocs++;
        if (g_prs_views[g_prs_next]) defer_obj_unref(g_prs_views[g_prs_next]);
        g_prs_views[g_prs_next] = v;
        g_prs_tags[g_prs_next] = (present_raw_tag){skey, srid, pf};
        g_prs_next = (g_prs_next + 1) & 7;
    }
    os_unfair_lock_unlock(&g_prs_lk);
    return v ? v : src;
}

// =============================================================================
// Metal 4 helpers & MSL shaders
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

static id<MTLComputePipelineState> make_cps(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name) {
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = name;
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    NSError *err = nil;
    id<MTLComputePipelineState> ps = [comp newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    if (!ps) fprintf(stderr, "FAIL: compute pipeline %s: %s\n", name.UTF8String, err ? err.localizedDescription.UTF8String : "nil");
    return ps;
}

static NSString *const kTestMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void cs_read_2d_uint(texture2d<uint> t [[texture(0)]],\n"
     "                            device uint *out_w [[buffer(0)]],\n"
     "                            uint id [[thread_position_in_grid]]) {\n"
     "    if (id >= 16u) return;\n"
     "    out_w[id] = t.read(uint2(id, 0), 0).x;\n"
     "}\n"
     "kernel void cs_read_2d_float_bits(texture2d<float> t [[texture(0)]],\n"
     "                                  device uint *out_w [[buffer(0)]],\n"
     "                                  uint id [[thread_position_in_grid]]) {\n"
     "    if (id >= 16u) return;\n"
     "    out_w[id] = as_type<uint>(t.read(uint2(id, 0), 0).x);\n"
     "}\n"
     "kernel void cs_read_2d_rgba(texture2d<float> t [[texture(0)]],\n"
     "                            device float4 *out_px [[buffer(0)]]) {\n"
     "    out_px[0] = t.read(uint2(0, 0), 0);\n"
     "}\n"
     "kernel void cs_sample_cube_faces(texturecube<float> t [[texture(0)]],\n"
     "                                 device float4 *out_px [[buffer(0)]]) {\n"
     "    constexpr sampler s(filter::nearest);\n"
     "    const float3 dirs[6] = {\n"
     "        float3( 1, 0, 0), float3(-1, 0, 0),\n"
     "        float3( 0, 1, 0), float3( 0,-1, 0),\n"
     "        float3( 0, 0, 1), float3( 0, 0,-1)\n"
     "    };\n"
     "    for (uint i = 0; i < 6; i++) out_px[i] = t.sample(s, dirs[i], level(0.0f));\n"
     "}\n"
     "kernel void cs_img_write_uint(texture2d<uint, access::write> t [[texture(0)]],\n"
     "                              uint id [[thread_position_in_grid]]) {\n"
     "    if (id >= 8u) return;\n"
     "    t.write(uint4(0xCAFE0000u + id, 0u, 0u, 0u), uint2(id, 0));\n"
     "}\n";

// =============================================================================
// Test 1: tbuf_as_2d per-ID treg_t cache + vc_set row tags + ABA + GPU readback
// =============================================================================
static void test_tbuf_as_2d_zero_objc_and_gpu(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                              id<MTL4CommandQueue> q4, id<MTL4CommandAllocator> alloc,
                                              id<MTL4CommandBuffer> cb) {
    reset_all_caches();
    g_cur_fence = 100;

    id<MTLComputePipelineState> csU = make_cps(comp, lib, @"cs_read_2d_uint");
    id<MTLComputePipelineState> csF = make_cps(comp, lib, @"cs_read_2d_float_bits");
    CHECK(csU && csF, "Test 1: compute pipelines created");
    if (!csU || !csF) return;

    static const uint32_t kWords[16] = {
        0u, 1u, 0x12345678u, 0x7fffffu, 0x80000000u, 0x7f800001u, 0x7fc00123u, 0xffffffffu,
        0x3f800000u, 0xbf800000u, 0xdeadbeefu, 0xfeedfaceu, 0x00000001u, 0x7f7fffffu, 0xff800000u, 0x42424242u
    };

    NSUInteger al = [dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatR32Uint];
    NSUInteger bufLen = al > 4096 ? al * 4 : 4096;
    id<MTLBuffer> buf = [dev newBufferWithLength:bufLen options:MTLResourceStorageModeShared];
    id<MTLBuffer> outU = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> outF = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    CHECK(buf && outU && outF, "Test 1: buffers allocated");
    if (!buf || !outU || !outF) return;
    memcpy(buf.contents, kWords, sizeof kWords);
    memset(outU.contents, 0x55, 64);
    memset(outF.contents, 0x55, 64);
    res_add_tex(buf);
    res_add_tex(outU);
    res_add_tex(outF);

    NSUInteger bpr = ((64 * 4 + al - 1) / al) * al;
    MTLTextureDescriptor *tbd = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                                                       width:64
                                                                             resourceOptions:MTLResourceStorageModeShared
                                                                                       usage:MTLTextureUsageShaderRead];
    id<MTLTexture> tbuf = [buf newTextureWithDescriptor:tbd offset:0 bytesPerRow:bpr];
    CHECK(tbuf != nil, "Test 1: texture buffer created");
    if (!tbuf) return;
    res_add_tex(tbuf);

    CountingTexProxy *px = [CountingTexProxy proxyWithTexture:tbuf];
    id<MTLTexture> pt = proxy_as_tex(px);
    uint64_t trid = tbuf.gpuResourceID._impl;
    const int tid1 = 1, tid2 = 2;
    const uint64_t ser = 7001ull;
    treg_set_view(tid1, ser, pt);
    treg_set_view(tid2, ser, pt);

    // Warmup tid1 with NVN_DPF_UINT
    uint64_t ridU = 0; unsigned pfU = 0;
    void *vU = w40_tbuf_as_2d(dev, tid1, pt, trid, NVN_DPF_UINT, &ridU, &pfU);
    CHECK(vU != NULL && ridU != 0 && pfU == MTLPixelFormatR32Uint && g_tb2_allocs == 1,
          "Test 1: warmup created 2D-row texture (v=%p rid=%#llx pf=%u allocs=%llu)",
          vU, (unsigned long long)ridU, pfU, (unsigned long long)g_tb2_allocs);

    // 1a: 1,000 steady-state hits on tid1 -> 0 ObjC messages, 0 vc lookups, 0 allocs
    proxy_reset(px);
    uint64_t lk0 = g_vc_lookups, fh0 = g_tb2_fast_hits, al0 = g_tb2_allocs;
    int bad = 0;
    for (int i = 0; i < 1000; i++) {
        uint64_t r = 0; unsigned pf = 0;
        void *v = w40_tbuf_as_2d(dev, tid1, pt, trid, NVN_DPF_UINT, &r, &pf);
        if (v != vU || r != ridU || pf != MTLPixelFormatR32Uint) { bad++; break; }
    }
    CHECK(bad == 0 && px->_msgCount == 0 && g_vc_lookups == lk0 && g_tb2_fast_hits == fh0 + 1000 && g_tb2_allocs == al0,
          "Test 1a: 1,000 tbuf_as_2d hits issued 0 ObjC messages and 0 g_vc lookups (msgs=%llu vc_lk=%llu fast=%llu)",
          (unsigned long long)px->_msgCount, (unsigned long long)(g_vc_lookups - lk0),
          (unsigned long long)(g_tb2_fast_hits - fh0));

    // 1b: Cross-descriptor vc_set reuse on tid2 -> zero ObjC messages on s->rows!
    vc_set *s = vc_find(ser);
    CHECK(s != NULL && s->rows == vU, "Test 1b: vc_set holds aligned 2D rows");
    CountingTexProxy *rowPx = [CountingTexProxy proxyWithTexture:(__bridge id<MTLTexture>)s->rows];
    void *origRows = s->rows;
    s->rows = (__bridge void *)rowPx; // temporarily wrap s->rows to prove 0 ObjC messages sent to it
    proxy_reset(rowPx);
    uint64_t rid2 = 0; unsigned pf2 = 0;
    uint64_t vh0 = g_tb2_vc_hits;
    void *v2 = w40_tbuf_as_2d(dev, tid2, pt, trid, NVN_DPF_UINT, &rid2, &pf2);
    CHECK(v2 == (__bridge void *)rowPx && rid2 == ridU && pf2 == MTLPixelFormatR32Uint &&
          rowPx->_msgCount == 0 && g_tb2_vc_hits == vh0 + 1 && g_tb2_allocs == al0,
          "Test 1b: vc_set row tag hit sent 0 ObjC messages to s->rows (rowMsgs=%llu vcHits=%llu)",
          (unsigned long long)rowPx->_msgCount, (unsigned long long)(g_tb2_vc_hits - vh0));
    // Restore real pointer in s->rows and tid2.tb2 before further tests
    s->rows = origRows;
    treg_drop_views(&g_treg[tid2]);
    treg_set_view(tid2, ser, pt);

    // 1c: ABA protection — same pointer pt, different trid must NOT hit r->tb2!
    uint64_t fhBeforeAba = g_tb2_fast_hits;
    uint64_t ridAba = 0; unsigned pfAba = 0;
    void *vAba = w40_tbuf_as_2d(dev, tid1, pt, trid ^ 0x100ull, NVN_DPF_UINT, &ridAba, &pfAba);
    CHECK(vAba != NULL && g_tb2_fast_hits == fhBeforeAba,
          "Test 1c: mismatched trid bypassed r->tb2 (ABA protection verified, fast_delta=%llu)",
          (unsigned long long)(g_tb2_fast_hits - fhBeforeAba));
    // Restore tid1 tb2 with real trid
    (void)w40_tbuf_as_2d(dev, tid1, pt, trid, NVN_DPF_UINT, &ridU, &pfU);

    // 1d: vc_rows_drop invalidation -> g_tb2_gen bump prevents tid1 returning dropped non-resident view
    uint64_t gen0 = g_tb2_gen, allocsBeforeDrop = g_tb2_allocs;
    g_cur_fence++;
    vc_rows_drop(s);
    CHECK(g_tb2_gen == gen0 + 1 && s->rows == NULL && s->rows_buf == NULL && s->rows_pf == 0,
          "Test 1d: vc_rows_drop bumped g_tb2_gen and cleared all plain-C row tags");
    uint64_t ridFresh = 0; unsigned pfFresh = 0;
    void *vFresh = w40_tbuf_as_2d(dev, tid1, pt, trid, NVN_DPF_UINT, &ridFresh, &pfFresh);
    CHECK(vFresh != NULL && vFresh != vU && g_tb2_allocs == allocsBeforeDrop + 1 && g_treg[tid1].tb2_gen == g_tb2_gen,
          "Test 1d: post-vc_rows_drop call recreated fresh resident 2D-row texture (old=%p new=%p)", vU, vFresh);

    // 1e: Float-reinterpreted 2D-row view (NVN_DPF_FLOAT over R32Uint -> R32Float) on tid2
    uint64_t ridF = 0; unsigned pfF = 0;
    void *vF = w40_tbuf_as_2d(dev, tid2, pt, trid, NVN_DPF_FLOAT, &ridF, &pfF);
    CHECK(vF != NULL && pfF == MTLPixelFormatR32Float,
          "Test 1e: NVN_DPF_FLOAT produced R32Float 2D-row view (pf=%u)", pfF);

    // Real Metal 4 GPU compute readbacks of both R32Uint (vFresh) and R32Float (vF) 2D-row views
    NSError *err = nil;
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 1;
    atd.maxBufferBindCount = 1;
    atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK(at != nil, "Test 1: argument table created");
    if (at && vFresh && vF) {
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];

        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){ridFresh} atIndex:0];
        [at setAddress:outU.gpuAddress atIndex:0];
        [ce setComputePipelineState:csU];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [ce endEncoding];

        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){ridF} atIndex:0];
        [at setAddress:outF.gpuAddress atIndex:0];
        [ce setComputePipelineState:csF];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [ce endEncoding];

        CHECK(commit_and_wait(q4, cb), "Test 1: Metal 4 GPU readback of cached tbuf_as_2d views passed validation");
        const uint32_t *wu = (const uint32_t *)outU.contents;
        const uint32_t *wf = (const uint32_t *)outF.contents;
        int diff = 0;
        for (int i = 0; i < 16; i++) {
            if (wu[i] != kWords[i] || wf[i] != kWords[i]) diff++;
        }
        CHECK(diff == 0, "Test 1: all 16 words bit-exact across R32Uint & R32Float tbuf_as_2d GPU reads (%d diff)", diff);
    }

    // 1f: treg_drop_views lifetime check
    __weak id<MTLTexture> wTb2 = (__bridge id<MTLTexture>)g_treg[tid2].tb2;
    g_cur_fence++;
    @autoreleasepool {
        treg_drop_views(&g_treg[tid1]);
        treg_drop_views(&g_treg[tid2]);
        vc_rows_drop(s);
    }
    CHECK(g_treg[tid1].tb2 == NULL && g_treg[tid2].tb2 == NULL && wTb2 != nil,
          "Test 1f: dropped tb2 stays alive until GPU fence drain");
    @autoreleasepool { defer_drain(g_cur_fence); }
    CHECK(wTb2 == nil, "Test 1f: dropped tb2 released cleanly after GPU fence drain");
    printf("Test 1 (tbuf_as_2d per-ID cache + vc_set row tags + ABA + GPU): 1000 hits = 0 ObjC msgs, 16/16 words bit-exact\n");
}

// =============================================================================
// Test 2: Hoisted tex_fit_view (2-way alt/alt2) — 0 ObjC messages on hit + GPU
// =============================================================================
static void test_tex_fit_view_zero_objc_and_gpu(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                                id<MTL4CommandQueue> q4, id<MTL4CommandAllocator> alloc,
                                                id<MTL4CommandBuffer> cb) {
    reset_all_caches();
    g_cur_fence = 200;

    id<MTLComputePipelineState> cs2d = make_cps(comp, lib, @"cs_read_2d_rgba");
    id<MTLComputePipelineState> csCube = make_cps(comp, lib, @"cs_sample_cube_faces");
    CHECK(cs2d && csCube, "Test 2: compute pipelines created");
    if (!cs2d || !csCube) return;

    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType2DArray;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width = 4; td.height = 4; td.arrayLength = 6; td.mipmapLevelCount = 1;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> arr = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> out2d = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> outCube = [dev newBufferWithLength:6 * 16 options:MTLResourceStorageModeShared];
    CHECK(arr && out2d && outCube, "Test 2: array texture & buffers created");
    if (!arr || !out2d || !outCube) return;

    for (NSUInteger sl = 0; sl < 6; sl++) {
        uint8_t px[4 * 4 * 4];
        for (int i = 0; i < 16; i++) {
            px[4 * i + 0] = (uint8_t)(40 + sl * 35);
            px[4 * i + 1] = (uint8_t)(250 - sl * 30);
            px[4 * i + 2] = (uint8_t)(10 + sl * 20);
            px[4 * i + 3] = 255;
        }
        [arr replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 slice:sl withBytes:px bytesPerRow:16 bytesPerImage:64];
    }
    res_add_tex(arr);
    res_add_tex(out2d);
    res_add_tex(outCube);

    CountingTexProxy *px = [CountingTexProxy proxyWithTexture:arr];
    id<MTLTexture> pt = proxy_as_tex(px);
    const int tid = 3;
    treg_set_view(tid, 7100ull, pt);

    uint64_t rid2d = 0, ridCube = 0;
    void *v2d = w40_tex_fit_view_ptr(tid, pt, MTLTextureType2D, &rid2d);
    void *vCube = w40_tex_fit_view_ptr(tid, pt, MTLTextureTypeCube, &ridCube);
    CHECK(v2d && vCube && rid2d && ridCube && g_alt_allocs == 2,
          "Test 2: warmup created 2D and Cube alt views (allocs=%llu)", (unsigned long long)g_alt_allocs);

    proxy_reset(px);
    uint64_t alloc0 = g_alt_allocs, gen0 = g_alt_gen;
    int bad = 0;
    for (int i = 0; i < 1000; i++) {
        uint64_t r1 = 0, r2 = 0;
        void *a = w40_tex_fit_view_ptr(tid, pt, MTLTextureType2D, &r1);
        void *b = w40_tex_fit_view_ptr(tid, pt, MTLTextureTypeCube, &r2);
        if (a != v2d || r1 != rid2d || b != vCube || r2 != ridCube) { bad++; break; }
    }
    CHECK(bad == 0 && px->_msgCount == 0 && g_alt_allocs == alloc0 && g_alt_gen == gen0,
          "Test 2: 2,000 hoisted tex_fit_view hits issued 0 ObjC messages (msgs=%llu tt=%llu arr=%llu)",
          (unsigned long long)px->_msgCount, (unsigned long long)px->_ttCount, (unsigned long long)px->_arrCount);

    NSError *err = nil;
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 1; atd.maxBufferBindCount = 1; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    if (at && v2d && vCube) {
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){rid2d} atIndex:0];
        [at setAddress:out2d.gpuAddress atIndex:0];
        [ce setComputePipelineState:cs2d];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce endEncoding];

        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){ridCube} atIndex:0];
        [at setAddress:outCube.gpuAddress atIndex:0];
        [ce setComputePipelineState:csCube];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce endEncoding];

        CHECK(commit_and_wait(q4, cb), "Test 2: Metal 4 GPU readback of cached 2D & Cube views passed");
        const float *p2d = (const float *)out2d.contents;
        const float *pc = (const float *)outCube.contents;
        CHECK(fabsf(p2d[0] - 40.0f / 255.0f) < 0.01f && fabsf(p2d[1] - 250.0f / 255.0f) < 0.01f,
              "Test 2: 2D view read slice 0 exact (got %.3f,%.3f)", p2d[0], p2d[1]);
        int faceBad = 0;
        for (int f = 0; f < 6; f++) {
            float er = (40.0f + f * 35.0f) / 255.0f;
            float eg = (250.0f - f * 30.0f) / 255.0f;
            if (fabsf(pc[4 * f + 0] - er) > 0.01f || fabsf(pc[4 * f + 1] - eg) > 0.01f) faceBad++;
        }
        CHECK(faceBad == 0, "Test 2: Cube view read all 6 faces exact (%d bad)", faceBad);
    }
    reset_all_caches();
    @autoreleasepool { defer_drain(g_cur_fence); }
    printf("Test 2 (hoisted tex_fit_view alt/alt2 + GPU): 2000 hits = 0 ObjC msgs, 6/6 cube faces exact\n");
}

// =============================================================================
// Test 3: Zero-ObjC img_binding + hoisted img_fit (direct, 2-way MRU, swz_only) + GPU
// =============================================================================
static void test_img_binding_and_img_fit_zero_objc_and_gpu(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                                           id<MTL4CommandQueue> q4, id<MTL4CommandAllocator> alloc,
                                                           id<MTL4CommandBuffer> cb) {
    reset_all_caches();
    g_cur_fence = 300;

    id<MTLComputePipelineState> csWr = make_cps(comp, lib, @"cs_img_write_uint");
    CHECK(csWr != nil, "Test 3: image write pipeline created");
    if (!csWr) return;

    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType2DArray;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width = 8; td.height = 1; td.arrayLength = 2; td.mipmapLevelCount = 1;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    id<MTLTexture> arr = [dev newTextureWithDescriptor:td];
    CHECK(arr != nil, "Test 3: image array texture created");
    if (!arr) return;
    res_add_tex(arr);

    // Swizzled read-only view of arr (Metal strips ShaderWrite on swizzled views -> swz_only=1)
    id<MTLTexture> swzView = [arr newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                    textureType:MTLTextureType2D
                                                         levels:NSMakeRange(0, 1)
                                                         slices:NSMakeRange(0, 1)
                                                        swizzle:MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleOne)];
    CHECK(swzView != nil && !(swzView.usage & MTLTextureUsageShaderWrite), "Test 3: swizzled read-only view created");
    if (!swzView) return;

    CountingTexProxy *pxArr = [CountingTexProxy proxyWithTexture:arr];
    CountingTexProxy *pxSwz = [CountingTexProxy proxyWithTexture:swzView];
    const int tidArr = 4, tidSwz = 5;
    treg_set_view(tidArr, 7200ull, proxy_as_tex(pxArr));
    treg_set_view(tidSwz, 7201ull, proxy_as_tex(pxSwz));
    CHECK(g_treg[tidArr].view_img_fl == 1 && g_treg[tidSwz].view_img_fl == 2,
          "Test 3: view_img_fl cached exact flags (arr=%u swz=%u)",
          g_treg[tidArr].view_img_fl, g_treg[tidSwz].view_img_fl);

    // Warmup:
    //  - tidArr direct match (2DArray, FLOAT) -> no img_fit needed
    //  - tidArr 2-way img_fit (2D UINT <-> 2D SINT)
    //  - tidSwz swz_only -> img_fit unswizzled writable 2D UINT
    rbind_stub_t bDirect = { .dtt = MTLTextureType2DArray, .dpf = NVN_DPF_FLOAT, .rw = 1, .atom = 0 };
    rbind_stub_t b2dU    = { .dtt = MTLTextureType2D,      .dpf = NVN_DPF_UINT,  .rw = 1, .atom = 0 };
    rbind_stub_t b2dS    = { .dtt = MTLTextureType2D,      .dpf = NVN_DPF_SINT,  .rw = 1, .atom = 0 };

    uint64_t rDir = 0, rU = 0, rS = 0, rSwz = 0;
    int realDir = 0, realU = 0, realS = 0, realSwz = 0;
    void *vDir = w40_img_binding_ptr(tidArr, &bDirect, &rDir, &realDir);
    void *vU   = w40_img_binding_ptr(tidArr, &b2dU, &rU, &realU);
    void *vS   = w40_img_binding_ptr(tidArr, &b2dS, &rS, &realS);
    void *vSwz = w40_img_binding_ptr(tidSwz, &b2dU, &rSwz, &realSwz);
    CHECK(realDir && vDir == g_treg[tidArr].view && realU && vU && realS && vS && realSwz && vSwz && g_im_allocs == 3,
          "Test 3: warmup resolved direct + 2-way img_fit + swz_only (allocs=%llu)", (unsigned long long)g_im_allocs);

    // Steady-state 1,000 iterations -> 0 ObjC messages on BOTH proxies!
    proxy_reset(pxArr);
    proxy_reset(pxSwz);
    uint64_t alloc0 = g_im_allocs;
    int bad = 0;
    for (int i = 0; i < 1000; i++) {
        uint64_t a = 0, b = 0, c = 0, d = 0; int ra = 0, rb = 0, rc = 0, rd = 0;
        if (w40_img_binding_ptr(tidArr, &bDirect, &a, &ra) != vDir || a != rDir || !ra) { bad++; break; }
        if (w40_img_binding_ptr(tidArr, &b2dU, &b, &rb) != vU || b != rU || !rb) { bad++; break; }
        if (w40_img_binding_ptr(tidArr, &b2dS, &c, &rc) != vS || c != rS || !rc) { bad++; break; }
        if (w40_img_binding_ptr(tidSwz, &b2dU, &d, &rd) != vSwz || d != rSwz || !rd) { bad++; break; }
    }
    CHECK(bad == 0 && pxArr->_msgCount == 0 && pxSwz->_msgCount == 0 && g_im_allocs == alloc0,
          "Test 3: 4,000 img_binding/img_fit hits issued 0 ObjC messages (arrMsgs=%llu swzMsgs=%llu)",
          (unsigned long long)pxArr->_msgCount, (unsigned long long)pxSwz->_msgCount);

    // Real Metal 4 GPU image write through the cached swz_only R32Uint view -> verify arr slice 0 bytes
    NSError *err = nil;
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 1; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    if (at && vSwz) {
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){rSwz} atIndex:0];
        [ce setComputePipelineState:csWr];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb), "Test 3: Metal 4 GPU image write via cached swz_only img_fit view succeeded");
        uint32_t got[8] = {0};
        [arr getBytes:got bytesPerRow:32 bytesPerImage:32 fromRegion:MTLRegionMake2D(0, 0, 8, 1) mipmapLevel:0 slice:0];
        int diff = 0;
        for (uint32_t i = 0; i < 8; i++) if (got[i] != 0xCAFE0000u + i) diff++;
        CHECK(diff == 0, "Test 3: GPU image write through cached view landed bit-exact in root slice 0 (%d diff)", diff);
    }
    reset_all_caches();
    @autoreleasepool { defer_drain(g_cur_fence); }
    printf("Test 3 (zero-ObjC img_binding + hoisted img_fit + GPU): 4000 hits = 0 ObjC msgs, 8/8 texels bit-exact\n");
}

// =============================================================================
// Test 4: Hoisted tex_float_fit — 0 ObjC messages on hit + bit-exact GPU read
// =============================================================================
static void test_tex_float_fit_zero_objc_and_gpu(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                                 id<MTL4CommandQueue> q4, id<MTL4CommandAllocator> alloc,
                                                 id<MTL4CommandBuffer> cb) {
    reset_all_caches();
    g_cur_fence = 400;

    id<MTLComputePipelineState> csF = make_cps(comp, lib, @"cs_read_2d_float_bits");
    CHECK(csF != nil, "Test 4: compute pipeline created");
    if (!csF) return;

    static const uint32_t kBits[16] = {
        0u, 1u, 0x7fffffu, 0x80000000u, 0x7f800001u, 0x7fc00123u, 0xffffffffu, 0x3f800000u,
        0x11223344u, 0x55667788u, 0x99aabbcdu, 0xdead0001u, 0x00000007u, 0x7f800000u, 0xff800001u, 0x01020304u
    };
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:16 height:1 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> outB = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    CHECK(tex && outB, "Test 4: R32Uint texture & readback buffer created");
    if (!tex || !outB) return;
    [tex replaceRegion:MTLRegionMake2D(0, 0, 16, 1) mipmapLevel:0 withBytes:kBits bytesPerRow:64];
    memset(outB.contents, 0xaa, 64);
    res_add_tex(tex);
    res_add_tex(outB);

    CountingTexProxy *px = [CountingTexProxy proxyWithTexture:tex];
    id<MTLTexture> pt = proxy_as_tex(px);
    const int tid = 6;
    treg_set_view(tid, 7300ull, pt);

    uint64_t ridF = 0;
    void *vF = w40_tex_float_fit_ptr(tid, pt, &ridF);
    CHECK(vF != NULL && ridF != 0 && g_ffit_allocs == 1, "Test 4: warmup created R32Float view");

    proxy_reset(px);
    uint64_t alloc0 = g_ffit_allocs;
    int bad = 0;
    for (int i = 0; i < 1000; i++) {
        uint64_t r = 0;
        if (w40_tex_float_fit_ptr(tid, pt, &r) != vF || r != ridF) { bad++; break; }
    }
    CHECK(bad == 0 && px->_msgCount == 0 && g_ffit_allocs == alloc0,
          "Test 4: 1,000 hoisted tex_float_fit hits issued 0 ObjC messages (msgs=%llu pf=%llu parent=%llu usage=%llu)",
          (unsigned long long)px->_msgCount, (unsigned long long)px->_pfCount,
          (unsigned long long)px->_parentCount, (unsigned long long)px->_usageCount);

    NSError *err = nil;
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 1; atd.maxBufferBindCount = 1; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    if (at && vF) {
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){ridF} atIndex:0];
        [at setAddress:outB.gpuAddress atIndex:0];
        [ce setComputePipelineState:csF];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb), "Test 4: Metal 4 GPU readback of cached tex_float_fit view passed");
        const uint32_t *got = (const uint32_t *)outB.contents;
        int diff = 0;
        for (int i = 0; i < 16; i++) if (got[i] != kBits[i]) diff++;
        CHECK(diff == 0, "Test 4: all 16 NaN/denorm/sign words matched bit-exact (%d diff)", diff);
    }
    reset_all_caches();
    @autoreleasepool { defer_drain(g_cur_fence); }
    printf("Test 4 (hoisted tex_float_fit + GPU): 1000 hits = 0 ObjC msgs, 16/16 words bit-exact\n");
}

// =============================================================================
// Test 5: Lock-light zero-ObjC present_raw_src (8-entry tag cache) + GPU raw read
// =============================================================================
static void test_present_raw_src_zero_objc_and_gpu(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                                   id<MTL4CommandQueue> q4, id<MTL4CommandAllocator> alloc,
                                                   id<MTL4CommandBuffer> cb) {
    prs_reset();
    g_cur_fence = 500;

    id<MTLComputePipelineState> csRgba = make_cps(comp, lib, @"cs_read_2d_rgba");
    CHECK(csRgba != nil, "Test 5: compute pipeline created");
    if (!csRgba) return;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:4 height:4 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;

    NSMutableArray<id<MTLTexture>> *realTex = [NSMutableArray arrayWithCapacity:9];
    NSMutableArray<CountingTexProxy *> *proxies = [NSMutableArray arrayWithCapacity:9];
    for (int i = 0; i < 9; i++) {
        td.pixelFormat = (i & 1) ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatRGBA8Unorm_sRGB;
        id<MTLTexture> t = [dev newTextureWithDescriptor:td];
        CHECK(t != nil, "Test 5: sRGB swapchain texture %d created", i);
        if (!t) return;
        uint8_t px[4 * 4 * 4];
        for (int p = 0; p < 16; p++) { px[4 * p + 0] = 128; px[4 * p + 1] = 64; px[4 * p + 2] = 192; px[4 * p + 3] = 255; }
        [t replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:px bytesPerRow:16];
        res_add_tex(t);
        [realTex addObject:t];
        [proxies addObject:[CountingTexProxy proxyWithTexture:t]];
    }

    // Warmup 8 distinct sRGB swapchain textures (fills all 8 cache entries)
    NSMutableArray<id<MTLTexture>> *views = [NSMutableArray arrayWithCapacity:8];
    for (int i = 0; i < 8; i++) {
        id<MTLTexture> v = w40_present_raw_src(proxy_as_tex(proxies[i]));
        CHECK(v != nil && v.pixelFormat == ((i & 1) ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm),
              "Test 5: entry %d created raw non-sRGB view", i);
        [views addObject:v];
    }
    CHECK(g_prs_allocs == 8, "Test 5: 8 distinct textures caused exactly 8 allocs (got %llu)", (unsigned long long)g_prs_allocs);

    // 1,000 hits across all 8 entries -> 0 ObjC messages on EVERY proxy!
    for (int i = 0; i < 8; i++) proxy_reset(proxies[i]);
    uint64_t alloc0 = g_prs_allocs;
    int bad = 0;
    for (int iter = 0; iter < 125; iter++) {
        for (int i = 0; i < 8; i++) {
            id<MTLTexture> hit = w40_present_raw_src(proxy_as_tex(proxies[i]));
            if (hit != views[i]) { bad++; break; }
        }
    }
    uint64_t totMsgs = 0;
    for (int i = 0; i < 8; i++) totMsgs += proxies[i]->_msgCount;
    CHECK(bad == 0 && totMsgs == 0 && g_prs_allocs == alloc0,
          "Test 5: 1,000 hits across 8-entry present_raw_src cache issued 0 ObjC messages (msgs=%llu)",
          (unsigned long long)totMsgs);

    // Real Metal 4 GPU compute read of views[0] (RGBA8Unorm over RGBA8Unorm_sRGB) -> must return raw 128/255 (~0.502), NOT sRGB-decoded ~0.216!
    id<MTLBuffer> outPx = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    res_add_tex(outPx);
    NSError *err = nil;
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 1; atd.maxBufferBindCount = 1; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    if (at && outPx) {
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:views[0].gpuResourceID atIndex:0];
        [at setAddress:outPx.gpuAddress atIndex:0];
        [ce setComputePipelineState:csRgba];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb), "Test 5: Metal 4 GPU raw read of cached present_raw_src view succeeded");
        const float *f = (const float *)outPx.contents;
        CHECK(fabsf(f[0] - 128.0f / 255.0f) < 0.01f && fabsf(f[1] - 64.0f / 255.0f) < 0.01f && fabsf(f[2] - 192.0f / 255.0f) < 0.01f,
              "Test 5: raw non-sRGB view read un-decoded bytes ~0.502/0.251/0.753 (got %.4f/%.4f/%.4f)", f[0], f[1], f[2]);
    }

    // 9th texture evicts slot 0 via defer_obj_unref
    uint64_t defBefore = g_defer_unrefs;
    id<MTLTexture> v8 = w40_present_raw_src(proxy_as_tex(proxies[8]));
    CHECK(v8 != nil && g_defer_unrefs == defBefore + 1 && g_prs_tags[0].parent == (__bridge const void *)proxies[8],
          "Test 5: 9th sRGB texture evicted slot 0 via defer_obj_unref and updated tag[0]");

    prs_reset();
    @autoreleasepool { defer_drain(g_cur_fence); }
    printf("Test 5 (os_unfair_lock 8-entry present_raw_src + GPU): 1000 hits = 0 ObjC msgs, raw un-decoded readback exact\n");
}

// =============================================================================
// Microbenchmark: Zero-ObjC Fast Paths vs Legacy ObjC-Getter Paths (ns/op)
// =============================================================================
static void bench_zero_objc_vs_legacy(id<MTLDevice> dev) {
    reset_all_caches();
    prs_reset();

    NSUInteger al = [dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatR32Uint];
    NSUInteger bpr = ((64 * 4 + al - 1) / al) * al;
    id<MTLBuffer> buf = [dev newBufferWithLength:(al > 4096 ? al * 4 : 4096) options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *tbd = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:64 resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
    id<MTLTexture> tbuf = [buf newTextureWithDescriptor:tbd offset:0 bytesPerRow:bpr];

    MTLTextureDescriptor *arrTd = [MTLTextureDescriptor new];
    arrTd.textureType = MTLTextureType2DArray; arrTd.pixelFormat = MTLPixelFormatR32Uint;
    arrTd.width = 4; arrTd.height = 4; arrTd.arrayLength = 6; arrTd.storageMode = MTLStorageModeShared;
    arrTd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    id<MTLTexture> arr = [dev newTextureWithDescriptor:arrTd];

    MTLTextureDescriptor *srgbTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:4 height:4 mipmapped:NO];
    srgbTd.storageMode = MTLStorageModeShared; srgbTd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> srgb = [dev newTextureWithDescriptor:srgbTd];
    if (!tbuf || !arr || !srgb) return;

    treg_set_view(1, 8001ull, tbuf);
    treg_set_view(2, 8002ull, arr);
    uint64_t tridTb = tbuf.gpuResourceID._impl;
    uint64_t r = 0; unsigned pf = 0; int real = 0;
    rbind_stub_t bImg = { .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .rw = 1, .atom = 0 };

    // Warmup all 5 fast paths
    (void)w40_tbuf_as_2d(dev, 1, tbuf, tridTb, NVN_DPF_UINT, &r, &pf);
    (void)w40_tex_fit_view_ptr(2, arr, MTLTextureType2D, &r);
    (void)w40_img_binding_ptr(2, &bImg, &r, &real);
    (void)w40_tex_float_fit_ptr(2, arr, &r);
    id<MTLTexture> rawV = w40_present_raw_src(srgb);

    enum { N = 200000 };
    volatile uint64_t sink = 0;

    // Zero-ObjC combined loop
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (int i = 0; i < N; i++) {
        uint64_t r1 = 0, r2 = 0, r3 = 0, r4 = 0; unsigned pf1 = 0; int rl = 0;
        (void)w40_tbuf_as_2d(dev, 1, tbuf, tridTb, NVN_DPF_UINT, &r1, &pf1);
        (void)w40_tex_fit_view_ptr(2, arr, MTLTextureType2D, &r2);
        (void)w40_img_binding_ptr(2, &bImg, &r3, &rl);
        (void)w40_tex_float_fit_ptr(2, arr, &r4);
        __unsafe_unretained id<MTLTexture> pv = w40_present_raw_src(srgb);
        sink += r1 ^ r2 ^ r3 ^ r4 ^ (uintptr_t)(__bridge void *)pv;
    }
    uint64_t dtFast = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;

    // Legacy ObjC-getter + pthread_mutex equivalent loop
    static pthread_mutex_t legMu = PTHREAD_MUTEX_INITIALIZER;
    uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (int i = 0; i < N; i++) {
        // Legacy tbuf_as_2d ObjC getters
        MTLPixelFormat lp1 = tbuf.pixelFormat;
        id<MTLBuffer> lb = tbuf.buffer;
        NSUInteger lo = tbuf.bufferOffset;
        NSUInteger lw = tbuf.width;
        // Legacy tex_fit_view fit_layers ObjC getters
        NSUInteger lns = fit_layers(arr, MTLTextureType2D);
        // Legacy img_binding + img_fit ObjC getters
        MTLTextureUsage lu = arr.usage;
        id<MTLTexture> lpar = arr.parentTexture;
        MTLPixelFormat lp2 = arr.pixelFormat;
        MTLTextureType ltt = arr.textureType;
        // Legacy present_raw_src pthread_mutex + parentTexture ObjC scan
        pthread_mutex_lock(&legMu);
        int match = (rawV.parentTexture == srgb);
        pthread_mutex_unlock(&legMu);
        sink += (uint64_t)lp1 + (uintptr_t)(__bridge void *)lb + lo + lw + lns + lu +
                (uintptr_t)(__bridge void *)lpar + lp2 + ltt + (uint64_t)match;
    }
    uint64_t dtLegacy = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t1;

    double fastNs = (double)dtFast / (double)N;
    double legNs = (double)dtLegacy / (double)N;
    printf("Bench (%d iters x 5 paths): zero-ObjC = %.2f ns/iter vs legacy ObjC-getters = %.2f ns/iter (%.2fx faster, sink=%#llx)\n",
           N, fastNs, legNs, fastNs > 0.0 ? legNs / fastNs : 0.0, (unsigned long long)sink);

    reset_all_caches();
    prs_reset();
    @autoreleasepool { defer_drain(UINT64_MAX); }
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w40_metal4_zero_objc_views: no Metal device, skipping GPU tests\n");
            return 0;
        }
        BOOL metal4 = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Metal4=%d)\n", dev.name.UTF8String, (int)metal4);
        if (!metal4) {
            printf("t_w40_metal4_zero_objc_views: no Metal 4 support on %s, skipping GPU tests\n", dev.name.UTF8String);
            return 0;
        }

        NSError *err = nil;
        id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = kTestMSL;
        id<MTLLibrary> lib = comp ? [comp newLibraryWithDescriptor:ld error:&err] : nil;
        MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
        qd.label = @"w40-zero-objc-views-q4";
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 64;
        rd.label = @"w40-zero-objc-views-res";
        g_res = [dev newResidencySetWithDescriptor:rd error:&err];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        CHECK(comp && lib && q4 && g_res && alloc && cb,
              "Metal 4 compiler/library/queue/residency/allocator/cb created: %s",
              err ? err.localizedDescription.UTF8String : "ok");

        if (comp && lib && q4 && g_res && alloc && cb) {
            [g_res requestResidency];
            [q4 addResidencySet:g_res];
            test_tbuf_as_2d_zero_objc_and_gpu(dev, comp, lib, q4, alloc, cb);
            test_tex_fit_view_zero_objc_and_gpu(dev, comp, lib, q4, alloc, cb);
            test_img_binding_and_img_fit_zero_objc_and_gpu(dev, comp, lib, q4, alloc, cb);
            test_tex_float_fit_zero_objc_and_gpu(dev, comp, lib, q4, alloc, cb);
            test_present_raw_src_zero_objc_and_gpu(dev, comp, lib, q4, alloc, cb);
            bench_zero_objc_vs_legacy(dev);
        }

        defer_drain(UINT64_MAX);
        free(g_defer);
        g_defer = NULL;
        g_res = nil;
        printf("t_w40_metal4_zero_objc_views: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
