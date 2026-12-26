# "Readable-tile" version of a fragment shader (merge B step 2): within one pass, when a later draw samples, at its own pixel, a color attachment written by an earlier draw,
# it is changed to read the color directly from the tile (framebuffer fetch); the two render passes become one, and the intermediate attachment need not be stored to main memory and loaded back just to be sampled.
# Built offline, as the entry point main0_f of the shader's own compile (fold); at runtime only function-constant specialization is done (no source compilation).
# Usage: fold(msl, bindings, om_only_ok=False) → (the source with main0_f, metadata) or (None, reason)
# Function constant numbering: FX_i (which color index the i-th rewritable sample reads, -1 = sample as usual) = i; FB_k (enable color input k) = 32 + k;
#               OM_j_k (the j-th output writes to attachment k) = 64 + 8 j + k, for up to 8 outputs (64-127: no other function constant of the compile is below 200)
# Rewritable samples: .sample(sampler, select(_N, float2(0.0), isnan(_N))) on a 2D float texture, where _N = float2(in.m_X.x, in.m_X.y) (interpolated output unchanged),
# or _N = float2(in.m_X.x / in.m_X.w, in.m_X.y / in.m_X.w) (projective: 'proj', the screen position deferred decals sample their G-buffer at; screen_varyings gives the vertex side),
# or _N = float2(fma(in.m_X.x / in.m_X.w, 0.5, 0.5), fma(in.m_X.y / in.m_X.w, -0.5, 0.5)) (the clip position's NDC turned into a screen UV by the pixel shader itself: 'proj' and 'ndc',
# Xenoblade Chronicles 3's G-buffer decals and lights; screen_positions gives the vertex side, an output that is gl_Position itself; S2Arm 4804ac50),
# or _N = float2(gl_FragCoord.x [/ render scale] * U, gl_FragCoord.y [/ render scale] * V) with U, V uniform components ('frag_pos': their [slot, vector, component]; Splatoon Raiders'
# ink stamps read their map at gl_FragCoord / 6400),
# or any other _N derived from the screen position (_screen_uv_vars) or, for a shader bf_want.tsv lists, any _N ('tiled', upstream NXNative c52ab2d0f): read from the tile only after the
# game's ORDER_FRAGMENTS_TILED barrier, by whose contract a fragment reads earlier results only at its own pixel (nvn_mtl.m fb_tile_plan);
# whether the texel is really fetched at this pixel is proven at runtime (correspondence between vertex uv and position, a screen varying with the viewport over the whole target,
# or U and V = 1 / the target's size; texture size = target size); if it cannot be proven, the original version is used
import collections
import re
import dmsh_abi as abi
import dmsh_side

NFB = 8

def _once(msl, name):   # name is assigned exactly once in the source (its declaration): spirv-cross also declares variables first and assigns them in branches
    # Found as text, with a look at the character before: a pattern that starts with a lookbehind has no literal prefix to skip to, so re tries every character (4 ms each on Pokopia's 220 KB sources,
    # and 24 calls a pixel shader made this 38% of the builder's Python, under the GIL, GitHub issue #1036)
    text, n = name + ' = ', 0
    i = msl.find(text)
    while i >= 0:
        if not i or not (msl[i - 1] in '._' or msl[i - 1].isalnum()): n += 1
        i = msl.find(text, i + len(text))
    return n == 1

def _proj(msl, var, comp, locn):
    """var = in.m_X.<comp> / in.m_X.w, written as a product with 1.0 / w or as a quotient (each name assigned once) → m_X, or None"""
    def src(n, c):   # float n = in.m_X.c; → m_X
        m = re.search(r'float %s = in\.(m_\d+)\.%s;' % (re.escape(n), c), msl)
        return m.group(1) if m and _once(msl, n) and m.group(1) in locn else None
    if not _once(msl, var): return None
    m = re.search(r'float %s = (_\d+) \* (_\d+);' % re.escape(var), msl)
    if m:
        for x, r in ((m.group(1), m.group(2)), (m.group(2), m.group(1))):
            d = re.search(r'float %s = 1\.0 / (_\d+);' % re.escape(r), msl)
            if d and _once(msl, r) and src(x, comp) and src(x, comp) == src(d.group(1), 'w'): return src(x, comp)
        return None
    m = re.search(r'float %s = (_\d+) / (_\d+);' % re.escape(var), msl)
    return src(m.group(1), comp) if m and src(m.group(1), comp) == src(m.group(2), 'w') else None

def _ndc(msl, var, comp, locn):
    """var = fma(P, 0.5, 0.5) (comp x) or fma(P, -0.5, 0.5) (comp y), P a projective component (_proj) of in.m_X, var assigned once → m_X, or None (S2Arm 4804ac50: Xenoblade
    Chronicles 3's G-buffer decals and lights turn the clip position's NDC into their screen UV themselves)"""
    if not _once(msl, var): return None
    m = re.search(r'float %s = fma\((_\d+), %s, 0\.5\);' % (re.escape(var), r'0\.5' if comp == 'x' else r'\(?-0\.5\)?'), msl)
    return _proj(msl, m.group(1), comp, locn) if m else None

_UNI = re.compile(r'\(\*spvDescriptorSet0\.fp_c(\d+)\)\._m0\[(\d+)\]\.([xyzw])')
_UNI2 = re.compile(r'\(\*spvDescriptorSet0\.fp_c(\d+)\)\._m0\[(\d+)\]\.([xyzw]{2})')

_SCALE = '(*spvDescriptorSet0.support_buffer)._m5[0].x'   # the support buffer's render scale (Ryujinx's layout), which the host fills with 1 (nvn_mtl.m support buffer)
_SCALE_RE = re.compile(r'\(\*spvDescriptorSet0\.support_buffer\)\._m5\[0\]\.[xy]')
_INTERP_QUAL = r'(?:,\s*(?:center_perspective|center_no_perspective|centroid_perspective|centroid_no_perspective|sample_perspective|sample_no_perspective))?'

