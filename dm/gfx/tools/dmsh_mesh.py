"""Passthrough geometry as one Metal mesh shader (<vertex key>_bm<geometry key>).

A lean passthrough kernel (dmsh_geometry.lean) only decides, per input primitive, whether
the rasterizer gets it. A mesh threadgroup takes PRIMS triangles of a list draw: each thread
runs the vertex shader's pulling entry (dmsh_pull) for one index position and writes the
vertex out, keeps the words the kernel reads in threadgroup memory, and the first PRIMS
threads run the kernel body on them and cull their triangle when viewport 0's mask bit is
clear. No capture pass, no compute pass, no index compaction, no render pass break.

The kernel's own storage writes (and the subgroup operations that order them) run as in the
compute kernel: one triangle per thread, PRIMS consecutive triangles per SIMD group. When the
vertices of PRIMS triangles exceed the mesh output limit (MESH_BYTES), a threadgroup takes 16,
8, ... (prims_for) and its SIMD group runs with the rest of its lanes inactive, which subgroup
operations of the guest's own (ballots, scans over active lanes) already allow.

Each entry has a run twin (dm_mesh_run, dm_mesh_run_z, ..._p16) that draws several such draws in
one dispatch: buffer 12 holds a table of dm_mesh_rec, one a draw, each with the draw's arguments,
the end of its threadgroups (a running total) and the addresses bound at the vertex table's slots
for it. A threadgroup finds its draw by halving, takes its resources through those addresses and
runs the same body with the draw's own threadgroup and primitive numbers. A mesh draw on an M1
costs about 2.7 us however few triangles it has; Donkey Kong Bananza's depth prepass draws 420-550
of them a frame (nvn_geometry.inc, geo_mesh_run).
"""
import re
import dmsh_geometry, dmsh_pull

PRIMS = 32   # triangles a threadgroup takes, fewer when their vertices exceed the mesh output limit (prims_for); the entry names any other count (dm_mesh_p16)
MESH_BYTES = 32768   # Metal's limit on a mesh threadgroup's output: vertices and primitives
TG_BYTES = 16384   # threadgroup memory budget for amplifying GS input vertex cache dm_rec
AMP_MAX_VERTICES = 64   # max output vertices per input primitive eligible for single-pass amplifying mesh
DRAW_SLOT, GS_SLOT = 12, 13   # argument-table slots the vertex stage leaves free in a pulling pipeline (a run entry takes its table at DRAW_SLOT)
RUN_SLOTS = 31   # vertex table slots a run record holds (= nvn_geometry.inc geo_mesh_rec)
_SCALAR = {'float': 4, 'int': 4, 'uint': 4, 'half': 2, 'short': 2, 'ushort': 2}
_IN_TOPO = {0: 1, 1: 2, 3: 3}   # point, line, triangle list input topologies
_OUT_TOPO = {1: ('point', 1), 6: ('line', 2), 7: ('triangle', 3),
             'points': ('point', 1), 'line_strip': ('line', 2), 'triangle_strip': ('triangle', 3)}


def out_bytes(src):
    """The bytes of one vertex the mesh writes: the members of main0_out, packed as Metal counts
    the mesh output (Donkey Kong Bananza: 24 float4 and the position, 388 bytes, with the point size)."""
    m = re.search(r'struct main0_out\s*\{(.*?)\};', src, re.S)
    if not m: raise ValueError('mesh: no main0_out')
    n = 0
    for ln in m[1].split(';'):
        a = re.fullmatch(r'\s*(\w+?)([234]?) \w+(?: \[(\d+)\])?(?: \[\[[^\]]*\]\])?(?: \[(\d+)\])?\s*', ln)
        if not ln.strip(): continue
        if not a or a[1] not in _SCALAR: raise ValueError('mesh: vertex output member ' + ln.strip())
        n += _SCALAR[a[1]] * int(a[2] or 1) * int(a[3] or a[4] or 1)
    return n


def prims_for(vbytes):
    """The most triangles (32, 16, ... 1) whose vertices and primitives fit one mesh threadgroup."""
    for p in (32, 16, 8, 4, 2, 1):
        if 3 * p * vbytes + 4 * p <= MESH_BYTES: return p
    raise ValueError(f'mesh: one triangle of {vbytes}-byte vertices exceeds the mesh output limit')


def amp_prims_for(vbytes, max_v, out_verts, in_v, in_words):
    """The most input primitives (32, 16, ... 1) for a bounded-amplification mesh threadgroup
    fitting Metal's 256-vertex, 512-primitive, 32 KiB mesh-output, and 16 KiB TG budgets."""
    max_p_per = max_v if out_verts == 1 else max(max_v - (out_verts - 1), 1)
    for p in (32, 16, 8, 4, 2, 1):
        if (p * max_v <= 256 and p * max_p_per <= 512 and
                p * max_v * vbytes + p * max_p_per * (4 * out_verts) <= MESH_BYTES and
                in_v * p * max(in_words, 1) * 4 <= TG_BYTES):
            return p
    raise ValueError(f'mesh amp: {max_v} output vertices of {vbytes} bytes exceed mesh limits')
_BUILTIN_V = {'vertex_id': 'dm_vid', 'instance_id': 'dm_iid', 'base_instance': 'dm_bi', 'base_vertex': 'dm_bv'}
_BUILTIN_G = {'thread_position_in_grid': 'uint3(dm_p0 + dm_t, 0u, 0u)', 'thread_index_in_simdgroup': 'dm_sg'}


