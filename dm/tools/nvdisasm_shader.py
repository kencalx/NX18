#!/usr/bin/env python3
"""One shader of a built game through NVIDIA's disassembler, for glitch hunts: what the console's GPU runs, beside the MSL the chain made of it (docs/reference/shaders.md,
"Reading a shader with nvdisasm").

The shader comes from the game's split shader packages (<build>/shader/pkg/*.bin, shader_split.py's records), found by its key (the 16 hex digits of the build's file names
and log lines, or a unique prefix of them) or by package file and index (ps_effect.bin:12). Only its instructions are taken: a Switch 2 (NVN2) graphics, task or mesh stage
without its 0x80-byte SPH, compute whole; a Switch 1 (NVN) graphics stage without its 0x30-byte header and 0x50-byte SPH, compute from +0x100 behind its 0x30-byte header
(or from 0 without one), so that the code starts at a Maxwell control word. They are copied into the Linux VM that runs nvdisasm (Lima, default name nvtools), disassembled
with -b SM86 (Switch 2 Ampere) or -b SM53 (Switch 1 Maxwell, Tegra X1, which CUDA 13 dropped: an older nvdisasm), and the file in the VM is removed again. nvdisasm stops at
an illegal word; the data a package keeps after a shader's last instruction is one, so the code is cut there and disassembled again, and the cut is reported.

Nothing is written into the build folder; the code goes through a temporary file only. nvdisasm is NVIDIA's (the CUDA toolkit, under its licence), installed in the VM by
the developer: it is not part of NX 18.

Usage: nvdisasm_shader.py <build dir or package dir> <key | file.bin:index> [--vm NAME] [--raw OUT] [--list] [-- nvdisasm arguments]
  --list         the package's shaders (file, index, key, stage, architecture, instruction bytes) instead; with a key or file, only the matching ones
  --raw OUT      also write the instructions given to nvdisasm to OUT (outside the repository: they are the game's code)
  after --        passed to nvdisasm, e.g. -- --print-raw, -- -hex, -- -bbcfg (a dot graph), -- --print-instruction-encoding
Environment: NVDISASM_VM (the VM, default nvtools), NVDISASM_SM86 / NVDISASM_SM53 (the disassemblers' paths in the VM)"""
import argparse, os, re, mmap, struct, subprocess, sys, tempfile
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'gfx', 'tools'))
import dmsh_ampere   # noqa: E402  (what the shader build reads of an NVN2 control section)

MARKER, CTL_MAGIC = b'BTCDBTCD', bytes.fromhex('34127698')
NVDISASM = {'SM86': os.environ.get('NVDISASM_SM86', '/usr/local/cuda-13.5/bin/nvdisasm'),
            'SM53': os.environ.get('NVDISASM_SM53', '/tmp/nv12/usr/local/cuda-12.9/bin/nvdisasm')}
MAXWELL_COMPUTE_MAGIC = bytes.fromhex('79563412')   # an NVN compute code area with a 0x30-byte header; its instructions start at +0x100 (dmsh_build.job_for)


def package_dir(path):
    """<build>/shader/pkg, <build>/shader or the package folder itself"""
    for p in (os.path.join(path, 'shader', 'pkg'), os.path.join(path, 'pkg'), path):
        if os.path.isdir(p) and any(n.endswith('.bin') for n in os.listdir(p)): return p
    sys.exit(f'[RED] no shader packages (*.bin) in {path}, {path}/pkg or {path}/shader/pkg')


def records(path):
    """(index, key, record bytes) of each record in a package file (shader_split.py: a marker, the key at +0x08, the record up to the next marker)"""
    fd = os.open(path, os.O_RDONLY)
    try:
        n = os.fstat(fd).st_size
        if not n: return
        with mmap.mmap(fd, n, access=mmap.ACCESS_READ) as m:
            offs = [x.start() for x in re.finditer(MARKER, m)] + [n]
            for i, (o, e) in enumerate(zip(offs, offs[1:])):
                yield i, m[o + 8:o + 16].hex(), m[o:e]
    finally:
        os.close(fd)


def instructions(rec, stage):
    """(architecture, the instruction bytes nvdisasm reads) of a record; ValueError when it has no control section"""
    ci = rec.find(CTL_MAGIC, 0x38)
    if ci < 0: raise ValueError('no control section')
    code, ctl = rec[0x38:ci], rec[ci:]
    if dmsh_ampere.is_nvn2(ctl):
        code = code[:dmsh_ampere.inst_len(ctl)]
        return 'SM86', code if stage == 'cs' else code[0x80:]
    if len(ctl) >= 0x708:   # NVN's +0x700: where the c1 constant segment starts in the code area, after the instructions (dmsh_build.job_for)
        c1 = struct.unpack_from('<I', ctl, 0x700)[0]
        if 0 < c1 <= len(code): code = code[:c1]
    if stage != 'cs': return 'SM53', code[0x80:]   # the 0x30-byte header and the 0x50-byte SPH; a vertex shader's VertexA part, when it has one, is not shown
    return 'SM53', code[0x100:] if code[:4] == MAXWELL_COMPUTE_MAGIC else code


