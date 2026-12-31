// Networking:
// - Default (DM_NET_MODE=off/unset): all remote networking unavailable, EventFd and in-memory loopback UDP work offline with zero Darwin sockets opened
//   (RakNet startup datagram in Divinity: Original Sin 2; Unity 6 baselib_Socket / UnityTransport solo play in Chained Beasts).
// - DM_NET_MODE=lan: real IPv4 UDP & TCP via non-blocking Darwin BSD sockets strictly scoped to private/LAN subnets (both outbound and inbound), plus nn::nifm IP reporting.
// - DM_NET_MODE=zerotier: embedded userspace ZeroTier (libzt + lwIP in hle_zt.c) with directed subnet-broadcast translation and zero OS VPN entitlements.
#include "hle_net.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

void dm_guest_sleep_ns(int64_t ns);
int dm_guest_cond_wait_ns(pthread_cond_t *c, pthread_mutex_t *m, int64_t ns);   // hle_thread.c

// Weak fallback definitions when hle_zt.c or net_apple.m are not linked (e.g. standalone unit tests).
__attribute__((weak)) int dm_apple_net_enabled(void) { return 0; }
__attribute__((weak)) int dm_apple_force_p2p(void) { return 0; }
__attribute__((weak)) void dm_apple_net_ensure(uint32_t lan_ip_host, uint32_t lan_mask_host) { (void)lan_ip_host; (void)lan_mask_host; }
__attribute__((weak)) void dm_apple_net_stop(void) {}
__attribute__((weak)) uint32_t dm_apple_virtual_ip4(void) { return 0; }
__attribute__((weak)) void dm_apple_set_ldn_port(uint16_t port_host) { (void)port_host; }
__attribute__((weak)) void dm_apple_set_room_meta(const char *title_id, const char *player_name, const char *game_name, int hosting, int players, int max_players) {
    (void)title_id; (void)player_name; (void)game_name; (void)hosting; (void)players; (void)max_players;
}
__attribute__((weak)) int dm_apple_peer_count(void) { return 0; }
#ifndef DM_HAVE_LDN_IN_TU
__attribute__((weak)) int dm_ldn_status_snapshot(int *out_state, int *out_peer_count, char *out_room, size_t room_cap) {
    if (out_state) *out_state = 0;
    if (out_peer_count) *out_peer_count = 0;
    if (out_room && room_cap) out_room[0] = '\0';
    return 0;
}
#endif
__attribute__((weak)) size_t dm_apple_discovered_peers(uint32_t *out_ips, uint16_t *out_ports, size_t max_peers) { (void)out_ips; (void)out_ports; (void)max_peers; return 0; }
__attribute__((weak)) int dm_apple_is_p2p_peer(uint32_t ip_host) { (void)ip_host; return 0; }
__attribute__((weak)) int dm_apple_has_p2p_peers(void) { return 0; }
__attribute__((weak)) long dm_apple_p2p_sendto_udp(int darwin_udp_fd, uint32_t dst_ip_host, uint16_t dst_port_host, const void *buf, size_t len) {
    (void)darwin_udp_fd; (void)dst_ip_host; (void)dst_port_host; (void)buf; (void)len; return -1;
}
__attribute__((weak)) int dm_apple_p2p_redirect_tcp_connect(uint32_t dst_ip_host, uint16_t dst_port_host, uint16_t *out_local_proxy_port) {
    (void)dst_ip_host; (void)dst_port_host; (void)out_local_proxy_port; return -1;
}
__attribute__((weak)) void dm_apple_translate_loopback_udp(uint32_t *ip_host, uint16_t *port_host) { (void)ip_host; (void)port_host; }
__attribute__((weak)) void dm_apple_translate_loopback_tcp(uint32_t *ip_host, uint16_t *port_host) { (void)ip_host; (void)port_host; }

