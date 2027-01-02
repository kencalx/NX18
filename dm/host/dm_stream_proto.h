// Beam Stream v1 portable wire protocol, RFC 8439 ChaCha20-Poly1305 AEAD, replay window, XOR FEC,
// and Cauchy MDS GF(256) multi-parity burst FEC (NEON SIMD accelerated on ARM64).
// Pure C11 header (zero Apple framework dependencies) so Windows/Linux/Android Phase 3 clients share the exact wire format.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum {
    DM_STREAM_MAGIC        = 0x5331584Eu, // "NX1S" little-endian
    DM_STREAM_VERSION      = 1u,
    DM_STREAM_HDR_LEN      = 16u,
    DM_STREAM_TAG_LEN      = 16u,
    DM_STREAM_KEY_LEN      = 32u,
    DM_STREAM_NONCE_LEN    = 12u,
    DM_STREAM_MAX_FRAG     = 1150u,       // Keeps UDP datagram <= 1220 B (IPv6 / WireGuard / Tailscale safe)
    DM_STREAM_MAX_PACKET   = 1400u,
    DM_STREAM_MAX_TOUCHES  = 4u,
    DM_STREAM_MAX_PARAM_SETS = 16u,
    DM_STREAM_REPLAY_WORDS = 32u,         // 2048-packet sliding replay window (Wi-Fi A-MPDU & IDR burst safe)
    DM_STREAM_MAX_PEERS    = 4u,          // Slot 0 = primary/Apple TV, slots 1..3 = GameShare guests

    DM_STREAM_DIR_H2C      = 0x00433248u, // "H2C\0" host -> client nonce salt
    DM_STREAM_DIR_C2H      = 0x00483243u, // "C2H\0" client -> host nonce salt

    // Host -> Client packet types
    DM_SPKT_VIDEO_FRAG     = 0x01u,
    DM_SPKT_VIDEO_FEC      = 0x02u,
    DM_SPKT_AUDIO_OPUS     = 0x03u,
    DM_SPKT_HAPTICS        = 0x04u,
    DM_SPKT_VIDEO_CONFIG   = 0x05u,
    DM_SPKT_PONG           = 0x06u,
    DM_SPKT_VIDEO_FEC_RS   = 0x07u,

    // Client -> Host packet types
    DM_SPKT_INPUT          = 0x10u,
    DM_SPKT_FEEDBACK       = 0x11u,
    DM_SPKT_HELLO          = 0x12u,
    DM_SPKT_BYE            = 0x13u,
    DM_SPKT_PUNCH_REQ      = 0x14u,

    // Optional 1-byte HELLO capability flags (plen == 0 means legacy v1 client)
    DM_SHELLO_CAP_RS_FEC   = 0x01u,
    DM_SHELLO_CAP_ECN      = 0x02u,

    // Cauchy RS-FEC bounds
    DM_STREAM_RS_MAX_DATA   = 16u,
    DM_STREAM_RS_MAX_PARITY = 4u,

    // Video codec IDs
    DM_SCODEC_H264         = 1u,
    DM_SCODEC_HEVC         = 2u,
    DM_SCODEC_AV1          = 3u,

    // Header flags
    DM_SFLAG_KEYFRAME      = 1u << 0,
    DM_SFLAG_HDR10         = 1u << 1,
    DM_SFLAG_10BIT         = 1u << 2,
    DM_SFLAG_END_OF_FRAME  = 1u << 3,
    DM_SFLAG_AUDIO_PCM     = 1u << 4,

    // Feedback flags (bits 16..23 carry ECN-CE permille / 4, range 0..250)
    DM_SFB_REQ_IDR         = 1u << 0,
    DM_SFB_SUPPORTS_RS_FEC = 1u << 1,
    DM_SFB_ECN_CE          = 1u << 2,
    DM_SFB_ECN_CE_SHIFT    = 16u,
    DM_SFB_ECN_CE_MASK     = 0xFFu << 16,
};

typedef struct {
    uint32_t magic;
    uint8_t  version;
    uint8_t  type;
    uint16_t flags;
    uint64_t seq;
} dm_stream_hdr;

typedef struct {
    uint64_t max_seq;
    uint64_t words[DM_STREAM_REPLAY_WORDS]; // Bit i = (max_seq - i) seen, 0 <= i < 2048
    int      initialized;
} dm_stream_replay_win;

typedef struct {
    uint8_t  codec;
    uint8_t  reserved;
    uint16_t width;
    uint16_t height;
    uint16_t fps;
    uint8_t  ps_count;
    uint8_t  flags;
    uint16_t ps_lens[DM_STREAM_MAX_PARAM_SETS];
    const uint8_t *ps_data[DM_STREAM_MAX_PARAM_SETS];
} dm_stream_video_config;

typedef struct {
    uint32_t frame_id;
    uint16_t frag_idx;
    uint16_t frag_count;
    uint32_t pts_us;
    uint16_t data_len;
    const uint8_t *data;
} dm_stream_video_frag;

typedef struct {
    uint32_t frame_id;
    uint16_t group_start;
    uint16_t group_count;
    uint16_t len_xor;
    uint16_t parity_len;
    const uint8_t *parity;
} dm_stream_video_fec;

typedef struct {
    uint32_t frame_id;
    uint16_t group_start;
    uint8_t  group_count;   // 2..16
    uint8_t  parity_idx;    // 0..3
    uint8_t  parity_count;  // 1..4
    uint8_t  reserved;
    uint16_t shard_len;     // 2 + max_frag_len
    const uint8_t *parity;
} dm_stream_video_fec_rs;

typedef struct {
    uint8_t  family;        // 4 (IPv4) or 6 (IPv6)
    uint8_t  slot;          // 0..3
    uint16_t port;          // host byte order (encoded BE on wire)
    uint8_t  addr[16];      // IPv4 in bytes [0..3], IPv6 in bytes [0..15]
} dm_stream_punch_req;

typedef struct {
    uint32_t seq;
    uint32_t pts_us;
    uint16_t frames;
    uint16_t data_len;
    const uint8_t *data;
} dm_stream_audio_pkt;

typedef struct {
    uint8_t  player;
    uint8_t  reserved[3];
    uint32_t epoch;
    float    amp_low[2];
    float    freq_low[2];
    float    amp_high[2];
    float    freq_high[2];
} dm_stream_haptics_pkt;

typedef struct {
    uint8_t id;
    float   x;
    float   y;
} dm_stream_touch_pt;

typedef struct {
    uint64_t buttons;
    int32_t  lx, ly, rx, ry;
    uint8_t  has_motion;
    uint8_t  touch_count;
    uint8_t  player_idx;
    uint8_t  reserved;
    float    acc[3];
    float    rot[3];
    dm_stream_touch_pt touches[DM_STREAM_MAX_TOUCHES];
} dm_stream_input_pkt;

typedef struct {
    uint32_t last_frame_id;
    uint32_t rtt_us;
    uint32_t loss_ppm;
    uint32_t decode_us;
    uint32_t flags;
    uint32_t client_ts_us;
} dm_stream_feedback_pkt;

// ---- Explicit little-endian helpers ----

static inline uint16_t dm_srd_u16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}
static inline uint32_t dm_srd_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static inline uint64_t dm_srd_u64(const uint8_t *p) {
    return (uint64_t)dm_srd_u32(p) | ((uint64_t)dm_srd_u32(p + 4) << 32);
}
static inline float dm_srd_f32(const uint8_t *p) {
    uint32_t u = dm_srd_u32(p);
    float f;
    memcpy(&f, &u, sizeof f);
    return f;
}
static inline void dm_swr_u16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
}
static inline void dm_swr_u32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}
static inline void dm_swr_u64(uint8_t *p, uint64_t v) {
    dm_swr_u32(p, (uint32_t)(v & 0xFFFFFFFFu));
    dm_swr_u32(p + 4, (uint32_t)(v >> 32));
}
static inline void dm_swr_f32(uint8_t *p, float f) {
    uint32_t u;
    memcpy(&u, &f, sizeof u);
    dm_swr_u32(p, u);
}

