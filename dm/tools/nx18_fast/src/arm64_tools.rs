//! Zero-heap pure-Rust AArch64 (A64) disassembly, GPR `x18`/`w18` precision
//! filtering, and semantic single-instruction register renaming powered by `fARM64`.

use anyhow::{anyhow, bail, Result};
use fARM64::{
    format::FmtFormatter, format_to_string, gp_register, instruction_info, Code, Decoder,
    DecoderOptions, FlowControl, Instruction, Operand, RegWidth, Register,
};
use serde::Serialize;

#[inline]
fn is_gpr18(reg: Register) -> bool {
    matches!(reg, Register::X18 | Register::W18)
}

#[inline]
fn decode_word_at(word: u32, ip: u64) -> Instruction {
    let bytes = word.to_le_bytes();
    let mut dec = Decoder::new(&bytes, ip, DecoderOptions::default());
    dec.decode()
}

/// Checks whether a single decoded `fARM64::Operand` references GPR `x_reg` or
/// `w_reg`. Any unfamiliar `#[non_exhaustive]` or opaque `ImplSpec` variant
/// conservatively returns `true`.
#[inline]
fn operand_touches_gpr_conservative(op: &Operand, x_reg: Register, w_reg: Register) -> bool {
    let matches_reg = |r: Register| r == x_reg || r == w_reg;
    match op {
        Operand::None
        | Operand::ImmUnsigned(_)
        | Operand::ImmSigned(_)
        | Operand::ImmLogical(_)
        | Operand::ImmShiftedMove { .. }
        | Operand::ImmShiftedMsl { .. }
        | Operand::FpImm(_)
        | Operand::ShiftAmount(_)
        | Operand::Label(_)
        | Operand::Cond(_)
        | Operand::SysReg(_)
        | Operand::SysOp(_)
        | Operand::SmeTile { .. }
        | Operand::SvePattern(_)
        | Operand::SveMul(_)
        | Operand::ImmSignedDec(_) => false,
        Operand::Reg { reg, .. } | Operand::RegBang(reg) => matches_reg(*reg),
        Operand::MemImm { base, .. } => matches_reg(*base),
        Operand::MemExt { base, index, .. } => matches_reg(*base) || matches_reg(*index),
        Operand::MultiReg { regs, count, .. } => regs
            .iter()
            .take((*count as usize).min(regs.len()))
            .any(|r| matches_reg(*r)),
        Operand::IndexedElement { reg, index, .. } => matches_reg(*reg) || matches_reg(*index),
        Operand::SveMem { base, offset, .. } => matches_reg(*base) || matches_reg(*offset),
        Operand::SmeTileSlice { reg, sel, .. } => matches_reg(*reg) || matches_reg(*sel),
        Operand::RegPair { first, second } => matches_reg(*first) || matches_reg(*second),
        Operand::SmeZaSlice { sel, .. } => matches_reg(*sel),
        Operand::SveVecGroup { first, .. } => matches_reg(*first),
        Operand::ImplSpec(_) => true,
        _ => true,
    }
}

/// Checks whether a single decoded `fARM64::Operand` references GPR `X18` or `W18`.
/// Any unfamiliar `#[non_exhaustive]` variant conservatively returns `true` so
/// `word_touches_gpr18_conservative` never drops an unknown encoding.
#[inline]
fn operand_touches_gpr18_conservative(op: &Operand) -> bool {
    operand_touches_gpr_conservative(op, Register::X18, Register::W18)
}

#[inline]
fn insn_touches_gpr(insn: &Instruction, x_reg: Register, w_reg: Register) -> bool {
    for i in 0..insn.op_count() {
        if operand_touches_gpr_conservative(&insn.op(i), x_reg, w_reg) {
            return true;
        }
    }
    let info = instruction_info(insn);
    for used in info.used_registers() {
        if used.register == x_reg || used.register == w_reg {
            return true;
        }
    }
    false
}

