#!/usr/bin/env python3
"""Control flow through the offline translator (dmsh_xlate): forward jumps must not come out as loops, and jump tables must stop at their own bounds.
A loop the program does not have costs Metal's compilers dearly: Splatoon Raiders' uber shaders, with neither fix, took hours in the front end and crashed the GPU compiler.
Needs DMSH_TEST_XLATE (the translator) like the other translator tests."""
import json, os, re, struct, subprocess, sys, tempfile, unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS)); import dmsh_chain   # noqa: E402  (the chain's MSL version)
from test_dmsh_ldc_offset import code as maxwell_code, mov32i, s2r_tid_x, sts   # noqa: E402
from test_dmsh_maxwell_ftz import EXIT as MAXWELL_EXIT, NOP   # noqa: E402
SIZE = 16   # an instruction's bytes
PT = 7      # the predicate that is always true
EXIT = (0x000fea0003800000, 0x000000000000794d)   # hi, lo
# SUATOM.ADD.U32 R12, [R3], R12: a statement that cannot be optimized away (test_dmsh_ampere_mem.py), and that says which block it is in by nothing but its place
WORK = (0x002ea200001ee000, 0x00000c0c030c7593)


def bits(*fields):
    v = 0
    for lo, width, value in fields:
        v |= (value & ((1 << width) - 1)) << lo
    return (v >> 64) & (2 ** 64 - 1), v & (2 ** 64 - 1)