// ---- RFC 8439 ChaCha20-Poly1305 AEAD ----

static inline uint32_t dm_cc_rotl(uint32_t v, int n) {
    return (v << n) | (v >> (32 - n));
}

#define DM_CC_QR(a, b, c, d) do { \
    (a) += (b); (d) ^= (a); (d) = dm_cc_rotl((d), 16); \
    (c) += (d); (b) ^= (c); (b) = dm_cc_rotl((b), 12); \
    (a) += (b); (d) ^= (a); (d) = dm_cc_rotl((d), 8);  \
    (c) += (d); (b) ^= (c); (b) = dm_cc_rotl((b), 7);  \
} while (0)

static inline void dm_chacha20_block(const uint8_t key[32], uint32_t counter,
                                     const uint8_t nonce[12], uint8_t out[64]) {
    uint32_t st[16] = {
        0x61707865u, 0x3320646eu, 0x79622d32u, 0x6b206574u,
        dm_srd_u32(key + 0),  dm_srd_u32(key + 4),  dm_srd_u32(key + 8),  dm_srd_u32(key + 12),
        dm_srd_u32(key + 16), dm_srd_u32(key + 20), dm_srd_u32(key + 24), dm_srd_u32(key + 28),
        counter,
        dm_srd_u32(nonce + 0), dm_srd_u32(nonce + 4), dm_srd_u32(nonce + 8)
    };
    uint32_t w[16];
    memcpy(w, st, sizeof w);
    for (int i = 0; i < 10; i++) {
        DM_CC_QR(w[0], w[4], w[8],  w[12]);
        DM_CC_QR(w[1], w[5], w[9],  w[13]);
        DM_CC_QR(w[2], w[6], w[10], w[14]);
        DM_CC_QR(w[3], w[7], w[11], w[15]);
        DM_CC_QR(w[0], w[5], w[10], w[15]);
        DM_CC_QR(w[1], w[6], w[11], w[12]);
        DM_CC_QR(w[2], w[7], w[8],  w[13]);
        DM_CC_QR(w[3], w[4], w[9],  w[14]);
    }
    for (int i = 0; i < 16; i++) dm_swr_u32(out + i * 4, w[i] + st[i]);
}

#undef DM_CC_QR

static inline void dm_stream_memzero(void *p, size_t n) {
    if (!p || n == 0) return;
    volatile uint8_t *v = (volatile uint8_t *)p;
    while (n--) *v++ = 0;
}

#if defined(__aarch64__) && defined(__ARM_NEON) && (!defined(__BYTE_ORDER__) || __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)
static inline uint32x4_t dm_cc_rotl16_q(uint32x4_t v) {
    return vreinterpretq_u32_u16(vrev32q_u16(vreinterpretq_u16_u32(v)));
}

#define DM_CC_ROTL_Q(v, n) veorq_u32(vshlq_n_u32((v), (n)), vshrq_n_u32((v), 32 - (n)))

#define DM_CC_QR_Q(a, b, c, d) do { \
    (a) = vaddq_u32((a), (b)); (d) = veorq_u32((d), (a)); (d) = dm_cc_rotl16_q((d)); \
    (c) = vaddq_u32((c), (d)); (b) = veorq_u32((b), (c)); (b) = DM_CC_ROTL_Q((b), 12); \
    (a) = vaddq_u32((a), (b)); (d) = veorq_u32((d), (a)); (d) = DM_CC_ROTL_Q((d), 8); \
    (c) = vaddq_u32((c), (d)); (b) = veorq_u32((b), (c)); (b) = DM_CC_ROTL_Q((b), 7); \
} while (0)

static inline void dm_cc_xor_transpose4(uint32x4_t r0, uint32x4_t r1, uint32x4_t r2, uint32x4_t r3,
                                        const uint8_t *in, uint8_t *out, size_t word_off) {
    uint32x4_t t0 = vtrn1q_u32(r0, r1);
    uint32x4_t t1 = vtrn2q_u32(r0, r1);
    uint32x4_t t2 = vtrn1q_u32(r2, r3);
    uint32x4_t t3 = vtrn2q_u32(r2, r3);

    uint8x16_t b0 = vreinterpretq_u8_u64(vtrn1q_u64(vreinterpretq_u64_u32(t0), vreinterpretq_u64_u32(t2)));
    uint8x16_t b1 = vreinterpretq_u8_u64(vtrn1q_u64(vreinterpretq_u64_u32(t1), vreinterpretq_u64_u32(t3)));
    uint8x16_t b2 = vreinterpretq_u8_u64(vtrn2q_u64(vreinterpretq_u64_u32(t0), vreinterpretq_u64_u32(t2)));
    uint8x16_t b3 = vreinterpretq_u8_u64(vtrn2q_u64(vreinterpretq_u64_u32(t1), vreinterpretq_u64_u32(t3)));

    vst1q_u8(out + 0 * 64 + word_off, veorq_u8(vld1q_u8(in + 0 * 64 + word_off), b0));
    vst1q_u8(out + 1 * 64 + word_off, veorq_u8(vld1q_u8(in + 1 * 64 + word_off), b1));
    vst1q_u8(out + 2 * 64 + word_off, veorq_u8(vld1q_u8(in + 2 * 64 + word_off), b2));
    vst1q_u8(out + 3 * 64 + word_off, veorq_u8(vld1q_u8(in + 3 * 64 + word_off), b3));
}

static inline size_t dm_chacha20_xor_neon4(const uint8_t key[32], uint32_t *counter_io,
                                           const uint8_t nonce[12], const uint8_t *in,
                                           size_t len, uint8_t *out) {
    uint32x4_t c0 = vdupq_n_u32(0x61707865u), c1 = vdupq_n_u32(0x3320646eu);
    uint32x4_t c2 = vdupq_n_u32(0x79622d32u), c3 = vdupq_n_u32(0x6b206574u);
    uint32x4_t k0 = vdupq_n_u32(dm_srd_u32(key + 0)),  k1 = vdupq_n_u32(dm_srd_u32(key + 4));
    uint32x4_t k2 = vdupq_n_u32(dm_srd_u32(key + 8)),  k3 = vdupq_n_u32(dm_srd_u32(key + 12));
    uint32x4_t k4 = vdupq_n_u32(dm_srd_u32(key + 16)), k5 = vdupq_n_u32(dm_srd_u32(key + 20));
    uint32x4_t k6 = vdupq_n_u32(dm_srd_u32(key + 24)), k7 = vdupq_n_u32(dm_srd_u32(key + 28));
    uint32x4_t n0 = vdupq_n_u32(dm_srd_u32(nonce + 0));
    uint32x4_t n1 = vdupq_n_u32(dm_srd_u32(nonce + 4));
    uint32x4_t n2 = vdupq_n_u32(dm_srd_u32(nonce + 8));

    static const uint32_t lane_inc[4] = { 0u, 1u, 2u, 3u };
    uint32x4_t inc = vld1q_u32(lane_inc);
    uint32_t ctr = *counter_io;
    size_t off = 0;

    while (off + 256 <= len) {
        uint32x4_t vctr = vaddq_u32(vdupq_n_u32(ctr), inc);
        uint32x4_t x0 = c0, x1 = c1, x2 = c2, x3 = c3;
        uint32x4_t x4 = k0, x5 = k1, x6 = k2, x7 = k3;
        uint32x4_t x8 = k4, x9 = k5, x10 = k6, x11 = k7;
        uint32x4_t x12 = vctr, x13 = n0, x14 = n1, x15 = n2;

        for (int i = 0; i < 10; i++) {
            DM_CC_QR_Q(x0, x4, x8,  x12);
            DM_CC_QR_Q(x1, x5, x9,  x13);
            DM_CC_QR_Q(x2, x6, x10, x14);
            DM_CC_QR_Q(x3, x7, x11, x15);
            DM_CC_QR_Q(x0, x5, x10, x15);
            DM_CC_QR_Q(x1, x6, x11, x12);
            DM_CC_QR_Q(x2, x7, x8,  x13);
            DM_CC_QR_Q(x3, x4, x9,  x14);
        }

        dm_cc_xor_transpose4(vaddq_u32(x0, c0), vaddq_u32(x1, c1), vaddq_u32(x2, c2), vaddq_u32(x3, c3), in + off, out + off, 0);
        dm_cc_xor_transpose4(vaddq_u32(x4, k0), vaddq_u32(x5, k1), vaddq_u32(x6, k2), vaddq_u32(x7, k3), in + off, out + off, 16);
        dm_cc_xor_transpose4(vaddq_u32(x8, k4), vaddq_u32(x9, k5), vaddq_u32(x10, k6), vaddq_u32(x11, k7), in + off, out + off, 32);
        dm_cc_xor_transpose4(vaddq_u32(x12, vctr), vaddq_u32(x13, n0), vaddq_u32(x14, n1), vaddq_u32(x15, n2), in + off, out + off, 48);

        ctr += 4u;
        off += 256;
    }
    *counter_io = ctr;
    return off;
}
#undef DM_CC_QR_Q
#undef DM_CC_ROTL_Q
#endif

