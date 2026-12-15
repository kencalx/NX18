"""Wave 42 Track W42-2 verification for dm/tools/patch_nso.py:
  1. Raw-bitfield read-only x18 verifier (insn_readonly_x18) across 40+ ARM64 encodings,
     cross-checked against x18_rename.writes() and executed via site_plain() in Unicorn.
  2. 5-word LL/SC CAS loop -> ARMv8.1 CAS/CASA/CASL/CASAL in lse_atomic_sites():
     Capstone decoding, Unicorn bit-exact parity across 32/64-bit, all 4 ordering variants,
     edge values, NZCV, and untouched-Ws-on-mismatch invariant, plus negative safety controls.
  3. Zero-NEON fast timer stubs (cntfrq, cntpct, cntvct -> _dm_gate_stubs + 0x8000/+0x8004)
     and static fast-gate stubs (svc 0x10, obs -> KGATE + 0x4000 with packed x16),
     end-to-end patch_nso.py rewrite + Unicorn execution verifying full register & K18 preservation
     and 4-key / .gates.tsv backwards compatibility.
"""
import ast
import importlib
from itertools import combinations
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
from typing import Any
import unittest

from capstone import Cs, CS_ARCH_ARM64, CS_MODE_ARM

TOOLS = Path(__file__).resolve().parents[1]
REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import nso_asm  # noqa: E402
import x18_rename  # noqa: E402
from test_nso_match import image, RET  # noqa: E402

uc: Any = None
arm: Any = None
try:
    uc = importlib.import_module('unicorn')
    arm = importlib.import_module('unicorn.arm64_const')
    UC_X = [getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(31)]
    UC_GPRS = UC_X + [arm.UC_ARM64_REG_SP]
    HAS_UNICORN = True
except ImportError:
    UC_X = []
    UC_GPRS = []
    HAS_UNICORN = False

MD = Cs(CS_ARCH_ARM64, CS_MODE_ARM)
MD.detail = True

# AST-extract pure helper functions from patch_nso.py (mirrors test_x18_sysreg.py / test_w31_lse_peephole.py).
_PATCH_NSO = TOOLS / 'patch_nso.py'
_TREE = ast.parse(_PATCH_NSO.read_text(encoding='utf-8'))
_WANT_FUNCS = {
    'here', 'emit', 'emit_key_addr', 'emit_slot_addr', 'stat', 'dis', 'regset', 'num',
    'regs_in', 'pick', 'subst', 'sp_delta', 'has18',
    'insn_readonly_x18', 'site_plain',
    'AND_ALIGN16K', 'MOVZ64', 'MOVK64',
    'emit_gate_call', 'emit_fast_gate_call', 'site_fast_timer', 'site_gate', 'site_obs',
    'lse_atomic_sites', 'apply_lse_atomics',
}
PATCH_BASE, KEY_PAGE, TSD, STACK = 0x10000, 0x20000, 0x30000, 0x40000
STUB_BASE = 0x50000   # 16 KiB aligned: _dm_gate_stubs at 0x50000, fast_gate at 0x54000, cntfrq at 0x58000, cntpct at 0x58004
KEY_INDEX = {'K18': 0, 'KTLS': 1, 'KTLR': 2, 'KGATE': 3}
SLOT = {'K18': 0x40, 'KTLS': 0x48, 'KTLR': 0x50, 'KGATE': 0x58}
_SCOPE = dict(
    vars(nso_asm),
    re=re, struct=struct, combinations=combinations, md=MD, x18_rename=x18_rename,
    patch=bytearray(), PATCH_BASE=PATCH_BASE, KEY_PAGE_OFF=KEY_PAGE, KEY_INDEX=KEY_INDEX,
    fix=[], gates=[], stats={},
    GATE_KIND_ID={'svc': 0, 'cntpct': 1, 'cntvct': 2, 'obs': 3, 'spin': 4, 'cntfrq': 5},
)
exec(
    compile(
        ast.Module(
            body=[n for n in _TREE.body if isinstance(n, ast.FunctionDef) and n.name in _WANT_FUNCS],
            type_ignores=[],
        ),
        str(_PATCH_NSO),
        'exec',
    ),
    _SCOPE,
)

insn_readonly_x18 = _SCOPE['insn_readonly_x18']
site_plain = _SCOPE['site_plain']
site_gate = _SCOPE['site_gate']
site_obs = _SCOPE['site_obs']
lse_atomic_sites = _SCOPE['lse_atomic_sites']
apply_lse_atomics = _SCOPE['apply_lse_atomics']
dis = _SCOPE['dis']


# ---- ARM64 Test Encoders ----
def enc_ldxr(sz, rt, rn, ordered=True):
    return (sz << 30) | (0x085FFC00 if ordered else 0x085F7C00) | (rn << 5) | rt


def enc_stxr(sz, ws, rnew, rn, ordered=True):
    return (sz << 30) | (0x0800FC00 if ordered else 0x08007C00) | (ws << 16) | (rn << 5) | rnew


