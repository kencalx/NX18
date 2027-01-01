// Zero-Overhead Dual-Mode Boot for NX 18 Beam for iOS & iPadOS.
//
// Before UIApplicationMain:
//   - Checks Documents/active_cartridge.json ({"title_id":"...","skip_gate":true,"program":0}).
//   - Gameplay Mode (file present): atomically removes the one-shot token, dlopens
//     Game_<TITLE_ID>.framework/Game_<TITLE_ID> (Documents/Games/<ID>/ first, then <App>/Frameworks/),
//     resolves its mach_header_64 via dyld, registers it with dm_set_game_image_header(mh),
//     loads dm/profile.json via dm_runtime_profile_load, configures all DM_* environment variables,
//     starts dm_host_preload_start, and mounts front_ios_root() directly in SceneDelegate with
//     ZERO Console SwiftUI views, ZERO Album caches, and ZERO BeamLink network listeners.
//   - Console Mode (file absent): mounts BeamIOSConsoleHosting.makeRootViewController() and handles
//     nx18beam:// and nx18hub:// deep links.
#import <TargetConditionals.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <CoreText/CoreText.h>
#import <UserNotifications/UserNotifications.h>
#include <ctype.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#define NX18_PENDING_REFRESH_LAUNCH_FILE "pending_refresh_launch.json"
#define NX18_PENDING_REFRESH_TTL_SECONDS 1800.0

#import "nx18_cartridge.h"
#import "nx18_offline_shaders.h"
#import "BeamIOSBootBridge.h"
#include "ui_font.h"
#import "NX18BeamIOS-Swift.h"

static int g_gameplay_mode = 0;
static int g_boot_ok = 0;
static char g_active_title_id[32] = {0};
static char g_active_game_name[256] = {0};
static char g_active_game_version[64] = {0};
static char g_boot_diag[512] = {0};
static char *g_argv[4] = {0};
static int g_argc = 0;
static void *g_cartridge_dlhandle = NULL;
static char g_saved_cwd[1024] = {0};
static int g_saved_stderr_fd = -1;
static NSMutableDictionary<NSString *, NSString *> *g_saved_env = nil;
static NSMutableSet<NSString *> *g_touched_env = nil;
static __weak UIWindowScene *g_primary_scene = nil;
static __weak UIWindow *g_primary_window = nil;
static NSURL *g_active_external_nx_url = nil;

static void release_active_external_nx_access(void) {
    if (g_active_external_nx_url) {
        [g_active_external_nx_url stopAccessingSecurityScopedResource];
        g_active_external_nx_url = nil;
    }
}

/// Resolves enabled RomFS mod layers under `<gameDir>/mods/*/romfs/`.
/// - 0 enabled mods: returns nil
/// - 1 enabled mod: returns that mod's `romfs/` directly (zero copy)
/// - 2+ enabled mods: merges enabled mods into `<gameDir>/temp/active_mod_overlay/` via hardlinks
///   (falling back to copy) in sorted directory-name order (later overrides earlier).
static NSString *prepare_active_mod_overlay(NSString *gameDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *modsRoot = [gameDir stringByAppendingPathComponent:@"mods"];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:modsRoot isDirectory:&isDir] || !isDir) {
        return nil;
    }
    NSArray<NSString *> *entries = [[fm contentsOfDirectoryAtPath:modsRoot error:nil]
                                    sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSMutableArray<NSString *> *enabledRomfsDirs = [NSMutableArray array];
    for (NSString *name in entries) {
        if ([name hasPrefix:@"."]) continue;
        NSString *modDir = [modsRoot stringByAppendingPathComponent:name];
        NSString *romfsDir = [modDir stringByAppendingPathComponent:@"romfs"];
        BOOL romIsDir = NO;
        if (![fm fileExistsAtPath:romfsDir isDirectory:&romIsDir] || !romIsDir) continue;
        NSString *metaPath = [modDir stringByAppendingPathComponent:@"mod.json"];
        BOOL enabled = YES;
        if ([fm fileExistsAtPath:metaPath]) {
            NSData *metaData = [NSData dataWithContentsOfFile:metaPath];
            id parsed = metaData ? [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil] : nil;
            if ([parsed isKindOfClass:NSDictionary.class] && [parsed[@"enabled"] respondsToSelector:@selector(boolValue)]) {
                enabled = [parsed[@"enabled"] boolValue];
            }
        }
        if (enabled) {
            [enabledRomfsDirs addObject:romfsDir];
        }
    }
    if (enabledRomfsDirs.count == 0) {
        return nil;
    }
    if (enabledRomfsDirs.count == 1) {
        return enabledRomfsDirs.firstObject;
    }
    NSString *mergedRoot = [[gameDir stringByAppendingPathComponent:@"temp"]
                            stringByAppendingPathComponent:@"active_mod_overlay"];
    [fm removeItemAtPath:mergedRoot error:nil];
    [fm createDirectoryAtPath:mergedRoot withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *srcRoot in enabledRomfsDirs) {
        NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:srcRoot];
        for (NSString *rel in en) {
            NSString *src = [srcRoot stringByAppendingPathComponent:rel];
            NSString *dst = [mergedRoot stringByAppendingPathComponent:rel];
            BOOL subIsDir = NO;
            if (![fm fileExistsAtPath:src isDirectory:&subIsDir]) continue;
            if (subIsDir) {
                [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
                continue;
            }
            NSString *dstParent = [dst stringByDeletingLastPathComponent];
            [fm createDirectoryAtPath:dstParent withIntermediateDirectories:YES attributes:nil error:nil];
            [fm removeItemAtPath:dst error:nil];
            if (![fm linkItemAtPath:src toPath:dst error:nil]) {
                [fm copyItemAtPath:src toPath:dst error:nil];
            }
        }
    }
    return mergedRoot;
}

__attribute__((weak)) void front_ios_audio_session(void);
__attribute__((weak)) void dm_memory_reports_start(void);
__attribute__((weak)) void dm_runtime_profile_reset(void);

static bool g_hud_enabled_from_saved_choice = false;
static BOOL g_tv_scene_connected = NO;

int beam_ios_is_gameplay_mode(void) { return g_gameplay_mode; }
const char *dm_active_title_id(void) { return g_active_title_id[0] ? g_active_title_id : NULL; }
const char *dm_active_game_name(void) { return g_active_game_name[0] ? g_active_game_name : NULL; }
const char *dm_active_game_version(void) { return g_active_game_version[0] ? g_active_game_version : NULL; }
const char *beam_ios_boot_diagnostic(void) { return g_boot_diag; }
int front_ios_boot_ok(void) { return g_boot_ok; }
const char *front_ios_boot_message(void) { return g_boot_diag[0] ? g_boot_diag : NULL; }
bool front_ios_hud_enabled_from_saved_choice(void) { return g_hud_enabled_from_saved_choice; }

const char *front_ios_device_check(void) {
    static char msg[256];
    static int checked = 0;
    if (checked++) return msg[0] ? msg : NULL;
#if TARGET_OS_SIMULATOR
    return NULL;
#else
    id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
    int metal4 = gpu && [gpu supportsFamily:MTLGPUFamilyMetal4];
    int bc = gpu && gpu.supportsBCTextureCompression;
    if (metal4 && bc) return NULL;
    snprintf(msg, sizeof msg, "This device's GPU (%s) does not support %s required by NX 18.",
             gpu ? gpu.name.UTF8String : "none",
             metal4 ? "BC-compressed textures" : "Metal 4");
    return msg;
#endif
}

static NSString *documents_dir(void) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return paths.firstObject ?: NSHomeDirectory();
}

static BOOL valid_title_id(NSString *tid) {
    if (tid.length != 16) return NO;
    for (NSUInteger i = 0; i < 16; i++) {
        unichar c = [tid characterAtIndex:i];
        if (!isxdigit((int)c)) return NO;
    }
    return YES;
}

static void save_env_key_once(const char *key) {
    if (!key || !*key) return;
    if (!g_saved_env) g_saved_env = [NSMutableDictionary dictionary];
    if (!g_touched_env) g_touched_env = [NSMutableSet set];
    NSString *nsKey = [NSString stringWithUTF8String:key];
    if (!nsKey || [g_touched_env containsObject:nsKey]) return;
    [g_touched_env addObject:nsKey];
    const char *prev = getenv(key);
    if (prev) {
        g_saved_env[nsKey] = [NSString stringWithUTF8String:prev] ?: @"";
    }
}

static void tracked_setenv(const char *key, const char *val, int overwrite) {
    save_env_key_once(key);
    setenv(key, val, overwrite);
}

static void tracked_unsetenv(const char *key) {
    save_env_key_once(key);
    unsetenv(key);
}

static void restore_gameplay_env_and_state(void) {
    release_active_external_nx_access();
    g_hud_enabled_from_saved_choice = false;
    if (dm_runtime_profile_reset) dm_runtime_profile_reset();
    if (g_touched_env) {
        for (NSString *key in g_touched_env) {
            NSString *orig = g_saved_env[key];
            if (orig) {
                setenv(key.UTF8String, orig.UTF8String, 1);
            } else {
                unsetenv(key.UTF8String);
            }
        }
        [g_touched_env removeAllObjects];
        [g_saved_env removeAllObjects];
    }
    if (g_saved_cwd[0]) {
        chdir(g_saved_cwd);
        g_saved_cwd[0] = '\0';
    }
    if (g_saved_stderr_fd >= 0) {
        fflush(stderr);
        dup2(g_saved_stderr_fd, STDERR_FILENO);
        close(g_saved_stderr_fd);
        g_saved_stderr_fd = -1;
    }
    for (int i = 0; i < g_argc; i++) {
        free(g_argv[i]);
        g_argv[i] = NULL;
    }
    g_argc = 0;
}

static void redirect_stderr_to_game_log(NSString *gameDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *logPath = [gameDir stringByAppendingPathComponent:@"log.txt"];
    NSString *prevPath = [gameDir stringByAppendingPathComponent:@"log.prev.txt"];
    [fm removeItemAtPath:prevPath error:nil];
    if ([fm fileExistsAtPath:logPath]) {
        [fm moveItemAtPath:logPath toPath:prevPath error:nil];
    }
    if (g_saved_stderr_fd < 0) {
        g_saved_stderr_fd = dup(STDERR_FILENO);
    }
    FILE *f = fopen(logPath.fileSystemRepresentation, "w");
    if (f) {
        dup2(fileno(f), STDERR_FILENO);
        fclose(f);
        setvbuf(stderr, NULL, _IOLBF, 0);
    }
}

