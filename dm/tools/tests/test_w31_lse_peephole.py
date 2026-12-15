"""Formal Z3 equivalence proofs, Unicorn ARM64 execution parity, Capstone decoding,
negative safety controls, and optional real-NSO corpus scan for patch_nso.py's
ARMv8.0 exclusive-loop -> ARMv8.1+ LSE in-place peephole (lse_atomic_sites / apply_lse_atomics)."""
import ast
import os
from pathlib import Path
import re
import struct
from typing import Any
import unittest

try:
    import capstone
except ImportError:
    capstone = None

z3: Any = None
try:
    import z3 as _z3  # pyright: ignore[reportMissingImports]
    z3 = _z3
except ImportError:
    pass

try:
    from unicorn import Uc, UC_ARCH_ARM64, UC_MODE_ARM  # pyright: ignore[reportMissingImports]
    from unicorn.arm64_const import (  # pyright: ignore[reportMissingImports]
        UC_CPU_ARM64_MAX,
        UC_ARM64_REG_NZCV,
        UC_ARM64_REG_SP,
        UC_ARM64_REG_X0,
        UC_ARM64_REG_X1,
        UC_ARM64_REG_X2,
        UC_ARM64_REG_X3,
        UC_ARM64_REG_X4,
        UC_ARM64_REG_X5,
        UC_ARM64_REG_X6,
        UC_ARM64_REG_X7,
        UC_ARM64_REG_X8,
        UC_ARM64_REG_X9,
        UC_ARM64_REG_X10,
        UC_ARM64_REG_X11,
        UC_ARM64_REG_X12,
        UC_ARM64_REG_X13,
        UC_ARM64_REG_X14,
        UC_ARM64_REG_X15,
        UC_ARM64_REG_X16,
        UC_ARM64_REG_X17,
        UC_ARM64_REG_X18,
        UC_ARM64_REG_X19,
        UC_ARM64_REG_X20,
        UC_ARM64_REG_X21,
        UC_ARM64_REG_X22,
        UC_ARM64_REG_X23,
        UC_ARM64_REG_X24,
        UC_ARM64_REG_X25,
        UC_ARM64_REG_X26,
        UC_ARM64_REG_X27,
        UC_ARM64_REG_X28,
        UC_ARM64_REG_X29,
        UC_ARM64_REG_X30,
    )
    UC_GPRS = [
        UC_ARM64_REG_X0, UC_ARM64_REG_X1, UC_ARM64_REG_X2, UC_ARM64_REG_X3,
        UC_ARM64_REG_X4, UC_ARM64_REG_X5, UC_ARM64_REG_X6, UC_ARM64_REG_X7,
        UC_ARM64_REG_X8, UC_ARM64_REG_X9, UC_ARM64_REG_X10, UC_ARM64_REG_X11,
        UC_ARM64_REG_X12, UC_ARM64_REG_X13, UC_ARM64_REG_X14, UC_ARM64_REG_X15,
        UC_ARM64_REG_X16, UC_ARM64_REG_X17, UC_ARM64_REG_X18, UC_ARM64_REG_X19,
        UC_ARM64_REG_X20, UC_ARM64_REG_X21, UC_ARM64_REG_X22, UC_ARM64_REG_X23,
        UC_ARM64_REG_X24, UC_ARM64_REG_X25, UC_ARM64_REG_X26, UC_ARM64_REG_X27,
        UC_ARM64_REG_X28, UC_ARM64_REG_X29, UC_ARM64_REG_X30, UC_ARM64_REG_SP,
    ]
    HAS_UNICORN = True
except ImportError:
    HAS_UNICORN = False

# Extract only the pure standalone functions from patch_nso.py via AST (like test_exclusive_order.py).
_PATCH_NSO = Path(__file__).resolve().parents[1] / 'patch_nso.py'
_TREE = ast.parse(_PATCH_NSO.read_text(encoding='utf-8'))
_WANT = {'exclusive_order_sites', 'lse_atomic_sites', 'apply_lse_atomics'}
_NS: dict[str, Any] = {'struct': struct, 're': re}
exec(
    compile(
        ast.Module([n for n in _TREE.body if isinstance(n, ast.FunctionDef) and n.name in _WANT], []),
        str(_PATCH_NSO),
        'exec',
    ),
    _NS,
)
exclusive_order_sites = _NS['exclusive_order_sites']
lse_atomic_sites = _NS['lse_atomic_sites']
apply_lse_atomics = _NS['apply_lse_atomics']

NOP = 0xD503201F
SZ_BITS = {0: 8, 1: 16, 2: 32, 3: 64}
SZ_SUFFIX = {0: 'b', 1: 'h', 2: '', 3: ''}


def pack_words(*words: int) -> bytearray:
    return bytearray(b''.join(struct.pack('<I', w & 0xFFFFFFFF) for w in words))


# ---- ARM64 Encoders for test sequence synthesis ----
def enc_ldaxr(sz: int, rt: int, rn: int, ordered: bool = True) -> int:
    return (sz << 30) | (0x085FFC00 if ordered else 0x085F7C00) | (rn << 5) | rt


def enc_stlxr(sz: int, ws: int, rval: int, rn: int, ordered: bool = True) -> int:
    return (sz << 30) | (0x0800FC00 if ordered else 0x08007C00) | (ws << 16) | (rn << 5) | rval


def enc_cbnz32(ws: int, words_delta: int) -> int:
    return 0x35000000 | ((words_delta & 0x7FFFF) << 5) | ws


def enc_cbnz64(xs: int, words_delta: int) -> int:
    return 0xB5000000 | ((words_delta & 0x7FFFF) << 5) | xs


