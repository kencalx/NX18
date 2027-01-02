// Unit tests for Beam Stream v1 protocol (RFC 8439 AEAD, replay window, XOR FEC, serializers)
// plus live macOS VideoToolbox HW HEVC Main10 + AudioToolbox Opus smoke test.
#include "../dm_stream_proto.h"
#include "../dm_stun.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
#include <AudioToolbox/AudioToolbox.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>
#endif

static void test_rfc8439_vector(void) {
    // RFC 8439 §2.8.2 AEAD test vector
    static const uint8_t key[32] = {
        0x80,0x81,0x82,0x83,0x84,0x85,0x86,0x87,0x88,0x89,0x8a,0x8b,0x8c,0x8d,0x8e,0x8f,
        0x90,0x91,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0x9b,0x9c,0x9d,0x9e,0x9f
    };
    static const uint8_t nonce[12] = {
        0x07,0x00,0x00,0x00,0x40,0x41,0x42,0x43,0x44,0x45,0x46,0x47
    };
    static const uint8_t aad[12] = {
        0x50,0x51,0x52,0x53,0xc0,0xc1,0xc2,0xc3,0xc4,0xc5,0xc6,0xc7
    };
    static const char *pt =
        "Ladies and Gentlemen of the class of '99: If I could offer you "
        "only one tip for the future, sunscreen would be it.";
    static const uint8_t want_tag[16] = {
        0x1a,0xe1,0x0b,0x59,0x4f,0x09,0xe2,0x6a,0x7e,0x90,0x2e,0xcb,0xd0,0x60,0x06,0x91
    };
    static const uint8_t want_ct_head[16] = {
        0xd3,0x1a,0x8d,0x34,0x64,0x8e,0x60,0xdb,0x7b,0x86,0xaf,0xbc,0x53,0xef,0x7e,0xc2
    };
    size_t len = strlen(pt);
    uint8_t ct[256], dec[256], tag[16];
    dm_chacha20_poly1305_seal(key, nonce, aad, sizeof aad, (const uint8_t *)pt, len, ct, tag);
    assert(memcmp(ct, want_ct_head, 16) == 0);
    assert(memcmp(tag, want_tag, 16) == 0);
    assert(dm_chacha20_poly1305_open(key, nonce, aad, sizeof aad, ct, len, tag, dec) == 1);
    assert(memcmp(dec, pt, len) == 0);

    // Tamper tag
    tag[0] ^= 1;
    assert(dm_chacha20_poly1305_open(key, nonce, aad, sizeof aad, ct, len, tag, dec) == 0);
    tag[0] ^= 1;

    // Tamper AAD
    uint8_t bad_aad[12];
    memcpy(bad_aad, aad, sizeof aad);
    bad_aad[3] ^= 0x80;
    assert(dm_chacha20_poly1305_open(key, nonce, bad_aad, sizeof bad_aad, ct, len, tag, dec) == 0);
    printf("PASS: RFC 8439 ChaCha20-Poly1305 AEAD vector\n");
}

static void test_pack_unpack_and_replay(void) {
    uint8_t key[32];
    for (int i = 0; i < 32; i++) key[i] = (uint8_t)(i * 7 + 3);
    const uint8_t msg[] = "NX18 Beam Stream v1 payload!";
    uint8_t wire[256], out[256];
    size_t wn = dm_stream_pack(key, DM_STREAM_DIR_H2C, DM_SPKT_AUDIO_OPUS, DM_SFLAG_KEYFRAME, 42,
                               msg, sizeof msg, wire, sizeof wire);
    assert(wn == DM_STREAM_HDR_LEN + sizeof msg + DM_STREAM_TAG_LEN);

    dm_stream_hdr hdr;
    size_t plen = 0;
    assert(dm_stream_unpack(key, DM_STREAM_DIR_H2C, wire, wn, &hdr, out, sizeof out, &plen) == 1);
    assert(hdr.type == DM_SPKT_AUDIO_OPUS);
    assert(hdr.flags == DM_SFLAG_KEYFRAME);
    assert(hdr.seq == 42);
    assert(plen == sizeof msg && memcmp(out, msg, sizeof msg) == 0);

    // Wrong direction salt must fail authentication
    assert(dm_stream_unpack(key, DM_STREAM_DIR_C2H, wire, wn, &hdr, out, sizeof out, &plen) == 0);

    // 2048-packet replay window tests (including cross-64-bit word boundaries)
    const uint64_t win_span = (uint64_t)DM_STREAM_REPLAY_WORDS * 64ULL;
    dm_stream_replay_win win = {0};
    assert(dm_stream_replay_check(&win, 0) == 0);
    assert(dm_stream_replay_check(&win, 10) == 1);
    assert(dm_stream_replay_check(&win, 10) == 0);
    assert(dm_stream_replay_check(&win, 5) == 1);
    assert(dm_stream_replay_check(&win, 5) == 0);
    assert(dm_stream_replay_check(&win, 3000) == 1);
    assert(dm_stream_replay_check(&win, 3000 - win_span) == 0);     // win_span behind max_seq (out of window)
    assert(dm_stream_replay_check(&win, 3000 - (win_span - 1)) == 1); // exactly win_span-1 behind (in window)
    assert(dm_stream_replay_check(&win, 3000 - (win_span - 1)) == 0); // duplicate rejected
    assert(dm_stream_replay_check(&win, 3000 - 63) == 1);
    assert(dm_stream_replay_check(&win, 3000 - 64) == 1);
    assert(dm_stream_replay_check(&win, 3000 - 65) == 1);
    assert(dm_stream_replay_check(&win, 3000 - 64) == 0);
    printf("PASS: packet framing, direction binding, and %llu-packet replay window\n", (unsigned long long)win_span);
}

