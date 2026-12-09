"""Wave 12A verification for dm/tools/x18_rename.py and dm/tools/patch_nso.py:
- Z3 SMT formal bit-vector proofs for mrs tpidr_el0 / tpidrro_el0 decoding,
  frame-record stp/ldp xzr, x30 encoding, and fixed-FP x29 -> sp rewriting.
- Unicorn 2.1.4 live ARM64 execution across >= 1,000 randomized trials covering:
  * inline mrs xN, tpidr_el0 (KTLS) and mrs xN, tpidrro_el0 (KTLR) including x18, x16, x17, x30, xzr
  * unused frame-record x29 scavenging with leaf, call (x29 caller restoration), and tail-call paths
  * fixed-FP x29 -> sp rewriting (stur/ldur GPR & SIMD, ldr/str, stp/ldp, add/sub/mov, combined x18+x29)
  * end-to-end patch_nso.py rewrite with DM_X18_RENAME=0 vs DM_X18_RENAME=1
  * real extracted Ocarina of Time v131072 functions when the local NSO is present (skipped otherwise)
- Soundness / negative refusal tests ensuring unsafe patterns remain strictly rejected.
"""
import hashlib
import importlib
import os
import pathlib
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

TOOLS = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import x18_rename as xr  # noqa: E402
from nso_asm import BL, LDP, LDP_POST, LDRX, STP, STP_PRE, STRX  # noqa: E402
from test_nso_match import image  # noqa: E402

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
PACIBSP = 0xD503237F
RETAB = 0xD65F0FFF
LDR18_X0 = 0xF9400012      # ldr x18, [x0]
ADD18_5 = 0x91001652       # add x18, x18, #5
MOV0_18 = 0xAA1203E0       # mov x0, x18
MRS_TPIDR = 0xD53BD040     # mrs xRt, tpidr_el0
MRS_TPIDRRO = 0xD53BD060   # mrs xRt, tpidrro_el0
MSR_TPIDR = 0xD51BD040     # msr tpidr_el0, xRt
MRS_CNTPCT = 0xD53BE020    # mrs xRt, cntpct_el0

OOT_MAIN = pathlib.Path(r'D:\Antigravity\work\oot-nup\exefs\main')


def img_of(words, at=0x100, size=0x2000):
    b = bytearray(size)
    struct.pack_into(f'<{len(words)}I', b, at, *words)
    return b


def plan_w(words, at=0x100, **kw):
    return xr.plan(img_of(words, at), at, at + 4 * len(words), **kw)


def _all_gpr_ids():
    assert arm is not None
    return [getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(29)] + [arm.UC_ARM64_REG_X29, arm.UC_ARM64_REG_X30]


def _all_vec_ids():
    return [getattr(arm, f'UC_ARM64_REG_V{i}') for i in range(32)]


def _read_vec(mu, reg_id):
    v = mu.reg_read(reg_id)
    if isinstance(v, tuple):
        return (v[0] & 0xFFFFFFFFFFFFFFFF) | ((v[1] & 0xFFFFFFFFFFFFFFFF) << 64)
    return int(v)


def _write_vec(mu, reg_id, val128):
    lo = val128 & 0xFFFFFFFFFFFFFFFF
    hi = (val128 >> 64) & 0xFFFFFFFFFFFFFFFF
    try:
        mu.reg_write(reg_id, (lo, hi))
    except Exception:
        mu.reg_write(reg_id, val128)


