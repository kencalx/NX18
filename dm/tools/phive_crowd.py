#!/usr/bin/env python3
"""Nintendo EPD Phive / Owl crowd throttler locator and Havok kernel namer, found structurally
without a build ID or hardcoded offsets.

1. find_crowd_sites(img, text_end, ro_off, data_off):
   Recovers all seven Owl / LODMgr and LocalDepthShadowParam crowd throttler sites (DM_OOT_CROWD):
   - Anchors on exact .rodata parameter reflection strings:
       "CalcIntervalOnCalcSkipForce", "ClothSkipNearestPriority" (or "ClothSkipNearest"),
       and "IsHideShadowOnCalcSkip".
   - Follows adrp + add code references in [0, text_end) to the Owl reflection / getter routines
     to extract exact struct field offsets dynamically (+0x48 / +0xbb for CalcIntervalOnCalcSkipForce,
     +0x54 for ClothSkipNearestPriority, +0x8f for IsHideShadowOnCalcSkip in OOT v131072).
   - Follows callers of the CalcIntervalOnCalcSkipForce getter to locate the unique LODMgr::calc
     interval check (ldr wD, [x0]; cmp wD, #2; b.lt ...; udiv/msub stagger) and dynamically extracts
     LODComponent's mStateFlags (+0xb8), mArea (+0xb4), mViewState (+0xb5), and the zone register.
   - Matches the two Havok Cloth ClothSkipNearest bucket count sites (cmp xI, #3; umaddl; csel lo;
     ldr wC, [xB, #off]; cmp wC, #1; b.lt -> ldr xF, [xLod, #mStateFlags]; tbz xF, #38):
     one inside LODMgr::calc (main list) and one outside (LODMgr::calcLODList child list),
     dynamically extracting each site's LODComponent register and mFlags16 (+0xc4) offset.
   - Matches the two LocalDepthShadowParam::IsHideShadowOnCalcSkip sites using the dynamically
     extracted +0x8f offset (blr; cbnz x0; ldrb wD, [xP, #off]; [mov]; cmp wD, #1; b.ne; ... b fade),
     both in the same shadow-update function, then follows each unconditional branch directly to its
     fade block to recover the two mViewState (+0xb5) checks (cmp w, #8; bl protect; ldrh [xLod, #flags16];
     tbz #4; ldrb wD, [xLod, #view_state]; cmp wD, #1; b.ne).
   - Fails closed (returns (None, reason)) if any link is missing, ambiguous, or inconsistent.

2. havok_kernel_names(img, text_end, ro_off, data_off):
   Maps embedded Havok __PRETTY_FUNCTION__, class / hkTypeBuilder reflection strings, and Itanium
   RTTI class names (hcl*, hknp*, hkcd*, hka*, hkai*, hkp*, hkb*) to .text function starts
   ({fn_start: label}) via adrp + add code xrefs, RTTI vtables, and Havok metadata pointer tables.

Usage on its own: phive_crowd.py <module>... (reports crowd match and Havok kernel count per module)"""
import bisect
import os
import re
import struct
import sys

# Parameter reflection string anchors in .rodata (exact NUL-terminated C strings).
STR_CALC_INTERVAL = b'CalcIntervalOnCalcSkipForce\0'
STR_CLOTH_PRIORITY = b'ClothSkipNearestPriority\0'
STR_CLOTH_NEAREST = b'ClothSkipNearest\0'
STR_HIDE_SHADOW = b'IsHideShadowOnCalcSkip\0'

RETS = frozenset((0xD65F03C0, 0xD65F0BFF, 0xD65F0FFF))  # ret, retaa, retab

# Fast O(N) Havok string anchor and strict validators (no backtracking on binary .rodata).
_ADRP_HI_RE = re.compile(rb'[\x90\xb0\xd0\xf0]')
_HK_ANCHOR_RE = re.compile(rb'hcl|hknp|hkcd|hkai|hka|hkp|hkb|hkType')
_HK_CLASS_RE = re.compile(r'^(?:hcl|hknp|hkcd|hkai|hka|hkp|hkb|hkType)[A-Za-z0-9_:]{2,90}$')
_HK_PRETTY_RE = re.compile(
    r'^[A-Za-z0-9_ :*<>,&~()]+?\b(?:hcl|hknp|hkcd|hkai|hka|hkp|hkb|hk)[A-Za-z0-9_]*::[A-Za-z0-9_~]+\([^)]{0,160}\)$'
)
_HK_RTTI_RE = re.compile(
    r'^N?(?:\d+[A-Za-z0-9_]+)*\d+(?:hcl|hknp|hkcd|hkai|hka|hkp|hkb|hk)[A-Za-z0-9_]+E?$'
)


def _signed(v: int, bits: int) -> int:
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


def _word(img: bytes | bytearray | memoryview, off: int) -> int:
    return struct.unpack_from('<I', img, off)[0]


def _adrp(w: int, pc: int) -> tuple[int, int] | None:
    if (w & 0x9F000000) != 0x90000000:
        return None
    imm = ((((w >> 5) & 0x7FFFF) << 2) | ((w >> 29) & 3)) << 12
    if imm & (1 << 32):
        imm -= 1 << 33
    return w & 31, (pc & ~0xFFF) + imm


def _add_imm64(w: int) -> tuple[int, int, int] | None:
    """(rd, rn, imm12) for 64-bit add xD, xN, #imm12 (sh=0), else None."""
    if (w & 0xFFC00000) != 0x91000000:
        return None
    return w & 31, (w >> 5) & 31, (w >> 10) & 0xFFF


def _is_bl(w: int) -> bool:
    return (w & 0xFC000000) == 0x94000000


def _is_b(w: int) -> bool:
    return (w & 0xFC000000) == 0x14000000


def _b_target(w: int, pc: int) -> int:
    return pc + _signed(w & 0x3FFFFFF, 26) * 4


def _cond_target(w: int, pc: int) -> int:
    return pc + _signed((w >> 5) & 0x7FFFF, 19) * 4


def _tb_target(w: int, pc: int) -> int:
    return pc + _signed((w >> 5) & 0x3FFF, 14) * 4


def _ldrb_imm(w: int) -> tuple[int, int, int] | None:
    """(rt, rn, off) for ldrb wT, [xN, #off], else None."""
    if (w & 0xFFC00000) != 0x39400000:
        return None
    return w & 31, (w >> 5) & 31, (w >> 10) & 0xFFF


def _ldrh_imm(w: int) -> tuple[int, int, int] | None:
    """(rt, rn, off) for ldrh wT, [xN, #off], else None."""
    if (w & 0xFFC00000) != 0x79400000:
        return None
    return w & 31, (w >> 5) & 31, ((w >> 10) & 0xFFF) * 2


def _ldr32_imm(w: int) -> tuple[int, int, int] | None:
    """(rt, rn, off) for ldr wT, [xN, #off], else None."""
    if (w & 0xFFC00000) != 0xB9400000:
        return None
    return w & 31, (w >> 5) & 31, ((w >> 10) & 0xFFF) * 4


def _ldr64_imm(w: int) -> tuple[int, int, int] | None:
    """(rt, rn, off) for ldr xT, [xN, #off], else None."""
    if (w & 0xFFC00000) != 0xF9400000:
        return None
    return w & 31, (w >> 5) & 31, ((w >> 10) & 0xFFF) * 8


def _mov_reg64(w: int) -> tuple[int, int] | None:
    """(rd, rm) for mov xD, xM (orr xD, xzr, xM), else None."""
    if (w & 0xFFE0FFE0) != 0xAA0003E0:
        return None
    return w & 31, (w >> 16) & 31


def _mov_reg32(w: int) -> tuple[int, int] | None:
    """(rd, rm) for mov wD, wM (orr wD, wzr, wM), else None."""
    if (w & 0xFFE0FFE0) != 0x2A0003E0:
        return None
    return w & 31, (w >> 16) & 31


def _movz32(w: int) -> tuple[int, int] | None:
    """(rd, imm) for movz wD, #imm (hw=0), else None."""
    if (w & 0xFFE00000) != 0x52800000:
        return None
    return w & 31, (w >> 5) & 0xFFFF


def _cmp32_imm(w: int) -> tuple[int, int] | None:
    """(rn, imm12) for cmp wN, #imm12 (subs wzr, wN, #imm12, sh=0), else None."""
    if (w & 0xFFC0001F) != 0x7100001F:
        return None
    return (w >> 5) & 31, (w >> 10) & 0xFFF


