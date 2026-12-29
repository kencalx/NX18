// Embedded userspace ZeroTier Virtual-LAN transport (libzt 1.8.10 + lwIP).
// Requires zero external VPN apps and zero iOS NetworkExtension entitlements.
// All libzt calls are serialized under g_zt_mu; identity storage is guarded by an exclusive
// flock() on <DM_ZT_STORAGE_DIR>/.nx18_zt.lock with automatic ephemeral fallback on contention.
#include "hle_net.h"

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifdef NX18_HAS_LIBZT
#include <ZeroTierSockets.h>

static pthread_mutex_t g_zt_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_zt_started = 0;
static int g_zt_lock_fd = -1;
static char g_zt_ephemeral_dir[PATH_MAX];
static _Atomic uint64_t g_zt_net_id = 0;
static _Atomic uint64_t g_zt_node_id_cached = 0;
static _Atomic uint32_t g_zt_ip4_cached = 0;
static _Atomic uint32_t g_zt_mask4_cached = 0;
static _Atomic int g_zt_denied_logged = 0;

static void zt_rm_rf(const char *path) {
    if (!path || !*path) return;
    struct stat st;
    if (lstat(path, &st) != 0) return;
    if (!S_ISDIR(st.st_mode)) { (void)unlink(path); return; }
    DIR *d = opendir(path);
    if (d) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL) {
            if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
            char child[PATH_MAX];
            int n = snprintf(child, sizeof child, "%s/%s", path, ent->d_name);
            if (n > 0 && (size_t)n < sizeof child) zt_rm_rf(child);
        }
        closedir(d);
    }
    (void)rmdir(path);
}

static void zt_sleep_ms(int ms) {
    if (ms <= 0) return;
    struct timespec ts = { ms / 1000, (long)(ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
}

static int zt_mkdir_p(const char *dir) {
    if (!dir || !*dir) return -1;
    char tmp[PATH_MAX];
    int n = snprintf(tmp, sizeof tmp, "%s", dir);
    if (n <= 0 || (size_t)n >= sizeof tmp) return -1;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            (void)mkdir(tmp, 0700);
            *p = '/';
        }
    }
    if (mkdir(tmp, 0700) != 0 && errno != EEXIST) return -1;
    (void)chmod(tmp, 0700);
    return 0;
}

static int zt_extract_10hex(const char *buf, size_t len, char out_id[16]) {
    if (!buf || len < 12 || buf[10] != ':') return -1;
    for (int i = 0; i < 10; i++) {
        unsigned char c = (unsigned char)buf[i];
        if (!isxdigit(c)) return -1;
        out_id[i] = (char)tolower(c);
    }
    out_id[10] = '\0';
    return 0;
}

static int zt_read_public_node_id(const char *storage_dir, char out_id[16]) {
    if (!storage_dir || !*storage_dir || !out_id) return -1;
    const char *files[2] = { "identity.public", "identity.secret" };
    for (int k = 0; k < 2; k++) {
        char path[PATH_MAX];
        snprintf(path, sizeof path, "%s/%s", storage_dir, files[k]);
        FILE *f = fopen(path, "rb");
        if (!f) continue;
        char buf[64] = {0};
        size_t n = fread(buf, 1, sizeof buf - 1, f);
        fclose(f);
        if (zt_extract_10hex(buf, n, out_id) == 0) return 0;
    }
    return -1;
}

static int zt_write_atomic(const char *dir, const char *name, const char *data, size_t len, mode_t mode) {
    char tmp[PATH_MAX], dst[PATH_MAX];
    snprintf(tmp, sizeof tmp, "%s/.%s.tmp.%d", dir, name, (int)getpid());
    snprintf(dst, sizeof dst, "%s/%s", dir, name);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0) return -1;
    (void)fchmod(fd, mode);
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, len - off);
        if (w <= 0) { close(fd); unlink(tmp); return -1; }
        off += (size_t)w;
    }
    close(fd);
    if (rename(tmp, dst) != 0) { unlink(tmp); return -1; }
    return 0;
}

int dm_zt_compiled(void) { return 1; }

