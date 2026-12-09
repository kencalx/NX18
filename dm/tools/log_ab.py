#!/usr/bin/env python3
"""Parse and A/B-compare NX 18 host run logs (Mac run log or iOS Documents/log.txt).

Extracts steady-state medians/means from the host's [nvn] power ticks, [nvn] power / threads /
big copies summaries, [waits] lines, [ab] phases, and [RED] counts so baseline vs. patch runs
can be compared side-by-side.

  log_ab.py run.txt [--min-frame 300] [--max-frame 3600] [--json-out run.json]
  log_ab.py base.txt head.txt [--min-frame 300] [--max-frame 3600]
"""
import argparse
import json
import re
import statistics
import sys
from pathlib import Path

RE_TICK = re.compile(
    r'\[nvn\] power tick at [\d.]+ s, frame (\d+): '
    r'CPU energy ([\d.]+) W; CPU ([\d.]+)%[^,]*, ([\d.]+)% of it on performance cores; '
    r'performance cores ([\d.]+) GHz, efficiency cores ([\d.]+) GHz; ([\d.]+) fps; '
    r'GPU about ([\d.]+) ms/s summed over command buffers, about ([\d.]+) ms/s as the union[^;]*; '
    r'acquiring thread demoted in (\d+) of (\d+) frames'
)
RE_POWER = re.compile(
    r'\[nvn\] power up to frame (\d+): '
    r'CPU energy ([\d.]+) W, ([\d.]+) mJ per frame \(([\d.]+) fps\); '
    r'CPU ([\d.]+)%[^,]*, ([\d.]+)% of it on performance cores; '
    r'wakeups ([\d.]+)/s \(out of platform idle ([\d.]+)\); '
    r'GPU ([\d.]+) ms/s busy[^;]*; thermal (\d+)'
)
RE_TIGHT = re.compile(r'([\d.]+) ms of CPU in tight runs')
RE_THREADS_HDR = re.compile(r'\[nvn\] threads up to frame (\d+):(.*)')
RE_HANDOFFS = re.compile(r'same-core handoffs ([\d.]+) \(([\d.]+) ms/s\): ([\d.]+) ended in a spin, ([\d.]+) woken, ([\d.]+) polls of 50')
RE_SPINNING = re.compile(r'spinning ([\d.]+) ms/s')
RE_ENC_WAKES = re.compile(r'encode thread wakes ([\d.]+)')
RE_EV_POLLS = re.compile(r'NVN queue event polls of 1 ms ([\d.]+)')
RE_GPU_BLOCK = re.compile(r'queue finishes and sync waits blocked for the GPU ([\d.]+)')
RE_CORE_ROLE = re.compile(r'(acquiring \(frame\) thread|replay|encode|present) ([\d.]+) / ([\d.]+) ms/s \(([\d.]+) mW\)')
RE_WAITS_HDR = re.compile(r'\[waits\] up to frame (\d+), per frame:(.*)')
RE_UBC_WAITS = re.compile(
    r'uniform copy waits by length <1 [µu]s ([\d.]+) / <2 ([\d.]+) / <5 ([\d.]+) / '
    r'<10 ([\d.]+) / <50 ([\d.]+) / <500 ([\d.]+) / more ([\d.]+) \(slept ([\d.]+)'
)
RE_BIG_COPIES = re.compile(r'\[nvn\] big copies up to frame (\d+):(.*)')
RE_BIG_SITE = re.compile(r'([a-z ]+?) (\d+), ([\d.]+) MB in ([\d.]+) ms \(([\d.]+) MB streamed\)')
RE_AB = re.compile(
    r'\[ab\] phase (\d+) (\S+): (\d+) frames, '
    r'GPU p50 ([\d.]+) / p90 ([\d.]+) / mean ([\d.]+) ms, '
    r'frame p50 ([\d.]+) / p90 ([\d.]+) / mean ([\d.]+) ms'
)

# (key, label, unit, higher_is_better: bool | None)
METRICS: list[tuple[str, str, str, bool | None]] = [
    ('fps', 'FPS (power windows)', 'fps', True),
    ('tick_fps', 'FPS (1s power ticks)', 'fps', True),
    ('cpu_w', 'CPU power', 'W', False),
    ('mj_per_frame', 'CPU energy / frame', 'mJ', False),
    ('cpu_pct', 'CPU utilization', '%', False),
    ('p_core_pct', 'P-core CPU share', '%', None),
    ('p_ghz', 'P-core clock (ticks)', 'GHz', None),
    ('e_ghz', 'E-core clock (ticks)', 'GHz', None),
    ('wakeups_s', 'Wakeups / s', '/s', False),
    ('idle_wakeups_s', 'Platform-idle wakeups / s', '/s', False),
    ('gpu_busy_ms_s', 'GPU busy (merged)', 'ms/s', False),
    ('thermal_max', 'Peak thermal state', '', False),
    ('tight_run_ms', 'CPU in tight yield runs', 'ms', False),
    ('handoffs_s', 'Same-core handoffs / s', '/s', False),
    ('spin_ms_s', 'Host spin time', 'ms/s', False),
    ('enc_wakes_s', 'Encode thread wakes / s', '/s', False),
    ('ev_polls_s', 'NVN 1ms event polls / s', '/s', False),
    ('gpu_block_s', 'GPU sync-wait blocks / s', '/s', False),
    ('role_frame_ms_s', 'Frame thread CPU', 'ms/s', False),
    ('role_replay_ms_s', 'Replay thread CPU', 'ms/s', False),
    ('role_encode_ms_s', 'Encode thread CPU', 'ms/s', False),
    ('role_present_ms_s', 'Present thread CPU', 'ms/s', False),
    ('role_replay_mw', 'Replay thread power', 'mW', False),
    ('role_encode_mw', 'Encode thread power', 'mW', False),
    ('ubc_waits_f', 'Uniform copy waits / frame', '/f', False),
    ('ubc_slept_f', 'Uniform copy sleeps / frame', '/f', False),
    ('big_copy_mb', 'Big copies MB / window', 'MB', None),
    ('big_copy_ms', 'Big copies time / window', 'ms', False),
    ('demoted_frames', 'Acquiring thread demoted', 'frames', False),
    ('red_lines', '[RED] log lines', '', False),
]