static inline void dm_chacha20_xor(const uint8_t key[32], uint32_t counter,
                                   const uint8_t nonce[12], const uint8_t *in,
                                   size_t len, uint8_t *out) {
    size_t off = 0;
#if defined(__aarch64__) && defined(__ARM_NEON) && (!defined(__BYTE_ORDER__) || __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)
    if (len >= 256) {
        off = dm_chacha20_xor_neon4(key, &counter, nonce, in, len, out);
    }
#endif
    uint8_t blk[64];
    while (off < len) {
        dm_chacha20_block(key, counter++, nonce, blk);
        size_t n = len - off;
        if (n > 64) n = 64;
        for (size_t i = 0; i < n; i++) out[off + i] = in[off + i] ^ blk[i];
        off += n;
    }
    dm_stream_memzero(blk, sizeof blk);
}

static inline void dm_stream_derive_slot_key(const uint8_t master_key[32],
                                             uint8_t slot,
                                             uint8_t out_key[32]) {
    if (slot == 0) {
        memcpy(out_key, master_key, 32);
        return;
    }
    static const uint8_t nonce[12] = { 'N','X','1','8','G','A','M','E','S','H','A','R' };
    uint8_t blk[64];
    dm_chacha20_block(master_key, 0x47534830u + (uint32_t)slot, nonce, blk);
    memcpy(out_key, blk, 32);
    dm_stream_memzero(blk, sizeof blk);
}

// Poly1305 (RFC 8439 §2.5, radix 2^26 portable 32/64-bit arithmetic)
typedef struct {
    uint32_t r[5];
    uint32_t h[5];
    uint32_t pad[4];
    uint8_t  buf[16];
    size_t   buf_len;
} dm_poly1305_ctx;

static inline void dm_poly1305_init(dm_poly1305_ctx *st, const uint8_t key[32]) {
    memset(st, 0, sizeof *st);
    st->r[0] = (dm_srd_u32(&key[0])     ) & 0x3ffffffu;
    st->r[1] = (dm_srd_u32(&key[3]) >> 2) & 0x3ffff03u;
    st->r[2] = (dm_srd_u32(&key[6]) >> 4) & 0x3ffc0ffu;
    st->r[3] = (dm_srd_u32(&key[9]) >> 6) & 0x3f03fffu;
    st->r[4] = (dm_srd_u32(&key[12]) >> 8) & 0x00fffffu;
    st->pad[0] = dm_srd_u32(&key[16]);
    st->pad[1] = dm_srd_u32(&key[20]);
    st->pad[2] = dm_srd_u32(&key[24]);
    st->pad[3] = dm_srd_u32(&key[28]);
}

static inline void dm_poly1305_blocks(dm_poly1305_ctx *st, const uint8_t *m, size_t bytes, int final) {
    uint32_t hibit = final ? 0u : (1u << 24);
    uint32_t r0 = st->r[0], r1 = st->r[1], r2 = st->r[2], r3 = st->r[3], r4 = st->r[4];
    uint32_t s1 = r1 * 5u, s2 = r2 * 5u, s3 = r3 * 5u, s4 = r4 * 5u;
    uint32_t h0 = st->h[0], h1 = st->h[1], h2 = st->h[2], h3 = st->h[3], h4 = st->h[4];
    while (bytes >= 16) {
        h0 += (dm_srd_u32(&m[0])     ) & 0x3ffffffu;
        h1 += (dm_srd_u32(&m[3]) >> 2) & 0x3ffffffu;
        h2 += (dm_srd_u32(&m[6]) >> 4) & 0x3ffffffu;
        h3 += (dm_srd_u32(&m[9]) >> 6) & 0x3ffffffu;
        h4 += (dm_srd_u32(&m[12]) >> 8) | hibit;

        uint64_t d0 = (uint64_t)h0*r0 + (uint64_t)h1*s4 + (uint64_t)h2*s3 + (uint64_t)h3*s2 + (uint64_t)h4*s1;
        uint64_t d1 = (uint64_t)h0*r1 + (uint64_t)h1*r0 + (uint64_t)h2*s4 + (uint64_t)h3*s3 + (uint64_t)h4*s2;
        uint64_t d2 = (uint64_t)h0*r2 + (uint64_t)h1*r1 + (uint64_t)h2*r0 + (uint64_t)h3*s4 + (uint64_t)h4*s3;
        uint64_t d3 = (uint64_t)h0*r3 + (uint64_t)h1*r2 + (uint64_t)h2*r1 + (uint64_t)h3*r0 + (uint64_t)h4*s4;
        uint64_t d4 = (uint64_t)h0*r4 + (uint64_t)h1*r3 + (uint64_t)h2*r2 + (uint64_t)h3*r1 + (uint64_t)h4*r0;

        uint32_t c;
        c = (uint32_t)(d0 >> 26); h0 = (uint32_t)d0 & 0x3ffffffu; d1 += c;
        c = (uint32_t)(d1 >> 26); h1 = (uint32_t)d1 & 0x3ffffffu; d2 += c;
        c = (uint32_t)(d2 >> 26); h2 = (uint32_t)d2 & 0x3ffffffu; d3 += c;
        c = (uint32_t)(d3 >> 26); h3 = (uint32_t)d3 & 0x3ffffffu; d4 += c;
        c = (uint32_t)(d4 >> 26); h4 = (uint32_t)d4 & 0x3ffffffu; h0 += c * 5u;
        c = h0 >> 26;             h0 &= 0x3ffffffu;               h1 += c;

        m += 16;
        bytes -= 16;
    }
    st->h[0] = h0; st->h[1] = h1; st->h[2] = h2; st->h[3] = h3; st->h[4] = h4;
}

static inline void dm_poly1305_update(dm_poly1305_ctx *st, const uint8_t *m, size_t len) {
    if (st->buf_len > 0) {
        size_t want = 16 - st->buf_len;
        if (want > len) want = len;
        memcpy(st->buf + st->buf_len, m, want);
        m += want;
        len -= want;
        st->buf_len += want;
        if (st->buf_len == 16) {
            dm_poly1305_blocks(st, st->buf, 16, 0);
            st->buf_len = 0;
        }
    }
    if (len >= 16) {
        size_t bulk = len & ~(size_t)15u;
        dm_poly1305_blocks(st, m, bulk, 0);
        m += bulk;
        len -= bulk;
    }
    if (len > 0) {
        memcpy(st->buf, m, len);
        st->buf_len = len;
    }
}

