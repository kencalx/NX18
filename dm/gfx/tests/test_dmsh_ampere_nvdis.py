#!/usr/bin/env python3
"""Ampere instructions whose modifiers NVIDIA's disassembler (nvdisasm 13.5, -b SM86) reads and the translator did not, from the check of every distinct instruction word of
eight built Switch 2 games against it (2026-11-28; docs/reference/shaders.md, nvdisasm). Each is a pixel or vertex shader through the offline translator (dmsh_xlate, arch sm86)
and spirv-cross. Needs DMSH_TEST_XLATE (the translator) like the other translator tests."""
import json, os, re, struct, subprocess, sys, tempfile, unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS)); import dmsh_chain   # noqa: E402  (the chain's MSL version)
sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_dmsh_ampere_mem as mem   # noqa: E402
from test_dmsh_ampere_mem import EXIT, SUATOM, inst   # noqa: E402

PS_SPH = struct.pack('<32I', *([0x000c5482] + [0] * 4 + [0xb0000000] + [0] * 12 + [0xf] + [0] * 13))   # a pixel shader that writes colour 0 (test_dmsh_ampere_mem.PixelCovered's)
MOV_R5 = (0x000fe20000000f00, 0x0100000000057a02)   # MOV R5, c[0x4][0x0]
P0 = (0x000fda0003f06070, 0x00c0060005007a0c)       # ISETP.GE.U32.AND P0, PT, R5, c[0x3][0x18], PT


def mov(reg, value): return (0x000fe20000000f00, value << 32 | reg << 16 | 0x7802)   # MOV Rd, imm32


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class Shader(unittest.TestCase):
    def run_job(self, stage, sph, *ops):
        """(MSL or None when the translator refuses the shader, the translator's output)"""
        with tempfile.TemporaryDirectory(prefix='ampere_nvdis_') as d:
            work = Path(d); (work / 'k.bin').write_bytes(sph + b''.join(inst(*op) for op in ops) + inst(*EXIT))
            (work / 'jobs.json').write_text(json.dumps([dict(key='k', stage=stage, arch='sm86', code=str(work / 'k.bin'), tex={}, img={}, attr={}, fout={}, debug=True)]))
            r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(work / 'jobs.json'), d], capture_output=True, text=True)
            if not (work / 'k.spv').exists(): return None, r.stdout + r.stderr
            import dmsh_geometry
            dmsh_geometry.flatten_sets(work / 'k.spv')
            m = subprocess.run([str(TOOLS / 'spirv_cross_bin/spirv-cross'), '--msl', '--msl-version', dmsh_chain.MSL_VERSION, '--msl-argument-buffers', str(work / 'k.spv')],
                               capture_output=True, text=True)
            self.assertEqual(m.returncode, 0, m.stderr)
            return m.stdout, r.stdout + r.stderr


class BraModes(Shader):
    """BRA's mode is bits 32..33: 0 plain, 1 .U, 2 .DIV, 3 .CONV; 85 and 86 are .INC and .DEC (nvdisasm on these words). '@!P0 BRA.U' skips a region only when the
    whole warp agrees: Donkey Kong Bananza's 819 pixel shaders with one (and one each in Fast Fusion, Mario Kart World and Xenoblade Chronicles X) compute an implicit-LOD
    TEX's coordinates in it on every lane, so a quad's derivatives span the guard's edge. Here the branch skips colour 0's MOV"""
    @staticmethod
    def bra(mode, hi=0x000fea0003800000): return (hi, 0x0000001000008947 | mode << 32)   # @!P0 BRA[.mode] over the next instruction

    def test_uniform_branch_is_taken_by_the_whole_warp(self):
        msl, log = self.run_job('ps', PS_SPH, MOV_R5, P0, self.bra(1), mov(0, 0x3f800000))
        self.assertIsNotNone(msl, log)
        self.assertIn('simd_all(', msl)

    def test_plain_branch_is_per_thread(self):
        msl, log = self.run_job('ps', PS_SPH, MOV_R5, P0, self.bra(0), mov(0, 0x3f800000))
        self.assertIsNotNone(msl, log)
        self.assertNotIn('simd_all(', msl)

    def test_div_conv_inc_dec_are_refused(self):
        for name, op in (('DIV', self.bra(2)), ('CONV', self.bra(3)), ('INC', self.bra(0, 0x000fea0003a00000)), ('DEC', self.bra(0, 0x000fea0003c00000))):
            with self.subTest(name):
                msl, log = self.run_job('ps', PS_SPH, MOV_R5, P0, op, mov(0, 0x3f800000))
                self.assertIsNone(msl, f'BRA.{name} translated')
                self.assertIn('BRA mode', log)


