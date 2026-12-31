// Beam Stream v1 Mac host engine:
// - Zero-copy Metal IOSurface capture -> VideoToolbox HW HEVC Main10 (or HW AV1 / H.264 fallback).
// - RealTime, no B-frames, infinite GOP (IDR only on client HELLO or packet-loss REQ_IDR).
// - Lock-free SPSC stereo audio ring -> AudioToolbox Opus 48 kHz encoder thread.
// - Single multiplexed ChaCha20-Poly1305 encrypted UDP socket with XOR FEC parity.
// - Sequenced UDP input receiver (buttons, sticks, 200 Hz gyro, multi-touch) -> hle_hid.c / hle_touch.c.
// - Haptics sender -> client CoreHaptics / controller rumble.
#import <TargetConditionals.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>

#include "dm_stream.h"
#include "dm_stream_proto.h"
#include "dm_stun.h"
#include "dm_amp_topo.h"
#include "dm_cssc.h"
#include "dm_line.h"
#include "front.h"
#include "hle_haptics.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <os/lock.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#if defined(__OBJC__)
__asm__(".linker_option \"-framework\", \"VideoToolbox\"");
__asm__(".linker_option \"-framework\", \"AudioToolbox\"");
__asm__(".linker_option \"-framework\", \"CoreMedia\"");
__asm__(".linker_option \"-framework\", \"CoreVideo\"");
__asm__(".linker_option \"-framework\", \"Metal\"");
#endif

// Weak fallbacks so dm_stream.m can link cleanly in isolated unit tests if needed.
__attribute__((weak)) void dm_pad_players(uint32_t mask) { (void)mask; }
__attribute__((weak)) void dm_pad_set_player(int p, uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    (void)p; (void)buttons; (void)lx; (void)ly; (void)rx; (void)ry;
}
__attribute__((weak)) void dm_motion_set(int p, const float acc[3], const float rot[3]) {
    (void)p; (void)acc; (void)rot;
}
__attribute__((weak)) void dm_touch_set(const dm_touch *t, int n) { (void)t; (void)n; }

// Versioned capability marker inspected by Mac Beam (BeamLinkServer) to auto-refresh older game .apps.
const char nx18_beam_stream_cap_v9[] __attribute__((used)) = "NX18_BEAM_STREAM_CAP_V9";
const char nx18_beam_stream_cap_v10[] __attribute__((used)) = "NX18_BEAM_STREAM_CAP_V10";

enum {
    DS_AUD_RATE        = 48000,
    DS_AUD_RING_FRAMES = 16384,   // ~341 ms lock-free ring (power of 2)
    DS_AUD_FRAME_CHUNK = 960,     // 20 ms Opus packet @ 48 kHz (Apple AudioToolbox native Opus packet size)
    DS_OPUS_NEED_MORE  = -19999,  // Non-EOF input-exhausted sentinel for AudioConverterFillComplexBuffer
    DS_MAX_INFLIGHT    = 4,
    DS_MAX_FEC_GROUP   = 12,
    DS_MIN_BITRATE     = 5000000,
    DS_MAX_BITRATE     = 60000000,
};

typedef struct {
    CVPixelBufferRef pb;
    CVMetalTextureRef cv_tex;
    uint64_t pts_ns;
    int width;
    int height;
} ds_metal_ticket_t;

typedef struct {
    int width;
    int height;
    int fps;
    int bitrate_bps;
    int hdr;
    int mute_local;
    int host_p1;
    int fec_group;
    int fec_group_explicit;
    int fec_parity;
    int fec_parity_explicit;
    int ecn_enable;
    int stun_enable;
    char stun_file[512];
    int is_10bit;
    uint8_t codec_id;
    char codec_req[16];
    uint16_t port;
    uint8_t key[DM_STREAM_KEY_LEN];
} ds_config_t;

static ds_config_t g_cfg;
DM_LINE(_Atomic int, g_ds_active, 0);
#define g_ds_active (g_ds_active_line_.g_ds_active)
DM_LINE(_Atomic int, g_ds_stop, 0);
#define g_ds_stop (g_ds_stop_line_.g_ds_stop)
DM_LINE(_Atomic int, g_ds_inflight, 0);
#define g_ds_inflight (g_ds_inflight_line_.g_ds_inflight)
DM_LINE(_Atomic int, g_ds_force_idr, 1);
#define g_ds_force_idr (g_ds_force_idr_line_.g_ds_force_idr)
DM_LINE(_Atomic uint32_t, g_ds_peer_mask, 0);
#define g_ds_peer_mask (g_ds_peer_mask_line_.g_ds_peer_mask)
DM_LINE(_Atomic uint64_t, g_ds_last_acq_ns, 0);
#define g_ds_last_acq_ns (g_ds_last_acq_ns_line_.g_ds_last_acq_ns)
DM_LINE(_Atomic int, g_ds_tx_queued, 0);
#define g_ds_tx_queued (g_ds_tx_queued_line_.g_ds_tx_queued)
DM_LINE(_Atomic uint32_t, g_st_acq, 0);
#define g_st_acq (g_st_acq_line_.g_st_acq)
DM_LINE(_Atomic uint32_t, g_st_drop_ring, 0);
#define g_st_drop_ring (g_st_drop_ring_line_.g_st_drop_ring)
DM_LINE(_Atomic uint32_t, g_st_enc, 0);
#define g_st_enc (g_st_enc_line_.g_st_enc)
DM_LINE(_Atomic uint32_t, g_st_idrs, 0);
#define g_st_idrs (g_st_idrs_line_.g_st_idrs)
DM_LINE(_Atomic uint64_t, g_st_vt_us_sum, 0);
#define g_st_vt_us_sum (g_st_vt_us_sum_line_.g_st_vt_us_sum)
DM_LINE(_Atomic uint32_t, g_st_vt_us_max, 0);
#define g_st_vt_us_max (g_st_vt_us_max_line_.g_st_vt_us_max)
DM_LINE(_Atomic uint32_t, g_ds_frame_id, 0);
#define g_ds_frame_id (g_ds_frame_id_line_.g_ds_frame_id)
DM_LINE(_Atomic uint32_t, g_ds_audio_seq, 0);
#define g_ds_audio_seq (g_ds_audio_seq_line_.g_ds_audio_seq)
DM_LINE(_Atomic int, g_ds_cur_bitrate, 15000000);
#define g_ds_cur_bitrate (g_ds_cur_bitrate_line_.g_ds_cur_bitrate)
DM_LINE(_Atomic uint64_t, g_ds_good_since_ns, 0);
#define g_ds_good_since_ns (g_ds_good_since_ns_line_.g_ds_good_since_ns)
DM_LINE(_Atomic uint64_t, g_ds_last_br_change_ns, 0);
#define g_ds_last_br_change_ns (g_ds_last_br_change_ns_line_.g_ds_last_br_change_ns)
DM_LINE(_Atomic uint64_t, g_ds_last_idr_ns, 0);
#define g_ds_last_idr_ns (g_ds_last_idr_ns_line_.g_ds_last_idr_ns)
DM_LINE(_Atomic uint64_t, g_ds_loss_boost_until_ns, 0);
#define g_ds_loss_boost_until_ns (g_ds_loss_boost_until_ns_line_.g_ds_loss_boost_until_ns)
DM_LINE(_Atomic uint64_t, g_ds_last_ecn_trim_ns, 0);
#define g_ds_last_ecn_trim_ns (g_ds_last_ecn_trim_ns_line_.g_ds_last_ecn_trim_ns)

static uint8_t g_stun_txid[12];
static _Atomic int g_stun_txid_valid = 0;
static _Atomic int g_stun_resolved = 0;
static pthread_mutex_t g_stun_mu = PTHREAD_MUTEX_INITIALIZER;

// MPSC stereo PCM16 audio ring (os_unfair_lock guards concurrent multi-AudioOut taps)
static int16_t g_aud_ring[DS_AUD_RING_FRAMES * 2];
static os_unfair_lock g_aud_tap_lk = OS_UNFAIR_LOCK_INIT;
static dispatch_semaphore_t g_aud_sem;
static dispatch_once_t g_aud_sem_once;
static _Atomic int g_aud_waiter = 0;
DM_LINE(_Atomic uint64_t, g_aud_wr, 0);
#define g_aud_wr (g_aud_wr_line_.g_aud_wr)
DM_LINE(_Atomic uint64_t, g_aud_rd, 0);
#define g_aud_rd (g_aud_rd_line_.g_aud_rd)

static dispatch_semaphore_t ds_aud_sem(void) {
    dispatch_once(&g_aud_sem_once, ^{
        g_aud_sem = dispatch_semaphore_create(0);
    });
    return g_aud_sem;
}

typedef struct {
    uint8_t key[DM_STREAM_KEY_LEN];
    int active;
    struct sockaddr_storage addr;
    socklen_t addr_len;
    uint64_t tx_seq;
    dm_stream_replay_win rx_replay;
    uint64_t last_rx_ns;
    uint64_t last_zero_fb_idr_ns;
    uint32_t last_loss_ppm;
    uint32_t last_rtt_us;
    uint32_t last_ecn_ce_permille;
    int      supports_rs_fec;
} ds_peer_t;

static int g_sock = -1;
static int g_sock_v6 = 0;
static pthread_rwlock_t g_sock_rw = PTHREAD_RWLOCK_INITIALIZER;
static pthread_mutex_t g_peer_mu = PTHREAD_MUTEX_INITIALIZER;
static ds_peer_t g_peers[DM_STREAM_MAX_PEERS];

static pthread_mutex_t g_vt_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_pool_mu = PTHREAD_MUTEX_INITIALIZER;
static dispatch_queue_t g_vt_encode_q = nil;
static dispatch_queue_t g_tx_q = nil;
static dispatch_queue_t g_punch_q = nil;
static uint64_t g_st_bytes_sum = 0;
static uint32_t g_st_bytes_max = 0;
static uint64_t g_st_tx_us_sum = 0;
static uint32_t g_st_tx_us_max = 0;
static uint32_t g_st_tx_cnt = 0;
static uint64_t g_st_last_log_ns = 0;

typedef struct {
    uint32_t pts_us;
    int is_key;
    uint16_t stream_flags;
    size_t len;
    size_t cfg_len;
    uint8_t cfg_buf[DM_STREAM_MAX_PACKET - DM_STREAM_HDR_LEN - DM_STREAM_TAG_LEN];
    uint8_t data[];
} ds_tx_job_t;

static inline void ds_atomic_max_u32(_Atomic uint32_t *target, uint32_t val) {
    uint32_t cur = atomic_load_explicit(target, memory_order_relaxed);
    while (val > cur && !atomic_compare_exchange_weak_explicit(
               target, &cur, val, memory_order_relaxed, memory_order_relaxed)) {
    }
}
static os_unfair_lock g_pend_lk = OS_UNFAIR_LOCK_INIT;
static ds_metal_ticket_t *g_pend_ring[2] = { NULL, NULL };
static int g_pend_count = 0;
static int g_enc_busy = 0;
static VTCompressionSessionRef g_vt = NULL;
static int g_vt_w = 0, g_vt_h = 0;
DM_LINE(_Atomic int, g_ds_want_10bit, 0);
#define g_ds_want_10bit (g_ds_want_10bit_line_.g_ds_want_10bit)
DM_LINE(_Atomic uint8_t, g_ds_codec_id, 0);
#define g_ds_codec_id (g_ds_codec_id_line_.g_ds_codec_id)
DM_LINE(_Atomic int, g_ds_is_10bit, 0);
#define g_ds_is_10bit (g_ds_is_10bit_line_.g_ds_is_10bit)
DM_LINE(_Atomic int, g_ds_hdr, 0);
#define g_ds_hdr (g_ds_hdr_line_.g_ds_hdr)
DM_LINE(_Atomic int, g_ds_width, 0);
#define g_ds_width (g_ds_width_line_.g_ds_width)
DM_LINE(_Atomic int, g_ds_height, 0);
#define g_ds_height (g_ds_height_line_.g_ds_height)
static CVPixelBufferPoolRef g_pool = NULL;
static CVMetalTextureCacheRef g_tex_cache = NULL;
static uint32_t g_tex_cache_flush_ctr = 0;
static int g_pool_w = 0, g_pool_h = 0, g_pool_10bit = 0;
static uint64_t g_t0_ns = 0;

static pthread_t g_rx_thread;
static int g_rx_started = 0;
static pthread_t g_aud_thread;
static int g_aud_started = 0;
static pthread_t g_stun_thread;
static int g_stun_started = 0;

static uint64_t ds_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static uint32_t ds_pts_us(uint64_t now_ns) {
    if (now_ns <= g_t0_ns) return 0u;
    return (uint32_t)((now_ns - g_t0_ns) / 1000ULL);
}

