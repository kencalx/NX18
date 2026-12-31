#!/usr/bin/env python3
"""A target frame rate the game steps by, found in main by the code that reads and sets it, without a build ID: patch_nso.py writes its place into main's fixups (FPS_TARGET_PTR, the
global pointer's offset, and FPS_TARGET_FIELD, the field's offset in the object it points to), and the host writes the profile's fps_target there (hle_fpslock.c).
For an int32 frame rate, readers load it into a float register, convert it and divide 60.0 by it: the vsyncs one frame stands for, by which
they step the game (ldr sN, [xB, #F]; scvtf sC, sN; fdiv sD, s60, sC, the 60.0 made by movz wK, #0x4270, lsl #16 and fmov). The game sets it with an immediate 30 or 60 (str wK, [xB, #F]).
The object's address is loaded from the global each time: ldr xB, [xA], xA made by adrp + add (the global) or adrp + ldr (its GOT slot, the module's relative relocations applied).
A field with at least MIN_READERS such readers and a store of 30 is the target; exactly one must be, or nothing is written (two give a [RED] line).
Found on Fire Emblem Fortune's Weave v131072 (Intelligent Systems' engine, its gxc graphics object; 59 readers, 30 set where gameplay starts and 60 for the title and menus, and its present
asks for interval 60 / target). Checked on 100 mains on the drives (2026-11-03): it finds 55 of those 59 readers, and not one reader in any other main, Paper Mario: The Origami King
and The Thousand-Year Door (Intelligent Systems' older engine) among them.
Usage on its own: fps_target.py <module>... (what it finds in each)"""
import struct, sys, os

# A reader is the division of 60.0 by the field. Fortune's Weave has 59; a lone division of 60 by an int field (a rate in a menu, a timer) must not count as the game's step
MIN_READERS = 8
SIXTY = 0x42700000   # 60.0f

def adrp_page(w, pc):
    imm = ((((w >> 5) & 0x7FFFF) << 2) | ((w >> 29) & 3)) << 12
    if imm & (1 << 32): imm -= 1 << 33
    return (pc & ~0xFFF) + imm
def is_adrp(w): return (w & 0x9F000000) == 0x90000000
def movz_w(w):   # movz wD, #imm{, lsl #16}: (d, value), or None
    if (w & 0xFF800000) != 0x52800000: return None
    return w & 31, ((w >> 5) & 0xFFFF) << (16 * ((w >> 21) & 1))

def writes(u):   # the general register an instruction writes, roughly: Rd of anything but stores, branches and FP / SIMD loads (None)
    if (u & 0x0A000000) == 0x08000000:   # loads and stores
        if not (u >> 22) & 1 or (u >> 26) & 1: return None   # a store, or a load into an FP / SIMD register
        return u & 31
    if (u & 0x1C000000) == 0x14000000: return None   # branches, system instructions
    if (u & 0x1F000000) == 0x1E000000 and (u >> 29) & 1 == 0 and (u & 0xFFFFFC00) not in (0x1E260000, 0x9E660000): return None   # FP data processing (fmov wD, sN writes a general one)
    return u & 31

def relocated(img):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from loader_census import got_values
    return got_values(img)

def globals_of(img):
    """global_of(i, b): the global whose value register xB holds at word offset i (ldr xB, [xA] a few words before, xA the global's address made by adrp + add, or loaded from
    its GOT slot by adrp + ldr, the module's relative relocations applied), or None. Also used by ue_fixed_rate.py (Unreal's GEngine)"""
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    rel = None
    def page_of(i, a):
        """The page adrp xA made a few words before word offset i, with xA written by nothing in between, or None"""
        for k in range(i - 4, max(0, i - 24), -4):
            u = word(k)
            if is_adrp(u) and u & 31 == a: return adrp_page(u, k)
            if writes(u) == a: return None
        return None
    def global_of(i, b):
        """The global whose value xB holds at word offset i (ldr xB, [xA] a few words before, xA the global's address), or None"""
        nonlocal rel
        for k in range(i - 4, max(0, i - 40), -4):
            u = word(k)
            if u & 31 == b and (u & 0xFFC00000) == 0xF9400000:   # ldr xB, [xA, #imm]
                if (u >> 10) & 0xFFF: return None
                a = (u >> 5) & 31
                for k2 in range(k - 4, max(0, k - 32), -4):
                    v = word(k2)
                    if v & 31 != a: continue
                    if (v & 0xFFC00000) == 0x91000000 and (v >> 5) & 31 == a:   # add xA, xA, #lo
                        page = page_of(k2, a)
                        return page + ((v >> 10) & 0xFFF) if page is not None else None
                    if (v & 0xFFC00000) == 0xF9400000 and (v >> 5) & 31 == a:   # ldr xA, [xA, #got]: the GOT slot
                        page = page_of(k2, a)
                        if page is None: return None
                        if rel is None: rel = relocated(img)
                        return rel.get(page + ((v >> 10) & 0xFFF) * 8)
                    return None
                return None
            if writes(u) == b: return None   # xB written by something else
        return None
    return global_of

def find(img, text_end, ro_off, data_off):
    """(offset of the global pointer, offset of the field, reason), or (None, None, why not); why starts '[RED] ' when more than one field qualifies"""
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    global_of = globals_of(img)
    readers, stores = {}, {}
    for i in range(0, text_end, 4):
        u = word(i)
        if (u & 0xFFC00000) == 0xBD400000:   # ldr sT, [xB, #F]
            t, b, f = u & 31, (u >> 5) & 31, ((u >> 10) & 0xFFF) * 4
            conv = next((k for k in range(i + 4, min(text_end, i + 24), 4) if (word(k) & 0xFFFFFFE0) == 0x5E21D800 | t << 5), None)   # scvtf sC, sT
            if conv is None: continue
            c = word(conv) & 31
            div = next((k for k in range(conv + 4, min(text_end, conv + 20), 4) if (word(k) & 0xFFE0FC00) == 0x1E201800 and (word(k) >> 16) & 31 == c), None)   # fdiv sD, sM, sC
            if div is None: continue
            m = (word(div) >> 5) & 31
            fm = next((k for k in range(div - 4, max(0, div - 48), -4) if (word(k) & 0xFFFFFC1F) == 0x1E270000 | m), None)   # fmov sM, wK
            if fm is None or not any((z := movz_w(word(k))) and z == ((word(fm) >> 5) & 31, SIXTY) for k in range(fm - 4, max(0, fm - 32), -4)): continue
            g = global_of(i, b)
            if g is not None and g >= data_off: readers.setdefault((g, f), []).append(i)
        elif (u & 0xFFC00000) == 0xB9000000:   # str wK, [xB, #F]
            k_, b, f = u & 31, (u >> 5) & 31, ((u >> 10) & 0xFFF) * 4
            val = next((z[1] for k in range(i - 4, max(0, i - 32), -4) if (z := movz_w(word(k))) and z[0] == k_), None)
            if val not in (30, 60): continue
            g = global_of(i, b)
            if g is not None and g >= data_off: stores.setdefault((g, f), []).append((i, val))
    found = [(g, f) for (g, f), r in readers.items() if len(r) >= MIN_READERS and any(v == 30 for _, v in stores.get((g, f), ()))]
    if not found:
        best = max(readers.items(), key=lambda x: len(x[1]), default=None)
        return None, None, 'no target frame rate' + (f' (most readers: {len(best[1])} of [{best[0][0]:#x}]+{best[0][1]:#x}, stores {[v for _, v in stores.get(best[0], ())]})' if best else '')
    if len(found) > 1: return None, None, '[RED] target frame rate: ' + ', '.join(f'[{g:#x}]+{f:#x}' for g, f in found) + ' qualify'
    g, f = found[0]
    st = stores[(g, f)]
    return g, f, f'target frame rate at [{g:#x}]+{f:#x}: {len(readers[(g, f)])} readers of 60 / target, set to ' + ', '.join(f'{v} at {a:#x}' for a, v in st)


