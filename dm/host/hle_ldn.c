// nn::ldn (Local Wireless multiplayer) over the ldn_mitm LAN/ZeroTier wire protocol (UDP + TCP port 11452).
// - When DM_NET_MODE=off (default), behaves identically to an offline console without radio (Initialize fails, GetState == 0).
// - When DM_NET_MODE=lan or zerotier, implements the Horizon nn::ldn state machine and pinned spacemeowx2/ldn_mitm framing
//   (0x11451400 12-byte header, zero-run RLE compression, TCP byte-stream reassembly, directed subnet broadcast + DM_LDN_PEERS hints),
//   interoperating across Mac Beam, iOS Beam, Ryujinx, and modded Switch consoles running ldn_mitm.
#include "hle_net.h"
#include <arpa/inet.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

void hle_bind_system_event(void *ev, int autoclear);
uint64_t hle_system_event_binding(void *ev);
int hle_signal_system_event_binding(uint64_t binding);
void dm_guest_sleep_ns(int64_t ns);
int dm_guest_cond_wait_ns(pthread_cond_t *c, pthread_mutex_t *m, int64_t ns);

// ---------- Pinned Horizon nn::ldn & ldn_mitm ABI Structures ----------
enum {
    LDN_SSID_MAX      = 32,
    LDN_ADV_MAX       = 384,
    LDN_USERNAME_MAX  = 32,
    LDN_NODE_MAX      = 8,
    LDN_STATION_MAX   = 7,
    LDN_PASS_MAX      = 64,
    LDN_SCAN_MAX      = 24,
    LDN_DEFAULT_PORT  = 11452,
    LDN_PACKET_BUF    = 2048,
    LDN_TCP_RX_CAP    = 4096,
};

#define LDN_MAGIC 0x11451400u
// Horizon LDN result codes (module 203 = 0xCB): Makeresult(203, desc) => (desc << 9) | 203
#define LDN_MAKERES(desc) ((((uint32_t)(desc)) << 9) | 203u)
#define LDN_RES_BAD_STATE  LDN_MAKERES(32)
#define LDN_RES_BAD_ARG    LDN_MAKERES(50)
#define LDN_RES_NODE_FULL  LDN_MAKERES(65)

enum {
    LDN_STATE_NONE               = 0,
    LDN_STATE_INITIALIZED        = 1,
    LDN_STATE_ACCESS_POINT       = 2,
    LDN_STATE_ACCESS_POINT_READY = 3,
    LDN_STATE_STATION            = 4,
    LDN_STATE_STATION_CONNECTED  = 5,
    LDN_STATE_ERROR              = 6,
};

enum {
    LDN_DISC_NONE                = 0,
    LDN_DISC_USER                = 1,
    LDN_DISC_SYSTEM              = 2,
    LDN_DISC_DESTROYED_USER      = 3,
    LDN_DISC_DESTROYED_SYSTEM    = 4,
    LDN_DISC_REJECTED            = 5,
    LDN_DISC_SIGNAL_LOST         = 6,
};

enum {
    LDN_CHG_NONE                 = 0,
    LDN_CHG_CONNECT              = 1,
    LDN_CHG_DISCONNECT           = 2,
    LDN_CHG_DISCONNECT_CONNECT   = 3,
};

enum {
    LDN_FILTER_LOCAL_COMM_ID     = 1u << 0,
    LDN_FILTER_SESSION_ID        = 1u << 1,
    LDN_FILTER_NETWORK_TYPE      = 1u << 2,
    LDN_FILTER_BSSID             = 1u << 3,
    LDN_FILTER_SSID              = 1u << 4,
    LDN_FILTER_SCENE_ID          = 1u << 5,
};

enum {
    LDN_ACCEPT_ALWAYS            = 0,
    LDN_ACCEPT_NEVER             = 1,
    LDN_ACCEPT_BLACKLIST         = 2,
    LDN_ACCEPT_WHITELIST         = 3,
};

enum {
    LDN_PKT_SCAN                 = 0,
    LDN_PKT_SCAN_RESP            = 1,
    LDN_PKT_CONNECT              = 2,
    LDN_PKT_SYNC_NETWORK         = 3,
};

typedef struct { uint8_t raw[6]; } ldn_mac_t;
typedef struct { uint8_t length; char raw[LDN_SSID_MAX + 1]; } ldn_ssid_t;
typedef struct {
    uint64_t local_communication_id;
    uint8_t _unk1[2];
    uint16_t scene_id;
    uint8_t _unk2[4];
} ldn_intent_id_t;
typedef struct { uint64_t high; uint64_t low; } ldn_session_id_t;
typedef struct {
    ldn_intent_id_t intent_id;
    ldn_session_id_t session_id;
} ldn_network_id_t;

typedef struct {
    ldn_mac_t bssid;
    ldn_ssid_t ssid;
    int16_t channel;
    int8_t link_level;
    uint8_t network_type;
    uint32_t _unk;
} ldn_common_net_info_t;

typedef struct {
    uint32_t ipv4_address;   // Host byte order (per libnx LdnIpv4Address & ldn_mitm)
    ldn_mac_t mac_address;
    int8_t node_id;
    int8_t is_connected;
    char user_name[LDN_USERNAME_MAX + 1];
    uint8_t platform;
    int16_t local_communication_version;
    uint8_t _unk2[16];
} ldn_node_info_t;

typedef struct {
    uint8_t unk_random[16];
    uint16_t security_mode;
    uint8_t station_accept_policy;
    uint8_t version;
    uint8_t _unk1[2];
    uint8_t node_count_max;
    uint8_t node_count;
    ldn_node_info_t nodes[LDN_NODE_MAX];
    uint16_t _unk2;
    uint16_t advertise_data_size;
    uint8_t advertise_data[LDN_ADV_MAX];
    uint8_t _unk3[140];
    uint64_t _unk4;
} ldn_ldn_net_info_t;

typedef struct {
    ldn_network_id_t network_id;
    ldn_common_net_info_t common;
    ldn_ldn_net_info_t ldn;
} ldn_network_info_t;

typedef struct {
    uint16_t security_mode;
    uint16_t passphrase_size;
    uint8_t passphrase[LDN_PASS_MAX];
} ldn_security_config_t;

typedef struct {
    char user_name[LDN_USERNAME_MAX + 1];
    uint8_t _unk[15];
} ldn_user_config_t;

typedef struct {
    ldn_intent_id_t intent_id;
    uint16_t channel;
    uint8_t node_count_max;
    uint8_t _unk1;
    uint16_t local_communication_version;
    uint8_t _unk2[10];
} ldn_network_config_t;

typedef struct {
    uint8_t unk_random[16];
    ldn_session_id_t session_id;
} ldn_security_parameter_t;

typedef struct {
    uint32_t ipv4_address;
    ldn_mac_t mac_address;
    uint8_t _unk[2];
} ldn_address_entry_t;

typedef struct {
    uint8_t state_change;
    uint8_t _unk[7];
} ldn_node_latest_update_t;

typedef struct {
    ldn_network_id_t network_id;
    uint32_t network_type;
    ldn_mac_t bssid;
    ldn_ssid_t ssid;
    uint8_t unk[16];
    uint32_t flag;
} ldn_scan_filter_t;

typedef struct {
    uint32_t magic;
    uint8_t type;
    uint8_t compressed;
    uint16_t length;
    uint16_t decompress_length;
    uint8_t reserved[2];
} ldn_pkt_hdr_t;

_Static_assert(sizeof(ldn_node_info_t) == 0x40, "NodeInfo layout must be 0x40 bytes");
_Static_assert(sizeof(ldn_common_net_info_t) == 0x30, "CommonNetworkInfo layout must be 0x30 bytes");
_Static_assert(sizeof(ldn_ldn_net_info_t) == 0x430, "LdnNetworkInfo layout must be 0x430 bytes");
_Static_assert(sizeof(ldn_network_info_t) == 0x480, "NetworkInfo layout must be 0x480 bytes");
_Static_assert(sizeof(ldn_security_config_t) == 0x44, "SecurityConfig layout must be 0x44 bytes");
_Static_assert(sizeof(ldn_user_config_t) == 0x30, "UserConfig layout must be 0x30 bytes");
_Static_assert(sizeof(ldn_network_config_t) == 0x20, "NetworkConfig layout must be 0x20 bytes");
_Static_assert(sizeof(ldn_security_parameter_t) == 0x20, "SecurityParameter layout must be 0x20 bytes");
_Static_assert(sizeof(ldn_address_entry_t) == 0x0C, "AddressEntry layout must be 0x0C bytes");
_Static_assert(sizeof(ldn_node_latest_update_t) == 0x08, "NodeLatestUpdate layout must be 0x08 bytes");
_Static_assert(sizeof(ldn_scan_filter_t) == 0x60, "ScanFilter layout must be 0x60 bytes");
_Static_assert(sizeof(ldn_pkt_hdr_t) == 12, "LANPacketHeader layout must be 12 bytes");

// ---------- Pinned ldn_mitm Zero-Run RLE Codec ----------
static int ldn_rle_compress(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size) {
    const uint8_t *in = input, *in_end = input + input_size;
    uint8_t *out = output, *out_end = output + *output_size;
    while (out < out_end && in < in_end) {
        uint8_t c = *in++;
        if (c == 0) {
            uint8_t count = 0;
            while (in < in_end && *in == 0 && count < 0xFF) { count++; in++; }
            *out++ = 0;
            if (out == out_end) return -1;
            *out++ = count;
        } else {
            *out++ = c;
        }
    }
    if (in != in_end) return -1;
    *output_size = (size_t)(out - output);
    return 0;
}

