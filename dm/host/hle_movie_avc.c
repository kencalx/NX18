// H.264 (AVC) decoding for the movie decoder (hle_movie.c), on Apple's VideoToolbox (the hardware decoder on the Mac and the iPhone).
// Super Mario Odyssey's 44 movies are MP4 / H.264 (the hint videos in its tutorial boxes, the kingdom travel videos): 41 High or Main profile with B-frames, 3 Baseline.
// The SDK's demuxer hands over one access unit per packet with Annex B start codes; SPS / PPS come in Configure's csd-0 / csd-1 (as with Android's MediaCodec) and may also appear in the stream.
// VideoToolbox wants a format description built from SPS / PPS and NAL units with 4-byte length prefixes. Decoding is synchronous and yields pictures in decode order; MediaCodec yields them
// in presentation order. For frame-coded POC type 0 streams, Annex C's DPB occupancy (including sliding-window and adaptive/long-term
// reference marking, H.264 8.2.5) and the SPS reorder bound determine which pictures can leave, sorted by coded sequence then POC.
// A frame_num gap keeps POC presentation order under the SPS reorder bound. Other streams retain timestamp sorting and bounded lookahead;
// complete sequences and end of stream drain the queue. PTS is carried through unchanged, never used to infer a frame interval.
// SPS pic_order_cnt_type 2 has decode order equal to output order: even High profile needs no reorder queue in that case
#include "hle.h"
#include <VideoToolbox/VideoToolbox.h>
#include <arm_neon.h>
#include "hle_movie_avc.h"
#include "hle_movie_vt.h"

#ifndef DM_FAST_SWIZZLE_RB_U8_WEAK_DEFINED
extern void dm_fast_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t npixels) __attribute__((weak));
#endif

#define QMAX 32   // up to 16 DPB pictures, plus an incoming picture and the previous sequence's drain
typedef struct {
    int valid, depth, id, poc, frame_bits, poc_bits, chroma, frame_only, refs, dpb, reorder;
} avc_sps;
typedef struct { int valid, id, sps_id, bottom, refs[2], weighted, bipred, redundant; } avc_pps;
typedef struct { uint64_t sequence, ref; int64_t poc; int ordered; } avc_frame;
typedef struct { int used, frame_num, lt_idx; uint64_t ref_id; } avc_ref;   // used: 0 empty, 1 short-term, 2 long-term (H.264 8.2.5)
struct mavc {
    uint8_t sps[512], pps[512]; int nsps, npps, dirty;
    CMVideoFormatDescriptionRef fd; VTDecompressionSessionRef vs;
    struct { CVPixelBufferRef pb; int64_t pts; avc_frame order; int ready; } q[QMAX]; int nq, depth;
    uint64_t sequence; int saw_picture;
    avc_sps sp; avc_pps pp;
    int ordered, dpb_tracked, prev_frame, prev_lsb, max_lt_idx, order_logged; int64_t prev_msb; uint64_t next_ref;
    avc_ref dpb[16];
    uint8_t *au; size_t aucap;   // length-prefixed copy of the access unit being decoded
    int red, rgba;               // rgba: pictures as 4-byte RGBA (native texture mode, Monster Hunter Rise) instead of NV12
    int restart, restarts;       // movie_vt_restart: replaying into a new session was not possible (hle_movie_vt.h), so a new one starts at the next IDR picture
    CVPixelBufferRef last; int64_t still_pts;   // movie_vt_restart: the last picture taken (retained), queued again for each picture while waiting for an IDR; the latest time it or a picture taken had
    movie_vt_history history;    // the compressed pictures since the last IDR, replayed into a new session after iOS invalidated the old one (hle_movie_vt.h)
};

int mavc_bt709(const mavc *a, int h) {
    CFTypeRef m = a->fd ? CMFormatDescriptionGetExtension(a->fd, kCMFormatDescriptionExtension_YCbCrMatrix) : NULL;
    if (m && CFGetTypeID(m) == CFStringGetTypeID()) return CFEqual(m, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2);
    return h >= 720;
}
mavc *mavc_new(movie_vt_control *control) { mavc *a = calloc(1, sizeof *a); if (!a) die("movie: AVC decoder allocation failed"); a->max_lt_idx = -1; a->history.control = control; return a; }
static void close_session(mavc *a) {
    if (a->vs) { VTDecompressionSessionWaitForAsynchronousFrames(a->vs); VTDecompressionSessionInvalidate(a->vs); CFRelease(a->vs); a->vs = NULL; }
    if (a->fd) { CFRelease(a->fd); a->fd = NULL; }
}
void mavc_drop(mavc *a) {
    for (int i = 0; i < a->nq; i++) CVPixelBufferRelease(a->q[i].pb);
    a->nq = 0; a->sequence = 0; a->saw_picture = 0; a->ordered = 0; a->dpb_tracked = 0; a->next_ref = 0; a->max_lt_idx = -1;
    memset(a->dpb, 0, sizeof a->dpb); movie_vt_clear(&a->history);
    if (a->last) { CVPixelBufferRelease(a->last); a->last = NULL; } a->still_pts = 0;   // another stream: nothing of this one is shown again
}
void mavc_trim_idle(mavc *a) {
    if (!a) return;
    free(a->au); a->au = NULL; a->aucap = 0;
    movie_vt_clear(&a->history);
    if (a->last) { CVPixelBufferRelease(a->last); a->last = NULL; }
    a->still_pts = 0;
    if (a->nq == 0 && a->vs) {
        close_session(a);
        a->dirty = 1;
    }
}
#ifndef DM_MOVIE_MP_REG_DEFINED
__attribute__((weak)) void dm_movie_register_mavc_trim(void (*fn)(mavc *)) { (void)fn; }
#endif
__attribute__((constructor)) static void mavc_register_trim_hook(void) {
    dm_movie_register_mavc_trim(mavc_trim_idle);
}
void mavc_free(mavc *a) { if (!a) return; close_session(a); mavc_drop(a); free(a->au); free(a); }
int mavc_queued(const mavc *a) { return a->nq; }
int mavc_ready(const mavc *a) { return a->nq && (a->q[0].ready || a->q[0].order.sequence != a->sequence || (!a->ordered && a->nq > a->depth)); }

