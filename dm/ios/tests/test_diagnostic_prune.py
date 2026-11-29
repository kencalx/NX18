"""MetricKit's reports in Documents/logs (dm/ios/Sources/MemoryReports.swift): the newest few of each kind stay, older ones go, other kinds and other files are left alone.
The prune function is compiled as written, with a driver, against a temporary folder (no device)."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
SOURCE = REPO / 'dm/ios/Sources/MemoryReports.swift'

DRIVER = r'''
import Foundation
let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
diagnosticPrune(dir, prefix: "memory-kill", keep: 3)
diagnosticPrune(dir, prefix: "hang", keep: 3)
'''


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs the macOS Swift toolchain')
class DiagnosticPrune(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tools = tempfile.TemporaryDirectory(); cls.addClassCleanup(cls.tools.cleanup)
        root = Path(cls.tools.name)
        text = SOURCE.read_text()
        fn = text[text.index('private let diagnosticKeep'):]
        (root / 'main.swift').write_text('import Foundation\n' + fn + DRIVER)
        cls.exe = root / 'prune'
        r = subprocess.run(['xcrun', '-sdk', 'macosx', 'swiftc', '-swift-version', '6', '-module-cache-path', str(root / 'mc'), '-o', str(cls.exe), str(root / 'main.swift')],
                           capture_output=True, text=True, timeout=600)
        assert r.returncode == 0, r.stdout + r.stderr

    def test_newest_of_each_kind_stay(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            kills = [f'memory-kill-2026-11-{day:02d}T10-00-00Z.json' for day in range(1, 7)]
            hangs = [f'hang-2026-10-{day:02d}T08-30-00Z.json' for day in range(1, 3)]
            other = ['crash-2026-01-01T00-00-00Z.json', 'memory-kill-notes.txt', 'log.txt']
            for n in kills + hangs + other: (d / n).write_text('{}')
            r = subprocess.run([str(self.exe), str(d)], capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stderr)
            left = sorted(p.name for p in d.iterdir())
            self.assertEqual(left, sorted(kills[-3:] + hangs + other))   # the 3 newest kills; 2 hangs (under the limit) and the rest untouched

    def test_the_app_keeps_ten_and_prunes_after_each_write(self):
        text = SOURCE.read_text()
        self.assertIn('private let diagnosticKeep = 10', text)
        save = text[text.index('private func diagnosticSave'):text.index('private let diagnosticKeep')]
        self.assertLess(save.index('data.write(to: url'), save.index('diagnosticPrune(dir, prefix: prefix)'))
        # a late report older than the kept ones is pruned at once: the [memory]/[hang]/[crash] line must not name its file
        self.assertLess(save.index('diagnosticPrune(dir, prefix: prefix)'), save.index('if !file.isEmpty, !FileManager.default.fileExists(atPath: url.path)'))


if __name__ == '__main__':
    unittest.main()
