"""nvdisasm_shader.py's choice of a shader and of its instruction bytes, on synthetic package records (no game, no VM: the disassembly itself needs NVIDIA's nvdisasm)."""
import struct
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import nvdisasm_shader as nd   # noqa: E402

SPH = bytes(range(0x80))   # stands for a header: never in the instructions given to nvdisasm


def record(key, code, ctl):   # shader_split.py's layout: the marker, the key at +0x08, the code area from +0x38, then the control section
    return b'BTCDBTCD' + bytes.fromhex(key) + bytes(0x38 - 16) + code + ctl


def nvn2_ctl(inst_len):   # magic, version 0xc9, the instructions' length at +0x38
    ctl = bytearray(0x100); struct.pack_into('<II', ctl, 0, 0x98761234, 0xc9); struct.pack_into('<I', ctl, 0x38, inst_len)
    return bytes(ctl)


def nvn1_ctl(c1):   # version 1, 0x880 bytes, c1 from +0x700
    ctl = bytearray(0x880); struct.pack_into('<II', ctl, 0, 0x98761234, 1); struct.pack_into('<II', ctl, 0x700, c1, c1)
    return bytes(ctl)


class Instructions(unittest.TestCase):
    def test_switch_2_graphics_stage_loses_its_sph_and_what_follows_the_instructions(self):
        code = SPH + b'\x11' * 32 + b'\xc1' * 0x100   # two instructions, then the c1 segment
        arch, inst = nd.instructions(record('00' * 8, code, nvn2_ctl(0xa0)), 'ps')
        self.assertEqual((arch, inst), ('SM86', b'\x11' * 32))

    def test_switch_2_compute_is_whole(self):
        arch, inst = nd.instructions(record('00' * 8, b'\x22' * 48, nvn2_ctl(48)), 'cs')
        self.assertEqual((arch, inst), ('SM86', b'\x22' * 48))

    def test_switch_1_graphics_stage_starts_at_a_control_word(self):
        code = SPH + b'\x33' * 64 + b'\xc1' * 0x100
        arch, inst = nd.instructions(record('00' * 8, code, nvn1_ctl(0xc0)), 'vs')
        self.assertEqual((arch, inst), ('SM53', b'\x33' * 64))

    def test_switch_1_compute_behind_a_header_starts_at_0x100(self):
        code = bytes.fromhex('79563412') + bytes(0xfc) + b'\x44' * 32
        self.assertEqual(nd.instructions(record('00' * 8, code, nvn1_ctl(0x120)), 'cs'), ('SM53', b'\x44' * 32))

    def test_no_control_section(self):
        with self.assertRaises(ValueError):
            nd.instructions(b'BTCDBTCD' + bytes(0x100), 'ps')


class Find(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        self.pkg = Path(tmp.name) / 'shader' / 'pkg'; self.pkg.mkdir(parents=True)
        (self.pkg / 'ps_a.bin').write_bytes(record('0123456789abcdef', SPH + bytes(16), nvn2_ctl(0x90)) + record('0123aaaaaaaaaaaa', SPH + bytes(16), nvn2_ctl(0x90)))
        (self.pkg / 'vs_b.bin').write_bytes(record('fedcba9876543210', SPH + bytes(32), nvn1_ctl(0xa0)))

    def test_build_folder_finds_its_packages(self):
        self.assertEqual(nd.package_dir(str(self.pkg.parents[1])), str(self.pkg))

    def test_by_key_prefix_and_index(self):
        self.assertEqual([(n, i) for n, i, _, _ in nd.find(str(self.pkg), 'fedcba')], [('vs_b.bin', 0)])
        self.assertEqual([k for _, _, k, _ in nd.find(str(self.pkg), '0123')], ['0123456789abcdef', '0123aaaaaaaaaaaa'])   # ambiguous: main() refuses it
        self.assertEqual([k for _, _, k, _ in nd.find(str(self.pkg), 'ps_a.bin:1')], ['0123aaaaaaaaaaaa'])


if __name__ == '__main__':
    unittest.main()
