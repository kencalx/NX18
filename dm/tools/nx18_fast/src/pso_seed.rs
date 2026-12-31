//! Pure-descriptor PSO seed validator and deterministic merger (`nx18_pso/pso_user.tsv`).
//!
//! Ensures embedded or user-supplied pipeline prewarm seeds contain only printable ASCII
//! tab-separated descriptor rows (no binary data, no shader source markers, bounded line length).

use anyhow::{bail, Context, Result};
use std::collections::HashSet;
use std::fs;
use std::path::Path;

/// Canonical path inside a sealed `.nx` Virtual Cart's extra tree.
pub const PSO_SEED_NX_PATH: &str = "nx18_pso/pso_user.tsv";

/// Maximum allowed byte length per non-empty, non-comment data line (after stripping `\r`).
pub const MAX_PSO_LINE_BYTES: usize = 512;

const FORBIDDEN_SUBSTRINGS_LOWER: &[&str] = &[
    "vertex ",
    "fragment ",
    "kernel ",
    "#include",
    "using namespace",
];

fn validate_line_bytes(line: &str, source_label: &str, line_no: usize) -> Result<()> {
    for &b in line.as_bytes() {
        if b == 0 {
            bail!("{source_label}:{line_no}: NUL byte is not allowed in PSO seed TSV");
        }
        if b != b'\t' && !(0x20..=0x7E).contains(&b) {
            bail!(
                "{source_label}:{line_no}: non-printable-ASCII byte 0x{b:02X} is not allowed in PSO seed TSV"
            );
        }
    }
    Ok(())
}

fn validate_data_line(line: &str, source_label: &str, line_no: usize) -> Result<()> {
    if line.len() > MAX_PSO_LINE_BYTES {
        bail!(
            "{source_label}:{line_no}: line length {} exceeds maximum {MAX_PSO_LINE_BYTES} bytes",
            line.len()
        );
    }
    let mut fields = line.split('\t');
    let first = fields.next().unwrap_or("");
    let second = fields.next();
    if first.is_empty() || second.is_none() {
        bail!(
            "{source_label}:{line_no}: PSO seed row must have at least 2 tab-separated fields"
        );
    }
    if line.contains('{') || line.contains('}') || line.contains(';') {
        bail!(
            "{source_label}:{line_no}: forbidden shader-source character in PSO seed row"
        );
    }
    let lower = line.to_ascii_lowercase();
    for marker in FORBIDDEN_SUBSTRINGS_LOWER {
        if lower.contains(marker) {
            bail!(
                "{source_label}:{line_no}: forbidden shader-source marker '{marker}' in PSO seed row"
            );
        }
    }
    Ok(())
}

/// Validates both `existing` and `incoming` pure-descriptor PSO seed TSV documents and merges
/// their data rows deterministically in first-seen order.
///
/// Rules:
/// - Trailing `\r` before `\n` is stripped.
/// - Every byte on comment and data lines must be `0x20..=0x7E` or `\t` (rejects NUL, control chars,
///   and non-ASCII bytes).
/// - Every non-empty, non-`#`-comment line must be `<= 512` bytes, contain at least 2
///   tab-separated fields, and contain no shader-source markers (`vertex `, `fragment `,
///   `kernel `, `#include`, `using namespace`, `{`, `}`, `;`).
/// - `#` header comments are preserved (deduped) from the first non-empty source.
/// - Data rows are deduplicated in deterministic first-seen order.
///
/// Returns `(merged_text_with_trailing_lf, total_data_rows, added_data_rows)`.
pub fn validate_and_merge_pso_tsv(existing: &str, incoming: &str) -> Result<(String, usize, usize)> {
    let mut header_comments: Vec<String> = Vec::new();
    let mut seen_comments: HashSet<String> = HashSet::new();
    let mut data_rows: Vec<String> = Vec::new();
    let mut seen_rows: HashSet<String> = HashSet::new();

    let existing_has_content = !existing.trim().is_empty();

    let mut process_source = |src: &str, label: &str, capture_comments: bool| -> Result<usize> {
        let mut added = 0usize;
        for (idx, raw_line) in src.split('\n').enumerate() {
            let line_no = idx + 1;
            let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
            validate_line_bytes(line, label, line_no)?;
            if line.trim().is_empty() {
                continue;
            }
            if line.starts_with('#') {
                if capture_comments && seen_comments.insert(line.to_string()) {
                    header_comments.push(line.to_string());
                }
                continue;
            }
            validate_data_line(line, label, line_no)?;
            if seen_rows.insert(line.to_string()) {
                data_rows.push(line.to_string());
                added += 1;
            }
        }
        Ok(added)
    };

    process_source(existing, "existing", existing_has_content)?;
    let added_rows = process_source(incoming, "incoming", !existing_has_content)?;

    let mut out = String::new();
    for c in &header_comments {
        out.push_str(c);
        out.push('\n');
    }
    for r in &data_rows {
        out.push_str(r);
        out.push('\n');
    }
    Ok((out, data_rows.len(), added_rows))
}

/// Validates a single UTF-8 byte slice as a pure-descriptor PSO seed TSV.
pub fn validate_pso_seed_bytes(bytes: &[u8], label: &str) -> Result<(String, usize)> {
    let text = std::str::from_utf8(bytes)
        .with_context(|| format!("{label}: PSO seed is not valid UTF-8"))?;
    let (validated, total, _) = validate_and_merge_pso_tsv("", text)?;
    Ok((validated, total))
}