def find_re_engine(img, text_end, data_off):
    """Find the float MaxFps of via.Application through its timing loop and native accessors."""
    if not all(name in img for name in (b'via.Application\0', b'get_MaxFps\0', b'set_MaxFps\0')):
        return None, None, ''
    # The reviewed GameThread loop compares elapsed frame units with base / MaxFps.
    # Its fixed-step branch divides the same fields. The two paths supply the
    # step without changing the base rate, which the game uses as a time unit.
    wait = struct.pack('<3I', 0x1e2119af, 0xbd041e60, 0x1e2021e0)  # fdiv s15,s13,s1; str s0,[x19,#0x41c]; fcmp s15,s0
    fixed = struct.pack('<2I', 0xf9000bf9, 0x1e2019a1)              # str x25,[sp,#0x10]; fdiv s1,s13,s0
    from nso_code import fde_ranges
    import bisect
    ranges = fde_ranges(img)
    starts = [start for start, _ in ranges]
    words = struct.Struct('<I')
    fields = set()
    for at in _sites(img, wait, text_end):
        i = bisect.bisect_right(starts, at) - 1
        if i < 0: continue
        start, end = ranges[i]
        if at - 4 < start or at + len(wait) > end: continue
        cap = words.unpack_from(img, at - 4)[0]
        if cap & 0xffc003ff != 0xbd400261: continue   # ldr s1,[x19,#MaxFps]
        limit = (cap >> 10 & 0xfff) * 4
        if limit < 4: continue
        base = struct.pack('<I', (cap & 0x003ffc00) - 0x400 | 0xbd40026d)  # ldr s13,[x19,#BaseFps]
        same_limit = struct.pack('<I', cap - 1) + fixed                    # ldr s0,[x19,#MaxFps]
        if img.rfind(base, start, at - 4) != -1 and img.find(same_limit, at + len(wait), end) != -1:
            fields.add(limit)
    if not fields: return None, None, ''

    # Four neighboring accessors get/set the base and get/set MaxFps through
    # the same singleton. Their GOT relocations yield the pointer slot.
    rel = relocated(img)
    candidates = set()
    for limit in fields:
        base = limit - 4
        getter = struct.pack('<3I', 0xf9400108, 0xbd400100 | base << 8, 0xd65f03c0)
        for at in _sites(img, getter, text_end):
            first = at - 8
            if first < 0 or first + 80 > text_end: continue
            slots = set()
            for j, field in enumerate((base, base, limit, limit)):
                pc = first + j * 20
                page, got, obj, access, ret = struct.unpack_from('<5I', img, pc)
                op = 0xbd400100 if j % 2 == 0 else 0xbd000100
                if (page & 0x9f00001f != 0x90000008 or got & 0xffc003ff != 0xf9400108
                        or obj != 0xf9400108 or access != op | field << 8 or ret != 0xd65f03c0):
                    break
                slots.add(rel.get(adrp_page(page, pc) + (got >> 10 & 0xfff) * 8))
            else:
                if len(slots) != 1: continue
                ptr = slots.pop()
                if ptr is not None and data_off <= ptr and ptr % 8 == 0:
                    candidates.add((ptr, limit))
    if len(candidates) > 1:
        return None, None, '[RED] multiple via.Application MaxFps candidates'
    if not candidates: return None, None, ''
    ptr, field = candidates.pop()
    return ptr, field, f'RE Engine MaxFps at [{ptr:#x}]+{field:#x}'


def find_hedgehog_engine(img, text_end, data_off, data_end):
    """Find the Hedgehog Engine 2 frame clock through its settings writer and resolution budget reader."""
    word = struct.Struct('<I')
    global_of = globals_of(img)
    # The frame-clock reset copies its mode and FPS from the settings object, then starts a new timing sample.
    reset = struct.pack('<3I', 0x39407008, 0x39004268, 0xb9401808)  # ldrb w8,[x0,#0x1c]; strb w8,[x19,#0x10]; ldr w8,[x0,#0x18]
    settings = set()
    for at in _sites(img, reset, text_end):
        store = at + len(reset)
        if store + 8 > text_end: continue
        rate, measured = struct.unpack_from('<II', img, store)
        if rate & 0xffc003ff != 0xb9000268 or measured != 0xb9014668: continue  # str w8,[x19,#FPS]; str w8,[x19,#0x144]
        ptr = global_of(store, 19)
        if ptr is not None and data_off <= ptr <= data_end - 8 and ptr % 8 == 0:
            settings.add((ptr, (rate >> 10 & 0xfff) * 4))
    # Dynamic resolution uses 1000 * (1 / FPS) from the same clock. The scheduler uses 1 / FPS for its wait and simulation step.
    budget = struct.pack('<8I', 0x1e2e1002, 0x1e231844, 0x52a88f48, 0x1e270105,  # 1 / FPS, load 1000.0f
                         0x528aaac8, 0x72a830a8, 0x1e250884, 0x1e202068)  # load fallback bits, multiply, compare FPS with zero
    candidates = set()
    if settings:
        for at in _sites(img, budget, text_end):
            if at < 4: continue
            load, = word.unpack_from(img, at - 4)
            if load & 0xffc003ff != 0xbd400103: continue  # ldr s3,[x8,#FPS]
            clock = global_of(at - 4, 8), (load >> 10 & 0xfff) * 4
            if clock in settings: candidates.add(clock)
    if len(candidates) > 1: return None, None, '[RED] multiple Hedgehog Engine 2 frame clocks'
    if not candidates: return None, None, ''
    ptr, field = candidates.pop()
    return ptr, field, f'Hedgehog Engine 2 frame clock at [{ptr:#x}]+{field:#x}'


def find_float(img, text_end, data_off, data_end):
    ptr, field, why = find_re_engine(img, text_end, data_off)
    return (ptr, field, why) if why else find_hedgehog_engine(img, text_end, data_off, data_end)


