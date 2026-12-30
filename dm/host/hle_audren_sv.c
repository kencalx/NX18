// audren:u, the audio renderer service, for an SDK whose renderer is only its client. SDK 1.3.1 (Rayman Legends: Definitive Edition 1.2) has no renderer in the process: no
// ExecuteAudioRendererRendering and no DFC manager, and nn::audio connects to audren:u (CreateAudioRendererManagerByHipc, sdk+0x1641dc) as on Horizon. hle_sf.c hands out the session and
// this file answers it the way the service does, so the SDK's own client keeps its own state: it builds each update, reads the answer back and checks it (RequestUpdateAudioRenderer,
// sdk+0x1617d0). Every layout below was read off that client.
//   IAudioRendererManager: 0 OpenAudioRenderer (the 0x34-byte parameter, the work buffer's transfer memory and the process as copied handles, the work size and the applet resource user
//     ID at +0x38 / +0x40 of the input; the renderer comes back as a moved session), 1 GetWorkBufferSize (the parameter → u64), 2 GetAudioDeviceService (→ a session, answered with zeroes:
//     the device name and volume calls are taken over above the service, hle_audren.c).
//   IAudioRenderer: 0 GetSampleRate, 1 GetSampleCount, 2 GetMixBufferCount, 3 GetState (0 started, 1 stopped), 4 RequestUpdate (A: the update, B: the answer, B: the performance
//     frames), 5 Start, 6 Stop, 7 QuerySystemEvent (a copied read end), 8 / 9 Set / GetRenderingTimeLimit.
//   The update (revision REV2): a 0x40-byte header {revision, sizes of behaviour +4, memory pools +8, voices +0xc, voice channel resources +0x10, effects +0x14, mixes +0x18, sinks +0x1c,
//     performance +0x20, splitters +0x24; total +0x3c}, then the sections in the order behaviour (0x10), memory pools (0x20 each), channel resources (0x70), voices (0x170), effects
//     (0xc0), splitters, mixes (0x930), sinks (0x140), performance (0x10). The answer has the same header and memory pools (0x10 each), voices (0x10), effects (0x10), sinks (0x20),
//     performance (0x10) and behaviour (0xb0), and its total must equal the client's buffer, which it aborts on otherwise.
// The renderer itself: each voice (PCM8, PCM16 or DSP ADPCM, its four wave buffers in a ring) resampled linearly to the renderer's rate, through its channel resources' 24 volumes into its
// mix; sub mixes into their destination by their 24×24 volumes, deepest first; Aux effects (the game's send / return rings) and buffer mixers on their mix; the final mix through the
// first device sink to stereo. Delay, reverb and biquad effects pass the dry signal (a red line names them); splitters are not followed (a red line). A guest thread renders one frame per
// 5 ms output block, as hle_audren.c's render thread does, and signals the renderer's event after each frame while it is started.
#include "hle.h"
#include "audio_io.h"
#include "dm_gov.h"
#include "dm_spin.h"
#include <math.h>
#include <stdatomic.h>
#include <time.h>
#if defined(__APPLE__) && defined(DM_ACCELERATE)
#include <Accelerate/Accelerate.h>
#endif
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size);
void dm_guest_thread_join(void *tt);
void *dm_pcmout_open(int ch);
__attribute__((weak)) void *dm_pcmout_open_sink(void) { return NULL; }
void dm_pcmout_close(void *k);
void dm_pcmout_start(void *k);
int dm_pcmout_append(void *k, void *b);
void *dm_pcmout_released(void *k);
void dm_pcmout_wait(void *k, int ms);
__attribute__((weak)) void dm_pcmout_wake(void *k) { (void)k; }
__attribute__((weak)) uint32_t dm_audio_io_frames(void) { return 0; }
size_t dm_audren_work_size(const uint8_t *p, uint32_t revision);   // hle_audren.c: the service's work buffer budget
#ifndef DM_HLE_CLOSE_HANDLE_DEFINED
#define DM_HLE_CLOSE_HANDLE_DEFINED 1
extern void hle_close_handle(uint32_t h) __attribute__((weak));
__attribute__((weak)) void hle_close_handle(uint32_t h) { (void)h; }
#endif

enum { HDR = 0x40, BEH_IN = 0x10, BEH_OUT = 0xb0, MP_IN = 0x20, MP_OUT = 0x10, CR_IN = 0x70, V_IN = 0x170, V_OUT = 0x10, FX_IN = 0xc0, FX_OUT = 0x10, MIX_IN = 0x930,
       SINK_IN = 0x140, SINK_OUT = 0x20, PERF_IO = 0x10, PARAM = 0x34, MIXBUF = 24, FRAME_MAX = 1024, OUT_RATE = 48000, NBUF = 6 };
enum { UNUSED_MIX = 0x7fffffff };
// Voice parameter (the client's VoiceInfo from +0x40): +0x08 new, +0x09 in use, +0x0a play state (0 started, 1 stopped, 2 paused), +0x0b sample format (1 PCM8, 2 PCM16, 6 ADPCM),
// +0x0c sample rate, +0x18 channel count, +0x1c pitch, +0x20 volume, +0x24 two biquad filters (+0 enabled), +0x48 ADPCM coefficients (16 s16), +0x58 mix ID, +0x5c splitter ID,
// +0x60 four wave buffers of 0x38 {+0 address, +8 size, +0x10 start sample, +0x14 end sample, +0x18 loop, +0x19 end of stream, +0x1a sent to the service, +0x20 ADPCM context address
// {predictor and scale, history 0, history 1}, +0x28 its size}, +0x140 six channel resource IDs, +0x159 wave buffers to flush. Answer: +0 played samples (u64), +8 wave buffers consumed (u32)
typedef struct {
    uint8_t p[V_IN];
    int inuse, state, valid[4], idx, have, dpos;
    uint32_t consumed; uint64_t played;
    int32_t pos; double frac;
    int16_t h1, h2;
    float cur[6];
    uint8_t bq_raw[24];
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    vDSP_biquad_Setup bq_setup;
    int bq_nsec;
    float bq_delay[6][6];
#else
    float bq_state[6][2][4];
#endif
} sv_voice;
typedef struct {
    pthread_mutex_t mu;
    uint8_t param[PARAM];
    int rate, samples, nmixbuf;
    sv_voice *voice; int nvoice;
    uint8_t *cr, *fx, *mix, *sink; int ncr, nfx, nmix, nsink;
    float *mb;                               // nmix × 24 × samples
    _Alignas(16) float vbuf[6][FRAME_MAX];   // voice render scratch (used under r->mu)
    int started; uint32_t time_limit;
    uint32_t ev_r, ev_w;
    _Atomic int open; void *thread; void *pcmout;
    _Atomic uint64_t frames, loud;
    unsigned red;                            // one-time red lines (bits)
    double up_pos; float up_last[2];         // the output's resampling to 48 kHz
    float up_last_sink[8];                   // 8-channel sink resampling state (FL, FR, C, LFE, BL, BR, L_fold, R_fold)
    int16_t frame[FRAME_MAX * 2];
    int16_t frame_sink[FRAME_MAX * 8];
    int16_t pcm[NBUF][FRAME_MAX * 3 * 8]; aout_buf bufs[NBUF];
} sv_rnd;

static int16_t rd16s(const uint8_t *p) { int16_t v; memcpy(&v, p, 2); return v; }
static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static float rdf(const uint8_t *p) { float v; memcpy(&v, p, 4); return v; }
static void wr32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void wr64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }
static void sv_red(sv_rnd *r, unsigned bit, const char *what, int n) { if (!(r->red & 1u << bit)) { r->red |= 1u << bit; LOG("[RED] audren:u: %s (%d)", what, n); } }

