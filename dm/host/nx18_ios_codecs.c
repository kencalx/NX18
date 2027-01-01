// Native C codecs exposed to embedded iOS CPython (_nx18_native).
// Includes:
//   - LZ4 block (with optional dictionary) & LZ4 frame (linked/independent blocks + XXH32 check)
//   - Raw LZMA1 (matching Python lzma.FORMAT_RAW + FILTER_LZMA1)
//   - Bounds-checked LZO1X-1 decompressor
//   - Apple CommonCrypto AES-128/192/256 ECB/CBC decrypt
//   - Zstd single-shot / streaming decompression reusing libnx18_ios_host.a's ZSTD_* symbols
#include "nx18_ios_codecs.h"

#include <CommonCrypto/CommonCryptor.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zstd.h>

static void set_err(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) return;
    snprintf(buf, cap, "%s", msg ? msg : "codec error");
}

static uint32_t rd_le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t rd_le64(const uint8_t *p) {
    return (uint64_t)rd_le32(p) | ((uint64_t)rd_le32(p + 4) << 32);
}

// ---- XXH32 (for LZ4 frame header/block/content checksums) ----
static uint32_t xxh32_rotl(uint32_t x, int r) { return (x << r) | (x >> (32 - r)); }

static uint32_t xxh32(const uint8_t *p, size_t len, uint32_t seed) {
    const uint32_t P1 = 2654435761u, P2 = 2246822519u, P3 = 3266489917u;
    const uint32_t P4 = 668265263u, P5 = 374761393u;
    uint32_t h;
    size_t i = 0;
    if (len >= 16) {
        uint32_t v1 = seed + P1 + P2;
        uint32_t v2 = seed + P2;
        uint32_t v3 = seed;
        uint32_t v4 = seed - P1;
        while (i + 16 <= len) {
            v1 = xxh32_rotl(v1 + rd_le32(p + i) * P2, 13) * P1; i += 4;
            v2 = xxh32_rotl(v2 + rd_le32(p + i) * P2, 13) * P1; i += 4;
            v3 = xxh32_rotl(v3 + rd_le32(p + i) * P2, 13) * P1; i += 4;
            v4 = xxh32_rotl(v4 + rd_le32(p + i) * P2, 13) * P1; i += 4;
        }
        h = xxh32_rotl(v1, 1) + xxh32_rotl(v2, 7) + xxh32_rotl(v3, 12) + xxh32_rotl(v4, 18);
    } else {
        h = seed + P5;
    }
    h += (uint32_t)len;
    while (i + 4 <= len) {
        h = xxh32_rotl(h + rd_le32(p + i) * P3, 17) * P4;
        i += 4;
    }
    while (i < len) {
        h = xxh32_rotl(h + (uint32_t)p[i++] * P5, 11) * P1;
    }
    h ^= h >> 15; h *= P2;
    h ^= h >> 13; h *= P3;
    h ^= h >> 16;
    return h;
}

// ---- LZ4 block decompression (with optional prefix dictionary) ----
int nx18_lz4_block_decompress(const uint8_t *src, size_t src_len,
                              uint8_t *dst, size_t dst_cap,
                              const uint8_t *dict, size_t dict_len,
                              size_t *out_len,
                              char *err_buf, size_t err_cap) {
    if (!out_len) { set_err(err_buf, err_cap, "lz4: null out_len"); return -1; }
    *out_len = 0;
    if (src_len == 0) return 0;
    if (!src || (dst_cap && !dst)) { set_err(err_buf, err_cap, "lz4: null buffer"); return -1; }

    size_t si = 0, di = 0;
    while (si < src_len) {
        uint8_t tok = src[si++];
        size_t lit = tok >> 4;
        if (lit == 15) {
            uint8_t b;
            do {
                if (si >= src_len) { set_err(err_buf, err_cap, "lz4: truncated literal length"); return -1; }
                b = src[si++];
                if (lit > SIZE_MAX - b) { set_err(err_buf, err_cap, "lz4: literal length overflow"); return -1; }
                lit += b;
            } while (b == 255);
        }
        if (src_len - si < lit || dst_cap - di < lit) {
            set_err(err_buf, err_cap, "lz4: literal overrun");
            return -1;
        }
        if (lit) {
            memcpy(dst + di, src + si, lit);
            si += lit;
            di += lit;
        }
        if (si == src_len) break;

        if (src_len - si < 2) { set_err(err_buf, err_cap, "lz4: truncated match offset"); return -1; }
        size_t off = (size_t)src[si] | ((size_t)src[si + 1] << 8);
        si += 2;
        if (off == 0) { set_err(err_buf, err_cap, "lz4: zero match offset"); return -1; }

        size_t mlen = (tok & 0x0f) + 4;
        if ((tok & 0x0f) == 15) {
            uint8_t b;
            do {
                if (si >= src_len) { set_err(err_buf, err_cap, "lz4: truncated match length"); return -1; }
                b = src[si++];
                if (mlen > SIZE_MAX - b) { set_err(err_buf, err_cap, "lz4: match length overflow"); return -1; }
                mlen += b;
            } while (b == 255);
        }
        if (dst_cap - di < mlen) { set_err(err_buf, err_cap, "lz4: output buffer too small"); return -1; }
        if (off <= di) {
            for (size_t k = 0; k < mlen; k++) {
                dst[di] = dst[di - off];
                di++;
            }
        } else {
            size_t dict_back = off - di;
            if (!dict || dict_back > dict_len) {
                set_err(err_buf, err_cap, "lz4: match offset before start");
                return -1;
            }
            size_t dict_pos = dict_len - dict_back;
            for (size_t k = 0; k < mlen; k++) {
                if (dict_pos < dict_len) {
                    dst[di++] = dict[dict_pos++];
                } else {
                    dst[di] = dst[di - off];
                    di++;
                }
            }
        }
    }
    *out_len = di;
    return 0;
}

