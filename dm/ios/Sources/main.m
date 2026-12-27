// iOS App entry: set the environment (game files, saves, shader libraries), write the host log to Documents/log.txt, create the window (front_ios.m), then run the host's dm_main on a big-stack thread.
// The game files (RomFS) ship inside the App at <App>/romfs; Documents/romfs.img (one image, scripts/push_romfs.sh; its name in any letter case, any *.img for a build with romfs.id) or a Documents/romfs folder is also accepted (lets you swap them without reinstalling). The DLC folder aoc/ likewise: Documents/aoc, else <App>/aoc.
#include <sys/sysctl.h>
#include <TargetConditionals.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#include <ctype.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>
#include "game_profile.h"   // game profile constants (the RomFS marker path)
#include "front.h"
#include "log_redirect.h"   // dm_log_redirect (log_open)
#include "romfs_image.h"
#include "romfs_identity.h"
#include "player_env.h"
#include "pgo.h"       // dm_pgo_write (dm/host/pgo.c)
#include "ui_font.h"   // NX 18's UI font (DM_UI_FONT, Info.plist DMUIFontFile), registered below before any view
#ifndef DM_PLAYER_BUILD
#define DM_PLAYER_BUILD 0
#endif

extern char **environ;

int dm_main(int argc, char **argv);   // dm/host/main.c compiled in with -Dmain=dm_main
UIViewController *front_ios_root(void);
void front_ios_scene(UIWindowScene *scene);
void front_ios_focus_event(int ev);
void dm_memory_reports_start(void);   // MemoryReports.swift: iOS's memory-kill reports of earlier runs into log.txt
void dm_shortcut_cold(const char *type);   // LauncherShortcuts.swift: the home screen shortcut the app was opened with, for the launcher's start
bool dm_shortcut_perform(const char *type);   // and one chosen while the app runs; false when it is not one of the app's

static char *g_argv[4]; static int g_argc;

// A path as the start lines show it: Documents/..., <App>/... or ~/... (the app's data container), else the path itself. A log the player shares then carries no container
// or bundle folder (the device's UUIDs), as the MetricKit lines already do (MemoryReports.swift)
static NSString *log_path(NSString *p) {
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0];
    NSArray<NSArray<NSString *> *> *roots = @[@[doc ?: @"", @"Documents"], @[NSBundle.mainBundle.resourcePath ?: @"", @"<App>"], @[NSHomeDirectory() ?: @"", @"~"]];
    for (NSString *q in @[p, p.stringByStandardizingPath])
        for (NSArray<NSString *> *r in roots)
            for (NSString *root in @[r[0], r[0].stringByStandardizingPath]) {
                if (!root.length || [root isEqualToString:@"/"]) continue;
                if ([q isEqualToString:root]) return r[1];
                if ([q hasPrefix:[root stringByAppendingString:@"/"]]) return [r[1] stringByAppendingString:[q substringFromIndex:root.length]];
            }
    return p;
}

