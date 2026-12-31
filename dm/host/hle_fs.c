// nn::fs: on the real device it goes through the fsp-srv service; the host connects directly to the Mac file system. Mount name → host directory:
//   rom   → $DM_ROMFS (default $DM_ROOT/romfs, read-only; the game parses the storage blocks in it itself)
//   save  → $DM_SAVE (must be set, pointing to this run's copy of the standard save save_ref; if unset, report a failure and abort)
//   temp  → $DM_TEMP (default $DM_ROOT/run/platform/temp)
// Paths look like "rom:/data/x". FileHandle / DirectoryHandle are 8 bytes passed by value, here they store the host fd (FH_OUT) / DIR*.
// Struct layout follows the public Horizon ABI: DirectoryEntry = {char name[0x301], pad[3], s8 type, pad[3], s64 size} (0x310 bytes).
#include "hle.h"
#include <mach/mach.h>
#include "front.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>
#include <stdatomic.h>
#include <sys/clonefile.h>
#include <sys/xattr.h>
#include "romfs_image.h"
#include "game_cvar.h"
#include "save_sync.h"
#include "dm_gov.h"
#include "fs_qos.h"
#ifdef __APPLE__
#include <TargetConditionals.h>
#include <pthread/qos.h>
#endif

#if defined(__APPLE__) && TARGET_OS_IPHONE
extern uint32_t thr_cur_handle(void) __attribute__((weak));
extern int thr_cur_prio(void) __attribute__((weak));
#endif

// Weak fallback for host unit tests compiled without dm_copy.c; the real host links dm/gfx/nvn/dm_copy.c (DMC_OTHER = 5).
#ifndef DM_COPY_BIG_WEAK_DEFINED
#define DM_COPY_BIG_WEAK_DEFINED 1
__attribute__((weak)) void dm_copy_big(void *dst, const void *src, size_t n, int site) { (void)site; memcpy(dst, src, n); }
#endif

// Path-based take-overs in this file run on the big host stack (hle_bigstack.c): path buffers are sized by PATH_MAX and one file open takes 6-7 KB of stack, while a game's save thread can have as little as 8 KB (Super Mario 3D World + Bowser's Fury).
// Pure handle-only / no-op hooks with tiny (< 256 B) stack frames use HLE_FORCE_DIRECT to avoid dm_bigstack_enter overhead.
#ifndef HLE_FORCE_DIRECT
#ifdef __APPLE__
#define HLE_FORCE_DIRECT(mangled, why, ret, cname, ...)                                            \
    static ret cname(__VA_ARGS__);                                                                 \
    __attribute__((used, section("__DATA,swforce"))) static const hle_force_ent hle_force_##cname = {mangled, (void *)cname, why}; \
    static ret cname(__VA_ARGS__)
#else
#define HLE_FORCE_DIRECT(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#endif
#endif
#undef HLE_FORCE
#define HLE_FORCE HLE_FORCE_BIG

#define RES_PATH_NOT_FOUND 0x202u      // fs module 2, description 1
#define RES_PATH_EXISTS    0x402u      // fs module 2, description 2
#define RES_MOUNT_NAME_EXISTS 0x7802u  // fs module 2, description 60: ResultMountNameAlreadyExists
#define RES_TARGET_LOCKED  0xE02u      // fs module 2, description 7: ResultTargetLocked (another process has this save: save_store_acquire, save_sync.h)
#define RES_RENAME_OTHER_FS 0x2F2402u  // fs module 2, description 6034: ResultRenameToOtherFileSystem
enum { MODE_READ = 1, MODE_WRITE = 2, MODE_APPEND = 4 };
enum { ENT_DIR = 0, ENT_FILE = 1 };
enum { DIRMODE_DIR = 1, DIRMODE_FILE = 2 };

typedef struct { char name[0x301]; uint8_t pad0[3]; int8_t type; uint8_t pad1[3]; int64_t size; } DirectoryEntry;
_Static_assert(sizeof(DirectoryEntry) == 0x310, "DirectoryEntry layout");

#define MAX_MOUNT 512   // Monster Hunter Rise mounts every add-on content it owns (aoc0 … : 252 licences in the folder) right after the first-boot settings: 16 ended in "mount table full"
// Save transactions (HLE audit items 1–3): on the real device a save can be rolled back as a whole before commit, and after a crash / kill a remount sees only the version from the last Commit.
// Host: at mount, the committed directory commit (= $DM_SAVE) is clonefile'd as a whole tree into the working directory <commit>.work (APFS copy-on-write, nearly zero cost), and the mount points at the working directory,
// all game reads and writes happen in the working directory; Commit = clonefile(work → <commit>.new), then renamex_np(RENAME_SWAP) swaps it atomically with commit, then the swapped-out old version is deleted.
// Killed at any moment, commit is either the old version or the new version, never half-written / a mix of old and new; the next mount discards leftover .work / .new.
// RomFS image (dm/tools/romfs_image.py): DM_ROMFS may name one image file instead of a folder. Its index is read at mount; a file handle is then an entry of the image
// (IMG_HANDLE, bit 58 set, never a valid fd), read with pread at its offset in the one descriptor kept open, and a directory lists its consecutive child entries.
// One file instead of a few hundred thousand copies to an iPhone at full speed: a folder copy of Tears of the Kingdom's 304,000 files ran the phone's file service out of open files
#define IMG_HANDLE(mi, k) ((1ull << 58) | ((uint64_t)(mi) << 32) | (uint64_t)(k))
#define IMG_H(h) (((h) >> 58) == 1)
#define IMG_M(h) ((int)(((h) >> 32) & 0x3ffffff))
#define IMG_K(h) ((uint32_t)(h))
// On Horizon a FileHandle is a pointer to the SDK's FileAccessor, a heap object, so its low bits are clear, and a game may use them: Metroid Prime 4's file device masks
// them off (handle & ~7) before ReadFile, which read image entry 7 as entry 0 (another file, then a null pointer at boot). The guest sees the host's handle shifted
// left by 4, 16-byte aligned as AArch64 heap blocks are (the image flag then lands on bit 62, as before): FH_OUT where a handle goes to the guest, FH_RAW to unpack it.
// Host descriptors are encoded as fd + 1 (FD_HANDLE, seedds/nxnative 4e6ff0d, MIT) so valid POSIX fd 0 (e.g. closed stdin) encodes non-zero (0x10) and stays distinct from null handle 0.
#define FH_OUT(h) ((uint64_t)(h) << 4)
#define FH_RAW(h) ((uint64_t)(h) >> 4)
#define MAX_HOST_FD 65536
#define FD_HANDLE(fd) ((uint64_t)(fd) + 1)
static inline int fh_fd(uint64_t h) {
    if (!h || IMG_H(h) || h > MAX_HOST_FD) return -1;
    return (int)(h - 1);
}
static inline uint64_t fh_in_compat(uint64_t h) {
    uint64_t r = FH_RAW(h);
    if (!r || IMG_H(r)) return r;
    int fd = fh_fd(r);
    return fd >= 0 ? (uint64_t)fd : r;
}
#define FH_IN(h) fh_in_compat(h)
typedef struct {
    char name[32]; uint8_t nlen; char dir[1024]; char overlay[4096]; char commit[1024];
    char cvar_rel[256];              // canonical "/..." path of the sole cvar overlay file when overlay == g_cvar_root ("" = none)
    romfs_img *img;                  // non-NULL: dir is a RomFS image file
    int ro, immutable;               // immutable: game files, add-on content, system data (a read-only save that fell back from its transaction is not: it is scanned live)
    int aoc;                         // add-on content: Unmount releases the name (mount_aoc)
    int released;                    // an add-on content entry after its Unmount: kept for open handles and a later mount of its image, matched by no name (mnt_is)
    _Atomic int fast_img;            // 1 once immutable non-AOC image mount fields (name, nlen, img, img_gen, cvar_rel) are published for lock-free lookups
    uint64_t img_gen;                // unique monotonic mount generation (prevents ABA in per-thread TLS path memo if an image is reused in tests)
    int txn_root;                    // canonical mount entry for this backing transaction, or -1
    _Atomic int poison;              // failure state belongs to this backing, not to the process
    _Atomic uint64_t work_gen;       // bumped when a rollback swaps out the working tree: writable handles opened before it are refused (txn_write_enter)
    _Atomic uint64_t first_write_ns;
} mount_t;
static mount_t g_mnt[MAX_MOUNT];   // commit non-empty = transactional save mount
static _Atomic int g_nmnt;
static inline size_t mnt_nlen(const mount_t *m) {
    return __builtin_expect(m->nlen != 0, 1) ? (size_t)m->nlen : strlen(m->name);
}
// Whether entry m is mounted under the n-byte name s; a released entry (aoc_release) is under none
static int mnt_is(const mount_t *m, const char *s, size_t n) { return !m->released && mnt_nlen(m) == n && !memcmp(m->name, s, n); }
static int mnt_named(const mount_t *m, const char *name) { return mnt_is(m, name, strlen(name)); }
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_path_lock = PTHREAD_MUTEX_INITIALIZER;
static void path_unlock(pthread_mutex_t **m) { pthread_mutex_unlock(*m); }
#define PATH_LOCK() pthread_mutex_t *path_guard __attribute__((cleanup(path_unlock))) = &g_path_lock; pthread_mutex_lock(path_guard)
static _Atomic uint8_t g_fmode[MAX_HOST_FD];      // fd → open mode (atomic: written in Open/CloseFile, read in GetFileOpenMode/commit_mount_locked)
static _Atomic uint16_t g_ftxn[MAX_HOST_FD];       // fd → 1-based canonical transaction index, or 0
static _Atomic int g_ftxn_hw = -1;           // highest fd ever assigned a non-zero g_ftxn token (-1 = none; bounds commit_mount_locked scan)
static _Atomic uint64_t g_fgen[MAX_HOST_FD];       // fd → its transaction's work_gen when it was opened
static _Atomic uint64_t g_img_gen_seq;       // monotonic generation counter assigned when publishing fast_img mounts
static _Atomic int g_save_writes;           // number of writes on the save mount (shared by the injection point and the commit log)
static pthread_once_t g_save_test_once = PTHREAD_ONCE_INIT;
static int g_save_kill_n, g_save_fail_n, g_save_fail_e;
static void save_test_init(void) {
    const char *k = getenv("DM_TEST_KILL_AT"), *f = getenv("DM_TEST_FS_FAIL");
    g_save_kill_n = k && !strncmp(k, "write:", 6) ? atoi(k + 6) : 0;
    if (f && !strncmp(f, "write:", 6)) { g_save_fail_n = atoi(f + 6); const char *c = strchr(f + 6, ':'); g_save_fail_e = c ? atoi(c + 1) : ENOSPC; }
}
static pthread_rwlock_t g_txn_lock[MAX_MOUNT];
static pthread_once_t g_txn_lock_once = PTHREAD_ONCE_INIT;
static void txn_locks_init(void) { for (int i = 0; i < MAX_MOUNT; i++) pthread_rwlock_init(&g_txn_lock[i], NULL); }
static void txn_unlock(pthread_rwlock_t **m) { if (*m) pthread_rwlock_unlock(*m); }
// Write failures are refused per transaction: on the real device save space is reserved when the save is created, overwrites cannot fail, and the game does not check the return values of WriteFile / SetFileSize either, it Commits as usual after a failure
// (after injecting a failure on the 1st write, the committed save file was 0 bytes). When a host write fails (disk full etc., really possible on iOS):
// if any save write / set-size failed between the last Commit and this Commit, this Commit is refused -- the committed version is unchanged, the working directory is discarded and re-cloned from the committed version,
// and the front end is notified (front_save_failed); the next transaction (the game's next full save rewrite) is attempted as usual and committed if it succeeds. Each backing save records its own first error.
// The same host directory can have several guest mount names, but independent
// save directories must never consume each other's failure state.
static void save_poison_txn(int txn, int e) {
    // Callers use a published, permanent mount slot. Failed fd I/O does not
    // hold the path lock, so it must not read the mutable mount count.
    if (txn < 0 || txn >= MAX_MOUNT) return;
    int z = 0;
    atomic_compare_exchange_strong(&g_mnt[txn].poison, &z, e ? e : EIO);
}
static void save_poison(int e) { // Test helper: poison the first mounted transaction.
    for (int i = 0; i < g_nmnt; i++) if (g_mnt[i].txn_root == i) { save_poison_txn(i, e); return; }
}
// The default weak implementation only logs (Mac); the iOS front end provides a strong implementation of the same name that shows a native alert. Called on the game thread, the front end switches to the main thread itself
__attribute__((weak)) void front_save_failed(int err) { LOG("front_save_failed(errno=%d): no front end attached (default weak implementation)", err); }
// DM_FSLOG=<file>: each ReadFile logs one TSV line "seconds since boot\tguest path\toffset\tlength\tguest buffer address" (which bytes boot read, for offline reverse lookup against the manifest).
// The path is the one the file was opened by: a host file's per descriptor (g_fdpath), a packed RomFS image entry's per mount and entry (g_imgpath, one array per mount at its first
// logged open), as an image handle is no descriptor (upstream 17cd080f4, PR #3438). Every open of an image entry is the same handle, so an entry open twice at once under two spellings
// logs the latest one. The first open of either kind opens the log, as a game may read its RomFS before it opens any host file. With DM_FSLOG unset nothing is allocated
static FILE *g_fslog; static char *g_fdpath[4096]; static char **g_imgpath[MAX_MOUNT]; static _Atomic int g_fslog_ready; static pthread_mutex_t g_fslog_lock = PTHREAD_MUTEX_INITIALIZER;
static void fslog_init(void) {   // under the lock: another thread's first open waits until the log is open, and its path is noted in it
    if (atomic_load_explicit(&g_fslog_ready, memory_order_acquire)) return;
    pthread_mutex_lock(&g_fslog_lock);
    if (!atomic_load_explicit(&g_fslog_ready, memory_order_relaxed)) {
        const char *e = getenv("DM_FSLOG"); if (e && !(g_fslog = fopen(e, "w"))) die("cannot open DM_FSLOG %s", e);
        if (g_fslog) setvbuf(g_fslog, NULL, _IOLBF, 0);   // line-buffered: runs end at the time-limit alarm or a crash, which never flush stdio
        atomic_store_explicit(&g_fslog_ready, 1, memory_order_release);
    }
    pthread_mutex_unlock(&g_fslog_lock);
}
static const img_ent *img_handle_ent(uint64_t h, int *mi_out) {
    int mi = IMG_M(h); uint32_t k = IMG_K(h);
    int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
    if (mi < 0 || mi >= nmnt || !g_mnt[mi].img || k >= g_mnt[mi].img->n) return NULL;
    if (mi_out) *mi_out = mi;
    return &g_mnt[mi].img->e[k];
}
static void fslog_open(uint64_t h, const char *path) {   // h: unpacked host handle (FH_RAW form), a descriptor handle or an image entry
    fslog_init(); if (!g_fslog) return;
    pthread_mutex_lock(&g_fslog_lock);
    char **slot = NULL;
    if (IMG_H(h)) { int mi = 0;   // a mount slot keeps its image for the whole run, so an entry index names the same file while its handle can be read
        if (img_handle_ent(h, &mi)) {
            if (!g_imgpath[mi]) g_imgpath[mi] = calloc(g_mnt[mi].img->n, sizeof *g_imgpath[mi]);
            if (g_imgpath[mi]) slot = &g_imgpath[mi][IMG_K(h)];
        }
    } else {
        int fd = fh_fd(h);
        if (fd >= 0 && fd < 4096) slot = &g_fdpath[fd];
    }
    if (slot && (!*slot || strcmp(*slot, path))) { free(*slot); *slot = strdup(path); }
    pthread_mutex_unlock(&g_fslog_lock);
}
static const char *fslog_path(uint64_t h) {   // under g_fslog_lock
    int mi = 0;
    const char *p = NULL;
    if (IMG_H(h)) p = img_handle_ent(h, &mi) && g_imgpath[mi] ? g_imgpath[mi][IMG_K(h)] : NULL;
    else { int fd = fh_fd(h); if (fd >= 0 && fd < 4096) p = g_fdpath[fd]; }
    return p ? p : "?";
}

static const char *envdir(const char *var, const char *rel, char *buf, size_t n) {
    const char *v = getenv(var);
    if (v) return v;
    snprintf(buf, n, "%s%s/%s", getenv("DM_ROOT") ?: getenv("HOME"), getenv("DM_ROOT") ? "" : "/dm-work", rel); return buf;
}

const char *dm_system_dir(char *buf, size_t n) {
    const char *e = getenv("DM_SYSTEM_DIR");
    if (e) return e;
    const char *r = getenv("DM_ROOT"), *h = getenv("HOME");
    snprintf(buf, n, "%s%s/run/platform/system", r && *r ? r : h && *h ? h : "/tmp", r && *r ? "" : "/dm-work");
    return buf;
}

