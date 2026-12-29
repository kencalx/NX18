#!/usr/bin/env python3
"""Verify DM_GAME_DYNAMIC runtime_profile.c + game.py runtime_json / runtime_header + cartridge.py."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
GAMES_DIR = REPO / 'dm' / 'games'
HOST_DIR = REPO / 'dm' / 'host'
IOS_TOOLS = REPO / 'dm' / 'ios' / 'tools'
if str(GAMES_DIR) not in sys.path:
    sys.path.insert(0, str(GAMES_DIR))
if str(IOS_TOOLS) not in sys.path:
    sys.path.insert(0, str(IOS_TOOLS))

import game  # noqa: E402


def _parse_c_string(val: str) -> str:
    assert val.startswith('"') and val.endswith('"'), f'not a C string literal: {val}'
    return json.loads(val)


def _parse_header_one(text: str) -> dict:
    """Parse every #define DM_GAME_* line from game.py header_one(g) into Python values."""
    defs = {}
    for line in text.splitlines():
        m = re.match(r'^#define\s+(DM_GAME_\w+)\s+(.*)$', line)
        if m:
            defs[m.group(1)] = m.group(2).strip()
    return defs


def _compare_header_to_dict(g, hdr_defs: dict, loaded: dict):
    """Verify every macro produced by header_one(g) matches the C-loaded runtime profile."""
    str_map = {
        'DM_GAME_ID': 'id',
        'DM_GAME_NAME': 'name',
        'DM_GAME_ROMFS_MARKER': 'romfs_marker',
        'DM_GAME_ARGS': 'game_args',
        'DM_GAME_ENV': 'game_env',
        'DM_GAME_LAUNCH_PARAM': 'launch_param',
        'DM_GAME_UE_FPS_CVAR': 'ue_fps_cvar',
        'DM_GAME_POST_AA': 'post_aa',
        'DM_GAME_PRESENT_UPSCALE': 'present_upscale',
        'DM_GAME_ULTRAWIDE_COST': 'ultrawide_cost',
        'DM_GAME_ASPECT_UI_PREFIXES': 'aspect_ui_prefixes',
        'DM_GAME_ALT_SITE_BUILD': 'alt_site_build',
        'DM_GAME_LR_SKIP_BUILD': 'lr_skip_build',
        'DM_GAME_ALLOC_LR_BUILD': 'alloc_lr_build',
        'DM_GAME_TEX_COPY_STAGING_BUILD': 'tex_copy_staging_build',
        'DM_GAME_UPSCALER_KEYS': 'upscaler_keys',
        'DM_GAME_CVAR_FILE': 'cvar_file',
        'DM_GAME_CVAR_ROWS': 'cvar_rows',
    }
    for macro, field in str_map.items():
        want = _parse_c_string(hdr_defs[macro])
        got = loaded[field]
        if got != want:
            raise AssertionError(f'{g.id} {macro} ({field}): want {want!r}, got {got!r}')

    int_map = {
        'DM_GAME_PROGRAM_ID': 'program_id',
        'DM_GAME_NMOD': 'nmod',
        'DM_GAME_MEM_RESERVE': 'mem_reserve',
        'DM_GAME_MEM_ALIAS': 'mem_alias',
        'DM_GAME_MEM_STACK': 'mem_stack',
        'DM_GAME_APP_POOL': 'app_pool',
        'DM_GAME_MEM_USED': 'mem_used',
        'DM_GAME_APP_CORES': 'app_cores',
        'DM_GAME_SYS_RESOURCE': 'sys_resource',
        'DM_GAME_MEM_MAP_LIMIT': 'mem_map_limit',
        'DM_GAME_MEM_39BIT': 'mem_39bit',
        'DM_GAME_STDALLOC_CAP': 'stdalloc_cap',
        'DM_GAME_SNOWDROP_LARGE': 'snowdrop_large',
        'DM_GAME_SNOWDROP_512K': 'snowdrop_512k',
        'DM_GAME_SNOWDROP_64K': 'snowdrop_64k',
        'DM_GAME_SCREEN_ASPECT': 'screen_aspect',
        'DM_GAME_PRESENT_DISPLAY': 'present_display',
        'DM_GAME_PRESENT_CHOICE': 'present_choice',
        'DM_GAME_CORE_PREEMPT': 'core_preempt',
        'DM_GAME_ALLOC_BIG_ALIGN': 'alloc_big_align',
        'DM_GAME_MOVIE_RESTART': 'movie_restart',
        'DM_GAME_FPS_TARGET': 'fps_target',
        'DM_GAME_FPS_MAX': 'fps_max',
        'DM_GAME_FPS_HOLD': 'fps_hold',
        'DM_GAME_FPS_HOLD_BACKOFF': 'fps_hold_backoff',
        'DM_GAME_FPS_RESUME': 'fps_resume',
        'DM_GAME_FPS_40': 'fps_40',
        'DM_GAME_REPLAY_RT': 'replay_rt',
        'DM_GAME_FRAME_WG': 'frame_wg',
        'DM_GAME_REPLAY_SPARES': 'replay_spares',
        'DM_GAME_DEPTH_ZERO_COPY': 'depth_zero_copy',
        'DM_GAME_DEPTH_LAZY': 'depth_lazy',
        'DM_GAME_POOL_IDS_8K': 'pool_ids_8k',
        'DM_GAME_YIELD_STORM': 'yield_storm',
        'DM_GAME_GHOST_TABLE': 'ghost_table',
        'DM_GAME_UPLOAD_SLOTS': 'upload_slots',
        'DM_GAME_RRT_EXPLICIT': 'rrt_explicit',
        'DM_GAME_FWG_EXPLICIT': 'fwg_explicit',
        'DM_GAME_UPSL_EXPLICIT': 'upsl_explicit',
        'DM_GAME_UE_TEXTURE_POOL': 'ue_texture_pool',
        'DM_GAME_UE_FENCE_BLOCK_MS': 'ue_fence_block_ms',
        'DM_GAME_PRESENT_SNAP': 'present_snap',
        'DM_GAME_PRESENT_TRIM': 'present_trim',
        'DM_GAME_PRESENT_SHARPEN': 'present_sharpen',
        'DM_GAME_ENC_THREAD': 'enc_thread',
        'DM_GAME_PAD_LAYOUT': 'pad_layout',
        'DM_GAME_OPMODE': 'opmode',
        'DM_GAME_SW2_MODE': 'sw2_mode',
        'DM_GAME_PERF_BOOST': 'perf_boost',
        'DM_GAME_TEX_FLUSH_UPLOAD': 'tex_flush_upload',
        'DM_GAME_SHADER_KEY_SKIP_OFF': 'shader_key_skip_off',
        'DM_GAME_SHADER_KEY_SKIP_LEN': 'shader_key_skip_len',
        'DM_GAME_RENDER_COND': 'render_cond',
        'DM_GAME_HEAT_GPU_STRETCH': 'heat_gpu_stretch',
        'DM_GAME_DRS_GPU_SCALE': 'drs_gpu_scale',
        'DM_GAME_PASS_ALT_N': 'pass_alt_n',
        'DM_GAME_ALT_SITE_N': 'alt_site_n',
        'DM_GAME_LR_SKIP_N': 'lr_skip_n',
        'DM_GAME_ALLOC_RETRY_N': 'alloc_retry_n',
        'DM_GAME_ALLOC_WAIT_N': 'alloc_wait_n',
        'DM_GAME_UP_BILINEAR': 'up_bilinear',
        'DM_GAME_UP_RCAS': 'up_rcas',
        'DM_GAME_CLOCK_KICK': 'clock_kick',
        'DM_GAME_FPS_FIXED_START': 'fps_fixed_at_start',
        'DM_GAME_PRESENT_REPEAT': 'present_repeat',
        'DM_GAME_FRAMEGEN_TESTED': 'framegen_tested',
        'DM_GAME_LIVE_SCALE_PATCH': 'live_scale_patch',
        'DM_GAME_TEX_DIRTY_UPLOAD': 'tex_dirty_upload',
        'DM_GAME_INVALIDATE_WAIT': 'invalidate_wait',
        'DM_GAME_TEX_DYN_SLOTS': 'tex_dyn_slots',
        'DM_GAME_TEX_COPY_STAGING_PC': 'tex_copy_staging_pc',
        'DM_GAME_DRAW_BARRIERS_GAME': 'draw_barriers_game',
        'DM_GAME_PASS_COMPUTE': 'pass_compute',
        'DM_GAME_SIGNAL_EVENTS_NODE': 'signal_events_node',
        'DM_GAME_UPSCALER_N': 'upscaler_n',
        'DM_GAME_VCONV_RANGE': 'vconv_range',
    }
    for macro, field in int_map.items():
        raw = hdr_defs[macro]
        if raw.endswith('ull'):
            raw = raw[:-3]
        want = int(raw, 0)
        got = loaded[field]
        if got != want:
            raise AssertionError(f'{g.id} {macro} ({field}): want {want!r}, got {got!r}')

    # gpu_time_scale (float)
    want_gts = float(hdr_defs['DM_GAME_GPU_TIME_SCALE'])
    if abs(loaded['gpu_time_scale'] - want_gts) > 1e-12:
        raise AssertionError(f'{g.id} gpu_time_scale: want {want_gts}, got {loaded["gpu_time_scale"]}')

    # Optional macros
    if 'DM_GAME_SHARED_FONT_TTF' in hdr_defs:
        want_sf = int(hdr_defs['DM_GAME_SHARED_FONT_TTF'], 0)
    else:
        want_sf = -1
    if loaded['shared_font_mode'] != want_sf:
        raise AssertionError(f'{g.id} shared_font_mode: want {want_sf}, got {loaded["shared_font_mode"]}')

    if 'DM_GAME_NVN_API_MAJOR' in hdr_defs:
        if loaded['has_nvn_api'] != 1 or loaded['nvn_api_major'] != int(hdr_defs['DM_GAME_NVN_API_MAJOR'], 0) or loaded['nvn_api_minor'] != int(hdr_defs['DM_GAME_NVN_API_MINOR'], 0):
            raise AssertionError(f'{g.id} nvn_api mismatch: {loaded}')
    else:
        if loaded['has_nvn_api'] != 0 or loaded['nvn_api_major'] != 0 or loaded['nvn_api_minor'] != 0:
            raise AssertionError(f'{g.id} expected unset nvn_api, got {loaded["has_nvn_api"]}')

    want_vh = int(hdr_defs['DM_GAME_VI_BUFMAX_HANDHELD'], 0) if 'DM_GAME_VI_BUFMAX_HANDHELD' in hdr_defs else -1
    want_vd = int(hdr_defs['DM_GAME_VI_BUFMAX_DOCKED'], 0) if 'DM_GAME_VI_BUFMAX_DOCKED' in hdr_defs else -1
    if loaded['vi_bufmax_handheld'] != want_vh or loaded['vi_bufmax_docked'] != want_vd:
        raise AssertionError(f'{g.id} vi_bufmax mismatch: want ({want_vh},{want_vd}), got ({loaded["vi_bufmax_handheld"]},{loaded["vi_bufmax_docked"]})')


class RuntimeProfileTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(prefix='nx18-rp-test-')
        cls.tmp = Path(cls._tmp.name)
        cls.gen_h = cls.tmp / 'game_profile.h'
        subprocess.run(
            [sys.executable, str(GAMES_DIR / 'game.py'), 'runtime_header', str(cls.gen_h)],
            check=True,
        )
        cls.bin = cls.tmp / 't_runtime_profile'
        subprocess.run(
            [
                'clang', '-O2', '-Wall', '-Wextra', '-Werror',
                f'-I{cls.tmp}', f'-I{HOST_DIR}',
                str(HOST_DIR / 'tests' / 't_runtime_profile.c'),
                str(HOST_DIR / 'runtime_profile.c'),
                '-o', str(cls.bin),
            ],
            check=True,
        )

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    def test_defaults_and_malformed_json(self):
        bad = self.tmp / 'bad.json'
        bad.write_text('{"id": "broken", "program_id": }', encoding='utf-8')
        res = subprocess.run([str(self.bin), '--defaults', str(bad)], capture_output=True, text=True, check=True)
        self.assertEqual(res.stdout.strip(), 'DEFAULTS_OK')

    def test_all_registered_profiles_roundtrip_match_header_one(self):
        games = game.all_games()
        self.assertGreater(len(games), 0)
        json_dir = self.tmp / 'profiles'
        json_dir.mkdir(exist_ok=True)
        expected = []
        json_paths = []
        for g in games:
            d = game.runtime_dict(g)
            jp = json_dir / f'{g.id}.json'
            jp.write_text(json.dumps(d, ensure_ascii=False) + '\n', encoding='utf-8')
            expected.append((g, d))
            json_paths.append(str(jp))

        # Verify CLI runtime_json works on Mario's profile too
        cli_json = self.tmp / 'cli_mario.json'
        subprocess.run(
            [sys.executable, str(GAMES_DIR / 'game.py'), 'runtime_json', '010015100B514000', str(cli_json)],
            check=True,
        )
        self.assertEqual(json.loads(cli_json.read_text(encoding='utf-8')), game.runtime_dict(game.load('010015100B514000')))

        # Run C loader across all profiles in one fast pass
        res = subprocess.run([str(self.bin), *json_paths], capture_output=True, text=True, check=True)
        lines = res.stdout.splitlines()
        self.assertEqual(len(lines), len(games))

        for (g, want_dict), line in zip(expected, lines):
            loaded = json.loads(line)
            self.assertEqual(loaded, want_dict, f'C loader mismatch for {g.id}')
            hdr_defs = _parse_header_one(game.header_one(g))
            _compare_header_to_dict(g, hdr_defs, loaded)

    def test_unknown_json_fields_and_unicode_escapes(self):
        d = game.runtime_dict(game.load('010015100B514000'))
        d['name'] = 'Pok\u00e9mon \u2014 "Test" \\ / \t \u2605'
        d['future_nested'] = {'a': [1, True, None, 'str', {'b': 2.5}]}
        jp = self.tmp / 'unicode_extra.json'
        # Use ensure_ascii=True to force \uXXXX escapes through the C decoder
        jp.write_text(json.dumps(d, ensure_ascii=True), encoding='utf-8')
        res = subprocess.run([str(self.bin), str(jp)], capture_output=True, text=True, check=True)
        loaded = json.loads(res.stdout.strip())
        self.assertEqual(loaded['name'], d['name'])

    def test_overlong_name_truncates_and_strict_fields_reject_overflow(self):
        d = game.runtime_dict(game.load('010015100B514000'))
        # 500 bytes of ASCII + multi-byte UTF-8 + binary control chars
        d['name'] = 'Z\u0001\u0018' + ('é' * 200) + 'TAIL'
        jp = self.tmp / 'overlong_name.json'
        jp.write_text(json.dumps(d, ensure_ascii=False), encoding='utf-8')
        res = subprocess.run([str(self.bin), str(jp)], capture_output=True, text=True, check=True)
        loaded = json.loads(res.stdout.strip())
        self.assertLess(len(loaded['name'].encode('utf-8')), 256)
        self.assertTrue(loaded['name'].startswith('Z  '))
        self.assertIn('truncated overlong name field', res.stderr)

        # Strict [HOST-9] fields must STILL reject overflow
        bad_id = dict(game.runtime_dict(game.load('010015100B514000')))
        bad_id['id'] = 'A' * 64
        bad_id_p = self.tmp / 'bad_id.json'
        bad_id_p.write_text(json.dumps(bad_id), encoding='utf-8')
        res_id = subprocess.run([str(self.bin), str(bad_id_p)], capture_output=True, text=True)
        self.assertNotEqual(res_id.returncode, 0)
        self.assertIn("invalid value for key 'id'", res_id.stderr)

        bad_marker = dict(game.runtime_dict(game.load('010015100B514000')))
        bad_marker['romfs_marker'] = 'M' * 512
        bad_marker_p = self.tmp / 'bad_marker.json'
        bad_marker_p.write_text(json.dumps(bad_marker), encoding='utf-8')
        res_m = subprocess.run([str(self.bin), str(bad_marker_p)], capture_output=True, text=True)
        self.assertNotEqual(res_m.returncode, 0)
        self.assertIn("invalid value for key 'romfs_marker'", res_m.stderr)

    def test_cartridge_staging(self):
        work = self.tmp / 'work'
        work.mkdir()
        # Synthetic rewritten module + fixups + gates + shader tables
        (work / 'main.fixups.tsv').write_text(
            '# BUILD_ID 0123456789abcdef0123456789abcdef\n'
            '# TEXT_END 0x4000\n'
            '# KEY_PAGE_OFF 0x8000\n'
            '# KEY_PAGE_SIZE 0x4000\n'
            '# PATCH_OFF 0xc000\n',
            encoding='utf-8',
        )
        (work / 'main.patched.bin').write_bytes(b'\x00' * 0x10000)
        (work / 'main.gates.bin').write_bytes(b'\x01\x02\x03\x04')
        (work / 'main.gates.tsv').write_text('0\t0x100\n', encoding='utf-8')
        (work / 'c1_full.tsv').write_text('0000000000000001\t1\n', encoding='utf-8')
        (work / 'cb_extent.tsv').write_text('0000000000000001\t64\n', encoding='utf-8')
        (work / 'launcher.json').write_text('{"rows":[]}\n', encoding='utf-8')

        romfs = self.tmp / 'src_romfs.img'
        romfs.write_bytes(b'DMROMFS2' + b'\x00' * 64)
        msl = self.tmp / 'b-testchain.img'
        msl.write_bytes(b'DMROMFS2' + b'\x00' * 32)
        pso = self.tmp / 'src_pso'
        pso.mkdir()
        (pso / 'prebuilt.tsv').write_text('k\tv\n', encoding='utf-8')
        art = self.tmp / 'src_art'
        art.mkdir()
        (art / 'icon.png').write_bytes(b'\x89PNG\r\n\x1a\n')
        dylib = self.tmp / 'Game_010015100B514000'
        dylib.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 60)

        out = self.tmp / 'Games' / '010015100B514000'
        subprocess.run(
            [
                sys.executable, str(IOS_TOOLS / 'cartridge.py'),
                '--game', '010015100B514000',
                '--work', str(work),
                '--out', str(out),
                '--romfs', str(romfs),
                '--msl', str(msl),
                '--pso', str(pso),
                '--art-dir', str(art),
                '--dylib', str(dylib),
                '--signed-mode', 'sidestore_bundled',
            ],
            check=True,
        )

        meta = json.loads((out / 'cartridge.json').read_text(encoding='utf-8'))
        self.assertEqual(meta['schema'], 1)
        self.assertEqual(meta['title_id'], '010015100B514000')
        self.assertEqual(meta['build_id'], '0123456789abcdef0123456789abcdef')
        self.assertEqual(meta['signed_mode'], 'sidestore_bundled')
        self.assertEqual(meta['framework_relpath'], 'Game_010015100B514000.framework/Game_010015100B514000')
        self.assertEqual(meta['romfs_relpath'], 'romfs.img')
        self.assertEqual(meta['msl_relpath'], 'msl/b-testchain.img')
        self.assertEqual(meta['pso_relpath'], 'pso')

        self.assertTrue((out / 'dm' / 'profile.json').is_file())
        self.assertTrue((out / 'dm' / 'main.fixups.tsv').is_file())
        self.assertTrue((out / 'dm' / 'main.gates.bin').is_file())
        self.assertTrue((out / 'dm' / 'main.gates.tsv').is_file())
        self.assertTrue((out / 'dm' / 'shader_map.tsv').is_file())
        self.assertTrue((out / 'dm' / 'c1_full.tsv').is_file())
        self.assertTrue((out / 'dm' / 'cb_extent.tsv').is_file())
        self.assertTrue((out / 'dm' / 'launcher.json').is_file())
        self.assertTrue((out / 'msl' / 'b-testchain.img').is_file())
        self.assertTrue((out / 'pso' / 'prebuilt.tsv').is_file())
        self.assertTrue((out / 'romfs.img').is_file())
        self.assertTrue((out / 'art' / 'icon.png').is_file())
        self.assertTrue((out / 'Game_010015100B514000.framework' / 'Game_010015100B514000').is_file())
        self.assertTrue((out / 'Game_010015100B514000.framework' / 'Info.plist').is_file())

        spec = json.loads((out / 'dylib_spec.json').read_text(encoding='utf-8'))
        self.assertEqual(spec['title_id'], '010015100B514000')
        self.assertEqual(spec['install_name'], '@rpath/Game_010015100B514000.framework/Game_010015100B514000')
        main_spec = next(m for m in spec['modules'] if m['name'] == 'main')
        self.assertEqual(len(main_spec['sections']), 3)
        self.assertEqual(main_spec['sections'][0]['section'], '__dmmainx0')

        # Confirm dm/profile.json loads cleanly through the C parser
        res = subprocess.run([str(self.bin), str(out / 'dm' / 'profile.json')], capture_output=True, text=True, check=True)
        loaded = json.loads(res.stdout.strip())
        self.assertEqual(loaded['id'], '010015100B514000')

    def test_cartridge_staging_provisional_and_fallback_profiles(self):
        # 1. Provisional profile under <work>/profile/<TID>/game.tsv (no DM_GAMES_DIR set)
        tid = '010044901C5C2000'
        work = self.tmp / 'prov_work'
        prof = work / 'profile' / tid
        prof.mkdir(parents=True)
        (prof / 'game.tsv').write_text(
            f'title_id\t{tid}\n'
            f'program_id\t{tid}\n'
            'name\tCAPCOM FIGHTING COLLECTION 2\n'
            'modules\tmain sdk\n'
            'romfs_marker\t.\n'
            'mem_reserve\t0x140000000\n'
            'mem_alias\t0xB8000000\n'
            'mem_stack\t0x10000000\n'
            'app_pool\t0xCD500000\n',
            encoding='utf-8',
        )
        patched = work / 'patched_v65536'
        patched.mkdir()
        (patched / 'main.fixups.tsv').write_text('# BUILD_ID deadbeefdeadbeefdeadbeefdeadbeef\n', encoding='utf-8')
        out = self.tmp / 'Games' / tid
        env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}
        subprocess.run(
            [sys.executable, str(IOS_TOOLS / 'cartridge.py'), '--game', tid, '--work', str(work), '--out', str(out)],
            env=env,
            check=True,
        )
        self.assertTrue((out / 'dm' / 'profile.json').is_file())
        res = subprocess.run([str(self.bin), str(out / 'dm' / 'profile.json')], capture_output=True, text=True, check=True)
        loaded = json.loads(res.stdout.strip())
        self.assertEqual(loaded['id'], tid)
        self.assertEqual(loaded['name'], 'CAPCOM FIGHTING COLLECTION 2')
        self.assertEqual(loaded['modules'], ['main', 'sdk'])

        # 2. Fallback synthesis when no game.tsv exists anywhere (IPA-only import with pre-staged out/dm)
        tid2 = '0100999900001000'
        work2 = self.tmp / 'ipa_only_work'
        work2.mkdir()
        out2 = self.tmp / 'Games' / tid2
        (out2 / 'dm').mkdir(parents=True)
        (out2 / 'dm' / 'main.fixups.tsv').write_text('# BUILD_ID 11112222333344445555666677778888\n', encoding='utf-8')
        (out2 / 'dm' / 'subsdk0.fixups.tsv').write_text('# BUILD_ID aaaabbbbccccddddeeeeffff00001111\n', encoding='utf-8')
        (out2 / 'dm' / 'sdk.fixups.tsv').write_text('# BUILD_ID 99998888777766665555444433332222\n', encoding='utf-8')
        subprocess.run(
            [
                sys.executable, str(IOS_TOOLS / 'cartridge.py'),
                '--game', tid2, '--work', str(work2), '--out', str(out2), '--name', 'Fallback Game',
            ],
            env=env,
            check=True,
        )
        res2 = subprocess.run([str(self.bin), str(out2 / 'dm' / 'profile.json')], capture_output=True, text=True, check=True)
        loaded2 = json.loads(res2.stdout.strip())
        self.assertEqual(loaded2['id'], tid2)
        self.assertEqual(loaded2['name'], 'Fallback Game')
        self.assertEqual(loaded2['modules'], ['main', 'subsdk0', 'sdk'])


if __name__ == '__main__':
    unittest.main()