def liquid_render_limit(img, text_end):
    """Find Liquid Engine's two immediate loads of the same pre-present period."""
    import nso_match
    import nso_syms

    # Compare the elapsed milliseconds to 33.333332f, then use the same value
    # to compute the remaining whole milliseconds for usleep. The branch skips
    # the entire sleep, and both paths continue to RenderingDeviceNvn::Present.
    wait = struct.pack('<14I', 0x528aaaa8, 0x72a840a8, 0x1e624000, 0x1e210800, 0x1e270101,
                       0x1e212000, 0x5400012a, 0x528aaaa9, 0x72a840a9, 0x1e270121,
                       0x52807d08, 0x1e203820, 0x1e390009, 0x1b087d20)
    if img.find(wait, 0, text_end) < 0:
        return ()
    symbols = nso_syms.defined(img)
    start, size = symbols.get('_ZN14LiquidRenderer17_OnProcessMessageEP13MessageHeader', (0, 0))
    present, present_size = symbols.get('_ZN18RenderingDeviceNvn7PresentEP8RDWindow', (0, 0))
    if (start | present) & 3 or not (0 < start < start + size <= text_end and 0 < present < present + present_size <= text_end):
        return ()
    sites = list(_sites(img[start:start + size], wait, size))
    if len(sites) != 1:
        return ()
    at = start + sites[0]
    sleep = at + len(wait)
    if sleep + 12 > start + size:
        return ()
    sleep_call, load_window, present_call = struct.unpack_from('<3I', img, sleep)

    def called_from(pc, word):
        if word & 0xfc000000 == 0x94000000:
            return pc + 4 * ((word & 0x1ffffff) - (word & 0x2000000))

    sleep_target = called_from(sleep, sleep_call)
    # The window argument loads into x0. Its field offset can vary by layout.
    if sleep_target is None or load_window & 0xffc0001f != 0xf9400000 or called_from(sleep + 8, present_call) != present:
        return ()
    try:
        if nso_match.Image(img, text_end)._plt_import(sleep_target) == 'usleep':
            return at, at + 0x1c
    except nso_match.MatchError:
        pass
    return ()


def fromsoft_flipper_table(img, text_end, ro_off, data_off):
    """Find FromSoftware's CSFlipper target frame-time table in rodata without a build ID.

    CSFlipper::Execute reads table[mode - 4] (10 floats: 1/30, 1/60, 1/40x6, 1/120, 1/40)
    and spin-waits on nn::os::GetSystemTick until elapsed >= target_dt while stepping
    simulation by real elapsed time (Game.IsVFRMode = 1). Returns (table_off, count, why)
    or (None, 0, why). Fails closed on missing verification or multiple candidates.
    """
    if (b'CSFlipper\0' not in img
            or 'Game.FlipMode\0'.encode('utf-16le') not in img
            or 'Game.IsVFRMode\0'.encode('utf-16le') not in img):
        return None, 0, ''

    count = 10
    span = count * 4
    dt30, dt60, dt120 = 0x3d088889, 0x3c888889, 0x3c088889
    head = struct.pack('<2I', dt30, dt60)
    cands = []
    pos = ro_off
    while pos + span <= data_off:
        at = img.find(head, pos, data_off - span + len(head))
        if at < 0:
            break
        pos = at + 1
        if at & 3:
            continue
        words = struct.unpack_from(f'<{count}I', img, at)
        floats = struct.unpack_from(f'<{count}f', img, at)
        if words[8] == dt120 and all(0.008 <= f <= 0.05 for f in floats):
            cands.append(at)
    if not cands:
        return None, 0, ''

    import bisect
    import nso_code
    import nso_match

    cand_set = set(cands)
    cand_pages = {c & ~0xfff for c in cands}
    insns = struct.unpack_from(f'<{text_end // 4}I', img, 0)
    word = lambda pc: insns[pc >> 2]

    def resolve_adrp_add(start_pc, end_pc, reg):
        for k in range(end_pc - 4, max(start_pc - 4, -4), -4):
            u = word(k)
            if (u & 0xffc00000) == 0x91000000 and (u & 31) == reg:
                rn = (u >> 5) & 31
                lo = (u >> 10) & 0xfff
                for k2 in range(k - 4, max(start_pc - 4, -4), -4):
                    v = word(k2)
                    if is_adrp(v) and (v & 31) == rn:
                        return adrp_page(v, k2) + lo
                    if writes(v) == rn:
                        return None
                return None
            if writes(u) == reg:
                return None
        return None

    refs = {c: [] for c in cands}
    for idx, u in enumerate(insns):
        if not is_adrp(u):
            continue
        pc = idx * 4
        page = adrp_page(u, pc)
        if page not in cand_pages:
            continue
        rd = u & 31
        for j in range(1, 8):
            if idx + j >= len(insns):
                break
            v = insns[idx + j]
            if (v & 0xffc00000) == 0x91000000 and ((v >> 5) & 31) == rd:
                tgt = page + ((v >> 10) & 0xfff)
                if tgt in cand_set:
                    refs[tgt].append((pc + j * 4, v & 31))
                    break
            if writes(v) == rd:
                break

    ranges = nso_code.fde_ranges(img)
    starts = [s for s, _ in ranges]
    try:
        module = nso_match.Image(img, text_end)
    except nso_match.MatchError:
        return None, 0, ''

    verified = []
    for tbl in cands:
        sites = refs[tbl]
        if not sites:
            continue
        ok_sites = []
        bad = False
        for add_pc, reg_a in sites:
            ldr_s = None
            for pc in range(add_pc + 4, min(text_end, add_pc + 36), 4):
                u = word(pc)
                # ldr sD, [xA, wM, uxtw/sxtw #2]
                if (u & 0xffe0cc00) == 0xbc604800 and ((u >> 5) & 31) == reg_a and ((u >> 12) & 1):
                    ldr_s = (pc, u & 31, (u >> 16) & 31)
                    break
                if writes(u) == reg_a:
                    break
            if ldr_s is None:
                bad = True
                break
            ldr_pc, sreg, mreg = ldr_s
            # Store loaded target_dt into CSFlipper object: str sD, [xObj, #off]
            has_store = any(
                (word(pc) & 0xffc0001f) == (0xbd000000 | sreg)
                for pc in range(ldr_pc + 4, min(text_end, ldr_pc + 36), 4)
            )
            # Paired present-interval table load: ldr wI, [xB, wM, uxtw/sxtw #2]
            has_itv = False
            for pc in range(max(0, ldr_pc - 24), min(text_end, ldr_pc + 28), 4):
                u = word(pc)
                if (u & 0xffe0cc00) == 0xb8604800 and ((u >> 16) & 31) == mreg and ((u >> 12) & 1):
                    reg_b = (u >> 5) & 31
                    itv_tbl = resolve_adrp_add(max(0, pc - 40), pc, reg_b)
                    if itv_tbl is not None and ro_off <= itv_tbl and itv_tbl + span <= data_off and (itv_tbl & 3) == 0:
                        itvs = struct.unpack_from(f'<{count}I', img, itv_tbl)
                        if all(v <= 4 for v in itvs) and itvs[0] >= 1 and itvs[8] == 0:
                            has_itv = True
                            break
            if not (has_store and has_itv):
                bad = True
                break
            # Verify enclosing function calls nn::os::GetSystemTick
            fi = bisect.bisect_right(starts, ldr_pc) - 1
            if fi < 0:
                bad = True
                break
            fstart, fend = ranges[fi]
            if not (fstart <= ldr_pc < fend):
                bad = True
                break
            has_tick = False
            for pc in range(fstart, fend, 4):
                u = word(pc)
                if (u & 0xfc000000) == 0x94000000:
                    imm = u & 0x03ffffff
                    if imm & 0x02000000:
                        imm -= 0x04000000
                    tgt = pc + imm * 4
                    try:
                        if module._plt_import(tgt) == '_ZN2nn2os13GetSystemTickEv':
                            has_tick = True
                            break
                    except nso_match.MatchError:
                        pass
            if not has_tick:
                bad = True
                break
            ok_sites.append(ldr_pc)
        if not bad and ok_sites:
            verified.append((tbl, ok_sites[0]))

    if not verified:
        return None, 0, ''
    if len(verified) > 1:
        desc = ', '.join(f'main+{t:#x}' for t, _ in verified)
        return None, 0, f'[RED] FromSoftware CSFlipper frame-time tables {desc} qualify'
    tbl, site = verified[0]
    return tbl, count, f'FromSoftware CSFlipper frame-time table at main+{tbl:#x} ({count} slots, reader at main+{site:#x})'


