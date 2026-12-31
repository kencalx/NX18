// Apple Network.framework Bonjour (_nx18ldn._tcp) + Routerless AWDL Peer-to-Peer multiplayer layer.
// - Zero special Apple Developer entitlements required (works with standard/free Apple ID signing & sideloading;
//   uses NSLocalNetworkUsageDescription + NSBonjourServices: _nx18ldn._tcp).
// - On shared Wi-Fi subnets: discovers nearby Macs, iPhones, and iPads via Bonjour mDNS and feeds their direct
//   LAN IPv4 addresses into hle_ldn.c (bypassing dropped UDP broadcasts and iOS multicast restrictions).
// - On routerless flights/road-trips or isolated hotel/campus Wi-Fi (or DM_APPLE_P2P=force): assigns each device
//   a link-local virtual IPv4 (169.254.x.y/16) and multiplexes both nn::ldn (port 11452) and guest nn::socket
//   UDP/TCP gameplay traffic over Apple Wireless Direct Link (AWDL, includePeerToPeer=true) nw_connection_t
//   tunnels while preserving 100% native Darwin socket poll/select wakeups via localhost injectors/proxies.
#import <Foundation/Foundation.h>
#import <Network/Network.h>

#include "hle_net.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#define NXP2_MAGIC        0x3250584Eu   // 'NXP2'
#define NXP2_BONJOUR_TYPE "_nx18ldn._tcp"
#define NXP2_MAX_PEERS    16
#define NXP2_MAX_INJ      32
#define NXP2_MAX_STREAMS  32
#define NXP2_MAX_PAYLOAD  65535u
#define NXP2_MAX_TX_BUF   (4u * 1024u * 1024u)

enum {
    NXP2_PKT_HELLO     = 0,
    NXP2_PKT_UDP       = 1,
    NXP2_PKT_TCP_OPEN  = 2,
    NXP2_PKT_TCP_DATA  = 3,
    NXP2_PKT_TCP_CLOSE = 4,
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint8_t  type;
    uint8_t  flags;
    uint16_t stream_id;
    uint32_t src_vip;
    uint16_t src_port;
    uint16_t dst_port;
    uint32_t payload_len;
} nxp2_hdr_t;

_Static_assert(sizeof(nxp2_hdr_t) == 20, "nxp2_hdr_t must be 20 bytes");

typedef struct {
    int             used;
    char            service_name[128];
    uint64_t        uid;
    uint32_t        vip;
    uint32_t        lan_ip;
    uint32_t        lan_mask;
    uint16_t        ldn_port;
    int             use_p2p;
    int             conn_ready;
    int             dialing;
    nw_endpoint_t   endpoint;
    nw_connection_t conn;
    NSMutableData  *rx_buf;
} apple_peer_t;

typedef struct {
    int      used;
    int      fd;
    uint16_t local_port;
    uint32_t src_vip;
    uint16_t src_port;
    uint64_t tick;
} udp_inj_t;

typedef struct {
    int               used;
    uint16_t          stream_id;
    uint64_t          peer_uid;
    uint32_t          peer_vip;
    uint16_t          src_port;
    uint16_t          dst_port;
    uint16_t          local_cli_port;   // for inbound TCP accept() peer translation
    int               listen_fd;
    int               sock_fd;
    _Atomic int      *fd_refs;
    NSMutableData    *tx_buf;
    dispatch_source_t read_src;
    dispatch_source_t write_src;
    dispatch_source_t accept_src;
} tcp_bridge_t;

static pthread_mutex_t g_ap_mu = PTHREAD_MUTEX_INITIALIZER;
static dispatch_queue_t g_nw_q;
static nw_listener_t g_listener;
static nw_browser_t g_browser;
static int g_ap_started = 0;
static uint64_t g_my_uid = 0;
static uint32_t g_my_vip = 0;
static uint32_t g_my_lan_ip = 0;
static uint32_t g_my_lan_mask = 0;
static uint16_t g_my_ldn_port = 11452;
static char g_meta_tid[20];
static char g_meta_player[40];
static char g_meta_game[64];
static int g_meta_hosting = 0;
static int g_meta_players = 0;
static int g_meta_max_players = 0;
static uint16_t g_next_stream_id = 1;
static uint64_t g_inj_clock = 0;

static apple_peer_t g_peers[NXP2_MAX_PEERS];
static udp_inj_t g_udp_inj[NXP2_MAX_INJ];
static tcp_bridge_t g_streams[NXP2_MAX_STREAMS];

// Inbound connections accepted on g_listener before HELLO identifies their peer slot
static NSMutableArray<id> *g_pending_conns;

static void ap_ensure_identity_locked(void) {
    if (!g_my_uid) {
        arc4random_buf(&g_my_uid, sizeof g_my_uid);
        if (!g_my_uid) g_my_uid = 1;
    }
    if (!g_my_vip) {
        uint32_t r = arc4random();
        uint32_t b1 = 18u + ((r >> 8) % 220u);   // 169.254.18..237.1..253
        uint32_t b0 = 1u + (r % 253u);
        g_my_vip = 0xa9fe0000u | (b1 << 8) | b0;
    }
}

int dm_apple_net_enabled(void) {
    const char *e = getenv("DM_APPLE_P2P");
    if (e && (*e == '0' || !strcasecmp(e, "off") || !strcasecmp(e, "false") || !strcasecmp(e, "no"))) return 0;
    return 1;
}

int dm_apple_force_p2p(void) {
    const char *e = getenv("DM_APPLE_P2P");
    return e && (!strcasecmp(e, "force") || !strcasecmp(e, "p2p") || !strcasecmp(e, "awdl"));
}

uint32_t dm_apple_virtual_ip4(void) {
    dm_host_mutex_lock(&g_ap_mu);
    ap_ensure_identity_locked();
    uint32_t v = g_my_vip;
    pthread_mutex_unlock(&g_ap_mu);
    return v;
}

static nw_parameters_t ap_make_tcp_params(void) {
    nw_parameters_t params = nw_parameters_create_secure_tcp(
        NW_PARAMETERS_DISABLE_PROTOCOL,
        ^(nw_protocol_options_t tcp_opts) {
            nw_tcp_options_set_no_delay(tcp_opts, true);
        }
    );
    if (params) {
        nw_parameters_set_include_peer_to_peer(params, true);
        nw_parameters_set_reuse_local_address(params, true);
    }
    return params;
}

static void ap_set_txt_str(nw_txt_record_t txt, const char *key, const char *val) {
    if (!txt || !key || !val) return;
    nw_txt_record_set_key(txt, key, (const uint8_t *)val, strlen(val));
}

