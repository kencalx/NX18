#!/usr/bin/env python3
"""The host's PGO profile, dm/pgo/host.profdata (docs/development.md, PGO): train it, merge play sessions into it, check it, and make the iOS build's copy.

The profile holds host function names (static ones as "<source file name>:<name>"), their control-flow hashes and their counts: no game code or data. clang names a static
function after the basename of the file compiled, so one profile serves every build once the names are made to agree: the committed one uses the Mac host's names
(nvn_mtl.m:x, hle.c:y); the iOS project compiles links named gfx__nvn__nvn_mtl.m (gen_build.py), so ios_copy() renames for it, and merge renames them back.

  pgo.py train --game <id> --work <scratch folder> [-o dm/pgo/host.profdata]
      The cheap training: builds the synthetic replay and encode tests of dm/gfx/tests instrumented (nvn_mtl.m and hle_nvn.c through the same code as the host), runs them
      at their production defaults (TRAIN), builds the instrumented Mac host (NX18_PGO=gen) only to list its functions, and keeps the tests' counts of the host's own
      functions (same name and hash), dropping the tests' own code. No game files.
  pgo.py merge -o <out.profdata> <profraw or profdata>...  [--host-names <profraw>]
      A play session's counts (NX18_PGO=gen builds write Documents/pgo/host-<pid>.profraw on the iPhone, $TMPDIR/nx18-pgo on the Mac; pgo.c), several sessions, or a
      session with the committed profile: iOS names are renamed to the Mac's, hle_bigstack.c is left out (KEEP_OUT). --host-names keeps only the host's functions.
  pgo.py show <profdata> [--host-names <profraw>]
      Its size, functions and the share of the host's functions it covers (by name and hash).
The toolchain's own llvm-profdata (xcrun) reads and writes it: a profile from a newer toolchain may not be readable by an older one, and the build then leaves it out."""
import argparse, concurrent.futures, os, shlex, subprocess, sys, tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
PROFILE = REPO / 'dm/pgo/host.profdata'
# hle_bigstack.c's inline-assembly entry and its return path must stay together (the reason LTO is off, dm/host/Makefile): no profile moves its code
KEEP_OUT = ('hle_bigstack.c',)
# The training: each test of dm/gfx/tests with its arguments and environment, at the production defaults (no switch turned off, no Metal validation: it only slows the run).
# t_chain_cut runs other shapes than its default, which the measurement uses (docs/development.md, PGO)
TRAIN = [
    ('t_chain_cut', ['24', '48', '800', '20', '2'], {'DM_NVN_ENC_THREAD': '1'}),
    ('t_chain_cut', ['6', '200', '2000', '20', '3'], {'DM_NVN_ENC_THREAD': '1'}),
    ('t_chain_cut', ['12', '96', '1000', '10', '3'], {'DM_NVN_ENC_THREAD': '0'}),
    ('t_replay_fast', [], {}), ('t_replay_trim', [], {}), ('t_args_stats', [], {}), ('t_vbuf', [], {}), ('t_pass_repeat', [], {}), ('t_scan_cache', [], {}),
    ('t_bindless_slots', [], {}), ('t_htab_update', [], {}), ('t_present_repeat', [], {}), ('t_tex_seq', [], {}), ('t_reorder_chain', [], {}),
    ('t_nvn', [], {}),   # the NVN layer's guest side (hle_nvn.c: command buffer recording, pools, textures)
]
# The host file each test #includes (its static functions are named after the test's file): nvn_mtl.m unless named here
INCLUDES = {'t_nvn.c': 'hle_nvn.c'}


def tool(*args, **kw):
    return subprocess.run(['xcrun', 'llvm-profdata', *map(str, args)], check=True, **kw)


def records(path):
    """The profile at path as (name, hash, lines) records from llvm-profdata's text form: lines are the record's text without its name line"""
    text = tool('merge', '--text', path, '-o', '-', capture_output=True, text=True).stdout
    out = []
    for block in text.split('\n\n'):
        ls = [l for l in block.split('\n') if l != '']
        if not ls: continue
        if ls[0].startswith(':'): ls = ls[1:]   # a header line (:fe / :ir)
        if not ls: continue
        name = ls[0]; h = ls[2] if len(ls) > 2 and ls[1] == '# Func Hash:' else None
        out.append((name, h, ls[1:]))
    return out