def _strip_outer_parens(expr):
    s = expr.strip()
    while s.startswith('(') and s.endswith(')'):
        depth, wraps = 0, True
        for i, ch in enumerate(s):
            if ch == '(': depth += 1
            elif ch == ')': depth -= 1
            if depth == 0 and i != len(s) - 1: wraps = False; break
        if not wraps: break
        s = s[1:-1].strip()
    return s

def _split_args(expr):
    depth, parts, start = 0, [], 0
    for i, ch in enumerate(expr):
        if ch == '(': depth += 1
        elif ch == ')': depth -= 1
        elif ch == ',' and depth == 0:
            parts.append(expr[start:i].strip()); start = i + 1
    parts.append(expr[start:].strip())
    return parts

def _split_top_binop(expr, op):
    s = _strip_outer_parens(expr)
    depth, hits = 0, []
    for i, ch in enumerate(s):
        if ch == '(': depth += 1
        elif ch == ')': depth -= 1
        elif depth == 0 and ch == op and i > 0:
            hits.append(i)
    if len(hits) != 1: return None
    idx = hits[0]
    return s[:idx].strip(), s[idx + 1:].strip()

def _frag_pos(msl, var, comp):
    """var = (gl_FragCoord.<comp> [/ render scale]) * U (either order) or fma(..., ..., 0.0), U a fragment uniform component, each name assigned once → [uniform slot, vector, component] (fp_cN is slot N − 3,
    as dmsh_reflect.py raster_facts reads vp_cN), or None"""
    def one(n, pat):
        m = re.search(r'float %s = %s;' % (re.escape(n), pat), msl)
        return m if m and _once(msl, n) else None
    def is_scale(expr):
        e = _strip_outer_parens(expr)
        if _SCALE_RE.fullmatch(e): return True
        return bool(re.fullmatch(r'_\d+', e) and one(e, _SCALE_RE.pattern))
    def is_inv_scale(expr):
        e = _strip_outer_parens(expr)
        q = _split_top_binop(e, '/')
        if q and re.fullmatch(r'1\.0*f?|1', _strip_outer_parens(q[0])) and is_scale(q[1]): return True
        if re.fullmatch(r'_\d+', e):
            d = one(e, r'([^;\n]+)')
            if d:
                q2 = _split_top_binop(d.group(1), '/')
                return bool(q2 and re.fullmatch(r'1\.0*f?|1', _strip_outer_parens(q2[0])) and is_scale(q2[1]))
        return False
    def is_raw_fc(expr, depth=0):
        e = _strip_outer_parens(expr)
        if e == f'gl_FragCoord.{comp}': return True
        if depth >= 4 or not re.fullmatch(r'_\d+', e): return False
        d = one(e, r'([^;\n]+)')
        return bool(d and is_raw_fc(d.group(1), depth + 1))
    def pixel(expr, depth=0):   # gl_FragCoord.<comp>, or that divided by render scale / multiplied by inv scale
        e = _strip_outer_parens(expr)
        if e == f'gl_FragCoord.{comp}': return True
        if depth >= 4: return False
        q = _split_top_binop(e, '/')
        if q: return is_raw_fc(q[0], depth + 1) and is_scale(q[1])
        p = _split_top_binop(e, '*')
        if p:
            return (is_raw_fc(p[0], depth + 1) and is_inv_scale(p[1])) or (is_raw_fc(p[1], depth + 1) and is_inv_scale(p[0]))
        if re.fullmatch(r'_\d+', e):
            d = one(e, r'([^;\n]+)')
            return bool(d and pixel(d.group(1), depth + 1))
        return False
    def match_uni(expr):
        e = _strip_outer_parens(expr)
        k = _UNI.fullmatch(e)
        if k and int(k.group(1)) >= 3:
            return [int(k.group(1)) - 3, int(k.group(2)), 'xyzw'.index(k.group(3))]
        return None
    m = one(var, r'([^;\n]+)')
    if not m: return None
    rhs = _strip_outer_parens(m.group(1))
    pairs = []
    fm = re.fullmatch(r'fma\((.+)\)', rhs)
    if fm:
        args = _split_args(fm.group(1))
        if len(args) == 3 and re.fullmatch(r'-?0(?:\.0*)?f?', _strip_outer_parens(args[2])):
            pairs = [(args[0], args[1]), (args[1], args[0])]
    else:
        sp = _split_top_binop(rhs, '*')
        if sp:
            pairs = [(sp[0], sp[1]), (sp[1], sp[0])]
    for a, u in pairs:
        uni = match_uni(u)
        if uni is not None and pixel(a): return uni
    return None

def _frag_pos_vec(msl, var):
    """Vector form: var = (gl_FragCoord.xy [/ render scale]) * (*spvDescriptorSet0.fp_cN)._m0[K].<c0><c1> (either order),
    through single-assignment float2 aliases → [[slot, vec, c0], [slot, vec, c1]], or None"""
    if 'gl_FragCoord.xy' not in msl or not _once(msl, var): return None
    def one2(n, pat):
        m = re.search(r'float2 %s = %s;' % (re.escape(n), pat), msl)
        return m if m and _once(msl, n) else None
    def is_scale(n):
        if n == _SCALE: return True
        m = re.search(r'float %s = %s;' % (re.escape(n), re.escape(_SCALE)), msl)
        return bool(m and _once(msl, n))
    def is_fc_xy(expr, depth=0):
        e = expr.strip()
        while e.startswith('(') and e.endswith(')'): e = e[1:-1].strip()
        if e == 'gl_FragCoord.xy': return True
        if depth >= 4: return False
        q = re.fullmatch(r'(\S+)\s*/\s*(\S+)', e)
        if q:
            return is_fc_xy(q.group(1), depth + 1) and is_scale(q.group(2))
        if re.fullmatch(r'_\d+', e):
            m = one2(e, r'([^;\n]+)')
            return bool(m and is_fc_xy(m.group(1), depth + 1))
        return False
    m = one2(var, r'([^;*\n]+?)\s*\*\s*([^;\n]+)')
    if not m: return None
    for a, u in ((m.group(1).strip(), m.group(2).strip()), (m.group(2).strip(), m.group(1).strip())):
        k = _UNI2.fullmatch(u)
        if k and int(k.group(1)) >= 3 and is_fc_xy(a):
            slot, vec, sw = int(k.group(1)) - 3, int(k.group(2)), k.group(3)
            return [[slot, vec, 'xyzw'.index(sw[0])], [slot, vec, 'xyzw'.index(sw[1])]]
    return None