static void ap_update_advertisement_locked(void) {
    if (!g_listener) return;
    char svc_name[48], uid_s[20], vip_s[12], ip4_s[12], msk_s[12], prt_s[12];
    snprintf(svc_name, sizeof svc_name, "nx18-%012llx", (unsigned long long)(g_my_uid & 0xffffffffffffULL));
    snprintf(uid_s, sizeof uid_s, "%016llx", (unsigned long long)g_my_uid);
    snprintf(vip_s, sizeof vip_s, "%08x", g_my_vip);
    uint32_t adv_lan = dm_apple_force_p2p() ? 0 : g_my_lan_ip;
    uint32_t adv_msk = dm_apple_force_p2p() ? 0 : g_my_lan_mask;
    snprintf(ip4_s, sizeof ip4_s, "%08x", adv_lan);
    snprintf(msk_s, sizeof msk_s, "%08x", adv_msk);
    snprintf(prt_s, sizeof prt_s, "%u", (unsigned)g_my_ldn_port);

    nw_advertise_descriptor_t adv = nw_advertise_descriptor_create_bonjour_service(svc_name, NXP2_BONJOUR_TYPE, "local.");
    if (!adv) return;
    nw_txt_record_t txt = nw_txt_record_create_dictionary();
    if (txt) {
        ap_set_txt_str(txt, "uid", uid_s);
        ap_set_txt_str(txt, "vip", vip_s);
        ap_set_txt_str(txt, "ip4", ip4_s);
        ap_set_txt_str(txt, "msk", msk_s);
        ap_set_txt_str(txt, "prt", prt_s);
        if (g_meta_tid[0]) ap_set_txt_str(txt, "tid", g_meta_tid);
        if (g_meta_player[0]) ap_set_txt_str(txt, "ply", g_meta_player);
        if (g_meta_game[0]) ap_set_txt_str(txt, "gam", g_meta_game);
        ap_set_txt_str(txt, "hst", g_meta_hosting ? "1" : "0");
        if (g_meta_players > 0) {
            char cur_s[8], max_s[8];
            snprintf(cur_s, sizeof cur_s, "%d", g_meta_players);
            ap_set_txt_str(txt, "cur", cur_s);
            if (g_meta_max_players > 0) {
                snprintf(max_s, sizeof max_s, "%d", g_meta_max_players);
                ap_set_txt_str(txt, "max", max_s);
            }
        }
        nw_advertise_descriptor_set_txt_record_object(adv, txt);
    }
    nw_listener_set_advertise_descriptor(g_listener, adv);
}

static void ap_recompute_peer_mode_locked(apple_peer_t *p) {
    if (!p || !p->used) return;
    if (dm_apple_force_p2p() || !g_my_lan_ip || !p->lan_ip || !g_my_lan_mask) {
        p->use_p2p = 1;
        return;
    }
    p->use_p2p = ((g_my_lan_ip & g_my_lan_mask) != (p->lan_ip & g_my_lan_mask)) ? 1 : 0;
}

static void ap_send_frame_on_conn(nw_connection_t conn, const nxp2_hdr_t *hdr, const void *payload, size_t len) {
    if (!conn || !hdr) return;
    size_t total = sizeof(*hdr) + len;
    uint8_t *buf = (uint8_t *)malloc(total);
    if (!buf) return;
    memcpy(buf, hdr, sizeof(*hdr));
    if (len && payload) memcpy(buf + sizeof(*hdr), payload, len);
    dispatch_data_t d = dispatch_data_create(buf, total, g_nw_q, ^{ free(buf); });
    nw_connection_send(conn, d, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t err) {
        (void)err;
    });
}

static void ap_close_stream_locked(tcp_bridge_t *st, int notify_remote) {
    if (!st || !st->used) return;
    uint16_t sid = st->stream_id;
    uint64_t puid = st->peer_uid;
    uint32_t pvip = st->peer_vip;
    nw_connection_t pconn = nil;
    if (notify_remote && (puid || pvip)) {
        for (int i = 0; i < NXP2_MAX_PEERS; i++) {
            if (g_peers[i].used && ((puid && g_peers[i].uid == puid) || (pvip && g_peers[i].vip == pvip)) && g_peers[i].conn_ready) {
                pconn = g_peers[i].conn;
                break;
            }
        }
    }
    dispatch_source_t rsrc = st->read_src;
    dispatch_source_t wsrc = st->write_src;
    dispatch_source_t asrc = st->accept_src;
    int sfd = st->sock_fd;
    int lfd = st->listen_fd;
    _Atomic int *refs = st->fd_refs;
    st->read_src = nil;
    st->write_src = nil;
    st->accept_src = nil;
    st->tx_buf = nil;
    st->sock_fd = -1;
    st->listen_fd = -1;
    st->fd_refs = NULL;
    st->used = 0;

    // Cancel handlers own closing sfd/lfd when a dispatch source is attached (prevents close-reuse race).
    if (rsrc) dispatch_source_cancel(rsrc);
    if (wsrc) dispatch_source_cancel(wsrc);
    if (!rsrc && !wsrc) {
        if (sfd >= 0) close(sfd);
        if (refs) free(refs);
    }
    if (asrc) dispatch_source_cancel(asrc);
    else if (lfd >= 0) close(lfd);

    if (pconn) {
        nxp2_hdr_t h = {
            .magic = NXP2_MAGIC, .type = NXP2_PKT_TCP_CLOSE, .flags = 0,
            .stream_id = sid, .src_vip = g_my_vip, .src_port = 0, .dst_port = 0, .payload_len = 0
        };
        ap_send_frame_on_conn(pconn, &h, NULL, 0);
    }
}

static void ap_close_peer_streams_locked(uint64_t puid, uint32_t pvip) {
    if (!puid && !pvip) return;
    for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
        if (g_streams[i].used &&
            ((puid && g_streams[i].peer_uid == puid) || (pvip && g_streams[i].peer_vip == pvip))) {
            ap_close_stream_locked(&g_streams[i], 0);
        }
    }
}

static void ap_arm_stream_writer_locked(int slot_idx) {
    tcp_bridge_t *st = &g_streams[slot_idx];
    if (!st->used || st->sock_fd < 0 || !st->fd_refs || st->write_src || !st->tx_buf.length) return;
    int sfd = st->sock_fd;
    uint16_t sid = st->stream_id;
    _Atomic int *refs = st->fd_refs;
    dispatch_source_t wsrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)sfd, 0, g_nw_q);
    if (!wsrc) return;
    atomic_fetch_add_explicit(refs, 1, memory_order_relaxed);
    st->write_src = wsrc;
    dispatch_source_set_cancel_handler(wsrc, ^{
        if (atomic_fetch_sub_explicit(refs, 1, memory_order_acq_rel) == 1) {
            close(sfd);
            free(refs);
        }
    });
    dispatch_source_set_event_handler(wsrc, ^{
        dm_host_mutex_lock(&g_ap_mu);
        if (!g_streams[slot_idx].used || g_streams[slot_idx].stream_id != sid || g_streams[slot_idx].sock_fd != sfd) {
            pthread_mutex_unlock(&g_ap_mu);
            return;
        }
        NSMutableData *tx = g_streams[slot_idx].tx_buf;
        while (tx.length > 0) {
            ssize_t w = send(sfd, tx.bytes, tx.length, 0);
            if (w > 0) {
                [tx replaceBytesInRange:NSMakeRange(0, (NSUInteger)w) withBytes:NULL length:0];
                continue;
            }
            if (w < 0 && (errno == EAGAIN || errno == EINTR)) break;
            ap_close_stream_locked(&g_streams[slot_idx], 1);
            pthread_mutex_unlock(&g_ap_mu);
            return;
        }
        if (!tx.length) {
            dispatch_source_t cur = g_streams[slot_idx].write_src;
            g_streams[slot_idx].write_src = nil;
            if (cur) dispatch_source_cancel(cur);
        }
        pthread_mutex_unlock(&g_ap_mu);
    });
    dispatch_resume(wsrc);
}

