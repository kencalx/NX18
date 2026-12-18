// memstat.m's census and region dump (upstream fd64dd0a5, with its t_memstat and t_crash_diag checks in NX 18's form): DM_MEMSTAT_DUMP's parsing and its trigger by elapsed time, the
// region dump's clean regions of 1 MiB and more, the dyld shared cache classed as "system" by the dump and by the crash handler's census (top level, depth 0), and DM_MEMSTAT_DUMP=0
// through the sampler's own thread. Run by make run (macOS)
#include "../memstat.m"
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>

module_t *g_mod;
int g_nmod;
void svc_guest_range(uint8_t **base, size_t *size) { *base = NULL; *size = 0; }
int thr_name_of(pthread_t pt, char *b, size_t n) { (void)pt; (void)b; (void)n; return 0; }
uint64_t now_ns(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec; }

static int checks, failed;
static void expect(const char *what, int ok) { checks++; if (!ok) { failed++; fprintf(stderr, "FAIL: %s\n", what); } }
static int split_tabs(char *s, char **cols, int max) {
    int n = 0; char *p = s;
    while (n < max) { cols[n++] = p; char *t = strchr(p, '\t'); if (!t) break; *t = 0; p = t + 1; }
    char *nl = strchr(cols[n - 1], '\n'); if (nl) *nl = 0;
    return n;
}

