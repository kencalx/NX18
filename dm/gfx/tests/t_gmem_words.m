// The raw pool table words of the argument blocks encoded so far follow the pools at commit (nvn_mtl.m gmem_slot_note, gmem_commit_patch): a pool made after a block was encoded is in the
// table its word points at when the GPU reads it, a word behind the pools or holding an older table is rewritten and counted, and a word that is current is left alone. The segment an
// indirect-count multi-draw's CPU wait commits (mdi_wait) is patched the same way.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
// Whether the table the GPU address names has an entry that starts at the guest address (every table is the current one's or an older, still alive one)
static int table_has(uint64_t table_gpu, uint64_t guest) {
    if (!g_gmem_buf || g_gmem_buf.gpuAddress != table_gpu) return 0;
    const uint8_t *t = g_gmem_buf.contents;
    for (unsigned k = 1, n = (unsigned)(g_gmem_buf.length / DMSH_GMEM_MAP_ENTRY); k < n; k++) { uint64_t lo; memcpy(&lo, t + (size_t)k * DMSH_GMEM_MAP_ENTRY, sizeof lo); if (lo == guest) return 1; }
    return 0;
}
int main(void) { @autoreleasepool {
    mtl_init();
    const uint64_t MB = 1ull << 20;
    uint8_t *mem = mmap(NULL, 64 * MB, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (mem == MAP_FAILED) abort();
    uint64_t a = (uint64_t)(uintptr_t)mem;
    mtl_pool_add(mem, 4 * MB); mtl_pool_addressed(mem, 4 * MB);
    mtl_sub_begin();
    uint64_t t0 = gmem_map_gpu();                    // the table two argument blocks were encoded with
    uint64_t w0 = t0, w1 = t0, w2 = 0;
    uint64_t words0, older0, behind0; mtl_gmem_words(&words0, &older0, &behind0);
    gmem_slot_note(&w0, NULL); gmem_slot_note(&w1, NULL);
    gmem_commit_patch();
    uint64_t words, older, behind; mtl_gmem_words(&words, &older, &behind);
    CHECK("an unchanged table leaves the words alone", w0 == t0 && w1 == t0 && g_gmem_buf.gpuAddress == t0);
    CHECK("two words counted, none out of date", words - words0 == 2 && older == older0 && behind == behind0);
    mtl_pool_add(mem + 8 * MB, 4 * MB); mtl_pool_addressed(mem + 8 * MB, 4 * MB);              // a pool made after the blocks were encoded
    CHECK("the table the words hold lacks it", !table_has(t0, a + 8 * MB));
    gmem_slot_note(&w0, NULL); gmem_slot_note(&w1, NULL);
    gmem_commit_patch();
    uint64_t t1 = g_gmem_buf.gpuAddress;
    CHECK("a new table was built, not the old one refilled", t1 != t0);
    CHECK("both words point at it", w0 == t1 && w1 == t1);
    CHECK("it holds the pool made after they were encoded", table_has(t1, a + 8 * MB));
    mtl_gmem_words(&words, &older, &behind);
    CHECK("two words counted as behind the pools", behind - behind0 == 2 && older == older0);
    mtl_pool_add(mem + 16 * MB, 4 * MB); mtl_pool_addressed(mem + 16 * MB, 4 * MB);
    uint64_t t2 = gmem_map_at(1).gpuAddress;         // another block is encoded with the newer table (as a segment commit builds it; a draw keeps t1 now: t_gmem_keep), then the pools change again
    mtl_pool_add(mem + 24 * MB, 4 * MB); mtl_pool_addressed(mem + 24 * MB, 4 * MB);
    w2 = t1;                                         // a block encoded with the older table
    uint64_t w3 = t2;                                // and one with the table that now lags the pools
    gmem_slot_note(&w2, NULL); gmem_slot_note(&w3, NULL);
    gmem_commit_patch();
    uint64_t t3 = g_gmem_buf.gpuAddress;
    CHECK("the words follow the last table", w2 == t3 && w3 == t3 && t3 != t2);
    CHECK("it holds all four added pools", table_has(t3, a + 8 * MB) && table_has(t3, a + 16 * MB) && table_has(t3, a + 24 * MB));
    mtl_gmem_words(&words, &older, &behind);
    CHECK("one word counted as older, one as behind", older - older0 == 1 && behind - behind0 == 3);
    gmem_commit_patch();                             // nothing noted since
    CHECK("a commit with no words changes nothing", g_gmem_buf.gpuAddress == t3);
    // a write log is read against the table the shader searched: when its block's word is repointed at a newer table, the log follows it
    id<MTLBuffer> t3buf = g_gmem_buf;
    uint64_t w4 = t3; (void)gml_take(t3buf); NvGmlLog *lg = g_gml_last;
    CHECK("a log is taken with the table its block holds", lg && lg->map == t3buf);
    mtl_pool_add(mem + 32 * MB, 4 * MB); mtl_pool_addressed(mem + 32 * MB, 4 * MB);             // a pool the block's table lacks
    gmem_slot_note(&w4, (__bridge void *)lg);
    gmem_commit_patch();
    CHECK("its word follows the newer table", w4 == g_gmem_buf.gpuAddress && w4 != t3);
    CHECK("and its log is read against that table, not the older one", lg->map == g_gmem_buf && lg->map != t3buf);
    // The CPU wait of an indirect-count multi-draw (mdi_wait) commits the part of the submission encoded so far, and the GPU runs it before the submission's own commit: that commit is a
    // segment too, so a block encoded before a pool was made must point at a table that holds it when the wait commits it (it did not: the word kept the older table until the end)
    uint64_t t4 = g_gmem_buf.gpuAddress, w5 = t4;
    mtl_pool_add(mem + 40 * MB, 4 * MB); mtl_pool_addressed(mem + 40 * MB, 4 * MB);             // a pool made after the block was encoded
    gmem_slot_note(&w5, NULL);
    uint64_t v0 = g_mdi_v; mdi_wait();
    CHECK("the indirect-count wait committed and waited", g_mdi_v == v0 + 1);
    CHECK("its commit points the word at a newer table", w5 == g_gmem_buf.gpuAddress && w5 != t4);
    CHECK("that table holds the pool made after the block was encoded", table_has(w5, a + 40 * MB));
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    CHECK("GPU has no submission error", !mtl_last_commit_error());
    {   // A pointer in a bound storage slot reaches an existing pool that no address getter exposed (gmem_discover; upstream f15d65850, its pools moved past NX 18's 0-44 MB ones).
        // NX 18 keeps a draw's table and makes its word current at the commit (gmem_commit_patch), so each check reads the table a word noted before the discovery holds after a commit
        mtl_sub_begin();
        uint8_t *src = mem + 32 * MB, *dst = mem + 48 * MB; uint64_t ptr = (uint64_t)(uintptr_t)dst + 0x100;
        mtl_pool_add(dst, 4 * MB);
        CHECK("unaddressed target is absent", !table_has(gmem_map_gpu(), (uint64_t)(uintptr_t)dst));
        NvShader *sh = [NvShader new]; sh->rf.ngptr = 1; sh->rf.gptr = calloc(1, sizeof *sh->rf.gptr); sh->rf.gptr[0].reg = 0; sh->rf.gptr[0].off = 8;
        #define DISCOVERED(guest) ({ uint64_t w_ = gmem_map_gpu(); gmem_slot_note(&w_, NULL); gmem_discover(sh, 0); gmem_commit_patch(); table_has(w_, (guest)); })
        S.ssbo[0][0] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)src, .size = 16}; memcpy(src + 8, &ptr, 8);
        CHECK("pointer discovery patches the existing table", DISCOVERED((uint64_t)(uintptr_t)dst));
        int ranges = g_naddr; ptr += 0x100; memcpy(src + 8, &ptr, 8); gmem_discover(sh, 0);
        CHECK("interior pointers reuse one logical range", g_naddr == ranges);
        uint8_t *dst2 = mem + 56 * MB; mtl_pool_add(dst2, 4 * MB); ptr = (uint64_t)(uintptr_t)dst2;
        S.ssbo[0][0].size = 15; memcpy(src + 8, &ptr, 8);
        CHECK("a short source stays unread", !DISCOVERED(ptr));
        S.ssbo[0][0].size = 16;
        CHECK("new pointer data without rebinding is discovered", DISCOVERED(ptr));
        uint8_t *small = mem + 36 * MB + 0x1000; mtl_pool_add(small, 0x1000); uint64_t inside = (uint64_t)(uintptr_t)small + 16;
        memcpy(src + 8, &inside, 8);
        CHECK("discovery starts at the logical pool, excluding Metal's aligned padding", DISCOVERED((uint64_t)(uintptr_t)small));
        uint8_t *dst3 = mem + 60 * MB; mtl_pool_add(dst3, 4 * MB); uint64_t queued = (uint64_t)(uintptr_t)dst3;
        uint64_t invalid = UINT64_MAX; mtl_sub_update(&invalid, (uint64_t)(uintptr_t)src + 8, 8);
        CHECK("unaddressed target can prime the lookup cache", mtl_addr_known(queued, 1));
        CHECK("an all-ones word cannot admit an unrelated cached pool", !DISCOVERED(queued));
        mtl_sub_update(&queued, (uint64_t)(uintptr_t)src + 8, 8);
        CHECK("a queued inline pointer update is discovered", DISCOVERED(queued));
        // Source lies outside registered memory, or crosses its end: no CPU dereference
        S.ssbo[0][0].addr = 1; gmem_discover(sh, 0);
        S.ssbo[0][0].addr = (uint64_t)(uintptr_t)src + 4 * MB - 12;
        CHECK("invalid sources leave the table intact", DISCOVERED(ptr));
        {   // DM_NVN_GPTR_MEMO: a pointer into a range found before at the same pool generation is not looked up again, and what is addressed is the same on and off
            uint8_t *src2 = src + 4096;   // not the word the queued inline update above covers
            S.ssbo[0][0] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)src2, .size = 16};
            uint8_t *mm = mmap(NULL, 8 * MB, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (mm == MAP_FAILED) abort();
            uint8_t *m1 = mm, *m2 = mm + 4 * MB; uint64_t p1 = (uint64_t)(uintptr_t)m1 + 0x40, p2 = (uint64_t)(uintptr_t)m2 + 0x80;
            mtl_pool_add(m1, 4 * MB);
            g_gptr_memo_on = 1; uint64_t k0 = g_gptr_memo; memcpy(src2 + 8, &p1, 8);
            CHECK("memo on: a pointer into a pool not addressed yet is discovered", DISCOVERED((uint64_t)(uintptr_t)m1));
            gmem_discover(sh, 0);   // the generation its own addition moved: looked up once more, then kept
            uint64_t k1 = g_gptr_memo; int n0 = g_naddr; uint64_t g0 = atomic_load(&g_pool_gen);
            for (int i = 0; i < 8; i++) { uint64_t q = p1 + 0x1000u * (unsigned)i; memcpy(src2 + 8, &q, 8); gmem_discover(sh, 0); }
            CHECK("memo on: pointers into the same range are answered by the memo, nothing changes", g_gptr_memo == k1 + 8 && g_naddr == n0 && atomic_load(&g_pool_gen) == g0 && k1 >= k0);
            mtl_pool_add(m2, 4 * MB);   // a pool comes: the generation moves, every kept range is looked up again
            uint64_t k2 = g_gptr_memo; memcpy(src2 + 8, &p1, 8); gmem_discover(sh, 0);
            CHECK("memo on: a pool added drops the kept ranges", g_gptr_memo == k2);
            memcpy(src2 + 8, &p2, 8);
            CHECK("memo on: a pointer into the new pool is discovered", DISCOVERED((uint64_t)(uintptr_t)m2));
            // a pool taken out and another made over part of its range: a pointer into the old range past the new pool addresses nothing new; one into the new pool is found
            mtl_pool_del(m1); mtl_pool_add(m1, 1 * MB); int n1 = g_naddr; uint64_t past = (uint64_t)(uintptr_t)m1 + 2 * MB;
            uint64_t k3 = g_gptr_memo, a3 = g_gptr_added; memcpy(src2 + 8, &past, 8); gmem_discover(sh, 0);
            CHECK("memo on: a pointer past a smaller pool made over a removed one is looked up and reaches no pool", g_gptr_memo == k3 && g_gptr_added == a3 && g_naddr == n1);
            // off: the same sequence of words looks every one up and leaves the same addressed ranges
            g_gptr_memo_on = 0; uint64_t k4 = g_gptr_memo; int n2 = g_naddr;
            for (int i = 0; i < 8; i++) { uint64_t q = p2 + 0x1000u * (unsigned)i; memcpy(src2 + 8, &q, 8); gmem_discover(sh, 0); }
            CHECK("memo off: no word is answered by the memo, the addressed ranges stand", g_gptr_memo == k4 && g_naddr == n2);
            g_gptr_memo_on = 1;
            for (int i = 0; i < 8; i++) { uint64_t q = p2 + 0x1000u * (unsigned)i; memcpy(src2 + 8, &q, 8); gmem_discover(sh, 0); }
            CHECK("memo on again: the same words leave the same addressed ranges", g_naddr == n2 && g_gptr_memo > k4);
        }
        #undef DISCOVERED
        CHECK("pointer update submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
        memset(&S.ssbo[0][0], 0, sizeof S.ssbo[0][0]);
    }
    {   // each entry's span (word 7, upstream 736a2ecbb): its length when the range lies in one 4 GiB window, else 0
        const uint8_t *t = (const uint8_t *)gmem_map_at(1).contents; int ok = 1, seen = 0;
        for (unsigned k = 1; k < DMSH_GMEM_MAP_ENTRIES; k++) { uint64_t e[2]; uint32_t span; memcpy(e, t + (size_t)k * DMSH_GMEM_MAP_ENTRY, sizeof e); memcpy(&span, t + (size_t)k * DMSH_GMEM_MAP_ENTRY + 28, sizeof span);
            if (e[0] == ~0ull) break;
            uint32_t want = e[1] - e[0] <= UINT32_MAX && (e[0] >> 32) == ((e[1] - 1) >> 32) ? (uint32_t)(e[1] - e[0]) : 0; ok &= span == want; seen++; }
        CHECK("every pool table entry carries its span (0 across a 4 GiB boundary)", ok && seen > 0);
    }
    printf("t_gmem_words: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