static int ds_hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int ds_parse_hex_key(const char *hex, uint8_t out[DM_STREAM_KEY_LEN]) {
    if (!hex || strlen(hex) != DM_STREAM_KEY_LEN * 2) return 0;
    for (int i = 0; i < DM_STREAM_KEY_LEN; i++) {
        int hi = ds_hex_val(hex[i * 2]);
        int lo = ds_hex_val(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return 0;
        out[i] = (uint8_t)((hi << 4) | lo);
    }
    return 1;
}

static inline int ds_has_active_peer(void) {
    return atomic_load_explicit(&g_ds_peer_mask, memory_order_acquire) != 0u;
}

static uint32_t ds_update_pad_players_locked(void) {
    uint32_t peer_mask = 0u;
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        if (g_peers[s].active) peer_mask |= (1u << s);
    }
    atomic_store_explicit(&g_ds_peer_mask, peer_mask, memory_order_release);
    return (g_cfg.host_p1 ? 1u : 0u) | peer_mask;
}

static void ds_sendto_with_retry_locked(const uint8_t *wire, size_t n,
                                        const struct sockaddr_storage *peer, socklen_t plen_addr) {
    // Caller holds pthread_rwlock_rdlock(&g_sock_rw).
    if (g_sock < 0 || !ds_has_active_peer()) return;
    ssize_t sent = sendto(g_sock, wire, n, 0, (const struct sockaddr *)peer, plen_addr);
    if (sent < 0 && (errno == ENOBUFS || errno == EAGAIN || errno == EWOULDBLOCK)) {
        pthread_rwlock_unlock(&g_sock_rw);
        struct timespec ts = { 0, 200000 }; // 200 us drain on macOS XNU Wi-Fi TX queue full
        nanosleep(&ts, NULL);
        pthread_rwlock_rdlock(&g_sock_rw);
        if (g_sock >= 0 && ds_has_active_peer()) {
            (void)sendto(g_sock, wire, n, 0, (const struct sockaddr *)peer, plen_addr);
        }
    }
}

static void ds_send_packet_to_slot(int slot, uint8_t pkt_type, uint16_t flags,
                                   const uint8_t *payload, size_t plen) {
    if (slot < 0 || slot >= (int)DM_STREAM_MAX_PEERS) return;
    if (plen > DM_STREAM_MAX_PACKET - DM_STREAM_HDR_LEN - DM_STREAM_TAG_LEN) return;
    if (!ds_has_active_peer()) return;
    struct sockaddr_storage peer;
    socklen_t plen_addr = 0;
    uint8_t key[DM_STREAM_KEY_LEN];
    uint64_t seq = 0;

    pthread_mutex_lock(&g_peer_mu);
    if (g_peers[slot].active && g_peers[slot].addr_len > 0) {
        memcpy(&peer, &g_peers[slot].addr, g_peers[slot].addr_len);
        plen_addr = g_peers[slot].addr_len;
        memcpy(key, g_peers[slot].key, DM_STREAM_KEY_LEN);
        seq = g_peers[slot].tx_seq++;
        if (seq == 0) seq = g_peers[slot].tx_seq++;
    }
    pthread_mutex_unlock(&g_peer_mu);

    if (plen_addr == 0 || seq == 0) return;

    pthread_rwlock_rdlock(&g_sock_rw);
    if (g_sock < 0 || !ds_has_active_peer()) {
        dm_stream_memzero(key, sizeof key);
        pthread_rwlock_unlock(&g_sock_rw);
        return;
    }
    uint8_t wire[DM_STREAM_MAX_PACKET];
    size_t n = dm_stream_pack(key, DM_STREAM_DIR_H2C, pkt_type, flags, seq, payload, plen, wire, sizeof wire);
    dm_stream_memzero(key, sizeof key);
    if (n > 0) {
        ds_sendto_with_retry_locked(wire, n, &peer, plen_addr);
    }
    pthread_rwlock_unlock(&g_sock_rw);
}

typedef struct {
    int valid;
    struct sockaddr_storage addr;
    socklen_t addr_len;
    uint8_t key[DM_STREAM_KEY_LEN];
    uint64_t seq;
} ds_peer_snap_t;

static void ds_send_packet(uint8_t pkt_type, uint16_t flags, const uint8_t *payload, size_t plen) {
    if (!ds_has_active_peer()) return;
    if (plen > DM_STREAM_MAX_PACKET - DM_STREAM_HDR_LEN - DM_STREAM_TAG_LEN) return;

    ds_peer_snap_t snaps[DM_STREAM_MAX_PEERS];
    memset(snaps, 0, sizeof snaps);

    pthread_mutex_lock(&g_peer_mu);
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        if (g_peers[s].active && g_peers[s].addr_len > 0) {
            snaps[s].valid = 1;
            memcpy(&snaps[s].addr, &g_peers[s].addr, g_peers[s].addr_len);
            snaps[s].addr_len = g_peers[s].addr_len;
            memcpy(snaps[s].key, g_peers[s].key, DM_STREAM_KEY_LEN);
            snaps[s].seq = g_peers[s].tx_seq++;
            if (snaps[s].seq == 0) snaps[s].seq = g_peers[s].tx_seq++;
        }
    }
    pthread_mutex_unlock(&g_peer_mu);

    uint8_t wire[DM_STREAM_MAX_PACKET];
    pthread_rwlock_rdlock(&g_sock_rw);
    if (g_sock < 0 || !ds_has_active_peer()) {
        pthread_rwlock_unlock(&g_sock_rw);
        for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
            if (snaps[s].valid) dm_stream_memzero(snaps[s].key, sizeof snaps[s].key);
        }
        return;
    }
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        if (!snaps[s].valid) continue;
        size_t n = dm_stream_pack(snaps[s].key, DM_STREAM_DIR_H2C, pkt_type, flags, snaps[s].seq,
                                  payload, plen, wire, sizeof wire);
        dm_stream_memzero(snaps[s].key, sizeof snaps[s].key);
        if (n > 0) {
            ds_sendto_with_retry_locked(wire, n, &snaps[s].addr, snaps[s].addr_len);
        }
    }
    pthread_rwlock_unlock(&g_sock_rw);
}

static size_t ds_build_video_config(CMFormatDescriptionRef fmt, uint8_t *out_buf, size_t cap) {
    if (!fmt || !out_buf || cap == 0) return 0;
    uint8_t codec_id = atomic_load_explicit(&g_ds_codec_id, memory_order_acquire);
    int is_10bit = atomic_load_explicit(&g_ds_is_10bit, memory_order_acquire);
    int hdr = atomic_load_explicit(&g_ds_hdr, memory_order_acquire);
    dm_stream_video_config cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.codec = codec_id;
    cfg.width = (uint16_t)atomic_load_explicit(&g_ds_width, memory_order_acquire);
    cfg.height = (uint16_t)atomic_load_explicit(&g_ds_height, memory_order_acquire);
    cfg.fps = (uint16_t)g_cfg.fps;
    cfg.flags = (uint8_t)((is_10bit ? DM_SFLAG_10BIT : 0u) | (hdr ? DM_SFLAG_HDR10 : 0u));

    uint8_t av1c_fallback[4];
    if (codec_id == DM_SCODEC_HEVC) {
        size_t count = 0;
        if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL) == noErr) {
            if (count > DM_STREAM_MAX_PARAM_SETS) count = DM_STREAM_MAX_PARAM_SETS;
            for (size_t i = 0; i < count; i++) {
                const uint8_t *ps = NULL;
                size_t ps_len = 0;
                if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &ps_len, NULL, NULL) == noErr &&
                    ps && ps_len <= 1024) {
                    cfg.ps_data[cfg.ps_count] = ps;
                    cfg.ps_lens[cfg.ps_count] = (uint16_t)ps_len;
                    cfg.ps_count++;
                }
            }
        }
    } else if (codec_id == DM_SCODEC_H264) {
        size_t count = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL) == noErr) {
            if (count > DM_STREAM_MAX_PARAM_SETS) count = DM_STREAM_MAX_PARAM_SETS;
            for (size_t i = 0; i < count; i++) {
                const uint8_t *ps = NULL;
                size_t ps_len = 0;
                if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &ps_len, NULL, NULL) == noErr &&
                    ps && ps_len <= 1024) {
                    cfg.ps_data[cfg.ps_count] = ps;
                    cfg.ps_lens[cfg.ps_count] = (uint16_t)ps_len;
                    cfg.ps_count++;
                }
            }
        }
    } else if (codec_id == DM_SCODEC_AV1) {
        CFDictionaryRef atoms = (CFDictionaryRef)CMFormatDescriptionGetExtension(
            fmt, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
        if (atoms && CFGetTypeID(atoms) == CFDictionaryGetTypeID()) {
            CFDataRef av1c = (CFDataRef)CFDictionaryGetValue(atoms, CFSTR("av1C"));
            if (av1c && CFGetTypeID(av1c) == CFDataGetTypeID()) {
                const uint8_t *ps = CFDataGetBytePtr(av1c);
                CFIndex ps_len = CFDataGetLength(av1c);
                if (ps && ps_len > 0 && ps_len <= 1024) {
                    cfg.ps_data[0] = ps;
                    cfg.ps_lens[0] = (uint16_t)ps_len;
                    cfg.ps_count = 1;
                }
            }
        }
        if (cfg.ps_count == 0) {
            av1c_fallback[0] = 0x81u;
            av1c_fallback[1] = is_10bit ? 0x0Cu : 0x08u;
            av1c_fallback[2] = is_10bit ? 0x4Cu : 0x0Cu; // bit 6 = high_bitdepth for 10-bit 4:2:0
            av1c_fallback[3] = 0x00u;
            cfg.ps_data[0] = av1c_fallback;
            cfg.ps_lens[0] = 4;
            cfg.ps_count = 1;
        }
    }

    if (cfg.ps_count == 0) return 0;
    return dm_stream_encode_video_config(&cfg, out_buf, cap);
}

static int ds_sample_is_keyframe(CMSampleBufferRef sbuf) {
    CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sbuf, false);
    if (!arr || CFArrayGetCount(arr) == 0) return 1;
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
    if (!dict) return 1;
    CFBooleanRef not_sync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
    return (not_sync == NULL || !CFBooleanGetValue(not_sync)) ? 1 : 0;
}

static void ds_write_stun_file(const char *ip, uint16_t port) {
    if (!g_cfg.stun_file[0] || !ip || !*ip || port == 0) return;
    char tmp_path[560];
    snprintf(tmp_path, sizeof tmp_path, "%s.tmp.%d", g_cfg.stun_file, (int)getpid());
    FILE *fp = fopen(tmp_path, "w");
    if (!fp) return;
    fprintf(fp, "{\"ip\":\"%s\",\"port\":%u}\n", ip, (unsigned)port);
    fclose(fp);
    (void)rename(tmp_path, g_cfg.stun_file);
}

static void *ds_stun_probe_main(void *arg) {
    (void)arg;
    pthread_setname_np("dm-stream-stun");
    dm_thread_contain_background_io();
    if (!g_cfg.stun_enable || g_sock < 0) return NULL;
    static const struct { const char *host; const char *port; } servers[] = {
        { "stun.cloudflare.com", "3478" },
        { "stun.l.google.com",   "19302" },
    };
    uint8_t txid[12];
    arc4random_buf(txid, sizeof txid);
    pthread_mutex_lock(&g_stun_mu);
    memcpy(g_stun_txid, txid, 12);
    atomic_store_explicit(&g_stun_txid_valid, 1, memory_order_release);
    pthread_mutex_unlock(&g_stun_mu);

    for (size_t i = 0; i < sizeof(servers) / sizeof(servers[0]); i++) {
        if (atomic_load_explicit(&g_ds_stop, memory_order_acquire)) break;
        if (atomic_load_explicit(&g_stun_resolved, memory_order_acquire)) break;
        struct addrinfo *res = NULL;
        int v6 = g_sock_v6;
        if (dm_stun_resolve_addrs(v6, servers[i].host, servers[i].port, &res)) {
            if (!atomic_load_explicit(&g_ds_stop, memory_order_acquire) &&
                !atomic_load_explicit(&g_stun_resolved, memory_order_acquire)) {
                pthread_rwlock_rdlock(&g_sock_rw);
                if (g_sock >= 0) {
                    (void)dm_stun_send_resolved_on_socket(g_sock, v6, res, txid);
                }
                pthread_rwlock_unlock(&g_sock_rw);
            }
            freeaddrinfo(res);
        }
        for (int w = 0; w < 25; w++) {
            if (atomic_load_explicit(&g_ds_stop, memory_order_acquire) ||
                atomic_load_explicit(&g_stun_resolved, memory_order_acquire)) {
                break;
            }
            usleep(10000);
        }
    }
    return NULL;
}