__attribute__((weak)) int dm_zt_compiled(void) { return 0; }
__attribute__((weak)) int dm_zt_provision_identity(const char *storage_dir, char out_node_id[16], int generate_if_missing) {
    (void)storage_dir; (void)generate_if_missing; if (out_node_id) out_node_id[0] = '\0'; return -1;
}
__attribute__((weak)) int dm_zt_ensure_started(void) { return -1; }
__attribute__((weak)) void dm_zt_stop(void) {}
__attribute__((weak)) uint64_t dm_zt_node_id(void) { return 0; }
__attribute__((weak)) int dm_zt_get_ip4(uint32_t *ip_host, uint32_t *mask_host) { (void)ip_host; (void)mask_host; return -1; }
__attribute__((weak)) int dm_zt_socket(int sock_type, int *out_horizon_err) { (void)sock_type; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_close(int zfd) { (void)zfd; return -1; }
__attribute__((weak)) int dm_zt_bind(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) { (void)zfd; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_connect(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) { (void)zfd; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_listen(int zfd, int backlog, int *out_horizon_err) { (void)zfd; (void)backlog; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_accept(int zfd, uint32_t *peer_ip_host, uint16_t *peer_port_host, int *out_horizon_err) { (void)zfd; (void)peer_ip_host; (void)peer_port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_shutdown(int zfd, int how, int *out_horizon_err) { (void)zfd; (void)how; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_disconnect_udp(int zfd, int *out_horizon_err) { (void)zfd; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_getsockname(int zfd, int peer, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err) { (void)zfd; (void)peer; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_setopt(int zfd, int level, int opt, int val, int *out_horizon_err) { (void)zfd; (void)level; (void)opt; (void)val; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) int dm_zt_geterror(int zfd, int *out_sock_err, int *out_horizon_err) { (void)zfd; if (out_sock_err) *out_sock_err = 100; if (out_horizon_err) *out_horizon_err = 100; return -1; }
__attribute__((weak)) long dm_zt_sendto(int zfd, const void *buf, size_t len, int flags, int has_dest, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) {
    (void)zfd; (void)buf; (void)len; (void)flags; (void)has_dest; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1;
}
__attribute__((weak)) long dm_zt_recvfrom(int zfd, void *buf, size_t len, int flags, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err) {
    (void)zfd; (void)buf; (void)len; (void)flags; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1;
}
__attribute__((weak)) int dm_zt_poll(const int *zfds, const int16_t *events, int16_t *revents, size_t n, int timeout_ms, int *out_horizon_err) {
    (void)zfds; (void)events; (void)revents; (void)n; (void)timeout_ms; if (out_horizon_err) *out_horizon_err = 100; return -1;
}

// ---------- Mode & Private-Subnet Policy ----------
static _Atomic int g_net_mode_cached = -1;
static _Atomic int g_nifm_local_mode = 0;

int dm_net_mode(void) {
    int m = atomic_load_explicit(&g_net_mode_cached, memory_order_acquire);
    if (m >= 0) return m;
    const char *e = getenv("DM_NET_MODE");
    if (!e || !*e || !strcasecmp(e, "0") || !strcasecmp(e, "off") || !strcasecmp(e, "none")) m = DM_NET_OFF;
    else if (!strcasecmp(e, "lan") || !strcasecmp(e, "wifi") || !strcasecmp(e, "local")) m = DM_NET_LAN;
    else if (!strcasecmp(e, "zerotier") || !strcasecmp(e, "zt")) {
        if (&dm_zt_compiled && dm_zt_compiled()) m = DM_NET_ZT;
        else {
            LOG("[RED] net: DM_NET_MODE=zerotier requested, but libzt is not linked in this build; falling back to LAN mode");
            m = DM_NET_LAN;
        }
    } else {
        LOG("[RED] net: unknown DM_NET_MODE=%s, keeping offline mode", e);
        m = DM_NET_OFF;
    }
    atomic_store_explicit(&g_net_mode_cached, m, memory_order_release);
    if (m != DM_NET_OFF) LOG("net: multiplayer transport mode = %s", m == DM_NET_ZT ? "ZeroTier (embedded libzt)" : "Local LAN (private subnets only)");
    return m;
}

int dm_net_ip_allowed(uint32_t ip, int allow_zero, int allow_bcast) {
    if (ip == 0) return allow_zero != 0;
    if (ip == 0xffffffffu) return allow_bcast != 0;
    if ((ip >> 24) == 127) return 1;                          // 127.0.0.0/8 loopback
    if ((ip >> 24) == 10) return 1;                           // 10.0.0.0/8 RFC1918
    if ((ip & 0xfff00000u) == 0xac100000u) return 1;          // 172.16.0.0/12 RFC1918
    if ((ip & 0xffff0000u) == 0xc0a80000u) return 1;          // 192.168.0.0/16 RFC1918
    if ((ip & 0xffff0000u) == 0xa9fe0000u) return 1;          // 169.254.0.0/16 link-local (Bonjour / AWDL P2P)
    if ((ip & 0xffc00000u) == 0x64400000u) return 1;          // 100.64.0.0/10 CGNAT / Tailscale / ZeroTier
    if (allow_bcast) {
        if ((ip & 0xffffff00u) == 0xe0000000u) return 1;      // 224.0.0.0/24 link-local LAN multicast
        if ((ip & 0xff000000u) == 0xef000000u) return 1;      // 239.0.0.0/8 administratively scoped LAN multicast
    }
    return 0;                                                 // public internet & global multicast blocked
}

static int lan_if_rank(const char *name, unsigned int flags, uint32_t ip, const char *want_if) {
    if (!(flags & IFF_UP) || !(flags & IFF_RUNNING)) return -1;
    if (!dm_net_ip_allowed(ip, 0, 0)) return -1;
    if (want_if && *want_if) return !strcmp(name, want_if) ? 100 : -1;
    if (flags & IFF_LOOPBACK) return 1;
    if (!strncmp(name, "en", 2)) return 50;
    if (!strncmp(name, "bridge", 6)) return 40;
    if (!strncmp(name, "utun", 4) || !strncmp(name, "zt", 2)) return 35;
    return 20;
}

int dm_net_primary_ip4(uint32_t *ip_host, uint32_t *mask_host, uint32_t *gw_host) {
    int mode = dm_net_mode();
    if (mode == DM_NET_OFF) return -1;
    if (mode == DM_NET_ZT) {
        if (!&dm_zt_ensure_started || dm_zt_ensure_started() != 0) return -1;
        uint32_t ip = 0, mask = 0;
        if (!&dm_zt_get_ip4 || dm_zt_get_ip4(&ip, &mask) != 0 || !ip) return -1;
        if (!mask) mask = 0xffffff00u;
        if (ip_host) *ip_host = ip;
        if (mask_host) *mask_host = mask;
        if (gw_host) *gw_host = (ip & mask) | 1u;
        return 0;
    }
    struct ifaddrs *ifa = NULL;
    int best_rank = -1;
    uint32_t best_ip = 0, best_mask = 0xffffff00u;
    if (getifaddrs(&ifa) == 0 && ifa) {
        const char *want_if = getenv("DM_NET_IFACE");
        for (struct ifaddrs *cur = ifa; cur; cur = cur->ifa_next) {
            if (!cur->ifa_addr || cur->ifa_addr->sa_family != AF_INET || !cur->ifa_name) continue;
            const struct sockaddr_in *sin = (const struct sockaddr_in *)cur->ifa_addr;
            uint32_t ip = ntohl(sin->sin_addr.s_addr);
            int rank = lan_if_rank(cur->ifa_name, cur->ifa_flags, ip, want_if);
            if (rank > best_rank) {
                best_rank = rank;
                best_ip = ip;
                if (cur->ifa_netmask && cur->ifa_netmask->sa_family == AF_INET) {
                    uint32_t m = ntohl(((const struct sockaddr_in *)cur->ifa_netmask)->sin_addr.s_addr);
                    best_mask = m ? m : 0xffffff00u;
                } else {
                    best_mask = (ip >> 24) == 127 ? 0xff000000u : 0xffffff00u;
                }
            }
        }
        freeifaddrs(ifa);
    }

    int has_real_lan = (best_rank > 1 && best_ip != 0 && (best_ip >> 24) != 127);
    if (&dm_apple_net_enabled && dm_apple_net_enabled()) {
        if (&dm_apple_net_ensure) dm_apple_net_ensure(has_real_lan ? best_ip : 0, has_real_lan ? best_mask : 0);
        // Routerless airplane/car mode (only lo0 or no IPv4) or explicit Force Apple P2P (hotel/isolated Wi-Fi):
        // expose our deterministic 169.254.x.y/16 virtual IPv4 backed by Network.framework AWDL tunnels.
        if ((&dm_apple_force_p2p && dm_apple_force_p2p()) || (!has_real_lan && (!getenv("DM_NET_IFACE") || !*getenv("DM_NET_IFACE")))) {
            uint32_t vip = &dm_apple_virtual_ip4 ? dm_apple_virtual_ip4() : 0;
            if (vip) {
                if (ip_host) *ip_host = vip;
                if (mask_host) *mask_host = 0xffff0000u;
                if (gw_host) *gw_host = 0xa9fe0001u;
                return 0;
            }
        }
    }

    if (best_rank < 0 || !best_ip) return -1;
    if (ip_host) *ip_host = best_ip;
    if (mask_host) *mask_host = best_mask;
    if (gw_host) *gw_host = (best_ip >> 24) == 127 ? 0x7f000001u : ((best_ip & best_mask) | 1u);
    return 0;
}

// ---------- nn::nifm ----------
static _Atomic int g_sk_inited;
void dm_socket_set_inited(int on) { atomic_store_explicit(&g_sk_inited, on != 0, memory_order_relaxed); }
HLE_FORCE("_ZN2nn6socket10InitializeERKNS0_6ConfigE", "connects to the bsd socket service; creates local/LAN/ZeroTier session", Result, h_socket_Initialize, const void *cfg) {
    (void)cfg;
    if (dm_net_mode() == DM_NET_ZT && &dm_zt_ensure_started) (void)dm_zt_ensure_started();
    dm_socket_set_inited(1);
    return RES_OK;
}
HLE_FORCE("_ZN2nn6socket8internal10InitializeEi", "connects to the bsd socket service (SDK 21 internal)", Result, h_socket_InitializeInternal, int n) {
    (void)n;
    if (dm_net_mode() == DM_NET_ZT && &dm_zt_ensure_started) (void)dm_zt_ensure_started();
    dm_socket_set_inited(1);
    return RES_OK;
}
HLE_FORCE("_ZN2nn6socket13IsInitializedEv", "whether the socket library was initialized", unsigned, h_socket_IsInitialized, void) { return atomic_load_explicit(&g_sk_inited, memory_order_relaxed); }
HLE_FORCE("_ZN2nn4nifm10InitializeEv", "connects to the nifm network management service", Result, h_nifm_Initialize, void) {
    if (dm_net_mode() == DM_NET_ZT && &dm_zt_ensure_started) (void)dm_zt_ensure_started();
    return RES_OK;
}

// Preserves the 1-query hold required by Pikmin 4's boot state machine and Hades' NetworkPollThread.
static _Atomic int g_nifm_hold;
static _Atomic uint64_t g_nifm_submit_ns;
void dm_nifm_set_local_mode(int on) { atomic_store_explicit(&g_nifm_local_mode, on != 0, memory_order_relaxed); }
void dm_nifm_submit_and_wait(void) {
    if (dm_net_mode() == DM_NET_ZT && &dm_zt_ensure_started) {
        (void)dm_zt_ensure_started();
        for (int i = 0; i < 100; i++) {
            uint32_t ip = 0;
            if (dm_net_primary_ip4(&ip, NULL, NULL) == 0 && ip != 0) break;
            dm_guest_sleep_ns(50000000);
        }
    }
    atomic_store(&g_nifm_hold, 0);
}
HLE_FORCE("_ZN2nn4nifm20SubmitNetworkRequestEv", "network request is on hold for the first query, then settles according to DM_NET_MODE", void, h_nifm_Submit, void) {
    if (dm_net_mode() == DM_NET_ZT && &dm_zt_ensure_started) (void)dm_zt_ensure_started();
    atomic_store_explicit(&g_nifm_submit_ns, guest_ns(), memory_order_release);
    atomic_store(&g_nifm_hold, 1);
}
HLE_FORCE("_ZN2nn4nifm20CancelNetworkRequestEv", "drops the pending network request", void, h_nifm_Cancel, void) {
    atomic_store_explicit(&g_nifm_submit_ns, 0, memory_order_release);
    atomic_store(&g_nifm_hold, 0);
}
HLE_FORCE("_ZN2nn4nifm22IsNetworkRequestOnHoldEv", "on hold for the first query after submission (or while ZeroTier assigns IPv4 up to 5s)", int, h_nifm_OnHold, void) {
    int h = atomic_load(&g_nifm_hold);
    while (h > 0 && !atomic_compare_exchange_weak(&g_nifm_hold, &h, h - 1)) {}
    if (h > 0) return 1;
    if (dm_net_mode() == DM_NET_ZT) {
        uint64_t sub = atomic_load_explicit(&g_nifm_submit_ns, memory_order_acquire);
        if (sub && (guest_ns() - sub) < UINT64_C(5000000000)) {
            uint32_t ip = 0;
            if (dm_net_primary_ip4(&ip, NULL, NULL) != 0 || !ip) return 1;
        }
    }
    return 0;
}
HLE_FORCE("_ZN2nn4nifm28IsAnyInternetRequestAcceptedERKNS0_12RequestStateE", "false when offline or local network mode is active", int, h_nifm_AnyInternetReqState, const void *state) {
    (void)state;
    if (dm_net_mode() == DM_NET_OFF || atomic_load_explicit(&g_nifm_local_mode, memory_order_relaxed)) return 0;
    uint32_t ip = 0;
    return dm_net_primary_ip4(&ip, NULL, NULL) == 0 && ip != 0;
}
HLE_FORCE("_ZN2nn4nifm28IsAnyInternetRequestAcceptedEv", "false when offline or local network mode is active", int, h_nifm_AnyInternetReq, void) {
    if (dm_net_mode() == DM_NET_OFF || atomic_load_explicit(&g_nifm_local_mode, memory_order_relaxed)) return 0;
    uint32_t ip = 0;
    return dm_net_primary_ip4(&ip, NULL, NULL) == 0 && ip != 0;
}
HLE_FORCE("_ZN2nn4nifm18IsNetworkAvailableEv", "reports LAN/ZeroTier availability when DM_NET_MODE != off", int, h_nifm_Available, void) {
    uint32_t ip = 0;
    return dm_net_primary_ip4(&ip, NULL, NULL) == 0 && ip != 0;
}
HLE_FORCE("_ZN2nn4nifm31HandleNetworkRequestErrorResultEv", "shows no system network screen", unsigned, h_nifm_HandleErr, void) { return 0; }
HLE_FORCE("_ZN2nn4nifm26HandleNetworkRequestResultEv", "RES_OK when LAN/ZeroTier IPv4 is ready, else RES_FAIL", Result, h_nifm_HandleReqRes, void) {
    uint32_t ip = 0;
    return (dm_net_primary_ip4(&ip, NULL, NULL) == 0 && ip != 0) ? RES_OK : RES_FAIL;
}
Result dm_nifm_get_ip_nbo(uint32_t *a) {
    uint32_t ip = 0;
    if (dm_net_primary_ip4(&ip, NULL, NULL) != 0 || !ip) {
        if (a) *a = 0;
        return RES_FAIL;
    }
    if (a) *a = htonl(ip);
    return RES_OK;
}
Result dm_nifm_get_ip_config_nbo(uint32_t *ip_nbo, uint32_t *mask_nbo, uint32_t *gw_nbo, uint32_t *dns1_nbo, uint32_t *dns2_nbo) {
    uint32_t ip = 0, mask = 0, gw = 0;
    if (dm_net_primary_ip4(&ip, &mask, &gw) != 0 || !ip) {
        if (ip_nbo) *ip_nbo = 0;
        if (mask_nbo) *mask_nbo = 0;
        if (gw_nbo) *gw_nbo = 0;
        if (dns1_nbo) *dns1_nbo = 0;
        if (dns2_nbo) *dns2_nbo = 0;
        return RES_FAIL;
    }
    if (ip_nbo) *ip_nbo = htonl(ip);
    if (mask_nbo) *mask_nbo = htonl(mask);
    if (gw_nbo) *gw_nbo = htonl(gw);
    if (dns1_nbo) *dns1_nbo = htonl(gw);
    if (dns2_nbo) *dns2_nbo = 0;
    return RES_OK;
}
HLE_FORCE("_ZN2nn4nifm26GetCurrentPrimaryIpAddressEPNS_6socket6InAddrE", "primary IPv4 address in network byte order", Result, h_nifm_GetIp, uint32_t *a) { return dm_nifm_get_ip_nbo(a); }
HLE_FORCE("_ZN2nn4nifm22GetCurrentProxySettingEPNS0_12ProxySettingE", "no proxy setting", Result, h_nifm_GetProxy, void *p) { (void)p; return RES_FAIL; }
HLE_FORCE("nnsslInitialize", "connects to the ssl service; offline creates no session (cut)", Result, h_ssl_Initialize, void) { return RES_OK; }
HLE_FORCE("nnsslFinalize", "pairs with nnsslInitialize (cut)", Result, h_ssl_Finalize, void) { return RES_OK; }

// ---------- BSD service: tagged guest descriptor table (64..191) ----------
#define DM_LOCAL_FD_BASE 64
enum {
    EFD_MAX = 128,
    SK_POLLIN = 1, SK_POLLPRI = 2, SK_POLLOUT = 4, SK_POLLERR = 8, SK_POLLHUP = 0x10, SK_POLLNVAL = 0x20, SK_POLLRDNORM = 0x40, SK_POLLWRNORM = 4,
    // Horizon errno numbers (Linux ABI)
    SK_EPERM = 1, SK_EINTR = 4, SK_EIO = 5, SK_EBADF = 9, SK_EAGAIN = 11, SK_ENOMEM = 12, SK_EACCES = 13, SK_EFAULT = 14,
    SK_EINVAL = 22, SK_EMFILE = 24, SK_EPIPE = 32, SK_ENOTSOCK = 88, SK_EDESTADDRREQ = 89, SK_EMSGSIZE = 90, SK_EPROTOTYPE = 91,
    SK_ENOPROTOOPT = 92, SK_EPROTONOSUPPORT = 93, SK_EOPNOTSUPP = 95, SK_EAFNOSUPPORT = 97, SK_EADDRINUSE = 98, SK_EADDRNOTAVAIL = 99,
    SK_ENETDOWN = 100, SK_ENETUNREACH = 101, SK_ECONNABORTED = 103, SK_ECONNRESET = 104, SK_ENOBUFS = 105, SK_EISCONN = 106,
    SK_ENOTCONN = 107, SK_ETIMEDOUT = 110, SK_ECONNREFUSED = 111, SK_EHOSTUNREACH = 113, SK_EALREADY = 114, SK_EINPROGRESS = 115,
    // Horizon flags & internal slot kinds
    SK_NONBLOCK = 0x800, SK_MSG_PEEK = 2, SK_MSG_DONTWAIT = 0x80,
    SK_EFD = 1, SK_UDP = 2, SK_DARWIN = 3, SK_ZT = 4,
    SK_SOCK_STREAM = 1, SK_SOCK_DGRAM = 2,
    SK_SOCK_NONBLOCK = 0x20000000, SK_SOCK_CLOEXEC = 0x10000000,
    SK_UDP_MAX = 65507, SK_QUEUE_MAX = 1024 * 1024, SK_PACKET_MAX = 256, SK_DEFAULT_BUF = 256 * 1024,
    SK_ENDLESS_MS = 500, SK_FAST_SLEEP_MS = 50,
};

static int sk_errno_from_darwin(int err) {
    switch (err) {
    case 0: return 0;
    case EPERM: return SK_EPERM;
    case EINTR: return SK_EINTR;
    case EIO: return SK_EIO;
    case EBADF: return SK_EBADF;
    case EAGAIN: return SK_EAGAIN;
    case ENOMEM: return SK_ENOMEM;
    case EACCES: return SK_EACCES;
    case EFAULT: return SK_EFAULT;
    case EINVAL: return SK_EINVAL;
    case EMFILE: case ENFILE: return SK_EMFILE;
    case EPIPE: return SK_EPIPE;
    case EINPROGRESS: return SK_EINPROGRESS;
    case EALREADY: return SK_EALREADY;
    case ENOTSOCK: return SK_ENOTSOCK;
    case EDESTADDRREQ: return SK_EDESTADDRREQ;
    case EMSGSIZE: return SK_EMSGSIZE;
    case EPROTOTYPE: return SK_EPROTOTYPE;
    case ENOPROTOOPT: return SK_ENOPROTOOPT;
    case EPROTONOSUPPORT: return SK_EPROTONOSUPPORT;
    case EOPNOTSUPP: return SK_EOPNOTSUPP;
    case EAFNOSUPPORT: return SK_EAFNOSUPPORT;
    case EADDRINUSE: return SK_EADDRINUSE;
    case EADDRNOTAVAIL: return SK_EADDRNOTAVAIL;
    case ENETDOWN: return SK_ENETDOWN;
    case ENETUNREACH: return SK_ENETUNREACH;
    case ECONNABORTED: return SK_ECONNABORTED;
    case ECONNRESET: return SK_ECONNRESET;
    case ENOBUFS: return SK_ENOBUFS;
    case EISCONN: return SK_EISCONN;
    case ENOTCONN: return SK_ENOTCONN;
    case ETIMEDOUT: return SK_ETIMEDOUT;
    case ECONNREFUSED: return SK_ECONNREFUSED;
    case EHOSTUNREACH: case EHOSTDOWN: return SK_EHOSTUNREACH;
    default: return SK_ENETDOWN;
    }
}

static __thread int t_skerr = SK_ENETDOWN;
static int *(*g_guest_errno)(void);
static _Atomic int g_guest_errno_ready;
static pthread_once_t g_guest_errno_once = PTHREAD_ONCE_INIT;
static void sk_find_guest_errno(void) {
    g_guest_errno = (int *(*)(void))guest_sym("__errno_location");
    atomic_store_explicit(&g_guest_errno_ready, 1, memory_order_release);
}
static int *sk_guest_errno(void) {
    if (!atomic_load_explicit(&g_guest_errno_ready, memory_order_acquire)) pthread_once(&g_guest_errno_once, sk_find_guest_errno);
    return g_guest_errno ? g_guest_errno() : NULL;
}
int dm_sk_errno(void) { int *e = sk_guest_errno(); return e ? *e : t_skerr; }
void dm_sk_set_errno(int error) { t_skerr = error; int *e = sk_guest_errno(); if (e) *e = error; }
static int sk_error(int error) { dm_sk_set_errno(error); return -1; }
static int sk_fail(void) { return sk_error(SK_ENETDOWN); }
#define SKF(m, cname, ...) HLE_FORCE(m, "NX 18 BSD descriptor service", int, cname, __VA_ARGS__)

typedef struct { int32_t fd; int16_t events, revents; } sk_pollfd;
typedef struct sk_packet { struct sk_packet *next; uint32_t addr; uint16_t port; size_t size; uint8_t data[]; } sk_packet;

static struct {
    uint64_t count, generation;
    int used;       // 0, SK_EFD, SK_UDP (loopback), SK_DARWIN, SK_ZT
    int sock_type;  // SK_SOCK_STREAM (1) or SK_SOCK_DGRAM (2)
    int host_fd;    // Darwin fd or libzt fd (-1 for SK_EFD / SK_UDP)
    int flags, fdflags;
    uint32_t addr, peer_addr, bound_virtual_addr;
    uint16_t port, peer_port;
    uint16_t wait_in, wait_out, wait_pri;
    int connected, connecting, listening, shut_read, shut_write, p2p_connected;
    int reuse, broadcast, keepalive, nodelay, rcvbuf, sndbuf, ip_tos, ip_ttl, mcast_ttl, mcast_loop;
    int no_offload;
    int64_t recv_timeout, send_timeout;
    sk_packet *head, *tail;
    size_t queued;
    unsigned packets;
} g_efd[EFD_MAX];

static uint64_t g_sk_generation;
static uint16_t g_sk_ephemeral = 49152;
static pthread_mutex_t g_efd_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_efd_c = PTHREAD_COND_INITIALIZER;

// ---------- Host Network Wakeup Pump (lazy; zero threads in DM_NET_OFF; waiter-driven) ----------
static int g_pump_started = 0;
static int g_pump_stop = 0;
static int g_pump_pipe[2] = {-1, -1};
static pthread_t g_pump_thr;
static int g_live_net_socks = 0;
static int g_net_waiters = 0;
static int g_pending_close_darwin[EFD_MAX * 2];
static int g_pending_close_darwin_n = 0;
static int g_pending_close_zt[EFD_MAX * 2];
static int g_pending_close_zt_n = 0;

static void pump_poke_locked(void) {
    if (g_pump_pipe[1] >= 0) {
        uint8_t b = 1;
        (void)write(g_pump_pipe[1], &b, 1);
    }
}

static inline void pump_waiter_leave_locked(void) {
    if (g_net_waiters > 0 && --g_net_waiters == 0) pump_poke_locked();
}

static void pump_drain_pending_closes_locked(int d_out[EFD_MAX * 2], int *d_n, int z_out[EFD_MAX * 2], int *z_n) {
    *d_n = g_pending_close_darwin_n;
    if (*d_n > 0) memcpy(d_out, g_pending_close_darwin, (size_t)(*d_n) * sizeof(int));
    g_pending_close_darwin_n = 0;
    *z_n = g_pending_close_zt_n;
    if (*z_n > 0) memcpy(z_out, g_pending_close_zt, (size_t)(*z_n) * sizeof(int));
    g_pending_close_zt_n = 0;
}

static void pump_close_batch(const int *d_fds, int d_n, const int *z_fds, int z_n) {
    for (int i = 0; i < d_n; i++) if (d_fds[i] >= 0) close(d_fds[i]);
    for (int i = 0; i < z_n; i++) if (z_fds[i] >= 0 && &dm_zt_close) dm_zt_close(z_fds[i]);
}

static void *net_pump_main(void *arg) {
    (void)arg;
    pthread_setname_np("dm net pump");
    struct pollfd pfds[EFD_MAX + 1];
    int zt_fds[EFD_MAX];
    int16_t zt_ev[EFD_MAX], zt_rev[EFD_MAX];
    int d_close[EFD_MAX * 2], z_close[EFD_MAX * 2];
    int zt_idle_streak = 0;
    static const int zt_backoff_ms[4] = { 1, 2, 5, 10 };

    for (;;) {
        int np = 0, nz = 0, d_n = 0, z_n = 0;
        dm_host_mutex_lock(&g_efd_m);
        for (;;) {
            pump_drain_pending_closes_locked(d_close, &d_n, z_close, &z_n);
            if (d_n > 0 || z_n > 0) break;
            if (g_pump_stop || g_net_waiters > 0) break;
            pthread_cond_wait(&g_efd_c, &g_efd_m);
        }
        int stopping = g_pump_stop;
        if (!stopping && (d_n == 0 && z_n == 0)) {
            if (g_pump_pipe[0] >= 0) {
                pfds[np++] = (struct pollfd){ .fd = g_pump_pipe[0], .events = POLLIN, .revents = 0 };
            }
            for (int i = 0; i < EFD_MAX; i++) {
                if (g_efd[i].used == SK_DARWIN && g_efd[i].host_fd >= 0 &&
                    (g_efd[i].wait_in || g_efd[i].wait_out || g_efd[i].wait_pri || g_efd[i].connecting)) {
                    short ev = 0;
                    if (g_efd[i].wait_in) ev |= POLLIN;
                    if (g_efd[i].wait_out || g_efd[i].connecting) ev |= POLLOUT;
                    if (g_efd[i].wait_pri) ev |= POLLPRI;
                    pfds[np++] = (struct pollfd){ .fd = g_efd[i].host_fd, .events = ev, .revents = 0 };
                } else if (g_efd[i].used == SK_ZT && g_efd[i].host_fd >= 0 &&
                           (g_efd[i].wait_in || g_efd[i].wait_out || g_efd[i].wait_pri || g_efd[i].connecting)) {
                    int16_t ev = 0;
                    if (g_efd[i].wait_in) ev |= DM_POLLIN;
                    if (g_efd[i].wait_out || g_efd[i].connecting) ev |= DM_POLLOUT;
                    if (g_efd[i].wait_pri) ev |= DM_POLLPRI;
                    zt_fds[nz] = g_efd[i].host_fd;
                    zt_ev[nz] = ev;
                    zt_rev[nz] = 0;
                    nz++;
                }
            }
        }
        pthread_mutex_unlock(&g_efd_m);

        // Close detached host descriptors strictly outside poll() so no fd can be closed/reused mid-poll.
        if (d_n > 0 || z_n > 0) {
            pump_close_batch(d_close, d_n, z_close, z_n);
            if (stopping) break;
            continue;
        }
        if (stopping) break;

        if (np <= 1 && nz == 0) {
            zt_idle_streak = 0;
            // No Darwin/ZT sockets currently have active waiters; sleep until poked or woken by waiter/close.
            if (np == 1) {
                if (poll(pfds, 1, -1) > 0 && (pfds[0].revents & POLLIN)) {
                    uint8_t drain[32];
                    while (read(g_pump_pipe[0], drain, sizeof drain) > 0) {}
                }
            } else {
                struct timespec ts = { 0, 5000000 };
                nanosleep(&ts, NULL);
            }
            continue;
        }

        int has_pipe = (np > 0 && pfds[0].fd == g_pump_pipe[0]);
        int wait_ms = nz > 0 ? zt_backoff_ms[zt_idle_streak < 3 ? zt_idle_streak : 3] : (has_pipe ? -1 : 50);
        int woke_net = 0, poked = 0;
        if (np > 0) {
            int pr = poll(pfds, (nfds_t)np, wait_ms);
            if (pr > 0) {
                if (pfds[0].fd == g_pump_pipe[0] && (pfds[0].revents & POLLIN)) {
                    uint8_t drain[32];
                    while (read(g_pump_pipe[0], drain, sizeof drain) > 0) {}
                    poked = 1;
                    if (pr > 1) woke_net = 1;
                } else {
                    woke_net = 1;
                }
            }
        } else if (nz > 0) {
            struct timespec ts = { 0, (long)wait_ms * 1000000L };
            nanosleep(&ts, NULL);
        }
        if (nz > 0 && &dm_zt_poll) {
            int herr = 0;
            if (dm_zt_poll(zt_fds, zt_ev, zt_rev, (size_t)nz, 0, &herr) != 0) woke_net = 1;
        }
        if (woke_net || poked) {
            zt_idle_streak = 0;
        } else if (nz > 0 && zt_idle_streak < 3) {
            zt_idle_streak++;
        }
        if (woke_net) {
            dm_host_mutex_lock(&g_efd_m);
            pthread_cond_broadcast(&g_efd_c);
            pthread_mutex_unlock(&g_efd_m);
            sched_yield();
            if (nz > 0 || np > 1) {
                dm_host_mutex_lock(&g_efd_m);
                int still = g_net_waiters > 0;
                pthread_mutex_unlock(&g_efd_m);
                if (still) {
                    struct timespec ts = { 0, 100000 };
                    nanosleep(&ts, NULL);
                }
            }
        }
    }
    return NULL;
}

static void pump_ensure_locked(void) {
    if (g_pump_started) return;
    if (pipe(g_pump_pipe) == 0) {
        fcntl(g_pump_pipe[0], F_SETFL, O_NONBLOCK);
        fcntl(g_pump_pipe[1], F_SETFL, O_NONBLOCK);
        fcntl(g_pump_pipe[0], F_SETFD, FD_CLOEXEC);
        fcntl(g_pump_pipe[1], F_SETFD, FD_CLOEXEC);
    }
    g_pump_stop = 0;
    if (pthread_create(&g_pump_thr, NULL, net_pump_main, NULL) == 0) {
        g_pump_started = 1;
    }
}

void dm_net_shutdown(void) {
    pthread_t thr = 0;
    int join = 0;
    int d_close[EFD_MAX * 2], z_close[EFD_MAX * 2];
    int d_n = 0, z_n = 0;
    dm_host_mutex_lock(&g_efd_m);
    for (int i = 0; i < EFD_MAX; i++) {
        if (!g_efd[i].used) continue;
        if (g_efd[i].used == SK_DARWIN && g_efd[i].host_fd >= 0 && g_pending_close_darwin_n < EFD_MAX * 2) {
            g_pending_close_darwin[g_pending_close_darwin_n++] = g_efd[i].host_fd;
        } else if (g_efd[i].used == SK_ZT && g_efd[i].host_fd >= 0 && g_pending_close_zt_n < EFD_MAX * 2) {
            g_pending_close_zt[g_pending_close_zt_n++] = g_efd[i].host_fd;
        }
        sk_packet *p = g_efd[i].head;
        while (p) { sk_packet *next = p->next; free(p); p = next; }
        memset(&g_efd[i], 0, sizeof g_efd[i]);
        g_efd[i].host_fd = -1;
    }
    g_live_net_socks = 0;
    g_net_waiters = 0;
    if (g_pump_started) {
        g_pump_stop = 1;
        pump_poke_locked();
        pthread_cond_broadcast(&g_efd_c);
        thr = g_pump_thr;
        g_pump_started = 0;
        join = 1;
    }
    pthread_mutex_unlock(&g_efd_m);
    if (join) dm_host_thread_join(thr, NULL);
    dm_host_mutex_lock(&g_efd_m);
    pump_drain_pending_closes_locked(d_close, &d_n, z_close, &z_n);
    if (g_pump_pipe[0] >= 0) { close(g_pump_pipe[0]); g_pump_pipe[0] = -1; }
    if (g_pump_pipe[1] >= 0) { close(g_pump_pipe[1]); g_pump_pipe[1] = -1; }
    pthread_mutex_unlock(&g_efd_m);
    pump_close_batch(d_close, d_n, z_close, z_n);
    if (&dm_apple_net_stop) dm_apple_net_stop();
    if (&dm_zt_stop) dm_zt_stop();
}

void dm_net_reset_for_test(void) {
    dm_net_shutdown();
    atomic_store_explicit(&g_net_mode_cached, -1, memory_order_release);
    atomic_store_explicit(&g_nifm_hold, 0, memory_order_release);
    atomic_store_explicit(&g_nifm_submit_ns, 0, memory_order_release);
    atomic_store_explicit(&g_nifm_local_mode, 0, memory_order_relaxed);
}

void dm_net_get_status(dm_net_status_t *out) {
    if (!out) return;
    memset(out, 0, sizeof *out);
    out->rtt_ms = -1;
    int m = dm_net_mode();
    out->mode = m;
    if (m == DM_NET_OFF) {
        snprintf(out->transport, sizeof out->transport, "Off");
        return;
    }
    out->active = 1;
    uint32_t ip = 0;
    if (m == DM_NET_ZT) {
        snprintf(out->transport, sizeof out->transport, "ZeroTier");
        (void)dm_zt_get_ip4(&ip, NULL);
    } else {
        int p2p = (dm_apple_force_p2p() || dm_apple_has_p2p_peers()) ? 1 : 0;
        out->p2p_active = p2p;
        snprintf(out->transport, sizeof out->transport, "%s", p2p ? "AWDL P2P" : "LAN");
        if (dm_net_primary_ip4(&ip, NULL, NULL) != 0) ip = dm_apple_virtual_ip4();
    }
    if (ip) {
        snprintf(out->ip_str, sizeof out->ip_str, "%u.%u.%u.%u",
                 (ip >> 24) & 0xff, (ip >> 16) & 0xff, (ip >> 8) & 0xff, ip & 0xff);
    }
    int ldn_st = 0, ldn_peers = 0;
    (void)dm_ldn_status_snapshot(&ldn_st, &ldn_peers, out->room_name, sizeof out->room_name);
    out->ldn_state = ldn_st;
    if (ldn_st == 3 || ldn_st == 5) {
        out->peer_count = ldn_peers;
    } else if (m == DM_NET_LAN) {
        out->peer_count = dm_apple_peer_count();
    }
}

bool dm_menu_net_status(char *out_title, int title_cap, char *out_subtitle, int sub_cap) {
    dm_net_status_t st;
    dm_net_get_status(&st);
    if (!st.active) {
        if (out_title && title_cap > 0) out_title[0] = '\0';
        if (out_subtitle && sub_cap > 0) out_subtitle[0] = '\0';
        return false;
    }
    if (out_title && title_cap > 0) {
        snprintf(out_title, (size_t)title_cap, "Multiplayer: %s", st.transport);
    }
    if (out_subtitle && sub_cap > 0) {
        const char *ip = st.ip_str[0] ? st.ip_str : "Waiting for IP…";
        if (st.ldn_state == 3) {
            snprintf(out_subtitle, (size_t)sub_cap, "%s · Hosting (%d %s)", ip, st.peer_count + 1, st.peer_count == 0 ? "player" : "players");
        } else if (st.ldn_state == 5) {
            snprintf(out_subtitle, (size_t)sub_cap, "%s · Connected (%d %s)", ip, st.peer_count, st.peer_count == 1 ? "peer" : "peers");
        } else if (st.mode == DM_NET_LAN && st.peer_count > 0) {
            snprintf(out_subtitle, (size_t)sub_cap, "%s · %d nearby", ip, st.peer_count);
        } else {
            snprintf(out_subtitle, (size_t)sub_cap, "%s", ip);
        }
    }
    return true;
}

static int sk_slot(int fd) { return fd >= DM_LOCAL_FD_BASE && fd < DM_LOCAL_FD_BASE + EFD_MAX ? fd - DM_LOCAL_FD_BASE : -1; }
static int sk_kind_locked(int fd) { int s = sk_slot(fd); return s >= 0 ? g_efd[s].used : 0; }
static int efd_used(int fd) { return sk_kind_locked(fd) == SK_EFD; }
static int sk_is_net_kind(int kind) { return kind == SK_UDP || kind == SK_DARWIN || kind == SK_ZT; }

static int sk_new_locked(int kind) {
    for (int i = 0; i < EFD_MAX; i++) if (!g_efd[i].used) {
        memset(&g_efd[i], 0, sizeof g_efd[i]);
        g_efd[i].used = kind;
        g_efd[i].host_fd = -1;
        g_efd[i].generation = ++g_sk_generation;
        g_efd[i].rcvbuf = g_efd[i].sndbuf = SK_DEFAULT_BUF;
        g_efd[i].ip_ttl = 64;
        g_efd[i].mcast_ttl = 1;
        g_efd[i].mcast_loop = 1;
        return i;
    }
    return -SK_EMFILE;
}

static int sk_owns_open(int fd) {
    int s = sk_slot(fd);
    if (s < 0) return 0;
    dm_host_mutex_lock(&g_efd_m);
    int used = g_efd[s].used;
    pthread_mutex_unlock(&g_efd_m);
    return used != 0;
}

static int sk_idle(int64_t ms) {
    if (ms == 0) return 0;
    if (ms > 0 && (ms <= SK_FAST_SLEEP_MS || dm_detclock_enabled())) {
        dm_guest_sleep_ns(ms * 1000000);
        return 0;
    }
    int64_t limit = (ms < 0 ? (int64_t)SK_ENDLESS_MS : ms) * 1000000;
    uint64_t start = guest_ns();
    dm_host_mutex_lock(&g_efd_m);
    for (;;) {
        uint64_t elapsed = guest_ns() - start;
        if (elapsed >= (uint64_t)limit) break;
        int64_t left = limit - (int64_t)elapsed;
        if (dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, left)) break;
    }
    pthread_mutex_unlock(&g_efd_m);
    return 0;
}

static int efd_create(uint64_t v, int flags) {
    dm_host_mutex_lock(&g_efd_m);
    int s = sk_new_locked(SK_EFD);
    if (s >= 0) { g_efd[s].count = v; g_efd[s].flags = flags; }
    pthread_mutex_unlock(&g_efd_m);
    if (s < 0) { LOG("[RED] net: more than %d event descriptors", EFD_MAX); return sk_error(-s); }
    return DM_LOCAL_FD_BASE + s;
}

static int darwin_config_nonblock_nosigpipe(int hfd) {
    int fl = fcntl(hfd, F_GETFL, 0);
    if (fl < 0 || fcntl(hfd, F_SETFL, fl | O_NONBLOCK) < 0) return -1;
    fcntl(hfd, F_SETFD, FD_CLOEXEC);
    int one = 1;
    (void)setsockopt(hfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    return 0;
}

static void darwin_fill_sin(struct sockaddr_in *sin, uint32_t ip_host, uint16_t port_host) {
    memset(sin, 0, sizeof *sin);
    sin->sin_len = sizeof *sin;
    sin->sin_family = AF_INET;
    sin->sin_port = htons(port_host);
    sin->sin_addr.s_addr = htonl(ip_host);
}

int dm_sk_socket(int family, int type, int protocol) {
    unsigned base = (unsigned)type & 0xfu, flags = (unsigned)type & ~0xfu;
    if (family != 2 || (flags & ~(unsigned)(SK_SOCK_NONBLOCK | SK_SOCK_CLOEXEC))) return sk_fail();
    int mode = dm_net_mode();
    if (mode == DM_NET_OFF) {
        if (base != SK_SOCK_DGRAM || (protocol && protocol != 17)) return sk_fail();
        dm_host_mutex_lock(&g_efd_m);
        int s = sk_new_locked(SK_UDP);
        if (s >= 0) {
            g_efd[s].sock_type = SK_SOCK_DGRAM;
            g_efd[s].flags = (flags & SK_SOCK_NONBLOCK) ? SK_NONBLOCK : 0;
            g_efd[s].fdflags = (flags & SK_SOCK_CLOEXEC) ? 1 : 0;
        }
        pthread_mutex_unlock(&g_efd_m);
        return s < 0 ? sk_error(-s) : DM_LOCAL_FD_BASE + s;
    }

    if (base != SK_SOCK_DGRAM && base != SK_SOCK_STREAM) return sk_fail();
    if (base == SK_SOCK_DGRAM && protocol && protocol != 17) return sk_fail();
    if (base == SK_SOCK_STREAM && protocol && protocol != 6) return sk_fail();

    int kind = (mode == DM_NET_ZT) ? SK_ZT : SK_DARWIN;
    int hfd = -1;
    if (kind == SK_ZT) {
        int herr = SK_ENETDOWN;
        if (!&dm_zt_ensure_started || dm_zt_ensure_started() != 0 || !&dm_zt_socket) return sk_fail();
        hfd = dm_zt_socket((int)base, &herr);
        if (hfd < 0) return sk_error(herr ? herr : SK_ENETDOWN);
    } else {
        int dtype = (base == SK_SOCK_STREAM) ? SOCK_STREAM : SOCK_DGRAM;
        int dproto = (base == SK_SOCK_STREAM) ? IPPROTO_TCP : IPPROTO_UDP;
        hfd = socket(AF_INET, dtype, dproto);
        if (hfd < 0) return sk_error(sk_errno_from_darwin(errno));
        if (darwin_config_nonblock_nosigpipe(hfd) < 0) {
            int e = sk_errno_from_darwin(errno);
            close(hfd);
            return sk_error(e);
        }
    }

    dm_host_mutex_lock(&g_efd_m);
    int s = sk_new_locked(kind);
    if (s < 0) {
        pthread_mutex_unlock(&g_efd_m);
        if (kind == SK_ZT && &dm_zt_close) dm_zt_close(hfd);
        else close(hfd);
        return sk_error(-s);
    }
    g_efd[s].sock_type = (int)base;
    g_efd[s].host_fd = hfd;
    g_efd[s].flags = (flags & SK_SOCK_NONBLOCK) ? SK_NONBLOCK : 0;
    g_efd[s].fdflags = (flags & SK_SOCK_CLOEXEC) ? 1 : 0;
    g_live_net_socks++;
    pump_ensure_locked();
    pump_poke_locked();
    pthread_cond_broadcast(&g_efd_c);
    pthread_mutex_unlock(&g_efd_m);
    return DM_LOCAL_FD_BASE + s;
}

int dm_sk_close(int fd) {
    int s = sk_slot(fd);
    if (s < 0) return sk_fail();
    int kind = 0, hfd = -1, deferred = 0;
    dm_host_mutex_lock(&g_efd_m);
    if (!g_efd[s].used) { pthread_mutex_unlock(&g_efd_m); return sk_fail(); }
    kind = g_efd[s].used;
    hfd = g_efd[s].host_fd;
    sk_packet *p = g_efd[s].head;
    while (p) { sk_packet *next = p->next; free(p); p = next; }
    g_efd[s].head = g_efd[s].tail = NULL;
    g_efd[s].host_fd = -1;
    g_efd[s].wait_in = g_efd[s].wait_out = g_efd[s].wait_pri = 0;
    g_efd[s].used = 0;
    if (kind == SK_DARWIN || kind == SK_ZT) {
        if (g_live_net_socks > 0) g_live_net_socks--;
        if (g_pump_started && hfd >= 0) {
            if (kind == SK_DARWIN && g_pending_close_darwin_n < EFD_MAX * 2) {
                g_pending_close_darwin[g_pending_close_darwin_n++] = hfd;
                deferred = 1;
            } else if (kind == SK_ZT && g_pending_close_zt_n < EFD_MAX * 2) {
                g_pending_close_zt[g_pending_close_zt_n++] = hfd;
                deferred = 1;
            }
        }
        pump_poke_locked();
    }
    pthread_cond_broadcast(&g_efd_c);
    pthread_mutex_unlock(&g_efd_m);

    if (!deferred) {
        if (kind == SK_DARWIN && hfd >= 0) close(hfd);
        else if (kind == SK_ZT && hfd >= 0 && &dm_zt_close) dm_zt_close(hfd);
    }
    return 0;
}

static int efd_read(int fd, uint64_t *out) {
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m); int r = -1, err = 0;
    uint64_t gen = g_efd[s].used == SK_EFD ? g_efd[s].generation : 0;
    for (;;) {
        if (g_efd[s].used != SK_EFD || g_efd[s].generation != gen) { err = SK_EBADF; break; }
        uint64_t *c = &g_efd[s].count; int f = g_efd[s].flags;
        if (*c) { if (f & 1) { *out = 1; *c -= 1; } else { *out = *c; *c = 0; } r = 0; break; }
        if (f & 6) { err = SK_EAGAIN; break; }
        if (dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, dm_detclock_enabled() ? 1000000 : 2000000000)) { err = SK_EAGAIN; break; }
    }
    pthread_mutex_unlock(&g_efd_m); return r < 0 ? sk_error(err) : 0;
}

static int efd_write(int fd, uint64_t v) {
    if (v == UINT64_MAX) return sk_error(SK_EINVAL);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int ok = g_efd[s].used == SK_EFD;
    int ovf = ok && g_efd[s].count > (UINT64_MAX - 1) - v;
    if (ok && !ovf) { g_efd[s].count += v; pthread_cond_broadcast(&g_efd_c); }
    pthread_mutex_unlock(&g_efd_m);
    if (!ok) return sk_error(SK_EBADF);
    if (ovf) return sk_error(SK_EAGAIN);
    return 0;
}

// Horizon sockaddr_in is FreeBSD layout: {u8 sin_len, u8 sin_family=2, u16 port_nbo, u32 addr_nbo, u8 zero[8]}.
// Some SDK C callers pass sin_len == 0 with sin_family == 2 at byte 1 (or plain family u16 == 2 on little-endian where byte 0 == 2, byte 1 == 0 — handle standard byte 1 == 2, plus byte 0 == 2 && byte 1 == 0).
static int sk_addr_parse(const void *a, unsigned n, uint32_t *addr, uint16_t *port, int mode, int allow_zero, int allow_bcast) {
    if (!a || n < 16) return sk_error(SK_EINVAL);
    const uint8_t *b = a;
    if (!(b[1] == 2 || (b[0] == 2 && b[1] == 0))) return sk_error(SK_EINVAL);
    *port = (uint16_t)((unsigned)b[2] << 8 | b[3]);
    *addr = (uint32_t)b[4] << 24 | (uint32_t)b[5] << 16 | (uint32_t)b[6] << 8 | b[7];
    if (mode == DM_NET_OFF) {
        if (*addr && (*addr >> 24) != 127) return sk_fail();
    } else if (mode == DM_NET_LAN) {
        if (!dm_net_ip_allowed(*addr, allow_zero, allow_bcast)) return sk_fail();
    }
    return 0;
}

static void sk_addr_write(void *a, unsigned *n, uint32_t addr, uint16_t port) {
    if (!a || !n) return;
    uint8_t b[16] = {16, 2, (uint8_t)(port >> 8), (uint8_t)port, (uint8_t)(addr >> 24), (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr};
    memcpy(a, b, *n < sizeof b ? *n : sizeof b);
    *n = sizeof b;
}

static uint32_t zt_translate_bcast(uint32_t dst_ip) {
    if (dst_ip != 0xffffffffu) return dst_ip;
    uint32_t ip = 0, mask = 0;
    if (&dm_zt_get_ip4 && dm_zt_get_ip4(&ip, &mask) == 0 && ip && mask && mask != 0xffffffffu) {
        return (ip & mask) | ~mask;
    }
    return dst_ip;
}

static int sk_port_free(int slot, uint32_t addr, uint16_t port) {
    for (int i = 0; i < EFD_MAX; i++) if (i != slot && g_efd[i].used == SK_UDP && g_efd[i].port == port && (!addr || !g_efd[i].addr || addr == g_efd[i].addr)) {
        int both = g_efd[i].reuse & g_efd[slot].reuse;
        if (!(both & 0x200) && !((both & 4) && addr != g_efd[i].addr)) return 0;
    }
    return 1;
}

static int sk_bind_locked(int slot, uint32_t addr, uint16_t port) {
    if (g_efd[slot].port) return SK_EINVAL;
    if (!port) {
        for (unsigned i = 0; i < 16384; i++) {
            uint16_t candidate = g_sk_ephemeral; g_sk_ephemeral = candidate == 65535 ? 49152 : (uint16_t)(candidate + 1);
            if (sk_port_free(slot, addr, candidate)) { port = candidate; break; }
        }
        if (!port) return SK_EADDRINUSE;
    } else if (!sk_port_free(slot, addr, port)) return SK_EADDRINUSE;
    g_efd[slot].addr = addr; g_efd[slot].port = port; return 0;
}

int dm_sk_bind(int fd, const void *a, unsigned n) {
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, stype = g_efd[s].sock_type, hfd = g_efd[s].host_fd;
    pthread_mutex_unlock(&g_efd_m);
    if (!sk_is_net_kind(kind)) return sk_error(SK_EBADF);

    int mode = kind == SK_UDP ? DM_NET_OFF : (kind == SK_ZT ? DM_NET_ZT : DM_NET_LAN);
    uint32_t addr = 0; uint16_t port = 0;
    if (sk_addr_parse(a, n, &addr, &port, mode, 1, stype == SK_SOCK_DGRAM ? 1 : 0)) return -1;

    if (kind == SK_UDP) {
        dm_host_mutex_lock(&g_efd_m);
        int err = g_efd[s].used == SK_UDP ? sk_bind_locked(s, addr, port) : SK_EBADF;
        pthread_mutex_unlock(&g_efd_m);
        return err ? sk_error(err) : 0;
    }
    uint32_t bound_virtual = 0;
    if (kind == SK_DARWIN) {
        uint32_t vip = (&dm_apple_virtual_ip4) ? dm_apple_virtual_ip4() : 0;
        int apple_on = (&dm_apple_net_enabled) ? dm_apple_net_enabled() : 0;
        int is_vip = (vip != 0 && addr == vip);
        int is_lan_ip = 0;
        if (!is_vip && apple_on && addr != 0 && (addr >> 24) != 127 &&
            (addr & 0xf0000000u) != 0xe0000000u && addr != 0xffffffffu) {
            uint32_t cur_ip = 0;
            if (dm_net_primary_ip4(&cur_ip, NULL, NULL) == 0 && cur_ip == addr) is_lan_ip = 1;
        }
        struct sockaddr_in sin, bound;
        if (is_vip || is_lan_ip) {
            // Bind INADDR_ANY so localhost P2P injections (127.0.0.1) reach this socket; report `addr` from getsockname().
            darwin_fill_sin(&sin, 0, port);
            if (bind(hfd, (const struct sockaddr *)&sin, sizeof sin) == 0) {
                bound_virtual = addr;
            } else if (!is_vip && errno == EADDRINUSE) {
                darwin_fill_sin(&sin, addr, port);
                if (bind(hfd, (const struct sockaddr *)&sin, sizeof sin) < 0) return sk_error(sk_errno_from_darwin(errno));
            } else {
                return sk_error(sk_errno_from_darwin(errno));
            }
        } else {
            darwin_fill_sin(&sin, addr, port);
            if (bind(hfd, (const struct sockaddr *)&sin, sizeof sin) < 0) return sk_error(sk_errno_from_darwin(errno));
        }
        socklen_t bl = sizeof bound;
        if (getsockname(hfd, (struct sockaddr *)&bound, &bl) == 0) {
            addr = bound_virtual ? bound_virtual : ntohl(bound.sin_addr.s_addr);
            port = ntohs(bound.sin_port);
        }
    } else {
        int herr = SK_EINVAL;
        if (!&dm_zt_bind || dm_zt_bind(hfd, addr, port, &herr) < 0) return sk_error(herr);
        if (&dm_zt_getsockname) (void)dm_zt_getsockname(hfd, 0, &addr, &port, &herr);
    }
    dm_host_mutex_lock(&g_efd_m);
    if (g_efd[s].used == kind && g_efd[s].host_fd == hfd) {
        g_efd[s].addr = addr;
        g_efd[s].bound_virtual_addr = bound_virtual;
        g_efd[s].port = port;
    }
    pthread_mutex_unlock(&g_efd_m);
    return 0;
}

int dm_sk_listen(int fd, int backlog) {
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, stype = g_efd[s].sock_type, hfd = g_efd[s].host_fd;
    pthread_mutex_unlock(&g_efd_m);
    if (kind != SK_DARWIN && kind != SK_ZT) return sk_fail();
    if (stype != SK_SOCK_STREAM) return sk_error(SK_EOPNOTSUPP);
    if (backlog <= 0) backlog = 8;

    if (kind == SK_DARWIN) {
        if (listen(hfd, backlog) < 0) return sk_error(sk_errno_from_darwin(errno));
    } else {
        int herr = SK_EOPNOTSUPP;
        if (!&dm_zt_listen || dm_zt_listen(hfd, backlog, &herr) < 0) return sk_error(herr);
    }
    dm_host_mutex_lock(&g_efd_m);
    if (g_efd[s].used == kind && g_efd[s].host_fd == hfd) {
        g_efd[s].listening = 1;
        pump_poke_locked();
    }
    pthread_mutex_unlock(&g_efd_m);
    return 0;
}

int dm_sk_accept(int fd, void *a, unsigned *n) {
    if (a && !n) return sk_error(SK_EINVAL);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);

    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, stype = g_efd[s].sock_type, hfd = g_efd[s].host_fd;
    uint64_t gen = g_efd[s].generation;
    pthread_mutex_unlock(&g_efd_m);
    if (kind != SK_DARWIN && kind != SK_ZT) return sk_fail();
    if (stype != SK_SOCK_STREAM) return sk_error(SK_EOPNOTSUPP);

    uint64_t start = guest_ns();
    for (;;) {
        uint32_t peer_ip = 0;
        uint16_t peer_port = 0;
        int cfd = -1, herr = 0;
        if (kind == SK_DARWIN) {
            struct sockaddr_in sin;
            socklen_t sl = sizeof sin;
            cfd = accept(hfd, (struct sockaddr *)&sin, &sl);
            if (cfd >= 0) {
                peer_ip = ntohl(sin.sin_addr.s_addr);
                peer_port = ntohs(sin.sin_port);
                if (&dm_apple_translate_loopback_tcp) dm_apple_translate_loopback_tcp(&peer_ip, &peer_port);
                if (!dm_net_ip_allowed(peer_ip, 0, 0)) {
                    close(cfd);
                    continue;   // silently drop unexpected non-private inbound connection
                }
                (void)darwin_config_nonblock_nosigpipe(cfd);
            } else {
                herr = sk_errno_from_darwin(errno);
            }
        } else {
            if (!&dm_zt_accept) return sk_fail();
            cfd = dm_zt_accept(hfd, &peer_ip, &peer_port, &herr);
        }

        if (cfd >= 0) {
            dm_host_mutex_lock(&g_efd_m);
            if (g_efd[s].used != kind || g_efd[s].generation != gen) {
                pthread_mutex_unlock(&g_efd_m);
                if (kind == SK_ZT && &dm_zt_close) dm_zt_close(cfd);
                else close(cfd);
                return sk_error(SK_EBADF);
            }
            int cs = sk_new_locked(kind);
            if (cs < 0) {
                pthread_mutex_unlock(&g_efd_m);
                if (kind == SK_ZT && &dm_zt_close) dm_zt_close(cfd);
                else close(cfd);
                return sk_error(-cs);
            }
            g_efd[cs].sock_type = SK_SOCK_STREAM;
            g_efd[cs].host_fd = cfd;
            g_efd[cs].connected = 1;
            g_efd[cs].peer_addr = peer_ip;
            g_efd[cs].peer_port = peer_port;
            g_efd[cs].addr = g_efd[s].addr;
            g_efd[cs].port = g_efd[s].port;
            g_live_net_socks++;
            pump_poke_locked();
            pthread_cond_broadcast(&g_efd_c);
            pthread_mutex_unlock(&g_efd_m);
            sk_addr_write(a, n, peer_ip, peer_port);
            return DM_LOCAL_FD_BASE + cs;
        }

        if (herr != SK_EAGAIN) return sk_error(herr ? herr : SK_EINVAL);

        dm_host_mutex_lock(&g_efd_m);
        if (g_efd[s].used != kind || g_efd[s].generation != gen) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EBADF);
        }
        if (g_efd[s].flags & SK_NONBLOCK) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EAGAIN);
        }
        int64_t left = g_efd[s].recv_timeout ? g_efd[s].recv_timeout - (int64_t)(guest_ns() - start) : 50000000;
        if (g_efd[s].recv_timeout && left <= 0) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EAGAIN);
        }
        if (left > 50000000) left = 50000000;
        g_efd[s].wait_in++;
        g_net_waiters++;
        pump_poke_locked();
        int interrupted = dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, left);
        if (g_efd[s].wait_in > 0) g_efd[s].wait_in--;
        pump_waiter_leave_locked();
        pthread_mutex_unlock(&g_efd_m);
        if (interrupted) return sk_error(SK_EINTR);
    }
}

