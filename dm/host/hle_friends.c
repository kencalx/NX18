// nn::friends (friends / presence / invitations): by default every interface that connects to the friends service is cut to "unavailable".
// When DM_FRIENDS_FILE points to a UTF-8 TSV snapshot (and DM_FRIENDS_ENABLE != "0") with >= 1 valid entry, active friends mode serves
// the snapshot through GetFriendList, GetProfileList, UpdateFriendInfo, CheckFriendListAvailability, EnsureFriendListAvailable, and Friend/Profile/FriendPresence getters.
// Profile::GetProfileImageUrl does call ShimLibraryGlobal::GetSyncSession() (friend:u), so it is hooked below.
// Unless stated otherwise, Result returns RES_FAIL; bool returns false; event pointers get a SystemEvent that is bound to a kernel event and never fires.
#include "hle.h"
#include "hle_friends_data.h"
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

// Notification event that never fires (GetSystemEvent-style calls return a pointer; bound on the guest thread on first use)
static _Alignas(16) uint8_t g_ev_notify[0x100], g_ev_invite[0x100];
static void *quiet_event(uint8_t *ev) { hle_bind_system_event(ev, 0); return ev; }

// ---- Friend list snapshot state & AsyncContext ring ----
static pthread_mutex_t g_fr_mu = PTHREAD_MUTEX_INITIALIZER;
static fr_entry_t g_fr_entries[FR_MAX_FRIENDS];
static int g_fr_count;
static char g_fr_path[1024];
static time_t g_fr_mtime_sec;
static long g_fr_mtime_nsec;
static int g_fr_have_mtime;
static time_t g_fr_last_check;
static int g_fr_disabled_cached;

static const void *g_fr_async_ring[FR_ASYNC_RING_SIZE];
static unsigned g_fr_async_head;

static void fr_copy_utf8(char *dst, size_t cap, const char *src, size_t len) {
    if (!cap) return;
    if (len >= cap) {
        len = cap - 1;
        // Avoid splitting a multi-byte UTF-8 sequence at truncation boundary.
        while (len > 0 && ((unsigned char)src[len] & 0xC0u) == 0x80u) len--;
    }
    if (len > 0) memcpy(dst, src, len);
    dst[len] = '\0';
}

static void fr_load_locked(const char *path, time_t mtime_sec, long mtime_nsec, int have_mtime) {
    g_fr_count = 0;
    strlcpy(g_fr_path, path ? path : "", sizeof g_fr_path);
    g_fr_mtime_sec = mtime_sec;
    g_fr_mtime_nsec = mtime_nsec;
    g_fr_have_mtime = have_mtime;
    if (!path || !path[0]) return;

    FILE *fp = fopen(path, "r");
    if (!fp) return;

    char line[1024];
    while (g_fr_count < FR_MAX_FRIENDS && fgets(line, sizeof line, fp)) {
        size_t len = strlen(line);
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = '\0';
        if (len == 0 || line[0] == '#') continue;

        // Format: <hex_uint64_nsa_id>\t<status_int:0|1|2>\t<is_fav:0|1>\t<app_title_id_hex_or_dash>\t<nickname_utf8>\t<game_description_utf8>
        char *cols[6] = {0};
        int ncols = 0;
        char *p = line;
        cols[ncols++] = p;
        while (ncols < 6) {
            char *tab = strchr(p, '\t');
            if (!tab) break;
            *tab = '\0';
            p = tab + 1;
            cols[ncols++] = p;
        }
        if (ncols < 5 || !cols[0][0]) continue;

        errno = 0;
        char *end = NULL;
        unsigned long long nsa_id = strtoull(cols[0], &end, 16);
        if (errno != 0 || end == cols[0] || (*end != '\0') || nsa_id == 0) continue;

        int status = (int)strtol(cols[1], &end, 10);
        if (end == cols[1] || *end != '\0' || status < 0 || status > 2) status = 0;

        int fav = (int)strtol(cols[2], &end, 10);
        if (end == cols[2] || *end != '\0') fav = 0;

        uint64_t tid = 0;
        if (cols[3][0] && !(cols[3][0] == '-' && cols[3][1] == '\0')) {
            errno = 0;
            unsigned long long v = strtoull(cols[3], &end, 16);
            if (errno == 0 && end != cols[3] && *end == '\0') tid = (uint64_t)v;
        }

        fr_entry_t *e = &g_fr_entries[g_fr_count++];
        memset(e, 0, sizeof *e);
        e->nsa_id = (uint64_t)nsa_id;
        e->status = status;
        e->is_favorite = (uint8_t)(fav ? 1 : 0);
        e->app_title_id = tid;
        fr_copy_utf8(e->nickname, sizeof e->nickname, cols[4], strlen(cols[4]));
        if (ncols >= 6) fr_copy_utf8(e->description, sizeof e->description, cols[5], strlen(cols[5]));
    }
    fclose(fp);
}

