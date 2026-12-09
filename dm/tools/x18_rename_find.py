#!/usr/bin/env python3
"""Candidates for the x18 rename (x18_rename.py, a profile's X18_RENAME rows): the functions of a module whose x18 sites sit in loops, ranked, each with the rewriter's own
verdict (the register it would take, or why it refuses). Prints offsets and counts only, nothing of the game's code.
Usage: x18_rename_find.py <main NSO / NRO / ELF> [--profile <tsv>] [--top N] [--rows]
  --profile  a TSV of hot offsets: the first column an offset (hex), the weight in the column a header names self_ms (else the second column); a function's weight is the sum
             over the offsets inside it (the Mac time profiles' <name>.funcs.tsv works as it is). With a profile, functions rank by weight, then by x18 sites in loops
  --top N    how many to check with the full proof (default 20)
  --rows     also print an X18_RENAME row (offsets and the SHA-256 of the function's bytes) for each one the proof accepts
Static only: a loop is the span of a backward direct branch (b, b.cond, cbz / cbnz, tbz / tbnz) inside one unwind entry, and an x18 site counts once per loop it sits in at most."""
import argparse
import bisect
import hashlib
import re
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import nso, nso_code, x18_rename as xr   # noqa: E402


def load(path):
    """(image, text end) of an NSO / NRO (nso.py) or of an ELF whose loadable segments lay out the module from address 0 (nso2elf.py's)"""
    d = Path(path).read_bytes()
    if d[:4] != b'\x7fELF':
        m = nso.load(d, str(path)); return m.image, m.text_end
    phoff, = struct.unpack_from('<Q', d, 0x20); phsz, phn = struct.unpack_from('<HH', d, 0x36)
    segs = [struct.unpack_from('<IIQQQQQQ', d, phoff + i * phsz) for i in range(phn)]
    loads = [s for s in segs if s[0] == 1]
    img = bytearray(max(s[3] + s[6] for s in loads))
    for _, _, off, va, _, filesz, _, _ in loads: img[va:va + filesz] = d[off:off + filesz]
    text = min((s for s in loads if s[1] & 1), key=lambda s: s[3])
    return img, text[3] + text[6]


def weights(path, ranges):
    starts = [s for s, _ in ranges]; out = {}
    lines = Path(path).read_text().splitlines()
    head = lines[0].split('\t') if lines and not re.match(r'(0x)?[0-9a-f]+\t', lines[0]) else None
    col = head.index('self_ms') if head and 'self_ms' in head else 1
    for line in lines[1 if head else 0:]:
        c = line.split('\t')
        try: off, w = int(c[0], 16), float(c[col])
        except (ValueError, IndexError): continue
        i = bisect.bisect_right(starts, off) - 1
        if i >= 0 and off < ranges[i][1]: out[ranges[i][0]] = out.get(ranges[i][0], 0) + w
    return out


def census(img, s, e, md):
    """(x18 sites, of them in loops, general-purpose registers named) of [s, e), from the disassembly text"""
    sites, loops, regs = [], [], set()
    for a, _, m, op in md.disasm_lite(bytes(img[s:e]), s):
        regs |= {int(n) for n in re.findall(r'\b[xw](\d+)\b', op)} | ({29} if re.search(r'\bfp\b', op) else set()) | ({30} if re.search(r'\blr\b', op) else set())
        if re.search(r'\b[xw]18\b', op): sites.append(a)
        if m == 'b' or m.startswith('b.') or m in ('cbz', 'cbnz', 'tbz', 'tbnz'):
            t = re.search(r'#(0x[0-9a-f]+)$', op)
            if t and s <= int(t.group(1), 16) <= a: loops.append((int(t.group(1), 16), a))
    return len(sites), sum(1 for a in sites if any(lo <= a <= hi for lo, hi in loops)), regs


def main():
    ap = argparse.ArgumentParser(description=(__doc__ or '').split('\n')[0])
    ap.add_argument('module'); ap.add_argument('--profile'); ap.add_argument('--top', type=int, default=20); ap.add_argument('--rows', action='store_true')
    ap.add_argument('--min-loop-sites', type=int, default=16, help='minimum x18 sites for call-free loop-region fallback')
    a = ap.parse_args()
    from capstone import Cs, CS_ARCH_ARM64, CS_MODE_ARM
    img, te = load(a.module)
    ranges = [(s, e) for s, e in nso_code.fde_ranges(img) if e <= te]
    lite = Cs(CS_ARCH_ARM64, CS_MODE_ARM)
    w = weights(a.profile, ranges) if a.profile else {}
    cands = []
    for s, e in ranges:
        n, inloop, regs = census(img, s, e, lite)
        if inloop: cands.append((w.get(s, 0.0), inloop, n, s, e, regs))
    cands.sort(key=lambda c: (-c[0], -c[1], c[3]))
    top = cands[:a.top]
    print(f'# {len(cands)} functions with x18 sites in loops; the first {len(top)} checked with the proof' + (' (ranked by profile weight)' if a.profile else ''))
    import loader_census, nso_match
    rs = sorted((c[3], c[4]) for c in top)
    refs = xr.inbound(img, 0, te, rs, extra=list(loader_census.got_values(bytes(img)).items()))
    eh, module_eh = xr.unwind(img, nso_code.fde_table(img))
    nothrow = xr.Nothrow(img, ranges, eh, nso_match.Image(img, te)._plt_import)
    starts = frozenset(s for s, _ in ranges)
    print('start\tend\tbytes\tweight\tx18_sites\tin_loops\tfree\tverdict')
    rows = []
    for wt, inloop, n, s, e, regs in top:
        free = ','.join(f'x{r}' for r in range(19, 30) if r not in regs) or '-'
        fn_refs = [x for x in refs if s < x[1] < e]
        try:
            p = xr.plan(img, s, e, inbound_refs=fn_refs, fn_starts=starts, eh=(eh.get(s, (True, set()))[0], eh.get(s, (True, set()))[1], module_eh), nothrow=nothrow, allow_tpidr=True)
            extra = []
            if p.get('x29_scavenged'): extra.append(f'x29-scav({p.get("fp_rewrites", 0)} fp->sp)')
            if p.get('br_in'): extra.append(f'{p["br_in"]} br_in')
            if p.get('tpidr'): extra.append(f'{p["tpidr"]} tpidr')
            verdict = f'ok x{p["R"]}: {p["calls"]} calls, {p["exits"]} exits, {p["spills"]} store R' + (f' [{", ".join(extra)}]' if extra else '')
            rows.append((s, e, 'sha256:' + hashlib.sha256(bytes(img[s:e])).hexdigest()))
        except xr.Refuse as r:
            verdict = 'refused: ' + re.sub(r' \([^)]*\)', '', str(r))   # the reason without instruction text
            loops = xr.plan_loops(img, s, e, inbound_refs=fn_refs, allow_tpidr=True, min_sites=a.min_loop_sites)
            if loops:
                lsites = sum(lp['sites'] for lp in loops)
                lregs = ','.join(sorted({f'x{lp["R"]}' for lp in loops}))
                verdict += f' | loops: {len(loops)} ({lsites} sites, {lregs})'
        print(f'{s:#x}\t{e:#x}\t{e - s}\t{wt:g}\t{n}\t{inloop}\t{free}\t{verdict}')
    if a.rows:
        for s, e, d in rows: print(f"    ({s:#x}, {e:#x}, '{d}', ''),")


if __name__ == '__main__':
    main()
