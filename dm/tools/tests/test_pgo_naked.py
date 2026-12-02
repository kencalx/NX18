"""The PGO training build (NX18_PGO=gen, docs/development.md, PGO) instruments every C / Objective-C function of the host, a naked one too: clang puts its counter increment
(adrp x8 / ldr x9 / add / str, through x8 and x9) in front of the function's own assembly, which then runs with those registers changed. hle_offline.c's h_prepo_Send stores
through x8, the hidden result pointer, so the training build wrote the null into its counter and Ocarina of Time aborted at its first scene. So every naked function of dm/host
and dm/gfx says no_profile_instrument_function. Source text only: no compiler or game files needed."""
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[3]
NAKED = re.compile(r'__attribute__\s*\(\(([^()]*(?:\([^()]*\)[^()]*)*)\)\)')


def naked_without_opt_out(text):
    """The attribute lists of text that name naked without no_profile_instrument_function"""
    return [m.group(0) for m in NAKED.finditer(text)
            if re.search(r'\bnaked\b', m.group(1)) and 'no_profile_instrument_function' not in m.group(1)]


class NakedFunctionsStayUninstrumented(unittest.TestCase):
    def test_rule(self):
        self.assertEqual(naked_without_opt_out('__attribute__((naked)) static void f(void) {}'), ['__attribute__((naked))'])
        self.assertEqual(naked_without_opt_out('__attribute__((naked, no_profile_instrument_function)) static void f(void) {}'), [])
        self.assertEqual(naked_without_opt_out('__attribute__((used, section("__DATA,x"))) static int y;'), [])

    def test_host_and_gfx_sources(self):
        bad = []
        for d in ('dm/host', 'dm/gfx'):
            for p in sorted((REPO / d).rglob('*')):
                if p.suffix not in ('.c', '.m', '.h') or '/gen/' in p.as_posix() or 'third_party' in p.parts: continue
                bad += [f'{p.relative_to(REPO)}: {a}' for a in naked_without_opt_out(p.read_text(errors='replace'))]
        self.assertEqual(bad, [], 'a naked function needs no_profile_instrument_function: the PGO training build would run its counter code in front of the assembly')


if __name__ == '__main__':
    unittest.main()