// Steps that end in a failed write: test injection DM_TEST_FS_FAILAT=<point>[:<count>][,...] -- in a save transaction, mountclone (clone the work directory at mount),
// reclone (reclone after a refused commit), guestname (write the guest name after a rename), renameback (rename rollback) fail with ENOSPC for the first <count> times (default 1),
// to check "no exit, committed version unchanged, next commit works" (tests/t_fs.c 6). Without the variable it costs one getenv
static int dm_fs_test_fail(const char *pt) {
    static int none_frozen = 0;
    if (__atomic_load_n(&none_frozen, __ATOMIC_RELAXED)) return 0;
    static pthread_mutex_t fail_mu = PTHREAD_MUTEX_INITIALIZER;
    static char spec[256]; static int cnt[8];
    const char *e = getenv("DM_TEST_FS_FAILAT");
    if (!e || !e[0]) {
        // Once host_preload() has initialized the process (g_t0_ns != 0, after env.txt is applied), freeze the absent state so gameplay never polls getenv; standalone unit tests keep g_t0_ns == 0 so dynamic setenv("DM_TEST_FS_FAILAT", ...) still works.
        if (g_t0_ns != 0) __atomic_store_n(&none_frozen, 1, __ATOMIC_RELAXED);
        return 0;
    }
    pthread_mutex_lock(&fail_mu);
    if (strcmp(spec, e)) { strlcpy(spec, e, sizeof spec); memset(cnt, 0, sizeof cnt); }   // a new set of injections starts counting from zero
    size_t L = strlen(pt); int k = 0;
    for (const char *q = spec; *q && k < 8; k++) { const char *end = strchr(q, ','); size_t n = end ? (size_t)(end - q) : strlen(q);
        if (n >= L && !strncmp(q, pt, L) && (n == L || q[L] == ':')) { int lim = n > L ? atoi(q + L + 1) : 1; if (cnt[k] < lim) { int cur = ++cnt[k]; pthread_mutex_unlock(&fail_mu); errno = ENOSPC; LOG("DM_TEST_FS_FAILAT: %s fails with ENOSPC (#%d)", pt, cur); return 1; } pthread_mutex_unlock(&fail_mu); return 0; }
        q = end ? end + 1 : q + n; }
    pthread_mutex_unlock(&fail_mu);
    return 0;
}
static int rm_tree(const char *p);
// Reads and checks a RomFS image's header and index; NULL (and a red line) when it is not a complete image
__attribute__((weak)) void dm_mtl_io_register_romfs(const char *path, const void *img_key, uint64_t data_end, uint64_t fingerprint) {
    (void)path; (void)img_key; (void)data_end; (void)fingerprint;
}
__attribute__((weak)) void dm_mtl_io_note_raw_read(const void *img_key, uint64_t file_off, const void *guest_dst, size_t len) {
    (void)img_key; (void)file_off; (void)guest_dst; (void)len;
}
static romfs_img *img_open(const char *path) {
    romfs_img *m = romfs_image_open(path);
    if (m) {
        romfs_image_set_prefetch(m, 1);
        if (!m->part_count) dm_mtl_io_register_romfs(path, m, m->data_end, m->fingerprint);
        LOG("fs RomFS image %s: %llu entries%s", path, (unsigned long long)m->n, m->part_count ? " (multi-part)" : "");
    }
    else LOG("[RED] fs RomFS image %s is not a complete image (copied in part? errno=%d)", path, errno);
    if (m && m->damaged) LOG("[RED] fs RomFS image %s: damaged files %llu: they failed the NCA's hash check when it was extracted (a damaged NSP, --allow-damaged); a crash or a wrong picture may come from their bytes", path, (unsigned long long)m->damaged);
    return m;
}
// The entry a path names in an image: each component is a binary search of its directory's children, which the packer sorted by name (bytes, a shorter prefix first)
static int64_t img_find(const romfs_img *m, const char *rest) {
    uint64_t k = 0;
    while (*rest) {
        while (*rest == '/') rest++;
        if (!*rest) break;
        const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
        size_t len = end - rest;
        if (!(len == 1 && rest[0] == '.')) {
            if (m->e[k].type) { errno = ENOTDIR; return -1; }
            uint64_t lo = m->e[k].a, hi = lo + m->e[k].b; int found = 0;
            while (lo < hi) {
                uint64_t mid = lo + (hi - lo) / 2; const img_ent *x = &m->e[mid];
                int c = memcmp(m->names + x->name, rest, x->nlen < len ? x->nlen : len);
                if (!c) c = (x->nlen > len) - (x->nlen < len);
                if (!c) { k = mid; found = 1; break; }
                if (c < 0) lo = mid + 1; else hi = mid;
            }
            if (!found) { errno = ENOENT; return -1; }
        }
        rest = end;
    }
    return (int64_t)k;
}
// A file whose name promises a format is read at its first open (romfs_image.py FORMAT_HEADS: a .zs file starts with a zstd frame, 28 b5 2f fd, or a skippable frame, 5? 2a 4d 18).
// A NUP or a dump folder carries no NCA hashes; the NSP script's check (check_formats) stops a build that holds such a damaged file, but --allow-damaged packs it as it is, and the image
// then has no flag for it. The game cannot decompress it: Ocarina of Time's background loader asked for a damaged texture again on every pass, its 'OptimizeChangeBanc' and
// 'ParallelDecompThread' busy all session on an iPhone (about 1.7 cores, CPU 2-7 W against 1 W) with no red line in the log to say why. The file is still served as it is.
// Returns 2 for such a file whose bytes do not start as its name promises (a file shorter than the head included), 1 for one whose bytes do; 0 for a file whose name promises
// no format, an empty one (the NSP script's check leaves those out too), or one whose bytes cannot be read (an I/O error is not damage: the game's own read reports it)
static int img_head_check(romfs_img *m, const img_ent *x, uint32_t *head) {
    const char *nm = m->names + x->name; uint8_t h[4] = {0};
    if (!x->type || !x->b || x->nlen < 3 || strncasecmp(nm + x->nlen - 3, ".zs", 3)) return 0;
    size_t n = x->b < sizeof h ? (size_t)x->b : sizeof h;
    if (romfs_image_read_ent(m, x, h, n, 0) != (ssize_t)n) return 0;
    *head = (uint32_t)h[0] << 24 | (uint32_t)h[1] << 16 | (uint32_t)h[2] << 8 | h[3];   // in file order, as the log prints it
    return n == sizeof h && (*head == 0x28b52ffdu || (*head & 0xf0ffffffu) == 0x502a4d18u) ? 1 : 2;
}
// The opens of damaged files (an NCA hash failure, or a head that is not its format's), counted to log 10, 100, 1,000... opens: a game that asks for such a file again on every
// pass of its loader shows in the log as the same file opened thousands of times. Only damaged files come here, so a short table and a lock are enough
static struct { const romfs_img *m; uint64_t k, opens; } g_bad_opens[32];
static int g_nbad_opens;
static pthread_mutex_t g_bad_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t img_damaged_open(const romfs_img *m, uint64_t k) {
    pthread_mutex_lock(&g_bad_lock);
    int i = 0; while (i < g_nbad_opens && !(g_bad_opens[i].m == m && g_bad_opens[i].k == k)) i++;
    if (i == g_nbad_opens && i < (int)(sizeof g_bad_opens / sizeof *g_bad_opens)) { g_bad_opens[i].m = m; g_bad_opens[i].k = k; g_bad_opens[i].opens = 0; g_nbad_opens++; }
    uint64_t n = i < g_nbad_opens ? ++g_bad_opens[i].opens : 0;   // 0: the table is full, this file is not counted
    pthread_mutex_unlock(&g_bad_lock);
    return n;
}
// Horizon's file system accessor turns each backslash in a path into a slash before it normalizes the path (FileSystemAccessor::SetUpPath, InitializeWithReplaceBackslash),
// on every mount but the PC host's: Metroid Prime 4 (SDK 19) names its RomFS files rom:\StartupUI.pak. Each guest path resolver takes p through here first: p itself, or
// its copy in buf with slashes (a path too long for buf is left as it is, and is not found)
static const char *fwd_slashes(const char *p, char *buf, size_t n) {
    if (!p || !strchr(p, '\\') || strlen(p) >= n) return p;
    size_t i = 0; for (; p[i]; i++) buf[i] = p[i] == '\\' ? '/' : p[i];
    buf[i] = 0; return buf;
}
static int norm_rest(const char *rest, char *out, size_t n);
static int rom_overlay_path(const mount_t *m, const char *rest, char *out, size_t n);
// Normalize a relative guest path into canonical "/a/b/c" (or "/" for root). Returns 0 on invalid/overlong path (errno set).
static int cvar_norm_rel(const char *p, char *out, size_t cap) {
    if (!p || cap < 2) { errno = EINVAL; return 0; }
    char fwd[1024];
    if (strlen(p) >= sizeof fwd) { errno = ENAMETOOLONG; return 0; }
    p = fwd_slashes(p, fwd, sizeof fwd);
    if (!norm_rest(p, out, cap)) return 0;
    if (!out[0]) { out[0] = '/'; out[1] = 0; }
    return 1;
}
// Returns 1 when canonical norm_p could observe the sole cvar overlay file cvar_rel (exact file, root dir, or any parent dir of cvar_rel).
static int cvar_rel_conflicts(const char *cvar_rel, const char *norm_p) {
    if (!cvar_rel || !cvar_rel[0] || !norm_p || !norm_p[0]) return 0;
    if (!strcmp(norm_p, cvar_rel)) return 1;
    if (norm_p[0] == '/' && norm_p[1] == 0) return 1;
    size_t L = strlen(norm_p);
    return strncmp(cvar_rel, norm_p, L) == 0 && cvar_rel[L] == '/';
}
// Lock-free per-thread 64-entry (32 sets x 2 ways, pseudo-LRU) path memo for immutable fast_img RomFS mounts (caches both hits and ENOENT/ENOTDIR misses for paths < 112 B).
enum { IMG_MEMO_SETS = 32, IMG_MEMO_WAYS = 2, IMG_MEMO_SLOTS = IMG_MEMO_SETS * IMG_MEMO_WAYS, IMG_MEMO_MAX = 112 };
typedef struct {
    const romfs_img *img;
    uint64_t img_gen;
    uint64_t hash;
    int64_t k;
    uint16_t len;
    int16_t err;
    char path[IMG_MEMO_MAX];
} img_memo_ent_t;
static __thread img_memo_ent_t t_img_memo[IMG_MEMO_SETS][IMG_MEMO_WAYS];
static __thread uint32_t t_img_memo_lru;   // bit s: next victim way (0 or 1) for set s
static int64_t img_find_memo_hashed(const romfs_img *img, uint64_t img_gen, const char *rest, size_t len, uint64_t h) {
    if (__builtin_expect(len >= IMG_MEMO_MAX, 0)) return img_find(img, rest);
    uint64_t mix = h ^ (h >> 33);
    mix *= 0xff51afd7ed558ccdull;
    unsigned set = (unsigned)(((mix >> 32) ^ ((uint64_t)(uintptr_t)img >> 4)) & (IMG_MEMO_SETS - 1));
    img_memo_ent_t *ways = t_img_memo[set];
    for (unsigned w = 0; w < IMG_MEMO_WAYS; w++) {
        img_memo_ent_t *e = &ways[w];
        if (e->img == img && e->img_gen == img_gen && e->hash == h && e->len == (uint16_t)len &&
            memcmp(e->path, rest, len) == 0) {
            if (w == 0) t_img_memo_lru |= (1u << set);
            else        t_img_memo_lru &= ~(1u << set);
            if (e->k < 0) errno = (int)e->err;
            return e->k;
        }
    }
    int64_t k = img_find(img, rest);
    unsigned victim = (t_img_memo_lru >> set) & 1u;
    if (!ways[0].img) victim = 0;
    else if (!ways[1].img) victim = 1;
    if (victim == 0) t_img_memo_lru |= (1u << set);
    else             t_img_memo_lru &= ~(1u << set);
    img_memo_ent_t *e = &ways[victim];
    e->img = img;
    e->img_gen = img_gen;
    e->hash = h;
    e->k = k;
    e->len = (uint16_t)len;
    e->err = k < 0 ? (int16_t)errno : 0;
    memcpy(e->path, rest, len);
    return k;
}
static int64_t img_find_memo(const romfs_img *img, uint64_t img_gen, const char *rest) {
    uint64_t h = 14695981039346656037ull;
    size_t len = 0;
    for (; rest[len]; len++) {
        if (__builtin_expect(len >= IMG_MEMO_MAX, 0)) return img_find(img, rest);
        h = (h ^ (uint8_t)rest[len]) * 1099511628211ull;
    }
    return img_find_memo_hashed(img, img_gen, rest, len, h);
}
// A path on an image mount: returns 1 with the mount in *mi and the entry in *k (-1 with errno set when there is none); 0 for a path on any other mount, or one an overlay folder (DM_ROMFS_OVERLAY) has, which then opens as a host file
static int img_path(const char *p, int *mi, int64_t *k) {
    char fwd[1024]; if (!p) return 0;
    size_t ln = 0;
    while (p[ln] && p[ln] != ':' && ln < sizeof fwd) ln++;
    if (ln >= sizeof fwd || p[ln] != ':') return 0;
    // Lock-free fast pass for immutable non-AOC RomFS image mounts published via fast_img.
    int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
    for (int i = 0; i < nmnt; i++) {
        if (!atomic_load_explicit(&g_mnt[i].fast_img, memory_order_acquire)) continue;
        if (mnt_nlen(&g_mnt[i]) != ln || memcmp(g_mnt[i].name, p, ln) != 0) continue;
        // Fused single pass over rest: length check, '\' -> '/' normalization, "." / ".." detection, and FNV-1a hash.
        const char *src = p + ln + 1;
        size_t max_rlen = sizeof fwd - 1 - (ln + 1);
        uint64_t h = 14695981039346656037ull;
        size_t rlen = 0;
        int has_dot = 0, has_bslash = 0;
        unsigned char prev = 0;
        for (;;) {
            unsigned char ch = (unsigned char)src[rlen];
            if (!ch) break;
            if (__builtin_expect(rlen >= max_rlen, 0)) return 0;
            if (__builtin_expect(ch == '\\', 0)) {
                if (!has_bslash) {
                    if (rlen) memcpy(fwd, src, rlen);
                    has_bslash = 1;
                }
                ch = '/';
            }
            if (has_bslash) fwd[rlen] = (char)ch;
            if (__builtin_expect(ch == '.', 0) && (prev == '/' || rlen == 0)) has_dot = 1;
            h = (h ^ (uint64_t)ch) * 1099511628211ull;
            prev = ch;
            rlen++;
        }
        const char *rest;
        if (has_bslash) { fwd[rlen] = 0; rest = fwd; }
        else rest = src;
        char normed[1024];
        if (__builtin_expect(has_dot, 0)) {
            if (!norm_rest(rest, normed, sizeof normed)) { *mi = i; *k = -1; return 1; }
            rest = normed;
        }
        if (__builtin_expect(g_mnt[i].cvar_rel[0] != 0, 0)) {
            char canon[1024];
            if (!cvar_norm_rel(rest, canon, sizeof canon)) { *mi = i; *k = -1; return 1; }
            if (cvar_rel_conflicts(g_mnt[i].cvar_rel, canon)) break;   // fall through to PATH_LOCK() overlay handling
        }
        *mi = i;
        *k = __builtin_expect(!has_dot, 1)
            ? img_find_memo_hashed(g_mnt[i].img, g_mnt[i].img_gen, rest, rlen, h)
            : img_find_memo(g_mnt[i].img, g_mnt[i].img_gen, rest);
        return 1;
    }
    if (strlen(p) >= sizeof fwd) return 0;
    p = fwd_slashes(p, fwd, sizeof fwd); const char *c = strchr(p, ':'); if (!c) return 0;
    ln = (size_t)(c - p);
    PATH_LOCK();
    for (int i = 0; i < g_nmnt; i++) {
        if (!mnt_is(&g_mnt[i], p, ln)) continue;
        if (!g_mnt[i].img) return 0;
        char normed[1024]; const char *rest = c + 1; *mi = i;
        if (strstr(rest, "/.")) { if (!norm_rest(rest, normed, sizeof normed)) { *k = -1; return 1; } rest = normed; }
        char ov[1024]; if (g_mnt[i].overlay[0] && rom_overlay_path(&g_mnt[i], rest, ov, sizeof ov)) return 0;
        *k = img_find(g_mnt[i].img, rest); return 1;
    }
    return 0;
}
static void save_old_names(const char *from, const char *to);
// live_ro: a read-only mount of a directory another mount commits into (this game's own save, mounted read-only): not immutable, so its names are scanned live and a commit shows
static Result mount_impl(const char *name, const char *dir, int ro, int txn, int live_ro) {
    if (!name || !*name || !dir || !*dir || strchr(name, ':') || strchr(name, '/') || strlen(name) >= sizeof g_mnt[0].name || strlen(dir) >= sizeof g_mnt[0].dir - 8) return RES_FAIL;
    pthread_once(&g_txn_lock_once, txn_locks_init);
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    for (int i = 0; i < g_nmnt; i++) {
        const mount_t *m = &g_mnt[i];
        const char *backing = m->commit[0] ? m->commit : m->dir;
        if (mnt_named(m, name)) {
            // Host mounts (other than add-on content) are permanent: Unmount is a no-op, so games that
            // mount, unmount, and remount the same save backing (e.g. Persona 5 Royal savedata0:) reuse it.
            // Refuse only when a different backing directory tries to claim an active mount name.
            Result r = !strcmp(backing, dir) ? RES_OK : RES_MOUNT_NAME_EXISTS;
            pthread_mutex_unlock(&g_lock); return r;
        }
    }
    if (g_nmnt >= MAX_MOUNT) die("mount table full");
    g_mnt[g_nmnt].nlen = (uint8_t)strlcpy(g_mnt[g_nmnt].name, name, sizeof g_mnt[0].name);
    g_mnt[g_nmnt].ro = ro; g_mnt[g_nmnt].immutable = ro && !txn && !live_ro; g_mnt[g_nmnt].aoc = 0; g_mnt[g_nmnt].released = 0; g_mnt[g_nmnt].overlay[0] = 0; g_mnt[g_nmnt].cvar_rel[0] = 0; g_mnt[g_nmnt].commit[0] = 0;
    atomic_store_explicit(&g_mnt[g_nmnt].fast_img, 0, memory_order_relaxed);
    g_mnt[g_nmnt].txn_root = -1;
    atomic_store(&g_mnt[g_nmnt].poison, 0);
    atomic_store(&g_mnt[g_nmnt].work_gen, 0);
    atomic_store(&g_mnt[g_nmnt].first_write_ns, 0);
    const char *overlay = !strcmp(name, "rom") ? getenv("DM_ROMFS_OVERLAY") : NULL;
    if (overlay) strlcpy(g_mnt[g_nmnt].overlay, overlay, sizeof g_mnt[0].overlay);
    // The transaction directory cannot be set up (leftovers cannot be cleared / clone failed, which really happens on a full disk): do not exit; mount the committed directory read-only -- saves still read, every write fails, commits are no-ops, the committed version is untouched, and the front end is told
    // (each of these three failures used to call die: with the phone's storage full the game exited as soon as it mounted its saves)
    int txn_err = 0, k = 0;
    while (txn && k < g_nmnt && strcmp(g_mnt[k].commit, dir)) k++;
    if (txn && k < g_nmnt) {   // a second name for a save already mounted (account and device save data are one host save): it shares that transaction, whose pending writes a new clone would drop
        strlcpy(g_mnt[g_nmnt].commit, g_mnt[k].commit, sizeof g_mnt[0].commit); strlcpy(g_mnt[g_nmnt].dir, g_mnt[k].dir, sizeof g_mnt[0].dir);
        g_mnt[g_nmnt].txn_root = g_mnt[k].txn_root;
    } else if (txn) {
        char work[1100], neu[1100]; snprintf(work, sizeof work, "%s.work", dir); snprintf(neu, sizeof neu, "%s.new", dir);
        mkdir(dir, 0755);
        save_old_names(dir, dir);   // after the cloud's save came in (it may hold such names too), and under the locks the cloud sender's snapshot takes (dm_fs_snapshot_committed)
        const char *why = NULL;
        if (!access(work, F_OK) && rm_tree(work)) why = "cannot clear the work directory left over from last time";
        else if (!access(neu, F_OK) && rm_tree(neu)) why = "cannot clear the .new left over from last time";
        else if (dm_fs_test_fail("mountclone") || clonefile(dir, work, 0))   // ENOTSUP: HFS+ and exFAT can neither clone nor swap directories (RENAME_SWAP), so no transaction can work on them
            why = errno == ENOTSUP ? "the save folder's filesystem cannot clone directories (save transactions need APFS: set DM_SAVE to a folder on an APFS volume)" : "cloning the work directory failed";
        if (why) { txn_err = errno ? errno : EIO; g_mnt[g_nmnt].ro = 1; strlcpy(g_mnt[g_nmnt].dir, dir, sizeof g_mnt[0].dir);
            LOG("[RED] save transaction: %s (%s, errno=%d) -- mounting the committed directory %s read-only instead: saves cannot be written this session, the committed version is unchanged", why, work, txn_err, dir); }
        else {
            strlcpy(g_mnt[g_nmnt].commit, dir, sizeof g_mnt[0].commit);
            g_mnt[g_nmnt].txn_root = g_nmnt;
            atomic_store(&g_mnt[g_nmnt].poison, 0);
            atomic_store(&g_mnt[g_nmnt].work_gen, 1);
            atomic_store(&g_mnt[g_nmnt].first_write_ns, 0);
            strlcpy(g_mnt[g_nmnt].dir, work, sizeof g_mnt[0].dir); }
    } else strlcpy(g_mnt[g_nmnt].dir, dir, sizeof g_mnt[0].dir);
    g_mnt[g_nmnt].img = NULL;
    struct stat ist;
    if (ro && !txn && !live_ro) {   // game files: a RomFS folder, or a RomFS image file in its place
        // A path that is neither is a stale or mistyped one (an old run command still naming the RomFS folder a rebuild replaced with RomFS.img): stop here, not at the game's
        // first failed read (Echoes of Wisdom crashed 0.3 s after nnMain, GitHub issue #615). Add-on content and system data check their own paths before they mount
        if (stat(dir, &ist) || !(S_ISDIR(ist.st_mode) || S_ISREG(ist.st_mode)))
            die("the game files %s (%s:) are missing: neither a folder nor a RomFS image (the rom mount is DM_ROMFS, or $DM_ROOT/romfs when DM_ROMFS is unset)", dir, name);
        if (S_ISREG(ist.st_mode) && !(g_mnt[g_nmnt].img = img_open(dir))) die("the game files %s are not a complete RomFS image", dir);
    }
    int idx = atomic_load_explicit(&g_nmnt, memory_order_relaxed);
    atomic_store_explicit(&g_nmnt, idx + 1, memory_order_release);
    pthread_mutex_unlock(&g_lock);
    if (txn_err) front_save_failed(txn_err);
    if (!ro && !txn) mkdir(dir, 0755);
    LOG("fs mount %s: → %s%s%s", name, txn ? g_mnt[idx].dir : dir, ro || txn_err ? " (read-only)" : txn ? " (transactional save: work directory, swapped in atomically on Commit)" : "", g_mnt[idx].overlay[0] ? " (overlay first)" : "");
    return RES_OK;
}
static Result mount_ex(const char *name, const char *dir, int ro, int txn) { return mount_impl(name, dir, ro, txn, 0); }
static Result mount(const char *name, const char *dir, int ro) { return mount_ex(name, dir, ro, 0); }

// Add-on content under a name the game gives back. On Horizon Unmount releases the name and the next mount under it gets the add-on it names: Pokémon Friends'
// AocVersionCheker mounts each add-on as "AVCtitle", reads its AocVersion/AocVersion_<label>.json and unmounts it. The host's table keeps its entries, as an open
// image file names its entry by index (IMG_HANDLE): Unmount marks an add-on's entry released (aoc_release; it keeps its name for the log, and no name lookup matches it, mnt_is), and a later mount of the same image takes that entry back,
// so cycling through the add-ons does not grow the table. A name still in use keeps its target, as mount_ex does for every mount.
static Result mount_aoc(const char *name, const char *dir) {
    {
        PATH_LOCK(); pthread_mutex_lock(&g_lock);
        int back = -1;
        for (int i = 0; i < g_nmnt; i++) {
            if (mnt_named(&g_mnt[i], name)) { pthread_mutex_unlock(&g_lock); return RES_OK; }
            if (g_mnt[i].released && !strcmp(g_mnt[i].dir, dir)) back = i;
        }
        if (back >= 0) {
            size_t nl = strlcpy(g_mnt[back].name, name, sizeof g_mnt[0].name);
            g_mnt[back].nlen = (uint8_t)(nl < sizeof g_mnt[0].name ? nl : sizeof g_mnt[0].name - 1);
            g_mnt[back].released = 0;
            atomic_store_explicit(&g_mnt[back].fast_img, 0, memory_order_release);
            pthread_mutex_unlock(&g_lock);
            LOG("fs mount %s: → %s (read-only, the entry it had before its unmount)", name, dir);
            return RES_OK;
        }
        pthread_mutex_unlock(&g_lock);
    }
    Result r = mount(name, dir, 1);   // mount_ex logs it
    if (r == RES_OK) {
        PATH_LOCK(); pthread_mutex_lock(&g_lock);
        for (int i = g_nmnt - 1; i >= 0; i--) if (mnt_named(&g_mnt[i], name)) {
            g_mnt[i].aoc = 1;
            atomic_store_explicit(&g_mnt[i].fast_img, 0, memory_order_release);
            break;
        }
        pthread_mutex_unlock(&g_lock);
    }
    return r;
}
// Unmount of an add-on content mount: the name is released, the entry and its image stay (a handle left open still reads the image it opened). 1 if the name was one
static int aoc_release(const char *name) {
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    for (int i = 0; i < g_nmnt; i++)
        if (g_mnt[i].aoc && mnt_named(&g_mnt[i], name)) {
            g_mnt[i].released = 1;
            pthread_mutex_unlock(&g_lock);
            LOG("fs unmount %s: add-on content released (%s)", name, g_mnt[i].dir);
            return 1;
        }
    pthread_mutex_unlock(&g_lock);
    return 0;
}

