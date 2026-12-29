// Save write and save transaction unit test (takes seconds): includes hle_fs.c directly and calls its static implementation; pwrite is replaced by a scriptable fake.
// All expected values are hand-written from the semantics, not computed by calling the implementation under test:
//   (1) pwrite returns 0 (can happen when the disk is full) -> WriteFile returns failure after one call (it used to loop forever here);
//   (2) pwrite writes in pieces (3 bytes first, then the rest) -> success and the file content is complete;
//   (3) transaction: the failure in (1) causes this transaction's Commit to be rejected and the working directory to return to the committed version; the next transaction writes in the working directory, the committed directory is still the old version before Commit and the new version after Commit;
//   (4) DM_TEST_FS_FAIL=write:N:errno makes only the Nth save write fail, with writes before and after proceeding normally; that transaction's Commit is rejected, the committed version is unchanged, and the front end receives one notification;
//      the next transaction commits normally, and the final save = the content of the next transaction;
//   (5) remounting discards uncommitted content;
//   (8) a save folder that cannot clone (ENOTSUP: HFS+, exFAT) mounts read-only and tells the front end; recursive deletes unlink symlinks and never empty their targets;
//   (9) a save whose names hold backslashes (a host from before backslash paths) moves to today's names at mount, a taken name kept as it is.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <signal.h>
#include <sys/clonefile.h>                // declared before the define, so only hle_fs.c's calls go to the fake
static ssize_t fake_pwrite(int fd, const void *buf, size_t n, off_t off);
static int fake_clonefile(const char *src, const char *dst, uint32_t flags);
#define pwrite fake_pwrite
#define clonefile fake_clonefile
#include "../hle_fs.c"
#undef pwrite
#undef clonefile
ssize_t pwrite(int, const void *, size_t, off_t);
static int g_clone_enotsup, g_clone_err;      // g_clone_enotsup: clonefile fails as on HFS+ and exFAT (ENOTSUP); g_clone_err: injected clonefile errno
static int fake_clonefile(const char *src, const char *dst, uint32_t flags) {
    if (g_clone_enotsup) { errno = ENOTSUP; return -1; }
    if (g_clone_err) { errno = g_clone_err; return -1; }
    return clonefile(src, dst, flags);
}

struct dm_flags g_flag; uint64_t g_t0_ns; uint64_t now_ns(void) { return 0; }   // stubs for log timestamps and the read path (not used by the write path)
void dm_guest_write_prepare(void *a, size_t n) { (void)a; (void)n; }
extern int g_nfail, g_lasterr;                                        // front-end notification count (the strong implementation in t_fs_stub.c replaces the weak one in hle_fs.c)
static int g_mode, g_calls;                   // 0 write normally; 1 always return 0; 2 write only 3 bytes the first time
static ssize_t fake_pwrite(int fd, const void *buf, size_t n, off_t off) {
    g_calls++;
    if (g_mode == 1) { if (g_calls > 1000) { printf("  ✗ pwrite retried over 1000 times after returning 0 (endless loop)\n"); exit(1); } return 0; }
    if (g_mode == 2 && g_calls == 1 && n > 3) n = 3;
    return pwrite(fd, buf, n, off);
}
static int fails, checks;
#define CHECK(c, ...) do { checks++; if (!(c)) { fails++; printf("  ✗ "); } else printf("  ✓ "); printf(__VA_ARGS__); printf("\n"); } while (0)
static void put(const char *p, const char *s) { FILE *f = fopen(p, "w"); fputs(s, f); fclose(f); }
static int same(const char *p, const char *s) {
    char b[64] = {0}; FILE *f = fopen(p, "r"); if (!f) return 0; size_t k = fread(b, 1, sizeof b - 1, f); fclose(f);
    return k == strlen(s) && !memcmp(b, s, k);
}
static Result write_save(const char *path, const char *s) {           // open -> set size -> write -> close
    uint64_t h; Result r = h_fs_OpenFile(&h, path, MODE_WRITE); if (r) return r;
    h_fs_SetFileSize(h, (int64_t)strlen(s));
    r = h_fs_WriteFile(h, 0, s, strlen(s), NULL); h_fs_CloseFile(h); return r;
}
static int read_fs(const char *path, char *out, size_t n) { uint64_t h; size_t got = 0; if (h_fs_OpenFile(&h, path, MODE_READ)) return 0; Result r = h_fs_ReadFile(&got, h, 0, out, n - 1); h_fs_CloseFile(h); out[got] = 0; return !r; }
// The host's log goes to stderr: err_to sends it to a file and returns the old stderr, err_back restores it and reads what was logged, so a test can check the count lines' wording
// A file that cannot be opened leaves stderr where it was (the checks on the log then fail), never fd 2 closed
static int err_to(const char *path) { fflush(stderr); int s = dup(2), fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644); if (fd >= 0) { dup2(fd, 2); close(fd); } return s; }
static void err_back(int s, const char *path, char *buf, size_t n) { fflush(stderr); if (s >= 0) { dup2(s, 2); close(s); } FILE *f = fopen(path, "rb"); size_t k = f ? fread(buf, 1, n - 1, f) : 0; buf[k] = 0; if (f) fclose(f); }

// A stand-in for the SDK's own mount table: one RAM disk, and what the host asks of it (Unmount of an SDK-owned mount, GitHub issue #1012)
extern void *(*t_guest_sym)(const char *);
static int g_sdk_cache_mounted, g_sdk_asked, g_sdk_unmounts, g_sdk_no_is_mounted;
static int sdk_is_mounted(const char *name) { g_sdk_asked++; return g_sdk_cache_mounted && !strcmp(name, "cache"); }
static void sdk_unmount(const char *name) { g_sdk_unmounts++; if (!g_sdk_cache_mounted || strcmp(name, "cache")) abort(); g_sdk_cache_mounted = 0; }   // as the SDK's: not mounted aborts
static void *sdk_sym(const char *name) {
    if (!strcmp(name, "_ZN2nn2fs9IsMountedEPKc")) return g_sdk_no_is_mounted ? NULL : (void *)sdk_is_mounted;
    if (!strcmp(name, "_ZN2nn2fs7UnmountEPKc")) return (void *)sdk_unmount;
    return NULL;
}

