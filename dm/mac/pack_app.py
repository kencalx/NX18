#!/usr/bin/env python3
# Pack a self-contained, double-clickable Mac app of a game (the NSP script's --platform mac-app): the launcher (dm/mac/launcher.c, linked here with its settings window,
# dm/mac/Launcher.swift, and the iOS launcher's model and rows) as CFBundleExecutable, the Mac host beside it,
# and in Contents/Resources what the IPA carries (dm/ios/tools/build_ipa.sh): romfs.img (the RomFS image), msl/<b-chain.img | vk | gl> (the Mac shader libraries, named as in the IPA),
# aoc/<index>/ (DLC), pso/ (an NVN game's pipeline archive made offline for this Mac's GPU, dm/gfx/tools/pso_offline.py: the launcher hands it to the host as DM_PSO_BUNDLE),
# and dm/ (the rewritten modules and their rewriter tables, nro.tsv, the profile's shader_map.tsv / pso_manifest.tsv / c1_full.tsv / cb_extent.tsv / shader_pairs.tsv / pso_pairs.tsv, font/, env.txt,
# launcher.json: the game's launcher settings, dm/games/settings.py, which the settings window and Mac front ends show; art.jpg, logo.png, about.json and manual.pdf: the launcher's key art, the game's logo
# (shown in place of its name), its "About this game" text and the game's manual, each optional, which the NSP script settles in <build folder>/art/ and --manual),
# plus AppIcon.icns from the game's icon (sips, iconutil) and the Info.plist keys the launcher reads (DMTitleID, DMRomfsMarker, DMLanguage).
# --ui-font: the NX 18 UI font, the player's own (the NSP script's --ui-font / UI_FONT), in Resources/dm/uifont/ui.<ext> with DMUIFontFile / DMUIFontName in Info.plist: the launcher
# registers it (dm/host/ui_font.h) for its window and hands it to the host as DM_UI_FONT. Not in dm/font, the game's shared-font stand-ins. Without it the app draws with the system font.
# romfs.img, msl, aoc and pso are links into the signed data bundles in Contents/PlugIns that hold them (see Data bundles below), so that a pack which changes only the host signs in a second.
# The large folders are APFS clones (cp -c) when the app is on the same APFS volume as the build, so they take no space; plain copies otherwise.
# Signing: the new data bundles, the inner host, then the bundle (codesign --force --sign <identity>; '-' = ad-hoc), without the hardened runtime: the host maps the game's code executable, which the hardened
# runtime refuses without entitlements, and so the app cannot be notarized. The bundle is stripped of its "._name" files first: on exFAT (an external drive for the build or the app) every
# file's extended attributes live in such a file beside it, and codesign reads each one as a code object that is not signed, which fails the whole bundle.
# Usage: pack_app.py <out.app> --host <dmhost> --patched <dir> --romfs <image or dir> --msl <dir> --tables <profile dir> --font <dir> --title-id <id> --name <name> [options]
#   Reuses <out.app> while <out.app>.key matches, and otherwise each of its data bundles that still matches; writes <out.app>.partial and swaps it in at the end. Prints "step: ..." and "app: <path>[, reused (inputs unchanged)]".
import argparse, ctypes, errno, hashlib, json, os, plistlib, re, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
_REAL_HERE = HERE
sys.path.insert(0, str(HERE.parent / 'tools'))
import romfs as rfs
import shader_lib
import shared_cache
import vol_space   # the space a build may write, with what APFS frees on demand
MODULE_FILES = ('*.patched.bin', '*.fixups.tsv', '*.gates.tsv', '*.gates.bin', '*.cuts.tsv', '*.obs.tsv', '*.changed.tsv', 'nro.tsv', '*.variants', 'mods.tsv')   # what the host reads from the module folder (build_ipa.sh copies the same tables but changed.tsv: the iPhone's cheats never write code)
MSL_FILES = ('*.metallib', '*.json', '*.tsv')   # what the host reads from msl/ (not the Mac build's .metal sources or _b_build.json); an NVN game's b-<chain> goes in as one file of them (shader_lib.py)
# read beside DM_NVN_SHMAP; any of them may be absent. The shader pairs are the pipeline prebuild's (nvn_mtl.m pso_prebuild): without them the
# app makes no pulling bases, a hybrid draw has no stand-in and a new pipeline compiles on the submit thread (build_ipa.sh copies them into the IPA the same way)
TABLES = ('shader_map.tsv', 'pso_manifest.tsv', 'c1_full.tsv', 'cb_extent.tsv', 'shader_pairs.tsv', 'pso_pairs.tsv')
PSO_FILES = ('*.mtl4a', 'prebuilt.tsv', 'rest_pairs.tsv', 'standins.tsv', 'archive.tsv')   # what the app takes of pso_offline.py's output folder (standins.tsv: the host's probe of the stand-ins)
EXE = 'nxnative'   # the launcher's file name (Contents/MacOS/nxnative)
ICON_SIZES = (16, 32, 128, 256, 512)
DETRITUS = ('.DS_Store',)   # Finder leftovers beside the AppleDouble "._name" files, see detritus() and strip_detritus()


def step(msg): print(f'step: {msg}', flush=True)


def detritus(name):   # a volume without native extended attributes (exFAT, an external drive) keeps each file's attributes in a "._name" file beside it: not an input, and not something the bundle may carry
    return name.startswith('._') or name in DETRITUS


def run(cmd):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True)
    if r.returncode:
        err = (r.stderr or r.stdout).strip()
        if len(err) > 2500:
            err = err[:1000] + "\n...\n" + err[-1500:]
        raise SystemExit(f'{Path(str(cmd[0])).name} failed ({r.returncode}): {err}')
    return r.stdout


def fit(src, dst, fmt, size):   # an image → dst in the format fmt with sips, its longest side at most size: -Z only for a larger image (or one sips cannot measure), as sips -Z also enlarges a smaller one
    n = max((int(v) for v in re.findall(r'pixel(?:Width|Height):\s*(\d+)', run(['sips', '-g', 'pixelWidth', '-g', 'pixelHeight', src]) or '')), default=0)
    run(['sips', '-s', 'format', fmt, *(['-Z', size] if not n or n > size else []), src, '--out', dst])


