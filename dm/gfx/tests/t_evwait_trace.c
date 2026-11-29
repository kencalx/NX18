// The replay's timed-out event polls traced (DM_NVN_EVWAIT_TRACE; ../nvn/nvn_queue.inc nq_evt_*): three events made through the API in one pool (nq_evt_register names each word's
// pool and offset), one written by nvnEventSignal (a CPU publish), one by a GPU signal (nvn_event_publish_gpu), one never published (a plain store); two queues parked on the first and
// the third the way nq_worker parks them (an NQ_EVENT node waiting at its job's head), and the 1 ms polls' timeouts counted as nq_worker counts them (nq_evt_timeout). Checked: the line's
// text names the words that timed out most first, each with its pool and offset, queue, the value waited for and the word's now, its rate a frame and who published it; a second line
// has nothing to say; with the switch off nothing is counted
#include "../nvn/hle_nvn.c"
#include <time.h>
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static int checks, failed;
#define CHECK(name, ok) do { int pass_ = !!(ok); checks++; failed += !pass_; printf("%s: %s\n", name, pass_ ? "PASS" : "FAIL"); } while (0)
#define P(name) ((NVNT_##name)proc(#name))
static PFNNVNDEVICEGETPROCADDRESSPROC gpa; static NVNdevice dev;
static void *proc(const char *n) { void *p = (void *)gpa(&dev, n); if (!p) { printf("address lookup failed %s\n", n); exit(1); } return p; }
static uint8_t g_mem[0x10000] __attribute__((aligned(4096)));

// A queue parked on an event word, as nq_worker leaves one: its first job's first node an NQ_EVENT wait, waiting, on that word
static nq_queue *park(uint64_t serial, volatile uint32_t *word, unsigned mode, uint32_t value) {
    nq_queue *q = calloc(1, sizeof *q); nq_job *j = calloc(1, sizeof *j); nq_node *n = calloc(1, sizeof *n);
    n->kind = NQ_EVENT; n->waiting = 1; n->event = word; n->mode = mode; n->value = value; j->first = j->last = n; q->serial = serial; q->first = q->last = j;
    pthread_mutex_lock(&nq_mu); q->next = nq_queues; nq_queues = q; pthread_mutex_unlock(&nq_mu);
    return q;
}
static void unpark(nq_queue *q) {
    pthread_mutex_lock(&nq_mu); nq_queue **l = &nq_queues; while (*l && *l != q) l = &(*l)->next; if (*l) *l = q->next; pthread_mutex_unlock(&nq_mu);
    free(q->first->first); free(q->first); free(q);
}
static void timeouts(int k) { for (int i = 0; i < k; i++) { pthread_mutex_lock(&nq_mu); if (nq_evt_set()) nq_evt_timeout(); pthread_mutex_unlock(&nq_mu); } }   // as nq_worker's hook

int main(void) {
    setenv("DM_NVN_EVWAIT_TRACE", "1", 1);
    PFNNVNBOOTSTRAPLOADERPROC boot = (PFNNVNBOOTSTRAPLOADERPROC)h_nvnBootstrapLoader;
    gpa = (PFNNVNDEVICEGETPROCADDRESSPROC)boot("nvnDeviceGetProcAddress");
    NVNdeviceBuilder db; P(nvnDeviceBuilderSetDefaults)(&db); P(nvnDeviceBuilderSetFlags)(&db, 0); P(nvnDeviceInitialize)(&dev, &db);
    NVNmemoryPoolBuilder pb; P(nvnMemoryPoolBuilderSetDefaults)(&pb); P(nvnMemoryPoolBuilderSetStorage)(&pb, g_mem, sizeof g_mem); NVNmemoryPool pool; P(nvnMemoryPoolInitialize)(&pool, &pb);
    NVNevent ev[3]; static const int64_t off[3] = {0x40, 0x80, 0xc0};
    for (int i = 0; i < 3; i++) { NVNeventBuilder eb; P(nvnEventBuilderSetDefaults)(&eb); P(nvnEventBuilderSetStorage)(&eb, &pool, off[i]); P(nvnEventInitialize)(&ev[i], &eb); }
    volatile uint32_t *w0 = ((ev_t *)&ev[0])->val, *w2 = ((ev_t *)&ev[2])->val;
    CHECK("the switch is read when the first event is made", nq_evt_set());

    nq_queue *q5 = park(5, w0, 0, 1), *q6 = park(6, w2, 1, 2);
    P(nvnEventSignal)(&ev[0], NVN_EVENT_SIGNAL_MODE_WRITE, 0);   // the CPU writes 0: not what queue 5 waits for
    nvn_event_publish_gpu(((ev_t *)&ev[1])->val, NVN_EVENT_SIGNAL_MODE_WRITE, 5, 1);   // a GPU signal of the second, which nobody waits on
    *w2 = 1;   // a plain store into the pool: published by nobody
    timeouts(30); unpark(q5); timeouts(10);
    char t[1400]; size_t n = nq_evt_text(t, sizeof t, 10);
    printf("  line: %s\n", t);
    char a[128], b[128]; snprintf(a, sizeof a, "pool %p+0xc0 (of 0x10000 bytes) on queue 6 waits for >= 0x2, now 0x1, 4.0 a frame", (void *)g_mem);
    snprintf(b, sizeof b, "pool %p+0x40 (of 0x10000 bytes) on queue 5 waits for == 0x1, now 0, 3.0 a frame", (void *)g_mem);
    CHECK("7.0 timed-out polls a frame on 2 words", n && !strncmp(t, "7.0 timed-out 1 ms polls a frame on 2 words: ", 45));
    CHECK("the word that timed out most first, with its pool and offset, queue, value waited for, value now and rate", strstr(t, a) && strstr(t, b) && strstr(t, a) < strstr(t, b));
    CHECK("a word nothing published: never (a plain store, or a GPU memory write)", strstr(t, "now 0x1, 4.0 a frame, no GPU write queued; published by the CPU 0, the GPU 0 (never: a plain store"));
    CHECK("a word nvnEventSignal wrote: the CPU's", strstr(t, "published by the CPU 1, the GPU 0 (last: nvnEventSignal)"));
    CHECK("the word a GPU signal wrote is not among them (nobody waited on it)", !strstr(t, "+0x80"));
    { pthread_mutex_lock(&nq_mu); const nq_evt_word *e = nq_evt_word_of(((ev_t *)&ev[1])->val, 0); int ok = e && e->gpu == 1 && e->last == 2 && e->off == 0x80; pthread_mutex_unlock(&nq_mu); CHECK("  its GPU publish is counted", ok); }
    CHECK("the next line has nothing to say", nq_evt_text(t, sizeof t, 10) == 0);

    atomic_store(&nq_evt, 0);   // off: the hooks count nothing
    P(nvnEventSignal)(&ev[0], NVN_EVENT_SIGNAL_MODE_WRITE, 1); timeouts(5);
    atomic_store(&nq_evt, 1);
    { pthread_mutex_lock(&nq_mu); const nq_evt_word *e = nq_evt_word_of(w0, 0); int ok = e && e->cpu == 1; pthread_mutex_unlock(&nq_mu); CHECK("off: a publish is not counted", ok); }
    CHECK("off: a timeout is not counted", nq_evt_text(t, sizeof t, 10) == 0);
    unpark(q6);
    printf("%d checks, %d failed\n", checks, failed);
    return failed != 0;
}
