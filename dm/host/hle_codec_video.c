// nn::codec video decoders (the Switch 2's SDK): taken over on the host, VP9 decoded as in hle_movie.c (VideoToolbox where the device has a hardware VP9 decoder, else libvpx: hle_movie_vp9.c). The SDK sends every call to a decoder service (IPC) the host
// does not serve: nn::codec::video::Initialize crashed in it (Donkey Kong Bananza, sdk+0x2de99c, after its first punch, when the guide movie starts). The SDK's protocol, read from
// its implementation (sdk 20.5.19 Ounce):
//   - the client makes one image pool per output picture (MakeDecodeImagePreference → CalculateDecoderImagePoolBuffer → InitializeDecoderImagePool) and registers each with the
//     decoder under an index (RegisterVp9DecoderBuffer). Registering queues the buffer for the decoder to fill and puts the index in the acquirable queue (8 deep), with a sync
//     handle that signals once a picture is written into it (matching Switch 2's IPC 0x147 and NintendoSDK_movie's RegisterVideoFrame → Acquire → SetFence → Start sequence).
//   - Acquire takes the oldest index and its sync handle (description 3604 when the queue is empty); ReleaseVp9DecoderOutputBuffer gives the buffer to the decoder to fill and puts
//     it back in the queue at once, with a new sync handle that signals when the decoder has written a picture into it. The client polls nn::gs::TryWaitNativeSync on that handle,
//     then reads the picture's properties (description 3604 until it is filled) and the picture (ReadDecoderOutputImageRgba / Nv12, the CPU route; Bananza's player takes that one)
//   - SubmitVp9DecoderInputBuffer takes one packet with its time and an end-of-stream flag; description 3603 when the decoder cannot take more (the client retries after the
//     submission-ready event).
// Pictures go into the released buffers in release order. Packets decode on the submitting thread; pictures with no released buffer to go into wait in a short queue, and a full
// queue refuses packets. The SDK's opaque types hold a host pointer at +0 (pool: 0x20 bytes are the SDK's; decoder: 0x400), the decoder's event lives in its type at +0x100.
// VP8, VP9, H.264 and AV1 decoders share it all (cv_dec_*). Not served: encrypted input and alias pools.
// SDK 22 (Fire Emblem Fortune's Weave's movie module, subsdk2) reaches the same protocol through other names: ByTransferMemory / ByRemoteMemory initializers, a preference with an image tiling mode,
// a pool without its mode, and a submission event returned rather than written out. Its player can take pictures the GPU route: GetDecoderImagePoolNativeImageHandle's handle goes through
// nvnNativeImage to an RGBA texture (hle_nvn.c "Native images"), so a pool whose handle was asked for keeps each picture as RGBA in the pool's own memory, which the texture is made over
// Pictures by their times (CV_PACE): a player that takes one picture per game frame, as the SDK's movie library does (Ocarina of Time's subsdk0, NintendoSDK_movie), plays a movie
// at the game's frame rate rather than its own: Ocarina of Time's opening (AV1, 60 pictures a second, 9,254 pictures, 154.2 s, no sound of its own; the game plays its music and
// voices on game time) took 251 s on an iPhone at about 36 fps and fell minutes behind the sound. A released buffer is now the player asking for the next picture: it gets the
// newest decoded picture whose time is at or before the movie clock, and the older ones are let go (they are decoded already, so the codec's reference chain is whole). The clock
// starts when the player gives back the first picture it was handed (a filled buffer released), at that picture's time, and then runs on the guest clock. It does not run while
// the app is in the background (the guest clock is frozen there), while a released buffer waits for a picture, or across a gap of CV_PACE_GAP or more between two asks (a player
// paused or stopped asking, a load); it starts again at a new stream, a flush or a stop, and follows the pictures the player gives back when it asks faster than their times
// (nothing is held back). The clock never runs ahead of a player that paces itself by the pictures' times (Donkey Kong Bananza, Mario Tennis Fever, Mario Kart World, Fire Emblem
// Fortune's Weave hold a few buffers and give each back when the next one is due): started at the first hand-out, or carried 0.25 s across a pause, it ran ahead by the player's
// start-up delay, every picture it handed out was then in the player's future and was held until due, and a 30 fps movie showed about 10 pictures a second (t_codec_video).
// End of stream, sync handles and the submission event behave as before; skipped pictures free their places in the queue, so the event rises and the player sends more packets.
// One line per movie gives its picture rate and the pictures skipped (CV_PACE_LOGS a decoder at most: a looped menu movie).
// DM_CODEC_PACE=0 turns off the pacing only: every picture is handed out in order and none is skipped. The movie signal (hle_movie.c dm_movie_picture) carries the stream's
// picture interval to the frame step either way, so with =0 the frame step still caps or pins its hold for the movie (docs/env_switches.tsv)
#include "hle.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <sys/mman.h>
#include <CoreVideo/CoreVideo.h>
#include "vpx/vpx_decoder.h"
#include "vpx/vp8dx.h"
#include "hle_movie_yuv.h"
#include "hle_movie_avc.h"   // H.264 on VideoToolbox
#include "hle_movie_av1.h"   // AV1 on VideoToolbox
#include "hle_movie_vp9.h"   // VP9 on VideoToolbox or libvpx, VP8 on libvpx
#include "hle_movie_vt.h"
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
extern int mvpx_decode_deferred(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out);
extern int mav1_decode_deferred(mav1 *a, const uint8_t *data, size_t n, mav1_picture *out);
extern void mavc_trim_idle(mavc *a) __attribute__((weak));
#ifdef __APPLE__
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);
#endif

#define CV_MAGIC 0x56436d44u        // 'DmCV'
#define CV_SYNC 0x53436d44u         // 'DmCS': a sync handle the host made (dec id, index, generation)
#define CV_BUFS 32
#define CV_READY 4                  // decoded pictures waiting for a released buffer at which the submission-ready event goes down
#define CV_HOLD 12                  // and at which packets are refused. Mario Tennis Fever's player sends one packet per signal and ignores the result (nro0+0xd16130), so a signal in flight when the
                                    // event goes down must still find room: refused at 4, a packet about 6 s into the title movie was lost, and libvpx found every frame after it corrupt
#define CV_EVENT_OFF 0x100          // the submission-ready SystemEventType inside the decoder type
#define CV_PACE_GAP 250000000ull    // a gap between two asks this long or longer does not run the movie clock (ns): a pause, a load (the frame step's FSTEP_DEBT_MAX)
#define CV_PACE_LOGS 8              // pace lines a decoder logs at most
#define CV_R(desc) ((Result)(0x6f | ((desc) << 9)))   // nn::codec results (module 111)
#define CV_BUSY CV_R(3603)          // the decoder cannot take the packet now
#define CV_NONE CV_R(3604)          // no buffer to acquire / no picture in the buffer yet

typedef struct { uint16_t w, h; uint32_t fmt, mode, magic; uint32_t pad[2]; } cv_pref;   // VideoDecoderImagePreference as the host fills it (returned in x8)
typedef struct cv_retired { vpx_image_t *im; struct cv_retired *next; } cv_retired;
typedef struct {
    uint32_t magic; uint16_t w, h; uint32_t fmt, count;
    vpx_image_t **img;
    uint8_t *mem; uint64_t size; int slot; _Atomic int native;
    pthread_mutex_t mu; pthread_cond_t cv;
    uint32_t *readers; int active_readers;
    cv_retired *retired;
} cv_pool;   // mem, size: the game's pool memory; native: a handle was asked for (RGBA kept in mem); slot: its place in g_cv_pools + 1
typedef struct { uint32_t magic, dec, idx, gen; } cv_sync;   // nn::gs::NativeSyncHandle (16 bytes)
enum { CV_VP8, CV_VP9, CV_H264, CV_AV1 };
static const char *const k_cv_name[] = {"VP8", "VP9", "H.264", "AV1"};
typedef struct {
    uint32_t magic, id; pthread_mutex_t mu, dec_mu; mvpx *vpx; int vpx_ok; void *event; uint64_t submits, pictures;   // lock order: dec_mu -> mu (and g_cv_mu -> mu); dec_mu serializes codec backends while mu stays free for acq/rel/props
    int codec; uint16_t w, h; mavc *avc; uint8_t *csd; size_t csd_n;   // H.264: VideoToolbox and the parameter sets Initialize gave
    mav1 *av1;   // AV1: VideoToolbox, or dav1d where the Mac has no AV1 decoder (hle_movie_av1.c; the iOS build has no dav1d)
    movie_vt_control vt;
    struct { cv_pool *pool; uint32_t pidx; int reg, filled; uint32_t gen, filled_gen; uint16_t w, h; int64_t ts; uint8_t eos; } buf[CV_BUFS];
    cv_pool *last_pool;                       // most recently registered image pool (cleared on pool finalize; drained in cv_dec_reset)
    uint32_t fifo[CV_BUFS], fhead, fcount;    // acquirable indices
    uint32_t pend[CV_BUFS], phead, pcount;    // released, waiting for a picture
    vpx_image_t *held[CV_HOLD]; int64_t held_ts[CV_HOLD]; uint8_t held_eos[CV_HOLD]; int nheld;
    int eos_pending;
    // Pacing (CV_PACE above): the movie clock, in the pictures' time (ns), and the guest time it last moved at; the last picture handed out; a released buffer waits for a picture
    // pace_on: a picture of this clock was handed out (pace_first the first, pace_last the latest); pace_run: the player gave one of them back and the clock runs
    int pace, pace_on, pace_run, pace_wait; int64_t pace_clock, pace_first, pace_last; uint64_t pace_t;
    int64_t ts_first, ts_last; uint64_t ts_n;   // the decoded pictures' times in this stream (its picture rate)
    uint64_t mv_out, mv_skip, mv_itv;           // this movie's pictures handed out and skipped, and its picture interval (ns; 0 = not known), for its pace line
    int mv_sig, mv_logs;                        // this decoder raised the movie signal (hle_movie.c), which its end drops; its pace lines so far
    uint64_t last_activity_ns;                  // now_ns() of last submit or release (for idle memory pressure trimming)
    int at_eos;                                 // 1 once end-of-stream has been delivered
} cv_dec;
static _Atomic int g_cv_sig;   // decoders raising the movie signal: the last one to stop drops it (the title movie's decoder ending must not end the next one's movie)

static cv_dec *g_cv[16];
static pthread_mutex_t g_cv_mu = PTHREAD_MUTEX_INITIALIZER;   // lock order: g_cv_mu, then a decoder's mu, then g_spt_mu
static _Atomic uint64_t g_cv_reset_ns, g_cv_poolfin_ns;   // the last stop or flush of a decoder, the last image pool finalized (now_ns; dm_movie_state)

static cv_dec *cv_of(void *t) { cv_dec *d = t ? *(cv_dec **)t : NULL; return d && d->magic == CV_MAGIC ? d : NULL; }
static cv_pool *pool_of(const void *t) { cv_pool *p = t ? *(cv_pool *const *)t : NULL; return p && p->magic == CV_MAGIC ? p : NULL; }

