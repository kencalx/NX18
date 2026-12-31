// nn::codec::HardwareOpusDecoder and HardwareOpusMultiStreamDecoder: the real device decodes in hardware via the hwopus service (the game's audio and cutscene tracks are Opus; this is
// not an online feature). Host: each class is the SDK's software class (the sdk bundles libopus, native ARM). The constructor builds the software OpusDecoder /
// OpusMultiStreamDecoder in the same memory, and every member binds to the software class's member of the same signature (guest aliases, hle.h HLE_FORCE_ALIAS: no host code).
// Basis: each pair implements one interface. The single-stream classes' 10 vtable slots match one by one in order and signature (destructor×2, GetWorkBufferSize, IsInitialized,
// Initialize, Finalize, GetSampleRate, GetChannelCount, Reset, DecodeInterleaved); the game allocates 0x40 bytes and the software object is 0x30. The multi-stream classes' 12 match
// the same way (with GetTotalStreamCount and GetStereoStreamCount); 0x48 bytes, the software object 0x38. Each SDK defines the same member set for both classes of a pair (Super
// Mario Party's: Reset, no Decode or SetContext; OKAMI HD's: Decode and SetContext, no Reset). The hardware constructor stores its vtable, zeroes the fields and keeps the option; both destructors are a bare ret.
// Calls through the vtable reached the software members once the constructor was taken over. Calls to a member itself (an object held by value or by its own class, which the
// compiler devirtualizes) ran the hardware member on the software object: Initialize, DecodeInterleaved and GetWorkBufferSize go to the C interface below, which kept a second
// decoder state beside the object, and Finalize, IsInitialized, GetSampleRate, GetChannelCount and Reset read the hardware layout, Finalize calling through +0x08 (Super Mario
// Party's sdk+0x22ff10). Found on Just Dance 2022 (SDK 11.4.0, PR #2746) and Rayman Legends (SDK 1.3.1, PR #1540). The option argument of the hardware constructor has no software
// counterpart and is left in w1; C2 and D2 bind to C1 and D1 (no virtual bases: the same code), so a stripped software C2 or D2 does not matter
#include "hle.h"
#include "dm_line.h"
#include <limits.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>

#ifndef DM_GUEST_AS_CONTAINS_DEFINED
#define DM_GUEST_AS_CONTAINS_DEFINED 1
__attribute__((weak)) int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
#endif

#define OPUS_WHY "hwopus service; the SDK software OpusDecoder's member of the same signature"
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoderC1Ei", "_ZN2nn5codec11OpusDecoderC1Ev", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoderC2Ei", "_ZN2nn5codec11OpusDecoderC1Ev", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoderD0Ev", "_ZN2nn5codec11OpusDecoderD0Ev", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoderD1Ev", "_ZN2nn5codec11OpusDecoderD1Ev", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoderD2Ev", "_ZN2nn5codec11OpusDecoderD1Ev", OPUS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec19HardwareOpusDecoder17GetWorkBufferSizeEii", "_ZNK2nn5codec11OpusDecoder17GetWorkBufferSizeEii", OPUS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec19HardwareOpusDecoder13IsInitializedEv", "_ZNK2nn5codec11OpusDecoder13IsInitializedEv", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoder10InitializeEiiPvm", "_ZN2nn5codec11OpusDecoder10InitializeEiiPvm", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoder8FinalizeEv", "_ZN2nn5codec11OpusDecoder8FinalizeEv", OPUS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec19HardwareOpusDecoder13GetSampleRateEv", "_ZNK2nn5codec11OpusDecoder13GetSampleRateEv", OPUS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec19HardwareOpusDecoder15GetChannelCountEv", "_ZNK2nn5codec11OpusDecoder15GetChannelCountEv", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoder5ResetEv", "_ZN2nn5codec11OpusDecoder5ResetEv", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoder17DecodeInterleavedEPmPiPsmPKvm", "_ZN2nn5codec11OpusDecoder17DecodeInterleavedEPmPiPsmPKvm", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoder6DecodeEPmPiPPsimPKvm", "_ZN2nn5codec11OpusDecoder6DecodeEPmPiPPsimPKvm", OPUS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec19HardwareOpusDecoder10SetContextEPKvm", "_ZN2nn5codec11OpusDecoder10SetContextEPKvm", OPUS_WHY);
// The multi-stream class (Hyrule Warriors: Age of Calamity, SDK 9.6.0: its sound streams are multi-stream Opus; without the constructor's the game's KIDS resource loader never
// finished the first sound stream, asset/data/0x272c6efb.file, and the main thread waited for it forever at main+0x8d9bc8)
#define OPUS_MS_WHY "hwopus service; the SDK software OpusMultiStreamDecoder's member of the same signature"
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoderC1Ei", "_ZN2nn5codec22OpusMultiStreamDecoderC1Ev", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoderC2Ei", "_ZN2nn5codec22OpusMultiStreamDecoderC1Ev", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoderD0Ev", "_ZN2nn5codec22OpusMultiStreamDecoderD0Ev", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoderD1Ev", "_ZN2nn5codec22OpusMultiStreamDecoderD1Ev", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoderD2Ev", "_ZN2nn5codec22OpusMultiStreamDecoderD1Ev", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec30HardwareOpusMultiStreamDecoder17GetWorkBufferSizeEiiii", "_ZNK2nn5codec22OpusMultiStreamDecoder17GetWorkBufferSizeEiiii", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec30HardwareOpusMultiStreamDecoder13IsInitializedEv", "_ZNK2nn5codec22OpusMultiStreamDecoder13IsInitializedEv", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoder10InitializeEiiiiPKhPvm", "_ZN2nn5codec22OpusMultiStreamDecoder10InitializeEiiiiPKhPvm", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoder8FinalizeEv", "_ZN2nn5codec22OpusMultiStreamDecoder8FinalizeEv", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec30HardwareOpusMultiStreamDecoder13GetSampleRateEv", "_ZNK2nn5codec22OpusMultiStreamDecoder13GetSampleRateEv", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec30HardwareOpusMultiStreamDecoder15GetChannelCountEv", "_ZNK2nn5codec22OpusMultiStreamDecoder15GetChannelCountEv", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec30HardwareOpusMultiStreamDecoder19GetTotalStreamCountEv", "_ZNK2nn5codec22OpusMultiStreamDecoder19GetTotalStreamCountEv", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZNK2nn5codec30HardwareOpusMultiStreamDecoder20GetStereoStreamCountEv", "_ZNK2nn5codec22OpusMultiStreamDecoder20GetStereoStreamCountEv", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoder5ResetEv", "_ZN2nn5codec22OpusMultiStreamDecoder5ResetEv", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoder17DecodeInterleavedEPmPiPsmPKvm", "_ZN2nn5codec22OpusMultiStreamDecoder17DecodeInterleavedEPmPiPsmPKvm", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoder6DecodeEPmPiPPsimPKvm", "_ZN2nn5codec22OpusMultiStreamDecoder6DecodeEPmPiPPsimPKvm", OPUS_MS_WHY);
HLE_FORCE_ALIAS("_ZN2nn5codec30HardwareOpusMultiStreamDecoder10SetContextEPKvm", "_ZN2nn5codec22OpusMultiStreamDecoder10SetContextEPKvm", OPUS_MS_WHY);

