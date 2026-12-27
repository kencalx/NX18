"""Tests the per-game custom URL scheme (nx18-<lowercase title ID>://) stamped by build_ipa.sh and handled by SceneDelegate in main.m."""
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
SCRIPT = (REPO / 'dm/ios/tools/build_ipa.sh').read_text(encoding='utf-8')
STEP = SCRIPT[SCRIPT.index('# Per-game URL scheme'):SCRIPT.index('\n# DMBuiltBy')]
PREAMBLE = 'set -u\ndie() { echo "$*" >&2; exit 1; }\n'
PLISTBUDDY = Path('/usr/libexec/PlistBuddy')


@unittest.skipUnless(sys.platform == 'darwin' and PLISTBUDDY.is_file(), 'PlistBuddy is macOS only')
class GameURLSchemeTests(unittest.TestCase):
    def stamp(self, root, p0='01005CA01580E000', bundle_id='org.nx18.t12345678.01005ca01580e000'):
        (root / 'Gen').mkdir(parents=True, exist_ok=True)
        plist = root / 'Gen/Info.plist.tmp'
        if not plist.exists():
            plist.write_bytes(plistlib.dumps({'CFBundleName': 'DmIOS', 'DMTitleID': p0.upper()}))
        cmd = f'{PREAMBLE}P0={p0!r}\nDM_BUNDLE_ID={bundle_id!r}\n{STEP}'
        r = subprocess.run(['/bin/bash', '-c', cmd], cwd=root, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return plistlib.loads(plist.read_bytes())

    def test_stamps_lowercase_scheme_idempotently(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            first = self.stamp(root)
            self.assertEqual(first['CFBundleURLTypes'], [{
                'CFBundleURLName': 'org.nx18.t12345678.01005ca01580e000',
                'CFBundleURLSchemes': ['nx18-01005ca01580e000'],
            }])
            second = self.stamp(root)
            self.assertEqual(second['CFBundleURLTypes'], first['CFBundleURLTypes'], 'repeat run must not duplicate URL types')
            self.assertEqual(second['DMTitleID'], '01005CA01580E000', 'other keys must stay intact')

    def test_scene_delegate_routes_urls_and_keeps_shortcut_line(self):
        main = (REPO / 'dm/ios/Sources/main.m').read_text(encoding='utf-8')
        self.assertIn('static const char *url_shortcut_type(NSURL *u)', main)
        self.assertIn('dm_shortcut_cold(o.shortcutItem.type.UTF8String)', main)
        self.assertIn('o.URLContexts.anyObject.URL', main)
        self.assertIn('openURLContexts:', main)
        self.assertIn('dm_shortcut_perform(ut)', main)


if __name__ == '__main__':
    unittest.main()
