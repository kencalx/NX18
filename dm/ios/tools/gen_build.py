# Take the host's source files / header paths / frameworks from the actually expanded compile commands of dm/host/Makefile (make -n -B dmhost: the host's per-source compiles and its link, and the per-file compiles of the libraries it depends on) and generate the iOS project's build inputs,
# without hand-copying lists: when the Makefile changes, the next iOS build follows automatically.
#   Gen/src/<flat name>   symlinks to source files (excluding main.c and front_mac.m; main.c is linked separately to Gen/main/main.c and compiled with -Dmain=dm_main)
#   stdout            xcconfig lines: HEADER_SEARCH_PATHS (-I directories + the directory of every source file, so relative includes resolve as usual),
#                     OTHER_CFLAGS (-D), frameworks (only those the iOS SDK has: a Mac-only one, such as Cocoa, which the UIKit side replaces, or IOBluetooth,
#                     which only Mac code under TARGET_OS_OSX uses, would fail the link; each one left out is named on stderr)
# Usage: gen_build.py <dm/host dir> <Gen dir>
import concurrent.futures, os, re, shlex, shutil, subprocess, sys
from pathlib import Path

host, gen = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
dm_dir = os.path.dirname(host)
sys.path.insert(0, os.path.join(dm_dir, 'tools'))
import shared_cache

# Generate the game profile header and the host's shaders compiled for iOS (MSL_SDK=iphoneos: gen/msl-iphoneos, dm/gfx/tools/host_msl.py) for real first (make -n below only prints;
# GAME comes from the environment). The compile command is then the iOS one: its -I names the iOS shader header
subprocess.run(['make', '-s', '-C', host, 'game_profile', 'host_msl', 'MSL_SDK=iphoneos'], check=True)
# NO_DAV1D=1: no dav1d in the iOS app (every supported iPhone and iPad decodes AV1 in hardware; the Makefile then passes -DDM_NO_DAV1D, which hle_movie_av1.c reads)
cmd = subprocess.run(['make', '-s', '-n', '-B', '-C', host, 'dmhost', 'MSL_SDK=iphoneos', 'NO_DAV1D=1'], capture_output=True, text=True, check=True).stdout
# The host's own commands first (its per-source compiles and its link), then the per-file compile commands of the library it depends on (libvpx: its objects go to gen/vpx):
# header paths keep this order, so the host's headers are found first
lines = [shlex.split(l) for l in cmd.splitlines() if l.lstrip().startswith('clang')]
lines.sort(key=lambda t: any(a.startswith(('gen/vpx/', 'gen/zstd/', 'gen/libdeflate/', 'gen/rpmalloc/')) for a in t))
if any('third_party/dav1d' in a for t in lines for a in t): sys.exit('gen_build: dav1d in the iOS compile commands (dm/host/Makefile NO_DAV1D=1 should leave it out)')
srcs, incs, defs, fws = [], [], [], []
tp_units = []   # (abs_src_path, per_file_flags) for third_party/libvpx, third_party/zstd, third_party/libdeflate, and third_party/rpmalloc
pgo_gen, pgo_use = False, None   # the Makefile's PGO choice (NX18_PGO): the training build's instrumentation, or the profile its host objects use
for toks in lines:
    is_tp = any(a.startswith(('gen/vpx/', 'gen/zstd/', 'gen/libdeflate/', 'gen/rpmalloc/')) for a in toks)
    unit_src = None
    unit_flags = []
    i = 0
    while i < len(toks):
        t = toks[i]
        if t == '-framework': fws.append(toks[i + 1]); i += 2; continue
        if t == '-fprofile-instr-generate': pgo_gen = True
        elif t.startswith('-fprofile-instr-use='): pgo_use = os.path.normpath(os.path.join(host, t.split('=', 1)[1]))
        if t.startswith('-I'):
            d = os.path.normpath(os.path.join(host, t[2:]))
            if d not in incs: incs.append(d)
            unit_flags.append('-I' + d)
        elif t.startswith('-D'):
            if not is_tp:
                defs.append(t)
            unit_flags.append(t)
        elif t in ('-o', '-MF', '-MT', '-MQ', '-arch'):
            i += 2; continue
        elif t in ('-c', '-MMD', '-MD', '-MP') or t.startswith(('-mmacosx-version-min=', '-mcpu=', '-mtune=', '-fprofile-instr-', '-flto')):
            i += 1; continue
        elif t.endswith(('.c', '.m', '.S')):
            norm = os.path.normpath(os.path.join(host, t))
            srcs.append(norm)
            unit_src = norm
        elif t != 'clang' and not t.endswith('/clang'):
            if t.startswith(('-O', '-std=', '-f', '-W', '-m')):
                unit_flags.append(t)
        i += 1
    if unit_src is not None and is_tp:
        rel = os.path.relpath(unit_src, dm_dir)
        if rel.startswith(('third_party/libvpx/', 'third_party/zstd/', 'third_party/libdeflate/', 'third_party/rpmalloc/')):
            tp_units.append((unit_src, unit_flags))