static inline void dm_poly1305_pad16(dm_poly1305_ctx *st, size_t len) {
    static const uint8_t z[16] = {0};
    size_t rem = len & 15u;
    if (rem) dm_poly1305_update(st, z, 16 - rem);
}

static inline void dm_poly1305_finish(dm_poly1305_ctx *st, uint8_t mac[16]) {
    if (st->buf_len > 0) {
        st->buf[st->buf_len++] = 1;
        while (st->buf_len < 16) st->buf[st->buf_len++] = 0;
        dm_poly1305_blocks(st, st->buf, 16, 1);
        st->buf_len = 0;
    }
    uint32_t h0 = st->h[0], h1 = st->h[1], h2 = st->h[2], h3 = st->h[3], h4 = st->h[4];
    uint32_t c;
    c = h1 >> 26; h1 &= 0x3ffffffu; h2 += c;
    c = h2 >> 26; h2 &= 0x3ffffffu; h3 += c;
    c = h3 >> 26; h3 &= 0x3ffffffu; h4 += c;
    c = h4 >> 26; h4 &= 0x3ffffffu; h0 += c * 5u;
    c = h0 >> 26; h0 &= 0x3ffffffu; h1 += c;

    uint32_t g0 = h0 + 5u; c = g0 >> 26; g0 &= 0x3ffffffu;
    uint32_t g1 = h1 + c;  c = g1 >> 26; g1 &= 0x3ffffffu;
    uint32_t g2 = h2 + c;  c = g2 >> 26; g2 &= 0x3ffffffu;
    uint32_t g3 = h3 + c;  c = g3 >> 26; g3 &= 0x3ffffffu;
    uint32_t g4 = h4 + c - (1u << 26);

    uint32_t mask = (g4 >> 31) - 1u;
    g0 &= mask; g1 &= mask; g2 &= mask; g3 &= mask; g4 &= mask;
    mask = ~mask;
    h0 = (h0 & mask) | g0;
    h1 = (h1 & mask) | g1;
    h2 = (h2 & mask) | g2;
    h3 = (h3 & mask) | g3;
    h4 = (h4 & mask) | g4;

    uint64_t f;
    f = (uint64_t)((h0      ) | (h1 << 26)) + st->pad[0]; uint32_t o0 = (uint32_t)f;
    f = (uint64_t)((h1 >>  6) | (h2 << 20)) + st->pad[1] + (f >> 32); uint32_t o1 = (uint32_t)f;
    f = (uint64_t)((h2 >> 12) | (h3 << 14)) + st->pad[2] + (f >> 32); uint32_t o2 = (uint32_t)f;
    f = (uint64_t)((h3 >> 18) | (h4 <<  8)) + st->pad[3] + (f >> 32); uint32_t o3 = (uint32_t)f;
    dm_swr_u32(mac + 0,  o0);
    dm_swr_u32(mac + 4,  o1);
    dm_swr_u32(mac + 8,  o2);
    dm_swr_u32(mac + 12, o3);
    dm_stream_memzero(st, sizeof *st);
}

static inline void dm_poly1305_aead_tag(const uint8_t poly_key[32],
                                        const uint8_t *aad, size_t aad_len,
                                        const uint8_t *ct, size_t ct_len,
                                        uint8_t tag[16]) {
    dm_poly1305_ctx p;
    dm_poly1305_init(&p, poly_key);
    if (aad_len) {
        dm_poly1305_update(&p, aad, aad_len);
        dm_poly1305_pad16(&p, aad_len);
    }
    if (ct_len) {
        dm_poly1305_update(&p, ct, ct_len);
        dm_poly1305_pad16(&p, ct_len);
    }
    uint8_t lens[16];
    dm_swr_u64(lens, (uint64_t)aad_len);
    dm_swr_u64(lens + 8, (uint64_t)ct_len);
    dm_poly1305_update(&p, lens, 16);
    dm_poly1305_finish(&p, tag);
}

static inline void dm_chacha20_poly1305_seal(const uint8_t key[32],
                                             const uint8_t nonce[12],
                                             const uint8_t *aad, size_t aad_len,
                                             const uint8_t *pt, size_t pt_len,
                                             uint8_t *ct_out, uint8_t tag_out[16]) {
    uint8_t poly_blk[64];
    dm_chacha20_block(key, 0, nonce, poly_blk);
    if (pt_len) dm_chacha20_xor(key, 1, nonce, pt, pt_len, ct_out);
    dm_poly1305_aead_tag(poly_blk, aad, aad_len, ct_out, pt_len, tag_out);
    dm_stream_memzero(poly_blk, sizeof poly_blk);
}

static inline int dm_chacha20_poly1305_open(const uint8_t key[32],
                                            const uint8_t nonce[12],
                                            const uint8_t *aad, size_t aad_len,
                                            const uint8_t *ct, size_t ct_len,
                                            const uint8_t tag[16], uint8_t *pt_out) {
    uint8_t poly_blk[64];
    uint8_t calc[16];
    dm_chacha20_block(key, 0, nonce, poly_blk);
    dm_poly1305_aead_tag(poly_blk, aad, aad_len, ct, ct_len, calc);
    dm_stream_memzero(poly_blk, sizeof poly_blk);
    uint8_t diff = 0;
    for (int i = 0; i < 16; i++) diff |= (uint8_t)(calc[i] ^ tag[i]);
    if (diff != 0) return 0;
    if (ct_len) dm_chacha20_xor(key, 1, nonce, ct, ct_len, pt_out);
    return 1;
}

static inline void dm_stream_make_nonce(uint32_t dir_salt, uint64_t seq, uint8_t nonce[12]) {
    dm_swr_u32(nonce, dir_salt);
    dm_swr_u64(nonce + 4, seq);
}

static inline size_t dm_stream_pack(const uint8_t key[32], uint32_t dir_salt,
                                    uint8_t pkt_type, uint16_t flags, uint64_t seq,
                                    const uint8_t *payload, size_t payload_len,
                                    uint8_t *out_buf, size_t out_cap) {
    if (!key || !out_buf || (payload_len && !payload) || seq == 0) return 0;
    if (out_cap < DM_STREAM_HDR_LEN + DM_STREAM_TAG_LEN ||
        payload_len > out_cap - (DM_STREAM_HDR_LEN + DM_STREAM_TAG_LEN)) return 0;
    size_t total = DM_STREAM_HDR_LEN + payload_len + DM_STREAM_TAG_LEN;
    dm_swr_u32(out_buf + 0, DM_STREAM_MAGIC);
    out_buf[4] = (uint8_t)DM_STREAM_VERSION;
    out_buf[5] = pkt_type;
    dm_swr_u16(out_buf + 6, flags);
    dm_swr_u64(out_buf + 8, seq);
    uint8_t nonce[12];
    dm_stream_make_nonce(dir_salt, seq, nonce);
    dm_chacha20_poly1305_seal(key, nonce, out_buf, DM_STREAM_HDR_LEN,
                              payload, payload_len,
                              out_buf + DM_STREAM_HDR_LEN,
                              out_buf + DM_STREAM_HDR_LEN + payload_len);
    return total;
}