// Documents/romfs.img, one RomFS image file (dm/tools/romfs_image.py, scripts/push_romfs.sh): only a complete one counts. Its index is written last and ends the file, so a copy cut off partway is skipped
static int romfs_image_complete(NSString *path) {
    romfs_img *m = romfs_image_open(path.fileSystemRepresentation);
    if (!m) {
        if (errno != ENOENT) fprintf(stderr, "[RED] boot: invalid RomFS image %s (errno=%d); trying the folders\n", log_path(path).UTF8String, errno);
        return 0;
    }
    romfs_image_close(m); return 1;
}
// A build made with DM_COPY_ROMFS=NO carries <App>/romfs.id (dm/host/romfs_identity.h): only a Documents/romfs.img with that identity is used. No romfs.id (the default build): any complete image
static int romfs_identity_accepts(NSString *img, uint64_t *outSize) {
    romfs_id want, got;
    int rc = romfs_id_check([NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs.id"].fileSystemRepresentation, img.fileSystemRepresentation, &want, &got);
    if (rc != ROMFS_ID_OK && rc != ROMFS_ID_NONE) fprintf(stderr, "[RED] boot: Documents/%s is not the image this build needs (verdict %d); not used\n", img.lastPathComponent.UTF8String, rc);
    if (rc == ROMFS_ID_OK && outSize) *outSize = got.size;
    return rc == ROMFS_ID_OK || rc == ROMFS_ID_NONE;
}
// The images in Documents: romfs.img in any letter case, romfs.img itself first. The NSP script writes the image as RomFS.img (extract/<version>/RomFS.img) and the Mac's
// file system ignores letter case, but iOS's does not: a copy made through Finder or the Files app keeps the source's name, which an exact lookup of romfs.img never finds.
// A build with romfs.id takes any *.img (a player may name it after the game, DarkSoulsRemastered.img): the identity picks the right one, so a stray image is skipped, not used
static NSArray<NSString *> *romfs_document_images(NSString *doc) {
    NSMutableArray<NSString *> *imgs = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL anyName = [fm fileExistsAtPath:[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs.id"]];
    NSString *parts = [doc stringByAppendingPathComponent:@"romfs.parts"];
    BOOL partsIsDir = NO;
    if (anyName && [fm fileExistsAtPath:parts isDirectory:&partsIsDir] && partsIsDir) {
        [imgs addObject:parts];
    }
    for (NSString *n in [fm contentsOfDirectoryAtPath:doc error:nil])
        if ([n caseInsensitiveCompare:@"romfs.img"] == NSOrderedSame || (anyName && ![n hasPrefix:@"."] && [n.pathExtension caseInsensitiveCompare:@"img"] == NSOrderedSame))
            [imgs addObject:[doc stringByAppendingPathComponent:n]];
    [imgs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        BOOL pa = [a.lastPathComponent isEqualToString:@"romfs.parts"], pb = [b.lastPathComponent isEqualToString:@"romfs.parts"];
        if (pa != pb) return pa ? NSOrderedAscending : NSOrderedDescending;
        BOOL ea = [a.lastPathComponent isEqualToString:@"romfs.img"], eb = [b.lastPathComponent isEqualToString:@"romfs.img"];
        return ea != eb ? (ea ? NSOrderedAscending : NSOrderedDescending) : [a compare:b];
    }];
    return imgs;
}
static void romfs_parts_cleanup_stale(NSString *partsDir, uint64_t totalSize) {
    if (!totalSize) return;
    uint64_t keep = (totalSize + ROMFS_PART_BYTES - 1) / ROMFS_PART_BYTES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        NSFileManager *bfm = [NSFileManager new];
        for (NSString *n in [bfm contentsOfDirectoryAtPath:partsDir error:nil]) {
            if (n.length == 9 && [n hasSuffix:@".part"]) {
                const char *s = n.UTF8String;
                if (s && isdigit((unsigned char)s[0]) && isdigit((unsigned char)s[1]) &&
                    isdigit((unsigned char)s[2]) && isdigit((unsigned char)s[3])) {
                    uint64_t idx = (uint64_t)(s[0] - '0') * 1000u + (uint64_t)(s[1] - '0') * 100u +
                                   (uint64_t)(s[2] - '0') * 10u + (uint64_t)(s[3] - '0');
                    if (idx >= keep) {
                        [bfm removeItemAtPath:[partsDir stringByAppendingPathComponent:n] error:nil];
                    }
                }
            }
        }
    });
}
static NSString *romfs_locate(NSString *prog) {   // prog: a game of several programs, the running program's folder in the app (p<N>); nil otherwise
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0];
    if (prog) {   // the program's files are in the app (Documents holds one image, one program's)
        NSString *p = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:prog], *img = [p stringByAppendingPathComponent:@"romfs.img"], *d = [p stringByAppendingPathComponent:@"romfs"];
        if (romfs_image_complete(img)) return img;
        return [fm fileExistsAtPath:[d stringByAppendingPathComponent:@(DM_GAME_ROMFS_MARKER)]] ? d : nil;
    }
    BOOL slim = [fm fileExistsAtPath:[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs.id"]];
    NSString *bundledImage = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs.img"];
    BOOL bundledComplete = !slim && romfs_image_complete(bundledImage);
    if (bundledComplete) {
        // Switching back from Separate (Documents/romfs.parts) to Bundled (<App>/romfs.img): retire Beam's managed parts aside for background deletion
        // so stale 26 GB parts never shadow the fresh bundled image or waste device storage. Manual Documents/romfs.img is left untouched.
        NSString *parts = [doc stringByAppendingPathComponent:@"romfs.parts"], *tmp = NSTemporaryDirectory();
        if ([fm fileExistsAtPath:parts] && [fm moveItemAtPath:parts toPath:[tmp stringByAppendingPathComponent:[@"romfs-old-" stringByAppendingString:NSUUID.UUID.UUIDString]] error:nil])
            fprintf(stderr, "boot: Documents/romfs.parts moved aside for deletion (<App>/romfs.img replaces it)\n");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            NSFileManager *bfm = [NSFileManager new];
            for (NSString *n in [bfm contentsOfDirectoryAtPath:tmp error:nil]) if ([n hasPrefix:@"romfs-old-"]) [bfm removeItemAtPath:[tmp stringByAppendingPathComponent:n] error:nil];
        });
    }
    for (NSString *img in romfs_document_images(doc)) {
        uint64_t acceptedSize = 0;
        if (!romfs_image_complete(img) || !romfs_identity_accepts(img, &acceptedSize)) continue;
        if ([img.lastPathComponent isEqualToString:@"romfs.parts"]) romfs_parts_cleanup_stale(img, acceptedSize);
        // A folder copy from before images is now dead weight of up to many GB (often cut off partway). Deleting its 300,000 files here took longer than iOS allows an app to start
        // (Tears of the Kingdom: killed on a black screen), so it is moved aside at once and deleted in the background, leftovers of an interrupted delete included
        NSString *old = [doc stringByAppendingPathComponent:@"romfs"], *tmp = NSTemporaryDirectory();
        if ([fm fileExistsAtPath:old] && [fm moveItemAtPath:old toPath:[tmp stringByAppendingPathComponent:[@"romfs-old-" stringByAppendingString:NSUUID.UUID.UUIDString]] error:nil])
            fprintf(stderr, "boot: Documents/romfs moved aside for deletion (Documents/%s replaces it)\n", img.lastPathComponent.UTF8String);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            NSFileManager *bfm = [NSFileManager new];
            for (NSString *n in [bfm contentsOfDirectoryAtPath:tmp error:nil]) if ([n hasPrefix:@"romfs-old-"]) [bfm removeItemAtPath:[tmp stringByAppendingPathComponent:n] error:nil];
        });
        return img;
    }
    NSString *documentFolder = [doc stringByAppendingPathComponent:@"romfs"];
    if ([fm fileExistsAtPath:[documentFolder stringByAppendingPathComponent:@(DM_GAME_ROMFS_MARKER)]]) return documentFolder;
    if (slim ? romfs_image_complete(bundledImage) : bundledComplete) return bundledImage;
    for (NSString *d in @[[doc stringByAppendingPathComponent:@"romfs"], [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs"]])
        if ([fm fileExistsAtPath:[d stringByAppendingPathComponent:@(DM_GAME_ROMFS_MARKER)]]) return d;   // only a directory containing the game profile's romfs_marker path counts (Mario: System/Resource, the resource size table)
    return nil;
}

// Add-on content (DLC): each DLC's RomFS image at <dir>/<index>.img (or a legacy <index>/ folder). Like the game files, Documents/aoc comes before <App>/aoc.
// A DM_AOC_DIR that is already set (env.txt, the launch environment) wins. The host mounts and counts the DLC from DM_AOC_DIR (hle_fs.c, hle_misc.c)
static void aoc_locate(void) {
    if (getenv("DM_AOC_DIR")) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0];
    for (NSString *d in @[[doc stringByAppendingPathComponent:@"aoc"], [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"aoc"]]) {
        BOOL dir = NO;
        if (![fm fileExistsAtPath:d isDirectory:&dir] || !dir) continue;
        setenv("DM_AOC_DIR", d.fileSystemRepresentation, 0);
        fprintf(stderr, "boot: DLC from %s\n", log_path(d).UTF8String);
        return;
    }
}

// Boot prerequisites (done before UIApplicationMain): directories / environment variables / log -- the host's early load reads these
// Why a slim build found no usable game files: the verdict on Documents/romfs.img (the first of romfs_document_images), in the log and for the screen (front_ios_boot_message). NULL when the build has no romfs.id
static char g_boot_message[640];
const char *front_ios_boot_message(void) { return g_boot_message[0] ? g_boot_message : NULL; }
// The saved Performance HUD choice turned Metal's process HUD on at launch (boot_env); startGame (front_ios.m) then turns the game layer's HUD off if the player switched it off before Play
static bool g_hud_enabled_from_saved_choice;
bool front_ios_hud_enabled_from_saved_choice(void) { return g_hud_enabled_from_saved_choice; }
// Why this device cannot run the games: its GPU has no Metal 4, the only way the host draws (Metal 4 command queues and MTL4Compiler pipelines; mtl_init stops without it), or no BC
// texture formats, which the games' textures use and the host does not decompress (dm/gfx/tex/README.md; the A16 and older, GitHub issue #704), so the screen says so instead of Metal
// aborting at start or at the game's first BC texture. NULL on a supported device. Called by startGame (front_ios.m) once the launcher has set its switches: this makes the process's
// first Metal device, and Metal reads MTL_HUD_ENABLED then; checked at launch, it kept the launcher's Performance HUD off (GitHub issue #840). On an M4 iPad Air even that was too
// late (upstream PR #1966): boot_env applies the saved HUD choice before UIApplicationMain
// Non-Efficiency physical cores across Apple Silicon performance levels (Super + Performance): a 3-tier iPad (e.g. 2S+4P+4E) reports 6 >= 3 while A17 Pro (2P+4E) reports 2 < 3.
static int ios_perf_physical_cpus(void) {
    int levels = 0, sum = 0; size_t lsz = sizeof levels;
    if (sysctlbyname("hw.nperflevels", &levels, &lsz, NULL, 0) == 0 && levels > 0) {
        if (levels > 8) levels = 8;
        for (int i = 0; i < levels; i++) {
            if (i > 0) {
                char key[48], name[64];
                snprintf(key, sizeof key, "hw.perflevel%d.name", i);
                size_t nsz = sizeof name;
                if (sysctlbyname(key, name, &nsz, NULL, 0) != 0 || nsz == 0) continue;
                name[nsz < sizeof name ? nsz : sizeof name - 1] = '\0';
                if (strcasecmp(name, "Efficiency") == 0) continue;
            }
            char key[48];
            snprintf(key, sizeof key, "hw.perflevel%d.physicalcpu", i);
            int n = 0; size_t csz = sizeof n;
            if (sysctlbyname(key, &n, &csz, NULL, 0) == 0 && n > 0) sum += n;
        }
    }
    if (sum <= 0) {
        int n = 0; size_t csz = sizeof n;
        if (sysctlbyname("hw.perflevel0.physicalcpu", &n, &csz, NULL, 0) == 0 && n > 0) sum = n;
    }
    return sum;
}
const char *front_ios_device_check(void) {
    static char msg[320]; static int done;
    if (done++) return msg[0] ? msg : NULL;
    id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();   // the system default device, the one the host takes (mtl_init repeats the Metal 4 check)
    int metal4 = gpu && [gpu supportsFamily:MTLGPUFamilyMetal4];
    // each build names its own devices (Info.plist DMDevice, dm/ios/tools/devices.py): the A20 build (iphone, and an app without the key) and the iPad build. An older iPhone can stop
    // with SIGILL on an A20 instruction before this check runs: the check is compiled with the app's -mcpu (no generic-CPU early check)
    id dev = [NSBundle.mainBundle objectForInfoDictionaryKey:@"DMDevice"];
    const int ipad = [dev isEqual:@"ipad"];
    const char *needs = ipad ? "an iPad with an M3 chip or later" : "an iPhone 18 or later, the iPhone Duo or the iPad mini 8 (A20 Pro)";
    // The supported devices, strictly (owner, 2026-12-02: NX 18 as a whole does not run on older devices, even when a build is retargeted): the iPhone build needs the A20's GPU
    // family (Apple10) and its CPU's CSSC instructions (hw.optional.arm.FEAT_CSSC: the A20 has them, the M4 and older chips do not); the iPad build an M3-class chip: the Apple9 GPU
    // family (M1 / M2 iPads are Apple7 / 8) with 3 or more performance cores (the A17 Pro iPad mini, also Apple9, has 2). Not in the Simulator, whose GPU and CPU are the Mac's
    enum { DM_MTLGPUFamilyApple11 = 1011 };
    int cssc = 0, pcores = ios_perf_physical_cpus(); size_t cl = sizeof cssc;
    if (sysctlbyname("hw.optional.arm.FEAT_CSSC", &cssc, &cl, NULL, 0) != 0) cssc = 0;
    int apple10 = gpu ? (int)[gpu supportsFamily:MTLGPUFamilyApple10] : 0;
    int apple11 = gpu ? (int)[gpu supportsFamily:(MTLGPUFamily)DM_MTLGPUFamilyApple11] : 0;
    int model_ok = TARGET_OS_SIMULATOR || (ipad ? (gpu && [gpu supportsFamily:MTLGPUFamilyApple9] && pcores >= 3)
                                                : ((apple10 || apple11) && cssc));
    if (metal4 && gpu.supportsBCTextureCompression && model_ok) return NULL;
    if (metal4 && gpu.supportsBCTextureCompression)
        snprintf(msg, sizeof msg, "This version of NX 18 is made for %s, and this device (%s) is not one of them.", needs, gpu ? gpu.name.UTF8String : "no Metal device");
    else
        snprintf(msg, sizeof msg, "This device's GPU (%s) %s. This version of the game needs %s.",
                 gpu ? gpu.name.UTF8String : "no Metal device", metal4 ? "cannot read BC-compressed textures, which the games use" : "does not support Metal 4, which the games are drawn with", needs);
    fprintf(stderr, "[RED] boot: %s (Apple10 GPU %d, Apple11 GPU %d, CSSC %d, performance cores %d)\n", msg, apple10, apple11, cssc, pcores);
    return msg;
}
static void romfs_identity_report(NSString *doc) {
    romfs_id want, got;
    NSString *candidate = romfs_document_images(doc).firstObject ?: [doc stringByAppendingPathComponent:@"romfs.img"];
    int rc = romfs_id_check([NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs.id"].fileSystemRepresentation,
                            candidate.fileSystemRepresentation, &want, &got);
    if (rc == ROMFS_ID_OK || rc == ROMFS_ID_NONE) return;
    romfs_id_message(rc, &want, &got, NSBundle.mainBundle.bundleIdentifier.UTF8String ?: "<bundle ID>", g_boot_message, sizeof g_boot_message);
    fprintf(stderr, "[RED] boot: %s\n", g_boot_message);
}

// The Profile's name and picture path stay out of the log (gate-ui §20.5 Privacy): an env file's value shows as "(set)"
static int dm_env_private(const char *k) { return !strcmp(k, "DM_NICK") || !strcmp(k, "DM_PROFILE_IMAGE"); }
static NSString *program_env(void);
// Cheats (dm/host/hle_cheats.c): Atmosphère cheat files, <build ID>.txt or the SD card's atmosphere/contents/<title ID>/cheats/ tree, in Documents/cheats unless an env file or the
// launch environment names another folder with DM_CHEATS (DM_CHEATS= with no folder turns cheats off). The folder is made, with a README, so the Files app shows where they go; the in-game
// menu's Cheats submenu (GameMenu.swift) turns them on and off and reloads the folder. Cheat files packed into the app (the NSP script's mods folder: <App>/dm/cheats) are copied
// in at each start when missing, and a file already there is kept, so the player's own edits and toggles (<build ID>.enabled) stay. Nothing records a copy, so a packed file the
// player deletes is back at the next start: to stop its cheats, turn off the Cheats submenu's master switch (Cheats on, which stops every cheat of the game), or set DM_CHEATS= (empty)
static void cheats_locate(NSString *doc, NSString *res) {
    if (getenv("DM_CHEATS") && !*getenv("DM_CHEATS")) { fprintf(stderr, "boot: cheats off (DM_CHEATS is empty)\n"); return; }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [doc stringByAppendingPathComponent:@"cheats"];
    setenv("DM_CHEATS", dir.fileSystemRepresentation, 0);
    dir = @(getenv("DM_CHEATS"));
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *readme = [dir stringByAppendingPathComponent:@"README.txt"];
    if (![fm fileExistsAtPath:readme])
        [@"Cheats for this game go in this folder: an Atmosphere cheat file named after the game's build ID (the first 16 hex digits, such as 0123456789ABCDEF.txt),\n"
          "or a Switch SD card's atmosphere/contents/<title ID>/cheats/ folder. The in-game menu (the button at the top centre) > Cheats shows the build ID it looks for,\n"
          "turns each cheat on or off, and reloads this folder after you copy a file in. Cheats that rewrite the game's code cannot run on an iPhone:\n"
          "pack such patches into the app instead (the NSP script's mods folder).\n" writeToFile:readme atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *packed = [[res stringByAppendingPathComponent:@"dm"] stringByAppendingPathComponent:@"cheats"];
    int copied = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:packed error:nil] ?: @[]) {
        NSString *to = [dir stringByAppendingPathComponent:name];
        if ([name hasPrefix:@"."] || [fm fileExistsAtPath:to]) continue;
        if ([fm copyItemAtPath:[packed stringByAppendingPathComponent:name] toPath:to error:nil]) copied++;
    }
    fprintf(stderr, "boot: cheats folder %s%s\n", log_path(dir).UTF8String, copied ? [NSString stringWithFormat:@" (%d packed file(s) copied in)", copied].UTF8String : "");
}

// The device's pipeline archive (nvn_mtl.m pso4_init): DM_PSO_ARCHIVE's folder (off: none), else pso_archive/ beside pso_user.tsv (DM_PSO_USER, else in DM_SAVE's parent:
// Documents/pso_archive). It holds the pipeline bases this device built, about 170-260 MB a game, which the host makes again from pso_user.tsv (kept in the backup) at the next start,
// so it stays out of device and iCloud backups. The folder is made here when it is missing, so a first install's archive, which the host writes into it later, is left out too (a GPU
// capture run adds nothing to it: the capture's pipelines use no archive, nvn_mtl.m)
static void pso_archive_exclude(void) {
    const char *a = getenv("DM_PSO_ARCHIVE"), *u = getenv("DM_PSO_USER"), *s = getenv("DM_SAVE");
    if (a && !strcmp(a, "off")) return;
    NSString *dir = a && *a ? @(a) : u && *u ? [@(u).stringByDeletingLastPathComponent stringByAppendingPathComponent:@"pso_archive"]
                  : s && *s ? [@(s).stringByDeletingLastPathComponent stringByAppendingPathComponent:@"pso_archive"] : nil;
    if (!dir) return;
    NSError *e = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&e]) { fprintf(stderr, "boot: the pipeline archive folder %s could not be made: %s\n", log_path(dir).UTF8String, e.localizedDescription.UTF8String); return; }
    if (![[NSURL fileURLWithPath:dir isDirectory:YES] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&e]) fprintf(stderr, "boot: %s could not be excluded from backup: %s\n", log_path(dir).UTF8String, e.localizedDescription.UTF8String);
}