// APFS is case-insensitive by default, Horizon paths are case-sensitive: every component is looked up exactly by guest name.
// Ordinary host names are unchanged; only when a name collides on the host is a separate physical name chosen, with the guest name stored in an xattr.
// clonefile preserves xattr, so save Commit/remount needs no separate mapping table; enumeration must not leak physical aliases.
#define FS_GUEST_NAME "org.d2rmobile.guest-name"   // the name this host has always used: existing saves carry it, so it is kept
static int guest_name(const char *parent, const char *physical, char *out, size_t n) {
    if (!n) return 0;
    // Only the physical names chosen on a case collision (.dm-case-N) carry the xattr (set_guest_name writes it only when the physical name differs from the guest name); any other physical name is the guest name,
    // so no per-entry getxattr is needed -- that was one system call per entry when listing, seconds for the 216,000 entries Engage walks in RomFS at boot
    if (strncmp(physical, ".dm-case-", 9)) { strlcpy(out, physical, n); return 1; }
    char p[1280];
    if (snprintf(p, sizeof p, "%s/%s", parent, physical) >= (int)sizeof p) { errno = ENAMETOOLONG; return 0; }
    ssize_t k = getxattr(p, FS_GUEST_NAME, out, n - 1, 0, XATTR_NOFOLLOW);
    if (k >= 0) {
        out[k] = 0;
        if (!k || memchr(out, 0, (size_t)k) || memchr(out, '/', (size_t)k) || memchr(out, '\\', (size_t)k) || !strcmp(out, ".") || !strcmp(out, "..")) {
            strlcpy(out, physical, n);
        }
        return 1;
    }
    if (errno != ENOATTR) return 0;
    strlcpy(out, physical, n); return 1;
}
// The next entry of a directory, without . and ..: NULL at its end with errno 0, NULL with errno set when reading failed. readdir answers both with NULL and only errno tells them apart:
// a failure read as the end gave a short listing, which a name index kept for the whole run (each later open of a name after it not found) and a clean reported as done
static struct dirent *dir_next(DIR *d) {
    struct dirent *e;
    do { errno = 0; e = readdir(d); } while (e && (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")));
    return e;
}
// Name index of the directories of immutable mounts (RomFS, add-on content, system data): guest name → physical name, sorted by guest name. The mount table is resident and an immutable mount does not change for the whole process,
// so each directory's index is built once at its first lookup and stays valid. A save that fell back to read-only is scanned live: a writable mount of the same save can commit under it (upstream 9a4a3c5f8). The entry-by-entry comparison below calls getxattr on every entry of the parent directory for each path component:
// Engage's voice bank directories have 38,000 entries, and walking the whole RomFS at boot (9,680 directories) took about 17 s of black screen on the Mac and longer on the phone;
// in play every audio file Wwise opened also took tens of milliseconds, all while holding the global path lock. Callers all hold PATH_LOCK (like host_path_ex), so the index takes no lock of its own.
typedef struct { const char *guest, *phys; } name_ent;
typedef struct dir_index { struct dir_index *next; uint64_t hash; char *path; size_t n; name_ent *e; char *pool; } dir_index;
#define DIR_INDEX_SLOTS 8192
static dir_index *g_dir_index[DIR_INDEX_SLOTS];
static uint64_t fnv1a(const char *s) { uint64_t h = 1469598103934665603ull; while (*s) { h ^= (uint8_t)*s++; h *= 1099511628211ull; } return h; }
static int name_ent_cmp(const void *a, const void *b) { return strcmp(((const name_ent *)a)->guest, ((const name_ent *)b)->guest); }
// Returns NULL when it cannot be built (the directory cannot be opened or read, reading an entry's xattr fails), and nothing is kept: the caller then takes the original path, and the next lookup builds it again
static const dir_index *dir_index_get(const char *dir) {
    uint64_t h = fnv1a(dir); dir_index **slot = &g_dir_index[h % DIR_INDEX_SLOTS];
    for (dir_index *x = *slot; x; x = x->next) if (x->hash == h && !strcmp(x->path, dir)) return x;
    DIR *d = opendir(dir); if (!d) return NULL;
    // First gather the names into one pool (a physical name is stored separately only when it differs from the guest name), with offsets in off[]; they become pointers once the pool stops growing
    size_t n = 0, cap = 64, plen = 0, pcap = 4096; size_t (*off)[2] = malloc(cap * sizeof *off); char *pool = malloc(pcap);
    if (!off || !pool) die("directory index allocation failed");
    struct dirent *e; char guest[0x301]; int ok = 1;
    while ((e = dir_next(d))) {
        if (!guest_name(dir, e->d_name, guest, sizeof guest)) { ok = 0; break; }
        size_t gl = strlen(guest) + 1, same = !strcmp(guest, e->d_name), pl = same ? 0 : strlen(e->d_name) + 1;
        if (n == cap && !(off = realloc(off, (cap *= 2) * sizeof *off))) die("directory index allocation failed");
        while (plen + gl + pl > pcap) if (!(pool = realloc(pool, pcap *= 2))) die("directory index allocation failed");
        off[n][0] = plen; memcpy(pool + plen, guest, gl); plen += gl;
        off[n][1] = same ? off[n][0] : plen; if (!same) { memcpy(pool + plen, e->d_name, pl); plen += pl; }
        n++;
    }
    if (!e && errno) ok = 0;
    closedir(d);
    if (!ok) { free(off); free(pool); return NULL; }
    dir_index *x = calloc(1, sizeof *x); if (!x || !(x->path = strdup(dir)) || !(x->e = malloc((n ? n : 1) * sizeof *x->e))) die("directory index allocation failed");
    for (size_t i = 0; i < n; i++) { x->e[i].guest = pool + off[i][0]; x->e[i].phys = pool + off[i][1]; }
    free(off); qsort(x->e, n, sizeof *x->e, name_ent_cmp);
    x->hash = h; x->n = n; x->pool = pool; x->next = *slot; *slot = x;
    return x;
}
static size_t dir_index_evict_all(void) {
    if (pthread_mutex_trylock(&g_path_lock) != 0) return 0;
    size_t freed = 0;
    for (size_t i = 0; i < DIR_INDEX_SLOTS; i++) {
        dir_index *x = g_dir_index[i];
        g_dir_index[i] = NULL;
        while (x) {
            dir_index *next = x->next;
            freed += sizeof *x + (x->n ? x->n : 1) * sizeof *x->e + (x->path ? strlen(x->path) + 1 : 0);
            free(x->path);
            free(x->e);
            free(x->pool);
            free(x);
            x = next;
        }
    }
    pthread_mutex_unlock(&g_path_lock);
    return freed;
}
static int path_component(char *parent, size_t n, const char *name, int create, int immutable) {
    if (immutable && !create) {
        const dir_index *x = dir_index_get(parent);
        if (x) {
            name_ent key = {name, NULL}; const name_ent *hit = bsearch(&key, x->e, x->n, sizeof *x->e, name_ent_cmp);
            if (!hit) { errno = ENOENT; return 0; }
            size_t len = strlen(parent), k = strlen(hit->phys);
            if (len + k + 2 > n) { errno = ENAMETOOLONG; return 0; }
            parent[len] = '/'; memcpy(parent + len + 1, hit->phys, k + 1); return 1;
        }
    }
    DIR *d = opendir(parent); if (!d) return 0;
    struct dirent *e; char physical[0x301] = "", guest[0x301];
    while ((e = dir_next(d))) {
        if (!guest_name(parent, e->d_name, guest, sizeof guest)) { closedir(d); return 0; }
        if (!strcmp(guest, name)) { strlcpy(physical, e->d_name, sizeof physical); break; }
    }
    if (!e && errno) { int err = errno; closedir(d); errno = err; return 0; }   // not "not found": the name may be in what was not read
    closedir(d);
    if (!physical[0]) {
        if (!create) { errno = ENOENT; return 0; }
        strlcpy(physical, name, sizeof physical);
        char p[1280]; struct stat st;
        if (snprintf(p, sizeof p, "%s/%s", parent, physical) >= (int)sizeof p) { errno = ENAMETOOLONG; return 0; }
        if (!lstat(p, &st)) { // the exact guest name does not exist, but APFS matched the physical name to another entry
            unsigned i = 0;
            do { snprintf(physical, sizeof physical, ".dm-case-%u", ++i);
                 if (snprintf(p, sizeof p, "%s/%s", parent, physical) >= (int)sizeof p) { errno = ENAMETOOLONG; return 0; } } while (!lstat(p, &st) && i < 100000u);
        }
        if (errno != ENOENT) return 0;
    }
    size_t len = strlen(parent), k = strlen(physical);
    if (len + k + 2 > n) { errno = ENAMETOOLONG; return 0; }
    parent[len] = '/'; memcpy(parent + len + 1, physical, k + 1); return 1;
}
static int root_path(const char *root, const char *rest, char *out, size_t n) {
    strlcpy(out, root, n);
    while (*rest) {
        while (*rest == '/') rest++;
        if (!*rest) break;
        const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
        size_t k = end - rest; char part[0x301];
        if (k >= sizeof part) { errno = ENAMETOOLONG; return 0; }
        memcpy(part, rest, k); part[k] = 0;
        if (!strcmp(part, "..")) { errno = ENOENT; return 0; }
        if (strcmp(part, ".") && !path_component(out, n, part, 0, 1)) return 0;   // overlay roots are all RomFS, read-only
        rest = end;
    }
    return 1;
}
static char g_cvar_root[1024];   // the folder of the game's cvar overlay (game_cvar_mount), the first overlay root of the rom mount; "" = none
static atomic_int g_cvar_seen, g_cvar_once;   // the "reads" line logged; the overlay made (once, at the first rom mount: h_fs_MountRom)
static int rom_overlay_path(const mount_t *m, const char *rest, char *out, size_t n) {
    char *roots = strdup(m->overlay);
    if (!roots) die("rom overlay path allocation failed");
    char *save = NULL;
    for (char *root = strtok_r(roots, ":", &save); root; root = strtok_r(NULL, ":", &save)) {
        char candidate[1024];
        if (root_path(root, rest, candidate, sizeof candidate) && !access(candidate, F_OK)) {
            if (g_cvar_root[0] && !strcmp(root, g_cvar_root) && !atomic_exchange(&g_cvar_seen, 1)) LOG("fs %s:%s: the game reads its cvar file, served with the profile's cvars (DM_GAME_CVAR_SET)", m->name, rest);
            strlcpy(out, candidate, n); free(roots); return 1;
        }
    }
    int found = !m->img && root_path(m->dir, rest, out, n) && !access(out, F_OK);   // an image base is looked up by img_path
    free(roots);
    if (found) return 1;
    errno = ENOENT; return 0;
}
// The path after the mount name is normalized lexically as Horizon's PathNormalizer does: "." is dropped, ".." goes up one level, and going above the root is an error (ResultDirectoryUnobtainable on hardware, reported here as not found).
// Metroid Dread's stream sound paths are "rom:/system/snd/../../sounds/streams/...": ".." used to be reported as not found, and Atk's stream load task got an unexpected error code and aborted (main+0x1225a8c)
static int norm_rest(const char *rest, char *out, size_t n) {
    size_t len = 0; out[0] = 0;
    while (*rest) {
        while (*rest == '/') rest++;
        if (!*rest) break;
        const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
        size_t k = end - rest;
        if (k == 2 && rest[0] == '.' && rest[1] == '.') {
            if (!len) { errno = ENOENT; return 0; }
            while (len && out[len - 1] != '/') len--;
            if (len) len--;
            out[len] = 0;
        } else if (!(k == 1 && rest[0] == '.')) {
            if (len + 1 + k + 1 > n) { errno = ENAMETOOLONG; return 0; }
            out[len++] = '/'; memcpy(out + len, rest, k); len += k; out[len] = 0;
        }
        rest = end;
    }
    return 1;
}
// create only allows the last component to not exist yet; intermediate directories still need an exact match.
static int host_path_ex(const char *p, char *out, size_t n, int *ro, int create) {
    if (!p) { errno = EINVAL; return 0; }   // a null path names no mount: every caller's failure, never strchr(NULL)
    char fwd[1024];
    if (strlen(p) >= sizeof fwd) { errno = ENAMETOOLONG; return 0; }
    p = fwd_slashes(p, fwd, sizeof fwd); const char *c = strchr(p, ':');
    if (!c) { errno = ENOENT; return 0; }
    size_t ln = c - p;
    for (int i = 0; i < g_nmnt; i++) {
        if (!mnt_is(&g_mnt[i], p, ln)) continue;
        if (ro) *ro = g_mnt[i].ro;
        char normed[1024]; const char *rest = c + 1;
        if (strstr(rest, "/.")) { if (!norm_rest(rest, normed, sizeof normed)) return 0; rest = normed; }   // only paths with "." components are normalized; the rest walk component by component as before
        if (g_mnt[i].overlay[0] && !create) return rom_overlay_path(&g_mnt[i], rest, out, n);
        strlcpy(out, g_mnt[i].dir, n);
        while (*rest) {
            while (*rest == '/') rest++;
            if (!*rest) break;
            const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
            size_t k = end - rest; char part[0x301];
            if (k >= sizeof part) { errno = ENAMETOOLONG; return 0; }
            memcpy(part, rest, k); part[k] = 0;
            if (!strcmp(part, "..")) { errno = ENOENT; return 0; }
            const char *next = end; while (*next == '/') next++;
            if (strcmp(part, ".") && !path_component(out, n, part, create && !*next, g_mnt[i].immutable)) return 0;
            rest = end;
        }
        return 1;
    }
    errno = ENOENT; return 0;
}
static int host_path(const char *p, char *out, size_t n, int *ro) { return host_path_ex(p, out, n, ro, 0); }
static int set_guest_name(const char *hp, const char *path) {
    if (!hp || !path) { errno = EINVAL; return -1; }
    char fwd[1024], normed[1024];
    if (strlen(path) >= sizeof fwd) { errno = ENAMETOOLONG; return -1; }
    path = fwd_slashes(path, fwd, sizeof fwd);
    const char *c = strchr(path, ':');
    const char *rest = c ? c + 1 : path;
    if (strstr(rest, "/.") || !strcmp(rest, ".") || !strcmp(rest, "..")) {
        if (!norm_rest(rest, normed, sizeof normed)) return -1;
        rest = normed;
    }
    const char *end = rest + strlen(rest); while (end > rest && end[-1] == '/') end--;
    const char *start = end; while (start > rest && start[-1] != '/') start--;
    char guest[0x301]; size_t k = end - start;
    if (!k || k >= sizeof guest) { errno = k ? ENAMETOOLONG : EINVAL; return -1; }
    memcpy(guest, start, k); guest[k] = 0;
    if (!strcmp(guest, ".") || !strcmp(guest, "..")) { errno = EINVAL; return -1; }
    const char *sl = strrchr(hp, '/');
    const char *physical = sl ? sl + 1 : hp;
    if (strcmp(physical, guest)) return setxattr(hp, FS_GUEST_NAME, guest, strlen(guest), 0, XATTR_NOFOLLOW);
    if (!removexattr(hp, FS_GUEST_NAME, XATTR_NOFOLLOW) || errno == ENOATTR) return 0;
    return -1;
}
// Hosts before fwd_slashes took a backslash in a save path as part of the name: save:\savedata0.bin is the file "\savedata0.bin", and save:\dir\f the file "\dir\f" in the save's root.
// Such a name can no longer be reached, so the save reads as empty. At each mount of a committed save, every entry with one moves to the name the game asks for today: entries in from go to
// to, folders on the way are made, and a folder that already exists there is merged. A rename keeps the contents and is atomic, and a kill partway is finished by the next mount, so this needs
// no transaction and no record of what was done. An entry whose new name is taken (the game wrote a new save since), or that would leave its folder (".."), stays as it is.
static void save_old_names(const char *from, const char *to) {
    DIR *d = opendir(from); if (!d) return;
    char **names = NULL; size_t count = 0, cap = 0; struct dirent *e;   // read first: a directory that changes while it is read can skip entries
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (count == cap) { char **w = realloc(names, (cap = cap ? cap * 2 : 16) * sizeof *names); if (!w) break; names = w; }
        if (!(names[count] = strdup(e->d_name))) break;
        count++;
    }
    closedir(d);
    int same = !strcmp(from, to);
    for (size_t i = 0; i < count; i++) {
        char src[1280], dst[1280], guest[0x301], part[0x301] = ""; struct stat st, ds;
        snprintf(src, sizeof src, "%s/%s", from, names[i]);
        if (lstat(src, &st) || !guest_name(from, names[i], guest, sizeof guest)) continue;
        int isdir = S_ISDIR(st.st_mode);
        if (same && !strchr(guest, '\\')) { if (isdir) save_old_names(src, src); continue; }   // nearly every entry: no lookup in a folder that may be large
        strlcpy(dst, to, sizeof dst);
        int ok = 1;
        for (const char *s = guest; ok && *s; ) {
            while (*s == '\\') s++;
            size_t k = strcspn(s, "\\"); if (!k) break;
            memcpy(part, s, k); part[k] = 0; s += k;
            while (*s == '\\') s++;
            ok = strcmp(part, ".") && strcmp(part, "..") && path_component(dst, sizeof dst, part, 1, 0);
            if (ok && *s) {   // a folder on the way
                if (!lstat(dst, &ds)) ok = S_ISDIR(ds.st_mode);
                else ok = !mkdir(dst, 0755) && !set_guest_name(dst, part);
            }
        }
        if (!ok) LOG("save: %s stays as it is: it has no place under today's path rules", src);
        else if (lstat(dst, &ds)) {
            if (rename(src, dst) || set_guest_name(dst, part)) LOG("save: %s could not become %s (errno=%d)", src, dst, errno);
            else { LOG("save: %s is now %s (a name from a host before backslashes separated paths)", src, dst); if (isdir) save_old_names(dst, dst); }
        } else if (isdir && S_ISDIR(ds.st_mode)) { save_old_names(src, dst); rmdir(src); }   // rmdir refuses a folder that still holds an entry that stayed
        else LOG("save: %s stays as it is: %s already exists (the game cannot see the old one)", src, dst);
    }
    for (size_t i = 0; i < count; i++) free(names[i]);
    free(names);
}
static Result err_res(const char *op, const char *path) {
    if (errno == ENOENT || errno == ENOTDIR) { if (g_flag.fs) LOG("fs %s not found: %s", op, path); return RES_PATH_NOT_FOUND; }   // Logged under DM_FS=1 (the game often probes with "not found", not logged by default)
    if (errno == EEXIST) return RES_PATH_EXISTS;
    LOG("fs %s %s failed errno=%d", op, path, errno); return RES_FAIL;
}
// Refuse the next commit of the save transaction behind a guest path's mount (aliases share it), found by the mount name, so a failure before any physical path exists counts too.
// Read-only and non-transactional mounts have none. Callers hold the path lock. Returns whether a transaction was marked.
static int save_poison_path(const char *path, int e) {
    const char *c = path ? strchr(path, ':') : NULL;
    for (int i = 0; c && i < g_nmnt; i++) if (mnt_is(&g_mnt[i], path, (size_t)(c - path))) {
        if (g_mnt[i].ro || g_mnt[i].txn_root < 0) return 0;
        save_poison_txn(g_mnt[i].txn_root, e); return 1;
    }
    return 0;
}
// What the guest asked for cannot be done (missing, existing, wrong type, not empty, a bad name or argument): Horizon answers these too, and the working copy is unchanged.
// Any other error (ENOSPC, EIO, EACCES, EMFILE...) is the host's, where Horizon's save storage never fails: the game does not check, and its next Commit would publish an incomplete save.
static int fs_guest_error(int e) { return e == ENOENT || e == ENOTDIR || e == EEXIST || e == EISDIR || e == ENOTEMPTY || e == ENAMETOOLONG || e == EILSEQ || e == EINVAL; }
// The result of a failed change in a writable mount: a host error also refuses the save's next commit (the committed version stays, the front end is told).
static Result save_path_error(const char *op, const char *path) {
    int e = errno;
    if (!fs_guest_error(e)) save_poison_path(path, e);
    errno = e; return err_res(op, path);
}
// Cap repeated read-only write errors: a save manager retrying failed writes in a tight loop (e.g. after ENOSPC or non-APFS fallback) can otherwise flood the log
static _Atomic uint64_t g_ro_write_logs;
static void log_ro_write(const char *path) {
    uint64_t k = atomic_fetch_add(&g_ro_write_logs, 1);
    if (k < 8) LOG("fs write to a read-only mount: %s", path);
    else if (k == 8) LOG("fs write to a read-only mount: %s (suppressing further messages)", path);
}
// Name resolution shares one lock with create/rename/enumerate, aliases and xattr are published to the guest together.
#define HP_ACCESS(path, create, mutating) PATH_LOCK(); char hp[1024]; int ro = 0; if (!host_path_ex(path, hp, sizeof hp, &ro, create)) return (mutating) ? save_path_error("path", path) : err_res("path", path)
#define HP_EX(path, create) HP_ACCESS(path, create, 0)
#define HP(path) HP_EX(path, 0)
#define RW() if (ro) { log_ro_write(hp); return RES_FAIL; }
// Create directory / create file: if the target exists, answer "already exists" as a writable mount would -- that is the only failure the game understands (the original save storage never fails to write); with a generic failure it carries on with a null handle
#define RW_CREATE() if (ro) { if (!access(hp, F_OK)) return RES_PATH_EXISTS; log_ro_write(hp); return RES_FAIL; }

// ---------- Mount ----------
HLE_FORCE_DIRECT("_ZN2nn2fs22QueryMountRomCacheSizeEPm", "fsp-srv; rom reads the host directory directly, the cache gets only the minimum size", Result, h_fs_QueryRomCache, size_t *out) { *out = 0x1000; return RES_OK; }
// The game's own cvar overlay served from the profile (game.py cvar_file / cvar rows, game_cvar.h; Star Fox's rom:/veclipse_build.cvar, which it reads at start, the first file to
// set a variable winning over its data cvars): when the game mounts its RomFS, the file is read as the game would (an overlay folder first, then the image or folder), the set's
// variables are put in it (DM_GAME_CVAR_SET: unset or empty balanced, battery, off none; DM_GAME_CVARS=<name>=<value>,... on top, for tests), and the result is written to a
// folder of the app's temporary directory that becomes the mount's first overlay root, so every open, stat and listing of the path takes it. Read once, when the game mounts it:
// a preset changed in game applies at the next start. iOS cannot ship an overlay folder (DM_ROMFS_OVERLAY); this needs none. A file the merge cannot read stays the game's own
static void game_cvar_mount(const char *name) {
    const char *file = DM_GAME_CVAR_FILE, *e = getenv("DM_GAME_CVARS"), *sw = getenv("DM_GAME_CVAR_SET");
    if (!*file) { if (e && *e) LOG("[RED] DM_GAME_CVARS: this game's profile names no cvar file (cvar_file); ignored"); return; }
    const char *set = !sw || !*sw ? "balanced" : !strcmp(sw, "off") || !strcmp(sw, "0") ? NULL : sw;
    if (set && strcmp(set, "balanced") && strcmp(set, "battery")) { LOG("[RED] DM_GAME_CVAR_SET=%s: must be balanced, battery or off; using balanced", sw); set = "balanced"; }
    static cvar_list l; memset(&l, 0, sizeof l);
    cvar_rows(&l, DM_GAME_CVAR_ROWS, set);
    char bad[128]; int nbad = cvar_env(&l, e, bad, sizeof bad);
    if (nbad) LOG("[RED] DM_GAME_CVARS: %d item%s not taken (the first: %s): <name>=<true|false|number|\"string\">, separated by commas", nbad, nbad == 1 ? "" : "s", bad);
    if (!l.n) { LOG("fs rom:%s: the game's own cvars (%s)", file, set ? "no variable in the profile's set" : "DM_GAME_CVAR_SET=off"); return; }
    PATH_LOCK();
    int i = 0; while (i < g_nmnt && !mnt_named(&g_mnt[i], name)) i++;
    if (i == g_nmnt) return;
    static char orig[0x10000], out[0x14000]; ssize_t on = -1; char hp[1100];
    int host = g_mnt[i].overlay[0] && rom_overlay_path(&g_mnt[i], file, hp, sizeof hp);   // an overlay folder's copy first (or the folder mount's file)
    if (!host && !g_mnt[i].img) host = snprintf(hp, sizeof hp, "%s%s", g_mnt[i].dir, file) < (int)sizeof hp;
    int absent = 0, err = 0;   // no such file: the list alone; a file that is there but cannot be read whole (a folder of that name, a read error): the game's own, never the list without its entries
    if (host) { int fd = open(hp, O_RDONLY); if (fd >= 0) { on = read(fd, orig, sizeof orig); err = errno; close(fd); } else absent = errno == ENOENT || errno == ENOTDIR, err = errno; }
    else if (g_mnt[i].img) { int64_t k = img_find(g_mnt[i].img, file); const img_ent *x = k >= 0 ? &g_mnt[i].img->e[k] : NULL;
        if (!x) absent = 1;
        else if (x->type && x->b >= sizeof orig) on = (ssize_t)sizeof orig;
        else if (x->type && romfs_image_read_ent(g_mnt[i].img, x, orig, (size_t)x->b, 0) == (ssize_t)x->b) on = (ssize_t)x->b;
        else err = x->type ? errno : EISDIR; }
    if (on == (ssize_t)sizeof orig) { LOG("[RED] fs rom:%s: larger than %zu bytes; the game reads its own cvars", file, sizeof orig); return; }
    if (on < 0 && !absent) { LOG("[RED] fs rom:%s: cannot read the game's own file (errno %d); the game reads its own cvars", file, err); return; }
    long n = cvar_merge(on >= 0 ? orig : NULL, on >= 0 ? (size_t)on : 0, &l, out, sizeof out);
    if (n < 0) { LOG("[RED] fs rom:%s: not a JSON object the host can add to; the game reads its own cvars", file); return; }
    char root[1024], tmp[1024], path[1200];
    const char *td = getenv("TMPDIR");   // the app's temporary folder (iOS sets it to the sandbox's tmp; a test points it at its own folder), else the user's
    if (td && *td) snprintf(tmp, sizeof tmp, "%s%s", td, td[strlen(td) - 1] == '/' ? "" : "/");
    else if (!confstr(_CS_DARWIN_USER_TEMP_DIR, tmp, sizeof tmp)) snprintf(tmp, sizeof tmp, "/tmp/");
    snprintf(root, sizeof root, "%snx18-cvars-%s", tmp, DM_GAME_ID);
    snprintf(path, sizeof path, "%s%s", root, file);
    mkdir(root, 0755);
    for (char *c = path + strlen(root) + 1; (c = strchr(c, '/')); c++) { *c = 0; mkdir(path, 0755); *c = '/'; }   // the file's folders
    char part[1210]; snprintf(part, sizeof part, "%s.part", path);
    int fd = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    int werr = 0;
    if (fd < 0) werr = errno;
    else {
        if (write(fd, out, (size_t)n) != (ssize_t)n) werr = errno;
        if (close(fd) && !werr) werr = errno;
        if (!werr && rename(part, path)) werr = errno;
        if (werr) unlink(part);
    }
    if (werr) { LOG("[RED] fs rom:%s: cannot write the cvar overlay (errno %d); the game reads its own cvars", file, werr); return; }
    char ov[sizeof g_mnt[0].overlay];
    if (snprintf(ov, sizeof ov, "%s%s%s", root, g_mnt[i].overlay[0] ? ":" : "", g_mnt[i].overlay) >= (int)sizeof ov) { LOG("[RED] fs rom:%s: overlay roots too long; the game reads its own cvars", file); return; }
    strlcpy(g_mnt[i].overlay, ov, sizeof g_mnt[i].overlay); strlcpy(g_cvar_root, root, sizeof g_cvar_root);
    char note[1024]; size_t o = 0; note[0] = 0;
    for (int k = 0; k < l.n && o < sizeof note - 2; k++) { int w = snprintf(note + o, sizeof note - o, " %s=%s%s", l.v[k].name, l.v[k].value, l.v[k].from == 'e' ? " (DM_GAME_CVARS)" : ""); if (w < 0) break; o += (size_t)w; }
    LOG("fs rom:%s: served with %d cvar%s (set %s%s):%s", file, l.n, l.n == 1 ? "" : "s", set ? set : "off", on >= 0 ? "" : "; the game has no such file", note);
}
static Result mount_rom_dir(const char *name, const char *dir, int primary_rom) {
    Result r = mount(name, dir, 1);
    const char *overlay = primary_rom ? getenv("DM_ROMFS_OVERLAY") : NULL;
    if (r == RES_OK && overlay) {
        PATH_LOCK();
        for (int i = 0; i < g_nmnt; i++) if (mnt_named(&g_mnt[i], name)) {
            strlcpy(g_mnt[i].overlay, overlay, sizeof g_mnt[i].overlay); break;
        }
    }
    if (r == RES_OK && primary_rom && !strcmp(name, "rom") && !atomic_exchange(&g_cvar_once, 1)) game_cvar_mount(name);
    if (r == RES_OK) {
        PATH_LOCK();
        for (int i = 0; i < g_nmnt; i++) if (mnt_named(&g_mnt[i], name)) {
            if (g_mnt[i].img && !g_mnt[i].aoc && !g_mnt[i].released &&
                !atomic_load_explicit(&g_mnt[i].fast_img, memory_order_relaxed)) {
                const char *cf = DM_GAME_CVAR_FILE;
                if (!g_mnt[i].overlay[0]) {
                    g_mnt[i].cvar_rel[0] = 0;
                    g_mnt[i].img_gen = atomic_fetch_add_explicit(&g_img_gen_seq, 1, memory_order_relaxed) + 1;
                    atomic_store_explicit(&g_mnt[i].fast_img, 1, memory_order_release);
                } else if (g_cvar_root[0] && !strcmp(g_mnt[i].overlay, g_cvar_root) &&
                           cf[0] && cvar_norm_rel(cf, g_mnt[i].cvar_rel, sizeof g_mnt[i].cvar_rel)) {
                    g_mnt[i].img_gen = atomic_fetch_add_explicit(&g_img_gen_seq, 1, memory_order_relaxed) + 1;
                    atomic_store_explicit(&g_mnt[i].fast_img, 1, memory_order_release);
                }
            }
            break;
        }
    }
    return r;
}
static int rom_program_dir(char *dir, size_t n, int index) {
    if (index < 0) return 0;
    char base_buf[1024], base[1024];
    strlcpy(base, envdir("DM_ROMFS", "romfs", base_buf, sizeof base_buf), sizeof base);
    size_t blen = strlen(base);
    while (blen > 1 && base[blen - 1] == '/') base[--blen] = '\0';
    const char *slash = strrchr(base, '/');
    char parent[1024];
    if (!slash) {
        strlcpy(parent, ".", sizeof parent);
    } else if (slash == base) {
        strlcpy(parent, "/", sizeof parent);
    } else {
        size_t plen = (size_t)(slash - base);
        if (plen >= sizeof parent) return 0;
        memcpy(parent, base, plen);
        parent[plen] = '\0';
    }
    const char *sep = (!strcmp(parent, "/")) ? "" : "/";
    struct stat st;
    if (snprintf(dir, n, "%s%sromfs_programs/%d.img", parent, sep, index) < (int)n &&
        !stat(dir, &st) && S_ISREG(st.st_mode))
        return 1;
    if (snprintf(dir, n, "%s%sromfs_programs/%d", parent, sep, index) < (int)n &&
        !stat(dir, &st) && S_ISDIR(st.st_mode))
        return 1;
    return 0;
}
HLE_FORCE("_ZN2nn2fs8MountRomEPKcPvm", "fsp-srv; rom → host RomFS directory", Result, h_fs_MountRom, const char *name, void *cache, size_t sz) { dm_thread_service_request();
    (void)cache; (void)sz; char b[1024];
    return mount_rom_dir(name, envdir("DM_ROMFS", "romfs", b, sizeof b), 1);
}
// Add-on content (DLC) RomFS: DM_AOC_DIR/<index>/, extracted from the player's DLC NSPs by the packing script; mounted read-only, using the directory index like rom.
// The owned index list is reported by the aoc calls in hle_misc.c from the same directory; the game only mounts indices it was given, and a missing directory answers "target not found" (fs 2-1002, as on hardware without that DLC)
#define RES_TARGET_NOT_FOUND 0x7D402u   // fs module 2, description 1002
// The cache a Query…CacheSize asks for is, on Horizon, the RomFS's file table as RomFsFileSystem::GetRequiredWorkingMemorySize sizes it: the directory and file hash tables (4 bytes a bucket)
// and entries (0x18 / 0x20 bytes plus the name, padded to 4). The host reads the files directly and needs no cache, but games take it from heaps sized for the real answer:
// Mario Kart 8 Deluxe mounts its add-on content (two files) with a cache from its 0x3130-byte AocHeap, and with a 4 KB answer the decryption buffer that follows came back null (main+0x87376c).
static size_t romfs_buckets(size_t n) {   // the hash table size of the RomFS builder: 3 below 3 entries, odd below 19, else the next number with no prime factor up to 17
    if (n < 3) return 3;
    if (n < 19) return n | 1;
    while (n < SIZE_MAX && !(n % 2 && n % 3 && n % 5 && n % 7 && n % 11 && n % 13 && n % 17)) n++;
    return n;
}
static void romfs_tables(const char *dir, size_t *ndir, size_t *dbytes, size_t *nfile, size_t *fbytes, int depth) {
    DIR *d = opendir(dir); struct dirent *e; char hp[1280], g[256];
    if (!d) return;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || !guest_name(dir, e->d_name, g, sizeof g)) continue;
        size_t name = (strlen(g) + 3) & ~(size_t)3;
        if (e->d_type == DT_DIR) {
            ++*ndir; *dbytes += 0x18 + name;
            if (depth < 64 && snprintf(hp, sizeof hp, "%s/%s", dir, e->d_name) < (int)sizeof hp) romfs_tables(hp, ndir, dbytes, nfile, fbytes, depth + 1);
        } else { ++*nfile; *fbytes += 0x20 + name; }
    }
    closedir(d);
}
static size_t romfs_work_size(const char *dir) {
    size_t ndir = 1, dbytes = 0x18, nfile = 0, fbytes = 0;   // the root directory has an entry with an empty name
    struct stat st;
    if (!stat(dir, &st) && S_ISREG(st.st_mode)) {
        romfs_img *m = img_open(dir);
        if (!m) return 0x1000;
        for (uint64_t k = 1; k < m->n; k++) {
            const img_ent *e = &m->e[k]; size_t name = (e->nlen + 3) & ~(size_t)3;
            if (e->type) { nfile++; fbytes += 0x20 + name; }
            else { ndir++; dbytes += 0x18 + name; }
        }
        romfs_image_close(m);
    } else romfs_tables(dir, &ndir, &dbytes, &nfile, &fbytes, 0);
    return 4 * romfs_buckets(ndir) + dbytes + 4 * romfs_buckets(nfile) + fbytes;
}
static int aoc_dir(char *dir, size_t n, int index) {
    const char *base = getenv("DM_AOC_DIR"); struct stat st;
    if (base && *base && snprintf(dir, n, "%s/%d.img", base, index) < (int)n && !stat(dir, &st) && S_ISREG(st.st_mode)) return 1;
    return base && *base && snprintf(dir, n, "%s/%d", base, index) < (int)n && !stat(dir, &st) && S_ISDIR(st.st_mode);
}
HLE_FORCE("_ZN2nn2fs31QueryMountAddOnContentCacheSizeEPmi", "fsp-srv; add-on content reads the host directory directly, the cache is the size of its RomFS file table", Result, h_fs_QueryAocCache, size_t *out, int index) {
    char dir[1024];
    *out = aoc_dir(dir, sizeof dir, index) ? romfs_work_size(dir) : 0x1000;   // an index the host does not have: the earlier minimum; the mount then fails
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs17MountAddOnContentEPKciPvm", "fsp-srv; add-on content → DM_AOC_DIR/<index> (read-only)", Result, h_fs_MountAoc, const char *name, int index, void *cache, size_t sz) {
    (void)cache; (void)sz; char dir[1024];
    if (!aoc_dir(dir, sizeof dir, index)) {
        LOG("fs mount add-on content %s: index %d does not exist (DM_AOC_DIR=%s)", name, index, getenv("DM_AOC_DIR") ? getenv("DM_AOC_DIR") : "unset");
        return RES_TARGET_NOT_FOUND;
    }
    return mount_aoc(name, dir);
}
// System data archives are firmware content, which the host does not have. The one a game has needed so far is 0100000000000802, MiiModel (Mario Kart 8 Deluxe mounts it as MiiResource: and
// builds Mii heads from it at boot, for the title screen's demo race): the host writes a stand-in with every part empty (hle_mii.c dm_mii_standin) into <DM_TEMP>_sysdata/<id> and mounts it
// read-only. Any other archive answers "target not found", as for a title that is not installed
#define SYSDATA_MIIMODEL 0x0100000000000802ull
int dm_mii_standin(const char *dir);
__attribute__((weak)) int dm_mii_model_dir_valid(const char *dir) { (void)dir; return 0; }
static int sysdata_dir(char *dir, size_t n, uint64_t id) {
    char t[1024];
    if (id != SYSDATA_MIIMODEL) return 0;
    const char *custom = getenv("DM_MII_MODEL_DIR");
    if (custom && *custom && dm_mii_model_dir_valid(custom) &&
        snprintf(dir, n, "%s", custom) < (int)n) {
        static int logged_real;
        if (!logged_real) { logged_real = 1; LOG("mii: MiiModel system data mounted from DM_MII_MODEL_DIR"); }
        return 1;
    }
    if (snprintf(dir, n, "%s_sysdata/%016llx", envdir("DM_TEMP", "run/platform/temp", t, sizeof t), (unsigned long long)id) >= (int)n) return 0;
    return dm_mii_standin(dir);
}
HLE_FORCE("_ZN2nn2fs29QueryMountSystemDataCacheSizeEPmNS_3ncm12SystemDataIdE", "fsp-srv; system data reads the host directory directly, the cache is the size of its RomFS file table", Result, h_fs_QuerySysDataCache, size_t *out, uint64_t id) {
    char dir[1024];
    *out = sysdata_dir(dir, sizeof dir, id) ? romfs_work_size(dir) : 0x1000;
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs15MountSystemDataEPKcNS_3ncm12SystemDataIdEPvm", "fsp-srv; system data: the host's MiiModel stand-in, nothing else", Result, h_fs_MountSysData, const char *name, uint64_t id, void *cache, size_t sz) {
    (void)cache; (void)sz; char dir[1024];
    if (!sysdata_dir(dir, sizeof dir, id)) { LOG("[RED] fs mount system data %s: the host has no %016llx", name, (unsigned long long)id); return RES_TARGET_NOT_FOUND; }
    Result r = mount(name, dir, 1);
    if (r == RES_OK) {
        PATH_LOCK();
        for (int i = 0; i < g_nmnt; i++) if (mnt_named(&g_mnt[i], name)) {
            if (g_mnt[i].img && !g_mnt[i].aoc && !g_mnt[i].released && !g_mnt[i].overlay[0] &&
                !atomic_load_explicit(&g_mnt[i].fast_img, memory_order_relaxed)) {
                g_mnt[i].cvar_rel[0] = 0;
                g_mnt[i].img_gen = atomic_fetch_add_explicit(&g_img_gen_seq, 1, memory_order_relaxed) + 1;
                atomic_store_explicit(&g_mnt[i].fast_img, 1, memory_order_release);
            }
            break;
        }
    }
    return r;
}
static int host_mounted(const char *name) {
    if (!name) return 0;
    size_t ln = strlen(name);
    int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
    for (int i = 0; i < nmnt; i++) {
        if (atomic_load_explicit(&g_mnt[i].fast_img, memory_order_acquire) &&
            mnt_nlen(&g_mnt[i]) == ln && !memcmp(g_mnt[i].name, name, ln))
            return 1;
    }
    PATH_LOCK();
    for (int i = 0; i < g_nmnt; i++) if (mnt_is(&g_mnt[i], name, ln)) return 1;
    return 0;
}
// IsMounted: the original SDK checks its own mount table, which the host's mounts never enter. Engage (IL2CPP) uses it to check whether "rom:" is mounted before opening a file; a "no" fails with an invalid-parameter error (0x57) and global-metadata.dat cannot be opened
HLE_FORCE_DIRECT("_ZN2nn2fs9IsMountedEPKc", "fsp-srv; looks up the host mount table", int, h_fs_IsMounted, const char *name) { return host_mounted(name); }   // bool in w0: 1 / 0
// IsPathMounted / GetPathLengthMax: the SDK's C library (nnmusl) checks every path with them before it calls nn::fs (sdk+0x8ef50, under open / stat / opendir), and the original SDK answers from
// its own empty mount table. Ace Attorney Investigations Collection (Unity 2022 IL2CPP): File.Exists → SystemNative_Stat → stat → open failed with no nn::fs call at all, so Addressables
// never found StreamingAssets/aa/settings.json and the game crashed on a null asset (main+0x31100ec; found by armyja, GitHub issue #18). The mount name is the part before ':', as in FindFileSystem
HLE_FORCE_DIRECT("_ZN2nn2fs13IsPathMountedEPKc", "fsp-srv; looks up the host mount table", int, h_fs_IsPathMounted, const char *path) {   // bool in w0: 1 / 0
    const char *c = path ? strchr(path, ':') : NULL;
    if (!c) {
        if (g_flag.fs) LOG("fs path not mounted: %s", path ? path : "(null)");
        return 0;
    }
    size_t ln = (size_t)(c - path);
    int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
    for (int i = 0; i < nmnt; i++) {
        if (atomic_load_explicit(&g_mnt[i].fast_img, memory_order_acquire) &&
            mnt_nlen(&g_mnt[i]) == ln && !memcmp(g_mnt[i].name, path, ln))
            return 1;
    }
    PATH_LOCK();
    for (int i = 0; i < g_nmnt; i++) if (mnt_is(&g_mnt[i], path, ln)) return 1;
    if (g_flag.fs) LOG("fs path not mounted: %s", path);
    return 0;
}
// The length limits nnmusl checks next (sdk+0x8f17c..0x8f254): Horizon's 0x300 bytes for paths and entry names, and no separate UTF-16 limit (false skips that check)
HLE_FORCE_DIRECT("_ZN2nn2fs16GetPathLengthMaxEPmPKc", "fsp-srv; every host mount takes Horizon's 0x300-byte paths", Result, h_fs_GetPathLengthMax, uint64_t *out, const char *path) {
    (void)path; *out = 0x300; return RES_OK;
}
HLE_FORCE_DIRECT("_ZN2nn2fs21GetEntryNameLengthMaxEPmPKc", "fsp-srv; every host mount takes Horizon's 0x300-byte entry names", Result, h_fs_GetEntryNameLengthMax, uint64_t *out, const char *path) {
    (void)path; *out = 0x300; return RES_OK;
}
HLE_FORCE_DIRECT("_ZN2nn2fs21GetUtf16PathLengthMaxEPbPmPKc", "fsp-srv; host mounts have no UTF-16 path limit", Result, h_fs_GetUtf16PathLengthMax, uint8_t *limited, uint64_t *out, const char *path) {
    (void)path; *limited = 0; *out = 0x300; return RES_OK;
}
HLE_FORCE_DIRECT("_ZN2nn2fs26GetUtf16EntryNameLengthMaxEPbPmPKc", "fsp-srv; host mounts have no UTF-16 entry name limit", Result, h_fs_GetUtf16EntryNameLengthMax, uint8_t *limited, uint64_t *out, const char *path) {
    (void)path; *limited = 0; *out = 0x300; return RES_OK;
}
HLE_FORCE("_ZN2nn2fs21MountTemporaryStorageEPKc", "fsp-srv; temporary storage → host directory", Result, h_fs_MountTemp, const char *name) {
    char b[1024]; return mount(name, envdir("DM_TEMP", "run/platform/temp", b, sizeof b), 0);
}
// Cache storage (Tears of the Kingdom; its first list call opened fsp-srv and aborted in sm::Initialize): storage <index> is the host folder <temporary storage>_cache<index>,
// created when it is created or mounted. The list reports none (a fresh console), so the game creates its storage at every boot; creating an existing one succeeds
static const char *cache_dir(int index, char *b, size_t n) { char t[1024]; snprintf(b, n, "%s_cache%d", envdir("DM_TEMP", "run/platform/temp", t, sizeof t), index); return b; }
HLE_FORCE_DIRECT("_ZN2nn2fs20OpenCacheStorageListEPNS0_22CacheStorageListHandleE", "fsp-srv; cache storage list: reports none", Result, h_fs_OpenCacheList, void *h) { (void)h; return RES_OK; }
HLE_FORCE_DIRECT("_ZN2nn2fs20ReadCacheStorageListEPiPNS0_16CacheStorageInfoENS0_22CacheStorageListHandleEi", "fsp-srv; cache storage list: reports none", Result, h_fs_ReadCacheList,
          int *n, void *info, uint64_t h, int max) { (void)info; (void)h; (void)max; *n = 0; return RES_OK; }