static int ldn_rle_decompress(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size) {
    const uint8_t *in = input, *in_end = input + input_size;
    uint8_t *out = output, *out_end = output + *output_size;
    while (in < in_end) {
        if (out >= out_end) return -1;
        uint8_t c = *in++;
        *out++ = c;
        if (c == 0) {
            if (in == in_end) return -1;
            uint8_t count = *in++;
            for (unsigned i = 0; i < count; i++) {
                if (out >= out_end) return -1;
                *out++ = 0;
            }
        }
    }
    *output_size = (size_t)(out - output);
    return 0;
}

static size_t ldn_encode_packet(uint8_t type, const void *payload, size_t size, uint8_t out_buf[LDN_PACKET_BUF]) {
    if (!payload) size = 0;
    if (sizeof(ldn_pkt_hdr_t) + size > LDN_PACKET_BUF) return 0;
    ldn_pkt_hdr_t hdr;
    memset(&hdr, 0, sizeof hdr);
    hdr.magic = LDN_MAGIC;
    hdr.type = type;
    if (size > 0) {
        uint8_t comp[LDN_PACKET_BUF];
        size_t comp_sz = size;
        if (ldn_rle_compress((const uint8_t *)payload, size, comp, &comp_sz) == 0 && comp_sz < size) {
            memcpy(out_buf + sizeof hdr, comp, comp_sz);
            hdr.compressed = 1;
            hdr.length = (uint16_t)comp_sz;
            hdr.decompress_length = (uint16_t)size;
        } else {
            memcpy(out_buf + sizeof hdr, payload, size);
            hdr.compressed = 0;
            hdr.length = (uint16_t)size;
            hdr.decompress_length = 0;
        }
    }
    memcpy(out_buf, &hdr, sizeof hdr);
    return sizeof hdr + hdr.length;
}

static int ldn_decode_body(const ldn_pkt_hdr_t *hdr, const uint8_t *raw_body, uint8_t out_body[LDN_PACKET_BUF], size_t *out_len) {
    if (hdr->magic != LDN_MAGIC) return -1;
    if (hdr->compressed) {
        size_t dlen = LDN_PACKET_BUF;
        if (ldn_rle_decompress(raw_body, hdr->length, out_body, &dlen) != 0) return -1;
        if (dlen != hdr->decompress_length) return -1;
        *out_len = dlen;
    } else {
        if (hdr->length > LDN_PACKET_BUF) return -1;
        if (hdr->length) memcpy(out_body, raw_body, hdr->length);
        *out_len = hdr->length;
    }
    return 0;
}

// ---------- LDN Instance State ----------
typedef struct {
    int status;   // 0 = disconnected, 1 = tcp accepted (awaiting Connect), 2 = connected
    dm_raw_sock sock;
    uint64_t gen;
    uint8_t rx_buf[LDN_TCP_RX_CAP];
    size_t rx_len;
} ldn_station_slot_t;

typedef struct {
    ldn_network_info_t info;
    uint32_t peer_ip;
    uint16_t peer_port;
} ldn_scan_hit_t;

typedef struct {
    uint32_t ip;
    uint16_t port;
} ldn_peer_hint_t;

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int initialized;
    int stop;
    uint16_t listen_port;
    int state;
    int disconnect_reason;
    uint8_t accept_policy;
    ldn_mac_t filter_macs[LDN_NODE_MAX];
    int filter_count;

    dm_raw_sock udp;
    dm_raw_sock tcp;   // Listening socket on AP; client socket to AP on Station
    uint64_t tcp_gen;
    uint64_t next_sock_gen;
    dm_raw_sock pending_close[24];
    int pending_close_n;
    uint8_t tcp_rx_buf[LDN_TCP_RX_CAP];
    size_t tcp_rx_len;

    ldn_station_slot_t stations[LDN_STATION_MAX];
    ldn_network_info_t net_info;
    uint8_t node_changes[LDN_NODE_MAX];
    uint8_t node_last_connected[LDN_NODE_MAX];

    ldn_scan_hit_t scan_hits[LDN_SCAN_MAX];
    int scan_count;

    ldn_peer_hint_t peer_hints[16];
    int peer_hint_count;

    uint64_t ev_binding;
    int meta_dirty;
    int meta_nodes;
    int meta_max;
    int has_worker;
    pthread_t worker;
} ldn_ctx_t;

static ldn_ctx_t g_ldn = {
    .mu = PTHREAD_MUTEX_INITIALIZER,
    .cv = PTHREAD_COND_INITIALIZER,
    .udp = { .handle = -1 },
    .tcp = { .handle = -1 },
};

static uint64_t ldn_default_comm_id(void) {
    const char *tid = getenv("DM_TITLE_ID");
#ifdef DM_GAME_ID
    if (!tid || !*tid) tid = DM_GAME_ID;
#endif
    if (tid && *tid) {
        char *end = NULL;
        unsigned long long v = strtoull(tid, &end, 16);
        if (end && end != tid && v != 0) return (uint64_t)v;
    }
    return 0x0100000000000000ull;
}

static uint64_t ldn_resolve_comm_id(uint64_t id) {
    return (id == UINT64_MAX || id == 0) ? ldn_default_comm_id() : id;
}

static void ldn_fill_random(void *dst, size_t n) {
    arc4random_buf(dst, n);
}

static void ldn_make_fake_mac(const ldn_ctx_t *c, uint32_t ip_host, ldn_mac_t *mac) {
    mac->raw[0] = 0x02;
    mac->raw[1] = (c->listen_port == LDN_DEFAULT_PORT) ? 0x00 : (uint8_t)((c->listen_port >> 8) ^ (c->listen_port & 0xff));
    uint32_t nbo = htonl(ip_host);
    memcpy(mac->raw + 2, &nbo, 4);
}

