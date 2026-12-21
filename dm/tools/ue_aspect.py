#!/usr/bin/env python3
"""Unreal Engine 4 / 5 camera aspect ratio hook in main, found by the engine's own code without a build ID.

FMinimalViewInfo::CalculateProjectionMatrixGivenView (and any inlined copy, such as ULocalPlayer::GetProjectionData in
UE 4.18) computes the perspective projection matrix into InOutProjectionData->ProjectionMatrix at [xR, #0x50..#0x8f]:
  +0x50  M[0][0]  horizontal clip scale
  +0x64  M[1][1]  vertical clip scale
  +0x70  M[2][0..1]  off-center projection offset (written conditionally right before the epilogue)
  +0x8c  M[3][3]  0.0f for perspective, 1.0f for orthographic

The chain, each link verified before patching:
- 0.001f * PI / 360.0f (0x371268aa or 0x371268a9) materialized as movz wD, #0x68aa/#0x68a9; movk wD, #0x3712, lsl #16
  (FMath::Max(0.001f, ViewInfo.FOV) * PI / 360.0f);
- within the same function (or its cold-block branch target), the off-center projection offset store `str dN, [xR, #0x70]`
  paired with a ProjectionMatrix write to `[xR, #0x50]` (`str s*, [xR, #0x50]` or `stp q*, q*, [xR, #0x50]`);
- the convergence instruction right after `str dN, [xR, #0x70]` (or its unconditional `b target` when in a cold block),
  where `xR` still holds `InOutProjectionData*` and the instruction itself is safely relocatable.

When the host writes a target aspect ratio R > 0 at state +0x64 (loader.c dm_fps_state_apply):
- perspective only (M[3][3] == 0.0f, M[0][0] != 0.0f, M[1][1] != 0.0f);
- R > 16/9 (Hor+, e.g. iPhone 19.5:9): M[0][0] *= (16/9) / R;
- R < 16/9 (Vert+, e.g. iPhone Duo 1.43:1, iPad 4:3): M[1][1] *= R / (16/9);
- acknowledges R at state +0x68 with `stlr`.

Usage on its own: ue_aspect.py <module>..."""
import re, struct, sys

# 0.001f * PI / 360.0f = 8.726646e-6f -> 0x371268aa (or 0x371268a9)
# movz wD, #0x68aa -> 0x528d1540 | D; movz wD, #0x68a9 -> 0x528d1520 | D
# movk wD, #0x3712, lsl #16 -> 0x72a6e240 | D
_MOVZ_RE = re.compile(rb'[\x20-\x5f]\x15\x8d\x52[\x40-\x5f]\xe2\xa6\x72', re.DOTALL)
# OffCenterProjectionOffset SIMD sequence in CalculateProjectionMatrixGivenView (UE 4.18..5.x, both mov/movk and .rodata pools):
# movi vA.2s, #0x40, lsl #24 -> 0x0f026400 | A (A in 0..31)
_MOVI_2F_RE = re.compile(rb'[\x00-\x1f]\x64\x02\x0f', re.DOTALL)


def _branch_target(off, word):
    """Target address of an unconditional B at off, or None."""
    if (word & 0xfc000000) != 0x14000000:
        return None
    imm = word & 0x03ffffff
    if imm & 0x02000000:
        imm -= 0x04000000
    return off + imm * 4


def _is_str_d_70(word):
    """Match `str dN, [xR, #0x70]` (unsigned offset 0x70 / 8 = 14 -> 0xfd003800). Returns R or None."""
    if (word & 0xfffffc00) == 0xfd003800:
        r = (word >> 5) & 31
        if r != 31:
            return r
    return None


def _is_proj_50_store(word, reg):
    """Match `str sN, [xReg, #0x50]` or `stp qA, qB, [xReg, #0x50]`."""
    # str sN, [xReg, #0x50]: imm12 = 0x50 / 4 = 20 = 0x14 -> 0xbd005000 | (reg << 5) | N
    if (word & 0xffffffe0) == (0xbd005000 | (reg << 5)):
        return True
    # stp qA, qB, [xReg, #0x50]: opc=10, V=1, L=0, signed offset imm7 = 0x50 / 16 = 5 -> 0xad028000
    # bits: 10 101 1 010 0 imm7(0000101) Rt2 Rn Rt -> mask off Rt2 (14:10) and Rt (4:0): 0xffff83e0
    if (word & 0xffff83e0) == (0xad028000 | (reg << 5)):
        return True
    return False


def _relocatable(word):
    """True when a single ARM64 instruction can be replayed verbatim out-of-line in a stub."""
    # Reject branches, PC-relative adr/adrp/ldr-literal, system/svc/mrs/msr, exclusives/atomics.
    op0 = (word >> 25) & 0xf
    if op0 in (0xa, 0xb):  # branches, exception generation, system instructions
        return False
    if (word & 0x1f000000) == 0x10000000:  # adr / adrp
        return False
    if (word & 0x3b000000) == 0x18000000:  # ldr literal
        return False
    if (word & 0x3f000000) == 0x08000000:  # load/store exclusive
        return False
    if (word & 0x3b200c00) == 0x38200000:  # LSE atomics
        return False
    return True