static inline int dm_stream_unpack(const uint8_t key[32], uint32_t dir_salt,
                                   const uint8_t *pkt, size_t pkt_len,
                                   dm_stream_hdr *out_hdr,
                                   uint8_t *out_payload, size_t out_cap,
                                   size_t *out_payload_len) {
    if (!key || !pkt || !out_hdr || pkt_len < DM_STREAM_HDR_LEN + DM_STREAM_TAG_LEN) return 0;
    uint32_t magic = dm_srd_u32(pkt + 0);
    uint8_t ver = pkt[4];
    if (magic != DM_STREAM_MAGIC || ver != DM_STREAM_VERSION) return 0;
    uint64_t seq = dm_srd_u64(pkt + 8);
    if (seq == 0) return 0;
    size_t plen = pkt_len - DM_STREAM_HDR_LEN - DM_STREAM_TAG_LEN;
    if (plen > out_cap || (plen && !out_payload)) return 0;
    uint8_t nonce[12];
    dm_stream_make_nonce(dir_salt, seq, nonce);
    if (!dm_chacha20_poly1305_open(key, nonce, pkt, DM_STREAM_HDR_LEN,
                                   pkt + DM_STREAM_HDR_LEN, plen,
                                   pkt + DM_STREAM_HDR_LEN + plen,
                                   out_payload)) {
        return 0;
    }
    out_hdr->magic = magic;
    out_hdr->version = ver;
    out_hdr->type = pkt[5];
    out_hdr->flags = dm_srd_u16(pkt + 6);
    out_hdr->seq = seq;
    if (out_payload_len) *out_payload_len = plen;
    return 1;
}

// ---- 2048-bit Sliding Replay Window ----

static inline void dm_stream_replay_shift(uint64_t words[DM_STREAM_REPLAY_WORDS], uint64_t diff) {
    if (diff >= (uint64_t)DM_STREAM_REPLAY_WORDS * 64ULL) {
        memset(words, 0, sizeof(uint64_t) * DM_STREAM_REPLAY_WORDS);
        return;
    }
    unsigned wshift = (unsigned)(diff / 64ULL);
    unsigned bshift = (unsigned)(diff % 64ULL);
    if (wshift > 0) {
        for (int i = (int)DM_STREAM_REPLAY_WORDS - 1; i >= (int)wshift; i--) {
            words[i] = words[i - (int)wshift];
        }
        for (unsigned i = 0; i < wshift; i++) words[i] = 0ULL;
    }
    if (bshift > 0) {
        for (int i = (int)DM_STREAM_REPLAY_WORDS - 1; i > 0; i--) {
            words[i] = (words[i] << bshift) | (words[i - 1] >> (64u - bshift));
        }
        words[0] <<= bshift;
    }
}

static inline int dm_stream_replay_check(dm_stream_replay_win *w, uint64_t seq) {
    if (!w || seq == 0) return 0;
    if (!w->initialized) {
        memset(w, 0, sizeof *w);
        w->initialized = 1;
        w->max_seq = seq;
        w->words[0] = 1ULL;
        return 1;
    }
    if (seq > w->max_seq) {
        uint64_t diff = seq - w->max_seq;
        dm_stream_replay_shift(w->words, diff);
        w->words[0] |= 1ULL;
        w->max_seq = seq;
        return 1;
    }
    uint64_t diff = w->max_seq - seq;
    if (diff >= (uint64_t)DM_STREAM_REPLAY_WORDS * 64ULL) return 0;
    unsigned wi = (unsigned)(diff / 64ULL);
    uint64_t bit = 1ULL << (unsigned)(diff % 64ULL);
    if (w->words[wi] & bit) return 0;
    w->words[wi] |= bit;
    return 1;
}

// ---- Single-Packet XOR FEC ----

static inline void dm_stream_fec_xor_encode(const uint8_t *const *frags,
                                            const uint16_t *lens, int count,
                                            uint8_t *parity_out,
                                            uint16_t *parity_max_len,
                                            uint16_t *len_xor_out) {
    if (parity_max_len) *parity_max_len = 0;
    if (len_xor_out) *len_xor_out = 0;
    if (!frags || !lens || !parity_out || !parity_max_len || !len_xor_out || count <= 0) return;
    uint16_t max_len = 0, lx = 0;
    for (int i = 0; i < count; i++) {
        if (lens[i] > 0 && !frags[i]) return;
        if (lens[i] > max_len) max_len = lens[i];
        lx ^= lens[i];
    }
    if (max_len > 0) memset(parity_out, 0, max_len);
    for (int i = 0; i < count; i++) {
        const uint8_t *src = frags[i];
        uint16_t n = lens[i];
        for (uint16_t j = 0; j < n; j++) parity_out[j] ^= src[j];
    }
    *parity_max_len = max_len;
    *len_xor_out = lx;
}

static inline int dm_stream_fec_xor_recover(const uint8_t *const *present_frags,
                                            const uint16_t *present_lens,
                                            int count, int missing_idx,
                                            const uint8_t *parity, uint16_t parity_len,
                                            uint16_t len_xor, uint8_t *recovered_out,
                                            uint16_t *recovered_len_out) {
    if (!present_frags || !present_lens || count <= 0 ||
        missing_idx < 0 || missing_idx >= count || !parity || !recovered_out || !recovered_len_out) return 0;
    uint16_t rec_len = len_xor;
    for (int i = 0; i < count; i++) {
        if (i == missing_idx) continue;
        if (!present_frags[i]) return 0;
        rec_len ^= present_lens[i];
    }
    if (rec_len > parity_len) return 0;
    memcpy(recovered_out, parity, rec_len);
    for (int i = 0; i < count; i++) {
        if (i == missing_idx) continue;
        uint16_t n = present_lens[i];
        if (n > rec_len) n = rec_len;
        const uint8_t *src = present_frags[i];
        for (uint16_t j = 0; j < n; j++) recovered_out[j] ^= src[j];
    }
    *recovered_len_out = rec_len;
    return 1;
}

// ---- Cauchy MDS Erasure Codec over GF(2^8) (poly 0x11D, generator 2) ----

static inline uint8_t dm_gf256_mul(uint8_t a, uint8_t b) {
    uint8_t p = 0;
    for (int i = 0; i < 8; i++) {
        if (b & 1u) p ^= a;
        uint8_t hi = (uint8_t)(a & 0x80u);
        a = (uint8_t)(a << 1);
        if (hi) a ^= 0x1Du;
        b >>= 1;
    }
    return p;
}

static inline uint8_t dm_gf256_inv(uint8_t x) {
    if (x == 0) return 0;
    // x^254 in GF(2^8) = x^(-1) via square-and-multiply (254 = 0b11111110).
    uint8_t res = 1;
    uint8_t cur = x;
    uint8_t exp = 254;
    while (exp > 0) {
        if (exp & 1u) res = dm_gf256_mul(res, cur);
        cur = dm_gf256_mul(cur, cur);
        exp >>= 1;
    }
    return res;
}

static inline uint8_t dm_gf256_cauchy_coeff(uint8_t parity_idx, uint8_t data_idx) {
    // Disjoint row/col offsets (0x80+r vs c in 0..15) guarantee non-zero, invertible Cauchy submatrices.
    return dm_gf256_inv((uint8_t)((uint8_t)(0x80u + parity_idx) ^ data_idx));
}

static inline void dm_gf256_mul_add_region_scalar(uint8_t *dst, const uint8_t *src, uint8_t coeff, size_t len) {
    if (coeff == 0 || len == 0) return;
    if (coeff == 1) {
        for (size_t i = 0; i < len; i++) dst[i] ^= src[i];
        return;
    }
    uint8_t lo[16], hi[16];
    for (uint8_t i = 0; i < 16; i++) {
        lo[i] = dm_gf256_mul(coeff, i);
        hi[i] = dm_gf256_mul(coeff, (uint8_t)(i << 4));
    }
    for (size_t i = 0; i < len; i++) {
        uint8_t v = src[i];
        dst[i] ^= (uint8_t)(lo[v & 0x0Fu] ^ hi[v >> 4]);
    }
}