def _params(s):
    """Split a parameter list at top-level commas."""
    out, depth, cur = [], 0, ''
    for ch in s:
        depth += ch in '<([' ; depth -= ch in '>)]'
        if ch == ',' and not depth: out.append(cur.strip()); cur = ''
        else: cur += ch
    return out + ([cur.strip()] if cur.strip() else [])


def _strip_head(src):
    keep = [l for l in src.split('\n') if not re.match(r'\s*#include\b|\s*using namespace metal;|\s*#pragma clang fp\b', l)]
    return '\n'.join(keep)


def _entry(src, kind, name):
    m = re.search(r'\n%s (\w+) %s\(([^\n]*)\)\n\{\n' % (kind, name), src)
    if not m: raise ValueError(f'mesh: no {kind} {name}')
    return m


def compose(vs_src, gs_src, reads):
    """vs_src: the vertex shader's library source (<key>_b.metal); gs_src: the lean kernel
    (<geometry key>_bl3.metal) and the capture words it reads, in its record order."""
    if not reads: raise ValueError('mesh: the kernel reads nothing')
    pulled, info = dmsh_pull.variant(vs_src)   # keeps main0 / main0_z only
    if pulled is None or not isinstance(info, dict): raise ValueError(f'mesh: no pulling entry: {info}')
    words = dmsh_geometry.output_words(pulled)
    raw_z = 2 in reads and 2 in words
    if raw_z and not info.get('entry_z'): raise ValueError('mesh: clip z requires main0_z')
    pulled = pulled.replace(' [[point_size]];', ';')   # a triangle mesh has no point size
    P = prims_for(out_bytes(pulled))
    # The vertex entries as functions; their resource parameters become the mesh entry's
    entries, res = {}, None
    for name in [info['entry']] + ([info['entry_z']] if info.get('entry_z') else []):
        m = _entry(pulled, 'vertex', name)
        args, fparams, rparams = [], [], []
        for p in _params(m[2]):
            a = re.fullmatch(r'(.+?) (\w+) \[\[(\w+)(?:\((\d+)\))?\]\]', p)
            if not a: raise ValueError('mesh: vertex parameter ' + p)
            fparams.append(f'{a[1]} {a[2]}')
            if a[3] in _BUILTIN_V: args.append(_BUILTIN_V[a[3]])
            elif a[3] == 'buffer' and int(a[4]) not in (DRAW_SLOT, GS_SLOT): args.append(a[2]); rparams.append(p)
            else: raise ValueError('mesh: vertex parameter ' + p)
        if res is not None and res != rparams: raise ValueError('mesh: entries differ in resources')
        res = rparams
        pulled = pulled[:m.start()] + f'\nstatic inline main0_out dm_vs_{name}(' + ', '.join(fparams) + ')\n{\n' + pulled[m.end():]
        entries[name] = args
    # The kernel as a function: capture reads from threadgroup memory, the topology map as the identity
    # (triangle t's vertices are 3t..3t+2), the mask store into dm_mask, index stores dropped
    k = _entry(gs_src, 'kernel', 'main0')
    gargs = []
    for p in _params(k[2]):
        a = re.fullmatch(r'(.+?) (\w+) \[\[(\w+)(?:\((\d+)\))?\]\]', p)
        if a and a[3] in _BUILTIN_G: gargs.append(_BUILTIN_G[a[3]])
        elif a and a[0] == 'constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]]': gargs.append('dm_gset')
        else: raise ValueError('mesh: kernel parameter ' + p)
    fparams = [re.sub(r' \[\[.*\]\]$', '', p) for p in _params(k[2])]
    body = gs_src[k.end():]
    if re.search(r'\bthreadgroup\b|\bthreadgroup_barrier\b', body): raise ValueError('mesh: kernel uses threadgroup memory')
    # GeometryToCompute uses GlobalId.x both for the guest PrimitiveId and for
    # addressing its capture. Keep that ID draw-wide; only the capture address
    # is relative to this mesh group's records. Replacing GlobalId with the
    # local lane silently repeats guest IDs every PRIMS primitives.
    for prefix, wrap in (('(*spvDescriptorSet0.vertex_output)._m0[', lambda e: f'dm_rec[uint({e}) - dm_capture_base]'),
                         ('spvDescriptorSet0.trb_data[', lambda e: f'uint({e})')):
        while prefix in body:
            s = body.index(prefix); at = e = s + len(prefix); depth = 1
            while depth and e < len(body):
                depth += (body[e] == '[') - (body[e] == ']'); e += 1
            if depth: raise ValueError('mesh: kernel output not understood')
            body = body[:s] + wrap(body[at:e - 1]) + body[e:]
    body, n = re.subn(r'\(\*spvDescriptorSet0\.geometry_vb_output\)\._m0\[\w+\] = (\w+(?:\[\d+\])?);', r'dm_mask = as_type<uint>(\1);', body)
    if not n: raise ValueError('mesh: no mask store')
    body = re.sub(r'\n\s*\(\*spvDescriptorSet0\.geometry_ib_output\)\._m0\[[^;\n]+\] = [^;\n]+;', '', body)
    if re.search(r'vertex_output|geometry_vb_output|geometry_ib_output|trb_data\[', body): raise ValueError('mesh: kernel output not understood')
    gfn = gs_src[:k.start()] + '\nstatic inline void dm_gs(' + ', '.join(fparams + ['threadgroup float* dm_rec', 'uint dm_capture_base', 'thread uint& dm_mask']) + ')\n{\n' + body
    # The words the kernel reads, from the vertex's outputs (missing ones as the capture leaves them: 0, w and point size 1)
    def word(w):
        if w in words: return 'dm_o.' + words[w][4:]
        return '0x3f800000u' if w in (3, 4) or (w >= 19 and w % 4 == 3) else '0u'
    n = len(reads)
    stores = ' '.join(f'dm_rec[dm_t * {n}u + {i}u] = as_type<float>({word(w)});' for i, w in enumerate(reads))
    out = ['#include <metal_stdlib>', '#include <simd/simd.h>', '#include <metal_atomic>', 'using namespace metal;',
           '#pragma clang fp contract(off)',
           'namespace dm_v {', _strip_head(pulled), '}', 'namespace dm_g {', _strip_head(gfn), '}', 'using namespace dm_v;',
           'struct dm_mesh_draw { device const uchar* ib; uint itype; uint first; uint count; int base_vertex; uint base_instance; };',
           'struct dm_mesh_prim { bool culled [[primitive_culled]]; };',
           f'struct dm_mesh_rec {{ constant uchar* slot[{RUN_SLOTS}]; dm_mesh_draw d; uint group_end; uint n; }};']
    if res is None: raise ValueError('mesh: no vertex entries')
    # The run twin takes each resource of the vertex entries from the draw's record (constant references only: a run entry is left out otherwise)
    run_res = [m for m in (re.fullmatch(r'constant (.+?)& (\w+) \[\[buffer\((\d+)\)\]\]', p) for p in res) if m and int(m[3]) < RUN_SLOTS]
    run_ok = len(run_res) == len(res)
    head = f'metal::mesh<main0_out, dm_mesh_prim, {3 * P}, {P}, metal::topology::triangle> dm_m'
    # When the kernel reads clip z (word 2), the GL entry (main0) runs main0_z first so the kernel sees the raw
    # guest gl_Position.z (as main0_gs captures it) before the GL [-w, w] -> [0, w] depth remap reaches set_vertex.
    z_fix = f'\n        dm_o.{words[2][4:]} = fma(dm_o.{words[2][4:]}, 0.5, dm_o.{words[3][4:]} * 0.5);' if raw_z else ''
    for name, args in entries.items():
        sfx = f'{name[5:]}{"" if P == PRIMS else f"_p{P}"}'
        call_name = info['entry_z'] if raw_z and name == info['entry'] else name
        call_args = entries[call_name]
        fix = z_fix if raw_z and name == info['entry'] else ''
        body = f'''
    threadgroup float dm_rec[{3 * P * n}];
    uint dm_p0 = dm_tg * {P}u, dm_np = min({P}u, dm_d.count / 3u - dm_p0);
    if (dm_t < dm_np * 3u) {{
        uint dm_i = dm_d.first + dm_p0 * 3u + dm_t;
        uint dm_ix = dm_d.itype == 0u ? dm_i : dm_d.itype == 1u ? uint(dm_d.ib[dm_i]) : dm_d.itype == 2u ? uint(((device const ushort*)dm_d.ib)[dm_i]) : ((device const uint*)dm_d.ib)[dm_i];
        uint dm_vid = dm_ix + uint(dm_d.base_vertex), dm_bv = uint(dm_d.base_vertex), dm_bi = dm_d.base_instance, dm_iid = dm_bi;
        main0_out dm_o = dm_vs_{call_name}({', '.join(call_args)});
        {stores}{fix}
        dm_m.set_vertex(dm_t, dm_o);
    }}
    if (dm_t == 0u) dm_m.set_primitive_count(dm_np);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (dm_t < dm_np) {{
        uint dm_mask = 0u;
        dm_g::dm_gs({', '.join(gargs)}, dm_rec, dm_p0 * {3 * n}u, dm_mask);
        dm_m.set_index(dm_t * 3u, dm_t * 3u); dm_m.set_index(dm_t * 3u + 1u, dm_t * 3u + 1u); dm_m.set_index(dm_t * 3u + 2u, dm_t * 3u + 2u);
        dm_m.set_primitive(dm_t, dm_mesh_prim{{(dm_mask & 1u) == 0u}});
    }}
}}'''
        out.append(f'''[[mesh]] void dm_mesh{sfx}({head}, {', '.join(res)},
    constant dm_mesh_draw& dm_d [[buffer({DRAW_SLOT})]], constant dm_g::spvDescriptorSetBuffer0& dm_gset [[buffer({GS_SLOT})]],
    uint dm_t [[thread_index_in_threadgroup]], uint dm_tg [[threadgroup_position_in_grid]], uint dm_sg [[thread_index_in_simdgroup]])
{{{body}''')
        if not run_ok: continue
        takes = ''.join(f'\n    constant {m[1]}& {m[2]} = *(constant {m[1]}*)dm_r.slot[{m[3]}];' for m in run_res)
        out.append(f'''[[mesh]] void dm_mesh_run{sfx}({head}, constant dm_mesh_rec* dm_run [[buffer({DRAW_SLOT})]],
    uint dm_t [[thread_index_in_threadgroup]], uint dm_tgr [[threadgroup_position_in_grid]], uint dm_sg [[thread_index_in_simdgroup]])
{{
    uint dm_lo = 0u, dm_hi = dm_run[0].n - 1u;   // the draw this threadgroup belongs to: the first whose group_end is past it
    while (dm_lo < dm_hi) {{ uint dm_mid = (dm_lo + dm_hi) / 2u; if (dm_run[dm_mid].group_end <= dm_tgr) dm_lo = dm_mid + 1u; else dm_hi = dm_mid; }}
    constant dm_mesh_rec& dm_r = dm_run[dm_lo];
    uint dm_tg = dm_tgr - (dm_lo ? dm_run[dm_lo - 1u].group_end : 0u);
    constant dm_mesh_draw& dm_d = dm_r.d;
    constant dm_g::spvDescriptorSetBuffer0& dm_gset = *(constant dm_g::spvDescriptorSetBuffer0*)dm_r.slot[{GS_SLOT}];{takes}{body}''')
    return '\n'.join(out) + '\n'