static int ds_src_is_loopback(const struct sockaddr_storage *src) {
    if (!src) return 0;
    if (src->ss_family == AF_INET) {
        const struct sockaddr_in *s4 = (const struct sockaddr_in *)src;
        uint32_t ip = ntohl(s4->sin_addr.s_addr);
        return (ip >> 24) == 127u;
    }
    if (src->ss_family == AF_INET6) {
        const struct sockaddr_in6 *s6 = (const struct sockaddr_in6 *)src;
        if (IN6_IS_ADDR_LOOPBACK(&s6->sin6_addr)) return 1;
        if (IN6_IS_ADDR_V4MAPPED(&s6->sin6_addr)) {
            return s6->sin6_addr.s6_addr[12] == 127u;
        }
    }
    return 0;
}

static void ds_emit_encoded_frame(const uint8_t *data, size_t len, uint32_t pts_us, int is_key, uint16_t stream_flags) {
    if (!data || len == 0 || !ds_has_active_peer()) return;
    uint32_t frame_id = atomic_fetch_add_explicit(&g_ds_frame_id, 1u, memory_order_relaxed) + 1u;
    size_t max_frag = DM_STREAM_MAX_FRAG;
    uint16_t frag_count = (uint16_t)((len + max_frag - 1) / max_frag);
    if (frag_count == 0) return;

    uint16_t base_flags = (uint16_t)((is_key ? DM_SFLAG_KEYFRAME : 0u) | stream_flags);

    int any_legacy = 0;
    int any_rs = 0;
    uint32_t worst_loss = 0;
    pthread_mutex_lock(&g_peer_mu);
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        if (!g_peers[s].active) continue;
        if (g_peers[s].supports_rs_fec) any_rs = 1;
        else any_legacy = 1;
        if (g_peers[s].last_loss_ppm > worst_loss) worst_loss = g_peers[s].last_loss_ppm;
    }
    pthread_mutex_unlock(&g_peer_mu);

    int fec_n = g_cfg.fec_group;
    if (!g_cfg.fec_group_explicit) {
        fec_n = any_rs && !any_legacy ? 6 : 4;
    }
    if (fec_n < 2) fec_n = 2;
    if (fec_n > DS_MAX_FEC_GROUP) fec_n = DS_MAX_FEC_GROUP;

    int rs_parity = g_cfg.fec_parity;
    if (!g_cfg.fec_parity_explicit) {
        uint64_t now = ds_now_ns();
        uint64_t boost_until = atomic_load_explicit(&g_ds_loss_boost_until_ns, memory_order_relaxed);
        uint64_t good_since = atomic_load_explicit(&g_ds_good_since_ns, memory_order_relaxed);
        if (now < boost_until || worst_loss > 10000u) {
            rs_parity = rs_parity < 4 ? rs_parity + 1 : 4;
        } else if (worst_loss == 0u && good_since > 0 && now > good_since && now - good_since > 5000000000ULL) {
            rs_parity = 1;
        }
    }
    if (rs_parity < 1) rs_parity = 1;
    if (rs_parity > (int)DM_STREAM_RS_MAX_PARITY) rs_parity = (int)DM_STREAM_RS_MAX_PARITY;

    uint8_t pkt_buf[DM_STREAM_MAX_PACKET];
    const uint8_t *grp_ptrs[DS_MAX_FEC_GROUP];
    uint16_t grp_lens[DS_MAX_FEC_GROUP];
    uint16_t grp_start = 0;
    int grp_fill = 0;

    for (uint16_t i = 0; i < frag_count; i++) {
        size_t off = (size_t)i * max_frag;
        size_t n = len - off;
        if (n > max_frag) n = max_frag;

        dm_stream_video_frag f;
        f.frame_id = frame_id;
        f.frag_idx = i;
        f.frag_count = frag_count;
        f.pts_us = pts_us;
        f.data_len = (uint16_t)n;
        f.data = data + off;

        size_t enc = dm_stream_encode_video_frag(&f, pkt_buf, sizeof pkt_buf);
        uint16_t flags = base_flags | (i + 1 == frag_count ? DM_SFLAG_END_OF_FRAME : 0u);
        if (enc > 0) ds_send_packet(DM_SPKT_VIDEO_FRAG, flags, pkt_buf, enc);

        grp_ptrs[grp_fill] = data + off;
        grp_lens[grp_fill] = (uint16_t)n;
        grp_fill++;

        if (grp_fill == fec_n || i + 1 == frag_count) {
            if (grp_fill >= 2) {
                uint16_t grp_max_len = 0, grp_len_xor = 0;
                dm_cssc_max_xor_u16(grp_lens, (size_t)grp_fill, &grp_max_len, &grp_len_xor);
                (void)grp_len_xor;
                if (grp_max_len <= DM_STREAM_MAX_FRAG) {
                if (any_legacy || !any_rs) {
                    uint8_t parity[DM_STREAM_MAX_FRAG];
                    uint16_t parity_len = 0, len_xor = 0;
                    dm_stream_fec_xor_encode(grp_ptrs, grp_lens, grp_fill, parity, &parity_len, &len_xor);
                    dm_stream_video_fec fec;
                    fec.frame_id = frame_id;
                    fec.group_start = grp_start;
                    fec.group_count = (uint16_t)grp_fill;
                    fec.len_xor = len_xor;
                    fec.parity_len = parity_len;
                    fec.parity = parity;
                    size_t fenc = dm_stream_encode_video_fec(&fec, pkt_buf, sizeof pkt_buf);
                    if (fenc > 0) ds_send_packet(DM_SPKT_VIDEO_FEC, base_flags, pkt_buf, fenc);
                }
                if (any_rs) {
                    uint8_t rs_bufs[DM_STREAM_RS_MAX_PARITY][DM_STREAM_MAX_FRAG + 2];
                    uint8_t *rs_ptrs[DM_STREAM_RS_MAX_PARITY];
                    for (int r = 0; r < rs_parity; r++) rs_ptrs[r] = rs_bufs[r];
                    uint16_t shard_len = 0;
                    if (dm_stream_fec_rs_encode(grp_ptrs, grp_lens, grp_fill, rs_parity, rs_ptrs, &shard_len)) {
                        for (int r = 0; r < rs_parity; r++) {
                            dm_stream_video_fec_rs fec_rs;
                            fec_rs.frame_id = frame_id;
                            fec_rs.group_start = grp_start;
                            fec_rs.group_count = (uint8_t)grp_fill;
                            fec_rs.parity_idx = (uint8_t)r;
                            fec_rs.parity_count = (uint8_t)rs_parity;
                            fec_rs.reserved = 0u;
                            fec_rs.shard_len = shard_len;
                            fec_rs.parity = rs_bufs[r];
                            size_t fenc = dm_stream_encode_video_fec_rs(&fec_rs, pkt_buf, sizeof pkt_buf);
                            if (fenc > 0) ds_send_packet(DM_SPKT_VIDEO_FEC_RS, base_flags, pkt_buf, fenc);
                        }
                    }
                }
                }
            }
            grp_start = (uint16_t)(i + 1);
            grp_fill = 0;
        }
        // Only gently pace giant keyframes (>48 frags); normal P-frames transmit at full wire speed without nanosleep coalescing stalls.
        if (frag_count > 48 && ((i + 1) & 7u) == 0 && (i + 1) < frag_count) {
            struct timespec ts = { 0, 80000 }; // 80 us per 8 packets
            nanosleep(&ts, NULL);
        }
    }
}

static void ds_vt_callback(void *refcon, void *source_refcon, OSStatus status,
                           VTEncodeInfoFlags flags, CMSampleBufferRef sbuf) {
    (void)refcon; (void)flags;
    uint64_t pts_ns = (uint64_t)(uintptr_t)source_refcon;
    if (status != noErr || !sbuf) return;
    if (!CMSampleBufferDataIsReady(sbuf)) return;

    int is_key = ds_sample_is_keyframe(sbuf);
    if (is_key) {
        atomic_fetch_add_explicit(&g_st_idrs, 1u, memory_order_relaxed);
    } else if (atomic_load_explicit(&g_ds_tx_queued, memory_order_relaxed) > 4) {
        atomic_fetch_add_explicit(&g_st_drop_ring, 1u, memory_order_relaxed);
        return;
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
    if (!bb) return;
    size_t full_len = CMBlockBufferGetDataLength(bb);
    if (full_len == 0 || full_len > (8u << 20)) return;

    dispatch_queue_t txq = g_tx_q;
    if (!txq) return;

    ds_tx_job_t *job = (ds_tx_job_t *)malloc(sizeof(*job) + full_len);
    if (!job) return;
    uint16_t stream_flags = (uint16_t)((atomic_load_explicit(&g_ds_is_10bit, memory_order_acquire) ? DM_SFLAG_10BIT : 0u) |
                                       (atomic_load_explicit(&g_ds_hdr, memory_order_acquire) ? DM_SFLAG_HDR10 : 0u));
    job->pts_us = ds_pts_us(pts_ns);
    job->is_key = is_key;
    job->stream_flags = stream_flags;
    job->len = full_len;
    job->cfg_len = 0;

    if (is_key) {
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sbuf);
        job->cfg_len = ds_build_video_config(fmt, job->cfg_buf, sizeof job->cfg_buf);
    }

    size_t contig_len = 0;
    size_t total_len = 0;
    char *raw = NULL;
    if (CMBlockBufferGetDataPointer(bb, 0, &contig_len, &total_len, &raw) == noErr &&
        raw && total_len == full_len && contig_len >= full_len) {
        memcpy(job->data, raw, full_len);
    } else if (CMBlockBufferCopyDataBytes(bb, 0, full_len, job->data) != noErr) {
        free(job);
        return;
    }

    atomic_fetch_add_explicit(&g_ds_tx_queued, 1, memory_order_relaxed);
    dispatch_async(txq, ^{
        if (!atomic_load_explicit(&g_ds_stop, memory_order_acquire) &&
            ds_has_active_peer()) {
            uint64_t t0 = ds_now_ns();
            if (job->is_key && job->cfg_len > 0) {
                // Send VIDEO_CONFIG twice per keyframe so a single lost Wi-Fi packet cannot stall decoding.
                ds_send_packet(DM_SPKT_VIDEO_CONFIG, job->stream_flags, job->cfg_buf, job->cfg_len);
                ds_send_packet(DM_SPKT_VIDEO_CONFIG, job->stream_flags, job->cfg_buf, job->cfg_len);
            }
            ds_emit_encoded_frame(job->data, job->len, job->pts_us, job->is_key, job->stream_flags);
            uint64_t now = ds_now_ns();
            uint32_t tx_us = (uint32_t)((now - t0) / 1000ULL);
            uint32_t bytes = (uint32_t)job->len;
            g_st_tx_us_sum += tx_us;
            if (tx_us > g_st_tx_us_max) g_st_tx_us_max = tx_us;
            g_st_bytes_sum += bytes;
            if (bytes > g_st_bytes_max) g_st_bytes_max = bytes;
            g_st_tx_cnt++;

            if (g_st_last_log_ns == 0) g_st_last_log_ns = now;
            if (now - g_st_last_log_ns >= 2000000000ULL) {
                uint32_t acq = atomic_exchange_explicit(&g_st_acq, 0u, memory_order_relaxed);
                uint32_t enc = atomic_exchange_explicit(&g_st_enc, 0u, memory_order_relaxed);
                uint32_t drp = atomic_exchange_explicit(&g_st_drop_ring, 0u, memory_order_relaxed);
                uint32_t idr = atomic_exchange_explicit(&g_st_idrs, 0u, memory_order_relaxed);
                uint64_t vt_sum = atomic_exchange_explicit(&g_st_vt_us_sum, 0ULL, memory_order_relaxed);
                uint32_t vt_max = atomic_exchange_explicit(&g_st_vt_us_max, 0u, memory_order_relaxed);
                double vt_avg_ms = enc > 0 ? ((double)vt_sum / (double)enc) / 1000.0 : 0.0;
                double vt_max_ms = (double)vt_max / 1000.0;
                double tx_avg_ms = g_st_tx_cnt > 0 ? ((double)g_st_tx_us_sum / (double)g_st_tx_cnt) / 1000.0 : 0.0;
                double tx_max_ms = (double)g_st_tx_us_max / 1000.0;
                double kb_avg = g_st_tx_cnt > 0 ? ((double)g_st_bytes_sum / (double)g_st_tx_cnt) / 1024.0 : 0.0;
                double kb_max = (double)g_st_bytes_max / 1024.0;
                fprintf(stderr, "[dm_stream] stats (2s): acq=%u enc=%u drop_ring=%u idr=%u | vt=%.1f/%.1fms tx=%.1f/%.1fms | kb=%.1f/%.1f\n",
                        acq, enc, drp, idr, vt_avg_ms, vt_max_ms, tx_avg_ms, tx_max_ms, kb_avg, kb_max);
                g_st_tx_us_sum = 0;
                g_st_tx_us_max = 0;
                g_st_bytes_sum = 0;
                g_st_bytes_max = 0;
                g_st_tx_cnt = 0;
                g_st_last_log_ns = now;
            }
        }
        free(job);
        atomic_fetch_sub_explicit(&g_ds_tx_queued, 1, memory_order_release);
    });
}