/// Counts non-empty, non-comment data rows in an already-validated PSO TSV string.
pub fn count_pso_rows(tsv: &str) -> usize {
    tsv.lines()
        .filter(|line| {
            let t = line.trim();
            !t.is_empty() && !t.starts_with('#')
        })
        .count()
}

/// Reads an optional existing TSV file, validates & merges `incoming`, and atomically writes `out_path`.
/// Returns `(total_rows, added_rows)`.
pub fn merge_pso_seed_into_file(existing_path: Option<&Path>, incoming: &str, out_path: &Path) -> Result<(usize, usize)> {
    let existing = match existing_path {
        Some(p) if p.is_file() => {
            let bytes = fs::read(p).with_context(|| format!("read {}", p.display()))?;
            String::from_utf8(bytes)
                .with_context(|| format!("{}: existing PSO seed is not valid UTF-8", p.display()))?
        }
        _ => String::new(),
    };
    let (merged, total, added) = validate_and_merge_pso_tsv(&existing, incoming)?;
    write_atomic_text(out_path, &merged)?;
    Ok((total, added))
}

/// Atomically writes UTF-8 text to `path` via a sibling temp file + rename.
pub fn write_atomic_text(path: &Path, text: &str) -> Result<()> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    if !parent.as_os_str().is_empty() {
        fs::create_dir_all(parent).with_context(|| format!("create_dir_all {}", parent.display()))?;
    }
    let fname = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("pso_user.tsv");
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = parent.join(format!(".{fname}.tmp.{}.{nonce}", std::process::id()));
    if let Err(e) = fs::write(&tmp, text.as_bytes()) {
        let _ = fs::remove_file(&tmp);
        return Err(e).with_context(|| format!("write {}", tmp.display()));
    }
    if let Err(e) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(e).with_context(|| format!("rename {} -> {}", tmp.display(), path.display()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn valid_merge_dedups_and_preserves_order() {
        let existing = "# hdr 1\n# hdr 1\nS\tkey_a\t1\nR\tpipe_1\t2\n";
        let incoming = "# hdr 2\nR\tpipe_1\t2\nC\tcomp_9\t3\nS\tkey_a\t1\nM\tmesh_4\t0\n";
        let (merged, total, added) = validate_and_merge_pso_tsv(existing, incoming).unwrap();
        assert_eq!(total, 4);
        assert_eq!(added, 2);
        assert_eq!(
            merged,
            "# hdr 1\nS\tkey_a\t1\nR\tpipe_1\t2\nC\tcomp_9\t3\nM\tmesh_4\t0\n"
        );
    }

    #[test]
    fn comment_preservation_falls_back_to_incoming_when_existing_empty() {
        let incoming = "# first\n# second\n# first\r\nS\ta\r\n";
        let (merged, total, added) = validate_and_merge_pso_tsv("   \r\n\n", incoming).unwrap();
        assert_eq!(total, 1);
        assert_eq!(added, 1);
        assert_eq!(merged, "# first\n# second\nS\ta\n");
    }

    #[test]
    fn rejects_shader_source_markers_and_punctuation() {
        let bad_cases = [
            "S\tvertex main0()",
            "R\tFRAGMENT shade()",
            "C\tKernel compute()",
            "S\t#include <metal_stdlib>",
            "S\tUsing Namespace metal",
            "S\tfoo{bar",
            "S\tfoo}bar",
            "S\tfoo;bar",
        ];
        for bad in bad_cases {
            let err = validate_and_merge_pso_tsv("", bad).expect_err(bad);
            assert!(
                err.to_string().contains("shader-source"),
                "unexpected error for {bad:?}: {err}"
            );
        }
    }

    #[test]
    fn rejects_nul_and_non_printable_bytes() {
        assert!(validate_and_merge_pso_tsv("", "S\ta\0b\n").is_err());
        assert!(validate_and_merge_pso_tsv("", "S\ta\x01b\n").is_err());
        assert!(validate_and_merge_pso_tsv("", "S\ta\x7Fb\n").is_err());
        assert!(validate_and_merge_pso_tsv("", "S\t\u{00E9}\n").is_err());
        assert!(validate_and_merge_pso_tsv("", "# bad\x08comment\n").is_err());
        assert!(validate_and_merge_pso_tsv("", "S\ta\rb\n").is_err());
    }

    #[test]
    fn enforces_max_line_length_and_two_fields() {
        let ok_512 = format!("S\t{}", "a".repeat(MAX_PSO_LINE_BYTES - 2));
        assert_eq!(ok_512.len(), MAX_PSO_LINE_BYTES);
        let (_, total, added) = validate_and_merge_pso_tsv("", &ok_512).unwrap();
        assert_eq!((total, added), (1, 1));

        let bad_513 = format!("S\t{}", "a".repeat(MAX_PSO_LINE_BYTES - 1));
        assert_eq!(bad_513.len(), MAX_PSO_LINE_BYTES + 1);
        assert!(validate_and_merge_pso_tsv("", &bad_513).is_err());

        assert!(validate_and_merge_pso_tsv("", "singlefieldonly\n").is_err());
        assert!(validate_and_merge_pso_tsv("", "\tsecondonly\n").is_err());
    }
}
