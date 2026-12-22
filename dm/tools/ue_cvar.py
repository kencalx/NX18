#!/usr/bin/env python3
"""Unreal console variables in main found by their registered names, without a build ID: patch_nso.py writes each one's TAutoConsoleVariable offset into main's fixups (UE_CVAR:<name>),
and the host writes the variables the profile decides on (hle_fpslock.c: the frame limit and the present interval, fps_target and ue_fps_cvar; hle_uecvar.c: the texture streaming pool,
ue_texture_pool).
A TAutoConsoleVariable is a global in main's data: its static constructor loads the name (adrp + add), registers it through IConsoleManager (a blr), takes the object's address (adrp + add)
and stores the variable's value pointer at +0x10 (str x0, [xN, #0x10]); the value holds the game thread's copy, then the render thread's. The same sequence registers every variable in the
Unreal games here: Yoshi's Crafted World (UE 4.1x, UTF-32 names), Pikmin 4 (4.26), OCTOPATH TRAVELER II and DRAGON QUEST VII Reimagined (4.27, UTF-16), Hogwarts Legacy (4.27, UTF-8),
OCTOPATH TRAVELER 0 (UE 5, a base constructor called between the address and the store) and FINAL FANTASY RESONANCE (5.6); OCTOPATH TRAVELER (4.18) inlines it, addressing the objects from a page base made far
before the name (registered_at, base_of). A name registered at two objects gives none, with a [RED] reason.
Usage on its own: ue_cvar.py <module>... (the objects of NAMES in each)"""
import re, struct, sys, os

# The variables the host may write: the engine's frame limit, its present interval (rhi., or nvn. in the Switch RHI of UE 4.18), the texture streaming pool, and a game's own frame-limit
# variable a profile names with ue_fps_cvar (SHIN MEGAMI TENSEI V: Vengeance's Project.FrameRateLimit, which its settings apply to t.MaxFPS). A name a profile names must be listed here
# r.DynamicRes.FrameTimeBudget: the dynamic resolution's frame-time budget, written at the target's frame time (hle_fpslock.c; upstream NXNative 62a38b800)
# r.DynamicRes.MinScreenPercentage: the dynamic resolution's floor, clamped down to 50% at 60+ fps so 30-fps Switch profiles can scale down to hold 60 fps (hle_fpslock.c)
NAMES = ('t.MaxFPS', 'rhi.SyncInterval', 'nvn.SyncInterval', 'r.Streaming.PoolSize', 'Project.FrameRateLimit', 'r.DynamicRes.FrameTimeBudget', 'r.DynamicRes.MinScreenPercentage')
# Variables registered as a reference to an engine global (FAutoConsoleVariableRef: the name in x1, the int's address in x2 of the registration), found as the int itself and named
# '&<name>' in the fixups: g.TimeToBlockOnRenderFence, the milliseconds the game thread waits on its render fence per pass before it runs its own tasks again (1 in UE 4.27 and 5.6;
# FFrameEndSync::Sync, hle_uecvar.c ue_fence_block_ms)
REFS = ('g.TimeToBlockOnRenderFence',)
RET = 0xD65F03C0
RETS = (RET, 0xD65F0BFF, 0xD65F0FFF)   # ret, retaa, retab
def _is_br(u): return (u & 0xFFFFFC1F) == 0xD61F0000 or (u & 0xFE1FF800) == 0xD61F0800   # br, braa/brab/braaz/brabz
def _is_call(u): return (u & 0xFC000000) == 0x94000000 or (u & 0xFFFFFC1F) == 0xD63F0000 or (u & 0xFE1FF800) == 0xD63F0800   # bl, blr, blraa/blrab/blraaz/blrabz

def adrp_page(w, pc):
    imm = ((((w >> 5) & 0x7FFFF) << 2) | ((w >> 29) & 3)) << 12
    if imm & (1 << 32): imm -= 1 << 33
    return (pc & ~0xFFF) + imm
