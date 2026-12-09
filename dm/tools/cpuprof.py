#!/usr/bin/env python3
"""Record, inspect, and A/B-compare CPU profiles via Apple's xctrace (Instruments CLI).

Follows Apple's xctrace 27.x workflow (toc -> list tracks -> show --format json/markdown),
supporting Time Profiler, CPU Profiler, Processor Trace (M4+/A18+), CPU Counters, and System Trace.

  cpuprof.py record --attach dmhost --time-limit 10s -o run.trace [--template 'Processor Trace'] [--dsym dm/host/dmhost.dSYM]
  cpuprof.py record --template 'Time Profiler' --time-limit 10s -o run.trace -- ./dmhost ...
  cpuprof.py show run.trace [--process dmhost] [--top 25] [--threads] [--heaviest] [--json-out run.json]
  cpuprof.py diff base.trace head.trace [--process dmhost] [--top 25]
  cpuprof.py diff base.json head.json [--top 25]
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

INT_DURATION = re.compile(r'^\d+(?:ns|us|ms|s|m|h)?$')
TOC_DETAIL = re.compile(r'[├└]──\s+\[(calltree|summary|list|object-graph)\]\s+(.+?)(?:\s+\(schema:\s*([^)]+)\))?$')
CALLTREE_PREF = ('Time Profiler', 'CPU Profiler', 'Processor Trace', 'CPU Counters', 'System Trace')


def _validate_time(val: str | None, flag: str) -> str | None:
    if val is None:
        return None
    if not INT_DURATION.fullmatch(val.strip()):
        sys.exit(f'cpuprof: {flag} expects an integer duration like 10s, 500ms, or 2000us (got {val!r})')
    return val.strip()


def _run(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    r = subprocess.run(cmd, capture_output=True, text=True)
    if check and r.returncode != 0:
        err = (r.stderr or r.stdout or '').strip()
        sys.exit(f'cpuprof: {" ".join(cmd[:4])} failed (exit {r.returncode}):\n{err[:1000]}')
    return r


def parse_toc(text: str) -> tuple[dict[str, list[tuple[str, str, str]]], dict[str, list[tuple[str, str, str]]]]:
    """Parse `xctrace toc` output into (instrument_tracks, dynamic_prototypes).

    Each value is a list of (kind, detail_title, schema) tuples.
    """
    inst: dict[str, list[tuple[str, str, str]]] = {}
    dyn: dict[str, list[tuple[str, str, str]]] = {}
    target = inst
    cur_track: str | None = None
    for raw in text.splitlines():
        line = raw.rstrip()
        if not line:
            continue
        if line.strip().lower().startswith('details for dynamic tracks'):
            target = dyn
            cur_track = None
            continue
        if line.lstrip().startswith('focus:'):
            continue
        m = TOC_DETAIL.search(line)
        if m and cur_track is not None:
            target.setdefault(cur_track, []).append((m.group(1), m.group(2).strip(), (m.group(3) or '').strip()))
            continue
        if not line[0].isspace() and not line.startswith(('├', '└', '│')):
            cur_track = line.strip()
            target.setdefault(cur_track, [])
    return inst, dyn


def pick_calltree(inst: dict[str, list[tuple[str, str, str]]],
                  dyn: dict[str, list[tuple[str, str, str]]],
                  track_override: str | None = None,
                  detail_override: str | None = None) -> tuple[str, str]:
    """Select the primary (track, calltree_detail) pair from parsed TOC."""
    if track_override and detail_override:
        return track_override, detail_override
    if track_override:
        for src in (inst, dyn):
            for kind, title, _ in src.get(track_override, ()):
                if kind == 'calltree':
                    return track_override, title
        return track_override, detail_override or 'Profile'
    for pref in CALLTREE_PREF:
        for track, details in inst.items():
            if track.lower() == pref.lower():
                for kind, title, _ in details:
                    if kind == 'calltree':
                        return track, detail_override or title
    for track, details in inst.items():
        for kind, title, _ in details:
            if kind == 'calltree':
                return track, detail_override or title
    for track, details in dyn.items():
        for kind, title, _ in details:
            if kind == 'calltree':
                return track, detail_override or title
    sys.exit('cpuprof: no calltree detail found in trace table of contents')


def list_dynamic_tracks(trace: str, proto: str, run: str | None = None) -> list[str]:
    cmd = ['xctrace', 'list', 'tracks', '--input', trace, '--type', proto]
    if run:
        cmd += ['--run', run]
    r = _run(cmd, check=False)
    if r.returncode != 0:
        return []
    return [ln.strip() for ln in r.stdout.splitlines() if ln.strip() and not ln.startswith('==')]


def _numeric_cell(cell: object) -> float:
    if isinstance(cell, (int, float)):
        return float(cell)
    if isinstance(cell, dict):
        for k in ('value', 'raw', 'numeric', 'weight'):
            v = cell.get(k)
            if isinstance(v, (int, float)):
                return float(v)
        cell = cell.get('formatted') or cell.get('display') or ''
    if isinstance(cell, str):
        s = cell.strip()
        m = re.match(r'^([+-]?\d+(?:\.\d+)?)\s*(ns|us|µs|ms|s|%|k|M|G)?', s)
        if not m:
            return 0.0
        val = float(m.group(1))
        unit = m.group(2) or ''
        scale = {'ns': 1e-6, 'us': 1e-3, 'µs': 1e-3, 'ms': 1.0, 's': 1000.0, 'k': 1e3, 'M': 1e6, 'G': 1e9}.get(unit, 1.0)
        return val * scale
    return 0.0


def _text_cell(cell: object) -> str:
    if isinstance(cell, dict):
        for k in ('formatted', 'display', 'name', 'symbol', 'value'):
            if k in cell and cell[k] is not None:
                return str(cell[k])
        return json.dumps(cell)
    return '' if cell is None else str(cell)


def parse_calltree_json(data: dict) -> dict:
    """Normalize `xctrace show --calltree ... --top-functions --format json` output."""
    cols = data.get('columns') or []
    col_names = [c.get('title') or c.get('name') or '' if isinstance(c, dict) else str(c) for c in cols]
    col_units = [c.get('unit') or '' if isinstance(c, dict) else '' for c in cols]

    def _find_col(*needles: str, exclude: tuple[str, ...] = ()) -> int | None:
        for i, name in enumerate(col_names):
            lo = name.lower()
            if any(x in lo for x in exclude):
                continue
            if any(n in lo for n in needles):
                return i
        return None

    sym_i = _find_col('symbol')
    lib_i = _find_col('library')
    self_i = _find_col('self')
    tot_i = _find_col('weight', 'cycles', 'duration', 'time', 'samples', exclude=('self', '%', 'percent'))
    if tot_i is None:
        tot_i = _find_col('total', exclude=('self', '%'))
    pct_i = _find_col('self %', 'percent', '%')

    rows_raw = data.get('rows') or data.get('nodes') or []
    entries = []
    for row in rows_raw:
        if isinstance(row, dict):
            cells = row.get('cells') or row.get('values') or []
        elif isinstance(row, list):
            cells = row
        else:
            continue
        if not cells:
            continue
        sym = _text_cell(cells[sym_i]) if sym_i is not None and sym_i < len(cells) else _text_cell(cells[-1])
        lib = _text_cell(cells[lib_i]) if lib_i is not None and lib_i < len(cells) else ''
        tot = _numeric_cell(cells[tot_i]) if tot_i is not None and tot_i < len(cells) else 0.0
        slf = _numeric_cell(cells[self_i]) if self_i is not None and self_i < len(cells) else 0.0
        pct = _numeric_cell(cells[pct_i]) if pct_i is not None and pct_i < len(cells) else 0.0
        entries.append({'symbol': sym.strip(), 'library': lib.strip(), 'total': tot, 'self': slf, 'pct': pct})

    unit = col_units[tot_i] if tot_i is not None and tot_i < len(col_units) else ''
    metric = col_names[tot_i] if tot_i is not None and tot_i < len(col_names) else 'Weight'
    return {'metric': metric, 'unit': unit, 'columns': col_names, 'functions': entries}


def parse_calltree_markdown(text: str) -> dict:
    """Fallback parser for `xctrace show --calltree ... --top-functions --format markdown`."""
    lines = [ln.strip() for ln in text.splitlines() if ln.strip().startswith('|')]
    if len(lines) < 3:
        return {'metric': 'Weight', 'unit': '', 'columns': [], 'functions': []}
    headers = [h.strip() for h in lines[0].strip('|').split('|')]
    lo = [h.lower() for h in headers]

    def _idx(*needles: str, exclude: tuple[str, ...] = ()) -> int | None:
        for i, h in enumerate(lo):
            if any(x in h for x in exclude):
                continue
            if any(n in h for n in needles):
                return i
        return None

    sym_i = _idx('symbol')
    lib_i = _idx('library')
    self_i = _idx('self', exclude=('%', 'percent'))
    tot_i = _idx('weight', 'cycles', 'duration', 'time', 'samples', exclude=('self', '%', 'percent'))
    entries = []
    for ln in lines[2:]:
        cells = [c.strip() for c in ln.strip('|').split('|')]
        if len(cells) < len(headers):
            continue
        sym = cells[sym_i] if sym_i is not None else cells[-1]
        lib = cells[lib_i] if lib_i is not None else ''
        tot = _numeric_cell(cells[tot_i]) if tot_i is not None else 0.0
        slf = _numeric_cell(cells[self_i]) if self_i is not None else 0.0
        entries.append({'symbol': sym, 'library': lib, 'total': tot, 'self': slf, 'pct': 0.0})
    metric = headers[tot_i] if tot_i is not None else 'Weight'
    return {'metric': metric, 'unit': '', 'columns': headers, 'functions': entries}


def _show_calltree(trace: str, track: str, detail: str, top_functions: bool = True,
                   run: str | None = None, time_start: str | None = None, duration: str | None = None,
                   include_source: bool = False) -> dict:
    base = ['xctrace', 'show', '--input', trace, '--track', track, '--calltree', detail,
            '--arrange-columns', 'Library Name|...']
    if top_functions:
        base.append('--top-functions')
    if include_source:
        base.append('--include-source-info')
    if run:
        base += ['--run', run]
    if time_start:
        base += ['--time-start', time_start]
    if duration:
        base += ['--duration', duration]

    r = _run(base + ['--format', 'json'], check=False)
    if r.returncode == 0 and r.stdout.strip().startswith('{'):
        try:
            parsed = parse_calltree_json(json.loads(r.stdout))
            if parsed['functions']:
                return parsed
        except json.JSONDecodeError:
            pass
    r2 = _run(base + ['--format', 'markdown'])
    return parse_calltree_markdown(r2.stdout)


def summarize_trace(trace: str, process: str | None = None, track_override: str | None = None,
                    detail_override: str | None = None, run: str | None = None,
                    time_start: str | None = None, duration: str | None = None,
                    want_threads: bool = False, include_source: bool = False) -> dict:
    toc_cmd = ['xctrace', 'toc', '--input', trace]
    if run:
        toc_cmd += ['--run', run]
    inst, dyn = parse_toc(_run(toc_cmd).stdout)
    track, detail = pick_calltree(inst, dyn, track_override, detail_override)

    matched_proc: str | None = None
    if process and not track_override:
        procs = list_dynamic_tracks(trace, 'Process', run)
        hits = [p for p in procs if process.lower() in p.lower()]
        if hits:
            matched_proc = hits[0]
            # Check if Process dynamic track exposes a calltree detail.
            proc_details = dyn.get('Process', [])
            proc_ct = [t for k, t, _ in proc_details if k == 'calltree']
            if proc_ct:
                track, detail = matched_proc, detail_override or proc_ct[0]

    summary = _show_calltree(trace, track, detail, top_functions=True, run=run,
                             time_start=time_start, duration=duration, include_source=include_source)
    summary['trace'] = str(trace)
    summary['track'] = track
    summary['detail'] = detail

    threads_out = []
    if want_threads:
        thread_tracks = list_dynamic_tracks(trace, 'Process/Thread', run)
        prefix = (matched_proc + '/') if matched_proc else (process or '')
        if prefix:
            thread_tracks = [t for t in thread_tracks if prefix.lower() in t.lower()]
        th_details = dyn.get('Process / Thread') or dyn.get('Process/Thread') or []
        th_ct = [t for k, t, _ in th_details if k == 'calltree']
        tdetail = detail_override or (th_ct[0] if th_ct else detail)
        for tt in thread_tracks[:32]:
            res = _show_calltree(trace, tt, tdetail, top_functions=True, run=run, time_start=time_start, duration=duration)
            total_self = sum(f['self'] for f in res['functions'])
            top_fn = max(res['functions'], key=lambda f: f['self'], default=None)
            threads_out.append({
                'thread': tt.split('/', 1)[-1],
                'total_self': total_self,
                'top_symbol': top_fn['symbol'] if top_fn else '',
                'top_self': top_fn['self'] if top_fn else 0.0,
            })
        threads_out.sort(key=lambda x: x['total_self'], reverse=True)
    summary['threads'] = threads_out
    return summary


def print_summary(summary: dict, top: int = 25, sort_by: str = 'self') -> None:
    metric = summary.get('metric', 'Weight')
    unit = summary.get('unit', '')
    u = f' ({unit})' if unit else ''
    print(f"cpuprof: {summary.get('trace', '')} | track: {summary.get('track', '')} | detail: {summary.get('detail', '')}")
    funcs = list(summary.get('functions', []))
    key = 'self' if sort_by == 'self' else 'total'
    funcs.sort(key=lambda f: (f[key], f['total']), reverse=True)
    tot_self = sum(f['self'] for f in funcs) or 1.0
    print(f"{'Self' + u:>14}  {'Self%':>6}  {'Total' + u:>14}  {'Library':<24}  Symbol ({metric})")
    print('-' * 96)
    for f in funcs[:top]:
        pct = 100.0 * f['self'] / tot_self
        print(f"{f['self']:14.2f}  {pct:5.1f}%  {f['total']:14.2f}  {f['library'][:24]:<24}  {f['symbol']}")
    if summary.get('threads'):
        print('\nPer-thread CPU breakdown:')
        print(f"{'Self' + u:>14}  {'Share':>6}  {'Thread':<34}  Top Symbol")
        print('-' * 96)
        ttot = sum(t['total_self'] for t in summary['threads']) or 1.0
        for t in summary['threads']:
            pct = 100.0 * t['total_self'] / ttot
            print(f"{t['total_self']:14.2f}  {pct:5.1f}%  {t['thread'][:34]:<34}  {t['top_symbol']}")


def diff_summaries(base: dict, head: dict, top: int = 25, sort_by: str = 'self') -> list[dict]:
    """Compute per-symbol weight deltas between base and head summaries."""
    key = 'self' if sort_by == 'self' else 'total'
    bmap: dict[str, dict] = {}
    for f in base.get('functions', []):
        s = f['symbol']
        if s not in bmap or f[key] > bmap[s][key]:
            bmap[s] = f
    hmap: dict[str, dict] = {}
    for f in head.get('functions', []):
        s = f['symbol']
        if s not in hmap or f[key] > hmap[s][key]:
            hmap[s] = f
    rows = []
    for sym in set(bmap) | set(hmap):
        bv = bmap[sym][key] if sym in bmap else 0.0
        hv = hmap[sym][key] if sym in hmap else 0.0
        lib = (hmap.get(sym) or bmap.get(sym) or {}).get('library', '')
        delta = hv - bv
        pct = (100.0 * delta / bv) if bv > 0 else (100.0 if hv > 0 else 0.0)
        rows.append({'symbol': sym, 'library': lib, 'base': bv, 'head': hv, 'delta': delta, 'pct': pct})
    rows.sort(key=lambda r: abs(r['delta']), reverse=True)
    return rows[:top]


def print_diff(base: dict, head: dict, top: int = 25, sort_by: str = 'self') -> None:
    rows = diff_summaries(base, head, top=top, sort_by=sort_by)
    btot = sum(f[sort_by] for f in base.get('functions', []))
    htot = sum(f[sort_by] for f in head.get('functions', []))
    dp = (100.0 * (htot - btot) / btot) if btot > 0 else 0.0
    print(f"cpuprof diff ({sort_by}): {base.get('trace', 'base')} -> {head.get('trace', 'head')}")
    print(f"Total {sort_by}: {btot:.2f} -> {htot:.2f} ({htot - btot:+.2f}, {dp:+.1f}%)")
    print(f"{'Base':>12}  {'Head':>12}  {'Delta':>12}  {'Chg%':>7}  {'Library':<20}  Symbol")
    print('-' * 98)
    for r in rows:
        print(f"{r['base']:12.2f}  {r['head']:12.2f}  {r['delta']:+12.2f}  {r['pct']:+6.1f}%  {r['library'][:20]:<20}  {r['symbol']}")


def cmd_record(args: argparse.Namespace) -> int:
    tl = _validate_time(args.time_limit, '--time-limit')
    out = args.output or f"/tmp/cpuprof-{time.strftime('%Y%m%d-%H%M%S')}.trace"
    cmd = ['xctrace', 'record', '--template', args.template, '--output', out, '--no-prompt']
    if tl:
        cmd += ['--time-limit', tl]
    if args.device:
        cmd += ['--device', args.device]
    if args.attach:
        cmd += ['--attach', args.attach]
    elif args.all_processes:
        cmd.append('--all-processes')
    elif args.launch_cmd:
        lcmd = args.launch_cmd[1:] if args.launch_cmd[0] == '--' else args.launch_cmd
        cmd += ['--launch', '--', *lcmd]
    else:
        sys.exit('cpuprof record: specify --attach <pid|name>, --all-processes, or -- <command ...>')

    print(f'cpuprof: recording ({args.template}, {tl or "unbounded"}) -> {out}')
    _run(cmd)
    if args.dsym:
        print(f'cpuprof: symbolicating with {args.dsym}')
        _run(['xctrace', 'symbolicate', '--input', out, '--dsym', args.dsym])
    if args.no_show:
        return 0
    proc = args.process or (args.attach if args.attach and not args.attach.isdigit() else None)
    summary = summarize_trace(out, process=proc, want_threads=args.threads)
    print_summary(summary, top=args.top, sort_by=args.sort)
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(summary, indent=2) + '\n')
    return 0


def cmd_show(args: argparse.Namespace) -> int:
    ts = _validate_time(args.time_start, '--time-start')
    dur = _validate_time(args.duration, '--duration')
    if args.source:
        toc_inst, toc_dyn = parse_toc(_run(['xctrace', 'toc', '--input', args.trace]).stdout)
        track, detail = pick_calltree(toc_inst, toc_dyn, args.track, args.detail)
        cmd = ['xctrace', 'show', '--input', args.trace, '--track', track, '--calltree', detail,
               '--source', args.source, '--source-mode', args.source_mode]
        if args.run:
            cmd += ['--run', args.run]
        print(_run(cmd).stdout, end='')
        return 0
    if args.heaviest:
        toc_inst, toc_dyn = parse_toc(_run(['xctrace', 'toc', '--input', args.trace]).stdout)
        track, detail = pick_calltree(toc_inst, toc_dyn, args.track, args.detail)
        cmd = ['xctrace', 'show', '--input', args.trace, '--track', track, '--calltree', detail,
               '--format', 'markdown', '--arrange-columns', 'Library Name|...']
        if args.run:
            cmd += ['--run', args.run]
        if ts:
            cmd += ['--time-start', ts]
        if dur:
            cmd += ['--duration', dur]
        out = _run(cmd).stdout
        for i, ln in enumerate(out.splitlines()):
            if i < 2 or '|*|' in ln or '| * |' in ln:
                print(ln)
        return 0
    summary = summarize_trace(args.trace, process=args.process, track_override=args.track,
                              detail_override=args.detail, run=args.run, time_start=ts, duration=dur,
                              want_threads=args.threads, include_source=args.include_source)
    print_summary(summary, top=args.top, sort_by=args.sort)
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(summary, indent=2) + '\n')
    return 0


def _load_summary(path: str, process: str | None, run: str | None) -> dict:
    p = Path(path)
    if p.suffix.lower() == '.json' and p.is_file():
        return json.loads(p.read_text())
    return summarize_trace(path, process=process, run=run)


def cmd_diff(args: argparse.Namespace) -> int:
    base = _load_summary(args.base, args.process, args.run)
    head = _load_summary(args.head, args.process, args.run)
    print_diff(base, head, top=args.top, sort_by=args.sort)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=(__doc__ or '').splitlines()[0] if __doc__ else None)
    sub = ap.add_subparsers(dest='cmd', required=True)

    rec = sub.add_parser('record', help='record a new .trace with xctrace and summarize it')
    rec.add_argument('--template', default='Time Profiler', help='Instruments template (e.g. Time Profiler, Processor Trace, CPU Profiler, CPU Counters)')
    rec.add_argument('--time-limit', default='10s', help='integer duration such as 10s or 5000ms')
    rec.add_argument('-o', '--output', help='output .trace path')
    rec.add_argument('--device', help='target device name or UDID (default: local Mac)')
    rec.add_argument('--attach', help='process name or PID to attach to')
    rec.add_argument('--all-processes', action='store_true')
    rec.add_argument('--dsym', help='optional .dSYM path for post-record symbolication')
    rec.add_argument('--process', help='process filter when summarizing')
    rec.add_argument('--threads', action='store_true', help='include per-thread breakdown')
    rec.add_argument('--top', type=int, default=25)
    rec.add_argument('--sort', choices=('self', 'total'), default='self')
    rec.add_argument('--json-out', help='write normalized summary JSON for later diffing')
    rec.add_argument('--no-show', action='store_true', help='record only, skip summary')
    rec.add_argument('launch_cmd', nargs=argparse.REMAINDER, help='command to launch after --')
    rec.set_defaults(func=cmd_record)

    sh = sub.add_parser('show', help='inspect an existing .trace / .atrc file')
    sh.add_argument('trace')
    sh.add_argument('--process', help='filter to dynamic Process track matching substring')
    sh.add_argument('--track', help='explicit xctrace track path')
    sh.add_argument('--detail', help='explicit calltree detail name')
    sh.add_argument('--run', help='run number or label')
    sh.add_argument('--time-start', help='slice start (integer + unit, e.g. 2s)')
    sh.add_argument('--duration', help='slice duration (integer + unit, e.g. 5s)')
    sh.add_argument('--top', type=int, default=25)
    sh.add_argument('--sort', choices=('self', 'total'), default='self')
    sh.add_argument('--threads', action='store_true', help='include per-thread CPU breakdown')
    sh.add_argument('--heaviest', action='store_true', help='print heaviest stack trace only')
    sh.add_argument('--include-source', action='store_true', help='include source file:line in symbols')
    sh.add_argument('--source', help='annotate source/disassembly for a calltree node ID')
    sh.add_argument('--source-mode', choices=('source', 'disassembly', 'interleave'), default='interleave')
    sh.add_argument('--json-out', help='write normalized summary JSON for later diffing')
    sh.set_defaults(func=cmd_show)

    df = sub.add_parser('diff', help='A/B compare two .trace files or cpuprof JSON summaries')
    df.add_argument('base')
    df.add_argument('head')
    df.add_argument('--process', help='process filter when reading .trace inputs')
    df.add_argument('--run', help='run number or label when reading .trace inputs')
    df.add_argument('--top', type=int, default=25)
    df.add_argument('--sort', choices=('self', 'total'), default='self')
    df.set_defaults(func=cmd_diff)

    args = ap.parse_args()
    return args.func(args)


if __name__ == '__main__':
    os.environ.setdefault('LC_ALL', 'C')
    sys.exit(main())
