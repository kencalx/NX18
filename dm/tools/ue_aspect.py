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
# Square Enix UE 4.26 (FINAL FANTASY VII REBIRTH) negates OffCenterProjectionOffset directly before storing to [xR, #0x70]:
# fneg vD.2s, vN.2s -> 0x2ea0f800 | (N << 5) | D
_FNEG_2S_RE = re.compile(rb'[\x00-\xff][\xf8-\xfb]\xa0\x2e', re.DOTALL)


def _branch_target(off, word):
    """Target address of an unconditional B at off, or None."""
    if (word & 0xfc000000) != 0x14000000:
        return None
    imm = word & 0x03ffffff
    if imm & 0x02000000:
        imm -= 0x04000000
    return off + imm * 4


def _is_str_d_off(word, off):
    """Match `str dN, [xR, #off]` (unsigned 8-byte scaled offset). Returns R or None."""
    imm12 = off // 8
    if (word & 0xfffffc00) == (0xfd000000 | (imm12 << 10)):
        r = (word >> 5) & 31
        if r not in (16, 17, 18, 31):
            return r
    return None


def _is_str_d_70(word):
    """Match `str dN, [xR, #0x70]` (UE4 FMatrix44f off-center offset). Returns R or None."""
    return _is_str_d_off(word, 0x70)


def _is_str_d_e0(word):
    """Match `str dN, [xR, #0xe0]` (UE5 FMatrix44d off-center offset). Returns R or None."""
    return _is_str_d_off(word, 0xe0)


def _is_proj_50_store(word, reg):
    """Match `str sN, [xReg, #0x50]` or `stp qA, qB, [xReg, #0x50]` (UE4 FMatrix44f)."""
    if (word & 0xffffffe0) == (0xbd005000 | (reg << 5)):
        return True
    if (word & 0xffff83e0) == (0xad028000 | (reg << 5)):
        return True
    return False


def _is_proj_a0_store(word, reg):
    """Match `str dN, [xReg, #0xa0]` or `stp qA, qB, [xReg, #0xa0]` (UE5 FMatrix44d)."""
    # str dN, [xReg, #0xa0]: imm12 = 0xa0 / 8 = 20 = 0x14 -> 0xfd005000 | (reg << 5) | N
    if (word & 0xffffffe0) == (0xfd005000 | (reg << 5)):
        return True
    # stp qA, qB, [xReg, #0xa0]: imm7 = 0xa0 / 16 = 10 -> 0xad050000
    if (word & 0xffff83e0) == (0xad050000 | (reg << 5)):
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


def _has_proj_store(img, text_end, center, reg, is_f64=False, radius=0x280):
    lo = max(0, (center - radius) & ~3)
    hi = min(text_end, (center + radius) & ~3)
    fn = _is_proj_a0_store if is_f64 else _is_proj_50_store
    for o in range(lo, hi, 4):
        w = struct.unpack_from('<I', img, o)[0]
        if fn(w, reg):
            return True
    return False


def _has_proj_50(img, text_end, center, reg, radius=0x280):
    return _has_proj_store(img, text_end, center, reg, False, radius)


