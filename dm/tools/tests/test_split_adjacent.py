"""A control section in main paired with its code area by a relocated record (shader_split.raw_shaders), with synthetic shader bytes: Tomodachi Life's 0x28-byte record puts the control
pointer first, then the headed code pointer, a zero word and the two lengths, both checked against the control section (upstream cec5ff248)."""
import contextlib
import io
import struct
import unittest

from dm.tools.tests.test_split_gzip import fz, ss


def compute():
    ctl = bytearray(fz.VS[0]); code = bytearray(0x100)
    struct.pack_into('<I', ctl, 0x704, len(code))
    struct.pack_into('<3I', ctl, 0x748, 64, 1, 1)   # a compute shader's thread group
    struct.pack_into('<Q', code, 0, 1); struct.pack_into('<Q', code, 8, 0xe30000000007000f)
    return bytes(ctl), bytes(code)


def image(ctl, code, neighbour):
    """A module image with DT_RELR relocations at 0x80 naming the slots 0x100 and 0x108: {control at 0x2000, code at 0x1000, 0, control length, code length}"""
    img = bytearray(0x3000)
    struct.pack_into('<I', img, 4, 0x20)
    struct.pack_into('<i', img, 0x24, 0x10)
    struct.pack_into('<6Q', img, 0x30, 36, 0x80, 35, 16, 0, 0)
    struct.pack_into('<2Q', img, 0x80, 0x100, 0x108)
    struct.pack_into('<5Q', img, 0x100, 0x2000, 0x1000, 0, len(ctl), len(code))
    img[0x1000:0x1000 + len(code)] = code
    img[0x2000 - len(neighbour):0x2000] = neighbour
    img[0x2000:0x2000 + len(ctl)] = ctl
    return img


class ControlFirst(unittest.TestCase):
    def setUp(self):
        ctl, instructions = compute()
        self.code = ss.CS_MAGIC + bytes(0xfc) + instructions
        ctl = bytearray(ctl); struct.pack_into('<2I', ctl, 0x700, len(self.code), len(self.code)); self.ctl = bytes(ctl)
        self.neighbour = instructions + bytes(0x100)   # bytes right before the control section that pass a compute shader's checks: what adjacency would take

    def test_the_record_names_the_code(self):
        found = ss.raw_shaders(bytes(image(self.ctl, self.code, self.neighbour)), 'main')
        self.assertEqual([v[1:] for v in found], [('cs', self.ctl, self.code)])

    def test_a_length_that_disagrees_takes_nothing_from_the_record(self):
        # NX 18's reader then looks only for a code area the code builds the address of (upstream's newer adjacency fallback would take the neighbour): none here, so a red line
        img = image(self.ctl, self.code, self.neighbour)
        struct.pack_into('<Q', img, 0x118, len(self.ctl) - 8)
        with contextlib.redirect_stdout(io.StringIO()) as log:
            found = ss.raw_shaders(bytes(img), 'main')
        self.assertEqual(found, [])
        self.assertIn('[RED] main control section @0x2000: no code area', log.getvalue())


if __name__ == '__main__':
    unittest.main()
