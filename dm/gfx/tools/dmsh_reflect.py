#!/usr/bin/env python3
# Reflection of a translated shader's MSL (spirv-cross's output), for dmsh_build.py: its vertex attributes, the bindings the host lays out (reflect, with the c2 handle decoding and
# the pool arrays it rewrites, pool_arrays), the driver segment words it reads (drv_reads) and those the replay does not fill (unfillable), and a pixel shader's raster facts
# (raster_facts). Functions of the MSL text and the library ABI (dmsh_abi.py) only, with no build state, so tests import them. Part of the translation chain (dmsh_chain.FILES)
# and of every shader's cache key (dmsh_build.py CODE_FP): what they find goes into the shader's library and its reflection json.
import ast, collections, re
import dmsh_abi as abi, dmsh_fetch, dmsh_geometry

# The NVN driver's constant segments have one layout in every game, which dm/gfx/nvn/dmsh_abi.h holds for the host and this build (through dmsh_abi.py); nvn_mtl.m fills them the same way at run time.
#   c2 C2_TEX + 8 r: handles bound with nvnCommandBufferBindTexture (combined texture and sampler), slot r. The driver has 32 such slots, but a game may bind higher ones, whose words lie in the
#     image table (Hades II binds slot 34, and no image), so a texture instruction's handle anywhere below the separate texture table names a combined slot. In the image
#     table that slot reads the image when one is bound there (nvn_mtl.m tex_slot_h): a size query of the image a compute shader writes (Unreal's GetDimensions on a RWTexture3D),
#     whose type the translator takes from the shader's surface instructions on that handle (dmsh_xlate ImageDims)
#   c2 C2_IMG + 8 r: images (nvnCommandBufferBindImage), slot r < C2_IMG_SLOTS
#   c2 C2_SEPTEX + 8 r: separate textures (nvnCommandBufferBindSeparateTexture), reported as slot SEPTEX_SLOT0 + r, where the host binds them (hle_nvn.c, NVN_SEPTEX_SLOT0)
#   c2 C2_SAMP + 8 r: separate samplers (nvnCommandBufferBindSeparateSampler), slot r < C2_SEP_SLOTS
#   c0 base + 0x10 r: storage buffer r (64-bit address, 32-bit size), base C0_SSBO_<stage> (the hull / domain stages' bases were never seen)
TEX_BASE, IMG_BASE, IMG_SLOTS, SEPTEX_BASE, SEPTEX_SLOT0, SAMP_BASE = abi.C2_TEX, abi.C2_IMG, abi.C2_IMG_SLOTS, abi.C2_SEPTEX, abi.SEPTEX_SLOT0, abi.C2_SAMP

SSBO = {'vs': abi.C0_SSBO_VS, 'cs': abi.C0_SSBO_CS, 'gs': abi.C0_SSBO_GS, 'ps': abi.C0_SSBO_PS, 'ts': abi.C0_SSBO_TS, 'ms': abi.C0_SSBO_MS}

def attributes(src):
    """The vertex attribute declarations, as matches of (type, name, location). Searched only in the lines from the first to the last: from any word of a 220 KB source the pattern costs 9 ms"""
    i, j = src.find('[[attribute('), src.rfind('[[attribute(')
    if i < 0: return []
    end = src.find('\n', j)
    return list(re.finditer(r'(\w+)\s+(\w+)\s*\[\[attribute\((\d+)\)\]\]', src[src.rfind('\n', 0, i) + 1:end if end >= 0 else len(src)]))

def in_word(src, i):   # whether a word character comes just before src[i]
    return i > 0 and (src[i - 1] == '_' or src[i - 1].isalnum())

def has_word(src, text):
    """Whether text, which starts with a word character, is in src with no word character before it: re.search(r'\\b' + text, src) found as text. A pattern that starts with \\b has no literal prefix to skip to"""
    i = src.find(text)
    while i >= 0:
        if not in_word(src, i): return True
        i = src.find(text, i + 1)
    return False

def far_plane(body):
    """Whether a vertex shader's main function draws on the far plane: the last stores to gl_Position.z and .w are one value (a register or the same constant), with no branches,
    no store of the whole position or of a swizzle, and the register defined once. z = w puts every vertex at the viewport's far value, the usual way to draw a sky; the host draws
    these with a depth bias towards that value and depth clamping (nvn_mtl.m draw), because Apple's rasterizer gives such triangles depths up to 2^-23 short of it
    (docs/reference/rendering.md, Depth on the far plane). The GL convention's z' = z/2 + w/2 (vs_depth) is the last store of main0 and keeps z = w, so it is skipped"""
    if re.search(r'\b(if|for|while|switch|do)\b', body) or re.search(r'out\.gl_Position(?:\.[xyzw]{2,})?\s*=[^=]', body): return False
    last = {}
    for m in re.finditer(r'out\.gl_Position\.([zw])\s*=\s*([^;]+);', body):
        v = m.group(2).strip()
        if m.group(1) == 'z' and v == 'fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5)': continue
        last[m.group(1)] = v
    v = last.get('z')
    if not v or v != last.get('w') or v in ('0.0', '-0.0'): return False
    if re.fullmatch(r'_\d+', v): return len(re.findall(r'(?<![\w.])%s\s*=[^=]' % re.escape(v), body)) == 1
    if re.fullmatch(r'in\.m_\d+\.[xyzw]', v): return not re.search(r'\b%s(?:\.[xyzw]+)?\s*=[^=]' % re.escape(v.rsplit('.', 1)[0]), body)
    return re.fullmatch(r'-?\d+\.\d*(?:e[+-]?\d+)?', v) is not None

_VS_DEPTH_Z = 'fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5)'
_SCMP_IMPLICIT = re.compile(r'\.sample_compare\s*\((?![^;]*\blevel\()')
_FNUM = re.compile(r'^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$')
_VP_UBO = re.compile(r'^\(\*spvDescriptorSet0\.vp_c(\d+)\)\._m0\[(\d+)\]\.([xyzw])$')

def _f32(x):
    import struct
    return struct.unpack('<f', struct.pack('<f', float(x)))[0]

def _i32(x):
    x = int(x) & 0xffffffff
    return x - 0x100000000 if x & 0x80000000 else x

def _u32(x):
    return int(x) & 0xffffffff

def _eval_vid_positions(body, last):
    """Pure AST-whitelisted evaluation of gl_Position(vid) for vid in 0..5 on attribute-less [[vertex_id]] VSs.
    Returns [[x,y,z,w], ...] (6 entries) or None if any expression uses UBO/SSBO/attributes/unsupported ops or yields NaN/Inf/<3 distinct vertices."""
    import math, struct
    if 'gl_VertexIndex' not in body or 'in.' in body: return None
    # Collect single-assignment scalar definitions of float/int/uint temporaries in main0
    decls = {}
    for m in re.finditer(r'^\s*(float|int|uint)\s+(_\w+)\s*=\s*([^;\n]+);', body, re.M):
        ty, name, expr = m.group(1), m.group(2), m.group(3).strip()
        if name in decls: return None
        decls[name] = (ty, expr)
    # Reject any reassignment of those temporaries
    for name in decls:
        if len(re.findall(r'(?<![\w.])%s\s*=(?!=)' % re.escape(name), body)) != 1: return None

    def to_py(expr):
        # Convert C/MSL scalar syntax into a small Python expression AST
        s = expr.strip()
        s = re.sub(r'\bas_type<float>\s*\(', '_as_f32(', s)
        s = re.sub(r'\bas_type<int>\s*\(', '_as_i32(', s)
        s = re.sub(r'\bas_type<uint>\s*\(', '_as_u32(', s)
        s = re.sub(r'\bfloat\s*\(', '_c_f32(', s)
        s = re.sub(r'\bint\s*\(', '_c_i32(', s)
        s = re.sub(r'\buint\s*\(', '_c_u32(', s)
        s = re.sub(r'(\d+)u\b', r'\1', s)
        return s

    def parse_ok(expr):
        try: tree = ast.parse(to_py(expr), mode='eval')
        except SyntaxError: return None
        for node in ast.walk(tree):
            if isinstance(node, (ast.Expression, ast.Load, ast.Constant, ast.UnaryOp, ast.BinOp, ast.Name, ast.Call, ast.operator, ast.unaryop)):
                if isinstance(node, ast.Constant) and not isinstance(node.value, (int, float)): return None
                if isinstance(node, ast.UnaryOp) and not isinstance(node.op, (ast.UAdd, ast.USub, ast.Invert)): return None
                if isinstance(node, ast.BinOp) and not isinstance(node.op, (ast.Add, ast.Sub, ast.Mult, ast.Div, ast.BitAnd, ast.BitOr, ast.BitXor, ast.LShift, ast.RShift)): return None
                if isinstance(node, ast.Call):
                    if not isinstance(node.func, ast.Name) or node.func.id not in ('fma', '_as_f32', '_as_i32', '_as_u32', '_c_f32', '_c_i32', '_c_u32'): return None
            else:
                return None
        return tree.body

    parsed_decls = {}
    for name, (ty, expr) in decls.items():
        node = parse_ok(expr)
        if node is not None: parsed_decls[name] = (ty, node)
    roots = {}
    for c in 'xyzw':
        v = last.get(c)
        if v is None: return None
        node = parse_ok(v)
        if node is None: return None
        roots[c] = node

    def ev(node, env, depth):
        if depth > 48: raise ValueError('deep')
        if isinstance(node, ast.Constant): return node.value
        if isinstance(node, ast.Name):
            if node.id == 'gl_VertexIndex': return env['gl_VertexIndex']
            if node.id in env: return env[node.id]
            if node.id not in parsed_decls: raise ValueError('unknown')
            ty, dn = parsed_decls[node.id]
            val = ev(dn, env, depth + 1)
            val = _f32(val) if ty == 'float' else _i32(val) if ty == 'int' else _u32(val)
            env[node.id] = val
            return val
        if isinstance(node, ast.UnaryOp):
            x = ev(node.operand, env, depth + 1)
            if isinstance(node.op, ast.UAdd): return x
            if isinstance(node.op, ast.USub): return -x
            if isinstance(node.op, ast.Invert): return ~int(x)
        if isinstance(node, ast.BinOp):
            a, b = ev(node.left, env, depth + 1), ev(node.right, env, depth + 1)
            if isinstance(a, float) or isinstance(b, float):
                a, b = float(a), float(b)
                if isinstance(node.op, ast.Add): return _f32(a + b)
                if isinstance(node.op, ast.Sub): return _f32(a - b)
                if isinstance(node.op, ast.Mult): return _f32(a * b)
                if isinstance(node.op, ast.Div):
                    if b == 0.0: raise ValueError('div0')
                    return _f32(a / b)
                raise ValueError('fbitop')
            ai, bi = int(a), int(b)
            if isinstance(node.op, ast.Add): return _i32(ai + bi)
            if isinstance(node.op, ast.Sub): return _i32(ai - bi)
            if isinstance(node.op, ast.Mult): return _i32(ai * bi)
            if isinstance(node.op, ast.BitAnd): return ai & bi
            if isinstance(node.op, ast.BitOr): return ai | bi
            if isinstance(node.op, ast.BitXor): return ai ^ bi
            if isinstance(node.op, ast.LShift): return _u32(ai << (bi & 31))
            if isinstance(node.op, ast.RShift): return ai >> (bi & 31)
            raise ValueError('iop')
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
            fn = node.func.id
            args = [ev(a, env, depth + 1) for a in node.args]
            if fn == 'fma' and len(args) == 3: return _f32(float(args[0]) * float(args[1]) + float(args[2]))
            if len(args) != 1: raise ValueError('arity')
            x = args[0]
            if fn == '_as_f32': return struct.unpack('<f', struct.pack('<I', _u32(x)))[0]
            if fn == '_as_i32': return struct.unpack('<i', struct.pack('<f', float(x)))[0] if isinstance(x, float) else _i32(x)
            if fn == '_as_u32': return struct.unpack('<I', struct.pack('<f', float(x)))[0] if isinstance(x, float) else _u32(x)
            if fn == '_c_f32': return _f32(x)
            if fn == '_c_i32': return _i32(int(x))
            if fn == '_c_u32': return _u32(int(x))
        raise ValueError('node')

    pts = []
    try:
        for vid in range(6):
            env = {'gl_VertexIndex': vid}
            p = [float(ev(roots[c], env, 0)) for c in 'xyzw']
            if any(not math.isfinite(x) for x in p): return None
            pts.append(p)
    except Exception:
        return None
    if len({(p[0], p[1]) for p in pts[:3]}) < 3: return None
    return pts