def is_adrp(w): return (w & 0x9F000000) == 0x90000000
def add_imm(w):   # add Xd, Xn, #imm (64-bit, optionally shifted by 12): (d, n, imm), or None
    if (w & 0xFF800000) != 0x91000000: return None
    return w & 31, (w >> 5) & 31, ((w >> 10) & 0xFFF) << (12 * ((w >> 22) & 1))

def writes(u, r):
    """Whether the instruction u may write general register r (r < 31). Errs towards yes: a write it cannot rule out stops base_of's search, which then finds nothing"""
    d, n, t2 = u & 31, (u >> 5) & 31, (u >> 10) & 31
    if (u & 0x7C000000) == 0x14000000: return (u >> 31) and r == 30                                   # b, bl: bl writes x30 (base_of stops at the calls it does not cross)
    if (u & 0x1C000000) == 0x10000000: return d == r                                                  # data processing, immediate
    if (u & 0x0E000000) == 0x0A000000: return d == r                                                  # data processing, register
    if (u & 0x0A000000) == 0x08000000:                                                                # loads and stores
        if (u & 0x3F000000) == 0x08000000: return r in (d, t2, (u >> 16) & 31)                        # exclusives: the loaded registers, a store's status
        if (u & 0x3A000000) == 0x28000000:                                                            # pairs: loads write both, pre- and post-index the base
            return bool((u >> 22) & 1 and not (u >> 26) & 1 and r in (d, t2)) or ((u >> 23) & 3 in (1, 3) and r == n)
        if (u & 0x3B000000) == 0x18000000: return d == r                                              # load literal
        if (u & 0x3B000000) == 0x38000000:                                                            # single register
            if (u >> 21) & 1 and (u >> 10) & 3 == 0: return d == r                                    # atomics (ldadd, swp, ...)
            if not (u >> 21) & 1 and (u >> 10) & 1 and r == n: return True                            # pre- and post-index
            return ((u >> 22) & 3) != 0 and d == r and not (u >> 26) & 1                              # a load into a general register
        if (u & 0x3B000000) == 0x39000000: return ((u >> 22) & 3) != 0 and d == r and not (u >> 26) & 1   # unsigned offset
        return False
    if (u & 0x0E000000) == 0x0E000000: return (u & 0x5F20FC00) == 0x1E200000 and d == r               # FP / SIMD: only the moves and conversions to a general register
    if (u & 0xFFF00000) == 0xD5300000: return d == r                                                  # mrs
    return False

def branch_target(u, s):
    """The target of the direct branch u at s (b, bl, b.cond, cbz / cbnz, tbz / tbnz), or None"""
    def sx(v, bits): return v - (1 << bits) if v >> (bits - 1) else v
    if (u & 0x7C000000) == 0x14000000: return s + 4 * sx(u & 0x3FFFFFF, 26)
    if (u & 0xFF000010) == 0x54000000 or (u & 0x7E000000) == 0x34000000: return s + 4 * sx((u >> 5) & 0x7FFFF, 19)
    if (u & 0x7E000000) == 0x36000000: return s + 4 * sx((u >> 5) & 0x3FFF, 14)
    return None