static int ap_attach_stream_reader_locked(int slot_idx) {
    tcp_bridge_t *st = &g_streams[slot_idx];
    if (!st->used || st->sock_fd < 0) return 0;
    if (st->read_src) return 1;
    int sfd = st->sock_fd;
    uint16_t sid = st->stream_id;

    _Atomic int *refs = (_Atomic int *)malloc(sizeof(_Atomic int));
    if (!refs) { ap_close_stream_locked(st, 1); return 0; }
    atomic_init(refs, 1);

    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)sfd, 0, g_nw_q);
    if (!src) { free(refs); ap_close_stream_locked(st, 1); return 0; }
    st->fd_refs = refs;
    st->read_src = src;
    dispatch_source_set_cancel_handler(src, ^{
        if (atomic_fetch_sub_explicit(refs, 1, memory_order_acq_rel) == 1) {
            close(sfd);
            free(refs);
        }
    });
    dispatch_source_set_event_handler(src, ^{
        uint8_t buf[16384];
        dm_host_mutex_lock(&g_ap_mu);
        if (!g_streams[slot_idx].used || g_streams[slot_idx].stream_id != sid || g_streams[slot_idx].sock_fd != sfd) {
            pthread_mutex_unlock(&g_ap_mu);
            return;
        }
        ssize_t n = recv(sfd, buf, sizeof buf, 0);
        if (n > 0) {
            uint64_t puid = g_streams[slot_idx].peer_uid;
            uint32_t pvip = g_streams[slot_idx].peer_vip;
            nw_connection_t pconn = nil;
            for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                if (g_peers[i].used && g_peers[i].conn &&
                    ((puid && g_peers[i].uid == puid) || (pvip && g_peers[i].vip == pvip))) {
                    pconn = g_peers[i].conn;
                    if (!puid && g_peers[i].uid) g_streams[slot_idx].peer_uid = g_peers[i].uid;
                    break;
                }
            }
            uint32_t my_vip = g_my_vip;
            uint16_t sport = g_streams[slot_idx].src_port;
            uint16_t dport = g_streams[slot_idx].dst_port;
            pthread_mutex_unlock(&g_ap_mu);
            if (pconn) {
                nxp2_hdr_t h = {
                    .magic = NXP2_MAGIC, .type = NXP2_PKT_TCP_DATA, .flags = 0,
                    .stream_id = sid, .src_vip = my_vip, .src_port = sport, .dst_port = dport,
                    .payload_len = (uint32_t)n
                };
                ap_send_frame_on_conn(pconn, &h, buf, (size_t)n);
            }
            return;
        }
        if (n == 0 || (errno != EAGAIN && errno != EINTR)) {
            ap_close_stream_locked(&g_streams[slot_idx], 1);
        }
        pthread_mutex_unlock(&g_ap_mu);
    });
    dispatch_resume(src);
    return 1;
}

static void ap_inject_udp_locked(uint32_t src_vip, uint16_t src_port, uint16_t dst_port, const uint8_t *payload, size_t len) {
    if (!src_vip || !dst_port) return;
    int idx = -1, lru = 0;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < NXP2_MAX_INJ; i++) {
        if (g_udp_inj[i].used && g_udp_inj[i].src_vip == src_vip && g_udp_inj[i].src_port == src_port) {
            idx = i;
            break;
        }
        if (!g_udp_inj[i].used && idx < 0) idx = i;
        if (g_udp_inj[i].used && g_udp_inj[i].tick < oldest) { oldest = g_udp_inj[i].tick; lru = i; }
    }
    if (idx < 0) {
        idx = lru;
        if (g_udp_inj[idx].fd >= 0) close(g_udp_inj[idx].fd);
        g_udp_inj[idx].used = 0;
    }
    if (!g_udp_inj[idx].used) {
        int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (fd < 0) return;
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        struct sockaddr_in sin;
        memset(&sin, 0, sizeof sin);
        sin.sin_len = sizeof sin;
        sin.sin_family = AF_INET;
        sin.sin_addr.s_addr = htonl(0x7f000001u);
        sin.sin_port = 0;
        if (bind(fd, (const struct sockaddr *)&sin, sizeof sin) < 0) { close(fd); return; }
        socklen_t sl = sizeof sin;
        if (getsockname(fd, (struct sockaddr *)&sin, &sl) < 0) { close(fd); return; }
        g_udp_inj[idx] = (udp_inj_t){
            .used = 1, .fd = fd, .local_port = ntohs(sin.sin_port),
            .src_vip = src_vip, .src_port = src_port, .tick = ++g_inj_clock
        };
    } else {
        g_udp_inj[idx].tick = ++g_inj_clock;
    }

    struct sockaddr_in dst;
    memset(&dst, 0, sizeof dst);
    dst.sin_len = sizeof dst;
    dst.sin_family = AF_INET;
    dst.sin_addr.s_addr = htonl(0x7f000001u);
    dst.sin_port = htons(dst_port);
    (void)sendto(g_udp_inj[idx].fd, payload, len, 0, (const struct sockaddr *)&dst, sizeof dst);
}