def _strip_casts(expr, casts):
    s = expr.strip()
    while True:
        while s.startswith('(') and s.endswith(')'):
            depth, wraps = 0, True
            for i, ch in enumerate(s):
                if ch == '(': depth += 1
                elif ch == ')': depth -= 1
                if depth == 0 and i != len(s) - 1: wraps = False; break
            if not wraps: break
            s = s[1:-1].strip()
        m = re.fullmatch(r'(?:%s)\((.+)\)' % '|'.join(casts), s)
        if not m: return s
        # Verify the outer call closes at the very end
        inner = m.group(1)
        depth, ok = 0, True
        for ch in inner:
            if ch == '(': depth += 1
            elif ch == ')':
                depth -= 1
                if depth < 0: ok = False; break
        if not ok or depth != 0: return s
        s = inner.strip()

def _split_args2(expr):
    depth, splits = 0, []
    for i, ch in enumerate(expr):
        if ch == '(': depth += 1
        elif ch == ')': depth -= 1
        elif ch == ',' and depth == 0: splits.append(i)
    return [expr[:splits[0]].strip(), expr[splits[0] + 1:].strip()] if len(splits) == 1 else None

_SCALE_VEC_RE = re.compile(r'\(\*spvDescriptorSet0\.support_buffer\)\._m5\[0\]\.(?:[xy]{1,2})')

def _is_scale_scalar(expr, scales):
    e = _strip_outer_parens(expr)
    return bool(_SCALE_RE.fullmatch(e) or e in scales)

def _is_inv_scale_scalar(expr, scales, inv_scales):
    e = _strip_outer_parens(expr)
    if e in inv_scales: return True
    q = _split_top_binop(e, '/')
    return bool(q and re.fullmatch(r'1\.0*f?|1', _strip_outer_parens(q[0])) and _is_scale_scalar(q[1], scales))

def _is_scale_vec(expr, scales, scales_xy):
    e = _strip_outer_parens(expr)
    return bool(_SCALE_VEC_RE.fullmatch(e) or e in scales or e in scales_xy)

def _is_inv_scale_vec(expr, scales, inv_scales, scales_xy, inv_scales_xy):
    e = _strip_outer_parens(expr)
    if e in inv_scales or e in inv_scales_xy: return True
    q = _split_top_binop(e, '/')
    if not q: return False
    num = _strip_outer_parens(q[0])
    return bool((re.fullmatch(r'1\.0*f?|1', num) or re.fullmatch(r'float2\(1\.0*f?(?:,\s*1\.0*f?)?\)', num)) and _is_scale_vec(q[1], scales, scales_xy))

def _is_scaled_fc_scalar(expr, comp, fc_raw, fc_scaled, fc_sxy, scales, inv_scales):
    s = _strip_casts(expr, ('float', 'int', 'uint'))
    if s == f'gl_FragCoord.{comp}' or s in fc_raw or s in fc_scaled: return True
    mc = re.fullmatch(r'(_\d+)\.([xy])', s)
    if mc and mc.group(2) == comp and mc.group(1) in fc_sxy: return True
    q = _split_top_binop(s, '/')
    if q:
        lhs = _strip_casts(q[0], ('float', 'int', 'uint'))
        if (lhs == f'gl_FragCoord.{comp}' or lhs in fc_raw) and _is_scale_scalar(q[1], scales): return True
    p = _split_top_binop(s, '*')
    if p:
        a, b = _strip_casts(p[0], ('float', 'int', 'uint')), _strip_casts(p[1], ('float', 'int', 'uint'))
        if (a == f'gl_FragCoord.{comp}' or a in fc_raw) and _is_inv_scale_scalar(b, scales, inv_scales): return True
        if (b == f'gl_FragCoord.{comp}' or b in fc_raw) and _is_inv_scale_scalar(a, scales, inv_scales): return True
    return False

def _is_scaled_fc_vec(expr, fc_xy, fc_sxy, scales, inv_scales, scales_xy, inv_scales_xy):
    s = _strip_casts(expr, ('float2', 'int2', 'uint2'))
    if s in fc_sxy: return True
    q = _split_top_binop(s, '/')
    if q:
        lhs = _strip_casts(q[0], ('float2', 'int2', 'uint2'))
        if (lhs == 'gl_FragCoord.xy' or lhs in fc_xy) and _is_scale_vec(q[1], scales, scales_xy): return True
    p = _split_top_binop(s, '*')
    if p:
        a, b = _strip_casts(p[0], ('float2', 'int2', 'uint2')), _strip_casts(p[1], ('float2', 'int2', 'uint2'))
        if (a == 'gl_FragCoord.xy' or a in fc_xy) and _is_inv_scale_vec(b, scales, inv_scales, scales_xy, inv_scales_xy): return True
        if (b == 'gl_FragCoord.xy' or b in fc_xy) and _is_inv_scale_vec(a, scales, inv_scales, scales_xy, inv_scales_xy): return True
    return False

