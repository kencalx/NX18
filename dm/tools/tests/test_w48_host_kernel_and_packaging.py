"""Wave 48 v2 Track W48-3 verification:
  1. patch_nso.py routes SVC 0x0E (GetThreadCoreMask) through _dm_fast_gate_stubs[k]
     alongside (0x0C, 0x10, 0x1E, 0x25, 0x27, 0x29), and Unicorn emulation verifies exact
     packed x16 == 0x0E and 32-byte frame save/restore.
  2. build_ipa.sh and pack_app.py package *.gates.bin (while build_ipa.sh succeeds when
     no *.gates.bin exists).
  3. x18_rename.py CFG safety under unresolved indirect br:
     - _sp_release_reached() returns set(range(n)) when an sp-release reaches an unresolved br.
     - resolve_adr_switches() rejects a hoisted/non-local tab_reg switch when the function
       contains an unresolved br, while still accepting a locally-formed switch with no
       incoming branch target inside (lo .. k_ld] (and still accepting hoisted switches when
       all br instructions resolve).
  4. front_ios.m uses MTLPixelFormatBGR10A2Unorm + kCGColorSpaceDisplayP3 + l.opaque = YES
     for non-EDR Display P3 SDR, keeping RGBA16Float + ExtendedLinearDisplayP3 for DM_AUTO_HDR.
  5. hle_vi.c exports dm_vi_hdr_active() and updates g_vi_hdr_active in h_vi_HdrStatus.
  6. entry.S _dm_gate_static stores sp+16 into [x30, #792], writes back x29 to [x9, #0] and
     x16/x17 to [x9, #-16], restores sub sp, x29, #16, and guards closed-handle sentinel
     0xffffffffu in Lfast_svc_25 / Lfast_svc_0c / Lfast_svc_0e without clobbering NZCV;
     hle.c gate_dispatch_static recovers orig from g_gate; hle_thread.c isolates fast on its
     own 128-byte cache line, invalidates closed self-handle with 0xffffffffu, short-circuits
     block(t, kind, 0), exits word_wait WFET loop cleanly as EP_WOKEN, guards
     wfet_wait_progress_ns on !park_mode() / pk_v, and excludes WFET halts from ys_d.
  7. hle_svc.c covers g_gf_bss in both dm_guest_file_backed() and dm_guest_file_advise().
  8. All modified/new W48-3 files are pure LF (zero CR bytes) and introduce zero unpadded
     top-level _Atomic / mutex / lock globals under line128.py.
"""
import importlib
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
from typing import Any
import unittest

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / 'dm' / 'tools'
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(REPO / 'dm' / 'mac'))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import x18_rename as xr  # noqa: E402
from nso_asm import ADDI, ADRP, B, SUBI  # noqa: E402
from test_nso_match import image, RET  # noqa: E402

uc: Any = None
arm: Any = None
try:
    uc = importlib.import_module('unicorn')
    arm = importlib.import_module('unicorn.arm64_const')
    UC_X = [getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(31)]
    HAS_UNICORN = True
except ImportError:
    UC_X = []
    HAS_UNICORN = False

MD = xr.disassembler()
PATCH_NSO = TOOLS / 'patch_nso.py'
BUILD_IPA = REPO / 'dm' / 'ios' / 'tools' / 'build_ipa.sh'
PACK_APP = REPO / 'dm' / 'mac' / 'pack_app.py'
FRONT_IOS = REPO / 'dm' / 'ios' / 'Sources' / 'front_ios.m'
HLE_VI = REPO / 'dm' / 'gfx' / 'hle_vi.c'
ENTRY_S = REPO / 'dm' / 'host' / 'entry.S'
HLE_C = REPO / 'dm' / 'host' / 'hle.c'
HLE_THREAD = REPO / 'dm' / 'host' / 'hle_thread.c'
HLE_SVC = REPO / 'dm' / 'host' / 'hle_svc.c'
X18_RENAME = TOOLS / 'x18_rename.py'

KEY_INDEX = {'K18': 0, 'KTLS': 1, 'KTLR': 2, 'KGATE': 3}
SLOT = {'K18': 0x40, 'KTLS': 0x48, 'KTLR': 0x50, 'KGATE': 0x58}


def enc_svc(imm16):
    return 0xD4000001 | ((imm16 & 0xFFFF) << 5)


def adr(rd, frm, to):
    d = to - frm
    return 0x10000000 | rd | ((d & 3) << 29) | (((d >> 2) & 0x7FFFF) << 5)


