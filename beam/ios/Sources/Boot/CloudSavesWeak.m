// Weak fallback implementations of CloudSaves.m, GateUI ObjC host hooks, and save_sync_report
// for standalone preview builds without libnx18_ios_host.a. When libnx18_ios_host.a is linked
// via -force_load, strong symbols in the host archive automatically override every definition here.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "TouchLayout.h"
#include <stdbool.h>
#include <stddef.h>
#include <string.h>

__attribute__((weak))
NSString *const DmVitalsTickNotification = @"DmVitalsTickNotification";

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
BOOL dm_store_cloud_saves(NSURL *url) {
    (void)url;
    return NO;
}

__attribute__((weak))
void dm_clear_cloud_saves(void) {}

__attribute__((weak))
void dm_cloud_saves_env(void) {}

__attribute__((weak))
void dm_capture_screenshot(UIView *over) {
    (void)over;
}

__attribute__((weak))
void dm_capture_follow_system(UIView *over) {
    (void)over;
}

__attribute__((weak))
void dm_capture_record_toggle(UIView *over) {
    (void)over;
}

__attribute__((weak))
void dm_capture_save_clip(UIView *over) {
    (void)over;
}

__attribute__((weak))
void dm_capture_button(UIView *over, bool down) {
    (void)over;
    (void)down;
}

__attribute__((weak))
void dm_game_toast(NSString *text, NSString *symbol) {
    (void)text;
    (void)symbol;
}

__attribute__((weak))
UIView *dm_vitals_view(void) {
    return nil;
}

__attribute__((weak))
void dm_vitals_layout(CGRect row, CGFloat u, CGRect center) {
    (void)row;
    (void)u;
    (void)center;
}

__attribute__((weak))
bool dm_gamepad_geo(tl_geo *out) {
    if (out) memset(out, 0, sizeof(*out));
    return false;
}

__attribute__((weak))
int save_sync_report(const char *save, const char *title, const char *folder, int wait_ms, char *out, size_t n) {
    (void)save; (void)title; (void)folder; (void)wait_ms;
    if (out && n > 0) out[0] = '\0';
    return -1;
}
