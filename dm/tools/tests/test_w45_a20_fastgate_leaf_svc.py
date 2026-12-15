"""Wave 45 Track W45-4 verification for dm/tools/patch_nso.py fast-gate leaf SVCs:
  - Expands fast-gate SVC dispatch (_dm_fast_gate_stubs[k] at KGATE + 0x4000 with packed x16)
    to all 6 non-blocking leaf SVCs: 0x0C, 0x10, 0x1E, 0x25, 0x27, 0x29.
  - Keeps blocking / fatal SVCs (0x0B SleepThread, 0x26 Break) on classic _dm_gate (KGATE).
  - Preserves 4-key layout (K18, KTLS, KTLR, KGATE) and .gates.tsv audit records.
  - Verifies via Unicorn emulation exact stub targeting, packed x16, stack save frame [sp+0..24],
    return register propagation, and zero clobber of x2..x30, SP, NZCV, and K18.
"""
import importlib
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from typing import Any
import unittest

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(Path(__file__).resolve().parent))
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

_PATCH_NSO = TOOLS / 'patch_nso.py'
KEY_INDEX = {'K18': 0, 'KTLS': 1, 'KTLR': 2, 'KGATE': 3}
SLOT = {'K18': 0x40, 'KTLS': 0x48, 'KTLR': 0x50, 'KGATE': 0x58}
FAST_LEAF_SVCS = (0x0C, 0x10, 0x1E, 0x25, 0x27, 0x29)
CLASSIC_SVCS = (0x0B, 0x26)


def enc_svc(imm16):
    return 0xD4000001 | ((imm16 & 0xFFFF) << 5)


def make_nro(words):
    raw = image({0x100: list(words) + [RET]})
    raw[0x1100:0x111C] = raw[0x20:0x3C]
    struct.pack_into('<I', raw, 4, 0x1100)
    struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x3014 - 0x1100)
    raw[0x10:0x14] = b'NRO0'
    struct.pack_into('<I', raw, 0x18, len(raw))
    struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000)
    return raw