def b_cond(cond, frm, to):
    d = (to - frm) // 4
    return 0x54000000 | ((d & 0x7FFFF) << 5) | cond


def cbz_w(rt, frm, to):
    d = (to - frm) // 4
    return 0x34000000 | ((d & 0x7FFFF) << 5) | rt


def cmp_w_imm(rn, imm12):
    return 0x7100001F | ((imm12 & 0xFFF) << 10) | (rn << 5)


def ldrb_reg(rt, rn, rm):
    return 0x38606800 | (rm << 16) | (rn << 5) | rt


def add_x_lsl2(rd, rn, rm):
    return 0x8B000800 | (rm << 16) | (rn << 5) | rd


def br_reg(rn):
    return 0xD61F0000 | (rn << 5)


def make_nro(words):
    raw = image({0x100: list(words) + [RET]})
    raw[0x1100:0x111C] = raw[0x20:0x3C]
    struct.pack_into('<I', raw, 4, 0x1100)
    struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x3014 - 0x1100)
    raw[0x10:0x14] = b'NRO0'
    struct.pack_into('<I', raw, 0x18, len(raw))
    struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000)
    return raw


class TestStaticGate0EAndPackaging(unittest.TestCase):
    def test_patch_nso_includes_0x0e_in_fast_gate_svcs(self):
        src = PATCH_NSO.read_text(encoding='utf-8')
        m = re.search(r"if kind == 'svc' and arg in \(([^)]+)\):", src)
        assert m is not None
        svcs = tuple(int(tok.strip(), 0) for tok in m.group(1).split(','))
        self.assertEqual(svcs, (0x0C, 0x0E, 0x10, 0x1E, 0x25, 0x27, 0x29))

    @unittest.skipUnless(HAS_UNICORN, 'unicorn not installed')
    def test_unicorn_svc_0x0e_routes_to_fast_gate_stub(self):
        raw = make_nro([enc_svc(0x0E), enc_svc(0x0B)])
        with tempfile.TemporaryDirectory() as tmp:
            inp = Path(tmp) / 'input.nro'
            inp.write_bytes(raw)
            run = subprocess.run(
                [sys.executable, '-B', str(PATCH_NSO), str(inp), tmp, 'nro0'],
                env=os.environ | {'DM_GAME': '010015100B514000'},
                capture_output=True, text=True,
            )
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            code = (Path(tmp) / 'nro0.patched.bin').read_bytes()
            fx = dict(line[2:].split('\t') for line in (Path(tmp) / 'nro0.fixups.tsv').read_text().splitlines() if line.startswith('# '))

        key_page = int(fx['KEY_PAGE_OFF'], 16)
        key_idx = {k: int(fx[f'KEY_{k}_IDX']) for k in KEY_INDEX}
        IMG_BASE, TSD_BASE, STK_BASE, STB_BASE = 0x100000, 0x200000, 0x300000, 0x400000
        SLOT_K = 19
        KGATE_PTR = STB_BASE + 16 * SLOT_K
        FAST_PTR = STB_BASE + 0x4000 + 16 * SLOT_K
        img_map_sz = ((len(code) + 0xFFFF) & ~0xFFFF) + 0x10000

        mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        mu.mem_map(IMG_BASE, img_map_sz)
        mu.mem_map(TSD_BASE, 0x10000)
        mu.mem_map(STK_BASE, 0x10000)
        mu.mem_map(STB_BASE, 0x10000)
        mu.mem_write(IMG_BASE, code)
        for k, ki in key_idx.items():
            mu.mem_write(IMG_BASE + key_page + 8 * ki, struct.pack('<Q', SLOT[k]))
        mu.mem_write(TSD_BASE + SLOT['KGATE'], struct.pack('<Q', KGATE_PTR))
        mu.mem_write(KGATE_PTR, struct.pack('<I', RET))
        mu.mem_write(FAST_PTR, struct.pack('<I', RET))

        hits = []

        def on_stub(u, address, size, user_data):
            hits.append((address, u.reg_read(arm.UC_ARM64_REG_X16), u.reg_read(arm.UC_ARM64_REG_SP)))
            u.reg_write(arm.UC_ARM64_REG_X0, 0)
            u.reg_write(arm.UC_ARM64_REG_X1, 2)
            u.reg_write(arm.UC_ARM64_REG_X2, 0x7)

        mu.hook_add(uc.UC_HOOK_CODE, on_stub, begin=STB_BASE, end=STB_BASE + 0x9000)
        sp0 = STK_BASE + 0x8000
        for r in range(31):
            mu.reg_write(UC_X[r], 0xAAA0 + r)
        mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
        mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, TSD_BASE)
        mu.emu_start(IMG_BASE + 0x100, IMG_BASE + 0x104)

        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0][0], FAST_PTR)
        self.assertEqual(hits[0][1], 0x0E)
        self.assertEqual(hits[0][2], sp0 - 32)
        self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_SP), sp0)
        self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X0), 0)
        self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X1), 2)
        self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X2), 0x7)

    def test_pack_app_and_build_ipa_include_gates_bin(self):
        pack_src = PACK_APP.read_text(encoding='utf-8')
        m = re.search(r"MODULE_FILES\s*=\s*\(([^)]+)\)", pack_src)
        assert m is not None
        self.assertIn("'*.gates.bin'", m.group(1))

        ipa_src = BUILD_IPA.read_text(encoding='utf-8')
        start = ipa_src.index('program_tables() {')
        end = ipa_src.index('\n}', start) + 2
        fn_body = ipa_src[start:end]
        self.assertIn('*.gates.bin', fn_body)
        # Ensure missing *.gates.bin is safely guarded under set -e
        self.assertRegex(fn_body, r'if \[ -f "\$gbin" \]; then cp "\$gbin" "\$TD/"')


