"""The iPad build through the build scripts (X2.0 plan C9, dm/ios/tools/devices.py): --device in the NSP script, DM_DEVICE in build_ipa.sh, the iPad build's own folders and
GPUs, and the iPhone build as before. No game files, Xcode build or device needed."""
from contextlib import redirect_stdout
import importlib.util
import io
import json
import os
import shutil
import struct
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[3]
for folder in ('scripts', 'dm/games', 'dm/tools', 'dm/ios/tools'):
    sys.path.insert(0, str(REPO / folder))
import build_ipa_from_nsp as build  # noqa: E402
import devices  # noqa: E402
import xcode_projects  # noqa: E402


class DeviceOption(unittest.TestCase):
    def test_the_option(self):
        self.assertIsNone(build.parse_args(['/g']).device, 'unset: the DEVICE setting, iphone')
        self.assertEqual(build.DEVICE, 'iphone')
        self.assertEqual(build.parse_args(['/g', '--device', 'ipad']).device, 'ipad')
        with redirect_stdout(io.StringIO()), patch('sys.stderr', io.StringIO()), self.assertRaises(SystemExit): build.parse_args(['/g', '--device', 'ipod'])

    def test_not_with_the_mac(self):
        progress = build.Progress()
        out = io.StringIO()
        with patch.object(build, 'PROG', progress), redirect_stdout(out):
            try: code = build.cli(['/nonexistent-game', '--platform', 'mac-app', '--device', 'ipad', '--progress', 'lines'])
            finally: progress.close()
        self.assertEqual(code, 1)
        self.assertIn('--device ipad picks the iPhone or iPad app: it cannot be combined with --platform mac-app', out.getvalue())

    def test_pipeline_archive_gpus(self):
        g = SimpleNamespace(get=lambda k, d='': {'pso_gpu': 'g18p g19p'}.get(k, d))
        self.assertEqual(build.ios_gpus('', g), 'g18p,g19p', 'the iPhone build: the profile\'s, as before')
        self.assertEqual(build.ios_gpus('', g, 'ipad'), 'g15g,g16g,g17g,g19p', 'the iPad build: the iPad GPUs, never the profile\'s iPhone ones')
        self.assertEqual(build.ios_gpus('g16g', g, 'ipad'), 'g16g', '--gpu still picks')
        self.assertEqual(build.ios_gpus('none', g, 'ipad'), 'none')
        args = SimpleNamespace(gpu=None)
        self.assertEqual(build.ipa_gpus(args), build.PSO_GPUS.strip(), 'the iPhone build takes the PSO_GPUS setting')
        self.assertEqual(build.ipa_gpus(args, 'ipad'), '', 'the iPad build does not: PSO_GPUS names iPhone GPUs')
        self.assertEqual(build.ipa_gpus(SimpleNamespace(gpu='g16g'), 'ipad'), 'g16g')

    def test_ipad_build_watches_its_own_folder(self):
        w = Path('/w')
        self.assertEqual(build.IpaWatch(REPO, w, w / 'G.ipa').o, w / 'build/ios/pkg')
        self.assertEqual(build.IpaWatch(REPO, w, w / 'G-iPad.ipa', 'ipad').o, w / 'build/ios/pkg-ipad')


class IPadGPUs(unittest.TestCase):
    """The iPad build's archive GPUs (owner decision 2026-11-29): the full list without a device, one iPad's with --gpu (Beam's installs, beam/Sources/Model/IPadGPU.swift)"""
    def test_default_list(self):
        self.assertEqual(devices.device('ipad')['gpus'], 'g15g,g16g,g17g,g19p', 'M3, M4, M5 and the iPad mini 8\'s A20 Pro')
        self.assertEqual(devices.device('iphone')['gpus'], 'g19p', 'the iPhone build as before')
        g = SimpleNamespace(get=lambda k, d='': d)
        self.assertEqual(build.ios_gpus(build.ipa_gpus(SimpleNamespace(gpu=None), 'ipad'), g, 'ipad'), 'g15g,g16g,g17g,g19p', 'no --gpu: the command line\'s and the build menu\'s list')

    def test_gpu_narrows_to_one(self):
        g = SimpleNamespace(get=lambda k, d='': {'pso_gpu': 'g18p'}.get(k, d))
        for gpu in ('g15g', 'g16g', 'g17g', 'g19p', 'g18g'):   # g18g: a GPU the build does not know, taken as given
            self.assertEqual(build.ios_gpus(build.ipa_gpus(SimpleNamespace(gpu=gpu), 'ipad'), g, 'ipad'), gpu)
        args = build.parse_args(['/g', '--device', 'ipad', '--gpu', 'g16g'])
        self.assertEqual((args.device, args.gpu), ('ipad', 'g16g'), 'the options Beam passes for a connected M4 iPad')