def base_of(word, text_end, r, t):
    """The address in xr at byte offset t when the code before t made it by adrp xr (+ add xr, xr) with no other write to xr since, and every path to t passes there: UE 4.18's inlined
    static constructors take a page base once and address many variables from it, with if / else blocks between (a forward b over the else block). The search back crosses a forward b
    that lands at or before t, and stops (None) at a ret, a br, any other b, a call that may overwrite xr (x0-x18), any other write to xr or 4,096 instructions. Then no direct branch
    from outside [adrp, t) within 1 MB (a conditional branch's reach) may land in (adrp, t], or there is a path to t that skips the adrp"""
    text_end &= ~3
    lo = None
    for s in range(t - 4, max(-4, t - 4 * 4096), -4):
        u = word(s)
        if u in RETS or _is_br(u): return None                                                            # ret/retaa/retab, br/braa/brab
        if (u & 0xFC000000) == 0x14000000:                                                           # b, but not over an else block
            target = branch_target(u, s)
            if target is None or not s < target <= t: return None
        if r < 19 and _is_call(u): return None                                                       # bl, blr, blraa/blrab: x0-x18 may change
        if not writes(u, r): continue
        if is_adrp(u) and u & 31 == r: break
        if lo is None and (a := add_imm(u)) and a[0] == a[1] == r: lo = a[2]; continue
        return None
    else: return None
    for b in range(max(0, s - 0x100000), min(text_end, t + 0x100000), 4):
        if not s <= b < t and (x := branch_target(word(b), b)) is not None and s < x <= t: return None
    return adrp_page(u, s) + (lo or 0)

def _is_cvar_ctor(word, text_end, fn):
    """True when fn is an out-of-line TAutoConsoleVariable<T> constructor (UE 5.5/5.6: this=x0, flags=w1, name=x2, &default=x3, help=x4): it saves x0 into a callee-saved
    register xR, makes two blr calls (RegisterConsoleVariable and AsVariable*), then stores x0, the value pointer, into [xR, #0x10]"""
    if fn is None or not (0 <= fn <= text_end - 4 and fn % 4 == 0): return False
    saved, blrs = set(), 0
    for p in range(fn, min(text_end, fn + 0x100), 4):
        u = word(p)
        if u in RETS: break
        if (u & 0xFFE0FFE0) == 0xAA0003E0:   # mov xD, xS
            d, s = u & 31, (u >> 16) & 31
            if s == 0 and 19 <= d <= 28 and blrs == 0: saved.add(d)
        elif (u & 0xFFFFFC1F) == 0xD63F0000 or (u & 0xFE1FF800) == 0xD63F0800:   # blr, blraa/blrab
            blrs += 1
        elif blrs >= 2 and (u & 0xFFFFFC1F) == 0xF9000800 and ((u >> 5) & 31) in saved:   # str x0, [xR, #0x10]
            return True
    return False

