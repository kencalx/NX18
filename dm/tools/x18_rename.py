#!/usr/bin/env python3
"""x18 rename: a hot function's x18 uses re-encoded to a register the function never touches, instead of a patch block per use (patch_nso.py "x18 rename",
docs/reference/rewriter.md). The Apple kernel may change x18 at any instruction, so the guest's x18 lives in the thread slot K18 and every x18 instruction becomes
a branch to a block that loads and stores the slot. In a loop that costs a store and a load per use on the critical path: Ocarina of Time's zstd sequence decoder
(main+0xf02e0) spends about half its time in those blocks.

For a function a profile lists (patches.py X18_RENAME, by build ID), plan() proves it can run as a copy in the patch area with x18 renamed to R, a register among
x19..x28 (or x29 when the function never names it and its unwind entry does not either) that it never reads or writes, and build() assembles:
  entry stub: reads the switch word (DM_X18_RENAME, state +STATE_WORD); 0 runs the function's original code, its first instruction relocated, its x18 sites in their
              blocks as before. Otherwise saves R and x30, loads R from the slot, calls the copy and restores R and x30 (R is callee-saved: its caller's value comes back)
  copy:       the function's words at the same relative places (1:1), x18 operands re-encoded to R; internal branches and the adr of an indirect branch that stays in
              it (its target set by that adr alone) are unchanged. Every call becomes a branch to a thunk that stores R to the slot (when R may differ from it), calls, loads R from the slot
              (a callee may change the guest's x18) and branches back; every exit (ret, a tail call, a conditional tail call, an indirect branch whose target the
              function does not provably set with an adr of its own) stores R to the slot first
So the guest's x18, as the rest of NX 18 sees it (the slot), is exact at every call and every exit, and the code between them keeps it in R.

What plan() refuses, with the reason (the function then keeps its x18 blocks): a word that does not decode; SVC, system register or system instructions, exclusive
accesses; no free register; a branch, adr or adrp + add from elsewhere in the text, or a relocation, that points inside it (anything but its start); a branch back to
its start or a call inside it; a stack access at or above its entry sp (stack arguments: the stub's frame sits between it and its caller), a stack pointer set from
a register, or frames that disagree where paths meet; a read of its return address (x30 as its caller left it, or a call's) other than to store it, sign it or
return; an access or address through a register holding a stack address (the frame pointer) at or above the entry sp, or through one whose place differs between paths; an
x18 operand the re-encoding cannot place exactly (checked by disassembly), or an instruction that writes registers it does not name (ld64b, memory copy / set, casp); an
unwind entry with an LSDA, or calls in a module that has a personality routine (an exception would unwind through the copy, which has no unwind entry); a literal load
inside it; an adr of a label inside it other than one an indirect branch staying in the copy takes as it is (a jump table's adr of its base, add, br would go on at
copy words its flow never reached, copied as they are), or with any indirect branch out of it; with x29 as R, an indirect call or branch, or a call or tail call whose code may read through x29 (a frame walk would follow the guest's x18).

Pure functions of an image's bytes: patch_nso.py and x18_rename_find.py import it, the tests feed it synthetic words."""
import re
import struct
from itertools import combinations

from capstone import Cs, CS_ARCH_ARM64, CS_MODE_ARM

from nso_asm import ADRP, B, BL, LDRX

ENV = 'DM_X18_RENAME'
STATE_WORD = 0xff0   # the switch's u32 in the frame step state page or the switch page (patch_nso.py fs_env): the rewriter's own word, not a build's


class Refuse(Exception):
    """plan() or build() cannot prove the copy; the message is the reason the rewrite log gives"""


def disassembler():
    md = Cs(CS_ARCH_ARM64, CS_MODE_ARM); md.detail = True
    return md


# ---- Registers ----
ALIAS = {'fp': 29, 'lr': 30, 'x29': 29, 'x30': 30, 'w29': 29, 'w30': 30}


def gpr(name):
    """The general-purpose register a capstone register name means (x0..x30 / w0..w30, fp, lr), else None (sp, xzr, vector and system registers)"""
    if name in ALIAS: return ALIAS[name]
    m = re.fullmatch(r'[xw](\d+)', name or '')
    return int(m.group(1)) if m and int(m.group(1)) < 31 else None


def used(ins):
    """Every general-purpose register the instruction names or capstone says it accesses"""
    s = {int(n) for n in re.findall(r'\b[xw](\d+)\b', ins.op_str) if int(n) < 31}
    s |= {ALIAS[n] for n in re.findall(r'\b(fp|lr)\b', ins.op_str)}
    r, w = ins.regs_access()
    s |= {g for g in (gpr(ins.reg_name(x)) for x in list(r) + list(w)) if g is not None}
    return s


def reads(ins):
    r, _ = ins.regs_access()
    return {g for g in (gpr(ins.reg_name(x)) for x in r) if g is not None}


READ_FIRST = {'cmp', 'cmn', 'tst', 'ccmp', 'ccmn', 'cbz', 'cbnz', 'tbz', 'tbnz', 'br', 'blr', 'braa', 'brab', 'braaz', 'brabz', 'blraa', 'blrab', 'blraaz', 'blrabz',
              'ret', 'retaa', 'retab', 'prfm', 'prfum', 'msr', 'b', 'bl', 'brk', 'hint'}   # and every store (st…) and b.cond


LSE_RMW = re.compile(r'(?:ld(?:add|clr|eor|set|smax|smin|umax|umin)|swp)(?:a|al|l)?[bh]?$')


def first_reg(ins):
    m = re.match(r'([xw])(\d+)\b', ins.op_str)
    return int(m.group(2)) if m and int(m.group(2)) < 31 else (ALIAS.get(ins.op_str.split(',')[0].strip()) if ins.op_str else None)


def writes(ins):
    """The general-purpose registers the instruction may write: capstone's list, the first operand of anything but a store, compare or branch (capstone can miss a write:
    the adds w18 instance of patch_nso.py site_plain), a writeback base, and every register a call may change (x0..x18, x30)"""
    _, w = ins.regs_access()
    s = {g for g in (gpr(ins.reg_name(x)) for x in w) if g is not None}
    m = ins.mnemonic
    if not (m in READ_FIRST or m.startswith(('st', 'b.'))) or m.startswith(('stxr', 'stlxr', 'stxp', 'stlxp')):
        f = first_reg(ins)
        if f is not None: s.add(f)
    if LSE_RMW.match(m):   # ldadd / ldclr / ... / swp Rs, Rt, [Rn]: Rt gets the old value (capstone's lists miss it)
        rs = re.findall(r'\b([xw]\d+|fp|lr|[xw]zr)\b', ins.op_str)
        if len(rs) >= 2 and (g := gpr(rs[1])) is not None: s.add(g)
    wb = re.search(r'\[([xw]\d+|fp|lr)(?:, #-?(?:0x)?[0-9a-f]+)?\]!|\[([xw]\d+|fp|lr)\], ', ins.op_str)
    if wb and (g := gpr(wb.group(1) or wb.group(2))) is not None: s.add(g)
    if m in ('bl', 'blr', 'blraa', 'blrab', 'blraaz', 'blrabz'): s |= set(range(19)) | {30}
    return s


