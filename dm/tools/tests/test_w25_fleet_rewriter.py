"""Wave 25C verification for dm/tools/x18_rename.py, dm/tools/x18_rename_find.py, and dm/tools/patch_nso.py.

Covers every fleet-generalized rule with positive, negative (soundness refusal), Z3 SMT,
and Unicorn 2.1.4 live ARM64 execution tests:
  1. x18_rename.py pure-destination bitfield reads() fix (lsr/asr/lsl/ubfx/sbfx/uxtb/uxth/sxtw).
  2. x18_rename.py exact monotone ra_slots stack-slot tracking (spilled non-RA x30/w30 reuse,
     PAC/AUT preservation, non-stack reg-offset loads, and sound refusals on RA slot overlap/leak).
  3. x18_rename.py resolve_adr_switches() ubfx bitfield guards and multi-predecessor guarded
     b.hi/b.ls dispatch merges (plus negative tests for unguarded/bypassed merges).
  4. x18_rename.py NOTHROW_IMPORTS C99/C11 stdlib/math expansion (keeping abort/qsort/operator new out).
  5. x18_rename.py header-anchored multi-entry intra-function loop regions in find_loop_regions()
     (bottom-tested loops & cold-tail re-entry; external module refs and adr refs still strictly refused).
  6. patch_nso.py automatic spin-wait detector:
     - ARMv8.3-RCPC ldapr/ldaprb/ldaprh spin-waits (SPIN_STOP mask fix + Z3 bijection proof),
     - ARMv8.1 LSE failed-CAS spin-lock loops (mov wzr/#imm/reg + cas* + cbnz/cmp+b.ne),
     - LL/SC single-bit test-and-set spin-locks (ld(a)xr + orr #(1<<b) + st(l)xr + cbnz + tbnz #b),
     - end-to-end patch_nso.py emission + Unicorn 2.1.4 execution of multi-entry loops and new rules.
  7. x18_rename_find.py --summary and --fleet CLI reporting.
"""
import ast
import importlib
import json
import os
from pathlib import Path
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

from capstone import Cs, CS_ARCH_ARM64, CS_MODE_ARM
from capstone.arm64 import ARM64_OP_IMM, ARM64_OP_MEM, ARM64_OP_REG

TOOLS = Path(__file__).resolve().parents[1]
TESTS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(TESTS))

import x18_rename as xr  # noqa: E402
import x18_rename_find as xrf  # noqa: E402
from nso_asm import ADDI, ADRP, B, BL, LDP, LDP_POST, LDRX, MOVX, NOP, STP, STP_PRE, STRX, SUBI  # noqa: E402
from test_w15_multimod_x18_and_crowd import _build_synthetic_nso  # noqa: E402

try:
    z3 = importlib.import_module('z3')
except ImportError:
    z3 = None

try:
    uc = importlib.import_module('unicorn')
    arm = importlib.import_module('unicorn.arm64_const')
except ImportError:
    uc = arm = None

MD = xr.disassembler()
RET = xr.RET


# ---- Minimal AArch64 instruction encoders for synthetic test cases ----
def adr(rd, frm, to):
    d = to - frm
    return 0x10000000 | rd | ((d & 3) << 29) | (((d >> 2) & 0x7FFFF) << 5)