def _is_texel_fetch_scale(expr, comp, ctx):
    if ctx is None: return False
    s = _strip_casts(expr, ('float', 'int', 'uint'))
    m = re.fullmatch(r'TexelFetchScale(?:_\d+)?\((.+)\)', s)
    if not m: return False
    inner = m.group(1)
    depth = 0
    for ch in inner:
        if ch == '(': depth += 1
        elif ch == ')':
            depth -= 1
            if depth < 0: return False
    if depth != 0: return False
    args = _split_args(inner)
    if len(args) < 2: return False
    if len(args) >= 3 and re.fullmatch(r'[01]u?', args[2]):
        if int(args[2].rstrip('u')) != (0 if comp == 'x' else 1): return False
    fc_raw = ctx['fc_x'] if comp == 'x' else ctx['fc_y']
    fc_scaled = ctx['fc_sx'] if comp == 'x' else ctx['fc_sy']
    return _is_scaled_fc_scalar(args[0], comp, fc_raw, fc_scaled, ctx['fc_sxy'], ctx['scales'], ctx['inv_scales'])

def _frag_pix_aliases(text):
    """Single-assignment local aliases in main0's body that hold exact gl_FragCoord.x, .y, or .xy (unscaled, unoffset, or Ryujinx TexelFetchScale round-tripped)."""
    empty = (set(), set(), set(), None)
    if 'gl_FragCoord.' not in text: return empty
    fc_x, fc_y, fc_xy = set(), set(), set()
    fc_sx, fc_sy, fc_sxy = set(), set(), set()
    scales, inv_scales, scales_xy, inv_scales_xy = set(), set(), set(), set()
    ctx = {'fc_x': fc_x, 'fc_y': fc_y, 'fc_sx': fc_sx, 'fc_sy': fc_sy, 'fc_sxy': fc_sxy, 'scales': scales, 'inv_scales': inv_scales}
    for raw in text.splitlines():
        s = raw.strip()
        m = _DECL_OR_ASSIGN.match(s)
        if not m: continue
        lhs, rhs = m.group(1), m.group(2).strip()
        if not _once(text, lhs): continue
        if _is_scale_scalar(rhs, scales): scales.add(lhs)
        elif _is_inv_scale_scalar(rhs, scales, inv_scales): inv_scales.add(lhs)
        elif _is_scale_vec(rhs, scales, scales_xy): scales_xy.add(lhs)
        elif _is_inv_scale_vec(rhs, scales, inv_scales, scales_xy, inv_scales_xy): inv_scales_xy.add(lhs)
        elif _is_frag_pix_scalar(rhs, 'x', fc_x, ctx): fc_x.add(lhs)
        elif _is_frag_pix_scalar(rhs, 'y', fc_y, ctx): fc_y.add(lhs)
        elif _is_frag_pix_expr(rhs, fc_x, fc_y, fc_xy, ctx): fc_xy.add(lhs)
        elif _is_scaled_fc_scalar(rhs, 'x', fc_x, fc_sx, fc_sxy, scales, inv_scales): fc_sx.add(lhs)
        elif _is_scaled_fc_scalar(rhs, 'y', fc_y, fc_sy, fc_sxy, scales, inv_scales): fc_sy.add(lhs)
        elif _is_scaled_fc_vec(rhs, fc_xy, fc_sxy, scales, inv_scales, scales_xy, inv_scales_xy): fc_sxy.add(lhs)
    return fc_x, fc_y, fc_xy, ctx

def _is_frag_pix_scalar(expr, comp, known, ctx=None):
    s = _strip_casts(expr, ('float', 'int', 'uint'))
    if s == f'gl_FragCoord.{comp}' or s in known: return True
    return _is_texel_fetch_scale(s, comp, ctx)

def _is_frag_pix_expr(expr, fc_x, fc_y, fc_xy, ctx=None):
    s = _strip_casts(expr, ('float2', 'int2', 'uint2'))
    if s == 'gl_FragCoord.xy' or s in fc_xy: return True
    pair = _split_args2(s)
    if pair and _is_frag_pix_scalar(pair[0], 'x', fc_x, ctx) and _is_frag_pix_scalar(pair[1], 'y', fc_y, ctx):
        return True
    return False

# ---- Screen-derived coordinates ('tiled' samples, upstream NXNative c52ab2d0f) ----

_DECL_OR_ASSIGN = re.compile(r'^(?:(?:float[234]?|half[234]?|int[234]?|uint[234]?)\s+)?(_\d+)\s*=\s*(.+);$')
_FLOAT2 = re.compile(r'^float2\(\s*(_\d+)\s*,\s*(_\d+)\s*\)$')
_DIV_DEN = re.compile(r'/\s*(_\d+|in\.m_\d+\.w)\b')
_FCOORD = re.compile(r'\bgl_FragCoord\.([xyzw]+)\b')
_VAR_REF = re.compile(r'\b_\d+\b')
_TEX_READ = re.compile(r'\.(?:sample|sample_compare|read|gather|gather_compare)\(')