static inline void dm_gf256_mul_add_region(uint8_t *dst, const uint8_t *src, uint8_t coeff, size_t len) {
    if (coeff == 0 || len == 0) return;
#if defined(__aarch64__) && defined(__ARM_NEON)
    if (coeff == 1) {
        size_t i = 0;
        for (; i + 16 <= len; i += 16) {
            vst1q_u8(dst + i, veorq_u8(vld1q_u8(dst + i), vld1q_u8(src + i)));
        }
        for (; i < len; i++) dst[i] ^= src[i];
        return;
    }
    uint8_t lo[16], hi[16];
    for (uint8_t j = 0; j < 16; j++) {
        lo[j] = dm_gf256_mul(coeff, j);
        hi[j] = dm_gf256_mul(coeff, (uint8_t)(j << 4));
    }
    uint8x16_t tbl_lo = vld1q_u8(lo);
    uint8x16_t tbl_hi = vld1q_u8(hi);
    uint8x16_t mask0f = vdupq_n_u8(0x0Fu);
    size_t i = 0;
    for (; i + 16 <= len; i += 16) {
        uint8x16_t v = vld1q_u8(src + i);
        uint8x16_t d = vld1q_u8(dst + i);
        uint8x16_t vlo = vqtbl1q_u8(tbl_lo, vandq_u8(v, mask0f));
        uint8x16_t vhi = vqtbl1q_u8(tbl_hi, vshrq_n_u8(v, 4));
        vst1q_u8(dst + i, veorq_u8(d, veorq_u8(vlo, vhi)));
    }
    for (; i < len; i++) {
        uint8_t v = src[i];
        dst[i] ^= (uint8_t)(lo[v & 0x0Fu] ^ hi[v >> 4]);
    }
#else
    dm_gf256_mul_add_region_scalar(dst, src, coeff, len);
#endif
}

static inline int dm_gf256_invert_matrix(uint8_t *mat, int n) {
    // Gauss-Jordan inversion in-place on n x n GF(2^8) matrix (n <= DM_STREAM_RS_MAX_PARITY).
    uint8_t inv[DM_STREAM_RS_MAX_PARITY * DM_STREAM_RS_MAX_PARITY];
    memset(inv, 0, sizeof inv);
    for (int i = 0; i < n; i++) inv[i * n + i] = 1;
    for (int col = 0; col < n; col++) {
        int piv = -1;
        for (int row = col; row < n; row++) {
            if (mat[row * n + col] != 0) { piv = row; break; }
        }
        if (piv < 0) return 0;
        if (piv != col) {
            for (int k = 0; k < n; k++) {
                uint8_t t = mat[col * n + k]; mat[col * n + k] = mat[piv * n + k]; mat[piv * n + k] = t;
                t = inv[col * n + k]; inv[col * n + k] = inv[piv * n + k]; inv[piv * n + k] = t;
            }
        }
        uint8_t diag_inv = dm_gf256_inv(mat[col * n + col]);
        for (int k = 0; k < n; k++) {
            mat[col * n + k] = dm_gf256_mul(mat[col * n + k], diag_inv);
            inv[col * n + k] = dm_gf256_mul(inv[col * n + k], diag_inv);
        }
        for (int row = 0; row < n; row++) {
            if (row == col) continue;
            uint8_t factor = mat[row * n + col];
            if (factor == 0) continue;
            for (int k = 0; k < n; k++) {
                mat[row * n + k] ^= dm_gf256_mul(factor, mat[col * n + k]);
                inv[row * n + k] ^= dm_gf256_mul(factor, inv[col * n + k]);
            }
        }
    }
    memcpy(mat, inv, (size_t)(n * n));
    return 1;
}

static inline int dm_stream_fec_rs_encode(const uint8_t *const *frags,
                                          const uint16_t *lens, int data_count,
                                          int parity_count,
                                          uint8_t *parity_out[DM_STREAM_RS_MAX_PARITY],
                                          uint16_t *shard_len_out) {
    if (!frags || !lens || !parity_out || !shard_len_out) return 0;
    if (data_count < 2 || data_count > (int)DM_STREAM_RS_MAX_DATA) return 0;
    if (parity_count < 1 || parity_count > (int)DM_STREAM_RS_MAX_PARITY) return 0;
    uint16_t max_len = 0;
    for (int i = 0; i < data_count; i++) {
        if (!frags[i]) return 0;
        if (lens[i] > max_len) max_len = lens[i];
    }
    if (max_len > DM_STREAM_MAX_FRAG) return 0;
    uint16_t shard_len = (uint16_t)(2u + max_len);
    for (int r = 0; r < parity_count; r++) {
        if (!parity_out[r]) return 0;
        memset(parity_out[r], 0, shard_len);
    }
    for (int c = 0; c < data_count; c++) {
        uint8_t len_hdr[2];
        dm_swr_u16(len_hdr, lens[c]);
        for (int r = 0; r < parity_count; r++) {
            uint8_t coeff = dm_gf256_cauchy_coeff((uint8_t)r, (uint8_t)c);
            dm_gf256_mul_add_region(parity_out[r], len_hdr, coeff, 2u);
            if (lens[c] > 0) {
                dm_gf256_mul_add_region(parity_out[r] + 2, frags[c], coeff, lens[c]);
            }
        }
    }
    *shard_len_out = shard_len;
    return 1;
}

static inline int dm_stream_fec_rs_recover(const uint8_t *const *present_frags,
                                           const uint16_t *present_lens,
                                           int data_count,
                                           const uint8_t *const *parity_frags,
                                           const uint8_t *parity_indices,
                                           int parity_avail,
                                           uint16_t shard_len,
                                           const int *missing_indices,
                                           int missing_count,
                                           uint8_t *recovered_out[DM_STREAM_RS_MAX_PARITY],
                                           uint16_t *recovered_lens_out) {
    if (!present_frags || !present_lens || !parity_frags || !parity_indices ||
        !missing_indices || !recovered_out || !recovered_lens_out) return 0;
    if (data_count < 2 || data_count > (int)DM_STREAM_RS_MAX_DATA) return 0;
    if (missing_count < 1 || missing_count > (int)DM_STREAM_RS_MAX_PARITY || missing_count > parity_avail) return 0;
    if (shard_len < 2 || shard_len > DM_STREAM_MAX_FRAG + 2) return 0;

    uint8_t is_missing[DM_STREAM_RS_MAX_DATA] = {0};
    for (int u = 0; u < missing_count; u++) {
        int m = missing_indices[u];
        if (m < 0 || m >= data_count || is_missing[m] || !recovered_out[u]) return 0;
        is_missing[m] = 1;
    }
    for (int c = 0; c < data_count; c++) {
        if (!is_missing[c] && (!present_frags[c] || present_lens[c] > shard_len - 2)) return 0;
    }
    for (int t = 0; t < missing_count; t++) {
        if (!parity_frags[t] || parity_indices[t] >= DM_STREAM_RS_MAX_PARITY) return 0;
    }

    uint8_t syndromes[DM_STREAM_RS_MAX_PARITY][DM_STREAM_MAX_FRAG + 2];
    uint8_t mat[DM_STREAM_RS_MAX_PARITY * DM_STREAM_RS_MAX_PARITY];
    for (int t = 0; t < missing_count; t++) {
        uint8_t r = parity_indices[t];
        memcpy(syndromes[t], parity_frags[t], shard_len);
        for (int c = 0; c < data_count; c++) {
            if (is_missing[c]) continue;
            uint8_t coeff = dm_gf256_cauchy_coeff(r, (uint8_t)c);
            uint8_t len_hdr[2];
            dm_swr_u16(len_hdr, present_lens[c]);
            dm_gf256_mul_add_region(syndromes[t], len_hdr, coeff, 2u);
            if (present_lens[c] > 0) {
                dm_gf256_mul_add_region(syndromes[t] + 2, present_frags[c], coeff, present_lens[c]);
            }
        }
        for (int u = 0; u < missing_count; u++) {
            mat[t * missing_count + u] = dm_gf256_cauchy_coeff(r, (uint8_t)missing_indices[u]);
        }
    }
    if (!dm_gf256_invert_matrix(mat, missing_count)) return 0;

    uint8_t shard_buf[DM_STREAM_MAX_FRAG + 2];
    for (int u = 0; u < missing_count; u++) {
        memset(shard_buf, 0, shard_len);
        for (int t = 0; t < missing_count; t++) {
            uint8_t coeff = mat[u * missing_count + t];
            dm_gf256_mul_add_region(shard_buf, syndromes[t], coeff, shard_len);
        }
        uint16_t rec_len = dm_srd_u16(shard_buf);
        if (rec_len > (uint16_t)(shard_len - 2u)) return 0;
        if (rec_len > 0) memcpy(recovered_out[u], shard_buf + 2, rec_len);
        recovered_lens_out[u] = rec_len;
    }
    return 1;
}