#[inline]
fn insn_touches_gpr18_conservative(insn: &Instruction, word: u32) -> bool {
    if insn.is_invalid() {
        return true;
    }
    // Capstone 5 does not know several ARMv8.x/v9.x SYS aliases (`TLBI *nXS`,
    // `PLBI`, `MLBI`, `GIC`, etc.) and FEAT_GCS stack ops that fARM64 decodes
    // with `Rt` elided, so Capstone renders them as `sys #op1, cN, cM, #op2, x18`
    // whenever `word[4:0] == 18`. Retain them to guarantee zero false negatives.
    if (word & 0x1F) == 18
        && matches!(
            insn.code(),
            Code::Sys | Code::Gcspushx | Code::Gcspopx | Code::Gcspopcx
        )
    {
        return true;
    }
    for i in 0..insn.op_count() {
        if operand_touches_gpr18_conservative(&insn.op(i)) {
            return true;
        }
    }
    let info = instruction_info(insn);
    for used in info.used_registers() {
        if is_gpr18(used.register) {
            return true;
        }
    }
    false
}

#[inline]
fn is_casp_code(code: Code) -> bool {
    matches!(
        code,
        Code::Casp32
            | Code::Casp64
            | Code::Caspa32
            | Code::Caspa64
            | Code::Caspl32
            | Code::Caspl64
            | Code::Caspal32
            | Code::Caspal64
            | Code::Caspt64
            | Code::Caspat64
            | Code::Casplt64
            | Code::Caspalt64
            | Code::Rcwcasp
            | Code::Rcwcaspl
            | Code::Rcwcaspa
            | Code::Rcwcaspal
            | Code::Rcwscasp
            | Code::Rcwscaspl
            | Code::Rcwscaspa
            | Code::Rcwscaspal
    )
}

/// Zero-heap conservative check for whether AArch64 instruction `word` may read or
/// write GPR `x18` / `w18` (explicitly or implicitly).
///
/// - Rejects FP/SIMD register 18 (`b18`/`h18`/`s18`/`d18`/`q18`/`v18`) and 5-bit
///   immediate slices (`#18`, `imm7 = 18`, etc.) once cleanly decoded.
/// - Conservatively returns `true` if `fARM64` marks the encoding invalid/unknown
///   so `nso_scan` guarantees zero false negatives against Capstone.
#[inline]
pub fn word_touches_gpr18_conservative(word: u32) -> bool {
    let insn = decode_word_at(word, 0);
    insn_touches_gpr18_conservative(&insn, word)
}