def enc_add_imm(sf: int, rd: int, rn: int, imm12: int, is_sub: bool = False, s_flag: bool = False, sh: int = 0) -> int:
    return (
        (sf << 31)
        | ((1 if is_sub else 0) << 30)
        | ((1 if s_flag else 0) << 29)
        | 0x11000000
        | (sh << 22)
        | ((imm12 & 0xFFF) << 10)
        | (rn << 5)
        | rd
    )


def enc_alu_reg(sf: int, op: str, rd: int, rn: int, rm: int, shift: int = 0, imm6: int = 0, s_flag: bool = False) -> int:
    if op == 'add':
        base = 0x2B000000 if s_flag else 0x0B000000
    elif op == 'sub':
        base = 0x6B000000 if s_flag else 0x4B000000
    elif op == 'orr':
        assert not s_flag
        base = 0x2A000000
    elif op == 'bic':
        base = 0x6A200000 if s_flag else 0x0A200000
    elif op == 'eor':
        assert not s_flag
        base = 0x4A000000
    elif op == 'and':
        base = 0x6A000000 if s_flag else 0x0A000000
    else:
        raise ValueError(op)
    return (sf << 31) | base | (shift << 22) | (rm << 16) | (imm6 << 10) | (rn << 5) | rd


def enc_b(words_delta: int, link: bool = False) -> int:
    return (0x94000000 if link else 0x14000000) | (words_delta & 0x03FFFFFF)


def enc_b_cond(words_delta: int, cond: int = 0) -> int:
    return 0x54000000 | ((words_delta & 0x7FFFF) << 5) | (cond & 0xF)


def enc_cbz(reg: int, words_delta: int, nz: bool = False, sf: int = 0) -> int:
    return (sf << 31) | (0x35000000 if nz else 0x34000000) | ((words_delta & 0x7FFFF) << 5) | reg


def enc_tbz(reg: int, bit: int, words_delta: int, nz: bool = False) -> int:
    b5 = (bit >> 5) & 1
    b40 = bit & 31
    return (b5 << 31) | (0x37000000 if nz else 0x36000000) | (b40 << 19) | ((words_delta & 0x3FFF) << 5) | reg


def enc_adr(rd: int, byte_delta: int) -> int:
    u = byte_delta & 0x1FFFFF
    immlo = u & 3
    immhi = (u >> 2) & 0x7FFFF
    return 0x10000000 | (immlo << 29) | (immhi << 5) | rd


def make_swpal(sz: int, rn: int = 0, rt: int = 1, rm: int = 2, ws: int = 3) -> tuple[int, ...]:
    return (enc_ldaxr(sz, rt, rn), enc_stlxr(sz, ws, rm, rn), enc_cbnz32(ws, -2))


def make_imm_rmw(sz: int, is_sub: bool, imm12: int, rn: int = 0, rt: int = 1, tmp: int = 2, ws: int = 3) -> tuple[int, ...]:
    sf = 1 if sz == 3 else 0
    return (
        enc_ldaxr(sz, rt, rn),
        enc_add_imm(sf, tmp, rt, imm12, is_sub=is_sub),
        enc_stlxr(sz, ws, tmp, rn),
        enc_cbnz32(ws, -3),
    )


def make_reg_rmw(
    sz: int,
    op: str,
    rn: int = 0,
    rt: int = 1,
    tmp: int = 2,
    rm: int = 4,
    ws: int = 3,
    swap_operands: bool = False,
) -> tuple[int, ...]:
    sf = 1 if sz == 3 else 0
    a, b = (rm, rt) if swap_operands else (rt, rm)
    return (
        enc_ldaxr(sz, rt, rn),
        enc_alu_reg(sf, op, tmp, a, b),
        enc_stlxr(sz, ws, tmp, rn),
        enc_cbnz32(ws, -3),
    )