def _parse_affine_chain(body, var_attr):
    """Map scalar float SSA temporaries to affine expressions (attr_name, comp, scale, bias) or constants ('const', None, 0.0, val) or UBO scalars ('ubo', (slot, vec, comp), 1.0, 0.0)."""
    exprs = dict(var_attr)   # name -> (attr_name, comp, 1.0, 0.0)
    decls = re.findall(r'^\s*float\s+(_\w+)\s*=\s*([^;\n]+);', body, re.M)
    reassigned = {n for n in (d[0] for d in decls) if len(re.findall(r'(?<![\w.])%s\s*=(?!=)' % re.escape(n), body)) != 1}

    def resolve(e):
        e = e.strip()
        if e in exprs: return exprs[e]
        if _FNUM.fullmatch(e): return ('const', None, 0.0, float(e))
        mu = _VP_UBO.fullmatch(e)
        if mu and int(mu.group(1)) >= 3:
            return ('ubo', (int(mu.group(1)) - 3, int(mu.group(2)), 'xyzw'.index(mu.group(3))), 1.0, 0.0)
        # fma(a, s, b)
        mf = re.fullmatch(r'fma\(([^,]+),\s*([^,]+),\s*([^)]+)\)', e)
        if mf:
            r0, r1, r2 = resolve(mf.group(1)), resolve(mf.group(2)), resolve(mf.group(3))
            if r0 and r1 and r2 and r2[0] == 'const':
                if r0[0] not in ('const', 'ubo') and r1[0] == 'const':
                    return (r0[0], r0[1], r0[2] * r1[3], r0[3] * r1[3] + r2[3])
                if r1[0] not in ('const', 'ubo') and r0[0] == 'const':
                    return (r1[0], r1[1], r1[2] * r0[3], r1[3] * r0[3] + r2[3])
            return None
        # a * k, k * a, a + k, k + a, a - k
        mb = re.fullmatch(r'([_\w.+-]+)\s*([*+-])\s*([_\w.+-]+)', e)
        if mb:
            ra, op, rb = resolve(mb.group(1)), mb.group(2), resolve(mb.group(3))
            if ra and rb:
                if op == '*':
                    if ra[0] not in ('const', 'ubo') and rb[0] == 'const': return (ra[0], ra[1], ra[2] * rb[3], ra[3] * rb[3])
                    if rb[0] not in ('const', 'ubo') and ra[0] == 'const': return (rb[0], rb[1], rb[2] * ra[3], rb[3] * ra[3])
                    if ra[0] == 'const' and rb[0] == 'const': return ('const', None, 0.0, ra[3] * rb[3])
                elif op == '+':
                    if ra[0] not in ('const', 'ubo') and rb[0] == 'const': return (ra[0], ra[1], ra[2], ra[3] + rb[3])
                    if rb[0] not in ('const', 'ubo') and ra[0] == 'const': return (rb[0], rb[1], rb[2], rb[3] + ra[3])
                    if ra[0] == 'const' and rb[0] == 'const': return ('const', None, 0.0, ra[3] + rb[3])
                elif op == '-':
                    if ra[0] not in ('const', 'ubo') and rb[0] == 'const': return (ra[0], ra[1], ra[2], ra[3] - rb[3])
                    if ra[0] == 'const' and rb[0] == 'const': return ('const', None, 0.0, ra[3] - rb[3])
        return None

    for name, e in decls:
        if name in reassigned or name in exprs: continue
        r = resolve(e)
        if r is not None: exprs[name] = r
    return resolve

def raster_facts(stage, src):
    """Static facts needed for the runtime proof that the load can be skipped (full-coverage first draw) (nvn_mtl.m first_draw_covers):
        Vertex: whether position x / y / z are an affine function of one vertex attribute (or deterministic [[vertex_id]] clip positions), with no branches and no clip distances in the main function;
        Fragment: whether it may discard (discard_fragment), whether it writes sample_mask, which color indices it writes, and whether it has an implicit-LOD sample_compare.
        Anything unrecognized is treated as "unprovable" (pos_attr = -1 / discard = 1).
        Also, not for that proof: whether a fragment shader reads the primitive ID, which a specialized Metal 4 pipeline does not give it (nvn_mtl.m pso_build_ex), and a vertex shader's
        clip → screen varyings (screen, dmsh_fetch.py screen_varyings) and outputs that are the clip position itself (screen_pos, screen_positions), the vertex side of the same-pixel proof for a projective sample's tile read (nvn_mtl.m fb_tile_plan), and whether it
        draws on the far plane (far, far_plane)"""
    if stage == 'ps':
        out = re.search(r'struct main0_out\s*\{(.*?)\};', src, re.S)
        mem = out.group(1) if out else ''
        return {'discard': int('discard_fragment' in src), 'sample_mask': int('sample_mask' in mem), 'primitive_id': int('[[primitive_id]]' in src),
                'scmp_implicit': int(bool(_SCMP_IMPLICIT.search(src))),
                'colors': sorted({int(x) for x in re.findall(r'\[\[color\((\d+)\)\]\]', mem)}),
                # the colour outputs main0 declares float, unsigned and signed (bitmaps): a pipeline whose target takes another class takes the typed-output entry point (nvn_mtl.m pso_desc)
                **{k: sum(1 << int(c) for ty, c in re.findall(r'^\s*(\w+)\s+\w+\s*\[\[color\((\d+)\)[^\]]*\]\];', mem, re.M) if ty.startswith(p))
                   for k, p in (('float_colors', ('float', 'half')), ('uint_colors', ('uint',)), ('sint_colors', ('int',)))}}
    if stage != 'vs': return {}
    scr: dict[str, object] = {'screen': dmsh_fetch.screen_varyings(src)}   # clip → screen varyings (dmsh_fetch.py): the vertex side of a projective sample's tile read
    pos = dmsh_fetch.screen_positions(src)   # outputs that are gl_Position itself: the vertex side of an 'ndc' sample's tile read (only when there are any, so other reflections stay as they were)
    if pos: scr['screen_pos'] = pos
    body = re.search(r'\bvertex\s+\w+\s+\w+\s*\(.*?\)\s*\{(.*)\}\s*$', src, re.S)   # the main function is the last function in the file
    if body and far_plane(body.group(1)): scr['far'] = 1
    if not body or re.search(r'\b(if|for|while|switch|do)\b|clip_distance|ClipDistance', body.group(1)): return {'pos_attr': -1, **scr}
    b = body.group(1)
    # Reject swizzle writes (e.g. out.gl_Position.xy = ...); support scalar .c = and whole-vector float4(a, b, c, d)
    if re.search(r'out\.gl_Position\.[xyzw]{2,}\s*=[^=]', b): return {'pos_attr': -1, **scr}
    last = {}
    for m in re.finditer(r'out\.gl_Position(?:\.([xyzw]))?\s*=\s*([^;]+);', b):
        comp, val = m.group(1), m.group(2).strip()
        if comp is None:
            mv = re.fullmatch(r'float4\(([^,]+),\s*([^,]+),\s*([^,]+),\s*([^)]+)\)', val)
            if not mv: return {'pos_attr': -1, **scr}
            for c, g in zip('xyzw', mv.groups()): last[c] = g.strip()
        else:
            if comp == 'z' and val == _VS_DEPTH_Z: continue   # skip dmsh_entry.vs_depth's GL depth remap
            last[comp] = val
    attr = {m.group(2): int(m.group(3)) for m in attributes(src)}
    if not attr:
        pts = _eval_vid_positions(b, last)
        if pts is not None: return {'pos_attr': -1, 'pos_vid': pts, **scr}
        return {'pos_attr': -1, **scr}
    var = {m.group(1): (m.group(2), m.group(3)) for m in re.finditer(r'float\s+(_\w+)\s*=\s*in\.(\w+)\.([xyzw]);', b)}
    var_aff = {k: (v[0], v[1], 1.0, 0.0) for k, v in var.items()}
    resolve = _parse_affine_chain(b, var_aff)
    rx, ry, rz, rw = (resolve(last.get(c, '')) for c in 'xyzw')
    if not rx or not ry or not rz or not rw: return {'pos_attr': -1, **scr}
    if rx[0] not in attr or rx[1] != 'x' or ry[0] != rx[0] or ry[1] != 'y' or rx[2] == 0.0 or ry[2] == 0.0: return {'pos_attr': -1, **scr}
    if rw[0] == 'const' and rw[3] == 1.0: w = 'one'
    elif rw[0] == rx[0] and rw[1] == 'w' and rw[2] == 1.0 and rw[3] == 0.0: w = 'attr'
    else: return {'pos_attr': -1, **scr}
    extra_pos = {}
    if rz[0] == rx[0] and rz[1] == 'z' and rz[2] != 0.0:
        if (rx[2], ry[2], rz[2], rx[3], ry[3], rz[3]) != (1.0, 1.0, 1.0, 0.0, 0.0, 0.0):
            extra_pos.update(pos_z='attr', pos_scale=[rx[2], ry[2], rz[2]], pos_bias=[rx[3], ry[3], rz[3]])
    elif rz[0] == 'const':
        extra_pos.update(pos_z='const', pos_scale=[rx[2], ry[2], 0.0], pos_bias=[rx[3], ry[3], rz[3]])
    elif rz[0] == 'ubo' and isinstance((ubo := rz[1]), tuple):
        extra_pos.update(pos_z='ubo', pos_scale=[rx[2], ry[2], 1.0], pos_bias=[rx[3], ry[3], 0.0], pos_z_ubo=list(ubo))
    else:
        return {'pos_attr': -1, **scr}
    # uv pass-through (used for the "this-pixel addressing" proof in merge B step 2): the .x / .y of interpolated output locn K are taken unchanged from the .x / .y of vertex attribute A → uv_from_attr[K] = A
    ost = re.search(r'struct main0_out\s*\{(.*?)\};', src, re.S)
    locn = {m.group(1): int(m.group(2)) for m in re.finditer(r'(m_\d+) \[\[user\(locn(\d+)\)(?:,\s*(?:center_perspective|center_no_perspective|centroid_perspective|centroid_no_perspective|sample_perspective|sample_no_perspective))?\]\]', ost.group(1) if ost else '')}
    olast = {}
    for m in re.finditer(r'out\.(m_\d+)\.([xyzw])\s*=\s*([^;]+);', b): olast[(m.group(1), m.group(2))] = m.group(3).strip()
    uv, aff = {}, {}
    for mem, k in locn.items():
        sx, sy = var.get(olast.get((mem, 'x'), '')), var.get(olast.get((mem, 'y'), ''))
        if sx and sy and sx[0] == sy[0] and sx[0] in attr and sx[1] == 'x' and sy[1] == 'y': uv[str(k)] = attr[sx[0]]; continue
        # Affine: component = fma(attribute component, uniform[slot].vector[i].component, uniform[slot].vector[j].component) (vp_cN is uniform slot N − 3)
        def fm(v_):
            m = re.search(r'float %s = fma\((_\w+), \(\*spvDescriptorSet0\.vp_c(\d+)\)\._m0\[(\d+)\]\.([xyzw]), \(\*spvDescriptorSet0\.vp_c(\d+)\)\._m0\[(\d+)\]\.([xyzw])\);' % re.escape(v_), b)
            if not m or m.group(1) not in var: return None
            return var[m.group(1)], [int(m.group(2)) - 3, int(m.group(3)), 'xyzw'.index(m.group(4))], [int(m.group(5)) - 3, int(m.group(6)), 'xyzw'.index(m.group(7))]
        fx, fy = fm(olast.get((mem, 'x'), '')), fm(olast.get((mem, 'y'), ''))
        if fx and fy and fx[0][0] == fy[0][0] and fx[0][0] in attr and fx[0][1] == 'x' and fy[0][1] == 'y' and min(fx[1][0], fx[2][0], fy[1][0], fy[2][0]) >= 0:
            aff[str(k)] = {'attr': attr[fx[0][0]], 'sx': fx[1], 'ox': fx[2], 'sy': fy[1], 'oy': fy[2]}
    return {'pos_attr': attr[rx[0]], 'pos_w': w, 'uv_from_attr': uv, 'uv_affine': aff, **extra_pos, **scr}