def _balanced_spans(text, prefix):
    """Return list of (start, end, inner_expr) for every `prefix<expr>]` span in text."""
    spans, pos = [], 0
    while (s := text.find(prefix, pos)) >= 0:
        at = e = s + len(prefix)
        depth = 1
        while depth and e < len(text):
            depth += (text[e] == '[') - (text[e] == ']')
            e += 1
        if depth:
            raise ValueError('mesh amp: unbalanced bracket in ' + prefix)
        spans.append((s, e, text[at:e - 1]))
        pos = e
    return spans


def _strip_struct_attrs(src, struct_name='main0_out'):
    """Remove Metal [[...]] attributes from members of `struct_name` (used on internal VS->GS struct)."""
    m = re.search(r'(struct\s+%s\s*\{)(.*?)(\};)' % re.escape(struct_name), src, re.S)
    if not m: return src
    inner = re.sub(r'\s*\[\[[^\]]*\]\]', '', m.group(2))
    return src[:m.start()] + m.group(1) + inner + m.group(3) + src[m.end():]


def _drop_vertex_entries(src, keep):
    """Remove top-level `vertex ...` definitions whose names are not in `keep`."""
    out, lines, i = [], src.split('\n'), 0
    while i < len(lines):
        m = re.match(r'vertex \S+ (\w+)\(', lines[i])
        if m and m.group(1) not in keep:
            j = i
            while j < len(lines) and lines[j] != '}': j += 1
            i = j + 1; continue
        out.append(lines[i]); i += 1
    return '\n'.join(out)


