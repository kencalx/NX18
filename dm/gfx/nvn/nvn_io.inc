// P1-6: Metal MTLIOCommandQueue Direct NVMe-to-GPU Streaming Engine.
// Streams raw uncompressed spans (RomFS.img raw entries/blocks and persistent TexAneNet disk slabs)
// directly from APFS/NVMe into MTLStorageModePrivate MTLBuffers and MTLTextures with zero CPU staging,
// synchronized directly on Metal 4 g_q4 via MTLSharedEvent + rec_queue_block([g_q4 waitForEvent:value:]).
#ifndef NX_NVN_IO_INC
#define NX_NVN_IO_INC

#include <fcntl.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    MTL_IO_FILES_MAX = 8,
    MTL_IO_PROV_MAX = 64,
    TEX_ANE_SLAB_MAX_ENTS = 512,
    TEX_ANE_SLAB_MAX_BYTES = (128u << 20),
    TEX_ANE_SLAB_ALIGN = 4096u
};

typedef struct {
    char *path;
    const void *img_key;
    uint64_t max_off;
    uint64_t fingerprint;
    __strong id<MTLIOFileHandle> handle;
} mtl_io_file_slot_t;

typedef struct {
    uintptr_t guest_va;
    size_t len;
    const void *img_key;
    uint64_t file_off;
    uint64_t dirty_stamp;
    uint8_t head16[16];
    uint8_t tail16[16];
} mtl_io_prov_ent_t;

typedef struct {
    uint64_t hash;
    uint32_t w;
    uint32_t h;
    uint64_t file_off;
    uint32_t bytes;
} tex_ane_slab_ent_t;

DM_LINE(_Atomic uint64_t, g_mtl_io_loads, 0);
#define g_mtl_io_loads (g_mtl_io_loads_line_.g_mtl_io_loads)
DM_LINE(_Atomic uint64_t, g_mtl_io_bytes, 0);
#define g_mtl_io_bytes (g_mtl_io_bytes_line_.g_mtl_io_bytes)
DM_LINE(_Atomic uint64_t, g_mtl_io_val, 0);
#define g_mtl_io_val (g_mtl_io_val_line_.g_mtl_io_val)
DM_LINE(_Atomic uint64_t, g_tex_ane_slab_hits, 0);
#define g_tex_ane_slab_hits (g_tex_ane_slab_hits_line_.g_tex_ane_slab_hits)

static os_unfair_lock g_mtl_io_lk = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock g_mtl_io_commit_lk = OS_UNFAIR_LOCK_INIT;
static id<MTLIOCommandQueue> g_mtl_io_q;
static id<MTLSharedEvent> g_mtl_io_ev;
static int g_mtl_io_init_tried;
static mtl_io_file_slot_t g_mtl_io_files[MTL_IO_FILES_MAX];

static os_unfair_lock g_mtl_io_prov_lk = OS_UNFAIR_LOCK_INIT;
static mtl_io_prov_ent_t g_mtl_io_prov[MTL_IO_PROV_MAX];
static uint32_t g_mtl_io_prov_next;
static _Atomic uint32_t g_mtl_io_prov_count;

static os_unfair_lock g_tex_ane_slab_lk = OS_UNFAIR_LOCK_INIT;
static char *g_tex_ane_slab_path;
static int g_tex_ane_slab_fd = -1;
static uint64_t g_tex_ane_slab_off;
static int g_tex_ane_slab_io_slot = -1;
static tex_ane_slab_ent_t g_tex_ane_slab_ents[TEX_ANE_SLAB_MAX_ENTS];
static uint32_t g_tex_ane_slab_n;
static _Atomic int g_tex_ane_slab_active;
static _Atomic uint32_t g_tex_ane_slab_cnt;

