// Pure C11 header-only RFC 8489 STUN Binding client & response parser (IPv4 + IPv6).
// Zero external dependencies; packet prefix ((buf[0] & 0xC0) == 0 && magic cookie 0x2112A442)
// is strictly disjoint from NX1S ('N' = 0x4E), so STUN shares the stream UDP socket cleanly.
#pragma once
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#ifdef __APPLE__
#include <stdlib.h> // arc4random_buf
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum {
    DM_STUN_HDR_LEN        = 20u,
    DM_STUN_MAGIC_COOKIE   = 0x2112A442u,
    DM_STUN_BINDING_REQ    = 0x0001u,
    DM_STUN_BINDING_RESP   = 0x0101u,
    DM_STUN_ATTR_MAPPED    = 0x0001u,
    DM_STUN_ATTR_XMAPPED   = 0x0020u,
};

typedef struct {
    int      family;     // 4 or 6
    uint16_t port;       // host byte order
    uint8_t  addr[16];   // IPv4 in [0..3], IPv6 in [0..15]
    char     ip_str[64];
} dm_stun_addr;

static inline uint16_t dm_stun_rd_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t dm_stun_rd_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline void dm_stun_wr_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xFFu);
    p[1] = (uint8_t)(v & 0xFFu);
}

static inline void dm_stun_wr_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFFu);
    p[1] = (uint8_t)((v >> 16) & 0xFFu);
    p[2] = (uint8_t)((v >> 8) & 0xFFu);
    p[3] = (uint8_t)(v & 0xFFu);
}

static inline int dm_stun_is_pkt(const uint8_t *buf, size_t len) {
    if (!buf || len < DM_STUN_HDR_LEN) return 0;
    if ((buf[0] & 0xC0u) != 0u) return 0;
    return dm_stun_rd_be32(buf + 4) == DM_STUN_MAGIC_COOKIE;
}

static inline size_t dm_stun_build_binding_req(const uint8_t txid[12], uint8_t out[DM_STUN_HDR_LEN]) {
    if (!txid || !out) return 0;
    dm_stun_wr_be16(out + 0, DM_STUN_BINDING_REQ);
    dm_stun_wr_be16(out + 2, 0u);
    dm_stun_wr_be32(out + 4, DM_STUN_MAGIC_COOKIE);
    memcpy(out + 8, txid, 12);
    return DM_STUN_HDR_LEN;
}

static inline int dm_stun_parse_binding_resp(const uint8_t *buf, size_t len,
                                             const uint8_t expected_txid[12],
                                             dm_stun_addr *out) {
    if (!dm_stun_is_pkt(buf, len) || !out) return 0;
    uint16_t msg_type = dm_stun_rd_be16(buf + 0);
    uint16_t msg_len = dm_stun_rd_be16(buf + 2);
    if (msg_type != DM_STUN_BINDING_RESP) return 0;
    if (DM_STUN_HDR_LEN + (size_t)msg_len > len) return 0;
    if (expected_txid && memcmp(buf + 8, expected_txid, 12) != 0) return 0;

    int found_mapped = 0;
    dm_stun_addr fallback;
    memset(&fallback, 0, sizeof fallback);
    memset(out, 0, sizeof *out);

    size_t pos = DM_STUN_HDR_LEN;
    size_t end = DM_STUN_HDR_LEN + (size_t)msg_len;
    while (pos + 4 <= end) {
        uint16_t atype = dm_stun_rd_be16(buf + pos);
        uint16_t alen = dm_stun_rd_be16(buf + pos + 2);
        pos += 4;
        if (pos + alen > end) return 0;
        const uint8_t *val = buf + pos;

        if (atype == DM_STUN_ATTR_XMAPPED && alen >= 8) {
            uint8_t fam = val[1];
            uint16_t xport = dm_stun_rd_be16(val + 2);
            uint16_t port = (uint16_t)(xport ^ (uint16_t)(DM_STUN_MAGIC_COOKIE >> 16));
            if (fam == 0x01u && alen >= 8) {
                uint8_t cookie[4];
                dm_stun_wr_be32(cookie, DM_STUN_MAGIC_COOKIE);
                out->family = 4;
                out->port = port;
                for (int i = 0; i < 4; i++) out->addr[i] = (uint8_t)(val[4 + i] ^ cookie[i]);
                if (inet_ntop(AF_INET, out->addr, out->ip_str, sizeof out->ip_str)) {
                    return 1;
                }
            } else if (fam == 0x02u && alen >= 20) {
                uint8_t mask[16];
                dm_stun_wr_be32(mask, DM_STUN_MAGIC_COOKIE);
                memcpy(mask + 4, buf + 8, 12);
                out->family = 6;
                out->port = port;
                for (int i = 0; i < 16; i++) out->addr[i] = (uint8_t)(val[4 + i] ^ mask[i]);
                if (inet_ntop(AF_INET6, out->addr, out->ip_str, sizeof out->ip_str)) {
                    return 1;
                }
            }
        } else if (atype == DM_STUN_ATTR_MAPPED && alen >= 8 && !found_mapped) {
            uint8_t fam = val[1];
            uint16_t port = dm_stun_rd_be16(val + 2);
            if (fam == 0x01u && alen >= 8) {
                fallback.family = 4;
                fallback.port = port;
                memcpy(fallback.addr, val + 4, 4);
                if (inet_ntop(AF_INET, fallback.addr, fallback.ip_str, sizeof fallback.ip_str)) {
                    found_mapped = 1;
                }
            } else if (fam == 0x02u && alen >= 20) {
                fallback.family = 6;
                fallback.port = port;
                memcpy(fallback.addr, val + 4, 16);
                if (inet_ntop(AF_INET6, fallback.addr, fallback.ip_str, sizeof fallback.ip_str)) {
                    found_mapped = 1;
                }
            }
        }

        size_t pad = (4u - (alen & 3u)) & 3u;
        pos += (size_t)alen + pad;
    }

    if (found_mapped) {
        *out = fallback;
        return 1;
    }
    return 0;
}