def write(recs, out):
    """Records back to an indexed (binary) profile, sparse: functions that never ran are left out"""
    with tempfile.NamedTemporaryFile('w', suffix='.proftext', delete=False) as f:
        for name, _, ls in recs: f.write(name + '\n' + '\n'.join(ls) + '\n\n')
    try: tool('merge', '--sparse', f.name, '-o', out)
    finally: os.unlink(f.name)


def rename(name, mapping):
    """name with its source file part (the part before the first ':' of a static function) mapped"""
    base, sep, rest = name.partition(':')
    return mapping.get(base, base) + sep + rest if sep else name


def rename_recs(recs, mapping):
    """Function names and the value-profile targets ("<name>:<count>" lines after # ValueKind) renamed"""
    out = []
    for name, h, ls in recs:
        vk, nl = False, []
        for l in ls:
            if l.startswith('# ValueKind'): vk = True
            if vk and not l.startswith('#') and ':' in l: tgt, _, n = l.rpartition(':'); l = rename(tgt, mapping) + ':' + n
            nl.append(l)
        out.append((rename(name, mapping), h, nl))
    return out


def ios_name(base):   # gen_build.py's link names: <dir under dm>__<file>; strip back to the file
    return base.rsplit('__', 1)[-1]


def normalize(recs):
    """iOS link names back to the Mac's file names, and KEEP_OUT's functions left out"""
    names = {n.partition(':')[0] for n, _, _ in recs if ':' in n}
    recs = rename_recs(recs, {b: ios_name(b) for b in names if '__' in b})
    return [r for r in recs if r[0].partition(':')[0] not in KEEP_OUT]


def host_set(raw):
    return {(n, h) for n, h, _ in records(raw)}


def only_host(recs, hs):
    hn = {n for n, _ in hs}
    keep = [r for r in recs if (r[0], r[1]) in hs]
    # value-profile targets outside the host (a test's own callbacks) are dropped with their counts
    out = []
    for name, h, ls in keep:
        i, nl = 0, []
        while i < len(ls):
            l = ls[i]; nl.append(l); i += 1
            if l == '# NumValueSites:':
                nl.append(ls[i]); sites = int(ls[i]); i += 1
                for _ in range(sites):
                    k = int(ls[i]); i += 1; tg = ls[i:i + k]; i += k
                    tg = [t for t in tg if t.rpartition(':')[0] in hn]
                    nl.append(str(len(tg))); nl += tg
        out.append((name, h, nl))
    return out


def summary(path, hs=None):
    recs = records(path)
    ran = sum(1 for _, _, ls in recs if any(x.isdigit() and int(x) for x in ls[ls.index('# Counter Values:') + 1:][:1]))
    line = f'{path}: {os.path.getsize(path) / 1024:.0f} KB, {len(recs)} functions ({ran} entered)'
    if hs:
        both = {(r[0], r[1]) for r in recs} & hs; matched = {x for x, _ in both}
        stale = {r[0] for r in recs if r[0] in {x for x, _ in hs}} - matched
        line += f'; of the host\'s {len(hs)} functions {len(both)} have a record of the same hash ({100 * len(both) / len(hs):.1f}%), {len(stale)} only one of another hash (out of date)'
    return line


def host_names(game, work):
    """The instrumented Mac host's functions (name, hash): built with NX18_PGO=gen, its usage FATAL writes them with near-zero counts (pgo.c, dm.h die)"""
    host = REPO / 'dm/host'
    subprocess.run(['make', '-s', '-C', host, f'GAME={game}', f'gen/{game}/dmhost'], check=True, env=dict(os.environ, NX18_PGO='gen'))
    raw = Path(work) / 'host-names.profraw'
    if raw.exists(): raw.unlink()
    subprocess.run([host / f'gen/{game}/dmhost'], env=dict(os.environ, LLVM_PROFILE_FILE=str(raw)), capture_output=True)
    if not raw.is_file() or raw.stat().st_size == 0: sys.exit(f'pgo: the instrumented host wrote no profile ({raw})')
    return raw


