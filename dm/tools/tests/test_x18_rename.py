"""The x18 rename (dm/tools/x18_rename.py, patch_nso.py "x18 rename") on synthetic instruction words, no game files: the re-encoding of x18 operands in every encoding class
(checked by capstone, and against clang's assembler when one targets AArch64), the proof's refusals (an inbound branch, a used register, SVC, an undecodable word, stack
arguments, the return address read, a call or branch back into the function, exceptions), the stores and loads of the slot around calls and exits, the real rewriter on a
small module (the log, the switch's ENV row, the entry branch, a refused row), and on an arm64 Mac the rewritten module run natively with the switch off and on."""
import hashlib
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS)); sys.path.insert(0, str(Path(__file__).resolve().parent))
import x18_rename as xr   # noqa: E402
from nso_asm import ADRP, B, BL   # noqa: E402
from test_nso_match import image   # noqa: E402

REPO = TOOLS.parents[1]
MD = xr.disassembler()

# (word, assembly) of instructions naming x18 / w18 in every field an encoding has (Rd / Rt, Rn, Rt2 / Ra, Rm / Rs) and every class: data processing (shifted, extended,
# immediate, logical, wide moves, bitfields, three and two sources, one source, conditional select and compare), loads and stores (unsigned, pre / post index, register
# and extended offsets, unscaled, pairs, acquire / release, LSE atomics, SIMD structures with a register post-index), FP / SIMD moves and conversions, branches on and
# through a register, PC-relative forms and system registers. Assembled by clang (llvm-objdump), synthetic: no game bytes
CASES = [
    (0x8b120252, 'add x18, x18, x18'), (0x0b120c32, 'add w18, w1, w18, lsl #3'), (0x8b324a40, 'add x0, x18, w18, uxtw #2'), (0xd1004252, 'sub x18, x18, #0x10'),
    (0x31000652, 'adds w18, w18, #1'), (0x92401c32, 'and x18, x1, #0xff'), (0x2a1203f2, 'orr w18, wzr, w18'), (0xcac21e40, 'eor x0, x18, x2, ror #7'),
    (0x8a230252, 'bic x18, x18, x3'), (0xd2a24692, 'movz x18, #0x1234, lsl #16'), (0x7297ddf2, 'movk w18, #0xbeef'), (0xd3505e52, 'ubfx x18, x18, #16, #8'),
    (0x13031e40, 'sbfx w0, w18, #3, #5'), (0xb3780c12, 'bfi x18, x0, #8, #4'), (0x93c13652, 'extr x18, x18, x1, #13'), (0x9b124a52, 'madd x18, x18, x18, x18'),
    (0x1b01ca40, 'msub w0, w18, w1, w18'), (0x9b210a52, 'smaddl x18, w18, w1, x2'), (0x9bd27c32, 'umulh x18, x1, x18'), (0x1ac20a52, 'udiv w18, w18, w2'),
    (0x9ad22032, 'lsl x18, x1, x18'), (0x9ad25e52, 'crc32cx w18, w18, x18'), (0xdac00252, 'rbit x18, x18'), (0x5ac01032, 'clz w18, w1'), (0xdac00e40, 'rev x0, x18'),
    (0x9a81b252, 'csel x18, x18, x1, lt'), (0x1a920412, 'csinc w18, w0, w18, eq'), (0xfa419242, 'ccmp x18, x1, #2, ls'), (0x7a432a40, 'ccmp w18, #3, #0, hs'),
    (0xeb11025f, 'cmp x18, x17'), (0x72000a5f, 'tst w18, #0x7'), (0xcb1203f2, 'neg x18, x18'), (0x2a3203f2, 'mvn w18, w18'), (0xf9408412, 'ldr x18, [x0, #0x108]'),
    (0xb9400640, 'ldr w0, [x18, #4]'), (0xf90087f2, 'str x18, [sp, #0x108]'), (0x38401640, 'ldrb w0, [x18], #1'), (0x781fec12, 'strh w18, [x0, #-2]!'),
    (0xf872698d, 'ldr x13, [x12, x18]'), (0xf872da40, 'ldr x0, [x18, w18, sxtw #3]'), (0xf85f8252, 'ldur x18, [x18, #-8]'), (0xb8003012, 'stur w18, [x0, #3]'),
    (0xa9410412, 'ldp x18, x1, [x0, #16]'), (0xa9be4be0, 'stp x0, x18, [sp, #-32]!'), (0x28c14801, 'ldp w1, w18, [x0], #8'), (0xb9800a52, 'ldrsw x18, [x18, #8]'),
    (0xc8dffe52, 'ldar x18, [x18]'), (0x889ffc12, 'stlr w18, [x0]'), (0xf8320020, 'ldadd x18, x0, [x1]'), (0xb8208252, 'swp w0, w18, [x18]'), (0xc8b27c20, 'cas x18, x0, [x1]'),
    (0x4c407240, 'ld1 {v0.16b}, [x18]'), (0x4c92aa41, 'st1 {v1.4s, v2.4s}, [x18], x18'), (0x9e660012, 'fmov x18, d0'), (0x1e270240, 'fmov s0, w18'),
    (0x4e080e40, 'dup v0.2d, x18'), (0x0e0c3c12, 'umov w18, v0.s[1]'), (0x4e181e40, 'ins v0.d[1], x18'), (0x9e620240, 'scvtf d0, x18'), (0x1e380032, 'fcvtzs w18, s1'),
    (0xb4000212, 'cbz x18, .+0x40'), (0x35ffff12, 'cbnz w18, .-0x20'), (0x36180092, 'tbz w18, #3, .+0x10'), (0xb7400092, 'tbnz x18, #40, .+0x10'), (0xd61f0240, 'br x18'),
    (0xd63f0240, 'blr x18'), (0xd65f0240, 'ret x18'), (0x10000812, 'adr x18, .+0x100'), (0x58000212, 'ldr x18, .+0x40'), (0xd53b4212, 'mrs x18, nzcv'),
    (0xd51b4212, 'msr nzcv, x18'), (0x9b017e52, 'mul x18, x18, x1'), (0xaa1d03f2, 'mov x18, x29'), (0x910043f2, 'add x18, sp, #0x10'),
]
AT = 0x1000


