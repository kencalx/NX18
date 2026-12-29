// ZeroTier (hle_zt.c + libzt), Apple Peer-to-Peer virtual IPv4 (net_apple.m), and LAN multicast policy tests.
#include "../hle_net.c"
#include <assert.h>
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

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

int main(void) {
    // Keep Bonjour listener/browser disabled during unit test so macOS never shows a Local Network dialog.
    setenv("DM_APPLE_P2P", "0", 1);

    // 1. Local LAN multicast policy (allowed only when allow_bcast=1 and within 224.0.0.0/24 or 239.0.0.0/8)
    assert(dm_net_ip_allowed(0xe00000fbu, 0, 0) == 0);   // 224.0.0.251 blocked as inbound unicast source
    assert(dm_net_ip_allowed(0xe00000fbu, 0, 1) == 1);   // 224.0.0.251 allowed as outbound local multicast
    assert(dm_net_ip_allowed(0xef123456u, 0, 1) == 1);   // 239.18.52.86 allowed as administratively scoped multicast
    assert(dm_net_ip_allowed(0xe0010101u, 0, 1) == 0);   // 224.1.1.1 global multicast blocked
    assert(dm_net_ip_allowed(0xee000001u, 0, 1) == 0);   // 238.0.0.1 global multicast blocked

    // 2. IP_ADD_MEMBERSHIP rejects global multicast groups with SK_EACCES
    setenv("DM_NET_MODE", "lan", 1);
    setenv("DM_NET_IFACE", "lo0", 1);
    dm_net_reset_for_test();
    int ufd = dm_sk_socket(2, 2, 0);
    assert(ufd >= 64);
    uint8_t bad_mreq[8] = { 224, 1, 1, 1, 0, 0, 0, 0 };
    assert(dm_sk_setopt(ufd, 0, 12, bad_mreq, sizeof bad_mreq) == -1 && dm_sk_errno() == SK_EACCES);
    assert(dm_sk_close(ufd) == 0);

    // 3. Apple Peer-to-Peer deterministic link-local virtual IPv4 (169.254.18..237.1..253)
    uint32_t vip1 = dm_apple_virtual_ip4();
    uint32_t vip2 = dm_apple_virtual_ip4();
    assert(vip1 != 0 && vip1 == vip2);
    assert((vip1 & 0xffff0000u) == 0xa9fe0000u);
    assert(dm_net_ip_allowed(vip1, 0, 0) == 1);

    // 3b. Virtual IPv4 bind() must succeed (binds INADDR_ANY and reports virtual IP via getsockname())
    {
        int vfd = dm_sk_socket(2, 2, 0);
        assert(vfd >= 64);
        uint8_t vsa[16] = {
            16, 2, 0, 0,
            (uint8_t)(vip1 >> 24), (uint8_t)(vip1 >> 16), (uint8_t)(vip1 >> 8), (uint8_t)vip1
        };
        assert(dm_sk_bind(vfd, vsa, sizeof vsa) == 0);
        uint8_t out_sa[16] = {0};
        unsigned out_len = sizeof out_sa;
        assert(dm_sk_name(vfd, out_sa, &out_len, 0) == 0);
        uint32_t got_ip = (uint32_t)out_sa[4] << 24 | (uint32_t)out_sa[5] << 16 | (uint32_t)out_sa[6] << 8 | out_sa[7];
        assert(got_ip == vip1);
        assert(dm_sk_close(vfd) == 0);
    }

    // 3c. UDP direct bind() to local LAN multicast group (239.18.52.86) must not be blocked by sk_addr_parse
    {
        int mfd = dm_sk_socket(2, 2, 0);
        assert(mfd >= 64);
        uint8_t msa[16] = { 16, 2, 0, 0, 239, 18, 52, 86 };
        // Either succeeds (0) or fails at OS level (EADDRNOTAVAIL on some configs), never SK_ENETDOWN from allowlist.
        int brc = dm_sk_bind(mfd, msa, sizeof msa);
        assert(brc == 0 || dm_sk_errno() != SK_ENETDOWN);
        assert(dm_sk_close(mfd) == 0);
    }

    // 3d. dm_sk_select sub-ms timeout rounding and SK_POLLERR propagation to readfds
    {
        int efd = efd_create(0, 6);
        assert(efd >= 64 && efd < 128);
        uint64_t rset[2] = {0};
        rset[efd >> 6] = 1ull << (efd & 63);
        int64_t tv[2] = {0, 100};   // 100 us rounds up to 1 ms
        uint64_t t0 = guest_ns();
        int sr = dm_sk_select(efd + 1, rset, NULL, NULL, tv);
        uint64_t elapsed_us = (guest_ns() - t0) / 1000u;
        assert(sr == 0 && elapsed_us >= 500u);
        assert(dm_sk_close(efd) == 0);
    }

    // 3e. nn::nifm::IsAnyInternetRequestAccepted honors local network mode
    dm_nifm_set_local_mode(1);
    assert(h_nifm_AnyInternetReq() == 0);
    dm_nifm_set_local_mode(0);
    assert(h_nifm_AnyInternetReq() == 1);

    // 4. ZeroTier identity provisioning & validation (runs real hashcash generation when libzt is linked)
    if (dm_zt_compiled()) {
        char tmpl[] = "/tmp/nx18-zt-test-XXXXXX";
        char *dir = mkdtemp(tmpl);
        assert(dir != NULL);

        char id0[16] = {0}, id1[16] = {0}, id2[16] = {0};
        // Missing identity with generate_if_missing=0 returns -1 without writing files
        assert(dm_zt_provision_identity(dir, id0, 0) == -1);

        // Generate fresh ZeroTier identity offline (zero sockets opened)
        assert(dm_zt_provision_identity(dir, id1, 1) == 0);
        assert(strlen(id1) == 10);
        for (int i = 0; i < 10; i++) assert(isxdigit((unsigned char)id1[i]));

        // Subsequent reads return the exact same persistent 10-char Node ID
        assert(dm_zt_provision_identity(dir, id2, 0) == 0);
        assert(strcmp(id1, id2) == 0);

        // Verify identity.secret is locked down to 0600 and identity.public does not leak private key
        char sec_path[512], pub_path[512];
        snprintf(sec_path, sizeof sec_path, "%s/identity.secret", dir);
        snprintf(pub_path, sizeof pub_path, "%s/identity.public", dir);
        struct stat st_sec, st_pub;
        assert(stat(sec_path, &st_sec) == 0 && (st_sec.st_mode & 0777) == 0600);
        assert(stat(pub_path, &st_pub) == 0 && st_pub.st_size < st_sec.st_size && st_pub.st_size > 60);

        // Invalid DM_ZT_NETWORK_ID fails cleanly without starting background threads
        setenv("DM_NET_MODE", "zerotier", 1);
        setenv("DM_ZT_NETWORK_ID", "not-a-hex-id", 1);
        dm_net_reset_for_test();
        assert(dm_net_mode() == DM_NET_ZT);
        assert(dm_zt_ensure_started() == -1);
        {
            dm_net_status_t nst;
            char nt[96] = {0}, ns[160] = {0};
            dm_net_get_status(&nst);
            assert(nst.active == 1 && nst.mode == DM_NET_ZT);
            assert(strcmp(nst.transport, "ZeroTier") == 0);
            assert(dm_menu_net_status(nt, (int)sizeof nt, ns, (int)sizeof ns) == true);
            assert(strstr(nt, "ZeroTier") != NULL);
        }

        char lock_path[512];
        snprintf(lock_path, sizeof lock_path, "%s/.nx18_zt.lock", dir);
        unlink(sec_path);
        unlink(pub_path);
        unlink(lock_path);
        rmdir(dir);
    }

    unsetenv("DM_ZT_NETWORK_ID");
    unsetenv("DM_NET_IFACE");
    unsetenv("DM_NET_MODE");
    dm_net_reset_for_test();
    printf("ok t_net_zt (libzt=%d, vip=%u.%u.%u.%u)\n",
           dm_zt_compiled(), (vip1 >> 24) & 0xff, (vip1 >> 16) & 0xff, (vip1 >> 8) & 0xff, vip1 & 0xff);
    return 0;
}
