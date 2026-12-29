#!/usr/bin/env python3
"""Unit tests for dm/tools/unity_aspect.py (Unity Camera::get_aspect CAMERA_ASPECT matcher)."""
from pathlib import Path
import struct
import sys
import types
import unittest

TOOLS = Path(__file__).resolve().parents[1]
if str(TOOLS) not in sys.path:
    sys.path.insert(0, str(TOOLS))

import nso_asm  # noqa: E402
import unity_aspect  # noqa: E402


class UnityAspectTests(unittest.TestCase):
    def _build_synthetic_unity_img(self, *, ambig_fdiv: bool = False):
        text_end = 0x200
        ro_off = 0x200
        data_off = 0x300
        buf = bytearray(0x400)

        # Put name strings in .rodata (with leading NUL as Unity's icall table expects)
        tfr_str = b'\0UnityEngine.Application::set_targetFrameRate\0'
        asp_str = b'\0UnityEngine.Camera::get_aspect\0'
        buf[ro_off:ro_off + len(tfr_str)] = tfr_str
        asp_pos = ro_off + 0x60
        buf[asp_pos:asp_pos + len(asp_str)] = asp_str

        # Function 0x40: thunk `b 0x80`
        struct.pack_into('<I', buf, 0x40, nso_asm.B(0x40, 0x80))
        # Function 0x80: fdiv s0, s0, s2; ret (optionally two fdiv s0 to verify ambiguity rejection)
        struct.pack_into('<I', buf, 0x80, 0x1E221800)  # fdiv s0, s0, s2
        if ambig_fdiv:
            struct.pack_into('<I', buf, 0x84, 0x1E211800)  # fdiv s0, s0, s1
            struct.pack_into('<I', buf, 0x88, 0xD65F03C0)  # ret
        else:
            struct.pack_into('<I', buf, 0x84, 0xD65F03C0)  # ret

        rel = {
            data_off + 0x00: ro_off + 1,   # set_targetFrameRate name
            data_off + 0x08: asp_pos + 1,  # get_aspect name
            data_off + 0x10: 0x20,         # set_targetFrameRate fn
            data_off + 0x18: 0x40,         # get_aspect fn (thunk -> 0x80)
        }
        return bytes(buf), text_end, ro_off, data_off, rel

    def test_finds_single_fdiv_s0_through_thunk(self):
        img, text_end, ro_off, data_off, rel = self._build_synthetic_unity_img()
        sites, why = unity_aspect.find(img, text_end, ro_off, data_off, rel=rel)
        self.assertEqual(sites, (0x80,))
        self.assertIn('0x80', why)

    def test_rejects_ambiguous_multiple_fdiv_s0(self):
        img, text_end, ro_off, data_off, rel = self._build_synthetic_unity_img(ambig_fdiv=True)
        sites, _ = unity_aspect.find(img, text_end, ro_off, data_off, rel=rel)
        self.assertEqual(sites, ())

    def test_returns_empty_for_non_unity_binary(self):
        sites, _ = unity_aspect.find(bytes(0x400), 0x200, 0x200, 0x300, rel={})
        self.assertEqual(sites, ())

    def test_emit_stub_layout(self):
        emitted = []
        ctx = types.SimpleNamespace(
            here=lambda: 0x4000 + len(emitted) * 4,
            emit=emitted.append,
            state=0x8000,
        )
        entry = unity_aspect.emit_stub(ctx, 0x80, 0x1E221800, nso_asm.ADDI, nso_asm.ADRP, nso_asm.B)
        self.assertEqual(entry, 0x4000)
        self.assertEqual(len(emitted), 10)
        self.assertEqual(emitted[0], 0x1E221800)  # original fdiv preserved first
        self.assertEqual(emitted[7], 0x889FFE11)  # stlr w17, [x16] ack


if __name__ == '__main__':
    unittest.main()
