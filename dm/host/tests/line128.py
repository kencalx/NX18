#!/usr/bin/env python3
"""Every DM_LINE word (dm/host/dm_line.h) alone on its 128-byte cache line, checked on a built binary with nm -n.

    line128.py BINARY [--src FILE ...]
    line128.py BINARY --audit-shared [--strict] [--src FILE ...]
    line128.py --self-test   (builds a word padded with DM_LINE and one only _Alignas(128), and checks that the first passes and the second fails)

The words are the DM_LINE / DM_LINE_ARR names declared in the sources (by default every host and NVN source; --src narrows it to the files a test binary compiles).
Each must be in the binary as name_line_, start a 128-byte line, and have no other symbol in that line: the next symbol's address is 128 bytes past it or more, and
no other symbol shares its address. Any other name_line_ symbol in the binary is checked the same way. Exit 0 when all hold, 1 with the offenders listed otherwise.

With --audit-shared, also scan the sources for top-level _Atomic, atomic_*, pthread_mutex_t, and os_unfair_lock globals not wrapped in DM_LINE and report any that
share a 128-byte cache line with another symbol in the binary (or were folded into __MergedGlobals). Exit 1 under --strict when any line-sharing finding is present.
"""
import argparse
import collections
import re
import subprocess
import sys
from pathlib import Path

LINE = 128
DM = Path(__file__).resolve().parents[2]   # dm/
DEFAULT_SRC = [p for g in ('host/*.c', 'host/*.h', 'host/*.m', 'gfx/nvn/*.c', 'gfx/nvn/*.m', 'gfx/nvn/*.h', 'gfx/nvn/*.inc') for p in sorted(DM.glob(g))]
DECL = re.compile(r'^\s*DM_LINE(?:_ARR)?\(.*?,\s*(\w+)\s*(?:,|\))', re.M)
SHARED_LINE = re.compile(
    r'^(?:static\s+)?(?P<kind>_Atomic(?:\s*\([^)]*\)|\s+(?:unsigned\s+|signed\s+|const\s+|volatile\s+|struct\s+\w+\s+|enum\s+\w+\s+)?\w+(?:\s*\*)*)'
    r'|atomic_\w+|pthread_mutex_t|os_unfair_lock)\s+(?P<rest>[^;{]+);'
)
IDENT = re.compile(r'^\*?\s*([A-Za-z_]\w*)(?:\s*\[[^\]]*\])*')


def _strip_comments(text: str) -> str:
    text = re.sub(r'/\*.*?\*/', ' ', text, flags=re.S)
    return re.sub(r'//[^\n]*', '', text)


def declared_shared(files, dm_line_names):
    """Top-level _Atomic / pthread_mutex_t / os_unfair_lock globals not wrapped in DM_LINE: {name: (kind, relpath, lineno)}."""
    found = {}
    for f in files:
        p = Path(f)
        if p.name == 'dm_line.h':
            continue
        raw = p.read_text(errors='replace')
        try:
            rel = p.resolve().relative_to(DM.parent).as_posix()
        except ValueError:
            rel = p.name
        for lineno, line in enumerate(raw.splitlines(), 1):
            clean = _strip_comments(line).rstrip()
            m = SHARED_LINE.match(clean)
            if not m:
                continue
            kind = re.sub(r'\s+', ' ', m.group('kind')).strip()
            rest = m.group('rest')
            # Split comma-separated declarators while skipping brace/paren initializers.
            parts, buf, depth = [], [], 0
            for ch in rest:
                if ch in '({[':
                    depth += 1
                elif ch in ')}]':
                    depth = max(0, depth - 1)
                if ch == ',' and depth == 0:
                    parts.append(''.join(buf))
                    buf = []
                else:
                    buf.append(ch)
            parts.append(''.join(buf))
            for part in parts:
                lhs = part.split('=', 1)[0].strip()
                im = IDENT.match(lhs)
                if not im:
                    continue
                name = im.group(1)
                if name in dm_line_names or name.endswith('_line_'):
                    continue
                found.setdefault(name, (kind, rel, lineno))
    return found


def declared(files):
    names = set()
    for f in files:
        if Path(f).name == 'dm_line.h':
            continue   # the macro's own description
        names.update(DECL.findall(Path(f).read_text(errors='replace')))
    return names


def symbols(binary, data_only=False):   # (address, name) of every defined symbol with an address, in address order
    out = subprocess.run(['nm', '-n', '-m', '--defined-only', str(binary)], capture_output=True, text=True, check=True).stdout
    rows = []
    for ln in out.splitlines():
        p = ln.split()
        if len(p) < 3 or not re.fullmatch(r'[0-9a-f]{8,16}', p[0]) or '(absolute)' in ln:
            continue
        if data_only and '(__DATA,' not in ln and '(__DATA_DIRTY,' not in ln:
            continue
        rows.append((int(p[0], 16), p[-1]))
    rows.sort()
    return rows


def check(binary, names):
    rows = symbols(binary)
    bad, seen = [], set()
    for a, n in rows:
        base = n.split('.llvm.', 1)[0]
        if not base.endswith('_line_'):
            continue
        w = base[1:-len('_line_')] if base.startswith('_') else base[:-len('_line_')]
        seen.add(w)
        if a % LINE:
            bad.append(f'{w}: at {a:#x}, not the start of a {LINE}-byte line')
        others = [f'{m} (+{b - a})' for b, m in rows if a <= b < a + LINE and m != n]
        if others:
            bad.append(f'{w}: its line at {a:#x} also holds {", ".join(others)}')
    for w in sorted(names - seen):
        bad.append(f'{w}: declared with DM_LINE but no {w}_line_ symbol in {binary}')
    return bad, seen