static NSString *detect_standalone_bundle_title_id(void) {
    NSBundle *mainBundle = NSBundle.mainBundle;
    NSString *bundlePath = mainBundle.bundlePath;
    NSString *profilePath = [bundlePath stringByAppendingPathComponent:@(NX18_PROFILE_JSON_REL)];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:profilePath]) return nil;

    NSString *explicitTID = [mainBundle objectForInfoDictionaryKey:@"NX18StandaloneTitleID"];
    if ([explicitTID isKindOfClass:NSString.class] && valid_title_id(explicitTID.uppercaseString)) {
        return explicitTID.uppercaseString;
    }

    NSData *data = [NSData dataWithContentsOfFile:profilePath];
    if (data.length) {
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([parsed isKindOfClass:NSDictionary.class]) {
            NSString *tid = parsed[@"title_id"];
            if ([tid isKindOfClass:NSString.class] && valid_title_id(tid.uppercaseString)) {
                return tid.uppercaseString;
            }
        }
    }

    NSString *fwDir = mainBundle.privateFrameworksPath;
    if (fwDir.length) {
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:fwDir error:nil];
        for (NSString *name in items) {
            if ([name hasPrefix:@"Game_"] && [name hasSuffix:@".framework"]) {
                NSString *mid = [name substringWithRange:NSMakeRange(5, name.length - 5 - 10)].uppercaseString;
                if (valid_title_id(mid)) {
                    return mid;
                }
            }
        }
    }
    return nil;
}

static NSString *extract_title_id_from_url(NSURL *url, BOOL *outOpenGate) {
    if (!url) return nil;
    NSString *scheme = url.scheme.lowercaseString;
    NSString *host = url.host.lowercaseString;
    NSString *rawTID = nil;
    if ([scheme isEqualToString:@"nx18beam"] && [host isEqualToString:@"play"]) {
        for (NSString *part in url.pathComponents) {
            if (![part isEqualToString:@"/"]) {
                rawTID = part.uppercaseString;
                break;
            }
        }
    } else if ([scheme hasPrefix:@"nx18-"] && scheme.length == 21) {
        NSString *candidate = [scheme substringFromIndex:5].uppercaseString;
        if (valid_title_id(candidate)) {
            rawTID = candidate;
        }
    }
    if (!rawTID || !valid_title_id(rawTID)) return nil;
    if (outOpenGate) {
        BOOL openGate = NO;
        NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *qi in comps.queryItems) {
            if ([qi.name isEqualToString:@"gate"] && [qi.value isEqualToString:@"1"]) {
                openGate = YES;
                break;
            }
        }
        *outOpenGate = openGate;
    }
    return rawTID;
}

static const struct mach_header_64 *find_loaded_mach_header(NSString *frameworkBinaryPath, NSString *frameworkSuffix) {
    NSString *resolved = frameworkBinaryPath.stringByResolvingSymlinksInPath;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = count; i > 0; i--) {
        const char *name = _dyld_get_image_name(i - 1);
        if (!name) continue;
        NSString *nsName = [NSString stringWithUTF8String:name];
        if (!nsName) continue;
        if ([nsName isEqualToString:frameworkBinaryPath] ||
            [nsName isEqualToString:resolved] ||
            [nsName hasSuffix:frameworkSuffix]) {
            const struct mach_header *hdr = _dyld_get_image_header(i - 1);
            if (hdr && hdr->magic == MH_MAGIC_64) {
                return (const struct mach_header_64 *)hdr;
            }
        }
    }
    return NULL;
}

static NSString *locate_cartridge_romfs(NSString *gameDir, NSString *programSubdir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = programSubdir ? [gameDir stringByAppendingPathComponent:programSubdir] : gameDir;
    NSArray<NSString *> *candidates = @[
        [base stringByAppendingPathComponent:@"romfs.img"],
        [base stringByAppendingPathComponent:@"RomFS.img"],
        [base stringByAppendingPathComponent:@"romfs.parts"],
        [base stringByAppendingPathComponent:@"romfs"],
    ];
    for (NSString *path in candidates) {
        if ([fm fileExistsAtPath:path]) {
            return path;
        }
    }
    return [base stringByAppendingPathComponent:@"romfs.img"];
}

static BOOL dm_dir_supports_native_picture_aspect(NSString *dmDir) {
    NSString *fixups = [NSString stringWithContentsOfFile:[dmDir stringByAppendingPathComponent:@"main.fixups.tsv"]
                                                 encoding:NSUTF8StringEncoding
                                                    error:nil];
    if (fixups.length) {
        for (NSString *line in [fixups componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            if ([line isEqualToString:@"# CAMERA_ASPECT"] || [line hasPrefix:@"# CAMERA_ASPECT\t"]) {
                return YES;
            }
        }
    }
    NSString *mods = [NSString stringWithContentsOfFile:[dmDir stringByAppendingPathComponent:@"mods.tsv"]
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    if (mods.length) {
        for (NSString *line in [mods componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            if (!line.length || [line hasPrefix:@"#"]) continue;
            NSRange tab = [line rangeOfString:@"\t"];
            NSString *role = tab.location == NSNotFound ? line : [line substringToIndex:tab.location];
            if ([role isEqualToString:@"ultrawide"]) return YES;
        }
    }
    NSData *profData = [NSData dataWithContentsOfFile:[dmDir stringByAppendingPathComponent:@"profile.json"]];
    if (profData.length) {
        id prof = [NSJSONSerialization JSONObjectWithData:profData options:0 error:nil];
        if ([prof isKindOfClass:NSDictionary.class]) {
            id sa = prof[@"screen_aspect"];
            if ([sa isKindOfClass:NSNumber.class] && [sa intValue] != 0) return YES;
        }
    }
    return NO;
}

static BOOL launcher_json_needs_self_heal(NSString *dmDir) {
    NSString *path = [dmDir stringByAppendingPathComponent:@"launcher.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return YES;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) return YES;
    NSArray *settings = parsed[@"settings"];
    if (![settings isKindOfClass:NSArray.class] || settings.count == 0) return YES;
    BOOL hasTouchSize = NO, hasOrientation = NO, hasFullscreen = NO;
    NSDictionary *pictureItem = nil;
    for (id item in settings) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *env = item[@"env"];
        if (![env isKindOfClass:NSString.class]) continue;
        if ([env isEqualToString:@"DM_TOUCH_SIZE"]) hasTouchSize = YES;
        else if ([env isEqualToString:@"DM_ORIENTATION"]) hasOrientation = YES;
        else if ([env isEqualToString:@"DM_FULLSCREEN"]) hasFullscreen = YES;
        else if ([env isEqualToString:@"DM_PICTURE_FIT"]) pictureItem = item;
    }
    if (!hasTouchSize || !hasOrientation || hasFullscreen) return YES;
    NSDictionary *moves = parsed[@"moves"];
    BOOL hasMoves = [moves isKindOfClass:NSDictionary.class] && moves.count > 0;
    if (!hasMoves && settings.count <= 15) return YES;
    if (pictureItem && dm_dir_supports_native_picture_aspect(dmDir)) {
        NSArray *opts = pictureItem[@"options"];
        BOOL hasNative = NO;
        if ([opts isKindOfClass:NSArray.class]) {
            for (id opt in opts) {
                if ([opt isKindOfClass:NSArray.class] && ((NSArray *)opt).count > 0 &&
                    [((NSArray *)opt)[0] isKindOfClass:NSString.class] &&
                    [((NSArray *)opt)[0] isEqualToString:@"native"]) {
                    hasNative = YES;
                    break;
                }
            }
        }
        if (!hasNative) return YES;
    }
    return NO;
}

static void apply_tv_autodocked_if_needed(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    id autoDockedObj = [ud objectForKey:@"nx18.tv.autoDocked"];
    BOOL autoDocked = (autoDockedObj == nil) ? YES : [ud boolForKey:@"nx18.tv.autoDocked"];
    if (!autoDocked) return;

    __block BOOL hasExternalDisplay = g_tv_scene_connected;
    if (!hasExternalDisplay && UIApplication.sharedApplication != nil) {
        void (^checkTV)(void) = ^{
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if ([scene.session.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive]) {
                    hasExternalDisplay = YES;
                    break;
                }
            }
        };
        if ([NSThread isMainThread]) {
            checkTV();
        } else {
            dispatch_sync(dispatch_get_main_queue(), checkTV);
        }
    }
    if (hasExternalDisplay) {
        tracked_setenv("DM_OPMODE", "1", 1);
    }
}

static void apply_saved_hud_choice_if_needed(NSString *titleID) {
    g_hud_enabled_from_saved_choice = false;
    const char *ignoreSaved = getenv("DM_SAVED_CHOICES");
    if (ignoreSaved && strcmp(ignoreSaved, "0") == 0) return;
    if (getenv("MTL_HUD_ENABLED")) return;

    BOOL wantsHUD = NO;
    const char *dmHud = getenv("DM_METAL_HUD");
    if (dmHud && atoi(dmHud) != 0) {
        wantsHUD = YES;
    } else if (!dmHud) {
        NSString *suiteName = [NSString stringWithFormat:@"org.nx18.beam.game.%@", titleID.uppercaseString];
        NSUserDefaults *suite = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
        id saved = [suite objectForKey:@"launcher.DM_METAL_HUD"] ?: [NSUserDefaults.standardUserDefaults objectForKey:@"launcher.DM_METAL_HUD"];
        if ([saved isKindOfClass:NSString.class] && [(NSString *)saved isEqualToString:@"1"]) {
            wantsHUD = YES;
        }
    }
    if (wantsHUD) {
        tracked_setenv("MTL_HUD_ENABLED", "1", 0);
        tracked_setenv("MTL_HUD_HIDE_METALFX_METRICS", "1", 0);
        g_hud_enabled_from_saved_choice = (getenv("MTL_HUD_ENABLED") != NULL);
    }
}

static void apply_saved_launcher_env(NSString *titleID, NSString *dmDir) {
    NSString *suiteName = [NSString stringWithFormat:@"org.nx18.beam.game.%@", titleID];
    NSUserDefaults *suite = [[NSUserDefaults alloc] initWithSuiteName:suiteName] ?: NSUserDefaults.standardUserDefaults;
    NSUserDefaults *std = NSUserDefaults.standardUserDefaults;

    // One-time migration of legacy launcher.<TID>.<ENV> keys from standardUserDefaults into the per-game suite.
    static NSString *const kMigratedKey = @"nx18.beam.migratedLegacyLauncherV1";
    if (![suite boolForKey:kMigratedKey]) {
        NSDictionary<NSString *, id> *allStd = std.dictionaryRepresentation;
        NSString *gamePrefix = [NSString stringWithFormat:@"launcher.%@.", titleID];
        for (NSString *key in allStd) {
            if ([key hasPrefix:gamePrefix]) {
                NSString *envKey = [key substringFromIndex:gamePrefix.length];
                id val = allStd[key];
                if (envKey.length > 0 && [val isKindOfClass:NSString.class]) {
                    NSString *dstKey = [NSString stringWithFormat:@"launcher.%@", envKey];
                    if ([suite objectForKey:dstKey] == nil) {
                        [suite setObject:val forKey:dstKey];
                    }
                }
            }
        }
        [suite setBool:YES forKey:kMigratedKey];
    }

    // Use LauncherModel.applySaved() when compiled in-process so fixed presets (Battery Saver / Quality),
    // alsoSwitches, preset_env, and controlsDefault apply 100% identically to standalone Gate apps.
    if (dm_apply_saved_game_settings(titleID.UTF8String, dmDir.fileSystemRepresentation)) {
        return;
    }

    // Fallback (preview builds without GateUI): apply saved launcher.<ENV> and preset_env directly.
    NSDictionary<NSString *, id> *suiteAll = suite.dictionaryRepresentation;
    for (NSString *key in suiteAll) {
        if ([key hasPrefix:@"launcher."]) {
            NSString *rest = [key substringFromIndex:9];
            if ([rest rangeOfString:@"."].location == NSNotFound &&
                rest.length > 0 &&
                ![rest isEqualToString:@"preset"] &&
                ![rest isEqualToString:@"skip"] &&
                ![rest isEqualToString:@"gateNext"] &&
                ![rest isEqualToString:@"artFocus"]) {
                id val = suiteAll[key];
                if ([val isKindOfClass:NSString.class]) {
                    tracked_setenv(rest.UTF8String, ((NSString *)val).UTF8String, 0);
                }
            }
        }
    }

    // Apply preset_env switches for the game's selected preset from dm/launcher.json (matching LauncherModel.export).
    NSString *preset = [suite stringForKey:@"launcher.preset"] ?: @"balanced";
    if (preset.length > 0) {
        tracked_setenv("DM_PLAY_PRESET", preset.UTF8String, 0);
    }
    NSData *ljData = [NSData dataWithContentsOfFile:[dmDir stringByAppendingPathComponent:@"launcher.json"]];
    if (ljData.length > 0) {
        id parsed = [NSJSONSerialization JSONObjectWithData:ljData options:0 error:nil];
        if ([parsed isKindOfClass:NSDictionary.class]) {
            NSDictionary *presetEnv = parsed[@"preset_env"];
            if ([presetEnv isKindOfClass:NSDictionary.class]) {
                NSDictionary *chosen = [presetEnv[preset] isKindOfClass:NSDictionary.class] ? presetEnv[preset] : nil;
                for (NSString *ek in chosen) {
                    id ev = chosen[ek];
                    if ([ek isKindOfClass:NSString.class] && [ev isKindOfClass:NSString.class] && ek.length > 0) {
                        tracked_setenv(ek.UTF8String, ((NSString *)ev).UTF8String, 0);
                    }
                }
            }
        }
    }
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
    for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) {
        tracked_setenv(keys[i], "0", 0);
    }
}

static void load_cartridge_env_files(NSString *gameDir, NSString *dmDir) {
    NSArray<NSString *> *files = @[
        [gameDir stringByAppendingPathComponent:@"env.txt"],
        [dmDir stringByAppendingPathComponent:@"env.txt"],
    ];
    for (NSString *ef in files) {
        NSString *txt = [NSString stringWithContentsOfFile:ef encoding:NSUTF8StringEncoding error:nil];
        if (!txt.length) continue;
        for (NSString *raw in [txt componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *ln = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            NSRange eq = [ln rangeOfString:@"="];
            if (!ln.length || [ln hasPrefix:@"#"] || eq.location == NSNotFound || !eq.location) continue;
            NSString *k = [ln substringToIndex:eq.location];
            NSString *v = [ln substringFromIndex:eq.location + 1];
            if (!getenv(k.UTF8String)) {
                tracked_setenv(k.UTF8String, v.UTF8String, 0);
            }
        }
    }
}

static BOOL cartridge_exists_on_disk(NSString *titleID) {
    if (!valid_title_id(titleID)) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = documents_dir();
    NSString *gameDir = [[doc stringByAppendingPathComponent:@(NX18_GAMES_REL_DIR)] stringByAppendingPathComponent:titleID];
    NSString *metaPath = [gameDir stringByAppendingPathComponent:@(NX18_CARTRIDGE_META_FILE)];
    if ([fm fileExistsAtPath:metaPath]) return YES;

    NSString *fwName = [NSString stringWithFormat:@"Game_%@.framework", titleID];
    NSString *binName = [NSString stringWithFormat:@"Game_%@", titleID];
    NSString *fwRel = [fwName stringByAppendingPathComponent:binName];
    if ([fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:fwRel]]) return YES;

    NSString *bundleFwPath = [[NSBundle.mainBundle.privateFrameworksPath ?: @"" stringByAppendingPathComponent:fwName]
                              stringByAppendingPathComponent:binName];
    return [fm fileExistsAtPath:bundleFwPath];
}

static UIWindow *resolve_primary_window(UIWindowScene **outScene) {
    if (g_primary_window && g_primary_scene) {
        if (outScene) *outScene = g_primary_scene;
        return g_primary_window;
    }
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (![ws.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) continue;
        UIWindow *win = nil;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow) { win = w; break; }
        }
        if (!win) win = ws.windows.firstObject;
        if (win) {
            if (outScene) *outScene = ws;
            return win;
        }
    }
    return nil;
}

