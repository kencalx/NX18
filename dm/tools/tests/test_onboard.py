"""scripts/onboard.py's parts that need no game: finding the run command in the build's output, and dropping the window and sound."""
import json
import sys
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'scripts'))
import onboard  # noqa: E402  # pyright: ignore[reportMissingImports]  (scripts/ is put on the path above)

CMD = "cd '/g/x_build/run' && DM_ROOT=/g/x_build DM_LANG=en-US DM_WINDOW=1 DM_AUDIO=1 /g/x_build/tools/dmhost /g/x_build/patched_v0"


class RunCommand(unittest.TestCase):
    def test_plain_lines(self):
        lines = ['[9/9] Mac host done', f'{onboard.RUN_LEAD} (its save in /g/x_build/run/save, kept from run to run):', CMD]
        self.assertEqual(onboard.run_command_from(lines), CMD)

    def test_json_lines(self):
        lines = [json.dumps({'text': f'{onboard.RUN_LEAD}:'}), json.dumps({'text': CMD})]
        self.assertEqual(onboard.run_command_from(lines), CMD)

    def test_none_printed(self):
        self.assertIsNone(onboard.run_command_from(['[RED] the build stopped']))

    def test_headless_drops_window_and_sound(self):
        h = onboard.headless(CMD)
        self.assertNotIn('DM_WINDOW', h); self.assertNotIn('DM_AUDIO', h)
        self.assertIn('DM_LANG=en-US', h); self.assertTrue(h.startswith("cd '/g/x_build/run' && "))

    def test_headless_keeps_the_pipe(self):
        self.assertTrue(onboard.headless(CMD + " 2>&1 | tee '/g/x_build/run/host.log'").endswith("2>&1 | tee '/g/x_build/run/host.log'"))


if __name__ == '__main__':
    unittest.main()
