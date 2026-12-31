// The SDK's movie library (subsdk0 = NintendoSDK_movie, Engage): Extractor demuxes, Decoder uses NVIDIA's hardware decoder (NVOMX → NvRmChannelOpen opens the nvdrv device).
// The host has no nvdrv: the SDK aborts when the decoder thread opens the device. Extractor::SetDataSource returns 0x1000 (the same code the SDK returns when it has no implementation object); Engage's Unity demuxes WebM itself and does not use it.
// The host takes over Decoder (below; VP9 is decoded with VideoToolbox where the device has a hardware VP9 decoder and with libvpx elsewhere, VP8 with libvpx (hle_movie_vp9.c), H.264 with VideoToolbox in hle_movie_avc.c, Vorbis audio with stb_vorbis): Engage's movies are 103 VP9 WebM files under RomFS/Data/StreamingAssets/Movie (2.7 GB, no audio track), and the game does not go on until the opening movie S01F has played.
#include "hle.h"
#include "dm_line.h"
#include <arm_neon.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
#include "vpx/vpx_decoder.h"
#include "vpx/vp8dx.h"
#include "hle_movie_avc.h"   // H.264 on VideoToolbox
#include "hle_movie_vt.h"
#include "hle_movie_yuv.h"   // md_nv12 / md_rgba, shared with hle_codec_video.c
#include "hle_movie_vp9.h"   // VP9 on VideoToolbox or libvpx, VP8 on libvpx
#include "hle_movie_aac_order.h"      // the console's channel order for AAC (md_aac_layout)
#include <AudioToolbox/AudioToolbox.h>   // AAC

#ifndef DM_COPY_BIG_WEAK_DEFINED
#define DM_COPY_BIG_WEAK_DEFINED 1
__attribute__((weak)) void dm_copy_big(void *dst, const void *src, size_t n, int site) { (void)site; memcpy(dst, src, n); }
#endif
#ifndef DM_FAST_NV12_TO_RGBA_WEAK_DEFINED
#define DM_FAST_NV12_TO_RGBA_WEAK_DEFINED 1
__attribute__((weak)) int dm_fast_nv12_to_rgba_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                                                   const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                                                   const int32_t coeffs[6]) {
    (void)dst_rgba; (void)dst_stride; (void)y_plane; (void)y_stride;
    (void)uv_plane; (void)uv_stride; (void)width; (void)height; (void)coeffs;
    return 0;
}
#endif
#ifndef DM_FAST_I420_WEAK_DEFINED
#define DM_FAST_I420_WEAK_DEFINED 1
__attribute__((weak)) int dm_i420_to_rgba(uint8_t *dst_rgba, size_t dst_stride,
                                          const uint8_t *y_plane, size_t y_stride,
                                          const uint8_t *u_plane, size_t u_stride,
                                          const uint8_t *v_plane, size_t v_stride,
                                          uint32_t width, uint32_t height, const int32_t coeffs[6]) {
    (void)dst_rgba; (void)dst_stride; (void)y_plane; (void)y_stride;
    (void)u_plane; (void)u_stride; (void)v_plane; (void)v_stride;
    (void)width; (void)height; (void)coeffs;
    return 0;
}
__attribute__((weak)) int dm_i420_uv_interleave(uint8_t *dst_uv, size_t dst_stride,
                                                const uint8_t *u_plane, size_t u_stride,
                                                const uint8_t *v_plane, size_t v_stride,
                                                uint32_t pairs_per_row, uint32_t nrows) {
    (void)dst_uv; (void)dst_stride; (void)u_plane; (void)u_stride;
    (void)v_plane; (void)v_stride; (void)pairs_per_row; (void)nrows;
    return 0;
}
#endif
#ifndef DM_GUEST_AS_CONTAINS_DEFINED
#define DM_GUEST_AS_CONTAINS_DEFINED 1
__attribute__((weak)) int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
#endif
#ifndef DM_GUEST_HEAP_READABLE_DEFINED
#define DM_GUEST_HEAP_READABLE_DEFINED 1
__attribute__((weak)) int dm_guest_heap_readable(uint64_t a, size_t n) { (void)a; (void)n; return 0; }
#endif
#if !defined(DM_MODULE_OF_DEFINED) && !defined(DM_TEST_MODULE_OF)
#define DM_MODULE_OF_DEFINED 1
__attribute__((weak)) module_t *module_of(const void *p) { (void)p; return NULL; }
#endif
extern int mvpx_decode_deferred(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out) __attribute__((weak));
extern int mvpx_lock_picture(mvpx *v, const vpx_image_t **out) __attribute__((weak));
#define DM_MOVIE_MP_REG_DEFINED 1
typedef void (*dm_movie_cv_mp_fn_t)(int);
typedef void (*dm_movie_mavc_trim_fn_t)(mavc *);
static _Atomic(dm_movie_cv_mp_fn_t) g_dm_cv_mp_cb;
static _Atomic(dm_movie_mavc_trim_fn_t) g_dm_mavc_trim_cb;
void dm_movie_register_cv_mp(dm_movie_cv_mp_fn_t fn) {
    atomic_store_explicit(&g_dm_cv_mp_cb, fn, memory_order_release);
}
void dm_movie_register_mavc_trim(dm_movie_mavc_trim_fn_t fn) {
    atomic_store_explicit(&g_dm_mavc_trim_cb, fn, memory_order_release);
}
// Vorbis (movie audio tracks, Link's Awakening): stb_vorbis, built into this file (dm/third_party/stb_vorbis); only its push-data API, floats out
#define STB_VORBIS_NO_STDIO
#define STB_VORBIS_NO_PULLDATA_API
#define STB_VORBIS_NO_INTEGER_CONVERSION
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#include "stb_vorbis.c"
#pragma clang diagnostic pop
#undef L
#undef C
#undef R

#if 0
HLE_FORCE("_ZN5movie9Extractor13SetDataSourceEPKc", "movie demuxer: the host does not play movies yet, opening fails (0x1000)", int, h_movie_SetSource, void *self, const char *path) {
    (void)self; static int red; if (!red++) LOG("[RED] movie: the host does not demux, opening reports failure (first %s)", path ? path : "(null)");
    return 0x1000;
}
#endif


// ---------- Decoder ----------
// The SDK's Decoder is a thin wrapper over Android's MediaCodec (DecoderImpl wraps android::MediaCodec):
//   · the client registers 4 nn::os events DecoderEvents {input available, output ready, format changed, error}, signalled with SignalEvent;
//   · input: AcquireInputBufferIndex takes a free input index (none: 0x1011) → GetInputBuffer hands its data area to the client's movie::Buffer → SendInputBufferForDecode(index, offset, size, time µs, flags);
//   · output: AcquireOutputBufferIndex(index, time, flags, remaining) (none: 0x100e) → GetOutputBufferFormat / GetOutputBuffer copy one NV12 frame into a buffer the client allocated → ReleaseOutputBufferIndex.
//   Unity (mode 1, output format 4 = NV12) allocates its output buffers by GetOutputBufferSize and reads width / height / crop / nv12-y-stride / nv12-y-offset / nv12-uv-offset / slice-height from the MediaData.
// The host implements the same protocol and decodes VP8 / VP9 with libvpx (dm/third_party/libvpx). Input packets queue in arrival order; whenever an output slot is free, the head packet is decoded and its input index returned, and a picture goes to the ready-output queue with its time and flags copied
// (the end-of-stream flag comes back with the last frame). While the client holds every output slot, packets stay queued and their input indices are not returned (as with MediaCodec: a decoder only consumes input when it has a free output); each output index the client returns lets one more packet be decoded.
// The size comes from Configure's MediaData, or else from the VP9 header of the first key frame. Unity allocates its output buffers itself as width × height × 1.5 (it does not call GetOutputBufferSize), so the stride is the width and the plane height the height, unaligned.
// Decoding runs on each decoder's own host thread, and the guest thread that sends a packet or returns an output index waits for it: guest threads run on guest stacks given by the SDK, and libvpx's stack frames are large. Events are still signalled by guest threads (SignalEvent is guest code).
// Buffer / MediaData / event operations call the SDK's own functions (guest_sym), so the host needs no knowledge of their layouts.
// Native mutex waits use dm_host_mutex_lock: a callback can wake a higher-priority guest thread that then waits for the decoder lock held by its signaller. That thread is blocked,
// not runnable guest work; counting it as runnable deadlocked Xenoblade Chronicles 3 at the first released output. Keep the locks across signalling for decoder/event lifetime safety.

#define MD_NIN 4                 // input buffers for other decoders
#define MD_NIN_AVC 10            // AVC CPU-mode input port in NintendoSDK_movie
#define MD_INCAP (4u << 20)      // 4 MB per video input buffer (allocated lazily on demand and freed on Stop/Reset)
#define MD_INCAP_AUDIO (64u << 10)   // 64 KiB per audio input buffer (4 x 64 KiB = 256 KiB vs 16 MiB)
#define MD_NOUT 64               // output slots, at most (a Vorbis decoder's count)
#define MD_NOUT_AAC 32           // an AAC decoder's output slots
#define MD_NOUT_VIDEO 16         // a video decoder's internal decoded-picture slots
#define MD_NOUT_VIDEO_CPU 4      // CPU-mode video output port in NintendoSDK_movie (post-PortSettingsChanged low-buffer minimum: nDecodeSurfaces + 3)
#define MD_NO_INPUT 0x1011       // SDK: no free input
#define MD_NO_OUTPUT 0x100e      // SDK: no output ready
#define MD_STALE_NS 250000000ull // how long an input the client held across a flush stays withheld (h_movie_AcqIn)
#define MD_FMT_NV12 4
#define MD_FMT_ABGR 3            // 4-byte RGBA (memory order R G B A), only with the native texture mode
#define MD_MODE_CPU 1            // the decoder copies frames into the client's CPU buffer
#define MD_MODE_TEX 2            // native texture mode: the decoder writes frames into the client's NVN texture
#define MD_TYPE_AVC 1
#define MD_TYPE_VP8 2
#define MD_TYPE_VP9 3
#define MD_VPX(d) ((d)->type == MD_TYPE_VP8 || (d)->type == MD_TYPE_VP9)
#define MD_TYPE_AAC 4            // audio: the SDK's Decoder accepts AAC (4) and Vorbis (5) in CPU mode, output format 1 only (interleaved PCM16)
#define MD_TYPE_VORBIS 5
#define MD_AUDIO(d) ((d)->type == MD_TYPE_VORBIS || (d)->type == MD_TYPE_AAC)
#define MD_FMT_PCM16 1
#define MD_PCM_CAP (8192 * 8 * 2)   // bytes per audio output: a Vorbis packet gives at most 4096 samples per channel (blocksize 8192), 8 channels at most

typedef struct {
    pthread_mutex_t mu;                          // guards the queues and slots below
    int type, fmt, mode, nout;                   // nout: output slots, MD_NOUT_VIDEO for video, MD_NOUT_AAC for AAC, MD_NOUT for Vorbis (see the constructor)
    int out_align;                               // SDK 3's GetOutputBufferSize puts an alignment in its second output where later SDKs put the mode; 0 = the mode (h_movie_Decoder3)
    int aac_sdk_capacity;                        // the client sizes buffers from the SDK's advertised PCM capacity
    void **evc;                                  // the client's DecoderEvents: {input, output, format, error} EventType*, read at signal time as the SDK does (md_event)
    void *ev[4];                                 // the entries that were events at registration: used when the client's entry no longer is one (by Metroid Dread's second movie its struct had been overwritten and Start crashed signalling)
    int w, h, fmt_sent, started, in_eos;          // in_eos: an end-of-stream packet was sent; no input until Flush / Stop (h_movie_AcqIn)
    uint8_t *in[MD_NIN_AVC]; size_t incap[MD_NIN_AVC]; int infree[MD_NIN_AVC], ninfree;   // queue of free input indices
    int inown[MD_NIN_AVC]; uint64_t instale[MD_NIN_AVC];                  // inown: acquired by the client and not sent yet; instale: when a Flush / Stop found it held (the client may still send it), 0 if not
    struct { int used, pic, cli, rnd; int64_t pts; uint32_t flags; uint8_t *frm; size_t cap, bytes; } out[MD_NOUT];   // pic: frm holds a decoded picture (audio: bytes of PCM); cli: acquired by the client and not released; rnd: written into the client's texture, waiting for the client's release (md_rendered); cap: bytes in frm
    int nout_cli, ncli;                                                   // nout_cli: client-visible output indices (MD_NOUT_VIDEO_CPU for CPU video, 0 = direct 1:1 with out[]); ncli: currently held
    int cli_slot[MD_NOUT_VIDEO], cli_last[MD_NOUT_VIDEO];                 // 1-based out[] index bound to client output index i (0 = unbound; cli_last keeps the last picture across Flush)
    int tex_rel;                                                          // the client released a slot written into its texture itself: rendered slots wait for its release (md_rendered)
    int outq[MD_NOUT], noutq;                                             // queue of ready output indices
    struct { int in, off, size; int64_t pts; uint32_t flags; } pend[MD_NIN_AVC]; int npend;   // input packets waiting to be decoded (in arrival order)
    // Decoding: dmu lets only one guest thread take and decode packets at a time (packets enter libvpx in order); wmu / wcv hand one job to the host thread and wait for it
    pthread_mutex_t dmu, wmu; pthread_cond_t wcv; pthread_t wk;
    pthread_mutex_t pkm; pthread_cond_t pkc; pthread_t pk; int pk_go, pk_quit, pk_on;   // the decoder's own thread: the SDK decodes on a codec thread, not on the caller's
    int job; const uint8_t *jp; int jn, jslot, jgot, jboost; int64_t jpts, jpts_out; int jflush;
    mavc *avc; int avc_drain; int64_t drain_pts; // H.264 (hle_movie_avc.c); avc_drain: the end-of-stream packet's output had a picture; the pictures still queued leave one per free slot, then an empty output with the
                                                 // end-of-stream flag and the packet's time (drain_pts)
    int64_t last_out_pts; int has_out_pts;       // last emitted video picture's timestamp (NvxLite stamps empty EOS outputs with it)
    movie_vt_control vt;                         // a VideoToolbox wait for activation, cancelled by Stop / Flush / destruction (hle_movie_vt.h)
    mvpx *vpx; int red_dec, red_img;            // VP8 / VP9 (hle_movie_vp9.c), made at the first packet
    unsigned vp9_vt, vp9_falls;                  // a VP9 decoder's streams decoded on VideoToolbox and given over to libvpx, for the destroyed line (each stream's decoder goes at Stop / Reset)
    int avc_due;                                 // H.264: a picture that is next in presentation order waits for a free slot (md_pump); a released slot pumps again
    int vpx_cs, vpx_full;   // the colour matrix (vpx_color_space_t) and range of the last VP8 / VP9 picture, for md_format
    uint8_t *bgra; size_t bgra_cap;              // native-texture mode: the picture with red and blue swapped, for a BGRA8 / BGRX8 client texture (md_out_tex)
    // Vorbis: the identification and setup headers from Configure's MediaData ("csd-0", "csd-1", as with Android's MediaCodec), the decoder (opened at the first packet), channels / rate, Ogg page sequence
    uint8_t *vhdr[2]; int vhdr_n[2]; stb_vorbis *vb; int ch, rate; uint32_t ogg_seq; int64_t ogg_gran; int red_vb;
    int16_t *hold; size_t hold_n, hold_cap; int vb_prev;   // decoded samples (interleaved values) not handed out yet, and the last packet's blocksize, 0 at a stream's start (md_vorbis)
    uint8_t *ogg_buf; size_t ogg_cap;            // reusable Ogg page scratch buffer (md_vorbis)
    // AAC (Monster Hunter Rise's movies): AudioToolbox's converter, opened at the first packet from the AudioSpecificConfig (Configure's csd-0, kept in vhdr[0]); the packet being fed
    AudioConverterRef aac; const uint8_t *aac_pkt; UInt32 aac_pkt_n; AudioStreamPacketDescription aac_desc;
    int aac_out_rate;                            // the decoded rate: the SBR output rate for HE-AAC, else the core rate (aac_asc_sbr)
    uint64_t aac_lay_said; int aac_reopen;      // md_aac_layout's last line (0 = none yet); a Flush closed the converter (h_movie_Flush): its reopening prints no line
    uint64_t dec_n, dec_ns, dec_max;            // decode timing (on the host thread, per packet)
    unsigned long ncall[24];
} mdec_t;

// OMX.Nvidia.h264.decode initializes its input port with 10 buffers (NintendoSDK_movie 8.2.0 and 9.3.1).
// With four, Shantae's extractor stops on the full video port before it can feed the audio track that advances playback.
static int md_out_limit(const mdec_t *d) { return d->nout_cli ? d->nout_cli : d->nout; }
static int md_out_can_signal(const mdec_t *d) { return d->noutq && (!d->nout_cli || d->ncli < d->nout_cli); }
static int md_out_slot_locked(const mdec_t *d, int i, int allow_last) {
    if (i < 0 || i >= md_out_limit(d)) return -1;
    if (!d->nout_cli) return i;
    int s = d->cli_slot[i];
    if (!s && allow_last) s = d->cli_last[i];
    return s - 1;
}
// NvxLite (NintendoSDK_movie 8.3.2–16.2.4) saves each video output's timestamp and stamps an empty EOS output with it,
// rather than with the EOS input packet's timestamp (which players such as Project DIVA Mega Mix send as 0, or Monster Hunter Rise as -1).
static int64_t md_eos_pts(const mdec_t *d, int64_t eos_pts) {
    return !MD_AUDIO(d) && d->has_out_pts && eos_pts < d->last_out_pts ? d->last_out_pts : eos_pts;
}
static int md_input_count(const mdec_t *d) {
    return d->type == MD_TYPE_AVC && d->mode == MD_MODE_CPU ? MD_NIN_AVC : MD_NIN;
}
static size_t md_in_target_cap(const mdec_t *d) {
    return MD_AUDIO(d) ? (size_t)MD_INCAP_AUDIO : (size_t)MD_INCAP;
}
static size_t md_in_cap(const mdec_t *d, int i) {
    if (d->incap[i]) return d->incap[i];
    return d->in[i] ? md_in_target_cap(d) : 0;
}
static uint8_t *md_in_ensure(mdec_t *d, int i) {
    if (d->in[i]) {
        if (!d->incap[i]) d->incap[i] = md_in_target_cap(d);
        return d->in[i];
    }
    size_t cap = md_in_target_cap(d);
    uint8_t *p = malloc(cap);
    if (!p) return NULL;
    d->in[i] = p;
    d->incap[i] = cap;
    return p;
}