// ---------- voices ----------
static const uint8_t *wb_of(const sv_voice *v, int k) { return v->p + 0x60 + k * 0x38; }
static void adpcm_ctx(sv_voice *v, const uint8_t *wb) {   // the wave buffer's context, when it has one: the history at its start (and at its loop)
    const uint8_t *ctx = (const uint8_t *)(uintptr_t)rd64(wb + 0x20);
    if (ctx && rd64(wb + 0x28) >= 6) { int16_t h[2]; memcpy(h, ctx + 2, 4); v->h1 = h[0]; v->h2 = h[1]; }
}
static float adpcm_next(sv_voice *v, const uint8_t *buf, uint64_t size) {   // the sample at dpos, then dpos + 1
    if (v->dpos < 0) v->dpos = 0;
    const int16_t *co = (const int16_t *)(uintptr_t)rd64(v->p + 0x48);
    size_t frame = (size_t)v->dpos / 14, sub = (size_t)v->dpos % 14;
    v->dpos++;
    if (!buf || !co || frame * 8 + 1 + sub / 2 >= size) return 0;
    uint8_t hdr = buf[frame * 8], b = buf[frame * 8 + 1 + sub / 2];
    int pred = hdr >> 4 & 7, nib = sub & 1 ? b & 15 : b >> 4, scale = hdr & 15;
    if (scale > 12) scale = 12;
    if (nib >= 8) nib -= 16;
    int64_t s = ((int64_t)nib * (2048LL << scale) + 1024 + (int64_t)co[pred * 2] * v->h1 + (int64_t)co[pred * 2 + 1] * v->h2) >> 11;
    s = s > 32767 ? 32767 : s < -32768 ? -32768 : s;
    v->h2 = v->h1; v->h1 = (int16_t)s;
    return (float)s;
}
// The current sample frame (v->cur) at v->pos of the wave buffer at v->idx
static void sv_decode(sv_rnd *r, sv_voice *v) {
    const uint8_t *wb = wb_of(v, v->idx), *buf = (const uint8_t *)(uintptr_t)rd64(wb);
    uint64_t size = rd64(wb + 8);
    int fmt = v->p[0xb], nch = (int)rd32(v->p + 0x18);
    if (v->pos < 0) v->pos = 0;
    if (nch < 1 || nch > 6) return;
    if (fmt == 6) {
        if (v->dpos < 0) v->dpos = 0;
        if (!buf) { v->cur[0] = 0; v->dpos = v->pos + 1; return; }
        while (v->dpos <= v->pos) v->cur[0] = adpcm_next(v, buf, size);
        return;
    }
    uint64_t bytes = fmt == 1 ? 1 : 2, off = (uint64_t)v->pos * (uint64_t)nch * bytes;
    for (int c = 0; c < nch; c++) {
        if (!buf || off > size || (uint64_t)(c + 1) * bytes > size - off) { v->cur[c] = 0; continue; }
        if (fmt == 1) v->cur[c] = (float)((const int8_t *)buf)[off + (uint64_t)c] * 256.f;
        else { int16_t s16; memcpy(&s16, buf + off + (uint64_t)c * 2, 2); v->cur[c] = (float)s16; }
    }
    (void)r;
}
static void sv_consume(sv_voice *v) { v->valid[v->idx] = 0; v->consumed++; v->idx = (v->idx + 1) & 3; v->have = 0; }
// Start the wave buffer at v->idx: its first sample. 0 when there is none to play
static int sv_begin(sv_rnd *r, sv_voice *v) {
    for (int tries = 0; tries < 4; tries++) {
        if (!v->valid[v->idx]) return 0;
        const uint8_t *wb = wb_of(v, v->idx);
        int32_t start = (int32_t)rd32(wb + 0x10), end = (int32_t)rd32(wb + 0x14);
        if (!rd64(wb) || start < 0 || end <= start) { sv_consume(v); continue; }   // an empty wave buffer is consumed at once
        v->pos = start; v->frac = 0;
        if (v->p[0xb] == 6) { adpcm_ctx(v, wb); v->dpos = start / 14 * 14; }
        v->have = 1; sv_decode(r, v);
        return 1;
    }
    return 0;
}
// One sample on: the wave buffer's end loops it or consumes it (an end of stream restarts the played count) and starts the next. 0 when the voice runs out
static int sv_step(sv_rnd *r, sv_voice *v) {
    const uint8_t *wb = wb_of(v, v->idx);
    int32_t st = (int32_t)rd32(wb + 0x10), en = (int32_t)rd32(wb + 0x14);
    v->pos++; v->played++;
    if (v->pos >= en) {
        if (wb[0x18] && rd64(wb) && st >= 0 && en > st) { v->pos = st; if (v->p[0xb] == 6) { adpcm_ctx(v, wb); v->dpos = v->pos / 14 * 14; } }
        else { int eos = wb[0x19]; sv_consume(v); if (eos) v->played = 0; return sv_begin(r, v); }
    }
    sv_decode(r, v);
    return 1;
}
static float *mb_of(sv_rnd *r, int mix, int buf) { return r->mb + ((size_t)mix * MIXBUF + (size_t)buf) * (size_t)r->samples; }
static int mix_index(sv_rnd *r, uint32_t id) {
    if (id == UNUSED_MIX) return -1;
    if (r->nmix > 0 && id < (uint32_t)r->nmix && rd32(r->mix + (size_t)id * MIX_IN + 0x10) == id) return (int)id;
    for (int i = 0; i < r->nmix; i++) if (rd32(r->mix + (size_t)i * MIX_IN + 0x10) == id) return i;
    return -1;
}
static inline void sv_voice_mix_add(float *o, const float *src, float g, int S) {
    if (S <= 0) return;
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    vDSP_vsma(src, 1, &g, o, 1, o, 1, (vDSP_Length)S);
#else
    int s = 0;
#if defined(__aarch64__)
    for (; s + 8 <= S; s += 8) {
        vst1q_f32(o + s, vfmaq_n_f32(vld1q_f32(o + s), vld1q_f32(src + s), g));
        vst1q_f32(o + s + 4, vfmaq_n_f32(vld1q_f32(o + s + 4), vld1q_f32(src + s + 4), g));
    }
    for (; s + 4 <= S; s += 4)
        vst1q_f32(o + s, vfmaq_n_f32(vld1q_f32(o + s), vld1q_f32(src + s), g));
#endif
    for (; s < S; s++) o[s] += src[s] * g;
#endif
}
static inline void sv_voice_mix_add_ramp(float *o, const float *src, float g0, float g1, int S) {
    if (S <= 0) return;
    if (g1 == g0) { sv_voice_mix_add(o, src, g0, S); return; }
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    float ramp[FRAME_MAX];
    float step = (g1 - g0) / (float)S;
    int off = 0;
    while (off < S) {
        int chunk = S - off;
        if (chunk > FRAME_MAX) chunk = FRAME_MAX;
        float start = g0 + step * (float)off;
        vDSP_vramp(&start, &step, ramp, 1, (vDSP_Length)chunk);
        vDSP_vma(src + off, 1, ramp, 1, o + off, 1, o + off, 1, (vDSP_Length)chunk);
        off += chunk;
    }
#else
    float step = (g1 - g0) / (float)S;
    for (int s = 0; s < S; s++) o[s] += src[s] * (g0 + step * (float)s);
#endif
}
static void sv_voice_bq_reset_state(sv_voice *v) {
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    memset(v->bq_delay, 0, sizeof v->bq_delay);
#else
    memset(v->bq_state, 0, sizeof v->bq_state);
#endif
}
static void sv_voice_bq_destroy(sv_voice *v) {
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    if (v->bq_setup) { vDSP_biquad_DestroySetup(v->bq_setup); v->bq_setup = NULL; }
    v->bq_nsec = 0;
#endif
    sv_voice_bq_reset_state(v);
    memset(v->bq_raw, 0, sizeof v->bq_raw);
}
static inline int sv_biquad_stage_active(const uint8_t *bp) {
    if (!bp[0]) return 0;
    int16_t b0 = rd16s(bp + 2), b1 = rd16s(bp + 4), b2 = rd16s(bp + 6);
    int16_t a1 = rd16s(bp + 8), a2 = rd16s(bp + 10);
    if (b0 == 16384 && b1 == 0 && b2 == 0 && a1 == 0 && a2 == 0) return 0;
    return 1;
}
// Switch REV2+ per-voice 2-stage biquad IIR filter (V_IN + 0x24 / + 0x30):
//   BiquadFilterParameter (12 B): +0x00 enable (u8), +0x02 b0, +0x04 b1, +0x06 b2, +0x08 a1, +0x0a a2 (s16 Q14)
//   y[n] = b0*x[n] + b1*x[n-1] + b2*x[n-2] + a1*y[n-1] + a2*y[n-2]
//   (vDSP_biquad uses -a1*y[n-1] - a2*y[n-2], so a1 and a2 are negated when creating vDSP_biquad_Setup).
static void sv_voice_apply_biquad(sv_voice *v, float vbuf[6][FRAME_MAX], int nch, const uint8_t ch_used[6], int count) {
    if (count <= 0) return;
    const uint8_t *bp0 = v->p + 0x24, *bp1 = v->p + 0x30;
    int act0 = sv_biquad_stage_active(bp0), act1 = sv_biquad_stage_active(bp1);
    if (!act0 && !act1) {
        if (v->bq_raw[0] || v->bq_raw[12]) {
            sv_voice_bq_reset_state(v);
            memcpy(v->bq_raw, bp0, 24);
        }
        return;
    }
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    if (!v->bq_setup || memcmp(v->bq_raw, bp0, 24) != 0) {
        int m = 0;
        double co[10];
        int prev_act0 = sv_biquad_stage_active(v->bq_raw);
        int prev_act1 = sv_biquad_stage_active(v->bq_raw + 12);
        for (int st = 0; st < 2; st++) {
            if (!(st == 0 ? act0 : act1)) continue;
            const uint8_t *bp = st == 0 ? bp0 : bp1;
            co[5 * m + 0] = (double)rd16s(bp + 2) * (1.0 / 16384.0);
            co[5 * m + 1] = (double)rd16s(bp + 4) * (1.0 / 16384.0);
            co[5 * m + 2] = (double)rd16s(bp + 6) * (1.0 / 16384.0);
            co[5 * m + 3] = -(double)rd16s(bp + 8) * (1.0 / 16384.0);
            co[5 * m + 4] = -(double)rd16s(bp + 10) * (1.0 / 16384.0);
            m++;
        }
        if (v->bq_nsec != m || (!prev_act0 && act0) || (!prev_act1 && act1)) sv_voice_bq_reset_state(v);
        if (v->bq_setup) vDSP_biquad_DestroySetup(v->bq_setup);
        v->bq_setup = vDSP_biquad_CreateSetup(co, (vDSP_Length)m);
        v->bq_nsec = m;
        memcpy(v->bq_raw, bp0, 24);
    }
    if (v->bq_setup) {
        int dlen = 2 * v->bq_nsec + 2;
        for (int c = 0; c < nch; c++) {
            if (!ch_used[c]) continue;
            vDSP_biquad(v->bq_setup, v->bq_delay[c], vbuf[c], 1, vbuf[c], 1, (vDSP_Length)count);
            int bad = 0;
            for (int d = 0; d < dlen; d++) if (!isfinite(v->bq_delay[c][d])) { bad = 1; break; }
            if (bad) {
                memset(v->bq_delay[c], 0, sizeof v->bq_delay[c]);
                for (int s = 0; s < count; s++) if (!isfinite(vbuf[c][s])) vbuf[c][s] = 0.0f;
            }
        }
    }
#else
    for (int st = 0; st < 2; st++) {
        int act = st == 0 ? act0 : act1;
        int prev_act = sv_biquad_stage_active(v->bq_raw + st * 12);
        if (!act) {
            if (prev_act) for (int c = 0; c < 6; c++) memset(v->bq_state[c][st], 0, sizeof v->bq_state[c][st]);
            continue;
        }
        if (!prev_act) for (int c = 0; c < 6; c++) memset(v->bq_state[c][st], 0, sizeof v->bq_state[c][st]);
        const uint8_t *bp = st == 0 ? bp0 : bp1;
        float b0 = (float)rd16s(bp + 2) * (1.0f / 16384.0f);
        float b1 = (float)rd16s(bp + 4) * (1.0f / 16384.0f);
        float b2 = (float)rd16s(bp + 6) * (1.0f / 16384.0f);
        float a1 = (float)rd16s(bp + 8) * (1.0f / 16384.0f);
        float a2 = (float)rd16s(bp + 10) * (1.0f / 16384.0f);
        for (int c = 0; c < nch; c++) {
            if (!ch_used[c]) continue;
            float *stp = v->bq_state[c][st];
            float x1 = stp[0], x2 = stp[1], y1 = stp[2], y2 = stp[3];
            float *buf = vbuf[c];
            for (int s = 0; s < count; s++) {
                float x = buf[s];
                float y = b0 * x + b1 * x1 + b2 * x2 + a1 * y1 + a2 * y2;
                x2 = x1; x1 = x; y2 = y1; y1 = y;
                buf[s] = y;
            }
            if (!isfinite(x1) || !isfinite(x2) || !isfinite(y1) || !isfinite(y2)) {
                stp[0] = stp[1] = stp[2] = stp[3] = 0.0f;
                for (int s = 0; s < count; s++) if (!isfinite(buf[s])) buf[s] = 0.0f;
            } else {
                stp[0] = x1; stp[1] = x2; stp[2] = y1; stp[3] = y2;
            }
        }
    }
    memcpy(v->bq_raw, bp0, 24);
#endif
}
static void sv_voice_render(sv_rnd *r, sv_voice *v) {
    if (!v->inuse || v->state != 0) return;
    int fmt = v->p[0xb], nch = (int)rd32(v->p + 0x18);
    if (fmt != 1 && fmt != 2 && fmt != 6) { sv_red(r, 0, "a voice sample format other than PCM8, PCM16 and ADPCM is silent", fmt); return; }
    if (nch < 1 || nch > 6 || (fmt == 6 && nch != 1)) { sv_red(r, 1, "a voice channel count the renderer does not take is silent", nch); return; }
    if (rd32(v->p + 0x5c) != 0xffffffffu) sv_red(r, 2, "a voice sends to a splitter, which the host does not follow", (int)rd32(v->p + 0x5c));
    int m = mix_index(r, rd32(v->p + 0x58));
    if (m < 0) return;
    int dn = (int)rd32(r->mix + (size_t)m * MIX_IN + 8); if (dn < 0) dn = 0; if (dn > MIXBUF) dn = MIXBUF;
    float vol = rdf(v->p + 0x20), pitch = rdf(v->p + 0x1c);
    struct { uint8_t c, j; float g; } sends[6 * MIXBUF];
    uint8_t ch_used[6] = {0};
    int nsends = 0;
    for (int c = 0; c < nch; c++) {
        uint32_t id = rd32(v->p + 0x140 + 4 * c);
        const uint8_t *cr = (r->cr && r->ncr > 0 && id < (uint32_t)r->ncr) ? r->cr + (size_t)id * CR_IN : NULL;
        if (!cr || !cr[0x64]) continue;
        for (int j = 0; j < dn; j++) {
            float gj = rdf(cr + 4 + 4 * j) * vol;
            if (gj != 0.0f) {
                sends[nsends].c = (uint8_t)c;
                sends[nsends].j = (uint8_t)j;
                sends[nsends].g = gj;
                nsends++;
                ch_used[c] = 1;
            }
        }
    }
    double step = (double)rd32(v->p + 0xc) * pitch / r->rate;
    if (!(step > 0)) return;
    if (step > 16) step = 16;
    if (!v->have && !sv_begin(r, v)) return;
    int S = r->samples;
    if (nsends == 0) {
        if (fmt == 1 || fmt == 2) {
            if (step == 1.0 && v->frac == 0.0) {
                int64_t adv = S;
                while (adv > 0) {
                    const uint8_t *wb = wb_of(v, v->idx);
                    int32_t st = (int32_t)rd32(wb + 0x10), en = (int32_t)rd32(wb + 0x14);
                    int32_t rem = en - v->pos;
                    if (rem <= 0) rem = 1;
                    if (adv < rem) {
                        v->pos += (int32_t)adv;
                        v->played += (uint64_t)adv;
                        sv_decode(r, v);
                        return;
                    }
                    adv -= rem;
                    v->played += (uint64_t)rem;
                    if (wb[0x18] && rd64(wb) && st >= 0 && en > st) {
                        v->pos = st;
                        if (adv == 0) { sv_decode(r, v); return; }
                    } else {
                        int eos = wb[0x19];
                        sv_consume(v);
                        if (eos) v->played = 0;
                        if (!sv_begin(r, v)) return;
                    }
                }
                return;
            }
            for (int s = 0; s < S; s++) {
                for (v->frac += step; v->frac >= 1; v->frac -= 1) {
                    const uint8_t *wb = wb_of(v, v->idx);
                    int32_t st = (int32_t)rd32(wb + 0x10), en = (int32_t)rd32(wb + 0x14);
                    v->pos++; v->played++;
                    if (v->pos >= en) {
                        if (wb[0x18] && rd64(wb) && st >= 0 && en > st) v->pos = st;
                        else { int eos = wb[0x19]; sv_consume(v); if (eos) v->played = 0; if (!sv_begin(r, v)) return; }
                    }
                }
            }
            if (v->have) sv_decode(r, v);
            return;
        }
        for (int s = 0; s < S; s++) {
            for (v->frac += step; v->frac >= 1; v->frac -= 1) if (!sv_step(r, v)) return;
        }
        return;
    }
    int count = 0;
    if ((fmt == 1 || fmt == 2) && step == 1.0 && v->frac == 0.0) {
        int s = 0;
        while (s < S) {
            const uint8_t *wb = wb_of(v, v->idx);
            const uint8_t *buf = (const uint8_t *)(uintptr_t)rd64(wb);
            uint64_t size = rd64(wb + 8);
            int32_t en = (int32_t)rd32(wb + 0x14);
            uint64_t bytes = fmt == 1 ? 1u : 2u;
            uint64_t frame_bytes = (uint64_t)nch * bytes;
            uint64_t max_frames = (buf && frame_bytes) ? (size / frame_bytes) : 0u;
            int run = 0;
            if (v->pos >= 0 && v->pos < en && (uint64_t)v->pos < max_frames && (fmt == 1 || (((uintptr_t)buf) & 1u) == 0u)) {
                int rem_f = S - s;
                int32_t rem_wb = en - v->pos;
                uint64_t rem_buf = max_frames - (uint64_t)v->pos;
                run = rem_f;
                if ((uint64_t)rem_wb < (uint64_t)run) run = (int)rem_wb;
                if (rem_buf < (uint64_t)run) run = (int)rem_buf;
            }
            if (run > 0) {
                size_t base_elem = (size_t)v->pos * (size_t)nch;
                for (int c = 0; c < nch; c++) {
                    if (!ch_used[c]) continue;
                    float *dst = r->vbuf[c] + s;
#if defined(__APPLE__) && defined(DM_ACCELERATE)
                    if (fmt == 2) {
                        vDSP_vflt16((const void *)((const int16_t *)buf + base_elem + (size_t)c), (vDSP_Stride)nch, dst, 1, (vDSP_Length)run);
                    } else {
                        const float sc = 256.0f;
                        vDSP_vflt8((const void *)(buf + base_elem + (size_t)c), (vDSP_Stride)nch, dst, 1, (vDSP_Length)run);
                        vDSP_vsmul(dst, 1, &sc, dst, 1, (vDSP_Length)run);
                    }
#else
                    if (fmt == 2) {
                        const int16_t *p16 = (const int16_t *)buf + base_elem + (size_t)c;
                        for (int i = 0; i < run; i++) dst[i] = (float)p16[(size_t)i * (size_t)nch];
                    } else {
                        const int8_t *p8 = (const int8_t *)buf + base_elem + (size_t)c;
                        for (int i = 0; i < run; i++) dst[i] = (float)p8[(size_t)i * (size_t)nch] * 256.0f;
                    }
#endif
                }
                s += run;
                count = s;
                v->pos += run - 1;
                v->played += (uint64_t)(run - 1);
                if (!sv_step(r, v)) goto mix_voice;
            } else {
                for (int c = 0; c < nch; c++) if (ch_used[c]) r->vbuf[c][s] = v->cur[c];
                s++;
                count = s;
                if (!sv_step(r, v)) goto mix_voice;
            }
        }
    } else {
        for (int s = 0; s < S; s++) {
            for (int c = 0; c < nch; c++) if (ch_used[c]) r->vbuf[c][s] = v->cur[c];
            count = s + 1;
            for (v->frac += step; v->frac >= 1; v->frac -= 1) if (!sv_step(r, v)) goto mix_voice;
        }
    }
mix_voice:
    if (count > 0) sv_voice_apply_biquad(v, r->vbuf, nch, ch_used, count);
    for (int k = 0; k < nsends; k++)
        sv_voice_mix_add(mb_of(r, m, sends[k].j), r->vbuf[sends[k].c], sends[k].g, count);
}

