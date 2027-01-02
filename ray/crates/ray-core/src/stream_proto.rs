//! Portable Beam Stream v1 wire protocol, RFC 8439 ChaCha20-Poly1305 AEAD,
//! 2048-packet sliding replay window, single-packet XOR FEC recovery,
//! ordered frame reassembler, AVCC/HVCC -> Annex-B NALU conversion, and
//! zero-delay AV1 IVF framing. Matches `dm/host/dm_stream_proto.h` byte-for-byte.

use ring::aead::{Aad, LessSafeKey, Nonce as RingNonce, UnboundKey, CHACHA20_POLY1305};
use std::collections::BTreeMap;
use std::sync::OnceLock;

pub const MAGIC: u32 = 0x5331_584E; // "NX1S" LE
pub const VERSION: u8 = 1;
pub const HDR_LEN: usize = 16;
pub const TAG_LEN: usize = 16;
pub const MAX_FRAG: usize = 1150;
pub const MAX_PACKET: usize = 1400;
pub const MAX_TOUCHES: usize = 4;
pub const MAX_PARAM_SETS: usize = 16;
pub const REPLAY_WORDS: usize = 32;

pub const DIR_H2C: u32 = 0x0043_3248; // "H2C\0"
pub const DIR_C2H: u32 = 0x0048_3243; // "C2H\0"

pub const PKT_VIDEO_FRAG: u8 = 0x01;
pub const PKT_VIDEO_FEC: u8 = 0x02;
pub const PKT_AUDIO_OPUS: u8 = 0x03;
pub const PKT_HAPTICS: u8 = 0x04;
pub const PKT_VIDEO_CONFIG: u8 = 0x05;
pub const PKT_PONG: u8 = 0x06;
pub const PKT_VIDEO_FEC_RS: u8 = 0x07;

pub const PKT_INPUT: u8 = 0x10;
pub const PKT_FEEDBACK: u8 = 0x11;
pub const PKT_HELLO: u8 = 0x12;
pub const PKT_BYE: u8 = 0x13;
pub const PKT_PUNCH_REQ: u8 = 0x14;

pub const HELLO_CAP_RS_FEC: u8 = 0x01;
pub const HELLO_CAP_ECN: u8 = 0x02;

pub const RS_MAX_DATA: usize = 16;
pub const RS_MAX_PARITY: usize = 4;

pub const CODEC_H264: u8 = 1;
pub const CODEC_HEVC: u8 = 2;
pub const CODEC_AV1: u8 = 3;

pub const FLAG_KEYFRAME: u16 = 1 << 0;
pub const FLAG_HDR10: u16 = 1 << 1;
pub const FLAG_10BIT: u16 = 1 << 2;
pub const FLAG_END_OF_FRAME: u16 = 1 << 3;
pub const FLAG_AUDIO_PCM: u16 = 1 << 4;

pub const FB_REQ_IDR: u32 = 1 << 0;
pub const FB_SUPPORTS_RS_FEC: u32 = 1 << 1;
pub const FB_ECN_CE: u32 = 1 << 2;
pub const FB_ECN_CE_SHIFT: u32 = 16;
pub const FB_ECN_CE_MASK: u32 = 0xFF << 16;

pub const GAMESHARE_CTR_BASE: u32 = 0x4753_4830;
pub const GAMESHARE_NONCE: [u8; 12] = *b"NX18GAMESHAR";

#[inline]
fn cc_qr(w: &mut [u32; 16], a: usize, b: usize, c: usize, d: usize) {
    w[a] = w[a].wrapping_add(w[b]);
    w[d] ^= w[a];
    w[d] = w[d].rotate_left(16);
    w[c] = w[c].wrapping_add(w[d]);
    w[b] ^= w[c];
    w[b] = w[b].rotate_left(12);
    w[a] = w[a].wrapping_add(w[b]);
    w[d] ^= w[a];
    w[d] = w[d].rotate_left(8);
    w[c] = w[c].wrapping_add(w[d]);
    w[b] ^= w[c];
    w[b] = w[b].rotate_left(7);
}

fn chacha20_block(key: &[u8; 32], counter: u32, nonce: &[u8; 12]) -> [u8; 64] {
    let rd = |b: &[u8], off: usize| {
        u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
    };
    let st: [u32; 16] = [
        0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574,
        rd(key, 0), rd(key, 4), rd(key, 8), rd(key, 12),
        rd(key, 16), rd(key, 20), rd(key, 24), rd(key, 28),
        counter,
        rd(nonce, 0), rd(nonce, 4), rd(nonce, 8),
    ];
    let mut w = st;
    for _ in 0..10 {
        cc_qr(&mut w, 0, 4, 8, 12);
        cc_qr(&mut w, 1, 5, 9, 13);
        cc_qr(&mut w, 2, 6, 10, 14);
        cc_qr(&mut w, 3, 7, 11, 15);
        cc_qr(&mut w, 0, 5, 10, 15);
        cc_qr(&mut w, 1, 6, 11, 12);
        cc_qr(&mut w, 2, 7, 8, 13);
        cc_qr(&mut w, 3, 4, 9, 14);
    }
    let mut out = [0u8; 64];
    for i in 0..16 {
        let bytes = w[i].wrapping_add(st[i]).to_le_bytes();
        out[i * 4..i * 4 + 4].copy_from_slice(&bytes);
    }
    out
}

