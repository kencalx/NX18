#!/usr/bin/env python3
"""Unit tests for dm/tools/ue_aspect.py (Unreal Engine 4/5 CAMERA_ASPECT hook)."""
import os, struct, sys, types, unittest

TOOLS = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
sys.path.insert(0, TOOLS)
import nso_asm, ue_aspect


def _pack(*words):
    return struct.pack(f'<{len(words)}I', *words)


class TestUEAspect(unittest.TestCase):
    def test_ue427_inline_convergence(self):
        # Synthetic UE 4.27 CalculateProjectionMatrixGivenView:
        #   0x100: mov w8, #0x68aa; movk w8, #0x3712, lsl #16
        #   0x120: str s2, [x19, #0x50]   (M[0][0])
        #   0x124: str d0, [x19, #0x70]   (OffCenterProjectionOffset)
        #   0x128: ldp d9, d8, [sp, #0x60] (convergence epilogue)
        img = bytearray(0x400)
        struct.pack_into('<II', img, 0x100, 0x528d1548, 0x72a6e248)
        struct.pack_into('<III', img, 0x120, 0xbd005262, 0xfd003a60, 0x6d4623e9)
        sites, why = ue_aspect.find(bytes(img), len(img))
        self.assertEqual(sites, ((0x128, 19, False),))
        self.assertIn('0x128(x19,f32)', why)

    def test_ue418_cold_block_convergence(self):
        # Synthetic UE 4.18 (FF7R) cold-block layout:
        #   0x100: stp q6, q4, [x19, #0x50]
        #   0x104: ldr x8, [x27]          (convergence target)
        #   0x200: mov w8, #0x68aa; movk w8, #0x3712, lsl #16; fmov s8, w8; b 0x100
        #   0x220: str d0, [x19, #0x70]; b 0x104
        img = bytearray(0x400)
        struct.pack_into('<II', img, 0x100, 0xad029266, 0xf9400368)
        struct.pack_into('<IIII', img, 0x200, 0x528d1548, 0x72a6e248, 0x1e270108, nso_asm.B(0x20c, 0x100))
        struct.pack_into('<II', img, 0x220, 0xfd003a60, nso_asm.B(0x224, 0x104))
        sites, _ = ue_aspect.find(bytes(img), len(img))
        self.assertEqual(sites, ((0x104, 19, False),))

    def test_rejects_non_relocatable_site(self):
        # Convergence instruction is a branch (ret / b) -> must be rejected.
        img = bytearray(0x400)
        struct.pack_into('<II', img, 0x100, 0x528d1548, 0x72a6e248)
        struct.pack_into('<III', img, 0x120, 0xbd005262, 0xfd003a60, 0xd65f03c0)  # ret
        sites, _ = ue_aspect.find(bytes(img), len(img))
        self.assertEqual(sites, ())

    def test_ue427_rodata_pool_offcenter_anchor(self):
        # Synthetic UE 4.27 (SMT V: Vengeance) where 0.001f*PI/360.0f is in .rodata (no mov/movk),
        # matched via the OffCenterProjectionOffset SIMD sequence + [x19, #0x50] + [x19, #0x70].
        img = bytearray(0x400)
        struct.pack_into('<I', img, 0x100, 0xbd005262)   # str s2, [x19, #0x50]
        struct.pack_into('<IIII', img, 0x120,
                         0x0f026401,   # movi v1.2s, #0x40, lsl #24
                         0x2e20fc40,   # fdiv v0.2s, v2.2s, v0.2s
                         0xfd003a60,   # str d0, [x19, #0x70]
                         0x6d4623e9)   # ldp d9, d8, [sp, #0x60]
        sites, why = ue_aspect.find(bytes(img), len(img))
        self.assertEqual(sites, ((0x12c, 19, False),))
        self.assertIn('0x12c(x19,f32)', why)

    def test_ue426_fneg_offcenter_anchor(self):
        # Synthetic Square Enix UE 4.26 (FINAL FANTASY VII REBIRTH) where OffCenterProjectionOffset
        # is negated directly (`fneg v0.2s, v0.2s; str d0, [x19, #0x70]; b epilogue`) with .rodata floats.
        img = bytearray(0x400)
        struct.pack_into('<I', img, 0x100, 0xad028a61)   # stp q1, q2, [x19, #0x50]
        struct.pack_into('<I', img, 0x120, 0x6d4223e9)   # ldp d9, d8, [sp, #0x20] (convergence)
        struct.pack_into('<III', img, 0x140,
                         0x2ea0f800,   # fneg v0.2s, v0.2s
                         0xfd003a60,   # str d0, [x19, #0x70]
                         0x17fffff6)   # b 0x120
        sites, why = ue_aspect.find(bytes(img), len(img))
        self.assertEqual(sites, ((0x120, 19, False),))
        self.assertIn('0x120(x19,f32)', why)

    def test_ue5_f64_lwc_projection(self):
        # Synthetic UE5 LWC (Final Fantasy Resonance) double-precision FMatrix44d at [x19, #0xa0..#0x118].
        img = bytearray(0x400)
        struct.pack_into('<II', img, 0x100, 0x528d1548, 0x72a6e248)
        struct.pack_into('<IIII', img, 0x120,
                         0xfd005262,   # str d2, [x19, #0xa0]
                         0xfd007261,   # str d1, [x19, #0xe0]
                         0xfd000100,   # str d0, [x8]
                         0x6d4a23e9)   # ldp d9, d8, [sp, #0xa0]
        sites, why = ue_aspect.find(bytes(img), len(img))
        self.assertEqual(sites, ((0x12c, 19, True),))
        self.assertIn('0x12c(x19,f64)', why)
        buf = []
        ctx = types.SimpleNamespace(state=0x100000, here=lambda: 0x200000 + len(buf) * 4, emit=buf.append)
        ue_aspect.emit_stub(ctx, 0x12c, 19, 0x6d4a23e9, nso_asm.ADRP, nso_asm.B, is_f64=True)
        self.assertEqual(len(buf), 43)
        self.assertEqual(buf[-2], 0x6d4a23e9)

    def test_stub_encoding(self):
        buf = []
        ctx = types.SimpleNamespace(state=0x100000, here=lambda: 0x200000 + len(buf) * 4, emit=buf.append)
        entry = ue_aspect.emit_stub(ctx, 0x34cea30, 19, 0x6d4623e9, nso_asm.ADRP, nso_asm.B)
        self.assertEqual(entry, 0x200000)
        self.assertEqual(len(buf), 40)
        self.assertEqual(buf[-2], 0x6d4623e9)  # replayed instruction
        self.assertEqual(buf[-1], nso_asm.B(0x200000 + 39 * 4, 0x34cea34))


if __name__ == '__main__':
    unittest.main()