static void apply_lean_env_defaults(void) {
    const char *d = getenv("DM_DIAG");
    if (d && *d && strcmp(d, "0") != 0 && strcmp(d, "off") != 0) return;
    static const char *const keys[] = {
        "DM_NVN_SUBMIT_PROBES",
        "DM_POWER_DETAIL",
        "DM_LONGFRAME",
        "DM_AUDIO_STATS",
    };
    for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) setenv(keys[i], "0", 0);
}

// Documents/log.txt onto descriptor 2, which the stream stderr, Swift's launcher log and crash.c's write(2, ...) all use (dm_log_redirect in log_redirect.h says why and how). It
// was freopen(log, "w", stderr), which closes descriptor 2 before it opens the file and leaves it closed when the open fails (a full disk: log.txt has just been moved to
// log.prev.txt, so it has to be created). The next file the app opened, possibly a save, then took descriptor 2, and a crash report or NSLog output went into it (the stream
// stderr, closed by the failed freopen, wrote nothing). Now descriptor 2 is never free: a log that cannot be opened leaves stderr where the launch put it (/dev/null from the
// Home Screen, Xcode's console), or on /dev/null when the launch left it closed, and says so there. An opened log.txt is as before: the same file, created with freopen's mode
// (0666 less the umask) and truncated, line-buffered. This runs before the preload thread starts (dm_host_preload_start, at the end of boot_env)
static void log_open(NSString *log) {
    int err = dm_log_redirect(log.fileSystemRepresentation, 0666, STDERR_FILENO);
    if (err) { fprintf(stderr, "[RED] boot: %s cannot be written (%s): no log for this run\n", log.fileSystemRepresentation, strerror(err)); return; }
    clearerr(stderr); setvbuf(stderr, NULL, _IOLBF, 0);
}