int dm_zt_provision_identity(const char *storage_dir, char out_node_id[16], int generate_if_missing) {
    if (!out_node_id) return -1;
    out_node_id[0] = '\0';
    if (!storage_dir || !*storage_dir) return -1;
    if (zt_read_public_node_id(storage_dir, out_node_id) == 0) return 0;
    if (!generate_if_missing) return -1;

    if (zt_mkdir_p(storage_dir) != 0) return -1;
    char lock_path[PATH_MAX];
    snprintf(lock_path, sizeof lock_path, "%s/.nx18_zt.lock", storage_dir);
    int lfd = open(lock_path, O_CREAT | O_RDWR, 0600);
    if (lfd >= 0) { (void)fchmod(lfd, 0600); (void)flock(lfd, LOCK_EX); }

    // Re-check under lock in case another caller just created it.
    if (zt_read_public_node_id(storage_dir, out_node_id) == 0) {
        if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
        return 0;
    }

    char keypair[ZTS_ID_STR_BUF_LEN + 1];
    memset(keypair, 0, sizeof keypair);
    unsigned int klen = ZTS_ID_STR_BUF_LEN;
    if (zts_id_new(keypair, &klen) != ZTS_ERR_OK || klen < 32 || klen >= sizeof keypair) {
        if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
        return -1;
    }
    keypair[klen] = '\0';
    // Verify generated identity pair (zts_id_pair_is_valid requires buffer length == ZTS_ID_STR_BUF_LEN).
    if (!zts_id_pair_is_valid(keypair, ZTS_ID_STR_BUF_LEN)) {
        if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
        return -1;
    }

    // identity.public is the first 3 colon-separated fields (<10hex>:0:<pubhex>); identity.secret is all 4 fields.
    size_t pub_len = 0;
    int colons = 0;
    for (size_t i = 0; i < klen; i++) {
        if (keypair[i] == ':' && ++colons == 3) { pub_len = i; break; }
    }
    if (pub_len < 32 ||
        zt_write_atomic(storage_dir, "identity.secret", keypair, klen, 0600) != 0 ||
        zt_write_atomic(storage_dir, "identity.public", keypair, pub_len, 0644) != 0 ||
        zt_extract_10hex(keypair, klen, out_node_id) != 0) {
        if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
        return -1;
    }

    if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
    return 0;
}

static uint32_t zt_prefix_to_mask(unsigned int bits) {
    if (bits == 0 || bits > 32) return 0xffffff00u;
    if (bits == 32) return 0xffffffffu;
    return ~0u << (32u - bits);
}

static void zt_on_event(void *ptr) {
    if (!ptr) return;
    const zts_event_msg_t *msg = (const zts_event_msg_t *)ptr;
    uint64_t net_id = atomic_load_explicit(&g_zt_net_id, memory_order_acquire);
    if (msg->node && msg->node->node_id) {
        uint64_t prev = atomic_exchange_explicit(&g_zt_node_id_cached, msg->node->node_id, memory_order_acq_rel);
        if (prev != msg->node->node_id) {
            LOG("zerotier: node online (id=%010llx)", (unsigned long long)msg->node->node_id);
        }
    }
    if (msg->event_code == ZTS_EVENT_NETWORK_ACCESS_DENIED) {
        if (!atomic_exchange_explicit(&g_zt_denied_logged, 1, memory_order_acq_rel)) {
            uint64_t nid = atomic_load_explicit(&g_zt_node_id_cached, memory_order_acquire);
            LOG("[RED] zerotier: network ****%04llx access denied — authorize Node ID %010llx at https://my.zerotier.com",
                (unsigned long long)(net_id & 0xffffull), (unsigned long long)nid);
        }
    } else if (msg->event_code == ZTS_EVENT_NETWORK_NOT_FOUND) {
        LOG("[RED] zerotier: network ****%04llx not found — verify 16-digit ZeroTier Network ID",
            (unsigned long long)(net_id & 0xffffull));
    }
    if (msg->network && net_id && msg->network->net_id == net_id) {
        for (unsigned int i = 0; i < msg->network->assigned_addr_count && i < ZTS_MAX_ASSIGNED_ADDRESSES; i++) {
            const struct zts_sockaddr_storage *ss = &msg->network->assigned_addrs[i];
            if (ss->ss_family == ZTS_AF_INET) {
                const struct zts_sockaddr_in *in4 = (const struct zts_sockaddr_in *)ss;
                uint32_t ip = ntohl(in4->sin_addr.s_addr);
                unsigned int bits = ntohs(in4->sin_port);
                if (bits > 32 && in4->sin_port <= 32) bits = in4->sin_port;
                if (ip) {
                    uint32_t mask = zt_prefix_to_mask(bits);
                    uint32_t old_ip = atomic_exchange_explicit(&g_zt_ip4_cached, ip, memory_order_acq_rel);
                    atomic_store_explicit(&g_zt_mask4_cached, mask, memory_order_release);
                    if (old_ip != ip) {
                        LOG("zerotier: assigned IPv4 %u.%u.%u.%u/%u on network ****%04llx",
                            (ip >> 24) & 0xff, (ip >> 16) & 0xff, (ip >> 8) & 0xff, ip & 0xff,
                            bits ? bits : 24u, (unsigned long long)(net_id & 0xffffull));
                    }
                    break;
                }
            }
        }
    }
}