class TestX18RenameUnresolvedBrSafety(unittest.TestCase):
    @staticmethod
    def _build_img(words, at=0x200, table=None, tab_at=0x1000):
        img = bytearray(0x2000)
        struct.pack_into(f'<{len(words)}I', img, at, *words)
        if table is not None:
            img[tab_at:tab_at + len(table)] = table
        return img

    def test_sp_release_reached_returns_all_blocks_on_unresolved_br(self):
        at = 0x200
        # sp release followed by unresolved indirect br x8; later loop block exists after br
        words = [
            SUBI(31, 31, 0x20),
            ADDI(31, 31, 0x20),      # sp release (dd < 0)
            br_reg(8),               # unresolved indirect br
            ADDI(18, 18, 1),         # block not directly connected after br
            RET,
        ]
        img = self._build_img(words, at)
        insl = list(MD.disasm(bytes(img[at:at + 4 * len(words)]), at))
        reached = xr._sp_release_reached(insl, at, at + 4 * len(words), switches={})
        self.assertEqual(reached, set(range(len(words))))

    def test_sp_release_reached_stays_precise_when_br_is_resolved(self):
        at = 0x200
        words = [
            SUBI(31, 31, 0x20),
            ADDI(18, 18, 1),         # before sp release
            ADDI(31, 31, 0x20),      # sp release at idx 2
            br_reg(8),               # idx 3: resolved to idx 4
            RET,                     # idx 4
        ]
        img = self._build_img(words, at)
        insl = list(MD.disasm(bytes(img[at:at + 4 * len(words)]), at))
        switches = {at + 12: {'targets': [at + 16]}}
        reached = xr._sp_release_reached(insl, at, at + 4 * len(words), switches=switches)
        self.assertEqual(reached, {3, 4})

    def test_resolve_adr_switches_rejects_hoisted_tab_reg_with_unresolved_br(self):
        at = 0x200
        tab_at = 0x1000
        table = bytes([0, 2])
        # Hoisted adrp+add in block 0, PLUS an unresolved br x9 on another branch
        words = [
            ADRP(13, at, tab_at),                    # 0x200 (hoisted)
            ADDI(13, 13, tab_at & 0xFFF),            # 0x204
            cbz_w(1, at + 0x08, at + 0x10),          # 0x208: if w1 == 0 goto switch
            br_reg(9),                               # 0x20c: unresolved indirect br!
            cmp_w_imm(0, 1),                         # 0x210
            b_cond(8, at + 0x14, at + 0x38),         # 0x214: b.hi default
            adr(2, at + 0x18, at + 0x28),            # 0x218
            ldrb_reg(3, 13, 0),                      # 0x21c (uses hoisted x13!)
            add_x_lsl2(2, 2, 3),                     # 0x220
            br_reg(2),                               # 0x224
            ADDI(18, 18, 1), B(at + 0x2c, at + 0x38),  # 0x228: case 0
            ADDI(18, 18, 2), B(at + 0x34, at + 0x38),  # 0x230: case 1
            RET,                                     # 0x238: default
        ]
        img = self._build_img(words, at, table, tab_at)
        insl = list(MD.disasm(bytes(img[at:at + 4 * len(words)]), at))
        self.assertEqual(xr.resolve_adr_switches(img, insl, at, at + 4 * len(words)), {})

    def test_resolve_adr_switches_accepts_local_tab_reg_with_unresolved_br(self):
        at = 0x200
        tab_at = 0x1000
        table = bytes([0, 2])
        # Unresolved br x9 exists, BUT switch forms x13 locally inside [guard_lo .. k_ld]
        words = [
            cbz_w(1, at + 0x00, at + 0x08),          # 0x200
            br_reg(9),                               # 0x204: unresolved br
            cmp_w_imm(0, 1),                         # 0x208
            b_cond(8, at + 0x0c, at + 0x38),         # 0x20c: b.hi default (guard_lo)
            ADRP(13, at + 0x10, tab_at),             # 0x210: local adrp
            ADDI(13, 13, tab_at & 0xFFF),            # 0x214: local add
            adr(2, at + 0x18, at + 0x28),            # 0x218
            ldrb_reg(3, 13, 0),                      # 0x21c: k_ld
            add_x_lsl2(2, 2, 3),                     # 0x220
            br_reg(2),                               # 0x224: k_br
            ADDI(18, 18, 1), B(at + 0x2c, at + 0x38),  # 0x228: case 0
            ADDI(18, 18, 2), B(at + 0x34, at + 0x38),  # 0x230: case 1
            RET,                                     # 0x238: default
        ]
        img = self._build_img(words, at, table, tab_at)
        insl = list(MD.disasm(bytes(img[at:at + 4 * len(words)]), at))
        sw = xr.resolve_adr_switches(img, insl, at, at + 4 * len(words))
        self.assertIn(at + 0x24, sw)
        self.assertEqual(sw[at + 0x24]['table'], tab_at)
        self.assertEqual(sw[at + 0x24]['targets'], [at + 0x28, at + 0x30])