enum { MD_REG_MAX = 32 };
DM_LINE(pthread_mutex_t, g_mdec_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_mdec_mu (g_mdec_mu_line_.g_mdec_mu)
static mdec_t *g_mdec[MD_REG_MAX];
static void md_reg_add(mdec_t *d) {
    pthread_mutex_lock(&g_mdec_mu);
    for (int i = 0; i < MD_REG_MAX; i++) if (!g_mdec[i]) { g_mdec[i] = d; break; }
    pthread_mutex_unlock(&g_mdec_mu);
}
static void md_reg_del(mdec_t *d) {
    pthread_mutex_lock(&g_mdec_mu);
    for (int i = 0; i < MD_REG_MAX; i++) if (g_mdec[i] == d) { g_mdec[i] = NULL; break; }
    pthread_mutex_unlock(&g_mdec_mu);
}

static struct {
    void (*signal)(void *ev);
    void (*set_data)(void *buf, void *data, size_t cap);
    void (*set_range)(void *buf, int off, int size);
    void *(*data)(const void *buf);
    size_t (*cap)(const void *buf);
    void (*set_i32)(void *md, const char *k, int v);
    void (*set_str)(void *md, const char *k, const char *v);   // optional: absent in an SDK without MediaData::SetString (md_format skips the key)
    void (*set_rect)(void *md, const char *k, int l, int t, int r, int b);
    int (*find_i32)(const void *md, const char *k, int *v);
    int (*find_buf)(const void *md, const char *k, void **buf);
    size_t (*size)(const void *buf);
    void *(*nvn_sync)(const void *buf);   // used only by the native texture mode; Engage's subsdk0 has it too, but it is not required
} G;

// A movie is playing while a video decoder hands out pictures. The frame step (hle_nvn.c fps_step_cap) then holds 30 fps, the rate the games it steps run at on the Switch:
// their players take one picture per game frame rather than by its time. Breath of the Wild's movies (VP9 1080p, 30 fps) went at twice their speed at 60 and left their sound
// behind (GitHub issue #636: 3,507 pictures in about 3,300 presents); Tears of the Kingdom's, from the same SDK build, had rewriter stubs at its movie start and end for this.
// Half a second without a picture ends it (a 30 fps movie gives one every 33 ms), as does stopping or destroying the decoder.
// The Switch 2's nn::codec decoders (hle_codec_video.c) raise the same signal with their stream's picture interval (dm_movie_picture): a movie above 30 pictures a second (Ocarina
// of Time's, 60) is not capped at 30 but holds the frame step's fastest hold while it plays (dm_movie_fps, hle_nvn.c fps_step_cap); this path's movies are the Switch's 30
#define MD_PLAYING_NS 500000000ull
// iOS can refuse hardware decoders while inactive. Keep the current packet on
// its decoding thread until activation (the movie library's decoder thread; for nn::codec,
// the guest thread submitting it); never consume the stream waiting for hardware.
static pthread_mutex_t g_vt_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_vt_cv = PTHREAD_COND_INITIALIZER;
static int g_vt_active = 1;
void dm_movie_active(int active) {
    pthread_mutex_lock(&g_vt_mu); g_vt_active = active; pthread_cond_broadcast(&g_vt_cv); pthread_mutex_unlock(&g_vt_mu);
}
void movie_vt_cancel(movie_vt_control *control) {
    pthread_mutex_lock(&g_vt_mu); control->cancelled = 1; pthread_cond_broadcast(&g_vt_cv); pthread_mutex_unlock(&g_vt_mu);
}
void movie_vt_continue(movie_vt_control *control) {
    pthread_mutex_lock(&g_vt_mu); control->cancelled = 0; pthread_mutex_unlock(&g_vt_mu);
}
int movie_vt_wait(movie_vt_control *control) {
    pthread_mutex_lock(&g_vt_mu);
    while (!g_vt_active && !(control && control->cancelled)) pthread_cond_wait(&g_vt_cv, &g_vt_mu);
    int ready = !(control && control->cancelled); pthread_mutex_unlock(&g_vt_mu); return ready;
}
int movie_vt_wait_unavailable(movie_vt_control *control) {
    pthread_mutex_lock(&g_vt_mu);
    int waited = !g_vt_active;
    while (!g_vt_active && !(control && control->cancelled)) pthread_cond_wait(&g_vt_cv, &g_vt_mu);
    int result = control && control->cancelled ? -1 : waited; pthread_mutex_unlock(&g_vt_mu); return result;
}
static _Atomic uint64_t g_movie_pic_ns;   // when a video decoder last handed out a picture (0 = stopped since)
static _Atomic uint32_t g_movie_itv_us;   // that movie's picture interval in µs (0 = not known: this path's movies, the Switch's 30)

// Movie cap-lift starvation hysteresis (folded from seedds/nxnative 69ce536, MIT):
// Tracks presents and an 8-picture wall/present/decode-wait window in dm_movie_picture() so that under
// a < 50 fps target, dm_movie_hz() only lifts the cap for a 50+ picture/s stream when the window
// (excluding its single longest wall gap) shows < 0.75x real-time playback, frame-limited consumption
// (<= 1.1 pictures/present), and decode wait < 50% of the trimmed wall span.
enum { MD_STARVE_WIN = 8 };
static pthread_mutex_t g_movie_win_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t g_movie_presents;
static _Atomic int g_movie_present_hook_used;
static _Atomic int g_movie_target_fps;
static _Atomic uint64_t g_movie_decode_wait_ns;
static struct {
    uint64_t wall[MD_STARVE_WIN];
    uint64_t pres[MD_STARVE_WIN];
    uint64_t wait[MD_STARVE_WIN];
    uint64_t itv_ns;
    uint32_t head;
    uint32_t count;
    int lifted;
} g_movie_win;

__attribute__((weak)) uint64_t dm_guest_frame(void) { return 0; }
__attribute__((weak)) uint8_t *dm_fps_state;

static inline uint64_t movie_present_now(void) {
    if (atomic_load_explicit(&g_movie_present_hook_used, memory_order_acquire))
        return atomic_load_explicit(&g_movie_presents, memory_order_relaxed);
    return dm_guest_frame();
}

static inline int movie_target_fps_now(void) {
    int t = atomic_load_explicit(&g_movie_target_fps, memory_order_relaxed);
    if (t > 0) return t;
    if (dm_fps_state) {
        uint32_t bits = __atomic_load_n((const uint32_t *)(const void *)dm_fps_state, __ATOMIC_RELAXED);
        float f = 0.0f;
        memcpy(&f, &bits, 4);
        if (f >= 1.0f && f <= 240.0f) return (int)(f + 0.5f);
    }
    return 60;
}

void dm_movie_present(int target_fps) {
    atomic_store_explicit(&g_movie_present_hook_used, 1, memory_order_release);
    atomic_fetch_add_explicit(&g_movie_presents, 1, memory_order_relaxed);
    if (target_fps > 0) atomic_store_explicit(&g_movie_target_fps, target_fps, memory_order_relaxed);
}

void dm_movie_decode_wait(uint64_t wait_ns) {
    if (wait_ns) atomic_fetch_add_explicit(&g_movie_decode_wait_ns, wait_ns, memory_order_relaxed);
}

int dm_movie_playing(void) { uint64_t t = atomic_load_explicit(&g_movie_pic_ns, memory_order_relaxed); return t && now_ns() - t < MD_PLAYING_NS; }

void dm_movie_picture_ex(uint64_t interval_ns, uint64_t wall_ns, uint64_t decode_wait_ns) {
    atomic_store_explicit(&g_movie_itv_us, (uint32_t)(interval_ns / 1000 < UINT32_MAX ? interval_ns / 1000 : 0), memory_order_relaxed);
    atomic_store_explicit(&g_movie_pic_ns, now_ns(), memory_order_relaxed);
    uint64_t pres = movie_present_now();
    pthread_mutex_lock(&g_movie_win_mu);
    if (!interval_ns) {
        g_movie_win.count = 0;
        g_movie_win.head = 0;
        g_movie_win.itv_ns = 0;
        g_movie_win.lifted = 0;
        pthread_mutex_unlock(&g_movie_win_mu);
        return;
    }
    if (g_movie_win.count > 0) {
        uint32_t prev = (g_movie_win.head + MD_STARVE_WIN - 1u) % MD_STARVE_WIN;
        uint64_t prev_w = g_movie_win.wall[prev];
        uint64_t prev_itv = g_movie_win.itv_ns;
        int itv_changed = (prev_itv != 0) &&
                          (interval_ns * 4ull > prev_itv * 5ull || interval_ns * 5ull < prev_itv * 4ull);
        if (wall_ns < prev_w || (wall_ns - prev_w) >= MD_PLAYING_NS || itv_changed) {
            g_movie_win.count = 0;
            g_movie_win.head = 0;
            g_movie_win.lifted = 0;
        }
    }
    g_movie_win.itv_ns = interval_ns;
    g_movie_win.wall[g_movie_win.head] = wall_ns;
    g_movie_win.pres[g_movie_win.head] = pres;
    g_movie_win.wait[g_movie_win.head] = decode_wait_ns;
    g_movie_win.head = (g_movie_win.head + 1u) % MD_STARVE_WIN;
    if (g_movie_win.count < MD_STARVE_WIN) g_movie_win.count++;

    if (g_movie_win.count == MD_STARVE_WIN) {
        uint64_t dt[MD_STARVE_WIN - 1], dp[MD_STARVE_WIN - 1], dw[MD_STARVE_WIN - 1];
        uint64_t sum_dt = 0, sum_dp = 0, sum_dw = 0;
        uint32_t max_j = 0;
        for (uint32_t j = 0; j < MD_STARVE_WIN - 1u; j++) {
            uint32_t i0 = (g_movie_win.head + j) % MD_STARVE_WIN;
            uint32_t i1 = (g_movie_win.head + j + 1u) % MD_STARVE_WIN;
            dt[j] = g_movie_win.wall[i1] >= g_movie_win.wall[i0] ? (g_movie_win.wall[i1] - g_movie_win.wall[i0]) : 0;
            dp[j] = g_movie_win.pres[i1] >= g_movie_win.pres[i0] ? (g_movie_win.pres[i1] - g_movie_win.pres[i0]) : 0;
            dw[j] = g_movie_win.wait[i1] >= g_movie_win.wait[i0] ? (g_movie_win.wait[i1] - g_movie_win.wait[i0]) : 0;
            sum_dt += dt[j];
            sum_dp += dp[j];
            sum_dw += dw[j];
            if (dt[j] > dt[max_j]) max_j = j;
        }
        const uint64_t n_eff = (uint64_t)(MD_STARVE_WIN - 2u); // 6 intervals after dropping single longest wall gap
        const uint64_t wall_trim = sum_dt - dt[max_j];
        const uint64_t pres_trim = sum_dp - dp[max_j];
        const uint64_t wait_trim = sum_dw - dw[max_j];
        const uint64_t media_trim = n_eff * interval_ns;
        const int slow_rt = (wall_trim > 0) && (media_trim * 4ull < wall_trim * 3ull);         // < 0.75x real-time
        const int frame_lim = (pres_trim > 0) && (n_eff * 10ull <= pres_trim * 11ull);         // <= 1.1 pic/present
        const int dec_ok = (wall_trim > 0) && (wait_trim * 2ull < wall_trim);                  // decode wait < 50% wall
        if (!g_movie_win.lifted) {
            if (slow_rt && frame_lim && dec_ok) g_movie_win.lifted = 1;
        } else {
            const int still_frame_lim = (pres_trim > 0) && (n_eff * 100ull <= pres_trim * 135ull);
            if (!still_frame_lim || !dec_ok) g_movie_win.lifted = 0;
        }
    }
    pthread_mutex_unlock(&g_movie_win_mu);
}

void dm_movie_picture(uint64_t interval_ns) {   // a video picture handed out now (interval_ns: the stream's picture interval, 0 = not known)
    dm_movie_picture_ex(interval_ns, now_ns(), atomic_load_explicit(&g_movie_decode_wait_ns, memory_order_relaxed));
}

void dm_movie_stopped(void) {
    atomic_store_explicit(&g_movie_pic_ns, 0, memory_order_relaxed);
    pthread_mutex_lock(&g_movie_win_mu);
    g_movie_win.count = 0;
    g_movie_win.head = 0;
    g_movie_win.itv_ns = 0;
    g_movie_win.lifted = 0;
    pthread_mutex_unlock(&g_movie_win_mu);
}

uint64_t dm_movie_picture_ns(uint32_t *interval_us) {   // when a video decoder last handed out a picture (now_ns; 0: stopped since) and that movie's picture interval (hle_codec_video.c dm_movie_state)
    if (interval_us) *interval_us = atomic_load_explicit(&g_movie_itv_us, memory_order_relaxed);
    return atomic_load_explicit(&g_movie_pic_ns, memory_order_relaxed);
}
// The playing movie's pictures a second, rounded (0 = no movie playing, or its rate is not known)
int dm_movie_fps(void) { uint32_t us = atomic_load_explicit(&g_movie_itv_us, memory_order_relaxed); return dm_movie_playing() && us ? (int)((1000000u + us / 2) / us) : 0; }

// Effective movie Hz for frame-step cap lift (seedds/nxnative 69ce536, MIT):
// Under a < 50 fps target, only lifts to 50+ Hz when the 8-picture window proves frame-limited starvation.
int dm_movie_hz(void) {
    if (!dm_movie_playing()) return 0;
    int stream_fps = dm_movie_fps();
    if (stream_fps < 50) return stream_fps ? stream_fps : 30;
    int target = movie_target_fps_now();
    if (target >= 50) return stream_fps;
    pthread_mutex_lock(&g_movie_win_mu);
    int lifted = g_movie_win.lifted;
    pthread_mutex_unlock(&g_movie_win_mu);
    return lifted ? stream_fps : target;
}
// Memory pressure callback: reclaim unused output frame buffers, unowned video input buffers, BGRA scratch,
// VideoToolbox replay history / idle sessions, and Switch 2 nn::codec video decoder pools on idle decoders (> 2 s since last picture).
#define DM_MOVIE_MEMORY_PRESSURE_DEFINED 1
void dm_movie_memory_pressure(int level) {
    if (level < 1) return;
    dm_movie_cv_mp_fn_t cv_mp_fn = atomic_load_explicit(&g_dm_cv_mp_cb, memory_order_acquire);
    if (cv_mp_fn) cv_mp_fn(level);
    uint64_t pic_ns = atomic_load_explicit(&g_movie_pic_ns, memory_order_relaxed);
    uint64_t now = now_ns();
    int idle = !pic_ns || (now >= pic_ns && now - pic_ns > 2000000000ull);
    size_t freed = 0;
    pthread_mutex_lock(&g_mdec_mu);
    for (int idx = 0; idx < MD_REG_MAX; idx++) {
        mdec_t *d = g_mdec[idx];
        if (!d) continue;
        // Acquire d->dmu before d->mu (canonical lock order) so md_pump is never concurrently decoding d->in[] / d->vpx / d->avc.
        if (pthread_mutex_trylock(&d->dmu) == 0) {
            int can_trim = 0;
            if (pthread_mutex_trylock(&d->mu) == 0) {
                can_trim = idle || !d->started;
                if (can_trim) {
                    int any_cli = 0;
                    for (int k = 0; k < d->nout; k++) {
                        if (d->out[k].cli) any_cli = 1;
                        if (!d->out[k].used && !d->out[k].cli && d->out[k].frm) {
                            freed += d->out[k].cap;
                            free(d->out[k].frm);
                            d->out[k].frm = NULL;
                            d->out[k].cap = 0;
                            d->out[k].bytes = 0;
                            d->out[k].pic = 0;
                        }
                    }
                    if (!MD_AUDIO(d)) {
                        int nin = md_input_count(d);
                        for (int i = 0; i < nin; i++) {
                            if (d->in[i] && !d->inown[i] && !d->instale[i]) {
                                int busy = 0;
                                for (int j = 0; j < d->npend; j++) if (d->pend[j].in == i) { busy = 1; break; }
                                if (!busy) {
                                    freed += d->incap[i];
                                    free(d->in[i]);
                                    d->in[i] = NULL;
                                    d->incap[i] = 0;
                                }
                            }
                        }
                        if ((!d->started || !any_cli) && d->bgra) {
                            freed += d->bgra_cap;
                            free(d->bgra);
                            d->bgra = NULL;
                            d->bgra_cap = 0;
                        }
                    }
                }
                pthread_mutex_unlock(&d->mu);
            }
            if (can_trim) {
                if (d->vpx) mvpx_flush(d->vpx);
                if (d->avc) {
                    dm_movie_mavc_trim_fn_t trim_fn = atomic_load_explicit(&g_dm_mavc_trim_cb, memory_order_acquire);
                    if (trim_fn) trim_fn(d->avc);
                }
            }
            pthread_mutex_unlock(&d->dmu);
        }
    }
    pthread_mutex_unlock(&g_mdec_mu);
    if (freed) LOG("[movie] memory pressure %d reclaimed %zu KB of idle movie buffers", level, freed >> 10);
}
static void *msym(const char *n) { void *p = guest_sym(n); if (!p) die("movie: missing SDK symbol %s", n); return p; }
// SDK 1.3.1 exports mutable Buffer getters. Both overloads take the same this pointer.
static void *buffer_getter(const char *const_name, const char *mutable_name) {
    void *p = guest_sym(const_name);
    if (!p) p = guest_sym(mutable_name);
    if (!p) die("movie: missing SDK symbol %s or %s", const_name, mutable_name);
    return p;
}
static void md_syms(void) {
    if (G.signal) return;
    G.set_data = msym("_ZN5movie6Buffer18SetDataAndCapacityEPvm");
    G.set_range = msym("_ZN5movie6Buffer8SetRangeEii");
    G.data = buffer_getter("_ZNK5movie6Buffer4DataEv", "_ZN5movie6Buffer4DataEv");
    G.cap = buffer_getter("_ZNK5movie6Buffer8CapacityEv", "_ZN5movie6Buffer8CapacityEv");
    G.set_i32 = msym("_ZN5movie9MediaData8SetInt32EPKci");
    G.set_str = guest_sym("_ZN5movie9MediaData9SetStringEPKcS2_");
    G.set_rect = msym("_ZN5movie9MediaData7SetRectEPKciiii");
    G.find_i32 = msym("_ZNK5movie9MediaData9FindInt32EPKcPi");
    G.find_buf = msym("_ZNK5movie9MediaData10FindBufferEPKcPPNS_6BufferE");
    G.size = buffer_getter("_ZNK5movie6Buffer4SizeEv", "_ZN5movie6Buffer4SizeEv");
    G.signal = msym("_ZN2nn2os11SignalEventEPNS0_9EventTypeE");
}
static mdec_t *md_of(void **self) { return self ? (mdec_t *)self[1] : NULL; }

static int md_has_halley_nx_movie_player(const module_t *m) {
    static const char player[] = "N6Halley13NXMoviePlayerE";
    static const char plugin[] = "Movie/NX";
    if (!m->ro_off || m->ro_off >= m->data_off || m->data_off > m->size) return 0;
    const uint8_t *ro = m->base + m->ro_off;
    size_t size = m->data_off - m->ro_off;
    return memmem(ro, size, player, sizeof player) && memmem(ro, size, plugin, sizeof plugin);
}

static pthread_once_t md_aac_capacity_once = PTHREAD_ONCE_INIT;
static int md_aac_sdk_capacity;
static void md_detect_aac_capacity(void) {
    // Halley's Switch player halves the SDK capacity when allocating its PCM16 buffer.
    // Its player RTTI and plugin name are present in both shipped Halley generations.
    for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) {
        md_aac_sdk_capacity = md_has_halley_nx_movie_player(&g_mod[i]);
        break;
    }
}
// An EventType pointer that can be signalled: 8-byte aligned and readable (fast check for guest heap / modules before vm_read_overwrite fallback)
static int ev_ok(const void *p) {
    uintptr_t a = (uintptr_t)p;
    if (a < 0x100000000ull || (a & 7u)) return 0;
    if (dm_guest_heap_readable((uint64_t)a, sizeof(uint64_t)) || module_of(p)) return 1;
    uint64_t w; vm_size_t got = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)a, sizeof w, (vm_address_t)&w, &got) == KERN_SUCCESS && got == sizeof w;
}
// The SDK keeps only the pointer to the client's struct (DecoderImpl::RegisterClientEvents: str x1, [x0, #0xd0]) and reads the entry each time it signals, skipping a null one
// (SendOutputBufferEventAvailableToClient and the others, subsdk0+0x1feb0 in DRAGON QUEST XI S). That game's movie player registers its struct before it fills it (main+0x39edab0, right after
// the Decoder constructor: leftover values such as 0xe00000010, sometimes 0 or a stray pointer), so the entry is read at signal time; when it is not an event (any longer), the event it held
// at registration is used, if any
static void md_event(mdec_t *d, int i) {   // 0 input 1 output 2 format 3 error
    void *p = NULL;
    if (d->evc) {
        uintptr_t slot_addr = (uintptr_t)&d->evc[i];
        if (dm_guest_as_contains(slot_addr) || module_of(&d->evc[i])) {
            memcpy(&p, &d->evc[i], sizeof p);
        } else {
            vm_size_t got = 0;
            if (vm_read_overwrite(mach_task_self(), (vm_address_t)slot_addr, sizeof p, (vm_address_t)&p, &got) != KERN_SUCCESS || got != sizeof p) p = NULL;
        }
    }
    void *live = p;
    if (!p || !ev_ok(p)) p = d->ev[i];
    if (p) G.signal(p);
    else if (live) { static _Atomic int red; if (red++ < 8) LOG("[RED] movie: decoder %p event %d not delivered: the client's entry %p is not an event", (void *)d, i, live); }
}
// Deferred events: "input available" after Start / Flush. The SDK's decoder signals it asynchronously from its own codec thread; Metroid Dread calls InitializeMultiWaitHolder before RegisterClientEvents
// and only later links the holders into its MultiWait. Signalled synchronously inside Start, the holders were not linked yet and SignalEvent crashed in MultiWaitImpl::NotifyAndWakeupThread on a null MultiWait (0x20)
// (it showed only when a decoder was built a second time in the same memory). A guest thread now signals it about 2 ms later (SignalEvent is guest code and must be called on a guest thread); the destructor drops that decoder's pending signals under the same lock.
// The movie player's dispatcher and worker must also finish their requests before the posting thread continues; the shared SVC wake handoff supplies that ordering (hle_thread.c).
// g_dfmu and each decoder's dmu are held while guest code signals events, so guest threads take them with dm_host_lock: a thread waiting for one counts as blocked, and the
// signaller's handoff does not wait for it (Kirby and the Forgotten Land froze at its first guide movie: the handoff waited for the input thread, which waited for dmu)
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size);
void dm_host_lock(pthread_mutex_t *m);   // hle_thread.c
static pthread_mutex_t g_dfmu = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t g_dfcv = PTHREAD_COND_INITIALIZER;
static struct { void *d; int ev; uint64_t due; } g_dfq[64]; static int g_ndfq, g_dfthr;
static void md_defer_body(void *arg);
static void md_defer_at(void *d, int ev, uint64_t due) {
    dm_host_lock(&g_dfmu);
    if (!g_dfthr) { g_dfthr = 1; dm_guest_thread_spawn(md_defer_body, NULL, 16, 64 << 10); }
    for (int i = 0; i < g_ndfq; i++) if (g_dfq[i].d == d && g_dfq[i].ev == ev && g_dfq[i].due <= due) { pthread_mutex_unlock(&g_dfmu); return; }   // already due by then
    if (g_ndfq < 64) g_dfq[g_ndfq++] = (__typeof__(g_dfq[0])){d, ev, due};
    else LOG("[RED] movie: deferred event queue full, dropping one");
    pthread_cond_signal(&g_dfcv); pthread_mutex_unlock(&g_dfmu);
}
static void md_defer(void *d, int ev) { md_defer_at(d, ev, now_ns() + 2000000); }
static void md_defer_drop(void *d) {
    dm_host_lock(&g_dfmu);
    int n = 0; for (int i = 0; i < g_ndfq; i++) if (g_dfq[i].d != d) g_dfq[n++] = g_dfq[i];
    g_ndfq = n; pthread_mutex_unlock(&g_dfmu);
}
// signal under the lock: the destructor first drops pending entries under it, so a signal never interleaves with destruction
static void md_defer_body(void *arg) {
    (void)arg;
    dm_host_lock(&g_dfmu);
    for (;;) {
        uint64_t now = now_ns(), next = 0; int k = -1;
        for (int i = 0; i < g_ndfq && k < 0; i++) { if (g_dfq[i].due <= now) k = i; else if (!next || g_dfq[i].due < next) next = g_dfq[i].due; }
        if (k >= 0) {
            mdec_t *d = g_dfq[k].d; int e = g_dfq[k].ev;
            memmove(g_dfq + k, g_dfq + k + 1, (size_t)(--g_ndfq - k) * sizeof *g_dfq);
            // Not after Stop: the game takes its events apart right after Stop (a Stop within 2 ms of a Flush let the deferred signal hit events being torn down). An output event
            // only while an output is queued: an acquisition can re-arm it after a Flush emptied the queue (upstream NXNative d1d126e3c). Stop takes these locks in the same order
            dm_host_mutex_lock(&d->mu);
            int ready = d->started && (e != 1 || md_out_can_signal(d));
            pthread_mutex_unlock(&d->mu);
            if (ready) md_event(d, e);
            continue;
        }
        if (!next) pthread_cond_wait(&g_dfcv, &g_dfmu);
        else { uint64_t w = next - now; struct timespec ts = { (time_t)(w / 1000000000u), (long)(w % 1000000000u) }; pthread_cond_timedwait_relative_np(&g_dfcv, &g_dfmu, &ts); }
    }
}
// A VideoToolbox session iOS invalidated while the app was in the background (kVTInvalidSessionErr, -12903) is dropped and a fresh one starts at the stream's next key frame
// (hle_movie_av1.c, hle_movie_avc.c): the profile's movie_restart, DM_MOVIE_RESTART (1 on, 0 off) overriding it. Read only when that error comes, so not cached
int movie_vt_restart(void) { const char *e = getenv("DM_MOVIE_RESTART"); return e && *e ? *e != '0' : DM_GAME_MOVIE_RESTART; }
// Lean default: count calls silently; DM_DIAG=1 restores the legacy first-12 + 2^k cadence; DM_MOVIE_TRACE=1 logs every call with the calling thread and decoder (Unity drives audio and video decoders from one thread)
static int md_trace_all(void) {
    static int on = -1;
    int v = __atomic_load_n(&on, __ATOMIC_RELAXED);
    if (v < 0) {
        const char *e = getenv("DM_MOVIE_TRACE");
        v = e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
        __atomic_store_n(&on, v, __ATOMIC_RELAXED);
    }
    return v;
}
#define MD_TRACE(d, slot, fmt, ...) do { unsigned long n_ = ++(d)->ncall[slot]; \
    if (md_trace_all()) LOG("[movie] [%p] [%p] " fmt, (void *)pthread_self(), (void *)(d), ##__VA_ARGS__); \
    else if (dm_diag_on() && (n_ <= 12 || !(n_ & (n_ - 1)))) LOG("[movie] " fmt, ##__VA_ARGS__); } while (0)

// VP9 key frame uncompressed header → width and height (VP9 spec 6.2: frame_marker, profile, show_existing_frame, frame_type, show_frame, error_resilient_mode, sync code, color config, frame_size)
static int vp9_size(const uint8_t *p, int n, int *w, int *h) {
    int bit = 0;
    #define RB(k) ({ unsigned v_ = 0; for (int i_ = 0; i_ < (k); i_++, bit++) { if (bit >> 3 >= n) return 0; v_ = v_ << 1 | (p[bit >> 3] >> (7 - (bit & 7)) & 1); } v_; })
    if (RB(2) != 2) return 0;
    unsigned lo = RB(1), hi = RB(1), prof = hi << 1 | lo;
    if (prof == 3) RB(1);
    if (RB(1)) return 0;                       // show_existing_frame
    if (RB(1) != 0) return 0;                  // not a key frame
    RB(2);                                     // show_frame, error_resilient_mode
    if (RB(24) != 0x498342) return 0;
    if (prof >= 2) RB(1);
    if (RB(3) != 7) { RB(1); if (prof == 1 || prof == 3) RB(3); }
    else if (prof == 1 || prof == 3) RB(1);
    *w = (int)RB(16) + 1; *h = (int)RB(16) + 1;
    #undef RB
    return 1;
}
// VP8 key frame: frame tag, sync code, then 14-bit width and height (RFC 6386 section 9.1).
static int vp8_size(const uint8_t *p, int n, int *w, int *h) {
    if (n < 10 || (p[0] & 1) || memcmp(p + 3, "\x9d\x01\x2a", 3)) return 0;
    int x = (p[6] | p[7] << 8) & 0x3fff, y = (p[8] | p[9] << 8) & 0x3fff;
    if (!x || !y) return 0;
    *w = x; *h = y; return 1;
}
static void md_dims(const mdec_t *d, int *w, int *h, int *stride, int *slice) {
    *w = d->w > 0 ? d->w : 1920; *h = d->h > 0 ? d->h : 1080;
    *stride = *w; *slice = *h;
}

// ---------- Host decoding thread ----------
enum { MDJ_NONE, MDJ_DECODE, MDJ_CLOSE, MDJ_QUIT, MDJ_TAKE };
static int md_threads(void) { long n = sysconf(_SC_NPROCESSORS_ONLN); return n >= 8 ? 4 : 2; }
vpx_codec_err_t md_vpx_open(vpx_codec_ctx_t *ctx, int vp9, unsigned w, unsigned h) {
    vpx_codec_dec_cfg_t cfg = { .threads = (unsigned)md_threads(), .w = w, .h = h };
    vpx_codec_err_t e = vpx_codec_dec_init(ctx, vp9 ? vpx_codec_vp9_dx() : vpx_codec_vp8_dx(), &cfg, 0);
    if (!e && vp9) vpx_codec_control(ctx, VP9D_SET_ROW_MT, 1);
    return e;
}
// I420 (libvpx) or NV12 (VideoToolbox, hle_movie_vp9.c) → NV12 into separate Y and interleaved UV planes (strides ystride / uvstride); a smaller picture is padded with black, a larger one cropped
void md_nv12_planes(const vpx_image_t *im, uint8_t *ydst, size_t ystride, uint8_t *uvdst, size_t uvstride, int w, int h) {
    if (!im || !ydst || !uvdst || w <= 0 || h <= 0 || ystride < (size_t)w || uvstride < (size_t)w ||
        !im->planes[0] || !im->planes[1] || (im->fmt != VPX_IMG_FMT_NV12 && !im->planes[2])) return;
    int cw = im->d_w < (unsigned)w ? (int)im->d_w : w;
    int ch = im->d_h < (unsigned)h ? (int)im->d_h : h;
    int uvh = h / 2;
    if (cw < w || ch < h) {
        for (int y = 0; y < h; y++) memset(ydst + (size_t)y * ystride, 16, (size_t)w);
        for (int y = 0; y < uvh; y++) memset(uvdst + (size_t)y * uvstride, 128, (size_t)w);
    }
    if (cw == w && im->stride[0] == w && ystride == (size_t)w) {
        if (ch > 0) {
            size_t yn = (size_t)ch * (size_t)w;
            if (yn >= 65536u) dm_copy_big(ydst, im->planes[0], yn, 5);
            else memcpy(ydst, im->planes[0], yn);
        }
    } else {
        for (int y = 0; y < ch; y++) memcpy(ydst + (size_t)y * ystride, im->planes[0] + (ptrdiff_t)y * im->stride[0], (size_t)cw);
    }
    int cw2 = (cw + 1) / 2, ch2 = (ch + 1) / 2;
    int uvr = ch2 < uvh ? ch2 : uvh;
    if (im->fmt == VPX_IMG_FMT_NV12) {   // the chroma already interleaved: one byte per luma column
        size_t uvb = (size_t)cw2 * 2;
        if (uvb > (size_t)w) uvb = (size_t)w;
        if (im->stride[1] > 0 && uvb > (size_t)im->stride[1]) uvb = (size_t)im->stride[1];
        if (cw == w && uvb == (size_t)w && im->stride[1] == w && uvstride == (size_t)w) {
            if (uvr > 0) {
                size_t uvn = (size_t)uvr * (size_t)w;
                if (uvn >= 65536u) dm_copy_big(uvdst, im->planes[1], uvn, 5);
                else memcpy(uvdst, im->planes[1], uvn);
            }
        } else {
            for (int y = 0; y < uvr; y++) memcpy(uvdst + (size_t)y * uvstride, im->planes[1] + (ptrdiff_t)y * im->stride[1], uvb);
        }
        return;
    }
    int pairs = (cw2 * 2 <= w) ? cw2 : (w / 2);
    if (pairs > 0 && uvr > 0 && im->stride[1] >= pairs && im->stride[2] >= pairs &&
        dm_i420_uv_interleave(uvdst, uvstride, im->planes[1], (size_t)im->stride[1],
                              im->planes[2], (size_t)im->stride[2], (uint32_t)pairs, (uint32_t)uvr)) {
        return;
    }
    for (int y = 0; y < uvr; y++) {
        const uint8_t *u = im->planes[1] + (ptrdiff_t)y * im->stride[1], *v = im->planes[2] + (ptrdiff_t)y * im->stride[2];
        uint8_t *o = uvdst + (size_t)y * uvstride;
        int x = 0;
#ifdef __aarch64__
        for (; x + 16 <= cw2 && 2 * (x + 16) <= w; x += 16) { uint8x16x2_t t = { { vld1q_u8(u + x), vld1q_u8(v + x) } }; vst2q_u8(o + 2 * x, t); }
#endif
        for (; x < cw2 && 2 * x + 1 < w; x++) { o[2 * x] = u[x]; o[2 * x + 1] = v[x]; }
    }
}
// I420 (libvpx) or NV12 (VideoToolbox, hle_movie_vp9.c) → NV12 (stride = width, plane height = height); a smaller picture is padded with black, a larger one cropped
void md_nv12(const vpx_image_t *im, uint8_t *dst, int w, int h) {
    if (!dst || w <= 0 || h <= 0) return;
    md_nv12_planes(im, dst, (size_t)w, dst + (size_t)w * (size_t)h, (size_t)w, w, h);
}
// I420 or NV12 → RGBA (row stride dst_stride): by the colour space (BT.601 / BT.709 / BT.2020; when undeclared BT.709 from 720 lines up, else BT.601) and range the picture declares,
// exact 32-bit fixed point (16 fractional bits); NEON 16 pixels/iter on AArch64 with scalar tail, bit-exact with scalar; a smaller picture is padded with opaque black, a larger one cropped
void md_rgba_strided(const vpx_image_t *im, uint8_t *dst, int w, int h, size_t dst_stride) {
    if (!im || !dst || w <= 0 || h <= 0 || dst_stride < (size_t)w * 4 ||
        !im->planes[0] || !im->planes[1] || (im->fmt != VPX_IMG_FMT_NV12 && !im->planes[2])) return;
    int full = im->range == VPX_CR_FULL_RANGE;
    int b2020 = im->cs == VPX_CS_BT_2020;
    int b709 = !b2020 && (im->cs == VPX_CS_BT_709 || (im->cs == VPX_CS_UNKNOWN && h >= 720));
    double ky = full ? 1.0 : 255.0 / 219.0, kc = full ? 1.0 : 255.0 / 224.0;
    double rv = b2020 ? 1.4746 : b709 ? 1.5748 : 1.402;
    double gu = b2020 ? 0.1646 : b709 ? 0.1873 : 0.3441;
    double gv = b2020 ? 0.5714 : b709 ? 0.4681 : 0.7141;
    double bu = b2020 ? 1.8814 : b709 ? 1.8556 : 1.772;
    int Y = (int)(ky * 65536), RV = (int)(rv * kc * 65536), GU = (int)(gu * kc * 65536), GV = (int)(gv * kc * 65536), BU = (int)(bu * kc * 65536), y0 = full ? 0 : 16;
    int cw = im->d_w < (unsigned)w ? (int)im->d_w : w;
    int ch = im->d_h < (unsigned)h ? (int)im->d_h : h;
    if (cw < w || ch < h) {
        uint32_t blk = 0xff000000u;
        if (cw < w) {
            for (int y = 0; y < ch; y++) {
                uint8_t *row = dst + (size_t)y * dst_stride;
                for (int x = cw; x < w; x++) memcpy(row + (size_t)x * 4, &blk, 4);
            }
        }
        for (int y = ch; y < h; y++) {
            uint8_t *row = dst + (size_t)y * dst_stride;
            for (int x = 0; x < w; x++) memcpy(row + (size_t)x * 4, &blk, 4);
        }
    }
    int nv12 = im->fmt == VPX_IMG_FMT_NV12;
    if (nv12 && cw >= 64 && ch >= 2 && (size_t)cw * (size_t)ch >= 4096u && im->stride[0] > 0 && im->stride[1] > 0) {
        const int32_t coeffs[6] = { Y, RV, GU, GV, BU, y0 };
        if (dm_fast_nv12_to_rgba_try(dst, dst_stride, im->planes[0], (size_t)im->stride[0],
                                     im->planes[1], (size_t)im->stride[1], (uint32_t)cw, (uint32_t)ch, coeffs))
            return;
    } else if (!nv12 && cw > 0 && ch > 0 && im->stride[0] >= cw && im->stride[1] >= ((cw + 1) >> 1) && im->stride[2] >= ((cw + 1) >> 1)) {
        const int32_t coeffs[6] = { Y, RV, GU, GV, BU, y0 };
        if (dm_i420_to_rgba(dst, dst_stride, im->planes[0], (size_t)im->stride[0],
                            im->planes[1], (size_t)im->stride[1],
                            im->planes[2], (size_t)im->stride[2], (uint32_t)cw, (uint32_t)ch, coeffs))
            return;
    }
    #define CL(v) ((v) < 0 ? 0 : (v) > 255 ? 255 : (v))
    const uint8_t *pv_base = nv12 ? im->planes[1] + 1 : im->planes[2];
    int sv = nv12 ? im->stride[1] : im->stride[2];
    int cs = nv12 ? 2 : 1;
#ifdef __aarch64__
    int16x8_t v_y0 = vdupq_n_s16((int16_t)y0), v_128 = vdupq_n_s16(128);
    int32x4_t v_Y = vdupq_n_s32(Y), v_RV = vdupq_n_s32(RV), v_GU = vdupq_n_s32(GU), v_GV = vdupq_n_s32(GV), v_BU = vdupq_n_s32(BU), v_half = vdupq_n_s32(32768);
    uint8x16_t v_a = vdupq_n_u8(255);
#endif
    for (int y = 0; y < ch; y++) {
        const uint8_t *py = im->planes[0] + (ptrdiff_t)y * im->stride[0];
        const uint8_t *pu = im->planes[1] + (ptrdiff_t)(y >> 1) * im->stride[1];
        const uint8_t *pv = pv_base + (ptrdiff_t)(y >> 1) * sv;
        uint8_t *o = dst + (size_t)y * dst_stride;
        int x = 0;
#ifdef __aarch64__
        for (; x + 16 <= cw; x += 16) {
            uint8x16_t yv = vld1q_u8(py + x);
            int16x8_t y_lo = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(vget_low_u8(yv))), v_y0);
            int16x8_t y_hi = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(vget_high_u8(yv))), v_y0);
            int32x4_t l0 = vmlaq_s32(v_half, vmovl_s16(vget_low_s16(y_lo)), v_Y);
            int32x4_t l1 = vmlaq_s32(v_half, vmovl_s16(vget_high_s16(y_lo)), v_Y);
            int32x4_t l2 = vmlaq_s32(v_half, vmovl_s16(vget_low_s16(y_hi)), v_Y);
            int32x4_t l3 = vmlaq_s32(v_half, vmovl_s16(vget_high_s16(y_hi)), v_Y);
            uint8x8_t u8, v8;
            if (nv12) { uint8x8x2_t uv = vld2_u8(pu + x); u8 = uv.val[0]; v8 = uv.val[1]; }
            else { u8 = vld1_u8(pu + (x >> 1)); v8 = vld1_u8(pv + (x >> 1)); }
            int16x8_t u16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(u8)), v_128);
            int16x8_t v16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(v8)), v_128);
            int32x4_t u_lo = vmovl_s16(vget_low_s16(u16)), u_hi = vmovl_s16(vget_high_s16(u16));
            int32x4_t v_lo = vmovl_s16(vget_low_s16(v16)), v_hi = vmovl_s16(vget_high_s16(v16));
            int32x4_t cr_lo = vmulq_s32(v_lo, v_RV), cr_hi = vmulq_s32(v_hi, v_RV);
            int32x4_t cg_lo = vnegq_s32(vmlaq_s32(vmulq_s32(u_lo, v_GU), v_lo, v_GV));
            int32x4_t cg_hi = vnegq_s32(vmlaq_s32(vmulq_s32(u_hi, v_GU), v_hi, v_GV));
            int32x4_t cb_lo = vmulq_s32(u_lo, v_BU), cb_hi = vmulq_s32(u_hi, v_BU);
            uint8x16_t r8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cr_lo, cr_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cr_lo, cr_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cr_hi, cr_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cr_hi, cr_hi)), 16)))));
            uint8x16_t g8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cg_lo, cg_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cg_lo, cg_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cg_hi, cg_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cg_hi, cg_hi)), 16)))));
            uint8x16_t b8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cb_lo, cb_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cb_lo, cb_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cb_hi, cb_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cb_hi, cb_hi)), 16)))));
            uint8x16x4_t out = { { r8, g8, b8, v_a } };
            vst4q_u8(o + 4 * x, out);
        }
