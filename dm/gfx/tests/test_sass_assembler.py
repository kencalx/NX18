"""sass.py (NBAssembler's encoder) against instruction words the translator tests already carry, copied from games' shaders: the assembler must give
the same instruction bits, so tests written in assembly mean what the hand-encoded ones meant."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sass  # noqa: E402
from test_dmsh_ampere_alu import STORE, s2r_tid  # noqa: E402
from test_dmsh_ampere_mem import EXIT  # noqa: E402


def same_instruction(a, b):
    return (a[0] & sass.INSTR_MASK_HI, a[1]) == (b[0] & sass.INSTR_MASK_HI, b[1])


class Ampere(unittest.TestCase):
    def test_s2r_thread_index(self):   # Mario Kart World's S2R R9, SR_TID.X
        self.assertTrue(same_instruction(sass.ampere('S2R R9, SR_TID.X'), s2r_tid(9)))

    def test_predicated_shared_store(self):   # Mario Kart World f94552a2a2bff505's sink: the hand-encoded word is @!P0
        self.assertTrue(same_instruction(sass.ampere('@!P0 STS [R9.X16+0x8], R6'), STORE))
        self.assertFalse(same_instruction(sass.ampere('STS [R9.X16+0x8], R6'), STORE))   # the predicate field is checked too

    def test_exit(self):
        self.assertTrue(same_instruction(sass.ampere('EXIT'), EXIT))

    def test_wait_bits(self):
        hi, _ = sass.ampere('S2R R9, SR_TID.X', wait=0x3f)
        self.assertEqual((hi >> 52) & 0x3f, 0x3f)   # bits 116..121 of the 128-bit word

    def test_unknown_instruction(self):
        with self.assertRaises(ValueError):
            sass.ampere('IPA R0, a[0x80], R0')   # graphics-stage I/O: not in the encoder's grammar


if __name__ == '__main__':
    unittest.main()
