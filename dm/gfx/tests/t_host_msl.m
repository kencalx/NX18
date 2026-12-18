// The host's own shaders (dm/gfx/msl, compiled when the host is built: dm/gfx/tools/host_msl.py) load without a compile at run time: every library of host_msl_gen.h comes from its
// metallib with no call to the device's newLibraryWithSource: (which MTL4Compiler's libraries from source also make, and the Metal performance HUD counts), the same library
// object comes back for a name, and the clear library has its triangle and a fragment function for every colour slot and type
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <stdio.h>
#include "../nvn/host_msl.h"
#include "host_msl_gen.h"

static int g_src_compiles, fails, checks;
static IMP g_old;
static id src_hook(id self, SEL s, NSString *src, MTLCompileOptions *o, NSError **e) { g_src_compiles++; return ((id(*)(id, SEL, NSString *, MTLCompileOptions *, NSError **))g_old)(self, s, src, o, e); }
#define CHECK(c, ...) do { checks++; if (!(c)) { fails++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    Method m = class_getInstanceMethod([(id)dev class], @selector(newLibraryWithSource:options:error:));
    if (!m) { printf("FAIL: the device has no newLibraryWithSource:options:error: to count\n"); return 1; }
    g_old = method_setImplementation(m, (IMP)src_hook);
    int n = (int)(sizeof k_host_msl / sizeof *k_host_msl);
    CHECK(n >= 12, "%d host libraries", n);
    for (int i = 0; i < n; i++) {
        CHECK(k_host_msl[i].lib_len > 0, "%s: no metallib in the build (Metal toolchain?)", k_host_msl[i].name);
        NSError *e = nil; id<MTLLibrary> a = host_msl_lib(dev, k_host_msl[i].name, &e), b = host_msl_lib(dev, k_host_msl[i].name, &e);
        CHECK(a && a.functionNames.count, "%s: no library or no functions (%s)", k_host_msl[i].name, e.localizedDescription.UTF8String);
        CHECK(a == b, "%s: another library the second time", k_host_msl[i].name);
        size_t blen = 0; const void *bp = host_msl_bytes(k_host_msl[i].name, &blen);
        CHECK(bp != NULL && blen == k_host_msl[i].lib_len, "%s: host_msl_bytes mismatch (%zu vs %lu)", k_host_msl[i].name, blen, k_host_msl[i].lib_len);
    }
    CHECK(g_src_compiles == 0, "%d libraries compiled from source", g_src_compiles);
    NSError *e = nil; id<MTLLibrary> clr = host_msl_lib(dev, "clear", &e);
    NSSet *fn = [NSSet setWithArray:clr.functionNames];
    CHECK([fn containsObject:@"clr_vs"], "clear: no clr_vs");
    const char *ty[3] = {"float", "uint", "int"};
    for (int s = 0; s < 8; s++) for (int k = 0; k < 3; k++) CHECK(([fn containsObject:[NSString stringWithFormat:@"clr_fs_%d_%s", s, ty[k]]]), "clear: no clr_fs_%d_%s", s, ty[k]);
    CHECK(host_msl_lib(dev, "no_such_library", &e) == nil, "an unknown name gave a library");
    CHECK(host_msl_bytes("no_such_library", NULL) == NULL, "an unknown name gave bytes");
    id<MTLLibrary> fg = host_msl_lib(dev, "framegen", &e);
    CHECK(fg != nil, "framegen: no library (%s)", e ? e.localizedDescription.UTF8String : "no error given");
    NSSet *fg_fn = [NSSet setWithArray:fg.functionNames];
    static NSString *const fg_names[7] = {
        @"fg_resample_motion", @"fg_me_pyramid", @"fg_me_coarse", @"fg_me_finalize_cut",
        @"fg_me_refine_l1", @"fg_me_upsample_mot", @"fg_me_cut_guard"
    };
    for (int i = 0; i < 7; i++) CHECK([fg_fn containsObject:fg_names[i]], "framegen: no %s", fg_names[i].UTF8String);
    CHECK(g_src_compiles == 0, "%d libraries compiled from source after framegen", g_src_compiles);
    printf("t_host_msl: %d checks, %d failed\n", checks, fails);
    return fails != 0;
} }
