"""The documents a game app shows while the game runs (dm/ios/Sources/GameDocuments.swift, shared by the iPhone and iPad app and the Mac's game app): compiled alone with
game_documents_check.swift and run on folders it writes in a temporary folder (the app's manual and guide, Documents/Companion, an NX 18 folder with iCloud placeholders).
Also: the Mac's in-game menu module and Beam compile it (dm/host/Makefile MENU_SWIFT, beam/project.yml), it logs no names or paths, and the Gates' own lists of the player's
documents (which show the manual on its own) still hand it the manual, so the player's copies of it are left out there too."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
SRC = REPO / 'dm/ios/Sources/GameDocuments.swift'


class GameDocumentsWiring(unittest.TestCase):
    def test_built_by_the_mac_menu_and_beam(self):
        make = (REPO / 'dm/host/Makefile').read_text(encoding='utf-8')
        self.assertIn('GameDocuments.swift', re.search(r'MENU_SWIFT = (.*?)\nMENU_H', make, re.S).group(1))
        self.assertIn('../dm/ios/Sources/GameDocuments.swift', (REPO / 'beam/project.yml').read_text(encoding='utf-8'))

    def test_foundation_only_and_no_names_in_logs(self):
        src = SRC.read_text(encoding='utf-8')
        imports = set(re.findall(r'^import (\w+)', src, re.M))
        self.assertEqual(imports, {'Foundation'}, 'the viewers are each app\'s own')
        for line in re.findall(r'fputs\((.*)\)', src):
            self.assertNotRegex(line, r'\\\((url|dir|name|doc|path|p\.)', line)

    def test_the_gates_match_the_manual_without_listing_it(self):
        ios = (REPO / 'dm/ios/Sources/Launcher.swift').read_text(encoding='utf-8')
        mac = (REPO / 'dm/mac/Launcher.swift').read_text(encoding='utf-8')
        self.assertIn('playerDocuments(manual: content.manual)', ios)
        self.assertRegex(ios, r'GameDocuments\.load\(manual: manual,[^\n]*\n[^\n]*listsManual: false\)')
        self.assertRegex(mac, r'GameDocuments\.load\(manual: extras\.manual,.*listsManual: false\)')


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs the macOS Swift toolchain')
class GameDocumentsCheck(unittest.TestCase):
    def test_lists_the_documents(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp); exe = tmp / 'game_documents_check'; work = tmp / 'work'; work.mkdir()
            c = subprocess.run(['xcrun', '-sdk', 'macosx', 'swiftc', '-swift-version', '6', '-parse-as-library', '-module-cache-path', str(tmp / 'module-cache'), '-o', str(exe),
                                str(SRC), str(Path(__file__).with_name('game_documents_check.swift'))], capture_output=True, text=True, timeout=300)
            self.assertEqual(c.returncode, 0, c.stdout + c.stderr)
            r = subprocess.run([str(exe), str(work)], capture_output=True, text=True, timeout=120)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('game documents: 0 failed', r.stdout)


if __name__ == '__main__':
    unittest.main()