def find(pkg, what):
    """[(file, index, key, record)] matching a key (or a prefix of one) or file.bin:index"""
    m = re.fullmatch(r'(.+\.bin):(\d+)', what or '')
    if m:
        f = os.path.join(pkg, os.path.basename(m[1]))
        if not os.path.isfile(f): sys.exit(f'[RED] no package {m[1]} in {pkg}')
        return [(m[1], i, k, r) for i, k, r in records(f) if i == int(m[2])]
    if what and not re.fullmatch(r'[0-9a-fA-F]{1,16}', what): sys.exit(f'[RED] {what}: give a shader key (hex) or file.bin:index')
    out = []
    for name in sorted(n for n in os.listdir(pkg) if n.endswith('.bin')):
        out += [(name, i, k, r) for i, k, r in records(os.path.join(pkg, name)) if not what or k.startswith(what.lower())]
    return out


def vm(name, *cmd, **kw):
    return subprocess.run(['limactl', 'shell', name, '--', *cmd], capture_output=True, text=True, **kw)


def disassemble(code, arch, name, extra):
    """nvdisasm's output for the code in the VM; an illegal word cuts the code there (a 16-byte Ampere or 32-byte Maxwell bundle boundary) and it runs again"""
    remote = f'/tmp/nvdisasm_shader_{os.getpid()}.bin'
    step = 16 if arch == 'SM86' else 32
    notes = []
    end = len(code)
    while end >= step and not any(code[end - step:end]): end -= step   # the zero padding after the code: nvdisasm takes an all-zero control field for an illegal instruction
    if end < len(code): notes.append(f'0x{len(code) - end:x} bytes of zero padding left out'); code = code[:end]
    while True:
        with tempfile.NamedTemporaryFile(suffix='.bin') as t:
            t.write(code); t.flush()
            cp = subprocess.run(['limactl', 'copy', t.name, f'{name}:{remote}'], capture_output=True, text=True)
        if cp.returncode: sys.exit(f'[RED] limactl copy into the VM {name} failed: {cp.stderr.strip()}')
        try:
            r = vm(name, NVDISASM[arch], '-b', arch, *extra, remote)
        finally:
            vm(name, 'rm', '-f', remote)
        bad = re.search(r'at address 0x([0-9a-fA-F]+)', r.stderr)
        if r.returncode and bad and 0 < int(bad[1], 16) < len(code):
            cut = int(bad[1], 16) // step * step
            if cut == 0: break
            notes.append(f'nvdisasm: {r.stderr.strip().splitlines()[0]}; the code is cut at 0x{cut:x} of 0x{len(code):x} (data after the last instruction, or a word it does not know)')
            code = code[:cut]
            continue
        break
    if r.returncode: sys.exit(f'[RED] nvdisasm failed in the VM {name}: {r.stderr.strip() or r.stdout.strip()}')
    return r.stdout, notes


def main():
    argv = sys.argv[1:]
    extra = argv[argv.index('--') + 1:] if '--' in argv else []
    argv = argv[:argv.index('--')] if '--' in argv else argv
    ap = argparse.ArgumentParser(description=(__doc__ or '').split('\n\n')[0])
    ap.add_argument('build'); ap.add_argument('shader', nargs='?')
    ap.add_argument('--vm', default=os.environ.get('NVDISASM_VM', 'nvtools')); ap.add_argument('--raw'); ap.add_argument('--list', action='store_true')
    a = ap.parse_args(argv)
    pkg = package_dir(a.build)
    if a.list:
        for name, i, key, rec in find(pkg, a.shader):
            try: arch, size = instructions(rec, name[:2]); size = len(size)
            except ValueError as e: arch, size = '-', e
            print(f'{name}:{i}\t{key}\t{name[:2]}\t{arch}\t{size}')
        return
    if not a.shader: ap.error('give a shader key or file.bin:index (or --list)')
    hits = find(pkg, a.shader)
    if not hits: sys.exit(f'[RED] no shader {a.shader} in {pkg}')
    if len({k for _, _, k, _ in hits}) > 1: sys.exit(f'[RED] {a.shader} names {len(hits)} shaders: ' + ', '.join(f'{n}:{i} {k}' for n, i, k, _ in hits[:8]))
    name, i, key, rec = hits[0]
    try: arch, code = instructions(rec, name[:2])
    except ValueError as e: sys.exit(f'[RED] {name}:{i} ({key}): {e}')
    if a.raw:
        with open(a.raw, 'wb') as f: f.write(code)
    out, notes = disassemble(code, arch, a.vm, extra)
    print(f'// {name}:{i} key {key}, stage {name[:2]}, {arch}, 0x{len(code):x} instruction bytes')
    for n in notes: print('// ' + n)
    sys.stdout.write(out)


if __name__ == '__main__':
    try:
        main()
    except BrokenPipeError:   # | head
        sys.stderr.close()