def first_file(d):
    for root, _, files in os.walk(d):
        if files: return Path(root) / files[0]
    return None


def can_clone(src, dst_dir):   # whether src (a file such as a RomFS image, or a folder's first file) can be cloned into dst_dir (the same APFS volume)
    f = src if src.is_file() else first_file(src)   # os.walk of a file yields nothing
    if f is None: return False
    t = dst_dir / '.clone_test'
    try:
        if t.exists(): t.unlink()
        return ctypes.CDLL(None, use_errno=True).clonefile(str(f).encode(), str(t).encode(), 0) == 0
    finally:
        if t.exists(): t.unlink()


def tree_bytes(d):
    if d.is_file(): return d.stat().st_size
    return sum((Path(r) / f).stat().st_size for r, _, fs in os.walk(d) for f in fs)


def copy(srcs, dst, clone):   # cp -R of each source to dst (a new path for one folder, an existing folder for files); -c clones, -X keeps a copy's extended attributes out of the app (cp rejects -c -X together)
    cmd = ['/bin/cp', '-R'] + (['-c'] if clone else ['-X'])
    pointer = ctypes.sizeof(ctypes.c_void_p)
    def arg_bytes(p): return len(os.fsencode(p)) + 1 + pointer
    # exec's limit includes encoded strings, NULs and argv/envp pointers. Reserve 2 KiB for alignment and platform overhead (as POSIX xargs does).
    env_bytes = sum(arg_bytes(f'{k}={v}') for k, v in os.environ.items()) + pointer
    budget = os.sysconf('SC_ARG_MAX') - env_bytes - sum(arg_bytes(p) for p in cmd + [dst]) - pointer - 2048
    batch, used = [], 0
    for src in srcs:
        size = arg_bytes(src)
        if size > budget: raise SystemExit(f'copy arguments exceed ARG_MAX for {src}')
        if batch and used + size > budget:
            run(cmd + batch + [dst]); batch, used = [], 0
        batch.append(src); used += size
    if batch: run(cmd + batch + [dst])


def min_os(host):   # the host's deployment target (LC_BUILD_VERSION minos): the launcher is built for the same and Info.plist says it
    m = re.search(r'cmd LC_BUILD_VERSION.*?minos (\S+)', run(['otool', '-l', host]), re.S)
    return m.group(1) if m else '14.0'


def swift_sources():   # the settings window, with the iOS launcher's model and rows, its guide pages' web view configuration, the cloud-save report and the UI font's text styles
    return [HERE / 'Launcher.swift', HERE / 'MacFirstSync.swift', HERE.parent / 'ios/Sources/LauncherSettings.swift', HERE.parent / 'ios/Sources/LauncherRow.swift', HERE.parent / 'ios/Sources/LauncherGuideFiles.swift',
            HERE.parent / 'ios/Sources/SaveSyncReport.swift', HERE.parent / 'ios/Sources/NXFont.swift',
            # the Gate panel and what it draws with (gate-ui §13): the panel and its focus model, the looks, glass, the button glyphs and the NX 18 card
            HERE.parent / 'ios/Sources/LauncherPanel.swift', HERE.parent / 'ios/Sources/LauncherFocus.swift', HERE.parent / 'ios/Sources/NX18Look.swift',
            HERE.parent / 'ios/Sources/NX18Glass.swift', HERE.parent / 'ios/Sources/NXButtonGlyph.swift', HERE.parent / 'ios/Sources/NXButtonGlyphData.swift',
            HERE.parent / 'ios/Sources/NX18Card.swift', HERE.parent / 'ios/Sources/NX18Profile.swift',
            HERE.parent / 'ios/Sources/GameDocuments.swift',   # the player's documents on the Manual pill
            HERE.parent / 'ios/Sources/ArtFocus.swift']   # the key art's framing (the banner's Adjust Art)


def notices():   # the third-party notices (dm/tools/third_party_notices.py), which every app carries as Resources/dm/ThirdPartyNotices.txt: the window's Acknowledgements (Launcher.swift)
    return HERE.parent / 'ios/Resources/ThirdPartyNotices.txt'


def build_launcher(out, minos, clang, swiftc, sdk):   # launcher.c's main and the host's cloud-save code (its send after the host exits), linked by swiftc with the settings window (no Swift main: -parse-as-library)
    def compile_into(dst, mod_cache):
        with tempfile.TemporaryDirectory(dir=Path(dst).parent) as t:
            objs = [Path(t) / 'launcher.o', Path(t) / 'save_sync.o']
            for obj, src in zip(objs, (HERE / 'launcher.c', HERE.parent / 'host/save_sync.c')):
                run([clang, '-isysroot', sdk, '-arch', 'arm64', f'-mmacosx-version-min={minos}', '-O2', '-Wall', '-I', HERE.parent / 'host', '-c', '-o', obj, src])
            run([swiftc, '-sdk', sdk, '-target', f'arm64-apple-macos{minos}', '-O', '-swift-version', '6', '-parse-as-library', '-module-cache-path', mod_cache,
                 '-o', dst, *swift_sources(), *objs, '-framework', 'CoreFoundation', '-framework', 'CoreText', '-framework', 'AppKit', '-framework', 'SwiftUI', '-framework', 'WebKit', '-framework', 'GameController', '-framework', 'AuthenticationServices'])

    if not shared_cache.enabled() or HERE != _REAL_HERE:
        with tempfile.TemporaryDirectory(dir=out.parents[3]) as t:
            compile_into(out, Path(t) / 'module-cache')
        return
    srcs = [HERE / 'launcher.c', HERE.parent / 'host/save_sync.c', HERE.parent / 'host/save_sync.h', HERE.parent / 'host/ui_font.h', *swift_sources()]
    key = shared_cache.digest_files(srcs, [str(minos), str(sdk), run([clang, '--version']), run([swiftc, '--version'])])
    with shared_cache.entry_lock('mac-launcher', key) as cached:
        mod_cache = shared_cache.root() / 'mac-swift-modcache'
        mod_cache.mkdir(parents=True, exist_ok=True)
        if not (cached / EXE).is_file():
            tmp = cached.with_name(f'.{key}.tmp-{os.getpid()}')
            shutil.rmtree(tmp, ignore_errors=True)
            tmp.mkdir(parents=True, exist_ok=True)
            try:
                compile_into(tmp / EXE, mod_cache)
                if cached.is_dir():
                    shutil.rmtree(cached, ignore_errors=True)
                os.replace(tmp, cached)
                shared_cache.prune('mac-launcher', keep=4)
            except BaseException:
                shutil.rmtree(tmp, ignore_errors=True)
                raise
        shared_cache.touch(cached)
        shared_cache.clone_or_copy(cached / EXE, Path(out))
        os.chmod(out, 0o755)