def find(img, text_end, ro_off=0, data_off=0):
    """Return (sites, why) where sites is a sorted tuple of (site_off, base_reg, is_f64) for
    FMinimalViewInfo::CalculateProjectionMatrixGivenView (and any inlined copy) across UE 4 (f32) and UE 5 (f64)."""
    if text_end < 16:
        return (), ''

    text = img[:text_end]
    found = {}  # site_off -> (base_reg, is_f64)

    def _try_off_center(o, is_f64):
        w = struct.unpack_from('<I', text, o)[0]
        reg = _is_str_d_e0(w) if is_f64 else _is_str_d_70(w)
        if reg is None:
            return False
        # In UE5, `str d1, [x19, #0xe0]` may be followed by `str d0, [x8]` (storing M[2][1]) before the epilogue.
        nxt_off = o + 4
        if is_f64 and nxt_off + 4 < text_end:
            nw = struct.unpack_from('<I', text, nxt_off)[0]
            if (nw & 0xffc00000) == 0xfd000000:  # str d*, [x*, #imm]
                nxt_off += 4
        nxt = struct.unpack_from('<I', text, nxt_off)[0]
        tgt = _branch_target(nxt_off, nxt)
        site = tgt if (tgt is not None and 0 <= tgt < text_end - 4) else nxt_off
        if not (_has_proj_store(text, text_end, o, reg, is_f64) or _has_proj_store(text, text_end, site, reg, is_f64)):
            return False
        site_word = struct.unpack_from('<I', text, site)[0]
        if not _relocatable(site_word):
            return False
        val = (reg, is_f64)
        if site in found and found[site] != val:
            return 'conflict'
        found[site] = val
        return True

    # Anchor 1: `movi vA.2s, #0x40, lsl #24` followed within 6 words by `fdiv v*.2s` and `str dN, [xR, #0x70]` (UE4).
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
            if (w & 0xffe0fc00) == 0x2e20fc00:
                has_fdiv = True
            elif has_fdiv and _is_str_d_70(w) is not None:
                res = _try_off_center(o, False)
                if res == 'conflict':
                    return (), '[RED] ue_aspect: conflicting base registers at projection convergence site'
                if res:
                    break

    # Anchor 2: 0.001f * PI / 360.0f movz/movk (covers UE4 f32 and UE5 LWC f64).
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
                for is_f64 in (False, True):
                    res = _try_off_center(o, is_f64)
                    if res == 'conflict':
                        return (), '[RED] ue_aspect: conflicting base registers at projection convergence site'
                    if res:
                        matched = True
                        break
                if matched:
                    break
            if matched:
                break

    # Anchor 3: `fneg vD.2s, vN.2s` immediately followed by `str dD, [xR, #0x70]` (Square Enix UE 4.26, e.g. FF7 Rebirth).
    for m in _FNEG_2S_RE.finditer(text):
        off = m.start()
        if (off & 3) or off + 12 > text_end:
            continue
        w0 = struct.unpack_from('<I', text, off)[0]
        if (w0 & 0xfffffc00) != 0x2ea0f800:
            continue
        d = w0 & 31
        w1 = struct.unpack_from('<I', text, off + 4)[0]
        if _is_str_d_70(w1) is not None and (w1 & 31) == d:
            res = _try_off_center(off + 4, False)
            if res == 'conflict':
                return (), '[RED] ue_aspect: conflicting base registers at projection convergence site'

    if not found:
        return (), ''
    sites = tuple((o, r, f64) for o, (r, f64) in sorted(found.items()))
    desc = ', '.join(f'{o:#x}(x{r},{"f64" if f64 else "f32"})' for o, r, f64 in sites)
    return sites, f'Unreal Engine camera aspect ({len(sites)} site(s): {desc})'