// Read the SPS's POC and DPB bounds (H.264 7.4.2.1.1, 8.2.1 and E.2.1).
// CRI Sofdec2 waits for every picture; holding four merely because profile_idc
// is High made the final picture arrive with EOS, which its player discards.
// A truncated/unsupported SPS keeps the old fallback; a complete SPS supplies the signalled or level-inferred reorder bound.
typedef struct { uint8_t rbsp[512]; size_t n, bit; int bad; } avc_bits;
static unsigned avc_u(avc_bits *b, unsigned n) {
    if (n > 32 || b->bit + n > b->n * 8) { b->bad = 1; return 0; }
    unsigned v = 0;
    while (n--) { v = (v << 1) | ((b->rbsp[b->bit / 8] >> (7 - b->bit % 8)) & 1); b->bit++; }
    return v;
}
static unsigned avc_ue(avc_bits *b) {
    unsigned z = 0;
    while (!b->bad && !avc_u(b, 1)) if (++z > 30) { b->bad = 1; return 0; }
    return b->bad ? 0 : ((1u << z) - 1) + avc_u(b, z);
}
static int avc_se(avc_bits *b) { unsigned v = avc_ue(b); return v & 1 ? (int)((v + 1) / 2) : -(int)(v / 2); }
static avc_bits avc_rbsp(const uint8_t *nal, size_t n) {
    avc_bits b = {0};
    for (size_t i = 1; i < n && b.n < sizeof b.rbsp; i++) {
        if (i >= 3 && nal[i] == 3 && !nal[i - 1] && !nal[i - 2]) continue; // emulation_prevention_three_byte
        b.rbsp[b.n++] = nal[i];
    }
    return b;
}
static void avc_hrd(avc_bits *b) {
    unsigned cnt = avc_ue(b);
    if (cnt > 31) { b->bad = 1; return; }
    avc_u(b, 8);
    for (unsigned i = 0; i <= cnt && !b->bad; i++) { avc_ue(b); avc_ue(b); avc_u(b, 1); }
    avc_u(b, 20);
}
// Annex A, Table A-1: the level bounds DPB storage in macroblocks, not a constant four pictures.
static unsigned avc_dpb_mbs(unsigned level, unsigned profile, unsigned flags) {
    if (level == 11 && (flags & 16) && (profile == 66 || profile == 77 || profile == 88)) return 396; // level 1b
    switch (level) {
    case 9: case 10: return 396; case 11: return 900;
    case 12: case 13: case 20: return 2376; case 21: return 4752;
    case 22: case 30: return 8100; case 31: return 18000; case 32: return 20480;
    case 40: case 41: return 32768; case 42: return 34816;
    case 50: return 110400; case 51: case 52: return 184320;
    case 60: case 61: case 62: return 696320; default: return 0;
    }
}
static avc_sps avc_read_sps(const uint8_t *nal, size_t n) {
    avc_sps s = {.depth = n > 1 && nal[1] == 66 ? 0 : 4, .chroma = 1};
    if (n < 4 || n > 512 || (nal[0] & 31) != 7) return s;
    avc_bits b = avc_rbsp(nal, n);
    unsigned profile = avc_u(&b, 8), flags = avc_u(&b, 8), level = avc_u(&b, 8);
    unsigned id = avc_ue(&b); if (id > 31) return s; s.id = (int)id;
    switch (profile) {
    case 44: case 83: case 86: case 100: case 110: case 118: case 122:
    case 128: case 134: case 135: case 138: case 139: case 144: case 244: {
        unsigned chroma = avc_ue(&b);
        if (chroma > 3) return s;
        s.chroma = (int)chroma;
        if (chroma == 3 && avc_u(&b, 1)) return s; // separate colour planes: no frame DPB fast path
        avc_ue(&b); avc_ue(&b); avc_u(&b, 1); // bit depths, transform bypass
        if (avc_u(&b, 1)) for (unsigned i = 0; i < (chroma == 3 ? 12u : 8u) && !b.bad; i++) {
            if (!avc_u(&b, 1)) continue;
            int last = 8, next = 8;
            for (unsigned j = 0; j < (i < 6 ? 16u : 64u) && !b.bad; j++) {
                if (next) { unsigned code = avc_ue(&b); int delta = code & 1 ? (int)((code + 1) / 2) : -(int)(code / 2); next = (last + delta) & 255; }
                if (next) last = next;
            }
        }
        break;
    }
    case 66: case 77: case 88: break;
    default: return s;
    }
    unsigned fn = avc_ue(&b); if (fn > 12) return s;
    s.frame_bits = (int)fn + 4;
    unsigned poc = avc_ue(&b);
    if (b.bad || poc > 2) return s;
    s.poc = (int)poc;
    if (poc == 2) s.depth = 0; // retain the prefix-only POC type 2 contract, even without the rest of the SPS
    if (poc == 0) { unsigned bits = avc_ue(&b); if (bits > 12) return s; s.poc_bits = (int)bits + 4; }
    if (poc == 1) {
        avc_u(&b, 1); avc_se(&b); avc_se(&b);
        unsigned cnt = avc_ue(&b); if (cnt > 255) return s;
        for (unsigned i = 0; i < cnt && !b.bad; i++) avc_se(&b);
    }
    unsigned refs = avc_ue(&b); if (refs > 16) return s; s.refs = (int)refs;
    avc_u(&b, 1); // gaps_in_frame_num_value_allowed_flag; actual gaps disable tracking below
    unsigned width = avc_ue(&b), height = avc_ue(&b);
    s.frame_only = (int)avc_u(&b, 1); if (!s.frame_only) avc_u(&b, 1);
    avc_u(&b, 1);
    if (avc_u(&b, 1)) for (int i = 0; i < 4; i++) avc_ue(&b); // cropping
    if (b.bad || width > 65535 || height > 65535) return s;
    uint64_t mbs = ((uint64_t)width + 1) * (height + 1) * (2 - s.frame_only);
    unsigned capacity = (unsigned)(avc_dpb_mbs(level, profile, flags) / mbs);
    if (!capacity) return s;
    if (capacity > 16) capacity = 16;
    unsigned dpb = capacity, reorder = capacity;
    if ((flags & 16) && (profile == 44 || profile == 86 || profile == 100 || profile == 110 || profile == 122 || profile == 244)) dpb = reorder = 0;
    if (avc_u(&b, 1)) { // VUI through bitstream_restriction; E.2.1 supplies the bounds when absent
        if (avc_u(&b, 1) && avc_u(&b, 8) == 255) avc_u(&b, 32);
        if (avc_u(&b, 1)) avc_u(&b, 1);
        if (avc_u(&b, 1)) { avc_u(&b, 4); if (avc_u(&b, 1)) avc_u(&b, 24); }
        if (avc_u(&b, 1)) { avc_ue(&b); avc_ue(&b); }
        if (avc_u(&b, 1)) { avc_u(&b, 32); avc_u(&b, 32); avc_u(&b, 1); }
        unsigned nal_hrd = avc_u(&b, 1); if (nal_hrd) avc_hrd(&b);
        unsigned vcl_hrd = avc_u(&b, 1); if (vcl_hrd) avc_hrd(&b);
        if (nal_hrd || vcl_hrd) avc_u(&b, 1);
        avc_u(&b, 1);
        if (avc_u(&b, 1)) {
            avc_u(&b, 1); for (int i = 0; i < 4; i++) avc_ue(&b);
            reorder = avc_ue(&b); dpb = avc_ue(&b);
        }
    }
    if (b.bad || dpb > capacity || dpb < refs || reorder > dpb) return s;
    s.dpb = dpb ? (int)dpb : 1; s.reorder = (int)reorder; s.valid = 1;
    if (profile != 66 && poc != 2) s.depth = (int)reorder;
    return s;
}