def ins(w, at=AT): return next(MD.disasm(struct.pack('<I', w), at))


class Reencode(unittest.TestCase):
    def test_every_class_by_disassembly(self):
        for k, (w, text) in enumerate(CASES):
            x = ins(w, AT + 4 * k)
            for R in (19, 20, 28, 29):
                with self.subTest(text=text, R=R):
                    nw = xr.rename(x, R, MD)
                    y = ins(nw, AT + 4 * k)
                    self.assertEqual((y.mnemonic, y.op_str), (x.mnemonic, re.sub(r'\b([xw])18\b', rf'\g<1>{R}', x.op_str)))
                    self.assertNotRegex(y.op_str, r'\b[xw]18\b')
                    self.assertEqual(nw & ~sum(31 << p for p in xr.FIELDS), w & ~sum(31 << p for p in xr.FIELDS), 'only register fields change')

    def test_a_register_the_fields_cannot_name(self):   # x31 is sp or xzr: the disassembly no longer says x31, so nothing is accepted
        with self.assertRaises(xr.Refuse): xr.rename(ins(0x8b120252), 31, MD)

    @unittest.skipUnless(shutil.which('clang') and shutil.which('xcrun'), "clang's AArch64 assembler and llvm-objdump")
    def test_against_the_assembler(self):
        """Every renamed word equals what the assembler makes of the same line with x18 / w18 replaced"""
        od = subprocess.run(['xcrun', '-f', 'llvm-objdump'], capture_output=True, text=True).stdout.strip()
        if not od: self.skipTest('no llvm-objdump')
        for R in (19, 28):
            src = '.text\n' + ''.join(re.sub(r'\b([xw])18\b', rf'\g<1>{R}', t) + '\n' for _, t in CASES)
            with tempfile.TemporaryDirectory() as d:
                (Path(d) / 'a.s').write_text(src)
                r = subprocess.run(['clang', '-c', '--target=aarch64-none-elf', '-march=armv8.3-a+lse+crc', str(Path(d) / 'a.s'), '-o', str(Path(d) / 'a.o')], capture_output=True, text=True)
                if r.returncode: self.skipTest(f'clang cannot assemble AArch64 here: {r.stderr[:200]}')
                out = subprocess.run([od, '-d', str(Path(d) / 'a.o')], capture_output=True, text=True, check=True).stdout
            words = [int(m.group(1), 16) for m in re.finditer(r'^\s+[0-9a-f]+:\s+([0-9a-f]{8})\b', out, re.M)]
            self.assertEqual(len(words), len(CASES))
            for k, ((w, text), want) in enumerate(zip(CASES, words)):
                self.assertEqual(xr.rename(ins(w, 4 * k), R, MD), want, f'{text} as x{R}')


# ---- Synthetic functions for the proof ----
RET, NOP = 0xd65f03c0, 0xd503201f
LDR18 = 0xf9400012          # ldr x18, [x0]
ADD18 = 0x91001652          # add x18, x18, #5
MOV0_18 = 0xaa1203e0        # mov x0, x18
PRO, EPI = 0xa9bf7bfd, 0xa8c17bfd   # stp x29, x30, [sp, #-16]! / ldp x29, x30, [sp], #16


def img_of(words, at=0x100, size=0x1000):
    b = bytearray(size); struct.pack_into(f'<{len(words)}I', b, at, *words); return b


def plan(words, at=0x100, **kw):
    return xr.plan(img_of(words, at), at, at + 4 * len(words), **kw)