static int read_macho_uuid(const char *path, uint8_t out_uuid[16]) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    struct mach_header_64 mh;
    if (pread(fd, &mh, sizeof(mh), 0) != (ssize_t)sizeof(mh) || mh.magic != MH_MAGIC_64) {
        close(fd);
        return 0;
    }
    if (mh.sizeofcmds == 0 || mh.sizeofcmds > (4u * 1024u * 1024u)) {
        close(fd);
        return 0;
    }
    uint8_t *cmds = (uint8_t *)malloc(mh.sizeofcmds);
    if (!cmds) {
        close(fd);
        return 0;
    }
    int found = 0;
    if (pread(fd, cmds, mh.sizeofcmds, (off_t)sizeof(mh)) == (ssize_t)mh.sizeofcmds) {
        uint32_t pos = 0;
        for (uint32_t i = 0; i < mh.ncmds && pos + sizeof(struct load_command) <= mh.sizeofcmds; i++) {
            struct load_command lc;
            memcpy(&lc, cmds + pos, sizeof(lc));
            if (lc.cmdsize < sizeof(struct load_command) || pos + lc.cmdsize > mh.sizeofcmds) break;
            if (lc.cmd == LC_UUID && lc.cmdsize >= sizeof(struct uuid_command)) {
                struct uuid_command uc;
                memcpy(&uc, cmds + pos, sizeof(uc));
                memcpy(out_uuid, uc.uuid, 16);
                found = 1;
                break;
            }
            pos += lc.cmdsize;
        }
    }
    free(cmds);
    close(fd);
    return found;
}

static int parse_uuid_string(NSString *uuidStr, uint8_t out_uuid[16]) {
    if (![uuidStr isKindOfClass:NSString.class]) return 0;
    uint8_t bytes[16];
    int n = 0;
    int hi = -1;
    for (NSUInteger i = 0; i < uuidStr.length; i++) {
        unichar c = [uuidStr characterAtIndex:i];
        if (c == '-') continue;
        int v = -1;
        if (c >= '0' && c <= '9') v = (int)(c - '0');
        else if (c >= 'a' && c <= 'f') v = (int)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v = (int)(c - 'A' + 10);
        else return 0;
        if (hi < 0) {
            hi = v;
        } else {
            if (n >= 16) return 0;
            bytes[n++] = (uint8_t)((hi << 4) | v);
            hi = -1;
        }
    }
    if (n != 16 || hi >= 0) return 0;
    memcpy(out_uuid, bytes, 16);
    return 1;
}

/// Returns 1 if the Mach-O at `path` is unsigned, unreadable, or signed ad-hoc (`CS_ADHOC` = 0x2).
/// Returns 0 if it carries a real (non-ad-hoc) CodeDirectory signature.
static int is_macho_adhoc_or_unsigned(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 1;
    struct mach_header_64 mh;
    if (pread(fd, &mh, sizeof(mh), 0) != (ssize_t)sizeof(mh) || mh.magic != MH_MAGIC_64) {
        close(fd);
        return 1;
    }
    if (mh.sizeofcmds == 0 || mh.sizeofcmds > (4u * 1024u * 1024u)) {
        close(fd);
        return 1;
    }
    uint8_t *cmds = (uint8_t *)malloc(mh.sizeofcmds);
    if (!cmds) {
        close(fd);
        return 1;
    }
    uint32_t sig_off = 0, sig_size = 0;
    if (pread(fd, cmds, mh.sizeofcmds, (off_t)sizeof(mh)) == (ssize_t)mh.sizeofcmds) {
        uint32_t pos = 0;
        for (uint32_t i = 0; i < mh.ncmds && pos + sizeof(struct load_command) <= mh.sizeofcmds; i++) {
            struct load_command lc;
            memcpy(&lc, cmds + pos, sizeof(lc));
            if (lc.cmdsize < sizeof(struct load_command) || pos + lc.cmdsize > mh.sizeofcmds) break;
            if (lc.cmd == LC_CODE_SIGNATURE && lc.cmdsize >= sizeof(struct linkedit_data_command)) {
                struct linkedit_data_command ldc;
                memcpy(&ldc, cmds + pos, sizeof(ldc));
                sig_off = ldc.dataoff;
                sig_size = ldc.datasize;
                break;
            }
            pos += lc.cmdsize;
        }
    }
    free(cmds);
    if (sig_off == 0 || sig_size < 12) {
        close(fd);
        return 1;
    }

    uint32_t sb_hdr[3];
    if (pread(fd, sb_hdr, sizeof(sb_hdr), (off_t)sig_off) != (ssize_t)sizeof(sb_hdr)) {
        close(fd);
        return 1;
    }
    uint32_t sb_magic = OSSwapBigToHostInt32(sb_hdr[0]);
    uint32_t sb_count = OSSwapBigToHostInt32(sb_hdr[2]);
    if (sb_magic != 0xFADE0CC0u || sb_count == 0 || sb_count > 64) {
        close(fd);
        return 1;
    }

    int is_adhoc = 1;
    for (uint32_t i = 0; i < sb_count; i++) {
        uint32_t idx_entry[2];
        off_t entry_off = (off_t)sig_off + 12 + (off_t)(i * 8);
        if (pread(fd, idx_entry, sizeof(idx_entry), entry_off) != (ssize_t)sizeof(idx_entry)) break;
        uint32_t slot_type = OSSwapBigToHostInt32(idx_entry[0]);
        uint32_t slot_off = OSSwapBigToHostInt32(idx_entry[1]);
        if (slot_type == 0) { // CSSLOT_CODEDIRECTORY
            uint32_t cd_hdr[4];
            if (slot_off <= sig_size && sig_size - slot_off >= sizeof(cd_hdr) &&
                pread(fd, cd_hdr, sizeof(cd_hdr), (off_t)sig_off + (off_t)slot_off) == (ssize_t)sizeof(cd_hdr)) {
                uint32_t cd_magic = OSSwapBigToHostInt32(cd_hdr[0]);
                uint32_t cd_flags = OSSwapBigToHostInt32(cd_hdr[3]);
                if (cd_magic == 0xFADE0C02u) {
                    is_adhoc = (cd_flags & 0x2u) ? 1 : 0;
                }
            }
            break;
        }
    }
    close(fd);
    return is_adhoc;
}