static int ds_try_create_vt(CMVideoCodecType codec, CFStringRef profile_level, int require_hw,
                            int width, int height, int fps, int bitrate_bps, int use_hdr,
                            VTCompressionSessionRef *out_sess) {
    NSMutableDictionary *spec = [NSMutableDictionary dictionary];
#if TARGET_OS_OSX
    if (require_hw) {
        spec[(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = @YES;
    } else {
        spec[(__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = @YES;
    }
#else
    (void)require_hw;
#endif
    VTCompressionSessionRef sess = NULL;
    OSStatus st = VTCompressionSessionCreate(
        NULL, width, height, codec,
        (__bridge CFDictionaryRef)spec,
        NULL, NULL, ds_vt_callback, NULL, &sess);
    if (st != noErr || !sess) return 0;

    VTSessionSetProperty(sess, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
    int max_delay = 0;
    CFNumberRef delay_num = CFNumberCreate(NULL, kCFNumberIntType, &max_delay);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_MaxFrameDelayCount, delay_num);
    CFRelease(delay_num);
    if (profile_level) {
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_ProfileLevel, profile_level);
    }
    int max_gop = 7200; // 120 s @ 60 fps (VideoToolbox treats 0 as default 2-second GOP)
    CFNumberRef gop_num = CFNumberCreate(NULL, kCFNumberIntType, &max_gop);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_MaxKeyFrameInterval, gop_num);
    CFRelease(gop_num);
    double max_gop_sec = 120.0;
    CFNumberRef gop_sec_num = CFNumberCreate(NULL, kCFNumberDoubleType, &max_gop_sec);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, gop_sec_num);
    CFRelease(gop_sec_num);

    CFNumberRef br_num = CFNumberCreate(NULL, kCFNumberIntType, &bitrate_bps);
    if (VTSessionSetProperty(sess, kVTCompressionPropertyKey_ConstantBitRate, br_num) != noErr) {
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_AverageBitRate, br_num);
    } else {
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_AverageBitRate, br_num);
    }
    CFRelease(br_num);

    // Tight 100 ms VBV window + MinAllowedFrameQP prevents 500 KB - 1 MB IDR spikes over Wi-Fi.
    long long win_bytes = (long long)bitrate_bps / 8LL / 8LL;
    if (win_bytes < 49152LL) win_bytes = 49152LL;
    NSArray *limits = @[ @(win_bytes), @0.1 ];
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limits);

    int min_qp = 20;
    CFNumberRef qp_num = CFNumberCreate(NULL, kCFNumberIntType, &min_qp);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_MinAllowedFrameQP, qp_num);
    CFRelease(qp_num);

    CFNumberRef fps_num = CFNumberCreate(NULL, kCFNumberIntType, &fps);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_ExpectedFrameRate, fps_num);
    CFRelease(fps_num);

    if (use_hdr) {
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020);
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020);
    } else {
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
        VTSessionSetProperty(sess, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    }

    VTCompressionSessionPrepareToEncodeFrames(sess);
    *out_sess = sess;
    return 1;
}

static int ds_ensure_vt_locked(int width, int height) {
    if (g_vt && g_vt_w == width && g_vt_h == height) return 1;
    if (g_vt) {
        VTCompressionSessionInvalidate(g_vt);
        CFRelease(g_vt);
        g_vt = NULL;
        g_vt_w = g_vt_h = 0;
    }
    VTCompressionSessionRef sess = NULL;
    if (!strcmp(g_cfg.codec_req, "av1") || !strcmp(g_cfg.codec_req, "auto")) {
        if (ds_try_create_vt(kCMVideoCodecType_AV1, NULL, 1,
                             width, height, g_cfg.fps, g_cfg.bitrate_bps, g_cfg.hdr, &sess)) {
            g_cfg.codec_id = DM_SCODEC_AV1;
            g_cfg.is_10bit = 1;
        } else if (!strcmp(g_cfg.codec_req, "av1")) {
            static int av1_fallback_logged = 0;
            if (!av1_fallback_logged) {
                av1_fallback_logged = 1;
                fprintf(stderr, "[dm_stream] hardware AV1 encoder unavailable on this Mac; negotiating 10-bit HEVC Main10\n");
            }
        }
    }
    int want_10bit_first = (g_cfg.hdr != 0 || !strcmp(g_cfg.codec_req, "hevc10") ||
                            !strcmp(g_cfg.codec_req, "av1") || !strcmp(g_cfg.codec_req, "auto"));
    int try_hevc = (!strcmp(g_cfg.codec_req, "auto") || !strcmp(g_cfg.codec_req, "hevc") ||
                    !strcmp(g_cfg.codec_req, "hevc10") || !strcmp(g_cfg.codec_req, "av1") || g_cfg.hdr);

    if (!sess && try_hevc && want_10bit_first) {
        if (ds_try_create_vt(kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main10_AutoLevel, 1,
                             width, height, g_cfg.fps, g_cfg.bitrate_bps, g_cfg.hdr, &sess)) {
            g_cfg.codec_id = DM_SCODEC_HEVC;
            g_cfg.is_10bit = 1;
        }
    }
    if (!sess && try_hevc) {
        if (ds_try_create_vt(kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main_AutoLevel, 1,
                             width, height, g_cfg.fps, g_cfg.bitrate_bps, 0, &sess)) {
            g_cfg.codec_id = DM_SCODEC_HEVC;
            g_cfg.is_10bit = 0;
        }
    }
    if (!sess && try_hevc && !want_10bit_first) {
        if (ds_try_create_vt(kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main10_AutoLevel, 1,
                             width, height, g_cfg.fps, g_cfg.bitrate_bps, g_cfg.hdr, &sess)) {
            g_cfg.codec_id = DM_SCODEC_HEVC;
            g_cfg.is_10bit = 1;
        }
    }
    if (!sess) {
        if (ds_try_create_vt(kCMVideoCodecType_H264, kVTProfileLevel_H264_High_AutoLevel, 0,
                             width, height, g_cfg.fps, g_cfg.bitrate_bps, 0, &sess)) {
            g_cfg.codec_id = DM_SCODEC_H264;
            g_cfg.is_10bit = 0;
        }
    }
    if (!sess) return 0;
    int eff_hdr = (g_cfg.hdr && g_cfg.is_10bit) ? 1 : 0;
    if (g_cfg.hdr && !eff_hdr) {
        fprintf(stderr, "[dm_stream] HDR10 requires 10-bit encoder; downgrading to 8-bit SDR signaling\n");
    }
    g_vt = sess;
    g_vt_w = width;
    g_vt_h = height;
    g_cfg.width = width;
    g_cfg.height = height;
    atomic_store_explicit(&g_ds_codec_id, g_cfg.codec_id, memory_order_release);
    atomic_store_explicit(&g_ds_is_10bit, g_cfg.is_10bit, memory_order_release);
    atomic_store_explicit(&g_ds_hdr, eff_hdr, memory_order_release);
    atomic_store_explicit(&g_ds_width, width, memory_order_release);
    atomic_store_explicit(&g_ds_height, height, memory_order_release);
    atomic_store_explicit(&g_ds_want_10bit, g_cfg.is_10bit, memory_order_release);
    atomic_store_explicit(&g_ds_force_idr, 1, memory_order_release);
    fprintf(stderr, "[dm_stream] encoder ready: codec=%u (%dx%d @ %d fps, %d kbps, 10bit=%d, hdr=%d)\n",
            (unsigned)g_cfg.codec_id, width, height, g_cfg.fps, g_cfg.bitrate_bps / 1000,
            g_cfg.is_10bit, eff_hdr);
    return 1;
}

static int ds_ensure_pool_locked(void *mtl_device, int width, int height, int is_10bit) {
    if (g_pool && g_tex_cache && g_pool_w == width && g_pool_h == height && g_pool_10bit == is_10bit) {
        return 1;
    }
    if (g_pool) { CVPixelBufferPoolRelease(g_pool); g_pool = NULL; }
    if (g_tex_cache) { CFRelease(g_tex_cache); g_tex_cache = NULL; }

    OSType pix_fmt = is_10bit ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA;
    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(pix_fmt),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    NSDictionary *pool_attrs = @{
        (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @6,
    };
    if (CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)pool_attrs,
                                (__bridge CFDictionaryRef)attrs, &g_pool) != kCVReturnSuccess || !g_pool) {
        return 0;
    }
    id<MTLDevice> dev = (__bridge id<MTLDevice>)mtl_device;
    if (CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &g_tex_cache) != kCVReturnSuccess || !g_tex_cache) {
        CVPixelBufferPoolRelease(g_pool);
        g_pool = NULL;
        return 0;
    }
    g_pool_w = width;
    g_pool_h = height;
    g_pool_10bit = is_10bit;
    return 1;
}

// ---- AudioToolbox Opus 48 kHz Encoder Thread ----

typedef struct {
    const int16_t *pcm;
    uint32_t frames;
    uint32_t consumed;
} ds_opus_in_ctx;

static OSStatus ds_opus_input_proc(AudioConverterRef conv, UInt32 *io_num_packets,
                                   AudioBufferList *io_data,
                                   AudioStreamPacketDescription **out_desc,
                                   void *user_data) {
    (void)conv; (void)out_desc;
    ds_opus_in_ctx *ctx = (ds_opus_in_ctx *)user_data;
    uint32_t avail = ctx->frames - ctx->consumed;
    if (avail == 0) {
        *io_num_packets = 0;
        io_data->mBuffers[0].mData = NULL;
        io_data->mBuffers[0].mDataByteSize = 0;
        return DS_OPUS_NEED_MORE; // Never return noErr with 0 packets (signals permanent EOF to AudioConverter)
    }
    uint32_t take = *io_num_packets;
    if (take > avail) take = avail;
    io_data->mBuffers[0].mData = (void *)(ctx->pcm + (size_t)ctx->consumed * 2);
    io_data->mBuffers[0].mDataByteSize = take * 4u;
    io_data->mBuffers[0].mNumberChannels = 2;
    ctx->consumed += take;
    *io_num_packets = take;
    return noErr;
}

static void *ds_audio_main(void *arg) {
    (void)arg;
    pthread_setname_np("dm-stream-audio");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    AudioStreamBasicDescription in_fmt = {
        .mSampleRate = DS_AUD_RATE,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 16,
    };
    AudioStreamBasicDescription out_fmt = {
        .mSampleRate = DS_AUD_RATE,
        .mFormatID = kAudioFormatOpus,
        .mFramesPerPacket = DS_AUD_FRAME_CHUNK,
        .mChannelsPerFrame = 2,
    };
    AudioConverterRef conv = NULL;
    int use_opus = (AudioConverterNew(&in_fmt, &out_fmt, &conv) == noErr && conv != NULL);
    if (use_opus) {
        UInt32 br = 128000;
        AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, sizeof br, &br);
    }

    int16_t pcm[DS_AUD_FRAME_CHUNK * 2];
    uint8_t opus_buf[1024];
    uint8_t pkt_buf[DM_STREAM_MAX_PACKET];

    dispatch_semaphore_t asem = ds_aud_sem();
    while (!atomic_load_explicit(&g_ds_stop, memory_order_acquire)) {
        uint64_t wr = atomic_load_explicit(&g_aud_wr, memory_order_acquire);
        uint64_t rd = atomic_load_explicit(&g_aud_rd, memory_order_relaxed);
        if (wr - rd < DS_AUD_FRAME_CHUNK) {
            atomic_store_explicit(&g_aud_waiter, 1, memory_order_seq_cst);
            if (atomic_load_explicit(&g_ds_stop, memory_order_acquire)) {
                atomic_store_explicit(&g_aud_waiter, 0, memory_order_relaxed);
                break;
            }
            wr = atomic_load_explicit(&g_aud_wr, memory_order_seq_cst);
            if (wr - rd < DS_AUD_FRAME_CHUNK) {
                dispatch_semaphore_wait(asem, DISPATCH_TIME_FOREVER);
            }
            atomic_store_explicit(&g_aud_waiter, 0, memory_order_relaxed);
            continue;
        }
        // Keep audio latency tight: trim backlog above 60 ms back to 20 ms.
        if (wr - rd > 3 * DS_AUD_FRAME_CHUNK) {
            rd = wr - DS_AUD_FRAME_CHUNK;
            atomic_store_explicit(&g_aud_rd, rd, memory_order_relaxed);
        }
        for (uint32_t i = 0; i < DS_AUD_FRAME_CHUNK; i++) {
            size_t idx = (size_t)((rd + i) & (DS_AUD_RING_FRAMES - 1)) * 2;
            pcm[i * 2 + 0] = g_aud_ring[idx + 0];
            pcm[i * 2 + 1] = g_aud_ring[idx + 1];
        }
        atomic_store_explicit(&g_aud_rd, rd + DS_AUD_FRAME_CHUNK, memory_order_release);

        if (!ds_has_active_peer()) continue;

        if (use_opus) {
            uint32_t aseq = atomic_fetch_add_explicit(&g_ds_audio_seq, 1u, memory_order_relaxed) + 1u;
            uint32_t pts = ds_pts_us(ds_now_ns());
            ds_opus_in_ctx ictx = { pcm, DS_AUD_FRAME_CHUNK, 0 };
            AudioBufferList abl;
            abl.mNumberBuffers = 1;
            abl.mBuffers[0].mNumberChannels = 2;
            abl.mBuffers[0].mData = opus_buf;
            abl.mBuffers[0].mDataByteSize = sizeof opus_buf;
            UInt32 num_pkts = 1;
            AudioStreamPacketDescription pdesc = {0};
            OSStatus st = AudioConverterFillComplexBuffer(conv, ds_opus_input_proc, &ictx, &num_pkts, &abl, &pdesc);
            uint32_t opus_bytes = pdesc.mDataByteSize > 0 ? pdesc.mDataByteSize : abl.mBuffers[0].mDataByteSize;
            if ((st == noErr || st == DS_OPUS_NEED_MORE) && num_pkts > 0 && opus_bytes > 0 && opus_bytes <= sizeof opus_buf) {
                dm_stream_audio_pkt ap = { aseq, pts, DS_AUD_FRAME_CHUNK, (uint16_t)opus_bytes, opus_buf };
                size_t enc = dm_stream_encode_audio(&ap, pkt_buf, sizeof pkt_buf);
                if (enc > 0) ds_send_packet(DM_SPKT_AUDIO_OPUS, 0, pkt_buf, enc);
            }
        } else {
            // Raw PCM16 fallback in 240-frame packets (960 B <= MTU; 240 frames @ 48 kHz = 5000 us)
            uint32_t base_pts = ds_pts_us(ds_now_ns());
            for (uint32_t off = 0; off < DS_AUD_FRAME_CHUNK; off += 240) {
                uint32_t n = DS_AUD_FRAME_CHUNK - off;
                if (n > 240) n = 240;
                uint32_t aseq = atomic_fetch_add_explicit(&g_ds_audio_seq, 1u, memory_order_relaxed) + 1u;
                uint32_t pts = base_pts + (uint32_t)(((uint64_t)off * 1000000ULL) / 48000ULL);
                dm_stream_audio_pkt ap = { aseq, pts, (uint16_t)n, (uint16_t)(n * 4), (const uint8_t *)(pcm + off * 2) };
                size_t enc = dm_stream_encode_audio(&ap, pkt_buf, sizeof pkt_buf);
                if (enc > 0) ds_send_packet(DM_SPKT_AUDIO_OPUS, DM_SFLAG_AUDIO_PCM, pkt_buf, enc);
            }
        }
    }

    if (conv) AudioConverterDispose(conv);
    return NULL;
}

