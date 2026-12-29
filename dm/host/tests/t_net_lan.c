// LAN BSD socket multiplexer, private-subnet guard, TCP/UDP + mixed EventFd Poll/Select, and nn::nifm tests.
#include "../hle_net.c"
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

static void make_horizon_sin(uint8_t out[16], uint32_t ip_host, uint16_t port_host) {
    memset(out, 0, 16);
    out[0] = 16;
    out[1] = 2;
    out[2] = (uint8_t)(port_host >> 8);
    out[3] = (uint8_t)port_host;
    out[4] = (uint8_t)(ip_host >> 24);
    out[5] = (uint8_t)(ip_host >> 16);
    out[6] = (uint8_t)(ip_host >> 8);
    out[7] = (uint8_t)ip_host;
}

static uint16_t read_horizon_port(const uint8_t in[16]) {
    return (uint16_t)((unsigned)in[2] << 8 | in[3]);
}

int main(void) {
    // 1. Default DM_NET_MODE=off keeps TCP disabled and nifm unavailable
    unsetenv("DM_NET_MODE");
    dm_net_reset_for_test();
    assert(dm_net_mode() == DM_NET_OFF);
    assert(h_nifm_Available() == 0);
    assert(dm_sk_socket(2, 1, 0) == -1 && dm_sk_errno() == SK_ENETDOWN);

    // 2. Private-subnet policy check
    assert(dm_net_ip_allowed(0x7f000001u, 0, 0) == 1);   // 127.0.0.1
    assert(dm_net_ip_allowed(0x0a000001u, 0, 0) == 1);   // 10.0.0.1
    assert(dm_net_ip_allowed(0xac1f0001u, 0, 0) == 1);   // 172.31.0.1
    assert(dm_net_ip_allowed(0xc0a8010au, 0, 0) == 1);   // 192.168.1.10
    assert(dm_net_ip_allowed(0xa9fe0102u, 0, 0) == 1);   // 169.254.1.2
    assert(dm_net_ip_allowed(0x64400001u, 0, 0) == 1);   // 100.64.0.1 (CGNAT)
    assert(dm_net_ip_allowed(0x08080808u, 0, 0) == 0);   // 8.8.8.8 (public DNS blocked)
    assert(dm_net_ip_allowed(0x01010101u, 0, 0) == 0);   // 1.1.1.1 (public blocked)
    assert(dm_net_ip_allowed(0xe0000001u, 0, 0) == 0);   // 224.0.0.1 (multicast blocked)
    assert(dm_net_ip_allowed(0xffffffffu, 0, 1) == 1);   // broadcast allowed only when allow_bcast=1
    assert(dm_net_ip_allowed(0xffffffffu, 0, 0) == 0);

    // 3. Switch to LAN mode pinned to lo0 for deterministic CI/sandbox testing
    setenv("DM_NET_MODE", "lan", 1);
    setenv("DM_NET_IFACE", "lo0", 1);
    dm_net_reset_for_test();
    assert(dm_net_mode() == DM_NET_LAN);
    assert(h_nifm_Available() == 1);
    h_nifm_Submit();
    assert(h_nifm_OnHold() == 1);   // 1st query holds (Pikmin 4 / Hades contract)
    assert(h_nifm_OnHold() == 0);   // 2nd query settles
    assert(h_nifm_HandleReqRes() == RES_OK);
    uint32_t ip_nbo = 0, mask_nbo = 0, gw_nbo = 0;
    assert(dm_nifm_get_ip_config_nbo(&ip_nbo, &mask_nbo, &gw_nbo, NULL, NULL) == RES_OK);
    assert(ntohl(ip_nbo) == 0x7f000001u);

    // 4. Real Darwin UDP send/recv + public IP rejection
    int u1 = dm_sk_socket(2, 2, 0);
    int u2 = dm_sk_socket(2, 2, 0);
    assert(u1 >= DM_LOCAL_FD_BASE && u2 >= DM_LOCAL_FD_BASE && u1 != u2);
    uint8_t sa1[16], sa2[16], pub[16];
    make_horizon_sin(sa1, 0x7f000001u, 0);
    make_horizon_sin(sa2, 0x7f000001u, 0);
    assert(dm_sk_bind(u1, sa1, 16) == 0);
    assert(dm_sk_bind(u2, sa2, 16) == 0);
    unsigned sl = 16;
    assert(dm_sk_name(u2, sa2, &sl, 0) == 0 && read_horizon_port(sa2) != 0);

    // Sending to 8.8.8.8:53 must fail with Horizon ENETDOWN (100)
    make_horizon_sin(pub, 0x08080808u, 53);
    assert(dm_sk_sendto(u1, "nope", 4, 0, pub, 16) == -1 && dm_sk_errno() == SK_ENETDOWN);

    // Valid private/loopback UDP round-trip
    assert(dm_sk_sendto(u1, "lan-udp", 7, 0, sa2, 16) == 7);
    sk_pollfd pfd = { .fd = u2, .events = SK_POLLIN, .revents = 0 };
    assert(dm_sk_poll(&pfd, 1, 1000) == 1 && (pfd.revents & SK_POLLIN));
    char rx[32] = {0};
    uint8_t from[16] = {0}; unsigned fl = 16;
    assert(dm_sk_recvfrom(u2, rx, sizeof rx, 0, from, &fl) == 7 && memcmp(rx, "lan-udp", 7) == 0);
    assert(dm_sk_close(u1) == 0 && dm_sk_close(u2) == 0);

    // 5. Real Darwin TCP listen / non-blocking connect / poll / accept / send / recv + mixed EventFd Select
    int srv = dm_sk_socket(2, 1, 0);
    assert(srv >= DM_LOCAL_FD_BASE);
    int one = 1;
    assert(dm_sk_setopt(srv, 0xffff, 4, &one, sizeof one) == 0);   // SO_REUSEADDR
    assert(dm_sk_setopt(srv, 6, 1, &one, sizeof one) == 0);        // TCP_NODELAY
    uint8_t srv_sa[16];
    make_horizon_sin(srv_sa, 0x7f000001u, 0);
    assert(dm_sk_bind(srv, srv_sa, 16) == 0);
    sl = 16;
    assert(dm_sk_name(srv, srv_sa, &sl, 0) == 0 && read_horizon_port(srv_sa) != 0);
    assert(dm_sk_listen(srv, 4) == 0);

    // Public TCP connect must also be blocked
    int cli = dm_sk_socket(2, 1 | SK_SOCK_NONBLOCK, 0);
    assert(cli >= DM_LOCAL_FD_BASE);
    assert(dm_sk_connect(cli, pub, 16) == -1 && dm_sk_errno() == SK_ENETDOWN);

    int rc = dm_sk_connect(cli, srv_sa, 16);
    assert(rc == 0 || (rc == -1 && dm_sk_errno() == SK_EINPROGRESS));

    sk_pollfd cp = { .fd = cli, .events = SK_POLLOUT, .revents = 0 };
    assert(dm_sk_poll(&cp, 1, 1000) == 1 && (cp.revents & SK_POLLOUT));
    int so_err = -1; unsigned el = sizeof so_err;
    assert(dm_sk_getopt(cli, 0xffff, 0x1007, &so_err, &el) == 0 && so_err == 0);

    uint8_t peer_sa[16] = {0}; unsigned pl = 16;
    int acc = dm_sk_accept(srv, peer_sa, &pl);
    assert(acc >= DM_LOCAL_FD_BASE);

    // Multiplex EventFd + live TCP socket simultaneously in Select
    int efd = h_sk_EventFd(0, 6);
    assert(efd >= DM_LOCAL_FD_BASE);
    assert(dm_sk_sendto(cli, "hello-tcp", 9, 0, NULL, 0) == 9);
    assert(h_sk_EventFdWrite(efd, 1) == 0);

    uint64_t rset[16] = {0};
    rset[acc >> 6] |= 1ull << (acc & 63);
    rset[efd >> 6] |= 1ull << (efd & 63);
    int64_t tv[2] = { 1, 0 };
    int sel = dm_sk_select((acc > efd ? acc : efd) + 1, rset, NULL, NULL, tv);
    assert(sel >= 1);

    memset(rx, 0, sizeof rx);
    assert(dm_sk_recvfrom(acc, rx, sizeof rx, 0, NULL, NULL) == 9 && memcmp(rx, "hello-tcp", 9) == 0);

    assert(dm_sk_close(efd) == 0);
    assert(dm_sk_close(acc) == 0);
    assert(dm_sk_close(cli) == 0);
    assert(dm_sk_close(srv) == 0);

    dm_net_shutdown();
    puts("ok t_net_lan");
    return 0;
}