HLE_FORCE_DIRECT("_ZN2nn2fs21CloseCacheStorageListENS0_22CacheStorageListHandleE", "fsp-srv; cache storage list", void, h_fs_CloseCacheList, uint64_t h) { (void)h; }
HLE_FORCE("_ZN2nn2fs18CreateCacheStorageEill", "fsp-srv; cache storage → host directory", Result, h_fs_CreateCache, int index, int64_t size, int64_t journal) {
    char b[1100]; LOG("fs create cache storage %d (%lld bytes, journal %lld) → %s", index, (long long)size, (long long)journal, cache_dir(index, b, sizeof b)); mkdir(b, 0755); return RES_OK;
}
HLE_FORCE("_ZN2nn2fs17MountCacheStorageEPKci", "fsp-srv; cache storage → host directory", Result, h_fs_MountCache, const char *name, int index) {
    char b[1100]; cache_dir(index, b, sizeof b); mkdir(b, 0755); return mount(name, b, 0);
}
HLE_FORCE("_ZN2nn2fs18DeleteCacheStorageEi", "fsp-srv; cache storage → deletes the host directory", Result, h_fs_DeleteCache, int index) {
    char b[1100]; rm_tree(cache_dir(index, b, sizeof b)); return RES_OK;
}
HLE_FORCE("_ZN2nn2fs17MountCacheStorageEPKc", "fsp-srv; cache storage 0 → host directory (SDK 11 one-argument form, Monster Hunter Rise)", Result, h_fs_MountCache0, const char *name) { return h_fs_MountCache(name, 0); }
// Save data size and extension (upstream 325b9973a). The application's control data (control.nacp, nn::ns::ApplicationControlProperty, 0x4000 bytes, little-endian) names the
// sizes: DM_CONTROL_NACP, else control.nacp beside DM_ROMFS (the NSP script's extraction folder <version>/{RomFS,control.nacp}). The packed apps carry no control.nacp, so there
// the host falls back to 512 MB data and 256 MB journal (seedds/nxnative 568fa75, MIT: size - journal = 256 MB for Little Busters!, while large commits like Kirby Air Riders fit within journal - 32 KB).
// 0: len bytes read at off; -1: no file; -2: too short. path_out: the file it looked for, for the log
// Cached 0x4000 B control.nacp buffer: avoids repeated open/pread/close on GetApplicationControlProperty and save-size queries.
typedef union { pthread_mutex_t mu; char pad[128]; } nacp_mu_line_t;
_Alignas(128) static nacp_mu_line_t g_nacp_mu_line_ __attribute__((aligned(128), used)) = { .mu = PTHREAD_MUTEX_INITIALIZER };
static struct {
    int valid;
    char path[1100];
    uint8_t buf[0x4000];
    size_t len;
    dev_t dev;
    ino_t ino;
    off_t fsize;
    long mtime_s, mtime_ns;
    long ctime_s, ctime_ns;
} g_nacp_cache;