def decode_tex(name):
    """fp_t_cb{slots}_{handle} / fp_t_tcb_{handle}: texture slot, sampler slot (Ryujinx TextureHandle encoding; c[2] handle table). Handle type 3 (SeparateConstantSamplerHandle) carries a constant
    sampler ID instead of a second offset, so only the first offset can name the texture (const_sampler gives the ID)"""
    m = re.match(r'[a-z]+_[ti]\w*?_(?:cb(\d+)|tcb)_([0-9A-F]+)', name)
    if not m: return None
    slots = int(m.group(1)) if m.group(1) else -1; h = int(m.group(2), 16)
    tb = (slots & 0xffff) if slots >= 0 else 2; sb = ((slots >> 16) - 1) if slots >= 0 and (slots >> 16) else tb
    o0, o1, ty = h & 0x3fff, (h >> 14) & 0x3fff, h >> 28
    def slot(word, base, cb): return (word * 4 - base) // abi.C2_ROW if cb == 2 and word * 4 >= base and (word * 4 - base) % abi.C2_ROW == 0 else None
    words = [o0] + ([o1] if ty else [])
    if re.match(r'[a-z]+_i', name):   # image
        return next((slot(x, IMG_BASE, tb) for x in words if IMG_BASE <= x * 4 < IMG_BASE + abi.C2_ROW * IMG_SLOTS and slot(x, IMG_BASE, tb) is not None), None), None, ty
    tw = [o0] if ty == 3 else words
    t = next((slot(x, TEX_BASE, tb) for x in tw if slot(x, TEX_BASE, tb) is not None and x * 4 < SEPTEX_BASE), None)
    if t is None: t = next((SEPTEX_SLOT0 + slot(x, SEPTEX_BASE, tb) for x in tw if slot(x, SEPTEX_BASE, tb) is not None and x * 4 < SAMP_BASE), None)
    s = next((slot(x, SAMP_BASE, sb) for x in words if x * 4 >= SAMP_BASE and slot(x, SAMP_BASE, sb) is not None), None) if ty != 3 else None
    return t, s, ty

def const_sampler(name):
    """The constant sampler ID of a type-3 handle (fp_t_cb65538_3041005C: the texture handle at c2 word 0x5C ORed with sampler 0x104), or None"""
    m = re.match(r'[a-z]+_t\w*?_(?:cb(\d+)|tcb)_([0-9A-F]+)', name)
    if not m: return None
    h = int(m.group(2), 16)
    return (h >> 14) & 0x3fff if h >> 28 == 3 else None

def decode_ubo_tex(name):
    """Bindless texture: the handle is written by the game into its own uniform buffer (fp_t_cb7_2A = c[7] word 0x2A). Returns (texture: (uniform slot, byte offset), sampler: (slot, offset));
    handle type 0 = combined handle (one 32-bit word: low 20 bits texture ID, high 12 bits sampler ID), 1 = the sampler handle is in another word (its slot is the high 16 bits of slots − 1). This game's whole library uses only type 0 (1850 shaders)
    Type 3: the sampler is a constant ID (Monster Hunter Rise: a texture handle at c[5] word 0x28 with sampler 0x104); the sampler part is then ('id', ID).
    Type 1 with the sampler word in the driver table: the texture handles are the game's, one separate sampler the shader's own (Kirby Air Riders: array<depth2d<float>, 32> fp_t2ds_cb196614_10570000, c[6] and the
    word at c2 byte 0x570, about 5,700 pixel and compute shaders, its shadows and lights); the sampler part is then ('c2', byte offset)"""
    m = re.match(r'[a-z]+_t\w*?_cb(\d+)_([0-9A-F]+)', name)
    if not m: return None
    slots, h = int(m.group(1)), int(m.group(2), 16)
    tb = slots & 0xffff; sb = (slots >> 16) - 1 if slots >> 16 else tb
    o0, o1, ty = h & 0x3fff, (h >> 14) & 0x3fff, h >> 28
    if not 3 <= tb <= 16 or ty not in (0, 1, 3) or (ty == 1 and sb != 2 and not 3 <= sb <= 16): return None
    return (tb - 3, o0 * 4), (('id', o1) if ty == 3 else ('c2', o1 * 4) if ty and sb == 2 else (sb - 3, o1 * 4) if ty else (tb - 3, o0 * 4))

def decode_ubo_img(name):
    """An image whose handle the game keeps in its own uniform buffer (<stage>_i_cb<n>_<word>_<format>: Unreal Engine 5.4 on the Switch 2 keeps every image in c[3]). Returns (uniform slot, byte offset)"""
    m = re.match(r'[a-z]+_i\w*?_cb(\d+)_([0-9A-F]+)', name)
    return (int(m.group(1)) - 3, int(m.group(2), 16) * 4) if m and 3 <= int(m.group(1)) <= 16 else None

def buffer_image_bias(name, res):
    """A buffer image's or buffer texture's index in the offset table (dmsh_abi.h DMSH_TBIAS_BANK), which the translator gives it as "tbx" (TranslationFlags.MetalBufferImageBias),
    found by the constant buffer slot and the handle its name carries (<stage>_i_cb<slots>_<handle>_<format> for an image, <stage>_t_cb<slots>_<handle> for a texture, <stage>_tb_...
    for an array of buffer textures, _tcb_<handle> for a handle in no constant buffer) in the translator's images or textures; None for any other binding. An array's is its first
    element's, the rest following it"""
    m = re.match(r'[a-z]+_([ti])[a-z0-9]*_(?:cb(\d+)|tcb)_([0-9A-F]+)(?:_|$)', name)
    if not m: return None
    slots, h = int(m.group(2)) if m.group(2) else None, int(m.group(3), 16)
    return next((i['tbx'] for i in res.get('images' if m.group(1) == 'i' else 'textures', ()) if 'tbx' in i and i['handle'] == h and (i['cbuf_slot'] == slots if slots is not None else i['cbuf_slot'] < 0)), None)

def buffer_bias_entries(res):
    """The offset table's length in entries, as the translator declares it (uint4 data[], ResourceManager.GetBufferImageBiasBinding): every entry given out, an array's one per element"""
    n = max((i['tbx'] + max(i.get('array', 1), 1) for k in ('textures', 'images') for i in res.get(k, ()) if 'tbx' in i), default=0)
    return (n + 3) // 4 * 4

def c2_array(name, ty):
    """An array of handles in the driver table c2 that the shader indexes at run time (Ryujinx's texture array from a buffer, here bank 2: <stage>_t<type>_cb<slots>_<handle>, declared
    array<element, n>, one element per c2 handle word; the index is the handle's byte offset ÷ 8). Luigi's Mansion 3: 586 pixel shaders sample their shadow cascades from
    array<texture2d_array<float>, n> fp_t2das_cb2_0, the index (0x80 + a cascade offset) ÷ 8. Handle type 1 ORs one fixed separate sampler word into every element's handle:
    EA SPORTS FC 27's lights, fp_t2d_cb196610_10570000 (texture words from c2 byte 0, the sampler word at c2 byte 0x570), indexed by separate texture i at element 45 + i.
    → (the c2 byte offset of element 0 (element k = the handle at that offset + 8k), the c2 byte offset of the sampler word or None), or None"""
    m = re.fullmatch(r'[a-z]+_t\w*?_cb(\d+)_([0-9A-F]+)', name[:-5] if name.endswith('Smplr') else name)
    if not m or not ty.startswith('array<'): return None
    slots, h = int(m.group(1)), int(m.group(2), 16)
    if h >> 28 == 0 and slots == 2: return (h & 0x3fff) * 4, None
    if h >> 28 == 1 and slots & 0xffff == 2 and (slots >> 16) - 1 == 2: return (h & 0x3fff) * 4, ((h >> 14) & 0x3fff) * 4
    return None

POOL_MIN = 33   # arrays at least this long are pools: Program.cs sizes Ryujinx's handle fallback by the pools, the vendored BindlessElimination keeps 32-entry slot arrays (NvnSlotArrayLength)

# The test is a plain load: an atomic one, even relaxed, goes to the shared cache every time, and the reads of a pass name a few IDs, so its pixels queue on the same word.
# A 1536x864 pass of 16 marks a pixel over 16 IDs: 2.60 ms atomic, 0.34 plain, 0.18 with no mark (Apple M6). A stale 0 costs an OR that changes nothing; a bit only goes
# from 0 to 1 while a submission runs, as the host clears one (pool_seen_clear) only for an ID registered anew, which work committed after it reads.
# The function constant abi.POOL_MARK_FC (true: off) compiles the mark out for the frames whose reads the host does not need (nvn_mtl.m pm_frame): a store, even one never taken, keeps
# Apple's GPUs from removing hidden surfaces of a fragment shader and moves a discarding one's depth test after it. Undefined, every read marks as before (upstream c0fdbda57, part 1)
POOL_MARK = f"""constant bool dm_pool_mark_off [[function_constant({abi.POOL_MARK_FC})]];
constant bool dm_pool_mark_live = !is_function_constant_defined(dm_pool_mark_off) || !dm_pool_mark_off;
template<typename P> static inline __attribute__((always_inline)) uint dm_pool_mark(constant P* p, uint i)
{{
    if (dm_pool_mark_live) {{
        device uint* w = reinterpret_cast<device uint*>(p->seen) + (i >> 5);
        uint b = 1u << (i & 31u);
        if (!(*w & b)) atomic_fetch_or_explicit(reinterpret_cast<device atomic_uint*>(w), b, memory_order_relaxed);
    }}
    return i;
}}

"""

POOL_ROWS = """struct spvPoolBufF
{
    uint n;
    uint bias;
    ulong seen;
    array<texture_buffer<float>, 1> e;
};

struct spvPoolBufU
{
    uint n;
    uint bias;
    ulong seen;
    array<texture_buffer<uint>, 1> e;
};

struct spvPoolBufS
{
    uint n;
    uint bias;
    ulong seen;
    array<texture_buffer<int>, 1> e;
};

template<typename R> static inline __attribute__((always_inline)) float4 dm_pool_read2d(constant R* p, uint idx, uint2 coord, uint lod = 0u)
{
    if (lod == 0u) {
        uint elem = coord.y * 16384u + coord.x;
        uint lead = reinterpret_cast<constant uint*>(reinterpret_cast<constant uchar*>(p->buffers) + p->buffers->bias)[idx];
        if (lead != ~0u) return (&p->buffers->e[0])[idx].read(elem + lead);
        lead = reinterpret_cast<constant uint*>(reinterpret_cast<constant uchar*>(p->ubuffers) + p->ubuffers->bias)[idx];
        if (lead != ~0u) return as_type<float4>((&p->ubuffers->e[0])[idx].read(elem + lead));
        lead = reinterpret_cast<constant uint*>(reinterpret_cast<constant uchar*>(p->sbuffers) + p->sbuffers->bias)[idx];
        if (lead != ~0u) return as_type<float4>((&p->sbuffers->e[0])[idx].read(elem + lead));
    }
    return (&p->rows->e[0])[idx].read(coord, lod);
}

"""