int dm_sk_connect(int fd, const void *a, unsigned n) {
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, stype = g_efd[s].sock_type, hfd = g_efd[s].host_fd, nonblock = (g_efd[s].flags & SK_NONBLOCK) != 0;
    int64_t snd_to = g_efd[s].send_timeout;
    uint64_t gen = g_efd[s].generation;
    pthread_mutex_unlock(&g_efd_m);
    if (!sk_is_net_kind(kind)) return sk_error(SK_EBADF);

    int disconnect = a && n >= 2 && ((const uint8_t *)a)[1] == 0 && ((const uint8_t *)a)[0] != 2;
    int mode = kind == SK_UDP ? DM_NET_OFF : (kind == SK_ZT ? DM_NET_ZT : DM_NET_LAN);
    uint32_t addr = 0; uint16_t port = 0;
    if (!disconnect && sk_addr_parse(a, n, &addr, &port, mode, 1, stype == SK_SOCK_DGRAM)) return -1;
    if (!disconnect && !port) return sk_error(SK_EINVAL);

    if (kind == SK_UDP) {
        dm_host_mutex_lock(&g_efd_m);
        int err = 0;
        if (g_efd[s].used != SK_UDP) err = SK_EBADF;
        else if (!g_efd[s].port && (err = sk_bind_locked(s, 0, 0))) {}
        else { g_efd[s].connected = !disconnect; g_efd[s].peer_addr = addr ? addr : 0x7f000001u; g_efd[s].peer_port = port; }
        pthread_mutex_unlock(&g_efd_m);
        return err ? sk_error(err) : 0;
    }

    uint32_t target_ip = addr ? addr : 0x7f000001u;
    if (kind == SK_ZT && stype == SK_SOCK_DGRAM) target_ip = zt_translate_bcast(target_ip);

    if (disconnect && stype == SK_SOCK_DGRAM) {
        if (kind == SK_DARWIN) {
            struct sockaddr sa_unspec;
            memset(&sa_unspec, 0, sizeof sa_unspec);
            sa_unspec.sa_len = sizeof sa_unspec;
            sa_unspec.sa_family = AF_UNSPEC;
            (void)connect(hfd, &sa_unspec, sizeof sa_unspec);
        } else if (kind == SK_ZT && &dm_zt_disconnect_udp) {
            int he = 0;
            (void)dm_zt_disconnect_udp(hfd, &he);
        }
        dm_host_mutex_lock(&g_efd_m);
        if (g_efd[s].used == kind && g_efd[s].generation == gen) {
            g_efd[s].connected = 0;
            g_efd[s].p2p_connected = 0;
            g_efd[s].peer_addr = 0;
            g_efd[s].peer_port = 0;
        }
        pthread_mutex_unlock(&g_efd_m);
        return 0;
    }

    int herr = 0;
    if (kind == SK_DARWIN) {
        if (stype == SK_SOCK_DGRAM && &dm_apple_is_p2p_peer && dm_apple_is_p2p_peer(target_ip)) {
            // Virtual AWDL P2P peer (169.254.x.y) is not directly routable by Darwin; emulate connected UDP in host state.
            dm_host_mutex_lock(&g_efd_m);
            if (g_efd[s].used == kind && g_efd[s].generation == gen) {
                g_efd[s].connected = 1;
                g_efd[s].p2p_connected = 1;
                g_efd[s].connecting = 0;
                g_efd[s].peer_addr = target_ip;
                g_efd[s].peer_port = port;
            }
            pthread_mutex_unlock(&g_efd_m);
            return 0;
        }
        uint32_t conn_ip = target_ip;
        uint16_t conn_port = port;
        if (stype == SK_SOCK_STREAM && &dm_apple_is_p2p_peer && dm_apple_is_p2p_peer(target_ip)) {
            uint16_t proxy_port = 0;
            if (&dm_apple_p2p_redirect_tcp_connect && dm_apple_p2p_redirect_tcp_connect(target_ip, port, &proxy_port) == 0 && proxy_port) {
                conn_ip = 0x7f000001u;
                conn_port = proxy_port;
            }
        }
        struct sockaddr_in sin;
        darwin_fill_sin(&sin, conn_ip, conn_port);
        if (connect(hfd, (const struct sockaddr *)&sin, sizeof sin) < 0) herr = sk_errno_from_darwin(errno);
    } else {
        if (!&dm_zt_connect) return sk_fail();
        if (dm_zt_connect(hfd, target_ip, port, &herr) < 0 && !herr) herr = SK_ENETDOWN;
    }

    if (herr == 0 || herr == SK_EISCONN) {
        dm_host_mutex_lock(&g_efd_m);
        if (g_efd[s].used == kind && g_efd[s].generation == gen) {
            g_efd[s].connected = 1;
            g_efd[s].p2p_connected = 0;
            g_efd[s].connecting = 0;
            g_efd[s].peer_addr = target_ip;
            g_efd[s].peer_port = port;
        }
        pthread_mutex_unlock(&g_efd_m);
        return 0;
    }

    if (herr != SK_EINPROGRESS && herr != SK_EALREADY) return sk_error(herr);

    dm_host_mutex_lock(&g_efd_m);
    if (g_efd[s].used == kind && g_efd[s].generation == gen) {
        g_efd[s].connecting = 1;
        g_efd[s].peer_addr = target_ip;
        g_efd[s].peer_port = port;
        pump_poke_locked();
    }
    pthread_mutex_unlock(&g_efd_m);

    if (nonblock) return sk_error(herr);

    // Blocking connect: wait via dm_guest_cond_wait_ns so guest thread stays interruptible
    uint64_t start = guest_ns();
    int64_t max_ns = snd_to > 0 ? snd_to : INT64_C(10000000000);
    for (;;) {
        int done = 0, so_err = 0;
        if (kind == SK_DARWIN) {
            struct pollfd pfd = { .fd = hfd, .events = POLLOUT, .revents = 0 };
            if (poll(&pfd, 1, 0) > 0 && (pfd.revents & (POLLOUT | POLLERR | POLLHUP))) {
                done = 1;
                int raw_err = 0; socklen_t el = sizeof raw_err;
                if (getsockopt(hfd, SOL_SOCKET, SO_ERROR, &raw_err, &el) == 0) so_err = sk_errno_from_darwin(raw_err);
            }
        } else if (&dm_zt_poll) {
            int16_t ev = DM_POLLOUT, rev = 0;
            int pherr = 0;
            if (dm_zt_poll(&hfd, &ev, &rev, 1, 0, &pherr) > 0 && (rev & (DM_POLLOUT | DM_POLLERR | DM_POLLHUP))) {
                done = 1;
                if (&dm_zt_geterror) (void)dm_zt_geterror(hfd, &so_err, &pherr);
            }
        }
        if (done) {
            dm_host_mutex_lock(&g_efd_m);
            if (g_efd[s].used == kind && g_efd[s].generation == gen) {
                g_efd[s].connecting = 0;
                g_efd[s].connected = (so_err == 0);
            }
            pthread_mutex_unlock(&g_efd_m);
            return so_err ? sk_error(so_err) : 0;
        }
        int64_t elapsed = (int64_t)(guest_ns() - start);
        if (elapsed >= max_ns) return sk_error(SK_ETIMEDOUT);
        int64_t step = max_ns - elapsed;
        if (step > 25000000) step = 25000000;
        dm_host_mutex_lock(&g_efd_m);
        if (g_efd[s].used != kind || g_efd[s].generation != gen) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EBADF);
        }
        g_efd[s].wait_out++;
        g_net_waiters++;
        pump_poke_locked();
        int intr = dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, step);
        if (g_efd[s].wait_out > 0) g_efd[s].wait_out--;
        pump_waiter_leave_locked();
        pthread_mutex_unlock(&g_efd_m);
        if (intr) return sk_error(SK_EINTR);
    }
}

