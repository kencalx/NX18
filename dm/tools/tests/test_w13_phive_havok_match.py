"""Tests for dm/tools/phive_crowd.py (build-ID-free Phive/Owl crowd matcher and Havok kernel namer)
and its integration with dm/games/0400486024DEC000/patches.py.

Covers:
  - Synthetic positive ARM64 image with shifted/custom struct offsets and registers (0 hardcoded offsets)
  - Synthetic negative and fail-closed corruption tests (missing strings, partial sibling, duplicates,
    offset mismatch, missing cloth/shadow path, ambiguous calcskip consumer)
  - Synthetic Havok kernel naming across adrp+add xrefs, Itanium RTTI vtables, and metadata structs
  - Real OOT v131072 main NSO verification (skipped cleanly if OOT_MAIN absent): exact 7/7 site
    recovery matching patches.py word-for-word, Unicorn 2.1.4 execution of dynamically located stubs,
    and real Havok kernel labeling (>2,000 functions including hcl*/hknp*/hkcd*/hka*)."""
import importlib.util
import os
from pathlib import Path
import struct
import sys
import types
import unittest

DM_DIR = Path(__file__).resolve().parents[2]
TOOLS_DIR = DM_DIR / 'tools'
if not (TOOLS_DIR / 'nso_asm.py').exists():
    for anc in Path(__file__).resolve().parents:
        alt_tools = anc / 'nx18-x3-preview/dm/tools'
        if (alt_tools / 'nso_asm.py').exists():
            TOOLS_DIR = alt_tools
            break
sys.path.insert(0, str(TOOLS_DIR))
import nso  # noqa: E402
from nso_asm import ADRP, B, BL  # noqa: E402
import phive_crowd  # noqa: E402

try:
    import unicorn as uc  # pyright: ignore[reportMissingImports]
    from unicorn import arm64_const as arm  # pyright: ignore[reportMissingImports]
except ImportError:
    uc = None
    arm = None

_spec = importlib.util.spec_from_file_location('oot_patches_w13', DM_DIR / 'games/0400486024DEC000/patches.py')
assert _spec is not None and _spec.loader is not None
oot_patch = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(oot_patch)

# Small ARM64 instruction encoders for synthetic test images.
NOP = 0xD503201F
RET = 0xD65F03C0


def _add64(rd: int, rn: int, imm12: int) -> int:
    return 0x91000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def _ldrb(rt: int, rn: int, imm12: int) -> int:
    return 0x39400000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rt