static void mark_cartridge_signed_mode_adhoc(NSString *gameDir) {
    if (!gameDir.length) return;
    NSString *metaPath = [gameDir stringByAppendingPathComponent:@(NX18_CARTRIDGE_META_FILE)];
    NSData *data = [NSData dataWithContentsOfFile:metaPath];
    if (!data.length) return;
    NSError *err = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data
                                                options:NSJSONReadingMutableContainers
                                                  error:&err];
    if (![parsed isKindOfClass:NSMutableDictionary.class]) return;
    NSMutableDictionary *dict = (NSMutableDictionary *)parsed;
    dict[@"signed_mode"] = @"adhoc";
    NSData *updated = [NSJSONSerialization dataWithJSONObject:dict
                                                      options:(NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys)
                                                        error:&err];
    if (updated.length) {
        [updated writeToFile:metaPath options:NSDataWritingAtomic error:&err];
        fprintf(stderr, "beam-ios boot: self-healed %s signed_mode -> adhoc after code-signature dlopen failure\n",
                gameDir.lastPathComponent.UTF8String);
    }
}

static BOOL pso_manifest_has_prewarm_rows(NSString *path) {
    FILE *fp = fopen(path.fileSystemRepresentation, "r");
    if (!fp) return NO;
    char buf[512];
    BOOL found = NO;
    BOOL atLineStart = YES;
    while (fgets(buf, (int)sizeof(buf), fp)) {
        size_t len = strlen(buf);
        if (atLineStart && len >= 2 && buf[1] == '\t' &&
            (buf[0] == 'R' || buf[0] == 'C' || buf[0] == 'M')) {
            found = YES;
            break;
        }
        atLineStart = (len > 0 && buf[len - 1] == '\n');
    }
    fclose(fp);
    return found;
}

static void sync_installed_cartridge_dm_files(NSString *titleID, NSString *gameDir, NSString *dmDir, NSString *profilePath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *resRoot = NSBundle.mainBundle.resourcePath;
    if (!resRoot.length) return;

    // 1. Sync registered dm/profile.json from WidgetSeed/bundled_profiles.json, preserving linked modules.
    NSString *catalogPath = [resRoot stringByAppendingPathComponent:@"WidgetSeed/bundled_profiles.json"];
    NSData *catData = [NSData dataWithContentsOfFile:catalogPath];
    if (catData.length > 0) {
        id parsed = [NSJSONSerialization JSONObjectWithData:catData options:0 error:nil];
        if ([parsed isKindOfClass:NSDictionary.class]) {
            NSDictionary *games = parsed[@"games"];
            NSDictionary *entry = [games isKindOfClass:NSDictionary.class] ? games[titleID] : nil;
            NSString *unsup = [entry isKindOfClass:NSDictionary.class] && [entry[@"unsupported"] isKindOfClass:NSString.class]
                ? entry[@"unsupported"] : @"";
            NSDictionary *regProfile = [entry isKindOfClass:NSDictionary.class] && [entry[@"profile"] isKindOfClass:NSDictionary.class]
                ? entry[@"profile"] : nil;
            if (regProfile && unsup.length == 0) {
                NSDictionary *existingProfile = nil;
                NSData *exData = [NSData dataWithContentsOfFile:profilePath];
                if (exData.length > 0) {
                    id exObj = [NSJSONSerialization JSONObjectWithData:exData options:0 error:nil];
                    if ([exObj isKindOfClass:NSDictionary.class]) {
                        existingProfile = exObj;
                    }
                }
                NSMutableDictionary *merged = [regProfile mutableCopy];
                NSArray *exMods = existingProfile && [existingProfile[@"modules"] isKindOfClass:NSArray.class]
                    ? existingProfile[@"modules"] : nil;
                if (exMods.count > 0) {
                    merged[@"modules"] = exMods;
                    merged[@"nmod"] = @(exMods.count);
                }
                merged[@"id"] = titleID;
                if (!existingProfile || ![existingProfile isEqualToDictionary:merged]) {
                    NSError *serErr = nil;
                    NSData *outData = [NSJSONSerialization dataWithJSONObject:merged
                                                                      options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                                        error:&serErr];
                    if (outData.length > 0 && !serErr) {
                        [fm createDirectoryAtPath:[profilePath stringByDeletingLastPathComponent]
                      withIntermediateDirectories:YES attributes:nil error:nil];
                        if ([outData writeToFile:profilePath options:NSDataWritingAtomic error:nil]) {
                            fprintf(stderr, "beam-ios boot: synced registered profile.json for %s\n", titleID.UTF8String);
                        }
                    }
                }
            }
        }
    }

    // 2. Auto-stage missing or G/K-only dm/pso_manifest.tsv from OfflineShaders/pso_seeds/<TID>.tsv.gz.
    NSString *psoDest = [dmDir stringByAppendingPathComponent:@"pso_manifest.tsv"];
    if (![fm fileExistsAtPath:psoDest] || !pso_manifest_has_prewarm_rows(psoDest)) {
        NSString *seedRel = [NSString stringWithFormat:@"OfflineShaders/pso_seeds/%@.tsv.gz", titleID];
        NSString *seedGz = [resRoot stringByAppendingPathComponent:seedRel];
        if ([fm fileExistsAtPath:seedGz]) {
            [fm createDirectoryAtPath:dmDir withIntermediateDirectories:YES attributes:nil error:nil];
            gzFile gz = gzopen(seedGz.fileSystemRepresentation, "rb");
            if (gz) {
                NSString *tmpPath = [dmDir stringByAppendingPathComponent:@".pso_manifest.tsv.tmp"];
                int outFd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
                BOOL ok = (outFd >= 0);
                uint8_t buf[65536];
                while (ok) {
                    int n = gzread(gz, buf, (unsigned int)sizeof(buf));
                    if (n == 0) break;
                    if (n < 0) {
                        ok = NO;
                        break;
                    }
                    ssize_t off = 0;
                    while (off < n) {
                        ssize_t w = write(outFd, buf + off, (size_t)(n - off));
                        if (w <= 0) { ok = NO; break; }
                        off += w;
                    }
                }
                int gzErrNum = Z_OK;
                gzerror(gz, &gzErrNum);
                int closeRc = gzclose(gz);
                if (outFd >= 0) close(outFd);
                if (ok && gzErrNum == Z_OK && closeRc == Z_OK) {
                    if (rename(tmpPath.fileSystemRepresentation, psoDest.fileSystemRepresentation) == 0) {
                        fprintf(stderr, "beam-ios boot: staged bundled pso_manifest.tsv for %s\n", titleID.UTF8String);
                    } else {
                        unlink(tmpPath.fileSystemRepresentation);
                    }
                } else {
                    unlink(tmpPath.fileSystemRepresentation);
                }
            }
        }
    }

    // 3. Self-heal missing, empty, or generic-stub dm/launcher.json via embedded settings.py + settings.tsv.
    if (launcher_json_needs_self_heal(dmDir) && nx18_offline_shaders_available()) {
        NSString *offlineRes = [resRoot stringByAppendingPathComponent:@"OfflineShaders"];
        char errBuf[512] = {0};
        int lrc = nx18_ios_refresh_launcher_json(
            titleID.UTF8String,
            gameDir.fileSystemRepresentation,
            dmDir.fileSystemRepresentation,
            offlineRes.fileSystemRepresentation,
            errBuf,
            sizeof(errBuf)
        );
        if (lrc == 0) {
            fprintf(stderr, "beam-ios boot: self-healed dm/launcher.json for %s\n", titleID.UTF8String);
        } else {
            fprintf(stderr, "[RED] beam-ios boot: failed to self-heal dm/launcher.json for %s: %s\n",
                    titleID.UTF8String, errBuf[0] ? errBuf : "unknown error");
        }
    }
}

