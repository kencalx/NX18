"""Static verification tests for NX 18 Ray Android dual-screen (AYN Thor) support."""
from pathlib import Path
import unittest

REPO = Path(__file__).resolve().parents[3]
RAY_ANDROID = REPO / "ray" / "android" / "app"
KT_DIR = RAY_ANDROID / "src" / "main" / "java" / "org" / "nx18" / "ray"


def _strip_strings_and_comments(src: str) -> str:
    out = []
    i = 0
    n = len(src)
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                i += 1
        elif ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                i += 1
            i += 2
        elif src.startswith('"""', i):
            i += 3
            while i < n and not src.startswith('"""', i):
                i += 1
            i += 3
        elif ch == '"':
            i += 1
            while i < n:
                if src[i] == "\\":
                    i += 2
                elif src[i] == '"':
                    i += 1
                    break
                else:
                    i += 1
        elif ch == "'":
            i += 1
            while i < n:
                if src[i] == "\\":
                    i += 2
                elif src[i] == "'":
                    i += 1
                    break
                else:
                    i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


class RayDualScreenTests(unittest.TestCase):
    def test_kotlin_delimiters_balanced(self):
        kt_files = sorted(KT_DIR.glob("*.kt"))
        self.assertGreaterEqual(len(kt_files), 6)
        for path in kt_files:
            cleaned = _strip_strings_and_comments(path.read_text(encoding="utf-8"))
            stack = []
            pairs = {"}": "{", ")": "(", "]": "["}
            for ch in cleaned:
                if ch in "{([":
                    stack.append(ch)
                elif ch in pairs:
                    self.assertTrue(stack, f"Extra closing {ch!r} in {path.name}")
                    self.assertEqual(stack.pop(), pairs[ch], f"Mismatched {ch!r} in {path.name}")
            self.assertEqual(stack, [], f"Unclosed delimiters {stack} in {path.name}")

    def test_gradle_has_presentation_compose_dependencies(self):
        gradle = (RAY_ANDROID / "build.gradle.kts").read_text(encoding="utf-8")
        self.assertIn("androidx.lifecycle:lifecycle-viewmodel-ktx:2.8.7", gradle)
        self.assertIn("androidx.savedstate:savedstate-ktx:1.2.1", gradle)

    def test_dual_screen_presentation_guards_and_owners(self):
        dual = (KT_DIR / "RayDualScreen.kt").read_text(encoding="utf-8")
        self.assertIn("Build.VERSION.SDK_INT >= 30", dual)
        self.assertIn("setViewTreeLifecycleOwner(hostActivity)", dual)
        self.assertIn("setViewTreeViewModelStoreOwner(hostActivity)", dual)
        self.assertIn("setViewTreeSavedStateRegistryOwner(hostActivity)", dual)
        self.assertIn("LocalActivityResultRegistryOwner provides hostActivity", dual)
        self.assertIn("dispatchSecondaryMotionEvent", dual)
        self.assertIn("dispatchSecondaryKeyEvent", dual)
        self.assertIn("WindowManager.InvalidDisplayException", dual)
        self.assertIn("DM_BTN_SHAKE_MASK", dual)
        for tab in ('Touch("Touch")', 'Vitals("Vitals")', 'Notes("Notes")', 'Chat("Chat")', 'Dark("Dark")'):
            self.assertIn(tab, dual)

    def test_stream_player_four_mask_and_surface_guard(self):
        player = (KT_DIR / "AndroidStreamPlayer.kt").read_text(encoding="utf-8")
        self.assertIn("LongArray(4)", player)
        self.assertIn("fun updateCompanionButton(", player)
        self.assertIn("fun clearCompanionButtons()", player)
        self.assertIn("var motionEnabled: Boolean = true", player)
        self.assertIn("fun requestKeyframe()", player)
        self.assertIn("fun stopIfSurface(surface: Surface)", player)
        self.assertIn("if (motionEnabled && (acc != null || gyr != null))", player)

    def test_main_activity_and_prefs_wired(self):
        main = (KT_DIR / "MainActivity.kt").read_text(encoding="utf-8")
        prefs = (KT_DIR / "GameMediaCache.kt").read_text(encoding="utf-8")
        for key in ("dual_screen_enabled", "swap_dual_screens", "trackpad_relative_mode", "gyro_aim_enabled"):
            self.assertIn(key, prefs)
        self.assertIn("rememberSecondaryDisplay", main)
        self.assertIn("RaySecondaryPresentationHost", main)
        self.assertIn("DualScreenHeroShowcase", main)
        self.assertIn("DualScreenStreamDeck", main)
        self.assertIn("player.stopIfSurface(holder.surface)", main)


if __name__ == "__main__":
    unittest.main()