def ps_sph(imap0):   # PS_SPH with attribute 0's interpolation (SPH word 6, 2 bits a component: 1 constant, 2 perspective, 3 screen-linear)
    return PS_SPH[:24] + struct.pack('<I', imap0) + PS_SPH[28:]


class IpaCentroid(Shader):
    """IPA's sample location (bits 76..77) 1 is .CENTROID: Mario Kart World's and Ocarina of Time's pixel shaders read 85,284 attributes with IPA.PASS.CENTROID (5,224 distinct
    words). On a multisampled target an edge pixel's centre can lie outside the triangle, where the attribute is extrapolated; the centroid is inside. A centroid attribute is
    declared so (MSL centroid_perspective), and one read both at the centroid and elsewhere is refused, since one declaration carries one sample location"""
    CENTROID_X = (0x000ee200000e1020, 0x000000ff00007326)   # IPA.PASS.CENTROID R0, a[0x80]
    CENTRE_X = (0x000ee200000e0020, 0x000000ff00007326)     # IPA.PASS R0, a[0x80]
    CENTRE_Y = (0x000ee200000e0021, 0x000000ff00017326)     # IPA.PASS R1, a[0x84]
    PRED_OUT = (0x000ee200000c0020, 0x000000ff00007326)     # IPA.PASS R0, P6, a[0x80]
    LOCATION_3 = (0x000ee200000e3020, 0x000000ff00007326)   # sample location 3, which nvdisasm calls an illegal instruction

    def test_centroid_read_is_declared_centroid(self):
        msl, log = self.run_job('ps', ps_sph(0xaa), self.CENTROID_X)
        self.assertIsNotNone(msl, log)
        self.assertRegex(msl, r'\[\[user\(locn0\), centroid_perspective\]\]')

    def test_screen_linear_centroid_read(self):
        msl, log = self.run_job('ps', ps_sph(0xff), self.CENTROID_X)
        self.assertIsNotNone(msl, log)
        self.assertRegex(msl, r'\[\[user\(locn0\), centroid_no_perspective\]\]')

    def test_centre_read_is_not(self):
        msl, log = self.run_job('ps', ps_sph(0xaa), self.CENTRE_X)
        self.assertIsNotNone(msl, log)
        self.assertRegex(msl, r'\[\[user\(locn0\)\]\]')
        self.assertNotIn('centroid', msl)

    def test_read_both_ways_is_refused(self):
        msl, log = self.run_job('ps', ps_sph(0xaa), self.CENTROID_X, self.CENTRE_Y)
        self.assertIsNone(msl)
        self.assertIn('read both at the centroid and at the centre', log)

    def test_location_3_and_a_predicate_output_are_refused(self):
        for name, op in (('location 3', self.LOCATION_3), ('predicate output', self.PRED_OUT)):
            with self.subTest(name):
                msl, log = self.run_job('ps', ps_sph(0xaa), op)
                self.assertIsNone(msl, f'IPA with a {name} translated')
                self.assertIn('IPA at sample location', log)


