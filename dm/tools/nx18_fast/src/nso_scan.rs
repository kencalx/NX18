use crate::par::{default_threads, par_map};
use anyhow::Result;
use serde::Serialize;
use std::fs;
use std::path::Path;

#[derive(Serialize)]
struct ScanResult {
    /// Conservative superset of word offsets that MAY reference x18/w18.
    /// Zero false negatives guaranteed: patch_nso.py disassembles only these
    /// offsets with Capstone to get the exact 100% identical set.
    x18_candidates: Vec<u32>,
    /// Exact instruction offsets matching patch_nso.py's bitmask checks.
    svc: Vec<(u32, u32)>,
    tpidr_r: Vec<u32>,
    tpidr_w: Vec<u32>,
    tpidrro_r: Vec<u32>,
    cntpct: Vec<(u32, u32)>,
    cntvct: Vec<(u32, u32)>,
}

/// Returns true if `w` can possibly encode a GPR reference to register 18 (`0b10010`)
/// in any standard AArch64 GPR operand position:
/// - bits [4:0]   (Rd / Rt)
/// - bits [9:5]   (Rn)
/// - bits [14:10] (Rt2)
/// - bits [20:16] (Rm / Rs)
/// - bits [15:11] (rare shifted/sys encodings; included conservatively)
///
/// Clearly non-GPR-18 instruction classes are skipped:
/// - Pure unconditional branches B / BL (top 6 bits 000101 / 100101)
/// - NOP / HINT / barriers (w & 0xFFFF_F000 == 0xD503_2000 or 0xD503_3000)
/// - Pure SIMD/FP data processing without GPR operands (conservative skip only for B/BL & HINT/NOP)
/// Guaranteed 0 false negatives against Capstone `R18.search(op)`.
#[inline]
fn may_touch_r18(w: u32) -> bool {
    // Fast skip for common instructions that never reference x18/w18:
    // B / BL unconditional immediate: op[31:26] in {0b000101, 0b100101}
    let op26 = w >> 26;
    if op26 == 0b000101 || op26 == 0b100101 {
        return false;
    }
    // B.cond conditional immediate: (w & 0xFF00_0010) == 0x5400_0000
    if (w & 0xFF00_0010) == 0x5400_0000 {
        return false;
    }
    // NOP / HINT / DMB / DSB / ISB / CLREX
    if (w & 0xFFFF_F01F) == 0xD503_201F
        || (w & 0xFFFF_F0FF) == 0xD503_309F
        || (w & 0xFFFF_F0FF) == 0xD503_30BF
        || (w & 0xFFFF_F0FF) == 0xD503_30DF
    {
        return false;
    }
    // SVC / BRK / HVC / SMC: none name x18/w18
    if (w & 0xFFE0_001F) == 0xD400_0001
        || (w & 0xFFE0_001F) == 0xD420_0000
        || (w & 0xFFE0_001F) == 0xD400_0002
        || (w & 0xFFE0_001F) == 0xD400_0003
    {
        return false;
    }
    const R18: u32 = 18;
    if (w & 0x1F) == R18
        || ((w >> 5) & 0x1F) == R18
        || ((w >> 10) & 0x1F) == R18
        || ((w >> 11) & 0x1F) == R18
        || ((w >> 16) & 0x1F) == R18
    {
        // ADR / ADRP (w[28:24] == 10000): Rd in [4:0] only
        if (w & 0x1F00_0000) == 0x1000_0000 {
            return (w & 0x1F) == R18;
        }
        // CBZ / CBNZ (w[30:25] == 011010): Rt in [4:0] only
        if (w & 0x7E00_0000) == 0x3400_0000 {
            return (w & 0x1F) == R18;
        }
        // TBZ / TBNZ (w[30:25] == 011011): Rt in [4:0] only
        if (w & 0x7E00_0000) == 0x3600_0000 {
            return (w & 0x1F) == R18;
        }
        // MOVN / MOVZ / MOVK (w[28:23] == 100101): Rd in [4:0] only
        if (w & 0x1F80_0000) == 0x1280_0000 {
            return (w & 0x1F) == R18;
        }
        // ADD / ADDS / SUB / SUBS / ADDG / SUBG immediate (w[28:24] == 10001): Rd [4:0], Rn [9:5]
        if (w & 0x1F00_0000) == 0x1100_0000 {
            return (w & 0x1F) == R18 || ((w >> 5) & 0x1F) == R18;
        }
        // Logical immediate (w[28:23] == 100100): Rd [4:0], Rn [9:5]
        if (w & 0x1F80_0000) == 0x1200_0000 {
            return (w & 0x1F) == R18 || ((w >> 5) & 0x1F) == R18;
        }
        // Bitfield SBFM / BFM / UBFM (w[28:23] == 100110): Rd [4:0], Rn [9:5]
        if (w & 0x1F80_0000) == 0x1300_0000 {
            return (w & 0x1F) == R18 || ((w >> 5) & 0x1F) == R18;
        }
        // Load/Store unsigned immediate: Rt [4:0], Rn [9:5]
        if (w & 0x3B00_0000) == 0x3900_0000 {
            return (w & 0x1F) == R18 || ((w >> 5) & 0x1F) == R18;
        }
        // Load register literal: Rt [4:0] only
        if (w & 0x3B00_0000) == 0x1800_0000 {
            return (w & 0x1F) == R18;
        }
        return true;
    }
    // FEAT_LS64 (`LD64B`/`ST64B`/`ST64BV`/`ST64BV0`): transfers `Xt..Xt+7`,
    // which implicitly includes `x18` when `Rt` is even in `12..=16`.
    if (w & 0xFFE0_8C00) == 0xF820_8000 && matches!(w & 0x1F, 12 | 14 | 16) {
        return true;
    }
    false
}