static int mtl_io_ensure_queue_locked(void) {
    if (g_mtl_io_q && g_mtl_io_ev) return 1;
    if (g_mtl_io_init_tried || !g_dev) return 0;
    g_mtl_io_init_tried = 1;
    MTLIOCommandQueueDescriptor *qd = [MTLIOCommandQueueDescriptor new];
    qd.type = MTLIOCommandQueueTypeSerial;
    qd.priority = MTLIOPriorityNormal;
    NSError *err = nil;
    id<MTLIOCommandQueue> q = [g_dev newIOCommandQueueWithDescriptor:qd error:&err];
    id<MTLSharedEvent> ev = q ? [g_dev newSharedEvent] : nil;
    if (!q || !ev) return 0;
    g_mtl_io_q = q;
    g_mtl_io_ev = ev;
    return 1;
}

static int mtl_io_open_file_ex(const char *path, const void *img_key, uint64_t max_off, uint64_t fingerprint, int reopen) {
    if (!path || !*path) return -1;
    os_unfair_lock_lock(&g_mtl_io_lk);
    if (!mtl_io_ensure_queue_locked()) {
        os_unfair_lock_unlock(&g_mtl_io_lk);
        return -1;
    }
    for (int i = 0; i < MTL_IO_FILES_MAX; i++) {
        mtl_io_file_slot_t *s = &g_mtl_io_files[i];
        if (!s->path) continue;
        if ((img_key && s->img_key == img_key) || !strcmp(s->path, path)) {
            if (!reopen && s->handle && s->fingerprint == fingerprint && max_off <= s->max_off) {
                os_unfair_lock_unlock(&g_mtl_io_lk);
                return i;
            }
            break;
        }
    }
    os_unfair_lock_unlock(&g_mtl_io_lk);

    struct stat st;
    if (stat(path, &st) != 0 || st.st_size <= 0) return -1;
    uint64_t fsz = (uint64_t)st.st_size;
    uint64_t lim = (max_off && max_off <= fsz) ? max_off : fsz;
    NSError *err = nil;
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    id<MTLIOFileHandle> h = url ? [g_dev newIOFileHandleWithURL:url error:&err] : nil;
    if (!h) return -1;

    char *dup = strdup(path);
    if (!dup) return -1;
    os_unfair_lock_lock(&g_mtl_io_lk);
    int slot = -1;
    int free_slot = -1;
    for (int i = 0; i < MTL_IO_FILES_MAX; i++) {
        mtl_io_file_slot_t *s = &g_mtl_io_files[i];
        if (!s->path) {
            if (free_slot < 0) free_slot = i;
            continue;
        }
        if ((img_key && s->img_key == img_key) || !strcmp(s->path, path)) {
            slot = i;
            break;
        }
    }
    static uint32_t g_mtl_io_evict_rr;
    if (slot < 0) slot = free_slot >= 0 ? free_slot : (1 + (int)(g_mtl_io_evict_rr++ % (MTL_IO_FILES_MAX - 1)));
    mtl_io_file_slot_t *s = &g_mtl_io_files[slot];
    free(s->path);
    s->path = dup;
    s->img_key = img_key;
    s->max_off = lim;
    s->fingerprint = fingerprint;
    s->handle = h;
    os_unfair_lock_unlock(&g_mtl_io_lk);
    return slot;
}

static int mtl_io_open_file(const char *path, uint64_t max_off, uint64_t fingerprint) {
    return mtl_io_open_file_ex(path, NULL, max_off, fingerprint, 0);
}

static int mtl_io_get_handle(int slot, uint64_t file_off, uint64_t bytes, id<MTLIOCommandQueue> __strong *out_q,
                             id<MTLSharedEvent> __strong *out_ev, id<MTLIOFileHandle> __strong *out_h) {
    if (slot < 0 || slot >= MTL_IO_FILES_MAX || !bytes) return 0;
    os_unfair_lock_lock(&g_mtl_io_lk);
    mtl_io_file_slot_t *s = &g_mtl_io_files[slot];
    int ok = (g_mtl_io_q != nil && g_mtl_io_ev != nil && s->handle != nil &&
              file_off <= s->max_off && bytes <= s->max_off - file_off);
    if (ok) {
        *out_q = g_mtl_io_q;
        *out_ev = g_mtl_io_ev;
        *out_h = s->handle;
    }
    os_unfair_lock_unlock(&g_mtl_io_lk);
    return ok;
}

