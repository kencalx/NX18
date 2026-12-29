// Weak fallback implementations of CloudSaves.m and save_sync_report for standalone preview builds
// without libnx18_ios_host.a. When libnx18_ios_host.a is linked via -force_load, strong symbols in
// CloudSaves.o and save_sync.o automatically override every definition here.
#import <Foundation/Foundation.h>
#include <stddef.h>
#include <string.h>

__attribute__((weak))
NSString *dm_nx18_folder_path(BOOL *stale) {
    if (stale) *stale = NO;
    return nil;
}

__attribute__((weak))
BOOL dm_store_nx18_folder(NSURL *url) {
    (void)url;
    return NO;
}

__attribute__((weak))
void dm_clear_nx18_folder(void) {}

__attribute__((weak))
BOOL dm_nx18_cloud_shared(void) {
    return NO;
}

__attribute__((weak))
void dm_set_nx18_cloud_shared(BOOL shared) {
    (void)shared;
}

__attribute__((weak))
BOOL dm_nx18_captures_shared(void) {
    return NO;
}

__attribute__((weak))
void dm_set_nx18_captures_shared(BOOL shared) {
    (void)shared;
}

__attribute__((weak))
NSString *dm_cloud_saves_path(BOOL *stale) {
    if (stale) *stale = NO;
    return nil;
}

__attribute__((weak))
int save_sync_report(const char *save, const char *title, const char *folder, int wait_ms, char *out, size_t n) {
    (void)save; (void)title; (void)folder; (void)wait_ms;
    if (out && n > 0) out[0] = '\0';
    return -1;
}