def _find_entry_end(src, body_start):
    """Return index right after the matching `}` of a function whose `{` ends at body_start."""
    depth, pos = 1, body_start
    while depth and pos < len(src):
        depth += (src[pos] == '{') - (src[pos] == '}')
        pos += 1
    if depth:
        raise ValueError('mesh amp: unterminated function body')
    return pos


def _parse_gv_reader(gv_src, stride, out_topo):
    """Parse `_bgv.metal`, validate eligibility, extract the output word offsets it reads, and return
    (gv_entries, gv_reads, vbytes, cleaned_gv_src).
    gv_entries is an ordered list of entry names (['main0'] or ['main0', 'main0_z'])."""
    if 'render_target_array_index' in gv_src:
        raise ValueError('mesh amp: layered GS reader output not supported')
    src = gv_src.replace(' [[point_size]];', ';') if out_topo != 'point' else gv_src
    vbytes = out_bytes(src)
    src = _drop_vertex_entries(src, ('main0', 'main0_z'))
    gv_entries = []
    for nm in ('main0', 'main0_z'):
        if re.search(r'\nvertex main0_out %s\(' % nm, src):
            gv_entries.append(nm)
    if 'main0' not in gv_entries:
        raise ValueError('mesh amp: reader has no vertex main0')
    reads_set = set()
    parsed = {}
    for nm in gv_entries:
        em = _entry(src, 'vertex', nm)
        end = _find_entry_end(src, em.end())
        vid_name = None
        for p in _params(em[2]):
            a = re.fullmatch(r'(.+?) (\w+) \[\[(\w+)(?:\((\d+)\))?\]\]', p)
            if not a: raise ValueError('mesh amp: reader parameter ' + p)
            if a[3] == 'vertex_id': vid_name = a[2]
            elif a[3] == 'buffer' and a[4] == '0' and 'spvDescriptorSetBuffer0' in a[1]: pass
            else: raise ValueError('mesh amp: reader parameter ' + p)
        if not vid_name:
            raise ValueError('mesh amp: reader has no vertex_id parameter')
        body = src[em.end():end - 1]
        # Locate base variable `int _B = ... * stride;` (or `int _B = ...;` when stride == 1)
        bm = re.search(r'^\s*int\s+(\w+)\s*=\s*[^\n;]*\b%s\b[^\n;]*;\s*$' % re.escape(vid_name), body, re.M)
        base_var = bm.group(1) if bm else None
        spans = _balanced_spans(body, '(*spvDescriptorSet0.vb_input)._m0[')
        if not spans:
            raise ValueError('mesh amp: reader has no vb_input reads')
        entry_spans = []
        for s, e, expr in spans:
            ex = expr.strip()
            if base_var and ex == base_var:
                off = 0
            elif base_var and (mo := re.fullmatch(r'%s\s*\+\s*(\d+)u?' % re.escape(base_var), ex)):
                off = int(mo.group(1))
            elif stride == 1 and re.fullmatch(r'(?:int\()?%s\)?' % re.escape(vid_name), ex):
                off = 0
            else:
                raise ValueError(f'mesh amp: reader vb_input index not understood: {ex}')
            if not (0 <= off < stride):
                raise ValueError(f'mesh amp: reader offset {off} out of stride {stride}')
            reads_set.add(off)
            entry_spans.append((s, e, off))
        parsed[nm] = (em, end, bm, base_var, vid_name, body, entry_spans)
    gv_reads = sorted(reads_set)
    return gv_entries, gv_reads, vbytes, src, parsed


