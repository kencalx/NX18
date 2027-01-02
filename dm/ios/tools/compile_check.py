#!/usr/bin/env python3
"""Compile the iOS host's sources for the iPhone SDK without game files, signing or an Xcode project (CI's iOS build check).

The source list, header paths and -D flags come from the expanded compile commands of dm/host/Makefile, as gen_build.py takes them for the Xcode project:
the _mac sources stay out, main.c is compiled with -Dmain=dm_main, and dm/ios/Sources (Objective-C; Launcher.swift is not compiled) is added.
Each file is compiled to nothing (-c -o /dev/null), so the assembler sees entry.S and the embedded-segment files (Gen/embed.S) are not needed.
The warnings are the Xcode build's, WARNING_CFLAGS of dm/ios/project.yml (deprecations and APIs newer than the deployment target, every other warning off, clang's default errors kept as errors): they are printed, and only errors fail.
The CPU target is the device's (dm/ios/tools/devices.py): DM_DEVICE=ipad checks the iPad build's (apple-m3), else the iPhone build's (apple-a20).
Usage: DM_GAME=<base game title ID> [DM_DEVICE=iphone | ipad] compile_check.py   (or GAME=)   Exit status 1 when any file fails."""
import concurrent.futures, os, re, shlex, subprocess, sys
import devices
repo = os.path.abspath(os.path.join(os.path.dirname(__file__), '../../..'))
host, ios = f'{repo}/dm/host', f'{repo}/dm/ios'
game = os.environ.get('GAME') or os.environ.get('DM_GAME')
if not game: sys.exit('set GAME (or DM_GAME) to a base game title ID')
env = dict(os.environ, GAME=game)
subprocess.run(['make', '-s', '-C', host, 'game_profile', 'host_msl', 'MSL_SDK=iphoneos'], check=True, env=env)
cmd = subprocess.run(['make', '-s', '-n', '-B', '-C', host, 'dmhost', 'MSL_SDK=iphoneos', 'NO_DAV1D=1'], capture_output=True, text=True, check=True, env=env).stdout   # no dav1d on iOS, as gen_build.py
lines = [shlex.split(l) for l in cmd.splitlines() if l.lstrip().startswith('clang')]
lines.sort(key=lambda t: any(a.startswith(('gen/vpx/', 'gen/zstd/', 'gen/libdeflate/', 'gen/rpmalloc/')) for a in t))   # the host's own commands first, as gen_build.py does, so its header paths come before the libraries'
srcs, incs, defs, per_file_defs = [], [], [], {}
for toks in lines:
    is_tp = any(a.startswith(('gen/vpx/', 'gen/zstd/', 'gen/libdeflate/', 'gen/rpmalloc/')) for a in toks)
    unit_src = None
    unit_defs = []
    for t in toks:
        if t.startswith('-I'):
            d = os.path.normpath(os.path.join(host, t[2:]))
            if d not in incs: incs.append(d)
        elif t.startswith('-D'):
            if is_tp: unit_defs.append(t)
            else: defs.append(t)
        elif t.endswith(('.c', '.m', '.S')):
            unit_src = os.path.normpath(os.path.join(host, t))
            srcs.append(unit_src)
    if is_tp and unit_src and unit_defs:
        per_file_defs[unit_src] = list(dict.fromkeys(unit_defs))
assert srcs, 'no source files in the compile commands'
ios_src = os.path.normpath(f'{ios}/Sources')
srcs = [s for s in dict.fromkeys(srcs) if not os.path.splitext(s)[0].endswith('_mac') and os.path.dirname(s) != ios_src]
srcs += sorted(os.path.join(ios_src, f) for f in os.listdir(ios_src) if f.endswith(('.c', '.m')))
dirs = list(dict.fromkeys(os.path.dirname(s) for s in srcs))
warn = re.search(r'^\s*WARNING_CFLAGS:\s*([^#\n]+)', open(f'{ios}/project.yml', encoding='utf-8').read(), re.M)
assert warn, 'no WARNING_CFLAGS in dm/ios/project.yml'
target = re.search(r'^\s*deploymentTarget:[^\n]*\n\s*iOS:\s*["\']?(\d+(?:\.\d+)*)', open(f'{ios}/project.yml', encoding='utf-8').read(), re.M)   # the app's deployment target, as the Xcode build takes it
assert target, 'no deploymentTarget iOS in dm/ios/project.yml'
flags = ['-arch', 'arm64', f'-miphoneos-version-min={target.group(1)}', f'-mcpu={devices.device(os.environ.get("DM_DEVICE"))["cpu"]}', '-fobjc-arc', '-fmodules', '-O1'] + shlex.split(warn.group(1)) + list(dict.fromkeys(defs)) + [f'-I{d}' for d in incs + dirs]
def one(s):
    c = ['xcrun', '-sdk', 'iphoneos', 'clang'] + flags + per_file_defs.get(s, []) + (['-Dmain=dm_main'] if s == os.path.join(host, 'main.c') else []) + ['-c', s, '-o', '/dev/null']
    if s.endswith('.c'): c[4:4] = ['-std=gnu11']
    p = subprocess.run(c, capture_output=True, text=True)
    return s, p.returncode, p.stderr
bad = warned = 0
with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as ex:
    for s, rc, err in ex.map(one, srcs):
        if rc: bad += 1; print(f'FAIL {os.path.relpath(s, repo)}\n{err}', file=sys.stderr)
        elif err.strip(): warned += 1; print(f'WARN {os.path.relpath(s, repo)}\n{err}', file=sys.stderr)
print(f'iOS compile check: {len(srcs)} files, {bad} failed, {warned} with warnings')
sys.exit(1 if bad else 0)