def _metallib(funcs):   # a .metallib header with its function list, as dm/tools/tests/test_pso_offline.py makes one
    def tag(name, data): return name + struct.pack('<H', len(data)) + data
    fl = struct.pack('<I', len(funcs)); pm = b''
    for name in funcs:
        body = tag(b'NAME', name.encode() + b'\0') + tag(b'TYPE', b'\0') + b'ENDT'
        fl += struct.pack('<I', 4 + len(body)) + body
        pm += struct.pack('<I', 4) + b'ENDT'
    fo = 0x58; head = b'MTLB' + b'\0' * 0x14 + struct.pack('<QQQQ', fo, len(fl), fo + len(fl), len(pm))
    return head + b'\0' * (fo - len(head)) + fl + pm + b'BC\xc0\xde'


class StaleArchive(unittest.TestCase):
    """One device's archive folder (pso/bundle-ipad) after a build for one iPad, then for another, then the full list: it holds exactly the GPUs asked for each time.
    pso_offline.py with metal-tt replaced; temporary files only"""
    def setUp(self):
        spec = importlib.util.spec_from_file_location('pso_offline_ipad', REPO / 'dm/gfx/tools/pso_offline.py')
        assert spec and spec.loader
        self.po = importlib.util.module_from_spec(spec); spec.loader.exec_module(self.po)
        self.t = Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, self.t)
        chain = '0123456789ab'
        self.lib = self.t / f'b-{chain}'; self.lib.mkdir()
        for k, funcs in (('v', ['main0']), ('f', ['main0'])):
            (self.lib / f'{k}_b.json').write_text(json.dumps({'chain': chain, 'entry': 'main0', **({'pull': {}} if k == 'v' else {})}))
            (self.lib / f'{k}_b.metallib').write_bytes(_metallib(funcs))
        (self.lib / 'v_bp.metallib').write_bytes(_metallib(['main0']))
        (self.lib / 'inputs.tsv').write_text('game\tX\ninputs\tY\n')
        self.prof = self.t / 'games/0100000000001000'; self.prof.mkdir(parents=True)
        (self.prof / 'game.tsv').write_text('title_id\t0100000000001000\nname\tTest\n')
        (self.prof / 'shader_pairs.tsv').write_text('# pairs\nv\tf\n')
        self.out, self.work, self.built = self.t / 'pso/bundle-ipad', self.t / 'pso/work', []

    def fake_run(self, cmd, **kw):
        cmd = [str(c) for c in cmd]
        if '-version' in cmd: return subprocess.CompletedProcess(cmd, 0, 'AIR-TT 1.0\n', '')
        if '--show-sdk-version' in cmd: return subprocess.CompletedProcess(cmd, 0, '27.2\n', '')
        arch = cmd[cmd.index('-arch') + 1]; self.built.append(arch)
        Path(cmd[cmd.index('-o') + 1]).write_bytes(b'archive ' + arch.encode())
        return subprocess.CompletedProcess(cmd, 0)

    def run_gpus(self, gpus):
        self.built = []
        args = ['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--base-jobs', '1', '--gpu', gpus]
        with patch.object(self.po.subprocess, 'run', self.fake_run), patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), redirect_stdout(io.StringIO()):
            self.assertEqual(self.po.main(args), 0)
        held = sorted(p.name for p in self.out.glob('*.mtl4a'))
        for p in self.out.glob('*.mtl4a'): self.assertEqual(p.read_bytes(), b'archive ' + p.stem.encode(), f'{p.name} is its own GPU\'s')
        return held

    def test_another_ipad_never_gets_the_last_ones_archive(self):
        self.assertEqual(self.run_gpus('g16g'), ['applegpu_g16g.mtl4a']); self.assertEqual(self.built, ['applegpu_g16g'])   # an M4 iPad
        self.assertEqual(self.run_gpus('g17g'), ['applegpu_g17g.mtl4a'], 'an M5 iPad next: the M4\'s archive is gone, the M5\'s made')
        self.assertEqual(self.built, ['applegpu_g17g'])
        self.assertEqual(self.run_gpus('g17g'), ['applegpu_g17g.mtl4a']); self.assertEqual(self.built, [], 'the same iPad again: reused')
        full = ','.join(devices.device('ipad')['gpus'].split(','))
        self.assertEqual(self.run_gpus(full), ['applegpu_g15g.mtl4a', 'applegpu_g16g.mtl4a', 'applegpu_g17g.mtl4a', 'applegpu_g19p.mtl4a'], 'the full list: the missing ones made again')
        self.assertEqual(self.built, ['applegpu_g15g', 'applegpu_g16g', 'applegpu_g19p'], 'and the one there kept')
        self.assertIn('arch\tapplegpu_g15g applegpu_g16g applegpu_g17g applegpu_g19p\n', (self.out / 'archive.tsv').read_text())
        self.assertEqual(self.run_gpus('g19p'), ['applegpu_g19p.mtl4a'], 'an iPad mini 8 (A20 Pro): its archive alone')

    def test_the_app_takes_the_folder_as_it_is(self):   # what goes into the app is the folder itself, so nothing left from an earlier GPU list reaches it
        s = (REPO / 'dm/ios/tools/build_ipa.sh').read_text()
        self.assertIn('MAPS+=("$P/pso=$PSO")', s, 'the IPA: pack_ipa.py maps the folder')
        r = (REPO / 'dm/ios/tools/stage_resources.sh').read_text()
        self.assertIn('/usr/bin/rsync -a --delete -- "$1/" "$2/"', r, 'the Xcode route: the app\'s pso/ synced with --delete, so DerivedData keeps no other GPU\'s archive')
        self.assertIn('sync_dir "$DM_RESOURCE_PSO" "$APP/pso"', r)