def _in_range(frame: int, min_frame: int | None, max_frame: int | None) -> bool:
    if min_frame is not None and frame < min_frame:
        return False
    if max_frame is not None and frame > max_frame:
        return False
    return True


def parse_log(text: str, min_frame: int | None = None, max_frame: int | None = None) -> dict:
    """Parse an NX 18 log text into per-metric sample lists and summary stats."""
    series: dict[str, list[float]] = {k: [] for k, _, _, _ in METRICS}
    demoted_total = 0
    red_count = 0
    ab_phases: dict[str, list[dict[str, float]]] = {}

    for line in text.splitlines():
        if '[RED]' in line:
            red_count += 1

        m = RE_TICK.search(line)
        if m:
            f = int(m.group(1))
            if _in_range(f, min_frame, max_frame):
                series['tick_fps'].append(float(m.group(7)))
                series['p_ghz'].append(float(m.group(5)))
                series['e_ghz'].append(float(m.group(6)))
                demoted_total += int(m.group(10))
            continue

        m = RE_POWER.search(line)
        if m:
            f = int(m.group(1))
            if _in_range(f, min_frame, max_frame):
                series['cpu_w'].append(float(m.group(2)))
                series['mj_per_frame'].append(float(m.group(3)))
                series['fps'].append(float(m.group(4)))
                series['cpu_pct'].append(float(m.group(5)))
                series['p_core_pct'].append(float(m.group(6)))
                series['wakeups_s'].append(float(m.group(7)))
                series['idle_wakeups_s'].append(float(m.group(8)))
                series['gpu_busy_ms_s'].append(float(m.group(9)))
                series['thermal_max'].append(float(m.group(10)))
                mt = RE_TIGHT.search(line)
                if mt:
                    series['tight_run_ms'].append(float(mt.group(1)))
            continue

        m = RE_THREADS_HDR.search(line)
        if m:
            f, rest = int(m.group(1)), m.group(2)
            if _in_range(f, min_frame, max_frame):
                mh = RE_HANDOFFS.search(rest)
                if mh:
                    series['handoffs_s'].append(float(mh.group(1)))
                ms = RE_SPINNING.search(rest)
                if ms:
                    series['spin_ms_s'].append(float(ms.group(1)))
                me = RE_ENC_WAKES.search(rest)
                if me:
                    series['enc_wakes_s'].append(float(me.group(1)))
                mp = RE_EV_POLLS.search(rest)
                if mp:
                    series['ev_polls_s'].append(float(mp.group(1)))
                mg = RE_GPU_BLOCK.search(rest)
                if mg:
                    series['gpu_block_s'].append(float(mg.group(1)))
                role_map = {
                    'acquiring (frame) thread': ('role_frame_ms_s', None),
                    'replay': ('role_replay_ms_s', 'role_replay_mw'),
                    'encode': ('role_encode_ms_s', 'role_encode_mw'),
                    'present': ('role_present_ms_s', None),
                }
                for rm in RE_CORE_ROLE.finditer(rest):
                    ms_key, mw_key = role_map[rm.group(1)]
                    series[ms_key].append(float(rm.group(2)) + float(rm.group(3)))
                    if mw_key:
                        series[mw_key].append(float(rm.group(4)))
            continue

        m = RE_WAITS_HDR.search(line)
        if m:
            f, rest = int(m.group(1)), m.group(2)
            if _in_range(f, min_frame, max_frame):
                mu = RE_UBC_WAITS.search(rest)
                if mu:
                    series['ubc_waits_f'].append(sum(float(mu.group(i)) for i in range(1, 8)))
                    series['ubc_slept_f'].append(float(mu.group(8)))
            continue

        m = RE_BIG_COPIES.search(line)
        if m:
            f, rest = int(m.group(1)), m.group(2)
            if _in_range(f, min_frame, max_frame):
                mb_sum, ms_sum = 0.0, 0.0
                for sm in RE_BIG_SITE.finditer(rest):
                    mb_sum += float(sm.group(3))
                    ms_sum += float(sm.group(4))
                if mb_sum > 0 or ms_sum > 0:
                    series['big_copy_mb'].append(mb_sum)
                    series['big_copy_ms'].append(ms_sum)
            continue

        m = RE_AB.search(line)
        if m:
            label = m.group(2)
            ab_phases.setdefault(label, []).append({
                'gpu_p50': float(m.group(4)), 'gpu_p90': float(m.group(5)), 'gpu_mean': float(m.group(6)),
                'frame_p50': float(m.group(7)), 'frame_p90': float(m.group(8)), 'frame_mean': float(m.group(9)),
            })

    summary: dict[str, dict[str, float]] = {}
    for k, _, _, _ in METRICS:
        vals = series[k]
        if k == 'demoted_frames':
            summary[k] = {'median': float(demoted_total), 'mean': float(demoted_total), 'n': float(len(series['tick_fps']))}
        elif k == 'red_lines':
            summary[k] = {'median': float(red_count), 'mean': float(red_count), 'n': 1.0}
        elif k == 'thermal_max' and vals:
            mx = max(vals)
            summary[k] = {'median': mx, 'mean': statistics.fmean(vals), 'n': float(len(vals))}
        elif vals:
            summary[k] = {'median': statistics.median(vals), 'mean': statistics.fmean(vals), 'n': float(len(vals))}

    return {'metrics': summary, 'ab_phases': ab_phases}