static int zt_parse_network_id(uint64_t *out_id) {
    const char *env = getenv("DM_ZT_NETWORK_ID");
    if (!env || !*env) return -1;
    char hex[32];
    int n = 0;
    for (const char *p = env; *p; p++) {
        if (*p == ' ' || *p == '\t' || *p == '-' || *p == '_') continue;
        if (!isxdigit((unsigned char)*p) || n >= 16) return -1;
        hex[n++] = *p;
    }
    if (n != 16) return -1;
    hex[16] = '\0';
    char *end = NULL;
    unsigned long long v = strtoull(hex, &end, 16);
    if (!end || *end != '\0' || v == 0) return -1;
    *out_id = (uint64_t)v;
    return 0;
}

static void zt_resolve_storage_locked(char out_dir[PATH_MAX]) {
    const char *base = getenv("DM_ZT_STORAGE_DIR");
    char fallback[PATH_MAX];
    if (!base || !*base) {
        const char *home = getenv("HOME");
        if (home && *home) snprintf(fallback, sizeof fallback, "%s/Library/Application Support/NX 18 Beam/ZeroTier", home);
        else snprintf(fallback, sizeof fallback, "/tmp/nx18-zerotier-%d", (int)getuid());
        base = fallback;
    }
    (void)zt_mkdir_p(base);

    g_zt_ephemeral_dir[0] = '\0';
    char lock_path[PATH_MAX];
    snprintf(lock_path, sizeof lock_path, "%s/.nx18_zt.lock", base);
    int lfd = open(lock_path, O_CREAT | O_RDWR, 0600);
    if (lfd >= 0) (void)fchmod(lfd, 0600);
    if (lfd >= 0 && flock(lfd, LOCK_EX | LOCK_NB) == 0) {
        fcntl(lfd, F_SETFD, FD_CLOEXEC);
        g_zt_lock_fd = lfd;
        snprintf(out_dir, PATH_MAX, "%s", base);
        return;
    }
    if (lfd >= 0) close(lfd);
    snprintf(out_dir, PATH_MAX, "%s/ephemeral-%d", base, (int)getpid());
    (void)zt_mkdir_p(out_dir);
    snprintf(g_zt_ephemeral_dir, sizeof g_zt_ephemeral_dir, "%s", out_dir);
    LOG("[RED] zerotier: storage directory is locked by another NX 18 instance; using ephemeral node identity");
}