def _cmp64_imm(w: int) -> tuple[int, int] | None:
    """(rn, imm12) for cmp xN, #imm12 (subs xzr, xN, #imm12, sh=0), else None."""
    if (w & 0xFFC0001F) != 0xF100001F:
        return None
    return (w >> 5) & 31, (w >> 10) & 0xFFF


def _cmp64_reg(w: int) -> tuple[int, int] | None:
    """(rn, rm) for cmp xN, xM (subs xzr, xN, xM, lsl #0), else None."""
    if (w & 0xFFE0FC1F) != 0xEB00001F:
        return None
    return (w >> 5) & 31, (w >> 16) & 31


def _tbz_tbnz(w: int, pc: int) -> tuple[bool, int, int, int] | None:
    """(is_tbnz, rt, bit, target) for tbz/tbnz, else None."""
    if (w & 0x7E000000) != 0x36000000:
        return None
    is_nz = bool((w >> 24) & 1)
    bit = (((w >> 31) & 1) << 5) | ((w >> 19) & 0x1F)
    return is_nz, w & 31, bit, _tb_target(w, pc)


def _cbz_cbnz(w: int, pc: int) -> tuple[bool, bool, int, int] | None:
    """(is_64, is_nz, rt, target) for cbz/cbnz, else None."""
    if (w & 0x7E000000) != 0x34000000:
        return None
    return bool((w >> 31) & 1), bool((w >> 24) & 1), w & 31, _cond_target(w, pc)


def _relocated(img: bytes) -> dict[int, int]:
    """Relative relocation map {offset: value} from MOD0 dynamic tables, or {} if absent."""
    if len(img) < 8:
        return {}
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from loader_census import got_values
    try:
        return got_values(img)
    except (struct.error, IndexError, ValueError):
        return {}


def _fde_ranges(img: bytes, text_end: int) -> list[tuple[int, int]]:
    """Sorted [(start, end)] from .eh_frame when MOD0 is present, else empty list."""
    if len(img) < 8:
        return []
    m0 = struct.unpack_from('<I', img, 4)[0]
    if m0 + 24 > len(img) or img[m0:m0 + 4] != b'MOD0':
        return []
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import nso_code
    try:
        return [(s, e) for s, e in nso_code.fde_ranges(img) if 0 <= s < e <= text_end]
    except (AssertionError, struct.error, IndexError, ValueError):
        return []


def _fn_bounds(addr: int, fdes: list[tuple[int, int]], starts: list[int], text_end: int) -> tuple[int, int]:
    """Containing (start, end) from FDE table if available, else a local window around addr."""
    if fdes:
        i = bisect.bisect_right(starts, addr) - 1
        if i >= 0 and addr < fdes[i][1]:
            return fdes[i]
    return max(0, addr - 0x4000), min(text_end, addr + 0x4000)


def _find_cstr_all(img: bytes, needle: bytes, ro_off: int, data_off: int) -> list[int]:
    """All exact NUL-delimited occurrences of needle (including trailing NUL) in [ro_off, data_off)."""
    hits: list[int] = []
    pos = img.find(needle, ro_off, data_off)
    while pos >= 0:
        if pos == ro_off or img[pos - 1] == 0:
            hits.append(pos)
        pos = img.find(needle, pos + 1, data_off)
    return hits


def _find_adrp_add_refs(img: bytes, text_end: int, target: int) -> list[tuple[int, int, int]]:
    """All (adrp_pc, add_pc, rd) in [0, text_end) computing exact address target."""
    page = target & ~0xFFF
    lo = target & 0xFFF
    b1_choices = b''.join(re.escape(bytes([((lo & 0x3F) << 2) | r])) for r in range(4))
    pat = re.compile(rb'(?=[' + b1_choices + rb']' + re.escape(bytes([lo >> 6])) + rb'\x91)')
    out: list[tuple[int, int, int]] = []
    for mt in pat.finditer(img, 0, text_end):
        j = mt.start() - 1
        if j < 0 or j % 4:
            continue
        add = _add_imm64(_word(img, j))
        if add is None or add[2] != lo:
            continue
        rd, rn, _ = add
        for i in range(j - 4, max(-4, j - 36), -4):
            ap = _adrp(_word(img, i), i)
            if ap is not None and ap[0] == rn and ap[1] == page:
                out.append((i, j, rd))
                break
    return out


def _extract_reflection_param(
    img: bytes, text_end: int, refs: list[tuple[int, int, int]]
) -> tuple[set[int], set[int]]:
    """From Owl parameter reflection references to a field name string, extract:
    (field_offsets, getter_addrs).
    - Direct reflection emits: add xD, xObj, #<field_off>; ... stp ..., xD, [x29, #-0x10]; ... adrp+add name
    - Getter reflection emits: mov x0, xObj; bl <getter>; ... adrp+add name
      where <getter> inspects ldrb wA, [x0, #flag_off]; tbz/tbnz wA, #0; add x0, x0, #<field_off>; ret."""
    field_offs: set[int] = set()
    getters: set[int] = set()
    for adrp_pc, _, _ in refs:
        # 1. Check getter call form: mov x0, xObj (or callee-saved) + bl <getter> within [adrp_pc - 24, adrp_pc)
        found_getter = False
        for p in range(max(0, adrp_pc - 24), adrp_pc, 4):
            w = _word(img, p)
            if not _is_bl(w):
                continue
            tgt = _b_target(w, p)
            if not (0 <= tgt <= text_end - 16) or tgt % 4:
                continue
            # Check predecessor mov x0, xObj
            if p >= 4:
                mv = _mov_reg64(_word(img, p - 4))
                if mv is not None and mv[0] == 0 and 19 <= mv[1] <= 28:
                    getters.add(tgt)
                    found_getter = True
                    break
        if found_getter:
            continue
        # 2. Check direct reflection form: walk backwards from adrp_pc up to 40 bytes for the nearest
        # add xD, xObj, #<off> followed closely by stp x?, xD, [x29, #-0x10], stopping at blr/ret/b.cond.
        for p in range(adrp_pc - 4, max(-4, adrp_pc - 44), -4):
            pw = _word(img, p)
            if pw in RETS or (pw & 0xFFFFFC1F) == 0xD63F0000:  # ret / blr boundary of previous field
                break
            add = _add_imm64(pw)
            if add is None:
                continue
            rd, rn, imm = add
            if not (19 <= rn <= 28) or imm == 0 or imm >= 0x400:
                continue
            matched_stp = False
            for q in range(p + 4, min(adrp_pc, p + 16), 4):
                qw = _word(img, q)
                # stp xRt, xRt2, [xRn, #imm] (signed offset 64-bit: 0xA9000000 mask 0xFFC00000)
                if (qw & 0xFFC00000) == 0xA9000000 and ((qw >> 10) & 31) == rd:
                    field_offs.add(imm)
                    matched_stp = True
                    break
            if matched_stp:
                break
    return field_offs, getters


def _inspect_getter_field_offset(img: bytes, text_end: int, getter: int) -> tuple[int, int] | None:
    """Verify Owl parameter getter fast-path shape and return (field_off, flag_off) or None.
    Supports both tail-fast-path (OOT: ldrb wA, [x0, #flag]; tbz wA, #0, slow; add x0, x0, #field; ret)
    and prologue-first (SMBW/MvDK: ... ldrb wA, [x0, #flag]; mov xS, x0; tbnz wA, #0, fast -> add x0, xS, #field)."""
    if not (0 <= getter <= text_end - 16) or getter % 4:
        return None
    # Pattern 1 (fast path at entry): ldrb wA, [x0, #flag]; tbz wA, #0, slow; add x0, x0, #field; ret
    ld = _ldrb_imm(_word(img, getter))
    tb = _tbz_tbnz(_word(img, getter + 4), getter + 4)
    ad = _add_imm64(_word(img, getter + 8))
    if (
        ld is not None and ld[1] == 0
        and tb is not None and not tb[0] and tb[1] == ld[0] and tb[2] == 0
        and ad is not None and ad[0] == 0 and ad[1] == 0 and ad[2] > 0
        and _word(img, getter + 12) in RETS
    ):
        return ad[2], ld[2]
    # Pattern 2 (prologue before flag check): scan first 8 insns for ldrb wA, [x0, #flag] + tbnz wA, #0, target
    for off in range(0, min(32, text_end - getter - 8), 4):
        ld2 = _ldrb_imm(_word(img, getter + off))
        if ld2 is None or ld2[1] != 0:
            continue
        for step in (4, 8):
            if getter + off + step >= text_end:
                continue
            tb2 = _tbz_tbnz(_word(img, getter + off + step), getter + off + step)
            if tb2 is not None and tb2[0] and tb2[1] == ld2[0] and tb2[2] == 0:
                tgt = tb2[3]
                if 0 <= tgt <= text_end - 16 and tgt % 4 == 0:
                    for k in range(tgt, min(text_end, tgt + 24), 4):
                        ad2 = _add_imm64(_word(img, k))
                        if ad2 is not None and ad2[0] == 0 and ad2[2] > 0:
                            return ad2[2], ld2[2]
    return None