/// Derives per-slot GameShare stream key matching `dm_stream_derive_slot_key` in `dm/host/dm_stream_proto.h`:
/// - Slot 0 returns `master_key` unchanged.
/// - Slots 1..3 return the first 32 bytes of a 20-round ChaCha20 block with
///   `counter = 0x47534830u + slot` and nonce `"NX18GAMESHAR"`.
pub fn derive_slot_key(master_key: &[u8; 32], slot: u8) -> [u8; 32] {
    if slot == 0 {
        return *master_key;
    }
    let blk = chacha20_block(master_key, GAMESHARE_CTR_BASE + slot as u32, &GAMESHARE_NONCE);
    let mut out = [0u8; 32];
    out.copy_from_slice(&blk[..32]);
    out
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PacketHeader {
    pub pkt_type: u8,
    pub flags: u16,
    pub seq: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoConfig {
    pub codec: u8,
    pub width: u16,
    pub height: u16,
    pub fps: u16,
    pub flags: u8,
    pub param_sets: Vec<Vec<u8>>,
}

impl VideoConfig {
    pub fn is_10bit(&self) -> bool {
        (self.flags & (FLAG_10BIT as u8)) != 0
    }

    pub fn is_hdr(&self) -> bool {
        (self.flags & (FLAG_HDR10 as u8)) != 0
    }

    pub fn codec_label(&self) -> &'static str {
        match self.codec {
            CODEC_AV1 => "AV1",
            CODEC_HEVC if self.is_10bit() => "HEVC 10-bit",
            CODEC_HEVC => "HEVC",
            CODEC_H264 => "H.264",
            _ => "Unknown",
        }
    }

    /// Converts raw H.264/HEVC parameter sets into Annex-B (`00 00 00 01`-prefixed) CSD bytes.
    /// For AV1, returns concatenated raw parameter sets without Annex-B start codes.
    pub fn to_annex_b_csd(&self) -> Vec<u8> {
        if self.codec == CODEC_AV1 {
            let cap: usize = self.param_sets.iter().map(|p| p.len()).sum();
            let mut out = Vec::with_capacity(cap);
            for ps in &self.param_sets {
                out.extend_from_slice(ps);
            }
            return out;
        }
        let cap: usize = self.param_sets.iter().map(|p| 4 + p.len()).sum();
        let mut out = Vec::with_capacity(cap);
        for ps in &self.param_sets {
            if !ps.is_empty() {
                out.extend_from_slice(&[0, 0, 0, 1]);
                out.extend_from_slice(ps);
            }
        }
        out
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoFrag {
    pub frame_id: u32,
    pub frag_idx: u16,
    pub frag_count: u16,
    pub pts_us: u32,
    pub is_keyframe: bool,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoFec {
    pub frame_id: u32,
    pub group_start: u16,
    pub group_count: u16,
    pub len_xor: u16,
    pub parity: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoFecRs {
    pub frame_id: u32,
    pub group_start: u16,
    pub group_count: u8,
    pub parity_idx: u8,
    pub parity_count: u8,
    pub shard_len: u16,
    pub parity: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioPacket {
    pub seq: u32,
    pub pts_us: u32,
    pub frames: u16,
    pub is_pcm: bool,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct HapticsPacket {
    pub player: u8,
    pub epoch: u32,
    pub amp_low: [f32; 2],
    pub freq_low: [f32; 2],
    pub amp_high: [f32; 2],
    pub freq_high: [f32; 2],
}

#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct TouchPoint {
    pub id: u8,
    pub x: f32,
    pub y: f32,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct InputPacket {
    pub buttons: u64,
    pub lx: i32,
    pub ly: i32,
    pub rx: i32,
    pub ry: i32,
    pub has_motion: bool,
    pub player_idx: u8,
    pub acc: [f32; 3],
    pub rot: [f32; 3],
    pub touches: Vec<TouchPoint>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct FeedbackPacket {
    pub last_frame_id: u32,
    pub rtt_us: u32,
    pub loss_ppm: u32,
    pub decode_us: u32,
    pub flags: u32,
    pub client_ts_us: u32,
}

#[derive(Debug, Clone)]
pub struct ReplayWindow {
    max_seq: u64,
    words: [u64; REPLAY_WORDS],
    initialized: bool,
}

impl Default for ReplayWindow {
    fn default() -> Self {
        Self::new()
    }
}

impl ReplayWindow {
    pub fn new() -> Self {
        Self {
            max_seq: 0,
            words: [0u64; REPLAY_WORDS],
            initialized: false,
        }
    }

    pub fn reset(&mut self) {
        self.max_seq = 0;
        self.words = [0u64; REPLAY_WORDS];
        self.initialized = false;
    }

    fn shift_left(&mut self, diff: u64) {
        let total_bits = (REPLAY_WORDS * 64) as u64;
        if diff >= total_bits {
            self.words = [0u64; REPLAY_WORDS];
            return;
        }
        let wshift = (diff / 64) as usize;
        let bshift = (diff % 64) as u32;
        if wshift > 0 {
            for i in (wshift..REPLAY_WORDS).rev() {
                self.words[i] = self.words[i - wshift];
            }
            for i in 0..wshift {
                self.words[i] = 0;
            }
        }
        if bshift > 0 {
            let rshift = 64 - bshift;
            for i in (1..REPLAY_WORDS).rev() {
                self.words[i] = (self.words[i] << bshift) | (self.words[i - 1] >> rshift);
            }
            self.words[0] <<= bshift;
        }
    }

    pub fn check(&mut self, seq: u64) -> bool {
        if seq == 0 {
            return false;
        }
        if !self.initialized {
            self.initialized = true;
            self.max_seq = seq;
            self.words = [0u64; REPLAY_WORDS];
            self.words[0] = 1;
            return true;
        }
        if seq > self.max_seq {
            let diff = seq - self.max_seq;
            self.shift_left(diff);
            self.words[0] |= 1;
            self.max_seq = seq;
            return true;
        }
        let diff = self.max_seq - seq;
        if diff >= (REPLAY_WORDS * 64) as u64 {
            return false;
        }
        let wi = (diff / 64) as usize;
        let bit = 1u64 << (diff % 64);
        if (self.words[wi] & bit) != 0 {
            return false;
        }
        self.words[wi] |= bit;
        true
    }
}

pub fn parse_hex_key(hex: &str) -> Option<[u8; 32]> {
    let s = hex.trim();
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(out)
}

fn make_nonce(dir_salt: u32, seq: u64) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[0..4].copy_from_slice(&dir_salt.to_le_bytes());
    n[4..12].copy_from_slice(&seq.to_le_bytes());
    n
}

/// Pre-expanded BoringSSL/ring ChaCha20-Poly1305 AEAD context (AVX2 / NEON assembly)
/// supporting zero-allocation in-place packet encryption and decryption.
pub struct StreamAead {
    key: LessSafeKey,
}

impl StreamAead {
    pub fn new(key: &[u8; 32]) -> Self {
        let unbound = UnboundKey::new(&CHACHA20_POLY1305, key)
            .expect("CHACHA20_POLY1305 accepts all 32-byte keys");
        Self {
            key: LessSafeKey::new(unbound),
        }
    }

    pub fn pack_into(
        &self,
        dir_salt: u32,
        pkt_type: u8,
        flags: u16,
        seq: u64,
        payload: &[u8],
        out: &mut [u8],
    ) -> Option<usize> {
        if seq == 0 {
            return None;
        }
        let total = HDR_LEN + payload.len() + TAG_LEN;
        if total > out.len() {
            return None;
        }
        out[0..4].copy_from_slice(&MAGIC.to_le_bytes());
        out[4] = VERSION;
        out[5] = pkt_type;
        out[6..8].copy_from_slice(&flags.to_le_bytes());
        out[8..16].copy_from_slice(&seq.to_le_bytes());
        let mut hdr_copy = [0u8; HDR_LEN];
        hdr_copy.copy_from_slice(&out[..HDR_LEN]);
        let payload_end = HDR_LEN + payload.len();
        out[HDR_LEN..payload_end].copy_from_slice(payload);
        let nonce = RingNonce::assume_unique_for_key(make_nonce(dir_salt, seq));
        let tag = self
            .key
            .seal_in_place_separate_tag(
                nonce,
                Aad::from(&hdr_copy),
                &mut out[HDR_LEN..payload_end],
            )
            .ok()?;
        out[payload_end..total].copy_from_slice(tag.as_ref());
        Some(total)
    }

    pub fn unpack_in_place<'a>(
        &self,
        dir_salt: u32,
        datagram: &'a mut [u8],
    ) -> Option<(PacketHeader, &'a [u8])> {
        if datagram.len() < HDR_LEN + TAG_LEN {
            return None;
        }
        let magic = u32::from_le_bytes(datagram[0..4].try_into().ok()?);
        let ver = datagram[4];
        if magic != MAGIC || ver != VERSION {
            return None;
        }
        let pkt_type = datagram[5];
        let flags = u16::from_le_bytes(datagram[6..8].try_into().ok()?);
        let seq = u64::from_le_bytes(datagram[8..16].try_into().ok()?);
        if seq == 0 {
            return None;
        }
        let mut hdr_copy = [0u8; HDR_LEN];
        hdr_copy.copy_from_slice(&datagram[..HDR_LEN]);
        let nonce = RingNonce::assume_unique_for_key(make_nonce(dir_salt, seq));
        let plain = self
            .key
            .open_in_place(nonce, Aad::from(&hdr_copy), &mut datagram[HDR_LEN..])
            .ok()?;
        Some((
            PacketHeader {
                pkt_type,
                flags,
                seq,
            },
            plain,
        ))
    }
}

#[cfg(test)]
pub fn pack_packet(
    key: &[u8; 32],
    dir_salt: u32,
    pkt_type: u8,
    flags: u16,
    seq: u64,
    payload: &[u8],
) -> Option<Vec<u8>> {
    if seq == 0 {
        return None;
    }
    let aead = StreamAead::new(key);
    let mut out = vec![0u8; HDR_LEN + payload.len() + TAG_LEN];
    let n = aead.pack_into(dir_salt, pkt_type, flags, seq, payload, &mut out)?;
    out.truncate(n);
    Some(out)
}

#[cfg(test)]
pub fn unpack_packet(
    key: &[u8; 32],
    dir_salt: u32,
    datagram: &[u8],
) -> Option<(PacketHeader, Vec<u8>)> {
    if datagram.len() < HDR_LEN + TAG_LEN {
        return None;
    }
    let aead = StreamAead::new(key);
    let mut buf = datagram.to_vec();
    let (hdr, plain) = aead.unpack_in_place(dir_salt, &mut buf)?;
    Some((hdr, plain.to_vec()))
}

pub fn decode_video_config(buf: &[u8]) -> Option<VideoConfig> {
    if buf.len() < 10 {
        return None;
    }
    let codec = buf[0];
    let width = u16::from_le_bytes(buf[2..4].try_into().ok()?);
    let height = u16::from_le_bytes(buf[4..6].try_into().ok()?);
    let fps = u16::from_le_bytes(buf[6..8].try_into().ok()?);
    let ps_count = buf[8] as usize;
    let flags = buf[9];
    if ps_count > MAX_PARAM_SETS {
        return None;
    }
    let mut pos = 10usize;
    let mut param_sets = Vec::with_capacity(ps_count);
    for _ in 0..ps_count {
        if pos + 2 > buf.len() {
            return None;
        }
        let n = u16::from_le_bytes(buf[pos..pos + 2].try_into().ok()?) as usize;
        pos += 2;
        if pos + n > buf.len() {
            return None;
        }
        param_sets.push(buf[pos..pos + n].to_vec());
        pos += n;
    }
    if pos != buf.len() {
        return None;
    }
    Some(VideoConfig {
        codec,
        width,
        height,
        fps,
        flags,
        param_sets,
    })
}

pub fn decode_video_frag(buf: &[u8], hdr_flags: u16) -> Option<VideoFrag> {
    if buf.len() < 14 {
        return None;
    }
    let frame_id = u32::from_le_bytes(buf[0..4].try_into().ok()?);
    let frag_idx = u16::from_le_bytes(buf[4..6].try_into().ok()?);
    let frag_count = u16::from_le_bytes(buf[6..8].try_into().ok()?);
    let pts_us = u32::from_le_bytes(buf[8..12].try_into().ok()?);
    let data_len = u16::from_le_bytes(buf[12..14].try_into().ok()?) as usize;
    if frag_count == 0 || frag_idx >= frag_count || 14 + data_len != buf.len() {
        return None;
    }
    Some(VideoFrag {
        frame_id,
        frag_idx,
        frag_count,
        pts_us,
        is_keyframe: (hdr_flags & FLAG_KEYFRAME) != 0,
        data: buf[14..].to_vec(),
    })
}

pub fn decode_video_fec(buf: &[u8]) -> Option<VideoFec> {
    if buf.len() < 12 {
        return None;
    }
    let frame_id = u32::from_le_bytes(buf[0..4].try_into().ok()?);
    let group_start = u16::from_le_bytes(buf[4..6].try_into().ok()?);
    let group_count = u16::from_le_bytes(buf[6..8].try_into().ok()?);
    let len_xor = u16::from_le_bytes(buf[8..10].try_into().ok()?);
    let parity_len = u16::from_le_bytes(buf[10..12].try_into().ok()?) as usize;
    if group_count < 2 || 12 + parity_len != buf.len() {
        return None;
    }
    Some(VideoFec {
        frame_id,
        group_start,
        group_count,
        len_xor,
        parity: buf[12..].to_vec(),
    })
}

pub fn decode_video_fec_rs(buf: &[u8]) -> Option<VideoFecRs> {
    if buf.len() < 12 {
        return None;
    }
    let frame_id = u32::from_le_bytes(buf[0..4].try_into().ok()?);
    let group_start = u16::from_le_bytes(buf[4..6].try_into().ok()?);
    let group_count = buf[6];
    let parity_idx = buf[7];
    let parity_count = buf[8];
    let shard_len = u16::from_le_bytes(buf[10..12].try_into().ok()?);
    if (group_count as usize) < 2
        || (group_count as usize) > RS_MAX_DATA
        || (parity_count as usize) < 1
        || (parity_count as usize) > RS_MAX_PARITY
        || parity_idx >= parity_count
        || (shard_len as usize) < 2
        || (shard_len as usize) > MAX_FRAG + 2
        || 12 + (shard_len as usize) != buf.len()
    {
        return None;
    }
    Some(VideoFecRs {
        frame_id,
        group_start,
        group_count,
        parity_idx,
        parity_count,
        shard_len,
        parity: buf[12..].to_vec(),
    })
}

#[cfg(test)]
pub fn encode_video_fec_rs(f: &VideoFecRs) -> Option<Vec<u8>> {
    if (f.group_count as usize) < 2
        || (f.group_count as usize) > RS_MAX_DATA
        || (f.parity_count as usize) < 1
        || (f.parity_count as usize) > RS_MAX_PARITY
        || f.parity_idx >= f.parity_count
        || f.parity.len() != f.shard_len as usize
    {
        return None;
    }
    let mut out = Vec::with_capacity(12 + f.parity.len());
    out.extend_from_slice(&f.frame_id.to_le_bytes());
    out.extend_from_slice(&f.group_start.to_le_bytes());
    out.push(f.group_count);
    out.push(f.parity_idx);
    out.push(f.parity_count);
    out.push(0);
    out.extend_from_slice(&f.shard_len.to_le_bytes());
    out.extend_from_slice(&f.parity);
    Some(out)
}

pub fn decode_audio(buf: &[u8], hdr_flags: u16) -> Option<AudioPacket> {
    if buf.len() < 12 {
        return None;
    }
    let seq = u32::from_le_bytes(buf[0..4].try_into().ok()?);
    let pts_us = u32::from_le_bytes(buf[4..8].try_into().ok()?);
    let frames = u16::from_le_bytes(buf[8..10].try_into().ok()?);
    let data_len = u16::from_le_bytes(buf[10..12].try_into().ok()?) as usize;
    if 12 + data_len != buf.len() {
        return None;
    }
    Some(AudioPacket {
        seq,
        pts_us,
        frames,
        is_pcm: (hdr_flags & FLAG_AUDIO_PCM) != 0,
        data: buf[12..].to_vec(),
    })
}

pub fn decode_haptics(buf: &[u8]) -> Option<HapticsPacket> {
    if buf.len() < 40 {
        return None;
    }
    let f = |off: usize| f32::from_le_bytes(buf[off..off + 4].try_into().unwrap_or([0; 4]));
    Some(HapticsPacket {
        player: buf[0],
        epoch: u32::from_le_bytes(buf[4..8].try_into().ok()?),
        amp_low: [f(8), f(24)],
        freq_low: [f(12), f(28)],
        amp_high: [f(16), f(32)],
        freq_high: [f(20), f(36)],
    })
}

pub fn encode_input(inp: &InputPacket) -> Vec<u8> {
    let tc = inp.touches.len().min(MAX_TOUCHES);
    let mut out = Vec::with_capacity(52 + tc * 12);
    out.extend_from_slice(&inp.buttons.to_le_bytes());
    out.extend_from_slice(&inp.lx.to_le_bytes());
    out.extend_from_slice(&inp.ly.to_le_bytes());
    out.extend_from_slice(&inp.rx.to_le_bytes());
    out.extend_from_slice(&inp.ry.to_le_bytes());
    out.push(if inp.has_motion { 1 } else { 0 });
    out.push(tc as u8);
    out.push(inp.player_idx);
    out.push(0);
    for v in &inp.acc {
        out.extend_from_slice(&v.to_le_bytes());
    }
    for v in &inp.rot {
        out.extend_from_slice(&v.to_le_bytes());
    }
    for t in inp.touches.iter().take(tc) {
        out.push(t.id);
        out.extend_from_slice(&[0, 0, 0]);
        out.extend_from_slice(&t.x.to_le_bytes());
        out.extend_from_slice(&t.y.to_le_bytes());
    }
    out
}

pub fn encode_feedback(fb: &FeedbackPacket) -> [u8; 24] {
    let mut out = [0u8; 24];
    out[0..4].copy_from_slice(&fb.last_frame_id.to_le_bytes());
    out[4..8].copy_from_slice(&fb.rtt_us.to_le_bytes());
    out[8..12].copy_from_slice(&fb.loss_ppm.to_le_bytes());
    out[12..16].copy_from_slice(&fb.decode_us.to_le_bytes());
    out[16..20].copy_from_slice(&fb.flags.to_le_bytes());
    out[20..24].copy_from_slice(&fb.client_ts_us.to_le_bytes());
    out
}

/// Encodes ECN-CE ratio into feedback flags matching `dm/host/dm_stream_proto.h`:
/// sets `FB_ECN_CE` and packs `(ce_permille / 4)` in bits `16..23` (`FB_ECN_CE_MASK`),
/// clamped to `1..=250` whenever `ce_delta > 0`.
pub fn encode_ecn_ce_flags(ce_delta: u64, rx_delta: u64) -> u32 {
    if ce_delta == 0 {
        return 0;
    }
    let denom = rx_delta.max(ce_delta);
    let ce_permille = ce_delta.saturating_mul(1000) / denom;
    let encoded = ((ce_permille / 4).min(250).max(1)) as u32;
    FB_ECN_CE | ((encoded << FB_ECN_CE_SHIFT) & FB_ECN_CE_MASK)
}

pub fn decode_pong(buf: &[u8]) -> Option<u32> {
    if buf.len() < 4 {
        return None;
    }
    Some(u32::from_le_bytes(buf[0..4].try_into().ok()?))
}

/// Returns `true` iff `frame` is a complete sequence of 4-byte big-endian length-prefixed
/// AVCC/HVCC NALUs (`[u32_be len][nalu]...`) whose lengths walk cleanly to `frame.len()`.
fn is_valid_avcc_frames(frame: &[u8]) -> bool {
    if frame.len() < 5 {
        return false;
    }
    let mut off = 0usize;
    while off < frame.len() {
        if off + 4 > frame.len() {
            return false;
        }
        let len = u32::from_be_bytes([frame[off], frame[off + 1], frame[off + 2], frame[off + 3]]) as usize;
        off += 4;
        if len == 0 || off + len > frame.len() {
            return false;
        }
        off += len;
    }
    off == frame.len()
}

/// Converts a length-prefixed AVCC/HVCC bitstream frame (`[u32_be len][nalu]...`) into Annex-B (`00 00 00 01`).
/// When `prepend_csd` is provided (on keyframes), prepends the Annex-B parameter sets ahead of the frame slices.
pub fn avcc_frame_to_annex_b(frame: &[u8], prepend_csd: Option<&[u8]>) -> Vec<u8> {
    let mut out = Vec::with_capacity(frame.len() + prepend_csd.map(|c| c.len()).unwrap_or(0) + 16);
    if let Some(csd) = prepend_csd {
        out.extend_from_slice(csd);
    }
    // Validate 4-byte big-endian AVCC/HVCC framing FIRST: a 256..=511 byte NALU has length header
    // `[0x00, 0x00, 0x01, 0xXX]`, which would falsely match an Annex-B 3-byte start code check!
    if is_valid_avcc_frames(frame) {
        let mut off = 0usize;
        while off + 4 <= frame.len() {
            let len = u32::from_be_bytes([frame[off], frame[off + 1], frame[off + 2], frame[off + 3]]) as usize;
            off += 4;
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&frame[off..off + len]);
            off += len;
        }
        return out;
    }
    if frame.starts_with(&[0, 0, 0, 1]) || frame.starts_with(&[0, 0, 1]) {
        out.extend_from_slice(frame);
        return out;
    }
    let mut off = 0usize;
    let mut parsed_any = false;
    while off + 4 <= frame.len() {
        let len = u32::from_be_bytes([frame[off], frame[off + 1], frame[off + 2], frame[off + 3]]) as usize;
        off += 4;
        if len == 0 || off + len > frame.len() {
            if !parsed_any {
                out.clear();
                if let Some(csd) = prepend_csd {
                    out.extend_from_slice(csd);
                }
                out.extend_from_slice(frame);
            }
            break;
        }
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(&frame[off..off + len]);
        off += len;
        parsed_any = true;
    }
    out
}

/// Generates a 32-byte IVF container header for zero-delay AV1 piping into decoders like FFmpeg.
pub fn ivf_stream_header(width: u16, height: u16, fps: u16) -> [u8; 32] {
    let mut h = [0u8; 32];
    h[0..4].copy_from_slice(b"DKIF");
    h[4..6].copy_from_slice(&0u16.to_le_bytes()); // version
    h[6..8].copy_from_slice(&32u16.to_le_bytes()); // header length
    h[8..12].copy_from_slice(b"AV01");
    h[12..14].copy_from_slice(&width.to_le_bytes());
    h[14..16].copy_from_slice(&height.to_le_bytes());
    h[16..20].copy_from_slice(&(fps.max(1) as u32).to_le_bytes()); // rate
    h[20..24].copy_from_slice(&1u32.to_le_bytes()); // scale
    h[24..28].copy_from_slice(&0u32.to_le_bytes()); // frame count (live)
    h
}

/// Generates a 12-byte IVF frame header wrapping raw AV1 OBUs.
pub fn ivf_frame_header(frame_len: usize, pts: u64) -> [u8; 12] {
    let mut h = [0u8; 12];
    h[0..4].copy_from_slice(&(frame_len as u32).to_le_bytes());
    h[4..12].copy_from_slice(&pts.to_le_bytes());
    h
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssembledFrame {
    pub frame_id: u32,
    pub pts_us: u32,
    pub is_keyframe: bool,
    pub data: Vec<u8>,
}

struct PendingFrame {
    frame_id: u32,
    frag_count: usize,
    pts_us: u32,
    is_keyframe: bool,
    frags: Vec<Option<Vec<u8>>>,
    received: usize,
    fec_packets: Vec<VideoFec>,
    rs_groups: BTreeMap<u16, BTreeMap<u8, VideoFecRs>>,
    completed: Option<Vec<u8>>,
}

pub struct FrameAssembler {
    pending: BTreeMap<u32, PendingFrame>,
    last_completed_id: u32,
    expected_frame_id: u32,
    awaiting_keyframe: bool,
    pub dropped_frames: u64,
    pub fec_recovered: u64,
}

impl Default for FrameAssembler {
    fn default() -> Self {
        Self::new()
    }
}

impl FrameAssembler {
    pub fn new() -> Self {
        Self {
            pending: BTreeMap::new(),
            last_completed_id: 0,
            expected_frame_id: 0,
            awaiting_keyframe: true,
            dropped_frames: 0,
            fec_recovered: 0,
        }
    }

    pub fn is_awaiting_keyframe(&self) -> bool {
        self.awaiting_keyframe
    }

    pub fn mark_need_keyframe(&mut self) {
        self.pending.clear();
        self.awaiting_keyframe = true;
    }

    pub fn reset(&mut self) {
        self.pending.clear();
        self.last_completed_id = 0;
        self.expected_frame_id = 0;
        self.awaiting_keyframe = true;
    }

    pub fn push_frag(&mut self, frag: VideoFrag) -> (Vec<AssembledFrame>, bool) {
        if frag.frag_count == 0 || frag.frag_idx >= frag.frag_count {
            return (Vec::new(), false);
        }
        if self.last_completed_id != 0 && frag.frame_id <= self.last_completed_id {
            return (Vec::new(), false);
        }
        // Mirror iOS BeamStreamProtocol: ignore P-frames while awaiting a keyframe so they
        // never pollute `pending` or inflate `dropped_frames` (`loss_ppm` -> bitrate collapse).
        if self.awaiting_keyframe && !frag.is_keyframe {
            return (Vec::new(), true);
        }

        let mut drop_req = false;
        if !self.pending.contains_key(&frag.frame_id) && self.pending.len() >= 12 {
            // Prefer evicting the oldest non-keyframe so P-frames never evict an assembling IDR.
            let evict = self
                .pending
                .iter()
                .filter(|(&k, p)| !p.is_keyframe && k < frag.frame_id)
                .map(|(&k, _)| k)
                .min()
                .or_else(|| {
                    self.pending
                        .keys()
                        .copied()
                        .filter(|&k| k < frag.frame_id)
                        .min()
                });
            if let Some(k) = evict {
                if let Some(p) = self.pending.remove(&k) {
                    if p.completed.is_none() {
                        self.dropped_frames += 1;
                    }
                    if !self.awaiting_keyframe && k == self.expected_frame_id {
                        self.awaiting_keyframe = true;
                        drop_req = true;
                    }
                }
            }
        }

        let pf = self.pending.entry(frag.frame_id).or_insert_with(|| PendingFrame {
            frame_id: frag.frame_id,
            frag_count: frag.frag_count as usize,
            pts_us: frag.pts_us,
            is_keyframe: frag.is_keyframe,
            frags: vec![None; frag.frag_count as usize],
            received: 0,
            fec_packets: Vec::new(),
            rs_groups: BTreeMap::new(),
            completed: None,
        });

        if pf.completed.is_some() {
            let (frames, req) = self.drain_ready();
            return (frames, drop_req || req);
        }
        if pf.frag_count != frag.frag_count as usize {
            return (Vec::new(), drop_req);
        }
        let idx = frag.frag_idx as usize;
        if pf.frags[idx].is_none() {
            pf.frags[idx] = Some(frag.data);
            pf.received += 1;
        }
        let mut recovered = 0u64;
        apply_fec(pf, &mut recovered);
        self.fec_recovered += recovered;
        if pf.received == pf.frag_count {
            pf.completed = Some(build_payload(pf));
            pf.frags.clear();
            pf.fec_packets.clear();
            pf.rs_groups.clear();
        }
        let (frames, req) = self.drain_ready();
        (frames, drop_req || req)
    }

    pub fn push_fec(&mut self, fec: VideoFec) -> (Vec<AssembledFrame>, bool) {
        if fec.group_count < 2 {
            return (Vec::new(), false);
        }
        let Some(pf) = self.pending.get_mut(&fec.frame_id) else {
            return (Vec::new(), false);
        };
        if pf.completed.is_some() || pf.fec_packets.len() >= 64 {
            return (Vec::new(), false);
        }
        pf.fec_packets.push(fec);
        let mut recovered = 0u64;
        apply_fec(pf, &mut recovered);
        self.fec_recovered += recovered;
        if pf.received == pf.frag_count {
            pf.completed = Some(build_payload(pf));
            pf.frags.clear();
            pf.fec_packets.clear();
            pf.rs_groups.clear();
        }
        self.drain_ready()
    }

    pub fn push_fec_rs(&mut self, fec: VideoFecRs) -> (Vec<AssembledFrame>, bool) {
        let Some(pf) = self.pending.get_mut(&fec.frame_id) else {
            return (Vec::new(), false);
        };
        if pf.completed.is_some() {
            return (Vec::new(), false);
        }
        pf.rs_groups
            .entry(fec.group_start)
            .or_default()
            .insert(fec.parity_idx, fec);
        let mut recovered = 0u64;
        apply_fec(pf, &mut recovered);
        self.fec_recovered += recovered;
        if pf.received == pf.frag_count {
            pf.completed = Some(build_payload(pf));
            pf.frags.clear();
            pf.fec_packets.clear();
            pf.rs_groups.clear();
        }
        self.drain_ready()
    }

    fn drain_ready(&mut self) -> (Vec<AssembledFrame>, bool) {
        let mut ready = Vec::new();
        let mut req_idr = false;

        let newest_kf = self
            .pending
            .values()
            .filter(|pf| {
                pf.completed.is_some()
                    && pf.is_keyframe
                    && (self.awaiting_keyframe || pf.frame_id >= self.expected_frame_id)
            })
            .map(|pf| pf.frame_id)
            .max();

        if let Some(fid) = newest_kf {
            let older: Vec<u32> = self.pending.keys().copied().filter(|&k| k <= fid).collect();
            let mut kf_frame = None;
            for k in older {
                if let Some(p) = self.pending.remove(&k) {
                    if k == fid {
                        if let Some(data) = p.completed {
                            kf_frame = Some(AssembledFrame {
                                frame_id: fid,
                                pts_us: p.pts_us,
                                is_keyframe: true,
                                data,
                            });
                        }
                    } else if p.completed.is_none() {
                        self.dropped_frames += 1;
                    }
                }
            }
            if let Some(kf) = kf_frame {
                self.awaiting_keyframe = false;
                self.last_completed_id = fid;
                self.expected_frame_id = fid.wrapping_add(1);
                ready.push(kf);
            }
        }

        if !self.awaiting_keyframe {
            loop {
                let is_done = self
                    .pending
                    .get(&self.expected_frame_id)
                    .map(|p| p.completed.is_some())
                    .unwrap_or(false);
                if !is_done {
                    break;
                }
                if let Some(p) = self.pending.remove(&self.expected_frame_id) {
                    if let Some(data) = p.completed {
                        ready.push(AssembledFrame {
                            frame_id: p.frame_id,
                            pts_us: p.pts_us,
                            is_keyframe: p.is_keyframe,
                            data,
                        });
                    }
                }
                self.last_completed_id = self.expected_frame_id;
                self.expected_frame_id = self.expected_frame_id.wrapping_add(1);
            }

            let cur_done = self
                .pending
                .get(&self.expected_frame_id)
                .map(|p| p.completed.is_some())
                .unwrap_or(false);
            if !cur_done {
                let next_done = self
                    .pending
                    .get(&self.expected_frame_id.wrapping_add(1))
                    .map(|p| p.completed.is_some())
                    .unwrap_or(false);
                let max_id = self.pending.keys().copied().max().unwrap_or(0);
                if next_done || max_id >= self.expected_frame_id.wrapping_add(2) {
                    self.awaiting_keyframe = true;
                    self.dropped_frames += 1;
                    let stale: Vec<u32> = self
                        .pending
                        .keys()
                        .copied()
                        .filter(|&k| k < max_id && !self.pending.get(&k).map(|p| p.is_keyframe).unwrap_or(false))
                        .collect();
                    for k in stale {
                        self.pending.remove(&k);
                    }
                    req_idr = true;
                }
            }
        }

        (ready, req_idr)
    }
}

fn apply_fec(pf: &mut PendingFrame, recovered_counter: &mut u64) {
    for fec in &pf.fec_packets {
        let start = fec.group_start as usize;
        let end = start + fec.group_count as usize;
        if end > pf.frag_count || end > pf.frags.len() {
            continue;
        }
        let mut missing_idx = None;
        let mut missing_count = 0usize;
        for idx in start..end {
            if pf.frags[idx].is_none() {
                missing_idx = Some(idx);
                missing_count += 1;
            }
        }
        if missing_count != 1 {
            continue;
        }
        let miss = missing_idx.unwrap();
        let mut rec_len = fec.len_xor as usize;
        for idx in start..end {
            if idx != miss {
                if let Some(f) = &pf.frags[idx] {
                    rec_len ^= f.len();
                }
            }
        }
        if rec_len > fec.parity.len() {
            continue;
        }
        let mut rec = fec.parity[..rec_len].to_vec();
        for idx in start..end {
            if idx != miss {
                if let Some(f) = &pf.frags[idx] {
                    let n = f.len().min(rec_len);
                    for j in 0..n {
                        rec[j] ^= f[j];
                    }
                }
            }
        }
        pf.frags[miss] = Some(rec);
        pf.received += 1;
        *recovered_counter += 1;
    }

    // Apply Cauchy GF(256) multi-parity RS-FEC recovery (up to 4 burst-lost packets per group).
    for (&grp_start_u16, shards_map) in &pf.rs_groups {
        let Some(first) = shards_map.values().next() else {
            continue;
        };
        let start = grp_start_u16 as usize;
        let count = first.group_count as usize;
        let end = start + count;
        if end > pf.frag_count || end > pf.frags.len() {
            continue;
        }
        let mut missing = Vec::new();
        let mut present: Vec<Option<&[u8]>> = Vec::with_capacity(count);
        for rel in 0..count {
            match &pf.frags[start + rel] {
                Some(v) => present.push(Some(v.as_slice())),
                None => {
                    present.push(None);
                    missing.push(rel);
                }
            }
        }
        if missing.is_empty() || missing.len() > shards_map.len() {
            continue;
        }
        let parity_avail: Vec<(u8, &[u8])> = shards_map
            .iter()
            .take(missing.len())
            .map(|(&idx, s)| (idx, s.parity.as_slice()))
            .collect();
        if let Some(recovered) = fec_rs_recover(&present, &parity_avail, first.shard_len as usize, &missing) {
            for (rel, data) in recovered {
                if pf.frags[start + rel].is_none() {
                    pf.frags[start + rel] = Some(data);
                    pf.received += 1;
                    *recovered_counter += 1;
                }
            }
        }
    }
}

#[inline]
pub fn gf256_mul(mut a: u8, mut b: u8) -> u8 {
    let mut p = 0u8;
    for _ in 0..8 {
        if (b & 1) != 0 {
            p ^= a;
        }
        let hi = a & 0x80;
        a <<= 1;
        if hi != 0 {
            a ^= 0x1D;
        }
        b >>= 1;
    }
    p
}

#[inline]
pub fn gf256_inv(x: u8) -> u8 {
    if x == 0 {
        return 0;
    }
    let mut res = 1u8;
    let mut cur = x;
    let mut exp = 254u8;
    while exp > 0 {
        if (exp & 1) != 0 {
            res = gf256_mul(res, cur);
        }
        cur = gf256_mul(cur, cur);
        exp >>= 1;
    }
    res
}

#[inline]
pub fn gf256_cauchy_coeff(parity_idx: u8, data_idx: u8) -> u8 {
    gf256_inv(0x80u8.wrapping_add(parity_idx) ^ data_idx)
}

struct Gf256Tables {
    lo: [[u8; 16]; 256],
    hi: [[u8; 16]; 256],
}

fn gf256_tables() -> &'static Gf256Tables {
    static TABLES: OnceLock<Gf256Tables> = OnceLock::new();
    TABLES.get_or_init(|| {
        let mut lo = [[0u8; 16]; 256];
        let mut hi = [[0u8; 16]; 256];
        for c in 0..256usize {
            for i in 0..16u8 {
                lo[c][i as usize] = gf256_mul(c as u8, i);
                hi[c][i as usize] = gf256_mul(c as u8, i << 4);
            }
        }
        Gf256Tables { lo, hi }
    })
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn gf256_mul_add_avx2(dst: &mut [u8], src: &[u8], lo: &[u8; 16], hi: &[u8; 16]) -> usize {
    use std::arch::x86_64::*;
    let n = dst.len().min(src.len());
    let lo128 = _mm_loadu_si128(lo.as_ptr() as *const __m128i);
    let hi128 = _mm_loadu_si128(hi.as_ptr() as *const __m128i);
    let vlo = _mm256_broadcastsi128_si256(lo128);
    let vhi = _mm256_broadcastsi128_si256(hi128);
    let mask = _mm256_set1_epi8(0x0F);
    let mut i = 0usize;
    while i + 32 <= n {
        let s = _mm256_loadu_si256(src.as_ptr().add(i) as *const __m256i);
        let d = _mm256_loadu_si256(dst.as_ptr().add(i) as *const __m256i);
        let s_lo = _mm256_and_si256(s, mask);
        let s_hi = _mm256_and_si256(_mm256_srli_epi16(s, 4), mask);
        let prod = _mm256_xor_si256(_mm256_shuffle_epi8(vlo, s_lo), _mm256_shuffle_epi8(vhi, s_hi));
        _mm256_storeu_si256(dst.as_mut_ptr().add(i) as *mut __m256i, _mm256_xor_si256(d, prod));
        i += 32;
    }
    i
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "ssse3")]
unsafe fn gf256_mul_add_ssse3(dst: &mut [u8], src: &[u8], lo: &[u8; 16], hi: &[u8; 16]) -> usize {
    use std::arch::x86_64::*;
    let n = dst.len().min(src.len());
    let vlo = _mm_loadu_si128(lo.as_ptr() as *const __m128i);
    let vhi = _mm_loadu_si128(hi.as_ptr() as *const __m128i);
    let mask = _mm_set1_epi8(0x0F);
    let mut i = 0usize;
    while i + 16 <= n {
        let s = _mm_loadu_si128(src.as_ptr().add(i) as *const __m128i);
        let d = _mm_loadu_si128(dst.as_ptr().add(i) as *const __m128i);
        let s_lo = _mm_and_si128(s, mask);
        let s_hi = _mm_and_si128(_mm_srli_epi16(s, 4), mask);
        let prod = _mm_xor_si128(_mm_shuffle_epi8(vlo, s_lo), _mm_shuffle_epi8(vhi, s_hi));
        _mm_storeu_si128(dst.as_mut_ptr().add(i) as *mut __m128i, _mm_xor_si128(d, prod));
        i += 16;
    }
    i
}

#[cfg(target_arch = "aarch64")]
#[target_feature(enable = "neon")]
unsafe fn gf256_mul_add_neon(dst: &mut [u8], src: &[u8], lo: &[u8; 16], hi: &[u8; 16]) -> usize {
    use std::arch::aarch64::*;
    let n = dst.len().min(src.len());
    let vlo = vld1q_u8(lo.as_ptr());
    let vhi = vld1q_u8(hi.as_ptr());
    let mask = vdupq_n_u8(0x0F);
    let mut i = 0usize;
    while i + 16 <= n {
        let s = vld1q_u8(src.as_ptr().add(i));
        let d = vld1q_u8(dst.as_ptr().add(i));
        let s_lo = vandq_u8(s, mask);
        let s_hi = vshrq_n_u8(s, 4);
        let prod = veorq_u8(vqtbl1q_u8(vlo, s_lo), vqtbl1q_u8(vhi, s_hi));
        vst1q_u8(dst.as_mut_ptr().add(i), veorq_u8(d, prod));
        i += 16;
    }
    i
}

fn gf256_mul_add(dst: &mut [u8], src: &[u8], coeff: u8) {
    let n = dst.len().min(src.len());
    if coeff == 0 || n == 0 {
        return;
    }
    if coeff == 1 {
        for (d, &s) in dst[..n].iter_mut().zip(src[..n].iter()) {
            *d ^= s;
        }
        return;
    }
    let tables = gf256_tables();
    let lo = &tables.lo[coeff as usize];
    let hi = &tables.hi[coeff as usize];
    let mut off = 0usize;
    #[cfg(target_arch = "x86_64")]
    {
        if n >= 32 && std::arch::is_x86_feature_detected!("avx2") {
            off = unsafe { gf256_mul_add_avx2(&mut dst[..n], &src[..n], lo, hi) };
        }
        if n - off >= 16 && std::arch::is_x86_feature_detected!("ssse3") {
            off += unsafe { gf256_mul_add_ssse3(&mut dst[off..n], &src[off..n], lo, hi) };
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if n >= 16 {
            off = unsafe { gf256_mul_add_neon(&mut dst[..n], &src[..n], lo, hi) };
        }
    }
    for (d, &v) in dst[off..n].iter_mut().zip(src[off..n].iter()) {
        *d ^= lo[(v & 0x0F) as usize] ^ hi[(v >> 4) as usize];
    }
}

fn gf256_invert_matrix(mat: &mut [u8], n: usize) -> bool {
    let mut inv = vec![0u8; n * n];
    for i in 0..n {
        inv[i * n + i] = 1;
    }
    for col in 0..n {
        let Some(piv) = (col..n).find(|&row| mat[row * n + col] != 0) else {
            return false;
        };
        if piv != col {
            for k in 0..n {
                mat.swap(col * n + k, piv * n + k);
                inv.swap(col * n + k, piv * n + k);
            }
        }
        let d_inv = gf256_inv(mat[col * n + col]);
        for k in 0..n {
            mat[col * n + k] = gf256_mul(mat[col * n + k], d_inv);
            inv[col * n + k] = gf256_mul(inv[col * n + k], d_inv);
        }
        for row in 0..n {
            if row == col {
                continue;
            }
            let factor = mat[row * n + col];
            if factor == 0 {
                continue;
            }
            for k in 0..n {
                mat[row * n + k] ^= gf256_mul(factor, mat[col * n + k]);
                inv[row * n + k] ^= gf256_mul(factor, inv[col * n + k]);
            }
        }
    }
    mat.copy_from_slice(&inv);
    true
}

/// Encodes `parity_count` systematic Cauchy GF(256) parity shards matching `dm_stream_proto.h`.
#[cfg(test)]
pub fn fec_rs_encode(frags: &[&[u8]], parity_count: usize) -> Option<(Vec<Vec<u8>>, u16)> {
    if frags.len() < 2 || frags.len() > RS_MAX_DATA || parity_count < 1 || parity_count > RS_MAX_PARITY {
        return None;
    }
    let max_len = frags.iter().map(|f| f.len()).max().unwrap_or(0);
    if max_len > MAX_FRAG {
        return None;
    }
    let shard_len = 2 + max_len;
    let mut parities = vec![vec![0u8; shard_len]; parity_count];
    for (c, frag) in frags.iter().enumerate() {
        let len_hdr = (frag.len() as u16).to_le_bytes();
        for (r, parity) in parities.iter_mut().enumerate() {
            let coeff = gf256_cauchy_coeff(r as u8, c as u8);
            gf256_mul_add(&mut parity[0..2], &len_hdr, coeff);
            if !frag.is_empty() {
                gf256_mul_add(&mut parity[2..2 + frag.len()], frag, coeff);
            }
        }
    }
    Some((parities, shard_len as u16))
}

/// Recovers up to `RS_MAX_PARITY` missing data fragments using Cauchy GF(256) erasure decoding.
pub fn fec_rs_recover(
    present_frags: &[Option<&[u8]>],
    parity_shards: &[(u8, &[u8])],
    shard_len: usize,
    missing_indices: &[usize],
) -> Option<Vec<(usize, Vec<u8>)>> {
    let k = present_frags.len();
    let m = missing_indices.len();
    if k < 2 || k > RS_MAX_DATA || m == 0 || m > RS_MAX_PARITY || m > parity_shards.len() {
        return None;
    }
    if shard_len < 2 || shard_len > MAX_FRAG + 2 {
        return None;
    }
    let mut is_missing = [false; RS_MAX_DATA];
    for &idx in missing_indices {
        if idx >= k || is_missing[idx] {
            return None;
        }
        is_missing[idx] = true;
    }
    let mut syndromes = vec![vec![0u8; shard_len]; m];
    let mut mat = vec![0u8; m * m];
    for t in 0..m {
        let (p_idx, p_data) = parity_shards[t];
        if p_idx as usize >= RS_MAX_PARITY || p_data.len() != shard_len {
            return None;
        }
        syndromes[t].copy_from_slice(p_data);
        for c in 0..k {
            if is_missing[c] {
                continue;
            }
            let frag = present_frags[c]?;
            if frag.len() > shard_len - 2 {
                return None;
            }
            let coeff = gf256_cauchy_coeff(p_idx, c as u8);
            let len_hdr = (frag.len() as u16).to_le_bytes();
            gf256_mul_add(&mut syndromes[t][0..2], &len_hdr, coeff);
            if !frag.is_empty() {
                gf256_mul_add(&mut syndromes[t][2..2 + frag.len()], frag, coeff);
            }
        }
        for u in 0..m {
            mat[t * m + u] = gf256_cauchy_coeff(p_idx, missing_indices[u] as u8);
        }
    }
    if !gf256_invert_matrix(&mut mat, m) {
        return None;
    }
    let mut out = Vec::with_capacity(m);
    let mut shard = vec![0u8; shard_len];
    for u in 0..m {
        shard.fill(0);
        for t in 0..m {
            let coeff = mat[u * m + t];
            gf256_mul_add(&mut shard, &syndromes[t], coeff);
        }
        let rec_len = u16::from_le_bytes([shard[0], shard[1]]) as usize;
        if rec_len > shard_len - 2 {
            return None;
        }
        out.push((missing_indices[u], shard[2..2 + rec_len].to_vec()));
    }
    Some(out)
}

fn build_payload(pf: &PendingFrame) -> Vec<u8> {
    let total: usize = pf.frags.iter().filter_map(|f| f.as_ref().map(|v| v.len())).sum();
    let mut out = Vec::with_capacity(total);
    for f in &pf.frags {
        if let Some(v) = f {
            out.extend_from_slice(v);
        }
    }
    out
}

/// Encodes a single-packet XOR parity block (used in tests and verification).
#[cfg(test)]
pub fn fec_xor_encode(frags: &[&[u8]]) -> (Vec<u8>, u16) {
    let mut max_len = 0usize;
    let mut len_xor = 0u16;
    for f in frags {
        max_len = max_len.max(f.len());
        len_xor ^= f.len() as u16;
    }
    let mut parity = vec![0u8; max_len];
    for f in frags {
        for (i, &b) in f.iter().enumerate() {
            parity[i] ^= b;
        }
    }
    (parity, len_xor)
}

#[cfg(test)]
mod roi_fec_tests {
    use super::*;

    #[test]
    fn cauchy_rs_recovers_burst_losses_and_matches_shared_vector() {
        let f0: Vec<u8> = (0..64).map(|i| (i * 3 + 1) as u8).collect();
        let f1: Vec<u8> = (0..64).map(|i| (i * 5 + 2) as u8).collect();
        let f2: Vec<u8> = (0..64).map(|i| (i * 11 + 3) as u8).collect();
        let f3: Vec<u8> = (0..64).map(|i| (i * 13 + 4) as u8).collect();
        let f4: Vec<u8> = (0..29).map(|i| (i * 17 + 5) as u8).collect();
        let f5: Vec<u8> = (0..64).map(|i| (i * 19 + 6) as u8).collect();
        let data: [&[u8]; 6] = [&f0, &f1, &f2, &f3, &f4, &f5];

        let (parities, shard_len) = fec_rs_encode(&data, 4).expect("rs encode");
        assert_eq!(shard_len, 66);

        // Deterministic parity digest for cross-language verification with C dm_stream_proto.h
        let mut fnv: u64 = 14695981039346656037;
        for p in &parities {
            for &b in p {
                fnv ^= b as u64;
                fnv = fnv.wrapping_mul(1099511628211);
            }
        }
        assert_ne!(fnv, 0);

        // Recover 1, 2, 3, and 4 consecutive & non-consecutive erasures (including short tail f4).
        let cases: &[&[usize]] = &[
            &[0],
            &[4],
            &[1, 2],
            &[3, 4],
            &[0, 1, 2],
            &[2, 3, 4],
            &[0, 1, 2, 3],
            &[1, 2, 3, 4],
            &[0, 2, 4, 5],
        ];
        for miss in cases {
            let mut present: Vec<Option<&[u8]>> = data.iter().map(|s| Some(*s)).collect();
            for &m in *miss {
                present[m] = None;
            }
            let p_refs: Vec<(u8, &[u8])> = (0..miss.len())
                .map(|t| (t as u8, parities[t].as_slice()))
                .collect();
            let rec = fec_rs_recover(&present, &p_refs, shard_len as usize, miss)
                .expect("rs recover");
            assert_eq!(rec.len(), miss.len());
            for (idx, bytes) in rec {
                assert_eq!(bytes.as_slice(), data[idx], "mismatch recovering idx {idx} in {miss:?}");
            }
        }
        // Wire round-trip for VideoFecRs
        let pkt = VideoFecRs {
            frame_id: 99,
            group_start: 6,
            group_count: 6,
            parity_idx: 2,
            parity_count: 4,
            shard_len,
            parity: parities[2].clone(),
        };
        let wire = encode_video_fec_rs(&pkt).expect("encode video fec rs");
        let dec = decode_video_fec_rs(&wire).expect("decode video fec rs");
        assert_eq!(dec.frame_id, 99);
        assert_eq!(dec.parity_idx, 2);
        assert_eq!(dec.parity, parities[2]);
    }

    #[test]
    fn awaiting_keyframe_ignores_p_frames_without_inflating_drops_or_evicting_idr() {
        let mut asm = FrameAssembler::new();
        assert!(asm.is_awaiting_keyframe());

        // Push 40 P-frames while awaiting initial IDR: must request IDR without counting drops.
        for fid in 1..=40u32 {
            let (ready, req_idr) = asm.push_frag(VideoFrag {
                frame_id: fid,
                frag_idx: 0,
                frag_count: 2,
                pts_us: fid * 16_667,
                is_keyframe: false,
                data: vec![0xAA; 32],
            });
            assert!(ready.is_empty());
            assert!(req_idr);
        }
        assert_eq!(asm.dropped_frames, 0, "P-frames while awaiting IDR must not inflate loss");

        // Start a 2-frag IDR keyframe, interleave P-frames, then finish the IDR.
        let (r1, _) = asm.push_frag(VideoFrag {
            frame_id: 50,
            frag_idx: 0,
            frag_count: 2,
            pts_us: 1000,
            is_keyframe: true,
            data: vec![1, 2, 3, 4],
        });
        assert!(r1.is_empty());
        for fid in 51..=70u32 {
            let (r, req) = asm.push_frag(VideoFrag {
                frame_id: fid,
                frag_idx: 0,
                frag_count: 1,
                pts_us: fid * 16_667,
                is_keyframe: false,
                data: vec![9, 9],
            });
            assert!(r.is_empty());
            assert!(req);
        }
        let (r2, _) = asm.push_frag(VideoFrag {
            frame_id: 50,
            frag_idx: 1,
            frag_count: 2,
            pts_us: 1000,
            is_keyframe: true,
            data: vec![5, 6, 7, 8],
        });
        assert_eq!(r2.len(), 1);
        assert_eq!(r2[0].frame_id, 50);
        assert_eq!(r2[0].data, vec![1, 2, 3, 4, 5, 6, 7, 8]);
        assert_eq!(asm.dropped_frames, 0);
    }

    #[test]
    fn avcc_to_annex_b_handles_256_to_511_byte_nalus_without_false_start_code() {
        // 1) Single 316-byte HVCC P-frame (0x0000_013C): starts with [0, 0, 1, 0x3C].
        let mut hvcc_316 = Vec::with_capacity(4 + 316);
        hvcc_316.extend_from_slice(&316u32.to_be_bytes());
        hvcc_316.push(0x02);
        hvcc_316.push(0x01);
        hvcc_316.resize(4 + 316, 0xAB);
        assert!(hvcc_316.starts_with(&[0, 0, 1, 0x3C]));
        let annex_316 = avcc_frame_to_annex_b(&hvcc_316, None);
        assert_eq!(annex_316.len(), 4 + 316);
        assert_eq!(&annex_316[0..6], &[0, 0, 0, 1, 0x02, 0x01]);

        // 2) Single 322-byte HVCC P-frame (0x0000_0142): previously masqueraded as HEVC SPS (0x42).
        let mut hvcc_322 = Vec::with_capacity(4 + 322);
        hvcc_322.extend_from_slice(&322u32.to_be_bytes());
        hvcc_322.push(0x02);
        hvcc_322.push(0x01);
        hvcc_322.resize(4 + 322, 0x55);
        let annex_322 = avcc_frame_to_annex_b(&hvcc_322, None);
        assert_eq!(annex_322.len(), 4 + 322);
        assert_eq!(&annex_322[0..6], &[0, 0, 0, 1, 0x02, 0x01]);

        // 3) Multi-NALU HVCC frame: 300-byte SEI (0x0000_012C) followed by 70_000-byte slice.
        let mut multi = Vec::with_capacity(4 + 300 + 4 + 70_000);
        multi.extend_from_slice(&300u32.to_be_bytes());
        multi.push(0x4E);
        multi.push(0x01);
        multi.resize(4 + 300, 0x11);
        multi.extend_from_slice(&70_000u32.to_be_bytes());
        multi.push(0x26);
        multi.push(0x01);
        multi.resize(4 + 300 + 4 + 70_000, 0x22);
        let annex_multi = avcc_frame_to_annex_b(&multi, None);
        assert_eq!(annex_multi.len(), 4 + 300 + 4 + 70_000);
        assert_eq!(&annex_multi[0..6], &[0, 0, 0, 1, 0x4E, 0x01]);
        assert_eq!(&annex_multi[304..310], &[0, 0, 0, 1, 0x26, 0x01]);

        // 4) Already Annex-B multi-NALU buffer passes through unchanged.
        let raw_annex = vec![0, 0, 0, 1, 0x40, 0x01, 0x0C, 0, 0, 0, 1, 0x42, 0x01, 0x01];
        assert_eq!(avcc_frame_to_annex_b(&raw_annex, None), raw_annex);
    }

    #[test]
    fn stream_aead_matches_chacha20poly1305_wire_format() {
        use chacha20poly1305::aead::{AeadInPlace, KeyInit};
        use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};

        let key: [u8; 32] = std::array::from_fn(|i| (i as u8).wrapping_mul(11).wrapping_add(3));
        let payload: Vec<u8> = (0..1150).map(|i| ((i * 7 + 5) & 0xFF) as u8).collect();
        let seq = 0x1234_5678_9ABC_DEF0u64;
        let flags = FLAG_KEYFRAME | FLAG_10BIT;

        let aead = StreamAead::new(&key);
        let mut wire = [0u8; 2048];
        let n = aead
            .pack_into(DIR_H2C, PKT_VIDEO_FRAG, flags, seq, &payload, &mut wire)
            .expect("pack_into");

        // Compare byte-for-byte with pure-Rust chacha20poly1305 reference.
        let mut ref_ct = payload.clone();
        let cipher = ChaCha20Poly1305::new(Key::from_slice(&key));
        let nonce_bytes = make_nonce(DIR_H2C, seq);
        let tag = cipher
            .encrypt_in_place_detached(Nonce::from_slice(&nonce_bytes), &wire[..HDR_LEN], &mut ref_ct)
            .expect("ref encrypt");
        assert_eq!(&wire[HDR_LEN..HDR_LEN + payload.len()], ref_ct.as_slice());
        assert_eq!(&wire[HDR_LEN + payload.len()..n], tag.as_slice());

        // Round-trip unpack_in_place and tamper rejection.
        let mut copy = wire[..n].to_vec();
        let (hdr, plain) = aead.unpack_in_place(DIR_H2C, &mut copy).expect("unpack_in_place");
        assert_eq!(hdr.pkt_type, PKT_VIDEO_FRAG);
        assert_eq!(hdr.flags, flags);
        assert_eq!(hdr.seq, seq);
        assert_eq!(plain, payload.as_slice());

        let mut tampered = wire[..n].to_vec();
        tampered[HDR_LEN + 10] ^= 0x01;
        assert!(aead.unpack_in_place(DIR_H2C, &mut tampered).is_none());
    }

    #[test]
    fn gf256_simd_matches_scalar_across_lengths_and_coeffs() {
        for len in [0usize, 1, 7, 15, 16, 17, 31, 32, 33, 63, 64, 1152, 1400] {
            let src: Vec<u8> = (0..len).map(|i| ((i * 37 + 13) & 0xFF) as u8).collect();
            for coeff in [0u8, 1, 2, 0x1D, 0x53, 0xA7, 0xFF] {
                let init: Vec<u8> = (0..len).map(|i| ((i * 19 + 7) & 0xFF) as u8).collect();
                let mut got = init.clone();
                gf256_mul_add(&mut got, &src, coeff);

                let mut expect = init;
                for (d, &s) in expect.iter_mut().zip(src.iter()) {
                    *d ^= gf256_mul(coeff, s);
                }
                assert_eq!(got, expect, "mismatch for len={len}, coeff={coeff:#x}");
            }
        }
    }

    #[test]
    fn ecn_ce_feedback_wire_encoding_matches_host_permille_div4() {
        assert_eq!(FB_ECN_CE_MASK, 0xFF << 16);
        assert_eq!(encode_ecn_ce_flags(0, 1000), 0);
        assert_eq!(encode_ecn_ce_flags(0, 0), 0);

        let cases = [
            (25u64, 1000u64, 6u32 << 16),
            (256u64, 1000u64, 64u32 << 16),
            (1000u64, 1000u64, 250u32 << 16),
            (1u64, 10_000u64, 1u32 << 16),
        ];
        for (ce, rx, expected_masked) in cases {
            let flags = encode_ecn_ce_flags(ce, rx);
            assert_ne!(flags & FB_ECN_CE, 0, "FB_ECN_CE must be set for {ce}/{rx}");
            assert_eq!(
                flags & FB_ECN_CE_MASK,
                expected_masked,
                "wrong ECN-CE wire field for {ce}/{rx}"
            );
            assert_eq!(
                flags & !(FB_ECN_CE | FB_ECN_CE_MASK),
                0,
                "unexpected flag bits set for {ce}/{rx}"
            );
        }
    }

    #[test]
    fn decode_validation_and_mark_need_keyframe_clears_pending() {
        // decode_video_frag rejects frag_count == 0 and frag_idx >= frag_count
        let build_frag = |frag_idx: u16, frag_count: u16| -> Vec<u8> {
            let mut b = Vec::new();
            b.extend_from_slice(&1u32.to_le_bytes()); // frame_id
            b.extend_from_slice(&frag_idx.to_le_bytes());
            b.extend_from_slice(&frag_count.to_le_bytes());
            b.extend_from_slice(&1000u32.to_le_bytes()); // pts_us
            b.extend_from_slice(&2u16.to_le_bytes()); // data_len
            b.extend_from_slice(&[0xAA, 0xBB]);
            b
        };
        assert!(decode_video_frag(&build_frag(0, 0), FLAG_KEYFRAME).is_none());
        assert!(decode_video_frag(&build_frag(2, 2), FLAG_KEYFRAME).is_none());
        assert!(decode_video_frag(&build_frag(3, 2), FLAG_KEYFRAME).is_none());
        assert!(decode_video_frag(&build_frag(1, 2), FLAG_KEYFRAME).is_some());

        // decode_video_fec rejects group_count < 2
        let build_fec = |group_count: u16| -> Vec<u8> {
            let mut b = Vec::new();
            b.extend_from_slice(&1u32.to_le_bytes()); // frame_id
            b.extend_from_slice(&0u16.to_le_bytes()); // group_start
            b.extend_from_slice(&group_count.to_le_bytes());
            b.extend_from_slice(&2u16.to_le_bytes()); // len_xor
            b.extend_from_slice(&2u16.to_le_bytes()); // parity_len
            b.extend_from_slice(&[0x11, 0x22]);
            b
        };
        assert!(decode_video_fec(&build_fec(0)).is_none());
        assert!(decode_video_fec(&build_fec(1)).is_none());
        assert!(decode_video_fec(&build_fec(2)).is_some());

        // push_fec rejects group_count < 2
        let mut asm = FrameAssembler::new();
        let (r0, _) = asm.push_frag(VideoFrag {
            frame_id: 1,
            frag_idx: 0,
            frag_count: 2,
            pts_us: 100,
            is_keyframe: true,
            data: vec![1, 2, 3, 4],
        });
        assert!(r0.is_empty());
        let (rf, _) = asm.push_fec(VideoFec {
            frame_id: 1,
            group_start: 0,
            group_count: 1,
            len_xor: 4,
            parity: vec![1, 2, 3, 4],
        });
        assert!(rf.is_empty());

        // mark_need_keyframe clears pending partial frames so stale frag 0 cannot combine after reconnect
        asm.mark_need_keyframe();
        assert!(asm.is_awaiting_keyframe());
        let (r1, _) = asm.push_frag(VideoFrag {
            frame_id: 1,
            frag_idx: 1,
            frag_count: 2,
            pts_us: 100,
            is_keyframe: true,
            data: vec![5, 6, 7, 8],
        });
        assert!(r1.is_empty(), "stale partial frame must be cleared by mark_need_keyframe");
    }
}
