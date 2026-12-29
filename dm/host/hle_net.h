// NX 18 LAN, Apple Peer-to-Peer (Bonjour/AWDL), & Virtual-LAN networking layer
// (hle_net.c, net_apple.m, hle_zt.c, hle_ldn.c).
// Modes (DM_NET_MODE):
//   "off"      (0, default): 100% offline; EventFd + in-memory loopback UDP only.
//   "lan"      (1):          Local Wi-Fi (Darwin BSD sockets, strictly gated to private/LAN IPv4 subnets)
//                            + Apple Network.framework Bonjour (_nx18ldn._tcp) & routerless AWDL Peer-to-Peer.
//   "zerotier" (2):          Embedded userspace ZeroTier (libzt + lwIP), isolated to DM_ZT_NETWORK_ID with zero VPN entitlements.
#pragma once
#include "hle.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    DM_NET_OFF = 0,
    DM_NET_LAN = 1,
    DM_NET_ZT  = 2,
};

// Horizon BSD poll events
enum {
    DM_POLLIN     = 0x0001,
    DM_POLLPRI    = 0x0002,
    DM_POLLOUT    = 0x0004,
    DM_POLLERR    = 0x0008,
    DM_POLLHUP    = 0x0010,
    DM_POLLNVAL   = 0x0020,
    DM_POLLRDNORM = 0x0040,
    DM_POLLWRNORM = 0x0004,
};

typedef struct {
    int32_t fd;
    int16_t events;
    int16_t revents;
} dm_net_pollfd;

typedef struct {
    int mode;            // DM_NET_OFF / DM_NET_LAN / DM_NET_ZT
    int active;          // 1 when mode != DM_NET_OFF
    int p2p_active;      // 1 when Apple AWDL P2P is forced or active with peers
    int ldn_state;       // LDN_STATE_* (0..6)
    int peer_count;      // connected LDN peers (or discovered nearby peers when idle)
    int rtt_ms;          // -1 when unknown
    char transport[16];  // "Off", "LAN", "AWDL P2P", "ZeroTier"
    char ip_str[32];     // assigned IPv4 string or ""
    char room_name[48];  // host player name or SSID when in room
} dm_net_status_t;

int dm_net_mode(void);
void dm_net_reset_for_test(void);
void dm_net_shutdown(void);
void dm_net_get_status(dm_net_status_t *out);
bool dm_menu_net_status(char *out_title, int title_cap, char *out_subtitle, int sub_cap);
int dm_ldn_status_snapshot(int *out_state, int *out_peer_count, char *out_room, size_t room_cap);

// Returns 0 and writes host-byte-order IPv4 address, netmask, and gateway when active; -1 when offline/unassigned.
int dm_net_primary_ip4(uint32_t *ip_host, uint32_t *mask_host, uint32_t *gw_host);

// Private-subnet allowlist check (host byte order). Enforced on both outbound and inbound LAN peers.
int dm_net_ip_allowed(uint32_t ip_host, int allow_zero, int allow_bcast);

// Lifecycle hook called when focus changes (1 = foreground, 2 = focus lost, 3 = background).
void dm_ldn_on_focus(int focus_state);

// ---------- nifm helpers shared with hle_offline.c ----------
void dm_nifm_set_local_mode(int on);
void dm_nifm_submit_and_wait(void);
Result dm_nifm_get_ip_nbo(uint32_t *out_nbo);
Result dm_nifm_get_ip_config_nbo(uint32_t *ip_nbo, uint32_t *mask_nbo, uint32_t *gw_nbo, uint32_t *dns1_nbo, uint32_t *dns2_nbo);

// ---------- Guest BSD socket surface (hle_net.c, shared with hle_offline.c overloads) ----------
void dm_socket_set_inited(int on);
int dm_sk_errno(void);
void dm_sk_set_errno(int error);
int dm_sk_socket(int family, int type, int protocol);
int dm_sk_bind(int fd, const void *addr, unsigned addrlen);
int dm_sk_connect(int fd, const void *addr, unsigned addrlen);
int dm_sk_listen(int fd, int backlog);
int dm_sk_accept(int fd, void *addr, unsigned *addrlen);
int dm_sk_close(int fd);
int dm_sk_shutdown(int fd, int how);
int dm_sk_name(int fd, void *addr, unsigned *addrlen, int peer);
int dm_sk_fcntl(int fd, int cmd, int value);
int dm_sk_setopt(int fd, int level, int option, const void *value, unsigned size);
int dm_sk_getopt(int fd, int level, int option, void *value, unsigned *size);
long dm_sk_sendto(int fd, const void *data, unsigned long n, int flags, const void *addr, unsigned addrlen);
long dm_sk_recvfrom(int fd, void *data, unsigned long n, int flags, void *addr, unsigned *addrlen);
long dm_sk_read(int fd, void *data, unsigned long size);
long dm_sk_write(int fd, const void *data, unsigned long size);
int dm_sk_poll(void *fds, uint64_t n, int ms);
int dm_sk_select(int nfds, uint64_t *r, uint64_t *w, uint64_t *e, const int64_t *tv);