def _build_gv_namespace(gv_src, gv_entries, parsed, out_slot):
    """Rewrite `_bgv` entries into `static inline main0_out dm_gv_<name>(const thread float* dm_vb)`."""
    src = gv_src
    # Rewrite entries in reverse source order so offsets stay valid
    order = sorted(gv_entries, key=lambda nm: parsed[nm][0].start(), reverse=True)
    for nm in order:
        em, end, bm, base_var, vid_name, body, entry_spans = parsed[nm]
        new_body = body
        for s, e, off in reversed(entry_spans):
            new_body = new_body[:s] + f'dm_vb[{out_slot[off]}u]' + new_body[e:]
        if bm:
            new_body = re.sub(r'^\s*int\s+%s\s*=\s*[^\n;]*;\s*\n?' % re.escape(base_var), '', new_body, count=1, flags=re.M)
        if re.search(r'\bspvDescriptorSet0\b|\bvb_input\b|\b%s\b' % re.escape(vid_name), new_body):
            raise ValueError(f'mesh amp: reader {nm} retained descriptor or vertex_id reference')
        src = src[:em.start()] + f'\nstatic inline main0_out dm_gv_{nm}(const thread float* dm_vb)\n{{\n' + new_body + '}' + src[end:]
    return _strip_head(src)


def _rewrite_amp_vertex_reads(body):
    """Collect all 144-word capture offsets read from `vertex_output._m0[...]` and rewrite them to
    compact `dm_rec[(uint(v_expr) - dm_vbase) * N + slot]`."""
    spans = _balanced_spans(body, '(*spvDescriptorSet0.vertex_output)._m0[')
    if not spans:
        if 'vertex_output' in body:
            raise ValueError('mesh amp: unknown vertex_output reference')
        return body, []
    defs = {}
    for dm in re.finditer(r'^\s*(?:const\s+)?(?:int|uint)\s+(\w+)\s*=\s*([^;\n]+);', body, re.M):
        defs.setdefault(dm.group(1), dm.group(2).strip())

    def base_of_144(var):
        rhs = defs.get(var, '')
        m = re.fullmatch(r'(.+?)\s*\*\s*%d' % dmsh_geometry.WORDS, rhs)
        return m.group(1).strip() if m and dmsh_geometry._atom(m.group(1).strip()) else None

    re_plus = re.compile(r'\((.+?)\s*\*\s*%d\)\s*\+\s*(\d+)u?' % dmsh_geometry.WORDS)
    re_zero = re.compile(r'(.+?)\s*\*\s*%d' % dmsh_geometry.WORDS)
    parsed = []
    for s, e, expr in spans:
        ex = expr.strip()
        if re.fullmatch(r'\w+', ex):
            rhs = defs.get(ex, '')
            m_off = re.fullmatch(r'(\w+)\s*\+\s*(\d+)u?', rhs)
            if m_off and base_of_144(m_off.group(1)):
                v_expr, word_k = base_of_144(m_off.group(1)), int(m_off.group(2))
            elif base_of_144(ex):
                v_expr, word_k = base_of_144(ex), 0
            else:
                raise ValueError('mesh amp: computed vertex_output read ' + ex)
        elif (mb := re.fullmatch(r'(\w+)\s*\+\s*(\d+)u?', ex)) and base_of_144(mb.group(1)):
            v_expr, word_k = base_of_144(mb.group(1)), int(mb.group(2))
        elif (mp := re_plus.fullmatch(ex)) and dmsh_geometry._atom(mp.group(1)):
            v_expr, word_k = mp.group(1).strip(), int(mp.group(2))
        elif (mz := re_zero.fullmatch(ex)) and dmsh_geometry._atom(mz.group(1)):
            v_expr, word_k = mz.group(1).strip(), 0
        else:
            raise ValueError('mesh amp: computed vertex_output read ' + ex)
        if not (0 <= word_k < dmsh_geometry.WORDS):
            raise ValueError(f'mesh amp: vertex_output word {word_k} out of range')
        parsed.append((s, e, v_expr, word_k))

    reads = sorted({k for _, _, _, k in parsed})
    slot = {k: idx for idx, k in enumerate(reads)}
    n_in = len(reads)
    out = body
    for s, e, v_expr, word_k in reversed(parsed):
        out = out[:s] + f'dm_rec[(uint({v_expr}) - dm_vbase) * {n_in}u + {slot[word_k]}u]' + out[e:]
    if 'vertex_output' in out:
        raise ValueError('mesh amp: remaining vertex_output reference')
    return out, reads