static void test_xor_fec_recovery(void) {
    uint8_t f0[1150], f1[1150], f2[1150], f3[1150], f4[513];
    for (size_t i = 0; i < sizeof f0; i++) f0[i] = (uint8_t)(i * 3 + 1);
    for (size_t i = 0; i < sizeof f1; i++) f1[i] = (uint8_t)(i * 5 + 2);
    for (size_t i = 0; i < sizeof f2; i++) f2[i] = (uint8_t)(i * 11 + 3);
    for (size_t i = 0; i < sizeof f3; i++) f3[i] = (uint8_t)(i * 13 + 4);
    for (size_t i = 0; i < sizeof f4; i++) f4[i] = (uint8_t)(i * 17 + 5);
    const uint8_t *ptrs[5] = { f0, f1, f2, f3, f4 };
    uint16_t lens[5] = { 1150, 1150, 1150, 1150, 513 };

    uint8_t parity[1150];
    uint16_t parity_len = 0, len_xor = 0;
    dm_stream_fec_xor_encode(ptrs, lens, 5, parity, &parity_len, &len_xor);
    assert(parity_len == 1150);

    for (int miss = 0; miss < 5; miss++) {
        const uint8_t *avail[5] = { f0, f1, f2, f3, f4 };
        avail[miss] = NULL;
        uint8_t rec[1150];
        uint16_t rec_len = 0;
        assert(dm_stream_fec_xor_recover(avail, lens, 5, miss, parity, parity_len, len_xor, rec, &rec_len) == 1);
        assert(rec_len == lens[miss]);
        assert(memcmp(rec, ptrs[miss], lens[miss]) == 0);
    }
    printf("PASS: XOR FEC variable-length single-drop recovery (all 5 positions)\n");
}

static void test_serializers(void) {
    uint8_t buf[512];
    uint8_t vps[] = { 0x40, 0x01, 0x0C };
    uint8_t sps[] = { 0x42, 0x01, 0x01, 0x02 };
    dm_stream_video_config vc = {
        .codec = DM_SCODEC_HEVC, .width = 1920, .height = 1080, .fps = 60,
        .ps_count = 2, .flags = DM_SFLAG_10BIT,
        .ps_lens = { sizeof vps, sizeof sps, 0, 0 },
        .ps_data = { vps, sps, NULL, NULL }
    };
    size_t n = dm_stream_encode_video_config(&vc, buf, sizeof buf);
    dm_stream_video_config vc2;
    assert(dm_stream_decode_video_config(buf, n, &vc2) == 1);
    assert(vc2.codec == DM_SCODEC_HEVC && vc2.width == 1920 && vc2.height == 1080 && vc2.ps_count == 2);
    assert(memcmp(vc2.ps_data[1], sps, sizeof sps) == 0);

    dm_stream_input_pkt inp = {
        .buttons = 0x1055ULL, .lx = -12345, .ly = 32000, .rx = 500, .ry = -700,
        .has_motion = 1, .touch_count = 2, .player_idx = 0,
        .acc = { 0.1f, -0.98f, 0.05f }, .rot = { 12.5f, -3.2f, 0.0f },
        .touches = { { 1, 0.25f, 0.75f }, { 2, 0.5f, 0.5f } }
    };
    n = dm_stream_encode_input(&inp, buf, sizeof buf);
    dm_stream_input_pkt inp2;
    assert(dm_stream_decode_input(buf, n, &inp2) == 1);
    assert(inp2.buttons == inp.buttons && inp2.lx == inp.lx && inp2.touch_count == 2 && inp2.touches[1].id == 2);

    dm_stream_haptics_pkt hp = {
        .player = 0, .epoch = 9,
        .amp_low = { 0.5f, 0.2f }, .freq_low = { 160.0f, 180.0f },
        .amp_high = { 0.8f, 0.1f }, .freq_high = { 320.0f, 400.0f }
    };
    n = dm_stream_encode_haptics(&hp, buf, sizeof buf);
    dm_stream_haptics_pkt hp2;
    assert(dm_stream_decode_haptics(buf, n, &hp2) == 1);
    assert(hp2.epoch == 9 && hp2.amp_high[0] == 0.8f);

    dm_stream_feedback_pkt fb = { 101, 2400, 15000, 1800, DM_SFB_REQ_IDR, 9999 };
    n = dm_stream_encode_feedback(&fb, buf, sizeof buf);
    dm_stream_feedback_pkt fb2;
    assert(dm_stream_decode_feedback(buf, n, &fb2) == 1);
    assert(fb2.last_frame_id == 101 && (fb2.flags & DM_SFB_REQ_IDR));

    uint32_t pong_ts = 0;
    n = dm_stream_encode_pong(0x12345678u, buf, sizeof buf);
    assert(n == 4 && dm_stream_decode_pong(buf, n, &pong_ts) == 1 && pong_ts == 0x12345678u);
    printf("PASS: all Beam Stream v1 payload serializers\n");
}

