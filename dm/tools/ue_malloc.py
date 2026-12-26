#!/usr/bin/env python3
"""Unreal Engine 4 / 5's FMallocBinned3 in any module, found by what the engine itself holds, without a build ID: patch_nso.py cuts the calls of its constructor and puts observation
gate OBS_UE_MALLOC on each, and the host gives the object its own allocator's vtable there (dm/host/hle_uemalloc.c). The constructor reserves 37 GB of address space for its
pools (74 of 512 MB), which an iPhone cannot give.

The chain, each link unique or nothing is cut:
- the allocator's name, the UTF-8 or UTF-16 string "Binned3" (TEXT("Binned3"); it starts a string), in ro, one across both encodings (Hogwarts Legacy's is UTF-8, upstream fb7c1a308);
- its getter, GetDescriptiveName: adrp x0 + add x0 of the string, then ret;
- the one data word holding the getter (the module's relative relocations applied), a slot of the vtable: the slots run back to a zero offset to top and either no RTTI or
  the typeinfo for FMallocBinned3. The getter's slot number names the slot layout: 19 for Unreal Engine 4.26 and 4.27, 22 for UE 5, 26 for UE 5.5 / 5.6 (hle_uemalloc.c);
  any other stops the chain with a [RED] line;
- the constructor: the one function other than the vtable's two destructors that stores the vtable's address (adrp + add, then str to [xN]);
- its call sites, each a bl (no b to it): x0 there is the object, already made (GCreateMalloc mallocs it, or a bss object in nninitStartup). DRAGON BALL Sparking! ZERO (UE 5.1) has two,
  one lazy construction inlined twice (in nninitStartup and in a getter): if the global is null, malloc 0x1c38 bytes, construct, store; a b to it (a tail call) stops the chain, as a nop there
  would fall through into the next function.
- if the constructor publishes the object and the address of its global before returning (UE 5.7.3), the observation thunk replays both stores after the host installs its vtable.
Checked on the five Unreal 4 / 5 mains on the game drive (OCTOPATH TRAVELER 0 and II, DRAGON QUEST VII Reimagined, Pikmin 4, FINAL FANTASY RESONANCE), which gave the call sites of their
registered cuts. Unreal Engine 3 (Batman: Arkham Knight) inlines the constructor; its cut stays its build's (its patches.py).
Usage on its own: ue_malloc.py <module>... (what the chain finds in each)"""
import re, struct, sys, os

LAYOUTS = {17: 'Unreal Engine 4.18 / 4.24', 19: 'Unreal Engine 4.26 / 4.27', 22: 'Unreal Engine 5', 23: 'Unreal Engine 4.27 with async trim', 26: 'Unreal Engine 5.5 / 5.6'}   # the getter's slot → the slot layouts of hle_uemalloc.c
LAYOUT_SLOTS = {17: (3, 5), 19: (3, 7), 22: (6, 10), 23: (3, 7), 26: (6, 10)}   # getter slot → (Malloc slot, Free slot) in hle_uemalloc.c's k_lay
TYPE_NAME = b'14FMallocBinned3\0'
RET, NOP = 0xD65F03C0, 0xD503201F
RETS = (RET, 0xD65F0BFF, 0xD65F0FFF)   # ret, retaa, retab (pointer authentication)

def relocated(img):
    """{offset: value} of the image's relative relocations (RELA R_AARCH64_RELATIVE and RELR, whose addend is in place); a word not in it holds its value in place"""
    if len(img) < 8: return {}
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from loader_census import got_values
    try: return got_values(img)
    except (struct.error, IndexError, ValueError): return {}

def adrp_page(w, pc):
    imm = ((((w >> 5) & 0x7FFFF) << 2) | ((w >> 29) & 3)) << 12
    if imm & (1 << 32): imm -= 1 << 33
    return (pc & ~0xFFF) + imm
def is_adrp(w, rd=None): return (w & 0x9F000000) == 0x90000000 and (rd is None or w & 31 == rd)