// ---------- effects, mixes, sink ----------
static inline void sv_mix_add(float *o, const float *src, float g, int S) {
#pragma STDC FP_CONTRACT OFF
    if (S <= 0) return;
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    // 0-ULP strict non-FMA and in-place (o == src) safe: separate vDSP_vsmul -> vDSP_vadd (no fused multiply-add).
    float tmp[FRAME_MAX];
    int off = 0;
    while (off < S) {
        int chunk = S - off;
        if (chunk > FRAME_MAX) chunk = FRAME_MAX;
        vDSP_vsmul(src + off, 1, &g, tmp, 1, (vDSP_Length)chunk);
        vDSP_vadd(o + off, 1, tmp, 1, o + off, 1, (vDSP_Length)chunk);
        off += chunk;
    }
#else
    int s = 0;
#if defined(__aarch64__)
    const float32x4_t vg = vdupq_n_f32(g);
    for (; s + 8 <= S; s += 8) {
        float32x4_t o0 = vld1q_f32(o + s), s0 = vld1q_f32(src + s);
        float32x4_t o1 = vld1q_f32(o + s + 4), s1 = vld1q_f32(src + s + 4);
        vst1q_f32(o + s, vaddq_f32(o0, vmulq_f32(s0, vg)));
        vst1q_f32(o + s + 4, vaddq_f32(o1, vmulq_f32(s1, vg)));
    }
    for (; s + 4 <= S; s += 4)
        vst1q_f32(o + s, vaddq_f32(vld1q_f32(o + s), vmulq_f32(vld1q_f32(src + s), vg)));
#endif
    for (; s < S; s++) o[s] += src[s] * g;
#endif
}
// The DSP side of an Aux buffer: its own read and write offsets at +0x40 / +0x44 of the info (the game's at +0 / +4: nn::audio::ReadAuxBuffer, sdk+0x1595bc), samples as int32
static void aux_write(uint8_t *info, int32_t *ring, uint32_t cap, const float *src, int n, uint32_t at, uint32_t advance) {
    uint32_t w = (rd32(info + 0x44) + at) % cap;
    int rem = n;
    while (rem > 0) {
        uint32_t avail = cap - w;
        int span = (uint32_t)rem < avail ? rem : (int)avail;
        int32_t *dst = ring + w;
        int i = 0;
#if defined(__aarch64__)
        const float32x4_t vhi = vdupq_n_f32(2147483520.f);
        const float32x4_t vlo = vdupq_n_f32(-2147483520.f);
        const int32x4_t vimax = vdupq_n_s32(INT32_MAX);
        const int32x4_t vimin = vdupq_n_s32(INT32_MIN);
        for (; i + 4 <= span; i += 4) {
            float32x4_t vx = vld1q_f32(src + i);
            int32x4_t vi = vcvtnq_s32_f32(vx);
            vi = vbslq_s32(vcgeq_f32(vx, vhi), vimax, vi);
            vi = vbslq_s32(vcleq_f32(vx, vlo), vimin, vi);
            vst1q_s32(dst + i, vi);
        }
#endif
        for (; i < span; i++) {
            float x = src[i];
            if (isnan(x)) x = 0.f;
            dst[i] = x >= 2147483520.f ? INT32_MAX : x <= -2147483520.f ? INT32_MIN : (int32_t)lrintf(x);
        }
        src += span;
        rem -= span;
        w += (uint32_t)span;
        if (w == cap) w = 0;
    }
    if (advance) wr32(info + 0x44, (rd32(info + 0x44) + advance) % cap);
}
static void aux_read(uint8_t *info, const int32_t *ring, uint32_t cap, float *dst, int n, uint32_t at, uint32_t advance) {
    uint32_t rpos = (rd32(info + 0x40) + at) % cap;
    int rem = n;
    while (rem > 0) {
        uint32_t avail = cap - rpos;
        int span = (uint32_t)rem < avail ? rem : (int)avail;
        const int32_t *src = ring + rpos;
#if defined(__APPLE__) && defined(DM_ACCELERATE)
        vDSP_vflt32((const void *)src, 1, dst, 1, (vDSP_Length)span);
#else
        int i = 0;
#if defined(__aarch64__)
        for (; i + 4 <= span; i += 4)
            vst1q_f32(dst + i, vcvtq_f32_s32(vld1q_s32(src + i)));
#endif
        for (; i < span; i++) dst[i] = (float)src[i];
#endif
        dst += span;
        rem -= span;
        rpos += (uint32_t)span;
        if (rpos == cap) rpos = 0;
    }
    if (advance) wr32(info + 0x40, (rd32(info + 0x40) + advance) % cap);
}
static void sv_effects(sv_rnd *r, int m, uint32_t id) {
    int order[64], n = 0;
    for (int i = 0; i < r->nfx && n < 64; i++) { const uint8_t *e = r->fx + (size_t)i * FX_IN; if (e[0] && rd32(e + 4) == id) order[n++] = i; }
    for (int a = 1; a < n; a++) for (int b = a; b > 0 && rd32(r->fx + (size_t)order[b] * FX_IN + 0x18) < rd32(r->fx + (size_t)order[b - 1] * FX_IN + 0x18); b--) { int t = order[b]; order[b] = order[b - 1]; order[b - 1] = t; }
    int nb = (int)rd32(r->mix + (size_t)m * MIX_IN + 8), S = r->samples;
    if (nb < 0) nb = 0;
    if (nb > MIXBUF) nb = MIXBUF;
    for (int k = 0; k < n; k++) {
        const uint8_t *e = r->fx + (size_t)order[k] * FX_IN, *d = e + 0x20;
        int type = e[0], on = e[2];
        if (type == 2) {   // Aux: the mix's input buffers to the send ring, the return ring to the output buffers, one channel's frame after another
            uint32_t nch = rd32(d + 0x30), cap = rd32(d + 0x38);
            uint8_t *si = (uint8_t *)(uintptr_t)rd64(d + 0x40), *ri = (uint8_t *)(uintptr_t)rd64(d + 0x50);
            int32_t *sb = (int32_t *)(uintptr_t)rd64(d + 0x48), *rb = (int32_t *)(uintptr_t)rd64(d + 0x58);
            if (nch > MIXBUF || !cap || nch * (uint32_t)S > cap) { sv_red(r, 4, "an Aux effect whose ring does not hold a frame is skipped", (int)cap); continue; }
            for (uint32_t c = 0; c < nch; c++) {
                int in = d[c], out = d[0x18 + c];
                if (in >= nb || out >= nb) continue;
                uint32_t advance = c == nch - 1 ? nch * (uint32_t)S : 0;
                if (on && si && sb) aux_write(si, sb, cap, mb_of(r, m, in), S, c * (uint32_t)S, advance);
                if (on && ri && rb) aux_read(ri, rb, cap, mb_of(r, m, out), S, c * (uint32_t)S, advance);
                else if (in != out) memcpy(mb_of(r, m, out), mb_of(r, m, in), sizeof(float) * (size_t)S);
            }
        } else if (type == 1) {   // buffer mixer: out[k] += in[k] × volume[k]
            if (!on) continue;
            uint32_t cnt = rd32(d + 0x90); if (cnt > MIXBUF) cnt = MIXBUF;
            for (uint32_t c = 0; c < cnt; c++) {
                int in = d[c], out = d[0x18 + c]; float g = rdf(d + 0x30 + 4 * c);
                if (in >= nb || out >= nb) continue;
                float *o = mb_of(r, m, out); const float *i0 = mb_of(r, m, in);
                if (in != out) sv_voice_mix_add(o, i0, g, S);
                else sv_mix_add(o, i0, g, S);
            }
        } else if (type >= 3 && type <= 6) {   // delay, reverb, I3DL2 reverb, biquad: the dry signal
            if (!on) continue;
            sv_red(r, 5 + type, "a delay / reverb / I3DL2 reverb / biquad effect passes the dry signal only (type)", type);
            int nc = type == 6 ? 0 : d[0xe] | d[0xf] << 8;
            for (int c = 0; c < nc && c < 6; c++) { int in = d[c], out = d[6 + c]; if (in < nb && out < nb && in != out) memcpy(mb_of(r, m, out), mb_of(r, m, in), sizeof(float) * (size_t)S); }
        }
    }
}
// One frame: voices into their mixes, sub mixes deepest first, the final mix through the device sink. dst: stereo, r->samples frames. A sink's parameter: +0 type (1 device,
// 2 circular buffer), +1 in use, +4 node ID, the device's from +0x20 (SinkManager::UpdateSinkInParameter, sdk+0x15d6e0): its name, +0x120 input count, +0x124 six input buffers,
// +0x12b down-mix parameters set, +0x12c the four (front, centre, LFE, back)
static int sv_render_mixes(sv_rnd *r) {
    int S = r->samples;
    if (!r->mb || r->nmix <= 0) return -1;
    memset(r->mb, 0, sizeof(float) * (size_t)r->nmix * MIXBUF * (size_t)S);
    for (int i = 0; i < r->nvoice; i++) sv_voice_render(r, &r->voice[i]);
    int depth[64] = {0}, maxd = 0, fin = -1;
    for (int i = 0; i < r->nmix && i < 64; i++) {
        const uint8_t *m = r->mix + (size_t)i * MIX_IN;
        if (!m[0xc]) { depth[i] = -1; continue; }
        if (rd32(m + 0x10) == 0) { fin = i; continue; }
        int d = 0, k = i;
        while (d < 64 && k >= 0 && rd32(r->mix + (size_t)k * MIX_IN + 0x10) != 0) { k = mix_index(r, rd32(r->mix + (size_t)k * MIX_IN + 0x924)); d++; }
        depth[i] = k >= 0 && d < 64 ? d : -1;
        if (depth[i] > maxd) maxd = depth[i];
        if (rd32(m + 0x928) != 0xffffffffu) sv_red(r, 12, "a sub mix sends to a splitter, which the host does not follow", (int)rd32(m + 0x928));
    }
    for (int d = maxd; d >= 1; d--)
        for (int i = 0; i < r->nmix && i < 64; i++) {
            if (depth[i] != d) continue;
            const uint8_t *m = r->mix + (size_t)i * MIX_IN;
            sv_effects(r, i, rd32(m + 0x10));
            int t = mix_index(r, rd32(m + 0x924)); if (t < 0) continue;
            int nb = (int)rd32(m + 8), tb = (int)rd32(r->mix + (size_t)t * MIX_IN + 8); float vol = rdf(m);
            if (nb < 0) nb = 0;
            if (nb > MIXBUF) nb = MIXBUF;
            if (tb < 0) tb = 0;
            if (tb > MIXBUF) tb = MIXBUF;
            for (int a = 0; a < nb; a++) for (int b = 0; b < tb; b++) {
                float g = vol * rdf(m + 0x24 + 4 * (a * MIXBUF + b)); if (g == 0) continue;
                const float *src = mb_of(r, i, a); float *o = mb_of(r, t, b);
                sv_voice_mix_add(o, src, g, S);
            }
        }
    if (fin < 0) return -1;
    sv_effects(r, fin, 0);
    return fin;
}