#ifdef __APPLE__
static _Atomic int g_enc_frames = 0;
static _Atomic int g_dec_frames = 0;
static _Atomic int g_dec_errors = 0;
static _Atomic int g_ps_count_seen = 0;
static CMVideoFormatDescriptionRef g_rebuilt_fd = NULL;
static VTDecompressionSessionRef g_dec_sess = NULL;

static void test_vt_dec_cb(void *refcon, void *src_refcon, OSStatus status,
                           VTDecodeInfoFlags flags, CVImageBufferRef img,
                           CMTime pts, CMTime dur) {
    (void)refcon; (void)src_refcon; (void)flags; (void)pts; (void)dur;
    if (status == noErr && img != NULL) {
        atomic_fetch_add(&g_dec_frames, 1);
    } else {
        fprintf(stderr, "FAIL: VTDecompressionSession decode callback status=%d img=%p\n", (int)status, (void *)img);
        atomic_fetch_add(&g_dec_errors, 1);
    }
}

static void test_vt_cb(void *refcon, void *src_refcon, OSStatus st, VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
    (void)refcon; (void)src_refcon; (void)flags;
    if (st != noErr || !sb || !CMSampleBufferDataIsReady(sb)) return;
    atomic_fetch_add(&g_enc_frames, 1);

    if (!g_rebuilt_fd) {
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
        assert(fmt != NULL);
        size_t count = 0;
        assert(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, NULL, NULL, &count, NULL) == noErr);
        assert(count >= 3 && count <= DM_STREAM_MAX_PARAM_SETS);
        atomic_store(&g_ps_count_seen, (int)count);

        dm_stream_video_config cfg;
        memset(&cfg, 0, sizeof cfg);
        cfg.codec = DM_SCODEC_HEVC;
        cfg.width = 1920;
        cfg.height = 1080;
        cfg.fps = 60;
        cfg.flags = DM_SFLAG_10BIT;
        for (size_t i = 0; i < count; i++) {
            const uint8_t *ps = NULL;
            size_t ps_len = 0;
            assert(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &ps_len, NULL, NULL) == noErr);
            assert(ps != NULL && ps_len > 0 && ps_len <= 1024);
            cfg.ps_data[cfg.ps_count] = ps;
            cfg.ps_lens[cfg.ps_count] = (uint16_t)ps_len;
            cfg.ps_count++;
        }

        uint8_t wire_cfg[1200];
        size_t wn = dm_stream_encode_video_config(&cfg, wire_cfg, sizeof wire_cfg);
        assert(wn > 0);
        dm_stream_video_config dec_cfg;
        assert(dm_stream_decode_video_config(wire_cfg, wn, &dec_cfg) == 1);
        assert(dec_cfg.ps_count == (uint8_t)count);

        const uint8_t *ptrs[DM_STREAM_MAX_PARAM_SETS];
        size_t sizes[DM_STREAM_MAX_PARAM_SETS];
        for (uint8_t i = 0; i < dec_cfg.ps_count; i++) {
            ptrs[i] = dec_cfg.ps_data[i];
            sizes[i] = dec_cfg.ps_lens[i];
        }
        OSStatus fst = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            kCFAllocatorDefault, dec_cfg.ps_count, ptrs, sizes, 4, NULL, &g_rebuilt_fd);
        assert(fst == noErr && g_rebuilt_fd != NULL);

        VTDecompressionOutputCallbackRecord cb_rec = { test_vt_dec_cb, NULL };
        OSStatus dst = VTDecompressionSessionCreate(
            NULL, g_rebuilt_fd, NULL, NULL, &cb_rec, &g_dec_sess);
        assert(dst == noErr && g_dec_sess != NULL);
    }

    CMBlockBufferRef src_bb = CMSampleBufferGetDataBuffer(sb);
    assert(src_bb != NULL);
    size_t len = CMBlockBufferGetDataLength(src_bb);
    assert(len > 0);
    CMBlockBufferRef dst_bb = NULL;
    assert(CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, len, kCFAllocatorDefault, NULL, 0, len,
        kCMBlockBufferAssureMemoryNowFlag, &dst_bb) == kCMBlockBufferNoErr);
    uint8_t *tmp = (uint8_t *)malloc(len);
    assert(tmp != NULL);
    assert(CMBlockBufferCopyDataBytes(src_bb, 0, len, tmp) == kCMBlockBufferNoErr);
    assert(CMBlockBufferReplaceDataBytes(tmp, dst_bb, 0, len) == kCMBlockBufferNoErr);
    free(tmp);

    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(sb),
        .decodeTimeStamp = kCMTimeInvalid
    };
    CMSampleBufferRef dec_sb = NULL;
    assert(CMSampleBufferCreateReady(
        kCFAllocatorDefault, dst_bb, g_rebuilt_fd, 1, 1, &timing, 1, &len, &dec_sb) == noErr);
    CFRelease(dst_bb);

    OSStatus rst = VTDecompressionSessionDecodeFrame(g_dec_sess, dec_sb, 0, NULL, NULL);
    assert(rst == noErr);
    VTDecompressionSessionWaitForAsynchronousFrames(g_dec_sess);
    CFRelease(dec_sb);
}