// ---------- Host-internal raw transport (used by hle_ldn.c across Darwin LAN, Apple AWDL P2P, & ZeroTier) ----------
typedef struct {
    int backend;   // DM_NET_LAN or DM_NET_ZT (0 = closed)
    int sock_type; // 1 = TCP, 2 = UDP
    int handle;    // Darwin fd or libzt fd
} dm_raw_sock;

int dm_raw_open(dm_raw_sock *out, int sock_type);
void dm_raw_close(dm_raw_sock *s);
int dm_raw_set_opts(dm_raw_sock *s, int reuse, int broadcast, int nodelay);
int dm_raw_bind(dm_raw_sock *s, uint32_t ip_host, uint16_t port_host);
int dm_raw_listen(dm_raw_sock *s, int backlog);
int dm_raw_accept(dm_raw_sock *s, dm_raw_sock *client_out, uint32_t *peer_ip_host, uint16_t *peer_port_host);
int dm_raw_connect(dm_raw_sock *s, uint32_t ip_host, uint16_t port_host, int timeout_ms);
long dm_raw_sendto(dm_raw_sock *s, const void *buf, size_t len, uint32_t ip_host, uint16_t port_host);
long dm_raw_recvfrom(dm_raw_sock *s, void *buf, size_t len, uint32_t *peer_ip_host, uint16_t *peer_port_host);
int dm_raw_poll(dm_raw_sock **socks, const int16_t *events, int16_t *revents, size_t n, int timeout_ms);

// ---------- Apple Network.framework Bonjour + Routerless AWDL Peer-to-Peer (net_apple.m; weak fallbacks in hle_net.c) ----------
int dm_apple_net_enabled(void);
int dm_apple_force_p2p(void);
void dm_apple_net_ensure(uint32_t lan_ip_host, uint32_t lan_mask_host);
void dm_apple_net_stop(void);
uint32_t dm_apple_virtual_ip4(void);
void dm_apple_set_ldn_port(uint16_t port_host);
void dm_apple_set_room_meta(const char *title_id, const char *player_name, const char *game_name, int hosting, int players, int max_players);
int dm_apple_peer_count(void);
size_t dm_apple_discovered_peers(uint32_t *out_ips, uint16_t *out_ports, size_t max_peers);
int dm_apple_is_p2p_peer(uint32_t ip_host);
int dm_apple_has_p2p_peers(void);
long dm_apple_p2p_sendto_udp(int darwin_udp_fd, uint32_t dst_ip_host, uint16_t dst_port_host, const void *buf, size_t len);
int dm_apple_p2p_redirect_tcp_connect(uint32_t dst_ip_host, uint16_t dst_port_host, uint16_t *out_local_proxy_port);
void dm_apple_translate_loopback_udp(uint32_t *ip_host, uint16_t *port_host);
void dm_apple_translate_loopback_tcp(uint32_t *ip_host, uint16_t *port_host);

// ---------- Optional embedded ZeroTier (libzt) backend hooks (hle_zt.c; weak fallbacks in hle_net.c) ----------
int dm_zt_compiled(void);
int dm_zt_provision_identity(const char *storage_dir, char out_node_id[16], int generate_if_missing);
int dm_zt_ensure_started(void);
void dm_zt_stop(void);
uint64_t dm_zt_node_id(void);
int dm_zt_get_ip4(uint32_t *ip_host, uint32_t *mask_host);
int dm_zt_socket(int sock_type, int *out_horizon_err);
int dm_zt_close(int zfd);
int dm_zt_bind(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err);
int dm_zt_connect(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err);
int dm_zt_listen(int zfd, int backlog, int *out_horizon_err);
int dm_zt_accept(int zfd, uint32_t *peer_ip_host, uint16_t *peer_port_host, int *out_horizon_err);
int dm_zt_shutdown(int zfd, int how, int *out_horizon_err);
int dm_zt_disconnect_udp(int zfd, int *out_horizon_err);
int dm_zt_getsockname(int zfd, int peer, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err);
int dm_zt_setopt(int zfd, int level, int opt, int val, int *out_horizon_err);
int dm_zt_geterror(int zfd, int *out_sock_err, int *out_horizon_err);
long dm_zt_sendto(int zfd, const void *buf, size_t len, int flags, int has_dest, uint32_t ip_host, uint16_t port_host, int *out_horizon_err);
long dm_zt_recvfrom(int zfd, void *buf, size_t len, int flags, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err);
int dm_zt_poll(const int *zfds, const int16_t *events, int16_t *revents, size_t n, int timeout_ms, int *out_horizon_err);