// The C interface to the same hardware decoder (Tears of the Kingdom, SDK 20.5.22: GetHardwareOpusDecoderWorkBufferSize opens hwopus and aborts in sm::Initialize).
// Each call goes to the sdk's software C interface instead. The software decoder state lives in a host block kept per game decoder object (objmap), so the size of the
// game's HardwareOpusDecoderType does not matter; the game's work buffer is sized by GetOpusDecoderWorkBufferSize and handed to the software decoder as is.
#define SOFT_OPUS_STATE 0x200   // bytes for the software OpusDecoderType (larger than the SDK's)
enum { OPUS_SYM_CACHE_N = 32 };
static struct {
    _Atomic(const char *) name;
    _Atomic(void *) fn;
} g_opus_sym_cache[OPUS_SYM_CACHE_N];
DM_LINE(pthread_mutex_t, g_opus_sym_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_opus_sym_mu (g_opus_sym_mu_line_.g_opus_sym_mu)
static void *opus_sym_cached(const char *name) {
    for (int i = 0; i < OPUS_SYM_CACHE_N; i++) {
        const char *k = atomic_load_explicit(&g_opus_sym_cache[i].name, memory_order_acquire);
        if (!k) break;
        if (k == name || !strcmp(k, name)) {
            void *v = atomic_load_explicit(&g_opus_sym_cache[i].fn, memory_order_relaxed);
            return v == (void *)(uintptr_t)1 ? NULL : v;
        }
    }
    void *f = guest_sym(name);
    pthread_mutex_lock(&g_opus_sym_mu);
    for (int i = 0; i < OPUS_SYM_CACHE_N; i++) {
        const char *k = atomic_load_explicit(&g_opus_sym_cache[i].name, memory_order_relaxed);
        if (!k) {
            atomic_store_explicit(&g_opus_sym_cache[i].fn, f ? f : (void *)(uintptr_t)1, memory_order_relaxed);
            atomic_store_explicit(&g_opus_sym_cache[i].name, name, memory_order_release);
            break;
        }
        if (k == name || !strcmp(k, name)) break;
    }
    pthread_mutex_unlock(&g_opus_sym_mu);
    return f;
}
static void *opus_fn(const char *name) { void *f = opus_sym_cached(name); if (!f) die("sdk lacks %s", name); return f; }
// A decoder of a manager (SDK 21's form, below) is kept in objmap under gd + 1, the older interface's software state under gd: one key for both made the manager's calls read a software state as an opus_dec
// whenever its +0x10 (the work buffer's size in Kirby Air Riders, SDK 20) was not 0, and FinalizeHardwareOpusDecoder crashed on a null decoder list
#define OPUS_MGR_KEY(gd) ((const char *)(gd) + 1)
#define OPUS_VTBL "_ZTVN2nn5codec11OpusDecoderE"
#define OPUS_MS_VTBL "_ZTVN2nn5codec22OpusMultiStreamDecoderE"
static void *opus_mgr_dec_soft(const void *gd);
// A game that initializes a HardwareOpusDecoder via the C++ class (aliased to OpusDecoder, whose embedded OpusDecoderType sits at +0x08 behind the vtable pointer) and then calls
// the C functions with GetBase() (Just Dance 2022: HardwareOpusDecoder::Initialize at main+0x843498, then DecodeOpusInterleavedWithHardware(this + 0x08) at main+0x843738) has an
// initialized software OpusDecoderType in guest memory already, with nothing in objmap. Recognize it by the OpusDecoder / OpusMultiStreamDecoder vtable pointer at hw - 8.
static int opus_class_member(const void *hw, const char *vtbl_sym) {
    if (!hw || (uintptr_t)hw < 0x1000) return 0;
    void *vtbl = opus_sym_cached(vtbl_sym);
    if (!vtbl) return 0;
    uintptr_t addr = (uintptr_t)hw - 8u;
    uint64_t got = 0;
    if (((uintptr_t)hw & 0xfffu) >= 8u && dm_guest_as_contains(addr)) {
        memcpy(&got, (const void *)addr, sizeof got);
    } else {
        vm_size_t n = 0;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)addr, sizeof got, (vm_address_t)&got, &n) != KERN_SUCCESS || n != sizeof got)
            return 0;
    }
    return (const void *)(uintptr_t)got == (const char *)vtbl + 0x10;
}
static void *opus_soft_for(const void *hw, const char *vtbl_sym, int check_mgr) {
    void *s = check_mgr ? opus_mgr_dec_soft(hw) : NULL;
    if (!s) s = objmap_get(hw);
    if (!s && opus_class_member(hw, vtbl_sym)) s = (void *)hw;
    if (!s) die("Opus decoder %p was not initialized by the host", hw);
    return s;
}
static void *opus_soft(const void *hw) { return opus_soft_for(hw, OPUS_VTBL, 1); }
static void opus_fini_for(void *hw, const char *fini_sym, const char *vtbl_sym) {
    void (*f)(void *) = opus_fn(fini_sym);
    void *s = objmap_del(hw);
    if (s) { f(s); free(s); }
    else if (opus_class_member(hw, vtbl_sym)) f(hw);
}
HLE_FORCE("_ZN2nn5codec36GetHardwareOpusDecoderWorkBufferSizeEiii", "hwopus service; work buffer computed for the software decoder", size_t, h_codec_HwOpusWorkSize, int rate, int ch, int option) {
    (void)option; size_t (*f)(int, int) = opus_fn("_ZN2nn5codec28GetOpusDecoderWorkBufferSizeEii"); return f(rate, ch);
}
// SDK 11's form without the option (Big Brain Academy: Brain vs. Brain sizes its decoders with it early in nnMain, main+0x31f8e8; the SDK's own opens hwopus and aborts resolving the service)
HLE_FORCE("_ZN2nn5codec36GetHardwareOpusDecoderWorkBufferSizeEii", "hwopus service; work buffer computed for the software decoder (SDK 11 two-argument version)", size_t, h_codec_HwOpusWorkSize2,
          int rate, int ch) {
    size_t (*f)(int, int) = opus_fn("_ZN2nn5codec28GetOpusDecoderWorkBufferSizeEii"); return f(rate, ch);
}
HLE_FORCE("_ZN2nn5codec29InitializeHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEiiPvmi", "hwopus service; replaced by the software OpusDecoder", int, h_codec_HwOpusInit,
          void *hw, int rate, int ch, void *buf, size_t size, int option) {
    (void)option;
    if (!hw) return 0x3a6f;
    int (*f)(void *, int, int, void *, size_t) = opus_fn("_ZN2nn5codec21InitializeOpusDecoderEPNS0_15OpusDecoderTypeEiiPvm");
    void *s = objmap_get(hw); int fresh = !s;
    if (!s) { s = calloc(1, SOFT_OPUS_STATE); if (!s) return 0x3a6f; objmap_put(hw, s); }
    int r = f(s, rate, ch, buf, size);
    if (r && fresh) { objmap_del(hw); free(s); }
    return r;
}
static int opus_mgr_dec_fini(void *gd); static int opus_mgr_dec_reset(void *gd);   // a decoder of a manager (below)
HLE_FORCE("_ZN2nn5codec27FinalizeHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", void, h_codec_HwOpusFini, void *hw) {
    if (opus_mgr_dec_fini(hw)) return;
    opus_fini_for(hw, "_ZN2nn5codec19FinalizeOpusDecoderEPNS0_15OpusDecoderTypeE", OPUS_VTBL);
}
HLE_FORCE("_ZN2nn5codec32GetHardwareOpusDecoderSampleRateEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", int, h_codec_HwOpusRate, const void *hw) {
    int (*f)(const void *) = opus_fn("_ZN2nn5codec24GetOpusDecoderSampleRateEPKNS0_15OpusDecoderTypeE"); return f(opus_soft(hw));
}
HLE_FORCE("_ZN2nn5codec34GetHardwareOpusDecoderChannelCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", int, h_codec_HwOpusCh, const void *hw) {
    int (*f)(const void *) = opus_fn("_ZN2nn5codec26GetOpusDecoderChannelCountEPKNS0_15OpusDecoderTypeE"); return f(opus_soft(hw));
}
HLE_FORCE("_ZN2nn5codec24ResetHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", void, h_codec_HwOpusReset, void *hw) {
    if (opus_mgr_dec_reset(hw)) return;
    void (*f)(void *) = opus_fn("_ZN2nn5codec16ResetOpusDecoderEPNS0_15OpusDecoderTypeE"); f(opus_soft(hw));
}
HLE_FORCE("_ZN2nn5codec33DecodeOpusInterleavedWithHardwareEPNS0_23HardwareOpusDecoderTypeEPmPiPsmPKvm", "hwopus service; software OpusDecoder", int, h_codec_HwOpusDecode,
          void *hw, size_t *consumed, int *samples, int16_t *out, size_t out_size, const void *in, size_t in_size) {
    int (*f)(void *, size_t *, int *, int16_t *, size_t, const void *, size_t) = opus_fn("_ZN2nn5codec21DecodeOpusInterleavedEPNS0_15OpusDecoderTypeEPmPiPsmPKvm");
    return f(opus_soft(hw), consumed, samples, out, out_size, in, in_size);
}