// ---- LZ4 frame decompression ----
static size_t lz4_max_block_size(uint8_t bd) {
    switch ((bd >> 4) & 7) {
        case 4: return 64u * 1024u;
        case 5: return 256u * 1024u;
        case 6: return 1024u * 1024u;
        case 7: return 4u * 1024u * 1024u;
        default: return 0;
    }
}

int nx18_lz4_frame_decompress(const uint8_t *src, size_t src_len,
                              uint8_t **out_buf, size_t *out_len,
                              char *err_buf, size_t err_cap) {
    if (!out_buf || !out_len) { set_err(err_buf, err_cap, "lz4f: null out"); return -1; }
    *out_buf = NULL;
    *out_len = 0;
    if (!src || src_len < 7) { set_err(err_buf, err_cap, "lz4f: truncated frame"); return -1; }

    size_t pos = 0;
    uint32_t magic = rd_le32(src + pos);
    pos += 4;
    if (magic != 0x184D2204u) {
        set_err(err_buf, err_cap, "lz4f: invalid frame magic");
        return -1;
    }

    size_t hdr_start = pos;
    uint8_t flg = src[pos++];
    uint8_t bd = src[pos++];
    if (((flg >> 6) & 3) != 1) { set_err(err_buf, err_cap, "lz4f: unsupported version"); return -1; }
    int block_indep = (flg >> 5) & 1;
    int block_csum = (flg >> 4) & 1;
    int has_csize = (flg >> 3) & 1;
    int has_ccsum = (flg >> 2) & 1;
    int has_dict_id = flg & 1;

    size_t max_blk = lz4_max_block_size(bd);
    if (max_blk == 0) { set_err(err_buf, err_cap, "lz4f: invalid block max size"); return -1; }

    uint64_t expected_size = 0;
    if (has_csize) {
        if (src_len - pos < 8) { set_err(err_buf, err_cap, "lz4f: truncated content size"); return -1; }
        expected_size = rd_le64(src + pos);
        pos += 8;
    }
    if (has_dict_id) {
        if (src_len - pos < 4) { set_err(err_buf, err_cap, "lz4f: truncated dict id"); return -1; }
        pos += 4;
    }
    if (pos >= src_len) { set_err(err_buf, err_cap, "lz4f: truncated header checksum"); return -1; }
    uint8_t hc = src[pos++];
    uint8_t want_hc = (uint8_t)((xxh32(src + hdr_start, pos - 1 - hdr_start, 0) >> 8) & 0xFFu);
    if (hc != want_hc) { set_err(err_buf, err_cap, "lz4f: header checksum mismatch"); return -1; }

    size_t cap = has_csize && expected_size > 0 && expected_size <= (512u * 1024u * 1024u)
                     ? (size_t)expected_size
                     : (max_blk < src_len * 4 ? src_len * 4 : max_blk);
    if (cap == 0) cap = 4096;
    uint8_t *out = (uint8_t *)malloc(cap);
    if (!out) { set_err(err_buf, err_cap, "lz4f: out of memory"); return -1; }
    size_t total = 0;

    for (;;) {
        if (src_len - pos < 4) { free(out); set_err(err_buf, err_cap, "lz4f: truncated block size"); return -1; }
        uint32_t bsz = rd_le32(src + pos);
        pos += 4;
        if (bsz == 0) break;
        int uncomp = (bsz & 0x80000000u) != 0;
        size_t blen = (size_t)(bsz & 0x7FFFFFFFu);
        if (src_len - pos < blen) { free(out); set_err(err_buf, err_cap, "lz4f: truncated block data"); return -1; }
        const uint8_t *bptr = src + pos;
        pos += blen;
        if (block_csum) {
            if (src_len - pos < 4) { free(out); set_err(err_buf, err_cap, "lz4f: truncated block checksum"); return -1; }
            uint32_t got_bc = rd_le32(src + pos);
            pos += 4;
            if (got_bc != xxh32(bptr, blen, 0)) {
                free(out);
                set_err(err_buf, err_cap, "lz4f: block checksum mismatch");
                return -1;
            }
        }
        size_t need = total + (uncomp ? blen : max_blk);
        if (need > cap) {
            size_t new_cap = cap;
            while (new_cap < need) {
                if (new_cap > SIZE_MAX / 2) { free(out); set_err(err_buf, err_cap, "lz4f: size overflow"); return -1; }
                new_cap *= 2;
            }
            uint8_t *tmp = (uint8_t *)realloc(out, new_cap);
            if (!tmp) { free(out); set_err(err_buf, err_cap, "lz4f: out of memory"); return -1; }
            out = tmp;
            cap = new_cap;
        }
        if (uncomp) {
            memcpy(out + total, bptr, blen);
            total += blen;
        } else {
            size_t dict_len = 0;
            const uint8_t *dict = NULL;
            if (!block_indep && total > 0) {
                dict_len = total > 65536u ? 65536u : total;
                dict = out + total - dict_len;
            }
            size_t wrote = 0;
            if (nx18_lz4_block_decompress(bptr, blen, out + total, max_blk, dict, dict_len, &wrote, err_buf, err_cap) != 0) {
                free(out);
                return -1;
            }
            total += wrote;
        }
    }

    if (has_ccsum) {
        if (src_len - pos < 4) { free(out); set_err(err_buf, err_cap, "lz4f: truncated content checksum"); return -1; }
        uint32_t got_cc = rd_le32(src + pos);
        if (got_cc != xxh32(out, total, 0)) {
            free(out);
            set_err(err_buf, err_cap, "lz4f: content checksum mismatch");
            return -1;
        }
    }
    if (has_csize && total != (size_t)expected_size) {
        free(out);
        set_err(err_buf, err_cap, "lz4f: content size mismatch");
        return -1;
    }

    *out_buf = out;
    *out_len = total;
    return 0;
}