static avc_pps avc_read_pps(const uint8_t *nal, size_t n) {
    avc_pps p = {0}; avc_bits b = avc_rbsp(nal, n);
    unsigned id = avc_ue(&b), sid = avc_ue(&b);
    if (id > 255 || sid > 31) return p;
    p.id = (int)id; p.sps_id = (int)sid;
    avc_u(&b, 1); p.bottom = (int)avc_u(&b, 1);
    if (avc_ue(&b)) return p; // slice groups need a different slice-header layout
    for (int i = 0; i < 2; i++) { unsigned r = avc_ue(&b); if (r > 31) return p; p.refs[i] = (int)r + 1; }
    p.weighted = (int)avc_u(&b, 1); p.bipred = (int)avc_u(&b, 2);
    avc_se(&b); avc_se(&b); avc_se(&b); avc_u(&b, 2); p.redundant = (int)avc_u(&b, 1);
    p.valid = !b.bad; return p;
}

static void keep_ps(mavc *a, const uint8_t *nal, size_t n) {   // a parameter set NAL unit (without start code)
    if (!n) return;
    int t = nal[0] & 31;
    if (t != 7 && t != 8) return;
    uint8_t *dst = t == 7 ? a->sps : a->pps; int *dn = t == 7 ? &a->nsps : &a->npps;
    if (n > sizeof a->sps) { if (!a->red++) LOG("[RED] movie: AVC parameter set of %zu bytes, too long", n); return; }
    if ((size_t)*dn == n && !memcmp(dst, nal, n)) return;
    memcpy(dst, nal, n); *dn = (int)n; a->dirty = 1;
    a->ordered = 0; a->dpb_tracked = 0; // a changed parameter set cannot inherit the previous DPB interpretation
    if (t == 7) { a->sp = avc_read_sps(nal, n); a->depth = a->sp.depth; }
    else a->pp = avc_read_pps(nal, n);
}
// walk the NAL units of p, an Annex B byte stream; fn gets each unit without its start code. Zero bytes before a start code (leading_zero_8bits, the first byte of a
// 4-byte start code, trailing_zero_8bits) are not part of the unit. 0 = p does not begin with a start code, and fn saw nothing.
// The SDK's demuxer converts the MP4's length-prefixed samples to start codes, also when it hands over the avcC box (hle_movie.c), so packets and csd are Annex B. Length
// prefixes are not taken as a fallback: a 4-byte length from 256 to 511 begins 00 00 01, so a packet's framing cannot be told from its bytes (issue #629)
static size_t next_sc(const uint8_t *p, size_t n, size_t i) { for (; i + 3 <= n; i++) if (!p[i] && !p[i + 1] && p[i + 2] == 1) return i; return n; }
static int each_nal(const uint8_t *p, size_t n, void (*fn)(void *, const uint8_t *, size_t), void *ctx) {
    size_t s = next_sc(p, n, 0);
    if (s == n) return 0;
    for (size_t i = 0; i < s; i++) if (p[i]) return 0;
    while (s < n) {
        size_t b = s + 3, e = next_sc(p, n, b), end = e;
        while (end > b && !p[end - 1]) end--;
        if (end > b) fn(ctx, p + b, end - b);
        s = e;
    }
    return 1;
}
static void ps_only(void *ctx, const uint8_t *nal, size_t n) { int t = nal[0] & 31; if (t == 7 || t == 8) keep_ps(ctx, nal, n); }
void mavc_param_sets(mavc *a, const uint8_t *p, size_t n) {
    if (!a || !p || !n) return;
    if (!each_nal(p, n, ps_only, a) && !a->red++) LOG("[RED] movie: AVC parameter sets without an Annex B start code (%zu bytes), not taken", n);
}
// AVCDecoderConfigurationRecord: version, profile, compatibility, level, NAL length size - 1, SPS count (low 5 bits) and 16-bit-length SPS, PPS count and 16-bit-length PPS
void mavc_avcc(mavc *a, const uint8_t *p, size_t n) {
    if (!a || !p || n < 7 || p[0] != 1) { if (a && !a->red++) LOG("[RED] movie: unrecognized avcC record (%zu bytes, version %d)", n, p && n ? p[0] : -1); return; }
    size_t i = 5;
    for (int set = 0; set < 2 && i < n; set++) {
        int cnt = set ? p[i] : p[i] & 31; i++;
        for (int k = 0; k < cnt && i + 2 <= n; k++) { size_t len = (size_t)p[i] << 8 | p[i + 1]; i += 2; if (len > n - i) return; if (len) keep_ps(a, p + i, len); i += len; }
    }
}