def enc_cmp_reg(sf, rn, rm):
    return (sf << 31) | 0x6B00001F | (rm << 16) | (rn << 5)


def enc_b_cond(words_delta, cond=1):
    return 0x54000000 | ((words_delta & 0x7FFFF) << 5) | (cond & 0xF)


def enc_cbnz32(ws, words_delta):
    return 0x35000000 | ((words_delta & 0x7FFFF) << 5) | ws


def make_cas5(sz, rn=0, rt=1, rm=2, rnew=3, ws=4, a_ord=True, l_ord=True):
    sf = 1 if sz == 3 else 0
    return (
        enc_ldxr(sz, rt, rn, ordered=a_ord),
        enc_cmp_reg(sf, rt, rm),
        enc_b_cond(3, cond=1),          # b.ne +12 (to loop+20)
        enc_stxr(sz, ws, rnew, rn, ordered=l_ord),
        enc_cbnz32(ws, -4),             # cbnz Ws, -16 (to loop+0)
    )


def pack_words(*words):
    return bytearray(b''.join(struct.pack('<I', w & 0xFFFFFFFF) for w in words))


def make_nro(words):
    raw = image({0x100: list(words) + [RET]})
    raw[0x1100:0x111C] = raw[0x20:0x3C]
    struct.pack_into('<I', raw, 4, 0x1100)
    struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x3014 - 0x1100)
    raw[0x10:0x14] = b'NRO0'
    struct.pack_into('<I', raw, 0x18, len(raw))
    struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000)
    return raw