/// Semantically rename every GPR `x18`/`w18` operand in a single AArch64
/// instruction `word` to `x{new_reg_index}`/`w{new_reg_index}` using `fARM64`'s
/// semantic encoder and verify round-trip decode integrity.
///
/// Returns:
/// - `Ok(None)` when `word` does not reference `x18`/`w18`.
/// - `Ok(Some(new_word))` when rewritten and round-trip verified.
/// - `Err(...)` when `new_reg_index` is invalid (`>= 31` or `18`), `word` is
///   undecodable, `new_reg_index` collides with an existing register, or the
///   instruction cannot be cleanly re-encoded.
pub fn rename_gpr18_word(word: u32, new_reg_index: u8) -> Result<Option<u32>> {
    if new_reg_index >= 31 || new_reg_index == 18 {
        bail!("replacement GPR index must be in 0..=30 and != 18, got {new_reg_index}");
    }
    let mut insn = decode_word_at(word, 0);
    if insn.is_invalid() {
        bail!("cannot rename invalid/unknown AArch64 word 0x{word:08x}");
    }
    if !insn_touches_gpr18_conservative(&insn, word) {
        return Ok(None);
    }

    let new_x = gp_register(false, RegWidth::X64, new_reg_index);
    let new_w = gp_register(false, RegWidth::W32, new_reg_index);

    // Reject any collision with an existing explicit or implicit use of the
    // replacement register (prevents CONSTRAINED UNPREDICTABLE / SIGILL pair,
    // writeback, exclusive, and MOPS encodings as well as semantic aliasing).
    if insn_touches_gpr(&insn, new_x, new_w) {
        bail!(
            "cannot rename x18/w18 to x{new_reg_index}/w{new_reg_index} in 0x{word:08x}: target register already used"
        );
    }

    // Reject coupled multi-register base operands where renaming x18 would
    // silently alter adjacent architectural registers.
    match insn.code() {
        Code::Ld64b | Code::St64b => {
            if operand_touches_gpr18_conservative(&insn.op(0)) {
                bail!(
                    "cannot rename x18 in 8-register FEAT_LS64 transfer 0x{word:08x} without altering x19..x25"
                );
            }
        }
        Code::St64bv | Code::St64bv0 => {
            if operand_touches_gpr18_conservative(&insn.op(1)) {
                bail!(
                    "cannot rename x18 in 8-register FEAT_LS64 transfer 0x{word:08x} without altering x19..x25"
                );
            }
        }
        code if is_casp_code(code) => {
            // Slots 0..4 are the coupled even/odd register pairs (Rs, Rs+1, Rt, Rt+1);
            // slot 4 is the independent base [Xn|SP] which can still be renamed safely.
            if (0..4).any(|slot| operand_touches_gpr18_conservative(&insn.op(slot))) {
                bail!(
                    "cannot rename x18/w18 inside even/odd register pair of CASP instruction 0x{word:08x}"
                );
            }
        }
        _ => {}
    }

    let orig_code = insn.code();
    let orig_info = instruction_info(&insn);

    let map_reg = |r: Register| -> Option<Register> {
        match r {
            Register::X18 => Some(new_x),
            Register::W18 => Some(new_w),
            _ => None,
        }
    };

    let mut changed = false;
    for i in 0..insn.op_count() {
        match insn.op(i) {
            Operand::Reg { reg, .. } | Operand::RegBang(reg) => {
                if let Some(nr) = map_reg(reg) {
                    if !insn.set_op_register(i, nr) {
                        bail!("fARM64 refused register edit on operand {i} of 0x{word:08x}");
                    }
                    changed = true;
                }
            }
            Operand::MemImm { base, imm, mode } => {
                if let Some(nr) = map_reg(base) {
                    if !insn.set_op(
                        i,
                        Operand::MemImm {
                            base: nr,
                            imm,
                            mode,
                        },
                    ) {
                        bail!("fARM64 refused memory operand edit on slot {i} of 0x{word:08x}");
                    }
                    changed = true;
                }
            }
            Operand::MemExt {
                base,
                index,
                extend,
                shift,
            } => {
                let new_base = map_reg(base);
                let new_index = map_reg(index);
                if new_base.is_some() || new_index.is_some() {
                    if !insn.set_op(
                        i,
                        Operand::MemExt {
                            base: new_base.unwrap_or(base),
                            index: new_index.unwrap_or(index),
                            extend,
                            shift,
                        },
                    ) {
                        bail!("fARM64 refused memory-ext operand edit on slot {i} of 0x{word:08x}");
                    }
                    changed = true;
                }
            }
            op if operand_touches_gpr18_conservative(&op) => {
                bail!("unsupported x18/w18 operand shape {op:?} in 0x{word:08x}");
            }
            _ => {}
        }
    }

    if !changed {
        bail!("instruction 0x{word:08x} touches x18/w18 implicitly and cannot be renamed in place");
    }

    let encoded = insn
        .encode()
        .map_err(|e| anyhow!("fARM64 encode failed for 0x{word:08x}: {e:?}"))?;

    // Verify round-trip decode integrity: valid, identical Code, no x18/w18
    // touch, and exact mapped equivalence of used_registers().
    let redecoded = decode_word_at(encoded, 0);
    if redecoded.is_invalid() {
        bail!("round-trip check failed: encoded word 0x{encoded:08x} does not decode cleanly");
    }
    if redecoded.code() != orig_code {
        bail!(
            "round-trip check failed: code changed from {orig_code:?} to {:?} for 0x{encoded:08x}",
            redecoded.code()
        );
    }
    if insn_touches_gpr18_conservative(&redecoded, encoded) {
        bail!("round-trip check failed: encoded word 0x{encoded:08x} still touches x18/w18");
    }
    let redecoded_info = instruction_info(&redecoded);
    let orig_used = orig_info.used_registers();
    let new_used = redecoded_info.used_registers();
    if orig_used.len() != new_used.len() {
        bail!(
            "round-trip check failed: register access count drifted ({} -> {}) for 0x{encoded:08x}",
            orig_used.len(),
            new_used.len()
        );
    }
    for u in orig_used {
        let expected_reg = map_reg(u.register).unwrap_or(u.register);
        if !new_used
            .iter()
            .any(|nu| nu.register == expected_reg && nu.access == u.access)
        {
            bail!(
                "round-trip check failed: expected ({expected_reg:?}, {:?}) missing in 0x{encoded:08x}",
                u.access
            );
        }
    }

    Ok(Some(encoded))
}

