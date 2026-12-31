#!/usr/bin/env python3
# Game profiles: dm/games/<base game title ID>/game.tsv (key <TAB> values..., lines starting with # are comments) + the shader tables (and patches.py, the rewriter's patches of the game's builds) in the same folder. The shader tools, the host build, iOS packaging and the NSP script take each game's constants from here.
# Usage: game.py list (list all profiles); game.py <id> <key> [<default>] (print that key's value, for shell; without a default a missing key is an error); game.py header <id> <out.h> (generate the host's game_profile.h);
#   game.py modules <id> <folder of rewritten modules> (the modules to load from it: the build row of its main's build, else the profile's modules);
#   game.py dir <id> (print the profile folder); game.py link <id> <link> (point a symlink at the profile folder: make cannot take paths with spaces)
#   From Python: import game; g = game.load() (takes DM_GAME; there is no default game: unset is an error that lists the profiles); game.by_title(title ID); g.get / g.words / g.int / g.builds() / g.table(file name)
# DM_GAMES_DIR (folders separated by os.pathsep: ':', ';' on Windows, where ':' is part of a drive letter; a JSON array of path strings when any folder holds os.pathsep or starts with '[',
#   or a single existing folder path even when it holds os.pathsep, e.g. a macOS folder whose Finder name holds '/') adds profile folders outside the repository, searched after dm/games:
#   the NSP script writes a provisional profile for a game without one into
#   <NSP folder>/<id>_build/profile/<id>/ and points DM_GAMES_DIR at <id>_build/profile, so the shader tools, the host build and build_ipa.sh all find it.
#   DM_GAMES_FIRST=1 searches DM_GAMES_DIR before dm/games (the NSP script's --provisional: a provisional profile for a game that has one in dm/games, to test the guesses)
import json, os, re, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


class Game:
    def __init__(self, d):
        self.dir = Path(d).resolve(); self.id = self.dir.name; self.rows = []
        for line in (self.dir / 'game.tsv').read_text(encoding='utf-8').splitlines():
            if not line.strip() or line.lstrip().startswith('#'): continue
            c = line.split('\t'); self.rows.append((c[0].strip(), [v.strip() for v in c[1:]]))

    def values(self, key):   # every row of this key (keys such as build repeat)
        return [v for k, v in self.rows if k == key]

    def get(self, key, default=None):
        r = self.values(key)
        if r: return '\t'.join(r[0])
        if default is None: raise KeyError(f'{self.dir / "game.tsv"} has no key {key}')
        return default

    def words(self, key, default=None): return self.get(key, default).split()
    def int(self, key): return int(self.get(key), 0)
    def table(self, name): return self.dir / name

    @property
    def title_id(self): return int(self.get('title_id'), 16)

    def builds(self):
        """{version: {'display': display version, module name: build ID, ...}}"""
        out = {}
        for ver, disp, *mods in self.values('build'):
            out[ver] = dict([('display', disp)] + [tuple(m.split('=', 1)) for m in mods])
        return out

    def build_modules(self):
        """{main build ID: [modules]} for each build row with a main: the modules that build has, in the load order of modules (Mario Kart World: the base game's main subsdk0 sdk,
        1.8.0's main subsdk0 subsdk1 sdk). A row may name modules the profile does not load (Hades' subsdk0 and subsdk1): they stay unloaded"""
        order, out = self.words('modules'), {}
        for b in self.builds().values():
            if 'main' in b: out[b['main']] = [m for m in order if m in b]
        return out

    def modules_in(self, folder):   # the modules of the profile a version's ExeFS (or its rewritten modules' folder) holds, in load order: a game's versions may differ in modules
        folder = Path(folder)
        return [m for m in self.words('modules', 'main') if (folder / m).is_file() or (folder / f'{m}.patched.bin').is_file()]

    def pairs(self, key):   # "a=b c=d" → [(a, b), (c, d)]
        return [tuple(w.split('=', 1)) for w in self.words(key)]


def parse_games_dir(value):
    """Parse a DM_GAMES_DIR string into profile-root Paths.
    Accepts a JSON array of path strings (used when any entry holds os.pathsep or starts with '['), a single existing directory path even when it holds os.pathsep
    (Finder shows ':' in a name as '/'), or the usual os.pathsep-separated list."""
    if not value: return []
    if value.startswith('['):
        try:
            items = json.loads(value)
        except ValueError:
            items = None
        if isinstance(items, list) and all(isinstance(p, str) for p in items):
            return [Path(p) for p in items if p]
    if os.pathsep in value and Path(value).is_dir():
        return [Path(value)]
    return [Path(p) for p in value.split(os.pathsep) if p]


def join_games_dir(dirs):
    """Format profile-root directories for DM_GAMES_DIR, preserving order and dropping blanks and duplicates.
    Uses os.pathsep when every entry is plain; switches to a JSON array when any entry holds os.pathsep or starts with '['."""
    out = []
    for d in dirs:
        s = str(d) if d else ''
        if s and s not in out: out.append(s)
    if not out: return ''
    if any(os.pathsep in s or s.startswith('[') for s in out):
        return json.dumps(out)
    return os.pathsep.join(out)


def extra_dirs(env=None):   # profile folders outside the repository (DM_GAMES_DIR), searched after dm/games
    return parse_games_dir((os.environ if env is None else env).get('DM_GAMES_DIR', ''))


def search_dirs():   # dm/games, then DM_GAMES_DIR; DM_GAMES_FIRST=1 the other way round
    return extra_dirs() + [HERE] if os.environ.get('DM_GAMES_FIRST') else [HERE] + extra_dirs()


def find_dir(name):   # the profile folder of a title ID (the first of search_dirs that has it); a path is taken as is
    if os.sep in str(name): return Path(name)
    return next((d / name for d in search_dirs() if (d / name / 'game.tsv').exists()), HERE / name)


def load(name=None):
    name = name or os.environ.get('DM_GAME')
    if not name:   # there is no default game
        have = ', '.join(f'{g.id} ({g.get("name", "")})' for g in all_games())
        raise SystemExit(f'[RED] DM_GAME is not set: pick a game profile by base game title ID: {have}')
    d = find_dir(name)
    if not (d / 'game.tsv').exists():   # profile folders are named after the base game's title ID (the old names smbw / fe_engage are gone)
        have = ', '.join(f'{g.id} ({g.get("name", "")})' for g in all_games())
        raise SystemExit(f'[RED] no game profile {d / "game.tsv"} (DM_GAME / GAME take the base game title ID: {have})')
    return Game(d)


def all_games(skip=()):   # skip: profile folders left out (the NSP script's own provisional and derived profiles, which it never takes as registered ones)
    out, seen, skip = [], set(), {Path(d).resolve() for d in skip}
    for root in search_dirs():
        if not root.is_dir() or root.resolve() in skip: continue
        for d in sorted(root.iterdir()):
            if (d / 'game.tsv').exists() and d.name not in seen: seen.add(d.name); out.append(Game(d))
    return out


def by_title(tid, skip=()):
    return next((g for g in all_games(skip) if g.title_id == tid), None)


def by_build(main_id, skip=()):   # the profile whose build rows register this main build ID (a release of the same build under another title ID: the NSP script's same_build)
    return next((g for g in all_games(skip) if any(b.get('main') == main_id for b in g.builds().values())), None)


# The upscaler network (NDSR), by where the shader map found each key: the compute shaders of an NDSR pack (shader_split.py ndsr_shaders: a source ending in #NDSR@<offset>), whatever
# ships it. The pack is a library several engines carry under their own names: agl's agl_ndsr.pck (Donkey Kong Bananza, Splatoon Raiders, Mario Kart World, Nintendo Switch Sports Resort)
# and its siblings agl_ndsr_vr.pck and agl_ndsr_vr_light.pck (Ocarina of Time), Kirby Air Riders' and Fast Fusion's .ndsr files (the same 20 networks), Star Fox's nested in a VIPR container
# (Splatoon Raiders' 20), and the pack inside nn::ndve's movie file. Being named only lets the host read a shader's colour from its code; one whose colour it does not know, or a dispatch
# it cannot draw, runs as the game's (nvn_mtl.m up_mfx_color, up_mfx_encode)
UPSCALER_SOURCE = re.compile(r'#NDSR@0x[0-9a-f]+$')


def upscaler_keys(g):
    """the game's own upscaler shaders, from its shader map (shader_split.py's source column): sorted 16-digit keys, none without a map"""
    p = g.table('shader_map.tsv')
    if not p.exists(): return []
    keys = set()
    for line in p.read_text(encoding='utf-8').splitlines():
        c = line.split('\t')
        if len(c) >= 5 and c[2] == 'compute' and UPSCALER_SOURCE.search(c[4]) and re.fullmatch(r'[0-9a-f]{16}', c[3]): keys.add(c[3])
    return sorted(keys)


SHARPEN = ('off', 'low', 'medium', 'high')   # present_sharpen's values, in the order of DM_PRESENT_SHARPEN's levels 0 to 3 (nvn_upscale_pick.h sharp_parse)
VI_BUFMAX = ('720', '1080', '1440', '2160')   # vi_bufmax's heights, in the order of the display buffer tiers 0 to 3 (hle_vi.c k_buf_max_res)


def header(g):
    """game_profile.h of a profile: one profile's constants, or with the key programs (a multi-program application packed as one game: Super Mario 3D All-Stars) a table of its programs' profiles"""
    return header_multi([(0, g)] + [(int(n), load(i)) for n, i in g.pairs('programs')]) if g.get('programs', '') else header_one(g)


def header_multi(progs):
    """One host over the programs of a multi-program application: every program's constants in one table, dm_games, and DM_GAME_* macros that read the entry of the running program
    (dm_game_cur, main.c: DM_PROGRAM, program 0 without it). progs: [(program index, profile)], program 0 first. A host switches programs by starting again (hle_oe.c), so the entry never changes in a run"""
    rows, keys = [], []
    for n, g in progs:
        d = {m[1]: m[2] for m in (re.match(r'#define (DM_GAME_\w+) (.*)$', ln) for ln in header_one(g).splitlines()) if m}
        rows.append((n, g, d)); keys += [k for k in d if k not in keys]
    ARR = {'DM_GAME_MODULES': 0, 'DM_GAME_BUILD_MODULES': 2, 'DM_GAME_DISPLAY_VERSIONS': 2}   # brace lists, of strings (their entries in rows of 2 for the two), each padded with NULLs in the table
    for k in ('DM_GAME_SHARED_FONT_TTF', 'DM_GAME_NVN_API_MAJOR', 'DM_GAME_NVN_API_MINOR'):
        if k in keys: sys.exit(f'{k}: a key behind this macro (shared_font, device_api) is tested by the preprocessor and cannot differ per program; not supported with programs')
    typ = lambda v: 'const char *' if v.startswith('"') else 'uint64_t ' if v.endswith('ull') else 'int '
    fld = lambda k: k[len('DM_GAME_'):].lower()
    # A macro's size in the table: the longest list among the programs
    strs = lambda v: re.findall(r'"(?:[^"\\]|\\.)*"', v)
    sz = {k: max(len(strs(d.get(k, ''))) for _, _, d in rows) for k in ARR}
    scalars = [k for k in keys if k not in ARR]
    for k in scalars:
        vs = {typ(d[k]) for _, _, d in rows if k in d}
        if len(vs) > 1: sys.exit(f'{k}: different types among the programs')
    L = [f'// Generated by dm/games/game.py from the profiles of programs {", ".join(f"{n} ({g.id})" for n, g, _ in rows)}; do not edit', '#pragma once', '#include <stdint.h>', '#include <stddef.h>', '#define DM_GAME_MULTI 1',
         'typedef struct { int program; ' + ' '.join(f'{typ(next(d[k] for _, _, d in rows if k in d))}{fld(k)};' for k in scalars) + ' ' + ' '.join(f'const char *{fld(k)}[{sz[k] or 1}];' for k in ARR) + ' } dm_game_t;']
    ents = []
    for n, g, d in rows:
        ents.append('    {' + f'.program = {n}, ' + ', '.join(f'.{fld(k)} = {d[k]}' for k in scalars if k in d) + ', ' + ', '.join(f'.{fld(k)} = {{{", ".join(strs(d.get(k, "")))}}}' for k in ARR) + '},')
    L += ['static const dm_game_t dm_games[] __attribute__((unused)) = {', *ents, '};',
          'const dm_game_t *dm_game_cur(void);   // main.c: the entry of the program DM_PROGRAM names']
    L += [f'#define {k} (dm_game_cur()->{fld(k)})' for k in scalars]
    L += [f'#define {k} {{' + ', '.join(f'dm_game_cur()->{fld(k)}[{i}]' for i in range(sz[k])) + '}' for k in ARR]
    return '\n'.join(L + [''])