static void fr_refresh_locked(void) {
    const char *en = getenv("DM_FRIENDS_ENABLE");
    int disabled = (en && en[0] == '0' && en[1] == '\0');
    if (disabled) {
        g_fr_count = 0;
        g_fr_disabled_cached = 1;
        g_fr_have_mtime = 0;
        return;
    }

    const char *path = getenv("DM_FRIENDS_FILE");
    if (!path || !path[0]) {
        g_fr_count = 0;
        g_fr_path[0] = '\0';
        g_fr_have_mtime = 0;
        g_fr_disabled_cached = 0;
        return;
    }

    int path_changed = (strcmp(g_fr_path, path) != 0) || g_fr_disabled_cached;
    g_fr_disabled_cached = 0;
    time_t now = time(NULL);
    if (!path_changed && g_fr_last_check != 0 && now >= g_fr_last_check && (now - g_fr_last_check) < 5) {
        return;
    }
    g_fr_last_check = now;

    struct stat st;
    if (stat(path, &st) != 0) {
        g_fr_count = 0;
        strlcpy(g_fr_path, path, sizeof g_fr_path);
        g_fr_have_mtime = 0;
        return;
    }
#ifdef __APPLE__
    time_t mt_sec = st.st_mtimespec.tv_sec;
    long mt_nsec = st.st_mtimespec.tv_nsec;
#else
    time_t mt_sec = st.st_mtim.tv_sec;
    long mt_nsec = st.st_mtim.tv_nsec;
#endif
    if (path_changed || !g_fr_have_mtime || mt_sec != g_fr_mtime_sec || mt_nsec != g_fr_mtime_nsec) {
        fr_load_locked(path, mt_sec, mt_nsec, 1);
    }
}

void fr_async_mark_ok(const void *ctx) {
    if (!ctx) return;
    pthread_mutex_lock(&g_fr_mu);
    g_fr_async_ring[g_fr_async_head & (FR_ASYNC_RING_SIZE - 1)] = ctx;
    g_fr_async_head++;
    pthread_mutex_unlock(&g_fr_mu);
}

int fr_async_check_ok(const void *ctx) {
    if (!ctx) return 0;
    int found = 0;
    pthread_mutex_lock(&g_fr_mu);
    for (int i = 0; i < FR_ASYNC_RING_SIZE; i++) {
        if (g_fr_async_ring[i] == ctx) { found = 1; break; }
    }
    pthread_mutex_unlock(&g_fr_mu);
    return found;
}

static void fr_async_evict(const void *ctx) {
    if (!ctx) return;
    pthread_mutex_lock(&g_fr_mu);
    for (int i = 0; i < FR_ASYNC_RING_SIZE; i++) {
        if (g_fr_async_ring[i] == ctx) g_fr_async_ring[i] = NULL;
    }
    pthread_mutex_unlock(&g_fr_mu);
}

int fr_data_count(void) {
    pthread_mutex_lock(&g_fr_mu);
    fr_refresh_locked();
    int c = g_fr_count;
    pthread_mutex_unlock(&g_fr_mu);
    return c;
}

int fr_data_match_filter(const fr_entry_t *e, const void *filt) {
    if (!e) return 0;
    if (!filt) return 1;
    const uint8_t *b = (const uint8_t *)filt;
    int32_t presence_status = 0;
    uint8_t fav_only = b[0x04];
    uint8_t same_app_only = b[0x05];
    uint64_t same_app_tid = 0;
    memcpy(&presence_status, b + 0x00, sizeof presence_status);
    memcpy(&same_app_tid, b + 0x08, sizeof same_app_tid);

    if (presence_status == 1 || presence_status == 3) {
        if (e->status < 1) return 0;
    } else if (presence_status == 2) {
        if (e->status != 2) return 0;
    }
    if (fav_only && !e->is_favorite) return 0;
    if (same_app_only) {
        if (e->status < 1) return 0;
        if (same_app_tid != 0) {
            if (e->app_title_id != same_app_tid) return 0;
        } else if (e->app_title_id == 0) {
            return 0;
        }
    }
    return 1;
}