static int control_nacp_read(off_t off, void *out, size_t len, char *path_out, size_t path_cap) {
    char p[1100], b[1024]; const char *e = getenv("DM_CONTROL_NACP");
    if (e && *e) snprintf(p, sizeof p, "%s", e);
    else {
        snprintf(p, sizeof p, "%s", envdir("DM_ROMFS", "romfs", b, sizeof b));
        size_t k = strlen(p); while (k > 1 && p[k - 1] == '/') p[--k] = 0;
        char *sl = strrchr(p, '/'); if (sl) sl[1] = 0; else p[0] = 0;
        strlcat(p, "control.nacp", sizeof p);
    }
    if (path_out && path_cap) strlcpy(path_out, p, path_cap);
    if (off < 0) return -2;
    if ((uint64_t)off <= sizeof g_nacp_cache.buf && len <= sizeof g_nacp_cache.buf - (uint64_t)off) {
        pthread_mutex_lock(&g_nacp_mu_line_.mu);
        int hit = g_nacp_cache.valid && strcmp(g_nacp_cache.path, p) == 0;
        if (hit && g_t0_ns == 0) {
            struct stat st;
            if (stat(p, &st) != 0) {
                g_nacp_cache.valid = 0;
                pthread_mutex_unlock(&g_nacp_mu_line_.mu);
                return -1;
            }
            if (st.st_dev != g_nacp_cache.dev || st.st_ino != g_nacp_cache.ino || st.st_size != g_nacp_cache.fsize ||
                st.st_mtimespec.tv_sec != g_nacp_cache.mtime_s || st.st_mtimespec.tv_nsec != g_nacp_cache.mtime_ns ||
                st.st_ctimespec.tv_sec != g_nacp_cache.ctime_s || st.st_ctimespec.tv_nsec != g_nacp_cache.ctime_ns) {
                hit = 0;
            }
        }
        if (!hit) {
            int fd = open(p, O_RDONLY);
            if (fd < 0) {
                pthread_mutex_unlock(&g_nacp_mu_line_.mu);
                return -1;
            }
            struct stat st;
            int st_ok = (fstat(fd, &st) == 0);
            size_t got = 0;
            while (got < sizeof g_nacp_cache.buf) {
                ssize_t r = pread(fd, g_nacp_cache.buf + got, sizeof g_nacp_cache.buf - got, (off_t)got);
                if (r < 0) { if (errno == EINTR) continue; break; }
                if (r == 0) break;
                got += (size_t)r;
            }
            close(fd);
            strlcpy(g_nacp_cache.path, p, sizeof g_nacp_cache.path);
            g_nacp_cache.len = got;
            if (st_ok) {
                g_nacp_cache.dev = st.st_dev; g_nacp_cache.ino = st.st_ino; g_nacp_cache.fsize = st.st_size;
                g_nacp_cache.mtime_s = st.st_mtimespec.tv_sec; g_nacp_cache.mtime_ns = st.st_mtimespec.tv_nsec;
                g_nacp_cache.ctime_s = st.st_ctimespec.tv_sec; g_nacp_cache.ctime_ns = st.st_ctimespec.tv_nsec;
            }
            g_nacp_cache.valid = 1;
        }
        int res = ((uint64_t)off <= g_nacp_cache.len && len <= g_nacp_cache.len - (uint64_t)off) ? 0 : -2;
        if (res == 0 && len > 0) memcpy(out, g_nacp_cache.buf + off, len);
        pthread_mutex_unlock(&g_nacp_mu_line_.mu);
        return res;
    }
    int fd = open(p, O_RDONLY); ssize_t r = fd < 0 ? -1 : pread(fd, out, len, off);
    if (fd >= 0) close(fd);
    return r == (ssize_t)len ? 0 : fd < 0 ? -1 : -2;
}
#define RES_INVALID_SIZE       0x2F5C02u   // fs module 2, description 6062: ResultInvalidSize
#define RES_EXT_SIZE_TOO_LARGE 0x2F6402u   // fs module 2, description 6066: ResultExtensionSizeTooLarge
#define RES_EXT_SIZE_INVALID   0x2F6602u   // fs module 2, description 6067: ResultExtensionSizeInvalid
#define SAVE_FALLBACK_SIZE    ((int64_t)512 << 20)
#define SAVE_FALLBACK_JOURNAL ((int64_t)256 << 20)
#define SAVE_EXT_UNIT         ((int64_t)1 << 20)   // nn::fs::SaveDataExtensionUnitSize (1 MiB)
static int nacp_size_pair(off_t off, int64_t *size, int64_t *journal) {
    int64_t c[2] = {0, 0}; char p[1100];
    int r = control_nacp_read(off, c, sizeof c, p, sizeof p);
    if (r == -2) LOG("[RED] control data: %s is too short", p);
    if (r || c[0] <= 0 || c[1] < 0) return -1;
    *size = c[0]; *journal = c[1]; return 0;
}
// The largest save the control data allows (0x3148/0x3150 account, 0x3158/0x3160 device): 1 an explicit max (never below the base, so a partial one cannot put the max under it),
// 0 the base size when it declares no max (no extension past it), -1 neither
static int save_size_nacp_max(int device, int64_t *size, int64_t *journal) {
    int64_t bs = 0, bj = 0, ms = 0, mj = 0;
    int have_base = !nacp_size_pair(device ? 0x3090 : 0x3080, &bs, &bj);
    int have_max = !nacp_size_pair(device ? 0x3158 : 0x3148, &ms, &mj);
    if (!have_base && !have_max) return -1;
    if (have_max) { *size = have_base && bs > ms ? bs : ms; *journal = have_base && bj > mj ? bj : mj; return 1; }
    *size = bs; *journal = bj; return 0;
}
// The one limit GetSaveDataSizeMax reports and ExtendSaveData / ExtendDeviceSaveData keep to (upstream 60f0fe506, raised in seedds/nxnative 568fa75): the control data's max, else its base, else 512 MB / 256 MB
static void save_size_max_limit(int device, int64_t *size, int64_t *journal, const char **from) {
    int m = save_size_nacp_max(device, size, journal);
    if (m < 0) { *size = SAVE_FALLBACK_SIZE; *journal = SAVE_FALLBACK_JOURNAL; }
    if (from) *from = m == 1 ? "the control data's max" : m == 0 ? "the control data's base size" : "no control data: 512 MB / 256 MB";
}
// A save's size record, beside its folder: <DM_SAVE>.size (the account save) and <DM_SAVE>_device.size (the device save, also when it shares the account save's folder). The host
// has one player, so every user's account save is DM_SAVE's (h_fs_MountSave) and has its one record. Outside the save's transaction (a refused Commit does not undo an extension);
// the cloud's copy of the save carries both (save_sync.c SIZE_FILES)
static int save_size_path(char *out, size_t cap, int device) {
    const char *d = getenv("DM_SAVE");
    if (!d || !*d) return -1;
    size_t n = strlen(d); while (n > 1 && d[n - 1] == '/') n--;   // as h_fs_MountSave strips them
    int len = snprintf(out, cap, "%.*s%s.size", (int)n, d, device ? "_device" : "");
    return len < 0 || (size_t)len >= cap ? -1 : 0;
}
static int save_size_read_locked(const char *p, int64_t *size, int64_t *journal) {   // "<size> <journal>\n", size > 0, journal >= 0
    FILE *f = fopen(p, "r");
    long long s = 0, j = 0; char extra = 0;
    int ok = f && fscanf(f, "%lld %lld %c", &s, &j, &extra) == 2 && s > 0 && j >= 0 && !ferror(f);
    if (f) fclose(f);
    if (!ok) return -1;
    *size = (int64_t)s; *journal = (int64_t)j; return 0;
}
static int save_size_put_locked(const char *p, int device, int64_t size, int64_t journal) {   // written beside it, synced and renamed over it: a cut-off write never reads as a size
    char t[1200];
    if (snprintf(t, sizeof t, "%s.tmp", p) >= (int)sizeof t) { LOG("[RED] fs %s save: size record path is too long (%s)", device ? "device" : "account", p); return -1; }
    FILE *f = fopen(t, "w"); int bad = 0, err = 0;
    if (!f || fprintf(f, "%lld %lld\n", (long long)size, (long long)journal) < 0 || fflush(f) || fsync(fileno(f))) { bad = 1; err = errno; }
    if (f && fclose(f) && !bad) { bad = 1; err = errno; }
    if (!bad && rename(t, p)) { bad = 1; err = errno; }
    if (bad) { LOG("[RED] fs %s save: cannot record its size in %s (%s)", device ? "device" : "account", p, strerror(err)); unlink(t); return -1; }
    return 0;
}
// The save's size now, under g_lock: the control data's base (else 512 MB / 256 MB), grown per dimension by a valid record
static void save_size_current_locked(const char *p, int device, int64_t *size, int64_t *journal, const char **from) {
    int64_t bs = 0, bj = 0, rs = 0, rj = 0;
    int have_base = !nacp_size_pair(device ? 0x3090 : 0x3080, &bs, &bj);
    if (!have_base) { bs = SAVE_FALLBACK_SIZE; bj = SAVE_FALLBACK_JOURNAL; }
    int have_rec = p && !save_size_read_locked(p, &rs, &rj);
    if (have_rec && (rs > bs || rj > bj || (rs == bs && rj == bj))) {
        *size = rs > bs ? rs : bs; *journal = rj > bj ? rj : bj;
        if (from) *from = "its record";
    } else {
        *size = bs; *journal = bj;
        if (from) *from = have_base ? "the control data" : "no record and no control data: 512 MB / 256 MB";
    }
}
static Result save_size_get(int64_t *size, int64_t *journal, int device) {
    char p[1100]; const char *path = save_size_path(p, sizeof p, device) ? NULL : p;
    int64_t s = 0, j = 0; const char *from = NULL;
    pthread_mutex_lock(&g_lock);
    save_size_current_locked(path, device, &s, &j, &from);
    pthread_mutex_unlock(&g_lock);
    if (size) *size = s;
    if (journal) *journal = j;
    LOG("fs %s save data size: %lld bytes, journal %lld (%s)", device ? "device" : "account", (long long)s, (long long)j, from);
    return RES_OK;
}
// As Horizon's ExtendApplicationSaveData and ExtendSaveDataIfNeeded: a negative size is ResultInvalidSize, a dimension growing past the limit GetSaveDataSizeMax reports
// (save_size_max_limit; only with control data, see below) ResultExtensionSizeTooLarge, a growing dimension not a multiple of 1 MiB ResultExtensionSizeInvalid; each dimension only grows
// (journal 0 keeps the journal), a record already past the limit (an older build's) stays and answers what it holds as a success, and a record that cannot be written is a
// failure. A new record wakes the cloud sender, which carries it (save_sync.c)
static Result save_size_extend(int device, int64_t size, int64_t journal) {
    if (size < 0 || journal < 0) return RES_INVALID_SIZE;
    char p[1100];
    if (save_size_path(p, sizeof p, device)) { LOG("[RED] fs extend %s save data: DM_SAVE is unset or too long, cannot record size", device ? "device" : "account"); return RES_FAIL; }
    // The save's lock (save_sync.h), both records under DM_SAVE's: held already after the save mount; taken here for the call only before it (a game may extend first),
    // so another process on this save never sees a .size.tmp of this one's
    const char *d = getenv("DM_SAVE"); uint64_t tok = 0;
    int lr = save_store_acquire_temp(d, &tok);
    if (lr == SS_LOCK_BUSY) { LOG("[RED] fs extend %s save data: save %s is in use by another process", device ? "device" : "account", d); return RES_TARGET_LOCKED; }
    if (lr != SS_LOCK_OK) { LOG("[RED] fs extend %s save data: cannot lock save %s (errno=%d)", device ? "device" : "account", d, errno); return RES_FAIL; }
    int64_t max_s = 0, max_j = 0;
    save_size_max_limit(device, &max_s, &max_j, NULL);
    // NX 18's packed apps carry no control.nacp, so without control data there is no limit: an extension succeeds and is recorded, as the host's no-op did before
    // (upstream caps it at 256 MB / 16 MB, which would refuse extensions every game used to get)
    if (save_size_nacp_max(device, &(int64_t){0}, &(int64_t){0}) < 0) max_s = max_j = INT64_MAX;
    pthread_mutex_lock(&g_lock);
    int64_t cur_s = 0, cur_j = 0;
    save_size_current_locked(p, device, &cur_s, &cur_j, NULL);
    if (size <= cur_s && journal <= cur_j) {
        pthread_mutex_unlock(&g_lock); save_store_release(tok);
        LOG("fs extend %s save data to %lld bytes (journal %lld): already %lld / %lld", device ? "device" : "account", (long long)size, (long long)journal, (long long)cur_s, (long long)cur_j);
        return RES_OK;
    }
    if ((size > cur_s && size > max_s) || (journal > cur_j && journal > max_j)) {
        pthread_mutex_unlock(&g_lock); save_store_release(tok);
        LOG("fs extend %s save data (%lld bytes, journal %lld) exceeds max (%lld, %lld)", device ? "device" : "account", (long long)size, (long long)journal, (long long)max_s, (long long)max_j);
        return RES_EXT_SIZE_TOO_LARGE;
    }
    if ((size > cur_s && size % SAVE_EXT_UNIT) || (journal > cur_j && journal % SAVE_EXT_UNIT)) {
        pthread_mutex_unlock(&g_lock); save_store_release(tok);
        LOG("fs extend %s save data to %lld bytes (journal %lld): not aligned to 1 MiB", device ? "device" : "account", (long long)size, (long long)journal);
        return RES_EXT_SIZE_INVALID;
    }
    int64_t new_s = size > cur_s ? size : cur_s, new_j = journal > cur_j ? journal : cur_j;
    int bad = save_size_put_locked(p, device, new_s, new_j);
    pthread_mutex_unlock(&g_lock); save_store_release(tok);
    if (bad) return RES_FAIL;
    save_sync_committed();   // the cloud's copy of the save carries the record: sent as a Commit is (save_sync.h)
    LOG("fs extend %s save data to %lld bytes (journal %lld)", device ? "device" : "account", (long long)new_s, (long long)new_j);
    return RES_OK;
}
// Save data size (Monster Hunter Rise, SDK 11; Little Busters! Converted Edition, SDK 8): an extended size recorded by ExtendSaveData, else the control data's
// UserAccountSaveDataSize / JournalSize (s64 at 0x3080 / 0x3088), else 256 MB data + 16 MB journal. One player: every user is DM_SAVE's save
HLE_FORCE("_ZN2nn2fs15GetSaveDataSizeEPlS1_RKNS_7account3UidE", "fsp-srv; save data size from the ExtendSaveData record or control.nacp", Result, h_fs_SaveSize, int64_t *size, int64_t *journal, const void *uid) {
    (void)uid; return save_size_get(size, journal, 0);
}
// The largest account save the game may extend to (Octopath Traveler 0, SDK 19: Unreal's save system asks before its first save, about 13 minutes in; the SDK's version read the fsp-srv
// object the host never made, SIGSEGV at GetSaveDataSizeMax+0xbc): UserAccountSaveDataSizeMax / JournalSizeMax (s64 at 0x3148 / 0x3150, never below the base), else the base size
// (0x3080 / 0x3088) when the title declares no max, else 256 MB data + 16 MB journal
HLE_FORCE("_ZN2nn2fs18GetSaveDataSizeMaxEPlS1_", "fsp-srv; largest save data size from control.nacp", Result, h_fs_SaveSizeMax, int64_t *size, int64_t *journal) {
    int64_t s = 0, j = 0; const char *from = NULL;
    save_size_max_limit(0, &s, &j, &from);
    if (size) *size = s;
    if (journal) *journal = j;
    LOG("fs save data size max: %lld bytes, journal %lld (%s)", (long long)s, (long long)j, from);
    return RES_OK;
}
// The size of a cache storage and the free space of a mount (Octopath Traveler 0 asks for both with the save size max): 256 MB, more than a game asks for
HLE_FORCE_DIRECT("_ZN2nn2fs19GetCacheStorageSizeEPlS1_i", "fsp-srv; cache storage size: 256 MB data + 256 MB journal", Result, h_fs_CacheSize, int64_t *size, int64_t *journal, int index) {
    (void)index; if (size) *size = 256 << 20; if (journal) *journal = 256 << 20; return RES_OK;
}
// Largest cache storage index and data+journal total (Professor Layton and the New World of Steam, SDK 21: UE5 queries this at startup):
// CacheStorageDataAndJournalSizeMax / CacheStorageMaxIndex in control.nacp (0x3180 s64 / 0x3188 u16), else 16 indices and 512 MB (matching GetCacheStorageSize's 256+256 MB)
HLE_FORCE("_ZN2nn2fs18GetCacheStorageMaxEPiPl", "fsp-srv; cache storage max index and data+journal size from control.nacp", Result, h_fs_CacheMax, int *index_max, int64_t *size_max) {
    struct { int64_t sz; uint16_t idx; } c = {0, 0};
    char p[512] = "";
    int have = !control_nacp_read(0x3180, &c, 10, p, sizeof p) && (c.sz > 0 || c.idx > 0);
    int imax = have ? (int)c.idx : 16;
    int64_t smax = have ? c.sz : (512LL << 20);
    if (index_max) *index_max = imax;
    if (size_max) *size_max = smax;
    LOG("fs cache storage max: index %d, data+journal %lld bytes (%s)", imax, (long long)smax, have ? p : "default");
    return RES_OK;
}
HLE_FORCE_DIRECT("_ZN2nn2fs16GetFreeSpaceSizeEPlPKc", "fsp-srv; free space of a mount: 256 MB (the host directory has no size limit of its own)", Result, h_fs_FreeSpace, int64_t *out, const char *path) {
    (void)path; if (out) *out = 256 << 20; return RES_OK;
}
HLE_FORCE("_ZN2nn2fs14ExtendSaveDataERKNS_7account3UidEll", "fsp-srv; extend save data: record the new size beside DM_SAVE", Result, h_fs_ExtendSave, const void *uid, int64_t size, int64_t journal) {
    (void)uid; return save_size_extend(0, size, journal);
}
HLE_FORCE_DIRECT("_ZN2nn2fs14EnsureSaveDataERKNS_7account3UidE", "fsp-srv; the save directory is created at mount time", Result, h_fs_EnsureSave, const void *uid) { (void)uid; return RES_OK; }
// Another application's save data (Tears of the Kingdom asks by application ID and would mount it read-only): the host keeps only this game's own save, which exists once mounted
// An ApplicationId of 0 names the calling application (Horizon's fsp-srv), not another program: both save calls that take an ApplicationId read 0 as this game.
// Any other ID still names another program's save data, which the host does not have
static uint64_t save_app_self(uint64_t app) { return app ? app : DM_GAME_PROGRAM_ID; }
HLE_FORCE("_ZN2nn2fs18IsSaveDataExistingENS_13ApplicationIdERKNS_7account3UidE", "fsp-srv; only this game's own save data exists (ApplicationId 0 is the calling application)", int, h_fs_SaveExisting, uint64_t app, const void *uid) {
    int own = save_app_self(app) == DM_GAME_PROGRAM_ID;
    (void)uid; LOG("fs asks whether save data exists: program %016llx → %s", (unsigned long long)app, own ? "this game, yes" : "another program, no"); return own;
}
HLE_FORCE("_ZN2nn2fs18IsSaveDataExistingERKNS_7account3UidE", "fsp-srv; this game's own save data exists for registered users (returns bool)", int, h_fs_SaveExists, const void *uid) {
    return h_fs_SaveExisting(DM_GAME_PROGRAM_ID, uid);
}
// A read-only mount of an application's save data. Another program's: the host has none. This game's own: its committed account save, read-only, as Horizon mounts the save
// data of that application and user (IsSaveDataExisting above says it exists, and on the console the system creates it at the first launch). Nintendo Switch Sports Resort mounts
// its own save as SaveReadOnly at boot; refused, the game aborted at the first boot that found an account save (main+0x349d880 checks that the mount it reads from is named
// SaveReadOnly, and calls the abort at main+0x3917260 otherwise), so every run after its first save stopped about 48 s in
// Without a save folder it answers TargetNotFound, as before, and the game's own MountSaveData stops the run with the reason
// The save sync of the first mount (save_sync.h). A save that a pull of the cloud's left half replaced and could not put back is not mounted: the game would play on, and
// commit and send, a save that is neither this device's nor the cloud's. What this device's save is made of stays where the log's [save-sync] lines say, and the next
// start tries again
// Before it, the save's lock (save_sync.h, save_store_acquire): another process on this save (a second host, the Mac launcher's send after one) answers ResultTargetLocked,
// with nothing cleared, recovered or mounted, and no stop: its folders (.work, .new, .sync-tmp, the backups' staging, a pull's journal) are that process's
static Result save_lock_or_refuse(const char *what, const char *name, const char *dd) {
    int lr = save_store_acquire(dd);
    if (lr == SS_LOCK_BUSY) { LOG("[RED] fs mount %s %s: save %s is in use by another process", what, name, dd); return RES_TARGET_LOCKED; }
    if (lr != SS_LOCK_OK) { LOG("[RED] fs mount %s %s: cannot lock save %s (errno=%d)", what, name, dd, errno); return RES_FAIL; }
    return RES_OK;
}
static Result save_sync_or_stop(const char *dd) {
    int r = save_sync_mount(dd, DM_GAME_ID);
    if (r == SS_LOCK_BUSY) { LOG("[RED] save %s is in use by another process: not mounted", dd); return RES_TARGET_LOCKED; }
    if (r) die("this game's save %s is not whole after a pull of the cloud's save that could not be undone: not mounted (the [save-sync] lines above say where this device's save is kept; the next start tries again)", dd);
    return RES_OK;
}
// This game's own save data, read-only: the committed save folder (not the work directory, so uncommitted writes do not show), every write refused. The save's lock and the
// save sync come first, as for MountSaveData (this may be the first mount). A first launch has no committed save: an empty folder, as the console's new save data
static Result mount_own_save_ro(const char *name) {
    const char *d = getenv("DM_SAVE");
    if (!d || !*d) { LOG("[RED] fs read-only mount of this game's save data %s: DM_SAVE is not set, answered as no save data", name); return RES_TARGET_NOT_FOUND; }
    char dd[1024]; strlcpy(dd, d, sizeof dd); size_t L = strlen(dd); while (L > 1 && dd[L - 1] == '/') dd[--L] = 0;
    struct stat st;
    if (!stat(dd, &st) && !S_ISDIR(st.st_mode)) { LOG("[RED] fs read-only mount of this game's save data %s: the save folder %s is not a folder, answered as no save data", name, dd); return RES_TARGET_NOT_FOUND; }
    Result r = save_lock_or_refuse("save data read-only", name, dd);
    if (r == RES_TARGET_LOCKED) return r;
    if (r != RES_OK) return RES_TARGET_NOT_FOUND;
    r = save_sync_or_stop(dd);   // the cloud's save comes in before anything reads the committed one
    if (r != RES_OK) return r;
    if (mkdir(dd, 0755) && errno != EEXIST) { LOG("[RED] fs read-only mount of this game's save data %s: cannot create the save folder %s (errno=%d), answered as no save data", name, dd, errno); return RES_TARGET_NOT_FOUND; }
    if (stat(dd, &st) || !S_ISDIR(st.st_mode)) { LOG("[RED] fs read-only mount of this game's save data %s: the save folder %s is not a folder, answered as no save data", name, dd); return RES_TARGET_NOT_FOUND; }
    return mount_impl(name, dd, 1, 0, 1);
}
HLE_FORCE("_ZN2nn2fs21MountSaveDataReadOnlyEPKcNS_13ApplicationIdERKNS_7account3UidE", "fsp-srv; this game's own save data read-only (the committed save; ApplicationId 0 is the calling application); another program's: none", Result, h_fs_MountSaveRO, const char *name, uint64_t app, const void *uid) { dm_thread_service_request();
    if (save_app_self(app) == DM_GAME_PROGRAM_ID) return mount_own_save_ro(name);
    (void)uid; LOG("[RED] fs read-only mount of another program's save data %s: program %016llx, the host has none", name, (unsigned long long)app); return 0x7d402u;   // fs ResultTargetNotFound
}
const char *dm_save_title(void) { return DM_GAME_ID; }   // save_sync.h: the iPhone launcher names the cloud file with it before the game runs
HLE_FORCE("_ZN2nn2fs13MountSaveDataEPKcRKNS_7account3UidE", "fsp-srv; save data → host directory (single user)", Result, h_fs_MountSave, const char *name, const void *uid) { dm_thread_service_request();
    (void)uid;
    // No default directory: silently landing on a directory with no characters distorts the "character select" measurement (this once caused a misjudgment). Runs always use a fresh copy of save_ref
    const char *d = getenv("DM_SAVE");
    if (!d) die("DM_SAVE is not set: point it at a writable copy of a save directory");
    char dd[1024]; strlcpy(dd, d, sizeof dd); size_t L = strlen(dd); while (L > 1 && dd[L - 1] == '/') dd[--L] = 0;   // strip trailing slashes (.work / .new are appended at the same level)
    Result r = save_lock_or_refuse("save data", name, dd);
    if (r == RES_OK) r = save_sync_or_stop(dd);   // DM_SAVE_SYNC: the cloud's save comes in before the work directory is cloned from the committed one (save_sync.h)
    return r == RES_OK ? mount_ex(name, dd, 0, 1) : r;
}
// Device save data: one save for the console instead of one per user. Animal Crossing: New Horizons keeps its island there (3.0.3's main mounts no account save data at all); the host
// has one player, so it is the host save directory with its transaction, as the account save. Its size and extension are its own (<DM_SAVE>_device.size, h_fs_DeviceSaveSize).
// A game that mounts both is given two saves, as on Horizon: the device save is <DM_SAVE>_device, a transaction of its own. Mario Kart 8 Deluxe mounts CommonSave (device) and then
// UserSave (account, main+0x8b0c84), and at boot its save manager deletes CommonSave:/userdata.dat (main+0x8b1910, through its file device's DeleteFile); in one shared directory that
// was UserSave's own userdata.dat, so every boot started a new save. Decided by main's imports: of the games on hand only this one imports both, and ACNH's islands stay where they are
HLE_FORCE("_ZN2nn2fs19MountDeviceSaveDataEPKc", "fsp-srv; device save data → the host save directory (one player, as the account save), or a save of its own when main mounts account save data too", Result, h_fs_MountDeviceSave, const char *name) { dm_thread_service_request();
    if (!dm_game_imports("_ZN2nn2fs13MountSaveData")) return h_fs_MountSave(name, NULL);
    const char *d = getenv("DM_SAVE");
    if (!d) die("DM_SAVE is not set: point it at a writable copy of a save directory");
    char dd[1024]; strlcpy(dd, d, sizeof dd); size_t L = strlen(dd); while (L > 1 && dd[L - 1] == '/') dd[--L] = 0;
    Result r = save_lock_or_refuse("device save data", name, dd);   // DM_SAVE's lock: the device save and its size record go with the account save
    if (r == RES_OK) r = save_sync_or_stop(dd);   // the cloud's save holds both, so it comes in at whichever of the two mounts first
    if (r != RES_OK) return r;
    if (strlcat(dd, "_device", sizeof dd) >= sizeof dd) return RES_FAIL;
    return mount_ex(name, dd, 0, 1);
}
// The device save's size: its own record (<DM_SAVE>_device.size), else the control data's DeviceSaveDataSize / JournalSize (0x3090 / 0x3098), else 256 MB / 16 MB; max 0x3158 / 0x3160
HLE_FORCE("_ZN2nn2fs21GetDeviceSaveDataSizeEPlS1_", "fsp-srv; device save data size from the ExtendDeviceSaveData record or control.nacp", Result, h_fs_DeviceSaveSize, int64_t *size, int64_t *journal) { return save_size_get(size, journal, 1); }
HLE_FORCE("_ZN2nn2fs20ExtendDeviceSaveDataEll", "fsp-srv; extend device save data: record the new size beside DM_SAVE", Result, h_fs_ExtendDeviceSave, int64_t size, int64_t journal) { return save_size_extend(1, size, journal); }
// The restore flag marks save data the system restored from a backup (cloud save data backup), which a game may check once and then clear with the commit option below; the host never restores
HLE_FORCE_DIRECT("_ZN2nn2fs22GetSaveDataRestoreFlagEPbPKc", "fsp-srv; save data restored from a backup: never", Result, h_fs_RestoreFlag, uint8_t *out, const char *name) { (void)name; *out = 0; return RES_OK; }
static _Atomic uint64_t g_save_commits;   // number of successful commits (used by the front end when going to background to wait for "the game's current save has been committed")
uint64_t dm_fs_commit_count(void) { return atomic_load(&g_save_commits); }
// The last successful commit, on CLOCK_MONOTONIC (it keeps counting while the device sleeps); 0 before the first. The in-game menu's header says "Saved 2 min ago" from it
// (gate-ui §19.8): the game's own commits, with cloud saves on or off; a refused commit does not count, and a burst shows its last
static _Atomic uint64_t g_save_last_ns;
uint64_t dm_fs_last_commit_ns(void) { return atomic_load(&g_save_last_ns); }
// The cloud sender's copy of a committed save (save_sync.h, upstream faa911ca6): a Commit holds both locks for its clone and swap, and ExtendSaveData holds g_lock for its
// record, so both folders and both size records checked and cloned under one hold of both are one committed state, never one Commit's account save with another's device
// save or size record. The locks are let go before a snapshot that failed part way is removed, and before the sender hashes, packs and reaches the cloud
int dm_fs_snapshot_committed(const char *save, const char *snap) {
    int r, e;
    {
        PATH_LOCK(); pthread_mutex_lock(&g_lock);
        r = ss_snapshot_committed_unlocked(save, snap); e = r ? errno : 0;
        pthread_mutex_unlock(&g_lock);
    }
    if (r) { ss_discard_snapshot(snap); errno = e; return -1; }
    return 0;
}
// Both Commit overloads share this transaction engine. Caller holds the path
// and mount locks; front-end failure notification is delivered after unlocking.
static Result commit_mount_locked(int i, int *notify_error) {
    int txn = g_mnt[i].txn_root;
    if (txn < 0 || txn >= g_nmnt) return RES_FAIL;
    pthread_once(&g_txn_lock_once, txn_locks_init);
    pthread_rwlock_wrlock(&g_txn_lock[txn]);
    pthread_rwlock_t *txn_guard __attribute__((cleanup(txn_unlock))) = &g_txn_lock[txn];
    uint64_t tc1 = clock_gettime_nsec_np(CLOCK_MONOTONIC), tw0 = atomic_exchange(&g_mnt[txn].first_write_ns, 0);
    int perr = atomic_exchange(&g_mnt[txn].poison, 0);
    // Probe: files of this transaction still open at the commit. Horizon's fs client is believed to refuse a commit while a file is open for writing (WriteModeFileNotClosed;
    // not checked against the SDK); the host commits anyway. A refused commit below reclones the work directory, and a handle opened before it then points into the
    // discarded tree: what is written through it is lost at the next commit. Named so a game that does this shows itself before the host follows Horizon's rule (open)
    int nopen = 0, nwrite = 0; uint16_t token = (uint16_t)(txn + 1);
    int hw = atomic_load_explicit(&g_ftxn_hw, memory_order_acquire);
    if (hw >= 65536) hw = 65535;
    for (int k = 0; k <= hw; k++) if (atomic_load(&g_ftxn[k]) == token) { nopen++; nwrite += (atomic_load_explicit(&g_fmode[k], memory_order_relaxed) & (MODE_WRITE | MODE_APPEND)) != 0; }
    if (nwrite) { static int red; if (red++ < 8) LOG("[RED] save commit with %d file(s) open for writing in this transaction (%d open in all); Horizon refuses such a commit, the host goes on", nwrite, nopen); }
    if (perr) {                                                         // a write failed in this transaction: refuse the commit, discard the working directory
        char torn[512] = ""; size_t tl = 0; DIR *d0 = opendir(g_mnt[i].dir); struct dirent *e0;   // record files truncated to 0 bytes (the damage that would enter the save if committed as usual)
        while (d0 && (e0 = readdir(d0))) {
            if (e0->d_name[0] == '.') continue;
            char sub[1300]; snprintf(sub, sizeof sub, "%s/%s", g_mnt[i].dir, e0->d_name); DIR *d1 = opendir(sub); struct dirent *e1;
            while (d1 && (e1 = readdir(d1))) { char f[1600]; struct stat st; snprintf(f, sizeof f, "%s/%s", sub, e1->d_name);
                if (e1->d_name[0] != '.' && !stat(f, &st) && S_ISREG(st.st_mode) && !st.st_size && tl + strlen(e0->d_name) + strlen(e1->d_name) + 3 < sizeof torn)
                    tl += snprintf(torn + tl, sizeof torn - tl, " %s/%s", e0->d_name, e1->d_name); }
            if (d1) closedir(d1);
        }
        if (d0) closedir(d0);
        // First clone the committed version into a sibling temporary directory; once that succeeds, atomically swap it with the tainted work directory and delete the swapped-out one. If any step fails, do not exit: the work directory stays and the "tainted" mark is put back
        // (the next commit is refused again and recloning is retried); the committed version is unchanged (before, the work directory was deleted first and then recloned, and a failed clone called die, so with a full disk the process exited and the work directory was gone)
        char re[1100]; snprintf(re, sizeof re, "%s.re", g_mnt[i].dir); int rerr = 0;
        if (!access(re, F_OK) && rm_tree(re)) rerr = errno ? errno : EIO;
        else if (dm_fs_test_fail("reclone") || clonefile(g_mnt[i].commit, re, 0)) { rerr = errno ? errno : EIO; rm_tree(re); }
        else if (renamex_np(re, g_mnt[i].dir, RENAME_SWAP)) { rerr = errno ? errno : EIO; rm_tree(re); }
        else { atomic_fetch_add(&g_mnt[txn].work_gen, 1); rm_tree(re); }   // the swapped-out tainted work directory: handles opened in it are refused from now on
        if (rerr) { save_poison_txn(txn, perr); LOG("[RED] save transaction: recloning the work directory failed errno=%d -- the work directory is left as it is and stays tainted (the next commit is refused again and retries), the committed version is unchanged", rerr); }
        LOG("[RED] save commit refused: a save write failed in this transaction errno=%d (0-byte files in the work directory: %s); the committed version is unchanged, the work directory %s%s", perr, tl ? torn + 1 : "none", rerr ? "could not be recloned (see the previous line)" : "was recloned from the committed version",
            nopen && !rerr ? "; [RED] save files are still open: they point into the discarded work directory, and what is written through them is lost" : nopen ? "; [RED] save files are still open" : "");
        *notify_error = perr;
        return RES_FAIL;
    }
    char neu[1100]; snprintf(neu, sizeof neu, "%s.new", g_mnt[i].commit);
    Result r = RES_OK;
    if (!access(neu, F_OK) && rm_tree(neu)) {
        int err = errno ? errno : EIO;
        LOG("[RED] save commit: cannot clear the %s left over errno=%d (committed version unchanged)", neu, err);
        *notify_error = err; r = RES_FAIL;
    } else if (clonefile(g_mnt[i].dir, neu, 0)) {
        int err = errno ? errno : EIO;
        LOG("[RED] save commit: clonefile %s failed errno=%d (committed version unchanged)", neu, err);
        rm_tree(neu); *notify_error = err; r = RES_FAIL;
    } else if (renamex_np(neu, g_mnt[i].commit, RENAME_SWAP)) {
        int err = errno ? errno : EIO;
        LOG("[RED] save commit: atomic swap failed errno=%d (committed version unchanged)", err);
        rm_tree(neu); *notify_error = err; r = RES_FAIL;
    } else rm_tree(neu);                                                  // the old version that was swapped out
    // Timing readouts (integer microseconds, no floating point): how long the clone + atomic swap took; how long in total from this transaction's first save write to the end of the commit (the game writing files + the commit; 0 = no save write in this transaction)
    static int n; if (r == RES_OK) { uint64_t tc2 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        LOG("save commit #%d: %s swapped atomically into %s (%d save writes so far) (clone + swap %llu us, since this transaction's first write %llu us)", ++n, g_mnt[i].dir, g_mnt[i].commit, atomic_load(&g_save_writes),
            (unsigned long long)((tc2 - tc1) / 1000), (unsigned long long)(tw0 ? (tc2 - tw0) / 1000 : 0)); atomic_fetch_add(&g_save_commits, 1); atomic_store(&g_save_last_ns, tc2);
        save_sync_committed();   // wakes the cloud sender, which takes one snapshot of the committed save through dm_fs_snapshot_committed above (save_sync.h)
        front_save_event(1);     // the save icon (front.h)
    }
    return r;
}
HLE_FORCE("_ZN2nn2fs6CommitEPKc", "fsp-srv; transactional save: the whole work directory tree is cloned, then swapped atomically with the committed directory (renamex_np RENAME_SWAP)", Result, h_fs_Commit, const char *name) { dm_thread_service_request();
    if (!name) return RES_FAIL;
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    int i = 0; while (i < g_nmnt && !mnt_named(&g_mnt[i], name)) i++;
    if (i == g_nmnt || !g_mnt[i].commit[0]) { pthread_mutex_unlock(&g_lock); return RES_OK; }   // non-transactional mount: nothing to commit
    int notify_error = 0; Result r = commit_mount_locked(i, &notify_error);
    pthread_mutex_unlock(&g_lock);
    if (notify_error) front_save_failed(notify_error);
    return r;
}
// A mount list is atomic only when every name addresses the same host backing
// transaction. Validate the whole list first. Independent save trees cannot be
// swapped atomically together, so refuse them without publishing either tree.
// Writable mounts without a transaction (cache / temporary storage, journaled on
// Horizon) are already on disk: skipped, as the single-name Commit returns OK.
HLE_FORCE("_ZN2nn2fs6CommitEPKPKci", "fsp-srv; commit a validated mount list sharing one host save transaction; independent multi-save commits are unsupported", Result, h_fs_CommitList, const char *const *names, int count) { dm_thread_service_request();
    if (count < 0 || count > MAX_MOUNT || (count && !names)) return RES_FAIL;
    if (!count) return RES_OK;
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    int target = -1, notify_error = 0; Result r = RES_FAIL;
    for (int k = 0; k < count; k++) {
        if (!names[k] || strnlen(names[k], sizeof g_mnt[0].name) == sizeof g_mnt[0].name) goto out;
        int i = 0; while (i < g_nmnt && !mnt_named(&g_mnt[i], names[k])) i++;
        if (i == g_nmnt || g_mnt[i].ro) goto out;
        if (!g_mnt[i].commit[0]) continue;
        if (target >= 0 && (strcmp(g_mnt[target].commit, g_mnt[i].commit) || strcmp(g_mnt[target].dir, g_mnt[i].dir))) {
            LOG("[RED] Commit mount list spans independent host saves; refused without a partial commit");
            goto out;
        }
        if (target < 0) target = i;
    }
    r = target < 0 ? RES_OK : commit_mount_locked(target, &notify_error);
out:
    pthread_mutex_unlock(&g_lock);
    if (notify_error) front_save_failed(notify_error);
    return r;
}
// The overload with a CommitOption (Animal Crossing: New Horizons 3.0.3): its only flag clears the restore flag, which the host never sets
HLE_FORCE("_ZN2nn2fs6CommitEPKcRKNS0_12CommitOptionE", "fsp-srv; same as Commit (the option only clears the restore flag)", Result, h_fs_CommitOpt, const char *name, const void *opt) { (void)opt; return h_fs_Commit(name); }
// SDK 11's old name: CommitSaveData(mount name) is the later Commit (Metroid Dread)
HLE_FORCE("_ZN2nn2fs14CommitSaveDataEPKc", "fsp-srv; same as Commit (SDK 11's old name)", Result, h_fs_CommitSaveData, const char *name) { return h_fs_Commit(name); }
// The host's mount table is permanent, so unmounting one of its names changes nothing, except an add-on content mount's, whose name is released (aoc_release, mount_aoc:
// a game may mount the next add-on under it). A mount call the host does not take over runs in the SDK and registers in the SDK's own table
// (nn::fs::MountRamDisk), and only the SDK can release it. Paper Mario: The Thousand-Year Door unmounts its "cache" RAM disk, frees the buffer and mounts it again, which with the entry left
// behind failed with MountNameAlreadyExists and aborted (main+0x303b74, GitHub issue #1012). The SDK's Unmount aborts on a name it does not hold, hence its IsMounted first; a name in
// neither table stays a no-op. No host lock is held across the SDK's calls, which take the SDK's own locks and free guest memory
HLE_FORCE("_ZN2nn2fs7UnmountEPKc", "fsp-srv; host mounts are permanent, a no-op, but an add-on content mount releases its name; a mount in the SDK's own table (RAM disk) is released there", void, h_fs_Unmount, const char *name) {
    if (!name) return;
    if (host_mounted(name)) { aoc_release(name); return; }
    int (*sdk_is_mounted)(const char *) = guest_sym("_ZN2nn2fs9IsMountedEPKc");
    void (*sdk_unmount)(const char *) = guest_sym("_ZN2nn2fs7UnmountEPKc");
    if (!sdk_is_mounted || !sdk_unmount || !sdk_is_mounted(name)) return;
    LOG("fs unmount %s: in the SDK's own mount table, released there", name);
    sdk_unmount(name);
}