// Zero-copy VideoToolbox CVPixelBuffer wrapper stored in vpx_image_t::fb_priv (no pixel lock or copy at decode time; mapped on demand when pixels are read)
static vpx_image_t *cv_img_from_pb(CVPixelBufferRef pb, vpx_color_space_t cs, vpx_color_range_t range) {
    if (!pb) return NULL;
    unsigned w = (unsigned)CVPixelBufferGetWidthOfPlane(pb, 0);
    unsigned h = (unsigned)CVPixelBufferGetHeightOfPlane(pb, 0);
    if (!w || !h) { w = (unsigned)CVPixelBufferGetWidth(pb); h = (unsigned)CVPixelBufferGetHeight(pb); }
    if (!w || !h) return NULL;
    vpx_image_t *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->fmt = VPX_IMG_FMT_NV12;
    c->cs = cs;
    c->range = range;
    c->w = c->d_w = w;
    c->h = c->d_h = h;
    c->bit_depth = 8;
    c->bps = 12;
    c->x_chroma_shift = c->y_chroma_shift = 1;
    c->self_allocd = 1;
    c->fb_priv = (void *)CVPixelBufferRetain(pb);
    return c;
}
static void cv_img_free(vpx_image_t *im) {
    if (!im) return;
    if (im->fb_priv) {
        CVPixelBufferRelease((CVPixelBufferRef)im->fb_priv);
        im->fb_priv = NULL;
        free(im);
        return;
    }
    vpx_img_free(im);
}
static int cv_img_map(const vpx_image_t *im, vpx_image_t *view) {
    if (!im || !view) return 0;
    *view = *im;
    if (!im->fb_priv) return 1;
    CVPixelBufferRef pb = (CVPixelBufferRef)im->fb_priv;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return 0;
    uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    uint8_t *uv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    if (!y || !uv) { CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly); return 0; }
    view->planes[0] = y;
    view->planes[1] = uv;
    view->planes[2] = uv + 1;
    view->stride[0] = (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    view->stride[1] = view->stride[2] = (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    return 1;
}
static void cv_img_unmap(const vpx_image_t *im) {
    if (im && im->fb_priv) CVPixelBufferUnlockBaseAddress((CVPixelBufferRef)im->fb_priv, kCVPixelBufferLock_ReadOnly);
}
static const vpx_image_t *pool_img_acquire(cv_pool *p, uint32_t i) {
    if (!p || i >= p->count) return NULL;
    pthread_mutex_lock(&p->mu);
    const vpx_image_t *im = p->img ? p->img[i] : NULL;
    if (im) {
        if (p->readers) p->readers[i]++;
        p->active_readers++;
    }
    pthread_mutex_unlock(&p->mu);
    return im;
}
static void pool_img_release(cv_pool *p, uint32_t i) {
    if (!p || i >= p->count) return;
    cv_retired *dead = NULL;
    pthread_mutex_lock(&p->mu);
    if (p->readers && p->readers[i] > 0) p->readers[i]--;
    if (p->active_readers > 0) p->active_readers--;
    if (p->active_readers == 0) {
        dead = p->retired;
        p->retired = NULL;
        pthread_cond_broadcast(&p->cv);
    }
    pthread_mutex_unlock(&p->mu);
    while (dead) {
        cv_retired *n = dead->next;
        cv_img_free(dead->im);
        free(dead);
        dead = n;
    }
}
static void pool_img_swap(cv_pool *p, uint32_t i, vpx_image_t *new_im) {
    if (!p || !p->img || i >= p->count) { cv_img_free(new_im); return; }
    vpx_image_t *old = NULL;
    pthread_mutex_lock(&p->mu);
    old = p->img[i];
    p->img[i] = new_im;
    if (old && p->readers && p->readers[i] > 0) {
        cv_retired *node = malloc(sizeof *node);
        if (node) {
            node->im = old;
            node->next = p->retired;
            p->retired = node;
            old = NULL;
        } else {
            while (p->readers[i] > 0) pthread_cond_wait(&p->cv, &p->mu);
        }
    }
    pthread_mutex_unlock(&p->mu);
    if (old) cv_img_free(old);
}
static void pool_clear_imgs(cv_pool *p) {
    if (!p || !p->img) return;
    for (uint32_t j = 0; j < p->count; j++) pool_img_swap(p, j, NULL);
}

static vpx_image_t *img_copy(const vpx_image_t *im) {   // an owned I420 copy of a decoded picture, libvpx's I420 or VideoToolbox's NV12 (their buffers are reused by the next decode)
    if (!im || !im->d_w || !im->d_h || !im->planes[0] || !im->planes[1] || (im->fmt != VPX_IMG_FMT_NV12 && !im->planes[2])) return NULL;
    vpx_image_t *c = vpx_img_alloc(NULL, VPX_IMG_FMT_I420, im->d_w, im->d_h, 1);
    if (!c) return NULL;
    c->cs = im->cs; c->range = im->range;
    if (im->fmt == VPX_IMG_FMT_NV12) {
        for (unsigned y = 0; y < im->d_h; y++) memcpy(c->planes[0] + (size_t)y * c->stride[0], im->planes[0] + (size_t)y * im->stride[0], im->d_w);
        unsigned cw = (im->d_w + 1) / 2;
        for (unsigned y = 0; y < (im->d_h + 1) / 2; y++) {
            const uint8_t *uv = im->planes[1] + (size_t)y * im->stride[1]; uint8_t *u = c->planes[1] + (size_t)y * c->stride[1], *v = c->planes[2] + (size_t)y * c->stride[2];
            unsigned x = 0;
#if defined(__aarch64__)
            for (; x + 16 <= cw; x += 16) {
                uint8x16x2_t p = vld2q_u8(uv + 2 * x);
                vst1q_u8(u + x, p.val[0]);
                vst1q_u8(v + x, p.val[1]);
            }
#endif
            for (; x < cw; x++) { u[x] = uv[2 * x]; v[x] = uv[2 * x + 1]; }
        }
        return c;
    }
    for (int p = 0; p < 3; p++) {
        unsigned w = p ? (im->d_w + 1) / 2 : im->d_w, h = p ? (im->d_h + 1) / 2 : im->d_h;
        for (unsigned y = 0; y < h; y++) memcpy(c->planes[p] + (size_t)y * c->stride[p], im->planes[p] + (size_t)y * im->stride[p], w);
    }
    return c;
}

// Sync point events (nn::syncpt::sdk): the player's worker waits on one (in a MultiWait) for the sync handle of the picture it expects. Their library is set up by the graphics
// initialisation the host replaces, so CreateSyncPointEvent jumped through its null table (pc 0). The event type (0x80 bytes in Bananza's layout) holds a SystemEvent the host
// binds at +0 (0x30 bytes) and the awaited handle at +0x40; an armed one is signalled when its buffer is filled
typedef struct { uint32_t magic, armed; cv_sync want; } cv_spt;
#define SPT(e) ((cv_spt *)((uint8_t *)(e) + 0x40))
static void *g_spt[64];   // armed events (g_spt_mu)
static pthread_mutex_t g_spt_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_spt_armed;
static bool sync_reached(const cv_sync *s);
static void spt_fire(cv_dec *d, uint32_t i) {   // buffer i of d filled: signal the events waiting for it (decoder lock held)
    // Dekker pair with h_spt_request (seq_cst fetch_add before sync_reached): skip g_spt_mu lock + 64-slot scan when 0 armed.
    atomic_thread_fence(memory_order_seq_cst);
    if (!atomic_load_explicit(&g_spt_armed, memory_order_seq_cst)) return;
    pthread_mutex_lock(&g_spt_mu);
    for (int k = 0; k < 64; k++) { void *e = g_spt[k]; cv_spt *t = e ? SPT(e) : NULL;
        if (t && t->want.dec == d->id && t->want.idx == i && d->buf[i].filled_gen >= t->want.gen) {
            t->armed = 0; g_spt[k] = NULL;
            atomic_fetch_sub_explicit(&g_spt_armed, 1, memory_order_release);
            hle_signal_system_event(e);
        } }
    pthread_mutex_unlock(&g_spt_mu);
}
static void spt_unarm(void *e) {
    if (atomic_load_explicit(&g_spt_armed, memory_order_acquire) > 0) {
        pthread_mutex_lock(&g_spt_mu);
        for (int k = 0; k < 64; k++) if (g_spt[k] == e) {
            g_spt[k] = NULL;
            atomic_fetch_sub_explicit(&g_spt_armed, 1, memory_order_release);
        }
        pthread_mutex_unlock(&g_spt_mu);
    }
    SPT(e)->armed = 0;
}

// A native image: one picture's RGBA in the pool's memory, tight rows when 4 w is on the 64-byte stride NVN's linear textures take, and each picture on a 16 KB page, as a Metal buffer over it needs
#define CV_NATIVE_ALIGN 0x4000ull
static uint32_t native_stride(uint32_t w) { return (w * 4 + 63) & ~63u; }
static uint64_t native_size(uint32_t w, uint32_t h) { return ((uint64_t)native_stride(w) * h + CV_NATIVE_ALIGN - 1) & ~(CV_NATIVE_ALIGN - 1); }
__attribute__((weak)) int mtl_cv_nv12_to_rgba_try(
    void *cv_pb, uint32_t src_w, uint32_t src_h,
    void *dst_mem, uint32_t dst_w, uint32_t dst_h, uint32_t dst_stride,
    int cs_code, int full_range);

static void pool_native_write(cv_pool *p, uint32_t i, const vpx_image_t *im) {
    uint64_t ns = native_size(p->w, p->h);
    if (!p->native || !p->mem || !ns || i >= p->count || (uint64_t)i + 1 > p->size / ns) return;
    uint8_t *dst = p->mem + (uint64_t)i * ns;
    uint32_t stride = native_stride(p->w);
    if (im && im->fb_priv && mtl_cv_nv12_to_rgba_try) {
        int cs_code = (im->cs == VPX_CS_BT_2020) ? 3 : (im->cs == VPX_CS_BT_709) ? 2 : (im->cs == VPX_CS_UNKNOWN) ? 0 : 1;
        int full = (im->range == VPX_CR_FULL_RANGE) ? 1 : 0;
        if (mtl_cv_nv12_to_rgba_try(im->fb_priv, im->d_w, im->d_h, dst, p->w, p->h, stride, cs_code, full)) {
            return;
        }
    }
    vpx_image_t view;
    if (!cv_img_map(im, &view)) return;
    md_rgba_strided(&view, dst, p->w, p->h, stride);
    cv_img_unmap(im);
}
// Pictures and end of stream into the released buffers, in order (decoder lock held). The event says a packet can come: it rises when one was taken (took) or room came back, not at every release.
// Mario Tennis Fever's player counts each signal as one packet it may send: raised at every release, its count grew while a seek held back the samples (a skipped cutscene),
// and the packets it then sent overran CV_HOLD
static void held_drop(cv_dec *d, int n) {   // the oldest n waiting pictures leave the queue (their images are the caller's)
    memmove(d->held, d->held + n, sizeof d->held[0] * (size_t)(CV_HOLD - n)); memmove(d->held_ts, d->held_ts + n, sizeof d->held_ts[0] * (size_t)(CV_HOLD - n));
    memmove(d->held_eos, d->held_eos + n, (size_t)(CV_HOLD - n)); d->nheld -= n;
}
// The stream's picture interval from its decoded pictures' times (ns; 0 = not known or not plausible: not between 2 ms and 1 s). From 8 pictures on: WebM's times are whole
// milliseconds, and the first two of Ocarina of Time's 60 fps movies, 17 ms apart, read as 59 pictures a second
static uint64_t cv_interval(const cv_dec *d) {
    uint64_t itv = d->ts_n >= 8 && d->ts_last > d->ts_first ? ((uint64_t)d->ts_last - (uint64_t)d->ts_first) / (d->ts_n - 1) : 0;
    return itv >= 2000000 && itv <= 1000000000 ? itv : 0;
}
// The movie's end (end of stream, a stop or flush, finalize, times that start again): its pace line with the pictures handed out, their rate and those skipped, and the movie
// signal dropped (decoder lock held). The next picture starts the clock again
static void pace_log(cv_dec *d, const char *why) {
    if (d->mv_sig) { d->mv_sig = 0; if (atomic_fetch_sub(&g_cv_sig, 1) == 1) dm_movie_stopped(); }
    if (d->mv_out && d->mv_logs++ < CV_PACE_LOGS) LOG("[codec] %s decoder %u: movie paced%s (%s): %llu pictures handed out, %.2f pictures/s, %llu skipped by the pictures' times", k_cv_name[d->codec], d->id,
                       d->pace ? "" : " off (DM_CODEC_PACE=0)", why, (unsigned long long)d->mv_out, d->mv_itv ? 1e9 / d->mv_itv : 0.0, (unsigned long long)d->mv_skip);
    d->mv_out = d->mv_skip = d->mv_itv = 0; d->pace_on = d->pace_run = d->pace_wait = 0;
}
// A released buffer asks for the next picture (decoder lock held); had: it held a picture of time cts, which the player is done with. The clock starts at the first picture of
// this clock given back, at its time; then it runs the guest time since the last ask, not while a buffer waits for a picture nor across a gap of CV_PACE_GAP or more, and is
// at least the time of the picture given back
static void pace_ask(cv_dec *d, int had, int64_t cts) {
    if (!d->pace || !d->pace_on) return;
    uint64_t g = guest_ns(), dt = g - d->pace_t;
    d->pace_t = g;
    int mine = had && cts >= d->pace_first && cts <= d->pace_last;   // a picture of this clock (not one of a stream before a flush or before its times started again)
    if (!d->pace_run) { if (mine) { d->pace_run = 1; d->pace_clock = cts; } return; }
    if (!d->pace_wait && dt < CV_PACE_GAP && d->pace_clock <= INT64_MAX - (int64_t)dt) d->pace_clock += (int64_t)dt;
    if (mine && cts > d->pace_clock) d->pace_clock = cts;   // the player is ahead of the clock: it follows
}
// How many of the waiting pictures are older than the clock's (decoder lock held): the newest whose time is at or before it is handed out. Only while their times rise, never past
// an end of stream, and never the last one waiting; none when the next one's time is below the last handed out (a new stream, whose first picture starts a new clock)
static int pace_skip(const cv_dec *d) {
    if (!d->pace || !d->pace_run || d->held_ts[0] < d->pace_last) return 0;
    int k = 0;
    while (k + 1 < d->nheld && !d->held_eos[k] && d->held_ts[k + 1] > d->held_ts[k] && d->held_ts[k + 1] <= d->pace_clock) k++;
    return k;
}
static void pace_out(cv_dec *d, int64_t ts) {   // a picture of time ts handed out (decoder lock held)
    uint64_t g = guest_ns();
    if (d->pace_on && ts < d->pace_last) pace_log(d, "its times started again");   // a new stream without a flush
    if (!d->pace_on) { d->pace_on = 1; d->pace_run = 0; d->pace_first = ts; d->pace_t = g; }   // a new clock: it runs once the player gives a picture back (pace_ask)
    else if (d->pace_wait) d->pace_t = g;   // a wait for this picture is not counted
    d->pace_wait = 0; d->pace_last = ts; d->mv_out++;
    uint64_t itv = cv_interval(d);
    if (itv && ts >= d->ts_first && ts <= d->ts_last) d->mv_itv = itv;   // the estimate is this stream's
    if (d->mv_itv) { if (!d->mv_sig) { d->mv_sig = 1; atomic_fetch_add(&g_cv_sig, 1); } dm_movie_picture(d->mv_itv); }   // the frame step's movie signal, with the picture rate (hle_movie.c)
}
static void cv_trim_idle_codec_locked(cv_dec *d, int has_dec_mu) {
    if (!d || d->nheld != 0 || d->eos_pending) return;
    if (!has_dec_mu && pthread_mutex_trylock(&d->dec_mu) != 0) return;
    if (d->codec == CV_H264 && d->avc) {
        void (*trim_fn)(mavc *) = mavc_trim_idle;
        if (trim_fn) trim_fn(d->avc);
    } else if (d->codec == CV_AV1 && d->av1) {
        mav1_reset(d->av1);
    } else if (d->vpx) {
        mvpx_reset(d->vpx);
    }
    if (!has_dec_mu) pthread_mutex_unlock(&d->dec_mu);
}
static void drain(cv_dec *d, int took, int has_dec_mu) {
    int before = d->nheld;
    while (d->pcount && (d->nheld || d->eos_pending)) {
        uint32_t i = d->pend[d->phead]; d->phead = (d->phead + 1) % CV_BUFS; d->pcount--;
        typeof(d->buf[0]) *b = &d->buf[i];
        if (d->nheld) {
            int skip = pace_skip(d);
            for (int k = 0; k < skip; k++) cv_img_free(d->held[k]);
            if (skip) { held_drop(d, skip); d->mv_skip += (uint64_t)skip; }
            vpx_image_t *im = d->held[0]; int64_t ts = d->held_ts[0]; uint8_t eos = d->held_eos[0];
            held_drop(d, 1);
            b->w = (uint16_t)im->d_w; b->h = (uint16_t)im->d_h; b->ts = ts; b->eos = eos;
            if (b->pool && b->pidx < b->pool->count) {
                if (atomic_load_explicit(&b->pool->native, memory_order_relaxed)) {
                    pool_native_write(b->pool, b->pidx, im);
                    pool_img_swap(b->pool, b->pidx, NULL);
                    cv_img_free(im);   // native pool already converted into RGBA in pool->mem: release CVPixelBuffer immediately
                } else {
                    pool_img_swap(b->pool, b->pidx, im);
                }
            } else {
                cv_img_free(im);
            }
            if (!d->pictures++) LOG("[codec] %s decoder %u: first picture %ux%u into buffer %u", k_cv_name[d->codec], d->id, b->w, b->h, i);
            pace_out(d, ts);
        } else { b->w = b->h = 0; b->ts = 0; b->eos = 1; d->eos_pending = 0; }
        if (b->eos) {   // a VP9 decoder also says what decoded the stream and how many streams VideoToolbox gave over to libvpx (hle_movie_vp9.c)
            char vp9[80] = ""; if (d->codec == CV_VP9 && d->vpx) snprintf(vp9, sizeof vp9, " (%s; %u fallback(s) to libvpx)", mvpx_backend(d->vpx), mvpx_fallbacks(d->vpx));
            LOG("[codec] %s decoder %u: end of stream after %llu pictures%s", k_cv_name[d->codec], d->id, (unsigned long long)d->pictures, vp9); pace_log(d, "end of stream");
            d->at_eos = 1;
            cv_trim_idle_codec_locked(d, has_dec_mu);
        }
        b->filled = 1; b->filled_gen = b->gen;
        spt_fire(d, i);
    }
    if (d->pcount && d->pace_on) d->pace_wait = 1;   // a released buffer has no picture yet: the clock waits with it
    if (d->event) { if (d->nheld >= CV_READY) hle_clear_system_event(d->event); else if (took || before >= CV_READY) hle_signal_system_event(d->event); }
}

HLE_FORCE("_ZN2nn5codec5video10InitializeEv", "the decoder service is the host's (hle_codec_video.c)", Result, h_cv_init, void) { return 0; }
HLE_FORCE("_ZN2nn5codec5video8FinalizeEv", "the decoder service is the host's", Result, h_cv_fin, void) { return 0; }

HLE_FORCE("_ZN2nn5codec25MakeDecodeImagePreferenceEttNS0_24VideoDecoderOutputFormatENS0_9CodecModeE", "the preference only carries the size and format to the host's pool",
          cv_pref, h_cv_pref, uint16_t w, uint16_t h, uint32_t fmt, uint32_t mode) {
    return (cv_pref){w, h, fmt, mode, CV_MAGIC, {0, 0}};
}
HLE_FORCE("_ZN2nn5codec25MakeDecodeImagePreferenceEttNS0_24VideoDecoderOutputFormatENS0_15ImageTilingModeE", "the preference only carries the size and format to the host's pool (SDK 22's name)",
          cv_pref, h_cv_pref22, uint64_t w, uint64_t h, uint32_t fmt, uint32_t tiling) {
    return (cv_pref){(uint16_t)w, (uint16_t)h, fmt, tiling, CV_MAGIC, {0, 0}};
}
HLE_FORCE("_ZN2nn5codec31CalculateDecoderImagePoolBufferEPmS1_RKNS0_27VideoDecoderImagePreferenceEj", "pool memory: room for RGBA pictures (a native image's texture is made over it; otherwise the host keeps its own copies)",
          Result, h_cv_poolsize, uint64_t *size, uint64_t *align, const cv_pref *p, uint32_t n) {
    *size = native_size(p->w, p->h) * (n ? n : 1); *align = CV_NATIVE_ALIGN;
    return 0;
}
static cv_pool *g_cv_pools[256];   // what a native image handle names (g_cv_mu): (slot + 1) << 8 | picture
static Result cv_pool_init(void *t, void *mem, uint64_t size, const cv_pref *p, uint32_t n) {
    if (!t || !p || n > 65536u) return CV_R(2004);
    uint32_t cnt = n ? n : 1;
    cv_pool *o = calloc(1, sizeof *o);
    if (!o) return CV_R(2004);
    o->img = calloc(cnt, sizeof *o->img);
    o->readers = calloc(cnt, sizeof *o->readers);
    if (!o->img || !o->readers) { free(o->readers); free(o->img); free(o); return CV_R(2004); }
    pthread_mutex_init(&o->mu, NULL);
    pthread_cond_init(&o->cv, NULL);
    o->magic = CV_MAGIC; o->w = p->w; o->h = p->h; o->fmt = p->fmt; o->count = cnt; o->mem = mem; o->size = size;
    *(cv_pool **)t = o;
    static int once; if (!once++) LOG("[codec] image pool %ux%u format %u, tiling or mode %u, %u picture(s): the host keeps the decoded pictures", p->w, p->h, p->fmt, p->mode, o->count);
    return 0;
}
HLE_FORCE("_ZN2nn5codec26InitializeDecoderImagePoolEPNS0_25VideoDecoderImagePoolTypeEPvmRKNS0_27VideoDecoderImagePreferenceEjNS0_9CodecModeE", "a host pool of decoded pictures",
          Result, h_cv_pool, void *t, void *mem, uint64_t size, const cv_pref *p, uint32_t n, uint32_t mode) { (void)mode; return cv_pool_init(t, mem, size, p, n); }
HLE_FORCE("_ZN2nn5codec26InitializeDecoderImagePoolEPNS0_25VideoDecoderImagePoolTypeEPvmRKNS0_27VideoDecoderImagePreferenceEj", "a host pool of decoded pictures (SDK 22's name)",
          Result, h_cv_pool22, void *t, void *mem, uint64_t size, const cv_pref *p, uint32_t n) { return cv_pool_init(t, mem, size, p, n); }
HLE_FORCE("_ZN2nn5codec24FinalizeDecoderImagePoolEPNS0_25VideoDecoderImagePoolTypeE", "frees the host pool", void, h_cv_poolfin, void *t) {
    cv_pool *p = pool_of(t); if (!p) return;
    pthread_mutex_lock(&g_cv_mu);   // a decoder still holding a buffer of this pool keeps it, with no pool to write its picture into
    for (int k = 0; k < 16; k++) if (g_cv[k]) { pthread_mutex_lock(&g_cv[k]->mu); for (int i = 0; i < CV_BUFS; i++) if (g_cv[k]->buf[i].pool == p) g_cv[k]->buf[i].pool = NULL; if (g_cv[k]->last_pool == p) g_cv[k]->last_pool = NULL; pthread_mutex_unlock(&g_cv[k]->mu); }
    if (p->slot) g_cv_pools[p->slot - 1] = NULL;
    pthread_mutex_unlock(&g_cv_mu);
    pthread_mutex_lock(&p->mu);
    while (p->active_readers > 0) pthread_cond_wait(&p->cv, &p->mu);
    cv_retired *dead = p->retired;
    p->retired = NULL;
    pthread_mutex_unlock(&p->mu);
    while (dead) { cv_retired *n = dead->next; cv_img_free(dead->im); free(dead); dead = n; }
    for (uint32_t i = 0; i < p->count; i++) if (p->img[i]) cv_img_free(p->img[i]);
    pthread_cond_destroy(&p->cv); pthread_mutex_destroy(&p->mu);
    free(p->readers); free(p->img); p->magic = 0; free(p); *(cv_pool **)t = NULL;
    atomic_store_explicit(&g_cv_poolfin_ns, now_ns(), memory_order_relaxed);
}
HLE_FORCE("_ZN2nn5codec36GetDecoderImagePoolNativeImageHandleEPKNS0_25VideoDecoderImagePoolTypeEj", "a handle the host's nvnNativeImage knows; the pool keeps its pictures as RGBA from now on",
          uint32_t, h_cv_native, const void *t, uint32_t i) {
    cv_pool *p = pool_of(t); if (!p || i >= p->count || i > 0xffu) return 0;
    pthread_mutex_lock(&g_cv_mu);
    if (!p->slot) for (int k = 0; k < 256; k++) if (!g_cv_pools[k]) { g_cv_pools[k] = p; p->slot = k + 1; break; }
    pthread_mutex_unlock(&g_cv_mu);
    if (!p->slot) { static int once; if (!once++) LOG("[RED] nn::codec: more than 256 pools with native images"); return 0; }
    p->native = 1;
    return (uint32_t)p->slot << 8 | i;
}
// Blank native images: a picture the system would fill that the host has no source for (GameChat's camera pictures, hle_misc.c), all zeros. Their handles have the top bit set, apart from
// the decoder pools' (slot << 8 | image). The storage holds any uncompressed format up to 16 bytes a pixel, as the texture's format is known only when the game makes it
#define BLANK_MAX 32
static struct { uint32_t w, h; uint8_t *mem; uint64_t size; } g_blank[BLANK_MAX];
static uint32_t blank_stride(uint32_t w) { return w > (UINT32_MAX - 63u) / 16u ? 0 : (w * 16u + 63u) & ~63u; }
uint32_t dm_native_image_blank(uint32_t w, uint32_t h) {   // a blank image's handle; 0 when there is no room
    uint32_t st = blank_stride(w);
    if (!w || !h || !st || (uint64_t)h > (UINT64_MAX - CV_NATIVE_ALIGN) / st) return 0;
    uint64_t size = ((uint64_t)st * h + CV_NATIVE_ALIGN - 1) & ~(CV_NATIVE_ALIGN - 1);
    void *mem = size ? mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0) : MAP_FAILED;
    if (mem == MAP_FAILED) return 0;
    pthread_mutex_lock(&g_cv_mu);
    uint32_t k = 0; while (k < BLANK_MAX && g_blank[k].mem) k++;
    if (k < BLANK_MAX) { g_blank[k].w = w; g_blank[k].h = h; g_blank[k].mem = mem; g_blank[k].size = size; }
    pthread_mutex_unlock(&g_cv_mu);
    if (k == BLANK_MAX) { munmap(mem, size); LOG("[RED] native images: more than %d blank images", BLANK_MAX); return 0; }
    return 0x80000000u | (k + 1);
}
void dm_native_image_blank_free(uint32_t handle) {   // a texture on it must be finalized first, as on the console
    uint32_t k = (handle & 0x7fffffffu) - 1;
    if (!(handle >> 31) || k >= BLANK_MAX) return;
    pthread_mutex_lock(&g_cv_mu);
    uint8_t *mem = g_blank[k].mem; uint64_t size = g_blank[k].size; memset(&g_blank[k], 0, sizeof g_blank[k]);
    pthread_mutex_unlock(&g_cv_mu);
    if (mem) munmap(mem, size);
}
// A native image handle's picture for hle_nvn.c: 1 and its memory, size and layout; 0 for a handle no pool or blank image holds
int dm_native_image(uint32_t handle, uint8_t **mem, uint64_t *size, uint32_t *w, uint32_t *h, uint32_t *stride) {
    uint32_t slot = handle >> 8, i = handle & 0xff; int ok = 0;
    pthread_mutex_lock(&g_cv_mu);
    uint32_t k = (handle & 0x7fffffffu) - 1;
    if (handle >> 31 && k < BLANK_MAX && g_blank[k].mem) {
        *mem = g_blank[k].mem; *size = g_blank[k].size; *w = g_blank[k].w; *h = g_blank[k].h; *stride = blank_stride(g_blank[k].w);
        pthread_mutex_unlock(&g_cv_mu); return 1;
    }
    cv_pool *p = slot && slot <= 256 ? g_cv_pools[slot - 1] : NULL;
    uint64_t ns = p ? native_size(p->w, p->h) : 0;
    if (p && p->mem && ns && i < p->count && (uint64_t)i + 1 <= p->size / ns) {
        *mem = p->mem + (uint64_t)i * ns; *size = ns; *w = p->w; *h = p->h; *stride = native_stride(p->w); ok = 1;
    }
    pthread_mutex_unlock(&g_cv_mu);
    return ok;
}
HLE_FORCE("_ZN2nn5codec29ReadDecoderOutputImageRgbaHdrEPKNS0_25VideoDecoderImagePoolTypeEjttttPvmm", "HDR pictures are not served: black",
          Result, h_cv_rgbahdr, const void *t, uint32_t i, uint64_t x, uint64_t y, uint64_t w, uint64_t h, void *dst, uint64_t stride, uint64_t size) {
    (void)t; (void)i; (void)x; (void)y; (void)w; (void)h; (void)stride;
    static int once; if (!once++) LOG("[RED] nn::codec::ReadDecoderOutputImageRgbaHdr: HDR pictures are not served, black");
    if (dst && size) memset(dst, 0, size); return 0;
}
// The picture of pool image i (the region x, y, w, h; Bananza reads it whole) as RGBA or as NV12
HLE_FORCE("_ZN2nn5codec26ReadDecoderOutputImageRgbaEPKNS0_25VideoDecoderImagePoolTypeEjttttPvmm", "converts the host's picture (md_rgba)",
          Result, h_cv_rgba, const void *t, uint32_t i, uint16_t x, uint16_t y, uint16_t w, uint16_t h, void *dst, uint64_t stride, uint64_t size) {
    if (!dst) return CV_R(2004);
    cv_pool *p = pool_of(t);
    const vpx_image_t *im = pool_img_acquire(p, i);
    if (!im) { memset(dst, 0, size); return 0; }
    if (x || y || stride != (uint64_t)w * 4 || size < (uint64_t)w * h * 4) {
        static int once; if (!once++) LOG("[RED] nn::codec::ReadDecoderOutputImageRgba: region %u,%u stride %llu: only whole tight pictures are served", x, y, (unsigned long long)stride);
        pool_img_release(p, i);
        return 0;
    }
    vpx_image_t view;
    if (!cv_img_map(im, &view)) { memset(dst, 0, size); pool_img_release(p, i); return 0; }
    md_rgba(&view, dst, w, h);
    cv_img_unmap(im);
    pool_img_release(p, i);
    return 0;
}
HLE_FORCE("_ZN2nn5codec26ReadDecoderOutputImageNv12EPKNS0_25VideoDecoderImagePoolTypeEjttttPvmmS4_mm", "converts the host's picture (md_nv12_planes)",
          Result, h_cv_nv12, const void *t, uint32_t i, uint16_t x, uint16_t y, uint16_t w, uint16_t h, void *ydst, uint64_t ystride, uint64_t ysize, void *uvdst, uint64_t uvstride, uint64_t uvsize) {
    if (!ydst || !uvdst) return CV_R(2004);
    if (x || y || ystride < w || uvstride < w || (h && ystride > ysize / h) || ((h / 2) && uvstride > uvsize / (h / 2))) {
        static int once; if (!once++) LOG("[RED] nn::codec::ReadDecoderOutputImageNv12: region %u,%u strides %llu / %llu: invalid dimensions or strides", x, y, (unsigned long long)ystride, (unsigned long long)uvstride);
        return 0;
    }
    cv_pool *p = pool_of(t);
    const vpx_image_t *im = pool_img_acquire(p, i);
    if (!im) { memset(ydst, 16, ysize); memset(uvdst, 128, uvsize); return 0; }
    vpx_image_t view;
    if (!cv_img_map(im, &view)) { memset(ydst, 16, ysize); memset(uvdst, 128, uvsize); pool_img_release(p, i); return 0; }
    md_nv12_planes(&view, ydst, (size_t)ystride, uvdst, (size_t)uvstride, w, h);
    cv_img_unmap(im);
    pool_img_release(p, i);
    return 0;
}