// ---- Raw LZMA1 decompressor (matches lzma.FORMAT_RAW + FILTER_LZMA1) ----
typedef uint16_t lzma_prob_t;
#define LZMA_BIT_MODEL_BITS 11
#define LZMA_BIT_MODEL_TOTAL (1u << LZMA_BIT_MODEL_BITS)
#define LZMA_MOVE_BITS 5
#define LZMA_TOP_VALUE (1u << 24)
#define LZMA_NUM_STATES 12
#define LZMA_NUM_POS_BITS_MAX 4
#define LZMA_NUM_POS_STATES_MAX (1u << LZMA_NUM_POS_BITS_MAX)
#define LZMA_LEN_LOW_BITS 3
#define LZMA_LEN_MID_BITS 3
#define LZMA_LEN_HIGH_BITS 8
#define LZMA_NUM_LEN_POS_STATES 4
#define LZMA_POS_SLOT_BITS 6
#define LZMA_START_POS_MODEL_INDEX 4
#define LZMA_END_POS_MODEL_INDEX 14
#define LZMA_NUM_FULL_DISTANCES (1u << (LZMA_END_POS_MODEL_INDEX >> 1))
#define LZMA_NUM_ALIGN_BITS 4
#define LZMA_MATCH_MIN_LEN 2

typedef struct {
    const uint8_t *src;
    size_t src_len;
    size_t pos;
    uint32_t range;
    uint32_t code;
    int corrupt;
} lzma_rc_t;

static inline uint8_t rc_byte(lzma_rc_t *rc) {
    if (rc->pos < rc->src_len) return rc->src[rc->pos++];
    rc->corrupt = 1;
    return 0;
}

static inline void rc_norm(lzma_rc_t *rc) {
    if (rc->range < LZMA_TOP_VALUE) {
        rc->range <<= 8;
        rc->code = (rc->code << 8) | rc_byte(rc);
    }
}

static inline uint32_t rc_bit(lzma_rc_t *rc, lzma_prob_t *prob) {
    rc_norm(rc);
    uint32_t bound = (rc->range >> LZMA_BIT_MODEL_BITS) * (*prob);
    if (rc->code < bound) {
        rc->range = bound;
        *prob = (lzma_prob_t)(*prob + ((LZMA_BIT_MODEL_TOTAL - *prob) >> LZMA_MOVE_BITS));
        return 0;
    } else {
        rc->range -= bound;
        rc->code -= bound;
        *prob = (lzma_prob_t)(*prob - (*prob >> LZMA_MOVE_BITS));
        return 1;
    }
}

static inline uint32_t rc_direct(lzma_rc_t *rc, unsigned nbits) {
    uint32_t res = 0;
    for (unsigned i = 0; i < nbits; i++) {
        rc_norm(rc);
        rc->range >>= 1;
        uint32_t t = (rc->code - rc->range) >> 31;
        rc->code -= rc->range & (t - 1);
        res = (res << 1) | (1u - t);
    }
    return res;
}

static inline uint32_t rc_tree(lzma_rc_t *rc, lzma_prob_t *probs, unsigned nbits) {
    uint32_t m = 1;
    for (unsigned i = 0; i < nbits; i++) {
        m = (m << 1) | rc_bit(rc, &probs[m]);
    }
    return m - (1u << nbits);
}

static inline uint32_t rc_tree_rev(lzma_rc_t *rc, lzma_prob_t *probs, unsigned nbits) {
    uint32_t m = 1, sym = 0;
    for (unsigned i = 0; i < nbits; i++) {
        uint32_t b = rc_bit(rc, &probs[m]);
        m = (m << 1) | b;
        sym |= (b << i);
    }
    return sym;
}

typedef struct {
    lzma_prob_t choice;
    lzma_prob_t choice2;
    lzma_prob_t low[LZMA_NUM_POS_STATES_MAX][1u << LZMA_LEN_LOW_BITS];
    lzma_prob_t mid[LZMA_NUM_POS_STATES_MAX][1u << LZMA_LEN_MID_BITS];
    lzma_prob_t high[1u << LZMA_LEN_HIGH_BITS];
} lzma_len_dec_t;

static uint32_t len_decode(lzma_len_dec_t *ld, lzma_rc_t *rc, uint32_t pos_state) {
    if (rc_bit(rc, &ld->choice) == 0) {
        return rc_tree(rc, ld->low[pos_state], LZMA_LEN_LOW_BITS);
    }
    if (rc_bit(rc, &ld->choice2) == 0) {
        return 8u + rc_tree(rc, ld->mid[pos_state], LZMA_LEN_MID_BITS);
    }
    return 16u + rc_tree(rc, ld->high, LZMA_LEN_HIGH_BITS);
}

static void prob_init(lzma_prob_t *p, size_t n) {
    for (size_t i = 0; i < n; i++) p[i] = (lzma_prob_t)(LZMA_BIT_MODEL_TOTAL >> 1);
}

static int lzma_ensure_cap(uint8_t **buf, size_t *cap, size_t need, size_t hard_cap) {
    if (need <= *cap) return 0;
    if (need > hard_cap) return -1;
    size_t next = *cap ? *cap : 4096u;
    while (next < need) {
        if (next > SIZE_MAX / 2) { next = need; break; }
        next *= 2;
    }
    if (next > hard_cap) next = hard_cap;
    uint8_t *tmp = (uint8_t *)realloc(*buf, next ? next : 1u);
    if (!tmp) return -1;
    *buf = tmp;
    *cap = next;
    return 0;
}