use_lto = (not pgo_gen) and (os.environ.get('NX18_LTO', '1') not in ('0', '', 'false', 'False'))
assert srcs, 'no source files in the compile command'
dup = sorted({s for s in srcs if srcs.count(s) > 1})
if dup: sys.exit('duplicate source files in the compile command (explicit Makefile entries overlapping a wildcard?): ' + ' '.join(dup))


def _ios_minos():
    yml = Path(dm_dir) / 'ios' / 'project.yml'
    if yml.is_file():
        m = re.search(r'iOS:\s*"([^"]+)"', yml.read_text(encoding='utf-8'))
        if m: return m.group(1)
    return '27.2'


def _build_tp_lib(sdk, device):
    if os.environ.get('DM_IOS_PREBUILT', '1') == '0' or not shared_cache.enabled() or pgo_gen or not tp_units:
        return None
    cpu = subprocess.run([sys.executable, os.path.join(dm_dir, 'ios/tools/devices.py'), 'get', device, 'cpu'], capture_output=True, text=True, check=True).stdout.strip()
    minos = _ios_minos()
    sdk_ver = subprocess.run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-build-version'], capture_output=True, text=True, check=True).stdout.strip()
    clang_path = subprocess.run(['xcrun', '--sdk', 'iphoneos', '-f', 'clang'], capture_output=True, text=True, check=True).stdout.strip()
    clang_ver = subprocess.run([clang_path, '--version'], capture_output=True, text=True, check=True).stdout.strip()
    libtool_path = subprocess.run(['xcrun', '--sdk', 'iphoneos', '-f', 'libtool'], capture_output=True, text=True, check=True).stdout.strip()
    tp_files = []
    for sub in ('third_party/libvpx', 'third_party/zstd', 'third_party/libdeflate', 'third_party/rpmalloc'):
        root_dir = Path(dm_dir) / sub
        if root_dir.is_dir():
            for p in sorted(root_dir.rglob('*')):
                if p.is_file() and p.suffix in ('.c', '.h', '.S', '.s'):
                    tp_files.append(p)
    extra = [device, cpu, minos, sdk, sdk_ver, clang_ver, f'lto={int(use_lto)}']
    for s, fl in sorted(tp_units):
        extra.append(os.path.relpath(s, dm_dir))
        extra.append('\x1f'.join(fl))
    key = f'{device}-{shared_cache.digest_files(tp_files, extra)}'
    warn_flags = ['-Wno-everything', '-Wdeprecated-declarations', '-Wunguarded-availability-new',
                  '-Werror=implicit-function-declaration', '-Werror=implicit-int',
                  '-Werror=int-conversion', '-Werror=incompatible-function-pointer-types']
    with shared_cache.entry_lock('ios-tp', key) as cached:
        lib_out = cached / 'libnx18_tp.a'
        if not lib_out.is_file():
            tmp = cached.with_name(f'.{key}.tmp-{os.getpid()}')
            shutil.rmtree(tmp, ignore_errors=True)
            tmp.mkdir(parents=True, exist_ok=True)
            try:
                objs = []
                def compile_one(idx_item):
                    idx, (src_p, fl) = idx_item
                    obj = tmp / f'{idx:04d}.o'
                    has_o = any(f.startswith('-O') for f in fl)
                    cmd_c = [clang_path, '-isysroot', sdk, '-target', f'arm64-apple-ios{minos}', f'-mcpu={cpu}',
                             *(('-flto=thin',) if use_lto else ()), *([] if has_o else ['-O2']), *warn_flags, *fl, '-c', src_p, '-o', str(obj)]
                    subprocess.run(cmd_c, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                    return str(obj)
                with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 8) as pool:
                    objs = list(pool.map(compile_one, enumerate(tp_units)))
                subprocess.run([libtool_path, '-static', '-no_warning_for_no_symbols', '-o', str(tmp / 'libnx18_tp.a'), *objs], check=True)
                for obj in objs:
                    try: os.unlink(obj)
                    except OSError: pass
                if cached.is_dir():
                    shutil.rmtree(cached, ignore_errors=True)
                os.replace(tmp, cached)
                shared_cache.prune('ios-tp', keep=6)
            except BaseException:
                shutil.rmtree(tmp, ignore_errors=True)
                raise
        shared_cache.touch(cached)
        return lib_out


sdk = subprocess.run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], capture_output=True, text=True, check=True).stdout.strip()
device = os.environ.get('DM_DEVICE', 'iphone')
tp_lib = None
try:
    tp_lib = _build_tp_lib(sdk, device)
