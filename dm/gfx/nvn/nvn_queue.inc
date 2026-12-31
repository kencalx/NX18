#include "nvn_capture.h"
#include "nvn_hmap.h"
#include "../../host/dm_line.h"
#include "../../host/dm_gov.h"
#include <os/lock.h>

void *objc_autoreleasePoolPush(void);
void objc_autoreleasePoolPop(void *);
void dm_vi_frame_ticket(uint64_t frame, uint64_t ticket);   // hle_vi.c: a frame's present is in the present queue with this ticket (the layer's frame history)

// Ready continuations of NVN queues share the renderer's one ordered Metal queue.
// An unresolved wait parks its queue, never the submitting CPU or another queue.
typedef struct nq_receipt { unsigned refs, published, fenced; uint64_t fence, present, copy; struct nq_receipt *spare_next; } nq_receipt;   // present, copy: a present's display ticket and its snapshot copy (mtl_present); spare_next: the free list (nq_pooled)
typedef struct nq_node {
    struct nq_node *next;
    uint8_t *bytes; size_t length, capacity;
    unsigned kind, mode, closed, waiting; volatile uint32_t *event; uint32_t value;   // event, mode, value: an NQ_EVENT node's wait
    struct nq_signal { volatile uint32_t *word; unsigned mode; uint32_t value; } *signals; unsigned nsignals, signals_cap;   // an NQ_COMMANDS node's GPU event signals in recorded order, issued at its completion (nq_event_issued)
    struct nq_signal signal0; uint64_t signal_set;   // signal0: the first signal, so a node of one signal (split mode) allocates no array (nq_pooled); signal_set: this node's mark in nq_signal_words (nq_signal_on)
    uint64_t wait_fence, event_predecessor, wait_since; unsigned wait_kind, wait_said, wait_present; const sync_t *sync_source; nq_receipt *receipt, *next_receipt;   // wait_since, wait_said: a wait that holds the queue past 5 s is logged once
    // wait_present, next_receipt: a wait on a deferred acquire's sync (fenced 4, nq_snapshot_sync): receipt is the image's own last present, whose texture comes back first, next_receipt the present after it
    tex_t texture; double period; int crop[4];
    uint8_t has_dispatch;   // 1 if this NQ_COMMANDS node contains at least one OP_DISPATCH (skips csh_dispatch_ahead scan on dispatch-free batches)
    uint8_t has_ind_draw;   // 1 if this NQ_COMMANDS node contains an indirect draw or OP_MULTI_DRAW (skips mdx_prescan on direct-only batches)
    uint8_t op_flags;       // NQ_F_HAS_CLEAR | NQ_F_HAS_COPY_OR_TEX_MOD (populated during unlocked nq_flatten)
    uint8_t hold;           // present_itv(o) for NQ_PRESENT (recorded into g_hold_ring by physical ticket once mtl_present assigns it)
} nq_node;
enum { NQ_F_HAS_CLEAR = 1u, NQ_F_HAS_COPY_OR_TEX_MOD = 2u };
static inline uint8_t nq_op_flags(uint32_t op) {
    switch (op) {
        case OP_CLEAR_COLOR:
        case OP_CLEAR_DS:
            return NQ_F_HAS_CLEAR;
        case OP_CLEAR_TEX:
            return NQ_F_HAS_CLEAR | NQ_F_HAS_COPY_OR_TEX_MOD;
        case OP_COPY_B2T:
        case OP_COPY_T2B:
        case OP_COPY_T2T:
        case OP_COPY_B2B:
        case OP_CLEAR_BUF:
        case OP_DRAW_TEX:
        case OP_DLSS:
            return NQ_F_HAS_COPY_OR_TEX_MOD;
        default:
            return 0;
    }
}
#ifndef NVN_MTL_HAS_MDX_HINT
void mtl_exec_set_mdx_hint(int may_have_mdx);
__attribute__((weak)) void mtl_exec_set_mdx_hint(int may_have_mdx) { (void)may_have_mdx; }
#endif
#ifndef NVN_MTL_HAS_COALESCE_GUARD
int mtl_sub_can_coalesce(int has_write);
void mtl_sub_coalesce_step(void);
__attribute__((weak)) int mtl_sub_can_coalesce(int has_write) { (void)has_write; return 1; }
__attribute__((weak)) void mtl_sub_coalesce_step(void) {}
#endif
static inline int nq_op_has_ind_draw(const uint8_t *p, op_hdr h) {
    if (__builtin_expect(h.op == OP_DRAW, 0)) {
        if (h.size >= 8 + offsetof(p_draw, ind) + 8) {
            uint64_t ind = 0; memcpy(&ind, p + 8 + offsetof(p_draw, ind), 8);
            if (ind) return 1;
        }
        if (h.size >= 8 + offsetof(p_draw, mdi_cnt) + 8) {
            uint64_t mc = 0; memcpy(&mc, p + 8 + offsetof(p_draw, mdi_cnt), 8);
            if (mc) return 1;
        }
        return 0;
    }
    if (__builtin_expect(h.op == OP_DRAW_IDX, 0)) {
        if (h.size >= 8 + offsetof(p_draw_idx, ind) + 8) {
            uint64_t ind = 0; memcpy(&ind, p + 8 + offsetof(p_draw_idx, ind), 8);
            if (ind) return 1;
        }
        if (h.size >= 8 + offsetof(p_draw_idx, mdi_cnt) + 8) {
            uint64_t mc = 0; memcpy(&mc, p + 8 + offsetof(p_draw_idx, mdi_cnt), 8);
            if (mc) return 1;
        }
        return 0;
    }
    return h.op == OP_MULTI_DRAW || h.op == OP_CALL || h.op == OP_JUMP;
}
typedef struct nq_owned { struct nq_owned *next; unsigned kind; uint64_t data[]; } nq_owned;
typedef struct nq_job { struct nq_job *next; nq_node *first, *last; nq_receipt *receipt; nq_owned *owned; nvn_hmap objects; uint64_t last_prog_src; nq_owned *last_prog_owned; uint64_t frame, submitted, written, seq; } nq_job;   // seq: its place in enqueue order (nq_enqueue)   // submitted: guest ns of its nvnQueueSubmitCommands (mtl_sub_ready); written: the dirty-page clock then (mtl_sub_cpu_limit)
DM_LINE(os_unfair_lock, nq_job_pool_lk, OS_UNFAIR_LOCK_INIT);
#define nq_job_pool_lk (nq_job_pool_lk_line_.nq_job_pool_lk)
enum { NQ_JOB_POOL_MAX = 32 };
static nq_job *nq_job_pool[NQ_JOB_POOL_MAX];
static unsigned nq_job_npool;
static nq_job *nq_job_alloc(void) {
    nq_job *j = NULL;
    os_unfair_lock_lock(&nq_job_pool_lk);
    if (nq_job_npool) j = nq_job_pool[--nq_job_npool];
    os_unfair_lock_unlock(&nq_job_pool_lk);
    if (j) return j;
    j = calloc(1, sizeof *j);
    if (!j) die("queue job allocation failed");
    return j;
}
static inline int nq_gov_slope_shed_needed(void) {
    if (dm_gov_rec_free_cap(64) <= 16) return 1;
    uint32_t avail_mb = dm_gov_avail_mb();
    int32_t fp_slope_mb = dm_gov_fp_slope_mb();
    return avail_mb > 0u && avail_mb < 2400u && fp_slope_mb >= 20;
}
static void nq_job_pool_shed_slack(void) {
    nq_job *drop[NQ_JOB_POOL_MAX];
    unsigned ndrop = 0;
    os_unfair_lock_lock(&nq_job_pool_lk);
    while (nq_job_npool) drop[ndrop++] = nq_job_pool[--nq_job_npool];
    os_unfair_lock_unlock(&nq_job_pool_lk);
    for (unsigned i = 0; i < ndrop; i++) {
        free(drop[i]->objects.keys);
        free(drop[i]->objects.vals);
        free(drop[i]);
    }
}
static void nq_job_recycle(nq_job *j) {
    if (!j) return;
    if (nq_gov_slope_shed_needed()) {
        free(j->objects.keys);
        free(j->objects.vals);
        free(j);
        nq_job_pool_shed_slack();
        return;
    }
    nvn_hmap kept = {0};
    if (j->objects.cap > 0 && j->objects.cap <= 256) {
        nvn_hm_clear(&j->objects, NULL);
        kept = j->objects;
    } else {
        free(j->objects.keys);
        free(j->objects.vals);
    }
    memset(j, 0, sizeof *j);
    j->objects = kept;
    os_unfair_lock_lock(&nq_job_pool_lk);
    if (nq_job_npool < NQ_JOB_POOL_MAX) {
        nq_job_pool[nq_job_npool++] = j;
        j = NULL;
    }
    os_unfair_lock_unlock(&nq_job_pool_lk);
    if (j) {
        free(j->objects.keys);
        free(j->objects.vals);
        free(j);
    }
}
static void nq_job_free(nq_job *j) {
    for(nq_owned *o=j->owned,*next;o;o=next) { next=o->next; if(o->kind==CAP_K_PROG) mtl_prog_unpin((prog_t *)o->data); else if(o->kind==CAP_K_TEX) mtl_tex_unpin(((tex_t *)o->data)->serial); free(o); }
    nq_job_recycle(j);
}
static __thread uint64_t nq_pf_seen[256];
static int nq_snapshot_address(void *ctx,uint64_t *field,uint64_t len,int writable) { (void)ctx;(void)field;(void)len;(void)writable;return 1; }
static int nq_snapshot_object(void *ctx,int kind,uint64_t *field,uint8_t *payload,uint32_t size) {
    (void)payload;(void)size; nq_job *j=ctx; if(!*field || (kind!=CAP_K_PROG && kind!=CAP_K_TEX)) return 1;
    uint64_t src=*field;
    if(kind==CAP_K_PROG && src==j->last_prog_src && j->last_prog_owned) { *field=(uintptr_t)j->last_prog_owned->data; return 1; }
    uint64_t key[2]={src,(unsigned)kind}; nq_owned *o=nvn_hm_get(&j->objects,key);
    if(!o) {
        size_t bytes=kind==CAP_K_PROG?sizeof(prog_t):sizeof(tex_t); o=malloc(sizeof *o+bytes); if(!o) die("queue descriptor allocation failed");
        o->kind=(unsigned)kind; o->next=j->owned; j->owned=o;
        if(kind==CAP_K_PROG) {
            prog_t *pg=(prog_t *)o->data;
            mtl_prog_snapshot(pg,(const prog_t *)(uintptr_t)src);
            if(pg->nstage > 0 && pg->serial && nq_pf_seen[pg->serial & 255u] != pg->serial) {
                nq_pf_seen[pg->serial & 255u] = pg->serial;
                mtl_prog_prefetch(pg);
            }
        }
        else { memcpy(o->data,(const void *)(uintptr_t)src,bytes); mtl_tex_pin(((tex_t *)o->data)->serial); }
        nvn_hm_put(&j->objects,key,o);
    }
    if(kind==CAP_K_PROG) { j->last_prog_src=src; j->last_prog_owned=o; }
    *field=(uintptr_t)o->data;return 1;
}
static const cap_ops nq_snapshot_ops={nq_snapshot_address,nq_snapshot_object};
typedef struct nq_queue {
    struct nq_queue *next; uint64_t serial, physical, present, copy, wait_passed, wait_written; int origin;   // wait_passed: guest ns a wait it held for passed (mtl_sub_ready); wait_written: the dirty-page clock when its last wait was passed (mtl_sub_cpu_limit)
    nq_job *first, *last; nq_receipt *tail;
} nq_queue;
DM_LINE(pthread_mutex_t, nq_mu, PTHREAD_MUTEX_INITIALIZER);
#define nq_mu (nq_mu_line_.nq_mu)
static pthread_cond_t nq_cv = PTHREAD_COND_INITIALIZER;
static int nq_waiters;   // under nq_mu: count of threads sleeping on nq_cv (skips uncontended broadcast syscalls)
static inline void nq_wake(void) { if(nq_waiters>0) pthread_cond_broadcast(&nq_cv); }
#ifndef NX_MTL_SUB_DEPTH_DEFINED
__attribute__((weak)) void mtl_sub_depth_set(int d) { (void)d; }
#endif
static pthread_once_t nq_once = PTHREAD_ONCE_INIT;
static nq_queue *nq_queues;
static int nq_test_held;   // nvn_queue_test_hold: replay takes no queued work while set (unit tests only)
static _Atomic uint64_t nq_event_polls;   // the replay's timed-out polls for a mapped event word (the threads line, power_line): one host wakeup each
static uint64_t nq_event_pub_gen;   // under nq_mu: incremented on every nq_event_publish
static uint64_t nq_doorbell_gen, nq_gpu_done_seen;   // under nq_mu: race-free writer doorbell generation and latest observed GPU completed fence
DM_LINE(_Atomic uint64_t, nq_stat_wake_sig, 0);
#define nq_stat_wake_sig (nq_stat_wake_sig_line_.nq_stat_wake_sig)
DM_LINE(_Atomic uint64_t, nq_stat_wake_recheck, 0);
#define nq_stat_wake_recheck (nq_stat_wake_recheck_line_.nq_stat_wake_recheck)
DM_LINE_ARR(_Atomic uint64_t, nq_stat_wake_poll, [4]);
#define nq_stat_wake_poll (nq_stat_wake_poll_line_.nq_stat_wake_poll)
DM_LINE(_Atomic uint64_t, nq_stat_wake_empty, 0);
#define nq_stat_wake_empty (nq_stat_wake_empty_line_.nq_stat_wake_empty)
DM_LINE_ARR(_Atomic uint64_t, nq_stat_idle_reset, [3]);
#define nq_stat_idle_reset (nq_stat_idle_reset_line_.nq_stat_idle_reset)
typedef struct { uint64_t sig, recheck, poll[4], empty, idle_reset[3]; } nvn_queue_wake_stats;
void nvn_queue_wake_stats_read(nvn_queue_wake_stats *out) {
    if(!out) return;
    out->sig=atomic_load_explicit(&nq_stat_wake_sig,memory_order_relaxed);
    out->recheck=atomic_load_explicit(&nq_stat_wake_recheck,memory_order_relaxed);
    for(int i=0;i<4;i++) out->poll[i]=atomic_load_explicit(&nq_stat_wake_poll[i],memory_order_relaxed);
    out->empty=atomic_load_explicit(&nq_stat_wake_empty,memory_order_relaxed);
    for(int i=0;i<3;i++) out->idle_reset[i]=atomic_load_explicit(&nq_stat_idle_reset[i],memory_order_relaxed);
}
static inline unsigned nq_poll_tier(long poll_ns) {
    if(poll_ns<=1000000L) return 0u;
    if(poll_ns<=5000000L) return 1u;
    if(poll_ns<=16000000L) return 2u;
    return 3u;
}
enum { NQ_RAW_MAX=16 };
static const volatile uint32_t *nq_raw_words[NQ_RAW_MAX];   // under nq_mu: event words observed updated via raw CPU stores without nq_event_publish
static unsigned nq_raw_n, nq_raw_next;
static int nq_raw_is_known(const volatile uint32_t *w) {
    for(unsigned i=0;i<nq_raw_n;i++) if(nq_raw_words[i]==w) return 1;
    return 0;
}
static void nq_raw_learn(const volatile uint32_t *w) {
    if(!w || nq_raw_is_known(w)) return;
    nq_raw_words[nq_raw_next++ % NQ_RAW_MAX]=w;
    if(nq_raw_n<NQ_RAW_MAX) nq_raw_n++;
}
// DM_NVN_EVWAIT_TRACE (diagnostic, off by default): what the replay's 1 ms polls wait for (docs/reference/frame-rate.md "The replay's 1 ms event polls"). A queue parked on an
// event word with no GPU write of it queued polls every 1 ms until the word holds the value (mapped_event_wait in nq_worker): Ocarina of Time's time out 224-327 times a second.
// The game's nvnEventSignal and the GPU's signals publish the word (nq_event_publish) and wake the replay, so a word that times out is written some other way. With the switch on, each
// timed-out poll counts the words waited on then (by word and queue: nq_evt_timeout), nvnEventInitialize names each word's pool and offset (nq_evt_register), each publish its kind
// (CPU: nvnEventSignal; GPU: a command buffer's signal), and the queue line's frame writes a line of the words that timed out most since the last (nq_evt_text). All under nq_mu
static _Atomic int nq_evt=-1;   // 1 on (DM_NVN_EVWAIT_TRACE set, not 0), read at the first event made; a unit test may set it
static int nq_evt_on(void) {
    if(atomic_load_explicit(&nq_evt,memory_order_relaxed)<0) { const char *e=getenv("DM_NVN_EVWAIT_TRACE"); int v=e && *e && strcmp(e,"0"); atomic_store_explicit(&nq_evt,v,memory_order_relaxed); if(v) LOG("[nvn] DM_NVN_EVWAIT_TRACE: the replay's timed-out 1 ms event polls are counted by word, its pool and offset, the queue and who last wrote it (a line every 300 frames)"); }
    return atomic_load_explicit(&nq_evt,memory_order_relaxed);
}
static inline int nq_evt_set(void) { return atomic_load_explicit(&nq_evt,memory_order_relaxed)>0; }   // the hooks: on, and no getenv
enum { NQ_EVT_WORDS=4096, NQ_EVT_WAITS=64 };
typedef struct { volatile uint32_t *word; const void *pool; uint64_t pool_size; int64_t off; uint64_t cpu, gpu; int last; } nq_evt_word;   // last: 0 no publish seen, 1 CPU, 2 GPU
typedef struct { volatile uint32_t *word; uint64_t queue, n, seen; uint32_t want; unsigned mode; } nq_evt_wait;   // n: timed-out polls while this queue waited on this word; seen: n at the last line
static nq_evt_word nq_evt_words[NQ_EVT_WORDS]; static unsigned nq_evt_nwords;
static nq_evt_wait nq_evt_waits[NQ_EVT_WAITS]; static unsigned nq_evt_nwaits; static uint64_t nq_evt_lost;   // lost: timeouts of waits past the table
static nq_evt_word *nq_evt_word_of(volatile uint32_t *w,int add) {   // under nq_mu; NULL when absent (add 0) or the table is full
    unsigned k=(unsigned)(((uintptr_t)w>>2)*0x9e3779b1u)&(NQ_EVT_WORDS-1);
    for(unsigned i=0;i<NQ_EVT_WORDS;i++,k=(k+1)&(NQ_EVT_WORDS-1)) {
        if(nq_evt_words[k].word==w) return &nq_evt_words[k];
        if(!nq_evt_words[k].word) { if(!add || nq_evt_nwords>=NQ_EVT_WORDS*3/4) return NULL; nq_evt_nwords++; nq_evt_words[k].word=w; return &nq_evt_words[k]; }
    }
    return NULL;
}
// nvnEventInitialize (hle_nvn.c): word is the event's, at off in the pool whose storage is pool (size bytes)
static void nq_evt_register(volatile uint32_t *word,const void *pool,uint64_t size,int64_t off) {
    if(nq_evt_on()<=0) return;
    pthread_mutex_lock(&nq_mu); nq_evt_word *e=nq_evt_word_of(word,1); if(e) { e->pool=pool; e->pool_size=size; e->off=off; } pthread_mutex_unlock(&nq_mu);
}
static void nq_evt_publish(volatile uint32_t *word,uint64_t gpu_fence) {   // under nq_mu
    nq_evt_word *e=nq_evt_word_of(word,1); if(!e) return;
    if(gpu_fence) { e->gpu++; e->last=2; } else { e->cpu++; e->last=1; }
}
static void nq_evt_timeout(void);   // after the queues (nq_queue): every queue parked on a word, counted
// The last GPU write of each event word not yet landed: its submission's fence, and for a WRITE signal the value it leaves (exact). A wait the queued value satisfies needs no
// completion: its continuation is encoded after the writer's on the one ordered Metal queue, as the next submission of one NVN queue is, and memory the writer's completion lands
// on the CPU (reports, render-target readbacks) is that same in-flight case. An ADD's result depends on the writes landing before it, so such a wait still waits for them
// The entries are found by word in a hash map (nq_event_words) and kept in a list in fence order, oldest first, so nvn_queue_gpu_progress takes the landed ones off its head. Each signal used to
// walk a list of every word written and not yet landed, under nq_mu on the replay thread: on an M4 Max 0.26 ms a frame for NieR:Automata's 850 signals on the same words each frame (0.003 ms
// now), 1.8 ms with 850 fresh words and three frames in flight, and 21 ms with 2,000 (0.03 ms now). Entries taken off go to a free list (NQ_EVENT_SPARES) instead of free. DM_NVN_EVENT_MAP=0
// keeps the walked list, newest first, one calloc and one free per entry.
// Both give the same answers: one entry per word, holding its last write, removed once that write's fence has completed (all of them with a fence at or below the completed one)
typedef struct nq_event_write { struct nq_event_write *next, *prev; volatile uint32_t *word; uint64_t fence; uint32_t value; int exact; } nq_event_write;
static nq_event_write *nq_event_writes, *nq_event_newest;   // map: in fence order from the oldest, nq_event_newest the last; list (DM_NVN_EVENT_MAP=0): newest first, singly linked
static nvn_hmap nq_event_words;   // word pointer (8-byte key) -> its nq_event_write (map only)
static nq_event_write *nq_event_spare; static unsigned nq_event_nspare;
enum { NQ_EVENT_SPARES=4096 };
static _Atomic int nq_event_map=-1;   // 1 map, 0 list (a unit test may set it directly while nothing is recorded)
static _Atomic uint64_t nq_stat_event_writes, nq_stat_event_ns; static unsigned nq_stat_event_peak;   // the queue line: writes recorded, time in this bookkeeping on the replay thread and in GPU progress, most words in flight
static unsigned nq_event_nlist;   // entries in the list when the map is off (DM_NVN_EVENT_MAP=0), so the queue line counts the words in flight with either; the map keeps its own count (nq_event_words.n)
static int nq_event_map_on(void) {
    int v=atomic_load_explicit(&nq_event_map,memory_order_relaxed);
    if(v<0) { const char *e=getenv("DM_NVN_EVENT_MAP"); v=!(e && !strcmp(e,"0")); if(!v) LOG("[nvn] GPU event writes kept in a list and a node's signals scanned (DM_NVN_EVENT_MAP=0)"); atomic_store_explicit(&nq_event_map,v,memory_order_relaxed); }
    return v;
}
static int nq_event_mapped(void) {   // under nq_mu
    int on=nq_event_map_on(); if(on && !nq_event_words.klen) nvn_hm_init(&nq_event_words,8);
    return on;
}
static unsigned nq_event_inflight(void) { return nq_event_mapped()?nq_event_words.n:nq_event_nlist; }   // under nq_mu: the event words with a write not yet landed
static nq_event_write *nq_event_write_of(volatile uint32_t *word) {
    if(nq_event_mapped()) return nvn_hm_get(&nq_event_words,&word);
    nq_event_write *w=nq_event_writes; while(w && w->word!=word) w=w->next; return w;
}
static uint64_t nq_event_pending(volatile uint32_t *word) { nq_event_write *w=nq_event_write_of(word); return w?w->fence:0; }
static void nq_event_unlink(nq_event_write *w) {   // map only
    if(w->prev) w->prev->next=w->next; else nq_event_writes=w->next;
    if(w->next) w->next->prev=w->prev; else nq_event_newest=w->prev;
    w->next=w->prev=NULL;
}
// Fences come from one ordered Metal queue in issue order, so an entry nearly always goes last; an older fence (a unit test) goes to its place, so the list stays in fence order
static void nq_event_place(nq_event_write *w) {   // map only
    nq_event_write *after=nq_event_newest;
    if(after && after->fence>w->fence) { if(nq_event_writes->fence>=w->fence) after=NULL; else while(after->fence>w->fence) after=after->prev; }
    w->prev=after; w->next=after?after->next:nq_event_writes;
    if(w->next) w->next->prev=w; else nq_event_newest=w;
    if(after) after->next=w; else nq_event_writes=w;
}
static void nq_event_issued(volatile uint32_t *word,uint64_t fence,unsigned mode,uint32_t value) {
    atomic_fetch_add_explicit(&nq_stat_event_writes,1,memory_order_relaxed);
    if(!nq_event_mapped()) {
        nq_event_write *w=nq_event_write_of(word);
        if(!w) { w=calloc(1,sizeof *w); if(!w) die("event ordering allocation failed"); w->word=word; w->next=nq_event_writes; nq_event_writes=w; if(++nq_event_nlist>nq_stat_event_peak) nq_stat_event_peak=nq_event_nlist; }
        w->fence=fence; w->value=value; w->exact=mode==0; return;
    }
    nq_event_write *w=nvn_hm_get(&nq_event_words,&word);
    if(w) nq_event_unlink(w);
    else {
        if(nq_event_spare) { w=nq_event_spare; nq_event_spare=w->next; nq_event_nspare--; memset(w,0,sizeof *w); }
        else if(!(w=calloc(1,sizeof *w))) die("event ordering allocation failed");
        w->word=word; nvn_hm_put(&nq_event_words,&word,w);
        if(nq_event_words.n>nq_stat_event_peak) nq_stat_event_peak=nq_event_words.n;
    }
    w->fence=fence; w->value=value; w->exact=mode==0; nq_event_place(w);
}
static void nq_event_landed(uint64_t done) {   // under nq_mu: forget the writes whose fence has completed
    if(!nq_event_mapped()) {
        nq_event_write **p=&nq_event_writes;
        while(*p) { nq_event_write *w=*p; if(w->fence<=done) { *p=w->next; free(w); nq_event_nlist--; } else p=&w->next; }
        return;
    }
    while(nq_event_writes && nq_event_writes->fence<=done) {
        nq_event_write *w=nq_event_writes; nq_event_unlink(w); nvn_hm_del(&nq_event_words,&w->word);
        if(nq_event_nspare<NQ_EVENT_SPARES) { w->next=nq_event_spare; nq_event_spare=w; nq_event_nspare++; } else free(w);
    }
}