int main(void) {
    char root[1024], save[1100], work[1200], p[1200];
    const char *sp = getenv("TMPDIR"); snprintf(root, sizeof root, "%s/t_fs.XXXXXX", sp ? sp : "/private/tmp");
    if (!mkdtemp(root)) { perror("mkdtemp"); return 1; }
    char rom[1100], overlay[1100], rdata[1200], odata[1200], fn[1300], got[64];
    snprintf(rom, sizeof rom, "%s/rom", root); snprintf(overlay, sizeof overlay, "%s/overlay", root); snprintf(rdata, sizeof rdata, "%s/data", rom); snprintf(odata, sizeof odata, "%s/data", overlay);
    mkdir(rom, 0755); mkdir(overlay, 0755); mkdir(rdata, 0755); mkdir(odata, 0755);
    snprintf(fn, sizeof fn, "%s/same", rdata); put(fn, "base"); snprintf(fn, sizeof fn, "%s/same", odata); put(fn, "overlay"); snprintf(fn, sizeof fn, "%s/base", rdata); put(fn, "only-base"); snprintf(fn, sizeof fn, "%s/over", odata); put(fn, "only-overlay");
    setenv("TMPDIR", root, 1);   // a profile's cvar overlay (game_cvar_mount) is written under the app's temporary folder: this test's own, removed at its end
    setenv("DM_ROMFS", rom, 1); setenv("DM_ROMFS_OVERLAY", overlay, 1); CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK, "mount RomFS with two layers (base + overlay)");
    size_t rom_cache = 0; CHECK(h_fs_QueryRomCacheIdx(&rom_cache, 0) == RES_OK && rom_cache == 0x1000, "SDK 19: the cache size overload with a program index");
    CHECK(h_fs_MountRomIdx("rom2", 0, NULL, 0) == RES_OK && read_fs("rom2:/data/base", got, sizeof got) && !strcmp(got, "only-base"), "SDK 19: MountRom with a program index mounts the RomFS");
    {   // the program's own index (Xenoblade Chronicles X's Switch 2 program mounts its index 1 as romo:) and another program's index without romfs_programs/<idx> both fall back to this program's RomFS
        int own = (int)(DM_GAME_PROGRAM_ID & 0xfff), other = own ? 0 : 1;
        CHECK(h_fs_MountRomIdx("own", own, NULL, 0) == RES_OK && read_fs("own:/data/base", got, sizeof got) && !strcmp(got, "only-base"), "MountRom with this program's own index %d mounts its RomFS", own);
        CHECK(h_fs_MountRomIdx("other", other, NULL, 0) == RES_OK && read_fs("other:/data/base", got, sizeof got) && !strcmp(got, "only-base"), "MountRom with another program's index %d falls back when romfs_programs/%d is absent", other, other);
        // With romfs_programs/<other> beside DM_ROMFS, MountRomIdx mounts the sibling program's RomFS separately (without touching primary content:/ or logging [RED])
        char progs_dir[1150], sib_dir[1200], sib_sys[1250], sib_ver[1300], sib_log[1200], logbuf[1024];
        snprintf(progs_dir, sizeof progs_dir, "%s/romfs_programs", root);
        snprintf(sib_dir, sizeof sib_dir, "%s/%d", progs_dir, other);
        snprintf(sib_sys, sizeof sib_sys, "%s/System", sib_dir);
        snprintf(sib_ver, sizeof sib_ver, "%s/Version.txt", sib_sys);
        snprintf(sib_log, sizeof sib_log, "%s/sib_mount.log", root);
        mkdir(progs_dir, 0755); mkdir(sib_dir, 0755); mkdir(sib_sys, 0755); put(sib_ver, "1.9.0");
        size_t sib_cache = 0;
        CHECK(h_fs_QueryRomCacheIdx(&sib_cache, other) == RES_OK && sib_cache > 0 && sib_cache != 0x1000, "QueryMountRomCacheSize for sibling program %d reports real RomFS table size (%zu)", other, sib_cache);
        int saved_err = err_to(sib_log);
        Result mr = h_fs_MountRomIdx("conorig", other, NULL, 0);
        err_back(saved_err, sib_log, logbuf, sizeof logbuf);
        int32_t et = -1;
        CHECK(mr == RES_OK && !strstr(logbuf, "[RED]"), "MountRomIdx mounts sibling romfs_programs/%d cleanly without [RED]", other);
        CHECK(read_fs("conorig:/System/Version.txt", got, sizeof got) && !strcmp(got, "1.9.0"), "sibling mount serves romfs_programs/%d/System/Version.txt", other);
        CHECK(h_fs_GetEntryType(&et, "rom:/System/Version.txt") == RES_PATH_NOT_FOUND, "primary RomFS does not see sibling-only files");
    }
    CHECK(read_fs("rom:/data/same", got, sizeof got) && !strcmp(got, "overlay"), "the overlay file wins"); CHECK(read_fs("rom:/data/base", got, sizeof got) && !strcmp(got, "only-base"), "falls back to the base when the overlay lacks the file");
    uint64_t rh; CHECK(h_fs_OpenFile(&rh, "rom:/data/same", MODE_WRITE) == RES_FAIL, "the two-layer mount refuses writes");
    CHECK(read_fs("rom:\\data\\over", got, sizeof got) && !strcmp(got, "only-overlay") && read_fs("rom:\\data\\base", got, sizeof got) && !strcmp(got, "only-base"), "backslashes separate as slashes do, in both layers");
    CHECK(h_fs_OpenFile(&rh, "rom:/data/base", MODE_READ) == RES_OK && rh && !(rh & 15), "a folder file's handle is 16-byte aligned, as a Horizon FileAccessor pointer is (%#llx)", (unsigned long long)rh); h_fs_CloseFile(rh);
    static const char cvar_file[] = DM_GAME_CVAR_FILE, cvar_rows_[] = DM_GAME_CVAR_ROWS;
    if (cvar_file[0] && !strncmp(cvar_rows_, "balanced ", 9)) {   // a profile with a cvar overlay (game_cvar_mount): this folder has no such file, so the
        char cv[4096], cn[128]; const char *r = cvar_rows_ + 9; snprintf(fn, sizeof fn, "rom:%s", cvar_file);   // file served holds the balanced set alone,
        snprintf(cn, sizeof cn, "\"%.*s\": ", (int)strcspn(r, " "), r);                                                       // the first row among it
        CHECK(read_fs(fn, cv, sizeof cv) && cv[0] == '{' && strstr(cv, cn), "the profile's cvar file is served with its balanced set (%s)", cn);
        CHECK(read_fs("rom:/data/same", got, sizeof got) && !strcmp(got, "overlay"), "the overlay folder still answers behind it");
        // the game's file there but not readable (here a folder of its name): nothing served, so the game never gets the set without the file's own entries
        char nofile[1200], cvdir[1400]; snprintf(nofile, sizeof nofile, "%s/rom-cvar-folder", root); mkdir(nofile, 0755); snprintf(cvdir, sizeof cvdir, "%s%s", nofile, cvar_file); mkdir(cvdir, 0755);
        g_nmnt = 0; unsetenv("DM_ROMFS_OVERLAY"); setenv("DM_ROMFS", nofile, 1); atomic_store(&g_cvar_once, 0); g_cvar_root[0] = 0;
        CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK && g_nmnt == 1 && !g_mnt[0].overlay[0] && !g_cvar_root[0], "a cvar file the host cannot read is not served (the game reads its own)");
    }
    g_nmnt = 0;
    unsetenv("DM_ROMFS_OVERLAY");
    {   // game files that are neither a folder nor a file (a stale path, a fifo) stop the rom mount with a FATAL line, in a child so the abort does not end this test
        char gone[1200], fifo[1200], out[1200]; snprintf(gone, sizeof gone, "%s/RomFS", root); snprintf(fifo, sizeof fifo, "%s/fifo", root); snprintf(out, sizeof out, "%s/fatal.txt", root);
        mkfifo(fifo, 0644);
        const char *paths[2] = {gone, fifo};
        for (int i = 0; i < 2; i++) {
            fflush(NULL); pid_t pid = fork();
            if (!pid) { freopen(out, "w", stderr); setenv("DM_ROMFS", paths[i], 1); h_fs_MountRom("rom", NULL, 0); _exit(0); }
            int st = 0; waitpid(pid, &st, 0);
            char line[512] = {0}; FILE *f = fopen(out, "r"); if (f) { fread(line, 1, sizeof line - 1, f); fclose(f); }
            CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT && strstr(line, "FATAL the game files") && strstr(line, paths[i]), "%s game files stop the rom mount", i ? "a fifo as the" : "missing");
        }
    }

    printf("RomFS image\n");   // written by hand in romfs_image.py's layout: /data/a = "hello", /data/b empty directory, /data/c = "xy"
    {   uint8_t img[32 + 7 + 5 * 24 + 7] = {0}; uint64_t hd[3] = {39, 5 * 24 + 7, 5};
        img_ent e[5] = {{1, 1, 0, 0, 0, 0}, {2, 3, 0, 4, 0, 0}, {32, 5, 4, 1, 1, 0}, {5, 0, 5, 1, 0, 0}, {37, 2, 6, 1, 1, 0}};
        memcpy(img, "DMROMFS1", 8); memcpy(img + 8, hd, sizeof hd); memcpy(img + 32, "helloxy", 7); memcpy(img + 39, e, sizeof e); memcpy(img + 39 + sizeof e, "dataabc", 7);
        char ip[1100]; snprintf(ip, sizeof ip, "%s/rom.img", root); FILE *f = fopen(ip, "wb"); fwrite(img, 1, sizeof img, f); fclose(f);
        setenv("DM_ROMFS", ip, 1); unsetenv("DM_ROMFS_OVERLAY"); CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK, "mount the image");
        {   // DM_FSLOG names a file read from the image by the path it was opened with (it printed "?"), and starts at the first open even when that is an image entry (upstream 17cd080f4)
            char lp[1100], line[256]; snprintf(lp, sizeof lp, "%s/fslog.tsv", root);
            if (g_fslog) fclose(g_fslog);
            g_fslog = NULL; g_fslog_ready = 0; setenv("DM_FSLOG", lp, 1);
            CHECK(read_fs("rom:/data/c", got, sizeof got) && read_fs("rom:/data/a", got, sizeof got) && read_fs("rom:\\data\\c", got, sizeof got), "three image reads with DM_FSLOG");
            if (g_fslog) fclose(g_fslog);
            g_fslog = NULL; unsetenv("DM_FSLOG");
            const char *want[] = {"\trom:/data/c\t0\t2\t", "\trom:/data/a\t0\t5\t", "\trom:\\data\\c\t0\t2\t"}; int lines = 0, ok = 1;
            FILE *lf = fopen(lp, "r");
            while (lf && fgets(line, sizeof line, lf)) { ok &= lines < 3 && strstr(line, want[lines]) != NULL; lines++; }
            if (lf) fclose(lf);
            CHECK(lf && lines == 3 && ok, "the log has the three reads, each under the path it was opened by (%d lines)", lines);
            for (int mi = 0; mi < MAX_MOUNT; mi++) if (g_imgpath[mi]) {   // later cases mount other images into the same slots
                for (uint64_t k = 0; k < g_mnt[mi].img->n; k++) free(g_imgpath[mi][k]);
                free(g_imgpath[mi]); g_imgpath[mi] = NULL;
            }
        }
        CHECK(read_fs("rom:/data/a", got, sizeof got) && !strcmp(got, "hello"), "reads a file"); CHECK(read_fs("rom:/data/../data/c", got, sizeof got) && !strcmp(got, "xy"), "reads the next file, through ..");
        uint64_t h; size_t n = 0; int64_t sz = 0; char b[16] = {0};
        CHECK(h_fs_OpenFile(&h, "rom:/data/a", MODE_READ) == RES_OK && h_fs_ReadFile(&n, h, 3, b, 10) == RES_OK && n == 2 && !memcmp(b, "lo", 2), "a read stops at the end of the file (got %zu)", n);
        CHECK(h_fs_GetFileSize(&sz, h) == RES_OK && sz == 5 && h_fs_GetFileOpenMode(h) == MODE_READ, "size 5, open for reading");
        // the overloads without a bytes-read output must read in full: a short read is a failure, with or without read options
        { const uint32_t opt = 0; memset(b, 0, sizeof b);
          CHECK(h_fs_ReadFileExact(h, 1, b, 4) == RES_OK && !memcmp(b, "ello", 4) && h_fs_ReadFileExactOpt(h, 0, b, 5, &opt) == RES_OK && !memcmp(b, "hello", 5), "full reads without a byte count succeed");
          CHECK(h_fs_ReadFileExact(h, 3, b, 10) != RES_OK && h_fs_ReadFileExactOpt(h, 3, b, 10, &opt) != RES_OK, "short reads without a byte count fail"); }
        h_fs_CloseFile(h);
        // entry 4: its index has low bits set, which Metroid Prime 4's file device masks off (handle & ~7) as it may of a Horizon pointer
        CHECK(h_fs_OpenFile(&h, "rom:/data/c", MODE_READ) == RES_OK && !(h & 15) && h_fs_ReadFile(&n, h & ~7ull, 0, b, 10) == RES_OK && n == 2 && !memcmp(b, "xy", 2), "entry 4 still reads after its handle's low bits are masked off (%#llx)", (unsigned long long)h);
        CHECK(h_fs_GetFileSize(&sz, h & ~7ull) == RES_OK && sz == 2, "and is 2 bytes"); h_fs_CloseFile(h & ~7ull);
        CHECK(read_fs("rom:\\data\\c", got, sizeof got) && !strcmp(got, "xy") && read_fs("rom:\\data\\..\\data\\a", got, sizeof got) && !strcmp(got, "hello"), "backslash paths, also through ..");
        CHECK(h_fs_OpenFile(&h, "rom:/data/x", MODE_READ) == RES_PATH_NOT_FOUND, "a missing file is not found");
        CHECK(h_fs_OpenFile(&h, "rom:/data/A", MODE_READ) == RES_PATH_NOT_FOUND, "names are case-sensitive");
        CHECK(h_fs_OpenFile(&h, "rom:/data/b", MODE_READ) == RES_PATH_NOT_FOUND, "a directory does not open as a file");
        CHECK(h_fs_OpenFile(&h, "rom:/data/a", MODE_WRITE) == RES_FAIL && h_fs_CreateFile("rom:/data/a", 1) == RES_PATH_EXISTS, "refuses writes; create answers \"exists\"");
        int32_t t = -1; CHECK(h_fs_GetEntryType(&t, "rom:/data/b") == RES_OK && t == ENT_DIR && h_fs_GetEntryType(&t, "rom:/data/c") == RES_OK && t == ENT_FILE, "entry types");
        DirectoryEntry de[4]; int64_t cnt = 0;
        CHECK(h_fs_OpenDirectory(&h, "rom:/data", DIRMODE_DIR | DIRMODE_FILE) == RES_OK && h_fs_DirCount(&cnt, h) == RES_OK && cnt == 3, "a directory of 3 entries (%lld)", (long long)cnt);
        CHECK(h_fs_ReadDirectory(&cnt, de, h, 4) == RES_OK && cnt == 3 && !strcmp(de[0].name, "a") && de[0].size == 5 && de[1].type == ENT_DIR && !strcmp(de[2].name, "c"), "lists a, b, c"); h_fs_CloseDirectory(h);
        CHECK(h_fs_OpenDirectory(&h, "rom:/", DIRMODE_FILE) == RES_OK && h_fs_ReadDirectory(&cnt, de, h, 4) == RES_OK && cnt == 0, "the file filter hides directories"); h_fs_CloseDirectory(h);
        CHECK(h_fs_OpenDirectory(&h, "rom:/data/b", DIRMODE_DIR | DIRMODE_FILE) == RES_OK && h_fs_DirCount(&cnt, h) == RES_OK && cnt == 0, "an empty directory"); h_fs_CloseDirectory(h);
        {   // image directory handle streams via cursor without a snapshot: batched filtered reads, zeroed padding, and DirCount leaves cursor untouched
            CHECK(h_fs_OpenDirectory(&h, "rom:/data", DIRMODE_FILE) == RES_OK && !((dirh_t *)h)->snap && ((dirh_t *)h)->img, "image directory opens with a cursor and no snapshot");
            memset(de, 0xaa, sizeof de);
            CHECK(h_fs_ReadDirectory(&cnt, de, h, 0) == RES_OK && cnt == 0, "a 0-entry read returns 0 and leaves the cursor at the start");
            CHECK(h_fs_ReadDirectory(&cnt, de, h, 1) == RES_OK && cnt == 1 && !strcmp(de[0].name, "a") && de[0].type == ENT_FILE && de[0].size == 5, "first filtered 1-entry batch returns a");
            int zero = 1; for (size_t i = 2; i < sizeof de[0].name; i++) zero &= !de[0].name[i];
            for (size_t i = 0; i < sizeof de[0].pad0; i++) zero &= !de[0].pad0[i];
            for (size_t i = 0; i < sizeof de[0].pad1; i++) zero &= !de[0].pad1[i];
            CHECK(zero, "DirectoryEntry padding and name tail are zeroed");
            CHECK(h_fs_DirCount(&cnt, h) == RES_OK && cnt == 2, "DirCount counts filtered files (2) mid-read");
            CHECK(h_fs_ReadDirectory(&cnt, de, h, 1) == RES_OK && cnt == 1 && !strcmp(de[0].name, "c") && de[0].type == ENT_FILE && de[0].size == 2, "second batch skips directory b and returns c (cursor untouched by DirCount)");
            CHECK(h_fs_ReadDirectory(&cnt, de, h, 1) == RES_OK && cnt == 0, "third batch reaches the end");
            h_fs_CloseDirectory(h);
            CHECK(h_fs_OpenDirectory(&h, "rom:/data", DIRMODE_DIR) == RES_OK && h_fs_DirCount(&cnt, h) == RES_OK && cnt == 1, "dir-only filter counts 1");
            CHECK(h_fs_ReadDirectory(&cnt, de, h, 1) == RES_OK && cnt == 1 && !strcmp(de[0].name, "b") && de[0].type == ENT_DIR && de[0].size == 0, "dir-only batch returns b with size 0");
            CHECK(h_fs_ReadDirectory(&cnt, de, h, 1) == RES_OK && cnt == 0, "dir-only second batch reaches the end");
            h_fs_CloseDirectory(h);
            CHECK(h_fs_OpenDirectory(&h, "rom:/data", 0) == RES_OK && h_fs_DirCount(&cnt, h) == RES_OK && cnt == 0 && h_fs_ReadDirectory(&cnt, de, h, 4) == RES_OK && cnt == 0, "mode 0 counts and lists nothing");
            h_fs_CloseDirectory(h);
        }
        g_nmnt = 0;
        char ov[1100], ovd[1200]; snprintf(ov, sizeof ov, "%s/imgov", root); snprintf(ovd, sizeof ovd, "%s/data", ov); mkdir(ov, 0755); mkdir(ovd, 0755);
        snprintf(fn, sizeof fn, "%s/a", ovd); put(fn, "mod"); snprintf(fn, sizeof fn, "%s/new", ovd); put(fn, "added");
        setenv("DM_ROMFS_OVERLAY", ov, 1); CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK, "mount the image with an overlay folder");
        CHECK(read_fs("rom:/data/a", got, sizeof got) && !strcmp(got, "mod"), "the overlay file wins over the image");
        CHECK(read_fs("rom:/data/c", got, sizeof got) && !strcmp(got, "xy") && read_fs("rom:/data/new", got, sizeof got) && !strcmp(got, "added"), "image files and overlay-only files both read");
        CHECK(h_fs_OpenDirectory(&h, "rom:/data", DIRMODE_DIR | DIRMODE_FILE) == RES_OK && h_fs_ReadDirectory(&cnt, de, h, 4) == RES_OK && cnt == 4, "the listing merges both, once each (%lld)", (long long)cnt);
        int seen = 0; for (int i = 0; i < cnt; i++) { if (!strcmp(de[i].name, "a")) seen += de[i].size == 3; if (!strcmp(de[i].name, "b")) seen += de[i].type == ENT_DIR; if (!strcmp(de[i].name, "c")) seen += de[i].size == 2; if (!strcmp(de[i].name, "new")) seen += de[i].size == 5; }
        CHECK(seen == 4, "with the right types and sizes"); h_fs_CloseDirectory(h);
        CHECK(read_fs("rom:\\data\\a", got, sizeof got) && !strcmp(got, "mod") && read_fs("rom:\\data\\c", got, sizeof got) && !strcmp(got, "xy"), "backslash paths reach the overlay folder and the image");
        h = 0; cnt = -1; CHECK(h_fs_OpenDirectory(&h, "rom:\\data", DIRMODE_DIR | DIRMODE_FILE) == RES_OK && h_fs_DirCount(&cnt, h) == RES_OK && cnt == 4, "and list the merged directory (%lld)", (long long)cnt); h_fs_CloseDirectory(h);
        unsetenv("DM_ROMFS_OVERLAY"); g_nmnt = 0;
        snprintf(fn, sizeof fn, "%s/2.img", root); CHECK(!link(ip, fn), "stage a DLC image"); setenv("DM_AOC_DIR", root, 1);
        size_t cache = 0;
        CHECK(h_fs_QueryAocCache(&cache, 2) == RES_OK && cache == 176, "DLC image reports Horizon table size (176, got %zu)", cache);
        CHECK(h_fs_MountAoc("aoc", 2, NULL, 0) == RES_OK && read_fs("aoc:/data/a", got, sizeof got) && !strcmp(got, "hello"), "DLC mounts and reads directly from its image");
        {   // one mount name for each add-on in turn, unmounted in between (Pokémon Friends' AocVersionCheker: "AVCtitle")
            memcpy(img + 32, "HELLO", 5); snprintf(fn, sizeof fn, "%s/3.img", root); f = fopen(fn, "wb"); fwrite(img, 1, sizeof img, f); fclose(f); memcpy(img + 32, "hello", 5);
            int before = g_nmnt;
            CHECK(h_fs_MountAoc("AVC", 2, NULL, 0) == RES_OK && read_fs("AVC:/data/a", got, sizeof got) && !strcmp(got, "hello"), "the first add-on under a name");
            h_fs_Unmount("AVC"); CHECK(!h_fs_IsMounted("AVC"), "Unmount releases an add-on's name");
            CHECK(!h_fs_IsMounted("") && !read_fs(":/data/a", got, sizeof got), "a released entry answers to no name, the empty one included");
            CHECK(h_fs_MountAoc("AVC", 3, NULL, 0) == RES_OK && read_fs("AVC:/data/a", got, sizeof got) && !strcmp(got, "HELLO"), "the next add-on under that name shows its own files (got %s)", got);
            h_fs_Unmount("AVC");
            CHECK(h_fs_MountAoc("AVC", 2, NULL, 0) == RES_OK && read_fs("AVC:/data/a", got, sizeof got) && !strcmp(got, "hello") && g_nmnt == before + 2,
                  "the first add-on again takes its entry back (%d entries for two add-ons)", g_nmnt - before);
            CHECK(h_fs_MountAoc("AVC", 3, NULL, 0) == RES_OK && read_fs("AVC:/data/a", got, sizeof got) && !strcmp(got, "hello"), "a name still in use keeps its target, as before");
            CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK, "mount the RomFS"); h_fs_Unmount("rom");
            CHECK(h_fs_IsMounted("rom") && read_fs("rom:/data/c", got, sizeof got) && !strcmp(got, "xy"), "Unmount leaves the RomFS mounted, as every mount but an add-on's");
        }
        unsetenv("DM_AOC_DIR"); g_nmnt = 0;
        {   // a file written as read from a damaged NSP (nx_extract --allow-damaged) still reads, and the mount counts it and the first open names it once
            romfs_img *clean = img_open(ip); CHECK(clean && !clean->damaged, "a clean image has no damaged files"); romfs_image_close(clean);
            e[2].flags = IMG_ENT_DAMAGED; memcpy(img + 39, e, sizeof e);
            f = fopen(ip, "wb"); fwrite(img, 1, sizeof img, f); fclose(f);
            CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK && g_mnt[0].img && g_mnt[0].img->damaged == 1, "a damaged file mounts, and is counted");
            CHECK(g_mnt[0].img->e[2].flags == IMG_ENT_DAMAGED, "not named before its first open");
            CHECK(read_fs("rom:/data/c", got, sizeof got) && !strcmp(got, "xy") && g_mnt[0].img->e[4].flags == 0, "opening a clean file names nothing");
            CHECK(read_fs("rom:/data/a", got, sizeof got) && !strcmp(got, "hello") && g_mnt[0].img->e[2].flags == (IMG_ENT_DAMAGED | IMG_ENT_REPORTED), "the damaged file reads as written, and is named");
            CHECK(read_fs("rom:/data/a", got, sizeof got) && !strcmp(got, "hello"), "and reads again");
            {   // its 10th open is counted without naming a retry: a file that failed only the hash check may be one the game streams and reopens by design
                char lp[1100], log[4096]; snprintf(lp, sizeof lp, "%s/hash.log", root); int s = err_to(lp);
                for (int i = 0; i < 8; i++) read_fs("rom:/data/a", got, sizeof got);
                err_back(s, lp, log, sizeof log);
                CHECK(strstr(log, "rom:/data/a, a file that failed the NCA's hash check, opened 10 times") && !strstr(log, "asks again") && !strstr(log, "[RED]"), "its 10th open is counted, plainly: %s", log);
            }
            g_nmnt = 0;
            e[2].flags = 2; memcpy(img + 39, e, sizeof e); f = fopen(ip, "wb"); fwrite(img, 1, sizeof img, f); fclose(f);
            CHECK(!img_open(ip), "an unknown flag on a file is refused");
            e[2].flags = 0; e[1].flags = IMG_ENT_DAMAGED; memcpy(img + 39, e, sizeof e); f = fopen(ip, "wb"); fwrite(img, 1, sizeof img, f); fclose(f);
            CHECK(!img_open(ip), "a damaged flag on a directory is refused");
            e[1].flags = 0; memcpy(img + 39, e, sizeof e);
        }
        f = fopen(ip, "wb"); fwrite(img, 1, 39 + 50, f); fclose(f);   // cut off inside the index, as a copy stopped partway
        CHECK(!img_open(ip), "a cut-off image is refused");
    }
    printf("RomFS image: .zs files whose bytes are no zstd stream\n");   // an image with no flags, as --allow-damaged packs a NUP's damaged files: the host reads each .zs file's head at its first open
    {   // root files, sorted by name: bad.zs (zeros, as Ocarina of Time's three textures), empty.zs, ok.zs (a zstd frame), short.zs (2 bytes), skip.ZS (a skippable frame), z.bin (zeros)
        static const char *names[] = {"bad.zs", "empty.zs", "ok.zs", "short.zs", "skip.ZS", "z.bin"};
        static const uint8_t data[] = {0, 0, 0, 0, 1, 2,   0x28, 0xb5, 0x2f, 0xfd, 9,   0x28, 0xb5,   0x5a, 0x2a, 0x4d, 0x18, 0,   0, 0, 0, 0};
        const uint64_t off[] = {0, 6, 6, 11, 13, 18}, size[] = {6, 0, 5, 2, 5, 4}; enum { N = 6 };
        char pool[64]; uint32_t pn = 0; img_ent e[N + 1] = {{1, N, 0, 0, 0, 0}};
        for (int i = 0; i < N; i++) { size_t l = strlen(names[i]); memcpy(pool + pn, names[i], l); e[i + 1] = (img_ent){32 + off[i], size[i], pn, (uint16_t)l, 1, 0}; pn += (uint32_t)l; }
        uint8_t img[32 + sizeof data + sizeof e + sizeof pool]; uint64_t hd[3] = {32 + sizeof data, sizeof e + pn, N + 1};
        memcpy(img, "DMROMFS1", 8); memcpy(img + 8, hd, sizeof hd); memcpy(img + 32, data, sizeof data); memcpy(img + 32 + sizeof data, e, sizeof e); memcpy(img + 32 + sizeof data + sizeof e, pool, pn);
        char ip[1100]; snprintf(ip, sizeof ip, "%s/zs.img", root); FILE *f = fopen(ip, "wb"); fwrite(img, 1, 32 + sizeof data + sizeof e + pn, f); fclose(f);
        g_nmnt = 0; setenv("DM_ROMFS", ip, 1); unsetenv("DM_ROMFS_OVERLAY");
        CHECK(h_fs_MountRom("rom", NULL, 0) == RES_OK && g_mnt[0].img && !g_mnt[0].img->damaged, "the image mounts, with no file flagged in it");
        const img_ent *x = g_mnt[0].img->e;
        CHECK(x[1].flags == 0 && x[3].flags == 0, "no head is read before a file's first open");
        CHECK(read_fs("rom:/ok.zs", got, sizeof got) && x[3].flags == IMG_ENT_HEAD_READ, "a .zs file that starts with a zstd frame is read once and kept as good");
        CHECK(read_fs("rom:/skip.ZS", got, sizeof got) && x[5].flags == IMG_ENT_HEAD_READ, "a skippable frame is a zstd stream too, the suffix in any case");
        CHECK(read_fs("rom:/z.bin", got, sizeof got) && x[6].flags == 0, "a name that promises no format is not read");
        CHECK(read_fs("rom:/empty.zs", got, sizeof got) && x[2].flags == 0, "an empty .zs file is left out, as the NSP script leaves it out");
        CHECK(read_fs("rom:/short.zs", got, sizeof got) && x[4].flags == (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD | IMG_ENT_REPORTED), "a .zs file shorter than a frame's magic is named");
        CHECK(read_fs("rom:/bad.zs", got, sizeof got) && x[1].flags == (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD | IMG_ENT_REPORTED), "a .zs file beginning with zeros is named at its first open");
        uint64_t h; size_t n = 0; char b[8] = {1};
        CHECK(h_fs_OpenFile(&h, "rom:/bad.zs", MODE_READ) == RES_OK && h_fs_ReadFile(&n, h, 0, b, 8) == RES_OK && n == 6 && !b[0] && b[4] == 1, "and is still served as it is");
        h_fs_CloseFile(h);
        char lp[1100], log[4096]; snprintf(lp, sizeof lp, "%s/zs.log", root); int s = err_to(lp);
        for (int i = 0; i < 98; i++) read_fs("rom:/bad.zs", got, sizeof got);
        err_back(s, lp, log, sizeof log);
        CHECK(strstr(log, "[RED] fs rom:/bad.zs, a damaged file, opened 10 times: the game asks again for a file it cannot read") && strstr(log, "opened 100 times: the game asks again"),
              "a bad head's count names the retry: %s", log);
        uint64_t opens = 0; for (int i = 0; i < g_nbad_opens; i++) if (g_bad_opens[i].m == g_mnt[0].img && g_bad_opens[i].k == 1) opens = g_bad_opens[i].opens;
        CHECK(opens == 100, "its opens are counted (100, got %llu), the logged ones at 10 and 100", (unsigned long long)opens);
        g_nmnt = 0;
    }
    snprintf(save, sizeof save, "%s/save", root); snprintf(work, sizeof work, "%s.work", save);
    mkdir(save, 0755); snprintf(p, sizeof p, "%s/a", save); put(p, "old");
    setenv("DM_SAVE", save, 1); setenv("DM_TEST_FS_FAIL", "write:5:28", 1);   // the 5th save write fails, errno 28 = ENOSPC
    CHECK(h_fs_MountSave("save", NULL) == RES_OK, "mount the save");

    // Save write count: (1)=1st (2)=2nd (3)=3rd (4)=4th/5th/6th/7th (5)=8th
    printf("① pwrite returns 0\n");
    g_mode = 1; g_calls = 0;
    CHECK(write_save("save:/a", "xyz") == RES_FAIL, "WriteFile returns failure 0x2A2");
    CHECK(g_calls == 1, "pwrite called only once (actually %d times; it used to retry forever)", g_calls);

    printf("② pwrite writes in pieces\n");
    g_mode = 2; g_calls = 0;
    CHECK(write_save("save:/a", "abcdefg") == RES_OK, "WriteFile succeeds");
    CHECK(g_calls == 2, "pwrite called twice (3 bytes + 4 bytes; actually %d)", g_calls);
    snprintf(p, sizeof p, "%s/a", work); CHECK(same(p, "abcdefg"), "the work directory holds the complete abcdefg");
    g_mode = 0;

    printf("③ transaction\n");
    CHECK(h_fs_Commit("save") == RES_FAIL && g_nfail == 1 && g_lasterr == ENOSPC, "the Commit of the transaction holding ①② is refused, front end notified once errno=ENOSPC (actually %d times errno=%d)", g_nfail, g_lasterr);
    snprintf(p, sizeof p, "%s/a", work); CHECK(same(p, "old"), "work directory discarded, back to the committed version old");
    CHECK(write_save("save:/a", "new") == RES_OK, "next transaction: write new");
    snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "old"), "before Commit the committed directory is still old");
    CHECK(h_fs_Commit("save") == RES_OK, "Commit");
    CHECK(same(p, "new"), "after Commit the committed directory is new");
    snprintf(p, sizeof p, "%s.new", save); CHECK(access(p, F_OK) != 0, "the swapped-out old version is deleted (no .new left)");

    printf("④ DM_TEST_FS_FAIL=write:5:28\n");
    CHECK(write_save("save:/b", "4") == RES_PATH_NOT_FOUND, "(b does not exist: open fails, not counted as a write)");
    h_fs_CreateFile("save:/b", 0);
    CHECK(write_save("save:/b", "4") == RES_OK, "4th write succeeds");
    errno = 0; CHECK(write_save("save:/b", "5") == RES_FAIL && errno == 28, "5th write fails errno=28 (actually errno=%d)", errno);
    CHECK(write_save("save:/b", "6") == RES_OK, "6th write succeeds");
    CHECK(h_fs_Commit("save") == RES_FAIL && g_nfail == 2 && g_lasterr == 28, "that transaction's Commit is refused, front end notified errno=28 (%d times in total)", g_nfail);
    snprintf(p, sizeof p, "%s/b", save); CHECK(access(p, F_OK) != 0, "committed directory unchanged (no b)");
    snprintf(p, sizeof p, "%s/b", work); CHECK(access(p, F_OK) != 0, "work directory discarded (no b)");
    snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "new"), "committed directory a is still new");
    h_fs_CreateFile("save:/b", 0);
    CHECK(write_save("save:/b", "7") == RES_OK && h_fs_Commit("save") == RES_OK, "next transaction: write b=7, Commit succeeds");
    snprintf(p, sizeof p, "%s/b", save); CHECK(same(p, "7"), "final committed b = 7 (the next transaction's content)");
    CHECK(g_nfail == 2, "a successful transaction sends no notification (still %d times in total)", g_nfail);

    printf("⑤ remounting discards uncommitted content\n");
    CHECK(write_save("save:/a", "v9") == RES_OK, "write a=v9 without committing");
    g_nmnt = 0;                                                        // simulate a process restart: clear the mount table
    CHECK(h_fs_MountSave("save", NULL) == RES_OK, "remount");
    snprintf(p, sizeof p, "%s/a", work); CHECK(same(p, "new"), "work directory a is back to the committed version new");
    snprintf(p, sizeof p, "%s/b", work); CHECK(same(p, "7"), "work directory b = the committed 7");

    printf("⑥ failed writes are handled without exiting (DM_TEST_FS_FAILAT)\n");
    unsetenv("DM_TEST_FS_FAIL");
    // 6a Recloning after a refused commit fails: do not exit, the work directory is untouched and the committed version unchanged; the next commit is refused again and the reclone succeeds; the transaction after that commits normally
    setenv("DM_TEST_FS_FAILAT", "reclone:1", 1);
    CHECK(write_save("save:/a", "bad") == RES_OK, "write a=bad");
    save_poison(ENOSPC); int nf0 = g_nfail;   // a save write of this transaction failed
    CHECK(h_fs_Commit("save") == RES_FAIL && g_nfail == nf0 + 1, "this transaction is refused (injected reclone failure), the process is still alive, front end notified once");
    snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "new"), "committed directory a is still new");
    snprintf(p, sizeof p, "%s/a", work); CHECK(same(p, "bad"), "work directory not deleted (a is still bad)");
    CHECK(h_fs_Commit("save") == RES_FAIL && g_nfail == nf0 + 2, "still tainted: the next commit is refused too");
    snprintf(p, sizeof p, "%s/a", work); CHECK(same(p, "new"), "this time the reclone works: work directory a is back to new");
    snprintf(p, sizeof p, "%s.re", work); CHECK(access(p, F_OK) != 0, "no .re left");
    CHECK(write_save("save:/a", "good") == RES_OK && h_fs_Commit("save") == RES_OK, "next transaction writes a=good, commit succeeds");
    snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "good"), "committed a = good");
    // 6b Writing the guest name after a rename fails and the rollback fails too: do not exit; the file is in a transactional save, so this transaction's commit is refused and the committed version is unchanged; after recloning everything works
    setenv("DM_TEST_FS_FAILAT", "guestname:1,renameback:1", 1);
    h_fs_CreateFile("save:/c", 0); CHECK(write_save("save:/c", "c") == RES_OK, "write c");
    CHECK(h_fs_RenameFile("save:/c", "save:/d") != RES_OK, "rename c → d returns failure (both steps injected to fail), the process is still alive");
    nf0 = g_nfail; CHECK(h_fs_Commit("save") == RES_FAIL && g_nfail == nf0 + 1, "this transaction's commit is refused");
    snprintf(p, sizeof p, "%s/c", save); CHECK(access(p, F_OK) != 0, "committed directory has no c");
    snprintf(p, sizeof p, "%s/d", save); CHECK(access(p, F_OK) != 0, "committed directory has no d");
    snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "good"), "committed a is still good");
    CHECK(write_save("save:/a", "ok2") == RES_OK && h_fs_Commit("save") == RES_OK, "the next transaction commits as usual");
    // 6c Cloning the work directory at mount fails: do not exit; mount the committed directory read-only instead. Reads work, writes fail, commits are no-ops, the committed version is unchanged, and the front end is notified once; the next normal mount works as before
    setenv("DM_TEST_FS_FAILAT", "mountclone:1", 1); g_nmnt = 0; nf0 = g_nfail;
    snprintf(p, sizeof p, "rm -rf '%s'", work); system(p);
    CHECK(h_fs_MountSave("save", NULL) == RES_OK && g_nfail == nf0 + 1, "mount returns success, front end notified once (actually %d times)", g_nfail - nf0);
    CHECK(read_fs("save:/a", got, sizeof got) && !strcmp(got, "ok2"), "the read-only mount reads the committed a=ok2 (read %s)", got);
    CHECK(write_save("save:/a", "zzz") != RES_OK, "writes fail");
    CHECK(h_fs_Commit("save") == RES_OK, "commit is a no-op");
    snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "ok2"), "committed a is still ok2");
    unsetenv("DM_TEST_FS_FAILAT"); g_nmnt = 0;
    CHECK(h_fs_MountSave("save", NULL) == RES_OK && write_save("save:/a", "ok3") == RES_OK && h_fs_Commit("save") == RES_OK, "remount without injection: transactional as usual, writing a=ok3 and committing succeed");
    snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "ok3"), "committed a = ok3");

    printf("⑦ backslash paths on a save\n");
    {   uint64_t h; DirectoryEntry de[4]; int64_t cnt = 0; int32_t t = -1;
        CHECK(h_fs_CreateDirectory("save:\\dir") == RES_OK && h_fs_CreateFile("save:\\dir\\f", 0) == RES_OK && write_save("save:\\dir\\f", "bs") == RES_OK, "create and write save:\\dir\\f");
        CHECK(read_fs("save:/dir/f", got, sizeof got) && !strcmp(got, "bs"), "it is save:/dir/f");
        CHECK(h_fs_RenameFile("save:\\dir\\f", "save:\\dir\\g") == RES_OK && h_fs_GetEntryType(&t, "save:/dir/g") == RES_OK && t == ENT_FILE, "rename by backslash path");
        h = 0; CHECK(h_fs_OpenDirectory(&h, "save:\\dir", DIRMODE_FILE) == RES_OK && h_fs_ReadDirectory(&cnt, de, h, 4) == RES_OK && cnt == 1 && !strcmp(de[0].name, "g"), "the directory lists g, not a name with backslashes (%s)", cnt ? de[0].name : "-"); h_fs_CloseDirectory(h);
    }

    printf("⑦b a rename between two mounts is refused before either is touched, as Horizon refuses it (ResultRenameToOtherFileSystem)\n");
    {   char rod[1100], tmpd[1100], q[1200]; int32_t t = -1;
        snprintf(rod, sizeof rod, "%s/rodir", root); mkdir(rod, 0755); snprintf(tmpd, sizeof tmpd, "%s/tmpst", root); mkdir(tmpd, 0755);
        CHECK(mount("rodir", rod, 1) == RES_OK && mount("tmpst", tmpd, 0) == RES_OK && mount_ex("dsave", save, 0, 1) == RES_OK && g_mnt[g_nmnt - 1].txn_root == g_mnt[0].txn_root,
              "mount a read-only folder, a writable one and a second name for the save (one transaction)");
        CHECK(h_fs_RenameFile("save:/dir/g", "rodir:/g") == RES_RENAME_OTHER_FS && h_fs_GetEntryType(&t, "save:/dir/g") == RES_OK, "a file into the read-only mount is refused, and stays");
        snprintf(q, sizeof q, "%s/g", rod); CHECK(access(q, F_OK) != 0, "nothing is written into the read-only folder");
        CHECK(h_fs_RenameDir("save:/dir", "tmpst:/dir") == RES_RENAME_OTHER_FS && h_fs_GetEntryType(&t, "save:/dir") == RES_OK && h_fs_GetEntryType(&t, "tmpst:/dir") != RES_OK,
              "a directory into another writable mount is refused, and stays");
        CHECK(h_fs_RenameFile("dsave:/dir/g", "save:/dir/h") == RES_RENAME_OTHER_FS && h_fs_GetEntryType(&t, "dsave:/dir/g") == RES_OK && h_fs_GetEntryType(&t, "save:/dir/h") != RES_OK,
              "between two names of one save too: two mounts on Horizon");
        CHECK(h_fs_RenameFile("dsave:/dir/g", "dsave:/dir/h") == RES_OK && h_fs_GetEntryType(&t, "save:/dir/h") == RES_OK, "on one mount the rename is made");
        CHECK(h_fs_CreateFile("tmpst:/a", 0) == RES_OK && h_fs_RenameFile("tmpst:/a", "tmpst:/b") == RES_OK && h_fs_GetEntryType(&t, "tmpst:/b") == RES_OK, "and on a plain writable mount");
    }

    printf("⑧ a save folder that cannot clone, and symlinks in recursive deletes\n");
    {   g_nmnt = 0; g_clone_enotsup = 1; int nf1 = g_nfail;
        CHECK(h_fs_MountSave("save", NULL) == RES_OK && g_mnt[0].ro && g_nfail == nf1 + 1, "clonefile ENOTSUP: the committed save mounts read-only and the front end is told once");
        CHECK(read_fs("save:/a", got, sizeof got) && !strcmp(got, "ok3"), "the committed save still reads (a = %s)", got);
        CHECK(write_save("save:/a", "lost") != RES_OK, "a write is refused");
        {   // Repeated writes to a read-only mount keep failing, while their log lines are capped at 8 + 1 suppression notice
            char logp[1200], line[1024]; snprintf(logp, sizeof logp, "%s/ro_log.txt", root);
            int saved_err = dup(STDERR_FILENO), logfd = open(logp, O_CREAT | O_TRUNC | O_WRONLY, 0644);
            int all_fail = 1, nlines = 0, nsup = 0;
            atomic_store(&g_ro_write_logs, 0);
            fflush(stderr); dup2(logfd, STDERR_FILENO); close(logfd);
            for (int k = 0; k < 20; k++) if (write_save("save:/a", "lost") != RES_FAIL) all_fail = 0;
            fflush(stderr); dup2(saved_err, STDERR_FILENO); close(saved_err);
            FILE *lf = fopen(logp, "r");
            while (lf && fgets(line, sizeof line, lf)) {
                if (strstr(line, "fs write to a read-only mount:")) nlines++;
                if (strstr(line, "(suppressing further messages)")) nsup++;
            }
            if (lf) fclose(lf);
            CHECK(all_fail && nlines == 9 && nsup == 1, "20 read-only writes all fail and emit 8 lines + 1 suppression notice (got %d lines, %d notice)", nlines, nsup);
        }
        snprintf(p, sizeof p, "%s/a", save); CHECK(same(p, "ok3"), "committed a is still ok3");
        g_clone_enotsup = 0; g_nmnt = 0;
        CHECK(h_fs_MountSave("save", NULL) == RES_OK && !g_mnt[0].ro, "with cloning back, the save mounts writable");
        char victim[1100], vf[1200], lnk[1200];
        snprintf(victim, sizeof victim, "%s/victim", root); mkdir(victim, 0755); snprintf(vf, sizeof vf, "%s/keep", victim); put(vf, "keep");
        CHECK(h_fs_CreateDirectory("save:/d") == RES_OK, "create save:/d");
        snprintf(lnk, sizeof lnk, "%s/d/lnk", work); CHECK(symlink(victim, lnk) == 0, "a symlink to a directory outside the save inside save:/d");
        CHECK(h_fs_DeleteDirRec("save:/d") == RES_OK && access(lnk, F_OK) && same(vf, "keep"), "DeleteDirectoryRecursively removes the symlink, not its target's files");
        CHECK(h_fs_CreateDirectory("save:/d") == RES_OK && symlink(victim, lnk) == 0, "the same again in a new save:/d");
        CHECK(h_fs_CleanDirRec("save:/d") == RES_OK && access(lnk, F_OK) && same(vf, "keep"), "CleanDirectoryRecursively removes the symlink, not its target's files");
        snprintf(lnk, sizeof lnk, "%s/lnk2", root); symlink(victim, lnk); errno = 0;
        CHECK(rm_tree(lnk) == -1 && errno == ENOTDIR && same(vf, "keep"), "rm_tree of a symlink to a directory refuses it (ENOTDIR) and leaves the target alone");
    }

    {   // Unmount follows who holds the mount: the host's table is permanent, the SDK's entry is released in the SDK, so the name can be mounted again
        CHECK(h_fs_IsMounted("save"), "the host holds save");
        h_fs_Unmount("cache"); CHECK(1, "Unmount with no SDK in the process is a no-op");
        t_guest_sym = sdk_sym; g_sdk_cache_mounted = 1;
        h_fs_Unmount("save");
        CHECK(!g_sdk_asked && !g_sdk_unmounts && h_fs_IsMounted("save"), "a host mount stays and the SDK is not asked");
        h_fs_Unmount("nowhere");
        CHECK(g_sdk_asked == 1 && !g_sdk_unmounts, "a name in neither table is a no-op (the SDK's Unmount would abort on it)");
        h_fs_Unmount(NULL);
        CHECK(g_sdk_asked == 1 && !g_sdk_unmounts, "a null name reaches no SDK call");
        h_fs_Unmount("cache");
        CHECK(g_sdk_unmounts == 1 && !g_sdk_cache_mounted, "an SDK-owned mount is released in the SDK");
        h_fs_Unmount("cache");
        CHECK(g_sdk_unmounts == 1, "unmounting it again does not reach the SDK's Unmount");
        g_sdk_cache_mounted = 1; g_sdk_no_is_mounted = 1; h_fs_Unmount("cache");
        CHECK(g_sdk_unmounts == 1 && g_sdk_cache_mounted, "an SDK without an IsMounted symbol: no blind Unmount");
        t_guest_sym = NULL;
        // Because Unmount leaves host save mounts in g_mnt[], a game that mounts, unmounts, and remounts
        // the same save name (e.g. Persona 5 Royal's savedata0:) must get RES_OK, while a different backing dir is refused.
        CHECK(h_fs_MountSave("save", NULL) == RES_OK && read_fs("save:/a", got, sizeof got) && !strcmp(got, "ok3"),
              "remounting the same save name after Unmount succeeds and keeps reading the save");
        CHECK(h_fs_MountSaveRO("save", DM_GAME_PROGRAM_ID, NULL) == RES_OK && read_fs("save:/a", got, sizeof got) && !strcmp(got, "ok3"),
              "read-only remount of the same save name after Unmount succeeds");
        char other_dir[1100]; snprintf(other_dir, sizeof other_dir, "%s/other_mount", root); mkdir(other_dir, 0755);
        CHECK(mount_ex("save", other_dir, 0, 1) == RES_MOUNT_NAME_EXISTS,
              "mounting a different backing directory under an active mount name returns RES_MOUNT_NAME_EXISTS");
    }

    printf("⑨ saves named by a host before backslash paths\n");
    {   char old[1100], q[1300], r[1300]; struct stat ost; uint64_t h = 0; DirectoryEntry de[32]; int64_t cnt = 0;
        snprintf(old, sizeof old, "%s/oldsave", root); mkdir(old, 0755);
        setenv("DM_SAVE", old, 1);
#define OLD(rel) (snprintf(q, sizeof q, "%s/%s", old, rel), q)
        put(OLD("\\savedata0.bin"), "one");                               // save:\savedata0.bin
        put(OLD("\\sub\\deep.bin"), "deep");                              // save:\sub\deep.bin: one file in the root, its folder never made
        mkdir(OLD("\\dir"), 0755); put(OLD("\\dir/in"), "in");            // save:\dir then save:\dir/in: a folder, as the old host made it
        put(OLD("\\dir\\f"), "f");                                        // save:\dir\f: beside that folder, not in it
        mkdir(OLD("plain"), 0755); put(OLD("plain/\\x"), "x");            // deeper in an ordinary folder
        put(OLD("both.bin"), "new"); put(OLD("\\both.bin"), "old");       // the game wrote a new save under today's host: that one stays what it reads
        mkdir(OLD("m"), 0755); put(OLD("m/b"), "mb"); put(OLD("m/same"), "newer");
        mkdir(OLD("\\m"), 0755); put(OLD("\\m/a"), "ma"); put(OLD("\\m/same"), "older");   // a folder with both names: merged, a taken name kept
        put(OLD("foo"), "small"); put(OLD("\\Foo"), "big");               // differs only in case, which Horizon's paths tell apart
        put(OLD("\\..\\up"), "up");                                       // would leave the save
        put(OLD("keep"), "kept");
        g_nmnt = 0;
        CHECK(h_fs_MountSave("save", NULL) == RES_OK && !g_mnt[0].ro, "the save mounts");
        CHECK(read_fs("save:\\savedata0.bin", got, sizeof got) && !strcmp(got, "one") && read_fs("save:/savedata0.bin", got, sizeof got) && !strcmp(got, "one"), "save:\\savedata0.bin finds the old file");
        CHECK(same(OLD("savedata0.bin"), "one") && lstat(OLD("\\savedata0.bin"), &ost), "the committed save has the new name and not the old");
        CHECK(read_fs("save:\\sub\\deep.bin", got, sizeof got) && !strcmp(got, "deep"), "a file with its folder in its name gets the folder");
        CHECK(read_fs("save:/dir/in", got, sizeof got) && !strcmp(got, "in") && read_fs("save:/dir/f", got, sizeof got) && !strcmp(got, "f") && lstat(OLD("\\dir"), &ost), "a folder and a file that named it become one folder");
        CHECK(read_fs("save:/plain/x", got, sizeof got) && !strcmp(got, "x"), "a name deeper in the save");
        CHECK(read_fs("save:/both.bin", got, sizeof got) && !strcmp(got, "new") && same(OLD("\\both.bin"), "old"), "a taken name is not overwritten, and the old file stays");
        CHECK(read_fs("save:/m/a", got, sizeof got) && !strcmp(got, "ma") && read_fs("save:/m/b", got, sizeof got) && !strcmp(got, "mb") && read_fs("save:/m/same", got, sizeof got) && !strcmp(got, "newer") && same(OLD("\\m/same"), "older"), "folders merge, and a taken name in them stays too");
        CHECK(read_fs("save:/Foo", got, sizeof got) && !strcmp(got, "big") && read_fs("save:/foo", got, sizeof got) && !strcmp(got, "small"), "names that differ in case stay two files");
        snprintf(r, sizeof r, "%s/up", root); CHECK(same(OLD("\\..\\up"), "up") && lstat(r, &ost), "a name with .. stays where it is");
        CHECK(read_fs("save:/keep", got, sizeof got) && !strcmp(got, "kept"), "an ordinary name is untouched");
        CHECK(h_fs_OpenDirectory(&h, "save:/", DIRMODE_FILE) == RES_OK && h_fs_ReadDirectory(&cnt, de, h, 32) == RES_OK, "the root lists");
        int foo = 0, Foo = 0; for (int64_t i = 0; i < cnt; i++) { foo += !strcmp(de[i].name, "foo"); Foo += !strcmp(de[i].name, "Foo"); }
        CHECK(foo == 1 && Foo == 1, "the listing shows foo and Foo");
        CHECK(h_fs_DeleteFile("save:/savedata0.bin") == RES_OK && h_fs_Commit("save") == RES_OK, "the game erases the moved file and commits");
        g_nmnt = 0;
        CHECK(h_fs_MountSave("save", NULL) == RES_OK && h_fs_OpenFile(&h, "save:/savedata0.bin", MODE_READ) != RES_OK, "an erased file stays erased at the next mount");
        CHECK(read_fs("save:/both.bin", got, sizeof got) && !strcmp(got, "new") && read_fs("save:/m/a", got, sizeof got) && !strcmp(got, "ma"), "a second mount changes nothing else");
#undef OLD
        g_nmnt = 0;
    }

    printf("⑩ stale writable handles refused after rollback (upstream 9a4a3c5f8)\n");
    {   char s1[1100], s2[1100], f1[1200], f2[1200];
        snprintf(s1, sizeof s1, "%s/stale1", root); snprintf(s2, sizeof s2, "%s/stale2", root);
        mkdir(s1, 0755); mkdir(s2, 0755);
        unsetenv("DM_TEST_FS_FAIL"); unsetenv("DM_TEST_FS_FAILAT");
        setenv("DM_SAVE", s1, 1); g_nmnt = 0;
        CHECK(h_fs_MountSave("save", NULL) == RES_OK && mount_ex("save2", s2, 0, 1) == RES_OK, "mount two independent transactional saves");
        CHECK(h_fs_CreateFile("save:/stale", 0) == RES_OK && write_save("save:/stale", "orig") == RES_OK && h_fs_Commit("save") == RES_OK, "commit original bytes to save:/stale");
        CHECK(h_fs_CreateFile("save2:/peer", 0) == RES_OK && write_save("save2:/peer", "peer0") == RES_OK && h_fs_Commit("save2") == RES_OK, "commit original bytes to save2:/peer");
        uint64_t h = 0, h2 = 0, h_new = 0;
        CHECK(h_fs_OpenFile(&h, "save:/stale", MODE_WRITE) == RES_OK, "open writable handle on save:/stale");
        CHECK(h_fs_OpenFile(&h2, "save2:/peer", MODE_WRITE) == RES_OK, "open writable handle on unaffected save2:/peer");
        g_mode = 1; g_calls = 0;
        CHECK(h_fs_WriteFile(h, 0, "bad", 3, NULL) == RES_FAIL, "injected zero-byte write fails and taints save");
        g_mode = 0;
        CHECK(h_fs_Commit("save") == RES_FAIL, "commit rolls back save while handle h remains open");
        snprintf(f1, sizeof f1, "%s/stale", s1); snprintf(f2, sizeof f2, "%s/peer", s2);
        CHECK(same(f1, "orig"), "committed save:/stale remains orig after rollback");
        CHECK(h_fs_WriteFile(h, 0, "after", 5, NULL) == RES_FAIL, "WriteFile refuses the stale handle after rollback");
        CHECK(h_fs_SetFileSize(h, 1) == RES_FAIL, "SetFileSize refuses the stale handle after rollback");
        CHECK(h_fs_SetFileSize(h2, 5) == RES_OK && h_fs_WriteFile(h2, 0, "peer1", 5, NULL) == RES_OK, "the other transaction's handle still writes and resizes");
        h_fs_CloseFile(h2);
        CHECK(h_fs_Commit("save2") == RES_OK && same(f2, "peer1"), "the other transaction commits peer1");
        h_fs_CloseFile(h);
        CHECK(h_fs_OpenFile(&h_new, "save:/stale", MODE_WRITE) == RES_OK, "close and reopen save:/stale (fd reuse)");
        CHECK(h_fs_SetFileSize(h_new, 8) == RES_OK && h_fs_WriteFile(h_new, 0, "replaced", 8, NULL) == RES_OK, "the reopened handle writes");
        h_fs_CloseFile(h_new);
        CHECK(h_fs_Commit("save") == RES_OK && same(f1, "replaced"), "commit succeeds and save:/stale holds replaced");
        g_nmnt = 0;
    }

    printf("⑪ save data size from control.nacp, ExtendSaveData records (upstream 325b9973a)\n");
    {   char sroot[1100], sdir[1200], nacp_path[1200], rec[1300], drec[1300], tmp[1300], rom2[1200];
        snprintf(sroot, sizeof sroot, "%s/savesize", root); mkdir(sroot, 0755);
        snprintf(sdir, sizeof sdir, "%s/save", sroot);
        snprintf(nacp_path, sizeof nacp_path, "%s/control.nacp", sroot);
        snprintf(rec, sizeof rec, "%s.size", sdir); snprintf(drec, sizeof drec, "%s_device.size", sdir);
        const uint64_t uid1[2] = {1, 2}, uid2[2] = {3, 4};   // one player: any user's account save is DM_SAVE's
        int64_t size = -1, journal = -1;
        setenv("DM_SAVE", sdir, 1); setenv("DM_CONTROL_NACP", nacp_path, 1);
        CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == ((int64_t)512 << 20) && journal == ((int64_t)256 << 20), "no control.nacp and no record: 512 MB / 256 MB");
        size = journal = -1;
        CHECK(h_fs_DeviceSaveSize(&size, &journal) == RES_OK && size == ((int64_t)512 << 20) && journal == ((int64_t)256 << 20), "device save: no control.nacp and no record: 512 MB / 256 MB");
        size = journal = -1;
        CHECK(h_fs_SaveSizeMax(&size, &journal) == RES_OK && size == ((int64_t)512 << 20) && journal == ((int64_t)256 << 20), "size max without control.nacp: 512 MB / 256 MB");
        // without control.nacp there is no extension limit (NX 18's packed apps carry none; upstream caps at 512 MB / 256 MB): a growth succeeds and is recorded
        CHECK(h_fs_ExtendSave(uid1, (int64_t)512 << 20, (int64_t)256 << 20) == RES_OK && access(rec, F_OK) != 0, "no control.nacp: an extension to the current size succeeds, no record written");
        CHECK(h_fs_ExtendSave(uid1, (int64_t)768 << 20, (int64_t)300 << 20) == RES_OK && h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == ((int64_t)768 << 20) && journal == ((int64_t)300 << 20),
              "no control.nacp: growth past 512 MB / 256 MB succeeds and is recorded");
        CHECK(h_fs_ExtendDeviceSave((int64_t)768 << 20, (int64_t)300 << 20) == RES_OK && h_fs_DeviceSaveSize(&size, &journal) == RES_OK && size == ((int64_t)768 << 20) && journal == ((int64_t)300 << 20),
              "device, no control.nacp: the same");
        unlink(rec); unlink(drec);
        // records past the limit an older build wrote: the max stays the title's, the record answers and takes what it holds, and grows no further past the limit
        put(rec, "805306368 314572800\n"); put(drec, "805306368 134217728\n");   // 768 / 300 MiB account, 768 / 128 MiB device (its journal under the fallback)
        CHECK(h_fs_SaveSizeMax(&size, &journal) == RES_OK && size == ((int64_t)512 << 20) && journal == ((int64_t)256 << 20), "a record past the limit: the size max is still 512 MB / 256 MB");
        CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == ((int64_t)768 << 20) && journal == ((int64_t)300 << 20), "and the record's 768 / 300 MiB is the save's size");
        CHECK(h_fs_ExtendSave(uid1, (int64_t)768 << 20, (int64_t)300 << 20) == RES_OK && h_fs_ExtendSave(uid1, (int64_t)600 << 20, (int64_t)256 << 20) == RES_OK, "extensions within the record succeed");
        CHECK(h_fs_ExtendSave(uid1, (int64_t)800 << 20, (int64_t)300 << 20) == RES_OK && h_fs_ExtendSave(uid1, (int64_t)800 << 20, (int64_t)320 << 20) == RES_OK, "without control.nacp, growth past it succeeds too");
        CHECK(h_fs_ExtendDeviceSave((int64_t)768 << 20, (int64_t)256 << 20) == RES_OK && h_fs_DeviceSaveSize(&size, &journal) == RES_OK && size == ((int64_t)768 << 20) && journal == ((int64_t)256 << 20),
              "a journal under the limit still grows to it, the data size kept");
        CHECK(h_fs_ExtendDeviceSave((int64_t)768 << 20, (int64_t)280 << 20) == RES_OK, "and further");
        unlink(rec); unlink(drec);
        put(nacp_path, "short");
        CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == ((int64_t)512 << 20) && journal == ((int64_t)256 << 20), "a short control.nacp: 512 MB / 256 MB");
        // account 62 MB / 1 MB, device 32 MB / 2 MB, no max
        static uint8_t snacp[0x4000]; memset(snacp, 0, sizeof snacp);
        const int64_t acc[2] = {62 << 20, 1 << 20}, dev[2] = {32 << 20, 2 << 20};
        memcpy(snacp + 0x3080, acc, sizeof acc); memcpy(snacp + 0x3090, dev, sizeof dev);
        FILE *f = fopen(nacp_path, "wb"); fwrite(snacp, 1, sizeof snacp, f); fclose(f);
        CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (62 << 20) && journal == (1 << 20), "UserAccountSaveDataSize / JournalSize from control.nacp");
        CHECK(h_fs_DeviceSaveSize(&size, &journal) == RES_OK && size == (32 << 20) && journal == (2 << 20), "DeviceSaveDataSize / JournalSize from control.nacp");
        CHECK(h_fs_SaveSizeMax(&size, &journal) == RES_OK && size == (62 << 20) && journal == (1 << 20), "size max: the base size when control.nacp declares no max");
        {   // DM_CONTROL_NACP unset: control.nacp beside the game files (DM_ROMFS), as the NSP script extracts them
            char romfs[1300]; snprintf(rom2, sizeof rom2, "%s/v0", sroot); mkdir(rom2, 0755); snprintf(romfs, sizeof romfs, "%s/RomFS", rom2); mkdir(romfs, 0755);
            char beside[1300]; snprintf(beside, sizeof beside, "%s/control.nacp", rom2); f = fopen(beside, "wb"); fwrite(snacp, 1, sizeof snacp, f); fclose(f);
            const char *was = getenv("DM_ROMFS"); char keep[1200]; snprintf(keep, sizeof keep, "%s", was ? was : "");
            unsetenv("DM_CONTROL_NACP"); strlcat(romfs, "/", sizeof romfs); setenv("DM_ROMFS", romfs, 1);
            CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (62 << 20) && journal == (1 << 20), "control.nacp found beside DM_ROMFS (trailing slash)");
            if (*keep) setenv("DM_ROMFS", keep, 1); else unsetenv("DM_ROMFS");
            setenv("DM_CONTROL_NACP", nacp_path, 1);
        }
        CHECK(h_fs_ExtendSave(uid1, 64 << 20, 1 << 20) == RES_EXT_SIZE_TOO_LARGE && access(rec, F_OK) != 0, "no max: growth past the base is ResultExtensionSizeTooLarge");
        CHECK(h_fs_ExtendDeviceSave(48 << 20, 2 << 20) == RES_EXT_SIZE_TOO_LARGE, "device, no max: growth past the base is ResultExtensionSizeTooLarge");
        CHECK(h_fs_ExtendSave(uid1, 62 << 20, 1 << 20) == RES_OK && access(rec, F_OK) != 0, "within the base: success, no record written");
        const int64_t partial_mx[2] = {128 << 20, 0}; memcpy(snacp + 0x3148, partial_mx, sizeof partial_mx);
        f = fopen(nacp_path, "wb"); fwrite(snacp, 1, sizeof snacp, f); fclose(f);
        CHECK(h_fs_SaveSizeMax(&size, &journal) == RES_OK && size == (128 << 20) && journal == (1 << 20), "a partial max (journal 0) is never below the base journal");
        const int64_t mx[2] = {128 << 20, 8 << 20}, dmx[2] = {64 << 20, 4 << 20};
        memcpy(snacp + 0x3148, mx, sizeof mx); memcpy(snacp + 0x3158, dmx, sizeof dmx);
        f = fopen(nacp_path, "wb"); fwrite(snacp, 1, sizeof snacp, f); fclose(f);
        CHECK(h_fs_SaveSizeMax(&size, &journal) == RES_OK && size == (128 << 20) && journal == (8 << 20), "UserAccountSaveDataSizeMax / JournalSizeMax from control.nacp");
        CHECK(h_fs_ExtendSave(uid1, -1, 0) == RES_INVALID_SIZE && h_fs_ExtendSave(uid1, 64 << 20, -1) == RES_INVALID_SIZE, "a negative size or journal is ResultInvalidSize");
        CHECK(h_fs_ExtendDeviceSave(-1, 0) == RES_INVALID_SIZE && h_fs_ExtendDeviceSave(48 << 20, -1) == RES_INVALID_SIZE, "device: a negative size or journal is ResultInvalidSize");
        CHECK(h_fs_ExtendSave(uid1, 129 << 20, 4 << 20) == RES_EXT_SIZE_TOO_LARGE && h_fs_ExtendSave(uid1, 96 << 20, 9 << 20) == RES_EXT_SIZE_TOO_LARGE, "past the max: ResultExtensionSizeTooLarge");
        CHECK(h_fs_ExtendDeviceSave(65 << 20, 4 << 20) == RES_EXT_SIZE_TOO_LARGE && h_fs_ExtendDeviceSave(48 << 20, 5 << 20) == RES_EXT_SIZE_TOO_LARGE, "device, past the max: ResultExtensionSizeTooLarge");
        CHECK(h_fs_ExtendSave(uid1, (96 << 20) + 1, 4 << 20) == RES_EXT_SIZE_INVALID && h_fs_ExtendSave(uid1, 96 << 20, (4 << 20) + 1) == RES_EXT_SIZE_INVALID, "growth not a multiple of 1 MiB: ResultExtensionSizeInvalid");
        CHECK(access(rec, F_OK) != 0, "refused extensions write no record");
        CHECK(h_fs_ExtendSave(uid1, 96 << 20, 4 << 20) == RES_OK && h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (96 << 20) && journal == (4 << 20), "the size after an extension is the extended one");
        CHECK(same(rec, "100663296 4194304\n"), "the record beside DM_SAVE: <save>.size");
        CHECK(h_fs_ExtendSave(uid1, 112 << 20, 0) == RES_OK && h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (112 << 20) && journal == (4 << 20), "journal 0 grows the data and keeps the journal");
        CHECK(h_fs_ExtendSave(uid1, 0, 8 << 20) == RES_OK && h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (112 << 20) && journal == (8 << 20), "size 0 grows the journal and keeps the data");
        CHECK(h_fs_ExtendSave(uid1, 80 << 20, 2 << 20) == RES_OK && h_fs_ExtendSave(uid1, (80 << 20) + 1, (2 << 20) + 1) == RES_OK && h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (112 << 20) && journal == (8 << 20), "smaller sizes succeed and never shrink it");
        CHECK(h_fs_SaveSize(&size, &journal, uid2) == RES_OK && size == (112 << 20) && journal == (8 << 20) && h_fs_SaveSize(&size, &journal, NULL) == RES_OK && size == (112 << 20), "one player: any user's account save size is DM_SAVE's");
        CHECK(h_fs_DeviceSaveSize(&size, &journal) == RES_OK && size == (32 << 20) && journal == (2 << 20), "the device save's size is not the account save's extension");
        CHECK(h_fs_ExtendDeviceSave(48 << 20, 4 << 20) == RES_OK && h_fs_DeviceSaveSize(&size, &journal) == RES_OK && size == (48 << 20) && journal == (4 << 20) && same(drec, "50331648 4194304\n"), "the device save's own record: <save>_device.size");
        CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (112 << 20) && journal == (8 << 20), "the account save's size is not the device save's extension");
        {   char slash[1300]; snprintf(slash, sizeof slash, "%s//", sdir); setenv("DM_SAVE", slash, 1);
            CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (112 << 20), "DM_SAVE with trailing slashes: the same record"); setenv("DM_SAVE", sdir, 1); }
        put(rec, "garbage\n");
        CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (62 << 20) && journal == (1 << 20), "a damaged record: the control data's base");
        char bad_save[1200]; snprintf(bad_save, sizeof bad_save, "%s/missing_dir/save", sroot); setenv("DM_SAVE", bad_save, 1);
        CHECK(h_fs_ExtendSave(uid1, 96 << 20, 4 << 20) == RES_FAIL, "a record that cannot be written: failure (no folder)");
        char blk_save[1200], brec[1300]; snprintf(blk_save, sizeof blk_save, "%s/blocked", sroot);
        snprintf(brec, sizeof brec, "%s.size", blk_save); mkdir(brec, 0755); snprintf(tmp, sizeof tmp, "%s.tmp", brec);
        setenv("DM_SAVE", blk_save, 1);
        CHECK(h_fs_ExtendSave(uid1, 96 << 20, 4 << 20) == RES_FAIL && access(tmp, F_OK) != 0, "a record that cannot be renamed into place: failure, no .tmp left");
        rmdir(brec); setenv("DM_SAVE", sdir, 1);
        CHECK(h_fs_SaveSize(&size, NULL, uid1) == RES_OK && h_fs_SaveSize(NULL, &journal, uid1) == RES_OK && h_fs_DeviceSaveSize(NULL, NULL) == RES_OK && h_fs_SaveSizeMax(NULL, NULL) == RES_OK, "null outputs are taken");
        unsetenv("DM_SAVE");
        CHECK(h_fs_SaveSize(&size, &journal, uid1) == RES_OK && size == (62 << 20) && journal == (1 << 20), "DM_SAVE unset: the control data's size");
        CHECK(h_fs_ExtendSave(uid1, 64 << 20, 1 << 20) == RES_FAIL && h_fs_ExtendDeviceSave(48 << 20, 4 << 20) == RES_FAIL, "DM_SAVE unset: an extension fails");
        unsetenv("DM_CONTROL_NACP");
    }

    printf("⑫ final save publication failure notifies the front end and stays retryable\n");
    {   char s3[1100], w3[1200], f3[1200], wf3[1200], neu[1200], tgt[1200];
        snprintf(s3, sizeof s3, "%s/pubfail", root); snprintf(w3, sizeof w3, "%s.work", s3);
        snprintf(f3, sizeof f3, "%s/slot", s3); snprintf(wf3, sizeof wf3, "%s/slot", w3);
        snprintf(neu, sizeof neu, "%s.new", s3); snprintf(tgt, sizeof tgt, "%s/pubtarget", root);
        mkdir(s3, 0755); mkdir(tgt, 0755);
        unsetenv("DM_TEST_FS_FAIL"); unsetenv("DM_TEST_FS_FAILAT");
        setenv("DM_SAVE", s3, 1); g_nmnt = 0;
        CHECK(h_fs_MountSave("save", NULL) == RES_OK, "mount transactional save for final-publish test");
        CHECK(h_fs_CreateFile("save:/slot", 0) == RES_OK && write_save("save:/slot", "base") == RES_OK && h_fs_Commit("save") == RES_OK, "commit initial base bytes");
        // Single-mount Commit: final clone ENOSPC notifies once with ENOSPC, preserves committed bytes and clean work tree, and retry publishes without another alert.
        CHECK(write_save("save:/slot", "edit1") == RES_OK, "write edit1 to working save");
        int nf0 = g_nfail; g_lasterr = 0; g_clone_err = ENOSPC;
        CHECK(h_fs_Commit("save") == RES_FAIL && g_nfail == nf0 + 1 && g_lasterr == ENOSPC,
              "Commit returns failure and notifies once with ENOSPC on final clone failure (count=%d errno=%d)", g_nfail - nf0, g_lasterr);
        CHECK(same(f3, "base") && same(wf3, "edit1") && access(neu, F_OK) != 0,
              "Commit failure keeps previous committed bytes, preserves clean work save, and leaves no .new");
        g_clone_err = 0;
        CHECK(h_fs_Commit("save") == RES_OK && g_nfail == nf0 + 1 && same(f3, "edit1"),
              "clearing fault and retrying Commit publishes edit1 without another alert");
        // Mount-list Commit: same contract through h_fs_CommitList.
        const char *list[] = {"save"};
        CHECK(write_save("save:/slot", "edit2") == RES_OK, "write edit2 to working save");
        nf0 = g_nfail; g_lasterr = 0; g_clone_err = ENOSPC;
        CHECK(h_fs_CommitList(list, 1) == RES_FAIL && g_nfail == nf0 + 1 && g_lasterr == ENOSPC,
              "CommitList returns failure and notifies once with ENOSPC on final clone failure (count=%d errno=%d)", g_nfail - nf0, g_lasterr);
        CHECK(same(f3, "edit1") && same(wf3, "edit2") && access(neu, F_OK) != 0,
              "CommitList failure keeps previous committed bytes, preserves clean work save, and leaves no .new");
        g_clone_err = 0;
        CHECK(h_fs_CommitList(list, 1) == RES_OK && g_nfail == nf0 + 1 && same(f3, "edit2"),
              "clearing fault and retrying CommitList publishes edit2 without another alert");
        // Stale .new cleanup failure (rm_tree refuses symlink to directory with ENOTDIR) also notifies with original errno and stays retryable.
        CHECK(write_save("save:/slot", "edit3") == RES_OK && symlink(tgt, neu) == 0, "stage edit3 with unremovable stale .new symlink");
        nf0 = g_nfail; g_lasterr = 0;
        CHECK(h_fs_Commit("save") == RES_FAIL && g_nfail == nf0 + 1 && g_lasterr == ENOTDIR && same(f3, "edit2") && same(wf3, "edit3"),
              "Commit notifies once with ENOTDIR when clearing stale .new fails and preserves committed/work saves");
        CHECK(unlink(neu) == 0 && h_fs_Commit("save") == RES_OK && g_nfail == nf0 + 1 && same(f3, "edit3"),
              "removing stale .new and retrying Commit publishes edit3 without another alert");
        g_nmnt = 0;
    }

    char cmd[1200]; snprintf(cmd, sizeof cmd, "rm -rf '%s'", root); system(cmd);
    printf("== %d checks, %d failed ==\n", checks, fails);
    return fails != 0;
}
