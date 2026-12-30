// Guest nn::friends snapshot data bridge (shared by hle_friends.c and hle_offline.c).
// Self-contained: depends only on standard C/POSIX headers so standalone tests
// (e.g. dm/host/tests/t_friends.c, t_server_environment.c) compile cleanly.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define FR_MAX_FRIENDS 100
#define FR_ASYNC_RING_SIZE 16

#define FR_FRIEND_SIZE 0x200u
#define FR_PRESENCE_OFFSET 0x30u
#define FR_PRESENCE_SIZE 0xC0u
#define FR_PROFILE_SIZE 0x120u

#define FR_MAGIC_FRIEND   0x4E58313846524E44ULL // "NX18FRND"
#define FR_MAGIC_PRESENCE 0x4E58313850524553ULL // "NX18PRES"
#define FR_MAGIC_PROFILE  0x4E58313850524F46ULL // "NX18PROF"

typedef struct {
    uint64_t nsa_id;
    int32_t status;         // 0=Offline, 1=Online, 2=OnlinePlay
    uint8_t is_favorite;    // 0 or 1
    uint64_t app_title_id;  // 0 if none / '-'
    char nickname[0x21];    // UTF-8, NUL-terminated
    char description[0x80]; // UTF-8, NUL-terminated
} fr_entry_t;

#ifdef DM_FRIENDS_DATA_WEAK
__attribute__((weak)) int fr_data_count(void) { return 0; }
__attribute__((weak)) void fr_async_mark_ok(const void *ctx) { (void)ctx; }
__attribute__((weak)) int fr_async_check_ok(const void *ctx) { (void)ctx; return 0; }
__attribute__((weak)) int fr_data_match_filter(const fr_entry_t *e, const void *filt) { (void)e; (void)filt; return 0; }
__attribute__((weak)) void fr_data_fill_friend(void *dst, const fr_entry_t *e) { (void)dst; (void)e; }
__attribute__((weak)) void fr_data_fill_profile(void *dst, const fr_entry_t *e) { (void)dst; (void)e; }
__attribute__((weak)) int fr_data_get_friend_list(int *count, void *out, int off, int n, const void *filt) {
    (void)out; (void)off; (void)n; (void)filt;
    if (count) *count = 0;
    return 0;
}
#else
int fr_data_count(void);
void fr_async_mark_ok(const void *ctx);
int fr_async_check_ok(const void *ctx);
int fr_data_match_filter(const fr_entry_t *e, const void *filt);
void fr_data_fill_friend(void *dst, const fr_entry_t *e);
void fr_data_fill_profile(void *dst, const fr_entry_t *e);
int fr_data_get_friend_list(int *count, void *out, int off, int n, const void *filt);
#endif