typedef struct {
    const int16_t *pcm;
    uint32_t frames;
    uint32_t consumed;
} test_opus_enc_ctx;

typedef struct {
    const uint8_t *data;
    uint32_t len;
    int consumed;
    AudioStreamPacketDescription pd;
} test_opus_dec_ctx;

enum { TEST_OPUS_NEED_MORE = -19999 };

static OSStatus test_opus_enc_in(AudioConverterRef conv, UInt32 *io_pkts, AudioBufferList *io_data,
                                 AudioStreamPacketDescription **out_desc, void *user) {
    (void)conv; (void)out_desc;
    test_opus_enc_ctx *c = (test_opus_enc_ctx *)user;
    uint32_t avail = c->frames - c->consumed;
    if (avail == 0) {
        *io_pkts = 0;
        io_data->mBuffers[0].mData = NULL;
        io_data->mBuffers[0].mDataByteSize = 0;
        return TEST_OPUS_NEED_MORE;
    }
    uint32_t take = *io_pkts > avail ? avail : *io_pkts;
    io_data->mBuffers[0].mData = (void *)(c->pcm + (size_t)c->consumed * 2);
    io_data->mBuffers[0].mDataByteSize = take * 4u;
    io_data->mBuffers[0].mNumberChannels = 2;
    c->consumed += take;
    *io_pkts = take;
    return noErr;
}

static OSStatus test_opus_dec_in(AudioConverterRef conv, UInt32 *io_pkts, AudioBufferList *io_data,
                                 AudioStreamPacketDescription **out_desc, void *user) {
    (void)conv;
    test_opus_dec_ctx *c = (test_opus_dec_ctx *)user;
    if (c->consumed) {
        *io_pkts = 0;
        return TEST_OPUS_NEED_MORE;
    }
    c->consumed = 1;
    io_data->mBuffers[0].mData = (void *)c->data;
    io_data->mBuffers[0].mDataByteSize = c->len;
    io_data->mBuffers[0].mNumberChannels = 2;
    c->pd.mStartOffset = 0;
    c->pd.mVariableFramesInPacket = 0;
    c->pd.mDataByteSize = c->len;
    if (out_desc) *out_desc = &c->pd;
    *io_pkts = 1;
    return noErr;
}