#endif
        for (; x < cw; x++) {
            int l = (py[x] - y0) * Y, u = pu[(x >> 1) * cs] - 128, v = pv[(x >> 1) * cs] - 128;
            int r = (l + RV * v + 32768) >> 16, g = (l - GU * u - GV * v + 32768) >> 16, b = (l + BU * u + 32768) >> 16;
            o[4 * x] = (uint8_t)CL(r); o[4 * x + 1] = (uint8_t)CL(g); o[4 * x + 2] = (uint8_t)CL(b); o[4 * x + 3] = 255;
        }
    }
    #undef CL
}
void md_rgba(const vpx_image_t *im, uint8_t *dst, int w, int h) {
    if (w <= 0 || h <= 0) return;
    md_rgba_strided(im, dst, w, h, (size_t)w * 4);
}
// decode one packet into output slot slot: 1 = a picture came out, 0 = none (hidden frame or error)
// VP9 goes to VideoToolbox where the device has a hardware VP9 decoder, else (and for a stream VideoToolbox gives over) to libvpx, VP8 to libvpx (hle_movie_vp9.c)
static int md_vpx(mdec_t *d, const uint8_t *p, int n, int slot) {
    const char *codec = d->type == MD_TYPE_VP8 ? "VP8" : "VP9";
    if (!d->vpx) d->vpx = mvpx_new(d->type == MD_TYPE_VP9, (unsigned)d->w, (unsigned)d->h, &d->vt);
    const vpx_image_t *last = NULL;
    uint64_t dec_t0 = now_ns();
    int r = mvpx_decode_deferred ? mvpx_decode_deferred(d->vpx, p, (size_t)n, &last) : mvpx_decode(d->vpx, p, (size_t)n, &last);
    dm_movie_decode_wait(now_ns() - dec_t0);
    if (r < 0) { if (!d->red_dec++) LOG("[RED] movie: %s decode error (first case, %d bytes): %s", codec, n, mvpx_error(d->vpx)); return 0; }
    if (!r) return 0;
    if (last->fmt != VPX_IMG_FMT_I420 && last->fmt != VPX_IMG_FMT_NV12) { if (!d->red_img++) LOG("[RED] movie: %s picture format %#x is not I420 (4:2:0 8-bit), outputting a black frame", codec, last->fmt); return 0; }
    d->vpx_cs = last->cs; d->vpx_full = last->range == VPX_CR_FULL_RANGE;
    if ((int)last->d_w != d->w || (int)last->d_h != d->h) { if (!d->red_img++) LOG("[RED] movie: %s picture %u×%u does not match the output %d×%d (first case), cropping / padding with black", codec, last->d_w, last->d_h, d->w, d->h); }
    if (d->w <= 0 || d->h <= 0 || d->w > 8192 || d->h > 8192) return 0;
    int rgba = d->fmt == MD_FMT_ABGR;
    size_t need = (size_t)d->w * d->h * (rgba ? 4 : 3) / (rgba ? 1 : 2);
    if (d->out[slot].cap < need) { uint8_t *nb = malloc(need); if (!nb) return 0; free(d->out[slot].frm); d->out[slot].frm = nb; d->out[slot].cap = need; }   // a Configure after Reset may change the size
    if (mvpx_lock_picture && !mvpx_lock_picture(d->vpx, &last)) return 0;
    if (rgba) md_rgba(last, d->out[slot].frm, d->w, d->h); else md_nv12(last, d->out[slot].frm, d->w, d->h);
    return 1;
}
// ---------- Vorbis ----------
// The demuxer hands over raw Vorbis packets (WebM blocks); stb_vorbis reads Ogg pages, so each packet goes in as one page of its own: the three headers first
// (identification and setup from Configure, a comment header made up here: stb_vorbis only checks its type), then one page per audio packet. The page CRC is filled in:
// stb_vorbis checks it while resynchronising after an error
static uint32_t g_ogg_crc_tbl[256];
static pthread_once_t g_ogg_crc_once = PTHREAD_ONCE_INIT;
static void ogg_crc_init(void) {
    for (uint32_t i = 0; i < 256; i++) { uint32_t r = i << 24; for (int k = 0; k < 8; k++) r = r & 0x80000000u ? r << 1 ^ 0x04c11db7u : r << 1; g_ogg_crc_tbl[i] = r; }
}
static uint32_t ogg_crc(const uint8_t *p, size_t n) {
    pthread_once(&g_ogg_crc_once, ogg_crc_init);
    uint32_t c = 0; for (size_t i = 0; i < n; i++) c = c << 8 ^ g_ogg_crc_tbl[(c >> 24 ^ p[i]) & 0xff]; return c;
}
static size_t ogg_page(mdec_t *d, uint8_t *out, const uint8_t *pkt, int n, int bos) {   // out needs n + 27 + 255 bytes; n < 65025
    int seg = n / 255 + 1; uint8_t *h = out;
    memcpy(h, "OggS", 4); h[4] = 0; h[5] = bos ? 2 : 0;
    int64_t g = d->ogg_gran; memcpy(h + 6, &g, 8); uint32_t sn = 0x444d5642u; memcpy(h + 14, &sn, 4);   // granule, serial "BVMD"
    uint32_t q = d->ogg_seq++; memcpy(h + 18, &q, 4); memset(h + 22, 0, 4); h[26] = (uint8_t)seg;
    for (int i = 0; i < seg - 1; i++) h[27 + i] = 255;
    h[27 + seg - 1] = (uint8_t)(n % 255);
    memcpy(h + 27 + seg, pkt, (size_t)n);
    size_t len = 27 + (size_t)seg + (size_t)n; uint32_t c = ogg_crc(out, len); memcpy(h + 22, &c, 4);
    return len;
}
static int md_vorbis_open(mdec_t *d) {
    if (!d->vhdr[0] || !d->vhdr[1]) { if (!d->red_vb++) LOG("[RED] movie: the Vorbis decoder got no headers (csd-0 / csd-1), outputting silence"); return 0; }
    if (d->vhdr_n[0] <= 0 || d->vhdr_n[0] >= 65025 || d->vhdr_n[1] <= 0 || d->vhdr_n[1] >= 65025) { if (!d->red_vb++) LOG("[RED] movie: Vorbis headers too large (%d / %d bytes), outputting silence", d->vhdr_n[0], d->vhdr_n[1]); return 0; }
    static const uint8_t comment[] = {3, 'v', 'o', 'r', 'b', 'i', 's', 0, 0, 0, 0, 0, 0, 0, 0, 1};
    size_t cap = (size_t)d->vhdr_n[0] + d->vhdr_n[1] + sizeof comment + 3 * (27 + 255); uint8_t *buf = malloc(cap); if (!buf) return 0;
    d->ogg_seq = 0; d->ogg_gran = 0;
    size_t n = ogg_page(d, buf, d->vhdr[0], d->vhdr_n[0], 1); n += ogg_page(d, buf + n, comment, sizeof comment, 0); n += ogg_page(d, buf + n, d->vhdr[1], d->vhdr_n[1], 0);
    int used = 0, err = 0; d->vb = stb_vorbis_open_pushdata(buf, (int)n, &used, &err, NULL); free(buf);
    if (!d->vb) { if (!d->red_vb++) LOG("[RED] movie: Vorbis headers cannot be decoded (stb_vorbis error %d), outputting silence", err); return 0; }
    stb_vorbis_info in = stb_vorbis_get_info(d->vb); d->ch = in.channels; d->rate = (int)in.sample_rate;
    LOG("[movie] Vorbis: %d channels %d Hz", d->ch, d->rate);
    return 1;
}
// Up to vals kept values go into the output slot; 0 when none are kept
static int md_vorbis_emit(mdec_t *d, int slot, size_t vals) {
    if (vals > d->hold_n) vals = d->hold_n;
    if (!vals) return 0;
    size_t need = vals * sizeof *d->hold;
    if (d->out[slot].cap < need) { uint8_t *nb = malloc(need); if (!nb) return 0; free(d->out[slot].frm); d->out[slot].frm = nb; d->out[slot].cap = need; }
    memcpy(d->out[slot].frm, d->hold, need);
    d->out[slot].bytes = need; d->hold_n -= vals;
    if (d->hold_n) memmove(d->hold, d->hold + vals, d->hold_n * sizeof *d->hold);
    return 1;
}
// A packet's blocksize, from the mode number after its type bit (at most 6 bits, so within the first byte); 0 for a mode the stream does not have
static int md_vorbis_blocksize(const stb_vorbis *f, const uint8_t *p, int n) {
    if (n < 1) return 0;
    int mode = p[0] >> 1 & ((1 << ilog(f->mode_count - 1)) - 1);
    return mode < f->mode_count ? f->blocksize[f->mode_config[mode].blockflag] : 0;
}
// one packet → PCM16 interleaved in the slot; returns 1 when there are samples (the first packet of a stream only primes the overlap and gives none)
// stb_vorbis ends a packet's samples at its window's right_start, which depends on the next window, while the specification ends them at the window's centre. With blocksizes 256 / 2048, a long window
// before a short one gives 1,472 samples, not 1,024, and the short one 128, not 576. The total is the same, but an output no longer matches the time of the next packet, and Smash's movie player played
// whole blocks of silence around each change. So the samples are kept here and each packet leaves with (previous blocksize + its blocksize) / 4 of them, as with Android's MediaCodec.
// Samples still kept after the last packet lie past the centre of its window: the specification has none there, so they are dropped
static void md_vorbis_interleave_f32_to_s16(int16_t *o, float *const *pcm, int ns, int ch) {
    int i = 0;
#if defined(__aarch64__)
    if (ch == 2) {
        const float *l = pcm[0], *r = pcm[1];
        float32x4_t scale = vdupq_n_f32(32767.0f);
        for (; i + 4 <= ns; i += 4) {
            int16x4_t ls = vqmovn_s32(vcvtq_s32_f32(vmulq_f32(vld1q_f32(l + i), scale)));
            int16x4_t rs = vqmovn_s32(vcvtq_s32_f32(vmulq_f32(vld1q_f32(r + i), scale)));
            int16x4x2_t st = { { ls, rs } };
            vst2_s16(o + i * 2, st);
        }
    }
#endif
    for (; i < ns; i++) {
        for (int c = 0; c < ch; c++) {
            float v = pcm[c][i] * 32767.0f;
            if (!(v == v)) v = 0.0f;
            o[i * ch + c] = (int16_t)(v > 32767.0f ? 32767 : v < -32768.0f ? -32768 : v);
        }
    }
}
static int md_vorbis(mdec_t *d, const uint8_t *p, int n, int slot) {
    if (!d->vb && !md_vorbis_open(d)) return 0;
    if (n <= 0 || n >= 65025) { if (!d->red_vb++) LOG("[RED] movie: Vorbis packet of %d bytes, out of page bounds", n); return 0; }
    size_t need = (size_t)n + 27 + 255;
    if (d->ogg_cap < need) {
        uint8_t *nb = realloc(d->ogg_buf, need);
        if (!nb) return 0;
        d->ogg_buf = nb; d->ogg_cap = need;
    }
    uint8_t *page = d->ogg_buf;
    size_t len = ogg_page(d, page, p, n, 0);
    int cur = md_vorbis_blocksize(d->vb, p, n), prev = d->vb_prev;
    if (cur) d->vb_prev = cur;
    int ch = 0, ns = 0; float **pcm = NULL;
    stb_vorbis_decode_frame_pushdata(d->vb, page, (int)len, &ch, &pcm, &ns);
    if (ns <= 0 || ch <= 0 || !pcm) return 0;
    d->ogg_gran += ns;
    size_t vals = (size_t)ns * ch;
    if (d->hold_cap < d->hold_n + vals) { int16_t *h = realloc(d->hold, (d->hold_n + vals) * sizeof *h); if (!h) return 0; d->hold = h; d->hold_cap = d->hold_n + vals; }
    int16_t *o = d->hold + d->hold_n;
    md_vorbis_interleave_f32_to_s16(o, pcm, ns, ch);
    d->hold_n += vals;
    return md_vorbis_emit(d, slot, (size_t)((prev + cur) / 4) * ch);
}
// ---------- AAC ----------
// The demuxer hands over raw AAC frames (1024 samples each) and the AudioSpecificConfig in csd-0. AudioToolbox takes the configuration as an MPEG-4 ES descriptor (the magic cookie built
// here as FFmpeg's AudioToolbox decoder builds it); without csd-0 an AAC-LC configuration is made from the sample rate and channel count
static uint8_t *esds_descr(uint8_t *p, int tag, unsigned n) { *p++ = (uint8_t)tag; for (int i = 3; i > 0; i--) *p++ = (uint8_t)(n >> (7 * i) | 0x80); *p++ = (uint8_t)(n & 0x7f); return p; }
static OSStatus aac_feed(AudioConverterRef c, UInt32 *np, AudioBufferList *bl, AudioStreamPacketDescription **pd, void *ud) {
    (void)c; mdec_t *d = ud;
    if (!d->aac_pkt) { *np = 0; return 1; }   // this packet is used up: a non-zero status ends the fill with what was decoded
    bl->mNumberBuffers = 1; bl->mBuffers[0].mData = (void *)d->aac_pkt; bl->mBuffers[0].mDataByteSize = d->aac_pkt_n; bl->mBuffers[0].mNumberChannels = (UInt32)d->ch;
    d->aac_desc = (AudioStreamPacketDescription){0, 0, d->aac_pkt_n}; if (pd) *pd = &d->aac_desc;
    *np = 1; d->aac_pkt = NULL; return 0;
}
// ---------- AAC channel order ----------
// The console hands a game MediaCodec's channel order (hle_movie_aac_order.h: 5.1 is L R C LFE Ls Rs); AudioToolbox's converter hands out the order its output channel layout names.
// md_aac_layout reads that layout once per stream, before the first packet, and for 3 channels or more logs it and sets the same labels in the console's order
// (kAudioConverterOutputChannelLayout, as Chromium's AudioToolbox decoder sets it): the converter then moves whole channels between slots, the samples stay what it decodes.
// Off by default in release 1 until a device A/B with a 5.1 AAC movie confirms that the layout AudioToolbox reports is the order its samples come out in (t_movie_vpx checks
// it on the Mac): DM_AAC_LAYOUT=1 sets the console's order, unset or 0 keeps AudioToolbox's order, as before (the order is still read and logged either way).
// g_aac_layout: -1 until read (t_movie_vpx sets it). Atomic: each movie decoder's own thread reads it, and two may read it first at once (the value is the same either way)
static _Atomic int g_aac_layout = -1;
static int md_aac_layout_on(void) { if (g_aac_layout < 0) { const char *e = getenv("DM_AAC_LAYOUT"); g_aac_layout = e && !strcmp(e, "1"); } return g_aac_layout; }
_Static_assert(AACL_LEFT == kAudioChannelLabel_Left && AACL_RIGHT == kAudioChannelLabel_Right && AACL_CENTER == kAudioChannelLabel_Center && AACL_LFE == kAudioChannelLabel_LFEScreen &&
               AACL_LS == kAudioChannelLabel_LeftSurround && AACL_RS == kAudioChannelLabel_RightSurround && AACL_LC == kAudioChannelLabel_LeftCenter &&
               AACL_RC == kAudioChannelLabel_RightCenter && AACL_CS == kAudioChannelLabel_CenterSurround && AACL_LSD == kAudioChannelLabel_LeftSurroundDirect &&
               AACL_RSD == kAudioChannelLabel_RightSurroundDirect && AACL_TS == kAudioChannelLabel_TopCenterSurround && AACL_VHL == kAudioChannelLabel_VerticalHeightLeft &&
               AACL_VHC == kAudioChannelLabel_VerticalHeightCenter && AACL_VHR == kAudioChannelLabel_VerticalHeightRight && AACL_TBL == kAudioChannelLabel_TopBackLeft &&
               AACL_TBC == kAudioChannelLabel_TopBackCenter && AACL_TBR == kAudioChannelLabel_TopBackRight && AACL_RLS == kAudioChannelLabel_RearSurroundLeft &&
               AACL_RRS == kAudioChannelLabel_RearSurroundRight && AACL_MONO == kAudioChannelLabel_Mono && kAudioChannelLabel_LeftWide == 35 &&
               kAudioChannelLabel_RightWide == 36 && kAudioChannelLabel_LFE2 == 37, "hle_movie_aac_order.h's labels are CoreAudioTypes' (CoreAudioBaseTypes.h)");