def registered_at(word, text_end, j):
    """The object registered under the name whose reference ends at byte offset j (add x1 or x2, the name, of the registration's call), or None. The first call after it, with the name
    still in its register, decides: a bl with x0 an address made by adrp + add is the variable's constructor (UE 4.18: TAutoConsoleVariable's, which registers it, the name in x1; UE
    5.5/5.6: an out-of-line constructor with the flags in w1 and the name in x2, checked by _is_cvar_ctor, x0 possibly an offset from a callee-saved base made before an earlier call),
    and x0 is the object; a blr with the name in x1 is
    IConsoleManager's register call (UE 4.2x and 5), and the object is the address made by adrp + add that the value pointer it returns is then stored into, str x0, [xN, #0x10] (UE 5
    calls a base constructor between the two). UE 4.18 also inlines that constructor into a long static initializer, addressing every object from one page base made far before the
    name (OCTOPATH TRAVELER: str xV, [x22, #k] the vtable, then, after the call that returns the value pointer, str x0, [x22, #k + 0x10]); the object is then base_of(x22) + k.
    Anything else (a lookup by name, a log line) is no registration. Registers are followed from the last call or branch before the name (UE 4.18 loads the object first); those a call
    or a load overwrites are forgotten, and an adrp x1 after the registration (the next variable's name) ends the search"""
    text_end &= ~3
    if not 0 <= j <= text_end - 4 or j % 4: return None
    if not (name_add := add_imm(word(j))) or name_add[0] not in (1, 2): return None
    name_reg = name_add[0]
    val, name, registered = {}, False, False   # val: register → address made by adrp + add (or copied by mov); name: name_reg holds the name
    stored, after = set(), 0                   # stored: (xN, offset) of the 64-bit stores since the registration; after: the calls since it
    for t in range(max(0, j - 64), min(text_end, j + 192), 4):
        u = word(t)
        call = _is_call(u)                                                                           # bl, blr, blraa/blrab
        if t < j and (call or (u & 0xFC000000) == 0x14000000 or u in RETS): val.clear(); continue    # before the name: another sequence
        if call:
            if not registered:
                if not name: return None
                if u >> 26 == 0x25:                                                                    # the variable's constructor
                    if name_reg == 2 and not _is_cvar_ctor(word, text_end, branch_target(u, t)): return None
                    return val.get(0)
                if name_reg != 1: return None
                registered = True
            else: after += 1
            for r in range(19): val.pop(r, None)                                                       # what the call may overwrite
            stored = {(n, k) for n, k in stored if n >= 19}
            name = False; continue
        if (u & 0xFC000000) == 0x14000000 or u in RETS: break                                          # b, ret/retaa/retab: the constructor ended
        if registered and (u & 0xFFC00000) == 0xF9000000:                                              # str xT, [xN, #k]
            n, k = (u >> 5) & 31, ((u >> 10) & 0xFFF) * 8
            if u & 31 == 0 and k == 0x10 and n in val: return val[n]                                   # str x0, [xN, #0x10]
            if u & 31 == 0 and after and n not in val and (n, k - 0x10) in stored:                     # the inlined constructor
                return None if (b := base_of(word, text_end, n, t)) is None else b + k - 0x10
            stored.add((n, k)); continue
        a, d, v = add_imm(u), u & 31, None   # d: the register the instruction writes, v: the address it then holds (None: unknown)
        if is_adrp(u):
            if registered and d == 1: break                                                            # the next variable's name
            v = adrp_page(u, t)
        elif a:
            if a[1] in val: v = val[a[1]] + a[2]
            elif not registered and a[0] == 0 and 19 <= a[1] <= 28 and (b := base_of(word, text_end, a[1], t)) is not None: v = b + a[2]   # x0 from a callee-saved base (UE 5.5/5.6)
        elif (u & 0xFFE0FFE0) == 0xAA0003E0: v = val.get((u >> 16) & 31)                               # mov xD, xS
        elif (u & 0x0A000000) == 0x08000000:                                                          # loads and stores
            if not (u >> 22) & 1: continue                                                             # a store writes no register
            if (u & 0x3A000000) == 0x28000000: val.pop((u >> 10) & 31, None)                          # ldp: its second register too
        elif (u & 0x1C000000) == 0x14000000: continue                                                 # branches, system instructions
        if d == name_reg: name = t == j
        if v is None: val.pop(d, None)
        else: val[d] = v
    return None

def find(img, text_end, ro_off, data_off, name):
    """(main's offset of the TAutoConsoleVariable registered under name, reason), or (None, why not); why starts '[RED] ' when the name is registered at more than one object"""
    text_end = max(0, min(text_end, len(img))) & ~3
    data_off = max(0, min(data_off, len(img)))
    ro_off = max(0, min(ro_off, data_off))
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    objs = set()
    for z in (1, 2, 4):   # TCHAR: UTF-8 (8-bit TCHAR builds such as Hogwarts Legacy's UE 4.27), UTF-16 (UE 4.2x and 5), UTF-32 (older Switch builds)
        pat = name.encode({1: 'utf-8', 2: 'utf-16-le', 4: 'utf-32-le'}[z]) + b'\0' * z
        s = img.find(pat, ro_off, data_off)
        while s >= 0:
            if s % z == 0:
                # its references: add xD, xN, #lo (after an adrp xN of its page, at most 5 words before)
                lo = s & 0xFFF
                b1 = b''.join(re.escape(bytes([(lo & 0x3F) << 2 | r])) for r in range(4))   # imm bits 0-5 and the top two bits of Xn
                pat_add = re.compile(rb'(?=[' + b1 + rb']' + re.escape(bytes([lo >> 6])) + rb'\x91)')   # a lookahead: an unaligned match must not hide an aligned one
                for m in pat_add.finditer(img, 1, text_end):
                    j = m.start() - 1
                    if j % 4 or j + 4 > text_end: continue
                    a = add_imm(word(j))
                    if not a or a[2] != lo: continue
                    if not any(is_adrp(word(i)) and word(i) & 31 == a[1] and adrp_page(word(i), i) == s & ~0xFFF for i in range(max(0, j - 20), j, 4)): continue
                    o = registered_at(word, text_end, j)
                    if o is not None: objs.add(o)
            s = img.find(pat, s + z, data_off)
    if not objs: return None, f'{name}: not registered'
    if len(objs) > 1: return None, f'[RED] {name}: registered at {len(objs)} objects (' + ', '.join(f'{o:#x}' for o in sorted(objs)) + ')'
    o = objs.pop()
    return o, f'{name} at {o:#x}'

