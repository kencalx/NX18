# Take the host's source files / header paths / frameworks from the actually expanded compile commands of dm/host/Makefile (make -n -B dmhost: the host's per-source compiles and its link, and the per-file compiles of the libraries it depends on) and generate the iOS project's build inputs,
# without hand-copying lists: when the Makefile changes, the next iOS build follows automatically.
#   Gen/src/<flat name>   symlinks to source files (excluding main.c and front_mac.m; main.c is linked separately to Gen/main/main.c and compiled with -Dmain=dm_main)
#   stdout            xcconfig lines: HEADER_SEARCH_PATHS (-I directories + the directory of every source file, so relative includes resolve as usual),
#                     OTHER_CFLAGS (-D), frameworks (only those the iOS SDK has: a Mac-only one, such as Cocoa, which the UIKit side replaces, or IOBluetooth,
#                     which only Mac code under TARGET_OS_OSX uses, would fail the link; each one left out is named on stderr)
# Usage: gen_build.py <dm/host dir> <Gen dir>
import os, shlex, subprocess, sys
host, gen = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
# Generate the game profile header and the host's shaders compiled for iOS (MSL_SDK=iphoneos: gen/msl-iphoneos, dm/gfx/tools/host_msl.py) for real first (make -n below only prints;
# GAME comes from the environment). The compile command is then the iOS one: its -I names the iOS shader header
subprocess.run(['make', '-s', '-C', host, 'game_profile', 'host_msl', 'MSL_SDK=iphoneos'], check=True)
# NO_DAV1D=1: no dav1d in the iOS app (every supported iPhone and iPad decodes AV1 in hardware; the Makefile then passes -DDM_NO_DAV1D, which hle_movie_av1.c reads)
cmd = subprocess.run(['make', '-s', '-n', '-B', '-C', host, 'dmhost', 'MSL_SDK=iphoneos', 'NO_DAV1D=1'], capture_output=True, text=True, check=True).stdout
# The host's own commands first (its per-source compiles and its link), then the per-file compile commands of the library it depends on (libvpx: its objects go to gen/vpx):
# header paths keep this order, so the host's headers are found first
lines = [shlex.split(l) for l in cmd.splitlines() if l.lstrip().startswith('clang')]
lines.sort(key=lambda t: any(a.startswith(('gen/vpx/', 'gen/zstd/')) for a in t))
if any('third_party/dav1d' in a for t in lines for a in t): sys.exit('gen_build: dav1d in the iOS compile commands (dm/host/Makefile NO_DAV1D=1 should leave it out)')
srcs, incs, defs, fws = [], [], [], []
pgo_gen, pgo_use = False, None   # the Makefile's PGO choice (NX18_PGO): the training build's instrumentation, or the profile its host objects use
for toks in lines:
    i = 0
    while i < len(toks):
        t = toks[i]
        if t == '-framework': fws.append(toks[i + 1]); i += 2; continue
        if t == '-fprofile-instr-generate': pgo_gen = True
        elif t.startswith('-fprofile-instr-use='): pgo_use = os.path.normpath(os.path.join(host, t.split('=', 1)[1]))
        if t.startswith('-I'):
            d = os.path.normpath(os.path.join(host, t[2:]))
            if d not in incs: incs.append(d)
        elif t.startswith('-D'): defs.append(t)
        elif t.endswith(('.c', '.m', '.S')): srcs.append(os.path.normpath(os.path.join(host, t)))
        i += 1
assert srcs, 'no source files in the compile command'
dup = sorted({s for s in srcs if srcs.count(s) > 1})
if dup: sys.exit('duplicate source files in the compile command (explicit Makefile entries overlapping a wildcard?): ' + ' '.join(dup))
os.makedirs(f'{gen}/src'); os.makedirs(f'{gen}/main')
dirs = []
for s in srcs:
    d = os.path.dirname(s)
    if d not in dirs: dirs.append(d)
    b = os.path.basename(s)
    if os.path.splitext(b)[0].endswith('_mac'): continue   # Mac-only sources are kept out of iOS by the _mac naming convention (for front_mac.m, front_ios.m implements front.h; touch_mac.c is the Mac touch point script)
    if os.path.dirname(s) == os.path.normpath(os.path.join(host, '../ios/Sources')): continue   # iOS sources borrowed by the host (e.g. the touch module) are already compiled by the iOS project itself; collecting another copy would link them twice
    if s == os.path.join(host, 'main.c'): os.symlink(s, f'{gen}/main/main.c'); continue
    flat = os.path.relpath(s, os.path.dirname(host)).replace('/', '__')   # Same-named files in different directories do not collide
    os.symlink(s, f'{gen}/src/{flat}')