// The labels of an AudioChannelLayout of size bytes, a tag or a bitmap expanded by AudioToolbox (kAudioFormatProperty_ChannelLayoutForTag / ForBitmap); → how many, 0 when
// it names none or more than cap. A layout is as long as its descriptions: one with a tag or a bitmap and none is MD_LAYOUT_HEAD (12) bytes, less than sizeof(AudioChannelLayout)
#define MD_LAYOUT_HEAD offsetof(AudioChannelLayout, mChannelDescriptions)
static int md_layout_labels(const AudioChannelLayout *l, UInt32 size, uint32_t *lab, int cap) {
    AudioChannelLayout *x = NULL;
    if (l->mChannelLayoutTag != kAudioChannelLayoutTag_UseChannelDescriptions) {
        int bm = l->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap;
        AudioFormatPropertyID id = bm ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag;
        const void *spec = bm ? (const void *)&l->mChannelBitmap : (const void *)&l->mChannelLayoutTag;
        UInt32 n = 0, ss = bm ? (UInt32)sizeof l->mChannelBitmap : (UInt32)sizeof l->mChannelLayoutTag;
        if (AudioFormatGetPropertyInfo(id, ss, spec, &n) || n < MD_LAYOUT_HEAD || !(x = malloc(n))) return 0;
        if (AudioFormatGetProperty(id, ss, spec, &n, x) || n < MD_LAYOUT_HEAD) { free(x); return 0; }
        l = x; size = n;
    }
    int k = 0; UInt32 nd = l->mNumberChannelDescriptions;
    if (nd <= (UInt32)cap && size >= MD_LAYOUT_HEAD + (size_t)nd * sizeof(AudioChannelDescription))
        for (; k < (int)nd; k++) lab[k] = l->mChannelDescriptions[k].mChannelLabel;
    free(x);
    return k;
}
// The converter's output channel layout as labels (n of them, 0 when it gives none), and its tag
static int md_aac_labels(mdec_t *d, uint32_t *lab, AudioChannelLayoutTag *tag, OSStatus *st) {
    UInt32 size = 0; int n = 0; AudioChannelLayout *l = NULL; *tag = 0;
    *st = AudioConverterGetPropertyInfo(d->aac, kAudioConverterOutputChannelLayout, &size, NULL);
    if (!*st && size >= MD_LAYOUT_HEAD && (l = malloc(size)) && !(*st = AudioConverterGetProperty(d->aac, kAudioConverterOutputChannelLayout, &size, l)) && size >= MD_LAYOUT_HEAD) {
        *tag = l->mChannelLayoutTag; n = md_layout_labels(l, size, lab, AAC_LAYOUT_MAX);
    }
    free(l);
    return n;
}
static _Atomic unsigned g_aac_lay_lines;
static void md_aac_layout(mdec_t *d) {
    if (d->ch < 3) return;   // mono and stereo have one order
    uint32_t from[AAC_LAYOUT_MAX], to[AAC_LAYOUT_MAX], now[AAC_LAYOUT_MAX]; AudioChannelLayoutTag tag, tag2; OSStatus st, st2 = 0, st3;
    int n = md_aac_labels(d, from, &tag, &st), r = n == d->ch ? aac_wave_order(from, n, to) : -1, on = md_aac_layout_on(), took = 0, n2 = 0;
    if (r == 1 && on) {
        UInt32 ls = (UInt32)(MD_LAYOUT_HEAD + (size_t)n * sizeof(AudioChannelDescription));
        AudioChannelLayout *w = calloc(1, ls);
        if (w) {
            w->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions; w->mNumberChannelDescriptions = (UInt32)n;
            for (int i = 0; i < n; i++) w->mChannelDescriptions[i].mChannelLabel = to[i];   // flags all off, no coordinates
            st2 = AudioConverterSetProperty(d->aac, kAudioConverterOutputChannelLayout, ls, w); free(w);
        } else st2 = -108;   // memFullErr
        n2 = st2 ? 0 : md_aac_labels(d, now, &tag2, &st3);   // what it reports now
        took = n2 == n && !memcmp(now, to, (size_t)n * sizeof *now);
    }
    // One line per stream, when it says something new for this decoder (a Stop and Start opens the converter again), and at most 16 a run, then every 2^k-th
    uint64_t said = (uint64_t)(r + 2) << 60 | (uint64_t)on << 59 | (uint64_t)took << 58 | (uint64_t)(tag & 0xffffff) << 24 | (uint64_t)(n & 15) << 20 | (uint64_t)(st2 & 0xfffff);
    if (said == d->aac_lay_said) return;
    d->aac_lay_said = said;
    unsigned k = ++g_aac_lay_lines; if (k > 16 && (k & (k - 1))) return;
    char a[64], b[64], c[64]; aac_labels_text(from, n, a, sizeof a);
    if (!n) LOG("[RED] movie: AAC: AudioToolbox gives no output channel layout for %d channels (%d): its own channel order is kept", d->ch, (int)st);
    else if (n != d->ch) LOG("[RED] movie: AAC: AudioToolbox's output channel layout has %d channels (%s, layout tag %#x) for a %d-channel stream: its order is kept", n, a, (unsigned)tag, d->ch);
    else if (r < 0) LOG("[RED] movie: AAC: %d channels in AudioToolbox's order %s (layout tag %#x): a channel has no place in MediaCodec's order, AudioToolbox's is kept", n, a, (unsigned)tag);
    else if (!r) LOG("[movie] AAC: %d channels in AudioToolbox's order %s (layout tag %#x), already the console's (MediaCodec's)", n, a, (unsigned)tag);
    else {
        aac_labels_text(to, n, b, sizeof b);
        if (!on) LOG("[movie] AAC: %d channels in AudioToolbox's order %s (layout tag %#x), kept (DM_AAC_LAYOUT=0); the console's (MediaCodec's) is %s", n, a, (unsigned)tag, b);
        else if (took) LOG("[movie] AAC: %d channels in AudioToolbox's order %s (layout tag %#x), handed out in the console's (MediaCodec's) order %s (DM_AAC_LAYOUT)", n, a, (unsigned)tag, b);
        else { aac_labels_text(now, n2, c, sizeof c);
               LOG("[RED] movie: AAC: AudioToolbox did not take the console's channel order %s (%d; it reports %s): %d channels in its order %s (layout tag %#x)", b, (int)st2, n2 ? c : "no layout", n, a, (unsigned)tag); }
    }
}
static const int aac_rates[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350};
// What an AudioSpecificConfig says about SBR, as FDK-AAC (the SDK's decoder) reads it: HE-AAC stated as object type 5 or 29 (explicit, hierarchical), or as AAC-LC with the
// backward-compatible extension after its GASpecificConfig (sync 0x2b7, extension object type 5, sbrPresentFlag; Pikmin 3 Deluxe's openingMovie.mp4: 13 10 56 e5 98 =
// LC 24 kHz stereo + SBR to 48 kHz). Returns 1 with SBR, its output rate in *out_rate; 0 without (core rate in *out_rate when the config names one, else 0)
static int aac_asc_sbr(const uint8_t *a, int n, int *out_rate) {
    uint64_t v = 0; for (int i = 0; i < 8; i++) v = v << 8 | (i < n ? a[i] : 0);
#define ASC_BITS(at, w) ((int)(v >> (64 - (at) - (w)) & ((1u << (w)) - 1)))
    *out_rate = 0;
    if (n < 1) return 0;
    int aot = ASC_BITS(0, 5), fi = ASC_BITS(5, 4);
    if ((aot == 5 || aot == 29) && n < 3) return 1;   // SBR, its rate not given (the extension index ends in the third byte)
    if (n < 2 || aot == 31 || fi == 15) return 0;   // escaped object types and explicit frequencies: not in a movie so far
    if (fi < 13) *out_rate = aac_rates[fi];
    if (aot == 5 || aot == 29) { int xi = ASC_BITS(13, 4); if (xi < 13) *out_rate = aac_rates[xi]; return 1; }
    if (aot == 2 && n >= 5 && ASC_BITS(9, 4) != 0 && !ASC_BITS(14, 1) && ASC_BITS(16, 11) == 0x2b7 && ASC_BITS(27, 5) == 5 && ASC_BITS(32, 1)) { int xi = ASC_BITS(33, 4); if (xi < 13) *out_rate = aac_rates[xi]; return 1; }
#undef ASC_BITS
    return 0;
}
// The AudioSpecificConfig inside an MPEG-4 ES descriptor (an MP4's esds box: optional version and flags, ES_Descriptor 0x03 › DecoderConfigDescriptor 0x04 ›
// DecoderSpecificInfo 0x05). This SDK's demuxer hands AAC's configuration to the decoder as "esds" (as it hands H.264's as "avcc"), not as csd-0
static int esds_asc(const uint8_t *e, size_t n, const uint8_t **asc) {
    for (size_t start = 0; start <= 4 && start < n; start += 4) {
        size_t i = start, end = n; int want = 3;
        while (i < end) {
            int tag = e[i++]; size_t len = 0; int got = 0;
            for (int k = 0; k < 4 && i < end; k++) { uint8_t b = e[i++]; len = len << 7 | (b & 0x7f); got = 1; if (!(b & 0x80)) break; }
            if (!got || tag != want || len > end - i) break;
            end = i + len;
            if (tag == 5) { *asc = e + i; return (int)len; }
            if (tag == 3) { if (end - i < 3) break; int fl = e[i + 2]; i += 3; if (fl & 0x80) i += 2; if (fl & 0x40) { if (i >= end) break; i += 1 + e[i]; } if (fl & 0x20) i += 2; want = 4; }
            else { if (end - i < 13) break; i += 13; want = 5; }   // DecoderConfigDescriptor: object type, stream type, buffer size, bit rates
        }
    }
    return 0;
}
static int md_aac_open(mdec_t *d) {
    const int *rates = aac_rates;
    uint8_t asc[64]; int an = d->vhdr_n[0] > 0 && d->vhdr_n[0] <= (int)sizeof asc ? d->vhdr_n[0] : 0;
    if (an) memcpy(asc, d->vhdr[0], (size_t)an);
    if (an >= 2) {   // sampling frequency index and channel configuration from the configuration itself
        int fi = (asc[0] & 7) << 1 | asc[1] >> 7, cc = asc[1] >> 3 & 15;
        if (fi < 13 && d->rate <= 0) d->rate = rates[fi]; if (cc && cc < 8 && d->ch <= 0) d->ch = cc == 7 ? 8 : cc;
    }
    if (d->rate <= 0) d->rate = 48000; if (d->ch <= 0) d->ch = 2;
    if (!an) { int fi = 3; for (int i = 0; i < 13; i++) if (rates[i] == d->rate) fi = i; asc[0] = (uint8_t)(2 << 3 | fi >> 1); asc[1] = (uint8_t)((fi & 1) << 7 | (d->ch & 15) << 3); an = 2; }
    // HE-AAC goes through AudioToolbox's HE decoder, which applies SBR: 2048 samples per packet at the SBR rate, as FDK-AAC gives them; its plain AAC decoder ignores SBR
    // (1024 samples at the core rate, the top octave missing). No resampling: the output is the decoded native rate, as the SDK's movie::Decoder gives it
    int xr = 0, sbr = aac_asc_sbr(asc, an, &xr);
    d->aac_out_rate = sbr && xr > 0 ? xr : d->rate;
    AudioStreamBasicDescription in = {.mSampleRate = d->aac_out_rate, .mFormatID = sbr ? kAudioFormatMPEG4AAC_HE : kAudioFormatMPEG4AAC, .mFramesPerPacket = sbr ? 2048 : 1024, .mChannelsPerFrame = (UInt32)d->ch};
    AudioStreamBasicDescription out = {.mSampleRate = d->aac_out_rate, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                       .mBytesPerPacket = 2u * d->ch, .mFramesPerPacket = 1, .mBytesPerFrame = 2u * d->ch, .mChannelsPerFrame = (UInt32)d->ch, .mBitsPerChannel = 16};
    OSStatus st = AudioConverterNew(&in, &out, &d->aac);
    if (st) { if (!d->red_vb++) LOG("[RED] movie: AudioToolbox cannot create an AAC decoder (%d; %d channels %d Hz), outputting silence", (int)st, d->ch, d->rate); d->aac = NULL; return 0; }
    uint8_t ck[128], *p = ck;
    p = esds_descr(p, 3, 3 + 5 + 13 + 5 + (unsigned)an); *p++ = 0; *p++ = 0; *p++ = 0;   // ES descriptor: ES ID 0, no flags
    p = esds_descr(p, 4, 13 + 5 + (unsigned)an); *p++ = 0x40; *p++ = 0x15; memset(p, 0, 11); p += 11;   // decoder configuration: MPEG-4 audio, audio stream; buffer size and bit rates 0
    p = esds_descr(p, 5, (unsigned)an); memcpy(p, asc, (size_t)an); p += an;
    st = AudioConverterSetProperty(d->aac, kAudioConverterDecompressionMagicCookie, (UInt32)(p - ck), ck);
    if (st && !d->red_vb++) LOG("[RED] movie: AAC configuration not accepted by AudioToolbox (%d)", (int)st);
    if (!d->aac_reopen) {
        char sbr_log[32] = "";
        if (sbr) snprintf(sbr_log, sizeof sbr_log, d->aac_out_rate > 0 && d->aac_out_rate != d->rate ? ", SBR to %d Hz" : ", SBR", d->aac_out_rate);
        LOG("[movie] AAC: %d channels %d Hz%s, AudioSpecificConfig %d bytes (object type %d)", d->ch, d->rate, sbr_log, an, asc[0] >> 3);
    }
    d->aac_reopen = 0;
    md_aac_layout(d);
    return 1;
}
// one packet → PCM16 interleaved in the slot; 1 when there are samples (the decoder's start-up delay may give none for the first packet)
static int md_aac(mdec_t *d, const uint8_t *p, int n, int slot) {
    if (!d->aac && !md_aac_open(d)) return 0;
    if (n <= 0 || d->ch <= 0 || d->ch > 16) return 0;
    if (d->out[slot].cap < MD_PCM_CAP) { uint8_t *nb = malloc(MD_PCM_CAP); if (!nb) return 0; free(d->out[slot].frm); d->out[slot].frm = nb; d->out[slot].cap = MD_PCM_CAP; }
    d->aac_pkt = p; d->aac_pkt_n = (UInt32)n;
    UInt32 frames = (UInt32)(MD_PCM_CAP / (2 * d->ch));
    AudioBufferList ob = {1, {{(UInt32)d->ch, frames * 2u * d->ch, d->out[slot].frm}}};
    OSStatus st = AudioConverterFillComplexBuffer(d->aac, aac_feed, d, &frames, &ob, NULL);
    d->aac_pkt = NULL;
    if (st && st != 1 && !d->red_dec++) LOG("[RED] movie: AAC decode error (AudioToolbox %d, first case)", (int)st);
    d->out[slot].bytes = (size_t)frames * 2 * d->ch;
    return frames > 0;
}
// The H.264 decoder, made by Configure (when the stream's parameter sets come with it) or by the first packet; RGBA pictures in the native texture mode either way.
// Absolum's movies bring csd-0 / csd-1 to Configure, and a decoder made there used to stay NV12: the frames' bytes went into the RGBA texture as they were
static void md_avc_open(mdec_t *d) { if (!d->avc) { d->avc = mavc_new(&d->vt); if (d->fmt == MD_FMT_ABGR) mavc_set_rgba(d->avc); } }
// H.264: decode the packet (if any) and hand out the next picture in presentation order (with jflush every queued one in turn); 1 = a picture is in the slot, its time in jpts_out
static int md_avc(mdec_t *d, const uint8_t *p, int n, int slot, int take_only) {
    md_avc_open(d);
    if (!take_only && n > 0) { uint64_t dec_t0 = now_ns(); mavc_decode(d->avc, p, n, d->jpts); dm_movie_decode_wait(now_ns() - dec_t0); }
    if (d->w <= 0 || d->h <= 0 || d->w > 8192 || d->h > 8192) return 0;
    size_t need = (size_t)d->w * d->h * (d->fmt == MD_FMT_ABGR ? 4 : 3) / (d->fmt == MD_FMT_ABGR ? 1 : 2);
    if (d->out[slot].cap < need) { uint8_t *nb = malloc(need); if (!nb) return 0; free(d->out[slot].frm); d->out[slot].frm = nb; d->out[slot].cap = need; }
    return mavc_take(d->avc, d->jflush, d->out[slot].frm, d->w, d->h, &d->jpts_out);
}
static void md_close(mdec_t *d) { if (d->vpx) { d->vp9_vt += mvpx_vt_streams(d->vpx); d->vp9_falls += mvpx_fallbacks(d->vpx); mvpx_free(d->vpx); d->vpx = NULL; } if (d->vb) { stb_vorbis_close(d->vb); d->vb = NULL; } if (d->aac) { AudioConverterDispose(d->aac); d->aac = NULL; } d->aac_out_rate = 0; if (d->avc) { mavc_free(d->avc); d->avc = NULL; } }
void dm_host_helper_qos(qos_class_t q);   // hle_thread.c
#ifdef __APPLE__
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);
#endif
static void *md_worker(void *arg) {
    mdec_t *d = arg;
    pthread_setname_np("dm movie decoder");
    dm_host_helper_qos(QOS_CLASS_UTILITY);   // E-core utility class by default; temporarily boosts to USER_INITIATED only when output queue <= 2
    dm_host_mutex_lock(&d->wmu);
    for (;;) {
        while (d->job == MDJ_NONE) pthread_cond_wait(&d->wcv, &d->wmu);
        int job = d->job;
        int boost = d->jboost;
        pthread_mutex_unlock(&d->wmu);
#ifdef __APPLE__
        void *arp = objc_autoreleasePoolPush();
#endif
        if (job == MDJ_DECODE || job == MDJ_TAKE) {
            if (boost) dm_host_helper_qos(QOS_CLASS_USER_INITIATED);
            uint64_t t0 = now_ns();
            d->jgot = d->type == MD_TYPE_AVC ? md_avc(d, d->jp, d->jn, d->jslot, job == MDJ_TAKE) : d->type == MD_TYPE_VORBIS ? md_vorbis(d, d->jp, d->jn, d->jslot) :
                      d->type == MD_TYPE_AAC ? md_aac(d, d->jp, d->jn, d->jslot) : md_vpx(d, d->jp, d->jn, d->jslot);
            uint64_t dt = now_ns() - t0; d->dec_n++; d->dec_ns += dt; if (dt > d->dec_max) d->dec_max = dt;
            if (boost) dm_host_helper_qos(QOS_CLASS_UTILITY);
        }
        else md_close(d);
#ifdef __APPLE__
        objc_autoreleasePoolPop(arp);
#endif
        dm_host_mutex_lock(&d->wmu);
        d->job = MDJ_NONE; pthread_cond_broadcast(&d->wcv);
        if (job == MDJ_QUIT) break;
    }
    pthread_mutex_unlock(&d->wmu);
    return NULL;
}
// hand one job to the host thread and wait for it (the caller holds dmu)
static void md_job(mdec_t *d, int job) {
    dm_host_mutex_lock(&d->wmu);
    d->job = job; pthread_cond_broadcast(&d->wcv);
    while (d->job != MDJ_NONE) pthread_cond_wait(&d->wcv, &d->wmu);
    pthread_mutex_unlock(&d->wmu);
}
// The SDK queues a video packet and returns: its codec thread decodes it and signals each result once the hardware has finished it. The host decoded inside the call that
// started the decode, and Mario Strikers: Battle League's movie player crashed on it. Its worker (MoviePlayerWorker) feeds its decoder while the owner thread stops the movie,
// destroys the player and clears its pointer (main+0xab55a4); the worker, still in SendInputBufferForDecode / ReleaseOutputBufferIndex for the whole decode (3-8 ms a packet),
// then read the cleared player (main+0xab4e18, address 0) at the opening movie's first skip or a menu change. A video decoder now decodes on its own thread (md_pump_thread):
// the send and release calls queue the work and return, and the teardown lands between the worker's iterations. Its results are signalled from the deferred thread, due at
// once (the pump thread is not a guest thread, and SignalEvent is guest code); Stop, Flush and the destructor drop one still pending there, and Stop takes the deferred queue's
// lock, so none is delivered after Stop. Open: 2 runs in 12 still crashed on one Mac (none in 30 on another), both after GetOutputBuffer, which in texture mode still writes
// the whole frame on the caller (md_out_tex) where the SDK starts a GPU copy and returns (docs/reference/movies.md). Audio decoders decode on the caller and signal at once:
// their players feed one packet per signal and a packet decodes quickly
static void md_pump_ev(mdec_t *d, int ev) { if (MD_AUDIO(d)) md_event(d, ev); else md_defer_at(d, ev, now_ns()); }
static void md_pump(mdec_t *d);
static void *md_pump_thread(void *arg) {
    mdec_t *d = arg;
    pthread_setname_np("dm movie pump");
    dm_host_helper_qos(QOS_CLASS_UTILITY);
    pthread_mutex_lock(&d->pkm);
    for (;;) {
        while (!d->pk_go && !d->pk_quit) pthread_cond_wait(&d->pkc, &d->pkm);
        if (d->pk_quit) break;
        d->pk_go = 0; pthread_mutex_unlock(&d->pkm);
#ifdef __APPLE__
        void *arp = objc_autoreleasePoolPush();
#endif
        md_pump(d);
#ifdef __APPLE__
        objc_autoreleasePoolPop(arp);
#endif
        pthread_mutex_lock(&d->pkm);
    }
    pthread_mutex_unlock(&d->pkm);
    return NULL;
}
static void md_pump_async(mdec_t *d) {   // decode what is queued on the decoder's thread
    if (!d->pk_on) { md_pump(d); return; }
    pthread_mutex_lock(&d->pkm); d->pk_go = 1; pthread_cond_signal(&d->pkc); pthread_mutex_unlock(&d->pkm);
}
// while packets are queued and an output slot is free, decode the head packet, until the queue is empty or every slot is taken; signal the input / output events by the result
static void md_pump(mdec_t *d) {
    dm_host_lock(&d->dmu);
    for (;;) {
        dm_host_mutex_lock(&d->mu);
        if (d->avc_drain) {   // H.264 end of stream: the pictures still queued leave one per free slot, then an output without a picture carries the end-of-stream flag
            int s = -1; for (int k = 0; k < d->nout; k++) if (!d->out[k].used) { s = k; break; }
            if (s < 0) { pthread_mutex_unlock(&d->mu); break; }
            d->out[s].used = 1; int boost = d->noutq <= 2; pthread_mutex_unlock(&d->mu);
            d->jslot = s; d->jflush = 1; d->jboost = boost; md_job(d, MDJ_TAKE); int got = d->jgot;
            dm_host_mutex_lock(&d->mu);
            d->out[s].pic = got; d->out[s].pts = got ? d->jpts_out : md_eos_pts(d, d->drain_pts); d->out[s].flags = got ? 0 : 4; d->outq[d->noutq++] = s;
            if (got) { d->last_out_pts = d->jpts_out; d->has_out_pts = 1; }
            if (!got) d->avc_drain = 0;
            int sig_out = md_out_can_signal(d);
            pthread_mutex_unlock(&d->mu);
            if (sig_out) md_pump_ev(d, 1);
            continue;
        }
        // H.264: a picture that became due without a packet (the next one in presentation order, mavc_ready) leaves in a free slot of its own: a player that never sends
        // end of stream otherwise waits for a stream's last pictures for good (Cozy Land, docs/reference/movies.md)
        d->avc_due = 0;
        if (d->avc && !d->in_eos && mavc_ready(d->avc)) {
            int s = -1; for (int k = 0; k < d->nout; k++) if (!d->out[k].used) { s = k; break; }
            if (s < 0) { d->avc_due = 1; pthread_mutex_unlock(&d->mu); break; }
            d->out[s].used = 1; int boost = d->noutq <= 2; pthread_mutex_unlock(&d->mu);
            d->jslot = s; d->jflush = 0; d->jboost = boost; md_job(d, MDJ_TAKE); int got = d->jgot;
            dm_host_mutex_lock(&d->mu);
            int sig_out = 0;
            if (got) { d->last_out_pts = d->jpts_out; d->has_out_pts = 1; d->out[s].pic = 1; d->out[s].pts = d->jpts_out; d->out[s].flags = 0; d->outq[d->noutq++] = s; sig_out = md_out_can_signal(d); } else d->out[s].used = 0;
            pthread_mutex_unlock(&d->mu);
            if (got) { if (sig_out) md_pump_ev(d, 1); continue; }
            dm_host_mutex_lock(&d->mu);
        }
        int slot = -1;
        if (d->npend) for (int k = 0; k < d->nout; k++) if (!d->out[k].used) { slot = k; break; }
        if (slot < 0) { pthread_mutex_unlock(&d->mu); break; }
        __typeof__(d->pend[0]) pk = d->pend[0];
        memmove(d->pend, d->pend + 1, --d->npend * sizeof *d->pend);
        d->out[slot].used = 1;
        int boost = d->noutq <= 2;
        size_t incap = md_in_cap(d, pk.in);
        pthread_mutex_unlock(&d->mu);
        int got = 0, avc = d->type == MD_TYPE_AVC;
        int eos = (pk.flags & 4) != 0;   // MediaCodec BUFFER_FLAG_END_OF_STREAM
        if (eos && (pk.pts < 0 || (incap && (uint32_t)pk.size >= incap))) pk.size = 0;   // Monster Hunter Rise ends a stream with time -1 and the whole input buffer as its length: no data (decoding it gave VideoToolbox -12909 and AudioToolbox -50); an end-of-stream packet as long as the whole buffer is the same, with a real time (from PR #36)
        // H.264 end of stream: this packet's output takes the first queued picture (jflush). Taking none put a black picture without the flag ahead of the last
        // `depth` pictures, a black flash before the movie's last frames. No picture carries the flag: CRI Sofdec2 (Catherine: Full Body) drops a picture flagged end-of-stream and then
        // waits for it for good, so every picture leaves as a frame of the movie and an output without one ends it, as for VP9 and Baseline streams whose end-of-stream packet has no data
        if ((pk.size > 0 && d->in[pk.in] && (MD_VPX(d) || MD_AUDIO(d) || avc)) || (avc && eos)) {
            d->jp = d->in[pk.in] ? d->in[pk.in] + pk.off : NULL; d->jn = pk.size; d->jslot = slot; d->jpts = pk.pts; d->jflush = avc && eos; d->jboost = boost; md_job(d, MDJ_DECODE); got = d->jgot; }
        int more = avc && eos && got;   // a picture in this output: the queued ones follow it, then the end-of-stream output (the drain)
        dm_host_mutex_lock(&d->mu);
        d->infree[d->ninfree++] = pk.in;
        int ready = got || eos;   // an end-of-stream packet without a picture still yields an output to carry the flag back
        if (ready) {
            int64_t pts = got ? (avc ? d->jpts_out : pk.pts) : md_eos_pts(d, pk.pts);
            if (got && !MD_AUDIO(d)) { d->last_out_pts = pts; d->has_out_pts = 1; }
            d->out[slot].pic = got; d->out[slot].pts = pts; d->out[slot].flags = more ? pk.flags & ~4u : pk.flags; d->outq[d->noutq++] = slot;
        }
        else d->out[slot].used = 0;
        if (more) { d->avc_drain = 1; d->drain_pts = pk.pts; }
        int ineos = d->in_eos, sig_out = ready && md_out_can_signal(d);
        pthread_mutex_unlock(&d->mu);
        if (!ineos) md_pump_ev(d, 0);   // no input is announced after an end-of-stream packet (h_movie_AcqIn)
        if (sig_out) md_pump_ev(d, 1);
    }
    pthread_mutex_unlock(&d->dmu);
}