class SameGameProjects(unittest.TestCase):
    def test_the_other_devices_project_shares_the_bundle_id(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            phone, pad, other = t / 'A_build/xcode/DmIOS.xcodeproj', t / 'A_build/xcode-ipad/DmIOS.xcodeproj', t / 'B_build/xcode/DmIOS.xcodeproj'
            for p in (phone, pad, other): p.mkdir(parents=True)
            ws = t / 'W.xcworkspace'; ws.mkdir()
            (ws / 'contents.xcworkspacedata').write_text('<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0">'
                                                         f'<FileRef location="absolute:{phone}"/><FileRef location="absolute:{other}"/></Workspace>\n')
            ids = {phone.resolve(): 'org.nxnative.a', other.resolve(): 'org.nxnative.b'}
            with patch.object(xcode_projects, 'signing_settings', side_effect=lambda p: {'PRODUCT_BUNDLE_IDENTIFIER': ids.get(Path(p).resolve(), '')}):
                xcode_projects.check_bundle_id(ws, pad, 'org.nxnative.a')   # the same game's iPad project: one app, built for either device
                with self.assertRaisesRegex(ValueError, 'already used'): xcode_projects.check_bundle_id(ws, pad, 'org.nxnative.b')   # another game's ID still refused


class BuildIpaDevice(unittest.TestCase):
    def test_an_unknown_device_stops_the_build_first(self):
        with tempfile.TemporaryDirectory() as t:
            env = dict(os.environ, GAME='0400486024DEC000', W=str(Path(t) / 'w'), DM_DEVICE='ipod')
            r = subprocess.run(['bash', str(REPO / 'dm/ios/tools/build_ipa.sh'), str(Path(t) / 'x.ipa')], env=env, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('DM_DEVICE=ipod: it must be iphone or ipad', r.stdout + r.stderr)
            self.assertFalse((Path(t) / 'w').exists(), 'nothing written')

    def test_the_script_keeps_each_devices_outputs_apart(self):
        s = (REPO / 'dm/ios/tools/build_ipa.sh').read_text()
        for line in ('O=$W/build/ios/pkg$DSFX', 'XCODE_DD=${DM_XCODE_DERIVED_DATA:-$W/build/ios/xcode-dd$DSFX}', 'IOS=${DM_XCODE_PROJECT_DIR:-$W/xcode$DSFX}',
                     'PSO=$W/build/ios/pso/bundle$DSFX', 'plutil -insert DMDevice -string "$DM_DEVICE" Gen/Info.plist', '[ -z "$DSFX" ] || PGK=$(dev gpus)',
                     '[ -z "$DSFX" ] || DM_SCHEME_NAME="$DM_SCHEME_NAME for $(dev name)"'):   # the last: the iPad project's scheme is told apart from the iPhone one's in the shared workspace
            self.assertIn(line, s)
        y = (REPO / 'dm/ios/project.yml').read_text()
        self.assertIn('[ "${DM_CPU:-apple-a20}" = apple-a20 ] || python3 "${SRCROOT}/tools/cpu_scan.py" --cpu "${DM_CPU}"', y, 'the iPad build\'s CPU check phase')

    def test_release_script_passes_the_device(self):
        s = (REPO / 'scripts/release/nx18-build.sh').read_text()
        self.assertIn('ipad|iPad|IPAD)       TARGET=ipad;   PLATFORM=ios; DEVICE_ARGS=(--device ipad)', s)
        self.assertIn('[ "${#DEVICE_ARGS[@]}" -gt 0 ] && ARGS+=("${DEVICE_ARGS[@]}")', s)


if __name__ == '__main__': unittest.main()