def make_icns(jpg, out):   # the game's icon (256x256 JPEG; or the NX 18 icon, a 1024x1024 PNG, when the game has none) at every size an .icns holds
    with tempfile.TemporaryDirectory(dir=out.parent) as t:
        s = Path(t) / 'AppIcon.iconset'; s.mkdir()
        for n in ICON_SIZES:
            for k, suffix in ((1, ''), (2, '@2x')):
                run(['sips', '-s', 'format', 'png', '-z', n * k, n * k, jpg, '--out', s / f'icon_{n}x{n}{suffix}.png'])
        run(['iconutil', '-c', 'icns', s, '-o', out])


def settings_rules(listed):   # DMSettings: what the launcher accepts as each setting's saved choice (docs/frontends.md, Saved choices)
    rules = []
    for s in listed:
        if s['kind'] == 'range': rules.append({'env': s['env'], 'min': float(s['min']), 'max': float(s['max'])})
        elif s['kind'] == 'choice': rules.append({'env': s['env'], 'values': [o[0] for o in s['options']]})
        elif s['kind'] == 'toggle': rules.append({'env': s['env'], 'values': [s.get('on', '1'), s.get('off', '0')]})
    return rules


def info_plist(a, minos, icon):
    # LSSupportsGameMode on again (owner, 2026-12-02): on macOS 27.3 an OoT run held 60 fps in Game Mode with GPU p50 13.6 ms against 14.1 off, no clock collapse (docs/reference/frame-rate.md,
    # macOS Game Mode holds the GPU at its lowest clock: the 27.2 finding and the recheck)
    p = {'CFBundleName': a.name, 'CFBundleDisplayName': a.name, 'CFBundleIdentifier': a.bundle_id or f'org.nx18.{a.title_id.lower()}',
         'CFBundleVersion': a.version or '1.0', 'CFBundleShortVersionString': a.version or '1.0', 'CFBundlePackageType': 'APPL', 'CFBundleExecutable': EXE,
         'CFBundleInfoDictionaryVersion': '6.0', 'LSMinimumSystemVersion': minos, 'LSArchitecturePriority': ['arm64'], 'NSHighResolutionCapable': True,
         'NSBluetoothAlwaysUsageDescription': 'Connect Switch 2 Joy-Con and Pro Controllers over Bluetooth.',
         'NSLocalNetworkUsageDescription': 'Discovers and connects to local multiplayer rooms over Wi-Fi and Apple Peer-to-Peer.',
         'NSBonjourServices': ['_nx18ldn._tcp'],
         'LSApplicationCategoryType': a.category or 'public.app-category.games', 'LSSupportsGameMode': True, 'DMTitleID': a.title_id.upper(), 'DMRomfsMarker': a.marker or '', 'DMLanguage': a.lang or 'en-US', 'DMSaveSyncChoice': 1}
    if icon: p['CFBundleIconFile'] = 'AppIcon'
    if a.ui_font:   # the UI font in the app and its PostScript name (launcher.c, dm/host/ui_font.h)
        p['DMUIFontFile'] = ui_font_file(a.ui_font)
        if a.ui_font_name: p['DMUIFontName'] = a.ui_font_name
    if a.settings:
        listed = json.loads(Path(a.settings).read_text(encoding='utf-8'))['settings']
        p['DMSettings'] = settings_rules(listed)
        lang = next((s['default'] for s in listed if s['env'] == 'DM_LANG'), None)
        if lang: p['DMLanguage'] = lang   # the Game language row's default: --lang, or the game's first language when it lacks that one (settings.py), with or without the window
    return p


UI_FONT_SUFFIXES = ('.ttf', '.otf', '.ttc')


def ui_font_file(font):   # the UI font's path in Resources: a fixed name that says nothing of the font, with its own extension
    suffix = Path(font).suffix.lower()
    if suffix not in UI_FONT_SUFFIXES: raise SystemExit(f'the UI font must be a .ttf, .otf or .ttc file: {font}')
    return f'dm/uifont/ui{suffix}'


def new_build_id():   # G17: 8 characters in two groups (7K4Q-92XD), with no 0/O or 1/I
    import secrets
    abc = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    return ''.join(secrets.choice(abc) for _ in range(4)) + '-' + ''.join(secrets.choice(abc) for _ in range(4))


def source_commit():   # DMCommit: the checkout that packed the app (scripts/bug_report.py reads it), short hash, +dirty with uncommitted changes to tracked files; None outside a checkout
    repo = HERE.parent.parent
    try:
        head = subprocess.run(['git', '-C', repo, 'rev-parse', '--short=12', 'HEAD'], capture_output=True, text=True, check=True).stdout.strip()
        dirty = subprocess.run(['git', '-C', repo, 'status', '--porcelain', '--untracked-files=no'], capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError): return None
    return head + ('+dirty' if dirty else '') if head else None


def strip_detritus(app):   # the "._name" files a copy from or onto an exFAT volume leaves in the bundle: codesign reads each one as a code object and refuses the bundle ("code object is not signed at all")
    for parent, _, files in os.walk(app):
        for n in files:
            if detritus(n):
                try: (Path(parent) / n).unlink()
                except OSError: pass   # a ._ file the volume maps to the attributes of the file it belongs to: gone with them