HLE_FORCE("_ZN5movie7DecoderC1ENS_11DecoderTypeENS_19DecoderOutputFormatENS_11DecoderModeEi", "movie decoder: host implementation (no NVIDIA hardware decoder; VP8 / VP9 with libvpx, AVC with VideoToolbox)",
          void, h_movie_Decoder, void **self, int type, int fmt, int mode, int prio) {
    static void *vt; if (!vt) { uint8_t *t = guest_sym("_ZTVN5movie7DecoderE"); if (!t) die("movie: missing the vtable of movie::Decoder"); vt = t + 0x10; }
    md_syms();
    self[0] = vt; self[1] = NULL;
    // Only video (AVC / VP8 / VP9 = 1..3): NV12 output (Engage's Unity, CPU buffers), or RGBA output into the client's NVN texture (mode 2: Metroid Dread's VP9, Monster Hunter Rise's AVC);
    // anything else (audio) keeps a null impl and every method returns the SDK's failure code. VP8 / VP9 use libvpx, AVC uses VideoToolbox (hle_movie_avc.c)
    // Audio: Vorbis to PCM16 (Link's Awakening's movies carry a Vorbis track; without a decoder the SDK's player plays them silent), AAC to PCM16 with AudioToolbox (Monster Hunter Rise)
    int audio = (type == MD_TYPE_VORBIS || type == MD_TYPE_AAC) && fmt == MD_FMT_PCM16;
    if (!audio && (type < 1 || type > 3 || (fmt != MD_FMT_NV12 && !(fmt == MD_FMT_ABGR && mode == MD_MODE_TEX)))) { LOG("[RED] movie: decoder type %d output %d mode %d not supported by the host, every method returns failure", type, fmt, mode); return; }
    mdec_t *d = calloc(1, sizeof *d);
    pthread_mutex_init(&d->mu, NULL); pthread_mutex_init(&d->dmu, NULL); pthread_mutex_init(&d->wmu, NULL); pthread_cond_init(&d->wcv, NULL);
    d->type = type; d->fmt = fmt; d->mode = mode;
    if (type == MD_TYPE_AAC) {
        pthread_once(&md_aac_capacity_once, md_detect_aac_capacity);
        d->aac_sdk_capacity = md_aac_sdk_capacity;
    }
    // A Vorbis decoder keeps 64 outputs, an AAC decoder 32 (about 0.7 s), a video decoder 16. The host decodes far faster than the Switch, and a player that feeds its decoders in file order
    // stops at the first track with no free input. DRAGON QUEST XI S's player fills every track before it plays (IsPreDecodingCompleted: one output queued on each, polled once a frame),
    // while its render thread's first fetch takes every decoded picture and shows the newest. With 8 audio outputs, both audio tracks were full before 240 ms of video was decoded: the
    // extractor waited for an audio input, no picture followed the ones that fetch took, and the opening movie never started (in about half the boots on the Mac: whichever of the poll and the fetch came first).
    // Unity 2022.3's movie player (Monster Train 2's intro, an MP4 of H.264 and AAC interleaved packet by packet) takes every output it is offered and starts playing once it holds about
    // half a second of audio: measured with 64 audio and 8 video slots, it starts holding 27 audio and 8 video outputs and peaks at 30 audio, close to 32 (8 audio slots hang it on a black
    // screen whatever the video count: 32 video slots did not help). An audio slot is a PCM buffer allocated when first used (MD_PCM_CAP, 128 KB), so 64 cost at most 8 MB.
    // AAC no more than 32: Mario vs. Donkey Kong's movie player (1.0.1) keeps the outputs it holds in a ring of 32 entries per track (main+0xe93d4c: 0x200 bytes) and pushes with no
    // bounds check (main+0xe94140), so with 64 the 33rd AAC output it took wrote its index and time over the next heap block, and the opening movie crashed in the heap's free a second in.
    // The console's AAC decoder cannot offer more than 32, or the game would overflow there too
    // Video got 16 slots for Animal Crossing: New Horizons' in-flight movie (Movie/OpeningMovie.webm, VP9 1080p and Vorbis through movie::Extractor): its player also holds every output it is
    // offered (16 of 16 video, 59 of 64 audio), so how far its extractor gets ahead of the picture on screen is the video slots plus the 4 queued packets. With 8 that was 0.4 s, and the
    // audio behind the next video packet, whose clock the player follows, ran dry: 86 pictures in 25 s, a black screen with a loading icon. With 16 (or 32) all 1,960 play at 30 fps.
    // A video slot is allocated when first used, so the 8 more cost a greedy player 24 MB of NV12 at 1080p (64 MB as RGBA)
    // NvxVideoDecoder::Init initializes port 1 with 2 placeholder buffers before sequence headers arrive, then NVMMLITE_TVMRDEC::cbBeginSequence + NvxLiteHandleStreamFormatChange
    // (NintendoSDK_movie 13.3.2 subsdk0+0x6a2f4, 0x2af4c, 0x2b46c, 0x2b7e8) resize port 1 to nDecodeSurfaces + 3 in ACodec's default low-buffer CPU mode (at least 4 buffers) and
    // fire OMX_EventPortSettingsChanged before delivering frames. Exposing all 16 internal slots directly deadlocks Hatsune Miku: Project DIVA Mega Mix, whose MovieVideoPolling
    // only wakes MovieVideoOutput when its combined list drops to <= 7 (stuck at 17 with 16 held); exposing only 2 deadlocks Unity 2019.4's Switch VideoPlayer (Unpacking
    // main+0x8a7808), which holds 2 displayed output indices in a pending-release deque and only calls ReleaseOutputBufferIndex once deque.size() >= 3. Keeping 16 internal slots
    // with 4 client-visible CPU output indices matches the SDK's low-buffer floor while satisfying both players without starving interleaved extractors (Shantae, Animal Crossing).
    d->nout = !audio ? MD_NOUT_VIDEO : type == MD_TYPE_AAC ? MD_NOUT_AAC : MD_NOUT;
    if (!audio && mode == MD_MODE_CPU) d->nout_cli = MD_NOUT_VIDEO_CPU;
    d->ninfree = md_input_count(d);
    for (int i = 0; i < d->ninfree; i++) {
        if (audio) { d->in[i] = malloc(MD_INCAP_AUDIO); d->incap[i] = d->in[i] ? (size_t)MD_INCAP_AUDIO : 0; }
        else { d->in[i] = NULL; d->incap[i] = 0; }
        d->infree[i] = i;
    }
    pthread_mutex_init(&d->pkm, NULL); pthread_cond_init(&d->pkc, NULL);
    if (!audio) { if (pthread_create(&d->pk, NULL, md_pump_thread, d)) die("movie: failed to create the decoder's thread"); d->pk_on = 1; }
    pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 1 << 20);
    if (pthread_create(&d->wk, &a, md_worker, d)) die("movie: failed to create the decoder thread");
    pthread_attr_destroy(&a);
    md_reg_add(d);
    self[1] = d;
    LOG("[movie] decoder %p: type %d output %d mode %d priority %d", (void *)self, type, fmt, mode, prio);
}
// SDK 4's constructor has no priority argument (Dark Souls Remastered, NintendoSDK_movie 4.5.0). Without this take-over the SDK built its own decoder and the host's Configure read it as a host one (a call through a null pointer)
HLE_FORCE("_ZN5movie7DecoderC1ENS_11DecoderTypeENS_19DecoderOutputFormatENS_11DecoderModeE", "movie decoder (SDK 4, no priority): host implementation", void, h_movie_Decoder4,
          void **self, int type, int fmt, int mode) { h_movie_Decoder(self, type, fmt, mode, 0); }