void fr_data_fill_friend(void *dst, const fr_entry_t *e) {
    uint8_t *b = (uint8_t *)dst;
    memset(b, 0, FR_FRIEND_SIZE);
    if (!e) return;

    memcpy(b + 0x00, &e->nsa_id, sizeof e->nsa_id);
    memcpy(b + 0x08, e->nickname, sizeof e->nickname);

    // Embedded FriendPresence at +0x30 (0xC0 B)
    uint8_t *p = b + FR_PRESENCE_OFFSET;
    memcpy(p + 0x00, &e->status, sizeof e->status);
    if (e->app_title_id != 0) {
        snprintf((char *)(p + 0x10), 17, "%016llx", (unsigned long long)e->app_title_id);
    }
    memcpy(p + 0x40, e->description, sizeof e->description);
    uint64_t p_magic = FR_MAGIC_PRESENCE;
    memcpy(p + 0xB8, &p_magic, sizeof p_magic);

    uint64_t f_magic = FR_MAGIC_FRIEND;
    memcpy(b + 0x1E8, &f_magic, sizeof f_magic);
    b[0x1F0] = e->is_favorite ? 1 : 0;
    b[0x1F1] = 0; // is_newly
    b[0x1F8] = 1; // is_valid
}

void fr_data_fill_profile(void *dst, const fr_entry_t *e) {
    uint8_t *b = (uint8_t *)dst;
    memset(b, 0, FR_PROFILE_SIZE);
    if (!e) return;

    memcpy(b + 0x00, &e->nsa_id, sizeof e->nsa_id);
    memcpy(b + 0x08, e->nickname, sizeof e->nickname);
    uint64_t magic = FR_MAGIC_PROFILE;
    memcpy(b + 0x110, &magic, sizeof magic);
    b[0x118] = 1; // is_valid
}

int fr_data_get_friend_list(int *count, void *out, int off, int n, const void *filt) {
    if (!count || off < 0 || n < 0 || (n > 0 && !out)) {
        if (count) *count = 0;
        return 0;
    }
    pthread_mutex_lock(&g_fr_mu);
    fr_refresh_locked();
    if (g_fr_count <= 0) {
        pthread_mutex_unlock(&g_fr_mu);
        *count = 0;
        return 0;
    }
    int matched = 0, written = 0;
    uint8_t *dst = (uint8_t *)out;
    for (int i = 0; i < g_fr_count && written < n; i++) {
        if (!fr_data_match_filter(&g_fr_entries[i], filt)) continue;
        if (matched < off) { matched++; continue; }
        fr_data_fill_friend(dst + (size_t)written * FR_FRIEND_SIZE, &g_fr_entries[i]);
        matched++;
        written++;
    }
    pthread_mutex_unlock(&g_fr_mu);
    *count = written;
    return 1;
}

static const fr_entry_t *fr_find_locked(uint64_t nsa_id) {
    for (int i = 0; i < g_fr_count; i++) {
        if (g_fr_entries[i].nsa_id == nsa_id) return &g_fr_entries[i];
    }
    return NULL;
}