static inline int16_t sv_clamp_s16(float v) {
    if (isnan(v)) v = 0.f;
    float c = v > 32767.f ? 32767.f : v < -32768.f ? -32768.f : v;
    return (int16_t)lrintf(c);
}

#if defined(__aarch64__)
// 8-lane NEON float32 -> int16 clamp + round-to-nearest-even (0-LSB bit-exact with sv_clamp_s16).
static inline int16x8_t sv_clamp_f32x8_s16(float32x4_t v0, float32x4_t v1) {
    const float32x4_t vzero = vdupq_n_f32(0.f);
    const float32x4_t vmin  = vdupq_n_f32(-32768.f);
    const float32x4_t vmax  = vdupq_n_f32(32767.f);
    v0 = vbslq_f32(vceqq_f32(v0, v0), v0, vzero);
    v1 = vbslq_f32(vceqq_f32(v1, v1), v1, vzero);
    v0 = vminq_f32(vmaxq_f32(v0, vmin), vmax);
    v1 = vminq_f32(vmaxq_f32(v1, vmin), vmax);
    return vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(v0)), vcvtnq_s32_f32(v1));
}
static inline void sv_enable_ftz(void) {
    uint64_t fpcr = 0;
    __asm__ volatile("mrs %0, fpcr" : "=r"(fpcr));
    const uint64_t fz = (1ULL << 24) | (1ULL << 19); // FPCR.FZ | FPCR.FZ16
    if ((fpcr & fz) != fz) {
        fpcr |= fz;
        __asm__ volatile("msr fpcr, %0" : : "r"(fpcr));
    }
}
#endif

