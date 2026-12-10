"""Wave 15 tests: multi-module x18_rename (DM_X18_AUTO=8, sdk/subsdk layout guard) and
Ocarina of Time DM_OOT_CROWD Bit 5 (32) AreaNear > 10.0 m staggered 30 Hz CalcSkip.

Includes:
  1. Z3 FPSort(8, 24) formal equivalence proof that signed 32-bit wDist > 0x42c80000
     iff float32(wDist) > 100.0f across all finite non-NaN IEEE-754 float32 values
     (skipped cleanly when optional z3-solver is absent), plus a deterministic pure-Python
     boundary and exponent-bucket sweep.
  2. Unicorn 2.1.4 AArch64 execution tests of the assembled calcskip_stub from both
     dm/games/0400486024DEC000/patches.py (static v131072) and dm/tools/phive_crowd.py
     (dynamic real OOT + shifted synthetic with dist_reg, without dist_reg, and with
     clobbered dist_reg fallback to 0..31).
  3. End-to-end multi-module sdk patch_nso.py test (8-site whole-fn + 8-site loop under
     default DM_X18_AUTO=8, 64 KB KEY_PAGE_OFF=0xc000 layout guard, rtld exclusion,
     <8-site non-trigger) plus Unicorn 2.1.4 execution comparing DM_X18_RENAME=1 vs 0.
"""
import contextlib
import importlib.util
import io
import math
import os
from pathlib import Path
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import types
import unittest

DM_DIR = Path(__file__).resolve().parents[2]
TOOLS_DIR = DM_DIR / 'tools'
TESTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS_DIR))
sys.path.insert(0, str(TESTS_DIR))

from nso_asm import B, LDRX, LDP_POST, STP_PRE, STRX  # noqa: E402
import phive_crowd  # noqa: E402
import x18_rename as xr  # noqa: E402
import test_w13_phive_havok_match as w13_phive  # noqa: E402

try:
    import unicorn as uc  # pyright: ignore[reportMissingImports]
    from unicorn import arm64_const as arm  # pyright: ignore[reportMissingImports]
except ImportError:
    uc = None
    arm = None

try:
    import z3  # pyright: ignore[reportMissingImports]
except ImportError:
    z3 = None

_oot_spec = importlib.util.spec_from_file_location('oot_patches_w15', DM_DIR / 'games/0400486024DEC000/patches.py')
assert _oot_spec is not None and _oot_spec.loader is not None
oot_patch = importlib.util.module_from_spec(_oot_spec)
_oot_spec.loader.exec_module(oot_patch)

RET = 0xD65F03C0
NOP = 0xD503201F
BASE = 0x10000000
AREA = 0x3C40000
STATE = 0x3D00000
OBJ_A = 0x40000000
STACK = 0x40100000
TSD_PAGE = 0x50000000
THRESH_100F_BITS = 0x42C80000  # 100.0f = (10.0 m)^2
NEXTAFTER_100F_UP = struct.unpack('<f', struct.pack('<I', THRESH_100F_BITS + 1))[0]
NEXTAFTER_100F_DN = struct.unpack('<f', struct.pack('<I', THRESH_100F_BITS - 1))[0]


def _f32_bits(val: float) -> int:
    return struct.unpack('<I', struct.pack('<f', val))[0]


def _s32(u: int) -> int:
    return u - 0x100000000 if (u & 0x80000000) else u


def _addi64(rd: int, rn: int, imm: int) -> int:
    return 0x91000000 | ((imm & 0xFFF) << 10) | (rn << 5) | rd


def _add_x_reg(rd: int, rn: int, rm: int) -> int:
    return 0x8B000000 | (rm << 16) | (rn << 5) | rd


def _sub_w_imm(rd: int, rn: int, imm: int) -> int:
    return 0x51000000 | ((imm & 0xFFF) << 10) | (rn << 5) | rd


def _cbnz_w(rt: int, pc: int, tgt: int) -> int:
    return 0x35000000 | ((((tgt - pc) >> 2) & 0x7FFFF) << 5) | rt


def _mov_x(rd: int, rm: int) -> int:
    return 0xAA0003E0 | (rm << 16) | rd


