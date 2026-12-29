// Pinned spacemeowx2/ldn_mitm wire protocol, zero-run RLE codec, TCP stream framing, and AP <-> Station loopback handshake tests.
#define DM_HAVE_LDN_IN_TU 1
#include "../hle_net.c"
#include "../hle_ldn.c"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

__thread _Atomic int dm_host_work;
void *guest_sym(const char *name) { (void)name; return NULL; }
void dm_guest_sleep_ns(int64_t ns) { struct timespec ts = {ns / 1000000000, ns % 1000000000}; nanosleep(&ts, NULL); }
int dm_guest_cond_wait_ns(pthread_cond_t *c, pthread_mutex_t *m, int64_t ns) {
    struct timespec ts = {ns / 1000000000, ns % 1000000000};
    pthread_cond_timedwait_relative_np(c, m, &ts);
    return 0;
}
uint64_t guest_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}
int dm_detclock_enabled(void) { return 0; }

static _Atomic int g_ev_signals[4];
void hle_bind_system_event(void *ev, int autoclear) { (void)ev; (void)autoclear; }
uint64_t hle_system_event_binding(void *ev) { return (uint64_t)(uintptr_t)ev; }
int hle_signal_system_event_binding(uint64_t binding) {
    if (binding >= 1 && binding <= 3) atomic_fetch_add(&g_ev_signals[binding], 1);
    return 1;
}

static void test_rle_codec(void) {
    // 1. All-zero 1152-byte NetworkInfo (spans > 0xFF zero runs)
    uint8_t zeros[0x480] = {0};
    uint8_t comp[LDN_PACKET_BUF];
    size_t comp_len = sizeof comp;
    assert(ldn_rle_compress(zeros, sizeof zeros, comp, &comp_len) == 0);
    assert(comp_len == 10);   // 4 * (0x00, 0xFF -> 256 zeros = 1024) + (0x00, 127 -> 128 zeros) = 10 bytes!
    uint8_t dec[LDN_PACKET_BUF];
    size_t dec_len = sizeof dec;
    assert(ldn_rle_decompress(comp, comp_len, dec, &dec_len) == 0);
    assert(dec_len == sizeof zeros && memcmp(dec, zeros, sizeof zeros) == 0);

    // 2. Mixed non-zero + zero runs + boundary single zero
    uint8_t mixed[0x480];
    for (size_t i = 0; i < sizeof mixed; i++) mixed[i] = (i % 17 == 0) ? (uint8_t)(i & 0xff) : 0;
    comp_len = sizeof comp;
    assert(ldn_rle_compress(mixed, sizeof mixed, comp, &comp_len) == 0);
    dec_len = sizeof dec;
    assert(ldn_rle_decompress(comp, comp_len, dec, &dec_len) == 0);
    assert(dec_len == sizeof mixed && memcmp(dec, mixed, sizeof mixed) == 0);

    // 3. Malformed truncated trailing zero marker must fail cleanly
    uint8_t bad[3] = { 0x42, 0x00 };
    dec_len = sizeof dec;
    assert(ldn_rle_decompress(bad, 2, dec, &dec_len) == -1);
}

static int dummy_tcp_cb_count;
static ldn_network_info_t dummy_last_info;
static int dummy_on_pkt(ldn_ctx_t *c, int slot, uint8_t type, const uint8_t *body, size_t body_len, uint64_t *sig) {
    (void)c; (void)slot; (void)sig;
    assert(type == LDN_PKT_SYNC_NETWORK && body_len == sizeof(ldn_network_info_t));
    memcpy(&dummy_last_info, body, sizeof dummy_last_info);
    dummy_tcp_cb_count++;
    return 0;
}

