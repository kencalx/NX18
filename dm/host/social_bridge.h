// Shared C/ObjC social bridge header for reading DM_SOCIAL_BRIDGE_FILE (JSON)
// and appending invite actions to DM_SOCIAL_OUTBOX_FILE (JSONL).
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

#ifdef __OBJC__
#import <Foundation/Foundation.h>

typedef struct {
    char code[64];
    char name[64];
    char status[128];
    bool online;
} sb_friend_t;

enum { SB_MAX_FRIENDS = 100 };

static inline void sb_load_locked(void) {
    // Cached inside sb_state_access via @synchronized(NSProcessInfo.processInfo).
}

static inline void sb_copy_str(char *dst, int cap, NSString *s) {
    if (!dst || cap <= 0) return;
    if (!s || ![s isKindOfClass:[NSString class]]) { dst[0] = '\0'; return; }
    const char *u = s.UTF8String;
    if (!u) { dst[0] = '\0'; return; }
    strlcpy(dst, u, (size_t)cap);
}

static inline NSDictionary *sb_read_bridge_json(void) {
    static NSString *cachedPath = nil;
    static time_t cachedMtimeSec = 0;
    static long cachedMtimeNsec = 0;
    static NSDictionary *cachedDoc = nil;
    static BOOL haveMtime = NO;

    @synchronized (NSProcessInfo.processInfo) {
        const char *env = getenv("DM_SOCIAL_BRIDGE_FILE");
        if (!env || !env[0]) {
            cachedPath = nil;
            cachedDoc = nil;
            haveMtime = NO;
            return nil;
        }
        NSString *path = [NSString stringWithUTF8String:env];
        if (!path.length) return nil;

        struct stat st;
        if (stat(env, &st) != 0) {
            cachedPath = path;
            cachedDoc = nil;
            haveMtime = NO;
            return nil;
        }
#ifdef __APPLE__
        time_t mtSec = st.st_mtimespec.tv_sec;
        long mtNsec = st.st_mtimespec.tv_nsec;
#else
        time_t mtSec = st.st_mtim.tv_sec;
        long mtNsec = st.st_mtim.tv_nsec;
#endif
        BOOL samePath = (cachedPath && [cachedPath isEqualToString:path]);
        if (samePath && haveMtime && mtSec == cachedMtimeSec && mtNsec == cachedMtimeNsec) {
            return cachedDoc;
        }
        NSData *data = [NSData dataWithContentsOfFile:path];
        NSDictionary *doc = nil;
        if (data.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                doc = (NSDictionary *)obj;
            }
        }
        cachedPath = path;
        cachedMtimeSec = mtSec;
        cachedMtimeNsec = mtNsec;
        haveMtime = YES;
        cachedDoc = doc;
        return cachedDoc;
    }
}

static inline int sb_friend_count(void) {
    @autoreleasepool {
        NSDictionary *doc = sb_read_bridge_json();
        NSArray *arr = doc[@"friends"];
        if (![arr isKindOfClass:[NSArray class]]) return 0;
        NSUInteger n = arr.count;
        return (int)(n > SB_MAX_FRIENDS ? SB_MAX_FRIENDS : n);
    }
}

static inline bool sb_friend_at(int idx, char *out_code, int code_cap,
                                char *out_name, int name_cap,
                                char *out_status, int status_cap,
                                bool *out_online) {
    if (idx < 0) return false;
    @autoreleasepool {
        NSDictionary *doc = sb_read_bridge_json();
        NSArray *arr = doc[@"friends"];
        if (![arr isKindOfClass:[NSArray class]] || (NSUInteger)idx >= arr.count) return false;
        id item = arr[(NSUInteger)idx];
        if (![item isKindOfClass:[NSDictionary class]]) return false;
        NSDictionary *f = (NSDictionary *)item;
        sb_copy_str(out_code, code_cap, f[@"code"]);
        sb_copy_str(out_name, name_cap, f[@"name"]);
        sb_copy_str(out_status, status_cap, f[@"status"]);
        if (out_online) {
            id on = f[@"online"];
            *out_online = [on respondsToSelector:@selector(boolValue)] ? [on boolValue] : false;
        }
        return true;
    }
}

static inline bool sb_room_url(char *out_url, int cap) {
    if (!out_url || cap <= 0) return false;
    out_url[0] = '\0';
    @autoreleasepool {
        NSDictionary *doc = sb_read_bridge_json();
        NSString *url = doc[@"roomURL"];
        if (![url isKindOfClass:[NSString class]] || url.length == 0) return false;
        sb_copy_str(out_url, cap, url);
        return out_url[0] != '\0';
    }
}

static inline bool sb_send_invite(const char *friend_code) {
    if (!friend_code || !friend_code[0]) return false;
    const char *outbox = getenv("DM_SOCIAL_OUTBOX_FILE");
    if (!outbox || !outbox[0]) return false;
    @autoreleasepool {
        NSDictionary *msg = @{
            @"action": @"invite",
            @"friendCode": [NSString stringWithUTF8String:friend_code] ?: @"",
            @"ts": @((long long)time(NULL)),
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:msg options:0 error:nil];
        if (!json.length) return false;
        NSMutableData *line = [NSMutableData dataWithData:json];
        [line appendBytes:"\n" length:1];
        FILE *fp = fopen(outbox, "ab");
        if (!fp) return false;
        size_t w = fwrite(line.bytes, 1, line.length, fp);
        fclose(fp);
        return w == line.length;
    }
}
#endif