def _try_compact_vb_stores(body, stride, out_slot, n_out):
    """Rewrite `(*spvDescriptorSet0.geometry_vb_output)._m0[idx] = val;` into compact
    `dm_gout[(uint(v) - dm_vout_vbase) * n_out + slot] = val;` (dropping unread words).
    Returns rewritten body on success, or None to fall back to full-stride indexing."""
    defs = {}
    for dm in re.finditer(r'^\s*(?:const\s+)?(?:int|uint)\s+(\w+)\s*=\s*([^;\n]+);', body, re.M):
        defs.setdefault(dm.group(1), dm.group(2).strip())
    shift = (stride.bit_length() - 1) if (stride > 0 and (stride & (stride - 1)) == 0) else None

    def base_of_stride(var):
        rhs = defs.get(var, '')
        m = re.fullmatch(r'(\w+)\s*\*\s*%d' % stride, rhs)
        if m: return m.group(1)
        if shift is not None and shift > 0:
            ms = re.fullmatch(r'(\w+)\s*<<\s*%d' % shift, rhs)
            if ms: return ms.group(1)
        if stride == 1 and re.fullmatch(r'\w+', var):
            return var
        return None

    store_re = re.compile(r'^([ \t]*)\(\*spvDescriptorSet0\.geometry_vb_output\)\._m0\[([^\]]+)\]\s*=\s*([^;\n]+);$', re.M)
    spans = _balanced_spans(body, '(*spvDescriptorSet0.geometry_vb_output)._m0[')
    matches = list(store_re.finditer(body))
    if len(matches) != len(spans):
        return None
    out, pos = [], 0
    for m in matches:
        indent, idx_e, rhs = m.group(1), m.group(2).strip(), m.group(3)
        v_var, word_k = None, None
        if re.fullmatch(r'\w+', idx_e):
            if base_of_stride(idx_e):
                v_var, word_k = base_of_stride(idx_e), 0
            else:
                drhs = defs.get(idx_e, '')
                mo = re.fullmatch(r'(\w+)\s*\+\s*(\d+)u?', drhs)
                if mo and base_of_stride(mo.group(1)):
                    v_var, word_k = base_of_stride(mo.group(1)), int(mo.group(2))
        elif (mo := re.fullmatch(r'(\w+)\s*\+\s*(\d+)u?', idx_e)) and base_of_stride(mo.group(1)):
            v_var, word_k = base_of_stride(mo.group(1)), int(mo.group(2))
        if v_var is None or word_k is None or not (0 <= word_k < stride):
            return None
        out.append(body[pos:m.start()])
        if word_k in out_slot:
            out.append(f'{indent}dm_gout[(uint({v_var}) - dm_vout_vbase) * {n_out}u + {out_slot[word_k]}u] = {rhs};')
        pos = m.end()
    out.append(body[pos:])
    res = ''.join(out)
    if 'geometry_vb_output' in res:
        return None
    return res