def sign(app, identity, codesign, nested=()):   # the new data bundles and the inner host first, then the bundle (its resources and the launcher); no --options runtime (see the top)
    strip_detritus(app)   # before codesign reads the bundle, so that a build folder or an output folder on exFAT is not a signing failure
    for target in (*nested, app / 'Contents/MacOS/dmhost', app):
        try: run([codesign, '--force', '--sign', identity, target])
        except SystemExit as e:
            if not any(s in str(e) for s in ('detritus', '._', 'not signed at all')): raise
            subprocess.run(['xattr', '-cr', str(app)], capture_output=True)   # Finder information or resource forks on copied files: codesign refuses them
            strip_detritus(app)
            run([codesign, '--force', '--sign', identity, target])
    strip_detritus(app)   # codesign sets an attribute on what it signs, which is a "._name" file again on exFAT: the signature still verifies without it, and a later --force would refuse it


# Data bundles: the game's large files, RomFS (24 GB for Ocarina of Time), shader libraries, pipeline archive and DLC, each in a code bundle of its own in Contents/PlugIns
# (<name>.bundle: an Info.plist and the files in Contents/Resources, no executable), with a symbolic link at their usual place in Contents/Resources, so the launcher, the host and
# bug_report.py read the same paths. The app's signature seals a nested bundle by its code directory hash alone and does not read its files again, so a pack that changes only the host
# (the usual one) signs in about a second instead of reading every byte of the game again: on a USB SSD codesign read 38 GB at about 80 MB/s, 7-8 minutes a pack (upstream PR #2673,
# M1 Pro, Ocarina of Time). A bundle of the app being replaced is cloned with its signature when the last pack made it from the same inputs and its files are as that pack left them
# (both recorded in <out.app>.key): the app's seal holds the bundle by its code hash only, so a file changed in it since would go into the new app unseen (codesign --verify --deep finds
# it, by reading it all). Otherwise it is filled and signed anew. The other programs of a game of several programs have their RomFS in bundles of their own, their libraries in
# ShaderLibraries. Links and nested signing work on APFS and on exFAT (the LaCie build drive): the links are relative, and strip_detritus removes the "._name" files before each signing
DATA_FORMAT = 'nx18 data bundle 1'


def data_bundle(contents, name): return contents / 'PlugIns' / f'{name}.bundle'


def data_reused(old_app, previous, name, key, dst):
    """Clone the bundle <name> of the app being replaced to dst when the last pack (previous: its <out.app>.key) made it from these inputs (key) and its files are as that pack left
    them → True"""
    if not old_app or not isinstance(previous, dict) or not isinstance(previous.get('data'), dict) or previous['data'].get(name) != key or not isinstance(previous.get('app'), list): return False
    b = data_bundle(old_app / 'Contents', name); top = str(b.relative_to(old_app))
    want = {('.' if r[0] == top else r[0][len(top) + 1:]): r[1:] for r in previous['app'] if isinstance(r, list) and r and isinstance(r[0], str) and (r[0] == top or r[0].startswith(top + '/'))}
    try:
        if not want or {r[0]: r[1:] for r in inventory(b)} != want: return False   # a file changed, added or removed since
    except OSError: return False
    dst.parent.mkdir(parents=True, exist_ok=True)
    copy([b], dst, can_clone(b / 'Contents/Info.plist', dst.parent))
    return True


def data_shell(dst, name, bundle_id):
    """An empty data bundle at dst, its files to go into dst/Contents/Resources"""
    (dst / 'Contents/Resources').mkdir(parents=True)
    (dst / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': f'{bundle_id}.data.{name.lower()}', 'CFBundleName': name, 'CFBundlePackageType': 'BNDL',
                                                             'CFBundleInfoDictionaryVersion': '6.0'}))


def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''): h.update(b)
    return h.hexdigest()


def file_row(p, by_stat=False):
    """A selected file in the reuse keys: its mode, its link target, and its content's digest, or for a large file its size and times (a write changes its ctime, which nothing sets back)"""
    st = p.stat()
    return [str(p), st.st_mode, *([st.st_size, st.st_mtime_ns, st.st_ctime_ns] if by_stat else [digest(p)]), os.readlink(p) if p.is_symlink() else None]


def inventory(root):
    """Stat trees avoid reading multi-GB game data, and detect changes to executable modes in the app."""
    def walk_error(e): raise e
    paths = [root]
    for parent, dirs, files in (os.walk(root, onerror=walk_error) if root.is_dir() else []):
        paths.extend(Path(parent) / n for n in dirs + files)
    rows = []
    for p in sorted(paths):
        s = p.lstat()
        rows.append([str(p.relative_to(root)), s.st_mode, s.st_size, s.st_mtime_ns, s.st_ctime_ns,
                     os.readlink(p) if stat.S_ISLNK(s.st_mode) else ''])
    return rows


def is_chain_library(msl): return shader_lib.name_of(msl).startswith('b-')


def msl_inputs(msl):
    """The input files of the shader libraries, which the reuse key follows: the library's one file, or the folder's files that go in. [] when no library is among them"""
    if is_chain_library(msl) and str(shader_lib.view(msl)).endswith('.img'): return [Path(shader_lib.image_of(msl))] if any(n.endswith('.metallib') for n in shader_lib.app_files(msl)) else []
    files = sorted(p for pat in MSL_FILES for p in Path(msl).glob(pat) if p.is_file() and p.name != '_b_build.json' and not detritus(p.name))
    return files if any(p.suffix == '.metallib' for p in files) else []


def copy_msl(msl, msls, dst, clone):
    """The shader libraries to dst, msl/<their name> in the app: an NVN game's as the one file dst.img, of what the host reads. Writing it costs the space of a copy, not a clone, as it leaves out the Mac build's sources"""
    if is_chain_library(msl): shader_lib.subset(msl, f'{dst}.img'); return
    dst.mkdir(parents=True); copy(msls, dst, clone)


