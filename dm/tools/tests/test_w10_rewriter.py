"""Wave 10-7 regression tests for x18_rename, game_mods, unity_fps, and ue_*.py binary rewriters."""
import math
import os
import re
import struct
import sys
import tempfile
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1]
if str(TOOLS) not in sys.path:
    sys.path.insert(0, str(TOOLS))

import game_mods as gm  # noqa: E402
import ue_cvar  # noqa: E402
import ue_fixed_rate  # noqa: E402
import ue_malloc  # noqa: E402
import ue_region  # noqa: E402
import ue_ring  # noqa: E402
import unity_fps  # noqa: E402
import x18_rename as xr  # noqa: E402
from nso_asm import ADRP, B, BL  # noqa: E402

MD = xr.disassembler()
RET = 0xD65F03C0
LDR18 = 0xF9400012  # ldr x18, [x0]
PRO = 0xA9BF7BFD  # stp x29, x30, [sp, #-16]!
EPI = 0xA8C17BFD  # ldp x29, x30, [sp], #16


def _img(words, at=0x100, size=0x1000):
    b = bytearray(size)
    struct.pack_into(f'<{len(words)}I', b, at, *words)
    return b


class X18RenameHardening(unittest.TestCase):
    def test_plan_refuses_oob_and_negative_bounds(self):
        with self.assertRaises(xr.Refuse):
            xr.plan(b'\x00' * 16, 0, 32, md=MD)
        with self.assertRaises(xr.Refuse):
            xr.plan(b'\x00' * 16, -4, 4, md=MD)
        with self.assertRaises(xr.Refuse):
            xr.plan(b'\x00' * 16, 0, 1 << 63, md=MD)

    def test_unwind_and_leb_reject_truncated_or_malformed(self):
        with self.assertRaises(ValueError):
            xr._uleb(b'\x80' * 12, 0)
        with self.assertRaises(ValueError):
            xr._sleb(b'\x80' * 12, 0)
        with self.assertRaises(ValueError):
            xr._ptr(b'\x00\x01', 0, 0x03)
        with self.assertRaises(ValueError):
            xr.unwind(b'\x00' * 16, [(0x100, 0)])
        with self.assertRaises(ValueError):
            xr.unwind(b'\x00' * 16, [(0x100, 0x1000)])

    def test_retarget_rejects_unaligned_branch_target(self):
        with self.assertRaises(xr.Refuse):
            xr.retarget(B(0x100, 0x200), 0x100, 0x202)
        with self.assertRaises(xr.Refuse):
            xr.retarget(0xB4000040, 0x100, 0x106)
        with self.assertRaises(xr.Refuse):
            xr.retarget(0x36000040, 0x100, 0x105)

    def test_build_refuses_out_of_range_or_unaligned_state_word(self):
        img = _img([LDR18, RET])
        p = xr.plan(img, 0x100, 0x108, md=MD)
        for bad_sw in (-4, 2, 0x4000, 0x10000):
            with self.assertRaises(xr.Refuse):
                xr.build(p, 0x10000, 0x8000, 0, 0xC000, state_word=bad_sw)

    def test_module_eh_refuses_throwing_tail_and_brout_and_accepts_nothrow_tail(self):
        img_tail = _img([LDR18, B(0x104, 0x400)])
        with self.assertRaisesRegex(xr.Refuse, 'free of exceptions'):
            xr.plan(img_tail, 0x100, 0x108, md=MD, fn_starts=frozenset({0x100, 0x400}),
                    eh=(False, set(), True), nothrow=lambda t: False)
        p = xr.plan(img_tail, 0x100, 0x108, md=MD, fn_starts=frozenset({0x100, 0x400}),
                    eh=(False, set(), True), nothrow=lambda t: t == 0x400)
        self.assertEqual(p['R'], 19)

        img_br = _img([LDR18, 0xD61F0000])  # br x0
        with self.assertRaisesRegex(xr.Refuse, 'indirect branch'):
            xr.plan(img_br, 0x100, 0x108, md=MD, eh=(False, set(), True), nothrow=lambda t: True)

    def test_tail_mid_cexit_mid_brout_refuse_nonzero_frame(self):
        img_tm = _img([PRO, LDR18, B(0x108, 0x404)])
        with self.assertRaisesRegex(xr.Refuse, 'still on the stack'):
            xr.plan(img_tm, 0x100, 0x10C, md=MD, fn_starts=frozenset({0x100, 0x400}))
        img_br = _img([PRO, LDR18, 0xD61F0000])
        with self.assertRaisesRegex(xr.Refuse, 'still on the stack'):
            xr.plan(img_br, 0x100, 0x10C, md=MD)

    def test_stack_regs_tracks_dynamic_arithmetic_and_postindex_above_sp(self):
        # stp x29, x30, [sp, #-16]!; mov x29, sp; add x29, x29, x0; ldr x18, [x29]; ldp; ret
        img = _img([PRO, 0x910003FD, 0x8B0003BD, 0xF94003B2, EPI, RET])
        with self.assertRaisesRegex(xr.Refuse, 'differs between paths'):
            xr.plan(img, 0x100, 0x118, md=MD)
        # stp; add x8, sp, #0; ldr x18, [x8], #16 (post-index moves x8 to entry sp >= 0!)
        img2 = _img([PRO, 0x910003E8, 0xF8410512, EPI, RET])
        with self.assertRaisesRegex(xr.Refuse, 'at or above its entry sp'):
            xr.plan(img2, 0x100, 0x114, md=MD)

    def test_switch2_pauth_with_x18_renames_and_verifies_zero_surviving_x18(self):
        # pacibsp; stp x29, x30, [sp, #-16]!; ldr x18, [x0]; pacia x18, x1; blraa x18, x2; ldp; retab
        words = [0xD503237F, PRO, LDR18, 0xDAC10032, 0xD73F0A42, EPI, 0xD65F0FFF]
        img = _img(words)
        p = xr.plan(img, 0x100, 0x100 + 4 * len(words), md=MD)
        out, _, off = xr.build(p, 0x10000, 0x8000, 0, 0xC000)
        for idx, w in enumerate(out):
            if idx == off:
                continue
            insl = list(MD.disasm(struct.pack('<I', w), 0x10000 + 4 * idx))
            self.assertEqual(len(insl), 1)
            self.assertNotIn(18, xr.used(insl[0]))
            self.assertNotRegex(insl[0].op_str, r'\b[xw]18\b')

    def test_unwind_accepts_switch2_pauth_zRB_augmentation(self):
        # Switch 2 PAuth CIE uses "zRB" where 'B' (PAC B-key) consumes 0 augmentation bytes
        cie_body = b'\x00\x00\x00\x00' + b'\x01' + b'zRB\x00' + b'\x04\x7c\x1e' + b'\x01\x1b'
        cie = struct.pack('<I', len(cie_body)) + cie_body
        fde_off = len(cie)
        fde_body = struct.pack('<Iii', fde_off + 4, 0x100, 0x20) + b'\x00'
        fde = struct.pack('<I', len(fde_body)) + fde_body
        img = cie + fde
        eh_map, module_eh = xr.unwind(img, [(0x100, fde_off)])
        self.assertIn(0x100, eh_map)
        self.assertFalse(module_eh)