int nx18_lzma_raw_decompress_alloc(const uint8_t *src, size_t src_len,
                                   size_t max_output,
                                   uint32_t lc, uint32_t lp, uint32_t pb,
                                   uint32_t dict_size,
                                   uint8_t **out_buf, size_t *out_len,
                                   char *err_buf, size_t err_cap) {
    (void)dict_size;
    if (!out_buf || !out_len) { set_err(err_buf, err_cap, "lzma: null out"); return -1; }
    *out_buf = NULL;
    *out_len = 0;
    if (lc > 8 || lp > 4 || pb > LZMA_NUM_POS_BITS_MAX) {
        set_err(err_buf, err_cap, "lzma: invalid lc/lp/pb");
        return -1;
    }
    if (!src || src_len < 5) {
        set_err(err_buf, err_cap, "lzma: truncated stream");
        return -1;
    }

    const size_t hard_cap = max_output > 0 ? max_output : (256u * 1024u * 1024u);
    size_t cap = src_len <= SIZE_MAX / 4 ? src_len * 4 : SIZE_MAX;
    if (cap < 4096u) cap = 4096u;
    if (max_output > 0 && cap > max_output) cap = max_output;
    if (cap > hard_cap) cap = hard_cap;
    uint8_t *dst = (uint8_t *)malloc(cap ? cap : 1u);
    if (!dst) { set_err(err_buf, err_cap, "lzma: out of memory"); return -1; }

    size_t n_lit_sub = 1u << (lc + lp);
    size_t lit_probs_count = n_lit_sub * 0x300u;
    lzma_prob_t *lit = (lzma_prob_t *)malloc(lit_probs_count * sizeof(lzma_prob_t));
    if (!lit) { free(dst); set_err(err_buf, err_cap, "lzma: out of memory"); return -1; }
    prob_init(lit, lit_probs_count);

    lzma_prob_t is_match[LZMA_NUM_STATES][LZMA_NUM_POS_STATES_MAX];
    lzma_prob_t is_rep[LZMA_NUM_STATES];
    lzma_prob_t is_rep_g0[LZMA_NUM_STATES];
    lzma_prob_t is_rep_g1[LZMA_NUM_STATES];
    lzma_prob_t is_rep_g2[LZMA_NUM_STATES];
    lzma_prob_t is_rep0_long[LZMA_NUM_STATES][LZMA_NUM_POS_STATES_MAX];
    lzma_prob_t pos_slot[LZMA_NUM_LEN_POS_STATES][1u << LZMA_POS_SLOT_BITS];
    lzma_prob_t pos_dec[LZMA_NUM_FULL_DISTANCES - LZMA_END_POS_MODEL_INDEX + 1];
    lzma_prob_t pos_align[1u << LZMA_NUM_ALIGN_BITS];
    lzma_len_dec_t len_dec, rep_len_dec;

    prob_init(&is_match[0][0], sizeof(is_match) / sizeof(lzma_prob_t));
    prob_init(is_rep, LZMA_NUM_STATES);
    prob_init(is_rep_g0, LZMA_NUM_STATES);
    prob_init(is_rep_g1, LZMA_NUM_STATES);
    prob_init(is_rep_g2, LZMA_NUM_STATES);
    prob_init(&is_rep0_long[0][0], sizeof(is_rep0_long) / sizeof(lzma_prob_t));
    prob_init(&pos_slot[0][0], sizeof(pos_slot) / sizeof(lzma_prob_t));
    prob_init(pos_dec, sizeof(pos_dec) / sizeof(lzma_prob_t));
    prob_init(pos_align, sizeof(pos_align) / sizeof(lzma_prob_t));
    prob_init((lzma_prob_t *)&len_dec, sizeof(len_dec) / sizeof(lzma_prob_t));
    prob_init((lzma_prob_t *)&rep_len_dec, sizeof(rep_len_dec) / sizeof(lzma_prob_t));

    lzma_rc_t rc = { src, src_len, 0, 0xFFFFFFFFu, 0, 0 };
    if (rc_byte(&rc) != 0) {
        free(lit); free(dst);
        set_err(err_buf, err_cap, "lzma: invalid first range byte");
        return -1;
    }
    for (int i = 0; i < 4; i++) rc.code = (rc.code << 8) | rc_byte(&rc);

    uint32_t state = 0;
    uint32_t rep0 = 1, rep1 = 1, rep2 = 1, rep3 = 1;
    uint32_t pos_mask = (1u << pb) - 1u;
    uint32_t lp_mask = (1u << lp) - 1u;
    size_t di = 0;

    while (max_output == 0 || di < max_output) {
        uint32_t ps = (uint32_t)di & pos_mask;
        if (rc_bit(&rc, &is_match[state][ps]) == 0) {
            uint8_t prev = di > 0 ? dst[di - 1] : 0;
            uint32_t lit_state = (((uint32_t)di & lp_mask) << lc) + (prev >> (8u - lc));
            lzma_prob_t *probs = lit + (size_t)lit_state * 0x300u;
            uint32_t sym = 1;
            if (state >= 7) {
                if (rep0 > di) { free(lit); free(dst); set_err(err_buf, err_cap, "lzma: bad literal rep0"); return -1; }
                uint32_t match_byte = dst[di - rep0];
                do {
                    uint32_t match_bit = (match_byte >> 7) & 1u;
                    match_byte <<= 1;
                    uint32_t bit = rc_bit(&rc, &probs[((1u + match_bit) << 8) + sym]);
                    sym = (sym << 1) | bit;
                    if (match_bit != bit) break;
                } while (sym < 0x100u);
            }
            while (sym < 0x100u) {
                sym = (sym << 1) | rc_bit(&rc, &probs[sym]);
            }
            if (lzma_ensure_cap(&dst, &cap, di + 1u, hard_cap) != 0) {
                free(lit); free(dst);
                set_err(err_buf, err_cap, "lzma: output limit exceeded");
                return -1;
            }
            dst[di++] = (uint8_t)sym;
            state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6);
        } else {
            uint32_t len;
            if (rc_bit(&rc, &is_rep[state]) != 0) {
                if (rc_bit(&rc, &is_rep_g0[state]) == 0) {
                    if (rc_bit(&rc, &is_rep0_long[state][ps]) == 0) {
                        state = state < 7 ? 9 : 11;
                        if (rep0 > di) { free(lit); free(dst); set_err(err_buf, err_cap, "lzma: short rep overrun"); return -1; }
                        if (lzma_ensure_cap(&dst, &cap, di + 1u, hard_cap) != 0) {
                            free(lit); free(dst);
                            set_err(err_buf, err_cap, "lzma: output limit exceeded");
                            return -1;
                        }
                        dst[di] = dst[di - rep0];
                        di++;
                        if (rc.corrupt) { free(lit); free(dst); set_err(err_buf, err_cap, "lzma: truncated input"); return -1; }
                        continue;
                    }
                } else {
                    uint32_t dist;
                    if (rc_bit(&rc, &is_rep_g1[state]) == 0) {
                        dist = rep1;
                    } else {
                        if (rc_bit(&rc, &is_rep_g2[state]) == 0) {
                            dist = rep2;
                        } else {
                            dist = rep3;
                            rep3 = rep2;
                        }
                        rep2 = rep1;
                    }
                    rep1 = rep0;
                    rep0 = dist;
                }
                len = LZMA_MATCH_MIN_LEN + len_decode(&rep_len_dec, &rc, ps);
                state = state < 7 ? 8 : 11;
            } else {
                rep3 = rep2;
                rep2 = rep1;
                rep1 = rep0;
                len = LZMA_MATCH_MIN_LEN + len_decode(&len_dec, &rc, ps);
                state = state < 7 ? 7 : 10;
                uint32_t ltps = len < LZMA_NUM_LEN_POS_STATES + LZMA_MATCH_MIN_LEN
                                    ? len - LZMA_MATCH_MIN_LEN
                                    : LZMA_NUM_LEN_POS_STATES - 1;
                uint32_t slot = rc_tree(&rc, pos_slot[ltps], LZMA_POS_SLOT_BITS);
                if (slot >= LZMA_START_POS_MODEL_INDEX) {
                    unsigned nbits = (slot >> 1) - 1;
                    uint32_t dist = (2u | (slot & 1u)) << nbits;
                    if (slot < LZMA_END_POS_MODEL_INDEX) {
                        dist += rc_tree_rev(&rc, &pos_dec[dist - slot], nbits);
                    } else {
                        dist += rc_direct(&rc, nbits - LZMA_NUM_ALIGN_BITS) << LZMA_NUM_ALIGN_BITS;
                        dist += rc_tree_rev(&rc, pos_align, LZMA_NUM_ALIGN_BITS);
                    }
                    rep0 = dist + 1u;
                    if (rep0 == 0u) break; // LZMA1 end-of-stream marker (dist == 0xFFFFFFFF)
                } else {
                    rep0 = slot + 1u;
                }
            }
            if (rep0 == 0 || rep0 > di) {
                free(lit); free(dst);
                set_err(err_buf, err_cap, "lzma: invalid match distance");
                return -1;
            }
            size_t copy_len = len;
            if (max_output > 0 && copy_len > max_output - di) {
                copy_len = max_output - di;
            }
            if (lzma_ensure_cap(&dst, &cap, di + copy_len, hard_cap) != 0) {
                free(lit); free(dst);
                set_err(err_buf, err_cap, "lzma: output limit exceeded");
                return -1;
            }
            for (size_t k = 0; k < copy_len; k++) {
                dst[di] = dst[di - rep0];
                di++;
            }
        }
        if (rc.corrupt) {
            free(lit); free(dst);
            set_err(err_buf, err_cap, "lzma: truncated input");
            return -1;
        }
    }
    if (rc.corrupt) {
        free(lit); free(dst);
        set_err(err_buf, err_cap, "lzma: truncated input");
        return -1;
    }
    free(lit);
    *out_buf = dst;
    *out_len = di;
    return 0;
}

