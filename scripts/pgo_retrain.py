#!/usr/bin/env python3
# The host's PGO profile retrained in one command (docs/development.md, PGO): the documented training of 2026-11-30, nothing new. On this Mac:
#   1. the instrumented host (NX18_PGO=gen make -C dm/host GAME=<id>), copied into the work folder;
#   2. Ocarina of Time played along the bench.py routes field-long and field-run (dm/games/0400486024DEC000/bench.tsv) from a copy of a save, one run each, the counts written
#      by the host at its exit (dm/host/pgo.c, LLVM_PROFILE_FILE into the work folder);
#   3. the synthetic training (dm/tools/pgo.py train: the replay and encode tests of dm/gfx/tests, no game files);
#   4. the play counts merged with the synthetic profile at weight 10 (so the paths only other games use stay warm beside play counts about 80 times larger);
#   5. the result written where the build reads it, dm/pgo/host.profdata, with its provenance in dm/pgo/host.provenance.json (source commit, date, toolchain, routes, weights,
#      sha256), then the staleness check (pgo.py check) and pgo.py show.
# The game files are only read: the build folder (the NSP script's, Mac or iOS: patched_v*, extract/, font/, shader/cache with the Mac library of this chain) is reached through
# <work>/<id>_build, a folder of links to its parts (bench.py takes the title ID from the folder name, and the host's DM_ROOT is then in <work>), every run writes into <work> (save copy, pipeline archive, logs), and the save folder given is copied, never changed. A play run whose start built its pipelines first (over 30 s to the
# first frame: a new archive) is run again and its counts dropped. No device step: the training
# is a Mac run. Nothing is committed: the script prints the git lines to run.
# Usage: python3 scripts/pgo_retrain.py --build <the game's build folder> --save <a save folder> --work <scratch folder> [--game <id>] [--routes field-long,field-run]
#          [--weight 10] [--msl <Mac shader library folder>] [--pso-archive <folder>] [--out dm/pgo/host.profdata] [--dry-run]
#   --dry-run prints the steps and checks the inputs without building or running anything. The work folder takes about 2 GB (instrumented host, test builds, run folders);
#   about 15 minutes in all (two game runs of 4 and 2.5 minutes, the synthetic training about 5).
import argparse, datetime, glob, importlib.util, json, os, re, shutil, subprocess, sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / 'dm/tools'))
import pgo

ROUTES = ('field-long', 'field-run')   # the documented play training (NX18-X2.0/pgo-oot-replay-2026-11-30.md)
WEIGHT = 10                           # the synthetic profile's weight in the merge
MIN_FREE_GB = 10
LATE_START = 30.0   # seconds to the first frame past which a play run was a start that built its pipelines first (see first_frame_s)


def fail(msg):
    print(f'pgo_retrain: {msg}', file=sys.stderr); sys.exit(1)


def say(msg):
    print(f'pgo_retrain: {msg}', flush=True)


def run(cmd, dry, **kw):
    print('  $ ' + ' '.join(map(str, cmd)), flush=True)
    if not dry: subprocess.run(list(map(str, cmd)), check=True, **kw)


def free_gb(path):
    p = Path(path)
    while not p.exists(): p = p.parent
    return shutil.disk_usage(p).free / 1e9


def first_frame_s(log):
    """Seconds from Play to the first frame of a run, from its log's start line (None without one). A start on a pipeline archive that lacks the prewarm lists' bases (a new
    archive folder, a new shader chain or system build) compiles them before the first frame: Ocarina of Time 209 s on 2026-12-02, so the whole field-long route ran over the
    progress screen and the title, and its counts were the pipeline compiles', not the play's. Such a run only warms the archive: main() drops its counts and runs the route again"""
    try: m = re.findall(r'start: first frame ([\d.]+) s after Play', Path(log).read_text(errors='replace'))
    except OSError: return None
    return float(m[-1]) if m else None


def toolchain():
    v = subprocess.run(['xcrun', 'clang', '--version'], capture_output=True, text=True).stdout.splitlines()
    x = subprocess.run(['xcodebuild', '-version'], capture_output=True, text=True).stdout.split()
    return (v[0] if v else '?') + (f' ({" ".join(x[:4])})' if x else '')