def selected_inputs(a):
    """Resolve once: these same lists supply both the reuse key and the copies."""
    for name in ('patched', 'romfs', 'romfs_programs', 'msl', 'tables', 'font', 'aoc', 'pso'):
        p = getattr(a, name)
        if p and not (rfs.Path(p).is_dir() if name == 'romfs' else shader_lib.exists(p) if name == 'msl' else Path(p).is_dir()): raise SystemExit(f'no {name} directory at {p}')
    if a.marker and not (rfs.Path(a.romfs) / a.marker).exists(): raise SystemExit(f'no RomFS at {a.romfs} (missing {a.marker})')
    mods = sorted({p for pat in MODULE_FILES for p in Path(a.patched).glob(pat) if not detritus(p.name)})
    if not any(p.name.endswith('.patched.bin') for p in mods): raise SystemExit(f'no rewritten module in {a.patched}')
    for p in mods:
        if p.name.endswith('.patched.bin') and not p.with_name(p.name.removesuffix('.patched.bin') + '.fixups.tsv').is_file():
            raise SystemExit(f'no rewriter fixups for {p}')
    msls = msl_inputs(a.msl)
    if not msls: raise SystemExit(f'no shader libraries at {a.msl}')
    pso = sorted({p for pat in PSO_FILES for p in Path(a.pso).glob(pat) if not detritus(p.name)}) if a.pso else []
    if a.pso and (not any(p.suffix == '.mtl4a' for p in pso) or not (Path(a.pso) / 'prebuilt.tsv').is_file()):
        raise SystemExit(f'no pipeline archive with its prebuilt.tsv in {a.pso}')
    tables = []
    for n in TABLES:
        tp = Path(a.tables) / n
        if tp.is_file():
            tables.append(tp)
        elif n == 'pso_manifest.tsv':
            gz = Path(a.tables) / (n + '.gz')
            if gz.is_file(): tables.append(gz)
    pairs = Path(a.pso_pairs) if a.pso_pairs and not any(p.name == 'pso_pairs.tsv' for p in tables) else None
    fonts = sorted(p for p in Path(a.font).glob('*.ttf') if not detritus(p.name))
    files = [Path(a.host)] + mods + msls + pso + tables + fonts + ([pairs] if pairs else [])
    files += [Path(p) for p in (a.env_file, a.settings, a.icon, a.art, a.logo, a.about, a.facts, a.manual, a.ui_font) if p]
    for p in files:
        if not p.is_file(): raise SystemExit(f'no input file at {p}')
    return mods, msls, pso, tables, pairs, fonts, files


def staging_path(out, suffix='.partial'):
    """Hidden path beside out for in-progress staging (.partial) or non-APFS swap backup (.old).
    A leading dot keeps macOS Dock's ECDirectory from caching the staging inode as a plain folder before replace_app renames/swaps it to <name>.app.
    The '.nx18-' prefix avoids AppleDouble '._*' names when an app name starts with '_'."""
    return out.with_name(f'.nx18-{out.name}{suffix}')


def replace_app(tmp, out):
    if out.exists():
        # RENAME_SWAP exchanges complete directories atomically; a failed swap leaves the old app at out.
        swap = ctypes.CDLL(None, use_errno=True).renamex_np
        swap.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
        swap.restype = ctypes.c_int
        if swap(os.fsencode(tmp), os.fsencode(out), 2):
            err = ctypes.get_errno()
            if err not in (errno.ENOTSUP, errno.EOPNOTSUPP): raise OSError(err, os.strerror(err), str(out))
            swap_by_moves(tmp, out)   # a volume without RENAME_SWAP (Mac OS Extended, Journaled: [Errno 45])
    else:
        tmp.rename(out)


def swap_by_moves(tmp, out):
    """The state RENAME_SWAP leaves, made with plain renames in out's folder: the new app at out and the old one at tmp. The old app moves aside, the new one moves in, and the old one
    takes tmp's place. A step that fails undoes the ones before it, so out is the old app again (or still) and tmp the new one. Unlike the swap this is not atomic: a process killed between
    the first two renames leaves no app at out and the old one at <out>.old, a fixed name (as <out>.partial is) so that the next replacement clears what was left there."""
    aside = staging_path(out, '.old')
    shutil.rmtree(aside, ignore_errors=True)
    out.rename(aside)
    try:
        tmp.rename(out)
    except BaseException:
        aside.rename(out)
        raise
    try:
        aside.rename(tmp)
    except BaseException:
        out.rename(tmp); aside.rename(out)
        raise