// ---- UDP RX / Input / Feedback Thread ----

static void ds_release_slot_inputs(int slot) {
    if (slot == 0 && !g_cfg.host_p1) {
        for (int p = 0; p < (int)DM_STREAM_MAX_PEERS; p++) {
            int owned_by_other = 0;
            pthread_mutex_lock(&g_peer_mu);
            if (p != 0 && g_peers[p].active) owned_by_other = 1;
            pthread_mutex_unlock(&g_peer_mu);
            if (!owned_by_other) {
                dm_pad_set_player(p, 0, 0, 0, 0, 0);
            }
        }
        dm_touch_set(NULL, 0);
    } else if (slot >= 0 && slot < (int)DM_STREAM_MAX_PEERS) {
        dm_pad_set_player(slot, 0, 0, 0, 0, 0);
    }
}

static void ds_release_remote_inputs(void) {
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        if (s == 0 && g_cfg.host_p1) continue;
        dm_pad_set_player(s, 0, 0, 0, 0, 0);
    }
    if (!g_cfg.host_p1) {
        dm_touch_set(NULL, 0);
    }
}

static void ds_apply_adaptive_bitrate(const dm_stream_feedback_pkt *fb) {
    uint64_t now = ds_now_ns();
    uint64_t last_chg = atomic_load_explicit(&g_ds_last_br_change_ns, memory_order_relaxed);
    int cur = atomic_load_explicit(&g_ds_cur_bitrate, memory_order_relaxed);
    int target = cur;

    if (fb->flags & DM_SFB_ECN_CE) {
        uint32_t ce_permille = ((fb->flags & DM_SFB_ECN_CE_MASK) >> DM_SFB_ECN_CE_SHIFT) * 4u;
        uint64_t last_ecn = atomic_load_explicit(&g_ds_last_ecn_trim_ns, memory_order_relaxed);
        atomic_store_explicit(&g_ds_good_since_ns, 0, memory_order_relaxed);
        if (now - last_ecn > 120000000ULL) {
            int keep_pct = ce_permille >= 100u ? 90 : (ce_permille >= 20u ? 92 : 94);
            target = (int)((int64_t)cur * keep_pct / 100);
            if (target < DS_MIN_BITRATE) target = DS_MIN_BITRATE;
            atomic_store_explicit(&g_ds_last_ecn_trim_ns, now, memory_order_relaxed);
        }
    } else if (fb->loss_ppm > 20000u) {
        atomic_store_explicit(&g_ds_good_since_ns, 0, memory_order_relaxed);
        if (now - last_chg > 500000000ULL) {
            target = (int)((int64_t)cur * 80 / 100);
            if (target < DS_MIN_BITRATE) target = DS_MIN_BITRATE;
        }
    } else if (fb->rtt_us > 45000u) {
        atomic_store_explicit(&g_ds_good_since_ns, 0, memory_order_relaxed);
        if (now - last_chg > 750000000ULL) {
            target = (int)((int64_t)cur * 85 / 100);
            if (target < DS_MIN_BITRATE) target = DS_MIN_BITRATE;
        }
    } else if (fb->loss_ppm == 0u) {
        uint64_t gs = atomic_load_explicit(&g_ds_good_since_ns, memory_order_relaxed);
        if (gs == 0) {
            atomic_store_explicit(&g_ds_good_since_ns, now, memory_order_relaxed);
        } else if (now - gs > 3000000000ULL && now - last_chg > 1000000000ULL && cur < g_cfg.bitrate_bps) {
            target = (int)((int64_t)cur * 110 / 100);
            if (target > g_cfg.bitrate_bps) target = g_cfg.bitrate_bps;
        }
    } else {
        atomic_store_explicit(&g_ds_good_since_ns, 0, memory_order_relaxed);
    }

    if (target != cur) {
        atomic_store_explicit(&g_ds_cur_bitrate, target, memory_order_relaxed);
        atomic_store_explicit(&g_ds_last_br_change_ns, now, memory_order_relaxed);
        pthread_mutex_lock(&g_vt_mu);
        if (g_vt) {
            CFNumberRef br_num = CFNumberCreate(NULL, kCFNumberIntType, &target);
            VTSessionSetProperty(g_vt, kVTCompressionPropertyKey_ConstantBitRate, br_num);
            VTSessionSetProperty(g_vt, kVTCompressionPropertyKey_AverageBitRate, br_num);
            CFRelease(br_num);
            long long win_bytes = (long long)target / 8LL / 8LL;
            if (win_bytes < 49152LL) win_bytes = 49152LL;
            NSArray *limits = @[ @(win_bytes), @0.1 ];
            VTSessionSetProperty(g_vt, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limits);
        }
        pthread_mutex_unlock(&g_vt_mu);
    }
}