static void ldn_copy_username(char dst[LDN_USERNAME_MAX + 1], const ldn_user_config_t *uc) {
    const char *src = (uc && uc->user_name[0]) ? uc->user_name : getenv("DM_NICK");
    if (!src || !*src) src = "Player";
    size_t full = strnlen(src, LDN_USERNAME_MAX + 1);
    size_t n = full > LDN_USERNAME_MAX ? LDN_USERNAME_MAX : full;
    if (full > LDN_USERNAME_MAX) {
        while (n > 0 && ((unsigned char)src[n] & 0xC0u) == 0x80u) n--;
    }
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void ldn_parse_peer_hints_locked(ldn_ctx_t *c) {
    c->peer_hint_count = 0;
    const char *env = getenv("DM_LDN_PEERS");
    if (!env || !*env) return;
    char copy[512];
    snprintf(copy, sizeof copy, "%s", env);
    char *save = NULL;
    for (char *tok = strtok_r(copy, ",; ", &save); tok && c->peer_hint_count < 16; tok = strtok_r(NULL, ",; ", &save)) {
        uint16_t port = LDN_DEFAULT_PORT;
        char *colon = strchr(tok, ':');
        if (colon) {
            *colon = '\0';
            int p = atoi(colon + 1);
            if (p > 0 && p <= 65535) port = (uint16_t)p;
        }
        struct in_addr ia;
        if (inet_pton(AF_INET, tok, &ia) == 1) {
            uint32_t ip = ntohl(ia.s_addr);
            if (dm_net_ip_allowed(ip, 0, 1)) {
                c->peer_hints[c->peer_hint_count++] = (ldn_peer_hint_t){ .ip = ip, .port = port };
            }
        }
    }
}

static int ldn_mac_allowed_locked(const ldn_ctx_t *c, const ldn_mac_t *mac) {
    if (c->accept_policy == LDN_ACCEPT_ALWAYS) return 1;
    if (c->accept_policy == LDN_ACCEPT_NEVER) return 0;
    int listed = 0;
    for (int i = 0; i < c->filter_count; i++) {
        if (memcmp(c->filter_macs[i].raw, mac->raw, 6) == 0) { listed = 1; break; }
    }
    return c->accept_policy == LDN_ACCEPT_WHITELIST ? listed : !listed;
}

static int ldn_record_node_diffs_locked(ldn_ctx_t *c) {
    int changed = 0;
    for (int i = 0; i < LDN_NODE_MAX; i++) {
        uint8_t now = c->net_info.ldn.nodes[i].is_connected ? 1 : 0;
        if (now != c->node_last_connected[i]) {
            c->node_changes[i] |= now ? LDN_CHG_CONNECT : LDN_CHG_DISCONNECT;
            c->node_last_connected[i] = now;
            changed = 1;
        }
    }
    return changed;
}

static void ldn_reset_node_diffs_locked(ldn_ctx_t *c) {
    memset(c->node_changes, 0, sizeof c->node_changes);
    memset(c->node_last_connected, 0, sizeof c->node_last_connected);
}

static void ldn_defer_close_locked(ldn_ctx_t *c, dm_raw_sock *s) {
    if (!s || s->handle < 0) return;
    if (c->has_worker && c->pending_close_n < (int)(sizeof(c->pending_close) / sizeof(c->pending_close[0]))) {
        c->pending_close[c->pending_close_n++] = *s;
        s->backend = 0;
        s->handle = -1;
        pthread_cond_broadcast(&c->cv);
    } else {
        dm_raw_close(s);
    }
}

static void ldn_close_tcp_locked(ldn_ctx_t *c) {
    if (c->tcp.handle >= 0) {
        ldn_defer_close_locked(c, &c->tcp);
        c->tcp_gen = ++c->next_sock_gen;
    }
}

static void ldn_close_station_locked(ldn_ctx_t *c, int i) {
    if (c->stations[i].sock.handle >= 0) {
        ldn_defer_close_locked(c, &c->stations[i].sock);
        c->stations[i].gen = ++c->next_sock_gen;
    }
    c->stations[i].status = 0;
    c->stations[i].rx_len = 0;
}

static void ldn_drain_pending_closes(dm_raw_sock *batch, int n) {
    for (int i = 0; i < n; i++) dm_raw_close(&batch[i]);
}

static void ldn_sanitize_node_info(ldn_node_info_t *n) {
    if (!n) return;
    n->user_name[LDN_USERNAME_MAX] = '\0';
}

static void ldn_sanitize_network_info(ldn_network_info_t *info) {
    if (!info) return;
    if (info->common.ssid.length > LDN_SSID_MAX) info->common.ssid.length = LDN_SSID_MAX;
    info->common.ssid.raw[info->common.ssid.length] = '\0';
    if (info->ldn.node_count_max > LDN_NODE_MAX) info->ldn.node_count_max = LDN_NODE_MAX;
    if (info->ldn.node_count > LDN_NODE_MAX) info->ldn.node_count = LDN_NODE_MAX;
    if (info->ldn.advertise_data_size > LDN_ADV_MAX) info->ldn.advertise_data_size = LDN_ADV_MAX;
    for (int i = 0; i < LDN_NODE_MAX; i++) ldn_sanitize_node_info(&info->ldn.nodes[i]);
}

static void ldn_reset_stations_locked(ldn_ctx_t *c) {
    for (int i = 0; i < LDN_STATION_MAX; i++) {
        ldn_close_station_locked(c, i);
    }
}

static int ldn_ap_sync_nodes_locked(ldn_ctx_t *c) {
    uint8_t pkt[LDN_PACKET_BUF];
    for (int pass = 0; pass <= LDN_STATION_MAX; pass++) {
        int connected_stations = 0;
        for (int i = 0; i < LDN_STATION_MAX; i++) {
            ldn_node_info_t *n = &c->net_info.ldn.nodes[1 + i];
            n->node_id = (int8_t)(1 + i);
            if (c->stations[i].status == 2) {
                n->is_connected = 1;
                connected_stations++;
            } else {
                memset(n, 0, sizeof *n);
                n->node_id = (int8_t)(1 + i);
                n->is_connected = 0;
            }
        }
        c->net_info.ldn.node_count = (uint8_t)(1 + connected_stations);

        size_t pkt_len = ldn_encode_packet(LDN_PKT_SYNC_NETWORK, &c->net_info, sizeof c->net_info, pkt);
        int failed = 0;
        if (pkt_len > 0) {
            for (int i = 0; i < LDN_STATION_MAX; i++) {
                if (c->stations[i].status == 2) {
                    if (dm_raw_sendto(&c->stations[i].sock, pkt, pkt_len, 0, 0) < 0) {
                        ldn_close_station_locked(c, i);
                        failed = 1;
                    }
                }
            }
        }
        if (!failed) break;
    }
    if (dm_net_mode() == DM_NET_LAN && &dm_apple_set_room_meta && c->state == LDN_STATE_ACCESS_POINT_READY) {
        c->meta_dirty = 1;
        c->meta_nodes = (int)c->net_info.ldn.node_count;
        c->meta_max = (int)c->net_info.ldn.node_count_max;
    }
    pthread_cond_broadcast(&c->cv);
    return ldn_record_node_diffs_locked(c);
}

static void ldn_take_room_meta_locked(ldn_ctx_t *c, int *dirty, int *nodes, int *max_nodes) {
    *dirty = c->meta_dirty;
    *nodes = c->meta_nodes;
    *max_nodes = c->meta_max;
    c->meta_dirty = 0;
}

static void ldn_flush_room_meta_unlocked(int dirty, int nodes, int max_nodes) {
    if (dirty && dm_net_mode() == DM_NET_LAN && &dm_apple_set_room_meta) {
        dm_apple_set_room_meta(NULL, NULL, NULL, 1, nodes, max_nodes);
    }
}

static void ldn_fire_event_unlocked(uint64_t binding) {
    if (binding) (void)hle_signal_system_event_binding(binding);
}

static void ldn_handle_udp_locked(ldn_ctx_t *c) {
    uint8_t buf[LDN_PACKET_BUF];
    uint8_t body[LDN_PACKET_BUF];
    for (int iter = 0; iter < 16; iter++) {
        uint32_t src_ip = 0;
        uint16_t src_port = 0;
        long r = dm_raw_recvfrom(&c->udp, buf, sizeof buf, &src_ip, &src_port);
        if (r < 0) break;
        if (r < (long)sizeof(ldn_pkt_hdr_t)) continue;
        ldn_pkt_hdr_t hdr;
        memcpy(&hdr, buf, sizeof hdr);
        if ((size_t)r < sizeof hdr + hdr.length) continue;
        size_t body_len = 0;
        if (ldn_decode_body(&hdr, buf + sizeof hdr, body, &body_len) != 0) continue;

        if (hdr.type == LDN_PKT_SCAN) {
            if (c->state == LDN_STATE_ACCESS_POINT_READY && src_ip && src_port) {
                uint8_t resp[LDN_PACKET_BUF];
                size_t resp_len = ldn_encode_packet(LDN_PKT_SCAN_RESP, &c->net_info, sizeof c->net_info, resp);
                if (resp_len > 0) (void)dm_raw_sendto(&c->udp, resp, resp_len, src_ip, src_port);
            }
        } else if (hdr.type == LDN_PKT_SCAN_RESP && body_len == sizeof(ldn_network_info_t)) {
            ldn_network_info_t info;
            memcpy(&info, body, sizeof info);
            ldn_sanitize_network_info(&info);
            int idx = -1;
            for (int i = 0; i < c->scan_count; i++) {
                if (memcmp(c->scan_hits[i].info.common.bssid.raw, info.common.bssid.raw, 6) == 0) { idx = i; break; }
            }
            if (idx < 0 && c->scan_count < LDN_SCAN_MAX) idx = c->scan_count++;
            if (idx >= 0) {
                c->scan_hits[idx].info = info;
                c->scan_hits[idx].peer_ip = src_ip ? src_ip : info.ldn.nodes[0].ipv4_address;
                c->scan_hits[idx].peer_port = src_port ? src_port : LDN_DEFAULT_PORT;
                pthread_cond_broadcast(&c->cv);
            }
        }
    }
}

// Reassembles framed ldn_mitm packets across arbitrary TCP stream chunk boundaries.
static int ldn_drain_tcp_stream(dm_raw_sock *sock, uint8_t rx_buf[LDN_TCP_RX_CAP], size_t *rx_len,
                                int (*on_pkt)(ldn_ctx_t *c, int slot, uint8_t type, const uint8_t *body, size_t body_len, uint64_t *sig),
                                ldn_ctx_t *c, int slot, uint64_t *sig) {
    for (;;) {
        if (*rx_len >= LDN_TCP_RX_CAP) { *rx_len = 0; return -1; }
        long r = dm_raw_recvfrom(sock, rx_buf + *rx_len, LDN_TCP_RX_CAP - *rx_len, NULL, NULL);
        if (r == 0 || r == -1) return -1;   // EOF or fatal error
        if (r == -2) break;                 // EAGAIN (would block)
        *rx_len += (size_t)r;

        while (*rx_len >= sizeof(ldn_pkt_hdr_t)) {
            ldn_pkt_hdr_t hdr;
            memcpy(&hdr, rx_buf, sizeof hdr);
            if (hdr.magic != LDN_MAGIC) { *rx_len = 0; return -1; }
            size_t total = sizeof hdr + hdr.length;
            if (total > LDN_PACKET_BUF) { *rx_len = 0; return -1; }
            if (*rx_len < total) break;

            uint8_t body[LDN_PACKET_BUF];
            size_t body_len = 0;
            int dec_ok = ldn_decode_body(&hdr, rx_buf + sizeof hdr, body, &body_len);
            *rx_len -= total;
            if (*rx_len > 0) memmove(rx_buf, rx_buf + total, *rx_len);
            if (dec_ok != 0) return -1;
            if (on_pkt(c, slot, hdr.type, body, body_len, sig) != 0) return -1;
        }
    }
    return 0;
}

static int ldn_on_ap_station_pkt(ldn_ctx_t *c, int slot, uint8_t type, const uint8_t *body, size_t body_len, uint64_t *sig) {
    if (type != LDN_PKT_CONNECT || body_len != sizeof(ldn_node_info_t)) return -1;
    ldn_node_info_t node;
    memcpy(&node, body, sizeof node);
    ldn_sanitize_node_info(&node);
    if (!ldn_mac_allowed_locked(c, &node.mac_address)) return -1;
    // Enforce node_count_max
    int active = 1;
    for (int i = 0; i < LDN_STATION_MAX; i++) if (i != slot && c->stations[i].status == 2) active++;
    if (c->net_info.ldn.node_count_max > 0 && active >= c->net_info.ldn.node_count_max) return -1;

    node.node_id = (int8_t)(1 + slot);
    node.is_connected = 1;
    c->net_info.ldn.nodes[1 + slot] = node;
    c->stations[slot].status = 2;
    LOG("ldn: station node %d ('%s', ver %d) joined network %016llx",
        1 + slot, node.user_name, (int)node.local_communication_version,
        (unsigned long long)c->net_info.network_id.intent_id.local_communication_id);
    if (ldn_ap_sync_nodes_locked(c)) *sig = c->ev_binding;
    return 0;
}

static int ldn_on_station_tcp_pkt(ldn_ctx_t *c, int slot, uint8_t type, const uint8_t *body, size_t body_len, uint64_t *sig) {
    (void)slot;
    if (type != LDN_PKT_SYNC_NETWORK || body_len != sizeof(ldn_network_info_t)) return -1;
    memcpy(&c->net_info, body, sizeof c->net_info);
    ldn_sanitize_network_info(&c->net_info);
    int fire = 0;
    if (c->state == LDN_STATE_STATION) {
        c->state = LDN_STATE_STATION_CONNECTED;
        fire = 1;
    }
    if (ldn_record_node_diffs_locked(c)) fire = 1;
    pthread_cond_broadcast(&c->cv);
    if (fire) *sig = c->ev_binding;
    return 0;
}

static void *ldn_worker_main(void *arg) {
    ldn_ctx_t *c = (ldn_ctx_t *)arg;
    for (;;) {
        dm_raw_sock *socks[2 + LDN_STATION_MAX];
        int16_t ev[2 + LDN_STATION_MAX], rev[2 + LDN_STATION_MAX];
        uint64_t sig = 0;
        dm_raw_sock close_batch[24];
        int close_n = 0;

        dm_host_mutex_lock(&c->mu);
        if (c->pending_close_n > 0) {
            close_n = c->pending_close_n;
            memcpy(close_batch, c->pending_close, (size_t)close_n * sizeof(dm_raw_sock));
            c->pending_close_n = 0;
        }
        if (c->stop || !c->initialized) {
            pthread_mutex_unlock(&c->mu);
            if (close_n > 0) ldn_drain_pending_closes(close_batch, close_n);
            break;
        }
        // Park on c->cv (0 Hz idle) when LDN is initialized or in idle AP mode with no pending closes.
        if (close_n == 0 && (c->state == LDN_STATE_INITIALIZED || c->state == LDN_STATE_ACCESS_POINT)) {
            pthread_cond_wait(&c->cv, &c->mu);
            pthread_mutex_unlock(&c->mu);
            continue;
        }
        socks[0] = c->udp.handle >= 0 ? &c->udp : NULL;
        ev[0] = DM_POLLIN;
        socks[1] = c->tcp.handle >= 0 ? &c->tcp : NULL;
        ev[1] = DM_POLLIN;
        uint64_t snap_tcp_gen = c->tcp_gen;
        uint64_t snap_sta_gen[LDN_STATION_MAX];
        for (int i = 0; i < LDN_STATION_MAX; i++) {
            socks[2 + i] = (c->stations[i].status != 0 && c->stations[i].sock.handle >= 0) ? &c->stations[i].sock : NULL;
            snap_sta_gen[i] = c->stations[i].gen;
            ev[2 + i] = DM_POLLIN;
        }
        // Snapshot copies for lock-free poll wait; other threads defer closes into c->pending_close[].
        dm_raw_sock snap[2 + LDN_STATION_MAX];
        dm_raw_sock *snap_ptrs[2 + LDN_STATION_MAX];
        for (int i = 0; i < 2 + LDN_STATION_MAX; i++) {
            if (socks[i]) { snap[i] = *socks[i]; snap_ptrs[i] = &snap[i]; }
            else snap_ptrs[i] = NULL;
        }
        pthread_mutex_unlock(&c->mu);

        if (close_n > 0) {
            ldn_drain_pending_closes(close_batch, close_n);
            continue;
        }

        int pr = dm_raw_poll(snap_ptrs, ev, rev, 2 + LDN_STATION_MAX, 20);
        if (pr <= 0) continue;

        dm_host_mutex_lock(&c->mu);
        if (c->stop || !c->initialized) {
            pthread_mutex_unlock(&c->mu);
            break;
        }
        if (rev[0] & DM_POLLIN) {
            ldn_handle_udp_locked(c);
        }
        if (snap_ptrs[1] && c->tcp.handle == snap[1].handle && c->tcp_gen == snap_tcp_gen &&
            (rev[1] & (DM_POLLIN | DM_POLLHUP | DM_POLLERR))) {
            if (c->state == LDN_STATE_ACCESS_POINT_READY) {
                dm_raw_sock cli;
                uint32_t pip = 0; uint16_t pport = 0;
                while (dm_raw_accept(&c->tcp, &cli, &pip, &pport) == 0) {
                    int placed = 0;
                    for (int i = 0; i < LDN_STATION_MAX; i++) {
                        if (c->stations[i].status == 0) {
                            c->stations[i].sock = cli;
                            c->stations[i].gen = ++c->next_sock_gen;
                            c->stations[i].status = 1;
                            c->stations[i].rx_len = 0;
                            placed = 1;
                            break;
                        }
                    }
                    if (!placed) dm_raw_close(&cli);
                }
            } else if (c->state == LDN_STATE_STATION || c->state == LDN_STATE_STATION_CONNECTED) {
                // Always drain buffered TCP frames BEFORE acting on DM_POLLHUP so trailing SyncNetwork frames are never dropped.
                int drain_rc = 0;
                if (rev[1] & (DM_POLLIN | DM_POLLHUP)) {
                    drain_rc = ldn_drain_tcp_stream(&c->tcp, c->tcp_rx_buf, &c->tcp_rx_len,
                                                    ldn_on_station_tcp_pkt, c, -1, &sig);
                }
                if (drain_rc < 0 || (rev[1] & (DM_POLLERR | DM_POLLHUP))) {
                    ldn_close_tcp_locked(c);
                    c->tcp_rx_len = 0;
                    if (c->state == LDN_STATE_STATION_CONNECTED) {
                        c->disconnect_reason = LDN_DISC_DESTROYED_SYSTEM;
                        c->state = LDN_STATE_STATION;
                        sig = c->ev_binding;
                        pthread_cond_broadcast(&c->cv);
                    }
                }
            }
        }
        for (int i = 0; i < LDN_STATION_MAX; i++) {
            if (snap_ptrs[2 + i] && c->stations[i].status != 0 &&
                c->stations[i].sock.handle == snap[2 + i].handle && c->stations[i].gen == snap_sta_gen[i] &&
                (rev[2 + i] & (DM_POLLIN | DM_POLLHUP | DM_POLLERR))) {
                // Always drain buffered TCP frames BEFORE acting on DM_POLLHUP so trailing Connect frames are never dropped.
                int drain_rc = 0;
                if (rev[2 + i] & (DM_POLLIN | DM_POLLHUP)) {
                    drain_rc = ldn_drain_tcp_stream(&c->stations[i].sock, c->stations[i].rx_buf, &c->stations[i].rx_len,
                                                    ldn_on_ap_station_pkt, c, i, &sig);
                }
                if (drain_rc < 0 || (rev[2 + i] & (DM_POLLERR | DM_POLLHUP))) {
                    int was_conn = (c->stations[i].status == 2);
                    ldn_close_station_locked(c, i);
                    if (was_conn && ldn_ap_sync_nodes_locked(c)) sig = c->ev_binding;
                }
            }
        }
        int meta_dirty = 0, meta_nodes = 0, meta_max = 0;
        ldn_take_room_meta_locked(c, &meta_dirty, &meta_nodes, &meta_max);
        if (c->pending_close_n > 0) {
            close_n = c->pending_close_n;
            memcpy(close_batch, c->pending_close, (size_t)close_n * sizeof(dm_raw_sock));
            c->pending_close_n = 0;
        }
        pthread_mutex_unlock(&c->mu);

        if (close_n > 0) ldn_drain_pending_closes(close_batch, close_n);
        ldn_flush_room_meta_unlocked(meta_dirty, meta_nodes, meta_max);
        if (sig) ldn_fire_event_unlocked(sig);
    }
    return NULL;
}

// ---------- Core LDN Operations (parameterized on ldn_ctx_t for dual-instance loopback tests) ----------
static Result ldn_ctx_init(ldn_ctx_t *c, uint16_t port_override) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    uint32_t ip = 0;
    if (dm_net_primary_ip4(&ip, NULL, NULL) != 0 || !ip) {
        if (dm_net_mode() == DM_NET_ZT) {
            for (int i = 0; i < 40; i++) {
                dm_guest_sleep_ns(50000000);
                if (dm_net_primary_ip4(&ip, NULL, NULL) == 0 && ip) break;
            }
        }
        if (!ip) {
            LOG("[RED] ldn: Initialize failed — no LAN or ZeroTier IPv4 address available");
            return RES_FAIL;
        }
    }

    dm_host_mutex_lock(&c->mu);
    if (c->initialized) {
        pthread_mutex_unlock(&c->mu);
        return RES_OK;
    }
    uint16_t port = port_override;
    if (!port) {
        const char *pe = getenv("DM_LDN_PORT");
        int pv = pe ? atoi(pe) : 0;
        port = (pv > 0 && pv <= 65535) ? (uint16_t)pv : LDN_DEFAULT_PORT;
    }
    c->listen_port = port;
    c->disconnect_reason = LDN_DISC_NONE;
    c->accept_policy = LDN_ACCEPT_ALWAYS;
    c->filter_count = 0;
    c->scan_count = 0;
    c->tcp_rx_len = 0;
    ldn_parse_peer_hints_locked(c);

    if (dm_raw_open(&c->udp, 2) != 0) {
        pthread_mutex_unlock(&c->mu);
        return RES_FAIL;
    }
    (void)dm_raw_set_opts(&c->udp, 1, 1, 0);
    if (dm_raw_bind(&c->udp, 0, c->listen_port) != 0) {
        dm_raw_close(&c->udp);
        pthread_mutex_unlock(&c->mu);
        LOG("[RED] ldn: failed to bind UDP discovery port %u", c->listen_port);
        return RES_FAIL;
    }

    c->stop = 0;
    c->state = LDN_STATE_INITIALIZED;
    c->initialized = 1;
    if (pthread_create(&c->worker, NULL, ldn_worker_main, c) != 0) {
        dm_raw_close(&c->udp);
        c->initialized = 0;
        c->state = LDN_STATE_NONE;
        pthread_mutex_unlock(&c->mu);
        return RES_FAIL;
    }
    c->has_worker = 1;
    uint64_t sig = c->ev_binding;
    pthread_mutex_unlock(&c->mu);
    LOG("ldn: initialized on port %u (IP %u.%u.%u.%u)", c->listen_port,
        (ip >> 24) & 0xff, (ip >> 16) & 0xff, (ip >> 8) & 0xff, ip & 0xff);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static void ldn_ctx_finalize(ldn_ctx_t *c) {
    pthread_t thr = 0;
    int join = 0;
    dm_host_mutex_lock(&c->mu);
    if (!c->initialized) {
        pthread_mutex_unlock(&c->mu);
        return;
    }
    c->stop = 1;
    pthread_cond_broadcast(&c->cv);
    if (c->has_worker) {
        thr = c->worker;
        c->has_worker = 0;
        join = 1;
    }
    pthread_mutex_unlock(&c->mu);
    if (join) dm_host_thread_join(thr, NULL);

    dm_host_mutex_lock(&c->mu);
    dm_raw_sock close_batch[24];
    int close_n = c->pending_close_n;
    if (close_n > 0) memcpy(close_batch, c->pending_close, (size_t)close_n * sizeof(dm_raw_sock));
    c->pending_close_n = 0;
    dm_raw_close(&c->udp);
    dm_raw_close(&c->tcp);
    ldn_reset_stations_locked(c);
    c->tcp_rx_len = 0;
    c->initialized = 0;
    c->state = LDN_STATE_NONE;
    pthread_cond_broadcast(&c->cv);
    pthread_mutex_unlock(&c->mu);
    if (close_n > 0) ldn_drain_pending_closes(close_batch, close_n);
}

static Result ldn_ctx_open_ap(ldn_ctx_t *c) {
    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (!c->initialized || c->state == LDN_STATE_NONE) { pthread_mutex_unlock(&c->mu); return LDN_RES_BAD_STATE; }
    ldn_close_tcp_locked(c);
    ldn_reset_stations_locked(c);
    c->disconnect_reason = LDN_DISC_NONE;
    c->state = LDN_STATE_ACCESS_POINT;
    pthread_cond_broadcast(&c->cv);
    sig = c->ev_binding;
    pthread_mutex_unlock(&c->mu);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static Result ldn_ctx_close_ap(ldn_ctx_t *c) {
    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (!c->initialized || (c->state != LDN_STATE_ACCESS_POINT && c->state != LDN_STATE_ACCESS_POINT_READY)) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    ldn_close_tcp_locked(c);
    ldn_reset_stations_locked(c);
    c->state = LDN_STATE_INITIALIZED;
    pthread_cond_broadcast(&c->cv);
    sig = c->ev_binding;
    pthread_mutex_unlock(&c->mu);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static Result ldn_ctx_open_station(ldn_ctx_t *c) {
    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (!c->initialized || c->state == LDN_STATE_NONE) { pthread_mutex_unlock(&c->mu); return LDN_RES_BAD_STATE; }
    ldn_close_tcp_locked(c);
    ldn_reset_stations_locked(c);
    c->tcp_rx_len = 0;
    c->disconnect_reason = LDN_DISC_NONE;
    c->state = LDN_STATE_STATION;
    pthread_cond_broadcast(&c->cv);
    sig = c->ev_binding;
    pthread_mutex_unlock(&c->mu);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static Result ldn_ctx_close_station(ldn_ctx_t *c) {
    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (!c->initialized || (c->state != LDN_STATE_STATION && c->state != LDN_STATE_STATION_CONNECTED)) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    ldn_close_tcp_locked(c);
    c->tcp_rx_len = 0;
    c->state = LDN_STATE_INITIALIZED;
    pthread_cond_broadcast(&c->cv);
    sig = c->ev_binding;
    pthread_mutex_unlock(&c->mu);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static Result ldn_ctx_create_network(ldn_ctx_t *c, const ldn_network_config_t *ncfg, const ldn_security_config_t *scfg,
                                     const ldn_security_parameter_t *sparam, const ldn_user_config_t *ucfg) {
    if (!ncfg || !ucfg) return LDN_RES_BAD_ARG;
    uint32_t ip = 0;
    if (dm_net_primary_ip4(&ip, NULL, NULL) != 0 || !ip) return RES_FAIL;

    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_ACCESS_POINT) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    ldn_close_tcp_locked(c);
    if (dm_raw_open(&c->tcp, 1) != 0) {
        pthread_mutex_unlock(&c->mu);
        return RES_FAIL;
    }
    c->tcp_gen = ++c->next_sock_gen;
    (void)dm_raw_set_opts(&c->tcp, 1, 0, 1);
    if (dm_raw_bind(&c->tcp, 0, c->listen_port) != 0 || dm_raw_listen(&c->tcp, 8) != 0) {
        ldn_close_tcp_locked(c);
        pthread_mutex_unlock(&c->mu);
        LOG("[RED] ldn: failed to bind/listen TCP room port %u", c->listen_port);
        return RES_FAIL;
    }

    memset(&c->net_info, 0, sizeof c->net_info);
    c->net_info.network_id.intent_id = ncfg->intent_id;
    c->net_info.network_id.intent_id.local_communication_id = ldn_resolve_comm_id(ncfg->intent_id.local_communication_id);
    if (sparam) {
        c->net_info.network_id.session_id = sparam->session_id;
        memcpy(c->net_info.ldn.unk_random, sparam->unk_random, 16);
    } else {
        ldn_fill_random(&c->net_info.network_id.session_id, sizeof c->net_info.network_id.session_id);
        ldn_fill_random(c->net_info.ldn.unk_random, 16);
    }

    ldn_make_fake_mac(c, ip, &c->net_info.common.bssid);
    static const char k_fake_ssid[33] = "NX18LDN0123456789ABCDEF012345678";
    c->net_info.common.ssid.length = 32;
    memcpy(c->net_info.common.ssid.raw, k_fake_ssid, 33);
    c->net_info.common.channel = ncfg->channel ? (int16_t)ncfg->channel : 6;
    c->net_info.common.link_level = 3;
    c->net_info.common.network_type = 2;

    c->net_info.ldn.node_count_max = (ncfg->node_count_max >= 1 && ncfg->node_count_max <= LDN_NODE_MAX) ? ncfg->node_count_max : LDN_NODE_MAX;
    c->net_info.ldn.security_mode = scfg ? scfg->security_mode : 1;
    c->net_info.ldn.station_accept_policy = c->accept_policy;

    for (int i = 0; i < LDN_NODE_MAX; i++) {
        c->net_info.ldn.nodes[i].node_id = (int8_t)i;
        c->net_info.ldn.nodes[i].is_connected = 0;
    }
    ldn_node_info_t *n0 = &c->net_info.ldn.nodes[0];
    n0->ipv4_address = ip;
    n0->mac_address = c->net_info.common.bssid;
    n0->node_id = 0;
    n0->is_connected = 1;
    ldn_copy_username(n0->user_name, ucfg);
    n0->local_communication_version = (int16_t)ncfg->local_communication_version;
    c->net_info.ldn.node_count = 1;

    ldn_reset_stations_locked(c);
    ldn_reset_node_diffs_locked(c);
    (void)ldn_record_node_diffs_locked(c);
    c->state = LDN_STATE_ACCESS_POINT_READY;
    pthread_cond_broadcast(&c->cv);
    uint16_t pub_port = c->listen_port;
    char host_name[LDN_USERNAME_MAX + 1];
    snprintf(host_name, sizeof host_name, "%s", n0->user_name);
    int max_nodes = (int)c->net_info.ldn.node_count_max;
    sig = c->ev_binding;
    pthread_mutex_unlock(&c->mu);
    if (dm_net_mode() == DM_NET_LAN) {
        if (&dm_apple_set_ldn_port) dm_apple_set_ldn_port(pub_port);
        if (&dm_apple_set_room_meta) dm_apple_set_room_meta(NULL, host_name[0] ? host_name : NULL, NULL, 1, 1, max_nodes);
    }

    LOG("ldn: created room (commId=%016llx, ver=%d, maxNodes=%u, port=%u)",
        (unsigned long long)c->net_info.network_id.intent_id.local_communication_id,
        (int)ncfg->local_communication_version, (unsigned)c->net_info.ldn.node_count_max, c->listen_port);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static Result ldn_ctx_destroy_network(ldn_ctx_t *c) {
    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_ACCESS_POINT_READY) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    ldn_close_tcp_locked(c);
    ldn_reset_stations_locked(c);
    c->disconnect_reason = LDN_DISC_DESTROYED_USER;
    c->state = LDN_STATE_ACCESS_POINT;
    sig = c->ev_binding;
    pthread_mutex_unlock(&c->mu);
    if (dm_net_mode() == DM_NET_LAN && &dm_apple_set_room_meta) dm_apple_set_room_meta(NULL, NULL, NULL, 0, 0, 0);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static void ldn_send_scan_probes_locked(ldn_ctx_t *c) {
    uint8_t pkt[LDN_PACKET_BUF];
    size_t pkt_len = ldn_encode_packet(LDN_PKT_SCAN, NULL, 0, pkt);
    if (!pkt_len || c->udp.handle < 0) return;

    uint32_t ip = 0, mask = 0;
    if (dm_net_primary_ip4(&ip, &mask, NULL) == 0 && ip) {
        if ((ip >> 24) == 127) {
            (void)dm_raw_sendto(&c->udp, pkt, pkt_len, 0x7f000001u, LDN_DEFAULT_PORT);
        } else {
            uint32_t sub_bcast = (mask && mask != 0xffffffffu) ? ((ip & mask) | ~mask) : 0xffffffffu;
            (void)dm_raw_sendto(&c->udp, pkt, pkt_len, sub_bcast, LDN_DEFAULT_PORT);
            if (dm_net_mode() == DM_NET_LAN && sub_bcast != 0xffffffffu) {
                (void)dm_raw_sendto(&c->udp, pkt, pkt_len, 0xffffffffu, LDN_DEFAULT_PORT);
            }
        }
    }
    ldn_parse_peer_hints_locked(c);
    for (int i = 0; i < c->peer_hint_count; i++) {
        (void)dm_raw_sendto(&c->udp, pkt, pkt_len, c->peer_hints[i].ip, c->peer_hints[i].port);
    }
    if (dm_net_mode() == DM_NET_LAN && &dm_apple_discovered_peers) {
        uint32_t ap_ips[16];
        uint16_t ap_ports[16];
        size_t np = dm_apple_discovered_peers(ap_ips, ap_ports, 16);
        for (size_t i = 0; i < np; i++) {
            (void)dm_raw_sendto(&c->udp, pkt, pkt_len, ap_ips[i], ap_ports[i] ? ap_ports[i] : LDN_DEFAULT_PORT);
        }
    }
}

static int ldn_filter_matches(const ldn_scan_filter_t *f, const ldn_network_info_t *info) {
    if (!f) return 1;
    if (f->flag & LDN_FILTER_LOCAL_COMM_ID) {
        uint64_t want = ldn_resolve_comm_id(f->network_id.intent_id.local_communication_id);
        if (want != info->network_id.intent_id.local_communication_id) return 0;
    }
    if (f->flag & LDN_FILTER_SESSION_ID) {
        if (f->network_id.session_id.high != info->network_id.session_id.high ||
            f->network_id.session_id.low != info->network_id.session_id.low) return 0;
    }
    if (f->flag & LDN_FILTER_NETWORK_TYPE) {
        if (f->network_type != info->common.network_type) return 0;
    }
    if (f->flag & LDN_FILTER_BSSID) {
        if (memcmp(f->bssid.raw, info->common.bssid.raw, 6) != 0) return 0;
    }
    if (f->flag & LDN_FILTER_SSID) {
        uint8_t flen = f->ssid.length > LDN_SSID_MAX ? LDN_SSID_MAX : f->ssid.length;
        uint8_t ilen = info->common.ssid.length > LDN_SSID_MAX ? LDN_SSID_MAX : info->common.ssid.length;
        if (flen != ilen || memcmp(f->ssid.raw, info->common.ssid.raw, flen) != 0) return 0;
    }
    if (f->flag & LDN_FILTER_SCENE_ID) {
        if (f->network_id.intent_id.scene_id != info->network_id.intent_id.scene_id) return 0;
    }
    return 1;
}

static Result ldn_ctx_scan(ldn_ctx_t *c, ldn_network_info_t *out, int *out_count, int max_count, const ldn_scan_filter_t *filter) {
    if (out_count) *out_count = 0;
    if (!out || !out_count || max_count <= 0) return LDN_RES_BAD_ARG;
    if (max_count > LDN_SCAN_MAX) max_count = LDN_SCAN_MAX;

    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_STATION && c->state != LDN_STATE_STATION_CONNECTED && c->state != LDN_STATE_ACCESS_POINT_READY) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    c->scan_count = 0;
    ldn_send_scan_probes_locked(c);
    pthread_mutex_unlock(&c->mu);

    const char *ms_env = getenv("DM_LDN_SCAN_MS");
    int wait_ms = ms_env ? atoi(ms_env) : (dm_net_mode() == DM_NET_ZT ? 450 : 250);
    if (wait_ms < 20) wait_ms = 20;
    if (wait_ms > 2000) wait_ms = 2000;

    dm_guest_sleep_ns((int64_t)(wait_ms / 2) * 1000000);
    dm_host_mutex_lock(&c->mu);
    if (c->initialized) ldn_send_scan_probes_locked(c);
    pthread_mutex_unlock(&c->mu);
    dm_guest_sleep_ns((int64_t)(wait_ms - wait_ms / 2) * 1000000);

    dm_host_mutex_lock(&c->mu);
    int n = 0;
    for (int i = 0; i < c->scan_count && n < max_count; i++) {
        if (ldn_filter_matches(filter, &c->scan_hits[i].info)) {
            out[n++] = c->scan_hits[i].info;
        }
    }
    pthread_mutex_unlock(&c->mu);
    *out_count = n;
    return RES_OK;
}

static Result ldn_ctx_connect(ldn_ctx_t *c, const ldn_network_info_t *target, const ldn_user_config_t *ucfg, int local_comm_ver) {
    if (!target || !ucfg || target->ldn.node_count == 0) return LDN_RES_BAD_ARG;
    uint32_t my_ip = 0;
    if (dm_net_primary_ip4(&my_ip, NULL, NULL) != 0 || !my_ip) return RES_FAIL;

    uint32_t host_ip = target->ldn.nodes[0].ipv4_address;
    uint16_t host_port = LDN_DEFAULT_PORT;

    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_STATION) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    for (int i = 0; i < c->scan_count; i++) {
        if (memcmp(c->scan_hits[i].info.common.bssid.raw, target->common.bssid.raw, 6) == 0) {
            if (c->scan_hits[i].peer_ip) host_ip = c->scan_hits[i].peer_ip;
            if (c->scan_hits[i].peer_port) host_port = c->scan_hits[i].peer_port;
            break;
        }
    }
    ldn_close_tcp_locked(c);
    c->tcp_rx_len = 0;
    pthread_mutex_unlock(&c->mu);

    dm_raw_sock tcp_sock;
    if (dm_raw_open(&tcp_sock, 1) != 0) return RES_FAIL;
    (void)dm_raw_set_opts(&tcp_sock, 1, 0, 1);
    if (dm_raw_connect(&tcp_sock, host_ip, host_port, 2500) != 0) {
        dm_raw_close(&tcp_sock);
        LOG("[RED] ldn: TCP connect to host %u.%u.%u.%u:%u failed",
            (host_ip >> 24) & 0xff, (host_ip >> 16) & 0xff, (host_ip >> 8) & 0xff, host_ip & 0xff, host_port);
        return RES_FAIL;
    }

    ldn_node_info_t my_node;
    memset(&my_node, 0, sizeof my_node);
    my_node.ipv4_address = my_ip;
    ldn_make_fake_mac(c, my_ip, &my_node.mac_address);
    my_node.is_connected = 1;
    ldn_copy_username(my_node.user_name, ucfg);
    my_node.local_communication_version = (int16_t)local_comm_ver;

    uint8_t pkt[LDN_PACKET_BUF];
    size_t pkt_len = ldn_encode_packet(LDN_PKT_CONNECT, &my_node, sizeof my_node, pkt);
    if (!pkt_len || dm_raw_sendto(&tcp_sock, pkt, pkt_len, 0, 0) < 0) {
        dm_raw_close(&tcp_sock);
        return RES_FAIL;
    }

    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_STATION) {
        pthread_mutex_unlock(&c->mu);
        dm_raw_close(&tcp_sock);
        return LDN_RES_BAD_STATE;
    }
    c->tcp = tcp_sock;
    c->tcp_gen = ++c->next_sock_gen;
    c->tcp_rx_len = 0;
    ldn_reset_node_diffs_locked(c);

    // Wait up to 2.0s for initial SyncNetwork from AP (wakes immediately on arrival; monotonic deadline avoids spin on pause).
    uint64_t deadline = guest_ns() + UINT64_C(2000000000);
    while (c->state == LDN_STATE_STATION && c->tcp.handle >= 0) {
        uint64_t now = guest_ns();
        if (now >= deadline) break;
        int64_t step = (int64_t)(deadline - now);
        if (step > 25000000) step = 25000000;
        if (dm_guest_cond_wait_ns(&c->cv, &c->mu, step)) break;
    }
    int ok = (c->state == LDN_STATE_STATION_CONNECTED);
    int cur_nodes = ok ? (int)c->net_info.ldn.node_count : 0;
    int max_nodes = ok ? (int)c->net_info.ldn.node_count_max : 0;
    if (!ok) {
        ldn_close_tcp_locked(c);
        c->disconnect_reason = LDN_DISC_REJECTED;
    }
    pthread_mutex_unlock(&c->mu);
    if (ok && dm_net_mode() == DM_NET_LAN && &dm_apple_set_room_meta) {
        dm_apple_set_room_meta(NULL, NULL, NULL, 0, cur_nodes, max_nodes);
    }

    if (ok) {
        LOG("ldn: connected to room %016llx at %u.%u.%u.%u:%u (ver %d)",
            (unsigned long long)target->network_id.intent_id.local_communication_id,
            (host_ip >> 24) & 0xff, (host_ip >> 16) & 0xff, (host_ip >> 8) & 0xff, host_ip & 0xff,
            host_port, local_comm_ver);
    }
    return ok ? RES_OK : RES_FAIL;
}

static Result ldn_ctx_disconnect(ldn_ctx_t *c) {
    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_STATION_CONNECTED && c->state != LDN_STATE_STATION) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    int was_conn = (c->state == LDN_STATE_STATION_CONNECTED);
    ldn_close_tcp_locked(c);
    c->tcp_rx_len = 0;
    c->state = LDN_STATE_STATION;
    if (was_conn) {
        c->disconnect_reason = LDN_DISC_USER;
        sig = c->ev_binding;
    }
    pthread_mutex_unlock(&c->mu);
    if (dm_net_mode() == DM_NET_LAN && &dm_apple_set_room_meta) dm_apple_set_room_meta(NULL, NULL, NULL, 0, 0, 0);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static Result ldn_ctx_set_advertise(ldn_ctx_t *c, const void *data, uint64_t size) {
    if (size > LDN_ADV_MAX) return LDN_RES_BAD_ARG;
    uint64_t sig = 0;
    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_ACCESS_POINT && c->state != LDN_STATE_ACCESS_POINT_READY) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    if (size > 0 && data) memcpy(c->net_info.ldn.advertise_data, data, (size_t)size);
    if (size < LDN_ADV_MAX) memset(c->net_info.ldn.advertise_data + size, 0, LDN_ADV_MAX - (size_t)size);
    c->net_info.ldn.advertise_data_size = (uint16_t)size;
    int meta_dirty = 0, meta_nodes = 0, meta_max = 0;
    if (c->state == LDN_STATE_ACCESS_POINT_READY && ldn_ap_sync_nodes_locked(c)) sig = c->ev_binding;
    ldn_take_room_meta_locked(c, &meta_dirty, &meta_nodes, &meta_max);
    pthread_mutex_unlock(&c->mu);
    ldn_flush_room_meta_unlocked(meta_dirty, meta_nodes, meta_max);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}

static Result ldn_ctx_get_network_info(ldn_ctx_t *c, ldn_network_info_t *out, ldn_node_latest_update_t *updates, int update_count) {
    if (!out) return LDN_RES_BAD_ARG;
    if (updates && (update_count < 0 || update_count > LDN_NODE_MAX)) return LDN_RES_BAD_ARG;
    dm_host_mutex_lock(&c->mu);
    if (c->state != LDN_STATE_ACCESS_POINT_READY && c->state != LDN_STATE_STATION_CONNECTED) {
        pthread_mutex_unlock(&c->mu);
        return LDN_RES_BAD_STATE;
    }
    *out = c->net_info;
    if (updates) {
        for (int i = 0; i < update_count; i++) {
            memset(&updates[i], 0, sizeof updates[i]);
            updates[i].state_change = c->node_changes[i];
            c->node_changes[i] = LDN_CHG_NONE;
        }
    }
    pthread_mutex_unlock(&c->mu);
    return RES_OK;
}

// iOS background/suspend lifecycle boundary: cleanly tear down active TCP room session and notify guest
void dm_ldn_on_focus(int focus_state) {
    if (focus_state != 3) return;
    uint64_t sig = 0;
    dm_host_mutex_lock(&g_ldn.mu);
    if (g_ldn.initialized) {
        if (g_ldn.state == LDN_STATE_STATION_CONNECTED || (g_ldn.state == LDN_STATE_STATION && g_ldn.tcp.handle >= 0)) {
            int was_conn = (g_ldn.state == LDN_STATE_STATION_CONNECTED);
            ldn_close_tcp_locked(&g_ldn);
            g_ldn.tcp_rx_len = 0;
            g_ldn.disconnect_reason = LDN_DISC_SYSTEM;
            g_ldn.state = LDN_STATE_STATION;
            if (was_conn) sig = g_ldn.ev_binding;
            LOG("ldn: background suspend — disconnected station session cleanly");
        } else if (g_ldn.state == LDN_STATE_ACCESS_POINT_READY) {
            ldn_close_tcp_locked(&g_ldn);
            ldn_reset_stations_locked(&g_ldn);
            g_ldn.disconnect_reason = LDN_DISC_DESTROYED_SYSTEM;
            g_ldn.state = LDN_STATE_ACCESS_POINT;
            sig = g_ldn.ev_binding;
            LOG("ldn: background suspend — tore down access point session cleanly");
        }
        pthread_cond_broadcast(&g_ldn.cv);
    }
    pthread_mutex_unlock(&g_ldn.mu);
    ldn_fire_event_unlocked(sig);
}

int dm_ldn_status_snapshot(int *out_state, int *out_peer_count, char *out_room, size_t room_cap) {
    dm_host_mutex_lock(&g_ldn.mu);
    if (!g_ldn.initialized) {
        pthread_mutex_unlock(&g_ldn.mu);
        if (out_state) *out_state = LDN_STATE_NONE;
        if (out_peer_count) *out_peer_count = 0;
        if (out_room && room_cap) out_room[0] = '\0';
        return 0;
    }
    int st = g_ldn.state;
    int nodes = (st == LDN_STATE_ACCESS_POINT_READY || st == LDN_STATE_STATION_CONNECTED) ? (int)g_ldn.net_info.ldn.node_count : 0;
    int peers = nodes > 1 ? (nodes - 1) : 0;
    if (out_state) *out_state = st;
    if (out_peer_count) *out_peer_count = peers;
    if (out_room && room_cap) {
        const char *name = g_ldn.net_info.ldn.nodes[0].user_name;
        if (!name || !name[0]) name = g_ldn.net_info.common.ssid.raw;
        snprintf(out_room, room_cap, "%s", (name && name[0]) ? name : "");
    }
    pthread_mutex_unlock(&g_ldn.mu);
    return 1;
}

// ---------- Guest HLE Entry Points (nn::ldn::*) ----------
HLE_FORCE("_ZN2nn3ldn10InitializeEv", "local wireless init (LAN / ZeroTier ldn_mitm)", Result, h_ldn_Init, void) {
    return ldn_ctx_init(&g_ldn, 0);
}
HLE_FORCE("_ZN2nn3ldn8FinalizeEv", "local wireless finalize", void, h_ldn_Fini, void) {
    ldn_ctx_finalize(&g_ldn);
}
HLE_FORCE("_ZN2nn3ldn8GetStateEv", "local wireless state", int, h_ldn_State, void) {
    dm_host_mutex_lock(&g_ldn.mu);
    int st = g_ldn.initialized ? g_ldn.state : LDN_STATE_NONE;
    pthread_mutex_unlock(&g_ldn.mu);
    return st;
}
HLE_FORCE("_ZN2nn3ldn22AttachStateChangeEventEPNS_2os15SystemEventTypeE", "local wireless state change event (autoclear)", void, h_ldn_Attach, void *ev) {
    int ac = dm_net_mode() != DM_NET_OFF ? 1 : 0;
    hle_bind_system_event(ev, ac);
    uint64_t b = hle_system_event_binding(ev);
    dm_host_mutex_lock(&g_ldn.mu);
    g_ldn.ev_binding = b;
    pthread_mutex_unlock(&g_ldn.mu);
}
HLE_FORCE("_ZN2nn3ldn11OpenStationEv", "local wireless open station", Result, h_ldn_OpenSta, void) { return ldn_ctx_open_station(&g_ldn); }
HLE_FORCE("_ZN2nn3ldn12CloseStationEv", "local wireless close station", Result, h_ldn_CloseSta, void) { return ldn_ctx_close_station(&g_ldn); }
HLE_FORCE("_ZN2nn3ldn15OpenAccessPointEv", "local wireless open access point", Result, h_ldn_OpenAp, void) { return ldn_ctx_open_ap(&g_ldn); }
HLE_FORCE("_ZN2nn3ldn16CloseAccessPointEv", "local wireless close access point", Result, h_ldn_CloseAp, void) { return ldn_ctx_close_ap(&g_ldn); }
HLE_FORCE("_ZN2nn3ldn10DisconnectEv", "local wireless disconnect station", Result, h_ldn_Disc, void) { return ldn_ctx_disconnect(&g_ldn); }
HLE_FORCE("_ZN2nn3ldn14DestroyNetworkEv", "local wireless destroy network", Result, h_ldn_Destroy, void) { return ldn_ctx_destroy_network(&g_ldn); }
HLE_FORCE("_ZN2nn3ldn4ScanEPNS0_11NetworkInfoEPiiRKNS0_10ScanFilterEi", "local wireless scan", Result, h_ldn_Scan,
          void *out, int *n, int max, const void *f, int ch) {
    (void)ch;
    if (dm_net_mode() == DM_NET_OFF) { if (n) *n = 0; return RES_FAIL; }
    return ldn_ctx_scan(&g_ldn, (ldn_network_info_t *)out, n, max, (const ldn_scan_filter_t *)f);
}
HLE_FORCE("_ZN2nn3ldn11ScanPrivateEPNS0_11NetworkInfoEPiiRKNS0_10ScanFilterEi", "local wireless private scan", Result, h_ldn_ScanP,
          void *out, int *n, int max, const void *f, int ch) {
    (void)ch;
    if (dm_net_mode() == DM_NET_OFF) { if (n) *n = 0; return RES_FAIL; }
    return ldn_ctx_scan(&g_ldn, (ldn_network_info_t *)out, n, max, (const ldn_scan_filter_t *)f);
}
HLE_FORCE("_ZN2nn3ldn13CreateNetworkERKNS0_13NetworkConfigERKNS0_14SecurityConfigERKNS0_10UserConfigE", "local wireless create network", Result, h_ldn_Create,
          const void *nc, const void *sc, const void *uc) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    return ldn_ctx_create_network(&g_ldn, (const ldn_network_config_t *)nc, (const ldn_security_config_t *)sc, NULL, (const ldn_user_config_t *)uc);
}
HLE_FORCE("_ZN2nn3ldn20CreateNetworkPrivateERKNS0_13NetworkConfigERKNS0_14SecurityConfigERKNS0_17SecurityParameterERKNS0_10UserConfigEiPKNS0_12AddressEntryE",
          "local wireless create private network", Result, h_ldn_CreateP,
          const void *nc, const void *sc, const void *sp, const void *uc, int n_addr, const void *addrs) {
    (void)n_addr; (void)addrs;
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    return ldn_ctx_create_network(&g_ldn, (const ldn_network_config_t *)nc, (const ldn_security_config_t *)sc,
                                  (const ldn_security_parameter_t *)sp, (const ldn_user_config_t *)uc);
}
HLE_FORCE("_ZN2nn3ldn7ConnectERKNS0_11NetworkInfoERKNS0_14SecurityConfigERKNS0_10UserConfigEiNS0_13ConnectOptionE", "local wireless connect", Result, h_ldn_Connect,
          const void *info, const void *sc, const void *uc, int ver, int opt) {
    (void)sc; (void)opt;
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    return ldn_ctx_connect(&g_ldn, (const ldn_network_info_t *)info, (const ldn_user_config_t *)uc, ver);
}
HLE_FORCE("_ZN2nn3ldn14ConnectPrivateERKNS0_13NetworkConfigERKNS0_14SecurityConfigERKNS0_17SecurityParameterERKNS0_10UserConfigEiNS0_13ConnectOptionE",
          "local wireless connect private", Result, h_ldn_ConnectP,
          const void *nc_raw, const void *sc, const void *sp_raw, const void *uc, int ver, int opt) {
    (void)sc; (void)opt;
    if (dm_net_mode() == DM_NET_OFF || !nc_raw) return RES_FAIL;
    const ldn_network_config_t *nc = (const ldn_network_config_t *)nc_raw;
    const ldn_security_parameter_t *sp = (const ldn_security_parameter_t *)sp_raw;
    ldn_scan_filter_t filt;
    memset(&filt, 0, sizeof filt);
    filt.network_id.intent_id = nc->intent_id;
    filt.flag = LDN_FILTER_LOCAL_COMM_ID;
    if (sp) {
        filt.network_id.session_id = sp->session_id;
        filt.flag |= LDN_FILTER_SESSION_ID;
    }
    ldn_network_info_t found[4];
    int count = 0;
    Result sr = ldn_ctx_scan(&g_ldn, found, &count, 4, &filt);
    if (sr != RES_OK || count <= 0) return RES_FAIL;
    return ldn_ctx_connect(&g_ldn, &found[0], (const ldn_user_config_t *)uc, ver);
}
HLE_FORCE("_ZN2nn3ldn14GetNetworkInfoEPNS0_11NetworkInfoE", "local wireless get network info", Result, h_ldn_NetInfo, void *o) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    return ldn_ctx_get_network_info(&g_ldn, (ldn_network_info_t *)o, NULL, 0);
}
HLE_FORCE("_ZN2nn3ldn14GetNetworkInfoEPNS0_11NetworkInfoEPNS0_16NodeLatestUpdateEi", "local wireless get network info and node updates", Result, h_ldn_NetInfoUpd,
          void *o, void *upd, int count) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    return ldn_ctx_get_network_info(&g_ldn, (ldn_network_info_t *)o, (ldn_node_latest_update_t *)upd, count);
}
HLE_FORCE("_ZN2nn3ldn14GetIpv4AddressEPNS0_11Ipv4AddressEPNS0_10SubnetMaskE", "local wireless IPv4 address (host byte order)", Result, h_ldn_Ip,
          uint32_t *a, uint32_t *m) {
    uint32_t ip = 0, mask = 0;
    if (dm_net_mode() == DM_NET_OFF || dm_net_primary_ip4(&ip, &mask, NULL) != 0 || !ip) {
        if (a) *a = 0;
        if (m) *m = 0;
        return RES_FAIL;
    }
    if (a) *a = ip;
    if (m) *m = mask;
    return RES_OK;
}
HLE_FORCE("_ZN2nn3ldn20GetSecurityParameterEPNS0_17SecurityParameterE", "local wireless get security parameter", Result, h_ldn_SecPrm, void *o) {
    if (dm_net_mode() == DM_NET_OFF || !o) return RES_FAIL;
    ldn_network_info_t info;
    Result rc = ldn_ctx_get_network_info(&g_ldn, &info, NULL, 0);
    if (rc != RES_OK) return rc;
    ldn_security_parameter_t *sp = (ldn_security_parameter_t *)o;
    memcpy(sp->unk_random, info.ldn.unk_random, 16);
    sp->session_id = info.network_id.session_id;
    return RES_OK;
}
HLE_FORCE("_ZN2nn3ldn16SetAdvertiseDataEPKvm", "local wireless set advertise data", Result, h_ldn_Adv, const void *d, uint64_t n) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    return ldn_ctx_set_advertise(&g_ldn, d, n);
}
HLE_FORCE("_ZN2nn3ldn19GetDisconnectReasonEv", "local wireless disconnect reason", int, h_ldn_DiscReason, void) {
    dm_host_mutex_lock(&g_ldn.mu);
    int r = g_ldn.initialized ? g_ldn.disconnect_reason : LDN_DISC_NONE;
    pthread_mutex_unlock(&g_ldn.mu);
    return r;
}
HLE_FORCE("_ZN2nn3ldn20AddAcceptFilterEntryENS0_10MacAddressE", "local wireless add accept filter MAC", Result, h_ldn_Filter, uint64_t mac_reg) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    dm_host_mutex_lock(&g_ldn.mu);
    if (!g_ldn.initialized) { pthread_mutex_unlock(&g_ldn.mu); return LDN_RES_BAD_STATE; }
    if (g_ldn.filter_count < LDN_NODE_MAX) {
        memcpy(g_ldn.filter_macs[g_ldn.filter_count++].raw, &mac_reg, 6);
    }
    pthread_mutex_unlock(&g_ldn.mu);
    return RES_OK;
}
HLE_FORCE("_ZN2nn3ldn17ClearAcceptFilterEv", "local wireless clear accept filter", Result, h_ldn_ClearFilter, void) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    dm_host_mutex_lock(&g_ldn.mu);
    if (!g_ldn.initialized) { pthread_mutex_unlock(&g_ldn.mu); return LDN_RES_BAD_STATE; }
    g_ldn.filter_count = 0;
    pthread_mutex_unlock(&g_ldn.mu);
    return RES_OK;
}
HLE_FORCE("_ZN2nn3ldn22SetStationAcceptPolicyENS0_12AcceptPolicyE", "local wireless station accept policy", Result, h_ldn_Policy, int p) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    if (p < 0 || p > 3) return LDN_RES_BAD_ARG;
    uint64_t sig = 0;
    dm_host_mutex_lock(&g_ldn.mu);
    if (!g_ldn.initialized) { pthread_mutex_unlock(&g_ldn.mu); return LDN_RES_BAD_STATE; }
    g_ldn.accept_policy = (uint8_t)p;
    g_ldn.net_info.ldn.station_accept_policy = (uint8_t)p;
    int meta_dirty = 0, meta_nodes = 0, meta_max = 0;
    if (g_ldn.state == LDN_STATE_ACCESS_POINT_READY && ldn_ap_sync_nodes_locked(&g_ldn)) sig = g_ldn.ev_binding;
    ldn_take_room_meta_locked(&g_ldn, &meta_dirty, &meta_nodes, &meta_max);
    pthread_mutex_unlock(&g_ldn.mu);
    ldn_flush_room_meta_unlocked(meta_dirty, meta_nodes, meta_max);
    ldn_fire_event_unlocked(sig);
    return RES_OK;
}
HLE_FORCE("_ZN2nn3ldn6RejectENS0_11Ipv4AddressE", "local wireless reject station by IPv4", Result, h_ldn_Reject, uint32_t ip_host) {
    if (dm_net_mode() == DM_NET_OFF) return RES_FAIL;
    uint64_t sig = 0;
    dm_host_mutex_lock(&g_ldn.mu);
    if (g_ldn.state != LDN_STATE_ACCESS_POINT_READY) { pthread_mutex_unlock(&g_ldn.mu); return LDN_RES_BAD_STATE; }
    int kicked = 0;
    for (int i = 0; i < LDN_STATION_MAX; i++) {
        if (g_ldn.stations[i].status == 2 && g_ldn.net_info.ldn.nodes[1 + i].ipv4_address == ip_host) {
            ldn_close_station_locked(&g_ldn, i);
            kicked = 1;
        }
    }
    int meta_dirty = 0, meta_nodes = 0, meta_max = 0;
    if (kicked && ldn_ap_sync_nodes_locked(&g_ldn)) sig = g_ldn.ev_binding;
    ldn_take_room_meta_locked(&g_ldn, &meta_dirty, &meta_nodes, &meta_max);
    pthread_mutex_unlock(&g_ldn.mu);
    ldn_flush_room_meta_unlocked(meta_dirty, meta_nodes, meta_max);
    ldn_fire_event_unlocked(sig);
    return kicked ? RES_OK : LDN_RES_BAD_ARG;
}
HLE_FORCE("_ZN2nn3ldn16GetNetworkConfigEPNS0_13NetworkConfigE", "local wireless get network config", Result, h_ldn_NetCfg, void *o) {
    if (dm_net_mode() == DM_NET_OFF || !o) return RES_FAIL;
    ldn_network_info_t info;
    Result rc = ldn_ctx_get_network_info(&g_ldn, &info, NULL, 0);
    if (rc != RES_OK) return rc;
    ldn_network_config_t *nc = (ldn_network_config_t *)o;
    memset(nc, 0, sizeof *nc);
    nc->intent_id = info.network_id.intent_id;
    nc->channel = (uint16_t)info.common.channel;
    nc->node_count_max = info.ldn.node_count_max;
    nc->local_communication_version = (uint16_t)info.ldn.nodes[0].local_communication_version;
    return RES_OK;
}
HLE_FORCE("_ZN2nn3ldn32SetWirelessControllerRestrictionENS0_29WirelessControllerRestrictionE",
          "local wireless controller restriction hint (no-op)", Result, h_ldn_CtrlRestr, int r) {
    (void)r;
    return dm_net_mode() == DM_NET_OFF ? RES_FAIL : RES_OK;
}