def pack(a):
    out = Path(a.out).resolve()
    if out.suffix != '.app': raise SystemExit(f'the output must end in .app: {out}')
    key_file = out.with_name(out.name + '.key')
    try:
        previous = json.loads(key_file.read_text())
    except (OSError, ValueError): previous = None
    try:
        a = argparse.Namespace(**vars(a))
        if a.ui_font: ui_font_file(a.ui_font)   # its extension, before anything is built
        for name in ('out', 'host', 'patched', 'romfs', 'romfs_programs', 'msl', 'tables', 'font', 'aoc', 'pso', 'pso_pairs', 'env_file', 'settings', 'icon', 'art', 'logo', 'about', 'facts', 'manual', 'html', 'ui_font'):
            if getattr(a, name): setattr(a, name, str(Path(getattr(a, name)).resolve()))
        mods, msls, pso, tables, pairs, fonts, files = selected_inputs(a)
        # --program: the other programs of a game of several programs (index, rewritten modules, RomFS, shader libraries, tables, offline pages; tab-separated), which go in beside the first's as one app
        programs = []
        for row in a.program or []:
            n, patched, prom, pmsl, ptab, phtml = row.split('\t')
            pa = argparse.Namespace(**{**vars(a), 'patched': patched, 'romfs': prom, 'msl': pmsl, 'tables': ptab, 'pso': None, 'pso_pairs': None, 'aoc': None, 'marker': None})
            pmods, pmsls, _, ptables, _, _, pfiles = selected_inputs(pa)
            programs.append((n, Path(prom), Path(pmsl), Path(phtml), pmods, pmsls, ptables)); files += pfiles
        clang = Path(run(['xcrun', '--find', 'clang']).strip()).resolve()
        swiftc = Path(run(['xcrun', '--find', 'swiftc']).strip())   # not resolved: the driver is a link to swift-frontend, which acts by its name
        sdk = Path(run(['xcrun', '--sdk', 'macosx', '--show-sdk-path']).strip()).resolve()
        if not clang.is_file() or not swiftc.is_file() or not sdk.is_dir(): raise SystemExit(f'no compiler or SDK at {clang}, {swiftc}, {sdk}')
        codesign = shutil.which('codesign')
        if not codesign: raise SystemExit('codesign is not available')
        codesign = Path(codesign).resolve()
        minos = min_os(a.host)
        nx18_manual = HERE.parent.parent / 'docs/manual/NX18-Manual.pdf'
        sources = [Path(__file__).resolve(), HERE / 'launcher.c', HERE.parent / 'host/romfs_image.h', HERE.parent / 'host/save_sync.c', HERE.parent / 'host/save_sync.h', HERE.parent / 'host/ui_font.h', HERE.parent / 'host/log_redirect.h', HERE.parent / 'tools/romfs.py', notices()] + ([nx18_manual] if nx18_manual.is_file() else []) + swift_sources()
        large = {*msls, *pso, *(p for x in programs for p in x[5])}   # the shader libraries and pipeline archives (13.5 GB for Ocarina of Time): by stat, as the RomFS trees below
        commit = source_commit()   # the reuse key and Info.plist's DMCommit name the same checkout snapshot (upstream NXNative 5572329f3)
        inputs = {'options': vars(a), 'source_commit': commit, 'files': [file_row(p, p in large) for p in files + sources],
                  'trees': [(p, inventory(Path(p))) for p in (a.romfs, a.romfs_programs, a.aoc, a.html, *(str(x[1]) for x in programs), *(str(x[3]) for x in programs)) if p and Path(p).exists()],
                  'tools': [[str(c), c.stat().st_mode, c.stat().st_size, c.stat().st_mtime_ns, c.stat().st_ctime_ns, run([c, '--version']).strip()] for c in (clang, swiftc)] + [
                            str(sdk), run(['xcrun', '--sdk', 'macosx', '--show-sdk-version']).strip(),
                            str(codesign), codesign.stat().st_mode, digest(codesign), minos]}
        key = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()
        if out.is_dir() and isinstance(previous, dict) and previous.get('inputs') == key and previous.get('app') == inventory(out):
            print(f'app: {out}, reused (inputs unchanged)', flush=True)
            return
    except BaseException:
        key_file.unlink(missing_ok=True)
        raise
    key_file.unlink(missing_ok=True)   # no failed attempt may leave a valid reuse key
    tmp = staging_path(out, '.partial')
    shutil.rmtree(tmp, ignore_errors=True)
    swapped = False
    try:
        c = tmp / 'Contents'; mac, res = c / 'MacOS', c / 'Resources'; dm = res / 'dm'
        for d in (mac, dm / 'font'): d.mkdir(parents=True)
        romfs, msl, aoc = Path(a.romfs), Path(a.msl), Path(a.aoc) if a.aoc else None
        romfs_programs = Path(a.romfs_programs) if a.romfs_programs else None
        # each source is probed on its own, as they may lie on different volumes; cp -c copies what it cannot clone, so a probe decides only the free-space check and the step line
        trees, lists = {'romfs': romfs, 'romfs_programs': romfs_programs, 'aoc': aoc}, {'mods': mods, 'msl': msls, 'pso': pso}
        clone = {k: bool(d) and can_clone(d, res) for k, d in trees.items()} | {k: bool(ps) and can_clone(ps[0], res) for k, ps in lists.items()}
        if is_chain_library(msl): clone['msl'] = False   # copy_msl writes it, which the free-space check below counts
        need = sum(tree_bytes(d) for k, d in trees.items() if d and not clone[k]) + sum(p.stat().st_size for k, ps in lists.items() if not clone[k] for p in ps)
        if need:
            free = vol_space.free_bytes(res)
            if need + (1 << 30) > free: raise SystemExit(f'the app needs {need / 2**30:.1f} GB on the volume of {out.parent} (no APFS clones from the build there) and {free / 2**30:.1f} GB are free')
        step(f'launcher and host ({"clones" if clone["romfs"] else "copies"} of the game files)')
        build_launcher(mac / EXE, minos, clang, swiftc, sdk)
        shutil.copy(a.host, mac / 'dmhost')   # data and mode, not the build's extended attributes (copy2 would carry them into the app)
        copy(mods, dm, clone['mods'])
        if tables: copy(tables, dm, False)
        if pairs: shutil.copyfile(pairs, dm / 'pso_pairs.tsv')   # the split's copy, for a profile without the table
        if fonts: copy(fonts, dm / 'font', False)
        if a.env_file: shutil.copyfile(a.env_file, dm / 'env.txt')
        if a.settings: shutil.copyfile(a.settings, dm / 'launcher.json')
        shutil.copyfile(notices(), dm / 'ThirdPartyNotices.txt')
        if a.art:   # the launcher's key art: the NSP script's art.jpg as it is (a JPEG, longest side at most 1920), any other image converted as build_ipa.sh does; optional, so a sips failure is a line, as there
            if Path(a.art).suffix.lower() in ('.jpg', '.jpeg'): shutil.copyfile(a.art, dm / 'art.jpg')
            else:
                try: fit(a.art, dm / 'art.jpg', 'jpeg', 1920)
                except SystemExit as e: (dm / 'art.jpg').unlink(missing_ok=True); print(f'[RED] launcher art: cannot pack {a.art} ({e}); the app is built without it (the launcher blurs the icon)', flush=True)
        if a.art_focus and (dm / 'art.jpg').is_file():   # the art's framing (the NSP script's --art-focus, already x,y,zoom): Resources/dm/art_focus.json, which the window's own framing (launcher.artFocus) replaces
            try:
                x, y, z = (float(v) for v in a.art_focus.split(','))
                (dm / 'art_focus.json').write_text(json.dumps({'x': x, 'y': y, 'zoom': z}) + '\n')
            except ValueError: print(f'[RED] launcher art framing: {a.art_focus} is not x,y,zoom; the app is built with the middle of the art', flush=True)
        if a.logo:   # the game's logo, shown in place of its name: the NSP script's logo.png as it is (a PNG, longest side at most 1200), any other image (a WebP) converted to a PNG keeping its alpha, as build_ipa.sh does; a failure is a line
            if Path(a.logo).suffix.lower() == '.png': shutil.copyfile(a.logo, dm / 'logo.png')
            else:
                try: fit(a.logo, dm / 'logo.png', 'png', 1200)
                except SystemExit as e: (dm / 'logo.png').unlink(missing_ok=True); print(f'[RED] launcher logo: cannot pack {a.logo} ({e}); the app is built without it (the launcher shows the game\'s name)', flush=True)
        if a.about: shutil.copyfile(a.about, dm / 'about.json')
        if a.facts: shutil.copyfile(a.facts, dm / 'facts.json')   # About this game's facts: age ratings, tested line, known issue, mod credits
        if a.manual: shutil.copyfile(a.manual, dm / 'manual.pdf')
        nx18_manual = HERE.parent.parent / 'docs/manual/NX18-Manual.pdf'   # the NX 18 Manual, on the NX 18 card (NX18Card.swift NX18Manual)
        if nx18_manual.is_file(): shutil.copyfile(nx18_manual, dm / 'nx18-manual.pdf')
        if a.ui_font: (dm / 'uifont').mkdir(); shutil.copyfile(a.ui_font, res / ui_font_file(a.ui_font))   # data only: no extended attributes of the player's copy
        msl_dst = res / 'msl' / (a.msl_name or msl.name)
        old_app = out if out.is_dir() else None
        took = {f[0]: f[1:] for f in inputs['files']}   # what the app's key took of each selected file
        common = [DATA_FORMAT, a.sign, str(codesign), digest(codesign), a.bundle_id or a.title_id]
        data, fresh = {}, []   # each data bundle's key, for <out.app>.key; the bundles filled in this pack, signed below
        def place(name, top, label, inputs, fill):   # one item's files: into its data bundle (made, or cloned from the old app), linked at Resources/<top>
            b = data_bundle(c, name); link = res / top
            data[name] = hashlib.sha256(json.dumps(common + [name, top, inputs], sort_keys=True).encode()).hexdigest()
            if data_reused(old_app, previous, name, data[name], b): step(f'{label} (reused, signed)')
            else:
                step(label); data_shell(b, name, a.bundle_id or f'org.nx18.{a.title_id.lower()}'); (b / 'Contents/Resources' / top).parent.mkdir(parents=True, exist_ok=True)
                fill(b / 'Contents/Resources' / top); fresh.append(b)
            link.parent.mkdir(parents=True, exist_ok=True); link.symlink_to(os.path.relpath(b / 'Contents/Resources' / top, link.parent))
        def fill_msl(d):   # the libraries of every program: msl/<library>, msl/p<N>/<library>
            d.mkdir(parents=True); copy_msl(msl, msls, d / msl_dst.name, clone['msl'])
            for n, _, pmsl, _, _, pmsls, _ in programs: (d / f'p{n}').mkdir(); copy_msl(pmsl, pmsls, d / f'p{n}' / pmsl.name, can_clone(pmsls[0], res))
        lib_code = [digest(Path(shader_lib.__file__)), digest(Path(rfs.__file__))]   # what writes a chain library's one file
        place('ShaderLibraries', 'msl', 'shader libraries', [lib_code, msl_dst.name, [took[str(p)] for p in msls], [(x[0], x[2].name, [took[str(p)] for p in x[5]]) for x in programs]], fill_msl)
        if aoc: place('AddOnContent', 'aoc', 'add-on content', inventory(aoc), lambda d: copy([aoc], d, clone['aoc']))
        if pso: place('PipelineArchive', 'pso', 'pipeline archive', [took[str(p)] for p in pso], lambda d: (d.mkdir(parents=True), copy(pso, d, clone['pso'])))
        rtop = 'romfs.img' if romfs.is_file() else 'romfs'
        place('GameData', rtop, 'game files', inventory(romfs), lambda d: copy([romfs], d, clone['romfs']))
        if romfs_programs:
            place('ProgramRomFS', 'romfs_programs', 'program game files', inventory(romfs_programs), lambda d: copy([romfs_programs], d, clone['romfs_programs']))
        if a.html and Path(a.html).is_dir(): copy([Path(a.html)], res / 'html', False)   # the offline pages, beside the RomFS where the host looks for them (hle_web.c)
        # The other programs: p<N>/ (RomFS in the data bundle GameData<N>, offline pages), msl/p<N>/<library> (in ShaderLibraries), dm/p<N>/ (modules, tables), and the table of them all, which the
        # launcher makes DM_PROGRAMS (launcher.c, hle_oe.c): @R@ Resources, @C@ Contents, @S@ the app's Application Support folder
        if programs:
            rows = ['# The programs of this game (dm/mac/pack_app.py; hle_oe.c DM_PROGRAMS)',
                    '\t'.join(['0', 'exe=@C@/MacOS/dmhost', 'arg=@R@/dm', 'cwd=@S@', f'DM_ROMFS=@R@/{rtop}', 'DM_MSL_DIR=@R@/msl'] + (['DM_NVN_SHMAP=@R@/dm/shader_map.tsv'] if (dm / 'shader_map.tsv').is_file() else []) + (['DM_PSO_BUNDLE=@R@/pso'] if pso else []))]
            for n, prom, pmsl, phtml, pmods, _, ptables in programs:
                pdm, ptop = dm / f'p{n}', f'p{n}/{"romfs.img" if prom.is_file() else "romfs"}'
                pdm.mkdir(parents=True); copy(pmods, pdm, can_clone(pmods[0], res)); copy(ptables, pdm, False)
                place(f'GameData{n}', ptop, f'program {n} game files', inventory(prom), lambda d, prom=prom: copy([prom], d, can_clone(prom, res)))
                if phtml.is_dir(): copy([phtml], res / f'p{n}/html', False)
                rows.append('\t'.join([n, 'exe=@C@/MacOS/dmhost', f'arg=@R@/dm/p{n}', 'cwd=@S@', f'DM_ROMFS=@R@/{ptop}', f'DM_MSL_DIR=@R@/msl/p{n}', f'DM_NVN_SHMAP=@R@/dm/p{n}/shader_map.tsv', f'DM_PROGRAM={n}']))
            (dm / 'programs.tsv').write_text('\n'.join(rows) + '\n')
        icon = bool(a.icon)
        if icon: step('icon'); make_icns(a.icon, res / 'AppIcon.icns')
        info = info_plist(a, minos, icon)
        info['DMModuleFiles'] = [p.name for p in mods]
        if commit: info['DMCommit'] = commit
        rel = (HERE.parent / 'RELEASE').read_text().strip().splitlines()[0] if (HERE.parent / 'RELEASE').is_file() else ''
        if rel: info['DMRelease'] = rel   # NX 18's release name (dm/RELEASE), shown on the Gate beside the game's version with the commit
        if msl_dst.name.startswith('b-'): info['DMChain'] = msl_dst.name[2:]   # the library chain the app carries
        if a.built_by: info['DMBuiltBy'] = a.built_by   # G17: the builder's Profile name at build time (the NSP script's build_stamp)
        info['DMBuildID'] = a.build_id or new_build_id()   # and a build ID, new for every build
        (c / 'Info.plist').write_bytes(plistlib.dumps(info))
        (c / 'PkgInfo').write_text('APPL????')
        step(f'signing ({"ad-hoc" if a.sign == "-" else a.sign})'); sign(tmp, a.sign, codesign, fresh)   # a new data bundle is read whole once; the app's signature then takes its hash
        had_old = out.exists()
        replace_app(tmp, out)
        swapped = True
    except BaseException:
        if not swapped:
            shutil.rmtree(tmp, ignore_errors=True)
        raise
    key_tmp = key_file.with_name(key_file.name + '.partial')
    try:
        key_tmp.write_text(json.dumps({'inputs': key, 'data': data, 'app': inventory(out)}, sort_keys=True) + '\n')
        key_tmp.replace(key_file)
    except BaseException:
        if had_old: replace_app(tmp, out)
        else: out.rename(tmp)
        raise
    finally:
        key_tmp.unlink(missing_ok=True)
    shutil.rmtree(tmp, ignore_errors=True)   # the old app after a successful swap
    print(f'app: {out}', flush=True)


