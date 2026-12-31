//! Sanitized Discord-ready tester report builder (pure-Rust, zero extra deps).
//!
//! Redacts personal paths, usernames, IPv4 addresses (except `127.0.0.1`), emails,
//! 64-character hex keys, Bearer tokens, and `.keys` paths, and strictly caps the
//! rendered Markdown output at `<= 1900` Unicode scalar values so it fits inside
//! a single Discord message.

pub const MAX_DISCORD_REPORT_CHARS: usize = 1900;

fn is_hex(b: u8) -> bool {
    b.is_ascii_hexdigit()
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn is_path_terminator(b: u8) -> bool {
    b.is_ascii_whitespace()
        || matches!(
            b,
            b'"' | b'\'' | b'`' | b',' | b';' | b')' | b']' | b'>' | b'}' | b'|' | b'<' | b'(' | b'[' | b'{'
        )
}

fn redact_keys_paths(input: &str) -> String {
    let bytes = input.as_bytes();
    let lower = input.to_ascii_lowercase();
    let lb = lower.as_bytes();
    let needle = b".keys";
    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;
    let mut last_emit = 0usize;

    while i + needle.len() <= lb.len() {
        if &lb[i..i + needle.len()] == needle {
            let after = i + needle.len();
            let after_ok = after == lb.len() || is_path_terminator(bytes[after]) || bytes[after] == b':';
            if after_ok {
                // Walk backwards to start of the path token.
                let mut start = i;
                while start > last_emit && !is_path_terminator(bytes[start - 1]) && bytes[start - 1] != b'=' {
                    start -= 1;
                }
                // Make sure the preceding chars actually look like a filename/path (not empty).
                if start < i {
                    out.push_str(&input[last_emit..start]);
                    out.push_str("<keys-path>");
                    i = after;
                    last_emit = after;
                    continue;
                }
            }
        }
        i += 1;
    }
    out.push_str(&input[last_emit..]);
    out
}

fn redact_user_dirs(input: &str) -> String {
    let bytes = input.as_bytes();
    let lower = input.to_ascii_lowercase();
    let lb = lower.as_bytes();
    let patterns: &[(&[u8], &str)] = &[
        (b"/users/", "/Users/<user>"),
        (b"/home/", "/home/<user>"),
        (b"c:\\users\\", "C:\\Users\\<user>"),
        (b"c:/users/", "C:/Users/<user>"),
    ];

    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;
    while i < bytes.len() {
        let mut matched = false;
        for (pat, repl) in patterns {
            if i + pat.len() <= lb.len() && &lb[i..i + pat.len()] == *pat {
                // Avoid matching mid-word for drive letter prefixes (e.g. `fooC:\Users\`).
                if pat[0] == b'c' && i > 0 && is_word_byte(bytes[i - 1]) {
                    continue;
                }
                // Avoid matching `/api/users/` where `users` is a subpath unless preceded by start/delim.
                if pat[0] == b'/' && i > 0 && (is_word_byte(bytes[i - 1]) || bytes[i - 1] == b'.' || bytes[i - 1] == b'-') {
                    // Still redact `/Users/` when preceded by a colon/space/etc., skip `http://host/users/`.
                    continue;
                }
                let mut end = i + pat.len();
                // Skip username segment up to next slash or path terminator.
                while end < bytes.len() && bytes[end] != b'/' && bytes[end] != b'\\' && !is_path_terminator(bytes[end]) {
                    end += 1;
                }
                if end > i + pat.len() {
                    out.push_str(repl);
                    i = end;
                    matched = true;
                    break;
                }
            }
        }
        if !matched {
            let ch = input[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

fn redact_bearer_tokens(input: &str) -> String {
    let bytes = input.as_bytes();
    let lower = input.to_ascii_lowercase();
    let lb = lower.as_bytes();
    let needle = b"bearer";
    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;

    while i < bytes.len() {
        if i + needle.len() < lb.len()
            && &lb[i..i + needle.len()] == needle
            && (i == 0 || !is_word_byte(bytes[i - 1]))
            && bytes[i + needle.len()].is_ascii_whitespace()
        {
            let mut ws_end = i + needle.len();
            while ws_end < bytes.len() && bytes[ws_end].is_ascii_whitespace() {
                ws_end += 1;
            }
            let mut tok_end = ws_end;
            while tok_end < bytes.len()
                && !is_path_terminator(bytes[tok_end])
                && bytes[tok_end] != b'\\'
            {
                tok_end += 1;
            }
            if tok_end > ws_end {
                out.push_str(&input[i..i + needle.len()]);
                out.push_str(" <redacted>");
                i = tok_end;
                continue;
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn redact_hex64(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;

    while i < bytes.len() {
        if is_hex(bytes[i]) {
            let prev_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
            if prev_ok {
                let mut end = i;
                while end < bytes.len() && is_hex(bytes[end]) {
                    end += 1;
                }
                let next_ok = end == bytes.len() || !bytes[end].is_ascii_alphanumeric();
                if next_ok && (end - i) >= 64 {
                    out.push_str("<redacted-key>");
                    i = end;
                    continue;
                }
                out.push_str(&input[i..end]);
                i = end;
                continue;
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn is_email_local_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'%' | b'+' | b'-')
}

fn is_email_domain_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-')
}

fn redact_emails(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut last_emit = 0usize;
    let mut i = 0usize;

    while i < bytes.len() {
        if bytes[i] == b'@' {
            let mut start = i;
            while start > last_emit && is_email_local_byte(bytes[start - 1]) {
                start -= 1;
            }
            let mut end = i + 1;
            while end < bytes.len() && is_email_domain_byte(bytes[end]) {
                end += 1;
            }
            // Trim trailing dots from domain (sentence punctuation).
            while end > i + 1 && bytes[end - 1] == b'.' {
                end -= 1;
            }
            if start < i && end > i + 1 {
                let domain = &input[i + 1..end];
                if let Some(dot_pos) = domain.rfind('.') {
                    let tld = &domain[dot_pos + 1..];
                    if dot_pos > 0 && tld.len() >= 2 && tld.bytes().all(|b| b.is_ascii_alphabetic()) {
                        out.push_str(&input[last_emit..start]);
                        out.push_str("<email>");
                        i = end;
                        last_emit = end;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }
    out.push_str(&input[last_emit..]);
    out
}

fn parse_ipv4_at(bytes: &[u8], start: usize) -> Option<(usize, &str)> {
    if start > 0 && (bytes[start - 1].is_ascii_alphanumeric() || bytes[start - 1] == b'.') {
        return None;
    }
    let mut pos = start;
    for part in 0..4 {
        let oct_start = pos;
        let mut val = 0u32;
        while pos < bytes.len() && bytes[pos].is_ascii_digit() {
            val = val.saturating_mul(10).saturating_add((bytes[pos] - b'0') as u32);
            pos += 1;
            if pos - oct_start > 3 {
                return None;
            }
        }
        if pos == oct_start || val > 255 {
            return None;
        }
        if part < 3 {
            if pos >= bytes.len() || bytes[pos] != b'.' {
                return None;
            }
            pos += 1;
        }
    }
    if pos < bytes.len() && (bytes[pos].is_ascii_alphanumeric() || bytes[pos] == b'.') {
        return None;
    }
    let s = std::str::from_utf8(&bytes[start..pos]).ok()?;
    Some((pos, s))
}

fn redact_ipv4(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;

    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            if let Some((end, ip)) = parse_ipv4_at(bytes, i) {
                if ip == "127.0.0.1" {
                    out.push_str(ip);
                } else {
                    out.push_str("<ip>");
                }
                i = end;
                continue;
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Redacts sensitive tester info from arbitrary text:
/// - `/Users/<name>`, `/home/<name>`, `C:\Users\<name>`, `C:/Users/<name>`
/// - IPv4 addresses except `127.0.0.1`
/// - Email addresses
/// - `Bearer <token>` values
/// - 64-char (or longer) hex keys
/// - `.keys` file paths
pub fn sanitize_text(raw: &str) -> String {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let step1 = redact_keys_paths(&normalized);
    let step2 = redact_user_dirs(&step1);
    let step3 = redact_bearer_tokens(&step2);
    let step4 = redact_hex64(&step3);
    let step5 = redact_emails(&step4);
    redact_ipv4(&step5)
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let mut count = 0usize;
    for (idx, _) in s.char_indices() {
        if count == max_chars {
            return s[..idx].to_string();
        }
        count += 1;
    }
    s.to_string()
}

fn tail_chars(s: &str, max_chars: usize) -> String {
    let total = s.chars().count();
    if total <= max_chars {
        return s.to_string();
    }
    let skip = total - max_chars;
    let start_byte = s.char_indices().nth(skip).map(|(i, _)| i).unwrap_or(0);
    let mut slice = &s[start_byte..];
    if let Some(nl) = slice.find('\n') {
        if nl + 1 < slice.len() {
            slice = &slice[nl + 1..];
        }
    }
    slice.to_string()
}

/// Builds a sanitized Markdown tester report ready to paste into Discord.
/// Strictly capped at `<= 1900` Unicode chars.
pub fn build_discord_report(
    platform: &str,
    app_version: &str,
    codec_summary: &str,
    extra_notes: &str,
    log_tail: &str,
) -> String {
    let plat = sanitize_text(platform.trim());
    let ver = sanitize_text(app_version.trim());
    let codec = sanitize_text(codec_summary.trim());
    let notes = sanitize_text(extra_notes.trim());
    let logs = sanitize_text(log_tail.trim());

    let mut header = format!(
        "**NX18 Ray Tester Report**\n- Platform: {}\n- Version: {}\n- Codec: {}\n",
        if plat.is_empty() { "unknown" } else { &plat },
        if ver.is_empty() { "unknown" } else { &ver },
        if codec.is_empty() { "unknown" } else { &codec },
    );
    if !notes.is_empty() {
        header.push_str("- Notes: ");
        header.push_str(&truncate_chars(&notes, 320));
        header.push('\n');
    }

    if logs.is_empty() {
        return truncate_chars(&header, MAX_DISCORD_REPORT_CHARS);
    }

    let prefix = format!("{header}```text\n");
    let suffix = "\n```";
    let overhead = prefix.chars().count() + suffix.chars().count();
    if overhead >= MAX_DISCORD_REPORT_CHARS {
        return truncate_chars(&header, MAX_DISCORD_REPORT_CHARS);
    }

    let budget = MAX_DISCORD_REPORT_CHARS - overhead;
    let body = if logs.chars().count() <= budget {
        logs
    } else {
        let marker = "[...truncated...]\n";
        let m_len = marker.chars().count();
        if budget > m_len + 16 {
            let kept = tail_chars(&logs, budget - m_len);
            format!("{marker}{kept}")
        } else {
            tail_chars(&logs, budget)
        }
    };

    let full = format!("{prefix}{body}{suffix}");
    if full.chars().count() <= MAX_DISCORD_REPORT_CHARS {
        full
    } else {
        // Guaranteed hard cap while preserving closing fence.
        let inner_budget = MAX_DISCORD_REPORT_CHARS.saturating_sub(overhead);
        let safe_body = truncate_chars(&body, inner_budget);
        format!("{prefix}{safe_body}{suffix}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_redacts_paths_ips_emails_keys_and_tokens() {
        let hex64 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let raw = format!(
            "mac=/Users/alice/Games/test.nx\n\
             linux=/home/bob/data\n\
             win=C:\\Users\\charlie\\Documents\\out.nx\n\
             lan=10.0.0.28 remote=192.168.1.42 dns=8.8.8.8 loop=127.0.0.1:41818\n\
             user=player@example.com\n\
             Authorization: Bearer super_secret_token_999\n\
             key={hex64}\n\
             keys=/Users/alice/Switch/prod.keys\n\
             winkeys=C:\\Users\\charlie\\title.keys\n"
        );
        let out = sanitize_text(&raw);
        assert!(!out.contains("alice"), "leaked mac username: {out}");
        assert!(!out.contains("bob"), "leaked linux username: {out}");
        assert!(!out.contains("charlie"), "leaked win username: {out}");
        assert!(out.contains("/Users/<user>/Games/test.nx"));
        assert!(out.contains("/home/<user>/data"));
        assert!(out.contains("C:\\Users\\<user>\\Documents\\out.nx"));
        assert!(!out.contains("10.0.0.28"));
        assert!(!out.contains("192.168.1.42"));
        assert!(!out.contains("8.8.8.8"));
        assert!(out.contains("127.0.0.1:41818"), "must keep loopback: {out}");
        assert!(!out.contains("player@example.com"));
        assert!(out.contains("<email>"));
        assert!(!out.contains("super_secret_token_999"));
        assert!(out.contains("Bearer <redacted>"));
        assert!(!out.contains(hex64));
        assert!(out.contains("<redacted-key>"));
        assert!(!out.contains("prod.keys"));
        assert!(!out.contains("title.keys"));
        assert!(out.contains("<keys-path>"));
    }

    #[test]
    fn sanitize_keeps_normal_text_and_versions() {
        let raw = "NX18 Ray 1.0.0 connected over UDP 127.0.0.1:41818 using AV1 1920x1080@60";
        let out = sanitize_text(raw);
        assert_eq!(out, raw);
    }

    #[test]
    fn build_discord_report_caps_at_1900_and_redacts() {
        let hex64 = "abcdef0123456789".repeat(4);
        let mut huge_log = String::new();
        for i in 0..300 {
            huge_log.push_str(&format!(
                "line {i:03} /Users/secret/file.log 192.168.4.5 test@nx18.dev\n"
            ));
        }
        huge_log.push_str("FINAL_LINE_MARKER\n");

        let report = build_discord_report(
            "linux x86_64",
            "1.0.0",
            "AV1 (ffmpeg)",
            &format!("key={hex64} path=/home/dev/prod.keys"),
            &huge_log,
        );
        assert!(
            report.chars().count() <= MAX_DISCORD_REPORT_CHARS,
            "report too long: {} chars",
            report.chars().count()
        );
        assert!(report.contains("**NX18 Ray Tester Report**"));
        assert!(report.contains("FINAL_LINE_MARKER"));
        assert!(report.ends_with("```"));
        assert!(!report.contains("secret"));
        assert!(!report.contains("192.168.4.5"));
        assert!(!report.contains("test@nx18.dev"));
        assert!(!report.contains(&hex64));
        assert!(!report.contains("prod.keys"));
    }
}