static void test_tcp_stream_framing(void) {
    // Verify coalesced + split TCP reads across 1-byte and partial-header boundaries
    setenv("DM_NET_MODE", "lan", 1);
    setenv("DM_NET_IFACE", "lo0", 1);
    dm_net_reset_for_test();

    dm_raw_sock lsn, tx, rx;
    assert(dm_raw_open(&lsn, 1) == 0);
    (void)dm_raw_set_opts(&lsn, 1, 0, 1);
    assert(dm_raw_bind(&lsn, 0x7f000001u, 0) == 0);
    struct sockaddr_in sin; socklen_t sl = sizeof sin;
    assert(getsockname(lsn.handle, (struct sockaddr *)&sin, &sl) == 0);
    uint16_t port = ntohs(sin.sin_port);
    assert(dm_raw_listen(&lsn, 2) == 0);

    assert(dm_raw_open(&tx, 1) == 0);
    assert(dm_raw_connect(&tx, 0x7f000001u, port, 1000) == 0);
    for (int i = 0; i < 50; i++) {
        if (dm_raw_accept(&lsn, &rx, NULL, NULL) == 0) break;
        dm_guest_sleep_ns(5000000);
    }
    assert(rx.handle >= 0);

    ldn_network_info_t a = {0}, b = {0};
    a.network_id.intent_id.local_communication_id = 0x010015100B514000ull;
    a.ldn.node_count = 1;
    b.network_id.intent_id.local_communication_id = 0x01006F8002326000ull;
    b.ldn.node_count = 2;

    uint8_t p1[LDN_PACKET_BUF], p2[LDN_PACKET_BUF];
    size_t l1 = ldn_encode_packet(LDN_PKT_SYNC_NETWORK, &a, sizeof a, p1);
    size_t l2 = ldn_encode_packet(LDN_PKT_SYNC_NETWORK, &b, sizeof b, p2);
    assert(l1 > 12 && l2 > 12);

    uint8_t rx_buf[LDN_TCP_RX_CAP];
    size_t rx_len = 0;
    uint64_t sig = 0;
    dummy_tcp_cb_count = 0;

    // Send 5 bytes of header 1 (partial header)
    assert(dm_raw_sendto(&tx, p1, 5, 0, 0) == 5);
    dm_guest_sleep_ns(5000000);
    assert(ldn_drain_tcp_stream(&rx, rx_buf, &rx_len, dummy_on_pkt, NULL, 0, &sig) == 0);
    assert(dummy_tcp_cb_count == 0);

    // Send remainder of packet 1 coalesced with ALL of packet 2 in a single stream write
    uint8_t combined[LDN_PACKET_BUF * 2];
    memcpy(combined, p1 + 5, l1 - 5);
    memcpy(combined + (l1 - 5), p2, l2);
    size_t comb_len = (l1 - 5) + l2;
    assert(dm_raw_sendto(&tx, combined, comb_len, 0, 0) == (long)comb_len);
    dm_guest_sleep_ns(10000000);
    assert(ldn_drain_tcp_stream(&rx, rx_buf, &rx_len, dummy_on_pkt, NULL, 0, &sig) == 0);
    assert(dummy_tcp_cb_count == 2);
    assert(dummy_last_info.ldn.node_count == 2);
    assert(dummy_last_info.network_id.intent_id.local_communication_id == 0x01006F8002326000ull);

    // Send trailing packet 3 then immediately close tx to verify POLLIN | POLLHUP drains before close
    ldn_network_info_t c_info = {0};
    c_info.network_id.intent_id.local_communication_id = 0x0100ABF008968000ull;
    c_info.ldn.node_count = 3;
    uint8_t p3[LDN_PACKET_BUF];
    size_t l3 = ldn_encode_packet(LDN_PKT_SYNC_NETWORK, &c_info, sizeof c_info, p3);
    assert(l3 > 12);
    assert(dm_raw_sendto(&tx, p3, l3, 0, 0) == (long)l3);
    dm_raw_close(&tx);
    dm_guest_sleep_ns(10000000);
    dm_raw_sock *sp[1] = { &rx };
    int16_t ev[1] = { DM_POLLIN }, rev[1] = { 0 };
    assert(dm_raw_poll(sp, ev, rev, 1, 50) > 0);
    assert((rev[0] & (DM_POLLIN | DM_POLLHUP)) != 0);
    int drc = ldn_drain_tcp_stream(&rx, rx_buf, &rx_len, dummy_on_pkt, NULL, 0, &sig);
    assert(drc == -1);   // EOF after draining trailing frame
    assert(dummy_tcp_cb_count == 3);
    assert(dummy_last_info.ldn.node_count == 3);

    dm_raw_close(&rx);
    dm_raw_close(&lsn);
}