// ---- Bounds-checked LZO1X-1 decompressor ----
int nx18_lzo1x_decompress_safe(const uint8_t *src, size_t src_len,
                               uint8_t *dst, size_t dst_cap,
                               size_t *out_len) {
    if (!out_len) return -1;
    *out_len = 0;
    if (!src || src_len == 0 || (dst_cap && !dst)) return -1;

    const uint8_t *ip = src;
    const uint8_t *ip_end = src + src_len;
    uint8_t *op = dst;
    uint8_t *op_end = dst + dst_cap;
    size_t t = 0;

    if (*ip > 17) {
        t = (size_t)(*ip++) - 17;
        if (t < 4) goto match_next;
        if ((size_t)(op_end - op) < t || (size_t)(ip_end - ip) < t) return -4;
        memcpy(op, ip, t); op += t; ip += t;
        goto first_literal_run;
    }

    for (;;) {
        if (ip >= ip_end) return -4;
        t = *ip++;
        if (t >= 16) goto match;
        if (t == 0) {
            while (ip < ip_end && *ip == 0) { t += 255; ip++; }
            if (ip >= ip_end) return -4;
            t += 15u + *ip++;
        }
        if (t > (size_t)(op_end - op) || (size_t)(op_end - op) - t < 3 ||
            t > (size_t)(ip_end - ip) || (size_t)(ip_end - ip) - t < 3) return -4;
        memcpy(op, ip, t + 3); op += t + 3; ip += t + 3;

    first_literal_run:
        if (ip >= ip_end) return -4;
        t = *ip++;
        if (t >= 16) goto match;
        if (ip >= ip_end) return -4;
        {
            size_t off = (1u + 0x0800u) + (t >> 2) + ((size_t)(*ip++) << 2);
            if (off > (size_t)(op - dst) || (size_t)(op_end - op) < 3) return -4;
            const uint8_t *m_pos = op - off;
            *op++ = *m_pos++; *op++ = *m_pos++; *op++ = *m_pos++;
        }
        goto match_done;

    match:
        for (;;) {
            const uint8_t *m_pos;
            if (t >= 64) {
                if (ip >= ip_end) return -4;
                size_t off = 1u + ((t >> 2) & 7u) + ((size_t)(*ip++) << 3);
                t = (t >> 5) - 1;
                if (off > (size_t)(op - dst)) return -4;
                m_pos = op - off;
                goto copy_match;
            } else if (t >= 32) {
                t &= 31;
                if (t == 0) {
                    while (ip < ip_end && *ip == 0) { t += 255; ip++; }
                    if (ip >= ip_end) return -4;
                    t += 31u + *ip++;
                }
                if (ip_end - ip < 2) return -4;
                size_t off = 1u + ((size_t)ip[0] >> 2) + ((size_t)ip[1] << 6);
                ip += 2;
                if (off > (size_t)(op - dst)) return -4;
                m_pos = op - off;
            } else if (t >= 16) {
                size_t off = (t & 8u) << 11;
                t &= 7;
                if (t == 0) {
                    while (ip < ip_end && *ip == 0) { t += 255; ip++; }
                    if (ip >= ip_end) return -4;
                    t += 7u + *ip++;
                }
                if (ip_end - ip < 2) return -4;
                off += ((size_t)ip[0] >> 2) + ((size_t)ip[1] << 6);
                ip += 2;
                if (off == 0) {
                    *out_len = (size_t)(op - dst);
                    return ip == ip_end ? 0 : -8;
                }
                off += 0x4000u;
                if (off > (size_t)(op - dst)) return -4;
                m_pos = op - off;
            } else {
                if (ip >= ip_end) return -4;
                size_t off = 1u + (t >> 2) + ((size_t)(*ip++) << 2);
                if (off > (size_t)(op - dst) || (size_t)(op_end - op) < 2) return -4;
                m_pos = op - off;
                *op++ = *m_pos++; *op++ = *m_pos++;
                goto match_done;
            }
        copy_match:
            if (t > (size_t)(op_end - op) || (size_t)(op_end - op) - t < 2) return -4;
            for (size_t k = 0; k < t + 2; k++) *op++ = *m_pos++;
        match_done:
            if (ip - src < 2) return -4;
            t = ip[-2] & 3;
            if (t == 0) break;
        match_next:
            if ((size_t)(op_end - op) < t || (size_t)(ip_end - ip) < t) return -4;
            for (size_t k = 0; k < t; k++) *op++ = *ip++;
            if (ip >= ip_end) return -4;
            t = *ip++;
        }
    }
}