// ---- Payload Serializers / Deserializers ----

static inline size_t dm_stream_encode_video_config(const dm_stream_video_config *c, uint8_t *out, size_t cap) {
    if (!c || !out || c->ps_count > DM_STREAM_MAX_PARAM_SETS || cap < 10) return 0;
    size_t need = 10;
    for (uint8_t i = 0; i < c->ps_count; i++) {
        if (c->ps_lens[i] && !c->ps_data[i]) return 0;
        size_t add = 2 + (size_t)c->ps_lens[i];
        if (add > cap - need) return 0;
        need += add;
    }
    out[0] = c->codec;
    out[1] = c->reserved;
    dm_swr_u16(out + 2, c->width);
    dm_swr_u16(out + 4, c->height);
    dm_swr_u16(out + 6, c->fps);
    out[8] = c->ps_count;
    out[9] = c->flags;
    size_t pos = 10;
    for (uint8_t i = 0; i < c->ps_count; i++) {
        dm_swr_u16(out + pos, c->ps_lens[i]);
        pos += 2;
        if (c->ps_lens[i]) {
            memcpy(out + pos, c->ps_data[i], c->ps_lens[i]);
            pos += c->ps_lens[i];
        }
    }
    return pos;
}

static inline int dm_stream_decode_video_config(const uint8_t *buf, size_t len, dm_stream_video_config *c) {
    if (!buf || !c || len < 10) return 0;
    memset(c, 0, sizeof *c);
    c->codec = buf[0];
    c->reserved = buf[1];
    c->width = dm_srd_u16(buf + 2);
    c->height = dm_srd_u16(buf + 4);
    c->fps = dm_srd_u16(buf + 6);
    c->ps_count = buf[8];
    c->flags = buf[9];
    if (c->ps_count > DM_STREAM_MAX_PARAM_SETS) return 0;
    size_t pos = 10;
    for (uint8_t i = 0; i < c->ps_count; i++) {
        if (pos + 2 > len) return 0;
        uint16_t n = dm_srd_u16(buf + pos);
        pos += 2;
        if (pos + n > len) return 0;
        c->ps_lens[i] = n;
        c->ps_data[i] = buf + pos;
        pos += n;
    }
    return pos == len;
}

static inline size_t dm_stream_encode_video_frag(const dm_stream_video_frag *f, uint8_t *out, size_t cap) {
    if (!f || !out || (f->data_len && !f->data) || cap < 14 || (size_t)f->data_len > cap - 14) return 0;
    dm_swr_u32(out + 0, f->frame_id);
    dm_swr_u16(out + 4, f->frag_idx);
    dm_swr_u16(out + 6, f->frag_count);
    dm_swr_u32(out + 8, f->pts_us);
    dm_swr_u16(out + 12, f->data_len);
    if (f->data_len) memcpy(out + 14, f->data, f->data_len);
    return 14 + (size_t)f->data_len;
}

static inline int dm_stream_decode_video_frag(const uint8_t *buf, size_t len, dm_stream_video_frag *f) {
    if (!buf || !f || len < 14) return 0;
    f->frame_id = dm_srd_u32(buf + 0);
    f->frag_idx = dm_srd_u16(buf + 4);
    f->frag_count = dm_srd_u16(buf + 6);
    f->pts_us = dm_srd_u32(buf + 8);
    f->data_len = dm_srd_u16(buf + 12);
    if (f->frag_count == 0 || f->frag_idx >= f->frag_count) return 0;
    if (14 + (size_t)f->data_len != len) return 0;
    f->data = buf + 14;
    return 1;
}

static inline size_t dm_stream_encode_video_fec(const dm_stream_video_fec *f, uint8_t *out, size_t cap) {
    if (!f || !out || (f->parity_len && !f->parity) || cap < 12 || (size_t)f->parity_len > cap - 12) return 0;
    dm_swr_u32(out + 0, f->frame_id);
    dm_swr_u16(out + 4, f->group_start);
    dm_swr_u16(out + 6, f->group_count);
    dm_swr_u16(out + 8, f->len_xor);
    dm_swr_u16(out + 10, f->parity_len);
    if (f->parity_len) memcpy(out + 12, f->parity, f->parity_len);
    return 12 + (size_t)f->parity_len;
}

static inline int dm_stream_decode_video_fec(const uint8_t *buf, size_t len, dm_stream_video_fec *f) {
    if (!buf || !f || len < 12) return 0;
    f->frame_id = dm_srd_u32(buf + 0);
    f->group_start = dm_srd_u16(buf + 4);
    f->group_count = dm_srd_u16(buf + 6);
    f->len_xor = dm_srd_u16(buf + 8);
    f->parity_len = dm_srd_u16(buf + 10);
    if (f->group_count < 2) return 0;
    if (12 + (size_t)f->parity_len != len) return 0;
    f->parity = buf + 12;
    return 1;
}

static inline size_t dm_stream_encode_video_fec_rs(const dm_stream_video_fec_rs *f, uint8_t *out, size_t cap) {
    if (!f || f->group_count < 2 || f->group_count > DM_STREAM_RS_MAX_DATA) return 0;
    if (f->parity_count < 1 || f->parity_count > DM_STREAM_RS_MAX_PARITY || f->parity_idx >= f->parity_count) return 0;
    if (12 + (size_t)f->shard_len > cap) return 0;
    if (f->shard_len && !f->parity) return 0;
    dm_swr_u32(out + 0, f->frame_id);
    dm_swr_u16(out + 4, f->group_start);
    out[6] = f->group_count;
    out[7] = f->parity_idx;
    out[8] = f->parity_count;
    out[9] = 0u;
    dm_swr_u16(out + 10, f->shard_len);
    if (f->shard_len && f->parity) memcpy(out + 12, f->parity, f->shard_len);
    return 12 + (size_t)f->shard_len;
}

static inline int dm_stream_decode_video_fec_rs(const uint8_t *buf, size_t len, dm_stream_video_fec_rs *f) {
    if (!buf || !f || len < 12) return 0;
    f->frame_id = dm_srd_u32(buf + 0);
    f->group_start = dm_srd_u16(buf + 4);
    f->group_count = buf[6];
    f->parity_idx = buf[7];
    f->parity_count = buf[8];
    f->reserved = buf[9];
    f->shard_len = dm_srd_u16(buf + 10);
    if (f->group_count < 2 || f->group_count > DM_STREAM_RS_MAX_DATA) return 0;
    if (f->parity_count < 1 || f->parity_count > DM_STREAM_RS_MAX_PARITY || f->parity_idx >= f->parity_count) return 0;
    if (f->shard_len < 2 || f->shard_len > DM_STREAM_MAX_FRAG + 2) return 0;
    if (12 + (size_t)f->shard_len != len) return 0;
    f->parity = buf + 12;
    return 1;
}

static inline size_t dm_stream_encode_punch_req(const dm_stream_punch_req *r, uint8_t *out, size_t cap) {
    if (!r || !out || cap < 20) return 0;
    if (r->family != 4 && r->family != 6) return 0;
    out[0] = r->family;
    out[1] = r->slot;
    out[2] = (uint8_t)((r->port >> 8) & 0xFFu);
    out[3] = (uint8_t)(r->port & 0xFFu);
    memcpy(out + 4, r->addr, 16);
    return 20;
}