def _pool_has_read(src, nm):
    for m in re.finditer(r'[\w.]+\.%s\[' % re.escape(nm), src):
        depth, j = 1, m.end()
        while depth and j < len(src):
            depth += {'[': 1, ']': -1}.get(src[j], 0); j += 1
        if depth == 0 and src.startswith('.read(', j): return True
    return False

def pool_arrays(src):
    """Ryujinx's arrays for a texture handle it cannot trace to one slot (<stage>_<t|s>_cb0_40000000, indexed by the handle's texture / sampler ID), sized to the whole ID ranges
    (Program.cs QueryTextureArrayLengthFromPool, 2^20 and 2^12) → a pointer to a pool the replay keeps per element type (nvn_mtl.m pool_gpu): struct spvPool_<name> { uint n; ulong seen;
    array<element, 1> e; }, read as (&e[0])[min(index, n)], n being the highest ID the host filled. A read of a texture pool also sets the ID's bit in the bitmap at seen (dm_pool_mark), as which IDs a
    shader reads is known only here: the host makes those textures instead of all of them. The word is read first, with a plain load: a bit is set once, so nearly every read costs a load, not an atomic. The struct declares one element: Metal's argument encoder walks every element
    of a declared array (AGX IndirectArgumentLayoutGen2::parseArray), and for 2^20 textures that took 57 ms and 66 MB per encoder (9.7 GB in Mario Party Superstars' prewarm);
    the elements are 8-byte resource IDs, so the pointer reaches the rest (checked on the GPU). Mario Party Superstars' characters read their light textures' handles from a
    storage buffer (6,370 pixel shaders). The argument IDs are then renumbered in member order, a pointer taking one and any other array its length, as the host lays the buffer out.
    Buffer textures and images keep their 32-entry slot arrays (tex_dyn_slots). ValueError on a use of a pool array the rewrite does not cover.
    A 2D float texture pool that also uses .read() (1D buffer-texture fetches wrapped by the translator into 16384-wide 2D rows: FF7 Rebirth MassiveEnvironment) uses a 5-word header
    (spvPoolRows_<name>, abi.POOL_ROW_WORDS) pointing to the 2D pool plus the float/uint/sint texture_buffer pools (nvn_mtl.m encode_args_ NVN_RB_TEXP && b->f1d), and routes .read()
    through dm_pool_read2d() so buffer textures resolve to their texture_buffer with element lead while true 2D textures fall back to rows.
    An array of the handles in one of the game's uniform buffers (Ryujinx's texture array from a buffer, as long as a 64 KB buffer's handles, Program.cs QueryTextureArrayLengthFromBuffer) takes
    the same form: the host keeps a table of that buffer's handles, as long as its last handle (nvn_mtl.m htab_gpu), so the element index is unchanged and only the textures the table names are made.
    A table's reads are not marked: its index is an element of the table, not a texture ID, and the host has made every texture the table names already (it leaves seen 0). Marked through that
    null address, Fire Emblem Fortune's Weave's lighting pass took 197 ms a frame on an M1 Pro (PR #1738)"""
    body = re.search(r'struct spvDescriptorSetBuffer0\s*\{(.*?)\};', src, re.S)
    if not body: return src
    pools = {}
    def to_pointer(m):
        if int(m.group(3)) < POOL_MIN or not (m.group(4).endswith('_cb0_40000000') or decode_ubo_tex(m.group(4).removesuffix('Smplr'))): return m.group(0)
        el, nm = m.group(2), m.group(4)
        mk = el != 'sampler' and nm.endswith('_cb0_40000000')
        rows = mk and el == 'texture2d<float>' and _pool_has_read(src, nm)
        pools[nm] = (el, int(m.group(3)), mk, rows)   # element, length, marked (a texture pool's reads), wrapped-1D rows header
        return f'{m.group(1)}constant {"spvPoolRows" if rows else "spvPool"}_{nm}* {nm} [[id('
    members = re.sub(r'^(\s*)array<(.+), (\d+)> (\w+) \[\[id\(', to_pointer, body.group(1), flags=re.M)
    if not pools: return src
    aid = 0
    def renumber(m):
        nonlocal aid
        a = re.fullmatch(r'array<.+, (\d+)>', m.group(2).strip())
        out = f'{m.group(1)}{m.group(2)} {m.group(3)} [[id({aid}){m.group(5)}]];'
        aid += int(a.group(1)) if a else 1
        return out
    members = re.sub(r'^(\s*)(.+?)\s+(\w+)\s*\[\[id\((\d+)\)((?:\s*,\s*\w+\(\d+\))*)\]\];', renumber, members, flags=re.M)
    has_rows = any(rw for _, _, _, rw in pools.values())
    structs = ''
    for nm, (el, n, _, rw) in pools.items():
        structs += f'struct spvPool_{nm}\n{{\n    uint n;\n    ulong seen;\n    array<{el}, 1> e;\n}};\n\n'
        if rw:
            structs += (f'struct spvPoolRows_{nm}\n{{\n    ulong n;\n    constant spvPool_{nm}* rows;\n'
                        f'    constant spvPoolBufF* buffers;\n    constant spvPoolBufU* ubuffers;\n    constant spvPoolBufS* sbuffers;\n}};\n\n')
    marked = any(mk for _, _, mk, _ in pools.values())
    prefix = (POOL_MARK if marked else '') + (POOL_ROWS if has_rows else '')
    structs = prefix + structs
    i = body.start()
    src = src[:i] + structs + src[i:body.start(1)] + members + src[body.end(1):]
    for nm, (el, _, mk, rw) in pools.items():   # base.name[index] → (&base.name->e[0])[min(uint(index), base.name->n)], the index taken with its brackets balanced
        out, pos = [], 0
        for m in re.finditer(r'([\w.]+)\.%s\[' % re.escape(nm), src):
            if m.start() < pos: continue
            depth, j = 1, m.end()
            while depth:
                if j >= len(src): raise ValueError(f'{nm}: unbalanced index')
                depth += {'[': 1, ']': -1}.get(src[j], 0); j += 1
            base = f'{m.group(1)}.{nm}'
            raw_idx = src[m.end():j - 1]
            if rw:
                idx_expr = f'dm_pool_mark({base}->rows, min(uint({raw_idx}), uint({base}->n)))'
                if src.startswith('.read(', j):
                    rdepth, rj = 1, j + len('.read(')
                    while rdepth:
                        if rj >= len(src): raise ValueError(f'{nm}: unbalanced .read(')
                        rdepth += {'(': 1, ')': -1}.get(src[rj], 0); rj += 1
                    rargs = src[j + len('.read('):rj - 1]
                    out.append(src[pos:m.start()] + f'dm_pool_read2d({base}, {idx_expr}, {rargs})'); pos = rj
                else:
                    out.append(src[pos:m.start()] + f'(&{base}->rows->e[0])[{idx_expr}]'); pos = j
            else:
                index = f'min(uint({raw_idx}), {base}->n)'
                out.append(src[pos:m.start()] + f'(&{base}->e[0])[{f"dm_pool_mark({base}, {index})" if mk else index}]'); pos = j
        src = ''.join(out) + src[pos:]
        if rw:
            n_read = len(re.findall(r'dm_pool_read2d\([\w.]+\.%s,' % re.escape(nm), src))
            n_e = len(re.findall(r'\.%s->rows->e\[0\]\)\[' % re.escape(nm), src))
            left = len(re.findall(r'\b%s\b' % re.escape(nm), src)) - 3 * (n_read + n_e) - 1
        else:
            names = 3 if mk else 2   # each read names it twice, and once more in a mark; the member once (spvPool_<name> is one word)
            left = len(re.findall(r'\b%s\b' % re.escape(nm), src)) - names * len(re.findall(r'\.%s->e\[0\]\)\[' % re.escape(nm), src)) - 1
        if left: raise ValueError(f'{nm}: {left} uses of the pool array the rewrite does not cover')
    if marked: src = _dedup_pool_marks(src)
    # The mark stores to memory, so Metal would test this fragment shader against depth after running it: every covered pixel is shaded (no hidden surface removal) and the depth it tests differs by
    # an ulp from a prepass's, which fails an EQUAL pass along contours. The mark is the host's own, so it must not change when the test runs: early, unless the shader discards or writes depth, which
    # a test before it would get wrong (then it stays late, and only costs the shading). A texture atomic (MSL 3.1, `.atomic_fetch_add(` on an image: dmsh_atomic.py) is a store as an image
    # write is, which upstream NXNative 1a54371cf's rule counts too: the early test would skip it for every fragment that fails, where the game's own shader runs it
    own = src.replace(POOL_MARK, '')   # what the shader does itself: a store of its own keeps the test where the game's own shader has it
    if marked and not re.search(r'\bdiscard_fragment\b|\[\[\s*depth\(|\[\[\s*sample_mask\s*\]\]|\[\[\s*stencil\s*\]\]|\.write\(|\batomic_\w+_explicit\b|\.atomic_\w+\(|^\s*device\s', own, re.M):
        src = re.sub(r'^(?<!\]\] )fragment\s', '[[early_fragment_tests]] fragment ', src, flags=re.M)
    return src

# A pool fragment shader whose only device declaration is SPIRV-Cross's generic array accessor gets a second entry point with early fragment tests (upstream NXNative 1a54371cf,
# pool_early_variant): pool_arrays' own rule above leaves it late, since its `^\s*device\s` test also matches the accessor spvUnsafeArray defines for device arrays whether or not the
# shader has one (`device T& operator [] (size_t pos) device`), so such a shader was shaded behind every surface (no hidden surface removal, no early depth rejection) only for the
# host's own read mark. The accessor taken out, the rest must show no store, atomic, depth / stencil / coverage output, discard or non-const device reference. The host picks the entry
# where the draw's state allows it (nvn_mtl.m pso_desc, DM_NVN_POOL_EARLY: no alpha test, alpha to coverage, logic operation, pass merge or specialized fragment, and a depth or stencil
# target; read-only depth only for early_killer discarding shaders via pso_key.early_read_only), so main0 itself is unchanged
_ARRAY_DEVICE_ACCESSOR = re.compile(r'^ +device T& operator \[\] \(size_t pos\) device\n *\{\n *return elements\[pos\];\n *\}', re.M)
_POOL_EARLY_BLOCKS = re.compile(r'\bdiscard_fragment\b|\[\[\s*depth\(|\[\[\s*sample_mask\s*\]\]|\[\[\s*stencil\s*\]\]|\.write\(|\batomic_\w+_explicit\b|\.atomic_\w+\(|^\s*device\s', re.M)
_FRAGMENT_OWN_WRITES = re.compile(r'\[\[\s*depth\(|\[\[\s*sample_mask\s*\]\]|\[\[\s*stencil\s*\]\]|\.write\(|\batomic_\w+_explicit\b|\.atomic_\w+\(', re.M)


def fragment_stores(src):
    """True when a fragment shader writes memory of its own (an image, a buffer, an atomic) or exports depth, coverage or stencil: what must not happen for a fragment the depth
    test hides, so such a shader is tested before it runs whenever the game asks for that (dmsh_build.py early_killer). The host's texture read tracking is not counted"""
    own = _ARRAY_DEVICE_ACCESSOR.sub('', src.replace(POOL_MARK, ''))
    return bool(_FRAGMENT_OWN_WRITES.search(own) or re.search(r'\bdevice\b', re.sub(r'\bconst\s+device\b', '', own)))