def parse(argv):
    ap = argparse.ArgumentParser(prog='pack_app.py', description='Pack a self-contained Mac app of a game')
    ap.add_argument('out', help='the app (<name>.app)')
    ap.add_argument('--host', required=True, help='the Mac host built for the profile')
    ap.add_argument('--patched', required=True, help='the rewritten modules (patch_nso.py output)')
    ap.add_argument('--romfs', required=True, help='the RomFS of the packed version')
    ap.add_argument('--romfs-programs', help='sibling program RomFS images or folders (<idx>.img) for multi-program Switch 2 Editions')
    ap.add_argument('--msl', required=True, help='the Mac shader libraries: <shader>/cache/b-<chain>')
    ap.add_argument('--msl-name', help='its folder name in the app (default: its own)')
    ap.add_argument('--tables', required=True, help='the game profile folder (shader_map.tsv and the tables beside it)')
    ap.add_argument('--font', required=True, help='the folder of the shared-font stand-ins (nintendo_ext.ttf)')
    ap.add_argument('--aoc', help='the DLC RomFS images or folders by index')
    ap.add_argument('--pso', help='the pipeline archive made offline for this Mac (pso_offline.py --platform macos output: <arch>.mtl4a, prebuilt.tsv)')
    ap.add_argument('--pso-pairs', help='pso_pairs.tsv for a profile that has none (the shader split\'s copy)')
    ap.add_argument('--html', help='the offline HTML pages (nx_extract --html), which go beside the RomFS')
    ap.add_argument('--program', action='append', help='another program of a game of several programs: index, rewritten modules, RomFS, Mac shader libraries, tables, offline pages (tab-separated)')
    ap.add_argument('--env-file', help='environment switches baked in (Resources/dm/env.txt)')
    ap.add_argument('--settings', help='the game\'s launcher settings (dm/games/settings.py output; Resources/dm/launcher.json, which the Mac front end reads)')
    ap.add_argument('--title-id', required=True); ap.add_argument('--name', required=True)
    ap.add_argument('--version'); ap.add_argument('--bundle-id'); ap.add_argument('--category'); ap.add_argument('--lang'); ap.add_argument('--marker', help='the profile\'s romfs_marker')
    ap.add_argument('--icon', help='the game icon (icon.jpg from the control data)')
    ap.add_argument('--art', help='the launcher\'s key art, a JPEG or PNG (Resources/dm/art.jpg; the NSP script\'s <build folder>/art/art.jpg)')
    ap.add_argument('--art-focus', help='the key art\'s framing, x,y,zoom (Resources/dm/art_focus.json; the NSP script\'s --art-focus); without it the window shows the middle of the art')
    ap.add_argument('--logo', help='the game\'s logo, which the launcher shows in place of its name: a PNG or WebP with transparency (Resources/dm/logo.png; the NSP script\'s <build folder>/art/logo.png)')
    ap.add_argument('--facts', help="About this game's facts (Resources/dm/facts.json; dm/tools/about_facts.py)")
    ap.add_argument('--about', help='the launcher\'s "About this game" text (Resources/dm/about.json; the NSP script\'s <build folder>/art/about.json)')
    ap.add_argument('--manual', help='the game\'s manual, a PDF (Resources/dm/manual.pdf)')
    ap.add_argument('--ui-font', help='the NX 18 UI font, a TTF, OTF or TTC of the player\'s own (Resources/dm/uifont/ui.<ext>; the NSP script\'s --ui-font / UI_FONT); default: the system font')
    ap.add_argument('--built-by', help='the builder\'s Profile name at build time (Info.plist DMBuiltBy, G17)')
    ap.add_argument('--build-id', help='the build ID (Info.plist DMBuildID); one is made when none is given')
    ap.add_argument('--ui-font-name', help='its PostScript name (Info.plist DMUIFontName; the NSP script reads it with fontTools)')
    ap.add_argument('--sign', default='-', help='codesign identity (default: - = ad-hoc)')
    return ap.parse_args(argv)


if __name__ == '__main__':
    pack(parse(sys.argv[1:]))
