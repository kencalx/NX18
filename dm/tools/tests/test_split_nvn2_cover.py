"""shader_split: pixel_input_cover reads a pixel shader's input map from its SPH (dmsh_meshstage.pixel_reads: byte 0x18 + n for generic input n). An NVN code area has a 0x30-byte header
before the SPH; an NVN2 (Switch 2) code area starts with the SPH. Read 0x30 on, an NVN2 shader's "inputs" were its SPH's +0x48..: the colour target mask and the first instruction words,
so every single-stage Switch 2 game got a cover of one pixel shader reading input 0 (Star Fox: 1,148 of its 1,305 pixel shaders read another input; Pokopia: 83,041 of 105,534), and
its vertex shaders were padded for that input alone (upstream NXNative 1a54371cf). No game files."""
import struct
import sys
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools/fuzz'))
import fuzz_shader_split as fz   # shader_split with a profile
ss = fz.ss


def sph(inputs, target=0xf):
    """A pixel SPH (0x50 bytes): word 0 type 2, shader type 5; the generic inputs it reads at 0x18 + n; the colour target mask at +0x48"""
    s = bytearray(0x50); struct.pack_into('<I', s, 0, 0x000c5482)
    for n in inputs: s[0x18 + n] = 0xaa   # four components, perspective
    struct.pack_into('<I', s, 0x48, target)
    return bytes(s)


def nvn2(inputs):
    ctl = bytearray(0xd8); ctl[:4] = ss.CTL_MAGIC; ctl[4:8] = b'\xc9\0\0\0'; ctl[0x56] = 1
    return bytes(ctl), sph(inputs) + bytes(0x30)


def nvn(inputs):
    ctl = bytearray(0x880); ctl[:4] = ss.CTL_MAGIC
    return bytes(ctl), bytes(0x30) + sph(inputs)


class Nvn2CoverAtTheSph(unittest.TestCase):
    def test_an_nvn2_pixel_shader_is_read_at_its_code_start(self):
        shaders = {'a': nvn2([0, 3]), 'b': nvn2([3, 5, 6]), 'c': nvn2([0]), 'd': nvn2([])}
        self.assertEqual(ss.pixel_input_cover(shaders), ['b', 'a'])   # greedy: the widest first, then what is left

    def test_the_colour_target_mask_is_no_input(self):
        # 0x30 on, each of these read "input 0" (the target mask at SPH +0x48) and nothing else
        shaders = {'a': nvn2([4]), 'b': nvn2([])}
        self.assertEqual(ss.pixel_input_cover(shaders), ['a'])

    def test_an_nvn_pixel_shader_keeps_its_header(self):
        shaders = {'a': nvn([1, 2]), 'b': nvn([2]), 'c': nvn([7])}
        self.assertEqual(ss.pixel_input_cover(shaders), ['a', 'c'])


if __name__ == '__main__':
    unittest.main()