int dm_sk_name(int fd, void *a, unsigned *n, int peer) {
    if (!a || !n) return sk_error(SK_EINVAL);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, hfd = g_efd[s].host_fd, stype = g_efd[s].sock_type;
    int conn = g_efd[s].connected, p2p_conn = g_efd[s].p2p_connected;
    uint32_t addr = peer ? g_efd[s].peer_addr : g_efd[s].addr;
    uint32_t bound_virt = g_efd[s].bound_virtual_addr;
    uint16_t port = peer ? g_efd[s].peer_port : g_efd[s].port;
    pthread_mutex_unlock(&g_efd_m);

    if (!sk_is_net_kind(kind)) return sk_error(SK_EBADF);
    if (kind == SK_DARWIN) {
        if (peer && (p2p_conn || (conn && &dm_apple_is_p2p_peer && dm_apple_is_p2p_peer(addr)))) {
            sk_addr_write(a, n, addr, port);
            return 0;
        }
        struct sockaddr_in sin; socklen_t sl = sizeof sin;
        int rc = peer ? getpeername(hfd, (struct sockaddr *)&sin, &sl) : getsockname(hfd, (struct sockaddr *)&sin, &sl);
        if (rc < 0) return sk_error(sk_errno_from_darwin(errno));
        uint32_t rip = ntohl(sin.sin_addr.s_addr);
        uint16_t rport = ntohs(sin.sin_port);
        if (peer) {
            if (stype == SK_SOCK_STREAM && &dm_apple_translate_loopback_tcp) dm_apple_translate_loopback_tcp(&rip, &rport);
            else if (stype == SK_SOCK_DGRAM && &dm_apple_translate_loopback_udp) dm_apple_translate_loopback_udp(&rip, &rport);
        } else if (rip == 0 && bound_virt != 0) {
            rip = bound_virt;
        }
        sk_addr_write(a, n, rip, rport);
        return 0;
    }
    if (kind == SK_ZT && &dm_zt_getsockname) {
        int herr = SK_ENOTCONN;
        if (dm_zt_getsockname(hfd, peer, &addr, &port, &herr) < 0) return sk_error(herr);
        sk_addr_write(a, n, addr, port);
        return 0;
    }
    if (peer && !conn) return sk_error(SK_ENOTCONN);
    sk_addr_write(a, n, addr, port);
    return 0;
}

