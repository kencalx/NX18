#!/usr/bin/env python3
"""The iPad build's CPU check (X2.0 plan C9, dm/ios/tools/devices.py): the app's compiled code holds no instruction the chip it is built for lacks.

The iPhone build's -mcpu=apple-a20 lets the compiler use instructions an M3 or M4 does not have (CSSC's smax / smin / umax / umin, abs, cnt and ctz on general
registers, among others), and the device stops with SIGILL at the first one it meets. Each instruction of the app's compiled sections (__TEXT,__text, __stubs,
__objc_stubs: the C, Objective-C, Swift and assembly; not the game's own code in the __dm sections, which the rewriter writes as words, with no compiler target) is
decoded twice by Xcode's llvm-objdump: as the chip decodes it (--mcpu=<cpu>) and with every extension the disassembler knows (--mattr=+all). A word the chip cannot
decode that decodes with every extension is an instruction of a family the chip lacks; a word neither decodes is data, and is not counted.
Not counted either, but reported: dav1d's SVE and SVE2 kernels (its functions named *_sve, *_sve2: the AV1 decoder's hand-written assembly, in every build whatever the
target). dav1d turns them on only when the compiler's target promises SVE (dav1d src/cpu.h), which no Apple target does, and it has no run-time SVE detection on Apple
platforms (src/arm/cpu.c), so no Apple device runs them (an iOS build without dav1d has none).
Usage: cpu_scan.py [--cpu apple-m3] <Mach-O>...   prints the count by instruction and exits 1 when any is found (build_ipa.sh, the iPad build's Xcode phase,
       build_smoke.py --device ipad)
       cpu_scan.py --sections <Mach-O>...         one line per section: segment, section, size, SHA-256 of its bytes (what the iPhone build's sameness check compares)"""
import argparse
import collections
import hashlib
import os
import re
import struct
import subprocess
import sys

SECTIONS = ('__text', '__stubs', '__objc_stubs')
LINE = re.compile(r'^\s*([0-9a-f]+):\s+(\S+)')
SYMBOL = re.compile(r'^[0-9a-f]+ <(.+)>:$')
NEVER_RUN = re.compile(r'_sve2?$')   # dav1d's SVE kernels, which no Apple target turns on (above)
# NX 18's own functions that run only after a run-time check of the CPU feature they use: reported, not counted, as dav1d's kernels. dm_ssve_copy (dm_copy_ssve.S, SME2
# streaming copies): dm_copy.c calls it only when hw.optional.arm.FEAT_SME2 says so (sme2_present) and DM_SSVE_COPY=1 asks for it; an M3 has no SME. Every iPad build
# stopped on it from 12-01 (GitHub issue #2: 8 instructions, rdsvl, ptrue, ldnt1b, stnt1b, whilelo, ld1b, st1b, incb)
RUN_GUARDED = {
    'dm_ssve_copy': 'FEAT_SME2, dm_copy.c sme2_present',
    'dm_ssve_zero_sparse': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_has_nonfinite': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_deswizzle_gobs': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_deswizzle_gobs_sw2': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_swizzle_rb_u8': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_nv12_to_rgba': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_decode_bc_blocks': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_decode_bc45_blocks': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_rgba8_to_nchw_f16': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_nchw_f16_delta_to_rgba8': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_rgba8_to_nchw4_f16_2d': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_nchw_f16_delta_to_rgba8_2d': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_deswizzle_gobs_bands': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_deswizzle_gobs_sw2_bands': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_swizzle_gobs': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_swizzle_gobs_sw2': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_swizzle_gobs_bands': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_swizzle_gobs_sw2_bands': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_tex_ane_accum_f16': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_tex_ane_norm_rgba8': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_i420_to_rgba': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_ssve_i420_uv_interleave': 'FEAT_SME2, dm_copy.c dm_sme2_try_enter',
    'dm_cssc_max_xor_u16_hw': 'FEAT_CSSC, dm_cssc.c dm_cssc_available',
    'dm_cssc_clamp_i32_batch_hw': 'FEAT_CSSC, dm_cssc.c dm_cssc_available',
    'dm_cssc_ctz_popcnt_u64_hw': 'FEAT_CSSC, dm_cssc.c dm_cssc_available',
}


def objdump(path, flags):
    """llvm-objdump's disassembly of the compiled sections, as a running process (its lines are read as they come: a large app is millions of lines)"""
    cmd = ['xcrun', 'llvm-objdump', '-d', '--no-show-raw-insn', *flags, *[a for s in SECTIONS for a in ('-j', s)], str(path)]
    return subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1 << 20)