#define AVC_MMCO_MAX 32
typedef struct { uint8_t op; unsigned a, b; } avc_mmco;
typedef struct {
    int valid, frame, lsb, bottom, reference, idr, discard, long_term, adaptive, mmco5, nmmco;
    avc_mmco mmco[AVC_MMCO_MAX];
} avc_slice;
static avc_slice avc_read_slice(const mavc *a, const uint8_t *nal, size_t n) {
    avc_slice s = {0}; const avc_sps *sp = &a->sp; const avc_pps *pp = &a->pp;
    int type = nal[0] & 31;
    if (!sp->valid || !pp->valid || pp->sps_id != sp->id || sp->poc != 0 || (type != 1 && type != 5)) return s;
    avc_bits b = avc_rbsp(nal, n);
    avc_ue(&b); unsigned slice = avc_ue(&b), pid = avc_ue(&b);
    if (slice > 9 || pid != (unsigned)pp->id) return s;
    slice %= 5;
    s.reference = (nal[0] & 96) != 0; s.idr = type == 5;
    s.frame = (int)avc_u(&b, (unsigned)sp->frame_bits);
    if (!sp->frame_only && avc_u(&b, 1)) return s; // field_pic_flag: interlaced field pictures are not tracked
    if (s.idr) avc_ue(&b);
    s.lsb = (int)avc_u(&b, (unsigned)sp->poc_bits);
    if (pp->bottom) s.bottom = avc_se(&b);
    if (pp->redundant && avc_ue(&b)) return s;
    if (slice == 1) avc_u(&b, 1); // direct_spatial_mv_pred_flag
    int refs[2] = {pp->refs[0], pp->refs[1]};
    if ((slice == 0 || slice == 1 || slice == 3) && avc_u(&b, 1)) {
        unsigned r = avc_ue(&b); if (r > 31) return s; refs[0] = (int)r + 1;
        if (slice == 1) { r = avc_ue(&b); if (r > 31) return s; refs[1] = (int)r + 1; }
    }
    if (slice != 2 && slice != 4) for (int list = 0; list < (slice == 1 ? 2 : 1); list++) {
        if (avc_u(&b, 1)) for (int i = 0; !b.bad; i++) {
            unsigned op = avc_ue(&b); if (op == 3) break;
            if (op > 2 || i >= 32) { b.bad = 1; break; }
            avc_ue(&b);
        }
    }
    if ((pp->weighted && (slice == 0 || slice == 3)) || (pp->bipred == 1 && slice == 1)) {
        if (avc_ue(&b) > 7) return s;
        if (sp->chroma && avc_ue(&b) > 7) return s;
        for (int list = 0; list < (slice == 1 ? 2 : 1); list++) for (int i = 0; i < refs[list] && !b.bad; i++) {
            if (avc_u(&b, 1)) { avc_se(&b); avc_se(&b); }
            if (sp->chroma && avc_u(&b, 1)) for (int j = 0; j < 4; j++) avc_se(&b);
        }
    }
    if (s.reference) {
        if (s.idr) {
            s.discard = (int)avc_u(&b, 1);
            s.long_term = (int)avc_u(&b, 1);
        } else if ((s.adaptive = (int)avc_u(&b, 1))) {
            for (;;) {
                unsigned op = avc_ue(&b);
                if (b.bad || op > 6) return s;
                if (!op) break;
                avc_mmco m = {.op = (uint8_t)op};
                if (op == 1 || op == 3) m.a = avc_ue(&b); // difference_of_pic_nums_minus1
                if (op == 2) m.a = avc_ue(&b);            // long_term_pic_num
                if (op == 3 || op == 6) m.b = avc_ue(&b); // long_term_frame_idx
                if (op == 4) m.a = avc_ue(&b);            // max_long_term_frame_idx_plus1
                if (op == 5) s.mmco5 = 1;
                if (b.bad || s.nmmco == AVC_MMCO_MAX) return s;
                s.mmco[s.nmmco++] = m;
            }
        }
    }
    s.valid = !b.bad && (!s.idr || (s.reference && !s.frame)); return s;
}