/// Scan raw AArch64 instruction bytes with an explicit list of `(start, end)` byte ranges.
/// Returns serialized `ScanResult` JSON bytes matching `cmd_nso_scan`.
pub fn scan_nso_ranges_to_json(img: &[u8], ranges: &[(u32, u32)]) -> Result<Vec<u8>> {
    // Split into 256 KiB chunks for parallel scanning across all cores
    let img_len = u32::try_from(img.len()).unwrap_or(u32::MAX);
    let mut chunks: Vec<(u32, u32)> = Vec::new();
    for &(s, e) in ranges {
        let clamped_e = e.min(img_len);
        let mut lo = s;
        while lo < clamped_e {
            let hi = lo.saturating_add(0x4_0000).min(clamped_e);
            chunks.push((lo, hi));
            lo = hi;
        }
    }

    let threads = default_threads();
    let per_chunk = par_map(&chunks, threads, |_, &(lo, hi)| {
        let mut x18 = Vec::new();
        let mut svc = Vec::new();
        let mut tpidr_r = Vec::new();
        let mut tpidr_w = Vec::new();
        let mut tpidrro_r = Vec::new();
        let mut cntpct = Vec::new();
        let mut cntvct = Vec::new();

        if hi >= 4 {
            let limit = hi - 4;
            let mut o = lo;
            while o <= limit {
                let idx = o as usize;
                let w = u32::from_le_bytes([img[idx], img[idx + 1], img[idx + 2], img[idx + 3]]);
                if may_touch_r18(w) && crate::arm64_tools::word_touches_gpr18_conservative(w) {
                    x18.push(o);
                }
                if (w & 0xFFE0_001F) == 0xD400_0001 {
                    svc.push((o, (w >> 5) & 0xFFFF));
                } else if (w & 0xFFFF_FFE0) == 0xD53B_D040 {
                    tpidr_r.push(o);
                } else if (w & 0xFFFF_FFE0) == 0xD51B_D040 {
                    tpidr_w.push(o);
                } else if (w & 0xFFFF_FFE0) == 0xD53B_D060 {
                    tpidrro_r.push(o);
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E020 {
                    cntpct.push((o, w & 31));
                } else if (w & 0xFFFF_FFE0) == 0xD53B_E040 {
                    cntvct.push((o, w & 31));
                }
                match o.checked_add(4) {
                    Some(next) => o = next,
                    None => break,
                }
            }
        }
        (x18, svc, tpidr_r, tpidr_w, tpidrro_r, cntpct, cntvct)
    });

    let mut res = ScanResult {
        x18_candidates: Vec::new(),
        svc: Vec::new(),
        tpidr_r: Vec::new(),
        tpidr_w: Vec::new(),
        tpidrro_r: Vec::new(),
        cntpct: Vec::new(),
        cntvct: Vec::new(),
    };
    for (x18, svc, tr, tw, tro, cp, cv) in per_chunk {
        res.x18_candidates.extend(x18);
        res.svc.extend(svc);
        res.tpidr_r.extend(tr);
        res.tpidr_w.extend(tw);
        res.tpidrro_r.extend(tro);
        res.cntpct.extend(cp);
        res.cntvct.extend(cv);
    }

    Ok(serde_json::to_vec(&res)?)
}

pub fn cmd_nso_scan(img_path: &Path, ranges_spec: &str, out_json: &Path) -> Result<()> {
    let img = fs::read(img_path)?;
    let mut ranges: Vec<(u32, u32)> = Vec::new();
    for part in ranges_spec.split(',') {
        let p = part.trim();
        if p.is_empty() {
            continue;
        }
        let (a, b) = p
            .split_once(':')
            .ok_or_else(|| anyhow::anyhow!("bad range '{p}', expected start:end"))?;
        let s = a.parse::<u32>()?;
        let e = b.parse::<u32>()?;
        if e > s && (e as usize) <= img.len() {
            ranges.push((s, e));
        }
    }

    let bytes = scan_nso_ranges_to_json(&img, &ranges)?;
    fs::write(out_json, bytes)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn may_touch_r18_catches_gpr_18_and_skips_nops() {
        // nop: 0xd503201f
        assert!(!may_touch_r18(0xd503_201f));
        // add x18, x0, x1 -> Rd = 18
        assert!(may_touch_r18(0x8b01_0012));
        // add x0, x18, x1 -> Rn = 18
        assert!(may_touch_r18(0x8b01_0240));
        // add x0, x1, x18 -> Rm = 18
        assert!(may_touch_r18(0x8b12_0020));
        // add x0, x1, x2 -> no 18
        assert!(!may_touch_r18(0x8b02_0020));
        // ldr x18, [x0, #0]
        assert!(may_touch_r18(0xf940_0012));
        // ldr x0, [x18, #8]
        assert!(may_touch_r18(0xf940_0640));
        // Previously missed by truncated op26 masks:
        // sub x0, x18, #4
        assert!(may_touch_r18(0xd100_1240));
        // subs x0, x18, #1
        assert!(may_touch_r18(0xf100_0640));
        // lsr x2, x18, #32
        assert!(may_touch_r18(0xd360_fe42));
        // ubfiz x17, x18, #2, #32
        assert!(may_touch_r18(0xd37e_7e51));
        // sxtw x0, w18
        assert!(may_touch_r18(0x9340_7e40));
        // br x18
        assert!(may_touch_r18(0xd61f_0240));
        // blr x18
        assert!(may_touch_r18(0xd63f_0240));
        // ret x18
        assert!(may_touch_r18(0xd65f_0240));
        // st1 {v0.16b}, [x18]
        assert!(may_touch_r18(0x4c00_7240));
        // ldxp x0, x1, [x18]
        assert!(may_touch_r18(0xc87f_0640));
        // stlxrh w18, w1, [x0]
        assert!(may_touch_r18(0x4812_fc01));
        // madd x0, x0, x1, x18
        assert!(may_touch_r18(0x9b01_4800));
        // ldp w1, w18, [x18, #0x20]
        assert!(may_touch_r18(0x2944_4a41));
        // FEAT_LS64 implicit x18 transfers (Rt in {12, 14, 16}):
        assert!(may_touch_r18(0xf83f_d00c)); // ld64b x12, [x0]
        assert!(may_touch_r18(0xf83f_900e)); // st64b x14, [x0]
        assert!(may_touch_r18(0xf820_b030)); // st64bv x0, x16, [x1]
        assert!(may_touch_r18(0xf820_a02c)); // st64bv0 x0, x12, [x1]
        // Negative checks on single-GPR immediate instructions:
        // adrp x0, #0x12000 (18 in imm field, not Rd)
        assert!(!may_touch_r18(0x9000_0090));
        // cbz x0, #imm (18 in imm field, not Rt)
        assert!(!may_touch_r18(0xb400_0240));
        // tbnz w0, #0, #imm (18 in imm field, not Rt)
        assert!(!may_touch_r18(0x3700_0240));
        // movz x0, #0x12
        assert!(!may_touch_r18(0xd280_0240));
    }

    #[test]
    fn nso_scan_farm64_eliminates_simd18_and_imm18_false_positives() {
        let words: [u32; 8] = [
            0x8b01_0012, // 0: add x18, x0, x1 -> KEEP
            0x1e21_2812, // 4: fadd s18, s0, s1 -> REJECT
            0xfd40_0012, // 8: ldr d18, [x0] -> REJECT
            0xad00_4ff2, // 12: stp q18, q19, [sp] -> REJECT
            0x4e21_cc12, // 16: fmla v18.4s, v0.4s, v1.4s -> REJECT
            0xa949_07e0, // 20: ldp x0, x1, [sp, #0x90] (imm7=18) -> REJECT
            0xd352_fc20, // 24: lsr x0, x1, #18 -> REJECT
            0x4c00_7240, // 28: st1 {v0.16b}, [x18] -> KEEP
        ];
        let mut raw = Vec::with_capacity(words.len() * 4);
        for w in words {
            raw.extend_from_slice(&w.to_le_bytes());
        }
        let json = scan_nso_ranges_to_json(&raw, &[(0, raw.len() as u32)]).unwrap();
        let val: serde_json::Value = serde_json::from_slice(&json).unwrap();
        let cands: Vec<u64> = val["x18_candidates"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_u64().unwrap())
            .collect();
        assert_eq!(cands, vec![0, 28]);

        // Also ensure SYS/GCS Rt=18 and FEAT_LS64 implicit x18 survive the combined filter:
        let extra_words: [u32; 4] = [
            0xd508_9712, // 0: tlbi vmalle1nxs (Rt=18) -> KEEP
            0xd508_7792, // 4: gcspushx (Rt=18) -> KEEP
            0xf83f_d00c, // 8: ld64b x12, [x0] (implicit x18) -> KEEP
            0xf820_a02c, // 12: st64bv0 x0, x12, [x1] (implicit x18) -> KEEP
        ];
        let mut extra_raw = Vec::with_capacity(extra_words.len() * 4);
        for w in extra_words {
            extra_raw.extend_from_slice(&w.to_le_bytes());
        }
        let extra_json =
            scan_nso_ranges_to_json(&extra_raw, &[(0, extra_raw.len() as u32)]).unwrap();
        let extra_val: serde_json::Value = serde_json::from_slice(&extra_json).unwrap();
        let extra_cands: Vec<u64> = extra_val["x18_candidates"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_u64().unwrap())
            .collect();
        assert_eq!(extra_cands, vec![0, 4, 8, 12]);
    }
}
