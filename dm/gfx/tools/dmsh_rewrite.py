#!/usr/bin/env python3
# The rewrites dmsh_build.py makes in a translated shader's MSL before it compiles it, where Metal or the translator falls short of what the Switch code does: precise
# arithmetic (precise), warp-synchronous shared memory fences (tg_fence), 64-bit products (mul_extended), NoContraction helpers inline (nocontraction_inline), float atomic adds (float_add_msl), uniform words tested against constants, which the front end would
# fold into switches (uniform_tests), Ampere's HMMA as simdgroup matrices (hmma_msl), first stores and shared-memory stores (first_store, shared_store_msl), threadgroup memory
# past Metal's limit (tg_spill), one copy of the raw global memory lookup's search (raw_noinline), texture gathers with offsets (gather_offsets), border colours Metal has no sampler state for (border_emu), a pixel shader's depth snapped to
# its position (frag_z_snap), a discarded path's returns without output writes (discard_outputs), multiple conditional discards unified into one branch (discard_unify), unfused C-statement arithmetic on invariant-position shaders (position_no_contract) and the 0 / -1 mask of a tested bit 0 without its compare (bit0_mask). Functions of the MSL text and the library ABI only, with no build state,
# so tests import them. Part of the translation chain (dmsh_chain.FILES) and of every shader's cache key (dmsh_build.py CODE_FP).
import bisect, collections, itertools, re
import c1_guard, dmsh_abi as abi, dmsh_side

# spirv-cross writes the translator's FMin / FMax / FClamp as fast::min / max / clamp, whose result for a NaN operand is the GPU's choice; Maxwell's FMNMX returns the other operand
# and its saturation gives 0, as Metal's precise:: functions (IEEE fmin / fmax) do on every GPU. The M4 Pro's fast ones happen to agree, an A20 Pro's do not: Super Mario Galaxy 2's
# GX lighting takes max(0, NaN) from light directions left at zero, and the half of Mario its fill light faces came out white on the iPhone (GitHub issue 72; vk_shaders.py PRECISE)
def precise(msl):
    if 'fast::' in msl:
        msl = re.sub(r'\bfast::(min|max|clamp)\(', r'precise::\1(', msl)
    return msl

POS_NO_CONTRACT = '#pragma clang fp contract(off)\n'
def position_no_contract(msl):
    """Forbid Clang C-statement FMA contraction in shaders with [[position, invariant]].
    Apple's -fpreserve-invariance strips reassoc and contract on the [[invariant]] slice in LLVM IR,
    but Clang's front end (-ffp-contract=on by default) fuses `a * b + c` into @llvm.fmuladd.f32 within
    a single C statement before that pass runs. SPIRV-Cross inlines single-use temporaries and splits
    multi-use ones differently between a depth/velocity pre-pass and an EQUAL-depth BasePass (Professor
    Layton and the New World of Steam: f93a08582f430a9b vs 66e50c63246b77f8, dc399401da4d7482 vs
    7cf3a3723637483f), causing 1-ULP gl_Position.z mismatches that leave black specks on faces and 32x32
    TBDR tile holes on roofs. Real Maxwell/Ampere FFMA instructions are explicit fma() calls and stay
    fused; fragment and compute shaders lack [[position, invariant]] and are untouched."""
    if '[[position, invariant]]' not in msl or POS_NO_CONTRACT in msl: return msl
    head = re.search(r'^using namespace metal;\n', msl, re.M)
    if not head: raise ValueError('position_no_contract: no "using namespace metal;" in invariant-position shader')
    return msl[:head.end()] + POS_NO_CONTRACT + msl[head.end():]

BIT0_AND = re.compile(r'^[ \t]*(u?int) (_\d+) = ([^;\n]+) & 1u?;$', re.M)
BIT0_LOOSER = re.compile(r'\|\||&&|[|^?,]')   # an operator binding looser than &: `a | b & 1` is a | (b & 1), not bit 0
def bit0_operand(e):   # the left operand outside its parentheses binds at least as tightly as &
    while True:
        f = re.sub(r'\([^()]*\)', '', e)
        if f == e: return not BIT0_LOOSER.search(e)
        e = f
BIT0_TEST = re.compile(r'^[ \t]*bool (_\d+) = (_\d+) != 0u?;$', re.M)
BIT0_MASK = re.compile(r'= (_\d+) \? \(-1\) : 0;')
BIT0_WRITE = re.compile(r'\b(_\d+)\b[ \t]*(?:<<|>>|[-+*/%&|^])?=(?!=)')   # an assignment, plain or compound, a declaration's too
BIT0_OTHER = re.compile(r'(?:\+\+|--)[ \t]*(_\d+)\b|\b(_\d+)[ \t]*(?:\+\+|--)|&(_\d+)\b')   # an increment, or the temporary's address
BIT0_BODY = re.compile(r'^\{\n.*?^\}$', re.M | re.S)   # a function's body: its braces alone in column 0
def bit0_mask(msl):
    """The 0 / -1 mask of a tested bit 0, written from the bit and not from its compare. The translator makes a predicate of `x & 1` twice over: the compare
    `bool b = (x & 1) != 0`, and where the Switch code keeps the predicate in a register, its integer form `b ? -1 : 0`. Where the shader also branches on b the compare has
    two users in the AIR, a sign extension and a branch, and Apple's GPU compiler for the M3 and later (applegpu_g15 and up, macOS 26 and 27) can pick a bit-test jump it has
    no encoding for: `LLVM ERROR: Failed to encode.` under llvm::MCObjectStreamer::emitInstruction, which ends the compiler service while a pipeline with the shader is built
    (XPC_ERROR_CONNECTION_INTERRUPTED). It needs x in a uniform the compiler's per-draw constant program has loaded and no room left there for the test itself, so one
    shader in thousands with the idiom meets it: PRAGMATA's pixel shader c4ac3ca598cea32e (`AND` of a constant buffer word with 1, its predicate kept and branched on).
    With the mask as `-(x & 1)`, the same value, the compare is left with its branch alone. Only a declaration `int a = ... & 1;` with a declaration `bool b = a != 0;`
    counts, neither assigned again (SPIRV-Cross temporaries); b is in scope where the mask is taken, so a is. Other shaders come back as the same object"""
    if ' ? (-1) : 0;' not in msl: return msl
    def body(f):   # one function: SPIRV-Cross numbers its temporaries by function, and the build's extra entry points repeat a body
        src = f[0]
        if ' ? (-1) : 0;' not in src: return src
        bits = {m[2]: m[1] for m in BIT0_AND.finditer(src) if bit0_operand(m[3])}
        tests = {m[1]: m[2] for m in BIT0_TEST.finditer(src) if m[2] in bits}
        writes = collections.Counter(m[1] for m in BIT0_WRITE.finditer(src))   # a temporary written once, in its declaration
        other = {m[1] or m[2] or m[3] for m in BIT0_OTHER.finditer(src)}
        tests = {b: a for b, a in tests.items() if writes[a] == 1 and writes[b] == 1 and a not in other and b not in other}
        def mask(m):
            a = tests.get(m[1])
            if a is None: return m[0]
            return '= -%s;   // bit 0 as a mask (bit0_mask)' % (a if bits[a] == 'int' else 'int(%s)' % a)
        return BIT0_MASK.sub(mask, src) if tests else src
    out = BIT0_BODY.sub(body, msl)
    return out if out != msl else msl

TG_FENCE = 'atomic_thread_fence(mem_flags::mem_threadgroup, memory_order_seq_cst, thread_scope_simdgroup);'
TG_FENCE_FN = re.compile(r'\bvoid dmsh_tg_fence\(\)\s*\{')
def tg_fence(src):
    """Warp-synchronous shared memory. Ampere code relies on lockstep warps and leaves the barrier out of small scans (Unreal's GPU radix sort downsweep d032ce5090303e01
    at 0x2eb0: STS / LDS [x-4] / STS / LDS [x-8]); for one thread the load and the earlier store do not alias, so Metal moves the load above the store and reads another
    lane's old value (Orbitals: Niagara's sorted index list wrong every frame, PR #1775). The translator calls dmsh_tg_fence() before each shared memory load that some path
    reaches from a shared memory store with no barrier between (SharedMemoryFence.cs). Its body there is a memory barrier at workgroup scope, which SPIRV-Cross prints as a
    threadgroup-scope fence on every memory (MSL 3.2); here it becomes a simdgroup-scope fence on threadgroup memory, which is the order a warp needs and, not being
    an execution barrier, safe in divergent code. A kernel whose arrays spill to device memory gets the device scope too (tg_spill, after this). The text rule before it put a
    fence after every threadgroup store: 25,108 in 699 of Ocarina of Time's shaders, and Apple's compiler crashed on a foliage mesh pipeline on an M2 (GitHub issue #2481)"""
    m = TG_FENCE_FN.search(src)
    if not m: return src
    return src[:m.end()] + '\n    ' + TG_FENCE + '\n' + src[block_end(src, m.end() - 1):]

# LDSM's brackets order device memory as well: on AGX1 (M1/M2, A14-A16) Apple's GPU backend emits no hardware barrier
# for simdgroup_barrier(mem_flags::mem_threadgroup), letting a lane's next store overtake another lane's in-flight read.
# Adding mem_flags::mem_device emits the 2-byte memory fence `f5 96` on AGX1 (zero extra barrier on M3+/A17+).
LDSM_BARRIER = 'simdgroup_barrier(mem_flags::mem_threadgroup)'
LDSM_BARRIER_DEVICE = 'simdgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup)'
def ldsm_barriers(src):
    """LDSM's brackets order device memory as well so AGX1 emits the hardware memory fence."""
    return src.replace(LDSM_BARRIER, LDSM_BARRIER_DEVICE) if LDSM_BARRIER in src else src

# A float add to storage memory whose result nothing reads (RED.F32, InstEmitMemory EmitAtomicAddF32) reaches the MSL as a compare-and-swap loop on the word. Metal has
# atomic_float on device memory (MSL 3.0, which the Mac's and the iPhone's deployment targets both compile at), but the translator cannot ask for it: its storage buffers are uint arrays,
# and a float pointer to one is an OpBitcast that logical addressing forbids, which spirv-cross then writes as a reinterpret_cast of the loaded value, not its address. agl's
# scene analysis adds every thread's value into the same few words, so the loops retried for each other: Ocarina of Time's 6e28359aa3558f61 (one workgroup of 256 threads,
# four words) took 0.25 ms a frame and 1bba09ec4bc8ff67 0.40 ms on a MacBook Air M4, under 0.13 ms each as one atomic_fetch_add; the exposure the same (PR #1930). Only the
# exact loop spirv-cross writes, on the same word for the load and the swap, is replaced: the word and sum are local to the do-block, so its result is read nowhere. The retry flag
# is declared outside the block and may be read later: keep it as false, the only value on normal loop exit. Anything else
# (an add through the memory pool table, a bounded buffer's guarded swap, shared memory, an ATOM whose result is used) stays a loop, which is correct and only slower. test_dmsh_ampere_alu.py FloatRed checks that
# the translator's loop still has this shape
# The add is `old + v`, or spvFAdd(old, v) where the translator marks it exact (XLATE_REDUCED=0): one atomic add has nothing to contract, so both become the native add.
FLOAT_ADD = re.compile(r'(?m)^(?P<ind> *)bool (?P<again>_\d+);\n(?P=ind)do\n(?P=ind)\{\n'
                       r'(?P=ind)    float (?P<old>_\d+) = as_type<float>\((?P<addr>[^\n]*?)\);\n'
                       r'(?P=ind)    float (?P<sum>_\d+) = (?:(?P=old) \+ (?P<val>[^;\n]+)|spvFAdd\((?P=old), (?P<valp>[^;\n]+)\));\n'
                       r'(?P=ind)    uint (?P<want>_\d+) = as_type<uint>\((?P=old)\);\n(?P=ind)    uint (?P<seen>_\d+);\n(?P=ind)    do\n(?P=ind)    \{\n(?P=ind)        (?P=seen) = (?P=want);\n'
                       r'(?P=ind)    \} while \(!atomic_compare_exchange_weak_explicit\(\(device atomic_uint\*\)&(?P<addr2>[^\n]*?), &(?P=seen), as_type<uint>\((?P=sum)\), '
                       r'memory_order_relaxed, memory_order_relaxed\) && (?P=seen) == (?P=want)\);\n'
                       r'(?P=ind)    uint (?P<found>_\d+) = (?P=seen);\n(?P=ind)    (?P=again) = int\((?P=found)\) != as_type<int>\((?P=old)\);\n(?P=ind)\} while \((?P=again)\);\n')
# Apple's AGX3 GPU compiler (AIR-NT 32023.922, upstream issue #2825): on M5 / M5 Pro (applegpu_g17g / g17s, macOS 26.x) and M5 iPad Pro / iPhone 17 (applegpu_g17g / g18p,
# iOS 26.x) an inline atomic_fetch_add_explicit on a dispatch-uniform device atomic_float* hoists @llvm.agx3.disable.smashing.float into agc.main.constant_program, where
# GlobalISel aborts MTLCompilerService with "cannot select" (Ocarina of Time's 278f48371bcf0d58_b on every launch). The add goes through a noinline leaf helper, which keeps the
# intrinsic out of the constant program and the hardware float atomic in place (upstream 73150dd93). Not shown fixed on the 27.x compilers NX 18 targets, so kept
FLOAT_ADD_HELPER = ('#ifndef DM_ATOMIC_ADD_F32\n#define DM_ATOMIC_ADD_F32\n'
                    'static __attribute__((noinline)) void dm_atomic_add_f32(device atomic_float* p, float v) '
                    '{ atomic_fetch_add_explicit(p, v, memory_order_relaxed); }\n#endif\n')
def float_add_msl(msl):
    if 'atomic_compare_exchange_weak_explicit' not in msl: return msl
    out = FLOAT_ADD.sub(lambda m: m.group(0) if m.group('addr') != m.group('addr2') else
                        f"{m.group('ind')}dm_atomic_add_f32((device atomic_float*)&{m.group('addr')}, {m.group('val') or m.group('valp')});\n"
                        f"{m.group('ind')}bool {m.group('again')} = false;\n", msl)
    if out == msl or '#define DM_ATOMIC_ADD_F32' in out: return out
    head = re.search(r'^using namespace metal;\n', out, re.M)
    if not head: raise ValueError('float_add_msl: no "using namespace metal;" to put dm_atomic_add_f32 after')
    return out[:head.end()] + FLOAT_ADD_HELPER + out[head.end():]

# spirv-cross writes OpUMulExtended / OpSMulExtended as calls of an optnone template, spvMulExtended, as Metal's compiler may fail on an inlined mulhi (spirv_msl.cpp,
# SPVFuncImplMulExtended). The barrier keeps every product a call that is never folded: Switch 2 shaders divide by constants through the high word of a product (Ocarina of Time
# has 348,587 such calls, all scalar uint by a literal, 98% by a power of two), and its NDVE title movie ran 6.9% faster on an M1 Pro with its 5,679 others inline (PR #1741).
# Scalar operands get overloads that take the halves of the 64-bit product, with no mulhi; overload resolution prefers them to the template, and vectors keep the template.
def mul_extended(msl):
    helper = re.compile(r'template<typename T, typename U, typename V>\s*\[\[clang::optnone\]\] T spvMulExtended\(V l, V r\)\s*\{\s*return T\{U\(l \* r\), U\(mulhi\(l, r\)\)\};\s*\}\n')
    found = list(helper.finditer(msl)) if 'spvMulExtended' in msl else []
    if len(found) != 1 or 'spvMulExtended(uint l, uint r)' in msl: return msl
    scalar = ''.join(f'template<typename T, typename U> static inline __attribute__((always_inline)) T spvMulExtended({t} l, {t} r) {{ {w} p = {w}(l) * {w}(r); return T{{U(p), U(p >> 32)}}; }}\n'
                     for t, w in (('uint', 'ulong'), ('int', 'long')))
    return msl[:found[0].end()] + scalar + msl[found[0].end():]

# spirv-cross writes a NoContraction float operation as a call of a [[clang::optnone]] template (spirv_msl.cpp SPVFuncImplFAdd / FSub / FMul: spvFAdd, spvFSub, spvFMul and the
# three matrix products), so each stays one fma with its rounding, which the compiler can neither fold nor fuse. optnone implies noinline: every use is a real call on the GPU. With
# relaxed precision (dmsh_xlate's reduced, the default) the translator marks NoContraction only where it must be exact, the gl_Position chain (Ryujinx ForcePrecise, position
# invariance across shaders: a depth pre-pass and an equal-depth pass), and S2Arm counted 61 such calls in one sports game's foliage vertex shader. Each helper becomes always inline
# with the same fma, operands in the same order, whose 0 / 1 operand is a load of a thread volatile float: not a constant, so neither the front end nor the GPU compiler can turn
# fma(l, r, 0) into a multiply (legal under nsz) and contract it into a neighbour, and every step rounds as the optnone helper's did (fma(1, l, r) is l + r rounded once, fma(l, r, +0)
# is l * r rounded once with the same signed zero). Only helpers exactly as this spirv-cross writes them are replaced, each on its own; any other text stays (ported from S2Arm 7cfd7be8)
_VOL = lambda name, value: f'    thread volatile float {name} = {value};\n'
_NC = [
    ('template<typename T>\n[[clang::optnone]] T spvFMul(T l, T r)\n{\n    return fma(l, r, T(0));\n}\n',
     'template<typename T>\nstatic inline __attribute__((always_inline)) T spvFMul(T l, T r)\n{\n' + _VOL('z', '0.0f') + '    return fma(l, r, T(z));\n}\n'),
    ('template<typename T, int Cols, int Rows>\n[[clang::optnone]] vec<T, Cols> spvFMulVectorMatrix(vec<T, Rows> v, matrix<T, Cols, Rows> m)\n{\n    vec<T, Cols> res = vec<T, Cols>(0);\n',
     'template<typename T, int Cols, int Rows>\nstatic inline __attribute__((always_inline)) vec<T, Cols> spvFMulVectorMatrix(vec<T, Rows> v, matrix<T, Cols, Rows> m)\n{\n' + _VOL('z', '0.0f') +
     '    vec<T, Cols> res = vec<T, Cols>(T(z));\n'),
    ('template<typename T, int Cols, int Rows>\n[[clang::optnone]] vec<T, Rows> spvFMulMatrixVector(matrix<T, Cols, Rows> m, vec<T, Cols> v)\n{\n    vec<T, Rows> res = vec<T, Rows>(0);\n',
     'template<typename T, int Cols, int Rows>\nstatic inline __attribute__((always_inline)) vec<T, Rows> spvFMulMatrixVector(matrix<T, Cols, Rows> m, vec<T, Cols> v)\n{\n' + _VOL('z', '0.0f') +
     '    vec<T, Rows> res = vec<T, Rows>(T(z));\n'),
    ('template<typename T, int LCols, int LRows, int RCols, int RRows>\n[[clang::optnone]] matrix<T, RCols, LRows> spvFMulMatrixMatrix(matrix<T, LCols, LRows> l, matrix<T, RCols, RRows> r)\n{\n'
     '    static_assert(LCols == RRows, "column-row configuration mismatch");\n    matrix<T, RCols, LRows> res;\n    for (uint i = 0; i < RCols; i++)\n    {\n        vec<T, LRows> tmp(0);\n',
     'template<typename T, int LCols, int LRows, int RCols, int RRows>\nstatic inline __attribute__((always_inline)) matrix<T, RCols, LRows> spvFMulMatrixMatrix(matrix<T, LCols, LRows> l, matrix<T, RCols, RRows> r)\n{\n' + _VOL('z', '0.0f') +
     '    static_assert(LCols == RRows, "column-row configuration mismatch");\n    matrix<T, RCols, LRows> res;\n    for (uint i = 0; i < RCols; i++)\n    {\n        vec<T, LRows> tmp = vec<T, LRows>(T(z));\n'),
    ('template<typename T>\n[[clang::optnone]] T spvFAdd(T l, T r)\n{\n    return fma(T(1), l, r);\n}\n',
     'template<typename T>\nstatic inline __attribute__((always_inline)) T spvFAdd(T l, T r)\n{\n' + _VOL('o', '1.0f') + '    return fma(T(o), l, r);\n}\n'),
    ('template<typename T>\n[[clang::optnone]] T spvFSub(T l, T r)\n{\n    return fma(T(-1), r, l);\n}\n',
     'template<typename T>\nstatic inline __attribute__((always_inline)) T spvFSub(T l, T r)\n{\n' + _VOL('o', '1.0f') + '    return fma(T(-o), r, l);\n}\n'),
]
def nocontraction_inline(msl):
    if 'clang::optnone' not in msl: return msl
    for old, new in _NC:
        if msl.count(old) == 1: msl = msl.replace(old, new)
    return msl

# Bounded uniform reads as selects (select_guards, from dmsh_fetch.py: here its helpers are part of every shader's cache key, dmsh_build.py CODE_FP). A read of a game uniform slot at a computed offset, as the translator bounds it (TranslationFlags.MetalUniformBounds, GitHub issue #1860): the word when the slot's bound size
# (the size table, bank DMSH_CBSIZE_BANK) holds its index, else 0, and out of bounds the read's index is row 0, so it stays inside the binding
# (bool _5 = word < size; _5 ? c[_5 ? _3 : 0][_4] : 0.0). Reads at fixed offsets are not bounded in the shader: the host gives a binding shorter than they reach zeros up to there
# (the reflection's "fixed", nvn_mtl.m ub_padded; GitHub issue #2066).
# The translator's bounded read is a load and a choice (OpLoad, then OpSelect: the word is read wherever the size says, and only its value is chosen), but spirv-cross writes OpSelect
# on a scalar as a conditional expression and forwards the load into it, cond ? read : 0, which reads only when the condition holds: Metal's compiler makes a branch, a load inside it
# and a phi of every bounded read (seen in its LLVM IR at -O1 and -O2), where select(0, read, cond) is one load and a select. select_guards writes every bounded read as that select,
# the translator's own meaning.
# The branches are also what an M1's compiler gets wrong (GitHub PR #2127, macOS 26 on an M1 Pro, when reads at fixed offsets were bounded so too): OCTOPATH TRAVELER's tree material
# (pixel shader 040208cd98c2ac2f) wrote a wrong volumetric lightmap word to G-buffer target 5 whenever a tree dither-faded, with every guard true; the lighting made NaN of it and
# depth of field spread that into blue, green and white blocks. Which compiler step fails is not known (the same source was right at -O0, without the guards and with select; not
# seen on newer Macs or an iPhone).
# A bounded read select_guards cannot write as a select is an error (ValueError), so a change in what spirv-cross writes cannot bring the branches back unseen
_GSIZE = r'\(\(\*spvDescriptorSet0\.[a-z]+_c%d\)\._m0\[\d\]\.[xyzw] >> (?:2|4)u\)' % abi.CBSIZE_BANK   # a slot's size in words or vec4 rows
_GZERO = r'0(?:\.0|u)?'
def _gchoice(cond, read):   # cond ? read : 0 as spirv-cross writes it, in parentheses (those after a name or > are a call's) or not as the expression around it needs
    return re.compile('|'.join(form % (n, cond, n, read % n, n, _GZERO) for n, form in
                               ((1, r'(?<![\w>])\((?P<q%d>%s) \? (?P<r%d>%s) : (?P<z%d>%s)\)'), (2, r'(?P<q%d>%s) \? (?P<r%d>%s) : (?P<z%d>%s)(?![\w.])'))))
# The comparisons start with the text "bool ", which re skips to: with \b first it tried them at every character of every source. The lookbehind takes that text in and is the \b
# (no word character before it), so the matches are the same (test_shader_rewrites.py GuardScans)
_GBOOL = re.compile(r'bool (?<!\wbool )(_\d+) = [^;\n]* < %s;' % _GSIZE)   # the condition, a value of its own: the read's index and its choice both use it
_GROW = _gchoice(r'_\d+', r'\(\*spvDescriptorSet0\.[a-z]+_c\d+\)\._m0\[(?P<i%s>_\d+) \? [^\]\n]+ : 0\](?:\[[^\]\n]+\]|\.[xyzw])')
_GLEFT = re.compile(r'%s\) \?' % _GSIZE)
_GNAME = re.compile(r'(?<!\[)\b(_\d+) \?')   # a choice on a name; a read's index has its own, after the bracket
# _GROW and _GNAME have no text to skip to (an alternation, a lookbehind), and re tried them at every character of a source with bounded reads. Each is tried only where one of its
# matches can start, found from text every match holds, and the pattern itself decides there: the matches, their order and the result are those of sub and finditer (GuardScans)
_GREAD = ' ? (*spvDescriptorSet0.'   # follows the condition of every choice of a read

def _gsub(pat, repl, msl):
    """pat.sub(repl, msl) for a _gchoice pattern: a match starts at its condition, the last _ before a _GREAD, or at the parenthesis before that"""
    k = msl.find(_GREAD)
    if k < 0: return msl
    out, pos, low = [], 0, 0   # copied up to pos; no match starts before low (the end of the last match, or past a _GREAD that began none)
    while k >= 0:
        s = msl.rfind('_', low, k)
        m = (pat.match(msl, s - 1) if s > pos and msl[s - 1] == '(' else None) or (pat.match(msl, s) if s >= 0 else None)
        if m: out += (msl[pos:m.start()], repl(m)); pos = low = m.end()
        else: low = k + 1
        k = msl.find(_GREAD, low)
    out.append(msl[pos:])
    return ''.join(out)

def _gleft(msl, conds):
    """The first match of _GNAME whose name is in conds, or None: a match ends with a " ?" and starts at the last _ before it"""
    k, low = msl.find(' ?'), 0
    while k >= 0:
        s = msl.rfind('_', low, k)
        m = _GNAME.match(msl, s) if s >= 0 else None
        if m and m.group(1) in conds: return m
        low = k + 2; k = msl.find(' ?', low)
    return None

_GSIZE_RE = re.compile(_GSIZE)
_HOIST_FN = re.compile(r'^(?:\[\[[^\]]*\]\]\s*)?(?:fragment|vertex|kernel|static\b[^\n]*)\s+[^\n;{}]*spvDescriptorSet0[^\n;{}]*\)\s*\n\{\n', re.M)

def _hoist_cbsize(msl):
    """Hoist repeated c25 UBO-size loads `((*spvDescriptorSet0.*_c25)._m0[K].C >> 2u|4u)` within each function to `const uint dm_sz_k = ...;`."""
    if f'_c{abi.CBSIZE_BANK}' not in msl: return msl
    out, pos = [], 0
    for fm in _HOIST_FN.finditer(msl):
        if fm.start() < pos: continue
        try: end = block_end(msl, fm.end() - 2)
        except ValueError: continue
        body = msl[fm.end():end]
        counts = collections.Counter(m.group(0) for m in _GSIZE_RE.finditer(body))
        used = set(re.findall(r'\bdm_sz_\d+\b', body))
        hoist, next_idx = {}, 0
        for expr, cnt in counts.items():
            if cnt < 2: continue
            while f'dm_sz_{next_idx}' in used:
                next_idx += 1
            hoist[expr] = f'dm_sz_{next_idx}'
            next_idx += 1
        if not hoist: continue
        decls = ''.join(f'    const uint {var} = {expr};\n' for expr, var in hoist.items())
        new_body = _GSIZE_RE.sub(lambda m, h=hoist: h.get(m.group(0), m.group(0)), body)
        out.append(msl[pos:fm.end()])
        out.append(decls + new_body)
        pos = end
    if not out: return msl
    out.append(msl[pos:])
    return ''.join(out)