# The game's own cvar overlay served from the profile (hle_fs.c game_cvar_mount; game_cvar.h): cvar_file names the RomFS file a game reads its console variables from at start (a JSON
# object, Star Fox's /veclipse_build.cvar), and each cvar row <set> <name>=<value> one variable the host serves in it for that set: balanced (the default: DM_GAME_CVAR_SET unset or
# empty), battery (DM_GAME_CVAR_SET=battery, the Battery Saver preset); off (Quality) serves none. A value is a JSON literal: true, false, a number, or a string without spaces
CVAR_SETS = ('balanced', 'battery')
CVAR_VALUE = r'true|false|-?\d+(\.\d+)?([eE][-+]?\d+)?|"[^"\\\s;]*"'
def cvar_rows(g):
    """(file, [(set, name, value)]) of the profile's cvar overlay: ('', []) without one"""
    f, rows = g.get('cvar_file', ''), []
    if f and not re.fullmatch(r'(/[\w.-]+)+', f): sys.exit(f'{g.id}: cvar_file must be a RomFS path (/<name>[/<name>...]): {f}')
    for r in g.values('cvar'):
        m = re.fullmatch(r'([a-z]+)\t([a-z][a-z0-9_]*(?:\.[a-z0-9_]+)+)=(.+)', '\t'.join(r))
        if not m or m[1] not in CVAR_SETS or not re.fullmatch(CVAR_VALUE, m[3]): sys.exit(f'{g.id}: cvar takes <{"|".join(CVAR_SETS)}> <name>=<true|false|number|"string">: {" ".join(r)}')
        if any(s == m[1] and n == m[2] for s, n, _ in rows): sys.exit(f'{g.id}: cvar {m[1]} {m[2]} given twice')
        rows.append((m[1], m[2], m[3]))
    if rows and not f: sys.exit(f'{g.id}: cvar rows need cvar_file, the RomFS file they are served in')
    return f, rows