def instructions(lines):
    """(address, mnemonic, the function it is in) for each instruction line"""
    fn = ''
    for ln in lines:
        m = LINE.match(ln)
        if m: yield int(m.group(1), 16), m.group(2), fn; continue
        m = SYMBOL.match(ln.rstrip())
        if m: fn = m.group(1).lstrip('_')


def scan(path, cpu='apple-m3', never_run=None):
    """{mnemonic: count} of the instructions in the binary's compiled sections that the cpu cannot decode and every-extension decoding can, and the instructions read.
    never_run: a Counter that gets {function: count} of those in functions no Apple device runs (NEVER_RUN) or that run only after a run-time check of their
    feature (RUN_GUARDED), which are not in the first"""
    chip, every = objdump(path, [f'--mcpu={cpu}']), objdump(path, ['--mattr=+all'])
    assert chip.stdout and every.stdout
    found, n = collections.Counter(), 0
    try:
        for (a, m, fn), (b, e, _) in zip(instructions(chip.stdout), instructions(every.stdout)):
            if a != b: raise RuntimeError(f'{path}: the two disassemblies disagree at {a:#x} / {b:#x}')
            n += 1
            if m == '<unknown>' and e != '<unknown>':
                if NEVER_RUN.search(fn) or fn in RUN_GUARDED:
                    if never_run is not None: never_run[fn] += 1
                else: found[e] += 1
    finally:
        for p in (chip, every):
            if p.stdout: p.stdout.close()
            if p.wait() != 0: raise RuntimeError(f'llvm-objdump failed on {path} (exit {p.returncode})')
    if not n: raise RuntimeError(f'{path}: no instructions in {", ".join(SECTIONS)} (not an arm64 Mach-O?)')
    return found, n


def sections(path):
    """[(segment, section, size, sha256)] of an arm64 Mach-O (a thin file, as the iOS build writes): the section bytes as linked, without the symbol table and code signature"""
    with open(path, 'rb') as f: data = f.read()
    magic, _, _, _, ncmds, _, _ = struct.unpack_from('<IiiIIII', data, 0)
    if magic != 0xfeedfacf: raise ValueError(f'{path}: not a thin 64-bit Mach-O')
    out, off = [], 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, off)
        if cmd == 0x19:   # LC_SEGMENT_64
            nsects = struct.unpack_from('<I', data, off + 64)[0]
            for i in range(nsects):
                s = off + 72 + i * 80
                sect, seg = (data[s:s + 16].rstrip(b'\0').decode(), data[s + 16:s + 32].rstrip(b'\0').decode())
                sz, fo = struct.unpack_from('<Q', data, s + 40)[0], struct.unpack_from('<I', data, s + 48)[0]
                flags = struct.unpack_from('<I', data, s + 64)[0]
                body = b'' if flags & 0xff in (0x1, 0xc, 0x12) else data[fo:fo + sz]   # zerofill, gb_zerofill, thread-local zerofill: no bytes in the file
                out.append((seg, sect, sz, hashlib.sha256(body).hexdigest()))
        off += size
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=(__doc__ or '').split('\n')[0])
    ap.add_argument('--cpu', default='apple-m3', help='the chip the binaries must run on (default apple-m3, the iPad build\'s)')
    ap.add_argument('--sections', action='store_true', help='print each section\'s size and digest instead of scanning')
    ap.add_argument('binary', nargs='+')
    a = ap.parse_args(argv)
    bad = 0
    for path in a.binary:
        if a.sections:
            for seg, sect, sz, h in sections(path): print(f'{seg}\t{sect}\t{sz}\t{h}')
            continue
        skipped = collections.Counter()
        found, n = scan(path, a.cpu, skipped)
        if skipped:
            guarded = sorted(f for f in skipped if f in RUN_GUARDED); kernels = sorted(f for f in skipped if f not in RUN_GUARDED)
            if kernels: print(f'{path}: {sum(skipped[f] for f in kernels)} SVE instructions in dav1d\'s SVE kernels ({", ".join(kernels)}), which no Apple device runs: not counted')
            for f in guarded: print(f'{path}: {skipped[f]} instructions in {f}, which runs only after a run-time check ({RUN_GUARDED[f]}): not counted')
        if found:
            bad += 1
            print(('error: ' if os.environ.get('XCODE_VERSION_ACTUAL') else '') + f'[RED] {path}: {sum(found.values())} of {n} instructions are ones the {a.cpu} lacks: '   # error: for Xcode's issue list (its phase)
                  + ', '.join(f'{m} {c}' for m, c in found.most_common(12)) + ('' if len(found) <= 12 else f' and {len(found) - 12} more kinds'))
        else: print(f'{path}: {n} instructions, none the {a.cpu} lacks')
    return 1 if bad else 0


if __name__ == '__main__': sys.exit(main())