def emit_stub(ctx, site_off, reg, orig_word, adrp_fn, b_fn, is_f64=False):
    """Emit the CAMERA_ASPECT stub at ctx.here() for (site_off, reg, is_f64) and return the stub entry offset."""
    def b_cond(from_off, to_off, cond):
        d = to_off - from_off
        assert d % 4 == 0 and -(1 << 20) <= d < (1 << 20)
        return 0x54000000 | (((d >> 2) & 0x7ffff) << 5) | (cond & 0xf)

    entry = ctx.here()
    if is_f64:
        # UE5 LWC double-precision FMatrix44d at [xReg, #0xa0..#0x11f]: M[0][0]=+0xa0, M[1][1]=+0xc8, M[3][3]=+0x118.
        # Preserves x16/x17, NZCV, and full 128-bit q0..q3; verifies perspective before reading state +0x64 and clears
        # +0x68 with stlr wzr when R <= 0.0 so a live toggle back to 16:9 drops the active ack.
        taller_off = entry + 32 * 4
        ack_off = entry + 35 * 4
        clear_off = entry + 40 * 4
        done_off = entry + 42 * 4
        words = [
            0xd10183ff,                                # 0:  sub  sp, sp, #0x60
            0xa90047f0,                                # 1:  stp  x16, x17, [sp]
            0xd53b4211,                                # 2:  mrs  x17, NZCV
            0xf9000bf1,                                # 3:  str  x17, [sp, #0x10]
            0xad0107e0,                                # 4:  stp  q0, q1, [sp, #0x20]
            0xad020fe2,                                # 5:  stp  q2, q3, [sp, #0x40]
            0xfd408c03 | (reg << 5),                   # 6:  ldr  d3, [xReg, #0x118]  (M[3][3], imm12=0x23)
            0x1e602068,                                # 7:  fcmp d3, #0.0
            b_cond(entry + 8 * 4, done_off, 0x1),      # 8:  b.ne done
            0xfd405001 | (reg << 5),                   # 9:  ldr  d1, [xReg, #0xa0]   (M[0][0], imm12=0x14)
            0x1e602028,                                # 10: fcmp d1, #0.0
            b_cond(entry + 11 * 4, done_off, 0x0),     # 11: b.eq done
            0xfd406402 | (reg << 5),                   # 12: ldr  d2, [xReg, #0xc8]   (M[1][1], imm12=0x19)
            0x1e602048,                                # 13: fcmp d2, #0.0
            b_cond(entry + 14 * 4, done_off, 0x0),     # 14: b.eq done
            adrp_fn(16, entry + 15 * 4, ctx.state),    # 15: adrp x16, state
            0xb9406611,                                # 16: ldr  w17, [x16, #0x64]
            0x1e270220,                                # 17: fmov s0, w17
            0x1e22c000,                                # 18: fcvt d0, s0
            0x1e602008,                                # 19: fcmp d0, #0.0
            b_cond(entry + 20 * 4, clear_off, 0xd),    # 20: b.le clear
            0x5291c731,                                # 21: movz w17, #0x8e39
            0x72a7fc71,                                # 22: movk w17, #0x3fe3, lsl #16
            0x1e270223,                                # 23: fmov s3, w17
            0x1e22c063,                                # 24: fcvt d3, s3
            0x1e632000,                                # 25: fcmp d0, d3
            b_cond(entry + 26 * 4, ack_off, 0x0),      # 26: b.eq ack
            b_cond(entry + 27 * 4, taller_off, 0xb),   # 27: b.lt taller
            0x1e601863,                                # 28: fdiv d3, d3, d0
            0x1e630821,                                # 29: fmul d1, d1, d3
            0xfd005001 | (reg << 5),                   # 30: str  d1, [xReg, #0xa0]
            b_fn(entry + 31 * 4, ack_off),             # 31: b    ack
            0x1e631803,                                # 32: fdiv d3, d0, d3
            0x1e630842,                                # 33: fmul d2, d2, d3
            0xfd006402 | (reg << 5),                   # 34: str  d2, [xReg, #0xc8]
            0x1e624000,                                # 35: fcvt s0, d0
            0x1e260011,                                # 36: fmov w17, s0
            0x9101a210,                                # 37: add  x16, x16, #0x68
            0x889ffe11,                                # 38: stlr w17, [x16]
            b_fn(entry + 39 * 4, done_off),            # 39: b    done
            0x9101a210,                                # 40: add  x16, x16, #0x68
            0x889ffe1f,                                # 41: stlr wzr, [x16]
            0xad420fe2,                                # 42: ldp  q2, q3, [sp, #0x40]
            0xad4107e0,                                # 43: ldp  q0, q1, [sp, #0x20]
            0xf9400bf1,                                # 44: ldr  x17, [sp, #0x10]
            0xd51b4211,                                # 45: msr  NZCV, x17
            0xa94047f0,                                # 46: ldp  x16, x17, [sp]
            0x910183ff,                                # 47: add  sp, sp, #0x60
            orig_word,                                 # 48: replayed instruction
            b_fn(entry + 49 * 4, site_off + 4),        # 49: b    site_off + 4
        ]
        assert ctx.state % 0x1000 == 0, 'ue_aspect state page must be page-aligned'
        for w in words:
            ctx.emit(w)
        return entry
    # Layout (47 words):
    #   0..5:   prologue (sub sp,#0x60; stp x16,x17; mrs/str NZCV; stp q0,q1; stp q2,q3)
    #   6..14:  perspective check (M[3][3]==0, M[0][0]!=0, M[1][1]!=0 -> else done)
    #  15..19:  load state+0x64 -> s0; fcmp s0,#0.0; b.le clear
    #  20..25:  compare s0 against 16/9 -> eq ack, lt taller
    #  26..29:  Hor+ (wider): M[0][0] *= (16/9) / R; b ack
    #  30..32:  taller (Vert+): M[1][1] *= R / (16/9)
    #  33..36:  ack: stlr w17, [state+0x68]; b done
    #  37..38:  clear: stlr wzr, [state+0x68]
    #  39..46:  done: epilogue (restore q2..q3, q0..q1, NZCV, x16..x17, sp), orig_word, b site+4
    taller_off = entry + 30 * 4
    ack_off = entry + 33 * 4
    clear_off = entry + 37 * 4
    done_off = entry + 39 * 4

    words = [
        0xd10183ff,                                # 0:  sub  sp, sp, #0x60
        0xa90047f0,                                # 1:  stp  x16, x17, [sp, #0x00]
        0xd53b4211,                                # 2:  mrs  x17, NZCV
        0xf9000bf1,                                # 3:  str  x17, [sp, #0x10]
        0xad0107e0,                                # 4:  stp  q0, q1, [sp, #0x20]
        0xad020fe2,                                # 5:  stp  q2, q3, [sp, #0x40]
        0xbd408c03 | (reg << 5),                   # 6:  ldr  s3, [xReg, #0x8c]
        0x1e202068,                                # 7:  fcmp s3, #0.0
        b_cond(entry + 8 * 4, done_off, 0x1),      # 8:  b.ne done
        0xbd405001 | (reg << 5),                   # 9:  ldr  s1, [xReg, #0x50]
        0x1e202028,                                # 10: fcmp s1, #0.0
        b_cond(entry + 11 * 4, done_off, 0x0),     # 11: b.eq done
        0xbd406402 | (reg << 5),                   # 12: ldr  s2, [xReg, #0x64]
        0x1e202048,                                # 13: fcmp s2, #0.0
        b_cond(entry + 14 * 4, done_off, 0x0),     # 14: b.eq done
        adrp_fn(16, entry + 15 * 4, ctx.state),    # 15: adrp x16, state
        0xb9406611,                                # 16: ldr  w17, [x16, #0x64]
        0x1e270220,                                # 17: fmov s0, w17
        0x1e202008,                                # 18: fcmp s0, #0.0
        b_cond(entry + 19 * 4, clear_off, 0xd),    # 19: b.le clear
        0x5291c731,                                # 20: movz w17, #0x8e39
        0x72a7fc71,                                # 21: movk w17, #0x3fe3, lsl #16
        0x1e270223,                                # 22: fmov s3, w17
        0x1e232000,                                # 23: fcmp s0, s3
        b_cond(entry + 24 * 4, ack_off, 0x0),      # 24: b.eq ack
        b_cond(entry + 25 * 4, taller_off, 0xb),   # 25: b.lt taller
        0x1e201863,                                # 26: fdiv s3, s3, s0
        0x1e230821,                                # 27: fmul s1, s1, s3
        0xbd005001 | (reg << 5),                   # 28: str  s1, [xReg, #0x50]
        b_fn(entry + 29 * 4, ack_off),             # 29: b    ack
        0x1e231803,                                # 30: fdiv s3, s0, s3
        0x1e230842,                                # 31: fmul s2, s2, s3
        0xbd006402 | (reg << 5),                   # 32: str  s2, [xReg, #0x64]
        0x1e260011,                                # 33: fmov w17, s0
        0x9101a210,                                # 34: add  x16, x16, #0x68
        0x889ffe11,                                # 35: stlr w17, [x16]
        b_fn(entry + 36 * 4, done_off),            # 36: b    done
        0x9101a210,                                # 37: add  x16, x16, #0x68
        0x889ffe1f,                                # 38: stlr wzr, [x16]
        0xad420fe2,                                # 39: ldp  q2, q3, [sp, #0x40]
        0xad4107e0,                                # 40: ldp  q0, q1, [sp, #0x20]
        0xf9400bf1,                                # 41: ldr  x17, [sp, #0x10]
        0xd51b4211,                                # 42: msr  NZCV, x17
        0xa94047f0,                                # 43: ldp  x16, x17, [sp, #0x00]
        0x910183ff,                                # 44: add  sp, sp, #0x60
        orig_word,                                 # 45: replayed instruction
        b_fn(entry + 46 * 4, site_off + 4),        # 46: b    site_off + 4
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