int dm_zt_ensure_started(void) {
    uint64_t want_net = 0;
    if (zt_parse_network_id(&want_net) != 0) {
        static int once;
        if (!once++) LOG("[RED] zerotier: DM_ZT_NETWORK_ID is missing or not a 16-digit hex Network ID");
        return -1;
    }

    dm_host_mutex_lock(&g_zt_mu);
    if (g_zt_started) {
        uint64_t cur_net = atomic_load_explicit(&g_zt_net_id, memory_order_acquire);
        if (want_net != cur_net) {
            if (cur_net && !g_zt_ephemeral_dir[0]) (void)zts_net_leave(cur_net);
            atomic_store_explicit(&g_zt_net_id, want_net, memory_order_release);
            atomic_store_explicit(&g_zt_ip4_cached, 0, memory_order_release);
            atomic_store_explicit(&g_zt_mask4_cached, 0, memory_order_release);
            atomic_store_explicit(&g_zt_denied_logged, 0, memory_order_release);
            (void)zts_net_join(want_net);
        }
        pthread_mutex_unlock(&g_zt_mu);
        return 0;
    }

    char storage_dir[PATH_MAX];
    zt_resolve_storage_locked(storage_dir);
    atomic_store_explicit(&g_zt_net_id, want_net, memory_order_release);
    atomic_store_explicit(&g_zt_ip4_cached, 0, memory_order_release);
    atomic_store_explicit(&g_zt_mask4_cached, 0, memory_order_release);
    atomic_store_explicit(&g_zt_denied_logged, 0, memory_order_release);

    (void)zts_init_from_storage(storage_dir);
    (void)zts_init_set_event_handler(zt_on_event);
#if defined(__APPLE__) && defined(TARGET_OS_IOS) && TARGET_OS_IOS
    // Avoid router UPnP/NAT-PMP multicast chatter on iOS.
    (void)zts_init_allow_port_mapping(0);
#endif

    if (zts_node_start() != ZTS_ERR_OK) {
        LOG("[RED] zerotier: zts_node_start() failed");
        atomic_store_explicit(&g_zt_net_id, 0, memory_order_release);
        if (g_zt_lock_fd >= 0) { (void)flock(g_zt_lock_fd, LOCK_UN); close(g_zt_lock_fd); g_zt_lock_fd = -1; }
        if (g_zt_ephemeral_dir[0]) { zt_rm_rf(g_zt_ephemeral_dir); g_zt_ephemeral_dir[0] = '\0'; }
        pthread_mutex_unlock(&g_zt_mu);
        return -1;
    }

    // zts_node_start() spawns _runNodeService asynchronously; wait briefly for _node to initialize before join().
    uint64_t nid = 0;
    for (int i = 0; i < 150; i++) {
        uint64_t q = zts_node_get_id();
        if (q != 0 && q != (uint64_t)(int64_t)ZTS_ERR_SERVICE) { nid = q; break; }
        zt_sleep_ms(5);
    }
    if (nid) atomic_store_explicit(&g_zt_node_id_cached, nid, memory_order_release);

    int jr = ZTS_ERR_SERVICE;
    for (int i = 0; i < 40; i++) {
        jr = zts_net_join(want_net);
        if (jr == ZTS_ERR_OK) break;
        zt_sleep_ms(10);
    }
    if (jr != ZTS_ERR_OK) {
        LOG("[RED] zerotier: zts_net_join(****%04llx) failed (%d)", (unsigned long long)(want_net & 0xffffull), jr);
        (void)zts_node_stop();
        atomic_store_explicit(&g_zt_net_id, 0, memory_order_release);
        if (g_zt_lock_fd >= 0) { (void)flock(g_zt_lock_fd, LOCK_UN); close(g_zt_lock_fd); g_zt_lock_fd = -1; }
        if (g_zt_ephemeral_dir[0]) { zt_rm_rf(g_zt_ephemeral_dir); g_zt_ephemeral_dir[0] = '\0'; }
        pthread_mutex_unlock(&g_zt_mu);
        return -1;
    }

    g_zt_started = 1;
    LOG("zerotier: joining network ****%04llx (node=%010llx, ephemeral=%d)",
        (unsigned long long)(want_net & 0xffffull), (unsigned long long)nid, g_zt_ephemeral_dir[0] ? 1 : 0);
    pthread_mutex_unlock(&g_zt_mu);
    return 0;
}

void dm_zt_stop(void) {
    char eph[PATH_MAX] = {0};
    dm_host_mutex_lock(&g_zt_mu);
    if (g_zt_started) {
        uint64_t cur_net = atomic_load_explicit(&g_zt_net_id, memory_order_acquire);
        // Skip zts_net_leave on ephemeral directories so libzt does not log spurious networks.d/<id>.conf I/O errors.
        if (cur_net && !g_zt_ephemeral_dir[0]) (void)zts_net_leave(cur_net);
        (void)zts_node_stop();
        g_zt_started = 0;
        atomic_store_explicit(&g_zt_net_id, 0, memory_order_release);
        atomic_store_explicit(&g_zt_ip4_cached, 0, memory_order_release);
        atomic_store_explicit(&g_zt_mask4_cached, 0, memory_order_release);
    }
    if (g_zt_ephemeral_dir[0]) {
        snprintf(eph, sizeof eph, "%s", g_zt_ephemeral_dir);
        g_zt_ephemeral_dir[0] = '\0';
    }
    if (g_zt_lock_fd >= 0) {
        (void)flock(g_zt_lock_fd, LOCK_UN);
        close(g_zt_lock_fd);
        g_zt_lock_fd = -1;
    }
    pthread_mutex_unlock(&g_zt_mu);
    if (eph[0]) zt_rm_rf(eph);
}