int dm_sk_shutdown(int fd, int how) {
    if (how < 0 || how > 2) return sk_error(SK_EINVAL);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, hfd = g_efd[s].host_fd, conn = g_efd[s].connected;
    if (!sk_is_net_kind(kind)) { pthread_mutex_unlock(&g_efd_m); return sk_error(SK_EBADF); }
    if (kind == SK_UDP && !conn) { pthread_mutex_unlock(&g_efd_m); return sk_error(SK_ENOTCONN); }
    if (how != 1) g_efd[s].shut_read = 1;
    if (how != 0) g_efd[s].shut_write = 1;
    pthread_cond_broadcast(&g_efd_c);
    pthread_mutex_unlock(&g_efd_m);

    if (kind == SK_DARWIN) {
        int dhow = how == 0 ? SHUT_RD : (how == 1 ? SHUT_WR : SHUT_RDWR);
        if (shutdown(hfd, dhow) < 0) return sk_error(sk_errno_from_darwin(errno));
    } else if (kind == SK_ZT && &dm_zt_shutdown) {
        int herr = SK_ENOTCONN;
        if (dm_zt_shutdown(hfd, how, &herr) < 0) return sk_error(herr);
    }
    return 0;
}

int dm_sk_fcntl(int fd, int cmd, int value) {
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int r = 0, err = 0;
    if (!g_efd[s].used) err = SK_EBADF;
    else {
        if (cmd == 1) r = g_efd[s].fdflags;
        else if (cmd == 2) g_efd[s].fdflags = value & 1;
        else if (cmd == 3) r = g_efd[s].used == SK_EFD ? (g_efd[s].flags & 6 ? SK_NONBLOCK : 0) : g_efd[s].flags;
        else if (cmd == 4) {
            if (g_efd[s].used == SK_EFD) g_efd[s].flags = (g_efd[s].flags & ~6) | (value & SK_NONBLOCK ? 2 : 0);
            else g_efd[s].flags = value & SK_NONBLOCK;
        } else err = SK_EINVAL;
    }
    pthread_mutex_unlock(&g_efd_m);
    return err ? sk_error(err) : r;
}

int dm_sk_setopt(int fd, int level, int option, const void *value, unsigned size) {
    if (!value) return sk_error(SK_EINVAL);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);

    // Pre-fetch primary IPv4 outside g_efd_m for multicast options that specify INADDR_ANY.
    uint32_t pre_lip = 0;
    int pre_lip_ok = 0;
    if (level == 0) {
        if (option == 9 && size >= 4) {
            struct in_addr ia0;
            memcpy(&ia0, value, 4);
            if (ia0.s_addr == 0) pre_lip_ok = (dm_net_primary_ip4(&pre_lip, NULL, NULL) == 0);
        } else if ((option == 12 || option == 13) && size >= 8) {
            struct ip_mreq mr0;
            memcpy(&mr0, value, 8);
            if (mr0.imr_interface.s_addr == 0) pre_lip_ok = (dm_net_primary_ip4(&pre_lip, NULL, NULL) == 0);
        }
    }

    dm_host_mutex_lock(&g_efd_m);
    int err = 0, kind = g_efd[s].used, hfd = g_efd[s].host_fd, stype = g_efd[s].sock_type;
    if (!sk_is_net_kind(kind)) err = SK_EBADF;
    else if (level == 0xffff && (option == 0x1006 || option == 0x1005) && size >= 16) {
        int64_t tv[2]; memcpy(tv, value, sizeof tv);
        if (tv[0] < 0 || tv[0] > INT64_MAX / 1000000000 - 1 || tv[1] < 0 || tv[1] >= 1000000) err = SK_EINVAL;
        else if (option == 0x1006) g_efd[s].recv_timeout = tv[0] * 1000000000 + tv[1] * 1000;
        else g_efd[s].send_timeout = tv[0] * 1000000000 + tv[1] * 1000;
    } else if (level == 0xffff && option == 0x80 && size >= 8) {
        // SO_LINGER {int l_onoff, int l_linger}
        int lg[2]; memcpy(lg, value, sizeof lg);
        if (kind == SK_DARWIN) {
            struct linger dl = { .l_onoff = lg[0], .l_linger = lg[1] };
            (void)setsockopt(hfd, SOL_SOCKET, SO_LINGER, &dl, sizeof dl);
        }
    } else if (level == 0xffff && size >= sizeof(int)) {
        int v; memcpy(&v, value, sizeof v);
        if (option == 4 || option == 0x200) {
            g_efd[s].reuse &= ~option; if (v) g_efd[s].reuse |= option;
            if (kind == SK_DARWIN) (void)setsockopt(hfd, SOL_SOCKET, option == 4 ? SO_REUSEADDR : SO_REUSEPORT, &v, sizeof v);
            else if (kind == SK_ZT && option == 4 && &dm_zt_setopt) { int he = 0; (void)dm_zt_setopt(hfd, level, option, v, &he); }
        } else if (option == 8) {
            g_efd[s].keepalive = !!v;
            if (kind == SK_DARWIN) (void)setsockopt(hfd, SOL_SOCKET, SO_KEEPALIVE, &v, sizeof v);
            else if (kind == SK_ZT && &dm_zt_setopt) { int he = 0; (void)dm_zt_setopt(hfd, level, option, v, &he); }
        } else if (option == 0x4000 || option == 0x8000 || option == 0x100) {
            g_efd[s].no_offload = (g_efd[s].no_offload & ~option) | (v ? option : 0);
        } else if (option == 0x20) {
            g_efd[s].broadcast = !!v;
            if (kind == SK_DARWIN) (void)setsockopt(hfd, SOL_SOCKET, SO_BROADCAST, &v, sizeof v);
            else if (kind == SK_ZT && &dm_zt_setopt) { int he = 0; (void)dm_zt_setopt(hfd, level, option, v, &he); }
        } else if (option == 0x1001 || option == 0x1002) {
            if (v <= 0) err = SK_EINVAL;
            else {
                int clamped = v > SK_QUEUE_MAX ? SK_QUEUE_MAX : v;
                if (option == 0x1001) g_efd[s].sndbuf = clamped; else g_efd[s].rcvbuf = clamped;
                if (kind == SK_DARWIN) (void)setsockopt(hfd, SOL_SOCKET, option == 0x1001 ? SO_SNDBUF : SO_RCVBUF, &clamped, sizeof clamped);
                else if (kind == SK_ZT && option == 0x1002 && &dm_zt_setopt) { int he = 0; (void)dm_zt_setopt(hfd, level, option, clamped, &he); }
            }
        } else err = SK_ENOPROTOOPT;
    } else if (level == 6 && size >= sizeof(int)) {
        // IPPROTO_TCP (TCP_NODELAY = 1, keepalive timers tolerated)
        int v; memcpy(&v, value, sizeof v);
        if (stype != SK_SOCK_STREAM) err = SK_ENOPROTOOPT;
        else if (option == 1) {
            g_efd[s].nodelay = !!v;
            if (kind == SK_DARWIN) (void)setsockopt(hfd, IPPROTO_TCP, TCP_NODELAY, &v, sizeof v);
            else if (kind == SK_ZT && &dm_zt_setopt) { int he = 0; (void)dm_zt_setopt(hfd, level, option, v, &he); }
        } else if (option == 2 || option == 4 || option == 5 || option == 6 || option == 0x10 || option == 0x100 || option == 0x200 || option == 0x400) {
            // TCP_MAXSEG / TCP_KEEPIDLE / TCP_KEEPINTVL / TCP_KEEPCNT: accept as hint
        } else err = SK_ENOPROTOOPT;
    } else if (level == 0) {
        int v = 0;
        if (option == 3 || option == 4) {
            if (size < sizeof(int)) err = SK_EINVAL;
            else {
                memcpy(&v, value, sizeof v);
                if (option == 4 && (v < 0 || v > 255)) err = SK_EINVAL;
                else if (option == 3) {
                    g_efd[s].ip_tos = v;
                    if (kind == SK_DARWIN) (void)setsockopt(hfd, IPPROTO_IP, IP_TOS, &v, sizeof v);
                } else {
                    g_efd[s].ip_ttl = v;
                    if (kind == SK_DARWIN) (void)setsockopt(hfd, IPPROTO_IP, IP_TTL, &v, sizeof v);
                }
            }
        } else if (option == 9 && size >= 4) {
            // IP_MULTICAST_IF (struct in_addr)
            struct in_addr ia;
            memcpy(&ia, value, 4);
            if (kind == SK_DARWIN) {
                if (ia.s_addr == 0 && pre_lip_ok && pre_lip && (pre_lip >> 24) != 127) {
                    ia.s_addr = htonl(pre_lip);
                }
                (void)setsockopt(hfd, IPPROTO_IP, IP_MULTICAST_IF, &ia, sizeof ia);
            }
        } else if (option == 10 || option == 11) {
            if (size == 1) v = *(const uint8_t *)value;
            else if (size >= sizeof(int)) memcpy(&v, value, sizeof v);
            else err = SK_EINVAL;
            if (!err) {
                if (option == 10) g_efd[s].mcast_ttl = v;
                else g_efd[s].mcast_loop = !!v;
                if (kind == SK_DARWIN) {
                    unsigned char uc = (unsigned char)(option == 10 ? (v & 0xff) : !!v);
                    (void)setsockopt(hfd, IPPROTO_IP, option == 10 ? IP_MULTICAST_TTL : IP_MULTICAST_LOOP, &uc, sizeof uc);
                }
            }
        } else if ((option == 12 || option == 13) && size >= 8) {
            // IP_ADD_MEMBERSHIP (12) / IP_DROP_MEMBERSHIP (13) — local LAN multicast groups only (224.0.0.0/24, 239.0.0.0/8)
            struct ip_mreq mreq;
            memcpy(&mreq, value, 8);
            uint32_t grp = ntohl(mreq.imr_multiaddr.s_addr);
            if (!dm_net_ip_allowed(grp, 0, 1) || ((grp & 0xf0000000u) != 0xe0000000u)) {
                err = SK_EACCES;
            } else if (kind == SK_DARWIN) {
                if (mreq.imr_interface.s_addr == 0 && pre_lip_ok && pre_lip &&
                    (pre_lip >> 24) != 127 && (pre_lip & 0xffff0000u) != 0xa9fe0000u) {
                    mreq.imr_interface.s_addr = htonl(pre_lip);
                }
                // Paid Apple Developer builds with com.apple.developer.networking.multicast join natively on iOS/macOS;
                // sideloaded builds without the entitlement tolerate EPERM while Bonjour/AWDL handles discovery.
                (void)setsockopt(hfd, IPPROTO_IP, option == 12 ? IP_ADD_MEMBERSHIP : IP_DROP_MEMBERSHIP, &mreq, sizeof mreq);
            }
        } else err = SK_ENOPROTOOPT;
    } else err = SK_ENOPROTOOPT;
    pthread_mutex_unlock(&g_efd_m);
    return err ? sk_error(err) : 0;
}

int dm_sk_getopt(int fd, int level, int option, void *value, unsigned *size) {
    if (!value || !size) return sk_error(SK_EINVAL);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);
    dm_host_mutex_lock(&g_efd_m);
    int err = 0, v = 0, kind = g_efd[s].used, hfd = g_efd[s].host_fd, stype = g_efd[s].sock_type;
    if (!sk_is_net_kind(kind)) err = SK_EBADF;
    else if (level == 0) {
        if (option == 3 || option == 4) {
            if (*size < sizeof v) err = SK_EINVAL;
            else { v = option == 3 ? g_efd[s].ip_tos : g_efd[s].ip_ttl; memcpy(value, &v, sizeof v); *size = sizeof v; }
        } else if (option == 10 || option == 11) {
            v = option == 10 ? g_efd[s].mcast_ttl : g_efd[s].mcast_loop;
            if (*size == 1) { *(uint8_t *)value = (uint8_t)v; *size = 1; }
            else if (*size >= sizeof v) { memcpy(value, &v, sizeof v); *size = sizeof v; }
            else err = SK_EINVAL;
        } else err = SK_ENOPROTOOPT;
    } else if (level == 6) {
        if (stype != SK_SOCK_STREAM || option != 1) err = SK_ENOPROTOOPT;
        else if (*size < sizeof v) err = SK_EINVAL;
        else { v = g_efd[s].nodelay; memcpy(value, &v, sizeof v); *size = sizeof v; }
    } else if (level != 0xffff) err = SK_ENOPROTOOPT;
    else if ((option == 0x1006 || option == 0x1005) && *size >= 16) {
        int64_t ns = option == 0x1006 ? g_efd[s].recv_timeout : g_efd[s].send_timeout;
        int64_t tv[2] = {ns / 1000000000, ns % 1000000000 / 1000};
        memcpy(value, tv, sizeof tv); *size = sizeof tv;
    } else if (*size < sizeof v) err = SK_EINVAL;
    else {
        if (option == 0x1008) v = stype;
        else if (option == 0x1007) {
            if (kind == SK_DARWIN) {
                int raw = 0; socklen_t rl = sizeof raw;
                if (getsockopt(hfd, SOL_SOCKET, SO_ERROR, &raw, &rl) == 0) v = sk_errno_from_darwin(raw);
            } else if (kind == SK_ZT && &dm_zt_geterror) {
                int he = 0; (void)dm_zt_geterror(hfd, &v, &he);
            } else v = 0;
            if (g_efd[s].connecting) {
                if (v != 0) {
                    g_efd[s].connecting = 0;
                } else {
                    int done = (kind != SK_DARWIN);
                    if (kind == SK_DARWIN) {
                        struct pollfd pfd = { .fd = hfd, .events = POLLOUT, .revents = 0 };
                        done = (poll(&pfd, 1, 0) > 0 && (pfd.revents & (POLLOUT | POLLERR | POLLHUP)));
                    }
                    if (done) {
                        g_efd[s].connecting = 0;
                        g_efd[s].connected = 1;
                    }
                }
            }
        } else if (option == 0x1016) v = stype == SK_SOCK_STREAM ? 6 : 17;
        else if (option == 4 || option == 0x200) v = !!(g_efd[s].reuse & option);
        else if (option == 8) v = g_efd[s].keepalive;
        else if (option == 0x4000 || option == 0x8000) v = g_efd[s].no_offload & option;
        else if (option == 0x20) v = g_efd[s].broadcast;
        else if (option == 0x1001) v = g_efd[s].sndbuf;
        else if (option == 0x1002) v = g_efd[s].rcvbuf;
        else err = SK_ENOPROTOOPT;
        if (!err) { memcpy(value, &v, sizeof v); *size = sizeof v; }
    }
    pthread_mutex_unlock(&g_efd_m);
    return err ? sk_error(err) : 0;
}

long dm_sk_sendto(int fd, const void *data, unsigned long n, int flags, const void *a, unsigned al) {
    if (!data && n) return sk_error(SK_EINVAL);
    if (flags & ~(SK_MSG_DONTWAIT | 4 | 0x20000)) return sk_error(SK_EOPNOTSUPP);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);

    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, stype = g_efd[s].sock_type, hfd = g_efd[s].host_fd;
    int shut_w = g_efd[s].shut_write, nonblock = (g_efd[s].flags & SK_NONBLOCK) != 0 || (flags & SK_MSG_DONTWAIT) != 0;
    int bcast = g_efd[s].broadcast, p2p_conn = g_efd[s].p2p_connected;
    uint32_t conn_peer_ip = g_efd[s].peer_addr;
    uint16_t conn_peer_port = g_efd[s].peer_port;
    int64_t snd_to = g_efd[s].send_timeout;
    uint64_t gen = g_efd[s].generation;
    pthread_mutex_unlock(&g_efd_m);

    if (!sk_is_net_kind(kind)) return sk_error(SK_EBADF);
    if (stype == SK_SOCK_DGRAM && n > SK_UDP_MAX) return sk_error(SK_EMSGSIZE);
    if (shut_w) return sk_error(SK_EPIPE);

    if (kind == SK_UDP) {
        uint32_t addr = 0; uint16_t port = 0;
        if (a && sk_addr_parse(a, al, &addr, &port, DM_NET_OFF, 1, 0)) return -1;
        dm_host_mutex_lock(&g_efd_m);
        long r = -1; int err = 0;
        if (g_efd[s].used != SK_UDP) { err = SK_EBADF; goto loop_done; }
        if (g_efd[s].shut_write) { err = SK_EPIPE; goto loop_done; }
        if (!a) { if (!g_efd[s].connected) { err = SK_EDESTADDRREQ; goto loop_done; } addr = g_efd[s].peer_addr; port = g_efd[s].peer_port; }
        if (!port) { err = SK_EINVAL; goto loop_done; }
        if (!addr) addr = 0x7f000001u;
        if (!g_efd[s].port && (err = sk_bind_locked(s, 0, 0))) goto loop_done;
        uint32_t src = g_efd[s].addr ? g_efd[s].addr : 0x7f000001u;
        int target = -1, specificity = -1;
        for (int i = 0; i < EFD_MAX; i++) if (g_efd[i].used == SK_UDP && !g_efd[i].shut_read && g_efd[i].port == port && (!g_efd[i].addr || g_efd[i].addr == addr)) {
            if (g_efd[i].connected && (g_efd[i].peer_addr != src || g_efd[i].peer_port != g_efd[s].port)) continue;
            int score = (g_efd[i].addr != 0) + 2 * g_efd[i].connected;
            if (score > specificity) { target = i; specificity = score; }
        }
        if (target >= 0) {
            int i = target;
            if (g_efd[i].packets < SK_PACKET_MAX && n <= (size_t)g_efd[i].rcvbuf && g_efd[i].queued <= (size_t)g_efd[i].rcvbuf - n) {
                sk_packet *p = malloc(sizeof *p + n);
                if (!p) { err = SK_ENOBUFS; goto loop_done; }
                p->next = NULL; p->addr = src; p->port = g_efd[s].port; p->size = n; if (n) memcpy(p->data, data, n);
                if (g_efd[i].tail) g_efd[i].tail->next = p; else g_efd[i].head = p;
                g_efd[i].tail = p; g_efd[i].queued += n; g_efd[i].packets++; pthread_cond_broadcast(&g_efd_c);
            }
        }
        r = (long)n;
    loop_done:
        pthread_mutex_unlock(&g_efd_m);
        if (r < 0) dm_sk_set_errno(err);
        return r;
    }

    int has_dest = (a != NULL && stype == SK_SOCK_DGRAM);
    uint32_t dst_ip = 0; uint16_t dst_port = 0;
    if (has_dest) {
        int mode = kind == SK_ZT ? DM_NET_ZT : DM_NET_LAN;
        if (sk_addr_parse(a, al, &dst_ip, &dst_port, mode, 1, 1)) return -1;
        if (!dst_port) return sk_error(SK_EINVAL);
        if (!dst_ip) dst_ip = 0x7f000001u;
        if (dst_ip == 0xffffffffu && !bcast) return sk_error(SK_EACCES);
        if (kind == SK_ZT) dst_ip = zt_translate_bcast(dst_ip);
    }

    uint64_t start = guest_ns();
    for (;;) {
        ssize_t sent = -1;
        int herr = 0;
        if (kind == SK_DARWIN) {
            if (has_dest) {
                if (&dm_apple_is_p2p_peer && dm_apple_is_p2p_peer(dst_ip)) {
                    sent = &dm_apple_p2p_sendto_udp ? dm_apple_p2p_sendto_udp(hfd, dst_ip, dst_port, data, n) : -1;
                    if (sent < 0) herr = SK_EHOSTUNREACH;
                } else {
                    int is_bcast_or_mcast = (dst_ip == 0xffffffffu || dst_ip == 0xa9feffffu || (dst_ip & 0xf0000000u) == 0xe0000000u);
                    long p2p_sent = -1;
                    if (is_bcast_or_mcast && &dm_apple_has_p2p_peers && dm_apple_has_p2p_peers() && &dm_apple_p2p_sendto_udp) {
                        p2p_sent = dm_apple_p2p_sendto_udp(hfd, 0xffffffffu, dst_port, data, n);
                    }
                    struct sockaddr_in sin;
                    darwin_fill_sin(&sin, dst_ip, dst_port);
                    sent = sendto(hfd, data, n, 0, (const struct sockaddr *)&sin, sizeof sin);
                    if (sent < 0 && p2p_sent >= 0) sent = p2p_sent;
                    if (sent < 0) herr = sk_errno_from_darwin(errno);
                }
            } else if (stype == SK_SOCK_DGRAM && p2p_conn) {
                sent = &dm_apple_p2p_sendto_udp ? dm_apple_p2p_sendto_udp(hfd, conn_peer_ip, conn_peer_port, data, n) : -1;
                if (sent < 0) herr = SK_EHOSTUNREACH;
            } else {
                sent = send(hfd, data, n, 0);
                if (sent < 0) herr = sk_errno_from_darwin(errno);
            }
        } else {
            if (!&dm_zt_sendto) return sk_fail();
            sent = dm_zt_sendto(hfd, data, n, flags, has_dest, dst_ip, dst_port, &herr);
        }
        if (sent >= 0) return (long)sent;
        if (herr != SK_EAGAIN || nonblock) return sk_error(herr ? herr : SK_EIO);

        dm_host_mutex_lock(&g_efd_m);
        if (g_efd[s].used != kind || g_efd[s].generation != gen) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EBADF);
        }
        int64_t left = snd_to ? snd_to - (int64_t)(guest_ns() - start) : 25000000;
        if (snd_to && left <= 0) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EAGAIN);
        }
        if (left > 25000000) left = 25000000;
        g_efd[s].wait_out++;
        g_net_waiters++;
        pump_poke_locked();
        int intr = dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, left);
        if (g_efd[s].wait_out > 0) g_efd[s].wait_out--;
        pump_waiter_leave_locked();
        pthread_mutex_unlock(&g_efd_m);
        if (intr) return sk_error(SK_EINTR);
    }
}