def _find_calcskip_site(
    img: bytes,
    text_end: int,
    getters: dict[int, int | None],
    field_off: int,
    fdes: list[tuple[int, int]],
    starts: list[int],
) -> tuple[dict | None, str]:
    """Locate the unique LODMgr::calc CalcIntervalOnCalcSkipForce consumer site across
    the validated reflection getters:
      bl <getter>
      ldr wD, [x0]        <-- site
      cmp wD, #2
      b.lt <skip>
      ... udiv wQ, wN, wD; msub wR, wQ, wD, wN ..."""
    # Byte pre-filter: ldr wD, [x0] has bytes [D, 0x00, 0x40, 0xb9] for D in 0..30.
    pat = re.compile(rb'[\x00-\x1e]\x00\x40\xb9')
    matches: list[dict] = []
    for mt in pat.finditer(img, 4, text_end - 12):
        site = mt.start()
        if site % 4:
            continue
        w_call = _word(img, site - 4)
        if not _is_bl(w_call):
            continue
        getter = _b_target(w_call, site - 4)
        if getter not in getters:
            continue
        orig = _word(img, site)
        ld = _ldr32_imm(orig)
        if ld is None or ld[1] != 0 or ld[2] != 0:
            continue
        dst = ld[0]
        cmp2 = _cmp32_imm(_word(img, site + 4))
        if cmp2 != (dst, 2):
            continue
        if (_word(img, site + 8) & 0xFF00001F) != 0x5400000B:  # b.lt
            continue
        # Confirm staggered modulo divider (udiv + msub by dst) within next 64 bytes
        has_div = False
        for p in range(site + 12, min(text_end - 4, site + 64), 4):
            wu = _word(img, p)
            wm = _word(img, p + 4)
            # udiv wQ, wN, wM: (wu & 0xFFE0FC00) == 0x1AC00800, rm == dst
            # msub wR, wQ, wM, wN: (wm & 0xFFE08000) == 0x1B008000, rm == dst, rn == wQ
            if (
                (wu & 0xFFE0FC00) == 0x1AC00800
                and ((wu >> 16) & 31) == dst
                and (wm & 0xFFE08000) == 0x1B008000
                and ((wm >> 16) & 31) == dst
                and ((wm >> 5) & 31) == (wu & 31)
            ):
                has_div = True
                break
        if not has_div:
            continue
        # Extract LODComponent register, mStateFlags, mArea, mViewState, and zone register from [site - 0x90, site)
        lod_info = _extract_lod_calc_context(img, site)
        if lod_info is None:
            continue
        fn_range = _fn_bounds(site, fdes, starts, text_end)
        calc_regs = {
            'dst': dst,
            'ptr': 0,
            'zone': lod_info['zone_reg'],
            'lod': lod_info['lod_reg'],
        }
        if lod_info['dist_reg'] is not None:
            calc_regs['dist'] = lod_info['dist_reg']
        hit = {
            'site': site,
            'back': site + 4,
            'orig_word': orig,
            'regs': calc_regs,
            'getter': getter,
            'flag_off': getters[getter],
            'field_off': field_off,
            'fn': fn_range,
            'lod_ctx': lod_info,
        }
        if lod_info['dist_off'] is not None:
            hit['dist_off'] = lod_info['dist_off']
        matches.append(hit)
    glist = ', '.join(f'{g:#x}' for g in sorted(getters))
    if not matches:
        return None, f'CalcIntervalOnCalcSkipForce getter(s) [{glist}] (+{field_off:#x}) have no LODMgr::calc consumer'
    if len(matches) > 1:
        return None, (
            f'[RED] CalcIntervalOnCalcSkipForce getter(s) [{glist}]: '
            f'{len(matches)} consumer sites ({", ".join(f"{x["site"]:#x}" for x in matches)})'
        )
    return matches[0], ''


def _may_write_callee_reg(w: int, reg: int) -> bool:
    """Conservative AArch64 check: False only when w provably does not modify callee-saved x<reg>/w<reg>."""
    if not (19 <= reg <= 28):
        return True
    # Control flow & AAPCS64 calls (callee-saved x19..x28 preserved across bl/blr)
    if (w & 0x7C000000) == 0x14000000:  # b / bl
        return False
    if (w & 0xFF000010) == 0x54000000:  # b.cond
        return False
    if (w & 0x7E000000) in (0x34000000, 0x36000000):  # cbz/cbnz/tbz/tbnz
        return False
    if w in RETS or (w & 0xFFFFFC1F) == 0xD63F0000 or w == 0xD503201F:  # ret/blr/nop
        return False
    # Unsigned-offset load/store (no writeback): store writes nothing, GPR load writes rt=w&31
    if (w & 0x3B000000) == 0x39000000:
        is_load = bool((w >> 22) & 3)
        is_vec = bool((w >> 26) & 1)
        return is_load and (not is_vec) and ((w & 31) == reg)
    # Pair load/store (signed offset / pre / post / non-temporal)
    if (w & 0x3A000000) == 0x28000000:
        is_load = bool((w >> 22) & 1)
        is_vec = bool((w >> 26) & 1)
        is_wb = bool((w >> 23) & 1)
        if is_wb and (((w >> 5) & 31) == reg):
            return True
        if is_load and not is_vec and ((w & 31) == reg or ((w >> 10) & 31) == reg):
            return True
        return False
    # Data processing (imm & reg): adr/adrp, add/sub(s) imm/reg, logical imm/reg, movz/n/k,
    # bitfield, cond-select, cond-compare, div/mul/madd/msub -> writes only rd=w&31 (if rd != 31)
    op0 = (w >> 25) & 0xF
    if op0 in (0x8, 0x9, 0xA, 0xB, 0x5, 0xD):
        return (w & 31) == reg
    return True