static int ap_handle_inbound_frame_locked(nw_connection_t conn, apple_peer_t *peer, int is_inbound, const nxp2_hdr_t *hdr, const uint8_t *payload) {
    if (hdr->type == NXP2_PKT_HELLO && hdr->payload_len == 8) {
        uint64_t ruid = 0;
        memcpy(&ruid, payload, 8);
        if (!ruid || ruid == g_my_uid) {
            [g_pending_conns removeObject:conn];
            nw_connection_cancel(conn);
            return -1;
        }
        apple_peer_t *p = peer;
        if (!p) {
            for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                if (g_peers[i].used && g_peers[i].uid == ruid) { p = &g_peers[i]; break; }
            }
            if (!p) {
                for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                    if (!g_peers[i].used) {
                        g_peers[i] = (apple_peer_t){ .used = 1, .ldn_port = 11452 };
                        p = &g_peers[i];
                        break;
                    }
                }
            }
        }
        if (!p) {
            [g_pending_conns removeObject:conn];
            nw_connection_cancel(conn);
            return -1;
        }
        // Simultaneous-dial tie-breaker: lower UID's outbound connection wins on both peers.
        if (p->conn && p->conn != conn) {
            if (is_inbound && g_my_uid < ruid) {
                [g_pending_conns removeObject:conn];
                nw_connection_cancel(conn);
                return -1;
            }
            if (!is_inbound && g_my_uid > ruid) {
                nw_connection_cancel(conn);
                return -1;
            }
            nw_connection_cancel(p->conn);
        }
        p->uid = ruid;
        if (hdr->src_vip) p->vip = hdr->src_vip;
        if (hdr->src_port) p->ldn_port = hdr->src_port;
        p->conn = conn;
        p->conn_ready = 1;
        p->dialing = 0;
        ap_recompute_peer_mode_locked(p);
        [g_pending_conns removeObject:conn];
        // Backfill peer_uid on any stream opened before HELLO completed.
        if (p->vip) {
            for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
                if (g_streams[i].used && !g_streams[i].peer_uid && g_streams[i].peer_vip == p->vip) {
                    g_streams[i].peer_uid = ruid;
                }
            }
        }
        return 0;
    }

    if (hdr->type == NXP2_PKT_UDP) {
        ap_inject_udp_locked(hdr->src_vip, hdr->src_port, hdr->dst_port, payload, hdr->payload_len);
        return 0;
    }

    uint64_t puid = peer ? peer->uid : 0;
    if (!puid) {
        for (int i = 0; i < NXP2_MAX_PEERS; i++) {
            if (g_peers[i].used && (g_peers[i].conn == conn || (hdr->src_vip && g_peers[i].vip == hdr->src_vip))) {
                puid = g_peers[i].uid;
                break;
            }
        }
    }

    if (hdr->type == NXP2_PKT_TCP_OPEN) {
        if (hdr->stream_id == 0) return 0;
        for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
            tcp_bridge_t *st = &g_streams[i];
            if (st->used && st->stream_id == hdr->stream_id &&
                ((puid && st->peer_uid == puid) || (hdr->src_vip && st->peer_vip == hdr->src_vip))) {
                return 0;
            }
        }
        int slot = -1;
        for (int i = 0; i < NXP2_MAX_STREAMS; i++) if (!g_streams[i].used) { slot = i; break; }
        if (slot < 0) return 0;

        int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (fd < 0) return 0;
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        int one = 1;
        (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);

        // Bind to 127.0.0.1:0 first so we know local_cli_port BEFORE connect() wakes the local listener's accept()!
        struct sockaddr_in lsin;
        memset(&lsin, 0, sizeof lsin);
        lsin.sin_len = sizeof lsin;
        lsin.sin_family = AF_INET;
        lsin.sin_addr.s_addr = htonl(0x7f000001u);
        lsin.sin_port = 0;
        if (bind(fd, (const struct sockaddr *)&lsin, sizeof lsin) < 0) { close(fd); return 0; }
        socklen_t lsl = sizeof lsin;
        if (getsockname(fd, (struct sockaddr *)&lsin, &lsl) < 0) { close(fd); return 0; }
        uint16_t cli_port = ntohs(lsin.sin_port);

        g_streams[slot] = (tcp_bridge_t){
            .used = 1, .stream_id = hdr->stream_id, .peer_uid = puid, .peer_vip = hdr->src_vip,
            .src_port = hdr->dst_port, .dst_port = hdr->src_port, .local_cli_port = cli_port,
            .listen_fd = -1, .sock_fd = fd, .fd_refs = NULL, .tx_buf = nil,
            .read_src = nil, .write_src = nil, .accept_src = nil
        };

        struct sockaddr_in dsin;
        memset(&dsin, 0, sizeof dsin);
        dsin.sin_len = sizeof dsin;
        dsin.sin_family = AF_INET;
        dsin.sin_addr.s_addr = htonl(0x7f000001u);
        dsin.sin_port = htons(hdr->dst_port);
        if (connect(fd, (const struct sockaddr *)&dsin, sizeof dsin) < 0 && errno != EINPROGRESS) {
            ap_close_stream_locked(&g_streams[slot], 1);
            return 0;
        }
        (void)ap_attach_stream_reader_locked(slot);
        return 0;
    }

    if (hdr->type == NXP2_PKT_TCP_DATA) {
        for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
            tcp_bridge_t *st = &g_streams[i];
            if (!st->used || st->stream_id != hdr->stream_id || st->sock_fd < 0) continue;
            if (!((puid && st->peer_uid == puid) || (hdr->src_vip && st->peer_vip == hdr->src_vip))) continue;
            size_t off = 0;
            if (!st->tx_buf.length) {
                int sfd = st->sock_fd;
                while (off < hdr->payload_len) {
                    ssize_t w = send(sfd, payload + off, hdr->payload_len - off, 0);
                    if (w > 0) { off += (size_t)w; continue; }
                    if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR || errno == ENOTCONN)) break;
                    ap_close_stream_locked(st, 1);
                    return 0;
                }
            }
            if (off < hdr->payload_len) {
                size_t rem = hdr->payload_len - off;
                if (!st->tx_buf) st->tx_buf = [NSMutableData dataWithCapacity:rem];
                if (st->tx_buf.length + rem > NXP2_MAX_TX_BUF) {
                    ap_close_stream_locked(st, 1);
                    return 0;
                }
                [st->tx_buf appendBytes:payload + off length:rem];
                ap_arm_stream_writer_locked(i);
            }
            break;
        }
        return 0;
    }

    if (hdr->type == NXP2_PKT_TCP_CLOSE) {
        for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
            tcp_bridge_t *st = &g_streams[i];
            if (!st->used || st->stream_id != hdr->stream_id) continue;
            if (!((puid && st->peer_uid == puid) || (hdr->src_vip && st->peer_vip == hdr->src_vip))) continue;
            ap_close_stream_locked(st, 0);
            break;
        }
    }
    return 0;
}