static int prepare_cartridge_gameplay(NSString *titleID, BOOL skipGate, int programIdx) {
    if (!valid_title_id(titleID)) {
        snprintf(g_boot_diag, sizeof g_boot_diag, "invalid title_id");
        return 0;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = documents_dir();
    snprintf(g_active_title_id, sizeof g_active_title_id, "%s", titleID.UTF8String);
    g_boot_diag[0] = '\0';

    NSString *gamesRoot = [doc stringByAppendingPathComponent:@(NX18_GAMES_REL_DIR)];
    NSString *gameDir = [gamesRoot stringByAppendingPathComponent:titleID];
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    NSString *docProfilePath = [gameDir stringByAppendingPathComponent:@(NX18_PROFILE_JSON_REL)];
    NSString *standaloneTID = detect_standalone_bundle_title_id();
    BOOL useBundlePayload = (![fm fileExistsAtPath:docProfilePath] &&
                             standaloneTID &&
                             [standaloneTID isEqualToString:titleID]);
    NSString *payloadRoot = useBundlePayload ? bundlePath : gameDir;
    redirect_stderr_to_game_log(gameDir);

    NSString *fwName = [NSString stringWithFormat:@"Game_%@.framework", titleID];
    NSString *binName = [NSString stringWithFormat:@"Game_%@", titleID];
    NSString *fwRel = [fwName stringByAppendingPathComponent:binName];

    NSString *docFwPath = [gameDir stringByAppendingPathComponent:fwRel];
    NSString *bundleFwPath = [[NSBundle.mainBundle.privateFrameworksPath ?: @"" stringByAppendingPathComponent:fwName]
                              stringByAppendingPathComponent:binName];
    BOOL docExists = [fm fileExistsAtPath:docFwPath];
    BOOL bundleExists = [fm fileExistsAtPath:bundleFwPath];
    NSString *chosenFwPath = nil;
    if (docExists && bundleExists && is_macho_adhoc_or_unsigned(docFwPath.fileSystemRepresentation)) {
        uint8_t doc_uuid[16], bundle_uuid[16];
        if (read_macho_uuid(docFwPath.fileSystemRepresentation, doc_uuid) &&
            read_macho_uuid(bundleFwPath.fileSystemRepresentation, bundle_uuid) &&
            memcmp(doc_uuid, bundle_uuid, 16) == 0) {
            chosenFwPath = bundleFwPath;
        } else {
            chosenFwPath = docFwPath;
        }
    } else if (docExists) {
        chosenFwPath = docFwPath;
    } else if (bundleExists) {
        chosenFwPath = bundleFwPath;
    }

    if (!chosenFwPath) {
        snprintf(g_boot_diag, sizeof g_boot_diag,
                 "Cartridge framework %s not found in Documents/Games/%s/ or <App>/Frameworks/",
                 fwRel.UTF8String, titleID.UTF8String);
        fprintf(stderr, "[RED] beam-ios boot: %s\n", g_boot_diag);
        restore_gameplay_env_and_state();
        g_gameplay_mode = 0;
        g_boot_ok = 0;
        return 0;
    }

    NSString *firstDocDlerr = nil;
    dlerror();
    g_cartridge_dlhandle = dlopen(chosenFwPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!g_cartridge_dlhandle && chosenFwPath == docFwPath) {
        const char *e1 = dlerror();
        if (e1) firstDocDlerr = [NSString stringWithUTF8String:e1];
    }
    if (!g_cartridge_dlhandle &&
        chosenFwPath == docFwPath &&
        [fm fileExistsAtPath:bundleFwPath]) {
        uint8_t doc_uuid[16], bundle_uuid[16];
        if (read_macho_uuid(docFwPath.fileSystemRepresentation, doc_uuid) &&
            read_macho_uuid(bundleFwPath.fileSystemRepresentation, bundle_uuid) &&
            memcmp(doc_uuid, bundle_uuid, 16) == 0) {
            dlerror();
            void *fallback_handle = dlopen(bundleFwPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
            if (fallback_handle) {
                g_cartridge_dlhandle = fallback_handle;
                chosenFwPath = bundleFwPath;
            }
        }
    }
    if (!g_cartridge_dlhandle) {
        const char *dlerr = dlerror();
        NSString *errText = dlerr ? [NSString stringWithUTF8String:dlerr] : firstDocDlerr;
        if (chosenFwPath == docFwPath) {
            NSString *docErr = firstDocDlerr.length ? firstDocDlerr : errText;
            if (docErr.length > 0 &&
                ([docErr rangeOfString:@"code signature" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [docErr rangeOfString:@"not valid" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                mark_cartridge_signed_mode_adhoc(gameDir);
            }
        }
        snprintf(g_boot_diag, sizeof g_boot_diag, "dlopen(%s) failed: %s",
                 fwRel.UTF8String, errText.UTF8String ?: "unknown error");
        fprintf(stderr, "[RED] beam-ios boot: %s\n", g_boot_diag);
        restore_gameplay_env_and_state();
        g_gameplay_mode = 0;
        g_boot_ok = 0;
        return 0;
    }

    const struct mach_header_64 *mh = find_loaded_mach_header(chosenFwPath, fwRel);
    if (!mh) {
        snprintf(g_boot_diag, sizeof g_boot_diag, "could not resolve mach_header_64 for %s", fwRel.UTF8String);
        fprintf(stderr, "[RED] beam-ios boot: %s\n", g_boot_diag);
        dlclose(g_cartridge_dlhandle);
        g_cartridge_dlhandle = NULL;
        restore_gameplay_env_and_state();
        g_gameplay_mode = 0;
        g_boot_ok = 0;
        return 0;
    }

    dm_set_game_image_header(mh);

    NSString *progSub = programIdx > 0 ? [NSString stringWithFormat:@"p%d", programIdx] : nil;
    NSString *dmDir = [payloadRoot stringByAppendingPathComponent:@"dm"];
    NSString *mslDir = [payloadRoot stringByAppendingPathComponent:@"msl"];
    if (progSub) {
        dmDir = [dmDir stringByAppendingPathComponent:progSub];
        mslDir = [mslDir stringByAppendingPathComponent:progSub];
    }

    NSString *profilePath = nil;
    if (progSub) {
        NSString *progProfile = [dmDir stringByAppendingPathComponent:@"profile.json"];
        if ([fm fileExistsAtPath:progProfile]) {
            profilePath = progProfile;
        }
    }
    if (!profilePath) {
        profilePath = [payloadRoot stringByAppendingPathComponent:@(NX18_PROFILE_JSON_REL)];
    }
    if (!useBundlePayload) {
        sync_installed_cartridge_dm_files(titleID, gameDir, dmDir, profilePath);
    }

    // Populate active game display name & version from cartridge.json / profile.json for in-game menu & runtime context.
    NSString *resolvedGameName = nil;
    NSString *resolvedGameVersion = nil;
    NSData *metaData = [NSData dataWithContentsOfFile:[gameDir stringByAppendingPathComponent:@(NX18_CARTRIDGE_META_FILE)]];
    if (metaData.length > 0) {
        id metaObj = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil];
        if ([metaObj isKindOfClass:NSDictionary.class]) {
            if ([metaObj[@"name"] isKindOfClass:NSString.class] && [metaObj[@"name"] length] > 0) {
                resolvedGameName = metaObj[@"name"];
            }
            if ([metaObj[@"version"] isKindOfClass:NSString.class] && [metaObj[@"version"] length] > 0) {
                resolvedGameVersion = metaObj[@"version"];
            }
        }
    }
    if (!resolvedGameName.length && [fm fileExistsAtPath:profilePath]) {
        NSData *pData = [NSData dataWithContentsOfFile:profilePath];
        id pObj = pData.length ? [NSJSONSerialization JSONObjectWithData:pData options:0 error:nil] : nil;
        if ([pObj isKindOfClass:NSDictionary.class] && [pObj[@"name"] isKindOfClass:NSString.class] && [pObj[@"name"] length] > 0) {
            resolvedGameName = pObj[@"name"];
        }
    }
    snprintf(g_active_game_name, sizeof g_active_game_name, "%s", (resolvedGameName.length ? resolvedGameName : titleID).UTF8String);
    snprintf(g_active_game_version, sizeof g_active_game_version, "%s", (resolvedGameVersion.length ? resolvedGameVersion : @"").UTF8String);
    [NSUserDefaults.standardUserDefaults setObject:titleID forKey:@"nx18.beam.lastSelectedTitleID"];
    if ([fm fileExistsAtPath:profilePath]) {
        int prc = dm_runtime_profile_load(profilePath.fileSystemRepresentation);
        if (prc != 0) {
            snprintf(g_boot_diag, sizeof g_boot_diag, "dm_runtime_profile_load returned %d", prc);
            fprintf(stderr, "[RED] beam-ios boot: %s\n", g_boot_diag);
            dm_set_game_image_header(NULL);
            dlclose(g_cartridge_dlhandle);
            g_cartridge_dlhandle = NULL;
            restore_gameplay_env_and_state();
            g_gameplay_mode = 0;
            g_boot_ok = 0;
            return 0;
        }
    } else {
        fprintf(stderr, "beam-ios boot: warning: %s missing\n", profilePath.UTF8String);
    }

    NSString *saveDir = [gameDir stringByAppendingPathComponent:@"save"];
    NSString *tempDir = [gameDir stringByAppendingPathComponent:@"temp"];
    NSString *cheatsDir = [gameDir stringByAppendingPathComponent:@"cheats"];
    NSString *capturesDir = [gameDir stringByAppendingPathComponent:@"captures"];
    NSString *aocDir = [payloadRoot stringByAppendingPathComponent:@"aoc"];
    NSString *psoDir = [payloadRoot stringByAppendingPathComponent:@"pso"];
    NSString *psoArchiveDir = [gameDir stringByAppendingPathComponent:@"pso_archive"];
    NSString *fontDir = [dmDir stringByAppendingPathComponent:@"font"];
    NSString *htmlDir = [payloadRoot stringByAppendingPathComponent:@"html"];

    for (NSString *dir in @[saveDir, tempDir, cheatsDir, capturesDir, psoArchiveDir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    NSString *romfsPath = locate_cartridge_romfs(payloadRoot, progSub);
    if (useBundlePayload && ![fm fileExistsAtPath:romfsPath]) {
        NSString *docRomfs = locate_cartridge_romfs(gameDir, progSub);
        if ([fm fileExistsAtPath:docRomfs]) {
            romfsPath = docRomfs;
        }
    }
    NSString *shmapPath = [dmDir stringByAppendingPathComponent:@"shader_map.tsv"];

    // Export active game metadata & NX 18 Player Profile before env.txt defaults.
    tracked_setenv("DM_TITLE_ID", titleID.UTF8String, 1);
    tracked_setenv("DM_GAME_NAME", g_active_game_name, 1);
    if (g_active_game_version[0]) {
        tracked_setenv("DM_GAME_VERSION", g_active_game_version, 1);
    } else {
        tracked_unsetenv("DM_GAME_VERSION");
    }
    tracked_setenv("DM_CAPTURES_DIR", capturesDir.fileSystemRepresentation, 1);
    NSString *friendsDir = [doc stringByAppendingPathComponent:@"Friends"];
    tracked_setenv("DM_FRIENDS_FILE", [friendsDir stringByAppendingPathComponent:@"guest_friends.tsv"].fileSystemRepresentation, 1);
    tracked_setenv("DM_SOCIAL_BRIDGE_FILE", [friendsDir stringByAppendingPathComponent:@"ingame_bridge.json"].fileSystemRepresentation, 1);
    tracked_setenv("DM_SOCIAL_OUTBOX_FILE", [friendsDir stringByAppendingPathComponent:@"ingame_outbox.jsonl"].fileSystemRepresentation, 1);
    save_env_key_once("DM_NICK");
    save_env_key_once("DM_PROFILE_IMAGE");
    save_env_key_once("DM_MII_DB");
    save_env_key_once("DM_MII_MODEL_DIR");
    dm_profile_env();

    // Apply per-game Gate overrides & explicit Console multiplayer prefs before env.txt defaults so env.txt works for standalone IPAs.
    apply_saved_launcher_env(titleID, dmDir);
    apply_saved_hud_choice_if_needed(titleID);
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *ztDir = [doc stringByAppendingPathComponent:@"ZeroTier"];

    if (g_active_game_name[0]) {
        tracked_setenv("DM_GAME_NAME", g_active_game_name, 1);
    }

    // USB-C TV Mode: auto-select Docked mode when an external display scene is connected (default ON).
    // Also re-evaluated once scenes connect in BeamIOSAppDelegate / BeamIOSSceneDelegate for cold boots.
    apply_tv_autodocked_if_needed();

    // Precedence: one-shot join override (consumed immediately) -> per-game override -> global Console multiplayer setting -> env.txt fallback.
    NSString *oneShotMode = [[ud stringForKey:@"nx18.multiplayer.oneshot.mode"] lowercaseString];
    NSString *oneShotNet = [ud stringForKey:@"nx18.multiplayer.oneshot.net"];
    NSString *oneShotPeer = [ud stringForKey:@"nx18.multiplayer.oneshot.peer"];
    if (oneShotMode.length > 0) {
        [ud removeObjectForKey:@"nx18.multiplayer.oneshot.mode"];
        [ud removeObjectForKey:@"nx18.multiplayer.oneshot.net"];
        [ud removeObjectForKey:@"nx18.multiplayer.oneshot.peer"];
    }

    NSString *gameModeKey = [NSString stringWithFormat:@"nx18.multiplayer.game.%@.mode", titleID.uppercaseString];
    NSString *perGameMode = [[ud stringForKey:gameModeKey] lowercaseString];
    NSString *rawSelected = oneShotMode.length > 0 ? oneShotMode : (perGameMode.length > 0 ? perGameMode : nil);
    id explicitModeObj = [ud objectForKey:@"nx18.multiplayer.mode"];

    if (rawSelected != nil || explicitModeObj != nil) {
        NSString *rawMPMode = rawSelected ?: ([[ud stringForKey:@"nx18.multiplayer.mode"] lowercaseString] ?: @"off");
        BOOL forceAWDL = [rawMPMode isEqualToString:@"awdl"];
        NSString *mpMode = ([rawMPMode isEqualToString:@"lan"] || forceAWDL) ? @"lan" :
                           (([rawMPMode isEqualToString:@"zerotier"] || [rawMPMode isEqualToString:@"zt"]) ? @"zerotier" : @"off");
        tracked_setenv("DM_NET_MODE", mpMode.UTF8String, 1);

        if ([mpMode isEqualToString:@"lan"] && (forceAWDL || (!rawSelected && [ud boolForKey:@"nx18.multiplayer.preferAppleP2P"]))) {
            tracked_setenv("DM_APPLE_P2P", "force", 1);
        } else {
            tracked_unsetenv("DM_APPLE_P2P");
        }

        if ([mpMode isEqualToString:@"zerotier"]) {
            NSString *rawNetID = (oneShotNet.length > 0 ? oneShotNet : [ud stringForKey:@"nx18.multiplayer.ztNetworkID"]) ?: @"";
            NSString *cleanNetID = [[[rawNetID stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                                     stringByReplacingOccurrencesOfString:@"-" withString:@""]
                                    stringByReplacingOccurrencesOfString:@" " withString:@""].lowercaseString;
            BOOL validHex16 = (cleanNetID.length == 16);
            for (NSUInteger i = 0; validHex16 && i < 16; i++) {
                unichar c = [cleanNetID characterAtIndex:i];
                if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) validHex16 = NO;
            }
            if (validHex16) {
                tracked_setenv("DM_ZT_NETWORK_ID", cleanNetID.UTF8String, 1);
            } else {
                tracked_unsetenv("DM_ZT_NETWORK_ID");
            }
            [fm createDirectoryAtPath:ztDir
          withIntermediateDirectories:YES
                           attributes:@{NSFilePosixPermissions: @(0700)}
                                error:nil];
            [[NSURL fileURLWithPath:ztDir] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
            tracked_setenv("DM_ZT_STORAGE_DIR", ztDir.fileSystemRepresentation, 1);
        } else {
            tracked_unsetenv("DM_ZT_NETWORK_ID");
            tracked_unsetenv("DM_ZT_STORAGE_DIR");
        }

        NSString *rawPeers = [(oneShotPeer.length > 0 ? oneShotPeer : [ud stringForKey:@"nx18.multiplayer.ldnPeers"])
                              stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        if (![mpMode isEqualToString:@"off"] && rawPeers.length > 0) {
            tracked_setenv("DM_LDN_PEERS", rawPeers.UTF8String, 1);
        } else {
            tracked_unsetenv("DM_LDN_PEERS");
        }
    }
    load_cartridge_env_files(payloadRoot, dmDir);
    if (!getenv("DM_NET_MODE")) {
        tracked_setenv("DM_NET_MODE", "off", 0);
    }
    apply_lean_env_defaults();

    NSString *bundleNXPath = [bundlePath stringByAppendingPathComponent:@"cartridge.nx"];
    NSString *extBookmarkPath = [gameDir stringByAppendingPathComponent:@"nx_external_bookmark.json"];
    if (useBundlePayload && [fm fileExistsAtPath:bundleNXPath]) {
        tracked_unsetenv("DM_NX_ARCHIVE_OVERRIDE");
        tracked_setenv("DM_NX_ALLOWED_ROOT", bundlePath.fileSystemRepresentation, 1);
    } else if ([fm fileExistsAtPath:extBookmarkPath]) {
        NSData *bmJSON = [NSData dataWithContentsOfFile:extBookmarkPath];
        NSDictionary *bmObj = bmJSON ? [NSJSONSerialization JSONObjectWithData:bmJSON options:0 error:nil] : nil;
        NSString *b64 = [bmObj isKindOfClass:NSDictionary.class] ? bmObj[@"bookmark_base64"] : nil;
        NSString *volName = [bmObj isKindOfClass:NSDictionary.class] ? bmObj[@"volume_name"] : nil;
        NSString *fileName = [bmObj isKindOfClass:NSDictionary.class] ? bmObj[@"file_name"] : nil;
        NSData *bdata = ([b64 isKindOfClass:NSString.class] && b64.length > 0)
            ? [[NSData alloc] initWithBase64EncodedString:b64 options:0]
            : nil;
        BOOL stale = NO;
        NSError *resolveErr = nil;
        NSURL *extURL = bdata
            ? [NSURL URLByResolvingBookmarkData:bdata options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&resolveErr]
            : nil;
        if (extURL && [extURL startAccessingSecurityScopedResource]) {
            g_active_external_nx_url = extURL;
        }
        if (!extURL || ![fm isReadableFileAtPath:extURL.path]) {
            const char *dispFile = ([fileName isKindOfClass:NSString.class] && fileName.length) ? fileName.UTF8String : "Virtual Cart";
            const char *dispVol = ([volName isKindOfClass:NSString.class] && volName.length) ? volName.UTF8String : "External Storage";
            snprintf(g_boot_diag, sizeof g_boot_diag,
                     "External Virtual Cart '%s' on '%s' is not connected. Reconnect your external drive and try again.",
                     dispFile, dispVol);
            fprintf(stderr, "[RED] beam-ios boot: %s\n", g_boot_diag);
            dm_set_game_image_header(NULL);
            dlclose(g_cartridge_dlhandle);
            g_cartridge_dlhandle = NULL;
            restore_gameplay_env_and_state();
            g_gameplay_mode = 0;
            g_boot_ok = 0;
            return 0;
        }
        if (stale) {
            NSData *refreshed = [extURL bookmarkDataWithOptions:NSURLBookmarkCreationMinimalBookmark
                                 includingResourceValuesForKeys:nil
                                                  relativeToURL:nil
                                                          error:nil];
            if (refreshed) {
                NSMutableDictionary *updated = [bmObj mutableCopy];
                updated[@"bookmark_base64"] = [refreshed base64EncodedStringWithOptions:0];
                updated[@"last_resolved_path"] = extURL.path;
                NSData *outData = [NSJSONSerialization dataWithJSONObject:updated options:NSJSONWritingPrettyPrinted error:nil];
                if (outData) [outData writeToFile:extBookmarkPath atomically:YES];
            }
        }
        tracked_setenv("DM_NX_ARCHIVE_OVERRIDE", extURL.path.fileSystemRepresentation, 1);
        tracked_setenv("DM_NX_ALLOWED_ROOT", extURL.path.fileSystemRepresentation, 1);
        tracked_setenv("DM_ROMFS_PREFETCH_DEPTH", "3", 1);
    } else {
        tracked_unsetenv("DM_NX_ARCHIVE_OVERRIDE");
        tracked_unsetenv("DM_ROMFS_PREFETCH_DEPTH");
        tracked_setenv("DM_NX_ALLOWED_ROOT", gamesRoot.fileSystemRepresentation, 1);
    }
    NSString *modOverlay = prepare_active_mod_overlay(gameDir);
    if (modOverlay.length > 0) {
        tracked_setenv("DM_ROMFS_OVERLAY", modOverlay.fileSystemRepresentation, 1);
    } else {
        tracked_unsetenv("DM_ROMFS_OVERLAY");
    }
    tracked_setenv("DM_ROMFS", romfsPath.fileSystemRepresentation, 1);
    tracked_setenv("DM_MSL_DIR", mslDir.fileSystemRepresentation, 1);
    tracked_setenv("DM_NVN_SHMAP", shmapPath.fileSystemRepresentation, 1);
    tracked_setenv("DM_SAVE", saveDir.fileSystemRepresentation, 1);
    tracked_setenv("DM_TEMP", tempDir.fileSystemRepresentation, 1);
    tracked_setenv("DM_CHEATS", cheatsDir.fileSystemRepresentation, 1);
    tracked_setenv("DM_APP_DM", dmDir.fileSystemRepresentation, 1);
    tracked_setenv("DM_GUEST_FILE_DIR", NSTemporaryDirectory().fileSystemRepresentation, 0);

    if ([fm fileExistsAtPath:aocDir]) {
        tracked_setenv("DM_AOC_DIR", aocDir.fileSystemRepresentation, 1);
    } else {
        tracked_unsetenv("DM_AOC_DIR");
    }
    if ([fm fileExistsAtPath:psoDir]) {
        tracked_setenv("DM_PSO_BUNDLE", psoDir.fileSystemRepresentation, 1);
    } else {
        tracked_unsetenv("DM_PSO_BUNDLE");
    }
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:fontDir isDirectory:&isDir] && isDir) {
        tracked_setenv("DM_FONT_DIR", fontDir.fileSystemRepresentation, 0);
    } else {
        tracked_unsetenv("DM_FONT_DIR");
    }
    isDir = NO;
    if ([fm fileExistsAtPath:htmlDir isDirectory:&isDir] && isDir) {
        tracked_setenv("DM_HTML", htmlDir.fileSystemRepresentation, 0);
    } else {
        tracked_unsetenv("DM_HTML");
    }
    if (skipGate) {
        tracked_setenv("DM_LAUNCHER", "0", 1);
    } else {
        tracked_unsetenv("DM_LAUNCHER");
    }
    if (programIdx > 0) {
        tracked_setenv("DM_PROGRAM", [NSString stringWithFormat:@"%d", programIdx].UTF8String, 1);
        tracked_setenv("DM_EMBED_TAG", progSub.UTF8String, 1);
    } else {
        tracked_unsetenv("DM_PROGRAM");
        tracked_unsetenv("DM_EMBED_TAG");
    }

    // Exclude heavy non-save game artifacts and device-specific ZeroTier identity from iCloud backup.
    for (NSString *excl in @[romfsPath, mslDir, aocDir, psoDir, psoArchiveDir, tempDir, ztDir]) {
        if ([fm fileExistsAtPath:excl]) {
            [[NSURL fileURLWithPath:excl] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        }
    }

    if (!g_saved_cwd[0]) {
        getcwd(g_saved_cwd, sizeof g_saved_cwd);
    }
    chdir(gameDir.fileSystemRepresentation);
    for (int i = 0; i < g_argc; i++) {
        free(g_argv[i]);
        g_argv[i] = NULL;
    }
    g_argv[0] = strdup("dmhost");
    g_argv[1] = strdup(dmDir.fileSystemRepresentation);
    g_argc = 2;

    // Record playtime start only after all preflight/external-drive checks succeed so failed boots never log phantom playtime.
    [ud setObject:titleID.uppercaseString forKey:@"nx18.playtime.activeTitleID"];
    [ud setObject:(g_active_game_name[0] ? @(g_active_game_name) : titleID.uppercaseString) forKey:@"nx18.playtime.activeGameName"];
    [ud setDouble:NSDate.date.timeIntervalSince1970 forKey:@"nx18.playtime.activeStartedAt"];

    if (dm_memory_reports_start) dm_memory_reports_start();
    dm_host_preload_start(g_argc, g_argv);
    fprintf(stderr, "beam-ios boot: gameplay mode ready for %s (framework=%s, bundle=%d, skip_gate=%d, program=%d)\n",
            titleID.UTF8String, fwRel.UTF8String, useBundlePayload ? 1 : 0, skipGate ? 1 : 0, programIdx);

    g_gameplay_mode = 1;
    g_boot_ok = 1;
    return 1;
}

static int try_boot_active_cartridge(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = documents_dir();
    NSString *tokenPath = [doc stringByAppendingPathComponent:@(NX18_ACTIVE_CARTRIDGE_FILE)];
    if (![fm fileExistsAtPath:tokenPath]) {
        return 0;
    }

    NSData *tokenData = [NSData dataWithContentsOfFile:tokenPath];
    // Always remove the one-shot handoff token immediately so a crash or next launch returns cleanly to Console Mode.
    [fm removeItemAtPath:tokenPath error:nil];

    if (!tokenData.length) {
        snprintf(g_boot_diag, sizeof g_boot_diag, "active_cartridge.json was empty");
        return 0;
    }
    NSError *jsonErr = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:tokenData options:0 error:&jsonErr];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        snprintf(g_boot_diag, sizeof g_boot_diag, "active_cartridge.json parse error: %s",
                 jsonErr.localizedDescription.UTF8String ?: "invalid JSON");
        return 0;
    }

    NSDictionary *dict = (NSDictionary *)parsed;
    NSString *rawTID = [dict[@"title_id"] isKindOfClass:NSString.class] ? dict[@"title_id"] : @"";
    NSString *titleID = rawTID.uppercaseString;
    if (!valid_title_id(titleID)) {
        snprintf(g_boot_diag, sizeof g_boot_diag, "invalid title_id in active_cartridge.json");
        return 0;
    }

    BOOL skipGate = [dict[@"skip_gate"] isKindOfClass:NSNumber.class] ? [dict[@"skip_gate"] boolValue] : YES;
    int programIdx = [dict[@"program"] isKindOfClass:NSNumber.class] ? [dict[@"program"] intValue] : 0;

    return prepare_cartridge_gameplay(titleID, skipGate, programIdx);
}

/// Checks Documents/pending_refresh_launch.json written right before handing off to SideStore /
/// AltStore / Feather for 1-slot refresh. If the refreshed app bundle now contains the expected
/// cartridge framework UUID inside `<App>/Frameworks/` (within 30-min TTL), consumes the token
/// and boots straight into zero-overhead Gameplay Mode. Otherwise leaves the token intact so
/// Console Mode can open cleanly without error.
static int try_boot_pending_refresh_launch(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = documents_dir();
    NSString *tokenPath = [doc stringByAppendingPathComponent:@(NX18_PENDING_REFRESH_LAUNCH_FILE)];
    if (![fm fileExistsAtPath:tokenPath]) {
        return 0;
    }

    NSData *tokenData = [NSData dataWithContentsOfFile:tokenPath];
    if (!tokenData.length) {
        [fm removeItemAtPath:tokenPath error:nil];
        return 0;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:tokenData options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        [fm removeItemAtPath:tokenPath error:nil];
        return 0;
    }
    NSDictionary *dict = (NSDictionary *)parsed;
    NSString *rawTID = [dict[@"title_id"] isKindOfClass:NSString.class] ? dict[@"title_id"] : @"";
    NSString *titleID = rawTID.uppercaseString;
    NSString *expectedUUIDStr = [dict[@"expected_uuid"] isKindOfClass:NSString.class] ? dict[@"expected_uuid"] : @"";
    NSNumber *createdAtNum = [dict[@"created_at"] isKindOfClass:NSNumber.class] ? dict[@"created_at"] : nil;

    uint8_t expected_uuid[16];
    if (!valid_title_id(titleID) || !parse_uuid_string(expectedUUIDStr, expected_uuid) || !createdAtNum) {
        [fm removeItemAtPath:tokenPath error:nil];
        return 0;
    }

    double now = (double)time(NULL);
    double age = now - createdAtNum.doubleValue;
    if (age > NX18_PENDING_REFRESH_TTL_SECONDS || age < -300.0) {
        [fm removeItemAtPath:tokenPath error:nil];
        return 0;
    }

    NSString *fwName = [NSString stringWithFormat:@"Game_%@.framework", titleID];
    NSString *binName = [NSString stringWithFormat:@"Game_%@", titleID];
    NSString *bundleFwPath = [[NSBundle.mainBundle.privateFrameworksPath ?: @"" stringByAppendingPathComponent:fwName]
                              stringByAppendingPathComponent:binName];
    if (![fm fileExistsAtPath:bundleFwPath]) {
        // Refresh has not completed yet — keep token and open Console Mode cleanly.
        return 0;
    }

    uint8_t bundle_uuid[16];
    if (!read_macho_uuid(bundleFwPath.fileSystemRepresentation, bundle_uuid) ||
        memcmp(bundle_uuid, expected_uuid, 16) != 0) {
        // Embedded framework still has an older UUID — keep token and open Console Mode cleanly.
        return 0;
    }

    // Refreshed app bundle matches! Consume the one-shot token and launch straight into gameplay.
    [fm removeItemAtPath:tokenPath error:nil];
    BOOL skipGate = [dict[@"skip_gate"] isKindOfClass:NSNumber.class] ? [dict[@"skip_gate"] boolValue] : YES;
    int programIdx = [dict[@"program"] isKindOfClass:NSNumber.class] ? [dict[@"program"] intValue] : 0;
    return prepare_cartridge_gameplay(titleID, skipGate, programIdx);
}

static void *beam_boot_thread(void *p) {
    (void)p;
    static char alt[65536];
    stack_t ss = {.ss_sp = alt, .ss_size = sizeof alt};
    sigaltstack(&ss, 0);
    int rc = dm_main(g_argc, g_argv);
    fprintf(stderr, "beam-ios boot: dm_main returned %d\n", rc);
    return NULL;
}

void front_ios_boot(void) {
    static int once = 0;
    if (!g_boot_ok || once) return;
    once = 1;
    if (front_ios_audio_session) front_ios_audio_session();
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, 64u << 20);
    pthread_t t;
    if (pthread_create(&t, &a, beam_boot_thread, NULL) == 0) {
        pthread_detach(t);
    }
    pthread_attr_destroy(&a);
}

// Minimal native UIKit fallback used only if Gameplay Mode boots without a linked dynamic host
// (standalone build with HostBridgeWeak.c) or if dlopen failed. Uses zero SwiftUI / Console objects.
@interface BeamGameplayFallbackViewController : UIViewController
@end

int beam_ios_launch_cartridge_now(const char *title_id, int skip_gate, int program_index) {
    if (!title_id || strlen(title_id) != 16) return -1;
    NSString *tid = [[NSString stringWithUTF8String:title_id] uppercaseString];
    if (!valid_title_id(tid)) return -1;
    if (![NSThread isMainThread]) return -4;
    if (g_gameplay_mode) return -5;

    UIWindowScene *windowScene = nil;
    UIWindow *window = resolve_primary_window(&windowScene);
    if (!window || !windowScene) return -6;

    // Remove any stale one-shot token so the next cold launch returns cleanly to Console Mode.
    NSString *tokenPath = [documents_dir() stringByAppendingPathComponent:@(NX18_ACTIVE_CARTRIDGE_FILE)];
    [NSFileManager.defaultManager removeItemAtPath:tokenPath error:nil];

    // Notify Console Swift components synchronously to stop Bonjour discovery, polling, and GCController handlers.
    [NSNotificationCenter.defaultCenter postNotificationName:@"NX18BeamWillEnterGameplay" object:nil];

    // Tear down Console UI completely before loading the cartridge so zero SwiftUI views or caches remain resident.
    @autoreleasepool {
        UIViewController *oldRoot = window.rootViewController;
        if (oldRoot.presentedViewController) {
            [oldRoot dismissViewControllerAnimated:NO completion:nil];
        }
        UIViewController *blank = [[UIViewController alloc] init];
        blank.view.backgroundColor = UIColor.blackColor;
        window.rootViewController = blank;
        oldRoot = nil;
    }

    prepare_cartridge_gameplay(tid, skip_gate != 0, program_index);
    UIViewController *hostRoot = nil;
    if (g_boot_ok) {
        front_ios_scene(windowScene);
        hostRoot = front_ios_root();
    }
    window.rootViewController = hostRoot ?: [[BeamGameplayFallbackViewController alloc] init];
    [window makeKeyAndVisible];
    [window.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
    if (g_boot_ok && windowScene.activationState == UISceneActivationStateForegroundActive) {
        front_ios_focus_event(3);
    }
    return 0;
}

int beam_ios_zerotier_node_id(char *out_buf, size_t out_cap, int generate_if_missing) {
    if (!out_buf || out_cap < 11) return -1;
    out_buf[0] = '\0';
    NSString *ztDir = [documents_dir() stringByAppendingPathComponent:@"ZeroTier"];
    if (generate_if_missing) {
        [NSFileManager.defaultManager createDirectoryAtPath:ztDir
                                withIntermediateDirectories:YES
                                                 attributes:@{NSFilePosixPermissions: @(0700)}
                                                      error:nil];
        [[NSURL fileURLWithPath:ztDir] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    }
    char node[16] = {0};
    if (dm_zt_provision_identity(ztDir.fileSystemRepresentation, node, generate_if_missing) != 0 || !node[0]) {
        return -1;
    }
    snprintf(out_buf, out_cap, "%s", node);
    return 0;
}

@implementation BeamGameplayFallbackViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.09 alpha:1.0];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = g_boot_ok ? @"Gameplay Mode Ready" : @"Cartridge Boot Error";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    title.textAlignment = NSTextAlignmentCenter;

    UILabel *detail = [[UILabel alloc] init];
    detail.translatesAutoresizingMaskIntoConstraints = NO;
    detail.numberOfLines = 0;
    detail.textAlignment = NSTextAlignmentCenter;
    detail.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    detail.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    if (g_boot_ok) {
        detail.text = [NSString stringWithFormat:
                       @"Loaded cartridge %s with zero Console UI overhead.\n"
                       @"Link the universal NX 18 dynamic host library to render Metal 4 gameplay.",
                       g_active_title_id];
    } else {
        detail.text = [NSString stringWithFormat:@"%s (%s)",
                       g_boot_diag[0] ? g_boot_diag : "Unknown boot error",
                       g_active_title_id];
    }

    UIButtonConfiguration *btnCfg = [UIButtonConfiguration filledButtonConfiguration];
    btnCfg.title = @"Return to Beam Console";
    btnCfg.baseForegroundColor = UIColor.whiteColor;
    btnCfg.baseBackgroundColor = [UIColor colorWithRed:0.21 green:0.82 blue:0.96 alpha:0.28];
    btnCfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    btnCfg.contentInsets = NSDirectionalEdgeInsetsMake(12, 22, 12, 22);
    UIButton *btn = [UIButton buttonWithConfiguration:btnCfg primaryAction:nil];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addTarget:self action:@selector(returnToConsole) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, detail, btn]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 16;

    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:28],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-28],
    ]];
}