def _extract_lod_calc_context(img: bytes, site: int) -> dict | None:
    """Inspect [site - 0x90, site) in LODMgr::calc to extract lod_reg, state_flags_off,
    area_off, view_state_off, zone_reg, and optional dist_reg (mDistToCameraSq at +0x94)
    without hardcoding registers."""
    lo = max(0, site - 0x90)
    # Find: ldr xA, [xLod, #sf_off] ... cmp xB, #0x80; b.ne
    lod_reg = None
    sf_off = None
    sf_ld_pc = None
    sf_pc = None
    for p in range(lo, site - 16, 4):
        ld = _ldr64_imm(_word(img, p))
        if ld is None or not (19 <= ld[1] <= 28) or ld[2] == 0:
            continue
        # Within next 20 bytes look for cmp x*, #0x80 followed by b.ne
        for q in range(p + 4, min(site - 4, p + 24), 4):
            c = _cmp64_imm(_word(img, q))
            if c is not None and c[1] == 0x80 and (_word(img, q + 4) & 0xFF00001F) == 0x54000001:
                lod_reg = ld[1]
                sf_off = ld[2]
                sf_ld_pc = p
                sf_pc = q + 8
                break
        if lod_reg is not None:
            break
    if lod_reg is None or sf_off is None or sf_ld_pc is None or sf_pc is None:
        return None

    # After cmp #0x80 / b.ne, find consecutive ldrb [xLod, #area_off] + cbz -> zero_lbl
    # and ldrb [xLod, #vs_off] + cbz -> zero_lbl, where zero_lbl executes mov wZone, wzr
    area_off = None
    vs_off = None
    zone_reg = None
    area_reg = None
    area_check_pc = None
    for p in range(sf_pc, site - 16, 4):
        ld1 = _ldrb_imm(_word(img, p))
        cb1 = _cbz_cbnz(_word(img, p + 4), p + 4)
        ld2 = _ldrb_imm(_word(img, p + 8))
        cb2 = _cbz_cbnz(_word(img, p + 12), p + 12)
        if (
            ld1 is not None and ld1[1] == lod_reg
            and cb1 is not None and not cb1[0] and not cb1[1] and cb1[2] == ld1[0]
            and ld2 is not None and ld2[1] == lod_reg
            and cb2 is not None and not cb2[0] and not cb2[1] and cb2[2] == ld2[0]
            and cb1[3] == cb2[3]
            and p < cb1[3] < site
        ):
            mv = _mov_reg32(_word(img, cb1[3]))
            if mv is not None and mv[1] == 31 and 19 <= mv[0] <= 28:
                area_off = ld1[2]
                vs_off = ld2[2]
                zone_reg = mv[0]
                area_reg = ld1[0]
                area_check_pc = p + 16
                break
    if area_off is None or vs_off is None or zone_reg is None:
        return None

    # Optionally locate ldr wDist, [xLod, #0x94] (mDistToCameraSq) before state_flags check,
    # and verify dist_reg is not clobbered before site (including along the mArea == 5 path).
    dist_reg = None
    dist_off = None
    dist_lo = max(0, site - 0x100)
    near_target = None
    if area_reg is not None and area_check_pc is not None and area_check_pc + 8 <= site:
        c5 = _cmp32_imm(_word(img, area_check_pc))
        w_beq = _word(img, area_check_pc + 4)
        if c5 == (area_reg, 5) and (w_beq & 0xFF00001F) == 0x54000000:
            near_target = _cond_target(w_beq, area_check_pc + 4)
    for p in range(sf_ld_pc - 4, dist_lo - 4, -4):
        ld_d = _ldr32_imm(_word(img, p))
        if ld_d is None or ld_d[1] != lod_reg or ld_d[2] != 0x94:
            continue
        cand = ld_d[0]
        if not (19 <= cand <= 28) or cand in (lod_reg, zone_reg):
            continue
        # Verify cand is untouched across [p + 4, site)
        clobbered = any(_may_write_callee_reg(_word(img, q), cand) for q in range(p + 4, site, 4))
        # Also verify the mArea == 5 -> AreaNear block preserves cand before jumping back
        if not clobbered and near_target is not None and 0 <= near_target <= len(img) - 8 and near_target % 4 == 0:
            returned = False
            for q in range(near_target, min(len(img), near_target + 64), 4):
                wq = _word(img, q)
                if _may_write_callee_reg(wq, cand):
                    clobbered = True
                    break
                if _is_b(wq):
                    bt = _b_target(wq, q)
                    if p < bt <= site:
                        returned = True
                    break
            if not returned:
                clobbered = True
        if not clobbered:
            dist_reg = cand
            dist_off = 0x94
        break

    return {
        'lod_reg': lod_reg,
        'state_flags_off': sf_off,
        'area_off': area_off,
        'view_state_off': vs_off,
        'zone_reg': zone_reg,
        'dist_reg': dist_reg,
        'dist_off': dist_off,
    }


def _find_cloth_sites(
    img: bytes,
    text_end: int,
    lod_calc_fn: tuple[int, int],
    expected_sf_off: int,
    expected_calc_lod_reg: int,
    fdes: list[tuple[int, int]],
    starts: list[int],
) -> tuple[dict | None, dict | None, str]:
    """Locate the two Havok Cloth ClothSkipNearest bucket count sites:
      ldrh wA, [xLod, #flags16_off]; tbnz wA, #4, ...
      ... mov wS, #stride; cmp xI, #3; umaddl xP, wI, wS, xBase; csel xB, xP, xBase, lo
      ldr wC, [xB, #cnt_off]   <-- site
      cmp wC, #1
      b.lt <not_nearest>       --> ldr xF, [xLod, #state_flags_off]; tbz xF, #38, ...
      ldr xE, [xB, #arr_off]
      cmp xE, xLod"""
    # Pre-filter: cmp xN, #3 is 0xF1000C1F | (rn << 5)
    pat = re.compile(rb'[\x1f\x3f\x5f\x7f\x9f\xbf\xdf\xff][\x0c-\x0f]\x00\xf1')
    hits: list[dict] = []
    for mt in pat.finditer(img, 16, text_end - 32):
        at = mt.start()
        if at % 4:
            continue
        c3 = _cmp64_imm(_word(img, at))
        if c3 is None or c3[1] != 3:
            continue
        # umaddl at at + 4: 0x9BA00000 mask 0xFFE08000
        w_um = _word(img, at + 4)
        if (w_um & 0xFFE08000) != 0x9BA00000:
            continue
        stride_reg = (w_um >> 16) & 31
        # csel xB, xP, xBase, lo at at + 8: 0x9A803000 mask 0xFFE0FC00
        w_cs = _word(img, at + 8)
        if (w_cs & 0xFFE0FC00) != 0x9A803000:
            continue
        bucket_reg = w_cs & 31
        # site at at + 12: ldr wC, [xB, #cnt_off]
        site = at + 12
        orig = _word(img, site)
        ld_cnt = _ldr32_imm(orig)
        if ld_cnt is None or ld_cnt[1] != bucket_reg or ld_cnt[2] == 0:
            continue
        cnt_reg, cnt_off = ld_cnt[0], ld_cnt[2]
        # cmp wC, #1 at at + 16
        if _cmp32_imm(_word(img, at + 16)) != (cnt_reg, 1):
            continue
        # b.lt <not_nearest> at at + 20
        w_blt = _word(img, at + 20)
        if (w_blt & 0xFF00001F) != 0x5400000B:
            continue
        not_nearest = _cond_target(w_blt, at + 20)
        # ldr xE, [xB, #arr_off] at at + 24; cmp xE, xLod at at + 28
        ld_el = _ldr64_imm(_word(img, at + 24))
        cmp_el = _cmp64_reg(_word(img, at + 28))
        if ld_el is None or ld_el[1] != bucket_reg or cmp_el is None:
            continue
        if cmp_el[0] == ld_el[0]:
            lod_reg = cmp_el[1]
        elif cmp_el[1] == ld_el[0]:
            lod_reg = cmp_el[0]
        else:
            continue
        if not (19 <= lod_reg <= 28):
            continue
        # Confirm mov w<stride_reg>, #stride and ldrh wA, [xLod, #flags16]; tbnz wA, #4 within [at - 28, at)
        stride_val = None
        flags16_off = None
        for p in range(max(0, at - 28), at, 4):
            mz = _movz32(_word(img, p))
            if mz is not None and mz[0] == stride_reg and mz[1] > 0:
                stride_val = mz[1]
            ldh = _ldrh_imm(_word(img, p))
            if ldh is not None and ldh[1] == lod_reg and p + 4 < at:
                tb = _tbz_tbnz(_word(img, p + 4), p + 4)
                if tb is not None and tb[0] and tb[1] == ldh[0] and tb[2] == 4:
                    flags16_off = ldh[2]
        if stride_val is None or flags16_off is None:
            continue
        # Confirm at <not_nearest>: ldr xF, [xLod, #sf_off]; tbz xF, #38, ...
        if not (0 <= not_nearest <= text_end - 8) or not_nearest % 4:
            continue
        ld_sf = _ldr64_imm(_word(img, not_nearest))
        tb_38 = _tbz_tbnz(_word(img, not_nearest + 4), not_nearest + 4)
        if (
            ld_sf is None or ld_sf[1] != lod_reg or ld_sf[2] != expected_sf_off
            or tb_38 is None or tb_38[0] or tb_38[1] != ld_sf[0] or tb_38[2] != 38
        ):
            continue
        fn_range = _fn_bounds(site, fdes, starts, text_end)
        hits.append({
            'site': site,
            'back': site + 4,
            'orig_word': orig,
            'regs': {'dst': cnt_reg, 'bucket': bucket_reg, 'lod': lod_reg},
            'bucket_count_off': cnt_off,
            'bucket_stride': stride_val,
            'flags16_off': flags16_off,
            'lod_state_flags_off': expected_sf_off,
            'fn': fn_range,
        })

    if len(hits) != 2:
        return None, None, (
            f'[RED] ClothSkipNearest bucket sites: expected 2 (main + child), found {len(hits)}'
            + (f' ({", ".join(f"{h["site"]:#x}" for h in hits)})' if hits else '')
        )
    in_main = [h for h in hits if lod_calc_fn[0] <= h['site'] < lod_calc_fn[1]]
    in_child = [h for h in hits if not (lod_calc_fn[0] <= h['site'] < lod_calc_fn[1])]
    if len(in_main) != 1 or len(in_child) != 1:
        return None, None, (
            f'[RED] ClothSkipNearest bucket sites: {len(in_main)} inside LODMgr::calc, {len(in_child)} outside (expected 1 + 1)'
        )
    c_main, c_child = in_main[0], in_child[0]
    if c_main['regs']['lod'] != expected_calc_lod_reg:
        return None, None, (
            f'[RED] ClothSkipNearest main list lod reg x{c_main["regs"]["lod"]} != LODMgr::calc lod reg x{expected_calc_lod_reg}'
        )
    if (
        c_main['bucket_count_off'] != c_child['bucket_count_off']
        or c_main['flags16_off'] != c_child['flags16_off']
        or c_main['bucket_stride'] != c_child['bucket_stride']
    ):
        return None, None, '[RED] ClothSkipNearest main and child list struct offsets disagree'
    return c_main, c_child, ''