// ---------- Files ----------
HLE_FORCE("_ZN2nn2fs8OpenFileEPNS0_10FileHandleEPKci", "fsp-srv → open(2)", Result, h_fs_OpenFile, uint64_t *out, const char *path, int mode) { dm_thread_service_request();
    if (!out) return RES_FAIL;
    int mi; int64_t k;
    if (img_path(path, &mi, &k)) {
        if (k < 0) return err_res("open", path);
        if (!g_mnt[mi].img->e[k].type) return RES_PATH_NOT_FOUND;
        if (mode & (MODE_WRITE | MODE_APPEND)) { log_ro_write(path); return RES_FAIL; }
        romfs_img *im = g_mnt[mi].img; const img_ent *ent = &im->e[k];   // a damaged file is named once, at its first open, and its opens are counted (img_damaged_open)
        uint8_t fl = romfs_entry_flags_load(im, (uint64_t)k); uint32_t head = 0;
        if (!(fl & (IMG_ENT_HEAD_READ | IMG_ENT_PLAIN_HEAD))) {
            const char *nm = im->names + ent->name;
            if (!ent->b || ent->nlen < 3 || strncasecmp(nm + ent->nlen - 3, ".zs", 3)) {
                if (!im->head_memo) {
                    fl = romfs_entry_flags_or_fetch(im, (uint64_t)k, IMG_ENT_PLAIN_HEAD);
                } else if (romfs_head_memo_get(im, (uint64_t)k) == 0) {
                    romfs_head_memo_set(im, (uint64_t)k, 1);
                } else {
                    fl = romfs_entry_flags_or_fetch(im, (uint64_t)k, IMG_ENT_PLAIN_HEAD);
                }
            } else {
                uint8_t memo = im->head_memo ? romfs_head_memo_get(im, (uint64_t)k) : 0;
                if (memo == 0) {
                    int c = img_head_check(im, ent, &head);
                    if (c) {
                        fl = romfs_entry_flags_or_fetch(im, (uint64_t)k, (uint8_t)(IMG_ENT_HEAD_READ | (c == 2 ? IMG_ENT_BAD_HEAD : 0)));
                        if (c == 1) romfs_head_memo_set(im, (uint64_t)k, 1);
                    }
                } else if (memo == 1) {
                    fl = romfs_entry_flags_or_fetch(im, (uint64_t)k, IMG_ENT_PLAIN_HEAD);
                } else if (memo == 2) {
                    fl |= IMG_ENT_BAD_HEAD;
                }
            }
        }
        if (fl & (IMG_ENT_DAMAGED | IMG_ENT_BAD_HEAD)) {
            if (!(romfs_entry_flags_fetch_or(im, (uint64_t)k, IMG_ENT_REPORTED) & IMG_ENT_REPORTED)) {
                if (fl & IMG_ENT_DAMAGED) LOG("[RED] fs %s failed the NCA's hash check when it was extracted (a damaged NSP, --allow-damaged); its bytes may be wrong", path);
                else LOG("[RED] fs %s does not start as a zstd stream (first bytes %08x, %llu bytes): the game files are damaged (a NUP, an NX or a dump packed with --allow-damaged) and the game "
                         "cannot decompress it; a loader that asks for it again keeps a thread busy. Pack again from a good copy of the game", path, head, (unsigned long long)ent->b);
            }
            if (fl & IMG_ENT_BAD_HEAD) romfs_head_memo_set(im, (uint64_t)k, 2);
            uint64_t n = img_damaged_open(im, (uint64_t)k);
            // Only a bad head shows a file the game cannot read, so only its count names a retry. A file that failed only the NCA's hash check may be one the game
            // streams and reopens by design (audio, a movie, a pack) and reads with no trouble: its first open was named in red, and its count states the number alone.
            if (n >= 10) { uint64_t p = 10; while (p < n && p <= UINT64_MAX / 10) p *= 10;
                if (p == n && (fl & IMG_ENT_BAD_HEAD)) LOG("[RED] fs %s, a damaged file, opened %llu times: the game asks again for a file it cannot read", path, (unsigned long long)n);
                else if (p == n) LOG("fs %s, a file that failed the NCA's hash check, opened %llu times", path, (unsigned long long)n); }
        }
        *out = FH_OUT(IMG_HANDLE(mi, k));
        fslog_open(IMG_HANDLE(mi, k), path);
        if (g_flag.fs) LOG("fs open [%.2fs] %s mode=%d → image entry %lld", (now_ns() - g_t0_ns) / 1e9, path, mode, (long long)k);
        return RES_OK;
    }
    HP_ACCESS(path, 0, mode & (MODE_WRITE | MODE_APPEND));
    if (mode & (MODE_WRITE | MODE_APPEND)) RW();
    int fd = open(hp, (mode & (MODE_WRITE | MODE_APPEND)) ? ((mode & MODE_READ) ? O_RDWR : O_WRONLY) : O_RDONLY);
    if (fd < 0) return mode & (MODE_WRITE | MODE_APPEND) ? save_path_error("open", path) : err_res("open", hp);
    struct stat st; fstat(fd, &st);
    if (S_ISDIR(st.st_mode)) { close(fd); return RES_PATH_NOT_FOUND; }
    if (fd >= MAX_HOST_FD) die("fd beyond the table");
    atomic_store_explicit(&g_fmode[fd], (uint8_t)mode, memory_order_relaxed); *out = FH_OUT(FD_HANDLE(fd));
    { const char *c = strchr(path, ':'); size_t ln = c ? (size_t)(c - path) : 0; uint16_t token = 0; uint64_t gen = 0;
      int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
      for (int i = 0; c && i < nmnt; i++) if (mnt_is(&g_mnt[i], path, ln) && g_mnt[i].txn_root >= 0) {
          int txn = g_mnt[i].txn_root; token = (uint16_t)(txn + 1); gen = atomic_load(&g_mnt[txn].work_gen); break;
      }
      atomic_store(&g_fgen[fd], gen); atomic_store(&g_ftxn[fd], token);
      if (token) {
          int hw = atomic_load_explicit(&g_ftxn_hw, memory_order_relaxed);
          while (fd > hw && !atomic_compare_exchange_weak_explicit(&g_ftxn_hw, &hw, fd, memory_order_release, memory_order_relaxed)) {}
      } }
    fslog_open(FD_HANDLE(fd), path);
    if (g_flag.fs) LOG("fs open [%.2fs] %s mode=%d → fd %d", (now_ns() - g_t0_ns) / 1e9, path, mode, fd);
    return RES_OK;
}
// Cold diagnostics extracted out-of-line so h_fs_ReadFile keeps a tiny (< 160 B) stack frame and runs directly without dm_bigstack_enter.
__attribute__((noinline)) static ssize_t fs_read_img_cached(romfs_img *im, void *buf, size_t sz, uint64_t off) {
    return romfs_image_pread_cached(im, buf, sz, off);
}
#ifdef __APPLE__
// 2P+4E AMP steering for large (>= 256 KiB) non-main-thread Zstd decompressions (prio >= 44) on iOS:
// boost to QOS_CLASS_USER_INITIATED during 0-FPS loading screens and steer non-interactive workers to
// QOS_CLASS_UTILITY during steady 3D play. Switch prio <= 43 threads (CRI Server Manager / CRI FS File Access /
// Wwise/FMOD real-time audio streamers) are never demoted off QOS_CLASS_USER_INTERACTIVE.
static inline int fs_zstd_amp_target_qos(size_t bytes, uint32_t phase, uint32_t h, int prio) {
    if (bytes < (256u << 10)) return 0;
    if (h == 0u || h == 0x1001u) return 0;
    if (prio < 44) return 0;
    if (phase == NX_GOV_PHASE_LOADING_0FPS) return (int)QOS_CLASS_USER_INITIATED;
    if (phase == NX_GOV_PHASE_STEADY_3D) return (int)QOS_CLASS_UTILITY;
    return 0;
}
typedef struct { int changed; qos_class_t prev_qos; int prev_rel; } fs_zstd_qos_guard_t;
static inline fs_zstd_qos_guard_t fs_zstd_qos_enter(size_t bytes) {
    fs_zstd_qos_guard_t g = {0, QOS_CLASS_DEFAULT, 0};
#if TARGET_OS_IPHONE
    if (bytes < (256u << 10)) return g;
    uint32_t phase = dm_gov_phase_now();
    if (phase != NX_GOV_PHASE_LOADING_0FPS && phase != NX_GOV_PHASE_STEADY_3D) return g;
    if (pthread_main_np()) return g;
    uint32_t (*cur_h_fn)(void) = thr_cur_handle;
    int (*cur_prio_fn)(void) = thr_cur_prio;
    if (!cur_h_fn || !cur_prio_fn) return g;
    uint32_t h = cur_h_fn();
    if (h == 0u || h == 0x1001u) return g;
    int prio = cur_prio_fn();
    if (prio < 0) return g;
    static __thread struct {
        uint32_t h;
        uint32_t phase;
        int prio;
        int target;
        int apply;
        int valid;
        qos_class_t prev_qos;
        int prev_rel;
    } tls_zstd_qos;
    if (tls_zstd_qos.valid && tls_zstd_qos.h == h && tls_zstd_qos.phase == phase && tls_zstd_qos.prio == prio) {
        if (!tls_zstd_qos.apply) return g;
        qos_class_t cur_q = 0; int cur_r = 0;
        if (pthread_get_qos_class_np(pthread_self(), &cur_q, &cur_r) == 0) {
            if (cur_q == QOS_CLASS_USER_INTERACTIVE) {
                tls_zstd_qos.apply = 0;
                return g;
            }
            g.prev_qos = cur_q;
            g.prev_rel = cur_r;
        } else {
            g.prev_qos = tls_zstd_qos.prev_qos;
            g.prev_rel = tls_zstd_qos.prev_rel;
        }
        if (pthread_set_qos_class_self_np((qos_class_t)tls_zstd_qos.target, 0) == 0) g.changed = 1;
        return g;
    }
    int target = fs_zstd_amp_target_qos(bytes, phase, h, prio);
    if (!target) {
        tls_zstd_qos.h = h;
        tls_zstd_qos.phase = phase;
        tls_zstd_qos.prio = prio;
        tls_zstd_qos.target = 0;
        tls_zstd_qos.apply = 0;
        tls_zstd_qos.valid = 1;
        return g;
    }
    if (pthread_get_qos_class_np(pthread_self(), &g.prev_qos, &g.prev_rel) == 0) {
        int apply = (phase == NX_GOV_PHASE_LOADING_0FPS)
                        ? ((unsigned)g.prev_qos < (unsigned)target)
                        : (g.prev_qos != (qos_class_t)target && g.prev_qos != QOS_CLASS_USER_INTERACTIVE);
        tls_zstd_qos.h = h;
        tls_zstd_qos.phase = phase;
        tls_zstd_qos.prio = prio;
        tls_zstd_qos.target = target;
        tls_zstd_qos.apply = apply;
        tls_zstd_qos.prev_qos = g.prev_qos;
        tls_zstd_qos.prev_rel = g.prev_rel;
        tls_zstd_qos.valid = 1;
        if (apply && pthread_set_qos_class_self_np((qos_class_t)target, 0) == 0) g.changed = 1;
    }
#else
    (void)bytes;
#endif
    return g;
}
static inline void fs_zstd_qos_leave(fs_zstd_qos_guard_t g) {
#if TARGET_OS_IPHONE
    if (g.changed) (void)pthread_set_qos_class_self_np(g.prev_qos, g.prev_rel);
#else
    (void)g;
#endif
}
#endif
int dm_fs_zstd_qos_enter(size_t bytes, uint32_t *prev_qos, int *prev_rel) {
#ifdef __APPLE__
    fs_zstd_qos_guard_t g = fs_zstd_qos_enter(bytes);
    if (prev_qos) *prev_qos = (uint32_t)g.prev_qos;
    if (prev_rel) *prev_rel = g.prev_rel;
    return g.changed;
#else
    (void)bytes; if (prev_qos) *prev_qos = 0; if (prev_rel) *prev_rel = 0;
    return 0;
#endif
}
void dm_fs_zstd_qos_leave(int changed, uint32_t prev_qos, int prev_rel) {
#ifdef __APPLE__
    fs_zstd_qos_guard_t g = { changed, (qos_class_t)prev_qos, prev_rel };
    fs_zstd_qos_leave(g);
#else
    (void)changed; (void)prev_qos; (void)prev_rel;
#endif
}
static inline int fs_img_read_is_compressed(const romfs_img *im, const img_ent *x, size_t sz, uint64_t off) {
    if (!im || !x || !sz) return 0;
    if (im->version != 4) return (__atomic_load_n(&x->flags, __ATOMIC_RELAXED) & IMG_ENT_COMP_MASK) != 0;
    if ((x->a >> 40) != 0 || off >= x->b) return 0;
    uint32_t first_ref = (uint32_t)(x->a & 0xFFFFFFFFull);
    uint32_t log2 = (uint32_t)((x->a >> 32) & 0xFFu);
    if (log2 < 16u || log2 > 20u) return 0;
    uint64_t num_chunks = x->b ? (((x->b - 1u) >> log2) + 1u) : 0u;
    if (first_ref > im->nx_nrefs || num_chunks > (uint64_t)(im->nx_nrefs - first_ref)) return 0;
    size_t want = (uint64_t)sz < (x->b - off) ? sz : (size_t)(x->b - off);
    uint64_t first_ci = off >> log2;
    uint64_t last_ci = (off + (uint64_t)want - 1u) >> log2;
    if (last_ci >= num_chunks) last_ci = num_chunks - 1u;
    for (uint64_t ci = first_ci; ci <= last_ci; ci++) {
        uint32_t bid = im->nx_refs[first_ref + (uint32_t)ci];
        if (bid < im->nx_nblocks && im->nx_blocks[bid].codec != 0) return 1;
    }
    return 0;
}
__attribute__((noinline, used)) static ssize_t fs_read_img_zstd_impl(romfs_img *im, const img_ent *x, void *buf, size_t sz, uint64_t off, int *out_did_zstd) {
#ifdef __APPLE__
    fs_zstd_qos_guard_t qg = fs_img_read_is_compressed(im, x, sz, off) ? fs_zstd_qos_enter(sz) : (fs_zstd_qos_guard_t){0, QOS_CLASS_DEFAULT, 0};
#endif
    int did_zstd = 0;
    ssize_t r = romfs_image_read_ent_ex(im, x, buf, sz, off, &did_zstd);
#ifdef __APPLE__
    fs_zstd_qos_leave(qg);
#endif
    if (out_did_zstd) *out_did_zstd = did_zstd;
    // [HOST-10] Only charge Zstd governor telemetry when actual Zstd decompression occurred (skip raw DMROMFSN blocks).
    if (r > 0 && did_zstd) dm_gov_note_zstd_read((uint64_t)r);
    return r;
}
#if defined(__aarch64__) && defined(__APPLE__)
// Run DMROMFSN v4 / Zstd / LZ4 reads on the thread's 512 KB host bigstack so guest threads with small stacks (e.g. SoundCalcThread) never overflow.
extern ssize_t fs_read_img_zstd_bs(romfs_img *im, const img_ent *x, void *buf, size_t sz, uint64_t off, int *out_did_zstd);
__asm__(".text\n.p2align 2\n.globl _fs_read_img_zstd_bs\n.private_extern _fs_read_img_zstd_bs\n_fs_read_img_zstd_bs:\n"
        "    adrp x16, _fs_read_img_zstd_impl@PAGE\n"
        "    add x16, x16, _fs_read_img_zstd_impl@PAGEOFF\n"
        "    b _dm_bigstack_enter\n");