uint64_t dm_zt_node_id(void) {
    uint64_t cached = atomic_load_explicit(&g_zt_node_id_cached, memory_order_acquire);
    if (cached) return cached;
    dm_host_mutex_lock(&g_zt_mu);
    if (g_zt_started) {
        uint64_t q = zts_node_get_id();
        if (q != 0 && q != (uint64_t)(int64_t)ZTS_ERR_SERVICE) {
            cached = q;
            atomic_store_explicit(&g_zt_node_id_cached, q, memory_order_release);
        }
    }
    pthread_mutex_unlock(&g_zt_mu);
    return cached;
}

int dm_zt_get_ip4(uint32_t *ip_host, uint32_t *mask_host) {
    uint32_t ip = atomic_load_explicit(&g_zt_ip4_cached, memory_order_acquire);
    uint32_t mask = atomic_load_explicit(&g_zt_mask4_cached, memory_order_acquire);
    if (!ip) {
        dm_host_mutex_lock(&g_zt_mu);
        if (g_zt_started) {
            uint64_t net_id = atomic_load_explicit(&g_zt_net_id, memory_order_acquire);
            struct zts_sockaddr_storage ss;
            memset(&ss, 0, sizeof ss);
            if (net_id && zts_addr_get(net_id, ZTS_AF_INET, &ss) == ZTS_ERR_OK && ss.ss_family == ZTS_AF_INET) {
                const struct zts_sockaddr_in *in4 = (const struct zts_sockaddr_in *)&ss;
                ip = ntohl(in4->sin_addr.s_addr);
                unsigned int bits = ntohs(in4->sin_port);
                if (bits > 32 && in4->sin_port <= 32) bits = in4->sin_port;
                mask = zt_prefix_to_mask(bits);
                if (ip) {
                    atomic_store_explicit(&g_zt_ip4_cached, ip, memory_order_release);
                    atomic_store_explicit(&g_zt_mask4_cached, mask, memory_order_release);
                }
            }
        }
        pthread_mutex_unlock(&g_zt_mu);
    }
    if (!ip) return -1;
    if (ip_host) *ip_host = ip;
    if (mask_host) *mask_host = mask ? mask : 0xffffff00u;
    return 0;
}

static int zt_err_to_horizon(int rc) {
    if (rc == ZTS_ERR_SERVICE) return 100;   // ENETDOWN
    if (rc == ZTS_ERR_ARG) return 22;        // EINVAL
    int e = zts_errno;
    return e > 0 ? e : 100;                  // zts_errno uses Linux/Horizon numbers 1:1
}

static void zt_fill_sin(struct zts_sockaddr_in *sin, uint32_t ip_host, uint16_t port_host) {
    memset(sin, 0, sizeof *sin);
    sin->sin_len = sizeof *sin;
    sin->sin_family = ZTS_AF_INET;
    sin->sin_port = htons(port_host);
    sin->sin_addr.s_addr = htonl(ip_host);
}

int dm_zt_socket(int sock_type, int *out_horizon_err) {
    if (dm_zt_ensure_started() != 0) {
        if (out_horizon_err) *out_horizon_err = 100;
        return -1;
    }
    int ztype = (sock_type == 1) ? ZTS_SOCK_STREAM : ZTS_SOCK_DGRAM;
    int zproto = (sock_type == 1) ? ZTS_IPPROTO_TCP : ZTS_IPPROTO_UDP;

    // Wait up to ~1.5s on initial call while VirtualTap/lwIP finishes coming up after join().
    int zfd = ZTS_ERR_SERVICE;
    int herr = 100;
    for (int attempt = 0; attempt < 60; attempt++) {
        dm_host_mutex_lock(&g_zt_mu);
        zts_errno = 0;
        zfd = zts_bsd_socket(ZTS_AF_INET, ztype, zproto);
        if (zfd >= 0) {
            (void)zts_bsd_fcntl(zfd, ZTS_F_SETFL, ZTS_O_NONBLOCK);
            pthread_mutex_unlock(&g_zt_mu);
            if (out_horizon_err) *out_horizon_err = 0;
            return zfd;
        }
        herr = zt_err_to_horizon(zfd);
        pthread_mutex_unlock(&g_zt_mu);
        if (zfd != ZTS_ERR_SERVICE) break;
        zt_sleep_ms(25);
    }
    if (out_horizon_err) *out_horizon_err = herr;
    return -1;
}