// One host decoder for every codec the SDK has a decoder type for (Vp8 / Vp9 / H264 / Av1DecoderType: the same layout, its event at +8 in the SDK, all calls taken over here):
// VP8 and VP9 through libvpx, H.264 through VideoToolbox and AV1 through VideoToolbox or dav1d (hle_movie_avc.c, hle_movie_av1.c, whose NV12 pictures are copied into the pool as I420)
static void cv_open(cv_dec *d) {   // (re)creates the codec state: a new stream starts at the next key frame
    if (d->codec == CV_AV1) {
        if (!d->av1) d->av1 = mav1_new(&d->vt); else mav1_reset(d->av1);
        d->vpx_ok = 1;
        return;
    }
    if (d->codec == CV_H264) { if (!d->avc) d->avc = mavc_new(&d->vt); else mavc_drop(d->avc); if (d->csd_n) mavc_param_sets(d->avc, d->csd, d->csd_n); d->vpx_ok = 1; return; }
    // VP8 / VP9: as hle_movie.c makes its own (hle_movie_vp9.c; libvpx through md_vpx_open). With 2 threads and no row threading, Mario Tennis Fever's 2560x1440 60 fps opening
    // decoded too slowly for its player, which stopped the sound for 60-80 ms at a time whenever the picture fell behind
    if (!d->vpx) d->vpx = mvpx_new(d->codec == CV_VP9, d->w, d->h, &d->vt); else mvpx_reset(d->vpx);
    d->vpx_ok = 1;
}
static Result cv_dec_fin(void *t);
static Result cv_dec_init(void *t, int codec, uint16_t w, uint16_t h, uint32_t in, uint32_t out, const void *csd, uint64_t csd_n) {
    if (!t) return CV_R(2004);
    if (cv_of(t)) cv_dec_fin(t);
    cv_dec *d = calloc(1, sizeof *d);
    if (!d) return CV_R(2004);
    d->magic = CV_MAGIC; d->codec = codec; d->w = w; d->h = h; pthread_mutex_init(&d->mu, NULL); pthread_mutex_init(&d->dec_mu, NULL);
    const char *pe = getenv("DM_CODEC_PACE"); d->pace = !(pe && !strcmp(pe, "0"));
    if (csd && csd_n && csd_n < (1u << 20)) {
        d->csd = malloc((size_t)csd_n);
        if (!d->csd) { pthread_mutex_destroy(&d->dec_mu); pthread_mutex_destroy(&d->mu); free(d); return CV_R(2004); }
        memcpy(d->csd, csd, (size_t)csd_n); d->csd_n = (size_t)csd_n;
    }
    cv_open(d);
    pthread_mutex_lock(&g_cv_mu);
    for (int i = 0; i < 16; i++) if (!g_cv[i]) { g_cv[i] = d; d->id = (uint32_t)i + 1; break; }
    pthread_mutex_unlock(&g_cv_mu);
    if (!d->id) die("nn::codec: more than 16 video decoders");
    d->event = (uint8_t *)t + CV_EVENT_OFF; hle_bind_system_event(d->event, 0); hle_signal_system_event(d->event);
    *(cv_dec **)t = d;
    LOG("[codec] %s decoder %u: %ux%u, input format %u, output format %u%s (%s on the host)", k_cv_name[codec], d->id, w, h, in, out,
        d->csd_n ? ", with parameter sets" : "", codec == CV_AV1 ? mav1_backend(d->av1) : codec == CV_H264 ? "VideoToolbox" : mvpx_backend(d->vpx));
    return 0;
}
static Result cv_dec_fin(void *t) {
    cv_dec *d = cv_of(t); if (!d) return 0;
    movie_vt_cancel(&d->vt);   // a submission waiting for the app to become active (hle_movie_vt.h) gives up and lets go of the decoder's lock
    pthread_mutex_lock(&d->dec_mu);
    pthread_mutex_lock(&g_cv_mu); g_cv[d->id - 1] = NULL; pthread_mutex_lock(&d->mu); pthread_mutex_unlock(&d->mu); pthread_mutex_unlock(&g_cv_mu);   // no sync handle lookup is still inside
    pace_log(d, "decoder finalized");
    mvpx_free(d->vpx);
    if (d->avc) mavc_free(d->avc);
    if (d->av1) mav1_free(d->av1);
    for (int i = 0; i < d->nheld; i++) cv_img_free(d->held[i]);
    free(d->csd); d->magic = 0;
    // The submission-ready event goes with the decoder, as in the SDK. Kept, it stayed in the host's bound-event table, so the next decoder initialised in the same memory found its
    // event "bound" and was not given one: the game had cleared that memory, and nn::os aborted on the uninitialised event (Donkey Kong Bananza, its second movie)
    static void (*destroy)(void *); if (!destroy && !(destroy = guest_sym("_ZN2nn2os18DestroySystemEventEPNS0_15SystemEventTypeE"))) die("nn::os::DestroySystemEvent missing");
    destroy(d->event);
    pthread_mutex_unlock(&d->dec_mu);
    pthread_mutex_destroy(&d->dec_mu); pthread_mutex_destroy(&d->mu); free(d); *(cv_dec **)t = NULL;
    return 0;
}
static void cv_drop_index(uint32_t *q, uint32_t *head, uint32_t *count, uint32_t cap, uint32_t i) {   // removes i from a ring of indices, keeping the others' order
    uint32_t n = 0, tmp[CV_BUFS];
    for (uint32_t k = 0; k < *count; k++) { uint32_t v = q[(*head + k) % cap]; if (v != i) tmp[n++] = v; }
    for (uint32_t k = 0; k < n; k++) q[k] = tmp[k];
    *head = 0; *count = n;
}
static Result cv_dec_reg(void *t, uint32_t i, void *pool, uint32_t pidx) {
    cv_dec *d = cv_of(t); if (!d || i >= CV_BUFS) { LOG("[RED] nn::codec::Register…DecoderBuffer index %u", i); return CV_R(2004); }
    pthread_mutex_lock(&d->mu);
    uint32_t ng = d->buf[i].gen + 1u;
    d->buf[i].pool = pool_of(pool); if (d->buf[i].pool) d->last_pool = d->buf[i].pool; d->buf[i].pidx = pidx; d->buf[i].reg = 1; d->buf[i].filled = 0; d->buf[i].gen = ng ? ng : 1u; d->buf[i].filled_gen = 0;
    cv_drop_index(d->pend, &d->phead, &d->pcount, CV_BUFS, i);
    if (d->pcount < CV_BUFS) { d->pend[(d->phead + d->pcount) % CV_BUFS] = i; d->pcount++; }
    cv_drop_index(d->fifo, &d->fhead, &d->fcount, CV_BUFS, i);
    if (d->fcount < CV_BUFS) { d->fifo[(d->fhead + d->fcount) % CV_BUFS] = i; d->fcount++; } else LOG("[RED] nn::codec: acquirable queue full at register %u", i);
    drain(d, 0, 0);
    pthread_mutex_unlock(&d->mu);
    return 0;
}
static Result cv_dec_unreg(void *t, uint32_t i) {   // the buffer leaves the decoder: no longer acquirable, filled or waited for
    cv_dec *d = cv_of(t); if (!d || i >= CV_BUFS) return CV_R(2004);
    pthread_mutex_lock(&d->mu);
    uint32_t ng = d->buf[i].gen + 1u;
    d->buf[i].reg = 0; d->buf[i].filled = 0; d->buf[i].pool = NULL; d->buf[i].gen = ng ? ng : 1u;
    cv_drop_index(d->fifo, &d->fhead, &d->fcount, CV_BUFS, i); cv_drop_index(d->pend, &d->phead, &d->pcount, CV_BUFS, i);
    pthread_mutex_unlock(&d->mu);
    return 0;
}
static Result cv_dec_reset(void *t) {   // Stop / Flush: pictures not yet given to a buffer and a pending end of stream are dropped, the decoder starts over at the next key frame
    cv_dec *d = cv_of(t); if (!d) return 0;
    movie_vt_cancel(&d->vt);   // first, without the lock: a submission waiting for the app to become active holds it (hle_movie_vt.h)
    pthread_mutex_lock(&d->dec_mu);
    pthread_mutex_lock(&d->mu);
    for (int i = 0; i < d->nheld; i++) cv_img_free(d->held[i]);
    d->nheld = 0; d->eos_pending = 0; d->at_eos = 0;
    for (int i = 0; i < CV_BUFS; i++) pool_clear_imgs(d->buf[i].pool);
    pool_clear_imgs(d->last_pool);
    pace_log(d, "stopped or flushed"); d->ts_n = 0;   // a new stream: its clock and picture rate start again
    atomic_store_explicit(&g_cv_reset_ns, now_ns(), memory_order_relaxed);
    cv_open(d); movie_vt_continue(&d->vt);
    if (d->event) hle_signal_system_event(d->event);
    pthread_mutex_unlock(&d->mu);
    pthread_mutex_unlock(&d->dec_mu);
    return 0;
}
// A started decoder that has room takes packets, whatever became of the signal Initialize gave. Mario Tennis Fever's player (nro0+0xd19d18) clears that one and drops it while it is not yet started,
// then counts only later signals: with none at Start it never sent a packet, and every movie stayed black, with the game waiting behind it
static Result cv_dec_start(void *t) {
    cv_dec *d = cv_of(t); if (!d) return CV_R(2004);
    pthread_mutex_lock(&d->mu);
    if (d->event && d->nheld < CV_READY) hle_signal_system_event(d->event);
    pthread_mutex_unlock(&d->mu);
    return 0;
}
static Result cv_dec_event(void **out, void *t) { cv_dec *d = cv_of(t); *out = d ? d->event : NULL; return d ? 0 : CV_R(2004); }
static int cv_hold(cv_dec *d, vpx_image_t *c, int64_t ts) {   // a decoded picture waits for a released buffer (decoder lock held); 0 when the host holds no more
    if (d->nheld >= CV_HOLD) { static int n; if (n++ < 4) LOG("[RED] nn::codec %s: a packet gave more pictures than the host holds: one dropped", k_cv_name[d->codec]); cv_img_free(c); return 0; }
    d->held[d->nheld] = c; d->held_ts[d->nheld] = ts; d->held_eos[d->nheld] = 0; d->nheld++;
    if (!d->ts_n || ts < d->ts_last) { d->ts_first = ts; d->ts_n = 0; }   // the stream's first picture, or its times started again
    d->ts_last = ts; d->ts_n++;
    return 1;
}
static vpx_image_t *cv_av1_to_img(const mav1_picture *p) {   // VideoToolbox: zero-copy CVPixelBufferRef; dav1d: owned NV12 copy without NV12->I420 deinterleaving
    if (!p || p->w <= 0 || p->h <= 0) return NULL;
    vpx_color_space_t cs = p->matrix == 2 ? VPX_CS_BT_709 : p->matrix == 5 ? VPX_CS_BT_2020 : VPX_CS_BT_601;
    vpx_color_range_t range = p->full_range ? VPX_CR_FULL_RANGE : VPX_CR_STUDIO_RANGE;
    if (p->pb) return cv_img_from_pb(p->pb, cs, range);
    if (!p->y || !p->uv) return NULL;
    vpx_image_t *c = vpx_img_alloc(NULL, VPX_IMG_FMT_NV12, (unsigned)p->w, (unsigned)p->h, 1);
    if (!c) return NULL;
    c->cs = cs; c->range = range;
    for (int y = 0; y < p->h; y++) memcpy(c->planes[0] + (size_t)y * (size_t)c->stride[0], p->y + (size_t)y * p->ystride, (size_t)p->w);
    size_t uv_row = (size_t)((p->w + 1) / 2) * 2;
    if (uv_row > p->uvstride) uv_row = p->uvstride;
    if (uv_row > (size_t)c->stride[1]) uv_row = (size_t)c->stride[1];
    for (int y = 0; y < (p->h + 1) / 2; y++) memcpy(c->planes[1] + (size_t)y * (size_t)c->stride[1], p->uv + (size_t)y * p->uvstride, uv_row);
    return c;
}
// One packet: decoded at once; its pictures wait for released buffers (end of stream marks the last one, or comes as a buffer of its own).
// A refusal (CV_BUSY, nn::codec 3603) is the decoder's defined answer, not a fault: NintendoSDK_movie's detail::SubmitDecoderInputBuffer turns exactly that result into its
// own retry code 0x7a, which VideoDecoder::DecodeAsync hands back to the player, and aborts on any other failure (Ocarina of Time's subsdk0 +0x10fd20, +0x103840). So it is
// logged plainly; a picture the host has to drop prints its own [RED] line (cv_hold)
static int cv_try_direct_native_locked(cv_dec *d, const vpx_image_t *im, int64_t ts, bool eos) {   // caller holds dec_mu -> mu; writes directly into head pending native slot without img_copy
    if (!im || !im->d_w || !im->d_h || d->nheld != 0 || !d->pcount) return 0;
    uint32_t i = d->pend[d->phead];
    typeof(d->buf[0]) *b = &d->buf[i];
    if (!b->reg || !b->pool || b->pidx >= b->pool->count || !atomic_load_explicit(&b->pool->native, memory_order_relaxed)) return 0;
    d->phead = (d->phead + 1) % CV_BUFS; d->pcount--;
    if (!d->ts_n || ts < d->ts_last) { d->ts_first = ts; d->ts_n = 0; }
    d->ts_last = ts; d->ts_n++;
    b->w = (uint16_t)im->d_w; b->h = (uint16_t)im->d_h; b->ts = ts; b->eos = eos ? 1 : 0;
    pool_native_write(b->pool, b->pidx, im);
    pool_img_swap(b->pool, b->pidx, NULL);
    if (!d->pictures++) LOG("[codec] %s decoder %u: first picture %ux%u into buffer %u", k_cv_name[d->codec], d->id, b->w, b->h, i);
    pace_out(d, ts);
    if (b->eos) {
        char vp9[80] = ""; if (d->codec == CV_VP9 && d->vpx) snprintf(vp9, sizeof vp9, " (%s; %u fallback(s) to libvpx)", mvpx_backend(d->vpx), mvpx_fallbacks(d->vpx));
        LOG("[codec] %s decoder %u: end of stream after %llu pictures%s", k_cv_name[d->codec], d->id, (unsigned long long)d->pictures, vp9); pace_log(d, "end of stream");
        d->at_eos = 1;
        cv_trim_idle_codec_locked(d, 1);
    }
    b->filled = 1; b->filled_gen = b->gen;
    spt_fire(d, i);
    if (d->pcount && d->pace_on) d->pace_wait = 1;
    if (d->event) hle_signal_system_event(d->event);
    return 1;
}
static Result cv_dec_submit_body(uint64_t *out, void *t, const void *data, uint64_t size, int64_t ts, bool eos) {
    cv_dec *d = cv_of(t); if (!d || !out || (size && !data)) return CV_R(2004);
    pthread_mutex_lock(&d->dec_mu);
    pthread_mutex_lock(&d->mu);
    d->last_activity_ns = now_ns();
    d->at_eos = 0;
    if (d->nheld >= CV_HOLD) { static int n; if (n++ < 4) LOG("nn::codec %s: busy (result 3603), a packet refused with %d pictures waiting for a released buffer", k_cv_name[d->codec], d->nheld); if (d->event) hle_clear_system_event(d->event); pthread_mutex_unlock(&d->mu); pthread_mutex_unlock(&d->dec_mu); return CV_BUSY; }
    int codec = d->codec, max_take = CV_HOLD - d->nheld;
    mavc *avc = d->avc; mav1 *av1 = d->av1; mvpx *vpx = d->vpx;
    pthread_mutex_unlock(&d->mu);

    int got = 0, direct_done = 0;
    if (codec == CV_H264 && avc) {   // VideoToolbox reorders: pictures leave in presentation order, all of them at the end of the stream
        if (size > (uint64_t)INT_MAX) { pthread_mutex_unlock(&d->dec_mu); return CV_R(2004); }
        if (size && mavc_decode(avc, data, (int)size, ts / 1000) < 0) {   // with the packet's first bytes: how its NAL units are framed
            static int n; const uint8_t *b = data;
            if (n++ < 4) LOG("[RED] nn::codec H.264: VideoToolbox could not decode a packet (%llu bytes: %02x %02x %02x %02x %02x %02x %02x %02x)", (unsigned long long)size,
                             b[0], size > 1 ? b[1] : 0, size > 2 ? b[2] : 0, size > 3 ? b[3] : 0, size > 4 ? b[4] : 0, size > 5 ? b[5] : 0, size > 6 ? b[6] : 0, size > 7 ? b[7] : 0);
        }
        vpx_image_t *imgs[CV_HOLD]; int64_t pts_ns_arr[CV_HOLD]; int ng = 0;
        struct __CVBuffer *pb = NULL; int bt709 = 0, full = 0; int64_t pts = 0;
        while (ng < max_take && mavc_take_pb(avc, eos, &pb, &bt709, &full, &pts) == 1) {
            int64_t pts_ns = pts > INT64_MAX / 1000 ? INT64_MAX : pts < INT64_MIN / 1000 ? INT64_MIN : pts * 1000;
            vpx_image_t *c = cv_img_from_pb(pb, bt709 ? VPX_CS_BT_709 : VPX_CS_BT_601, full ? VPX_CR_FULL_RANGE : VPX_CR_STUDIO_RANGE);
            CVPixelBufferRelease(pb);
            if (c) { imgs[ng] = c; pts_ns_arr[ng] = pts_ns; ng++; }
        }
        pthread_mutex_lock(&d->mu);
        for (int k = 0; k < ng; k++) got += cv_hold(d, imgs[k], pts_ns_arr[k]);
    } else if (codec == CV_AV1) {
        mav1_picture pic;
        int r = size ? mav1_decode_deferred(av1, data, (size_t)size, &pic) : 0;
        pthread_mutex_lock(&d->mu);
        if (r == 1) {
            if (!pic.pb && pic.y && pic.uv && pic.w > 0 && pic.h > 0) {
                vpx_color_space_t cs = pic.matrix == 2 ? VPX_CS_BT_709 : pic.matrix == 5 ? VPX_CS_BT_2020 : VPX_CS_BT_601;
                vpx_color_range_t range = pic.full_range ? VPX_CR_FULL_RANGE : VPX_CR_STUDIO_RANGE;
                vpx_image_t view = {
                    .fmt = VPX_IMG_FMT_NV12, .cs = cs, .range = range,
                    .w = (unsigned)pic.w, .h = (unsigned)pic.h, .d_w = (unsigned)pic.w, .d_h = (unsigned)pic.h,
                    .bit_depth = 8, .bps = 12, .x_chroma_shift = 1, .y_chroma_shift = 1,
                    .planes = { (unsigned char *)pic.y, (unsigned char *)pic.uv, (unsigned char *)pic.uv + 1, NULL },
                    .stride = { (int)pic.ystride, (int)pic.uvstride, (int)pic.uvstride, 0 },
                };
                if (cv_try_direct_native_locked(d, &view, ts, eos)) { got = 1; direct_done = 1; }
            }
            if (!direct_done) { vpx_image_t *c = cv_av1_to_img(&pic); if (c) got += cv_hold(d, c, ts); }
        }
    } else if (size && vpx) {   // VP8 / VP9: one picture a packet at most (a superframe shows one)
        const vpx_image_t *im = NULL; int r = mvpx_decode_deferred(vpx, data, (size_t)size, &im);
        if (r < 0) { static int n; if (n++ < 4) LOG("[RED] nn::codec %s: %s", k_cv_name[codec], mvpx_error(vpx)); }
        struct __CVBuffer *pb = r > 0 ? mvpx_pixel_buffer(vpx) : NULL;
        pthread_mutex_lock(&d->mu);
        if (r > 0) {
            if (!pb && cv_try_direct_native_locked(d, im, ts, eos)) { got = 1; direct_done = 1; }
            if (!direct_done) {
                vpx_image_t *c = pb ? cv_img_from_pb(pb, im->cs, im->range) : img_copy(im);
                if (c) got += cv_hold(d, c, ts);
            }
        }
    } else {
        pthread_mutex_lock(&d->mu);
    }
    *out = ++d->submits;
    if (!direct_done) {
        if (eos) { if (got) d->held_eos[d->nheld - 1] = 1; else d->eos_pending = 1; }
        drain(d, 1, 1);
    }
    pthread_mutex_unlock(&d->mu);
    pthread_mutex_unlock(&d->dec_mu);
    return 0;
}
static Result cv_dec_submit(uint64_t *out, void *t, const void *data, uint64_t size, int64_t ts, bool eos) {
#ifdef __APPLE__
    void *arp = objc_autoreleasePoolPush();
    Result r = cv_dec_submit_body(out, t, data, size, ts, eos);
    objc_autoreleasePoolPop(arp);
    return r;
#else
    return cv_dec_submit_body(out, t, data, size, ts, eos);
#endif
}
static Result cv_dec_acq(uint32_t *idx, cv_sync *sync, void *t) {
    cv_dec *d = cv_of(t); if (!d) return CV_R(2004);
    pthread_mutex_lock(&d->mu);
    if (!d->fcount) { pthread_mutex_unlock(&d->mu); return CV_NONE; }
    uint32_t i = d->fifo[d->fhead]; d->fhead = (d->fhead + 1) % CV_BUFS; d->fcount--;
    *idx = i; *sync = (cv_sync){CV_SYNC, d->id, i, d->buf[i].gen};
    pthread_mutex_unlock(&d->mu);
    return 0;
}
static void cv_dec_rel(void *t, uint32_t i, cv_sync sync) {
    (void)sync; cv_dec *d = cv_of(t); if (!d || i >= CV_BUFS) { LOG("[RED] nn::codec::Release…DecoderOutputBuffer index %u", i); return; }
    pthread_mutex_lock(&d->mu);
    if (!d->buf[i].reg) { pthread_mutex_unlock(&d->mu); LOG("[RED] nn::codec::Release…DecoderOutputBuffer index %u", i); return; }
    d->last_activity_ns = now_ns();
    int had = d->buf[i].filled && d->buf[i].w; int64_t cts = d->buf[i].ts;   // the picture the player gives back (not an end of stream without one)
    if (d->at_eos && d->nheld == 0 && d->buf[i].pool && d->buf[i].pidx < d->buf[i].pool->count) {
        pool_img_swap(d->buf[i].pool, d->buf[i].pidx, NULL);
    }
    uint32_t ng = d->buf[i].gen + 1u;
    d->buf[i].gen = ng ? ng : 1u; d->buf[i].filled = 0;
    cv_drop_index(d->pend, &d->phead, &d->pcount, CV_BUFS, i);
    if (d->pcount < CV_BUFS) { d->pend[(d->phead + d->pcount) % CV_BUFS] = i; d->pcount++; }
    cv_drop_index(d->fifo, &d->fhead, &d->fcount, CV_BUFS, i);
    if (d->fcount < CV_BUFS) { d->fifo[(d->fhead + d->fcount) % CV_BUFS] = i; d->fcount++; } else LOG("[RED] nn::codec: acquirable queue full at release %u", i);
    pace_ask(d, had, cts);
    drain(d, 0, 0);
    pthread_mutex_unlock(&d->mu);
}
static Result cv_dec_props(uint16_t *w, uint16_t *h, uint16_t *cw, uint16_t *ch, int64_t *ts, bool *eos, void *t, uint32_t i) {
    cv_dec *d = cv_of(t); if (!d || i >= CV_BUFS) return CV_R(2004);
    pthread_mutex_lock(&d->mu);
    int ok = d->buf[i].filled;
    if (ok) { *w = *cw = d->buf[i].w; *h = *ch = d->buf[i].h; *ts = d->buf[i].ts; *eos = d->buf[i].eos != 0; }
    pthread_mutex_unlock(&d->mu);
    return ok ? 0 : CV_NONE;
}
static Result cv_dec_encrypted(void) { static int once; if (!once++) LOG("[RED] nn::codec: an encrypted input buffer: protected streams are not served"); return CV_R(2004); }
// Each decoder type's entry points, by their names in the SDK (the work buffer, the two Initialize overloads, …). H.264's two Initialize overloads end with the stream's parameter
// sets (SPS / PPS: a pointer and a size), which the others do not have: read only for H.264. Past the eight registers the guest's AAPCS64 gives each argument an 8-byte slot where
// Apple's arm64 packs them, so those are declared 64 bits wide. PRAGMATA (SDK 20.5.15) gives its movies' parameter sets only there: none in the stream, whose packets start with
// an SEI, so with them dropped VideoToolbox had no format and every movie stayed black
#define CV_FAMILY(tag, codec, s_work, s_init, s_init2, s_fin, s_reg, s_unreg, s_start, s_stop, s_flush, s_ev, s_sub, s_enc, s_acq, s_rel, s_props) \
    HLE_FORCE(s_work, "the host decoder needs no work memory", Result, h_cv_##tag##work, uint64_t *size, uint64_t *align, uint64_t bs, uint16_t w, uint16_t h) { (void)bs; (void)w; (void)h; *size = 0x1000; *align = 0x1000; return 0; } \
    HLE_FORCE(s_init, "decoded on the host", Result, h_cv_##tag##init, void *t, void *work, uint64_t wsize, uint64_t bs, uint16_t w, uint16_t h, uint32_t refs, uint32_t in, uint64_t out, \
              const void *csd, uint64_t csd_n) { (void)work; (void)wsize; (void)bs; (void)refs; \
        return cv_dec_init(t, codec, w, h, in, (uint32_t)out, codec == CV_H264 ? csd : NULL, codec == CV_H264 ? csd_n : 0); } \
    HLE_FORCE(s_init2, "decoded on the host", Result, h_cv_##tag##init2, void *t, uint64_t bs, uint16_t w, uint16_t h, uint32_t refs, uint32_t in, uint32_t out, const void *csd, uint64_t csd_n) { \
        (void)bs; (void)refs; return cv_dec_init(t, codec, w, h, in, out, codec == CV_H264 ? csd : NULL, codec == CV_H264 ? csd_n : 0); } \
    HLE_FORCE(s_fin, "frees the host decoder", Result, h_cv_##tag##fin, void *t) { return cv_dec_fin(t); } \
    HLE_FORCE(s_reg, "a buffer of the host decoder, acquirable at once", Result, h_cv_##tag##reg, void *t, uint32_t i, void *pool, uint32_t pidx) { return cv_dec_reg(t, i, pool, pidx); } \
    HLE_FORCE(s_unreg, "the buffer leaves the host decoder", Result, h_cv_##tag##unreg, void *t, uint32_t i) { return cv_dec_unreg(t, i); } \
    HLE_FORCE(s_start, "the host decoder decodes on submission; ready for packets from here on", Result, h_cv_##tag##start, void *t) { return cv_dec_start(t); } \
    HLE_FORCE(s_stop, "drops undelivered pictures", Result, h_cv_##tag##stop, void *t) { return cv_dec_reset(t); } \
    HLE_FORCE(s_flush, "drops undelivered pictures", Result, h_cv_##tag##flush, void *t) { return cv_dec_reset(t); } \
    HLE_FORCE(s_ev, "signalled while the host decoder takes packets", Result, h_cv_##tag##event, void **out, void *t) { return cv_dec_event(out, t); } \
    HLE_FORCE(s_sub, "decodes the packet on the submitting thread", Result, h_cv_##tag##submit, uint64_t *out, void *t, const void *data, uint64_t size, int64_t ts, bool eos) { return cv_dec_submit(out, t, data, size, ts, eos); } \
    HLE_FORCE(s_enc, "protected streams are not served", Result, h_cv_##tag##enc, void) { return cv_dec_encrypted(); } \
    HLE_FORCE(s_acq, "the oldest acquirable buffer and its sync handle", Result, h_cv_##tag##acq, uint32_t *idx, cv_sync *sync, void *t) { return cv_dec_acq(idx, sync, t); } \
    HLE_FORCE(s_rel, "the buffer waits for the next picture and is acquirable again", void, h_cv_##tag##rel, void *t, uint32_t i, cv_sync sync) { cv_dec_rel(t, i, sync); } \
    HLE_FORCE(s_props, "the filled buffer's picture size, time and end of stream", Result, h_cv_##tag##props, uint16_t *w, uint16_t *h, uint16_t *cw, uint16_t *ch, int64_t *ts, bool *eos, void *t, uint32_t i) { return cv_dec_props(w, h, cw, ch, ts, eos, t, i); }
CV_FAMILY(vp9, CV_VP9, "_ZN2nn5codec29CalculateVp9DecoderWorkBufferEPmS1_mtt",
    "_ZN2nn5codec20InitializeVp9DecoderEPNS0_14Vp9DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec20InitializeVp9DecoderEPNS0_14Vp9DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec18FinalizeVp9DecoderEPNS0_14Vp9DecoderTypeE", "_ZN2nn5codec24RegisterVp9DecoderBufferEPNS0_14Vp9DecoderTypeEjPNS0_25VideoDecoderImagePoolTypeEj",
    "_ZN2nn5codec26UnregisterVp9DecoderBufferEPNS0_14Vp9DecoderTypeEj", "_ZN2nn5codec15StartVp9DecoderEPNS0_14Vp9DecoderTypeE", "_ZN2nn5codec14StopVp9DecoderEPNS0_14Vp9DecoderTypeE",
    "_ZN2nn5codec15FlushVp9DecoderEPNS0_14Vp9DecoderTypeE", "_ZN2nn5codec33GetVp9DecoderSubmissionReadyEventEPPNS_2os15SystemEventTypeEPNS0_14Vp9DecoderTypeE",
    "_ZN2nn5codec27SubmitVp9DecoderInputBufferEPmPNS0_14Vp9DecoderTypeEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec36SubmitEncryptedVp9DecoderInputBufferEPmPNS0_14Vp9DecoderTypeEPKNS0_18EncryptionPropertyEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec29AcquireVp9DecoderOutputBufferEPjPNS_2gs16NativeSyncHandleEPNS0_14Vp9DecoderTypeE", "_ZN2nn5codec29ReleaseVp9DecoderOutputBufferEPNS0_14Vp9DecoderTypeEjNS_2gs16NativeSyncHandleE",
    "_ZN2nn5codec35GetVp9DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_8TimeSpanEPbPNS0_14Vp9DecoderTypeEj")
CV_FAMILY(vp8, CV_VP8, "_ZN2nn5codec29CalculateVp8DecoderWorkBufferEPmS1_mtt",
    "_ZN2nn5codec20InitializeVp8DecoderEPNS0_14Vp8DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec20InitializeVp8DecoderEPNS0_14Vp8DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec18FinalizeVp8DecoderEPNS0_14Vp8DecoderTypeE", "_ZN2nn5codec24RegisterVp8DecoderBufferEPNS0_14Vp8DecoderTypeEjPNS0_25VideoDecoderImagePoolTypeEj",
    "_ZN2nn5codec26UnregisterVp8DecoderBufferEPNS0_14Vp8DecoderTypeEj", "_ZN2nn5codec15StartVp8DecoderEPNS0_14Vp8DecoderTypeE", "_ZN2nn5codec14StopVp8DecoderEPNS0_14Vp8DecoderTypeE",
    "_ZN2nn5codec15FlushVp8DecoderEPNS0_14Vp8DecoderTypeE", "_ZN2nn5codec33GetVp8DecoderSubmissionReadyEventEPPNS_2os15SystemEventTypeEPNS0_14Vp8DecoderTypeE",
    "_ZN2nn5codec27SubmitVp8DecoderInputBufferEPmPNS0_14Vp8DecoderTypeEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec36SubmitEncryptedVp8DecoderInputBufferEPmPNS0_14Vp8DecoderTypeEPKNS0_18EncryptionPropertyEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec29AcquireVp8DecoderOutputBufferEPjPNS_2gs16NativeSyncHandleEPNS0_14Vp8DecoderTypeE", "_ZN2nn5codec29ReleaseVp8DecoderOutputBufferEPNS0_14Vp8DecoderTypeEjNS_2gs16NativeSyncHandleE",
    "_ZN2nn5codec35GetVp8DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_8TimeSpanEPbPNS0_14Vp8DecoderTypeEj")
// H.264: its Initialize overloads also take the stream's parameter sets (read above); the one with an output mode too is below
CV_FAMILY(h264, CV_H264, "_ZN2nn5codec30CalculateH264DecoderWorkBufferEPmS1_mtt",
    "_ZN2nn5codec21InitializeH264DecoderEPNS0_15H264DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatEPKvm",
    "_ZN2nn5codec21InitializeH264DecoderEPNS0_15H264DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatEPKvm",
    "_ZN2nn5codec19FinalizeH264DecoderEPNS0_15H264DecoderTypeE", "_ZN2nn5codec25RegisterH264DecoderBufferEPNS0_15H264DecoderTypeEjPNS0_25VideoDecoderImagePoolTypeEj",
    "_ZN2nn5codec27UnregisterH264DecoderBufferEPNS0_15H264DecoderTypeEj", "_ZN2nn5codec16StartH264DecoderEPNS0_15H264DecoderTypeE", "_ZN2nn5codec15StopH264DecoderEPNS0_15H264DecoderTypeE",
    "_ZN2nn5codec16FlushH264DecoderEPNS0_15H264DecoderTypeE", "_ZN2nn5codec34GetH264DecoderSubmissionReadyEventEPPNS_2os15SystemEventTypeEPNS0_15H264DecoderTypeE",
    "_ZN2nn5codec28SubmitH264DecoderInputBufferEPmPNS0_15H264DecoderTypeEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec37SubmitEncryptedH264DecoderInputBufferEPmPNS0_15H264DecoderTypeEPKNS0_18EncryptionPropertyEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec30AcquireH264DecoderOutputBufferEPjPNS_2gs16NativeSyncHandleEPNS0_15H264DecoderTypeE", "_ZN2nn5codec30ReleaseH264DecoderOutputBufferEPNS0_15H264DecoderTypeEjNS_2gs16NativeSyncHandleE",
    "_ZN2nn5codec36GetH264DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_8TimeSpanEPbPNS0_15H264DecoderTypeEj")
CV_FAMILY(av1, CV_AV1, "_ZN2nn5codec29CalculateAv1DecoderWorkBufferEPmS1_mtt",
    "_ZN2nn5codec20InitializeAv1DecoderEPNS0_14Av1DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec20InitializeAv1DecoderEPNS0_14Av1DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec18FinalizeAv1DecoderEPNS0_14Av1DecoderTypeE", "_ZN2nn5codec24RegisterAv1DecoderBufferEPNS0_14Av1DecoderTypeEjPNS0_25VideoDecoderImagePoolTypeEj",
    "_ZN2nn5codec26UnregisterAv1DecoderBufferEPNS0_14Av1DecoderTypeEj", "_ZN2nn5codec15StartAv1DecoderEPNS0_14Av1DecoderTypeE", "_ZN2nn5codec14StopAv1DecoderEPNS0_14Av1DecoderTypeE",
    "_ZN2nn5codec15FlushAv1DecoderEPNS0_14Av1DecoderTypeE", "_ZN2nn5codec33GetAv1DecoderSubmissionReadyEventEPPNS_2os15SystemEventTypeEPNS0_14Av1DecoderTypeE",
    "_ZN2nn5codec27SubmitAv1DecoderInputBufferEPmPNS0_14Av1DecoderTypeEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec36SubmitEncryptedAv1DecoderInputBufferEPmPNS0_14Av1DecoderTypeEPKNS0_18EncryptionPropertyEPKvmNS_8TimeSpanEb",
    "_ZN2nn5codec29AcquireAv1DecoderOutputBufferEPjPNS_2gs16NativeSyncHandleEPNS0_14Av1DecoderTypeE", "_ZN2nn5codec29ReleaseAv1DecoderOutputBufferEPNS0_14Av1DecoderTypeEjNS_2gs16NativeSyncHandleE",
    "_ZN2nn5codec35GetAv1DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_8TimeSpanEPbPNS0_14Av1DecoderTypeEj")
#undef CV_FAMILY
HLE_FORCE("_ZN2nn5codec21InitializeH264DecoderEPNS0_15H264DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeEPKvm",
          "decoded with VideoToolbox on the host", Result, h_cv_h264init3, void *t, void *work, uint64_t wsize, uint64_t bs, uint64_t w, uint64_t h, uint32_t refs, uint32_t in, uint64_t out,
          uint64_t mode, const void *csd, uint64_t csd_n) {   // past the registers: 8-byte slots, as the SDK 22 forms below
    (void)work; (void)wsize; (void)bs; (void)refs; (void)mode; return cv_dec_init(t, CV_H264, (uint16_t)w, (uint16_t)h, in, (uint32_t)out, csd, csd_n);
}
// SDK 22's forms of the entry points (the movie module's), for every codec. ByTransferMemory has ten arguments and ByRemoteMemory eight (H.264 two more: the parameter sets): past the eight registers
// the guest's AAPCS64 gives each its own 8-byte slot where Apple's arm64 packs them, so those are declared 64 bits wide; the 16-bit size arguments are masked, as the guest does not extend them
#define CV_SDK22(tag, codec, s_tm, s_rm, s_ev) \
    HLE_FORCE(s_tm, "decoded on the host", Result, h_cv_##tag##tm, void *t, void *work, uint64_t wsize, uint64_t bs, uint64_t w, uint64_t h, uint32_t refs, uint32_t in, uint64_t out, uint64_t mode) { (void)work; (void)wsize; (void)bs; (void)refs; (void)mode; return cv_dec_init(t, codec, (uint16_t)w, (uint16_t)h, in, (uint32_t)out, NULL, 0); } \
    HLE_FORCE(s_rm, "decoded on the host", Result, h_cv_##tag##rm, void *t, uint64_t bs, uint64_t w, uint64_t h, uint32_t refs, uint32_t in, uint32_t out, uint32_t mode) { (void)bs; (void)refs; (void)mode; return cv_dec_init(t, codec, (uint16_t)w, (uint16_t)h, in, out, NULL, 0); } \
    HLE_FORCE(s_ev, "signalled while the host decoder takes packets", void *, h_cv_##tag##ev22, void *t) { cv_dec *d = cv_of(t); return d ? d->event : NULL; }
CV_SDK22(vp9, CV_VP9, "_ZN2nn5codec36InitializeVp9DecoderByTransferMemoryEPNS0_14Vp9DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeE",
    "_ZN2nn5codec34InitializeVp9DecoderByRemoteMemoryEPNS0_14Vp9DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeE",
    "_ZN2nn5codec33GetVp9DecoderSubmissionReadyEventEPNS0_14Vp9DecoderTypeE")
CV_SDK22(vp8, CV_VP8, "_ZN2nn5codec36InitializeVp8DecoderByTransferMemoryEPNS0_14Vp8DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeE",
    "_ZN2nn5codec34InitializeVp8DecoderByRemoteMemoryEPNS0_14Vp8DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeE",
    "_ZN2nn5codec33GetVp8DecoderSubmissionReadyEventEPNS0_14Vp8DecoderTypeE")
CV_SDK22(av1, CV_AV1, "_ZN2nn5codec36InitializeAv1DecoderByTransferMemoryEPNS0_14Av1DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeE",
    "_ZN2nn5codec34InitializeAv1DecoderByRemoteMemoryEPNS0_14Av1DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeE",
    "_ZN2nn5codec33GetAv1DecoderSubmissionReadyEventEPNS0_14Av1DecoderTypeE")
#undef CV_SDK22
HLE_FORCE("_ZN2nn5codec37InitializeH264DecoderByTransferMemoryEPNS0_15H264DecoderTypeEPvmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeEPKvm",
          "decoded with VideoToolbox on the host", Result, h_cv_h264tm, void *t, void *work, uint64_t wsize, uint64_t bs, uint64_t w, uint64_t h, uint32_t refs, uint32_t in, uint64_t out, uint64_t mode, const void *csd, uint64_t csd_n) {
    (void)work; (void)wsize; (void)bs; (void)refs; (void)mode; return cv_dec_init(t, CV_H264, (uint16_t)w, (uint16_t)h, in, (uint32_t)out, csd, csd_n);
}
HLE_FORCE("_ZN2nn5codec35InitializeH264DecoderByRemoteMemoryEPNS0_15H264DecoderTypeEmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatENS0_22VideoDecoderOutputModeEPKvm",
          "decoded with VideoToolbox on the host", Result, h_cv_h264rm, void *t, uint64_t bs, uint64_t w, uint64_t h, uint32_t refs, uint32_t in, uint32_t out, uint32_t mode, const void *csd, uint64_t csd_n) {
    (void)bs; (void)refs; (void)mode; return cv_dec_init(t, CV_H264, (uint16_t)w, (uint16_t)h, in, out, csd, csd_n);
}
HLE_FORCE("_ZN2nn5codec34GetH264DecoderSubmissionReadyEventEPNS0_15H264DecoderTypeE", "signalled while the host decoder takes packets", void *, h_cv_h264ev22, void *t) { cv_dec *d = cv_of(t); return d ? d->event : NULL; }
// SDK 19's forms (Mario Kart World's base game, SDK 19.3.3 Ounce, whose movie player is in main). Initialize by remote memory takes two sizes before the picture size (`mmttj`), eight
// arguments in registers (H.264 two more past them: the parameter sets, 8-byte slots as above). The output buffer properties take a nn::movie::ColorSpace* before the time (nine
// arguments: the index is the first stack slot; the sdk's own wrapper, sdk+0x2ca110, reorders them for the implementation that writes it as 32 bits). The game reads neither the colour space
// near either call (main+0x19e63d4, +0x19e702c), and it converts the NV12 pictures it reads itself, so it gets 0. MakeDecodeImagePreferenceForCompat is MakeDecodeImagePreference with fewer
// output formats (sdk+0x2c6040); the game picks one of the two per decoder (main+0x19e7860)
#define CV_SDK19(tag, codec, s_rm, s_props) \
    HLE_FORCE(s_rm, "decoded on the host", Result, h_cv_##tag##rm19, void *t, uint64_t bs, uint64_t mem, uint64_t w, uint64_t h, uint32_t refs, uint32_t in, uint32_t out) { \
        (void)bs; (void)mem; (void)refs; return cv_dec_init(t, codec, (uint16_t)w, (uint16_t)h, in, out, NULL, 0); } \
    HLE_FORCE(s_props, "the filled buffer's picture size, time and end of stream; colour space 0", Result, h_cv_##tag##props19, uint16_t *w, uint16_t *h, uint16_t *cw, uint16_t *ch, uint32_t *cs, \
              int64_t *ts, bool *eos, void *t, uint64_t i) { *cs = 0; return cv_dec_props(w, h, cw, ch, ts, eos, t, (uint32_t)i); }
CV_SDK19(vp9, CV_VP9, "_ZN2nn5codec20InitializeVp9DecoderEPNS0_14Vp9DecoderTypeEmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec35GetVp9DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_5movie10ColorSpaceEPNS_8TimeSpanEPbPNS0_14Vp9DecoderTypeEj")
CV_SDK19(vp8, CV_VP8, "_ZN2nn5codec20InitializeVp8DecoderEPNS0_14Vp8DecoderTypeEmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec35GetVp8DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_5movie10ColorSpaceEPNS_8TimeSpanEPbPNS0_14Vp8DecoderTypeEj")
CV_SDK19(av1, CV_AV1, "_ZN2nn5codec20InitializeAv1DecoderEPNS0_14Av1DecoderTypeEmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatE",
    "_ZN2nn5codec35GetAv1DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_5movie10ColorSpaceEPNS_8TimeSpanEPbPNS0_14Av1DecoderTypeEj")
#undef CV_SDK19
HLE_FORCE("_ZN2nn5codec21InitializeH264DecoderEPNS0_15H264DecoderTypeEmmttjNS0_23VideoDecoderInputFormatENS0_24VideoDecoderOutputFormatEPKvm",
          "decoded with VideoToolbox on the host", Result, h_cv_h264rm19, void *t, uint64_t bs, uint64_t mem, uint64_t w, uint64_t h, uint32_t refs, uint32_t in, uint32_t out, const void *csd, uint64_t csd_n) {
    (void)bs; (void)mem; (void)refs; return cv_dec_init(t, CV_H264, (uint16_t)w, (uint16_t)h, in, out, csd, csd_n);
}
HLE_FORCE("_ZN2nn5codec36GetH264DecoderOutputBufferPropertiesEPtS1_S1_S1_PNS_5movie10ColorSpaceEPNS_8TimeSpanEPbPNS0_15H264DecoderTypeEj",
          "the filled buffer's picture size, time and end of stream; colour space 0", Result, h_cv_h264props19, uint16_t *w, uint16_t *h, uint16_t *cw, uint16_t *ch, uint32_t *cs, int64_t *ts, bool *eos,
          void *t, uint64_t i) { *cs = 0; return cv_dec_props(w, h, cw, ch, ts, eos, t, (uint32_t)i); }
HLE_FORCE("_ZN2nn5codec3sdk34MakeDecodeImagePreferenceForCompatEttNS0_24VideoDecoderOutputFormatENS0_9CodecModeE", "the preference only carries the size and format to the host's pool (SDK 19)",
          cv_pref, h_cv_pref19, uint64_t w, uint64_t h, uint32_t fmt, uint32_t mode) {
    return (cv_pref){(uint16_t)w, (uint16_t)h, fmt, mode, CV_MAGIC, {0, 0}};
}
// The host's sync handles signal when their buffer holds the picture of that release; a handle the host did not make (another nn::gs user) reads as signalled
static bool sync_reached(const cv_sync *s) {
    if (s->magic != CV_SYNC) { static int once; if (!once++ && (s->magic || s->dec)) LOG("[RED] nn::codec: a sync handle the host did not make (%#x): signalled", s->magic); return true; }
    if (!s->gen) return true;
    pthread_mutex_lock(&g_cv_mu);   // held until the decoder's lock is: FinalizeVp9Decoder cannot free it in between
    cv_dec *d = s->dec && s->dec <= 16 ? g_cv[s->dec - 1] : NULL;
    bool r = true;
    if (d && s->idx < CV_BUFS) { pthread_mutex_lock(&d->mu); r = d->buf[s->idx].filled && d->buf[s->idx].filled_gen >= s->gen; pthread_mutex_unlock(&d->mu); }
    pthread_mutex_unlock(&g_cv_mu);
    return r;
}
HLE_FORCE("_ZN2nn2gs17TryWaitNativeSyncERKNS0_16NativeSyncHandleE", "decoder sync handles are the host's (hle_codec_video.c)", bool, h_gs_trywait, const cv_sync *s) {
    return sync_reached(s);
}
HLE_FORCE("_ZN2nn6syncpt3sdk20CreateSyncPointEventEPNS1_18SyncPointEventTypeE", "a host-bound SystemEvent inside the event type", Result, h_spt_create, void *e) {
    memset(e, 0, 0x58); hle_bind_system_event(e, 0); SPT(e)->magic = CV_SYNC;
    return 0;
}
HLE_FORCE("_ZN2nn6syncpt3sdk25InitializeMultiWaitHolderEPNS_2os19MultiWaitHolderTypeEPNS1_18SyncPointEventTypeE", "links the event's SystemEvent", void, h_spt_holder, void *holder, void *e) {
    static void (*init)(void *, void *); if (!init && !(init = guest_sym("_ZN2nn2os25InitializeMultiWaitHolderEPNS0_19MultiWaitHolderTypeEPNS0_15SystemEventTypeE"))) die("nn::os::InitializeMultiWaitHolder(SystemEventType) missing");
    init(holder, e);
}
HLE_FORCE("_ZN2nn6syncpt3sdk21RequestSyncPointEventEPNS1_18SyncPointEventTypeERKNS1_15SyncPointHandleE", "signalled when the decoder fills the awaited buffer",
          Result, h_spt_request, void *e, const cv_sync *s) {
    spt_unarm(e); hle_clear_system_event(e);
    SPT(e)->want = *s; SPT(e)->armed = 1;
    pthread_mutex_lock(&g_spt_mu);
    int k = 0; while (k < 64 && g_spt[k]) k++;
    if (k < 64) { g_spt[k] = e; atomic_fetch_add_explicit(&g_spt_armed, 1, memory_order_seq_cst); }
    pthread_mutex_unlock(&g_spt_mu);
    if (k == 64) { LOG("[RED] nn::syncpt: more than 64 armed events: signalled at once"); hle_signal_system_event(e); return 0; }
    if (sync_reached(s)) { spt_unarm(e); hle_signal_system_event(e); }
    return 0;
}
HLE_FORCE("_ZN2nn6syncpt3sdk20CancelSyncPointEventEPNS1_18SyncPointEventTypeE", "disarms the event", void, h_spt_cancel, void *e) { spt_unarm(e); hle_clear_system_event(e); }
// Whether the awaited picture is in its buffer: the event's SystemEvent is signalled (manual clear, so the look leaves it signalled). Mario Kart World's base game asks it before each
// request (main+0x19e779c, SDK 19.3.3); the SDK's own went through the same null table as CreateSyncPointEvent (pc 0)
HLE_FORCE("_ZN2nn6syncpt3sdk21TryWaitSyncPointEventEPKNS1_18SyncPointEventTypeE", "the event's SystemEvent is signalled", bool, h_spt_trywait, const void *e) {
    static uint32_t (*tw)(void *); if (!tw && !(tw = guest_sym("_ZN2nn2os18TryWaitSystemEventEPNS0_15SystemEventTypeE"))) die("nn::os::TryWaitSystemEvent missing");
    return (tw((void *)e) & 0xff) != 0;
}
HLE_FORCE("_ZN2nn6syncpt3sdk21DestroySyncPointEventEPNS1_18SyncPointEventTypeE", "destroys the event's SystemEvent", void, h_spt_destroy, void *e) {
    spt_unarm(e);
    static void (*destroy)(void *); if (!destroy && !(destroy = guest_sym("_ZN2nn2os18DestroySystemEventEPNS0_15SystemEventTypeE"))) die("nn::os::DestroySystemEvent missing");
    destroy(e); SPT(e)->magic = 0;
}

// Memory pressure trim for Switch 2 nn::codec video decoders (invoked by dm_movie_memory_pressure):
// releases idle/EOS pool->img[] CVPixelBufferRefs, VideoToolbox replay history, last frames, and idle VTDecompressionSessionRef IOSurface pools.
#define DM_CODEC_VIDEO_MEMORY_PRESSURE_DEFINED 1
void dm_codec_video_memory_pressure(int level) {
    if (level < 1) return;
    uint64_t now = now_ns();
    if (pthread_mutex_trylock(&g_cv_mu) != 0) return;
    int trimmed = 0;
    for (int k = 0; k < 16; k++) {
        cv_dec *d = g_cv[k];
        if (!d) continue;
        if (pthread_mutex_trylock(&d->mu) != 0) continue;
        uint64_t act = d->last_activity_ns;
        int idle = d->at_eos || !d->mv_sig || (act && now >= act && now - act > 2000000000ull);
        if (idle && d->nheld == 0 && !d->eos_pending) {
            for (int i = 0; i < CV_BUFS; i++) {
                if (d->buf[i].pool) pool_clear_imgs(d->buf[i].pool);
            }
            if (d->last_pool) pool_clear_imgs(d->last_pool);
            cv_trim_idle_codec_locked(d, 0);
            trimmed++;
        }
        pthread_mutex_unlock(&d->mu);
    }
    pthread_mutex_unlock(&g_cv_mu);
    if (trimmed) LOG("[codec] memory pressure %d trimmed %d idle video decoder(s)", level, trimmed);
}
#ifndef DM_MOVIE_MP_REG_DEFINED
__attribute__((weak)) void dm_movie_register_cv_mp(void (*fn)(int)) { (void)fn; }
#endif
__attribute__((constructor)) static void cv_register_mp_hook(void) {
    dm_movie_register_cv_mp(dm_codec_video_memory_pressure);
}

// What the movies were doing, for the line of the run's first innocent-victim GPU error (nvn_mtl.m victim_note; its weak default says there is no movie layer): Fire Emblem
// Fortune's Weave's one GPU error of the 2026-11-15 round came as an AV1 movie stopped, its pictures going the GPU route (native images over the pool's memory). The movie
// signal, each decoder (codec, size, pictures, those waiting, its clock, the GPU route), and how long before the last stop or flush and the last image pool finalized were.
// It runs in a command buffer's feedback handler, so the tables are only tried, never waited for: a busy one says so
uint64_t dm_movie_picture_ns(uint32_t *interval_us);   // hle_movie.c
void dm_movie_state(char *out, size_t n) {
    if (!n) return;
    uint64_t now = now_ns(); uint32_t us = 0; uint64_t pic = dm_movie_picture_ns(&us);
    int o = pic ? snprintf(out, n, "the last picture %.2f s before (interval %u us)", now > pic ? (now - pic) / 1e9 : 0.0, us) : snprintf(out, n, "no movie picture since the last stop");
    if (pthread_mutex_trylock(&g_cv_mu)) { if (o >= 0 && (size_t)o < n) snprintf(out + o, n - (size_t)o, "; the decoder table busy"); return; }
    int k = 0;
    for (int i = 0; i < 16 && o >= 0 && (size_t)o < n; i++) {
        cv_dec *d = g_cv[i]; if (!d) continue; k++;
        if (pthread_mutex_trylock(&d->mu)) { o += snprintf(out + o, n - (size_t)o, "; %s decoder %u: busy (decoding)", k_cv_name[d->codec], d->id); continue; }
        int native = 0; for (int b = 0; b < CV_BUFS; b++) native |= d->buf[b].pool && d->buf[b].pool->native;
        o += snprintf(out + o, n - (size_t)o, "; %s decoder %u %ux%u: %llu pictures handed out, %llu of them in this movie, %d decoded and waiting%s, its clock %s%s", k_cv_name[d->codec], d->id, d->w, d->h,
                      (unsigned long long)d->pictures, (unsigned long long)d->mv_out, d->nheld, d->eos_pending ? ", end of stream pending" : "", d->pace_run ? "running" : "stopped",
                      native ? ", pictures to the GPU (native images)" : "");
        pthread_mutex_unlock(&d->mu);
    }
    pthread_mutex_unlock(&g_cv_mu);
    if (!k && o >= 0 && (size_t)o < n) o += snprintf(out + o, n - (size_t)o, "; no video decoder");
    uint64_t r = atomic_load_explicit(&g_cv_reset_ns, memory_order_relaxed), f = atomic_load_explicit(&g_cv_poolfin_ns, memory_order_relaxed);
    if (r && o >= 0 && (size_t)o < n) o += snprintf(out + o, n - (size_t)o, "; the last stop or flush %.2f s before", now > r ? (now - r) / 1e9 : 0.0);
    if (f && o >= 0 && (size_t)o < n) snprintf(out + o, n - (size_t)o, "; the last image pool finalized %.2f s before", now > f ? (now - f) / 1e9 : 0.0);
}