def train(game, work, out):
    work = Path(work).resolve(); work.mkdir(parents=True, exist_ok=True)
    tests = REPO / 'dm/gfx/tests'
    raws = []
    subprocess.run(['make', '-s', '-C', REPO / 'dm/host', f'GAME={game}', 'game_profile', 'host_msl'], check=True)
    def build(t):   # the test's own compile line (make -n), instrumented, into work; its compiler output in work/<test>.log
        cmd = subprocess.run(['make', '-s', '-n', '-B', '-C', tests, f'GAME={game}', t], capture_output=True, text=True, check=True).stdout
        line = next((shlex.split(l) for l in cmd.splitlines() if l.startswith('clang') and f' -o {t} ' in l), None)
        if not line: return f'no compile line for {t} in dm/gfx/tests'
        line[line.index('-o') + 1] = str(work / t)
        with open(work / f'{t}.log', 'w') as log:
            r = subprocess.run(line[:1] + ['-fprofile-instr-generate'] + line[1:], cwd=tests, stdout=log, stderr=subprocess.STDOUT)
        return f'{t} did not build (exit {r.returncode}, {work / t}.log)' if r.returncode else None
    names = list(dict.fromkeys(t for t, _, _ in TRAIN))
    print(f'pgo: building {len(names)} tests instrumented: {" ".join(names)}', flush=True)
    with concurrent.futures.ThreadPoolExecutor(max(1, (os.cpu_count() or 4) // 2)) as ex:
        errs = [e for e in ex.map(build, names) if e]
    if errs: sys.exit('pgo: ' + '; '.join(errs))
    for i, (t, args, env) in enumerate(TRAIN):
        raw = work / f'{t}-{i}.profraw'; raws.append(raw)
        print(f'pgo: running {t} {" ".join(args)} {" ".join(f"{k}={v}" for k, v in env.items())}', flush=True)
        r = subprocess.run([work / t, *args], cwd=tests, env=dict(os.environ, LLVM_PROFILE_FILE=str(raw), **env), capture_output=True, text=True)
        tail = (r.stdout.strip().splitlines() or [''])[-1]
        print(f'      exit {r.returncode}: {tail}', flush=True)
    raws = [r for r in raws if r.is_file() and r.stat().st_size]
    merged = work / 'tests.profdata'
    tool('merge', '-o', merged, *raws)
    # A test that #includes a host file names that file's static functions after itself: the host names them after the file (INCLUDES)
    recs = rename_recs(records(merged), {**{f'{t}.m': 'nvn_mtl.m' for t, _, _ in TRAIN}, **INCLUDES})
    hs = host_set(host_names(game, work))
    recs = only_host(normalize(recs), hs)
    Path(out).parent.mkdir(parents=True, exist_ok=True)
    write(recs, out)
    print(summary(out, hs))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    a = sub.add_parser('train'); a.add_argument('--game', required=True); a.add_argument('--work', required=True); a.add_argument('-o', default=str(PROFILE))
    a = sub.add_parser('merge'); a.add_argument('-o', required=True); a.add_argument('inputs', nargs='+'); a.add_argument('--host-names')
    a = sub.add_parser('show'); a.add_argument('profile'); a.add_argument('--host-names')
    o = ap.parse_args()
    if o.cmd == 'train': train(o.game, o.work, o.o)
    elif o.cmd == 'merge':
        with tempfile.TemporaryDirectory() as d:
            tool('merge', '-o', f'{d}/m.profdata', *o.inputs)
            recs = normalize(records(f'{d}/m.profdata'))
            hs = host_set(o.host_names) if o.host_names else None
            if hs: recs = only_host(recs, hs)
            write(recs, o.o)
        print(summary(o.o, hs))
    else: print(summary(o.profile, host_set(o.host_names) if o.host_names else None))


def ios_copy(src, out, links):
    """The iOS build's copy of the profile: each Mac file name renamed to its link name in the iOS project (links: {file name: link name}), written only when it changes
    (Xcode then rebuilds nothing for it). False when this toolchain cannot read the profile"""
    try: recs = records(src)
    except (subprocess.CalledProcessError, OSError): return False
    recs = rename_recs(recs, links)
    out = Path(out); out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix('.new')
    write(recs, tmp)
    if out.is_file() and out.read_bytes() == tmp.read_bytes(): tmp.unlink()
    else: tmp.replace(out)
    return True


if __name__ == '__main__':
    main()