def _screen_uv_vars(text):
    """The variables of main0's body (text, from its own '{') whose 2D value comes from the screen position: from both gl_FragCoord.x and gl_FragCoord.y, or both components
    divided by an interpolated output's .w (through emulated round-toward-zero products, FTZ flushes, fma, clamps, uniform scales or offsets). One forward pass over the statements;
    bool declarations are skipped, so a screen-space dither or branch test does not mark a mesh UV, and a coordinate a texture read's value moves is not one (NX 18).
    Xenoblade Chronicles: Definitive Edition's decals project their screen position through emulated round-toward-zero products, which _proj cannot follow. Upstream NXNative
    c52ab2d0f"""
    if 'gl_FragCoord.' not in text and '/' not in text: return set()
    # depth: text starts with the body's own '{'; var_dep: values computed from interpolated varyings (in.m_X); taint bits: 1 gl_FragCoord.x, 2 gl_FragCoord.y, 4 varying reciprocal, 8 a 2D screen coordinate, 16 moved by a texture read's value
    var_dep, taint, depth = set(), {}, -1
    for raw in text.splitlines():
        s = raw.strip()
        if not s: continue
        if s == '{': depth += 1; continue
        if s == '}': depth -= 1; continue
        if s.startswith('bool '): continue
        m = _DECL_OR_ASSIGN.match(s)
        if not m: continue
        lhs, rhs = m.group(1), m.group(2)
        refs = _VAR_REF.findall(rhs)
        if 'in.m_' in rhs or any(v in var_dep for v in refs): var_dep.add(lhs)
        elif depth == 0: var_dep.discard(lhs)
        t = 0
        f2 = _FLOAT2.match(rhs)
        if f2:
            ta, tb = taint.get(f2.group(1), 0), taint.get(f2.group(2), 0)
            if (ta & 3) and (tb & 3) and ((ta | tb) & 3) == 3: t |= 8
            if (ta & 4) and (tb & 4): t |= 8
            t |= (ta | tb) & 16
        else:
            for fm in _FCOORD.finditer(rhs):
                sw = fm.group(1)
                if 'x' in sw and 'y' in sw: t |= 8
                elif 'x' in sw: t |= 1
                elif 'y' in sw: t |= 2
            for dm in _DIV_DEN.finditer(rhs):
                den = dm.group(1)
                if den in var_dep or den.startswith('in.m_'): t |= 4
            # A texture read's value is data, not a coordinate (16): a coordinate it moves is no longer known to be the pixel's (NX 18: a refraction offset read from a normal map at
            # the pixel moves the target's read off it, OffsetSample; upstream's pass takes it as screen-derived)
            if _TEX_READ.search(rhs): t |= 16
            else:
                for v in refs: t |= taint.get(v, 0)
        if t: taint[lhs] = (taint.get(lhs, 0) | t) if depth else t
        elif depth == 0: taint.pop(lhs, None)
    return {k for k, v in taint.items() if v & 8 and not v & 16}

# ---- Screen varyings (vertex side of a projective sample) ----
# Interpolated output locn K is the clip → screen varying when, in every vertex entry point (main0, main0_z, ...), its .x = (P.x + P.w) / 2, .y = (P.w − P.y) / 2 and .w = P.w,
# P being the final gl_Position: in.m_K.xy / in.m_K.w is then this fragment's position over the viewport (u from the left, v from the top, the convention of nvn_mtl.m uv_proof).
# Proven on the source: the final assignments of those components are at the function's top level after any branch, the main function returns only at its end, and every
# variable they read is assigned once, as a linear form of P's components with constant coefficients (+, -, *, / by a constant, fma). Breath of the Wild's and Tears of the
# Kingdom's G-buffer decals (095cd6ad97fd779a, bb19fab2f950e587)
_TOK = re.compile(r'\s*(?:(out\.gl_Position\.[xyzw]|in\.m_\d+\.[xyzw])|(_\d+)|(\d+\.\d*(?:e[+-]?\d+)?|\d+)f?|(fma)|([-+*/(),]))')

def _lin(expr, env):
    """expr as {symbol: coefficient} ('1' the constant), or None: env(name) gives a variable's form"""
    toks, pos = [], 0
    while pos < len(expr):
        m = _TOK.match(expr, pos)
        if not m or m.end() == pos: return None
        toks.append(m.group(1) or m.group(2) or ('#' + m.group(3) if m.group(3) else None) or m.group(4) or m.group(5)); pos = m.end()
    toks = [t for t in toks if t]; i = [0]
    def add(a, b, s=1.0):
        r = dict(a)
        for k_, v in b.items(): r[k_] = r.get(k_, 0.0) + s * v
        return {k_: v for k_, v in r.items() if v}
    def const(a): return set(a) <= {'1'}
    def scale(a, c): return {k_: v * c for k_, v in a.items() if v * c}
    def peek(): return toks[i[0]] if i[0] < len(toks) else None
    def take(t=None):
        x = peek()
        if x is None or (t and x != t): raise ValueError
        i[0] += 1; return x
    def atom():
        t = take()
        if t == '-': return scale(unary(), -1.0)
        if t == '(': v = add_(); take(')'); return v
        if t == 'fma':
            take('('); a = add_(); take(','); b = add_(); take(','); c = add_(); take(')')
            return add(mul(a, b), c)
        if t.startswith('#'): return {'1': float(t[1:])} if float(t[1:]) else {}
        v = env(t)
        if v is None: raise ValueError
        return v
    def unary(): return atom()
    def mul(a, b):
        if const(a): return scale(b, a.get('1', 0.0))
        if const(b): return scale(a, b.get('1', 0.0))
        raise ValueError
    def mul_():
        v = unary()
        while peek() in ('*', '/'):
            op = take(); w = unary()
            if op == '*': v = mul(v, w)
            elif const(w) and w.get('1'): v = scale(v, 1.0 / w['1'])
            else: raise ValueError
        return v
    def add_():
        v = mul_()
        while peek() in ('+', '-'):
            op = take(); v = add(v, mul_(), 1.0 if op == '+' else -1.0)
        return v
    try:
        v = add_()
        return v if peek() is None else None
    except (ValueError, ZeroDivisionError):
        return None

SCREEN = {'x': {'Px': 0.5, 'Pw': 0.5}, 'y': {'Py': -0.5, 'Pw': 0.5}, 'w': {'Pw': 1.0}}   # the clip → screen varying
POSITION = {'x': {'Px': 1.0}, 'y': {'Py': 1.0}, 'w': {'Pw': 1.0}}                        # gl_Position itself