class TestInsnReadonlyX18(unittest.TestCase):
    READONLY_CASES = [
        # Unsigned-offset loads (Rn=18, Rt!=18)
        ('ldr x0, [x18, #16]',    0xF9400A40),
        ('ldr w1, [x18, #4]',     0xB9400641),
        ('ldrb w2, [x18, #1]',    0x39400642),
        ('ldrh w3, [x18, #2]',    0x79400643),
        ('ldrsw x4, [x18, #8]',   0xB9800A44),
        ('ldrsh w5, [x18, #2]',   0x79C00645),
        ('ldrsb x6, [x18, #3]',   0x39800E46),
        ('ldr q0, [x18, #16]',    0x3DC00640),
        ('ldr d1, [x18, #8]',     0xFD400641),
        # Unsigned-offset stores (Rn=18, Rt=18, or both)
        ('str x0, [x18, #8]',     0xF9000640),
        ('str x18, [x0, #8]',     0xF9000412),
        ('str x18, [x18, #8]',    0xF9000652),
        ('strb w18, [x0, #1]',    0x39000412),
        ('strh w18, [x18, #2]',   0x79000652),
        ('str q0, [x18, #16]',    0x3D800640),
        # Unscaled immediate LDUR/STUR (no writeback)
        ('ldur x0, [x18, #-8]',   0xF85F8240),
        ('ldurb w1, [x18, #-1]',  0x385FF241),
        ('ldurh w2, [x18, #-2]',  0x785FE242),
        ('ldursw x3, [x18, #-4]', 0xB89FC243),
        ('stur x0, [x18, #-8]',   0xF81F8240),
        ('stur x18, [x0, #-8]',   0xF81F8012),
        ('stur q0, [x18, #-16]',  0x3C9F0240),
        # Signed-offset non-writeback LDP / STP / LDPSW
        ('ldp x0, x1, [x18, #16]',   0xA9410640),
        ('ldp w0, w1, [x18, #-8]',   0x297F0640),
        ('ldpsw x0, x1, [x18, #8]',  0x69410640),
        ('stp x0, x1, [x18, #16]',   0xA9010640),
        ('stp x18, x0, [x1, #16]',   0xA9010032),
        ('stp x0, x18, [x1, #16]',   0xA9014820),
        ('ldp q0, q1, [x18, #32]',   0xAD410640),
        ('stp q0, q1, [x18, #32]',   0xAD010640),
        # Immediate ADD/SUB (non-flag-setting) & CMP/CMN (Rd==31)
        ('add x0, x18, #16',         0x91004240),
        ('sub w1, w18, #4',          0x51001241),
        ('add x2, x18, #1, lsl #12', 0x91400642),
        ('cmp x18, #0',              0xF100025F),
        ('cmp w18, #42',             0x7100AA5F),
        ('cmn x18, #1',              0xB100065F),
        # ORR Rd, xzr, x18 (mov Rd, x18)
        ('mov x0, x18',              0xAA1203E0),
        ('mov w5, w18',              0x2A1203E5),
        # CBZ / CBNZ / TBZ / TBNZ on x18 / w18
        ('cbz x18, #16',             0xB4000092),
        ('cbnz w18, #16',            0x35000092),
        ('tbz x18, #5, #16',         0x36280092),
        ('tbnz w18, #3, #16',        0x37180092),
    ]

    WRITING_OR_REJECTED_CASES = [
        # Loads writing x18
        ('ldr x18, [x18, #8]',       0xF9400652),
        ('ldr x18, [x0, #8]',        0xF9400412),
        ('ldur x18, [x18, #-8]',     0xF85F8252),
        # Pre/post-index writeback loads & stores on x18
        ('ldr x0, [x18, #8]!',       0xF8408E40),
        ('ldr x0, [x18], #8',        0xF8408640),
        ('str x0, [x18, #8]!',       0xF8008E40),
        ('str x0, [x18], #8',        0xF8008640),
        ('ldr q0, [x18, #16]!',      0x3CC10E40),
        ('str q0, [x18], #16',       0x3C810640),
        # Pre/post-index LDP / STP on x18
        ('ldp x0, x1, [x18, #16]!',  0xA9C10640),
        ('ldp x0, x1, [x18], #16',   0xA8C10640),
        ('stp x0, x1, [x18, #16]!',  0xA9810640),
        ('stp x0, x1, [x18], #16',   0xA8810640),
        # Non-writeback LDP writing x18 into Rt or Rt2
        ('ldp x18, x1, [x18, #16]',  0xA9410652),
        ('ldp x0, x18, [x18, #16]',  0xA9414A40),
        # Classic adds w18 capstone bug + arithmetic writing x18
        ('adds w18, w0, #1',         0x31000412),
        ('adds x18, x18, #1',        0xB1000652),
        ('add x18, x18, #1',         0x91000652),
        ('sub w18, w18, #1',         0x51000652),
        # Flag-setting add/sub with Rd != 31 (conservatively rejected)
        ('adds x0, x18, #1',         0xB1000640),
        # Moves writing x18
        ('mov x18, x0',              0xAA0003F2),
        ('mov x18, x18',             0xAA1203F2),
        # Non-x18 instructions
        ('ldr x0, [x1, #8]',         0xF9400420),
        ('add x0, x1, #8',           0x91002020),
    ]

    def test_readonly_encodings_and_x18_rename_agreement(self):
        self.assertGreaterEqual(len(self.READONLY_CASES), 35)
        for label, w in self.READONLY_CASES:
            with self.subTest(label=label, word=f'{w:#010x}'):
                ins = dis(w, 0x1000)
                self.assertTrue(insn_readonly_x18(w), f'expected readonly=True for {label} ({ins.mnemonic} {ins.op_str})')
                writes18 = ins.mnemonic not in ('cmp', 'cmn', 'tst') and 18 in x18_rename.writes(ins)
                self.assertFalse(writes18, f'x18_rename.writes disagreed on {label}')

    def test_writing_and_writeback_encodings_rejected(self):
        for label, w in self.WRITING_OR_REJECTED_CASES:
            with self.subTest(label=label, word=f'{w:#010x}'):
                ins = dis(w, 0x1000)
                self.assertFalse(insn_readonly_x18(w), f'MUST reject {label} ({ins.mnemonic} {ins.op_str})')

    def test_site_plain_omits_storeback_only_when_readonly(self):
        def emit_plain(word):
            _SCOPE['patch'].clear(); _SCOPE['fix'].clear(); _SCOPE['stats'].clear()
            site_plain(dis(word, 0x1000))
            return list(MD.disasm(bytes(_SCOPE['patch']), PATCH_BASE)), dict(_SCOPE['stats'])

        # Read-only: ldr x0, [x18, #16] -> NO store-back to [xT]
        ins_ro, st_ro = emit_plain(0xF9400A40)
        self.assertEqual(st_ro.get('plain_ro'), 1)
        mnems_ro = [i.mnemonic for i in ins_ro]
        self.assertEqual(mnems_ro.count('str'), 0, [f'{i.mnemonic} {i.op_str}' for i in ins_ro])

        # Read-only store: str x0, [x18, #8] -> only the guest store itself (1 str, NOT 2)
        ins_st, st_st = emit_plain(0xF9000640)
        self.assertEqual(st_st.get('plain_ro'), 1)
        self.assertEqual([i.mnemonic for i in ins_st].count('str'), 1)

        # Writing: adds w18, w0, #1 -> MUST keep store-back str xS, [xT]
        ins_wr, st_wr = emit_plain(0x31000412)
        self.assertNotIn('plain_ro', st_wr)
        self.assertEqual([i.mnemonic for i in ins_wr].count('str'), 1)

        # Pre-index writeback: ldr x0, [x18, #8]! -> MUST keep store-back
        ins_wb, st_wb = emit_plain(0xF8408E40)
        self.assertNotIn('plain_ro', st_wb)
        self.assertEqual([i.mnemonic for i in ins_wb].count('str'), 1)

    @unittest.skipUnless(HAS_UNICORN, 'unicorn not installed')
    def test_site_plain_unicorn_execution(self):
        DATA = 0x60000
        for label, word, init_k18, expect_k18, expect_x0 in (
            ('readonly ldr', 0xF9400A40, DATA, DATA, 0xCAFEBABE12345678),
            ('writing adds w18', 0x31000412, 0x1111222233334444, 0x1001, 0x1000),
            ('writeback ldr!', 0xF8408E40, DATA, DATA + 8, 0xDEADBEEF87654321),
        ):
            with self.subTest(label=label):
                _SCOPE['patch'].clear(); _SCOPE['fix'].clear(); _SCOPE['stats'].clear()
                site_plain(dis(word, 0x1000))
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                for base in (0, PATCH_BASE, KEY_PAGE, TSD, STACK, DATA):
                    mu.mem_map(base, 0x10000)
                mu.mem_write(PATCH_BASE, bytes(_SCOPE['patch']))
                for k, i in KEY_INDEX.items():
                    mu.mem_write(KEY_PAGE + 8 * i, struct.pack('<Q', SLOT[k]))
                mu.mem_write(TSD + SLOT['K18'], struct.pack('<Q', init_k18))
                mu.mem_write(DATA + 8, struct.pack('<Q', 0xDEADBEEF87654321))
                mu.mem_write(DATA + 16, struct.pack('<Q', 0xCAFEBABE12345678))
                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, TSD)
                mu.reg_write(arm.UC_ARM64_REG_SP, STACK + 0x8000)
                mu.reg_write(arm.UC_ARM64_REG_X0, 0x1000)
                mu.reg_write(arm.UC_ARM64_REG_X18, 0xABCD)
                mu.emu_start(PATCH_BASE, 0x1004)
                got_k18 = struct.unpack('<Q', bytes(mu.mem_read(TSD + SLOT['K18'], 8)))[0]
                self.assertEqual(got_k18, expect_k18)
                self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X0), expect_x0)
                self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X18), 0xABCD)


