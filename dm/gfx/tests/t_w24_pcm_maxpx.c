// Standalone portable C11 unit and regression suite for Wave 24-4:
//   Default DM_NVN_PCM_MAXPX raised from 1024*1024 (1,048,576) to 1280*960 (1,228,800)
//   so 1440x810 (1,166,400 px) non-lossy targets and 1440x810-max resolution families
//   qualify for pass-as-compute while preserving lossy preference on RGBA16F/sRGB/RGB10A2
//   and keeping 1600x900+ / 1920x1080+ / 2560x2560+ behavior intact.
//
// Builds cleanly on Windows Clang 23, Linux, and macOS with ASan+UBSan:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 t_w24_pcm_maxpx.c -o t_w24_pcm_maxpx

#include <stdint.h>
#include <stdio.h>

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

enum {
    PCM_MAXPX_DEF = 1280 * 960,
    LOSSY_PCM_PREF_MIN_PX = 512 * 384
};

static uint64_t pcm_judge_px(uint64_t w, uint64_t h, unsigned mips) {
    if (mips > 1) {
        uint64_t mw = (w >> 1) ? (w >> 1) : 1ull;
        uint64_t mh = (h >> 1) ? (h >> 1) : 1ull;
        return mw * mh;
    }
    return w * h;
}

static int pcm_usage_allows(uint64_t w, uint64_t h, unsigned mips, int lossy_eligible, uint64_t max_px) {
    if (max_px == 0) return 0;
    if (lossy_eligible && mips == 1 && w * h >= LOSSY_PCM_PREF_MIN_PX) return 0;
    return pcm_judge_px(w, h, mips) <= max_px;
}

static int fam_usage_allows(uint64_t fam_max_px, int nocomp, uint64_t max_px) {
    if (max_px == 0) return 0;
    return nocomp || fam_max_px <= max_px;
}

static int pcm_writable_4x_ok(uint64_t w, uint64_t h, uint64_t max_px) {
    if (max_px == 0) return 0;
    return w * h <= max_px * 4ull;
}

int main(void) {
    CHECK(PCM_MAXPX_DEF == 1228800, "PCM_MAXPX_DEF is 1280*960 = 1,228,800 px");

    // 1440x810 (1,166,400 px) non-lossy targets (R11G11B10F, RG16F, R8, linear RGBA8) now qualify
    CHECK(pcm_usage_allows(1440, 810, 1, 0, PCM_MAXPX_DEF) == 1,
          "1440x810 non-lossy single-mip target qualifies for PCM ShaderWrite");
    CHECK(fam_usage_allows(1440ull * 810ull, 0, PCM_MAXPX_DEF) == 1,
          "1440x810-max compressed resolution family qualifies for PCM ShaderWrite");

    // Lossy-preferred 1440x810 targets (RGBA16F, RGB10A2, sRGB) keep lossy compression
    CHECK(pcm_usage_allows(1440, 810, 1, 1, PCM_MAXPX_DEF) == 0,
          "1440x810 lossy-eligible target stays lossy-compressed");

    // 1600x900 (t_image_alias.m) and 1920x1080 (t_pcm_kernel.m) still stay above default maxpx
    CHECK(pcm_usage_allows(1600, 900, 1, 0, PCM_MAXPX_DEF) == 0,
          "1600x900 single-mip target stays above PCM_MAXPX_DEF");
    CHECK(fam_usage_allows(1600ull * 900ull, 0, PCM_MAXPX_DEF) == 0,
          "1600x900 compressed family stays above PCM_MAXPX_DEF");
    CHECK(pcm_usage_allows(1920, 1080, 1, 0, PCM_MAXPX_DEF) == 0,
          "1920x1080 single-mip target stays above PCM_MAXPX_DEF");

    // 4096x4096 multi-mip (mip 1 = 2048x2048 = 4,194,304 > 1,228,800) stays rejected on creation
    CHECK(pcm_usage_allows(4096, 4096, 2, 0, PCM_MAXPX_DEF) == 0,
          "4096x4096 mip1 (2048x2048) stays above PCM_MAXPX_DEF");

    // 4x writable ceiling (4,915,200 px) admits 2048x2048 and rejects 2560x2560 (t_pcm_kernel.m)
    CHECK(pcm_writable_4x_ok(2048, 2048, PCM_MAXPX_DEF) == 1,
          "2048x2048 passes 4x PCM_MAXPX_DEF writable ceiling");
    CHECK(pcm_writable_4x_ok(2560, 2560, PCM_MAXPX_DEF) == 0,
          "2560x2560 stays rejected by 4x PCM_MAXPX_DEF writable ceiling");

    // Explicit DM_NVN_PCM_MAXPX=0 disables all targets
    CHECK(pcm_usage_allows(128, 128, 1, 0, 0) == 0, "DM_NVN_PCM_MAXPX=0 disables 128x128");
    CHECK(fam_usage_allows(128ull * 128ull, 1, 0) == 0, "DM_NVN_PCM_MAXPX=0 disables families");
    CHECK(pcm_writable_4x_ok(128, 128, 0) == 0, "DM_NVN_PCM_MAXPX=0 disables 4x ceiling");

    printf("t_w24_pcm_maxpx: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