long dm_sk_recvfrom(int fd, void *data, unsigned long n, int flags, void *a, unsigned *al) {
    if ((!data && n) || (a && !al)) return sk_error(SK_EINVAL);
    if (flags & ~(SK_MSG_DONTWAIT | SK_MSG_PEEK)) return sk_error(SK_EOPNOTSUPP);
    int s = sk_slot(fd);
    if (s < 0) return sk_error(SK_EBADF);

    dm_host_mutex_lock(&g_efd_m);
    int kind = g_efd[s].used, hfd = g_efd[s].host_fd;
    uint64_t gen = g_efd[s].generation;
    pthread_mutex_unlock(&g_efd_m);

    if (!sk_is_net_kind(kind)) return sk_error(SK_EBADF);

    if (kind == SK_UDP) {
        dm_host_mutex_lock(&g_efd_m);
        long r = -1; int err = 0;
        if (g_efd[s].used != SK_UDP) { err = SK_EBADF; goto loop_rx_done; }
        uint64_t start = guest_ns();
        for (;;) {
            if (g_efd[s].used != SK_UDP || g_efd[s].generation != gen) { err = SK_EBADF; break; }
            sk_packet *p = g_efd[s].head;
            if (p) {
                size_t copied = n < p->size ? n : p->size;
                if (copied) memcpy(data, p->data, copied);
                sk_addr_write(a, al, p->addr, p->port);
                r = (long)copied;
                if (!(flags & SK_MSG_PEEK)) {
                    g_efd[s].head = p->next;
                    if (!p->next) g_efd[s].tail = NULL;
                    g_efd[s].queued -= p->size;
                    g_efd[s].packets--;
                    free(p);
                }
                break;
            }
            if (g_efd[s].shut_read) { r = 0; break; }
            if ((flags & SK_MSG_DONTWAIT) || (g_efd[s].flags & SK_NONBLOCK)) { err = SK_EAGAIN; break; }
            int64_t left = g_efd[s].recv_timeout ? g_efd[s].recv_timeout - (int64_t)(guest_ns() - start) : 100000000;
            if (left <= 0) { err = SK_EAGAIN; break; }
            if (dm_detclock_enabled() && left > 1000000) left = 1000000;
            if (dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, left)) { err = SK_EAGAIN; break; }
        }
    loop_rx_done:
        pthread_mutex_unlock(&g_efd_m);
        if (r < 0) dm_sk_set_errno(err);
        return r;
    }

    uint64_t start = guest_ns();
    for (;;) {
        uint32_t src_ip = 0; uint16_t src_port = 0;
        ssize_t got = -1;
        int herr = 0;
        if (kind == SK_DARWIN) {
            struct sockaddr_in sin;
            memset(&sin, 0, sizeof sin);
            socklen_t sl = sizeof sin;
            int dflags = (flags & SK_MSG_PEEK) ? MSG_PEEK : 0;
            got = recvfrom(hfd, data, n, dflags, (struct sockaddr *)&sin, &sl);
            if (got >= 0) {
                if (sin.sin_family == AF_INET) {
                    src_ip = ntohl(sin.sin_addr.s_addr);
                    src_port = ntohs(sin.sin_port);
                    if (&dm_apple_translate_loopback_udp) dm_apple_translate_loopback_udp(&src_ip, &src_port);
                    if (src_ip && !dm_net_ip_allowed(src_ip, 0, 0)) {
                        // Drop unexpected non-private inbound packet (consume if PEEK was set)
                        if (flags & SK_MSG_PEEK) { uint8_t tmp; (void)recvfrom(hfd, &tmp, 1, 0, NULL, NULL); }
                        continue;
                    }
                }
            } else {
                herr = sk_errno_from_darwin(errno);
            }
        } else {
            if (!&dm_zt_recvfrom) return sk_fail();
            got = dm_zt_recvfrom(hfd, data, n, flags, &src_ip, &src_port, &herr);
        }

        if (got >= 0) {
            if (a && al) {
                if (!src_ip) {
                    dm_host_mutex_lock(&g_efd_m);
                    if (g_efd[s].used == kind && g_efd[s].generation == gen) {
                        src_ip = g_efd[s].peer_addr;
                        src_port = g_efd[s].peer_port;
                    }
                    pthread_mutex_unlock(&g_efd_m);
                }
                sk_addr_write(a, al, src_ip, src_port);
            }
            return (long)got;
        }
        if (herr != SK_EAGAIN) return sk_error(herr ? herr : SK_EIO);

        dm_host_mutex_lock(&g_efd_m);
        if (g_efd[s].used != kind || g_efd[s].generation != gen) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EBADF);
        }
        if (g_efd[s].shut_read) {
            pthread_mutex_unlock(&g_efd_m);
            return 0;
        }
        if ((flags & SK_MSG_DONTWAIT) || (g_efd[s].flags & SK_NONBLOCK)) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EAGAIN);
        }
        int64_t rcv_to = g_efd[s].recv_timeout;
        int64_t left = rcv_to ? rcv_to - (int64_t)(guest_ns() - start) : 50000000;
        if (rcv_to && left <= 0) {
            pthread_mutex_unlock(&g_efd_m);
            return sk_error(SK_EAGAIN);
        }
        if (left > 50000000) left = 50000000;
        if (dm_detclock_enabled() && left > 1000000) left = 1000000;
        g_efd[s].wait_in++;
        g_net_waiters++;
        pump_poke_locked();
        int intr = dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, left);
        if (g_efd[s].wait_in > 0) g_efd[s].wait_in--;
        pump_waiter_leave_locked();
        pthread_mutex_unlock(&g_efd_m);
        if (intr) return sk_error(SK_EAGAIN);
    }
}

long dm_sk_read(int fd, void *data, unsigned long size) {
    dm_host_mutex_lock(&g_efd_m); int event = efd_used(fd); pthread_mutex_unlock(&g_efd_m);
    if (!event) return dm_sk_recvfrom(fd, data, size, 0, NULL, NULL);
    if (!data || size < sizeof(uint64_t)) return sk_error(SK_EINVAL);
    uint64_t v; if (efd_read(fd, &v)) return -1; memcpy(data, &v, sizeof v); return sizeof v;
}

long dm_sk_write(int fd, const void *data, unsigned long size) {
    dm_host_mutex_lock(&g_efd_m); int event = efd_used(fd); pthread_mutex_unlock(&g_efd_m);
    if (!event) return dm_sk_sendto(fd, data, size, 0, NULL, 0);
    if (!data || size < sizeof(uint64_t)) return sk_error(SK_EINVAL);
    uint64_t v; memcpy(&v, data, sizeof v); return efd_write(fd, v) ? -1 : (long)sizeof v;
}

static int sk_check_live_ready_locked(int slot, int16_t ask) {
    int kind = g_efd[slot].used, hfd = g_efd[slot].host_fd;
    int16_t rev = 0;
    if (kind == SK_DARWIN && hfd >= 0) {
        short dev = 0;
        if (ask & (SK_POLLIN | SK_POLLRDNORM)) dev |= POLLIN;
        if (ask & SK_POLLPRI) dev |= POLLPRI;
        if (ask & (SK_POLLOUT | SK_POLLWRNORM)) dev |= POLLOUT;
        struct pollfd pfd = { .fd = hfd, .events = dev, .revents = 0 };
        int pr = poll(&pfd, 1, 0);
        if (pr < 0) {
            if (errno == EBADF) { g_efd[slot].connecting = 0; return SK_POLLNVAL; }
            return SK_POLLERR;
        }
        if (pr > 0) {
            if (pfd.revents & (POLLIN | POLLRDNORM)) rev |= ask & (SK_POLLIN | SK_POLLRDNORM);
            if (pfd.revents & POLLPRI) rev |= ask & SK_POLLPRI;
            if (pfd.revents & (POLLOUT | POLLWRNORM)) {
                rev |= ask & (SK_POLLOUT | SK_POLLWRNORM);
                g_efd[slot].connecting = 0;
            }
            if (pfd.revents & POLLERR) {
                rev |= SK_POLLERR;
                g_efd[slot].connecting = 0;
            }
            if (pfd.revents & POLLHUP) {
                rev |= SK_POLLHUP;
                g_efd[slot].connecting = 0;
                if (ask & (SK_POLLIN | SK_POLLRDNORM)) rev |= ask & (SK_POLLIN | SK_POLLRDNORM);
            }
            if (pfd.revents & POLLNVAL) {
                rev |= SK_POLLNVAL;
                g_efd[slot].connecting = 0;
            }
        }
    } else if (kind == SK_ZT && hfd >= 0 && &dm_zt_poll) {
        int16_t zrev = 0;
        int herr = 0;
        int zr = dm_zt_poll(&hfd, &ask, &zrev, 1, 0, &herr);
        if (zr < 0) {
            g_efd[slot].connecting = 0;
            return herr == SK_EBADF ? SK_POLLNVAL : SK_POLLERR;
        }
        if (zr > 0) {
            rev = zrev;
            if (zrev & (SK_POLLOUT | SK_POLLERR | SK_POLLHUP | SK_POLLNVAL)) g_efd[slot].connecting = 0;
        }
    }
    return rev;
}

static int efd_ready(sk_pollfd *p, uint64_t n, const uint8_t *tracked, const uint64_t generation[EFD_MAX]) {
    int ready = 0;
    for (uint64_t i = 0; i < n; i++) {
        p[i].revents = 0;
        int s = sk_slot(p[i].fd);
        if (s < 0 || !tracked[s]) continue;
        if (!g_efd[s].used || g_efd[s].generation != generation[s]) { p[i].revents = SK_POLLNVAL; ready++; continue; }
        if (g_efd[s].used == SK_EFD || g_efd[s].used == SK_UDP) {
            if (g_efd[s].used == SK_EFD ? g_efd[s].count != 0 : (g_efd[s].head != NULL || g_efd[s].shut_read))
                p[i].revents |= p[i].events & (SK_POLLIN | SK_POLLRDNORM);
            if (g_efd[s].used == SK_EFD || !g_efd[s].shut_write)
                p[i].revents |= p[i].events & (SK_POLLOUT | SK_POLLWRNORM);
        } else {
            p[i].revents = (int16_t)sk_check_live_ready_locked(s, p[i].events);
        }
        if (p[i].revents) ready++;
    }
    return ready;
}

int dm_sk_poll(void *fds, uint64_t n, int ms) {
    if (n && !fds) return sk_error(SK_EFAULT);
    sk_pollfd *p = fds;
    uint8_t tracked[EFD_MAX] = {0};
    uint64_t generation[EFD_MAX] = {0};
    int any_tracked = 0;

    dm_host_mutex_lock(&g_efd_m);
    for (uint64_t i = 0; i < n; i++) if (p[i].fd >= 0) {
        int s = sk_slot(p[i].fd);
        if (s >= 0 && g_efd[s].used) {
            tracked[s] = 1;
            generation[s] = g_efd[s].generation;
            any_tracked = 1;
            continue;
        }
        static int once;
        if (!once++) LOG("socket: Poll of %llu descriptors with one the host never made (fd %d, events %#x; %d ms): nothing ready at the timeout",
                         (unsigned long long)n, p[i].fd, p[i].events, ms);
    }
    pthread_mutex_unlock(&g_efd_m);

    for (uint64_t i = 0; i < n; i++) p[i].revents = 0;
    if (!any_tracked) return sk_idle(ms);

    int64_t limit = (ms < 0 ? (int64_t)SK_ENDLESS_MS : (int64_t)ms) * 1000000;
    uint64_t start = guest_ns();
    int registered = 0;
    uint8_t w_in[EFD_MAX] = {0}, w_out[EFD_MAX] = {0}, w_pri[EFD_MAX] = {0};
    dm_host_mutex_lock(&g_efd_m);
    int ready;
    while (!(ready = efd_ready(p, n, tracked, generation))) {
        uint64_t elapsed = guest_ns() - start;
        if (elapsed >= (uint64_t)limit) {
            // Endless polls on live sockets keep waiting in SK_ENDLESS_MS slices until ready, paused, or all live fds close.
            if (ms < 0 && registered == 1) {
                int live_left = 0;
                for (uint64_t i = 0; i < n; i++) {
                    int s = sk_slot(p[i].fd);
                    if (s < 0 || !tracked[s]) continue;
                    if (g_efd[s].generation == generation[s] &&
                        (g_efd[s].used == SK_DARWIN || g_efd[s].used == SK_ZT)) { live_left = 1; break; }
                }
                if (live_left) {
                    start = guest_ns();
                    elapsed = 0;
                } else {
                    break;
                }
            } else {
                break;
            }
        }
        int64_t left = limit - (int64_t)elapsed;
        if (!registered) {
            int net_w = 0;
            for (uint64_t i = 0; i < n; i++) {
                int s = sk_slot(p[i].fd);
                if (s < 0 || !tracked[s]) continue;
                int k = g_efd[s].used;
                if (k != SK_DARWIN && k != SK_ZT) continue;
                if ((p[i].events & (SK_POLLIN | SK_POLLRDNORM)) && !w_in[s]) { w_in[s] = 1; g_efd[s].wait_in++; net_w = 1; }
                if ((p[i].events & (SK_POLLOUT | SK_POLLWRNORM)) && !w_out[s]) { w_out[s] = 1; g_efd[s].wait_out++; net_w = 1; }
                if ((p[i].events & SK_POLLPRI) && !w_pri[s]) { w_pri[s] = 1; g_efd[s].wait_pri++; net_w = 1; }
            }
            if (net_w) { g_net_waiters++; pump_poke_locked(); }
            registered = net_w ? 1 : -1;
        }
        if (dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, dm_detclock_enabled() && left > 1000000 ? 1000000 : left)) break;
    }
    if (registered == 1) {
        for (int s = 0; s < EFD_MAX; s++) {
            if (w_in[s] && g_efd[s].wait_in > 0) g_efd[s].wait_in--;
            if (w_out[s] && g_efd[s].wait_out > 0) g_efd[s].wait_out--;
            if (w_pri[s] && g_efd[s].wait_pri > 0) g_efd[s].wait_pri--;
        }
        pump_waiter_leave_locked();
    }
    pthread_mutex_unlock(&g_efd_m);
    return ready;
}