static void sv_render(sv_rnd *r, int16_t *dst) {
#pragma STDC FP_CONTRACT OFF
    int S = r->samples;
    memset(dst, 0, sizeof(int16_t) * 2 * (size_t)S);
    int fin = sv_render_mixes(r);
    if (fin < 0) return;
    float fv = rdf(r->mix + (size_t)fin * MIX_IN); int fb = (int)rd32(r->mix + (size_t)fin * MIX_IN + 8);
    if (fb < 0) fb = 0;
    if (fb > MIXBUF) fb = MIXBUF;
    for (int k = 0; k < r->nsink; k++) {
        const uint8_t *sk = r->sink + (size_t)k * SINK_IN;
        if (!sk[1]) continue;
        if (sk[0] != 1) { sv_red(r, 13, "a circular buffer sink is not filled", sk[0]); continue; }
        int n = (int)rd32(sk + 0x120);
        if (n < 1 || n > 6) continue;
        const float *chp[6] = {NULL, NULL, NULL, NULL, NULL, NULL};
        for (int c = 0; c < n; c++) chp[c] = sk[0x124 + c] < fb ? mb_of(r, fin, sk[0x124 + c]) : NULL;
        float co[4] = {1.f, 0.707f, 0.251f, 0.707f};   // front, centre, LFE, back
        if (sk[0x12b]) for (int c = 0; c < 4; c++) co[c] = rdf(sk + 0x12c + 4 * c);
        int s = 0;
#if defined(__aarch64__)
        const float32x4_t vfv = vdupq_n_f32(fv);
        const float32x4_t vzero = vdupq_n_f32(0.f);
        const float32x4_t vmin = vdupq_n_f32(-32768.f);
        const float32x4_t vmax = vdupq_n_f32(32767.f);
        const float32x4_t vc0 = vdupq_n_f32(co[0]), vc1 = vdupq_n_f32(co[1]), vc2 = vdupq_n_f32(co[2]), vc3 = vdupq_n_f32(co[3]);
        for (; s + 4 <= S; s += 4) {
            float32x4_t vL, vR;
            if (n == 1) {
                vL = chp[0] ? vmulq_f32(vld1q_f32(chp[0] + s), vfv) : vzero;
                vR = vL;
            } else if (n < 6) {
                vL = chp[0] ? vmulq_f32(vld1q_f32(chp[0] + s), vfv) : vzero;
                vR = chp[1] ? vmulq_f32(vld1q_f32(chp[1] + s), vfv) : vzero;
            } else {
                float32x4_t c0 = chp[0] ? vmulq_f32(vld1q_f32(chp[0] + s), vfv) : vzero;
                float32x4_t c1 = chp[1] ? vmulq_f32(vld1q_f32(chp[1] + s), vfv) : vzero;
                float32x4_t c2 = chp[2] ? vmulq_f32(vld1q_f32(chp[2] + s), vfv) : vzero;
                float32x4_t c3 = chp[3] ? vmulq_f32(vld1q_f32(chp[3] + s), vfv) : vzero;
                float32x4_t c4 = chp[4] ? vmulq_f32(vld1q_f32(chp[4] + s), vfv) : vzero;
                float32x4_t c5 = chp[5] ? vmulq_f32(vld1q_f32(chp[5] + s), vfv) : vzero;
                float32x4_t mid2 = vmulq_f32(c2, vc1);
                float32x4_t mid3 = vmulq_f32(c3, vc2);
                vL = vaddq_f32(vaddq_f32(vaddq_f32(vmulq_f32(c0, vc0), mid2), mid3), vmulq_f32(c4, vc3));
                vR = vaddq_f32(vaddq_f32(vaddq_f32(vmulq_f32(c1, vc0), mid2), mid3), vmulq_f32(c5, vc3));
            }
            vL = vbslq_f32(vceqq_f32(vL, vL), vL, vzero);
            vR = vbslq_f32(vceqq_f32(vR, vR), vR, vzero);
            vL = vminq_f32(vmaxq_f32(vL, vmin), vmax);
            vR = vminq_f32(vmaxq_f32(vR, vmin), vmax);
            int16x4x2_t pair;
            pair.val[0] = vqmovn_s32(vcvtnq_s32_f32(vL));
            pair.val[1] = vqmovn_s32(vcvtnq_s32_f32(vR));
            vst2_s16(dst + 2 * s, pair);
        }
#endif
        for (; s < S; s++) {
            float ch[6] = {0};
            for (int c = 0; c < n; c++) if (chp[c]) ch[c] = chp[c][s] * fv;
            float L, R;
            if (n == 1) L = R = ch[0];
            else if (n < 6) { L = ch[0]; R = ch[1]; }
            else { L = ch[0] * co[0] + ch[2] * co[1] + ch[3] * co[2] + ch[4] * co[3]; R = ch[1] * co[0] + ch[2] * co[1] + ch[3] * co[2] + ch[5] * co[3]; }
            if (isnan(L)) L = 0.f;
            if (isnan(R)) R = 0.f;
            float lc = L > 32767.f ? 32767.f : L < -32768.f ? -32768.f : L;
            float rc = R > 32767.f ? 32767.f : R < -32768.f ? -32768.f : R;
            dst[2 * s] = (int16_t)lrintf(lc);
            dst[2 * s + 1] = (int16_t)lrintf(rc);
        }
        break;   // the first device sink is the console's output
    }
}