// SDK 3's constructor has neither a mode nor a priority (NintendoSDK_movie 3.5.1, Hyrule Warriors: Definitive Edition: Decoder(type, format) builds DecoderImpl(type, format), subsdk1+0x2de630):
// its decoders are CPU-mode ones (mode 1), and its GetOutputBufferSize puts 0x20 in the second output (subsdk1+0x2dcde8: mov w8,#0x20; str w8,[x2]), where SDK 4 and later put the mode.
// Its output formats are numbered one lower than later SDKs': ConvertDecoderOutputFormat (subsdk1+0x2dd16c) converts format 2 to ARGB and copies format 3 out as NV12 with stride = width
// (the host's layout, md_nv12), and GetOutputBufferSize gives 3 width × height × 1.5 bytes; 1 is PCM16 as later
HLE_FORCE("_ZN5movie7DecoderC1ENS_11DecoderTypeENS_19DecoderOutputFormatE", "movie decoder (SDK 3, no mode or priority): host implementation", void, h_movie_Decoder3,
          void **self, int type, int fmt) {
    h_movie_Decoder(self, type, fmt == 3 ? MD_FMT_NV12 : fmt == 2 ? MD_FMT_ABGR : fmt, 1, 0);
    mdec_t *d = md_of(self); if (d) d->out_align = 0x20;
}
// The base-object constructors: a game can reach C2 with no C1 (Mario Tennis Aces, NintendoSDK_movie 4.5.0: C1 is a thunk of 8 bytes, mov w4,#0; b C2, GitHub issue #1131). Left to the SDK, the guest's
// constructor put a DecoderImpl there, and h_movie_Configure read its vtable as the host's decoder and branched to 0. The class has no virtual bases, so both constructors do the same
HLE_FORCE("_ZN5movie7DecoderC2ENS_11DecoderTypeENS_19DecoderOutputFormatENS_11DecoderModeEi", "movie decoder (base-object constructor): host implementation", void, h_movie_Decoder_C2,
          void **self, int type, int fmt, int mode, int prio) { h_movie_Decoder(self, type, fmt, mode, prio); }
HLE_FORCE("_ZN5movie7DecoderC2ENS_11DecoderTypeENS_19DecoderOutputFormatENS_11DecoderModeE", "movie decoder (SDK 4, base-object constructor): host implementation", void, h_movie_Decoder4_C2,
          void **self, int type, int fmt, int mode) { h_movie_Decoder4(self, type, fmt, mode); }
HLE_FORCE("_ZN5movie7DecoderC2ENS_11DecoderTypeENS_19DecoderOutputFormatE", "movie decoder (SDK 3, base-object constructor): host implementation", void, h_movie_Decoder3_C2,
          void **self, int type, int fmt) { h_movie_Decoder3(self, type, fmt); }
static void md_free(void **self) {
    mdec_t *d = md_of(self); if (!d) return;
    md_reg_del(d);
    movie_vt_cancel(&d->vt);
    // The pump thread first, before its pending signals are dropped, the decoder thread is told to quit and any buffer is freed: a pump still running queues signals for
    // this decoder (md_defer_at), and one queued after the drop would reach the deferred thread after free(d)
    if (d->pk_on) { pthread_mutex_lock(&d->pkm); d->pk_quit = 1; pthread_cond_signal(&d->pkc); pthread_mutex_unlock(&d->pkm); pthread_join(d->pk, NULL); }
    md_defer_drop(d);
    if (!MD_AUDIO(d)) dm_movie_stopped();
    self[1] = NULL;
    // a VP9 decoder also says how many of its streams VideoToolbox decoded and how many it gave over to libvpx in the middle (hle_movie_vp9.c; the current stream's decoder is still open)
    char vp9[96] = "";
    if (d->type == MD_TYPE_VP9) snprintf(vp9, sizeof vp9, "; VP9: %u stream(s) on VideoToolbox, %u fallback(s) to libvpx", d->vp9_vt + (d->vpx ? mvpx_vt_streams(d->vpx) : 0),
                                         d->vp9_falls + (d->vpx ? mvpx_fallbacks(d->vpx) : 0));
    LOG("[movie] decoder %p destroyed: %lu packets in, %lu frames out; decoded %llu packets, average %.2f ms per packet, longest %.2f ms%s", (void *)self, d->ncall[7], d->ncall[8],
        (unsigned long long)d->dec_n, d->dec_n ? d->dec_ns / 1e6 / d->dec_n : 0.0, d->dec_max / 1e6, vp9);
    dm_host_lock(&d->dmu); md_job(d, MDJ_QUIT); pthread_mutex_unlock(&d->dmu);
    pthread_join(d->wk, NULL);
    for (int i = 0; i < md_input_count(d); i++) free(d->in[i]);
    for (int k = 0; k < MD_NOUT; k++) free(d->out[k].frm);
    free(d->bgra); free(d->vhdr[0]); free(d->vhdr[1]); free(d->hold); free(d->ogg_buf);
    pthread_mutex_destroy(&d->pkm); pthread_cond_destroy(&d->pkc);
    pthread_mutex_destroy(&d->mu); pthread_mutex_destroy(&d->dmu); pthread_mutex_destroy(&d->wmu); pthread_cond_destroy(&d->wcv); free(d);
}
HLE_FORCE("_ZN5movie7DecoderD2Ev", "movie decoder destructor: frees the host object", void, h_movie_DecD2, void **self) { md_free(self); }
// complete-object destructor (D1): Metroid Dread calls it directly (main+0x225a08); without the take-over the SDK destroys the host object as a DecoderImpl and crashes
HLE_FORCE("_ZN5movie7DecoderD1Ev", "movie decoder destructor (complete object): frees the host object", void, h_movie_DecD1, void **self) { md_free(self); }
// deleting destructor: Unity allocates the object with its own allocator, calls D2 and frees it itself. Monster Hunter Rise deletes its decoders (new / delete), so after the host object the
// object itself goes back through the game's operator delete (guest code, called on the calling guest thread)
HLE_FORCE("_ZN5movie7DecoderD0Ev", "movie decoder deleting destructor: frees the host object, then the object with operator delete", void, h_movie_DecD0, void **self) {
    md_free(self);
    static void (*del)(void *); if (!del) del = (void (*)(void *))guest_sym("_ZdlPv");
    if (del) del(self); else LOG("[RED] movie: no operator delete in the game; the decoder object is not freed");
}