int main(void) { @autoreleasepool {
    // DM_MEMSTAT_DUMP's second, and when the dump is due (memstat.tsv rounds its seconds with %.0f)
    expect("no value: none", dm_memstat_dump_at(NULL) == -1 && dm_memstat_dump_at("") == -1);
    expect("0 and 20", dm_memstat_dump_at("0") == 0 && dm_memstat_dump_at("20") == 20);
    expect("a sign, a letter, a suffix, a space or an overflow: none", dm_memstat_dump_at("-1") == -1 && dm_memstat_dump_at("abc") == -1 && dm_memstat_dump_at("20s") == -1
           && dm_memstat_dump_at(" 20") == -1 && dm_memstat_dump_at("99999999999999999999999") == -1);
    expect("off never dumps", !dm_memstat_should_dump(-1, 100.0));
    expect("0 at 0.0 s", dm_memstat_should_dump(0, 0.0));
    expect("20: not at 19.4 s, at 19.5, 20.0 and 25.0 s", !dm_memstat_should_dump(20, 19.4) && dm_memstat_should_dump(20, 19.5) && dm_memstat_should_dump(20, 20.0) && dm_memstat_should_dump(20, 25.0));

    // The region dump: clean 4 MiB regions (a reservation, a mapped file) are in it, and the shared cache is "system"
    const char *tmp = getenv("TMPDIR"); if (!tmp || !*tmp) tmp = "/tmp";
    char rpath[512]; snprintf(rpath, sizeof rpath, "%s/t_memstat_%d.regions", tmp, (int)getpid());
    const size_t clean = 4u << 20;
    void *anon4 = mmap(NULL, clean, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0), *file4 = MAP_FAILED;
    FILE *bf = tmpfile();
    if (bf && ftruncate(fileno(bf), (off_t)clean) == 0) file4 = mmap(NULL, clean, PROT_READ, MAP_SHARED, fileno(bf), 0);
    expect("a clean 4 MiB reservation and a 4 MiB mapped file", anon4 != MAP_FAILED && file4 != MAP_FAILED);
    expect("the dump is written", dm_memstat_dump_regions(rpath) == 1);
    FILE *rf = fopen(rpath, "r");
    int saw_anon = 0, saw_file = 0, header = 0; unsigned long long sys_mib = 0, file_mib = 0;
    char want_anon[32], want_file[32];
    snprintf(want_anon, sizeof want_anon, "%#lx", (unsigned long)(uintptr_t)anon4); snprintf(want_file, sizeof want_file, "%#lx", (unsigned long)(uintptr_t)file4);
    if (rf) {
        char line[1024];
        if (fgets(line, sizeof line, rf)) header = !strcmp(line, "start\tsize MiB\tclass\tuser_tag\tshare_mode\tobj_id\tref_count\tresident MiB\tdirty MiB\tswapped MiB\tfile\n");
        while (fgets(line, sizeof line, rf)) {
            char *c[16]; if (split_tabs(line, c, 16) != 11) continue;
            unsigned long long mib = strtoull(c[1], NULL, 10);
            if (!strcmp(c[2], "system")) sys_mib += mib;
            if (!strcmp(c[2], "file")) file_mib += mib;
            if (!strcmp(c[0], want_anon) && !strcmp(c[1], "4") && !strcmp(c[2], "other") && !strcmp(c[10], "0")) saw_anon = 1;
            if (!strcmp(c[0], want_file) && !strcmp(c[1], "4") && !strcmp(c[2], "file") && !strcmp(c[10], "1")) saw_file = 1;
        }
        fclose(rf);
    }
    expect("the dump's header", header);
    expect("the clean reservation is in the dump as other", saw_anon);
    expect("the clean mapped file is in the dump as file", saw_file);
    expect("the dyld shared cache is system in the dump (10 GB or more)", sys_mib >= 10240);
    expect("the shared cache is not counted as file in the dump (under 10 GB of file)", file_mib < 10240);
    unlink(rpath);

    // The crash handler's census: the shared cache is "system" there too
    FILE *cf = tmpfile(); char cl[2048] = ""; double sys_gb = -1, file_gb = -1;
    if (cf) {
        dm_vm_census(cf); rewind(cf);
        char line[2048];
        while (fgets(line, sizeof line, cf)) if (strstr(line, "address space by class")) { snprintf(cl, sizeof cl, "%s", line); break; }
        fclose(cf);
        const char *ps = strstr(cl, " system "), *pf = strstr(cl, " file ");
        if (ps) sys_gb = strtod(ps + 8, NULL);
        if (pf) file_gb = strtod(pf + 6, NULL);
    }
    expect("the census has its class line", cl[0] != 0);
    expect("the census classes the dyld shared cache as system (10 GB or more)", sys_gb >= 10.0);
    expect("the census does not count the shared cache as file (under 10 GB)", file_gb >= 0 && file_gb < 10.0);
    if (file4 != MAP_FAILED) munmap(file4, clean);
    if (bf) fclose(bf);
    if (anon4 != MAP_FAILED) munmap(anon4, clean);

    // DM_MEMSTAT_DUMP=0 through the sampler's thread: memstat.tsv and its .regions both come
    char path[512], reg[600]; snprintf(path, sizeof path, "%s/t_memstat_%d.tsv", tmp, (int)getpid()); snprintf(reg, sizeof reg, "%s.regions", path);
    setenv("DM_MEMSTAT", path, 1); setenv("DM_MEMSTAT_DUMP", "0", 1); unsetenv("DM_THRCPU");
    dm_diag_samplers_start();
    int got_tsv = 0, got_reg = 0;
    for (int i = 0; i < 500 && !(got_tsv && got_reg); i++) {
        struct stat st;
        if (!stat(path, &st) && st.st_size > 0) got_tsv = 1;
        if (!stat(reg, &st) && st.st_size > 0) got_reg = 1;
        usleep(10000);
    }
    expect("DM_MEMSTAT writes its lines", got_tsv);
    expect("DM_MEMSTAT_DUMP=0 writes the regions at the first sample", got_reg);
    {
        FILE *tf = fopen(path, "r");
        int got_gpu_hdr = 0, got_gpu_row = 0;
        if (tf) {
            char line[2048];
            while (fgets(line, sizeof line, tf)) {
                if (line[0] == '#') continue;
                if (strstr(line, "\tgpu_rt\tgpu_tex\tgpu_ane\tgpu_heap\tgpu_buf\tgpu_defer\n")) { got_gpu_hdr = 1; continue; }
                char *c[32];
                if (split_tabs(line, c, 32) == 23) got_gpu_row = 1;
            }
            fclose(tf);
        }
        expect("memstat.tsv header carries GPU owner ledger columns", got_gpu_hdr);
        expect("memstat.tsv rows carry 23 tab-separated columns including GPU owners", got_gpu_row);
    }
    unlink(path); unlink(reg);
    printf("t_memstat: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