// 8-channel DeviceSink render: writes discrete [FL, FR, C, LFE, BL, BR] plus the pre-clamped stereo fold [L_fold, R_fold]
// matching hle_audren.c (DM_AUDIO_SINK_CHANNELS == 8), enabling discrete 5.1 passthrough and Spatial Audio for SDK 1 audren:u games.
static void sv_render_sink(sv_rnd *r, int16_t *dst8) {
#pragma STDC FP_CONTRACT OFF
    int S = r->samples;
    memset(dst8, 0, sizeof(int16_t) * 8 * (size_t)S);
    int fin = sv_render_mixes(r);
    if (fin < 0) return;
    float fv = rdf(r->mix + (size_t)fin * MIX_IN); int fb = (int)rd32(r->mix + (size_t)fin * MIX_IN + 8);
    if (fb < 0) fb = 0;
    if (fb > MIXBUF) fb = MIXBUF;
    for (int k = 0; k < r->nsink; k++) {
        const uint8_t *sk = r->sink + (size_t)k * SINK_IN;
        if (!sk[1]) continue;
        if (sk[0] != 1) { sv_red(r, 13, "a circular buffer sink is not filled", sk[0]); continue; }
        int n = (int)rd32(sk + 0x120);
        if (n < 1 || n > 6) continue;
        const float *chp[6] = {NULL, NULL, NULL, NULL, NULL, NULL};
        for (int c = 0; c < n; c++) chp[c] = sk[0x124 + c] < fb ? mb_of(r, fin, sk[0x124 + c]) : NULL;
        float co[4] = {1.f, 0.707f, 0.251f, 0.707f};
        if (sk[0x12b]) for (int c = 0; c < 4; c++) co[c] = rdf(sk + 0x12c + 4 * c);
        int s = 0;
#if defined(__aarch64__)
        const float32x4_t vfv = vdupq_n_f32(fv);
        const float32x4_t vzero = vdupq_n_f32(0.f);
        const float32x4_t vc0 = vdupq_n_f32(co[0]), vc1 = vdupq_n_f32(co[1]), vc2 = vdupq_n_f32(co[2]), vc3 = vdupq_n_f32(co[3]);
        for (; s + 4 <= S; s += 4) {
            float32x4_t c0, c1, c2 = vzero, c3 = vzero, c4 = vzero, c5 = vzero, vL, vR;
            if (n == 1) {
                c0 = chp[0] ? vmulq_f32(vld1q_f32(chp[0] + s), vfv) : vzero;
                c1 = c0;
                vL = c0;
                vR = c0;
            } else if (n < 6) {
                c0 = chp[0] ? vmulq_f32(vld1q_f32(chp[0] + s), vfv) : vzero;
                c1 = chp[1] ? vmulq_f32(vld1q_f32(chp[1] + s), vfv) : vzero;
                if (n > 2 && chp[2]) c2 = vmulq_f32(vld1q_f32(chp[2] + s), vfv);
                if (n > 3 && chp[3]) c3 = vmulq_f32(vld1q_f32(chp[3] + s), vfv);
                if (n > 4 && chp[4]) c4 = vmulq_f32(vld1q_f32(chp[4] + s), vfv);
                vL = c0;
                vR = c1;
            } else {
                c0 = chp[0] ? vmulq_f32(vld1q_f32(chp[0] + s), vfv) : vzero;
                c1 = chp[1] ? vmulq_f32(vld1q_f32(chp[1] + s), vfv) : vzero;
                c2 = chp[2] ? vmulq_f32(vld1q_f32(chp[2] + s), vfv) : vzero;
                c3 = chp[3] ? vmulq_f32(vld1q_f32(chp[3] + s), vfv) : vzero;
                c4 = chp[4] ? vmulq_f32(vld1q_f32(chp[4] + s), vfv) : vzero;
                c5 = chp[5] ? vmulq_f32(vld1q_f32(chp[5] + s), vfv) : vzero;
                float32x4_t mid2 = vmulq_f32(c2, vc1);
                float32x4_t mid3 = vmulq_f32(c3, vc2);
                vL = vaddq_f32(vaddq_f32(vaddq_f32(vmulq_f32(c0, vc0), mid2), mid3), vmulq_f32(c4, vc3));
                vR = vaddq_f32(vaddq_f32(vaddq_f32(vmulq_f32(c1, vc0), mid2), mid3), vmulq_f32(c5, vc3));
            }
            int16x8_t p01 = sv_clamp_f32x8_s16(c0, c1);
            int16x8_t p23 = sv_clamp_f32x8_s16(c2, c3);
            int16x8_t p45 = sv_clamp_f32x8_s16(c4, c5);
            int16x8_t p67 = sv_clamp_f32x8_s16(vL, vR);
            int16x4_t s0 = vget_low_s16(p01), s1 = vget_high_s16(p01);
            int16x4_t s2 = vget_low_s16(p23), s3 = vget_high_s16(p23);
            int16x4_t s4 = vget_low_s16(p45), s5 = vget_high_s16(p45);
            int16x4_t s6 = vget_low_s16(p67), s7 = vget_high_s16(p67);
            uint32x4_t w01 = vreinterpretq_u32_s16(vcombine_s16(vzip1_s16(s0, s1), vzip2_s16(s0, s1)));
            uint32x4_t w23 = vreinterpretq_u32_s16(vcombine_s16(vzip1_s16(s2, s3), vzip2_s16(s2, s3)));
            uint32x4_t w45 = vreinterpretq_u32_s16(vcombine_s16(vzip1_s16(s4, s5), vzip2_s16(s4, s5)));
            uint32x4_t w67 = vreinterpretq_u32_s16(vcombine_s16(vzip1_s16(s6, s7), vzip2_s16(s6, s7)));
            uint64x2_t a01 = vreinterpretq_u64_u32(vzip1q_u32(w01, w23));
            uint64x2_t a23 = vreinterpretq_u64_u32(vzip2q_u32(w01, w23));
            uint64x2_t b01 = vreinterpretq_u64_u32(vzip1q_u32(w45, w67));
            uint64x2_t b23 = vreinterpretq_u64_u32(vzip2q_u32(w45, w67));
            vst1q_s16(dst8 + (size_t)(s + 0) * 8u, vreinterpretq_s16_u64(vzip1q_u64(a01, b01)));
            vst1q_s16(dst8 + (size_t)(s + 1) * 8u, vreinterpretq_s16_u64(vzip2q_u64(a01, b01)));
            vst1q_s16(dst8 + (size_t)(s + 2) * 8u, vreinterpretq_s16_u64(vzip1q_u64(a23, b23)));
            vst1q_s16(dst8 + (size_t)(s + 3) * 8u, vreinterpretq_s16_u64(vzip2q_u64(a23, b23)));
        }
#endif
        for (; s < S; s++) {
            float ch[6] = {0};
            for (int c = 0; c < n; c++) if (chp[c]) ch[c] = chp[c][s] * fv;
            float L, R;
            if (n == 1) { ch[1] = ch[0]; L = R = ch[0]; }
            else if (n < 6) { L = ch[0]; R = ch[1]; }
            else { L = ch[0] * co[0] + ch[2] * co[1] + ch[3] * co[2] + ch[4] * co[3]; R = ch[1] * co[0] + ch[2] * co[1] + ch[3] * co[2] + ch[5] * co[3]; }
            int16_t *o = dst8 + (size_t)s * 8u;
            for (int c = 0; c < 6; c++) o[c] = sv_clamp_s16(ch[c]);
            o[6] = sv_clamp_s16(L);
            o[7] = sv_clamp_s16(R);
        }
        break;
    }
}

