"""The iOS app's CPU targets: each build is for one chip and nothing newer (dm/ios/tools/devices.py). The iPhone build is the iPhone 18 Pro Max's A20 Pro, the
iPad build the M3, the oldest chip of the iPads it is for (M3, M4, M5: each newer one has every feature of the one before).

dav1d (dm/third_party/dav1d/src/cpu.h) adds every CPU feature the compiler's target promises to the features it detects at run time, so a target newer than
the device runs instructions the device lacks: with -mcpu=apple-a18, Ocarina of Time's title movie stopped an M1 iPad Pro (no I8MM) with SIGILL in
put_8tap_neon_i8mm. The iOS app has since left dav1d out (every supported iPhone and iPad decodes AV1 in hardware; dm/ios/tests/test_no_dav1d.py), but the compiler's own code does the same anywhere: the A20 target's CSSC (smax, umin, abs, cnt, ctz on general registers) and SME stop an M3
iPad (dm/ios/tools/cpu_scan.py finds about 3,000 such instructions in the iPhone build). Each target may promise what its chips have and nothing beyond it; the
host's assembly needs LSE atomics (ARMv8.1), which both have. The iPhone build keeps its target and device family exactly (the same app as before C9)."""
import re
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/ios/tools'))
import devices  # noqa: E402

CHIPS = {'iphone': ('apple-a20',), 'ipad': ('apple-m3', 'apple-m4', 'apple-m5', 'apple-a20')}   # the chips each build runs on: its target promises only what every one of them has
# (the iPad build's apple-a20: the iPad mini 8, which Beam sends the iPad build like every iPad, BuildRequest.Target.forDevice)
NEEDED = ('__ARM_FEATURE_ATOMICS',)


def macros(mcpu):
    out = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios27.2', f'-mcpu={mcpu}', '-dM', '-E', '-x', 'c', '/dev/null'],
                         capture_output=True, text=True, check=True).stdout
    return {line.split()[1] for line in out.splitlines() if line.startswith('#define ')}


def features(m): return {x for x in m if x.startswith('__ARM_FEATURE_')}


class CpuTarget(unittest.TestCase):
    def test_every_build_takes_its_target_from_the_device(self):
        project = (REPO / 'dm/ios/project.yml').read_text()
        check = (REPO / 'dm/ios/tools/compile_check.py').read_text()
        self.assertEqual(re.findall(r'-mcpu=(\S+)', project), ['$(DM_CPU)'], 'project.yml: one -mcpu, the device\'s (Gen/dm.xcconfig DM_CPU)')
        self.assertRegex(project, r'(?m)^\s+TARGETED_DEVICE_FAMILY: \$\(DM_DEVICE_FAMILY\)')
        self.assertNotRegex(check, r'-mcpu=apple', 'compile_check.py takes the device\'s target from devices.py')
        self.assertIn('devices.device(os.environ.get("DM_DEVICE"))["cpu"]', check)
        build = (REPO / 'dm/ios/tools/build_ipa.sh').read_text()
        self.assertIn('tools/devices.py xcconfig "$DM_DEVICE" >> Gen/dm.xcconfig', build)
        smoke = (REPO / 'dm/ios/tools/build_smoke.py').read_text()
        self.assertIn('devices.xcconfig(args.device)', smoke)

    def test_the_iphone_build_is_the_build_before(self):
        d = devices.device(None)
        self.assertEqual(devices.DEFAULT, 'iphone')
        self.assertEqual((d['cpu'], d['family'], d['gpus'], d['suffix']), ('apple-a20', '1,2', 'g19p', ''))
        self.assertEqual(devices.xcconfig('iphone'), 'DM_CPU = apple-a20\nDM_DEVICE_FAMILY = 1,2\n')
        self.assertEqual(devices.ipa_name('Zelda.ipa', 'iphone'), 'Zelda.ipa')

    def test_the_ipad_build(self):
        d = devices.device('ipad')
        self.assertEqual((d['cpu'], d['family']), ('apple-m3', '2'))
        self.assertEqual(devices.ipa_name('Zelda.ipa', 'ipad'), 'Zelda-iPad.ipa')
        self.assertTrue(d['suffix'])
        self.assertEqual(d['gpus'].split(','), ['g15g', 'g16g', 'g17g', 'g19p'], 'the M3, M4 and M5 GPUs, and the A20 Pro of the iPad mini 8, which takes the iPad build in Beam (owner, 2026-11-29)')
        with self.assertRaises(ValueError): devices.device('ipod')

    def test_each_target_promises_no_feature_its_chips_lack(self):
        if not shutil.which('xcrun'): self.skipTest('Xcode required')
        for name, chips in CHIPS.items():
            cpu = devices.device(name)['cpu']
            with self.subTest(device=name, cpu=cpu):
                m = macros(cpu)
                for feature in NEEDED: self.assertIn(feature, m, f'-mcpu={cpu} lacks {feature} (LSE), which the host assembly uses')
                for chip in chips:
                    extra = sorted(features(m) - features(macros(chip)))
                    self.assertEqual(extra, [], f'-mcpu={cpu} promises {extra}, which the {chip} lacks')

    def test_the_ipad_target_is_not_the_iphones(self):
        if not shutil.which('xcrun'): self.skipTest('Xcode required')
        a20, m3 = features(macros(devices.device('iphone')['cpu'])), features(macros(devices.device('ipad')['cpu']))
        self.assertIn('__ARM_FEATURE_CSSC', a20 - m3, 'the reason for the iPad build: the A20 target has CSSC, the M3 not')
        self.assertIn('__ARM_FEATURE_SME', a20 - m3)


if __name__ == '__main__': unittest.main()