def _entry_screen(body, locn, want=SCREEN):
    """The locns (out struct members → K) whose .x, .y, .w are the linear forms want of the final position in one entry point's body (the text between its braces)"""
    if len(re.findall(r'\breturn\b', body)) != 1 or not re.search(r'\n    return out;\n$', body + '\n'): return set()
    depth, stmts = 0, []   # (depth, text) of each statement line
    lines = [ln.strip() for ln in body.split('\n')]
    for n, s in enumerate(lines):   # spirv-cross braces every block on lines of their own: a control statement without one is not read
        if re.match(r'(if|else|for|while|do|switch)\b', s) and (n + 1 >= len(lines) or lines[n + 1] != '{'): return set()
    for s in lines:
        if s == '{': depth += 1; continue
        if s == '}': depth -= 1; continue
        if s: stmts.append((depth, s))
    decl, last = {}, {}   # variable → (statement index, expression); output component → (statement index, depth, expression)
    nassign = collections.Counter(re.findall(r'(?<![\w.])(_\d+) = ', body))
    for n, (dp, s) in enumerate(stmts):
        m = re.fullmatch(r'(?:float|int|uint|bool|half) (_\d+) = (.+);', s)
        if m: decl[m.group(1)] = (n, dp, m.group(2)); continue
        m = re.fullmatch(r'out\.(gl_Position|m_\d+)\.([xyzw]) = (.+);', s)
        if m: last[(m.group(1), m.group(2))] = (n, dp, m.group(3)); continue
        m = re.fullmatch(r'out\.(gl_Position|m_\d+) = float4\((.+)\);', s)
        if m:
            parts = [p.strip() for p in m.group(2).split(',')]
            for c, p in zip('xyzw', parts if len(parts) == 4 else [None] * 4): last[(m.group(1), c)] = (n, dp, p)
    pos = {}
    for c in 'xyw':
        p = last.get(('gl_Position', c))
        if p is None or p[1] != 0 or p[2] is None: return set()
        pos[c] = p
    in_assigned = set(re.findall(r'\b(in\.m_\d+)(?:\.[xyzw]+)?\s*=[^=]', body))
    sym = {p[2]: 'P' + c for c, p in pos.items() if re.fullmatch(r'_\d+', p[2]) or (re.fullmatch(r'in\.m_\d+\.[xyzw]', p[2]) and p[2].rsplit('.', 1)[0] not in in_assigned)}   # a final position component that is a variable or an unmodified stage_in component: that expression is the symbol
    def env_at(at):
        memo = {}
        def env(name):
            if name.startswith('out.gl_Position.'):
                c = name[-1]; p = pos.get(c)
                return {'P' + c: 1.0} if p and p[0] < at else None   # read after its final assignment
            if name in sym: return {sym[name]: 1.0}
            if name in memo: return memo[name]
            d = decl.get(name)
            if not d or d[0] >= at or nassign[name] != 1: return None
            memo[name] = None; memo[name] = _lin(d[2], env_at(d[0])); return memo[name]
        return env
    got = set()
    for mem, k in locn.items():
        ok = True
        for c, w in want.items():
            a = last.get((mem, c))
            if not a or a[1] != 0 or a[2] is None or _lin(a[2], env_at(a[0])) != w: ok = False; break
        if ok: got.add(k)
    return got

def screen_varyings(msl, want=SCREEN):
    """The interpolated outputs (locn numbers, sorted) of a vertex shader that are its clip → screen varying in every entry point that returns the output struct"""
    ost = re.search(r'struct main0_out\s*\{(.*?)\};', msl, re.S)
    locn = {m.group(1): int(m.group(2)) for m in re.finditer(r'float4 (m_\d+) \[\[user\(locn(\d+)\)' + _INTERP_QUAL + r'\]\]', ost.group(1) if ost else '')}
    entries = list(re.finditer(r'\nvertex main0_out \w+\(.*?\)\n\{\n(.*?)\n\}\n', msl, re.S))
    if not locn or not entries: return []
    got = set(locn.values())
    for e in entries: got &= _entry_screen(e.group(1), locn, want)
    return sorted(got)

def screen_positions(msl):
    """The interpolated outputs (locn numbers, sorted) of a vertex shader that are gl_Position itself (.x, .y, .w) in every entry point that returns the output struct: the vertex side of
    an 'ndc' sample, whose pixel shader turns it into the screen UV (S2Arm 4804ac50)"""
    return screen_varyings(msl, POSITION)