- (void)returnToConsole {
    if (g_cartridge_dlhandle) {
        dlclose(g_cartridge_dlhandle);
        g_cartridge_dlhandle = NULL;
    }
    dm_set_game_image_header(NULL);
    restore_gameplay_env_and_state();
    if (!g_boot_ok) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud removeObjectForKey:@"nx18.playtime.activeTitleID"];
        [ud removeObjectForKey:@"nx18.playtime.activeGameName"];
        [ud removeObjectForKey:@"nx18.playtime.activeStartedAt"];
    }
    g_boot_diag[0] = '\0';
    g_active_title_id[0] = '\0';
    g_active_game_name[0] = '\0';
    g_active_game_version[0] = '\0';
    g_gameplay_mode = 0;
    g_boot_ok = 0;
    UIWindow *win = self.view.window;
    win.rootViewController = [BeamIOSConsoleHosting makeRootViewController];
    [win.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
}
@end

@interface BeamIOSAppDelegate : UIResponder <UIApplicationDelegate>
@end

// Weak hooks resolved by front_ios.m so standalone Gate IPAs remain untouched.
int dm_beam_is_console_app(void) { return 1; }

extern void dm_gfx_quit_begin(void) __attribute__((weak_import));

static void beam_ios_reset_social_presence_idle(void) {
    // Persist idle presence flag consumed by ConsoleSocialManager on next start/resume to publish .online.
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"nx18.social.pendingIdlePresence"];

    // Keep Friends/ingame_bridge.json strictly within ConsoleSocialManager's BridgePayload schema ({friends, roomURL})
    // while clearing any stale roomURL from the ended gameplay session.
    NSString *bridgePath = [[documents_dir() stringByAppendingPathComponent:@"Friends"]
                            stringByAppendingPathComponent:@"ingame_bridge.json"];
    NSData *raw = [NSData dataWithContentsOfFile:bridgePath];
    if (raw.length == 0) return;
    id parsed = [NSJSONSerialization JSONObjectWithData:raw options:NSJSONReadingMutableContainers error:nil];
    if (![parsed isKindOfClass:NSMutableDictionary.class]) return;
    NSMutableDictionary *dict = parsed;
    [dict removeObjectForKey:@"roomURL"];
    NSData *out = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (out.length > 0) [out writeToFile:bridgePath atomically:YES];
}