def _has_proj_50(img, text_end, center, reg, radius=0x280):
    lo = max(0, (center - radius) & ~3)
    hi = min(text_end, (center + radius) & ~3)
    for o in range(lo, hi, 4):
        w = struct.unpack_from('<I', img, o)[0]
        if _is_proj_50_store(w, reg):
            return True
    return False


def find(img, text_end, ro_off=0, data_off=0):
    """Return (sites, why) where sites is a sorted tuple of (site_off, base_reg) for
    FMinimalViewInfo::CalculateProjectionMatrixGivenView (and any inlined copy)."""
    if text_end < 16:
        return (), ''

    text = img[:text_end]
    found = {}  # site_off -> base_reg

    def _try_off70(o):
        w = struct.unpack_from('<I', text, o)[0]
        reg = _is_str_d_70(w)
        if reg is None:
            return False
        nxt = struct.unpack_from('<I', text, o + 4)[0]
        tgt = _branch_target(o + 4, nxt)
        site = tgt if (tgt is not None and 0 <= tgt < text_end - 4) else (o + 4)
        if not (_has_proj_50(text, text_end, o, reg) or _has_proj_50(text, text_end, site, reg)):
            return False
        site_word = struct.unpack_from('<I', text, site)[0]
        if not _relocatable(site_word):
            return False
        if site in found and found[site] != reg:
            return 'conflict'
        found[site] = reg
        return True

    # Anchor 1: `movi vA.2s, #0x40, lsl #24` followed within 6 words by `fdiv v*.2s` and `str dN, [xR, #0x70]`
    # (the OffCenterProjectionOffset epilogue of FMinimalViewInfo::CalculateProjectionMatrixGivenView across UE 4.18..5.x,
    # independent of whether 0.001f*PI/360.0f is materialized via mov/movk or loaded from .rodata).
    for m in _MOVI_2F_RE.finditer(text):
        off = m.start()
        if off & 3:
            continue
        has_fdiv = False
        for k in range(1, 8):
            o = off + 4 * k
            if o + 8 > text_end:
                break
            w = struct.unpack_from('<I', text, o)[0]
            # fdiv vD.2s, vN.2s, vM.2s -> 0x2e20fc00 (mask 0xffe0fc00)
            if (w & 0xffe0fc00) == 0x2e20fc00:
                has_fdiv = True
            elif has_fdiv and _is_str_d_70(w) is not None:
                res = _try_off70(o)
                if res == 'conflict':
                    return (), '[RED] ue_aspect: conflicting base registers at projection convergence site'
                if res:
                    break

    # Anchor 2: 0.001f * PI / 360.0f movz/movk fallback (covers any variant whose off-center code differs).
    for m in _MOVZ_RE.finditer(text):
        off = m.start()
        if off & 3:
            continue
        w0, w1 = struct.unpack_from('<II', text, off)
        d0, d1 = w0 & 31, w1 & 31
        if d0 != d1:
            continue
        if (w0 & ~31) not in (0x528d1540, 0x528d1520) or (w1 & ~31) != 0x72a6e240:
            continue
        centers = [off]
        for k in range(1, 5):
            if off + 4 * k + 4 <= text_end:
                t = _branch_target(off + 4 * k, struct.unpack_from('<I', text, off + 4 * k)[0])
                if t is not None and 0 <= t < text_end:
                    centers.append(t)
                    break
        matched = False
        for c in centers:
            lo = max(0, (c - 0x100) & ~3)
            hi = min(text_end - 8, (c + 0x380) & ~3)
            for o in range(lo, hi, 4):
                res = _try_off70(o)
                if res == 'conflict':
                    return (), '[RED] ue_aspect: conflicting base registers at projection convergence site'
                if res:
                    matched = True
                    break
            if matched:
                break

    if not found:
        return (), ''
    sites = tuple(sorted(found.items()))
    desc = ', '.join(f'{o:#x}(x{r})' for o, r in sites)
    return sites, f'Unreal Engine camera aspect ({len(sites)} site(s): {desc})'