// Frame-coded POC type 0 streams track POC order (H.264 8.2.1.1) and DPB reference marking (H.264 8.2.5: sliding-window,
// adaptive MMCO 1–6 and long-term references). A frame_num gap disables exact DPB occupancy (falling back to the SPS reorder
// bound) while keeping POC presentation order. An unsupported/changed header or a decode error falls back to PTS lookahead until an IDR.
static void avc_order_stop(mavc *a) {
    a->ordered = 0; a->dpb_tracked = 0;
    for (int i = 1; i < a->nq; i++) {
        __typeof__(a->q[0]) p = a->q[i]; int k = i;
        while (k && a->q[k - 1].order.sequence == p.order.sequence && a->q[k - 1].pts > p.pts) { a->q[k] = a->q[k - 1]; k--; }
        a->q[k] = p;
    }
}
static int avc_active_count(const mavc *a) {
    int n = 0;
    for (int i = 0; i < 16; i++) if (a->dpb[i].used) n++;
    return n;
}
static int avc_active_ref(const mavc *a, uint64_t ref) {
    if (!ref) return 0;
    for (int i = 0; i < 16; i++) if (a->dpb[i].used && a->dpb[i].ref_id == ref) return 1;
    return 0;
}
static int avc_dpb_put(mavc *a, int used, int frame_num, int lt_idx, uint64_t ref_id) {
    for (int i = 0; i < 16; i++) if (!a->dpb[i].used) {
        a->dpb[i] = (avc_ref){.used = used, .frame_num = frame_num, .lt_idx = lt_idx, .ref_id = ref_id};
        return 1;
    }
    return 0;
}
static int avc_find_short(const mavc *a, int curr_frame, int max_frame, int64_t pic_num_x) {
    for (int i = 0; i < 16; i++) if (a->dpb[i].used == 1) {
        int64_t wrap = a->dpb[i].frame_num > curr_frame ? a->dpb[i].frame_num - max_frame : a->dpb[i].frame_num;
        if (wrap == pic_num_x) return i;
    }
    return -1;
}
static void avc_unmark_lt(mavc *a, unsigned lt_idx) {
    for (int i = 0; i < 16; i++) if (a->dpb[i].used == 2 && (unsigned)a->dpb[i].lt_idx == lt_idx) a->dpb[i].used = 0;
}
// H.264 8.2.5: decoded reference picture marking for frame pictures (IDR, sliding window and adaptive MMCO 1–6).
static void avc_mark_refs(mavc *a, const avc_slice *s, uint64_t ref_id) {
    int max_frame = 1 << a->sp.frame_bits;
    if (s->idr) {
        memset(a->dpb, 0, sizeof a->dpb);
        a->max_lt_idx = s->long_term ? 0 : -1;
        if (!avc_dpb_put(a, s->long_term ? 2 : 1, 0, 0, ref_id)) a->dpb_tracked = 0;
        return;
    }
    if (!s->adaptive) {
        if (avc_active_count(a) >= a->sp.refs) {
            int best = -1; int64_t min_wrap = 0;
            for (int i = 0; i < 16; i++) if (a->dpb[i].used == 1) {
                int64_t wrap = a->dpb[i].frame_num > s->frame ? a->dpb[i].frame_num - max_frame : a->dpb[i].frame_num;
                if (best < 0 || wrap < min_wrap) { best = i; min_wrap = wrap; }
            }
            if (best < 0) { a->dpb_tracked = 0; return; }
            a->dpb[best].used = 0;
        }
        if (!avc_dpb_put(a, 1, s->frame, 0, ref_id)) a->dpb_tracked = 0;
        return;
    }
    int curr_lt = 0;
    for (int k = 0; k < s->nmmco; k++) {
        avc_mmco m = s->mmco[k];
        if (m.op == 1) {
            int idx = avc_find_short(a, s->frame, max_frame, (int64_t)s->frame - ((int64_t)m.a + 1));
            if (idx < 0) { a->dpb_tracked = 0; return; }
            a->dpb[idx].used = 0;
        } else if (m.op == 2) {
            int found = 0;
            for (int i = 0; i < 16; i++) if (a->dpb[i].used == 2 && (unsigned)a->dpb[i].lt_idx == m.a) { a->dpb[i].used = 0; found = 1; break; }
            if (!found) { a->dpb_tracked = 0; return; }
        } else if (m.op == 3) {
            if (a->max_lt_idx < 0 || m.b > (unsigned)a->max_lt_idx) { a->dpb_tracked = 0; return; }
            int idx = avc_find_short(a, s->frame, max_frame, (int64_t)s->frame - ((int64_t)m.a + 1));
            if (idx < 0) { a->dpb_tracked = 0; return; }
            avc_unmark_lt(a, m.b);
            a->dpb[idx].used = 2; a->dpb[idx].lt_idx = (int)m.b;
        } else if (m.op == 4) {
            if (m.a > 16) { a->dpb_tracked = 0; return; }
            a->max_lt_idx = (int)m.a - 1;
            for (int i = 0; i < 16; i++) if (a->dpb[i].used == 2 && a->dpb[i].lt_idx > a->max_lt_idx) a->dpb[i].used = 0;
        } else if (m.op == 5) {
            memset(a->dpb, 0, sizeof a->dpb);
            a->max_lt_idx = -1;
        } else if (m.op == 6) {
            if (curr_lt || a->max_lt_idx < 0 || m.b > (unsigned)a->max_lt_idx) { a->dpb_tracked = 0; return; }
            avc_unmark_lt(a, m.b);
            curr_lt = 1;
            if (!avc_dpb_put(a, 2, s->mmco5 ? 0 : s->frame, (int)m.b, ref_id)) { a->dpb_tracked = 0; return; }
        }
    }
    if (!curr_lt && !avc_dpb_put(a, 1, s->mmco5 ? 0 : s->frame, 0, ref_id)) a->dpb_tracked = 0;
    if (avc_active_count(a) > a->sp.refs) a->dpb_tracked = 0;
}
static avc_frame avc_order_picture(mavc *a, const avc_slice *s) {
    avc_frame f = {.sequence = a->sequence};
    if (!a->depth || !s->valid || !a->sp.refs || (!s->idr && !a->ordered)) {
        if (a->depth && a->sp.valid && !a->order_logged++)
            LOG("[movie] AVC: POC ordering off (poc=%d frame_only=%d valid=%d idr=%d)", a->sp.poc, a->sp.frame_only, s->valid, s->idr);
        avc_order_stop(a); return f;
    }
    int max_frame = 1 << a->sp.frame_bits, max_lsb = 1 << a->sp.poc_bits;
    if (s->idr) {
        a->ordered = 1; a->dpb_tracked = 1; a->prev_frame = a->prev_lsb = 0; a->prev_msb = 0;
        if (s->discard) {
            for (int i = 0; i < a->nq; i++) CVPixelBufferRelease(a->q[i].pb);
            a->nq = 0;
        }
    } else if (s->frame != (a->prev_frame + 1) % max_frame) {
        a->dpb_tracked = 0; // frame_num gap: keep POC ordering under the SPS reorder bound
    }
    int64_t msb = a->prev_msb;
    if (s->lsb < a->prev_lsb && a->prev_lsb - s->lsb >= max_lsb / 2) msb += max_lsb;
    else if (s->lsb > a->prev_lsb && s->lsb - a->prev_lsb > max_lsb / 2) msb -= max_lsb;
    int64_t top_poc = msb + s->lsb, bot_poc = top_poc + (int64_t)s->bottom;
    int64_t pic_poc = top_poc < bot_poc ? top_poc : bot_poc;
    if (s->mmco5) {
        if (top_poc - pic_poc >= max_lsb) { avc_order_stop(a); return f; }
        // H.264 8.2.1.1 / C.4.5.3: MMCO 5 drains prior pictures before this picture and resets POC and frame_num.
        a->sequence++; f.sequence = a->sequence; f.poc = 0; f.ordered = 1;
        a->prev_frame = 0; a->prev_msb = 0; a->prev_lsb = (int)(top_poc - pic_poc);
        a->dpb_tracked = 1; memset(a->dpb, 0, sizeof a->dpb); a->max_lt_idx = -1;
        f.ref = ++a->next_ref;
        avc_mark_refs(a, s, f.ref);
        return f;
    }
    f.poc = pic_poc; f.ordered = 1;
    if (s->reference) {
        f.ref = ++a->next_ref; a->prev_frame = s->frame; a->prev_lsb = s->lsb; a->prev_msb = msb;
        if (a->dpb_tracked) avc_mark_refs(a, s, f.ref);
    }
    return f;
}
// H.264 C.4.4 / C.4.5: output does NOT free a reference buffer. Reference marking (sliding-window or adaptive MMCO) retires
// references; DPB fullness is active references plus pending non-references/retired references; the incoming picture needs space
// too. Bump the lowest POC until it fits (a non-reference can be output directly), or E.2.1's reorder bound is satisfied. Ready pictures
// remain in q until the player has an output slot, but no longer count as needed for output in the codec DPB. No PTS cadence is inferred.
static void avc_bump(mavc *a) {
    if (!a->ordered) return;
    int full = a->dpb_tracked ? avc_active_count(a) : 0, pending = 0;
    for (int i = 0; i < a->nq; i++) if (a->q[i].order.sequence == a->sequence && !a->q[i].ready) {
        pending++; if (a->dpb_tracked && !avc_active_ref(a, a->q[i].order.ref)) full++;
    }
    for (int i = 0; i < a->nq && ((a->dpb_tracked && full > a->sp.dpb) || pending > a->sp.reorder); i++) {
        if (a->q[i].order.sequence != a->sequence || a->q[i].ready) continue;
        a->q[i].ready = 1; pending--;
        if (a->dpb_tracked && !avc_active_ref(a, a->q[i].order.ref)) full--;
    }
}