static void *ds_rx_main(void *arg) {
    (void)arg;
    pthread_setname_np("dm-stream-rx");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    uint8_t wire[DM_STREAM_MAX_PACKET];
    uint8_t plain[DM_STREAM_MAX_PACKET];
    struct pollfd pfd = { .fd = g_sock, .events = POLLIN };
    uint64_t last_wd_ns = 0;

    while (!atomic_load_explicit(&g_ds_stop, memory_order_acquire)) {
        int pr = poll(&pfd, 1, 100);
        if (pr > 0 && (pfd.revents & POLLIN)) {
            for (;;) {
                struct sockaddr_storage src;
                socklen_t src_len = sizeof src;
                ssize_t r = recvfrom(g_sock, wire, sizeof wire, MSG_DONTWAIT, (struct sockaddr *)&src, &src_len);
                if (r <= 0) break;

                // Intercept RFC 8489 STUN Binding responses (magic cookie 0x2112A442 is disjoint from 'NX1S').
                if (dm_stun_is_pkt(wire, (size_t)r)) {
                    if (atomic_load_explicit(&g_stun_txid_valid, memory_order_acquire)) {
                        uint8_t txid[12];
                        pthread_mutex_lock(&g_stun_mu);
                        memcpy(txid, g_stun_txid, 12);
                        pthread_mutex_unlock(&g_stun_mu);
                        dm_stun_addr saddr;
                        if (dm_stun_parse_binding_resp(wire, (size_t)r, txid, &saddr)) {
                            atomic_store_explicit(&g_stun_resolved, 1, memory_order_release);
                            ds_write_stun_file(saddr.ip_str, saddr.port);
                            fprintf(stderr, "[dm_stream] STUN reflexive endpoint: %s:%u\n", saddr.ip_str, (unsigned)saddr.port);
                        }
                    }
                    continue;
                }

                int s = -1;
                int used_master_key = 0;
                dm_stream_hdr hdr;
                size_t plen = 0;
                if (ds_src_is_loopback(&src) &&
                    dm_stream_unpack(g_cfg.key, DM_STREAM_DIR_C2H, wire, (size_t)r,
                                     &hdr, plain, sizeof plain, &plen) &&
                    hdr.type == DM_SPKT_PUNCH_REQ) {
                    used_master_key = 1;
                }
                if (!used_master_key) {
                    for (int cand = 0; cand < (int)DM_STREAM_MAX_PEERS; cand++) {
                        if (cand == 0 && g_cfg.host_p1) continue;
                        if (dm_stream_unpack(g_peers[cand].key, DM_STREAM_DIR_C2H, wire, (size_t)r,
                                             &hdr, plain, sizeof plain, &plen)) {
                            s = cand;
                            break;
                        }
                    }
                }
                if (used_master_key) {
                    dm_stream_punch_req prq;
                    if (dm_stream_decode_punch_req(plain, plen, &prq) && prq.slot < DM_STREAM_MAX_PEERS &&
                        !(prq.slot == 0 && g_cfg.host_p1)) {
                        struct sockaddr_storage target;
                        socklen_t tlen = 0;
                        memset(&target, 0, sizeof target);
                        if (prq.family == 4 && g_sock_v6) {
                            struct sockaddr_in6 *t6 = (struct sockaddr_in6 *)&target;
                            t6->sin6_family = AF_INET6;
                            t6->sin6_port = htons(prq.port);
                            t6->sin6_addr.s6_addr[10] = 0xFF;
                            t6->sin6_addr.s6_addr[11] = 0xFF;
                            memcpy(&t6->sin6_addr.s6_addr[12], prq.addr, 4);
                            tlen = sizeof *t6;
                        } else if (prq.family == 4) {
                            struct sockaddr_in *t4 = (struct sockaddr_in *)&target;
                            t4->sin_family = AF_INET;
                            t4->sin_port = htons(prq.port);
                            memcpy(&t4->sin_addr, prq.addr, 4);
                            tlen = sizeof *t4;
                        } else if (prq.family == 6 && g_sock_v6) {
                            struct sockaddr_in6 *t6 = (struct sockaddr_in6 *)&target;
                            t6->sin6_family = AF_INET6;
                            t6->sin6_port = htons(prq.port);
                            memcpy(&t6->sin6_addr, prq.addr, 16);
                            tlen = sizeof *t6;
                        }
                        if (tlen > 0) {
                            uint8_t pkey[DM_STREAM_KEY_LEN];
                            uint64_t pseq = 1;
                            pthread_mutex_lock(&g_peer_mu);
                            if (!g_peers[prq.slot].active) {
                                memcpy(&g_peers[prq.slot].addr, &target, tlen);
                                g_peers[prq.slot].addr_len = tlen;
                            }
                            memcpy(pkey, g_peers[prq.slot].key, DM_STREAM_KEY_LEN);
                            pseq = g_peers[prq.slot].tx_seq;
                            g_peers[prq.slot].tx_seq += 6ULL;
                            pthread_mutex_unlock(&g_peer_mu);
                            dispatch_queue_t pq = g_punch_q;
                            if (pq) {
                                NSData *keyData = [NSData dataWithBytes:pkey length:DM_STREAM_KEY_LEN];
                                dm_stream_memzero(pkey, sizeof pkey);
                                dispatch_async(pq, ^{
                                    uint8_t bkey[DM_STREAM_KEY_LEN];
                                    memcpy(bkey, keyData.bytes, DM_STREAM_KEY_LEN);
                                    uint8_t pbuf[4], pw[DM_STREAM_MAX_PACKET];
                                    size_t pn = dm_stream_encode_pong(0u, pbuf, sizeof pbuf);
                                    for (int i = 0; i < 6; i++) {
                                        if (atomic_load_explicit(&g_ds_stop, memory_order_acquire)) break;
                                        size_t wn = dm_stream_pack(bkey, DM_STREAM_DIR_H2C, DM_SPKT_PONG, 0,
                                                                   pseq + (uint64_t)i, pbuf, pn, pw, sizeof pw);
                                        if (wn > 0) {
                                            pthread_rwlock_rdlock(&g_sock_rw);
                                            if (g_sock >= 0) (void)sendto(g_sock, pw, wn, 0, (struct sockaddr *)&target, tlen);
                                            pthread_rwlock_unlock(&g_sock_rw);
                                        }
                                        struct timespec ts = { 0, 10000000 }; // 10 ms pacing
                                        nanosleep(&ts, NULL);
                                    }
                                    dm_stream_memzero(bkey, sizeof bkey);
                                });
                            } else {
                                dm_stream_memzero(pkey, sizeof pkey);
                            }
                        }
                    }
                    continue;
                }
                if (s < 0) continue;

                uint64_t now = ds_now_ns();
                int replay_ok = dm_stream_replay_check(&g_peers[s].rx_replay, hdr.seq);
                if (!replay_ok && hdr.type == DM_SPKT_HELLO) {
                    pthread_mutex_lock(&g_peer_mu);
                    int peer_up = g_peers[s].active;
                    uint64_t last_chk = g_peers[s].last_rx_ns;
                    pthread_mutex_unlock(&g_peer_mu);
                    if (!peer_up || last_chk == 0 ||
                        (now > last_chk && now - last_chk > 2000000000ULL)) {
                        memset(&g_peers[s].rx_replay, 0, sizeof g_peers[s].rx_replay);
                        replay_ok = dm_stream_replay_check(&g_peers[s].rx_replay, hdr.seq);
                    }
                }
                if (!replay_ok) continue;

                pthread_mutex_lock(&g_peer_mu);
                int slot_active = g_peers[s].active;
                g_peers[s].last_rx_ns = now;
                pthread_mutex_unlock(&g_peer_mu);

                switch (hdr.type) {
                    case DM_SPKT_HELLO: {
                        uint32_t mask = 0u;
                        int rs_cap = (plen >= 1 && (plain[0] & DM_SHELLO_CAP_RS_FEC)) ? 1 : 0;
                        pthread_mutex_lock(&g_peer_mu);
                        g_peers[s].active = 1;
                        memcpy(&g_peers[s].addr, &src, src_len);
                        g_peers[s].addr_len = src_len;
                        g_peers[s].last_rx_ns = now;
                        g_peers[s].last_zero_fb_idr_ns = 0;
                        g_peers[s].last_loss_ppm = 0;
                        g_peers[s].last_rtt_us = 0;
                        g_peers[s].last_ecn_ce_permille = 0;
                        g_peers[s].supports_rs_fec = rs_cap;
                        mask = ds_update_pad_players_locked();
                        pthread_mutex_unlock(&g_peer_mu);
                        atomic_store_explicit(&g_ds_force_idr, 1, memory_order_release);
                        dm_pad_players(mask);
                        dm_haptics_route(s, 1);
                        break;
                    }
                    case DM_SPKT_INPUT: {
                        if (!slot_active) break;
                        dm_stream_input_pkt inp;
                        if (dm_stream_decode_input(plain, plen, &inp)) {
                            if (s == 0 && !g_cfg.host_p1) {
                                int p = inp.player_idx < DM_STREAM_MAX_PEERS ? (int)inp.player_idx : 0;
                                uint32_t peer_mask = atomic_load_explicit(&g_ds_peer_mask, memory_order_acquire);
                                if (p != 0 && (peer_mask & (1u << p))) break;
                                dm_pad_set_player(p, inp.buttons, inp.lx, inp.ly, inp.rx, inp.ry);
                                if (inp.has_motion) {
                                    dm_motion_set(p, inp.acc, inp.rot);
                                }
                                if (inp.touch_count > 0) {
                                    dm_touch ts[DM_STREAM_MAX_TOUCHES];
                                    for (uint8_t i = 0; i < inp.touch_count; i++) {
                                        ts[i].id = inp.touches[i].id;
                                        ts[i].x = inp.touches[i].x;
                                        ts[i].y = inp.touches[i].y;
                                    }
                                    dm_touch_set(ts, (int)inp.touch_count);
                                } else {
                                    dm_touch_set(NULL, 0);
                                }
                            } else {
                                // Guest slots 1..3 are strictly isolated to their own player index; ignore touch.
                                dm_pad_set_player(s, inp.buttons, inp.lx, inp.ly, inp.rx, inp.ry);
                                if (inp.has_motion) {
                                    dm_motion_set(s, inp.acc, inp.rot);
                                }
                            }
                        }
                        break;
                    }
                    case DM_SPKT_FEEDBACK: {
                        if (!slot_active) break;
                        dm_stream_feedback_pkt fb;
                        if (dm_stream_decode_feedback(plain, plen, &fb)) {
                            if (fb.client_ts_us != 0u) {
                                uint8_t pbuf[4];
                                size_t pn = dm_stream_encode_pong(fb.client_ts_us, pbuf, sizeof pbuf);
                                if (pn > 0) ds_send_packet_to_slot(s, DM_SPKT_PONG, 0, pbuf, pn);
                            }
                            if (fb.flags & DM_SFB_REQ_IDR) {
                                uint64_t last_idr = atomic_load_explicit(&g_ds_last_idr_ns, memory_order_relaxed);
                                if (now > last_idr + 150000000ULL) {
                                    atomic_store_explicit(&g_ds_force_idr, 1, memory_order_release);
                                }
                                atomic_store_explicit(&g_ds_loss_boost_until_ns, now + 2000000000ULL, memory_order_relaxed);
                            } else if (fb.last_frame_id == 0 && now - g_peers[s].last_zero_fb_idr_ns > 250000000ULL) {
                                g_peers[s].last_zero_fb_idr_ns = now;
                                atomic_store_explicit(&g_ds_force_idr, 1, memory_order_release);
                            }
                            uint32_t worst_loss = 0u;
                            uint32_t worst_rtt = 0u;
                            uint32_t worst_ecn = 0u;
                            uint32_t ecn_permille = (fb.flags & DM_SFB_ECN_CE)
                                ? ((fb.flags & DM_SFB_ECN_CE_MASK) >> DM_SFB_ECN_CE_SHIFT) * 4u
                                : 0u;
                            pthread_mutex_lock(&g_peer_mu);
                            g_peers[s].last_loss_ppm = fb.loss_ppm;
                            g_peers[s].last_rtt_us = fb.rtt_us;
                            g_peers[s].last_ecn_ce_permille = ecn_permille;
                            if (fb.flags & DM_SFB_SUPPORTS_RS_FEC) {
                                g_peers[s].supports_rs_fec = 1;
                            }
                            for (int k = 0; k < (int)DM_STREAM_MAX_PEERS; k++) {
                                if (!g_peers[k].active) continue;
                                if (g_peers[k].last_loss_ppm > worst_loss) worst_loss = g_peers[k].last_loss_ppm;
                                if (g_peers[k].last_rtt_us > worst_rtt) worst_rtt = g_peers[k].last_rtt_us;
                                if (g_peers[k].last_ecn_ce_permille > worst_ecn) worst_ecn = g_peers[k].last_ecn_ce_permille;
                            }
                            pthread_mutex_unlock(&g_peer_mu);
                            if (worst_loss > 10000u) {
                                atomic_store_explicit(&g_ds_loss_boost_until_ns, now + 2000000000ULL, memory_order_relaxed);
                            }
                            dm_stream_feedback_pkt worst_fb = fb;
                            worst_fb.loss_ppm = worst_loss;
                            worst_fb.rtt_us = worst_rtt;
                            worst_fb.flags &= ~(DM_SFB_ECN_CE | DM_SFB_ECN_CE_MASK);
                            if (worst_ecn > 0u) {
                                uint32_t div4 = worst_ecn / 4u;
                                if (div4 > 250u) div4 = 250u;
                                worst_fb.flags |= DM_SFB_ECN_CE | (div4 << DM_SFB_ECN_CE_SHIFT);
                            }
                            ds_apply_adaptive_bitrate(&worst_fb);
                        }
                        break;
                    }
                    case DM_SPKT_BYE: {
                        uint32_t mask = 0u;
                        pthread_mutex_lock(&g_peer_mu);
                        g_peers[s].active = 0;
                        g_peers[s].addr_len = 0;
                        g_peers[s].last_rx_ns = 0;
                        g_peers[s].last_zero_fb_idr_ns = 0;
                        g_peers[s].last_loss_ppm = 0;
                        g_peers[s].last_rtt_us = 0;
                        g_peers[s].last_ecn_ce_permille = 0;
                        g_peers[s].supports_rs_fec = 0;
                        mask = ds_update_pad_players_locked();
                        pthread_mutex_unlock(&g_peer_mu);
                        memset(&g_peers[s].rx_replay, 0, sizeof g_peers[s].rx_replay);
                        ds_release_slot_inputs(s);
                        dm_haptics_route(s, 0);
                        dm_pad_players(mask);
                        break;
                    }
                    default:
                        break;
                }
            }
        }
        uint64_t wd_now = ds_now_ns();
        if (ds_has_active_peer() && wd_now - last_wd_ns >= 100000000ULL) {
            last_wd_ns = wd_now;
            int stale_slots[DM_STREAM_MAX_PEERS] = {0};
            int expired_slots[DM_STREAM_MAX_PEERS] = {0};
            int any_expired = 0;
            uint32_t mask = 0u;
            pthread_mutex_lock(&g_peer_mu);
            for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
                if (g_peers[s].active && g_peers[s].last_rx_ns > 0) {
                    uint64_t idle_ns = wd_now > g_peers[s].last_rx_ns ? (wd_now - g_peers[s].last_rx_ns) : 0ULL;
                    if (idle_ns > 8000000000ULL) {
                        g_peers[s].active = 0;
                        g_peers[s].addr_len = 0;
                        g_peers[s].last_rx_ns = 0;
                        g_peers[s].last_zero_fb_idr_ns = 0;
                        g_peers[s].last_loss_ppm = 0;
                        g_peers[s].last_rtt_us = 0;
                        g_peers[s].last_ecn_ce_permille = 0;
                        g_peers[s].supports_rs_fec = 0;
                        expired_slots[s] = 1;
                        any_expired = 1;
                    } else if (idle_ns > 500000000ULL) {
                        stale_slots[s] = 1;
                    }
                }
            }
            if (any_expired) mask = ds_update_pad_players_locked();
            pthread_mutex_unlock(&g_peer_mu);
            // Per-slot watchdog: release stuck inputs if any client drops off Wi-Fi; expire after 8 s idle.
            for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
                if (expired_slots[s]) {
                    memset(&g_peers[s].rx_replay, 0, sizeof g_peers[s].rx_replay);
                    ds_release_slot_inputs(s);
                    dm_haptics_route(s, 0);
                } else if (stale_slots[s]) {
                    ds_release_slot_inputs(s);
                }
            }
            if (any_expired) dm_pad_players(mask);
        }
    }
    return NULL;
}

// ---- Public API ----