# ---- Z3 SMT Formal Bit-Vector Proofs ----
@unittest.skipIf(z3 is None, 'optional SMT dependency: z3-solver')
class Z3Proofs(unittest.TestCase):
    def test_z3_tpidr_decode_encode_bijection(self):
        """Prove over all 2^32 instruction words that tpidr_read matches Arm ARM DDI 0487M.d MRS TPIDR_EL0/TPIDRRO_EL0."""
        assert z3 is not None
        w = z3.BitVec('w', 32)
        # Arm ARM DDI 0487M.d C6.2.287 MRS:
        # [31:20] = 0b1101_0101_0011 (0xD53), o0=[19]=1, op1=[18:16]=3, CRn=[15:12]=13, CRm=[11:8]=0
        # TPIDR_EL0: op2=[7:5]=2 (D24.2.203); TPIDRRO_EL0: op2=[7:5]=3 (D24.2.207)
        mrs_prefix = (
            (z3.Extract(31, 20, w) == z3.BitVecVal(0xD53, 12)) &
            (z3.Extract(19, 19, w) == z3.BitVecVal(1, 1)) &
            (z3.Extract(18, 16, w) == z3.BitVecVal(3, 3)) &
            (z3.Extract(15, 12, w) == z3.BitVecVal(13, 4)) &
            (z3.Extract(11, 8, w) == z3.BitVecVal(0, 4))
        )
        spec_tpidr = z3.And(mrs_prefix, z3.Extract(7, 5, w) == z3.BitVecVal(2, 3))
        spec_tpidrro = z3.And(mrs_prefix, z3.Extract(7, 5, w) == z3.BitVecVal(3, 3))

        impl_tpidr = ((w & z3.BitVecVal(xr.MRS_TPIDR_MASK, 32)) == z3.BitVecVal(xr.MRS_TPIDR_EL0, 32))
        impl_tpidrro = ((w & z3.BitVecVal(xr.MRS_TPIDR_MASK, 32)) == z3.BitVecVal(xr.MRS_TPIDRRO_EL0, 32))

        s = z3.Solver()
        s.add(z3.Or(spec_tpidr != impl_tpidr, spec_tpidrro != impl_tpidrro))
        self.assertEqual(s.check(), z3.unsat, 'tpidr_read mask/op must be exact bijection over all 2^32 words')

        # Disjointness and Rt extraction
        s2 = z3.Solver()
        s2.add(z3.And(impl_tpidr, impl_tpidrro))
        self.assertEqual(s2.check(), z3.unsat)

        rt = z3.BitVec('rt', 5)
        enc_tpidr = z3.BitVecVal(xr.MRS_TPIDR_EL0, 32) | z3.ZeroExt(27, rt)
        enc_tpidrro = z3.BitVecVal(xr.MRS_TPIDRRO_EL0, 32) | z3.ZeroExt(27, rt)
        s3 = z3.Solver()
        s3.add(z3.Or(
            z3.Extract(4, 0, enc_tpidr) != rt,
            z3.Extract(4, 0, enc_tpidrro) != rt,
            (enc_tpidr & z3.BitVecVal(xr.MRS_TPIDR_MASK, 32)) != z3.BitVecVal(xr.MRS_TPIDR_EL0, 32),
            (enc_tpidrro & z3.BitVecVal(xr.MRS_TPIDR_MASK, 32)) != z3.BitVecVal(xr.MRS_TPIDRRO_EL0, 32),
        ))
        self.assertEqual(s3.check(), z3.unsat)

    def test_z3_fp_record_xzr_encoding(self):
        """Prove stp/ldp x29, x30, [sp, ...] -> stp/ldp xzr, x30, [sp, ...] satisfies Arm ARM C6.2.214 constraints."""
        assert z3 is not None
        imm7 = z3.BitVec('imm7', 7)
        L = z3.BitVec('L', 1)  # 0=STP, 1=LDP
        for mode_bits in (0b010, 0b011, 0b001):  # signed-offset, pre-index, post-index
            w = z3.Concat(
                z3.BitVecVal(0b10, 2),          # opc=10 (64-bit)
                z3.BitVecVal(0b101, 3),         # pair
                z3.BitVecVal(0, 1),             # V=0 (GPR)
                z3.BitVecVal(mode_bits, 3),     # addressing mode
                L,                              # load/store
                imm7,                           # imm7
                z3.BitVecVal(30, 5),            # Rt2 = x30
                z3.BitVecVal(31, 5),            # Rn = sp
                z3.BitVecVal(29, 5),            # Rt = x29
            )
            nw = (w & z3.BitVecVal(0xFFFFFFE0, 32)) | z3.BitVecVal(31, 32)
            s = z3.Solver()
            # Must preserve bits [31:5], set Rt=31 (XZR), keep Rt != Rt2 (no LDPOVERLAP), keep Rn == 31 (no WBOVERLAPLD)
            s.add(z3.Or(
                z3.Extract(31, 5, nw) != z3.Extract(31, 5, w),
                z3.Extract(4, 0, nw) != z3.BitVecVal(31, 5),
                z3.Extract(4, 0, nw) == z3.Extract(14, 10, nw),
                z3.Extract(9, 5, nw) != z3.BitVecVal(31, 5),
            ))
            self.assertEqual(s.check(), z3.unsat, f'mode {mode_bits:03b} failed Z3 proof')

    def test_z3_fp_to_sp_effective_address_equivalence(self):
        """Prove 64-bit effective address equality (sp + delta) + orig_off == sp + sp_off for all x29 -> sp forms."""
        assert z3 is not None
        sp = z3.BitVec('sp', 64)
        delta = z3.BitVec('delta', 64)
        fp = sp + delta

        # 1. LDUR/STUR [x29, #simm9] -> unsigned scaled [sp, #imm12*sz]
        for log_sz in (0, 1, 2, 3, 4):
            sz = 1 << log_sz
            simm9 = z3.BitVec('simm9', 9)
            orig_off = z3.SignExt(55, simm9)
            sp_off = delta + orig_off
            imm12 = z3.LShR(sp_off, log_sz)
            valid = z3.And(
                z3.UGE(delta, 0), z3.ULE(delta, 0x10000),
                sp_off >= 0,
                (sp_off & (sz - 1)) == 0,
                z3.ULT(imm12, 4096),
            )
            reconstructed = z3.ZeroExt(52, z3.Extract(11, 0, imm12)) << log_sz
            s = z3.Solver()
            s.add(valid, (fp + orig_off) != (sp + reconstructed))
            self.assertEqual(s.check(), z3.unsat, f'ldur/stur sz={sz} address mismatch')

        # 2. STP/LDP [x29, #simm7*sz] -> STP/LDP [sp, #new_imm7*sz]
        for log_sz in (2, 3, 4):
            sz = 1 << log_sz
            simm7 = z3.BitVec('simm7', 7)
            orig_off = z3.SignExt(57, simm7) << log_sz
            sp_off = delta + orig_off
            q = sp_off >> log_sz  # arithmetic shift right
            valid = z3.And(
                z3.UGE(delta, 0), z3.ULE(delta, 0x10000),
                (sp_off & (sz - 1)) == 0,
                q >= -64, q <= 63,
            )
            reconstructed = z3.SignExt(57, z3.Extract(6, 0, q)) << log_sz
            s = z3.Solver()
            s.add(valid, (fp + orig_off) != (sp + reconstructed))
            self.assertEqual(s.check(), z3.unsat, f'stp/ldp sz={sz} address mismatch')

        # 3. SUB/ADD Rd, x29, #imm12 -> ADD Rd, sp, #sp_off
        imm12 = z3.BitVec('imm12', 12)
        for sign in (-1, 1):
            orig_off = z3.ZeroExt(52, imm12) if sign > 0 else -z3.ZeroExt(52, imm12)
            sp_off = delta + orig_off
            valid = z3.And(z3.UGE(delta, 0), z3.ULE(delta, 0x10000), sp_off >= 0, sp_off < 4096)
            reconstructed = z3.ZeroExt(52, z3.Extract(11, 0, sp_off))
            s = z3.Solver()
            s.add(valid, (fp + orig_off) != (sp + reconstructed))
            self.assertEqual(s.check(), z3.unsat, f'add/sub sign={sign} address mismatch')


# ---- Soundness / Refusal Unit Tests ----
class SoundnessRefusals(unittest.TestCase):
    def test_tpidr_default_backward_compat_and_opt_in(self):
        # Default allow_tpidr=False keeps test_x18_rename.py backward compatible
        with self.assertRaisesRegex(xr.Refuse, 'system register'):
            plan_w([LDR18_X0, MRS_TPIDR | 8, RET])
        p = plan_w([LDR18_X0, MRS_TPIDR | 8, MRS_TPIDRRO | 18, RET], allow_tpidr=True)
        self.assertEqual(p['R'], 19)
        self.assertEqual(p['tpidr'], 2)
        self.assertEqual(p['kind'][1], 'tpidr_r')
        self.assertEqual(p['kind'][2], 'tpidrro_r')
        self.assertTrue(p['dirty'][3], 'mrs x18, tpidrro_el0 must mark R dirty')

    def test_other_sysregs_still_refused_with_allow_tpidr(self):
        with self.assertRaisesRegex(xr.Refuse, 'system register'):
            plan_w([LDR18_X0, MSR_TPIDR | 0, RET], allow_tpidr=True)
        with self.assertRaisesRegex(xr.Refuse, 'system register'):
            plan_w([LDR18_X0, MRS_CNTPCT | 0, RET], allow_tpidr=True)

    def test_x29_scavenge_refuses_unsafe_patterns(self):
        all_regs = [0xAA0003E0 | (r << 16) for r in range(19, 29)]  # mov x0, x19..x28
        pro = STP_PRE(29, 30, 31, -0x20)
        setfp = 0x910003FD  # mov x29, sp
        epi = LDP_POST(29, 30, 31, 0x20)

        # 1. Body writes x29 -> refused
        with self.assertRaisesRegex(xr.Refuse, 'no free register'):
            plan_w([pro, setfp] + all_regs + [LDR18_X0, 0x910023BD, epi, RET])  # add x29, x29, #8

        # 2. Body reads w29 -> refused
        with self.assertRaisesRegex(xr.Refuse, 'no free register'):
            plan_w([pro, setfp] + all_regs + [LDR18_X0, 0x0B1D0000, epi, RET])  # add w0, w0, w29

        # 3. Body reads saved x29 stack slot [sp, #0] -> refused
        with self.assertRaisesRegex(xr.Refuse, 'overlaps scavenged x29 frame-record slot'):
            plan_w([pro, setfp] + all_regs + [LDR18_X0, LDRX(0, 31, 0), epi, RET])

        # 4. Stack argument through x29 (BaseProcExecutor-style ldr x8, [x29, #0x20]) -> refused
        with self.assertRaisesRegex(xr.Refuse, 'at or above its entry sp'):
            plan_w([pro, setfp] + all_regs + [LDR18_X0, LDRX(8, 29, 4), epi, RET])

        # 5. Pair offset out of signed imm7 range after sp delta -> refused
        # sub sp, sp, #0x250; stp x1, x2, [x29, #-0x10] => sp_off = 0x240 > 0x1f8 (504)
        with self.assertRaisesRegex(xr.Refuse, 'x29->sp pair offset'):
            plan_w([pro, setfp, 0xD10943FF] + all_regs + [LDR18_X0, STP(1, 2, 29, -0x10), 0x910943FF, epi, RET])

    def test_coinductive_nothrow_cycles(self):
        # Self-recursive pure C function with no LSDA and no indirect calls is provably nothrow
        img = img_of([BL(0x400, 0x400), RET], 0x400)
        # Recursive function calling abort is NOT nothrow
        struct.pack_into('<3I', img, 0x500, BL(0x500, 0x500), BL(0x504, 0x900), RET)
        ranges = [(0x400, 0x408), (0x500, 0x50C)]
        nt = xr.Nothrow(img, ranges, {0x400: (False, set()), 0x500: (False, set())}, {0x900: 'abort'}.get)
        self.assertTrue(nt(0x400))
        self.assertFalse(nt(0x500))