def emit_stub(ctx, site_off, reg, orig_word, adrp_fn, b_fn):
    """Emit the CAMERA_ASPECT stub at ctx.here() for (site_off, reg) and return the stub entry offset."""
    def b_cond(from_off, to_off, cond):
        d = to_off - from_off
        assert d % 4 == 0 and -(1 << 20) <= d < (1 << 20)
        return 0x54000000 | (((d >> 2) & 0x7ffff) << 5) | (cond & 0xf)

    entry = ctx.here()
    # Layout (35 words):
    #   0: sub sp, sp, #0x50
    #   1: stp x16, x17, [sp, #0x00]
    #   2: stp q0, q1, [sp, #0x10]
    #   3: stp q2, q3, [sp, #0x30]
    #   4: adrp x16, state
    #   5: ldr w17, [x16, #0x64]
    #   6: fmov s0, w17
    #   7: fcmp s0, #0.0
    #   8: b.le done (idx 29)
    #   9: ldr s3, [xReg, #0x8c]        # M[3][3]
    #  10: fcmp s3, #0.0
    #  11: b.ne done (idx 29)           # skip ortho
    #  12: ldr s1, [xReg, #0x50]        # M[0][0]
    #  13: fcmp s1, #0.0
    #  14: b.eq done (idx 29)
    #  15: ldr s2, [xReg, #0x64]        # M[1][1]
    #  16: fcmp s2, #0.0
    #  17: b.eq done (idx 29)
    #  18: movz w17, #0x8e39            # 16.0f / 9.0f = 0x3fe38e39
    #  19: movk w17, #0x3fe3, lsl #16
    #  20: fmov s3, w17
    #  21: fcmp s0, s3
    #  22: b.eq ack (idx 29? no, idx 26? let's compute exact offsets!)
    # Let's compute exact offsets by index:
    #  22: b.eq ack (29)  -> wait:
    #  23: b.lt taller (27)
    #  24: fdiv s3, s3, s0              # wider (Hor+): (16/9) / R
    #  25: fmul s1, s1, s3
    #  26: str s1, [xReg, #0x50]
    #  27: b ack (31)
    #  taller = 28:
    #  28: fdiv s3, s0, s3              # taller (Vert+): R / (16/9)
    #  29: fmul s2, s2, s3
    #  30: str s2, [xReg, #0x64]
    #  ack = 31:
    #  31: fmov w17, s0
    #  32: add x16, x16, #0x68
    #  33: stlr w17, [x16]
    #  done = 34:
    #  34: ldp q2, q3, [sp, #0x30]
    #  35: ldp q0, q1, [sp, #0x10]
    #  36: ldp x16, x17, [sp, #0x00]
    #  37: add sp, sp, #0x50
    #  38: orig_word
    #  39: b site_off + 4
    taller_off = entry + 28 * 4
    ack_off = entry + 31 * 4
    done_off = entry + 34 * 4

    words = [
        0xd10143ff,                                # sub sp, sp, #0x50
        0xa90047f0,                                # stp x16, x17, [sp, #0x00]
        0xad0087e0,                                # stp q0, q1, [sp, #0x10]
        0xad018fe2,                                # stp q2, q3, [sp, #0x30]
        adrp_fn(16, entry + 4 * 4, ctx.state),     # adrp x16, state
        0xb9406611,                                # ldr w17, [x16, #0x64]
        0x1e270220,                                # fmov s0, w17
        0x1e202008,                                # fcmp s0, #0.0
        b_cond(entry + 8 * 4, done_off, 0xd),      # b.le done
        0xbd408c03 | (reg << 5),                   # ldr s3, [xReg, #0x8c]
        0x1e202068,                                # fcmp s3, #0.0
        b_cond(entry + 11 * 4, done_off, 0x1),     # b.ne done
        0xbd405001 | (reg << 5),                   # ldr s1, [xReg, #0x50]
        0x1e202028,                                # fcmp s1, #0.0
        b_cond(entry + 14 * 4, done_off, 0x0),     # b.eq done
        0xbd406402 | (reg << 5),                   # ldr s2, [xReg, #0x64]
        0x1e202048,                                # fcmp s2, #0.0
        b_cond(entry + 17 * 4, done_off, 0x0),     # b.eq done
        0x5291c731,                                # movz w17, #0x8e39
        0x72a7fc71,                                # movk w17, #0x3fe3, lsl #16
        0x1e270223,                                # fmov s3, w17
        0x1e232000,                                # fcmp s0, s3
        b_cond(entry + 22 * 4, ack_off, 0x0),      # b.eq ack
        b_cond(entry + 23 * 4, taller_off, 0xb),   # b.lt taller
        0x1e201863,                                # fdiv s3, s3, s0
        0x1e230821,                                # fmul s1, s1, s3
        0xbd005001 | (reg << 5),                   # str s1, [xReg, #0x50]
        b_fn(entry + 27 * 4, ack_off),             # b ack
        0x1e231803,                                # fdiv s3, s0, s3
        0x1e230842,                                # fmul s2, s2, s3
        0xbd006402 | (reg << 5),                   # str s2, [xReg, #0x64]
        0x1e260011,                                # fmov w17, s0
        0x9101a210,                                # add x16, x16, #0x68
        0x889ffe11,                                # stlr w17, [x16]
        0xad418fe2,                                # ldp q2, q3, [sp, #0x30]
        0xad4087e0,                                # ldp q0, q1, [sp, #0x10]
        0xa94047f0,                                # ldp x16, x17, [sp, #0x00]
        0x910143ff,                                # add sp, sp, #0x50
        orig_word,                                 # replayed instruction
        b_fn(entry + 39 * 4, site_off + 4),        # b site_off + 4
    ]
    assert ctx.state % 0x1000 == 0, 'ue_aspect state page must be page-aligned'
    for w in words:
        ctx.emit(w)
    return entry


if __name__ == '__main__':
    import os
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import nso
    for p in sys.argv[1:]:
        m = nso.read(p)
        sites, why = find(bytes(m.image), m.text_end, m.segments[1][0], m.segments[2][0])
        print(f'{p}\t{m.build_id[:16].hex()}\t{why or "no match"}')
