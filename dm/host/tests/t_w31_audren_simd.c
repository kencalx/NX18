// Bit-exact verification and microbenchmark for hle_audren.c's Wide-NEON audio
// downmix (audren_mix_frame), int16 clamp + silence detect (audren_clamp_s16),
// and 3:2 Blackman-sinc FIR resampler (up_3_2).
// Portable across Windows Clang (x64 ASan+UBSan) and macOS ARM64 (NEON vs scalar).
#define DM_TEST_AUDREN_SIMD 1
#include "../hle_audren.c"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

static int32_t rand_s32_range(uint64_t *rng, int32_t lo, int32_t hi) {
    uint64_t span = (uint64_t)((int64_t)hi - (int64_t)lo) + 1ull;
    return (int32_t)((int64_t)lo + (int64_t)(xorshift64(rng) % span));
}

static uint64_t wall_ns(void) {
    struct timespec ts;
    int ok = timespec_get(&ts, TIME_UTC);
    assert(ok == TIME_UTC);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void test_mix_frame(void) {
    static _Alignas(16) int32_t in_buf[6][256];
    static _Alignas(16) int32_t out_fast[256 * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int32_t out_ref[256 * DM_AUDIO_SINK_CHANNELS];
    const int32_t *ch[6] = {in_buf[0], in_buf[1], in_buf[2], in_buf[3], in_buf[4], in_buf[5]};

    // 1. Extreme values & phase-cancellation pairs across k = 1, 2, 3, 6 and odd/even lengths
    static const int32_t extremes[] = {
        0, 1, -1, 32767, -32768, 32768, -32769, 60000, -60000,
        INT32_MAX, INT32_MIN, INT32_MAX - 1, INT32_MIN + 1,
        12345678, -12345678, 0x7fff0000, -0x7fff0000,
    };
    const size_t n_ext = sizeof extremes / sizeof *extremes;
    const uint32_t ks[] = {1, 2, 3, 6};
    const uint32_t lengths[] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 159, 160, 161, 239, 240};

    uint64_t rng = 0x9e3779b97f4a7c15ull;
    for (size_t ki = 0; ki < sizeof ks / sizeof *ks; ki++) {
        uint32_t k = ks[ki];
        for (size_t li = 0; li < sizeof lengths / sizeof *lengths; li++) {
            uint32_t samples = lengths[li];
            for (uint32_t c = 0; c < 6; c++) {
                for (uint32_t s = 0; s < samples; s++) {
                    if (s < n_ext) {
                        in_buf[c][s] = extremes[(s + c * 3) % n_ext];
                    } else {
                        in_buf[c][s] = (int32_t)xorshift64(&rng);
                    }
                }
            }
            memset(out_fast, 0x5a, sizeof out_fast);
            memset(out_ref, 0x5a, sizeof out_ref);
            audren_mix_frame(out_fast, ch, k, samples);
            audren_mix_frame_scalar(out_ref, ch, k, samples);
            assert(memcmp(out_fast, out_ref, sizeof out_fast) == 0);
        }
    }

    // 2. Phase cancellation before clipping (matches t_audren_layout.c)
    for (uint32_t c = 0; c < 6; c++) {
        for (uint32_t s = 0; s < 240; s++) {
            in_buf[c][s] = (c == 0) ? -30000 : (c == 2) ? 60000 : 0;
        }
    }
    audren_mix_frame(out_fast, ch, 6, 240);
    audren_mix_frame_scalar(out_ref, ch, 6, 240);
    assert(memcmp(out_fast, out_ref, 240 * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t)) == 0);
    static int16_t pcm[240 * DM_AUDIO_SINK_CHANNELS];
    uint64_t loud = audren_clamp_s16(pcm, out_fast, 240 * DM_AUDIO_SINK_CHANNELS);
    assert(loud != 0);
    for (uint32_t s = 0; s < 240; s++) {
        const int16_t *f = pcm + DM_AUDIO_SINK_CHANNELS * s;
        assert(f[0] == -30000 && f[1] == 0 && f[2] == 32767 && f[3] == 0 && f[4] == 0 && f[5] == 0 && f[6] == 12420 && f[7] == 32767);
    }

    // 3. Cancellation to exact silence (opposite front and back/center pairs)
    for (uint32_t s = 0; s < 16; s++) {
        in_buf[0][s] = 23167;
        in_buf[1][s] = -23167;
        in_buf[2][s] = -32768;
        in_buf[3][s] = 0;
        in_buf[4][s] = 0;
        in_buf[5][s] = 32768;
    }
    audren_mix_frame(out_fast, ch, 6, 16);
    audren_mix_frame_scalar(out_ref, ch, 6, 16);
    assert(memcmp(out_fast, out_ref, 16 * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t)) == 0);
    for (uint32_t s = 0; s < 16; s++) {
        assert(out_fast[DM_AUDIO_SINK_CHANNELS * s + 6] == 0);
        assert(out_fast[DM_AUDIO_SINK_CHANNELS * s + 7] == -23167);
    }
}