def main():
    ap = argparse.ArgumentParser(description='Retrain the host PGO profile from the documented training (see the comment at the top of this file).')
    ap.add_argument('--build', required=True, help="the game's build folder (read only)")
    ap.add_argument('--save', required=True, help='the save folder the routes start from (copied, never changed): for Ocarina of Time a save that loads into Kakariko')
    ap.add_argument('--work', required=True, help='a scratch folder for the instrumented host, the runs and the profiles')
    ap.add_argument('--game', default=pgo.TRAIN_GAME)
    ap.add_argument('--routes', default=','.join(ROUTES))
    ap.add_argument('--weight', type=int, default=WEIGHT, help='the synthetic profile\'s weight in the merge')
    ap.add_argument('--msl', help='the Mac shader library folder (default: the build folder\'s shader/cache)')
    ap.add_argument('--pso-archive', help='the pipeline archive folder (default <work>/pso_archive, shared by the runs)')
    ap.add_argument('--out', default=str(pgo.PROFILE))
    ap.add_argument('--dry-run', action='store_true')
    a = ap.parse_args()
    dry = a.dry_run
    build, save, work = Path(a.build).expanduser().resolve(), Path(a.save).expanduser().resolve(), Path(a.work).expanduser().resolve()
    gid = a.game.upper(); routes = [r for r in a.routes.split(',') if r]
    # Inputs first: everything a run needs, before 15 minutes go into it
    if not shutil.which('xcrun'): fail('needs Xcode (xcrun clang, llvm-profdata)')
    if not glob.glob(str(build / 'patched_v*')): fail(f'{build}: no rewritten modules (patched_v*): not a build folder of the NSP script')
    msl = Path(a.msl).expanduser().resolve() if a.msl else build / 'shader/cache'
    m = re.search(r'DMSH_CHAIN "([0-9a-f]+)"', (REPO / 'dm/gfx/nvn/dmsh_chain.h').read_text())
    if not m: fail('dm/gfx/nvn/dmsh_chain.h has no DMSH_CHAIN')
    assert m
    chain = m.group(1)
    if not (msl / f'b-{chain}.img').is_file() and not (msl / f'b-{chain}').is_dir():
        fail(f'{msl} has no Mac shader library of this chain (b-{chain}): rebuild the game\'s shaders for the Mac, or pass --msl')
    if not save.is_dir(): fail(f'no save folder {save}')
    spec = importlib.util.spec_from_file_location('bench', REPO / 'scripts/bench.py')
    assert spec and spec.loader
    bench = importlib.util.module_from_spec(spec); spec.loader.exec_module(bench)
    known = bench.routes(gid)
    for r in routes:
        if r not in known: fail(f'no route {r!r} in dm/games/{gid}/bench.tsv')
    if not dry and free_gb(work) < MIN_FREE_GB: fail(f'{work}: under {MIN_FREE_GB} GB free')
    if work.exists() and any(work.iterdir()) and not (work / '.pgo_retrain').exists(): fail(f'{work} is not empty and not a previous retrain folder: give a new one')
    say(f'{gid}, routes {", ".join(routes)}, synthetic weight {a.weight}; chain {chain}; work {work}' + (' (dry run)' if dry else ''))
    if not dry:
        work.mkdir(parents=True, exist_ok=True); (work / '.pgo_retrain').write_text('')
        for d in ('raw', 'runs', 'synthetic'): shutil.rmtree(work / d, ignore_errors=True)
        (work / 'raw').mkdir()
    head = subprocess.run(['git', '-C', REPO, 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip()
    dirty = bool(subprocess.run(['git', '-C', REPO, 'status', '--porcelain', '--', 'dm/host', 'dm/gfx'], capture_output=True, text=True).stdout.strip())

    say('1/5 the instrumented host (NX18_PGO=gen)')
    run(['make', '-s', '-C', REPO / 'dm/host', f'GAME={gid}', f'gen/{gid}/dmhost'], dry, env=dict(os.environ, NX18_PGO='gen'))
    host = work / 'dmhost-gen'
    if not dry: shutil.copy2(REPO / f'dm/host/gen/{gid}/dmhost', host)

    say('2/5 play: ' + ', '.join(routes))
    link = work / f'{gid}_build'   # bench.py takes the title ID from the folder name (it resolves links, so a folder of them): the build's parts linked, read only
    if not dry:
        link.mkdir(exist_ok=True)
        for part in build.iterdir():
            if part.name in ('run', 'bench', 'logs') or part.name.startswith('.'): continue   # a run's own output stays in work
            if not (link / part.name).exists(): (link / part.name).symlink_to(part)
    archive = Path(a.pso_archive).expanduser().resolve() if a.pso_archive else work / 'pso_archive'
    raws = []
    for r in routes:
        raw = work / 'raw' / f'{r}-%p.profraw'
        for attempt in range(3):
            run([sys.executable, REPO / 'scripts/bench.py', link, '--route', r, '--save', save, '--runs', '1', '--no-hud', '--pso-archive', archive, '--out', work / 'runs' / r,
                 '--env', 'DM_WINDOW_TOP=1', '--variant', f'gen:host={host},msl={msl},LLVM_PROFILE_FILE={raw}'], dry)
            late = None if dry else first_frame_s(work / 'runs' / r / 'gen-1' / 'log.txt')
            if late is None or late <= LATE_START: break
            say(f'{r}: the first frame came {late:.0f} s after the start (the pipeline archive was being filled), so the route did not run as timed: its counts are dropped and it runs again')
            for p in (work / 'raw').glob(f'{r}-*.profraw'): p.unlink()
        else: fail(f'{r}: three starts each took over {LATE_START:.0f} s to the first frame: see {work / "runs" / r / "gen-1" / "log.txt"}')
    if not dry:
        raws = sorted((work / 'raw').glob('*.profraw'))
        if len(raws) < len(routes): fail(f'{len(raws)} profile files for {len(routes)} runs in {work / "raw"}: see the runs\' log.txt in {work / "runs"}')

    say('3/5 the synthetic training (dm/gfx/tests)')
    synth = work / 'synthetic.profdata'
    run([sys.executable, REPO / 'dm/tools/pgo.py', 'train', '--game', gid, '--work', work / 'synthetic', '-o', synth], dry)

    say(f'4/5 merge: play + synthetic at weight {a.weight}')
    out = Path(a.out).resolve(); merged = work / 'host.profdata'
    run([sys.executable, REPO / 'dm/tools/pgo.py', 'merge', '-o', merged, *(raws or [work / 'raw' / '<route>-<pid>.profraw']), '--', f'--weighted-input={a.weight},{synth}'], dry)

    say(f'5/5 install {os.path.relpath(out, REPO)}, its provenance, the check')
    if dry: say('dry run: nothing built or run'); return
    shutil.copy2(merged, out)
    if out == pgo.PROFILE:
        prov = {'profile': 'dm/pgo/host.profdata', 'profile_sha256': pgo.sha256(out), 'trained': datetime.date.today().isoformat(),
                'source_commit': head, 'source_dirty': dirty, 'game': gid,
                'procedure_short': f'{gid} play (bench.py {" + ".join(routes)}, Mac) merged with the synthetic tests at weight {a.weight}',
                'procedure': f'scripts/pgo_retrain.py: NX18_PGO=gen Mac host; scripts/bench.py routes {", ".join(routes)} from a save copy, 1 run each; dm/tools/pgo.py train; '
                             f'pgo.py merge <play .profraw> -- --weighted-input={a.weight},<synthetic profile>',
                'routes': routes, 'synthetic_weight': a.weight, 'chain': chain, 'toolchain': toolchain(),
                'notes': 'source_dirty: dm/host or dm/gfx had uncommitted changes at training; commit the profile with them' if dirty else ''}
        pgo.PROVENANCE.write_text(json.dumps(prov, indent=1) + '\n')
    v, text = pgo.check(gid, out)
    print(text)
    print(pgo.summary(out))
    print(f'\nNext: compare it against the old profile before committing (docs/development.md, PGO: bench.py field-run, 3 alternated runs, @sub_cpu_ms / @sub_instr), then\n'
          f'  git add dm/pgo/host.profdata dm/pgo/host.provenance.json && git commit\n'
          f'The work folder {work} can go once it is committed (game runs, profiles; no game files are copied into it).')
    sys.exit(1 if v == 'fail' else 0)


if __name__ == '__main__':
    main()