static void test_apple_hw_hevc_and_opus(void) {
    VTCompressionSessionRef sess = NULL;
    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(spec, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder, kCFBooleanTrue);
    OSStatus st = VTCompressionSessionCreate(NULL, 1920, 1080, kCMVideoCodecType_HEVC, spec, NULL, NULL, test_vt_cb, NULL, &sess);
    CFRelease(spec);
    assert(st == noErr && sess != NULL);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
    int max_gop = 0;
    CFNumberRef gop_num = CFNumberCreate(NULL, kCFNumberIntType, &max_gop);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_MaxKeyFrameInterval, gop_num);
    CFRelease(gop_num);
    int bitrate = 12000000;
    CFNumberRef br_num = CFNumberCreate(NULL, kCFNumberIntType, &bitrate);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_ConstantBitRate, br_num);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_AverageBitRate, br_num);
    CFRelease(br_num);
    VTCompressionSessionPrepareToEncodeFrames(sess);

    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(NULL, 1920, 1080, kCVPixelFormatType_32BGRA, NULL, &pb);
    assert(pb != NULL);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint32_t *px = (uint32_t *)CVPixelBufferGetBaseAddress(pb);
    size_t stride_u32 = CVPixelBufferGetBytesPerRow(pb) / 4;
    uint32_t seed = 0x12345678u;
    for (size_t y = 0; y < 1080; y++) {
        for (size_t x = 0; x < 1920; x++) {
            seed = seed * 1664525u + 1013904223u;
            px[y * stride_u32 + x] = seed;
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);

    const void *fk_keys[1] = { kVTEncodeFrameOptionKey_ForceKeyFrame };
    const void *fk_vals[1] = { kCFBooleanTrue };
    CFDictionaryRef fk_props = CFDictionaryCreate(
        NULL, fk_keys, fk_vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    for (int f = 0; f < 5; f++) {
        CMTime pts = CMTimeMake(f, 60);
        VTCompressionSessionEncodeFrame(sess, pb, pts, CMTimeMake(1, 60),
                                        f == 0 ? fk_props : NULL, NULL, NULL);
        VTCompressionSessionCompleteFrames(sess, pts);
        // Zero-frame-delay guarantee: frame f must emit and decode immediately without buffering.
        assert(atomic_load(&g_enc_frames) == f + 1);
        assert(atomic_load(&g_dec_frames) == f + 1);
    }
    CFRelease(fk_props);
    VTCompressionSessionCompleteFrames(sess, kCMTimeInvalid);
    CVPixelBufferRelease(pb);
    VTCompressionSessionInvalidate(sess);
    CFRelease(sess);
    if (g_dec_sess) {
        VTDecompressionSessionWaitForAsynchronousFrames(g_dec_sess);
        VTDecompressionSessionInvalidate(g_dec_sess);
        CFRelease(g_dec_sess);
        g_dec_sess = NULL;
    }
    if (g_rebuilt_fd) {
        CFRelease(g_rebuilt_fd);
        g_rebuilt_fd = NULL;
    }
    assert(atomic_load(&g_enc_frames) == 5);
    assert(atomic_load(&g_dec_errors) == 0);
    assert(atomic_load(&g_dec_frames) == 5);

    AudioStreamBasicDescription in_d = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
        .mChannelsPerFrame = 2, .mBitsPerChannel = 16
    };
    AudioStreamBasicDescription out_d = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatOpus,
        .mFramesPerPacket = 960, .mChannelsPerFrame = 2
    };
    AudioConverterRef enc = NULL, dec = NULL;
    assert(AudioConverterNew(&in_d, &out_d, &enc) == noErr && enc != NULL);
    assert(AudioConverterNew(&out_d, &in_d, &dec) == noErr && dec != NULL);
    UInt32 csz = 0;
    if (AudioConverterGetPropertyInfo(enc, kAudioConverterCompressionMagicCookie, &csz, NULL) == noErr && csz > 0 && csz <= 64) {
        uint8_t cookie[64];
        if (AudioConverterGetProperty(enc, kAudioConverterCompressionMagicCookie, &csz, cookie) == noErr) {
            assert(AudioConverterSetProperty(dec, kAudioConverterDecompressionMagicCookie, csz, cookie) == noErr);
        }
    }

    int16_t pcm_in[960 * 2], pcm_out[960 * 2];
    uint8_t opus_buf[1024], wire_aud[1200];
    // Test 200 silent packets (matching AudioRenderer boot silence like Fast Fusion) followed by 5 loud 440 Hz packets.
    for (int pkt = 0; pkt < 205; pkt++) {
        if (pkt < 200) {
            memset(pcm_in, 0, sizeof pcm_in);
        } else {
            for (int i = 0; i < 960; i++) {
                int16_t v = (int16_t)(sin((double)((pkt - 200) * 960 + i) * 2.0 * 3.141592653589793 * 440.0 / 48000.0) * 16000.0);
                pcm_in[i * 2 + 0] = v;
                pcm_in[i * 2 + 1] = v;
            }
        }
        test_opus_enc_ctx ectx = { pcm_in, 960, 0 };
        AudioBufferList ebl = { .mNumberBuffers = 1, .mBuffers = {{ .mNumberChannels = 2, .mDataByteSize = sizeof opus_buf, .mData = opus_buf }} };
        UInt32 enc_pkts = 1;
        AudioStreamPacketDescription epd = {0};
        OSStatus est = AudioConverterFillComplexBuffer(enc, test_opus_enc_in, &ectx, &enc_pkts, &ebl, &epd);
        uint32_t opus_bytes = epd.mDataByteSize > 0 ? epd.mDataByteSize : ebl.mBuffers[0].mDataByteSize;
        assert((est == noErr || est == TEST_OPUS_NEED_MORE) && enc_pkts == 1 && opus_bytes > 0);

        dm_stream_audio_pkt ap = { (uint32_t)(pkt + 1), (uint32_t)(pkt * 20000), 960, (uint16_t)opus_bytes, opus_buf };
        size_t wn = dm_stream_encode_audio(&ap, wire_aud, sizeof wire_aud);
        assert(wn > 0);
        dm_stream_audio_pkt ap_dec;
        assert(dm_stream_decode_audio(wire_aud, wn, &ap_dec) == 1 && ap_dec.frames == 960 && ap_dec.data_len == opus_bytes);

        test_opus_dec_ctx dctx = { ap_dec.data, ap_dec.data_len, 0, {0} };
        AudioBufferList dbl = { .mNumberBuffers = 1, .mBuffers = {{ .mNumberChannels = 2, .mDataByteSize = sizeof pcm_out, .mData = pcm_out }} };
        UInt32 dec_frames = 960;
        OSStatus dst = AudioConverterFillComplexBuffer(dec, test_opus_dec_in, &dctx, &dec_frames, &dbl, NULL);
        assert((dst == noErr || dst == TEST_OPUS_NEED_MORE) && dec_frames >= 800);
        if (pkt >= 200) {
            int peak = 0;
            for (UInt32 i = 0; i < dec_frames * 2; i++) {
                int a = pcm_out[i] < 0 ? -pcm_out[i] : pcm_out[i];
                if (a > peak) peak = a;
            }
            assert(peak > 10000);
        }
    }
    AudioConverterDispose(dec);
    AudioConverterDispose(enc);
    printf("PASS: macOS HW HEVC 1080p zero-delay encode -> %d param sets -> VTDecompressionSession decode (5/5 frames) + 205x 960-frame AudioToolbox Opus round-trip\n",
           atomic_load(&g_ps_count_seen));
}
#endif

static void fmt_hex32(const uint8_t in[32], char out[65]) {
    static const char hex[] = "0123456789abcdef";
    for (int i = 0; i < 32; i++) {
        out[i * 2 + 0] = hex[(in[i] >> 4) & 0xFu];
        out[i * 2 + 1] = hex[in[i] & 0xFu];
    }
    out[64] = '\0';
}