enum { NQ_COMMANDS, NQ_EVENT, NQ_SYNC, NQ_FENCE, NQ_PRESENT };
// Free lists of nodes and receipts. In split mode (signal_events split / DM_NVN_SIGNAL_EVENTS=split; the default for every game but NieR:Automata until the issue #2112 merge, a fallback
// since), each GPU event signal made a command node, an NQ_FENCE node, that node's receipt and a signals
// array: four allocations on the submitting thread and four frees on the replay thread per signal. A node now keeps its first signal inline (signal0), and nodes and receipts come from these
// lists, at most NQ_POOL_MAX of each kept (a node is 296 bytes, a receipt 32: at most about 330 KB in all). The lists have a lock of their own, taken with no other held after it: nodes and receipts are made under
// g_sub_mu, nq_mu or neither, and given back under nq_mu. A recycled receipt is no more of a hazard to a stale pointer than freed memory malloc hands out again. DM_NVN_NODE_POOL=0 allocates and
// frees each one, with no inline signal, as before. The queue line counts them, with the command nodes that started without a spare command copy (nq_spare_take)
static os_unfair_lock nq_pool_mu=OS_UNFAIR_LOCK_INIT;
enum { NQ_POOL_MAX=1024 };
static nq_node *nq_node_pool; static nq_receipt *nq_receipt_pool; static unsigned nq_node_npool, nq_receipt_npool;
static _Atomic int nq_pool=-1;   // 1 free lists and inline signal, 0 off (a unit test may set it directly)
static _Atomic uint64_t nq_stat_nodes, nq_stat_nodes_pooled, nq_stat_receipts, nq_stat_receipts_pooled, nq_stat_no_spare;
static _Atomic uint64_t nq_stat_bulk_runs, nq_stat_bulk_recs;   // DM_NVN_NQ_BULK: runs copied whole into a node and the records in them (plain and compact), for the queue line
static int nq_pooled(void) {
    int v=atomic_load_explicit(&nq_pool,memory_order_relaxed);
    if(v<0) { const char *e=getenv("DM_NVN_NODE_POOL"); v=!(e && !strcmp(e,"0")); if(!v) LOG("[nvn] queue nodes and receipts allocated one by one (DM_NVN_NODE_POOL=0)"); atomic_store_explicit(&nq_pool,v,memory_order_relaxed); }
    return v;
}
static nq_node *nq_node_new(void) {
    nq_node *n=NULL; atomic_fetch_add_explicit(&nq_stat_nodes,1,memory_order_relaxed);
    if(nq_pooled()) { os_unfair_lock_lock(&nq_pool_mu); if((n=nq_node_pool)) { nq_node_pool=n->next; nq_node_npool--; } os_unfair_lock_unlock(&nq_pool_mu); }
    if(n) { memset(n,0,sizeof *n); atomic_fetch_add_explicit(&nq_stat_nodes_pooled,1,memory_order_relaxed); }
    else if(!(n=calloc(1,sizeof *n))) die("queue continuation allocation failed");
    return n;
}
static void nq_node_free(nq_node *n) {
    if(n->signals!=&n->signal0) free(n->signals);
    free(n->bytes);
    if(nq_pooled()) { os_unfair_lock_lock(&nq_pool_mu); if(nq_node_npool<NQ_POOL_MAX) { n->next=nq_node_pool; nq_node_pool=n; nq_node_npool++; n=NULL; } os_unfair_lock_unlock(&nq_pool_mu); }
    free(n);
}
static nq_receipt *nq_new(void) {
    nq_receipt *r=NULL; atomic_fetch_add_explicit(&nq_stat_receipts,1,memory_order_relaxed);
    if(nq_pooled()) { os_unfair_lock_lock(&nq_pool_mu); if((r=nq_receipt_pool)) { nq_receipt_pool=r->spare_next; nq_receipt_npool--; } os_unfair_lock_unlock(&nq_pool_mu); }
    if(r) { memset(r,0,sizeof *r); atomic_fetch_add_explicit(&nq_stat_receipts_pooled,1,memory_order_relaxed); }
    else if(!(r=calloc(1,sizeof *r))) die("queue receipt allocation failed");
    r->refs=1; return r;
}
static void nq_put(nq_receipt *r) {
    if(!r || --r->refs) return;
    if(nq_pooled()) { os_unfair_lock_lock(&nq_pool_mu); if(nq_receipt_npool<NQ_POOL_MAX) { r->spare_next=nq_receipt_pool; nq_receipt_pool=r; nq_receipt_npool++; r=NULL; } os_unfair_lock_unlock(&nq_pool_mu); }
    free(r);
}
static inline void nq_put_collect(nq_receipt *r,nq_receipt **dead) {
    if(!r || --r->refs) return;
    r->spare_next=*dead; *dead=r;
}
// Return a batch of nodes and zero-ref receipts to the free lists with one nq_pool_mu acquisition (outside nq_mu); overflow and DM_NVN_NODE_POOL=0 are freed without holding locks.
static void nq_batch_release(nq_node **nodes,int nn,nq_receipt *rhead) {
    for(int i=0;i<nn;i++) {
        nq_node *n=nodes[i];
        if(n->signals!=&n->signal0) free(n->signals);
        free(n->bytes);
    }
    if(nq_pooled()) {
        os_unfair_lock_lock(&nq_pool_mu);
        for(int i=0;i<nn && nq_node_npool<NQ_POOL_MAX;i++) {
            nq_node *n=nodes[i]; n->next=nq_node_pool; nq_node_pool=n; nq_node_npool++; nodes[i]=NULL;
        }
        while(rhead && nq_receipt_npool<NQ_POOL_MAX) {
            nq_receipt *next=rhead->spare_next; rhead->spare_next=nq_receipt_pool; nq_receipt_pool=rhead; nq_receipt_npool++; rhead=next;
        }
        os_unfair_lock_unlock(&nq_pool_mu);
    }
    for(int i=0;i<nn;i++) free(nodes[i]);
    while(rhead) { nq_receipt *next=rhead->spare_next; free(rhead); rhead=next; }
}
// What a sync holds goes before it is set again (nq_mu held): its receipt (fenced 3), or its reference to a deferred acquire (fenced 4, hle_nvn.c acq_defer_t), whose last reference gives
// back the receipts the acquire still held
static void nq_sync_drop(sync_t *s) {
    if(s->fenced==3) nq_put((nq_receipt *)(uintptr_t)s->fence);
    else if(s->fenced==4) { uint64_t tk,nx; acq_defer_unref_take((acq_defer_t *)(uintptr_t)s->fence,&tk,&nx); nq_put((nq_receipt *)(uintptr_t)tk); nq_put((nq_receipt *)(uintptr_t)nx); }
}
static void nq_set_sync(sync_t *s,nq_receipt *r) {
    unsigned old_fenced=s->fenced; uint64_t old_fence=s->fence;
    r->refs++;
    s->fence=(uintptr_t)r;
    atomic_thread_fence(memory_order_release);
    s->fenced=3;
    if(old_fenced==3) nq_put((nq_receipt *)(uintptr_t)old_fence);
    else if(old_fenced==4) { uint64_t tk,nx; acq_defer_unref_take((acq_defer_t *)(uintptr_t)old_fence,&tk,&nx); nq_put((nq_receipt *)(uintptr_t)tk); nq_put((nq_receipt *)(uintptr_t)nx); }
}
void nvn_sync_release(sync_t *s) { pthread_mutex_lock(&nq_mu); nq_sync_drop(s); s->fenced=0; s->fence=0; pthread_mutex_unlock(&nq_mu); }
void nvn_sync_record(sync_t *s) {
    pthread_mutex_lock(&nq_mu);
    unsigned old_fenced=s->fenced; uint64_t old_fence=s->fence;
    s->magic=MAGIC('S','Y','N','C');
    s->fenced=NVN_SYNC_RECORDED;
    atomic_thread_fence(memory_order_release);
    s->fence=0;
    if(old_fenced==3) nq_put((nq_receipt *)(uintptr_t)old_fence);
    else if(old_fenced==4) { uint64_t tk,nx; acq_defer_unref_take((acq_defer_t *)(uintptr_t)old_fence,&tk,&nx); nq_put((nq_receipt *)(uintptr_t)tk); nq_put((nq_receipt *)(uintptr_t)nx); }
    pthread_mutex_unlock(&nq_mu);
}
// A deferred acquire's sync (DM_NVN_ACQ_DEFER): the sync takes the reference the acquire made for it. nvn_sync_ref_acq: a reference of the caller's own, 0 when the sync no longer holds one
void nvn_sync_set_acq(sync_t *s,uint64_t handle) { pthread_mutex_lock(&nq_mu); nq_sync_drop(s); s->fence=handle; s->fenced=4; pthread_mutex_unlock(&nq_mu); }
uint64_t nvn_sync_ref_acq(const sync_t *s) { pthread_mutex_lock(&nq_mu); uint64_t h=s->fenced==4?s->fence:0; if(h) acq_defer_ref((acq_defer_t *)(uintptr_t)h); pthread_mutex_unlock(&nq_mu); return h; }
static nq_queue *nq_get(queue_t *q) {
    nq_queue *p=nq_queues; while(p && p->serial!=q->serial) p=p->next;
    if(!p) { p=calloc(1,sizeof *p); if(!p) die("queue state allocation failed"); p->serial=q->serial; p->origin=q->origin_ll; p->next=nq_queues; nq_queues=p; }
    return p;
}
static void nq_publish(nq_receipt *r,uint64_t fence) { r->fence=fence; r->published=1; nq_doorbell_gen++; nq_wake(); }
static int nq_predicate(uint32_t current,unsigned mode,uint32_t target) { return mode==0 ? current==target : (uint32_t)(current-target)<0x80000000u; }
static int nq_sync_encoded(const sync_t *s,uint64_t *fence) {
    if(s->fenced==3) { nq_receipt *r=(nq_receipt *)(uintptr_t)s->fence; if(!r->published) return 0; *fence=r->fence; return 1; }
    if(s->fenced==4) { *fence=0; return 1; }   // a deferred acquire's handle is no fence (nvnSyncWait waits on it itself: hle_nvn.c acq_sync_wait)
    if(!s->fenced || s->fenced==NVN_SYNC_RECORDED) return 0; *fence=s->fence; return 1;
}
void nvn_queue_gpu_progress(void) {
    uint64_t done=mtl_completed_fence();
    pthread_mutex_lock(&nq_mu); uint64_t t0=nq_event_writes?now_ns():0;
    if(t0) { nq_event_landed(done); atomic_fetch_add_explicit(&nq_stat_event_ns,now_ns()-t0,memory_order_relaxed); }
    if(done>nq_gpu_done_seen || t0) {
        if(done>nq_gpu_done_seen) nq_gpu_done_seen=done;
        nq_doorbell_gen++;
    }
    nq_wake(); pthread_mutex_unlock(&nq_mu);
}
static void nq_event_publish(volatile uint32_t *word,unsigned mode,uint32_t value,uint64_t gpu_fence) {
    pthread_mutex_lock(&nq_mu);
    nq_event_pub_gen++;
    nq_doorbell_gen++;
    if(nq_evt_set()) nq_evt_publish(word,gpu_fence);   // DM_NVN_EVWAIT_TRACE: who wrote it (the switch is read when the first event is made, nq_evt_register)
    if(mode==1) atomic_fetch_add_explicit((_Atomic uint32_t *)word,value,memory_order_release);
    else atomic_store_explicit((_Atomic uint32_t *)word,value,memory_order_release);
    atomic_thread_fence(memory_order_seq_cst);
    // Latch waits already reached: a subsequent signal must not erase a release.
    for(nq_queue *q=nq_queues;q;q=q->next) if(q->first && q->first->first) {
        nq_node *n=q->first->first;
        if(n->kind==NQ_EVENT && n->waiting && n->event==word && (gpu_fence ? gpu_fence>=n->event_predecessor : nq_event_pending(word)<=mtl_completed_fence()) && nq_predicate(atomic_load_explicit((_Atomic uint32_t *)word,memory_order_acquire),n->mode,n->value)) { n->event=NULL; n->wait_fence=gpu_fence; }
    }
    nq_wake(); pthread_mutex_unlock(&nq_mu);
    dm_evpoll_publish(word);   // a guest thread's poll of this word sleeping (hle_thread.c, DM_NVN_EVPOLL_WAKE): woken now, not at its timer
}
void nvn_event_publish(volatile uint32_t *word,unsigned mode,uint32_t value) { nq_event_publish(word,mode,value,0); }
void nvn_event_publish_gpu(volatile uint32_t *word,unsigned mode,uint32_t value,uint64_t fence) { nq_event_publish(word,mode,value,fence); }
static void nq_snapshot_sync(nq_node *n,const sync_t *s) {
    if(s->fenced==NVN_SYNC_RECORDED) { n->wait_kind=0; n->wait_fence=0; return; }
    n->wait_kind=s->fenced; n->wait_fence=s->fence;
    if(s->fenced==3) { n->receipt=(nq_receipt *)(uintptr_t)s->fence; n->receipt->refs++; }
    // A deferred acquire's sync (fenced 4, hle_nvn.c acq_defer_t; upstream c17a54984): while its wait has not run, the image's own last present is waited for here, its texture
    // given back (wait_present, as the acquire's ticket wait did); then the GPU end of the present after it (next_receipt, DM_NVN_ACQ_NEXT), else the commits the deferred acquire
    // holds (wait_fence: at the acquire, or when its wait ended if the game submitted nothing since), as the acquire's sync was. The display pacing stays on the CPU (nvnSyncWait, or the window's next acquire)
    else if(s->fenced==4) {
        uint64_t tk=0,nx=0,gf=0; acq_defer_snap((acq_defer_t *)(uintptr_t)s->fence,&tk,&nx,&gf);
        n->wait_fence=gf;
        if(tk) { n->receipt=(nq_receipt *)(uintptr_t)tk; n->receipt->refs++; n->wait_present=1; }
        if(nx) { n->next_receipt=(nq_receipt *)(uintptr_t)nx; n->next_receipt->refs++; }
    }
}
// The submit-cost probes run once per nvn_queue_submit and once per replayed COMMANDS or PRESENT node, so in split mode once per GPU event signal.
// DM_NVN_SUBMIT_PROBES:
//   0 / off / lean: wall-clock only (now_ns), zero Mach kernel traps (skips nq_task_events, thr_times, thr_counts).
//   1 / default / unset: fast clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + thread_selfcounts per scope; coalesces Mach MIG traps (nq_task_events + thr_times) to slow scopes (>= 250 us) or every 4 ms per thread.
//   full: clock_gettime for CPU time and mach_thread_self, thread_info and mach_port_deallocate for kernel time (thr_sys_ns) plus nq_task_events per scope, ~1.6 us/scope.
DM_LINE(_Atomic int, nq_probes_mode, -1);
#define nq_probes_mode (nq_probes_mode_line_.nq_probes_mode)
static int nq_probe_mode(void) {
    int v=atomic_load_explicit(&nq_probes_mode,memory_order_relaxed);
    if(v<0) {
        const char *e=getenv("DM_NVN_SUBMIT_PROBES");
        if(e && !strcmp(e,"full")) { v=2; LOG("[nvn] submit-cost probes: full (DM_NVN_SUBMIT_PROBES=full): clock_gettime plus a thread port made and released per reading"); }
        else if(e && (!strcmp(e,"0") || !strcmp(e,"off") || !strcmp(e,"lean"))) v=0;
        else v=1;
        atomic_store_explicit(&nq_probes_mode,v,memory_order_relaxed);
    }
    return v;
}
typedef struct { uint64_t wall, cpu, instr, cycles, sys, out, pin, flt; } nq_cost;   // pin / flt: the process's page-ins and faults at the start (nq_task_events)   // a scope's start; nq_cost_end returns its wall and CPU time in the same fields
// The wall time this thread spent out of its scope (nq_sub_yield: the replay's lends of g_sub_mu, counted as its g_sub_mu waits instead): left out of the scope's wall time
static __thread uint64_t nq_cost_out_ns;
// Process-wide TASK_EVENTS_INFO baseline (deduplicated across threads so each page-in/fault delta is attributed at most once) and per-thread coalesced MIG trap state (mode 1).
static os_unfair_lock nq_ev_mu=OS_UNFAIR_LOCK_INIT;
static uint64_t nq_ev_pin, nq_ev_flt;
static int nq_ev_inited;
static void nq_ev_prime(void) {
    os_unfair_lock_lock(&nq_ev_mu); int need=!nq_ev_inited; os_unfair_lock_unlock(&nq_ev_mu);
    if(!need) return;
    uint64_t pin=0, flt=0; nq_task_events(&pin,&flt);
    os_unfair_lock_lock(&nq_ev_mu);
    if(!nq_ev_inited) { nq_ev_pin=pin; nq_ev_flt=flt; nq_ev_inited=1; }
    os_unfair_lock_unlock(&nq_ev_mu);
}
static void nq_ev_sample_delta(uint64_t *dpin, uint64_t *dflt) {
    uint64_t pin=0, flt=0; nq_task_events(&pin,&flt);
    os_unfair_lock_lock(&nq_ev_mu);
    if(!nq_ev_inited) { nq_ev_pin=pin; nq_ev_flt=flt; nq_ev_inited=1; *dpin=0; *dflt=0; }
    else {
        *dpin=pin>=nq_ev_pin?pin-nq_ev_pin:0; *dflt=flt>=nq_ev_flt?flt-nq_ev_flt:0;
        if(pin>nq_ev_pin) nq_ev_pin=pin;
        if(flt>nq_ev_flt) nq_ev_flt=flt;
    }
    os_unfair_lock_unlock(&nq_ev_mu);
}
static __thread struct { uint64_t last_wall, sys, acc_cpu; int valid; } nq_mig_tls;
static nq_cost nq_cost_begin(void) {
    nq_cost c={.wall=now_ns(),.out=nq_cost_out_ns};
    int mode=nq_probe_mode();
    if(!mode) return c;
    if(mode==2) {
        nq_task_events(&c.pin,&c.flt);
        c.cpu=clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); c.sys=thr_sys_ns();
        thr_counts(&c.instr,&c.cycles); return c;
    }
    if(__builtin_expect(!nq_mig_tls.valid,0)) {
        nq_ev_prime();
        uint64_t tmp_cpu=0; thr_times(&tmp_cpu,&nq_mig_tls.sys);
        nq_mig_tls.last_wall=c.wall; nq_mig_tls.acc_cpu=0; nq_mig_tls.valid=1;
    }
    c.cpu=clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); c.sys=nq_mig_tls.sys;
    thr_counts(&c.instr,&c.cycles); return c;
}
static nq_cost nq_cost_end_role(nq_cost c, int replay);
static nq_cost nq_cost_end(nq_cost c) { return nq_cost_end_role(c, 0); }
// replay: the scope is a replayed node's (the replay's own work), else a submit on the game's thread; the long-frame line splits them (g_lfs, hle_nvn.c)
static nq_cost nq_cost_end_role(nq_cost c, int replay) {
    int mode=nq_probe_mode(); uint64_t now_end=now_ns();
    uint64_t dw=now_end-c.wall, out=nq_cost_out_ns-c.out; dw=dw>out?dw-out:0;
    atomic_fetch_add(&g_nvn_ns,dw); atomic_fetch_add(&g_sub_wall_ns,dw); atomic_fetch_add(&g_cum_sub_wall_ns,dw);
    const int k=replay ? 0 : 1;
    atomic_fetch_add_explicit(&g_lfs_wall[k],dw,memory_order_relaxed);
    if(!mode) return (nq_cost){.wall=dw};
    uint64_t cpu=clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), ins, cyc;
    thr_counts(&ins,&cyc);
    uint64_t dc=cpu>=c.cpu?cpu-c.cpu:0;
    atomic_fetch_add(&g_sub_cpu_ns,dc); atomic_fetch_add(&g_cum_sub_cpu_ns,dc);
    atomic_fetch_add_explicit(&g_lfs_cpu[k],dc,memory_order_relaxed);
    atomic_fetch_add(&g_sub_instr,ins-c.instr); atomic_fetch_add(&g_cum_sub_instr,ins-c.instr);
    atomic_fetch_add(&g_cum_sub_cyc,cyc-c.cycles);
    if(mode==2) {
        uint64_t sys=thr_sys_ns(), pin=0, flt=0;
        nq_task_events(&pin,&flt);
        uint64_t dsys=sys>=c.sys?sys-c.sys:0;
        if(c.pin|c.flt) { atomic_fetch_add_explicit(&g_lfs_pin[k],pin-c.pin,memory_order_relaxed); atomic_fetch_add_explicit(&g_lfs_flt[k],flt-c.flt,memory_order_relaxed); }
        atomic_fetch_add_explicit(&g_lfs_sys[k],dsys,memory_order_relaxed);
        atomic_fetch_add(&g_cum_sub_sys_ns,dsys);
    } else {
        nq_mig_tls.acc_cpu+=dc;
        if(__builtin_expect(!nq_mig_tls.valid || dw>=250000ull || (now_end>=nq_mig_tls.last_wall && now_end-nq_mig_tls.last_wall>=4000000ull),0)) {
            uint64_t dpin=0, dflt=0, tmp_cpu=0, sys=0;
            nq_ev_sample_delta(&dpin,&dflt);
            thr_times(&tmp_cpu,&sys);
            if(nq_mig_tls.valid) {
                uint64_t dsys=sys>=nq_mig_tls.sys?sys-nq_mig_tls.sys:0;
                if(dsys>nq_mig_tls.acc_cpu) dsys=nq_mig_tls.acc_cpu;
                if(dpin) atomic_fetch_add_explicit(&g_lfs_pin[k],dpin,memory_order_relaxed);
                if(dflt) atomic_fetch_add_explicit(&g_lfs_flt[k],dflt,memory_order_relaxed);
                if(dsys) { atomic_fetch_add_explicit(&g_lfs_sys[k],dsys,memory_order_relaxed); atomic_fetch_add(&g_cum_sub_sys_ns,dsys); }
            }
            nq_mig_tls.sys=sys; nq_mig_tls.last_wall=now_end; nq_mig_tls.acc_cpu=0; nq_mig_tls.valid=1;
        }
    }
    return (nq_cost){.wall=dw,.cpu=dc};
}
// What the translation detail line splits out of the submit cost (nq_wait_stats; DM_FIELD_LOG on): the game threads' command copy (nvn_queue_submit's scope; the rest is the replay's), and
// the wall time each side waits for g_sub_mu while the other holds it: a submit behind a replayed node, the replay behind a submit's copy. A lock is tried first, so an uncontended one
// reads no clock (nq_sub_lock)
static _Atomic uint64_t nq_stat_submits, nq_stat_copy_wall_ns, nq_stat_copy_cpu_ns, nq_stat_sub_wait_ns[2], nq_stat_sub_waits[2];   // [0] the game's submits, [1] the replay
// The replay lends g_sub_mu to a waiting submit between two commands of a long node (DM_NVN_SUB_YIELD, on by default; =0 as before, kept in player builds). The replay held it across a
// whole node, so the game's submit, which needs it only to copy its commands (nq_flatten), waited for the rest of the node: Ocarina of Time's submit thread about 1 ms a frame, 2-4 ms
// in heavy stretches (NX18-X2.0 oot-alldata-analysis.md, ranked fix 3). A submit that finds the lock taken counts itself in g_exec_yield_want; the replay, at the top of mtl_exec's
// loop (the previous command done, the next not begun), sees it, marks the lock lent (g_sub_lent), lets it go, waits until the submit has taken it (at most NQ_YIELD_WAIT_NS), takes
// it back once the submit's copy is done and goes on with the node.
// Why that point is safe for a submit's copy: the replay is blocked while the copy runs, so nothing runs at the same time that did not before; only where in the node the copy's
// effects land moves. Those effects are a new node of the submit's own job, spare command copies (nq_spare_take; the replay gives its node's back only after the node), the queue's
// signal words (nq_signal_*, the submit's alone), and the snapshots of the programs and textures its commands name (nq_snapshot_object): a program pin (g_prog_pins: the replay
// changes it only at a node's start or end, at commit, or in a finalize), the program's translation built or found (prog_get: shader and program caches only added to, its one-entry
// cache checked by object, serial and serial-table generation, and a new serial table entry, as texture objects made on game threads add while the replay runs), and a texture pin
// (under g_smu, as on any game thread). The replay keeps no state across commands that these change, and each of its own look-ups is done by the end of a command.
// Program and queue finalization (hle_nvn.c sub_lock_whole) change the replay's bindings, so they never take a lent lock: they wait until the replay has it back. At most one yield
// every NQ_YIELD_GAP_NS of a node, so submits arriving one after another cannot keep the replay off its node. A submit that does not take the lent lock within NQ_YIELD_WAIT_NS (woken
// but not running: low QoS, an efficiency core) ends the lending for the rest of the node (g_exec_yield cleared until the next node), so a lend costs the replay at most that wait plus a
// copy, and a starved submitter one such wait a node. The gap is checked by the clock only every NQ_YIELD_SKIP commands while a submit waits.
// The replay's time without the lock counts as its g_sub_mu wait (nq_stat_sub_wait_ns[1]) and is left out of its node's cost scope (nq_cost_out_ns)
enum { NQ_YIELD_GAP_NS=50000, NQ_YIELD_WAIT_NS=200000, NQ_YIELD_SKIP=16 };
static int nq_yield=-1;   // 1 lend, 0 never; read once at the worker's start (nq_start). A unit test may set it directly while no node is replayed
static void nq_yield_init(void) { const char *e=getenv("DM_NVN_SUB_YIELD"); int on=!(e && !strcmp(e,"0")); if(!on) LOG("[nvn] the replay holds g_sub_mu across each whole command node, as before (DM_NVN_SUB_YIELD=0)"); nq_yield=on; }
static int nq_yield_on(void) { return nq_yield>0; }
static pthread_mutex_t nq_lend_mu=PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t nq_lend_cv=PTHREAD_COND_INITIALIZER;
static uint64_t nq_lend_taken;   // under nq_lend_mu: submits that took a lent g_sub_mu
static uint64_t nq_yield_last; static unsigned nq_yield_skip;   // the replay's: when it last had the lock back from a yield; commands left before the gap is checked again
static _Atomic uint64_t nq_stat_yields, nq_stat_yield_ns, nq_stat_yield_copies, nq_stat_yield_timeouts;   // the queue line: yields, the replay's time without the lock in them, submits that copied in them, lends no submit took
static void nq_sub_lock(int replay) {   // dm_host_mutex_lock(&g_sub_mu), timed when contended
    if(pthread_mutex_trylock(&g_sub_mu)!=EBUSY) return;
    int lend=!replay && nq_yield_on();
    uint64_t t0=now_ns(); dm_host_work++;
    if(lend) atomic_fetch_add_explicit(&g_exec_yield_want,1,memory_order_acq_rel);
    pthread_mutex_lock(&g_sub_mu); dm_host_work--;
    if(lend) {
        atomic_fetch_sub_explicit(&g_exec_yield_want,1,memory_order_acq_rel);
        if(g_sub_lent) { atomic_fetch_add_explicit(&nq_stat_yield_copies,1,memory_order_relaxed); pthread_mutex_lock(&nq_lend_mu); nq_lend_taken++; pthread_cond_signal(&nq_lend_cv); pthread_mutex_unlock(&nq_lend_mu); }
    }
    atomic_fetch_add_explicit(&nq_stat_sub_wait_ns[replay],now_ns()-t0,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_sub_waits[replay],1,memory_order_relaxed);
}
static void nq_sub_yield(void) {   // the replay, g_sub_mu held, between two commands of a node (mtl_exec): a game submit waits for the lock
    if(nq_yield_skip) { nq_yield_skip--; return; }
    uint64_t t0=now_ns(); if(t0-nq_yield_last<NQ_YIELD_GAP_NS) { nq_yield_skip=NQ_YIELD_SKIP; return; }
    pthread_mutex_lock(&nq_lend_mu); uint64_t seq=nq_lend_taken; pthread_mutex_unlock(&nq_lend_mu);
    g_sub_lent=1; pthread_mutex_unlock(&g_sub_mu); dm_host_work++;
    pthread_mutex_lock(&nq_lend_mu);   // until a submit has taken it (it may already have), or none waits any more, or the bound
    for(uint64_t el;nq_lend_taken==seq && atomic_load_explicit(&g_exec_yield_want,memory_order_acquire)>0 && (el=now_ns()-t0)<NQ_YIELD_WAIT_NS;) {
        uint64_t left=NQ_YIELD_WAIT_NS-el; struct timespec tick={0,(long)left}; pthread_cond_timedwait_relative_np(&nq_lend_cv,&nq_lend_mu,&tick); }
    int taken=nq_lend_taken!=seq; pthread_mutex_unlock(&nq_lend_mu);
    pthread_mutex_lock(&g_sub_mu); dm_host_work--;
    g_sub_lent=0; pthread_cond_broadcast(&g_sub_lent_cv);   // a finalize that found it lent takes it at the node's end
    if(!taken) { g_exec_yield=NULL; atomic_fetch_add_explicit(&nq_stat_yield_timeouts,1,memory_order_relaxed); }   // no submit came: no more lending in this node
    uint64_t t1=now_ns(); nq_yield_last=t1; nq_yield_skip=NQ_YIELD_SKIP; nq_cost_out_ns+=t1-t0;
    atomic_fetch_add_explicit(&nq_stat_yields,1,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_yield_ns,t1-t0,memory_order_relaxed);
    atomic_fetch_add_explicit(&nq_stat_sub_wait_ns[1],t1-t0,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_sub_waits[1],1,memory_order_relaxed);   // the replay's g_sub_mu waits
}
static void nq_wait_stats(uint64_t v[7]) {   // running totals: submits, their copy's wall and CPU ns, g_sub_mu waits (ns, count) of the submits and of the replay
    v[0]=atomic_load_explicit(&nq_stat_submits,memory_order_relaxed); v[1]=atomic_load_explicit(&nq_stat_copy_wall_ns,memory_order_relaxed); v[2]=atomic_load_explicit(&nq_stat_copy_cpu_ns,memory_order_relaxed);
    for(int k=0;k<2;k++) { v[3+2*k]=atomic_load_explicit(&nq_stat_sub_wait_ns[k],memory_order_relaxed); v[4+2*k]=atomic_load_explicit(&nq_stat_sub_waits[k],memory_order_relaxed); }
}
// The command copies (nq_bytes) of replayed nodes go to the next submissions' nodes instead of free (nq_spare_take / nq_spare_give), so a steady frame allocates none.
// Protected by leaf lock nq_spare_mu so nvn_queue_submit can flatten without taking g_sub_mu, and best-fit selected by chunk-size hint so tiny nodes don't consume multi-MB spares
// or ratchet every spare up to 4 MB. At most NQ_SPARES (or NQ_SPARES_MAX with replay_spares, holding at most NQ_SPARE_BYTES in all) are kept, none over NQ_SPARE_MAX
enum { NQ_SPARES=4, NQ_SPARES_MAX=32 };
#define NQ_SPARE_MAX ((size_t)4<<20)
#define NQ_SPARE_BYTES ((size_t)16<<20)   // replay_spares: the kept copies in all (4 copies of NQ_SPARE_MAX, the most the 4 spares could hold)
static os_unfair_lock nq_spare_mu=OS_UNFAIR_LOCK_INIT;
static struct { uint8_t *bytes; size_t capacity; } nq_spare[NQ_SPARES_MAX]; static int nq_nspare; static size_t nq_spare_bytes;
static _Atomic int nq_spares=-1;   // how many are kept: NQ_SPARES, or NQ_SPARES_MAX with replay_spares (a unit test may set it directly)
static _Atomic uint64_t nq_stat_spares, nq_stat_spare_bytes;   // what is kept, for the queue line
static int replay_spares_mode(const char *e,int dflt) { return e && *e ? *e!='0' : dflt; }   // DM_REPLAY_SPARES: 1 on, 0 off; unset or empty, the profile's
int nvn_replay_spares(void) {
    static _Atomic int v=-1; int c=atomic_load_explicit(&v,memory_order_relaxed); if(c>=0) return c;
    const char *e=getenv("DM_REPLAY_SPARES"); int on=replay_spares_mode(e,1), was=-1;
    if(atomic_compare_exchange_strong(&v,&was,on) && on && (e || DM_GAME_REPLAY_SPARES))
        LOG("[nvn] replay spares: up to %d spare command copies (%zu MB in all) and 64 spare pool tables (24 MB in all), the newest dropped when every spare table is in flight (%s)",NQ_SPARES_MAX,NQ_SPARE_BYTES>>20,e && *e?"DM_REPLAY_SPARES":"game profile replay_spares");
    return on;
}
static int nq_spare_n(void) { int v=atomic_load_explicit(&nq_spares,memory_order_relaxed); if(v<0) { v=nvn_replay_spares()?NQ_SPARES_MAX:NQ_SPARES; atomic_store_explicit(&nq_spares,v,memory_order_relaxed); } return v; }
static void nq_spare_stat(void) { atomic_store_explicit(&nq_stat_spares,(uint64_t)nq_nspare,memory_order_relaxed); atomic_store_explicit(&nq_stat_spare_bytes,nq_spare_bytes,memory_order_relaxed); }
static void nq_spare_take_hint(nq_node *n,size_t hint) {
    os_unfair_lock_lock(&nq_spare_mu);
    if(nq_nspare) {
        int pick=nq_nspare-1;
        if(hint>0) {
            int best_ge=-1, best_max=0; size_t ge_cap=SIZE_MAX, max_cap=0;
            for(int i=0;i<nq_nspare;i++) {
                size_t c=nq_spare[i].capacity;
                if(c>=hint && c<ge_cap) { ge_cap=c; best_ge=i; }
                if(c>max_cap) { max_cap=c; best_max=i; }
            }
            pick=best_ge>=0?best_ge:best_max;
        }
        n->bytes=nq_spare[pick].bytes; n->capacity=nq_spare[pick].capacity;
        nq_nspare--; if(pick!=nq_nspare) nq_spare[pick]=nq_spare[nq_nspare];
        nq_spare_bytes-=n->capacity; nq_spare_stat();
        os_unfair_lock_unlock(&nq_spare_mu);
        return;
    }
    os_unfair_lock_unlock(&nq_spare_mu);
    atomic_fetch_add_explicit(&nq_stat_no_spare,1,memory_order_relaxed);
    if(hint>4096) {
        size_t target=hint<NQ_SPARE_MAX?hint:NQ_SPARE_MAX, cap=4096;
        while(cap<target) cap<<=1;
        n->bytes=malloc(cap); if(!n->bytes) die("queue commands allocation failed");
        n->capacity=cap;
    }
}
static void nq_spare_take(nq_node *n) { nq_spare_take_hint(n,0); }
static void nq_spare_shed_slack(void) {
    uint8_t *drop[NQ_SPARES_MAX];
    int ndrop = 0;
    os_unfair_lock_lock(&nq_spare_mu);
    while (nq_nspare > 0) drop[ndrop++] = nq_spare[--nq_nspare].bytes;
    nq_spare_bytes = 0;
    if (ndrop) nq_spare_stat();
    os_unfair_lock_unlock(&nq_spare_mu);
    for (int i = 0; i < ndrop; i++) free(drop[i]);
    nq_job_pool_shed_slack();
}
static void nq_spare_trim(int level) {
    if (level <= 0) return;
    if (level == 2 || level == 3 || level == 4) {
        nq_spare_shed_slack();
        nq_node *nodes = NULL;
        nq_receipt *rcpts = NULL;
        os_unfair_lock_lock(&nq_pool_mu);
        nodes = nq_node_pool; nq_node_pool = NULL; nq_node_npool = 0;
        rcpts = nq_receipt_pool; nq_receipt_pool = NULL; nq_receipt_npool = 0;
        os_unfair_lock_unlock(&nq_pool_mu);
        while (nodes) { nq_node *next = nodes->next; free(nodes); nodes = next; }
        while (rcpts) { nq_receipt *next = rcpts->spare_next; free(rcpts); rcpts = next; }
        return;
    }
    if (level == 1 || level == 5 || level == 6) {
        nq_spare_shed_slack();
    }
}
static void nq_spare_give(nq_node *n) {
    if (nq_gov_slope_shed_needed()) { nq_spare_shed_slack(); return; }
    if(!n->bytes || n->capacity>NQ_SPARE_MAX) return;
    int cap=nq_spare_n();
    os_unfair_lock_lock(&nq_spare_mu);
    if(nq_nspare<cap && nq_spare_bytes+n->capacity<=NQ_SPARE_BYTES) {
        nq_spare[nq_nspare].bytes=n->bytes; nq_spare[nq_nspare].capacity=n->capacity; nq_nspare++; nq_spare_bytes+=n->capacity; n->bytes=NULL; n->capacity=0; nq_spare_stat(); }
    os_unfair_lock_unlock(&nq_spare_mu);
}
static void nq_spare_give_batch(nq_node **batch,int nb) {
    if (nq_gov_slope_shed_needed()) { nq_spare_shed_slack(); return; }
    int any=0;
    for(int bi=0;bi<nb;bi++) if(batch[bi]->bytes && batch[bi]->capacity<=NQ_SPARE_MAX) { any=1; break; }
    if(!any) return;
    int cap=nq_spare_n(), took=0;
    os_unfair_lock_lock(&nq_spare_mu);
    for(int bi=0;bi<nb && nq_nspare<cap;bi++) {
        nq_node *n=batch[bi];
        if(!n->bytes || n->capacity>NQ_SPARE_MAX) continue;
        if(nq_spare_bytes+n->capacity>NQ_SPARE_BYTES) continue;
        nq_spare[nq_nspare].bytes=n->bytes; nq_spare[nq_nspare].capacity=n->capacity; nq_nspare++; nq_spare_bytes+=n->capacity; n->bytes=NULL; n->capacity=0; took=1;
    }
    if(took) nq_spare_stat();
    os_unfair_lock_unlock(&nq_spare_mu);
}
static void nq_evt_timeout(void) {   // under nq_mu: a 1 ms poll timed out; each queue parked on an event word counts it
    for(nq_queue *q=nq_queues;q;q=q->next) {
        nq_node *n=q->first ? q->first->first : NULL;
        if(!n || n->kind!=NQ_EVENT || !n->waiting || !n->event) continue;
        nq_evt_wait *w=NULL;
        for(unsigned i=0;i<nq_evt_nwaits && !w;i++) if(nq_evt_waits[i].word==n->event && nq_evt_waits[i].queue==q->serial) w=&nq_evt_waits[i];
        if(!w && nq_evt_nwaits<NQ_EVT_WAITS) { w=&nq_evt_waits[nq_evt_nwaits++]; w->word=n->event; w->queue=q->serial; }
        if(!w) { nq_evt_lost++; continue; }
        w->n++; w->want=n->value; w->mode=n->mode;
    }
}
// The trace line's text (no lock held): the words that timed out most since the last line, at most 4, each with its pool and offset, its queue, the value waited for and the word's
// value now, a GPU write of it queued or not, and its publishes since the start by kind; frames: the frames since the last line. 0 when none timed out since
static size_t nq_evt_text(char *out,size_t cap,uint64_t frames) {
    nq_evt_wait top[4]; unsigned nt=0; uint64_t tot=0, lost;
    pthread_mutex_lock(&nq_mu);
    for(unsigned i=0;i<nq_evt_nwaits;i++) { nq_evt_wait *w=&nq_evt_waits[i]; uint64_t d=w->n-w->seen; if(!d) continue; tot+=d;
        unsigned k=nt<4 ? nt++ : 4; while(k>0 && top[k-1].n-top[k-1].seen<d) { if(k<4) top[k]=top[k-1]; k--; } if(k<4) top[k]=*w;
        w->seen=w->n; }
    lost=nq_evt_lost; nq_evt_lost=0;
    char by[4][320]; double nf=frames?(double)frames:1;
    for(unsigned i=0;i<nt;i++) { const nq_evt_word *e=nq_evt_word_of(top[i].word,0); uint32_t now=atomic_load_explicit((_Atomic uint32_t *)top[i].word,memory_order_acquire);
        int queued=nq_event_pending(top[i].word)>mtl_completed_fence();
        char where[64]; if(e && e->pool) snprintf(where,sizeof where,"pool %p+%#llx (of %#llx bytes)",e->pool,(unsigned long long)e->off,(unsigned long long)e->pool_size); else snprintf(where,sizeof where,"word %p (no event made it)",(void *)top[i].word);
        snprintf(by[i],sizeof by[i],"%s on queue %llu waits for %s %#x, now %#x, %.1f a frame, %s; published by the CPU %llu, the GPU %llu%s",where,(unsigned long long)top[i].queue,top[i].mode==0?"==":">=",top[i].want,now,
                 (top[i].n-top[i].seen)/nf,queued?"a GPU write queued":"no GPU write queued",(unsigned long long)(e?e->cpu:0),(unsigned long long)(e?e->gpu:0),
                 !e || !e->last ? " (never: a plain store into the pool, or a GPU memory write such as a report or a copy)" : e->last==1 ? " (last: nvnEventSignal)" : " (last: a GPU signal)"); }
    pthread_mutex_unlock(&nq_mu);
    if(!tot && !lost) return 0;
    size_t o=(size_t)snprintf(out,cap,"%.1f timed-out 1 ms polls a frame on %u word%s",tot/nf,nt,nt==1?"":"s");
    for(unsigned i=0;i<nt && o<cap;i++) o+=(size_t)snprintf(out+o,cap-o,"%s%s",i?"; ":": ",by[i]);
    if(lost && o<cap) o+=(size_t)snprintf(out+o,cap-o,"; %llu more past the table",(unsigned long long)lost);
    return o<cap?o:cap-1;
}
// When the queue line is due: the first time the replay's frame passes a multiple of 300 after the last line, given the frames since it (0 when not due); the first frame seen only sets the
// baseline. frame is the frame of the last replayed job, and it goes back whenever jobs of two queues interleave (a job of frame 599 on one queue waiting on a frame-600 job of another), so a
// frame at or below the last line's is ignored: compared by its multiple of 300 alone, such a frame wrote a line of zeros over a wrapped frame count and moved the baseline back, and the next
// job's line then counted the jobs between as one frame
static uint64_t nq_report_due(uint64_t frame,uint64_t *reported) {
    if(frame==UINT64_MAX) return 0;
    if(*reported==UINT64_MAX) { *reported=frame; return 0; }
    if(frame<=*reported || frame/300==*reported/300) return 0;
    uint64_t frames=frame-*reported; *reported=frame; return frames;
}
// The queue line, from the replay thread every 300 frames with no lock held: per frame, the nodes and receipts made and how many came from the free lists (nq_pooled), the command nodes that
// started without a spare copy (they allocate it as they grow), the GPU event writes recorded (nq_event_issued) and the time this bookkeeping took on the replay thread and in GPU progress,
// with the event words in flight now and the most at once since the start, counted with the map and with the list (DM_NVN_EVENT_MAP=0) alike
// Coalesce consecutive NQ_COMMANDS nodes in the same job across already-satisfied NQ_SYNC / NQ_EVENT waits (DM_NVN_NQ_COALESCE=0 turns it off).
// Mid-buffer WaitEvent / WaitSync nodes split a command buffer into separate NQ_COMMANDS nodes in nq_flatten; when those waits are already satisfied at replay time,
// absorbing them into one Metal submission keeps the open render pass intact instead of closing and reloading TBDR attachments on every wait (GitHub #4, CryEngine / KCD).
enum { NQ_COALESCE_MAX=256 };
static int nq_coalesce=-1;   // 1 on, 0 off; read once at worker start (nq_start). A unit test may set it directly while no node is replayed
static void nq_coalesce_init(void) { const char *e=getenv("DM_NVN_NQ_COALESCE"); int on=!(e && !strcmp(e,"0")); if(!on) LOG("[nvn] command-node coalescing across ready waits is off (DM_NVN_NQ_COALESCE=0)"); nq_coalesce=on; }
static int nq_coalesce_on(void) { return nq_coalesce>0; }
static _Atomic uint64_t nq_stat_coal_nodes, nq_stat_coal_waits;
// Under nq_mu: the GPU fence a ready NQ_SYNC or NQ_EVENT node contributes to q->physical.
static uint64_t nq_wait_fence(const nq_node *w) {
    uint64_t f=w->receipt?w->receipt->fence:w->wait_fence;
    if(w->wait_present || w->next_receipt) { f=w->wait_fence; if(w->receipt && w->receipt->fence>f) f=w->receipt->fence; if(w->next_receipt && w->next_receipt->fence>f) f=w->next_receipt->fence; }
    return f;
}
// Under nq_mu: 1 when w (NQ_SYNC or NQ_EVENT) is already satisfied without blocking or waiting on a present texture; *out_fence receives the fence it contributes to q->physical.
// Does not mutate w so an unsatisfied wait stays untouched for the normal head-of-queue wait loop.
static int nq_wait_ready_now(const nq_node *w,uint64_t *out_fence) {
    *out_fence=0;
    if(w->kind==NQ_SYNC) {
        if(w->wait_present) return 0;
        if((w->receipt && !w->receipt->published) || (w->next_receipt && !w->next_receipt->published)) return 0;
        *out_fence=nq_wait_fence(w); return 1;
    }
    if(w->kind==NQ_EVENT) {
        if(!w->event) { *out_fence=w->wait_fence; return 1; }
        uint64_t predecessor=nq_event_pending(w->event);
        nq_event_write *queued=predecessor>mtl_completed_fence() ? nq_event_write_of(w->event) : NULL;
        if(queued && queued->exact && nq_predicate(queued->value,w->mode,w->value)) { *out_fence=queued->fence; return 1; }
        if(mtl_gpu_gone()) return 1;
        if(predecessor<=mtl_completed_fence() && nq_predicate(atomic_load_explicit((_Atomic uint32_t *)w->event,memory_order_acquire),w->mode,w->value)) return 1;
        return 0;
    }
    return 0;
}
static void nq_report(uint64_t frame,uint64_t frames) {
    static uint64_t p[15]; uint64_t v[15]={atomic_load(&nq_stat_nodes),atomic_load(&nq_stat_nodes_pooled),atomic_load(&nq_stat_receipts),atomic_load(&nq_stat_receipts_pooled),atomic_load(&nq_stat_no_spare),atomic_load(&nq_stat_event_writes),atomic_load(&nq_stat_event_ns),
                                          atomic_load(&nq_stat_yields),atomic_load(&nq_stat_yield_copies),atomic_load(&nq_stat_yield_ns),atomic_load(&nq_stat_yield_timeouts),atomic_load(&nq_stat_bulk_runs),atomic_load(&nq_stat_bulk_recs),atomic_load(&nq_stat_coal_nodes),atomic_load(&nq_stat_coal_waits)};
    pthread_mutex_lock(&nq_mu); unsigned peak=nq_stat_event_peak, inflight=nq_event_inflight(); pthread_mutex_unlock(&nq_mu);
    double nf=frames?(double)frames:1;
    char sp[96]=""; if(nvn_replay_spares()) snprintf(sp,sizeof sp," (spare copies kept %llu of %d, %.2f MB)",(unsigned long long)atomic_load_explicit(&nq_stat_spares,memory_order_relaxed),nq_spare_n(),atomic_load_explicit(&nq_stat_spare_bytes,memory_order_relaxed)/1048576.0);   // replay_spares only: every other game's line as before
    char ly[160]=""; if(nq_yield_on()) snprintf(ly,sizeof ly,"; g_sub_mu lent to the game's submits mid-node %.1f (%.1f copies, %.1f not taken), the replay without it %.3f ms",(v[7]-p[7])/nf,(v[8]-p[8])/nf,(v[10]-p[10])/nf,(v[9]-p[9])/1e6/nf);   // DM_NVN_SUB_YIELD=0: the line as before
    char bk[96]=""; if(v[11]!=p[11]) snprintf(bk,sizeof bk,"; record runs copied whole %.1f (%.1f records, DM_NVN_NQ_BULK)",(v[11]-p[11])/nf,(v[12]-p[12])/nf);   // DM_NVN_NQ_BULK=0: the line as before
    char co[96]=""; if(v[13]!=p[13]) snprintf(co,sizeof co,"; coalesced %.1f command nodes across %.1f ready waits",(v[13]-p[13])/nf,(v[14]-p[14])/nf);
    static nvn_queue_wake_stats pws; nvn_queue_wake_stats ws; nvn_queue_wake_stats_read(&ws);
    uint64_t dsig=ws.sig-pws.sig, drechk=ws.recheck-pws.recheck, dempty=ws.empty-pws.empty;
    uint64_t dp0=ws.poll[0]-pws.poll[0], dp1=ws.poll[1]-pws.poll[1], dp2=ws.poll[2]-pws.poll[2], dp3=ws.poll[3]-pws.poll[3];
    uint64_t dptot=dp0+dp1+dp2+dp3;
    uint64_t dr0=ws.idle_reset[0]-pws.idle_reset[0], dr1=ws.idle_reset[1]-pws.idle_reset[1], dr2=ws.idle_reset[2]-pws.idle_reset[2];
    uint64_t drtot=dr0+dr1+dr2;
    char wk[256]="";
    if(dsig || drechk || dptot || dempty || drtot)
        snprintf(wk,sizeof wk,"; worker wakes: signal %.2f (recheck %.2f), timed polls %.2f (1 ms %.2f, 2-5 ms %.2f, 8-16 ms %.2f, >16 ms %.2f), no-progress %.2f, poll resets %.2f (wait %.2f, word %.2f, pub %.2f)",
            dsig/nf,drechk/nf,dptot/nf,dp0/nf,dp1/nf,dp2/nf,dp3/nf,dempty/nf,drtot/nf,dr0/nf,dr1/nf,dr2/nf);
    pws=ws;
    LOG("[nvn] queue up to frame %llu, per frame: nodes %.1f (%.1f from the free list), receipts %.1f (%.1f from the free list), command nodes without a spare copy %.1f%s; GPU event writes %.1f, their bookkeeping %.3f ms; event words in flight %u, at most %u%s%s%s%s",
        frame,(v[0]-p[0])/nf,(v[1]-p[1])/nf,(v[2]-p[2])/nf,(v[3]-p[3])/nf,(v[4]-p[4])/nf,sp,(v[5]-p[5])/nf,(v[6]-p[6])/1e6/nf,inflight,peak,ly,bk,co,wk);
    memcpy(p,v,sizeof p);
    if(nq_evt_set()) { char t[1400]; if(nq_evt_text(t,sizeof t,frames)) LOG("[nvn] event wait timeouts up to frame %llu (DM_NVN_EVWAIT_TRACE): %s",frame,t); }
}
// The replay's time-constraint policy (nvn_rt.h; profile key replay_rt, DM_REPLAY_RT): ticked once a frame before the node's work, outside its cost scope
static uint64_t nq_oldest(void) { uint64_t o=UINT64_MAX; for(nq_queue *q=nq_queues;q;q=q->next) if(q->first && q->first->seq<o) o=q->first->seq; return o; }   // under nq_mu
static inline long nq_event_poll_ns(int evt_trace, int any_raw_known, int all_gpu_backed, unsigned idle_polls) {
    if (evt_trace > 0) return 1000000L;
    if (any_raw_known) {
        unsigned raw_fast = dm_gov_is_precooling() ? 3u : 9u;
        if (idle_polls < raw_fast) return 1000000L;
        static const long raw_ns[3] = {2000000L,5000000L,16000000L};
        unsigned ri = idle_polls - raw_fast;
        return raw_ns[ri < 2 ? ri : 2];
    }
    if (all_gpu_backed) {
        static const long gpu_ns[3] = {10000000L,25000000L,50000000L};
        return gpu_ns[idle_polls < 2 ? idle_polls : 2];
    }
    static const long idle_ns[8] = {1000000L,1000000L,2000000L,4000000L,8000000L,16000000L,32000000L,50000000L};
    long poll_ns = idle_ns[idle_polls < 7 ? idle_polls : 7];
    if ((dm_gov_shield_flags() & NX_GOV_SHIELD_BURST_BOOST) != 0u && poll_ns > 4000000L) poll_ns = 4000000L;
    return poll_ns;
}
// Safety poll ceiling for uninstrumented guest-memory event waits: caps non-GPU-backed polls at 16 ms so a raw guest store can never deadlock or stall past one 60 Hz frame.
static inline long nq_event_safety_poll_ns(int evt_trace, int any_raw_known, int all_gpu_backed, unsigned idle_polls) {
    long poll_ns = nq_event_poll_ns(evt_trace, any_raw_known, all_gpu_backed, idle_polls);
    if (!all_gpu_backed && poll_ns > 16000000L) poll_ns = 16000000L;
    return poll_ns;
}
static nvn_rtw nq_rtw={.name="NVN queue replay"};
static void *nq_worker(void *unused) {
    (void)unused; pthread_setname_np("NVN queue replay");
    void mtl_pc_claim(void); mtl_pc_claim();   // its pool lookup table is a plain global (nvn_mtl.m DM_NVN_PC_LAST)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0);
    nvn_frame_wg_join_worker("NVN queue replay");
    uint64_t frame=UINT64_MAX, reported=UINT64_MAX; const int rt=nvn_replay_rt();
    for(;;) {
        pthread_mutex_lock(&nq_mu); nq_queue *q=NULL; nq_node *n=NULL; nq_job *j=NULL;
        unsigned idle_polls=0;
        struct nq_parked { const volatile uint32_t *w; uint32_t v; int gpu; } parked[8];
        int nparked=0, prev_gpu_backed=0, just_woke=0;
        uint64_t sleep_pub_gen=nq_event_pub_gen;
        for(;;) {
        scan_again:;
            uint64_t scan_doorbell=nq_doorbell_gen;
            uint64_t scan_done=mtl_completed_fence();
            if(scan_done>nq_gpu_done_seen) nq_gpu_done_seen=scan_done;
            if(nq_test_held) { idle_polls=0; nparked=0; prev_gpu_backed=0; just_woke=0; sleep_pub_gen=nq_event_pub_gen; nq_waiters++; pthread_cond_wait(&nq_cv,&nq_mu); nq_waiters--; continue; }
            int mapped_event_wait=0, any_raw_known=0, all_gpu_backed=1, saw_new_wait=0;
            struct nq_parked cur_parked[8];
            int cur_nparked=0;
            for(q=nq_queues;q;q=q->next) {
                j=q->first; if(!j) continue; n=j->first;
                if(!n) { nq_publish(j->receipt,q->physical); q->first=j->next; if(!q->first) q->last=NULL;
                    nq_receipt *jr=NULL; nq_put_collect(j->receipt,&jr);
                    idle_polls=0; nparked=0; prev_gpu_backed=0; just_woke=0;
                    pthread_mutex_unlock(&nq_mu);
                    if(j->owned) { void *pool=objc_autoreleasePoolPush(); nq_job_free(j); objc_autoreleasePoolPop(pool); }
                    else nq_job_free(j);
                    if(jr) nq_batch_release(NULL,0,jr);
                    pthread_mutex_lock(&nq_mu);
                    sleep_pub_gen=nq_event_pub_gen; goto scan_again; }
                if(n->kind==NQ_EVENT && n->event) {
                    uint64_t predecessor=nq_event_pending(n->event);
                    if(!n->waiting) n->event_predecessor=predecessor;
                    uint64_t done=mtl_completed_fence();
                    // The queued GPU write satisfies the wait: the GPU runs this continuation after it (nq_event_write). Ocarina of Time waits on about 25 events a frame; each wait
                    // for the writer's completion left the GPU idle while the host encoded the next submission, 2 ms of its 14.5 ms frame, which its dynamic resolution read as work
                    nq_event_write *queued=predecessor>done ? nq_event_write_of(n->event) : NULL;
                    // The writer's fence goes with the wait (q->physical below): a fence right behind it waits for the writer
                    if(queued && queued->exact && nq_predicate(queued->value,n->mode,n->value)) { n->wait_fence=queued->fence; break; }
                    uint32_t cur=atomic_load_explicit((_Atomic uint32_t *)n->event,memory_order_acquire);
                    // A GPU taken as lost (mtl_gpu_gone) writes nothing more: the wait gives way, as every wait on the GPU then does
                    if(!mtl_gpu_gone() && (predecessor>done || !nq_predicate(cur,n->mode,n->value))) {
                        // A queue held more than 5 s by one event wait: what it waits for, since the game's own GPU watchdog acts on the fences behind it (PRAGMATA aborts after 15 s)
                        uint64_t t=now_ns(); if(!n->wait_since) n->wait_since=t;
                        else if(t-n->wait_since>5000000000ull && !n->wait_said) { static _Atomic int said; n->wait_said=1; if(atomic_fetch_add(&said,1)<8)
                            LOG("[RED] queue %llu: an event wait has held it %.1f s: word %p is %#x, waiting for %s %#x; a GPU write of it is %s",(unsigned long long)q->serial,(t-n->wait_since)/1e9,(void *)n->event,
                                cur,n->mode==0?"equal to":"at least",n->value,predecessor>done?"queued, not completed":"not queued"); }
                        if(!n->waiting) saw_new_wait=1;
                        int gpu_backed=(predecessor>done);
                        if(!gpu_backed) all_gpu_backed=0;
                        if(nq_raw_is_known(n->event)) any_raw_known=1;
                        if(cur_nparked<8) { cur_parked[cur_nparked].w=n->event; cur_parked[cur_nparked].v=cur; cur_parked[cur_nparked].gpu=gpu_backed; cur_nparked++; }
                        n->waiting=1; mapped_event_wait=1; continue; }
                    // Passed via raw CPU word store without nq_event_publish (never learn GPU-backed predecessors as raw CPU stores).
                    if(!mtl_gpu_gone() && n->waiting && !n->event_predecessor && nq_event_pub_gen==sleep_pub_gen) nq_raw_learn(n->event);
                }
                if(n->kind==NQ_SYNC) {
                    nq_receipt *pending=n->receipt && !n->receipt->published ? n->receipt : n->next_receipt && !n->next_receipt->published ? n->next_receipt : NULL;
                    if(pending) {
                        uint64_t t=now_ns(); if(!n->wait_since) n->wait_since=t;
                        else if(t-n->wait_since>5000000000ull && !n->wait_said) { static _Atomic int said; n->wait_said=1; if(atomic_fetch_add(&said,1)<8)
                            LOG("[RED] queue %llu: a sync wait has held it %.1f s: the fence it waits for (receipt %p) is not published yet",(unsigned long long)q->serial,(t-n->wait_since)/1e9,(void *)pending); }
                        continue; }
                    // Targets are immutable snapshots. One Metal queue orders an encoded producer before this continuation. A sync not yet fenced when the wait was submitted
                    // (wait_kind 0) is a snapshot of nothing to wait for, and the wait passes. Sparking! ZERO, on one NVN queue, waits on a sync before that queue's own first
                    // fence of it at its first load, which runs on the console; parked here, the fence behind the wait never published and its SyncWait stalled the game (#1808)
                }
                break;
            }
            if(q) { just_woke=0; break; }
            if(just_woke) { atomic_fetch_add_explicit(&nq_stat_wake_empty,1,memory_order_relaxed); just_woke=0; }
            // NVN events can also be changed by plain stores through mapped pool memory.
            // Adaptive backoff cuts idle wakeups on parked queues while keeping 1 ms latency for learned raw-store words and EVWAIT_TRACE,
            // with race-free writer doorbells and a 16 ms safety ceiling for uninstrumented non-GPU-backed waits.
            if(mapped_event_wait) {
                if(saw_new_wait || (prev_gpu_backed && !all_gpu_backed)) {
                    if(idle_polls>0) atomic_fetch_add_explicit(&nq_stat_idle_reset[0],1,memory_order_relaxed);
                    idle_polls=0;
                } else {
                    for(int i=0;i<cur_nparked;i++) {
                        int found=0;
                        for(int k=0;k<nparked;k++) if(parked[k].w==cur_parked[i].w) {
                            found=1;
                            if(parked[k].v!=cur_parked[i].v) {
                                if(idle_polls>0) atomic_fetch_add_explicit(&nq_stat_idle_reset[1],1,memory_order_relaxed);
                                idle_polls=0;
                                if(!cur_parked[i].gpu && !parked[k].gpu && nq_event_pub_gen==sleep_pub_gen) { nq_raw_learn(cur_parked[i].w); any_raw_known=1; }
                            }
                            break;
                        }
                        if(!found) {
                            if(idle_polls>0) atomic_fetch_add_explicit(&nq_stat_idle_reset[0],1,memory_order_relaxed);
                            idle_polls=0; break;
                        }
                    }
                }
                if(cur_nparked) memcpy(parked,cur_parked,(size_t)cur_nparked*sizeof *parked);
                nparked=cur_nparked; prev_gpu_backed=all_gpu_backed;
                if(nq_doorbell_gen!=scan_doorbell || mtl_completed_fence()>nq_gpu_done_seen) {
                    atomic_fetch_add_explicit(&nq_stat_wake_recheck,1,memory_order_relaxed);
                    goto scan_again;
                }
                long poll_ns=nq_event_safety_poll_ns(nq_evt_on(),any_raw_known,all_gpu_backed,idle_polls);
                struct timespec tick={0,poll_ns};
                sleep_pub_gen=nq_event_pub_gen;
                nq_waiters++;
                int tw_rc=pthread_cond_timedwait_relative_np(&nq_cv,&nq_mu,&tick);
                nq_waiters--;
                just_woke=1;
                if(tw_rc==ETIMEDOUT) {
                    atomic_fetch_add_explicit(&nq_event_polls,1,memory_order_relaxed);
                    atomic_fetch_add_explicit(&nq_stat_wake_poll[nq_poll_tier(poll_ns)],1,memory_order_relaxed);
                    if(nq_evt_set()) nq_evt_timeout();
                    if(idle_polls<16) idle_polls++;
                } else {
                    atomic_fetch_add_explicit(&nq_stat_wake_sig,1,memory_order_relaxed);
                    if(nq_event_pub_gen!=sleep_pub_gen) {
                        if(idle_polls>0) atomic_fetch_add_explicit(&nq_stat_idle_reset[2],1,memory_order_relaxed);
                        idle_polls=0;
                    }
                }
            } else {
                idle_polls=0; nparked=0; prev_gpu_backed=0;
                if(nq_doorbell_gen!=scan_doorbell || mtl_completed_fence()>nq_gpu_done_seen) {
                    atomic_fetch_add_explicit(&nq_stat_wake_recheck,1,memory_order_relaxed);
                    goto scan_again;
                }
                sleep_pub_gen=nq_event_pub_gen;
                nq_waiters++;
                pthread_cond_wait(&nq_cv,&nq_mu);
                nq_waiters--;
                atomic_fetch_add_explicit(&nq_stat_wake_sig,1,memory_order_relaxed);
                just_woke=1;
            }
        }
        j->first=n->next; if(!j->first) j->last=NULL;
        nq_node *batch[NQ_COALESCE_MAX], *coal_free[NQ_COALESCE_MAX]; int nb=1, ncoal_free=0; nq_receipt *coal_rcpts=NULL; batch[0]=n;
        if(n->kind==NQ_COMMANDS && !n->nsignals && !j->receipt->fenced && !(n->has_dispatch || (n->op_flags & NQ_F_HAS_COPY_OR_TEX_MOD)) && !nq_test_held && nq_coalesce_on()) {
            uint64_t coal_nodes=0, coal_waits=0;
            while(nb<NQ_COALESCE_MAX) {
                nq_node *scan=j->first;
                while(scan && (scan->kind==NQ_SYNC || scan->kind==NQ_EVENT)) {
                    uint64_t wf=0; if(!nq_wait_ready_now(scan,&wf)) { scan=NULL; break; }
                    scan=scan->next;
                }
                if(!scan || scan->kind!=NQ_COMMANDS) break;
                if(scan->has_dispatch || (scan->op_flags & NQ_F_HAS_COPY_OR_TEX_MOD)) break;   // gate coalescing across compute/copy boundaries (b6840ba)
                while(j->first!=scan) {
                    nq_node *w=j->first; j->first=w->next; if(!j->first) j->last=NULL;
                    uint64_t wf=0; nq_wait_ready_now(w,&wf);
                    if(wf>q->physical) q->physical=wf;
                    if(w->wait_since) q->wait_passed=guest_ns();
                    q->wait_written=nvn_dirty_now();
                    nq_put_collect(w->receipt,&coal_rcpts);
                    nq_put_collect(w->next_receipt,&coal_rcpts);
                    if(ncoal_free<NQ_COALESCE_MAX) coal_free[ncoal_free++]=w; else nq_node_free(w);
                    coal_waits++;
                }
                j->first=scan->next; if(!j->first) j->last=NULL;
                batch[nb++]=scan; coal_nodes++;
                if(scan->nsignals) break;   // stop after a node with GPU event signals so any wait behind it sees its fence
            }
            if(coal_nodes) { atomic_fetch_add_explicit(&nq_stat_coal_nodes,coal_nodes,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_coal_waits,coal_waits,memory_order_relaxed); }
        }
        // Round-robin ready queues: a continually fed independent producer cannot starve another queue.
        if(q->next) { nq_queue **link=&nq_queues; while(*link!=q) link=&(*link)->next; *link=q->next; nq_queue *tail=nq_queues; while(tail->next) tail=tail->next; tail->next=q; q->next=NULL; }
        uint64_t wait_phys=0, wait_copy=0;   // a deferred acquire's own last present: its texture comes back before what follows replays (nq_snapshot_sync)
        if(n->kind==NQ_SYNC || n->kind==NQ_EVENT) {
            uint64_t f=nq_wait_fence(n);
            if(n->wait_present && n->receipt) { wait_phys=n->receipt->present; wait_copy=n->receipt->copy; }
            if(f>q->physical) q->physical=f;
        }
        if((n->kind==NQ_SYNC || n->kind==NQ_EVENT) && n->wait_since) q->wait_passed=guest_ns();   // the GPU could not start what follows before this either
        // What follows a wait may read what the game wrote before the wait passed, after its submit (a CPU write, then the event word it waits for): its writes' limit is then at least now
        if(n->kind==NQ_SYNC || n->kind==NQ_EVENT) q->wait_written=nvn_dirty_now();
        if(n->kind==NQ_FENCE) nq_publish(n->receipt,q->physical);
        uint64_t oldest=nq_oldest();   // this job is still at its queue's head
        pthread_mutex_unlock(&nq_mu);
        if(ncoal_free || coal_rcpts) nq_batch_release(coal_free,ncoal_free,coal_rcpts);
        if(wait_phys) mtl_present_wait_texture(wait_phys,wait_copy);   // as nvn_queue_present_wait: the present thread has taken it (a snapshot: its copy has run)
        uint64_t fence=0, present=0, copy=0;
        if(n->kind==NQ_COMMANDS || n->kind==NQ_PRESENT) {
            nq_sub_lock(1); void *pool=objc_autoreleasePoolPush();
            dm_host_work++; mtl_prepare(); dm_host_work--;
            mtl_prog_release_drain();   // programs a game thread re-set meanwhile (nvnProgramSetShaders): their old serials go now, under g_sub_mu
            if(rt && frame!=j->frame) nvn_rtw_tick(&nq_rtw,j->frame);
            gfx_enter(); nq_cost cost=nq_cost_begin(); mtl_pf_scope(1);
            if(frame!=j->frame) { frame=j->frame; mtl_set_frame(frame); }
            mtl_queue_activate(q->serial); mtl_set_queue_origin_lower_left(q->origin);
            if(n->kind==NQ_COMMANDS) {
                uint64_t handles[NQ_COALESCE_MAX];
                for(int bi=0;bi<nb;bi++) handles[bi]=(uintptr_t)batch[bi]->bytes;
                nvn_cap_submit(nb,handles);
                mtl_sub_begin(); mtl_pool_reap(oldest); mtl_sub_ready(j->submitted>q->wait_passed?j->submitted:q->wait_passed); mtl_sub_cpu_limit(j->written>q->wait_written?j->written:q->wait_written); nvn_ft_poll();
                g_exec_yield=nq_yield_on()?nq_sub_yield:NULL; nq_yield_last=0; nq_yield_skip=0;
                int last_disp=-1, last_ind=-1;
                for(int bk=nb-1;bk>=0 && (last_disp<0 || last_ind<0);bk--) {
                    if(last_disp<0 && batch[bk]->has_dispatch) last_disp=bk;
                    if(last_ind<0 && batch[bk]->has_ind_draw) last_ind=bk;
                }
                for(int bi=0;bi<nb;bi++) {
                    int rem_disp=bi<=last_disp, rem_ind=bi<=last_ind;
                    mtl_exec_has_dispatch(rem_disp);
                    mtl_exec_set_mdx_hint(rem_ind);
                    mtl_exec_rest(bi+1<nb ? handles+bi+1 : NULL, nb-bi-1);
                    mtl_exec(batch[bi]->bytes);
                    if(bi+1<nb) {
                        if(mtl_sub_can_coalesce(0)) {
                            mtl_sub_coalesce_step();
                        } else {
                            g_exec_yield=NULL; mtl_exec_has_dispatch(-1); mtl_exec_set_mdx_hint(1); mtl_exec_rest(NULL,0);
                            uint64_t split_f=mtl_sub_commit();
                            pthread_mutex_lock(&nq_mu); if(split_f>q->physical) q->physical=split_f; pthread_mutex_unlock(&nq_mu);
                            mtl_sub_begin(); mtl_pool_reap(oldest); mtl_sub_ready(j->submitted>q->wait_passed?j->submitted:q->wait_passed); mtl_sub_cpu_limit(j->written>q->wait_written?j->written:q->wait_written); nvn_ft_poll();
                            g_exec_yield=nq_yield_on()?nq_sub_yield:NULL;
                        }
                    }
                }
                g_exec_yield=NULL; mtl_exec_has_dispatch(-1); mtl_exec_set_mdx_hint(1); mtl_exec_rest(NULL,0);   // a waiting submit may take g_sub_mu between its commands (nq_sub_yield)
                int more_q=0;
                pthread_mutex_lock(&nq_mu);
                for(nq_queue *qq=nq_queues;qq && !more_q;qq=qq->next) if(qq->first && qq->first->first) more_q=1;
                pthread_mutex_unlock(&nq_mu);
                mtl_sub_depth_set(more_q);
                fence=mtl_sub_commit(); mtl_sub_cpu_limit(UINT64_MAX);
            } else {
                nvn_cap_present(&n->texture,n->crop);
                present=mtl_present(&n->texture,n->period,n->crop,&copy); mtl_tex_unpin(n->texture.serial);
                if(present) nvn_hold_ring_set(present,n->hold);
                // The layer's frame history (hle_vi.c) learns this frame's ticket in the present queue only now: until here vi::ListFrameHistory reports the frame queued. j->frame is
                // dm_nvn_frame_count() before the present's dump_frame counted it (hle_nvn.c), and the history numbers it after: +1. The ticket is the queue's own count, not
                // mtl_present's answer: in the background (mtl_present_discard) that is 0 and the count stays where it was, so the frame reads as the one before it, as it did when the
                // ticket was read at the game's call. One worker presents, under g_sub_mu, so the count is this present's
                { uint64_t pq,pd; mtl_present_progress(&pq,&pd); dm_vi_frame_ticket(j->frame+1,pq); }
            }
            mtl_pf_scope(0); nq_cost_end_role(cost,1); gfx_leave(); objc_autoreleasePoolPop(pool); pthread_mutex_unlock(&g_sub_mu);
            if(n->kind==NQ_COMMANDS) nq_spare_give_batch(batch,nb);
        }
        pthread_mutex_lock(&nq_mu); if(n->kind==NQ_PRESENT) { q->present=present; q->copy=copy; j->receipt->present=present; j->receipt->copy=copy; }
        if(fence) { q->physical=fence; uint64_t t0=0;
            for(int bi=0;bi<nb;bi++) if(batch[bi]->nsignals) { if(!t0) t0=now_ns(); for(unsigned i=0;i<batch[bi]->nsignals;i++) nq_event_issued(batch[bi]->signals[i].word,fence,batch[bi]->signals[i].mode,batch[bi]->signals[i].value); }
            if(t0) atomic_fetch_add_explicit(&nq_stat_event_ns,now_ns()-t0,memory_order_relaxed); }
        nq_receipt *done_rcpts=NULL;
        for(int bi=0;bi<nb;bi++) { nq_put_collect(batch[bi]->receipt,&done_rcpts); nq_put_collect(batch[bi]->next_receipt,&done_rcpts); }
        nq_wake(); pthread_mutex_unlock(&nq_mu);
        nq_batch_release(batch,nb,done_rcpts);
        uint64_t frames=nq_report_due(frame,&reported); if(frames) nq_report(frame,frames);
    }
    return NULL;
}
static void nq_start(void) { nq_yield_init(); nq_coalesce_init(); pthread_t t; if(pthread_create(&t,NULL,nq_worker,NULL)) die("NVN queue worker failed"); pthread_detach(t); }
static nq_node *nq_append(nq_job *j,unsigned kind) { nq_node *n=nq_node_new(); n->kind=kind; if(j->last) j->last->next=n; else j->first=n; j->last=n; return n; }
// A node's command copy grows by doubling (from 4 KB): growing 4 KB at a time took a reallocation for every 4 KB, each possibly a copy of all before it, under g_sub_mu.
// The size addition is checked before allocating (upstream 2a67900bf)
static __attribute__((noinline, cold)) void nq_grow(nq_node *n, size_t want) {
    size_t cap = n->capacity <= SIZE_MAX / 2 ? 2 * n->capacity : want;
    cap = cap < want ? want : cap;
    if (cap < 4096) cap = 4096;
    void *grown = realloc(n->bytes, cap);
    if (!grown) die("queue commands allocation failed");
    n->bytes = grown;
    n->capacity = cap;
}
static inline void nq_reserve(nq_node *n, size_t length) {
    if (length > SIZE_MAX - n->length) die("queue commands allocation overflow");
    if (n->length + length > n->capacity) nq_grow(n, n->length + length);
}
static void nq_bytes(nq_node *n, const void *bytes, size_t length) {
    nq_reserve(n, length);
    memcpy(n->bytes + n->length, bytes, length);
    n->length += length;
}
// Where a GPU event signal leaves the commands around it (profile key signal_events; DM_NVN_SIGNAL_EVENTS=node / split overrides it). node (the default, upstream's behaviour since
// issue #2112): the signal stays inside its node, which goes on to the next wait (WAIT_EVENT, WAIT_SYNC), FENCE_SYNC or the end of the submitted commands, and the node's signals publish in
// recorded order when the whole node completes: each still after every GPU write before it (post_run in nvn_mtl.m publishes the events last), only later. split (a fallback): the signal
// ends its command node, so the node's Metal submission ends there and the event publishes once the work before it completes. NieR:Automata follows each of its occlusion queries with a
// SignalEvent; split made its one command buffer about 850 Metal submissions a frame in its heavy scenes, each ending the open render pass, so the next query's draw reopened the 1080p depth
// target with a full load, store and entry barrier (dm/games/010056B015FE8000/README.md); BioShock Infinite's title screen went from 88 to 189 passes a frame (issue #2112). Waits still
// end a node, so a wait in the same job always finds the producer's node committed before it; a wait on another queue is released when this node is encoded (a WRITE signal) or lands (an
// ADD), not at the signal.
// A node holds at most one signal of each event word: a second signal of a word ends the node before it, as split does (with the same turn for the other queues, the NQ_FENCE node), so the earlier
// value is released when its own node is encoded. Kept in one node, only the word's last value was recorded at encode (nq_event_issued), and a wait on another queue for an earlier one (EQUAL 1
// before a WRITE of 2, or a reset to 0 before a count) was left to the release at publish (nq_event_publish), which only latches a wait already looked at: one looked at after the node landed
// found the last value and parked for good. NieR:Automata signals each word once per command buffer (622 signals on 622 words a frame), so its nodes are not split by this
static _Atomic int nq_signal_node=-1;   // 1 node, 0 split (a unit test may set it directly)
// DM_NVN_SIGNAL_EVENTS's value: 1 node, 0 split; unset or empty, dflt (the profile's). Any other value is logged and dflt taken: before, any value but split meant node (and before the issue
// #2112 merge, any value but node meant split), so Split, 0 or off silently chose the mode an A/B meant to leave
static int nq_signal_events_mode(const char *e,int dflt) {
    if(!e || !*e) return dflt;
    if(!strcmp(e,"node")) return 1;
    if(!strcmp(e,"split")) return 0;
    LOG("[nvn] DM_NVN_SIGNAL_EVENTS=%s is neither node nor split: the profile's signal_events (%s) is used",e,dflt?"node":"split");
    return dflt;
}
static int nq_signals_in_node(void) {
    int v=atomic_load_explicit(&nq_signal_node,memory_order_relaxed);
    if(v<0) { v=nq_signal_events_mode(getenv("DM_NVN_SIGNAL_EVENTS"),DM_GAME_SIGNAL_EVENTS_NODE);
        atomic_store_explicit(&nq_signal_node,v,memory_order_relaxed);
        LOG("[nvn] GPU event signals %s (profile key signal_events; DM_NVN_SIGNAL_EVENTS=node / split)",v?"publish when their command node completes: a signal does not end the node":"end their command node"); }
    return v;
}
// Whether a node already holds a signal of a word. A node of up to NQ_SIGNAL_SCAN signals is scanned; past that its words are marked in a thread-local nq_signal_words
// (word -> the node's mark, signal_set), so concurrent submits flatten without taking g_sub_mu. A mark is a number never given to another node on this thread, so the map is not cleared
// between nodes; it is emptied when it passes NQ_SIGNAL_WORDS words, and the current node's words are marked again. DM_NVN_EVENT_MAP=0 scans every node
enum { NQ_SIGNAL_SCAN=16, NQ_SIGNAL_WORDS=16384 };
static __thread nvn_hmap nq_signal_words; static __thread uint64_t nq_signal_mark;
static void nq_signal_mark_word(nq_node *n,volatile uint32_t *word) {
    if(!nq_signal_words.klen) nvn_hm_init(&nq_signal_words,8);
    nvn_hm_put(&nq_signal_words,&word,(void *)(uintptr_t)n->signal_set);
}
static int nq_signal_on(const nq_node *n,const uint8_t *a) {
    volatile uint32_t *word; memcpy(&word,a,8);
    if(n->signal_set) return (uintptr_t)nvn_hm_get(&nq_signal_words,&word)==n->signal_set;
    for(unsigned i=0;i<n->nsignals;i++) if(n->signals[i].word==word) return 1;
    return 0;
}
static void nq_signal_add(nq_node *n,const uint8_t *a) {
    if(!n->signals_cap && nq_pooled()) { n->signals=&n->signal0; n->signals_cap=1; }
    if(n->nsignals==n->signals_cap) {
        // inline: the one signal is in signal0 (nq_pooled), which the new array takes as its first; asked once, so the copy goes with the malloc (clang's analyzer cannot carry a pointer
        // comparison from one test to the next, and took the malloc without the copy)
        int inline_one=n->signals==&n->signal0;
        unsigned cap=n->signals_cap>1?n->signals_cap*2:4; struct nq_signal *grown=inline_one?malloc(cap*sizeof *grown):realloc(n->signals,cap*sizeof *grown);   // NOLINT(bugprone-suspicious-realloc-usage): allocation failure aborts
        if(!grown) die("queue signal allocation failed");
        if(inline_one) grown[0]=n->signal0;
        n->signals=grown; n->signals_cap=cap;
    }
    struct nq_signal *g=&n->signals[n->nsignals++]; memcpy(&g->word,a,8); memcpy(&g->mode,a+8,4); memcpy(&g->value,a+12,4);
    if(n->signal_set) nq_signal_mark_word(n,g->word);
    else if(n->nsignals>NQ_SIGNAL_SCAN && nq_event_map_on()) {
        if(nq_signal_words.n>NQ_SIGNAL_WORDS) nvn_hm_clear(&nq_signal_words,NULL);
        n->signal_set=++nq_signal_mark;
        for(unsigned i=0;i<n->nsignals;i++) nq_signal_mark_word(n,n->signals[i].word);
    }
}
static void nq_end(nq_job *j) { if(j->last && j->last->kind==NQ_COMMANDS && !j->last->closed) { op_hdr end={OP_END,8}; nq_bytes(j->last,&end,8); j->last->closed=1; } }
// One record of a recording, copied into the job (its object pointers snapshotted); waits and fences cut the job. A signal does not by default (nq_signals_in_node): its value is published
// when the commands it is among complete (mtl_sub_event), and a wait on it is ordered by that value or, while it is in flight, by the fence of those commands (nq_event_write), so the node
// keeps every signal it records. Each node is a Metal command buffer of its own, so a cut ends the open render pass: BioShock Infinite signals an event per occlusion query, and a cut
// at each took its title screen from 88 to 189 passes a frame and from 734 MB to 2.58 GB of attachment loads (issue #2112); NieR:Automata's heavy scenes made about 850 Metal submissions
// a frame. A second signal of a word already in the node still cuts it (nq_signal_on)
// Push*ConstantsDeferred (OP_PUSH_CONST_PTR, hle_nvn.c push_const_ptr): NVN2's driver reads the bytes when the queue processes the command buffer at submit, so they are read here, on
// the submitting thread, and go into the job as the immediate push they stand for (OP_PUSH_CONST, the bytes inline). Read at replay instead, they raced the game: the replay runs later
// on its own thread, and a game writing the next submit's bytes right after this submit had them drawn by this one. A record outside the host's blocks is dropped (the recorder refuses those)
static void nq_push_ptr(nq_job *j,const uint8_t *a,op_hdr h) {
    p_push_const_ptr r; if(h.size<8+sizeof r) return; memcpy(&r,a,sizeof r);
    if(!r.src || r.size<4 || r.size>DMSH_PUSH_SIZE || (uint32_t)r.offset+r.size>DMSH_PUSH_BLOCKS*DMSH_PUSH_SIZE) return;
    _Alignas(8) uint8_t rec[8+sizeof(p_push_const)+DMSH_PUSH_SIZE+8]; uint32_t sz=(uint32_t)((8+sizeof(p_push_const)+r.size+7)&~(size_t)7);
    op_hdr o={OP_PUSH_CONST,sz}; p_push_const pc={.compute=r.compute,.offset=r.offset,.size=r.size}; memcpy(rec,&o,8); memcpy(rec+8,&pc,sizeof pc);
    memcpy(rec+8+sizeof pc,(const void *)(uintptr_t)r.src,r.size);
    size_t used=8+sizeof pc+r.size; if(used<sz) memset(rec+used,0,sz-used);
    nq_node *n=j->last; if(!n || n->kind!=NQ_COMMANDS || n->closed) { n=nq_append(j,NQ_COMMANDS); nq_spare_take(n); }
    nq_bytes(n,rec,sz);
}
static void nq_record_one(nq_job *j,const uint8_t *p,op_hdr h) {
    const uint8_t *a=p+8;
    if(h.op==OP_PUSH_CONST_PTR) { nq_push_ptr(j,a,h); return; }
    if(h.op==OP_END || h.op==OP_JUMP || h.op==OP_CALL) die("NVN command list: a %s record inside a recording's piece at %p",h.op==OP_END?"END":h.op==OP_JUMP?"JUMP":"CALL",(const void *)p);
    if(h.op==OP_WAIT_EVENT || h.op==OP_WAIT_SYNC || h.op==OP_FENCE_SYNC) {
        nq_end(j); nq_node *n=nq_append(j,h.op==OP_WAIT_EVENT?NQ_EVENT:h.op==OP_WAIT_SYNC?NQ_SYNC:NQ_FENCE);
        if(h.op==OP_WAIT_EVENT) { memcpy(&n->event,a,8); memcpy(&n->mode,a+8,4); memcpy(&n->value,a+12,4); }
        else { memcpy(&n->sync_source,a,8); if(h.op==OP_FENCE_SYNC) n->receipt=nq_new(); }
    } else {
        nq_node *n=j->last;
        if(h.op==OP_SIGNAL_EVENT && n && n->kind==NQ_COMMANDS && !n->closed && nq_signal_on(n,a)) { nq_end(j); nq_append(j,NQ_FENCE)->receipt=nq_new(); n=j->last; }   // one signal of a word per node (nq_signals_in_node)
        if(!n || n->kind!=NQ_COMMANDS || n->closed) { n=nq_append(j,NQ_COMMANDS); nq_spare_take(n); }
        size_t offset=n->length; nq_bytes(n,p,h.size); if(!n->bytes) die("queue commands: a record of %u bytes",h.size);
        if(h.op==OP_DISPATCH) n->has_dispatch=1;
        if(!n->has_ind_draw && nq_op_has_ind_draw(p,h)) n->has_ind_draw=1;
        n->op_flags |= nq_op_flags(h.op);
        if(!cap_rec_fields(h.op,n->bytes+offset+8,h.size,&nq_snapshot_ops,j)) die("queue snapshot: unknown command %u",h.op);
        if(h.op==OP_SIGNAL_EVENT) { nq_signal_add(n,a); if(!nq_signals_in_node()) { nq_end(j); nq_append(j,NQ_FENCE)->receipt=nq_new(); } }   // see nq_signals_in_node
    }
}
// A compact record (nvn_obj.h OPC_*) goes into the job as the canonical records it stands for
static void nq_record(nq_job *j,const uint8_t *p,op_hdr h) {
    if(!rec_compact(h.op)) { nq_record_one(j,p,h); return; }
    uint8_t x[REC_EXPAND_MAX] __attribute__((aligned(8))); size_t n=rec_expand(p,x);
    for(size_t o=0;o<n;) { op_hdr c; memcpy(&c,x+o,8); nq_record_one(j,x+o,c); o+=c.size; }
}
// DM_NVN_NQ_BULK (default; upstream NXNative 6ccaca8e2, slice 1 of PR #3344): a run of records that nq_record_one would only copy goes into the node in one copy, and a run of compact
// records is expanded straight into the node, not into a buffer on the stack and then record by record. A plain record is one whose cap_rec_fields walk names no object the queue
// snapshots (CAP_K_PROG / CAP_K_TEX: nq_snapshot_object) and that neither cuts the job (waits, fences, signals: nq_signals_in_node stays on that path) nor is refused there (END, JUMP,
// CALL; OP_MULTI_DRAW's and OP_BIND_VBUF's fields are checked there: the recorder never makes a bad one, and a recorded-over piece's still dies as before). The list is NX 18's own op list (upstream's 65-op mask has five ops NX 18 lacks and orders OP_DEPTH_BOUNDS last); t_nvn walks every op
// through cap_rec_fields to check it. OP_PUSH_CONST_PTR is special: its bytes are read at submit (nq_push_ptr). =0: every record through nq_record, as before
_Static_assert(OP_COUNT_ == 61 && OP_COUNT_ <= 64, "nvn_queue.inc: a record op was added or removed: decide whether NQ_SPECIAL takes it");
#define NQ_SPECIAL ((1ull << OP_END) | (1ull << OP_JUMP) | (1ull << OP_CALL) | (1ull << OP_WAIT_EVENT) | (1ull << OP_WAIT_SYNC) | (1ull << OP_FENCE_SYNC) | (1ull << OP_SIGNAL_EVENT) | \
                    (1ull << OP_SET_RT) | (1ull << OP_BIND_PROGRAM) | (1ull << OP_COPY_B2T) | (1ull << OP_COPY_T2B) | (1ull << OP_COPY_T2T) | (1ull << OP_CLEAR_TEX) | (1ull << OP_DLSS) | \
                    (1ull << OP_MULTI_DRAW) | (1ull << OP_BIND_VBUF) | (1ull << OP_PUSH_CONST_PTR))
