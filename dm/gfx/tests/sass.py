"""SASS assembly for translator tests: one line of NVIDIA assembly to the instruction words the translator reads, through NBAssembler's encoder
(dm/third_party/nbasm, MIT, test-only). So a test reads `HMNMX2.NAN R6, R2, R3` instead of two hand-copied 64-bit numbers.

  ampere('S2R R9, SR_TID.X')            -> (hi, lo): the 128-bit SM86 word as the tests' inst(hi, lo) takes it
  ampere('@!P0 STS [R9.X16+0x8], R6', wait=0x3f)

Control bits (stall, yield, barriers, waits, reuse) default to 0 except stall 1; tests that need a wait set it (the waiting mask, bits 116..121).
Graphics-stage I/O (IPA, ALD/AST, OUT, PIXLD, ISBERD, AL2P, KIL) is not in the encoder's grammar: those stay hand-encoded."""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'third_party/nbasm'))
from nbas import grammar as _g  # noqa: E402  # pyright: ignore[reportMissingImports]  (dm/third_party/nbasm is put on the path above)

_M64 = (1 << 64) - 1


def ampere(text, wait=0):
    """(hi, lo) of one SM86 instruction; wait: the scoreboards it waits on (bit mask of 6), written to bits 116..121"""
    line = '--:--:-:-:-:1 ' + text.strip().rstrip(';') + ';'
    instr = _g.process_asm_line(line, 0)
    if not instr: raise ValueError(f'not an instruction: {text!r}')
    op, rest = instr['op'], instr['rest']
    for gram in _g.grammar_75.get(op, ()):
        m = re.search(gram['rule'], op + rest)
        if m: break
    else:
        raise ValueError(f'the encoder does not know {op + rest!r}')
    ctrl, code = _g.encode_instruction(op, gram, m.groupdict(), instr, 86)
    code |= ctrl << 105
    code |= (wait & 0x3f) << 116
    return code >> 64, code & _M64


INSTR_MASK_HI = (1 << 41) - 1   # the high word's instruction bits: above them (105..127) are the control bits