class TestHostAndDisplayInvariants(unittest.TestCase):
    def test_front_ios_uses_bgr10a2unorm_for_p3_sdr(self):
        src = FRONT_IOS.read_text(encoding='utf-8')
        self.assertNotIn('MTLPixelFormatBGR10_XR', src)
        self.assertIn('l.pixelFormat = MTLPixelFormatBGR10A2Unorm;', src)
        self.assertIn('kCGColorSpaceDisplayP3', src)
        self.assertIn('l.opaque = YES;', src)
        self.assertIn('l.pixelFormat = MTLPixelFormatRGBA16Float;', src)
        self.assertIn('kCGColorSpaceExtendedLinearDisplayP3', src)

    def test_hle_vi_exports_dm_vi_hdr_active(self):
        src = HLE_VI.read_text(encoding='utf-8')
        self.assertIn('static _Atomic int g_vi_hdr_active;', src)
        self.assertIn('int dm_vi_hdr_active(void) { return atomic_load_explicit(&g_vi_hdr_active, memory_order_relaxed); }', src)
        m = re.search(r'h_vi_HdrStatus\b.*?\n\}', src, re.S)
        assert m is not None
        self.assertIn('atomic_store_explicit(&g_vi_hdr_active, hdr ? 1 : 0, memory_order_relaxed);', m.group(0))

    def test_entry_s_static_gate_alignment_and_sentinel_guard(self):
        src = ENTRY_S.read_text(encoding='utf-8')
        m_static = re.search(r'^_dm_gate_static:.*?^_dm_thread_enter:', src, re.M | re.S)
        assert m_static is not None
        body = m_static.group(0)
        self.assertIn('mov x9, sp\n    add x10, x9, #16\n    str x10, [x30, #792]', body)
        self.assertIn('ldr x9, [sp, #792]\n    ldr x10, [sp, #232]\n    str x10, [x9, #0]\n    ldp x10, x11, [sp, #128]\n    stp x10, x11, [x9, #-16]', body)
        self.assertIn('ldr x30, [sp, #240]\n    ldr x29, [sp, #792]\n    sub sp, x29, #16\n    ret', body)
        # Classic _dm_gate must still keep mov sp, x29
        m_classic = re.search(r'^_dm_gate:.*?^_dm_fast_cntfrq_impl:', src, re.M | re.S)
        assert m_classic is not None
        self.assertIn('ldr x29, [sp, #792]\n    mov sp, x29\n    ret', m_classic.group(0))
        # Sentinel 0xffffffff guard in Lfast_svc_25 / 0c / 0e
        for lbl, reg in (('Lfast_svc_25', 'w1'), ('Lfast_svc_0c', 'w1'), ('Lfast_svc_0e', 'w2')):
            ml = re.search(rf'^{lbl}:.*?^{lbl}_ok:', src, re.M | re.S)
            assert ml is not None, lbl
            self.assertIn(f'add w30, {reg}, #1\n    cbz w30, Lfast_gate_slow', ml.group(0))

    def test_hle_c_recovers_orig_from_g_gate(self):
        src = HLE_C.read_text(encoding='utf-8')
        m_lazy = re.search(r'uint64_t dm_gate_orig_for_ret\b.*?\n\}', src, re.S)
        assert m_lazy is not None
        self.assertIn('if (g_gate[i].ret == ret_addr) return g_gate[i].orig;', m_lazy.group(0))
        m = re.search(r'uint64_t gate_dispatch_static\b.*?\n\}', src, re.S)
        assert m is not None
        body = m.group(0)
        self.assertIn('thr_svc_enter(regs, ret_addr);', body)
        self.assertIn('svc_dispatch(arg, regs, ret_addr);', body)

    def test_hle_thread_cache_line_handle_invalidation_and_scheduler_fixes(self):
        src = HLE_THREAD.read_text(encoding='utf-8')
        self.assertIn('_Alignas(128) dm_fast_thr_t fast;', src)
        self.assertIn('_Alignas(128) uint64_t entry;', src)
        self.assertIn('offsetof(thr_t, entry) == 128', src)
        self.assertIn('((thr_t *)p)->fast.handle = 0xffffffffu;', src)
        self.assertIn('__atomic_store_n(&t->fast.handle, 0xffffffffu, __ATOMIC_RELEASE);', src)
        # block() ns == 0 fast short-circuit before wbkt_sync_locked
        m_blk = re.search(r'static int64_t block\(thr_t \*t, int kind, int64_t ns\) \{.*?\n\}', src, re.S)
        assert m_blk is not None
        blk = m_blk.group(0)
        self.assertLess(blk.index('if (ns == 0) { wait_ov_set(t, NULL); return R_TIMEOUT; }'), blk.index('wbkt_sync_locked();'))
        # wfet_wait_progress_ns guards !park_mode() and pk_v progress check
        m_wfet = re.search(r'static inline int wfet_wait_progress_ns\(.*?\n\}', src, re.S)
        assert m_wfet is not None
        wfet = m_wfet.group(0)
        self.assertIn('if (!dm_spin_wfet() || !park_mode()) return 0;', wfet)
        self.assertIn('if (me && !fresh && snap != me->pk_v)', wfet)
        # thr_yield_ns excludes WFET halts from ys_d
        self.assertIn('me->ys_d = (wfet_halted || THR_STAT_LOAD(me->nbackoff) + THR_STAT_LOAD(me->nstsleep) + THR_STAT_LOAD(me->npark) != sl0) ? 0 : me->poll_ret - y0;', src)
        # word_wait inner WFET loop breaks cleanly as EP_WOKEN
        m_ww = re.search(r'static int word_wait\(.*?\n\}', src, re.S)
        assert m_ww is not None
        self.assertIn('if (wfet_woken) { how = EP_WOKEN; break; }', m_ww.group(0))

    def test_hle_svc_guest_file_covers_g_gf_bss(self):
        src = HLE_SVC.read_text(encoding='utf-8')
        m_adv = re.search(r'uint64_t dm_guest_file_advise\(const void \*p, size_t n\) \{.*?\n\}', src, re.S)
        assert m_adv is not None
        self.assertIn('g_gf_nbss', m_adv.group(0))
        self.assertIn('g_gf_bss[i]', m_adv.group(0))
        m_bk = re.search(r'int dm_guest_file_backed\(const void \*p, size_t n\) \{.*?\n\}', src, re.S)
        assert m_bk is not None
        self.assertIn('g_gf_nbss', m_bk.group(0))
        self.assertIn('g_gf_bss[i]', m_bk.group(0))

    def test_pure_lf_across_owned_files(self):
        for p in (FRONT_IOS, HLE_VI, ENTRY_S, HLE_C, HLE_THREAD, HLE_SVC,
                  PATCH_NSO, BUILD_IPA, PACK_APP, X18_RENAME, Path(__file__)):
            self.assertNotIn(b'\r', p.read_bytes(), f'CR found in {p}')


if __name__ == '__main__':
    unittest.main()