// W63-3: Pure state ops carry neither dispatches, indirect draws, clears, copies, nor snapshotted objects:
// contiguous runs bulk-copy in a tight inner loop without per-record flag/indirect classification.
#define NQ_PURE_STATE ((1ull << OP_SCISSOR) | (1ull << OP_BIND_STATE) | (1ull << OP_BIND_VATTR) | (1ull << OP_BIND_VSTREAM) |                        (1ull << OP_BIND_VBUF1) | (1ull << OP_BIND_UBO) | (1ull << OP_BIND_UBO_SMALL) | (1ull << OP_BIND_SSBO) |                        (1ull << OP_BIND_TEX) | (1ull << OP_BIND_TEX1) | (1ull << OP_BIND_SAMP) | (1ull << OP_BIND_IMG) |                        (1ull << OP_STENCIL) | (1ull << OP_POLY_OFFSET) | (1ull << OP_VIEWPORTS) | (1ull << OP_DEPTH_RANGE) |                        (1ull << OP_DEPTH_CLAMP) | (1ull << OP_DEPTH_BOUNDS) | (1ull << OP_LINE_WIDTH) | (1ull << OP_VP_SWIZZLE) |                        (1ull << OP_BLEND_COLOR) | (1ull << OP_ALPHA_REF) | (1ull << OP_PUSH_CONST) | (1ull << OP_PRIM_RESTART) |                        (1ull << OP_RAST_DISCARD))
static inline int nq_pure_state_op(uint32_t op) { return op < OP_COUNT_ && ((NQ_PURE_STATE >> op) & 1); }
static inline int nq_plain_op(uint32_t op) { return op < OP_COUNT_ && !(NQ_SPECIAL >> op & 1); }   // a compact record's op has its arguments above bit 8: never plain
// Plain ops need no per-record check; OP_BIND_VBUF and OP_MULTI_DRAW carry no queue-snapshotted objects and stay in the contiguous bulk-copy run when their payload passes cap_rec_fields's bounds checks (malformed records fall through to nq_record_one and die identically).
static inline int nq_bulk_copy_ok(uint32_t op, const uint8_t *p, uint32_t size) {
    if (__builtin_expect(nq_plain_op(op), 1)) return 1;
    if (op == OP_BIND_VBUF) {
        uint64_t plen = size >= 8 ? (uint64_t)(size - 8) : 0;
        if (__builtin_expect(plen < 8, 0)) return 0;
        int32_t n; memcpy(&n, p + 12, 4);
        return (uint32_t)n <= 16u && (uint64_t)offsetof(p_bind_vbuf, r) + 16ull * (uint64_t)n <= plen;
    }
    if (op == OP_MULTI_DRAW) {
        uint64_t plen = size >= 8 ? (uint64_t)(size - 8) : 0;
        if (__builtin_expect(plen < sizeof(p_multi_draw), 0)) return 0;
        p_multi_draw m; memcpy(&m, p + 8, sizeof m);
        if (m.max <= 0 || m.itype < -1 || m.itype > 2) return 0;
        uint64_t width = m.itype < 0 ? 16 : 20;
        uint64_t stride = m.stride < 0 ? 0ull - (uint64_t)m.stride : (uint64_t)m.stride, span;
        if (__builtin_mul_overflow((uint64_t)(m.max - 1), stride, &span) || span > UINT64_MAX - width) return 0;
        uint64_t back = m.stride < 0 ? span : 0;
        return m.ind >= back;
    }
    return 0;
}
static _Atomic int nq_bulk=-1;   // a unit test may set it directly
static int nq_bulk_on(void) { int v=atomic_load_explicit(&nq_bulk,memory_order_relaxed); if(v<0) { const char *e=getenv("DM_NVN_NQ_BULK"); v=!(e && !strcmp(e,"0")); if(!v) LOG("DM_NVN_NQ_BULK=0: every NVN record is copied into the queue one by one, as before"); atomic_store_explicit(&nq_bulk,v,memory_order_relaxed); } return v; }
// The job's open command node, made (with a size-hinted spare command copy) if there is none, as nq_record_one makes it
static inline nq_node *nq_open_commands_hint(nq_job *j,size_t hint) { nq_node *n=j->last; if(__builtin_expect(!n || n->kind!=NQ_COMMANDS || n->closed,0)) { n=nq_append(j,NQ_COMMANDS); nq_spare_take_hint(n,hint); } return n; }
static nq_node *nq_open_commands(nq_job *j) { return nq_open_commands_hint(j,0); }
// A handle is the recording's control list (nvn_obj.h ctl_e): its pieces of records, its links to more control memory. Calls were copied in when they were recorded.
// A piece runs what its command memory holds at submit, as the GPU runs a command set's bytes: the records that fit in it (nvn_piece_record). A game may record over a called
// recording before the list that calls it is submitted (docs/reference/nvn-objects.md, "A called recording recorded over before its caller is submitted")
static void nq_flatten(nq_job *j,const uint8_t *list) {
    const int bulk=nq_bulk_on(), sig_node=nq_signals_in_node();
    uint64_t bulk_runs=0, bulk_recs=0;
    nq_node *cur=j->last; if(cur && (cur->kind!=NQ_COMMANDS || cur->closed)) cur=NULL;
    for(const uint8_t *e=list;;e+=8) {
        uint64_t v; memcpy(&v,e,8); unsigned k=ctl_kind(v);
        if(!__builtin_expect(k==CTL_CHUNK,1)) {
            if(k==CTL_LINK) { e=ctl_addr(v)-8; continue; }
            if(k==CTL_SYNC) {
                uint8_t rec[16]; op_hdr h={ctl_len(v)==CTL_SYNC_WAIT ? OP_WAIT_SYNC : OP_FENCE_SYNC, 16};
                const void *s=ctl_addr(v);
                memcpy(rec,&h,8); memcpy(rec+8,&s,8);
                nq_record_one(j,rec,h);
                cur=j->last; if(cur && (cur->kind!=NQ_COMMANDS || cur->closed)) cur=NULL;
                if(v&CTL_LAST) break;
                continue;
            }
            die("NVN command list %p: corrupt control entry %#llx at %p",(const void *)list,(unsigned long long)v,(const void *)e);
        }
        const uint8_t *p=ctl_addr(v),*pe=p+ctl_chunk_bytes(v); op_hdr h;
        if(!bulk) { while(nvn_piece_record(list,v,p,pe,&h)) { nq_record(j,p,h); p+=h.size; } cur=NULL; }
        else for(int have=nvn_piece_record(list,v,p,pe,&h);have;) {
            if(nq_bulk_copy_ok(h.op,p,h.size)) {   // a run of plain (and validated bulk-safe) records: one copy
                const uint8_t *run=p; uint64_t rc=0; uint8_t has_disp=0, has_ind=0, oflags=0;
                do {
                    if(__builtin_expect(nq_pure_state_op(h.op),1)) {   // W63-3: fused pure state-op run fast path
                        do { p+=h.size; rc++; have=nvn_piece_record(list,v,p,pe,&h); } while(have && nq_pure_state_op(h.op));
                        if(!have || !nq_bulk_copy_ok(h.op,p,h.size)) break;
                    }
                    if(h.op==OP_DISPATCH) has_disp=1;
                    else if(!has_ind && nq_op_has_ind_draw(p,h)) has_ind=1;
                    oflags |= nq_op_flags(h.op);
                    p+=h.size; rc++; have=nvn_piece_record(list,v,p,pe,&h);
                } while(have && nq_bulk_copy_ok(h.op,p,h.size));
                if(!cur) { size_t rem=(size_t)(pe-run); cur=nq_open_commands_hint(j,sig_node ? rem+rem/2 : 0); }
                nq_bytes(cur,run,(size_t)(p-run));
                if(has_disp) cur->has_dispatch=1;
                if(has_ind) cur->has_ind_draw=1;
                if(oflags) cur->op_flags |= oflags;
                bulk_runs++; bulk_recs+=rc;
            } else if(rec_compact(h.op)) {   // a run of compact records: expanded in place (rec_expand writes what it wrote to the stack before)
                if(!cur) { size_t rem=(size_t)(pe-p); cur=nq_open_commands_hint(j,sig_node ? rem+rem/2 : 0); }
                size_t len=cur->length, cap=cur->capacity; uint8_t *bytes=cur->bytes;
                uint64_t rc=0; uint8_t has_ind=0;
                do {
                    if(__builtin_expect(cap-len<REC_EXPAND_MAX,0)) { cur->length=len; nq_reserve(cur,REC_EXPAND_MAX); bytes=cur->bytes; cap=cur->capacity; }
                    uint32_t cop=h.op&0xff;
                    if(__builtin_expect(cop==OPC_DRAW_IND || cop==OPC_DRAW_IDX_IND,0)) has_ind=1;
                    len+=rec_expand(p,bytes+len); p+=h.size; rc++; have=nvn_piece_record(list,v,p,pe,&h);
                } while(have && rec_compact(h.op));
                cur->length=len;
                if(has_ind) cur->has_ind_draw=1;
                bulk_runs++; bulk_recs+=rc;
            } else if(h.op==OP_BIND_PROGRAM && h.size>=16) {   // hot special op: inline copy + program snapshot without cap_rec_fields switch
                if(!cur) { size_t rem=(size_t)(pe-p); cur=nq_open_commands_hint(j,sig_node ? rem+rem/2 : 0); }
                size_t offset=cur->length; nq_bytes(cur,p,h.size);
                uint64_t field; memcpy(&field,cur->bytes+offset+8,8);
                if(field) { nq_snapshot_object(j,CAP_K_PROG,&field,cur->bytes+offset+8,h.size-8); memcpy(cur->bytes+offset+8,&field,8); }
                p+=h.size; have=nvn_piece_record(list,v,p,pe,&h);
            } else if(h.op==OP_SET_RT && h.size>=8+offsetof(p_set_rt,depth)+8) {   // hot special op: inline copy + active render-target texture snapshots
                int32_t nc; memcpy(&nc,p+8,4);
                if(__builtin_expect((uint32_t)nc<=8u,1)) {
                    if(!cur) { size_t rem=(size_t)(pe-p); cur=nq_open_commands_hint(j,sig_node ? rem+rem/2 : 0); }
                    size_t offset=cur->length; nq_bytes(cur,p,h.size);
                    uint8_t *pl=cur->bytes+offset+8; uint32_t plen=h.size-8;
                    for(int i=0;i<nc;i++) {
                        size_t co=offsetof(p_set_rt,color)+8*(size_t)i;
                        uint64_t field; memcpy(&field,pl+co,8);
                        if(field) { nq_snapshot_object(j,CAP_K_TEX,&field,pl,plen); memcpy(pl+co,&field,8); }
                    }
                    uint64_t dfield; memcpy(&dfield,pl+offsetof(p_set_rt,depth),8);
                    if(dfield) { nq_snapshot_object(j,CAP_K_TEX,&dfield,pl,plen); memcpy(pl+offsetof(p_set_rt,depth),&dfield,8); }
                    p+=h.size; have=nvn_piece_record(list,v,p,pe,&h);
                } else {
                    nq_record_one(j,p,h); p+=h.size; have=nvn_piece_record(list,v,p,pe,&h);
                    cur=j->last; if(cur && (cur->kind!=NQ_COMMANDS || cur->closed)) cur=NULL;
                }
            } else {
                nq_record_one(j,p,h); p+=h.size; have=nvn_piece_record(list,v,p,pe,&h);
                cur=j->last; if(cur && (cur->kind!=NQ_COMMANDS || cur->closed)) cur=NULL;
            }
        }
        if(v&CTL_LAST) break;
    }
    if(bulk_runs) { atomic_fetch_add_explicit(&nq_stat_bulk_runs,bulk_runs,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_bulk_recs,bulk_recs,memory_order_relaxed); }
}
// Decouple nvn_queue_submit's command-buffer flatten from g_sub_mu (DM_NVN_FLATTEN_UNLOCKED=0 restores the legacy locked flatten + DM_NVN_SUB_YIELD path).
// mtl_prepare() still runs once under g_sub_mu (nq_prepared); nq_spare[], g_prog_pins, prog_key, and nq_sig_pool each use their own fine-grained locks.
static _Atomic int nq_prepared;
static _Atomic int nq_flatten_unlocked=-1;
static int nq_flatten_unlocked_on(void) {
    int v=atomic_load_explicit(&nq_flatten_unlocked,memory_order_relaxed);
    if(v<0) { const char *e=getenv("DM_NVN_FLATTEN_UNLOCKED"); v=!(e && !strcmp(e,"0")); if(!v) LOG("[nvn] command-buffer flatten takes g_sub_mu (DM_NVN_FLATTEN_UNLOCKED=0)"); atomic_store_explicit(&nq_flatten_unlocked,v,memory_order_relaxed); }
    return v;
}
// Submissions enqueued so far, in enqueue order (nq_mu): a job's seq. nvnMemoryPoolFinalize notes the count (nvn_queue_seq); the replay tells nvn_mtl.m the oldest job not done at each
// submission it begins (mtl_pool_reap), so a finalized pool stays findable until the first submission after its Finalize has been replayed
static _Atomic uint64_t nq_seq;
uint64_t nvn_queue_seq(void) { return atomic_load_explicit(&nq_seq,memory_order_acquire); }
static void nq_enqueue(nq_queue *q,nq_job *j) { j->seq=atomic_fetch_add_explicit(&nq_seq,1,memory_order_acq_rel)+1; if(q->last) q->last->next=j; else q->first=j; q->last=j; nq_put(q->tail); q->tail=j->receipt; q->tail->refs++; nq_doorbell_gen++; nq_wake(); }
void nvn_queue_submit(queue_t *q,int count,const uint64_t *handles) {
    pthread_once(&nq_once,nq_start); nq_job *j=nq_job_alloc(); j->receipt=nq_new();
    j->objects.klen=16; j->frame=dm_nvn_frame_count(); j->submitted=guest_ns();
    nq_cost copy;
    if(nq_flatten_unlocked_on()) {
        if(!atomic_load_explicit(&nq_prepared,memory_order_acquire)) {
            nq_sub_lock(0);
            if(!atomic_load_explicit(&nq_prepared,memory_order_relaxed)) { void *pool=objc_autoreleasePoolPush(); dm_host_work++; mtl_prepare(); dm_host_work--; objc_autoreleasePoolPop(pool); atomic_store_explicit(&nq_prepared,1,memory_order_release); }
            pthread_mutex_unlock(&g_sub_mu);
        }
        nq_cost cost=nq_cost_begin();
        void *fpool=objc_autoreleasePoolPush();
        for(int i=0;i<count;i++) nq_flatten(j,(const uint8_t *)(uintptr_t)handles[i]); nq_end(j);
        copy=nq_cost_end(cost);
        int waits=0; for(nq_node *node=j->first;node;node=node->next) waits|=node->kind==NQ_EVENT || node->kind==NQ_SYNC;
        if(__builtin_expect(mtl_tex_advise_pending(),0))
            for(nq_node *node=j->first;node;node=node->next)
                if(node->kind==NQ_COMMANDS && node->length) mtl_tex_submit_advise(node->bytes,node->length);
        objc_autoreleasePoolPop(fpool);
        atomic_fetch_add_explicit(&nq_stat_submits,1,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_copy_wall_ns,copy.wall,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_copy_cpu_ns,copy.cpu,memory_order_relaxed);
        nvn_cap_queue(q->serial,waits);
    } else {
        // Legacy path (DM_NVN_FLATTEN_UNLOCKED=0): holds g_sub_mu during flatten (with mid-node lending via DM_NVN_SUB_YIELD).
        nq_sub_lock(0); void *pool=objc_autoreleasePoolPush(); dm_host_work++; mtl_prepare(); dm_host_work--; nq_cost cost=nq_cost_begin();
        for(int i=0;i<count;i++) nq_flatten(j,(const uint8_t *)(uintptr_t)handles[i]); nq_end(j);
        copy=nq_cost_end(cost);
        int waits=0; for(nq_node *node=j->first;node;node=node->next) waits|=node->kind==NQ_EVENT || node->kind==NQ_SYNC;
        if(__builtin_expect(mtl_tex_advise_pending(),0))
            for(nq_node *node=j->first;node;node=node->next)
                if(node->kind==NQ_COMMANDS && node->length) mtl_tex_submit_advise(node->bytes,node->length);
        objc_autoreleasePoolPop(pool); pthread_mutex_unlock(&g_sub_mu);
        atomic_fetch_add_explicit(&nq_stat_submits,1,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_copy_wall_ns,copy.wall,memory_order_relaxed); atomic_fetch_add_explicit(&nq_stat_copy_cpu_ns,copy.cpu,memory_order_relaxed);
        nvn_cap_queue(q->serial,waits);
    }
    pthread_mutex_lock(&nq_mu);
    for(nq_node *node=j->first;node;node=node->next) if(node->sync_source) {
        if(node->kind==NQ_FENCE) nq_set_sync((sync_t *)node->sync_source,node->receipt); else nq_snapshot_sync(node,node->sync_source);
        node->sync_source=NULL;
    }
    j->written=nvn_dirty_now();   // the game's writes up to its submit: those its commands may read (nvn_mtl.m reup_defer)
    nq_enqueue(nq_get(q),j); pthread_mutex_unlock(&nq_mu);
}
// The window retains this logical receipt until it reacquires or finalizes that image.
// Only replay turns it into a physical display ticket; present never waits on the guest thread.
uint64_t nvn_queue_present(queue_t *q,const tex_t *t,double period,const int crop[4],uint8_t hold) {
    nvn_cap_queue(q->serial,0);
    pthread_once(&nq_once,nq_start); nq_job *j=nq_job_alloc();
    j->receipt=nq_new(); j->frame=dm_nvn_frame_count(); nq_node *n=nq_append(j,NQ_PRESENT);
    n->texture=*t; mtl_tex_pin(t->serial); n->period=period; n->hold=hold; if(crop) memcpy(n->crop,crop,sizeof n->crop);
    pthread_mutex_lock(&nq_mu); j->receipt->refs++; uint64_t ticket=(uintptr_t)j->receipt;
    nq_enqueue(nq_get(q),j); pthread_mutex_unlock(&nq_mu); return ticket;
}
void nvn_queue_test_hold(int on) { pthread_mutex_lock(&nq_mu); nq_test_held=on; nq_doorbell_gen++; nq_wake(); pthread_mutex_unlock(&nq_mu); }
void nvn_queue_present_release(uint64_t ticket) {
    if(!ticket) return; pthread_mutex_lock(&nq_mu); nq_put((nq_receipt *)(uintptr_t)ticket); pthread_mutex_unlock(&nq_mu);
}
void nvn_queue_present_ref(uint64_t ticket) {
    if(!ticket) return; pthread_mutex_lock(&nq_mu); ((nq_receipt *)(uintptr_t)ticket)->refs++; pthread_mutex_unlock(&nq_mu);
}
void nvn_sync_set_present(sync_t *s,uint64_t ticket) {
    nq_receipt *r=(nq_receipt *)(uintptr_t)ticket; pthread_mutex_lock(&nq_mu);
    if(r->published) { nq_sync_drop(s); s->fenced=2; s->fence=r->fence; }   // replayed: the GPU fence it ended at, waited as an acquire sync
    else nq_set_sync(s,r);   // not yet: SyncWait and QueueWaitSync wait for its replay first, then its fence
    pthread_mutex_unlock(&nq_mu);
}
void nvn_queue_present_wait(uint64_t ticket) {
    if(!ticket) return; nq_receipt *r=(nq_receipt *)(uintptr_t)ticket;
    pthread_mutex_lock(&nq_mu);
    if(!r->published) { pthread_mutex_unlock(&nq_mu); nvn_acquire_block(); pthread_mutex_lock(&nq_mu); }   // it blocks: inside an acquire, the acquiring guest thread gives its core away (hle_nvn.c; not under this lock)
    while(!r->published) { nq_waiters++; pthread_cond_wait(&nq_cv,&nq_mu); nq_waiters--; } uint64_t physical=r->present, copy=r->copy; pthread_mutex_unlock(&nq_mu);
    if(physical) mtl_present_wait_texture(physical,copy);   // the texture's next acquire: a snapshot's copy, else the present itself
}
void nvn_queue_fence(queue_t *q,sync_t *s) {
    pthread_mutex_lock(&nq_mu); nq_queue *p=nq_get(q);
    if(p->tail) { p->tail->fenced=1; nq_set_sync(s,p->tail); } else { nq_sync_drop(s); s->fenced=1; s->fence=p->physical; }
    pthread_mutex_unlock(&nq_mu);
}
// The GPU fence a queue receipt's sync (fenced 3) stands for once the replay has published it, else 0 (hle_nvn.c sync_wait_plain: a zero-timeout poll's fence, DM_NVN_SYNCPOLL_WAKE)
uint64_t nvn_sync_published_fence(const sync_t *s) {
    uint64_t fence=0; pthread_mutex_lock(&nq_mu);
    if(s->fenced==3) { nq_receipt *r=(nq_receipt *)(uintptr_t)s->fence; if(r->published) fence=r->fence; }
    pthread_mutex_unlock(&nq_mu); return fence;
}
int nvn_sync_wait(const sync_t *s,uint64_t timeout) {
    uint64_t start=now_ns(),fence=0; int blk=0; pthread_mutex_lock(&nq_mu);
    while(!nq_sync_encoded(s,&fence)) {
        uint64_t elapsed=now_ns()-start; if(timeout!=UINT64_MAX && elapsed>=timeout) { pthread_mutex_unlock(&nq_mu); return 0; }
        if(!blk) { blk=1; pthread_mutex_unlock(&nq_mu); nvn_acquire_block(); pthread_mutex_lock(&nq_mu); continue; }   // it blocks until the replay has encoded the work: inside the game's nvnQueueFinish or nvnSyncWait the guest thread gives its core away (hle_nvn.c; not under this lock)
        nq_waiters++;
        if(timeout==UINT64_MAX) pthread_cond_wait(&nq_cv,&nq_mu);
        else { uint64_t left=timeout-elapsed; struct timespec ts={(time_t)(left/1000000000ull),(long)(left%1000000000ull)}; pthread_cond_timedwait_relative_np(&nq_cv,&nq_mu,&ts); }
        nq_waiters--;
    }
    pthread_mutex_unlock(&nq_mu); uint64_t elapsed=now_ns()-start;
    return mtl_wait(fence,timeout==UINT64_MAX?timeout:elapsed>=timeout?0:timeout-elapsed);
}
void nvn_queue_wait_sync(queue_t *q,const sync_t *s) {
    nvn_cap_queue(q->serial,1);
    pthread_once(&nq_once,nq_start); nq_job *j=nq_job_alloc(); j->receipt=nq_new();
    pthread_mutex_lock(&nq_mu); nq_snapshot_sync(nq_append(j,NQ_SYNC),s); nq_enqueue(nq_get(q),j); pthread_mutex_unlock(&nq_mu);
}
void nvn_queue_finish(queue_t *q) { sync_t s={0}; nvn_queue_fence(q,&s); nvn_sync_wait(&s,UINT64_MAX); nvn_sync_release(&s);
    pthread_mutex_lock(&nq_mu); nq_queue *p=nq_get(q); uint64_t present=p->present, copy=p->copy; pthread_mutex_unlock(&nq_mu);
    if(present) mtl_present_wait_texture(present,copy);   // a snapshot present: its copy has run, not the screen (the display link would pace a game that finishes every frame)
}
void nvn_queue_forget(queue_t *q) { nvn_queue_finish(q); pthread_mutex_lock(&nq_mu); nq_queue **p=&nq_queues; while(*p && (*p)->serial!=q->serial) p=&(*p)->next; if(*p) { nq_queue *old=*p; *p=old->next; nq_put(old->tail); free(old); } pthread_mutex_unlock(&nq_mu); }