static int mtl_io_load_buffer(int slot, uint64_t file_off, id<MTLBuffer> dst, NSUInteger dst_off, NSUInteger size, int sync_q4, uint64_t *out_val) {
    if (!dst || !size || dst_off > dst.length || size > dst.length - dst_off) return 0;
    id<MTLIOCommandQueue> q = nil;
    id<MTLSharedEvent> ev = nil;
    id<MTLIOFileHandle> fh = nil;
    if (!mtl_io_get_handle(slot, file_off, (uint64_t)size, &q, &ev, &fh)) return 0;
    @autoreleasepool {
        id<MTLIOCommandBuffer> cb = [q commandBuffer];
        if (!cb) return 0;
        [cb loadBuffer:dst offset:dst_off size:size sourceHandle:fh sourceHandleOffset:(NSUInteger)file_off];
        os_unfair_lock_lock(&g_mtl_io_commit_lk);
        uint64_t v = atomic_fetch_add_explicit(&g_mtl_io_val, 1, memory_order_acq_rel) + 1;
        [cb signalEvent:ev value:v];
        [cb commit];
        os_unfair_lock_unlock(&g_mtl_io_commit_lk);
        atomic_fetch_add_explicit(&g_mtl_io_loads, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_mtl_io_bytes, (uint64_t)size, memory_order_relaxed);
        if (sync_q4 && g_q4) {
            rec_queue_block(^{ [g_q4 waitForEvent:ev value:v]; });
        }
        if (out_val) *out_val = v;
    }
    return 1;
}

static int mtl_io_load_texture(int slot, uint64_t file_off, id<MTLTexture> dst, NSUInteger slice, NSUInteger level,
                               MTLSize size, NSUInteger row_bytes, NSUInteger img_bytes, MTLOrigin origin,
                               int sync_q4, uint64_t *out_val) {
    if (!dst || !size.width || !size.height || !size.depth || !row_bytes || !img_bytes) return 0;
    uint64_t total_bytes = (uint64_t)img_bytes * (uint64_t)size.depth;
    id<MTLIOCommandQueue> q = nil;
    id<MTLSharedEvent> ev = nil;
    id<MTLIOFileHandle> fh = nil;
    if (!mtl_io_get_handle(slot, file_off, total_bytes, &q, &ev, &fh)) return 0;
    @autoreleasepool {
        id<MTLIOCommandBuffer> cb = [q commandBuffer];
        if (!cb) return 0;
        [cb loadTexture:dst slice:slice level:level size:size sourceBytesPerRow:row_bytes sourceBytesPerImage:img_bytes
            destinationOrigin:origin sourceHandle:fh sourceHandleOffset:(NSUInteger)file_off];
        os_unfair_lock_lock(&g_mtl_io_commit_lk);
        uint64_t v = atomic_fetch_add_explicit(&g_mtl_io_val, 1, memory_order_acq_rel) + 1;
        [cb signalEvent:ev value:v];
        [cb commit];
        os_unfair_lock_unlock(&g_mtl_io_commit_lk);
        atomic_fetch_add_explicit(&g_mtl_io_loads, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_mtl_io_bytes, total_bytes, memory_order_relaxed);
        if (sync_q4 && g_q4) {
            rec_queue_block(^{ [g_q4 waitForEvent:ev value:v]; });
        }
        if (out_val) *out_val = v;
    }
    return 1;
}

