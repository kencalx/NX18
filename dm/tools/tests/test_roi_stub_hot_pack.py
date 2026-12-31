"""Tests reach-safe hot-tier and profile-guided trampoline packing in patch_nso.py."""
from __future__ import annotations

import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
PATCH_NSO = REPO / 'dm' / 'tools' / 'patch_nso.py'


def _make_nso(text_words: list[int], build_id: bytes = b'\x22' * 32) -> bytes:
    text = bytearray(0x4000)
    # Place MOD0 header offset at +4 (pointing to 0x200), empty eh_frame_hdr at 0x240.
    struct.pack_into('<I', text, 0, 0xD503201F)   # NOP
    struct.pack_into('<I', text, 4, 0x200)        # MOD0 offset
    for i, w in enumerate(text_words):
        # Test instructions begin at 0x100 (away from header words).
        struct.pack_into('<I', text, 0x100 + i * 4, w)
    # Fill remaining text with NOPs
    for off in range(8, 0x100, 4):
        struct.pack_into('<I', text, off, 0xD503201F)
    for off in range(0x100 + len(text_words) * 4, 0x200, 4):
        struct.pack_into('<I', text, off, 0xD503201F)
    for off in range(0x280, 0x4000, 4):
        struct.pack_into('<I', text, off, 0xD503201F)
    # MOD0: magic, dynamic_off, bss_start, bss_end, eh_frame_hdr_start, eh_frame_hdr_end, module_obj
    mod0 = 0x200
    text[mod0:mod0 + 4] = b'MOD0'
    struct.pack_into('<iiiiii', text, mod0 + 4, 0x40, 0x40, 0x40, 0x40, 0x4C, 0x40)
    ehs = 0x240
    # eh_frame_hdr: version=1, eh_frame_ptr_enc=udata4(3), fde_count_enc=udata4(3), table_enc=udata4(3)
    text[ehs:ehs + 4] = bytes([1, 3, 3, 3])
    struct.pack_into('<II', text, ehs + 4, 0, 0)  # eh_frame_ptr=0, fde_count=0

    ro = b'\x00' * 0x100
    data = b'\x00' * 0x100
    hdr = bytearray(0x100)
    hdr[0:4] = b'NSO0'
    # flags = 0 (uncompressed)
    struct.pack_into('<III', hdr, 0x10, 0x100, 0, len(text))
    struct.pack_into('<III', hdr, 0x20, 0x100 + len(text), 0x4000, len(ro))
    struct.pack_into('<III', hdr, 0x30, 0x100 + len(text) + len(ro), 0x5000, len(data))
    hdr[0x40:0x60] = build_id[:32]
    struct.pack_into('<III', hdr, 0x60, len(text), len(ro), len(data))
    return bytes(hdr) + bytes(text) + ro + data


def _b_target(patched_bin: bytes, site_off: int) -> int:
    (w,) = struct.unpack_from('<I', patched_bin, site_off)
    assert (w & 0xFC000000) == 0x14000000, f'expected B at {site_off:#x}, got {w:#010x}'
    disp = w & 0x03FFFFFF
    if disp & 0x02000000:
        disp -= 0x04000000
    return site_off + (disp << 2)


def _run_patch(nso_path: Path, out_dir: Path, env_extra: dict[str, str], extra_args: list[str] | tuple[str, ...] = ()):
    env = dict(os.environ)
    env.setdefault('DM_X18_AUTO', '0')
    env.update(env_extra)
    r = subprocess.run(
        [sys.executable, str(PATCH_NSO), str(nso_path), str(out_dir), 'main', *extra_args],
        env=env,
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        raise AssertionError(f'patch_nso failed:\nstdout:\n{r.stdout}\nstderr:\n{r.stderr}')


class HotTierPackingTests(unittest.TestCase):
    def test_hot_pack_and_profile_priority(self):
        # 0x00: add x18, x0, x1       (cold x18 -> Tier 2, or Tier 0 when profiled)
        # 0x04: add x18, x2, x3       (cold x18 -> Tier 2, profiled with 500 samples)
        # 0x08: mrs x0, cntvct_el0    (Tier 0 timer)
        # 0x0c: svc #0x0e             (Tier 0 fast SVC)
        # 0x10: mrs x1, tpidrro_el0   (Tier 0 thread-local read)
        words = [
            0x8B010012,
            0x8B030052,
            0xD53BE040,
            0xD40001C1,
            0xD53BD061,
        ]
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            nso_p = root / 'main.nso'
            nso_p.write_bytes(_make_nso(words))

            # 1) Default hot packing ON
            hot_dir = root / 'hot'
            hot_dir.mkdir()
            _run_patch(nso_p, hot_dir, {'DM_STUB_HOT_PACK': '1'})
            hot_bin = (hot_dir / 'main.patched.bin').read_bytes()
            t_x18_0 = _b_target(hot_bin, 0x100)
            t_x18_1 = _b_target(hot_bin, 0x104)
            t_timer = _b_target(hot_bin, 0x108)
            t_svc = _b_target(hot_bin, 0x10C)
            t_tlr = _b_target(hot_bin, 0x110)
            self.assertLess(t_timer, t_x18_0)
            self.assertLess(t_svc, t_x18_0)
            self.assertLess(t_tlr, t_x18_0)
            self.assertLess(t_x18_0, t_x18_1)
            self.assertEqual(t_x18_0 & 63, 0, 'Tier 0 -> Tier 2 transition must align to 64 B L1I line')

            # sites.tsv stays sorted by guest offset
            site_offs = [
                int(line.split('\t')[0], 16)
                for line in (hot_dir / 'main.sites.tsv').read_text().splitlines()
                if line and not line.startswith('#') and line.split('\t')[1] in ('x18', 'cntvct', 'svc', 'tpidrro_r')
            ]
            self.assertEqual(site_offs, sorted(site_offs))

            # 2) Legacy order (DM_STUB_HOT_PACK=0)
            off_dir = root / 'off'
            off_dir.mkdir()
            _run_patch(nso_p, off_dir, {'DM_STUB_HOT_PACK': '0'})
            off_bin = (off_dir / 'main.patched.bin').read_bytes()
            self.assertLess(_b_target(off_bin, 0x100), _b_target(off_bin, 0x108))

            # 3) Profile-guided promotion via --stub-profile
            prof_p = root / 'prof.tsv'
            prof_p.write_text('# off\tcount\n0x104\t500\n')
            prof_dir = root / 'prof'
            prof_dir.mkdir()
            _run_patch(nso_p, prof_dir, {'DM_STUB_HOT_PACK': '1'}, ['--stub-profile', str(prof_p)])
            prof_bin = (prof_dir / 'main.patched.bin').read_bytes()
            p_x18_0 = _b_target(prof_bin, 0x100)
            p_x18_prof = _b_target(prof_bin, 0x104)
            p_timer = _b_target(prof_bin, 0x108)
            self.assertLess(p_x18_prof, p_timer)
            self.assertLess(p_timer, p_x18_0)
            self.assertEqual(p_x18_0 & 63, 0)


if __name__ == '__main__':
    unittest.main()