def branch(opcode, offset, pred=PT, ra=255):   # offset: bytes from the next instruction. Bits 87..90: BRA's condition predicate, always true here
    return bits((0, 12, opcode), (12, 3, pred), (24, 8, ra), (34, 48, offset // 4), (87, 3, PT))


def bra(at, to, pred=PT):
    return branch(0x947, to * SIZE - (at + 1) * SIZE, pred)


def ldc(rd, ra, offset):   # LDC Rd, c1[Ra + offset], 32 bits
    return bits((0, 12, 0xb82), (12, 3, PT), (16, 8, rd), (24, 8, ra), (38, 16, offset), (54, 5, 1), (73, 3, 4))


def assemble(insts):
    return b''.join(struct.pack('<QQ', lo, hi) for hi, lo in insts)


def maxwell_address(index):
    return 8 * (index + index // 3 + 1)


def maxwell_branch(opcode, index, target, pred=PT, ra=0):
    offset = target - (maxwell_address(index) + 8)
    return opcode << 52 | (offset & 0xffffff) << 20 | pred << 16 | ra << 8 | 0xf


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class ControlFlow(unittest.TestCase):
    def translate(self, insts, c1=b'', *, maxwell=False):
        with tempfile.TemporaryDirectory(prefix='control_flow_') as d:
            work = Path(d); (work / 'k.bin').write_bytes(maxwell_code(*insts) if maxwell else assemble(insts))
            options = dict(shared=0x1000) if maxwell else dict(arch='sm86', nvn2_cs=[0, 0, 3, 0x40, 0])
            job = [dict(key='k', stage='cs', code=str(work / 'k.bin'), tex={}, img={}, attr={}, fout={}, local=[32, 1, 1], debug=True, c1=c1.hex(), **options)]
            (work / 'jobs.json').write_text(json.dumps(job))
            r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(work / 'jobs.json'), d], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertTrue((work / 'k.spv').exists(), r.stdout + r.stderr)
            self.notes = json.loads((work / 'k.res.json').read_text())['notes']
            sys.path.insert(0, str(TOOLS)); import dmsh_geometry
            dmsh_geometry.flatten_sets(work / 'k.spv')
            r = subprocess.run([str(TOOLS / 'spirv_cross_bin/spirv-cross'), '--msl', '--msl-version', dmsh_chain.MSL_VERSION, '--msl-argument-buffers', str(work / 'k.spv')], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            return r.stdout

    def assert_no_loop(self, msl):
        self.assertNotRegex(msl[msl.index('kernel void main0'):], r'\bdo\b|\bwhile\b|\bfor\b')

    def maxwell_switch(self, alternate=NOP):
        # Both paths to the minimum can use the limit from the entry block. The other operand is a runtime uniform.
        jump_over_alternate = maxwell_branch(0xe24, 1, maxwell_address(3), pred=0)
        minimum = 0x4c20038004b70504 | 9 << 34   # IMNMX.U32 R4, R5, c[9][0x12c], PT
        shift = 0x3848000000270404               # SHL R4, R4, 2
        load = 0xef94001000470403                # LDC.B32 R3, c[1][R4 + 4]
        branch_table = maxwell_branch(0xe25, 6, 0, ra=3)
        program = [mov32i(5, 2), jump_over_alternate, alternate, minimum, shift, load, branch_table]
        for offset in (0, 4, 8, 12):
            program.extend([sts(4, offset), MAXWELL_EXIT])
        # A code-looking word in the next constant must stay out of the jump table.
        c1 = struct.pack('<5I', 0, *(maxwell_address(i) for i in (7, 9, 11, 13)))
        return program, c1

    def test_maxwell_switch_bound_from_the_register_operand(self):
        msl = self.translate(*self.maxwell_switch(), maxwell=True)
        self.assertFalse(any('BRX' in note for note in self.notes), self.notes)
        self.assertEqual(len(re.findall(r'== (?:\w+\()?\d+', msl)), 2, msl)

    def test_maxwell_switch_does_not_use_a_limit_clobbered_on_one_path(self):
        self.translate(*self.maxwell_switch(s2r_tid_x(5)), maxwell=True)
        self.assertTrue(any('Failed to find targets for BRX' in note for note in self.notes), self.notes)

    def test_jump_into_what_follows_the_if(self):
        # if (!P0) { if (P1) goto M; work; goto N; }  L: work;  M: work;  N: exit. The goto to N moves out of the if, and an else around L and M would leave the goto to M only a loop
        program = [bra(0, 5, pred=0), bra(1, 6, pred=1), WORK, WORK, bra(4, 8), WORK, WORK, WORK, EXIT]
        msl = self.translate(program)
        self.assertEqual(msl.count('atomic_fetch_add'), 5, msl)   # every statement is still there
        self.assert_no_loop(msl)

    def test_switches_one_after_another(self):
        # The same jump out of each case, again and again: each else took the rest of the program, and each loop closed at its end
        program, at, n = [], 0, 6
        for _ in range(n):
            program += [bra(at, at + 5, pred=0), bra(at + 1, at + 6, pred=1), WORK, bra(at + 3, at + 7), WORK, WORK, WORK]
            at += 7
        program.append(EXIT)
        self.assert_no_loop(self.translate(program))

    def test_real_loop_stays(self):
        msl = self.translate([WORK, bra(1, 0, pred=0), EXIT])
        self.assertRegex(msl[msl.index('kernel void main0'):], r'\bwhile\b|\bfor\b')

    def two_switches(self, second_extra=()):
        # 0: LDC R1, c1[R2 + 0]; 1: BRX R1 to 2 or 3 (each goes on to the join at 4); 4: LDC R1, c1[R2 + 8]; 5: BRX R1 to 6 or 7; 8: exit.
        # The game's table words are offsets from one anchor, the instruction after the first BRX, and each BRX's immediate leads there, so one switch can read another's words as targets of its own
        anchor = 2 * SIZE
        program = [ldc(1, 2, 0), branch(0x949, 0, ra=1), bra(2, 4), WORK, ldc(1, 2, 8), branch(0x949, anchor - 6 * SIZE, ra=1), bra(6, 8), WORK, EXIT]
        words = [t * SIZE - anchor for t in (2, 3, 6, 7, *second_extra)]
        return program, struct.pack(f'<{len(words)}i', *words)

    def test_table_ends_at_the_next_table(self):
        # The second BRX is reached only through the first one's targets. Read at once, the first table takes the second's two targets as its own, so it compares with three addresses, not one
        msl = self.translate(*self.two_switches())
        self.assertEqual(len(re.findall(r'== (?:\w+\()?\d+', msl)), 2, msl)

    def test_table_loaded_before_a_join(self):
        # 0: LDC R1, c1[R2 + 0]; 1, 2: two branches to 4; 3: work; 4: BRX R1 to 5 or 6; 5: jump to 7; 6: work; 7: exit. The register is loaded before the join the BRX comes after
        anchor = 5 * SIZE
        program = [ldc(1, 2, 0), bra(1, 4, pred=0), bra(2, 4, pred=1), WORK, branch(0x949, 0, ra=1), bra(5, 7), WORK, EXIT]
        words = [t * SIZE - anchor for t in (5, 6)]
        msl = self.translate(program, struct.pack('<2i', *words))
        self.assertEqual(len(re.findall(r'== (?:\w+\()?\d+', msl)), 1, msl)

    def test_table_loaded_in_a_block_split_later(self):
        # 0: work; 1: LDC R1, c1[R2 + 0]; 2: if (P0) jump to 5; 3: if (P1) jump back to 1; 4: exit; 5: BRX R1 to 6 or 7; 6: jump to 8; 7: work; 8: exit.
        # Block 0..2 is decoded whole before the jump back splits it at 1, and the split left the BRX's predecessor naming 0..0, which has no LDC: "BRX with no
        # target found in the c1 jump table" (16 pixel shaders of Pokémon Pokopia)
        anchor = 6 * SIZE
        program = [WORK, ldc(1, 2, 0), bra(2, 5, pred=0), bra(3, 1, pred=1), EXIT, branch(0x949, 0, ra=1), bra(6, 8), WORK, EXIT]
        words = [t * SIZE - anchor for t in (6, 7)]
        msl = self.translate(program, struct.pack('<2i', *words))
        self.assertEqual(len(re.findall(r'== (?:\w+\()?\d+', msl)), 1, msl)

    def test_word_past_the_code_ends_the_table(self):
        # What follows a table in c1 is data, and may lead past the code's end: the translator took that as a failure (ArgumentOutOfRangeException, two compute shaders of Yoshi and the Mysterious Book)
        anchor = 2 * SIZE
        program = [ldc(1, 2, 0), branch(0x949, 0, ra=1), bra(2, 4), WORK, EXIT]
        words = [t * SIZE - anchor for t in (2, 3)] + [0x100000]
        msl = self.translate(program, struct.pack('<3i', *words))
        self.assertEqual(len(re.findall(r'== (?:\w+\()?\d+', msl)), 1, msl)

    def test_entry_for_program_start_is_no_target(self):
        # Words that lead to address 0 fill a table's unused cases: taken as targets, they put the whole program in a loop
        msl = self.translate(*self.two_switches(second_extra=(0, 0, 0)))
        self.assert_no_loop(msl)
        self.assertEqual(len(re.findall(r'== (?:\w+\()?\d+', msl)), 2, msl)

    def test_switch_in_a_loop_has_no_goto_flags(self):
        # 0: LDC R1, c1[R2 + 0]; 1: BRX R1 to 2, 4 or 6; 2: work; 3: jump to 7; 4: work; 5: jump to 7; 6: work; 7: IADD3 R12 += 1; 8: ISETP.GE P0, R12, 0x100;
        # 9: if (P0) jump back to 0; 10: exit. Each target but the last has the BRX as its only predecessor, so the targets chain into if/else, as Maxwell's BRX does.
        # The branches in ascending order gave every target a goto flag, set and reset in each iteration (OoT's light loops: the flags took registers and spilled).
        # The jumps to the join at 7 still leave a flag's assignments once the structurizer has made them an else (as for any if/else): never read, they cost nothing
        anchor = 2 * SIZE
        iadd = (0x000fc80007ffe0ff, 0x000000010c0c7810)    # IADD3 R12, R12, 0x1, RZ
        isetp = (0x000fda0003f06270, 0x000001000c00780c)   # ISETP.GE P0, R12, 0x100: the loop's condition is not a constant
        program = [ldc(1, 2, 0), branch(0x949, 0, ra=1), WORK, bra(3, 7), WORK, bra(5, 7), WORK, iadd, isetp, bra(9, 0, pred=0), EXIT]
        words = [t * SIZE - anchor for t in (2, 4, 6)]
        msl = self.translate(program, struct.pack('<3i', *words))
        main = msl[msl.index('kernel void main0'):]
        self.assertEqual(msl.count('atomic_fetch_add'), 3, msl)
        self.assertEqual(len(re.findall(r'== (?:\w+\()?\d+', main)), 2, main)
        self.assertRegex(main, r'\bdo\b(?:.|\n)*while \((?!false\))', main)
        for flag in re.findall(r'^\s*bool (_\d+) = false;', main, re.M):   # a goto flag is only ever assigned
            self.assertEqual(len(re.findall(rf'\b{flag}\b', main)), len(re.findall(rf'\b{flag} = ', main)), main)

    def test_switch_fallthrough_target_is_not_chained(self):
        # 0: LDC R1, c1[R2 + 0]; 1: BRX R1 to 3, 2 or 5 (out of address order so 3 is decoded before 2); 2: work (falls through to 3); 3: work; 4: jump to 6; 5: work; 6: exit.
        # Because 2 stops at limitAddress = 3 * SIZE on a non-branch op, DecoderAmpere must still record 2 -> 3 in 3.Predecessors; otherwise ABrx sees Predecessors.Count == 1,
        # chains SetBrxTarget on 3, and falling through from 2 into 3 fails the `address == 3 * SIZE` check and jumps to 5 instead of executing 3.
        anchor = 2 * SIZE
        program = [ldc(1, 2, 0), branch(0x949, 0, ra=1), WORK, WORK, bra(4, 6), WORK, EXIT]
        words = [t * SIZE - anchor for t in (3, 2, 5)]
        msl = self.translate(program, struct.pack('<3i', *words))
        main = msl[msl.index('kernel void main0'):]
        self.assertEqual(msl.count('atomic_fetch_add'), 3, msl)
        # Non-chained descending branches compare against 5*SIZE (80) and 3*SIZE (48), not 2*SIZE (32); 2 must fall straight into 3 without an address == 48 guard.
        compared = {int(n) for n in re.findall(r'== (?:\w+\()?(\d+)', main)}
        self.assertEqual(compared, {3 * SIZE, 5 * SIZE}, main)


if __name__ == '__main__':
    unittest.main()