// The multi-stream work buffer size (the class above, Hyrule Warriors: Age of Calamity)
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusMultiStreamDecoderWorkBufferSizeEiiii", "hwopus service; work buffer computed for the software decoder", size_t, h_codec_HwOpusMsWorkSize,
          int rate, int ch, int streams, int stereo) {
    size_t (*f)(int, int, int, int) = opus_fn("_ZN2nn5codec39GetOpusMultiStreamDecoderWorkBufferSizeEiiii"); return f(rate, ch, streams, stereo);
}

// The C interface to the hardware multi-stream decoder (Unicorn Overlord, SDK 16.2.4: CRI's Opus streams; GetHardwareOpusMultiStreamDecoderWorkBufferSize opened hwopus and the
// game aborted in sm::Initialize at nnMain). The same swap as the single-stream C interface above: software state per game decoder object, the work buffer sized for the software decoder.
// The software OpusMultiStreamDecoderType is 0x28 bytes (InitializeOpusMultiStreamDecoder writes up to +0x24), well inside SOFT_OPUS_STATE.
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusMultiStreamDecoderWorkBufferSizeEiiiii", "hwopus service; work buffer computed for the software decoder", size_t, h_codec_HwOpusMsWorkSize5,
          int rate, int ch, int streams, int stereo, int option) {
    (void)option; size_t (*f)(int, int, int, int) = opus_fn("_ZN2nn5codec39GetOpusMultiStreamDecoderWorkBufferSizeEiiii"); return f(rate, ch, streams, stereo);
}
HLE_FORCE("_ZN2nn5codec40InitializeHardwareOpusMultiStreamDecoderEPNS0_34HardwareOpusMultiStreamDecoderTypeEiiiiPKhPvmi", "hwopus service; replaced by the software OpusMultiStreamDecoder",
          int, h_codec_HwOpusMsInit, void *hw, int rate, int ch, int streams, int stereo, const uint8_t *mapping, void *buf, size_t size, int option) {
    (void)option;
    if (!hw) return 0x3a6f;
    int (*f)(void *, int, int, int, int, const uint8_t *, void *, size_t) = opus_fn("_ZN2nn5codec32InitializeOpusMultiStreamDecoderEPNS0_26OpusMultiStreamDecoderTypeEiiiiPKhPvm");
    void *s = objmap_get(hw); int fresh = !s;
    if (!s) { s = calloc(1, SOFT_OPUS_STATE); if (!s) return 0x3a6f; objmap_put(hw, s); }
    int r = f(s, rate, ch, streams, stereo, mapping, buf, size);
    if (r && fresh) { objmap_del(hw); free(s); }
    return r;
}
HLE_FORCE("_ZN2nn5codec38FinalizeHardwareOpusMultiStreamDecoderEPNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", void, h_codec_HwOpusMsFini, void *hw) {
    opus_fini_for(hw, "_ZN2nn5codec30FinalizeOpusMultiStreamDecoderEPNS0_26OpusMultiStreamDecoderTypeE", OPUS_MS_VTBL);
}
HLE_FORCE("_ZN2nn5codec43GetHardwareOpusMultiStreamDecoderSampleRateEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsRate, const void *hw) {
    int (*f)(const void *) = opus_fn("_ZN2nn5codec35GetOpusMultiStreamDecoderSampleRateEPKNS0_26OpusMultiStreamDecoderTypeE"); return f(opus_soft_for(hw, OPUS_MS_VTBL, 0));
}
HLE_FORCE("_ZN2nn5codec45GetHardwareOpusMultiStreamDecoderChannelCountEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsCh, const void *hw) {
    int (*f)(const void *) = opus_fn("_ZN2nn5codec37GetOpusMultiStreamDecoderChannelCountEPKNS0_26OpusMultiStreamDecoderTypeE"); return f(opus_soft_for(hw, OPUS_MS_VTBL, 0));
}
HLE_FORCE("_ZN2nn5codec49GetHardwareOpusMultiStreamDecoderTotalStreamCountEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsTotal, const void *hw) {
    int (*f)(const void *) = opus_fn("_ZN2nn5codec41GetOpusMultiStreamDecoderTotalStreamCountEPKNS0_26OpusMultiStreamDecoderTypeE"); return f(opus_soft_for(hw, OPUS_MS_VTBL, 0));
}
HLE_FORCE("_ZN2nn5codec50GetHardwareOpusMultiStreamDecoderStereoStreamCountEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsStereo, const void *hw) {
    int (*f)(const void *) = opus_fn("_ZN2nn5codec42GetOpusMultiStreamDecoderStereoStreamCountEPKNS0_26OpusMultiStreamDecoderTypeE"); return f(opus_soft_for(hw, OPUS_MS_VTBL, 0));
}
HLE_FORCE("_ZN2nn5codec35ResetHardwareOpusMultiStreamDecoderEPNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", void, h_codec_HwOpusMsReset, void *hw) {
    void (*f)(void *) = opus_fn("_ZN2nn5codec27ResetOpusMultiStreamDecoderEPNS0_26OpusMultiStreamDecoderTypeE"); f(opus_soft_for(hw, OPUS_MS_VTBL, 0));
}
HLE_FORCE("_ZN2nn5codec44DecodeOpusMultiStreamInterleavedWithHardwareEPNS0_34HardwareOpusMultiStreamDecoderTypeEPmPiPsmPKvm", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsDecode,
          void *hw, size_t *consumed, int *samples, int16_t *out, size_t out_size, const void *in, size_t in_size) {
    int (*f)(void *, size_t *, int *, int16_t *, size_t, const void *, size_t) = opus_fn("_ZN2nn5codec32DecodeOpusMultiStreamInterleavedEPNS0_26OpusMultiStreamDecoderTypeEPmPiPsmPKvm");
    return f(opus_soft_for(hw, OPUS_MS_VTBL, 0), consumed, samples, out, out_size, in, in_size);
}
// The hardware's decode time of the last frame (nn::TimeSpan); the software decoder runs inline on the caller's thread, so none is reported
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusMultiStreamDecoderProcessingTimeEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; no hardware decode time", int64_t, h_codec_HwOpusMsTime, const void *hw) {
    (void)hw; return 0;
}