class TestW45FastGateLeafSvcs(unittest.TestCase):
    @staticmethod
    def _rewrite_nro(words):
        raw = make_nro(words)
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / 'input.nro'
            src.write_bytes(raw)
            run = subprocess.run(
                [sys.executable, '-B', str(_PATCH_NSO), str(src), tmp, 'nro0'],
                env=os.environ | {'DM_GAME': '010015100B514000'},
                capture_output=True, text=True,
            )
            if run.returncode:
                raise AssertionError(run.stdout + run.stderr)
            return {f.name: f.read_bytes() for f in Path(tmp).iterdir() if f.name != 'input.nro'}

    def test_gates_tsv_and_four_keys_for_all_leaf_and_classic_svcs(self):
        all_svcs = FAST_LEAF_SVCS + CLASSIC_SVCS
        words = [enc_svc(n) for n in all_svcs]
        files = self._rewrite_nro(words)
        fx = dict(line[2:].split('\t') for line in files['nro0.fixups.tsv'].decode().splitlines() if line.startswith('# '))
        self.assertEqual(
            {k for k in fx if k.startswith('KEY_') and k.endswith('_IDX')},
            {'KEY_K18_IDX', 'KEY_KTLS_IDX', 'KEY_KTLR_IDX', 'KEY_KGATE_IDX'},
        )
        gates_rows = [line.split('\t') for line in files['nro0.gates.tsv'].decode().splitlines() if line]
        self.assertEqual(len(gates_rows), len(all_svcs))
        expected = [('svc', n, 0x100 + 4 * i) for i, n in enumerate(all_svcs)]
        self.assertEqual([(r[1], int(r[2]), int(r[3], 16)) for r in gates_rows], expected)

    @unittest.skipUnless(HAS_UNICORN, 'unicorn not installed')
    def test_unicorn_fast_gate_leaf_svcs_and_classic_gate_boundary(self):
        all_svcs = FAST_LEAF_SVCS + CLASSIC_SVCS
        words = [enc_svc(n) for n in all_svcs]
        files = self._rewrite_nro(words)
        code = files['nro0.patched.bin']
        fx = dict(line[2:].split('\t') for line in files['nro0.fixups.tsv'].decode().splitlines() if line.startswith('# '))
        key_page = int(fx['KEY_PAGE_OFF'], 16)
        key_idx = {k: int(fx[f'KEY_{k}_IDX']) for k in KEY_INDEX}

        IMG_BASE = 0x100000
        TSD_BASE = 0x200000
        STK_BASE = 0x300000
        STB_BASE = 0x400000   # 16 KiB aligned
        SLOT_K = 41
        KGATE_PTR = STB_BASE + 16 * SLOT_K
        FAST_GATE_PTR = STB_BASE + 0x4000 + 16 * SLOT_K
        img_map_sz = ((len(code) + 0xFFFF) & ~0xFFFF) + 0x10000

        for idx, svc_num in enumerate(all_svcs):
            site_off = 0x100 + 4 * idx
            is_fast = svc_num in FAST_LEAF_SVCS
            with self.subTest(svc=hex(svc_num), fast=is_fast):
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                mu.mem_map(IMG_BASE, img_map_sz)
                mu.mem_map(TSD_BASE, 0x10000)
                mu.mem_map(STK_BASE, 0x10000)
                mu.mem_map(STB_BASE, 0x10000)
                mu.mem_write(IMG_BASE, code)
                for k, ki in key_idx.items():
                    mu.mem_write(IMG_BASE + key_page + 8 * ki, struct.pack('<Q', SLOT[k]))
                mu.mem_write(TSD_BASE + SLOT['K18'], struct.pack('<Q', 0x51517777))
                mu.mem_write(TSD_BASE + SLOT['KGATE'], struct.pack('<Q', KGATE_PTR))
                mu.mem_write(KGATE_PTR, struct.pack('<I', RET))
                mu.mem_write(FAST_GATE_PTR, struct.pack('<I', RET))

                hits = []
                want_x0 = 0x1000 + svc_num
                want_x1 = 0x20000000 + svc_num

                def on_stub(u, address, size, user_data, _hits=hits, _want_x0=want_x0, _svc_num=svc_num, _want_x1=want_x1):
                    sp = u.reg_read(arm.UC_ARM64_REG_SP)
                    saved = struct.unpack('<4Q', bytes(u.mem_read(sp, 32)))
                    _hits.append((address, u.reg_read(arm.UC_ARM64_REG_X16), sp, saved))
                    u.reg_write(arm.UC_ARM64_REG_X0, _want_x0)
                    if _svc_num in (0x0C, 0x1E, 0x25, 0x29):
                        u.reg_write(arm.UC_ARM64_REG_X1, _want_x1)

                mu.hook_add(uc.UC_HOOK_CODE, on_stub, begin=STB_BASE, end=STB_BASE + 0x9000)

                sp0 = STK_BASE + 0x8000
                nzcv0 = 0x90000000
                for r in range(31):
                    mu.reg_write(UC_X[r], 0xCCC0 + r)
                mu.reg_write(arm.UC_ARM64_REG_X18, 0xBEEF)
                mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, TSD_BASE)
                mu.reg_write(arm.UC_ARM64_REG_NZCV, nzcv0)

                mu.emu_start(IMG_BASE + site_off, IMG_BASE + site_off + 4)

                self.assertEqual(len(hits), 1)
                hit_addr, hit_x16, hit_sp, saved = hits[0]
                self.assertEqual(hit_sp % 16, 0)
                self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_SP), sp0)
                self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_NZCV), nzcv0)
                self.assertEqual(mu.reg_read(arm.UC_ARM64_REG_X18), 0xBEEF)
                got_k18 = struct.unpack('<Q', bytes(mu.mem_read(TSD_BASE + SLOT['K18'], 8)))[0]
                self.assertEqual(got_k18, 0x51517777)

                if is_fast:
                    self.assertEqual(hit_addr, FAST_GATE_PTR)
                    self.assertEqual(hit_x16, (0 << 24) | svc_num)
                    self.assertEqual(saved, (0xCCC0 + 16, 0xCCC0 + 17, 0xCCC0 + 29, 0xCCC0 + 30))
                else:
                    self.assertEqual(hit_addr, KGATE_PTR)

                self.assertEqual(mu.reg_read(UC_X[0]), want_x0)
                changed = {0}
                if svc_num in (0x0C, 0x1E, 0x25, 0x29):
                    self.assertEqual(mu.reg_read(UC_X[1]), want_x1)
                    changed.add(1)
                for r in range(31):
                    if r != 18 and r not in changed:
                        self.assertEqual(mu.reg_read(UC_X[r]), 0xCCC0 + r, f'clobbered x{r}')


if __name__ == '__main__':
    unittest.main()