int main(void) {
    // 0. Offline mode keeps nn::ldn disabled
    unsetenv("DM_NET_MODE");
    dm_net_reset_for_test();
    assert(h_ldn_Init() == RES_FAIL && h_ldn_State() == LDN_STATE_NONE);

    // 1. Unit-test zero-run RLE codec & TCP stream framing
    test_rle_codec();
    test_tcp_stream_framing();

    // 2. End-to-end AP <-> Station discovery, handshake, advertise update, and background teardown
    uint16_t ap_port = 21452, sta_port = 21453;
    char peers_env[64];
    snprintf(peers_env, sizeof peers_env, "127.0.0.1:%u", ap_port);
    setenv("DM_NET_MODE", "lan", 1);
    setenv("DM_NET_IFACE", "lo0", 1);
    setenv("DM_LDN_PEERS", peers_env, 1);
    setenv("DM_LDN_SCAN_MS", "60", 1);
    setenv("DM_TITLE_ID", "010015100B514000", 1);
    dm_net_reset_for_test();

    ldn_ctx_t ap = {
        .mu = PTHREAD_MUTEX_INITIALIZER,
        .cv = PTHREAD_COND_INITIALIZER,
        .udp = { .handle = -1 },
        .tcp = { .handle = -1 },
        .ev_binding = 1,
    };

    // Start AP on ap_port and global Station (g_ldn) on sta_port
    assert(ldn_ctx_init(&ap, ap_port) == RES_OK);
    assert(ldn_ctx_open_ap(&ap) == RES_OK);

    ldn_network_config_t ncfg = {0};
    ncfg.intent_id.local_communication_id = UINT64_MAX;   // -1 -> auto-resolves to DM_TITLE_ID
    ncfg.intent_id.scene_id = 7;
    ncfg.node_count_max = 4;
    ncfg.local_communication_version = 3;
    ldn_security_config_t scfg = { .security_mode = 1, .passphrase_size = 16 };
    ldn_user_config_t ap_user = {0};
    snprintf(ap_user.user_name, sizeof ap_user.user_name, "HostMac");
    assert(ldn_ctx_create_network(&ap, &ncfg, &scfg, NULL, &ap_user) == RES_OK);
    assert(ldn_ctx_set_advertise(&ap, "room-v1", 7) == RES_OK);

    char sta_port_str[16];
    snprintf(sta_port_str, sizeof sta_port_str, "%u", sta_port);
    setenv("DM_LDN_PORT", sta_port_str, 1);
    assert(h_ldn_Init() == RES_OK);
    h_ldn_Attach((void *)(uintptr_t)2);
    assert(h_ldn_OpenSta() == RES_OK && h_ldn_State() == LDN_STATE_STATION);

    uint32_t lip = 0, lmask = 0;
    assert(h_ldn_Ip(&lip, &lmask) == RES_OK && lip == 0x7f000001u);

    ldn_scan_filter_t filt = {0};
    filt.network_id.intent_id.local_communication_id = UINT64_MAX;
    filt.network_id.intent_id.scene_id = 7;
    filt.flag = LDN_FILTER_LOCAL_COMM_ID | LDN_FILTER_SCENE_ID;
    ldn_network_info_t scanned[4];
    int found = 0;
    assert(h_ldn_Scan(scanned, &found, 4, &filt, 0) == RES_OK);
    assert(found == 1);
    assert(scanned[0].network_id.intent_id.local_communication_id == 0x010015100B514000ull);
    assert(scanned[0].ldn.node_count == 1);
    assert(scanned[0].ldn.advertise_data_size == 7 && memcmp(scanned[0].ldn.advertise_data, "room-v1", 7) == 0);
    assert(strcmp(scanned[0].ldn.nodes[0].user_name, "HostMac") == 0);

    // ScanFilter with oversized ssid.length (255) must clamp safely without OOB read (ASan checks this).
    ldn_scan_filter_t bad_filt = {0};
    bad_filt.ssid.length = 255;
    memset(bad_filt.ssid.raw, 'x', LDN_SSID_MAX);
    bad_filt.flag = LDN_FILTER_SSID;
    (void)ldn_filter_matches(&bad_filt, &scanned[0]);

    // Connect Station -> AP
    ldn_user_config_t sta_user = {0};
    snprintf(sta_user.user_name, sizeof sta_user.user_name, "GuestPhone");
    assert(h_ldn_Connect(&scanned[0], &scfg, &sta_user, 3, 0) == RES_OK);
    assert(h_ldn_State() == LDN_STATE_STATION_CONNECTED);
    assert(atomic_load(&g_ev_signals[1]) >= 1);
    assert(atomic_load(&g_ev_signals[2]) >= 1);

    ldn_network_info_t live = {0};
    ldn_node_latest_update_t upd[8] = {0};
    assert(h_ldn_NetInfoUpd(&live, upd, 8) == RES_OK);
    assert(live.ldn.node_count == 2);
    assert(strcmp(live.ldn.nodes[0].user_name, "HostMac") == 0);
    assert(strcmp(live.ldn.nodes[1].user_name, "GuestPhone") == 0);
    assert((upd[0].state_change & LDN_CHG_CONNECT) != 0);
    assert((upd[1].state_change & LDN_CHG_CONNECT) != 0);

    // Status snapshot & in-game menu status report connected room cleanly
    {
        int ldn_st = 0, ldn_peers = 0;
        char room[48] = {0}, nt[96] = {0}, ns[160] = {0};
        assert(dm_ldn_status_snapshot(&ldn_st, &ldn_peers, room, sizeof room) == 1);
        assert(ldn_st == LDN_STATE_STATION_CONNECTED && ldn_peers == 1);
        assert(strcmp(room, "HostMac") == 0);
        assert(dm_menu_net_status(nt, (int)sizeof nt, ns, (int)sizeof ns) == true);
        assert(strstr(nt, "LAN") != NULL || strstr(nt, "AWDL") != NULL);
        assert(strstr(ns, "Connected") != NULL);
    }

    // AP updates advertise data -> pushed over TCP SyncNetwork to Station
    assert(ldn_ctx_set_advertise(&ap, "race-starting", 13) == RES_OK);
    for (int i = 0; i < 40; i++) {
        assert(h_ldn_NetInfo(&live) == RES_OK);
        if (live.ldn.advertise_data_size == 13) break;
        dm_guest_sleep_ns(10000000);
    }
    assert(live.ldn.advertise_data_size == 13 && memcmp(live.ldn.advertise_data, "race-starting", 13) == 0);

    // AP Rejects Station -> Station disconnects cleanly
    {
        uint32_t sta_ip = live.ldn.nodes[1].ipv4_address;
        uint64_t ap_sig = 0;
        dm_host_mutex_lock(&ap.mu);
        int kicked = 0;
        for (int i = 0; i < LDN_STATION_MAX; i++) {
            if (ap.stations[i].status == 2 && ap.net_info.ldn.nodes[1 + i].ipv4_address == sta_ip) {
                ldn_close_station_locked(&ap, i);
                kicked = 1;
            }
        }
        if (kicked && ldn_ap_sync_nodes_locked(&ap)) ap_sig = ap.ev_binding;
        pthread_mutex_unlock(&ap.mu);
        assert(kicked == 1);
        if (ap_sig) ldn_fire_event_unlocked(ap_sig);
        for (int i = 0; i < 50 && h_ldn_State() == LDN_STATE_STATION_CONNECTED; i++) dm_guest_sleep_ns(10000000);
        assert(h_ldn_State() == LDN_STATE_STATION);
    }

    // Reconnect and test iOS background suspend teardown
    assert(h_ldn_Connect(&scanned[0], &scfg, &sta_user, 3, 0) == RES_OK);
    assert(h_ldn_State() == LDN_STATE_STATION_CONNECTED);

    // Simulate iOS app backgrounding -> tears down station TCP session cleanly
    dm_ldn_on_focus(3);
    assert(h_ldn_State() == LDN_STATE_STATION);
    assert(h_ldn_DiscReason() == LDN_DISC_SYSTEM);

    h_ldn_Fini();
    ldn_ctx_finalize(&ap);
    dm_net_shutdown();
    puts("ok t_ldn_mitm");
    return 0;
}