def _fmt(val: float, unit: str) -> str:
    if unit in ('frames', ''):
        return f'{val:.0f}' if abs(val - round(val)) < 1e-6 else f'{val:.2f}'
    return f'{val:.2f} {unit}'


def print_single(path: str, data: dict) -> None:
    print(f'log_ab: {path}')
    print(f"{'Metric':<30}  {'Median':>14}  {'Mean':>14}  {'Windows':>7}")
    print('-' * 72)
    m = data['metrics']
    for k, label, unit, _ in METRICS:
        if k not in m:
            continue
        r = m[k]
        print(f"{label:<30}  {_fmt(r['median'], unit):>14}  {_fmt(r['mean'], unit):>14}  {int(r['n']):7d}")
    if data['ab_phases']:
        print('\n[ab] phases:')
        for name, rows in data['ab_phases'].items():
            gp50 = statistics.median(x['gpu_p50'] for x in rows)
            fp50 = statistics.median(x['frame_p50'] for x in rows)
            fp90 = statistics.median(x['frame_p90'] for x in rows)
            print(f'  {name:<20} ({len(rows)} phases): GPU p50 {gp50:.2f} ms | frame p50 {fp50:.2f} ms / p90 {fp90:.2f} ms')


def print_compare(base_path: str, base: dict, head_path: str, head: dict) -> None:
    print(f'log_ab A/B: {base_path}  ->  {head_path}')
    print(f"{'Metric':<30}  {'Base':>14}  {'Head':>14}  {'Delta':>12}  {'Chg%':>8}  Status")
    print('-' * 94)
    bm, hm = base['metrics'], head['metrics']
    for k, label, unit, higher_better in METRICS:
        if k not in bm and k not in hm:
            continue
        bv = bm[k]['median'] if k in bm else 0.0
        hv = hm[k]['median'] if k in hm else 0.0
        delta = hv - bv
        pct = (100.0 * delta / bv) if bv != 0 else (0.0 if hv == 0 else 100.0)
        status = ''
        if higher_better is not None and abs(pct) >= 1.5 and abs(delta) > 1e-6:
            better = (delta > 0) if higher_better else (delta < 0)
            status = 'BETTER' if better else 'WORSE'
        dstr = f'{delta:+.2f}' if unit not in ('frames', '') or abs(delta - round(delta)) >= 1e-6 else f'{delta:+.0f}'
        print(f"{label:<30}  {_fmt(bv, unit):>14}  {_fmt(hv, unit):>14}  {dstr:>12}  {pct:+7.1f}%  {status}")


def main() -> int:
    ap = argparse.ArgumentParser(description=(__doc__ or '').splitlines()[0] if __doc__ else None)
    ap.add_argument('logs', nargs='+', help='one log file (summary) or two log files (base head A/B diff)')
    ap.add_argument('--min-frame', type=int, help='ignore windows before this frame (skip startup)')
    ap.add_argument('--max-frame', type=int, help='ignore windows after this frame')
    ap.add_argument('--json-out', help='write parsed summary JSON (single-log mode)')
    a = ap.parse_args()
    if len(a.logs) > 2:
        sys.exit('log_ab: pass one log (summary) or two logs (base head A/B comparison)')
    parsed = [parse_log(Path(p).read_text(errors='replace'), a.min_frame, a.max_frame) for p in a.logs]
    if len(parsed) == 1:
        print_single(a.logs[0], parsed[0])
        if a.json_out:
            Path(a.json_out).write_text(json.dumps(parsed[0], indent=2) + '\n')
    else:
        print_compare(a.logs[0], parsed[0], a.logs[1], parsed[1])
    return 0


if __name__ == '__main__':
    sys.exit(main())
