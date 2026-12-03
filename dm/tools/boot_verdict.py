#!/usr/bin/env python3
"""How far a game got in one boot, from its host log (the Mac host's output or an iPhone's log.txt), and what stopped it: the first step of
the X3.0 onboarding pipeline (Track G). Reads only the log; no game file is needed or read.

  boot_verdict.py <log> [--json]              one verdict
  boot_verdict.py --tally <log or folder>...   the missing pieces across many boots, the ones that block the most games first

Verdicts, from least to most: no-log, crashed (before any frame), stalled (before any frame), started (no frame yet, still running),
frames (drew frames), menu (the game reported a menu), playing (the game reported play). A crash or stall after frames keeps the
furthest stage and is noted. The "first missing piece" is the first import, NVN function or SVC the host does not implement that the game
called before it stopped (UNIMPL, "[RED] NVN unimplemented function called", "[RED] svc GetInfo: unimplemented info type"), else the
last red line before the crash or stall."""
import json, re, sys
from pathlib import Path

ORDER = ['no-log', 'crashed', 'stalled', 'started', 'frames', 'menu', 'playing']

R_UNIMPL = re.compile(r'\bUNIMPL (\S+)')
R_NVN = re.compile(r'\[RED\] NVN unimplemented function called: (\S+)')
R_SVC = re.compile(r'\[RED\] svc GetInfo: unimplemented info type (\d+)')
R_CRASH = re.compile(r'\[dm\] CRASH sig=(\d+) addr=(\S+) pc=(\S+)')
R_STALL = re.compile(r'\[RED\] stall: no present for')
R_FRAMES = re.compile(r'\[nvn\] timing up to frame (\d+)')
R_STATE = re.compile(r'\[state\] screen: (\w+)')
R_RED = re.compile(r'\[RED\] (.*)')
R_BUILD = re.compile(r'\[dm\] build: commit (\S+), shader chain (\S+), profile (\S+)')


def verdict(text):
    """The verdict of one log's text: a dict with stage, frames, missing (in call order, each once), the first missing piece,
    crash / stall facts, the profile and build the log names, and the red lines just before the stop."""
    v = {'stage': 'no-log', 'frames': 0, 'missing': [], 'first_missing': None, 'crash': None, 'stalled': False, 'profile': None,
         'commit': None, 'chain': None, 'reds_before_stop': []}
    if not text.strip():
        return v
    v['stage'] = 'started'
    reds, stopped = [], False
    for line in text.splitlines():
        if (m := R_BUILD.search(line)):
            v['commit'], v['chain'], v['profile'] = m.groups()
        for rx, kind in ((R_UNIMPL, 'import'), (R_NVN, 'nvn'), (R_SVC, 'svc info')):
            if (m := rx.search(line)):
                piece = f'{kind} {m.group(1)}'
                if piece not in v['missing']:
                    v['missing'].append(piece)
        if (m := R_FRAMES.search(line)):
            v['frames'] = max(v['frames'], int(m.group(1)))
        if (m := R_STATE.search(line)):
            s = m.group(1).lower()
            if s in ('menu', 'playing') and ORDER.index(s) > ORDER.index(v['stage']):
                v['stage'] = s
        if (m := R_CRASH.search(line)) and not stopped:
            v['crash'] = {'signal': int(m.group(1)), 'addr': m.group(2), 'pc': m.group(3)}
            v['reds_before_stop'] = reds[-3:]; stopped = True
        if R_STALL.search(line) and not stopped:
            v['stalled'] = True
            v['reds_before_stop'] = reds[-3:]; stopped = True
        if (m := R_RED.search(line)):
            reds.append(m.group(1).strip())
    if v['frames'] and ORDER.index(v['stage']) < ORDER.index('frames'):
        v['stage'] = 'frames'
    if v['stage'] == 'started':   # no frame and no menu or play: what stopped it
        if v['crash']: v['stage'] = 'crashed'
        elif v['stalled']: v['stage'] = 'stalled'
    v['first_missing'] = v['missing'][0] if v['missing'] else (v['reds_before_stop'][-1] if v['reds_before_stop'] else None)
    return v


def summary(v, name=''):
    head = f'{name}: ' if name else ''
    s = f"{head}{v['stage']}"
    if v['frames']: s += f", {v['frames']} frames"
    if v['crash']: s += f", crashed at {v['crash']['pc']} (signal {v['crash']['signal']})"
    if v['stalled']: s += ', stalled'
    if v['first_missing']: s += f"; first missing: {v['first_missing']}"
    return s


def logs_in(paths):
    for p in map(Path, paths):
        if p.is_dir(): yield from sorted(q for q in p.rglob('*') if q.is_file() and q.suffix in ('.txt', '.log'))
        else: yield p


def tally(paths):
    """(stage counts, [(piece, games it blocks first, games that call it)]) over the logs, most-blocking first"""
    stages, first, calls = {}, {}, {}
    for p in logs_in(paths):
        v = verdict(p.read_text(errors='replace'))
        stages[v['stage']] = stages.get(v['stage'], 0) + 1
        key = v['profile'] or p.stem
        if v['missing'] and ORDER.index(v['stage']) < ORDER.index('playing'):
            first.setdefault(v['missing'][0], set()).add(key)
        for piece in v['missing']:
            calls.setdefault(piece, set()).add(key)
    rows = sorted(((piece, len(first.get(piece, ())), len(games)) for piece, games in calls.items()), key=lambda r: (-r[1], -r[2], r[0]))
    return stages, rows


def main(argv):
    if not argv or argv[0] in ('-h', '--help'):
        print(__doc__); return 0
    if argv[0] == '--tally':
        stages, rows = tally(argv[1:])
        print('stages: ' + ', '.join(f'{s} {stages[s]}' for s in ORDER if s in stages))
        for piece, blocks, games in rows:
            print(f'{blocks:4d} blocked first  {games:4d} games  {piece}')
        return 0
    v = verdict(Path(argv[0]).read_text(errors='replace'))
    print(json.dumps(v, indent=1) if '--json' in argv else summary(v, Path(argv[0]).name))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