static inline ssize_t fs_read_img_zstd(romfs_img *im, const img_ent *x, void *buf, size_t sz, uint64_t off, int *out_did_zstd) {
    return fs_read_img_zstd_bs(im, x, buf, sz, off, out_did_zstd);
}
#else
static inline ssize_t fs_read_img_zstd(romfs_img *im, const img_ent *x, void *buf, size_t sz, uint64_t off, int *out_did_zstd) {
    return fs_read_img_zstd_impl(im, x, buf, sz, off, out_did_zstd);
}
#endif
__attribute__((noinline)) static void fs_read_log_reprep(void *buf, size_t sz, size_t got) {
    static _Atomic int once;
    if (!once++) LOG("[fs] ReadFile into %p+%#zx: the destination was write-protected again during the read, prepared again at +%#zx (first case)", buf, sz, got);
}
__attribute__((noinline)) static void fs_read_log_efault(void *buf, size_t sz, size_t got) {
    int e = errno;
    vm_address_t ra = (vm_address_t)((uint8_t *)buf + got);
    vm_size_t rs = 0;
    vm_region_basic_info_data_64_t vi;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&vi, &cnt, &obj);
    LOG("[RED] fs ReadFile into %p+%#zx failed at +%#zx (EFAULT): VM region %#lx+%#lx protection %d%s", buf, sz, got, (unsigned long)ra, (unsigned long)rs, kr == KERN_SUCCESS ? vi.protection : -1, kr == KERN_SUCCESS ? "" : " (none)");
    errno = e;
}
__attribute__((noinline)) static void fs_read_log_fslog(uint64_t h, int64_t off, const void *buf, size_t got) {
    pthread_mutex_lock(&g_fslog_lock);
    static int hash_on = -1;
    if (hash_on < 0) hash_on = getenv("DM_FSLOG_HASH") != NULL;   // DM_FSLOG_HASH=1: append a column with the FNV-1a 64 of the content read (to compare whether the bytes read from two resource packs match)
    uint64_t fh = 0xcbf29ce484222325ull;
    if (hash_on) for (size_t i = 0; i < got; i++) fh = (fh ^ ((const uint8_t *)buf)[i]) * 0x100000001b3ull;
    if (hash_on) fprintf(g_fslog, "%.4f\t%s\t%lld\t%zu\t%p\t%016llx\n", (now_ns() - g_t0_ns) / 1e9, fslog_path(h), (long long)off, got, buf, (unsigned long long)fh);
    else fprintf(g_fslog, "%.4f\t%s\t%lld\t%zu\t%p\n", (now_ns() - g_t0_ns) / 1e9, fslog_path(h), (long long)off, got, buf);
    pthread_mutex_unlock(&g_fslog_lock);
}
__attribute__((noinline)) static void fs_read_log_meter(uint64_t h, int64_t off, size_t got) {
    static uint64_t n, bytes, next_b = 64 << 20;
    static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&m);
    n++; bytes += got;
    if (bytes >= next_b || n % 1000 == 0) {
        int lfd = fh_fd(h);
        LOG("fs read total: %llu reads %.1f MiB (this one: fd %d offset %#llx length %#zx)", n, bytes / 1048576.0, lfd >= 0 ? lfd : (int)h, off, got);
        if (bytes >= next_b) next_b += 64 << 20;
    }
    pthread_mutex_unlock(&m);
}
HLE_FORCE_DIRECT("_ZN2nn2fs8ReadFileEPmNS0_10FileHandleElPvm", "fsp-srv → pread(2)", Result, h_fs_ReadFile, size_t *out, uint64_t h, int64_t off, void *buf, size_t sz) { dm_thread_service_request(); h = FH_RAW(h);
    if (!out) return RES_FAIL;
    if (!h || (sz && !buf)) { *out = 0; return RES_FAIL; }   // null handle (e.g. a game keeping handle 0 after a failed open)
    size_t got = 0; int reprep = 0, fd = -1, noted_zstd = 0; int64_t base = 0;
    romfs_img *im = NULL;
    const img_ent *ent = NULL;
    if (IMG_H(h)) {   // an image entry: read the image's descriptor at the entry's offset, never past its end
        int mi = 0; const img_ent *x = img_handle_ent(h, &mi);
        if (!x || !x->type) { *out = 0; return RES_FAIL; }
        im = g_mnt[mi].img; ent = x; fd = im->fd; base = (int64_t)x->a;
        sz = off < 0 || (uint64_t)off >= x->b ? 0 : (size_t)(x->b - (uint64_t)off) < sz ? (size_t)(x->b - (uint64_t)off) : sz;
    } else {
        fd = fh_fd(h);
        if (fd < 0 || off < 0) { *out = 0; return RES_FAIL; }
    }
    dm_guest_write_prepare(buf, sz);   // The destination may be a texture pool page write-protected by the graphics layer: a kernel write to a read-only page returns EFAULT instead of page-faulting, so unprotect and mark dirty first
    int is_comp = ent && (__atomic_load_n(&ent->flags, __ATOMIC_RELAXED) & IMG_ENT_COMP_MASK);
    if (__builtin_expect(ent && (is_comp || (im && im->version == 4)), 0)) {
        if (sz > 0) {
            int did_zstd = 0;
            ssize_t zr;
            while ((zr = fs_read_img_zstd(im, ent, buf, sz, (uint64_t)off, &did_zstd)) < 0 &&
                   errno == EFAULT && reprep++ < 8) {
                fs_read_log_reprep(buf, sz, 0);
                dm_guest_write_prepare(buf, sz);
            }
            if (zr < 0) return err_res("pread", "fd");
            got = (size_t)zr;
            noted_zstd = did_zstd;
        }
        goto read_done;
    }
    if (im && sz > 0) {
        const uint8_t *mp = romfs_image_mapped(im, (uint64_t)base + (uint64_t)off, sz);
        if (mp) {
            if (sz >= (64u << 10)) dm_copy_big(buf, mp, sz, 5);
            else memcpy(buf, mp, sz);
            got = sz;
            goto read_done;
        }
        if (sz <= ROMFS_CACHE_MAX_READ) {
            ssize_t cr = fs_read_img_cached(im, buf, sz, (uint64_t)base + (uint64_t)off);
            if (cr >= 0) { got = (size_t)cr; goto read_done; }
            if (cr == -1) return err_res("pread", "fd");
        }
        if (romfs_image_pread_stream(im, buf, sz, (uint64_t)base + (uint64_t)off)) {
            got = sz;
            goto read_done;
        }
    }
    while (got < sz) {
        if ((uint64_t)base + (uint64_t)off > (uint64_t)INT64_MAX || got > (size_t)(INT64_MAX - (base + off))) { *out = got; return RES_FAIL; }
        int cur_fd = fd;
        int64_t cur_off = base + off + (int64_t)got;
        size_t cur_take = sz - got;
        if (im && im->part_count > 0) {
            uint64_t abs_off = (uint64_t)cur_off;
            uint32_t pi = (uint32_t)(abs_off >> ROMFS_PART_SHIFT);
            uint64_t po = abs_off & (ROMFS_PART_BYTES - 1);
            if (pi >= im->part_count || im->part_fds[pi] < 0) { *out = got; return RES_FAIL; }
            cur_fd = im->part_fds[pi];
            cur_off = (int64_t)po;
            uint64_t p_rem = ROMFS_PART_BYTES - po;
            if ((uint64_t)cur_take > p_rem) cur_take = (size_t)p_rem;
        }
        ssize_t r = pread(cur_fd, (uint8_t *)buf + got, cur_take, cur_off);
        if (r < 0) { if (errno == EINTR) continue;
            // The graphics layer write-protects tracked pages again after each upload (nvn_dirty.c), so a page made writable above can be read-only again by the time pread
            // writes it: a plain write would fault into the tracker's handler, a system call gets EFAULT. Prepare the rest again (unprotect, mark dirty) and read on. Monster Train 2
            // at 60 fps lost one read this way in two of three runs on the Mac (0x2c000 bytes of pool pages, protection read-only), never at 30 fps, where uploads come half as often
            if (errno == EFAULT && reprep++ < 8) {
                fs_read_log_reprep(buf, sz, got);
                dm_guest_write_prepare((uint8_t *)buf + got, sz - got); continue; }
            if (errno == EFAULT) fs_read_log_efault(buf, sz, got);   // the destination is not writable host memory: say where, with the protection of its VM region
            return err_res("pread", "fd"); }
        if (r == 0) break;
        got += r;
    }
read_done:
    if (__builtin_expect(!noted_zstd && im && im->version != 4 && !im->part_count && got >= (64u << 10) && ent && !(__atomic_load_n(&ent->flags, __ATOMIC_RELAXED) & IMG_ENT_COMP_MASK), 0)) {
        dm_mtl_io_note_raw_read(im, (uint64_t)base + (uint64_t)off, buf, got);
    }
    if (__builtin_expect(!noted_zstd && got >= (64u << 10) && (im || (fd >= 0 && fd < MAX_HOST_FD && atomic_load_explicit(&g_ftxn[fd], memory_order_relaxed) == 0)), 0)) {
        dm_gov_note_streaming_bytes((uint64_t)got);
    }
    *out = got;
    if (atomic_load_explicit(&g_fslog_ready, memory_order_acquire) && g_fslog) fs_read_log_fslog(h, off, buf, got);
    if (g_flag.fs) fs_read_log_meter(h, off, got);
    return RES_OK;
}
// A save fd's transaction read lock, taken; *stale: the fd was opened before a rollback swapped out its work tree (commit_mount_locked), so what it writes would land in the
// discarded tree and be lost: refused instead (upstream 9a4a3c5f8). Returns the transaction, or -1 for an fd outside one
static int txn_write_enter(int fd, const char *op, pthread_rwlock_t **guard, int *stale) {
    uint16_t token = atomic_load(&g_ftxn[fd]); uint64_t gen = atomic_load(&g_fgen[fd]);
    int txn = token ? token - 1 : -1;
    *stale = 0;
    if (txn >= 0) {
        *guard = &g_txn_lock[txn]; pthread_rwlock_rdlock(*guard);
        if (gen != atomic_load(&g_mnt[txn].work_gen)) {
            static _Atomic int said;
            if (atomic_fetch_add(&said, 1) < 8) LOG("[RED] fs %s on fd %d refused: the file was opened before its save's rollback, and its work directory is gone", op, fd);
            *stale = 1;
        }
    }
    return txn;
}
HLE_FORCE("_ZN2nn2fs9WriteFileENS0_10FileHandleElPKvmRKNS0_11WriteOptionE", "fsp-srv → pwrite(2)", Result, h_fs_WriteFile, uint64_t h, int64_t off, const void *buf, size_t sz, const void *opt) { dm_thread_service_request(); h = FH_RAW(h);
    int fd = fh_fd(h);
    if (fd < 0 || off < 0 || (sz && !buf) || sz > (uint64_t)(INT64_MAX - off)) return RES_FAIL;
    pthread_rwlock_t *txn_guard __attribute__((cleanup(txn_unlock))) = NULL;
    int stale = 0, txn = txn_write_enter(fd, "WriteFile", &txn_guard, &stale);
    if (stale) return RES_FAIL;
    (void)opt; size_t put = 0;
    if (txn >= 0) {                                                     // Save write injection point (for deterministic regression; only writes on the save mount are counted)
        pthread_once(&g_save_test_once, save_test_init);
        int n = atomic_fetch_add(&g_save_writes, 1) + 1;
        { uint64_t z = 0; atomic_compare_exchange_strong(&g_mnt[txn].first_write_ns, &z, clock_gettime_nsec_np(CLOCK_MONOTONIC)); }
        if (g_save_kill_n && n == g_save_kill_n) { LOG("DM_TEST_KILL_AT: save write #%d, calling _exit (simulates being killed mid-write)", n); _exit(9); }
        if (g_save_fail_n && n == g_save_fail_n) { LOG("DM_TEST_FS_FAIL: save write #%d returns failure errno=%d", n, g_save_fail_e); errno = g_save_fail_e; save_poison_txn(txn, g_save_fail_e); return err_res("pwrite (injected)", "fd"); }
    }
    while (put < sz) {
        ssize_t r = pwrite(fd, (const uint8_t *)buf + put, sz - put, off + (int64_t)put);
        if (r < 0) { if (errno == EINTR) continue; if (txn >= 0) save_poison_txn(txn, errno); return err_res("pwrite", "fd"); }
        if (r == 0) { errno = ENOSPC; if (txn >= 0) save_poison_txn(txn, ENOSPC); return err_res("pwrite (wrote 0 bytes)", "fd"); }   // This used to loop forever here
        put += r;
    }
    return RES_OK;
}
HLE_FORCE_DIRECT("_ZN2nn2fs11GetFileSizeEPlNS0_10FileHandleE", "fsp-srv → fstat(2)", Result, h_fs_GetFileSize, int64_t *out, uint64_t h) { dm_thread_service_request(); h = FH_RAW(h);
    if (!h || !out) return RES_FAIL;
    if (IMG_H(h)) { const img_ent *x = img_handle_ent(h, NULL); if (!x || !x->type) return RES_FAIL; *out = (int64_t)x->b; return RES_OK; }
    int fd = fh_fd(h);
    if (fd < 0) return RES_FAIL;
    struct stat st; if (fstat(fd, &st)) return err_res("fstat", "fd");
    *out = st.st_size; return RES_OK;
}
HLE_FORCE("_ZN2nn2fs11SetFileSizeENS0_10FileHandleEl", "fsp-srv → ftruncate(2)", Result, h_fs_SetFileSize, uint64_t h, int64_t sz) { dm_thread_service_request(); h = FH_RAW(h);
    int fd = fh_fd(h);
    if (fd < 0) return RES_FAIL;
    pthread_rwlock_t *txn_guard __attribute__((cleanup(txn_unlock))) = NULL;
    int stale = 0, txn = txn_write_enter(fd, "SetFileSize", &txn_guard, &stale);
    if (stale) return RES_FAIL;
    if (!ftruncate(fd, sz)) return RES_OK;
    int e = errno;
    if (txn >= 0 && !fs_guest_error(e)) save_poison_txn(txn, e);
    errno = e;
    return err_res("ftruncate", "fd");
}
HLE_FORCE_DIRECT("_ZN2nn2fs9FlushFileENS0_10FileHandleE", "fsp-srv; host writes are already in the page cache, flushing is a no-op", Result, h_fs_FlushFile, uint64_t h) { dm_thread_service_request(); h = FH_RAW(h); return (IMG_H(h) || fh_fd(h) >= 0) ? RES_OK : RES_FAIL; }
HLE_FORCE_DIRECT("_ZN2nn2fs9CloseFileENS0_10FileHandleE", "fsp-srv → close(2)", void, h_fs_CloseFile, uint64_t h) { dm_thread_service_request(); h = FH_RAW(h);
    int fd = fh_fd(h);
    if (fd < 0) return;   // null handle, invalid handle, or image entry: do not touch host descriptors
    atomic_store_explicit(&g_fmode[fd], 0, memory_order_relaxed); atomic_store(&g_ftxn[fd], 0); atomic_store(&g_fgen[fd], 0);
    close(fd); }
HLE_FORCE_DIRECT("_ZN2nn2fs15GetFileOpenModeENS0_10FileHandleE", "fsp-srv; the open mode is recorded by the host", int, h_fs_GetFileOpenMode, uint64_t h) { h = FH_RAW(h); if (IMG_H(h)) return MODE_READ; int fd = fh_fd(h); return fd >= 0 ? atomic_load_explicit(&g_fmode[fd], memory_order_relaxed) : 0; }

// ---------- Path operations ----------
HLE_FORCE("_ZN2nn2fs10CreateFileEPKcl", "fsp-srv → open(O_CREAT|O_EXCL)+ftruncate", Result, h_fs_CreateFile, const char *path, int64_t sz) { dm_thread_service_request();
    int mi; int64_t k; if (img_path(path, &mi, &k)) return k >= 0 ? RES_PATH_EXISTS : RES_FAIL;   // as RW_CREATE answers on a read-only folder
    HP_ACCESS(path, 1, 1); RW_CREATE();
    int fd = open(hp, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) return save_path_error("create", path);
    int rc = ftruncate(fd, sz); int e = errno; close(fd);
    if (!rc && set_guest_name(hp, path)) { rc = -1; e = errno; }
    if (rc) unlink(hp);
    errno = e; return rc ? save_path_error("create", path) : RES_OK;
}
HLE_FORCE("_ZN2nn2fs10DeleteFileEPKc", "fsp-srv → unlink(2)", Result, h_fs_DeleteFile, const char *path) { dm_thread_service_request();
    HP_ACCESS(path, 0, 1); RW();
    if (!unlink(hp)) return RES_OK;
    // A directory is not a file to Horizon (save data keeps them in separate tables): DeleteFile finds no file there, answers PathNotFound and changes nothing. Apple's unlink(2)
    // gives EPERM for a directory (Linux EISDIR), which save_path_error would take for the host's error and so refuse the save's next commit
    int e = errno; struct stat st;
    if ((e == EPERM || e == EISDIR) && !lstat(hp, &st) && S_ISDIR(st.st_mode)) { if (g_flag.fs) LOG("fs unlink of a directory, not found as a file: %s", path); return RES_PATH_NOT_FOUND; }
    errno = e; return save_path_error("unlink", path); }
HLE_FORCE("_ZN2nn2fs15CreateDirectoryEPKc", "fsp-srv → mkdir(2)", Result, h_fs_CreateDirectory, const char *path) { dm_thread_service_request();
    int mi; int64_t k; if (img_path(path, &mi, &k)) return k >= 0 ? RES_PATH_EXISTS : RES_FAIL;
    HP_ACCESS(path, 1, 1); RW_CREATE();
    if (mkdir(hp, 0755)) return save_path_error("mkdir", path);
    if (set_guest_name(hp, path)) { int e = errno; rmdir(hp); errno = e; return save_path_error("mkdir name", path); }
    return RES_OK; }