def _ldrh(rt: int, rn: int, off: int) -> int:
    assert off % 2 == 0
    return 0x79400000 | (((off // 2) & 0xFFF) << 10) | (rn << 5) | rt


def _ldr32(rt: int, rn: int, off: int) -> int:
    assert off % 4 == 0
    return 0xB9400000 | (((off // 4) & 0xFFF) << 10) | (rn << 5) | rt


def _ldr64(rt: int, rn: int, off: int) -> int:
    assert off % 8 == 0
    return 0xF9400000 | (((off // 8) & 0xFFF) << 10) | (rn << 5) | rt


def _stp64(rt: int, rt2: int, rn: int, off: int) -> int:
    assert off % 8 == 0
    return 0xA9000000 | (((off // 8) & 0x7F) << 15) | (rt2 << 10) | (rn << 5) | rt


def _mov64(rd: int, rm: int) -> int:
    return 0xAA0003E0 | (rm << 16) | rd


def _mov32(rd: int, rm: int) -> int:
    return 0x2A0003E0 | (rm << 16) | rd


def _movz32(rd: int, imm16: int) -> int:
    return 0x52800000 | ((imm16 & 0xFFFF) << 5) | rd


def _cmp32(rn: int, imm12: int) -> int:
    return 0x7100001F | ((imm12 & 0xFFF) << 10) | (rn << 5)


def _cmp64(rn: int, imm12: int) -> int:
    return 0xF100001F | ((imm12 & 0xFFF) << 10) | (rn << 5)


def _cmp64_reg(rn: int, rm: int) -> int:
    return 0xEB00001F | (rm << 16) | (rn << 5)


def _bcond(cond: int, pc: int, tgt: int) -> int:
    d = (tgt - pc) // 4
    return 0x54000000 | ((d & 0x7FFFF) << 5) | cond


def _cbz32(rt: int, pc: int, tgt: int) -> int:
    d = (tgt - pc) // 4
    return 0x34000000 | ((d & 0x7FFFF) << 5) | rt


def _cbnz64(rt: int, pc: int, tgt: int) -> int:
    d = (tgt - pc) // 4
    return 0xB5000000 | ((d & 0x7FFFF) << 5) | rt


def _tbz(rt: int, bit: int, pc: int, tgt: int, nz: bool = False) -> int:
    d = (tgt - pc) // 4
    b5 = (bit >> 5) & 1
    b40 = bit & 0x1F
    op = 0x37000000 if nz else 0x36000000
    return op | (b5 << 31) | (b40 << 19) | ((d & 0x3FFF) << 5) | rt


def _udiv32(rd: int, rn: int, rm: int) -> int:
    return 0x1AC00800 | (rm << 16) | (rn << 5) | rd


def _msub32(rd: int, rn: int, rm: int, ra: int) -> int:
    return 0x1B008000 | (rm << 16) | (ra << 10) | (rn << 5) | rd


def _umaddl(rd: int, rn: int, rm: int, ra: int) -> int:
    return 0x9BA00000 | (rm << 16) | (ra << 10) | (rn << 5) | rd


def _csel64(rd: int, rn: int, rm: int, cond: int) -> int:
    return 0x9A800000 | (rm << 16) | (cond << 12) | (rn << 5) | rd


def _blr(rn: int) -> int:
    return 0xD63F0000 | (rn << 5)


def _put_words(buf: bytearray, off: int, words: list[int]) -> None:
    for i, w in enumerate(words):
        struct.pack_into('<I', buf, off + 4 * i, w)


def build_synthetic_owl_image(
    *,
    calc_off: int = 0x50,
    calc_flag_off: int = 0xC1,
    cloth_prio_off: int = 0x5C,
    hide_off: int = 0x94,
    sf_off: int = 0xC0,
    area_off: int = 0xBC,
    vs_off: int = 0xBD,
    flags16_off: int = 0xCC,
    cnt_off: int = 0x188,
    stride: int = 0x2A0,
    include_hide_str: bool = True,
    duplicate_calc_str: bool = False,
    corrupt_getter_off: bool = False,
    omit_child_cloth: bool = False,
    omit_shadow_path2: bool = False,
    duplicate_calcskip_consumer: bool = False,
) -> tuple[bytearray, int, int, int, dict[str, int]]:
    """Construct a minimal synthetic ARM64 memory image exercising every structural link of
    phive_crowd.find_crowd_sites() with non-OOT offsets and registers."""
    text_end = 0x14000
    ro_off = 0x14000
    data_off = 0x16000
    img = bytearray(0x18000)

    # .rodata strings
    s_calc = ro_off + 0x100
    img[s_calc:s_calc + len(phive_crowd.STR_CALC_INTERVAL)] = phive_crowd.STR_CALC_INTERVAL
    if duplicate_calc_str:
        s_calc2 = ro_off + 0x140
        img[s_calc2:s_calc2 + len(phive_crowd.STR_CALC_INTERVAL)] = phive_crowd.STR_CALC_INTERVAL

    s_cloth = ro_off + 0x200
    img[s_cloth:s_cloth + len(phive_crowd.STR_CLOTH_PRIORITY)] = phive_crowd.STR_CLOTH_PRIORITY

    s_hide = ro_off + 0x300
    if include_hide_str:
        img[s_hide:s_hide + len(phive_crowd.STR_HIDE_SHADOW)] = phive_crowd.STR_HIDE_SHADOW

    # Helper getter at 0x1000: ldrb w8, [x0, #calc_flag_off]; tbz w8, #0, +16; add x0, x0, #calc_off; ret
    getter_pc = 0x1000
    g_field = calc_off + 4 if corrupt_getter_off else calc_off
    _put_words(img, getter_pc, [
        _ldrb(8, 0, calc_flag_off),
        _tbz(8, 0, getter_pc + 4, getter_pc + 16, nz=False),
        _add64(0, 0, g_field),
        RET,
    ])

    # Reflection function 1 (direct field offset registration) at 0x2000
    r1 = 0x2000
    _put_words(img, r1, [
        _add64(8, 20, calc_off),
        _stp64(9, 8, 29, -16),
        ADRP(9, r1 + 8, s_calc),
        _add64(9, 9, s_calc & 0xFFF),
        _add64(8, 20, cloth_prio_off),
        _stp64(9, 8, 29, -16),
        ADRP(9, r1 + 24, s_cloth),
        _add64(9, 9, s_cloth & 0xFFF),
        _add64(8, 20, hide_off),
        _stp64(9, 8, 29, -16),
        ADRP(9, r1 + 40, s_hide),
        _add64(9, 9, s_hide & 0xFFF),
        RET,
    ])

    # Reflection function 2 (getter registration) at 0x2200
    r2 = 0x2200
    _put_words(img, r2, [
        _mov64(0, 20),
        BL(r2 + 4, getter_pc),
        ADRP(8, r2 + 8, s_calc),
        _add64(8, 8, s_calc & 0xFFF),
        RET,
    ])

    # LODMgr::calc at 0x4000 (contains calcskip site + cloth_main site within +-0x4000 window)
    lod_fn = 0x4000
    zero_zone_pc = lod_fn + 0x28
    calcskip_site = lod_fn + 0x38
    _put_words(img, lod_fn, [
        _ldr64(8, 24, sf_off),                                 # +0x00: lod_reg = x24
        _cmp64(8, 0x80),                                       # +0x04
        _bcond(1, lod_fn + 0x08, lod_fn + 0x80),               # +0x08: b.ne
        _ldrb(9, 24, area_off),                                # +0x0c
        _cbz32(9, lod_fn + 0x10, zero_zone_pc),                # +0x10
        _ldrb(10, 24, vs_off),                                 # +0x14
        _cbz32(10, lod_fn + 0x18, zero_zone_pc),               # +0x18
        NOP,                                                   # +0x1c
        NOP,                                                   # +0x20
        NOP,                                                   # +0x24
        _mov32(22, 31),                                        # +0x28: zero_zone_pc -> zone_reg = w22
        NOP,                                                   # +0x2c
        NOP,                                                   # +0x30
        BL(lod_fn + 0x34, getter_pc),                          # +0x34
        _ldr32(11, 0, 0),                                      # +0x38: calcskip_site (dst = w11)
        _cmp32(11, 2),                                         # +0x3c
        _bcond(0xB, lod_fn + 0x40, lod_fn + 0x80),             # +0x40: b.lt
        _udiv32(12, 9, 11),                                    # +0x44
        _msub32(11, 12, 11, 9),                                # +0x48
    ])

    if duplicate_calcskip_consumer:
        dup_fn = 0x5000
        dup_zz = dup_fn + 0x28
        _put_words(img, dup_fn, [
            _ldr64(8, 24, sf_off),
            _cmp64(8, 0x80),
            _bcond(1, dup_fn + 0x08, dup_fn + 0x80),
            _ldrb(9, 24, area_off),
            _cbz32(9, dup_fn + 0x10, dup_zz),
            _ldrb(10, 24, vs_off),
            _cbz32(10, dup_fn + 0x18, dup_zz),
            NOP, NOP, NOP,
            _mov32(22, 31),
            NOP, NOP,
            BL(dup_fn + 0x34, getter_pc),
            _ldr32(11, 0, 0),
            _cmp32(11, 2),
            _bcond(0xB, dup_fn + 0x40, dup_fn + 0x80),
            _udiv32(12, 9, 11),
            _msub32(11, 12, 11, 9),
        ])

    # Cloth main site inside LODMgr::calc window at 0x4400 (lod_reg = x24)
    cm = 0x4400
    cm_site = cm + 0x18
    cm_not_near = cm + 0x40
    _put_words(img, cm, [
        _ldrh(8, 24, flags16_off),                             # +0x00
        _tbz(8, 4, cm + 0x04, cm + 0x50, nz=True),             # +0x04
        _movz32(10, stride),                                   # +0x08
        _cmp64(9, 3),                                          # +0x0c
        _umaddl(10, 9, 10, 26),                                # +0x10
        _csel64(9, 10, 26, 3),                                 # +0x14 (lo)
        _ldr32(12, 9, cnt_off),                                # +0x18: cloth_main site (dst = w12)
        _cmp32(12, 1),                                         # +0x1c
        _bcond(0xB, cm + 0x20, cm_not_near),                   # +0x20: b.lt
        _ldr64(13, 9, cnt_off - 0x38),                         # +0x24
        _cmp64_reg(13, 24),                                    # +0x28: lod_reg = x24
    ])
    _put_words(img, cm_not_near, [
        _ldr64(9, 24, sf_off),
        _tbz(9, 38, cm_not_near + 4, cm_not_near + 16, nz=False),
    ])

    # Cloth child site outside LODMgr::calc window at 0xC000 (lod_reg = x21)
    cc = 0xC000
    cc_site = cc + 0x18
    cc_not_near = cc + 0x40
    if not omit_child_cloth:
        _put_words(img, cc, [
            _ldrh(8, 21, flags16_off),
            _tbz(8, 4, cc + 0x04, cc + 0x50, nz=True),
            _movz32(11, stride),
            _cmp64(9, 3),
            _umaddl(11, 9, 11, 10),
            _csel64(9, 11, 10, 3),
            _ldr32(12, 9, cnt_off),
            _cmp32(12, 1),
            _bcond(0xB, cc + 0x20, cc_not_near),
            _ldr64(13, 9, cnt_off - 0x38),
            _cmp64_reg(13, 21),
        ])
        _put_words(img, cc_not_near, [
            _ldr64(9, 21, sf_off),
            _tbz(9, 38, cc_not_near + 4, cc_not_near + 16, nz=False),
        ])

    # Shadow update function at 0x8000 (both shadow_hide + both shadow_far inside local window)
    protect_fn = 0x7000
    _put_words(img, protect_fn, [RET])

    fade1 = 0x8200
    far1_site = fade1 + 0x20
    _put_words(img, fade1, [
        _cmp32(8, 8),                                          # +0x00
        _bcond(0, fade1 + 0x04, fade1 + 0x60),                 # +0x04: b.eq
        _mov64(0, 21),                                         # +0x08: lod_reg = x21
        BL(fade1 + 0x0c, protect_fn),                          # +0x0c
        _tbz(0, 0, fade1 + 0x10, fade1 + 0x60, nz=True),       # +0x10
        NOP,                                                   # +0x14
        _ldrh(8, 21, flags16_off),                             # +0x18
        _tbz(8, 4, fade1 + 0x1c, fade1 + 0x60, nz=False),      # +0x1c
        _ldrb(14, 21, vs_off),                                 # +0x20: shadow_far_1 site (dst = w14)
        _cmp32(14, 1),                                         # +0x24
        _bcond(1, fade1 + 0x28, fade1 + 0x60),                 # +0x28: b.ne
    ])

    fade2 = 0x8400
    far2_site = fade2 + 0x20
    _put_words(img, fade2, [
        _cmp32(8, 8),
        _bcond(0, fade2 + 0x04, fade2 + 0x60),
        _mov64(0, 21),
        BL(fade2 + 0x0c, protect_fn),
        _tbz(0, 0, fade2 + 0x10, fade2 + 0x60, nz=True),
        NOP,
        _ldrh(8, 21, flags16_off),
        _tbz(8, 4, fade2 + 0x1c, fade2 + 0x60, nz=False),
        _ldrb(14, 21, vs_off),
        _cmp32(14, 1),
        _bcond(1, fade2 + 0x28, fade2 + 0x60),
    ])

    hide1 = 0x8800
    hide1_site = hide1 + 0x08
    _put_words(img, hide1, [
        _blr(8),
        _cbnz64(0, hide1 + 0x04, hide1 - 0x20),
        _ldrb(15, 20, hide_off),                               # hide1_site (dst = w15, param = x20)
        _cmp32(15, 1),
        _bcond(1, hide1 + 0x10, hide1 + 0x40),
        B(hide1 + 0x14, fade1),
    ])

    hide2 = 0x8900
    hide2_site = hide2 + 0x08
    if not omit_shadow_path2:
        _put_words(img, hide2, [
            _blr(8),
            _cbnz64(0, hide2 + 0x04, hide2 - 0x20),
            _ldrb(15, 20, hide_off),                           # hide2_site
            _mov64(27, 25),                                    # intervening reg move like OOT path 2
            _cmp32(15, 1),
            _bcond(1, hide2 + 0x14, hide2 + 0x40),
            B(hide2 + 0x18, fade2),
        ])

    expected = {
        'calcskip': calcskip_site,
        'cloth_main': cm_site,
        'cloth_child': cc_site,
        'shadow_hide_0': hide1_site,
        'shadow_hide_1': hide2_site,
        'shadow_far_0': far1_site,
        'shadow_far_1': far2_site,
    }
    return img, text_end, ro_off, data_off, expected


def find_oot_main() -> Path | None:
    env_p = os.environ.get('OOT_MAIN')
    if env_p and Path(env_p).is_file():
        return Path(env_p)
    for anc in Path(__file__).resolve().parents:
        for rel in ('work/oot-nup/exefs/main', 'oot-nup/exefs/main'):
            cand = anc / rel
            if cand.is_file():
                return cand
    return None


class SyntheticCrowdMatcher(unittest.TestCase):
    def test_recovers_all_seven_sites_with_shifted_offsets_and_regs(self):
        img, te, ro_off, data_off, exp = build_synthetic_owl_image()
        res, why = phive_crowd.find_crowd_sites(bytes(img), te, ro_off, data_off)
        self.assertIsNotNone(res, f'expected match, got: {why}')
        assert res is not None
        self.assertEqual(res['calcskip']['site'], exp['calcskip'])
        self.assertEqual(res['calcskip']['regs'], {'dst': 11, 'ptr': 0, 'zone': 22, 'lod': 24})
        self.assertEqual(res['cloth_main']['site'], exp['cloth_main'])
        self.assertEqual(res['cloth_main']['regs'], {'dst': 12, 'bucket': 9, 'lod': 24})
        self.assertEqual(res['cloth_child']['site'], exp['cloth_child'])
        self.assertEqual(res['cloth_child']['regs'], {'dst': 12, 'bucket': 9, 'lod': 21})
        self.assertEqual([h['site'] for h in res['shadow_hide']], [exp['shadow_hide_0'], exp['shadow_hide_1']])
        self.assertEqual([f['site'] for f in res['shadow_far']], [exp['shadow_far_0'], exp['shadow_far_1']])
        self.assertEqual(res['offsets']['calc_interval_force'], 0x50)
        self.assertEqual(res['offsets']['calc_interval_flag'], 0xC1)
        self.assertEqual(res['offsets']['cloth_skip_priority'], 0x5C)
        self.assertEqual(res['offsets']['hide_shadow_on_calcskip'], 0x94)
        self.assertEqual(res['offsets']['lod_state_flags'], 0xC0)
        self.assertEqual(res['offsets']['lod_area'], 0xBC)
        self.assertEqual(res['offsets']['lod_view_state'], 0xBD)
        self.assertEqual(res['offsets']['lod_flags16'], 0xCC)
        self.assertEqual(res['offsets']['cloth_bucket_count'], 0x188)
        self.assertEqual(res['offsets']['cloth_bucket_stride'], 0x2A0)

    def test_empty_binary_returns_none_without_red(self):
        res, why = phive_crowd.find_crowd_sites(bytes(0x4000), 0x2000, 0x2000, 0x3000)
        self.assertIsNone(res)
        self.assertEqual(why, 'no Phive/Owl crowd reflection strings')

    def test_partial_sibling_fails_closed(self):
        img, te, ro_off, data_off, _ = build_synthetic_owl_image(include_hide_str=False)
        res, why = phive_crowd.find_crowd_sites(bytes(img), te, ro_off, data_off)
        self.assertIsNone(res)
        self.assertIn('partial Phive/Owl reflection', why)
        self.assertIn('IsHideShadowOnCalcSkip', why)

    def test_duplicate_string_fails_closed_red(self):
        img, te, ro_off, data_off, _ = build_synthetic_owl_image(duplicate_calc_str=True)
        res, why = phive_crowd.find_crowd_sites(bytes(img), te, ro_off, data_off)
        self.assertIsNone(res)
        self.assertTrue(why.startswith('[RED]'), why)

    def test_corrupted_getter_offset_fails_closed_red(self):
        img, te, ro_off, data_off, _ = build_synthetic_owl_image(corrupt_getter_off=True)
        res, why = phive_crowd.find_crowd_sites(bytes(img), te, ro_off, data_off)
        self.assertIsNone(res)
        self.assertTrue(why.startswith('[RED]'), why)
        self.assertIn('disagrees', why)

    def test_missing_cloth_child_fails_closed_red(self):
        img, te, ro_off, data_off, _ = build_synthetic_owl_image(omit_child_cloth=True)
        res, why = phive_crowd.find_crowd_sites(bytes(img), te, ro_off, data_off)
        self.assertIsNone(res)
        self.assertTrue(why.startswith('[RED]'), why)
        self.assertIn('ClothSkipNearest', why)

    def test_missing_shadow_path2_fails_closed_red(self):
        img, te, ro_off, data_off, _ = build_synthetic_owl_image(omit_shadow_path2=True)
        res, why = phive_crowd.find_crowd_sites(bytes(img), te, ro_off, data_off)
        self.assertIsNone(res)
        self.assertTrue(why.startswith('[RED]'), why)
        self.assertIn('IsHideShadowOnCalcSkip', why)

    def test_ambiguous_calcskip_consumer_fails_closed_red(self):
        img, te, ro_off, data_off, _ = build_synthetic_owl_image(duplicate_calcskip_consumer=True)
        res, why = phive_crowd.find_crowd_sites(bytes(img), te, ro_off, data_off)
        self.assertIsNone(res)
        self.assertTrue(why.startswith('[RED]'), why)
        self.assertIn('consumer sites', why)


class SyntheticHavokKernelNames(unittest.TestCase):
    def test_maps_pretty_class_rtti_vtable_and_meta_ptrs(self):
        text_end = 0x4000
        ro_off = 0x4000
        data_off = 0x5000
        img = bytearray(0x6000)

        s_pretty = ro_off + 0x10
        b_pretty = b'void hclWorld::stepSingleThreaded(float)\0'
        img[s_pretty:s_pretty + len(b_pretty)] = b_pretty

        s_cls = ro_off + 0x80
        b_cls = b'hclObjectSpaceDeformerEightBlendEntryBlock\0'
        img[s_cls:s_cls + len(b_cls)] = b_cls

        s_rtti = ro_off + 0x100
        b_rtti = b'26hclTransitionConstraintSet\0'
        img[s_rtti:s_rtti + len(b_rtti)] = b_rtti

        s_meta = ro_off + 0x160
        b_meta = b'hclSimulateOperator\0'
        img[s_meta:s_meta + len(b_meta)] = b_meta

        # Function 0x100: adrp+add -> __PRETTY_FUNCTION__
        _put_words(img, 0x100, [ADRP(0, 0x100, s_pretty), _add64(0, 0, s_pretty & 0xFFF), RET])
        # Function 0x200: adrp+add -> class name
        _put_words(img, 0x200, [ADRP(1, 0x200, s_cls), _add64(1, 1, s_cls & 0xFFF), RET])
        # Virtual methods at 0x300, 0x320; metadata callback at 0x400
        _put_words(img, 0x300, [RET])
        _put_words(img, 0x320, [RET])
        _put_words(img, 0x400, [RET])

        # Itanium RTTI typeinfo at data_off + 0x100: [vptr=0, name=s_rtti]
        ti = data_off + 0x100
        struct.pack_into('<QQ', img, ti, 0, s_rtti)
        # Vtable at data_off + 0x200: [ott=0, &ti, 0x300, 0x320]
        vt = data_off + 0x200
        struct.pack_into('<QQQQ', img, vt, 0, ti, 0x300, 0x320)

        # Havok metadata struct at data_off + 0x300: [s_meta, 0, 0x400]
        meta = data_off + 0x300
        struct.pack_into('<QQQ', img, meta, s_meta, 0, 0x400)

        names = phive_crowd.havok_kernel_names(bytes(img), text_end, ro_off, data_off)
        self.assertEqual(names.get(0x104), 'void hclWorld::stepSingleThreaded(float)')
        self.assertEqual(names.get(0x204), 'hclObjectSpaceDeformerEightBlendEntryBlock')
        self.assertEqual(names.get(0x300), '26hclTransitionConstraintSet::vslot_0')
        self.assertEqual(names.get(0x320), '26hclTransitionConstraintSet::vslot_1')
        self.assertEqual(names.get(0x400), 'hclSimulateOperator+meta(+0x10)')

    def test_empty_non_havok_image_returns_empty_dict(self):
        self.assertEqual(phive_crowd.havok_kernel_names(bytes(0x4000), 0x2000, 0x2000, 0x3000), {})


class RealOOTVerification(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.oot_path = find_oot_main()
        if cls.oot_path is None:
            raise unittest.SkipTest('OOT v131072 main NSO not present (set OOT_MAIN to run)')
        m = nso.read(str(cls.oot_path))
        cls.img = bytes(m.image)
        cls.text_end = m.text_end
        cls.ro_off = m.segments[1][0]
        cls.data_off = m.segments[2][0]

    def test_recovers_all_seven_exact_oot_sites_and_matches_patches_bit_exact(self):
        res, why = oot_patch.find_crowd_throttlers(self.img, self.text_end, self.ro_off, self.data_off)
        self.assertIsNotNone(res, f'OOT v131072 structural match failed: {why}')
        assert res is not None
        self.assertEqual(
            res['all_sites'],
            (0x3B565F8, 0x3B56A34, 0x369D74, 0xB0FA0, 0xB1218, 0xAF51C, 0xAFA78),
        )
        self.assertEqual(res['offsets'], {
            'calc_interval_force': 0x48,
            'calc_interval_flag': 0xBB,
            'cloth_skip_priority': 0x54,
            'hide_shadow_on_calcskip': 0x8F,
            'lod_state_flags': 0xB8,
            'lod_area': 0xB4,
            'lod_view_state': 0xB5,
            'lod_flags16': 0xC4,
            'cloth_bucket_count': 0x178,
            'cloth_bucket_stride': 0x280,
        })

        # Compare emitted stubs from ctx.found (0 hardcoded offsets) vs stock v131072 constants: must be word-for-word identical!
        area, state = 0x3C40000, 0x3D00000

        def run_builder(found_arg):
            words: list[int] = []
            puts: dict[int, tuple[list[int], str]] = {}
            sites: dict[int, str] = {}
            envs: list[tuple] = []
            ctx = types.SimpleNamespace(
                here=lambda: area + 4 * len(words),
                emit=words.append,
                site=sites.__setitem__,
                put=lambda off, ws, w: puts.__setitem__(off, (ws, w)),
                state=state,
                env=lambda *a: envs.append(a),
                found=found_arg,
            )
            oot_patch.crowd_throttlers(ctx)
            return words, puts, sites, envs

        w_dyn, p_dyn, s_dyn, e_dyn = run_builder(res)
        w_stk, p_stk, s_stk, e_stk = run_builder(None)
        self.assertEqual(w_dyn, w_stk, 'dynamic phive_crowd stub words differ from stock v131072 stubs')
        self.assertEqual(p_dyn, p_stk, 'dynamic phive_crowd branch patches differ from stock v131072 stubs')
        self.assertEqual(e_dyn, e_stk)
        for site, orig_hex in s_dyn.items():
            self.assertEqual(orig_hex, s_stk[site])
            self.assertEqual(self.img[site:site + 4].hex(), orig_hex)

        # Execute all 7 dynamically generated stubs on Unicorn 2.1.4 to confirm bit-exact runtime behavior.
        if uc is None or arm is None:
            self.skipTest('unicorn not installed')
        uc_mod, arm_mod = uc, arm
        assert uc_mod is not None and arm_mod is not None
        x_regs = tuple(getattr(arm_mod, f'UC_ARM64_REG_X{i}') for i in range(29)) + (arm_mod.UC_ARM64_REG_FP, arm_mod.UC_ARM64_REG_LR)
        q_regs = tuple(getattr(arm_mod, f'UC_ARM64_REG_Q{i}') for i in range(32))
        base, obj_a, obj_b, stack = 0x10000000, 0x40000000, 0x40010000, 0x40100000

        def emu(site: int, crowd_val: int, regs: dict[int, int], mem_a: bytes = b'', mem_b: bytes = b''):
            u = uc_mod.Uc(uc_mod.UC_ARCH_ARM64, uc_mod.UC_MODE_ARM)
            mapped = set()
            for addr, sz in (
                (base + (site & ~0xFFF), 0x2000),
                (base + area, 0x10000),
                (base + state, 0x1000),
                (obj_a, 0x2000),
                (obj_b, 0x2000),
                (stack, 0x10000),
            ):
                if addr not in mapped:
                    u.mem_map(addr, sz)
                    mapped.add(addr)
            u.mem_write(base + area, struct.pack(f'<{len(w_dyn)}I', *w_dyn))
            u.mem_write(base + site, struct.pack('<I', p_dyn[site][0][0]))
            u.mem_write(base + state + oot_patch.crowd_state, struct.pack('<I', crowd_val))
            u.mem_write(obj_a, mem_a or bytes(0x2000))
            u.mem_write(obj_b, mem_b or bytes(0x2000))
            x_init = [regs.get(r, 0x2222000000000000 | (0x101 * (r + 1))) for r in range(31)]
            for r, val in enumerate(x_init):
                u.reg_write(x_regs[r], val)
            q_init = [((0xC300000000000000 + i) << 64) | (0x3C00000000000000 + i) for i in range(32)]
            for i, val in enumerate(q_init):
                u.reg_write(q_regs[i], val)
            u.reg_write(arm_mod.UC_ARM64_REG_SP, stack + 0x8000)
            u.reg_write(arm_mod.UC_ARM64_REG_NZCV, 0x60000000)
            u.emu_start(base + site, base + site + 4, count=64)
            self.assertEqual(u.reg_read(arm_mod.UC_ARM64_REG_PC), base + site + 4)
            self.assertEqual(u.reg_read(arm_mod.UC_ARM64_REG_SP), stack + 0x8000)
            x_out = [u.reg_read(x_regs[r]) for r in range(31)]
            for i in range(32):
                self.assertEqual(u.reg_read(q_regs[i]), q_init[i])
            return x_out, u.reg_read(arm_mod.UC_ARM64_REG_NZCV), x_init

        # 1. CalcSkip interval
        mem = bytearray(0x2000)
        struct.pack_into('<I', mem, 0, 1)
        x_off, nzcv_off, _ = emu(res['calcskip']['site'], 0, {0: obj_a, 21: 3}, bytes(mem))
        self.assertEqual(x_off[8], 1)
        self.assertEqual(nzcv_off, 0x60000000)
        x_30, _, _ = emu(res['calcskip']['site'], 1, {0: obj_a, 21: 3}, bytes(mem))
        self.assertEqual(x_30[8], 2)
        x_20, _, _ = emu(res['calcskip']['site'], 9, {0: obj_a, 21: 3}, bytes(mem))
        self.assertEqual(x_20[8], 3)
        x_near, _, _ = emu(res['calcskip']['site'], 9, {0: obj_a, 21: 1}, bytes(mem))
        self.assertEqual(x_near[8], 1)

        # 2. ClothSkipNearest (both lists + Link bit-38 protection)
        for cl in (res['cloth_main'], res['cloth_child']):
            mb, ml = bytearray(0x2000), bytearray(0x2000)
            struct.pack_into('<I', mb, cl['bucket_count_off'], 6)
            struct.pack_into('<Q', ml, cl['lod_state_flags_off'], 0x80)
            x_cap, _, _ = emu(cl['site'], 2, {9: obj_a, cl['regs']['lod']: obj_b}, bytes(mb), bytes(ml))
            self.assertEqual(x_cap[cl['regs']['dst']], 1)
            struct.pack_into('<Q', ml, cl['lod_state_flags_off'], 0x80 | (1 << 38))
            x_lnk, _, _ = emu(cl['site'], 2, {9: obj_a, cl['regs']['lod']: obj_b}, bytes(mb), bytes(ml))
            self.assertEqual(x_lnk[cl['regs']['dst']], 6)

        # 3. Shadow hide + distant shadow far
        for sh in res['shadow_hide']:
            x_h, nz, _ = emu(sh['site'], 4, {20: obj_a}, bytes(0x2000))
            self.assertEqual(x_h[8], 1)
            self.assertEqual(nz, 0x60000000)
        for sf in res['shadow_far']:
            ml = bytearray(0x2000)
            ml[sf['area_off']] = 2
            ml[sf['view_state_off']] = 2
            x_f, _, _ = emu(sf['site'], 16, {21: obj_a}, bytes(ml))
            self.assertEqual(x_f[8], 1)
            ml[sf['area_off']] = 5
            x_n, _, _ = emu(sf['site'], 16, {21: obj_a}, bytes(ml))
            self.assertEqual(x_n[8], 2)

    def test_havok_kernel_names_on_real_oot(self):
        names = phive_crowd.havok_kernel_names(self.img, self.text_end, self.ro_off, self.data_off)
        self.assertGreater(len(names), 2000)
        vals = list(names.values())
        self.assertTrue(any('hclWorld::stepSingleThreaded' in v for v in vals))
        self.assertTrue(any('hclBoneSpaceMeshMeshDeform' in v for v in vals))
        self.assertTrue(any('hclTransitionConstraintSet' in v for v in vals))
        self.assertTrue(any('hknpWorld::' in v for v in vals))
        self.assertTrue(any('hkcd' in v for v in vals))
        self.assertTrue(any('hkai' in v or 'hka' in v for v in vals))


if __name__ == '__main__':
    unittest.main()