int dm_sk_select(int nfds, uint64_t *r, uint64_t *w, uint64_t *e, const int64_t *tv) {
    if (nfds < 0 || (tv && (tv[0] < 0 || tv[1] < 0 || tv[1] >= 1000000))) return sk_error(SK_EINVAL);
    if (nfds > 1024) nfds = 1024;
    uint64_t *sets[3] = {r, w, e};
    static const int16_t ask[3] = {SK_POLLIN, SK_POLLOUT, SK_POLLPRI};
    sk_pollfd p[EFD_MAX]; int np = 0;
    for (int fd = DM_LOCAL_FD_BASE; fd < nfds && fd < DM_LOCAL_FD_BASE + EFD_MAX; fd++) {
        int in = 0; int16_t ev = 0;
        for (int k = 0; k < 3; k++) if (sets[k] && (sets[k][fd >> 6] >> (fd & 63) & 1)) { in = 1; ev |= ask[k]; }
        if (in) p[np++] = (sk_pollfd){fd, ev, 0};
    }
    int64_t ms = -1;
    if (tv) {
        if (tv[0] >= 0x7fffffff / 1000) ms = 0x7fffffff;
        else {
            int64_t us_ms = (tv[1] + 999) / 1000;
            ms = tv[0] * 1000 + (us_ms > 0x7fffffff ? 0x7fffffff : us_ms);
            if (ms > 0x7fffffff) ms = 0x7fffffff;
        }
    }
    if (dm_sk_poll(p, (uint64_t)np, (int)ms) < 0) return -1;
    for (int i = 0; i < np; i++) if (p[i].revents & SK_POLLNVAL) return sk_error(SK_EBADF);
    for (int k = 0; k < 3; k++) if (sets[k]) for (int fd = 0; fd < nfds; fd++) sets[k][fd >> 6] &= ~(1ull << (fd & 63));
    int n = 0;
    for (int i = 0; i < np; i++) {
        if ((p[i].revents & (SK_POLLIN | SK_POLLRDNORM | SK_POLLHUP | SK_POLLERR)) && r && (p[i].events & SK_POLLIN)) { r[p[i].fd >> 6] |= 1ull << (p[i].fd & 63); n++; }
        if ((p[i].revents & (SK_POLLOUT | SK_POLLERR)) && w && (p[i].events & SK_POLLOUT)) { w[p[i].fd >> 6] |= 1ull << (p[i].fd & 63); n++; }
        if ((p[i].revents & SK_POLLPRI) && e && (p[i].events & SK_POLLPRI)) { e[p[i].fd >> 6] |= 1ull << (p[i].fd & 63); n++; }
    }
    return n;
}

// ---------- Host-internal raw transport (used by hle_ldn.c across Darwin LAN & embedded ZeroTier) ----------
int dm_raw_open(dm_raw_sock *out, int sock_type) {
    if (!out) return -1;
    memset(out, 0, sizeof *out);
    out->handle = -1;
    int mode = dm_net_mode();
    if (mode == DM_NET_OFF) return -1;
    if (mode == DM_NET_ZT) {
        int herr = 0;
        if (!&dm_zt_ensure_started || dm_zt_ensure_started() != 0 || !&dm_zt_socket) return -1;
        int zfd = dm_zt_socket(sock_type, &herr);
        if (zfd < 0) return -1;
        out->backend = DM_NET_ZT;
        out->sock_type = sock_type;
        out->handle = zfd;
        return 0;
    }
    int dtype = sock_type == 1 ? SOCK_STREAM : SOCK_DGRAM;
    int dproto = sock_type == 1 ? IPPROTO_TCP : IPPROTO_UDP;
    int hfd = socket(AF_INET, dtype, dproto);
    if (hfd < 0) return -1;
    if (darwin_config_nonblock_nosigpipe(hfd) < 0) { close(hfd); return -1; }
    out->backend = DM_NET_LAN;
    out->sock_type = sock_type;
    out->handle = hfd;
    return 0;
}

void dm_raw_close(dm_raw_sock *s) {
    if (!s || s->handle < 0) return;
    if (s->backend == DM_NET_ZT && &dm_zt_close) dm_zt_close(s->handle);
    else if (s->backend == DM_NET_LAN) close(s->handle);
    s->backend = 0;
    s->handle = -1;
}