static void ap_schedule_receive(nw_connection_t conn, NSMutableData *rx_buf) {
    nw_connection_receive(conn, 1, 65536, ^(dispatch_data_t content, nw_content_context_t ctx, bool is_complete, nw_error_t err) {
        (void)ctx;
        if (content) {
            dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
                (void)region; (void)offset;
                [rx_buf appendBytes:buffer length:size];
                return true;
            });

            dm_host_mutex_lock(&g_ap_mu);
            apple_peer_t *peer = NULL;
            int is_inbound = [g_pending_conns containsObject:conn] ? 1 : 0;
            for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                if (g_peers[i].used && g_peers[i].conn == conn) { peer = &g_peers[i]; break; }
            }
            while ([rx_buf length] >= sizeof(nxp2_hdr_t)) {
                nxp2_hdr_t hdr;
                memcpy(&hdr, [rx_buf bytes], sizeof hdr);
                if (hdr.magic != NXP2_MAGIC || hdr.payload_len > NXP2_MAX_PAYLOAD) {
                    [rx_buf setLength:0];
                    [g_pending_conns removeObject:conn];
                    pthread_mutex_unlock(&g_ap_mu);
                    nw_connection_cancel(conn);
                    return;
                }
                size_t total = sizeof hdr + hdr.payload_len;
                if ([rx_buf length] < total) break;
                const uint8_t *payload = (const uint8_t *)[rx_buf bytes] + sizeof hdr;
                if (ap_handle_inbound_frame_locked(conn, peer, is_inbound, &hdr, payload) < 0) {
                    [rx_buf setLength:0];
                    pthread_mutex_unlock(&g_ap_mu);
                    return;
                }
                if (!peer) {
                    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                        if (g_peers[i].used && g_peers[i].conn == conn) { peer = &g_peers[i]; break; }
                    }
                }
                [rx_buf replaceBytesInRange:NSMakeRange(0, total) withBytes:NULL length:0];
            }
            pthread_mutex_unlock(&g_ap_mu);
        }
        if (err || is_complete) {
            dm_host_mutex_lock(&g_ap_mu);
            [g_pending_conns removeObject:conn];
            for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                if (g_peers[i].used && g_peers[i].conn == conn) {
                    uint64_t puid = g_peers[i].uid;
                    uint32_t pvip = g_peers[i].vip;
                    g_peers[i].conn = nil;
                    g_peers[i].conn_ready = 0;
                    g_peers[i].dialing = 0;
                    ap_close_peer_streams_locked(puid, pvip);
                }
            }
            pthread_mutex_unlock(&g_ap_mu);
            nw_connection_cancel(conn);
            return;
        }
        ap_schedule_receive(conn, rx_buf);
    });
}

static void ap_send_hello_locked(nw_connection_t conn) {
    uint64_t uid = g_my_uid;
    nxp2_hdr_t h = {
        .magic = NXP2_MAGIC, .type = NXP2_PKT_HELLO, .flags = 0, .stream_id = 0,
        .src_vip = g_my_vip, .src_port = g_my_ldn_port, .dst_port = 0, .payload_len = 8
    };
    ap_send_frame_on_conn(conn, &h, &uid, sizeof uid);
}

static void ap_ensure_peer_conn_locked(apple_peer_t *p, int force_dial) {
    if (!p || !p->used || !p->endpoint || p->conn || p->dialing) return;
    // Tie-break automatic background dials so two devices don't open duplicate simultaneous connections,
    // while still allowing immediate on-demand dial when sending traffic.
    if (!force_dial && g_my_uid > p->uid && p->uid != 0) return;

    nw_parameters_t params = ap_make_tcp_params();
    if (!params) return;
    nw_connection_t conn = nw_connection_create(p->endpoint, params);
    if (!conn) return;

    NSMutableData *rx = [NSMutableData dataWithCapacity:4096];
    p->conn = conn;
    p->rx_buf = rx;
    p->dialing = 1;
    p->conn_ready = 0;

    nw_connection_set_queue(conn, g_nw_q);
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        (void)error;
        dm_host_mutex_lock(&g_ap_mu);
        if (state == nw_connection_state_ready) {
            for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                if (g_peers[i].used && g_peers[i].conn == conn) {
                    g_peers[i].conn_ready = 1;
                    g_peers[i].dialing = 0;
                    break;
                }
            }
        } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                if (g_peers[i].used && g_peers[i].conn == conn) {
                    uint64_t puid = g_peers[i].uid;
                    uint32_t pvip = g_peers[i].vip;
                    g_peers[i].conn = nil;
                    g_peers[i].conn_ready = 0;
                    g_peers[i].dialing = 0;
                    ap_close_peer_streams_locked(puid, pvip);
                }
            }
        }
        pthread_mutex_unlock(&g_ap_mu);
    });
    nw_connection_start(conn);
    // Queue HELLO immediately as the first frame in the stream so it always precedes TCP_OPEN.
    ap_send_hello_locked(conn);
    ap_schedule_receive(conn, rx);
}

static uint64_t ap_txt_hex64(nw_txt_record_t txt, const char *key) {
    if (!txt) return 0;
    __block uint64_t out = 0;
    nw_txt_record_access_key(txt, key, ^bool(const char *k, nw_txt_record_find_key_t found, const uint8_t *val, size_t len) {
        (void)k;
        if (found == nw_txt_record_find_key_non_empty_value && val && len > 0 && len < 24) {
            char tmp[24];
            memcpy(tmp, val, len);
            tmp[len] = '\0';
            out = (uint64_t)strtoull(tmp, NULL, 16);
        }
        return true;
    });
    return out;
}

static uint16_t ap_txt_u16(nw_txt_record_t txt, const char *key, uint16_t def_val) {
    if (!txt) return def_val;
    __block uint16_t out = def_val;
    nw_txt_record_access_key(txt, key, ^bool(const char *k, nw_txt_record_find_key_t found, const uint8_t *val, size_t len) {
        (void)k;
        if (found == nw_txt_record_find_key_non_empty_value && val && len > 0 && len < 16) {
            char tmp[16];
            memcpy(tmp, val, len);
            tmp[len] = '\0';
            int v = atoi(tmp);
            if (v > 0 && v <= 65535) out = (uint16_t)v;
        }
        return true;
    });
    return out;
}