static void test_clamp_s16(void) {
    static _Alignas(16) int32_t src[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int16_t dst_fast[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int16_t dst_ref[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];

    // 1. Pure silence across lengths 1..64 and 1920
    memset(src, 0, sizeof src);
    for (uint32_t n = 1; n <= 64; n++) {
        uint64_t lf = audren_clamp_s16(dst_fast, src, n);
        uint64_t lr = audren_clamp_s16_scalar(dst_ref, src, n);
        assert(lf == 0 && lr == 0);
        assert(memcmp(dst_fast, dst_ref, n * sizeof(int16_t)) == 0);
    }
    assert(audren_clamp_s16(dst_fast, src, 240 * DM_AUDIO_SINK_CHANNELS) == 0);

    // 2. Single non-zero sample in every lane 0..15 across all boundary values
    static const int32_t boundaries[] = {1, -1, 32766, 32767, 32768, -32767, -32768, -32769, INT32_MAX, INT32_MIN};
    for (uint32_t n = 1; n <= 24; n++) {
        for (uint32_t lane = 0; lane < n; lane++) {
            for (size_t bi = 0; bi < sizeof boundaries / sizeof *boundaries; bi++) {
                memset(src, 0, n * sizeof(int32_t));
                src[lane] = boundaries[bi];
                memset(dst_fast, 0x33, (n + 8) * sizeof(int16_t));
                memset(dst_ref, 0x33, (n + 8) * sizeof(int16_t));
                uint64_t lf = audren_clamp_s16(dst_fast, src, n);
                uint64_t lr = audren_clamp_s16_scalar(dst_ref, src, n);
                assert(lf != 0 && lr != 0);
                assert(memcmp(dst_fast, dst_ref, (n + 8) * sizeof(int16_t)) == 0);
                int32_t expect = boundaries[bi] > 32767 ? 32767 : boundaries[bi] < -32768 ? -32768 : boundaries[bi];
                assert(dst_fast[lane] == (int16_t)expect);
            }
        }
    }

    // 3. Randomized buffers (various lengths + full 240-sample 8-ch frame)
    uint64_t rng = 0x123456789abcdef0ull;
    const uint32_t lens[] = {1, 3, 7, 8, 9, 15, 16, 17, 63, 64, 65, 255, 256, 1920};
    for (size_t li = 0; li < sizeof lens / sizeof *lens; li++) {
        uint32_t n = lens[li];
        for (uint32_t i = 0; i < n; i++) src[i] = (int32_t)xorshift64(&rng);
        uint64_t lf = audren_clamp_s16(dst_fast, src, n);
        uint64_t lr = audren_clamp_s16_scalar(dst_ref, src, n);
        assert((lf != 0) == (lr != 0));
        assert(memcmp(dst_fast, dst_ref, n * sizeof(int16_t)) == 0);
    }
}

static void test_up_3_2(void) {
    static ar_t a_fast, a_ref;
    static _Alignas(16) int32_t in_buf[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int32_t out_fast[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int32_t out_ref[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];

    // 1. DC unity gain across all 8 channels (multi-frame streaming)
    memset(&a_fast, 0, sizeof a_fast);
    memset(&a_ref, 0, sizeof a_ref);
    for (uint32_t s = 0; s < 160; s++) {
        for (int c = 0; c < DM_AUDIO_SINK_CHANNELS; c++) {
            in_buf[s * DM_AUDIO_SINK_CHANNELS + c] = (c & 1) ? -20000 : 20000;
        }
    }
    for (int f = 0; f < 4; f++) {
        uint32_t mf = up_3_2(&a_fast, in_buf, 160, out_fast, DM_AUDIO_SINK_CHANNELS);
        uint32_t mr = up_3_2_scalar(&a_ref, in_buf, 160, out_ref, DM_AUDIO_SINK_CHANNELS);
        assert(mf == 240 && mr == 240 && a_fast.up_pos == a_ref.up_pos);
        assert(memcmp(out_fast, out_ref, (size_t)mf * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t)) == 0);
        if (f >= 1) {
            for (uint32_t m = 0; m < mf; m++) {
                for (int c = 0; c < DM_AUDIO_SINK_CHANNELS; c++) {
                    assert(out_fast[m * DM_AUDIO_SINK_CHANNELS + c] == ((c & 1) ? -20000 : 20000));
                }
            }
        }
    }

    // 2. Impulse response (single non-zero sample at s = 20, channel 3)
    memset(&a_fast, 0, sizeof a_fast);
    memset(&a_ref, 0, sizeof a_ref);
    memset(in_buf, 0, 160 * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t));
    in_buf[20 * DM_AUDIO_SINK_CHANNELS + 3] = 1000000;
    uint32_t mf = up_3_2(&a_fast, in_buf, 160, out_fast, DM_AUDIO_SINK_CHANNELS);
    uint32_t mr = up_3_2_scalar(&a_ref, in_buf, 160, out_ref, DM_AUDIO_SINK_CHANNELS);
    assert(mf == 240 && mr == 240);
    assert(memcmp(out_fast, out_ref, (size_t)mf * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t)) == 0);
    int32_t peak = 0;
    for (uint32_t m = 0; m < mf; m++) {
        for (int c = 0; c < DM_AUDIO_SINK_CHANNELS; c++) {
            int32_t v = out_fast[m * DM_AUDIO_SINK_CHANNELS + c];
            if (c != 3) assert(v == 0);
            else if (v > peak) peak = v;
        }
    }
    assert(peak > 800000 && peak <= 1000000);

    // 3. Extreme saturation clamp (INT32_MAX / INT32_MIN / 2147483520 boundary)
    memset(&a_fast, 0, sizeof a_fast);
    memset(&a_ref, 0, sizeof a_ref);
    for (uint32_t s = 0; s < 160; s++) {
        for (int c = 0; c < DM_AUDIO_SINK_CHANNELS; c++) {
            in_buf[s * DM_AUDIO_SINK_CHANNELS + c] = (c < 4) ? INT32_MAX : INT32_MIN;
        }
    }
    for (int f = 0; f < 3; f++) {
        mf = up_3_2(&a_fast, in_buf, 160, out_fast, DM_AUDIO_SINK_CHANNELS);
        mr = up_3_2_scalar(&a_ref, in_buf, 160, out_ref, DM_AUDIO_SINK_CHANNELS);
        assert(mf == 240 && mr == 240);
        assert(memcmp(out_fast, out_ref, (size_t)mf * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t)) == 0);
        if (f >= 1) {
            for (uint32_t m = 0; m < mf; m++) {
                for (int c = 0; c < 4; c++) assert(out_fast[m * DM_AUDIO_SINK_CHANNELS + c] == INT32_MAX);
                for (int c = 4; c < 8; c++) assert(out_fast[m * DM_AUDIO_SINK_CHANNELS + c] == INT32_MIN);
            }
        }
    }

    // 4. Multi-frame streaming across 20 consecutive frames with odd lengths (tests up_pos wraparound 0/1 and in-place aliasing!)
    memset(&a_fast, 0, sizeof a_fast);
    memset(&a_ref, 0, sizeof a_ref);
    uint64_t rng = 0xcafebabedeadbeefull;
    int seen_pos[2] = {0, 0};
    const uint32_t frame_sizes[] = {17, 53, 101, 160, 159, 161, 31, 64, 127, 160};
    for (int f = 0; f < 20; f++) {
        assert(a_fast.up_pos < 2);
        seen_pos[a_fast.up_pos] = 1;
        uint32_t n = frame_sizes[f % (sizeof frame_sizes / sizeof *frame_sizes)];
        for (uint32_t i = 0; i < n * DM_AUDIO_SINK_CHANNELS; i++) {
            int32_t v = (f % 4 == 0) ? (int32_t)xorshift64(&rng) : rand_s32_range(&rng, -100000, 100000);
            out_fast[i] = v;
            out_ref[i] = v;
        }
        // In-place (out == in), just like capture() does!
        mf = up_3_2(&a_fast, out_fast, n, out_fast, DM_AUDIO_SINK_CHANNELS);
        mr = up_3_2_scalar(&a_ref, out_ref, n, out_ref, DM_AUDIO_SINK_CHANNELS);
        assert(mf == mr && a_fast.up_pos == a_ref.up_pos);
        assert(memcmp(out_fast, out_ref, (size_t)mf * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t)) == 0);
    }
    assert(seen_pos[0] && seen_pos[1]);

    // 5. Non-8 channel counts (nch = 2 and nch = 6, matching t_audren_layout.c)
    for (int nch_i = 0; nch_i < 2; nch_i++) {
        int nch = nch_i == 0 ? 2 : 6;
        memset(&a_fast, 0, sizeof a_fast);
        memset(&a_ref, 0, sizeof a_ref);
        for (uint32_t i = 0; i < 160u * (uint32_t)nch; i++) in_buf[i] = rand_s32_range(&rng, -60000, 60000);
        mf = up_3_2(&a_fast, in_buf, 160, out_fast, nch);
        mr = up_3_2_scalar(&a_ref, in_buf, 160, out_ref, nch);
        assert(mf == 240 && mr == 240 && a_fast.up_pos == a_ref.up_pos);
        assert(memcmp(out_fast, out_ref, (size_t)mf * (size_t)nch * sizeof(int32_t)) == 0);
    }

    // 6. Exact golden FNV-1a regression from t_audren_layout.c (48 kHz and 32 kHz)
    const uint64_t golden[2] = {0xb2c91fe377e1ac44ull, 0x9dfef1ca9df24ea6ull};
    for (int r = 0; r < 2; r++) {
        int rate = r ? 32000 : 48000;
        uint32_t count = r ? 160u : 240u;
        memset(&a_fast, 0, sizeof a_fast);
        uint64_t hash = 14695981039346656037ull;
        static int32_t mix[6][240];
        const int32_t *ch[6] = {mix[0], mix[1], mix[2], mix[3], mix[4], mix[5]};
        static _Alignas(16) int32_t st[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
        static _Alignas(16) int16_t pcm[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
        for (int frame = 0; frame < 3; frame++) {
            for (int c = 0; c < 6; c++) {
                for (uint32_t i = 0; i < count; i++) {
                    mix[c][i] = ((frame * 977 + c * 7919 + (int)i * 613) % 120001) - 60000;
                }
            }
            audren_mix_frame(st, ch, 6, count);
            uint32_t nout = rate == 48000 ? count : up_3_2(&a_fast, st, count, st, DM_AUDIO_SINK_CHANNELS);
            assert(nout == 240);
            (void)audren_clamp_s16(pcm, st, nout * DM_AUDIO_SINK_CHANNELS);
            for (uint32_t i = 0; i < 240; i++) {
                for (int j = 6; j < 8; j++) {
                    uint16_t v = (uint16_t)pcm[i * DM_AUDIO_SINK_CHANNELS + j];
                    hash = (hash ^ (v & 255u)) * 1099511628211ull;
                    hash = (hash ^ (v >> 8)) * 1099511628211ull;
                }
            }
        }
        assert(hash == golden[r]);
    }

    // 7. 10,000 randomized frames asserting 0-bit difference between NEON and scalar
    memset(&a_fast, 0, sizeof a_fast);
    memset(&a_ref, 0, sizeof a_ref);
    for (int f = 0; f < 10000; f++) {
        uint32_t n = (f % 17 == 0) ? 160u : (uint32_t)(16 + (xorshift64(&rng) % 64));
        for (uint32_t i = 0; i < n * DM_AUDIO_SINK_CHANNELS; i++) {
            int32_t v;
            uint64_t mode = xorshift64(&rng) & 7;
            if (mode == 0) v = (int32_t)xorshift64(&rng);
            else if (mode == 1) v = (xorshift64(&rng) & 1) ? INT32_MAX : INT32_MIN;
            else v = rand_s32_range(&rng, -90000, 90000);
            in_buf[i] = v;
        }
        mf = up_3_2(&a_fast, in_buf, n, out_fast, DM_AUDIO_SINK_CHANNELS);
        mr = up_3_2_scalar(&a_ref, in_buf, n, out_ref, DM_AUDIO_SINK_CHANNELS);
        assert(mf == mr && a_fast.up_pos == a_ref.up_pos);
        assert(memcmp(out_fast, out_ref, (size_t)mf * DM_AUDIO_SINK_CHANNELS * sizeof(int32_t)) == 0);
    }
}

static void run_bench(void) {
    static _Alignas(16) int32_t mix[6][240];
    static _Alignas(16) int32_t st[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static _Alignas(16) int16_t dst[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];
    static ar_t a_fast, a_ref;
    const int32_t *ch[6] = {mix[0], mix[1], mix[2], mix[3], mix[4], mix[5]};
    uint64_t rng = 0xdeadbeef12345678ull;
    for (int c = 0; c < 6; c++) {
        for (int i = 0; i < 240; i++) mix[c][i] = rand_s32_range(&rng, -60000, 60000);
    }

    const int iters48 = 50000;
    const int iters32 = 20000;
    volatile uint64_t sink = 0;

    // 48 kHz (240 samples, k=6): mix + clamp
    uint64_t t0 = wall_ns();
    for (int i = 0; i < iters48; i++) {
        audren_mix_frame_scalar(st, ch, 6, 240);
        sink ^= audren_clamp_s16_scalar(dst, st, 240 * DM_AUDIO_SINK_CHANNELS);
    }
    uint64_t t1 = wall_ns();
    for (int i = 0; i < iters48; i++) {
        audren_mix_frame(st, ch, 6, 240);
        sink ^= audren_clamp_s16(dst, st, 240 * DM_AUDIO_SINK_CHANNELS);
    }
    uint64_t t2 = wall_ns();

    // 32 -> 48 kHz (160 -> 240 samples, k=6): mix + up_3_2 + clamp
    memset(&a_ref, 0, sizeof a_ref);
    memset(&a_fast, 0, sizeof a_fast);
    uint64_t t3 = wall_ns();
    for (int i = 0; i < iters32; i++) {
        audren_mix_frame_scalar(st, ch, 6, 160);
        uint32_t nout = up_3_2_scalar(&a_ref, st, 160, st, DM_AUDIO_SINK_CHANNELS);
        sink ^= audren_clamp_s16_scalar(dst, st, nout * DM_AUDIO_SINK_CHANNELS);
    }
    uint64_t t4 = wall_ns();
    for (int i = 0; i < iters32; i++) {
        audren_mix_frame(st, ch, 6, 160);
        uint32_t nout = up_3_2(&a_fast, st, 160, st, DM_AUDIO_SINK_CHANNELS);
        sink ^= audren_clamp_s16(dst, st, nout * DM_AUDIO_SINK_CHANNELS);
    }
    uint64_t t5 = wall_ns();

    double s48 = (double)(t1 - t0) / iters48;
    double n48 = (double)(t2 - t1) / iters48;
    double s32 = (double)(t4 - t3) / iters32;
    double n32 = (double)(t5 - t4) / iters32;
    printf("audren bench (%s): 48kHz mix+clamp scalar=%.1f ns/f fast=%.1f ns/f (%.2fx); "
           "32->48kHz mix+up32+clamp scalar=%.1f ns/f fast=%.1f ns/f (%.2fx) [sink=%llx]\n",
#if defined(__aarch64__)
           "aarch64-neon",
#else
           "scalar-host",
#endif
           s48, n48, n48 > 0 ? s48 / n48 : 1.0,
           s32, n32, n32 > 0 ? s32 / n32 : 1.0,
           (unsigned long long)sink);
}

int main(int argc, char **argv) {
    test_mix_frame();
    test_clamp_s16();
    test_up_3_2();
    printf("audren simd (%s): mix_frame, clamp_s16, and up_3_2 (10,000 frames + golden 48k/32k FNV-1a) 0-bit diff passed\n",
#if defined(__aarch64__)
           "aarch64-neon"
#else
           "scalar-host"
#endif
    );
    if (argc == 2 && strcmp(argv[1], "--bench") == 0) {
        run_bench();
    }
    return 0;
}