static inline int dm_stun_resolve_addrs(int is_v6, const char *host, const char *port_str,
                                        struct addrinfo **out_res) {
    if (!host || !port_str || !out_res) return 0;
    *out_res = NULL;
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_family = is_v6 ? AF_UNSPEC : AF_INET;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, port_str, &hints, &res) != 0 || !res) return 0;
    *out_res = res;
    return 1;
}

static inline int dm_stun_send_resolved_on_socket(int sock_fd, int is_v6,
                                                  const struct addrinfo *res,
                                                  const uint8_t txid[12]) {
    if (sock_fd < 0 || !res || !txid) return 0;
    uint8_t req[DM_STUN_HDR_LEN];
    dm_stun_build_binding_req(txid, req);

    int sent_ok = 0;
    for (const struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
        if (ai->ai_family == AF_INET && is_v6) {
            // Convert IPv4 target to IPv4-mapped IPv6 for dual-stack sockets.
            const struct sockaddr_in *s4 = (const struct sockaddr_in *)ai->ai_addr;
            struct sockaddr_in6 s6;
            memset(&s6, 0, sizeof s6);
            s6.sin6_family = AF_INET6;
            s6.sin6_port = s4->sin_port;
            s6.sin6_addr.s6_addr[10] = 0xFF;
            s6.sin6_addr.s6_addr[11] = 0xFF;
            memcpy(&s6.sin6_addr.s6_addr[12], &s4->sin_addr, 4);
            if (sendto(sock_fd, req, sizeof req, 0, (struct sockaddr *)&s6, sizeof s6) == (ssize_t)sizeof req) {
                sent_ok = 1;
                break;
            }
        } else if (ai->ai_family == AF_INET || (ai->ai_family == AF_INET6 && is_v6)) {
            if (sendto(sock_fd, req, sizeof req, 0, ai->ai_addr, ai->ai_addrlen) == (ssize_t)sizeof req) {
                sent_ok = 1;
                break;
            }
        }
    }
    return sent_ok;
}

static inline int dm_stun_send_request_on_socket(int sock_fd, int is_v6,
                                                 const char *host, const char *port_str,
                                                 const uint8_t txid[12]) {
    if (sock_fd < 0 || !host || !port_str || !txid) return 0;
    struct addrinfo *res = NULL;
    if (!dm_stun_resolve_addrs(is_v6, host, port_str, &res)) return 0;
    int sent_ok = dm_stun_send_resolved_on_socket(sock_fd, is_v6, res, txid);
    freeaddrinfo(res);
    return sent_ok;
}

static inline int dm_stun_probe_socket(int sock_fd, int is_v6,
                                       char out_ip[64], uint16_t *out_port,
                                       int timeout_ms) {
    if (sock_fd < 0 || !out_ip || !out_port) return 0;
    const char *env_stun = getenv("DM_STREAM_STUN");
    if (env_stun && strcmp(env_stun, "0") == 0) return 0;

    static const struct { const char *host; const char *port; } servers[] = {
        { "stun.cloudflare.com", "3478" },
        { "stun.l.google.com",   "19302" },
    };
    uint8_t txid[12];
#ifdef __APPLE__
    arc4random_buf(txid, sizeof txid);
#else
    for (int i = 0; i < 12; i++) txid[i] = (uint8_t)(rand() & 0xFF);
#endif
    int per_try = timeout_ms > 0 ? timeout_ms : 400;
    uint8_t rx[256];
    for (size_t s = 0; s < sizeof(servers) / sizeof(servers[0]); s++) {
        if (!dm_stun_send_request_on_socket(sock_fd, is_v6, servers[s].host, servers[s].port, txid)) {
            continue;
        }
        struct pollfd pfd = { .fd = sock_fd, .events = POLLIN };
        if (poll(&pfd, 1, per_try) > 0 && (pfd.revents & POLLIN)) {
            ssize_t r = recvfrom(sock_fd, rx, sizeof rx, MSG_DONTWAIT, NULL, NULL);
            dm_stun_addr addr;
            if (r > 0 && dm_stun_parse_binding_resp(rx, (size_t)r, txid, &addr)) {
                strlcpy(out_ip, addr.ip_str, 64);
                *out_port = addr.port;
                return 1;
            }
        }
    }
    return 0;
}

#ifdef __cplusplus
}
#endif