// ---- Apple CommonCrypto AES ECB / CBC ----
int nx18_aes_decrypt(const uint8_t *key, size_t key_len,
                     const uint8_t *data, size_t data_len,
                     const uint8_t *iv, int has_iv,
                     uint8_t *dst,
                     char *err_buf, size_t err_cap) {
    if (!key || (key_len != 16 && key_len != 24 && key_len != 32) || (data_len % 16) != 0) {
        set_err(err_buf, err_cap, "aes: invalid key or data length");
        return -1;
    }
    if (data_len > 0 && (!data || !dst)) {
        set_err(err_buf, err_cap, "aes: null buffer");
        return -1;
    }
    if (data_len == 0) return 0;
    size_t moved = 0;
    CCCryptorStatus st = CCCrypt(
        kCCDecrypt,
        kCCAlgorithmAES,
        has_iv ? 0 : kCCOptionECBMode,
        key, key_len,
        has_iv ? iv : NULL,
        data, data_len,
        dst, data_len,
        &moved
    );
    if (st != kCCSuccess || moved != data_len) {
        set_err(err_buf, err_cap, "aes: CCCrypt failed");
        return -1;
    }
    return 0;
}

int nx18_aes128_ctr_crypt_offset(const uint8_t *key,
                                 const uint8_t *iv_prefix,
                                 uint64_t byte_offset,
                                 const uint8_t *data,
                                 size_t data_len,
                                 uint8_t *dst,
                                 char *err_buf,
                                 size_t err_cap) {
    if (data_len == 0) return 0;
    if (!key || !iv_prefix || !data || !dst) {
        set_err(err_buf, err_cap, "aes_ctr: null buffer");
        return -1;
    }
    size_t rem = (size_t)(byte_offset & 15u);
    uint64_t blk = byte_offset >> 4;
    if (rem != 0) {
        uint8_t ctr_blk[16];
        memcpy(ctr_blk, iv_prefix, 8);
        for (int i = 0; i < 8; i++) ctr_blk[8 + i] = (uint8_t)(blk >> (56 - 8 * i));
        uint8_t ks[16];
        size_t moved = 0;
        CCCryptorStatus st = CCCrypt(
            kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode,
            key, 16, NULL, ctr_blk, 16, ks, 16, &moved);
        if (st != kCCSuccess || moved != 16) {
            set_err(err_buf, err_cap, "aes_ctr: CCCrypt AES-ECB failed");
            return -1;
        }
        size_t first = 16u - rem;
        if (first > data_len) first = data_len;
        for (size_t i = 0; i < first; i++) dst[i] = (uint8_t)(data[i] ^ ks[rem + i]);
        data += first;
        dst += first;
        data_len -= first;
        blk++;
    }
    if (data_len > 0) {
        uint8_t iv[16];
        memcpy(iv, iv_prefix, 8);
        for (int i = 0; i < 8; i++) iv[8 + i] = (uint8_t)(blk >> (56 - 8 * i));
        CCCryptorRef cref = NULL;
        CCCryptorStatus st = CCCryptorCreateWithMode(
            kCCEncrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding,
            iv, key, 16, NULL, 0, 0, kCCModeOptionCTR_BE, &cref);
        if (st != kCCSuccess || !cref) {
            set_err(err_buf, err_cap, "aes_ctr: CCCryptorCreateWithMode failed");
            return -1;
        }
        size_t moved = 0;
        CCCryptorStatus ust = CCCryptorUpdate(cref, data, data_len, dst, data_len, &moved);
        CCCryptorRelease(cref);
        if (ust != kCCSuccess || moved != data_len) {
            set_err(err_buf, err_cap, "aes_ctr: CCCryptorUpdate failed");
            return -1;
        }
    }
    return 0;
}