def pool_early_variant(src):
    """Whether the pixel shader src (after pool_arrays) takes the early-test entry point main0_early: it marks the texture pool's reads, has no early tests of its own, and only the generic
    array accessor kept it late (see _ARRAY_DEVICE_ACCESSOR)"""
    if 'dm_pool_mark(' not in src.replace(POOL_MARK, '') or '[[early_fragment_tests]]' in src: return False
    own, removed = _ARRAY_DEVICE_ACCESSOR.subn('', src.replace(POOL_MARK, ''))
    if not removed or _POOL_EARLY_BLOCKS.search(own) or re.search(r'\bdevice\b', re.sub(r'\bconst\s+device\b', '', own)): return False
    return True

def reflect(key, stage, msl, res):
    """MSL argument buffer struct member → replay reflection: kind (same as nvn_refl.h) + NVN slot number + argument buffer member index"""
    body = re.search(r'struct spvDescriptorSetBuffer0\s*\{(.*?)\};', msl, re.S)
    binds = []
    # A member may carry attributes after its id: SPIRV-Cross marks the resources a fragment shader writes inside its interlock [[id(n), raster_order_group(0)]]
    # (Mario Party Superstars' light_primitive_point_cluster.bnsh, a storage buffer and two images); a member the pattern skipped left the host's argument buffer longer than the reflection
    members = list(re.finditer(r'^\s*(.+?)\s+(\w+)\s*\[\[id\((\d+)\)(?:\s*,\s*\w+\(\d+\))*\]\];', body.group(1) if body else '', re.M))
    if body and len(members) != body.group(1).count('[[id('): raise ValueError(f'{key}: an argument buffer member the reflection cannot read')
    for m in members:
        ty, nm, aid = m.group(1).strip(), m.group(2), int(m.group(3))
        e = {'msl_name': nm, 'msl_type': ty, 'arg_id': aid}
        pool = re.search(r'struct spvPool_%s\s*\{\s*uint n;\s*ulong seen;\s*array<(.+), \d+> e;' % re.escape(nm), msl) if ty == f'constant spvPool_{nm}*' else None
        rpool = re.search(r'struct spvPoolRows_%s\s*\{' % re.escape(nm), msl) if ty == f'constant spvPoolRows_{nm}*' else None
        if ty == 'sampler' and nm.endswith('Smplr' + abi.BORDER_TWIN):   # a sampler's twin (border_emu): the same sampler, its bit in the block in the order of the twins
            nm = nm[:-len(abi.BORDER_TWIN)]; e['border_bit'] = sum(1 for b in binds if 'border_bit' in b)
        if nm == abi.BORDER_MEMBER: e.update(kind=abi.KIND_BORDER)
        elif nm in dmsh_geometry.HELPERS: e.update(kind=abi.KIND_GEOMETRY, reg=dmsh_geometry.HELPERS[nm])
        elif rpool: e.update(kind=abi.KIND_TEX_POOL, elem='texture2d<float>', fetch1d=True)   # see pool_arrays (wrapped-1D rows + buffer pools)
        elif pool and not nm.endswith('_cb0_40000000'):   # a table of a uniform buffer's handles (pool_arrays): reg and off as an array of them, below
            ut, us = decode_ubo_tex(nm.removesuffix('Smplr'))   # pyright: ignore[reportGeneralTypeIssues]  (not None: pool_arrays made this pool only for a name it decodes)
            e.update(kind=abi.KIND_SAMP_HTAB if pool.group(1) == 'sampler' else abi.KIND_TEX_HTAB, elem=pool.group(1), reg=ut[0], off=ut[1], **({'soff': us[1], 'sreg': abi.SREG_C2} if us[0] == 'c2' else {}))
        elif pool: e.update(kind=abi.KIND_SAMP_POOL if pool.group(1) == 'sampler' else abi.KIND_TEX_POOL, elem=pool.group(1))   # see pool_arrays
        elif nm == 'support_buffer': e.update(kind=abi.KIND_SUPPORT)
        elif c := re.fullmatch(r'[a-z]+_c(\d+)', nm):
            n = int(c.group(1))
            if 3 <= n <= 16:   # fixed: the slot's bytes the shader reads at fixed offsets, which the host makes readable (zeros past a shorter binding); the translator's own count (Program.cs)
                e.update(kind=abi.KIND_CBUF, reg=n - 3, fixed=next((b['fixed'] for b in res['cbufs'] if b['slot'] == n), 0))
            elif n == abi.CBSIZE_BANK: e.update(kind=abi.KIND_CBSIZE)   # the uniform slots' bound sizes, which the translator's reads at computed offsets compare with
            elif n == abi.TBIAS_BANK: e.update(kind=abi.KIND_TBIAS, n=buffer_bias_entries(res))   # the buffer textures' element offsets, which the translator adds to their coordinates (buffer_image_bias)
            else: e.update(kind=abi.KIND_C1 if n == 1 else abi.KIND_DRVCB, bank=n)
        elif sb := re.fullmatch(r'[a-z]+_s(\d+)', nm):
            e.update(kind=abi.KIND_SBUF, index=int(sb.group(1)))
        elif u := decode_ubo_tex(nm[:-5] if nm.endswith('Smplr') else nm):   # bindless: the handle is in a uniform buffer (reg = uniform slot, off = byte offset)
            ut, us = u
            other = () if us[0] in ('id', 'c2') or us == ut else (ut, us)   # handle type 1: the word of the other half, which the host ORs in (the compiler puts texture and sampler words in either order)
            if nm.endswith('Smplr') and us[0] == 'c2': e.update(kind=abi.KIND_SAMP_UBO, reg=ut[0], off=ut[1], soff=us[1], sreg=abi.SREG_C2)
            elif nm.endswith('Smplr'): e.update(kind=abi.KIND_SAMP_ID, reg=us[1]) if us[0] == 'id' else e.update(kind=abi.KIND_SAMP_UBO, reg=us[0], off=us[1], **({'soff': ut[1], 'sreg': ut[0]} if other else {}))
            elif 'texture_buffer' in ty:
                e.update(kind=abi.KIND_TBUF_UBO, reg=ut[0], off=ut[1], **({'soff': us[1], 'sreg': us[0]} if other else {}))
                if not ty.startswith('array<') and (x := buffer_image_bias(nm, res)) is not None: e['tbx'] = x   # a buffer texture: its index in the offset table (the host binds one texture here)
            else: e.update(kind=abi.KIND_TEX_UBO, reg=ut[0], off=ut[1], **({'soff': us[1], 'sreg': us[0]} if other else {}))
        elif decode_ubo_img(nm):
            e.update(kind=abi.KIND_IMG_UBO, reg=decode_ubo_img(nm)[0], off=decode_ubo_img(nm)[1])   # pyright: ignore[reportOptionalSubscript]  (not None: tested above)
            if (x := buffer_image_bias(nm, res)) is not None: e['tbx'] = x   # as KIND_IMG below
            if has_word(msl, nm + '.atomic_'): e['atomic'] = True   # as KIND_IMG below
        elif c2_array(nm, ty) is not None:   # an array of the driver table's handles (c2_array): the replay fills element k from the slot whose c2 word is at off + 8k
            off, soff = c2_array(nm, ty)   # pyright: ignore[reportGeneralTypeIssues]  (not None: tested above)
            e.update(kind=abi.KIND_SAMP_C2A if nm.endswith('Smplr') else abi.KIND_TEX_C2A, off=off, **({'soff': soff} if soff is not None else {}))
            if not nm.endswith('Smplr') and 'texture_buffer' in ty and (x := buffer_image_bias(nm, res)) is not None: e['tbx'] = x   # an array of buffer textures: its first entry
        elif nm.endswith('Smplr'):   # handle type 0 = texture and sampler combined in one handle: the sampler index is taken from the high bits of that texture slot's handle
            t, s, handle_type = decode_tex(nm[:-5])  # pyright: ignore[reportGeneralTypeIssues]  (a sampler whose name does not decode stops the shader here)
            if handle_type == 3: e.update(kind=abi.KIND_SAMP_ID, reg=const_sampler(nm[:-5]))
            elif handle_type or (t is None and s is not None and s < abi.C2_SEP_SLOTS): e.update(kind=abi.KIND_SAMP, reg=s)
            else: e.update(kind=abi.KIND_SAMP_TEX, reg=t)
        else:
            d = decode_tex(nm)
            if not d: e.update(kind=abi.KIND_UNKNOWN)
            elif d[0] is None and d[1] is not None and d[1] < abi.C2_SEP_SLOTS and d[2] == 0 and ty.startswith(('texture', 'depth')):
                # Frostpunk's SMAA TEX/TEXS instructions read a whole handle from c2's sampler table.
                # Use that word's texture ID, including ID zero, through the driver-table binding path.
                e.update(kind=abi.KIND_TEX_C2A, off=SAMP_BASE + abi.C2_ROW * d[1])
            else: e.update(kind=abi.KIND_IMG if re.match(r'[a-z]+_i', nm) else (abi.KIND_TBUF if 'texture_buffer' in ty else abi.KIND_TEX), reg=d[0])
            # native texture atomics (dmsh_atomic.py): Metal allows them only on an R32Uint / R32Sint texture made with the shader-atomic usage, which the host checks for this slot
            if e.get('kind') == abi.KIND_IMG and has_word(msl, nm + '.atomic_'): e['atomic'] = True
            if e.get('kind') in (abi.KIND_IMG, abi.KIND_TBUF) and (x := buffer_image_bias(nm, res)) is not None: e['tbx'] = x   # a buffer image or texture: its index in the offset table
            # a 1D integer fetch the translator read as 2D rows of 16384 texels (Program.cs RecordTexelFetch1D): the host binds a texture buffer in this slot as such rows (nvn_mtl.m tbuf_as_2d)
            if e.get('kind') == abi.KIND_TEX and e.get('reg') in res.get('fetch1d', ()):
                e['fetch1d'] = True
                if has_word(msl, nm + '.get_width('): e['fetch1d_size'] = True   # also size-queried: a texture buffer of more than 16384 elements reports 16384 there
        binds.append(e)
    # Storage buffers: SPIR-V binding number → c0 offset → NVN storage buffer slot (c0 base SSBO[stage], C0_ROW bytes per slot)
    base = SSBO.get(stage)   # storage buffer base for the hull / domain stages has not been measured: a storage buffer there is reported with no slot
    sb_sorted = sorted(res['sbufs'], key=lambda b: b['binding'])
    for e in binds:
        if e['kind'] == abi.KIND_SBUF:
            b = sb_sorted[e['index']] if e['index'] < len(sb_sorted) else None
            off = b['cb_offset'] * 4 if b and b['cb_slot'] == 0 else None
            if b and b['cb_slot'] == abi.GMEM_MAP_CB_SLOT:   # not a game buffer: for addresses traced to no storage buffer, the host's pool table (offset 0) or the write log (DMSH_GMEM_LOG_CB_OFFSET)
                if b['cb_offset'] == abi.GMEM_LOG_CB_OFFSET: e.update(kind=abi.KIND_GMEM_LOG, rw=True); continue
                # rw: one of those accesses writes (the translator notes each one with its operation: Load, Store or an atomic)
                e.update(kind=abi.KIND_GMEM_MAP, rw=any(re.search(r'operation "(Store|Atomic\w*)" traced to no storage buffer', n) for n in res.get('notes', ())), pointers=gptr_sites(stage, res)); continue
            if stage == 'cs' and off is not None and abi.C0_CS_UBO <= off < abi.C0_CS_UBO + abi.C0_ROW * abi.C0_CS_UBO_SLOTS and (off - abi.C0_CS_UBO) % abi.C0_ROW == 0:
                e.update(kind=abi.KIND_UBO_PTR, reg=(off - abi.C0_CS_UBO) // abi.C0_ROW)   # compute-stage uniform slot r: address at c0[C0_CS_UBO + 0x10 r], read through global memory (checked against cs_lut_combine_c reading cb10[66])
            elif b and b['cb_slot'] == abi.PUSH_BANK:   # the address is one the game pushed (c[24]; PRAGMATA's compute buffer entries in push block 1): the host reads it from its push blocks
                e.update(kind=abi.KIND_SBUF_PUSH, off=b['cb_offset'] * 4)
            elif b and b['cb_slot'] >= 3:   # the address is in the game's own uniform buffer c[n] = uniform slot n - 3 (Monster Hunter Rise's compute shaders: c3 + 0x38); the replay reads it there
                e.update(kind=abi.KIND_SBUF_UBO, reg=b['cb_slot'] - 3, off=b['cb_offset'] * 4)
            else: e['reg'] = (off - base) // abi.C0_ROW if off is not None and base is not None and 0 <= off - base < abi.C0_ROW * abi.C0_SSBO_SLOTS and (off - base) % abi.C0_ROW == 0 else None
            e['rw'] = bool(b and b['flags'] & 1)   # BufferUsageFlags.Write; Program.cs serializes the translator enum unchanged (atomics count as writes too)
    return binds

_PM_CALL = re.compile(r'dm_pool_mark\(([^,()]+),\s*')
_PM_FUNC = re.compile(r'^(?:\[\[[^\]]*\]\]\s*)?(?:fragment|vertex|kernel|static\b[^\n]*)\s+[^\n;{}]+\)\s*\n\{\n', re.M)
_PM_VAL_TY = r'(?:bool|char|uchar|short|ushort|int|uint|half|float|(?:packed_)?(?:bool|char|uchar|short|ushort|int|uint|half|float)[234])'
_PM_VAL_DEF = re.compile(rf'^\s*(?:const\s+)?{_PM_VAL_TY}\s+([A-Za-z_]\w*)\s*=\s*([^;\n]+);', re.M)
_PM_DECL = re.compile(rf'(?:^|[;(])\s*(?:const\s+)?(?:{_PM_VAL_TY}|spvUnsafeArray<[^>]+>)\s+([A-Za-z_]\w*)\b', re.M)
_PM_WRITE = re.compile(r'(?<![\w.])(?<!->)([A-Za-z_]\w*)(?:\s*(?:\.[xyzwrgba]+|\[[^\]]*\])*\s*)(?:=(?!=)|[+\-*/&|^]=|\+\+|--)')
_PM_PRE_INC = re.compile(r'(?:\+\+|--)\s*([A-Za-z_]\w*)\b')
_PM_ADDR = re.compile(r'(?<!&)&(?!&)\s*([A-Za-z_]\w*)\b')
_PM_IDENT = re.compile(r'(?<![\w.])(?<!->)\b([A-Za-z_]\w*)\b(?!\s*(?:<[^<>()]+>\s*)?\()')
_PM_WIDE_RO = re.compile(
    r'\*\(\s*(?:constant|const\s+device)\s+[\w<>]+\s*\*\s*\)\s*'
    r'(?:\(\s*\(\s*(?:constant|const\s+device)\s+uchar\s*\*\s*\)\s*)?'
    r'&\s*\(\*spvDescriptorSet0\.(\w+)\)'
)
_PM_PURE_CALLS = {
    'bool', 'char', 'uchar', 'short', 'ushort', 'int', 'uint', 'half', 'float',
    'bool2', 'bool3', 'bool4', 'int2', 'int3', 'int4', 'uint2', 'uint3', 'uint4',
    'half2', 'half3', 'half4', 'float2', 'float3', 'float4',
    'packed_int2', 'packed_int3', 'packed_int4', 'packed_uint2', 'packed_uint3', 'packed_uint4',
    'packed_float2', 'packed_float3', 'packed_float4',
    'as_type', 'min', 'max', 'clamp', 'select', 'abs', 'extract_bits', 'insert_bits',
    'popcount', 'clz', 'ctz', 'reverse_bits',
}
_PM_KEYWORDS = _PM_PURE_CALLS | {
    'true', 'false', 'const', 'constant', 'device', 'thread', 'threadgroup',
    'spvDescriptorSet0', 'in', 'return', 'if', 'else', 'for', 'while', 'do', 'switch', 'case',
    'gl_FragCoord', 'gl_FrontFacing', 'gl_PointCoord', 'gl_SampleID', 'gl_SampleMaskIn',
    'gl_VertexID', 'gl_InstanceID', 'gl_PrimitiveID', 'gl_Layer', 'gl_ViewportIndex',
    'gl_GlobalInvocationID', 'gl_LocalInvocationID', 'gl_WorkGroupID', 'gl_LocalInvocationIndex',
    'gl_SubgroupInvocationID', 'gl_SubgroupSize',
}
_PM_VEC_CTOR = re.compile(r'\(\s*((?:bool|int|uint|half|float|packed_(?:int|uint|float))([234]))\s*\(([^()]+)\)\s*\)\.([xyzw])\b')
_PM_SWIZ = {'x': 0, 'y': 1, 'z': 2, 'w': 3}

def _pm_split_top(text):
    """Split a C++/MSL argument or parameter list at top-level commas."""
    out, depth, cur = [], 0, []
    for ch in text:
        if ch == ',' and depth == 0:
            out.append(''.join(cur).strip()); cur = []
        else:
            if ch in '([<': depth += 1
            elif ch in ')]>': depth = max(0, depth - 1)
            cur.append(ch)
    tail = ''.join(cur).strip()
    if tail: out.append(tail)
    return out

def _pm_mut_ref_map(src):
    """Map helper function names defined in src (plus MSL out-param builtins) to the set of 0-based parameter indices
    taking a non-const thread reference or pointer."""
    mut = {'modf': {1}, 'sincos': {1}, 'frexp': {1}, 'remquo': {2}, 'fract': {1}}
    for m in re.finditer(r'\)\s*\{', src):
        # Walk backwards from ')' to matching '('
        j, d = m.start() - 1, 1
        while j >= 0 and d:
            ch = src[j]
            if ch == ')': d += 1
            elif ch == '(': d -= 1
            j -= 1
        if d: continue
        open_p = j + 1
        # Function name immediately before '('
        nm = re.search(r'\b([A-Za-z_]\w*)\s*$', src[max(0, open_p - 80):open_p])
        if not nm: continue
        fname = nm.group(1)
        if fname in ('if', 'for', 'while', 'switch', 'catch', 'dm_pool_mark'): continue
        params = _pm_split_top(src[open_p + 1:m.start()])
        idxs = set()
        for idx, p in enumerate(params):
            if ('&' in p or '*' in p) and not re.search(r'\b(?:const|constant)\b', p):
                idxs.add(idx)
        if idxs:
            mut.setdefault(fname, set()).update(idxs)
    return mut

def _pm_norm_expr(expr):
    """Normalize whitespace, redundant grouping parens, and exact scalar-arg vector component extracts in canonical keys."""
    s = re.sub(r'\s+', ' ', expr).strip()
    s = re.sub(r'\s*([()\[\].,])\s*', r'\1', s)
    s = re.sub(r',', ', ', s)
    # Fold exact N-scalar-arg vector constructors like (float4(a, b, c, d)).x -> a
    for _ in range(4):
        def _fold_vec(m):
            n = int(m.group(2))
            args = _pm_split_top(m.group(3))
            k = _PM_SWIZ[m.group(4)]
            return f'({args[k]})' if len(args) == n and k < n else m.group(0)
        ns = _PM_VEC_CTOR.sub(_fold_vec, s)
        # Unwrap redundant parens around UBO/SSBO member accesses before .xyzw: ((*spvDescriptorSet0.x)._m0[k]).y -> (*spvDescriptorSet0.x)._m0[k].y
        ns = re.sub(r'\((\(\*spvDescriptorSet0\.\w+\)\._m0\[[^\[\]]+\])\)(\.[xyzw])', r'\1\2', ns)
        # Collapse 32-bit bit-cast chains with arbitrary balanced inner args: as_type<T1>((?as_type<T2>(expr))?) -> as_type<T1>(expr)
        for cm in list(re.finditer(r'\bas_type<(u?int|float)>\(', ns)):
            a0 = cm.end()
            # Balance outer as_type<T1>(...)
            j, d = a0, 1
            while j < len(ns) and d:
                d += (ns[j] == '(') - (ns[j] == ')'); j += 1
            if d: continue
            inner = ns[a0:j - 1].strip()
            while len(inner) >= 2 and inner[0] == '(' and inner[-1] == ')':
                dd, ok_p = 0, True
                for kk, ch in enumerate(inner):
                    dd += (ch == '(') - (ch == ')')
                    if dd == 0 and kk < len(inner) - 1: ok_p = False; break
                if ok_p: inner = inner[1:-1].strip()
                else: break
            m_in = re.match(r'^as_type<(?:u?int|float)>\((.*)\)$', inner)
            if m_in:
                # Verify outer paren of inner as_type matches its final ')'
                dd, ok_p = 1, True
                sub_s = inner[inner.index('(') + 1:]
                for kk, ch in enumerate(sub_s):
                    dd += (ch == '(') - (ch == ')')
                    if dd == 0 and kk < len(sub_s) - 1: ok_p = False; break
                if ok_p and dd == 0:
                    ns = ns[:cm.start()] + f'as_type<{cm.group(1)}>({m_in.group(1)})' + ns[j:]
                    break
        # Unwrap double parentheses ((x)) -> (x) when balanced
        out, i = [], 0
        while i < len(ns):
            if i + 1 < len(ns) and ns[i] == '(' and ns[i + 1] == '(':
                # Check if outer '(' matches the char right after inner ')'
                j, d = i + 1, 1
                while j < len(ns) and d:
                    j += 1
                    if j < len(ns):
                        if ns[j] == '(': d += 1
                        elif ns[j] == ')': d -= 1
                if j + 1 < len(ns) and d == 0 and ns[j + 1] == ')' and ',' not in ns[i + 2:j]:
                    out.append(ns[i + 1:j + 1]); i = j + 2; continue
            out.append(ns[i]); i += 1
        ns = ''.join(out)
        if ns == s: break
        s = ns
    # Strip a single outer pair of matching parentheses
    while len(s) >= 2 and s[0] == '(' and s[-1] == ')':
        d, ok = 0, True
        for k, ch in enumerate(s):
            if ch == '(': d += 1
            elif ch == ')': d -= 1
            if d == 0 and k < len(s) - 1: ok = False; break
        if ok: s = s[1:-1]
        else: break
    return s

_PM_LOOP_TOK = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|\b(?:for|while|do)\b|[{}]')

def _pm_loop_tree(body):
    """Build the tree of braced loops inside a function body (node 0 = function root).
    Each loop records hdr_pos (start of for/while/do), open_pos (index of '{'), close_pos (index past '}')."""
    loops = [{'id': 0, 'parent': -1, 'depth': 0, 'hdr_pos': 0, 'open_pos': -1, 'close_pos': len(body)}]
    braceless_spans = []
    n = len(body)
    brace_stack = [0]
    pending_hdr = None
    skip_until = 0
    for tm in _PM_LOOP_TOK.finditer(body):
        pos = tm.start()
        if pos < skip_until: continue
        tok = tm.group(0)
        if tok[0] == '/': continue   # comment
        if tok == '{':
            if pending_hdr is not None:
                parent_id = brace_stack[-1]
                lid = len(loops)
                loops.append({
                    'id': lid, 'parent': parent_id, 'depth': loops[parent_id]['depth'] + 1,
                    'hdr_pos': pending_hdr, 'open_pos': pos, 'close_pos': n,
                })
                brace_stack.append(lid)
                pending_hdr = None
            else:
                brace_stack.append(brace_stack[-1])
        elif tok == '}':
            if len(brace_stack) > 1:
                closing = brace_stack.pop()
                if closing != brace_stack[-1]:
                    loops[closing]['close_pos'] = pos + 1
            # Skip trailing `while (...);` of a do-while loop so it doesn't open a bogus loop
            j = pos + 1
            while j < n and body[j] in ' \t\r\n': j += 1
            if body[j:j + 5] == 'while' and (j + 5 == n or not (body[j + 5].isalnum() or body[j + 5] == '_')):
                k = body.find('(', j + 5)
                if k >= 0:
                    k += 1; dp = 1
                    while k < n and dp:
                        dp += (body[k] == '(') - (body[k] == ')'); k += 1
                    while k < n and body[k] in ' \t\r\n': k += 1
                    if k < n and body[k] == ';':
                        skip_until = k + 1
        else:
            # for / while / do
            j = tm.end()
            if tok in ('for', 'while'):
                while j < n and body[j] in ' \t\r\n': j += 1
                if j < n and body[j] == '(':
                    j += 1; dp = 1
                    while j < n and dp:
                        dp += (body[j] == '(') - (body[j] == ')'); j += 1
            k = j
            while k < n and body[k] in ' \t\r\n': k += 1
            if k < n and body[k] == '{':
                pending_hdr = pos
                skip_until = k
            elif k < n and body[k] != ';':
                semi = body.find(';', k)
                end_s = (semi + 1) if semi >= 0 else n
                braceless_spans.append((pos, end_s))
                skip_until = end_s
            else:
                skip_until = j

    # Pre-sort loops by hdr_pos for fast lookup via bisect (loop intervals are properly nested!)
    import bisect
    hdrs = [lp['hdr_pos'] for lp in loops]
    def loop_at(p):
        idx = bisect.bisect_right(hdrs, p) - 1
        while idx > 0:
            lp = loops[idx]
            if lp['hdr_pos'] <= p < lp['close_pos']:
                return lp['id']
            idx = lp['parent']
        return 0

    def in_braceless(p):
        return any(a <= p < b for a, b in braceless_spans)

    def is_ancestor(anc, node):
        cur = node
        while cur >= 0:
            if cur == anc: return True
            cur = loops[cur]['parent']
        return False

    return loops, loop_at, in_braceless, is_ancestor

def _dedup_pool_marks(src):
    """Deduplicate repeated and loop-invariant dm_pool_mark(pool, index) calls within each function using CFG-safe lazy
    register caching (`uint dm_pm_k = 0xffffffffu; ... ((dm_pm_k == 0xffffffffu) ? (dm_pm_k = dm_pool_mark(...)) : dm_pm_k)`).
    Canonicalizes single-assignment pure scalar/vector/float/packed temporaries reading immutable buffers, scopes mutable
    `thread&`/`thread*` tracking per function and per call argument, and places each cache slot at the shallowest dominating
    loop scope (function top for loop-invariant handles, or the enclosing braced loop body for per-iteration handles like
    multi-light shadow loops), while keeping each call site's own in-scope index expression (0 out-of-scope refs,
    0 spurious marks on untaken branches, 0 stale marks across loop iterations)."""
    ro_bufs = set(re.findall(r'^\s*(?:constant|const device)\s+\S+\s+(\w+)\s*\[\[id\(', src, re.M))
    pool_bufs = set(re.findall(r'^\s*constant\s+spvPool(?:Rows)?_(\w+)\*\s+\1\s*\[\[id\(', src, re.M))
    ro_all = ro_bufs | pool_bufs
    mut_ref = _pm_mut_ref_map(src)
    mut_ref_re = re.compile(r'\b(' + '|'.join(re.escape(k) for k in mut_ref) + r')\s*\(') if mut_ref else None
    out, pos = [], 0
    for fm in _PM_FUNC.finditer(src):
        if fm.start() < pos: continue
        # Find matching closing brace of this function body
        i, depth = fm.end(), 1
        while i < len(src) and depth:
            ch = src[i]
            if ch == '{': depth += 1
            elif ch == '}': depth -= 1
            i += 1
        if depth: continue
        body = src[fm.end():i - 1]
        if 'dm_pool_mark(' not in body: continue
        has_loop = bool(re.search(r'\b(for|while|do)\b', body))
        if has_loop:
            loops, loop_at, in_braceless, is_ancestor = _pm_loop_tree(body)
        else:
            loops = [{'id': 0, 'parent': -1, 'depth': 0, 'hdr_pos': 0, 'open_pos': -1, 'close_pos': len(body)}]
            loop_at = lambda _p: 0
            in_braceless = lambda _p: False
            is_ancestor = lambda a, b: a == b
        # Collect all dm_pool_mark(base, index) calls with balanced parentheses
        calls = []
        p = 0
        for cm in _PM_CALL.finditer(body):
            if cm.start() < p: continue
            j, d = cm.end(), 1
            while j < len(body) and d:
                d += (body[j] == '(') - (body[j] == ')'); j += 1
            if d: continue
            calls.append((cm.start(), j, cm.group(1).strip(), body[cm.end():j - 1].strip(), loop_at(cm.start()), in_braceless(cm.start())))
            p = j
        if not calls or (len(calls) < 2 and not any(c[4] != 0 or c[5] for c in calls)): continue
        # Track writes, declarations, address-taken, mutable-ref arguments, and declaration loop scopes
        writes = collections.Counter(m.group(1) for m in _PM_WRITE.finditer(body))
        for m in _PM_PRE_INC.finditer(body): writes[m.group(1)] += 1
        decls = collections.Counter()
        decl_loop = {}
        for m in _PM_DECL.finditer(body):
            v = m.group(1)
            decls[v] += 1
            decl_loop[v] = loop_at(m.start())
        addr = set(m.group(1) for m in _PM_ADDR.finditer(body))
        if has_loop:
            for m in _PM_DECL.finditer(body):
                if in_braceless(m.start()): addr.add(m.group(1))
            for m in _PM_WRITE.finditer(body):
                if in_braceless(m.start()): addr.add(m.group(1))
            for m in _PM_PRE_INC.finditer(body):
                if in_braceless(m.start()): addr.add(m.group(1))
        init_defs = set()
        # Parse this function's own parameter list
        hdr = fm.group(0)
        p_open = hdr.find('(')
        p_close = hdr.rfind(')')
        if 0 <= p_open < p_close:
            for par in _pm_split_top(hdr[p_open + 1:p_close]):
                pm_nm = re.search(r'\b([A-Za-z_]\w*)\s*(?:\[\[[^\]]*\]\]\s*)?$', par)
                if not pm_nm: continue
                pvar = pm_nm.group(1)
                writes[pvar] += 1
                decls[pvar] += 1
                decl_loop[pvar] = 0
                init_defs.add(pvar)
                if ('&' in par or '*' in par) and not re.search(r'\b(?:const|constant)\b', par):
                    addr.add(pvar)
        # Mark arguments passed to any mutable-ref helper parameter in this function
        if mut_ref_re is not None:
            for cm in mut_ref_re.finditer(body):
                fn = cm.group(1)
                k, dp = cm.end(), 1
                while k < len(body) and dp:
                    dp += (body[k] == '(') - (body[k] == ')'); k += 1
                if dp: continue
                args = _pm_split_top(body[cm.end():k - 1])
                for aidx in mut_ref[fn]:
                    if aidx < len(args):
                        for vm in _PM_IDENT.finditer(args[aidx]):
                            v = vm.group(1)
                            if v not in _PM_KEYWORDS:
                                addr.add(v)
                                writes[v] += 1
        # Collect raw definitions for all typed value declarations; validate purity on demand during canon()
        raw_defs = {}
        for dm in _PM_VAL_DEF.finditer(body):
            v, rhs = dm.group(1), dm.group(2).strip()
            init_defs.add(v)
            if v not in addr and writes[v] == 1 and decls[v] == 1:
                raw_defs[v] = rhs
        # Helper: is a variable v a known immutable single-assignment value at decl_loop[v]? (fail-closed if unknown)
        def is_ssa_atom(v, _decl_loop=decl_loop, _addr=addr, _writes=writes, _decls=decls, _init_defs=init_defs):
            if v not in _decl_loop: return False
            if v in _addr or _writes[v] > 1 or _decls[v] > 1: return False
            if _writes[v] == 1 and _decls[v] == 1 and v not in _init_defs: return False
            return True
        def is_pure_rhs(rhs):
            if re.search(r'(?<![=!<>])=(?!=)|\+\+|--', rhs): return False
            if not all(cm.group(1) in _PM_PURE_CALLS for cm in re.finditer(r'\b([A-Za-z_]\w*)\s*(?:<[^>]+>)?\s*\(', rhs)): return False
            if any(bm.group(1) not in ro_all for bm in re.finditer(r'\bspvDescriptorSet0\.(\w+)\b', rhs)): return False
            chk = _PM_WIDE_RO.sub(lambda mm: '' if mm.group(1) in ro_all else mm.group(0), rhs)
            chk = re.sub(r'\(\*spvDescriptorSet0\.\w+\)|spvDescriptorSet0\.\w+->n\b', '', chk)
            if '->' in chk or re.search(r'\*[A-Za-z_(]', chk) or re.search(r'(?<![\w)\]\s])&(?!&)|(?:^|[(,=?:])\s*&(?!&)', chk): return False
            return True
        # Canonicalize v on demand: expand through pure single-assignment defs as long as expansion stays valid
        # (no uncacheable multi-write/addr/unknown vars and does not move to a deeper loop); otherwise stop cleanly at v!
        memo = {}
        def canon(v, d=0, seen=(), _memo=memo, _raw_defs=raw_defs, _decl_loop=decl_loop, _loops=loops, _is_ssa=is_ssa_atom, _is_pure=is_pure_rhs):
            if v in _memo: return _memo[v]
            if d >= 20 or v not in _raw_defs or v in seen: return v
            rhs = _raw_defs[v]
            if not _is_pure(rhs):
                _memo[v] = v; return v
            res = '(' + _PM_IDENT.sub(lambda mm: canon(mm.group(1), d + 1, seen + (v,)), rhs) + ')'
            if len(res) > 2048:
                _memo[v] = v; return v
            rids = {mm.group(1) for mm in _PM_IDENT.finditer(res)} - _PM_KEYWORDS
            v_lp = _decl_loop.get(v, 0)
            if any(not _is_ssa(rv) or _loops[_decl_loop[rv]]['depth'] > _loops[v_lp]['depth'] for rv in rids):
                _memo[v] = v; return v
            _memo[v] = res
            return res
        def canon_idx(idx, _canon=canon):
            expanded = _PM_IDENT.sub(lambda mm: _canon(mm.group(1)), idx)
            return _pm_norm_expr(expanded)
        # Compute canonical key and target dominating loop for each call
        call_info = []
        for s, e, base, idx, cloop, cbraceless in calls:
            cidx = canon_idx(idx)
            tloop = None
            if is_pure_rhs(cidx):
                cids = {m.group(1) for m in _PM_IDENT.finditer(cidx)} - _PM_KEYWORDS
                if all(is_ssa_atom(v) for v in cids):
                    req = 0
                    ok = True
                    for v in cids:
                        vlp = decl_loop[v]
                        if not is_ancestor(vlp, cloop):
                            ok = False; break
                        if loops[vlp]['depth'] > loops[req]['depth']:
                            req = vlp
                    # Ensure target loop's body actually encloses this call site (not in a loop header)
                    if ok and (req == 0 or loops[req]['open_pos'] < s < loops[req]['close_pos']):
                        tloop = req
            call_info.append((s, e, base, idx, cidx, cloop, cbraceless, tloop))
        counts = {}
        hoists_inner = {}
        for _, _, base, _, cidx, cloop, cbraceless, tloop in call_info:
            if tloop is None: continue
            k = (tloop, base, cidx)
            counts[k] = counts.get(k, 0) + 1
            if cloop != tloop or cbraceless:
                hoists_inner[k] = True
        cache_keys = {}
        loop_decls = collections.defaultdict(list)
        for key, cnt in counts.items():
            if cnt < 2 and not hoists_inner.get(key): continue
            vname = f'dm_pm_{len(cache_keys)}'
            cache_keys[key] = vname
            loop_decls[key[0]].append(vname)
        if not cache_keys: continue
        # Build sorted edits in body: (pos, end_pos, replacement)
        edits = []
        for lid, vnames in loop_decls.items():
            if lid == 0:
                ins_pos = 0
                txt = ''.join(f'    uint {v} = 0xffffffffu;\n' for v in vnames)
            else:
                op = loops[lid]['open_pos']
                ins_pos = op + 1
                if ins_pos < len(body) and body[ins_pos] == '\n':
                    ins_pos += 1
                    ind_m = re.match(r'[ \t]*', body[ins_pos:])
                    ind = ind_m.group(0) if ind_m else '    '
                    txt = ''.join(f'{ind}uint {v} = 0xffffffffu;\n' for v in vnames)
                else:
                    txt = ' ' + ' '.join(f'uint {v} = 0xffffffffu;' for v in vnames) + ' '
            edits.append((ins_pos, ins_pos, txt))
        for s, e, base, idx, cidx, _, _, tloop in call_info:
            if tloop is None: continue
            v = cache_keys.get((tloop, base, cidx))
            if v is None: continue
            edits.append((s, e, f'(({v} == 0xffffffffu) ? ({v} = dm_pool_mark({base}, {idx})) : {v})'))
        edits.sort(key=lambda x: (x[0], x[1]))
        nb, bp = [], 0
        for s, e, rep in edits:
            nb.append(body[bp:s])
            nb.append(rep)
            bp = e
        nb.append(body[bp:])
        out.append(src[pos:fm.end()])
        out.append(''.join(nb))
        pos = i - 1
    out.append(src[pos:])
    return ''.join(out)

_GPTR_SITE = re.compile(r'translator: gptr site (\d+): c(\d+)\[(\d+|ubo)\] \+(\d+|dyn)$')

def gptr_sites(stage, res):
    """Fixed pointer words in NVN storage slots (and UBO pointer banks/words), discovered by the translator's GlobalToStorage (upstream f15d65850): metadata for the existing raw pool table
    (nvn_mtl.m gmem_discover), not GPU site entries. UBO sources encode reg = 0x80 | (cb_slot - 3), off = byte (or 0xffff for dynamic bank scan). A translator without the discovery notes none: []"""
    sites = {}
    base = SSBO.get(stage)
    for note in res.get('notes', ()):
        m = _GPTR_SITE.match(note)
        if not m: continue
        k, cb_slot_s, cb_word_s, byte_s = m.groups()
        k, cb_slot = int(k), int(cb_slot_s)
        if cb_word_s == 'ubo':
            reg = (0x80 | (cb_slot - 3)) if 3 <= cb_slot < 19 else -1
            byte = 0xffff if byte_s == 'dyn' else int(byte_s)
        else:
            off = int(cb_word_s) * 4
            if cb_slot == 0 and base is not None and 0 <= off - base < abi.C0_ROW * abi.C0_SSBO_SLOTS and (off - base) % abi.C0_ROW == 0:
                reg = (off - base) // abi.C0_ROW
                byte = int(byte_s)
            elif cb_slot == 0 and stage == 'cs' and 0 <= off - abi.C0_CS_UBO < abi.C0_ROW * abi.C0_CS_UBO_SLOTS and (off - abi.C0_CS_UBO) % abi.C0_ROW == 0:
                reg = 0x80 | ((off - abi.C0_CS_UBO) // abi.C0_ROW)
                byte = 0xffff if byte_s == 'dyn' else int(byte_s)
            else:
                reg = -1
                byte = 0 if byte_s == 'dyn' else int(byte_s)
        sites[k] = [reg, byte]
    if sorted(sites) != list(range(len(sites))) or len(sites) > abi.GPTR_MAX: raise ValueError(f'gptr sites {sorted(sites)} are not 0..n-1 within {abi.GPTR_MAX}')
    return [sites[k] for k in range(len(sites)) if sites[k][0] >= 0]

DRV_FILL = {0: [(b, b + abi.C0_ROW * abi.C0_SSBO_SLOTS) for k, b in sorted(SSBO.items(), key=lambda kv: kv[1]) if k not in ('ts', 'ms')],   # c0: storage buffer address tables (vertex / compute / geometry / pixel; a task or mesh stage's: unfillable())
            2: [(TEX_BASE, SEPTEX_BASE), (IMG_BASE, IMG_BASE + abi.C2_ROW * IMG_SLOTS), (SEPTEX_BASE, SAMP_BASE), (SAMP_BASE, SAMP_BASE + abi.C2_ROW * abi.C2_SEP_SLOTS)]}   # c2: the handle tables above, all filled by the replay layer

INDEX_BUILTINS = {'gl_SampleID': (0, abi.C0_SAMPLE_BYTES - 1)}   # a computed index's inputs known to be bounded: the sample index, below the sample count (at most the table's bytes)
INDEX_DEF = re.compile(r'^\s*(?:int|uint)\s+(_\d+)\s*=\s*([^;\n]+);', re.M)
INDEX_SET = re.compile(r'^\s*(_\d+)\s*=', re.M)

def index_range(src, expr):
    """The range [lo, hi] of a computed vector index in the MSL, or None: an integer expression of literals and bounded builtins (INDEX_BUILTINS), through SPIRV-Cross's
    single-assignment int / uint temporaries and bit-casts, with + - * & | ^ << >> on non-negative values. Anything else (a float operation, a uniform read, a temporary
    assigned twice) gives None. PRAGMATA's 156 pixel shaders read the sample position table byte by byte at c0 0x620 + gl_SampleID (a689530d00090ebf: row 98)"""
    defs, sets = {}, set(INDEX_SET.findall(src))   # a temporary assigned again after its declaration (a loop's phi) has no single value
    for name, e in INDEX_DEF.findall(src): defs.setdefault(name, []).append(e)
    float_defs = dict(re.findall(r'^\s*float\s+(_\d+)\s*=\s*as_type<float>\(([\w.]+)\);', src, re.M))   # a bit-cast of a builtin into a float temporary keeps its bits
    import ast as _ast   # here, so the reflection tests can lift this function alone (test_dmsh_reflect.py builder_unfillable)
    def ev(n, depth):
        if depth > 64: return None
        if isinstance(n, _ast.Constant) and isinstance(n.value, int): return (n.value, n.value)
        if isinstance(n, _ast.Name):
            if n.id in INDEX_BUILTINS: return INDEX_BUILTINS[n.id]
            if n.id in float_defs and float_defs[n.id] in INDEX_BUILTINS and n.id not in sets: return INDEX_BUILTINS[float_defs[n.id]]
            if len(defs.get(n.id, ())) != 1 or n.id in sets: return None
            return parse(defs[n.id][0], depth + 1)
        if isinstance(n, _ast.Call) and isinstance(n.func, _ast.Name) and n.func.id == '_c' and len(n.args) == 1 and not n.keywords: return ev(n.args[0], depth + 1)
        if not isinstance(n, _ast.BinOp): return None
        a, b = ev(n.left, depth + 1), ev(n.right, depth + 1)
        if a is None or b is None: return None
        op = type(n.op)
        if op is _ast.Add: r = (a[0] + b[0], a[1] + b[1])
        elif op is _ast.Sub: r = (a[0] - b[1], a[1] - b[0])
        elif op is _ast.Mult: r = (a[0] * b[0], a[1] * b[1])
        elif op is _ast.RShift and b[0] == b[1] and b[0] < 32: r = (a[0] >> b[0], a[1] >> b[0])
        elif op is _ast.LShift and b[0] == b[1] and b[0] < 32: r = (a[0] << b[0], a[1] << b[0])
        elif op is _ast.BitAnd: r = (0, min(a[1], b[1]))
        elif op in (_ast.BitOr, _ast.BitXor): r = (0, (1 << max(a[1], b[1]).bit_length()) - 1)
        else: return None
        return r if 0 <= r[0] <= r[1] < 1 << 31 else None
    def parse(e, depth):
        e = re.sub(r'\b(?:as_type<\s*u?int\s*>|u?int)\s*\(', '_c(', e)   # integer casts and bit-casts keep a non-negative value's bits
        e = re.sub(r'\b(\d+)u\b', r'\1', e)
        try: tree = _ast.parse(e, mode='eval')
        except SyntaxError: return None
        return ev(tree.body, depth)
    return parse(expr, 0)

def drv_reads(src):
    """Reads of driver segments c0 / c2 in the MSL: constant index → byte range; a computed index whose range is known (index_range) → the rows it can read;
    any other non-constant index is recorded as dynamic"""
    out = {}
    for bank in (0, 2):
        offs, dyn = set(), False
        for m in re.finditer(r'fp_c%d\)\._m0\[([^\]]+)\]' % bank, src):
            idx = m.group(1).rstrip('u')
            if idx.isdigit(): offs.add(int(idx) * 16); continue
            r = index_range(src, m.group(1))
            if r and r[1] - r[0] < 16: offs.update(range(r[0] * 16, r[1] * 16 + 16, 16))
            else: dyn = True
        if offs or dyn: out[str(bank)] = {'vec4_offsets': sorted(offs), 'dynamic': dyn}
    return out

SAMPLE_ROWS = [(abi.C0_SAMPLE_TABLE, abi.C0_SAMPLE_TABLE + abi.C0_SAMPLE_BYTES), (abi.C0_SAMPLE_INFO, abi.C0_SAMPLE_INFO + abi.C0_ROW)]   # c0: the pixel stage's sample position rows

def unfillable(dr, stage):
    bad = []
    for bank, d in dr.items():
        fill = DRV_FILL[int(bank)] + (SAMPLE_ROWS if bank == '0' and stage == 'ps' else []) + ([(SSBO[stage], SSBO[stage] + abi.C0_ROW * abi.C0_SSBO_SLOTS)] if bank == '0' and stage in ('ts', 'ms') else [])
        if bank == '0' and stage == 'cs': fill = fill + [(abi.C0_CS_UBO, abi.C0_CS_UBO + abi.C0_ROW * abi.C0_CS_UBO_SLOTS)]   # compute's uniform address table, which the host fills
        # a computed index into c2 reads one of its handle tables, which the replay layer fills whole (nvn_mtl.m DRV2: EA SPORTS FC 27's lights read the separate texture words
        # at 0x168 + 8i to test each light's handle); c0 is filled only in its tables and words above, so a computed index there may read what the replay does not write.
        # The one computed c0 index known is GLSLC's sample position lookup in a pixel shader: a byte of the table at 0x620, at an index made of the sample index (PIXLD.MYINDEX)
        # and the pixel's place in the location grid masked by the words of the 0x630 row, at most 15 (Metroid Prime Remastered: 30 of its 438 shaders that read the sample index)
        if d['dynamic'] and bank == '0' and not (stage == 'ps' and abi.C0_SAMPLE_INFO in d['vec4_offsets']): bad.append(f'c{bank} dynamic index')
        for o in d['vec4_offsets']:
            # a read is a 16-byte row: overlapping any table is enough (Engage reads the c2+0x160 row for texture slot 0 at 0x168 in it)
            if not any(o < b and a < o + 16 for a, b in fill): bad.append(f'c{bank}+{o:#x}')
    return bad