static void test_gameshare_slot_keys(void) {
    uint8_t master[32];
    for (int i = 0; i < 32; i++) master[i] = (uint8_t)i;

    uint8_t keys[DM_STREAM_MAX_PEERS][32];
    for (uint8_t s = 0; s < DM_STREAM_MAX_PEERS; s++) {
        dm_stream_derive_slot_key(master, s, keys[s]);
    }
    assert(memcmp(keys[0], master, 32) == 0);
    for (uint8_t a = 0; a < DM_STREAM_MAX_PEERS; a++) {
        for (uint8_t b = a + 1; b < DM_STREAM_MAX_PEERS; b++) {
            assert(memcmp(keys[a], keys[b], 32) != 0);
        }
    }
    static const char *const want_hex[DM_STREAM_MAX_PEERS - 1] = {
        "dfd17a10b6ade074821fec8bd641fc5afe60736e57350ddf4b2d230c2a2868ca",
        "bab8ddf9ad97a40996e82ad4684b194fdbde1ecda5c597526cda6185e389efc0",
        "f721c1bfd2058274ff99f73a29a594c4534401271e4d87db4d02e0258ca20659",
    };
    for (uint8_t s = 1; s < DM_STREAM_MAX_PEERS; s++) {
        char h[65];
        fmt_hex32(keys[s], h);
        printf("VECTOR slot %u: %s\n", (unsigned)s, h);
        assert(strcmp(h, want_hex[s - 1]) == 0);
    }

    // Multi-slot AEAD isolation: packet sealed with slot 1 key opens ONLY with slot 1 key.
    const uint8_t msg[] = "NX18 GameShare slot-1 isolated frame";
    uint8_t wire[256], out[256];
    size_t wn = dm_stream_pack(keys[1], DM_STREAM_DIR_H2C, DM_SPKT_HAPTICS, 0, 7,
                               msg, sizeof msg, wire, sizeof wire);
    assert(wn == DM_STREAM_HDR_LEN + sizeof msg + DM_STREAM_TAG_LEN);
    dm_stream_hdr hdr;
    size_t plen = 0;
    assert(dm_stream_unpack(keys[1], DM_STREAM_DIR_H2C, wire, wn, &hdr, out, sizeof out, &plen) == 1);
    assert(plen == sizeof msg && memcmp(out, msg, sizeof msg) == 0);
    assert(dm_stream_unpack(keys[0], DM_STREAM_DIR_H2C, wire, wn, &hdr, out, sizeof out, &plen) == 0);
    assert(dm_stream_unpack(keys[2], DM_STREAM_DIR_H2C, wire, wn, &hdr, out, sizeof out, &plen) == 0);
    assert(dm_stream_unpack(keys[3], DM_STREAM_DIR_H2C, wire, wn, &hdr, out, sizeof out, &plen) == 0);
    printf("PASS: GameShare per-slot key derivation and multi-slot AEAD isolation\n");
}

