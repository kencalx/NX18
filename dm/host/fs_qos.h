// Shared iOS AMP QoS helper declarations for large Zstd decompression (defined in hle_fs.c).
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct { int changed; uint32_t prev_qos; int prev_rel; } dm_fs_zstd_qos_guard_t;

#ifdef DM_FS_QOS_WEAK
__attribute__((weak)) int dm_fs_zstd_qos_enter(size_t bytes, uint32_t *prev_qos, int *prev_rel) {
    (void)bytes; if (prev_qos) *prev_qos = 0; if (prev_rel) *prev_rel = 0; return 0;
}
__attribute__((weak)) void dm_fs_zstd_qos_leave(int changed, uint32_t prev_qos, int prev_rel) {
    (void)changed; (void)prev_qos; (void)prev_rel;
}
#else
extern int dm_fs_zstd_qos_enter(size_t bytes, uint32_t *prev_qos, int *prev_rel);
extern void dm_fs_zstd_qos_leave(int changed, uint32_t prev_qos, int prev_rel);
#endif

static inline dm_fs_zstd_qos_guard_t dm_fs_zstd_qos_scope_enter(size_t bytes) {
    dm_fs_zstd_qos_guard_t g = {0, 0, 0};
    int (*fn)(size_t, uint32_t *, int *) = dm_fs_zstd_qos_enter;
    if (fn) g.changed = fn(bytes, &g.prev_qos, &g.prev_rel);
    return g;
}

static inline void dm_fs_zstd_qos_scope_leave(dm_fs_zstd_qos_guard_t g) {
    void (*fn)(int, uint32_t, int) = dm_fs_zstd_qos_leave;
    if (g.changed && fn) fn(g.changed, g.prev_qos, g.prev_rel);
}