# ---- Encodings ----
def STR_REG(t, n, m): return 0xF8206800 | (m << 16) | (n << 5) | t   # str xt, [xn, xm]
def LDR_REG(t, n, m): return 0xF8606800 | (m << 16) | (n << 5) | t   # ldr xt, [xn, xm]
def STUR(t, n, off): return 0xF8000000 | ((off & 0x1FF) << 12) | (n << 5) | t
def LDUR(t, n, off): return 0xF8400000 | ((off & 0x1FF) << 12) | (n << 5) | t
def STP_PRE(t, t2, n, off): return 0xA9800000 | (((off // 8) & 0x7F) << 15) | (t2 << 10) | (n << 5) | t
def LDP_POST(t, t2, n, off): return 0xA8C00000 | (((off // 8) & 0x7F) << 15) | (t2 << 10) | (n << 5) | t
def MRS_TPIDRRO(t): return 0xD53BD060 | t
MRS_TPIDR_MASK = 0xFFFFFFE0
MRS_TPIDR_EL0 = 0xD53BD040     # mrs xt, tpidr_el0   (DDI 0487M.d D24.2.203: op0=3 op1=3 CRn=13 CRm=0 op2=2)
MRS_TPIDRRO_EL0 = 0xD53BD060   # mrs xt, tpidrro_el0 (DDI 0487M.d D24.2.207: op0=3 op1=3 CRn=13 CRm=0 op2=3)
RET = 0xD65F03C0
NOP = 0xD503201F


def tpidr_read(w):
    """('tpidr_r' or 'tpidrro_r', Rt) when w is mrs xRt, tpidr_el0 / tpidrro_el0, else (None, None)"""
    op = w & MRS_TPIDR_MASK
    if op == MRS_TPIDR_EL0: return 'tpidr_r', w & 31
    if op == MRS_TPIDRRO_EL0: return 'tpidrro_r', w & 31
    return None, None


def signed(v, bits): return v - (1 << bits) if v & (1 << (bits - 1)) else v


def branch_info(w, pc):
    """(kind, target) of a direct PC-relative word: 'b', 'bl', 'cond' (b.cond / cbz / cbnz: imm19), 'tb' (tbz / tbnz: imm14), 'adr', 'adrp', 'lit' (a literal load), else (None, None)"""
    if w & 0x7C000000 == 0x14000000: return ('bl' if w >> 31 else 'b'), pc + signed(w & 0x3FFFFFF, 26) * 4
    if w & 0xFF000010 == 0x54000000 or w & 0x7E000000 == 0x34000000: return 'cond', pc + signed((w >> 5) & 0x7FFFF, 19) * 4
    if w & 0x7E000000 == 0x36000000: return 'tb', pc + signed((w >> 5) & 0x3FFF, 14) * 4
    if w & 0x9F000000 == 0x10000000: return 'adr', pc + signed(((w >> 29) & 3) | ((w >> 5) & 0x7FFFF) << 2, 21)
    if w & 0x9F000000 == 0x90000000: return 'adrp', (pc & ~0xFFF) + (signed(((w >> 29) & 3) | ((w >> 5) & 0x7FFFF) << 2, 21) << 12)
    if w & 0x3B000000 == 0x18000000 or w & 0xFF000000 == 0xD8000000: return 'lit', pc + signed((w >> 5) & 0x7FFFF, 19) * 4   # ldr / ldrsw / ldr s,d,q literal, prfm literal
    return None, None


def retarget(w, pc, to):
    """w (a word branch_info knows) at pc made to reach to; Refuse when the field cannot hold the distance"""
    kind, _ = branch_info(w, pc)
    d = to - pc
    if kind in ('b', 'bl'):
        if d & 3 or not -(1 << 27) <= d < (1 << 27): raise Refuse(f'a branch from {pc:#x} cannot reach {to:#x}')
        return (w & 0xFC000000) | ((d >> 2) & 0x3FFFFFF)
    if kind in ('cond', 'lit'):
        if d & 3 or not -(1 << 20) <= d < (1 << 20): raise Refuse(f'a conditional branch or literal load from {pc:#x} cannot reach {to:#x}')
        return (w & 0xFF00001F) | (((d >> 2) & 0x7FFFF) << 5)
    if kind == 'tb':
        if d & 3 or not -(1 << 15) <= d < (1 << 15): raise Refuse(f'a tbz / tbnz from {pc:#x} cannot reach {to:#x}')
        return (w & 0xFFF8001F) | (((d >> 2) & 0x3FFF) << 5)
    if kind == 'adr':
        if not -(1 << 20) <= d < (1 << 20): raise Refuse(f'an adr from {pc:#x} cannot reach {to:#x}')
        return (w & 0x9F00001F) | ((d & 3) << 29) | (((d >> 2) & 0x7FFFF) << 5)
    if kind == 'adrp': return ADRP(w & 31, pc, to)
    raise Refuse(f'{w:08x} is not PC-relative')


def relocate(w, frm, to):
    """The word w of address frm, to run at address to with the same meaning; Refuse when it cannot"""
    kind, t = branch_info(w, frm)
    return w if kind is None else retarget(w, to, t)


# ---- The x18 re-encoding ----
FIELDS = (0, 5, 10, 16)   # Rd / Rt, Rn, Rt2 / Ra, Rm / Rs: every place an AArch64 encoding names a general-purpose register


def rename(ins, R, md):
    """The word of ins with every x18 / w18 operand naming R instead: only register fields that hold 18 change, and the result must disassemble to the same instruction
    with x18 / w18 replaced by xR / wR in the text and in capstone's register lists, and nothing else. Refuse otherwise"""
    w = struct.unpack('<I', ins.bytes)[0]
    want = re.sub(r'\b([xw])18\b', lambda m: f'{m.group(1)}{R}', ins.op_str)
    def canon(name, frm=None, to=None):   # ('x' / 'w', number) for a general-purpose register (capstone calls x29 fp and x30 lr), else the name
        g = gpr(name)
        if g is None: return (name, -1)
        g = to if g == frm else g
        return ('w' if name.startswith('w') else 'x', g)
    r0, w0 = ins.regs_access()
    want_r, want_w = (sorted(canon(ins.reg_name(x), 18, R) for x in names) for names in (r0, w0))
    pos = [p for p in FIELDS if (w >> p) & 31 == 18]
    for k in range(len(pos), 0, -1):
        for c in combinations(pos, k):
            nw = w
            for p in c: nw = (nw & ~(31 << p)) | (R << p)
            got = list(md.disasm(struct.pack('<I', nw), ins.address))
            if len(got) != 1: continue
            g = got[0]
            if g.mnemonic != ins.mnemonic or g.op_str != want or re.search(r'\b[xw]18\b', g.op_str): continue
            r1, w1 = g.regs_access()
            if sorted(canon(g.reg_name(x)) for x in r1) != want_r or sorted(canon(g.reg_name(x)) for x in w1) != want_w: continue
            return nw
    raise Refuse(f'x18 at {ins.address:#x} ({ins.mnemonic} {ins.op_str}) cannot be re-encoded to x{R}')


# ---- Unwind entries ----
def _uleb(b, o):
    r = sh = 0
    while True:
        if not 0 <= o < len(b) or sh > 63: raise ValueError('truncated or oversized ULEB128')
        c = b[o]; o += 1; r |= (c & 0x7F) << sh; sh += 7
        if not c & 0x80: return r, o


def _sleb(b, o):
    r = sh = 0
    while True:
        if not 0 <= o < len(b) or sh > 63: raise ValueError('truncated or oversized SLEB128')
        c = b[o]; o += 1; r |= (c & 0x7F) << sh; sh += 7
        if not c & 0x80: return (r - (1 << sh) if c & 0x40 else r), o


def _ptr(img, o, enc):
    fmt = enc & 0xF
    if enc == 0xFF: return 0, o
    size = {0x0: 8, 0x2: 2, 0x3: 4, 0x4: 8, 0xA: 2, 0xB: 4, 0xC: 8}.get(fmt)
    if size is None: raise ValueError(f'pointer encoding {enc:#x}')
    if not 0 <= o <= len(img) - size: raise ValueError(f'pointer at {o:#x} out of bounds')
    v = int.from_bytes(img[o:o + size], 'little', signed=fmt in (0xA, 0xB, 0xC))
    if enc & 0x70 == 0x10 and v: v += o
    return v, o + size


def _cfi_regs(b, o, end):
    """The registers the call frame instructions in b[o:end] name"""
    regs = set()
    if o < 0 or end > len(b): regs.add('unknown'); return regs
    try:
        while o < end:
            op = b[o]; o += 1; hi, lo = op & 0xC0, op & 0x3F
            if hi == 0x40: continue                                     # advance_loc
            if hi in (0x80, 0xC0):                                      # offset / restore
                regs.add(lo)
                if hi == 0x80: _, o = _uleb(b, o)
                continue
            if op in (0x00, 0x0A, 0x0B, 0x2D): continue                 # nop, remember / restore state, AArch64 negate_ra_state
            if op == 0x02: o += 1; continue
            if op == 0x03: o += 2; continue
            if op == 0x04: o += 4; continue
            if op == 0x01: o += 8; continue                             # set_loc (8-byte address)
            if op in (0x05, 0x14):                                      # offset_extended, val_offset
                r, o = _uleb(b, o); regs.add(r); _, o = _uleb(b, o); continue
            if op in (0x11, 0x15, 0x12):                                # offset_extended_sf, val_offset_sf, def_cfa_sf
                r, o = _uleb(b, o); regs.add(r); _, o = _sleb(b, o); continue
            if op in (0x06, 0x07, 0x08, 0x0D):                          # restore_extended, undefined, same_value, def_cfa_register
                r, o = _uleb(b, o); regs.add(r); continue
            if op == 0x09:                                              # register
                r, o = _uleb(b, o); r2, o = _uleb(b, o); regs |= {r, r2}; continue
            if op == 0x0C:                                              # def_cfa
                r, o = _uleb(b, o); regs.add(r); _, o = _uleb(b, o); continue
            if op in (0x0E, 0x2E): _, o = _uleb(b, o); continue         # def_cfa_offset, GNU_args_size
            if op == 0x13: _, o = _sleb(b, o); continue                 # def_cfa_offset_sf
            if op in (0x0F,):                                           # def_cfa_expression
                n, o = _uleb(b, o); o += n; regs.add('expr'); continue
            if op in (0x10, 0x16):                                      # expression, val_expression
                r, o = _uleb(b, o); regs.add(r); n, o = _uleb(b, o); o += n; continue
            regs.add('unknown'); break
    except (IndexError, ValueError):
        regs.add('unknown')
    return regs


def unwind(img, fde_table):
    """(fn, module_eh): fn = {function start: (has an LSDA, the registers its CIE's and FDE's call frame instructions name)}; module_eh: some CIE names a personality routine
    (the module unwinds C++ exceptions). fde_table: nso_code.fde_table(img)"""
    cies, fn, module_eh = {}, {}, False
    img_len = len(img)

    def cie(c):
        if c not in cies:
            if not 0 <= c <= img_len - 9: raise ValueError(f'CIE at {c:#x} out of bounds')
            ln = struct.unpack_from('<I', img, c)[0]
            if ln == 0 or ln == 0xFFFFFFFF or c + 4 + ln > img_len: raise ValueError(f'CIE length {ln:#x} at {c:#x} out of bounds')
            cend = c + 4 + ln; p = c + 8; ver = img[p]; p += 1
            nul = img.find(b'\0', p, cend)
            if nul < 0: raise ValueError(f'unterminated CIE augmentation at {c:#x}')
            aug = bytes(img[p:nul]); p = nul + 1
            _, p = _uleb(img, p); _, p = _sleb(img, p)
            p = p + 1 if ver == 1 else _uleb(img, p)[1]
            if p > cend: raise ValueError(f'CIE header at {c:#x} exceeds entry')
            renc, lenc, pers = 0, None, False
            if aug.startswith(b'z'):
                n, p = _uleb(img, p); q = p; p += n
                if p > cend: raise ValueError(f'CIE augmentation at {c:#x} exceeds entry')
                for ch in aug[1:]:
                    if ch == ord('R'):
                        if q >= p: raise ValueError(f'CIE augmentation truncated at {c:#x}')
                        renc = img[q]; q += 1
                    elif ch == ord('L'):
                        if q >= p: raise ValueError(f'CIE augmentation truncated at {c:#x}')
                        lenc = img[q]; q += 1
                    elif ch == ord('P'):
                        if q >= p: raise ValueError(f'CIE augmentation truncated at {c:#x}')
                        pe = img[q]; q += 1; _, q = _ptr(img, q, pe); pers = True
                        if q > p: raise ValueError(f'CIE personality exceeds augmentation at {c:#x}')
            cies[c] = (aug, renc, lenc, pers, _cfi_regs(img, p, cend))
        return cies[c]

    for start, f in fde_table:
        if not 0 <= f <= img_len - 8: raise ValueError(f'FDE at {f:#x} out of bounds')
        ln = struct.unpack_from('<I', img, f)[0]
        if ln < 4 or ln == 0xFFFFFFFF or f + 4 + ln > img_len: raise ValueError(f'FDE length {ln:#x} at {f:#x} out of bounds')
        fend = f + 4 + ln
        cie_off = struct.unpack_from('<I', img, f + 4)[0]
        if cie_off == 0 or cie_off > f + 4: raise ValueError(f'invalid CIE pointer {cie_off:#x} in FDE at {f:#x}')
        aug, renc, lenc, pers, cregs = cie(f + 4 - cie_off)
        module_eh |= pers
        _, p = _ptr(img, f + 8, renc); _, p = _ptr(img, p, renc & 0xF)
        lsda = False
        if aug.startswith(b'z'):
            n, p = _uleb(img, p)
            if p + n > fend: raise ValueError(f'FDE augmentation at {f:#x} exceeds entry')
            if lenc is not None and lenc != 0xFF: lsda = bool(_ptr(img, p, lenc)[0])
            p += n
        fn[start] = (lsda, cregs | _cfi_regs(img, p, fend))
    return fn, module_eh


# ---- Pointers into a function from elsewhere ----
ADRP_REACH = 16   # words after an adrp searched for the add that completes its address


def inbound(img, lo, hi, ranges, extra=()):
    """[(source, target)] in text [lo, hi) of every b / bl / b.cond / cbz / tbz / adr target, adrp + add address (an add of its register in the ADRP_REACH words after it),
    that lands strictly inside one of ranges ([(start, end)], sorted) from outside it; extra: more (source, target) pairs (relocations)"""
    import bisect
    starts = [s for s, _ in ranges]
    def inside(t, src):
        i = bisect.bisect_right(starts, t) - 1
        return i >= 0 and starts[i] < t < ranges[i][1] and not starts[i] <= src < ranges[i][1]
    out = [(s, t) for s, t in extra if inside(t, s)]
    if not ranges: return out
    mv = memoryview(bytes(img[lo:hi]))[:(hi - lo) // 4 * 4].cast('I')
    tmin, tmax = starts[0], max(e for _, e in ranges)
    for i, w in enumerate(mv):
        top = w >> 24
        if top & 0x7C == 0x14 or top == 0x54 or top & 0x7E in (0x34, 0x36) or top & 0x9F == 0x10:
            pc = lo + 4 * i
            _, t = branch_info(w, pc)
            if t is not None and tmin < t < tmax and inside(t, pc): out.append((pc, t))
        elif top & 0x9F == 0x90 and i + 1 < len(mv):
            pc = lo + 4 * i
            page = branch_info(w, pc)[1]
            if page is None or not tmin - 0x1000 < page <= tmax: continue
            rd = w & 31
            for u in mv[i + 1:i + 1 + ADRP_REACH]:   # the add need not follow at once (the compiler schedules between them); an unrelated add only refuses more
                if u & 0xFF800000 == 0x91000000 and (u >> 5) & 31 == rd:
                    t = page + ((u >> 10) & 0xFFF)
                    if tmin < t < tmax and inside(t, pc): out.append((pc, t))
    return out


# ---- The proof ----
CALLS = ('bl', 'blr', 'blraa', 'blrab', 'blraaz', 'blrabz')
RETS = ('ret', 'retaa', 'retab')
BRS = ('br', 'braa', 'brab', 'braaz', 'brabz')
TRAPS = ('brk', 'udf', 'hlt')
BAD = {'svc', 'hvc', 'smc', 'eret', 'eretaa', 'eretab', 'sys', 'sysl', 'dc', 'ic', 'at', 'tlbi', 'wfe', 'wfi', 'sev', 'sevl', 'clrex', 'dcps1', 'dcps2', 'dcps3', 'drps',
       'ldxr', 'ldxrb', 'ldxrh', 'ldxp', 'ldaxr', 'ldaxrb', 'ldaxrh', 'ldaxp', 'stxr', 'stxrb', 'stxrh', 'stxp', 'stlxr', 'stlxrb', 'stlxrh', 'stlxp',
       'ld64b', 'st64b', 'st64bv', 'st64bv0'}   # and the forms that name registers they do not print (BAD_PREFIX)
BAD_PREFIX = ('cpy', 'set', 'casp', 'ldclrp', 'ldsetp', 'swpp', 'rcw')   # memory copy / set (three registers written), pair compare and swap (Rs + 1), 128-bit atomics
SYSREG_OK = ('nzcv', 'fpcr', 'fpsr')
RA_OK = ('str', 'stp', 'stur', 'stnp', 'pacibsp', 'paciasp', 'autibsp', 'autiasp', 'pacia', 'pacib', 'autia', 'autib', 'paciaz', 'pacibz', 'autiaz', 'autibz', 'pacia1716',
         'xpaclri', 'xpaci', 'hint') + RETS
IMM = r'(-?(?:0x)?[0-9a-f]+)'


def _imm(s): return int(s, 0)


def mem_size(ins):
    m = ins.mnemonic
    reg = ins.op_str.split(',')[0].strip()
    if m.startswith('prfm'): return 0
    if m in ('ldrb', 'strb', 'ldrsb', 'ldurb', 'sturb', 'ldursb', 'ldarb', 'stlrb'): return 1
    if m in ('ldrh', 'strh', 'ldrsh', 'ldurh', 'sturh', 'ldursh', 'ldarh', 'stlrh'): return 2
    if m in ('ldrsw', 'ldursw', 'ldpsw'): return 8 if m == 'ldpsw' else 4
    size = {'x': 8, 'w': 4, 'q': 16, 'd': 8, 's': 4, 'h': 2, 'b': 1}.get(reg[:1], 64)
    if reg in ('fp', 'lr', 'xzr'): size = 8
    if reg == 'wzr': size = 4
    return size * (2 if m in ('ldp', 'stp', 'ldnp', 'stnp') else 1)


def sp_effect(ins):
    """(change of the frame's depth, entry-relative access or None, address taken or None) of one instruction at depth 0; Refuse for a use of sp it cannot follow"""
    s, m = ins.op_str, ins.mnemonic
    if 'sp' not in re.findall(r'\b(w?sp)\b', s) and 'wsp' not in s: return 0, None, None
    if re.match(r'w?sp\b', s):   # writes sp
        a = re.fullmatch(r'sp, sp, #' + IMM + r'(?:, lsl #12)?', s)
        if m in ('add', 'sub') and a:
            v = _imm(a.group(1)) << (12 if s.endswith('lsl #12') else 0)
            return (v if m == 'sub' else -v), None, None
        raise Refuse(f'sets sp from a register at {ins.address:#x} ({m} {s})')
    if '[' in s:
        if re.search(r'\[sp, [xw]', s): raise Refuse(f'a register offset from sp at {ins.address:#x}')
        size = mem_size(ins)
        a = re.search(r'\[sp, #' + IMM + r'\]!', s)
        if a: v = _imm(a.group(1)); return -v, v, None   # pre-index: the access at the new sp, depth grows by -v (relative to the new sp: offset 0, to the old: v)
        a = re.search(r'\[sp\], #' + IMM, s)
        if a: return -_imm(a.group(1)), 0, None
        a = re.search(r'\[sp(?:, #' + IMM + r')?\]', s)
        if a and not re.search(r'\bsp\b', s.replace(a.group(0), '')):
            return 0, (_imm(a.group(1)) if a.group(1) else 0, size), None
        raise Refuse(f'sp at {ins.address:#x} ({m} {s})')
    a = re.fullmatch(r'([xw]\d+|fp|lr), sp(?:, #' + IMM + r'(?:, lsl #12)?)?', s)
    if a and m in ('add', 'mov', 'sub'):
        v = (_imm(a.group(2)) << (12 if s.endswith('lsl #12') else 0)) if a.group(2) else 0
        return 0, None, (-v if m == 'sub' else v)
    raise Refuse(f'sp at {ins.address:#x} ({m} {s})')


MEM_BASE = re.compile(r'\[([xw]\d+|fp|lr)(?:, #' + IMM + r')?\](!)?')
MEM_POST = re.compile(r'\[([xw]\d+|fp|lr)\], #' + IMM)
MEM_REGOFF = re.compile(r'\[([xw]\d+|fp|lr), ([xw]\d+|fp|lr)\b')
REG_IMM = re.compile(r'([xw]\d+|fp|lr), ([xw]\d+|fp|lr), #' + IMM + r'(, lsl #12)?')
REG_REG = re.compile(r'(x\d+|fp|lr), (x\d+|fp|lr)')


def stack_regs(ins, spr, taken):
    """The registers holding a stack address after ins ({register: its offset from the entry sp, or None}), from those before it (spr) and the entry-relative address
    ins takes from sp (taken, sp_effect()). Refuse for an access through one of them at or above the entry sp (a stack argument: the stub's 16 bytes sit above the
    function), through a register offset, or through one whose place differs between paths. Not followed: such an address stored to memory and loaded again"""
    s, m = ins.op_str, ins.mnemonic
    wb = base = None
    if '[' in s and not re.search(r'\[w?sp\b', s):
        r = MEM_REGOFF.search(s)
        if r and gpr(r.group(1)) in spr: raise Refuse(f'a register offset from a stack address at {ins.address:#x} ({m} {s})')
        a, b = MEM_POST.search(s), MEM_BASE.search(s)
        if a: base, off, wb = gpr(a.group(1)), 0, _imm(a.group(2))
        elif b: base, off = gpr(b.group(1)), (_imm(b.group(2)) if b.group(2) else 0); wb = off if b.group(3) else None
        if base in spr:
            v = spr[base]
            if v is None: raise Refuse(f'an access at {ins.address:#x} ({m} {s}) through a register whose stack address differs between paths')
            if v + off + mem_size(ins) > 0: raise Refuse(f'a stack access at or above its entry sp at {ins.address:#x} ({m} {s}): stack arguments, or its caller\'s frame')
    dest = val = None
    has_val = False
    if taken is not None: dest, val, has_val = first_reg(ins), taken, True
    elif m in ('add', 'sub') and (a := REG_IMM.fullmatch(s)) and a.group(1)[0] != 'w' and gpr(a.group(2)) in spr:
        v, d = spr[gpr(a.group(2))], _imm(a.group(3)) << (12 if a.group(4) else 0)
        dest, val, has_val = gpr(a.group(1)), (None if v is None else v + (d if m == 'add' else -d)), True
    elif m == 'mov' and (a := REG_REG.fullmatch(s)) and gpr(a.group(2)) in spr: dest, val, has_val = gpr(a.group(1)), spr[gpr(a.group(2))], True
    elif m in ('add', 'sub', 'adds', 'subs') and (reads(ins) & spr.keys()) and (fd := first_reg(ins)) is not None:
        dest, val, has_val = fd, None, True   # dynamic arithmetic on a stack address: track as unknown stack pointer rather than dropping it
    if val is not None and val >= 0: raise Refuse(f'takes an address at or above its entry sp at {ins.address:#x} ({m} {s}): stack arguments (va_start), or its caller\'s frame')
    out = {r: v for r, v in spr.items() if r not in writes(ins)}
    if wb is not None and base in spr and spr[base] is not None and base not in (first_reg(ins),):
        if spr[base] + wb >= 0: raise Refuse(f'takes an address at or above its entry sp at {ins.address:#x} ({m} {s}): stack arguments (va_start), or its caller\'s frame')
        out[base] = spr[base] + wb
    if has_val and dest is not None: out[dest] = val
    return out


def merge_stack_regs(a, b):
    """Where two paths meet: a register that holds a stack address on either keeps its place where both agree, else None (an access through it is refused)"""
    return {r: (a[r] if r in a and r in b and a[r] == b[r] else None) for r in set(a) | set(b)}


NOTHROW_IMPORTS = frozenset('memcpy memmove memset memcmp bcmp memchr strlen strnlen strcmp strncmp strcpy strncpy strchr strrchr strstr '
                            'sqrtf sqrt sinf cosf tanf asinf acosf atanf atan2f expf exp2f logf log2f log10f powf floorf ceilf roundf truncf fmodf '
                            'sin cos tan asin acos atan atan2 exp exp2 log log2 log10 pow floor ceil round trunc fmod'.split())


class Nothrow:
    """nothrow(target): whether a call to target provably cannot let a C++ exception out: an import of the C memory, string or math routines (NOTHROW_IMPORTS), or a
    closed finite direct-call subgraph (at most DEPTH deep) of functions of the module without an LSDA, indirect call or indirect branch whose external imports are all in
    NOTHROW_IMPORTS. plt(target) names an imported symbol's PLT entry (nso_match.Image._plt_import), else None"""
    DEPTH = 6
    MAX_NODES = 64

    def __init__(self, img, fde_ranges, fn_eh, plt, md=None):
        self.img, self.ends, self.eh, self.plt, self.md, self.memo = img, dict(fde_ranges), fn_eh, plt, md or disassembler(), {}

    def _edges(self, t, check_fp=False):
        cache = self.__dict__.setdefault('_edge_cache', {})
        if t in cache:
            has_fp_load, ok, callees = cache[t]
            return (ok and not (check_fp and has_fp_load)), callees
        if t not in self.ends: return False, ()
        e = self.ends[t]
        insl = list(self.md.disasm(bytes(self.img[t:e]), t))
        if len(insl) != (e - t) // 4:
            cache[t] = (True, False, ()); return False, ()
        has_fp_load = False
        callees = []
        for x in insl:
            w = struct.unpack('<I', x.bytes)[0]; k, d = branch_info(w, x.address)
            if x.mnemonic in CALLS[1:] + BRS:
                cache[t] = (True, False, ()); return False, ()
            if re.search(r'\[(x29|fp)\b', x.op_str) and not x.mnemonic.startswith('st'):
                has_fp_load = True
            if k == 'bl' or (k in ('b', 'cond', 'tb') and not t <= d < e):
                callees.append(d)
        callees = tuple(dict.fromkeys(callees))
        cache[t] = (has_fp_load, True, callees)
        return (not (check_fp and has_fp_load)), callees

    def _prove_closed(self, root, memo, check_lsda, check_fp):
        if root in memo: return memo[root]
        seen = {}
        stack = [(root, 0)]
        while stack:
            t, d = stack.pop()
            if t in seen: continue
            if t in memo:
                if not memo[t]:
                    memo[root] = False; return False
                continue
            if d > self.DEPTH or len(seen) >= self.MAX_NODES:
                memo[root] = False; return False
            name = self.plt(t)
            if name is not None:
                if name not in NOTHROW_IMPORTS:
                    memo[t] = False; memo[root] = False; return False
                memo[t] = True; continue
            if t not in self.ends or (check_lsda and self.eh.get(t, (True,))[0]):
                memo[t] = False; memo[root] = False; return False
            ok, callees = self._edges(t, check_fp=check_fp)
            if not ok:
                memo[t] = False; memo[root] = False; return False
            seen[t] = callees
            for c in callees:
                if c not in seen: stack.append((c, d + 1))
        for t in seen: memo[t] = True
        memo[root] = True
        return True

    def __call__(self, t, depth=0):
        return self._prove_closed(t, self.memo, check_lsda=True, check_fp=False)

    def fp_free(self, t, depth=0):
        """Whether code reached by a call or tail call to t provably never reads memory through x29 (a frame walk), so that x29 may hold the guest's x18 there: an import of
        NOTHROW_IMPORTS, or a closed direct-call subgraph with no indirect call or branch and no load through x29 or fp"""
        memo = self.__dict__.setdefault('fp_memo', {})
        return self._prove_closed(t, memo, check_lsda=False, check_fp=True)


# ---- Frame-record x29 scavenging & fixed-FP x29 -> sp rewriting ----
FP_STP_RE = re.compile(r'x29, x30, \[sp(?:, #' + IMM + r')?\](!)?')
FP_LDP_RE = re.compile(r'x29, x30, \[sp(?:, #' + IMM + r')?\](?:, #' + IMM + r')?')
FP_SET_RE = re.compile(r'x29, sp(?:, #' + IMM + r'(?:, lsl #12)?)?')


def _is_fp_stp(ins):
    return ins.mnemonic == 'stp' and FP_STP_RE.fullmatch(ins.op_str) is not None


def _is_fp_ldp(ins):
    return ins.mnemonic == 'ldp' and FP_LDP_RE.fullmatch(ins.op_str) is not None


def _is_fp_set(ins):
    return ins.mnemonic in ('add', 'mov') and FP_SET_RE.fullmatch(ins.op_str) is not None


def _fp_elem_size(w, is_pair=False):
    v = (w >> 26) & 1
    if is_pair:
        opc = (w >> 30) & 3
        if v:
            return (4, 8, 16)[opc] if opc < 3 else None
        return 8 if opc == 2 else (4 if opc in (0, 1) else None)
    size = (w >> 30) & 3
    opc = (w >> 22) & 3
    if v:
        if size == 0 and (opc & 2): return 16
        return 1 << size
    return 1 << size


def _rewrite_fp_to_sp(ins, delta, md):
    """Rewrite a body instruction that reads x29 (where x29 == sp + delta, constant) to use sp directly, 1 word -> 1 word.
    Verified by capstone round-trip. Refuse if the encoding cannot represent the sp-relative offset."""
    w = struct.unpack('<I', ins.bytes)[0]
    m, s = ins.mnemonic, ins.op_str
    if 29 in writes(ins) or re.search(r'\bw29\b', s):
        raise Refuse(f'x29 body use at {ins.address:#x} ({m} {s}) writes x29 or uses w29')
    # 1. Unscaled immediate load/store: [x29, #simm9] -> unsigned scaled [sp, #sp_off] or unscaled [sp, #sp_off]
    if (w & 0x3B200C00) == 0x38000000 and ((w >> 5) & 31) == 29:
        v = (w >> 26) & 1
        rt = w & 31
        if not v and rt == 29:
            raise Refuse(f'x29 data register at {ins.address:#x} ({m} {s})')
        simm9 = signed((w >> 12) & 0x1FF, 9)
        sp_off = delta + simm9
        sz = _fp_elem_size(w, is_pair=False)
        if sp_off >= 0 and sp_off % sz == 0 and (sp_off // sz) < 4096:
            nw = (w & 0xFFC0001F) | 0x01000000 | ((sp_off // sz) << 10) | (31 << 5)
        elif -256 <= sp_off <= 255:
            nw = (w & 0xFFE00C1F) | ((sp_off & 0x1FF) << 12) | (31 << 5)
        else:
            raise Refuse(f'x29->sp unscaled offset {sp_off:#x} out of range at {ins.address:#x}')
    # 2. Unsigned scaled offset load/store: [x29, #uimm] -> [sp, #sp_off]
    elif (w & 0x3B000000) == 0x39000000 and ((w >> 5) & 31) == 29:
        v = (w >> 26) & 1
        rt = w & 31
        if not v and rt == 29:
            raise Refuse(f'x29 data register at {ins.address:#x} ({m} {s})')
        sz = _fp_elem_size(w, is_pair=False)
        if sz is None:
            raise Refuse(f'x29 unsigned size unknown at {ins.address:#x}')
        uimm = ((w >> 10) & 0xFFF) * sz
        sp_off = delta + uimm
        if sp_off >= 0 and sp_off % sz == 0 and (sp_off // sz) < 4096:
            nw = (w & 0xFFC0001F) | ((sp_off // sz) << 10) | (31 << 5)
        else:
            raise Refuse(f'x29->sp unsigned offset {sp_off:#x} out of range at {ins.address:#x}')
    # 3. Signed-offset or non-temporal pair load/store (no writeback): [x29, #simm7] -> [sp, #sp_off]
    elif ((w & 0x3B800000) in (0x29000000, 0x28000000)) and ((w >> 5) & 31) == 29:
        v = (w >> 26) & 1
        rt, rt2 = w & 31, (w >> 10) & 31
        if not v and (rt == 29 or rt2 == 29):
            raise Refuse(f'x29 pair data register at {ins.address:#x} ({m} {s})')
        sz = _fp_elem_size(w, is_pair=True)
        if sz is None:
            raise Refuse(f'x29 pair size unknown at {ins.address:#x}')
        simm7 = signed((w >> 15) & 0x7F, 7) * sz
        sp_off = delta + simm7
        if sp_off % sz == 0 and -64 <= (sp_off // sz) <= 63:
            nw = (w & 0xFFC07C1F) | (((sp_off // sz) & 0x7F) << 15) | (31 << 5)
        else:
            raise Refuse(f'x29->sp pair offset {sp_off:#x} out of range at {ins.address:#x}')
    # 4. 64-bit add/sub immediate from x29: add/sub xRd, x29, #imm{, lsl #12} -> add xRd, sp, #sp_off
    elif m in ('add', 'sub') and (a := re.fullmatch(r'(x\d+|lr), (?:x29|fp), #' + IMM + r'(, lsl #12)?', s)):
        rd = gpr(a.group(1))
        if rd is None or rd == 29:
            raise Refuse(f'x29->sp invalid dest at {ins.address:#x} ({m} {s})')
        imm = _imm(a.group(2)) << (12 if a.group(3) else 0)
        sp_off = delta + (imm if m == 'add' else -imm)
        if 0 <= sp_off < 4096:
            nw = 0x910003E0 | (sp_off << 10) | rd
        elif sp_off > 0 and sp_off % 4096 == 0 and (sp_off >> 12) < 4096:
            nw = 0x914003E0 | ((sp_off >> 12) << 10) | rd
        else:
            raise Refuse(f'x29->sp add/sub offset {sp_off:#x} out of range at {ins.address:#x}')
    # 5. 64-bit mov xRd, x29 -> add xRd, sp, #delta
    elif m == 'mov' and (a := re.fullmatch(r'(x\d+|lr), (?:x29|fp)', s)):
        rd = gpr(a.group(1))
        if rd is None or rd == 29 or not (0 <= delta < 4096):
            raise Refuse(f'x29->sp mov offset {delta:#x} out of range at {ins.address:#x}')
        nw = 0x910003E0 | (delta << 10) | rd
    else:
        raise Refuse(f'unsupported x29 body use at {ins.address:#x} ({m} {s})')
    got = list(md.disasm(struct.pack('<I', nw), ins.address))
    if len(got) != 1 or 29 in used(got[0]) or 'sp' not in got[0].op_str:
        raise Refuse(f'x29->sp verification failed at {ins.address:#x} ({m} {s})')
    g0 = got[0]
    if '[' in g0.op_str:
        _, acc_g, _ = sp_effect(g0)
        off_g = acc_g[0] if isinstance(acc_g, tuple) else acc_g
        if off_g != sp_off:
            raise Refuse(f'x29->sp offset mismatch at {ins.address:#x}: got {off_g}, want {sp_off}')
    else:
        _, _, addr_g = sp_effect(g0)
        want_off = delta if m == 'mov' else sp_off
        if addr_g != want_off:
            raise Refuse(f'x29->sp addr mismatch at {ins.address:#x}: got {addr_g}, want {want_off}')
    return nw, g0


def _rewrite_fp_record(ins, md):
    """Rewrite prologue stp x29, x30, [sp, ...] or epilogue ldp x29, x30, [sp, ...] to use xzr instead of x29."""
    w = struct.unpack('<I', ins.bytes)[0]
    if (w & 31) != 29 or ((w >> 5) & 31) != 31 or ((w >> 10) & 31) != 30:
        raise Refuse(f'unexpected frame record encoding at {ins.address:#x} ({ins.mnemonic} {ins.op_str})')
    nw = (w & ~31) | 31
    got = list(md.disasm(struct.pack('<I', nw), ins.address))
    want = re.sub(r'\b(x29|fp)\b', 'xzr', ins.op_str, count=1)
    if len(got) != 1 or got[0].mnemonic != ins.mnemonic or got[0].op_str != want or 29 in used(got[0]):
        raise Refuse(f'frame record rewrite failed at {ins.address:#x} ({ins.mnemonic} {ins.op_str})')
    return nw


def _can_scavenge_x29(insl):
    """Quick pre-check: whether x29 has a standard stp/ldp frame record and every other use is a candidate fixed-FP use."""
    has_stp = has_ldp = False
    for x in insl:
        if 29 not in used(x): continue
        if _is_fp_stp(x): has_stp = True
        elif _is_fp_ldp(x): has_ldp = True
        elif _is_fp_set(x): continue
        else:
            if 29 in writes(x) or re.search(r'\bw29\b', x.op_str): return False
            if '[' not in x.op_str and x.mnemonic not in ('add', 'sub', 'mov'): return False
    return has_stp and has_ldp


def plan(img, start, end, *, md=None, inbound_refs=(), fn_starts=frozenset(), eh=(False, set(), False), other_sites=(), nothrow=None, allow_tpidr=False):
    """The proof for [start, end) of img (see the module docstring): a dict with R, the instructions, each one's kind and the facts build() needs; Refuse with the reason.
    inbound_refs: (source, target) pairs from elsewhere landing inside it (inbound()); fn_starts: the module's function starts (unwind entries): a direct branch to one
    of them is a tail call; eh: (its FDE has an LSDA, the registers its call frame instructions name, the module has a personality routine); other_sites: offsets in it of
    the rewriter's other sites (svc, system registers, sp alignment); nothrow: Nothrow for the module (needed when it has a personality routine and the function calls);
    allow_tpidr: when True, inline mrs xN, tpidr_el0 / tpidrro_el0 via KTLS / KTLR thunks in build()."""
    md = md or disassembler()
    if start < 0 or end > len(img) or start % 4 or end % 4 or end <= start: raise Refuse(f'bounds {start:#x}..{end:#x}')
    n = (end - start) // 4
    insl = list(md.disasm(bytes(img[start:end]), start))
    if len(insl) != n:
        a = insl[-1].address + 4 if insl else start
        raise Refuse(f'the word at {a:#x} ({struct.unpack_from("<I", img, a)[0]:08x}) does not decode')
    if other_sites: raise Refuse(f'another rewrite site at {min(other_sites):#x} (svc, a system register or sp alignment)')
    lsda, cfi, module_eh = eh
    if lsda: raise Refuse('its unwind entry has an LSDA (an exception handler or cleanup)')
    if inbound_refs:
        s, t = min(inbound_refs, key=lambda p: p[1])
        raise Refuse(f'{len(inbound_refs)} reference(s) from elsewhere into it, the first to {t:#x} from {s:#x}')
    use = set()
    for x in insl:
        use |= used(x)
        m = x.mnemonic
        if m in BAD or m.startswith(BAD_PREFIX): raise Refuse(f'{m} at {x.address:#x}')
        if m in ('mrs', 'msr') and not any(r in x.op_str for r in SYSREG_OK):
            w = struct.unpack('<I', x.bytes)[0]
            if not (allow_tpidr and tpidr_read(w)[0] is not None):
                raise Refuse(f'system register at {x.address:#x} ({m} {x.op_str})')
    if 18 not in use: raise Refuse('no x18 use')
    free = [r for r in range(19, 29) if r not in use]
    x29_scavenged = False
    if free: R = free[0]
    elif 29 not in use and 29 not in cfi and not ({'expr', 'unknown'} & cfi): R = 29
    elif 29 in use and not ({'expr', 'unknown'} & cfi) and _can_scavenge_x29(insl):
        R = 29; x29_scavenged = True
    else: raise Refuse('no free register: it uses x19..x28 and x29 (or its unwind entry names x29)')

    fstart = set(fn_starts)
    kind, tgt = [None] * n, [None] * n
    for i, x in enumerate(insl):
        m, w = x.mnemonic, struct.unpack('<I', x.bytes)[0]
        tk, trt = tpidr_read(w)
        if allow_tpidr and tk is not None:
            kind[i], tgt[i] = tk, trt
            continue
        k, t = branch_info(w, x.address)
        internal = t is not None and start <= t < end
        if k == 'lit':
            if internal: raise Refuse(f'a literal load from inside it at {x.address:#x}')
            kind[i], tgt[i] = 'pcrel', t
        elif k in ('adr', 'adrp'):
            if k == 'adr' and t == start: raise Refuse(f'adr of its own start at {x.address:#x}')
            kind[i], tgt[i] = ('plain' if internal and k == 'adr' else 'pcrel'), t
        elif k == 'bl':
            if internal: raise Refuse(f'a call inside it at {x.address:#x}')
            kind[i], tgt[i] = 'call', t
        elif k in ('b', 'cond', 'tb'):
            if t == start: raise Refuse(f'a branch back to its start at {x.address:#x}')
            if internal: kind[i], tgt[i] = 'plain', t
            else: kind[i], tgt[i] = ('tail' if k == 'b' else 'cexit'), t
        elif m in CALLS: kind[i] = 'callr'
        elif m in RETS: kind[i] = 'ret'
        elif m in BRS: kind[i] = 'br'
        elif m in TRAPS: kind[i] = 'trap'
        else: kind[i] = 'plain'
        if kind[i] in ('tail', 'cexit', 'call') and t not in fstart: kind[i] += '_mid'   # not a function start: x16 / x17 may be live there

    def succ(i, brt):
        k = kind[i]
        if k in ('ret', 'trap') or k.startswith('tail'): return []
        if k == 'br': return brt.get(i, [])
        out = [i + 1] if i + 1 < n else []
        if k == 'plain' and tgt[i] is not None and insl[i].mnemonic != 'adr':
            j = (tgt[i] - start) // 4
            if insl[i].mnemonic == 'b': return [j]
            out.append(j)
        return out

    # indirect branches whose register only an adr of a label inside the function sets, on every path back to it (the reaching writes): they stay in the copy, where the
    # adr points into the copy too (same layout); any other indirect branch is an exit. The edges of the ones found add paths, so the search runs again until nothing
    # changes (none stays in the copy when it does not settle)
    def internal_br(i, brt):
        preds = [[] for _ in range(n)]
        for a in range(n):
            for b in succ(a, brt): preds[b].append(a)
        reg = first_reg(insl[i]); defs, seen, todo = set(), set(), list(preds[i])
        if i == 0 or not todo or reg is None: return None
        while todo:
            p = todo.pop()
            if p in seen: continue
            seen.add(p)
            if reg in writes(insl[p]):
                if insl[p].mnemonic == 'adr' and first_reg(insl[p]) == reg and tgt[p] is not None and start < tgt[p] < end: defs.add(p); continue
                return None
            if p == 0: return None   # the caller's value reaches it
            todo.extend(preds[p])
        return sorted(defs) or None
    brt, bradr = {}, {}   # br index: its targets (indices), and the adr instructions that set its register
    for _ in range(8):
        found = {i: d for i in range(n) if kind[i] == 'br' and insl[i].mnemonic == 'br' and (d := internal_br(i, brt))}
        new = {i: sorted({(tgt[p] - start) // 4 for p in d}) for i, d in found.items()}
        if new == brt: bradr = found; break
        brt = new
    else: brt = {}
    for i in range(n):
        if kind[i] == 'br': kind[i] = 'br_in' if i in brt else 'br_out'
    preds = [[] for _ in range(n)]
    for i in range(n):
        for j in succ(i, brt): preds[j].append(i)

    # forward facts over the control flow: the frame's depth, whether x30 may hold a return address, whether R may differ from the slot
    # and spr: the registers that hold a stack address, each with its place relative to the entry sp (None: it differs between paths), so that an access through the
    # frame pointer or another register reaches no stack argument either (the stub's 16 bytes sit between the function and them)
    depth, ra, dirty, spr = [None] * n, [False] * n, [False] * n, [None] * n
    depth[0], ra[0], spr[0] = 0, True, {}
    work, seen_once = [0], set()
    while work:
        i = work.pop(); x = insl[i]; d = depth[i]
        dd, acc, addr = sp_effect(x)
        if acc is not None:
            off, size = acc if isinstance(acc, tuple) else (acc, mem_size(x))
            if off - d + size > 0: raise Refuse(f'a stack access at or above its entry sp at {x.address:#x} ({x.mnemonic} {x.op_str}): stack arguments, or its caller\'s frame')
        if addr is not None and addr - d >= 0: raise Refuse(f'takes an address at or above its entry sp at {x.address:#x} ({x.mnemonic} {x.op_str})')
        nd = d + dd
        if nd < 0: raise Refuse(f'the frame goes above its entry sp at {x.address:#x}')
        nspr = stack_regs(x, spr[i], None if addr is None else addr - d)
        k = kind[i]
        if (k in ('ret', 'br_out') or k.startswith(('tail', 'cexit'))) and nd != 0: raise Refuse(f'an exit at {x.address:#x} with {nd:#x} bytes of its frame still on the stack')
        rd, wr = reads(x), writes(x)
        if 30 in rd and ra[i] and x.mnemonic not in RA_OK: raise Refuse(f'reads its return address at {x.address:#x} ({x.mnemonic} {x.op_str})')
        nra = ra[i]
        if 30 in wr: nra = k.startswith('call') or bool(re.match(r'ld', x.mnemonic) and '[sp' in x.op_str)
        ndirty = dirty[i] or 18 in wr
        if k.startswith('call'): ndirty = False   # its thunk stores R before the call (when dirty) and loads it after
        for j in succ(i, brt):
            if depth[j] is None:
                depth[j], ra[j], dirty[j], spr[j] = nd, nra, ndirty, nspr; work.append(j); seen_once.add(j)
            elif depth[j] != nd: raise Refuse(f'two paths meet at {insl[j].address:#x} with frames of {depth[j]:#x} and {nd:#x} bytes')
            elif (nra and not ra[j]) or (ndirty and not dirty[j]) or merge_stack_regs(spr[j], nspr) != spr[j]:
                ra[j] |= nra; dirty[j] |= ndirty; spr[j] = merge_stack_regs(spr[j], nspr); work.append(j)
    if depth[-1] is not None and insl[-1].mnemonic not in RETS + BRS + TRAPS + ('b',): raise Refuse('its last instruction falls through past its end')
    # an adr of a label inside the function gives an address in the copy (same layout): only an indirect branch that stays in the copy may use it. Through any other
    # (a jump table: adr of the table's base, add of an entry, br) the copy would go on at words its flow never reached, which are copied as they are (x18 not renamed)
    adrs = {i for i in range(n) if depth[i] is not None and insl[i].mnemonic == 'adr' and kind[i] == 'plain'}
    if adrs - {p for d in bradr.values() for p in d}:
        raise Refuse(f'an adr of a label inside it at {insl[min(adrs - {p for d in bradr.values() for p in d})].address:#x} that no indirect branch staying in the copy takes (a jump table, or a label address it keeps)')
    if adrs and any(kind[i] == 'br_out' and depth[i] is not None for i in range(n)):
        raise Refuse(f'an indirect branch at {insl[next(i for i in range(n) if kind[i] == "br_out")].address:#x} in a function with an adr of a label inside it: its target may be in the copy')
    if R == 29 and not x29_scavenged:   # x29 holds the guest's x18 while the copy runs: whatever it calls or branches to on its way out records that as the caller's frame pointer
        for i, k in enumerate(kind):
            if depth[i] is None: continue
            if k in ('callr', 'br_out'): raise Refuse(f'an indirect {"call" if k == "callr" else "branch"} at {insl[i].address:#x} with x29 as the register: its target may walk the frame records')
            if (k.startswith(('call', 'tail', 'cexit'))) and not (nothrow is not None and getattr(nothrow, 'fp_free', None) and nothrow.fp_free(tgt[i])):
                raise Refuse(f'with x29 as the register, the call or tail call at {insl[i].address:#x} to {tgt[i]:#x} is not proved never to read through x29 (a frame walk would follow the guest\'s x18)')
    if R == 29 and x29_scavenged:
        # Verify frame-record slot integrity: every reachable stp/ldp x29, x30 shares one slot, and no other instruction reads that slot
        fp_slots = set()
        for i, x in enumerate(insl):
            if depth[i] is None: continue
            if _is_fp_stp(x) or _is_fp_ldp(x):
                _, acc, _ = sp_effect(x)
                off = acc[0] if isinstance(acc, tuple) else acc
                fp_slots.add(off - depth[i])
        if len(fp_slots) != 1:
            raise Refuse('scavenged x29 frame record slots disagree or are unreachable')
        fp_slot = next(iter(fp_slots))
        for i, x in enumerate(insl):
            if depth[i] is None or _is_fp_stp(x) or _is_fp_ldp(x) or _is_fp_set(x): continue
            _, acc, addr = sp_effect(x)
            if acc is not None:
                off, size = acc if isinstance(acc, tuple) else (acc, mem_size(x))
                lo_s, hi_s = off - depth[i], off - depth[i] + size
                if lo_s < fp_slot + 8 and hi_s > fp_slot:
                    raise Refuse(f'access at {x.address:#x} overlaps scavenged x29 frame-record slot')
            if addr is not None and fp_slot <= addr - depth[i] < fp_slot + 8:
                raise Refuse(f'address taken at {x.address:#x} points into scavenged x29 frame-record slot')
            if '[' in x.op_str and not re.search(r'\[w?sp\b', x.op_str):
                a_p, b_p = MEM_POST.search(x.op_str), MEM_BASE.search(x.op_str)
                base_r = gpr(a_p.group(1)) if a_p else (gpr(b_p.group(1)) if b_p else None)
                off_r = 0 if a_p else (_imm(b_p.group(2)) if (b_p and b_p.group(2)) else 0)
                if base_r in spr[i] and spr[i][base_r] is not None:
                    lo_s = spr[i][base_r] + off_r
                    hi_s = lo_s + mem_size(x)
                    if lo_s < fp_slot + 8 and hi_s > fp_slot:
                        raise Refuse(f'stack-reg access at {x.address:#x} overlaps scavenged x29 frame-record slot')
        # For call/exit thunks that restore caller x29 from [sp, #depth[i]], require 8-byte aligned depth
        for i, k in enumerate(kind):
            if depth[i] is None: continue
            if (k.startswith(('call', 'tail', 'cexit')) or k in ('callr', 'br_out')) and (depth[i] % 8 != 0 or depth[i] >= (4096 << 12)):
                raise Refuse(f'frame depth {depth[i]:#x} at {insl[i].address:#x} cannot restore caller x29')
    if module_eh:   # a module that unwinds C++ exceptions: no exception may pass through the copy or its stub, which have no unwind entry (the unwinder would stop the game there)
        for i, k in enumerate(kind):
            if depth[i] is None: continue
            if k in ('callr', 'br_out'): raise Refuse(f'an indirect {"call" if k == "callr" else "branch"} at {insl[i].address:#x} in a module with a personality routine: an exception could unwind through the copy')
            if k.startswith(('call', 'tail', 'cexit')) and not (nothrow and nothrow(tgt[i])):
                raise Refuse(f'the call or exit at {insl[i].address:#x} to {tgt[i]:#x} is not proved free of exceptions (a module with a personality routine)')

    # words no path of the copy reaches (no branch, fall-through or internal indirect branch from its entry) are copied as they are: never run there, they may be data
    # an adr of the function reads, which must stay word for word
    words = []
    fp_rewrites = 0
    for i, x in enumerate(insl):
        w = struct.unpack('<I', x.bytes)[0]
        if depth[i] is None:
            kind[i] = 'data'
        elif kind[i] in ('tpidr_r', 'tpidrro_r'):
            if tgt[i] == 31: w = NOP
        else:
            cur_x = x
            if x29_scavenged and 29 in used(cur_x):
                if _is_fp_stp(cur_x) or _is_fp_ldp(cur_x):
                    w = _rewrite_fp_record(cur_x, md)
                    cur_x = next(md.disasm(struct.pack('<I', w), cur_x.address))
                elif _is_fp_set(cur_x):
                    w = NOP
                    cur_x = next(md.disasm(struct.pack('<I', w), cur_x.address))
                else:
                    if 29 not in spr[i] or spr[i][29] is None:
                        raise Refuse(f'x29 at {cur_x.address:#x} ({cur_x.mnemonic} {cur_x.op_str}) does not hold a constant frame offset')
                    w, cur_x = _rewrite_fp_to_sp(cur_x, depth[i] + spr[i][29], md)
                    fp_rewrites += 1
            if 18 in used(cur_x):
                w = rename(cur_x, R, md)
        words.append(w)
    # R may differ from the slot before each instruction (an exit stores it then); code no path reaches is taken as dirty
    dirty = [True if depth[i] is None else dirty[i] or (18 in writes(insl[i]) and not kind[i].startswith('call')) for i in range(n)]
    return {'start': start, 'end': end, 'R': R, 'ins': insl, 'kind': kind, 'tgt': tgt, 'words': words, 'dirty': dirty, 'depth': depth,
            'x29_scavenged': x29_scavenged, 'fp_rewrites': fp_rewrites,
            'tpidr': sum(1 for i, k in enumerate(kind) if depth[i] is not None and k in ('tpidr_r', 'tpidrro_r')),
            'sites': sum(1 for i, x in enumerate(insl) if depth[i] is not None and 18 in used(x)), 'unreached': sum(1 for d in depth if d is None), 'calls': sum(1 for k in kind if k.startswith('call')),
            'exits': sum(1 for k in kind if k in ('ret', 'br_out') or k.startswith(('tail', 'cexit'))), 'br_in': sum(1 for k in kind if k == 'br_in'),
            'spills': sum(1 for i, k in enumerate(kind) if dirty[i] and (k in ('ret', 'br_out') or k.startswith(('tail', 'cexit', 'call'))))}


# ---- The copy ----
def spill(R, pc, key_page, key_index, s=16, t=17):
    """str R to the slot K18: mrs t, tpidrro_el0; adrp s, key page; ldr s, [s, #K18]; str R, [t, s]"""
    return [MRS_TPIDRRO(t), ADRP(s, pc + 4, key_page), LDRX(s, s, key_index), STR_REG(R, t, s)]


def reload(R, pc, key_page, key_index, s=16):
    """ldr R from the slot K18 (R as the base: one scratch register)"""
    return [MRS_TPIDRRO(R), ADRP(s, pc + 4, key_page), LDRX(s, s, key_index), LDR_REG(R, R, s)]


STUB_WORDS = 13


def _restore_caller_x29(d):
    """Load caller's x29 saved by the entry stub at [sp, #d], without touching flags or any scratch register."""
    if d < 0x8000:
        return [LDRX(29, 31, d // 8)]
    hi, lo = d >> 12, d & 0xFFF
    return [0x914003E0 | (hi << 10) | 29, LDRX(29, 29, lo // 8)]


def build(p, base, key_page, key_index, state_page, state_word=STATE_WORD, *, ktls_index=None, ktlr_index=None):
    """(words at base, offsets of the key page adrps in them, index of the off path's word) for the plan p: the entry stub, the copy, its thunks. The off path's word
    (index 11) is a placeholder: patch_nso.py puts the function's first word there, relocated, once every other rewrite of it is done (relocate_entry()).
    ktls_index / ktlr_index default to key_index + 1 / key_index + 2 for backward compatibility with 5-arg callers. Refuse when a branch cannot reach"""
    if ktls_index is None: ktls_index = key_index + 1
    if ktlr_index is None: ktlr_index = key_index + 2
    try: return _build(p, base, key_page, key_index, state_page, state_word, ktls_index, ktlr_index)
    except AssertionError as e: raise Refuse(f'a branch or page of the copy at {base:#x} is out of reach ({e})') from None


def _build(p, base, key_page, key_index, state_page, state_word, ktls_index, ktlr_index):
    if state_word < 0 or state_word >= 0x4000 or state_word % 4:
        raise Refuse(f'state_word {state_word:#x} does not fit ldr w16, [x16, #imm]')
    R, start, n = p['R'], p['start'], len(p['words'])
    x29_scav = bool(p.get('x29_scavenged'))
    depths = p.get('depth')
    copy = base + 4 * STUB_WORDS
    out, keys = [], []
    def at(): return base + 4 * len(out)
    def put(ws, key_at=()):
        for k in key_at: keys.append(len(out) + k)
        out.extend(ws)
    put([ADRP(16, at(), state_page), 0xB9400210 | (state_word // 4) << 10, 0])   # adrp x16, page; ldr w16, [x16, #word]; cbz w16, off (below)
    put([STP_PRE(R, 30, 31, -16)])
    put(reload(R, at(), key_page, key_index), key_at=(1,))
    put([BL(at(), copy), LDP_POST(R, 30, 31, 16), RET])
    off = len(out); out[2] = 0x34000010 | (((4 * (off - 2)) >> 2) & 0x7FFFF) << 5
    put([0, B(at() + 4, start + 4)])
    assert len(out) == STUB_WORDS
    words = [0] * n
    thunks = []   # (copy index)
    for i, x in enumerate(p['ins']):
        k, w = p['kind'][i], p['words'][i]
        pc = copy + 4 * i
        if k == 'pcrel': words[i] = retarget(w, pc, p['tgt'][i])
        elif k in ('plain', 'trap', 'br_in', 'data'): words[i] = w
        elif k in ('tpidr_r', 'tpidrro_r') and p['tgt'][i] == 31: words[i] = NOP
        elif k == 'ret' and not p['dirty'][i]: words[i] = w
        else: thunks.append(i)
    out.extend(words)
    for i in thunks:
        k, w, t, dirty = p['kind'][i], p['words'][i], p['tgt'][i], p['dirty'][i]
        pc, th = copy + 4 * i, at()
        if k.startswith('cexit'): out[STUB_WORDS + i] = retarget(w, pc, th)
        else: out[STUB_WORDS + i] = B(pc, th)
        if k in ('tpidr_r', 'tpidrro_r'):
            dst = R if t == 18 else t
            slot_idx = ktls_index if k == 'tpidr_r' else ktlr_index
            tmp = 16 if dst != 16 else 17
            put([STUR(tmp, 31, -16)])
            put(reload(dst, at(), key_page, slot_idx, tmp), key_at=(1,))
            put([LDUR(tmp, 31, -16), B(at() + 4, copy + 4 * i + 4)])
            continue
        mid = k.endswith('_mid') or k == 'br_out'   # x16 / x17 may be live: kept below sp around the store, as every x18 block of patch_nso.py keeps its scratch
        if k.startswith('call') or k == 'callr':
            rd = reads(p['ins'][i]) - {R}
            sc = [r for r in (16, 17, 15, 14, 13, 12, 11, 10, 9) if r not in rd and r != R][:2]
            save = [r for r in sc if r not in (16, 17)] if dirty else []
            if save: put([STUR(r, 31, -8 * (j + 1)) for j, r in enumerate(save)])
            if dirty: put(spill(R, at(), key_page, key_index, sc[0], sc[1]), key_at=(1,))
            if save: put([LDUR(r, 31, -8 * (j + 1)) for j, r in enumerate(save)])
            if x29_scav and R == 29: put(_restore_caller_x29(depths[i]))
            put([BL(at(), t) if k.startswith('call') and k != 'callr' else w])
            put(reload(R, at(), key_page, key_index), key_at=(1,))
            put([B(at(), copy + 4 * i + 4)])
            continue
        if dirty:
            if mid: put([STP_PRE(16, 17, 31, -16)])
            put(spill(R, at(), key_page, key_index), key_at=(1,))
            if mid: put([LDP_POST(16, 17, 31, 16)])
        if x29_scav and R == 29 and k != 'ret': put(_restore_caller_x29(0))
        if k.startswith(('tail', 'cexit')): put([B(at(), t)])
        else: put([w])   # ret, br_out: the instruction itself
    return out, keys, STUB_WORDS - 2


def relocate_entry(w, frm, to):
    """The function's first word as the rest of the rewrite left it (an x18 site's branch to its block, or the instruction), for the off path at to; None when it cannot move"""
    try: return relocate(w, frm, to)
    except Refuse: return None