except Exception as e:
    print(f'gen_build: third-party prebuild skipped ({e}); compiling sources in Xcode', file=sys.stderr)
tp_skip = {s for s, _ in tp_units} if tp_lib is not None else set()

os.makedirs(f'{gen}/src', exist_ok=True); os.makedirs(f'{gen}/main', exist_ok=True); os.makedirs(f'{gen}/nolto', exist_ok=True)
dirs = []
want_src, want_main, want_nolto = {}, {}, {}
for s in srcs:
    d = os.path.dirname(s)
    if d not in dirs: dirs.append(d)
    b = os.path.basename(s)
    if os.path.splitext(b)[0].endswith('_mac'): continue   # Mac-only sources are kept out of iOS by the _mac naming convention (for front_mac.m, front_ios.m implements front.h; touch_mac.c is the Mac touch point script)
    if os.path.dirname(s) == os.path.normpath(os.path.join(host, '../ios/Sources')): continue   # iOS sources borrowed by the host (e.g. the touch module) are already compiled by the iOS project itself; collecting another copy would link them twice
    if s == os.path.join(host, 'main.c'): want_main['main.c'] = s; continue
    if s == os.path.join(host, 'hle_bigstack.c'): want_nolto['hle_bigstack.c'] = s; continue   # carries .alt_entry _dm_bigstack_ret: compiled -fno-lto (matching dm/host/Makefile LTO_SKIP)
    if s in tp_skip: continue
    flat = os.path.relpath(s, dm_dir).replace('/', '__')   # Same-named files in different directories do not collide
    want_src[flat] = s


shared_cache.sync_links(f'{gen}/src', want_src)
shared_cache.sync_links(f'{gen}/main', want_main)
shared_cache.sync_links(f'{gen}/nolto', want_nolto)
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
    hs = [s for s in srcs if not os.path.relpath(s, os.path.dirname(host)).startswith('third_party') and s not in (os.path.join(host, 'main.c'), os.path.join(host, 'hle_bigstack.c')) and os.path.dirname(s) != ios_src]
    names = [os.path.basename(s) for s in hs]
    links = {os.path.basename(s): os.path.relpath(s, os.path.dirname(host)).replace('/', '__') for s in hs if names.count(os.path.basename(s)) == 1}
    prof, ord_file = pgo.ios_stamped(pgo_use, os.path.join(host, 'gen/pgo'), links)
    if prof:
        pgo_flags = [f'-fprofile-instr-use="{prof}"', '-Wprofile-instr-out-of-date']
        if ord_file:
            pgo_ld = f'-Wl,-order_file,"{ord_file}"'
    else: print(f'gen_build: PGO: this toolchain cannot read {pgo_use}: the app is built without it', file=sys.stderr)
print('DM_LLVM_LTO = ' + ('YES_THIN' if use_lto else 'NO'))
print('HEADER_SEARCH_PATHS = $(inherited) ' + ' '.join(f'"{d}"' for d in incs + dirs))
defs = list(dict.fromkeys(defs))
extra_ld = []
if '-DNX18_HAS_LIBZT=1' in defs:
    libzt_dir = os.environ.get('LIBZT_DIR', '/Volumes/LaCie/tools/libzt')
    ios_libzt = os.path.join(libzt_dir, 'iphoneos', 'libzt.a')
    if os.path.isfile(ios_libzt):
        extra_ld.extend([f'"{ios_libzt}"', '-lc++'])
    else:
        print(f'gen_build: {ios_libzt} not found; building standalone iOS host without libzt', file=sys.stderr)
        defs = [d for d in defs if d != '-DNX18_HAS_LIBZT=1']
print('OTHER_CFLAGS = $(inherited) ' + ' '.join(defs + pgo_flags))   # each -D once (every host compile carries the same ones, such as -DDM_NO_DAV1D), then the PGO flags
print('DM_PGO_LDFLAGS = ' + pgo_ld)
fws = list(dict.fromkeys(fws))
mac_only = [f for f in fws if not os.path.isdir(f'{sdk}/System/Library/Frameworks/{f}.framework')]
if mac_only: print('gen_build: not in the iOS SDK, left out of the link: ' + ' '.join(mac_only), file=sys.stderr)
if tp_lib is not None:
    extra_ld.append(f'"{tp_lib}"')
if use_lto and shared_cache.enabled():
    lto_dir = shared_cache.root() / f'ios-lto-{device}'
    lto_dir.mkdir(parents=True, exist_ok=True)
    extra_ld.append(f'-Wl,-cache_path_lto,"{lto_dir}"')
print('DM_FRAMEWORKS = ' + ' '.join([f'-framework {f}' for f in fws if f not in mac_only] + extra_ld) + ' $(DM_PGO_LDFLAGS)')