void dm_apple_net_ensure(uint32_t lan_ip_host, uint32_t lan_mask_host) {
    if (!dm_apple_net_enabled()) return;

    dm_host_mutex_lock(&g_ap_mu);
    ap_ensure_identity_locked();
    if (!g_meta_tid[0]) {
        const char *tid = getenv("DM_TITLE_ID");
        if (tid && *tid) snprintf(g_meta_tid, sizeof g_meta_tid, "%s", tid);
    }
    if (!g_meta_player[0]) {
        const char *pn = getenv("DM_PROFILE_NAME");
        if (!pn || !*pn) pn = getenv("DM_USER_NAME");
        if (pn && *pn) snprintf(g_meta_player, sizeof g_meta_player, "%s", pn);
    }
    if (!g_meta_game[0]) {
        const char *gn = getenv("DM_GAME_NAME");
        if (gn && *gn) snprintf(g_meta_game, sizeof g_meta_game, "%s", gn);
    }
    int ip_changed = (g_my_lan_ip != lan_ip_host || g_my_lan_mask != lan_mask_host);
    g_my_lan_ip = lan_ip_host;
    g_my_lan_mask = lan_mask_host;

    if (g_ap_started) {
        if (ip_changed) {
            ap_update_advertisement_locked();
            for (int i = 0; i < NXP2_MAX_PEERS; i++) ap_recompute_peer_mode_locked(&g_peers[i]);
        }
        pthread_mutex_unlock(&g_ap_mu);
        return;
    }

    if (!g_nw_q) g_nw_q = dispatch_queue_create("org.nx18.net.apple", DISPATCH_QUEUE_SERIAL);
    if (!g_pending_conns) g_pending_conns = [NSMutableArray array];

    nw_parameters_t lparams = ap_make_tcp_params();
    nw_listener_t listener = lparams ? nw_listener_create(lparams) : nil;
    if (listener) {
        g_listener = listener;
        nw_listener_set_queue(listener, g_nw_q);
        ap_update_advertisement_locked();
        nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) {
            (void)state; (void)error;
        });
        nw_listener_set_new_connection_handler(listener, ^(nw_connection_t conn) {
            NSMutableData *rx = [NSMutableData dataWithCapacity:4096];
            dm_host_mutex_lock(&g_ap_mu);
            [g_pending_conns addObject:conn];
            pthread_mutex_unlock(&g_ap_mu);

            nw_connection_set_queue(conn, g_nw_q);
            nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t st, nw_error_t err) {
                (void)err;
                if (st == nw_connection_state_failed || st == nw_connection_state_cancelled) {
                    dm_host_mutex_lock(&g_ap_mu);
                    [g_pending_conns removeObject:conn];
                    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                        if (g_peers[i].used && g_peers[i].conn == conn) {
                            uint64_t puid = g_peers[i].uid;
                            uint32_t pvip = g_peers[i].vip;
                            g_peers[i].conn = nil;
                            g_peers[i].conn_ready = 0;
                            g_peers[i].dialing = 0;
                            ap_close_peer_streams_locked(puid, pvip);
                        }
                    }
                    pthread_mutex_unlock(&g_ap_mu);
                }
            });
            nw_connection_start(conn);
            dm_host_mutex_lock(&g_ap_mu);
            ap_send_hello_locked(conn);
            pthread_mutex_unlock(&g_ap_mu);
            ap_schedule_receive(conn, rx);
        });
        nw_listener_start(listener);
    }

    nw_browse_descriptor_t bdesc = nw_browse_descriptor_create_bonjour_service(NXP2_BONJOUR_TYPE, "local.");
    if (bdesc) {
        nw_browse_descriptor_set_include_txt_record(bdesc, true);
        nw_parameters_t bparams = nw_parameters_create();
        nw_parameters_set_include_peer_to_peer(bparams, true);
        nw_browser_t browser = nw_browser_create(bdesc, bparams);
        if (browser) {
            g_browser = browser;
            nw_browser_set_queue(browser, g_nw_q);
            nw_browser_set_state_changed_handler(browser, ^(nw_browser_state_t state, nw_error_t error) {
                (void)state; (void)error;
            });
            nw_browser_set_browse_results_changed_handler(browser, ^(nw_browse_result_t old_res, nw_browse_result_t new_res, bool batch_complete) {
                (void)batch_complete;
                nw_browse_result_change_t chg = nw_browse_result_get_changes(old_res, new_res);
                if (chg == nw_browse_result_change_invalid || chg == nw_browse_result_change_identical) return;

                dm_host_mutex_lock(&g_ap_mu);
                if ((chg & nw_browse_result_change_result_removed) && old_res) {
                    nw_endpoint_t ep = nw_browse_result_copy_endpoint(old_res);
                    const char *sname = ep ? nw_endpoint_get_bonjour_service_name(ep) : NULL;
                    if (sname) {
                        for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                            if (g_peers[i].used && strcmp(g_peers[i].service_name, sname) == 0) {
                                g_peers[i].endpoint = nil;
                                // Keep active gameplay tunnel alive; only retire the slot when no connection is active.
                                if (!g_peers[i].conn && !g_peers[i].dialing) {
                                    g_peers[i].rx_buf = nil;
                                    g_peers[i].used = 0;
                                }
                            }
                        }
                    }
                    pthread_mutex_unlock(&g_ap_mu);
                    return;
                }

                if (!new_res) {
                    pthread_mutex_unlock(&g_ap_mu);
                    return;
                }
                nw_endpoint_t ep = nw_browse_result_copy_endpoint(new_res);
                const char *sname = ep ? nw_endpoint_get_bonjour_service_name(ep) : NULL;
                nw_txt_record_t txt = nw_browse_result_copy_txt_record_object(new_res);
                uint64_t ruid = ap_txt_hex64(txt, "uid");
                uint32_t rvip = (uint32_t)ap_txt_hex64(txt, "vip");
                uint32_t rlan = (uint32_t)ap_txt_hex64(txt, "ip4");
                uint32_t rmsk = (uint32_t)ap_txt_hex64(txt, "msk");
                uint16_t rprt = ap_txt_u16(txt, "prt", 11452);

                if (ruid == g_my_uid || (!ruid && !rvip && !rlan)) {
                    pthread_mutex_unlock(&g_ap_mu);
                    return;
                }

                apple_peer_t *p = NULL;
                for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                    if (g_peers[i].used &&
                        ((ruid && g_peers[i].uid == ruid) ||
                         (sname && g_peers[i].service_name[0] && strcmp(g_peers[i].service_name, sname) == 0))) {
                        p = &g_peers[i];
                        break;
                    }
                }
                if (!p) {
                    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
                        if (!g_peers[i].used) {
                            g_peers[i] = (apple_peer_t){ .used = 1 };
                            p = &g_peers[i];
                            break;
                        }
                    }
                }
                if (p) {
                    if (sname) snprintf(p->service_name, sizeof p->service_name, "%s", sname);
                    if (ruid) p->uid = ruid;
                    if (rvip) p->vip = rvip;
                    p->lan_ip = rlan;
                    p->lan_mask = rmsk;
                    p->ldn_port = rprt;
                    p->endpoint = ep;
                    ap_recompute_peer_mode_locked(p);
                    if (p->use_p2p) ap_ensure_peer_conn_locked(p, 0);
                }
                pthread_mutex_unlock(&g_ap_mu);
            });
            nw_browser_start(browser);
        }
    }

    g_ap_started = 1;
    LOG("net: Apple Network.framework Bonjour + Peer-to-Peer (AWDL) active (vip=%u.%u.%u.%u)",
        (g_my_vip >> 24) & 0xff, (g_my_vip >> 16) & 0xff, (g_my_vip >> 8) & 0xff, g_my_vip & 0xff);
    pthread_mutex_unlock(&g_ap_mu);
}

