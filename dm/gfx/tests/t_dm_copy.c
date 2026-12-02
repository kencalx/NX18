// dm_copy_big (../nvn/dm_copy.c, dm_copy_ssve.S): the bytes of every size around the 64 KB threshold, the 256 KB chunk and the kernel's 4-vector step, at many alignments,
// with the bytes around the destination untouched; overlapping ranges both ways (memmove's result); the memcpy fallback (forced, as on M1 / M2 / M3, and DM_SSVE_COPY=0);
// d8-d15 kept across the streaming switch; two threads at once (one streams, the other falls back); the big-copy line. On a CPU without SME2 the streaming cases run the
// fallback and say so. `./t_dm_copy bench` prints memcpy against the copy at the call sites' sizes (warm, source from DRAM, fresh destination)
#include "../nvn/dm_copy.h"
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void fill(uint8_t *p, size_t n, uint32_t seed) { for (size_t i = 0; i < n; i++) { seed = seed * 1664525u + 1013904223u; p[i] = (uint8_t)(seed >> 24); } }

static void one(size_t n, size_t so, size_t dof) {   // n bytes from src+so to dst+dof, 64 guard bytes each side
    size_t cap = n + 128 + 4096 + (so > dof ? so : dof);
    uint8_t *s = malloc(cap), *d = malloc(cap), *ref = malloc(cap);
    fill(s, cap, (uint32_t)(n * 31 + so)); memset(d, 0xA5, cap); memcpy(ref, d, cap); memcpy(ref + 64 + dof, s + so, n);
    dm_copy_big(d + 64 + dof, s + so, n, DMC_OTHER);
    CHECK(!memcmp(d, ref, cap), "size %zu src+%zu dst+%zu: bytes differ", n, so, dof);
    free(s); free(d); free(ref);
}

static void overlap(size_t n, ptrdiff_t shift) {   // dst = src + shift inside one buffer
    size_t cap = n + 2 * 8192; uint8_t *b = malloc(cap), *ref = malloc(cap);
    fill(b, cap, (uint32_t)n); memcpy(ref, b, cap);
    uint8_t *s = b + 8192, *d = s + shift;
    memmove(ref + 8192 + shift, ref + 8192, n);
    dm_copy_big(d, s, n, DMC_OTHER);
    CHECK(!memcmp(b, ref, cap), "overlap size %zu shift %td: not memmove's result", n, shift);
    free(b); free(ref);
}

static void sizes_and_alignments(const char *what) {
    static const size_t sz[] = {0, 1, 63, 64, 255, 256, 4095, (64u << 10) - 1, 64u << 10, (64u << 10) + 1, (64u << 10) + 255, (64u << 10) + 257, (256u << 10) - 1, 256u << 10,
                                (256u << 10) + 1, (256u << 10) + 4096 + 17, (1u << 20) + 1, (3u << 20) + 333};
    static const size_t al[][2] = {{0, 0}, {1, 0}, {0, 1}, {3, 5}, {15, 17}, {63, 1}, {64, 64}, {4095, 7}, {4096, 4096}};
    int before = fails;
    for (unsigned i = 0; i < sizeof sz / sizeof *sz; i++) for (unsigned j = 0; j < sizeof al / sizeof *al; j++) one(sz[i], al[j][0], al[j][1]);
    static const ptrdiff_t sh[] = {1, -1, 64, -64, 4096, -4096, 3, -7};
    for (unsigned j = 0; j < sizeof sh / sizeof *sh; j++) { overlap(64u << 10, sh[j]); overlap((256u << 10) + 99, sh[j]); overlap(1000, sh[j]); }
    printf("%s: sizes, alignments and overlaps %s\n", what, fails == before ? "ok" : "FAILED");
}

// Doubles live across the calls: at -O1 clang keeps them in d8-d15, which smstart / smstop zero unless the kernel keeps them
__attribute__((noinline)) static double callee_saved(void) {
    size_t n = 1u << 20; uint8_t *s = malloc(n), *d = malloc(n); fill(s, n, 7);
    double a = 1.5, b = 2.25, c = 3.125, e = 4.0625, f = 5.5, g = 6.75, h = 7.875, k = 8.0;
    for (int i = 0; i < 4; i++) { dm_copy_big(d, s, n, DMC_OTHER); a += 1; b *= 1.0001; c -= 0.5; e += b; f *= 0.999; g += a; h -= c; k += e; }
    free(s); free(d);
    return a + b + c + e + f + g + h + k;
}