void dm_stream_init(void) {
    if (atomic_load_explicit(&g_ds_active, memory_order_acquire)) return;
    const char *port_s = getenv("DM_STREAM_PORT");
    const char *key_s = getenv("DM_STREAM_KEY");
    if (!port_s || !*port_s || !key_s || !*key_s) return;

    int port = atoi(port_s);
    if (port <= 0 || port > 65535) return;
    if (!ds_parse_hex_key(key_s, g_cfg.key)) {
        fprintf(stderr, "[dm_stream] invalid DM_STREAM_KEY length/format; streaming disabled\n");
        return;
    }

    const char *e;
    g_cfg.port = (uint16_t)port;
    g_cfg.width = (e = getenv("DM_STREAM_WIDTH")) && atoi(e) >= 320 ? atoi(e) : 1920;
    if (g_cfg.width > 7680) g_cfg.width = 7680;
    g_cfg.height = (e = getenv("DM_STREAM_HEIGHT")) && atoi(e) >= 240 ? atoi(e) : 1080;
    if (g_cfg.height > 4320) g_cfg.height = 4320;
    g_cfg.fps = (e = getenv("DM_STREAM_FPS")) && atoi(e) >= 15 ? atoi(e) : 60;
    if (g_cfg.fps > 120) g_cfg.fps = 120;
    long kbps = (e = getenv("DM_STREAM_BITRATE_KBPS")) ? strtol(e, NULL, 10) : 9000;
    if (kbps <= 0) kbps = 9000;
    if (kbps < DS_MIN_BITRATE / 1000) kbps = DS_MIN_BITRATE / 1000;
    if (kbps > DS_MAX_BITRATE / 1000) kbps = DS_MAX_BITRATE / 1000;
    int bps = (int)(kbps * 1000);
    g_cfg.bitrate_bps = bps;
    atomic_store_explicit(&g_ds_cur_bitrate, bps, memory_order_relaxed);
    g_cfg.hdr = (e = getenv("DM_STREAM_HDR")) && atoi(e) != 0 ? 1 : 0;
    g_cfg.mute_local = (e = getenv("DM_STREAM_MUTE_LOCAL")) && atoi(e) != 0 ? 1 : 0;
    if (g_cfg.mute_local) {
        // Bypass Mac-local head-tracked AirPods AUSpatialMixer so the client receives clean stereo.
        setenv("DM_SPATIAL_AUDIO", "0", 0);
    }
    g_cfg.host_p1 = (e = getenv("DM_STREAM_HOST_P1")) && atoi(e) != 0 ? 1 : 0;
    const char *fg_env = getenv("DM_STREAM_FEC_GROUP");
    g_cfg.fec_group_explicit = (fg_env && *fg_env) ? 1 : 0;
    g_cfg.fec_group = (fg_env && atoi(fg_env) >= 2) ? atoi(fg_env) : 6;
    if (g_cfg.fec_group > DS_MAX_FEC_GROUP) g_cfg.fec_group = DS_MAX_FEC_GROUP;
    const char *fp_env = getenv("DM_STREAM_FEC_PARITY");
    g_cfg.fec_parity_explicit = (fp_env && *fp_env) ? 1 : 0;
    g_cfg.fec_parity = (fp_env && atoi(fp_env) >= 1) ? atoi(fp_env) : 2;
    if (g_cfg.fec_parity > (int)DM_STREAM_RS_MAX_PARITY) g_cfg.fec_parity = (int)DM_STREAM_RS_MAX_PARITY;
    g_cfg.ecn_enable = (e = getenv("DM_STREAM_ECN")) && atoi(e) == 0 ? 0 : 1;
    const char *stun_env = getenv("DM_STREAM_STUN");
    e = getenv("DM_STREAM_STUN_FILE");
    snprintf(g_cfg.stun_file, sizeof g_cfg.stun_file, "%s", (e && *e) ? e : "");
    // Enable STUN automatically when DM_STREAM_STUN_FILE is provided or DM_STREAM_STUN=1; avoid unneeded DNS/UDP on LAN-only runs.
    if (stun_env && *stun_env) {
        g_cfg.stun_enable = atoi(stun_env) != 0 ? 1 : 0;
    } else {
        g_cfg.stun_enable = g_cfg.stun_file[0] ? 1 : 0;
    }
    e = getenv("DM_STREAM_CODEC");
    snprintf(g_cfg.codec_req, sizeof g_cfg.codec_req, "%s", (e && *e) ? e : "auto");
    int init_want_10bit = (g_cfg.hdr != 0 || !strcmp(g_cfg.codec_req, "hevc10") ||
                           !strcmp(g_cfg.codec_req, "av1") || !strcmp(g_cfg.codec_req, "auto"));
    atomic_store_explicit(&g_ds_codec_id, 0u, memory_order_release);
    atomic_store_explicit(&g_ds_is_10bit, init_want_10bit, memory_order_release);
    atomic_store_explicit(&g_ds_hdr, g_cfg.hdr, memory_order_release);
    atomic_store_explicit(&g_ds_width, g_cfg.width, memory_order_release);
    atomic_store_explicit(&g_ds_height, g_cfg.height, memory_order_release);
    atomic_store_explicit(&g_ds_want_10bit, init_want_10bit, memory_order_release);

    g_t0_ns = ds_now_ns();
    pthread_mutex_lock(&g_peer_mu);
    memset(g_peers, 0, sizeof g_peers);
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        dm_stream_derive_slot_key(g_cfg.key, (uint8_t)s, g_peers[s].key);
        g_peers[s].tx_seq = 1ULL;
    }
    atomic_store_explicit(&g_ds_peer_mask, 0u, memory_order_release);
    pthread_mutex_unlock(&g_peer_mu);

    // Bind dual-stack IPv6 UDP socket (supports both LAN IPv4/IPv6 and Tailscale).
    int fd = socket(AF_INET6, SOCK_DGRAM, 0);
    if (fd >= 0) {
        int off = 0, reuse = 1, buf_sz = 4 << 20, nosig = 1, svc = NET_SERVICE_TYPE_VI;
        int tos = 0x80 | (g_cfg.ecn_enable ? 0x01 : 0x00); // DSCP CS4 + L4S ECT(1)
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof off);
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse);
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof buf_sz);
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof buf_sz);
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof nosig);
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof svc);
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof tos);
        setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof tos);
        struct sockaddr_in6 addr;
        memset(&addr, 0, sizeof addr);
        addr.sin6_family = AF_INET6;
        addr.sin6_addr = in6addr_any;
        addr.sin6_port = htons(g_cfg.port);
        if (bind(fd, (struct sockaddr *)&addr, sizeof addr) == 0) {
            g_sock_v6 = 1;
        } else {
            close(fd);
            fd = -1;
        }
    }
    if (fd < 0) {
        fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd < 0) {
            fprintf(stderr, "[dm_stream] failed to create UDP socket: %s\n", strerror(errno));
            pthread_mutex_lock(&g_peer_mu);
            for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) dm_stream_memzero(g_peers[s].key, sizeof g_peers[s].key);
            pthread_mutex_unlock(&g_peer_mu);
            dm_stream_memzero(g_cfg.key, sizeof g_cfg.key);
            return;
        }
        int reuse = 1, buf_sz = 4 << 20, nosig = 1, svc = NET_SERVICE_TYPE_VI;
        int tos = 0x80 | (g_cfg.ecn_enable ? 0x01 : 0x00);
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse);
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof buf_sz);
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof buf_sz);
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof nosig);
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof svc);
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof tos);
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof addr);
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
        addr.sin_port = htons(g_cfg.port);
        if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
            fprintf(stderr, "[dm_stream] failed to bind UDP port %u: %s\n", (unsigned)g_cfg.port, strerror(errno));
            close(fd);
            pthread_mutex_lock(&g_peer_mu);
            for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) dm_stream_memzero(g_peers[s].key, sizeof g_peers[s].key);
            pthread_mutex_unlock(&g_peer_mu);
            dm_stream_memzero(g_cfg.key, sizeof g_cfg.key);
            return;
        }
        g_sock_v6 = 0;
    }

    g_sock = fd;
    // Keep encoder/TX bursts at USER_INITIATED so the game's frame workgroup keeps USER_INTERACTIVE priority.
    dispatch_queue_attr_t qattr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    g_vt_encode_q = dispatch_queue_create("org.nx18.dm_stream.vt_encode", qattr);
    g_tx_q = dispatch_queue_create("org.nx18.dm_stream.tx", qattr);
    dispatch_queue_attr_t pqattr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    g_punch_q = dispatch_queue_create("org.nx18.dm_stream.punch", pqattr);
    atomic_store_explicit(&g_ds_force_idr, 1, memory_order_release);
    atomic_store_explicit(&g_ds_frame_id, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ds_audio_seq, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_ds_good_since_ns, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_ds_last_br_change_ns, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_ds_last_idr_ns, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_ds_loss_boost_until_ns, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_ds_last_ecn_trim_ns, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_aud_wr, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_aud_rd, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_ds_last_acq_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&g_ds_tx_queued, 0, memory_order_relaxed);
    atomic_store_explicit(&g_st_acq, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_st_drop_ring, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_st_enc, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_st_idrs, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_st_vt_us_sum, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_st_vt_us_max, 0u, memory_order_relaxed);
    g_st_bytes_sum = 0;
    g_st_bytes_max = 0;
    g_st_tx_us_sum = 0;
    g_st_tx_us_max = 0;
    g_st_tx_cnt = 0;
    g_st_last_log_ns = 0;
    atomic_store_explicit(&g_ds_stop, 0, memory_order_release);
    atomic_store_explicit(&g_aud_waiter, 0, memory_order_relaxed);
    dispatch_semaphore_t asem = ds_aud_sem();
    while (dispatch_semaphore_wait(asem, DISPATCH_TIME_NOW) == 0) {}
    atomic_store_explicit(&g_ds_active, 1, memory_order_release);

    if (pthread_create(&g_rx_thread, NULL, ds_rx_main, NULL) == 0) g_rx_started = 1;
    if (pthread_create(&g_aud_thread, NULL, ds_audio_main, NULL) == 0) g_aud_started = 1;
    if (g_cfg.stun_enable) {
        if (pthread_create(&g_stun_thread, NULL, ds_stun_probe_main, NULL) == 0) g_stun_started = 1;
    }

    fprintf(stderr, "[dm_stream] Beam Stream v1 listening on UDP %u (target %dx%d @ %d fps, %d kbps, mute_local=%d, host_p1=%d, ecn=%d, rs_parity=%d)\n",
            (unsigned)g_cfg.port, g_cfg.width, g_cfg.height, g_cfg.fps,
            g_cfg.bitrate_bps / 1000, g_cfg.mute_local, g_cfg.host_p1, g_cfg.ecn_enable, g_cfg.fec_parity);
}

void dm_stream_shutdown(void) {
    if (!atomic_exchange_explicit(&g_ds_active, 0, memory_order_acq_rel)) return;
    atomic_store_explicit(&g_ds_stop, 1, memory_order_release);
    atomic_store_explicit(&g_ds_peer_mask, 0u, memory_order_release);
    atomic_store_explicit(&g_stun_txid_valid, 0, memory_order_release);
    atomic_store_explicit(&g_stun_resolved, 0, memory_order_release);
    if (g_aud_sem) dispatch_semaphore_signal(g_aud_sem);
    if (g_rx_started) { pthread_join(g_rx_thread, NULL); g_rx_started = 0; }
    if (g_aud_started) { pthread_join(g_aud_thread, NULL); g_aud_started = 0; }
    if (g_stun_started) { pthread_join(g_stun_thread, NULL); g_stun_started = 0; }
    ds_release_remote_inputs();
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        dm_haptics_route(s, 0);
    }
    os_unfair_lock_lock(&g_pend_lk);
    dispatch_queue_t enc_q = g_vt_encode_q;
    g_vt_encode_q = nil;
    ds_metal_ticket_t *leftovers[2] = { g_pend_ring[0], g_pend_ring[1] };
    g_pend_ring[0] = g_pend_ring[1] = NULL;
    g_pend_count = 0;
    g_enc_busy = 0;
    os_unfair_lock_unlock(&g_pend_lk);
    for (int i = 0; i < 2; i++) {
        if (leftovers[i]) {
            CVPixelBufferRelease(leftovers[i]->pb);
            free(leftovers[i]);
            atomic_fetch_sub_explicit(&g_ds_inflight, 1, memory_order_release);
        }
    }
    if (enc_q) {
        dispatch_sync(enc_q, ^{});
    }
    pthread_mutex_lock(&g_vt_mu);
    if (g_vt) { VTCompressionSessionInvalidate(g_vt); CFRelease(g_vt); g_vt = NULL; }
    g_vt_w = g_vt_h = 0;
    pthread_mutex_unlock(&g_vt_mu);
    dispatch_queue_t tx_q = g_tx_q;
    if (tx_q) {
        dispatch_sync(tx_q, ^{});
    }
    g_tx_q = nil;
    dispatch_queue_t punch_q = g_punch_q;
    if (punch_q) {
        dispatch_sync(punch_q, ^{});
    }
    g_punch_q = nil;
    pthread_rwlock_wrlock(&g_sock_rw);
    pthread_mutex_lock(&g_peer_mu);
    if (g_sock >= 0) { close(g_sock); g_sock = -1; }
    for (int s = 0; s < (int)DM_STREAM_MAX_PEERS; s++) {
        dm_stream_memzero(g_peers[s].key, sizeof g_peers[s].key);
        g_peers[s].active = 0;
        g_peers[s].addr_len = 0;
        g_peers[s].tx_seq = 0;
        g_peers[s].supports_rs_fec = 0;
    }
    atomic_store_explicit(&g_ds_peer_mask, 0u, memory_order_release);
    dm_stream_memzero(g_cfg.key, sizeof g_cfg.key);
    pthread_mutex_unlock(&g_peer_mu);
    pthread_rwlock_unlock(&g_sock_rw);
    pthread_mutex_lock(&g_pool_mu);
    if (g_pool) { CVPixelBufferPoolRelease(g_pool); g_pool = NULL; }
    if (g_tex_cache) { CFRelease(g_tex_cache); g_tex_cache = NULL; }
    g_pool_w = g_pool_h = g_pool_10bit = 0;
    pthread_mutex_unlock(&g_pool_mu);
}

int dm_stream_active(void) {
    return atomic_load_explicit(&g_ds_active, memory_order_acquire);
}