static inline int dm_stream_decode_punch_req(const uint8_t *buf, size_t len, dm_stream_punch_req *r) {
    if (!buf || !r || len < 20) return 0;
    if (buf[0] != 4 && buf[0] != 6) return 0;
    r->family = buf[0];
    r->slot = buf[1];
    r->port = (uint16_t)(((uint16_t)buf[2] << 8) | (uint16_t)buf[3]);
    memcpy(r->addr, buf + 4, 16);
    return r->port != 0;
}

static inline size_t dm_stream_encode_audio(const dm_stream_audio_pkt *a, uint8_t *out, size_t cap) {
    if (!a || !out || (a->data_len && !a->data) || cap < 12 || (size_t)a->data_len > cap - 12) return 0;
    dm_swr_u32(out + 0, a->seq);
    dm_swr_u32(out + 4, a->pts_us);
    dm_swr_u16(out + 8, a->frames);
    dm_swr_u16(out + 10, a->data_len);
    if (a->data_len) memcpy(out + 12, a->data, a->data_len);
    return 12 + (size_t)a->data_len;
}

static inline int dm_stream_decode_audio(const uint8_t *buf, size_t len, dm_stream_audio_pkt *a) {
    if (!buf || !a || len < 12) return 0;
    a->seq = dm_srd_u32(buf + 0);
    a->pts_us = dm_srd_u32(buf + 4);
    a->frames = dm_srd_u16(buf + 8);
    a->data_len = dm_srd_u16(buf + 10);
    if (12 + (size_t)a->data_len != len) return 0;
    a->data = buf + 12;
    return 1;
}

static inline size_t dm_stream_encode_haptics(const dm_stream_haptics_pkt *h, uint8_t *out, size_t cap) {
    if (!h || !out || cap < 40) return 0;
    out[0] = h->player;
    out[1] = 0; out[2] = 0; out[3] = 0;
    dm_swr_u32(out + 4, h->epoch);
    for (int m = 0; m < 2; m++) {
        size_t o = 8 + (size_t)m * 16;
        dm_swr_f32(out + o + 0, h->amp_low[m]);
        dm_swr_f32(out + o + 4, h->freq_low[m]);
        dm_swr_f32(out + o + 8, h->amp_high[m]);
        dm_swr_f32(out + o + 12, h->freq_high[m]);
    }
    return 40;
}

static inline int dm_stream_decode_haptics(const uint8_t *buf, size_t len, dm_stream_haptics_pkt *h) {
    if (!buf || !h || len < 40) return 0;
    memset(h, 0, sizeof *h);
    h->player = buf[0];
    h->epoch = dm_srd_u32(buf + 4);
    for (int m = 0; m < 2; m++) {
        size_t o = 8 + (size_t)m * 16;
        h->amp_low[m] = dm_srd_f32(buf + o + 0);
        h->freq_low[m] = dm_srd_f32(buf + o + 4);
        h->amp_high[m] = dm_srd_f32(buf + o + 8);
        h->freq_high[m] = dm_srd_f32(buf + o + 12);
    }
    return 1;
}

static inline size_t dm_stream_encode_input(const dm_stream_input_pkt *in, uint8_t *out, size_t cap) {
    if (!in || !out) return 0;
    uint8_t tc = in->touch_count <= DM_STREAM_MAX_TOUCHES ? in->touch_count : DM_STREAM_MAX_TOUCHES;
    size_t extra = (size_t)tc * 12;
    if (cap < 52 || extra > cap - 52) return 0;
    size_t need = 52 + extra;
    dm_swr_u64(out + 0, in->buttons);
    dm_swr_u32(out + 8, (uint32_t)in->lx);
    dm_swr_u32(out + 12, (uint32_t)in->ly);
    dm_swr_u32(out + 16, (uint32_t)in->rx);
    dm_swr_u32(out + 20, (uint32_t)in->ry);
    out[24] = in->has_motion ? 1u : 0u;
    out[25] = tc;
    out[26] = in->player_idx;
    out[27] = 0u;
    for (int i = 0; i < 3; i++) dm_swr_f32(out + 28 + (size_t)i * 4, in->acc[i]);
    for (int i = 0; i < 3; i++) dm_swr_f32(out + 40 + (size_t)i * 4, in->rot[i]);
    for (uint8_t i = 0; i < tc; i++) {
        size_t o = 52 + (size_t)i * 12;
        out[o] = in->touches[i].id;
        out[o + 1] = 0; out[o + 2] = 0; out[o + 3] = 0;
        dm_swr_f32(out + o + 4, in->touches[i].x);
        dm_swr_f32(out + o + 8, in->touches[i].y);
    }
    return need;
}

static inline int dm_stream_decode_input(const uint8_t *buf, size_t len, dm_stream_input_pkt *in) {
    if (!buf || !in || len < 52) return 0;
    memset(in, 0, sizeof *in);
    in->buttons = dm_srd_u64(buf + 0);
    in->lx = (int32_t)dm_srd_u32(buf + 8);
    in->ly = (int32_t)dm_srd_u32(buf + 12);
    in->rx = (int32_t)dm_srd_u32(buf + 16);
    in->ry = (int32_t)dm_srd_u32(buf + 20);
    in->has_motion = buf[24] ? 1u : 0u;
    uint8_t tc = buf[25];
    if (tc > DM_STREAM_MAX_TOUCHES) return 0;
    in->touch_count = tc;
    in->player_idx = buf[26];
    if (len < 52 + (size_t)tc * 12) return 0;
    for (int i = 0; i < 3; i++) in->acc[i] = dm_srd_f32(buf + 28 + (size_t)i * 4);
    for (int i = 0; i < 3; i++) in->rot[i] = dm_srd_f32(buf + 40 + (size_t)i * 4);
    for (uint8_t i = 0; i < tc; i++) {
        size_t o = 52 + (size_t)i * 12;
        in->touches[i].id = buf[o];
        in->touches[i].x = dm_srd_f32(buf + o + 4);
        in->touches[i].y = dm_srd_f32(buf + o + 8);
    }
    return 1;
}

static inline size_t dm_stream_encode_feedback(const dm_stream_feedback_pkt *fb, uint8_t *out, size_t cap) {
    if (!fb || !out || cap < 24) return 0;
    dm_swr_u32(out + 0, fb->last_frame_id);
    dm_swr_u32(out + 4, fb->rtt_us);
    dm_swr_u32(out + 8, fb->loss_ppm);
    dm_swr_u32(out + 12, fb->decode_us);
    dm_swr_u32(out + 16, fb->flags);
    dm_swr_u32(out + 20, fb->client_ts_us);
    return 24;
}

static inline int dm_stream_decode_feedback(const uint8_t *buf, size_t len, dm_stream_feedback_pkt *fb) {
    if (!buf || !fb || len < 24) return 0;
    fb->last_frame_id = dm_srd_u32(buf + 0);
    fb->rtt_us = dm_srd_u32(buf + 4);
    fb->loss_ppm = dm_srd_u32(buf + 8);
    fb->decode_us = dm_srd_u32(buf + 12);
    fb->flags = dm_srd_u32(buf + 16);
    fb->client_ts_us = dm_srd_u32(buf + 20);
    return 1;
}

static inline size_t dm_stream_encode_pong(uint32_t client_ts_us, uint8_t *out, size_t cap) {
    if (!out || cap < 4) return 0;
    dm_swr_u32(out, client_ts_us);
    return 4;
}

static inline int dm_stream_decode_pong(const uint8_t *buf, size_t len, uint32_t *out_ts_us) {
    if (!buf || !out_ts_us || len < 4) return 0;
    *out_ts_us = dm_srd_u32(buf);
    return 1;
}

#ifdef __cplusplus
}
#endif