class AstFromRz(Shader):
    """AST.64 / .96 / .128 a[x], RZ stores 0 in every component (nvdisasm reads RZ as the whole vector). Donkey Kong Bananza, Fast Fusion, Mario Kart World, Star Fox and Ocarina
    of Time's vertex shaders clear outputs so, 1,141 instructions, among them AST.128 a[0x70], RZ: the whole position. Only x was stored, so w kept its initial 1, and a clear under a
    guard after an earlier write left that write's y, z and w"""
    VS_SPH = struct.pack('<32I', *([1 | 1 << 10] + [0] * 12 + [0xf000, 0xf] + [0] * 17))   # a vertex shader that writes the position and attribute 0
    CLEAR_POSITION = (0x000fe20000000cff, 0x000070ffff007322)   # AST.128 a[0x70], RZ (the games' word)
    STORE_ATTR0 = (0x000fe20000000cff, 0x00008004ff007322)      # AST.128 a[0x80], R4
    CLEAR_ATTR0_P0 = (0x000fe20000000cff, 0x000080ffff000322)   # @P0 AST.128 a[0x80], RZ

    def test_position_is_cleared_whole(self):
        msl, log = self.run_job('vs', self.VS_SPH, self.CLEAR_POSITION)
        self.assertIsNotNone(msl, log)
        self.assertRegex(msl, r'out\.gl_Position\.x = 0\.0;\n\s*out\.gl_Position\.y = 0\.0;\n\s*out\.gl_Position\.z = 0\.0;\n\s*out\.gl_Position\.w = 0\.0;\n\s*return out;')

    def test_guarded_clear_after_a_write_clears_every_component(self):
        msl, log = self.run_job('vs', self.VS_SPH, *(mov(r, 0x3f800000) for r in (4, 5, 6, 7)), self.STORE_ATTR0, MOV_R5, P0, self.CLEAR_ATTR0_P0)
        self.assertIsNotNone(msl, log)
        self.assertRegex(msl, r'if \(_\d+\)\n\s*\{\n' + ''.join(rf'\s*out\.m_\d+\.{c} = 0\.0;\n' for c in 'xyzw') + r'\s*\}')


class LdcIsl(mem.Translated):
    """LDC's address mode (bits 78..79) 3 is .ISL for nvdisasm, which no game has; it was read as .IS (2), whose bank is the instruction's plus Ra's upper half"""
    def test_isl_is_refused(self):
        hi, lo = mem.LdcIndexedBank.LDC_IS
        self.assertIn('.ISL address mode', self.refused(inst(hi | 0xc000, lo) + inst(*SUATOM) + inst(*EXIT)))

    def test_is_still_translates(self):
        self.translate(inst(*mem.LdcIndexedBank.LDC_IS) + inst(*SUATOM) + inst(*EXIT))


class IpaFrequency(Shader):
    """The interpolation is the SPH's input map; IPA's frequency (bits 78..79: .PASS 0, .CONSTANT 1) has to agree with it, as it does for every user attribute read in the eight
    built Switch 2 games. The indexed form a[URa + x] divided every location by w; Donkey Kong Bananza's 12 (all perspective) are unchanged, a screen-linear location is read as it is"""
    CONSTANT_X = (0x000ee200000e4020, 0x000000ff00007326)   # IPA.CONSTANT R0, a[0x80]
    ULDC_UR4 = (0x000fe20000000a00, 0x00c0040000047ab9)     # ULDC.64 UR4, c[0x3][0x10]
    INDEXED = (0x000ee200080e0020, 0x000000ff04007526)      # IPA.PASS R0, a[UR4+0x80] (Bananza's word, into R0)

    def test_frequency_against_the_sph(self):
        for name, sph, op, ok in (('pass perspective', 0xaa, IpaCentroid.CENTRE_X, True), ('constant flat', 0x55, self.CONSTANT_X, True),
                                  ('pass flat', 0x55, IpaCentroid.CENTRE_X, False), ('constant perspective', 0xaa, self.CONSTANT_X, False)):
            with self.subTest(name):
                msl, log = self.run_job('ps', ps_sph(sph), op)
                if ok: self.assertIsNotNone(msl, log)
                else: self.assertIsNone(msl, f'{name} translated'); self.assertIn('IPA frequency', log)

    def test_indexed_read_divides_only_perspective_locations(self):
        for name, sph, want in (('perspective', 0xaaaa, 'all'), ('linear', 0xffff, 'none'), ('mixed', 0xaaff, 'select')):
            with self.subTest(name):
                msl, log = self.run_job('ps', ps_sph(sph), self.ULDC_UR4, self.INDEXED)
                self.assertIsNotNone(msl, log)
                self.assertEqual('gl_FragCoord.w' in msl, want != 'none', msl)
                self.assertEqual(bool(re.search(r'uint\(2\) >> uint\(', msl)), want == 'select', msl)   # the perspective mask (location 1) shifted by the index