def _sites(img, pattern, end):
    at = img.find(pattern, 0, end)
    while at >= 0:
        if at % 4 == 0: yield at
        at = img.find(pattern, at + 1, end)


def find_anvil_limiter(img, text_end, ro_off, data_off, data_end=None):
    """Find Ubisoft Anvil's float FrameRateTarget limiter object and <40 fps mode flag without a build ID.

    Anchored on the engine's reflected FrameRateTarget / UseFrameRateLimiterInCutscene strings and the leaf
    setter that computes `low_fps = (0.0f < target && target < 40.0f)` (`movz wK, #0x4220, lsl #16`, `fcmp`,
    `fccmp #4, mi`, `cset gt`, `strb [low_flag]`) and stores `target` to `[main + lim_ptr] + field`. Verified
    against the matching 4-instruction leaf getter and the cutscene/backup restore site (`+field+4` -> `+field`),
    setting `copies = 2` when both active and saved backup slots exist. Fails closed on ambiguity.
    """
    if b'FrameRateTarget\0' not in img or b'UseFrameRateLimiterInCutscene\0' not in img:
        return None, ''
    end_limit = len(img) if data_end is None else data_end
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    global_of = globals_of(img)

    def resolve_adrp_off(start, end, reg, lo_off):
        for k in range(end - 4, start - 4, -4):
            u = word(k)
            if is_adrp(u) and (u & 31) == reg:
                return adrp_page(u, k) + lo_off
            if writes(u) == reg:
                return None
        return None

    def resolve_ptr_load(start, at, reg):
        # Resolve x<reg> loaded from [main + ptr] via adrp + ldr [xB, #lo], adrp + add + ldr, or GOT.
        for j in range(at - 4, max(start - 4, at - 40), -4):
            v = word(j)
            if (v & 0xffc0001f) == (0xf9400000 | reg):
                lo8 = ((v >> 10) & 0xfff) * 8
                if lo8:
                    return resolve_adrp_off(start, j, (v >> 5) & 31, lo8)
                return global_of(at, reg)
            if writes(v) == reg:
                return None
        return None

    # Fast C-speed scan for `movz wK, #0x4220, lsl #16` (40.0f): bytes 1..3 are always 0x44, 0xa8, 0x52.
    sites40 = []
    pos = 0
    while True:
        at = img.find(b'\x44\xa8\x52', pos, text_end)
        if at < 0:
            break
        pos = at + 1
        pc = at - 1
        if pc >= 0 and (pc & 3) == 0 and (word(pc) & 0xffffffe0) == 0x52a84400:
            sites40.append(pc)
    if not sites40:
        return None, ''

    cands = {}
    for pc in sites40:
        f_end = None
        for k in range(pc + 4, min(text_end, pc + 64), 4):
            w = word(k)
            if w == 0xd65f03c0:   # ret
                f_end = k
                break
            if (w >> 26) == 0x25:   # bl -> not a leaf setter
                break
        if f_end is None:
            continue
        f_start = max(0, pc - 8)
        k_reg = word(pc) & 31
        s_40 = None
        has_cmp = False
        has_fccmp = False
        cset_reg = None
        low_flag = None
        lim_ptr = None
        field = None
        for k in range(f_start, f_end, 4):
            w = word(k)
            if (w & 0xffffffe0) == (0x1e270000 | (k_reg << 5)):
                s_40 = w & 31
            elif s_40 is not None and w == (0x1e202000 | (s_40 << 16)):   # fcmp s0, s_40
                has_cmp = True
            elif (w & 0xffe0fc1f) == 0x1e204404 and ((w >> 5) & 31) == 0:   # fccmp s0, s?, #4, mi
                has_fccmp = True
            elif (w & 0xffffffe0) == 0x1a9fd7e0:   # cset wC, gt
                cset_reg = w & 31
            elif cset_reg is not None and (w & 0xffc0001f) == (0x39000000 | cset_reg):   # strb wC, [xP, #imm]
                addr = resolve_adrp_off(f_start, k, (w >> 5) & 31, (w >> 10) & 0xfff)
                if addr is not None and data_off <= addr < end_limit:
                    low_flag = addr
            elif (w & 0xffc0001f) == 0xbd000000:   # str s0, [xQ, #field]
                q = (w >> 5) & 31
                foff = ((w >> 10) & 0xfff) * 4
                addr = resolve_ptr_load(f_start, k, q)
                if addr is not None and data_off <= addr <= end_limit - 8 and (addr & 7) == 0:
                    lim_ptr, field = addr, foff
        if has_cmp and has_fccmp and low_flag is not None and lim_ptr is not None:
            cands[(lim_ptr, field, low_flag)] = pc

    if not cands:
        return None, ''

    ret_bytes = struct.pack('<I', 0xd65f03c0)
    verified = {}
    for key, setter_pc in cands.items():
        lim_ptr, field, low_flag = key
        imm_w = (field // 4) << 10
        has_getter = False
        for at in _sites(img, ret_bytes, text_end):
            if at < 12:
                continue
            w_s0 = word(at - 4)
            if (w_s0 & 0xfffffc1f) != (0xbd400000 | imm_w):   # ldr s0, [xR, #field]
                continue
            r = (w_s0 >> 5) & 31
            if resolve_ptr_load(max(0, at - 24), at - 4, r) == lim_ptr:
                has_getter = True
                break
        if not has_getter:
            continue
        copies = 1
        for pc in sites40:
            if abs(pc - setter_pc) < 64:
                continue
            win_lo, win_hi = max(0, pc - 32), min(text_end, pc + 96)
            has_ld_bak = False
            has_st_cur = False
            has_flag = False
            for k in range(win_lo, win_hi, 4):
                w = word(k)
                if (w & 0xfffffc1f) == (0xbd400000 | (((field + 4) // 4) << 10)):
                    has_ld_bak = True
                elif (w & 0xfffffc1f) == (0xbd000000 | ((field // 4) << 10)):
                    has_st_cur = True
                elif (w & 0xffc00000) == 0x39000000 and ((w >> 10) & 0xfff) == (low_flag & 0xfff):
                    if resolve_adrp_off(win_lo, k, (w >> 5) & 31, low_flag & 0xfff) == low_flag:
                        has_flag = True
            if has_ld_bak and has_st_cur and has_flag:
                copies = 2
                break
        verified[key] = (setter_pc, copies)

    if len(verified) > 1:
        return None, '[RED] multiple Anvil frame-rate limiters qualify'
    if not verified:
        return None, ''
    (lim_ptr, field, low_flag), (setter_pc, copies) = next(iter(verified.items()))
    return (lim_ptr, field, low_flag, copies), (
        f'Anvil FrameRateTarget at [{lim_ptr:#x}]+{field:#x} ({copies} copies), '
        f'low-FPS flag at {low_flag:#x} (setter {setter_pc:#x})'
    )


def find_katana_fps_mode(img, text_end, ro_off, data_off, data_end=None):
    """Locate Koei Tecmo Katana Engine's uint8 MaxFPSType global (0=30, 1=60, 2=120 fps).

    Matches a leaf SetMaxFPS-like mapper comparing w0 against 30, 60 and 120, mapping them to
    0/1/2 and storing one byte to a writable global, then cross-checks that at least one reader
    loads that byte and indexes a (30, 60, 120) table in rodata (u32[3] or 12-byte stride at +8).
    """
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    end_limit = len(img) if data_end is None else data_end
    pat30 = struct.pack('<I', 0x7100781f)   # cmp w0, #0x1e
    cands = {}

    def resolve_adrp_off(lo, k, reg, imm):
        off = imm
        r = reg
        for j in range(k - 4, lo - 4, -4):
            u = word(j)
            if is_adrp(u) and (u & 31) == r:
                return adrp_page(u, j) + off
            if (u & 0xffc00000) == 0x91000000 and (u & 31) == r and off == 0:
                off = (u >> 10) & 0xfff
                r = (u >> 5) & 31
                continue
            if writes(u) == r:
                return None
        return None

    for pc in _sites(img, pat30, text_end):
        f_start = pc
        for k in range(pc - 4, max(-4, pc - 36), -4):
            w = word(k)
            if w in (0xd65f03c0, 0xd65f0fff) or (w >> 26) == 0x25:
                break
            f_start = k
        f_end = None
        for k in range(pc + 4, min(text_end, pc + 96), 4):
            w = word(k)
            if w in (0xd65f03c0, 0xd65f0fff):
                f_end = k
                break
            if (w >> 26) == 0x25:
                break
        if f_end is None:
            continue
        has60 = has120 = has_m0 = has_m1 = has_m2 = False
        strb_addrs = set()
        for k in range(f_start, f_end, 4):
            w = word(k)
            if w == 0x7100f01f:
                has60 = True
            elif w == 0x7101e01f:
                has120 = True
            elif (w & 0xffffffe0) in (0x2a1f03e0, 0x52800000):
                has_m0 = True
            elif (w & 0xffffffe0) == 0x52800020:
                has_m1 = True
            elif (w & 0xffffffe0) == 0x52800040:
                has_m2 = True
            elif (w & 0xffc00000) == 0x39000000:   # strb wT, [xB, #imm]
                addr = resolve_adrp_off(f_start, k, (w >> 5) & 31, (w >> 10) & 0xfff)
                if addr is not None and data_off <= addr < end_limit:
                    strb_addrs.add(addr)
        if has60 and has120 and has_m0 and has_m1 and has_m2 and len(strb_addrs) == 1:
            cands[next(iter(strb_addrs))] = pc

    if not cands:
        return None, ''

    verified = {}
    for addr, setter_pc in cands.items():
        page = addr & ~0xfff
        off = addr & 0xfff
        ldrb_hi = 0x39400000 | (off << 10)
        add_hi = 0x91000000 | (off << 10)
        ok = False
        for pc in range(0, text_end - 4, 4):
            w = word(pc)
            if (w & 0xfffffc00) not in (ldrb_hi, add_hi):
                continue
            b = (w >> 5) & 31
            matched_adrp = False
            for j in range(pc - 4, max(-4, pc - 28), -4):
                u = word(j)
                if is_adrp(u) and (u & 31) == b:
                    matched_adrp = (adrp_page(u, j) == page)
                    break
                if writes(u) == b:
                    break
            if not matched_adrp:
                continue
            for k in range(pc + 4, min(text_end - 4, pc + 84), 4):
                u = word(k)
                if not is_adrp(u):
                    continue
                tp = adrp_page(u, k)
                tr = u & 31
                for k2 in range(k + 4, min(text_end, k + 24), 4):
                    v = word(k2)
                    if (v & 0xffc00000) == 0x91000000 and ((v >> 5) & 31) == tr:
                        taddr = tp + ((v >> 10) & 0xfff)
                        if ro_off <= taddr <= data_off - 36:
                            if struct.unpack_from('<3I', img, taddr) == (30, 60, 120):
                                ok = True
                                break
                            if (struct.unpack_from('<I', img, taddr + 8)[0],
                                struct.unpack_from('<I', img, taddr + 20)[0],
                                struct.unpack_from('<I', img, taddr + 32)[0]) == (30, 60, 120):
                                ok = True
                                break
                        break
                    if writes(v) == tr:
                        break
                if ok:
                    break
            if ok:
                break
        if ok:
            verified[addr] = setter_pc

    if len(verified) > 1:
        return None, '[RED] multiple Katana MaxFPSType globals qualify'
    if not verified:
        return None, ''
    addr, setter_pc = next(iter(verified.items()))
    return addr, f'Katana MaxFPSType enum at main+{addr:#x} (setter {setter_pc:#x})'


def find_katana_fps_table_mode(img, text_end, ro_off, data_off, data_end=None):
    """Locate Koei Tecmo Katana Engine's int32 FPS mode global indexing its 20-byte rodata table.

    The table rows are {uint32 fps, float dt, uint32 present_interval, uint32 u3, float max_dt}:
    [0]=60, [1]=30, [2]=60, [3]=120, ... Cross-checks that a single writable int32 global is both
    read (ldrsw + stride-20 multiply into that table, >=4 sites) and written (str in a table setter).
    """
    end_limit = len(img) if data_end is None else data_end
    pat = struct.pack('<IfIIfIfIIfIfIIfIfIIf',
                      60, 1.0 / 60.0, 1, 1, 1.0 / 15.0,
                      30, 1.0 / 30.0, 2, 2, 1.0 / 15.0,
                      60, 1.0 / 60.0, 1, 1, 1.0 / 15.0,
                      120, 1.0 / 120.0, 1, 1, 1.0 / 15.0)
    tpos = img.find(pat, ro_off, data_off)
    if tpos < 0:
        return None, ''
    if img.find(pat, tpos + 1, data_off) >= 0:
        return None, '[RED] multiple Katana 20-byte FPS tables qualify'

    word = lambda a: struct.unpack_from('<I', img, a)[0]
    rel = relocated(img)

    def is_cf(u):
        return ((u & 0x7c000000) == 0x14000000 or (u & 0xfe000000) == 0xd6000000 or
                (u & 0x7e000000) in (0x34000000, 0x36000000) or (u & 0xff000010) == 0x54000000)

    def clobbers(u, reg):
        if is_cf(u):
            return False
        if (u & 0x3e400000) == 0x28400000 and not ((u >> 26) & 1):  # ldp / ldnp / ldpsw
            if (u & 31) == reg or ((u >> 10) & 31) == reg:
                return True
            return ((u >> 23) & 3) in (1, 3) and ((u >> 5) & 31) == reg
        if (u & 0xffc00000) == 0xb9800000 or (u & 0xffe00c00) == 0xb8800000:  # ldrsw
            return (u & 31) == reg
        return writes(u) == reg

    def mov_src(u, rd):
        if (u & 0x7fe0ffe0) == 0x2a0003e0 and (u & 31) == rd:  # mov xD/wD, xM/wM
            rm = (u >> 16) & 31
            return rm if rm != 31 else None
        if (u & 0xfffffc00) == 0x93407c00 and (u & 31) == rd:  # sxtw xD, wN
            rn = (u >> 5) & 31
            return rn if rn != 31 else None
        return None

    def resolve_global_addr(lo, k, reg, off=0):
        r, extra = reg, off
        for j in range(k - 4, lo - 4, -4):
            u = word(j)
            if is_cf(u):
                return None
            if is_adrp(u) and (u & 31) == r:
                return adrp_page(u, j) + extra
            if (u & 0xffc00000) == 0x91000000 and (u & 31) == r and extra == off:
                extra += (u >> 10) & 0xfff
                r = (u >> 5) & 31
                continue
            if (u & 0xffc00000) == 0xf9400000 and (u & 31) == r and extra == 0:
                got_off = ((u >> 10) & 0xfff) * 8
                b = (u >> 5) & 31
                for j2 in range(j - 4, lo - 4, -4):
                    v = word(j2)
                    if is_cf(v):
                        return None
                    if is_adrp(v) and (v & 31) == b:
                        return rel.get(adrp_page(v, j2) + got_off)
                    if clobbers(v, b):
                        return None
                return None
            if clobbers(u, r):
                return None
        return None

    def holds_20(blk_lo, before_pc, reg):
        r = reg
        for k in range(before_pc - 4, blk_lo - 4, -4):
            u = word(k)
            if (z := movz_w(u)) and z[0] == r:
                return z[1] == 20
            src = mov_src(u, r)
            if src is not None:
                r = src
                continue
            if clobbers(u, r):
                return False
        return False

    tpage, tlo = tpos & ~0xfff, tpos & 0xfff
    readers, writers = {}, {}
    for pc in range(0, text_end - 4, 4):
        w = word(pc)
        if not is_adrp(w) or adrp_page(w, pc) != tpage:
            continue
        tr = w & 31
        add_pc = None
        for k in range(pc + 4, min(text_end, pc + 24), 4):
            u = word(k)
            if is_cf(u):
                break
            if (u & 0xffc00000) == 0x91000000 and ((u >> 5) & 31) == tr and ((u >> 10) & 0xfff) == tlo:
                add_pc = k
                break
            if clobbers(u, tr):
                break
        if add_pc is None:
            continue
        treg = word(add_pc) & 31
        blk_lo = pc
        for k in range(pc - 4, max(-4, pc - 0x44), -4):
            if is_cf(word(k)):
                break
            blk_lo = k
        blk_hi = add_pc + 4
        for k in range(add_pc + 4, min(text_end, add_pc + 0x40), 4):
            if is_cf(word(k)):
                break
            blk_hi = k + 4

        for mul_pc in range(blk_lo, blk_hi, 4):
            m = word(mul_pc)
            if (m & 0xffe08000) != 0x9b200000:   # smaddl / smull (bit 15 == 0; excludes smsubl)
                continue
            rd, rn, ra, rm = m & 31, (m >> 5) & 31, (m >> 10) & 31, (m >> 16) & 31
            uses_tab = False
            if ra != 31:
                if mul_pc > add_pc:
                    r = ra
                    for k in range(mul_pc - 4, add_pc, -4):
                        u = word(k)
                        src = mov_src(u, r)
                        if src is not None:
                            r = src
                        elif clobbers(u, r):
                            r = None
                            break
                    uses_tab = (r == treg)
            else:
                # smull xD, wN, wM combined with treg via add or register-offset ldr [treg, xD]
                t_ok = all(not clobbers(word(k), treg) for k in range(add_pc + 4, mul_pc + 4, 4)) if mul_pc > add_pc else True
                d_ok = all(not clobbers(word(k), rd) for k in range(mul_pc + 4, add_pc + 4, 4)) if add_pc > mul_pc else True
                if t_ok and d_ok:
                    for k in range(max(add_pc, mul_pc) + 4, blk_hi, 4):
                        c = word(k)
                        if (((c & 0xffe0fc00) == 0x8b000000 or
                             (c & 0xffe0fc00) in (0xb8606800, 0xf8606800, 0xbc606800, 0xfc606800, 0xb8a06800)) and
                                {(c >> 5) & 31, (c >> 16) & 31} == {treg, rd}):
                            uses_tab = True
                            break
                        if clobbers(c, treg) or clobbers(c, rd):
                            break
            if not uses_tab:
                continue

            rn20 = holds_20(blk_lo, mul_pc, rn)
            rm20 = holds_20(blk_lo, mul_pc, rm)
            if rn20 == rm20:
                continue
            idx_reg = rm if rn20 else rn
            if idx_reg == 31:
                continue

            r = idx_reg
            for k in range(mul_pc - 4, blk_lo - 4, -4):
                u = word(k)
                if (u & 0xffc00000) in (0xb9800000, 0xb9400000) and (u & 31) == r:   # ldrsw / ldr w
                    imm = ((u >> 10) & 0xfff) * 4
                    g = resolve_global_addr(max(blk_lo, k - 0x30), k, (u >> 5) & 31, imm)
                    if g is not None and data_off <= g <= end_limit - 4 and (g & 3) == 0:
                        readers.setdefault(g, set()).add(pc)
                    break
                if (u & 0xffc00000) == 0xb9000000 and (u & 31) == r:                 # str w
                    imm = ((u >> 10) & 0xfff) * 4
                    g = resolve_global_addr(max(blk_lo, k - 0x30), k, (u >> 5) & 31, imm)
                    if g is not None and data_off <= g <= end_limit - 4 and (g & 3) == 0:
                        writers.setdefault(g, set()).add(pc)
                    continue
                src = mov_src(u, r)
                if src is not None:
                    r = src
                    continue
                if clobbers(u, r):
                    break
            if rd != idx_reg:
                for k in range(mul_pc + 4, blk_hi, 4):
                    u = word(k)
                    if (u & 0xffc00000) == 0xb9000000 and (u & 31) == idx_reg:       # str w
                        imm = ((u >> 10) & 0xfff) * 4
                        g = resolve_global_addr(max(blk_lo, k - 0x30), k, (u >> 5) & 31, imm)
                        if g is not None and data_off <= g <= end_limit - 4 and (g & 3) == 0:
                            writers.setdefault(g, set()).add(pc)
                        continue
                    if clobbers(u, idx_reg):
                        break

    cands = [g for g, rs in readers.items() if len(rs) >= 4 and g in writers]
    if len(cands) > 1:
        return None, '[RED] multiple Katana int32 FPS mode globals qualify'
    if not cands:
        return None, ''
    g = cands[0]
    return g, f'Katana int32 FPS mode at main+{g:#x} ({len(readers[g])} readers, {len(writers[g])} writers of table main+{tpos:#x})'


def find_cryengine_fps(img, text_end, ro_off, data_off, data_end=None):
    """Locate CryEngine's sys_MaxFPS CVar int32 and Saber's render-thread minimum period float.

    sys_MaxFPS is anchored on IConsole::Register("sys_MaxFPS", &var, default, ...) in main.
    The render-thread period is anchored on the nn::os::SleepThread wait that sleeps
    (int64)((period - elapsed) * 1e6f) * 1000 ns when period > elapsed.
    """
    end_limit = len(img) if data_end is None else data_end
    if b'sys_MaxFPS\0' not in img[ro_off:data_off]:
        return None, ''
    word = lambda a: struct.unpack_from('<I', img, a)[0]

    def resolve_adrp_add(lo, k, reg, extra=0, allow_bl=False):
        off = extra
        r = reg
        for j in range(k - 4, lo - 4, -4):
            u = word(j)
            if u in (0xd65f03c0, 0xd65f0fff) or (u & 0xfffffc1f) == 0xd61f0000:
                return None
            if not allow_bl and ((u >> 26) == 0x25 or (u & 0xfffffc1f) == 0xd63f0000):
                return None
            if is_adrp(u) and (u & 31) == r:
                return adrp_page(u, j) + off
            if (u & 0xff800000) == 0x91000000 and (u & 31) == r and off == extra:
                off += ((u >> 10) & 0xfff) << (12 * ((u >> 22) & 1))
                r = (u >> 5) & 31
                continue
            if writes(u) == r:
                return None
        return None

    # Step 1: IConsole::Register("sys_MaxFPS", &g_sys_MaxFPS, default_imm, ...)
    str_vas = []
    pos = ro_off
    while True:
        idx = img.find(b'sys_MaxFPS\0', pos, data_off)
        if idx < 0:
            break
        if idx == ro_off or img[idx - 1] == 0:
            str_vas.append(idx)
        pos = idx + 1

    maxfps_cands = {}
    for str_va in str_vas:
        tlo = str_va & 0xfff
        for rn in range(31):
            pat = struct.pack('<I', 0x91000001 | (tlo << 10) | (rn << 5))
            for pc in _sites(img, pat, text_end):
                page_va = resolve_adrp_add(max(0, pc - 32), pc, rn, tlo)
                if page_va != str_va:
                    continue
                # Find the virtual call blr xV after loading the name into x1.
                blr_pc = None
                blr_reg = None
                for k in range(pc + 4, min(text_end, pc + 64), 4):
                    u = word(k)
                    if (u & 0xfffffc1f) == 0xd63f0000:
                        blr_pc = k
                        blr_reg = (u >> 5) & 31
                        break
                    if u in (0xd65f03c0, 0xd65f0fff) or (u & 0x7c000000) == 0x14000000 or (u & 0xfffffc1f) == 0xd61f0000:
                        break
                if blr_pc is None or blr_reg is None:
                    continue
                # Walk back to the start of this call setup block.
                blk_lo = max(0, pc - 40)
                for k in range(pc - 4, blk_lo - 4, -4):
                    u = word(k)
                    if (u in (0xd65f03c0, 0xd65f0fff) or (u & 0x7c000000) == 0x14000000 or
                            (u & 0xfffffc1f) in (0xd61f0000, 0xd63f0000) or
                            (u & 0x7e000000) == 0x34000000 or (u & 0x7e000000) == 0x36000000 or
                            (u & 0xff000010) == 0x54000000):
                        blk_lo = k + 4
                        break
                # Verify vtable dispatch through [x0], w3 immediate default, and x2 static global.
                vt_base = None
                has_vtable = False
                has_w3_imm = False
                x2_va = None
                for k in range(blr_pc - 4, blk_lo - 4, -4):
                    u = word(k)
                    if vt_base is None and (u & 0xffc0001f) == (0xf9400000 | blr_reg):
                        vt_base = (u >> 5) & 31
                    elif vt_base is not None and not has_vtable and u == (0xf9400000 | vt_base):
                        has_vtable = True
                    if not has_w3_imm:
                        if u == 0x2a1f03e3 or (u & 0xff80001f) in (0x52800003, 0x12800003):
                            has_w3_imm = True
                    if x2_va is None and (u & 0xff80001f) == 0x91000002:
                        lo = ((u >> 10) & 0xfff) << (12 * ((u >> 22) & 1))
                        va = resolve_adrp_add(blk_lo, k, (u >> 5) & 31, lo)
                        if va is not None and data_off <= va <= end_limit - 4 and (va & 3) == 0:
                            x2_va = va
                if has_vtable and has_w3_imm and x2_va is not None:
                    maxfps_cands[x2_va] = pc

    if len(maxfps_cands) > 1:
        return None, '[RED] multiple CryEngine sys_MaxFPS globals qualify'
    if not maxfps_cands:
        return None, ''
    maxfps_va, maxfps_site = next(iter(maxfps_cands.items()))

    # Step 2: Saber CryEngine render-thread minimum frame period float (seconds)
    # anchored on nn::os::SleepThread((int64)((period - elapsed) * 1e6f) * 1000).
    period_cands = {}
    if b'_ZN2nn2os11SleepThreadENS_8TimeSpanE\0' in img:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import nso_match
        try:
            module = nso_match.Image(img, text_end)
        except nso_match.MatchError:
            module = None
        if module is not None:
            pos = 0
            while True:
                idx = img.find(b'\x38\x9e', pos, text_end)
                if idx < 0:
                    break
                pos = idx + 2
                if (idx & 3) != 2:
                    continue
                pc = idx - 2
                w = word(pc)
                if (w & 0xfffffc00) != 0x9e380000:  # fcvtzs xD, sN
                    continue
                xd, sn = w & 31, (w >> 5) & 31
                # Require mul x0, xD, xM (with xM = 1000) and bl SleepThread shortly after.
                sleep_pc = None
                mul_reg = None
                for k in range(pc + 4, min(text_end, pc + 24), 4):
                    u = word(k)
                    if (u & 0xffe0fc1f) == 0x9b007c00:  # mul x0, xA, xB
                        ra, rb = (u >> 5) & 31, (u >> 16) & 31
                        if ra == xd:
                            mul_reg = rb
                        elif rb == xd:
                            mul_reg = ra
                    elif (u >> 26) == 0x25:
                        imm = (u & 0x3ffffff) - ((u & 0x2000000) << 1)
                        if module._plt_import(k + imm * 4) == '_ZN2nn2os11SleepThreadENS_8TimeSpanE':
                            sleep_pc = k
                        break
                    elif u in (0xd65f03c0, 0xd65f0fff) or (u & 0x7c000000) == 0x14000000 or (u & 0xfffffc1f) == 0xd61f0000:
                        break
                if sleep_pc is None or mul_reg is None:
                    continue
                has_1000 = any(
                    (word(k) & 0xffe0001f) == (0x52800000 | mul_reg) and ((word(k) >> 5) & 0xffff) == 1000
                    for k in range(max(0, pc - 24), sleep_pc, 4)
                )
                if not has_1000:
                    continue
                # Walk back to verify fmul 1e6f, fsub sPer - sElap, b.le over sleep, fcmp sPer, sElap, ldr sPer, [xB, #imm].
                win_lo = max(0, pc - 64)
                fmul_pc = s_diff = s_scale = None
                for k in range(pc - 4, win_lo - 4, -4):
                    u = word(k)
                    if (u & 0xffe0fc1f) == (0x1e200800 | sn):  # fmul sN, sA, sB
                        fmul_pc = k
                        sa, sb = (u >> 5) & 31, (u >> 16) & 31
                        # Check which operand is 1e6f (0x49742400).
                        for cand_scale, cand_diff in ((sb, sa), (sa, sb)):
                            for m in range(k - 4, max(0, k - 36) - 4, -4):
                                um = word(m)
                                if (um & 0xfffffc1f) == (0x1e270000 | cand_scale):  # fmov sScale, wT
                                    wt = (um >> 5) & 31
                                    lo16 = hi16 = None
                                    for c in range(m - 4, max(0, m - 24) - 4, -4):
                                        uc = word(c)
                                        if (uc & 0xffe0001f) == (0x72a00000 | wt):
                                            hi16 = (uc >> 5) & 0xffff
                                        elif (uc & 0xffe0001f) == (0x52800000 | wt):
                                            lo16 = (uc >> 5) & 0xffff
                                    if hi16 == 0x4974 and lo16 == 0x2400:
                                        s_scale, s_diff = cand_scale, cand_diff
                                    break
                                if (um & 0xffc0001f) == (0xbd400000 | cand_scale):  # ldr sScale, [xR, #imm]
                                    imm_f = ((um >> 10) & 0xfff) * 4
                                    va = resolve_adrp_add(max(0, m - 24), m, (um >> 5) & 31, imm_f)
                                    if va is not None and ro_off <= va <= data_off - 4 and word(va) == 0x49742400:
                                        s_scale, s_diff = cand_scale, cand_diff
                                    break
                            if s_scale is not None:
                                break
                        break
                if fmul_pc is None or s_diff is None:
                    continue
                fsub_pc = s_per = s_elap = None
                for k in range(fmul_pc - 4, max(0, fmul_pc - 24) - 4, -4):
                    u = word(k)
                    if (u & 0xffe0fc1f) == (0x1e203800 | s_diff):  # fsub sDiff, sPer, sElap
                        fsub_pc = k
                        s_per, s_elap = (u >> 5) & 31, (u >> 16) & 31
                        break
                if fsub_pc is None or s_per is None or s_elap is None:
                    continue
                ble_pc = None
                for k in range(fsub_pc - 4, max(0, fsub_pc - 24) - 4, -4):
                    u = word(k)
                    if (u & 0xff00001f) == 0x5400000d:  # b.le
                        imm19 = (u >> 5) & 0x7ffff
                        if imm19 & 0x40000:
                            imm19 -= 0x80000
                        tgt = k + imm19 * 4
                        if sleep_pc + 4 <= tgt <= sleep_pc + 16:
                            ble_pc = k
                        break
                if ble_pc is None:
                    continue
                fcmp_pc = None
                for k in range(ble_pc - 4, max(0, ble_pc - 16) - 4, -4):
                    u = word(k)
                    if u == (0x1e202000 | (s_elap << 16) | (s_per << 5)):  # fcmp sPer, sElap
                        fcmp_pc = k
                        break
                if fcmp_pc is None:
                    continue
                for k in range(fcmp_pc - 4, max(0, fcmp_pc - 20) - 4, -4):
                    u = word(k)
                    if (u & 0xffc0001f) == (0xbd400000 | s_per):  # ldr sPer, [xB, #imm]
                        xb = (u >> 5) & 31
                        imm_f = ((u >> 10) & 0xfff) * 4
                        va = resolve_adrp_add(max(0, k - 96), k, xb, imm_f, allow_bl=(xb >= 19))
                        if va is not None and data_off <= va <= end_limit - 4 and (va & 3) == 0:
                            period_cands[va] = k
                        break

    if len(period_cands) > 1:
        return None, '[RED] multiple CryEngine render-period globals qualify'
    period_va, period_site = next(iter(period_cands.items())) if period_cands else (None, None)
    desc = f'CryEngine sys_MaxFPS at main+{maxfps_va:#x} (reg {maxfps_site:#x})'
    if period_va is not None:
        desc += f', render period at main+{period_va:#x} (sleep {period_site:#x})'
    return (maxfps_va, period_va), desc


if __name__ == '__main__':
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import nso
    for path in sys.argv[1:]:
        try: m = nso.read(path)
        except nso.Error as e: print(f'{path}\t-\t{e}'); continue
        img = bytes(m.image)
        g, f, why = find_float(img, m.text_end, m.segments[2][0], len(img) + m.bss)
        if g is None and not why.startswith('[RED] '): g, f, why = find(img, m.text_end, m.segments[1][0], m.segments[2][0])
        if g is None and not why.startswith('[RED] '):
            av, av_why = find_anvil_limiter(img, m.text_end, m.segments[1][0], m.segments[2][0], len(img) + m.bss)
            if av_why: why = av_why
            else:
                km, km_why = find_katana_fps_mode(img, m.text_end, m.segments[1][0], m.segments[2][0], len(img) + m.bss)
                if not km_why:
                    km, km_why = find_katana_fps_table_mode(img, m.text_end, m.segments[1][0], m.segments[2][0], len(img) + m.bss)
                if km_why: why = km_why
                else:
                    cr, cr_why = find_cryengine_fps(img, m.text_end, m.segments[1][0], m.segments[2][0], len(img) + m.bss)
                    if cr_why: why = cr_why
        print(f'{path}\t{m.build_id[:16].hex()}\t{why}')