class TestLseCasalPeephole(unittest.TestCase):
    def test_capstone_decoding_all_variants(self):
        for sz, reg_p in ((2, 'w'), (3, 'x')):
            for a_ord in (False, True):
                for l_ord in (False, True):
                    expect_mn = ('cas', 'casl', 'casa', 'casal')[(int(a_ord) << 1) | int(l_ord)]
                    for rm in (2, 31):   # normal reg and xzr/wzr
                        for rn in (0, 31):   # normal reg and sp
                            with self.subTest(sz=sz, mn=expect_mn, rm=rm, rn=rn):
                                img = pack_words(*make_cas5(sz, rn=rn, rt=1, rm=rm, rnew=3, ws=4, a_ord=a_ord, l_ord=l_ord))
                                sites = lse_atomic_sites(img, [(0, len(img))])
                                self.assertEqual(len(sites), 1)
                                off, kind, words = sites[0]
                                self.assertEqual((off, kind, len(words)), (0, expect_mn, 5))
                                apply_lse_atomics(img, sites)
                                insns = list(MD.disasm(bytes(img), 0x1000))
                                self.assertEqual(len(insns), 5)
                                self.assertEqual(insns[0].mnemonic, 'mov')
                                self.assertEqual(insns[1].mnemonic, expect_mn)
                                self.assertEqual(insns[2].mnemonic, 'cmp')
                                self.assertEqual(insns[3].mnemonic, 'b.ne')
                                self.assertEqual(insns[3].operands[0].imm, 0x1014)
                                self.assertEqual(insns[4].mnemonic, 'mov')
                                self.assertIn('w4, wzr', insns[4].op_str)

    @unittest.skipUnless(HAS_UNICORN, 'unicorn not installed')
    def test_unicorn_bit_exact_parity_32_and_64(self):
        CODE_BASE = 0x10000
        DATA_BASE = 0x20000
        SP_INIT = DATA_BASE + 0x8000

        def run_seq(words, sz, init_mem, init_regs, init_nzcv):
            mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM, cpu=arm.UC_CPU_ARM64_MAX)
            mu.mem_map(CODE_BASE, 0x10000)
            mu.mem_map(DATA_BASE, 0x10000)
            mu.mem_write(CODE_BASE, bytes(pack_words(*words)))
            mu.mem_write(DATA_BASE + 0x100, struct.pack('<Q', init_mem))
            for r, v in init_regs.items():
                mu.reg_write(UC_X[r], v)
            mu.reg_write(arm.UC_ARM64_REG_SP, SP_INIT)
            mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)
            mu.emu_start(CODE_BASE, CODE_BASE + 4 * len(words))
            out_regs = {i: mu.reg_read(UC_X[i]) for i in range(31)}
            out_sp = mu.reg_read(arm.UC_ARM64_REG_SP)
            out_nzcv = mu.reg_read(arm.UC_ARM64_REG_NZCV)
            out_mem = struct.unpack('<Q', bytes(mu.mem_read(DATA_BASE + 0x100, 8)))[0]
            return out_regs, out_sp, out_nzcv, out_mem

        edge32 = [
            (0, 0, 1),
            (0, 1, 2),
            (1, 0, 3),
            (0x7FFFFFFF, 0x7FFFFFFF, 0x80000000),
            (0x7FFFFFFF, 0x80000000, 0x12345678),
            (0x80000000, 0x7FFFFFFF, 0xDEADBEEF),
            (0x80000000, 1, 0x42),
            (0xFFFFFFFF, 0xFFFFFFFF, 0),
            (0xFFFFFFFF, 0, 0x55555555),
            (0x00000001, 0xFFFFFFFF, 0xAAAAAAAA),
        ]
        edge64 = [
            (0, 0, 1),
            (0, 1, 2),
            (1, 0, 3),
            ((1 << 63) - 1, (1 << 63) - 1, 1 << 63),
            ((1 << 63) - 1, 1 << 63, 0x1122334455667788),
            (1 << 63, (1 << 63) - 1, 0xCAFEBABE12345678),
            (1 << 63, 1, 0x99),
            ((1 << 64) - 1, (1 << 64) - 1, 0),
            ((1 << 64) - 1, 0, 0xABCDEF0123456789),
        ]

        for sz, pairs in ((2, edge32), (3, edge64)):
            for a_ord in (False, True):
                for l_ord in (False, True):
                    orig = make_cas5(sz, rn=0, rt=1, rm=2, rnew=3, ws=4, a_ord=a_ord, l_ord=l_ord)
                    img = pack_words(*orig)
                    sites = lse_atomic_sites(img, [(0, len(img))])
                    self.assertEqual(len(sites), 1)
                    repl = sites[0][2]
                    for mem_val, exp_val, new_val in pairs:
                        init_mem = mem_val if sz == 3 else (0x5555AAAA00000000 | (mem_val & 0xFFFFFFFF))
                        init_regs = {i: 0x10000 + i for i in range(31)}
                        init_regs[0] = DATA_BASE + 0x100
                        init_regs[1] = 0xBAD0BAD0BAD0BAD0   # dirty upper bits on Rt
                        init_regs[2] = exp_val if sz == 3 else (0xDEAD000000000000 | (exp_val & 0xFFFFFFFF))
                        init_regs[3] = new_val if sz == 3 else (0xBEEF000000000000 | (new_val & 0xFFFFFFFF))
                        init_regs[4] = 0x777788889999AAAA   # Ws sentinel: MUST stay untouched on mismatch, become 0 on match
                        r_orig = run_seq(orig, sz, init_mem, init_regs, 0xA0000000)
                        r_repl = run_seq(repl, sz, init_mem, init_regs, 0xA0000000)
                        self.assertEqual(r_repl, r_orig, f'mismatch sz={sz} a={a_ord} l={l_ord} mem={mem_val:#x} exp={exp_val:#x}')
                        matched = (mem_val == exp_val)
                        if matched:
                            self.assertEqual(r_repl[0][4], 0)
                        else:
                            self.assertEqual(r_repl[0][4], 0x777788889999AAAA)

        # Also test Rm == xzr (31) on both match (mem==0) and mismatch (mem==7)
        for sz in (2, 3):
            orig = make_cas5(sz, rn=0, rt=1, rm=31, rnew=3, ws=4, a_ord=True, l_ord=True)
            img = pack_words(*orig)
            sites = lse_atomic_sites(img, [(0, len(img))])
            self.assertEqual(len(sites), 1)
            repl = sites[0][2]
            for mem_val in (0, 7):
                init_regs = {i: 0x2000 + i for i in range(31)}
                init_regs[0] = DATA_BASE + 0x100
                init_regs[1] = 0xFEEDFACE12345678
                init_regs[3] = 0x99
                init_regs[4] = 0x1122334455667788
                self.assertEqual(run_seq(repl, sz, mem_val, init_regs, 0), run_seq(orig, sz, mem_val, init_regs, 0))

    def test_negative_safety_controls(self):
        # 1. Interior branch targets at +4, +8, +12, +16 must block replacement
        cas = make_cas5(3)
        for delta_words in (2, 3, 4, 5):   # b at offset 0 targeting +8, +12, +16, +20 where loop starts at +4
            img = pack_words(0x14000000 | delta_words, *cas)
            self.assertEqual(lse_atomic_sites(img, [(0, len(img))]), [], f'failed to block branch to +{delta_words*4}')

        # 2. Interior FDE starts at +4, +8, +12, +16 must block replacement
        img = pack_words(*cas)
        for interior_off in (4, 8, 12, 16):
            self.assertEqual(lse_atomic_sites(img, [(0, len(img))], starts_set={interior_off}), [])

        # 3. Register collisions and x18
        bad_reg_cases = [
            dict(rn=0, rt=1, rm=1, rnew=3, ws=4),   # rt == rm
            dict(rn=0, rt=0, rm=2, rnew=3, ws=4),   # rt == rn
            dict(rn=0, rt=1, rm=2, rnew=1, ws=4),   # rt == rnew
            dict(rn=0, rt=1, rm=2, rnew=3, ws=1),   # ws == rt
            dict(rn=0, rt=1, rm=2, rnew=3, ws=2),   # ws == rm
            dict(rn=0, rt=1, rm=2, rnew=3, ws=3),   # ws == rnew
            dict(rn=0, rt=1, rm=2, rnew=3, ws=0),   # ws == rn
            dict(rn=18, rt=1, rm=2, rnew=3, ws=4),  # rn == x18
            dict(rn=0, rt=18, rm=2, rnew=3, ws=4),  # rt == x18
            dict(rn=0, rt=1, rm=18, rnew=3, ws=4),  # rm == x18
            dict(rn=0, rt=1, rm=2, rnew=18, ws=4),  # rnew == x18
            dict(rn=0, rt=1, rm=2, rnew=3, ws=18),  # ws == x18
            dict(rn=0, rt=1, rm=2, rnew=31, ws=4),  # rnew == xzr
        ]
        for kw in bad_reg_cases:
            with self.subTest(kw=kw):
                img = pack_words(*make_cas5(3, rn=kw['rn'], rt=kw['rt'], rm=kw['rm'], rnew=kw['rnew'], ws=kw['ws']))
                self.assertEqual(lse_atomic_sites(img, [(0, len(img))]), [])

        # 4. Wrong branch offsets or condition or byte/halfword size
        bad_shapes = [
            (cas[0], cas[1], enc_b_cond(4, cond=1), cas[3], cas[4]),    # b.ne +16 (not +12)
            (cas[0], cas[1], enc_b_cond(3, cond=0), cas[3], cas[4]),    # b.eq instead of b.ne
            (cas[0], cas[1], cas[2], cas[3], enc_cbnz32(4, -3)),        # cbnz -12 instead of -16
            make_cas5(0),                                               # 8-bit ldaxrb
            make_cas5(1),                                               # 16-bit ldaxrh
        ]
        for words in bad_shapes:
            img = pack_words(*words)
            self.assertEqual(lse_atomic_sites(img, [(0, len(img))]), [])