// ---------- the update ----------
static int sv_grow(uint8_t **p, int *n, int want, size_t each) {
    if (want > *n) { uint8_t *q = realloc(*p, (size_t)want * each); if (!q) return 0; memset(q + (size_t)*n * each, 0, (size_t)(want - *n) * each); *p = q; }
    *n = want; return 1;
}
static Result sv_update(sv_rnd *r, const uint8_t *in, size_t in_len, uint8_t *out, size_t out_len) {
    if (!in || in_len < HDR) { LOG("[RED] audren:u: RequestUpdate without an update (%zu bytes)", in_len); return RES_FAIL; }
    uint32_t beh = rd32(in + 4), mp = rd32(in + 8), vo = rd32(in + 0xc), cr = rd32(in + 0x10), fx = rd32(in + 0x14), mx = rd32(in + 0x18), sk = rd32(in + 0x1c),
             perf = rd32(in + 0x20), spl = rd32(in + 0x24), total = rd32(in + 0x3c);
    uint64_t sum = (uint64_t)HDR + beh + mp + vo + cr + fx + mx + sk + perf + spl;
    if (sum != total || total > in_len || mp % MP_IN || vo % V_IN || cr % CR_IN || fx % FX_IN || mx % MIX_IN || sk % SINK_IN) {
        LOG("[RED] audren:u: update header does not add up (total %#x of %#zx; memory pools %#x voices %#x resources %#x effects %#x mixes %#x sinks %#x)", total, in_len, mp, vo, cr, fx, mx, sk);
        return RES_FAIL;
    }
    int nmp = (int)(mp / MP_IN), nvo = (int)(vo / V_IN), nfx = (int)(fx / FX_IN), nsk = (int)(sk / SINK_IN);
    size_t need = HDR + (size_t)nmp * MP_OUT + (size_t)nvo * V_OUT + (size_t)nfx * FX_OUT + (size_t)nsk * SINK_OUT + PERF_IO + BEH_OUT;
    if (!out || out_len < need) { LOG("[RED] audren:u: the answer needs %#zx bytes, the client's buffer has %#zx", need, out_len); return RES_FAIL; }
    if (out_len != need) { static int once; if (!once++) LOG("[RED] audren:u: the answer is %#zx bytes, the client's buffer %#zx (SDK 1.3.1 aborts unless they are equal)", need, out_len); }
    const uint8_t *q = in + HDR, *mps = q + beh, *crs = mps + mp, *vos = crs + cr, *fxs = vos + vo, *mxs = fxs + fx + spl, *sks = mxs + mx;
    pthread_mutex_lock(&r->mu);
    int ok = sv_grow(&r->cr, &r->ncr, (int)(cr / CR_IN), CR_IN) && sv_grow(&r->fx, &r->nfx, nfx, FX_IN) && sv_grow(&r->sink, &r->nsink, nsk, SINK_IN);
    int nmx = (int)(mx / MIX_IN);
    if (ok && nmx > r->nmix) {
        float *mb = realloc(r->mb, sizeof(float) * (size_t)nmx * MIXBUF * (size_t)r->samples);
        ok = mb != NULL; if (mb) r->mb = mb;
    }
    if (ok) ok = sv_grow(&r->mix, &r->nmix, nmx, MIX_IN);
    if (ok && nvo > r->nvoice) {
        sv_voice *v = realloc(r->voice, sizeof *v * (size_t)nvo);
        ok = v != NULL; if (v) { memset(v + r->nvoice, 0, sizeof *v * (size_t)(nvo - r->nvoice)); r->voice = v; r->nvoice = nvo; }
    }
    if (!ok) { pthread_mutex_unlock(&r->mu); LOG("[RED] audren:u: out of memory for the renderer's state"); return RES_FAIL; }
    if (cr) memcpy(r->cr, crs, cr);
    if (fx) memcpy(r->fx, fxs, fx);
    if (mx) memcpy(r->mix, mxs, mx);
    if (sk) memcpy(r->sink, sks, sk);
    for (int i = 0; i < nvo; i++) {
        const uint8_t *p = vos + (size_t)i * V_IN; sv_voice *v = &r->voice[i];
        if (!p[9]) { if (v->inuse) sv_voice_bq_destroy(v); v->inuse = 0; continue; }
        if (p[8] || !v->inuse) { sv_voice_bq_destroy(v); memset(v, 0, sizeof *v); v->state = 1; }   // a new voice starts from its first wave buffer slot, nothing played
        v->inuse = 1;
        memcpy(v->p, p, V_IN);
        for (int k = 0; k < 4; k++) if (!wb_of(v, k)[0x1a]) { v->valid[k] = 1; if (k == v->idx) v->have = 0; }   // appended since the last update
        for (int n = p[0x159]; n > 0 && v->valid[v->idx]; n--) sv_consume(v);
        int st = p[0xa];
        if (st == 1 && v->state != 1) {   // stopped: every queued wave buffer is consumed, the played count starts over
            for (int k = 0; k < 4 && v->valid[v->idx]; k++) sv_consume(v);   // in ring order from the one playing: the next slot is where the client appends next
            v->played = 0; v->have = 0; v->h1 = v->h2 = 0;
            sv_voice_bq_reset_state(v);
        }
        v->state = st;
    }
    for (int i = nvo; i < r->nvoice; i++) { if (r->voice[i].inuse) sv_voice_bq_destroy(&r->voice[i]); r->voice[i].inuse = 0; }
    // The answer, in the client's order: memory pools (a requested attach is attached, a requested detach detached), voices, effects (3 enabled, 4 disabled), sinks, performance, behaviour
    memset(out, 0, need);
    wr32(out, rd32(in)); wr32(out + 4, BEH_OUT); wr32(out + 8, (uint32_t)nmp * MP_OUT); wr32(out + 0xc, (uint32_t)nvo * V_OUT); wr32(out + 0x14, (uint32_t)nfx * FX_OUT);
    wr32(out + 0x1c, (uint32_t)nsk * SINK_OUT); wr32(out + 0x20, PERF_IO); wr32(out + 0x3c, (uint32_t)need);
    uint8_t *o = out + HDR;
    for (int i = 0; i < nmp; i++, o += MP_OUT) { uint32_t st = rd32(mps + (size_t)i * MP_IN + 0x10); wr32(o, st == 4 ? 5 : st == 2 ? 3 : 0); }
    for (int i = 0; i < nvo; i++, o += V_OUT) { const sv_voice *v = &r->voice[i]; if (v->inuse) { wr64(o, v->played); wr32(o + 8, v->consumed); } }
    for (int i = 0; i < nfx; i++, o += FX_OUT) { const uint8_t *e = r->fx + (size_t)i * FX_IN; o[0] = e[0] ? (e[2] ? 3 : 4) : 0; }
    static int logged; if (!logged++) LOG("audren:u: first update: %d memory pools, %d voices, %d channel resources, %d effects, %d mixes, %d sinks, splitters %#x bytes, answer %#zx", nmp, nvo, r->ncr, nfx, r->nmix, nsk, spl, need);
    pthread_mutex_unlock(&r->mu);
    return RES_OK;
}

// ---------- the render thread ----------
static int sv_out_frames(sv_rnd *r) { return (int)((int64_t)r->samples * OUT_RATE / r->rate); }
static void sv_to_48k(sv_rnd *r, int16_t *dst) {   // a renderer below 48 kHz (32 kHz: 160 samples per 5 ms) to the output's 240, linearly
    int n = sv_out_frames(r);
    if (r->samples <= 0 || n <= 0) return;
    if (r->rate == OUT_RATE) { memcpy(dst, r->frame, sizeof(int16_t) * 2 * (size_t)n); return; }
    double base_pos = r->up_pos;
    for (int k = 0; k < n; k++) {
        double pos = base_pos + (double)k * r->rate / OUT_RATE;
        int i = (int)pos;
        if (i < 0) i = 0;
        float f = (float)(pos - i);
        for (int c = 0; c < 2; c++) {
            int i0 = i > 0 ? (i - 1 < r->samples ? i - 1 : r->samples - 1) : 0;
            int i1 = i < r->samples ? i : r->samples - 1;
            float a = i == 0 ? r->up_last[c] : r->frame[2 * i0 + c], b = r->frame[2 * i1 + c];
            float v = a + (b - a) * f;
            if (isnan(v)) v = 0.f;
            v = v > 32767.f ? 32767.f : v < -32768.f ? -32768.f : v;
            dst[2 * k + c] = (int16_t)lrintf(v);
        }
    }
    double next_pos = base_pos + (double)n * r->rate / OUT_RATE - r->samples;
    r->up_pos = next_pos < 1e-12 ? 0.0 : next_pos;
    r->up_last[0] = r->frame[2 * (r->samples - 1)]; r->up_last[1] = r->frame[2 * (r->samples - 1) + 1];
}
static void sv_to_48k_sink(sv_rnd *r, int16_t *dst8) {
#pragma STDC FP_CONTRACT OFF
    int n = sv_out_frames(r);
    if (r->samples <= 0 || n <= 0) return;
    if (r->rate == OUT_RATE) { memcpy(dst8, r->frame_sink, sizeof(int16_t) * 8 * (size_t)n); return; }
    double base_pos = r->up_pos;
    for (int k = 0; k < n; k++) {
        double pos = base_pos + (double)k * r->rate / OUT_RATE;
        int i = (int)pos;
        if (i < 0) i = 0;
        float f = (float)(pos - i);
        int i0 = i > 0 ? (i - 1 < r->samples ? i - 1 : r->samples - 1) : 0;
        int i1 = i < r->samples ? i : r->samples - 1;
#if defined(__aarch64__)
        float32x4_t a0, a1;
        if (i == 0) {
            a0 = vld1q_f32(r->up_last_sink);
            a1 = vld1q_f32(r->up_last_sink + 4);
        } else {
            int16x8_t sa = vld1q_s16(r->frame_sink + (size_t)i0 * 8u);
            a0 = vcvtq_f32_s32(vmovl_s16(vget_low_s16(sa)));
            a1 = vcvtq_f32_s32(vmovl_high_s16(sa));
        }
        int16x8_t sb = vld1q_s16(r->frame_sink + (size_t)i1 * 8u);
        float32x4_t b0 = vcvtq_f32_s32(vmovl_s16(vget_low_s16(sb)));
        float32x4_t b1 = vcvtq_f32_s32(vmovl_high_s16(sb));
        float32x4_t vf = vdupq_n_f32(f);
        float32x4_t v0 = vaddq_f32(a0, vmulq_f32(vsubq_f32(b0, a0), vf));
        float32x4_t v1 = vaddq_f32(a1, vmulq_f32(vsubq_f32(b1, a1), vf));
        vst1q_s16(dst8 + (size_t)k * 8u, sv_clamp_f32x8_s16(v0, v1));
#else
        for (int c = 0; c < 8; c++) {
            float a = i == 0 ? r->up_last_sink[c] : r->frame_sink[8 * i0 + c];
            float b = r->frame_sink[8 * i1 + c];
            dst8[8 * k + c] = sv_clamp_s16(a + (b - a) * f);
        }
#endif
    }
    double next_pos = base_pos + (double)n * r->rate / OUT_RATE - r->samples;
    r->up_pos = next_pos < 1e-12 ? 0.0 : next_pos;
    for (int c = 0; c < 8; c++) r->up_last_sink[c] = r->frame_sink[8 * (r->samples - 1) + c];
}
static int sv_frame_loud(const int16_t *frame, int n) {
    int k = 0;
    uint16_t loud = 0;
#if defined(__aarch64__)
    uint16x8_t acc = vdupq_n_u16(0);
    for (; k + 8 <= n; k += 8)
        acc = vorrq_u16(acc, vreinterpretq_u16_s16(vld1q_s16(frame + k)));
    loud = vmaxvq_u16(acc);
#endif
    for (; k < n; k++) loud |= (uint16_t)frame[k];
    return loud != 0;
}
static int sv_target_inflight_ex(int base_inf, uint32_t *last_au, uint64_t *au_boost_until, uint64_t now) {
    if (base_inf > NBUF) base_inf = NBUF;
    uint32_t cur_au = *last_au;
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_telem_line_)
#endif
    {
        cur_au = atomic_load_explicit(&dm_gov_telem_line_.audio_underruns, memory_order_relaxed);
    }
    int boost = 0;
    if (cur_au != *last_au) {
        *au_boost_until = (now ? now : clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) + 2000000000ull;
        *last_au = cur_au;
        boost = 1;
    } else if (*au_boost_until) {
        if ((now ? now : clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) < *au_boost_until) boost = 1;
        else *au_boost_until = 0;
    }
    if (boost || dm_gov_shield_flags() != 0u || dm_thermal_fast() >= 2) {
        return base_inf + 2 <= NBUF ? base_inf + 2 : NBUF;
    }
    return base_inf;
}
static int sv_target_inflight(void) {
    uint32_t cur_au = 0;
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_telem_line_)
#endif
    {
        cur_au = atomic_load_explicit(&dm_gov_telem_line_.audio_underruns, memory_order_relaxed);
    }
    uint64_t until = 0;
    int base_inf = audio_io_blocks(dm_audio_io_frames ? dm_audio_io_frames() : 0u);
    return sv_target_inflight_ex(base_inf, &cur_au, &until, 0);
}
static void sv_render_main(void *arg) {
    sv_rnd *r = arg;
#if defined(__aarch64__)
    sv_enable_ftz();
#endif
    void *out = dm_pcmout_open_sink();
    int use_sink = (out != NULL);
    if (!out) out = dm_pcmout_open(2);
    pthread_mutex_lock(&r->mu); r->pcmout = out; pthread_mutex_unlock(&r->mu);
    aout_buf *free_list[NBUF]; int nfree = NBUF, n = sv_out_frames(r);
    for (int i = 0; i < NBUF; i++) { r->bufs[i] = (aout_buf){.ptr = r->pcm[i], .cap = sizeof r->pcm[i], .size = 0}; free_list[i] = &r->bufs[i]; }
    dm_pcmout_start(out);
    uint32_t last_au = 0;
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_telem_line_)
#endif
    {
        last_au = atomic_load_explicit(&dm_gov_telem_line_.audio_underruns, memory_order_relaxed);
    }
    uint64_t au_boost_until = 0;
    LOG("audren:u: render thread started (%d Hz, %d samples per frame, %s, paced by the output)", r->rate, r->samples, use_sink ? "5.1+stereo sink" : "stereo");
    while (atomic_load(&r->open)) {
        int base_inf = audio_io_blocks(dm_audio_io_frames ? dm_audio_io_frames() : 0u);
        int inflight = sv_target_inflight_ex(base_inf, &last_au, &au_boost_until, 0);
        while (NBUF - nfree >= inflight) {
            aout_buf *b = dm_pcmout_released(out);
            if (b) { free_list[nfree++] = b; continue; }
            dm_pcmout_wait(out, 10);
            if (!atomic_load(&r->open)) break;
        }
        if (NBUF - nfree >= inflight) break;
        aout_buf *b = free_list[--nfree];
        pthread_mutex_lock(&r->mu);
        int started = r->started;
        if (use_sink) {
            if (started) sv_render_sink(r, r->frame_sink); else memset(r->frame_sink, 0, sizeof(int16_t) * 8 * (size_t)r->samples);
        } else {
            if (started) sv_render(r, r->frame); else memset(r->frame, 0, sizeof(int16_t) * 2 * (size_t)r->samples);
        }
        pthread_mutex_unlock(&r->mu);
        int loud;
        if (use_sink) {
            sv_to_48k_sink(r, (int16_t *)b->ptr);
            loud = sv_frame_loud(r->frame_sink, 8 * r->samples);
            b->size = (uint64_t)n * 16;
        } else {
            sv_to_48k(r, (int16_t *)b->ptr);
            loud = sv_frame_loud(r->frame, 2 * r->samples);
            b->size = (uint64_t)n * 4;
        }
        uint64_t f = atomic_fetch_add(&r->frames, 1) + 1; if (loud) atomic_fetch_add(&r->loud, 1);
        if (f == 200 || f == 2000 || f % 12000 == 0) LOG("audren:u: %llu frames rendered, %llu of them not silent", (unsigned long long)f, (unsigned long long)atomic_load(&r->loud));
        if (!dm_pcmout_append(out, b)) free_list[nfree++] = b;
        if (started) hle_signal_event_handle(r->ev_w);
    }
    pthread_mutex_lock(&r->mu); r->pcmout = NULL; pthread_mutex_unlock(&r->mu);
    dm_pcmout_close(out);
}