def b_cond(cond, frm, to):
    return 0x54000000 | ((((to - frm) // 4) & 0x7FFFF) << 5) | cond


def cbz_w(rt, frm, to):
    return 0x34000000 | ((((to - frm) // 4) & 0x7FFFF) << 5) | rt


def cbnz_w(rt, frm, to):
    return 0x35000000 | ((((to - frm) // 4) & 0x7FFFF) << 5) | rt


def tbnz_w(rt, bit, frm, to):
    return 0x37000000 | ((bit & 31) << 19) | ((((to - frm) // 4) & 0x3FFF) << 5) | rt


def cmp_w_imm(rn, imm12):
    return 0x7100001F | ((imm12 & 0xFFF) << 10) | (rn << 5)


def cmp_w_reg(rn, rm):
    return 0x6B00001F | (rm << 16) | (rn << 5)


def cmp_x_reg(rn, rm):
    return 0xEB00001F | (rm << 16) | (rn << 5)


def add_w_imm(rd, rn, imm12):
    return 0x11000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def sub_w_imm(rd, rn, imm12):
    return 0x51000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def add_x_reg(rd, rn, rm):
    return 0x8B000000 | (rm << 16) | (rn << 5) | rd


def add_x_lsl2(rd, rn, rm):
    return 0x8B000800 | (rm << 16) | (rn << 5) | rd


def mov_w_reg(rd, rm):
    return 0x2A0003E0 | (rm << 16) | rd


def movz_w(rd, imm16):
    return 0x52800000 | ((imm16 & 0xFFFF) << 5) | rd


def ldr_w_sp(rt, off):
    assert off % 4 == 0
    return 0xB94003E0 | ((off // 4) << 10) | rt


def str_w_sp(rt, off):
    assert off % 4 == 0
    return 0xB90003E0 | ((off // 4) << 10) | rt


def ldrb_reg(rt, rn, rm):
    return 0x38606800 | (rm << 16) | (rn << 5) | rt


def ubfx_w(rd, rn, lsb, width):
    return 0x53000000 | ((lsb & 31) << 16) | (((lsb + width - 1) & 31) << 10) | (rn << 5) | rd


def br_reg(rn):
    return 0xD61F0000 | (rn << 5)


def img_of(words, at=0x200, table=None, tab_at=0x1000, size=0x2000):
    img = bytearray(size)
    struct.pack_into(f'<{len(words)}I', img, at, *words)
    if table is not None:
        img[tab_at:tab_at + len(table)] = table
    return img


# ---- Extract patch_nso.py spin-wait functions (matching test_spin_waits.py contract) ----
_PATCH_TREE = ast.parse((TOOLS / 'patch_nso.py').read_text(encoding='utf-8'))
_SPIN_FUNCS = {'spin_ins', 'spin_norm', 'spin_rw', 'spin_kind', 'spin_rmw', 'spin_lock', 'spin_store', 'spin_quick', 'spin_region', 'spin_region1'}
_SPIN_CONSTS = {'SPIN_PATHS', 'SPIN_STEPS', 'SPIN_STORES', 'SPIN_LSE', 'SPIN_BAD', 'SPIN_STOP'}
_SPIN_BODY = [
    n for n in _PATCH_TREE.body
    if (isinstance(n, ast.FunctionDef) and n.name in _SPIN_FUNCS)
    or (isinstance(n, ast.ClassDef) and n.name == 'SpinNo')
    or (isinstance(n, ast.Assign) and any(
        (isinstance(t, ast.Tuple) and any(getattr(e, 'id', None) in _SPIN_CONSTS for e in t.elts))
        or getattr(t, 'id', None) in _SPIN_CONSTS
        for t in n.targets
    ))
]
_SPIN_CODE = compile(ast.Module(body=_SPIN_BODY, type_ignores=[]), str(TOOLS / 'patch_nso.py'), 'exec')


def _spin_region(words, T, bes):
    md = Cs(CS_ARCH_ARM64, CS_MODE_ARM)
    md.detail = True
    scope = {
        're': re, 'struct': struct,
        'ARM64_OP_IMM': ARM64_OP_IMM, 'ARM64_OP_MEM': ARM64_OP_MEM, 'ARM64_OP_REG': ARM64_OP_REG,
        'IMG': struct.pack(f'<{len(words)}I', *words) + bytes(64),
        'md': md, 'spin_dec': {}, 'DATA_BLOCKS': [], 'spin_touched': set(),
    }
    exec(_SPIN_CODE, scope)
    return scope['spin_region'](T, bes), scope


# ---- 1. x18_rename.py: Bitfield reads(), exact ra_slots, switches, nothrow, multi-entry loops ----
class X18RenameGeneralizationTests(unittest.TestCase):
    def test_bitfield_reads_fix_positive_and_negative(self):
        # lsr x30, x8, #3 (0xD343FD1E), asr w30, w2, #1 (0x13017C5E), ubfx w30, w8, #4, #2 (0x5304151E)
        # overwrite x30 without reading it; bfi x30, x8, #4, #8 (0xB37C1D1E) and lsr x30, x30, #3 (0xD343FFDE) DO read x30.
        ins_lsr = next(MD.disasm(struct.pack('<I', 0xD343FD1E), 0x100))
        ins_asr = next(MD.disasm(struct.pack('<I', 0x13017C5E), 0x100))
        ins_ubfx = next(MD.disasm(struct.pack('<I', 0x5304151E), 0x100))
        ins_self = next(MD.disasm(struct.pack('<I', 0xD343FFDE), 0x100))
        ins_bfi = next(MD.disasm(struct.pack('<I', 0xB37C1D1E), 0x100))
        self.assertEqual(xr.reads(ins_lsr), {8})
        self.assertEqual(xr.reads(ins_asr), {2})
        self.assertEqual(xr.reads(ins_ubfx), {8})
        self.assertEqual(xr.reads(ins_self), {30})
        self.assertIn(30, xr.reads(ins_bfi))

        # Positive: save LR, overwrite x30 via lsr/ubfx while ra=True, use x30, restore LR, ret -> accepted
        w_ok = [
            STP_PRE(29, 30, 31, -0x20),
            0xD343FD1E,          # lsr x30, x8, #3 (clobbers x30 without reading RA)
            add_x_reg(18, 18, 30),
            0x5304151E,          # ubfx w30, w8, #4, #2
            add_x_reg(0, 18, 30),
            LDP_POST(29, 30, 31, 0x20),
            RET,
        ]
        p = xr.plan(img_of(w_ok, 0x200), 0x200, 0x200 + 4 * len(w_ok), md=MD)
        self.assertEqual(p['R'], 19)

        # Negative (soundness): lsr x30, x30, #3 reads RA -> refused
        w_bad1 = [STP_PRE(29, 30, 31, -0x20), 0xD343FFDE, add_x_reg(18, 18, 30), LDP_POST(29, 30, 31, 0x20), RET]
        with self.assertRaisesRegex(xr.Refuse, 'reads its return address'):
            xr.plan(img_of(w_bad1, 0x200), 0x200, 0x200 + 4 * len(w_bad1), md=MD)

        # Negative (soundness): bfi x30, x8, #4, #8 reads RA (read-modify-write!) -> refused
        w_bad2 = [STP_PRE(29, 30, 31, -0x20), 0xB37C1D1E, add_x_reg(18, 18, 30), LDP_POST(29, 30, 31, 0x20), RET]
        with self.assertRaisesRegex(xr.Refuse, 'reads its return address'):
            xr.plan(img_of(w_bad2, 0x200), 0x200, 0x200 + 4 * len(w_bad2), md=MD)

    def test_ra_slots_exact_tracking_positive_and_negative(self):
        at = 0x200
        # Positive: LR saved at [sp, #0x28] (stp x29, x30, [sp, #0x20]); w30 reused as GPR, spilled to [sp, #0x10],
        # call sets ra=True, reload w30 from [sp, #0x10] (disjoint from RA slot!), add to x18 -> ACCEPTED!
        w_ok = [
            SUBI(31, 31, 0x30),           # 0x200
            STP(29, 30, 31, 0x20),        # 0x204: RA stored at entry_sp - 0x08
            movz_w(30, 42),               # 0x208: w30 = 42 (ra=False)
            str_w_sp(30, 0x10),           # 0x20c: spill non-RA GPR at entry_sp - 0x20
            BL(at + 0x10, 0x800),         # 0x210: sets ra=True
            ldr_w_sp(30, 0x10),           # 0x214: reload non-RA GPR (disjoint from RA slot -> ra=False!)
            add_x_reg(18, 18, 30),        # 0x218: reads x30 safely
            LDP(29, 30, 31, 0x20),        # 0x21c: reload RA (overlaps RA slot -> ra=True)
            ADDI(31, 31, 0x30),           # 0x220
            RET,                          # 0x224
        ]
        p = xr.plan(img_of(w_ok, at), at, at + 4 * len(w_ok), md=MD, fn_starts=frozenset({at, 0x800}))
        self.assertEqual(p['R'], 19)

        # Negative 1: reload w30 from the ACTUAL RA slot [sp, #0x28] (overlapping [entry_sp - 8, entry_sp)) and read it -> REFUSED!
        w_overlap = list(w_ok)
        w_overlap[5] = ldr_w_sp(30, 0x28)
        with self.assertRaisesRegex(xr.Refuse, 'reads its return address'):
            xr.plan(img_of(w_overlap, at), at, at + 4 * len(w_overlap), md=MD, fn_starts=frozenset({at, 0x800}))

        # Negative 2: store RA to non-stack [x0] -> poisons ra_slots with 'any' -> load x30 from [x1] + read -> REFUSED!
        w_leak = [
            STP_PRE(29, 30, 31, -0x20),
            STRX(30, 0, 0),               # str x30, [x0] (non-stack store of RA!)
            movz_w(30, 1),                # ra=False
            LDRX(30, 1, 0),               # ldr x30, [x1] (might alias [x0]!)
            add_x_reg(18, 18, 30),        # reads potential RA -> MUST REFUSE!
            LDP_POST(29, 30, 31, 0x20),
            RET,
        ]
        with self.assertRaisesRegex(xr.Refuse, 'reads its return address'):
            xr.plan(img_of(w_leak, at), at, at + 4 * len(w_leak), md=MD)

        # Negative 3: backward loop where ldr x30, [sp, #0x10] is visited BEFORE str x30, [sp, #0x10] (with ra=True) -> fixed-point MUST REFUSE!
        w_back = [
            SUBI(31, 31, 0x30),           # 0x200
            STP(29, 30, 31, 0x20),        # 0x204: RA at -0x08
            movz_w(30, 1),                # 0x208: ra=False
            # loop at 0x20c:
            LDRX(30, 31, 0x10 // 8),      # 0x20c: first visit sees ra_slots={-8..-0}, second visit MUST see -0x20!
            add_x_reg(18, 18, 30),        # 0x210: reads x30!
            BL(at + 0x14, 0x800),         # 0x214: sets ra=True
            STRX(30, 31, 0x10 // 8),      # 0x218: stores RA into [sp, #0x10]!
            cbnz_w(0, at + 0x1c, at + 0x0c),  # 0x21c: loop back to 0x20c
            LDP(29, 30, 31, 0x20),        # 0x220
            ADDI(31, 31, 0x30),           # 0x224
            RET,                          # 0x228
        ]
        with self.assertRaisesRegex(xr.Refuse, 'reads its return address'):
            xr.plan(img_of(w_back, at), at, at + 4 * len(w_back), md=MD, fn_starts=frozenset({at, 0x800}))

    def test_adr_switches_ubfx_and_guarded_merge(self):
        at = 0x200
        tab_at = 0x1000
        table = bytes([0, 2, 4, 6])

        # 1. Positive: ubfx w9, w0, #1, #2 guarantees 0 <= w9 < 4
        w_ubfx = [
            ubfx_w(9, 0, 1, 2),                       # 0x200
            ADRP(10, at + 4, tab_at),                 # 0x204
            ADDI(10, 10, tab_at & 0xFFF),             # 0x208
            adr(11, at + 12, at + 24),                # 0x20c -> 0x218
            ldrb_reg(12, 10, 9),                      # 0x210
            add_x_lsl2(11, 11, 12),                   # 0x214
            br_reg(11),                               # 0x218? Wait: at+24 is 0x218; put adr target at 0x21c!
        ]
        w_ubfx[3] = adr(11, at + 12, at + 28)         # 0x21c
        w_ubfx += [
            ADDI(18, 18, 1), RET,                     # 0x21c: case 0 (off 0)
            ADDI(18, 18, 2), RET,                     # 0x224: case 1 (off 2)
            ADDI(18, 18, 3), RET,                     # 0x22c: case 2 (off 4)
            ADDI(18, 18, 4), RET,                     # 0x234: case 3 (off 6)
        ]
        img = img_of(w_ubfx, at, table, tab_at)
        p = xr.plan(img, at, at + 4 * len(w_ubfx), md=MD)
        self.assertEqual(p['br_in'], 1)

        # 2. Positive: multi-predecessor guarded merge (path A: cmp w11, #3; b.ls dispatch; path B: cmp w11, #3; b.hi default -> fallthrough to dispatch)
        w_merge = [
            cbz_w(1, at + 0x00, at + 0x10),           # 0x200: if w1==0 goto path B
            cmp_w_imm(11, 3),                         # 0x204: path A guard
            b_cond(9, at + 0x08, at + 0x18),          # 0x208: b.ls 0x218 (dispatch!)
            RET,                                      # 0x20c
            # path B (0x210):
            cmp_w_imm(11, 3),                         # 0x210
            b_cond(8, at + 0x14, at + 0x50),          # 0x214: b.hi default (0x250)
            # dispatch (0x218):
            ADRP(14, at + 0x18, tab_at),              # 0x218
            ADDI(14, 14, tab_at & 0xFFF),             # 0x21c
            adr(12, at + 0x20, at + 0x30),            # 0x220 -> 0x230
            ldrb_reg(13, 14, 11),                     # 0x224
            add_x_lsl2(12, 12, 13),                   # 0x228
            br_reg(12),                               # 0x22c
            # cases (0x230..0x24c):
            ADDI(18, 18, 1), RET,                     # 0x230
            ADDI(18, 18, 2), RET,                     # 0x238
            ADDI(18, 18, 3), RET,                     # 0x240
            ADDI(18, 18, 4), RET,                     # 0x248
            # default (0x250):
            ADDI(18, 18, 9), RET,                     # 0x250
        ]
        img2 = img_of(w_merge, at, table, tab_at)
        p2 = xr.plan(img2, at, at + 4 * len(w_merge), md=MD)
        self.assertEqual(p2['br_in'], 1)

        # 3. Negative (soundness): unguarded b into dispatch (replacing b.ls with unconditional b) -> MUST REFUSE!
        w_ungrd = list(w_merge)
        w_ungrd[2] = B(at + 0x08, at + 0x18)
        img3 = img_of(w_ungrd, at, table, tab_at)
        insl3 = list(MD.disasm(bytes(img3[at:at + 4 * len(w_ungrd)]), at))
        self.assertEqual(xr.resolve_adr_switches(img3, insl3, at, at + 4 * len(w_ungrd)), {})

        # 4. Negative (soundness): guarded b.ls lands AFTER adr (at ldrb 0x224) -> MUST REFUSE!
        w_late = list(w_merge)
        w_late[2] = b_cond(9, at + 0x08, at + 0x24)
        img4 = img_of(w_late, at, table, tab_at)
        insl4 = list(MD.disasm(bytes(img4[at:at + 4 * len(w_late)]), at))
        self.assertEqual(xr.resolve_adr_switches(img4, insl4, at, at + 4 * len(w_late)), {})

    def test_nothrow_imports_soundness(self):
        for sym in ('malloc', 'calloc', 'realloc', 'free', 'sincosf', 'hypotf', 'bzero', 'snprintf'):
            self.assertIn(sym, xr.NOTHROW_IMPORTS)
        for bad in ('abort', 'qsort', 'bsearch', '_Znwm', '_Znam', '__cxa_throw'):
            self.assertNotIn(bad, xr.NOTHROW_IMPORTS)

    def test_multi_entry_loop_regions_positive_and_negative(self):
        at = 0x200
        # Function refused as whole-fn (reads stack arg [sp, #0x20]), contains a genuinely multi-entry
        # loop [0x214, 0x240) with a bl separating the pre-loop branch so 1-insn pre-header absorption
        # cannot absorb it, PLUS a post-loop cold tail jumping back into (lo, hi)!
        w = [
            STP_PRE(29, 30, 31, -0x20),               # 0x200
            LDRX(4, 31, 0x20 // 8),                   # 0x204: stack arg -> refuses whole-fn
            cbnz_w(1, at + 0x08, at + 0x38),          # 0x208 -> jumps into MIDDLE of loop at 0x238!
            BL(at + 0x0c, 0x800),                     # 0x20c: barrier preventing pre-header absorption
            NOP,                                      # 0x210
            # 0x214: loop header [0x214, 0x240)
            add_x_reg(18, 18, 4),                     # 0x214 (site 1)
        ]
        for k in range(8):
            w.append(ADDI(18, 18, k + 1))             # 0x218..0x234 (sites 2..9)
        w += [
            0x71000400,                               # 0x238: subs w0, w0, #1 (mid-entry target!)
            b_cond(0xA, at + 0x3c, at + 0x14),        # 0x23c: b.ge 0x214 (back-edge to header)
            cbnz_w(2, at + 0x40, at + 0x4c),          # 0x240: cold path branch
            MOVX(0, 18),                              # 0x244
            LDP_POST(29, 30, 31, 0x20),               # 0x248
            RET,                                      # 0x24c? Wait: 0x24c is RET, put cold tail at 0x250
        ]
        # Fix cold path target to 0x250
        w[-4] = cbnz_w(2, at + 0x40, at + 0x50)
        w += [
            BL(at + 0x50, 0x800),                     # 0x250: cold call after loop
            B(at + 0x54, at + 0x38),                  # 0x254: cold tail jumps back into (lo, hi) at 0x238!
        ]
        img = img_of(w, at)
        end = at + 4 * len(w)
        # Whole-fn must be refused (stack arg)
        with self.assertRaisesRegex(xr.Refuse, 'at or above its entry sp'):
            xr.plan(img, at, end, md=MD)
        # plan_loops() MUST rescue the header-anchored loop [0x214, 0x240) despite BOTH external intra-fn entries to 0x238!
        lps = xr.plan_loops(img, at, end, md=MD, min_sites=8)
        self.assertEqual(len(lps), 1)
        self.assertEqual((lps[0]['start'], lps[0]['end']), (at + 0x14, at + 0x40))
        self.assertEqual(lps[0]['sites'], 9)

        # Negative 1 (soundness): external module inbound_refs strictly inside (0x214, 0x240) -> STILL REFUSED!
        lps_ext = xr.plan_loops(img, at, end, md=MD, inbound_refs=[(0x900, at + 0x20)], min_sites=8)
        self.assertEqual(lps_ext, [])

        # Negative 2 (soundness): intra-function adr targeting strictly inside (0x214, 0x240) -> STILL REFUSED!
        w_adr = list(w)
        w_adr[4] = adr(5, at + 0x10, at + 0x20)
        lps_adr = xr.plan_loops(img_of(w_adr, at), at, end, md=MD, min_sites=8)
        self.assertEqual(lps_adr, [])


# ---- 2. patch_nso.py automatic spin-wait detector tests ----
class SpinWaitGeneralizationTests(unittest.TestCase):
    @unittest.skipIf(z3 is None, 'optional SMT dependency: z3-solver')
    def test_z3_ldapr_mask_exact_bijection_and_lse_disjoint(self):
        """Prove over all 2^32 instruction words that (w & 0x3FFFFC00) == 0x38BFC000 matches
        exact ARMv8.3-RCPC ldapr/ldaprb/ldaprh and is disjoint from all LSE atomic instructions."""
        assert z3 is not None
        w = z3.BitVec('w', 32)
        # ARM ARM C6.2.154/155/156: size[31:30], 111000[29:24], 101[23:21], 11111[20:16], 1100[15:12], 00[11:10], Rn[9:5], Rt[4:0]
        spec_ldapr = z3.And(
            z3.Extract(29, 24, w) == z3.BitVecVal(0b111000, 6),
            z3.Extract(23, 21, w) == z3.BitVecVal(0b101, 3),
            z3.Extract(20, 16, w) == z3.BitVecVal(0b11111, 5),
            z3.Extract(15, 12, w) == z3.BitVecVal(0b1100, 4),
            z3.Extract(11, 10, w) == z3.BitVecVal(0b00, 2),
        )
        impl_ldapr = (w & z3.BitVecVal(0x3FFFFC00, 32)) == z3.BitVecVal(0x38BFC000, 32)
        s = z3.Solver()
        s.add(spec_ldapr != impl_ldapr)
        self.assertEqual(s.check(), z3.unsat, 'LDAPR mask must be exact bijection')

        # All LSE atomics (LDADD/LDCLR/LDEOR/LDSET/LDSMAX/LDSMIN/LDUMAX/LDUMIN have o3=0 -> bit 15 == 0;
        # SWP has o3=1, opc=000 -> bits [15:12] == 1000) have bits [15:12] != 1100!
        lse_atomic = z3.And(
            z3.Extract(29, 24, w) == z3.BitVecVal(0b111000, 6),
            z3.Extract(21, 21, w) == z3.BitVecVal(1, 1),
            z3.Extract(11, 10, w) == z3.BitVecVal(0b00, 2),
            z3.Or(
                z3.Extract(15, 15, w) == z3.BitVecVal(0, 1),          # LDADD..LDUMIN / STADD..STUMIN
                z3.Extract(15, 12, w) == z3.BitVecVal(0b1000, 4),     # SWP*
            ),
        )
        s2 = z3.Solver()
        s2.add(lse_atomic, impl_ldapr)
        self.assertEqual(s2.check(), z3.unsat, 'LDAPR exclusion must NEVER match any LSE atomic')

    def test_ldapr_yield_dmb_spin_wait_positive_and_lse_negative(self):
        # Exact Ocarina of Time spin-wait at main+0x167eccc:
        #   0x00: add x9, x0, #0x50
        #   0x04: dmb ishst
        #   0x08: yield
        #   0x0c: ldapr x9, [x9]
        #   0x10: dmb ishld
        #   0x14: tbnz w9, #0, 0x00
        oot_spin = [0x91014009, 0xD5033ABF, 0xD503203F, 0xF8BFC129, 0xD50339BF, 0x3707FF69, RET]
        g, _ = _spin_region(oot_spin, 0, [0x14])
        self.assertIsNotNone(g)
        self.assertEqual(g['valid'], {0x14})

        # ldaprb & ldaprh spin-waits
        for ld_w in (0x38BFC009, 0x78BFC009, 0xB8BFC009):  # ldaprb/ldaprh/ldapr w9, [x0]
            g2, _ = _spin_region([ld_w, 0xD503203F, cbnz_w(9, 8, 0), RET], 0, [8])
            self.assertIsNotNone(g2, f'failed for {ld_w:#x}')

        # Negative (soundness): LSE ldaddal / swpal MUST STILL be rejected!
        for lse_w in (0xF8E00022, 0xB8200022, 0xF8E08022, 0xB8208022):
            g_bad, sc = _spin_region([lse_w, cbnz_w(2, 4, 0), RET], 0, [4])
            self.assertIsNone(g_bad, f'LSE atomic {lse_w:#x} must not be treated as spin-wait')
            self.assertFalse(sc['spin_quick'](0, 4))

    def test_failed_cas_spin_lock_positive_and_negative(self):
        # Positive 1: Exact OOT CAS spin-lock at main+0x16d6648:
        #   0x00: mov w9, wzr; 0x04: dmb ishst; 0x08: yield; 0x0c: add x10, x8, #8
        #   0x10: casal w9, w25, [x10]; 0x14: cmp w9, #0; 0x18: b.ne 0x00
        oot_cas = [0x2A1F03E9, 0xD5033ABF, 0xD503203F, 0x9100210A, 0x08E9FD59, 0x7100013F, b_cond(1, 0x18, 0x00), RET]
        g1, _ = _spin_region(oot_cas, 0, [0x18])
        self.assertIsNotNone(g1)
        self.assertEqual(g1['valid'], {0x10})
        self.assertEqual(g1['nodes'][0x10]['kind'], 'cas')

        # Positive 2: mov w9, wzr; casal w9, w10, [x0]; cbnz w9, 0x00
        cas_cbnz = [0x2A1F03E9, 0x08E9FC0A, cbnz_w(9, 8, 0), RET]
        g2, _ = _spin_region(cas_cbnz, 0, [8])
        self.assertIsNotNone(g2)
        self.assertEqual(g2['nodes'][4]['kind'], 'cas')

        # Positive 3: mov w9, #1; casa w9, w10, [x0]; cmp w9, #1; b.ne 0x00
        cas_imm1 = [movz_w(9, 1), 0x08E97C0A, cmp_w_imm(9, 1), b_cond(1, 12, 0), RET]
        g3, _ = _spin_region(cas_imm1, 0, [12])
        self.assertIsNotNone(g3)
        self.assertEqual(g3['nodes'][4]['kind'], 'cas')

        # Positive 4: loop-invariant expected register x11: mov x9, x11; casl x9, x10, [x0]; cmp x9, x11; b.ne 0x00
        cas_reg = [MOVX(9, 11), 0xC8A9FC0A, cmp_x_reg(9, 11), b_cond(1, 12, 0), RET]
        g4, _ = _spin_region(cas_reg, 0, [12])
        self.assertIsNotNone(g4)

        # Negative 1 (soundness): expected mismatch (mov w9, #1 vs cmp w9, #0) -> CAS could write on old==1 != 0 -> REFUSED!
        bad_mismatch = [movz_w(9, 1), 0x08E9FC0A, cmp_w_imm(9, 0), b_cond(1, 12, 0), RET]
        self.assertIsNone(_spin_region(bad_mismatch, 0, [12])[0])

        # Negative 2 (soundness): uninitialized rS (cas at T without mov w9, wzr) -> REFUSED!
        bad_uninit = [0x08E9FC0A, cbnz_w(9, 4, 0), RET]
        self.assertIsNone(_spin_region(bad_uninit, 0, [4])[0])

        # Negative 3 (soundness): loops on SUCCESS (b.eq instead of b.ne) -> REFUSED!
        bad_beq = [0x2A1F03E9, 0x08E9FC0A, cmp_w_imm(9, 0), b_cond(0, 12, 0), RET]
        self.assertIsNone(_spin_region(bad_beq, 0, [12])[0])

        # Negative 4 (soundness): loop-carried index (hash-table probe: add x0, x0, #8 before b.ne) -> REFUSED!
        bad_probe = [0x2A1F03E9, 0x08E9FC0A, cbz_w(9, 8, 20), ADDI(0, 0, 8), B(16, 0), RET]
        self.assertIsNone(_spin_region(bad_probe, 0, [16])[0])

    def test_llsc_bit_test_and_set_spin_lock_positive_and_negative(self):
        # Positive: Exact SMBW/Pokemon Scarlet 64-bit bit-0 spin-lock:
        #   0x00: dmb ishst; 0x04: yield; 0x08: ldaxr x0, [x8]; 0x0c: orr x9, x0, #1
        #   0x10: stxr w10, x9, [x8]; 0x14: cbnz w10, 0x08; 0x18: tbnz w0, #0, 0x00
        bts = [0xD5033ABF, 0xD503203F, 0xC85FFD00, 0xB2400009, 0xC80A7D09, cbnz_w(10, 0x14, 0x08), tbnz_w(0, 0, 0x18, 0x00), RET]
        g, _ = _spin_region(bts, 0, [0x14, 0x18])
        self.assertIsNotNone(g)
        self.assertEqual(g['valid'], {8})
        self.assertEqual(g['nodes'][8]['kind'], 'bts')

        # Negative 1 (soundness): multi-bit orr mask (#3 = 0b11, immr=0, imms=1 -> 0xB2400409) -> stxr could modify bit 1 -> REFUSED!
        bad_mask = list(bts)
        bad_mask[3] = 0xB2400409  # orr x9, x0, #3
        self.assertIsNone(_spin_region(bad_mask, 0, [0x14, 0x18])[0])

        # Negative 2 (soundness): tbnz tests bit #1 instead of bit #0 -> REFUSED!
        bad_bit = list(bts)
        bad_bit[6] = tbnz_w(0, 1, 0x18, 0x00)
        self.assertIsNone(_spin_region(bad_bit, 0, [0x14, 0x18])[0])

        # Negative 3 (soundness): stxr status reg clobbers x0 -> REFUSED!
        bad_clobber = list(bts)
        bad_clobber[4] = 0xC8007D09  # stxr w0, x9, [x8]
        bad_clobber[5] = cbnz_w(0, 0x14, 0x08)
        self.assertIsNone(_spin_region(bad_clobber, 0, [0x14, 0x18])[0])


# ---- 3. End-to-end patch_nso.py + Unicorn 2.1.4 + x18_rename_find.py CLI tests ----
class EndToEndAndUnicornW25Tests(unittest.TestCase):
    def _run_patch_nso(self, nso_bytes: bytes, mod_name: str = 'main'):
        tmp_base = TOOLS.parents[2]
        with tempfile.TemporaryDirectory(dir=str(tmp_base) if os.name == 'nt' else None) as tmp:
            tpath = Path(tmp)
            tools = tpath / 'dm/tools'
            prof = tpath / 'dm/games/TESTW25'
            tools.mkdir(parents=True)
            prof.mkdir(parents=True)
            for f in TOOLS.iterdir():
                if f.is_file():
                    shutil.copy2(f, tools / f.name)
            (prof / 'game.tsv').write_text('', encoding='utf-8')
            (prof / 'patches.py').write_text('BINDING = []\n', encoding='utf-8')
            src = tpath / f'{mod_name}.nso'
            src.write_bytes(nso_bytes)
            out = tpath / 'out'
            out.mkdir()
            env = {k: v for k, v in os.environ.items() if k != 'DM_X18_AUTO'}
            env.update({'DM_GAME': 'TESTW25', 'DM_GAMES_DIR': '', 'DM_REWRITE_J': '1'})
            r = subprocess.run(
                [sys.executable, '-B', str(tools / 'patch_nso.py'), str(src), str(out), mod_name],
                env=env, capture_output=True, text=True, check=True,
            )
            fx = dict(
                line[2:].split('\t')
                for line in (out / f'{mod_name}.fixups.tsv').read_text(encoding='utf-8').splitlines()
                if line.startswith('# ')
            )
            sites = (out / f'{mod_name}.sites.tsv').read_text(encoding='utf-8')
            gates = (out / f'{mod_name}.gates.tsv').read_text(encoding='utf-8')
            patched = (out / f'{mod_name}.patched.bin').read_bytes()
            return r.stdout, fx, sites, gates, patched

    def test_end_to_end_new_spins_and_multi_entry_x18_loop_unicorn(self):
        """Build a synthetic NSO containing:
        - f_loop (0x100): stack-arg function with bottom-tested multi-entry x18 loop (9 sites),
        - f_ra   (0x300): whole-fn with ra_slots spilled w30 + lsr x30 (9 loop x18 sites),
        - f_sp1  (0x500): ldapr + yield + dmb spin-wait,
        - f_sp2  (0x600): failed-CAS casal spin-lock,
        - f_sp3  (0x700): LL/SC bit-0 test-and-set spin-lock.
        Verify patch_nso.py catches ALL 3 spin-waits and BOTH x18 functions/loops with 0 [RED],
        then run Unicorn 2.1.4 comparing DM_X18_RENAME=1 vs 0 on f_loop (0, 1, 2..7 iters) & f_ra!
        """
        bid = '25252525252525252525252525252525'

        # f_loop at 0x100: genuinely multi-entry bottom-tested loop [0x110, 0x13c) entered via b 0x134 across an intervening nop!
        f_loop = [
            STP_PRE(29, 30, 31, -0x20),               # 0x100
            LDRX(4, 31, 0x20 // 8),                   # 0x104: stack arg -> refuses whole-fn
            B(0x108, 0x134),                          # 0x108 -> jumps to 0x134 (mid-loop entry, NOT adjacent to lo!)
            NOP,                                      # 0x10c: separates b from lo=0x110
            add_x_reg(18, 18, 4),                     # 0x110: loop header (site 1)
        ]
        for k in range(8):
            f_loop.append(ADDI(18, 18, k + 1))        # 0x114..0x130 (sites 2..9)
        f_loop += [
            0x71000400,                               # 0x134: subs w0, w0, #1 (mid-entry target!)
            b_cond(0xA, 0x138, 0x110),                # 0x138: b.ge 0x110 (back-edge!)
            MOVX(0, 18),                              # 0x13c
            LDP_POST(29, 30, 31, 0x20),               # 0x140
            RET,                                      # 0x144
        ]

        # f_ra at 0x300: whole-fn with lsr x30 + spilled w30 GPR + 8-site x18 loop
        f_ra = [
            SUBI(31, 31, 0x30),                       # 0x300
            STP(29, 30, 31, 0x20),                    # 0x304: save RA at [sp, #0x28]
            0xD343FD1E,                               # 0x308: lsr x30, x8, #3 (must NOT trip reads-RA!)
            str_w_sp(30, 0x10),                       # 0x30c: spill non-RA w30
            # loop 0x310:
            ldr_w_sp(30, 0x10),                       # 0x310: reload non-RA w30
            add_x_reg(18, 18, 30),                    # 0x314 (site 1)
        ]
        for k in range(7):
            f_ra.append(ADDI(18, 18, k + 2))          # 0x318..0x330 (sites 2..8)
        f_ra += [
            sub_w_imm(0, 0, 1),                       # 0x334
            cbnz_w(0, 0x338, 0x310),                  # 0x338
            MOVX(0, 18),                              # 0x33c
            LDP(29, 30, 31, 0x20),                    # 0x340
            ADDI(31, 31, 0x30),                       # 0x344
            RET,                                      # 0x348
        ]

        # Three new spin-wait idioms at 0x500, 0x600, 0x700
        f_sp1 = [0x91014009, 0xD5033ABF, 0xD503203F, 0xF8BFC129, 0xD50339BF, 0x3707FF69, RET]
        f_sp2 = [0x2A1F03E9, 0xD5033ABF, 0xD503203F, 0x9100210A, 0x08E9FD59, 0x7100013F, b_cond(1, 0x618, 0x600), RET]
        f_sp3 = [0xD5033ABF, 0xD503203F, 0xC85FFD00, 0xB2400009, 0xC80A7D09, cbnz_w(10, 0x714, 0x708), tbnz_w(0, 0, 0x718, 0x700), RET]

        nso_bytes = _build_synthetic_nso({0x100: f_loop, 0x300: f_ra, 0x500: f_sp1, 0x600: f_sp2, 0x700: f_sp3}, bid)
        stdout, fx, sites, gates, patched = self._run_patch_nso(nso_bytes, 'main')

        self.assertNotIn('[RED]', stdout)
        self.assertIn('1 whole functions (9 sites), 1 loop regions (9 sites)', stdout)
        # All 3 new spin-wait heads must appear in sites.tsv and gates.tsv
        self.assertIn('0x500\tS\t0x514', sites)
        self.assertIn('0x600\tS\t0x618', sites)
        self.assertIn('0x700\tS\t0x718', sites)
        spin_gate_lines = [ln for ln in gates.splitlines() if '\tspin\t' in ln]
        self.assertEqual(len(spin_gate_lines), 3, gates)

        # Also test x18_rename_find.py --summary and --fleet on the same synthetic NSO
        with tempfile.TemporaryDirectory() as td:
            p_nso = Path(td) / 'main.nso'
            p_nso.write_bytes(nso_bytes)
            r_sum = subprocess.run(
                [sys.executable, str(TOOLS / 'x18_rename_find.py'), str(p_nso), '--min-loop-sites', '8', '--summary'],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('plan_ok=1', r_sum.stdout)
            self.assertIn('loop_rescued=1 fns / 1 regions', r_sum.stdout)

            j_out = Path(td) / 'fleet.json'
            r_fl = subprocess.run(
                [sys.executable, str(TOOLS / 'x18_rename_find.py'), str(td), '--fleet', '--min-loop-sites', '8', '-j', '1', '--json', str(j_out)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('fleet: 1 unique modules', r_fl.stdout)
            jdata = json.loads(j_out.read_text(encoding='utf-8'))
            self.assertEqual(jdata['totals']['plan_ok'], 1)
            self.assertEqual(jdata['totals']['loop_rescued_fns'], 1)

        if uc is None or arm is None:
            self.skipTest('optional ARM64 execution dependency: unicorn')
        assert uc is not None and arm is not None

        kp = int(fx['KEY_PAGE_OFF'], 16)
        sw = int(fx['SWITCH_STATE_OFF'], 16)
        tsd_page = 0x50000000
        stack = 0x40100000
        x_regs = tuple(getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(29)) + (arm.UC_ARM64_REG_FP, arm.UC_ARM64_REG_LR)
        rng = random.Random(20262503)

        # Verify f_loop (0 iterations, 1 iteration, and 2..8 iterations) and f_ra bit-exact for DM_X18_RENAME=1 vs 0!
        for fn_entry, iter_choices in ((0x100, [0, 1, 2, 3, 5, 7]), (0x300, [1, 2, 4, 6])):
            for iters in iter_choices:
                for _ in range(10):
                    init_k18 = rng.getrandbits(64)
                    stack_arg = rng.getrandbits(64)
                    init_x8 = rng.getrandbits(64)
                    init_x16 = rng.getrandbits(64)
                    init_x17 = rng.getrandbits(64)

                    def run_one(sw_val, fn_entry=fn_entry, iters=iters, init_k18=init_k18,
                                stack_arg=stack_arg, init_x8=init_x8, init_x16=init_x16, init_x17=init_x17):
                        assert uc is not None and arm is not None
                        mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                        img_sz = max((len(patched) + 0xFFFF) & ~0xFFFF, 0x40000)
                        mu.mem_map(0, img_sz)
                        mu.mem_map(tsd_page, 0x10000)
                        mu.mem_map(stack, 0x10000)
                        mu.mem_write(0, patched)
                        kb = struct.pack('<4Q', 0x100, 0x108, 0x110, 0x118)
                        mu.mem_write(kp, kb)
                        mu.mem_write(tsd_page + 0x100, struct.pack('<Q', init_k18))
                        mu.mem_write(sw + xr.STATE_WORD, struct.pack('<I', sw_val))
                        mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, tsd_page)
                        init_sp = stack + 0x8000
                        mu.mem_write(init_sp, struct.pack('<Q', stack_arg))
                        mu.reg_write(arm.UC_ARM64_REG_SP, init_sp)
                        for r in range(19, 30):
                            mu.reg_write(x_regs[r], 0xCAFE000000000000 | r)
                        mu.reg_write(x_regs[0], iters)
                        mu.reg_write(x_regs[8], init_x8)
                        mu.reg_write(x_regs[16], init_x16)
                        mu.reg_write(x_regs[17], init_x17)
                        mu.reg_write(x_regs[18], 0xDEAD181818181818)
                        ret_addr = 0x3FF0
                        mu.reg_write(arm.UC_ARM64_REG_LR, ret_addr)
                        mu.emu_start(fn_entry, ret_addr, count=20000)
                        self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_PC), ret_addr)
                        self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_SP), init_sp)
                        k18_out = struct.unpack('<Q', mu.mem_read(tsd_page + 0x100, 8))[0]
                        callee = tuple(mu.reg_read(x_regs[r]) for r in range(19, 30))
                        # For f_loop (loop region), x16/x17 must ALSO be preserved bit-exact!
                        ip_regs = (mu.reg_read(x_regs[16]), mu.reg_read(x_regs[17])) if fn_entry == 0x100 else ()
                        return mu.reg_read(x_regs[0]), k18_out, callee, ip_regs

                    self.assertEqual(run_one(1), run_one(0), f'fn {fn_entry:#x} iters={iters}: DM_X18_RENAME=1 != 0')


if __name__ == '__main__':
    unittest.main()