// Strong overrides for hle_fs.c weak hooks (RomFS raw provenance registration).
void dm_mtl_io_register_romfs(const char *path, const void *img_key, uint64_t data_end, uint64_t fingerprint) {
    if (!path || !*path || !img_key) return;
    // Record slot metadata lazily; MTLIOFileHandle itself opens on first GPU device use if g_dev is not ready yet.
    os_unfair_lock_lock(&g_mtl_io_lk);
    int slot = -1;
    for (int i = 0; i < MTL_IO_FILES_MAX; i++) {
        if (!g_mtl_io_files[i].path) { if (slot < 0) slot = i; continue; }
        if (g_mtl_io_files[i].img_key == img_key || !strcmp(g_mtl_io_files[i].path, path)) { slot = i; break; }
    }
    static uint32_t g_mtl_io_reg_rr;
    if (slot < 0) slot = 1 + (int)(g_mtl_io_reg_rr++ % (MTL_IO_FILES_MAX - 1));
    char *dup = strdup(path);
    if (dup) {
        free(g_mtl_io_files[slot].path);
        g_mtl_io_files[slot].path = dup;
        g_mtl_io_files[slot].img_key = img_key;
        g_mtl_io_files[slot].max_off = data_end;
        g_mtl_io_files[slot].fingerprint = fingerprint;
        g_mtl_io_files[slot].handle = nil;
    }
    os_unfair_lock_unlock(&g_mtl_io_lk);
}

void dm_mtl_io_note_raw_read(const void *img_key, uint64_t file_off, const void *guest_dst, size_t len) {
    if (!img_key || !guest_dst || len < (64u << 10)) return;
    if (!nvn_dirty_tracked(guest_dst, len)) return;
    uint64_t stamp = nvn_dirty_now();
    mtl_io_prov_ent_t ent = {
        .guest_va = (uintptr_t)guest_dst,
        .len = len,
        .img_key = img_key,
        .file_off = file_off,
        .dirty_stamp = stamp,
    };
    memcpy(ent.head16, guest_dst, 16);
    memcpy(ent.tail16, (const uint8_t *)guest_dst + len - 16, 16);
    nvn_dirty_protect(guest_dst, len);
    os_unfair_lock_lock(&g_mtl_io_prov_lk);
    uint32_t idx = g_mtl_io_prov_next++ & (MTL_IO_PROV_MAX - 1);
    g_mtl_io_prov[idx] = ent;
    if (atomic_load_explicit(&g_mtl_io_prov_count, memory_order_relaxed) < MTL_IO_PROV_MAX) {
        atomic_fetch_add_explicit(&g_mtl_io_prov_count, 1, memory_order_relaxed);
    }
    os_unfair_lock_unlock(&g_mtl_io_prov_lk);
}