def find_ref(img, text_end, ro_off, data_off, name):
    """(main's offset of the int registered by reference under name, reason), or (None, why not): an add x1 of the name after an adrp x1 of its page, then within 8 words an adrp x2
    and add x2, x2 (the int's address), the one int every such registration names"""
    text_end = max(0, min(text_end, len(img))) & ~3
    data_off = max(0, min(data_off, len(img)))
    ro_off = max(0, min(ro_off, data_off))
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    ints = set()
    for z in (2, 4):
        pat = name.encode('utf-16-le' if z == 2 else 'utf-32-le') + b'\0' * z
        s = img.find(pat, ro_off, data_off)
        while s >= 0:
            if s % z == 0:
                add = struct.pack('<I', 0x91000021 | (s & 0xFFF) << 10); j = -1
                while (j := img.find(add, j + 1, text_end)) >= 0:
                    if j % 4 or j < 4 or not is_adrp(word(j - 4)) or word(j - 4) & 31 != 1 or adrp_page(word(j - 4), j - 4) != s & ~0xFFF: continue
                    for k in range(j + 4, min(j + 36, text_end - 4), 4):
                        w, x = word(k), word(k + 4)
                        if is_adrp(w) and w & 31 == 2 and x & 0xFFC003FF == 0x91000042: ints.add(adrp_page(w, k) + ((x >> 10) & 0xFFF)); break
            s = img.find(pat, s + z, data_off)
    if not ints: return None, f'{name}: not registered by reference'
    if len(ints) > 1: return None, f'[RED] {name}: registered by reference to {len(ints)} ints (' + ', '.join(f'{o:#x}' for o in sorted(ints)) + ')'
    o = ints.pop()
    return o, f'{name} (a reference) at {o:#x}'

def find_all(img, text_end, ro_off, data_off):
    """{name: offset} of the NAMES registered once ('&' + name for REFS: the int's offset), and the reasons of those not found (a [RED] one first)"""
    found, why = {}, []
    for n in NAMES:
        o, r = find(img, text_end, ro_off, data_off, n)
        if o is not None: found[n] = o
        else: why.append(r)
    for n in REFS:
        o, r = find_ref(img, text_end, ro_off, data_off, n)
        if o is not None: found['&' + n] = o
        else: why.append(r)
    return found, sorted(why, key=lambda r: not r.startswith('[RED] '))

if __name__ == '__main__':
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import nso
    for path in sys.argv[1:]:
        try: m = nso.read(path)
        except nso.Error as e: print(f'{path}\t-\t{e}'); continue
        found, why = find_all(bytes(m.image), m.text_end, m.segments[1][0], m.segments[2][0])
        print(f'{path}\t{m.build_id[:16].hex()}\t' + ', '.join(f'{n} {o:#x}' for n, o in found.items()) + (' | ' + '; '.join(why) if why else ''))