def header_one(g):
    """the host's game_profile.h: the profile constants the host uses, as macros"""
    q = lambda s: '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'
    mods = g.words('modules')
    vers = ', '.join('{' + q(b['main']) + ', ' + q(b['display']) + '}' for b in g.builds().values() if 'main' in b)
    pi = g.get('present_interval', 'game')   # present interval: game = as the game sets it (as on the Switch), display = one frame per display tick
    if pi not in ('game', 'display'): sys.exit(f'{g.id}: present_interval must be game or display: {pi}')
    pic = g.get('present_interval_choice', 'off')   # on: the launcher offers Frame rate 30 / 60 as DM_PRESENT_INTERVAL game / display (a game whose logic runs on its own clock, checked at both rates); on60: the same, starting at 60 (Balanced and Quality), Battery Saver at 30
    if pic not in ('on', 'on60', 'off'): sys.exit(f'{g.id}: present_interval_choice must be on, on60 or off: {pic}')
    if pic != 'off' and int(g.get('fps_target', '0') or 0): sys.exit(f'{g.id}: present_interval_choice and fps_target both make a Frame rate row: give the profile one of them')
    if pic != 'off' and pi != 'game': sys.exit(f'{g.id}: present_interval_choice offers 30 / 60 itself (its row starts at 30, DM_PRESENT_INTERVAL game): leave present_interval at game')
    ft = g.get('fps_target', '0')   # frame rate cap of the rewriter's frame step (FRAME_STEP in the profile's patches.py: Tears of the Kingdom 1.4.3, Breath of the Wild 1.9.0) or of the engine's own frame limit (hle_fpslock.c): 0 = the game's own step, 30 / 60
    if ft not in ('0', '30', '60'): sys.exit(f'{g.id}: fps_target must be 0, 30 or 60: {ft}')
    fm = g.get('fps_max', '60')   # the highest rate fps_target and the player's Frame rate may take: 120 only for a game checked at that speed (hle_nvn.c fps_high)
    if fm not in ('60', '120'): sys.exit(f'{g.id}: fps_max must be 60 or 120: {fm}')
    fh = g.get('fps_hold', 'on')   # whether the frame step may hold a frame longer than the cap's vsyncs when frames come late (hle_nvn.c fstep_tick): on / off
    if fh not in ('on', 'off'): sys.exit(f'{g.id}: fps_hold must be on or off: {fh}')
    fhb = g.get('fps_hold_backoff', 'double')   # the waits after a held probe's run at hold 1 that ended early (nvn_fstep.h FSTEP_BURST_N; DM_FPS_HOLD_BACKOFF overrides): double (doubled up to 8 s) / burst (a short CPU burst paid back at hold 1)
    if fhb not in ('double', 'burst'): sys.exit(f'{g.id}: fps_hold_backoff must be double or burst: {fhb}')
    frs = g.get('fps_resume', 'off')   # the frame across a stay in the background on time and owing nothing, the 30 after it not stepping the hold up (nvn_fstep.h nvn_fstep.away; DM_FPS_RESUME overrides): on / off
    if frs not in ('on', 'off'): sys.exit(f'{g.id}: fps_resume must be on or off: {frs}')
    f40 = g.get('fps_40', 'off')   # the game is checked at 40 fps (its frame step stub counts ticks of 1/120 s, FRAME_STEP_120): the heat ladder's 40 fps rung and DM_FPS_40 (hle_nvn.c fps40_ok): on / off
    if f40 not in ('on', 'off'): sys.exit(f'{g.id}: fps_40 must be on or off: {f40}')
    rrt = g.get('replay_rt', 'off')   # a time-constraint policy for the NVN queue replay and encode threads, sized to their CPU time per frame (hle_nvn.c nvn_rtw_tick; DM_REPLAY_RT overrides): on / off
    if rrt not in ('on', 'off'): sys.exit(f'{g.id}: replay_rt must be on or off: {rrt}')
    yst = g.get('yield_storm', 'count')   # runs of yields with no other work past 500 µs (hle_thread.c ystorm_note; DM_YIELD_STORM overrides): count (counted for the power line) / sleep (each further yield sleeps up to 50 µs)
    if yst not in ('count', 'sleep'): sys.exit(f'{g.id}: yield_storm must be count or sleep: {yst}')
    fwg = g.get('frame_wg', 'off')   # the frame deadline told through a work interval (frame_wg.c, hle_nvn.c frame_wg_on; DM_FRAME_WG overrides; needs DM_RT on): on / off
    if fwg not in ('on', 'off'): sys.exit(f'{g.id}: frame_wg must be on or off: {fwg}')
    rsp = g.get('replay_spares', 'off')   # 32 spare command copies (16 MB in all) and 64 spare pool tables instead of 4 and 16, the newest table dropped when all are in flight (nvn_queue.inc nvn_replay_spares; DM_REPLAY_SPARES overrides): on / off
    if rsp not in ('on', 'off'): sys.exit(f'{g.id}: replay_spares must be on or off: {rsp}')
    dzc = g.get('depth_zero_copy', 'off')   # new single-sample Depth16 / Depth32F textures zeroed by copies from the zero buffer, not a clear pass (nvn_mtl.m tex_zero_fill; DM_DEPTH_ZERO_COPY overrides): on / off
    if dzc not in ('on', 'off'): sys.exit(f'{g.id}: depth_zero_copy must be on or off: {dzc}')
    dlz = g.get('depth_lazy', 'off')   # single-sample 2D Depth16 / Depth32F textures of 64 MB or more made placement sparse, tiles mapped where the GPU writes (nvn_mtl.m lz_make; DM_NVN_DEPTH_LAZY overrides): on / off
    if dlz not in ('on', 'off'): sys.exit(f'{g.id}: depth_lazy must be on or off: {dlz}')
    pik = g.get('pool_ids_8k', 'off')   # a pool table's lists of IDs to take again hold 8,192 IDs, as one patch takes, instead of 1,024 (nvn_mtl.m pool_ids_max; DM_POOL_IDS_8K overrides): on / off
    if pik not in ('on', 'off'): sys.exit(f'{g.id}: pool_ids_8k must be on or off: {pik}')
    gtb = g.get('ghost_table', '512')   # textures of finalized texture objects replay still resolves, at most, the least recently used going first (nvn_mtl.m ghost_cap; DM_NVN_GHOST overrides): 64 to 8192
    if not (gtb.isdigit() and 64 <= int(gtb) <= 8192): sys.exit(f'{g.id}: ghost_table must be a number of textures from 64 to 8192 (512 without the key): {gtb}')
    upsl = g.get('upload_slots', '3')   # upload batch slots in rotation, how many batches the submit thread may be ahead of the GPU (nvn_mtl.m up_slots_pick; DM_NVN_UP_SLOTS overrides): 3 to 16
    if not (upsl.isdigit() and 3 <= int(upsl) <= 16): sys.exit(f'{g.id}: upload_slots must be a number of slots from 3 to 16 (3 without the key): {upsl}')
    utp = g.get('ue_texture_pool', '0')   # Unreal's r.Streaming.PoolSize in MB, raised to this on the Mac (hle_uecvar.c; DM_UE_TEXTURE_POOL overrides, and turns it on for iOS): 0 = the game's own pool
    if not utp.isdigit(): sys.exit(f"{g.id}: ue_texture_pool must be megabytes (0 = the game's own pool): {utp}")
    ufb = g.get('ue_fence_block_ms', '0')   # Unreal's g.TimeToBlockOnRenderFence in ms, written to this (hle_uecvar.c; DM_UE_FENCE_BLOCK_MS overrides): 0 = the game's own (1)
    if not ufb.isdigit() or int(ufb) > 33: sys.exit(f"{g.id}: ue_fence_block_ms must be 0 (the game's own) to 33 ms: {ufb}")
    ufc = g.get('ue_fps_cvar', 't.MaxFPS')   # the Unreal console variable the host writes fps_target into (hle_fpslock.c; found by name by the rewriter, ue_cvar.py NAMES): a game's own frame limit its settings apply to t.MaxFPS
    if not re.fullmatch(r'[A-Za-z][A-Za-z0-9_.]{0,30}', ufc): sys.exit(f'{g.id}: ue_fps_cvar must be a console variable name: {ufc}')
    ps = g.get('present_snap', 'off')   # present snapshots by default (nvn_mtl.m mtl_snap_on; DM_PRESENT_SNAP and the iOS launcher's Frame buffering override it): on / off
    if ps not in ('on', 'off'): sys.exit(f'{g.id}: present_snap must be on or off: {ps}')
    # DM_PRESENT_TRIM's K by default (nvn_mtl.m present_trim_k; DM_PRESENT_TRIM in the environment or Documents/env.txt overrides it): 0 = off, else 30 to 600 display-link ticks.
    # Without the key -1, the host's default: 60 on iOS, off on the Mac (an explicit 0 stays off on iOS too)
    ptr = g.get('present_trim', '-1')
    if g.values('present_trim') and not (ptr == '0' or (ptr.isdigit() and 30 <= int(ptr) <= 600)):   # fewer than 30 ticks risks dropping frames frame-time jitter alone leaves waiting (PR #31's case); more than 600, ten seconds at 60 Hz, trims nothing a player would notice
        sys.exit(f'{g.id}: present_trim must be 0 (off) or 30 to 600 display-link ticks: {ptr}')
    psh = g.get('present_sharpen', 'off')   # the present's Sharpening by default (nvn_mtl.m present_sharpen; DM_PRESENT_SHARPEN and the launcher's Sharpening override it): off / low / medium / high
    if psh not in SHARPEN: sys.exit(f'{g.id}: present_sharpen must be off, low, medium or high: {psh}')
    pup = g.get('present_upscale', 'off')   # the present's Upscaling by default (nvn_mtl.m fx_mode; DM_PRESENT_UPSCALE and the launcher's Upscaling override it): off / metalfx
    if pup not in ('off', 'metalfx'): sys.exit(f'{g.id}: present_upscale must be off or metalfx: {pup}')
    paa = g.get('post_aa', 'off')   # the present's edge smoothing by default (nvn_mtl.m aa_mode, CMAA2; DM_POST_AA and the launcher's Anti-aliasing override it): off / edge / edge-sharp
    if paa not in ('off', 'edge', 'edge-sharp'): sys.exit(f'{g.id}: post_aa must be off, edge or edge-sharp: {paa}')
    uwc = g.get('ultrawide_cost', 'none')   # what the launcher's Ultrawide (a mod of the ultrawide role, settings.tsv DM_MOD_ULTRAWIDE) was measured to cost this game on an iPhone: none / fps (it drops below 60 fps where the game held 60 without it; the row's hint says so)
    if uwc not in ('none', 'fps'): sys.exit(f'{g.id}: ultrawide_cost must be none or fps: {uwc}')
    # pso_mtl4 is retired: every pipeline is built through MTL4Compiler, on iOS and on the Mac. Upstream profiles still carry it, so it is tolerated: on silently, any other
    # value with a warning, never an error (the profile builds as if it were on)
    p4 = g.get('pso_mtl4', 'on')
    if p4 != 'on': print(f'{g.id}: pso_mtl4 {p4} ignored: pipelines are always built through MTL4Compiler', file=sys.stderr)
    pg = g.words('pso_gpu', '')   # GPU architectures the app gets the pipeline archive made offline for (the NSP script's --gpu, build_ipa.sh): these instead of the default g19p, the A20 / A20 Pro of the iPhone 18 family (e.g. 'g18p' for the A19 / A19 Pro of the iPhone 17 family); unset → the default. Whitespace-separated tokens, with or without the applegpu_ prefix
    if pg and (len(pg) > 4 or any(w == 'none' or not re.fullmatch(r'(applegpu_)?[A-Za-z0-9]+', w) for w in pg)):
        sys.exit(f"{g.id}: pso_gpu takes 1-4 whitespace-separated GPU architectures such as 'g18p applegpu_g19p' (each an optional applegpu_ prefix then an alphanumeric token; there is no none: omit the key for g19p, or build with DM_PSO_GPUS=none / --gpu none for no archive): {pg}")
    et = g.get('enc_thread', 'off')   # Metal encoding on its own thread on the Mac by default (nvn_rec.h rec_on; on iOS it is on for every game; DM_NVN_ENC_THREAD overrides): on / off
    if et not in ('on', 'off'): sys.exit(f'{g.id}: enc_thread must be on or off: {et}')
    cp = g.get('core_preempt', 'off')   # same-core preemption approximation (hle_thread.c): on / off
    if cp not in ('on', 'off'): sys.exit(f'{g.id}: core_preempt must be on or off: {cp}')
    aba = g.get('alloc_big_align', 'off')   # nn::mem::StandardAllocator::Allocate aligns blocks of 64 KB or more to 64 KB (hle_os.c; Vanillaware's memory pool storage): on / off
    if aba not in ('on', 'off'): sys.exit(f'{g.id}: alloc_big_align must be on or off: {aba}')
    mvr = g.get('movie_restart', 'off')   # a VideoToolbox movie session iOS invalidated in the background (-12903) dropped and started again at the next key frame (hle_movie.c movie_vt_restart; DM_MOVIE_RESTART overrides): on / off
    if mvr not in ('on', 'off'): sys.exit(f'{g.id}: movie_restart must be on or off: {mvr}')
    sf = g.get('shared_font', 'bfttf')   # what the shared-font address points at (hle_sdk16.c): bfttf = 8-byte header + TTF, ttf = the TTF alone
    if sf not in ('bfttf', 'ttf'): sys.exit(f'{g.id}: shared_font must be bfttf or ttf: {sf}')
    pl = g.get('pad_layout', 'simple')   # the virtual gamepad's first layout (DmGamepad.m; afterwards whatever the player switched to in game is kept): simple = 2D, full = 3D (D-pad, right stick, L3 / R3),
    if pl not in ('simple', 'full', 'touch'): sys.exit(f'{g.id}: pad_layout must be simple, full or touch: {pl}')   # touch = Tap (no control: every touch goes to the game's touch screen)
    sks = g.get('shader_key_skip', '')   # control-section bytes the shader keys hash as zeros, <offset>+<length> (hle_nvn.c keys_hash, shader_split.py key_ctl; Batman: Arkham Knight: GLSLC's compile information, 0x770+0x78)
    m = re.fullmatch(r'(0x[0-9a-fA-F]+|\d+)\+(0x[0-9a-fA-F]+|\d+)', sks) if sks else None
    if sks and (not m or not 0x30 <= int(m[1], 0) or not 0 < int(m[2], 0) or int(m[1], 0) + int(m[2], 0) > 0x880 or (int(m[1], 0) < 0x760 and int(m[1], 0) + int(m[2], 0) > 0x700)):   # not over +0x700..+0x75f, the code area and compute fields the tools read
        sys.exit(f'{g.id}: shader_key_skip takes <offset>+<length> within the first 0x880 bytes of the control section, past its header (+0x30) and clear of +0x700..+0x75f: {sks}')
    sko, skl = (int(m[1], 0), int(m[2], 0)) if m else (0, 0)
    aui = g.words('aspect_ui_prefixes', '')   # Ultrawide's camera: the vertex shaders (their keys' first 8 hex digits) that draw the HUD onto a floating-point final picture (nvn_mtl.m aspect_ui)
    if any(not re.fullmatch(r'[0-9a-f]{8}', p) for p in aui): sys.exit(f'{g.id}: aspect_ui_prefixes takes 8 lowercase hex digits per vertex shader key: {" ".join(aui)}')
    rcd = g.get('render_cond', 'off')   # NVN conditional rendering evaluated at replay, timestamp reports with counter 0 (nvn_mtl.m OP_RENDER_COND): on / off
    if rcd not in ('on', 'off'): sys.exit(f'{g.id}: render_cond must be on or off: {rcd}')
    # the profile's patches.py gives its render-scale stubs the host's live factor (ctx.live_scale = 1: Breath of the Wild, Tears of the Kingdom), so a build of it whose fixups
    # table lacks LIVE_SCALE is from before it and a repack gives it the heat ladder's resolution rungs (hle_nvn.c scale_lever's line says so; not a profile key)
    pp = g.dir / 'patches.py'
    lsp = int(pp.is_file() and re.search(r'^[^#\n]*\bctx\.live_scale\s*=\s*1\b', pp.read_text(encoding='utf-8'), re.M) is not None)
    hgs = g.get('heat_gpu_stretch', 'off')   # the heat ladder's resolution rungs and the GPU clock rescue through the GPU time the game's own dynamic resolution reads, stretched (hle_nvn.c scale_set, nvn_mtl.m post_run; NX18-X2.0 heat-ladder.md §6): on / off
    if hgs not in ('on', 'off'): sys.exit(f'{g.id}: heat_gpu_stretch must be on or off: {hgs}')
    dgs = g.get('drs_gpu_scale', 'off')   # the GPU headroom controller (nvn_drs_gpu.h) through the game's live render scale lever, the stretch or the +0x14 stubs: its factor composes with the heat's (hle_nvn.c drs_gpu_tick; DM_DRS_GPU_SCALE=0, Quality's preset line, turns it off)
    if dgs not in ('on', 'off') or (dgs == 'on' and hgs != 'on' and not lsp): sys.exit(f'{g.id}: drs_gpu_scale must be on or off, and on needs heat_gpu_stretch on or a patches.py with ctx.live_scale = 1: {dgs}')
    gts_s = g.get('gpu_time_scale', '1')   # the GPU time between the game's counter reports read at this factor, under the heat stretch (nvn_heat.h nvn_scale_stretch_at, nvn_mtl.m post_run; DM_GPU_TIME_SCALE overrides): 0.25 to 1, needs heat_gpu_stretch on
    try: gts = float(gts_s)
    except ValueError: gts = -1.0
    if not (0.25 <= gts <= 1) or (gts != 1 and hgs != 'on'): sys.exit(f'{g.id}: gpu_time_scale must be from 0.25 to 1, and below 1 needs heat_gpu_stretch on: {gts_s}')
    # Passes drawn every other frame (nvn_pass_alt.h, nvn_mtl.m rp_begin_ex_): off, or shapes joined by commas (at most 4), each <W>x<H>:<colour>/<depth> (Metal pixel formats; DM_NVN_PASS_ALT=0
    # turns these off) or cube:<colour> (any level and face of a cube texture in that format, no depth; DM_NVN_CUBE_ALT=0 turns these off)
    pal = g.get('pass_alternate', 'off'); pas = []
    for sh in ([] if pal == 'off' else pal.split(',')):
        pam, pcm = re.fullmatch(r'(\d+)x(\d+):(\d+)/(\d+)', sh), re.fullmatch(r'cube:(\d+)', sh)
        if pam and all(0 < int(v) < 65536 for v in pam.groups()): pas.append((*(int(v) for v in pam.groups()), 0))
        elif pcm and 0 < int(pcm[1]) < 65536: pas.append((0, 0, int(pcm[1]), 0, 1))
        else: sys.exit(f'{g.id}: pass_alternate must be off or shapes joined by commas, each <W>x<H>:<colour>/<depth> or cube:<colour> (Metal pixel formats): {pal}')
    if len(pas) > 4 or len(set(pas)) != len(pas): sys.exit(f'{g.id}: pass_alternate takes at most 4 shapes, none twice: {pal}')
    # Passes drawn every other frame by the game's call site (nvn_mtl.m pa_site_drop / rp_begin_ex_, hle_nvn.c nvn_pass_site_alt; off unless DM_NVN_PASS_ALT_LR=1, a preset's switch): off, or
    # <main build ID>:<offset>,... (at most 32, none twice; the main of a build row), each a return address main+offset as DM_NVN_PASSDUMP and DM_NVN_GPUPROF print a pass's site or its caller (DM_NVN_PASS_LR)
    pls = g.get('pass_alternate_sites', 'off'); plm = re.fullmatch(r'([0-9a-f]{32}):((?:0x[0-9a-f]+,)*0x[0-9a-f]+)', pls) if pls != 'off' else None
    plo = [int(x, 16) for x in plm[2].split(',')] if plm else []
    if pls != 'off' and (not plm or len(plo) > 32 or len(set(plo)) != len(plo) or any(not 0 < o <= 0x7ffffffc or o % 4 for o in plo)):
        sys.exit(f'{g.id}: pass_alternate_sites must be off or <main build ID>:<offset>,<offset>... (at most 32 aligned return address offsets, none twice): {pls}')
    if plm and plm[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:   # the offsets are of one build's code: a typo or a build the profile lost would name nothing
        sys.exit(f'{g.id}: pass_alternate_sites names main build {plm[1]}, which no build row of the profile has')
    # The engine's bind wrappers a pass's call site is named past (hle_nvn.c site_pick, DM_NVN_PASS_LR): off, or <main build ID>:<start>-<end>,... (at most 8 ranges of main offsets, each
    # start below its end, both aligned, none overlapping; the main of a build row). A SetRenderTargets whose return address lies in one is named by the first return address up the guest's
    # frame chain outside them (at most 8 frames), and its caller, so that one wrapper's hundreds of callers stay apart (Pokémon Pokopia's two KTGL layers, Fortune's Weave's gxc wrappers)
    lks = g.get('pass_lr_skip', 'off'); lkm = re.fullmatch(r'([0-9a-f]{32}):((?:0x[0-9a-f]+-0x[0-9a-f]+,)*0x[0-9a-f]+-0x[0-9a-f]+)', lks) if lks != 'off' else None
    lkr = sorted(tuple(int(x, 16) for x in r.split('-')) for r in lkm[2].split(',')) if lkm else []
    if lks != 'off' and (not lkm or len(lkr) > 8 or any(not 0 <= a < b <= 0x7ffffffc or a % 4 or b % 4 for a, b in lkr) or any(lkr[i][1] > lkr[i + 1][0] for i in range(len(lkr) - 1))):
        sys.exit(f'{g.id}: pass_lr_skip must be off or <main build ID>:<start>-<end>,... (at most 8 aligned main offset ranges, start below end, none overlapping): {lks}')
    if lkm and lkm[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
        sys.exit(f'{g.id}: pass_lr_skip names main build {lkm[1]}, which no build row of the profile has')
    # A game's allocator retrying a full heap (hle_thread.c alloc_retry_note; NX18-X2.0 s1-ghidra-2026-11-29.md C4): off, or <main build ID>:<offset>,... (at most 32 aligned return
    # address offsets, none twice; the main of a build row), each the return address of a retry's SleepThread call in main as the first one up the guest's frame chain outside the SDK
    # (a call through a wrapper that tail-branches to SleepThread returns to the wrapper's caller). alloc_retry_lr: such a sleep is a red line at most once a second (DM_ALLOC_RETRY_LOG);
    # alloc_wait_lr: an allocator's sleeps on its own lock word, counted on the threads line
    alr = {}
    for key, v in (('alloc_retry_lr', g.get('alloc_retry_lr', 'off')), ('alloc_wait_lr', g.get('alloc_wait_lr', 'off'))):
        m = re.fullmatch(r'([0-9a-f]{32}):((?:0x[0-9a-f]+,)*0x[0-9a-f]+)', v) if v != 'off' else None
        offs = [int(x, 16) for x in m[2].split(',')] if m else []
        if v != 'off' and (not m or len(offs) > 32 or len(set(offs)) != len(offs) or any(not 0 < o <= 0x7ffffffc or o % 4 for o in offs)):
            sys.exit(f'{g.id}: {key} must be off or <main build ID>:<offset>,<offset>... (at most 32 aligned return address offsets of main, none twice): {v}')
        if m and m[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
            sys.exit(f'{g.id}: {key} names main build {m[1]}, which no build row of the profile has')
        alr[key] = (m[1] if m else '', offs)
    if alr['alloc_retry_lr'][1] and alr['alloc_wait_lr'][1] and alr['alloc_retry_lr'][0] != alr['alloc_wait_lr'][0]:
        sys.exit(f'{g.id}: alloc_retry_lr and alloc_wait_lr name different main builds')
    if set(alr['alloc_retry_lr'][1]) & set(alr['alloc_wait_lr'][1]): sys.exit(f'{g.id}: alloc_retry_lr and alloc_wait_lr share a return address')
    # The game's own interval controller's minimum raised to the host's floor (patch_nso.py "Interval floor", hle_nvn.c interval_floor_tick): <main build ID>:0x<offset>:<original word>, the
    # ldp w, w, [xN] that loads its [min, max] in that main (one build row's), so Battery Saver's 30 fps and the heat / Low Power Mode hold reach a game that picks its own interval
    ifl = g.get('interval_floor', 'off'); ifm = re.fullmatch(r'([0-9a-f]{32}):0x([0-9a-f]+):([0-9a-f]{8})', ifl) if ifl != 'off' else None
    if ifl != 'off' and (not ifm or int(ifm[2], 16) % 4 or int(ifm[3], 16) & 0xffc00000 != 0x29400000):
        sys.exit(f'{g.id}: interval_floor must be off or <main build ID>:0x<offset>:<original word> of an ldp w, w, [xN, #imm]: {ifl}')
    if ifm and ifm[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
        sys.exit(f'{g.id}: interval_floor names main build {ifm[1]}, which no build row of the profile has')
    ubl = g.get('upscaler_bilinear', 'off')   # the game's upscaler, where MetalFX would draw it, a bilinear stretch instead (nvn_mtl.m up_bil_on; DM_NVN_UP_BILINEAR=0 / =1 overrides): on / off
    if ubl not in ('on', 'off'): sys.exit(f'{g.id}: upscaler_bilinear must be on or off: {ubl}')
    urc = g.get('upscaler_rcas', 'off')   # the game's upscaler, where MetalFX would draw it, a bilinear + FSR1 RCAS sharpen pass instead (nvn_mtl.m up_rcas_on; DM_NVN_UP_RCAS=0 / =1 overrides): on / off
    if urc not in ('on', 'off'): sys.exit(f'{g.id}: upscaler_rcas must be on or off: {urc}')
    ck_s = g.get('clock_kick', 'off')   # the GPU clock kick (hle_nvn.c clock_kick_tick; DM_CLOCK_KICK=<ms> or =0 overrides): off, or a hold of 20 to 300 ms at a present once the clock is stuck
    if ck_s != 'off' and not (ck_s.isdigit() and 20 <= int(ck_s) <= 300): sys.exit(f'{g.id}: clock_kick must be off or 20 to 300 (ms): {ck_s}')
    ckm = 0 if ck_s == 'off' else int(ck_s)
    ffs = g.get('fps_fixed_at_start', 'off')   # the game takes its frame rate once at start (a patch chooses it from the target then): no cap can lower it mid-game, so the Low Power Mode row is not offered (settings.tsv)
    if ffs not in ('on', 'off'): sys.exit(f'{g.id}: fps_fixed_at_start must be on or off: {ffs}')
    sw2m = g.get('sw2_mode', 'off')   # answer nn::pl::IsRunningOnOunce as true (Switch 2) by default (hle_sdk16.c sw2_mode; DM_SW2_MODE=0 / =1 overrides): on / off
    if sw2m not in ('on', 'off'): sys.exit(f'{g.id}: sw2_mode must be on or off: {sw2m}')
    fgt = g.get('framegen_tested', 'off')   # frame generation checked on a real screen for this game (the launcher's Frame generation row drops its caution, settings.py): on / off
    if fgt not in ('on', 'off'): sys.exit(f'{g.id}: framegen_tested must be on or off: {fgt}')
    prp = g.get('present_repeat', 'off')   # the present repeat on by default (nvn_present_repeat.inc rep_on; DM_PRESENT_REPEAT=1 / =0 overrides): on / off
    if prp not in ('on', 'off'): sys.exit(f'{g.id}: present_repeat must be on or off: {prp}')
    tfu = g.get('tex_flush_upload', 'off')   # textures written by the CPU into a pool and published with nvnMemoryPoolFlushMappedRange are uploaded like packaged ones (hle_nvn.c): on / off
    if tfu not in ('on', 'off'): sys.exit(f'{g.id}: tex_flush_upload must be on or off: {tfu}')
    tdu = g.get('tex_dirty_upload', 'off')   # with tex_flush_upload: a registered texture the CPU writes after init without any flush is uploaded too (dirty pages, hle_nvn.c nvn_ft_written): on / off
    if tdu not in ('on', 'off') or (tdu == 'on' and tfu != 'on'): sys.exit(f'{g.id}: tex_dirty_upload must be on or off, and needs tex_flush_upload on: {tdu}')
    iw = g.get('invalidate_wait', 'off')   # InvalidateMappedRange waits for overlapping queued GPU writes (nvn_queue.inc; DM_NVN_INVALIDATE_WAIT overrides): on / off
    if iw not in ('on', 'off'): sys.exit(f'{g.id}: invalidate_wait must be on or off: {iw}')
    tds = g.get('tex_dyn_slots', 'off')   # shaders whose texture handle the translator could not trace to one slot: slot indices in c2, the bound slots in the fallback arrays (nvn_mtl.m): on / off
    if tds not in ('on', 'off'): sys.exit(f'{g.id}: tex_dyn_slots must be on or off: {tds}')
    vcr = g.get('vconv_range', 'off')   # vertex attributes converted on the CPU only over the vertices each draw reads (nvn_mtl.m vc_draw_range): on / off
    if vcr not in ('on', 'off'): sys.exit(f'{g.id}: vconv_range must be on or off: {vcr}')
    mml = g.get('mem_map_limit', 'off')   # MapPhysicalMemory refused beyond the application pool, as on Horizon (hle_svc.c): on / off
    if mml not in ('on', 'off'): sys.exit(f'{g.id}: mem_map_limit must be on or off: {mml}')
    m39 = g.get('mem_39bit', 'off')   # the game keeps tags at bit 39 and above of its pointers: the Mac keeps the guest block below 2^39 (hle_svc.c)
    if m39 not in ('on', 'off'): sys.exit(f'{g.id}: mem_39bit must be on or off: {m39}')
    sp = g.words('snowdrop_pools', '')   # Snowdrop's large, 512 KB and 64 KB page ranges in MB when the alias region cannot hold 12 GB (hle_svc.c snowdrop_pools; under 4 GB in all)
    if sp:
        try:
            sp_mb = tuple(int(x, 0) for x in sp)
            if len(sp_mb) != 3 or min(sp_mb) <= 0 or sum(sp_mb) >= 4096: raise ValueError
        except ValueError:
            sys.exit(f'{g.id}: snowdrop_pools takes the large, 512 KB and 64 KB ranges in MB, under 4 GB in all: {" ".join(sp)}')
    else:
        sp_mb = (2048, 512, 1280)
    ups = upscaler_keys(g)   # the game's own upscaler shaders, which DM_UPSCALER=metalfx (the launcher's Game's upscaler) replaces with MetalFX's spatial scaler (nvn_mtl.m up_mfx_encode)
    dbr = g.get('draw_barriers', 'full')   # how draw passes are ordered (nvn_mtl.m barrier_game): full = each waits for all earlier GPU work, game = by the game's own barriers, so vertex work overlaps the previous pass's fragments
    if dbr not in ('full', 'game'): sys.exit(f'{g.id}: draw_barriers must be full or game: {dbr}')
    pcm = g.get('pass_compute', 'on')   # one-draw colour passes as compute dispatches of the pairs' kernels (nvn_mtl.m pcm_run; dmsh_pcomp.py; DM_NVN_PCM overrides): on (the default, for testing every game) / off (a game whose picture or run shows a fault with it)
    if pcm not in ('on', 'off'): sys.exit(f'{g.id}: pass_compute must be on or off: {pcm}')
    sev = g.get('signal_events', 'node')   # where a GPU event signal leaves its submission's commands (nvn_queue.inc nq_signals_in_node; DM_NVN_SIGNAL_EVENTS overrides): node (the default) = the node goes on and its signals publish in order at its completion, split = it ends its command node (one Metal submission each; a fallback)
    if sev not in ('split', 'node'): sys.exit(f'{g.id}: signal_events must be split or node: {sev}')
    om = g.get('op_mode', 'console')   # the operation mode reported at start (hle_oe.c dm_opmode; DM_OPMODE overrides): console = docked, handheld = touch screen in use (Super Mario Galaxy's pointer)
    if om not in ('console', 'handheld'): sys.exit(f'{g.id}: op_mode must be console or handheld: {om}')
    if pl == 'touch' and om != 'handheld': sys.exit(f'{g.id}: pad_layout touch needs op_mode handheld (the touch screen reaches the game only in handheld mode)')
    pm = g.get('perf_mode', 'follow')   # the performance mode reported (hle_oe.c): follow = the operation mode's (Boost docked, Normal handheld), boost = Boost always
    if pm not in ('follow', 'boost'): sys.exit(f'{g.id}: perf_mode must be follow or boost: {pm}')
    dmo = g.get('depth_mode', 'gl')   # the NVN depth mode the game sets, for the pipeline archive made offline (dm/gfx/tools/pso_offline.py; the host follows the game at run time): gl / zero
    if dmo not in ('gl', 'zero'): sys.exit(f'{g.id}: depth_mode must be gl or zero: {dmo}')
    stage_copy = g.get('tex_copy_staging', '')   # <main build ID>:<return address offset> of a verified caller of nvnCommandBufferCopyBufferToTexture whose staging bytes are taken at record time (hle_nvn.c rec_staged_texture_upload)
    sc = re.fullmatch(r'([0-9a-f]{32}):(0x[0-9a-f]+)', stage_copy) if stage_copy else None
    if stage_copy and (not sc or not 0 < int(sc[2], 16) <= 0x7ffffffc or int(sc[2], 16) % 4):
        sys.exit(f'{g.id}: tex_copy_staging takes a main build ID and an aligned return address offset: {stage_copy}')
    if sc and g.builds() and sc[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
        sys.exit(f'{g.id}: tex_copy_staging names main build {sc[1]}, which no build row of the profile has')
    api = g.get('device_api', '55.15')   # the NVN API major.minor version nvnDeviceGetInteger reports (hle_nvn.c)
    if not re.fullmatch(r'\d+\.\d+', api): sys.exit(f'{g.id}: device_api must be major.minor: {api}')
    # a cap on the display buffer tier the host answers (hle_vi.c buf_max_cap; DM_VI_BUFMAX overrides in either mode): off, or handheld:<p> and / or docked:<p>, p one of 720 1080 1440 2160
    vbm = g.words('vi_bufmax', 'off'); vbc = {'handheld': -1, 'docked': -1}
    for t in ([] if vbm == ['off'] else vbm):
        mode, _, px = t.partition(':')
        if mode not in vbc or vbc[mode] != -1 or px not in VI_BUFMAX: sys.exit(f'{g.id}: vi_bufmax must be off, or handheld:<p> and / or docked:<p> once each, p one of {" ".join(VI_BUFMAX)}: {" ".join(vbm)}')
        vbc[mode] = VI_BUFMAX.index(px)
    src = f'dm/games/{g.id}' if g.dir.parent == HERE else str(g.dir)
    L = [f'// Generated by dm/games/game.py from {src}/game.tsv; do not edit',
         '#pragma once',
         f'#define DM_GAME_ID {q(g.id)}',
         f'#define DM_GAME_NAME {q(g.get("name"))}',
         f'#define DM_GAME_PROGRAM_ID 0x{int(g.get("program_id"), 16):016X}ull',
         f'#define DM_GAME_MODULES {{{", ".join(map(q, mods))}}}',
         f'#define DM_GAME_NMOD {len(mods)}',
         # each build's own modules (main.c picks the row of main's build ID, else DM_GAME_MODULES): a version may lack a module another has
         f'#define DM_GAME_BUILD_MODULES {", ".join("{" + q(bid) + ", " + q(" ".join(ms)) + "}" for bid, ms in g.build_modules().items()) or "{0}"}',
         f'#define DM_GAME_ROMFS_MARKER {q(g.get("romfs_marker"))}',
         f'#define DM_GAME_MEM_RESERVE {g.int("mem_reserve"):#x}ull',
         f'#define DM_GAME_MEM_ALIAS {g.int("mem_alias"):#x}ull',
         f'#define DM_GAME_MEM_STACK {g.int("mem_stack"):#x}ull',
         f'#define DM_GAME_APP_POOL {g.int("app_pool"):#x}ull',
         f'#define DM_GAME_MEM_USED {int(g.get("mem_used", "0x4000000"), 0):#x}ull',   # used memory reported beside the heap (hle_svc.c GetInfo UsedMemorySize)
         f'#define DM_GAME_APP_CORES {int(g.get("app_cores", "0"), 0)}',   # the application cores GetInfo CoreMask reports (hle_svc.c): 0 = by the SDK (Switch 2: 6, Switch: 3); a game that fails with 6 sets 3
         f'#define DM_GAME_SYS_RESOURCE {int(g.get("sys_resource", "0x2000000"), 0):#x}ull',   # the NPDM's system resource size (hle_svc.c GetInfo TotalSystemResourceSize; 0 = no virtual address memory)
         f'#define DM_GAME_ARGS {q(g.get("game_args", ""))}',   # game arguments when the command line gives none (main.c; Octopath Traveler 0: Unreal's -SwitchVirtualAddressSpaceSize=)
         f'#define DM_GAME_ENV {q(g.get("game_env", ""))}',   # KEY=VALUE pairs getenv answers (hle_os.c; Absolum: .NET's DOTNET_GCRegionRange)
         f'#define DM_GAME_LAUNCH_PARAM {q(g.get("launch_param", ""))}',   # what oe::TryPopLaunchParameter hands over once (hle_oe.c; a program another program of the application launches: Super Mario 3D All-Stars)
         f'#define DM_GAME_MEM_MAP_LIMIT {int(mml == "on")}',
         f'#define DM_GAME_MEM_39BIT {int(m39 == "on")}',
         f'#define DM_GAME_STDALLOC_CAP {int(g.get("stdalloc_cap", "0"), 0):#x}ull',   # StandardAllocator's address space with virtual address memory (hle_svc.c); 0 = what the alias region has room for
         f'#define DM_GAME_SNOWDROP_LARGE {sp_mb[0] << 20:#x}ull',   # Snowdrop three-pool compact layout in bytes when alias_room() < 12 GB (hle_svc.c snowdrop_pools)
         f'#define DM_GAME_SNOWDROP_512K {sp_mb[1] << 20:#x}ull',
         f'#define DM_GAME_SNOWDROP_64K {sp_mb[2] << 20:#x}ull',
         f'#define DM_GAME_SCREEN_ASPECT {("off", "on").index(g.get("screen_aspect", "off"))}',   # stubs that follow a screen taller than 16:9 (DM_SCREEN_ASPECT): off / on
         f'#define DM_GAME_DISPLAY_VERSIONS {vers}',
         f'#define DM_GAME_PRESENT_DISPLAY {int(pi == "display")}',
         f'#define DM_GAME_PRESENT_CHOICE {("off", "on", "on60").index(pic)}',   # the launcher's Frame rate as the present interval (settings.tsv DM_PRESENT_INTERVAL)
         f'#define DM_GAME_CORE_PREEMPT {int(cp == "on")}',
         f'#define DM_GAME_ALLOC_BIG_ALIGN {int(aba == "on")}',
         f'#define DM_GAME_MOVIE_RESTART {int(mvr == "on")}',
         f'#define DM_GAME_FPS_TARGET {int(ft)}',
        f'#define DM_GAME_CLOCK_POLL {int(g.get("clock_poll", "0") or 0)}',
         f'#define DM_GAME_FPS_MAX {int(fm)}',
         f'#define DM_GAME_FPS_HOLD {int(fh == "on")}',
         f'#define DM_GAME_FPS_HOLD_BACKOFF {int(fhb == "burst")}',
         f'#define DM_GAME_FPS_RESUME {int(frs == "on")}',
         f'#define DM_GAME_FPS_40 {int(f40 == "on")}',
         f'#define DM_GAME_REPLAY_RT {int(rrt == "on")}',
         f'#define DM_GAME_FRAME_WG {int(fwg == "on")}',
         f'#define DM_GAME_REPLAY_SPARES {int(rsp == "on")}',
         f'#define DM_GAME_DEPTH_ZERO_COPY {int(dzc == "on")}',
         f'#define DM_GAME_DEPTH_LAZY {int(dlz == "on")}',
         f'#define DM_GAME_POOL_IDS_8K {int(pik == "on")}',
         f'#define DM_GAME_YIELD_STORM {int(yst == "sleep")}',
         f'#define DM_GAME_GHOST_TABLE {int(gtb)}',
         f'#define DM_GAME_UPLOAD_SLOTS {int(upsl)}',
         f'#define DM_GAME_RRT_EXPLICIT {int(bool(g.values("replay_rt")))}',
         f'#define DM_GAME_FWG_EXPLICIT {int(bool(g.values("frame_wg")))}',
         f'#define DM_GAME_UPSL_EXPLICIT {int(bool(g.values("upload_slots")))}',
         f'#define DM_GAME_UE_TEXTURE_POOL {int(utp)}',
         f'#define DM_GAME_UE_FENCE_BLOCK_MS {int(ufb)}',
         f'#define DM_GAME_UE_FPS_CVAR {q(ufc)}',
         f'#define DM_GAME_PRESENT_SNAP {int(ps == "on")}',
         f'#define DM_GAME_PRESENT_TRIM {int(ptr)}',   # display-link ticks in a row with two or more frames waiting before one is dropped (0 off, -1 no key: the host's default)
         f'#define DM_GAME_PRESENT_SHARPEN {SHARPEN.index(psh)}',   # 0 off to 3 high: settings.tsv DM_PRESENT_SHARPEN's levels
         f'#define DM_GAME_POST_AA {q(paa)}',   # settings.tsv DM_POST_AA's values (nvn_upscale_pick.h aa_parse)
         f'#define DM_GAME_PRESENT_UPSCALE {q(pup)}',   # settings.tsv DM_PRESENT_UPSCALE's values (nvn_upscale_pick.h up_parse)
         f'#define DM_GAME_ULTRAWIDE_COST {q(uwc)}',   # for the launcher only: settings.tsv DM_MOD_ULTRAWIDE's hint tests it (settings.py); the host does not read it
         f'#define DM_GAME_ENC_THREAD {int(et == "on")}',
         *([f'#define DM_GAME_SHARED_FONT_TTF {int(sf == "ttf")}'] if g.get('shared_font', '') else []),   # without the key the host decides by the SDK version (hle_sdk16.c)
         f'#define DM_GAME_PAD_LAYOUT {("simple", "full", "touch").index(pl)}',
         f'#define DM_GAME_OPMODE {int(om == "console")}',
         f'#define DM_GAME_SW2_MODE {int(sw2m == "on")}',
         f'#define DM_GAME_PERF_BOOST {int(pm == "boost")}',
         f'#define DM_GAME_TEX_FLUSH_UPLOAD {int(tfu == "on")}',
         f'#define DM_GAME_SHADER_KEY_SKIP_OFF {sko:#x}', f'#define DM_GAME_SHADER_KEY_SKIP_LEN {skl:#x}',
         f'#define DM_GAME_ASPECT_UI_PREFIXES {q(" ".join(aui))}',   # for nvn_mtl.m aspect_ui (Ultrawide's camera: CAMERA_ASPECT builds); empty: a packed final picture needs none
         f'#define DM_GAME_RENDER_COND {int(rcd == "on")}',
         f'#define DM_GAME_HEAT_GPU_STRETCH {int(hgs == "on")}',
         f'#define DM_GAME_DRS_GPU_SCALE {int(dgs == "on")}',
         f'#define DM_GAME_GPU_TIME_SCALE {gts!r}',   # 1.0: the reports' true times
         f'#define DM_GAME_PASS_ALT_N {len(pas)}',   # 0: no pass drawn every other frame
         f'#define DM_GAME_PASS_ALT_SHAPES {{{", ".join("{%d, %d, %d, %d, %d}" % sh for sh in pas) or "{0}"}}}',   # pa_shape: w, h, colour, depth, cube
         f'#define DM_GAME_ALT_SITE_N {len(plo)}',   # 0: no pass drawn every other frame by its call site
         f'#define DM_GAME_ALT_SITE_BUILD "{plm[1] if plm else ""}"',
         f'#define DM_GAME_ALT_SITES {{{", ".join("%#x" % o for o in plo) or "0"}}}',   # main offsets of return addresses (a pass's site or its caller)
         f'#define DM_GAME_LR_SKIP_N {len(lkr)}',   # 0: a pass's site is its SetRenderTargets call and the caller one frame up
         f'#define DM_GAME_LR_SKIP_BUILD "{lkm[1] if lkm else ""}"',
         f'#define DM_GAME_LR_SKIP {{{", ".join("%#x, %#x" % r for r in lkr) or "0"}}}',   # main offset ranges [start, end), as pairs
         f'#define DM_GAME_ALLOC_RETRY_N {len(alr["alloc_retry_lr"][1])}',   # 0: no allocator retry sleeps named
         f'#define DM_GAME_ALLOC_RETRY {{{", ".join("%#x" % o for o in alr["alloc_retry_lr"][1]) or "0"}}}',   # main offsets of the retries' return addresses
         f'#define DM_GAME_ALLOC_WAIT_N {len(alr["alloc_wait_lr"][1])}',   # 0: no allocator lock-word sleeps named
         f'#define DM_GAME_ALLOC_WAIT {{{", ".join("%#x" % o for o in alr["alloc_wait_lr"][1]) or "0"}}}',
         f'#define DM_GAME_ALLOC_LR_BUILD "{alr["alloc_retry_lr"][0] or alr["alloc_wait_lr"][0]}"',   # the main build they were found in
         f'#define DM_GAME_UP_BILINEAR {int(ubl == "on")}',
         f'#define DM_GAME_UP_RCAS {int(urc == "on")}',
         f'#define DM_GAME_CLOCK_KICK {ckm}',   # 0: no GPU clock kick
         f'#define DM_GAME_FPS_FIXED_START {int(ffs == "on")}',
         f'#define DM_GAME_PRESENT_REPEAT {int(prp == "on")}',
         f'#define DM_GAME_FRAMEGEN_TESTED {int(fgt == "on")}',   # read by settings.py only (Frame generation's caution)
         f'#define DM_GAME_LIVE_SCALE_PATCH {lsp}',
         f'#define DM_GAME_TEX_DIRTY_UPLOAD {int(tdu == "on")}',
         f'#define DM_GAME_INVALIDATE_WAIT {int(iw == "on")}',
         f'#define DM_GAME_TEX_DYN_SLOTS {int(tds == "on")}',
         f'#define DM_GAME_TEX_COPY_STAGING_BUILD "{sc[1] if sc else ""}"',
         f'#define DM_GAME_TEX_COPY_STAGING_PC {sc[2] if sc else 0}',
         f'#define DM_GAME_DRAW_BARRIERS_GAME {int(dbr == "game")}',
         f'#define DM_GAME_PASS_COMPUTE {int(pcm == "on")}',
         f'#define DM_GAME_SIGNAL_EVENTS_NODE {int(sev == "node")}',
         f'#define DM_GAME_UPSCALER_KEYS {q(",".join(ups))}', f'#define DM_GAME_UPSCALER_N {len(ups)}',
         f'#define DM_GAME_VCONV_RANGE {int(vcr == "on")}',
         f'#define DM_GAME_CVAR_FILE {q(cvar_rows(g)[0])}',   # the game's own cvar overlay in RomFS (hle_fs.c game_cvar_mount); "" = none
         f'#define DM_GAME_CVAR_ROWS {q(";".join(" ".join(r) for r in cvar_rows(g)[1]))}',   # "<set> <name> <value>;...": its variables per preset set
         *([f'#define DM_GAME_NVN_API_MAJOR {api.split(".")[0]}', f'#define DM_GAME_NVN_API_MINOR {api.split(".")[1]}'] if g.get('device_api', '') else []),   # without the key: by the SDK version (hle_nvn.c nvn_api)
         *([f'#define DM_GAME_VI_BUFMAX_HANDHELD {vbc["handheld"]}', f'#define DM_GAME_VI_BUFMAX_DOCKED {vbc["docked"]}'] if g.get('vi_bufmax', '') else []),   # the display buffer tier's cap, 0 720p to 3 2160p, -1 none; without the key hle_vi.c's -1
         '']
    return '\n'.join(L)


def runtime_dict(g):
    """All profile values header_one(g) produces, serialized as a JSON-ready dict for DM_GAME_DYNAMIC (dm/profile.json)."""
    mods = g.words('modules')
    pi = g.get('present_interval', 'game')
    if pi not in ('game', 'display'): sys.exit(f'{g.id}: present_interval must be game or display: {pi}')
    pic = g.get('present_interval_choice', 'off')
    if pic not in ('on', 'on60', 'off'): sys.exit(f'{g.id}: present_interval_choice must be on, on60 or off: {pic}')
    if pic != 'off' and int(g.get('fps_target', '0') or 0): sys.exit(f'{g.id}: present_interval_choice and fps_target both make a Frame rate row: give the profile one of them')
    if pic != 'off' and pi != 'game': sys.exit(f'{g.id}: present_interval_choice offers 30 / 60 itself (its row starts at 30, DM_PRESENT_INTERVAL game): leave present_interval at game')
    ft = g.get('fps_target', '0')
    if ft not in ('0', '30', '60'): sys.exit(f'{g.id}: fps_target must be 0, 30 or 60: {ft}')
    fm = g.get('fps_max', '60')
    if fm not in ('60', '120'): sys.exit(f'{g.id}: fps_max must be 60 or 120: {fm}')
    fh = g.get('fps_hold', 'on')
    if fh not in ('on', 'off'): sys.exit(f'{g.id}: fps_hold must be on or off: {fh}')
    fhb = g.get('fps_hold_backoff', 'double')
    if fhb not in ('double', 'burst'): sys.exit(f'{g.id}: fps_hold_backoff must be double or burst: {fhb}')
    frs = g.get('fps_resume', 'off')
    if frs not in ('on', 'off'): sys.exit(f'{g.id}: fps_resume must be on or off: {frs}')
    f40 = g.get('fps_40', 'off')
    if f40 not in ('on', 'off'): sys.exit(f'{g.id}: fps_40 must be on or off: {f40}')
    rrt = g.get('replay_rt', 'off')
    if rrt not in ('on', 'off'): sys.exit(f'{g.id}: replay_rt must be on or off: {rrt}')
    yst = g.get('yield_storm', 'count')
    if yst not in ('count', 'sleep'): sys.exit(f'{g.id}: yield_storm must be count or sleep: {yst}')
    fwg = g.get('frame_wg', 'off')
    if fwg not in ('on', 'off'): sys.exit(f'{g.id}: frame_wg must be on or off: {fwg}')
    rsp = g.get('replay_spares', 'off')
    if rsp not in ('on', 'off'): sys.exit(f'{g.id}: replay_spares must be on or off: {rsp}')
    dzc = g.get('depth_zero_copy', 'off')
    if dzc not in ('on', 'off'): sys.exit(f'{g.id}: depth_zero_copy must be on or off: {dzc}')
    dlz = g.get('depth_lazy', 'off')
    if dlz not in ('on', 'off'): sys.exit(f'{g.id}: depth_lazy must be on or off: {dlz}')
    pik = g.get('pool_ids_8k', 'off')
    if pik not in ('on', 'off'): sys.exit(f'{g.id}: pool_ids_8k must be on or off: {pik}')
    gtb = g.get('ghost_table', '512')
    if not (gtb.isdigit() and 64 <= int(gtb) <= 8192): sys.exit(f'{g.id}: ghost_table must be a number of textures from 64 to 8192 (512 without the key): {gtb}')
    upsl = g.get('upload_slots', '3')
    if not (upsl.isdigit() and 3 <= int(upsl) <= 16): sys.exit(f'{g.id}: upload_slots must be a number of slots from 3 to 16 (3 without the key): {upsl}')
    utp = g.get('ue_texture_pool', '0')
    if not utp.isdigit(): sys.exit(f"{g.id}: ue_texture_pool must be megabytes (0 = the game's own pool): {utp}")
    ufb = g.get('ue_fence_block_ms', '0')
    if not ufb.isdigit() or int(ufb) > 33: sys.exit(f"{g.id}: ue_fence_block_ms must be 0 (the game's own) to 33 ms: {ufb}")
    ufc = g.get('ue_fps_cvar', 't.MaxFPS')
    if not re.fullmatch(r'[A-Za-z][A-Za-z0-9_.]{0,30}', ufc): sys.exit(f'{g.id}: ue_fps_cvar must be a console variable name: {ufc}')
    ps = g.get('present_snap', 'off')
    if ps not in ('on', 'off'): sys.exit(f'{g.id}: present_snap must be on or off: {ps}')
    ptr = g.get('present_trim', '-1')
    if g.values('present_trim') and not (ptr == '0' or (ptr.isdigit() and 30 <= int(ptr) <= 600)):
        sys.exit(f'{g.id}: present_trim must be 0 (off) or 30 to 600 display-link ticks: {ptr}')
    psh = g.get('present_sharpen', 'off')
    if psh not in SHARPEN: sys.exit(f'{g.id}: present_sharpen must be off, low, medium or high: {psh}')
    pup = g.get('present_upscale', 'off')
    if pup not in ('off', 'metalfx'): sys.exit(f'{g.id}: present_upscale must be off or metalfx: {pup}')
    paa = g.get('post_aa', 'off')
    if paa not in ('off', 'edge', 'edge-sharp'): sys.exit(f'{g.id}: post_aa must be off, edge or edge-sharp: {paa}')
    uwc = g.get('ultrawide_cost', 'none')
    if uwc not in ('none', 'fps'): sys.exit(f'{g.id}: ultrawide_cost must be none or fps: {uwc}')
    p4 = g.get('pso_mtl4', 'on')
    if p4 != 'on': print(f'{g.id}: pso_mtl4 {p4} ignored: pipelines are always built through MTL4Compiler', file=sys.stderr)
    pg = g.words('pso_gpu', '')
    if pg and (len(pg) > 4 or any(w == 'none' or not re.fullmatch(r'(applegpu_)?[A-Za-z0-9]+', w) for w in pg)):
        sys.exit(f"{g.id}: pso_gpu takes 1-4 whitespace-separated GPU architectures such as 'g18p applegpu_g19p' (each an optional applegpu_ prefix then an alphanumeric token; there is no none: omit the key for g19p, or build with DM_PSO_GPUS=none / --gpu none for no archive): {pg}")
    et = g.get('enc_thread', 'off')
    if et not in ('on', 'off'): sys.exit(f'{g.id}: enc_thread must be on or off: {et}')
    cp = g.get('core_preempt', 'off')
    if cp not in ('on', 'off'): sys.exit(f'{g.id}: core_preempt must be on or off: {cp}')
    aba = g.get('alloc_big_align', 'off')
    if aba not in ('on', 'off'): sys.exit(f'{g.id}: alloc_big_align must be on or off: {aba}')
    mvr = g.get('movie_restart', 'off')
    if mvr not in ('on', 'off'): sys.exit(f'{g.id}: movie_restart must be on or off: {mvr}')
    sf_raw = g.get('shared_font', '')
    sf = sf_raw or 'bfttf'
    if sf not in ('bfttf', 'ttf'): sys.exit(f'{g.id}: shared_font must be bfttf or ttf: {sf}')
    pl = g.get('pad_layout', 'simple')
    if pl not in ('simple', 'full', 'touch'): sys.exit(f'{g.id}: pad_layout must be simple, full or touch: {pl}')
    sks = g.get('shader_key_skip', '')
    m = re.fullmatch(r'(0x[0-9a-fA-F]+|\d+)\+(0x[0-9a-fA-F]+|\d+)', sks) if sks else None
    if sks and (not m or not 0x30 <= int(m[1], 0) or not 0 < int(m[2], 0) or int(m[1], 0) + int(m[2], 0) > 0x880 or (int(m[1], 0) < 0x760 and int(m[1], 0) + int(m[2], 0) > 0x700)):
        sys.exit(f'{g.id}: shader_key_skip takes <offset>+<length> within the first 0x880 bytes of the control section, past its header (+0x30) and clear of +0x700..+0x75f: {sks}')
    sko, skl = (int(m[1], 0), int(m[2], 0)) if m else (0, 0)
    aui = g.words('aspect_ui_prefixes', '')
    if any(not re.fullmatch(r'[0-9a-f]{8}', p) for p in aui): sys.exit(f'{g.id}: aspect_ui_prefixes takes 8 lowercase hex digits per vertex shader key: {" ".join(aui)}')
    rcd = g.get('render_cond', 'off')
    if rcd not in ('on', 'off'): sys.exit(f'{g.id}: render_cond must be on or off: {rcd}')
    pp = g.dir / 'patches.py'
    lsp = int(pp.is_file() and re.search(r'^[^#\n]*\bctx\.live_scale\s*=\s*1\b', pp.read_text(encoding='utf-8'), re.M) is not None)
    hgs = g.get('heat_gpu_stretch', 'off')
    if hgs not in ('on', 'off'): sys.exit(f'{g.id}: heat_gpu_stretch must be on or off: {hgs}')
    dgs = g.get('drs_gpu_scale', 'off')
    if dgs not in ('on', 'off') or (dgs == 'on' and hgs != 'on' and not lsp): sys.exit(f'{g.id}: drs_gpu_scale must be on or off, and on needs heat_gpu_stretch on or a patches.py with ctx.live_scale = 1: {dgs}')
    gts_s = g.get('gpu_time_scale', '1')
    try: gts = float(gts_s)
    except ValueError: gts = -1.0
    if not (0.25 <= gts <= 1) or (gts != 1 and hgs != 'on'): sys.exit(f'{g.id}: gpu_time_scale must be from 0.25 to 1, and below 1 needs heat_gpu_stretch on: {gts_s}')
    pal = g.get('pass_alternate', 'off'); pas = []
    for sh in ([] if pal == 'off' else pal.split(',')):
        pam, pcm_m = re.fullmatch(r'(\d+)x(\d+):(\d+)/(\d+)', sh), re.fullmatch(r'cube:(\d+)', sh)
        if pam and all(0 < int(v) < 65536 for v in pam.groups()): pas.append([*(int(v) for v in pam.groups()), 0])
        elif pcm_m and 0 < int(pcm_m[1]) < 65536: pas.append([0, 0, int(pcm_m[1]), 0, 1])
        else: sys.exit(f'{g.id}: pass_alternate must be off or shapes joined by commas, each <W>x<H>:<colour>/<depth> or cube:<colour> (Metal pixel formats): {pal}')
    if len(pas) > 4 or len({tuple(x) for x in pas}) != len(pas): sys.exit(f'{g.id}: pass_alternate takes at most 4 shapes, none twice: {pal}')
    pls = g.get('pass_alternate_sites', 'off'); plm = re.fullmatch(r'([0-9a-f]{32}):((?:0x[0-9a-f]+,)*0x[0-9a-f]+)', pls) if pls != 'off' else None
    plo = [int(x, 16) for x in plm[2].split(',')] if plm else []
    if pls != 'off' and (not plm or len(plo) > 32 or len(set(plo)) != len(plo) or any(not 0 < o <= 0x7ffffffc or o % 4 for o in plo)):
        sys.exit(f'{g.id}: pass_alternate_sites must be off or <main build ID>:<offset>,<offset>... (at most 32 aligned return address offsets, none twice): {pls}')
    if plm and plm[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
        sys.exit(f'{g.id}: pass_alternate_sites names main build {plm[1]}, which no build row of the profile has')
    lks = g.get('pass_lr_skip', 'off'); lkm = re.fullmatch(r'([0-9a-f]{32}):((?:0x[0-9a-f]+-0x[0-9a-f]+,)*0x[0-9a-f]+-0x[0-9a-f]+)', lks) if lks != 'off' else None
    lkr = sorted(tuple(int(x, 16) for x in r.split('-')) for r in lkm[2].split(',')) if lkm else []
    if lks != 'off' and (not lkm or len(lkr) > 8 or any(not 0 <= a < b <= 0x7ffffffc or a % 4 or b % 4 for a, b in lkr) or any(lkr[i][1] > lkr[i + 1][0] for i in range(len(lkr) - 1))):
        sys.exit(f'{g.id}: pass_lr_skip must be off or <main build ID>:<start>-<end>,... (at most 8 aligned main offset ranges, start below end, none overlapping): {lks}')
    if lkm and lkm[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
        sys.exit(f'{g.id}: pass_lr_skip names main build {lkm[1]}, which no build row of the profile has')
    alr = {}
    for key, v in (('alloc_retry_lr', g.get('alloc_retry_lr', 'off')), ('alloc_wait_lr', g.get('alloc_wait_lr', 'off'))):
        am = re.fullmatch(r'([0-9a-f]{32}):((?:0x[0-9a-f]+,)*0x[0-9a-f]+)', v) if v != 'off' else None
        offs = [int(x, 16) for x in am[2].split(',')] if am else []
        if v != 'off' and (not am or len(offs) > 32 or len(set(offs)) != len(offs) or any(not 0 < o <= 0x7ffffffc or o % 4 for o in offs)):
            sys.exit(f'{g.id}: {key} must be off or <main build ID>:<offset>,<offset>... (at most 32 aligned return address offsets of main, none twice): {v}')
        if am and am[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
            sys.exit(f'{g.id}: {key} names main build {am[1]}, which no build row of the profile has')
        alr[key] = (am[1] if am else '', offs)
    if alr['alloc_retry_lr'][1] and alr['alloc_wait_lr'][1] and alr['alloc_retry_lr'][0] != alr['alloc_wait_lr'][0]:
        sys.exit(f'{g.id}: alloc_retry_lr and alloc_wait_lr name different main builds')
    if set(alr['alloc_retry_lr'][1]) & set(alr['alloc_wait_lr'][1]): sys.exit(f'{g.id}: alloc_retry_lr and alloc_wait_lr share a return address')
    ifl = g.get('interval_floor', 'off'); ifm = re.fullmatch(r'([0-9a-f]{32}):0x([0-9a-f]+):([0-9a-f]{8})', ifl) if ifl != 'off' else None
    if ifl != 'off' and (not ifm or int(ifm[2], 16) % 4 or int(ifm[3], 16) & 0xffc00000 != 0x29400000):
        sys.exit(f'{g.id}: interval_floor must be off or <main build ID>:0x<offset>:<original word> of an ldp w, w, [xN, #imm]: {ifl}')
    if ifm and ifm[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
        sys.exit(f'{g.id}: interval_floor names main build {ifm[1]}, which no build row of the profile has')
    ubl = g.get('upscaler_bilinear', 'off')
    if ubl not in ('on', 'off'): sys.exit(f'{g.id}: upscaler_bilinear must be on or off: {ubl}')
    urc = g.get('upscaler_rcas', 'off')
    if urc not in ('on', 'off'): sys.exit(f'{g.id}: upscaler_rcas must be on or off: {urc}')
    ck_s = g.get('clock_kick', 'off')
    if ck_s != 'off' and not (ck_s.isdigit() and 20 <= int(ck_s) <= 300): sys.exit(f'{g.id}: clock_kick must be off or 20 to 300 (ms): {ck_s}')
    ckm = 0 if ck_s == 'off' else int(ck_s)
    ffs = g.get('fps_fixed_at_start', 'off')
    if ffs not in ('on', 'off'): sys.exit(f'{g.id}: fps_fixed_at_start must be on or off: {ffs}')
    sw2m = g.get('sw2_mode', 'off')
    if sw2m not in ('on', 'off'): sys.exit(f'{g.id}: sw2_mode must be on or off: {sw2m}')
    fgt = g.get('framegen_tested', 'off')
    if fgt not in ('on', 'off'): sys.exit(f'{g.id}: framegen_tested must be on or off: {fgt}')
    prp = g.get('present_repeat', 'off')
    if prp not in ('on', 'off'): sys.exit(f'{g.id}: present_repeat must be on or off: {prp}')
    tfu = g.get('tex_flush_upload', 'off')
    if tfu not in ('on', 'off'): sys.exit(f'{g.id}: tex_flush_upload must be on or off: {tfu}')
    tdu = g.get('tex_dirty_upload', 'off')
    if tdu not in ('on', 'off') or (tdu == 'on' and tfu != 'on'): sys.exit(f'{g.id}: tex_dirty_upload must be on or off, and needs tex_flush_upload on: {tdu}')
    iw = g.get('invalidate_wait', 'off')
    if iw not in ('on', 'off'): sys.exit(f'{g.id}: invalidate_wait must be on or off: {iw}')
    tds = g.get('tex_dyn_slots', 'off')
    if tds not in ('on', 'off'): sys.exit(f'{g.id}: tex_dyn_slots must be on or off: {tds}')
    vcr = g.get('vconv_range', 'off')
    if vcr not in ('on', 'off'): sys.exit(f'{g.id}: vconv_range must be on or off: {vcr}')
    mml = g.get('mem_map_limit', 'off')
    if mml not in ('on', 'off'): sys.exit(f'{g.id}: mem_map_limit must be on or off: {mml}')
    m39 = g.get('mem_39bit', 'off')
    if m39 not in ('on', 'off'): sys.exit(f'{g.id}: mem_39bit must be on or off: {m39}')
    sp = g.words('snowdrop_pools', '')
    if sp:
        try:
            sp_mb = tuple(int(x, 0) for x in sp)
            if len(sp_mb) != 3 or min(sp_mb) <= 0 or sum(sp_mb) >= 4096: raise ValueError
        except ValueError:
            sys.exit(f'{g.id}: snowdrop_pools takes the large, 512 KB and 64 KB ranges in MB, under 4 GB in all: {" ".join(sp)}')
    else:
        sp_mb = (2048, 512, 1280)
    ups = upscaler_keys(g)
    dbr = g.get('draw_barriers', 'full')
    if dbr not in ('full', 'game'): sys.exit(f'{g.id}: draw_barriers must be full or game: {dbr}')
    pcm = g.get('pass_compute', 'on')
    if pcm not in ('on', 'off'): sys.exit(f'{g.id}: pass_compute must be on or off: {pcm}')
    sev = g.get('signal_events', 'node')
    if sev not in ('split', 'node'): sys.exit(f'{g.id}: signal_events must be split or node: {sev}')
    om = g.get('op_mode', 'console')
    if om not in ('console', 'handheld'): sys.exit(f'{g.id}: op_mode must be console or handheld: {om}')
    if pl == 'touch' and om != 'handheld': sys.exit(f'{g.id}: pad_layout touch needs op_mode handheld (the touch screen reaches the game only in handheld mode)')
    pm = g.get('perf_mode', 'follow')
    if pm not in ('follow', 'boost'): sys.exit(f'{g.id}: perf_mode must be follow or boost: {pm}')
    dmo = g.get('depth_mode', 'gl')
    if dmo not in ('gl', 'zero'): sys.exit(f'{g.id}: depth_mode must be gl or zero: {dmo}')
    stage_copy = g.get('tex_copy_staging', '')
    sc = re.fullmatch(r'([0-9a-f]{32}):(0x[0-9a-f]+)', stage_copy) if stage_copy else None
    if stage_copy and (not sc or not 0 < int(sc[2], 16) <= 0x7ffffffc or int(sc[2], 16) % 4):
        sys.exit(f'{g.id}: tex_copy_staging takes a main build ID and an aligned return address offset: {stage_copy}')
    if sc and g.builds() and sc[1] not in {b['main'] for b in g.builds().values() if 'main' in b}:
        sys.exit(f'{g.id}: tex_copy_staging names main build {sc[1]}, which no build row of the profile has')
    api_raw = g.get('device_api', '')
    api = api_raw or '55.15'
    if not re.fullmatch(r'\d+\.\d+', api): sys.exit(f'{g.id}: device_api must be major.minor: {api}')
    vbm = g.words('vi_bufmax', 'off'); vbc = {'handheld': -1, 'docked': -1}
    for t in ([] if vbm == ['off'] else vbm):
        mode, _, px = t.partition(':')
        if mode not in vbc or vbc[mode] != -1 or px not in VI_BUFMAX: sys.exit(f'{g.id}: vi_bufmax must be off, or handheld:<p> and / or docked:<p> once each, p one of {" ".join(VI_BUFMAX)}: {" ".join(vbm)}')
        vbc[mode] = VI_BUFMAX.index(px)
    cvar_f, cvar_r = cvar_rows(g)
    return {
        # String fields
        'id': g.id,
        'name': g.get('name'),
        'romfs_marker': g.get('romfs_marker'),
        'game_args': g.get('game_args', ''),
        'game_env': g.get('game_env', ''),
        'launch_param': g.get('launch_param', ''),
        'ue_fps_cvar': ufc,
        'post_aa': paa,
        'present_upscale': pup,
        'ultrawide_cost': uwc,
        'aspect_ui_prefixes': ' '.join(aui),
        'alt_site_build': plm[1] if plm else '',
        'lr_skip_build': lkm[1] if lkm else '',
        'alloc_lr_build': alr['alloc_retry_lr'][0] or alr['alloc_wait_lr'][0],
        'tex_copy_staging_build': sc[1] if sc else '',
        'upscaler_keys': ','.join(ups),
        'cvar_file': cvar_f,
        'cvar_rows': ';'.join(' '.join(r) for r in cvar_r),
        # Numeric fields
        'program_id': int(g.get('program_id'), 16),
        'nmod': len(mods),
        'mem_reserve': g.int('mem_reserve'),
        'mem_alias': g.int('mem_alias'),
        'mem_stack': g.int('mem_stack'),
        'app_pool': g.int('app_pool'),
        'mem_used': int(g.get('mem_used', '0x4000000'), 0),
        'app_cores': int(g.get("app_cores", "0"), 0),
        'sys_resource': int(g.get("sys_resource", "0x2000000"), 0),
        'mem_map_limit': int(mml == 'on'),
        'mem_39bit': int(m39 == 'on'),
        'stdalloc_cap': int(g.get("stdalloc_cap", "0"), 0),
        'snowdrop_large': sp_mb[0] << 20,
        'snowdrop_512k': sp_mb[1] << 20,
        'snowdrop_64k': sp_mb[2] << 20,
        'screen_aspect': ('off', 'on').index(g.get("screen_aspect", "off")),
        'present_display': int(pi == 'display'),
        'present_choice': ('off', 'on', 'on60').index(pic),
        'core_preempt': int(cp == 'on'),
        'alloc_big_align': int(aba == 'on'),
        'movie_restart': int(mvr == 'on'),
        'fps_target': int(ft),
        'fps_max': int(fm),
        'fps_hold': int(fh == 'on'),
        'fps_hold_backoff': int(fhb == 'burst'),
        'fps_resume': int(frs == 'on'),
        'fps_40': int(f40 == 'on'),
        'replay_rt': int(rrt == 'on'),
        'frame_wg': int(fwg == 'on'),
        'replay_spares': int(rsp == 'on'),
        'depth_zero_copy': int(dzc == 'on'),
        'depth_lazy': int(dlz == 'on'),
        'pool_ids_8k': int(pik == 'on'),
        'yield_storm': int(yst == 'sleep'),
        'ghost_table': int(gtb),
        'upload_slots': int(upsl),
        'rrt_explicit': int(bool(g.values('replay_rt'))),
        'fwg_explicit': int(bool(g.values('frame_wg'))),
        'upsl_explicit': int(bool(g.values('upload_slots'))),
        'ue_texture_pool': int(utp),
        'ue_fence_block_ms': int(ufb),
        'present_snap': int(ps == 'on'),
        'present_trim': int(ptr),
        'present_sharpen': SHARPEN.index(psh),
        'enc_thread': int(et == 'on'),
        'shared_font_mode': int(sf == 'ttf') if sf_raw else -1,
        'pad_layout': ('simple', 'full', 'touch').index(pl),
        'opmode': int(om == 'console'),
        'sw2_mode': int(sw2m == 'on'),
        'perf_boost': int(pm == 'boost'),
        'tex_flush_upload': int(tfu == 'on'),
        'shader_key_skip_off': sko,
        'shader_key_skip_len': skl,
        'render_cond': int(rcd == 'on'),
        'heat_gpu_stretch': int(hgs == 'on'),
        'drs_gpu_scale': int(dgs == 'on'),
        'gpu_time_scale': gts,
        'pass_alt_n': len(pas),
        'alt_site_n': len(plo),
        'lr_skip_n': len(lkr),
        'alloc_retry_n': len(alr['alloc_retry_lr'][1]),
        'alloc_wait_n': len(alr['alloc_wait_lr'][1]),
        'up_bilinear': int(ubl == 'on'),
        'up_rcas': int(urc == 'on'),
        'clock_kick': ckm,
        'fps_fixed_at_start': int(ffs == 'on'),
        'present_repeat': int(prp == 'on'),
        'framegen_tested': int(fgt == 'on'),
        'live_scale_patch': lsp,
        'tex_dirty_upload': int(tdu == 'on'),
        'invalidate_wait': int(iw == 'on'),
        'tex_dyn_slots': int(tds == 'on'),
        'tex_copy_staging_pc': int(sc[2], 16) if sc else 0,
        'draw_barriers_game': int(dbr == 'game'),
        'pass_compute': int(pcm == 'on'),
        'signal_events_node': int(sev == 'node'),
        'upscaler_n': len(ups),
        'vconv_range': int(vcr == 'on'),
        'has_nvn_api': 1 if api_raw else 0,
        'nvn_api_major': int(api.split('.')[0]) if api_raw else 0,
        'nvn_api_minor': int(api.split('.')[1]) if api_raw else 0,
        'vi_bufmax_handheld': vbc['handheld'],
        'vi_bufmax_docked': vbc['docked'],
        # Array fields
        'modules': list(mods),
        'build_modules': [[bid, ' '.join(ms)] for bid, ms in g.build_modules().items()],
        'display_versions': [[b['main'], b['display']] for b in g.builds().values() if 'main' in b],
        'pass_alt_shapes': pas,
        'alt_sites': list(plo),
        'lr_skip': [x for r in lkr for x in r],
        'alloc_retry': list(alr['alloc_retry_lr'][1]),
        'alloc_wait': list(alr['alloc_wait_lr'][1]),
    }


def runtime_header():
    """Universal DM_GAME_DYNAMIC game_profile.h: every scalar/string DM_GAME_* macro reads dm_runtime_profile()."""
    macros = [
        ('DM_GAME_ID', 'id'),
        ('DM_GAME_NAME', 'name'),
        ('DM_GAME_PROGRAM_ID', 'program_id'),
        ('DM_GAME_NMOD', 'nmod'),
        ('DM_GAME_ROMFS_MARKER', 'romfs_marker'),
        ('DM_GAME_MEM_RESERVE', 'mem_reserve'),
        ('DM_GAME_MEM_ALIAS', 'mem_alias'),
        ('DM_GAME_MEM_STACK', 'mem_stack'),
        ('DM_GAME_APP_POOL', 'app_pool'),
        ('DM_GAME_MEM_USED', 'mem_used'),
        ('DM_GAME_APP_CORES', 'app_cores'),
        ('DM_GAME_SYS_RESOURCE', 'sys_resource'),
        ('DM_GAME_ARGS', 'game_args'),
        ('DM_GAME_ENV', 'game_env'),
        ('DM_GAME_LAUNCH_PARAM', 'launch_param'),
        ('DM_GAME_MEM_MAP_LIMIT', 'mem_map_limit'),
        ('DM_GAME_MEM_39BIT', 'mem_39bit'),
        ('DM_GAME_STDALLOC_CAP', 'stdalloc_cap'),
        ('DM_GAME_SNOWDROP_LARGE', 'snowdrop_large'),
        ('DM_GAME_SNOWDROP_512K', 'snowdrop_512k'),
        ('DM_GAME_SNOWDROP_64K', 'snowdrop_64k'),
        ('DM_GAME_SCREEN_ASPECT', 'screen_aspect'),
        ('DM_GAME_PRESENT_DISPLAY', 'present_display'),
        ('DM_GAME_PRESENT_CHOICE', 'present_choice'),
        ('DM_GAME_CORE_PREEMPT', 'core_preempt'),
        ('DM_GAME_ALLOC_BIG_ALIGN', 'alloc_big_align'),
        ('DM_GAME_MOVIE_RESTART', 'movie_restart'),
        ('DM_GAME_FPS_TARGET', 'fps_target'),
        ('DM_GAME_FPS_MAX', 'fps_max'),
        ('DM_GAME_FPS_HOLD', 'fps_hold'),
        ('DM_GAME_FPS_HOLD_BACKOFF', 'fps_hold_backoff'),
        ('DM_GAME_FPS_RESUME', 'fps_resume'),
        ('DM_GAME_FPS_40', 'fps_40'),
        ('DM_GAME_REPLAY_RT', 'replay_rt'),
        ('DM_GAME_FRAME_WG', 'frame_wg'),
        ('DM_GAME_REPLAY_SPARES', 'replay_spares'),
        ('DM_GAME_DEPTH_ZERO_COPY', 'depth_zero_copy'),
        ('DM_GAME_DEPTH_LAZY', 'depth_lazy'),
        ('DM_GAME_POOL_IDS_8K', 'pool_ids_8k'),
        ('DM_GAME_YIELD_STORM', 'yield_storm'),
        ('DM_GAME_GHOST_TABLE', 'ghost_table'),
        ('DM_GAME_UPLOAD_SLOTS', 'upload_slots'),
        ('DM_GAME_RRT_EXPLICIT', 'rrt_explicit'),
        ('DM_GAME_FWG_EXPLICIT', 'fwg_explicit'),
        ('DM_GAME_UPSL_EXPLICIT', 'upsl_explicit'),
        ('DM_GAME_UE_TEXTURE_POOL', 'ue_texture_pool'),
        ('DM_GAME_UE_FENCE_BLOCK_MS', 'ue_fence_block_ms'),
        ('DM_GAME_UE_FPS_CVAR', 'ue_fps_cvar'),
        ('DM_GAME_PRESENT_SNAP', 'present_snap'),
        ('DM_GAME_PRESENT_TRIM', 'present_trim'),
        ('DM_GAME_PRESENT_SHARPEN', 'present_sharpen'),
        ('DM_GAME_POST_AA', 'post_aa'),
        ('DM_GAME_PRESENT_UPSCALE', 'present_upscale'),
        ('DM_GAME_ULTRAWIDE_COST', 'ultrawide_cost'),
        ('DM_GAME_ENC_THREAD', 'enc_thread'),
        ('DM_GAME_PAD_LAYOUT', 'pad_layout'),
        ('DM_GAME_OPMODE', 'opmode'),
        ('DM_GAME_SW2_MODE', 'sw2_mode'),
        ('DM_GAME_PERF_BOOST', 'perf_boost'),
        ('DM_GAME_TEX_FLUSH_UPLOAD', 'tex_flush_upload'),
        ('DM_GAME_SHADER_KEY_SKIP_OFF', 'shader_key_skip_off'),
        ('DM_GAME_SHADER_KEY_SKIP_LEN', 'shader_key_skip_len'),
        ('DM_GAME_ASPECT_UI_PREFIXES', 'aspect_ui_prefixes'),
        ('DM_GAME_RENDER_COND', 'render_cond'),
        ('DM_GAME_HEAT_GPU_STRETCH', 'heat_gpu_stretch'),
        ('DM_GAME_DRS_GPU_SCALE', 'drs_gpu_scale'),
        ('DM_GAME_GPU_TIME_SCALE', 'gpu_time_scale'),
        ('DM_GAME_PASS_ALT_N', 'pass_alt_n'),
        ('DM_GAME_ALT_SITE_N', 'alt_site_n'),
        ('DM_GAME_ALT_SITE_BUILD', 'alt_site_build'),
        ('DM_GAME_LR_SKIP_N', 'lr_skip_n'),
        ('DM_GAME_LR_SKIP_BUILD', 'lr_skip_build'),
        ('DM_GAME_ALLOC_RETRY_N', 'alloc_retry_n'),
        ('DM_GAME_ALLOC_WAIT_N', 'alloc_wait_n'),
        ('DM_GAME_ALLOC_LR_BUILD', 'alloc_lr_build'),
        ('DM_GAME_UP_BILINEAR', 'up_bilinear'),
        ('DM_GAME_UP_RCAS', 'up_rcas'),
        ('DM_GAME_CLOCK_KICK', 'clock_kick'),
        ('DM_GAME_FPS_FIXED_START', 'fps_fixed_at_start'),
        ('DM_GAME_PRESENT_REPEAT', 'present_repeat'),
        ('DM_GAME_FRAMEGEN_TESTED', 'framegen_tested'),
        ('DM_GAME_LIVE_SCALE_PATCH', 'live_scale_patch'),
        ('DM_GAME_TEX_DIRTY_UPLOAD', 'tex_dirty_upload'),
        ('DM_GAME_INVALIDATE_WAIT', 'invalidate_wait'),
        ('DM_GAME_TEX_DYN_SLOTS', 'tex_dyn_slots'),
        ('DM_GAME_TEX_COPY_STAGING_BUILD', 'tex_copy_staging_build'),
        ('DM_GAME_TEX_COPY_STAGING_PC', 'tex_copy_staging_pc'),
        ('DM_GAME_DRAW_BARRIERS_GAME', 'draw_barriers_game'),
        ('DM_GAME_PASS_COMPUTE', 'pass_compute'),
        ('DM_GAME_SIGNAL_EVENTS_NODE', 'signal_events_node'),
        ('DM_GAME_UPSCALER_KEYS', 'upscaler_keys'),
        ('DM_GAME_UPSCALER_N', 'upscaler_n'),
        ('DM_GAME_VCONV_RANGE', 'vconv_range'),
        ('DM_GAME_CVAR_FILE', 'cvar_file'),
        ('DM_GAME_CVAR_ROWS', 'cvar_rows'),
        ('DM_GAME_VI_BUFMAX_HANDHELD', 'vi_bufmax_handheld'),
        ('DM_GAME_VI_BUFMAX_DOCKED', 'vi_bufmax_docked'),
    ]
    L = [
        '// Generated by dm/games/game.py runtime_header; do not edit',
        '#pragma once',
        '#define DM_GAME_DYNAMIC 1',
        '#include "runtime_profile.h"',
        *(f'#define {macro} (dm_runtime_profile()->{field})' for macro, field in macros),
        '',
    ]
    return '\n'.join(L)


if __name__ == '__main__':
    a = sys.argv[1:]
    if a == ['list']:
        for g in all_games(): print(f'{g.id}\t{g.title_id:016X}\t{g.get("name", "")}')
    elif len(a) == 3 and a[0] == 'header':
        out, text = Path(a[2]), header(load(a[1])); out.parent.mkdir(parents=True, exist_ok=True)
        if not (out.exists() and out.read_text() == text):   # written only when it changes: make runs this every time (the profile folder can change under the same GAME), and an unchanged header must not rebuild the host
            tmp = out.with_name(out.name + '.tmp'); tmp.write_text(text); tmp.replace(out)
    elif len(a) == 3 and a[0] == 'runtime_json':
        out = Path(a[2]); out.parent.mkdir(parents=True, exist_ok=True)
        text = json.dumps(runtime_dict(load(a[1])), indent=2, ensure_ascii=False) + '\n'
        if not (out.exists() and out.read_text(encoding='utf-8') == text):
            tmp = out.with_name(out.name + '.tmp'); tmp.write_text(text, encoding='utf-8'); tmp.replace(out)
    elif len(a) == 2 and a[0] == 'runtime_header':
        out, text = Path(a[1]), runtime_header(); out.parent.mkdir(parents=True, exist_ok=True)
        if not (out.exists() and out.read_text(encoding='utf-8') == text):
            tmp = out.with_name(out.name + '.tmp'); tmp.write_text(text, encoding='utf-8'); tmp.replace(out)
    elif len(a) == 3 and a[0] == 'modules':   # the modules to load from a folder of rewritten modules: its main build's row, else all the profile's (main.c profile_modules)
        g, bid = load(a[1]), re.search(r'^# BUILD_ID\s+(\w+)', (Path(a[2]) / 'main.fixups.tsv').read_text(errors='replace'), re.M)
        print(' '.join(g.build_modules().get(bid.group(1) if bid else '', g.words('modules'))))
    elif len(a) == 2 and a[0] == 'dir':
        print(load(a[1]).dir)
    elif len(a) == 3 and a[0] == 'link':   # link → the profile folder (replaced when it points elsewhere)
        d, ln = load(a[1]).dir, Path(a[2]); ln.parent.mkdir(parents=True, exist_ok=True)
        if not (ln.is_symlink() and Path(os.readlink(ln)) == d):
            if ln.is_symlink() or ln.exists(): ln.unlink()
            ln.symlink_to(d)
    elif len(a) in (2, 3):
        print(load(a[0]).get(*a[1:]))
    else:
        sys.exit(__doc__ or 'usage: game.py list | game.py <id> <key> [<default>] | game.py header <id> <out.h> | game.py runtime_json <id> <out.json> | game.py runtime_header <out.h> | game.py modules <id> <rewritten modules> | game.py dir <id> | game.py link <id> <link>')
