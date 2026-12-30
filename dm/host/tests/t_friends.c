// friends service unit test: presence is accepted (Twelve Minutes stops its start-up on a failed UserPresence::Initialize, seedds/nxnative#217),
// while the calls that would reach the service still fail offline. When DM_FRIENDS_FILE provides a TSV snapshot, active friends mode serves it.
#include "../hle_friends.c"
#include <unistd.h>
void hle_bind_system_event(void *g, int autoclear) { (void)g; (void)autoclear; }
void hle_signal_system_event(void *g) { (void)g; }
static int checks, fails;
#define CHECK(c, s) do { checks++; int ok = !!(c); fails += !ok; printf("%s %s\n", ok ? "✓" : "✗", s); } while (0)
int main(void) {
    uint8_t presence[0x100] = {0}, uid[16] = {1};
    CHECK(h_fr_UpInit(presence, uid) == RES_OK, "UserPresence::Initialize succeeds");
    CHECK(h_fr_UpDesc(presence, "in game") == RES_OK, "UserPresence::SetDescription succeeds");
    CHECK(h_fr_UpCommit(presence) == RES_OK, "UserPresence::Commit succeeds");
    CHECK(h_fr_NqInit(presence, uid) == RES_FAIL, "NotificationQueue::Initialize still fails");
    CHECK(h_fr_OpenSession(uid) == RES_FAIL, "DeclareOpenOnlinePlaySession still fails");
    char url[160];
    memset(url, 'x', sizeof url);
    CHECK(h_fr_ProfileImageUrl(presence, url, 128) == RES_OK && url[0] == '\0', "Profile::GetProfileImageUrl succeeds with empty URL offline");
    CHECK(h_fr_ProfileImageUrl(presence, NULL, 128) == RES_OK, "Profile::GetProfileImageUrl tolerates null output");

    // Offline boot-safety contract with DM_FRIENDS_FILE unset
    unsetenv("DM_FRIENDS_FILE");
    unsetenv("DM_FRIENDS_ENABLE");
    int count = 99;
    uint8_t fbuf[4 * FR_FRIEND_SIZE];
    uint8_t pbuf[2 * FR_PROFILE_SIZE];
    uint8_t ctx[0x20] = {0};
    CHECK(fr_data_count() == 0, "offline: fr_data_count is 0");
    CHECK(h_fr_GetFriendList(&count, fbuf, 0, 4, NULL) == RES_FAIL && count == 0, "offline: GetFriendList fails with count 0");
    uint64_t qids[2] = {0x1111ULL, 0x2222ULL};
    CHECK(h_fr_GetProfileList(ctx, pbuf, uid, qids, 2) == RES_FAIL, "offline: GetProfileList fails");
    CHECK(h_fr_UpdateFriendInfo(fbuf, uid, qids, 2) == RES_FAIL, "offline: UpdateFriendInfo fails");
    CHECK(h_fr_AcResult(ctx) == RES_FAIL, "offline: AsyncContext::GetResult fails");

    // Active Friends Mode with temp TSV snapshot
    char tmp[] = "/tmp/nx18_t_friends_XXXXXX";
    int fd = mkstemp(tmp);
    CHECK(fd >= 0, "active: created temp TSV file");
    if (fd >= 0) {
        const char *tsv =
            "# comment line\n"
            "0000000000001111\t2\t1\t010015100B514000\tMarioFan\tPlaying Mario\n"
            "0000000000002222\t0\t0\t-\tOfflinePal\tLast seen yesterday\n";
        ssize_t w = write(fd, tsv, strlen(tsv));
        close(fd);
        CHECK(w == (ssize_t)strlen(tsv), "active: wrote temp TSV snapshot");
        setenv("DM_FRIENDS_FILE", tmp, 1);

        CHECK(fr_data_count() == 2, "active: fr_data_count returns 2");
        CHECK(h_fr_GetFriendList(&count, fbuf, 0, 4, NULL) == RES_OK && count == 2, "active: GetFriendList returns all 2");
        CHECK(h_fr_FriendGetId(fbuf) == 0x1111ULL, "active: Friend[0] account ID");
        CHECK(strcmp((const char *)h_fr_FriendGetNick(fbuf), "MarioFan") == 0, "active: Friend[0] nickname");
        CHECK(h_fr_FriendIsFav(fbuf) == 1 && h_fr_FriendIsNewly(fbuf) == 0 && h_fr_FriendIsValid(fbuf) == 1, "active: Friend[0] flags");
        const void *pres0 = h_fr_FriendGetPres(fbuf);
        CHECK(h_fr_PresGetStatus(pres0) == 2, "active: Friend[0] presence OnlinePlay");
        CHECK(strcmp(h_fr_PresGetDesc(pres0), "Playing Mario") == 0, "active: Friend[0] presence description");
        uint64_t fmagic = 0, pmagic = 0;
        memcpy(&fmagic, fbuf + 0x1E8, 8);
        memcpy(&pmagic, (const uint8_t *)pres0 + 0xB8, 8);
        CHECK(fmagic == FR_MAGIC_FRIEND && pmagic == FR_MAGIC_PRESENCE, "active: Friend/Presence magics");

        // Favorite-only filter
        uint8_t filt[0x10] = {0};
        filt[0x04] = 1;
        CHECK(h_fr_GetFriendList(&count, fbuf, 0, 4, filt) == RES_OK && count == 1 && h_fr_FriendGetId(fbuf) == 0x1111ULL, "active: favorite-only filter");

        // Online-only filter
        memset(filt, 0, sizeof filt);
        int32_t st_online = 1;
        memcpy(filt, &st_online, 4);
        CHECK(h_fr_GetFriendList(&count, fbuf, 0, 4, filt) == RES_OK && count == 1 && h_fr_FriendGetId(fbuf) == 0x1111ULL, "active: online-only filter");

        // Same-app filter
        memset(filt, 0, sizeof filt);
        filt[0x05] = 1;
        uint64_t tid = 0x010015100B514000ULL;
        memcpy(filt + 0x08, &tid, 8);
        CHECK(h_fr_GetFriendList(&count, fbuf, 0, 4, filt) == RES_OK && count == 1 && h_fr_FriendGetId(fbuf) == 0x1111ULL, "active: same-app filter");

        // Offset pagination
        CHECK(h_fr_GetFriendList(&count, fbuf, 1, 4, NULL) == RES_OK && count == 1 && h_fr_FriendGetId(fbuf) == 0x2222ULL, "active: offset pagination");

        // GetProfileList + AsyncContext::GetResult
        CHECK(h_fr_GetProfileList(ctx, pbuf, uid, qids, 2) == RES_OK, "active: GetProfileList succeeds");
        CHECK(h_fr_AcResult(ctx) == RES_OK, "active: AsyncContext::GetResult succeeds after GetProfileList");
        CHECK(h_fr_ProfGetId(pbuf) == 0x1111ULL && strcmp((const char *)h_fr_ProfGetNick(pbuf), "MarioFan") == 0 && h_fr_ProfIsValid(pbuf) == 1, "active: Profile[0] getters");
        uint64_t prof_magic = 0;
        memcpy(&prof_magic, pbuf + 0x110, 8);
        CHECK(prof_magic == FR_MAGIC_PROFILE, "active: Profile magic");
        CHECK(h_fr_ProfGetId(pbuf + FR_PROFILE_SIZE) == 0x2222ULL && h_fr_ProfIsValid(pbuf + FR_PROFILE_SIZE) == 1, "active: Profile[1] getters");

        // UpdateFriendInfo
        CHECK(h_fr_UpdateFriendInfo(fbuf, uid, qids + 1, 1) == RES_OK && h_fr_FriendGetId(fbuf) == 0x2222ULL && h_fr_FriendIsFav(fbuf) == 0, "active: UpdateFriendInfo");

        // Unknown AsyncContext still fails
        uint8_t other_ctx[0x20] = {0};
        CHECK(h_fr_AcResult(other_ctx) == RES_FAIL, "active: unrelated AsyncContext::GetResult still fails");

        // DM_FRIENDS_ENABLE=0 disables active friends mode
        setenv("DM_FRIENDS_ENABLE", "0", 1);
        CHECK(fr_data_count() == 0 && h_fr_GetFriendList(&count, fbuf, 0, 4, NULL) == RES_FAIL, "active: DM_FRIENDS_ENABLE=0 disables bridge");
        unsetenv("DM_FRIENDS_ENABLE");
        unsetenv("DM_FRIENDS_FILE");
        unlink(tmp);
    }

    printf("t_friends: %d checks, %d failed\n", checks, fails);
    return fails != 0;
}