// Delete one directory entry: a directory with its tree, anything else (a symlink too, never followed) with unlink. lstat, not d_type: a filesystem may report DT_UNKNOWN
static int rm_tree_depth(const char *p, int depth);
static int rm_entry_depth(const char *c, int depth) {
    struct stat st; if (lstat(c, &st)) return -1;
    return S_ISDIR(st.st_mode) ? rm_tree_depth(c, depth + 1) : unlink(c);
}
static int rm_tree_depth(const char *p, int depth) {
    if (depth > 128) { errno = ELOOP; return -1; }
    struct stat st; if (lstat(p, &st)) return -1;
    if (!S_ISDIR(st.st_mode)) { errno = ENOTDIR; return -1; }   // a symlink to a directory is not entered: opendir would follow it and empty its target
    DIR *d = opendir(p); if (!d) return -1;
    struct dirent *e; char c[1024]; int rc = 0;
    while ((e = dir_next(d))) {
        if (snprintf(c, sizeof c, "%s/%s", p, e->d_name) >= (int)sizeof c) { errno = ENAMETOOLONG; rc = -1; break; }
        if ((rc = rm_entry_depth(c, depth))) break;   // keep the first failure, before readdir can clear errno
    }
    int err = errno; closedir(d);
    if (rc || err) { errno = err; return -1; }   // a child's failure first: rmdir of the parent would replace its errno (ENOTEMPTY)
    return rmdir(p);
}
static int rm_entry(const char *c) { return rm_entry_depth(c, 0); }
static int rm_tree(const char *p) { return rm_tree_depth(p, 0); }
static int is_mount_root(const char *hp) {
    for (int i = 0; i < g_nmnt; i++) if (!strcmp(g_mnt[i].dir, hp) || (g_mnt[i].commit[0] && !strcmp(g_mnt[i].commit, hp))) return 1;
    return 0;
}
HLE_FORCE("_ZN2nn2fs26DeleteDirectoryRecursivelyEPKc", "fsp-srv → recursive delete (only inside writable mounts)", Result, h_fs_DeleteDirRec, const char *path) { dm_thread_service_request();
    HP_ACCESS(path, 0, 1); RW();
    if (is_mount_root(hp)) return RES_FAIL;
    return rm_tree(hp) ? save_path_error("rmtree", path) : RES_OK;
}
// empty a directory and keep the directory itself (13 Sentinels)
HLE_FORCE("_ZN2nn2fs25CleanDirectoryRecursivelyEPKc", "fsp-srv → recursively deletes the directory's contents and keeps the directory (only inside writable mounts)", Result, h_fs_CleanDirRec, const char *path) { dm_thread_service_request();
    HP_ACCESS(path, 0, 1); RW();
    DIR *d = opendir(hp); if (!d) return save_path_error("cleandir", path);
    struct dirent *e; char c[1024]; int rc = 0;
    while ((e = dir_next(d))) {
        if (snprintf(c, sizeof c, "%s/%s", hp, e->d_name) >= (int)sizeof c) { errno = ENAMETOOLONG; rc = -1; break; }
        if ((rc = rm_entry(c))) break;
    }
    int err = errno; closedir(d);
    if (rc || err) { errno = err; return save_path_error("cleandir", path); }
    return RES_OK;
}
// file data cache (a global read cache in the fs process): the host reads through the page cache and leaves the buffer unused
HLE_FORCE_DIRECT("_ZN2nn2fs25EnableGlobalFileDataCacheEPvm", "fsp-srv global read cache; unused by the host", void, h_fs_EnableGlobalCache, void *buf, size_t sz) { (void)buf; (void)sz; }
HLE_FORCE_DIRECT("_ZN2nn2fs32EnableDefaultGlobalFileDataCacheEPvm", "fsp-srv default global read cache; unused by the host", void, h_fs_EnableDefGlobalCache, void *buf, size_t sz) { (void)buf; (void)sz; }
// the same cache for one file (SDK 11, Big Brain Academy: Brain vs. Brain; the game does not read the result)
HLE_FORCE_DIRECT("_ZN2nn2fs29EnableIndividualFileDataCacheEPKcPvm", "fsp-srv read cache for one file; unused by the host", Result, h_fs_EnableFileCache, const char *path, void *buf, size_t sz) {
    (void)path; (void)buf; (void)sz; return RES_OK;
}
HLE_FORCE_DIRECT("_ZN2nn2fs30DisableIndividualFileDataCacheEPKc", "fsp-srv read cache for one file; unused by the host", void, h_fs_DisableFileCache, const char *path) { (void)path; }
HLE_FORCE_DIRECT("_ZN2nn2fs26DisableGlobalFileDataCacheEv", "fsp-srv global read cache; unused by the host (DRAGON QUEST XI S's nninitStartup turns it off again after its start-up thread)", void, h_fs_DisableGlobalCache, void) {}
// SDK 11 (Metroid Dread): delete an empty directory
HLE_FORCE("_ZN2nn2fs15DeleteDirectoryEPKc", "fsp-srv → rmdir(2) (the directory must be empty)", Result, h_fs_DeleteDir, const char *path) { dm_thread_service_request();
    HP_ACCESS(path, 0, 1); RW();
    if (is_mount_root(hp)) return RES_FAIL;
    return rmdir(hp) ? save_path_error("rmdir", path) : RES_OK;
}
static Result rename_entry(const char *from, const char *to) {
    HP_ACCESS(from, 0, 1); RW(); char hp2[1024];
    if (is_mount_root(hp)) return RES_FAIL;
    if (!host_path_ex(to, hp2, sizeof hp2, NULL, 1)) return save_path_error("rename path", to);
    if (is_mount_root(hp2)) return RES_FAIL;
    if (!access(hp2, F_OK)) return RES_PATH_EXISTS;
    if (errno != ENOENT && errno != ENOTDIR) return save_path_error("rename probe", to);
    if (rename(hp, hp2)) return save_path_error("rename", from);
    if (dm_fs_test_fail("guestname") || set_guest_name(hp2, to)) { int e = errno ? errno : EIO;
        if (dm_fs_test_fail("renameback") || rename(hp2, hp)) {   // the rollback fails too: the file stays at the new path with wrong guest-name metadata, whatever the first error was; do not exit -- inside a transactional save, its commit is refused (committed version unchanged; recloning restores it). rename_any keeps both paths on one mount
            int re = errno, saved = save_poison_path(from, e);
            LOG("[RED] fs rename: writing the name metadata failed and so did the rollback errno=%d: %s stays at the new path%s", re, hp2, saved ? ", the save's commit will be refused" : "");
        }
        errno = e; return save_path_error("rename name", from); }
    return RES_OK;
}
// The mount name of a path, the part before ':' as Horizon's FindFileSystem takes it; 0 without one
static int path_mount_name(const char *path, char *name, size_t n) {
    const char *c = path ? strchr(path, ':') : NULL;
    if (!c || (size_t)(c - path) >= n) return 0;
    memcpy(name, path, (size_t)(c - path)); name[c - path] = 0;
    return 1;
}
// Horizon's RenameFile and RenameDirectory find each path's file system by its mount name and refuse two before touching either (the two accessors must be one, ResultRenameToOtherFileSystem):
// so a rename never reaches a read-only mount from a writable one, and account and device saves, one folder on the host, are two mounts here as there
static Result rename_any(const char *from, const char *to) {
    char a[0x30], b[0x30];
    if (path_mount_name(from, a, sizeof a) && path_mount_name(to, b, sizeof b) && strcmp(a, b)) { LOG("fs rename %s → %s: two mounts, refused", from, to); return RES_RENAME_OTHER_FS; }
    return rename_entry(from, to);
}
HLE_FORCE("_ZN2nn2fs10RenameFileEPKcS2_", "fsp-srv → rename(2)", Result, h_fs_RenameFile, const char *from, const char *to) { dm_thread_service_request(); return rename_any(from, to); }
// The Great Ace Attorney Chronicles (SDK 10) imports it; a directory carries its guest name the same way as a file
HLE_FORCE("_ZN2nn2fs15RenameDirectoryEPKcS2_", "fsp-srv → rename(2) of a directory", Result, h_fs_RenameDir, const char *from, const char *to) { dm_thread_service_request(); return rename_any(from, to); }
HLE_FORCE("_ZN2nn2fs12GetEntryTypeEPNS0_18DirectoryEntryTypeEPKc", "fsp-srv → stat(2)", Result, h_fs_GetEntryType, int32_t *out, const char *path) { dm_thread_service_request();
    if (!out) return RES_FAIL;
    int mi; int64_t k;
    if (img_path(path, &mi, &k)) { if (k < 0) return err_res("stat", path); *out = g_mnt[mi].img->e[k].type ? ENT_FILE : ENT_DIR; return RES_OK; }
    HP(path); struct stat st;
    if (stat(hp, &st)) return err_res("stat", hp);
    *out = S_ISDIR(st.st_mode) ? ENT_DIR : ENT_FILE; return RES_OK;
}

// ---------- Directories ----------
typedef struct {
    DIR *d; char path[1024]; DIR *od; char opath[1024];
    const romfs_img *img; uint64_t img_first, img_count, img_pos;   // a RomFS image directory: its children streamed by cursor (NXNative 5e55efad8)
    DirectoryEntry *snap; int64_t nsnap, psnap;
    int mode;
} dirh_t;
// 0, or -1 with errno set when a folder of the overlay cannot be read: nothing is kept
static int dir_snapshot(dirh_t *h, const mount_t *m, const char *rest) {
    char fwd[1024]; rest = fwd_slashes(rest, fwd, sizeof fwd);
    char *roots = strdup(m->overlay);
    size_t cap = 2048; char (*names)[0x301] = malloc(cap * sizeof *names);
    const char **all = calloc(65, sizeof *all);
    char *parent = malloc(1024), *guest = malloc(0x301), *rel = malloc(2048), *resolved = malloc(1024);
    if (!roots || !names || !all || !parent || !guest || !rel || !resolved) die("rom overlay directory snapshot allocation failed");
    size_t nn = 0; int nr = 0, err = 0;
    all[nr++] = m->dir;
    char *save = NULL;
    for (char *root = strtok_r(roots, ":", &save); root && nr < 65; root = strtok_r(NULL, ":", &save)) all[nr++] = root;
    for (int ri = nr - 1; ri >= 0; ri--) {
        if (!root_path(all[ri], rest, parent, 1024)) continue;
        DIR *x = opendir(parent); if (!x) continue;   // an image base is no folder: its names are added below
        struct dirent *e;
        while ((e = dir_next(x))) {
            if (!guest_name(parent, e->d_name, guest, 0x301)) continue;
            int dup = 0; for (size_t j = 0; j < nn; j++) if (!strcmp(names[j], guest)) { dup = 1; break; }
            if (dup) continue;
            if (nn == cap && !(names = realloc(names, (cap *= 2) * sizeof *names))) die("rom overlay directory snapshot allocation failed");
            strlcpy(names[nn++], guest, sizeof names[0]);
        }
        err = errno; closedir(x);
        if (err) goto done;
    }
    size_t nov = nn; int64_t dk = m->img ? img_find(m->img, rest) : -1;
    if (dk >= 0 && !m->img->e[dk].type)   // the image's own entries of this directory, after the overlay folders' (only those can repeat a name)
        for (uint64_t j = 0; j < m->img->e[dk].b; j++) {
            const img_ent *c = &m->img->e[m->img->e[dk].a + j]; size_t l = c->nlen < 0x300 ? c->nlen : 0x300;
            memcpy(guest, m->img->names + c->name, l); guest[l] = 0;
            int dup = 0; for (size_t i = 0; i < nov; i++) if (!strcmp(names[i], guest)) { dup = 1; break; }
            if (dup) continue;
            if (nn == cap && !(names = realloc(names, (cap *= 2) * sizeof *names))) die("rom overlay directory snapshot allocation failed");
            strlcpy(names[nn++], guest, sizeof names[0]);
        }
    h->snap = calloc(nn ? nn : 1, sizeof *h->snap); h->nsnap = (int64_t)nn;
    if (!h->snap) die("rom overlay directory snapshot allocation failed");
    for (size_t j = 0; j < nn; j++) {
        strlcpy(h->snap[j].name, names[j], sizeof h->snap[j].name);
        snprintf(rel, 2048, "%s/%s", rest, names[j]);
        struct stat st; int64_t k;
        if (rom_overlay_path(m, rel, resolved, 1024)) { if (!stat(resolved, &st)) { h->snap[j].type = S_ISDIR(st.st_mode) ? ENT_DIR : ENT_FILE; h->snap[j].size = S_ISDIR(st.st_mode) ? 0 : st.st_size; } }
        else if (m->img && (k = img_find(m->img, rel)) >= 0) { h->snap[j].type = m->img->e[k].type ? ENT_FILE : ENT_DIR; h->snap[j].size = m->img->e[k].type ? (int64_t)m->img->e[k].b : 0; }
    }
done:
    free(resolved); free(rel); free(guest); free(parent); free(all); free(names); free(roots);
    errno = err; return err ? -1 : 0;
}
HLE_FORCE("_ZN2nn2fs13OpenDirectoryEPNS0_15DirectoryHandleEPKci", "fsp-srv → opendir(3)", Result, h_fs_OpenDirectory, uint64_t *out, const char *path, int mode) { dm_thread_service_request();
    if (!out || !path) { errno = EINVAL; return RES_FAIL; }   // no path: a failure, and no handle published (ported from NXNative 6f8acd18c)
    int mi; int64_t k;
    if (img_path(path, &mi, &k)) {   // an image directory: its children are one immutable run in the image index, streamed by cursor without allocating a snapshot
        if (k >= 0 && g_mnt[mi].img->e[k].type) errno = ENOTDIR, k = -1;
        if (k < 0) return err_res("opendir", path);
        const romfs_img *m = g_mnt[mi].img; const img_ent *x = &m->e[k];
        dirh_t *h = calloc(1, sizeof *h);
        if (!h) return err_res("directory allocation", path);
        h->img = m; h->img_first = x->a; h->img_count = x->b; h->mode = mode; strlcpy(h->path, path, sizeof h->path);
        *out = (uint64_t)h; return RES_OK;
    }
    HP(path); DIR *d = opendir(hp);
    if (!d) return err_res("opendir", hp);
    dirh_t *h = calloc(1, sizeof *h);
    if (!h) { int e = errno; closedir(d); errno = e; return err_res("directory allocation", hp); }
    h->d = d; strlcpy(h->path, hp, sizeof h->path); h->mode = mode;
    const char *c = strchr(path, ':');
    if (c) for (int i = 0; i < g_nmnt; i++) if (g_mnt[i].overlay[0] && mnt_is(&g_mnt[i], path, (size_t)(c - path))) {
        if (dir_snapshot(h, &g_mnt[i], c + 1)) { int err = errno; closedir(d); free(h); errno = err; return err_res("opendir", hp); }
        break;
    }
    *out = (uint64_t)h; return RES_OK;
}
HLE_FORCE("_ZN2nn2fs13ReadDirectoryEPlPNS0_14DirectoryEntryENS0_15DirectoryHandleEl", "fsp-srv → readdir(3)", Result, h_fs_ReadDirectory, int64_t *count, DirectoryEntry *ents, uint64_t hh, int64_t max) { dm_thread_service_request();
    if (!count) return RES_FAIL;
    if (!hh || max < 0 || (max > 0 && !ents)) { *count = 0; return RES_FAIL; }
    dirh_t *h = (dirh_t *)hh; int64_t n = 0;
    if (h->img) {
        while (n < max && h->img_pos < h->img_count) {
            const img_ent *c = &h->img->e[h->img_first + h->img_pos++];
            if (!(h->mode & (c->type ? DIRMODE_FILE : DIRMODE_DIR))) continue;
            DirectoryEntry *o = &ents[n++]; memset(o, 0, sizeof *o);
            size_t l = c->nlen < sizeof o->name ? c->nlen : sizeof o->name - 1;
            memcpy(o->name, h->img->names + c->name, l);
            o->type = c->type ? ENT_FILE : ENT_DIR; o->size = c->type ? (int64_t)c->b : 0;
        }
        *count = n; return RES_OK;
    }
    PATH_LOCK(); struct dirent *e;
    if (h->snap) { while (n < max && h->psnap < h->nsnap) { DirectoryEntry *src = &h->snap[h->psnap++]; if (!(h->mode & (src->type == ENT_DIR ? DIRMODE_DIR : DIRMODE_FILE))) continue; ents[n++] = *src; } *count = n; return RES_OK; }
    int dfd = dirfd(h->d);
    while (n < max) {
        if (!(e = dir_next(h->d))) { if (errno) { *count = n; return err_res("readdir", h->path); } break; }
        // a directory's type comes from d_type without stat; files need a size, taken with fstatat relative to the directory fd (following links, like the old stat)
        struct stat st; int isdir;
        if (e->d_type == DT_DIR) isdir = 1;
        else { if (fstatat(dfd, e->d_name, &st, 0)) continue; isdir = S_ISDIR(st.st_mode); }
        if (!(h->mode & (isdir ? DIRMODE_DIR : DIRMODE_FILE))) continue;
        DirectoryEntry *o = &ents[n++]; memset(o, 0, sizeof *o);
        if (!guest_name(h->path, e->d_name, o->name, sizeof o->name)) { char c[1280]; snprintf(c, sizeof c, "%s/%s", h->path, e->d_name); *count = n - 1; return err_res("directory name", c); }
        o->type = isdir ? ENT_DIR : ENT_FILE; o->size = isdir ? 0 : st.st_size;
    }
    *count = n; return RES_OK;
}
HLE_FORCE("_ZN2nn2fs14CloseDirectoryENS0_15DirectoryHandleE", "fsp-srv → closedir(3)", void, h_fs_CloseDirectory, uint64_t hh) { dm_thread_service_request();
    if (!hh) return;   // the game also closes after a failed open (handle 0): nothing to do in the original either
    dirh_t *h = (dirh_t *)hh; if (h->d) closedir(h->d); if (h->od) closedir(h->od); free(h->snap); free(h);
}

// ---------- Overloads from newer SDKs (SDK 16: MountRom without a cache, ReadFile without the bytes-read output / with read options, directory entry count) ----------
HLE_FORCE("_ZN2nn2fs8MountRomEPKc", "fsp-srv; rom → host RomFS directory (overload without the cache arguments)", Result, h_fs_MountRom1, const char *name) { return h_fs_MountRom(name, NULL, 0); }
// SDK 19 (Metroid Prime 4: Beyond, Breath of the Wild Switch 2 Edition): MountRom and QueryMountRomCacheSize with a program index.
// The program's own index (low 12 bits of DM_GAME_PROGRAM_ID) mounts DM_ROMFS; another program index mounts sibling romfs_programs/<idx>.img (or folder)
// beside DM_ROMFS when present (without a red line), falling back to DM_ROMFS with a red line for single-RomFS layouts.
HLE_FORCE("_ZN2nn2fs8MountRomEPKciPvm", "fsp-srv; rom → host RomFS directory or sibling romfs_programs/<idx> (SDK 19 overload with an index)", Result, h_fs_MountRomIdx, const char *name, int idx, void *cache, size_t sz) {
    int own = (int)(DM_GAME_PROGRAM_ID & 0xfff);
    if (idx == own) return h_fs_MountRom(name, cache, sz);
    char dir[1024];
    if (rom_program_dir(dir, sizeof dir, idx)) {
        dm_thread_service_request();
        (void)cache; (void)sz;
        return mount_rom_dir(name, dir, 0);
    }
    LOG("[RED] fs::MountRom(%s, program index %d): the host has one RomFS, this program's", name, idx);
    return h_fs_MountRom(name, cache, sz);
}
HLE_FORCE("_ZN2nn2fs22QueryMountRomCacheSizeEPmi", "fsp-srv; cache size for own or sibling program RomFS (SDK 19 overload with an index)", Result, h_fs_QueryRomCacheIdx, size_t *out, int idx) {
    int own = (int)(DM_GAME_PROGRAM_ID & 0xfff);
    if (idx == own) return h_fs_QueryRomCache(out);
    char dir[1024];
    *out = rom_program_dir(dir, sizeof dir, idx) ? romfs_work_size(dir) : 0x1000;
    return RES_OK;
}
// ReadFile without the bytes-read output: the read must be complete; a short read (past the end of file) is returned as a failure
HLE_FORCE_DIRECT("_ZN2nn2fs8ReadFileENS0_10FileHandleElPvm", "fsp-srv → pread(2), must read in full", Result, h_fs_ReadFileExact, uint64_t h, int64_t off, void *buf, size_t sz) {
    size_t got = 0; Result r = h_fs_ReadFile(&got, h, off, buf, sz);
    if (r != RES_OK) return r;
    if (got != sz) { LOG("fs ReadFile short read: fd %d offset %lld wanted %zu got %zu", (int)FH_IN(h), (long long)off, sz, got); return RES_FAIL; }
    return RES_OK;
}
HLE_FORCE_DIRECT("_ZN2nn2fs8ReadFileEPmNS0_10FileHandleElPvmRKNS0_10ReadOptionE", "fsp-srv → pread(2) (overload with read options, which the host ignores)", Result, h_fs_ReadFileOpt,
          size_t *out, uint64_t h, int64_t off, void *buf, size_t sz, const void *opt) { (void)opt; return h_fs_ReadFile(out, h, off, buf, sz); }
// With read options and no bytes-read output: must read in full, like h_fs_ReadFileExact. Unhooked, the SDK's own reads the host's handle as a FileAccessor* (SD GUNDAM G GENERATION CROSS RAYS)
HLE_FORCE_DIRECT("_ZN2nn2fs8ReadFileENS0_10FileHandleElPvmRKNS0_10ReadOptionE", "fsp-srv → pread(2), must read in full (overload with read options, which the host ignores)", Result, h_fs_ReadFileExactOpt,
          uint64_t h, int64_t off, void *buf, size_t sz, const void *opt) { (void)opt; return h_fs_ReadFileExact(h, off, buf, sz); }
HLE_FORCE("_ZN2nn2fs22GetDirectoryEntryCountEPlNS0_15DirectoryHandleE", "fsp-srv; directory entry count (filtered by the mode given at open, read position untouched)", Result, h_fs_DirCount, int64_t *out, uint64_t hh) { dm_thread_service_request();
    if (!hh || !out) { if (out) *out = 0; return RES_FAIL; }
    dirh_t *h = (dirh_t *)hh; int64_t n = 0;
    if (h->img) {
        int want = h->mode & (DIRMODE_DIR | DIRMODE_FILE);
        if (want == (DIRMODE_DIR | DIRMODE_FILE)) n = (int64_t)h->img_count;
        else if (want) for (uint64_t i = 0; i < h->img_count; i++) if (want & (h->img->e[h->img_first + i].type ? DIRMODE_FILE : DIRMODE_DIR)) n++;
        *out = n; return RES_OK;
    }
    PATH_LOCK();
    if (h->snap) { for (int64_t i = 0; i < h->nsnap; i++) if (h->mode & (h->snap[i].type == ENT_DIR ? DIRMODE_DIR : DIRMODE_FILE)) n++; *out = n; return RES_OK; }
    DIR *d = opendir(h->path); if (!d) return err_res("opendir", h->path);
    struct dirent *e;
    while ((e = dir_next(d))) {
        char c[1280]; snprintf(c, sizeof c, "%s/%s", h->path, e->d_name);
        struct stat st; if (stat(c, &st)) continue;
        if (h->mode & (S_ISDIR(st.st_mode) ? DIRMODE_DIR : DIRMODE_FILE)) n++;
    }
    int err = errno; closedir(d);
    if (err) { errno = err; return err_res("readdir", h->path); }
    *out = n; return RES_OK;
}
// File system access log and thread priority: on the real device both ask fsp-srv (the access log switch lives in the service); the host has no access log and priority does not affect pread
HLE_FORCE_DIRECT("_ZN2nn2fs26SetPriorityOnCurrentThreadENS0_8PriorityE", "fsp-srv; file read priority, ignored by the host", void, h_fs_SetPrio, int prio) { (void)prio; }
HLE_FORCE_DIRECT("_ZN2nn2fs6detail18IsEnabledAccessLogEj", "fsp-srv; access log always off (returns bool)", unsigned, h_fs_AccessLogMask, unsigned mask) { (void)mask; return 0; }
HLE_FORCE_DIRECT("_ZN2nn2fs6detail18IsEnabledAccessLogEv", "fsp-srv; access log always off (returns bool)", unsigned, h_fs_AccessLog, void) { return 0; }

#ifndef DM_MOVIE_MEMORY_PRESSURE_DEFINED
#define DM_MOVIE_MEMORY_PRESSURE_DEFINED 1
extern void dm_movie_memory_pressure(int level) __attribute__((weak));
__attribute__((weak)) void dm_movie_memory_pressure(int level) { (void)level; }
#endif

// Memory pressure callback from the Mac/iOS front ends: trim idle RomFS caches on all mounted images when level >= 1.
void dm_fs_memory_pressure(int level) {
    if (level < 1) return;
#ifdef DM_ZSTD
    dm_zstd_bump_trim_gen();
    size_t zfreed = dm_zstd_tls_trim_all();
    dm_zstd_tls_trim_self();
    (void)zfreed;
#endif
    dm_movie_memory_pressure(level);
    int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
    size_t freed = dir_index_evict_all();
    for (int i = 0; i < nmnt && i < MAX_MOUNT; i++) {
        romfs_img *img = g_mnt[i].img;
        if (img) freed += romfs_image_trim(img);
    }
    if (freed) LOG("fs: memory pressure %d trimmed %zu KB of idle RomFS caches", level, freed >> 10);
}
size_t dm_fs_proactive_trim(size_t budget_bytes) {
    if (!budget_bytes) return 0;
    size_t freed = 0;
    int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
    for (int i = 0; i < nmnt && i < MAX_MOUNT && freed < budget_bytes; i++) {
        romfs_img *img = g_mnt[i].img;
        if (img) freed += romfs_image_trim_proactive(img, budget_bytes - freed);
    }
    return freed;
}
void dm_fs_trim_stats(uint64_t *retired, uint64_t *released, uint64_t *rebuilt) {
    uint64_t ret = 0, rel = 0, reb = 0;
    int nmnt = atomic_load_explicit(&g_nmnt, memory_order_acquire);
    for (int i = 0; i < nmnt && i < MAX_MOUNT; i++) {
        romfs_img *img = g_mnt[i].img;
        if (!img) continue;
        ret += atomic_load_explicit(&img->trim_retired_bytes, memory_order_relaxed);
        rel += atomic_load_explicit(&img->trim_released_bytes, memory_order_relaxed);
        reb += atomic_load_explicit(&img->trim_rebuilt_bytes, memory_order_relaxed);
    }
    if (retired) *retired = ret;
    if (released) *released = rel;
    if (rebuilt) *rebuilt = reb;
}

#ifdef DM_ZSTD
// Native host libzstd one-shot decompression take-over (runs on big host stack via HLE_FORCE_BIG).
// Only stateless ZSTD_decompress is intercepted; ZSTD_decompressDCtx is intentionally NOT intercepted
// because an opaque guest ZSTD_DCtx* may hold a raw prefix dictionary whose frame header has dictID == 0.
HLE_FORCE("ZSTD_decompress", "native host libzstd one-shot decompress", size_t, h_zstd_decompress,
          void *dst, size_t dstCapacity, const void *src, size_t srcSize) {
    if (dst && dstCapacity) dm_guest_write_prepare(dst, dstCapacity);
#ifdef __APPLE__
    fs_zstd_qos_guard_t qg = fs_zstd_qos_enter(dstCapacity);
#endif
    ZSTD_DCtx *ctx = dm_zstd_dctx();
    size_t r;
    if (ctx) {
        r = ZSTD_decompressDCtx(ctx, dst, dstCapacity, src, srcSize);
        dm_zstd_tls_dctx_release();
    } else {
        r = ZSTD_decompress(dst, dstCapacity, src, srcSize);
    }
#ifdef __APPLE__
    fs_zstd_qos_leave(qg);
#endif
    if (!ZSTD_isError(r) && r > 0) dm_gov_note_zstd_read((uint64_t)r);
    return r;
}
#endif
