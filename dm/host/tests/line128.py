#!/usr/bin/env python3
"""Every DM_LINE word (dm/host/dm_line.h) alone on its 128-byte cache line, checked on a built binary with nm -n.

    line128.py BINARY [--src FILE ...]
    line128.py --self-test   (builds a word padded with DM_LINE and one only _Alignas(128), and checks that the first passes and the second fails)

The words are the DM_LINE / DM_LINE_ARR names declared in the sources (by default every host and NVN source; --src narrows it to the files a test binary compiles).
Each must be in the binary as name_line_, start a 128-byte line, and have no other symbol in that line: the next symbol's address is 128 bytes past it or more, and
no other symbol shares its address. Any other name_line_ symbol in the binary is checked the same way. Exit 0 when all hold, 1 with the offenders listed otherwise.
"""
import argparse
import re
import subprocess
import sys
from pathlib import Path

LINE = 128
DM = Path(__file__).resolve().parents[2]   # dm/
DEFAULT_SRC = [p for g in ('host/*.c', 'host/*.h', 'host/*.m', 'gfx/nvn/*.c', 'gfx/nvn/*.m', 'gfx/nvn/*.h', 'gfx/nvn/*.inc') for p in sorted(DM.glob(g))]
DECL = re.compile(r'^\s*DM_LINE(?:_ARR)?\(.*?,\s*(\w+)\s*(?:,|\))', re.M)


def declared(files):
    names = set()
    for f in files:
        if Path(f).name == 'dm_line.h':
            continue   # the macro's own description
        names.update(DECL.findall(Path(f).read_text(errors='replace')))
    return names


def symbols(binary):   # (address, name) of every defined symbol with an address, in address order
    out = subprocess.run(['nm', '-n', '-m', '--defined-only', str(binary)], capture_output=True, text=True, check=True).stdout
    rows = []
    for ln in out.splitlines():
        p = ln.split()
        if len(p) < 3 or not re.fullmatch(r'[0-9a-f]{8,16}', p[0]) or '(absolute)' in ln:
            continue
        rows.append((int(p[0], 16), p[-1]))
    rows.sort()
    return rows


def check(binary, names):
    rows = symbols(binary)
    bad, seen = [], set()
    for i, (a, n) in enumerate(rows):
        if not n.endswith('_line_'):
            continue
        w = n[1:-len('_line_')] if n.startswith('_') else n[:-len('_line_')]
        seen.add(w)
        if a % LINE:
            bad.append(f'{w}: at {a:#x}, not the start of a {LINE}-byte line')
        others = [f'{m} (+{b - a})' for b, m in rows if a <= b < a + LINE and m != n]
        if others:
            bad.append(f'{w}: its line at {a:#x} also holds {", ".join(others)}')
    for w in sorted(names - seen):
        bad.append(f'{w}: declared with DM_LINE but no {w}_line_ symbol in {binary}')
    return bad, seen


def self_test():
    import tempfile
    src = {'good': '#include "dm_line.h"\nDM_LINE(int, hot, 1);\n#define hot (hot_line_.hot)\nint after = 2;\nint main(void) { return hot + after; }\n',
           'bad': 'static _Alignas(128) int hot_line_ __attribute__((used)) = 1;\nint after = 2;\nint main(void) { return hot_line_ + after; }\n'}
    with tempfile.TemporaryDirectory() as d:
        for k, c in src.items():
            (Path(d) / f'{k}.c').write_text(c)
            subprocess.run(['clang', '-O2', '-I', str(DM / 'host'), '-o', str(Path(d) / k), str(Path(d) / f'{k}.c')], check=True)
        good, _ = check(Path(d) / 'good', {'hot'})
        bad, _ = check(Path(d) / 'bad', {'hot'})
    if good or not bad:
        print(f'line128 self-test failed: padded word {good or "passed"}, unpadded word {bad or "passed (should fail)"}', file=sys.stderr)
        return 1
    print('line128: self-test passed (the padded word alone on its line; the _Alignas(128)-only word caught: ' + bad[0] + ')')
    return 0


def main():
    if sys.argv[1:] == ['--self-test']:
        return self_test()
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('binary')
    ap.add_argument('--src', nargs='*', help='the sources whose DM_LINE words the binary must have (default: every host and NVN source)')
    a = ap.parse_args()
    names = declared(a.src if a.src else DEFAULT_SRC)
    if not names:
        print(f'line128: no DM_LINE words in {a.src or "the sources"}', file=sys.stderr)
        return 1
    bad, seen = check(a.binary, names)
    for b in bad:
        print(f'line128: {b}', file=sys.stderr)
    if bad:
        return 1
    print(f'line128: {Path(a.binary).name}: {len(seen)} word{"" if len(seen) == 1 else "s"}, each alone on its {LINE}-byte line')
    return 0


if __name__ == '__main__':
    sys.exit(main())