def _ldr32_imm(rt: int, rn: int, off: int) -> int:
    assert off % 4 == 0
    return 0xB9400000 | ((off // 4) << 10) | (rn << 5) | rt


def _movz_w(rd: int, imm: int) -> int:
    return 0x52800000 | ((imm & 0xFFFF) << 5) | rd


def _cmp_w_imm(rn: int, imm: int) -> int:
    return 0x7100001F | ((imm & 0xFFF) << 10) | (rn << 5)


def _b_cond(cond: int, pc: int, tgt: int) -> int:
    return 0x54000000 | ((((tgt - pc) >> 2) & 0x7FFFF) << 5) | cond


def _find_stock_elf() -> Path | None:
    env_p = os.environ.get('OOT_STOCK_MAIN_ELF')
    if env_p and Path(env_p).is_file():
        return Path(env_p)
    for anc in Path(__file__).resolve().parents:
        for rel in ('work/oot/stock_main.elf', 'oot/stock_main.elf'):
            cand = anc / rel
            if cand.is_file():
                return cand
    return None


def _elf_to_image(elf_path: Path) -> tuple[bytes, int, int, int]:
    """Load PT_LOAD[0..2] from an AArch64 ELF into a flat memory image."""
    with open(elf_path, 'rb') as f:
        hdr = f.read(64)
        e_phoff = struct.unpack_from('<Q', hdr, 32)[0]
        e_phentsize, e_phnum = struct.unpack_from('<HH', hdr, 54)
        loads = []
        f.seek(e_phoff)
        for _ in range(e_phnum):
            ph = f.read(e_phentsize)
            p_type, _, p_offset, p_vaddr, _, p_filesz, _, _ = struct.unpack_from('<IIQQQQQQ', ph, 0)
            if p_type == 1:
                loads.append((p_offset, p_vaddr, p_filesz))
        assert len(loads) == 3
        end = loads[2][1] + loads[2][2]
        img = bytearray(end)
        for p_offset, p_vaddr, p_filesz in loads:
            f.seek(p_offset)
            img[p_vaddr:p_vaddr + p_filesz] = f.read(p_filesz)
        return bytes(img), loads[0][2], loads[1][1], loads[2][1]


def _build_synthetic_nso(
    funcs: dict[int, list[int]],
    bid_hex: str,
    text_sz: int = 0x4000,
    ro_sz: int = 0x4000,
    data_sz: int = 0x4000,
    bss_sz: int = 0,
) -> bytes:
    """Build an uncompressed NSO0 with MOD0 + .eh_frame_hdr + FDEs so patch_nso.py
    discovers every function in funcs via nso_code.fde_table().

    Default sizes (0x4000 + 0x4000 + 0x4000 = 0xC000) deliberately align KEY_PAGE_OFF
    to 0xC000 (mod 0x10000 == 0xC000), exercising the non-FAR PATCH_OFF += 0x10000 guard.
    """
    ro_off = text_sz
    data_off = text_sz + ro_sz
    total_img = text_sz + ro_sz + data_sz
    img = bytearray(total_img)

    # Place function code in .text
    for start, words in sorted(funcs.items()):
        struct.pack_into(f'<{len(words)}I', img, start, *words)

    # Minimal .eh_frame (CIE + one FDE per function) and .eh_frame_hdr in .rodata
    eh_frame = ro_off + 0x200
    eh_hdr = ro_off + 0x100
    p = eh_frame
    # CIE: len=16, id=0, ver=1, aug="zR\0", code_align=4, data_align=-8, ra=30, aug_len=1, renc=0x1b (pcrel sdata4)
    cie_body = b'\x00\x00\x00\x00\x01zR\x00\x04\x78\x1e\x01\x1b\x00\x00\x00'
    struct.pack_into('<I', img, p, len(cie_body))
    img[p + 4:p + 4 + len(cie_body)] = cie_body
    p += 4 + len(cie_body)

    fde_entries = []
    for start, words in sorted(funcs.items()):
        fde_at = p
        size = 4 * len(words)
        cie_ptr = (fde_at + 4) - eh_frame
        init_loc_rel = start - (fde_at + 8)
        fde_body = struct.pack('<IiiIB', cie_ptr, init_loc_rel, size, 0, 0)
        # Pad FDE body to 4-byte boundary
        while len(fde_body) % 4:
            fde_body += b'\x00'
        struct.pack_into('<I', img, fde_at, len(fde_body))
        img[fde_at + 4:fde_at + 4 + len(fde_body)] = fde_body
        fde_entries.append((start, fde_at))
        p = fde_at + 4 + len(fde_body)
    eh_end = p

    # .eh_frame_hdr: version=1, eh_frame_ptr_enc=0x1b, fde_count_enc=0x03, table_enc=0x3b
    img[eh_hdr:eh_hdr + 4] = bytes((1, 0x1B, 0x03, 0x3B))
    struct.pack_into('<iI', img, eh_hdr + 4, eh_frame - (eh_hdr + 4), len(fde_entries))
    tp = eh_hdr + 12
    for start, fde_at in fde_entries:
        struct.pack_into('<ii', img, tp, start - eh_hdr, fde_at - eh_hdr)
        tp += 8

    # MOD0 at ro_off + 0x40; pointer to MOD0 at text + 4
    mod0 = ro_off + 0x40
    struct.pack_into('<I', img, 0, NOP)
    struct.pack_into('<I', img, 4, mod0)
    img[mod0:mod0 + 4] = b'MOD0'
    # MOD0 fields: dynamic_off, bss_start_off, bss_end_off, eh_hdr_start_off, eh_hdr_end_off, mod_obj_off
    struct.pack_into(
        '<6i',
        img,
        mod0 + 4,
        0,
        total_img - mod0,
        total_img + bss_sz - mod0,
        eh_hdr - mod0,
        eh_end - mod0,
        0,
    )

    # Wrap into uncompressed NSO0
    hdr = bytearray(0x100)
    hdr[0:4] = b'NSO0'
    segs = ((0, text_sz), (ro_off, ro_sz), (data_off, data_sz))
    fo = 0x100
    for i, (mo, sz) in enumerate(segs):
        struct.pack_into('<III', hdr, 0x10 + i * 0x10, fo, mo, sz)
        struct.pack_into('<I', hdr, 0x60 + i * 4, sz)
        fo += sz
    struct.pack_into('<I', hdr, 0x3C, bss_sz)
    bid = bytes.fromhex(bid_hex)
    hdr[0x40:0x40 + len(bid)] = bid
    return bytes(hdr) + bytes(img)


class Float32SignedCompareProof(unittest.TestCase):
    def test_z3_f32_signed_gt_100f_equivalence(self):
        """Z3 FPSort(8, 24) formal proof: for every non-NaN IEEE-754 float32 d (including +/-inf,
        +/-0.0, subnormals, negatives, positives), signed_gt(bits(d), 0x42c80000) iff d > 100.0f."""
        if z3 is None:
            self.skipTest('optional SMT dependency: z3-solver')
        assert z3 is not None
        fp32 = z3.FPSort(8, 24)
        b = z3.BitVec('b', 32)
        f = z3.fpBVToFP(b, fp32)
        c100 = z3.FPVal(100.0, fp32)
        c100_bv = z3.BitVecVal(THRESH_100F_BITS, 32)

        # Verify bit representation of 100.0f is exact 0x42c80000
        s0 = z3.Solver()
        s0.add(z3.fpToIEEEBV(c100) != c100_bv)
        self.assertEqual(s0.check(), z3.unsat)

        # Quantifier-free refutation of any non-NaN counterexample across all 2^32 bit patterns
        s = z3.Solver()
        s.add(z3.Not(z3.fpIsNaN(f)))
        s.add((b > c100_bv) != z3.fpGT(f, c100))
        self.assertEqual(s.check(), z3.unsat)

        # Explicit sanity probes on critical boundary values
        probes = (
            (-0.0, False),
            (0.0, False),
            (-200.0, False),
            (100.0, False),
            (NEXTAFTER_100F_UP, True),
            (math.inf, True),
            (-math.inf, False),
        )
        for val, want in probes:
            bv = z3.BitVecVal(_f32_bits(val), 32)
            fv = z3.fpBVToFP(bv, fp32)
            sp = z3.Solver()
            sp.add((bv > c100_bv) != z3.BoolVal(want))
            self.assertEqual(sp.check(), z3.unsat, f'signed_gt failed for {val!r}')
            sp2 = z3.Solver()
            sp2.add(z3.fpGT(fv, c100) != z3.BoolVal(want))
            self.assertEqual(sp2.check(), z3.unsat, f'fpGT failed for {val!r}')

    def test_python_f32_signed_gt_100f_boundary_and_sweep(self):
        """Pure-Python deterministic check of signed_gt(bits(d), 0x42c80000) == (d > 100.0f)
        across all critical boundaries and every IEEE-754 non-NaN exponent bucket."""
        exact_cases = (
            (-math.inf, False),
            (-200.0, False),
            (-100.0, False),
            (-5.0, False),
            (-0.0, False),
            (0.0, False),
            (25.0, False),
            (99.99, False),
            (NEXTAFTER_100F_DN, False),
            (100.0, False),
            (NEXTAFTER_100F_UP, True),
            (100.01, True),
            (400.0, True),
            (math.inf, True),
        )
        for val, want in exact_cases:
            bits = _f32_bits(val)
            got_int = _s32(bits) > _s32(THRESH_100F_BITS)
            got_fp = struct.unpack('<f', struct.pack('<I', bits))[0] > 100.0
            self.assertEqual(got_int, want, f'int compare mismatch for {val!r} ({bits:#x})')
            self.assertEqual(got_fp, want, f'fp compare mismatch for {val!r} ({bits:#x})')

        # Sweep all 255 non-NaN exponents x both signs x key mantissa points
        mantissas = (0, 1, 0x3FFFFF, 0x400000, 0x47FFFF, 0x480000, 0x480001, 0x7FFFFE, 0x7FFFFF)
        for sign in (0, 1):
            for exp in range(256):
                for man in mantissas:
                    if exp == 255 and man != 0:
                        continue  # NaN
                    bits = (sign << 31) | (exp << 23) | man
                    val = struct.unpack('<f', struct.pack('<I', bits))[0]
                    self.assertFalse(math.isnan(val))
                    self.assertEqual(
                        _s32(bits) > _s32(THRESH_100F_BITS),
                        val > 100.0,
                        f'mismatch at sign={sign} exp={exp} man={man:#x} ({val!r})',
                    )


class CrowdAreaNearStubTests(unittest.TestCase):
    @staticmethod
    def _assemble_crowd(found_arg=None):
        words, puts, sites, env_rows = [], {}, {}, []
        ctx = types.SimpleNamespace(
            here=lambda: AREA + 4 * len(words),
            emit=words.append,
            site=sites.__setitem__,
            put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
            state=STATE,
            env=lambda *a: env_rows.append(a),
            found=found_arg,
        )
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            oot_patch.crowd_throttlers(ctx)
        return words, puts, sites, env_rows, buf.getvalue()

    def _run_calcskip_unicorn(self, words, puts, site, dst_reg, zone_reg, dist_reg, crowd_val, stock_iv, zone_val, dist_bits):
        if uc is None or arm is None:
            self.skipTest('unicorn not installed')
        assert uc is not None and arm is not None
        x_regs = tuple(getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(29)) + (
            arm.UC_ARM64_REG_FP,
            arm.UC_ARM64_REG_LR,
        )
        q_regs = tuple(getattr(arm, f'UC_ARM64_REG_Q{i}') for i in range(32))

        u = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        site_page = BASE + (site & ~0xFFF)
        mapped = set()
        for addr, sz in (
            (site_page, 0x2000),
            (BASE + AREA, 0x10000),
            (BASE + STATE, 0x1000),
            (OBJ_A, 0x2000),
            (STACK, 0x10000),
        ):
            if addr not in mapped:
                u.mem_map(addr, sz)
                mapped.add(addr)

        u.mem_write(BASE + AREA, struct.pack(f'<{len(words)}I', *words))
        ws, _ = puts[site]
        u.mem_write(BASE + site, struct.pack('<I', ws[0]))
        u.mem_write(BASE + STATE + oot_patch.crowd_state, struct.pack('<I', crowd_val))
        mem_a = bytearray(0x2000)
        struct.pack_into('<I', mem_a, 0, stock_iv)
        u.mem_write(OBJ_A, bytes(mem_a))

        x_init = [0x2222000000000000 | (0x101 * (r + 1)) for r in range(31)]
        x_init[0] = OBJ_A
        x_init[zone_reg] = zone_val
        if dist_reg is not None:
            x_init[dist_reg] = dist_bits
        for r, v in enumerate(x_init):
            u.reg_write(x_regs[r], v)

        q_init = [((0xA500000000000000 + i) << 64) | (0x5A00000000000000 + i) for i in range(32)]
        for i, v in enumerate(q_init):
            u.reg_write(q_regs[i], v)

        init_sp = STACK + 0x8000
        init_nzcv = 0x60000000
        u.reg_write(arm.UC_ARM64_REG_SP, init_sp)
        u.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

        u.emu_start(BASE + site, BASE + site + 4, count=80)
        self.assertEqual(u.reg_read(arm.UC_ARM64_REG_PC), BASE + site + 4)
        self.assertEqual(u.reg_read(arm.UC_ARM64_REG_SP), init_sp)

        x_after = [u.reg_read(x_regs[r]) for r in range(31)]
        q_after = [u.reg_read(q_regs[i]) for i in range(32)]
        nzcv_after = u.reg_read(arm.UC_ARM64_REG_NZCV)

        for r in range(31):
            if r != dst_reg:
                self.assertEqual(x_after[r], x_init[r], f'x{r} clobbered')
        for i in range(32):
            self.assertEqual(q_after[i], q_init[i], f'q{i} clobbered')
        return x_after[dst_reg], nzcv_after, init_nzcv

    def _verify_calcskip_matrix(self, words, puts, site, dst_reg, zone_reg, dist_reg):
        dists = (
            (-5.0, False),
            (-0.0, False),
            (0.0, False),
            (25.0, False),
            (99.99, False),
            (100.0, False),
            (NEXTAFTER_100F_UP, True),
            (100.01, True),
            (400.0, True),
        )
        crowds = (0, 2, 7, 32, 39, 55, 63)
        for zone_val in (0, 1, 2, 3):
            for dist_val, is_far in dists:
                dist_bits = _f32_bits(dist_val)
                for crowd_val in crowds:
                    for stock_iv in (0, 1, 2, 3):
                        got, nzcv, init_nzcv = self._run_calcskip_unicorn(
                            words, puts, site, dst_reg, zone_reg, dist_reg,
                            crowd_val, stock_iv, zone_val, dist_bits,
                        )
                        active_mask = 0x29 if dist_reg is not None else 0x09
                        active = bool(crowd_val & active_mask)
                        if not active or zone_val == 0:
                            want = stock_iv
                        elif zone_val == 1:
                            if dist_reg is not None and (crowd_val & 32) and is_far:
                                want = max(stock_iv, 2)  # 30 Hz ONLY, NEVER 20 Hz!
                            else:
                                want = stock_iv
                        else:
                            if crowd_val & 8:
                                want = max(stock_iv, 3)
                            elif crowd_val & 1:
                                want = max(stock_iv, 2)
                            else:
                                want = stock_iv
                        self.assertEqual(
                            got, want,
                            f'zone={zone_val} dist={dist_val} crowd={crowd_val} stock={stock_iv}: got {got}, want {want}',
                        )
                        if not active:
                            self.assertEqual(nzcv, init_nzcv, f'NZCV modified when inactive (crowd={crowd_val})')

    def test_static_patches_calcskip_bit5_unicorn(self):
        """Unicorn 2.1.4 matrix over static v131072 patches.py calcskip_stub (DM_OOT_CROWD 0..63)."""
        if uc is None:
            self.skipTest('unicorn not installed')
        words, puts, _, env_rows, out = self._assemble_crowd(None)
        self.assertEqual(out, '')
        self.assertEqual(env_rows, [('DM_OOT_CROWD', 0x2C0, 55, 1, 63)])
        self._verify_calcskip_matrix(words, puts, 0x3B565F8, 8, 21, 20)

    def test_phive_crowd_real_oot_dist_reg_and_unicorn(self):
        """Verify phive_crowd.find_crowd_sites on real stock_main.elf finds dist_reg == 20,
        matches static patches.py word-for-word, and passes the full Unicorn matrix."""
        elf_path = _find_stock_elf()
        if elf_path is None:
            self.skipTest('stock_main.elf not present')
        assert elf_path is not None
        img, text_end, ro_off, data_off = _elf_to_image(elf_path)
        res, why = phive_crowd.find_crowd_sites(img, text_end, ro_off, data_off)
        self.assertIsNotNone(res, why)
        assert res is not None
        self.assertEqual(res['calcskip']['regs']['dist'], 20)
        self.assertEqual(res['calcskip'].get('dist_off'), 0x94)

        w_dyn, p_dyn, _, e_dyn, _ = self._assemble_crowd(res)
        w_stk, p_stk, _, e_stk, _ = self._assemble_crowd(None)
        self.assertEqual(e_dyn, [('DM_OOT_CROWD', 0x2C0, 55, 1, 63)])
        self.assertEqual(w_dyn, w_stk)
        self.assertEqual(p_dyn, p_stk)
        if uc is not None:
            self._verify_calcskip_matrix(w_dyn, p_dyn, 0x3B565F8, 8, 21, 20)

    def test_phive_crowd_synthetic_shifted_dist_reg_and_fallback(self):
        """Verify phive_crowd dynamically extracts a shifted dist_reg (w23), verifies the
        mArea == 5 branch path does not clobber it, and cleanly falls back to 0..31 when
        +0x94 is absent or clobbered."""
        # 1. Baseline synthetic Owl image has NO +0x94 load -> fallback to 0..31
        img0, te0, ro0, data0, _ = w13_phive.build_synthetic_owl_image()
        res0, why0 = phive_crowd.find_crowd_sites(bytes(img0), te0, ro0, data0)
        self.assertIsNotNone(res0, why0)
        assert res0 is not None
        self.assertNotIn('dist', res0['calcskip']['regs'])
        w0, p0, _, e0, _ = self._assemble_crowd(res0)
        self.assertEqual(e0, [('DM_OOT_CROWD', 0x2C0, 23, 1, 31)])
        if uc is not None:
            self._verify_calcskip_matrix(
                w0, p0, res0['calcskip']['site'],
                res0['calcskip']['regs']['dst'], res0['calcskip']['regs']['zone'], None,
            )

        # 2. Inject ldr w23, [x24, #0x94] before state_flags check + mArea == 5 branch block
        img1 = bytearray(img0)
        # In build_synthetic_owl_image(), LODMgr::calc starts at 0x4000 with lod_reg=24, zone_reg=22,
        # ldr x8, [x24, #0xC0] at 0x4000, and NOPs at 0x401C..0x4024.
        struct.pack_into('<I', img1, 0x3FFC, _ldr32_imm(23, 24, 0x94))
        struct.pack_into('<I', img1, 0x401C, _cmp_w_imm(9, 5))
        struct.pack_into('<I', img1, 0x4020, _b_cond(0x0, 0x4020, 0x4180))  # b.eq 0x4180
        struct.pack_into('<II', img1, 0x4180, _movz_w(22, 1), B(0x4184, 0x402C))

        res1, why1 = phive_crowd.find_crowd_sites(bytes(img1), te0, ro0, data0)
        self.assertIsNotNone(res1, why1)
        assert res1 is not None
        self.assertEqual(res1['calcskip']['regs'].get('dist'), 23)
        w1, p1, _, e1, _ = self._assemble_crowd(res1)
        self.assertEqual(e1, [('DM_OOT_CROWD', 0x2C0, 55, 1, 63)])
        if uc is not None:
            self._verify_calcskip_matrix(
                w1, p1, res1['calcskip']['site'],
                res1['calcskip']['regs']['dst'], res1['calcskip']['regs']['zone'], 23,
            )

        # 3. Clobber w23 inside the AreaNear block -> must fail closed and fall back to 0..31!
        img2 = bytearray(img1)
        struct.pack_into('<III', img2, 0x4180, _movz_w(23, 0), _movz_w(22, 1), B(0x4188, 0x402C))
        res2, why2 = phive_crowd.find_crowd_sites(bytes(img2), te0, ro0, data0)
        self.assertIsNotNone(res2, why2)
        assert res2 is not None
        self.assertNotIn('dist', res2['calcskip']['regs'])
        _, _, _, e2, _ = self._assemble_crowd(res2)
        self.assertEqual(e2, [('DM_OOT_CROWD', 0x2C0, 23, 1, 31)])


class MultiModuleSdkX18Tests(unittest.TestCase):
    def _run_patch_nso(self, nso_bytes: bytes, mod_name: str, extra_env: dict[str, str] | None = None):
        tmp_base = TOOLS_DIR.parents[2]
        with tempfile.TemporaryDirectory(dir=str(tmp_base) if os.name == 'nt' else None) as tmp:
            tpath = Path(tmp)
            tools = tpath / 'dm/tools'
            prof = tpath / 'dm/games/TESTW15'
            tools.mkdir(parents=True)
            prof.mkdir(parents=True)
            for f in TOOLS_DIR.iterdir():
                if f.is_file():
                    shutil.copy2(f, tools / f.name)
            (prof / 'game.tsv').write_text('', encoding='utf-8')
            (prof / 'patches.py').write_text('BINDING = []\n', encoding='utf-8')
            src = tpath / f'{mod_name}.nso'
            src.write_bytes(nso_bytes)
            out = tpath / 'out'
            out.mkdir()
            env = {k: v for k, v in os.environ.items() if k != 'DM_X18_AUTO'}
            env.update({'DM_GAME': 'TESTW15', 'DM_GAMES_DIR': '', 'DM_REWRITE_J': '1'})
            if extra_env:
                env.update(extra_env)
            r = subprocess.run(
                [sys.executable, '-B', str(tools / 'patch_nso.py'), str(src), str(out), mod_name],
                env=env, capture_output=True, text=True, check=True,
            )
            fx = dict(
                line[2:].split('\t')
                for line in (out / f'{mod_name}.fixups.tsv').read_text(encoding='utf-8').splitlines()
                if line.startswith('# ')
            )
            patched = (out / f'{mod_name}.patched.bin').read_bytes()
            changed = (out / f'{mod_name}.changed.tsv').read_text(encoding='utf-8')
            return r.stdout, fx, patched, changed

    def test_sdk_8site_auto_rename_layout_guard_and_unicorn(self):
        """Synthetic sdk NSO with 8-site whole-fn + 8-site loop-region and KEY_PAGE_OFF=0xc000:
        verifies default DM_X18_AUTO=8 auto-rewrites both, emits SWITCH_STATE_OFF + ENV:DM_X18_RENAME,
        advances PATCH_OFF past SW_STATE_OFF (0xc000 -> 0x20000), excludes rtld and <8-site modules,
        and executes bit-exact under Unicorn 2.1.4 for DM_X18_RENAME=1 vs 0."""
        bid = '15151515151515151515151515151515'

        # Function 1 (0x100): whole-function candidate with exactly 8 x18 sites in a loop
        f1 = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(8):
            f1.append(_addi64(18, 18, (k % 5) + 1))
        f1 += [
            _sub_w_imm(0, 0, 1),
            _cbnz_w(0, 0x100 + 4 * (2 + 8 + 1), 0x108),
            _mov_x(0, 18),
            LDP_POST(29, 30, 31, 16),
            RET,
        ]

        # Function 2 (0x300): refused whole-fn (reads stack arg [sp, #0x20] above entry sp),
        # contains a call-free loop [0x30c, 0x334) with exactly 8 x18 sites + [sp, #0x10] shift!
        f2 = [
            STP_PRE(29, 30, 31, -32),       # 0x300
            LDRX(4, 31, 0x20 // 8),         # 0x304: stack arg above entry sp -> refuses whole-fn
            STRX(4, 31, 0x10 // 8),         # 0x308: local slot
            # Loop region [0x30c, 0x334): 8 x18 sites
            LDRX(5, 31, 0x10 // 8),         # 0x30c: shifted by +16 inside loop copy
            _add_x_reg(18, 18, 5),          # 0x310: x18 site #1
        ]
        for k in range(7):
            f2.append(_addi64(18, 18, (k % 3) + 1))  # x18 sites #2..#8
        f2 += [
            _sub_w_imm(0, 0, 1),
            _cbnz_w(0, 0x300 + 4 * (5 + 7 + 1), 0x30C),
            _mov_x(0, 18),
            LDP_POST(29, 30, 31, 32),
            RET,
        ]

        sdk_nso = _build_synthetic_nso({0x100: f1, 0x300: f2}, bid)

        # 1. Rewrite as 'sdk' with default DM_X18_AUTO (=8)
        stdout, fx, patched, changed = self._run_patch_nso(sdk_nso, 'sdk')
        self.assertNotIn('[RED]', stdout)
        self.assertIn('sdk: x18 auto-rename (DM_X18_AUTO=8): 1 whole functions (9 sites), 1 loop regions (8 sites)', stdout)
        kp = int(fx['KEY_PAGE_OFF'], 16)
        sw = int(fx['SWITCH_STATE_OFF'], 16)
        po = int(fx['PATCH_OFF'], 16)
        self.assertEqual(kp, 0xC000)
        self.assertEqual(sw, 0x10000)
        self.assertEqual(po, 0x20000, '64 KB collision guard must advance PATCH_OFF past SW_STATE_OFF + 0x4000')
        self.assertGreaterEqual(po, kp + 0x8000)
        self.assertEqual(fx['ENV:DM_X18_RENAME:1:1:1'], f'{xr.STATE_WORD:#x}')
        self.assertIn('0x100\t', changed)
        self.assertIn('0x30c\t', changed)

        # 2. Rewrite same NSO as 'rtld': must NOT auto-rename or allocate a switch page
        out_rtld, fx_rtld, _, _ = self._run_patch_nso(sdk_nso, 'rtld')
        self.assertNotIn('[RED]', out_rtld)
        self.assertNotIn('x18 auto-rename', out_rtld)
        self.assertNotIn('SWITCH_STATE_OFF', fx_rtld)
        self.assertNotIn('ENV:DM_X18_RENAME:1:1:1', fx_rtld)

        # 3. Tiny synthetic sdk NSO with only 7 x18 sites (< 8): must NOT allocate SWITCH_STATE_OFF or shift PATCH_OFF
        f_tiny = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(6):
            f_tiny.append(_addi64(18, 18, k + 1))
        f_tiny += [_mov_x(0, 18), LDP_POST(29, 30, 31, 16), RET]  # 7 total x18 instructions (< 8)
        tiny_nso = _build_synthetic_nso({0x100: f_tiny}, '16161616161616161616161616161616')
        out_tiny, fx_tiny, _, _ = self._run_patch_nso(tiny_nso, 'sdk')
        self.assertNotIn('[RED]', out_tiny)
        self.assertNotIn('SWITCH_STATE_OFF', fx_tiny)
        self.assertNotIn('ENV:DM_X18_RENAME:1:1:1', fx_tiny)
        self.assertEqual(int(fx_tiny['PATCH_OFF'], 16), 0x10000)

        # 4. Unicorn 2.1.4 execution of sdk.patched.bin: DM_X18_RENAME=1 vs 0 across 60 trials
        if uc is None or arm is None:
            self.skipTest('unicorn not installed')
        assert uc is not None and arm is not None
        x_regs = tuple(getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(29)) + (
            arm.UC_ARM64_REG_FP,
            arm.UC_ARM64_REG_LR,
        )
        rng = random.Random(20261505)
        for fn_entry in (0x100, 0x300):
            for _ in range(30):
                iters = rng.randint(1, 8)
                init_k18 = rng.getrandbits(64)
                stack_arg = rng.getrandbits(64)
                init_x16 = rng.getrandbits(64)
                init_x17 = rng.getrandbits(64)

                def run_sdk(sw_val, fn_entry=fn_entry, iters=iters, init_k18=init_k18,
                            stack_arg=stack_arg, init_x16=init_x16, init_x17=init_x17):
                    assert uc is not None and arm is not None
                    mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                    img_sz = (len(patched) + 0xFFFF) & ~0xFFFF
                    mu.mem_map(0, max(img_sz, 0x40000))
                    mu.mem_map(TSD_PAGE, 0x10000)
                    mu.mem_map(STACK, 0x10000)
                    mu.mem_write(0, patched)
                    # Key page slots: K18=0 -> offset 0x100 in TSD_PAGE
                    struct.pack_into('<Q', (kb := bytearray(32)), 0, 0x100)
                    struct.pack_into('<Q', kb, 8, 0x108)
                    struct.pack_into('<Q', kb, 16, 0x110)
                    struct.pack_into('<Q', kb, 24, 0x118)
                    mu.mem_write(kp, bytes(kb))
                    mu.mem_write(TSD_PAGE + 0x100, struct.pack('<Q', init_k18))
                    mu.mem_write(sw + xr.STATE_WORD, struct.pack('<I', sw_val))
                    mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, TSD_PAGE)

                    init_sp = STACK + 0x8000
                    mu.mem_write(init_sp, struct.pack('<Q', stack_arg))
                    mu.reg_write(arm.UC_ARM64_REG_SP, init_sp)
                    for r in range(19, 30):
                        mu.reg_write(x_regs[r], 0xCAFE000000000000 | r)
                    mu.reg_write(x_regs[0], iters)
                    mu.reg_write(x_regs[16], init_x16)
                    mu.reg_write(x_regs[17], init_x17)
                    mu.reg_write(x_regs[18], 0xDEAD181818181818)
                    ret_addr = 0x3FF0
                    mu.reg_write(arm.UC_ARM64_REG_LR, ret_addr)
                    mu.emu_start(fn_entry, ret_addr, count=20000)
                    self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_PC), ret_addr)
                    self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_SP), init_sp)
                    k18_out = struct.unpack('<Q', mu.mem_read(TSD_PAGE + 0x100, 8))[0]
                    callee = tuple(mu.reg_read(x_regs[r]) for r in range(19, 30))
                    return mu.reg_read(x_regs[0]), k18_out, callee

                res_off = run_sdk(0)
                res_on = run_sdk(1)
                self.assertEqual(res_on, res_off, f'sdk fn {fn_entry:#x}: DM_X18_RENAME=1 != 0')


if __name__ == '__main__':
    unittest.main()