static int mtl_io_try_raw_upload_tex(const void *guest_ptr, size_t bytes, id<MTLTexture> dst,
                                     NSUInteger slice, NSUInteger level, MTLSize size,
                                     NSUInteger row_bytes, NSUInteger img_bytes, MTLOrigin origin) {
    if (!guest_ptr || bytes < (64u << 10) || !dst || dst.storageMode != MTLStorageModePrivate) return 0;
    if (!atomic_load_explicit(&g_mtl_io_prov_count, memory_order_relaxed)) return 0;
    uintptr_t va = (uintptr_t)guest_ptr;
    const void *img_key = NULL;
    uint64_t foff = 0, dstamp = 0;
    uint8_t want_h[16], want_t[16];
    uintptr_t base_va = 0;
    size_t base_len = 0;
    os_unfair_lock_lock(&g_mtl_io_prov_lk);
    for (uint32_t i = 0; i < MTL_IO_PROV_MAX; i++) {
        const mtl_io_prov_ent_t *e = &g_mtl_io_prov[i];
        if (!e->img_key || va < e->guest_va || (va - e->guest_va) > e->len || bytes > e->len - (va - e->guest_va)) continue;
        img_key = e->img_key;
        foff = e->file_off + (uint64_t)(va - e->guest_va);
        dstamp = e->dirty_stamp;
        base_va = e->guest_va;
        base_len = e->len;
        memcpy(want_h, e->head16, 16);
        memcpy(want_t, e->tail16, 16);
        break;
    }
    os_unfair_lock_unlock(&g_mtl_io_prov_lk);
    if (!img_key) return 0;
    // Refuse if the guest CPU wrote to these pages after h_fs_ReadFile completed.
    if (nvn_dirty_since(guest_ptr, bytes, dstamp)) return 0;
    if (base_len < 16 || !nvn_dirty_tracked((const void *)base_va, base_len)) return 0;
    if (memcmp((const void *)base_va, want_h, 16) != 0 || memcmp((const uint8_t *)base_va + base_len - 16, want_t, 16) != 0) return 0;

    char path_buf[1024];
    uint64_t max_off = 0, fp = 0;
    int slot = -1;
    path_buf[0] = 0;
    os_unfair_lock_lock(&g_mtl_io_lk);
    for (int i = 0; i < MTL_IO_FILES_MAX; i++) {
        if (g_mtl_io_files[i].img_key == img_key && g_mtl_io_files[i].path) {
            if (g_mtl_io_files[i].handle && g_mtl_io_q && g_mtl_io_ev) {
                slot = i;
            } else {
                strlcpy(path_buf, g_mtl_io_files[i].path, sizeof path_buf);
                max_off = g_mtl_io_files[i].max_off;
                fp = g_mtl_io_files[i].fingerprint;
            }
            break;
        }
    }
    os_unfair_lock_unlock(&g_mtl_io_lk);
    if (slot < 0 && path_buf[0]) slot = mtl_io_open_file_ex(path_buf, img_key, max_off, fp, 0);
    if (slot < 0) return 0;
    return mtl_io_load_texture(slot, foff, dst, slice, level, size, row_bytes, img_bytes, origin, 1, NULL);
}

// Persistent append-only TexAneNet disk slab (4 KiB-aligned raw RGBA8 payloads) streamed back via MTLIOCommandQueue.
static uint64_t tex_ane_fnv1a64(const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = UINT64_C(0xcbf29ce484222325);
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= UINT64_C(0x100000001b3);
    }
    return h ? h : UINT64_C(1);
}

static void tex_ane_slab_set_path(const char *path) {
    os_unfair_lock_lock(&g_tex_ane_slab_lk);
    if (g_tex_ane_slab_fd >= 0) { close(g_tex_ane_slab_fd); g_tex_ane_slab_fd = -1; }
    free(g_tex_ane_slab_path);
    g_tex_ane_slab_path = (path && *path) ? strdup(path) : NULL;
    g_tex_ane_slab_off = 0;
    g_tex_ane_slab_io_slot = -1;
    g_tex_ane_slab_n = 0;
    atomic_store_explicit(&g_tex_ane_slab_cnt, 0u, memory_order_release);
    atomic_store_explicit(&g_tex_ane_slab_active, g_tex_ane_slab_path != NULL ? 1 : 0, memory_order_release);
    os_unfair_lock_unlock(&g_tex_ane_slab_lk);
}