class Proof(unittest.TestCase):
    def refused(self, words, why, **kw):
        with self.assertRaisesRegex(xr.Refuse, why): plan(words, **kw)

    def test_accepts_and_picks_the_lowest_free_register(self):
        p = plan([LDR18, ADD18, MOV0_18, RET])
        self.assertEqual(p['R'], 19); self.assertEqual(p['sites'], 3)
        self.assertEqual(p['words'][:3], [0xf9400013, 0x91001673, 0xaa1303e0])
        self.assertEqual(plan([0xaa1303e1, LDR18, RET])['R'], 20, 'x19 is used (mov x1, x19)')

    def test_x29_only_when_nothing_names_it(self):
        all_regs = [0xaa0003e0 | r << 16 for r in range(19, 29)]   # mov x0, x19..x28
        self.assertEqual(plan(all_regs + [LDR18, RET])['R'], 29)
        self.refused(all_regs + [0x910003fd, LDR18, RET], 'no free register')                    # mov x29, sp
        self.refused(all_regs + [LDR18, RET], 'no free register', eh=(False, {29}, False))       # its unwind entry names x29

    def test_refuses_svc_system_registers_exclusives_and_undecodable_words(self):
        self.refused([LDR18, 0xd4000001, RET], 'svc')                           # svc #0
        self.refused([LDR18, 0xd53bd040, RET], 'system register')               # mrs x0, tpidr_el0
        self.refused([LDR18, 0xc85f7c01, RET], 'ldxr')                          # ldxr x1, [x0]
        self.refused([LDR18, 0xffffffff, RET], 'does not decode')
        self.refused([LDR18, RET], 'another rewrite site', other_sites=[0x104])
        self.assertEqual(plan([LDR18, 0xd53b4201, RET])['R'], 19, 'mrs x1, nzcv is not a system register the rewriter changes')

    def test_refuses_references_into_it(self):
        self.refused([LDR18, NOP, RET], 'reference', inbound_refs=[(0x800, 0x104)])
        self.refused([LDR18, B(0x104, 0x100), RET], 'branch back to its start')
        self.refused([LDR18, BL(0x104, 0x108), RET], 'a call inside it')
        self.refused([LDR18, 0x58000020, RET], 'literal load from inside')       # ldr x0, .+4

    def test_inbound_scan(self):
        img = img_of([LDR18, NOP, NOP, RET])
        for at, w in ((0x800, B(0x800, 0x104)), (0x804, BL(0x804, 0x100)), (0x808, 0x54000000 | ((0x108 - 0x808) // 4 & 0x7ffff) << 5),   # b, bl to the start, b.eq
                      (0x80c, 0x10000000 | ((0x10c - 0x80c) & 3) << 29 | (((0x10c - 0x80c) >> 2) & 0x7ffff) << 5),                         # adr x0, +0x10c
                      (0x810, ADRP(1, 0x810, 0x100)), (0x814, 0x91000000 | 0x104 << 10 | 1 << 5 | 1),                                        # adrp x1 + add x1, x1, #0x104
                      (0x104, B(0x104, 0x108))):                                                                                          # its own branch
            struct.pack_into('<I', img, at, w)
        got = xr.inbound(img, 0, 0x1000, [(0x100, 0x110)], extra=[(0x2000, 0x108), (0x2008, 0x100)])
        self.assertEqual(sorted(got), [(0x800, 0x104), (0x808, 0x108), (0x80c, 0x10c), (0x810, 0x104), (0x2000, 0x108)], 'not its start, not its own branches')

    def test_refuses_stack_arguments_and_frames_that_disagree(self):
        self.refused([LDR18, 0xf94003e0, RET], 'at or above its entry sp')                       # ldr x0, [sp]
        self.refused([PRO, LDR18, 0xf9400be0, EPI, RET], 'at or above its entry sp')             # ldr x0, [sp, #16] under a 16-byte frame
        self.assertEqual(plan([PRO, LDR18, 0xf90007e0, EPI, RET])['R'], 19, 'str x0, [sp, #8]: its own frame')
        self.refused([PRO, LDR18, 0x910043e0, EPI, RET], 'address at or above')                  # add x0, sp, #16
        self.refused([LDR18, 0x9100001f, RET], 'sets sp from a register')                        # mov sp, x0
        self.refused([PRO, 0xb4000040, EPI, LDR18, RET], 'with frames of|still on the stack')    # cbz x0 over the epilogue: two depths meet
        self.refused([PRO, LDR18, RET], 'still on the stack')                                    # returns with its frame

    def test_refuses_reading_its_return_address(self):
        self.refused([LDR18, 0xaa1e03e0, RET], 'return address')                                 # mov x0, x30
        self.assertEqual(plan([LDR18, 0xd28000be, 0xaa1e03e0, 0xd65f0020])['R'], 19, 'mov x30, #5 first: x30 holds data')   # ...; ret x1
        self.assertEqual(plan([0xd503237f, PRO, LDR18, EPI, 0xd65f0fff])['R'], 19, 'pacibsp, stores, retab')

    def test_exceptions(self):
        f = [PRO, LDR18, BL(0x108, 0x400), EPI, RET]
        self.assertEqual(plan(f)['calls'], 1)
        self.refused(f, 'not proved free of exceptions', eh=(False, set(), True))
        self.assertEqual(plan(f, eh=(False, set(), True), nothrow=lambda t: t == 0x400)['calls'], 1)
        self.refused([PRO, LDR18, 0xd63f0100, EPI, RET], 'indirect call', eh=(False, set(), True), nothrow=lambda t: True)   # blr x8
        self.refused(f, 'LSDA', eh=(True, set(), True))

    def test_nothrow(self):
        img = img_of([RET], 0x400)
        struct.pack_into('<2I', img, 0x500, BL(0x500, 0x400), RET); struct.pack_into('<2I', img, 0x600, 0xd63f0100, RET); struct.pack_into('<I', img, 0x700, B(0x700, 0x800))
        ranges = [(0x400, 0x404), (0x500, 0x508), (0x600, 0x608), (0x700, 0x704)]
        nt = xr.Nothrow(img, ranges, {s: (False, set()) for s, _ in ranges}, {0x800: 'memcpy', 0x900: 'abort'}.get)
        self.assertFalse(xr.Nothrow(img, ranges, {0x400: (True, set())}, lambda t: None)(0x400), 'an LSDA: it may rethrow')
        self.assertTrue(nt(0x400)); self.assertTrue(nt(0x500)); self.assertFalse(nt(0x600), 'an indirect call'); self.assertTrue(nt(0x700), 'a tail call to memcpy')
        self.assertFalse(nt(0x900), 'an import not in the list'); self.assertFalse(nt(0x300), 'no unwind entry')


class Copy(unittest.TestCase):
    """The stub, the 1:1 copy and its thunks (build)"""
    BASE, KP, KI, PAGE = 0x10000, 0x8000, 0, 0xc000

    def built(self, words, at=0x100, **kw):
        p = plan(words, at, **kw)
        out, keys, off = xr.build(p, self.BASE, self.KP, self.KI, self.PAGE)
        return p, out, keys, off

    def dis(self, out, i, n=1): return [(x.mnemonic, x.op_str) for x in MD.disasm(struct.pack(f'<{n}I', *out[i:i + n]), self.BASE + 4 * i)]

    def thunk(self, out, i):   # the words of the thunk the copy's word i branches to, up to its branch back or exit
        pc = self.BASE + 4 * (xr.STUB_WORDS + i)
        t = xr.branch_info(out[xr.STUB_WORDS + i], pc)[1]; assert t is not None
        j = (t - self.BASE) // 4
        return [(x.mnemonic, x.op_str) for x in MD.disasm(struct.pack(f'<{len(out) - j}I', *out[j:]), self.BASE + 4 * j)]

    def test_stub(self):
        p, out, keys, off = self.built([LDR18, RET])
        d = self.dis(out, 0, xr.STUB_WORDS)
        self.assertEqual(d[0], ('adrp', f'x16, #{self.PAGE:#x}')); self.assertEqual(d[1], ('ldr', f'w16, [x16, #{xr.STATE_WORD:#x}]'))
        self.assertEqual(d[2], ('cbz', f'w16, #{self.BASE + 4 * off:#x}'), 'switch 0: the off path')
        self.assertEqual(d[3:11], [('stp', 'x19, x30, [sp, #-0x10]!'), ('mrs', 'x19, tpidrro_el0'), ('adrp', f'x16, #{self.KP:#x}'), ('ldr', 'x16, [x16]'),
                                   ('ldr', 'x19, [x19, x16]'), ('bl', f'#{self.BASE + 4 * xr.STUB_WORDS:#x}'), ('ldp', 'x19, x30, [sp], #0x10'), ('ret', '')])
        self.assertEqual(off, 11); self.assertEqual(d[12], ('b', '#0x104'), 'the off path goes on at the second instruction')
        self.assertEqual(keys, [5, xr.STUB_WORDS + 2 + 1], "the key page adrps (the stub's load, the return thunk's store), for the fixups count")
        self.assertEqual(xr.relocate_entry(B(0x100, 0x5000), 0x100, self.BASE + 44), B(self.BASE + 44, 0x5000), "an x18 site's branch moves")
        self.assertIsNone(xr.relocate_entry(0x58000040, 0x100, 0x7fffff00), 'a literal load that cannot reach')

    def test_a_dirty_call_and_a_clean_return(self):
        p, out, _, _ = self.built([PRO, LDR18, BL(0x108, 0x400), MOV0_18, EPI, RET])
        th = self.thunk(out, 2)
        self.assertEqual(th[:4], [('mrs', 'x17, tpidrro_el0'), ('adrp', f'x16, #{self.KP:#x}'), ('ldr', 'x16, [x16]'), ('str', 'x19, [x17, x16]')], 'R stored to the slot')
        self.assertEqual(th[4], ('bl', '#0x400'))
        self.assertEqual(th[5:9], [('mrs', 'x19, tpidrro_el0'), ('adrp', f'x16, #{self.KP:#x}'), ('ldr', 'x16, [x16]'), ('ldr', 'x19, [x19, x16]')], 'loaded again after it')
        self.assertEqual(th[9], ('b', f'#{self.BASE + 4 * (xr.STUB_WORDS + 3):#x}'))
        self.assertEqual(self.dis(out, xr.STUB_WORDS + 5), [('ret', '')], 'R unchanged since the load: the return needs no store')
        self.assertEqual(self.dis(out, xr.STUB_WORDS + 3), [('mov', 'x0, x19')])

    def test_a_read_only_function_stores_nothing(self):
        p, out, _, _ = self.built([PRO, 0x91000640, BL(0x108, 0x400), EPI, RET])   # add x0, x18, #1
        th = self.thunk(out, 2)
        self.assertEqual(th[0], ('bl', '#0x400'), 'R equals the slot: no store'); self.assertEqual(th[1][0], 'mrs', 'still loaded after the call')
        self.assertEqual(p['spills'], 0)

    def test_exits_store_r(self):
        starts = frozenset({0x100, 0x400})
        _, out, _, _ = self.built([LDR18, B(0x104, 0x400)], fn_starts=starts)                    # tail call
        self.assertEqual([m for m, _ in self.thunk(out, 1)[:5]], ['mrs', 'adrp', 'ldr', 'str', 'b'])
        _, out, _, _ = self.built([LDR18, 0xb4000000 | ((0x400 - 0x104) // 4) << 5, RET], fn_starts=starts)   # cbz x0 to another function
        self.assertEqual(MD.disasm(struct.pack('<I', out[xr.STUB_WORDS + 1]), 0).__next__().mnemonic, 'cbz')
        self.assertEqual([m for m, _ in self.thunk(out, 1)[:5]], ['mrs', 'adrp', 'ldr', 'str', 'b'])
        _, out, _, _ = self.built([LDR18, RET])
        self.assertEqual([m for m, _ in self.thunk(out, 1)[:5]], ['mrs', 'adrp', 'ldr', 'str', 'ret'])

    def test_a_tail_call_into_a_middle_keeps_x16_x17(self):
        _, out, _, _ = self.built([LDR18, B(0x104, 0x404)], fn_starts=frozenset({0x100, 0x400}))
        self.assertEqual([m for m, _ in self.thunk(out, 1)[:7]], ['stp', 'mrs', 'adrp', 'ldr', 'str', 'ldp', 'b'])
        _, out, _, _ = self.built([LDR18, B(0x104, 0x400)], fn_starts=frozenset({0x100, 0x400}))
        self.assertEqual(self.thunk(out, 1)[0][0], 'mrs', 'a function start: x16 / x17 are free')

    def test_indirect_branches(self):
        adr = lambda frm, to: 0x10000003 | ((to - frm) & 3) << 29 | (((to - frm) >> 2) & 0x7ffff) << 5    # adr x3
        f = [LDR18, adr(0x104, 0x110), 0xb4000040, 0xd61f0060, 0x91000652, RET]   # ldr x18; adr x3, +0x110; cbz x0, +8; br x3; add x18, x18, #1; ret
        p, out, _, _ = self.built(f)
        self.assertEqual(p['kind'][3], 'br_in'); self.assertEqual(out[xr.STUB_WORDS + 3], 0xd61f0060, 'stays in the copy, where the adr points too')
        self.assertEqual(out[xr.STUB_WORDS + 1], f[1], 'an adr inside the function keeps its offset')
        g = [LDR18, 0xf9400403, 0xd61f0060]   # ldr x3, [x0, #8]; br x3
        p, out, _, _ = self.built(g)
        self.assertEqual(p['kind'][2], 'br_out')
        self.assertEqual([m for m, _ in self.thunk(out, 2)], ['stp', 'mrs', 'adrp', 'ldr', 'str', 'ldp', 'br'], 'x16 / x17 kept around the store')

    def test_blr_through_x16(self):
        p, out, _, _ = self.built([PRO, LDR18, 0xd63f0200, EPI, RET])   # blr x16
        th = self.thunk(out, 2)
        self.assertEqual(th[0], ('stur', 'x15, [sp, #-8]'), 'x15 kept below sp for the store')
        self.assertEqual(th[1:5], [('mrs', 'x15, tpidrro_el0'), ('adrp', f'x17, #{self.KP:#x}'), ('ldr', 'x17, [x17]'), ('str', 'x19, [x15, x17]')])
        self.assertEqual(th[5:7], [('ldur', 'x15, [sp, #-8]'), ('blr', 'x16')])

    def test_unreached_words_stay_as_they_are(self):   # after the return: never run in the copy, perhaps data an adr reads
        p, out, _, _ = self.built([LDR18, RET, LDR18, ADRP(0, 0x10c, 0x5000)])
        self.assertEqual(p['kind'][2:], ['data', 'data']); self.assertEqual(p['sites'], 1)
        self.assertEqual(out[xr.STUB_WORDS + 2:xr.STUB_WORDS + 4], [LDR18, ADRP(0, 0x10c, 0x5000)])

    def test_pc_relative_words_move(self):
        p, out, _, _ = self.built([LDR18, ADRP(0, 0x104, 0x5000), RET])
        self.assertEqual(MD.disasm(struct.pack('<I', out[xr.STUB_WORDS + 1]), self.BASE + 4 * (xr.STUB_WORDS + 1)).__next__().op_str, 'x0, #0x5000')

    def test_out_of_reach(self):
        p = plan([LDR18, B(0x104, 0x400)])
        with self.assertRaisesRegex(xr.Refuse, 'out of reach|cannot reach'): xr.build(p, 0x10000000, self.KP, self.KI, self.PAGE)



def adr(rd, frm, to): return 0x10000000 | rd | ((to - frm) & 3) << 29 | (((to - frm) >> 2) & 0x7ffff) << 5


class Hardening(unittest.TestCase):
    """Shapes the review of the first version found the proof let through: writes capstone does not list, jump tables, stack arguments through the frame pointer,
    frame walks with x29 as the register, a split adrp + add from elsewhere"""
    def refused(self, words, why, **kw):
        with self.assertRaisesRegex(xr.Refuse, why): plan(words, **kw)

    def test_lse_atomics_write_their_second_register(self):
        for w, text in ((0xf8210052, 'ldadd x1, x18, [x2]'), (0xb8218052, 'swp w1, w18, [x2]'), (0x38e10052, 'ldaddalb w1, w18, [x2]')):
            x = ins(w); self.assertEqual(f'{x.mnemonic} {x.op_str}', text)
            self.assertIn(18, xr.writes(x), text)
        self.assertNotIn(18, xr.writes(ins(0xf832003f)), 'stadd x18, [x1]: reads only')
        p = plan([0xf8210052, RET])
        self.assertTrue(p['dirty'][1]); self.assertEqual(p['spills'], 1, 'the old value in R: the return stores it to the slot')

    def test_instructions_with_registers_they_do_not_name(self):
        for w in (0xf83fd012, 0x48207c52):   # ld64b x18, [x0] (writes x18..x25); casp x0, x1, x18, x19, [x2]
            self.refused([LDR18, w, RET], 'ld64b|casp|does not decode')

    def test_jump_tables(self):
        self.refused([LDR18, adr(3, 0x104, 0x114), 0x8b040863, 0xd61f0060, RET, ADD18, RET], 'adr of a label inside it')   # adr x3, base; add x3, x3, x4, lsl #2; br x3
        self.refused([LDR18, adr(3, 0x104, 0x118), 0xb4000040, 0xd61f0060, 0xf9400405, 0xd61f00a0, RET], 'indirect branch .* adr of a label')   # br x3 stays, br x5 leaves
        self.assertEqual(plan([LDR18, adr(3, 0x104, 0x110), 0xd61f0060, NOP, ADD18, RET])['br_in'], 1, 'the adr sets the br alone: it stays in the copy')

    def test_stack_arguments_through_the_frame_pointer(self):
        FP = 0x910003fd   # mov x29, sp
        self.refused([PRO, FP, LDR18, 0xf9400ba0, EPI, RET], 'at or above its entry sp')               # ldr x0, [x29, #16]: the first stack argument
        self.assertEqual(plan([PRO, FP, LDR18, 0xf94007a0, EPI, RET])['R'], 19, 'ldr x0, [x29, #8]: its own frame')
        self.refused([PRO, FP, LDR18, 0x910043a0, EPI, RET], 'address at or above')                    # add x0, x29, #16 (va_start)
        self.refused([PRO, FP, 0x910023a8, LDR18, 0xf9400500, EPI, RET], 'at or above its entry sp')   # add x8, x29, #8; ldr x0, [x8, #8]
        self.refused([PRO, 0x910003e8, 0xb4000040, 0x910023e8, 0xf9400100, LDR18, EPI, RET], 'differs between paths')   # x8 = sp or sp + 8; ldr x0, [x8]
        self.refused([PRO, FP, LDR18, 0xf8616ba0, EPI, RET], 'register offset')                        # ldr x0, [x29, x1]

    def test_x29_and_frame_walks(self):
        all_regs = [0xaa0003e0 | r << 16 for r in range(19, 29)]   # mov x0, x19..x28
        at = 0x100 + 4 * len(all_regs)
        f = all_regs + [0xf81f0ffe, LDR18, BL(at + 8, 0x400), 0xf84107fe, RET]   # str x30, [sp, #-16]!; ...; bl; ldr x30, [sp], #16; ret
        for callee, ok in (([RET], True), ([0xf94003a0, RET], False)):   # ldr x0, [x29]: a frame walk
            img = img_of(f); struct.pack_into(f'<{len(callee)}I', img, 0x400, *callee)
            nt = xr.Nothrow(img, [(0x400, 0x400 + 4 * len(callee))], {0x400: (False, set())}, lambda t: None)
            if ok: self.assertEqual(xr.plan(img, 0x100, 0x100 + 4 * len(f), nothrow=nt)['R'], 29)
            else:
                with self.assertRaisesRegex(xr.Refuse, 'read through x29'): xr.plan(img, 0x100, 0x100 + 4 * len(f), nothrow=nt)
        self.refused(f, 'read through x29')   # nothing to prove it with
        self.refused(all_regs + [LDR18, 0xf9400405, 0xd61f00a0], 'indirect branch .* x29')   # br x5

    def test_inbound_adrp_add_apart(self):
        img = img_of([LDR18, NOP, NOP, RET])
        struct.pack_into('<3I', img, 0x810, ADRP(1, 0x810, 0x100), NOP, 0x91000000 | 0x108 << 10 | 1 << 5 | 2)   # adrp x1; nop; add x2, x1, #0x108
        self.assertEqual(xr.inbound(img, 0x800, 0x900, [(0x100, 0x110)]), [(0x810, 0x108)])

# ---- The real rewriter on a small module ----
BID = 'a18a18a18a18a18a18a18a18a18a18a1'
F = [PRO, 0x910003fd, LDR18, ADD18, 0xf9000032, BL(0x114, 0x200), MOV0_18, EPI, RET]          # f(a, b): x18 = *a + 5; *b = x18; g(); return x18
G = [0x91019252, RET]                                                                             # g: x18 += 100
H = [0xd2800012, 0xb40000c0, 0xf8408422, 0x8b020252, 0xd1000400,                                 # h(n, p): x18 = 0; while (n) { x18 += *p++; n--; } (adr + br back)
     0x10000003 | ((0x304 - 0x314) & 3) << 29 | (((0x304 - 0x314) >> 2) & 0x7ffff) << 5, 0xd61f0060,
     0xf101925f, 0x54000000 | ((0x400 - 0x320) // 4) << 5 | 8, MOV0_18, RET]                      # if (x18 > 100) return k(); return x18
K = [0x910fa240, RET]                                                                             # k: return x18 + 1000
S = [LDR18, 0xd4000001, RET]                                                                      # svc: refused
FUNCS = {0x100: F, 0x200: G, 0x300: H, 0x400: K, 0x500: S}


def module():   # an NRO named main, as test_switch_page.py makes one, with the functions above
    raw = image(FUNCS)
    raw[0x1100:0x111c] = raw[0x20:0x3c]
    struct.pack_into('<I', raw, 4, 0x1100)
    struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x300c + len(FUNCS) * 8 - 0x1100)
    raw[0x10:0x14] = b'NRO0'
    struct.pack_into('<I', raw, 0x18, len(raw))
    struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000)
    raw[0x40:0x50] = bytes.fromhex(BID)
    return raw


def sha(words): return 'sha256:' + hashlib.sha256(struct.pack(f'<{len(words)}I', *words)).hexdigest()


ROWS = [(0x100, 0x124, sha(F), 'f'), (0x300, 0x32c, sha(H), 'h'), (0x500, 0x50c, sha(S), 's'), (0x200, 0x208, 'sha256:' + '0' * 64, 'g')]


def rewrite(rows=ROWS):
    """patch_nso.py from a copy of dm/tools beside the profile TEST → ({output file: bytes}, log)"""
    with tempfile.TemporaryDirectory() as tmp:
        tools, prof = Path(tmp) / 'dm/tools', Path(tmp) / 'dm/games/TEST'
        tools.mkdir(parents=True); prof.mkdir(parents=True)
        for f in (REPO / 'dm/tools').iterdir():
            if f.name != 'tests': (tools / f.name).symlink_to(f)
        (prof / 'game.tsv').write_text(''); (prof / 'patches.py').write_text(f'X18_RENAME = {{{BID!r}: {rows!r}}}\nBINDING = []\n')
        out = Path(tmp) / 'out'; out.mkdir()
        src = Path(tmp) / 'main.nro'; src.write_bytes(module())
        run = subprocess.run([sys.executable, str(tools / 'patch_nso.py'), str(src), str(out), 'main'], env=os.environ | {'DM_GAME': 'TEST', 'DM_GAMES_DIR': '', 'DM_REWRITE_J': '1'},
                             capture_output=True, text=True)
        if run.returncode: raise AssertionError(run.stdout + run.stderr)
        return {f.name: f.read_bytes() for f in out.iterdir()}, run.stdout


def fixups(files): return dict(line[2:].split('\t') for line in files['main.fixups.tsv'].decode().splitlines() if line.startswith('# '))


class Rewrite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files, cls.log = rewrite()
        cls.fx = fixups(cls.files)

    def test_log(self):
        self.assertRegex(self.log, r'main: x18 rename \+0x100\.\.\+0x124 \(f\): accepted, x18 as x19: 4 x18 sites, 1 calls, 1 exits')
        self.assertRegex(self.log, r'main: x18 rename \+0x300\.\.\+0x32c \(h\): accepted, x18 as x19: .* 1 indirect branches stay in the copy')
        self.assertRegex(self.log, r'\[RED\] main: x18 rename \+0x500\.\.\+0x50c \(s\): refused: another rewrite site')
        self.assertRegex(self.log, r"\[RED\] main: x18 rename \+0x200\.\.\+0x208 \(g\): refused: the function's bytes do not match the row")

    def test_switch_and_entry(self):
        self.assertEqual(self.fx['ENV:DM_X18_RENAME:1:1:1'], f'{xr.STATE_WORD:#x}', 'on by default, 0 turns it off')
        page = int(self.fx['SWITCH_STATE_OFF'], 16)
        code = self.files['main.patched.bin']
        for fn in (0x100, 0x300):
            w = struct.unpack_from('<I', code, fn)[0]
            self.assertEqual(w & 0xfc000000, 0x14000000)
            stub = fn + xr.signed(w & 0x3ffffff, 26) * 4
            first = list(MD.disasm(code[stub:stub + 8], stub))
            self.assertEqual(first[0].op_str, f'x16, #{page:#x}', 'the stub reads the switch page')
        changed = self.files['main.changed.tsv'].decode()
        self.assertIn('0x100\t0x24\n', changed, "the renamed function's words: a cheat there would not run")

    def test_nothing_else_moves(self):
        base, _ = rewrite([ROWS[2]])   # a row the proof refuses: the same switch page, nothing installed
        a, b = base['main.patched.bin'], self.files['main.patched.bin']
        diff = [o for o in range(0, len(a), 4) if a[o:o + 4] != b[o:o + 4]]
        self.assertEqual(diff[:2], [0x100, 0x300], 'the two entry words, then only the copies after the patch area the rest of the rewrite wrote')
        self.assertTrue(all(o >= int(fixups(base)['PATCH_OFF'], 16) for o in diff[2:]))
        for k in ('main.sites.tsv', 'main.gates.tsv', 'main.cuts.tsv'): self.assertEqual(base[k], self.files[k], k)


HARNESS = r'''#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <libkern/OSCacheControl.h>
static uint64_t slot;   // the guest x18 (thread slot K18)
static uint8_t *load(const char *path, uint64_t key_page, uint64_t page, uint32_t sw) {
    FILE *f = fopen(path, "rb"); fseek(f, 0, SEEK_END); long n = ftell(f); rewind(f);
    size_t size = (n + 0xffff) & ~0xffffUL;
    uint8_t *b = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (fread(b, 1, n, f) != (size_t)n) exit(2);
    fclose(f);
    uint64_t tp; __asm__ volatile("mrs %0, TPIDRRO_EL0" : "=r"(tp)); uint64_t so = (uint64_t)&slot - tp; memcpy(b + key_page, &so, 8);
    memcpy(b + page + 0xff0, &sw, 4);
    if (sw)   // switch on: the original bodies after their entry branch become traps, so only the copies can give the right answers
        for (uint32_t o = 4, brk = 0xd4200020; o < 0x2c; o += 4) { if (o < 0x24) memcpy(b + 0x100 + o, &brk, 4); memcpy(b + 0x300 + o, &brk, 4); }
    sys_icache_invalidate(b, size);
    if (mprotect(b, size, PROT_READ | PROT_EXEC)) exit(3);
    return b;
}
int main(int argc, char **argv) {
    uint64_t kp = strtoull(argv[2], 0, 16), page = strtoull(argv[3], 0, 16);
    for (uint32_t sw = 0; sw < 2; sw++) {
        uint8_t *b = load(argv[1], kp, page, sw);
        uint64_t (*f)(uint64_t *, uint64_t *) = (void *)(b + 0x100);
        uint64_t (*h)(uint64_t, uint64_t *) = (void *)(b + 0x300);
        for (uint64_t a = 0; a < 3; a++) {
            uint64_t x = 7 * a + 1, out = 0; slot = 0xdead;
            uint64_t r = f(&x, &out);
            printf("f %u %llu %llu %llu %llu\n", sw, (unsigned long long)x, (unsigned long long)r, (unsigned long long)out, (unsigned long long)slot);
        }
        uint64_t arr[8] = {3, 9, 27, 81, 1, 2, 4, 8};
        for (uint64_t n = 0; n <= 8; n++) {
            slot = 0xbeef; uint64_t r = h(n, arr);
            printf("h %u %llu %llu %llu\n", sw, (unsigned long long)n, (unsigned long long)r, (unsigned long long)slot);
        }
    }
    return 0;
}
'''


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the rewritten module natively on an arm64 Mac')
class Native(unittest.TestCase):
    def test_off_and_on_agree_with_the_guest(self):
        files, _ = rewrite()
        fx = fixups(files)
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'main.patched.bin').write_bytes(files['main.patched.bin']); (Path(d) / 'h.c').write_text(HARNESS)
            subprocess.run(['xcrun', 'clang', '-O1', '-Wall', '-Werror', str(Path(d) / 'h.c'), '-o', str(Path(d) / 'h')], check=True)
            out = subprocess.run([str(Path(d) / 'h'), str(Path(d) / 'main.patched.bin'), fx['KEY_PAGE_OFF'], fx['SWITCH_STATE_OFF']], check=True, capture_output=True, text=True).stdout
        rows = [line.split() for line in out.splitlines()]
        fs = [tuple(map(int, r[1:])) for r in rows if r[0] == 'f']
        hs = [tuple(map(int, r[1:])) for r in rows if r[0] == 'h']
        self.assertEqual(len(fs), 6); self.assertEqual(len(hs), 18)
        for sw, x, r, o, s in fs:
            self.assertEqual((r, o, s), (x + 105, x + 5, x + 105), f'f with the switch at {sw}: the guest x18 g changed came back, and is the slot after the return')
        arr = [3, 9, 27, 81, 1, 2, 4, 8]
        for sw, n, r, s in hs:
            t = sum(arr[:n])
            self.assertEqual((r, s), (t + 1000 if t > 100 else t, t), f'h({n}) with the switch at {sw}')


if __name__ == '__main__':
    unittest.main()