static void *thr(void *arg) {
    size_t n = (2u << 20) + 5; uint8_t *s = malloc(n), *d = malloc(n); fill(s, n, (uint32_t)(uintptr_t)arg);
    for (int i = 0; i < 50; i++) { memset(d, 0, n); dm_copy_big(d, s, n, DMC_OTHER); if (memcmp(d, s, n)) { free(s); free(d); return (void *)1; } }
    free(s); free(d); return NULL;
}

static double now_ns(void) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (double)mach_absolute_time() * tb.numer / tb.denom; }
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
static uint8_t *g_ev; static const size_t EV = 256u << 20;
static void evict(void) { for (size_t o = 0; o < EV; o += 64) ((volatile uint8_t *)g_ev)[o]++; }
static double timed(int stream, uint8_t *d, const uint8_t *s, size_t n, int mode) {   // mode 0 warm, 1 source from DRAM, 2 that and a fresh destination; median of 11
    double v[11];
    for (int r = 0; r < 11; r++) {
        uint8_t *x = d; if (mode) evict(); if (mode == 2) x = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        dm_copy_big_force(stream); double t = now_ns(); dm_copy_big(x, s, n, DMC_OTHER); v[r] = now_ns() - t;
        if (mode == 2) munmap(x, n);
    }
    qsort(v, 11, sizeof *v, cmpd); return v[5];
}
static void bench(void) {
    g_ev = malloc(EV); memset(g_ev, 1, EV);
    size_t M = 32u << 20; uint8_t *s = malloc(M), *d = malloc(M); memset(s, 1, M); memset(d, 2, M);
    static const size_t sz[] = {64u << 10, 128u << 10, 256u << 10, 512u << 10, 1u << 20, 2u << 20, 4u << 20, 8u << 20, 16u << 20};
    static const char *const mn[] = {"warm", "source from DRAM", "DRAM + fresh destination"};
    printf("size\tcase\tmemcpy us\tdm_copy_big us\tspeed-up\n");
    for (int mode = 0; mode < 3; mode++) for (unsigned i = 0; i < sizeof sz / sizeof *sz; i++) {
        double m = timed(0, d, s, sz[i], mode), b = timed(1, d, s, sz[i], mode);
        printf("%zu KB\t%s\t%.1f\t%.1f\t%.2fx\n", sz[i] >> 10, mn[mode], m / 1e3, b / 1e3, m / b);
    }
    dm_copy_big_force(-1);
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "bench")) { bench(); return 0; }
    dm_copy_big_force(1); int hw = dm_copy_ssve();
    printf("SME2 %s: the streaming cases %s\n", hw ? "present" : "absent", hw ? "stream" : "run the memcpy fallback");
    sizes_and_alignments("streaming");
    double want; { dm_copy_big_force(0); want = callee_saved(); dm_copy_big_force(1); }
    double got = callee_saved(); CHECK(got == want, "d8-d15 not kept across the streaming switch: %.17g against %.17g", got, want);
    pthread_t t[4]; void *r;
    for (int i = 0; i < 4; i++) pthread_create(&t[i], NULL, thr, (void *)(uintptr_t)(i + 1));
    for (int i = 0; i < 4; i++) { pthread_join(t[i], &r); CHECK(!r, "thread %d: bytes differ", i); }
    char line[512]; dm_copy_big_text(line, sizeof line);   // drain
    { size_t n = 1u << 20; uint8_t *s = calloc(1, n), *d = malloc(n); dm_copy_big(d, s, n, DMC_SPARSE); dm_copy_big(d, s, 1000, DMC_POOL); free(s); free(d); }
    CHECK(dm_copy_big_text(line, sizeof line) && strstr(line, "sparse gathers 1, 1.0 MB") && !strstr(line, "pool tables") && strstr(line, hw ? "1.0 MB streamed" : "0.0 MB streamed"),
          "big-copy line: %s", line);
    CHECK(!dm_copy_big_text(line, sizeof line) && !line[0], "a second line with no copies: %s", line);
    dm_copy_big_force(0); CHECK(!dm_copy_ssve(), "forced memcpy still streams");
    sizes_and_alignments("memcpy fallback");
    dm_copy_big_force(-1);
    printf("as the CPU and DM_SSVE_COPY decide: %s\n", dm_copy_ssve() ? "streaming" : "memcpy");
    sizes_and_alignments("default");
    printf("%s\n", fails ? "FAILED" : "ok");
    return fails != 0;
}