static int tex_ane_slab_put(uint64_t hash, uint32_t w, uint32_t h, const void *rgba, size_t bytes) {
    if (!hash || !rgba || !bytes || bytes > (16u << 20)) return 0;
    size_t aligned = (bytes + (TEX_ANE_SLAB_ALIGN - 1u)) & ~(size_t)(TEX_ANE_SLAB_ALIGN - 1u);
    os_unfair_lock_lock(&g_tex_ane_slab_lk);
    if (!g_tex_ane_slab_path) {
        os_unfair_lock_unlock(&g_tex_ane_slab_lk);
        return 0;
    }
    for (uint32_t i = 0; i < g_tex_ane_slab_n; i++) {
        if (g_tex_ane_slab_ents[i].hash == hash && g_tex_ane_slab_ents[i].w == w && g_tex_ane_slab_ents[i].h == h) {
            os_unfair_lock_unlock(&g_tex_ane_slab_lk);
            return 1;
        }
    }
    if (g_tex_ane_slab_n >= TEX_ANE_SLAB_MAX_ENTS) {
        os_unfair_lock_unlock(&g_tex_ane_slab_lk);
        return 0;
    }
    if (g_tex_ane_slab_fd < 0) {
        g_tex_ane_slab_fd = open(g_tex_ane_slab_path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (g_tex_ane_slab_fd < 0) {
            os_unfair_lock_unlock(&g_tex_ane_slab_lk);
            return 0;
        }
        struct stat st;
        if (fstat(g_tex_ane_slab_fd, &st) == 0 && st.st_size > 0) {
            uint64_t sz = (uint64_t)st.st_size;
            g_tex_ane_slab_off = (sz + (TEX_ANE_SLAB_ALIGN - 1u)) & ~(uint64_t)(TEX_ANE_SLAB_ALIGN - 1u);
        } else {
            g_tex_ane_slab_off = 0;
        }
    }
    if (g_tex_ane_slab_off + aligned > TEX_ANE_SLAB_MAX_BYTES) {
        os_unfair_lock_unlock(&g_tex_ane_slab_lk);
        return 0;
    }
    uint64_t off = g_tex_ane_slab_off;
    const uint8_t *src = (const uint8_t *)rgba;
    size_t written = 0;
    while (written < bytes) {
        ssize_t n = pwrite(g_tex_ane_slab_fd, src + written, bytes - written, (off_t)(off + written));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { os_unfair_lock_unlock(&g_tex_ane_slab_lk); return 0; }
        written += (size_t)n;
    }
    if (aligned > bytes) {
        uint8_t zero = 0;
        (void)pwrite(g_tex_ane_slab_fd, &zero, 1, (off_t)(off + aligned - 1u));
    }
    g_tex_ane_slab_off = off + aligned;
    g_tex_ane_slab_ents[g_tex_ane_slab_n++] = (tex_ane_slab_ent_t){ hash, w, h, off, (uint32_t)bytes };
    atomic_store_explicit(&g_tex_ane_slab_cnt, g_tex_ane_slab_n, memory_order_release);
    g_tex_ane_slab_io_slot = -1;   // reopen MTLIOFileHandle to refresh max_off on next load
    os_unfair_lock_unlock(&g_tex_ane_slab_lk);
    return 1;
}

static int tex_ane_slab_try_load(uint64_t hash, uint32_t w, uint32_t h, id<MTLTexture> dst, int sync_q4, uint64_t *out_val) {
    if (!hash || !dst || !w || !h) return 0;
    uint64_t foff = 0;
    uint32_t bytes = 0;
    int slot = -1;
    os_unfair_lock_lock(&g_tex_ane_slab_lk);
    if (g_tex_ane_slab_path && g_tex_ane_slab_n > 0) {
        for (uint32_t i = 0; i < g_tex_ane_slab_n; i++) {
            if (g_tex_ane_slab_ents[i].hash == hash && g_tex_ane_slab_ents[i].w == w && g_tex_ane_slab_ents[i].h == h) {
                foff = g_tex_ane_slab_ents[i].file_off;
                bytes = g_tex_ane_slab_ents[i].bytes;
                slot = g_tex_ane_slab_io_slot;
                if (slot < 0 && g_tex_ane_slab_path[0]) {
                    slot = mtl_io_open_file_ex(g_tex_ane_slab_path, &g_tex_ane_slab_lk, g_tex_ane_slab_off, g_tex_ane_slab_off, 1);
                    if (slot >= 0) g_tex_ane_slab_io_slot = slot;
                }
                break;
            }
        }
    }
    os_unfair_lock_unlock(&g_tex_ane_slab_lk);
    if (!bytes || slot < 0) return 0;
    size_t row = (size_t)w * 4u;
    int ok = mtl_io_load_texture(slot, foff, dst, 0, 0, MTLSizeMake(w, h, 1), row, bytes, MTLOriginMake(0, 0, 0), sync_q4, out_val);
    if (ok) atomic_fetch_add_explicit(&g_tex_ane_slab_hits, 1, memory_order_relaxed);
    return ok;
}

#endif // NX_NVN_IO_INC