static int boot_env(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0];
    NSString *res = NSBundle.mainBundle.resourcePath;
    for (NSString *d in @[@"save", @"temp"]) [fm createDirectoryAtPath:[doc stringByAppendingPathComponent:d] withIntermediateDirectories:YES attributes:nil error:nil];
    // Log: the host only writes to stderr; redirect it to Documents/log.txt (the previous one is kept as log.prev.txt), retrieve it from the Files app when something goes wrong
    NSString *log = [doc stringByAppendingPathComponent:@"log.txt"], *prev = [doc stringByAppendingPathComponent:@"log.prev.txt"];
    [fm removeItemAtPath:prev error:nil]; [fm moveItemAtPath:log toPath:prev error:nil];
    log_open(log);   // first: nothing is written to stderr before it, so its setvbuf comes before any output on the stream (C leaves it undefined after), and a line below goes into the log
#if DM_DEV_BUILD
    fprintf(stderr, "boot: developer build (NX18_DEV, DM_DEV_BUILD=1)%s\n", DM_PLAYER_BUILD ? ": env.txt's DM_NVN_* and DM_SLOWFRAME lines are taken in this player build too" : "");
#endif
    // Keep game files and scratch data out of device backups (Documents is backed up by default; a RomFS placed there is many GB). Saves, logs and the pipeline list stay in the backup;
    // the pipeline archive, which the device makes again from that list, is left out below (pso_archive_exclude), once DM_SAVE, whose folder it is in, is known
    for (NSString *d in [@[@"romfs", @"romfs.parts", @"aoc", @"temp"] arrayByAddingObjectsFromArray:[romfs_document_images(doc) valueForKey:@"lastPathComponent"]]) {
        NSURL *u = [NSURL fileURLWithPath:[doc stringByAppendingPathComponent:d]]; NSError *e = nil;
        if ([fm fileExistsAtPath:u.path] && ![u setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&e]) fprintf(stderr, "boot: %s could not be excluded from backup: %s\n", d.UTF8String, e.localizedDescription.UTF8String);
    }
    // Environment switch files (for on-device diagnostics: a sideloaded app cannot be given environment variables from outside): one KEY=VALUE per line, # starts a comment; Documents/env.txt takes precedence over dm/env.txt in the bundle (put there by build_ipa.sh's DM_ENV_FILE)
    NSMutableArray<NSString *> *from_file = [NSMutableArray array], *from_launch = [NSMutableArray array];
    for (char **e = environ; *e; e++) {   // set at launch (Xcode, devicectl): before the env files, and the launcher keeps them
        const char *eq = strchr(*e, '='); NSString *k = eq && !strncmp(*e, "DM_", 3) ? [[NSString alloc] initWithBytes:*e length:(NSUInteger)(eq - *e) encoding:NSUTF8StringEncoding] : nil;
        if (k) [from_launch addObject:k];
    }