// ---- Zstd decompression reusing libnx18_ios_host.a's linked ZSTD_* symbols ----
int nx18_zstd_decompress_alloc(const uint8_t *src, size_t src_len,
                               const uint8_t *dict, size_t dict_len,
                               size_t max_output,
                               uint8_t **out_buf, size_t *out_len,
                               char *err_buf, size_t err_cap) {
    if (!out_buf || !out_len) { set_err(err_buf, err_cap, "zstd: null out"); return -1; }
    *out_buf = NULL;
    *out_len = 0;
    if (!src || src_len == 0) {
        set_err(err_buf, err_cap, "zstd: empty input");
        return -1;
    }

    ZSTD_DCtx *dctx = ZSTD_createDCtx();
    if (!dctx) { set_err(err_buf, err_cap, "zstd: createDCtx failed"); return -1; }

    const size_t hard_cap = max_output > 0 ? max_output : (512u * 1024u * 1024u);
    unsigned long long fcs = ZSTD_getFrameContentSize(src, src_len);
    if (fcs != ZSTD_CONTENTSIZE_UNKNOWN && fcs != ZSTD_CONTENTSIZE_ERROR) {
        if (fcs > hard_cap) {
            ZSTD_freeDCtx(dctx);
            set_err(err_buf, err_cap, "zstd: content size exceeds limit");
            return -1;
        }
        size_t sz = (size_t)fcs;
        uint8_t *buf = (uint8_t *)malloc(sz ? sz : 1);
        if (!buf) { ZSTD_freeDCtx(dctx); set_err(err_buf, err_cap, "zstd: OOM"); return -1; }
        size_t rc;
        if (dict && dict_len > 0) {
            rc = ZSTD_decompress_usingDict(dctx, buf, sz, src, src_len, dict, dict_len);
        } else {
            rc = ZSTD_decompressDCtx(dctx, buf, sz, src, src_len);
        }
        ZSTD_freeDCtx(dctx);
        if (ZSTD_isError(rc)) {
            set_err(err_buf, err_cap, ZSTD_getErrorName(rc));
            free(buf);
            return -1;
        }
        *out_buf = buf;
        *out_len = rc;
        return 0;
    }

    // Unknown frame content size: stream decode.
    if (dict && dict_len > 0) {
        size_t rc = ZSTD_DCtx_loadDictionary(dctx, dict, dict_len);
        if (ZSTD_isError(rc)) {
            set_err(err_buf, err_cap, ZSTD_getErrorName(rc));
            ZSTD_freeDCtx(dctx);
            return -1;
        }
    }
    size_t cap = src_len <= SIZE_MAX / 4 ? src_len * 4 : SIZE_MAX;
    if (cap < 65536u) cap = 65536u;
    if (cap > hard_cap) cap = hard_cap;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) { ZSTD_freeDCtx(dctx); set_err(err_buf, err_cap, "zstd: OOM"); return -1; }

    ZSTD_inBuffer zin = { src, src_len, 0 };
    size_t total = 0;
    for (;;) {
        if (total == cap) {
            if (cap >= hard_cap) {
                free(buf); ZSTD_freeDCtx(dctx);
                set_err(err_buf, err_cap, "zstd: output exceeds limit");
                return -1;
            }
            size_t next = cap <= SIZE_MAX / 2 ? cap * 2 : SIZE_MAX;
            if (next > hard_cap) next = hard_cap;
            uint8_t *tmp = (uint8_t *)realloc(buf, next);
            if (!tmp) { free(buf); ZSTD_freeDCtx(dctx); set_err(err_buf, err_cap, "zstd: OOM"); return -1; }
            buf = tmp;
            cap = next;
        }
        ZSTD_outBuffer zout = { buf + total, cap - total, 0 };
        size_t ret = ZSTD_decompressStream(dctx, &zout, &zin);
        total += zout.pos;
        if (ZSTD_isError(ret)) {
            set_err(err_buf, err_cap, ZSTD_getErrorName(ret));
            free(buf); ZSTD_freeDCtx(dctx);
            return -1;
        }
        if (ret == 0 && zin.pos >= zin.size) break;
        if (ret == 0 && zin.pos < zin.size) {
            // Concatenated frame: continue loop
            continue;
        }
        if (zin.pos >= zin.size && zout.pos == 0) {
            free(buf); ZSTD_freeDCtx(dctx);
            set_err(err_buf, err_cap, "zstd: truncated input");
            return -1;
        }
    }
    ZSTD_freeDCtx(dctx);
    *out_buf = buf;
    *out_len = total;
    return 0;
}

// ---- Stateful single-frame streaming Zstd decompressor ----
struct nx18_zstd_stream {
    ZSTD_DCtx *dctx;
    uint8_t *pending;
    size_t pending_len;
    size_t pending_cap;
    int eof;
};

