#!/usr/bin/env python3
"""Onboard a game (X3.0 Track G): build it for this Mac, boot it headless for a while, and say how far it got and what stopped it.

  python3 scripts/onboard.py <game> [--keys prod.keys] [--secs 120] [--all-shaders] [--out DIR] [-- <build script options>]

<game> is what build_ipa_from_nsp.py takes: a folder of the game's .nsp/.xci files (with its update and DLC), a dump folder, or a .nup/.nx
file. A game with no profile gets the survey and a provisional profile from the build script as usual. Steps:
  1. build_ipa_from_nsp.py --platform mac (with --seen-shaders unless --all-shaders: a first verdict in minutes, not hours; a shader the
     fast build lacks is a red line in the log and its draw goes without it);
  2. the run command the build prints, without a window or sound (DM_WINDOW / DM_AUDIO left out), for --secs seconds, its output in
     <out>/boot.log, then a graceful stop;
  3. dm/tools/boot_verdict.py on that log: <out>/verdict.json and one summary line (stage, frames, first missing piece).
<out> defaults to <game's folder>/onboard. Nothing leaves this Mac. Run --tally on many <out> folders with boot_verdict.py --tally."""
import argparse, json, os, re, signal, subprocess, sys, time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / 'dm/tools'))
import boot_verdict  # noqa: E402

RUN_LEAD = 'done: the game runs on the Mac with this command'
SHADER_MISSING = re.compile(r'\[RED\] (?:shader ([0-9a-f]{16}) \([^)]*\) failed to load:|failed to load shader ([0-9a-f]{16})_b:)')   # as the build script's (a shader the library lacks)


def run_command_from(lines):
    """The run command the build printed (the line after its 'done: the game runs on the Mac' message), from its JSON progress lines
    or plain text; None when the build printed none"""
    texts = []
    for raw in lines:
        raw = raw.rstrip('\n')
        try:
            o = json.loads(raw)
            texts.append((o.get('text') or o.get('msg') or o.get('message') or '') if isinstance(o, dict) else raw)
        except ValueError:
            texts.append(raw)
    for i, t in enumerate(texts):
        if RUN_LEAD in t:
            for nxt in texts[i + 1:]:
                if nxt.strip().startswith('cd '):
                    return nxt.strip()
    return None


def headless(cmd):
    """The run command without a window or sound: its DM_WINDOW and DM_AUDIO assignments left out (the host then runs headless and silent,
    as the build script's own boots do); the rest, a pipe to tee included, as the build printed it"""
    return re.sub(r'\s*\bDM_(?:WINDOW|AUDIO)=\S+', '', cmd)


def boot(cmd, log, secs):
    """Run cmd for secs seconds (or until it exits) with its output in log; SIGTERM (the host's graceful stop), a kill 5 s later.
    Returns the exit code, None when it was still running"""
    t0 = time.time()
    with open(log, 'w') as f:
        p = subprocess.Popen(['/bin/zsh', '-c', cmd], stdout=f, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            while p.poll() is None and time.time() - t0 < secs: time.sleep(0.5)
        finally:
            rc = p.poll()
            if rc is None:
                os.killpg(p.pid, signal.SIGTERM)
                try: p.wait(5)
                except subprocess.TimeoutExpired: os.killpg(p.pid, signal.SIGKILL); p.wait()
    return rc


def main(argv=None):
    ap = argparse.ArgumentParser(description='Onboard a game: build it for this Mac, boot it headless, and say how far it got')
    ap.add_argument('game'); ap.add_argument('--keys'); ap.add_argument('--secs', type=float, default=120)
    ap.add_argument('--rounds', type=int, default=3, help='fast mode: build-and-boot rounds, each adding the shaders the last boot asked for (default 3)')
    ap.add_argument('--all-shaders', action='store_true', help='build every shader (hours for a new game) instead of the fast build')
    ap.add_argument('--out', help='where boot.log, build.log and verdict.json go (default: <game folder>/onboard)')
    ap.add_argument('rest', nargs='*', help='options passed on to build_ipa_from_nsp.py (after --)')
    a = ap.parse_args(argv)
    game = Path(a.game).expanduser().resolve()
    out = Path(a.out).expanduser() if a.out else (game if game.is_dir() else game.parent) / 'onboard'
    out.mkdir(parents=True, exist_ok=True)
    build = [sys.executable, str(REPO / 'scripts/build_ipa_from_nsp.py'), str(game), '--platform', 'mac', '--progress', 'lines']
    if a.keys: build += ['-k', a.keys]
    if not a.all_shaders: build += ['--seen-shaders', '--onboard']
    build += a.rest
    v = None
    for r in range(1, a.rounds + 1):
        tag = f'round {r}/{a.rounds}'
        print(f'onboard: {tag}: building for this Mac ({"every shader" if a.all_shaders else "fast: the shaders earlier rounds saw asked for"}); log {out / f"build{r}.log"}')
        with open(out / f'build{r}.log', 'w') as f:
            rc = subprocess.run(build, stdout=f, stderr=subprocess.STDOUT, cwd=REPO).returncode
        cmd = run_command_from((out / f'build{r}.log').read_text(errors='replace').splitlines())
        if rc != 0 or not cmd:
            tail = (out / f'build{r}.log').read_text(errors='replace').splitlines()[-8:]
            v = {'stage': 'build-failed', 'round': r, 'build_exit': rc, 'first_missing': None, 'build_tail': tail}
            (out / 'verdict.json').write_text(json.dumps(v, indent=1) + '\n')
            print(f'onboard: {tag}: the build stopped (exit {rc}); last lines:\n' + '\n'.join(tail))
            return 1
        print(f'onboard: {tag}: booting headless for {a.secs:.0f} s; log {out / f"boot{r}.log"}')
        brc = boot(headless(cmd), out / f'boot{r}.log', a.secs)
        v = boot_verdict.verdict((out / f'boot{r}.log').read_text(errors='replace'))
        v.update(round=r, host_exit=brc, secs=a.secs, fast_shaders=not a.all_shaders)
        print('onboard: ' + tag + ': ' + boot_verdict.summary(v, game.name))
        if a.all_shaders or v['stage'] == 'playing' or not SHADER_MISSING.search((out / f'boot{r}.log').read_text(errors='replace')):
            break   # every shader built, or nothing more the next round would add
    (out / 'verdict.json').write_text(json.dumps(v, indent=1) + '\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