#if DM_PLAYER_BUILD
    // Player-facing choices belong to the launcher, including saved choices.
    // Neither old diagnostic files nor bundled defaults may lock those rows.
    NSMutableSet<NSString *> *launcher_keys = [NSMutableSet set];
    NSData *settings_data = [NSData dataWithContentsOfFile:[res stringByAppendingPathComponent:@"dm/launcher.json"]];
    NSDictionary *settings_file = settings_data ? [NSJSONSerialization JSONObjectWithData:settings_data options:0 error:nil] : nil;
    for (NSDictionary *row in settings_file[@"settings"]) if ([row[@"env"] isKindOfClass:NSString.class]) [launcher_keys addObject:row[@"env"]];
#endif
    for (NSString *ef in @[[doc stringByAppendingPathComponent:@"env.txt"], [[res stringByAppendingPathComponent:@"dm"] stringByAppendingPathComponent:@"env.txt"]]) {
        NSString *txt = [NSString stringWithContentsOfFile:ef encoding:NSUTF8StringEncoding error:nil];
        for (NSString *raw in [txt componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *ln = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]; NSRange eq = [ln rangeOfString:@"="];
            if (!ln.length || [ln hasPrefix:@"#"] || eq.location == NSNotFound || !eq.location) continue;
            NSString *k = [ln substringToIndex:eq.location], *v = [ln substringFromIndex:eq.location + 1];
#if DM_PLAYER_BUILD
            if (dm_player_env_dropped(k.UTF8String, v.UTF8String) || [launcher_keys containsObject:k] ||
                ([launcher_keys containsObject:@"DM_METAL_HUD"] && [k isEqualToString:@"MTL_HUD_ENABLED"])) continue;
#endif
            if (!getenv(k.UTF8String)) { setenv(k.UTF8String, v.UTF8String, 0); [from_file addObject:k]; fprintf(stderr, "boot: env %s=%s (%s)\n", k.UTF8String, dm_env_private(k.UTF8String) ? "(set)" : v.UTF8String, ef.lastPathComponent.UTF8String); }
        }
    }
    apply_lean_env_defaults();
    setenv("DM_ENV_FILE_KEYS", [from_file componentsJoinedByString:@" "].UTF8String, 1);   // the launcher keeps what an env file set (LauncherSettings.swift)
    setenv("DM_ENV_LAUNCH_KEYS", [from_launch componentsJoinedByString:@" "].UTF8String, 1);   // and what the launch environment set (docs/frontends.md, Saved choices)
    dm_ui_font_register(res.fileSystemRepresentation);   // the UI font, before UIApplicationMain: every UIKit and SwiftUI text of NX 18 takes it (an env file's DM_UI_FONT=0 turns it off)
    front_hud_env();   // DM_METAL_HUD from the launch environment or an env file
    // The Gate's saved Performance HUD choice, before UIApplicationMain: on an M4 iPad Air MTL_HUD_ENABLED set at Play (startGame, front_ios.m) was too late for Metal's process-wide HUD
    // (GitHub issue #840, upstream PR #1966). Not over an explicit DM_METAL_HUD or MTL_HUD_ENABLED, nor with DM_SAVED_CHOICES=0. DM_METAL_HUD is unset again, so Play still sets the
    // player's choice; switched off before Play, startGame turns the game layer's HUD off (front_ios_hud_enabled_from_saved_choice). A first switch on takes effect at the next launch
    const char *ignore_saved = getenv("DM_SAVED_CHOICES");
    if (!getenv("DM_METAL_HUD") && !getenv("MTL_HUD_ENABLED") && (!ignore_saved || strcmp(ignore_saved, "0"))) {
        id saved = [NSUserDefaults.standardUserDefaults objectForKey:@"launcher.DM_METAL_HUD"];   // LauncherSettings.swift's key, a string
        if ([saved isKindOfClass:NSString.class] && [saved isEqualToString:@"1"]) {
            setenv("DM_METAL_HUD", "1", 0);
            front_hud_env();
            unsetenv("DM_METAL_HUD");
            g_hud_enabled_from_saved_choice = getenv("MTL_HUD_ENABLED") != NULL;
        }
    }
    // Game language (nn::oe::GetDesiredLanguage, hle_oe.c): the one the IPA was packed with (the NSP script's LANGUAGE / --language → DMLanguage in Info.plist), unless an env file sets DM_LANG
    // (or the launcher, which replaces this default before the game starts)
    NSString *lang = [NSBundle.mainBundle objectForInfoDictionaryKey:@"DMLanguage"];
    if (!getenv("DM_LANG") && [lang isKindOfClass:NSString.class] && lang.length) setenv("DM_LANG", lang.UTF8String, 0);
    fprintf(stderr, "boot: game language %s\n", getenv("DM_LANG") ?: "en-US");
    NSString *dm = program_env();
    if (!dm) { romfs_identity_report(doc); fprintf(stderr, "boot: game files not found (Documents/romfs.img, Documents/romfs or <App>/romfs)\n"); return 0; }
    setenv("DM_SAVE", [doc stringByAppendingPathComponent:@"save"].fileSystemRepresentation, 0);
    setenv("DM_TEMP", [doc stringByAppendingPathComponent:@"temp"].fileSystemRepresentation, 0);
    pso_archive_exclude();
    setenv("DM_GUEST_FILE_DIR", NSTemporaryDirectory().fileSystemRepresentation, 0);   // DM_GUEST_FILE (hle_svc.c) keeps the guest's memory in files there
    setenv("DM_FONT_DIR", [[res stringByAppendingPathComponent:@"dm"] stringByAppendingPathComponent:@"font"].fileSystemRepresentation, 0);   // Shared-font stand-ins, one per type (make_shared_fonts.py): iOS lacks the macOS font path
    aoc_locate();   // add-on content: Documents/aoc, else <App>/aoc; an empty Documents/aoc explicitly selects no DLC
    cheats_locate(doc, res);   // cheats: Documents/cheats, seeded from <App>/dm/cheats
    NSString *pso = [res stringByAppendingPathComponent:@"pso"];   // the pipeline archive made offline (build_ipa.sh, dm/gfx/tools/pso_offline.py): the shader pairs' bases, which the device then does not build
    if ([fm fileExistsAtPath:pso]) setenv("DM_PSO_BUNDLE", pso.fileSystemRepresentation, 0);
    chdir(doc.fileSystemRepresentation);
    g_argv[0] = strdup("dmhost"); g_argv[1] = strdup(dm.fileSystemRepresentation); g_argc = 2;
    dm_host_preload_start(g_argc, g_argv);   // Module tables / relocation / takeover run early in the background, in parallel with UIKit startup (and the launcher: the settings it sets are read when the game starts)
    return 1;
}