def publication(word, ctor, text_end, data_off, data_end, rel):
    """Match the constructor's final stores: global = this; **got_slot = &global."""
    if not 0 <= ctor <= text_end - 4 or ctor % 4: return None
    from loader_census import addimm, adrp, ldr64
    end = next((p for p in range(ctor, min(text_end, ctor + 0x1000), 4) if word(p) in RETS), None)
    if end is None: return None
    # The object is copied from x0 to a callee-saved register in the prologue.
    saved = {w & 31 for p in range(ctor, min(end, ctor + 64), 4) if (w := word(p)) & 0xffffffe0 == 0xaa0003e0 and 19 <= w & 31 <= 28}
    matches = []
    for p in range(max(ctor, end - 0x80), end - 24, 4):
        first, got, again = (adrp(word(p + d), p + d) for d in (0, 4, 12))
        if first is None or got is None or first != again or first[0] == got[0] or 31 in (first[0], got[0]): continue
        store, add, load = word(p + 8), addimm(word(p + 16)), ldr64(word(p + 20))
        base, page = first
        if store & 0xffc003e0 != 0xf9000000 | base << 5 or store & 31 not in saved: continue
        offset = ((store >> 10) & 0xfff) * 8
        if add != (base, base, offset) or load is None or load[:2] != (got[0], got[0]): continue
        if word(p + 24) != 0xf9000000 | got[0] << 5 | base: continue
        global_addr, got_slot = page + offset, got[1] + load[2]
        pointer_addr = rel.get(got_slot)
        if pointer_addr is None or pointer_addr == global_addr or pointer_addr % 8: continue
        if data_off <= global_addr <= data_end - 8 and data_off <= pointer_addr <= data_end - 8:
            matches.append((global_addr, got_slot))
    return matches[0] if len(matches) == 1 else None