void dm_apple_net_stop(void) {
    dm_host_mutex_lock(&g_ap_mu);
    if (g_browser) { nw_browser_cancel(g_browser); g_browser = nil; }
    if (g_listener) { nw_listener_cancel(g_listener); g_listener = nil; }
    for (nw_connection_t c in g_pending_conns) nw_connection_cancel(c);
    [g_pending_conns removeAllObjects];
    for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
        if (g_streams[i].used) ap_close_stream_locked(&g_streams[i], 0);
    }
    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
        if (g_peers[i].used) {
            if (g_peers[i].conn) nw_connection_cancel(g_peers[i].conn);
            g_peers[i].conn = nil;
            g_peers[i].endpoint = nil;
            g_peers[i].rx_buf = nil;
            g_peers[i].used = 0;
        }
    }
    for (int i = 0; i < NXP2_MAX_INJ; i++) {
        if (g_udp_inj[i].used && g_udp_inj[i].fd >= 0) close(g_udp_inj[i].fd);
        g_udp_inj[i].used = 0;
        g_udp_inj[i].fd = -1;
    }
    g_ap_started = 0;
    pthread_mutex_unlock(&g_ap_mu);
}

void dm_apple_set_ldn_port(uint16_t port_host) {
    if (!port_host) return;
    dm_host_mutex_lock(&g_ap_mu);
    if (g_my_ldn_port != port_host) {
        g_my_ldn_port = port_host;
        if (g_ap_started) ap_update_advertisement_locked();
    }
    pthread_mutex_unlock(&g_ap_mu);
}

void dm_apple_set_room_meta(const char *title_id, const char *player_name, const char *game_name, int hosting, int players, int max_players) {
    dm_host_mutex_lock(&g_ap_mu);
    if (title_id) snprintf(g_meta_tid, sizeof g_meta_tid, "%s", title_id);
    if (player_name) snprintf(g_meta_player, sizeof g_meta_player, "%s", player_name);
    if (game_name) snprintf(g_meta_game, sizeof g_meta_game, "%s", game_name);
    if (hosting >= 0) g_meta_hosting = hosting ? 1 : 0;
    if (players >= 0) g_meta_players = players;
    if (max_players >= 0) g_meta_max_players = max_players;
    if (g_ap_started && g_listener) ap_update_advertisement_locked();
    pthread_mutex_unlock(&g_ap_mu);
}

int dm_apple_peer_count(void) {
    int n = 0;
    dm_host_mutex_lock(&g_ap_mu);
    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
        if (g_peers[i].used) n++;
    }
    pthread_mutex_unlock(&g_ap_mu);
    return n;
}

size_t dm_apple_discovered_peers(uint32_t *out_ips, uint16_t *out_ports, size_t max_peers) {
    if (!out_ips || max_peers == 0) return 0;
    size_t n = 0;
    dm_host_mutex_lock(&g_ap_mu);
    for (int i = 0; i < NXP2_MAX_PEERS && n < max_peers; i++) {
        if (!g_peers[i].used) continue;
        uint32_t ip = g_peers[i].use_p2p ? g_peers[i].vip : g_peers[i].lan_ip;
        if (!ip) ip = g_peers[i].vip;
        if (!ip) continue;
        out_ips[n] = ip;
        if (out_ports) out_ports[n] = g_peers[i].ldn_port ? g_peers[i].ldn_port : 11452;
        n++;
    }
    pthread_mutex_unlock(&g_ap_mu);
    return n;
}

int dm_apple_is_p2p_peer(uint32_t ip_host) {
    if ((ip_host & 0xffff0000u) != 0xa9fe0000u) return 0;
    int hit = 0;
    dm_host_mutex_lock(&g_ap_mu);
    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
        if (g_peers[i].used && g_peers[i].vip == ip_host) { hit = 1; break; }
    }
    pthread_mutex_unlock(&g_ap_mu);
    return hit;
}

int dm_apple_has_p2p_peers(void) {
    int any = 0;
    dm_host_mutex_lock(&g_ap_mu);
    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
        if (g_peers[i].used && g_peers[i].use_p2p && g_peers[i].vip) { any = 1; break; }
    }
    pthread_mutex_unlock(&g_ap_mu);
    return any;
}

static uint16_t ap_ensure_local_udp_port(int fd) {
    struct sockaddr_in sin;
    socklen_t sl = sizeof sin;
    memset(&sin, 0, sizeof sin);
    if (getsockname(fd, (struct sockaddr *)&sin, &sl) == 0 && sin.sin_port != 0) {
        return ntohs(sin.sin_port);
    }
    memset(&sin, 0, sizeof sin);
    sin.sin_len = sizeof sin;
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(INADDR_ANY);
    sin.sin_port = 0;
    (void)bind(fd, (const struct sockaddr *)&sin, sizeof sin);
    sl = sizeof sin;
    if (getsockname(fd, (struct sockaddr *)&sin, &sl) == 0) return ntohs(sin.sin_port);
    return 0;
}

long dm_apple_p2p_sendto_udp(int darwin_udp_fd, uint32_t dst_ip_host, uint16_t dst_port_host, const void *buf, size_t len) {
    if (!buf && len) return -1;
    if (len > NXP2_MAX_PAYLOAD || !dst_port_host) return -1;
    uint16_t src_port = ap_ensure_local_udp_port(darwin_udp_fd);
    int is_bcast = (dst_ip_host == 0xffffffffu || dst_ip_host == 0xa9feffffu);

    nw_connection_t targets[NXP2_MAX_PEERS];
    int nt = 0;
    uint32_t my_vip = 0;

    dm_host_mutex_lock(&g_ap_mu);
    ap_ensure_identity_locked();
    my_vip = g_my_vip;
    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
        if (!g_peers[i].used) continue;
        if (is_bcast ? g_peers[i].use_p2p : (g_peers[i].vip == dst_ip_host)) {
            if (!g_peers[i].conn) ap_ensure_peer_conn_locked(&g_peers[i], 1);
            if (g_peers[i].conn) targets[nt++] = g_peers[i].conn;
        }
    }
    pthread_mutex_unlock(&g_ap_mu);

    if (nt == 0) return -1;
    nxp2_hdr_t h = {
        .magic = NXP2_MAGIC, .type = NXP2_PKT_UDP, .flags = 0, .stream_id = 0,
        .src_vip = my_vip, .src_port = src_port, .dst_port = dst_port_host, .payload_len = (uint32_t)len
    };
    for (int i = 0; i < nt; i++) ap_send_frame_on_conn(targets[i], &h, buf, len);
    return (long)len;
}