// The running program's files (an app holding the programs of one game, build_ipa.sh PROGRAMS_TSV: Super Mario 3D All-Stars' launcher and the games it starts): dm/programs.txt lists them, and each has
// its own: <App>/p<N>/romfs.img (html and jit beside it), <App>/msl/p<N>, <App>/dm/p<N> (rewriter tables, shader tables, launcher settings) and its modules in sections tagged p<N> (DM_EMBED_TAG, loader.c).
// The host's profile is the program's (DM_PROGRAM, main.c dm_game_cur). oe::ExecuteProgram records the program and its parameters in Documents/program.bin (DM_EXEC_OUT, hle_oe.c), names it on screen, schedules a
// notification that opens the app (front_ios.m front_program_handoff) and ends; this start reads the record and takes it away, so a later start, after the player quit the game, is at the launcher as on the Switch.
// Started from the record, the settings screen stays away (DM_LAUNCHER=0): the player is on the way into a game. Returns the program's dm folder (the host's modules folder), nil when its game files are missing
static NSString *program_env(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0], *res = NSBundle.mainBundle.resourcePath;
    NSString *dmdir = [res stringByAppendingPathComponent:@"dm"], *msl = [res stringByAppendingPathComponent:@"msl"], *prog = nil;
    NSString *plist = [NSString stringWithContentsOfFile:[dmdir stringByAppendingPathComponent:@"programs.txt"] encoding:NSUTF8StringEncoding error:nil];
    if (plist) {
        NSArray *have = [plist componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *rec = [doc stringByAppendingPathComponent:@"program.bin"]; NSData *d = [NSData dataWithContentsOfFile:rec]; int32_t n = 0;
        if (d.length >= 4) { memcpy(&n, d.bytes, 4); [fm removeItemAtPath:rec error:nil]; setenv("DM_LAUNCHER", "0", 1); }
        if (![have containsObject:[NSString stringWithFormat:@"%d", n]]) { fprintf(stderr, "[RED] boot: program %d is not in this app; program 0\n", n); n = 0; d = nil; }
        prog = [NSString stringWithFormat:@"p%d", n];
        NSString *lp = [doc stringByAppendingPathComponent:@"launch_param.bin"];
        if (d.length > 4) { [[d subdataWithRange:NSMakeRange(4, d.length - 4)] writeToFile:lp atomically:YES]; setenv("DM_LAUNCH_PARAM", lp.fileSystemRepresentation, 1); }
        else { [fm removeItemAtPath:lp error:nil]; unsetenv("DM_LAUNCH_PARAM"); }
        setenv("DM_PROGRAM", [NSString stringWithFormat:@"%d", n].UTF8String, 1);
        setenv("DM_EMBED_TAG", prog.UTF8String, 1);
        setenv("DM_EXEC_OUT", rec.fileSystemRepresentation, 0);
        dmdir = [dmdir stringByAppendingPathComponent:prog]; msl = [msl stringByAppendingPathComponent:prog];
        setenv("DM_APP_DM", dmdir.fileSystemRepresentation, 1);   // the launcher's settings (Launcher.swift)
        fprintf(stderr, "boot: program %d of %s (%zu bytes of launch parameter)\n", n, [[plist stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String, d.length > 4 ? (size_t)d.length - 4 : 0);
    }
    NSString *romfs = romfs_locate(prog);
    if (!romfs) return nil;
    fprintf(stderr, "boot: game files %s\n", log_path(romfs).UTF8String);
    setenv("DM_ROMFS", romfs.fileSystemRepresentation, 0);
    // The offline pages (hle_web.c's web applet, the settings screen's game guide in LauncherArt.swift): build_ipa.sh always packs them into the app as html (p<N>/html for a program), beside the app's own game files.
    // A slim build's game files are Documents/romfs.img (push_romfs.sh), with no html beside them, so DM_HTML then names the app's copy. An env file's or the launch's DM_HTML still wins
    if (!getenv("DM_HTML")) {
        NSString *beside = [[@(getenv("DM_ROMFS")) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"html"];
        NSString *app = [(prog ? [res stringByAppendingPathComponent:prog] : res) stringByAppendingPathComponent:@"html"];
        BOOL bd = NO, ad = NO;
        if (!([fm fileExistsAtPath:beside isDirectory:&bd] && bd) && [fm fileExistsAtPath:app isDirectory:&ad] && ad) {
            setenv("DM_HTML", app.fileSystemRepresentation, 1);
            fprintf(stderr, "boot: offline pages %s (none beside the game files)\n", log_path(app).UTF8String);
        }
    }
    setenv("DM_NVN_SHMAP", [dmdir stringByAppendingPathComponent:@"shader_map.tsv"].fileSystemRepresentation, 0);
    setenv("DM_MSL_DIR", msl.fileSystemRepresentation, 0);
    return dmdir;
}
static int g_boot_ok;

static void *boot_thread(void *p) {
    (void)p;
    static char alt[65536]; stack_t ss = {.ss_sp = alt, .ss_size = sizeof alt}; sigaltstack(&ss, 0);   // crash printing must work on the host thread too
    int rc = dm_main(g_argc, g_argv);
    fprintf(stderr, "boot: dm_main returned %d\n", rc);
    return NULL;
}
void front_ios_boot(void) {   // Called by front_ios.m once the window and Metal view exist
    static int once; if (once++ || !g_boot_ok) return;
    void front_ios_audio_session(void); front_ios_audio_session();   // set a short I/O buffer before the game opens audio output (front_ios.m)
    pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 64u << 20);   // the Switch main thread stack is set by npdm; the host gives plenty
    pthread_t t; pthread_create(&t, &a, boot_thread, NULL); pthread_detach(t);
}
int front_ios_boot_ok(void) { return g_boot_ok; }

@interface App : UIResponder <UIApplicationDelegate>
@end
@implementation App
- (UISceneConfiguration *)application:(UIApplication *)a configurationForConnectingSceneSession:(UISceneSession *)s options:(UISceneConnectionOptions *)o {
    return [[UISceneConfiguration alloc] initWithName:[s.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive] ? @"TV" : @"Default" sessionRole:s.role];   // a TV (front_ios.m DmTVSceneDelegate)
}
@end

// Maps a per-game custom URL host (nx18-<titleid>://play|gate|guide) to an existing Home screen shortcut type.
static const char *url_shortcut_type(NSURL *u) {
    if (!u) return NULL;
    NSString *h = u.host.lowercaseString;
    if ([h isEqualToString:@"play"] || [h isEqualToString:@"game"]) return "dm.shortcut.game";
    if ([h isEqualToString:@"gate"] || [h isEqualToString:@"launcher"]) return "dm.shortcut.launcher";
    if ([h isEqualToString:@"guide"]) return "dm.shortcut.guide";
    return NULL;   // empty host (nx18-<titleid>://): open normally, respecting Skip this screen next time
}

// Scene lifecycle: create the window + hand focus events to front_ios.m
@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)o {
    if (o.shortcutItem) dm_shortcut_cold(o.shortcutItem.type.UTF8String);   // opened from a home screen shortcut (Game, Launcher, Guide: build_ipa.sh): kept for the launcher, which decides the start once the root view controller appears
    else { const char *ut = url_shortcut_type(o.URLContexts.anyObject.URL); if (ut) dm_shortcut_cold(ut); }
    front_ios_scene((UIWindowScene *)scene);   // its screen's size, rate and brightness, before the views that read them (front_ios.m screen_cache)
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = front_ios_root();
    [self.window makeKeyAndVisible];
}
- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)contexts {
    const char *ut = url_shortcut_type(contexts.anyObject.URL);
    if (ut) dm_shortcut_perform(ut);
}
// A home screen shortcut chosen while the app runs (in the background or on screen): the settings screen takes it, or the running game (LauncherShortcuts.swift)
- (void)windowScene:(UIWindowScene *)scene performActionForShortcutItem:(UIApplicationShortcutItem *)item completionHandler:(void (^)(BOOL))done { done(dm_shortcut_perform(item.type.UTF8String)); }
- (void)sceneWillResignActive:(UIScene *)s { front_ios_focus_event(0); }
- (void)sceneDidEnterBackground:(UIScene *)s { front_ios_focus_event(1); dm_pgo_write("background"); }   // the PGO training build's counts (dm/host/pgo.c): the system may end the app from here without a word; a no-op in every other build
- (void)sceneWillEnterForeground:(UIScene *)s { front_ios_focus_event(2); }
- (void)sceneDidBecomeActive:(UIScene *)s { front_ios_focus_event(3); }
@end

int main(int argc, char **argv) {
    @autoreleasepool { g_boot_ok = boot_env(); }
    dm_memory_reports_start();   // subscribed early: a late subscription can miss reports (WWDC26 session 222)
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(App.class)); }
}