def select_guards(msl):
    if 'spvDescriptorSet0' not in msl: return msl
    bools = set(_GBOOL.findall(msl))
    def select(m):
        n = '1' if m.group('q1') else '2'; c = m.group('q' + n)
        if c not in bools or m.group('i' + n) != c: return m.group(0)
        return 'select(%s, %s, %s)' % (m.group('z' + n), m.group('r' + n), c)
    if bools: msl = _gsub(_GROW, select, msl)
    left = _GLEFT.search(msl)
    if not left and bools: left = _gleft(msl, bools)   # no condition names: no choice can be left over from one, so only this scan is skipped (the size test above always runs)
    if left: raise ValueError('a bounded uniform read is not written as a select: ' + msl[msl.rfind('\n', 0, left.start()) + 1:left.end() + 100].split('\n')[0].strip()[:160])
    return _hoist_cbsize(msl)


# Statically-bounded computed uniform reads (bounded_uniform_reads). When a computed-offset read of a game uniform slot (c3..c16) compares its vec4 row index against c25 (>> 4u),
# and overflow- and narrowing-safe interval arithmetic (c1_guard.Interval) proves 0 <= row <= top with 16 * (top + 1) <= 65536 (NVN's 64 KiB constant buffer limit), the read's bound
# is promoted into the slot's reflection `fixed` byte extent (dmsh_build.py res['cbufs']). The host's ub_padded (nvn_mtl.m) already guarantees at least `fixed` zero-padded readable
# bytes for any shorter binding, so the per-read c25 comparison and ternary select are redundant. Returns (msl, {bank: max_bytes}).
_CB_ROW_HOIST = re.compile(r'^[ \t]*const uint (dm_sz_\d+) = \(\(\*spvDescriptorSet0\.([a-z]+)_c%d\)\._m0\[(\d+)\]\.([xyzw]) >> 4u\);[ \t]*$' % abi.CBSIZE_BANK, re.M)
_CB_ROW_CMP = re.compile(r'^[ \t]*bool (_\d+) = uint\((_\d+)\) < \(\(\*spvDescriptorSet0\.([a-z]+)_c%d\)\._m0\[(\d+)\]\.([xyzw]) >> 4u\);[ \t]*$' % abi.CBSIZE_BANK, re.M)
_CB_ROW_CMP_H = re.compile(r'^[ \t]*bool (_\d+) = uint\((_\d+)\) < (dm_sz_\d+);[ \t]*$', re.M)
_CB_ROW_SEL = re.compile(r'select\(0(?:\.0|u)?, (\(\*spvDescriptorSet0\.([a-z]+)_c(\d+)\)\._m0)\[(_\d+) \? (_\d+) : 0\](\[[^\]\n]+\]|\.[xyzw]), \4\)')

def bounded_uniform_reads(msl):
    """Eliminate c25 row-bounds checks whose index is statically proven in [0, 4095], returning (msl, {bank: max_bytes})."""
    marker = '_c%d)._m0[' % abi.CBSIZE_BANK
    if marker not in msl or 'select(' not in msl: return msl, {}
    extra = {}
    def body(f):
        src = f[0]
        if marker not in src or 'select(' not in src: return src
        hoisted = {}
        for m in _CB_ROW_HOIST.finditer(src):
            hv, st, row, comp = m.group(1), m.group(2), int(m.group(3)), m.group(4)
            bank = 3 + 4 * row + 'xyzw'.index(comp)
            if 3 <= bank <= 16: hoisted[hv] = (st, bank)
        cmps = {}
        for m in _CB_ROW_CMP.finditer(src):
            bvar, idx, st, row, comp = m.group(1), m.group(2), m.group(3), int(m.group(4)), m.group(5)
            bank = 3 + 4 * row + 'xyzw'.index(comp)
            if 3 <= bank <= 16: cmps[bvar] = (idx, st, bank, None)
        if hoisted:
            for m in _CB_ROW_CMP_H.finditer(src):
                bvar, idx, hv = m.group(1), m.group(2), m.group(3)
                if hv in hoisted:
                    st, bank = hoisted[hv]
                    cmps[bvar] = (idx, st, bank, hv)
        if not cmps: return src
        defs = c1_guard.Definitions(src)
        iv = c1_guard.Interval(defs)
        proven = {}
        for bvar, (idx, st, bank, hv) in cmps.items():
            if bvar not in defs: continue
            lo, hi = iv.expression(idx)
            if lo is not None and hi is not None and 0 <= lo and hi < 4096:
                proven[bvar] = (idx, st, bank, 16 * (hi + 1), hv)
        if not proven: return src
        used = set()
        def repl(m):
            arr, st, bank_s, bvar, idx, comp = m.group(1), m.group(2), m.group(3), m.group(4), m.group(5), m.group(6)
            p = proven.get(bvar)
            if not p or p[0] != idx or p[1] != st or p[2] != int(bank_s): return m.group(0)
            used.add(bvar)
            extra[p[2]] = max(extra.get(p[2], 0), p[3])
            return f'{arr}[{idx}]{comp}'
        out = _CB_ROW_SEL.sub(repl, src)
        if not used: return src
        touched_hv = set()
        for bvar in used:
            if len(re.findall(rf'\b{re.escape(bvar)}\b', out)) == 1:
                out = re.sub(rf'^[ \t]*bool {re.escape(bvar)} = uint\([^\n]+;\n', '', out, count=1, flags=re.M)
                if proven[bvar][4]: touched_hv.add(proven[bvar][4])
        for hv in touched_hv:
            if len(re.findall(rf'\b{re.escape(hv)}\b', out)) == 1:
                out = re.sub(rf'^[ \t]*const uint {re.escape(hv)} = [^\n]+;\n', '', out, count=1, flags=re.M)
        return out
    out = BIT0_BODY.sub(body, msl)
    return (out, extra) if out != msl else (msl, {})

# A game uniform word tested against integer constants, as the translator writes a GLSL switch (Ryujinx's structurizer: one test of the word per case, flags for the fall-throughs,
# the cases nested in each other): bool _5 = as_type<int>((*spvDescriptorSet0.fp_c5)._m0[16].w) != 102. The Metal front end's SimplifyCFG (at -O1 too) folds a chain of blocks
# that each hold only such a test of one value into a switch, whose cases jump into the nested blocks past their joins. Apple's GPU compiler then takes a pixel shader with dozens of
# such switches for hours and tens of gigabytes (applegpu-nt, metal-tt 32023.922): Nintendo Switch Sports Resort's material pixel shader 692008b305ce264f (42 switches) ran past
# 10 minutes and 13 GB alone where it had taken 7 s, and the Mac app's pipeline archive spent 15 hours on four pipelines. The reads were plain since the host pads a short binding
# (select_guards): before that, each read's bounds test sat in the test's block and nothing was folded. Each tested read becomes a volatile load of its word
# (dm_uword), which the front end can neither merge with the next test's nor move out of its block, so no chain is folded; a uniform load per test is less than the bounds test
# each read had then. Only words of the game's uniform slots (c3 and up) tested against a constant more than once: a single test is no chain, and the driver's banks (c0 to c2)
# are left as written, since later rewrites look for their reads (dmsh_entry.vs_base_instance) and the host fills them. Returns the shader unchanged when there are none
_UTEST_READ = r'(u?int)>\((\(\*spvDescriptorSet0\.[a-z]+_c(?:[3-9]|\d\d)\)\._m0\[\d+\])\.([xyzw])\)'   # after as_type<: game slots c3 and up, not the driver's banks
# A literal start lets re skip to casts. The lookbehinds include that consumed prefix, so they still check the characters before the cast; spans and groups stay the same.
# The prefix is written three times, at the start and in both lookbehinds: a change to one is a change to all three (test_shader_rewrites.py UniformMatchScan holds this
# pattern to the one it replaced, match by match)
_UTEST = re.compile(r'as_type<(?:(?<![\w.]as_type<)%s(?= [!=]= -?\d+u?(?![\w.]))|(?<=[!=]= as_type<)%s)' %
                   (_UTEST_READ, _UTEST_READ.replace('(u?int)', '(?P<t2>u?int)').replace(r'(\(\*', r'(?P<r2>\(\*').replace('([xyzw])', '(?P<c2>[xyzw])')))
_UTEST_LEFT = re.compile(r'(?<![\w.])-?\d+u? [!=]= $')
UWORD = ('#ifndef DM_UWORD\n#define DM_UWORD\ntemplate<typename T, int N> static inline __attribute__((always_inline)) T dm_uword(const constant vec<T, N>& v, int i) '
         '{ return ((const volatile constant T*)&v)[i]; }\n#endif\n')
def uniform_tests(msl):
    if 'spvDescriptorSet0' not in msl or 'as_type<' not in msl: return msl
    def parts(m):
        if m.group(1): return m.group(1), m.group(2), m.group(3)
        if not _UTEST_LEFT.search(msl, max(0, m.start() - 16), m.start()): return None   # [!=]= after something other than a constant
        return m.group('t2'), m.group('r2'), m.group('c2')
    found = [(m, p) for m in _UTEST.finditer(msl) for p in [parts(m)] if p]
    tested = collections.Counter(r + c for _, (_, r, c) in found)
    chains = {w for w, n in tested.items() if n > 1}
    if not chains: return msl
    out, at = [], 0
    for m, (t, r, c) in found:
        if r + c not in chains: continue
        out += [msl[at:m.start()], 'as_type<%s>(dm_uword(%s, %d))' % (t, r, 'xyzw'.index(c))]; at = m.end()
    body = ''.join(out) + msl[at:]
    head = re.search(r'^using namespace metal;\n', body, re.M)
    if not head: raise ValueError('uniform tests: no "using namespace metal;" to put dm_uword after')
    return body[:head.end()] + UWORD + body[head.end():]

# Ampere HMMA.16816 with an f16 accumulator (agl's upscaler networks, the NDVE video networks) reaches the MSL as calls of dmsh_hmma16816_f16(lane, block, A0..A3, B0, B1, C0, C1,
# flags, A's LDSM address, A0..A3's offsets, A's row stride, out D1) → D0, the subgroup's 256-word block of the scratch shared memory as the last argument (InstEmitAmpereTensor.AHmma,
# TensorPass, HelperFunctionManager.GenerateHmma16816F16). The translator's body computes D lane by lane from the block; here it becomes simdgroup_matrix code over the same block:
# A row-major (halves 0..255, 16 a row), B transposed (256..383, row n, 16 halves of k, loaded transposed), C / D row-major (384..511, 8 a row). Per HMMA on an M4 Pro: 1.08 ns
# a SIMD-group against 5.4 for the shuffle emulation. TensorPass's flags (constants at each call) let a call skip the block where a matrix is already in the SIMD-group's
# registers: each function that calls the helper holds 8 accumulator slots (acc, two matrices each) and A's four matrices (am) and passes them by reference, so the Metal
# compiler, inlining the helper, keeps them in registers. A chain's accumulator stays in its slot from one call to the next (FlagCSlot / FlagDSlot), a call with the previous
# call's A loads none (FlagAReuse), C = 0 is a multiply (FlagCZero), and A an LDSM read is loaded from shared memory where it read it (FlagADirect: row 0 of matrix i at lane 0's
# row address + offset i, rows stride bytes apart, transposed for .MT88), which leaves the LDSM's own per-lane code unused. That needs the caller's shared memory array: the
# one threadgroup array the calling functions declare besides the scratch, passed as one more argument; with no such array FlagADirect is ignored and A goes through the block.
# Where the LDSM's rows are not strided (agl's NDSR reads their addresses from a table), FlagAGather: each lane copies the 16-byte row whose address it holds into the block,
# where A's register holding that matrix lies, which also leaves the LDSM's per-lane code (four shuffles) unused; on an M4 Pro a chain of such HMMAs took 3.1 ns an HMMA and
# SIMD-group against 6.0, with the same bits (the same array; ignored without it). A that is the D of two earlier calls (a network's next layer, FlagAFromD) is taken from
# the keep slots (dk, 24 pairs) those calls left their D in (FlagDKeep), with no trip through the block; a D used only that way is not written to the registers (FlagDKeepOnly).
# B that is MOVM.MT88 of two registers (FlagBMovm: a layer's activations, transposed for the next) is those registers stored where B goes and loaded without the transpose:
# the same matrix, and the MOVM's per-lane code (two shuffles a lane) goes unused.
# On the NDVE networks of Ocarina of Time's movies (14 dispatches a frame) the frame's compute went from 26.7 to 18.9 ms on an M4 (8 GPU cores)
# (shaders.md, HMMA chains keep their matrices in the SIMD-group)
HMMA_BODY = '''{
    threadgroup uint* s = &%(scr)s[uint(%(blk)s)];
    threadgroup half* h = (threadgroup half*)s;
    const int f = int(%(fl)s), k = ((f >> 8) & 7) * 2, xs = ((f >> 12) & 31) * 2, ys = ((f >> 17) & 31) * 2, ks = ((f >> 22) & 31) * 2;
    const bool areuse = f & 1, cslot = f & 2, dslot = f & 4, czero = f & 8, adirect = %(adirect)s, agather = %(agather)s, afromd = f & 128, dkeep = f & 2048, donly = f & (1 << 27), bmovm = f & (1 << 28);
    const bool btake = bmode >= 0 && (bmode & 1), bfill = bmode >= 0 && !(bmode & 1); const int bk = (bmode >> 1) * 2;
    const bool uses_scratch = !btake || (!areuse && !adirect && !afromd) || (!cslot && !czero);
    uint g = uint(%(lane)s) >> 2, t = uint(%(lane)s) & 3;
    if (!areuse && agather) {
        // The row of LDSM matrix lane / 8 whose address this lane holds, 16 bytes, to where A's register that holds that matrix lies (q: A0..A3, rows 8 (q & 1), words 4 (q >> 1))
        const int m = int(uint(%(lane)s) >> 3), r = int(uint(%(lane)s) & 7);
        const int q = int(%(ao0)s) == m ? 0 : int(%(ao1)s) == m ? 1 : int(%(ao2)s) == m ? 2 : 3;
        threadgroup uint* src = %(shm_words)s + (uint(%(aaddr)s) >> 2); threadgroup uint* dst = s + (r + 8 * (q & 1)) * 8 + 4 * (q >> 1);
        const uint w0 = src[0], w1 = src[1], w2 = src[2], w3 = src[3];
        dst[0] = w0; dst[1] = w1; dst[2] = w2; dst[3] = w3;
    } else if (!areuse && !adirect && !afromd) { s[g * 8 + t] = uint(%(a0)s); s[(g + 8) * 8 + t] = uint(%(a1)s); s[g * 8 + 4 + t] = uint(%(a2)s); s[(g + 8) * 8 + 4 + t] = uint(%(a3)s); }
    if (!btake && bmovm) { s[128 + g * 8 + t] = uint(%(bx0)s); s[128 + g * 8 + 4 + t] = uint(%(bx1)s); }   // B = the matrices before MOVM.MT88 as they lie (loaded untransposed below)
    else if (!btake) { s[128 + g * 8 + t] = uint(%(b0)s); s[128 + g * 8 + 4 + t] = uint(%(b1)s); }
    if (!cslot && !czero) { s[192 + g * 4 + t] = uint(%(acc0)s); s[192 + (g + 8) * 4 + t] = uint(%(acc1)s); }
    if (uses_scratch) simdgroup_barrier(mem_flags::mem_threadgroup);
    if (!areuse && adirect) {
        threadgroup half* x = %(shm_base)s + (int(simd_broadcast(uint(%(aaddr)s), ushort(0))) >> 1);
        const ulong st = ulong(uint(%(astr)s) >> 1); const bool tr = f & 32;
        simdgroup_load(am[0], x + (int(%(ao0)s) >> 1), st, ulong2(0, 0), tr); simdgroup_load(am[1], x + (int(%(ao2)s) >> 1), st, ulong2(0, 0), tr);
        simdgroup_load(am[2], x + (int(%(ao1)s) >> 1), st, ulong2(0, 0), tr); simdgroup_load(am[3], x + (int(%(ao3)s) >> 1), st, ulong2(0, 0), tr);
    } else if (!areuse && afromd) {   // A's rows 0-15 at k 0-7 are call x's D, at k 8-15 call y's
        am[0] = dk[xs]; am[2] = dk[xs + 1]; am[1] = dk[ys]; am[3] = dk[ys + 1];
    } else if (!areuse && agather) {   // each 8 x 8 block holds an LDSM matrix as it lies in memory: transposed for .MT88
        const bool tr = f & 32;
        simdgroup_load(am[0], h, 16, ulong2(0, 0), tr); simdgroup_load(am[1], h + 8, 16, ulong2(0, 0), tr);
        simdgroup_load(am[2], h + 128, 16, ulong2(0, 0), tr); simdgroup_load(am[3], h + 136, 16, ulong2(0, 0), tr);
    } else if (!areuse) {
        simdgroup_load(am[0], h, 16, ulong2(0, 0)); simdgroup_load(am[1], h, 16, ulong2(8, 0)); simdgroup_load(am[2], h, 16, ulong2(0, 8)); simdgroup_load(am[3], h, 16, ulong2(8, 8));
    }
    // C and D in the call's own matrices: a slot is read only for a chain's C (cslot) and written only for its D (dslot). A call outside every chain has slot 0 in its
    // flags (no slot bits); working in acc[0..1] it overwrote the accumulator a chain held there between its two calls (Ocarina of Time's agl_ndsr_vr networks: 2,515 such
    // calls in 30 shaders, dotted rows across fog and light, GitHub issue #1537). The flags are constants at each inlined call, so the copies cost nothing
    // Ampere adds each 8 products to the accumulator and rounds once to f16, k 0-7 then k 8-15 (N_FMA 8 in Khattak and Mikaitis's A100 model, which matches recorded
    // A100 output in 5,000 of 5,000 cases), where simdgroup_half8x8 rounds after every product (2,420 of them). So each block runs in f32 (each product of two halves
    // exact, the sum in order) and its result is rounded to f16 (RNE): an f16 C, the first block's result and D are the only roundings
    // simdgroup_multiply_accumulate takes a float result from half operands and a half C. A lane's thread_elements() are the same two places in a half and a
    // float matrix, so the rounding is two conversions a lane. Rounding through a multiply-accumulate with zero A and B into a half result gives the same bits but
    // made the network twice as slow (NDSR's fa3033d05c0a41d6: 0.59 ms against 0.32 on an M5 Max). dm/gfx/msl/ndve_engine.metal's hmma() rounds the same way
    simdgroup_half8x8 b0, b1, c0, c1;
    simdgroup_float8x8 f0, f1;
    if (btake) { b0 = bm[bk]; b1 = bm[bk + 1]; }
    else { simdgroup_load(b0, h + 256, 16, ulong2(0, 0), !bmovm); simdgroup_load(b1, h + 256, 16, ulong2(8, 0), !bmovm); if (bfill) { bm[bk] = b0; bm[bk + 1] = b1; } }
    if (czero) { c0 = make_filled_simdgroup_matrix<half, 8, 8>(0.0h); c1 = c0; }
    else if (cslot) { c0 = acc[k]; c1 = acc[k + 1]; }
    else { simdgroup_load(c0, h + 384, 8, ulong2(0, 0)); simdgroup_load(c1, h + 384, 8, ulong2(0, 8)); }
    simdgroup_multiply_accumulate(f0, am[0], b0, c0); simdgroup_multiply_accumulate(f1, am[2], b0, c1);
    for (int i = 0; i < 2; i++) { c0.thread_elements()[i] = half(f0.thread_elements()[i]); c1.thread_elements()[i] = half(f1.thread_elements()[i]); }   // the first block's rounding
    simdgroup_multiply_accumulate(f0, am[1], b1, c0); simdgroup_multiply_accumulate(f1, am[3], b1, c1);
    for (int i = 0; i < 2; i++) { c0.thread_elements()[i] = half(f0.thread_elements()[i]); c1.thread_elements()[i] = half(f1.thread_elements()[i]); }
    if (dslot) { acc[k] = c0; acc[k + 1] = c1; if (uses_scratch) simdgroup_barrier(mem_flags::mem_threadgroup); %(d1)s = 0; return 0; }
    if (dkeep) { dk[ks] = c0; dk[ks + 1] = c1; }   // a later call's A (FlagAFromD)
    if (donly) { if (uses_scratch) simdgroup_barrier(mem_flags::mem_threadgroup); %(d1)s = 0; return 0; }
    simdgroup_store(c0, h + 384, 8, ulong2(0, 0)); simdgroup_store(c1, h + 384, 8, ulong2(0, 8));
    simdgroup_barrier(mem_flags::mem_threadgroup);
    uint d0 = s[192 + g * 4 + t], d1 = s[192 + (g + 8) * 4 + t];
    simdgroup_barrier(mem_flags::mem_threadgroup);
    %(d1)s = as_type<%(dt)s>(d1);
    return as_type<%(rt)s>(d0);
}'''

HMMA_ARGS = ['lane', 'blk', 'a0', 'a1', 'a2', 'a3', 'b0', 'b1', 'acc0', 'acc1', 'fl', 'aaddr', 'ao0', 'ao1', 'ao2', 'ao3', 'astr', 'bx0', 'bx1', 'd1']

HMMA_CALL_HEAD = re.compile(r'\bdmsh_hmma16816_f16\(')

TG_ARRAY = re.compile(r'^[ \t]+threadgroup (spvUnsafeArray<uint, \d+>) (\w+);[ \t]*$', re.M)

def split_params(text):   # commas inside template arguments (spvUnsafeArray<uint, N>) or nested calls do not separate parameters
    params, depth, cur = [], 0, ''
    for ch in text + ',':
        depth += {'<': 1, '>': -1, '(': 1, ')': -1}.get(ch, 0)
        if ch == ',' and depth == 0: params.append(cur.strip()); cur = ''
        else: cur += ch
    return params


def _iter_hmma_calls(msl):
    """Yield (start, end, args_text) for every balanced dmsh_hmma16816_f16(...) call in msl."""
    for m in HMMA_CALL_HEAD.finditer(msl):
        end = dmsh_side._close(msl, m.end(), '(', ')')
        if end < 0: raise ValueError('dmsh_hmma16816_f16: unclosed call')
        yield m.start(), end, msl[m.end():end - 1]

BRACE = re.compile(r'[{}]')

FUNC_OPEN = re.compile(r'(?=\n\{\n)')   # where a line holding only a brace starts, overlapping ones included

def block_end(src, start):   # the index of the brace closing the block opened at src[start] (start itself when it is no brace); the regular expression steps from brace to brace
    if start < len(src) and src[start] not in '{}': return start
    depth = 0
    for b in BRACE.finditer(src, start):
        depth += 1 if b.group() == '{' else -1
        if depth == 0: return b.start()
    raise ValueError('dmsh_hmma16816_f16: block not closed')

# Compute loop containment, based on uncraftablexd / FifteenPen's #2254 and computerguy526 / uncraftablexd's #2709. A platform workaround, not the runaway's cause's fix:
# committed GPU work can survive process exit and wedge the Mac (#2664). The per-function budget also counts nested and consecutive loops; legitimate work can exhaust it.
# Only compute is guarded. A GPU-written abort word shortens the submission's other loops; CPU writes to a running kernel were unreliable. Helpers carry the same state, but
# have their own function budget. A loop containing an execution barrier (also through calls) has a fresh private budget, only raises the abort, and never reads it:
# differing work before or inside it must not make threads leave its barriers on different iterations. Cap hits record a loop site separately
# for each kernel, so a kernel shortened by another's abort is not blamed. Source sites are written into the reflection; the host reports hits after completion, once per kernel.
LOOP_CAP = 1 << 18
LOOP_ABORT_EVERY = 1024
_LOOP = re.compile(r'\b(for|while)\s*\(')
_LOOP_COMMENT = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', re.S)


# Single-level loops in main0 whose total iteration count is statically proven < LOOP_ABORT_EVERY (1024):
# dm_lg_go can never reach either the first abort poll (1024) or LOOP_CAP (262144), so the guard is dead code whose noinline dm_lg_read_abort call otherwise adds
# stack-spill code and register pressure inside hot tiled-lighting / filter loops (FFVII Remake 082b30ac1520b3b5: min(count, 64u)).
# Recognizes SPIRV-Cross `do { ... } while (true);` (break on >=, >, or negated <, <=), counted `do { ... } while (cond);`, and counted `for` loops.
_SHORT_EXIT = re.compile(r'^if \((!?)(_\d+)\)\s*\{\s*(?:break;|(_\d+) = true;\s*if \(\3\)\s*\{\s*break;\s*\})\s*\}$')
_SHORT_CMP = re.compile(r'^bool (_\d+) = (?:uint\((_\d+)\)|(_\d+)) ([<>]=?) (?:uint\((_\d+)\)|(_\d+|\d+u?));$')
_SHORT_COND = re.compile(r'^(?:uint\((_\d+)\)|(_\d+)) (<=?) (?:uint\((_\d+)\)|(_\d+|\d+u?))$')
_SHORT_INC = re.compile(r'^(?:u?int) (_\d+) = (_\d+) \+ (\d+)u?;$')
_SHORT_COPY = re.compile(r'^(?:u?int) (_\d+) = (_\d+);$')
_SHORT_ASSIGN = re.compile(r'^(_\d+) = (_\d+);$')
_SHORT_FOR_INIT = re.compile(r'^(?:u?int)\s+([A-Za-z_]\w*)\s*=\s*(\d+)u?$')
_SHORT_FOR_COND = re.compile(r'^(?:uint\(([A-Za-z_]\w*)\)|([A-Za-z_]\w*))\s*(<=?)\s*(?:uint\(([^()\s]+)\)|(\S+))$')
_SHORT_FOR_STEP = re.compile(r'^(?:\+\+([A-Za-z_]\w*)|([A-Za-z_]\w*)\+\+|([A-Za-z_]\w*)\s*\+=\s*(\d+)u?)$')

def _loop_top_stmts(inside):
    """Split a `{ ... }` loop body into top-level statements/blocks (brace depth 0 inside the outer braces)."""
    assert inside.startswith('{') and inside.endswith('}')
    s = inside[1:-1]
    out, i, n = [], 0, len(s)
    while i < n:
        while i < n and s[i].isspace(): i += 1
        if i >= n: break
        start = i; depth = 0
        while i < n:
            c = s[i]
            if c == '{': depth += 1; i += 1
            elif c == '}':
                depth -= 1; i += 1
                if depth == 0: out.append(s[start:i].strip()); break
            elif c == ';' and depth == 0:
                i += 1; out.append(s[start:i].strip()); break
            else:
                i += 1
    return out