HLE_FORCE("_ZN2nn7friends10InitializeEv", "connects to the friends service (cut)", void, h_fr_Initialize, void) {}
// AsyncContext: no request is sent; the completion event fires immediately and the result comes from the active-friends ring
HLE_FORCE("_ZN2nn7friends12AsyncContextC1Ev", "async context creates no session (cut)", void, h_fr_AcCtor, void *self) { (void)self; }
HLE_FORCE("_ZN2nn7friends12AsyncContextD1Ev", "async context has no session to close (cut)", void, h_fr_AcDtor, void *self) { fr_async_evict(self); }
HLE_FORCE("_ZN2nn7friends12AsyncContext14GetSystemEventEPNS_2os11SystemEventE", "completion event fires immediately (cut)", Result, h_fr_AcGetEv, void *self, void *ev) { (void)self; hle_signal_system_event(ev); return RES_OK; }
HLE_FORCE("_ZNK2nn7friends12AsyncContext9GetResultEv", "async result succeeds only for recorded active-friends operations", Result, h_fr_AcResult, const void *self) {
    return fr_async_check_ok(self) ? RES_OK : RES_FAIL;
}
// Lists / profiles / play history
HLE_FORCE("_ZN2nn7friends13GetFriendListEPiPNS0_6FriendEiiRKNS0_12FriendFilterE", "friend list from DM_FRIENDS_FILE or empty/fail offline", Result, h_fr_GetFriendList, int *count, void *out, int off, int n, const void *filt) {
    return fr_data_get_friend_list(count, out, off, n, filt) ? RES_OK : RES_FAIL;
}
// Blocked users, SDK 4's overload without a Uid: an empty list and success. Dark Souls Remastered asks after the opening movie and turns a failure into an error for the error applet
// (main+0x8ff9f0). The Uid overload below reports a failure, which DRAGON QUEST XI S takes as it is
HLE_FORCE("_ZN2nn7friends18GetBlockedUserListEPiPNS_7account23NetworkServiceAccountIdEii", "blocked user list is empty (cut)", Result, h_fr_GetBlocked4, int *count, void *out, int off, int n) {
    (void)out; (void)off; (void)n; if (count) *count = 0; return RES_OK;
}
HLE_FORCE("_ZN2nn7friends14GetProfileListEPNS0_12AsyncContextEPNS0_7ProfileERKNS_7account3UidEPKNS5_23NetworkServiceAccountIdEi", "profile query from DM_FRIENDS_FILE or fail offline",
          Result, h_fr_GetProfileList, void *ctx, void *out, const void *uid, const void *ids, int n) {
    (void)uid;
    if (n < 0 || (n > 0 && (!out || !ids))) return RES_FAIL;
    pthread_mutex_lock(&g_fr_mu);
    fr_refresh_locked();
    if (g_fr_count <= 0) {
        pthread_mutex_unlock(&g_fr_mu);
        return RES_FAIL;
    }
    const uint64_t *id_list = (const uint64_t *)ids;
    uint8_t *dst = (uint8_t *)out;
    for (int i = 0; i < n; i++) {
        const fr_entry_t *e = fr_find_locked(id_list[i]);
        fr_data_fill_profile(dst + (size_t)i * FR_PROFILE_SIZE, e);
    }
    pthread_mutex_unlock(&g_fr_mu);
    fr_async_mark_ok(ctx);
    return RES_OK;
}
HLE_FORCE("_ZN2nn7friends16UpdateFriendInfoEPNS0_6FriendERKNS_7account3UidEPKNS3_23NetworkServiceAccountIdEi", "friend info update from DM_FRIENDS_FILE or fail offline",
          Result, h_fr_UpdateFriendInfo, void *f, const void *uid, const void *ids, int n) {
    (void)uid;
    if (n < 0 || (n > 0 && (!f || !ids))) return RES_FAIL;
    pthread_mutex_lock(&g_fr_mu);
    fr_refresh_locked();
    if (g_fr_count <= 0) {
        pthread_mutex_unlock(&g_fr_mu);
        return RES_FAIL;
    }
    const uint64_t *id_list = (const uint64_t *)ids;
    uint8_t *dst = (uint8_t *)f;
    for (int i = 0; i < n; i++) {
        const fr_entry_t *e = fr_find_locked(id_list[i]);
        fr_data_fill_friend(dst + (size_t)i * FR_FRIEND_SIZE, e);
    }
    pthread_mutex_unlock(&g_fr_mu);
    return RES_OK;
}
// In-memory getters matching the NX18 Friend / FriendPresence / Profile layouts above
HLE_FORCE("_ZNK2nn7friends6Friend12GetAccountIdEv", "friend account ID getter", uint64_t, h_fr_FriendGetId, const void *self) {
    uint64_t id = 0;
    if (self) memcpy(&id, self, sizeof id);
    return id;
}
HLE_FORCE("_ZNK2nn7friends6Friend11GetNicknameEv", "friend nickname getter", const void *, h_fr_FriendGetNick, const void *self) {
    return self ? (const uint8_t *)self + 0x08 : NULL;
}
HLE_FORCE("_ZNK2nn7friends6Friend11GetPresenceEv", "friend presence getter", const void *, h_fr_FriendGetPres, const void *self) {
    return self ? (const uint8_t *)self + FR_PRESENCE_OFFSET : NULL;
}
HLE_FORCE("_ZNK2nn7friends6Friend10IsFavoriteEv", "friend favorite getter", int, h_fr_FriendIsFav, const void *self) {
    return self && *((const uint8_t *)self + 0x1F0) != 0;
}
HLE_FORCE("_ZNK2nn7friends6Friend7IsNewlyEv", "friend newly-added getter", int, h_fr_FriendIsNewly, const void *self) {
    return self && *((const uint8_t *)self + 0x1F1) != 0;
}
HLE_FORCE("_ZNK2nn7friends6Friend7IsValidEv", "friend validity getter", int, h_fr_FriendIsValid, const void *self) {
    return self && *((const uint8_t *)self + 0x1F8) != 0;
}
HLE_FORCE("_ZNK2nn7friends14FriendPresence9GetStatusEv", "presence status getter", int, h_fr_PresGetStatus, const void *self) {
    int32_t st = 0;
    if (self) memcpy(&st, self, sizeof st);
    return st;
}
HLE_FORCE("_ZNK2nn7friends14FriendPresence14GetDescriptionEv", "presence description getter", const char *, h_fr_PresGetDesc, const void *self) {
    return self ? (const char *)self + 0x40 : "";
}
HLE_FORCE("_ZNK2nn7friends7Profile12GetAccountIdEv", "profile account ID getter", uint64_t, h_fr_ProfGetId, const void *self) {
    uint64_t id = 0;
    if (self) memcpy(&id, self, sizeof id);
    return id;
}
HLE_FORCE("_ZNK2nn7friends7Profile11GetNicknameEv", "profile nickname getter", const void *, h_fr_ProfGetNick, const void *self) {
    return self ? (const uint8_t *)self + 0x08 : NULL;
}
HLE_FORCE("_ZNK2nn7friends7Profile7IsValidEv", "profile validity getter", int, h_fr_ProfIsValid, const void *self) {
    return self && *((const uint8_t *)self + 0x118) != 0;
}
// Profile::GetProfileImageUrl calls ShimLibraryGlobal::GetSyncSession() (friend:u) in SDK 21; The Binding of Isaac: Afterbirth+ (1.7.17, nro0+0x37332c)
// aborts via nn::diag::detail::AbortImpl on any non-zero Result and skips downloading when url->value[0] == '\0'.
HLE_FORCE("_ZNK2nn7friends7Profile18GetProfileImageUrlEPNS0_3UrlENS0_9ImageSizeE", "profile image URL is empty offline",
          Result, h_fr_ProfileImageUrl, const void *self, char *url, int size) {
    (void)self; (void)size; if (url) url[0] = '\0'; return RES_OK;
}
HLE_FORCE("_ZN2nn7friends14AddPlayHistoryERKNS0_26PlayHistoryRegistrationKeyERKNS0_15InAppScreenNameES6_", "play history is not registered (cut)",
          Result, h_fr_AddPlayHistory, const void *k, const void *a, const void *b) { (void)k; (void)a; (void)b; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends29GetPlayHistoryRegistrationKeyEPNS0_26PlayHistoryRegistrationKeyERKNS_7account3UidEb", "play history key unavailable (cut)",
          Result, h_fr_GetPHKey, void *k, const void *uid, int local) { (void)k; (void)uid; (void)local; return RES_FAIL; }