class GameModsHardening(unittest.TestCase):
    def test_reloc_slots_short_and_oob_tables(self):
        self.assertEqual(gm.reloc_slots(b''), set())
        self.assertEqual(gm.reloc_slots(b'\x00' * 4), set())
        bad = bytearray(0x100)
        struct.pack_into('<I', bad, 4, 0x10)
        bad[0x10:0x14] = b'MOD0'
        struct.pack_into('<i', bad, 0x14, 0x10)
        struct.pack_into('<qQ', bad, 0x20, 7, 0x1000)  # OOB DT_RELA
        struct.pack_into('<qQ', bad, 0x30, 8, 240)
        struct.pack_into('<qQ', bad, 0x40, 36, 0x2000)  # OOB DT_RELR
        struct.pack_into('<qQ', bad, 0x50, 35, 64)
        self.assertEqual(gm.reloc_slots(bytes(bad)), set())

    def test_nso_with_image_rejects_truncated_header_and_short_image(self):
        with self.assertRaises(gm.ModError):
            gm.nso_with_image(b'NSO0' + b'\x00' * 32, bytearray(0x1000))
        hdr = bytearray(0x100)
        hdr[:4] = b'NSO0'
        struct.pack_into('<III', hdr, 0x10, 0x100, 0, 0x200)
        struct.pack_into('<III', hdr, 0x20, 0x300, 0x200, 0)
        struct.pack_into('<III', hdr, 0x30, 0x300, 0x200, 0)
        with self.assertRaises(gm.ModError):
            gm.nso_with_image(bytes(hdr), bytearray(0x100))

    def test_adapt_aspect_guards_invalid_target_and_width_overflow(self):
        with self.assertRaises(gm.ModError):
            gm.adapt_aspect([], 'test', [], target=0.0)
        with self.assertRaises(gm.ModError):
            gm.adapt_aspect([], 'test', [], target=float('nan'))
        # Width 2560, height 1080 MOVZ pair with extreme target > 0xFFFF/1080 must not wrap 16-bit imm
        w_movz = 0x52800000 | (2560 << 5) | 0
        h_movz = 0x52800000 | (1080 << 5) | 1
        recs = [(0x100, struct.pack('<2I', w_movz, h_movz))]
        rep = []
        out = gm.adapt_aspect(recs, 'test', rep, target=100.0)
        self.assertEqual(out, recs)

    def test_mod_name_uses_posix_slashes(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            p = root / 'exefs_patches' / '60FPS' / '0011223344556677.ips'
            p.parent.mkdir(parents=True)
            p.write_bytes(b'PATCHEOF')
            self.assertEqual(gm.mod_name(p, root), 'exefs_patches/60FPS')


class EngineAnalyzersHardening(unittest.TestCase):
    def test_unity_fps_oob_and_short_buffers(self):
        self.assertEqual(unity_fps.find(b'', 100, 100, 200)[0], {})
        self.assertIsNone(unity_fps.follow(b'\x00' * 16, 16, 32))
        self.assertIsNone(unity_fps.target_fps(b'\x00' * 16, 12, 16))
        self.assertIsNone(unity_fps.vsync_count(b'\x00' * 16, 12, 16))
        self.assertIsNone(unity_fps.context_global(b'\x00' * 16, 8, 16))

    def test_ue_cvar_unaligned_and_pauth_boundaries(self):
        b = bytearray(0x102)
        b[0x80:0x89] = b't.MaxFPS\0'
        struct.pack_into('<2I', b, 0x78, ADRP(0, 0x78, 0), 0x91020001)
        self.assertIsNone(ue_cvar.find(bytes(b), 0x7E, 0x80, 0x100, 't.MaxFPS')[0])
        # base_of stops at Switch 2 retab (0xD65F0FFF) and blraa
        code = bytearray(0x40)
        struct.pack_into('<3I', code, 0, ADRP(22, 0, 0x4000), 0xD65F0FFF, 0xD503201F)
        word = lambda a: struct.unpack_from('<I', code, a)[0]
        self.assertIsNone(ue_cvar.base_of(word, len(code), 22, 8))

    def test_ue_malloc_short_and_oob_reloc(self):
        self.assertIsNone(ue_malloc.find(b'\x00' * 4, 4, 4, 4)[0])
        img = bytearray(0x200)
        img[0x100:0x108] = b'Binned3\0'
        struct.pack_into('<3I', img, 0x40, ADRP(0, 0x40, 0), 0x91040000, RET)
        struct.pack_into('<I', img, 4, 0x60)
        img[0x60:0x64] = b'MOD0'
        struct.pack_into('<i', img, 0x64, 0x10)
        struct.pack_into('<qQ', img, 0x70, 7, 0xA0)
        struct.pack_into('<qQ', img, 0x80, 8, 24)
        struct.pack_into('<QQq', img, 0xA0, 0x1000, 1027, 0x40)
        self.assertIsNone(ue_malloc.find(bytes(img), 0x100, 0x100, 0x180)[0])

    def test_ue_fixed_rate_short_and_oob_flag(self):
        self.assertIsNone(ue_fixed_rate.find(b'\x00' * 4, 4, 4, 4)[0])
        b = bytearray(0x100)
        b[0x40:0x40 + 19] = b'bUseFixedFrameRate\0'
        self.assertIsNone(ue_fixed_rate.flag(bytes(b), 0x40, 0x40, 0x80, {0xF0: 0x40}))
        b[0x80 + 24] = 0x0C
        self.assertIsNone(ue_fixed_rate.flag(bytes(b), 0x40, 0x40, 0x80, {0x80: 0x40, 0x88: 0x3C}))

    def test_ue_region_undecodable_word_and_oob_plt(self):
        b = bytearray(0x100)
        struct.pack_into('<2I', b, 0x20, 0xFFFFFFFF, BL(0x24, 0x80))
        got, why = ue_region.size_store(bytes(b), 0x24, 0x20, MD)
        self.assertIsNone(got)
        self.assertIn('no base variable', why)
        # OOB DT_PLTRELSZ in plt_stubs must not crash or hang
        bad = bytearray(0x100)
        struct.pack_into('<I', bad, 4, 0x10)
        bad[0x10:0x14] = b'MOD0'
        struct.pack_into('<i', bad, 0x14, 0x10)
        struct.pack_into('<qQ', bad, 0x20, 20, 7)
        struct.pack_into('<qQ', bad, 0x30, 23, 0x80)
        struct.pack_into('<qQ', bad, 0x40, 2, 0xFFFFFF00)
        self.assertEqual(ue_region.plt_stubs(bytes(bad), 0x100, ue_region.ALLOCATE), set())

    def test_ue_ring_rejects_negative_var_and_wrong_adrp_reg(self):
        b = bytearray(0x2000)
        b[0x1000:0x1000 + 44] = 'nvn.NumBufferedFrames'.encode('utf-16-le') + b'\0\0'
        # adrp x1, #0x1000; add x1, x1, #0; adrp x2, #-0x1000; add x2, x2, #0
        struct.pack_into('<4I', b, 0, ADRP(1, 0, 0x1000), 0x91000021, 0xF0FFFFE2, 0x91000042)
        res = ue_ring.find(bytes(b), 0x1000, 0x1000, 0x2000)
        self.assertIsNone(res[0])
        self.assertIn('outside the image', res[3])
        # adrp x0 (NOT x1!) before add x1, x1, #0 must NOT match
        b2 = bytearray(0x2000)
        b2[0x1000:0x1000 + 44] = 'nvn.NumBufferedFrames'.encode('utf-16-le') + b'\0\0'
        struct.pack_into('<4I', b2, 0, ADRP(0, 0, 0x1000), 0x91000021, ADRP(2, 8, 0x1000), 0x91000042)
        self.assertIsNone(ue_ring.registered(bytes(b2), 0x1000, 0x1000))


if __name__ == '__main__':
    unittest.main()