static void beam_ios_touch_active_game_log_mtime(void) {
    NSString *tid = [NSUserDefaults.standardUserDefaults stringForKey:@"nx18.playtime.activeTitleID"];
    if (!tid.length) return;
    NSString *logPath = [[[documents_dir() stringByAppendingPathComponent:@"Games"]
                          stringByAppendingPathComponent:tid.uppercaseString]
                         stringByAppendingPathComponent:@"log.txt"];
    if ([NSFileManager.defaultManager fileExistsAtPath:logPath]) {
        [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: NSDate.date}
                                       ofItemAtPath:logPath
                                              error:nil];
    }
}

void dm_beam_prepare_exit_to_overview(void) {
    beam_ios_touch_active_game_log_mtime();
    beam_ios_reset_social_presence_idle();
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"nx18.beam.returnToOverview"];
    [NSUserDefaults.standardUserDefaults synchronize];
}

@implementation BeamIOSAppDelegate
- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary<UIApplicationLaunchOptionsKey, id> *)launchOptions {
    (void)application;
    (void)launchOptions;
    if (!g_gameplay_mode) {
        [BeamIOSConsoleHosting registerBackgroundTasks];
        // Request local notification permission once gently so Exit to Overview can post a 1-tap return banner on iOS.
        [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            if (settings.authorizationStatus == UNAuthorizationStatusNotDetermined) {
                [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                                                                                completionHandler:^(BOOL granted, NSError *err) { (void)granted; (void)err; }];
            }
        }];
    }
    return YES;
}

- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    beam_ios_touch_active_game_log_mtime();
    beam_ios_reset_social_presence_idle();
    if (g_gameplay_mode && dm_gfx_quit_begin) {
        dm_gfx_quit_begin();
    }
    if (g_active_external_nx_url) {
        [g_active_external_nx_url stopAccessingSecurityScopedResource];
        g_active_external_nx_url = nil;
    }
    [NSUserDefaults.standardUserDefaults synchronize];
}

- (UISceneConfiguration *)application:(UIApplication *)application
configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                              options:(UISceneConnectionOptions *)options {
    (void)application;
    (void)options;
    BOOL isTVRole = [connectingSceneSession.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
    if (isTVRole) {
        g_tv_scene_connected = YES;
        if (g_gameplay_mode) {
            apply_tv_autodocked_if_needed();
        }
    }
    NSString *name = isTVRole ? @"TV" : @"Default";
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:name sessionRole:connectingSceneSession.role];
    if ([name isEqualToString:@"Default"]) {
        cfg.delegateClass = NSClassFromString(@"BeamIOSSceneDelegate");
    } else if ([name isEqualToString:@"TV"]) {
        cfg.delegateClass = NSClassFromString(@"DmTVSceneDelegate");
    }
    return cfg;
}

- (void)application:(UIApplication *)application
handleEventsForBackgroundURLSession:(NSString *)identifier
  completionHandler:(void (^)(void))completionHandler {
    (void)application;
    if (g_gameplay_mode) {
        if (completionHandler) completionHandler();
        return;
    }
    [BeamIOSConsoleHosting handleBackgroundURLSessionWithIdentifier:identifier
                                                  completionHandler:completionHandler];
}
@end

@interface BeamIOSSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

static NSURL *url_for_shortcut_item(UIApplicationShortcutItem *item) {
    if (!item || !item.type.length) return nil;
    if ([item.type isEqualToString:@"org.nx18.beam.shortcut.friends"]) {
        return [NSURL URLWithString:@"nx18beam://friends"];
    }
    if ([item.type isEqualToString:@"org.nx18.beam.shortcut.play"]) {
        id rawTID = item.userInfo[@"titleID"];
        NSString *tid = [rawTID isKindOfClass:NSString.class]
                        ? [(NSString *)rawTID uppercaseString]
                        : nil;
        if (!tid || !valid_title_id(tid)) return nil;
        id rawKind = item.userInfo[@"installKind"];
        NSString *kind = [rawKind isKindOfClass:NSString.class]
                         ? (NSString *)rawKind
                         : @"cartridge";
        NSString *action = [kind isEqualToString:@"separate"] ? @"relay" : @"play";
        return [NSURL URLWithString:[NSString stringWithFormat:@"nx18beam://%@/%@", action, tid]];
    }
    return nil;
}

@implementation BeamIOSSceneDelegate
- (void)scene:(UIScene *)scene
willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    (void)session;
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    g_primary_scene = windowScene;
    g_primary_window = self.window;

    NSURL *incomingURL = connectionOptions.URLContexts.anyObject.URL;
    if (!incomingURL && connectionOptions.shortcutItem) {
        incomingURL = url_for_shortcut_item(connectionOptions.shortcutItem);
    }
    if (!g_gameplay_mode && incomingURL) {
        BOOL openGate = NO;
        NSString *urlTID = extract_title_id_from_url(incomingURL, &openGate);
        NSString *standaloneTID = detect_standalone_bundle_title_id();
        if (urlTID && (cartridge_exists_on_disk(urlTID) || [standaloneTID isEqualToString:urlTID])) {
            prepare_cartridge_gameplay(urlTID, !openGate, 0);
        }
    }

    if (!g_gameplay_mode) {
        NSString *standaloneTID = detect_standalone_bundle_title_id();
        if (standaloneTID) {
            prepare_cartridge_gameplay(standaloneTID, NO, 0);
        }
    }

    if (g_gameplay_mode && g_boot_ok) {
        // Re-check USB-C external display scenes now that UIApplicationMain has connected scenes (cold boot).
        apply_tv_autodocked_if_needed();
        // Zero-Overhead Gameplay Mode: never instantiate BeamIOSConsoleHosting, Album, or BeamLink.
        front_ios_scene(windowScene);
        UIViewController *hostRoot = front_ios_root();
        if (hostRoot) {
            self.window.rootViewController = hostRoot;
        } else {
            self.window.rootViewController = [[BeamGameplayFallbackViewController alloc] init];
        }
        [self.window makeKeyAndVisible];
        return;
    }

    if (g_boot_diag[0] != '\0') {
        self.window.rootViewController = [[BeamGameplayFallbackViewController alloc] init];
        [self.window makeKeyAndVisible];
        return;
    }

    // Console Mode: mount full X3.0 Liquid Glass SwiftUI Console.
    self.window.rootViewController = [BeamIOSConsoleHosting makeRootViewController];
    [self.window makeKeyAndVisible];

    if (incomingURL) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [BeamIOSConsoleHosting handleOpenURL:incomingURL];
        });
    }
}

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    (void)scene;
    NSURL *url = URLContexts.anyObject.URL;
    if (!url) return;
    if (!g_gameplay_mode) {
        [BeamIOSConsoleHosting handleOpenURL:url];
    }
}

- (void)windowScene:(UIWindowScene *)windowScene
performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem
  completionHandler:(void (^)(BOOL succeeded))completionHandler {
    (void)windowScene;
    NSURL *url = url_for_shortcut_item(shortcutItem);
    if (!url || g_gameplay_mode) {
        if (completionHandler) completionHandler(NO);
        return;
    }
    [BeamIOSConsoleHosting handleOpenURL:url];
    if (completionHandler) completionHandler(YES);
}

- (void)sceneWillResignActive:(UIScene *)scene {
    (void)scene;
    if (g_gameplay_mode && g_boot_ok) front_ios_focus_event(0);
}

- (void)sceneDidEnterBackground:(UIScene *)scene {
    (void)scene;
    if (g_gameplay_mode && g_boot_ok) front_ios_focus_event(1);
}

- (void)sceneWillEnterForeground:(UIScene *)scene {
    (void)scene;
    if (g_gameplay_mode && g_boot_ok) front_ios_focus_event(2);
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    (void)scene;
    if (g_gameplay_mode && g_boot_ok) front_ios_focus_event(3);
}
@end

static void register_bundled_ui_font(void) {
    NSString *res = NSBundle.mainBundle.resourcePath;
    if (res.length > 0 && dm_ui_font_register(res.fileSystemRepresentation)) {
        return;
    }
    NSString *fontPath = [NSBundle.mainBundle pathForResource:@"ui_font" ofType:@"ttf" inDirectory:@"WidgetSeed"];
    if (!fontPath || ![NSFileManager.defaultManager fileExistsAtPath:fontPath]) return;
    setenv("DM_UI_FONT", fontPath.fileSystemRepresentation, 0);
    dm_ui_font_register(NULL);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        register_bundled_ui_font();
        [BeamIOSConsoleHosting applyBundledUserSeedIfNeeded];
        try_boot_active_cartridge();
        if (!g_gameplay_mode) {
            try_boot_pending_refresh_launch();
        }
    }
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(BeamIOSAppDelegate.class));
    }
}