// ---------- the sessions ----------
static void sv_close(void *ctx) {
    sv_rnd *r = ctx;
    pthread_mutex_lock(&r->mu);
    atomic_store(&r->open, 0);
    void *wake_out = r->pcmout;
    pthread_mutex_unlock(&r->mu);
    if (wake_out && dm_pcmout_wake) dm_pcmout_wake(wake_out);
    if (r->thread) dm_guest_thread_join(r->thread);
    if (r->ev_r) { hle_close_handle(r->ev_r); r->ev_r = 0; }
    if (r->ev_w) { hle_close_handle(r->ev_w); r->ev_w = 0; }
    LOG("audren:u: renderer closed after %llu frames", (unsigned long long)atomic_load(&r->frames));
    if (r->voice) { for (int i = 0; i < r->nvoice; i++) sv_voice_bq_destroy(&r->voice[i]); }
    free(r->voice); free(r->cr); free(r->fx); free(r->mix); free(r->sink); free(r->mb);
    pthread_mutex_destroy(&r->mu); free(r);
}
static Result sv_renderer(sf_req *q) {
    sv_rnd *r = q->ctx;
    switch (q->cmd) {
    case 0: wr32(q->out, (uint32_t)r->rate); q->out_len = 4; return RES_OK;
    case 1: wr32(q->out, (uint32_t)r->samples); q->out_len = 4; return RES_OK;
    case 2: wr32(q->out, (uint32_t)r->nmixbuf); q->out_len = 4; return RES_OK;
    case 3: wr32(q->out, r->started ? 0 : 1); q->out_len = 4; return RES_OK;
    case 4: return sv_update(r, q->na ? q->a[0].p : NULL, q->na ? q->a[0].size : 0, q->nb ? q->b[0].p : NULL, q->nb ? q->b[0].size : 0);
    case 5: pthread_mutex_lock(&r->mu); r->started = 1; pthread_mutex_unlock(&r->mu); return RES_OK;
    case 6: pthread_mutex_lock(&r->mu); r->started = 0; pthread_mutex_unlock(&r->mu); return RES_OK;
    case 7: q->out_copy = hle_dup_readable_handle(r->ev_r); return q->out_copy ? RES_OK : RES_FAIL;
    case 8: if (q->in_len >= 4) r->time_limit = rd32(q->in); return RES_OK;
    case 9: wr32(q->out, r->time_limit); q->out_len = 4; return RES_OK;
    default: LOG("[RED] audren:u: renderer command %u answered with success and no output", q->cmd); return RES_OK;
    }
}
// The parameter: +0 sample rate, +4 samples per frame, +8 mix buffers, +0xc sub mixes, +0x10 voices, +0x14 sinks, +0x18 effects, +0x1c performance frames, +0x20 voice drop,
// +0x24 splitters, +0x28 splitter destinations, +0x30 revision
static Result sf_audren(sf_req *q) {
    if (q->cmd == 1) {
        if (q->in_len < PARAM) return RES_FAIL;
        size_t n = dm_audren_work_size(q->in, rd32(q->in + 0x30));
        if (!n) { LOG("[RED] audren:u: GetWorkBufferSize for revision %#x, which the service budget does not know: 1 MB", rd32(q->in + 0x30)); n = 0x100000; }
        wr64(q->out, n); q->out_len = 8;
        LOG("audren:u: work buffer %#zx for %d Hz, %d voices, revision %.4s", n, (int)rd32(q->in), (int)rd32(q->in + 0x10), (const char *)q->in + 0x30);
        return RES_OK;
    }
    if (q->cmd == 2) { q->out_move = sf_session("audren:d", NULL, NULL, NULL); LOG("audren:u: audio device service (zeroed answers)"); return RES_OK; }
    if (q->cmd != 0) { LOG("[RED] audren:u: manager command %u answered with success and no output", q->cmd); return RES_OK; }
    if (q->in_len < 0x48) return RES_FAIL;
    int rate = (int)rd32(q->in), samples = (int)rd32(q->in + 4);
    if ((rate != 48000 && rate != 32000) || samples < 1 || samples > FRAME_MAX || samples * OUT_RATE % rate) {
        LOG("[RED] audren:u: OpenAudioRenderer at %d Hz with %d samples per frame, which the host does not render", rate, samples); return 0x2c99u;   // audio ResultInvalidArgument (as the client checks)
    }
    sv_rnd *r = calloc(1, sizeof *r);
    if (!r) return RES_FAIL;
    {
        pthread_mutexattr_t attr;
        if (pthread_mutexattr_init(&attr) == 0) {
            (void)pthread_mutexattr_setprotocol(&attr, PTHREAD_PRIO_INHERIT);
            if (pthread_mutex_init(&r->mu, &attr) != 0) pthread_mutex_init(&r->mu, NULL);
            pthread_mutexattr_destroy(&attr);
        } else {
            pthread_mutex_init(&r->mu, NULL);
        }
    }
    memcpy(r->param, q->in, PARAM);
    r->rate = rate; r->samples = samples; r->nmixbuf = (int)rd32(q->in + 8); r->time_limit = 100;
    r->ev_r = hle_new_event(&r->ev_w);
    atomic_store(&r->open, 1);
    LOG("audren:u: OpenAudioRenderer %d Hz, %d samples per frame, %d mix buffers, %d sub mixes, %d voices, %d sinks, %d effects, %d splitters, revision %.4s, work buffer %#llx",
        rate, samples, r->nmixbuf, (int)rd32(q->in + 0xc), (int)rd32(q->in + 0x10), (int)rd32(q->in + 0x14), (int)rd32(q->in + 0x18), (int)rd32(q->in + 0x24),
        (const char *)q->in + 0x30, (unsigned long long)rd64(q->in + 0x38));
    r->thread = dm_guest_thread_spawn(sv_render_main, r, 9, 0x10000);
    q->out_move = sf_session("audren:r", sv_renderer, r, sv_close);
    return RES_OK;
}
SF_SERVICE("audren:u", sf_audren);