static void test_cauchy_rs_fec_burst_recovery(void) {
    uint8_t f0[1150], f1[1150], f2[1150], f3[1150], f4[513], f5[1150];
    for (size_t i = 0; i < sizeof f0; i++) f0[i] = (uint8_t)(i * 3 + 1);
    for (size_t i = 0; i < sizeof f1; i++) f1[i] = (uint8_t)(i * 5 + 2);
    for (size_t i = 0; i < sizeof f2; i++) f2[i] = (uint8_t)(i * 11 + 3);
    for (size_t i = 0; i < sizeof f3; i++) f3[i] = (uint8_t)(i * 13 + 4);
    for (size_t i = 0; i < sizeof f4; i++) f4[i] = (uint8_t)(i * 17 + 5);
    for (size_t i = 0; i < sizeof f5; i++) f5[i] = (uint8_t)(i * 19 + 6);
    const uint8_t *ptrs[6] = { f0, f1, f2, f3, f4, f5 };
    uint16_t lens[6] = { 1150, 1150, 1150, 1150, 513, 1150 };

    // Verify NEON vs scalar GF(256) multiply-add bit-exactness across non-16B tail lengths.
    uint8_t dst_neon[277], dst_scalar[277];
    for (size_t i = 0; i < sizeof dst_neon; i++) dst_neon[i] = dst_scalar[i] = (uint8_t)(i * 29 + 7);
    for (uint8_t coeff = 0; coeff < 255; coeff += 17) {
        dm_gf256_mul_add_region(dst_neon, f0, coeff, sizeof dst_neon);
        dm_gf256_mul_add_region_scalar(dst_scalar, f0, coeff, sizeof dst_scalar);
        assert(memcmp(dst_neon, dst_scalar, sizeof dst_neon) == 0);
    }

    uint8_t pbuf[DM_STREAM_RS_MAX_PARITY][DM_STREAM_MAX_FRAG + 2];
    uint8_t *pout[DM_STREAM_RS_MAX_PARITY] = { pbuf[0], pbuf[1], pbuf[2], pbuf[3] };
    uint16_t shard_len = 0;
    assert(dm_stream_fec_rs_encode(ptrs, lens, 6, 4, pout, &shard_len) == 1);
    assert(shard_len == 1152);

    // Consecutive 1, 2, 3, and 4 packet burst losses (including short tail f4).
    const int cases[][4] = {
        { 0, -1, -1, -1 },
        { 4, -1, -1, -1 },
        { 1, 2, -1, -1 },
        { 3, 4, -1, -1 },
        { 0, 1, 2, -1 },
        { 2, 3, 4, -1 },
        { 0, 1, 2, 3 },
        { 1, 2, 3, 4 },
        { 2, 3, 4, 5 },
        { 0, 2, 4, 5 },
    };
    for (size_t ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ci++) {
        int miss[4], mcnt = 0;
        const uint8_t *avail[6] = { f0, f1, f2, f3, f4, f5 };
        for (int k = 0; k < 4; k++) {
            if (cases[ci][k] >= 0) {
                miss[mcnt++] = cases[ci][k];
                avail[cases[ci][k]] = NULL;
            }
        }
        const uint8_t *pp[4];
        uint8_t pidx[4];
        uint8_t rbuf[4][DM_STREAM_MAX_FRAG + 2];
        uint8_t *rout[4] = { rbuf[0], rbuf[1], rbuf[2], rbuf[3] };
        uint16_t rlens[4] = {0};
        for (int t = 0; t < mcnt; t++) {
            int p_i = (int)((ci + (size_t)t) % 4u);
            pp[t] = pbuf[p_i];
            pidx[t] = (uint8_t)p_i;
        }
        assert(dm_stream_fec_rs_recover(avail, lens, 6, pp, pidx, mcnt, shard_len, miss, mcnt, rout, rlens) == 1);
        for (int u = 0; u < mcnt; u++) {
            int idx = miss[u];
            assert(rlens[u] == lens[idx]);
            assert(memcmp(rbuf[u], ptrs[idx], lens[idx]) == 0);
        }
    }

    // 500 deterministic pseudo-random 1..4 erasure trials.
    uint32_t rng = 0xC0FFEE42u;
    for (int trial = 0; trial < 500; trial++) {
        rng = rng * 1664525u + 1013904223u;
        int mcnt = 1 + (int)((rng >> 28) & 3u);
        int miss[4], used[6] = {0};
        const uint8_t *avail[6] = { f0, f1, f2, f3, f4, f5 };
        for (int u = 0; u < mcnt; u++) {
            int idx;
            do {
                rng = rng * 1664525u + 1013904223u;
                idx = (int)(rng % 6u);
            } while (used[idx]);
            used[idx] = 1;
            miss[u] = idx;
            avail[idx] = NULL;
        }
        int p_used[4] = {0};
        const uint8_t *pp[4];
        uint8_t pidx[4];
        for (int t = 0; t < mcnt; t++) {
            int pi;
            do {
                rng = rng * 1664525u + 1013904223u;
                pi = (int)(rng & 3u);
            } while (p_used[pi]);
            p_used[pi] = 1;
            pp[t] = pbuf[pi];
            pidx[t] = (uint8_t)pi;
        }
        uint8_t rbuf[4][DM_STREAM_MAX_FRAG + 2];
        uint8_t *rout[4] = { rbuf[0], rbuf[1], rbuf[2], rbuf[3] };
        uint16_t rlens[4] = {0};
        assert(dm_stream_fec_rs_recover(avail, lens, 6, pp, pidx, mcnt, shard_len, miss, mcnt, rout, rlens) == 1);
        for (int u = 0; u < mcnt; u++) {
            assert(rlens[u] == lens[miss[u]]);
            assert(memcmp(rbuf[u], ptrs[miss[u]], lens[miss[u]]) == 0);
        }
    }

    // Wire round-trips for DM_SPKT_VIDEO_FEC_RS and DM_SPKT_PUNCH_REQ.
    uint8_t wire[DM_STREAM_MAX_PACKET];
    dm_stream_video_fec_rs frs = {
        .frame_id = 1234u, .group_start = 6u, .group_count = 6u,
        .parity_idx = 2u, .parity_count = 4u, .reserved = 0u,
        .shard_len = shard_len, .parity = pbuf[2]
    };
    size_t fn = dm_stream_encode_video_fec_rs(&frs, wire, sizeof wire);
    assert(fn > 0);
    dm_stream_video_fec_rs frs2;
    assert(dm_stream_decode_video_fec_rs(wire, fn, &frs2) == 1);
    assert(frs2.frame_id == 1234u && frs2.parity_idx == 2u && frs2.shard_len == shard_len);
    assert(memcmp(frs2.parity, pbuf[2], shard_len) == 0);

    dm_stream_punch_req prq = { .slot = 1u, .family = 4u, .port = 49152u, .addr = { 198, 51, 100, 42 } };
    size_t pn = dm_stream_encode_punch_req(&prq, wire, sizeof wire);
    assert(pn > 0);
    dm_stream_punch_req prq2;
    assert(dm_stream_decode_punch_req(wire, pn, &prq2) == 1);
    assert(prq2.slot == 1u && prq2.family == 4u && prq2.port == 49152u);
    assert(memcmp(prq2.addr, prq.addr, 4) == 0);
    printf("PASS: Cauchy GF(256) RS-FEC burst recovery (1..4 drops, 500 trials, NEON==scalar, wire)\n");
}

