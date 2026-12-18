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
  pgo.py check [--game <id>] [--profile <profdata>]
      Is the profile stale against today's source? Compiles the Mac host's objects front end only (no link, no game files; a few seconds) to get each function's name and
      control-flow hash as the build sees them, and weighs the profile's functions by their counts: the share of the counts whose function still has the same hash applies,
      the rest (function changed or gone) is ignored by clang. ok / warn (more than WARN_STALE of the counts stale: retrain with scripts/pgo_retrain.py) / fail (unreadable by
      this toolchain's llvm-profdata, or under FAIL_APPLIED of the counts still apply: the build would get next to nothing from it). Exit status 1 only on fail. The test pass runs
      it (dm/tools/tests/test_pgo_profile.py). dm/pgo/host.provenance.json records what the profile was trained from (scripts/pgo_retrain.py writes it).
The toolchain's own llvm-profdata (xcrun) reads and writes it: a profile from a newer toolchain may not be readable by an older one, and the build then leaves it out."""
import argparse, concurrent.futures, hashlib, json, os, re, shlex, subprocess, sys, tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
PROFILE = REPO / 'dm/pgo/host.profdata'
PROVENANCE = REPO / 'dm/pgo/host.provenance.json'
TRAIN_GAME = '0400486024DEC000'   # Ocarina of Time: the game the committed profile is trained from (scripts/pgo_retrain.py), and the one check() compiles the host for
# check(): the profile's counts weigh its functions (the hot loops of the replay thread dominate, which is what the optimizer uses them for)
WARN_STALE = 0.05     # more than 5% of the counts in functions changed or gone since training: warn, retrain
FAIL_APPLIED = 0.20   # under 20% of the counts still apply (or the toolchain cannot read it): fail, the profile no longer does its job
# hle_bigstack.c's inline-assembly entry and its return path carry .alt_entry _dm_bigstack_ret; keep its C code out of PGO too
KEEP_OUT = ('hle_bigstack.c',)
# Hand-written hot assembly gate entries packed ahead of PGO-ordered C/ObjC functions in -Wl,-order_file
HOT_ASM_ORDER = ('_dm_fast_cntpct_impl', '_dm_fast_cntfrq_impl', '_dm_fast_gate', '_dm_gate', '_dm_bigstack_enter')
# The training: each test of dm/gfx/tests with its arguments and environment, at the production defaults (no switch turned off, no Metal validation: it only slows the run).
# t_chain_cut runs other shapes than its default, which the measurement uses (docs/development.md, PGO)
TRAIN = [
    ('t_chain_cut', ['24', '48', '800', '20', '2'], {'DM_NVN_ENC_THREAD': '1'}),
    ('t_chain_cut', ['6', '200', '2000', '20', '3'], {'DM_NVN_ENC_THREAD': '1'}),
    ('t_chain_cut', ['12', '96', '1000', '10', '3'], {'DM_NVN_ENC_THREAD': '0'}),
    ('t_replay_fast', [], {}), ('t_replay_trim', [], {}), ('t_args_stats', [], {}), ('t_vbuf', [], {}), ('t_pass_repeat', [], {}), ('t_scan_cache', [], {}),
    ('t_bindless_slots', [], {}), ('t_htab_update', [], {}), ('t_present_repeat', [], {}), ('t_tex_seq', [], {}), ('t_notes_seq', [], {}), ('t_reorder_chain', [], {}),
    ('t_mdx_prescan', [], {}), ('t_ndve_mfx', [], {}), ('t_post_aa', [], {}), ('t_present_alloc', [], {}),
    ('t_w45_framegen_a20_diet', [], {}), ('t_w46_framegen_l0_upsample_diet', [], {}),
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


def weight(ls):
    """A record's weight: the sum of its counter values"""
    try: i = ls.index('# Num Counters:'); n = int(ls[i + 1]); j = ls.index('# Counter Values:')
    except (ValueError, IndexError): return 0
    return sum(int(x) for x in ls[j + 1:j + 1 + n] if x.isdigit())


_PROFN = re.compile(r'^(@"?__profn_[^"=]*"?) = .*constant \[\d+ x i8\] c"(.*)"\s*(?:,.*)?$', re.M)
_INCR = re.compile(r'@llvm\.instrprof\.increment(?:\.step)?\(ptr (@"?__profn_[^",]*"?), i64 (-?\d+),')


def ir_functions(ir):
    """The (name, hash) of every function an instrumented compile's front-end IR counts (clang -fprofile-instr-generate -emit-llvm -Xclang -disable-llvm-passes):
    the name as the profile has it (a static function as "<file>:<name>"), the hash unsigned as llvm-profdata prints it"""
    names = {m.group(1): re.sub(r'\\([0-9A-Fa-f]{2})', lambda e: chr(int(e.group(1), 16)), m.group(2)) for m in _PROFN.finditer(ir)}
    return {(names[v], str(int(h) & (2 ** 64 - 1))) for v, h in _INCR.findall(ir) if v in names}


def host_compiles(game):
    """The Mac host's own compile commands (dm/host/Makefile, as the build runs them; not libvpx or dav1d), each with its source; from the training build's dry run"""
    host = REPO / 'dm/host'
    subprocess.run(['make', '-s', '-C', host, f'GAME={game}', 'game_profile', 'host_msl'], check=True, capture_output=True)
    cmd = subprocess.run(['make', '-s', '-n', '-B', '-C', host, f'GAME={game}', f'gen/{game}/dmhost'], capture_output=True, text=True, check=True,
                         env=dict(os.environ, NX18_PGO='gen')).stdout
    out = []
    for l in cmd.splitlines():
        if not l.startswith('clang') or '-fprofile-instr-generate' not in l: continue
        t = shlex.split(l)
        if '-c' not in t or '-o' not in t: continue
        src = t[t.index('-c') + 1]
        # the use build's flags otherwise: pgo.c compiles differently in the training build (DM_PGO_GEN), so its hash is the use build's here
        out.append((src, [x for x in t if x not in ('-MMD', '-MP', '-g', '-c', '-DDM_PGO_GEN=1')]))
    return out


def current_functions(game):
    """{(name, hash): source} of the Mac host as today's source compiles it: each object front end only, to IR (no optimization, no link), in parallel"""
    comps = host_compiles(game)
    if not comps: raise RuntimeError('no compile commands of the host in the dry run of dm/host/Makefile')
    with tempfile.TemporaryDirectory() as d:
        def one(k):
            src, t = comps[k]; t = list(t); ll = f'{d}/{k}.ll'
            t[t.index('-o') + 1] = ll
            r = subprocess.run(t[:1] + ['-emit-llvm', '-S', '-Xclang', '-disable-llvm-passes', '-w'] + t[1:], cwd=REPO / 'dm/host', capture_output=True, text=True)
            if r.returncode: raise RuntimeError(f'{src} did not compile: {r.stderr.strip()[-400:]}')
            fs = ir_functions(Path(ll).read_text(errors='replace')); os.unlink(ll)
            return {f: os.path.normpath(src) for f in fs}
        out = {}
        with concurrent.futures.ThreadPoolExecutor(os.cpu_count() or 4) as ex:
            for m in ex.map(one, range(len(comps))): out.update(m)
    return out


def assess(recs, cur):
    """The staleness of profile records [(name, hash, lines)] against today's functions {(name, hash): source}: a dict with the verdict and its numbers"""
    names = {}
    for (n, h), src in cur.items(): names.setdefault(n, src)
    total = applied = changed_w = gone_w = 0; changed, gone = [], []
    files = {}
    for n, h, ls in recs:
        w = weight(ls); total += w
        src = cur.get((n, h)) or names.get(n) or (n.partition(':')[0] if ':' in n else '?')
        f = files.setdefault(os.path.basename(src), [0, 0]); f[0] += w
        if (n, h) in cur: applied += w
        elif n in names: changed_w += w; changed.append((w, n)); f[1] += w
        else: gone_w += w; gone.append((w, n)); f[1] += w
    share = applied / total if total else 0.0
    stale = (changed_w + gone_w) / total if total else 1.0
    verdict = 'fail' if share < FAIL_APPLIED else 'warn' if stale > WARN_STALE else 'ok'
    host_n = len({n for n, _ in cur})
    covered = sum(1 for n, h, _ in recs if (n, h) in cur)
    return {'verdict': verdict, 'records': len(recs), 'total': total, 'applied': share, 'stale': stale, 'changed': sorted(changed, reverse=True),
            'gone': sorted(gone, reverse=True), 'changed_share': changed_w / total if total else 0.0, 'gone_share': gone_w / total if total else 0.0,
            'host_functions': host_n, 'covered': covered,
            'files': sorted(((f, w, s) for f, (w, s) in files.items()), key=lambda x: -x[1])}


def provenance(path=PROVENANCE):
    try: return json.loads(Path(path).read_text())
    except (OSError, ValueError): return None


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def check(game=None, profile=PROFILE):
    """The staleness check: (verdict 'ok' | 'warn' | 'fail', report text)"""
    prov = provenance() if Path(profile) == PROFILE else None
    game = game or (prov or {}).get('game') or TRAIN_GAME
    rel = os.path.relpath(profile, REPO) if Path(profile).resolve().is_relative_to(REPO) else str(profile)
    if not Path(profile).is_file(): return 'fail', f'PGO check: no profile at {rel}: the build runs without one (retrain: python3 scripts/pgo_retrain.py)'
    try: recs = records(profile)
    except (subprocess.CalledProcessError, OSError) as e:
        return 'fail', (f'PGO check FAIL: {rel} is not readable by this toolchain\'s llvm-profdata (xcrun llvm-profdata), so every build leaves it out (dm/host/Makefile, '
                        f'gen_build.py). Retrain it with this Xcode: python3 scripts/pgo_retrain.py ({e})')
    recs = [r for r in recs if r[0].partition(':')[0] not in KEEP_OUT]
    a = assess(recs, current_functions(game))
    lines = [f'PGO check {a["verdict"].upper()}: {rel}, host built for {game}: {100 * a["applied"]:.1f}% of the profile\'s counts apply to today\'s source '
             f'({100 * a["changed_share"]:.1f}% in {len(a["changed"])} changed functions, {100 * a["gone_share"]:.1f}% in {len(a["gone"])} functions gone); '
             f'{a["covered"]} of {a["records"]} profiled functions match, {100 * a["covered"] / max(1, a["host_functions"]):.1f}% of the host\'s {a["host_functions"]}. '
             f'Thresholds: warn over {100 * WARN_STALE:g}% stale, fail under {100 * FAIL_APPLIED:g}% applying.']
    hot = [(f, w, s) for f, w, s in a['files'] if s][:6]
    if hot: lines.append('  stale counts by file: ' + ', '.join(f'{f} {100 * s / a["total"]:.1f}%' for f, w, s in hot))
    top = sorted(a['changed'] + a['gone'], reverse=True)[:8]
    if top: lines.append('  hottest stale functions: ' + ', '.join(f'{n} ({100 * w / a["total"]:.2f}%)' for w, n in top))
    if prov:
        if prov.get('profile_sha256') != sha256(profile):
            lines.append(f'  note: {os.path.relpath(PROVENANCE, REPO)} describes another profile (its sha256 differs): record the training with scripts/pgo_retrain.py')
        else:
            c = prov.get('source_commit', '')
            since = subprocess.run(['git', '-C', REPO, 'rev-list', '--count', f'{c}..HEAD', '--', 'dm/host', 'dm/gfx/nvn'], capture_output=True, text=True)
            n = since.stdout.strip() if since.returncode == 0 else '?'
            lines.append(f'  trained {prov.get("trained", "?")} from {prov.get("procedure_short", "?")} at {c[:10]}; {n} commits to dm/host or dm/gfx/nvn since')
    else: lines.append(f'  note: no provenance record ({os.path.relpath(PROVENANCE, REPO)})')
    if a['verdict'] == 'warn': lines.append('  Retrain: python3 scripts/pgo_retrain.py --build <the game\'s build folder> --save <a save copy> --work <scratch folder> (docs/development.md, PGO)')
    if a['verdict'] == 'fail': lines.append('  The profile barely applies any more: retrain it (python3 scripts/pgo_retrain.py) or build with NX18_PGO=0 meanwhile.')
    return a['verdict'], '\n'.join(lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    a = sub.add_parser('train'); a.add_argument('--game', required=True); a.add_argument('--work', required=True); a.add_argument('-o', default=str(PROFILE))
    a = sub.add_parser('merge'); a.add_argument('-o', required=True); a.add_argument('inputs', nargs='+'); a.add_argument('--host-names')
    a = sub.add_parser('show'); a.add_argument('profile'); a.add_argument('--host-names')
    a = sub.add_parser('check'); a.add_argument('--game'); a.add_argument('--profile', default=str(PROFILE))
    a = sub.add_parser('order'); a.add_argument('-o', required=True); a.add_argument('--profile', default=str(PROFILE))
    o = ap.parse_args()
    if o.cmd == 'check':
        v, text = check(o.game, Path(o.profile).resolve()); print(text); sys.exit(1 if v == 'fail' else 0)
    if o.cmd == 'order':
        n = order_file(o.profile, o.o)
        if n < 0: sys.exit(f'pgo: cannot read {o.profile} to write order file {o.o}')
        print(f'{o.o}: {n} symbols')
        return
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
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{out.name}.', suffix='.tmp', dir=out.parent)
    os.close(fd)
    tmp = Path(tmp_name)
    try:
        write(recs, tmp)
        data = tmp.read_bytes()
        if out.is_file() and out.read_bytes() == data: tmp.unlink()
        else: tmp.replace(out)
    finally:
        tmp.unlink(missing_ok=True)
    return True


def ios_stamped(src, out_dir, links):
    """Write a content-stamped iOS profile and Mach-O order file into out_dir:
    (prof_path, order_path_or_None), or (None, None) when unreadable by llvm-profdata.
    Embedding the 12-hex SHA-256 of the generated iOS profile in its filename ensures
    Xcode's llbuild sees a changed -fprofile-instr-use=<path> command line whenever
    the PGO profile changes (clang -MMD omits .profdata from .d depfiles, which otherwise
    mixes old and new ThinLTO ProfileSummary module flags across incremental builds)."""
    try: recs = records(src)
    except (subprocess.CalledProcessError, OSError): return None, None
    ios_recs = rename_recs(recs, links)
    out_dir = Path(out_dir); out_dir.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix='.ios-host.', suffix='.profdata.tmp', dir=out_dir)
    os.close(fd)
    tmp = Path(tmp_name)
    try:
        write(ios_recs, tmp)
        data = tmp.read_bytes()
        digest = hashlib.sha256(data).hexdigest()[:12]
        prof = out_dir / f'ios-host-{digest}.profdata'
        if prof.is_file() and prof.read_bytes() == data: tmp.unlink()
        else: tmp.replace(prof)
    finally:
        tmp.unlink(missing_ok=True)
    for stale in out_dir.glob('ios-host*.profdata'):
        if stale.name != prof.name:
            try: stale.unlink(missing_ok=True)
            except OSError: pass
    ord_path = out_dir / f'ios-host-{digest}.order'
    n = order_file(src, ord_path)
    for stale in out_dir.glob('ios-host*.order'):
        if stale.name != ord_path.name:
            try: stale.unlink(missing_ok=True)
            except OSError: pass
    return str(prof), (str(ord_path) if n > 0 else None)


def order_file(src, out):
    """Emit a Mach-O ld -order_file sorted by descending PGO counter weight (hot assembly gates first).
    Rewrites out only when contents change so unchanged profiles trigger no relinks. Returns symbol count, or -1 if unreadable."""
    try: recs = records(src)
    except (subprocess.CalledProcessError, OSError): return -1
    scored = []
    for idx, (name, _, ls) in enumerate(recs):
        w = weight(ls)
        if w > 0:
            scored.append((w, -idx, name))
    scored.sort(reverse=True)
    syms = []
    seen = set()
    for s in HOT_ASM_ORDER:
        if s not in seen:
            seen.add(s); syms.append(s)
    for _, _, name in scored:
        fn = name.split(':', 1)[1] if (':' in name and not name.startswith(('-[', '+['))) else name
        sym = fn if fn.startswith(('-[', '+[')) else ('_' + fn)
        if sym not in seen:
            seen.add(sym); syms.append(sym)
    body = ('\n'.join(syms) + '\n').encode('utf-8')
    out = Path(out); out.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{out.name}.', suffix='.tmp', dir=out.parent)
    os.close(fd)
    tmp = Path(tmp_name)
    try:
        tmp.write_bytes(body)
        if out.is_file() and out.read_bytes() == body: tmp.unlink()
        else: tmp.replace(out)
    finally:
        tmp.unlink(missing_ok=True)
    return len(syms)


if __name__ == '__main__':
    main()