HLE_FORCE("_ZN5movie7Decoder9ConfigureEPNS_9MediaDataE", "movie decoder configure", int, h_movie_Configure, void **self, void *md) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (MD_AUDIO(d)) {   // codec-specific data as Android's MediaCodec takes it: Vorbis csd-0 = identification header, csd-1 = setup header; AAC csd-0 = AudioSpecificConfig
        if (md) { for (int k = 0; k < 2; k++) { free(d->vhdr[k]); d->vhdr[k] = NULL; d->vhdr_n[k] = 0; } d->aac_out_rate = 0; }
        for (int k = 0; k < 2 && md; k++) { void *b = NULL; char key[8]; snprintf(key, sizeof key, "csd-%d", k);
            if (G.find_buf(md, key, &b) && b && G.data(b) && G.size(b)) { size_t n = G.size(b); if (n < 65025) { uint8_t *nb = malloc(n); if (nb) { d->vhdr[k] = nb; memcpy(d->vhdr[k], G.data(b), n); d->vhdr_n[k] = (int)n; } } } }
        void *eb = NULL; const uint8_t *asc = NULL; int an = 0;   // AAC without csd-0: the configuration from "esds" (Pikmin 3 Deluxe passes its demuxer's format, which has only that)
        if (d->type == MD_TYPE_AAC && md && !d->vhdr_n[0] && G.find_buf(md, "esds", &eb) && eb && G.data(eb) && G.size(eb)
            && (an = esds_asc(G.data(eb), G.size(eb), &asc)) > 0 && an < 65025) { uint8_t *nb = malloc((size_t)an); if (nb) { d->vhdr[0] = nb; memcpy(d->vhdr[0], asc, (size_t)an); d->vhdr_n[0] = an; } }
        int ch = 0, rate = 0; if (md) { G.find_i32(md, "channel-count", &ch); G.find_i32(md, "sample-rate", &rate); }
        if (ch > 0 && ch <= 16) d->ch = ch; if (rate > 0 && rate <= 384000) d->rate = rate;
        MD_TRACE(d, 0, "Configure (%s): %d channels %d Hz, headers %d + %d bytes%s", d->type == MD_TYPE_AAC ? "AAC" : "Vorbis", ch, rate, d->vhdr_n[0], d->vhdr_n[1], an > 0 ? " (from esds)" : "");
        return 0;
    }
    if (d->type == MD_TYPE_AVC && md) {   // SPS / PPS: csd-0 / csd-1 (Annex B, as Android's MediaCodec takes them) or, from this SDK's MP4 demuxer (Super Mario Odyssey), "avcc" = the avcC box
        md_avc_open(d);
        void *b = NULL;
        for (int k = 0; k < 2; k++) { char key[8]; snprintf(key, sizeof key, "csd-%d", k); if (G.find_buf(md, key, &b) && b && G.data(b) && G.size(b)) mavc_param_sets(d->avc, G.data(b), G.size(b)); }
        if (G.find_buf(md, "avcc", &b) && b && G.data(b) && G.size(b)) mavc_avcc(d->avc, G.data(b), G.size(b));
    }
    int w = 0, h = 0; if (md) { G.find_i32(md, "width", &w); G.find_i32(md, "height", &h); }
    dm_host_mutex_lock(&d->mu); if (w > 0 && h > 0 && w <= 8192 && h <= 8192 && !d->fmt_sent) { d->w = w; d->h = h; } pthread_mutex_unlock(&d->mu);
    MD_TRACE(d, 0, "Configure: MediaData width %d height %d", w, h);
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder20RegisterClientEventsEPNS_13DecoderEventsE", "movie decoder: register client events", int, h_movie_RegEv, void **self, void **ev) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    int late = 0;
    for (int i = 0; i < 4; i++) { d->ev[i] = ev && ev_ok(ev[i]) ? ev[i] : NULL; late += !d->ev[i]; }
    d->evc = ev;
    MD_TRACE(d, 1, "RegisterClientEvents: %p %p %p %p%s", ev ? ev[0] : 0, ev ? ev[1] : 0, ev ? ev[2] : 0, ev ? ev[3] : 0, late ? " (not all events yet: each entry is read when it is signalled)" : "");
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder5StartEv", "movie decoder start: all inputs empty, notify the client", int, h_movie_Start, void **self) {
    mdec_t *d = md_of(self); if (!d) return 0x2002;
    dm_host_mutex_lock(&d->mu); d->started = 1; pthread_mutex_unlock(&d->mu);
    MD_TRACE(d, 2, "Start");
    md_defer(d, 0);
    return 0;
}
static int md_aac_flush_on(void) { static _Atomic int on = -1;   // atomic: guest threads read it, two may read it first at once
    if (on < 0) { const char *e = getenv("DM_AAC_FLUSH"); on = !(e && !strcmp(e, "0")); } return on; }
// clear the queues and slots; with close (Stop, Reset), every decoder is closed too (rebuilt at the next packet). Without (a Flush), libvpx and H.264 are kept and the
// audio decoder is closed, in the same hold of dmu, so no packet a client sends meanwhile decodes in the old one (md_pump decodes audio on the caller under dmu):
// - A seek: start the overlap afresh. The Vorbis decoder is closed and the next packet opens it again from the headers (md_vorbis_open). stb_vorbis_flush_pushdata is not used:
//   it puts the decoder into its page search mode, and the packets md_vorbis hands it after that (one whole page per call) never gave a sample again (Smash: the opening movie
//   lost its sound for good after the first Flush; t_movie_vpx)
// - AAC the same way: the converter is disposed on its thread as at a Stop (MDJ_CLOSE, which an AAC decoder holds nothing else for), and the next packet opens it again
//   (md_aac_open), so the sound after a seek or a loop starts as after Stop and Start, which games already get, and not with the old position's overlap: MediaCodec, which
//   movie::Decoder wraps, empties its decoder at a flush (Android's C2SoftAacDec onFlush_sm), and Apple asks for AudioConverterReset after a discontinuity. Disposing it is
//   what Stop does; a reset would be a state no game has met here. DM_AAC_FLUSH=0 keeps the converter across a Flush, as before
static void md_reset(mdec_t *d, int close) {
    movie_vt_cancel(&d->vt);
    dm_host_lock(&d->dmu);   // wait for the packet being decoded
    if (close) { md_job(d, MDJ_CLOSE); d->aac_reopen = 0; }   // the next stream's converter prints its line, though a Flush closed the last one
    else {
        if (d->vb) { stb_vorbis_close(d->vb); d->vb = NULL; }
        if (d->vpx) mvpx_flush(d->vpx);   // VP8 / VP9 keep their decoders (the next packet after a seek is a key frame); VideoToolbox's replay history belongs to the old position
        if (d->type == MD_TYPE_AAC && d->aac && md_aac_flush_on()) { md_job(d, MDJ_CLOSE); d->aac_reopen = 1; }
    }
    if (d->avc) mavc_drop(d->avc);   // H.264 pictures waiting for their turn belong to the old position
    dm_host_mutex_lock(&d->mu);
    // Every input goes back to the free list, as with MediaCodec, but one the client holds may still be sent: Big Brain Academy: Brain vs. Brain's event thread acquires inputs while its
    // control thread flushes to loop an activity preview, and sends them after the flush (SendInputBufferForDecode claims them back). Those are withheld for a while (h_movie_AcqIn)
    uint64_t now = now_ns();
    d->ninfree = md_input_count(d);
    for (int i = 0; i < d->ninfree; i++) { d->infree[i] = i; d->instale[i] = d->inown[i] ? now : 0; d->inown[i] = 0; }
    d->noutq = 0; d->npend = 0; d->avc_drain = 0; d->avc_due = 0; d->in_eos = 0; d->hold_n = 0; d->vb_prev = 0; d->ncli = 0;
    d->last_out_pts = 0; d->has_out_pts = 0;
    for (int i = 0; i < d->nout_cli; i++) { d->cli_slot[i] = 0; if (close) d->cli_last[i] = 0; }
    // a flush keeps each slot's last picture: the same game reads an output it acquired before the flush right after it (a black frame in the loop otherwise).
    // Stop / Reset (close != 0) frees idle decoded output buffers and the native-texture BGRA scratch buffer so inactive decoders do not retain tens of MiB.
    for (int i = 0; i < MD_NOUT; i++) {
        d->out[i].used = 0; d->out[i].cli = 0; d->out[i].rnd = 0;
        if (close) {
            d->out[i].pic = 0;
            free(d->out[i].frm); d->out[i].frm = NULL; d->out[i].cap = 0; d->out[i].bytes = 0;
        }
    }
    if (close) {
        if (!MD_AUDIO(d)) {
            int nin = md_input_count(d);
            for (int i = 0; i < nin; i++) { free(d->in[i]); d->in[i] = NULL; d->incap[i] = 0; }
        }
        free(d->bgra); d->bgra = NULL; d->bgra_cap = 0; free(d->hold); d->hold = NULL; d->hold_cap = 0;
        free(d->ogg_buf); d->ogg_buf = NULL; d->ogg_cap = 0;
    }
    pthread_mutex_unlock(&d->mu);
    movie_vt_continue(&d->vt);
    pthread_mutex_unlock(&d->dmu);
}
HLE_FORCE("_ZN5movie7Decoder4StopEv", "movie decoder stop", int, h_movie_Stop, void **self) {
    mdec_t *d = md_of(self); if (!d) return 0x2003;
    MD_TRACE(d, 3, "Stop");
    dm_host_lock(&g_dfmu); pthread_mutex_lock(&d->mu); d->started = 0; pthread_mutex_unlock(&d->mu); pthread_mutex_unlock(&g_dfmu);   // the deferred thread signals holding g_dfmu: taking it guarantees no signal afterwards
    md_defer_drop(d);
    if (!MD_AUDIO(d)) dm_movie_stopped();
    md_reset(d, 1); return 0;
}
HLE_FORCE("_ZN5movie7Decoder5ResetEv", "movie decoder reset", int, h_movie_Reset, void **self) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    MD_TRACE(d, 4, "Reset"); md_reset(d, 1); d->fmt_sent = 0; return 0;
}
// flush: inputs and outputs all go back; the VP8 / VP9 decoder is kept, libvpx or VideoToolbox (the next packet after a seek is a key frame). No "input available": as with MediaCodec, nothing is announced after a flush until the next Start.
// Metroid Dread ends a movie with Flush, Flush, Stop, destroy; a signal raised at the flush let its "input available" handler post the wrapper object to the message queue, the object was destroyed right after, and the worker thread read the freed object; when looping it calls Start after the Flush
HLE_FORCE("_ZN5movie7Decoder5FlushEv", "movie decoder flush: all inputs and outputs returned", int, h_movie_Flush, void **self) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    MD_TRACE(d, 5, "Flush"); md_defer_drop(d); md_reset(d, 0);   // the audio decoder is closed there (Vorbis; AAC under DM_AAC_FLUSH); the slots' pictures stay
    if (!MD_AUDIO(d)) {   // a deferred video signal taken after the drop above may still be running: wait for it with both decoder locks free, keeping events queued since (upstream NXNative d1d126e3c)
        dm_host_lock(&g_dfmu);
        pthread_mutex_unlock(&g_dfmu);
    }
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder23AcquireInputBufferIndexEPiS1_", "movie decoder: acquire a free input index", int, h_movie_AcqIn, void **self, int *idx, int *left) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (!idx || !left) return 0x100b;
    // No input indices after Stop (as with MediaCodec): Metroid Dread's "input available" handler (main+0x222f14) posts the decoder wrapper object to the player manager's message queue once it gets an index;
    // after Stop returned every input index, a late input event could still get one, the wrapper was destroyed afterwards, and the worker thread (main+0x223bd4) read the freed object and crashed
    dm_host_mutex_lock(&d->mu);
    int r = MD_NO_INPUT; *idx = -1; *left = 0;
    // An input the client held across a flush (md_reset) is not handed out again for MD_STALE_NS unless the client sends it first: handing it out while the client still meant to send
    // it gave the client one buffer twice (a packet dropped as sent twice, VideoToolbox -12909). A client that abandons it gets it back after that time instead of losing a buffer
    // No input after an end-of-stream packet until Flush / Stop either, as with MediaCodec, which movie::Decoder wraps (ACodec keeps the input buffers once the input port saw EOS).
    // DRAGON QUEST XI S's movie player sends an end-of-stream packet (length 0, time 0) for every input it gets once its extractor is done, until the game stops the movie: when the
    // prologue movie was skipped, each became an end-of-stream output, the player made each one an audio sample, and 2.25 GB were mapped within seconds (the allocator then broke)
    uint64_t now = now_ns(), wake = 0; int k = -1;
    for (int j = 0; j < d->ninfree && k < 0; j++) { int x = d->infree[j]; if (!d->instale[x] || now - d->instale[x] >= MD_STALE_NS) k = j; }
    if (d->in_eos) k = -1;
    if (k >= 0 && d->started) {
        *idx = d->infree[k]; memmove(d->infree + k, d->infree + k + 1, (size_t)(--d->ninfree - k) * sizeof *d->infree); *left = d->ninfree; r = 0;
        d->inown[*idx] = 1; d->instale[*idx] = 0;
    } else if (d->ninfree && d->started && !d->in_eos) {   // only withheld inputs are free: announce input when the first of them comes back
        wake = UINT64_MAX; for (int j = 0; j < d->ninfree; j++) { uint64_t t = d->instale[d->infree[j]] + MD_STALE_NS; if (t < wake) wake = t; }
    }
    pthread_mutex_unlock(&d->mu);
    if (wake) md_defer_at(d, 0, wake);   // after mu: Stop takes the deferred queue's lock before mu
    MD_TRACE(d, 6, "AcquireInputBufferIndex → %#x index %d left %d", r, *idx, *left);
    return r;
}
HLE_FORCE("_ZN5movie7Decoder14GetInputBufferEiPNS_6BufferE", "movie decoder: hand out an input buffer", int, h_movie_GetIn, void **self, int i, void *buf) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (!buf || i < 0 || i >= md_input_count(d)) return 0x100b;
    dm_host_mutex_lock(&d->mu);
    uint8_t *p = md_in_ensure(d, i);
    size_t cap = d->incap[i];
    pthread_mutex_unlock(&d->mu);
    if (!p) return 0x1000;
    G.set_data(buf, p, cap); G.set_range(buf, 0, (int)cap);
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder24SendInputBufferForDecodeEiiilj", "movie decoder: send a packet for decoding (VP8 / VP9 with libvpx, AVC with VideoToolbox)", int, h_movie_SendIn,
          void **self, int i, int off, int size, int64_t pts, uint32_t flags) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    int nin = md_input_count(d);
    if (i < 0 || i >= nin || off < 0 || size < 0) return 0x100b;
    dm_host_mutex_lock(&d->mu);
    size_t cap = md_in_cap(d, i);
    size_t limit = cap ? cap : md_in_target_cap(d);
    if ((uint64_t)(uint32_t)off + (uint64_t)(uint32_t)size > limit) {
        pthread_mutex_unlock(&d->mu);
        return 0x100b;
    }
    for (int k = 0; k < d->npend; k++) if (d->pend[k].in == i) { pthread_mutex_unlock(&d->mu); if (!d->red_dec++) LOG("[RED] movie: input index %d sent twice, the second packet is dropped (first case)", i); return 0x100b; }
    // ACodec::BaseState::onInputBufferFilled takes ownership of a client buffer but keeps it once mPortEOS[input] is set; MediaCodec's queueInputBuffer still succeeds.
    // Inputs already acquired before EOS can arrive afterwards, with or without the flag. Tied Together's Unity player submits all four held indices as EOS: decoding
    // each one produced four completion callbacks, and the first freed the event list still being traversed. Return only a client's buffer, once, without another decode or signal.
    if (d->in_eos) {
        if (!d->inown[i] && !d->instale[i]) { pthread_mutex_unlock(&d->mu); return 0x100b; }
        if (d->inown[i]) d->infree[d->ninfree++] = i;   // a stale buffer was already returned by Flush / Stop
        d->inown[i] = d->instale[i] = 0;
        pthread_mutex_unlock(&d->mu);
        MD_TRACE(d, 7, "SendInputBufferForDecode index %d after end of stream: returned without decoding", i);
        return 0;
    }
    if (d->npend == nin) { pthread_mutex_unlock(&d->mu); if (!d->red_dec++) LOG("[RED] movie: more packets pending than input buffers, one dropped (first case)"); return 0x100b; }
    // An index the client acquired before a Flush and sends after it (Big Brain Academy: Brain vs. Brain loops its activity previews this way): the flush put it back in the free list,
    // so it is claimed from there now. Before, it could be handed out a second time, two packets shared one buffer (VideoToolbox -12909 on the overwritten one) and the fifth pending
    // packet wrote past pend[] into npend and dmu (the process died destroying dmu, 2 runs in 5)
    for (int k = 0; k < d->ninfree; k++) if (d->infree[k] == i) {
        memmove(d->infree + k, d->infree + k + 1, (size_t)(--d->ninfree - k) * sizeof *d->infree);
        static int once; if (!once++) LOG("[movie] input index %d sent after a flush returned it: claimed from the free list (first case)", i);
        break;
    }
    d->inown[i] = d->instale[i] = 0;
    int fmt_now = 0;
    if (d->type == MD_TYPE_VP9 && !d->w && size > 0 && vp9_size(d->in[i] + off, size, &d->w, &d->h)) LOG("[movie] VP9 key frame: %d×%d", d->w, d->h);
    if (d->type == MD_TYPE_VP8 && !d->w && size > 0 && vp8_size(d->in[i] + off, size, &d->w, &d->h)) LOG("[movie] VP8 key frame: %d×%d", d->w, d->h);
    if (!d->fmt_sent) { d->fmt_sent = 1; fmt_now = 1; if (!d->w && !MD_AUDIO(d)) { d->w = 1920; d->h = 1080; } }   // the size is fixed from here on (slots are allocated by it)
    d->pend[d->npend].in = i; d->pend[d->npend].off = off; d->pend[d->npend].size = size; d->pend[d->npend].pts = pts; d->pend[d->npend].flags = flags; d->npend++;
    if (flags & 4) d->in_eos = 1;   // commit only an accepted EOS: no more input until Flush / Stop
    int queued = d->npend;
    pthread_mutex_unlock(&d->mu);
    MD_TRACE(d, 7, "SendInputBufferForDecode index %d offset %d length %d time %lld µs flags %#x (%d packets queued)", i, off, size, (long long)pts, flags, queued);
    if (fmt_now) md_event(d, 2);
    md_pump_async(d);
    return 0;
}