class TestFastTimerAndFastGateCodegen(unittest.TestCase):
    @staticmethod
    def _rewrite_nro(words):
        raw = make_nro(words)
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / 'input.nro'
            src.write_bytes(raw)
            run = subprocess.run(
                [sys.executable, '-B', str(_PATCH_NSO), str(src), tmp, 'nro0'],
                env=os.environ | {'DM_GAME': '010015100B514000'},
                capture_output=True, text=True,
            )
            if run.returncode:
                raise AssertionError(run.stdout + run.stderr)
            return {f.name: f.read_bytes() for f in Path(tmp).iterdir() if f.name != 'input.nro'}

    def test_four_keys_unchanged_and_gates_tsv_recorded(self):
        words = [
            0xD53BE000,   # 0x100: mrs x0, cntfrq_el0
            0xD53BE012,   # 0x104: mrs x18, cntfrq_el0
            0xD53BE023,   # 0x108: mrs x3, cntpct_el0
            0xD53BE052,   # 0x10c: mrs x18, cntvct_el0
            0xD4000201,   # 0x110: svc #0x10 (GetCurrentProcessorNumber -> fast gate)
            0xD4000241,   # 0x114: svc #0x12 (classic gate)
        ]
        files = self._rewrite_nro(words)
        fx = dict(line[2:].split('\t') for line in files['nro0.fixups.tsv'].decode().splitlines() if line.startswith('# '))
        self.assertEqual({k for k in fx if k.startswith('KEY_') and k.endswith('_IDX')},
                         {'KEY_K18_IDX', 'KEY_KTLS_IDX', 'KEY_KTLR_IDX', 'KEY_KGATE_IDX'})
        gates_rows = [line.split('\t') for line in files['nro0.gates.tsv'].decode().splitlines() if line]
        self.assertEqual(len(gates_rows), 6)
        self.assertEqual([(r[1], int(r[2]), int(r[3], 16)) for r in gates_rows], [
            ('cntfrq', 0, 0x100),
            ('cntfrq', 18, 0x104),
            ('cntpct', 3, 0x108),
            ('cntvct', 18, 0x10C),
            ('svc', 0x10, 0x110),
            ('svc', 0x12, 0x114),
        ])

    @unittest.skipUnless(HAS_UNICORN, 'unicorn not installed')
    def test_unicorn_fast_timers_and_fast_gates_all_target_regs(self):
        # Cover every special destination register for cntfrq/cntpct/cntvct: x0, x3, x16, x17, x18, x29, x30, xzr
        # Plus svc #0x10 (fast gate) and svc #0x12 (classic gate)
        sites = [
            (0x100, 0xD53BE000, 'cntfrq', 0),
            (0x104, 0xD53BE010, 'cntfrq', 16),
            (0x108, 0xD53BE011, 'cntfrq', 17),
            (0x10C, 0xD53BE012, 'cntfrq', 18),
            (0x110, 0xD53BE01D, 'cntfrq', 29),
            (0x114, 0xD53BE01E, 'cntfrq', 30),
            (0x118, 0xD53BE01F, 'cntfrq', 31),
            (0x11C, 0xD53BE023, 'cntpct', 3),
            (0x120, 0xD53BE030, 'cntpct', 16),
            (0x124, 0xD53BE032, 'cntpct', 18),
            (0x128, 0xD53BE051, 'cntvct', 17),
            (0x12C, 0xD53BE05D, 'cntvct', 29),
            (0x130, 0xD53BE05E, 'cntvct', 30),
            (0x134, 0xD4000201, 'svc', 0x10),
            (0x138, 0xD4000241, 'svc', 0x12),
        ]
        files = self._rewrite_nro([w for _, w, _, _ in sites])
        code = files['nro0.patched.bin']
        fx = dict(line[2:].split('\t') for line in files['nro0.fixups.tsv'].decode().splitlines() if line.startswith('# '))
        key_page = int(fx['KEY_PAGE_OFF'], 16)
        key_idx = {k: int(fx[f'KEY_{k}_IDX']) for k in KEY_INDEX}

        IMG_BASE = 0x100000
        TSD_BASE = 0x200000
        STK_BASE = 0x300000
        STB_BASE = 0x400000   # 16 KiB aligned
        SLOT_K = 73
        KGATE_PTR = STB_BASE + 16 * SLOT_K
        FAST_GATE_PTR = STB_BASE + 0x4000 + 16 * SLOT_K
        FAST_CNTFRQ = STB_BASE + 0x8000
        FAST_CNTPCT = STB_BASE + 0x8004
        VAL_FRQ = 19200000
        VAL_PCT = 0x1122334455667788
        VAL_CORE = 2
        VAL_SVC12 = 0x5E

        # Assemble tiny mock host trampolines at STB_BASE:
        #   FAST_CNTFRQ (+0x8000): movz/movk x16, #VAL_FRQ; ret
        #   FAST_CNTPCT (+0x8004): b +0x10 -> mov x16, #VAL_PCT; ret (after verifying x16 == KGATE_PTR via hook)
        #   FAST_GATE_PTR: movz x0, #VAL_CORE; ret
        #   KGATE_PTR:     movz x0, #VAL_SVC12; ret
        img_map_sz = ((len(code) + 0xFFFF) & ~0xFFFF) + 0x10000

        def run_one(site_off, kind, arg):
            mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
            mu.mem_map(IMG_BASE, img_map_sz)
            mu.mem_map(TSD_BASE, 0x10000)
            mu.mem_map(STK_BASE, 0x10000)
            mu.mem_map(STB_BASE, 0x10000)
            mu.mem_write(IMG_BASE, code)
            for k, idx in key_idx.items():
                mu.mem_write(IMG_BASE + key_page + 8 * idx, struct.pack('<Q', SLOT[k]))
            mu.mem_write(TSD_BASE + SLOT['K18'], struct.pack('<Q', 0x5151))
            mu.mem_write(TSD_BASE + SLOT['KGATE'], struct.pack('<Q', KGATE_PTR))
            # Put RET at all 4 stub entries and intercept via code hook
            mu.mem_write(KGATE_PTR, struct.pack('<I', RET))
            mu.mem_write(FAST_GATE_PTR, struct.pack('<I', RET))
            mu.mem_write(FAST_CNTFRQ, struct.pack('<I', RET))
            mu.mem_write(FAST_CNTPCT, struct.pack('<I', RET))

            hits = []

            def on_stub(u, address, size, user_data):
                hits.append((address, u.reg_read(arm.UC_ARM64_REG_X16), u.reg_read(arm.UC_ARM64_REG_SP)))
                if address == FAST_CNTFRQ:
                    u.reg_write(arm.UC_ARM64_REG_X16, VAL_FRQ)
                elif address == FAST_CNTPCT:
                    u.reg_write(arm.UC_ARM64_REG_X16, VAL_PCT)
                elif address == FAST_GATE_PTR:
                    u.reg_write(arm.UC_ARM64_REG_X0, VAL_CORE)
                elif address == KGATE_PTR:
                    u.reg_write(arm.UC_ARM64_REG_X0, VAL_SVC12)

            mu.hook_add(uc.UC_HOOK_CODE, on_stub, begin=STB_BASE, end=STB_BASE + 0x9000)
            sp0 = STK_BASE + 0x8000
            nzcv0 = 0x60000000
            for i in range(31):
                mu.reg_write(UC_X[i], 0xAAA0 + i)
            mu.reg_write(arm.UC_ARM64_REG_X18, 0xBEEF)
            mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
            mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, TSD_BASE)
            mu.reg_write(arm.UC_ARM64_REG_NZCV, nzcv0)

            mu.emu_start(IMG_BASE + site_off, IMG_BASE + site_off + 4)

            self.assertEqual(len(hits), 1)
            hit_addr, hit_x16, hit_sp = hits[0]
            self.assertEqual(hit_sp % 16, 0)
            self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_SP), sp0)
            self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_NZCV), nzcv0)
            self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X18), 0xBEEF)
            got_k18 = struct.unpack('<Q', bytes(mu.mem_read(TSD_BASE + SLOT['K18'], 8)))[0]

            if kind == 'cntfrq':
                self.assertEqual(hit_addr, FAST_CNTFRQ)
                self.assertEqual(hit_x16, KGATE_PTR)
                want_val = VAL_FRQ
            elif kind in ('cntpct', 'cntvct'):
                self.assertEqual(hit_addr, FAST_CNTPCT)
                self.assertEqual(hit_x16, KGATE_PTR)
                want_val = VAL_PCT
            elif kind == 'svc' and arg == 0x10:
                self.assertEqual(hit_addr, FAST_GATE_PTR)
                self.assertEqual(hit_x16, (0 << 24) | 0x10)
                want_val = VAL_CORE
            else:
                self.assertEqual(hit_addr, KGATE_PTR)
                want_val = VAL_SVC12

            changed = set()
            if kind == 'svc':
                self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X0), want_val)
                self.assertEqual(got_k18, 0x5151)
                changed.add(0)
            elif arg == 18:
                self.assertEqual(got_k18, want_val)
            elif arg == 31:
                self.assertEqual(got_k18, 0x5151)
            else:
                self.assertEqual(mu.reg_read(UC_X[arg]), want_val)
                self.assertEqual(got_k18, 0x5151)
                changed.add(arg)

            for i in range(31):
                if i != 18 and i not in changed:
                    self.assertEqual(mu.reg_read(UC_X[i]), 0xAAA0 + i, f'clobbered x{i}')

        for off, _, kind, arg in sites:
            with self.subTest(off=hex(off), kind=kind, arg=arg):
                run_one(off, kind, arg)

    @unittest.skipUnless(HAS_UNICORN, 'unicorn not installed')
    def test_site_obs_fast_gate_preserves_regs_and_replays_insn(self):
        _SCOPE['patch'].clear(); _SCOPE['fix'].clear(); _SCOPE['gates'].clear()
        oid = 23 | (16 << 8)   # OBS_REGION_GOT with param=16 (tests upper bits + x16 transparency)
        orig_word = 0x91000400   # add x0, x0, #1
        site_obs(0x1000, oid, orig_word)
        code = bytes(_SCOPE['patch'])

        mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        for base in (0, PATCH_BASE, KEY_PAGE, TSD, STACK, STUB_BASE):
            mu.mem_map(base, 0x10000)
        mu.mem_write(PATCH_BASE, code)
        for k, idx in KEY_INDEX.items():
            mu.mem_write(KEY_PAGE + 8 * idx, struct.pack('<Q', SLOT[k]))
        kslot = 19
        kgate = STUB_BASE + 16 * kslot
        fast_gate = STUB_BASE + 0x4000 + 16 * kslot
        mu.mem_write(TSD + SLOT['KGATE'], struct.pack('<Q', kgate))
        mu.mem_write(fast_gate, struct.pack('<I', RET))

        seen = []

        def on_fast(u, address, size, user_data):
            seen.append((address, u.reg_read(arm.UC_ARM64_REG_X16)))
            # Verify guest_x16/x17/x29/x30 were saved at [sp+0..24]
            sp = u.reg_read(arm.UC_ARM64_REG_SP)
            s16, s17, s29, s30 = struct.unpack('<4Q', bytes(u.mem_read(sp, 32)))
            self.assertEqual((s16, s17, s29, s30), (0x5010, 0x5011, 0x501D, 0x501E))

        mu.hook_add(uc.UC_HOOK_CODE, on_fast, begin=fast_gate, end=fast_gate + 4)
        for i in range(31):
            mu.reg_write(UC_X[i], 0x5000 + i)
        mu.reg_write(arm.UC_ARM64_REG_SP, STACK + 0x8000)
        mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, TSD)
        mu.emu_start(PATCH_BASE, 0x1004)

        self.assertEqual(seen, [(fast_gate, (3 << 24) | oid)])
        self.assertEqual(mu.reg_read(UC_X[0]), 0x5001)   # original add x0, x0, #1 replayed!
        self.assertEqual(mu.reg_read(UC_X[16]), 0x5010)
        self.assertEqual(mu.reg_read(UC_X[17]), 0x5011)
        self.assertEqual(mu.reg_read(UC_X[29]), 0x501D)
        self.assertEqual(mu.reg_read(UC_X[30]), 0x501E)
        self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_SP), STACK + 0x8000)


if __name__ == '__main__':
    unittest.main()