def _check_do_iv(body, begin, inside, iv, step):
    """Verify `iv` is initialized once to a small literal before `begin` and modified nowhere else in `inside`; return c0 or None."""
    if step < 1 or step > LOOP_ABORT_EVERY: return None
    if len(re.findall(rf'\b{re.escape(iv)}\b[ \t]*(?:<<|>>|[-+*/%&|^])?=(?!=)', inside)) != 1: return None
    if re.search(rf'(?:\+\+|--)[ \t]*{re.escape(iv)}\b|\b{re.escape(iv)}[ \t]*(?:\+\+|--)|&[ \t]*{re.escape(iv)}\b', inside): return None
    before = body[:begin]
    inits = list(re.finditer(rf'\b(?:u?int)[ \t]+{re.escape(iv)}[ \t]*=[ \t]*(\d+)u?;', before))
    if len(inits) != 1: return None
    if re.search(rf'\b{re.escape(iv)}\b[ \t]*(?:<<|>>|[-+*/%&|^])?=(?!=)', before[inits[0].end():]): return None
    c0 = int(inits[0][1])
    return c0 if c0 < LOOP_ABORT_EVERY else None

def _short_loop_bound(body, begin, inside, iv_eval, loop_cond='true'):
    """Proven max iterations (< LOOP_ABORT_EVERY) of a top-level `do { ... } while (loop_cond);` loop in main0, or None."""
    if _LOOP.search(inside) or re.search(r'\b(?:continue|goto)\b', inside): return None
    stmts = _loop_top_stmts(inside)
    decls = {}   # var -> (kind, rhs, idx)
    assigns = {}   # var -> (rhs, idx)
    exits = []
    for idx, st in enumerate(stmts):
        if m := _SHORT_EXIT.fullmatch(st): exits.append((bool(m[1]), m[2], idx))
        elif m := _SHORT_CMP.fullmatch(st): decls[m[1]] = ('cmp', (m[2] or m[3], m[4], m[5] or m[6]), idx)
        elif m := _SHORT_INC.fullmatch(st): decls[m[1]] = ('inc', (m[2], int(m[3])), idx)
        elif m := _SHORT_COPY.fullmatch(st): decls[m[1]] = ('copy', m[2], idx)
        elif m := _SHORT_ASSIGN.fullmatch(st): assigns[m[1]] = (m[2], idx)
    checks = []   # (next_v, exit_op_gt, bound, min_idx) where exit_op_gt: True for `>` (continue on `<=`), False for `>=` (continue on `<`)
    if loop_cond == 'true':
        for neg, cond, eidx in exits:
            c = decls.get(cond)
            if not c or c[0] != 'cmp' or c[2] >= eidx: continue
            next_v, op, bound = c[1]
            if not neg and op in ('>=', '>'): checks.append((next_v, op == '>', bound, c[2]))
            elif neg and op in ('<', '<='): checks.append((next_v, op == '<=', bound, c[2]))
    else:
        cm = _SHORT_COND.fullmatch(loop_cond)
        if cm:
            checks.append((cm[1] or cm[2], cm[3] == '<=', cm[4] or cm[5], len(stmts)))
        elif re.fullmatch(r'_\d+', loop_cond) and loop_cond in decls and decls[loop_cond][0] == 'cmp':
            next_v, op, bound = decls[loop_cond][1]
            if op in ('<', '<='): checks.append((next_v, op == '<=', bound, decls[loop_cond][2]))
    for next_v, gt, bound, cmp_idx in checks:
        # Handle either `while (next_v < bound)` (next_v is the incremented temp) or `while (iv < bound)` (next_v is iv itself after `iv = inc_v`)
        inc_v = assigns[next_v][0] if (next_v in assigns and next_v not in decls) else next_v
        inc = decls.get(inc_v)
        if not inc or inc[0] != 'inc' or inc[2] >= cmp_idx: continue
        cur_v, step = inc[1]
        cp = decls.get(cur_v)
        iv = cp[1] if (cp and cp[0] == 'copy' and cp[2] < inc[2]) else cur_v
        asg = assigns.get(iv)
        if not asg or asg[0] != inc_v: continue
        if next_v != inc_v and asg[1] >= cmp_idx: continue   # `iv` compared before `iv = inc_v` reads the pre-increment value (+1 iteration)
        c0 = _check_do_iv(body, begin, inside, iv, step)
        if c0 is None: continue
        lo, hi = iv_eval.expression(bound)
        if lo is None or hi is None or lo < 0 or hi >= LOOP_ABORT_EVERY: continue
        span = (hi + (1 if gt else 0)) - c0
        iters = max(1, (span + step - 1) // step) if span > 0 else 1
        if iters < LOOP_ABORT_EVERY: return iters
    return None

def _short_for_bound(header, inside, iv_eval):
    """Proven max iterations (< LOOP_ABORT_EVERY) of a top-level counted `for (T iv = c0; iv < bound; iv += k)` loop in main0, or None."""
    if _LOOP.search(inside) or re.search(r'\b(?:continue|goto)\b', inside): return None
    parts = [p.strip() for p in header.split(';')]
    if len(parts) != 3: return None
    mi = _SHORT_FOR_INIT.fullmatch(parts[0])
    mc = _SHORT_FOR_COND.fullmatch(parts[1])
    ms = _SHORT_FOR_STEP.fullmatch(parts[2])
    if not (mi and mc and ms): return None
    iv, c0 = mi[1], int(mi[2])
    if (mc[1] or mc[2]) != iv or (ms[1] or ms[2] or ms[3]) != iv: return None
    step = int(ms[4]) if ms[4] else 1
    if c0 >= LOOP_ABORT_EVERY or step < 1 or step > LOOP_ABORT_EVERY: return None
    if re.search(rf'\b{re.escape(iv)}\b[ \t]*(?:<<|>>|[-+*/%&|^])?=(?!=)|(?:\+\+|--)[ \t]*{re.escape(iv)}\b|\b{re.escape(iv)}[ \t]*(?:\+\+|--)|&[ \t]*{re.escape(iv)}\b', inside):
        return None
    bound = mc[4] or mc[5]
    lo, hi = iv_eval.expression(bound)
    if lo is None or hi is None or lo < 0 or hi >= LOOP_ABORT_EVERY: return None
    span = (hi + (1 if mc[3] == '<=' else 0)) - c0
    iters = (span + step - 1) // step if span > 0 else 0
    return max(1, iters) if iters < LOOP_ABORT_EVERY else None

def compute_loops(msl):
    """(MSL, loop sites): cap compute entry functions and their reachable helpers, carrying the submission's abort and kernel's hit record through callers.
    SPIRV-Cross's function braces stand alone; loop bodies may be compact (the chain's matrix helpers). Other stages and loop-free compute shaders are unchanged."""
    if not re.search(r'^kernel\s+void\s+main0\s*\(', msl, re.M): return msl, []
    fns = []
    for m in FUNC_OPEN.finditer(msl):
        close = m.start() - 1
        if close < 0 or msl[close] != ')': continue
        depth, op = 1, close
        while depth and op:
            op -= 1; depth += (msl[op] == ')') - (msl[op] == '(')
        name = re.search(r'(\w+)\s*$', msl[:op])
        if not name: continue
        start = msl.rfind('\n', 0, op) + 1
        body = m.end() + 2
        end = block_end(msl, body - 1)
        fns.append((name[1], start, op, close, body, end))
    names = {f[0] for f in fns}
    calls = {n: set() for n in names}
    bodies = {n: '' for n in names}
    def code(text): return _LOOP_COMMENT.sub(lambda m: re.sub(r'[^\n]', ' ', m[0]), text)
    for n, _, _, _, b, e in fns: bodies[n] += code(msl[b:e])
    def uses(text, n): return re.search(rf'\b{re.escape(n)}\s*(?:<[^;\n()]*>)?\s*\(', text)
    for n in names: calls[n] = {c for c in names if uses(bodies[n], c)}
    def grow(seed, edges):
        found = set(seed)
        while True:
            more = {n for n in names if edges(n, found)} - found
            if not more: return found
            found |= more
    reach = grow({'main0'}, lambda n, s: any(n in calls[c] for c in s))
    loops = {n for n in reach if _LOOP.search(bodies[n])}
    guarded = grow(loops, lambda n, s: bool(calls[n] & s)) & reach
    if not loops: return msl, []
    if re.search(rf'\[\[buffer\({abi.LOOP_SLOT}\)\]\]', msl): raise ValueError(f'compute buffer {abi.LOOP_SLOT} is taken')
    barriers = grow({n for n in names if re.search(r'\b(?:threadgroup|simdgroup)_barrier\s*\(', bodies[n])}, lambda n, s: bool(calls[n] & s))
    # Skip main0 loops proven to execute < LOOP_ABORT_EVERY iterations total when no helper has loops (so dm_lg can never reach an abort poll or LOOP_CAP).
    main_only = loops == {'main0'}
    edits, sites = [], []
    def call_edits(text):
        out = []
        for c in guarded:
            for call in re.finditer(rf'\b{re.escape(c)}\s*(?:<[^;\n()]*>)?\s*\(', code(text)):
                tail = dmsh_side._close(text, call.end(), '(', ')')
                if tail < 0: raise ValueError(f'loop containment: unclosed call to {c}')
                out.append((tail - 1, (', ' if text[call.end():tail - 1].strip() else '') + 'dm_loop'))
        return out
    for n, _, op, close, b, e in fns:
        if n not in guarded: continue
        body, conditions = msl[b:e], []
        masked = code(body)
        fn_loops = []
        for loop in _LOOP.finditer(masked):
            lclose = dmsh_side._close(masked, loop.end(), '(', ')') - 1
            if lclose < 0: raise ValueError(f'loop containment: unclosed condition in {n}')
            lo, hi = loop.end(), lclose
            if loop[1] == 'for':
                semis = [m.start() for m in re.finditer(';', masked[lo:hi])]
                if len(semis) != 2: raise ValueError(f'loop containment: unknown loop in {n}')
                lo, hi = lo + semis[0] + 1, lo + semis[1]
            after = lclose + 1
            while after < len(masked) and masked[after].isspace(): after += 1
            before = masked[:loop.start()].rstrip()
            begin = loop.start()
            is_do = False
            if loop[1] == 'while' and after < len(masked) and masked[after] == ';' and before.endswith('}'):
                # A do/while: locate its body backwards, including any nested blocks.
                depth, start = 1, len(before) - 1
                while depth and start:
                    start -= 1; depth += (masked[start] == '}') - (masked[start] == '{')
                do = re.search(r'\bdo\s*$', masked[:start])
                if not do: raise ValueError(f'loop containment: no do in {n}')
                begin, end = do.start(), after + 1
                inside = masked[start:len(before)]
                is_do = True
            elif after < len(masked) and masked[after] == '{':
                end = block_end(masked, after) + 1
                inside = masked[after:end]
            else:
                end = masked.find(';', after)
                if end < 0: raise ValueError(f'loop containment: no loop body in {n}')
                inside = masked[after:end]
                end += 1
            fn_loops.append((loop, lclose, lo, hi, begin, end, inside, is_do))
        skip_loops = set()
        if n == 'main0' and fn_loops:
            iv_eval = c1_guard.Interval(c1_guard.Definitions(masked))
            total_short = 0
            for idx, (loop, lclose, lo, hi, begin, end, inside, is_do) in enumerate(fn_loops):
                nested = any(ob < begin and end < oe for _, _, _, _, ob, oe, _, _ in fn_loops)
                if nested: continue
                context = masked[loop.end():lclose] + inside
                if any(uses(context, c) for c in names): continue
                out_cond = body[lo:hi].strip() or 'true'
                if is_do:
                    bound = _short_loop_bound(masked, begin, inside, iv_eval, out_cond)
                elif loop[1] == 'for' and inside.startswith('{'):
                    bound = _short_for_bound(masked[loop.end():lclose], inside, iv_eval)
                else:
                    bound = None
                if bound is not None and total_short + bound < LOOP_ABORT_EVERY:
                    total_short += bound
                    skip_loops.add(idx)
            if main_only and len(skip_loops) == len(fn_loops):
                return msl, []
        param = 'device dm_loop_state& dm_loop' + (f' [[buffer({abi.LOOP_SLOT})]]' if n == 'main0' else '')
        edits.append((close, close, (', ' if msl[op + 1:close].strip() else '') + param))
        if n in loops and len(skip_loops) < len(fn_loops): edits.append((b, b, '\n    uint dm_lg = 0u;'))
        for idx, (loop, lclose, lo, hi, begin, end, inside, _) in enumerate(fn_loops):
            if idx in skip_loops: continue
            context = masked[loop.end():lclose] + inside
            barrier = bool(re.search(r'\b(?:threadgroup|simdgroup)_barrier\s*\(', context)) or any(uses(context, c) for c in barriers)
            site = len(sites) + 1
            sites.append({'site': site, 'function': n, 'line': msl.count('\n', 0, b + loop.start()) + 1, 'barrier': barrier})
            counter = f'dm_lg_b{site}' if barrier else 'dm_lg'
            if barrier:
                edits.extend(((b + begin, b + begin, f'{{ uint {counter} = 0u; '), (b + end, b + end, ' }')))
            check = f'dm_lg_{"cap" if barrier else "go"}({counter}, dm_loop, {site}u)'
            out = body[lo:hi].strip() or 'true'
            for at, text in sorted(call_edits(out), reverse=True): out = out[:at] + text + out[at:]
            edits.append((b + lo, b + hi, f'({out}) && {check} /* dm_loop_site {site}: {n} */'))
            conditions.append((lo, hi))
        # Calls inside conditions were rewritten with their condition; the remaining calls include loop-free wrappers and nested calls in ordinary statements.
        for at, text in call_edits(body):
            if not any(lo <= at <= hi for lo, hi in conditions): edits.append((b + at, b + at, text))
    for a, b, text in sorted(edits, reverse=True): msl = msl[:a] + text + msl[b:]
    head = re.search(r'^using namespace metal;\s*\n', msl, re.M)
    if not head: raise ValueError('loop containment: no metal namespace')
    helper = f'''
struct dm_loop_state
{{
    device atomic_uint* abort;
    atomic_uint hit;
}};
static inline __attribute__((always_inline)) bool dm_lg_cap(thread uint& n, device dm_loop_state& s, uint site)
{{
    if (__builtin_expect(++n < {LOOP_CAP}u, 1)) return true;
    if (n == {LOOP_CAP}u)
    {{
        atomic_fetch_min_explicit(&s.hit, site, memory_order_relaxed);
        atomic_store_explicit(s.abort, 1u, memory_order_relaxed);
    }}
    return false;
}}
// Metal 32023.922 on the M6 can generate a quadratic slowdown when an inline atomic
// load shares a loop with device writes, even before the first poll.
static __attribute__((noinline)) uint dm_lg_read_abort(device atomic_uint* abort)
{{
    return atomic_load_explicit(abort, memory_order_relaxed);
}}
static inline __attribute__((always_inline)) bool dm_lg_go(thread uint& n, device dm_loop_state& s, uint site)
{{
    if (__builtin_expect(!dm_lg_cap(n, s, site), 0)) return false;
    return (n & {LOOP_ABORT_EVERY - 1}u) != 0u || dm_lg_read_abort(s.abort) == 0u;
}}
'''
    return msl[:head.end()] + helper + msl[head.end():], sites

# B kept in the SIMD-group (hmma_bslots). The lanes hold B in registers and the matrix hardware fills its matrices only from memory: a lane writing its elements through
# thread_elements() from SIMD shuffles (the 8x8 lane layout measured on an M6: lane l holds row (l/16)*4 + (l/2)%4, columns 2(l%2) + 4((l/8)%2) and the next) took a chain of
# calls 1.716 ms against 1.448 through the scratch, and every operand that way 8.9 ms. So B's trip through the block (2 stores, a barrier, 2 loads) cannot get cheaper; it can only
# be left out where it repeats. B's trip is a fifth of a chain whose A and C stay in the SIMD-group (1.147 ms with none, 24 threadgroups of 4 SIMD-groups, as these networks run)
HMMA_COPY = re.compile(r'(?:as_type<\w+>|int|uint|float|half|short|ushort)?\((\w+)\)|(\w+)')

_HMMA_CAST = re.compile(r'^(?:as_type<\w+>|int|uint|float|half|short|ushort)\(')
_HMMA_IDENT = re.compile(r'^[A-Za-z_]\w*$')
_HMMA_CBUF_LOAD = re.compile(r'^\(\*spvDescriptorSet0\.[a-z]+_c\d+\)\._m0\[\d+\](?:\.[xyzw]|\[\d+\])$')
_HMMA_INT_LIT = re.compile(r'^-?(?:0x[0-9a-fA-F]+|\d+)u?$')
_HMMA_FLAG_EXPR = re.compile(r'^[0-9xXa-fA-FuU \t|&<>()+^-]+$')

HMMA_DECL = re.compile(r'^[ \t]*(?:const[ \t]+)?[A-Za-z_]\w*(?:<[^<>;]*>)?[ \t]+(\w+)[ \t]*=[ \t]*([^;\n]+);', re.M)

HMMA_WRITE = re.compile(r'\b(\w+)[ \t]*(?:<<|>>|[-+*/%&|^])?=(?!=)|\+\+[ \t]*(\w+)|\b(\w+)[ \t]*\+\+|--[ \t]*(\w+)|\b(\w+)[ \t]*--|&[ \t]*(\w+)')


def _unwrap_hmma_casts(expr):
    """Peel balanced outer parentheses and scalar cast wrappers (as_type<T>(...), int(...), uint(...), float(...), ...)."""
    s = expr.strip()
    for _ in range(16):
        if s.startswith('(') and s.endswith(')') and dmsh_side._close(s, 1, '(', ')') == len(s):
            s = s[1:-1].strip()
            continue
        m = _HMMA_CAST.match(s)
        if m and s.endswith(')') and dmsh_side._close(s, m.end(), '(', ')') == len(s):
            s = s[m.end():-1].strip()
            continue
        break
    return s


def hmma_bslots(msl, open_at, end, fcalls, writers):
    """The calls of one function (open_at, end: its braces; fcalls: (call_start, arguments) in text order) → {call start: slot * 2 (keeps its B) or slot * 2 + 1 (takes it)}.
    Two calls have the same B when their B arguments resolve through single-write copies / nested scalar casts down to the same top-level variable, the same
    dispatch-immutable constant-buffer word read, or the same integer literal. Calls with FlagBMovm (bit 28) key on (bx0, bx1) separately from raw (b0, b1).
    A variable a call writes (an out argument: the helper's D1, an argument of a function with a non-const thread reference, one whose address is taken) is
    written more than once by that count. The first call of a B that stands at the function's top level keeps its two matrices in a slot, and the calls of that B
    after it in the text take them: a statement at the top level runs before everything written after it"""
    body = msl[open_at:end]
    writes = collections.Counter(next(g for g in w.groups() if g) for w in HMMA_WRITE.finditer(body))
    for _, args in fcalls: writes[args[HMMA_ARGS.index('d1')]] += 1
    for name in writers:
        for w in re.finditer(r'\b%s\(' % name, body):
            paren_depth, j = 1, w.end()
            while paren_depth and j < len(body): paren_depth += {'(': 1, ')': -1}.get(body[j], 0); j += 1
            writes.update(re.findall(r'\b[A-Za-z_]\w*\b', body[w.end():j]))
    braces = [(b.start() + open_at, 1 if b.group() == '{' else -1) for b in BRACE.finditer(body)]
    at, depth_after = [p for p, _ in braces], list(itertools.accumulate(d for _, d in braces))
    def depth(pos): k = bisect.bisect_left(at, pos) - 1; return depth_after[k] if k >= 0 else 0   # 1: the function's top level
    decls = {}
    for d in HMMA_DECL.finditer(body): decls.setdefault(d.group(1), (d.group(2).strip(), d.start(1) + open_at))

    def resolve_const_int(expr):
        cur = _unwrap_hmma_casts(expr)
        for _ in range(32):
            if _HMMA_INT_LIT.fullmatch(cur):
                return int(cur.rstrip('uU'), 0)
            if _HMMA_FLAG_EXPR.fullmatch(cur) and re.search(r'\d', cur):
                try: return int(eval(re.sub(r'(\d+)[uU]\b', r'\1', cur), {'__builtins__': {}}, {}))
                except Exception: return None
            if not _HMMA_IDENT.fullmatch(cur) or writes[cur] != 1 or cur not in decls:
                return None
            cur = _unwrap_hmma_casts(decls[cur][0])
        return None

    def canon(expr):
        cur = expr.strip()
        for _ in range(64):
            inner = _unwrap_hmma_casts(cur)
            if _HMMA_CBUF_LOAD.fullmatch(inner):
                return ('cbuf', re.sub(r'\s+', '', cur))
            if _HMMA_INT_LIT.fullmatch(inner):
                return ('lit', int(inner.rstrip('uU'), 0))
            if not _HMMA_IDENT.fullmatch(inner):
                return None
            name = inner
            if writes[name] != 1 or name not in decls:
                return None
            init, pos = decls[name]
            next_inner = _unwrap_hmma_casts(init)
            if _HMMA_CBUF_LOAD.fullmatch(next_inner):
                return ('cbuf', re.sub(r'\s+', '', init))
            if _HMMA_INT_LIT.fullmatch(next_inner):
                return ('lit', int(next_inner.rstrip('uU'), 0))
            if _HMMA_IDENT.fullmatch(next_inner):
                cur = next_inner
                continue
            return ('var', name) if depth(pos) == 1 else None
        return None

    by_b = collections.defaultdict(list)
    for c_start, args in fcalls:
        fl_val = resolve_const_int(args[HMMA_ARGS.index('fl')])
        if fl_val is None:
            continue
        if fl_val & (1 << 28):
            k = ('movm', canon(args[HMMA_ARGS.index('bx0')]), canon(args[HMMA_ARGS.index('bx1')]))
        else:
            k = ('raw', canon(args[HMMA_ARGS.index('b0')]), canon(args[HMMA_ARGS.index('b1')]))
        if None not in k: by_b[k].append(c_start)
    modes, slot = {}, 0
    for starts in by_b.values():
        first = next((i for i, st in enumerate(starts) if depth(st) == 1), None)
        if first is None or first == len(starts) - 1: continue
        modes[starts[first]] = slot * 2
        modes.update((st, slot * 2 + 1) for st in starts[first + 1:])
        slot += 1
    return modes

def hmma_msl(msl):
    m = re.search(r'\n(\w+) dmsh_hmma16816_f16\(([^)]*)\)\n\{', msl)
    if not m: return msl
    params = split_params(m.group(2))
    scr = [x for x in params if x.startswith('threadgroup ')]
    plain = [x for x in params if not x.startswith('threadgroup ')]
    if len(scr) != 1 or len(plain) != len(HMMA_ARGS): raise ValueError('dmsh_hmma16816_f16: unexpected parameters ' + m.group(2)[:200])
    def group1(pattern, text, how=re.search):   # the first group of a match the helper's signature must have
        found = how(pattern, text)
        if not found: raise ValueError('dmsh_hmma16816_f16: unexpected parameter ' + text[:100])
        return found.group(1)
    name = lambda x: group1(r'(\w+)$', x)
    v = dict(zip(HMMA_ARGS, [name(x) for x in plain]), scr=name(scr[0]), dt=group1(r'thread (\w+)&', plain[-1], re.match), rt=m.group(1))
    body_end = block_end(msl, m.end() - 1)
    # The calls, and the functions they are in: where each opens its body (a brace at the start of a line), and the shared memory array it declares besides the scratch.
    # A function's opening and end are found once (opens, ends): a network's function holds hundreds of calls in up to 1.8 MB of MSL, and a scan per call took Ocarina of Time's 71 HMMA
    # shaders 578 s of one core. A call's function opens at the last line holding only a brace that ends before the call (overlapping ones included, as rfind would find them)
    opens = [o.start() for o in FUNC_OPEN.finditer(msl)]
    calls, callers, ends = [], {}, {}
    for c_start, c_end, c_args in _iter_hmma_calls(msl):
        if m.start() <= c_start <= body_end: continue
        k = bisect.bisect_right(opens, c_start - 3) - 1
        open_at = opens[k] + 1 if k >= 0 else 0
        if open_at > 0 and open_at not in ends: ends[open_at] = block_end(msl, open_at)
        if open_at <= 0 or ends[open_at] < c_start: raise ValueError('dmsh_hmma16816_f16: a call outside a function body')
        if open_at not in callers:
            scratch = split_params(c_args)[-1]
            arrays = [(t, n) for t, n in TG_ARRAY.findall(msl, open_at, ends[open_at]) if n != scratch]
            callers[open_at] = arrays[0] if len(arrays) == 1 else None
        calls.append((c_start, c_end, c_args, open_at))
    if not calls: return msl
    shared = set(callers.values())
    direct = len(shared) == 1 and None not in shared
    writers = {f.group(1) for f in re.finditer(r'\b(\w+)\(([^()]*)\)\s*\{', msl) if re.search(r'\bthread (?!const\b)[\w<>, ]+&', f.group(2)) and f.group(1) != 'dmsh_hmma16816_f16'}
    modes = {}
    for open_at in callers:
        modes.update(hmma_bslots(msl, open_at, ends[open_at], [(cs, split_params(ca)) for cs, _, ca, o in calls if o == open_at], writers))
    nb = max([2] + [(v // 2 + 1) * 2 for v in modes.values()])
    extra = (', thread simdgroup_half8x8 (&acc)[16], thread simdgroup_half8x8 (&am)[4], thread simdgroup_half8x8 (&bm)[%d], thread simdgroup_half8x8 (&dk)[48], const int bmode' % nb
             + (', threadgroup %s& dm_shm' % next(iter(shared))[0] if direct else ''))
    v.update(adirect='(f & 16) != 0' if direct else 'false', agather='(f & 64) != 0' if direct else 'false',
             shm_base='(threadgroup half*)&dm_shm[0]' if direct else '(threadgroup half*)nullptr', shm_words='(threadgroup uint*)&dm_shm[0]' if direct else '(threadgroup uint*)nullptr')
    # Edits of the original text, applied from its end: the helper itself, each call's added arguments (the caller's matrices and shared memory), each caller's matrices
    edits = [(m.start(), body_end + 1, '\n%s dmsh_hmma16816_f16(%s%s)\n%s' % (m.group(1), m.group(2), extra, HMMA_BODY % v))]   # spirv-cross has it inlined (always_inline, the line before)
    edits += [(c_end - 1, c_end - 1, ', dm_acc, dm_am, dm_bm, dm_dk, %d' % modes.get(c_start, -1) + (', ' + callers[open_at][1] if direct else '')) for c_start, c_end, _, open_at in calls]
    edits += [(open_at + 2, open_at + 2, '    simdgroup_half8x8 dm_acc[16], dm_am[4], dm_bm[%d], dm_dk[48];\n' % nb) for open_at in callers]
    for a, b, text in sorted(edits, key=lambda e: e[0], reverse=True):
        msl = msl[:a] + text + msl[b:]
    return msl

# A store only the very first invocation of a dispatch makes (a compute shader's preamble: `if (-local.x == workgroup.x << log2(local size)) buffer[k] = value`). Hoian_Proc in Splatoon Raiders resets its append counter
# that way, with the other invocations adding to the counter at their end, hundreds of instructions later. On the Switch the first workgroup starts ahead of them. Apple's GPUs start workgroups in no order: a workgroup that had appended before
# the reset lost its plants to the next one's, a different few each frame, and they flickered. So the store leaves the shader and the host makes it, in order, before the dispatch (the reflection's first_store, nvn_mtl.m). Only this exact
# condition counts: it holds for one invocation of a dispatch with a flat local size. The stores may come one guarded block at a time, and a value may be a local set under the same guard, as in
# Mario Kart World's scenery lists (2ce9071c2f22d74f, 5fea9b7ddb30e8a8: `int a = -local; if (first) a = 1; int b = a; if (first) x[0] = 0; if (first) x[2] = b; ...`): the race took a different
# block of trees out of the list at each rebuild. A guarded store left over that is not understood leaves the whole shader as it is. Returns the shader and [(storage binding's MSL name, word, value)]
FIRST_STORE = re.compile(r'float (\w+) = as_type<float>\(gl_WorkGroupID\.x\);\s*float (\w+) = as_type<float>\(gl_LocalInvocationID\.x\);\s*int (\w+) = as_type<int>\(\1\) << (\d+);\s*'
                         r'int (\w+) = ~as_type<int>\(\2\);\s*int (\w+) = \5 \+ 1;\s*bool (\w+) = \6 != \3;\s*')

# A local size with rows: the same test on y and x, and workgroup z zero (Mario Kart World's 0823b08c2027a38d, local size 8x8)
FIRST_STORE_2D = re.compile(r'float (\w+) = as_type<float>\(gl_WorkGroupID\.y\);\s*float (\w+) = as_type<float>\(gl_LocalInvocationID\.y\);\s*float (\w+) = as_type<float>\(gl_LocalInvocationID\.x\);\s*'
                            r'float (\w+) = as_type<float>\(gl_WorkGroupID\.x\);\s*float (\w+) = as_type<float>\(gl_WorkGroupID\.z\);\s*'
                            r'int (\w+) = as_type<int>\(\1\) << (\d+);\s*int (\w+) = ~as_type<int>\(\2\);\s*int (\w+) = \8 \+ 1;\s*bool (\w+) = \9 != \6;\s*'
                            r'int (\w+) = as_type<int>\(\4\) << (\d+);\s*int (\w+) = ~as_type<int>\(\3\);\s*int (\w+) = \13 \+ 1;\s*bool (\w+) = \14 == \11;\s*'
                            r'bool (\w+) = !\10;\s*bool (\w+) = \15 && \16;\s*bool (\w+) = (?:as_type<int>\(\5\) == 0|0 == as_type<int>\(\5\));\s*bool (\w+) = \18 && \17;\s*(?:bool (\w+) = !\19;\s*)?')

def first_store(msl, local):
    if not local or local[2:] != [1]: return msl, []
    m = FIRST_STORE.search(msl)
    if m:
        if local[1] != 1 or 1 << int(m.group(4)) != local[0]: return msl, []
        guard = r'!' + re.escape(m.group(7))
    else:
        m = FIRST_STORE_2D.search(msl)
        if not m or 1 << int(m.group(7)) != local[1] or 1 << int(m.group(12)) != local[0]: return msl, []
        guard = r'!' + re.escape(m.group(20)) if m.group(20) else re.escape(m.group(19))
    held = re.compile(r'int (\w+) = \w+;\s*if \(%s\)\s*\{\s*\1 = (\d+);\s*\}\s*int (\w+) = \1;\s*' % guard)   # a local that holds a constant in the first invocation
    block = re.compile(r'if \(%s\)\s*\{\s*((?:\(\*\w+\.\w+\)\._m0\[\d+\] = (?:\d+u|uint\(\w+\));\s*)+)\}\s*' % guard)
    plain = re.compile(r'int \w+ = [^;{}]*;\s*')   # arithmetic the compiler left between them
    at, out, stores, values = m.end(), msl[:m.end()], [], {}
    while True:
        h = held.match(msl, at)
        if h: values[h.group(3)] = int(h.group(2)); out += msl[at:h.end()]; at = h.end(); continue
        b = block.match(msl, at)
        if b:
            for n, w, v in re.findall(r'\(\*\w+\.(\w+)\)\._m0\[(\d+)\] = (\d+u|uint\(\w+\));', b.group(1)):
                if v.endswith('u'): stores.append((n, int(w), int(v[:-1])))
                elif v[5:-1] in values: stores.append((n, int(w), values[v[5:-1]]))
                else: return msl, []
            at = b.end(); continue
        p = plain.match(msl, at)
        if not p or held.match(msl, p.start()): break
        out += msl[at:p.end()]; at = p.end()
    rest = msl[at:]
    if not stores or len(stores) > 4 or re.search(r'if \(%s\)' % guard, rest): return msl, []
    return out + rest, stores

# Shared memory byte and half-word stores (STS.U8 / STS.U16, and the bytes a task or mesh shader writes to its stage memory: its primitive indices and count) reach the MSL as calls of
# dmsh_shared_store8_<id> / dmsh_shared_store16_<id>(byte offset, value, the shared memory array) (HelperFunctionManager.GenerateSharedStore). The translator's body is upstream Ryujinx's
# compare-and-swap loop on the word, as SPIR-V has no narrower store into a uint array; Metal's threadgroup memory takes byte stores, so the body becomes one store of the byte or half-word.
# That is the console's store: no atomic, and two lanes writing the same byte leave one of their values. In the loop, the 32 lanes of a mesh shader writing neighbouring bytes contended four
# to a word and retried; Ocarina of Time's foliage mesh shaders (ten such stores a lane) took 8.3-8.6 ms of GPU a frame on an M3 Pro (shaders.md, Stage memory byte stores through a
# compare-and-swap loop). The narrow pointer aliases the uint array for the compiler's type-based alias analysis (uchar, and the may_alias ushort, are "omnipotent char"), so the word loads
# around the store keep their order. tg_spill later turns the address space to device with the rest of the function
SHARED_STORE = re.compile(r'\nvoid (dmsh_shared_store(8|16)_\d+)\(([^)]*)\)\n\{')

SHARED_ALIAS = 'typedef ushort __attribute__((may_alias)) dm_ushort_alias;   // a half-word that may alias the shared memory\'s words (see shared_store_msl)\n'

def shared_store_msl(msl):
    if 'dmsh_shared_store' not in msl: return msl
    found = list(SHARED_STORE.finditer(msl))
    if not found: raise ValueError('dmsh_shared_store: no definition of the expected form')
    out, at = [], 0
    for m in found:
        params = split_params(m.group(3))
        scalar = [re.fullmatch(r'thread const u?int& (\w+)', p) for p in params[:2]]
        arr = re.fullmatch(r'(threadgroup|device) spvUnsafeArray<uint, \d+>& (\w+)', params[2]) if len(params) == 3 else None
        if not arr or not scalar[0] or not scalar[1]: raise ValueError('dmsh_shared_store: unexpected parameters ' + m.group(3)[:160])
        off, val = scalar[0].group(1), scalar[1].group(1)
        space, mem = arr.groups()
        store = (f'(({space} uchar*)&{mem}[0])[uint({off})] = uchar(uint({val}));' if m.group(2) == '8' else
                 f'(({space} dm_ushort_alias*)&{mem}[0])[uint({off}) >> 1u] = ushort(uint({val}));')   # a half-word store is aligned (Maxwell faults on a misaligned one)
        out.append(msl[at:m.end()] + '\n    ' + store + '\n')
        at = block_end(msl, m.end() - 1)
    out.append(msl[at:])
    src = ''.join(out)
    if any(m.group(2) == '16' for m in found):
        u = src.find('using namespace metal;\n')
        if u < 0: raise ValueError('dmsh_shared_store: no using namespace metal')
        u += len('using namespace metal;\n'); src = src[:u] + SHARED_ALIAS + src[u:]
    return src

# A compute shader's local size as the kernel's [[max_total_threads_per_threadgroup]]. A Metal compute pipeline's maxTotalThreadsPerThreadgroup is not fixed at 1,024: on GPUs without
# Dynamic Caching (the M1 and M2, applegpu_g13* / g14*, and the iPhone GPUs of their generation) it falls with the registers the kernel's code takes, 1,024 threads at up to 52 32-bit
# registers, 512 at up to 104, 384 at 128, and the GPU compiler chooses the registers without knowing the size the host will dispatch. The host dispatches the Switch shader's own local size
# (nvn_mtl.m), so a kernel compiled past that size's budget gets a dispatch larger than its pipeline allows, which runs no invocation: Ocarina of Time's froxel light injection 9ed48d1011f1b48b
# (8x8x8) took 128 registers on applegpu_g14g once its 195 uniform reads at computed offsets were bounded as selects (918e9f34) and 104, exactly the 512-thread budget, as plain reads, and its
# 128x72x96 volumes stayed zero on M2s, so the forest haze was gone (issue #2425); on the M3 and later (g15 / g16) every size up to 1,024 fits and the code is the same with the attribute.
# With it, the compiler fits the kernel to the size (spilling where it must), as it does for a pipeline descriptor's maxTotalThreadsPerThreadgroup. Only sizes above 384 get it: 128
# registers, the most a thread has, still allow 384, so no smaller size can be refused, and on g13 / g14 the attribute changes the code of most kernels that already fit (a 64-thread kernel's
# registers and spill go down a little), which those sizes are left out of. The line goes before the kernel's, which tools match at the start of a line. local: the translator's [x, y, z];
# a missing or out-of-range size leaves the shader as it is
MAX_THREADS = 1024   # Metal's limit for a compute threadgroup on every Apple GPU
ALWAYS_FITS = 384   # threads a pipeline allows at the most registers a thread can take (128) on g13 / g14

def max_threads(msl, local):
    if not local or len(local) != 3 or any(not isinstance(v, int) or v < 1 for v in local): return msl
    n = local[0] * local[1] * local[2]
    if n <= ALWAYS_FITS or n > MAX_THREADS or '[[max_total_threads_per_threadgroup(' in msl: return msl
    return re.sub(r'^(kernel void main0\()', '[[max_total_threads_per_threadgroup(%d)]]\n\\1' % n, msl, count=1, flags=re.M)

# Compute shared memory past Metal's limit: Apple's GPUs give a kernel 32 KB of threadgroup memory (maxThreadgroupMemoryLength), and Metal refuses a pipeline that declares more, while Ampere
# gives up to 100 KB. Mario Kart World's DrivePassShaderDefault has 168 compute shaders of 48 KB (spvUnsafeArray<uint, 12288>), seven of them run on the way to the first race; refused, their
# dispatches were skipped. Such a kernel takes its threadgroup arrays from a device buffer the host binds (abi.TG_SLOT): one slice of the arrays' total per workgroup, at the workgroup's index in
# the whole grid, so no two workgroups of a dispatch share one (the host sizes the buffer from the grid: nvn_mtl.m dispatch). A slice index modulo 512 shared them: Apple's GPUs start workgroups in
# no order, and an M6 ran groups 512 apart at the same time from 1,024 groups up (shaders.md, Compute shared memory past 32 KB). Its threadgroup barriers order device memory too, and threadgroup
# atomics become device atomics. Returns the shader and the bytes per workgroup (0: unchanged)
TG_DECL = re.compile(r'^([ \t]*)threadgroup (spvUnsafeArray<(\w+), (\d+)>|\w+) (\w+)(?:\[(\d+)\])?;[ \t]*$', re.M)

TG_BYTES = {'uint': 4, 'int': 4, 'float': 4, 'uint2': 8, 'int2': 8, 'float2': 8, 'uint3': 16, 'int3': 16, 'float3': 16, 'uint4': 16, 'int4': 16, 'float4': 16,
            'half': 2, 'short': 2, 'ushort': 2, 'half2': 4, 'half4': 8, 'char': 1, 'uchar': 1}

def tg_spill(msl):
    m = re.search(r'\bkernel\s+void\s+main0\s*\(', msl)
    if not m: return msl, 0
    decls, total = [], 0
    for d in TG_DECL.finditer(msl, m.end()):
        elem = d.group(3) or d.group(2); n = int(d.group(4) or d.group(6) or 1)
        if elem not in TG_BYTES: raise ValueError(f'threadgroup array of {elem}')
        decls.append((d, total)); total += (TG_BYTES[elem] * n + 15) & ~15
    if total <= abi.TG_MAX: return msl, 0
    depth = 1; i = m.end()   # the parameter list's end: its attributes hold parentheses ([[buffer(0)]])
    while depth: depth += {'(': 1, ')': -1}.get(msl[i], 0); i += 1
    sig_end = i - 1
    params = msl[m.end():sig_end]
    g = re.search(r'uint3 (\w+) \[\[threadgroup_position_in_grid\]\]', params)
    gid = g.group(1) if g else 'dm_tgid'
    add = ('' if g else ', uint3 dm_tgid [[threadgroup_position_in_grid]]') + f', uint3 dm_ntg [[threadgroups_per_grid]], device uchar* dm_tg [[buffer({abi.TG_SLOT})]]'
    out, at = [], 0
    for k, (d, off) in enumerate(decls):
        out.append(msl[at:d.start()])
        t = d.group(2) + (f'[{d.group(6)}]' if d.group(6) else '')
        if k == 0: out.append(f'{d.group(1)}ulong dm_tgbase = ((ulong({gid}.z) * dm_ntg.y + {gid}.y) * dm_ntg.x + {gid}.x) * {total}ul;\n')   # in 64 bits: past 87,381 workgroups of 48 KB the byte offset takes more than 32
        if d.group(6): out.append(f'{d.group(1)}device {d.group(2)} (&{d.group(5)})[{d.group(6)}] = *(device {d.group(2)} (*)[{d.group(6)}])(dm_tg + dm_tgbase + {off});')
        else: out.append(f'{d.group(1)}device {t}& {d.group(5)} = *(device {t}*)(dm_tg + dm_tgbase + {off});')
        at = d.end()
    out.append(msl[at:])
    src = ''.join(out)
    e = src.index(params, m.start()) + len(params)
    src = src[:e] + add + src[e:]
    lines = src.split('\n')
    for n, ln in enumerate(lines):   # the rest of the address space (helper parameters, atomics); the array template's own threadgroup overloads stay
        if 'operator [] (size_t pos)' in ln: continue
        ln = re.sub(r'\bthreadgroup\b(?=\s)', 'device', ln)
        ln = re.sub(r'(?<!mem_device \| )mem_flags::mem_threadgroup\b', 'mem_flags::mem_device | mem_flags::mem_threadgroup', ln)
        lines[n] = ln
    return '\n'.join(lines), total

# textureGatherOffsets: spirv-cross's spvGatherConstOffsets passes coffsets[i] from a loop to gather(), whose offset Metal takes only as a constant expression. At -O1 the loop stays and
# the compiler takes it anyway: the gathers then read texels at offsets that differ between lanes and between runs, with no error. agl's NDSR upscaler builds its input tile this way, so
# some of its lanes saw zeros and the network drew dotted rows in smooth areas of the picture (the same frame, three pictures). Each call becomes its four gathers, offsets written out.
# Offsets that form a 2x2 square (b, b+(1,0), b+(0,1), b+(1,1), in any order) take one gather at b instead: each offset's texel is the (i0, j0) corner of its own footprint, and with
# integer offsets those corners are the four texels of b's footprint, each wrapped on its own either way (Metal's order: x (i0, j1), y (i1, j1), z (i1, j0), w (i0, j0)). agl's NDSR
# networks build their input tile from such squares: 27 of Ocarina of Time's 32 shaders with gather offsets, all compute, 3 to 15 squares each
GATHER_QUAD = {(0, 0): 'w', (1, 0): 'z', (0, 1): 'x', (1, 1): 'y'}

def gather_quad(off):
    """off: the four offsets as written (int2(a), int2(a, b)) → (the square's corner b as MSL, the swizzle that puts its texels in the offsets' order), or None"""
    xy = []
    for o in off:
        m = re.fullmatch(r'int2\(\s*(-?\d+)\s*(?:,\s*(-?\d+)\s*)?\)', o)
        if not m: return None
        xy.append((int(m.group(1)), int(m.group(2) if m.group(2) is not None else m.group(1))))
    bx, by = min(x for x, _ in xy), min(y for _, y in xy)
    rel = [(x - bx, y - by) for x, y in xy]
    if sorted(rel) != sorted(GATHER_QUAD): return None
    return f'int2({bx}, {by})', ''.join(GATHER_QUAD[r] for r in rel)

# A raw global access's pool table lookup (GlobalToStorage TryGenerateRawStorageOp) checks the invocation's register cache of the last entry at the access and, past it, calls dmsh_raw_find (GetRawFindFunction:
# the chunk's hint, a binary search, the entry's end), one function per shader that the translator names. spirv-cross writes every function always_inline (it ignores SPIR-V's DontInline), so with the
# access helpers inlined Metal's compiler built a copy of the search at every access: Ocarina of Time's foliage mesh shader 3439aaa071d868ae makes 141, and its task / mesh pipeline
# took 1.9 s to compile cold on an M2 Air (25 s for the route's 54 at the first start), while the GPU waited at its first draw (Native mesh pipelines compiled at their first draw).
# Written noinline, it is one function the misses branch to. Only the search: the last entry's check and the access stay inline, since keeping the whole access helper apart
# put the last entry and the vector words behind the call at every access (2.5 ms of a 15 ms frame on an M4 Pro)
# Apple's M1 / M2 mesh compiler (applegpu_g13*, applegpu_g14*) can crash in MachineOperand::setReg (SIGBUS in the compiler service) on a mesh program that calls the search
# noinline, so upstream keeps it inline in every final mesh library, including one composed from vertex / geometry sources already rewritten noinline (upstream c4c1ffdab,
# nxnative #2825 / #2911). NX 18 keeps it inline in the Mac library only: one MSL text goes to both compiles, and the attribute is chosen by the compile's deployment target
# (__ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__, which dmsh_build.py MAC_METAL's -mmacosx-version-min defines). The iPhone 18's GPU compiled the mesh programs both ways
# upstream (applegpu_g18g), so the iPhone library keeps the one search and its cold compile time; a compile without a Mac deployment target gets noinline too. Other stages
# (and the object stage, ts) keep one search on every target; the compiler defect itself remains open
RAW_FIND_MESH = ('#ifdef __ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__\nstatic inline __attribute__((always_inline))\n'
                 '#else\nstatic __attribute__((noinline))\n#endif')
RAW_FIND = re.compile(r'\n(?:' + re.escape(RAW_FIND_MESH) + r'|static inline __attribute__\(\(always_inline\)\)|static __attribute__\(\(noinline\)\))\n(\w+ dmsh_raw_find\w*\()')
GMEM_LOG_FC_DECL = (
    f'constant bool dm_gmem_log_off [[function_constant({abi.GMEM_LOG_FC})]];\n'
    'constant bool dm_gmem_log_live = is_function_constant_defined(dm_gmem_log_off) ? !dm_gmem_log_off : true;\n'
)
_GMEM_LOG_OR = re.compile(
    r'(?m)^(?P<ind>[ \t]*)'
    r'(?:(?:float|u?int) (?P<ld>_\d+) = [^\n]*\b(?P<buf0>\w+)\._m0\[(?P<w0>_\d+)\][^\n]*;\n(?P=ind))?'
    r'if \(!\(\((?:(?:as_type<u?int>|u?int)\((?P<ld2>_\d+)\)|(?P<ld3>_\d+)|[^\n]*\b(?P<buf1>\w+)\._m0\[(?P<w1>_\d+)\][^\n]*) & (?:uint\()?(?P<b>_\d+)\)?\) != 0u?\)\)\n'
    r'(?P=ind)\{\n'
    r'(?P=ind)    uint _\d+ = atomic_fetch_or_explicit\(\(device atomic_uint\*\)&(?P<buf2>\w+)\._m0\[(?P<w2>_\d+)\], (?:uint\()?(?P=b)\)?, memory_order_relaxed\);\n'
    r'(?P=ind)\}\n'
)
def gmem_log_fc(msl):
    """Wrap raw global memory write-log bitmap checks and atomic ORs with function constant DMSH_GMEM_LOG_FC (219)
    so steady-state non-sampled frames compile out the write-log traffic completely."""
    if 'dmsh_raw_find(' not in msl or 'atomic_fetch_or_explicit' not in msl or 'dm_gmem_log_off' in msl:
        return msl
    changed = False
    def wrap_match(m):
        nonlocal changed
        ld = m.group('ld')
        ld_ref = m.group('ld2') or m.group('ld3')
        if ld is not None:
            if ld_ref != ld: return m.group(0)
            buf, w = m.group('buf0'), m.group('w0')
        else:
            if ld_ref is not None: return m.group(0)
            buf, w = m.group('buf1'), m.group('w1')
        if buf != m.group('buf2') or w != m.group('w2'): return m.group(0)
        changed = True
        ind = m.group('ind')
        inner = ''.join(('    ' + ln) if ln.strip() else ln for ln in m.group(0).splitlines(True))
        return f'{ind}if (dm_gmem_log_live)\n{ind}{{\n{inner}{ind}}}\n'
    out, pos = [], 0
    for fm in FUNC_OPEN.finditer(msl):
        b = fm.start() + 1
        if b < pos: continue
        try: e = block_end(msl, b) + 1
        except ValueError: continue
        body = msl[b:e]
        if 'dmsh_raw_find(' not in body or 'atomic_fetch_or_explicit' not in body: continue
        new_body = _GMEM_LOG_OR.sub(wrap_match, body)
        if new_body != body:
            out.append(msl[pos:b])
            out.append(new_body)
            pos = e
    if not changed: return msl
    out.append(msl[pos:])
    res = ''.join(out)
    head = re.search(r'^using namespace metal;\n', res, re.M)
    if not head: raise ValueError('gmem_log_fc: no "using namespace metal;" to put dm_gmem_log_off after')
    return res[:head.end()] + GMEM_LOG_FC_DECL + res[head.end():]
def raw_noinline(msl, stage='cs'):
    attr = RAW_FIND_MESH if stage == 'ms' else 'static __attribute__((noinline))'
    if 'dmsh_raw_find' in msl:
        msl = RAW_FIND.sub(lambda m: '\n' + attr + '\n' + m.group(1), msl)
        msl = gmem_log_fc(msl)
    return msl

# Workaround for Apple's M1/M2 (G13/G14) Metal backend (#3524): a two-entry raw global memory helper that reads and writes its 10 or 12 caller-owned cache words
# directly through thread uint& parameters renders wrong addresses once inlined on G13/G14. Copying the cache references to local uints on helper entry and writing
# them back before every return keeps the exact same semantics and 2-entry cache while changing LLVM SROA PHI promotion order so G13/G14 renders clean.
RAW_CACHE_HELPER = re.compile(
    r'(?m)^(int|uint|float|void) (\w+)\(([^)\n]*\b(?:const )?device \w+& \w+(?:, (?:const )?device \w+& \w+)*(?:, thread uint& _\d+){10,12}[^)\n]*)\)\n\{\n'
)
def raw_cache_by_value(msl):
    if 'dmsh_raw_find(' not in msl: return msl
    out, pos = [], 0
    for m in RAW_CACHE_HELPER.finditer(msl):
        if m.group(2).startswith('dmsh_raw_base') or m.start() < pos: continue
        end = msl.index('\n}\n', m.end()) + 1
        body = msl[m.end():end]
        if 'dmsh_raw_find(' not in body: continue
        refs = re.findall(r'thread uint& (_\d+)', m.group(3))
        if len(refs) not in (10, 12): continue
        head = m.group(0)
        for r in refs: head = re.sub(r'thread uint& ' + r + r'\b', 'thread uint& p' + r, head)
        back = ' '.join(f'p{r} = {r};' for r in refs)
        new_body = re.sub(r'(?m)^(\s+)return\b', rf'\1{back}\n\1return', body)
        if m.group(1) == 'void':
            tail_lines = [ln.strip() for ln in new_body.splitlines() if ln.strip()]
            if not tail_lines or not tail_lines[-1].startswith('return'):
                new_body = new_body + f'    {back}\n'
        out.append(msl[pos:m.start()] + head + ''.join(f'    uint {r} = p{r};\n' for r in refs) + new_body)
        pos = end
    return ''.join(out) + msl[pos:]

GATHER4 = 'template<typename T> static inline __attribute__((always_inline)) vec<T, 4> dm_gather4(T a, T b, T c, T d) { return vec<T, 4>(a, b, c, d); }\n'
_GATHER_WRAPPER_RE = re.compile(
    r'(?:^[ \t]*//[^\n]*\n)?'
    r'^[ \t]*template<[^>\n]*>\s*\n'
    r'[ \t]*inline[ \t]+[^\n]*\b(spvGather(?:Compare)?ConstOffsets)\([^\n]*\n\{\n',
    re.M,
)
_GATHER_RET_RE = re.compile(
    r'^[ \t]*template<[^>\n]*>\s*\n'
    r'[ \t]*using[ \t]+(spvGather(?:Compare)?Return)[ \t]*=[^\n]*;\n',
    re.M,
)
_GATHER_ARR_LINE_RE = re.compile(
    r'^[ \t]*constant spvUnsafeArray<int2, 4> (\w+) = spvUnsafeArray<int2, 4>\(\{ .*? \}\);\n?',
    re.M,
)

def _strip_dead_gather_defs(msl):
    """Strip unused spvGather*ConstOffsets wrappers, return aliases, and constant int2[4] offset arrays."""
    for fname in ('spvGatherConstOffsets', 'spvGatherCompareConstOffsets'):
        if fname not in msl: continue
        spans = []
        for m in _GATHER_WRAPPER_RE.finditer(msl):
            if m.group(1) != fname: continue
            try: end = block_end(msl, m.end() - 2) + 1
            except ValueError: continue
            if end < len(msl) and msl[end] == '\n': end += 1
            spans.append((m.start(), end))
        if not spans: continue
        rest = []
        pos = 0
        for a, b in spans:
            rest.append(msl[pos:a]); pos = b
        rest.append(msl[pos:])
        outside = ''.join(rest)
        if not re.search(rf'\b{fname}\s*\(', outside):
            msl = outside
    for alias in ('spvGatherReturn', 'spvGatherCompareReturn'):
        if alias not in msl: continue
        m = next((x for x in _GATHER_RET_RE.finditer(msl) if x.group(1) == alias), None)
        if m:
            outside = msl[:m.start()] + msl[m.end():]
            if not re.search(rf'\b{alias}\b', outside):
                msl = outside
    out, pos = [], 0
    for m in _GATHER_ARR_LINE_RE.finditer(msl):
        name = m.group(1)
        outside = msl[:m.start()] + msl[m.end():]
        if not re.search(rf'\b{re.escape(name)}\b', outside):
            out.append(msl[pos:m.start()]); pos = m.end()
    if out:
        out.append(msl[pos:])
        msl = ''.join(out)
    return msl

def gather_offsets(msl):
    if 'spvGather' not in msl: return msl   # both gather helper names need this prefix
    if not re.search(r'\bspvGather(Compare)?ConstOffsets\(spvDesc|= spvGather(Compare)?ConstOffsets\(', msl): return msl
    arrays = {}
    for m in re.finditer(r'\bconstant spvUnsafeArray<int2, 4> (\w+) = spvUnsafeArray<int2, 4>\(\{ (.*?) \}\);', msl):
        off = re.findall(r'int2\([^()]*\)', m.group(2))
        if len(off) != 4: raise ValueError('gather offsets: unexpected array ' + m.group(0)[:120])
        arrays[m.group(1)] = off
    out, i, rewrote = [], 0, 0
    for m in re.finditer(r'\bspvGather(Compare)?ConstOffsets\((?=[^)]*?\w)', msl):
        if m.start() < i or msl[m.end():m.end() + 6] == 'const ': continue   # the wrappers' own definitions
        depth, args, cur, j = 1, [], '', m.end()
        while depth:
            ch = msl[j]; j += 1
            depth += {'(': 1, ')': -1}.get(ch, 0)
            if depth == 0 or (ch == ',' and depth == 1): args.append(cur.strip()); cur = ''
            else: cur += ch
        cmp = bool(m.group(1)); base = 3 if cmp else 4
        if len(args) <= base or args[2] not in arrays: raise ValueError('gather offsets: unexpected call ' + msl[m.start():j][:160])
        tex, smp, off, rest = args[0], args[1], arrays[args[2]], ', '.join(args[base:])
        tail = '' if cmp else ', ' + args[3]
        fn = 'gather_compare' if cmp else 'gather'
        quad = gather_quad(off)
        if quad: out += [msl[i:m.start()], f'({tex}.{fn}({smp}, {rest}, {quad[0]}{tail}).{quad[1]})']
        else: out += [msl[i:m.start()], 'dm_gather4(' + ', '.join(f'{tex}.{fn}({smp}, {rest}, {o}{tail}).w' for o in off) + ')']
        rewrote += 1
        i = j
    out.append(msl[i:])
    msl = ''.join(out)
    if rewrote:
        msl = _strip_dead_gather_defs(msl)
    if 'dm_gather4(' not in msl: return msl
    k = msl.index('\n', msl.index('using namespace metal;')) + 1
    return msl[:k] + GATHER4 + msl[k:]

# Border colours: Maxwell's sampler takes any RGBA border colour, Metal's only transparent black, opaque black or opaque white, and the host's sampler gets the nearest of them
# (nvn_border.h). A filtered sample is linear in the border colour, r = Σ w·texel + w_border·B, so two samples through samplers that differ only in their border colour give the rest:
# with Metal colours Bn (the sampler) and Bw (its twin), r = s_n + (s_w - s_n)·k, k = (B - Bn) / (Bw - Bn) per channel. Each sampler member a shader samples gets a twin member
# <member>_w and a bit in the block the shader reads (abi.KIND_BORDER: a mask word, then k per bit); the host sets the bit only for a sampler whose colour Metal lacks and whose wrap
# mode reaches the border, so every other sample costs a uniform branch and the twin sample runs only there. Tears of the Kingdom's grass bend map (ff9def5b3c418851) samples the
# previous map with clamp-to-border and border 0.5 (upright): read as transparent black, every row that scrolled in flattened the grass. Samples through sampler arrays, compares
# and gathers keep the nearest Metal colour
BORDER_HELPERS = f'''
struct dm_border_t {{ uint mask; float4 k[{abi.BORDER_SAMPLERS}]; }};
static inline __attribute__((always_inline)) float4 dm_bmix(float4 r, float4 w, float4 k) {{ return r + (w - r) * k; }}
static inline __attribute__((always_inline)) float dm_bmix(float r, float w, float4 k) {{ return r + (w - r) * k.x; }}
template<typename V, typename T, typename... A> static inline __attribute__((always_inline)) V dm_bs(V r, constant dm_border_t* b, uint i, T t, sampler w, A... a)
{{
    if (DM_BORDER_LIVE && (b->mask >> i & 1u)) r = dm_bmix(r, t.sample(w, a...), b->k[i]);
    return r;
}}
'''

# The corrections also depend on the function constant abi.BORDER_FC: the host sets it (true: off) for a pipeline whose draw or dispatch binds no sampler with a twin, the usual case,
# and the twin samples are compiled out with the registers they kept live. A uniform branch still costs them: Ocarina of Time's 1080p material passes spilled 300-400 bytes a thread,
# 1.5 ms of a 26.7 ms frame on a MacBook Air M4, and its kernels, NDSR's network among them, 0.25 ms more (PR #1929); Splatoon Raiders' c0ae76e0ca76b574 spilled 592 bytes a thread
# and none without them (PR #1203). A pipeline the host does not specialize leaves the constant undefined: every sample corrects as its bit says
BORDER_LIVE_FC = (f'constant bool dm_border_off [[function_constant({abi.BORDER_FC})]];\n'
                  'constant bool dm_border_live = !is_function_constant_defined(dm_border_off) || !dm_border_off;\n#define DM_BORDER_LIVE dm_border_live\n')

def border_emu(msl):
    """The samples of the argument buffer's textures through its sampler members, T.sample(S, args) → dm_bs(T.sample(S, args), block, bit, T, S_w, args) (see BORDER_HELPERS);
    the source unchanged when it samples through none. Only samples of float textures: an integer texture is not filtered, and its border colour is Maxwell's integer one, which
    the host does not correct (it keeps Metal's nearest)"""
    if '.sample(' not in msl: return msl
    body = re.search(r'struct spvDescriptorSetBuffer0\s*\{(.*?)\};', msl, re.S)
    if not body: return msl
    # members with attributes after their id too (see reflect): the twins' ids go after every one of them
    members = [(m.group(1).strip(), m.group(2), int(m.group(3))) for m in re.finditer(r'^\s*(.+?)\s+(\w+)\s*\[\[id\((\d+)\)(?:\s*,\s*\w+\(\d+\))*\]\];', body.group(1), re.M)]
    samplers = [n for ty, n, _ in members if ty == 'sampler']
    ftex = {n for ty, n, _ in members if re.fullmatch(r'(texture|depth)\w*<float(,.*)?>', ty)}
    call = re.compile(r'spvDescriptorSet0\.(\w+)\.sample\(spvDescriptorSet0\.(\w+), ')
    used = {m.group(2) for m in call.finditer(msl) if m.group(1) in ftex}
    bit = {n: i for i, n in enumerate([n for n in samplers if n in used][:abi.BORDER_SAMPLERS])}
    if not bit: return msl
    def width(ty):   # argument buffer entries a member takes
        a = re.fullmatch(r'array<.*,\s*(\d+)>', ty); return int(a.group(1)) if a else 1
    nid = max(aid + width(ty) for ty, _, aid in members)   # the new members go after every entry spirv-cross gave out
    add = ''.join(f'    sampler {n}{abi.BORDER_TWIN} [[id({nid + i})]];\n' for n, i in bit.items()) + f'    constant dm_border_t* {abi.BORDER_MEMBER} [[id({nid + len(bit)})]];\n'
    end = body.end(1)
    msl = msl[:end] + ('' if msl[end - 1] == '\n' else '\n') + add + msl[end:]
    for m in reversed([m for m in call.finditer(msl) if m.group(2) in bit and m.group(1) in ftex]):   # the last first: a sample inside another's arguments is rewritten before the outer one copies them
        depth, i = 1, m.end()
        while depth:
            depth += {'(': 1, ')': -1}.get(msl[i], 0); i += 1
        args = msl[m.end():i - 1]
        twin = f'spvDescriptorSet0.{m.group(2)}{abi.BORDER_TWIN}'
        msl = msl[:m.start()] + f'dm_bs({msl[m.start():i]}, spvDescriptorSet0.{abi.BORDER_MEMBER}, {bit[m.group(2)]}u, spvDescriptorSet0.{m.group(1)}, {twin}, {args})' + msl[i:]
    return msl.replace('using namespace metal;\n', 'using namespace metal;\n' + BORDER_LIVE_FC + BORDER_HELPERS, 1)

# gl_FragCoord.z against a depth the shader read. NVIDIA stores a fragment's depth as the z its pixel shader reads, so a shader can test a fragment against a depth image of its own surface and
# find them equal. Apple's GPU stores a value below the [[position]].z its fragment shader reads at some pixels: by up to one ulp of z plus a fraction of the depth's step across a pixel
# (dm/gfx/tests/t_zsnap.m: 0.2% of a perspective triangle's pixels, 2% of flat ones, none above, the largest gap one ulp plus 2^-23 of fwidth(z)); writing [[position]].z as the depth would
# keep them equal, but takes the depth test after the shader, and the depth a prepass stores would then fail an EQUAL pass on the same geometry (Metroid Dread's G-buffer).
# Ocarina of Time's mist discards a fragment whose gl_FragCoord.z is above the depth its depth-only pass stored, and lost its own surface at scattered pixels: dark dots flickering in the mist.
# So where gl_FragCoord.z and a value read from a texture meet in one comparison of main0, through any arithmetic on either side (the mist's z > d; z * k > d * k), the z read takes that value
# when it lies in the window the stored depth of the fragment's own surface can take, [z - ulp(z) - 2^-20 fwidth(z), z): the comparison then sees the equality NVIDIA's does, whatever its
# operator. A value outside the window, a read whose texture value comes after it or in a block it does not see, and z read in another function stay as they were
ZSNAP = ('static inline __attribute__((always_inline)) float dm_zsnap(float z, float d, float zw)   // see frag_z_snap\n'
         '{\n    float lo = as_type<float>(as_type<int>(z) - 1) - zw * 0x1p-20f;\n    return (z > 0.0f && d < z && d >= lo) ? d : z;\n}\n')

ZSNAP_WIDTH = 'dm_zw'

def frag_z_snap(msl):
    """→ (msl with each paired gl_FragCoord.z read in main0 as dm_zsnap(gl_FragCoord.z, <texture value>, dm_zw) and dm_zw = fwidth(gl_FragCoord.z) first in main0's body, the number of reads).
    main0's body is dm_body_main0's when it has one (dmsh_side.shared_body: a library's sources), the build's rewrite comes before that"""
    if 'gl_FragCoord.z' not in msl: return msl, 0
    shared = dmsh_side.body(msl)
    try: e = None if shared else dmsh_side.entry(msl, 'main0')
    except ValueError: return msl, 0
    if shared: head, end = shared[1:]; params = re.findall(r'[^,]+', msl[shared[0]:head])
    elif e: head, end, params = e['head'], e['end'], e['params']
    else: return msl, 0
    if not any(re.search(r'\bfloat4 gl_FragCoord( \[\[position\]\])?\)?$', p.strip()) for p in params): return msl, 0
    first = msl.find('{', head) + 1
    lines = msl[first:end - 1].split('\n')
    zr, xr, scope, line_of = {}, {}, {}, {}   # each local's gl_FragCoord.z reads and texture values it is computed from; the blocks it is declared in; its line
    stack, blocks, pairs = [0], 0, {}
    for i, ln in enumerate(lines):
        m = re.match(r'\s*(?:const )?(float|bool|int|uint)\s+(_\d+) = (.+);$', ln)
        if m:
            ty, v, ex = m.groups(); refs = re.findall(r'\b_\d+\b', ex)
            z = set().union(*(zr.get(r, set()) for r in refs)); x = set().union(*(xr.get(r, set()) for r in refs))
            if ex == 'gl_FragCoord.z': z = {v}
            elif ty == 'float' and re.search(r'\.(sample|read)\(', ex) and not z: x = {v}   # a scalar read from a texture (a depth image); not sample_compare or gather
            zr[v], xr[v], scope[v], line_of[v] = z, x, tuple(stack), i
            c = re.fullmatch(r'(_\d+) (?:<=|>=|<|>|==|!=) (_\d+)', ex) if ty == 'bool' else None
            if c:
                a, b = c.groups()
                for zs, xs in ((a, b), (b, a)):
                    if zr.get(zs) and xr.get(xs) and not xr.get(zs) and not zr.get(xs):
                        for zv in zr[zs]: pairs.setdefault(zv, set()).update(xs_ for xs_ in xr[xs])
        for ch in re.findall(r'[{}]', ln):
            if ch == '{': blocks += 1; stack.append(blocks)
            elif len(stack) > 1: stack.pop()
    n = 0
    for zv in sorted(pairs, key=lambda v: line_of[v]):
        xs = [x for x in sorted(pairs[zv], key=lambda v: line_of[v]) if line_of[x] < line_of[zv] and scope[zv][:len(scope[x])] == scope[x]]   # declared before the read, in a block it sees
        if not xs: continue
        expr = 'gl_FragCoord.z'
        for x in xs: expr = f'dm_zsnap({expr}, {x}, {ZSNAP_WIDTH})'
        i = line_of[zv]; lines[i] = lines[i].replace(f'{zv} = gl_FragCoord.z;', f'{zv} = {expr};'); n += 1
    if not n: return msl, 0
    body = f'\n    float {ZSNAP_WIDTH} = fwidth(gl_FragCoord.z);' + '\n'.join(lines)   # in uniform control flow, before anything the body does
    msl = msl[:first] + body + msl[end - 1:]
    return msl.replace('using namespace metal;\n', 'using namespace metal;\n\n' + ZSNAP, 1), n


# NVIDIA's float blender with "zero times anything is zero" on. The 3D engine has a method for it (SET_BLEND_FLOAT_OPTION, 0x670, bit ZERO_TIMES_ANYTHING_IS_ZERO in NVIDIA's published class
# headers), and NVN's driver sets it in its start-up command list: the word 0x80010670 (an immediate write of 1) is in the sdk module of Ocarina of Time and of 12 of 14 other games looked at.
# So a blend term whose weight is 0 is 0 whatever the colour, where IEEE (and Direct3D 11, which wants the NaN kept "including 0.0 blend weights") gives 0 x NaN = 0 x Inf = NaN: a pixel
# shader may leave NaN in the colour of a pixel it adds nothing to and say so with alpha 0, and under SRC_ALPHA blending the target keeps its value. Apple's blender multiplies as IEEE does,
# stores the NaN (0 x Inf too; only a factor of ZERO itself leaves its term out: dm/gfx/tests/t_blend_zero.m, on an M6), and every later pass that reads the target spreads it.
# Ocarina of Time's half-resolution mist shader 5ad65c0eefd09c7f averages hit positions over a layer whose density is 0 there (a positive hit count, a weight sum of 0: 1/0 x 0; its FMULs
# carry no .FMZ, so the translation is exact) and writes them with alpha 0 into an RGBA16F target blended SRC_ALPHA / ONE_MINUS_SRC_ALPHA. The mist composite carried the NaN into the scene
# and bloom turned each into a white cloud.
# The rule belongs to the blender, so it depends on the draw's blend state, which a shader does not know: the host gives it (nvn_mtl.m bz_bind) as a word at fragment buffer
# DMSH_BLEND_BUFFER, DMSH_BLEND_ZERO_BITS bits per colour output: where the output's source colour weight is zero (dmsh_abi.h has the cases), a non-finite rgb is returned as 0, which is
# what the zero weight makes of it. With blending off, on a target that is not floating point, or with a weight the alpha does not make zero, the output's bits are 0 and it is returned as
# it is: NVIDIA stores that NaN or Inf too. This part never changes a finite colour, nor the alpha.
# Not covered, as a shader cannot see it: a NaN or Inf already in the target under a zero destination weight, and a non-finite weight on a colour of 0.
# The guard goes into main0 before the build makes its other entry points, so each of them has it: they call main0's body (dmsh_side.shared_body: main0_u, main0_d, main0_f and
# the side library's) and take main0's parameters, the word's among them. It is written as a call, not as stores to out, which dmsh_entry.fs_uint reads to tell what a shader writes
# The same call rounds what goes into a normalized target as NVIDIA's colour unit does (the struct's second word, round, DMSH_BLEND_ROUND_BITS a colour output, from nvn_mtl.m rop_word).
# The two convert a float colour differently where it lies within rounding of a half step: Apple stores the nearest integer to the exact x * (2^n - 1) (dm/gfx/tests/t_rop_round.m
# measures it, an M6), NVIDIA's rounds the float32 product to nearest even. Sonic Frontiers writes its G-buffer material flags as the constant 66.5 / 255 in float32
# (0.2607843279838562): exactly 66.5 once multiplied in float32, so 66 on the Switch, but 66.5000036 exactly, so 67 on the Mac, whose bit 0 sends the lighting to an ambient
# the G-buffer leaves black. Here the colour becomes rint(float32(saturate(c) * scale)) / scale, which Apple's conversion stores as that integer. Only where the stored value is the
# conversion of the shader's colour: blending off, MIN or MAX (they pick one of two stored values) or a logic operation; a blended sum is rounded after the blend, which a shader cannot reach.
# A 16-bit float target (ROUND_F16) takes the float converted toward zero: NVIDIA's colour unit converts a float into a narrower float that way (Direct3D's conversion rule, which the
# hardware implements for every API). macOS M4 Pro / M5 Pro do the same, while iPad Pro M4 / iPhone 17 Pro Max round to nearest even, half an ulp either way. Super Mario Bros. Wonder
# draws the player behind the course's back layer with its own linear depth in an RG16F target, and later compares that half against the scene's linear depth plus 1e-5 (a fraction of
# the half ulp at that depth): where the nearest-even half lay above the float, the player showed as the silhouette colour. Here the float is truncated by its bits to what a half holds:
# the top 10 mantissa bits in the normal range, fewer below it (the half denormal grid), a signed zero below that grid, the largest finite half for an overflow (the conversion rule
# clamps), NaN and Inf kept; the result is a half's exact value, which Apple's conversion stores as it is.
BLEND_ZERO = '''struct dm_blend_state { uint zero; uint round; };   // see dmsh_rewrite.py blend_zero
static inline __attribute__((always_inline)) float4 dm_bz(float4 c, uint m)
{
    m &= %du;
    if (!((m == 1u && c.w == 0.0f) || (m == 2u && c.w == 1.0f))) return c;
    return float4(select(c.xyz, float3(0.0f), (as_type<uint3>(c.xyz) & uint3(0x7f800000u)) == uint3(0x7f800000u)), c.w);   // NaN or Inf by its bits: fast math may assume there is none
}
static inline __attribute__((always_inline)) float4 dm_rop(float4 c, uint m)
{
    m &= %du;
    if (m == 0u) return c;
    if (m == %du) {   // a 16-bit float target: the float truncated to a half's bits (toward zero), by the float32 exponent e
        uint4 u = as_type<uint4>(c), e = (u >> 23u) & 0xffu, sg = u & 0x80000000u;
        uint4 t = u & ~((uint4(1u) << (126u - clamp(e, 103u, 113u))) - 1u);   // 10 mantissa bits from e = 113 (2^-14, the smallest normal half), one fewer per exponent below
        t = select(t, sg, e < 103u);   // below the half denormal grid (2^-24): a signed zero
        t = select(t, sg | 0x477fe000u, e > 142u);   // past 65504: the largest finite half
        return as_type<float4>(select(t, u, e == 255u));   // NaN and Inf as they are
    }
    float4 s = m == %du ? float4(255.0f) : (m == %du ? float4(65535.0f) : float4(1023.0f, 1023.0f, 1023.0f, 3.0f));
    return rint(precise::clamp(c, 0.0f, 1.0f) * s) / s;   // precise: NaN goes to 0, as both store it; the product is float32's, rint rounds it to nearest even
}
static inline __attribute__((always_inline)) void dm_blend0(thread main0_out& dm_o, constant dm_blend_state& dm_s)
{
    uint m = dm_s.zero, r = dm_s.round;
    if ((m | r) == 0u) return;
%s}
'''
BLEND_ZERO_PARAM = f'constant dm_blend_state& dm_blend [[buffer({abi.BLEND_BUFFER})]]'


# A discarded path writes no outputs. Maxwell's KIL marks a fragment discarded without ending the program; games follow it with a branch to the end (EXIT), and the translator
# writes that as `if (c) { discard_fragment(); }` followed later by `if (c) { out.<member> = ...; return out; }` (or an unconditional `discard_fragment(); ... return out;`),
# onto which blend_zero also inserts `dm_blend0(out, dm_blend);`. Nothing a discarded fragment returns is ever written, yet on an M2 Pro (applegpu_g14s, macOS 27.2) Mario + Rabbids
# Sparks of Hope's wet-ground box decal (5a384a75f082fbf0, three such box tests) painted blocks of green and black around its box at -O1 (0/12 at -O0 and 0/12 once the discarded
# returns drop their output writes and blend guard, while --force-zero-initialized-variables, safe math and dropping dm_blend0 alone still corrupted 7-9/12: docs/reference/shaders.md,
# A discarded path that writes its outputs). We track lexical block dominance across main0's body with a scope stack: an immutable-bool `if (c) { discard_fragment(); }` marks `c`
# discarded for the remainder of its enclosing block (and nested blocks, reset at switch case/default labels), and an unconditional `discard_fragment();` marks the remainder of its
# block discarded. Immediately before `return out;` in any discarded block, contiguous preceding pure `out.<member> = ...;` assignments and `dm_blend0(out, dm_blend);` calls are
# dropped in place. Control flow is untouched in MSL so convergent ops (derivatives, implicit-LOD samples) keep their helper lanes; metal -O1 can then drop dead phis/selects and
# fold pure intervening code into direct exits where no convergent op sits between.
_DISCARD_COMMENT = re.compile(r'//[^\n]*|/\*.*?\*/', re.S)
_DISCARD_COND = re.compile(r'^([ \t]*)if \((!?_\d+)\)$')
_DISCARD_CASE = re.compile(r'^[ \t]*(?:case\b[^:]*:|default\s*:)')
_OUT_WRITE = re.compile(r'^out\.\w+(?:\.[xyzw]{1,4})? = ([^;\n]+);$')
_PURE_OUT_CALLS = frozenset({
    'as_type', 'static_cast',
    'float', 'float2', 'float3', 'float4', 'half', 'half2', 'half3', 'half4',
    'int', 'int2', 'int3', 'int4', 'uint', 'uint2', 'uint3', 'uint4',
    'short', 'short2', 'short3', 'short4', 'ushort', 'ushort2', 'ushort3', 'ushort4',
    'bool', 'bool2', 'bool3', 'bool4',
})
_PURE_EXPR_CALLS = _PURE_OUT_CALLS | frozenset({'abs', 'fabs', 'isnan', 'isinf', 'sign'})
_PURE_SCALAR_DECL = re.compile(r'^[ \t]*(?:bool|float|int|uint|half|short|ushort)\s+(_\d+)\s*=\s*([^;\n]+);$', re.M)
_CONJ_PAIR = re.compile(r'^(!?_\d+)\s*&&\s*(!?_\d+)$')
_UNIFY_UNSAFE = re.compile(
    r'\b(?:for|while|do)\b|\.write\s*\(|\batomic_\w+|reinterpret_cast\s*<|'
    r'\._m\d+\[[^\n;]*?(?<![=!<>])=(?!=)|'
    r'\b(?:dmsh_raw_|dmsh_sparse_|dm_atomic_|dmsh_tg_fence|threadgroup_barrier|simdgroup_barrier)\w*|'
    r'\bsimd_is_helper_thread\s*\('
)


def _pure_out_rhs(rhs):
    """True when the RHS of an `out.<member> = rhs;` assignment has no side effects (no assignments, increments, or non-cast/constructor calls)."""
    if re.search(r'(?<![=!<>])=(?!=)|\+\+|--', rhs): return False
    return all(m.group(1) in _PURE_OUT_CALLS for m in re.finditer(r'\b([A-Za-z_]\w*)\s*(?:<[A-Za-z0-9_ ,]+>)?\s*\(', rhs))


def _is_dead_output_stmt(s):
    if s == 'dm_blend0(out, dm_blend);': return True
    m = _OUT_WRITE.match(s)
    return bool(m and _pure_out_rhs(m.group(1)))


def _ssa_writes_and_addr(masked_body):
    writes = collections.Counter(re.findall(r'\b(_\d+)\s*(?:[+\-*/%&|^]?=(?!=)|\+\+|--)', masked_body))
    addr = set(re.findall(r'(?<![&\w])&\s*(_\d+)\b', masked_body))
    return writes, addr


def _immutable_bools(masked_body, full_msl):
    """Set of `_N` boolean temporaries in main0's body declared with an initializer, assigned exactly once, and never aliased by address or mutable reference."""
    if re.search(r'\bthread\s+bool\s*[&*]', full_msl): return set()
    decls = set(re.findall(r'\bbool\s+(_\d+)\s*=', masked_body))
    if not decls: return set()
    writes, addr = _ssa_writes_and_addr(masked_body)
    return {v for v in decls if writes[v] == 1 and v not in addr}


def _ssa_pure_defs(masked_body, full_msl):
    """Map of single-assignment pure scalar temporaries `_N` → RHS expression, for matching recomputed SSA predicates (e.g. `if (a && !b)` vs `if (!b) { if (a') ... }`)."""
    if re.search(r'\bthread\s+(?:bool|float|int|uint|half|short|ushort)\s*[&*]', full_msl): return {}
    writes, addr = _ssa_writes_and_addr(masked_body)
    defs = {}
    for m in _PURE_SCALAR_DECL.finditer(masked_body):
        v, rhs = m.group(1), m.group(2).strip()
        if writes[v] != 1 or v in addr: continue
        if re.search(r'(?<![=!<>])=(?!=)|\+\+|--', rhs): continue
        if not all(c.group(1) in _PURE_EXPR_CALLS for c in re.finditer(r'\b([A-Za-z_]\w*)\s*(?:<[A-Za-z0-9_ ,]+>)?\s*\(', rhs)): continue
        if not all(writes[r] == 1 and r not in addr for r in re.findall(r'\b(_\d+)\b', rhs)): continue
        defs[v] = rhs
    return defs


def _canon_expr(expr, defs, depth=0):
    expr = expr.strip()
    if depth >= 8: return expr
    if re.fullmatch(r'_\d+', expr) and expr in defs:
        return _canon_expr(defs[expr], defs, depth + 1)
    if expr.startswith('!!'):
        return _canon_expr(expr[2:], defs, depth + 1)
    if re.fullmatch(r'!_\d+', expr) and expr[1:] in defs:
        inner = defs[expr[1:]].strip()
        if re.fullmatch(r'!_\d+', inner):
            return _canon_expr(inner[1:], defs, depth + 1)
        return '!(' + _canon_expr(inner, defs, depth + 1) + ')'
    return re.sub(r'\b(_\d+)\b', lambda m: f'({_canon_expr(defs[m.group(1)], defs, depth + 1)})' if m.group(1) in defs else m.group(1), expr)


def _bool_conjuncts(cond, defs, immut, depth=0):
    """Frozenset of canonical conjuncts implied by immutable condition `cond` (`_N` or `!_N`), or None if `cond` is not immutable."""
    if cond.lstrip('!') not in immut: return None
    if depth < 8 and not cond.startswith('!') and cond in defs:
        m = _CONJ_PAIR.match(defs[cond])
        if m:
            a = _bool_conjuncts(m.group(1), defs, immut, depth + 1)
            b = _bool_conjuncts(m.group(2), defs, immut, depth + 1)
            if a is not None and b is not None: return a | b
    return frozenset((_canon_expr(cond, defs),))


def _prev_nonempty_line(m_lines, idx):
    for j in range(idx - 1, -1, -1):
        s = m_lines[j].strip()
        if s: return s
    return '{'


def _discard_outputs(body, full_msl):   # main0's body (with outer braces) → (rewritten body, count of cleaned returns)
    masked = _DISCARD_COMMENT.sub(lambda m: re.sub(r'[^\n]', ' ', m.group(0)), body)
    if re.search(r'\bgoto\b', masked): return body, 0
    immut = _immutable_bools(masked, full_msl)
    defs = _ssa_pure_defs(masked, full_msl)
    raw_lines = body.splitlines(True)
    m_lines = masked.splitlines()
    # Each scope frame: [killed_all, killed_conds, killed_conj_sets, active_conjs, blk_indent, stmt_floor]
    # stmt_floor is the earliest line index in this block that backward stripping before `return out;` may examine.
    stack = [[False, set(), set(), frozenset(), None, 0]]
    drop, k = set(), 0
    prev_nonempty = '{'
    i, n = 0, len(m_lines)
    while i < n:
        ml = m_lines[i]
        mlr = ml.rstrip()
        ms = mlr.strip()
        # 4-line `if (c)\n{\n    discard_fragment();\n}`: marks immutable `c` discarded in the current block and its descendants
        dm = _DISCARD_COND.match(mlr)
        if dm and i + 3 < n:
            ind, cond = dm.group(1), dm.group(2)
            if (m_lines[i + 1].rstrip() == ind + '{' and
                    m_lines[i + 2].rstrip() == ind + '    discard_fragment();' and
                    m_lines[i + 3].rstrip() == ind + '}'):
                if cond.lstrip('!') in immut:
                    stack[-1][1].add(cond)
                    cs = _bool_conjuncts(cond, defs, immut)
                    if cs: stack[-1][2].add(cs)
                stack[-1][5] = i + 4
                prev_nonempty = '}'
                i += 4
                continue
        # 2-line `if (c)\n{`: if `c` (or the conjunction of active enclosing `if`s) is already discarded in this scope, the entire `if` block is discarded
        if dm and i + 1 < n:
            ind, cond = dm.group(1), dm.group(2)
            if m_lines[i + 1].rstrip() == ind + '{':
                cs = _bool_conjuncts(cond, defs, immut)
                active = stack[-1][3] | (cs or frozenset())
                killed = stack[-1][0] or (cond in stack[-1][1]) or any(kc <= active for kc in stack[-1][2])
                stack.append([killed, set(stack[-1][1]), set(stack[-1][2]), active, ind + '    ', i + 2])
                prev_nonempty = '{'
                i += 2
                continue
        # Switch case/default label can be entered without passing earlier cases: reset current block's kill state to its parent
        if _DISCARD_CASE.match(mlr) and len(stack) >= 2:
            parent = stack[-2]
            stack[-1][0], stack[-1][1], stack[-1][2], stack[-1][3], stack[-1][4], stack[-1][5] = (
                parent[0], set(parent[1]), set(parent[2]), parent[3], None, i + 1
            )
            prev_nonempty = ms
            i += 1
            continue
        # Unconditional `discard_fragment();` directly in the current block (not under an unbraced if/else/loop)
        if ms == 'discard_fragment();' and prev_nonempty[-1] in ';{}:':
            cur_ind = ml[:len(ml) - len(ml.lstrip(' \t'))]
            if stack[-1][4] is None or cur_ind == stack[-1][4]:
                stack[-1][0] = True
                stack[-1][5] = i + 1
                prev_nonempty = ms
                i += 1
                continue
        # `return out;` in a discarded block: drop immediately preceding pure `out.<member> = ...;` and `dm_blend0(out, dm_blend);` lines
        if ms == 'return out;' and stack[-1][0] and prev_nonempty[-1] in ';{}:':
            cur_ind = ml[:len(ml) - len(ml.lstrip(' \t'))]
            if stack[-1][4] is None or cur_ind == stack[-1][4]:
                j, stripped = i - 1, []
                while j >= stack[-1][5]:
                    jm = m_lines[j]
                    js = jm.strip()
                    if not js: break
                    j_ind = jm[:len(jm) - len(jm.lstrip(' \t'))]
                    if j_ind != cur_ind or '/*' in raw_lines[j] or '*/' in raw_lines[j] or not _is_dead_output_stmt(js): break
                    if _prev_nonempty_line(m_lines, j)[-1] not in ';{}:': break   # never strip the single-statement body of an unbraced if/else/loop
                    stripped.append(j)
                    j -= 1
                if stripped:
                    drop.update(stripped)
                    k += 1
            stack[-1][5] = i + 1
            prev_nonempty = ms
            i += 1
            continue
        # Track all other braces on the line; fail closed on unbalanced braces
        if '{' in ml or '}' in ml:
            for ch in ml:
                if ch == '{':
                    blk_ind = (ml[:len(ml) - len(ml.lstrip(' \t'))] + '    ') if ms == '{' else None
                    stack.append([stack[-1][0], set(stack[-1][1]), set(stack[-1][2]), stack[-1][3], blk_ind, i + 1])
                elif ch == '}':
                    if len(stack) == 1: return body, 0
                    stack.pop()
                    stack[-1][5] = i + 1
        elif ms and stack[-1][4] is None:
            stack[-1][4] = ml[:len(ml) - len(ml.lstrip(' \t'))]
        if ms: prev_nonempty = ms
        i += 1
    if len(stack) != 1 or not k: return body, 0
    return ''.join(ln for idx, ln in enumerate(raw_lines) if idx not in drop), k


def discard_outputs(msl):
    """→ (msl whose returns on already-discarded paths drop dead output writes and blend guards, the number of returns cleaned).
    Tracks lexical block dominance across main0: `if (c) { discard_fragment(); }` (immutable bool `c`) marks `c` (and its pure SSA
    conjuncts) discarded for the rest of its block (and nested blocks, reset at switch `case:`/`default:`), and an unconditional
    `discard_fragment();` marks the rest of its block discarded. Contiguous pure `out.<member> = ...;` writes and `dm_blend0(out, dm_blend);`
    calls directly before `return out;` in any discarded block are dropped in place without moving control flow. Unchanged (0) when main0
    has no `discard_fragment();`, does not return `main0_out`, has its body shared already, uses `goto`, or has unbalanced braces."""
    if 'discard_fragment();' not in msl or dmsh_side.body(msl): return msl, 0
    try: e = dmsh_side.entry(msl, 'main0')
    except ValueError: return msl, 0
    if not e or e['ret'] != 'main0_out': return msl, 0
    body, k = _discard_outputs(msl[e['head']:e['end']], msl)
    return (msl[:e['head']] + body + msl[e['end']:], k) if k else (msl, 0)


_DERIV_DIRECT_RE = re.compile(r'\b(?:dfdx|dfdy|fwidth|quad_\w+)\s*\(|\.calculate_(?:un)?clamped_lod\s*\(')
_IMPLICIT_SAMPLE_RE = re.compile(r'(?:\.sample(?:_compare)?|\bdm_bs)\s*\(')
_FN_DEF_RE = re.compile(r'\b([A-Za-z_]\w*)\s*\([^;{}]*\)\s*(?:const\s*)?\n\{')


def _balanced_call_end(text, open_paren_after):
    """Return index right after the matching ')' for a '(' just before open_paren_after, or -1."""
    depth = 1
    pos = open_paren_after
    n = len(text)
    while pos < n and depth > 0:
        ch = text[pos]
        if ch == '(': depth += 1
        elif ch == ')': depth -= 1
        pos += 1
    return pos if depth == 0 else -1


def _has_implicit_sample_call(text):
    """True if text contains .sample(, .sample_compare(, or dm_bs( without explicit level( or gradient."""
    for m in _IMPLICIT_SAMPLE_RE.finditer(text):
        end = _balanced_call_end(text, m.end())
        args = text[m.end():end - 1] if end > 0 else text[m.end():]
        if 'level(' not in args and 'gradient' not in args:
            return True
    return False


def _deriv_helpers(full_msl):
    """Local helper function names in full_msl (excluding main0) that directly or transitively call implicit-LOD or derivative ops."""
    masked = _DISCARD_COMMENT.sub(lambda m: re.sub(r'[^\n]', ' ', m.group(0)), full_msl)
    bodies = {}
    for fm in FUNC_OPEN.finditer(masked):
        b = fm.start() + 1
        try: e = block_end(masked, b) + 1
        except ValueError: continue
        # Walk backwards on the header before `\n{` to extract function name
        hdr_start = max(0, fm.start() - 512)
        hdr = masked[hdr_start:fm.start()]
        # Find the parameter list closing paren at the end of header
        cp = hdr.rstrip().rfind(')')
        if cp < 0: continue
        depth, op = 0, -1
        for k in range(cp, -1, -1):
            if hdr[k] == ')': depth += 1
            elif hdr[k] == '(':
                depth -= 1
                if depth == 0: op = k; break
        if op < 0: continue
        nm = re.search(r'\b([A-Za-z_]\w*)\s*$', hdr[:op])
        if not nm: continue
        name = nm.group(1)
        if name in ('main0', 'dm_bs') or name in ('if', 'for', 'while', 'switch'): continue
        bodies.setdefault(name, []).append(masked[b:e])
    helpers = set()
    for name, b_list in bodies.items():
        for btxt in b_list:
            if _DERIV_DIRECT_RE.search(btxt) or _has_implicit_sample_call(btxt):
                helpers.add(name)
                break
    if helpers:
        changed = True
        while changed:
            changed = False
            pat = re.compile(r'\b(?:' + '|'.join(re.escape(h) for h in helpers) + r')\s*\(')
            for name, b_list in bodies.items():
                if name in helpers: continue
                if any(pat.search(btxt) for btxt in b_list):
                    helpers.add(name)
                    changed = True
    return helpers


def _line_has_implicit_deriv(line, deriv_helpers_re):
    if _DERIV_DIRECT_RE.search(line): return True
    if _has_implicit_sample_call(line): return True
    if deriv_helpers_re is not None and deriv_helpers_re.search(line): return True
    return False


def _match_discarded_return_block(m_lines, raw_lines, start, immut, defs, killed_conj_sets, ret_stmt='return out;'):
    """Match a top-level (indent 4) pure discarded early-return block starting at `start`:
    one or more nested `if (c)\n{\n...}` whose body has only dead output writes / `dm_blend0` followed by `return out;` (or `return;` for void),
    and whose accumulated conjuncts are a superset of an already-recorded discard condition.
    Returns exclusive end line index, or None."""
    n = len(m_lines)
    i = start
    ind = '    '
    conjs = frozenset()
    depth = 0
    while i + 1 < n:
        dm = _DISCARD_COND.match(m_lines[i].rstrip())
        if not dm or dm.group(1) != ind or m_lines[i + 1].rstrip() != ind + '{': break
        cs = _bool_conjuncts(dm.group(2), defs, immut)
        if cs is None: return None
        conjs = conjs | cs
        depth += 1
        ind += '    '
        i += 2
    if not depth or not any(kc <= conjs for kc in killed_conj_sets): return None
    # Inner body: optional dead output writes / dm_blend0, then `return out;` / `return;`
    while i < n:
        ms = m_lines[i].strip()
        if not ms: return None
        if ms == ret_stmt:
            if m_lines[i].rstrip() != ind + ret_stmt: return None
            i += 1
            break
        if m_lines[i][:len(m_lines[i]) - len(m_lines[i].lstrip(' \t'))] != ind: return None
        if '/*' in raw_lines[i] or '*/' in raw_lines[i] or not _is_dead_output_stmt(ms): return None
        i += 1
    else:
        return None
    # Matching closing braces from inner depth back out to indent 4
    for d in range(depth, 0, -1):
        close_ind = '    ' * d
        if i >= n or m_lines[i].rstrip() != close_ind + '}': return None
        i += 1
    # Must not be followed by an `else` clause at the same level
    j = i
    while j < n and not m_lines[j].strip(): j += 1
    if j < n and re.match(r'^    else\b', m_lines[j]): return None
    return i


def _discard_unify(body, full_msl, ret_type='main0_out'):
    """Partition main0 into barrier-free top-level segments (MIT port of seedds/nxnative 75505cb), deferring
    top-level conditional `discard_fragment();` + discarded early returns past the last convergent implicit-LOD/derivative
    op in each segment, and preserving the Metal 4 non-short-circuit `bool dm_disc = false; dm_disc |= (c);` exit shape
    for both single-discard (>= 1) and multi-discard `main0` (`main0_out` and `void`). Returns (rewritten_body, count)."""
    masked = _DISCARD_COMMENT.sub(lambda m: re.sub(r'[^\n]', ' ', m.group(0)), body)
    if re.search(r'\bgoto\b|\bdm_disc\b', masked): return body, 0
    raw_lines = body.splitlines(True)
    m_lines = masked.splitlines()
    n = len(m_lines)
    open_brace = next((idx for idx, l in enumerate(m_lines) if l.rstrip() == '{'), None)
    if open_brace is None: return body, 0
    closing_brace = n - 1
    while closing_brace > open_brace and m_lines[closing_brace].rstrip() != '}': closing_brace -= 1
    if closing_brace <= open_brace: return body, 0
    ret_stmt = 'return out;' if ret_type == 'main0_out' else 'return;'
    if ret_type == 'main0_out':
        decl_anchor = next((idx for idx, l in enumerate(m_lines) if l.rstrip() == '    main0_out out = {};'), None)
        if decl_anchor is None: return body, 0
    else:
        decl_anchor = open_brace
    immut = _immutable_bools(masked, full_msl)
    defs = _ssa_pure_defs(masked, full_msl)
    helpers = _deriv_helpers(full_msl)
    helpers_re = re.compile(r'\b(?:' + '|'.join(re.escape(h) for h in helpers) + r')\s*\(') if helpers else None

    # Locate optional final top-level `return out;` (and preceding `dm_blend0(out, dm_blend);`)
    final_ret_idx = None
    final_insert_idx = None
    j = closing_brace - 1
    while j > decl_anchor and not m_lines[j].strip(): j -= 1
    if ret_type == 'main0_out' and j > decl_anchor and m_lines[j].rstrip() == '    return out;':
        final_ret_idx = j
        final_insert_idx = j
        if j - 1 > decl_anchor and m_lines[j - 1].rstrip() == '    dm_blend0(out, dm_blend);':
            final_insert_idx = j - 1
    elif ret_type == 'void':
        final_insert_idx = closing_brace

    # Parse top-level items inside main0 (lines decl_anchor+1 .. closing_brace-1) into barrier-free segments.
    # Each segment is (items, at_func_end).
    segments = []
    cur_items = []
    cur_killed = set()

    def flush_seg(at_end=False):
        nonlocal cur_items, cur_killed
        if cur_items:
            segments.append((cur_items, at_end))
        cur_items = []
        cur_killed = set()

    i = decl_anchor + 1
    while i < closing_brace:
        ml = m_lines[i]
        mlr = ml.rstrip()
        ms = mlr.strip()
        if not ms:
            i += 1
            continue
        if final_ret_idx is not None and i == final_ret_idx:
            flush_seg(at_end=True)
            i += 1
            continue
        # 1. Top-level 4-line conditional discard: if (c) { discard_fragment(); } (no else)
        dm = _DISCARD_COND.match(mlr)
        if dm and dm.group(1) == '    ' and i + 3 < closing_brace and (
            m_lines[i + 1].rstrip() == '    {' and
            m_lines[i + 2].rstrip() == '        discard_fragment();' and
            m_lines[i + 3].rstrip() == '    }'
        ):
            k = i + 4
            while k < closing_brace and not m_lines[k].strip(): k += 1
            has_else = k < closing_brace and bool(re.match(r'^    else\b', m_lines[k]))
            cond = dm.group(2)
            cs = None if has_else else _bool_conjuncts(cond, defs, immut)
            if cs is not None:
                cur_items.append(('discard', i, i + 4, cond, cs))
                cur_killed.add(cs)
                i += 4
                continue
            # Non-standard discard (with else or mutable cond): treat as barrier and skip its block
            flush_seg(at_end=False)
            i += 4
            continue
        # 2. Top-level discarded early-return block matching an earlier discard in this segment
        if cur_killed:
            end = _match_discarded_return_block(m_lines, raw_lines, i, immut, defs, cur_killed, ret_stmt=ret_stmt)
            if end is not None:
                cur_items.append(('disc_ret', i, end))
                i = end
                continue
        # 3. Any other top-level statement or balanced `{ ... }` block (including chained `else` clauses)
        start = i
        brace_depth = 0
        opened = False
        while i < closing_brace:
            line_i = m_lines[i]
            for ch in line_i:
                if ch == '{': brace_depth += 1; opened = True
                elif ch == '}':
                    brace_depth -= 1
                    if brace_depth < 0: return body, 0
            i += 1
            if opened:
                if brace_depth == 0:
                    # Include chained `else` / `else if` blocks as one atomic top-level item
                    nxt = i
                    while nxt < closing_brace and not m_lines[nxt].strip(): nxt += 1
                    if nxt < closing_brace and re.match(r'^    else\b', m_lines[nxt]):
                        i = nxt
                        opened = False
                        continue
                    break
            else:
                # Header line like `if (...)` / `for (...)` / `while (...)` / `switch (...)` / `do` whose `{` is on next line
                if i < closing_brace and m_lines[i].strip().startswith('{'):
                    continue
                break
        if brace_depth != 0: return body, 0
        span_lines = m_lines[start:i]
        is_barrier = any(
            _UNIFY_UNSAFE.search(ln) or re.search(r'\breturn\b', ln) or ('discard_fragment' in ln)
            for ln in span_lines
        )
        if is_barrier:
            flush_seg(at_end=False)
            continue
        # Top-level (depth 1) item is convergent; check for implicit-LOD / derivative ops and `out.` accesses
        has_deriv = any(_line_has_implicit_deriv(ln, helpers_re) for ln in span_lines)
        has_out = any(re.search(r'\bout\.', ln) for ln in span_lines)
        cur_items.append(('stmt', start, i, has_deriv, has_out))
    flush_seg(at_end=(ret_type == 'void'))

    # Plan edits per segment
    disc_by_start = {}       # start -> (end, cond)
    ret_by_start = {}        # start -> (end, emit_exit_with_ret)
    insert_before = {}       # line_idx -> list[str]
    total_unified = 0

    for seg, at_end in segments:
        discards = [it for it in seg if it[0] == 'discard']
        disc_rets = [it for it in seg if it[0] == 'disc_ret']
        if not discards: continue
        first_disc = discards[0][1]
        last_disc_end = discards[-1][2]
        derivs_after = [it for it in seg if it[0] == 'stmt' and it[3] and it[1] >= first_disc]
        last_deriv_end = derivs_after[-1][2] if derivs_after else None

        if last_deriv_end is not None:
            # Deferral mode (single or multi-discard, main0_out or void): defer past last convergent derivative op in segment
            if disc_rets and disc_rets[-1][1] >= max(last_disc_end, last_deriv_end):
                # Last discarded early return sits after both the last discard and last derivative op: replace it with unified exit
                for _, a, b, cond, _ in discards:
                    disc_by_start[a] = (b, cond)
                last_r = disc_rets[-1][1]
                for _, a, b in disc_rets:
                    ret_by_start[a] = (b, a == last_r)
                total_unified += len(discards)
            else:
                exit_at = max(last_disc_end, last_deriv_end)
                # If exit lands at or after dm_blend0(out, dm_blend) before final return, insert before dm_blend0
                if at_end and final_insert_idx is not None and exit_at >= final_insert_idx:
                    exit_at = final_insert_idx
                for _, a, b, cond, _ in discards:
                    disc_by_start[a] = (b, cond)
                for _, a, b in disc_rets:
                    ret_by_start[a] = (b, False)
                emit_ret = bool(disc_rets) and not (at_end and final_insert_idx is not None and exit_at == final_insert_idx)
                if emit_ret:
                    snippet = f'    if (dm_disc)\n    {{\n        discard_fragment();\n        {ret_stmt}\n    }}\n'
                else:
                    snippet = '    if (dm_disc)\n    {\n        discard_fragment();\n    }\n'
                insert_before.setdefault(exit_at, []).append(snippet)
                total_unified += len(discards)
        else:
            # No derivative ops after discards: preserve Metal 4 multi-discard early-return workaround
            if ret_type != 'main0_out' or len(discards) < 2 or not disc_rets: continue
            if disc_rets[-1][1] >= last_disc_end:
                # Case 1: last discard has a matching discarded early-return block
                check_end = disc_rets[-1][2]
                if any(it[4] for it in seg if it[0] == 'stmt' and first_disc <= it[1] < check_end): continue
                for _, a, b, cond, _ in discards:
                    disc_by_start[a] = (b, cond)
                last_r = disc_rets[-1][1]
                for _, a, b in disc_rets:
                    ret_by_start[a] = (b, a == last_r)
                total_unified += len(discards)
            else:
                # Case 2: last discard has no early return; place single discard before final `return out;` / `dm_blend0`
                if not at_end or final_ret_idx is None or final_ret_idx < last_disc_end: continue
                if any(it[4] for it in seg if it[0] == 'stmt' and first_disc <= it[1] < last_disc_end): continue
                for _, a, b, cond, _ in discards:
                    disc_by_start[a] = (b, cond)
                for _, a, b in disc_rets:
                    ret_by_start[a] = (b, False)
                insert_before.setdefault(final_insert_idx, []).append('    if (dm_disc)\n    {\n        discard_fragment();\n    }\n')
                total_unified += len(discards)

    if not total_unified: return body, 0

    out_parts = []
    i = 0
    while i < n:
        if i in insert_before:
            out_parts.extend(insert_before[i])
        if i == decl_anchor:
            out_parts.append(raw_lines[i])
            out_parts.append('    bool dm_disc = false;\n')
            i += 1
        elif i in disc_by_start:
            end, cond = disc_by_start[i]
            out_parts.append(f'    dm_disc |= ({cond});\n')
            i = end
        elif i in ret_by_start:
            end, is_exit = ret_by_start[i]
            if is_exit:
                out_parts.append(f'    if (dm_disc)\n    {{\n        discard_fragment();\n        {ret_stmt}\n    }}\n')
            i = end
        else:
            out_parts.append(raw_lines[i])
            i += 1
    return ''.join(out_parts), total_unified


# Workaround for Apple's Metal 4 GPU compiler defect (MTL4Compiler / AGXMetalG16* on Apple M4 Pro/Max, macOS 27.2–27.2.1, Metal 32023.922, GitHub issue #1723)
# and convergent quad-derivative preservation (MIT port of seedds/nxnative 75505cb):
# when optimizing (-O1/-O2, without optnone) a fragment shader with conditional `discard_fragment();` / early-return branches (or a short-circuit `||`
# multi-predecessor CFG diamond into `discard_fragment(); return out;`), MTL4Compiler can miscompile the execution mask on divergent 2x2 quads, and an early
# discard before an implicit-LOD sample or derivative op corrupts quad derivatives. Accumulating top-level discard predicates within each barrier-free segment
# using non-short-circuit bitwise `|=` into `bool dm_disc` and deferring the exit past the last convergent implicit-LOD/derivative op preserves quad derivatives
# and compiles cleanly on both Metal 3 and Metal 4.
def discard_unify(msl):
    """→ (msl with top-level conditional discards unified/deferred per barrier-free segment using `bool dm_disc`, number of unified discards).
    Supports both single-discard (>= 1, when followed by a convergent implicit-LOD/derivative op) and multi-discard `main0` (`main0_out` and `void`).
    Unchanged (0) when main0 has no `discard_fragment();`, has its body shared already, uses `goto`, or no segment qualifies."""
    if 'discard_fragment();' not in msl or dmsh_side.body(msl): return msl, 0
    try: e = dmsh_side.entry(msl, 'main0')
    except ValueError: return msl, 0
    if not e or e['ret'] not in ('main0_out', 'void'): return msl, 0
    body, k = _discard_unify(msl[e['head']:e['end']], msl, ret_type=e['ret'])
    return (msl[:e['head']] + body + msl[e['end']:], k) if k else (msl, 0)


# A discard whose path goes on to the shader's normal end: one discard at the end instead. Maxwell's `KIL` marks the pixel and the program runs on; a game's compiler often emits no
# `EXIT` after it, so the translated main0 calls `discard_fragment()` near its top and then computes and writes every output (The Witcher 3: Wild Hunt — Nintendo Switch 2 Edition's
# leaves, `f9ea0474b0ead39f`: two discards, then 1,240 lines of MSL with eight more samples and one `return out;`). Apple's optimizing compiler gets that wrong on Apple GPUs
# (measured on an M2 Max, macOS 27.2.1, metal 32023.928, GitHub issue #4235): the discarded pixels do not keep what is behind them, they take whatever the tile memory held, other
# tiles of other passes, differently in every frame. The same source at -O0 is right, and so is this one. discard_outputs and discard_unify take the shapes with a discarded early
# return; they leave this one alone. See docs/reference/shaders.md, A discard that the shader runs on from.
_LATE_BODY_UNSAFE = re.compile(r'\bgoto\b|\bdm_late\b')
_LATE_LANE_UNSAFE = re.compile(r'\b(?:simd_\w+|quad_(?:all|any|ballot|is_|vote)\w*|spvSubgroup\w*)\s*\(|\bsimd_is_helper_thread\b')
_LATE_STORE = re.compile(r'\batomic_\w+\s*\(|\.write\s*\(|\.atomic_\w+\s*\(|\baccess::(?:write|read_write)\b')
# The host's own read mark (dmsh_reflect.py POOL_MARK) is no store of the game's: it records that a texture was sampled, which a pixel discarded after the sample did too
_LATE_POOL_MARK = re.compile(r'^template<typename P> [^\n]*\bdm_pool_mark\([^\n]*\n\{\n.*?^\}\n', re.M | re.S)
_LATE_UNSAFE_ARR = re.compile(r'(?:template<[^>]*>\s*)?\bstruct spvUnsafeArray\s*\{')
_LATE_CONST_DEVICE = re.compile(r'\b(?:const\s+device|device\s+const)\b')
_LATE_DEVICE = re.compile(r'\b(?:device|coherent)\b')


def _strip_unsafe_array(code):
    while True:
        m = _LATE_UNSAFE_ARR.search(code)
        if not m: return code
        try: end = block_end(code, m.end() - 1) + 1
        except ValueError: return code
        code = code[:m.start()] + code[end:]


def _writes_memory(code):   # whether comment-stripped msl can store anything but its outputs: a pixel discarded at the end would make stores a discarded pixel must not make
    code = _strip_unsafe_array(_LATE_POOL_MARK.sub('', code))
    return bool(_LATE_STORE.search(code)) or bool(_LATE_DEVICE.search(_LATE_CONST_DEVICE.sub('', code)))


def discard_late(msl):
    """→ (msl whose discards are noted in `dm_late` and made once, before main0's single `return out;`, the number of discards moved).
    Only for a single-exit `main0_out main0(...)` that writes an output after a discard and stores to no memory. Implicit-LOD samples keep their quads,
    since no pixel leaves earlier than it did, and restricting to a single `return out;` avoids introducing multiple discard-return branches (Metal 4 #1723)
    or rewriting single-discard early-return shaders that `discard_unify` intentionally left untouched.
    Unchanged (0) when a discard is already followed by its own return (discard_unify's exits), when `main0` has more than one `return`, has its body
    shared already, returns anything but `main0_out`, uses `goto`, or uses subgroup/quad-vote/helper-lane queries."""
    if 'discard_fragment();' not in msl or dmsh_side.body(msl): return msl, 0
    try: e = dmsh_side.entry(msl, 'main0')
    except ValueError: return msl, 0
    if not e or e['ret'] != 'main0_out': return msl, 0
    body = msl[e['head']:e['end']]; masked = _DISCARD_COMMENT.sub(lambda m: re.sub(r'[^\n]', ' ', m.group(0)), body)
    code = _DISCARD_COMMENT.sub(' ', msl)
    if _LATE_BODY_UNSAFE.search(masked) or _LATE_LANE_UNSAFE.search(code) or _writes_memory(code): return msl, 0
    raw, lines = body.splitlines(True), masked.splitlines()
    decl = next((i for i, l in enumerate(lines) if l.rstrip() == '    main0_out out = {};'), None)
    calls = [i for i, l in enumerate(lines) if 'discard_fragment' in l]
    if decl is None or not calls or calls[0] < decl or any(lines[i].strip() != 'discard_fragment();' for i in calls): return msl, 0
    if not any(re.search(r'\bout\.', l) for l in lines[calls[0]:]): return msl, 0
    if any(next((l.strip() for l in lines[i + 1:] if l.strip()), '') == 'return out;' for i in calls): return msl, 0
    rets = [i for i, l in enumerate(lines) if re.search(r'\breturn\b', l)]
    if len(rets) != 1 or lines[rets[0]].strip() != 'return out;': return msl, 0
    # a return under an unbraced `if` has no room for the discard before it
    insert = rets[0]
    prev = insert - 1
    while prev >= 0 and not lines[prev].strip(): prev -= 1
    if prev >= 0 and lines[prev].strip() == 'dm_blend0(out, dm_blend);':
        insert = prev
        prev -= 1
        while prev >= 0 and not lines[prev].strip(): prev -= 1
    if prev < 0 or lines[prev].strip()[-1:] not in (';', '{', '}', ':'): return msl, 0
    ind = raw[rets[0]][:len(raw[rets[0]]) - len(raw[rets[0]].lstrip())]
    call_set = set(calls)
    parts = []
    for i, l in enumerate(raw):
        if i == insert: parts.append(f'{ind}if (dm_late)\n{ind}{{\n{ind}    discard_fragment();\n{ind}    return out;\n{ind}}}\n')
        parts.append(l.replace('discard_fragment();', 'dm_late = true;', 1) if i in call_set else l)
        if i == decl: parts.append('    bool dm_late = false;\n')
    return msl[:e['head']] + ''.join(parts) + msl[e['end']:], len(calls)

def blend_zero(msl):
    """→ (msl with dm_blend0(out, dm_blend); before each `return out;` line of main0, the word as main0's last parameter and the helpers before main0, the number of returns guarded).
    Unchanged (0) when main0 has no float4 colour output, is not of a shape dmsh_side.entry knows, has its body shared already, or returns other than on a line of its own"""
    st = re.search(r'struct main0_out\s*\{(.*?)\};', msl, re.S)
    cols = [(nm, int(c)) for ty, nm, c in re.findall(r'^\s*(\w+)\s+(\w+)\s*\[\[color\((\d+)\)\]\];', st.group(1), re.M) if ty == 'float4'] if st else []   # not index(1): a second blend source
    if not cols or 'dm_blend0(' in msl or f'[[buffer({abi.BLEND_BUFFER})]]' in msl or dmsh_side.body(msl): return msl, 0
    try: e = dmsh_side.entry(msl, 'main0')
    except ValueError: return msl, 0
    if not e or e['ret'] != 'main0_out': return msl, 0
    body = msl[e['head']:e['end']]
    n = len(re.findall(r'\breturn\b', body))
    body, k = re.subn(r'^([ \t]*)return out;$', lambda m: f'{m.group(1)}dm_blend0(out, dm_blend);\n{m.group(1)}return out;', body, flags=re.M)
    if not k or k != n: return msl, 0
    bits, rb = abi.BLEND_ZERO_BITS, abi.BLEND_ROUND_BITS
    helper = BLEND_ZERO % ((1 << bits) - 1, (1 << rb) - 1, abi.ROUND_F16, abi.ROUND_8, abi.ROUND_16,
                           ''.join(f'    dm_o.{nm} = dm_rop(dm_bz(dm_o.{nm}, m >> {bits * c}u), r >> {rb * c}u);\n' for nm, c in cols))
    return msl[:e['start']] + helper + '\n' + msl[e['start']:e['head'] - 1] + (', ' if e['params'] else '') + BLEND_ZERO_PARAM + ')' + body + msl[e['end']:], k


# ---- Native SHFL.{IDX,UP,DOWN,BFLY} lowering (Wave 62) ----
# SPIRV-Cross lowers Maxwell/Ampere SHFL.{IDX,UP,DOWN,BFLY} through an inlined helper `_N(val, b, c, valid, gl_SubgroupInvocationID)`
# that computes segment bounds, calls `spvSubgroupShuffle(as_type<float>(val), lane)`, and passes `gl_SubgroupInvocationID` through
# `as_type<int>(as_type<float>(gl_SubgroupInvocationID))`. For eligible compile-time constant masks on SIMD-capable stages (fragment,
# kernel, [[mesh]], [[object]] — never vertex), lower directly to native Apple GPU quad_shuffle_xor / simd_shuffle_{xor,up,down,}
# through concise type-safe static inline helpers while preserving exact Maxwell valid-predicate and out-of-range lane semantics.
_SHFL_VERTEX_RE = re.compile(r'^(?:\[\[[^\]]*\]\]\s*)*vertex\s', re.M)
_SHFL_SIMD_STAGE_RE = re.compile(r'^(?:\[\[[^\]]*\]\]\s*)*(?:fragment|kernel)\s|^[ \t]*\[\[(?:mesh|object)\]\]', re.M)
_SHFL_HELPER_RE = re.compile(
    r'(?:^[ \t]*static\s+inline\s+__attribute__\(\(always_inline\)\)[ \t]*\n)?'
    r'^[ \t]*(?:static\s+inline\s+__attribute__\(\(always_inline\)\)\s+)?'
    r'(float|int|uint)\s+(_\d+)\(\s*'
    r'thread\s+const\s+(float|int|uint)&\s+(_\d+)\s*,\s*'
    r'thread\s+const\s+(?:int|uint)&\s+(_\d+)\s*,\s*'
    r'thread\s+const\s+(?:int|uint)&\s+(_\d+)\s*,\s*'
    r'thread\s+(?:int|uint)&\s+(_\d+)\s*,\s*'
    r'(?:thread\s+)?uint&?\s+(gl_SubgroupInvocationID)\s*\)[ \t]*\n\{\n',
    re.M,
)
_SHFL_LANE_BITCAST = 'as_type<int>(as_type<float>(gl_SubgroupInvocationID))'
_SHFL_LANE_CLEAN = 'int(gl_SubgroupInvocationID)'
_SHFL_INT_DECL_RE = re.compile(r'^[ \t]*(?:const\s+)?(?:int|uint)\s+(_\d+)\s*=\s*([^;\n]+);$', re.M)
_SPV_SHFL_DEF_RE = re.compile(
    r'(?:^[ \t]*template<[^>\n]*>[ \t]*\n)?'
    r'^[ \t]*inline[ \t]+[^\n]*\bspvSubgroupShuffle\([^\n]*\n\{\n',
    re.M,
)

_SHFL_NATIVE_HELPERS = {
    'dm_simd_shfl_qbfly': (
        'template<typename T, typename P> static inline __attribute__((always_inline)) T dm_simd_shfl_qbfly(T v, ushort b, thread P& valid)\n'
        '{\n'
        '    valid = P(-1);\n'
        '    return quad_shuffle_xor(v, b);\n'
        '}\n'
    ),
    'dm_simd_shfl_bfly': (
        'template<typename T, typename I, typename P> static inline __attribute__((always_inline)) T dm_simd_shfl_bfly(T v, I idx, thread P& valid, uint lane)\n'
        '{\n'
        '    valid = P(-1);\n'
        '    return simd_shuffle(v, ushort((lane ^ uint(idx)) & 31u));\n'
        '}\n'
    ),
    'dm_simd_shfl_idx': (
        'template<typename T, typename I, typename P> static inline __attribute__((always_inline)) T dm_simd_shfl_idx(T v, I idx, thread P& valid)\n'
        '{\n'
        '    valid = P(-1);\n'
        '    return simd_shuffle(v, ushort(uint(idx) & 31u));\n'
        '}\n'
    ),
    'dm_simd_shfl_up': (
        'template<typename T, typename I, typename P> static inline __attribute__((always_inline)) T dm_simd_shfl_up(T v, I idx, thread P& valid, uint lane)\n'
        '{\n'
        '    uint d = uint(idx) & 31u;\n'
        '    bool ok = lane >= d;\n'
        '    valid = ok ? P(-1) : P(0);\n'
        '    T r = simd_shuffle(v, ushort(ok ? (lane - d) : lane));\n'
        '    return ok ? r : v;\n'
        '}\n'
    ),
    'dm_simd_shfl_down': (
        'template<typename T, typename I, typename P> static inline __attribute__((always_inline)) T dm_simd_shfl_down(T v, I idx, thread P& valid, uint lane)\n'
        '{\n'
        '    uint d = uint(idx) & 31u;\n'
        '    bool ok = (lane + d) <= 31u;\n'
        '    valid = ok ? P(-1) : P(0);\n'
        '    T r = simd_shuffle(v, ushort(ok ? (lane + d) : lane));\n'
        '    return ok ? r : v;\n'
        '}\n'
    ),
}


def _parse_int_lit(expr):
    s = expr.strip()
    while s.startswith('(') and s.endswith(')'):
        inner = s[1:-1].strip()
        if not inner: return None
        s = inner
    if s.endswith(('u', 'U')): s = s[:-1]
    if not re.fullmatch(r'-?(?:0[xX][0-9a-fA-F]+|\d+)', s): return None
    try: return int(s, 0)
    except ValueError: return None


def _classify_shfl_helper(body, p_b, p_c, p_valid):
    if 'spvSubgroupShuffle(' not in body: return None
    if not re.search(rf'\b{re.escape(p_c)}\)?\s*>>\s*(?:uint\(8\)|8u?)', body): return None
    if not re.search(rf'\b{re.escape(p_valid)}\s*=\s*_\d+\s*\?\s*\(?-1\)?\s*:\s*0u?\s*;', body): return None
    idx_names = [rf'\(\s*{re.escape(p_b)}\s*&\s*31u?\s*\)', rf'{re.escape(p_b)}\s*&\s*31u?']
    m_idx = re.search(rf'\b(?:u?int)\s+(_\d+)\s*=\s*{re.escape(p_b)}\s*&\s*31u?\s*;', body)
    if m_idx: idx_names.append(re.escape(m_idx.group(1)))
    idx_pat = '(?:' + '|'.join(idx_names) + ')'
    if re.search(rf'\(\s*{idx_pat}\s*&\s*\(~_\d+\)\s*\)\s*\|', body) and '<= uint(' in body:
        return 'IDX'
    if re.search(rf'_\d+\s*\^\s*{idx_pat}', body) and '<= uint(' in body:
        return 'BFLY'
    if re.search(rf'_\d+\s*\+\s*{idx_pat}', body) and '<= uint(' in body:
        return 'DOWN'
    if re.search(rf'_\d+\s*-\s*{idx_pat}', body) and '>=' in body:
        return 'UP'
    return None


def _strip_unused_spv_shfl(msl):
    if 'spvSubgroupShuffle' not in msl: return msl
    spans = []
    for m in _SPV_SHFL_DEF_RE.finditer(msl):
        try: end = block_end(msl, m.end() - 2) + 1
        except ValueError: continue
        while end < len(msl) and msl[end] == '\n': end += 1
        spans.append((m.start(), end))
    if not spans: return msl
    parts, pos = [], 0
    for a, b in spans:
        parts.append(msl[pos:a]); pos = b
    parts.append(msl[pos:])
    outside = ''.join(parts)
    return outside if 'spvSubgroupShuffle' not in outside else msl


def shfl_native(msl: str) -> 'tuple[str, int]':
    """Lower eligible SPIRV-Cross SHFL.{IDX,UP,DOWN,BFLY} helpers to native Apple GPU simd_shuffle_* / quad_shuffle_xor.
    Returns (rewritten_msl, count). Never emits simd_* or quad_* intrinsics in vertex shaders."""
    if 'spvSubgroupShuffle' not in msl: return msl, 0
    if _SHFL_VERTEX_RE.search(msl) or not _SHFL_SIMD_STAGE_RE.search(msl): return msl, 0
    helpers = {}
    helper_spans = []
    for m in _SHFL_HELPER_RE.finditer(msl):
        ret_t, fname, val_t, _p_val, p_b, p_c, p_valid, _p_lane = m.groups()
        if ret_t != val_t: continue
        try: end = block_end(msl, m.end() - 2) + 1
        except ValueError: continue
        body = msl[m.end() - 2:end]
        mode = _classify_shfl_helper(body, p_b, p_c, p_valid)
        if not mode: continue
        helpers[fname] = {'mode': mode, 'val_t': val_t, 'start': m.start(), 'end': end, 'bitcast': _SHFL_LANE_BITCAST in body}
        helper_spans.append((m.start(), end))
    if not helpers: return msl, 0
    # Pass 1: clean as_type<int>(as_type<float>(gl_SubgroupInvocationID)) inside every recognized shuffle helper
    out, pos = [], 0
    for fname in sorted(helpers, key=lambda k: helpers[k]['start']):
        h = helpers[fname]
        seg = msl[h['start']:h['end']]
        if h['bitcast']:
            seg = seg.replace(_SHFL_LANE_BITCAST, _SHFL_LANE_CLEAN)
        out.append(msl[pos:h['start']]); out.append(seg); pos = h['end']
    out.append(msl[pos:])
    msl = ''.join(out)
    # Recompute helper spans after bitcast cleanup
    helper_by_name = {}
    helper_bodies = set()
    for m in _SHFL_HELPER_RE.finditer(msl):
        fname = m.group(2)
        if fname not in helpers: continue
        try: end = block_end(msl, m.end() - 2) + 1
        except ValueError: continue
        helper_by_name[fname] = (m.start(), end)
        helper_bodies.add(m.end() - 2)
    call_re = re.compile(r'\b(' + '|'.join(re.escape(k) for k in helper_by_name) + r')\s*\(')
    used_native = []
    lowered = 0
    # Pass 2: rewrite eligible constant-mask call sites inside every non-shuffle top-level function
    out, pos = [], 0
    for fm in FUNC_OPEN.finditer(msl):
        b = fm.start() + 1
        if b < pos or b in helper_bodies: continue
        try: e = block_end(msl, b) + 1
        except ValueError: continue
        body = msl[b:e]
        if not call_re.search(body): continue
        writes, addr = _ssa_writes_and_addr(body)
        # Variables passed as out-param (4th arg) of any shuffle call are mutated and not constant
        out_args = set()
        calls_in_body = []
        for cm in call_re.finditer(body):
            end_c = dmsh_side._close(body, cm.end(), '(', ')')
            if end_c < 0: continue
            args = split_params(body[cm.end():end_c - 1])
            if len(args) != 5: continue
            calls_in_body.append((cm.start(), end_c, cm.group(1), args))
            if re.fullmatch(r'_\d+', args[3]): out_args.add(args[3])
        if not calls_in_body: continue
        const_ints = {}
        for dm in _SHFL_INT_DECL_RE.finditer(body):
            v, rhs = dm.group(1), dm.group(2)
            if writes[v] != 1 or v in addr or v in out_args: continue
            val = _parse_int_lit(rhs)
            if val is not None: const_ints[v] = val
        def resolve_int(expr, ci=const_ints):
            e_s = expr.strip()
            if e_s in ci: return ci[e_s]
            return _parse_int_lit(e_s)
        b_out, b_pos = [], 0
        for c_start, c_end, fname, args in calls_in_body:
            if c_start < b_pos: continue
            c_val = resolve_int(args[2])
            if c_val is None: continue
            c_u32 = c_val & 0xffffffff
            clamp = c_u32 & 0x1f
            seg = (c_u32 >> 8) & 0x1f
            b_val = resolve_int(args[1])
            const_b = (b_val & 0x1f) if b_val is not None else None
            mode = helpers[fname]['mode']
            repl, helper_name = None, None
            if mode == 'BFLY':
                if const_b in (1, 2, 3) and ((seg == 0 and clamp == 31) or (seg == 0x1c and (clamp & 3) == 3)):
                    helper_name = 'dm_simd_shfl_qbfly'
                    repl = f'{helper_name}({args[0]}, ushort({const_b}u), {args[3]})'
                elif seg == 0 and clamp == 31:
                    helper_name = 'dm_simd_shfl_bfly'
                    repl = f'{helper_name}({args[0]}, {args[1]}, {args[3]}, {args[4]})'
            elif mode == 'IDX' and seg == 0 and clamp == 31:
                helper_name = 'dm_simd_shfl_idx'
                repl = f'{helper_name}({args[0]}, {args[1]}, {args[3]})'
            elif mode == 'UP' and seg == 0 and clamp == 0:
                helper_name = 'dm_simd_shfl_up'
                repl = f'{helper_name}({args[0]}, {args[1]}, {args[3]}, {args[4]})'
            elif mode == 'DOWN' and seg == 0 and clamp == 31:
                helper_name = 'dm_simd_shfl_down'
                repl = f'{helper_name}({args[0]}, {args[1]}, {args[3]}, {args[4]})'
            if repl is None: continue
            b_out.append(body[b_pos:c_start]); b_out.append(repl); b_pos = c_end
            lowered += 1
            if helper_name not in used_native: used_native.append(helper_name)
        if b_out:
            b_out.append(body[b_pos:])
            out.append(msl[pos:b]); out.append(''.join(b_out)); pos = e
    if out:
        out.append(msl[pos:])
        msl = ''.join(out)
    # Pass 3: strip original SPIRV-Cross shuffle helpers with zero remaining call sites
    cleaned_kept = 0
    for fname in list(helpers):
        m_def = next((m for m in _SHFL_HELPER_RE.finditer(msl) if m.group(2) == fname), None)
        if not m_def: continue
        try: end = block_end(msl, m_def.end() - 2) + 1
        except ValueError: continue
        end_ws = end
        while end_ws < len(msl) and msl[end_ws] == '\n': end_ws += 1
        outside = msl[:m_def.start()] + msl[end_ws:]
        if not re.search(rf'\b{re.escape(fname)}\s*\(', outside):
            msl = outside
        elif helpers[fname]['bitcast']:
            cleaned_kept += 1
    # Pass 4: strip spvSubgroupShuffle if no longer referenced anywhere
    msl = _strip_unused_spv_shfl(msl)
    # Pass 5: emit needed static inline native helpers once before main0 (right after `using namespace metal;`)
    if used_native:
        block = ''.join(_SHFL_NATIVE_HELPERS[n] for n in used_native if f'T {n}(' not in msl)
        if block:
            head = re.search(r'^using namespace metal;\n', msl, re.M)
            if head:
                msl = msl[:head.end()] + '\n' + block + msl[head.end():]
            else:
                m_entry = _SHFL_SIMD_STAGE_RE.search(msl)
                at = m_entry.start() if m_entry else 0
                msl = msl[:at] + block + '\n' + msl[at:]
    return msl, lowered + cleaned_kept


# ---- Native FSWZADD constant-swizzle folding (Wave 62) ----
# Ryujinx lowers Maxwell/Ampere FSWZADD as dynamic indexing into two constant `float4` multiplier LUTs
# (`float4(1.0, -1.0, 1.0, 0.0)` and `float4(1.0, 1.0, -1.0, 1.0)`) indexed by `(mask >> ((lane & 3u) << 1u)) & 3u`
# (or two custom `float4` LUTs indexed directly by `gl_SubgroupInvocationID & 3u`) feeding `a * m_a + b * m_b`.
# Fold all constant {-1.0, 0.0, 1.0} quad-lane patterns into zero-LUT, zero-multiply pure algebra (uniform) or
# branchless `select(..., (gl_SubgroupInvocationID & 1u/2u) != 0u)` (1-bit X/Y derivative or 2-level general quad),
# also avoiding IEEE `0.0 * +-Inf -> NaN` on drop-operand lanes.
_FSWZ_LUT_DECL_RE = re.compile(r'^[ \t]*(?:const(?:ant)?\s+)?float4\s+(_\d+)\s*=\s*float4\(([^()\n]+)\);$', re.M)
_FSWZ_SHIFT_DECL_RE = re.compile(
    r'^[ \t]*(?:const\s+)?u?int\s+(_\d+)\s*=\s*\(?\s*gl_SubgroupInvocationID\s*&\s*3u?\s*\)?\s*<<\s*(?:1u?|uint\(1\))\s*;$',
    re.M,
)
_FSWZ_MASK_IDX_DECL_RE = re.compile(
    r'^[ \t]*(?:const\s+)?u?int\s+(_\d+)\s*=\s*\(?\s*(\d+|0[xX][0-9a-fA-F]+)u?\s*>>\s*'
    r'\(?\s*(?:\(?\s*gl_SubgroupInvocationID\s*&\s*3u?\s*\)?\s*<<\s*(?:1u?|uint\(1\))|(_\d+))\s*\)?\s*\)?\s*&\s*3u?\s*;$',
    re.M,
)
_FSWZ_LANE_IDX_DECL_RE = re.compile(
    r'^[ \t]*(?:const\s+)?u?int\s+(_\d+)\s*=\s*\(?\s*gl_SubgroupInvocationID\s*&\s*3u?\s*\)?\s*;$',
    re.M,
)
_FSWZ_INLINE_MASK_RE = re.compile(
    r'^\(?\s*(\d+|0[xX][0-9a-fA-F]+)u?\s*>>\s*'
    r'\(?\s*(?:\(?\s*gl_SubgroupInvocationID\s*&\s*3u?\s*\)?\s*<<\s*(?:1u?|uint\(1\))|(_\d+))\s*\)?\s*\)?\s*&\s*3u?$'
)
_FSWZ_INLINE_LANE_RE = re.compile(r'^\(?\s*gl_SubgroupInvocationID\s*&\s*3u?\s*\)?$')
_FSWZ_LUT_INDEX_RE = re.compile(r'(?:float4\(([^()\n]+)\)|(_\d+))\[([^\[\]\n]+)\]')
_FSWZ_PURE_OP_BAD = re.compile(r'(?<![=!<>])=(?!=)|\+\+|--|\batomic_\w+|\.write\s*\(')
_FSWZ_SCALAR_DECL_RE = re.compile(r'^[ \t]*(?:const\s+)?float\s+(_\d+)\s*=\s*([^;\n]+);$', re.M)


def _parse_fswz_lut(text):
    parts = [p.strip() for p in text.split(',')]
    if len(parts) != 4: return None
    vals = []
    for p in parts:
        while p.startswith('(') and p.endswith(')'): p = p[1:-1].strip()
        if p.endswith(('f', 'F')): p = p[:-1]
        try: v = float(p)
        except ValueError: return None
        if v not in (-1.0, 0.0, 1.0): return None
        vals.append(0.0 if v == 0.0 else v)
    return tuple(vals)


def _fswz_term(a, b, mx, my):
    def wrap(e):
        e = e.strip()
        return e if re.fullmatch(r'[A-Za-z_]\w*(?:\.[xyzw]+)?', e) else f'({e})'
    wa, wb = wrap(a), wrap(b)
    if mx == 1.0 and my == 1.0: return f'({wa} + {wb})'
    if mx == 1.0 and my == -1.0: return f'({wa} - {wb})'
    if mx == -1.0 and my == 1.0: return f'({wb} - {wa})'
    if mx == -1.0 and my == -1.0: return f'(-{wa} - {wb})'
    if mx == 1.0 and my == 0.0: return wa
    if mx == -1.0 and my == 0.0: return f'(-{wa})'
    if mx == 0.0 and my == 1.0: return wb
    if mx == 0.0 and my == -1.0: return f'(-{wb})'
    return '0.0f'


def _fswz_build_expr(a, b, lut_a, lut_b, idx_info):
    kind, mask = idx_info
    if kind == 'mask':
        pairs = [(lut_a[(mask >> (2 * q)) & 3], lut_b[(mask >> (2 * q)) & 3]) for q in range(4)]
    else:
        pairs = [(lut_a[q], lut_b[q]) for q in range(4)]
    e0, e1, e2, e3 = [_fswz_term(a, b, mx, my) for mx, my in pairs]
    if e0 == e1 == e2 == e3:
        return e0
    if e0 == e2 and e1 == e3:
        return f'select({e0}, {e1}, (gl_SubgroupInvocationID & 1u) != 0u)'
    if e0 == e1 and e2 == e3:
        return f'select({e0}, {e2}, (gl_SubgroupInvocationID & 2u) != 0u)'
    lo = e0 if e0 == e1 else f'select({e0}, {e1}, (gl_SubgroupInvocationID & 1u) != 0u)'
    hi = e2 if e2 == e3 else f'select({e2}, {e3}, (gl_SubgroupInvocationID & 1u) != 0u)'
    return f'select({lo}, {hi}, (gl_SubgroupInvocationID & 2u) != 0u)'


def _strip_outer_parens(s):
    s = s.strip()
    while s.startswith('(') and s.endswith(')'):
        depth, wraps = 0, True
        for i, ch in enumerate(s):
            if ch == '(': depth += 1
            elif ch == ')': depth -= 1
            if depth == 0 and i != len(s) - 1:
                wraps = False
                break
        if not wraps: break
        s = s[1:-1].strip()
    return s


def _split_top_binop(expr, op):
    """Split `expr` into (lhs, rhs) on a single top-level binary `op` ('+' or '*'), or None."""
    depth, splits = 0, []
    for i, ch in enumerate(expr):
        if ch in '([': depth += 1
        elif ch in ')]': depth -= 1
        elif depth == 0 and ch == op:
            # Skip unary +/- right after start or operator
            prev = expr[:i].rstrip()
            if op == '+' and (not prev or prev[-1] in '([,+-*/&|^?:='): continue
            splits.append(i)
    if len(splits) != 1: return None
    idx = splits[0]
    return expr[:idx].strip(), expr[idx + 1:].strip()


def _extract_top_expr_left(text, star_pos):
    """Scan left from `star_pos` across balanced parens/brackets for a single primary/multiplicative operand."""
    j = star_pos - 1
    while j >= 0 and text[j] in ' \t': j -= 1
    if j < 0: return None
    end = j + 1
    depth = 0
    while j >= 0:
        ch = text[j]
        if ch in ')]': depth += 1
        elif ch in '([':
            if depth == 0: break
            depth -= 1
        elif depth == 0 and ch in ';,+?:=&|^\n':
            break
        elif depth == 0 and ch == '-':
            # Allow unary minus only at start of operand
            k = j - 1
            while k >= 0 and text[k] in ' \t': k -= 1
            if k < 0 or text[k] in '([,;+?:=&|^\n':
                j -= 1
                continue
            break
        j -= 1
    start = j + 1
    while start < end and text[start] in ' \t': start += 1
    return (start, text[start:end].strip()) if start < end else None


def _extract_top_expr_right(text, start_pos):
    """Scan right from `start_pos` across balanced parens/brackets for a single primary/multiplicative operand."""
    n = len(text)
    j = start_pos
    while j < n and text[j] in ' \t': j += 1
    if j >= n: return None
    s0 = j
    depth = 0
    while j < n:
        ch = text[j]
        if ch in '([': depth += 1
        elif ch in ')]':
            if depth == 0: break
            depth -= 1
        elif depth == 0 and ch in ';,+?:=&|^\n':
            break
        elif depth == 0 and ch == '-' and j > s0:
            break
        j += 1
    end = j
    while end > s0 and text[end - 1] in ' \t': end -= 1
    return (end, text[s0:end].strip()) if s0 < end else None


def _fswzadd_fold_body(body, global_luts=None):
    writes, addr = _ssa_writes_and_addr(body)
    def is_ssa(v): return writes[v] == 1 and v not in addr
    luts = dict(global_luts) if global_luts else {}
    local_luts = set()
    for m in _FSWZ_LUT_DECL_RE.finditer(body):
        v, inner = m.group(1), m.group(2)
        if not is_ssa(v): continue
        parsed = _parse_fswz_lut(inner)
        if parsed is not None:
            luts[v] = parsed
            local_luts.add(v)
    shifts = {m.group(1) for m in _FSWZ_SHIFT_DECL_RE.finditer(body) if is_ssa(m.group(1))}
    idx_vars = {}
    for m in _FSWZ_MASK_IDX_DECL_RE.finditer(body):
        v, mask_s, sh_v = m.group(1), m.group(2), m.group(3)
        if not is_ssa(v): continue
        if sh_v and sh_v not in shifts: continue
        idx_vars[v] = ('mask', int(mask_s, 0))
    for m in _FSWZ_LANE_IDX_DECL_RE.finditer(body):
        v = m.group(1)
        if is_ssa(v): idx_vars[v] = ('lane', None)
    def resolve_idx(expr):
        s = _strip_outer_parens(expr)
        if s in idx_vars: return idx_vars[s]
        mm = _FSWZ_INLINE_MASK_RE.match(s)
        if mm:
            if mm.group(2) and mm.group(2) not in shifts: return None
            return ('mask', int(mm.group(1), 0))
        if _FSWZ_INLINE_LANE_RE.match(s):
            return ('lane', None)
        return None
    def resolve_lut_access(text):
        m = _FSWZ_LUT_INDEX_RE.fullmatch(_strip_outer_parens(text))
        if not m: return None
        lut = _parse_fswz_lut(m.group(1)) if m.group(1) is not None else luts.get(m.group(2))
        if lut is None: return None
        idx_info = resolve_idx(m.group(3))
        if idx_info is None: return None
        return lut, idx_info
    def parse_mul_term(text, lut_loads):
        s = _strip_outer_parens(text)
        sp = _split_top_binop(s, '*')
        if not sp: return None
        lhs, rhs = sp
        for op_s, lut_s in ((lhs, rhs), (rhs, lhs)):
            la = resolve_lut_access(lut_s)
            if la is None and _strip_outer_parens(lut_s) in lut_loads:
                la = lut_loads[_strip_outer_parens(lut_s)]
            if la is not None and not _FSWZ_PURE_OP_BAD.search(op_s):
                return op_s.strip(), la[0], la[1]
        return None

    # Pass A: inline `(a * LUT_A[idx]) + (b * LUT_B[idx])` anywhere in expressions
    lut_loads = {}
    for m in _FSWZ_SCALAR_DECL_RE.finditer(body):
        v, rhs = m.group(1), m.group(2).strip()
        if not is_ssa(v): continue
        la = resolve_lut_access(rhs)
        if la is not None: lut_loads[v] = la
    folded_count = 0
    # Scan every `+` in body that sits between two multiplicative LUT terms
    edits = []
    pos = 0
    while True:
        plus = body.find('+', pos)
        if plus < 0: break
        pos = plus + 1
        # Avoid `++` or `+=`
        if (plus > 0 and body[plus - 1] == '+') or (plus + 1 < len(body) and body[plus + 1] in '+='): continue
        left_res = _extract_top_expr_left(body, plus)
        right_res = _extract_top_expr_right(body, plus + 1)
        if not left_res or not right_res: continue
        l_start, l_text = left_res
        r_end, r_text = right_res
        t1 = parse_mul_term(l_text, lut_loads)
        t2 = parse_mul_term(r_text, lut_loads)
        if not t1 or not t2 or t1[2] != t2[2]: continue
        if edits and l_start < edits[-1][1]: continue
        repl = _fswz_build_expr(t1[0], t2[0], t1[1], t2[1], t1[2])
        edits.append((l_start, r_end, repl))
    if edits:
        parts, p = [], 0
        for a, b, repl in edits:
            parts.append(body[p:a]); parts.append(repl); p = b
        parts.append(body[p:])
        body = ''.join(parts)
        folded_count += len(edits)

    # Pass B: split-temporary form (`float _pa = a * lutA[idx]; float _pb = b * lutB[idx]; ... _pa + _pb ...`)
    def _op_is_immutable(op_s):
        cleaned = re.sub(r'\bas_type<\s*[^<>]+\s*>', '', op_s)
        if '[' in cleaned or '->' in cleaned:
            return False
        for id_m in re.finditer(r'(?<!\.)\b([A-Za-z_]\w*)\b(?!\s*\()', cleaned):
            name = id_m.group(1)
            if re.fullmatch(r'_\d+', name):
                if not is_ssa(name):
                    return False
            elif name not in ('true', 'false', 'float', 'int', 'uint'):
                return False
        return True

    def _pass_b_precedence_ok(src, start, end):
        li = start - 1
        while li >= 0 and src[li] in ' \t': li -= 1
        if li >= 0:
            lch = src[li]
            if lch in '([{,;=?:\n':
                pass
            elif lch == '+':
                if li > 0 and src[li - 1] == '+': return False
            elif lch.isalnum() or lch == '_':
                if not re.search(r'\b(?:return|case)\s*$', src[max(0, li - 15):li + 1]): return False
            else:
                return False
        ri = end
        n = len(src)
        while ri < n and src[ri] in ' \t': ri += 1
        if ri < n:
            rch = src[ri]
            if rch in ')]},;?:\n':
                pass
            elif rch in '+-':
                if ri + 1 < n and src[ri + 1] == rch: return False
            elif rch in '<>':
                if ri + 1 < n and src[ri + 1] == rch: return False   # << or >> binds tighter than +
            elif rch in '=!':
                if ri + 1 >= n or src[ri + 1] != '=': return False
            elif rch in '&|^':
                pass
            else:
                return False
        return True

    mul_temps = {}
    for m in _FSWZ_SCALAR_DECL_RE.finditer(body):
        v, rhs = m.group(1), m.group(2).strip()
        if not is_ssa(v): continue
        mt = parse_mul_term(rhs, lut_loads)
        if mt is not None and _op_is_immutable(mt[0]):
            mul_temps[v] = mt
    if mul_temps:
        split_re = re.compile(r'\b(_\d+)\s*\+\s*(_\d+)\b')
        def repl_split(m):
            nonlocal folded_count
            v1, v2 = m.group(1), m.group(2)
            if v1 not in mul_temps or v2 not in mul_temps: return m.group(0)
            if not _pass_b_precedence_ok(body, m.start(), m.end()): return m.group(0)
            t1, t2 = mul_temps[v1], mul_temps[v2]
            if t1[2] != t2[2]: return m.group(0)
            folded_count += 1
            return _fswz_build_expr(t1[0], t2[0], t1[1], t2[1], t1[2])
        body = split_re.sub(repl_split, body)

    if not folded_count: return body, 0

    # Strip dead single-assignment FSWZADD temporaries (mul_temps, lut_loads, local_luts, idx_vars, shifts)
    dead_candidates = set(mul_temps) | set(lut_loads) | local_luts | set(idx_vars) | set(shifts)
    if dead_candidates:
        changed = True
        while changed:
            changed = False
            lines = body.splitlines(True)
            keep = []
            for ln in lines:
                md = re.match(r'^[ \t]*(?:const(?:ant)?\s+)?(?:float4|float|u?int)\s+(_\d+)\s*=', ln)
                if md and md.group(1) in dead_candidates:
                    v = md.group(1)
                    # Check if v appears anywhere else in body
                    if len(re.findall(rf'\b{re.escape(v)}\b', body)) == 1:
                        changed = True
                        continue
                keep.append(ln)
            if changed:
                body = ''.join(keep)
    return body, folded_count


def fswzadd_fold(msl: str) -> 'tuple[str, int]':
    """Fold SPIRV-Cross FSWZADD 2-float4 constant LUT dynamic indexing by quad lane into zero-LUT pure algebra
    or branchless select(..., (gl_SubgroupInvocationID & 1u/2u) != 0u). Returns (rewritten_msl, count)."""
    if 'gl_SubgroupInvocationID' not in msl or 'float4(' not in msl: return msl, 0
    fn_spans = []
    for fm in FUNC_OPEN.finditer(msl):
        b = fm.start() + 1
        if fn_spans and b < fn_spans[-1][1]: continue
        try: e = block_end(msl, b) + 1
        except ValueError: continue
        fn_spans.append((b, e))
    # Collect file-scope constant float4 LUTs outside function bodies
    global_luts = {}
    for m in _FSWZ_LUT_DECL_RE.finditer(msl):
        if any(a <= m.start() < b for a, b in fn_spans): continue
        parsed = _parse_fswz_lut(m.group(2))
        if parsed is not None: global_luts[m.group(1)] = parsed
    total = 0
    out, pos = [], 0
    for b, e in fn_spans:
        body = msl[b:e]
        if 'gl_SubgroupInvocationID' not in body: continue
        new_body, k = _fswzadd_fold_body(body, global_luts)
        if k:
            out.append(msl[pos:b]); out.append(new_body); pos = e
            total += k
    if not total: return msl, 0
    out.append(msl[pos:])
    res = ''.join(out)
    # Strip any now-unused file-scope constant float4 LUT declarations
    if global_luts:
        lines = res.splitlines(True)
        keep = []
        for ln in lines:
            md = _FSWZ_LUT_DECL_RE.match(ln.rstrip('\n'))
            if md and md.group(1) in global_luts and len(re.findall(rf'\b{re.escape(md.group(1))}\b', res)) == 1:
                continue
            keep.append(ln)
        res = ''.join(keep)
    return res, total


_BC_INT_DECL_RE = re.compile(r'^[ \t]*(int|uint)\s+(_\d+)\s*=')
_BC_FLT_FROM_INT_RE = re.compile(r'^[ \t]*float\s+(_\d+)\s*=\s*as_type<float>\((_\d+)\);\s*$')
_BC_FLT_COPY_RE = re.compile(r'^[ \t]*float\s+(_\d+)\s*=\s*(_\d+);\s*$')
_BC_INLINE_RE = re.compile(r'as_type<(int|uint)>\(as_type<float>\((_\d+|(?:int|uint)\([^()]+\))\)\)')
_BC_USE_RE = re.compile(r'as_type<(int|uint)>\((_\d+)\)')


def _bitcast_roundtrip_body(body, param_types, has_ref_alias):
    masked = _DISCARD_COMMENT.sub(lambda m: re.sub(r'[^\n]', ' ', m.group(0)), body)
    writes, addr = _ssa_writes_and_addr(masked)
    int_vars = dict(param_types)
    flt_from_int = {}
    if not has_ref_alias:
        for ln in masked.splitlines():
            m = _BC_INT_DECL_RE.match(ln)
            if m and writes[m.group(2)] == 1 and m.group(2) not in addr:
                int_vars[m.group(2)] = m.group(1)
                continue
            m = _BC_FLT_FROM_INT_RE.match(ln)
            if m and writes[m.group(1)] == 1 and m.group(1) not in addr and m.group(2) in int_vars:
                flt_from_int[m.group(1)] = (m.group(2), int_vars[m.group(2)])
                continue
            m = _BC_FLT_COPY_RE.match(ln)
            if m and writes[m.group(1)] == 1 and m.group(1) not in addr and m.group(2) in flt_from_int:
                flt_from_int[m.group(1)] = flt_from_int[m.group(2)]
    count = 0

    def repl_inline(m):
        nonlocal count
        dst_ty, inner = m.group(1), m.group(2)
        if inner in int_vars:
            src_ty = int_vars[inner]
            count += 1
            return inner if dst_ty == src_ty else f'{dst_ty}({inner})'
        if inner.startswith('int('):
            count += 1
            return inner if dst_ty == 'int' else f'uint({inner})'
        if inner.startswith('uint('):
            count += 1
            return inner if dst_ty == 'uint' else f'int({inner})'
        return m.group(0)

    body = _BC_INLINE_RE.sub(repl_inline, body)

    if flt_from_int:
        def repl_use(m):
            nonlocal count
            dst_ty, fvar = m.group(1), m.group(2)
            if fvar not in flt_from_int: return m.group(0)
            src_var, src_ty = flt_from_int[fvar]
            count += 1
            return src_var if dst_ty == src_ty else f'{dst_ty}({src_var})'

        body = _BC_USE_RE.sub(repl_use, body)
        if count:
            # Strip now-dead single-assignment float bitcast temporaries (never touching FTZ flush ternaries).
            dead = set(flt_from_int)
            changed = True
            while changed:
                changed = False
                lines = body.splitlines(True)
                keep = []
                for ln in lines:
                    md = re.match(r'^[ \t]*float\s+(_\d+)\s*=', ln)
                    if md and md.group(1) in dead and len(re.findall(rf'\b{re.escape(md.group(1))}\b', body)) == 1:
                        changed = True
                        continue
                    keep.append(ln)
                if changed:
                    body = ''.join(keep)
    return body, count


def bitcast_roundtrip(msl: str) -> 'tuple[str, int]':
    """Fold single-assignment SSA `int/uint -> as_type<float> -> as_type<int/uint>` round-trips,
    leaving Maxwell `.FTZ` subnormal flush ternaries untouched. Returns (rewritten_msl, count)."""
    if 'as_type<float>(' not in msl: return msl, 0
    has_ref_alias = bool(re.search(r'\bthread\s+(?:float|int|uint)\s*[&*]', msl))
    fn_spans = []
    for fm in FUNC_OPEN.finditer(msl):
        b = fm.start() + 1
        if fn_spans and b < fn_spans[-1][1]: continue
        try: e = block_end(msl, b) + 1
        except ValueError: continue
        fn_spans.append((b, e))
    total = 0
    out, pos = [], 0
    for b, e in fn_spans:
        body = msl[b:e]
        if 'as_type<float>(' not in body: continue
        # Extract int/uint parameter types from header immediately before `{`
        hdr = msl[max(0, b - 1024):b]
        param_types = {}
        cp = hdr.rfind(')')
        if cp >= 0:
            depth, op = 0, -1
            for k in range(cp, -1, -1):
                if hdr[k] == ')': depth += 1
                elif hdr[k] == '(':
                    depth -= 1
                    if depth == 0: op = k; break
            if op >= 0:
                for pm in re.finditer(r'\b(int|uint)\s+(_\d+)\b', hdr[op:cp]):
                    param_types[pm.group(2)] = pm.group(1)
        new_body, k = _bitcast_roundtrip_body(body, param_types, has_ref_alias)
        if k:
            out.append(msl[pos:b]); out.append(new_body); pos = e
            total += k
    if not total: return msl, 0
    out.append(msl[pos:])
    return ''.join(out), total


_REV_DECL_RE = re.compile(r'^[ \t]*(int|uint)\s+(_\d+)\s*=\s*(.+);\s*$')
_PURE_ARG_UNSAFE_RE = re.compile(r'(?<![=!<>])=(?!=)|\+\+|--|atomic_|\.write\(|\.sample|\.read\(')


def _strip_parens_and_int_cast(expr):
    s = _strip_outer_parens(expr)
    m = re.fullmatch(r'(?:int|uint)\((.+)\)', s)
    if m and _balanced_call_end(s, s.index('(') + 1) == len(s):
        return _strip_outer_parens(m.group(1))
    return s


def _extract_rev_arg(expr, rev_vars):
    """If expr is `reverse_bits(x)` (optionally wrapped in int()/uint()) or an SSA var in rev_vars, return clean inner x."""
    s = _strip_parens_and_int_cast(expr)
    if s in rev_vars: return rev_vars[s]
    m = re.fullmatch(r'reverse_bits\((.+)\)', s)
    if m and _balanced_call_end(s, s.index('(') + 1) == len(s):
        return _strip_parens_and_int_cast(m.group(1))
    return None


def _brev_flo_ctz_body(body):
    masked = _DISCARD_COMMENT.sub(lambda m: re.sub(r'[^\n]', ' ', m.group(0)), body)
    writes, addr = _ssa_writes_and_addr(masked)
    rev_vars = {}
    for ln in masked.splitlines():
        m = _REV_DECL_RE.match(ln)
        if not m: continue
        v, rhs = m.group(2), m.group(3).strip()
        if writes[v] != 1 or v in addr: continue
        inner = _extract_rev_arg(rhs, rev_vars)
        if inner is not None and not _PURE_ARG_UNSAFE_RE.search(inner):
            rev_vars[v] = inner

    # Collect single-assignment SSA `int/uint _f = [int(]spvFindUMSB(reverse_bits(x))[)]`
    msb_rev = {}
    for ln in masked.splitlines():
        m = _REV_DECL_RE.match(ln)
        if not m: continue
        ty, v, rhs = m.group(1), m.group(2), m.group(3).strip()
        if writes[v] != 1 or v in addr: continue
        s = _strip_parens_and_int_cast(rhs)
        fm = re.fullmatch(r'spvFindUMSB\((.+)\)', s)
        if fm and _balanced_call_end(s, s.index('(') + 1) == len(s):
            x = _extract_rev_arg(fm.group(1), rev_vars)
            if x is not None and not _PURE_ARG_UNSAFE_RE.search(x):
                msb_rev[v] = (x, ty)

    # Collect validity booleans `_v = _f != (-1)` / `_f == (-1)` / `4294967295u`
    valid_vars = {}
    if msb_rev:
        for ln in masked.splitlines():
            mb = re.match(r'^[ \t]*bool\s+(_\d+)\s*=\s*(_\d+)\s*(!=|==)\s*(?:\(-1\)|-1|4294967295u|0xffffffffu);\s*$', ln, re.I)
            if mb and writes[mb.group(1)] == 1 and mb.group(1) not in addr and mb.group(2) in msb_rev:
                valid_vars[mb.group(1)] = (mb.group(2), mb.group(3) == '!=')

    count = 0

    # Pass 1: Fold BREV + FLO.SH (`(_f != -1) ? (_f ^ 31) : _f` / `select(_f, _f ^ 31, _v)`) -> `select(int(ctz(uint(x))), -1, uint(x) == 0u)`
    if msb_rev:
        def _ctz_expr(x, ty):
            if ty == 'int':
                return f'select(int(ctz(uint({x}))), -1, uint({x}) == 0u)'
            return f'select(ctz(uint({x})), 4294967295u, uint({x}) == 0u)'

        # Ternary: (_f != -1) ? (_f ^ 31) : _f   or   _v ? (_f ^ 31) : _f   (and reversed == / 31 - _f forms)
        tern_neq_re = re.compile(
            r'(?:\(?(_\d+)\s*!=\s*(?:\(-1\)|-1|4294967295u|0xffffffffu)\)?|(_\d+))'
            r'\s*\?\s*\(?\s*(?:(_\d+)\s*\^\s*31u?|31u?\s*\^\s*(_\d+)|31u?\s*-\s*(_\d+))\s*\)?'
            r'\s*:\s*(?:(_\d+)|\(-1\)|-1|4294967295u|0xffffffffu)',
            re.I,
        )
        def repl_tern_neq(m):
            nonlocal count
            cond_f, cond_v = m.group(1), m.group(2)
            xor_f = m.group(3) or m.group(4) or m.group(5)
            else_f = m.group(6)
            if cond_f is not None:
                fvar = cond_f
            elif cond_v in valid_vars and valid_vars[cond_v][1]:
                fvar = valid_vars[cond_v][0]
            else:
                return m.group(0)
            if fvar != xor_f or fvar not in msb_rev: return m.group(0)
            if else_f is not None and else_f != fvar: return m.group(0)
            x, ty = msb_rev[fvar]
            count += 1
            return _ctz_expr(x, ty)

        body = tern_neq_re.sub(repl_tern_neq, body)

        tern_eq_re = re.compile(
            r'(?:\(?(_\d+)\s*==\s*(?:\(-1\)|-1|4294967295u|0xffffffffu)\)?|(_\d+))'
            r'\s*\?\s*(?:(_\d+)|\(-1\)|-1|4294967295u|0xffffffffu)'
            r'\s*:\s*\(?\s*(?:(_\d+)\s*\^\s*31u?|31u?\s*\^\s*(_\d+)|31u?\s*-\s*(_\d+))\s*\)?',
            re.I,
        )
        def repl_tern_eq(m):
            nonlocal count
            cond_f, cond_v = m.group(1), m.group(2)
            then_f = m.group(3)
            xor_f = m.group(4) or m.group(5) or m.group(6)
            if cond_f is not None:
                fvar = cond_f
            elif cond_v in valid_vars and not valid_vars[cond_v][1]:
                fvar = valid_vars[cond_v][0]
            else:
                return m.group(0)
            if fvar != xor_f or fvar not in msb_rev: return m.group(0)
            if then_f is not None and then_f != fvar: return m.group(0)
            x, ty = msb_rev[fvar]
            count += 1
            return _ctz_expr(x, ty)

        body = tern_eq_re.sub(repl_tern_eq, body)

        sel_re = re.compile(
            r'select\(\s*(?:(_\d+)|\(-1\)|-1|4294967295u|0xffffffffu)\s*,\s*'
            r'\(?\s*(?:(_\d+)\s*\^\s*31u?|31u?\s*\^\s*(_\d+)|31u?\s*-\s*(_\d+))\s*\)?\s*,\s*'
            r'(?:\(?(_\d+)\s*!=\s*(?:\(-1\)|-1|4294967295u|0xffffffffu)\)?|(_\d+))\s*\)',
            re.I,
        )
        def repl_sel(m):
            nonlocal count
            a_f, xor_f = m.group(1), m.group(2) or m.group(3) or m.group(4)
            cond_f, cond_v = m.group(5), m.group(6)
            if cond_f is not None:
                fvar = cond_f
            elif cond_v in valid_vars and valid_vars[cond_v][1]:
                fvar = valid_vars[cond_v][0]
            else:
                return m.group(0)
            if fvar != xor_f or fvar not in msb_rev: return m.group(0)
            if a_f is not None and a_f != fvar: return m.group(0)
            x, ty = msb_rev[fvar]
            count += 1
            return _ctz_expr(x, ty)

        body = sel_re.sub(repl_sel, body)

    # Strip dead temps before Pass 2 so already-folded BREV + FLO.SH sites don't get counted again
    dead_cands = set(rev_vars) | set(msb_rev) | set(valid_vars)
    if count and dead_cands:
        changed = True
        while changed:
            changed = False
            lines = body.splitlines(True)
            keep = []
            for ln in lines:
                md = re.match(r'^[ \t]*(?:bool|int|uint)\s+(_\d+)\s*=', ln)
                if md and md.group(1) in dead_cands and len(re.findall(rf'\b{re.escape(md.group(1))}\b', body)) == 1:
                    changed = True
                    continue
                keep.append(ln)
            if changed:
                body = ''.join(keep)

    # Pass 2: Fold any remaining bare `spvFindUMSB(reverse_bits(x))` -> `select(31u - ctz(uint(x)), ~0u, uint(x) == 0u)`
    # (or `int(spvFindUMSB(...))` -> `select(31 - int(ctz(uint(x))), -1, uint(x) == 0u)`).
    out, pos = [], 0
    for m in re.finditer(r'(\bint\()?\bspvFindUMSB\(', body):
        if m.start() < pos: continue
        call_open = m.end()
        call_end = _balanced_call_end(body, call_open)
        if call_end < 0: continue
        has_int = m.group(1) is not None
        full_end = call_end
        if has_int:
            if full_end < len(body) and body[full_end] == ')':
                full_end += 1
            else:
                has_int = False
        arg = body[call_open:call_end - 1].strip()
        x = _extract_rev_arg(arg, rev_vars)
        if x is None or _PURE_ARG_UNSAFE_RE.search(x): continue
        start_at = m.start() if has_int else (m.start() + len('int(') if m.group(1) else m.start())
        out.append(body[pos:start_at])
        if has_int:
            out.append(f'select(31 - int(ctz(uint({x}))), -1, uint({x}) == 0u)')
        else:
            out.append(f'select(31u - ctz(uint({x})), ~0u, uint({x}) == 0u)')
        pos = full_end
        count += 1
    if pos:
        out.append(body[pos:])
        body = ''.join(out)

    # Final dead-temp cleanup
    if count and dead_cands:
        changed = True
        while changed:
            changed = False
            lines = body.splitlines(True)
            keep = []
            for ln in lines:
                md = re.match(r'^[ \t]*(?:bool|int|uint)\s+(_\d+)\s*=', ln)
                if md and md.group(1) in dead_cands and len(re.findall(rf'\b{re.escape(md.group(1))}\b', body)) == 1:
                    changed = True
                    continue
                keep.append(ln)
            if changed:
                body = ''.join(keep)
    return body, count


def brev_flo_ctz(msl: str) -> 'tuple[str, int]':
    """Fold `BREV + FLO` bit-scan idioms (`spvFindUMSB(uint(reverse_bits(int(x))))` and unsigned forms):
    `BREV + FLO.SH` (`findLSB`) -> `select(int(ctz(uint(x))), -1, uint(x) == 0u)`, and bare
    `BREV + FLO` -> `select(31u - ctz(uint(x)), ~0u, uint(x) == 0u)`. Returns (rewritten_msl, count)."""
    if 'spvFindUMSB(' not in msl or 'reverse_bits(' not in msl: return msl, 0
    fn_spans = []
    for fm in FUNC_OPEN.finditer(msl):
        b = fm.start() + 1
        if fn_spans and b < fn_spans[-1][1]: continue
        try: e = block_end(msl, b) + 1
        except ValueError: continue
        fn_spans.append((b, e))
    total = 0
    out, pos = [], 0
    for b, e in fn_spans:
        body = msl[b:e]
        if 'spvFindUMSB(' not in body or 'reverse_bits(' not in body: continue
        new_body, k = _brev_flo_ctz_body(body)
        if k:
            out.append(msl[pos:b]); out.append(new_body); pos = e
            total += k
    if not total: return msl, 0
    out.append(msl[pos:])
    return ''.join(out), total


def rewrite(msl: str) -> str:
    """Apply the stateless MSL rewrite pipeline (including native SHFL lowering, FSWZADD folding, bitcast/BREV+FLO folding, and gather stripping)."""
    msl = precise(msl)
    msl = bit0_mask(msl)
    msl = select_guards(msl)
    msl = mul_extended(msl)
    msl = nocontraction_inline(msl)
    msl = float_add_msl(msl)
    msl = gather_offsets(msl)
    msl, _ = shfl_native(msl)
    msl, _ = fswzadd_fold(msl)
    msl, _ = bitcast_roundtrip(msl)
    msl, _ = brev_flo_ctz(msl)
    msl = ldsm_barriers(msl)
    msl = hmma_msl(msl)
    msl = shared_store_msl(msl)
    msl = tg_fence(msl)
    msl = border_emu(msl)
    msl = uniform_tests(msl)
    return msl