int dm_apple_p2p_redirect_tcp_connect(uint32_t dst_ip_host, uint16_t dst_port_host, uint16_t *out_local_proxy_port) {
    if (!out_local_proxy_port || !dst_port_host) return -1;

    dm_host_mutex_lock(&g_ap_mu);
    apple_peer_t *p = NULL;
    for (int i = 0; i < NXP2_MAX_PEERS; i++) {
        if (g_peers[i].used && g_peers[i].vip == dst_ip_host) { p = &g_peers[i]; break; }
    }
    if (!p) { pthread_mutex_unlock(&g_ap_mu); return -1; }
    if (!p->conn) ap_ensure_peer_conn_locked(p, 1);
    if (!p->conn) { pthread_mutex_unlock(&g_ap_mu); return -1; }

    int slot = -1;
    for (int i = 0; i < NXP2_MAX_STREAMS; i++) if (!g_streams[i].used) { slot = i; break; }
    if (slot < 0) { pthread_mutex_unlock(&g_ap_mu); return -1; }

    int lfd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (lfd < 0) { pthread_mutex_unlock(&g_ap_mu); return -1; }
    int fl = fcntl(lfd, F_GETFL, 0);
    if (fl >= 0) fcntl(lfd, F_SETFL, fl | O_NONBLOCK);
    fcntl(lfd, F_SETFD, FD_CLOEXEC);
    int one = 1;
    (void)setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    sin.sin_len = sizeof sin;
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(0x7f000001u);
    sin.sin_port = 0;
    if (bind(lfd, (const struct sockaddr *)&sin, sizeof sin) < 0 || listen(lfd, 1) < 0) {
        close(lfd);
        pthread_mutex_unlock(&g_ap_mu);
        return -1;
    }
    socklen_t sl = sizeof sin;
    if (getsockname(lfd, (struct sockaddr *)&sin, &sl) < 0) {
        close(lfd);
        pthread_mutex_unlock(&g_ap_mu);
        return -1;
    }
    uint16_t proxy_port = ntohs(sin.sin_port);
    uint64_t puid = p->uid;
    int low_half = (puid && g_my_uid != puid) ? (g_my_uid < puid) : (g_my_vip < dst_ip_host);
    uint16_t base = low_half ? 0x0001u : 0x8001u;
    uint16_t span = 0x7fffu;
    uint16_t sid = 0;
    for (uint16_t tries = 0; tries < span; tries++) {
        uint16_t cand = (uint16_t)(base + (g_next_stream_id % span));
        g_next_stream_id = (uint16_t)((g_next_stream_id + 1u) % span);
        int clash = 0;
        for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
            if (g_streams[i].used && g_streams[i].stream_id == cand &&
                ((puid && g_streams[i].peer_uid == puid) || (dst_ip_host && g_streams[i].peer_vip == dst_ip_host))) {
                clash = 1;
                break;
            }
        }
        if (!clash) { sid = cand; break; }
    }
    if (!sid) {
        close(lfd);
        pthread_mutex_unlock(&g_ap_mu);
        return -1;
    }

    g_streams[slot] = (tcp_bridge_t){
        .used = 1, .stream_id = sid, .peer_uid = puid, .peer_vip = dst_ip_host,
        .src_port = 0, .dst_port = dst_port_host, .local_cli_port = 0,
        .listen_fd = lfd, .sock_fd = -1, .fd_refs = NULL, .tx_buf = nil,
        .read_src = nil, .write_src = nil, .accept_src = nil
    };

    dispatch_source_t asrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)lfd, 0, g_nw_q);
    if (!asrc) {
        g_streams[slot].used = 0;
        g_streams[slot].listen_fd = -1;
        pthread_mutex_unlock(&g_ap_mu);
        close(lfd);
        return -1;
    }
    g_streams[slot].accept_src = asrc;
    dispatch_source_set_cancel_handler(asrc, ^{
        close(lfd);
    });
    dispatch_source_set_event_handler(asrc, ^{
        dm_host_mutex_lock(&g_ap_mu);
        if (!g_streams[slot].used || g_streams[slot].stream_id != sid || g_streams[slot].listen_fd != lfd) {
            pthread_mutex_unlock(&g_ap_mu);
            return;
        }
        struct sockaddr_in csin;
        socklen_t csl = sizeof csin;
        int cfd = accept(lfd, (struct sockaddr *)&csin, &csl);
        if (cfd < 0) {
            pthread_mutex_unlock(&g_ap_mu);
            return;
        }
        int cfl = fcntl(cfd, F_GETFL, 0);
        if (cfl >= 0) fcntl(cfd, F_SETFL, cfl | O_NONBLOCK);
        fcntl(cfd, F_SETFD, FD_CLOEXEC);
        int cone = 1;
        (void)setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &cone, sizeof cone);
        (void)setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &cone, sizeof cone);

        // Cancel handler closes lfd safely after GCD releases it.
        dispatch_source_t old_asrc = g_streams[slot].accept_src;
        g_streams[slot].accept_src = nil;
        g_streams[slot].listen_fd = -1;
        if (old_asrc) dispatch_source_cancel(old_asrc);

        g_streams[slot].sock_fd = cfd;
        g_streams[slot].src_port = ntohs(csin.sin_port);

        nw_connection_t pconn = nil;
        for (int i = 0; i < NXP2_MAX_PEERS; i++) {
            if (g_peers[i].used && g_peers[i].conn &&
                ((puid && g_peers[i].uid == puid) || (dst_ip_host && g_peers[i].vip == dst_ip_host))) {
                pconn = g_peers[i].conn;
                if (!puid && g_peers[i].uid) g_streams[slot].peer_uid = g_peers[i].uid;
                break;
            }
        }
        uint32_t my_vip = g_my_vip;
        uint16_t sport = g_streams[slot].src_port;
        int attached = ap_attach_stream_reader_locked(slot);
        pthread_mutex_unlock(&g_ap_mu);

        if (attached && pconn) {
            nxp2_hdr_t h = {
                .magic = NXP2_MAGIC, .type = NXP2_PKT_TCP_OPEN, .flags = 0,
                .stream_id = sid, .src_vip = my_vip, .src_port = sport, .dst_port = dst_port_host, .payload_len = 0
            };
            ap_send_frame_on_conn(pconn, &h, NULL, 0);
        }
    });
    dispatch_resume(asrc);

    *out_local_proxy_port = proxy_port;
    pthread_mutex_unlock(&g_ap_mu);
    return 0;
}

void dm_apple_translate_loopback_udp(uint32_t *ip_host, uint16_t *port_host) {
    if (!ip_host || !port_host || *ip_host != 0x7f000001u) return;
    dm_host_mutex_lock(&g_ap_mu);
    for (int i = 0; i < NXP2_MAX_INJ; i++) {
        if (g_udp_inj[i].used && g_udp_inj[i].local_port == *port_host) {
            *ip_host = g_udp_inj[i].src_vip;
            *port_host = g_udp_inj[i].src_port;
            break;
        }
    }
    pthread_mutex_unlock(&g_ap_mu);
}

void dm_apple_translate_loopback_tcp(uint32_t *ip_host, uint16_t *port_host) {
    if (!ip_host || !port_host || *ip_host != 0x7f000001u) return;
    dm_host_mutex_lock(&g_ap_mu);
    for (int i = 0; i < NXP2_MAX_STREAMS; i++) {
        if (g_streams[i].used && g_streams[i].local_cli_port == *port_host) {
            *ip_host = g_streams[i].peer_vip;
            *port_host = g_streams[i].dst_port;
            break;
        }
    }
    pthread_mutex_unlock(&g_ap_mu);
}