def _find_shadow_sites(
    img: bytes,
    text_end: int,
    hide_off: int,
    flags16_off: int,
    view_state_off: int,
    area_off: int,
    fdes: list[tuple[int, int]],
    starts: list[int],
) -> tuple[list[dict] | None, list[dict] | None, tuple[int, int] | None, str]:
    """Locate the two LocalDepthShadowParam::IsHideShadowOnCalcSkip sites and follow each
    site's unconditional branch directly to its fade block to locate the two mViewState checks."""
    # Pre-filter: ldrb wRt, [xRn, #hide_off] -> 0x39400000 | (hide_off << 10) | (rn << 5) | rt
    hi2 = (0x39400000 | (hide_off << 10)) >> 16
    b1_choices = b''.join(re.escape(bytes([((hide_off & 0x3F) << 2) | r])) for r in range(4))
    pat = re.compile(rb'(?=[' + b1_choices + rb']' + re.escape(struct.pack('<H', hi2)) + rb')')
    pairs: list[tuple[dict, dict, tuple[int, int]]] = []

    for mt in pat.finditer(img, 16, text_end - 20):
        site = mt.start() - 1
        if site < 16 or site % 4:
            continue
        orig = _word(img, site)
        ld = _ldrb_imm(orig)
        if ld is None or ld[2] != hide_off:
            continue
        dst, param_reg, _ = ld
        if not (19 <= param_reg <= 28):
            continue
        # Preceded within [site - 16, site) by blr and cbnz x0
        has_cbnz = any((_word(img, p) & 0xFF00001F) == 0xB5000000 for p in range(site - 8, site, 4))
        has_blr = any((_word(img, p) & 0xFFFFFC1F) == 0xD63F0000 for p in range(site - 16, site - 4, 4))
        if not (has_cbnz and has_blr):
            continue
        # Followed at k in (site + 4, site + 8) by cmp w<dst>, #1 and b.ne
        cmp_at = None
        for k in (site + 4, site + 8):
            if k + 12 >= text_end:
                continue
            if k == site + 8:
                # Only allow a non-clobbering register move between ldrb and cmp
                mv = _mov_reg64(_word(img, site + 4))
                if mv is None or mv[0] == dst:
                    continue
            if _cmp32_imm(_word(img, k)) == (dst, 1) and (_word(img, k + 4) & 0xFF00001F) == 0x54000001:
                cmp_at = k
                break
        if cmp_at is None:
            continue
        # Within [cmp_at + 8, cmp_at + 16], find unconditional b <fade_block>
        fade_target = None
        for q in (cmp_at + 8, cmp_at + 12, cmp_at + 16):
            if q < text_end and _is_b(_word(img, q)):
                t = _b_target(_word(img, q), q)
                if 0 <= t < text_end - 32 and t % 4 == 0:
                    fade_target = t
                    break
        if fade_target is None:
            continue
        fn_range = _fn_bounds(site, fdes, starts, text_end)
        if not (fn_range[0] <= fade_target < fn_range[1]):
            continue
        # Follow fade_target directly to locate mViewState site inside [fade_target, fade_target + 0x80)
        far_hit = _match_shadow_fade_block(img, text_end, fade_target, flags16_off, view_state_off, area_off)
        if far_hit is None:
            continue
        hide_hit = {
            'site': site,
            'back': site + 4,
            'orig_word': orig,
            'regs': {'dst': dst, 'param': param_reg},
            'field_off': hide_off,
            'fade_target': fade_target,
        }
        pairs.append((hide_hit, far_hit, fn_range))

    if len(pairs) != 2:
        return None, None, None, (
            f'[RED] IsHideShadowOnCalcSkip (+{hide_off:#x}) shadow fade pairs: expected 2, found {len(pairs)}'
            + (f' ({", ".join(f"{h["site"]:#x}" for h, _, _ in pairs)})' if pairs else '')
        )
    if fdes:
        if pairs[0][2] != pairs[1][2]:
            return None, None, None, '[RED] IsHideShadowOnCalcSkip sites lie in different functions'
        shadow_fn = pairs[0][2]
    else:
        if abs(pairs[0][0]['site'] - pairs[1][0]['site']) > 0x4000:
            return None, None, None, '[RED] IsHideShadowOnCalcSkip sites lie in different functions'
        shadow_fn = (min(p[0]['site'] for p in pairs), max(p[0]['site'] for p in pairs) + 4)
    if pairs[0][1]['protect_callee'] != pairs[1][1]['protect_callee']:
        return None, None, None, '[RED] shadow fade paths call different protection helpers'
    pairs.sort(key=lambda x: x[0]['site'])
    return [p[0] for p in pairs], [p[1] for p in pairs], shadow_fn, ''


def _match_shadow_fade_block(
    img: bytes,
    text_end: int,
    fade_start: int,
    flags16_off: int,
    view_state_off: int,
    area_off: int,
) -> dict | None:
    """Inside [fade_start, fade_start + 0x80), verify:
      cmp wA, #8; b.eq ...
      mov x0, xLod; bl <protect_fn>; tbnz w0, #0, ...
      ...
      ldrh wB, [xLod, #flags16_off]; tbz wB, #4, ...
      ldrb wD, [xLod, #view_state_off]   <-- shadow_far site
      cmp wD, #1; b.ne ..."""
    end = min(text_end - 16, fade_start + 0x80)
    saw_cmp8 = False
    protect_callee = None
    lod_reg = None
    for p in range(fade_start, end, 4):
        w = _word(img, p)
        c8 = _cmp32_imm(w)
        if c8 is not None and c8[1] == 8 and (_word(img, p + 4) & 0xFF00001F) == 0x54000000:  # b.eq
            saw_cmp8 = True
            continue
        if saw_cmp8 and protect_callee is None:
            mv = _mov_reg64(w)
            if mv is not None and mv[0] == 0 and 19 <= mv[1] <= 28 and _is_bl(_word(img, p + 4)):
                tb0 = _tbz_tbnz(_word(img, p + 8), p + 8)
                if tb0 is not None and tb0[0] and tb0[1] == 0 and tb0[2] == 0:
                    lod_reg = mv[1]
                    protect_callee = _b_target(_word(img, p + 4), p + 4)
                    continue
        if protect_callee is not None and lod_reg is not None:
            ldh = _ldrh_imm(w)
            if ldh is not None and ldh[1] == lod_reg and ldh[2] == flags16_off:
                tb4 = _tbz_tbnz(_word(img, p + 4), p + 4)
                if tb4 is None or tb4[0] or tb4[1] != ldh[0] or tb4[2] != 4:
                    continue
                site = p + 8
                orig = _word(img, site)
                ld_vs = _ldrb_imm(orig)
                if ld_vs is None or ld_vs[1] != lod_reg or ld_vs[2] != view_state_off:
                    continue
                dst = ld_vs[0]
                if _cmp32_imm(_word(img, site + 4)) != (dst, 1):
                    continue
                if (_word(img, site + 8) & 0xFF00001F) != 0x54000001:  # b.ne
                    continue
                return {
                    'site': site,
                    'back': site + 4,
                    'orig_word': orig,
                    'regs': {'dst': dst, 'lod': lod_reg},
                    'view_state_off': view_state_off,
                    'area_off': area_off,
                    'flags16_off': flags16_off,
                    'protect_callee': protect_callee,
                }
    return None