#[derive(Serialize)]
struct DisasmEntry {
    addr: u64,
    word: u32,
    text: String,
    touches_x18: bool,
    flow: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    branch_target: Option<u64>,
}

/// Disassemble raw little-endian AArch64 machine code into a structured JSON array.
pub fn disasm_words_json(code: &[u8], base_addr: u64) -> Result<Vec<u8>> {
    if code.len() % 4 != 0 {
        bail!(
            "AArch64 code byte length {} is not a multiple of 4",
            code.len()
        );
    }
    let fmt = FmtFormatter::new();
    let mut entries = Vec::with_capacity(code.len() / 4);
    for (idx, chunk) in code.chunks_exact(4).enumerate() {
        let addr = base_addr.wrapping_add((idx as u64) * 4);
        let word = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        let insn = decode_word_at(word, addr);
        let text = if insn.is_invalid() {
            format!(".word 0x{word:08x}")
        } else {
            format_to_string(&fmt, &insn)
        };
        let flow = insn.flow_control();
        let target = insn.near_branch_target();
        let branch_target = match flow {
            FlowControl::ConditionalBranch
            | FlowControl::UnconditionalBranch
            | FlowControl::Call => Some(target),
            _ => None,
        };
        entries.push(DisasmEntry {
            addr,
            word,
            text,
            touches_x18: insn_touches_gpr18_conservative(&insn, word),
            flow: format!("{flow:?}"),
            branch_target,
        });
    }
    Ok(serde_json::to_vec_pretty(&entries)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gpr18_filter_keeps_x18_w18_and_rejects_simd18_and_imm18() {
        // Real GPR x18 / w18 references MUST return true:
        let must_keep = [
            0x8b01_0012u32, // add x18, x0, x1
            0x8b01_0240,    // add x0, x18, x1
            0x8b12_0020,    // add x0, x1, x18
            0xf940_0012,    // ldr x18, [x0]
            0xf940_0640,    // ldr x0, [x18, #8]
            0x2944_4a41,    // ldp w1, w18, [x18, #0x20]
            0x4c00_7240,    // st1 {v0.16b}, [x18]
            0xc87f_0640,    // ldxp x0, x1, [x18]
            0x4812_fc01,    // stlxrh w18, w1, [x0]
            0x9b01_4800,    // madd x0, x0, x1, x18
            0x9340_7e40,    // sxtw x0, w18
            0xd61f_0240,    // br x18
            0xd63f_0240,    // blr x18
            0xd65f_0240,    // ret x18
            0xd508_9712,    // tlbi vmalle1nxs (Rt=18 -> Capstone 5 sys ..., x18)
            0xd508_a712,    // plbi vmalle1 (Rt=18 -> Capstone 5 sys ..., x18)
            0xd508_7792,    // gcspushx (Rt=18 -> Capstone 5 sys ..., x18)
            0xd508_77b2,    // gcspopcx (Rt=18 -> Capstone 5 sys ..., x18)
            0xd508_77d2,    // gcspopx (Rt=18 -> Capstone 5 sys ..., x18)
            0xf83f_d00c,    // ld64b x12, [x0] (implicitly writes x18)
            0xffff_ffff,    // invalid encoding -> conservative true
        ];
        for w in must_keep {
            assert!(
                word_touches_gpr18_conservative(w),
                "expected 0x{w:08x} to be retained"
            );
        }

        // FP/SIMD register 18 and #18 immediate false positives MUST return false:
        let must_reject = [
            0x1e21_2812u32, // fadd s18, s0, s1
            0x1e61_2812,    // fadd d18, d0, d1
            0xfd40_0012,    // ldr d18, [x0]
            0x3dc0_0012,    // ldr q18, [x0]
            0xad00_4ff2,    // stp q18, q19, [sp]
            0x4e21_cc12,    // fmla v18.4s, v0.4s, v1.4s
            0xa949_07e0,    // ldp x0, x1, [sp, #0x90] (imm7 = 18)
            0xd352_fc20,    // lsr x0, x1, #18
            0x9100_4820,    // add x0, x1, #0x12
        ];
        for w in must_reject {
            assert!(
                !word_touches_gpr18_conservative(w),
                "expected false positive 0x{w:08x} to be rejected"
            );
        }
    }

    #[test]
    fn rename_gpr18_word_rewrites_and_roundtrips() {
        // add x18, x0, x1 -> add x16, x0, x1
        let r1 = rename_gpr18_word(0x8b01_0012, 16)
            .expect("rename ok")
            .expect("should change");
        assert_eq!(r1, 0x8b01_0010);

        // ldr x0, [x18, #8] -> ldr x0, [x17, #8]
        let r2 = rename_gpr18_word(0xf940_0640, 17)
            .expect("rename ok")
            .expect("should change");
        assert_eq!(r2, 0xf940_0620);

        // ldp w1, w18, [x18, #0x20] -> ldp w1, w15, [x15, #0x20]
        let r3 = rename_gpr18_word(0x2944_4a41, 15)
            .expect("rename ok")
            .expect("should change");
        assert_eq!(r3, 0x2944_3de1);

        // ldr x0, [x18, w18, uxtw #3] -> ldr x0, [x16, w16, uxtw #3]
        let r4 = rename_gpr18_word(0xf872_5a40, 16)
            .expect("rename ok")
            .expect("should change");
        assert_eq!(r4, 0xf870_5a00);

        // FEAT_MOPS 2-memory-operand: cpyp [x0]!, [x18]!, x1! -> cpyp [x0]!, [x16]!, x1!
        let cpyp_x18_src = (0b00011 << 27) | (1 << 26) | (0b01 << 24) | (18 << 16) | (0b01 << 10) | (1 << 5) | 0;
        let cpyp_x16_src = (0b00011 << 27) | (1 << 26) | (0b01 << 24) | (16 << 16) | (0b01 << 10) | (1 << 5) | 0;
        let r5 = rename_gpr18_word(cpyp_x18_src, 16)
            .expect("mops rename ok")
            .expect("should change");
        assert_eq!(r5, cpyp_x16_src);

        // CASP with x18 only as memory base [x18] -> [x16] is valid:
        // casp x0, x1, x2, x3, [x18]
        let casp_base_x18 = 0x4820_7e42u32;
        let casp_base_x16 = 0x4820_7e02u32;
        assert_eq!(
            rename_gpr18_word(casp_base_x18, 16).unwrap(),
            Some(casp_base_x16)
        );

        // add x0, x1, x2 -> None (unchanged)
        assert_eq!(rename_gpr18_word(0x8b02_0020, 16).unwrap(), None);

        // Invalid replacement index rejected.
        assert!(rename_gpr18_word(0x8b01_0012, 18).is_err());
        assert!(rename_gpr18_word(0x8b01_0012, 31).is_err());
    }

    #[test]
    fn rename_gpr18_word_rejects_collisions_ls64_and_casp_pairs() {
        // Pair / exclusive / writeback / ALU / implicit LR collisions MUST fail:
        let collisions = [
            (0xa940_2412u32, 9u8), // ldp x18, x9, [x0] -> Rt==Rt2
            (0xa940_4809, 9),      // ldp x9, x18, [x0] -> Rt==Rt2
            (0xa9c1_0532, 9),      // ldp x18, x1, [x9, #16]! -> writeback Rt==Rn
            (0xf840_8d32, 9),      // ldr x18, [x9, #8]! -> writeback Rt==Rn
            (0xf840_8650, 16),     // ldr x16, [x18], #8 -> writeback Rt==Rn
            (0xf800_8e50, 16),     // str x16, [x18, #8]! -> writeback Rt==Rn
            (0xf820_1e50, 16),     // ldraa x16, [x18, #8]! -> writeback Rt==Rn
            (0xc87f_2412, 9),      // ldxp x18, x9, [x0] -> Rt==Rt2
            (0xc812_7c09, 9),      // stxr w18, x9, [x0] -> Ws==Xt
            (0xc812_7d20, 9),      // stxr w18, x0, [x9] -> Ws==Xn
            (0xd63f_0240, 30),     // blr x18 -> implicit LR x30 collision
            (0x9100_0650, 16),     // add x16, x18, #1 -> ALU aliasing
            (
                (0b00011 << 27) | (1 << 26) | (0b01 << 24) | (18 << 16) | (0b01 << 10) | (1 << 5) | 0,
                0,
            ), // cpyp [x0]!, [x18]!, x1! -> dst==src collision
            (0xf832_b020, 2),      // st64bv x18, x0, [x1] -> x2 in implicit x0..x7
        ];
        for (word, reg) in collisions {
            assert!(
                rename_gpr18_word(word, reg).is_err(),
                "expected collision rejection for word 0x{word:08x} -> x{reg}"
            );
        }

        // FEAT_LS64 8-register base X18 (and implicit X18) MUST fail:
        assert!(rename_gpr18_word(0xf83f_d012, 2).is_err()); // ld64b x18, [x0] -> x2
        assert!(rename_gpr18_word(0xf83f_9012, 2).is_err()); // st64b x18, [x0] -> x2
        assert!(rename_gpr18_word(0xf820_b032, 2).is_err()); // st64bv x0, x18, [x1] -> x2
        assert!(rename_gpr18_word(0xf820_a032, 2).is_err()); // st64bv0 x0, x18, [x1] -> x2
        assert!(rename_gpr18_word(0xf83f_d00c, 2).is_err()); // ld64b x12, [x0] (implicit x18)

        // CASP with x18 in either even/odd register pair MUST fail:
        assert!(rename_gpr18_word(0x4832_7c40, 16).is_err()); // casp x18, x19, x0, x1, [x2]
        assert!(rename_gpr18_word(0x4820_7c52, 16).is_err()); // casp x0, x1, x18, x19, [x2]
    }

    #[test]
    fn disasm_words_json_emits_structured_entries() {
        let mut code = Vec::new();
        code.extend_from_slice(&0x8b01_0012u32.to_le_bytes()); // add x18, x0, x1
        code.extend_from_slice(&0x1400_0004u32.to_le_bytes()); // b +0x10
        let json = disasm_words_json(&code, 0x1000).expect("disasm ok");
        let parsed: serde_json::Value = serde_json::from_slice(&json).unwrap();
        let arr = parsed.as_array().unwrap();
        assert_eq!(arr.len(), 2);
        assert_eq!(arr[0]["addr"], 0x1000);
        assert_eq!(arr[0]["touches_x18"], true);
        assert_eq!(arr[1]["addr"], 0x1004);
        assert_eq!(arr[1]["touches_x18"], false);
        assert_eq!(arr[1]["branch_target"], 0x1014);
    }
}