// Notification queue
HLE_FORCE("_ZN2nn7friends17NotificationQueueC1Ev", "notification queue creates no session (cut)", void, h_fr_NqCtor, void *self) { (void)self; }
HLE_FORCE("_ZN2nn7friends17NotificationQueueD1Ev", "notification queue has no session to close (cut)", void, h_fr_NqDtor, void *self) { (void)self; }
HLE_FORCE("_ZN2nn7friends17NotificationQueue10InitializeERKNS_7account3UidE", "notification queue init fails (cut)", Result, h_fr_NqInit, void *self, const void *uid) { (void)self; (void)uid; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends17NotificationQueue14GetSystemEventEv", "notification event never fires (cut)", void *, h_fr_NqGetEv, void *self) { (void)self; return quiet_event(g_ev_notify); }
HLE_FORCE("_ZN2nn7friends17NotificationQueue3PopEPNS0_16NotificationInfoE", "notification queue is always empty (cut)", Result, h_fr_NqPop, void *self, void *info) { (void)self; (void)info; return RES_FAIL; }
// Invitations
HLE_FORCE("_ZN2nn7friends36GetFriendInvitationNotificationEventEv", "invitation notification event never fires (cut)", void *, h_fr_InvEv, void) { return quiet_event(g_ev_invite); }
HLE_FORCE("_ZN2nn7friends38TryPopFriendInvitationNotificationInfoEPNS_7account3UidEPmPvm", "no invitations (cut)", int, h_fr_InvPop, void *uid, uint64_t *sz, void *buf, size_t n) {
    (void)uid; (void)sz; (void)buf; (void)n; return 0;
}
HLE_FORCE("_ZN2nn7friends21StartFriendInvitationERKNS_7account3UidEiRKNS0_35FriendInvitationGameModeDescriptionEPKvm", "invitations unavailable (cut)",
          Result, h_fr_StartInv, const void *uid, int n, const void *d, const void *p, size_t sz) { (void)uid; (void)n; (void)d; (void)p; (void)sz; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends28StartSendingFriendInvitationERKNS_7account3UidEPKNS1_23NetworkServiceAccountIdEiRKNS0_35FriendInvitationGameModeDescriptionEPKvm", "invitations unavailable (cut)",
          Result, h_fr_SendInv, const void *uid, const void *ids, int n, const void *d, const void *p, size_t sz) { (void)uid; (void)ids; (void)n; (void)d; (void)p; (void)sz; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends18ShowUserDetailInfoERKNS_7account3UidERKNS1_23NetworkServiceAccountIdERKNS0_15InAppScreenNameESA_", "friend detail applet (cut)",
          Result, h_fr_ShowDetail, const void *uid, const void *id, const void *a, const void *b) { (void)uid; (void)id; (void)a; (void)b; return RES_FAIL; }
// Friend list applets (Engage's friends menu): the original starts an applet, the host has no applet proxy
HLE_FORCE("_ZN2nn7friends14ShowFriendListERKNS_7account3UidE", "friend list applet (cut)", Result, h_fr_ShowList, const void *uid) { (void)uid; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends19ShowBlockedUserListERKNS_7account3UidE", "blocked user list applet (cut)", Result, h_fr_ShowBlocked, const void *uid) { (void)uid; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends29ShowReceivedFriendRequestListERKNS_7account3UidE", "received friend request applet (cut)", Result, h_fr_ShowRecv, const void *uid) { (void)uid; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends23StartFacedFriendRequestERKNS_7account3UidE", "in-person friend request applet (cut)", Result, h_fr_StartFaced, const void *uid) { (void)uid; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends25StartSendingFriendRequestERKNS_7account3UidERKNS1_23NetworkServiceAccountIdERKNS0_15InAppScreenNameESA_", "send friend request applet (cut)",
          Result, h_fr_StartSend, const void *uid, const void *nsa, const void *mine, const void *theirs) { (void)uid; (void)nsa; (void)mine; (void)theirs; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends33ShowMethodsOfSendingFriendRequestERKNS_7account3UidE", "send friend request applet (cut)", Result, h_fr_ShowSend, const void *uid) { (void)uid; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends18GetBlockedUserListEPiPNS_7account23NetworkServiceAccountIdERKNS2_3UidEii", "blocked user list is empty (cut)",
          Result, h_fr_GetBlocked, int *count, void *out, const void *uid, int off, int n) { (void)out; (void)uid; (void)off; (void)n; if (count) *count = 0; return RES_FAIL; }
// Online play sessions (DRAGON QUEST XI S)
HLE_FORCE("_ZN2nn7friends28DeclareOpenOnlinePlaySessionERKNS_7account3UidE", "online play session unavailable (cut)", Result, h_fr_OpenSession, const void *uid) { (void)uid; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends29DeclareCloseOnlinePlaySessionERKNS_7account3UidE", "online play session unavailable (cut)", Result, h_fr_CloseSession, const void *uid) { (void)uid; return RES_FAIL; }
// A user's own presence succeeds offline. The host accepts initialization, description and commit without publishing to the friends service.
// Returning failure here can stop a game's startup; see services.md, "Friends presence is accepted offline".
HLE_FORCE("_ZN2nn7friends12UserPresence10InitializeERKNS_7account3UidE", "presence accepted, not published (cut)", Result, h_fr_UpInit, void *self, const void *uid) { (void)self; (void)uid; return RES_OK; }
HLE_FORCE("_ZN2nn7friends12UserPresence14SetDescriptionEPKc", "presence accepted, not published (cut)", Result, h_fr_UpDesc, void *self, const char *s) { (void)self; (void)s; return RES_OK; }
HLE_FORCE("_ZN2nn7friends12UserPresence6CommitEv", "presence accepted, not published (cut)", Result, h_fr_UpCommit, void *self) { (void)self; return RES_OK; }
