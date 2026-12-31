"""A target frame rate the game steps by, found by its readers and stores (dm/tools/fps_target.py), on synthetic code, no game files: readers through the global itself (adrp + add) and
through its GOT slot (a relative relocation), the conversion into another register, too few readers, no store of 30, a dividend other than 60.0, and two fields that qualify."""
import struct
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nso_asm import ADRP, ADDI, BL, LDRX
import fps_target

RET = 0xd65f03c0
TEXT, RO, DATA, END = 0x8000, 0x8000, 0xa000, 0xc000
MOD0, DYN, RELA, GOT, GLOBAL, GLOBAL2, FIELD = 0x40, 0x9000, 0x9100, 0xa008, 0xa5d8, 0xa600, 0x1dc


def movz(d, v): return 0x52800000 | (1 << 21 if v > 0xffff else 0) | ((v >> 16 if v > 0xffff else v) & 0xffff) << 5 | d
def fmov_s_w(d, n): return 0x1E270000 | n << 5 | d
def scvtf(d, n): return 0x5E21D800 | n << 5 | d
def fdiv(d, n, m): return 0x1E201800 | m << 16 | n << 5 | d
def ldr_s(t, n, off): return 0xBD400000 | (off // 4) << 10 | n << 5 | t
def str_w(t, n, off): return 0xB9000000 | (off // 4) << 10 | n << 5 | t


def obj(at, g, got):
    """x8 = the object: the global's value, its address made by adrp + add, or read from its GOT slot (adrp + ldr)"""
    if got: return [ADRP(8, at, GOT), LDRX(8, 8, (GOT & 0xfff) // 8), LDRX(8, 8)]
    return [ADRP(8, at, g), ADDI(8, 8, g & 0xfff), LDRX(8, 8)]


def reader(at, g=GLOBAL, got=False, sixty=0x42700000, conv_to=0):
    w = obj(at, g, got)
    return w + [ldr_s(0, 8, FIELD), movz(9, sixty), fmov_s_w(1, 9), scvtf(conv_to, 0), fdiv(2, 1, conv_to), RET]


def store(at, value, g=GLOBAL, got=False): return [movz(9, value)] + obj(at + 4, g, got) + [str_w(9, 8, FIELD), RET]


def image(*seqs):
    img = bytearray(END)
    struct.pack_into('<I', img, 4, MOD0); img[MOD0:MOD0 + 4] = b'MOD0'; struct.pack_into('<i', img, MOD0 + 4, DYN - MOD0)
    struct.pack_into('<qQqQqQ', img, DYN, 7, RELA, 8, 24, 0, 0)             # DT_RELA, DT_RELASZ: one relocation
    struct.pack_into('<QQq', img, RELA, GOT, 1027, GLOBAL)                 # R_AARCH64_RELATIVE: the GOT slot holds the global's address
    at = 0x1000
    for s in seqs:
        words = s(at)
        struct.pack_into('<' + 'I' * len(words), img, at, *words)
        at += 4 * len(words) + 0x20
    return img


def find(img): return fps_target.find(bytes(img), TEXT, RO, DATA)


N = fps_target.MIN_READERS


class FindTest(unittest.TestCase):
    def test_readers_and_a_store_of_30(self):
        g, f, why = find(image(*[reader] * N, lambda a: store(a, 60), lambda a: store(a, 30)))
        self.assertEqual((g, f), (GLOBAL, FIELD), why)
        self.assertIn('set to 60 at', why)

    def test_through_the_got_slot(self):
        g, f, why = find(image(*[lambda a: reader(a, got=True)] * N, lambda a: store(a, 30, got=True)))
        self.assertEqual((g, f), (GLOBAL, FIELD), why)

    def test_conversion_into_another_register(self):
        g, f, why = find(image(*[lambda a: reader(a, conv_to=3)] * N, lambda a: store(a, 30)))
        self.assertEqual((g, f), (GLOBAL, FIELD), why)

    def test_too_few_readers(self):
        g, f, why = find(image(*[reader] * (N - 1), lambda a: store(a, 30)))
        self.assertIsNone(g, why)

    def test_no_store_of_30(self):
        g, f, why = find(image(*[reader] * N, lambda a: store(a, 60)))
        self.assertIsNone(g, why)

    def test_another_dividend(self):
        g, f, why = find(image(*[lambda a: reader(a, sixty=0x41f00000)] * N, lambda a: store(a, 30)))   # 30.0 / field
        self.assertIsNone(g, why)

    def test_two_fields_fail_closed(self):
        g, f, why = find(image(*[reader] * N, lambda a: store(a, 30), *[lambda a: reader(a, g=GLOBAL2)] * N, lambda a: store(a, 30, g=GLOBAL2)))
        self.assertIsNone(g)
        self.assertTrue(why.startswith('[RED] '), why)


class LiquidEngineTest(unittest.TestCase):
    def test_only_the_named_render_wait_with_both_verified_calls_matches(self):
        present, sleep = 0x500, 0x700
        for start in (0x1000, 0x2040):
            at = start + 0x10
            img = image()
            words = (0x528aaaa8, 0x72a840a8, 0x1e624000, 0x1e210800, 0x1e270101, 0x1e212000, 0x5400012a,
                     0x528aaaa9, 0x72a840a9, 0x1e270121, 0x52807d08, 0x1e203820, 0x1e390009, 0x1b087d20,
                     BL(at + 0x38, sleep), LDRX(0, 19, 0x4e0 // 8), BL(at + 0x40, present))
            struct.pack_into('<17I', img, at, *words)
            symbols = {'_ZN14LiquidRenderer17_OnProcessMessageEP13MessageHeader': (start, 0x100),
                       '_ZN18RenderingDeviceNvn7PresentEP8RDWindow': (present, 4)}
            with patch('nso_syms.defined', return_value=symbols), patch('nso_code.fde_ranges', return_value=[]), \
                 patch('nso_match.Image._plt_import', side_effect=lambda target: 'usleep' if target == sleep else None):
                self.assertEqual(fps_target.liquid_render_limit(img, TEXT), (at, at + 0x1c))
                struct.pack_into('<I', img, at + 0x3c, LDRX(0, 19, 0x4f0 // 8))
                self.assertEqual(fps_target.liquid_render_limit(img, TEXT), (at, at + 0x1c))
                struct.pack_into('<I', img, at + 0x38, BL(at + 0x38, sleep + 0x10))
                self.assertEqual(fps_target.liquid_render_limit(img, TEXT), ())
                struct.pack_into('<I', img, at + 0x38, words[14])
                struct.pack_into('<I', img, at + 0x40, BL(at + 0x40, present + 0x10))
                self.assertEqual(fps_target.liquid_render_limit(img, TEXT), ())


class REEngineTest(unittest.TestCase):
    LOOP = 0x1000
    ACCESSORS = 0x2000

    def make_image(self, *, other_slot=False, other_fixed_rate=False):
        img = image()
        names = b'via.Application\0get_MaxFps\0set_MaxFps\0'
        img[RO:RO + len(names)] = names
        limit = FIELD + 4
        loop = [ldr_s(13, 19, FIELD), ldr_s(1, 19, limit), fdiv(15, 13, 1),
                0xbd041e60, 0x1e2021e0, ldr_s(0, 19, FIELD if other_fixed_rate else limit), 0xf9000bf9, fdiv(1, 13, 0)]
        struct.pack_into('<8I', img, self.LOOP, *loop)
        for j, field in enumerate((FIELD, FIELD, limit, limit)):
            at = self.ACCESSORS + j * 20
            load = ldr_s(0, 8, field)
            code = obj(at, GLOBAL, got=True) + [load if j % 2 == 0 else load & ~0x00400000, RET]
            if other_slot and j == 3:
                code[1] = LDRX(8, 8, ((GOT + 8) & 0xfff) // 8)
            struct.pack_into('<5I', img, at, *code)
        return img

    def test_re_engine_rate_and_global(self):
        with patch('nso_code.fde_ranges', return_value=[(self.LOOP, self.LOOP + 32)]):
            ptr, field, why = fps_target.find_float(bytes(self.make_image()), TEXT, DATA, END)
        self.assertEqual((ptr, field), (GLOBAL, FIELD + 4), why)

    def test_rejects_disagreement_between_the_accessors_or_timing_paths(self):
        with patch('nso_code.fde_ranges', return_value=[(self.LOOP, self.LOOP + 32)]):
            for img in (self.make_image(other_slot=True), self.make_image(other_fixed_rate=True)):
                self.assertIsNone(fps_target.find_re_engine(bytes(img), TEXT, DATA)[0])


class HedgehogEngineTest(unittest.TestCase):
    @staticmethod
    def reset(at, ptr=GLOBAL, field=FIELD):
        return obj(at, ptr, got=False)[:2] + [LDRX(19, 8), 0x39407008, 0x39004268, 0xb9401808,
                                              str_w(8, 19, field), str_w(8, 19, 0x144), RET]

    @staticmethod
    def budget(at, ptr=GLOBAL, field=FIELD, got=False):
        return obj(at, ptr, got) + [ldr_s(3, 8, field), 0x1e2e1002, fdiv(4, 2, 3), movz(8, 0x447a0000), fmov_s_w(5, 8),
                                    0x528aaac8, 0x72a830a8, 0x1e250884, 0x1e202068, RET]

    def test_resolves_the_clock_when_its_slot_is_in_bss(self):
        ptr = END + 0x100
        img = image(lambda a: self.reset(a, ptr), lambda a: self.budget(a, got=True))
        struct.pack_into('<q', img, RELA + 16, ptr)
        result = fps_target.find_float(bytes(img), TEXT, DATA, ptr + 8)
        self.assertEqual(result[:2], (ptr, FIELD), result[2])
        self.assertIsNone(fps_target.find_float(bytes(img), TEXT, DATA, ptr)[0])

    def test_rejects_a_budget_for_a_different_clock_or_field(self):
        for budget in (lambda a: self.budget(a, GLOBAL2), lambda a: self.budget(a, field=FIELD + 4)):
            img = image(self.reset, budget)
            self.assertIsNone(fps_target.find_float(bytes(img), TEXT, DATA, END)[0])

    def test_rejects_two_clocks(self):
        img = image(self.reset, self.budget, lambda a: self.reset(a, GLOBAL2), lambda a: self.budget(a, GLOBAL2))
        ptr, field, why = fps_target.find_float(bytes(img), TEXT, DATA, END)
        self.assertEqual((ptr, field), (None, None))
        self.assertTrue(why.startswith('[RED] '), why)


class AnvilLimiterTest(unittest.TestCase):
    def make_image(self, *, ptr=0xa200, field=0x98, low_flag=0xa119, with_strings=True, with_getter=True,
                   with_backup=True, duplicate=False, setter_reg=8, flag_reg=9, ptr_reg=10):
        img = image()
        if with_strings:
            s = b'FrameRateTarget\0UseFrameRateLimiterInCutscene\0'
            img[RO:RO + len(s)] = s

        def emit_setter(at, p, f, lf, kreg, preg, qreg):
            words = [
                0x52a84400 | kreg,                                               # movz wK, #0x4220, lsl #16 (40.0f)
                ADRP(preg, at + 4, lf),                                          # adrp xP, lf_page
                0x1e270001 | (kreg << 5),                                        # fmov s1, wK
                0x1e212000,                                                      # fcmp s0, s1
                0x2f00e401,                                                      # movi d1, #0
                0x1e214404,                                                      # fccmp s0, s1, #4, mi
                0x1a9fd7e0 | kreg,                                               # cset wK, gt
                0x39000000 | ((lf & 0xfff) << 10) | (preg << 5) | kreg,          # strb wK, [xP, #lf_lo]
                ADRP(qreg, at + 32, p),                                          # adrp xQ, p_page
                LDRX(qreg, qreg, (p & 0xfff) // 8),                              # ldr xQ, [xQ, #p_lo]
                0xbd000000 | ((f // 4) << 10) | (qreg << 5),                     # str s0, [xQ, #field]
                RET,
            ]
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        def emit_getter(at, p, f, qreg):
            words = [
                ADRP(qreg, at, p),
                LDRX(qreg, qreg, (p & 0xfff) // 8),
                0xbd400000 | ((f // 4) << 10) | (qreg << 5),
                RET,
            ]
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        def emit_backup(at, f, lf, kreg, preg, qreg):
            words = [
                0x52a84400 | kreg,
                ADRP(preg, at + 4, lf),
                0xbd400000 | (((f + 4) // 4) << 10) | (qreg << 5),               # ldr s0, [xQ, #field+4]
                0xbd000000 | ((f // 4) << 10) | (qreg << 5),                     # str s0, [xQ, #field]
                0x39000000 | ((lf & 0xfff) << 10) | (preg << 5) | kreg,          # strb wK, [xP, #lf_lo]
                RET,
            ]
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        emit_setter(0x1000, ptr, field, low_flag, setter_reg, flag_reg, ptr_reg)
        if with_getter:
            emit_getter(0x1400, ptr, field, ptr_reg)
        if with_backup:
            emit_backup(0x1800, field, low_flag, setter_reg, flag_reg, ptr_reg)
        if duplicate:
            emit_setter(0x2000, ptr + 8, field + 8, low_flag + 1, setter_reg, flag_reg, ptr_reg)
            emit_getter(0x2400, ptr + 8, field + 8, ptr_reg)
        return bytes(img)

    def test_finds_anvil_limiter_and_backup_copy(self):
        img = self.make_image(ptr=0xa200, field=0x98, low_flag=0xa119, setter_reg=11, flag_reg=12, ptr_reg=13)
        got, why = fps_target.find_anvil_limiter(img, TEXT, RO, DATA, END)
        self.assertEqual(got, (0xa200, 0x98, 0xa119, 2), why)

    def test_single_copy_without_backup_restore(self):
        img = self.make_image(with_backup=False)
        got, why = fps_target.find_anvil_limiter(img, TEXT, RO, DATA, END)
        self.assertEqual(got, (0xa200, 0x98, 0xa119, 1), why)

    def test_requires_strings_and_getter(self):
        self.assertEqual(fps_target.find_anvil_limiter(self.make_image(with_strings=False), TEXT, RO, DATA, END), (None, ''))
        self.assertEqual(fps_target.find_anvil_limiter(self.make_image(with_getter=False), TEXT, RO, DATA, END), (None, ''))

    def test_multiple_candidates_fail_closed(self):
        got, why = fps_target.find_anvil_limiter(self.make_image(duplicate=True), TEXT, RO, DATA, END)
        self.assertIsNone(got)
        self.assertTrue(why.startswith('[RED] '), why)


class KatanaFpsModeTest(unittest.TestCase):
    def make_image(self, mode_addr=0xaeb8, table_stride=4, split_store=False,
                   with_reader=True, duplicate=False):
        img = bytearray(END)

        def write_table(at, stride):
            if stride == 4:
                struct.pack_into('<3I', img, at, 30, 60, 120)
            else:
                for i, fps in enumerate((30, 60, 120)):
                    struct.pack_into('<III', img, at + i * 12, 0, 0, fps)

        def emit_setter(at, addr, split=False):
            words = [
                0x7100781f,                           # cmp w0, #0x1e
                0x540000e0,                           # b.eq ...
                0x7101e01f,                           # cmp w0, #0x78
                0x540000e0,                           # b.eq ...
                0x7100f01f,                           # cmp w0, #0x3c
                0x54000101,                           # b.ne ret
                0x52800028,                           # mov w8, #1
                0x14000004,                           # b store
                0x2a1f03e8,                           # mov w8, wzr
                0x14000002,                           # b store
                0x52800048,                           # mov w8, #2
            ]
            store_pc = at + len(words) * 4
            if split:
                words.append(ADRP(9, store_pc, addr))
                words.append(0x91000000 | ((addr & 0xfff) << 10) | (9 << 5) | 9)   # add x9, x9, #lo
                words.append(0x39000000 | (9 << 5) | 8)                            # strb w8, [x9]
            else:
                words.append(ADRP(9, store_pc, addr))
                words.append(0x39000000 | ((addr & 0xfff) << 10) | (9 << 5) | 8)   # strb w8, [x9, #lo]
            words.append(RET)
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        def emit_reader(at, addr, tab):
            words = [
                ADRP(8, at, addr),
                0x39400000 | ((addr & 0xfff) << 10) | (8 << 5) | 8,               # ldrb w8, [x8, #lo]
                ADRP(10, at + 8, tab),
                0x91000000 | ((tab & 0xfff) << 10) | (10 << 5) | 10,              # add x10, x10, #tab_lo
                RET,
            ]
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        tab = RO + 0x100
        write_table(tab, table_stride)
        emit_setter(0x1000, mode_addr, split=split_store)
        if with_reader:
            emit_reader(0x1400, mode_addr, tab)
        if duplicate:
            emit_setter(0x2000, mode_addr + 1, split=False)
            emit_reader(0x2400, mode_addr + 1, tab)
        return bytes(img)

    def test_finds_stride4_and_stride12_tables(self):
        got, why = fps_target.find_katana_fps_mode(self.make_image(table_stride=4), TEXT, RO, DATA, END)
        self.assertEqual(got, 0xaeb8, why)
        got, why = fps_target.find_katana_fps_mode(self.make_image(table_stride=12), TEXT, RO, DATA, END)
        self.assertEqual(got, 0xaeb8, why)

    def test_finds_split_add_store(self):
        got, why = fps_target.find_katana_fps_mode(self.make_image(split_store=True), TEXT, RO, DATA, END)
        self.assertEqual(got, 0xaeb8, why)

    def test_requires_table_reader(self):
        self.assertEqual(
            fps_target.find_katana_fps_mode(self.make_image(with_reader=False), TEXT, RO, DATA, END),
            (None, ''),
        )

    def test_multiple_candidates_fail_closed(self):
        got, why = fps_target.find_katana_fps_mode(self.make_image(duplicate=True), TEXT, RO, DATA, END)
        self.assertIsNone(got)
        self.assertTrue(why.startswith('[RED] '), why)


class KatanaFpsTableModeTest(unittest.TestCase):
    def make_image(self, mode_addr=0xa600, got_slot=0xa080, use_got=False,
                   readers=4, with_writer=True, duplicate=False, use_smull=False,
                   unrelated_idx=False, unrelated_tab=False, unrelated_stride=False,
                   use_smsubl=False, neighbor_global=None):
        img = bytearray(END)
        struct.pack_into('<I', img, 4, MOD0)
        img[MOD0:MOD0 + 4] = b'MOD0'
        struct.pack_into('<i', img, MOD0 + 4, DYN - MOD0)
        struct.pack_into('<qQqQqQ', img, DYN, 7, RELA, 8, 24, 0, 0)
        struct.pack_into('<QQq', img, RELA, got_slot, 1027, mode_addr)

        tab = RO + 0x200
        rows = (
            (60, 1.0 / 60.0, 1, 1, 1.0 / 15.0),
            (30, 1.0 / 30.0, 2, 2, 1.0 / 15.0),
            (60, 1.0 / 60.0, 1, 1, 1.0 / 15.0),
            (120, 1.0 / 120.0, 1, 1, 1.0 / 15.0),
        )
        for i, r in enumerate(rows):
            struct.pack_into('<IfIIf', img, tab + i * 20, *r)

        def emit_reader(at, addr, via_got=False):
            words = []
            if neighbor_global is not None:
                words.append(ADRP(12, at, neighbor_global))
                words.append(0xb980018c | (((neighbor_global & 0xfff) // 4) << 10))  # ldrsw x12, [x12, #lo]
            p_load = at + len(words) * 4
            if via_got:
                words.append(ADRP(8, p_load, got_slot))
                words.append(LDRX(8, 8, (got_slot & 0xfff) // 8))
                words.append(0xb9800108)                                          # ldrsw x8, [x8]
            else:
                words.append(ADRP(8, p_load, addr))
                words.append(0xb9800108 | (((addr & 0xfff) // 4) << 10))          # ldrsw x8, [x8, #lo]
            idx = 2 if unrelated_idx else 8
            sreg = 3 if unrelated_stride else 9
            if use_smull:
                words.append(0x52800289)                                          # mov w9, #0x14
                words.append(0x9b207c08 | (sreg << 16) | (idx << 5))              # smull x8, wIdx, wS
                p_tab = at + len(words) * 4
                words.extend([
                    ADRP(10, p_tab, tab),
                    0x9100014a | ((tab & 0xfff) << 10),                           # add x10, x10, #tab_lo
                    0xb8686948 if not unrelated_tab else 0xb8686888,              # ldr w8, [x10/x4, x8]
                    RET,
                ])
            else:
                p_tab = at + len(words) * 4
                ra = 4 if unrelated_tab else 10
                op = 0x9b208008 if use_smsubl else 0x9b200008
                words.extend([
                    ADRP(10, p_tab, tab),
                    0x9100014a | ((tab & 0xfff) << 10),                           # add x10, x10, #tab_lo
                    0x52800289,                                                    # mov w9, #0x14
                    op | (sreg << 16) | (ra << 10) | (idx << 5),                  # smaddl/smsubl x8, wIdx, wS, xA
                    RET,
                ])
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        def emit_writer(at, addr):
            idx = 2 if unrelated_idx else 1
            sreg = 3 if unrelated_stride else 8
            ra = 4 if unrelated_tab else 9
            op = 0x9b208008 if use_smsubl else 0x9b200008
            words = [
                ADRP(8, at, addr),
                ADRP(9, at + 4, tab),
                0x91000129 | ((tab & 0xfff) << 10),                               # add x9, x9, #tab_lo
                0xb9000101 | (((addr & 0xfff) // 4) << 10),                       # str w1, [x8, #lo]
                0x52800288,                                                        # mov w8, #0x14
                op | (sreg << 16) | (ra << 10) | (idx << 5),                      # smaddl/smsubl x8, wIdx, wS, xA
            ]
            if neighbor_global is not None:
                p_nb = at + len(words) * 4
                words.extend([
                    ADRP(12, p_nb, neighbor_global),
                    0xb9000180 | (((neighbor_global & 0xfff) // 4) << 10),        # str w0, [x12, #lo]
                ])
            words.append(RET)
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        for i in range(readers):
            emit_reader(0x1000 + i * 0x40, mode_addr, via_got=(use_got and i % 2 == 1))
        if with_writer:
            emit_writer(0x1800, mode_addr)
        if duplicate:
            for i in range(4):
                emit_reader(0x2000 + i * 0x40, mode_addr + 8, via_got=False)
            emit_writer(0x2800, mode_addr + 8)
        return bytes(img)

    def test_finds_direct_got_and_smull_readers(self):
        got, why = fps_target.find_katana_fps_table_mode(self.make_image(use_got=False), TEXT, RO, DATA, END)
        self.assertEqual(got, 0xa600, why)
        got2, why2 = fps_target.find_katana_fps_table_mode(self.make_image(use_got=True), TEXT, RO, DATA, END)
        self.assertEqual(got2, 0xa600, why2)
        got3, why3 = fps_target.find_katana_fps_table_mode(self.make_image(use_smull=True), TEXT, RO, DATA, END)
        self.assertEqual(got3, 0xa600, why3)

    def test_unrelated_index_table_stride_or_smsubl_rejected(self):
        for kw in (
            {'unrelated_idx': True},
            {'unrelated_idx': True, 'use_smull': True},
            {'unrelated_tab': True},
            {'unrelated_tab': True, 'use_smull': True},
            {'unrelated_stride': True},
            {'use_smsubl': True},
        ):
            with self.subTest(**kw):
                self.assertEqual(
                    fps_target.find_katana_fps_table_mode(self.make_image(**kw), TEXT, RO, DATA, END),
                    (None, ''),
                )

    def test_unrelated_neighbor_global_ignored(self):
        got, why = fps_target.find_katana_fps_table_mode(
            self.make_image(neighbor_global=0xa620), TEXT, RO, DATA, END
        )
        self.assertEqual(got, 0xa600, why)

    def test_requires_enough_readers_and_writer(self):
        self.assertEqual(
            fps_target.find_katana_fps_table_mode(self.make_image(readers=2), TEXT, RO, DATA, END),
            (None, ''),
        )
        self.assertEqual(
            fps_target.find_katana_fps_table_mode(self.make_image(with_writer=False), TEXT, RO, DATA, END),
            (None, ''),
        )

    def test_multiple_candidates_fail_closed(self):
        got, why = fps_target.find_katana_fps_table_mode(self.make_image(duplicate=True), TEXT, RO, DATA, END)
        self.assertIsNone(got)
        self.assertTrue(why.startswith('[RED] '), why)


class CryEngineFpsTest(unittest.TestCase):
    SLEEP = 0x7000
    UNLOCK = 0x7040

    def make_image(self, *, maxfps_va=0xa200, period_va=0xa408, with_string=True,
                   with_period=True, rodata_scale=False, dup_maxfps=False, dup_period=False):
        img = bytearray(END)
        str_va = RO + 0x100
        scale_va = RO + 0x140
        if with_string:
            img[str_va:str_va + 11] = b'sys_MaxFPS\0'
        struct.pack_into('<I', img, scale_va, 0x49742400)  # 1e6f
        img[RO + 0x200:RO + 0x226] = b'_ZN2nn2os11SleepThreadENS_8TimeSpanE\0'

        def emit_reg(at, var_va, name_reg=1):
            words = [
                0xf9400008,                                                        # ldr x8, [x0]
                ADRP(name_reg, at + 4, str_va),
                0x91000001 | ((str_va & 0xfff) << 10) | (name_reg << 5),          # add x1, xR, #lo
                ADRP(2, at + 12, var_va),
                0x91000002 | ((var_va & 0xfff) << 10) | (2 << 5),                 # add x2, x2, #lo
                0xf9402108,                                                        # ldr x8, [x8, #0x40]
                0x12800003,                                                        # mov w3, #-1
                0xd63f0100,                                                        # blr x8
                RET,
            ]
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        def emit_sleep(at, per_va, use_rodata=False):
            words = [
                ADRP(20, at, per_va),
                0x91000014 | ((per_va & 0xfff) << 10) | (20 << 5),                # add x20, x20, #lo
                BL(at + 8, self.UNLOCK),
                0xbd400280,                                                        # ldr s0, [x20]
                0x1e282000,                                                        # fcmp s0, s8
            ]
            # b.le jumps past bl SleepThread
            body_len = 8 if use_rodata else 9
            words.append(0x5400000d | (((body_len + 1) & 0x7ffff) << 5))          # b.le after_sleep
            if use_rodata:
                p_adrp = at + len(words) * 4
                words.extend([
                    ADRP(8, p_adrp, scale_va),
                    0xbd400101 | (((scale_va & 0xfff) // 4) << 10),               # ldr s1, [x8, #lo]
                    0x1e283800,                                                    # fsub s0, s0, s8
                ])
            else:
                words.extend([
                    0x52848008,                                                    # movz w8, #0x2400
                    0x72a92e88,                                                    # movk w8, #0x4974, lsl #16
                    0x1e283800,                                                    # fsub s0, s0, s8
                    0x1e270101,                                                    # fmov s1, w8
                ])
            p_bl = at + (len(words) + 4) * 4
            words.extend([
                0x1e210800,                                                        # fmul s0, s0, s1
                0x52807d09,                                                        # movz w9, #0x3e8
                0x9e380008,                                                        # fcvtzs x8, s0
                0x9b097d00,                                                        # mul x0, x8, x9
                BL(p_bl, self.SLEEP),
                RET,
            ])
            struct.pack_into(f'<{len(words)}I', img, at, *words)

        emit_reg(0x1000, maxfps_va)
        if dup_maxfps:
            emit_reg(0x1100, maxfps_va + 4, name_reg=9)
        if with_period:
            emit_sleep(0x2000, period_va, use_rodata=rodata_scale)
        if dup_period:
            emit_sleep(0x2200, period_va + 4, use_rodata=False)
        return bytes(img)

    def _run(self, img):
        with patch('nso_match.Image') as MockImg:
            MockImg.return_value._plt_import.side_effect = (
                lambda t: '_ZN2nn2os11SleepThreadENS_8TimeSpanE' if t == self.SLEEP else None
            )
            return fps_target.find_cryengine_fps(img, TEXT, RO, DATA, END)

    def test_finds_maxfps_and_render_period(self):
        got, why = self._run(self.make_image())
        self.assertEqual(got, (0xa200, 0xa408), why)
        got2, why2 = self._run(self.make_image(rodata_scale=True))
        self.assertEqual(got2, (0xa200, 0xa408), why2)

    def test_finds_maxfps_without_render_period(self):
        got, why = self._run(self.make_image(with_period=False))
        self.assertEqual(got, (0xa200, None), why)

    def test_missing_string_returns_none(self):
        self.assertEqual(self._run(self.make_image(with_string=False)), (None, ''))

    def test_multiple_candidates_fail_closed(self):
        got, why = self._run(self.make_image(dup_maxfps=True))
        self.assertIsNone(got)
        self.assertTrue(why.startswith('[RED] '), why)
        got2, why2 = self._run(self.make_image(dup_period=True))
        self.assertIsNone(got2)
        self.assertTrue(why2.startswith('[RED] '), why2)


if __name__ == '__main__':
    unittest.main()