def find(img, text_end, ro_off, data_off, data_end=None):
    """(call sites, vtable, the getter's slot, optional publication, reason) when the chain holds; with why starting '[RED] ' when the allocator is there but cannot
    be replaced (its pools would take the address space)"""
    n = len(img)
    text_end = max(0, min(text_end, n)) & ~3
    data_off = max(0, min(data_off, n))
    ro_off = max(0, min(ro_off, data_off))
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    names = []
    for encoding, width in (('utf-8', 1), ('utf-16-le', 2)):   # each starting a string: at ro's start or after a terminator of its width
        name = 'Binned3\0'.encode(encoding)
        s = img.find(name, ro_off, data_off)
        while s >= 0:
            if s % width == 0 and (s == ro_off or img[s - width:s] == b'\0' * width): names.append(s)
            s = img.find(name, s + 1, data_off)
    if not names: return None, None, None, None, 'no FMallocBinned3 name'
    if len(names) > 1: return None, None, None, None, f'[RED] {len(names)} FMallocBinned3 names: ' + ', '.join(f'{x:#x}' for x in sorted(names))
    s = names[0]
    tail = struct.pack('<II', 0x91000000 | (s & 0xFFF) << 10, RET)   # add x0, x0, #lo; ret
    getters, a = [], -1
    while True:
        a = img.find(tail, a + 1, text_end)
        if a < 0: break
        if a % 4 == 0 and a >= 4 and is_adrp(word(a - 4), 0) and adrp_page(word(a - 4), a - 4) == s & ~0xFFF: getters.append(a - 4)
    if len(getters) != 1: return None, None, None, None, f'[RED] FMallocBinned3 name at {s:#x}: {len(getters)} getters'
    g = getters[0]
    rel = relocated(img)
    value = lambda a: rel.get(a, struct.unpack_from('<Q', img, a)[0] if 0 <= a <= len(img) - 8 else 0)
    slots = [o for o, v in rel.items() if v == g and data_off <= o <= len(img) - 8]
    a = data_off - 8
    while True:   # values in place (a module without relative relocations, or RELR)
        a = img.find(struct.pack('<Q', g), a + 8)
        if a < 0: break
        if a % 8 == 0 and a not in slots: slots.append(a)
    if len(slots) != 1: return None, None, None, None, f'[RED] FMallocBinned3 getter at {g:#x}: {len(slots)} vtable slots'
    is_code = lambda v: 0 < v < text_end and v % 4 == 0
    vt = slots[0]
    while vt - 8 >= data_off and is_code(value(vt - 8)): vt -= 8
    slot = (slots[0] - vt) // 8
    if vt - 16 < data_off or value(vt - 16) != 0:
        return None, None, None, None, f'[RED] FMallocBinned3 vtable at {vt:#x}: no zero offset-to-top word'
    typeinfo = value(vt - 8)
    if typeinfo:
        if typeinfo % 8 or not data_off <= typeinfo <= len(img) - 16:
            return None, None, None, None, f'[RED] FMallocBinned3 vtable at {vt:#x}: invalid RTTI pointer {typeinfo:#x}'
        # Itanium typeinfo stores its mangled name immediately after its own vptr.
        name = value(typeinfo + 8)
        if not ro_off <= name < data_off or img[name:name + len(TYPE_NAME)] != TYPE_NAME:
            return None, None, None, None, f'[RED] FMallocBinned3 vtable at {vt:#x}: RTTI does not name FMallocBinned3'
    if slot not in LAYOUTS: return None, None, None, None, f'[RED] FMallocBinned3 vtable at {vt:#x}: the name getter is slot {slot}, a slot layout the host does not know'
    dtors = {value(vt), value(vt + 8)}
    # Direct calls and jumps in the text: bl (top bits 100101) and b (000101), by target
    bl, b = {}, {}
    for m in re.finditer(rb'[\x94-\x97\x14-\x17]', img[:text_end]):
        a = m.start() - 3
        if a % 4: continue
        w = word(a); t = a + (((w & 0x3FFFFFF) ^ 0x2000000) - 0x2000000) * 4
        (bl if w >> 26 == 0x25 else b).setdefault(t, []).append(a)
    # Stores of the vtable's address: add xD, xN, #lo (after an adrp xN of its page), then str xD, [xM]
    lo = vt & 0xFFF
    pat = re.compile(rb'(?=(?s:..)' + re.escape(bytes([lo >> 6])) + rb'\x91)')   # a lookahead: an unaligned match must not hide an aligned one
    ctors = set()
    for m in pat.finditer(img[:text_end]):
        a = m.start()
        if a % 4: continue
        w = word(a)
        if (w >> 10) & 0xFFF != lo: continue
        n, d = (w >> 5) & 31, w & 31
        if not any(is_adrp(word(p), n) and adrp_page(word(p), p) == vt & ~0xFFF for p in range(max(0, a - 32), a, 4)): continue
        # str xD, [xM] within 128 bytes, not past a ret / retaa / retab (Stellar Blade, UE 4.26: LLVM puts 11 instructions, +48 bytes, between the add and the store)
        stored = False
        for q in range(a + 4, min(text_end, a + 128), 4):
            wq = word(q)
            if (wq & 0xFFFFFC1F) == 0xF9000000 | d: stored = True; break
            if wq in RETS: break
        if not stored: continue
        start = max((t for t in list(bl) + list(b) + list(dtors) if t <= a), default=None)
        if start is None or any(word(q) in RETS for q in range(start, a, 4)): return None, None, None, None, f'[RED] FMallocBinned3 vtable at {vt:#x}: no function start for its store at {a:#x}'
        if start not in dtors: ctors.add(start)
    if len(ctors) != 1: return None, None, None, None, f'[RED] FMallocBinned3 vtable at {vt:#x}: {len(ctors)} constructors (' + ', '.join(f'{x:#x}' for x in sorted(ctors)) + ')'
    c = ctors.pop()
    calls = sorted(bl.get(c, []))
    if not calls or b.get(c): return None, None, None, None, f'[RED] FMallocBinned3 constructor at {c:#x}: {len(calls)} calls and {len(b.get(c, []))} jumps, not calls alone'
    publish = publication(word, c, text_end, data_off, len(img) if data_end is None else data_end, rel)
    detail = f', publishes the allocator at {publish[0]:#x} and its address through GOT slot {publish[1]:#x}' if publish else ''
    return tuple(calls), vt, slot, publish, f'FMallocBinned3 ({LAYOUTS[slot]}): its constructor at {c:#x}, called at {", ".join(f"{x:#x}" for x in calls)}; its vtable {vt:#x}, the name getter slot {slot}{detail}'