def compose_amplifying(vs_src, gs_src, gv_src, geo_meta):
    """Compose a bounded-amplification single-invocation geometry shader into a single-pass Metal
    `[[mesh]]` shader (<vk>_<gk>_ma<t>).

    vs_src: pulling-capable vertex shader source (<vk>_b.metal).
    gs_src: translated geometry compute kernel (<gk>_bg<t>.metal).
    gv_src: translated geometry vertex reader (<gk>_bgv.metal).
    geo_meta: geometry reflection dict with vertices (1..64), invocations (1), output (1/6/7 or
              'points'/'line_strip'/'triangle_strip'), stride, index_stride, input_topology (0/1/3)."""
    if not isinstance(geo_meta, dict):
        raise ValueError('mesh amp: missing geo_meta')
    if geo_meta.get('invocations') != 1:
        raise ValueError(f'mesh amp: invocations {geo_meta.get("invocations")} != 1')
    if geo_meta.get('tf'):
        raise ValueError('mesh amp: transform feedback not supported')
    in_topo = geo_meta.get('input_topology')
    if in_topo not in _IN_TOPO:
        raise ValueError(f'mesh amp: unsupported input topology {in_topo}')
    in_v = _IN_TOPO[in_topo]
    out_spec = _OUT_TOPO.get(geo_meta.get('output'))
    if not out_spec:
        raise ValueError(f'mesh amp: unsupported output topology {geo_meta.get("output")}')
    out_topo, out_verts = out_spec
    max_v = int(geo_meta.get('vertices', 0))
    if not (1 <= max_v <= AMP_MAX_VERTICES):
        raise ValueError(f'mesh amp: max_vertices {max_v} outside 1..{AMP_MAX_VERTICES}')
    stride = int(geo_meta.get('stride', 0))
    if stride < 1:
        raise ValueError(f'mesh amp: invalid stride {stride}')
    index_stride = int(geo_meta.get('index_stride', max_v * 2))
    if not (1 <= index_stride <= 128):
        raise ValueError(f'mesh amp: invalid index_stride {index_stride}')

    # 1. Pulling vertex shader (unmodified depth entry, matching VS capture main0_gs)
    pulled, info = dmsh_pull.variant(vs_src)
    if pulled is None or not isinstance(info, dict):
        raise ValueError(f'mesh amp: no pulling entry: {info}')
    vs_words = dmsh_geometry.output_words(pulled)
    vs_entry = info.get('entry_z') or info['entry']
    pulled = _drop_vertex_entries(pulled, (vs_entry,))
    pulled = _strip_struct_attrs(pulled, 'main0_out')
    vm = _entry(pulled, 'vertex', vs_entry)
    vs_args, vs_fparams, res = [], [], []
    for p in _params(vm[2]):
        a = re.fullmatch(r'(.+?) (\w+) \[\[(\w+)(?:\((\d+)\))?\]\]', p)
        if not a: raise ValueError('mesh amp: vertex parameter ' + p)
        vs_fparams.append(f'{a[1]} {a[2]}')
        if a[3] in _BUILTIN_V: vs_args.append(_BUILTIN_V[a[3]])
        elif a[3] == 'buffer' and int(a[4]) not in (DRAW_SLOT, GS_SLOT): vs_args.append(a[2]); res.append(p)
        else: raise ValueError('mesh amp: vertex parameter ' + p)
    pulled = pulled[:vm.start()] + '\nstatic inline main0_out dm_vs(' + ', '.join(vs_fparams) + ')\n{\n' + pulled[vm.end():]

    # 2. Reader (_bgv) analysis
    gv_entries, gv_reads, vbytes, gv_clean, gv_parsed = _parse_gv_reader(gv_src, stride, out_topo)

    # 3. Geometry kernel (_bg<t>) analysis & rewrite
    k = _entry(gs_src, 'kernel', 'main0')
    gargs = []
    for p in _params(k[2]):
        a = re.fullmatch(r'(.+?) (\w+) \[\[(\w+)(?:\((\d+)\))?\]\]', p)
        if a and a[3] in _BUILTIN_G: gargs.append(_BUILTIN_G[a[3]])
        elif a and a[0] == 'constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]]': gargs.append('dm_gset')
        else: raise ValueError('mesh amp: kernel parameter ' + p)
    gfparams = [re.sub(r' \[\[.*\]\]$', '', p) for p in _params(k[2])]
    gbody = gs_src[k.end():]
    if re.search(r'\bthreadgroup\b|\bthreadgroup_barrier\b', gbody):
        raise ValueError('mesh amp: kernel uses threadgroup memory')
    ghead = gs_src[:k.start()]
    # Ensure no helper function before main0 references capture/output/trb buffers outside struct spvDescriptorSetBuffer0
    ghead_no_ds = re.sub(r'struct spvDescriptorSetBuffer0\s*\{.*?\};', '', ghead, flags=re.S)
    if re.search(r'\b(vertex_output|geometry_vb_output|geometry_ib_output)\b|trb_data\[', ghead_no_ds):
        raise ValueError('mesh amp: helper function accesses geometry ABI buffers')
    # Rewrite trb_data[...] -> identity index
    for s, e, expr in reversed(_balanced_spans(gbody, 'spvDescriptorSet0.trb_data[')):
        gbody = gbody[:s] + f'uint({expr})' + gbody[e:]
    # Rewrite vertex_output[...] -> compact dm_rec[...]
    gbody, in_reads = _rewrite_amp_vertex_reads(gbody)
    n_in = len(in_reads)
    # Rewrite geometry_vb_output[...] -> compact dm_gout[...] (or full-stride fallback if dynamic)
    out_slot = {w: idx for idx, w in enumerate(gv_reads)}
    n_out = len(gv_reads)
    compact_vb = _try_compact_vb_stores(gbody, stride, out_slot, n_out)
    if compact_vb is not None:
        gbody = compact_vb
        use_full_vb = False
    else:
        out_slot = {w: w for w in range(stride)}
        n_out = stride
        use_full_vb = True
        for s, e, expr in reversed(_balanced_spans(gbody, '(*spvDescriptorSet0.geometry_vb_output)._m0[')):
            gbody = gbody[:s] + f'dm_gout[uint({expr}) - dm_vout_base]' + gbody[e:]
    # Rewrite geometry_ib_output[...] -> thread-local dm_ib[...]
    for s, e, expr in reversed(_balanced_spans(gbody, '(*spvDescriptorSet0.geometry_ib_output)._m0[')):
        gbody = gbody[:s] + f'dm_ib[uint({expr}) - dm_iout_base]' + gbody[e:]
    if re.search(r'vertex_output|geometry_vb_output|geometry_ib_output|trb_data\[', gbody):
        raise ValueError('mesh amp: kernel buffer access not understood')
    extra_gparams = (['threadgroup float* dm_rec', 'uint dm_vbase'] if n_in else []) + [
        'thread float* dm_gout', 'uint dm_vout_base' if use_full_vb else 'uint dm_vout_vbase',
        'thread uint* dm_ib', 'uint dm_iout_base']
    gfn = ghead + '\nstatic inline void dm_gs(' + ', '.join(gfparams + extra_gparams) + ')\n{\n' + gbody
    gv_ns = _build_gv_namespace(gv_clean, gv_entries, gv_parsed, out_slot)

    # 4. Threadgroup primitive count P and mesh limits
    P = amp_prims_for(vbytes, max_v, out_verts, in_v, n_in)
    max_p_per = max_v if out_verts == 1 else max(max_v - (out_verts - 1), 1)
    max_v_tg, max_p_tg = P * max_v, P * max_p_per

    def vs_word(w):
        if w in vs_words: return 'dm_o.' + vs_words[w][4:]
        return '0x3f800000u' if w in (3, 4) or (w >= 19 and w % 4 == 3) else '0u'

    stores = ' '.join(f'dm_rec[dm_t * {n_in}u + {i}u] = as_type<float>({vs_word(w)});' for i, w in enumerate(in_reads))
    pull_block = (f'''    threadgroup float dm_rec[{in_v * P * n_in}];
    if (dm_t < dm_np * {in_v}u) {{
        uint dm_i = dm_d.first + dm_p0 * {in_v}u + dm_t;
        uint dm_ix = dm_d.itype == 0u ? dm_i : dm_d.itype == 1u ? uint(dm_d.ib[dm_i]) : dm_d.itype == 2u ? uint(((device const ushort*)dm_d.ib)[dm_i]) : ((device const uint*)dm_d.ib)[dm_i];
        uint dm_vid = dm_ix + uint(dm_d.base_vertex), dm_bv = uint(dm_d.base_vertex), dm_bi = dm_d.base_instance, dm_iid = dm_bi;
        dm_v::main0_out dm_o = dm_v::dm_vs({', '.join(vs_args)});
        {stores}
    }}
    threadgroup_barrier(mem_flags::mem_threadgroup);
''' if n_in else '')

    if out_verts == 1:
        count_step = '                dm_my_prims++;'
        emit_step = '                if (dm_out_p < %du) { dm_m.set_index(dm_out_p, dm_mv); dm_out_p++; }' % max_p_tg
    elif out_verts == 2:
        count_step = '                if (dm_n >= 1u) dm_my_prims++;'
        emit_step = '                if (dm_n >= 1u && dm_out_p < %du) { dm_m.set_index(dm_out_p * 2u, dm_b); dm_m.set_index(dm_out_p * 2u + 1u, dm_mv); dm_out_p++; }' % max_p_tg
    else:
        count_step = '                if (dm_n >= 2u) dm_my_prims++;'
        emit_step = ('                if (dm_n >= 2u && dm_out_p < %du) { '
                     'dm_m.set_index(dm_out_p * 3u, (dm_n & 1u) ? dm_b : dm_a); '
                     'dm_m.set_index(dm_out_p * 3u + 1u, (dm_n & 1u) ? dm_a : dm_b); '
                     'dm_m.set_index(dm_out_p * 3u + 2u, dm_mv); dm_out_p++; }' % max_p_tg)

    gs_call_args = gargs + (['dm_rec', f'dm_p0 * {in_v}u'] if n_in else []) + [
        'dm_gout', f'dm_vout_vbase * {stride}u' if use_full_vb else 'dm_vout_vbase',
        'dm_ib', f'dm_g * {index_stride}u']

    out = ['#include <metal_stdlib>', '#include <simd/simd.h>', '#include <metal_atomic>', 'using namespace metal;',
           '#pragma clang fp contract(off)',
           'namespace dm_v {', _strip_head(pulled), '}',
           'namespace dm_g {', _strip_head(gfn), '}',
           'namespace dm_gv {', gv_ns, '}',
           'using namespace dm_v;',
           'struct dm_mesh_draw { device const uchar* ib; uint itype; uint first; uint count; int base_vertex; uint base_instance; };']
    head = f'metal::mesh<dm_gv::main0_out, void, {max_v_tg}, {max_p_tg}, metal::topology::{out_topo}> dm_m'
    res_sig = (', ' + ', '.join(res)) if res else ''
    p_sfx = '' if P == PRIMS else f'_p{P}'
    for gv_name in gv_entries:
        sfx = f'{gv_name[5:]}{p_sfx}'
        out.append(f'''[[mesh]] void dm_mesh{sfx}({head}{res_sig},
    constant dm_mesh_draw& dm_d [[buffer({DRAW_SLOT})]], constant dm_g::spvDescriptorSetBuffer0& dm_gset [[buffer({GS_SLOT})]],
    uint dm_t [[thread_index_in_threadgroup]], uint dm_tg [[threadgroup_position_in_grid]], uint dm_sg [[thread_index_in_simdgroup]])
{{
    uint dm_p0 = dm_tg * {P}u, dm_np = min({P}u, dm_d.count / {in_v}u - dm_p0);
{pull_block}    if (dm_t < 32u) {{
        thread float dm_gout[{max_v * n_out}] = {{}};
        thread uint dm_ib[{index_stride}];
        uint dm_my_prims = 0u, dm_nv = 0u;
        uint dm_g = dm_p0 + dm_t;
        uint dm_vout_vbase = dm_g * {max_v}u;
        if (dm_t < dm_np) {{
            for (uint dm_k = 0u; dm_k < {index_stride}u; dm_k++) dm_ib[dm_k] = 0xffffffffu;
            dm_g::dm_gs({', '.join(gs_call_args)});
            uint dm_n = 0u;
            for (uint dm_k = 0u; dm_k < {index_stride}u; dm_k++) {{
                uint dm_v = dm_ib[dm_k];
                if (dm_v == 0xffffffffu) {{ dm_n = 0u; continue; }}
                uint dm_lv = dm_v - dm_vout_vbase;
                if (dm_lv < {max_v}u) dm_nv = max(dm_nv, dm_lv + 1u);
{count_step}
                dm_n++;
            }}
        }}
        uint dm_base_p = simd_prefix_exclusive_sum(dm_my_prims);
        uint dm_tot_p = min(simd_sum(dm_my_prims), {max_p_tg}u);
        if (dm_t == 0u) dm_m.set_primitive_count(dm_tot_p);
        if (dm_my_prims > 0u) {{
            uint dm_voff = dm_t * {max_v}u;
            for (uint dm_v = 0u; dm_v < dm_nv; dm_v++) {{
                dm_m.set_vertex(dm_voff + dm_v, dm_gv::dm_gv_{gv_name}(dm_gout + dm_v * {n_out}u));
            }}
            uint dm_a = 0u, dm_b = 0u, dm_n = 0u, dm_out_p = dm_base_p;
            for (uint dm_k = 0u; dm_k < {index_stride}u; dm_k++) {{
                uint dm_v = dm_ib[dm_k];
                if (dm_v == 0xffffffffu) {{ dm_n = 0u; continue; }}
                uint dm_mv = dm_voff + min(dm_v - dm_vout_vbase, {max_v - 1}u);
{emit_step}
                dm_a = dm_b; dm_b = dm_mv; dm_n++;
            }}
        }}
    }}
}}''')
    return '\n'.join(out) + '\n'


if __name__ == '__main__':
    import json, sys
    vs, gs, out = sys.argv[1:4]
    reads = json.load(open(gs[:-len('.metal')] + '.json'))['geometry']['capture_reads']
    open(out, 'w').write(compose(open(vs).read(), open(gs).read(), reads))