int dm_raw_set_opts(dm_raw_sock *s, int reuse, int broadcast, int nodelay) {
    if (!s || s->handle < 0) return -1;
    if (s->backend == DM_NET_ZT) {
        int he = 0;
        if (reuse && &dm_zt_setopt) (void)dm_zt_setopt(s->handle, 0xffff, 4, 1, &he);
        if (broadcast && &dm_zt_setopt) (void)dm_zt_setopt(s->handle, 0xffff, 0x20, 1, &he);
        if (nodelay && s->sock_type == 1 && &dm_zt_setopt) (void)dm_zt_setopt(s->handle, 6, 1, 1, &he);
        return 0;
    }
    int one = 1;
    if (reuse) {
        (void)setsockopt(s->handle, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        (void)setsockopt(s->handle, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one);
    }
    if (broadcast) (void)setsockopt(s->handle, SOL_SOCKET, SO_BROADCAST, &one, sizeof one);
    if (nodelay && s->sock_type == 1) (void)setsockopt(s->handle, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    return 0;
}

int dm_raw_bind(dm_raw_sock *s, uint32_t ip_host, uint16_t port_host) {
    if (!s || s->handle < 0) return -1;
    if (s->backend == DM_NET_ZT) {
        int he = 0;
        return (&dm_zt_bind && dm_zt_bind(s->handle, ip_host, port_host, &he) == 0) ? 0 : -1;
    }
    struct sockaddr_in sin;
    darwin_fill_sin(&sin, ip_host, port_host);
    return bind(s->handle, (const struct sockaddr *)&sin, sizeof sin);
}

int dm_raw_listen(dm_raw_sock *s, int backlog) {
    if (!s || s->handle < 0) return -1;
    if (s->backend == DM_NET_ZT) {
        int he = 0;
        return (&dm_zt_listen && dm_zt_listen(s->handle, backlog, &he) == 0) ? 0 : -1;
    }
    return listen(s->handle, backlog);
}

int dm_raw_accept(dm_raw_sock *s, dm_raw_sock *client_out, uint32_t *peer_ip_host, uint16_t *peer_port_host) {
    if (!s || s->handle < 0 || !client_out) return -1;
    memset(client_out, 0, sizeof *client_out);
    client_out->handle = -1;
    if (s->backend == DM_NET_ZT) {
        int he = 0;
        if (!&dm_zt_accept) return -1;
        uint32_t ip = 0; uint16_t port = 0;
        int cfd = dm_zt_accept(s->handle, &ip, &port, &he);
        if (cfd < 0) return -1;
        client_out->backend = DM_NET_ZT;
        client_out->sock_type = 1;
        client_out->handle = cfd;
        if (peer_ip_host) *peer_ip_host = ip;
        if (peer_port_host) *peer_port_host = port;
        return 0;
    }
    struct sockaddr_in sin;
    socklen_t sl = sizeof sin;
    int cfd = accept(s->handle, (struct sockaddr *)&sin, &sl);
    if (cfd < 0) return -1;
    uint32_t ip = ntohl(sin.sin_addr.s_addr);
    uint16_t port = ntohs(sin.sin_port);
    if (&dm_apple_translate_loopback_tcp) dm_apple_translate_loopback_tcp(&ip, &port);
    if (!dm_net_ip_allowed(ip, 0, 0)) { close(cfd); return -1; }
    (void)darwin_config_nonblock_nosigpipe(cfd);
    client_out->backend = DM_NET_LAN;
    client_out->sock_type = 1;
    client_out->handle = cfd;
    if (peer_ip_host) *peer_ip_host = ip;
    if (peer_port_host) *peer_port_host = port;
    return 0;
}

int dm_raw_connect(dm_raw_sock *s, uint32_t ip_host, uint16_t port_host, int timeout_ms) {
    if (!s || s->handle < 0) return -1;
    if (s->backend == DM_NET_LAN && !dm_net_ip_allowed(ip_host, 0, 0)) return -1;
    if (s->backend == DM_NET_ZT) {
        int he = 0;
        if (!&dm_zt_connect) return -1;
        int rc = dm_zt_connect(s->handle, ip_host, port_host, &he);
        if (rc == 0 || he == SK_EISCONN) return 0;
        if (he != SK_EINPROGRESS && he != SK_EALREADY) return -1;
        int waited = 0;
        while (waited < timeout_ms) {
            int16_t ev = DM_POLLOUT, rev = 0;
            if (&dm_zt_poll && dm_zt_poll(&s->handle, &ev, &rev, 1, 10, &he) > 0 && (rev & (DM_POLLOUT | DM_POLLERR | DM_POLLHUP))) {
                int serr = 0;
                if (&dm_zt_geterror) (void)dm_zt_geterror(s->handle, &serr, &he);
                return serr == 0 ? 0 : -1;
            }
            waited += 10;
        }
        return -1;
    }
    uint32_t conn_ip = ip_host;
    uint16_t conn_port = port_host;
    if (s->sock_type == 1 && &dm_apple_is_p2p_peer && dm_apple_is_p2p_peer(ip_host)) {
        uint16_t proxy_port = 0;
        if (&dm_apple_p2p_redirect_tcp_connect && dm_apple_p2p_redirect_tcp_connect(ip_host, port_host, &proxy_port) == 0 && proxy_port) {
            conn_ip = 0x7f000001u;
            conn_port = proxy_port;
        }
    }
    struct sockaddr_in sin;
    darwin_fill_sin(&sin, conn_ip, conn_port);
    if (connect(s->handle, (const struct sockaddr *)&sin, sizeof sin) == 0) return 0;
    if (errno != EINPROGRESS && errno != EALREADY) return -1;
    struct pollfd pfd = { .fd = s->handle, .events = POLLOUT, .revents = 0 };
    if (poll(&pfd, 1, timeout_ms) <= 0) return -1;
    int serr = 0; socklen_t sl = sizeof serr;
    if (getsockopt(s->handle, SOL_SOCKET, SO_ERROR, &serr, &sl) < 0 || serr != 0) return -1;
    return 0;
}

long dm_raw_sendto(dm_raw_sock *s, const void *buf, size_t len, uint32_t ip_host, uint16_t port_host) {
    if (!s || s->handle < 0) return -1;
    int has_dest = (s->sock_type == 2 && port_host != 0);
    if (s->backend == DM_NET_ZT) {
        int he = 0;
        if (has_dest) {
            ip_host = zt_translate_bcast(ip_host);
            return &dm_zt_sendto ? dm_zt_sendto(s->handle, buf, len, 0, 1, ip_host, port_host, &he) : -1;
        }
        if (!&dm_zt_sendto) return -1;
        const uint8_t *p = (const uint8_t *)buf;
        size_t sent_total = 0;
        int spins = 0;
        while (sent_total < len) {
            he = 0;
            long w = dm_zt_sendto(s->handle, p + sent_total, len - sent_total, 0, 0, 0, 0, &he);
            if (w > 0) { sent_total += (size_t)w; spins = 0; continue; }
            if (w < 0 && (he == SK_EAGAIN || he == SK_EINTR) && spins++ < 50) {
                int16_t ev_out = DM_POLLOUT, rev_out = 0;
                int phe = 0;
                if (&dm_zt_poll) (void)dm_zt_poll(&s->handle, &ev_out, &rev_out, 1, 5, &phe);
                else { struct timespec ts = { 0, 5000000 }; nanosleep(&ts, NULL); }
                continue;
            }
            return sent_total > 0 ? (long)sent_total : -1;
        }
        return (long)sent_total;
    }
    if (has_dest) {
        if (!dm_net_ip_allowed(ip_host, 0, 1)) return -1;
        if (&dm_apple_is_p2p_peer && dm_apple_is_p2p_peer(ip_host)) {
            return &dm_apple_p2p_sendto_udp ? dm_apple_p2p_sendto_udp(s->handle, ip_host, port_host, buf, len) : -1;
        }
        long p2p_sent = -1;
        if ((ip_host == 0xffffffffu || ip_host == 0xa9feffffu) && &dm_apple_has_p2p_peers && dm_apple_has_p2p_peers() && &dm_apple_p2p_sendto_udp) {
            p2p_sent = dm_apple_p2p_sendto_udp(s->handle, 0xffffffffu, port_host, buf, len);
        }
        struct sockaddr_in sin;
        darwin_fill_sin(&sin, ip_host, port_host);
        long r = (long)sendto(s->handle, buf, len, 0, (const struct sockaddr *)&sin, sizeof sin);
        return (r < 0 && p2p_sent >= 0) ? p2p_sent : r;
    }
    // For non-blocking TCP control packets, retry briefly on EAGAIN so SyncNetwork frames never drop mid-write
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent_total = 0;
    int spins = 0;
    while (sent_total < len) {
        ssize_t w = send(s->handle, p + sent_total, len - sent_total, 0);
        if (w > 0) { sent_total += (size_t)w; spins = 0; continue; }
        if (w < 0 && (errno == EAGAIN || errno == EINTR) && spins++ < 50) {
            struct pollfd pfd = { .fd = s->handle, .events = POLLOUT, .revents = 0 };
            (void)poll(&pfd, 1, 5);
            continue;
        }
        return sent_total > 0 ? (long)sent_total : -1;
    }
    return (long)sent_total;
}

long dm_raw_recvfrom(dm_raw_sock *s, void *buf, size_t len, uint32_t *peer_ip_host, uint16_t *peer_port_host) {
    if (!s || s->handle < 0) return -1;
    if (s->backend == DM_NET_ZT) {
        int he = 0;
        uint32_t ip = 0; uint16_t port = 0;
        long r = &dm_zt_recvfrom ? dm_zt_recvfrom(s->handle, buf, len, 0, &ip, &port, &he) : -1;
        if (r < 0 && he == SK_EAGAIN) return -2;   // -2 = would block
        if (r >= 0) {
            if (peer_ip_host) *peer_ip_host = ip;
            if (peer_port_host) *peer_port_host = port;
        }
        return r;
    }
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    socklen_t sl = sizeof sin;
    ssize_t r = recvfrom(s->handle, buf, len, 0, (struct sockaddr *)&sin, &sl);
    if (r < 0) return (errno == EAGAIN || errno == EINTR) ? -2 : -1;
    if (sin.sin_family == AF_INET) {
        uint32_t ip = ntohl(sin.sin_addr.s_addr);
        uint16_t port = ntohs(sin.sin_port);
        if (&dm_apple_translate_loopback_udp) dm_apple_translate_loopback_udp(&ip, &port);
        if (ip && !dm_net_ip_allowed(ip, 0, 0)) return -2;
        if (peer_ip_host) *peer_ip_host = ip;
        if (peer_port_host) *peer_port_host = port;
    }
    return (long)r;
}

int dm_raw_poll(dm_raw_sock **socks, const int16_t *events, int16_t *revents, size_t n, int timeout_ms) {
    if (!socks || !events || !revents || n == 0 || n > 32) return 0;
    for (size_t i = 0; i < n; i++) revents[i] = 0;
    int backend = 0;
    for (size_t i = 0; i < n; i++) if (socks[i] && socks[i]->handle >= 0) { backend = socks[i]->backend; break; }
    if (!backend) {
        if (timeout_ms > 0) { struct timespec ts = { timeout_ms / 1000, (timeout_ms % 1000) * 1000000L }; nanosleep(&ts, NULL); }
        return 0;
    }
    if (backend == DM_NET_ZT) {
        int zfds[32]; int16_t zev[32], zrev[32]; size_t map[32]; size_t nz = 0;
        for (size_t i = 0; i < n; i++) if (socks[i] && socks[i]->handle >= 0) {
            zfds[nz] = socks[i]->handle; zev[nz] = events[i]; zrev[nz] = 0; map[nz] = i; nz++;
        }
        int he = 0;
        int rc = &dm_zt_poll ? dm_zt_poll(zfds, zev, zrev, nz, timeout_ms, &he) : -1;
        if (rc > 0) for (size_t k = 0; k < nz; k++) revents[map[k]] = zrev[k];
        return rc;
    }
    struct pollfd pfds[32]; size_t map[32]; size_t np = 0;
    for (size_t i = 0; i < n; i++) if (socks[i] && socks[i]->handle >= 0) {
        short ev = 0;
        if (events[i] & DM_POLLIN) ev |= POLLIN;
        if (events[i] & DM_POLLOUT) ev |= POLLOUT;
        pfds[np] = (struct pollfd){ .fd = socks[i]->handle, .events = ev, .revents = 0 };
        map[np] = i;
        np++;
    }
    int rc = poll(pfds, (nfds_t)np, timeout_ms);
    if (rc > 0) {
        for (size_t k = 0; k < np; k++) {
            int16_t rv = 0;
            if (pfds[k].revents & (POLLIN | POLLRDNORM)) rv |= DM_POLLIN;
            if (pfds[k].revents & (POLLOUT | POLLWRNORM)) rv |= DM_POLLOUT;
            if (pfds[k].revents & POLLERR) rv |= DM_POLLERR;
            if (pfds[k].revents & POLLHUP) rv |= DM_POLLHUP;
            if (pfds[k].revents & POLLNVAL) rv |= DM_POLLNVAL;
            revents[map[k]] = rv;
        }
    }
    return rc;
}

// ---------- Exported HLE Takeovers (SDK C++ & C nnsocket*) ----------
SKF("_ZN2nn6socket6SocketENS0_6FamilyENS0_4TypeENS0_8ProtocolE", h_sk_Socket, int a, int b, int c) { return dm_sk_socket(a, b, c); }
SKF("_ZN2nn6socket4BindEiPKNS0_8SockAddrEj", h_sk_Bind, int s, const void *a, unsigned n) { return dm_sk_bind(s, a, n); }
SKF("_ZN2nn6socket7ConnectEiPKNS0_8SockAddrEj", h_sk_Connect, int s, const void *a, unsigned n) { return dm_sk_connect(s, a, n); }
SKF("_ZN2nn6socket6ListenEii", h_sk_Listen, int s, int n) { return dm_sk_listen(s, n); }
SKF("_ZN2nn6socket6AcceptEiPNS0_8SockAddrEPj", h_sk_Accept, int s, void *a, unsigned *n) { return dm_sk_accept(s, a, n); }
SKF("_ZN2nn6socket5CloseEi", h_sk_Close, int s) { return dm_sk_close(s); }
SKF("_ZN2nn6socket11GetPeerNameEiPNS0_8SockAddrEPj", h_sk_GetPeerName, int s, void *a, unsigned *n) { return dm_sk_name(s, a, n, 1); }
SKF("_ZN2nn6socket11GetSockNameEiPNS0_8SockAddrEPj", h_sk_GetSockName, int s, void *a, unsigned *n) { return dm_sk_name(s, a, n, 0); }
SKF("_ZN2nn6socket10GetSockOptEiNS0_5LevelENS0_6OptionEPvPj", h_sk_GetSockOpt, int s, int l, int o, void *v, unsigned *n) { return dm_sk_getopt(s, l, o, v, n); }
SKF("_ZN2nn6socket10SetSockOptEiNS0_5LevelENS0_6OptionEPKvj", h_sk_SetSockOpt, int s, int l, int o, const void *v, unsigned n) { return dm_sk_setopt(s, l, o, v, n); }
SKF("_ZN2nn6socket5FcntlEiNS0_12FcntlCommandEz", h_sk_Fcntl, int s, int c, int v) { return dm_sk_fcntl(s, c, v); }
SKF("_ZN2nn6socket11GetPeerNameEiP8sockaddrPj", h_sk_GetPeerName21, int s, void *a, unsigned *n) { return dm_sk_name(s, a, n, 1); }
SKF("_ZN2nn6socket8ShutdownEiNS0_14ShutdownMethodE", h_sk_Shutdown21, int s, int how) { return dm_sk_shutdown(s, how); }
HLE_FORCE("_ZN2nn6socket4ReadEiPvm", "BSD descriptor read", long, h_sk_Read, int s, void *b, unsigned long n) { return dm_sk_read(s, b, n); }
HLE_FORCE("_ZN2nn6socket5WriteEiPKvm", "BSD descriptor write", long, h_sk_Write, int s, const void *b, unsigned long n) { return dm_sk_write(s, b, n); }
HLE_FORCE("_ZN2nn6socket16GetHostEntByNameEPKc", "name resolution (cut): NULL", void *, h_sk_GetHostEnt21, const char *n) { (void)n; dm_sk_set_errno(SK_ENETDOWN); return NULL; }
HLE_FORCE("_ZN2nn6socket12SetAllocatorEPNS_14MemoryResourceE", "socket library allocator; ignored", void, h_sk_SetAlloc, void *r) { (void)r; }
SKF("_ZN2nn6socket4PollEPNS0_6PollFdEmi", h_sk_Poll, void *f, unsigned long n, int t) { return dm_sk_poll(f, n, t); }
SKF("poll", h_libc_Poll, void *f, unsigned long n, int t) { return dm_sk_poll(f, n, t); }

static void *sk_orig_sym(_Atomic uintptr_t *slot, const char *name) {
    uintptr_t p = atomic_load_explicit(slot, memory_order_acquire);
    if (!p) {
        void *sym = guest_sym(name);
        p = sym ? (uintptr_t)sym : 1;
        atomic_store_explicit(slot, p, memory_order_release);
    }
    return p == 1 ? NULL : (void *)p;
}
HLE_FORCE("close", "host socket close when fd is a host socket, else SDK nnmusl close", int, h_libc_Close, int fd) {
    if (sk_owns_open(fd)) return dm_sk_close(fd);
    static _Atomic uintptr_t orig; int (*fn)(int) = sk_orig_sym(&orig, "close");
    return fn ? fn(fd) : sk_error(SK_EBADF);
}
HLE_FORCE("fcntl", "host socket fcntl when fd is a host socket, else SDK nnmusl fcntl", int, h_libc_Fcntl, int fd, int cmd, intptr_t arg) {
    if (sk_owns_open(fd)) return dm_sk_fcntl(fd, cmd, (int)arg);
    static _Atomic uintptr_t orig; int (*fn)(int, int, intptr_t) = sk_orig_sym(&orig, "fcntl");
    return fn ? fn(fd, cmd, arg) : sk_error(SK_EBADF);
}
HLE_FORCE("read", "host socket/EventFd read when fd is a host socket, else SDK nnmusl read", long, h_libc_Read, int fd, void *buf, unsigned long n) {
    if (sk_owns_open(fd)) return dm_sk_read(fd, buf, n);
    static _Atomic uintptr_t orig; long (*fn)(int, void *, unsigned long) = sk_orig_sym(&orig, "read");
    return fn ? fn(fd, buf, n) : sk_error(SK_EBADF);
}
HLE_FORCE("write", "host socket/EventFd write when fd is a host socket, else SDK nnmusl write", long, h_libc_Write, int fd, const void *buf, unsigned long n) {
    if (sk_owns_open(fd)) return dm_sk_write(fd, buf, n);
    static _Atomic uintptr_t orig; long (*fn)(int, const void *, unsigned long) = sk_orig_sym(&orig, "write");
    return fn ? fn(fd, buf, n) : sk_error(SK_EBADF);
}
SKF("_ZN2nn6socket6SelectEiPNS0_5FdSetES2_S2_PNS0_7TimeValE", h_sk_Select, int n, void *r, void *w, void *e, void *t) { return dm_sk_select(n, r, w, e, t); }
HLE_FORCE("_ZN2nn6socket7EventFdEmNS0_12EventFdFlagsE", "a descriptor of the bsd service that works offline: a host counter", int, h_sk_EventFd, unsigned long v, int f) { return efd_create(v, f); }
HLE_FORCE("_ZN2nn6socket11EventFdReadEiPm", "reads the host counter", int, h_sk_EventFdRead, int s, unsigned long *v) { uint64_t c = 0; int r = efd_read(s, &c); if (!r && v) *v = c; return r; }
HLE_FORCE("_ZN2nn6socket12EventFdWriteEim", "adds to the host counter and wakes its pollers", int, h_sk_EventFdWrite, int s, unsigned long v) { return efd_write(s, v); }
SKF("_ZN2nn6socket17ResolverGetOptionEPNS0_14ResolverOptionENS0_17ResolverOptionKeyE", h_sk_ResGet, void *o, int k) { (void)o; (void)k; return sk_fail(); }
SKF("_ZN2nn6socket17ResolverSetOptionERKNS0_14ResolverOptionE", h_sk_ResSet, const void *o) { (void)o; return sk_fail(); }
HLE_FORCE("_ZN2nn6socket4RecvEiPvmNS0_7MsgFlagE", "BSD socket recv", long, h_sk_Recv, int s, void *b, unsigned long n, int f) { return dm_sk_recvfrom(s, b, n, f, NULL, NULL); }
HLE_FORCE("_ZN2nn6socket8RecvFromEiPvmNS0_7MsgFlagEPNS0_8SockAddrEPj", "BSD socket recvfrom", long, h_sk_RecvFrom, int s, void *b, unsigned long n, int f, void *a, unsigned *al) { return dm_sk_recvfrom(s, b, n, f, a, al); }
HLE_FORCE("_ZN2nn6socket4SendEiPKvmNS0_7MsgFlagE", "BSD socket send", long, h_sk_Send, int s, const void *b, unsigned long n, int f) { return dm_sk_sendto(s, b, n, f, NULL, 0); }
HLE_FORCE("_ZN2nn6socket11GetAddrInfoEPKcS2_PKNS0_8AddrInfoEPPS3_", "name resolution (cut): EAI_FAIL", int, h_sk_GetAddrInfo, const char *h, const char *s, const void *hint, void **res) {
    (void)h; (void)s; (void)hint; if (res) *res = NULL; return 4;   // EAI_FAIL
}
HLE_FORCE("_ZN2nn6socket12FreeAddrInfoEPNS0_8AddrInfoE", "pairs with GetAddrInfo (cut)", void, h_sk_FreeAddrInfo, void *ai) { (void)ai; }
HLE_FORCE("_ZN2nn6socket16GetHostEntByNameEPKcPKNS0_14ResolverOptionEm", "name resolution (cut): NULL", void *, h_sk_GetHostEnt, const char *n, const void *o, unsigned long c) { (void)n; (void)o; (void)c; dm_sk_set_errno(SK_ENETDOWN); return NULL; }
HLE_FORCE("_ZN2nn6socket13GetHostByNameEPKc", "name resolution (cut): NULL", void *, h_sk_GetHostByName, const char *n) { (void)n; dm_sk_set_errno(SK_ENETDOWN); return NULL; }
HLE_FORCE("_ZN2nn6socket11GAIStrErrorEi", "resolver error text", const char *, h_sk_GaiStrInt, int e) { (void)e; return "network unavailable"; }
HLE_FORCE("_ZN2nn6socket11GetNameInfoEPK8sockaddrjPcjS4_ji", "reverse name resolution (cut): EAI_FAIL", int, h_sk_GetNameInfo, const void *sa, unsigned sl, char *h, unsigned hl, char *s, unsigned svl, int f) {
    (void)sa; (void)sl; (void)h; (void)hl; (void)s; (void)svl; (void)f; return 4;
}
HLE_FORCE("_ZN2nn6socket12GetLastErrorEv", "socket error code kept by the host", int, h_sk_GetLastError, void) { return dm_sk_errno(); }
// C interface
SKF("nnsocketSocket", h_nsk_Socket, int a, int b, int c) { return dm_sk_socket(a, b, c); }
SKF("nnsocketBind", h_nsk_Bind, int s, const void *a, unsigned n) { return dm_sk_bind(s, a, n); }
SKF("nnsocketConnect", h_nsk_Connect, int s, const void *a, unsigned n) { return dm_sk_connect(s, a, n); }
SKF("nnsocketClose", h_nsk_Close, int s) { return dm_sk_close(s); }
SKF("nnsocketGetPeerName", h_nsk_GetPeerName, int s, void *a, unsigned *n) { return dm_sk_name(s, a, n, 1); }
SKF("nnsocketGetSockName", h_nsk_GetSockName, int s, void *a, unsigned *n) { return dm_sk_name(s, a, n, 0); }
SKF("nnsocketGetSockOpt", h_nsk_GetSockOpt, int s, int l, int o, void *v, unsigned *n) { return dm_sk_getopt(s, l, o, v, n); }
SKF("nnsocketSetSockOpt", h_nsk_SetSockOpt, int s, int l, int o, const void *v, unsigned n) { return dm_sk_setopt(s, l, o, v, n); }
SKF("nnsocketFcntl", h_nsk_Fcntl, int s, int c, int v) { return dm_sk_fcntl(s, c, v); }
SKF("nnsocketPoll", h_nsk_Poll, void *f, unsigned long n, int t) { return dm_sk_poll(f, n, t); }
SKF("nnsocketResolverGetOption", h_nsk_ResGet, void *o, int k) { (void)o; (void)k; return sk_fail(); }
SKF("nnsocketResolverSetOption", h_nsk_ResSet, const void *o) { (void)o; return sk_fail(); }
HLE_FORCE("nnsocketRecv", "BSD socket recv (C API)", long, h_nsk_Recv, int s, void *b, unsigned long n, int f) { return dm_sk_recvfrom(s, b, n, f, NULL, NULL); }
HLE_FORCE("nnsocketSend", "BSD socket send (C API)", long, h_nsk_Send, int s, const void *b, unsigned long n, int f) { return dm_sk_sendto(s, b, n, f, NULL, 0); }
HLE_FORCE("nnsocketRecvFrom", "BSD socket recvfrom (C API)", long, h_nsk_RecvFrom, int s, void *b, unsigned long n, int f, void *a, unsigned *al) { return dm_sk_recvfrom(s, b, n, f, a, al); }
HLE_FORCE("nnsocketSendTo", "BSD socket sendto (C API)", long, h_nsk_SendTo, int s, const void *b, unsigned long n, int f, const void *a, unsigned al) { return dm_sk_sendto(s, b, n, f, a, al); }
HLE_FORCE("nnsocketGetHostByNameWithOptions", "name resolution (cut): NULL", void *, h_nsk_GetHost, const char *n, const void *o, unsigned long c) { (void)n; (void)o; (void)c; dm_sk_set_errno(SK_ENETDOWN); return NULL; }
HLE_FORCE("nnsocketGetLastErrno", "socket error code kept by the host", int, h_nsk_GetErrno, void) { return dm_sk_errno(); }
HLE_FORCE("nnsocketSetLastErrno", "socket error code kept by the host", void, h_nsk_SetErrno, int e) { dm_sk_set_errno(e); }
HLE_FORCE("nnsocketRequestCancelHandle", "resolver cancel handle (cut): -1", int, h_nsk_ReqCancel, void) { return sk_fail(); }
HLE_FORCE("nnsocketCancel", "resolver cancel (cut): -1", int, h_nsk_Cancel, int h) { (void)h; return sk_fail(); }
HLE_FORCE("nnsslConnectionGetServerCertDetail", "ssl service (cut): fails", Result, h_ssl_CnGetCertDetail, void *c, void *a, void *b, unsigned d) { (void)c; (void)a; (void)b; (void)d; return RES_FAIL; }
HLE_FORCE("nnsslConnectionSetServerCertBuffer", "ssl service (cut): fails", Result, h_ssl_CnSetCertBuf, void *c, void *b, unsigned n) { (void)c; (void)b; (void)n; return RES_FAIL; }

// ---------- ssl: offline, Initialize and a context's Create / Destroy succeed, everything else that contacts the service fails ----------
#define SSF(m, cname, ...) HLE_FORCE(m, "ssl service (cut): fails", Result, cname, __VA_ARGS__)
HLE_FORCE("_ZN2nn3ssl10InitializeEv", "same as nnsslInitialize: succeeds, creates no session (cut)", Result, h_ssl_InitCpp, void) { return RES_OK; }
HLE_FORCE("_ZN2nn3ssl8FinalizeEv", "pairs with Initialize (cut)", Result, h_ssl_FinCpp, void) { return RES_OK; }
HLE_FORCE("_ZN2nn3ssl7Context6CreateENS1_10SslVersionE", "a session of the local ssl service: succeeds offline, connects to nothing (cut)", Result, h_ssl_CtxCreate, void *self, int v) { (void)self; (void)v; return RES_OK; }
HLE_FORCE("_ZN2nn3ssl7Context7DestroyEv", "pairs with Create (cut)", Result, h_ssl_CtxDestroy, void *self) { (void)self; return RES_OK; }
SSF("_ZN2nn3ssl7Context19RegisterInternalPkiEPmNS1_11InternalPkiE", h_ssl_CtxRegPki, void *self, uint64_t *id, int p) { (void)self; (void)id; (void)p; return RES_FAIL; }
SSF("_ZN2nn3ssl7Context9RemovePkiEm", h_ssl_CtxRemovePki, void *self, uint64_t id) { (void)self; (void)id; return RES_FAIL; }
SSF("_ZN2nn3ssl14BuiltInManager28GetBuiltInCertificateBufSizeEPjPNS0_15CaCertificateIdEj", h_ssl_BiBufSize, uint32_t *o, void *ids, unsigned n) { (void)ids; (void)n; if (o) *o = 0; return RES_FAIL; }
SSF("_ZN2nn3ssl14BuiltInManager22GetBuiltInCertificatesEPPNS1_22BuiltInCertificateInfoEPhjPNS0_15CaCertificateIdEj", h_ssl_BiCerts, void **o, uint8_t *b, unsigned bs, void *ids, unsigned n) { (void)o; (void)b; (void)bs; (void)ids; (void)n; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection6CreateEPNS0_7ContextE", h_ssl_CnCreate, void *self, void *ctx) { (void)self; (void)ctx; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection7DestroyEv", h_ssl_CnDestroy, void *self) { (void)self; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection11DoHandshakeEv", h_ssl_CnHandshake, void *self) { (void)self; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection11SetHostNameEPKcj", h_ssl_CnHost, void *self, const char *h, unsigned n) { (void)self; (void)h; (void)n; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection9SetIoModeENS1_6IoModeE", h_ssl_CnIoMode, void *self, int m) { (void)self; (void)m; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection19SetSessionCacheModeENS1_16SessionCacheModeE", h_ssl_CnCache, void *self, int m) { (void)self; (void)m; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection19SetSocketDescriptorEi", h_ssl_CnSock, void *self, int s) { (void)self; (void)s; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection12GetLastErrorEPNS_6ResultE", h_ssl_CnLastErr, void *self, uint32_t *r) { (void)self; if (r) *r = RES_FAIL; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection18GetVerifyCertErrorEPNS_6ResultE", h_ssl_CnVerifyErr, void *self, uint32_t *r) { (void)self; if (r) *r = RES_FAIL; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection4PeekEPcPij", h_ssl_CnPeek, void *self, char *b, int *o, unsigned n) { (void)self; (void)b; (void)n; if (o) *o = 0; return RES_FAIL; }
SSF("_ZN2nn3ssl10Connection4PollEPNS1_9PollEventES3_j", h_ssl_CnPoll, void *self, void *o, void *i, unsigned t) { (void)self; (void)o; (void)i; (void)t; return RES_FAIL; }
HLE_FORCE("_ZN2nn3ssl10Connection4ReadEPcj", "ssl service (cut): read returns -1", int, h_ssl_CnRead, void *self, char *b, unsigned n) { (void)self; (void)b; (void)n; return -1; }
HLE_FORCE("_ZN2nn3ssl10Connection5WriteEPKcj", "ssl service (cut): write returns -1", int, h_ssl_CnWrite, void *self, const char *b, unsigned n) { (void)self; (void)b; (void)n; return -1; }
#define SSC(m, cname) HLE_FORCE(m, "ssl service (cut): fails", Result, cname, void) { return RES_FAIL; }
SSC("nnsslConnectionCreate", h_nssl_Create) SSC("nnsslConnectionDestroy", h_nssl_Destroy)
SSC("nnsslConnectionDoHandshakeWithCertBuffer", h_nssl_Handshake) SSC("nnsslConnectionGetConnectionId", h_nssl_GetId)
SSC("nnsslConnectionGetNextAlpnProto", h_nssl_GetAlpn) SSC("nnsslConnectionGetVerifyCertError", h_nssl_VerifyErr)
SSC("nnsslConnectionPeek", h_nssl_Peek) SSC("nnsslConnectionPending", h_nssl_Pending) SSC("nnsslConnectionRead", h_nssl_Read)
SSC("nnsslConnectionSetHostName", h_nssl_SetHost) SSC("nnsslConnectionSetIoMode", h_nssl_SetIo)
SSC("nnsslConnectionSetNextAlpnProto", h_nssl_SetAlpn) SSC("nnsslConnectionSetOption", h_nssl_SetOpt)
SSC("nnsslConnectionSetSessionCacheMode", h_nssl_SetCache) SSC("nnsslConnectionSetSocketDescriptor", h_nssl_SetSock)
SSC("nnsslConnectionSetVerifyOption", h_nssl_SetVerify) SSC("nnsslConnectionWrite", h_nssl_Write)
SSC("nnsslContextDestroy", h_nssl_CtxDestroy) SSC("nnsslContextGetContextId", h_nssl_CtxGetId)