class UnreadModifiers(mem.Translated):
    """Modifiers nvdisasm reads in these fields and the emitters do not, in no game: each refused rather than translated without it (AmpereTable.Unread). The words are
    games' own, one bit flipped; the unflipped word stays accepted"""
    CASES = {   # name: (the game's word, the bit nvdisasm reads as the modifier)
        'EXIT.KEEPREFCOUNT': ((0x000fe20000000000, 0x000000000000194d), 84),
        'MOV lane mask': ((0x000fe20000000f00, 0x0000000000017802), 72),
        'FMNMX.NAN': ((0x000fe20003800000, 0x0000000005007209), 81),
        'FMNMX.XORSIGN': ((0x000fe20003800000, 0x3f80000000007809), 82),
        'HFMA2.FMZ': ((0x000fe20000000000, 0x39b839b805007831), 76),
        'HMUL2.FMZ': ((0x000fe20000000000, 0x0000000100017232), 76),
        'F2FP.SATFINITE': ((0x000fe200000000ff, 0x000000000100723e), 77),
        'F2FP.RS': ((0x000fe200000000ff, 0x00c01a0004047a3e), 81),
        'R2UR.OR': ((0x000fe200000e0000, 0x00000000000403c2), 84),
        'FSWZADD.RM': ((0x000fe20000000000, 0x0000005a05027822), 78),
        'UP2UR.B1': ((0x000fe20008000000, 0x000000013f047883), 76),
        # from the 2026-12-01 nv_isa_solver check: each modifier field the solver found, flipped and translated
        'HMMA -A': ((0x04aff000000008ff, 0x000000041020723c), 72),            # Donkey Kong Bananza's HMMA.16816.F16
        'HMMA -B': ((0x04aff000000008ff, 0x000000041020723c), 63),
        'F2I without .NTZ': ((0x004e26000021f100, 0x0000000100007305), 77),    # Pokemon Pokopia's; every F2I of the games has .NTZ
        'HFMA2.MMA.FMZ': ((0x000fe20000000000, 0x3c003c0005047435), 76),      # no game has HFMA2.MMA: a hand-made HFMA2.MMA R4, R5, R0, 1, 1
    }

    def test_each_is_refused(self):
        for name, ((hi, lo), bit) in self.CASES.items():
            with self.subTest(name):
                flipped = (hi ^ (1 << (bit - 64)), lo) if bit >= 64 else (hi, lo ^ (1 << bit))
                self.assertIn('which no game has', self.refused(inst(*flipped) + inst(*EXIT)))

    def test_the_game_words_are_not(self):
        for name, ((hi, lo), _) in self.CASES.items():
            with self.subTest(name):
                self.assertNotIn('which no game has', self.translate_log(inst(hi, lo) + inst(*EXIT)))

    def test_f2fp_merge_c_with_relu_or_bf16_is_refused(self):
        # F2FP.MERGE_C R10, c[0x3][0x0], R10: Pokemon Pokopia's; .RELU (75) and .BF16 (76) are not read on the merge path, and no game sets them there
        word = (0x000fe2000000400a, 0x00c00000ff0a7a3e)
        self.assertNotIn('F2FP.MERGE_C with', self.translate_log(inst(*word) + inst(*EXIT)))
        for name, bit in (('.RELU', 75), ('.BF16', 76)):
            with self.subTest(name):
                self.assertIn(f'F2FP.MERGE_C with {name}', self.refused(inst(word[0] | 1 << (bit - 64), word[1]) + inst(*EXIT)))

    def translate_log(self, code):   # the translator's output, whether or not it translates (some of these words need a pixel shader)
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'k.bin').write_bytes(code)
            (Path(d) / 'jobs.json').write_text(json.dumps([dict(key='k', stage='cs', arch='sm86', code=str(Path(d) / 'k.bin'), tex={}, img={}, attr={}, fout={}, local=[32, 1, 1], nvn2_cs=[0, 0, 3, 0x40, 0])]))
            r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(Path(d) / 'jobs.json'), d], capture_output=True, text=True)
            return r.stdout + r.stderr


if __name__ == '__main__':
    unittest.main()