int dm_zt_close(int zfd) {
    if (zfd < 0) return -1;
    dm_host_mutex_lock(&g_zt_mu);
    int rc = g_zt_started ? zts_bsd_close(zfd) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    return rc >= 0 ? 0 : -1;
}

int dm_zt_bind(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) {
    struct zts_sockaddr_in sin;
    zt_fill_sin(&sin, ip_host, port_host);
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = zts_bsd_bind(zfd, (const struct zts_sockaddr *)&sin, sizeof sin);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

int dm_zt_connect(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) {
    struct zts_sockaddr_in sin;
    zt_fill_sin(&sin, ip_host, port_host);
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = zts_bsd_connect(zfd, (const struct zts_sockaddr *)&sin, sizeof sin);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

int dm_zt_listen(int zfd, int backlog, int *out_horizon_err) {
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = zts_bsd_listen(zfd, backlog);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

int dm_zt_accept(int zfd, uint32_t *peer_ip_host, uint16_t *peer_port_host, int *out_horizon_err) {
    struct zts_sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    zts_socklen_t sl = sizeof sin;
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int cfd = zts_bsd_accept(zfd, (struct zts_sockaddr *)&sin, &sl);
    int herr = cfd < 0 ? zt_err_to_horizon(cfd) : 0;
    if (cfd >= 0) (void)zts_bsd_fcntl(cfd, ZTS_F_SETFL, ZTS_O_NONBLOCK);
    pthread_mutex_unlock(&g_zt_mu);
    if (cfd >= 0) {
        if (peer_ip_host) *peer_ip_host = ntohl(sin.sin_addr.s_addr);
        if (peer_port_host) *peer_port_host = ntohs(sin.sin_port);
    }
    if (out_horizon_err) *out_horizon_err = herr;
    return cfd;
}

int dm_zt_shutdown(int zfd, int how, int *out_horizon_err) {
    int zhow = how == 0 ? ZTS_SHUT_RD : (how == 1 ? ZTS_SHUT_WR : ZTS_SHUT_RDWR);
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = zts_bsd_shutdown(zfd, zhow);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

int dm_zt_disconnect_udp(int zfd, int *out_horizon_err) {
    struct zts_sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    sin.sin_len = sizeof sin;
    sin.sin_family = ZTS_AF_UNSPEC;
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = zts_bsd_connect(zfd, (const struct zts_sockaddr *)&sin, sizeof sin);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

int dm_zt_getsockname(int zfd, int peer, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err) {
    struct zts_sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    zts_socklen_t sl = sizeof sin;
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = peer
        ? zts_bsd_getpeername(zfd, (struct zts_sockaddr *)&sin, &sl)
        : zts_bsd_getsockname(zfd, (struct zts_sockaddr *)&sin, &sl);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (rc >= 0) {
        if (ip_host) *ip_host = ntohl(sin.sin_addr.s_addr);
        if (port_host) *port_host = ntohs(sin.sin_port);
    }
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

int dm_zt_setopt(int zfd, int level, int opt, int val, int *out_horizon_err) {
    int zlevel = -1, zopt = -1;
    if (level == 0xffff) {
        zlevel = ZTS_SOL_SOCKET;   // 0x0fff in lwIP/libzt!
        if (opt == 4) zopt = ZTS_SO_REUSEADDR;
        else if (opt == 8) zopt = ZTS_SO_KEEPALIVE;
        else if (opt == 0x20) zopt = ZTS_SO_BROADCAST;
        else if (opt == 0x1002) zopt = ZTS_SO_RCVBUF;
    } else if (level == 6) {
        zlevel = ZTS_IPPROTO_TCP;
        if (opt == 1) zopt = ZTS_TCP_NODELAY;
    }
    if (zlevel < 0 || zopt < 0) {
        if (out_horizon_err) *out_horizon_err = 0;
        return 0;
    }
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = zts_bsd_setsockopt(zfd, zlevel, zopt, &val, sizeof val);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

int dm_zt_geterror(int zfd, int *out_sock_err, int *out_horizon_err) {
    int serr = 0;
    zts_socklen_t sl = sizeof serr;
    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    int rc = zts_bsd_getsockopt(zfd, ZTS_SOL_SOCKET, ZTS_SO_ERROR, &serr, &sl);
    int herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_sock_err) *out_sock_err = rc < 0 ? herr : serr;
    if (out_horizon_err) *out_horizon_err = herr;
    return rc < 0 ? -1 : 0;
}

long dm_zt_sendto(int zfd, const void *buf, size_t len, int flags, int has_dest, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) {
    int zflags = ZTS_MSG_DONTWAIT;
    if (flags & 2) zflags |= ZTS_MSG_PEEK;

    struct zts_sockaddr_in sin;
    if (has_dest) zt_fill_sin(&sin, ip_host, port_host);

    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    ssize_t sent = has_dest
        ? zts_bsd_sendto(zfd, buf, len, zflags, (const struct zts_sockaddr *)&sin, sizeof sin)
        : zts_bsd_send(zfd, buf, len, zflags);
    int herr = sent < 0 ? zt_err_to_horizon((int)sent) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (out_horizon_err) *out_horizon_err = herr;
    return sent < 0 ? -1 : (long)sent;
}

long dm_zt_recvfrom(int zfd, void *buf, size_t len, int flags, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err) {
    int zflags = ZTS_MSG_DONTWAIT;
    if (flags & 2) zflags |= ZTS_MSG_PEEK;

    struct zts_sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    zts_socklen_t sl = sizeof sin;

    dm_host_mutex_lock(&g_zt_mu);
    zts_errno = 0;
    ssize_t got = zts_bsd_recvfrom(zfd, buf, len, zflags, (struct zts_sockaddr *)&sin, &sl);
    int herr = got < 0 ? zt_err_to_horizon((int)got) : 0;
    pthread_mutex_unlock(&g_zt_mu);
    if (got >= 0 && sin.sin_family == ZTS_AF_INET) {
        if (ip_host) *ip_host = ntohl(sin.sin_addr.s_addr);
        if (port_host) *port_host = ntohs(sin.sin_port);
    }
    if (out_horizon_err) *out_horizon_err = herr;
    return got < 0 ? -1 : (long)got;
}

int dm_zt_poll(const int *zfds, const int16_t *events, int16_t *revents, size_t n, int timeout_ms, int *out_horizon_err) {
    if (!zfds || !events || !revents || n == 0 || n > 128) {
        if (out_horizon_err) *out_horizon_err = 0;
        return 0;
    }
    struct zts_pollfd pfds[128];
    for (size_t i = 0; i < n; i++) {
        short zev = 0;
        if (events[i] & (DM_POLLIN | DM_POLLRDNORM)) zev |= ZTS_POLLIN;
        if (events[i] & (DM_POLLOUT | DM_POLLWRNORM)) zev |= ZTS_POLLOUT;
        if (events[i] & DM_POLLPRI) zev |= ZTS_POLLPRI;
        pfds[i] = (struct zts_pollfd){ .fd = zfds[i], .events = zev, .revents = 0 };
        revents[i] = 0;
    }

    // Never hold g_zt_mu across a long blocking poll; chunk waits into non-blocking polls + short backed-off sleeps (1 -> 2 -> 4 ms).
    int waited = 0, backoff = 1;
    int rc = 0, herr = 0;
    for (;;) {
        dm_host_mutex_lock(&g_zt_mu);
        zts_errno = 0;
        rc = g_zt_started ? zts_bsd_poll(pfds, (zts_nfds_t)n, 0) : ZTS_ERR_SERVICE;
        herr = rc < 0 ? zt_err_to_horizon(rc) : 0;
        pthread_mutex_unlock(&g_zt_mu);

        if (rc != 0 || timeout_ms <= 0 || waited >= timeout_ms) break;
        int step = timeout_ms - waited;
        if (step > backoff) step = backoff;
        zt_sleep_ms(step);
        waited += step;
        if (backoff < 4) backoff *= 2;
    }

    if (rc > 0) {
        for (size_t i = 0; i < n; i++) {
            int16_t rv = 0;
            short zrv = pfds[i].revents;
            if (zrv & (ZTS_POLLIN | ZTS_POLLRDNORM)) rv |= events[i] & (DM_POLLIN | DM_POLLRDNORM) ? (events[i] & (DM_POLLIN | DM_POLLRDNORM)) : DM_POLLIN;
            if (zrv & (ZTS_POLLOUT | ZTS_POLLWRNORM)) rv |= events[i] & (DM_POLLOUT | DM_POLLWRNORM) ? (events[i] & (DM_POLLOUT | DM_POLLWRNORM)) : DM_POLLOUT;
            if (zrv & ZTS_POLLERR) rv |= DM_POLLERR;
            if (zrv & ZTS_POLLHUP) {
                rv |= DM_POLLHUP;
                if (events[i] & (DM_POLLIN | DM_POLLRDNORM)) rv |= events[i] & (DM_POLLIN | DM_POLLRDNORM);
            }
            if (zrv & ZTS_POLLNVAL) rv |= DM_POLLNVAL;
            revents[i] = rv;
        }
    }
    if (out_horizon_err) *out_horizon_err = herr;
    return rc;
}

#else // !NX18_HAS_LIBZT

int dm_zt_compiled(void) { return 0; }
int dm_zt_provision_identity(const char *storage_dir, char out_node_id[16], int generate_if_missing) {
    (void)storage_dir; (void)generate_if_missing;
    if (out_node_id) out_node_id[0] = '\0';
    return -1;
}
int dm_zt_ensure_started(void) { return -1; }
void dm_zt_stop(void) {}
uint64_t dm_zt_node_id(void) { return 0; }
int dm_zt_get_ip4(uint32_t *ip_host, uint32_t *mask_host) { (void)ip_host; (void)mask_host; return -1; }
int dm_zt_socket(int sock_type, int *out_horizon_err) { (void)sock_type; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_close(int zfd) { (void)zfd; return -1; }
int dm_zt_bind(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) { (void)zfd; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_connect(int zfd, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) { (void)zfd; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_listen(int zfd, int backlog, int *out_horizon_err) { (void)zfd; (void)backlog; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_accept(int zfd, uint32_t *peer_ip_host, uint16_t *peer_port_host, int *out_horizon_err) { (void)zfd; (void)peer_ip_host; (void)peer_port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_shutdown(int zfd, int how, int *out_horizon_err) { (void)zfd; (void)how; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_disconnect_udp(int zfd, int *out_horizon_err) { (void)zfd; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_getsockname(int zfd, int peer, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err) { (void)zfd; (void)peer; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_setopt(int zfd, int level, int opt, int val, int *out_horizon_err) { (void)zfd; (void)level; (void)opt; (void)val; if (out_horizon_err) *out_horizon_err = 100; return -1; }
int dm_zt_geterror(int zfd, int *out_sock_err, int *out_horizon_err) { (void)zfd; if (out_sock_err) *out_sock_err = 100; if (out_horizon_err) *out_horizon_err = 100; return -1; }
long dm_zt_sendto(int zfd, const void *buf, size_t len, int flags, int has_dest, uint32_t ip_host, uint16_t port_host, int *out_horizon_err) {
    (void)zfd; (void)buf; (void)len; (void)flags; (void)has_dest; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1;
}
long dm_zt_recvfrom(int zfd, void *buf, size_t len, int flags, uint32_t *ip_host, uint16_t *port_host, int *out_horizon_err) {
    (void)zfd; (void)buf; (void)len; (void)flags; (void)ip_host; (void)port_host; if (out_horizon_err) *out_horizon_err = 100; return -1;
}
int dm_zt_poll(const int *zfds, const int16_t *events, int16_t *revents, size_t n, int timeout_ms, int *out_horizon_err) {
    (void)zfds; (void)events; (void)revents; (void)n; (void)timeout_ms; if (out_horizon_err) *out_horizon_err = 100; return -1;
}

#endif // NX18_HAS_LIBZT