# PGO (docs/development.md, PGO). The training build instruments every C / ObjC file of the app (the iOS sources too) and links the profile runtime (DM_PGO_LDFLAGS, which
# DM_FRAMEWORKS carries into the link). The profile build takes a copy of dm/pgo/host.profdata whose file names are this project's link names (clang names a static function after
# the file compiled: nvn_mtl.m:f on the Mac, gfx__nvn__nvn_mtl.m:f here; dm/tools/pgo.py ios_stamped), kept in dm/host/gen/pgo/ios-host-<sha12>.profdata (and .order).
# Stamping the filename with the profile's content hash ensures Xcode's llbuild rebuilds all ThinLTO bitcode objects whenever the profile changes (clang -MMD omits .profdata from
# .d depfiles, so a fixed filename would mix old and new ProfileSummary module flags at link time), while rebuilding nothing when unchanged. Functions the iOS build compiles
# otherwise (TARGET_OS_IPHONE) only run unprofiled: -Wprofile-instr-out-of-date says how many, never an error
pgo_flags, pgo_ld = [], ''
if pgo_gen: pgo_flags, pgo_ld = ['-fprofile-instr-generate'], '-fprofile-instr-generate'
elif pgo_use:
    sys.path.insert(0, os.path.join(os.path.dirname(host), 'tools')); import pgo
    ios_src = os.path.normpath(os.path.join(host, '../ios/Sources'))   # compiled by the iOS project under their own names, as main.c (Gen/main/main.c)
    hs = [s for s in srcs if not os.path.relpath(s, os.path.dirname(host)).startswith('third_party') and s != os.path.join(host, 'main.c') and os.path.dirname(s) != ios_src]
    names = [os.path.basename(s) for s in hs]
    links = {os.path.basename(s): os.path.relpath(s, os.path.dirname(host)).replace('/', '__') for s in hs if names.count(os.path.basename(s)) == 1}
    prof, ord_file = pgo.ios_stamped(pgo_use, os.path.join(host, 'gen/pgo'), links)
    if prof:
        pgo_flags = [f'-fprofile-instr-use="{prof}"', '-Wprofile-instr-out-of-date']
        if ord_file:
            pgo_ld = f'-Wl,-order_file,"{ord_file}"'
    else: print(f'gen_build: PGO: this toolchain cannot read {pgo_use}: the app is built without it', file=sys.stderr)
print('DM_LLVM_LTO = ' + ('NO' if pgo_gen else 'YES_THIN'))
print('HEADER_SEARCH_PATHS = $(inherited) ' + ' '.join(f'"{d}"' for d in incs + dirs))
print('OTHER_CFLAGS = $(inherited) ' + ' '.join(list(dict.fromkeys(defs)) + pgo_flags))   # each -D once (every host compile carries the same ones, such as -DDM_NO_DAV1D), then the PGO flags
print('DM_PGO_LDFLAGS = ' + pgo_ld)
sdk = subprocess.run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], capture_output=True, text=True, check=True).stdout.strip()
fws = list(dict.fromkeys(fws))
mac_only = [f for f in fws if not os.path.isdir(f'{sdk}/System/Library/Frameworks/{f}.framework')]
if mac_only: print('gen_build: not in the iOS SDK, left out of the link: ' + ' '.join(mac_only), file=sys.stderr)
print('DM_FRAMEWORKS = ' + ' '.join(f'-framework {f}' for f in fws if f not in mac_only) + ' $(DM_PGO_LDFLAGS)')