static void test_rfc8489_stun(void) {
    uint8_t txid[12] = { 1,2,3,4,5,6,7,8,9,10,11,12 };
    uint8_t req[20];
    size_t rn = dm_stun_build_binding_req(txid, req);
    assert(rn == 20 && dm_stun_is_pkt(req, rn) == 1);

    // Must not collide with NX1S stream packets.
    uint8_t nx1s[20] = { 'N', 'X', '1', 'S' };
    assert(dm_stun_is_pkt(nx1s, sizeof nx1s) == 0);

    // Synthetic RFC 8489 IPv4 XOR-MAPPED-ADDRESS response: 198.51.100.42:49152
    uint8_t resp4[32] = {0};
    resp4[0] = 0x01; resp4[1] = 0x01;
    resp4[2] = 0x00; resp4[3] = 12;
    resp4[4] = 0x21; resp4[5] = 0x12; resp4[6] = 0xA4; resp4[7] = 0x42;
    memcpy(resp4 + 8, txid, 12);
    resp4[20] = 0x00; resp4[21] = 0x20;
    resp4[22] = 0x00; resp4[23] = 0x08;
    resp4[24] = 0x00; resp4[25] = 0x01;
    uint16_t xport = 49152u ^ 0x2112u;
    resp4[26] = (uint8_t)(xport >> 8);
    resp4[27] = (uint8_t)(xport & 0xFFu);
    resp4[28] = 198u ^ 0x21u;
    resp4[29] = 51u  ^ 0x12u;
    resp4[30] = 100u ^ 0xA4u;
    resp4[31] = 42u  ^ 0x42u;
    dm_stun_addr out;
    assert(dm_stun_parse_binding_resp(resp4, sizeof resp4, txid, &out) == 1);
    assert(out.family == 4 && out.port == 49152u && strcmp(out.ip_str, "198.51.100.42") == 0);

    // Wrong txid rejected.
    uint8_t bad_txid[12] = {0};
    assert(dm_stun_parse_binding_resp(resp4, sizeof resp4, bad_txid, &out) == 0);

    // Synthetic RFC 8489 IPv6 XOR-MAPPED-ADDRESS response: 2001:db8::1:50000
    uint8_t resp6[44] = {0};
    resp6[0] = 0x01; resp6[1] = 0x01;
    resp6[2] = 0x00; resp6[3] = 24;
    resp6[4] = 0x21; resp6[5] = 0x12; resp6[6] = 0xA4; resp6[7] = 0x42;
    memcpy(resp6 + 8, txid, 12);
    resp6[20] = 0x00; resp6[21] = 0x20;
    resp6[22] = 0x00; resp6[23] = 20;
    resp6[24] = 0x00; resp6[25] = 0x02;
    uint16_t xport6 = 50000u ^ 0x2112u;
    resp6[26] = (uint8_t)(xport6 >> 8);
    resp6[27] = (uint8_t)(xport6 & 0xFFu);
    static const uint8_t ip6[16] = { 0x20,0x01,0x0d,0xb8,0,0,0,0,0,0,0,0,0,0,0,1 };
    for (int i = 0; i < 4; i++) resp6[28 + i] = ip6[i] ^ resp6[4 + i];
    for (int i = 0; i < 12; i++) resp6[32 + i] = ip6[4 + i] ^ txid[i];
    assert(dm_stun_parse_binding_resp(resp6, sizeof resp6, txid, &out) == 1);
    assert(out.family == 6 && out.port == 50000u && strcmp(out.ip_str, "2001:db8::1") == 0);
    printf("PASS: RFC 8489 STUN Binding req/resp (IPv4 + IPv6 + NX1S disambiguation)\n");
}

static void test_chacha20_neon_parity(void) {
    uint8_t key[32], nonce[12];
    for (int i = 0; i < 32; i++) key[i] = (uint8_t)(i * 13 + 7);
    for (int i = 0; i < 12; i++) nonce[i] = (uint8_t)(i * 29 + 5);
    static const size_t lens[] = { 0, 1, 63, 64, 65, 191, 255, 256, 257, 511, 512, 513, 1150, 1400 };
    static const uint32_t ctrs[] = { 0u, 1u, 7u, 1023u };
    uint8_t in[1400], got[1400], ref[1400], blk[64];
    for (size_t i = 0; i < sizeof in; i++) in[i] = (uint8_t)((i * 37 + 11) & 0xFF);

    for (size_t ci = 0; ci < sizeof ctrs / sizeof ctrs[0]; ci++) {
        uint32_t ctr0 = ctrs[ci];
        for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
            size_t len = lens[li];
            memset(got, 0xCC, sizeof got);
            memset(ref, 0xCC, sizeof ref);
            dm_chacha20_xor(key, ctr0, nonce, in, len, got);

            uint32_t c = ctr0;
            size_t off = 0;
            while (off < len) {
                dm_chacha20_block(key, c++, nonce, blk);
                size_t n = len - off;
                if (n > 64) n = 64;
                for (size_t i = 0; i < n; i++) ref[off + i] = in[off + i] ^ blk[i];
                off += n;
            }
            assert(memcmp(got, ref, len) == 0);
            if (len < sizeof got) assert(got[len] == 0xCC);
        }
    }
    printf("PASS: ChaCha20 NEON 4-block parity across lengths 0..1400 and counters\n");
}

int main(void) {
    test_rfc8439_vector();
    test_chacha20_neon_parity();
    test_pack_unpack_and_replay();
    test_gameshare_slot_keys();
    test_xor_fec_recovery();
    test_cauchy_rs_fec_burst_recovery();
    test_rfc8489_stun();
    test_serializers();
#ifdef __APPLE__
    test_apple_hw_hevc_and_opus();
#endif
    printf("ALL t_stream tests passed.\n");
    return 0;
}