def audit_shared(binary, files):
    """Audit unpadded top-level atomics/locks in binary: (shared_lines, merged_or_absent, has_merged_globals)."""
    dm_names = declared(files)
    wanted = declared_shared(files, dm_names)
    rows = symbols(binary, data_only=True)
    by_sym = {}
    has_merged = False
    for a, n in rows:
        if 'MergedGlobals' in n:
            has_merged = True
        bare = n[1:] if n.startswith('_') else n
        by_sym.setdefault(bare, []).append((a, n))
    by_line = collections.defaultdict(list)
    for a, n in rows:
        by_line[a & ~(LINE - 1)].append((a, n))
    line_hits = collections.defaultdict(list)
    absent = []
    for name, meta in sorted(wanted.items()):
        locs = by_sym.get(name)
        if not locs:
            absent.append((name, meta))
            continue
        for a, n in locs:
            base = a & ~(LINE - 1)
            peers = [(b, m) for b, m in by_line[base] if m != n]
            if peers:
                line_hits[base].append((a, name, meta, peers))
    findings = []
    for base in sorted(line_hits):
        entries = line_hits[base]
        all_on_line = by_line[base]
        audited_names = {e[1] for e in entries}
        tag = 'SHARED+SHARED' if len(audited_names) >= 2 else 'SHARED+OTHER'
        findings.append((base, tag, entries, all_on_line))
    return findings, absent, has_merged


def self_test():
    import tempfile
    src = {
        'good': '#include "dm_line.h"\nDM_LINE(int, hot, 1);\n#define hot (hot_line_.hot)\nint after = 2;\nint main(void) { return hot + after; }\n',
        'bad': 'static _Alignas(128) int hot_line_ __attribute__((used)) = 1;\nint after = 2;\nint main(void) { return hot_line_ + after; }\n',
        'shared_bad': '#include <stdatomic.h>\n_Atomic int shared_a = 1;\nint other_b = 2;\nint main(void) { return atomic_load(&shared_a) + other_b; }\n',
        'shared_ok': '#include <stdatomic.h>\n#include "dm_line.h"\nDM_LINE(_Atomic int, shared_a, 1);\n#define shared_a (shared_a_line_.shared_a)\nint other_b = 2;\nint main(void) { return atomic_load(&shared_a) + other_b; }\n',
    }
    with tempfile.TemporaryDirectory() as d:
        for k, c in src.items():
            (Path(d) / f'{k}.c').write_text(c)
            subprocess.run(['clang', '-O2', '-I', str(DM / 'host'), '-o', str(Path(d) / k), str(Path(d) / f'{k}.c')], check=True)
        good, _ = check(Path(d) / 'good', {'hot'})
        bad, _ = check(Path(d) / 'bad', {'hot'})
        s_bad, _, _ = audit_shared(Path(d) / 'shared_bad', [Path(d) / 'shared_bad.c'])
        s_ok, _, _ = audit_shared(Path(d) / 'shared_ok', [Path(d) / 'shared_ok.c'])
    if good or not bad or not s_bad or s_ok:
        print(f'line128 self-test failed: padded={good or "ok"} unpadded={bad or "missed"} shared_bad={len(s_bad)} shared_ok={len(s_ok)}', file=sys.stderr)
        return 1
    print('line128: self-test passed (DM_LINE check + --audit-shared caught ' + f'{len(s_bad)} shared line, {bad[0]})')
    return 0


def main():
    if sys.argv[1:] == ['--self-test']:
        return self_test()
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('binary')
    ap.add_argument('--src', nargs='*', help='the sources whose DM_LINE words the binary must have (default: every host and NVN source)')
    ap.add_argument('--audit-shared', action='store_true', help='report unpadded _Atomic / pthread_mutex_t / os_unfair_lock globals sharing a 128-byte line')
    ap.add_argument('--strict', action='store_true', help='with --audit-shared, exit 1 if any shared cache line is found')
    a = ap.parse_args()
    files = a.src if a.src else DEFAULT_SRC
    if a.audit_shared:
        findings, absent, has_merged = audit_shared(a.binary, files)
        print(f'line128 --audit-shared: {Path(a.binary).name}: {len(findings)} shared {LINE}-byte lines, {len(absent)} unisolated/merged globals'
              + (' (__MergedGlobals present)' if has_merged else ''))
        for base, tag, entries, all_on_line in findings:
            desc = ', '.join(f'{name} (+{addr - base}) [{meta[0]} {meta[1]}:{meta[2]}]' for addr, name, meta, _ in entries)
            peers = ', '.join(f'{m} (+{b - base})' for b, m in all_on_line)
            print(f'  [{tag}] {base:#x}: {desc}')
            print(f'      line holds: {peers}')
        if absent:
            print(f'  [MERGED/ABSENT] {len(absent)} declared shared globals without standalone symbols (GlobalMerge or dead-stripped):')
            for name, meta in absent[:40]:
                print(f'      {name} [{meta[0]} {meta[1]}:{meta[2]}]')
            if len(absent) > 40:
                print(f'      ... and {len(absent) - 40} more')
        return 1 if (a.strict and findings) else 0
    names = declared(files)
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