def find_crowd_sites(
    img: bytes | bytearray, text_end: int, ro_off: int, data_off: int
) -> tuple[dict | None, str]:
    """Structurally locate all 7 Phive/Owl crowd throttler sites with zero hardcoded offsets.
    Returns (result_dict, summary_string) on unique 7/7 match, or (None, reason) failing closed."""
    bimg = bytes(img) if not isinstance(img, bytes) else img
    n = len(bimg)
    text_end = max(0, min(text_end, n)) & ~3
    data_off = max(0, min(data_off, n))
    ro_off = max(0, min(ro_off, data_off))

    calc_strs = _find_cstr_all(bimg, STR_CALC_INTERVAL, ro_off, data_off)
    cloth_strs = _find_cstr_all(bimg, STR_CLOTH_PRIORITY, ro_off, data_off)
    if not cloth_strs:
        cloth_strs = _find_cstr_all(bimg, STR_CLOTH_NEAREST, ro_off, data_off)
    hide_strs = _find_cstr_all(bimg, STR_HIDE_SHADOW, ro_off, data_off)

    if not calc_strs and not cloth_strs and not hide_strs:
        return None, 'no Phive/Owl crowd reflection strings'

    # Extract reflection offsets even on partial siblings so the failure reason is diagnostic.
    partial_notes: list[str] = []
    calc_off: int | None = None
    calc_getters: dict[int, int | None] = {}
    if len(calc_strs) == 1:
        refs = _find_adrp_add_refs(bimg, text_end, calc_strs[0])
        offs, getters = _extract_reflection_param(bimg, text_end, refs)
        if len(offs) == 1 and getters:
            calc_off = next(iter(offs))
            for g in sorted(getters):
                ginfo = _inspect_getter_field_offset(bimg, text_end, g)
                if ginfo is not None:
                    if ginfo[0] != calc_off:
                        return None, (
                            f'[RED] CalcIntervalOnCalcSkipForce reflection offset +{calc_off:#x} '
                            f'disagrees with getter {g:#x} (+{ginfo[0]:#x})'
                        )
                    calc_getters[g] = ginfo[1]
                else:
                    calc_getters[g] = None
            gstr = ', '.join(f'{g:#x}' for g in sorted(calc_getters))
            partial_notes.append(f'CalcIntervalOnCalcSkipForce (+{calc_off:#x}, getter {gstr})')
        else:
            return None, (
                f'[RED] CalcIntervalOnCalcSkipForce at {calc_strs[0]:#x}: '
                f'{len(offs)} field offsets, {len(getters)} getters (expected 1 offset, >=1 getter)'
            )
    elif len(calc_strs) > 1:
        return None, f'[RED] {len(calc_strs)} CalcIntervalOnCalcSkipForce strings in .rodata'

    cloth_prio_off: int | None = None
    if len(cloth_strs) == 1:
        refs = _find_adrp_add_refs(bimg, text_end, cloth_strs[0])
        offs, _ = _extract_reflection_param(bimg, text_end, refs)
        if len(offs) == 1:
            cloth_prio_off = next(iter(offs))
            partial_notes.append(f'ClothSkipNearestPriority (+{cloth_prio_off:#x})')
        elif offs:
            return None, f'[RED] ClothSkipNearestPriority at {cloth_strs[0]:#x}: {len(offs)} field offsets'
    elif len(cloth_strs) > 1:
        return None, f'[RED] {len(cloth_strs)} ClothSkipNearestPriority strings in .rodata'

    hide_off: int | None = None
    if len(hide_strs) == 1:
        refs = _find_adrp_add_refs(bimg, text_end, hide_strs[0])
        offs, _ = _extract_reflection_param(bimg, text_end, refs)
        if len(offs) == 1:
            hide_off = next(iter(offs))
            partial_notes.append(f'IsHideShadowOnCalcSkip (+{hide_off:#x})')
        else:
            return None, f'[RED] IsHideShadowOnCalcSkip at {hide_strs[0]:#x}: {len(offs)} field offsets (expected 1)'
    elif len(hide_strs) > 1:
        return None, f'[RED] {len(hide_strs)} IsHideShadowOnCalcSkip strings in .rodata'

    if calc_off is None or not calc_getters or cloth_prio_off is None or hide_off is None:
        missing = []
        if calc_off is None or not calc_getters:
            missing.append('CalcIntervalOnCalcSkipForce')
        if cloth_prio_off is None:
            missing.append('ClothSkipNearestPriority')
        if hide_off is None:
            missing.append('IsHideShadowOnCalcSkip')
        found_str = '; '.join(partial_notes) if partial_notes else 'none'
        return None, f'partial Phive/Owl reflection ({found_str}); missing {", ".join(missing)}'

    fdes = _fde_ranges(bimg, text_end)
    starts = [s for s, _ in fdes]

    # Site 1: LODMgr::calc CalcIntervalOnCalcSkipForce
    calc_hit, why = _find_calcskip_site(bimg, text_end, calc_getters, calc_off, fdes, starts)
    if calc_hit is None:
        return None, why
    lod_ctx = calc_hit.pop('lod_ctx')
    lod_calc_fn = calc_hit.pop('fn')
    calc_getter = calc_hit['getter']
    calc_flag_off = calc_hit.pop('flag_off')

    # Sites 2 & 3: ClothSkipNearest bucket count (main list + child list)
    cloth_main, cloth_child, why = _find_cloth_sites(
        bimg, text_end, lod_calc_fn, lod_ctx['state_flags_off'], lod_ctx['lod_reg'], fdes, starts
    )
    if cloth_main is None or cloth_child is None:
        return None, why
    cloth_main.pop('fn')
    lod_child_fn = cloth_child.pop('fn')

    # Sites 4, 5, 6, 7: LocalDepthShadowParam::IsHideShadowOnCalcSkip + mViewState fade checks
    shadow_hide, shadow_far, shadow_fn, why = _find_shadow_sites(
        bimg,
        text_end,
        hide_off,
        cloth_main['flags16_off'],
        lod_ctx['view_state_off'],
        lod_ctx['area_off'],
        fdes,
        starts,
    )
    if shadow_hide is None or shadow_far is None or shadow_fn is None:
        return None, why

    all_sites = (
        calc_hit['site'],
        cloth_main['site'],
        cloth_child['site'],
        shadow_hide[0]['site'],
        shadow_hide[1]['site'],
        shadow_far[0]['site'],
        shadow_far[1]['site'],
    )
    result = {
        'offsets': {
            'calc_interval_force': calc_off,
            'calc_interval_flag': calc_flag_off,
            'cloth_skip_priority': cloth_prio_off,
            'hide_shadow_on_calcskip': hide_off,
            'lod_state_flags': lod_ctx['state_flags_off'],
            'lod_area': lod_ctx['area_off'],
            'lod_view_state': lod_ctx['view_state_off'],
            'lod_flags16': cloth_main['flags16_off'],
            'cloth_bucket_count': cloth_main['bucket_count_off'],
            'cloth_bucket_stride': cloth_main['bucket_stride'],
        },
        'functions': {
            'calcskip_getter': calc_getter,
            'lod_mgr_calc': lod_calc_fn,
            'lod_mgr_calc_list': lod_child_fn,
            'shadow_update': shadow_fn,
        },
        'calcskip': calc_hit,
        'cloth_main': cloth_main,
        'cloth_child': cloth_child,
        'shadow_hide': shadow_hide,
        'shadow_far': shadow_far,
        'all_sites': all_sites,
    }
    summary = (
        f'Phive/Owl crowd (7/7 sites): calcskip {calc_hit["site"]:#x} (+{calc_off:#x}), '
        f'cloth {cloth_main["site"]:#x}/{cloth_child["site"]:#x} (+{cloth_main["bucket_count_off"]:#x}), '
        f'shadow_hide {shadow_hide[0]["site"]:#x}/{shadow_hide[1]["site"]:#x} (+{hide_off:#x}), '
        f'shadow_far {shadow_far[0]["site"]:#x}/{shadow_far[1]["site"]:#x} (+{lod_ctx["view_state_off"]:#x})'
    )
    return result, summary