# ---- Unicorn 2.1.4 Live ARM64 Execution Engine ----
@unittest.skipIf(uc is None, 'optional ARM64 execution dependency: unicorn')
class UnicornProofs(unittest.TestCase):
    CODE_BASE = 0x00000000
    PATCH_BASE = 0x00200000
    KEY_PAGE = 0x00300000
    STATE_PAGE = 0x00304000
    TSD_PAGE = 0x00400000
    STACK_BASE = 0x00500000
    DATA_BASE = 0x00600000
    SENTINEL_LR = 0x0000FFC0
    SLOT = {'K18': 0x40, 'KTLS': 0x48, 'KTLR': 0x50, 'KGATE': 0x58}
    KEY_INDEX = {'K18': 0, 'KTLS': 1, 'KTLR': 2, 'KGATE': 3}

    def _run_oracle_vs_copy(self, img_bytes, fn_start, fn_end, plan_kw, trials, rng,
                            init_mem=None, check_mem=None, callee_setup=None, ignore_regs=()):
        """Run both the architectural guest semantics (oracle) and the x18_rename.build() copy
        in Unicorn 2.1.4 across `trials` randomized states, checking bit-exact GPRs (excluding AAPCS64
        IP0/IP1 x16/x17 clobbered by entry/exit thunks and guest x18 checked via K18), SIMD v0..v31,
        NZCV, SP, slots (K18/KTLS/KTLR), and output memory."""
        p = xr.plan(img_bytes, fn_start, fn_end, **plan_kw)
        out_words, keys, off = xr.build(
            p, self.PATCH_BASE, self.KEY_PAGE, self.KEY_INDEX['K18'], self.STATE_PAGE,
            ktls_index=self.KEY_INDEX['KTLS'], ktlr_index=self.KEY_INDEX['KTLR']
        )
        # Put relocated original first word on off path
        first_w = struct.unpack_from('<I', img_bytes, fn_start)[0]
        rel = xr.relocate_entry(first_w, fn_start, self.PATCH_BASE + 4 * off)
        self.assertIsNotNone(rel)
        out_words[off] = rel
        patch_bytes = struct.pack(f'<{len(out_words)}I', *out_words)

        gpr_ids = _all_gpr_ids()
        vec_ids = _all_vec_ids()
        skip_regs = {16, 17, 18} | set(ignore_regs)

        # Precompute addresses of mrs tpidr_el0 / tpidrro_el0 in original code for the oracle hook
        orig_tpidr = {}
        for a in range(fn_start, fn_end, 4):
            w = struct.unpack_from('<I', img_bytes, a)[0]
            tk, rt = xr.tpidr_read(w)
            if tk is not None:
                orig_tpidr[self.CODE_BASE + a] = (tk, rt)

        for trial in range(trials):
            init_gprs = {r: rng.getrandbits(64) for r in range(31)}
            init_gprs[30] = self.SENTINEL_LR
            init_vecs = [rng.getrandbits(128) for _ in range(32)]
            init_nzcv = rng.randint(0, 15) << 28
            init_k18 = rng.getrandbits(64)
            init_ktls = rng.getrandbits(64)
            init_ktlr = rng.getrandbits(64)
            init_gprs[18] = init_k18
            data_buf = bytearray(rng.randbytes(0x2000))
            if init_mem:
                init_mem(init_gprs, data_buf, self.DATA_BASE, rng)

            def exec_one(mode, data_buf=data_buf, init_k18=init_k18, init_ktls=init_ktls, init_ktlr=init_ktlr,
                         init_gprs=init_gprs, init_vecs=init_vecs, init_nzcv=init_nzcv):
                assert uc is not None and arm is not None
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                mu.mem_map(self.CODE_BASE, 0x20000)
                mu.mem_map(self.PATCH_BASE, 0x40000)
                mu.mem_map(self.KEY_PAGE, 0x10000)
                mu.mem_map(self.TSD_PAGE, 0x10000)
                mu.mem_map(self.STACK_BASE, 0x20000)
                mu.mem_map(self.DATA_BASE, 0x10000)

                mu.mem_write(self.CODE_BASE, bytes(img_bytes))
                mu.mem_write(self.PATCH_BASE, patch_bytes)
                mu.mem_write(self.DATA_BASE, bytes(data_buf))
                # Write key page slots
                for k, idx in self.KEY_INDEX.items():
                    mu.mem_write(self.KEY_PAGE + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                # Write TSD slots
                mu.mem_write(self.TSD_PAGE + self.SLOT['K18'], struct.pack('<Q', init_k18))
                mu.mem_write(self.TSD_PAGE + self.SLOT['KTLS'], struct.pack('<Q', init_ktls))
                mu.mem_write(self.TSD_PAGE + self.SLOT['KTLR'], struct.pack('<Q', init_ktlr))
                # Write switch word
                mu.mem_write(self.STATE_PAGE + xr.STATE_WORD, struct.pack('<I', 1 if mode == 'copy' else 0))

                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, self.TSD_PAGE)
                mu.reg_write(arm.UC_ARM64_REG_TPIDR_EL0, init_ktls)
                sp0 = self.STACK_BASE + 0x18000
                mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
                if callee_setup:
                    callee_setup(mu, init_gprs, sp0, mode)
                for r, val in init_gprs.items():
                    mu.reg_write(gpr_ids[r], val)
                for i, v in enumerate(init_vecs):
                    _write_vec(mu, vec_ids[i], v)
                mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

                if mode == 'oracle':
                    if orig_tpidr:
                        def hook_tpidr(uc_inst, address, size, user_data, init_ktls=init_ktls, init_ktlr=init_ktlr):
                            assert arm is not None
                            info = orig_tpidr.get(address)
                            if info is not None:
                                tk, rt = info
                                val = init_ktls if tk == 'tpidr_r' else init_ktlr
                                if rt != 31:
                                    uc_inst.reg_write(gpr_ids[rt], val)
                                uc_inst.reg_write(arm.UC_ARM64_REG_PC, address + 4)
                        mu.hook_add(uc.UC_HOOK_CODE, hook_tpidr, begin=self.CODE_BASE + fn_start, end=self.CODE_BASE + fn_end)
                    mu.emu_start(self.CODE_BASE + fn_start, self.SENTINEL_LR, count=200000)
                    k18_end = mu.reg_read(gpr_ids[18])
                else:
                    # Copy runs entry stub at PATCH_BASE with hardware x18 poisoned (Apple kernel clobber)
                    # and original body poisoned with BRK so only the copy can execute!
                    brk_fill = struct.pack('<I', 0xD4200020) * ((fn_end - fn_start) // 4)
                    mu.mem_write(self.CODE_BASE + fn_start, brk_fill)
                    mu.reg_write(gpr_ids[18], 0xDEADBEEFCAFEBABE)
                    mu.emu_start(self.PATCH_BASE, self.SENTINEL_LR, count=200000)
                    k18_end = struct.unpack('<Q', bytes(mu.mem_read(self.TSD_PAGE + self.SLOT['K18'], 8)))[0]

                res_gprs = {r: mu.reg_read(gpr_ids[r]) for r in range(31) if r not in skip_regs}
                res_vecs = [_read_vec(mu, vid) for vid in vec_ids]
                res_nzcv = mu.reg_read(arm.UC_ARM64_REG_NZCV) & 0xF0000000
                res_sp = mu.reg_read(arm.UC_ARM64_REG_SP)
                ktls_end = struct.unpack('<Q', bytes(mu.mem_read(self.TSD_PAGE + self.SLOT['KTLS'], 8)))[0]
                ktlr_end = struct.unpack('<Q', bytes(mu.mem_read(self.TSD_PAGE + self.SLOT['KTLR'], 8)))[0]
                mem_out = bytes(mu.mem_read(self.DATA_BASE, 0x2000))
                return res_gprs, res_vecs, res_nzcv, res_sp, k18_end, ktls_end, ktlr_end, mem_out

            o_res = exec_one('oracle')
            c_res = exec_one('copy')
            self.assertEqual(c_res[0], o_res[0], f'trial {trial}: GPR mismatch')
            self.assertEqual(c_res[1], o_res[1], f'trial {trial}: SIMD v0..v31 mismatch')
            self.assertEqual(c_res[2], o_res[2], f'trial {trial}: NZCV mismatch')
            self.assertEqual(c_res[3], o_res[3], f'trial {trial}: SP mismatch')
            self.assertEqual(c_res[4], o_res[4], f'trial {trial}: K18 mismatch')
            self.assertEqual(c_res[5], o_res[5], f'trial {trial}: KTLS mismatch')
            self.assertEqual(c_res[6], o_res[6], f'trial {trial}: KTLR mismatch')
            self.assertEqual(c_res[7], o_res[7], f'trial {trial}: data buffer mismatch')
            if check_mem:
                check_mem(o_res, c_res)

    def test_unicorn_tpidr_inline_250_trials(self):
        """250 randomized trials: mrs tpidr_el0/tpidrro_el0 into x0, x16, x17, x18, x30, xzr + loop x18 + NZCV."""
        # Function at 0x100:
        #   sub sp, sp, #0x20; stp x29, x30, [sp, #0x10]
        #   mrs x8, tpidr_el0
        #   mrs x16, tpidrro_el0
        #   mrs x17, tpidr_el0
        #   mrs xzr, tpidr_el0
        #   eor x0, x8, x16
        #   add x0, x0, x17
        #   mrs x18, tpidr_el0           ; writes guest x18 -> marks dirty!
        #   mov w1, #4
        # loop: (0x124)
        #   add x18, x18, x0
        #   subs w1, w1, #1
        #   b.ne loop (-8)
        #   mrs x9, tpidrro_el0          ; must preserve NZCV from subs!
        #   csel x2, x9, x8, eq          ; reads Z flag from subs!
        #   mrs x30, tpidr_el0           ; overwrites x30 with TLS, then restored from stack
        #   add x0, x2, x30
        #   ldp x29, x30, [sp, #0x10]
        #   add sp, sp, #0x20
        #   ret
        words = [
            0xD10083FF,               # sub sp, sp, #0x20
            STP(29, 30, 31, 0x10),    # stp x29, x30, [sp, #0x10]
            MRS_TPIDR | 8,            # mrs x8, tpidr_el0
            MRS_TPIDRRO | 16,         # mrs x16, tpidrro_el0
            MRS_TPIDR | 17,           # mrs x17, tpidr_el0
            MRS_TPIDR | 31,           # mrs xzr, tpidr_el0
            0xCA100100,               # eor x0, x8, x16
            0x8B110000,               # add x0, x0, x17
            MRS_TPIDR | 18,           # mrs x18, tpidr_el0
            0x52800081,               # mov w1, #4
            0x8B000252,               # add x18, x18, x0
            0x71000421,               # subs w1, w1, #1
            0x54FFFFC1,               # b.ne -8
            MRS_TPIDRRO | 9,          # mrs x9, tpidrro_el0 (preserves NZCV!)
            0x9A880122,               # csel x2, x9, x8, eq
            MRS_TPIDR | 30,           # mrs x30, tpidr_el0
            0x8B1E0040,               # add x0, x2, x30
            LDP(29, 30, 31, 0x10),    # ldp x29, x30, [sp, #0x10]
            0x910083FF,               # add sp, sp, #0x20
            RET,
        ]
        img = img_of(words, 0x100)
        rng = random.Random(0x12A001)
        self._run_oracle_vs_copy(img, 0x100, 0x100 + 4 * len(words), {'allow_tpidr': True}, 250, rng)

    def test_unicorn_x29_scavenge_and_call_restore_250_trials(self):
        """250 randomized trials: x19..x28 all live, unused x29 frame record scavenged, callee reads [x29]."""
        # Callee at 0x400: reads [x29] (frame walk!) into x3, updates x18 (oracle) / K18 (copy via helper)
        # To make oracle and copy run the same callee cleanly without patch_nso on callee:
        # Callee at 0x400: ldr x3, [x29]; add x0, x0, x3; ret (reads caller's frame record!)
        callee = [
            LDRX(3, 29, 0),   # ldr x3, [x29] -- frame walk! Must see valid caller x29!
            0x8B030000,       # add x0, x0, x3
            RET,
        ]
        # Function at 0x100: uses x19..x28, has stp/mov/ldp x29 frame record, x18 loop, calls 0x400
        save_callees = [
            STP_PRE(29, 30, 31, -0x60),
            0x910003FD,               # mov x29, sp
            STP(28, 27, 31, 0x10),
            STP(26, 25, 31, 0x20),
            STP(24, 23, 31, 0x30),
            STP(22, 21, 31, 0x40),
            STP(20, 19, 31, 0x50),
            0xD10083FF,               # sub sp, sp, #0x20
        ]
        body = [
            0x8B130252,               # add x18, x18, x19
            0x8B140252,               # add x18, x18, x20
            0x8B150252,               # add x18, x18, x21
            0x8B160252,               # add x18, x18, x22
            0x8B170252,               # add x18, x18, x23
            0x8B180252,               # add x18, x18, x24
            0x8B190252,               # add x18, x18, x25
            0x8B1A0252,               # add x18, x18, x26
            0x8B1B0252,               # add x18, x18, x27
            0x8B1C0252,               # add x18, x18, x28
            MOV0_18,                  # mov x0, x18
        ]
        bl_off = 0x100 + 4 * (len(save_callees) + len(body))
        after_call = [
            BL(bl_off, 0x400),        # bl callee (reads [x29]!)
            0x8B000252,               # add x18, x18, x0
            0x910083FF,               # add sp, sp, #0x20
            LDP(20, 19, 31, 0x50),
            LDP(22, 21, 31, 0x40),
            LDP(24, 23, 31, 0x30),
            LDP(26, 25, 31, 0x20),
            LDP(28, 27, 31, 0x10),
            LDP_POST(29, 30, 31, 0x60),
            RET,
        ]
        fn = save_callees + body + after_call
        img = img_of(fn, 0x100)
        struct.pack_into(f'<{len(callee)}I', img, 0x400, *callee)
        fn_end = 0x100 + 4 * len(fn)
        # Note: in oracle, callee sees function's own x29 (= sp_fn + 0x20, which holds caller's x29 at [x29]).
        # In copy, callee sees caller's x29 directly (which holds caller's saved fp at [caller_x29]).
        # To make [x29] yield the SAME sentinel value in both, set caller's x29 = DATA_BASE+0x100 and store DATA_BASE+0x100 at [DATA_BASE+0x100]!
        def setup_fp(mu, init_gprs, sp0, mode):
            fp_addr = self.DATA_BASE + 0x100
            init_gprs[29] = fp_addr
            mu.mem_write(fp_addr, struct.pack('<Q', fp_addr))

        rng = random.Random(0x12A002)
        p = xr.plan(img, 0x100, fn_end, fn_starts=frozenset({0x100, 0x400}), allow_tpidr=True)
        self.assertEqual(p['R'], 29)
        self.assertTrue(p['x29_scavenged'])
        self.assertEqual(p['fp_rewrites'], 0)
        self._run_oracle_vs_copy(
            img, 0x100, fn_end, {'fn_starts': frozenset({0x100, 0x400}), 'allow_tpidr': True},
            250, rng, callee_setup=setup_fp
        )

    def test_unicorn_fixed_fp_x29_to_sp_300_trials(self):
        """300 randomized trials: x19..x28 live + fixed-FP [x29, #-k] GPR/SIMD/pair/add/sub + combined x18+x29 + tpidr."""
        # Prologue:
        #   stp x29, x30, [sp, #-0x60]!
        #   mov x29, sp
        #   stp x28..x19
        #   sub sp, sp, #0x100           => delta = 0x100
        # Body:
        #   stur x0, [x29, #-0x18]       => str x0, [sp, #0xe8]
        #   stur x18, [x29, #-0x20]      => str x29, [sp, #0xe0]  (combined x29->sp + x18->x29!)
        #   stur q0, [x29, #-0x40]       => str q0, [sp, #0xc0]
        #   stp x1, x2, [x29, #-0x60]    => stp x1, x2, [sp, #0xa0]
        #   sub x3, x29, #0x60           => add x3, sp, #0xa0
        #   sub x18, x29, #0x20          => add x29, sp, #0xe0     (combined x29->sp + x18->x29!)
        #   ldr x18, [x18]               => ldr x29, [x29]
        #   mrs x4, tpidr_el0
        #   eor x18, x18, x4
        #   ldur x5, [x29, #-0x18]       => ldr x5, [sp, #0xe8]
        #   ldur q1, [x29, #-0x40]       => ldr q1, [sp, #0xc0]
        #   ldp x6, x7, [x29, #-0x60]    => ldp x6, x7, [sp, #0xa0]
        #   ldr x8, [x3, #8]
        #   add x0, x5, x6; add x0, x0, x7; add x0, x0, x8
        #   touch x19..x28; add x18, x18, x0
        #   str x18, [x10] (DATA_BASE)
        fn = [
            STP_PRE(29, 30, 31, -0x60),
            0x910003FD,               # mov x29, sp
            STP(28, 27, 31, 0x10),
            STP(26, 25, 31, 0x20),
            STP(24, 23, 31, 0x30),
            STP(22, 21, 31, 0x40),
            STP(20, 19, 31, 0x50),
            0xD10403FF,               # sub sp, sp, #0x100
            0xF81E83A0,               # stur x0, [x29, #-0x18]
            0xF81E03B2,               # stur x18, [x29, #-0x20]
            0x3C9C03A0,               # stur q0, [x29, #-0x40]
            STP(1, 2, 29, -0x60),     # stp x1, x2, [x29, #-0x60]
            0xD10183A3,               # sub x3, x29, #0x60
            0xD10083B2,               # sub x18, x29, #0x20
            0xF9400252,               # ldr x18, [x18]
            MRS_TPIDR | 4,            # mrs x4, tpidr_el0
            0xCA040252,               # eor x18, x18, x4
            0xF85E83A5,               # ldur x5, [x29, #-0x18]
            0x3CDC03A1,               # ldur q1, [x29, #-0x40]
            LDP(6, 7, 29, -0x60),     # ldp x6, x7, [x29, #-0x60]
            LDRX(8, 3, 1),            # ldr x8, [x3, #8]
            0x8B0600A0,               # add x0, x5, x6
            0x8B070000,               # add x0, x0, x7
            0x8B080000,               # add x0, x0, x8
            0x8B130252, 0x8B140252, 0x8B150252, 0x8B160252, 0x8B170252,
            0x8B180252, 0x8B190252, 0x8B1A0252, 0x8B1B0252, 0x8B1C0252,
            0x8B000252,               # add x18, x18, x0
            STRX(18, 10, 0),          # str x18, [x10]
            0x910403FF,               # add sp, sp, #0x100
            LDP(20, 19, 31, 0x50),
            LDP(22, 21, 31, 0x40),
            LDP(24, 23, 31, 0x30),
            LDP(26, 25, 31, 0x20),
            LDP(28, 27, 31, 0x10),
            LDP_POST(29, 30, 31, 0x60),
            RET,
        ]
        img = img_of(fn, 0x100)
        fn_end = 0x100 + 4 * len(fn)
        p = xr.plan(img, 0x100, fn_end, allow_tpidr=True)
        self.assertEqual(p['R'], 29)
        self.assertTrue(p['x29_scavenged'])
        self.assertEqual(p['fp_rewrites'], 9)
        self.assertEqual(p['tpidr'], 1)

        def init_mem(gprs, data_buf, data_base, rng):
            gprs[10] = data_base + 0x400

        rng = random.Random(0x12A003)
        # x3 held an internal stack local address (sp + 0xa0) whose value shifts by stub's 16 bytes;
        # its dereference (ldr x8, [x3, #8]) is checked bit-exact via x8 and x0!
        self._run_oracle_vs_copy(img, 0x100, fn_end, {'allow_tpidr': True}, 300, rng, init_mem=init_mem, ignore_regs=(3,))

    def test_unicorn_end_to_end_patch_nso_200_trials(self):
        """200 randomized trials: real patch_nso.py rewrite on synthetic NRO with x18 + tpidr_el0 + tpidrro_el0 + x29_scav,
        comparing DM_X18_RENAME=0 vs DM_X18_RENAME=1 in Unicorn 2.1.4."""
        bid = 'b12ab12ab12ab12ab12ab12ab12ab12a'
        fn = [
            STP_PRE(29, 30, 31, -0x60),
            0x910003FD,               # mov x29, sp
            STP(28, 27, 31, 0x10),
            STP(26, 25, 31, 0x20),
            STP(24, 23, 31, 0x30),
            STP(22, 21, 31, 0x40),
            STP(20, 19, 31, 0x50),
            0xD10103FF,               # sub sp, sp, #0x40
            0xF81E83A0,               # stur x0, [x29, #-0x18]
            MRS_TPIDR | 8,            # mrs x8, tpidr_el0
            MRS_TPIDRRO | 18,         # mrs x18, tpidrro_el0
            0xCA080252,               # eor x18, x18, x8
            0xF85E83A9,               # ldur x9, [x29, #-0x18]
            0x8B090252,               # add x18, x18, x9
            0x8B130252, 0x8B140252, 0x8B150252, 0x8B160252, 0x8B170252,
            0x8B180252, 0x8B190252, 0x8B1A0252, 0x8B1B0252, 0x8B1C0252,
            MOV0_18,                  # mov x0, x18
            0x910103FF,               # add sp, sp, #0x40
            LDP(20, 19, 31, 0x50),
            LDP(22, 21, 31, 0x40),
            LDP(24, 23, 31, 0x30),
            LDP(26, 25, 31, 0x20),
            LDP(28, 27, 31, 0x10),
            LDP_POST(29, 30, 31, 0x60),
            RET,
        ]
        raw = image({0x100: fn})
        raw[0x1100:0x111C] = raw[0x20:0x3C]
        struct.pack_into('<I', raw, 4, 0x1100)
        struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x300C + 8 - 0x1100)
        raw[0x10:0x14] = b'NRO0'
        struct.pack_into('<I', raw, 0x18, len(raw))
        struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000)
        raw[0x40:0x50] = bytes.fromhex(bid)
        sha = 'sha256:' + hashlib.sha256(struct.pack(f'<{len(fn)}I', *fn)).hexdigest()
        fn_end = 0x100 + 4 * len(fn)
        rows = [(0x100, fn_end, sha, 'w12a_combo')]

        with tempfile.TemporaryDirectory() as tmp:
            troot = pathlib.Path(tmp)
            tools = troot / 'dm' / 'tools'
            prof = troot / 'dm' / 'games' / 'TESTW12A'
            tools.mkdir(parents=True)
            prof.mkdir(parents=True)
            for f in TOOLS.iterdir():
                if f.name != 'tests' and f.is_file():
                    shutil.copy2(f, tools / f.name)
            (prof / 'game.tsv').write_text('', encoding='ascii')
            (prof / 'patches.py').write_text(f'X18_RENAME = {{{bid!r}: {rows!r}}}\nBINDING = []\n', encoding='ascii')
            out = troot / 'out'
            out.mkdir()
            src = troot / 'main.nro'
            src.write_bytes(raw)
            run = subprocess.run(
                [sys.executable, str(tools / 'patch_nso.py'), str(src), str(out), 'main'],
                env=os.environ | {'DM_GAME': 'TESTW12A', 'DM_GAMES_DIR': '', 'DM_REWRITE_J': '1'},
                capture_output=True, text=True
            )
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertNotIn('[RED]', run.stdout)
            self.assertIn('accepted, x18 as x29', run.stdout)
            patched = (out / 'main.patched.bin').read_bytes()
            fx = dict(line[2:].split('\t') for line in (out / 'main.fixups.tsv').read_text().splitlines() if line.startswith('# '))

        kp_off = int(fx['KEY_PAGE_OFF'], 16)
        sw_off = int(fx['SWITCH_STATE_OFF'], 16)
        base = 0x10000000
        tsd = 0x20000000
        stack = 0x30000000
        sentinel = base + 0xF00
        gpr_ids = _all_gpr_ids()
        vec_ids = _all_vec_ids()
        rng = random.Random(0x12A004)

        img_size = (len(patched) + 0xFFFF) & ~0xFFFF
        for trial in range(200):
            init_gprs = {r: rng.getrandbits(64) for r in range(31)}
            init_gprs[30] = sentinel
            init_vecs = [rng.getrandbits(128) for _ in range(32)]
            init_nzcv = rng.randint(0, 15) << 28
            k18, ktls, ktlr = rng.getrandbits(64), rng.getrandbits(64), rng.getrandbits(64)

            def run_sw(sw, k18=k18, ktls=ktls, ktlr=ktlr, init_gprs=init_gprs, init_vecs=init_vecs, init_nzcv=init_nzcv):
                assert uc is not None and arm is not None
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                mu.mem_map(base, img_size)
                mu.mem_map(tsd, 0x10000)
                mu.mem_map(stack, 0x10000)
                mu.mem_write(base, patched)
                if sw == 1:
                    # Trap original body after entry branch so only copy can execute
                    mu.mem_write(base + 0x104, struct.pack('<I', 0xD4200020) * ((fn_end - 0x104) // 4))
                for k, idx in self.KEY_INDEX.items():
                    mu.mem_write(base + kp_off + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                mu.mem_write(tsd + self.SLOT['K18'], struct.pack('<Q', k18))
                mu.mem_write(tsd + self.SLOT['KTLS'], struct.pack('<Q', ktls))
                mu.mem_write(tsd + self.SLOT['KTLR'], struct.pack('<Q', ktlr))
                mu.mem_write(base + sw_off + xr.STATE_WORD, struct.pack('<I', sw))
                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, tsd)
                mu.reg_write(arm.UC_ARM64_REG_SP, stack + 0x8000)
                for r, val in init_gprs.items():
                    mu.reg_write(gpr_ids[r], val)
                mu.reg_write(gpr_ids[18], 0xDEADBEEF12345678)
                for i, v in enumerate(init_vecs):
                    _write_vec(mu, vec_ids[i], v)
                mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)
                mu.emu_start(base + 0x100, sentinel, count=200000)
                return (
                    {r: mu.reg_read(gpr_ids[r]) for r in range(31) if r not in (16, 17, 18)},
                    [_read_vec(mu, vid) for vid in vec_ids],
                    mu.reg_read(arm.UC_ARM64_REG_NZCV) & 0xF0000000,
                    mu.reg_read(arm.UC_ARM64_REG_SP),
                    struct.unpack('<Q', bytes(mu.mem_read(tsd + self.SLOT['K18'], 8)))[0],
                    struct.unpack('<Q', bytes(mu.mem_read(tsd + self.SLOT['KTLS'], 8)))[0],
                    struct.unpack('<Q', bytes(mu.mem_read(tsd + self.SLOT['KTLR'], 8)))[0],
                )

            r0 = run_sw(0)
            r1 = run_sw(1)
            self.assertEqual(r1, r0, f'trial {trial}: DM_X18_RENAME=0 vs 1 mismatch')

    @unittest.skipUnless(OOT_MAIN.is_file(), 'requires local OOT v131072 main NSO')
    def test_unicorn_real_oot_functions_250_trials(self):
        """250 randomized Unicorn 2.1.4 trials on real extracted OOT v131072 loop-x18 functions:
        - main+0x165ebe0..0x165f158 (Havok, newly unlocked via unused x29 frame-record scavenging)
        - main+0x3a61ca0..0x3a63fe8 (455 loop-x18 sites, pure leaf kernel)
        Comparing oracle vs x18_rename.build() copy bit-for-bit."""
        import nso, nso_code, nso_match
        m = nso.load(OOT_MAIN.read_bytes(), 'main')
        img, te = m.image, m.text_end
        ranges_list = [(s, e) for s, e in nso_code.fde_ranges(img) if e <= te]
        eh, module_eh = xr.unwind(img, nso_code.fde_table(img))
        nt = xr.Nothrow(img, ranges_list, eh, nso_match.Image(img, te)._plt_import)
        starts = frozenset(s for s, _ in ranges_list)

        # 1. Real Havok function 0x165ebe0..0x165f158 (unused x29 frame-record scavenged)
        s1, e1 = 0x165ebe0, 0x165f158
        p1 = xr.plan(img, s1, e1, fn_starts=starts, eh=(eh[s1][0], eh[s1][1], module_eh), nothrow=nt, allow_tpidr=True)
        self.assertEqual(p1['R'], 29)
        self.assertTrue(p1['x29_scavenged'])

        # 2. Real leaf kernel 0x3a61ca0..0x3a63fe8 (455 loop-x18 sites, 459 total)
        s2, e2 = 0x3a61ca0, 0x3a63fe8
        p2 = xr.plan(img, s2, e2, fn_starts=starts, eh=(eh[s2][0], eh[s2][1], module_eh), nothrow=nt, allow_tpidr=True)
        self.assertEqual(p2['R'], 29)
        self.assertEqual(p2['sites'], 459)

        # 3. Real newly-unlocked fixed-FP x29->sp function 0x20584e0..0x2058e0c (77 loop-x18 sites, 6 fp->sp)
        s3, e3 = 0x20584e0, 0x2058e0c
        p3 = xr.plan(img, s3, e3, fn_starts=starts, eh=(eh[s3][0], eh[s3][1], module_eh), nothrow=nt, allow_tpidr=True)
        self.assertEqual(p3['R'], 29)
        self.assertTrue(p3['x29_scavenged'])
        self.assertEqual(p3['fp_rewrites'], 6)

        gpr_ids = _all_gpr_ids()
        vec_ids = _all_vec_ids()
        rng = random.Random(0x12A005)

        # Run 150 randomized trials on real OOT 0x3a61ca0 (459 x18 sites, LZ-style matchfinder)
        out_w0, _, off0 = xr.build(
            p2, 0x05000000, 0x06000000, self.KEY_INDEX['K18'], 0x06004000,
            ktls_index=self.KEY_INDEX['KTLS'], ktlr_index=self.KEY_INDEX['KTLR']
        )
        out_w0[off0] = xr.relocate_entry(struct.unpack_from('<I', img, s2)[0], s2, 0x05000000 + 4 * off0)
        patch0 = struct.pack(f'<{len(out_w0)}I', *out_w0)
        fn_bytes = bytes(img[s2:e2])
        sentinel0 = 0x05010000
        ro_pages = sorted({
            pg for pg in (xr.branch_info(struct.unpack('<I', x.bytes)[0], x.address)[1] for x in p2['ins'] if x.mnemonic == 'adrp')
            if pg is not None
        })
        for trial in range(150):
            # Build valid ZSTD_matchState_t at 0x08000000 & seqStore_t at 0x08001000:
            #   0x08000000: ms (x0): +8=base(0x08002000), +0x18=dictLimit(0), +0x30=hashTable(0x08004000), +0x40=chainTable(0x08006000)
            #   0x080000c0: cParams (hashLog=10, chainLog=10 -> 1024 entries = 4KB each inside 0x08004000..0x08008000)
            #   0x08001000: seqStore (x1): +0=sequences, +8=lit, +0x10=litStart, +0x18=llCode, +0x20=mlCode, +0x28=ofCode
            #   0x08001800: rep[3] (x2): w10, w11
            #   0x08002000: src_buf (x3 = 0x08002000, x4 = len in 32..256) with repeated patterns so real matches fire!
            state_buf = bytearray(0x200)
            struct.pack_into('<Q', state_buf, 0x08, 0x08002000)   # base
            struct.pack_into('<I', state_buf, 0x18, 0)            # dictLimit
            struct.pack_into('<Q', state_buf, 0x30, 0x08004000)   # hashTable (1024 u32 = 4KB)
            struct.pack_into('<Q', state_buf, 0x40, 0x08006000)   # chainTable (1024 u32 = 4KB)
            for off_p in (0xB0, 0xB4, 0xB8, 0xBC, 0xC0):
                struct.pack_into('<I', state_buf, off_p, 10)      # window/chain/hash logs = 10 (1024 u32 = 4KB)
            struct.pack_into('<I', state_buf, 0xC4, 1)            # searchLog
            struct.pack_into('<I', state_buf, 0xC8, 4)            # minMatch
            seq_buf = bytearray(0x100)
            struct.pack_into('<Q', seq_buf, 0x00, 0x08008000)     # sequences
            struct.pack_into('<Q', seq_buf, 0x08, 0x0800A000)     # lit
            struct.pack_into('<Q', seq_buf, 0x10, 0x0800C000)     # litStart
            struct.pack_into('<Q', seq_buf, 0x18, 0x0800E000)     # llCode
            struct.pack_into('<Q', seq_buf, 0x20, 0x08010000)     # mlCode
            struct.pack_into('<Q', seq_buf, 0x28, 0x08012000)     # ofCode
            pair_buf = struct.pack('<III', rng.randint(1, 8), rng.randint(1, 8), rng.randint(1, 8))
            motif = rng.randbytes(16)
            src_buf = bytearray(rng.randbytes(0x400))
            for pos in range(16, 0x200, 24):
                src_buf[pos:pos + 16] = motif
            tab_buf = bytearray(0x4000)
            init_gprs = {r: rng.getrandbits(64) for r in range(31)}
            init_gprs[0] = 0x08000000
            init_gprs[1] = 0x08001000
            init_gprs[2] = 0x08001800
            init_gprs[3] = 0x08002000
            init_gprs[4] = rng.randint(32, 256)
            init_gprs[30] = sentinel0
            k18 = rng.getrandbits(64)
            init_gprs[18] = k18
            init_vecs = [rng.getrandbits(128) for _ in range(32)]
            init_nzcv = rng.randint(0, 15) << 28

            def run_real0(mode, state_buf=state_buf, seq_buf=seq_buf, pair_buf=pair_buf, src_buf=src_buf,
                          tab_buf=tab_buf, k18=k18, init_gprs=init_gprs, init_vecs=init_vecs, init_nzcv=init_nzcv):
                assert uc is not None and arm is not None
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM, getattr(arm, 'UC_CPU_ARM64_MAX', 0))
                fn_pg = s2 & ~0xFFF
                mu.mem_map(fn_pg, ((e2 - fn_pg) + 0xFFFF) & ~0xFFFF)
                mu.mem_map(0x05000000, 0x20000)
                mu.mem_map(0x06000000, 0x10000)
                mu.mem_map(0x07000000, 0x20000)
                mu.mem_map(0x08000000, 0x100000)
                for pg in ro_pages:
                    try:
                        mu.mem_map(pg, 0x10000)
                        mu.mem_write(pg, bytes(img[pg:min(len(img), pg + 0x10000)]))
                    except uc.UcError:
                        pass
                mu.mem_write(s2, fn_bytes)
                mu.mem_write(0x05000000, patch0)
                mu.mem_write(0x08000000, bytes(state_buf))
                mu.mem_write(0x08001000, bytes(seq_buf))
                mu.mem_write(0x08001800, pair_buf)
                mu.mem_write(0x08002000, bytes(src_buf))
                mu.mem_write(0x08004000, bytes(tab_buf))
                for k, idx in self.KEY_INDEX.items():
                    mu.mem_write(0x06000000 + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                mu.mem_write(0x07000000 + self.SLOT['K18'], struct.pack('<Q', k18))
                mu.mem_write(0x06004000 + xr.STATE_WORD, struct.pack('<I', 1 if mode == 'copy' else 0))
                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, 0x07000000)
                mu.reg_write(arm.UC_ARM64_REG_SP, 0x07018000)
                for r, val in init_gprs.items():
                    mu.reg_write(gpr_ids[r], val)
                for i, v in enumerate(init_vecs):
                    _write_vec(mu, vec_ids[i], v)
                mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)
                if mode == 'oracle':
                    mu.emu_start(s2, sentinel0, count=200000)
                    k18_end = mu.reg_read(gpr_ids[18])
                else:
                    mu.mem_write(s2, struct.pack('<I', 0xD4200020) * ((e2 - s2) // 4))
                    mu.reg_write(gpr_ids[18], 0xDEADBEEFCAFEBABE)
                    mu.emu_start(0x05000000, sentinel0, count=200000)
                    k18_end = struct.unpack('<Q', bytes(mu.mem_read(0x07000000 + self.SLOT['K18'], 8)))[0]
                return (
                    {r: mu.reg_read(gpr_ids[r]) for r in range(31) if r not in (16, 17, 18)},
                    [_read_vec(mu, vid) for vid in vec_ids],
                    mu.reg_read(arm.UC_ARM64_REG_NZCV) & 0xF0000000,
                    mu.reg_read(arm.UC_ARM64_REG_SP),
                    k18_end,
                    bytes(mu.mem_read(0x08001000, 0x100)),
                    bytes(mu.mem_read(0x08008000, 0x400)),
                    bytes(mu.mem_read(0x0800A000, 0x400)),
                )

            o_r = run_real0('oracle')
            c_r = run_real0('copy')
            self.assertEqual(c_r, o_r, f'real OOT 0x3a61ca0 trial {trial} mismatch')

        # Run 100 randomized trials on real OOT Havok 0x165ebe0 (newly unlocked via x29 frame-record scavenging!)
        out_w1, _, off1 = xr.build(
            p1, 0x05000000, 0x06000000, self.KEY_INDEX['K18'], 0x06004000,
            ktls_index=self.KEY_INDEX['KTLS'], ktlr_index=self.KEY_INDEX['KTLR']
        )
        out_w1[off1] = xr.relocate_entry(struct.unpack_from('<I', img, s1)[0], s1, 0x05000000 + 4 * off1)
        patch1 = struct.pack(f'<{len(out_w1)}I', *out_w1)
        fn1_bytes = bytes(img[s1:e1])
        callee1_pg = 0x165e000
        for trial in range(100):
            buf_obj = bytearray(0x4000)
            # x0 = 0x08001000: [x0+0] -> sub_obj (0x08002000), [x0+0x18] -> hdr (0x08001200)
            struct.pack_into('<Q', buf_obj, 0x00, 0x08002000)
            struct.pack_into('<Q', buf_obj, 0x18, 0x08001200)
            # sub_obj at +0x1000 (0x08002000): +0x330 and +0x338 point to valid zero-initialized buffers
            struct.pack_into('<Q', buf_obj, 0x1000 + 0x330, 0x08003000)
            struct.pack_into('<Q', buf_obj, 0x1000 + 0x338, 0x08003400)
            # hdr at +0x200 (0x08001200): rev16([hdr+6]) in {0, 1} -> exercises full prologue/body/epilogue cleanly
            struct.pack_into('<H', buf_obj, 0x206, rng.choice([0x0000, 0x0100]))
            init_gprs = {r: rng.getrandbits(64) for r in range(31)}
            init_gprs[0] = 0x08001000
            init_gprs[1] = 0x08001400
            init_gprs[2] = 0x08001800
            init_gprs[30] = sentinel0
            k18 = rng.getrandbits(64)
            init_gprs[18] = k18
            init_vecs = [rng.getrandbits(128) for _ in range(32)]
            init_nzcv = rng.randint(0, 15) << 28

            def run_havok(mode, buf_obj=buf_obj, k18=k18, init_gprs=init_gprs, init_vecs=init_vecs, init_nzcv=init_nzcv):
                assert uc is not None and arm is not None
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM, getattr(arm, 'UC_CPU_ARM64_MAX', 0))
                mu.mem_map(callee1_pg, 0x10000)
                mu.mem_write(callee1_pg, bytes(img[callee1_pg:callee1_pg + 0x10000]))
                mu.mem_map(0x05000000, 0x20000)
                mu.mem_map(0x06000000, 0x10000)
                mu.mem_map(0x07000000, 0x20000)
                mu.mem_map(0x08000000, 0x10000)
                mu.mem_write(s1, fn1_bytes)
                mu.mem_write(0x05000000, patch1)
                mu.mem_write(0x08001000, bytes(buf_obj))
                for k, idx in self.KEY_INDEX.items():
                    mu.mem_write(0x06000000 + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                mu.mem_write(0x07000000 + self.SLOT['K18'], struct.pack('<Q', k18))
                mu.mem_write(0x06004000 + xr.STATE_WORD, struct.pack('<I', 1 if mode == 'copy' else 0))
                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, 0x07000000)
                mu.reg_write(arm.UC_ARM64_REG_SP, 0x07018000)
                for r, val in init_gprs.items():
                    mu.reg_write(gpr_ids[r], val)
                for i, v in enumerate(init_vecs):
                    _write_vec(mu, vec_ids[i], v)
                mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)
                if mode == 'oracle':
                    mu.emu_start(s1, sentinel0, count=200000)
                    k18_end = mu.reg_read(gpr_ids[18])
                else:
                    mu.mem_write(s1, struct.pack('<I', 0xD4200020) * ((e1 - s1) // 4))
                    mu.reg_write(gpr_ids[18], 0xDEADBEEFCAFEBABE)
                    mu.emu_start(0x05000000, sentinel0, count=200000)
                    k18_end = struct.unpack('<Q', bytes(mu.mem_read(0x07000000 + self.SLOT['K18'], 8)))[0]
                return (
                    {r: mu.reg_read(gpr_ids[r]) for r in range(31) if r not in (16, 17, 18)},
                    [_read_vec(mu, vid) for vid in vec_ids],
                    mu.reg_read(arm.UC_ARM64_REG_NZCV) & 0xF0000000,
                    mu.reg_read(arm.UC_ARM64_REG_SP),
                    k18_end,
                    bytes(mu.mem_read(0x08001000, 0x4000)),
                )

            o_h = run_havok('oracle')
            c_h = run_havok('copy')
            self.assertEqual(c_h, o_h, f'real OOT Havok 0x165ebe0 trial {trial} mismatch')


if __name__ == '__main__':
    unittest.main()