int dm_stream_mute_local(void) {
    return atomic_load_explicit(&g_ds_active, memory_order_acquire) && g_cfg.mute_local;
}

void dm_stream_target_size(int *out_w, int *out_h) {
    if (out_w) *out_w = atomic_load_explicit(&g_ds_width, memory_order_acquire);
    if (out_h) *out_h = atomic_load_explicit(&g_ds_height, memory_order_acquire);
}

bool dm_stream_want_frame(uint64_t now_ns) {
    if (!atomic_load_explicit(&g_ds_active, memory_order_acquire)) return false;
    if (!ds_has_active_peer()) return false;
    if (atomic_load_explicit(&g_ds_inflight, memory_order_relaxed) >= DS_MAX_INFLIGHT) return false;
    uint64_t period = g_cfg.fps > 0 ? (1000000000ULL / (uint64_t)g_cfg.fps) : 16666666ULL;
    uint64_t last = atomic_load_explicit(&g_ds_last_acq_ns, memory_order_relaxed);
    if (last == 0) return true;
    // Gap-based check prevents cumulative clock drift on 60.05 fps games while capping 120 Hz titles cleanly at 60 fps.
    uint64_t min_gap = (period * 5ULL) >> 3;
    return now_ns <= last || (now_ns - last) >= min_gap;
}

bool dm_stream_acquire_metal_target(void *mtl_device, int width, int height, uint64_t now_ns,
                                    void **out_mtl_tex, void **out_ticket) {
    if (!mtl_device || !out_mtl_tex || !out_ticket || width <= 0 || height <= 0) return false;
    if (!dm_stream_want_frame(now_ns)) return false;

    int w = (width + 1) & ~1;
    int h = (height + 1) & ~1;
    int want_10bit = atomic_load_explicit(&g_ds_want_10bit, memory_order_acquire);

    // Hold only g_pool_mu (~5 us) on nvn-present — never block on g_vt_mu while the encoder/TX thread works.
    pthread_mutex_lock(&g_pool_mu);
    if (!atomic_load_explicit(&g_ds_active, memory_order_acquire) ||
        !ds_ensure_pool_locked(mtl_device, w, h, want_10bit)) {
        pthread_mutex_unlock(&g_pool_mu);
        return false;
    }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, g_pool, &pb) != kCVReturnSuccess || !pb) {
        pthread_mutex_unlock(&g_pool_mu);
        return false;
    }
    MTLPixelFormat mfmt = want_10bit ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm;
    NSDictionary *tex_attrs = @{
        (__bridge NSString *)kCVMetalTextureUsage: @(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead),
    };
    CVMetalTextureRef cv_tex = NULL;
    CVReturn cr = CVMetalTextureCacheCreateTextureFromImage(
        NULL, g_tex_cache, pb, (__bridge CFDictionaryRef)tex_attrs, mfmt, (size_t)w, (size_t)h, 0, &cv_tex);
    if ((++g_tex_cache_flush_ctr & 63u) == 0u && g_tex_cache) {
        CVMetalTextureCacheFlush(g_tex_cache, 0);
    }
    pthread_mutex_unlock(&g_pool_mu);

    if (cr != kCVReturnSuccess || !cv_tex) {
        CVPixelBufferRelease(pb);
        return false;
    }
    id<MTLTexture> tex = CVMetalTextureGetTexture(cv_tex);
    if (!tex) {
        CFRelease(cv_tex);
        CVPixelBufferRelease(pb);
        return false;
    }
    ds_metal_ticket_t *tk = (ds_metal_ticket_t *)calloc(1, sizeof *tk);
    if (!tk) {
        CFRelease(cv_tex);
        CVPixelBufferRelease(pb);
        return false;
    }
    tk->pb = pb;
    tk->cv_tex = cv_tex;
    tk->pts_ns = now_ns;
    tk->width = w;
    tk->height = h;
    atomic_fetch_add_explicit(&g_ds_inflight, 1, memory_order_relaxed);
    atomic_store_explicit(&g_ds_last_acq_ns, now_ns, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_st_acq, 1u, memory_order_relaxed);
    *out_mtl_tex = (__bridge void *)tex;
    *out_ticket = tk;
    return true;
}

static void ds_drain_encode_mailbox(void) {
    for (;;) {
        os_unfair_lock_lock(&g_pend_lk);
        if (g_pend_count == 0) {
            g_enc_busy = 0;
            os_unfair_lock_unlock(&g_pend_lk);
            return;
        }
        ds_metal_ticket_t *tk = g_pend_ring[0];
        g_pend_ring[0] = g_pend_ring[1];
        g_pend_ring[1] = NULL;
        g_pend_count--;
        os_unfair_lock_unlock(&g_pend_lk);

        if (atomic_load_explicit(&g_ds_active, memory_order_acquire) &&
            ds_has_active_peer()) {
            pthread_mutex_lock(&g_vt_mu);
            if (ds_ensure_vt_locked(tk->width, tk->height) && g_vt) {
                uint64_t rel_ns = tk->pts_ns > g_t0_ns ? (tk->pts_ns - g_t0_ns) : 0ULL;
                CMTime pts = CMTimeMake((int64_t)rel_ns, 1000000000);
                CMTime dur = CMTimeMake(1, g_cfg.fps > 0 ? g_cfg.fps : 60);
                CFDictionaryRef frame_props = NULL;
                if (atomic_exchange_explicit(&g_ds_force_idr, 0, memory_order_acq_rel)) {
                    const void *keys[1] = { kVTEncodeFrameOptionKey_ForceKeyFrame };
                    const void *vals[1] = { kCFBooleanTrue };
                    frame_props = CFDictionaryCreate(NULL, keys, vals, 1,
                                                     &kCFTypeDictionaryKeyCallBacks,
                                                     &kCFTypeDictionaryValueCallBacks);
                    atomic_store_explicit(&g_ds_last_idr_ns, ds_now_ns(), memory_order_relaxed);
                }
                uint64_t vt_t0 = ds_now_ns();
                VTCompressionSessionEncodeFrame(g_vt, tk->pb, pts, dur,
                                                frame_props, (void *)(uintptr_t)tk->pts_ns, NULL);
                // Flush the HW encoder immediately so AppleAVE emits frame N in ~4-6 ms instead of buffering 4 frames (67 ms).
                VTCompressionSessionCompleteFrames(g_vt, pts);
                uint32_t vt_us = (uint32_t)((ds_now_ns() - vt_t0) / 1000ULL);
                atomic_fetch_add_explicit(&g_st_enc, 1u, memory_order_relaxed);
                atomic_fetch_add_explicit(&g_st_vt_us_sum, (uint64_t)vt_us, memory_order_relaxed);
                ds_atomic_max_u32(&g_st_vt_us_max, vt_us);
                if (frame_props) CFRelease(frame_props);
            }
            pthread_mutex_unlock(&g_vt_mu);
        }
        CVPixelBufferRelease(tk->pb);
        free(tk);
        atomic_fetch_sub_explicit(&g_ds_inflight, 1, memory_order_release);
    }
}

void dm_stream_submit_metal_target(void *ticket, bool gpu_ok) {
    ds_metal_ticket_t *tk = (ds_metal_ticket_t *)ticket;
    if (!tk) return;
    // Release Metal texture immediately on GPU completion; hand off through a 2-slot ring
    // so brief jitter catch-up frames encode cleanly while >33 ms backlog drops only the oldest frame.
    if (tk->cv_tex) {
        CFRelease(tk->cv_tex);
        tk->cv_tex = NULL;
    }
    os_unfair_lock_lock(&g_pend_lk);
    dispatch_queue_t q = g_vt_encode_q;
    if (!gpu_ok || !q || !atomic_load_explicit(&g_ds_active, memory_order_acquire) ||
        !ds_has_active_peer()) {
        os_unfair_lock_unlock(&g_pend_lk);
        CVPixelBufferRelease(tk->pb);
        free(tk);
        atomic_fetch_sub_explicit(&g_ds_inflight, 1, memory_order_release);
        return;
    }
    ds_metal_ticket_t *stale = NULL;
    if (g_pend_count < 2) {
        g_pend_ring[g_pend_count++] = tk;
    } else {
        stale = g_pend_ring[0];
        g_pend_ring[0] = g_pend_ring[1];
        g_pend_ring[1] = tk;
    }
    if (!g_enc_busy) {
        g_enc_busy = 1;
        dispatch_async(q, ^{ ds_drain_encode_mailbox(); });
    }
    os_unfair_lock_unlock(&g_pend_lk);
    if (stale) {
        atomic_fetch_add_explicit(&g_st_drop_ring, 1u, memory_order_relaxed);
        CVPixelBufferRelease(stale->pb);
        free(stale);
        atomic_fetch_sub_explicit(&g_ds_inflight, 1, memory_order_release);
    }
}

static inline int16_t ds_sat16(int32_t v) {
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return (int16_t)v;
}

void dm_stream_tap_audio(const int16_t *pcm, uint32_t frames, uint32_t channels) {
    if (!pcm || frames == 0 || channels == 0) return;
    if (!atomic_load_explicit(&g_ds_active, memory_order_acquire)) return;
    os_unfair_lock_lock(&g_aud_tap_lk);
    uint64_t wr = atomic_load_explicit(&g_aud_wr, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&g_aud_rd, memory_order_acquire);
    uint64_t avail = DS_AUD_RING_FRAMES - (wr - rd);
    if (frames > avail) frames = (uint32_t)avail;
    for (uint32_t i = 0; i < frames; i++) {
        size_t dst = (size_t)((wr + i) & (DS_AUD_RING_FRAMES - 1)) * 2;
        if (channels == 1) {
            int16_t m = pcm[i];
            g_aud_ring[dst + 0] = m;
            g_aud_ring[dst + 1] = m;
        } else if (channels == 2) {
            g_aud_ring[dst + 0] = pcm[i * 2 + 0];
            g_aud_ring[dst + 1] = pcm[i * 2 + 1];
        } else if (channels == 6) {
            // ITU 5.1 -> Stereo downmix (FL, FR, C, LFE, BL, BR) matching spatial_audio.h Q15 coefficients.
            const int16_t *s = pcm + (size_t)i * 6;
            int32_t c_lfe = ((int32_t)s[2] * 23167 + (int32_t)s[3] * 8224) >> 15;
            int32_t l = (int32_t)s[0] + c_lfe + (((int32_t)s[4] * 23167) >> 15);
            int32_t r = (int32_t)s[1] + c_lfe + (((int32_t)s[5] * 23167) >> 15);
            g_aud_ring[dst + 0] = ds_sat16(l);
            g_aud_ring[dst + 1] = ds_sat16(r);
        } else if (channels >= 8) {
            // DeviceSink layout: stereo fold sits at indices 6,7.
            g_aud_ring[dst + 0] = pcm[(size_t)i * channels + 6];
            g_aud_ring[dst + 1] = pcm[(size_t)i * channels + 7];
        } else {
            g_aud_ring[dst + 0] = pcm[(size_t)i * channels + 0];
            g_aud_ring[dst + 1] = pcm[(size_t)i * channels + 1];
        }
    }
    uint64_t new_wr = wr + frames;
    atomic_store_explicit(&g_aud_wr, new_wr, memory_order_seq_cst);
    os_unfair_lock_unlock(&g_aud_tap_lk);
    if (new_wr - rd >= DS_AUD_FRAME_CHUNK &&
        atomic_exchange_explicit(&g_aud_waiter, 0, memory_order_acq_rel) != 0) {
        dispatch_semaphore_signal(ds_aud_sem());
    }
}

void dm_stream_haptics_send(int player, uint32_t epoch,
                            const float amp_low[2], const float freq_low[2],
                            const float amp_high[2], const float freq_high[2]) {
    if (!atomic_load_explicit(&g_ds_active, memory_order_acquire) ||
        !ds_has_active_peer()) return;
    dm_stream_haptics_pkt h;
    memset(&h, 0, sizeof h);
    h.player = (uint8_t)player;
    h.epoch = epoch;
    for (int m = 0; m < 2; m++) {
        h.amp_low[m] = amp_low[m];
        h.freq_low[m] = freq_low[m];
        h.amp_high[m] = amp_high[m];
        h.freq_high[m] = freq_high[m];
    }
    uint8_t buf[64];
    size_t n = dm_stream_encode_haptics(&h, buf, sizeof buf);
    if (n == 0) return;

    int target_slot = -1;
    pthread_mutex_lock(&g_peer_mu);
    if (h.player < DM_STREAM_MAX_PEERS && g_peers[h.player].active) {
        target_slot = (int)h.player;
    } else if (g_peers[0].active && !g_cfg.host_p1) {
        target_slot = 0;
    }
    pthread_mutex_unlock(&g_peer_mu);

    if (target_slot >= 0) {
        ds_send_packet_to_slot(target_slot, DM_SPKT_HAPTICS, 0, buf, n);
    }
}