// While waiting for an IDR picture after a restart: the last picture taken again, at this packet's time, so the movie's pictures keep their times and its player runs through the
// gap at real speed (a still picture) instead of jumping to the IDR picture and running ahead of the game's sound. Only at a time past every picture taken or queued this way,
// so the pictures still leave in time order (a B picture's earlier time is left out); none before the first picture
static void avc_still(mavc *a, int64_t t) {
    if (a->ordered) avc_order_stop(a);   // no picture is decoded until the next IDR: the pictures queued leave by time, as the stills do
    if (!a->last || a->nq == QMAX || t <= a->still_pts) return;
    int k = a->nq;
    while (k > 0 && (a->q[k - 1].order.sequence > a->sequence || (a->q[k - 1].order.sequence == a->sequence && a->q[k - 1].pts > t))) { a->q[k] = a->q[k - 1]; k--; }
    a->q[k].pb = CVPixelBufferRetain(a->last); a->q[k].pts = t; a->q[k].order = (avc_frame){.sequence = a->sequence}; a->q[k].ready = 0; a->nq++; a->still_pts = t;
}
static void on_frame(void *ref, void *src, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts, CMTime dur) {
    (void)fl; (void)dur; mavc *a = ref;
    if (st) { a->history.status = st; return; }   // movie_vt_submit returns it: kVTInvalidSessionErr replays into a new session, any other error is the submission's red line
    if (a->history.replaying || !img) return;
    if (a->nq == QMAX) { if (!a->red++) LOG("[RED] movie: AVC reorder queue full, dropping the oldest frame"); CVPixelBufferRelease(a->q[0].pb); memmove(a->q, a->q + 1, --a->nq * sizeof a->q[0]); }
    int64_t t = 0;
    if (pts.timescale) {
        if (pts.timescale == 1000000) t = pts.value;
        else if (pts.value <= INT64_MAX / 1000000 && pts.value >= INT64_MIN / 1000000) t = pts.value * 1000000 / pts.timescale;
        else { int64_t q = pts.value / pts.timescale, r = pts.value % pts.timescale; t = q >= INT64_MAX / 1000000 - 1 ? INT64_MAX : q <= INT64_MIN / 1000000 + 1 ? INT64_MIN : q * 1000000 + r * 1000000 / pts.timescale; }
    }
    avc_frame order = src ? *(const avc_frame *)src : (avc_frame){.sequence = a->sequence};
    if (!order.ordered) avc_order_stop(a);
    int k = a->nq;
    while (k > 0 && (a->q[k - 1].order.sequence > order.sequence ||
                    (a->q[k - 1].order.sequence == order.sequence && (a->ordered ? a->q[k - 1].order.poc > order.poc : a->q[k - 1].pts > t)))) { a->q[k] = a->q[k - 1]; k--; }
    a->q[k].pb = CVPixelBufferRetain(img); a->q[k].pts = t; a->q[k].order = order; a->q[k].ready = 0; a->nq++;
    avc_bump(a);
}
// 1 = a session; 0 = none (a red line); -1 = none yet: restarting after iOS invalidated the session, and iOS refused a new hardware session for now; -2 = Stop / Flush / Finalize
// cancelled a wait for the app to become active (hle_movie_vt.h)
static int open_session(mavc *a, int restarting) {
    close_session(a);
    if (!a->nsps || !a->npps) { if (!a->red++) LOG("[RED] movie: AVC has no SPS / PPS, outputting black frames"); return 0; }
    const uint8_t *ps[2] = {a->sps, a->pps}; size_t sz[2] = {(size_t)a->nsps, (size_t)a->npps};
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, ps, sz, 4, &a->fd);
    if (st) { if (!a->red++) LOG("[RED] movie: AVC parameter sets give no format description (%d), outputting black frames", (int)st); return 0; }
    int32_t pf = a->rgba ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;   // NV12, video range: what the SDK's decoder hands out; BGRA (converted by VideoToolbox with the stream's colour matrix) for RGBA output
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pf);
    const void *k[] = {kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferMetalCompatibilityKey}, *v[] = {n, kCFBooleanTrue};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, v, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(n);
    VTDecompressionOutputCallbackRecord cb = {on_frame, a};
    st = movie_vt_create(&a->history, a->fd, attrs, &cb, &a->vs); CFRelease(attrs);   // waits while the app is inactive (hle_movie_vt.h)
    if (st == MOVIE_VT_CANCELLED) { a->vs = NULL; return -2; }
    if (st && restarting && st == kVTVideoDecoderNotAvailableNowErr) { a->vs = NULL; return -1; }
    if (st) { if (!a->red++) LOG("[RED] movie: VideoToolbox cannot create an AVC decode session (%d), outputting black frames", (int)st); a->vs = NULL; return 0; }
    CMVideoDimensions dm = CMVideoFormatDescriptionGetDimensions(a->fd);
    LOG("[movie] AVC: VideoToolbox decoding %d×%d, profile %d, reorder depth %d", dm.width, dm.height, a->nsps > 1 ? a->sps[1] : 0, a->depth);
    a->dirty = 0; return 1;
}
typedef struct { mavc *a; size_t len; int idr, picture; avc_slice slice; } au_ctx;
static void au_add(void *ctx, const uint8_t *nal, size_t n) {
    au_ctx *c = ctx; mavc *a = c->a; int t = nal[0] & 31;
    if (t == 7 || t == 8) { keep_ps(a, nal, n); return; }
    if (t == 9 || t == 10 || t == 11) return;   // access unit delimiter, end of sequence, end of stream (no VCL picture; VideoToolbox rejects a sample holding only 0x0a / 0x0b with -12909)
    if (t >= 1 && t <= 5) {
        avc_slice s = avc_read_slice(a, nal, n);
        if (!c->picture) c->slice = s;
        else if (!s.valid || s.frame != c->slice.frame || s.lsb != c->slice.lsb || s.bottom != c->slice.bottom ||
                 s.reference != c->slice.reference || s.idr != c->slice.idr || s.discard != c->slice.discard ||
                 s.long_term != c->slice.long_term || s.adaptive != c->slice.adaptive || s.mmco5 != c->slice.mmco5 ||
                 s.nmmco != c->slice.nmmco || (s.nmmco && memcmp(s.mmco, c->slice.mmco, (size_t)s.nmmco * sizeof s.mmco[0])))
            c->slice.valid = 0;
        c->picture = 1;
    }
    if (t == 5) c->idr = 1;
    if (n > SIZE_MAX - 4 || c->len > SIZE_MAX - 4 - n) return;
    size_t need = c->len + 4 + n;
    if (need > a->aucap) { size_t cap = need <= SIZE_MAX / 2 ? need * 2 : need; uint8_t *nb = realloc(a->au, cap); if (!nb) die("movie: AVC buffer allocation failed"); a->au = nb; a->aucap = cap; }
    uint8_t *o = a->au + c->len; o[0] = (uint8_t)(n >> 24); o[1] = (uint8_t)(n >> 16); o[2] = (uint8_t)(n >> 8); o[3] = (uint8_t)n;
    memcpy(o + 4, nal, n); c->len += 4 + n;
}
// PTS may restart when an MP4 loops without a Flush or EOS. Sorting all pictures
// by that time strands the previous loop's last `depth` pictures forever, so
// the next loop effectively has no reorder lookahead. An IDR starts a new coded
// sequence: previous pictures precede it, and only the current sequence needs
// lookahead. Keep them all; neither a timestamp clamp nor a playback delay is needed.
static void avc_picture_sequence(mavc *a, int idr) {
    if (idr && a->saw_picture) a->sequence++;
    a->saw_picture = 1;
}
int mavc_decode(mavc *a, const uint8_t *p, int n, int64_t pts_us) {
    if (!a || (n > 0 && !p)) return -1;
    au_ctx c = {a, 0};
    if (n > 0 && !each_nal(p, (size_t)n, au_add, &c)) { if (!a->red++) LOG("[RED] movie: AVC packet without an Annex B start code (%d bytes), not decoded", n); return -1; }
    if (!c.len) return 0;
    int restarting = a->restart;
    if (a->restart) {   // iOS invalidated the session and no replay could rebuild it: pictures before the next IDR refer to pictures that went with it, so none is decoded (no garbage: the last picture again); parameter sets are kept
        if (!c.idr) { if (c.picture) avc_still(a, pts_us); return 0; }
        a->restart = 0;
    }
    if (a->dirty || c.idr) { movie_vt_clear(&a->history); a->history.key = c.idr; }   // the replay history starts at an IDR picture, under the parameter sets in use
    avc_frame order = {.sequence = a->sequence};
    for (int again = 0, counted = 0;; again++) {
        int o = a->dirty || !a->vs ? open_session(a, restarting) : 1;
        if (o == -2) return 0;   // Stop / Flush / Finalize cancelled a wait for the app to become active
        if (o < 1 && restarting) a->restart = 1;   // no session for this IDR: the pictures after it still wait for the next one
        if (o < 0) { static int n; if (n++ < 8) LOG("[movie] AVC: VideoToolbox's decoder is not available yet (the app still inactive), restarting at the next IDR picture"); if (c.picture) avc_still(a, pts_us); return 0; }
        if (!o) { if (restarting && c.picture) avc_still(a, pts_us); return -1; }
        if (!counted) {   // once per packet, whatever a restart at this IDR picture repeats
            if (c.picture) { avc_picture_sequence(a, c.idr); order = avc_order_picture(a, &c.slice); }
            else order = (avc_frame){.sequence = a->sequence};
            counted = 1;
        }
        CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL;
        OSStatus st = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, c.len, NULL, NULL, 0, c.len, 0, &bb);
        if (!st) st = CMBlockBufferReplaceDataBytes(a->au, bb, 0, c.len);
        CMSampleTimingInfo ti = {kCMTimeInvalid, CMTimeMake(pts_us, 1000000), kCMTimeInvalid}; size_t ssz = c.len;
        if (!st) st = CMSampleBufferCreateReady(NULL, bb, a->fd, 1, 1, &ti, 1, &ssz, &sb);
        if (!st) {
            st = movie_vt_submit(&a->history, a->vs, sb, &order);   // synchronous, the picture is queued before this returns
            // iOS ended the hardware session while the app was in the background. Kept, it failed every later packet, across Flush and loops too (mavc_drop keeps the session).
            // A new session, waiting for the app to be active, takes the pictures since the last IDR without showing them, then this one: no picture lost, each with its time (upstream PR #2877)
            for (int tries = 0; st == kVTInvalidSessionErr && a->history.key && tries < 4; tries++) {
                int opened = open_session(a, 1);
                if (opened == -2) st = MOVIE_VT_CANCELLED;
                else if (opened == 1) {
                    st = movie_vt_replay(&a->history, a->vs);
                    if (!st) st = movie_vt_submit(&a->history, a->vs, sb, &order);
                } else break;   // no new session: movie_vt_restart below, or the red line
            }
            if (!st) movie_vt_remember(&a->history, sb);
        }
        if (sb) CFRelease(sb); if (bb) CFRelease(bb);
        if (st == MOVIE_VT_CANCELLED) return 0;
        // No replay was possible (no IDR since the session began, or no new session): only that error, and only with movie_vt_restart, a new session from the parameter sets kept,
        // at once when this is an IDR picture, else at the next one; pictures already queued stay (X1.0's restart, kept as the fallback)
        if (st == kVTInvalidSessionErr && movie_vt_restart()) {
            int now = !again && c.idr;
            close_session(a); a->restart = !now; restarting = 1; if (!now) avc_order_stop(a);
            if (++a->restarts <= 8) LOG("[movie] AVC: VideoToolbox's session was invalidated (the app was in the background), restarting %s (restart %d)", now ? "at this IDR picture" : "at the next IDR picture", a->restarts);
            if (now) continue;
            if (c.picture) avc_still(a, pts_us);
            return 0;
        }
        if (st) { avc_order_stop(a); if (!a->red++) LOG("[RED] movie: AVC decode submission failed (%d, first case)", (int)st); return -1; }
        return 0;
    }
}
void mavc_set_rgba(mavc *a) { if (!a->rgba) { a->rgba = 1; a->dirty = 1; } }
// BGRA picture → RGBA rows of w pixels (stride w * 4); a smaller picture is padded with opaque black, a larger one cropped
static void take_rgba(CVPixelBufferRef pb, uint8_t *dst, int w, int h) {
    if (!dst || w <= 0 || h <= 0) return;
    int pw = (int)CVPixelBufferGetWidth(pb), ph = (int)CVPixelBufferGetHeight(pb), cw = pw < w ? pw : w, chh = ph < h ? ph : h;
    const uint8_t *src = CVPixelBufferGetBaseAddress(pb); size_t ss = CVPixelBufferGetBytesPerRow(pb);
    if (!src || cw < 0 || chh < 0) cw = chh = 0;
    if (cw < w || chh < h) {
        const uint32_t blk = 0xff000000u;
#if defined(__aarch64__)
        const uint8x16_t vblk = vreinterpretq_u8_u32(vdupq_n_u32(blk));
#endif
        if (cw < w) {
            for (int r = 0; r < chh; r++) {
                uint8_t *o = dst + (size_t)r * (size_t)w * 4u;
                int x = cw;
#if defined(__aarch64__)
                for (; x + 4 <= w; x += 4) vst1q_u8(o + (size_t)x * 4u, vblk);
#endif
                for (; x < w; x++) memcpy(o + (size_t)x * 4u, &blk, 4);
            }
        }
        for (int r = chh; r < h; r++) {
            uint8_t *o = dst + (size_t)r * (size_t)w * 4u;
            int x = 0;
#if defined(__aarch64__)
            for (; x + 4 <= w; x += 4) vst1q_u8(o + (size_t)x * 4u, vblk);
#endif
            for (; x < w; x++) memcpy(o + (size_t)x * 4u, &blk, 4);
        }
    }
    void (*swizzle_fn)(uint8_t *, const uint8_t *, size_t) = dm_fast_swizzle_rb_u8;
    if (swizzle_fn && cw > 0 && chh > 0) {
        if (cw == w && ss == (size_t)w * 4u) {
            swizzle_fn(dst, src, (size_t)w * (size_t)chh);
        } else {
            for (int r = 0; r < chh; r++) {
                swizzle_fn(dst + (size_t)r * (size_t)w * 4u, src + (size_t)r * ss, (size_t)cw);
            }
        }
        return;
    }
    for (int r = 0; r < chh; r++) {
        const uint8_t *s = src + r * ss; uint8_t *o = dst + (size_t)r * w * 4; int x = 0;
        for (; x + 16 <= cw; x += 16) { uint8x16x4_t v = vld4q_u8(s + 4 * x); uint8x16_t t = v.val[0]; v.val[0] = v.val[2]; v.val[2] = t; vst4q_u8(o + 4 * x, v); }
        for (; x < cw; x++) { o[4 * x] = s[4 * x + 2]; o[4 * x + 1] = s[4 * x + 1]; o[4 * x + 2] = s[4 * x]; o[4 * x + 3] = 255; }
    }
}
int mavc_take(mavc *a, int flush, uint8_t *dst, int w, int h, int64_t *pts_us) {
    if (!a || !dst || w <= 0 || h <= 0 || !a->nq || (!flush && !mavc_ready(a))) return 0;
    CVPixelBufferRef pb = a->q[0].pb; if (pts_us) *pts_us = a->q[0].pts;
    if (movie_vt_restart()) { if (a->last) CVPixelBufferRelease(a->last); a->last = CVPixelBufferRetain(pb); if (a->q[0].pts > a->still_pts) a->still_pts = a->q[0].pts; }   // avc_still() shows it again
    memmove(a->q, a->q + 1, --a->nq * sizeof a->q[0]);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    if (a->rgba) { take_rgba(pb, dst, w, h); CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly); CVPixelBufferRelease(pb); return 1; }
    int pw = (int)CVPixelBufferGetWidthOfPlane(pb, 0), ph = (int)CVPixelBufferGetHeightOfPlane(pb, 0);
    const uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    int cw = pw < w ? pw : w, chh = ph < h ? ph : h;
    if (!y || !uv || cw < 0 || chh < 0) cw = chh = 0;
    if (cw < w || chh < h) { memset(dst, 16, (size_t)w * h); memset(dst + (size_t)w * h, 128, (size_t)w * h / 2); }
    for (int r = 0; r < chh; r++) memcpy(dst + (size_t)r * w, y + r * ys, (size_t)cw);
    size_t uvb = (size_t)((cw + 1) & ~1); if (uvb > (size_t)w) uvb = (size_t)w; if (uvb > uvs) uvb = uvs;   // interleaved U V: one byte per luma column
    for (int r = 0; r < (chh + 1) / 2 && r < h / 2; r++) memcpy(dst + (size_t)w * h + (size_t)r * w, uv + r * uvs, uvb);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(pb);
    return 1;
}
int mavc_take_pb(mavc *a, int flush, struct __CVBuffer **pb_out, int *bt709_out, int *full_out, int64_t *pts_us) {
    if (!a || !pb_out || !a->nq || (!flush && !mavc_ready(a))) return 0;
    CVPixelBufferRef pb = a->q[0].pb;
    if (pts_us) *pts_us = a->q[0].pts;
    if (movie_vt_restart()) {
        if (a->last) CVPixelBufferRelease(a->last);
        a->last = CVPixelBufferRetain(pb);
        if (a->q[0].pts > a->still_pts) a->still_pts = a->q[0].pts;
    }
    memmove(a->q, a->q + 1, --a->nq * sizeof a->q[0]);
    int ph = (int)CVPixelBufferGetHeightOfPlane(pb, 0);
    if (ph <= 0) ph = (int)CVPixelBufferGetHeight(pb);
    if (bt709_out) *bt709_out = mavc_bt709(a, ph);
    if (full_out) *full_out = (CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1 : 0;
    *pb_out = pb;
    return 1;
}
