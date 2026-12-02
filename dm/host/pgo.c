// The PGO training build's counts (NX18_PGO=gen: dm/host/Makefile, dm/ios/tools/gen_build.py; docs/development.md, PGO). The profile runtime writes its counts only from
// atexit, which neither the graceful exit (_exit, hle_lifecycle.c) nor an iPhone app the system ends in the background runs, so the host writes them itself: at the graceful
// exit, each time the iOS app goes to the background (main.m), and at a normal exit (the runtime's own atexit). Each write holds every count since the start (the counters are
// never reset), so the last file of a process is the whole session. The file: LLVM_PROFILE_FILE when set, else on iOS Documents/pgo/host-<pid>.profraw (the Files app shows it),
// on the Mac $TMPDIR/nx18-pgo/dmhost-<pid>.profraw. dm/tools/pgo.py merge makes the committed profile from them. In every other build these are empty.
#include "dm.h"
#include "pgo.h"
#ifdef DM_PGO_GEN
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
int __llvm_profile_write_file(void);
void __llvm_profile_set_filename(const char *name);
static pthread_mutex_t g_pgo_lock = PTHREAD_MUTEX_INITIALIZER;
static char g_pgo_path[1024];
__attribute__((constructor)) static void pgo_init(void) {
    const char *env = getenv("LLVM_PROFILE_FILE");
    if (env && *env) { snprintf(g_pgo_path, sizeof g_pgo_path, "%s", env); return; }   // the runtime reads it itself
    char dir[900];
#if TARGET_OS_IPHONE
    const char *home = getenv("HOME");   // the app's container: Documents is beside the rest of the sandbox
    snprintf(dir, sizeof dir, "%s/Documents/pgo", home ? home : ".");
#else
    const char *tmp = getenv("TMPDIR");
    snprintf(dir, sizeof dir, "%s/nx18-pgo", tmp && *tmp ? tmp : "/tmp");
#endif
    mkdir(dir, 0755);
    snprintf(g_pgo_path, sizeof g_pgo_path, "%s/%s-%%p.profraw", dir, TARGET_OS_IPHONE ? "host" : "dmhost");
    __llvm_profile_set_filename(g_pgo_path);
}
void dm_pgo_write(const char *why) {
    pthread_mutex_lock(&g_pgo_lock);
    int r = __llvm_profile_write_file();
    pthread_mutex_unlock(&g_pgo_lock);
    LOG("%sPGO training build: counts written (%s) to %s (pid %d)", r ? "[RED] " : "", why, g_pgo_path, (int)getpid());
}
#else
void dm_pgo_write(const char *why) { (void)why; }
#endif