nx18_zstd_stream_t *nx18_zstd_stream_new(const uint8_t *dict, size_t dict_len,
                                         char *err_buf, size_t err_cap) {
    ZSTD_DCtx *dctx = ZSTD_createDCtx();
    if (!dctx) {
        set_err(err_buf, err_cap, "zstd_stream: createDCtx failed");
        return NULL;
    }
    if (dict && dict_len > 0) {
        size_t rc = ZSTD_DCtx_loadDictionary(dctx, dict, dict_len);
        if (ZSTD_isError(rc)) {
            set_err(err_buf, err_cap, ZSTD_getErrorName(rc));
            ZSTD_freeDCtx(dctx);
            return NULL;
        }
    }
    nx18_zstd_stream_t *st = (nx18_zstd_stream_t *)calloc(1, sizeof(*st));
    if (!st) {
        ZSTD_freeDCtx(dctx);
        set_err(err_buf, err_cap, "zstd_stream: OOM");
        return NULL;
    }
    st->dctx = dctx;
    return st;
}

void nx18_zstd_stream_free(nx18_zstd_stream_t *st) {
    if (!st) return;
    if (st->dctx) ZSTD_freeDCtx(st->dctx);
    free(st->pending);
    free(st);
}

int nx18_zstd_stream_decompress(nx18_zstd_stream_t *st,
                                const uint8_t *data, size_t data_len,
                                int64_t max_length,
                                uint8_t **out_buf, size_t *out_len,
                                int *out_eof, int *out_needs_input,
                                char *err_buf, size_t err_cap) {
    if (!st || !out_buf || !out_len || !out_eof || !out_needs_input) {
        set_err(err_buf, err_cap, "zstd_stream: invalid args");
        return -1;
    }
    *out_buf = NULL;
    *out_len = 0;
    *out_eof = st->eof;
    *out_needs_input = (st->pending_len == 0 && !st->eof);

    if (st->eof) {
        uint8_t *empty = (uint8_t *)malloc(1);
        if (!empty) { set_err(err_buf, err_cap, "zstd_stream: OOM"); return -1; }
        *out_buf = empty;
        *out_len = 0;
        *out_eof = 1;
        *out_needs_input = 0;
        return 0;
    }

    if (data && data_len > 0) {
        size_t need = st->pending_len + data_len;
        if (need < st->pending_len) {
            set_err(err_buf, err_cap, "zstd_stream: input overflow");
            return -1;
        }
        if (need > st->pending_cap) {
            size_t ncap = st->pending_cap ? st->pending_cap : 65536u;
            while (ncap < need) {
                if (ncap > SIZE_MAX / 2) { ncap = need; break; }
                ncap *= 2;
            }
            uint8_t *tmp = (uint8_t *)realloc(st->pending, ncap);
            if (!tmp) { set_err(err_buf, err_cap, "zstd_stream: OOM"); return -1; }
            st->pending = tmp;
            st->pending_cap = ncap;
        }
        memcpy(st->pending + st->pending_len, data, data_len);
        st->pending_len += data_len;
    }

    const size_t limit = max_length >= 0 ? (size_t)max_length : 0;
    if (max_length == 0) {
        uint8_t *empty = (uint8_t *)malloc(1);
        if (!empty) { set_err(err_buf, err_cap, "zstd_stream: OOM"); return -1; }
        *out_buf = empty;
        *out_len = 0;
        *out_eof = st->eof;
        *out_needs_input = (st->pending_len == 0);
        return 0;
    }

    size_t est = st->pending_len <= SIZE_MAX / 4 ? st->pending_len * 4 : SIZE_MAX;
    size_t cap = limit > 0 ? limit : (est > 65536u ? est : 65536u);
    uint8_t *buf = (uint8_t *)malloc(cap ? cap : 1u);
    if (!buf) { set_err(err_buf, err_cap, "zstd_stream: OOM"); return -1; }

    ZSTD_inBuffer zin = { st->pending, st->pending_len, 0 };
    size_t total = 0;
    int hit_eof = 0;
    int needs_in = 0;

    for (;;) {
        if (limit > 0 && total >= limit) {
            break;
        }
        if (total == cap) {
            size_t next = cap <= SIZE_MAX / 2 ? cap * 2 : SIZE_MAX;
            if (limit > 0 && next > limit) next = limit;
            uint8_t *tmp = (uint8_t *)realloc(buf, next);
            if (!tmp) { free(buf); set_err(err_buf, err_cap, "zstd_stream: OOM"); return -1; }
            buf = tmp;
            cap = next;
        }
        ZSTD_outBuffer zout = { buf + total, cap - total, 0 };
        size_t ret = ZSTD_decompressStream(st->dctx, &zout, &zin);
        if (ZSTD_isError(ret)) {
            set_err(err_buf, err_cap, ZSTD_getErrorName(ret));
            free(buf);
            return -1;
        }
        total += zout.pos;
        if (ret == 0) {
            hit_eof = 1;
            break;
        }
        if (limit > 0 && total >= limit) {
            break;
        }
        if (zin.pos >= zin.size && zout.pos == 0) {
            needs_in = 1;
            break;
        }
    }

    if (hit_eof) {
        st->eof = 1;
        st->pending_len = 0;
    } else if (zin.pos > 0) {
        size_t rem = st->pending_len - zin.pos;
        if (rem > 0) {
            memmove(st->pending, st->pending + zin.pos, rem);
        }
        st->pending_len = rem;
    }

    *out_buf = buf;
    *out_len = total;
    *out_eof = st->eof;
    *out_needs_input = st->eof ? 0 : (needs_in || st->pending_len == 0);
    return 0;
}