def _adr_target(w, pc):
    if (w & 0x9F000000) != 0x10000000: return None
    imm = (((w >> 5) & 0x7FFFF) << 2) | ((w >> 29) & 3)
    if imm & (1 << 20): imm -= 1 << 21
    return w & 31, pc + imm

def _pc_addr(word, start, end, reg):
    """Last PC-relative address formed in `reg` by adr or adrp+add within [start, end)."""
    page = None
    val = None
    for p in range(start, end, 4):
        w = word(p)
        adr = _adr_target(w, p)
        if adr is not None and adr[0] == reg:
            val = adr[1]; page = None; continue
        if is_adrp(w, reg):
            page = adrp_page(w, p); val = None; continue
        if page is not None and (w & 0xFFC003FF) == (0x91000000 | (reg << 5) | reg):
            val = page + ((w >> 10) & 0xFFF); page = None; continue
    return val

def direct_tls_calls(img, text_end, calls, slot):
    """Devirtualized tail calls in nn::os::SetMemoryAllocatorForThreadLocal's allocate/free callbacks (UE 5.5+ / LTO):
    right after the static FMallocBinned3 constructor call, nninitStartup passes (cb_alloc, cb_free) in (x0, x1) to a branch/call;
    when those callbacks load the same static FMallocBinned3 object into x0 and tail-branch directly to MallocExternal/FreeExternal
    instead of dispatching through [x0]'s vtable, cutting the constructor leaves those direct calls reading an uninitialized struct.
    → [(branch_site, vtable_slot_index, label), ...] to rewrite into virtual calls through [x0]'s vtable."""
    if not calls or slot not in LAYOUT_SLOTS: return ()
    text_end = max(0, min(text_end, len(img))) & ~3
    word = lambda a: struct.unpack_from('<I', img, a)[0]
    malloc_slot, free_slot = LAYOUT_SLOTS[slot]
    out, seen = [], set()
    for c in calls:
        obj = _pc_addr(word, max(0, c - 24), c, 0)
        if obj is None: continue
        cb0 = cb1 = None
        pages = {}
        for p in range(c + 4, min(text_end, c + 0x80), 4):
            w = word(p)
            if w in RETS or w == 0: break
            adr = _adr_target(w, p)
            if adr is not None and adr[0] in (0, 1):
                if adr[0] == 0: cb0 = adr[1]
                else: cb1 = adr[1]
                pages.pop(adr[0], None); continue
            if is_adrp(w) and (w & 31) in (0, 1):
                pages[w & 31] = adrp_page(w, p); continue
            if (w & 0xFFC00000) == 0x91000000:
                rd, rn = w & 31, (w >> 5) & 31
                if rd == rn and rd in pages:
                    a = pages.pop(rd) + ((w >> 10) & 0xFFF)
                    if rd == 0: cb0 = a
                    else: cb1 = a
                    continue
            if (w >> 26) in (0x05, 0x25) and cb0 is not None and cb1 is not None:
                if 0 < cb0 < text_end and cb0 % 4 == 0 and 0 < cb1 < text_end and cb1 % 4 == 0 and cb0 != cb1:
                    for cb, sidx, label in ((cb0, malloc_slot, 'Malloc'), (cb1, free_slot, 'Free')):
                        for q in range(cb, min(text_end, cb + 0x80), 4):
                            wq = word(q)
                            if wq in RETS or wq == 0 or (wq & 0xFFFFFC1F) == 0xD61F0000: break
                            if (wq >> 26) == 0x05:
                                imm = (((wq & 0x3FFFFFF) ^ 0x2000000) - 0x2000000) * 4
                                tgt = q + imm
                                if 0 < tgt < text_end and _pc_addr(word, max(cb, q - 24), q, 0) == obj and q not in seen:
                                    seen.add(q); out.append((q, sidx, label))
                                break
                break
    return tuple(out)

if __name__ == '__main__':
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import nso
    for path in sys.argv[1:]:
        try: m = nso.read(path)
        except nso.Error as e: print(f'{path}\t-\t{e}'); continue
        call, vt, slot, publish, why = find(bytes(m.image), m.text_end, m.segments[1][0], m.segments[2][0], len(m.image) + m.bss)
        print(f'{path}\t{m.build_id[:16].hex()}\t{why}')