// ---------- SDK 21's hardware Opus decoder manager (Xenoblade Chronicles 2's Switch 2 Edition, SDK 21.4.4) ----------
// The asynchronous interface over hwopus: a manager (the game's 0x18-byte HardwareOpusDecoderManagerType, with a system event) owns decoders (0x30-byte HardwareOpusDecoderType each)
// and a pool of I/O buffers. The game enqueues one packet per call (Nintendo's 8-byte header, big-endian size and final range, then the packet: what DecodeOpusInterleaved takes),
// calls ExecuteHardwareOpusDecoderDecoding on each manager once per audio frame, then dequeues each finished frame (960 samples a channel at 48 kHz) and reads the request counts
// (main+0xad2810, main+0xad2e80, main+0xad3140). Host: Execute decodes every waiting packet with the sdk's software OpusDecoder on the caller's thread and signals the event, so a request is
// waiting until Execute, never executing, and completed until dequeued; each holds one I/O buffer from Enqueue to Dequeue. The game tells an initialized manager by its first word
// (main+0xad2828), so that holds the host state. Without these the SDK opened hwopus itself and aborted with 0xe15 (sdk+0x323180, under GetHardwareOpusDecoderManagerWorkBufferSize)
#define OPUS_MAX_PACKET 0x1800                 // header + packet: a 20 ms frame of at most 6 streams' bytes is far below it
#define OPUS_MAX_PCM (960 * 2 * 2 * 3)         // a frame of up to 60 ms, stereo, 16-bit
#define OPUS_REQ_DATA_CAP (OPUS_MAX_PCM > OPUS_MAX_PACKET ? OPUS_MAX_PCM : OPUS_MAX_PACKET)
typedef struct opus_req { struct opus_req *next; size_t n; int samples; uint8_t pooled; uint8_t data[]; } opus_req;   // a waiting packet, then (decoded) its PCM
#define OPUS_REQ_STRIDE ((sizeof(opus_req) + OPUS_REQ_DATA_CAP + 15u) & ~15u)
typedef struct opus_mgr opus_mgr;
typedef struct {
    opus_mgr *m; void *soft; void *work; int ch;
    opus_req *wait, *wait_tail, *done, *done_tail;
    int nwait, ndone, busy;
    uint32_t reset_gen;
    uint8_t pkt[OPUS_MAX_PACKET];   // per-decoder scratch (owned exclusively while busy == 1; keeps 6 KB off guest stack)
} opus_dec;
struct opus_mgr {
    pthread_mutex_t lock;
    pthread_cond_t cv;
    void *event;
    int io_total, io_used, dec_total, ndec, cap;
    opus_dec **dec;
    uint8_t *req_slab;
    opus_req *free_reqs;
    int refs, closing;
};
// Cache-line isolated global mutex protecting opus_mgr lifetime (refs/closing) and d->m links against concurrent HwOpusMgrFini.
// Lock order: g_opus_mgr_mu -> m->lock.
DM_LINE(pthread_mutex_t, g_opus_mgr_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_opus_mgr_mu (g_opus_mgr_mu_line_.g_opus_mgr_mu)

static opus_mgr *opus_mgr_load(const void *gm) { uintptr_t raw = 0; if (gm) memcpy(&raw, gm, sizeof raw); return (opus_mgr *)raw; }
static opus_mgr *opus_mgr_retain_gm(const void *gm) {
    pthread_mutex_lock(&g_opus_mgr_mu);
    opus_mgr *m = opus_mgr_load(gm);
    if (m && !m->closing) m->refs++;
    else m = NULL;
    pthread_mutex_unlock(&g_opus_mgr_mu);
    return m;
}
static opus_mgr *opus_mgr_retain_gm_or_die(const void *gm) {
    opus_mgr *m = opus_mgr_retain_gm(gm);
    if (!m) die("Opus decoder manager %p was not initialized by the host", gm);
    return m;
}
static opus_mgr *opus_mgr_retain_dec(opus_dec *d) {
    pthread_mutex_lock(&g_opus_mgr_mu);
    opus_mgr *m = d ? d->m : NULL;
    if (m && !m->closing) m->refs++;
    else m = NULL;
    pthread_mutex_unlock(&g_opus_mgr_mu);
    return m;
}
static void opus_mgr_destroy(opus_mgr *m) {
    if (!m) return;
    pthread_cond_destroy(&m->cv);
    pthread_mutex_destroy(&m->lock);
    free(m->dec);
    free(m->req_slab);
    free(m);
}
static void opus_mgr_release(opus_mgr *m) {
    if (!m) return;
    pthread_mutex_lock(&g_opus_mgr_mu);
    int destroy = (--m->refs == 0 && m->closing);
    pthread_mutex_unlock(&g_opus_mgr_mu);
    if (destroy) opus_mgr_destroy(m);
}
static opus_dec *opus_dec_of(const void *gd) { opus_dec *d = gd ? objmap_get(OPUS_MGR_KEY(gd)) : NULL; if (!d) die("Opus decoder %p was not initialized by the host", gd); return d; }
static void *opus_mgr_dec_soft(const void *gd) { opus_dec *d = gd ? objmap_get(OPUS_MGR_KEY(gd)) : NULL; return d ? d->soft : NULL; }
static opus_req *opus_req_alloc_locked(opus_mgr *m) {
    if (m && m->free_reqs) {
        opus_req *r = m->free_reqs;
        m->free_reqs = r->next;
        r->next = NULL;
        r->pooled = 1;
        return r;
    }
    opus_req *r = malloc(sizeof *r + OPUS_REQ_DATA_CAP);
    if (!r) die("Opus request malloc");
    r->next = NULL;
    r->pooled = 0;
    return r;
}
static void opus_req_free_locked(opus_mgr *m, opus_req *r) {
    if (!r) return;
    if (r->pooled) {
        if (m) { r->next = m->free_reqs; m->free_reqs = r; }
    } else {
        free(r);
    }
}
static void opus_free_list_locked(opus_mgr *m, opus_req *r) {
    while (r) { opus_req *n = r->next; opus_req_free_locked(m, r); r = n; }
}

HLE_FORCE("_ZN2nn5codec43GetHardwareOpusDecoderManagerWorkBufferSizeEiiNS_8TimeSpanEii", "hwopus service; the host keeps the manager's state, the work buffer is not used",
          size_t, h_codec_HwOpusMgrWorkSize, int rate, int ch, int64_t frame, int decoders, int io) {
    (void)rate; (void)ch; (void)frame; (void)decoders; (void)io; return 0x1000;
}
HLE_FORCE("_ZN2nn5codec36InitializeHardwareOpusDecoderManagerEPNS0_30HardwareOpusDecoderManagerTypeEPNS_2os15SystemEventTypeEiiNS_8TimeSpanEiiPvm",
          "hwopus service; decoded by the software OpusDecoder in ExecuteHardwareOpusDecoderDecoding", int, h_codec_HwOpusMgrInit,
          void *gm, void *event, int rate, int ch, int64_t frame, int decoders, int io, void *buf, size_t size) {
    (void)rate; (void)ch; (void)frame; (void)buf; (void)size;
    if (!gm || decoders < 0 || io < 0) return 0x3a6f;
    opus_mgr *m = calloc(1, sizeof *m); if (!m) die("Opus manager calloc");
    pthread_mutex_init(&m->lock, NULL);
    pthread_cond_init(&m->cv, NULL);
    m->event = event; m->io_total = io; m->dec_total = decoders > 0 ? decoders : 1;
    m->cap = m->dec_total > 64 ? 64 : m->dec_total;
    m->refs = 1; m->closing = 0;
    if (!(m->dec = calloc((size_t)m->cap, sizeof *m->dec))) { pthread_cond_destroy(&m->cv); pthread_mutex_destroy(&m->lock); free(m); return 0x3a6f; }
    int pool_n = io > 256 ? 256 : io;
    if (pool_n > 0) {
        m->req_slab = malloc((size_t)pool_n * OPUS_REQ_STRIDE);
        if (m->req_slab) {
            for (int i = pool_n - 1; i >= 0; i--) {
                opus_req *r = (opus_req *)(void *)(m->req_slab + (size_t)i * OPUS_REQ_STRIDE);
                r->pooled = 1;
                r->next = m->free_reqs;
                m->free_reqs = r;
            }
        }
    }
    hle_bind_system_event(event, 1);   // the SDK creates it; the game destroys it after FinalizeHardwareOpusDecoderManager (main+0xad27c4)
    uintptr_t raw = (uintptr_t)m;
    pthread_mutex_lock(&g_opus_mgr_mu);
    memcpy(gm, &raw, sizeof raw);
    pthread_mutex_unlock(&g_opus_mgr_mu);
    return 0;
}
static void opus_dec_clear_locked(opus_mgr *m, opus_dec *d) {   // under m->lock (or after detach)
    if (m) m->io_used -= d->nwait + d->ndone;
    opus_free_list_locked(m, d->wait);
    opus_free_list_locked(m, d->done);
    d->wait = d->wait_tail = d->done = d->done_tail = NULL;
    d->nwait = d->ndone = 0;
    d->reset_gen++;
}
HLE_FORCE("_ZN2nn5codec34FinalizeHardwareOpusDecoderManagerEPNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", void, h_codec_HwOpusMgrFini, void *gm) {
    if (!gm) return;
    pthread_mutex_lock(&g_opus_mgr_mu);
    opus_mgr *m = opus_mgr_load(gm);
    if (!m || m->closing) { pthread_mutex_unlock(&g_opus_mgr_mu); return; }
    uintptr_t zero = 0; memcpy(gm, &zero, sizeof zero);
    m->closing = 1;
    pthread_mutex_unlock(&g_opus_mgr_mu);

    pthread_mutex_lock(&m->lock);
    for (;;) {
        int any_busy = 0;
        for (int i = 0; i < m->ndec; i++) if (m->dec[i] && m->dec[i]->busy) { any_busy = 1; break; }
        if (!any_busy) break;
        pthread_cond_wait(&m->cv, &m->lock);
    }
    pthread_mutex_unlock(&m->lock);

    pthread_mutex_lock(&g_opus_mgr_mu);
    pthread_mutex_lock(&m->lock);
    for (int i = 0; i < m->ndec; i++) {
        opus_dec *d = m->dec[i];
        if (d) {
            opus_dec_clear_locked(m, d);
            d->m = NULL;
        }
    }
    m->ndec = 0;
    pthread_cond_broadcast(&m->cv);
    pthread_mutex_unlock(&m->lock);
    int destroy = (--m->refs == 0);
    pthread_mutex_unlock(&g_opus_mgr_mu);
    if (destroy) opus_mgr_destroy(m);
}
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusDecoderManagerTotalIoBufferCountEPKNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", int, h_codec_HwOpusMgrTotalIo, const void *gm) {
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm); pthread_mutex_lock(&m->lock); int n = m->io_total; pthread_mutex_unlock(&m->lock); opus_mgr_release(m); return n;
}
HLE_FORCE("_ZN2nn5codec46GetHardwareOpusDecoderManagerFreeIoBufferCountEPKNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", int, h_codec_HwOpusMgrFreeIo, const void *gm) {
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm); pthread_mutex_lock(&m->lock); int n = m->io_total - m->io_used; pthread_mutex_unlock(&m->lock); opus_mgr_release(m); return n;
}
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusDecoderManagerUsingIoBufferCountEPKNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", int, h_codec_HwOpusMgrUsingIo, const void *gm) {
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm); pthread_mutex_lock(&m->lock); int n = m->io_used; pthread_mutex_unlock(&m->lock); opus_mgr_release(m); return n;
}
HLE_FORCE("_ZN2nn5codec54GetHardwareOpusDecoderManagerTotalDecoderResourceCountEPKNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", int, h_codec_HwOpusMgrTotalDec, const void *gm) {
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm); pthread_mutex_lock(&m->lock); int n = m->dec_total; pthread_mutex_unlock(&m->lock); opus_mgr_release(m); return n;
}
HLE_FORCE("_ZN2nn5codec53GetHardwareOpusDecoderManagerFreeDecoderResourceCountEPKNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", int, h_codec_HwOpusMgrFreeDec, const void *gm) {
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm); pthread_mutex_lock(&m->lock); int n = m->dec_total > m->ndec ? m->dec_total - m->ndec : 0; pthread_mutex_unlock(&m->lock); opus_mgr_release(m); return n;
}
HLE_FORCE("_ZN2nn5codec54GetHardwareOpusDecoderManagerUsingDecoderResourceCountEPKNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", int, h_codec_HwOpusMgrUsingDec, const void *gm) {
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm); pthread_mutex_lock(&m->lock); int n = m->ndec; pthread_mutex_unlock(&m->lock); opus_mgr_release(m); return n;
}
HLE_FORCE("_ZN2nn5codec29InitializeHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEiiNS_8TimeSpanEPNS0_30HardwareOpusDecoderManagerTypeE",
          "hwopus service; replaced by the software OpusDecoder (manager form)", int, h_codec_HwOpusMgrDecInit, void *gd, int rate, int ch, int64_t frame, void *gm) {
    (void)frame;
    if (!gd || !gm || (ch != 1 && ch != 2)) return 0x3a6f;
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm);
    size_t (*wsize)(int, int) = opus_fn("_ZN2nn5codec28GetOpusDecoderWorkBufferSizeEii");
    int (*init)(void *, int, int, void *, size_t) = opus_fn("_ZN2nn5codec21InitializeOpusDecoderEPNS0_15OpusDecoderTypeEiiPvm");
    size_t ws = wsize(rate, ch);
    if (!ws) { opus_mgr_release(m); return 0x3a6f; }
    opus_dec *d = calloc(1, sizeof *d); if (!d) die("Opus decoder calloc");
    if (!(d->soft = calloc(1, SOFT_OPUS_STATE)) || !(d->work = calloc(1, ws))) { free(d->work); free(d->soft); free(d); opus_mgr_release(m); return 0x3a6f; }
    int r = init(d->soft, rate, ch, d->work, ws);
    if (r) { free(d->work); free(d->soft); free(d); opus_mgr_release(m); return r; }
    d->ch = ch;
    pthread_mutex_lock(&g_opus_mgr_mu);
    if (m->closing) {
        pthread_mutex_unlock(&g_opus_mgr_mu);
        free(d->work); free(d->soft); free(d);
        opus_mgr_release(m);
        return 0x3a6f;
    }
    pthread_mutex_lock(&m->lock);
    if (m->ndec == m->cap) {
        if (m->cap > INT_MAX / 2) { pthread_mutex_unlock(&m->lock); pthread_mutex_unlock(&g_opus_mgr_mu); free(d->work); free(d->soft); free(d); opus_mgr_release(m); return 0x3a6f; }
        int ncap = m->cap ? m->cap * 2 : 4;
        opus_dec **dec = realloc(m->dec, (size_t)ncap * sizeof *m->dec);
        if (!dec) { pthread_mutex_unlock(&m->lock); pthread_mutex_unlock(&g_opus_mgr_mu); free(d->work); free(d->soft); free(d); opus_mgr_release(m); return 0x3a6f; }
        m->cap = ncap; m->dec = dec;
    }
    d->m = m;
    m->dec[m->ndec++] = d;
    pthread_mutex_unlock(&m->lock);
    pthread_mutex_unlock(&g_opus_mgr_mu);
    objmap_put(OPUS_MGR_KEY(gd), d);
    opus_mgr_release(m);
    return 0;
}
// FinalizeHardwareOpusDecoder and ResetHardwareOpusDecoder are the hooks above (the older C interface): both find this decoder through objmap first
static int opus_mgr_dec_fini(void *gd) {
    if (!gd) return 0;
    opus_dec *d = objmap_get(OPUS_MGR_KEY(gd)); if (!d) return 0;
    objmap_del(OPUS_MGR_KEY(gd));
    void (*fini)(void *) = opus_fn("_ZN2nn5codec19FinalizeOpusDecoderEPNS0_15OpusDecoderTypeE");
    opus_mgr *m = opus_mgr_retain_dec(d);
    if (m) {
        pthread_mutex_lock(&g_opus_mgr_mu);
        pthread_mutex_lock(&m->lock);
        while (d->busy) {
            pthread_mutex_unlock(&g_opus_mgr_mu);
            pthread_cond_wait(&m->cv, &m->lock);
            pthread_mutex_unlock(&m->lock);
            pthread_mutex_lock(&g_opus_mgr_mu);
            pthread_mutex_lock(&m->lock);
        }
        if (d->m == m) {
            opus_dec_clear_locked(m, d);
            for (int i = 0; i < m->ndec; i++) if (m->dec[i] == d) { m->dec[i] = m->dec[--m->ndec]; break; }
            d->m = NULL;
        }
        pthread_mutex_unlock(&m->lock);
        pthread_mutex_unlock(&g_opus_mgr_mu);
        opus_mgr_release(m);
    } else {
        opus_dec_clear_locked(NULL, d);
    }
    fini(d->soft); free(d->soft); free(d->work); free(d);
    return 1;
}
static int opus_mgr_dec_reset(void *gd) {
    if (!gd) return 0;
    opus_dec *d = objmap_get(OPUS_MGR_KEY(gd)); if (!d) return 0;
    void (*reset)(void *) = opus_fn("_ZN2nn5codec16ResetOpusDecoderEPNS0_15OpusDecoderTypeE");
    opus_mgr *m = opus_mgr_retain_dec(d);
    if (m) {
        pthread_mutex_lock(&m->lock);
        while (d->busy) pthread_cond_wait(&m->cv, &m->lock);
        opus_dec_clear_locked(m, d);
        reset(d->soft);
        pthread_mutex_unlock(&m->lock);
        opus_mgr_release(m);
    } else {
        opus_dec_clear_locked(NULL, d);
        reset(d->soft);
    }
    return 1;
}
HLE_FORCE("_ZN2nn5codec36EnqueueOpusDataToHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEPmPKvm", "hwopus service; queued for ExecuteHardwareOpusDecoderDecoding", int, h_codec_HwOpusEnqueue,
          void *gd, size_t *consumed, const void *in, size_t in_size) {
    if (consumed) *consumed = 0;
    if (!gd || !in) return 0x3a6f;
    opus_dec *d = opus_dec_of(gd);
    opus_mgr *m = opus_mgr_retain_dec(d);
    if (!m) return 0x3a6f;   // the manager was finalized
    if (in_size < 8 || in_size > OPUS_MAX_PACKET) {
        opus_mgr_release(m);
        LOG("[RED] codec: Opus packet of %zu bytes enqueued", in_size);
        return 0x3a6f;
    }
    pthread_mutex_lock(&m->lock);
    if (m->closing || m->io_used >= m->io_total) {
        pthread_mutex_unlock(&m->lock);
        opus_mgr_release(m);
        return 0x3a6f;   // no free I/O buffer: the game checks the count first (main+0xad2ec4)
    }
    opus_req *r = opus_req_alloc_locked(m);
    r->next = NULL; r->n = in_size; r->samples = 0; memcpy(r->data, in, in_size);
    m->io_used++; d->nwait++;
    if (d->wait_tail) d->wait_tail->next = r; else d->wait = r;
    d->wait_tail = r;
    pthread_mutex_unlock(&m->lock);
    opus_mgr_release(m);
    if (consumed) *consumed = in_size;
    return 0;
}
HLE_FORCE("_ZN2nn5codec34ExecuteHardwareOpusDecoderDecodingEPNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; the software OpusDecoder decodes the waiting packets here",
          int, h_codec_HwOpusExecute, void *gm) {
    opus_mgr *m = opus_mgr_retain_gm_or_die(gm);
    int (*dec)(void *, size_t *, int *, int16_t *, size_t, const void *, size_t) = opus_fn("_ZN2nn5codec21DecodeOpusInterleavedEPNS0_15OpusDecoderTypeEPmPiPsmPKvm");
    int any = 0;
    void *ev = m->event;
    for (;;) {
        opus_dec *d = NULL;
        opus_req *batch = NULL;
        int ch = 0;
        uint32_t gen = 0;
        void *soft = NULL;
        pthread_mutex_lock(&m->lock);
        for (int i = 0; i < m->ndec; i++) {
            opus_dec *cand = m->dec[i];
            if (cand && cand->wait && !cand->busy) {
                d = cand;
                batch = d->wait;
                d->wait = d->wait_tail = NULL;
                d->nwait = 0;
                d->busy = 1;
                ch = d->ch;
                gen = d->reset_gen;
                soft = d->soft;
                break;
            }
        }
        pthread_mutex_unlock(&m->lock);
        if (!d) break;

        // Decode popped batch outside m->lock so concurrent Enqueue/Dequeue/FreeIo calls never stall on libopus.
        opus_req *done_head = NULL, *done_tail = NULL;
        int count = 0;
        for (opus_req *r = batch; r; ) {
            opus_req *next = r->next;
            r->next = NULL;
            size_t n = r->n, used = 0;
            int samples = 0;
            memcpy(d->pkt, r->data, n);
            int res = dec(soft, &used, &samples, (int16_t *)r->data, OPUS_MAX_PCM, d->pkt, n);
            int max_samples = ch > 0 ? (int)(OPUS_MAX_PCM / ((size_t)ch * 2)) : 0;
            if (res || samples <= 0 || samples > max_samples) {   // a frame the decoder refuses still completes, as silence of a 20 ms frame, so the game's stream stays in step
                static int nred; if (nred++ < 4) LOG("[RED] codec: software Opus decode of a %zu-byte packet failed (%#x), silence instead", n, res);
                samples = 960 <= max_samples ? 960 : max_samples;
                if (samples > 0) memset(r->data, 0, (size_t)samples * (size_t)ch * 2);
            }
            r->samples = samples;
            r->n = (size_t)samples * (size_t)ch * 2;
            if (done_tail) done_tail->next = r; else done_head = r;
            done_tail = r;
            count++;
            r = next;
        }

        pthread_mutex_lock(&m->lock);
        if (!m->closing && d->reset_gen == gen) {
            if (d->done_tail) d->done_tail->next = done_head; else d->done = done_head;
            if (done_tail) d->done_tail = done_tail;
            d->ndone += count;
            any = 1;
        } else {
            m->io_used -= count;
            opus_free_list_locked(m, done_head);
        }
        d->busy = 0;
        pthread_cond_broadcast(&m->cv);
        pthread_mutex_unlock(&m->lock);
    }
    if (any) hle_signal_system_event_binding(hle_system_event_binding(ev));
    opus_mgr_release(m);
    return 0;
}
HLE_FORCE("_ZN2nn5codec48DequeuePcmInterleavedDataFromHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEPiPsm", "hwopus service; frames the software OpusDecoder decoded",
          int, h_codec_HwOpusDequeue, void *gd, int *samples, int16_t *out, size_t out_size) {
    if (samples) *samples = 0;
    if (!gd || !out) return 0x3a6f;
    opus_dec *d = opus_dec_of(gd);
    opus_mgr *m = opus_mgr_retain_dec(d);
    if (!m) return 0x3a6f;
    pthread_mutex_lock(&m->lock);
    opus_req *r = d->done;
    if (!r) { pthread_mutex_unlock(&m->lock); opus_mgr_release(m); return 0x3a6f; }   // nothing completed: the game dequeues only as many as the completed count (main+0xad31ac)
    if (r->n > out_size) { pthread_mutex_unlock(&m->lock); opus_mgr_release(m); LOG("[RED] codec: a %zu-byte Opus frame for a %zu-byte buffer", r->n, out_size); return 0x3a6f; }
    d->done = r->next; if (!d->done) d->done_tail = NULL; d->ndone--;
    if (samples) *samples = r->samples;
    if (r->pooled) {
        // Copy L1-hot PCM frame and return the pooled request under the single m->lock acquisition
        // (avoids a second lock/unlock per audio frame and guarantees io_used never drops before free_reqs return).
        memcpy(out, r->data, r->n);
        m->io_used--;
        opus_req_free_locked(m, r);
        pthread_mutex_unlock(&m->lock);
    } else {
        m->io_used--;
        pthread_mutex_unlock(&m->lock);
        memcpy(out, r->data, r->n);
        free(r);
    }
    opus_mgr_release(m);
    return 0;
}
static int opus_count(const void *gd, int which) {
    opus_dec *d = opus_dec_of(gd);
    opus_mgr *m = opus_mgr_retain_dec(d);
    if (!m) return 0;
    pthread_mutex_lock(&m->lock);
    int n = which == 0 ? d->nwait : which == 2 ? d->ndone : 0;
    pthread_mutex_unlock(&m->lock);
    opus_mgr_release(m);
    return n;
}
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusDecoderWaitingDecodeRequestCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; packets not yet decoded", int, h_codec_HwOpusWaiting, const void *gd) {
    return opus_count(gd, 0);
}
HLE_FORCE("_ZN2nn5codec49GetHardwareOpusDecoderExecutingDecodeRequestCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; Execute decodes synchronously, none run in the background",
          int, h_codec_HwOpusExecuting, const void *gd) {
    return opus_count(gd, 1);
}
HLE_FORCE("_ZN2nn5codec49GetHardwareOpusDecoderCompletedDecodeRequestCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; decoded frames not yet dequeued", int, h_codec_HwOpusCompleted, const void *gd) {
    return opus_count(gd, 2);
}