def fold(msl, bindings, om_only_ok=False, preserve_sample_mask=False):
    """The readable-tile version main0_f added to msl (a pixel shader's source, or the compile unit dmsh_side.unit made of it), to be cut from the one compile of the shader's other entry
    points (dmsh_build.py ps_libraries); it was a source and a compile of its own. main0's body is dm_body_main0 (dmsh_side.shared_body), and each rewritable sample in it becomes
    (fx_i == k ? fb_k : the sample), fx_i and fb0-fb7 parameters of the body: main0_f passes its function constants FX_i and the tile's colours, every other caller -1 and zeros, which
    the always-inline body folds back to the plain sample, so main0 and the side entry points stay functions without function constants. main0_f writes each output to the
    attachments its OM_j_k name. Only the body is read and rewritten: a copy of a sample in another function would have no fb_k (483 of Breath of the Wild's variants once failed to
    compile on main0_u's copy: use of undeclared identifier 'fb0'). → (the source with main0_f, {'calls', 'mixed_regs', 'outputs'}), or (None, why)"""
    src = dmsh_side.shared_body(msl)
    if src is None: return None, 'main function signature not recognized'
    try: where, e = dmsh_side.body(src), dmsh_side.entry(src, 'main0')
    except ValueError as x: return None, str(x)
    if not where or not e: return None, 'main function signature not recognized'
    start, head, end = where; text = src[head:end]
    tex = {m.group(1) for m in re.finditer(r'texture2d<float> (\w+) \[\[id\(\d+\)\]\];', src)}
    samplers = {m.group(1) for m in re.finditer(r'sampler (\w+) \[\[id\(\d+\)\]\];', src)}
    locn = {m.group(1): int(m.group(2)) for m in re.finditer(r'float4 (m_\d+) \[\[user\(locn(\d+)\)' + _INTERP_QUAL + r'\]\];', src.split('struct main0_in', 1)[-1].split('};', 1)[0])}
    reg = {b['msl_name']: b['reg'] for b in bindings if b.get('kind') == abi.KIND_TEX and b.get('msl_name') and b.get('reg') is not None}
    # A sample the border colour correction wrapped (dmsh_rewrite.py border_emu) is taken whole: a tile read replaces the corrected sample, never feeds the correction.
    # Accepts combined or separate samplers, optional select(uv, float2(0.0), isnan(uv)), and explicit LOD 0 / bias / gradient2d.
    sample_extra = r'(?:,\s*(?:level\((?:0\.0f?|float\(0(?:\.0f?)?\)|0)\)|bias\([^()]*(?:\([^()]*\)[^()]*)*\)|gradient2d\([^()]*(?:\([^()]*\)[^()]*)*\)))?'
    pat = re.compile(
        r'(?P<bs>dm_bs\()?spvDescriptorSet0\.(?P<tname>\w+)\.sample\(spvDescriptorSet0\.(?P<sname>\w+), '
        r'(?P<uv_full>select\((?P<uv>_\d+), float2\(0\.0\), isnan\((?P=uv)\)\)|(?P<uv2>_\d+))(?P<extra>' + sample_extra + r')\)'
        r'(?(bs), spvDescriptorSet0\.%s, \d+u, spvDescriptorSet0\.(?P=tname), spvDescriptorSet0\.(?P=sname)%s, (?P=uv_full)(?P=extra)\))'
        % (abi.BORDER_MEMBER, abi.BORDER_TWIN)
    )
    screen_uv = _screen_uv_vars(text)
    fc_x, fc_y, fc_xy, fp_ctx = _frag_pix_aliases(text)
    # (start, end, match_text, texture slot, call, priority, share_key): priority 0 (projective, NDC, pixel-position, frag_pix) takes the 32 calls before 1 (tiled) and 2 (plain varying)
    raw = []
    for m in pat.finditer(text):
        member, smplr = m.group('tname'), m.group('sname')
        var = m.group('uv') or m.group('uv2')
        extra = m.group('extra') or ''
        if member not in tex or smplr not in samplers or member not in reg: continue
        is_bias_grad = bool(extra and ('bias(' in extra or 'gradient2d(' in extra))
        d = re.search(r'float2 %s = float2\((_\d+), (_\d+)\);' % var, text)
        a = d and re.search(r'float %s = in\.(m_\d+)\.x;' % d.group(1), text); b = d and re.search(r'float %s = in\.(m_\d+)\.y;' % d.group(2), text)
        if a and b and a.group(1) == b.group(1) and a.group(1) in locn and not is_bias_grad:
            how, prio, sk = {'varying_locn': locn[a.group(1)]}, 2, ('uv', locn[a.group(1)])
        else:
            pa, pb = (_proj(text, d.group(1), 'x', locn), _proj(text, d.group(2), 'y', locn)) if d else (None, None)
            fx, fy = (_frag_pos(text, d.group(1), 'x'), _frag_pos(text, d.group(2), 'y')) if d else (None, None)
            fvec = _frag_pos_vec(text, var) if not (fx and fy) else None
            na, nb = (_ndc(text, d.group(1), 'x', locn), _ndc(text, d.group(2), 'y', locn)) if d and not (pa and pa == pb) else (None, None)
            if pa and pa == pb: how, prio, sk = {'varying_locn': locn[pa], 'proj': 1}, 0, ('proj', locn[pa])
            elif na and na == nb: how, prio, sk = {'varying_locn': locn[na], 'proj': 1, 'ndc': 1}, 0, ('ndc', locn[na])
            elif fx and fy: how, prio, sk = {'frag_pos': [fx, fy]}, 0, ('fpos', tuple(map(tuple, (fx, fy))))
            elif fvec: how, prio, sk = {'frag_pos': fvec}, 0, ('fpos', tuple(map(tuple, fvec)))
            # A screen-derived coordinate no proof above follows, or any sample of a shader bf_want.tsv lists: read from the tile only after ORDER_FRAGMENTS_TILED (fb_tile_plan)
            elif var in screen_uv or om_only_ok: how, prio, sk = {'tiled': 1}, 1, ('tiled',)
            else: continue
        raw.append((m.start(), m.end(), m.group(0), reg[member], how, prio, sk))
    # Integer pixel reads: spvDescriptorSet0.<T>.read(uint2(gl_FragCoord.xy)[, 0]) and single-assignment aliases
    if '.read(' in text:
        for rm in re.finditer(r'spvDescriptorSet0\.(\w+)\.read\(', text):
            member = rm.group(1)
            if member not in tex or member not in reg: continue
            close_end = dmsh_side._close(text, rm.end(), '(', ')')
            if close_end < 0: continue
            inner = text[rm.end():close_end - 1].strip()
            pair = _split_args2(inner)
            if pair is not None:
                coord_expr, lod_expr = pair[0], pair[1].strip()
                if lod_expr not in ('0', '0u'): continue
            else:
                coord_expr = inner
            if not _is_frag_pix_expr(coord_expr, fc_x, fc_y, fc_xy, fp_ctx): continue
            raw.append((rm.start(), close_end, text[rm.start():close_end], reg[member], {'tiled': 1, 'coord': 'frag_pix'}, 0, ('frag_pix',)))
    raw.sort(key=lambda item: item[0])
    calls, slot_fc = [], {}   # every sample of one slot and kind shares its call (one function constant)
    for p in (0, 1, 2):
        for _, _, _, r, how, prio, sk in raw:
            if prio != p or (r, sk) in slot_fc or len(calls) >= 32: continue
            slot_fc[(r, sk)] = len(calls); calls.append({'fc': len(calls), 'tex_reg': r, **how})
    out_parts, pos, sites = [], 0, collections.Counter()
    for m_start, m_end, m_text, r, _, _, sk in raw:
        i = slot_fc.get((r, sk))
        if i is None or m_start < pos: continue
        sel = ''.join(f'fx{i} == {k} ? fb{k} : ' for k in range(NFB))
        out_parts.append(text[pos:m_start]); out_parts.append(f'({sel}{m_text})'); pos = m_end; sites[r] += 1
    if not calls and not om_only_ok:
        return None, 'no rewritable sample'
    # Mixed-use slots: the same texture also has other (non-rewritable) uses - at runtime this texture must not be switched to tile reads (the rewritten reads and the unrewritten ones would not see the same data)
    conv = sites
    mixed = sorted({reg[mb] for mb in reg if mb in tex and text.count(f'spvDescriptorSet0.{mb}.') > conv[reg[mb]]})
    om = re.search(r'struct main0_out\s*\{(.*?)\};', src, re.S)
    if not om: return None, 'no output struct'
    outs = [(t, n, int(c)) for t, n, c in re.findall(r'(\w+) (m_\d+) \[\[color\((\d+)\)\]\];', om.group(1))]
    extra_outs = list(re.findall(r'(\w+)\s+(\w+)\s+(\[\[depth\((?:any|greater|less)\)\]\]);', om.group(1)))
    rem = re.sub(r'\w+ m_\d+ \[\[color\(\d+\)\]\];', '', om.group(1))
    rem = re.sub(r'\w+\s+\w+\s+\[\[depth\((?:any|greater|less)\)\]\];', '', rem)
    if preserve_sample_mask:
        extra_outs += list(re.findall(r'(\w+)\s+(\w+)\s+(\[\[sample_mask\]\]);', om.group(1)))
        rem = re.sub(r'\w+\s+\w+\s+\[\[sample_mask\]\];', '', rem)
    # up to 8 outputs (S2Arm 69f75818: Xenoblade Chronicles 3's G-buffer decals and lights write 5 and 6), OM_j_k 64-127
    if not outs or len(outs) > 8 or rem.strip(): return None, 'the output struct is not plain color outputs (or has more than 8)'
    # Past 4 outputs only with a sample the host can prove reads this pixel (projective, NDC or pixel-position), a screen-derived one ('tiled', read after a tiled barrier), or a
    # profile's bf_want row: a version with only samples at a plain interpolated output is seldom drawn, and Xenoblade Chronicles 3 would have built 14,707 of them (about 22 KB each,
    # Mac and iPhone)
    if len(outs) > 4 and not om_only_ok and not any(c.get('proj') or c.get('frag_pos') or c.get('tiled') for c in calls): return None, 'more than 4 outputs and no sample a tile read can prove'
    rest = src[end:]
    if calls:   # the body's new parameters, and every call of it (the definition comes first) passing what turns the tile read off
        params = [f'int fx{i}' for i in range(len(calls))] + [f'float4 fb{k}' for k in range(NFB)]
        off = ', '.join(['-1'] * len(calls) + ['float4(0.0)'] * NFB)
        sig = src[start:head - 1]; sig += (', ' if not sig.endswith('(') else '') + ', '.join(params) + ')'
        parts, at = [], 0
        for m in re.finditer(r'\bdm_body_main0\(', rest):
            close = dmsh_side._close(rest, m.end(), '(', ')') - 1
            parts += [rest[at:close], (', ' if rest[m.end():close].strip() else '') + off]; at = close
        rest = ''.join(parts) + rest[at:]
    else: sig = src[start:head]
    consts = ''.join(f'constant int FX_{c["fc"]} [[function_constant({c["fc"]})]];\n' for c in calls) + \
             ''.join(f'constant bool FB_{k} [[function_constant({32 + k})]];\n' for k in range(NFB)) + \
             ''.join(f'constant bool OM_{j}_{k} [[function_constant({64 + 8 * j + k})]];\n' for j in range(len(outs)) for k in range(NFB))
    lead = src[:start]
    if 'using namespace metal;\n' not in lead: return None, 'no using namespace metal'
    lead = lead.replace('using namespace metal;\n', 'using namespace metal;\n\n' + consts, 1)
    # main0_f: main0's parameters and the tile's colours; a colour the pipeline does not read (FB_k false) is not passed to the body
    members = ''.join(f'    {t} {n}_at{k} [[color({k}), function_constant(OM_{j}_{k})]];\n' for j, (t, n, c) in enumerate(outs) for k in range(NFB)) + \
              ''.join(f'    {et} {en} {ea};\n' for et, en, ea in extra_outs)
    fbs = [f'float4 fb{k} [[color({k}), function_constant(FB_{k})]]' for k in range(NFB)]
    args = ', '.join(([e['args']] if e['args'] else []) + ([f'FX_{i}' for i in range(len(calls))] + [f'_fb{k}' for k in range(NFB)] if calls else []))
    load = ''.join(f'    float4 _fb{k} = float4(0.0);\n    if (FB_{k}) _fb{k} = fb{k};\n' for k in range(NFB)) if calls else ''
    put = ''.join(f'    if (OM_{j}_{k}) out.{n}_at{k} = r.{n};\n' for j, (t, n, c) in enumerate(outs) for k in range(NFB)) + \
          ''.join(f'    out.{en} = r.{en};\n' for _, en, _ in extra_outs)
    main0_f = (f'\nstruct main0_out_f\n{{\n{members}}};\n\n{e["attr"]}fragment main0_out_f main0_f({", ".join(e["params"] + fbs)})\n{{\n'
               f'{load}    main0_out r = dm_body_main0({args});\n    main0_out_f out = {{}};\n{put}    return out;\n}}\n')
    return lead + sig + ''.join(out_parts) + text[pos:] + rest + main0_f, {'calls': calls, 'mixed_regs': mixed, 'outputs': [{'color': c, 'type': t} for t, n, c in outs]}
