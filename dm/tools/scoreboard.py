#!/usr/bin/env python3
"""The X3.0 foundation scoreboard (Phase 0): one row per play session's log (an iPhone's log.txt / log.prev.txt or a Mac host log), from the
lines the host already writes; nothing is added to a run. Later changes are shown against these rows.

  scoreboard.py <log or folder>... [--json] [--cap-ghz 1.5]

Per log: the profile and build; fps; frame time and GPU time (the timing windows' p50 and p95, median over the windows); the replay thread
("translation layer recording" p50, and the translation detail's CPU ms per frame); CPU watts (power ticks, median); the share of power-tick time
the performance cores ran at or under --cap-ghz (iOS's clock cap, 1.44 GHz on an A20); the largest footprint a log line names; memory warnings,
thermal holds, stalls and a crash."""
import json, re, statistics, sys
from pathlib import Path

R_BUILD = re.compile(r'\[dm\] build: commit (\S+), shader chain (\S+), profile (\S+)')
R_TIMING = re.compile(r'\[nvn\] timing up to frame (\d+):(.*)')
R_TITEM = re.compile(r'\s*([A-Za-z +]+?) p50 ([\d.]+) / p95 ([\d.]+) / max ([\d.]+) ms \((\d+) frames\);')
R_TICK = re.compile(r'\[nvn\] power tick at ([\d.]+) s, frame (\d+): (.*)')
R_WATTS = re.compile(r'CPU energy ([\d.]+) W')
R_FPS = re.compile(r'; ([\d.]+) fps;')
R_PCLOCK = re.compile(r'performance cores (?:([\d.]+) GHz|idle)')
R_DETAIL = re.compile(r'\[nvn\] translation detail up to frame \d+: .*?CPU ([\d.]+) ms of which kernel [\d.]+ ms.*?mean clock ([\d.]+) GHz')
R_FOOT = re.compile(r'footprint ([\d.]+) MB')
R_MEMWARN = re.compile(r'\b(warning|critical): footprint')
R_THERMAL = re.compile(r'thermal state (\d)')
R_STALL = re.compile(r'\[RED\] stall:')
R_CRASH = re.compile(r'\[dm\] CRASH ')


def med(xs):
    return round(statistics.median(xs), 2) if xs else None


def row(text, cap_ghz=1.5):
    r = {'profile': None, 'commit': None, 'chain': None, 'fps': None, 'frame_p50': None, 'frame_p95': None, 'gpu_p50': None, 'gpu_p95': None,
         'replay_p50': None, 'replay_cpu_ms': None, 'cpu_w': None, 'at_cap_share': None, 'footprint_max_mb': None, 'mem_warnings': 0,
         'thermal_max': 0, 'stalls': 0, 'crashed': False, 'windows': 0, 'ticks': 0}
    t = {}
    fps, watts, detail, foot = [], [], [], []
    tick_prev, at_cap, ticked = None, 0.0, 0.0
    for line in text.splitlines():
        if (m := R_BUILD.search(line)): r['commit'], r['chain'], r['profile'] = m.groups()
        if (m := R_TIMING.search(line)):
            r['windows'] += 1
            for name, p50, p95, _mx, _n in R_TITEM.findall(m.group(2)):
                t.setdefault(name.strip(), ([], []))
                t[name.strip()][0].append(float(p50)); t[name.strip()][1].append(float(p95))
        if (m := R_TICK.search(line)):
            r['ticks'] += 1
            at, body = float(m.group(1)), m.group(3)
            if (w := R_WATTS.search(body)): watts.append(float(w.group(1)))
            if (f := R_FPS.search(body)): fps.append(float(f.group(1)))
            if tick_prev is not None and at > tick_prev:
                span = at - tick_prev; ticked += span
                c = R_PCLOCK.search(body)
                if c and c.group(1) and float(c.group(1)) <= cap_ghz: at_cap += span
            tick_prev = at
        if (m := R_DETAIL.search(line)): detail.append(float(m.group(1)))
        for m in R_FOOT.finditer(line): foot.append(float(m.group(1)))
        if R_MEMWARN.search(line): r['mem_warnings'] += 1
        if (m := R_THERMAL.search(line)): r['thermal_max'] = max(r['thermal_max'], int(m.group(1)))
        if R_STALL.search(line): r['stalls'] += 1
        if R_CRASH.search(line): r['crashed'] = True
    pick = lambda name, k: med(t[name][k]) if name in t else None
    r.update(fps=med(fps), frame_p50=pick('frame time', 0), frame_p95=pick('frame time', 1), gpu_p50=pick('GPU', 0), gpu_p95=pick('GPU', 1),
             replay_p50=pick('translation layer recording', 0), replay_cpu_ms=med(detail), cpu_w=med(watts),
             at_cap_share=round(at_cap / ticked, 3) if ticked else None, footprint_max_mb=max(foot) if foot else None)
    return r


COLS = [('profile', 'Profile'), ('fps', 'fps'), ('frame_p50', 'Frame p50'), ('frame_p95', 'Frame p95'), ('gpu_p50', 'GPU p50'), ('gpu_p95', 'GPU p95'),
        ('replay_p50', 'Replay p50'), ('replay_cpu_ms', 'Replay CPU'), ('cpu_w', 'CPU W'), ('at_cap_share', 'At cap'), ('footprint_max_mb', 'Peak MB'),
        ('mem_warnings', 'Mem warn'), ('thermal_max', 'Thermal'), ('stalls', 'Stalls'), ('crashed', 'Crash')]


def table(rows):
    out = ['| Log | ' + ' | '.join(h for _, h in COLS) + ' |', '|' + '---|' * (len(COLS) + 1)]
    for name, r in rows:
        cells = []
        for k, _ in COLS:
            v = r[k]
            cells.append('—' if v is None else ('yes' if v is True else '' if v is False else f'{v:.0%}' if k == 'at_cap_share' else str(v)))
        out.append(f'| {name} | ' + ' | '.join(cells) + ' |')
    return '\n'.join(out)


def logs_in(paths):
    for p in map(Path, paths):
        if p.is_dir(): yield from sorted(q for q in p.rglob('*') if q.is_file() and q.suffix in ('.txt', '.log'))
        else: yield p


def main(argv):
    if not argv or argv[0] in ('-h', '--help'):
        print(__doc__); return 0
    cap = 1.5
    if '--cap-ghz' in argv:
        i = argv.index('--cap-ghz'); cap = float(argv[i + 1]); argv = argv[:i] + argv[i + 2:]
    as_json = '--json' in argv
    rows = [(p.name, row(p.read_text(errors='replace'), cap)) for p in logs_in([a for a in argv if a != '--json'])]
    print(json.dumps({n: r for n, r in rows}, indent=1) if as_json else table(rows))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