HLE_FORCE("_ZN5movie7Decoder24AcquireOutputBufferIndexEPiPlPjS1_", "movie decoder: acquire a ready output index", int, h_movie_AcqOut,
          void **self, int *idx, int64_t *pts, uint32_t *flags, int *left) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (!idx || !pts || !flags || !left) return 0x100b;
    dm_host_mutex_lock(&d->mu);
    int r = MD_NO_OUTPUT; *idx = -1; *left = 0;
    if (d->started && md_out_can_signal(d)) {
        int out_idx = -1;
        if (d->nout_cli) {
            for (int p = 0; p < d->nout_cli; p++) if (!d->cli_slot[p]) { out_idx = p; break; }
        }
        if (!d->nout_cli || out_idx >= 0) {
            int s = d->outq[0]; memmove(d->outq, d->outq + 1, --d->noutq * sizeof *d->outq);
            if (d->nout_cli) {
                d->cli_slot[out_idx] = s + 1; d->cli_last[out_idx] = s + 1; d->ncli++;
            } else {
                out_idx = s;
            }
            int avail = d->nout_cli ? d->nout_cli - d->ncli : d->noutq;
            *idx = out_idx; *pts = d->out[s].pts; *flags = d->out[s].flags;
            *left = d->noutq < avail ? d->noutq : avail;
            d->out[s].cli = 1; r = 0;
        }
    }
    pthread_mutex_unlock(&d->mu);
    if (!r && !MD_AUDIO(d)) {
        dm_movie_picture(0);
        // Deferred notifications coalesce. A client taking one output per event (Super Mario Sunshine's Hagi) still needs a wake for the rest of the batch (upstream 34fa4691a)
        if (*left) md_pump_ev(d, 1);
    }
    if (!r) MD_TRACE(d, 8, "AcquireOutputBufferIndex → index %d time %lld flags %#x left %d", *idx, (long long)*pts, *flags, *left);
    return r;
}
// The rate of the PCM handed out: AAC's decoded rate (the SBR rate for HE-AAC, which may be known from the configuration before the decoder opens), else the stream's
static int md_out_rate(const mdec_t *d) {
    if (d->type == MD_TYPE_AAC) {
        if (d->aac_out_rate > 0) return d->aac_out_rate;
        int xr = 0; if (d->vhdr_n[0] && aac_asc_sbr(d->vhdr[0], d->vhdr_n[0], &xr) && xr > 0) return xr;
    }
    return d->rate > 0 ? d->rate : 48000;
}
static void md_format(mdec_t *d, void *md) {
    // MediaCodec's decoded output identifies its media type. Halley uses
    // this key to select the fields that give the dimensions of its texture.
    if (G.set_str) G.set_str(md, "mime", MD_AUDIO(d) ? "audio/raw" : "video/raw");
    if (MD_AUDIO(d)) { G.set_i32(md, "channel-count", d->ch > 0 ? d->ch : 2); G.set_i32(md, "sample-rate", md_out_rate(d)); return; }
    int w, h, stride, slice; md_dims(d, &w, &h, &stride, &slice);
    G.set_i32(md, "width", w); G.set_i32(md, "height", h);
    G.set_rect(md, "crop", 0, 0, w - 1, h - 1);
    G.set_i32(md, "stride", stride); G.set_i32(md, "slice-height", slice);
    G.set_i32(md, "nv12-y-stride", stride); G.set_i32(md, "nv12-y-offset", 0); G.set_i32(md, "nv12-uv-offset", stride * slice);
    // The interleaved UV plane has the luma plane's byte stride. CRI Sofdec2's player (Catherine: Full Body, main+0x34e6bc) reads it with the other three and checks none of the results:
    // without it the chroma stride was stack garbage and its NV12 → RGB conversion read far outside guest memory on the first picture (main+0x344f74); in DRAGON QUEST VII Reimagined
    // every chroma row was read from the first one (a grey movie with vertical bands). The picture size again, as the SDK's DecoderImpl::GetOutputBufferFormatFromDecoder
    // (SDK 19 subsdk0+0x121f50) also sets it
    G.set_i32(md, "nv12-uv-stride", stride); G.set_i32(md, "nv12-width", w); G.set_i32(md, "nv12-height", h);
    // The picture's colour space, as DecoderImpl::GetOutputBufferFormatFromDecoder (SDK 4 subsdk0+0x2d8c60) sets it: the hardware decoder's hw-buf-ColorSpace / 32 + 1, 1 to 5. Kirby Star Allies' player
    // (main+0x1529f8) indexes its YUV → RGB matrices with it: 1 BT.601 limited range, 2 BT.601 full, 3 BT.709 limited, 4 BT.709 full, 5 BT.601 limited; anything else, an unset key too, selects an
    // all-zero matrix, which drew its movies black. By the rule md_rgba uses: what the stream declares, undeclared BT.709 from 720 lines up. VideoToolbox's H.264 pictures are always video range (open_session)
    int b709, full = 0;
    if (d->avc) b709 = mavc_bt709(d->avc, h);
    else { b709 = d->vpx_cs == VPX_CS_BT_709 || (d->vpx_cs == VPX_CS_UNKNOWN && h >= 720); full = d->vpx_full; }
    G.set_i32(md, "nv12-colorspace", (b709 ? 3 : 1) + full);
}
HLE_FORCE("_ZN5movie7Decoder15GetOutputFormatEPNS_9MediaDataE", "movie decoder: output format (NV12)", int, h_movie_OutFmt, void **self, void *md) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (!md) return 0x100b;
    md_format(d, md); MD_TRACE(d, 9, "GetOutputFormat");
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder21GetOutputBufferFormatEiPNS_9MediaDataE", "movie decoder: output frame format (NV12)", int, h_movie_BufFmt, void **self, int i, void *md) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (!md) return 0x100b;
    md_format(d, md); MD_TRACE(d, 10, "GetOutputBufferFormat index %d", i);
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder19GetOutputBufferSizeEPiS1_", "movie decoder: output buffer size (one NV12 frame)", int, h_movie_OutSize, void **self, int *size, int *mode) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (!size || !mode) return 0x100b;
    // AAC: one frame, 1024 samples per channel (2048 with SBR, object type 5 or 29 in the AudioSpecificConfig), which is what each output holds. Mario vs. Donkey Kong's player
    // (1.0.1) makes its AudioOut buffers this size, decodes into them and appends each whole, advancing its audio clock by size / 4 samples (main+0xe92a74): with the 128 KB
    // of a Vorbis bound every 4 KB AAC frame was played as 0.68 s, the clock crawled, the player stopped taking audio and the opening movie froze on its first second.
    // Vorbis packets vary in length (a long block gives far more than a short one), so its outputs stay at the bound
    if (MD_AUDIO(d)) {
        int xr = 0, sbr = d->vhdr_n[0] > 0 && aac_asc_sbr(d->vhdr[0], d->vhdr_n[0], &xr);   // explicit or backward-compatible signalling
        // The SDK's PCM16 capacity is 4096 bytes per channel (DecoderImpl::GetOutputBufferSize).
        // Halley's movie player allocates half that capacity for one LC frame. Keep the
        // frame-sized answer for clients such as Mario vs. Donkey Kong that append the
        // entire allocation to AudioOut, irrespective of the decoded byte count.
        *size = MD_PCM_CAP;
        if (d->type == MD_TYPE_AAC && d->ch > 0 && d->ch <= 16)
            *size = (d->aac_sdk_capacity || sbr ? 4096 : 2048) * d->ch;
        *mode = d->out_align ? d->out_align : d->mode;
        MD_TRACE(d, 11, "GetOutputBufferSize → %d (PCM)", *size); return 0;
    }
    int w, h, stride, slice; md_dims(d, &w, &h, &stride, &slice);
    int64_t bytes = (int64_t)stride * slice * 3 / 2;
    *size = bytes > INT_MAX ? INT_MAX : (int)bytes; *mode = d->out_align ? d->out_align : d->mode;   // the SDK fills the second output with the decoder mode (SDK 3: an alignment)
    MD_TRACE(d, 11, "GetOutputBufferSize → %d (%d×%d)", *size, w, h);
    return 0;
}
// Write one frame into the client buffer: the decoded picture, or a black frame (video range Y 16, UV 128) when there is none (an end-of-stream packet); a client texture keeps its last frame then
// Native texture mode: the client Buffer's data pointer is the NVNtexture object itself (capacity given as 8; Metroid Dread main+0x226c98: the texture object embedded at +0x18 of a texture pool entry), plus the NVN device and a sync object (SetNvnDev / SetNvnSync).
// In the SDK, NnCodecConsumer draws the decoded frame into that texture on the GPU and signals the sync when done; the host writes the texture storage on the CPU (as WriteTexels; the replay layer re-uploads dirty pages), and the sync counts as done once written
int nvn_host_write_texture(const void *nvntex, const void *src, int w, int h, size_t row, int *tw, int *th);
int nvn_host_signal_sync(void *nvnsync);
// The SDK returns a native-texture output to the decoder in GetOutputBuffer (below), and its hardware decoder fills it again later, so a client that also releases the index
// (Metroid Dread; TSUKIHIME, GitHub issue #700) always does so first. The host decodes inside a release: returned in GetOutputBuffer, the slot was decoded into again and
// announced at once, the client's decoder thread acquired it before its output thread's own release came, and that release freed the new picture. The slot was filled once
// more and the client showed a picture one slot cycle (16 frames) ahead, then went back: every 17 pictures in TSUKIHIME's prologue, the text burnt into it jumping.
// So a rendered slot waits for the client: for its release once it has released one rendered slot itself, else until its next GetOutputBuffer (Super Mario Party Jamboree
// and Metroid Prime 4: Beyond never release, and their decoders stopped with all 16 slots held when the slots waited for good). Called with mu held; → slots returned
static int md_rendered(mdec_t *d, int i) {
    int n = 0;
    if (!d->tex_rel) for (int k = 0; k < d->nout; k++) if (k != i && d->out[k].rnd && d->out[k].cli) {
        d->out[k].used = 0; d->out[k].pic = 0; d->out[k].cli = 0; d->out[k].rnd = 0; n++; }
    if (d->out[i].cli) d->out[i].rnd = 1;
    return n;
}
// RGBA8 <-> BGRA8 R/B channel swap: 16 pixels/iter NEON vld4q_u8/vst4q_u8 with scalar tail.
static void md_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t nbytes) {
    size_t k = 0;
#if defined(__aarch64__)
    for (; k + 64u <= nbytes; k += 64u) {
        uint8x16x4_t px = vld4q_u8(src + k);
        uint8x16_t tmp = px.val[0];
        px.val[0] = px.val[2];
        px.val[2] = tmp;
        vst4q_u8(dst + k, px);
    }
#endif
    for (; k + 4u <= nbytes; k += 4u) {
        dst[k] = src[k + 2];
        dst[k + 1] = src[k + 1];
        dst[k + 2] = src[k];
        dst[k + 3] = src[k + 3];
    }
}
#ifndef DM_FAST_SWIZZLE_RB_U8_WEAK_DEFINED
#define DM_FAST_SWIZZLE_RB_U8_WEAK_DEFINED 1
__attribute__((weak)) void dm_fast_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t npixels) {
    md_swizzle_rb_u8(dst, src, npixels * 4u);
}
#endif
static int md_out_tex(mdec_t *d, int i, void *buf) {
    // SDK 4's Buffer has no sync object (Dark Souls Remastered's subsdk0 exports no GetNvnSync): the game reads the texture once GetOutputBuffer returns, which the CPU write already satisfies
    static int sync_looked; if (!sync_looked) { G.nvn_sync = guest_sym("_ZNK5movie6Buffer10GetNvnSyncEv"); sync_looked = 1; }
    uint8_t *p = G.data(buf); size_t cap = G.cap(buf);
    if (!p || cap < 8) { LOG("[RED] movie: client buffer in native-texture mode is %zu bytes, needs 8 (a texture object)", cap); return 0x100b; }
    void *tex = p; int tw = 0, th = 0, f = nvn_host_write_texture(tex, NULL, 0, 0, 0, &tw, &th);
    if (f < 0) { LOG("[RED] movie: buffer data %p in native-texture mode is not a texture object", tex); return 0x100b; }
    int bgr = f >= 0x99 && f <= 0x9C;   // BGRX8, BGRA8 and their sRGB forms (TRIANGLE STRATEGY): the SDK's consumer draws into the texture on the GPU, so the bytes follow its format
    if (f != 0x25 && f != 0x38 && f != 0x6d && f != 0x37 && !bgr && !d->red_img++) LOG("[RED] movie: client texture format %#x is not RGBA8 / RGBX8 / BGRA8 / BGRX8 (sRGB included), writing in RGBA byte order", f);   // Metroid Dread: RGBX8_SRGB
    int w = d->w < tw ? d->w : tw, h = d->h < th ? d->h : th;
    // No picture (an end-of-stream output): nothing is drawn and the texture keeps the last frame, as the SDK's consumer has no frame to draw. A black frame here flashed at the
    // end of every loop of Big Brain Academy: Brain vs. Brain's activity previews, which read the end-of-stream output's buffer
    if (d->out[i].pic && d->out[i].frm && w > 0 && h > 0 && d->w > 0 && d->out[i].cap >= (size_t)d->w * h * 4) {
        const uint8_t *src = d->out[i].frm;
        if (bgr) {   // into a copy: the slot's picture stays RGBA for another GetOutputBuffer of the same slot
            size_t n = (size_t)d->w * h * 4;
            if (d->bgra_cap < n) { uint8_t *nb = malloc(n); if (!nb) return 0x100b; free(d->bgra); d->bgra = nb; d->bgra_cap = n; }
            dm_fast_swizzle_rb_u8(d->bgra, src, (size_t)d->w * (size_t)h);
            src = d->bgra;
        }
        nvn_host_write_texture(tex, src, w, h, (size_t)d->w * 4, NULL, NULL);
    }
    void *sy = G.nvn_sync ? G.nvn_sync(buf) : NULL; if (sy && nvn_host_signal_sync(sy) && !d->red_dec++) LOG("[RED] movie: the buffer's sync object %p is not an NVNsync", sy);
    MD_TRACE(d, 12, "GetOutputBuffer index %d → texture %p (%d×%d format %#x)%s", i, tex, tw, th, f, d->out[i].pic ? "" : " (no picture: the texture keeps its last frame)");
    // The SDK's texture mode returns the output index here: DecoderImpl::GetOutputBuffer calls CopyOutputBufferToClientTextureAndRelease (MediaCodec::renderOutputBufferAndRelease),
    // so a client never has to release it. Super Mario Party Jamboree's player (SDK 17.5.9) never calls ReleaseOutputBufferIndex: holding all 16 video slots, the decoder stopped and
    // the opening movie froze on its 16th picture. Metroid Dread (SDK 11.4.3, which does the same) still releases each index. The host returns the slot later (md_rendered)
    dm_host_mutex_lock(&d->mu);
    int n = md_rendered(d, i), queued = d->npend, drain = d->avc_drain || d->avc_due;
    pthread_mutex_unlock(&d->mu);
    if (n) MD_TRACE(d, 13, "GetOutputBuffer index %d: %d earlier rendered output%s returned (%d packets queued%s)", i, n, n > 1 ? "s" : "", queued, drain ? ", H.264 pictures draining" : "");
    if (n && (queued || drain)) md_pump_async(d);
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder15GetOutputBufferEiPNS_6BufferE", "movie decoder: get a frame", int, h_movie_GetOut, void **self, int i, void *buf) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (!buf || i < 0 || i >= md_out_limit(d)) return 0x100b;
    if (d->mode == MD_MODE_TEX) return md_out_tex(d, i, buf);
    // The decoder writes from the start of the client's buffer. movie::Buffer::Data() is Base() + Offset() and Capacity() the whole buffer (STEINS;GATE RE:BOOT's subsdk0), so a buffer whose
    // read offset the client advanced was written past its end, over the guest heap (from PR #36): the range is reset first. Not in native-texture mode (md_out_tex),
    // where Data() is the texture object the client points it at and nothing is written through it
    G.set_range(buf, 0, 0);
    if (MD_AUDIO(d)) {   // PCM16 interleaved; an output without samples (end of stream) is empty
        size_t n = d->out[i].pic ? d->out[i].bytes : 0, cap = G.cap(buf); uint8_t *p = G.data(buf);
        if (!p || cap < n) { LOG("[RED] movie: client audio output buffer is %zu bytes, this packet needs %zu", cap, n); G.set_range(buf, 0, 0); return 0x100b; }
        if (n) memcpy(p, d->out[i].frm, n);
        G.set_range(buf, 0, (int)n);
        MD_TRACE(d, 12, "GetOutputBuffer index %d → PCM %zu bytes", i, n);
        return 0;
    }
    int w, h, stride, slice; md_dims(d, &w, &h, &stride, &slice);
    size_t need = (size_t)stride * slice * 3 / 2, cap = G.cap(buf);
    uint8_t *p = G.data(buf);
    // SDK 3's DecoderImpl::GetOutputBuffer (NintendoSDK_movie 3.7.0 subsdk1+0x2dd2cc) copies the NV12 frame straight into Buffer::Base()
    // without checking Buffer::Capacity(). GO VACATION allocates the full GetOutputBufferSize() buffer (main+0xe80804, flushed whole at main+0xe7ede4)
    // but passes width * height to SetDataAndCapacity (main+0xe7eda8..0xe7edb8); keep the capacity check for SDK 4+ decoders.
    if (!p || (!d->out_align && cap < need)) { LOG("[RED] movie: client output buffer is %zu bytes, a frame needs %zu", cap, need); G.set_range(buf, 0, 0); return 0x100b; }
    int s = i;
    if (d->nout_cli) {
        dm_host_mutex_lock(&d->mu);
        s = md_out_slot_locked(d, i, 1);
        pthread_mutex_unlock(&d->mu);
    }
    if (s >= 0 && d->out[s].pic && d->out[s].frm && d->out[s].cap >= need) {
        if (need >= 65536u) dm_copy_big(p, d->out[s].frm, need, 5);
        else memcpy(p, d->out[s].frm, need);
    }
    else { memset(p, 16, (size_t)stride * slice); memset(p + (size_t)stride * slice, 128, need - (size_t)stride * slice); }
    G.set_range(buf, 0, (int)need);
    MD_TRACE(d, 12, "GetOutputBuffer index %d → %zu bytes%s", i, need, s >= 0 && d->out[s].pic ? "" : " (black frame)");
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder15GetOutputBufferEiPNS_6BufferEPNS_9MediaDataE", "movie decoder: get a frame with its format", int, h_movie_GetOutFmt, void **self, int i, void *buf, void *md) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (md) md_format(d, md);
    return h_movie_GetOut(self, i, buf);
}
// Return output slot i to the decoder, if the client holds it. One it does not hold (released already, or returned by a Flush) is left alone: MediaCodec refuses it (-EACCES),
// and the SDK's texture mode reports that as success (DecoderImpl::ReleaseOutputBufferIndex, SDK 17.5.9 subsdk0+0x123a0c), where a release after GetOutputBuffer meets an index already returned.
// Releasing it anyway freed a slot the decoder may have filled again since. → 1 when released
static int md_rel(mdec_t *d, int i) {
    dm_host_mutex_lock(&d->mu);
    int s = md_out_slot_locked(d, i, 0);
    int held = s >= 0 && d->out[s].cli;
    if (held && d->out[s].rnd) d->tex_rel = 1;   // this client releases what it rendered: md_rendered leaves its slots to it
    int was_full = 0;
    if (held) {
        was_full = d->nout_cli && d->ncli >= d->nout_cli;
        d->out[s].used = 0; d->out[s].pic = 0; d->out[s].cli = 0; d->out[s].rnd = 0;
        if (d->nout_cli) { d->cli_slot[i] = 0; d->cli_last[i] = 0; d->ncli--; }
    }
    // Only a release that frees a slot on a full client-visible output port unblocks a queued output;
    // otherwise md_pump or h_movie_AcqOut already signalled for it, and signalling again fires a duplicate event.
    int queued = d->npend, drain = d->avc_drain || d->avc_due, sig_out = was_full && d->started && md_out_can_signal(d);
    pthread_mutex_unlock(&d->mu);
    MD_TRACE(d, 13, "release output index %d%s (%d packets queued%s)", i, held ? "" : ": not held by the client, nothing to release", queued, drain ? ", H.264 pictures draining" : "");
    if (sig_out) md_pump_ev(d, 1);
    // An H.264 drain waits for a free slot too: AI: THE SOMNIUM FILES (Unity 2017.4) held all 16 video slots when its logo movie's end-of-stream packet came, the drain stopped
    // with no packet queued, the last pictures and the end-of-stream flag never came out, and the game waited for the movie's end for good
    if (held && (queued || drain)) md_pump_async(d);
    return held;
}
HLE_FORCE("_ZN5movie7Decoder24ReleaseOutputBufferIndexEi", "movie decoder: release an output index (decodes queued packets again)", int, h_movie_RelOut, void **self, int i) {
    mdec_t *d = md_of(self); if (!d) return 0x1000;
    if (i < 0 || i >= md_out_limit(d)) return 0x100b;
    md_rel(d, i);
    return 0;
}
HLE_FORCE("_ZN5movie7Decoder12GetLastErrorEv", "movie decoder: last error (none)", int, h_movie_LastErr, void **self) { (void)self; return 0; }