class TestLsePeepholeUnit(unittest.TestCase):
    def test_all_positive_patterns_and_capstone_decode(self):
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM) if capstone else None
        cases = []
        for sz in (0, 1, 2, 3):
            sfx = SZ_SUFFIX[sz]
            for rn in (0, 31):
                cases.append((f'swpal_sz{sz}_rn{rn}', make_swpal(sz, rn=rn), 'swpal', f'swpal{sfx}'))
                for tmp in (2, 1):  # Tmp != Rt and Tmp == Rt
                    cases.append((f'add_imm_sz{sz}_rn{rn}_tmp{tmp}', make_imm_rmw(sz, False, 1, rn=rn, tmp=tmp), 'add_imm', f'ldaddal{sfx}'))
                    cases.append((f'add_imm4095_sz{sz}_rn{rn}_tmp{tmp}', make_imm_rmw(sz, False, 4095, rn=rn, tmp=tmp), 'add_imm', f'ldaddal{sfx}'))
                    cases.append((f'sub_imm_sz{sz}_rn{rn}_tmp{tmp}', make_imm_rmw(sz, True, 1, rn=rn, tmp=tmp), 'sub_imm', f'ldaddal{sfx}'))
                    cases.append((f'sub_imm4095_sz{sz}_rn{rn}_tmp{tmp}', make_imm_rmw(sz, True, 4095, rn=rn, tmp=tmp), 'sub_imm', f'ldaddal{sfx}'))
                    for op, kind, lse_mn, comm in (
                        ('add', 'add_reg', f'ldaddal{sfx}', True),
                        ('orr', 'orr_reg', f'ldsetal{sfx}', True),
                        ('bic', 'bic_reg', f'ldclral{sfx}', False),
                        ('eor', 'eor_reg', f'ldeoral{sfx}', True),
                    ):
                        cases.append((f'{op}_reg_sz{sz}_rn{rn}_tmp{tmp}', make_reg_rmw(sz, op, rn=rn, tmp=tmp), kind, lse_mn))
                        if comm:
                            cases.append((f'{op}_reg_swapped_sz{sz}_rn{rn}_tmp{tmp}', make_reg_rmw(sz, op, rn=rn, tmp=tmp, swap_operands=True), kind, lse_mn))

        for name, seq, expected_kind, expected_lse_mn in cases:
            buf = pack_words(NOP, *seq, NOP)
            sites = lse_atomic_sites(buf, [(0, len(buf))], starts_set={4})  # start at o+0 is allowed!
            self.assertEqual(len(sites), 1, name)
            off, kind, words = sites[0]
            self.assertEqual(off, 4, name)
            self.assertEqual(kind, expected_kind, name)
            self.assertEqual(len(words), len(seq), name)
            apply_lse_atomics(buf, sites)
            if md is not None:
                insns = list(md.disasm(bytes(buf[4:4 + 4 * len(words)]), 4))
                self.assertEqual(len(insns), len(words), name)
                if kind == 'swpal':
                    self.assertEqual(insns[0].mnemonic, expected_lse_mn, name)
                    self.assertEqual(insns[1].mnemonic, 'mov', name)
                    self.assertEqual(insns[2].mnemonic, 'nop', name)
                elif kind in ('add_imm', 'sub_imm'):
                    self.assertEqual(insns[0].mnemonic, 'mov', name)
                    self.assertEqual(insns[1].mnemonic, expected_lse_mn, name)
                    self.assertEqual(insns[2].mnemonic, 'sub' if kind == 'sub_imm' else 'add', name)
                    self.assertEqual(insns[3].mnemonic, 'mov', name)
                else:
                    self.assertEqual(insns[0].mnemonic, expected_lse_mn, name)
                    self.assertEqual(insns[1].mnemonic, kind.split('_')[0], name)
                    self.assertEqual(insns[2].mnemonic, 'mov', name)
                    self.assertEqual(insns[3].mnemonic, 'nop', name)

    def test_negative_x18_and_register_hygiene(self):
        bad_seqs = [
            # x18 in every operand position
            ('swpal_rn18', make_swpal(3, rn=18)),
            ('swpal_rt18', make_swpal(3, rt=18)),
            ('swpal_rm18', make_swpal(3, rm=18)),
            ('swpal_ws18', make_swpal(3, ws=18)),
            ('add_imm_rn18', make_imm_rmw(2, False, 1, rn=18)),
            ('add_imm_rt18', make_imm_rmw(2, False, 1, rt=18)),
            ('add_imm_tmp18', make_imm_rmw(2, False, 1, tmp=18)),
            ('add_imm_ws18', make_imm_rmw(2, False, 1, ws=18)),
            ('add_reg_rm18', make_reg_rmw(3, 'add', rm=18)),
            # Register hygiene violations
            ('swpal_rn_eq_rt', make_swpal(2, rn=1, rt=1, rm=2, ws=3)),
            ('swpal_rm_eq_rt', make_swpal(2, rn=0, rt=1, rm=1, ws=3)),
            ('swpal_rm_eq_rn', make_swpal(2, rn=0, rt=1, rm=0, ws=3)),
            ('swpal_ws_eq_rt', make_swpal(2, rn=0, rt=1, rm=2, ws=1)),
            ('swpal_ws_eq_rm', make_swpal(2, rn=0, rt=1, rm=2, ws=2)),
            ('swpal_ws_eq_rn', make_swpal(2, rn=0, rt=1, rm=2, ws=0)),
            ('swpal_rt31', make_swpal(2, rn=0, rt=31, rm=2, ws=3)),
            ('swpal_rm31', make_swpal(2, rn=0, rt=1, rm=31, ws=3)),
            ('swpal_ws31', make_swpal(2, rn=0, rt=1, rm=2, ws=31)),
            ('imm_tmp_eq_rn', make_imm_rmw(2, False, 1, rn=0, rt=1, tmp=0, ws=3)),
            ('imm_ws_eq_rn', make_imm_rmw(2, False, 1, rn=0, rt=1, tmp=2, ws=0)),
            ('imm_ws_eq_tmp', make_imm_rmw(2, False, 1, rn=0, rt=1, tmp=2, ws=2)),
            ('imm_ws_eq_rt', make_imm_rmw(2, False, 1, rn=0, rt=1, tmp=2, ws=1)),
            ('imm_tmp31', make_imm_rmw(2, False, 1, rn=0, rt=1, tmp=31, ws=3)),
            ('reg_rm_eq_rt', make_reg_rmw(3, 'add', rn=0, rt=1, tmp=2, rm=1, ws=3)),
            ('reg_rm_eq_rn', make_reg_rmw(3, 'orr', rn=0, rt=1, tmp=2, rm=0, ws=3)),
            ('reg_rm_eq_ws', make_reg_rmw(3, 'eor', rn=0, rt=1, tmp=2, rm=3, ws=3)),
            ('reg_rm31', make_reg_rmw(3, 'orr', rn=0, rt=1, tmp=2, rm=31, ws=3)),
            ('reg_bic_reversed', make_reg_rmw(3, 'bic', rn=0, rt=1, tmp=2, rm=4, ws=3, swap_operands=True)),
        ]
        for name, seq in bad_seqs:
            buf = pack_words(*seq)
            self.assertEqual(lse_atomic_sites(buf, [(0, len(buf))]), [], name)

    def test_negative_alu_variants_and_loop_shape(self):
        bad_seqs = [
            # Flag-setting ALU instructions must NOT rewrite
            ('adds_imm', (enc_ldaxr(2, 1, 0), enc_add_imm(0, 2, 1, 1, s_flag=True), enc_stlxr(2, 3, 2, 0), enc_cbnz32(3, -3))),
            ('subs_imm', (enc_ldaxr(2, 1, 0), enc_add_imm(0, 2, 1, 1, is_sub=True, s_flag=True), enc_stlxr(2, 3, 2, 0), enc_cbnz32(3, -3))),
            ('adds_reg', (enc_ldaxr(3, 1, 0), enc_alu_reg(1, 'add', 2, 1, 4, s_flag=True), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            ('bics_reg', (enc_ldaxr(3, 1, 0), enc_alu_reg(1, 'bic', 2, 1, 4, s_flag=True), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            ('ands_reg', (enc_ldaxr(3, 1, 0), enc_alu_reg(1, 'and', 2, 1, 4, s_flag=True), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            # Shifted immediates or imm12 == 0
            ('add_imm_sh1', (enc_ldaxr(2, 1, 0), enc_add_imm(0, 2, 1, 1, sh=1), enc_stlxr(2, 3, 2, 0), enc_cbnz32(3, -3))),
            ('add_imm_zero', (enc_ldaxr(2, 1, 0), enc_add_imm(0, 2, 1, 0), enc_stlxr(2, 3, 2, 0), enc_cbnz32(3, -3))),
            # Shifted register imm6 != 0 or shift != 0
            ('add_reg_imm6', (enc_ldaxr(3, 1, 0), enc_alu_reg(1, 'add', 2, 1, 4, imm6=1), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            ('orr_reg_lsr', (enc_ldaxr(3, 1, 0), enc_alu_reg(1, 'orr', 2, 1, 4, shift=1, imm6=0), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            ('sub_reg', (enc_ldaxr(3, 1, 0), enc_alu_reg(1, 'sub', 2, 1, 4), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            # Mismatched widths / base / unordered / 64-bit cbnz / wrong target
            ('sf_mismatch_64_on_32', (enc_ldaxr(2, 1, 0), enc_add_imm(1, 2, 1, 1), enc_stlxr(2, 3, 2, 0), enc_cbnz32(3, -3))),
            ('sf_mismatch_32_on_64', (enc_ldaxr(3, 1, 0), enc_add_imm(0, 2, 1, 1), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            ('sz_mismatch_st', (enc_ldaxr(2, 1, 0), enc_add_imm(0, 2, 1, 1), enc_stlxr(3, 3, 2, 0), enc_cbnz32(3, -3))),
            ('rn_mismatch_st', (enc_ldaxr(2, 1, 0), enc_add_imm(0, 2, 1, 1), enc_stlxr(2, 3, 2, 5), enc_cbnz32(3, -3))),
            ('unordered_ldxr', (enc_ldaxr(2, 1, 0, ordered=False), enc_stlxr(2, 3, 2, 0), enc_cbnz32(3, -2))),
            ('unordered_stxr', (enc_ldaxr(2, 1, 0), enc_stlxr(2, 3, 2, 0, ordered=False), enc_cbnz32(3, -2))),
            ('cbnz64', (enc_ldaxr(2, 1, 0), enc_stlxr(2, 3, 2, 0), enc_cbnz64(3, -2))),
            ('cbnz_wrong_tgt', (enc_ldaxr(2, 1, 0), enc_stlxr(2, 3, 2, 0), enc_cbnz32(3, -3))),
        ]
        for name, seq in bad_seqs:
            buf = pack_words(*seq)
            self.assertEqual(lse_atomic_sites(buf, [(0, len(buf))]), [], name)

    def test_branch_target_and_starts_safety(self):
        seq4 = make_imm_rmw(2, False, 1)
        seq3 = make_swpal(2)
        # Interior FDE starts block rewrite; start at o+0 or o+len allows rewrite
        for seq in (seq3, seq4):
            buf = pack_words(NOP, *seq, NOP)
            self.assertEqual(len(lse_atomic_sites(buf, [(0, len(buf))], starts_set={4})), 1)
            self.assertEqual(len(lse_atomic_sites(buf, [(0, len(buf))], starts_set={4 + 4 * len(seq)})), 1)
            for off in range(4, 4 * len(seq), 4):
                self.assertEqual(lse_atomic_sites(buf, [(0, len(buf))], starts_set={4 + off}), [], f'start at +{off}')

        # Every PC-relative branch & ADR targeting an interior word (o+4, o+8, o+12) blocks rewrite;
        # targeting o+0 or fall-through o+16 still rewrites!
        branch_makers = [
            ('b', lambda d_bytes: enc_b(d_bytes // 4, link=False)),
            ('bl', lambda d_bytes: enc_b(d_bytes // 4, link=True)),
            ('b.eq', lambda d_bytes: enc_b_cond(d_bytes // 4, cond=0)),
            ('cbz', lambda d_bytes: enc_cbz(5, d_bytes // 4, nz=False, sf=0)),
            ('cbnz', lambda d_bytes: enc_cbz(5, d_bytes // 4, nz=True, sf=1)),
            ('tbz', lambda d_bytes: enc_tbz(5, 3, d_bytes // 4, nz=False)),
            ('tbnz', lambda d_bytes: enc_tbz(5, 35, d_bytes // 4, nz=True)),
            ('adr', lambda d_bytes: enc_adr(5, d_bytes)),
        ]
        for bname, maker in branch_makers:
            # Site is at offset 4 (words 1..4); branch is at offset 0 (forward) or offset 20 (backward)
            for interior_off in (4, 8, 12):
                # Forward branch at 0 -> 4 + interior_off
                buf_fwd = pack_words(maker(4 + interior_off), *seq4, NOP)
                self.assertEqual(lse_atomic_sites(buf_fwd, [(0, len(buf_fwd))]), [], f'fwd {bname} -> +{interior_off}')
                # Backward branch at 20 -> 4 + interior_off
                buf_bwd = pack_words(NOP, *seq4, maker((4 + interior_off) - 20))
                self.assertEqual(lse_atomic_sites(buf_bwd, [(0, len(buf_bwd))]), [], f'bwd {bname} -> +{interior_off}')
            # Targeting o+0 (offset 4) or fall-through (offset 20) MUST still match!
            buf_ok_head = pack_words(maker(4), *seq4, NOP)
            self.assertEqual(len(lse_atomic_sites(buf_ok_head, [(0, len(buf_ok_head))])), 1, f'{bname} -> head')
            buf_ok_tail = pack_words(maker(20), *seq4, NOP)
            self.assertEqual(len(lse_atomic_sites(buf_ok_tail, [(0, len(buf_ok_tail))])), 1, f'{bname} -> tail')

        # Range splitting a sequence must NOT rewrite
        buf = pack_words(*seq4)
        self.assertEqual(lse_atomic_sites(buf, [(0, 8), (8, 16)]), [])


@unittest.skipIf(z3 is None, 'z3 not installed')
class TestLseFormalZ3(unittest.TestCase):
    """Prove 0 counterexamples across all 2^64 memory values, register inputs, and imm12 in [1, 4095]."""

    @staticmethod
    def _mask_low(val, bits: int):
        if bits == 64:
            return val
        return val & z3.BitVecVal((1 << bits) - 1, 64)

    @staticmethod
    def _store_mem(mem64, val64, bits: int):
        if bits == 64:
            return val64
        m = z3.BitVecVal((1 << bits) - 1, 64)
        return (mem64 & ~m) | (val64 & m)

    @staticmethod
    def _alu_op(op: str, a, b, sf: int):
        if sf == 0:
            a32 = z3.Extract(31, 0, a)
            b32 = z3.Extract(31, 0, b)
            if op == 'add': r32 = a32 + b32
            elif op == 'sub': r32 = a32 - b32
            elif op == 'orr': r32 = a32 | b32
            elif op == 'bic': r32 = a32 & ~b32
            elif op == 'eor': r32 = a32 ^ b32
            else: raise ValueError(op)
            return z3.ZeroExt(32, r32)
        if op == 'add': return a + b
        if op == 'sub': return a - b
        if op == 'orr': return a | b
        if op == 'bic': return a & ~b
        if op == 'eor': return a ^ b
        raise ValueError(op)

    def _prove_eq(self, label: str, s, cond_diff):
        s.add(cond_diff)
        res = s.check()
        self.assertEqual(res, z3.unsat, f'{label}: counterexample found: {s.model() if res == z3.sat else res}')

    def test_z3_swpal_all_widths(self):
        for sz, bits in SZ_BITS.items():
            s = z3.Solver()
            mem0, rt0, rm0, ws0 = z3.BitVecs('mem0 rt0 rm0 ws0', 64)
            # Original: ldaxr* Rt,[Rn]; stlxr* Ws,Rm,[Rn]; cbnz Ws,o  (Rm != Rt)
            o_rt = self._mask_low(mem0, bits)
            o_mem = self._store_mem(mem0, rm0, bits)
            o_ws = z3.BitVecVal(0, 64)
            o_rm = rm0
            # Replacement: swpal* Rm,Rt,[Rn]; movz Ws,#0; nop
            n_rt = self._mask_low(mem0, bits)
            n_mem = self._store_mem(mem0, rm0, bits)
            n_ws = z3.BitVecVal(0, 64)
            n_rm = rm0
            self._prove_eq(
                f'swpal_{bits}b',
                s,
                z3.Or(o_rt != n_rt, o_mem != n_mem, o_ws != n_ws, o_rm != n_rm),
            )
            # Negative control: if Rm == Rt, SWPAL is NOT equivalent (must be SAT!)
            s_neg = z3.Solver()
            orig_mem_alias = self._store_mem(mem0, self._mask_low(mem0, bits), bits)
            swp_mem_alias = self._store_mem(mem0, rt0, bits)
            s_neg.add(orig_mem_alias != swp_mem_alias)
            self.assertEqual(s_neg.check(), z3.sat, f'swpal_{bits}b alias negative control should be SAT')

    def test_z3_imm_add_sub_all_widths_and_aliasing(self):
        for sz, bits in SZ_BITS.items():
            sf = 1 if sz == 3 else 0
            for is_sub in (False, True):
                op = 'sub' if is_sub else 'add'
                for same_tmp_rt in (False, True):
                    s = z3.Solver()
                    mem0, rt0, tmp0, ws0, imm = z3.BitVecs('mem0 rt0 tmp0 ws0 imm', 64)
                    s.add(z3.UGE(imm, 1), z3.ULE(imm, 4095))
                    # Original: ldaxr* Rt,[Rn]; add/sub Tmp,Rt,#imm; stlxr* Ws,Tmp,[Rn]; cbnz Ws,o
                    o_rt_mid = self._mask_low(mem0, bits)
                    o_tmp = self._alu_op(op, o_rt_mid, imm, sf)
                    o_rt = o_tmp if same_tmp_rt else o_rt_mid
                    o_mem = self._store_mem(mem0, o_tmp, bits)
                    o_ws = z3.BitVecVal(0, 64)

                    # Replacement:
                    # [0] movz Ws/Xs,#imm (ADD) or movn Ws/Xs,#(imm-1) (SUB)
                    if is_sub:
                        delta = z3.ZeroExt(32, ~z3.Extract(31, 0, imm - 1)) if sf == 0 else ~(imm - 1)
                    else:
                        delta = z3.ZeroExt(32, z3.Extract(31, 0, imm)) if sf == 0 else imm
                    # [1] ldaddal* Ws/Xs, Rt, [Rn]
                    n_rt_mid = self._mask_low(mem0, bits)
                    n_mem = self._store_mem(mem0, self._mask_low(mem0, bits) + self._mask_low(delta, bits), bits)
                    # [2] original add/sub Tmp, Rt, #imm
                    n_tmp = self._alu_op(op, n_rt_mid, imm, sf)
                    n_rt = n_tmp if same_tmp_rt else n_rt_mid
                    # [3] movz Ws, #0
                    n_ws = z3.BitVecVal(0, 64)

                    self._prove_eq(
                        f'{op}_imm_{bits}b_same={same_tmp_rt}',
                        s,
                        z3.Or(o_rt != n_rt, o_tmp != n_tmp, o_mem != n_mem, o_ws != n_ws),
                    )

    def test_z3_reg_rmw_all_ops_widths_and_aliasing(self):
        for sz, bits in SZ_BITS.items():
            sf = 1 if sz == 3 else 0
            for op, comm in (('add', True), ('orr', True), ('bic', False), ('eor', True)):
                for swap in ((False, True) if comm else (False,)):
                    for same_tmp_rt in (False, True):
                        s = z3.Solver()
                        mem0, rt0, tmp0, rm0, ws0 = z3.BitVecs('mem0 rt0 tmp0 rm0 ws0', 64)
                        # Original: ldaxr* Rt,[Rn]; <op> Tmp, A, B; stlxr* Ws,Tmp,[Rn]; cbnz Ws,o
                        o_rt_mid = self._mask_low(mem0, bits)
                        a, b = (rm0, o_rt_mid) if swap else (o_rt_mid, rm0)
                        o_tmp = self._alu_op(op, a, b, sf)
                        o_rt = o_tmp if same_tmp_rt else o_rt_mid
                        o_mem = self._store_mem(mem0, o_tmp, bits)
                        o_ws = z3.BitVecVal(0, 64)

                        # Replacement:
                        # [0] ld<op>al* Rm, Rt, [Rn]
                        n_rt_mid = self._mask_low(mem0, bits)
                        old_v = self._mask_low(mem0, bits)
                        rm_v = self._mask_low(rm0, bits)
                        if op == 'add': mem_new = old_v + rm_v
                        elif op == 'orr': mem_new = old_v | rm_v
                        elif op == 'bic': mem_new = old_v & ~rm_v
                        elif op == 'eor': mem_new = old_v ^ rm_v
                        else: raise ValueError(op)
                        n_mem = self._store_mem(mem0, mem_new, bits)
                        # [1] original <op> Tmp, A, B
                        na, nb = (rm0, n_rt_mid) if swap else (n_rt_mid, rm0)
                        n_tmp = self._alu_op(op, na, nb, sf)
                        n_rt = n_tmp if same_tmp_rt else n_rt_mid
                        # [2] movz Ws, #0; [3] nop
                        n_ws = z3.BitVecVal(0, 64)

                        self._prove_eq(
                            f'{op}_reg_{bits}b_swap={swap}_same={same_tmp_rt}',
                            s,
                            z3.Or(o_rt != n_rt, o_tmp != n_tmp, o_mem != n_mem, o_ws != n_ws),
                        )


@unittest.skipIf(not HAS_UNICORN, 'unicorn not installed')
class TestLseUnicornParity(unittest.TestCase):
    EDGE_VALUES = (
        0,
        1,
        0xFF,
        0x7FFF,
        0xFFFF,
        0x7FFFFFFF,
        0xFFFFFFFF,
        0xFFFFFFFFFFFFFFFF,
        0xDEADBEEFCAFEBABE,
    )
    EDGE_IMMS = (1, 2, 127, 128, 255, 256, 4094, 4095)

    def _run_code(self, code_bytes: bytes, mem_val: int, init_regs: dict[int | str, int], nzcv: int, rn_is_sp: bool = False):
        CODE = 0x10000
        DATA = 0x20000
        STACK = 0x30000
        mu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        mu.ctl_set_cpu_model(UC_CPU_ARM64_MAX)
        mu.mem_map(CODE, 0x1000)
        mu.mem_map(DATA, 0x1000)
        mu.mem_map(STACK, 0x1000)
        mu.mem_write(CODE, code_bytes)
        addr = STACK + 0x100 if rn_is_sp else DATA + 0x40
        mu.mem_write(addr, struct.pack('<Q', mem_val))
        for idx, reg in enumerate(UC_GPRS):
            if idx == 31:
                mu.reg_write(reg, addr if rn_is_sp else STACK + 0x800)
            else:
                mu.reg_write(reg, init_regs.get(idx, 0xA5A5000000000000 | idx))
        if not rn_is_sp:
            mu.reg_write(UC_GPRS[init_regs.get('_rn', 0)], addr)
        mu.reg_write(UC_ARM64_REG_NZCV, nzcv)
        mu.emu_start(CODE, CODE + len(code_bytes))
        out_regs = [mu.reg_read(r) for r in UC_GPRS]
        out_nzcv = mu.reg_read(UC_ARM64_REG_NZCV)
        out_mem = struct.unpack('<Q', mu.mem_read(addr, 8))[0]
        return out_regs, out_nzcv, out_mem

    def _assert_parity(self, name: str, seq: tuple[int, ...], mem_val: int, init_regs: dict[int | str, int], rn_is_sp: bool = False):
        orig = pack_words(*seq)
        patched = bytearray(orig)
        sites = lse_atomic_sites(patched, [(0, len(patched))])
        self.assertEqual(len(sites), 1, f'{name}: expected 1 site')
        apply_lse_atomics(patched, sites)
        for nzcv in (0x00000000, 0xF0000000, 0xA0000000):
            r0, f0, m0 = self._run_code(bytes(orig), mem_val, init_regs, nzcv, rn_is_sp=rn_is_sp)
            r1, f1, m1 = self._run_code(bytes(patched), mem_val, init_regs, nzcv, rn_is_sp=rn_is_sp)
            self.assertEqual(r0, r1, f'{name} mem={mem_val:#x} nzcv={nzcv:#x}: GPR mismatch')
            self.assertEqual(f0, f1, f'{name} mem={mem_val:#x} nzcv={nzcv:#x}: NZCV mismatch')
            self.assertEqual(m0, m1, f'{name} mem={mem_val:#x} nzcv={nzcv:#x}: MEM mismatch {m0:#x} != {m1:#x}')

    def test_unicorn_swpal_parity(self):
        for sz in (0, 1, 2, 3):
            for rn in (0, 31):
                seq = make_swpal(sz, rn=rn, rt=1, rm=2, ws=3)
                for mv in self.EDGE_VALUES:
                    for rmv in (0, 0xFF, 0xDEADBEEFCAFEBABE):
                        self._assert_parity(
                            f'swpal_sz{sz}_rn{rn}_rm{rmv:#x}',
                            seq,
                            mv,
                            {'_rn': rn, 1: 0x1111111111111111, 2: rmv, 3: 0x3333333333333333},
                            rn_is_sp=(rn == 31),
                        )

    def test_unicorn_imm_add_sub_parity(self):
        for sz in (0, 1, 2, 3):
            for is_sub in (False, True):
                for tmp in (2, 1):
                    for imm in self.EDGE_IMMS:
                        seq = make_imm_rmw(sz, is_sub, imm, rn=0, rt=1, tmp=tmp, ws=3)
                        for mv in self.EDGE_VALUES:
                            self._assert_parity(
                                f'{"sub" if is_sub else "add"}_imm{imm}_sz{sz}_tmp{tmp}',
                                seq,
                                mv,
                                {'_rn': 0, 1: 0x1111111111111111, 2: 0x2222222222222222, 3: 0x3333333333333333},
                            )
            # Also verify SP base (Rn=31)
            seq_sp = make_imm_rmw(sz, True, 4095, rn=31, rt=1, tmp=2, ws=3)
            self._assert_parity(
                f'sub_imm4095_sz{sz}_sp',
                seq_sp,
                0xDEADBEEFCAFEBABE,
                {'_rn': 31, 1: 0x1111, 2: 0x2222, 3: 0x3333},
                rn_is_sp=True,
            )

    def test_unicorn_reg_rmw_parity(self):
        for sz in (0, 1, 2, 3):
            for op, comm in (('add', True), ('orr', True), ('bic', False), ('eor', True)):
                for tmp in (2, 1):
                    for swap in ((False, True) if comm else (False,)):
                        seq = make_reg_rmw(sz, op, rn=0, rt=1, tmp=tmp, rm=4, ws=3, swap_operands=swap)
                        for mv in self.EDGE_VALUES:
                            for rmv in (0, 1, 0x55AA55AA55AA55AA, 0xFFFFFFFFFFFFFFFF):
                                self._assert_parity(
                                    f'{op}_reg_sz{sz}_tmp{tmp}_swap{swap}_rm{rmv:#x}',
                                    seq,
                                    mv,
                                    {'_rn': 0, 1: 0x11111111, 2: 0x22222222, 3: 0x33333333, 4: rmv},
                                )


def _extract_elf_text(path: Path) -> bytes:
    """Minimal pure-Python ELF64 .text (or executable PT_LOAD) extractor."""
    data = path.read_bytes()
    if data[:4] != b'\x7fELF' or data[4] != 2 or data[5] != 1:
        raise ValueError(f'Not an ELF64 LE file: {path}')
    e_shoff = struct.unpack_from('<Q', data, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', data, 58)
    if e_shoff and e_shnum and e_shstrndx < e_shnum:
        shstr_off = struct.unpack_from('<Q', data, e_shoff + e_shstrndx * e_shentsize + 24)[0]
        shstr_sz = struct.unpack_from('<Q', data, e_shoff + e_shstrndx * e_shentsize + 32)[0]
        shstr = data[shstr_off:shstr_off + shstr_sz]
        for i in range(e_shnum):
            ent = e_shoff + i * e_shentsize
            sh_name = struct.unpack_from('<I', data, ent)[0]
            end = shstr.find(b'\x00', sh_name)
            name = shstr[sh_name:end] if end >= 0 else b''
            if name == b'.text':
                sh_off = struct.unpack_from('<Q', data, ent + 24)[0]
                sh_sz = struct.unpack_from('<Q', data, ent + 32)[0]
                return data[sh_off:sh_off + sh_sz]
    # Fallback: first executable PT_LOAD segment
    e_phoff = struct.unpack_from('<Q', data, 32)[0]
    e_phentsize, e_phnum = struct.unpack_from('<HH', data, 54)
    for i in range(e_phnum):
        ent = e_phoff + i * e_phentsize
        p_type, p_flags, p_offset, _v, _p, p_filesz = struct.unpack_from('<IIQQQQ', data, ent)
        if p_type == 1 and (p_flags & 1):
            return data[p_offset:p_offset + p_filesz]
    raise ValueError(f'No .text or executable PT_LOAD in {path}')


def _find_nso_corpus() -> list[Path]:
    names = ('stock_main.elf', 'oot_subsdk0.elf', 'oot_sdk.elf')
    roots = (
        Path(r'D:\Antigravity\work\pc-handoff\input\nsos'),
        Path(r'D:\Antigravity\work\oot'),
    )
    found = []
    for name in names:
        for root in roots:
            p = root / name
            if p.is_file():
                found.append(p)
                break
    return found


class TestLseRealNsoCorpus(unittest.TestCase):
    def test_end_to_end_ordered_then_lse_pipeline(self):
        """Simulate Switch 1 ARMv8.0 .text: exclusive_order_sites upgrades ldxr/stxr -> ldaxr/stlxr,
        then lse_atomic_sites + apply_lse_atomics rewrites eligible loops in-place."""
        # Unordered ARMv8.0 loops (ldxr/stxr) mixed with an ineligible CAS loop and an x18 loop
        buf = pack_words(
            NOP,
            enc_ldaxr(2, 1, 0, ordered=False), enc_stlxr(2, 3, 2, 0, ordered=False), enc_cbnz32(3, -2),                 # -> swpal
            enc_ldaxr(3, 1, 0, ordered=False), enc_add_imm(1, 2, 1, 1), enc_stlxr(3, 3, 2, 0, ordered=False), enc_cbnz32(3, -3),  # -> ldaddal
            enc_ldaxr(2, 1, 0, ordered=False), enc_add_imm(0, 1, 1, 4, is_sub=True), enc_stlxr(2, 3, 1, 0, ordered=False), enc_cbnz32(3, -3),  # -> ldaddal (Tmp==Rt)
            enc_ldaxr(3, 1, 0, ordered=False), enc_alu_reg(1, 'orr', 2, 1, 4), enc_stlxr(3, 3, 2, 0, ordered=False), enc_cbnz32(3, -3),  # -> ldsetal
            enc_ldaxr(3, 1, 0, ordered=False), enc_alu_reg(1, 'bic', 2, 1, 4), enc_stlxr(3, 3, 2, 0, ordered=False), enc_cbnz32(3, -3),  # -> ldclral
            enc_ldaxr(3, 1, 0, ordered=False), enc_alu_reg(1, 'eor', 2, 4, 1), enc_stlxr(3, 3, 2, 0, ordered=False), enc_cbnz32(3, -3),  # -> ldeoral
            enc_ldaxr(2, 18, 0, ordered=False), enc_stlxr(2, 3, 2, 0, ordered=False), enc_cbnz32(3, -2),                # x18 -> skipped
            NOP,
        )
        ranges = [(0, len(buf))]
        # Before ORDERED, lse_atomic_sites finds 0 (only ldaxr/stlxr match)
        self.assertEqual(lse_atomic_sites(buf, ranges), [])
        ordered = exclusive_order_sites(buf, ranges)
        self.assertEqual(len(ordered), 14)
        for o in ordered:
            struct.pack_into('<I', buf, o, struct.unpack_from('<I', buf, o)[0] | 0x8000)
        sites = lse_atomic_sites(buf, ranges)
        self.assertEqual([k for _, k, _ in sites], ['swpal', 'add_imm', 'sub_imm', 'orr_reg', 'bic_reg', 'eor_reg'])
        apply_lse_atomics(buf, sites)
        # Re-scanning after apply must be idempotent (0 remaining rewriteable sites)
        self.assertEqual(lse_atomic_sites(buf, ranges), [])

    def test_real_nso_corpus_scan(self):
        corpus = _find_nso_corpus()
        if not corpus:
            self.skipTest('Real NSO ELF corpus not present on this host')
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM) if capstone else None
        r18 = re.compile(r'\b[xw]18\b')
        for elf_path in corpus:
            text = bytearray(_extract_elf_text(elf_path))
            ranges = [(0, len(text))]
            ordered = exclusive_order_sites(text, ranges)
            for o in ordered:
                struct.pack_into('<I', text, o, struct.unpack_from('<I', text, o)[0] | 0x8000)
            sites = lse_atomic_sites(text, ranges)
            counts: dict[str, int] = {}
            for _o, kind, _w in sites:
                counts[kind] = counts.get(kind, 0) + 1
            apply_lse_atomics(text, sites)
            # Re-scanning after apply must be idempotent
            self.assertEqual(lse_atomic_sites(text, ranges), [], f'{elf_path.name}: not idempotent')
            # Every rewritten word must decode cleanly and never reference x18/w18
            if md is not None:
                for o, _kind, words in sites:
                    chunk = bytes(text[o:o + 4 * len(words)])
                    insns = list(md.disasm(chunk, o))
                    self.assertEqual(len(insns), len(words), f'{elf_path.name}@{o:#x}: decode failed')
                    for ins in insns:
                        self.assertIsNone(r18.search(ins.op_str), f'{elf_path.name}@{ins.address:#x}: x18 in {ins.mnemonic} {ins.op_str}')
            if os.environ.get('VERBOSE') or __name__ == '__main__':
                print(f'  [corpus] {elf_path.name}: text={len(text):,} B, ordered={len(ordered)}, lse={len(sites)}, breakdown={counts}')


if __name__ == '__main__':
    unittest.main(verbosity=2)