# Alias matching ue_malloc.py / ue_fixed_rate.py / snowdrop_pools.py
find = find_crowd_sites


def emit_crowd_throttlers(
    ctx,
    found,
    env_name: str = 'DM_PHIVE_CROWD',
    state_off: int = 0x2C0,
    default_with_dist: int = 55,
    default_no_dist: int = 23,
) -> bool:
    """Emit all seven ARM64 Phive/Owl crowd, cloth, and shadow throttler stubs from a
    find_crowd_sites() result dict with zero hardcoded offsets.

    Returns True when emitted, or False if ctx.state is absent or found is incomplete."""
    if not getattr(ctx, 'state', 0) or not isinstance(found, dict):
        return False
    required = ('calcskip', 'cloth_main', 'cloth_child', 'shadow_hide', 'shadow_far')
    if not all(k in found for k in required):
        return False
    if len(found['shadow_hide']) != 2 or len(found['shadow_far']) != 2:
        return False
    if state_off % 4 != 0 or not (0 <= state_off < 0x4000):
        return False

    tools_dir = os.path.dirname(os.path.abspath(__file__))
    if tools_dir not in sys.path:
        sys.path.insert(0, tools_dir)
    from nso_asm import ADRP, B, LDP_POST, STP_PRE

    cs = found['calcskip']
    cs_site, cs_back, cs_orig = cs['site'], cs['back'], cs['orig_word']
    cs_dst, cs_zone, cs_dist = cs['regs']['dst'], cs['regs']['zone'], cs['regs'].get('dist')

    cloth_specs = (
        (
            found['cloth_main']['site'],
            found['cloth_main']['back'],
            found['cloth_main']['orig_word'],
            found['cloth_main']['regs']['dst'],
            found['cloth_main']['regs']['lod'],
            found['cloth_main']['lod_state_flags_off'],
            'LODMgr::calc ClothSkipNearest count (main list)',
        ),
        (
            found['cloth_child']['site'],
            found['cloth_child']['back'],
            found['cloth_child']['orig_word'],
            found['cloth_child']['regs']['dst'],
            found['cloth_child']['regs']['lod'],
            found['cloth_child']['lod_state_flags_off'],
            'LODMgr::calcLODList ClothSkipNearest count (child list)',
        ),
    )
    hide_specs = tuple(
        (
            h['site'],
            h['back'],
            h['orig_word'],
            h['regs']['dst'],
            f'LocalDepthShadowParam::IsHideShadowOnCalcSkip (path {i})',
        )
        for i, h in enumerate(found['shadow_hide'], 1)
    )
    far_specs = tuple(
        (
            f['site'],
            f['back'],
            f['orig_word'],
            f['regs']['dst'],
            f['regs']['lod'],
            f['area_off'],
            f'shadow-on-CalcSkip mViewState check (path {i})',
        )
        for i, f in enumerate(found['shadow_far'], 1)
    )

    # Assert every original instruction word before emitting or patching any site.
    ctx.site(cs_site, struct.pack('<I', cs_orig).hex())
    for site, _, orig, _, _, _, _ in cloth_specs:
        ctx.site(site, struct.pack('<I', orig).hex())
    for site, _, orig, _, _ in hide_specs:
        ctx.site(site, struct.pack('<I', orig).hex())
    for site, _, orig, _, _, _, _ in far_specs:
        ctx.site(site, struct.pack('<I', orig).hex())

    crowd_hi = 63 if cs_dist is not None else 31
    crowd_def = default_with_dist if cs_dist is not None else default_no_dist
    getattr(ctx, 'env', lambda *a: None)(env_name, state_off, crowd_def, 1, crowd_hi)
    ldr_crowd = 0xB9400210 | ((state_off // 4) << 10)
    ldr_crowd_w17 = 0xB9400211 | ((state_off // 4) << 10)

    # 1. Staggered CalcSkip interval (bit 0 = 30 Hz mid/far; bit 3 = 20 Hz mid/far;
    #    bit 5 = 30 Hz AreaNear > 10.0 m when cs_dist is available).
    start = ctx.here()
    ctx.emit(cs_orig)
    ctx.emit(STP_PRE(16, 17, 31, -16))
    ctx.emit(ADRP(16, ctx.here(), ctx.state))
    if cs_dist is not None:
        for w in (
            ldr_crowd_w17,
            0x34000251,
            0x52800530,
            0x0A100230,
            0x340001F0,
            0x7100081F | (cs_zone << 5),
            0x540000A3,
            0x52800070,
            0x37180131,
            0x36000151,
            0x14000006,
            0x34000100 | cs_zone,
            0x362800F1,
            0x52A85910,
            0x6B10001F | (cs_dist << 5),
            0x5400008D,
            0x52800050,
            0x6B10001F | (cs_dst << 5),
            0x1A80B200 | (cs_dst << 16) | cs_dst,
            LDP_POST(16, 17, 31, 16),
        ):
            ctx.emit(w)
        cs_why = (
            f'LODMgr::calc CalcIntervalOnCalcSkipForce: state +{state_off:#x} ({env_name}) '
            'bit 0 = 2 (30 Hz) / bit 3 = 3 (20 Hz) for mid/far (zone >= 2), '
            'bit 5 = 2 (30 Hz) for AreaNear (zone == 1) with dist > 10 m; 0 = as shipped'
        )
    else:
        for w in (
            ldr_crowd,
            0x34000170,
            0x52800131,
            0x0A110211,
            0x34000111,
            0x7100081F | (cs_zone << 5),
            0x540000C3,
            0x52800051,
            0x36180050,
            0x52800071,
            0x6B11001F | (cs_dst << 5),
            0x1A80B220 | (cs_dst << 16) | cs_dst,
            LDP_POST(16, 17, 31, 16),
        ):
            ctx.emit(w)
        cs_why = (
            f'LODMgr::calc CalcIntervalOnCalcSkipForce: state +{state_off:#x} ({env_name}) '
            'bit 0 = 2 (30 Hz) / bit 3 = 3 (20 Hz) for mid/far crowd (zone >= 2); 0 = as shipped'
        )
    ctx.emit(B(ctx.here(), cs_back))
    ctx.put(cs_site, [B(cs_site, start)], cs_why)

    # 2. Crowd Havok Cloth ClothSkipNearest cap (bit 1; Link / protected untouched).
    for site, back, orig, dst, lod_reg, sf_off, what in cloth_specs:
        start = ctx.here()
        ctx.emit(orig)
        ctx.emit(STP_PRE(16, 17, 31, -16))
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        for w in (
            ldr_crowd,
            0x36080170,
            0xF9400010 | ((sf_off // 8) << 10) | (lod_reg << 5),
            0xB7300130,
            0xB7280110,
            0x528051F1,
            0x0A110211,
            0x7102023F,
            0x54000081,
            0x52800031,
            0x7100041F | (dst << 5),
            0x1A80C220 | (dst << 16) | dst,
            LDP_POST(16, 17, 31, 16),
        ):
            ctx.emit(w)
        ctx.emit(B(ctx.here(), back))
        ctx.put(
            site,
            [B(site, start)],
            f'{what}: state +{state_off:#x} ({env_name}) bit 1 caps crowd nearest cloth slots to 1 (Link/protected untouched); 0 = as shipped',
        )

    # 3. LocalDepthShadowParam::IsHideShadowOnCalcSkip = 1 (bit 2).
    for site, back, orig, dst, what in hide_specs:
        start = ctx.here()
        ctx.emit(orig)
        ctx.emit(STP_PRE(16, 17, 31, -16))
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        for w in (
            ldr_crowd,
            0x36100050,
            0x52800020 | dst,
            LDP_POST(16, 17, 31, 16),
        ):
            ctx.emit(w)
        ctx.emit(B(ctx.here(), back))
        ctx.put(
            site,
            [B(site, start)],
            f'{what}: state +{state_off:#x} ({env_name}) bit 2 forces 1 to smoothly fade off-camera CalcSkipped shadows; 0 = as shipped',
        )

    # 4. Distant on-screen shadow fade on CalcSkip (bit 4; Near 5 and Mid0 4 kept).
    for site, back, orig, dst, lod_reg, area_off, what in far_specs:
        start = ctx.here()
        ctx.emit(orig)
        ctx.emit(STP_PRE(16, 17, 31, -16))
        ctx.emit(ADRP(16, ctx.here(), ctx.state))
        for w in (
            ldr_crowd,
            0x362000D0,
            0x39400011 | (area_off << 10) | (lod_reg << 5),
            0x34000091,
            0x71000E3F,
            0x54000048,
            0x52800020 | dst,
            LDP_POST(16, 17, 31, 16),
        ):
            ctx.emit(w)
        ctx.emit(B(ctx.here(), back))
        ctx.put(
            site,
            [B(site, start)],
            f'{what}: state +{state_off:#x} ({env_name}) bit 4 extends smooth CalcSkip shadow fade to distant on-screen areas (mArea <= 3); 0 = as shipped',
        )
    return True


def _extract_havok_strings(img: bytes, ro_off: int, data_off: int) -> dict[int, tuple[str, str]]:
    """O(N) extraction of null-terminated Havok __PRETTY_FUNCTION__, class, and RTTI strings in .rodata."""
    ro = img[ro_off:data_off]
    n = len(ro)
    out: dict[int, tuple[str, str]] = {}
    seen: set[int] = set()
    for mt in _HK_ANCHOR_RE.finditer(ro):
        pos = mt.start()
        s0 = ro.rfind(b'\0', max(0, pos - 160), pos)
        s0 = 0 if s0 < 0 else s0 + 1
        if s0 in seen:
            continue
        seen.add(s0)
        s1 = ro.find(b'\0', pos, min(n, s0 + 220))
        if s1 < 0 or s1 - s0 < 4:
            continue
        try:
            txt = ro[s0:s1].decode('ascii')
        except UnicodeDecodeError:
            continue
        if _HK_PRETTY_RE.match(txt):
            out[ro_off + s0] = ('pretty', txt)
        elif _HK_CLASS_RE.match(txt):
            out[ro_off + s0] = ('class', txt)
        elif _HK_RTTI_RE.match(txt):
            out[ro_off + s0] = ('rtti', txt)
    return out


def havok_kernel_names(
    img: bytes | bytearray, text_end: int, ro_off: int, data_off: int
) -> dict[int, str]:
    """Map embedded Havok __PRETTY_FUNCTION__, hkTypeBuilder/reflection class names, and Itanium RTTI
    strings (hcl*, hknp*, hkcd*, hka*, hkai*, hkp*, hkb*) to .text function starts ({fn_start: label})
    via adrp + add code xrefs, RTTI vtables, and Havok metadata pointer tables."""
    bimg = bytes(img) if not isinstance(img, bytes) else img
    n = len(bimg)
    text_end = max(0, min(text_end, n)) & ~3
    data_off = max(0, min(data_off, n))
    ro_off = max(0, min(ro_off, data_off))

    hk_strs = _extract_havok_strings(bimg, ro_off, data_off)
    if not hk_strs:
        return {}

    fdes = _fde_ranges(bimg, text_end)
    starts = [s for s, _ in fdes]

    def fn_start(addr: int) -> int:
        if fdes:
            i = bisect.bisect_right(starts, addr) - 1
            if i >= 0 and addr < fdes[i][1]:
                return fdes[i][0]
        return addr

    # Priority buckets: 0 = __PRETTY_FUNCTION__, 1 = direct adrp+add class xref, 2 = RTTI vtable, 3 = metadata struct
    best: dict[int, tuple[int, str]] = {}

    def record(fs: int, prio: int, label: str) -> None:
        cur = best.get(fs)
        if cur is None or prio < cur[0]:
            best[fs] = (prio, label)

    # 1. Code xrefs (adrp + add) in [0, text_end) targeting Havok strings.
    hk_pages = {off & ~0xFFF for off in hk_strs}
    for mt in _ADRP_HI_RE.finditer(bimg, 0, text_end):
        if mt.start() % 4 != 3:
            continue
        pc = mt.start() - 3
        ap = _adrp(_word(bimg, pc), pc)
        if ap is None or ap[1] not in hk_pages:
            continue
        rd, page = ap
        lim = min(text_end, pc + 48)
        for q in range(pc + 4, lim, 4):
            u = _word(bimg, q)
            add = _add_imm64(u)
            if add is not None and add[1] == rd:
                tgt = page + add[2]
                hit = hk_strs.get(tgt)
                if hit is not None:
                    kind, txt = hit
                    record(fn_start(q), 0 if kind == 'pretty' else 1, txt)
                break
            # Stop tracking if rd is clobbered by another instruction.
            if (u & 31) == rd and (u & 0x1C000000) != 0x14000000 and (u & 0x3B000000) != 0x39000000:
                break

    # 2. Relocated and in-place data pointers in [ro_off, len(img)) -> RTTI vtables and Havok metadata tables.
    rel = _relocated(bimg)
    str_ptrs: dict[int, tuple[str, str]] = {}
    if rel:
        for o, v in rel.items():
            if v in hk_strs and ro_off <= o <= n - 8:
                str_ptrs[o] = hk_strs[v]
    else:
        # Synthetic or non-relocated image: scan 8-byte aligned slots in [ro_off, n)
        for o in range((ro_off + 7) & ~7, n - 7, 8):
            v = struct.unpack_from('<Q', bimg, o)[0]
            if v in hk_strs:
                str_ptrs[o] = hk_strs[v]

    def ptr_val(off: int) -> int:
        if off in rel:
            return rel[off]
        if 0 <= off <= n - 8:
            return struct.unpack_from('<Q', bimg, off)[0]
        return 0

    def is_code_ptr(v: int) -> bool:
        return 0 < v < text_end and v % 4 == 0

    # 2a. Itanium RTTI: typeinfo at (str_ptr - 8) referenced by vtable[vt - 8] with offset-to-top 0 at vt - 16.
    ti_map = {o - 8: val for o, val in str_ptrs.items() if o - 8 >= ro_off}
    if ti_map:
        vt_sources = rel.items() if rel else (
            (o, struct.unpack_from('<Q', bimg, o)[0]) for o in range((ro_off + 7) & ~7, n - 7, 8)
        )
        for o, v in vt_sources:
            if v not in ti_map or o < ro_off + 8 or o + 16 > n:
                continue
            ott = struct.unpack_from('<q', bimg, o - 8)[0]
            if ott != 0:
                continue
            vt = o + 8
            _, cls_name = ti_map[v]
            for slot in range(64):
                so = vt + slot * 8
                if so > n - 8:
                    break
                fp = ptr_val(so)
                if not is_code_ptr(fp):
                    break
                record(fn_start(fp), 2, f'{cls_name}::vslot_{slot}')

    # 2b. Havok reflection / hkTypeInfo / hkClass structs: class string pointer with nearby code or vtable pointers.
    for o, (kind, txt) in str_ptrs.items():
        if kind != 'class':
            continue
        for d in range(-0x18, 0x48, 8):
            if d == 0:
                continue
            a = o + d
            if not (ro_off <= a <= n - 8):
                continue
            v = ptr_val(a)
            if is_code_ptr(v):
                record(fn_start(v), 3, f'{txt}+meta({d:+#x})')
            elif ro_off <= v <= n - 16 and v % 8 == 0:
                p0, p1 = ptr_val(v), ptr_val(v + 8)
                if is_code_ptr(p0) and is_code_ptr(p1):
                    for slot in range(32):
                        so = v + slot * 8
                        if so > n - 8:
                            break
                        fp = ptr_val(so)
                        if not is_code_ptr(fp):
                            break
                        record(fn_start(fp), 2, f'{txt}::vslot_{slot}')

    return {fs: lbl for fs, (_, lbl) in sorted(best.items())}


if __name__ == '__main__':
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import nso
    for path in sys.argv[1:]:
        try:
            m = nso.read(path)
        except nso.Error as e:
            print(f'{path}\t-\t{e}')
            continue
        img_bytes = bytes(m.image)
        res, why = find_crowd_sites(img_bytes, m.text_end, m.segments[1][0], m.segments[2][0])
        hk = havok_kernel_names(img_bytes, m.text_end, m.segments[1][0], m.segments[2][0])
        print(f'{path}\t{m.build_id[:16].hex()}\t{why}\thavok_fns={len(hk)}')
