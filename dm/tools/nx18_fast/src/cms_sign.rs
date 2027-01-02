use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::os::unix::fs::FileExt;
use std::path::Path;

// Mach-O 64-bit constants
const MH_MAGIC_64: u32 = 0xFEED_FACF;
const CPU_TYPE_ARM64: u32 = 0x0100_000C;
const MH_EXECUTE: u32 = 2;
const LC_SEGMENT_64: u32 = 0x19;
const LC_UUID: u32 = 0x1B;
const LC_CODE_SIGNATURE: u32 = 0x1D;
const PG_ARM64: u64 = 0x4000;

// Apple Code Signature magics & constants (big-endian on disk)
const CSMAGIC_REQUIREMENTS: u32 = 0xFADE_0C01;
const CSMAGIC_CODEDIRECTORY: u32 = 0xFADE_0C02;
const CSMAGIC_EMBEDDED_SIGNATURE: u32 = 0xFADE_0CC0;
const CSMAGIC_EMBEDDED_ENTITLEMENTS: u32 = 0xFADE_7171;
const CSMAGIC_EMBEDDED_DER_ENTITLEMENTS: u32 = 0xFADE_7172;
const CSMAGIC_BLOBWRAPPER: u32 = 0xFADE_0B01;

const CSSLOT_CODEDIRECTORY: u32 = 0;
const CSSLOT_REQUIREMENTS: u32 = 2;
const CSSLOT_ENTITLEMENTS: u32 = 5;
const CSSLOT_DER_ENTITLEMENTS: u32 = 7;
const CSSLOT_ALTERNATE_CODEDIRECTORIES: u32 = 0x0000_1000;
const CSSLOT_ALTERNATE_CODEDIRECTORIES_MAX: u32 = 0x0000_1005;
const CSSLOT_SIGNATURESLOT: u32 = 0x0001_0000;

const CS_CD_VERSION: u32 = 0x0002_0400;
const CS_ADHOC: u32 = 0x0000_0002;
const CS_HASHTYPE_SHA1: u8 = 1;
const CS_HASHTYPE_SHA256: u8 = 2;
const CS_PAGESIZE_4K_LOG2: u8 = 12;
const CS_PAGESIZE_16K_LOG2: u8 = 14;
const CS_PAGE_4K_BYTES: usize = 4096;
const CS_PAGE_16K_BYTES: usize = 16384;
const CS_EXECSEG_MAIN_BINARY: u64 = 0x1;
const CS_EXECSEG_ALLOW_UNSIGNED: u64 = 0x10;
const NXCSPAT2_MAGIC: &[u8; 8] = b"NXCSPAT2";

#[inline]
fn align16(x: u64) -> u64 {
    (x + 15) & !15
}

#[inline]
fn r16k(x: u64) -> u64 {
    (x + PG_ARM64 - 1) & !(PG_ARM64 - 1)
}

fn read_u32_le(b: &[u8], off: usize) -> Result<u32> {
    let sl = b
        .get(off..off + 4)
        .ok_or_else(|| anyhow!("out of bounds u32 at {off:#x}"))?;
    Ok(u32::from_le_bytes(sl.try_into().unwrap()))
}

fn read_u64_le(b: &[u8], off: usize) -> Result<u64> {
    let sl = b
        .get(off..off + 8)
        .ok_or_else(|| anyhow!("out of bounds u64 at {off:#x}"))?;
    Ok(u64::from_le_bytes(sl.try_into().unwrap()))
}

fn segname_str(b: &[u8]) -> &str {
    let end = b.iter().position(|&c| c == 0).unwrap_or(b.len());
    std::str::from_utf8(&b[..end]).unwrap_or("")
}

// ---------- Pure-Rust ASN.1 DER encoder & minimal X.509 DER reader ----------

fn der_len(len: usize) -> Vec<u8> {
    if len < 0x80 {
        vec![len as u8]
    } else if len <= 0xFF {
        vec![0x81, len as u8]
    } else if len <= 0xFFFF {
        vec![0x82, (len >> 8) as u8, len as u8]
    } else if len <= 0xFF_FFFF {
        vec![0x83, (len >> 16) as u8, (len >> 8) as u8, len as u8]
    } else {
        vec![
            0x84,
            (len >> 24) as u8,
            (len >> 16) as u8,
            (len >> 8) as u8,
            len as u8,
        ]
    }
}

fn der_tlv(tag: u8, content: &[u8]) -> Vec<u8> {
    let l = der_len(content.len());
    let mut out = Vec::with_capacity(1 + l.len() + content.len());
    out.push(tag);
    out.extend_from_slice(&l);
    out.extend_from_slice(content);
    out
}

fn der_seq(parts: &[&[u8]]) -> Vec<u8> {
    let total: usize = parts.iter().map(|p| p.len()).sum();
    let mut body = Vec::with_capacity(total);
    for p in parts {
        body.extend_from_slice(p);
    }
    der_tlv(0x30, &body)
}

fn der_set(mut items: Vec<Vec<u8>>) -> Vec<u8> {
    items.sort();
    let total: usize = items.iter().map(|p| p.len()).sum();
    let mut body = Vec::with_capacity(total);
    for p in items {
        body.extend_from_slice(&p);
    }
    der_tlv(0x31, &body)
}

fn der_int_i64(val: i64) -> Vec<u8> {
    let bytes = val.to_be_bytes();
    let mut i = 0;
    if val >= 0 {
        while i < 7 && bytes[i] == 0 && (bytes[i + 1] & 0x80) == 0 {
            i += 1;
        }
    } else {
        while i < 7 && bytes[i] == 0xFF && (bytes[i + 1] & 0x80) != 0 {
            i += 1;
        }
    }
    der_tlv(0x02, &bytes[i..])
}

fn der_bool(v: bool) -> Vec<u8> {
    der_tlv(0x01, &[if v { 0xFF } else { 0x00 }])
}

fn der_null() -> Vec<u8> {
    vec![0x05, 0x00]
}

fn der_utf8(s: &str) -> Vec<u8> {
    der_tlv(0x0C, s.as_bytes())
}

fn der_octet_string(b: &[u8]) -> Vec<u8> {
    der_tlv(0x04, b)
}

fn der_oid(arcs: &[u32]) -> Vec<u8> {
    assert!(arcs.len() >= 2);
    let mut body = Vec::new();
    body.push((arcs[0] * 40 + arcs[1]) as u8);
    for &arc in &arcs[2..] {
        let mut v = arc;
        let mut tmp = [0u8; 5];
        let mut n = 0usize;
        tmp[n] = (v & 0x7F) as u8;
        n += 1;
        v >>= 7;
        while v > 0 {
            tmp[n] = ((v & 0x7F) as u8) | 0x80;
            n += 1;
            v >>= 7;
        }
        for i in (0..n).rev() {
            body.push(tmp[i]);
        }
    }
    der_tlv(0x06, &body)
}

fn der_read_tlv<'a>(data: &'a [u8], pos: usize) -> Result<(u8, &'a [u8], &'a [u8], usize)> {
    let tag = *data
        .get(pos)
        .ok_or_else(|| anyhow!("DER truncated at tag offset {pos}"))?;
    let l0 = *data
        .get(pos + 1)
        .ok_or_else(|| anyhow!("DER truncated at length offset {}", pos + 1))?;
    let (len, hdr_len) = if l0 < 0x80 {
        (l0 as usize, 2usize)
    } else {
        let nbytes = (l0 & 0x7F) as usize;
        if nbytes == 0 || nbytes > 4 {
            bail!("unsupported DER length encoding {l0:#x}");
        }
        let mut len = 0usize;
        for i in 0..nbytes {
            let b = *data
                .get(pos + 2 + i)
                .ok_or_else(|| anyhow!("DER truncated in length"))?;
            len = (len << 8) | (b as usize);
        }
        (len, 2 + nbytes)
    };
    let end = pos
        .checked_add(hdr_len)
        .and_then(|v| v.checked_add(len))
        .ok_or_else(|| anyhow!("DER length overflow"))?;
    if end > data.len() {
        bail!("DER TLV extends past buffer ({end} > {})", data.len());
    }
    Ok((tag, &data[pos..end], &data[pos + hdr_len..end], end))
}

struct X509CertInfo {
    serial_tlv: Vec<u8>,
    issuer_tlv: Vec<u8>,
    team_id: Option<String>,
    common_name: Option<String>,
    not_after_unix: Option<i64>,
    not_after_iso: Option<String>,
}

/// Pure-Rust FIPS 180-4 SHA-1 used for Apple `_CodeSignature/CodeResources` v1 hashes
/// and X.509 certificate SHA-1 fingerprints.
fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(((data.len() + 9 + 63) / 64) * 64);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    let mut w = [0u32; 80];
    for chunk in padded.chunks_exact(64) {
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }

        let mut a = h0;
        let mut b = h1;
        let mut c = h2;
        let mut d = h3;
        let mut e = h4;

        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC_u32),
                _ => (b ^ c ^ d, 0xCA62_C1D6u32),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }

        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

/// Builds Apple's `_CodeSignature/CodeResources` XML plist for a cartridge `.framework` bundle
/// containing `Info.plist` and the main dylib executable, matching `/usr/bin/codesign`.
fn build_framework_code_resources_xml(info_plist_bytes: &[u8]) -> Vec<u8> {
    let info_sha1_b64 = base64_encode(&sha1_digest(info_plist_bytes));
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
<plist version=\"1.0\">\n\
<dict>\n\
\t<key>files</key>\n\
\t<dict>\n\
\t\t<key>Info.plist</key>\n\
\t\t<data>\n\
\t\t{info_sha1_b64}\n\
\t\t</data>\n\
\t</dict>\n\
\t<key>files2</key>\n\
\t<dict/>\n\
\t<key>rules</key>\n\
\t<dict>\n\
\t\t<key>^.*</key>\n\
\t\t<true/>\n\
\t\t<key>^.*\\.lproj/</key>\n\
\t\t<dict>\n\
\t\t\t<key>optional</key>\n\
\t\t\t<true/>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>1000</real>\n\
\t\t</dict>\n\
\t\t<key>^.*\\.lproj/locversion.plist$</key>\n\
\t\t<dict>\n\
\t\t\t<key>omit</key>\n\
\t\t\t<true/>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>1100</real>\n\
\t\t</dict>\n\
\t\t<key>^Base\\.lproj/</key>\n\
\t\t<dict>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>1010</real>\n\
\t\t</dict>\n\
\t\t<key>^version.plist$</key>\n\
\t\t<true/>\n\
\t</dict>\n\
\t<key>rules2</key>\n\
\t<dict>\n\
\t\t<key>.*\\.dSYM($|/)</key>\n\
\t\t<dict>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>11</real>\n\
\t\t</dict>\n\
\t\t<key>^(.*/)?\\.DS_Store$</key>\n\
\t\t<dict>\n\
\t\t\t<key>omit</key>\n\
\t\t\t<true/>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>2000</real>\n\
\t\t</dict>\n\
\t\t<key>^.*</key>\n\
\t\t<true/>\n\
\t\t<key>^.*\\.lproj/</key>\n\
\t\t<dict>\n\
\t\t\t<key>optional</key>\n\
\t\t\t<true/>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>1000</real>\n\
\t\t</dict>\n\
\t\t<key>^.*\\.lproj/locversion.plist$</key>\n\
\t\t<dict>\n\
\t\t\t<key>omit</key>\n\
\t\t\t<true/>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>1100</real>\n\
\t\t</dict>\n\
\t\t<key>^Base\\.lproj/</key>\n\
\t\t<dict>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>1010</real>\n\
\t\t</dict>\n\
\t\t<key>^Info\\.plist$</key>\n\
\t\t<dict>\n\
\t\t\t<key>omit</key>\n\
\t\t\t<true/>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>20</real>\n\
\t\t</dict>\n\
\t\t<key>^PkgInfo$</key>\n\
\t\t<dict>\n\
\t\t\t<key>omit</key>\n\
\t\t\t<true/>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>20</real>\n\
\t\t</dict>\n\
\t\t<key>^embedded\\.provisionprofile$</key>\n\
\t\t<dict>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>20</real>\n\
\t\t</dict>\n\
\t\t<key>^version\\.plist$</key>\n\
\t\t<dict>\n\
\t\t\t<key>weight</key>\n\
\t\t\t<real>20</real>\n\
\t\t</dict>\n\
\t</dict>\n\
</dict>\n\
</plist>\n"
    )
    .into_bytes()
}

fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = year - if month <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = month + if month > 2 { -3 } else { 9 };
    let doy = (153 * m + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn parse_x509_time(tag: u8, bytes: &[u8]) -> Option<(i64, String)> {
    let s = std::str::from_utf8(bytes).ok()?;
    let (year, rest) = match tag {
        0x17 => {
            // UTCTime: YYMMDDHHMMSSZ (RFC 5280: YY >= 50 => 1900 + YY, else 2000 + YY)
            if s.len() < 13 || !s.ends_with('Z') {
                return None;
            }
            let yy: i64 = s.get(0..2)?.parse().ok()?;
            let yr = if yy >= 50 { 1900 + yy } else { 2000 + yy };
            (yr, &s[2..12])
        }
        0x18 => {
            // GeneralizedTime: YYYYMMDDHHMMSSZ
            if s.len() < 15 || !s.ends_with('Z') {
                return None;
            }
            let yyyy: i64 = s.get(0..4)?.parse().ok()?;
            (yyyy, &s[4..14])
        }
        _ => return None,
    };
    let month: i64 = rest.get(0..2)?.parse().ok()?;
    let day: i64 = rest.get(2..4)?.parse().ok()?;
    let hour: i64 = rest.get(4..6)?.parse().ok()?;
    let min: i64 = rest.get(6..8)?.parse().ok()?;
    let sec: i64 = rest.get(8..10)?.parse().ok()?;
    if !(1..=12).contains(&month)
        || !(1..=31).contains(&day)
        || !(0..=23).contains(&hour)
        || !(0..=59).contains(&min)
        || !(0..=60).contains(&sec)
    {
        return None;
    }
    let days = days_from_civil(year, month, day);
    let unix = days * 86_400 + hour * 3600 + min * 60 + sec;
    let iso = format!("{year:04}-{month:02}-{day:02}T{hour:02}:{min:02}:{sec:02}Z");
    Some((unix, iso))
}

fn parse_x509_cert_info(cert_der: &[u8]) -> Result<X509CertInfo> {
    let (tag, _, cert_body, _) = der_read_tlv(cert_der, 0)?;
    if tag != 0x30 {
        bail!("X.509 certificate outer tag is {tag:#x}, expected SEQUENCE");
    }
    let (tbs_tag, _, tbs, _) = der_read_tlv(cert_body, 0)?;
    if tbs_tag != 0x30 {
        bail!("X.509 tbsCertificate tag is {tbs_tag:#x}, expected SEQUENCE");
    }
    let mut pos = 0usize;
    let (first_tag, _, _, next_pos) = der_read_tlv(tbs, pos)?;
    if first_tag == 0xA0 {
        // optional [0] EXPLICIT version
        pos = next_pos;
    }
    let (ser_tag, ser_tlv, _, pos) = der_read_tlv(tbs, pos)?;
    if ser_tag != 0x02 {
        bail!("X.509 serialNumber tag is {ser_tag:#x}, expected INTEGER");
    }
    let (_, _, _, pos) = der_read_tlv(tbs, pos)?; // signature AlgorithmIdentifier
    let (iss_tag, iss_tlv, _, pos) = der_read_tlv(tbs, pos)?;
    if iss_tag != 0x30 {
        bail!("X.509 issuer tag is {iss_tag:#x}, expected SEQUENCE");
    }
    let (val_tag, _, val_body, pos) = der_read_tlv(tbs, pos)?; // validity
    let (not_after_unix, not_after_iso) = if val_tag == 0x30 {
        if let Ok((_, _, _, na_pos)) = der_read_tlv(val_body, 0) {
            if let Ok((na_tag, _, na_bytes, _)) = der_read_tlv(val_body, na_pos) {
                match parse_x509_time(na_tag, na_bytes) {
                    Some((u, iso)) => (Some(u), Some(iso)),
                    None => (None, None),
                }
            } else {
                (None, None)
            }
        } else {
            (None, None)
        }
    } else {
        (None, None)
    };
    let (subj_tag, _, subj_body, _) = der_read_tlv(tbs, pos)?;
    const OID_CN: &[u8] = &[0x06, 0x03, 0x55, 0x04, 0x03]; // 2.5.4.3
    const OID_OU: &[u8] = &[0x06, 0x03, 0x55, 0x04, 0x0B]; // 2.5.4.11
    let (team_id, common_name) = if subj_tag == 0x30 {
        (
            extract_attr_from_name(subj_body, OID_OU),
            extract_attr_from_name(subj_body, OID_CN),
        )
    } else {
        (None, None)
    };
    Ok(X509CertInfo {
        serial_tlv: ser_tlv.to_vec(),
        issuer_tlv: iss_tlv.to_vec(),
        team_id,
        common_name,
        not_after_unix,
        not_after_iso,
    })
}

fn extract_attr_from_name(name_body: &[u8], target_oid: &[u8]) -> Option<String> {
    let mut pos = 0usize;
    while pos < name_body.len() {
        let (rdn_tag, _, rdn_body, next_pos) = der_read_tlv(name_body, pos).ok()?;
        pos = next_pos;
        if rdn_tag != 0x31 {
            continue;
        }
        let mut rp = 0usize;
        while rp < rdn_body.len() {
            let (atv_tag, _, atv_body, next_rp) = der_read_tlv(rdn_body, rp).ok()?;
            rp = next_rp;
            if atv_tag != 0x30 {
                continue;
            }
            let (_, oid_tlv, _, vp) = der_read_tlv(atv_body, 0).ok()?;
            if oid_tlv == target_oid {
                let (_, _, val_bytes, _) = der_read_tlv(atv_body, vp).ok()?;
                if let Ok(s) = std::str::from_utf8(val_bytes) {
                    if !s.is_empty() {
                        return Some(s.to_string());
                    }
                }
            }
        }
    }
    None
}

// ---------- Clean-room XML plist parser + Apple CoreEntitlements DER encoder ----------

#[derive(Debug, Clone)]
enum PlistVal {
    Dict(BTreeMap<String, PlistVal>),
    Array(Vec<PlistVal>),
    Str(String),
    Bool(bool),
    Int(i64),
    Data(Vec<u8>),
}

fn xml_unescape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    let b = s.as_bytes();
    while i < b.len() {
        if b[i] == b'&' {
            if let Some(semi) = s[i..].find(';') {
                let ent = &s[i + 1..i + semi];
                let repl = match ent {
                    "amp" => Some('&'),
                    "lt" => Some('<'),
                    "gt" => Some('>'),
                    "quot" => Some('"'),
                    "apos" => Some('\''),
                    _ if ent.starts_with("#x") || ent.starts_with("#X") => {
                        u32::from_str_radix(&ent[2..], 16)
                            .ok()
                            .and_then(char::from_u32)
                    }
                    _ if ent.starts_with('#') => ent[1..]
                        .parse::<u32>()
                        .ok()
                        .and_then(char::from_u32),
                    _ => None,
                };
                if let Some(c) = repl {
                    out.push(c);
                    i += semi + 1;
                    continue;
                }
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn base64_encode(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((data.len() + 2) / 3) * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn base64_decode(s: &str) -> Result<Vec<u8>> {
    let mut vals = Vec::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_whitespace() {
            continue;
        }
        if b == b'=' {
            vals.push(0xFFu8);
            continue;
        }
        let v = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => bail!("invalid base64 byte {b:#x}"),
        };
        vals.push(v);
    }
    if vals.len() % 4 != 0 {
        bail!("invalid base64 length {}", vals.len());
    }
    let mut out = Vec::with_capacity((vals.len() / 4) * 3);
    for c in vals.chunks_exact(4) {
        let a = c[0] as u32;
        let b = c[1] as u32;
        out.push(((a << 2) | (b >> 4)) as u8);
        if c[2] != 0xFF {
            let d = c[2] as u32;
            out.push((((b & 0xF) << 4) | (d >> 2)) as u8);
            if c[3] != 0xFF {
                out.push((((d & 0x3) << 6) | (c[3] as u32)) as u8);
            }
        }
    }
    Ok(out)
}

struct XmlCursor<'a> {
    s: &'a str,
    pos: usize,
}

impl<'a> XmlCursor<'a> {
    fn new(s: &'a str) -> Self {
        Self { s, pos: 0 }
    }

    fn skip_ws_and_misc(&mut self) {
        loop {
            while let Some(ch) = self.s[self.pos..].chars().next() {
                if ch.is_whitespace() {
                    self.pos += ch.len_utf8();
                } else {
                    break;
                }
            }
            let rem = &self.s[self.pos..];
            if rem.starts_with("<?") {
                if let Some(end) = rem.find("?>") {
                    self.pos += end + 2;
                    continue;
                }
            } else if rem.starts_with("<!--") {
                if let Some(end) = rem.find("-->") {
                    self.pos += end + 3;
                    continue;
                }
            } else if rem.starts_with("<!") {
                if let Some(end) = rem.find('>') {
                    self.pos += end + 1;
                    continue;
                }
            }
            break;
        }
    }

    fn next_tag(&mut self) -> Result<(&'a str, bool, bool)> {
        self.skip_ws_and_misc();
        let rem = &self.s[self.pos..];
        if !rem.starts_with('<') {
            bail!("XML expected '<' near '{}'", &rem[..rem.len().min(32)]);
        }
        let close_gt = rem
            .find('>')
            .ok_or_else(|| anyhow!("XML unclosed '<'"))?;
        let inner = rem[1..close_gt].trim();
        self.pos += close_gt + 1;
        if let Some(name) = inner.strip_prefix('/') {
            Ok((name.trim(), true, false))
        } else if let Some(rest) = inner.strip_suffix('/') {
            let name = rest.split_whitespace().next().unwrap_or("");
            Ok((name, false, true))
        } else {
            let name = inner.split_whitespace().next().unwrap_or("");
            Ok((name, false, false))
        }
    }

    fn read_text_until_close(&mut self, tag_name: &str) -> Result<String> {
        let rem = &self.s[self.pos..];
        let close = format!("</{tag_name}>");
        let idx = rem
            .find(&close)
            .ok_or_else(|| anyhow!("XML missing {close}"))?;
        let text = &rem[..idx];
        self.pos += idx + close.len();
        Ok(xml_unescape(text))
    }

    fn parse_val(&mut self) -> Result<PlistVal> {
        let (tag, is_close, is_self) = self.next_tag()?;
        if is_close {
            bail!("XML unexpected closing tag </{tag}>");
        }
        match tag {
            "true" => {
                if !is_self {
                    let _ = self.read_text_until_close("true")?;
                }
                Ok(PlistVal::Bool(true))
            }
            "false" => {
                if !is_self {
                    let _ = self.read_text_until_close("false")?;
                }
                Ok(PlistVal::Bool(false))
            }
            "string" => {
                if is_self {
                    Ok(PlistVal::Str(String::new()))
                } else {
                    Ok(PlistVal::Str(self.read_text_until_close("string")?))
                }
            }
            "integer" => {
                let t = self.read_text_until_close("integer")?;
                let v = t
                    .trim()
                    .parse::<i64>()
                    .with_context(|| format!("invalid plist integer '{t}'"))?;
                Ok(PlistVal::Int(v))
            }
            "data" => {
                if is_self {
                    Ok(PlistVal::Data(Vec::new()))
                } else {
                    let t = self.read_text_until_close("data")?;
                    Ok(PlistVal::Data(base64_decode(&t)?))
                }
            }
            "array" => {
                let mut items = Vec::new();
                if is_self {
                    return Ok(PlistVal::Array(items));
                }
                loop {
                    self.skip_ws_and_misc();
                    if self.s[self.pos..].starts_with("</array>") {
                        self.pos += "</array>".len();
                        break;
                    }
                    items.push(self.parse_val()?);
                }
                Ok(PlistVal::Array(items))
            }
            "dict" => {
                let mut map = BTreeMap::new();
                if is_self {
                    return Ok(PlistVal::Dict(map));
                }
                loop {
                    self.skip_ws_and_misc();
                    if self.s[self.pos..].starts_with("</dict>") {
                        self.pos += "</dict>".len();
                        break;
                    }
                    let (kt, kc, ks) = self.next_tag()?;
                    if kc || kt != "key" {
                        bail!("XML dict expected <key>, got '{kt}'");
                    }
                    let key = if ks {
                        String::new()
                    } else {
                        self.read_text_until_close("key")?
                    };
                    let val = self.parse_val()?;
                    map.insert(key, val);
                }
                Ok(PlistVal::Dict(map))
            }
            other => bail!("unsupported plist tag <{other}>"),
        }
    }
}

fn parse_entitlements_xml(xml: &str) -> Result<BTreeMap<String, PlistVal>> {
    let mut cur = XmlCursor::new(xml);
    let (tag, is_close, is_self) = cur.next_tag()?;
    if is_close || tag != "plist" || is_self {
        bail!("entitlements XML must have root <plist>");
    }
    match cur.parse_val()? {
        PlistVal::Dict(m) => Ok(m),
        _ => bail!("entitlements XML <plist> root must be <dict>"),
    }
}

fn encode_der_ent_val(v: &PlistVal) -> Vec<u8> {
    match v {
        PlistVal::Bool(b) => der_bool(*b),
        PlistVal::Str(s) => der_utf8(s),
        PlistVal::Int(i) => der_int_i64(*i),
        PlistVal::Data(d) => der_octet_string(d),
        PlistVal::Array(arr) => {
            let mut body = Vec::new();
            for item in arr {
                body.extend_from_slice(&encode_der_ent_val(item));
            }
            der_tlv(0x30, &body)
        }
        PlistVal::Dict(map) => encode_der_ent_dict(map),
    }
}

fn encode_der_ent_dict(map: &BTreeMap<String, PlistVal>) -> Vec<u8> {
    // BTreeMap iterates keys in lexicographic UTF-8 byte order (matching Apple CoreEntitlements).
    let mut body = Vec::new();
    for (k, v) in map {
        let kb = der_utf8(k);
        let vb = encode_der_ent_val(v);
        body.extend_from_slice(&der_seq(&[&kb, &vb]));
    }
    // Constructed Context-Specific [16] = 0x80 | 0x20 | 16 = 0xB0
    der_tlv(0xB0, &body)
}

/// Encodes an entitlements dictionary into Apple's CoreEntitlements DER format:
/// `[APPLICATION 16] { INTEGER 1, [16] { SEQUENCE { UTF8String, Value }... } }`.
fn encode_apple_der_entitlements(map: &BTreeMap<String, PlistVal>) -> Vec<u8> {
    let ver = der_int_i64(1);
    let dict = encode_der_ent_dict(map);
    let mut inner = Vec::with_capacity(ver.len() + dict.len());
    inner.extend_from_slice(&ver);
    inner.extend_from_slice(&dict);
    // Constructed Application [16] = 0x40 | 0x20 | 16 = 0x70
    der_tlv(0x70, &inner)
}

// ---------- Apple Security.framework + CoreFoundation.framework PKCS#12 signer ----------

#[cfg(target_vendor = "apple")]
mod apple_sec {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;

    type CFTypeRef = *const c_void;
    type CFDataRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CFArrayRef = *const c_void;
    type CFErrorRef = *const c_void;
    type SecIdentityRef = *const c_void;
    type SecCertificateRef = *const c_void;
    type SecKeyRef = *const c_void;
    type SecPolicyRef = *const c_void;
    type SecTrustRef = *const c_void;
    type OSStatus = i32;

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;

        fn CFDataCreate(allocator: CFTypeRef, bytes: *const u8, length: isize) -> CFDataRef;
        fn CFDataGetBytePtr(the_data: CFDataRef) -> *const u8;
        fn CFDataGetLength(the_data: CFDataRef) -> isize;
        fn CFStringCreateWithBytes(
            alloc: CFTypeRef,
            bytes: *const u8,
            num_bytes: isize,
            encoding: u32,
            is_external_representation: u8,
        ) -> CFStringRef;
        fn CFStringGetCString(
            the_string: CFStringRef,
            buffer: *mut u8,
            buffer_size: isize,
            encoding: u32,
        ) -> u8;
        fn CFDictionaryCreate(
            allocator: CFTypeRef,
            keys: *const CFTypeRef,
            values: *const CFTypeRef,
            num_values: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFDictionaryRef;
        fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: CFTypeRef) -> CFTypeRef;
        fn CFArrayGetCount(the_array: CFArrayRef) -> isize;
        fn CFArrayGetValueAtIndex(the_array: CFArrayRef, idx: isize) -> CFTypeRef;
        fn CFEqual(cf1: CFTypeRef, cf2: CFTypeRef) -> u8;
        fn CFRelease(cf: CFTypeRef);
        fn CFErrorCopyDescription(err: CFErrorRef) -> CFStringRef;
    }

    #[link(name = "Security", kind = "framework")]
    extern "C" {
        static kSecImportExportPassphrase: CFStringRef;
        static kSecImportItemIdentity: CFStringRef;
        static kSecImportItemCertChain: CFStringRef;
        static kSecAttrKeyType: CFStringRef;
        static kSecAttrKeyTypeRSA: CFStringRef;
        static kSecAttrKeyTypeECSECPrimeRandom: CFStringRef;
        static kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256: CFStringRef;
        static kSecKeyAlgorithmECDSASignatureMessageX962SHA256: CFStringRef;

        fn SecPKCS12Import(
            pkcs12_data: CFDataRef,
            options: CFDictionaryRef,
            items: *mut CFArrayRef,
        ) -> OSStatus;
        fn SecIdentityCopyCertificate(
            identity: SecIdentityRef,
            certificate_ref: *mut SecCertificateRef,
        ) -> OSStatus;
        fn SecIdentityCopyPrivateKey(
            identity: SecIdentityRef,
            private_key_ref: *mut SecKeyRef,
        ) -> OSStatus;
        fn SecCertificateCopyData(certificate: SecCertificateRef) -> CFDataRef;
        fn SecKeyCopyAttributes(key: SecKeyRef) -> CFDictionaryRef;
        fn SecKeyCreateSignature(
            key: SecKeyRef,
            algorithm: CFStringRef,
            data_to_sign: CFDataRef,
            error: *mut CFErrorRef,
        ) -> CFDataRef;
        fn SecPolicyCreateBasicX509() -> SecPolicyRef;
        fn SecTrustCreateWithCertificates(
            certificates: CFTypeRef,
            policies: CFTypeRef,
            trust: *mut SecTrustRef,
        ) -> OSStatus;
        fn SecTrustEvaluateWithError(trust: SecTrustRef, error: *mut CFErrorRef) -> u8;
        fn SecTrustCopyCertificateChain(trust: SecTrustRef) -> CFArrayRef;
    }

    struct CfOwned(CFTypeRef);
    impl Drop for CfOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    fn cf_data_to_vec(data: CFDataRef) -> Vec<u8> {
        let len = unsafe { CFDataGetLength(data) };
        if len <= 0 {
            return Vec::new();
        }
        let p = unsafe { CFDataGetBytePtr(data) };
        unsafe { std::slice::from_raw_parts(p, len as usize) }.to_vec()
    }

    fn cf_error_string(err: CFErrorRef) -> String {
        if err.is_null() {
            return "unknown Security error".to_string();
        }
        let desc = unsafe { CFErrorCopyDescription(err) };
        if desc.is_null() {
            return "unknown Security error".to_string();
        }
        let _guard = CfOwned(desc);
        let mut buf = vec![0u8; 512];
        let ok = unsafe {
            CFStringGetCString(
                desc,
                buf.as_mut_ptr(),
                buf.len() as isize,
                K_CF_STRING_ENCODING_UTF8,
            )
        };
        if ok != 0 {
            let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            String::from_utf8_lossy(&buf[..end]).into_owned()
        } else {
            "Security error (description too long)".to_string()
        }
    }

    #[derive(Clone, Copy, PartialEq, Eq)]
    pub enum KeyKind {
        Rsa,
        Ec,
    }

    pub struct ImportedP12 {
        pub signer_cert_der: Vec<u8>,
        pub cert_chain_der: Vec<Vec<u8>>,
        pub key_kind: KeyKind,
        _items_guard: CfOwned,
        private_key: CfOwned,
    }

    impl ImportedP12 {
        pub fn import(p12_bytes: &[u8], password: &str) -> Result<Self> {
            let cf_p12 = unsafe {
                CFDataCreate(ptr::null(), p12_bytes.as_ptr(), p12_bytes.len() as isize)
            };
            if cf_p12.is_null() {
                bail!("CFDataCreate failed for PKCS#12 buffer");
            }
            let _p12_guard = CfOwned(cf_p12);

            let cf_pw = unsafe {
                CFStringCreateWithBytes(
                    ptr::null(),
                    password.as_ptr(),
                    password.len() as isize,
                    K_CF_STRING_ENCODING_UTF8,
                    0,
                )
            };
            if cf_pw.is_null() {
                bail!("CFStringCreateWithBytes failed for passphrase");
            }
            let _pw_guard = CfOwned(cf_pw);

            let keys = unsafe { [kSecImportExportPassphrase as CFTypeRef] };
            let vals = [cf_pw as CFTypeRef];
            let opts = unsafe {
                CFDictionaryCreate(
                    ptr::null(),
                    keys.as_ptr(),
                    vals.as_ptr(),
                    1,
                    &kCFTypeDictionaryKeyCallBacks as *const c_void,
                    &kCFTypeDictionaryValueCallBacks as *const c_void,
                )
            };
            if opts.is_null() {
                bail!("CFDictionaryCreate failed for SecPKCS12Import options");
            }
            let _opts_guard = CfOwned(opts);

            // Serialize SecPKCS12Import across threads: Apple's Security.framework keychain
            // backend can return OSStatus -26276 under concurrent imports in the same process.
            static PKCS12_IMPORT_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
            let _import_guard = PKCS12_IMPORT_LOCK
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let mut items: CFArrayRef = ptr::null();
            let status = unsafe { SecPKCS12Import(cf_p12, opts, &mut items) };
            drop(_import_guard);
            let items_guard = CfOwned(items);
            if status == -25293 || status == -25264 {
                bail!("Incorrect .p12 certificate password.");
            }
            if status != 0 || items.is_null() {
                bail!("SecPKCS12Import failed with OSStatus {status}");
            }
            let count = unsafe { CFArrayGetCount(items) };
            if count <= 0 {
                bail!("SecPKCS12Import returned no identities");
            }

            let mut found_identity: SecIdentityRef = ptr::null();
            let mut found_dict: CFDictionaryRef = ptr::null();
            for i in 0..count {
                let d = unsafe { CFArrayGetValueAtIndex(items, i) };
                if d.is_null() {
                    continue;
                }
                let id = unsafe { CFDictionaryGetValue(d, kSecImportItemIdentity as CFTypeRef) };
                if !id.is_null() {
                    found_identity = id;
                    found_dict = d;
                    break;
                }
            }
            if found_identity.is_null() {
                bail!("PKCS#12 archive contains no signing identity");
            }

            let mut cert_ref: SecCertificateRef = ptr::null();
            let st_c = unsafe { SecIdentityCopyCertificate(found_identity, &mut cert_ref) };
            if st_c != 0 || cert_ref.is_null() {
                bail!("SecIdentityCopyCertificate failed with OSStatus {st_c}");
            }
            let _cert_guard = CfOwned(cert_ref);

            let cert_data = unsafe { SecCertificateCopyData(cert_ref) };
            if cert_data.is_null() {
                bail!("SecCertificateCopyData returned null");
            }
            let _cd_guard = CfOwned(cert_data);
            let signer_cert_der = cf_data_to_vec(cert_data);

            let mut cert_chain_der = vec![signer_cert_der.clone()];
            let chain_ref =
                unsafe { CFDictionaryGetValue(found_dict, kSecImportItemCertChain as CFTypeRef) };
            if !chain_ref.is_null() {
                let n = unsafe { CFArrayGetCount(chain_ref) };
                for i in 0..n {
                    let c = unsafe { CFArrayGetValueAtIndex(chain_ref, i) };
                    if c.is_null() {
                        continue;
                    }
                    let d = unsafe { SecCertificateCopyData(c) };
                    if !d.is_null() {
                        let _g = CfOwned(d);
                        let der = cf_data_to_vec(d);
                        if !der.is_empty() && !cert_chain_der.iter().any(|x| x == &der) {
                            cert_chain_der.push(der);
                        }
                    }
                }
            }

            // Complete the X.509 certificate chain via OS Security.framework trust evaluation
            // so leaf-only .p12 exports automatically include Apple WWDR Intermediate & Root CA.
            let policy = unsafe { SecPolicyCreateBasicX509() };
            if !policy.is_null() {
                let _policy_guard = CfOwned(policy);
                let certs_input: CFTypeRef = if !chain_ref.is_null() {
                    chain_ref
                } else {
                    cert_ref
                };
                let mut trust: SecTrustRef = ptr::null();
                let st_t = unsafe { SecTrustCreateWithCertificates(certs_input, policy, &mut trust) };
                if st_t == 0 && !trust.is_null() {
                    let _trust_guard = CfOwned(trust);
                    let mut trust_err: CFErrorRef = ptr::null();
                    let _ = unsafe { SecTrustEvaluateWithError(trust, &mut trust_err) };
                    if !trust_err.is_null() {
                        unsafe { CFRelease(trust_err) };
                    }
                    let resolved_chain = unsafe { SecTrustCopyCertificateChain(trust) };
                    if !resolved_chain.is_null() {
                        let _rc_guard = CfOwned(resolved_chain);
                        let rn = unsafe { CFArrayGetCount(resolved_chain) };
                        for i in 0..rn {
                            let c = unsafe { CFArrayGetValueAtIndex(resolved_chain, i) };
                            if c.is_null() {
                                continue;
                            }
                            let d = unsafe { SecCertificateCopyData(c) };
                            if !d.is_null() {
                                let _g = CfOwned(d);
                                let der = cf_data_to_vec(d);
                                if !der.is_empty() && !cert_chain_der.iter().any(|x| x == &der) {
                                    cert_chain_der.push(der);
                                }
                            }
                        }
                    }
                }
            }

            let mut key_ref: SecKeyRef = ptr::null();
            let st_k = unsafe { SecIdentityCopyPrivateKey(found_identity, &mut key_ref) };
            if st_k != 0 || key_ref.is_null() {
                bail!("SecIdentityCopyPrivateKey failed with OSStatus {st_k}");
            }
            let key_guard = CfOwned(key_ref);

            let attrs = unsafe { SecKeyCopyAttributes(key_ref) };
            if attrs.is_null() {
                bail!("SecKeyCopyAttributes returned null");
            }
            let _attrs_guard = CfOwned(attrs);
            let ktype = unsafe { CFDictionaryGetValue(attrs, kSecAttrKeyType as CFTypeRef) };
            let key_kind = if !ktype.is_null()
                && unsafe { CFEqual(ktype, kSecAttrKeyTypeRSA as CFTypeRef) } != 0
            {
                KeyKind::Rsa
            } else if !ktype.is_null()
                && unsafe { CFEqual(ktype, kSecAttrKeyTypeECSECPrimeRandom as CFTypeRef) } != 0
            {
                KeyKind::Ec
            } else {
                bail!("unsupported private key type in PKCS#12 (expected RSA or EC)");
            };

            Ok(Self {
                signer_cert_der,
                cert_chain_der,
                key_kind,
                _items_guard: items_guard,
                private_key: key_guard,
            })
        }

        pub fn sign_sha256_message(&self, message: &[u8]) -> Result<Vec<u8>> {
            let cf_msg =
                unsafe { CFDataCreate(ptr::null(), message.as_ptr(), message.len() as isize) };
            if cf_msg.is_null() {
                bail!("CFDataCreate failed for signing input");
            }
            let _msg_guard = CfOwned(cf_msg);

            let alg = match self.key_kind {
                KeyKind::Rsa => unsafe { kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256 },
                KeyKind::Ec => unsafe { kSecKeyAlgorithmECDSASignatureMessageX962SHA256 },
            };
            let mut err: CFErrorRef = ptr::null();
            let sig = unsafe { SecKeyCreateSignature(self.private_key.0, alg, cf_msg, &mut err) };
            if sig.is_null() {
                let msg = cf_error_string(err);
                if !err.is_null() {
                    unsafe { CFRelease(err) };
                }
                bail!("SecKeyCreateSignature failed: {msg}");
            }
            let _sig_guard = CfOwned(sig);
            Ok(cf_data_to_vec(sig))
        }
    }
}

fn utc_time_now_der() -> Vec<u8> {
    let mut now: libc::time_t = 0;
    unsafe { libc::time(&mut now) };
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::gmtime_r(&now, &mut tm) };
    let yr = (tm.tm_year + 1900) % 100;
    let s = format!(
        "{:02}{:02}{:02}{:02}{:02}{:02}Z",
        yr,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec.min(59)
    );
    der_tlv(0x17, s.as_bytes())
}

#[cfg(target_vendor = "apple")]
fn build_cms_signed_data(
    p12: &apple_sec::ImportedP12,
    cert_info: &X509CertInfo,
    code_directory: &[u8],
) -> Result<Vec<u8>> {
    let cd_hash = Sha256::digest(code_directory);

    // OIDs
    let oid_data = der_oid(&[1, 2, 840, 113549, 1, 7, 1]);
    let oid_signed_data = der_oid(&[1, 2, 840, 113549, 1, 7, 2]);
    let oid_content_type = der_oid(&[1, 2, 840, 113549, 1, 9, 3]);
    let oid_message_digest = der_oid(&[1, 2, 840, 113549, 1, 9, 4]);
    let oid_signing_time = der_oid(&[1, 2, 840, 113549, 1, 9, 5]);
    let oid_sha256 = der_oid(&[2, 16, 840, 1, 101, 3, 4, 2, 1]);
    let oid_apple_cdhashes = der_oid(&[1, 2, 840, 113635, 100, 9, 1]);
    let oid_apple_cdhashes2 = der_oid(&[1, 2, 840, 113635, 100, 9, 2]);

    let sha256_alg = der_seq(&[&oid_sha256, &der_null()]);

    // Signed attributes (must be DER-sorted inside SET OF)
    let attr_ct = der_seq(&[&oid_content_type, &der_set(vec![oid_data.clone()])]);
    let attr_st = der_seq(&[&oid_signing_time, &der_set(vec![utc_time_now_der()])]);
    let attr_md = der_seq(&[
        &oid_message_digest,
        &der_set(vec![der_octet_string(&cd_hash)]),
    ]);

    // 1.2.840.113635.100.9.1: Apple CDHashes XML plist (20-byte truncated SHA-256 CDHash)
    let cdhash20_b64 = base64_encode(&cd_hash[..20]);
    let cdhashes_plist = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
<plist version=\"1.0\">\n\
<dict>\n\
\t<key>cdhashes</key>\n\
\t<array>\n\
\t\t<data>\n\
\t\t{cdhash20_b64}\n\
\t\t</data>\n\
\t</array>\n\
</dict>\n\
</plist>\n"
    );
    let attr_cd1 = der_seq(&[
        &oid_apple_cdhashes,
        &der_set(vec![der_octet_string(cdhashes_plist.as_bytes())]),
    ]);

    // 1.2.840.113635.100.9.2: Apple CDHashes2 (SHA-256 full 32-byte digest)
    let cd2_entry = der_seq(&[&oid_sha256, &der_octet_string(&cd_hash)]);
    let attr_cd2 = der_seq(&[&oid_apple_cdhashes2, &der_set(vec![cd2_entry])]);

    // Build DER-sorted signedAttrs body
    let mut attrs = vec![attr_ct, attr_st, attr_md, attr_cd1, attr_cd2];
    attrs.sort();
    let mut attrs_body = Vec::new();
    for a in &attrs {
        attrs_body.extend_from_slice(a);
    }

    // RFC 5652 Section 5.4: sign EXPLICIT SET (0x31) encoding of signedAttrs
    let signed_attrs_for_sig = der_tlv(0x31, &attrs_body);
    let signature_bytes = p12.sign_sha256_message(&signed_attrs_for_sig)?;

    // In SignerInfo, signedAttrs uses IMPLICIT [0] (0xA0)
    let signed_attrs_implicit = der_tlv(0xA0, &attrs_body);

    let sig_alg = match p12.key_kind {
        apple_sec::KeyKind::Rsa => {
            let oid_rsa_sha256 = der_oid(&[1, 2, 840, 113549, 1, 1, 11]);
            der_seq(&[&oid_rsa_sha256, &der_null()])
        }
        apple_sec::KeyKind::Ec => {
            let oid_ecdsa_sha256 = der_oid(&[1, 2, 840, 10045, 4, 3, 2]);
            der_seq(&[&oid_ecdsa_sha256])
        }
    };

    let sid = der_seq(&[&cert_info.issuer_tlv, &cert_info.serial_tlv]);
    let signer_info = der_seq(&[
        &der_int_i64(1),
        &sid,
        &sha256_alg,
        &signed_attrs_implicit,
        &sig_alg,
        &der_octet_string(&signature_bytes),
    ]);

    let digest_algs = der_set(vec![sha256_alg]);
    let encap_content = der_seq(&[&oid_data]); // detached (no eContent)

    let mut certs_body = Vec::new();
    for c in &p12.cert_chain_der {
        certs_body.extend_from_slice(c);
    }
    let certs_implicit = der_tlv(0xA0, &certs_body);
    let signer_infos = der_set(vec![signer_info]);

    let signed_data = der_seq(&[
        &der_int_i64(1),
        &digest_algs,
        &encap_content,
        &certs_implicit,
        &signer_infos,
    ]);
    let content_explicit = der_tlv(0xA0, &signed_data);
    Ok(der_seq(&[&oid_signed_data, &content_explicit]))
}

// ---------- Apple CodeSignature blob builders ----------

fn make_generic_blob(magic: u32, payload: &[u8]) -> Vec<u8> {
    let total = (8 + payload.len()) as u32;
    let mut out = Vec::with_capacity(total as usize);
    out.extend_from_slice(&magic.to_be_bytes());
    out.extend_from_slice(&total.to_be_bytes());
    out.extend_from_slice(payload);
    out
}

fn make_empty_requirements_blob() -> Vec<u8> {
    let mut out = Vec::with_capacity(12);
    out.extend_from_slice(&CSMAGIC_REQUIREMENTS.to_be_bytes());
    out.extend_from_slice(&12u32.to_be_bytes());
    out.extend_from_slice(&0u32.to_be_bytes()); // count = 0
    out
}

struct CodeDirParams<'a> {
    identifier: &'a str,
    team_id: Option<&'a str>,
    flags: u32,
    page_size_log2: u8,
    code_limit: u64,
    exec_seg_base: u64,
    exec_seg_limit: u64,
    exec_seg_flags: u64,
    special_slots: &'a [[u8; 32]], // ordered [-nSpecialSlots .. -1]
    code_hashes: &'a [[u8; 32]],   // ordered [0 .. nCodeSlots-1]
}

fn build_code_directory(p: &CodeDirParams<'_>) -> Result<Vec<u8>> {
    const HDR_LEN: u32 = 88; // version 0x20400
    let ident_bytes = p.identifier.as_bytes();
    let ident_offset = HDR_LEN;
    let mut cursor = ident_offset + ident_bytes.len() as u32 + 1;

    let team_offset = if let Some(tid) = p.team_id.filter(|s| !s.is_empty()) {
        let off = cursor;
        cursor += tid.len() as u32 + 1;
        off
    } else {
        0
    };

    let n_special = p.special_slots.len() as u32;
    let n_code = p.code_hashes.len() as u32;
    let hash_offset = cursor + n_special * 32;
    let total_len = hash_offset + n_code * 32;

    let (cl32, cl64) = if p.code_limit <= u32::MAX as u64 {
        (p.code_limit as u32, 0u64)
    } else {
        (0u32, p.code_limit)
    };

    let mut out = Vec::with_capacity(total_len as usize);
    out.extend_from_slice(&CSMAGIC_CODEDIRECTORY.to_be_bytes());
    out.extend_from_slice(&total_len.to_be_bytes());
    out.extend_from_slice(&CS_CD_VERSION.to_be_bytes());
    out.extend_from_slice(&p.flags.to_be_bytes());
    out.extend_from_slice(&hash_offset.to_be_bytes());
    out.extend_from_slice(&ident_offset.to_be_bytes());
    out.extend_from_slice(&n_special.to_be_bytes());
    out.extend_from_slice(&n_code.to_be_bytes());
    out.extend_from_slice(&cl32.to_be_bytes());
    out.push(32u8); // hashSize
    out.push(CS_HASHTYPE_SHA256);
    out.push(0u8); // platform
    out.push(p.page_size_log2);
    out.extend_from_slice(&0u32.to_be_bytes()); // spare2
    out.extend_from_slice(&0u32.to_be_bytes()); // scatterOffset
    out.extend_from_slice(&team_offset.to_be_bytes());
    out.extend_from_slice(&0u32.to_be_bytes()); // spare3
    out.extend_from_slice(&cl64.to_be_bytes());
    out.extend_from_slice(&p.exec_seg_base.to_be_bytes());
    out.extend_from_slice(&p.exec_seg_limit.to_be_bytes());
    out.extend_from_slice(&p.exec_seg_flags.to_be_bytes());
    debug_assert_eq!(out.len(), HDR_LEN as usize);

    out.extend_from_slice(ident_bytes);
    out.push(0);
    if let Some(tid) = p.team_id.filter(|s| !s.is_empty()) {
        out.extend_from_slice(tid.as_bytes());
        out.push(0);
    }
    for h in p.special_slots {
        out.extend_from_slice(h);
    }
    for h in p.code_hashes {
        out.extend_from_slice(h);
    }
    debug_assert_eq!(out.len(), total_len as usize);
    Ok(out)
}

fn build_superblob(blobs: &[(u32, &[u8])]) -> Vec<u8> {
    let hdr_len = 12 + blobs.len() * 8;
    let total_len: usize = hdr_len + blobs.iter().map(|(_, b)| b.len()).sum::<usize>();
    let mut out = Vec::with_capacity(total_len);
    out.extend_from_slice(&CSMAGIC_EMBEDDED_SIGNATURE.to_be_bytes());
    out.extend_from_slice(&(total_len as u32).to_be_bytes());
    out.extend_from_slice(&(blobs.len() as u32).to_be_bytes());

    let mut off = hdr_len as u32;
    for &(slot, data) in blobs {
        out.extend_from_slice(&slot.to_be_bytes());
        out.extend_from_slice(&off.to_be_bytes());
        off += data.len() as u32;
    }
    for &(_, data) in blobs {
        out.extend_from_slice(data);
    }
    out
}

fn hash_file_pages_with_overlay(
    f: &File,
    file_len: u64,
    code_limit: u64,
    page_bytes: usize,
    mh: &[u8],
    cmds: &[u8],
) -> Result<Vec<[u8; 32]>> {
    let n_slots = ((code_limit + page_bytes as u64 - 1) / page_bytes as u64) as usize;
    let mut hashes = Vec::with_capacity(n_slots);
    let chunk_pages = ((1usize << 20) / page_bytes).max(1); // ~1 MiB streaming buffer
    let mut buf = vec![0u8; chunk_pages * page_bytes];
    let mut off = 0u64;
    while off < code_limit {
        let want = (code_limit - off).min(buf.len() as u64) as usize;
        let file_avail = file_len.saturating_sub(off).min(want as u64) as usize;
        let mut got = 0usize;
        while got < file_avail {
            let n = f.read_at(&mut buf[got..file_avail], off + got as u64)?;
            if n == 0 {
                bail!("unexpected EOF hashing Mach-O at {:#x}", off + got as u64);
            }
            got += n;
        }
        if want > file_avail {
            buf[file_avail..want].fill(0);
        }
        // Overlay the pending modified mach_header_64 and load commands in memory so the
        // on-disk file is untouched if CMS signing or datasize verification fails.
        for (ov_off, ov_bytes) in [(0u64, mh), (32u64, cmds)] {
            let ov_end = ov_off + ov_bytes.len() as u64;
            let lo = off.max(ov_off);
            let hi = (off + want as u64).min(ov_end);
            if lo < hi {
                let dst = (lo - off) as usize;
                let src = (lo - ov_off) as usize;
                let len = (hi - lo) as usize;
                buf[dst..dst + len].copy_from_slice(&ov_bytes[src..src + len]);
            }
        }
        let mut p = 0usize;
        while p < want {
            let end = (p + page_bytes).min(want);
            let d = Sha256::digest(&buf[p..end]);
            let mut h = [0u8; 32];
            h.copy_from_slice(&d);
            hashes.push(h);
            p = end;
        }
        off += want as u64;
    }
    Ok(hashes)
}

/// Validates a PKCS#12 (`.p12`) signing identity with its passphrase and writes structured
/// certificate metadata (`common_name`, `team_id`, `sha1`, `expires_unix`, `expires_iso`,
/// `is_expired`, `cert_chain_count`) to `out_json_path`.
pub fn inspect_p12_identity_to_json(
    p12_bytes: &[u8],
    password: &str,
    out_json_path: &Path,
) -> Result<()> {
    if p12_bytes.is_empty() {
        bail!("PKCS#12 certificate data is empty.");
    }
    #[cfg(target_vendor = "apple")]
    {
        let imported = apple_sec::ImportedP12::import(p12_bytes, password)?;
        let cert_info = parse_x509_cert_info(&imported.signer_cert_der)?;
        let sha1 = sha1_digest(&imported.signer_cert_der);
        let sha1_hex: String = sha1.iter().map(|b| format!("{b:02X}")).collect();
        let now_unix = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        let expires_unix = cert_info.not_after_unix.unwrap_or(0);
        let is_expired = cert_info
            .not_after_unix
            .map(|exp| exp <= now_unix)
            .unwrap_or(false);
        let doc = serde_json::json!({
            "common_name": cert_info.common_name.unwrap_or_default(),
            "team_id": cert_info.team_id.unwrap_or_default(),
            "sha1": sha1_hex,
            "expires_unix": expires_unix,
            "expires_iso": cert_info.not_after_iso.unwrap_or_default(),
            "is_expired": is_expired,
            "cert_chain_count": imported.cert_chain_der.len(),
        });
        if let Some(parent) = out_json_path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        std::fs::write(out_json_path, serde_json::to_vec_pretty(&doc)?)
            .with_context(|| format!("write {}", out_json_path.display()))?;
        Ok(())
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        let _ = (password, out_json_path);
        bail!("PKCS#12 inspection requires Apple Security.framework");
    }
}

/// Signs a 64-bit Mach-O executable or dylib with `LC_CODE_SIGNATURE`, publishing via a fresh
/// sibling file + atomic `rename()` so XNU allocates a clean vnode without stale `CS_INVALID` cache.
/// - `p12_bytes = None` (or empty): writes an ad-hoc signature (`CS_ADHOC`).
/// - `p12_bytes = Some(...)`: imports PKCS#12 via Apple `Security.framework` and writes
///   a detached RFC 5652 CMS `SignedData` signature over the CodeDirectory.
/// - When `macho_path` resides inside a `.framework` bundle containing `Info.plist`, seals both
///   `Info.plist` (special slot `-1`) and `_CodeSignature/CodeResources` (special slot `-3`) and
///   atomically writes `_CodeSignature/CodeResources` so Apple's bundle verifier passes cleanly.
pub fn sign_macho_in_place(
    macho_path: &Path,
    p12_bytes: Option<&[u8]>,
    p12_password: &str,
    entitlements_xml: Option<&str>,
    bundle_id: &str,
) -> Result<()> {
    let parent = macho_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let fname = macho_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("macho");
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = parent.join(format!(".{fname}.cms.{}.{nanos}", std::process::id()));

    // Detect .framework bundle sealing when parent directory ends with ".framework" and has Info.plist.
    let is_framework_dir = parent
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| s.ends_with(".framework"))
        .unwrap_or(false);
    let info_plist_path = parent.join("Info.plist");
    let bundle_seal: Option<(Vec<u8>, Vec<u8>)> = if is_framework_dir && info_plist_path.is_file() {
        let info_bytes = std::fs::read(&info_plist_path)
            .with_context(|| format!("read {}", info_plist_path.display()))?;
        let code_res_bytes = build_framework_code_resources_xml(&info_bytes);
        Some((info_bytes, code_res_bytes))
    } else {
        None
    };

    struct TempGuard(std::path::PathBuf, bool);
    impl Drop for TempGuard {
        fn drop(&mut self) {
            if self.1 {
                let _ = std::fs::remove_file(&self.0);
            }
        }
    }
    let mut guard = TempGuard(tmp_path.clone(), true);

    std::fs::copy(macho_path, &tmp_path).with_context(|| {
        format!(
            "stage {} -> {} for fresh-inode signing",
            macho_path.display(),
            tmp_path.display()
        )
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o755));
    }

    let effective_ident = if !bundle_id.is_empty() {
        bundle_id
    } else {
        fname
    };
    let seal_ref = bundle_seal
        .as_ref()
        .map(|(ip, cr)| (ip.as_slice(), cr.as_slice()));
    sign_macho_file(
        &tmp_path,
        p12_bytes,
        p12_password,
        entitlements_xml,
        effective_ident,
        seal_ref,
    )?;

    std::fs::rename(&tmp_path, macho_path).with_context(|| {
        format!(
            "commit signed Mach-O {} -> {}",
            tmp_path.display(),
            macho_path.display()
        )
    })?;
    guard.1 = false;

    if let Some((_, code_res_bytes)) = bundle_seal {
        let code_sig_dir = parent.join("_CodeSignature");
        std::fs::create_dir_all(&code_sig_dir)
            .with_context(|| format!("create {}", code_sig_dir.display()))?;
        let cr_tmp = code_sig_dir.join(format!(".CodeResources.{}.{nanos}", std::process::id()));
        let cr_dst = code_sig_dir.join("CodeResources");
        std::fs::write(&cr_tmp, &code_res_bytes)
            .with_context(|| format!("write {}", cr_tmp.display()))?;
        std::fs::rename(&cr_tmp, &cr_dst).with_context(|| {
            format!("commit {} -> {}", cr_tmp.display(), cr_dst.display())
        })?;
    }
    Ok(())
}

fn sign_macho_file(
    macho_path: &Path,
    p12_bytes: Option<&[u8]>,
    p12_password: &str,
    entitlements_xml: Option<&str>,
    bundle_id: &str,
    bundle_seal: Option<(&[u8], &[u8])>,
) -> Result<()> {
    let mut f = OpenOptions::new()
        .read(true)
        .write(true)
        .open(macho_path)
        .with_context(|| format!("open {}", macho_path.display()))?;
    let file_len = f.metadata()?.len();
    if file_len < 32 {
        bail!("{}: file too small for mach_header_64", macho_path.display());
    }

    let mut mh = [0u8; 32];
    f.read_exact_at(&mut mh, 0)?;
    let magic = read_u32_le(&mh, 0)?;
    if magic != MH_MAGIC_64 {
        bail!(
            "{}: expected MH_MAGIC_64 (0xfeedfacf), got {magic:#x}",
            macho_path.display()
        );
    }
    let cputype = read_u32_le(&mh, 4)?;
    let (page_size_log2, page_bytes) = if cputype == CPU_TYPE_ARM64 {
        (CS_PAGESIZE_16K_LOG2, CS_PAGE_16K_BYTES)
    } else {
        (CS_PAGESIZE_4K_LOG2, CS_PAGE_4K_BYTES)
    };
    let filetype = read_u32_le(&mh, 12)?;
    let mut ncmds = read_u32_le(&mh, 16)?;
    let mut sizeofcmds = read_u32_le(&mh, 20)?;
    if 32u64 + sizeofcmds as u64 > file_len {
        bail!("{}: load commands extend past EOF", macho_path.display());
    }

    let mut cmds = vec![0u8; sizeofcmds as usize];
    f.read_exact_at(&mut cmds, 32)?;

    let mut text_fileoff = 0u64;
    let mut text_filesize = 0u64;
    let mut found_text = false;

    let mut linkedit_cmd_off: Option<usize> = None;
    let mut linkedit_fileoff = 0u64;
    let mut linkedit_filesize = 0u64;

    let mut codesig_cmd_off: Option<usize> = None;
    let mut existing_sig_off = 0u64;

    let mut min_sect_off = u64::MAX;

    let mut pos = 0usize;
    for _ in 0..ncmds {
        if pos + 8 > cmds.len() {
            bail!("{}: truncated load command", macho_path.display());
        }
        let cmd = read_u32_le(&cmds, pos)?;
        let cmdsize = read_u32_le(&cmds, pos + 4)? as usize;
        if cmdsize < 8 || pos + cmdsize > cmds.len() {
            bail!("{}: invalid load command size {cmdsize}", macho_path.display());
        }
        if cmd == LC_SEGMENT_64 && cmdsize >= 72 {
            let name = segname_str(&cmds[pos + 8..pos + 24]);
            let foff = read_u64_le(&cmds, pos + 40)?;
            let fsz = read_u64_le(&cmds, pos + 48)?;
            let nsects = read_u32_le(&cmds, pos + 64)? as usize;
            if name == "__TEXT" {
                text_fileoff = foff;
                text_filesize = fsz;
                found_text = true;
            } else if name == "__LINKEDIT" {
                linkedit_cmd_off = Some(pos);
                linkedit_fileoff = foff;
                linkedit_filesize = fsz;
            }
            for s in 0..nsects {
                let soff_field = pos + 72 + s * 80 + 48;
                if soff_field + 4 <= pos + cmdsize {
                    let so = read_u32_le(&cmds, soff_field)? as u64;
                    if so > 0 && so < min_sect_off {
                        min_sect_off = so;
                    }
                }
            }
        } else if cmd == LC_CODE_SIGNATURE && cmdsize >= 16 {
            codesig_cmd_off = Some(pos);
            existing_sig_off = read_u32_le(&cmds, pos + 8)? as u64;
        }
        pos += cmdsize;
    }

    if !found_text {
        bail!("{}: missing __TEXT segment", macho_path.display());
    }
    let linkedit_pos =
        linkedit_cmd_off.ok_or_else(|| anyhow!("{}: missing __LINKEDIT segment", macho_path.display()))?;

    let sig_offset: u64 = if codesig_cmd_off.is_some() {
        if existing_sig_off < linkedit_fileoff || existing_sig_off > file_len {
            bail!(
                "{}: existing LC_CODE_SIGNATURE offset {existing_sig_off:#x} out of __LINKEDIT",
                macho_path.display()
            );
        }
        align16(existing_sig_off)
    } else {
        let needed_hdr = 32u64 + sizeofcmds as u64 + 16;
        if needed_hdr > min_sect_off {
            bail!(
                "{}: insufficient Mach-O header padding for LC_CODE_SIGNATURE (need {needed_hdr:#x}, first section at {min_sect_off:#x})",
                macho_path.display()
            );
        }
        let new_cmd_pos = cmds.len();
        cmds.extend_from_slice(&LC_CODE_SIGNATURE.to_le_bytes());
        cmds.extend_from_slice(&16u32.to_le_bytes());
        cmds.extend_from_slice(&0u32.to_le_bytes());
        cmds.extend_from_slice(&0u32.to_le_bytes());
        codesig_cmd_off = Some(new_cmd_pos);
        ncmds += 1;
        sizeofcmds += 16;
        align16(file_len.max(linkedit_fileoff + linkedit_filesize))
    };

    if sig_offset > u32::MAX as u64 {
        bail!("{}: signature offset {sig_offset:#x} exceeds u32::MAX", macho_path.display());
    }

    // Prepare requirements & optional entitlements (XML + Apple DER)
    let req_blob = make_empty_requirements_blob();
    let ent_trimmed = entitlements_xml.map(str::trim).filter(|s| !s.is_empty());
    let (xml_ent_blob, der_ent_blob, get_task_allow) = if let Some(xml) = ent_trimmed {
        let dict = parse_entitlements_xml(xml)?;
        let gta = matches!(dict.get("get-task-allow"), Some(PlistVal::Bool(true)));
        let der = encode_apple_der_entitlements(&dict);
        (
            Some(make_generic_blob(CSMAGIC_EMBEDDED_ENTITLEMENTS, xml.as_bytes())),
            Some(make_generic_blob(CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, &der)),
            gta,
        )
    } else {
        (None, None, false)
    };

    // Build special slots: slot -k lives at index (nSpecialSlots - k)
    let special_slots: Vec<[u8; 32]> = if let (Some(xb), Some(db)) = (&xml_ent_blob, &der_ent_blob) {
        let mut slots = vec![[0u8; 32]; 7];
        // index 0 => slot -7 (DER entitlements)
        slots[0].copy_from_slice(&Sha256::digest(db));
        // index 2 => slot -5 (XML entitlements)
        slots[2].copy_from_slice(&Sha256::digest(xb));
        if let Some((info_plist, code_res)) = bundle_seal {
            // index 4 => slot -3 (Resource directory / _CodeSignature/CodeResources)
            slots[4].copy_from_slice(&Sha256::digest(code_res));
            // index 6 => slot -1 (Info.plist)
            slots[6].copy_from_slice(&Sha256::digest(info_plist));
        }
        // index 5 => slot -2 (Requirements)
        slots[5].copy_from_slice(&Sha256::digest(&req_blob));
        slots
    } else if let Some((info_plist, code_res)) = bundle_seal {
        let mut slots = vec![[0u8; 32]; 3];
        // index 0 => slot -3 (Resource directory / _CodeSignature/CodeResources)
        slots[0].copy_from_slice(&Sha256::digest(code_res));
        // index 1 => slot -2 (Requirements)
        slots[1].copy_from_slice(&Sha256::digest(&req_blob));
        // index 2 => slot -1 (Info.plist)
        slots[2].copy_from_slice(&Sha256::digest(info_plist));
        slots
    } else {
        let mut slots = vec![[0u8; 32]; 2];
        // index 0 => slot -2 (Requirements)
        slots[0].copy_from_slice(&Sha256::digest(&req_blob));
        slots
    };

    let exec_seg_flags = if filetype == MH_EXECUTE {
        CS_EXECSEG_MAIN_BINARY | if get_task_allow { CS_EXECSEG_ALLOW_UNSIGNED } else { 0 }
    } else {
        0
    };

    let ident = if !bundle_id.is_empty() {
        bundle_id.to_string()
    } else {
        macho_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("nx18")
            .to_string()
    };

    let n_code_slots = ((sig_offset + page_bytes as u64 - 1) / page_bytes as u64) as usize;

    // Import PKCS#12 if provided
    #[cfg(target_vendor = "apple")]
    let cms_ctx = match p12_bytes.filter(|b| !b.is_empty()) {
        Some(raw_p12) => {
            let imported = apple_sec::ImportedP12::import(raw_p12, p12_password)?;
            let cert_info = parse_x509_cert_info(&imported.signer_cert_der)?;
            Some((imported, cert_info))
        }
        None => None,
    };
    #[cfg(not(target_vendor = "apple"))]
    let cms_ctx: Option<()> = {
        if p12_bytes.map(|b| !b.is_empty()).unwrap_or(false) {
            bail!("PKCS#12 CMS signing requires Apple Security.framework");
        }
        None
    };

    let (cd_flags, team_id): (u32, Option<&str>) = {
        #[cfg(target_vendor = "apple")]
        if let Some((_, ref ci)) = cms_ctx {
            (0u32, ci.team_id.as_deref())
        } else {
            (CS_ADHOC, None)
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            (CS_ADHOC, None)
        }
    };

    // Determine exact/reserved datasize BEFORE hashing page 0 (which contains LC_CODE_SIGNATURE & __LINKEDIT)
    let dummy_hashes = vec![[0u8; 32]; n_code_slots];
    let dummy_cd = build_code_directory(&CodeDirParams {
        identifier: &ident,
        team_id,
        flags: cd_flags,
        page_size_log2,
        code_limit: sig_offset,
        exec_seg_base: text_fileoff,
        exec_seg_limit: text_filesize,
        exec_seg_flags,
        special_slots: &special_slots,
        code_hashes: &dummy_hashes,
    })?;

    let (est_cms_wrapper_len, extra_pad) = {
        #[cfg(target_vendor = "apple")]
        if let Some((ref imp, ref ci)) = cms_ctx {
            let trial_cms = build_cms_signed_data(imp, ci, &dummy_cd)?;
            // ECDSA DER signatures can vary by +/- 2 bytes depending on r/s leading zero bits
            let pad = if imp.key_kind == apple_sec::KeyKind::Ec {
                16usize
            } else {
                0usize
            };
            (8 + trial_cms.len(), pad)
        } else {
            (8usize, 0usize)
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            (8usize, 0usize)
        }
    };

    let dummy_wrapper = vec![0u8; est_cms_wrapper_len];
    let mut dummy_slots: Vec<(u32, &[u8])> = vec![
        (CSSLOT_CODEDIRECTORY, &dummy_cd),
        (CSSLOT_REQUIREMENTS, &req_blob),
    ];
    if let (Some(xb), Some(db)) = (&xml_ent_blob, &der_ent_blob) {
        dummy_slots.push((CSSLOT_ENTITLEMENTS, xb));
        dummy_slots.push((CSSLOT_DER_ENTITLEMENTS, db));
    }
    dummy_slots.push((CSSLOT_SIGNATURESLOT, &dummy_wrapper));
    let est_super_len = build_superblob(&dummy_slots).len();
    let datasize = if extra_pad > 0 {
        align16((est_super_len + extra_pad) as u64) as usize
    } else {
        est_super_len
    };

    // Prepare modified Mach-O header, __LINKEDIT, and LC_CODE_SIGNATURE in memory first.
    let new_file_len = sig_offset + datasize as u64;
    let new_linkedit_filesize = new_file_len - linkedit_fileoff;
    let new_linkedit_vmsize = r16k(new_linkedit_filesize.max(1));

    mh[16..20].copy_from_slice(&ncmds.to_le_bytes());
    mh[20..24].copy_from_slice(&sizeofcmds.to_le_bytes());
    cmds[linkedit_pos + 32..linkedit_pos + 40].copy_from_slice(&new_linkedit_vmsize.to_le_bytes());
    cmds[linkedit_pos + 48..linkedit_pos + 56].copy_from_slice(&new_linkedit_filesize.to_le_bytes());
    let cs_pos = codesig_cmd_off.ok_or_else(|| anyhow!("missing LC_CODE_SIGNATURE slot"))?;
    cmds[cs_pos + 8..cs_pos + 12].copy_from_slice(&(sig_offset as u32).to_le_bytes());
    cmds[cs_pos + 12..cs_pos + 16].copy_from_slice(&(datasize as u32).to_le_bytes());

    // Hash every page of [0 .. sig_offset) against the pending header overlay BEFORE writing.
    let code_hashes =
        hash_file_pages_with_overlay(&f, file_len, sig_offset, page_bytes, &mh, &cmds)?;
    let code_directory = build_code_directory(&CodeDirParams {
        identifier: &ident,
        team_id,
        flags: cd_flags,
        page_size_log2,
        code_limit: sig_offset,
        exec_seg_base: text_fileoff,
        exec_seg_limit: text_filesize,
        exec_seg_flags,
        special_slots: &special_slots,
        code_hashes: &code_hashes,
    })?;

    // Build CMS BlobWrapper (or empty ad-hoc BlobWrapper)
    let sig_blob = {
        #[cfg(target_vendor = "apple")]
        if let Some((ref imp, ref ci)) = cms_ctx {
            let cms_der = build_cms_signed_data(imp, ci, &code_directory)?;
            make_generic_blob(CSMAGIC_BLOBWRAPPER, &cms_der)
        } else {
            make_generic_blob(CSMAGIC_BLOBWRAPPER, &[])
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            make_generic_blob(CSMAGIC_BLOBWRAPPER, &[])
        }
    };

    let mut final_slots: Vec<(u32, &[u8])> = vec![
        (CSSLOT_CODEDIRECTORY, &code_directory),
        (CSSLOT_REQUIREMENTS, &req_blob),
    ];
    if let (Some(xb), Some(db)) = (&xml_ent_blob, &der_ent_blob) {
        final_slots.push((CSSLOT_ENTITLEMENTS, xb));
        final_slots.push((CSSLOT_DER_ENTITLEMENTS, db));
    }
    final_slots.push((CSSLOT_SIGNATURESLOT, &sig_blob));
    let mut superblob = build_superblob(&final_slots);
    if superblob.len() > datasize {
        bail!(
            "CMS SuperBlob grew past reserved datasize ({} > {datasize})",
            superblob.len()
        );
    }
    if superblob.len() < datasize {
        superblob.resize(datasize, 0);
    }

    // Only commit writes to disk once the final CMS signature and SuperBlob have succeeded.
    f.seek(SeekFrom::Start(0))?;
    f.write_all(&mh)?;
    f.write_all(&cmds)?;
    if sig_offset > file_len {
        f.seek(SeekFrom::Start(file_len))?;
        let pad = vec![0u8; (sig_offset - file_len) as usize];
        f.write_all(&pad)?;
    }
    f.seek(SeekFrom::Start(sig_offset))?;
    f.write_all(&superblob)?;
    f.set_len(new_file_len)?;
    f.flush()?;
    f.sync_all()?;
    Ok(())
}

// ---------- NXCSPAT2 Public Detached Signature Delta Codec & Pre-Commit Verifier ----------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NxcsMetadata {
    pub team_id: String,
    pub authority: String,
    pub lc_uuid: String,
    pub signed_sha256: String,
    pub cdhash: String,
    pub expires_unix: i64,
    pub signed_mode: String,
    pub signed_size: u64,
    pub patch_size: u64,
}

#[derive(Debug, Clone, Default)]
pub struct NxcsVerifySpec<'a> {
    pub expected_team_id: Option<&'a str>,
    pub expected_lc_uuid: Option<&'a str>,
    pub expected_signed_sha256: Option<&'a str>,
}

fn read_u32_be(b: &[u8], off: usize) -> Result<u32> {
    let sl = b
        .get(off..off + 4)
        .ok_or_else(|| anyhow!("out of bounds big-endian u32 at {off:#x}"))?;
    Ok(u32::from_be_bytes(sl.try_into().unwrap()))
}

fn read_u64_be(b: &[u8], off: usize) -> Result<u64> {
    let sl = b
        .get(off..off + 8)
        .ok_or_else(|| anyhow!("out of bounds big-endian u64 at {off:#x}"))?;
    Ok(u64::from_be_bytes(sl.try_into().unwrap()))
}

fn format_uuid_upper(bytes: &[u8; 16]) -> String {
    format!(
        "{:02X}{:02X}{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}",
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5],
        bytes[6], bytes[7],
        bytes[8], bytes[9],
        bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    )
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

struct MachoLayout {
    min_sect_off: u64,
    linkedit_fileoff: u64,
    lc_uuid: Option<String>,
    codesig: Option<(u64, u64)>,
}

fn parse_macho_header_slice(buf: &[u8]) -> Result<MachoLayout> {
    if buf.len() < 32 {
        bail!("Mach-O buffer too small ({} bytes)", buf.len());
    }
    let magic = read_u32_le(buf, 0)?;
    if magic != MH_MAGIC_64 {
        bail!("expected MH_MAGIC_64 (0xfeedfacf), got {magic:#x}");
    }
    let ncmds = read_u32_le(buf, 16)?;
    let sizeofcmds = read_u32_le(buf, 20)? as usize;
    if 32 + sizeofcmds > buf.len() {
        bail!("Mach-O load commands extend past buffer");
    }
    let cmds = &buf[32..32 + sizeofcmds];
    let mut min_sect_off = u64::MAX;
    let mut linkedit_fileoff: Option<u64> = None;
    let mut lc_uuid: Option<String> = None;
    let mut codesig: Option<(u64, u64)> = None;

    let mut pos = 0usize;
    for _ in 0..ncmds {
        if pos + 8 > cmds.len() {
            bail!("truncated Mach-O load command");
        }
        let cmd = read_u32_le(cmds, pos)?;
        let cmdsize = read_u32_le(cmds, pos + 4)? as usize;
        if cmdsize < 8 || pos + cmdsize > cmds.len() {
            bail!("invalid Mach-O load command size {cmdsize}");
        }
        if cmd == LC_SEGMENT_64 && cmdsize >= 72 {
            let name = segname_str(&cmds[pos + 8..pos + 24]);
            let foff = read_u64_le(cmds, pos + 40)?;
            let nsects = read_u32_le(cmds, pos + 64)? as usize;
            if name == "__LINKEDIT" {
                linkedit_fileoff = Some(foff);
            }
            for s in 0..nsects {
                let soff_field = pos + 72 + s * 80 + 48;
                if soff_field + 4 <= pos + cmdsize {
                    let so = read_u32_le(cmds, soff_field)? as u64;
                    if so > 0 && so < min_sect_off {
                        min_sect_off = so;
                    }
                }
            }
        } else if cmd == LC_UUID && cmdsize >= 24 {
            let mut u = [0u8; 16];
            u.copy_from_slice(&cmds[pos + 8..pos + 24]);
            lc_uuid = Some(format_uuid_upper(&u));
        } else if cmd == LC_CODE_SIGNATURE && cmdsize >= 16 {
            let doff = read_u32_le(cmds, pos + 8)? as u64;
            let dsz = read_u32_le(cmds, pos + 12)? as u64;
            codesig = Some((doff, dsz));
        }
        pos += cmdsize;
    }

    let linkedit_fileoff =
        linkedit_fileoff.ok_or_else(|| anyhow!("Mach-O missing __LINKEDIT segment"))?;
    if min_sect_off == u64::MAX {
        bail!("Mach-O missing non-zero section file offset");
    }
    Ok(MachoLayout {
        min_sect_off,
        linkedit_fileoff,
        lc_uuid,
        codesig,
    })
}

fn parse_macho_header_file(f: &File, file_len: u64) -> Result<MachoLayout> {
    if file_len < 32 {
        bail!("Mach-O file too small ({file_len} bytes)");
    }
    let mut mh = [0u8; 32];
    f.read_exact_at(&mut mh, 0)?;
    let sizeofcmds = read_u32_le(&mh, 20)? as usize;
    let total = 32usize
        .checked_add(sizeofcmds)
        .ok_or_else(|| anyhow!("Mach-O header size overflow"))?;
    if total as u64 > file_len || total > (16 << 20) {
        bail!("Mach-O load commands out of bounds ({total} vs {file_len})");
    }
    let mut hdr = vec![0u8; total];
    f.read_exact_at(&mut hdr, 0)?;
    parse_macho_header_slice(&hdr)
}

fn resolve_framework_binary(fw_dir: &Path) -> Result<std::path::PathBuf> {
    if !fw_dir.is_dir() {
        bail!("framework directory not found: {}", fw_dir.display());
    }
    let info_plist = fw_dir.join("Info.plist");
    if info_plist.is_file() {
        if let Ok(xml) = std::fs::read_to_string(&info_plist) {
            if let Ok(dict) = parse_entitlements_xml(&xml) {
                if let Some(PlistVal::Str(exec)) = dict.get("CFBundleExecutable") {
                    if !exec.is_empty() && !exec.contains('/') && !exec.contains("..") {
                        let cand = fw_dir.join(exec);
                        if cand.is_file() {
                            return Ok(cand);
                        }
                    }
                }
            }
        }
    }
    let stem = fw_dir
        .file_name()
        .and_then(|s| s.to_str())
        .and_then(|s| s.strip_suffix(".framework"))
        .ok_or_else(|| anyhow!("cannot infer executable name from {}", fw_dir.display()))?;
    let cand = fw_dir.join(stem);
    if !cand.is_file() {
        bail!("framework binary not found: {}", cand.display());
    }
    Ok(cand)
}

fn parse_superblob_entries<'a>(superblob: &'a [u8]) -> Result<Vec<(u32, &'a [u8])>> {
    if superblob.len() < 12 {
        bail!("CodeSignature SuperBlob truncated");
    }
    let magic = read_u32_be(superblob, 0)?;
    if magic != CSMAGIC_EMBEDDED_SIGNATURE {
        bail!("invalid CodeSignature SuperBlob magic {magic:#x}");
    }
    let total_len = read_u32_be(superblob, 4)? as usize;
    let count = read_u32_be(superblob, 8)? as usize;
    if total_len > superblob.len() || count > 64 || 12 + count * 8 > total_len {
        bail!("malformed CodeSignature SuperBlob header (len={total_len}, count={count})");
    }
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let slot = read_u32_be(superblob, 12 + i * 8)?;
        let off = read_u32_be(superblob, 16 + i * 8)? as usize;
        if off + 8 > total_len {
            bail!("CodeSignature slot {slot:#x} offset {off:#x} out of bounds");
        }
        let blen = read_u32_be(superblob, off + 4)? as usize;
        if blen < 8 || off + blen > total_len {
            bail!("CodeSignature slot {slot:#x} length {blen:#x} out of bounds");
        }
        out.push((slot, &superblob[off..off + blen]));
    }
    Ok(out)
}

struct ParsedCodeDir<'a> {
    flags: u32,
    team_id: Option<String>,
    hash_offset: usize,
    n_special_slots: usize,
    n_code_slots: usize,
    code_limit: u64,
    hash_size: usize,
    hash_type: u8,
    page_bytes: usize,
    raw: &'a [u8],
}

fn parse_code_directory<'a>(cd: &'a [u8]) -> Result<ParsedCodeDir<'a>> {
    if cd.len() < 44 {
        bail!("CodeDirectory truncated ({} bytes)", cd.len());
    }
    let magic = read_u32_be(cd, 0)?;
    if magic != CSMAGIC_CODEDIRECTORY {
        bail!("invalid CodeDirectory magic {magic:#x}");
    }
    let length = read_u32_be(cd, 4)? as usize;
    if length > cd.len() {
        bail!("CodeDirectory length {length} exceeds blob {}", cd.len());
    }
    let version = read_u32_be(cd, 8)?;
    let flags = read_u32_be(cd, 12)?;
    let hash_offset = read_u32_be(cd, 16)? as usize;
    let n_special_slots = read_u32_be(cd, 24)? as usize;
    let n_code_slots = read_u32_be(cd, 28)? as usize;
    let cl32 = read_u32_be(cd, 32)? as u64;
    let hash_size = cd[36] as usize;
    let hash_type = cd[37];
    let page_log2 = cd[39];
    if page_log2 == 0 || page_log2 > 20 {
        bail!("unsupported CodeDirectory pageSize log2={page_log2}");
    }
    let page_bytes = 1usize << page_log2;
    let team_id = if version >= 0x0002_0200 && cd.len() >= 52 {
        let toff = read_u32_be(cd, 48)? as usize;
        if toff > 0 && toff < length {
            let tail = &cd[toff..length];
            let end = tail.iter().position(|&b| b == 0).unwrap_or(tail.len());
            std::str::from_utf8(&tail[..end])
                .ok()
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        } else {
            None
        }
    } else {
        None
    };
    let code_limit = if cl32 != 0 {
        cl32
    } else if version >= 0x0002_0300 && cd.len() >= 64 {
        read_u64_be(cd, 56)?
    } else {
        0
    };
    let special_bytes = n_special_slots
        .checked_mul(hash_size)
        .ok_or_else(|| anyhow!("CodeDirectory special slot size overflow"))?;
    let code_bytes = n_code_slots
        .checked_mul(hash_size)
        .ok_or_else(|| anyhow!("CodeDirectory code slot size overflow"))?;
    if hash_offset < special_bytes || hash_offset + code_bytes > length {
        bail!("CodeDirectory hash array out of bounds");
    }
    Ok(ParsedCodeDir {
        flags,
        team_id,
        hash_offset,
        n_special_slots,
        n_code_slots,
        code_limit,
        hash_size,
        hash_type,
        page_bytes,
        raw: &cd[..length],
    })
}

/// Parses signer certificate metadata (CN, Team ID, notAfter) from a CMS SignedData DER blob.
fn parse_cms_signer_cert_info(cms_der: &[u8]) -> Option<X509CertInfo> {
    if cms_der.is_empty() {
        return None;
    }
    let (t0, _, content_info, _) = der_read_tlv(cms_der, 0).ok()?;
    if t0 != 0x30 {
        return None;
    }
    let (_, _, _, p) = der_read_tlv(content_info, 0).ok()?; // contentType OID
    let (t_exp, _, exp_body, _) = der_read_tlv(content_info, p).ok()?;
    if t_exp != 0xA0 {
        return None;
    }
    let (t_sd, _, sd_body, _) = der_read_tlv(exp_body, 0).ok()?;
    if t_sd != 0x30 {
        return None;
    }
    let (_, _, _, pos) = der_read_tlv(sd_body, 0).ok()?; // version
    let (_, _, _, pos) = der_read_tlv(sd_body, pos).ok()?; // digestAlgorithms
    let (_, _, _, mut pos) = der_read_tlv(sd_body, pos).ok()?; // encapContentInfo

    let mut certs: Vec<X509CertInfo> = Vec::new();
    let mut signer_issuer_serial: Option<(Vec<u8>, Vec<u8>)> = None;

    while pos < sd_body.len() {
        let (tag, _, body, next_pos) = der_read_tlv(sd_body, pos).ok()?;
        pos = next_pos;
        if tag == 0xA0 {
            let mut cp = 0usize;
            while cp < body.len() {
                let (_, cert_tlv, _, next_cp) = der_read_tlv(body, cp).ok()?;
                cp = next_cp;
                if let Ok(ci) = parse_x509_cert_info(cert_tlv) {
                    certs.push(ci);
                }
            }
        } else if tag == 0x31 {
            // SignerInfos SET -> first SignerInfo SEQUENCE -> version, sid (IssuerAndSerialNumber)
            if let Ok((0x30, _, si_body, _)) = der_read_tlv(body, 0) {
                if let Ok((_, _, _, p1)) = der_read_tlv(si_body, 0) {
                    if let Ok((0x30, _, ias_body, _)) = der_read_tlv(si_body, p1) {
                        if let Ok((_, iss_tlv, _, p2)) = der_read_tlv(ias_body, 0) {
                            if let Ok((_, ser_tlv, _, _)) = der_read_tlv(ias_body, p2) {
                                signer_issuer_serial = Some((iss_tlv.to_vec(), ser_tlv.to_vec()));
                            }
                        }
                    }
                }
            }
        }
    }

    if let Some((iss, ser)) = signer_issuer_serial {
        if let Some(pos) = certs
            .iter()
            .position(|c| c.issuer_tlv == iss && c.serial_tlv == ser)
        {
            return Some(certs.remove(pos));
        }
    }
    if let Some(pos) = certs.iter().position(|c| c.team_id.is_some()) {
        return Some(certs.remove(pos));
    }
    certs.into_iter().next()
}

fn hash_file_sha256(f: &File, file_len: u64) -> Result<[u8; 32]> {
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    let mut off = 0u64;
    while off < file_len {
        let want = (file_len - off).min(buf.len() as u64) as usize;
        let mut got = 0usize;
        while got < want {
            let n = f.read_at(&mut buf[got..want], off + got as u64)?;
            if n == 0 {
                bail!("unexpected EOF hashing Mach-O at {:#x}", off + got as u64);
            }
            got += n;
        }
        hasher.update(&buf[..want]);
        off += want as u64;
    }
    Ok(hasher.finalize().into())
}

/// Encodes a signed `.framework` bundle into a compact, public `"NXCSPAT2"` detached signature
/// delta (`.nxcs`) containing ZERO private keys, passwords, or provisioning profiles.
pub fn encode_nxcspat2_from_framework(
    fw_dir: &Path,
    signed_mode: &str,
    out_nxcs_path: &Path,
) -> Result<NxcsMetadata> {
    let bin_path = resolve_framework_binary(fw_dir)?;
    let info_plist_path = fw_dir.join("Info.plist");
    let code_res_path = fw_dir.join("_CodeSignature").join("CodeResources");
    let info_plist = std::fs::read(&info_plist_path)
        .with_context(|| format!("read {}", info_plist_path.display()))?;
    let code_res = std::fs::read(&code_res_path)
        .with_context(|| format!("read {}", code_res_path.display()))?;
    if info_plist.is_empty() || code_res.is_empty() {
        bail!("framework Info.plist and _CodeSignature/CodeResources must be non-empty");
    }

    let f = File::open(&bin_path).with_context(|| format!("open {}", bin_path.display()))?;
    let signed_size = f.metadata()?.len();
    let layout = parse_macho_header_file(&f, signed_size)?;
    let lc_uuid = layout
        .lc_uuid
        .ok_or_else(|| anyhow!("{}: missing LC_UUID", bin_path.display()))?;
    let (sig_off, sig_size) = layout
        .codesig
        .ok_or_else(|| anyhow!("{}: missing LC_CODE_SIGNATURE", bin_path.display()))?;
    if sig_off + sig_size > signed_size || sig_size < 12 {
        bail!("{}: LC_CODE_SIGNATURE out of bounds", bin_path.display());
    }
    if layout.min_sect_off > layout.linkedit_fileoff || layout.linkedit_fileoff > signed_size {
        bail!("{}: invalid Mach-O segment offsets", bin_path.display());
    }

    let mut superblob = vec![0u8; sig_size as usize];
    f.read_exact_at(&mut superblob, sig_off)?;
    let slots = parse_superblob_entries(&superblob)?;

    // Prefer SHA-256 CodeDirectory (slot 0x1000..=0x1005 or slot 0) for CDHash & Team ID.
    let mut best_cd: Option<ParsedCodeDir<'_>> = None;
    for &(slot, blob) in &slots {
        if slot == CSSLOT_CODEDIRECTORY
            || (CSSLOT_ALTERNATE_CODEDIRECTORIES..=CSSLOT_ALTERNATE_CODEDIRECTORIES_MAX)
                .contains(&slot)
        {
            let cd = parse_code_directory(blob)?;
            let replace = match &best_cd {
                None => true,
                Some(prev) => prev.hash_type != CS_HASHTYPE_SHA256 && cd.hash_type == CS_HASHTYPE_SHA256,
            };
            if replace {
                best_cd = Some(cd);
            }
        }
    }
    let cd = best_cd.ok_or_else(|| anyhow!("CodeSignature SuperBlob missing CodeDirectory"))?;
    let cd_sha256 = Sha256::digest(cd.raw);
    let cdhash = hex_lower(&cd_sha256[..20]);

    let cms_cert = slots
        .iter()
        .find(|(slot, _)| *slot == CSSLOT_SIGNATURESLOT)
        .and_then(|(_, blob)| {
            if blob.len() > 8 && read_u32_be(blob, 0).ok() == Some(CSMAGIC_BLOBWRAPPER) {
                parse_cms_signer_cert_info(&blob[8..])
            } else {
                None
            }
        });

    let team_id = cd
        .team_id
        .clone()
        .or_else(|| cms_cert.as_ref().and_then(|c| c.team_id.clone()))
        .unwrap_or_default();
    let authority = cms_cert
        .as_ref()
        .and_then(|c| c.common_name.clone())
        .unwrap_or_default();
    let expires_unix = cms_cert
        .as_ref()
        .and_then(|c| c.not_after_unix)
        .unwrap_or(0);

    let signed_sha256 = hex_lower(&hash_file_sha256(&f, signed_size)?);

    let head_len = layout.min_sect_off;
    let tail_off = layout.linkedit_fileoff;
    let tail_len = signed_size - tail_off;
    let mode_bytes = signed_mode.as_bytes();
    if mode_bytes.len() > 256 {
        bail!("signed_mode exceeds 256 bytes");
    }

    let mut head_bytes = vec![0u8; head_len as usize];
    f.read_exact_at(&mut head_bytes, 0)?;
    let mut tail_bytes = vec![0u8; tail_len as usize];
    f.read_exact_at(&mut tail_bytes, tail_off)?;

    let total_len = 52usize
        + mode_bytes.len()
        + info_plist.len()
        + code_res.len()
        + head_bytes.len()
        + tail_bytes.len();
    let mut patch = Vec::with_capacity(total_len);
    patch.extend_from_slice(NXCSPAT2_MAGIC);
    patch.extend_from_slice(&signed_size.to_le_bytes());
    patch.extend_from_slice(&head_len.to_le_bytes());
    patch.extend_from_slice(&tail_off.to_le_bytes());
    patch.extend_from_slice(&tail_len.to_le_bytes());
    patch.extend_from_slice(&(mode_bytes.len() as u32).to_le_bytes());
    patch.extend_from_slice(&(info_plist.len() as u32).to_le_bytes());
    patch.extend_from_slice(&(code_res.len() as u32).to_le_bytes());
    patch.extend_from_slice(mode_bytes);
    patch.extend_from_slice(&info_plist);
    patch.extend_from_slice(&code_res);
    patch.extend_from_slice(&head_bytes);
    patch.extend_from_slice(&tail_bytes);

    if let Some(parent) = out_nxcs_path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let fname = out_nxcs_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("sig.nxcs");
    let tmp_out = out_nxcs_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(format!(".{fname}.tmp.{}.{nanos}", std::process::id()));
    std::fs::write(&tmp_out, &patch)
        .with_context(|| format!("write {}", tmp_out.display()))?;
    std::fs::rename(&tmp_out, out_nxcs_path)
        .with_context(|| format!("commit {} -> {}", tmp_out.display(), out_nxcs_path.display()))?;

    Ok(NxcsMetadata {
        team_id,
        authority,
        lc_uuid,
        signed_sha256,
        cdhash,
        expires_unix,
        signed_mode: signed_mode.to_string(),
        signed_size,
        patch_size: patch.len() as u64,
    })
}

fn verify_code_directory_against_file(
    cd: &ParsedCodeDir<'_>,
    f: &File,
    sig_off: u64,
    info_plist: &[u8],
    code_resources: &[u8],
    expected_team_id: Option<&str>,
    mut file_hasher: Option<&mut Sha256>,
) -> Result<()> {
    if let Some(want_team) = expected_team_id.filter(|s| !s.is_empty()) {
        if (cd.flags & CS_ADHOC) != 0 {
            bail!("NXCSPAT2 CodeDirectory is ad-hoc; expected team {want_team}");
        }
        let got_team = cd.team_id.as_deref().unwrap_or("");
        if !got_team.eq_ignore_ascii_case(want_team) {
            bail!("NXCSPAT2 CodeDirectory Team ID mismatch (got '{got_team}', expected '{want_team}')");
        }
    }
    if cd.code_limit == 0 || cd.code_limit > sig_off {
        bail!(
            "NXCSPAT2 CodeDirectory codeLimit {:#x} invalid for sig_off {sig_off:#x}",
            cd.code_limit
        );
    }
    let expected_slots =
        ((cd.code_limit + cd.page_bytes as u64 - 1) / cd.page_bytes as u64) as usize;
    if cd.n_code_slots != expected_slots {
        bail!(
            "NXCSPAT2 CodeDirectory nCodeSlots {} != expected {expected_slots}",
            cd.n_code_slots
        );
    }
    if !((cd.hash_type == CS_HASHTYPE_SHA256 && cd.hash_size == 32)
        || (cd.hash_type == CS_HASHTYPE_SHA1 && cd.hash_size == 20))
    {
        bail!(
            "NXCSPAT2 unsupported CodeDirectory hashType={} hashSize={}",
            cd.hash_type,
            cd.hash_size
        );
    }

    // Verify special slot -1 (Info.plist) and slot -3 (_CodeSignature/CodeResources) when populated.
    let check_special = |slot_k: usize, payload: &[u8], label: &str| -> Result<()> {
        if cd.n_special_slots < slot_k {
            return Ok(());
        }
        let slot_off = cd.hash_offset - slot_k * cd.hash_size;
        let expected = &cd.raw[slot_off..slot_off + cd.hash_size];
        if expected.iter().all(|&b| b == 0) {
            return Ok(());
        }
        let actual: Vec<u8> = if cd.hash_type == CS_HASHTYPE_SHA256 {
            Sha256::digest(payload).to_vec()
        } else {
            sha1_digest(payload).to_vec()
        };
        if actual.as_slice() != expected {
            bail!("NXCSPAT2 CodeDirectory special slot -{slot_k} ({label}) digest mismatch");
        }
        Ok(())
    };
    check_special(1, info_plist, "Info.plist")?;
    check_special(3, code_resources, "CodeResources")?;

    // Stream-verify EVERY code page [0..nCodeSlots) on the staged binary before atomic rename().
    let chunk_pages = ((1usize << 20) / cd.page_bytes).max(1);
    let mut buf = vec![0u8; chunk_pages * cd.page_bytes];
    let mut off = 0u64;
    let mut slot_idx = 0usize;
    while off < cd.code_limit {
        let want = (cd.code_limit - off).min(buf.len() as u64) as usize;
        let mut got = 0usize;
        while got < want {
            let n = f.read_at(&mut buf[got..want], off + got as u64)?;
            if n == 0 {
                bail!("unexpected EOF verifying CodeDirectory page at {:#x}", off + got as u64);
            }
            got += n;
        }
        if let Some(h) = file_hasher.as_deref_mut() {
            h.update(&buf[..want]);
        }
        let mut p = 0usize;
        while p < want {
            let end = (p + cd.page_bytes).min(want);
            let slot_off = cd.hash_offset + slot_idx * cd.hash_size;
            let expected = &cd.raw[slot_off..slot_off + cd.hash_size];
            let matched = if cd.hash_type == CS_HASHTYPE_SHA256 {
                Sha256::digest(&buf[p..end]).as_slice() == expected
            } else {
                sha1_digest(&buf[p..end]).as_slice() == expected
            };
            if !matched {
                bail!(
                    "NXCSPAT2 CodeDirectory page {slot_idx} hash mismatch (corrupted or mismatched cartridge binary)"
                );
            }
            slot_idx += 1;
            p = end;
        }
        off += want as u64;
    }
    if let Some(h) = file_hasher {
        let mut tail_pos = cd.code_limit;
        while tail_pos < sig_off {
            let want = (sig_off - tail_pos).min(buf.len() as u64) as usize;
            let mut got = 0usize;
            while got < want {
                let n = f.read_at(&mut buf[got..want], tail_pos + got as u64)?;
                if n == 0 {
                    bail!("unexpected EOF hashing tail gap at {:#x}", tail_pos + got as u64);
                }
                got += n;
            }
            h.update(&buf[..want]);
            tail_pos += want as u64;
        }
    }
    Ok(())
}

/// Applies an `"NXCSPAT2"` signature delta to a staged `.framework` bundle onto a fresh inode,
/// cryptographically verifying `LC_UUID`, full binary `signed_sha256`, every `CodeDirectory`
/// code-page hash, `Info.plist` (slot `-1`), and `CodeResources` (slot `-3`) **before**
/// performing atomic `rename()`. Leaves the existing framework untouched on any failure.
pub fn apply_nxcspat2_to_framework(
    nxcs_bytes: &[u8],
    fw_dir: &Path,
    verify: &NxcsVerifySpec<'_>,
) -> Result<String> {
    if nxcs_bytes.len() < 52 {
        bail!("NXCSPAT2 patch truncated ({} bytes)", nxcs_bytes.len());
    }
    if &nxcs_bytes[0..8] != NXCSPAT2_MAGIC {
        bail!("invalid NXCSPAT2 magic");
    }
    let signed_size = read_u64_le(nxcs_bytes, 8)?;
    let head_len = read_u64_le(nxcs_bytes, 16)?;
    let tail_off = read_u64_le(nxcs_bytes, 24)?;
    let tail_len = read_u64_le(nxcs_bytes, 32)?;
    let mode_len = read_u32_le(nxcs_bytes, 40)? as usize;
    let info_len = read_u32_le(nxcs_bytes, 44)? as usize;
    let cr_len = read_u32_le(nxcs_bytes, 48)? as usize;

    if mode_len > 256
        || info_len == 0
        || info_len > (16 << 20)
        || cr_len == 0
        || cr_len > (16 << 20)
        || head_len > tail_off
        || tail_off > signed_size
        || signed_size - tail_off != tail_len
    {
        bail!("malformed NXCSPAT2 header bounds");
    }
    let expected_total = 52u64
        .checked_add(mode_len as u64)
        .and_then(|v| v.checked_add(info_len as u64))
        .and_then(|v| v.checked_add(cr_len as u64))
        .and_then(|v| v.checked_add(head_len))
        .and_then(|v| v.checked_add(tail_len))
        .ok_or_else(|| anyhow!("NXCSPAT2 size overflow"))?;
    if expected_total != nxcs_bytes.len() as u64 {
        bail!(
            "NXCSPAT2 byte length mismatch ({} != {expected_total})",
            nxcs_bytes.len()
        );
    }

    let mode_start = 52;
    let info_start = mode_start + mode_len;
    let cr_start = info_start + info_len;
    let head_start = cr_start + cr_len;
    let tail_start = head_start + head_len as usize;

    let signed_mode = std::str::from_utf8(&nxcs_bytes[mode_start..info_start])
        .context("NXCSPAT2 signed_mode is not valid UTF-8")?
        .to_string();
    let info_plist = &nxcs_bytes[info_start..cr_start];
    let code_resources = &nxcs_bytes[cr_start..head_start];
    let head_bytes = &nxcs_bytes[head_start..tail_start];
    let tail_bytes = &nxcs_bytes[tail_start..];

    // Check patch header LC_UUID against expected_lc_uuid and local binary LC_UUID before copying.
    let patch_hdr = parse_macho_header_slice(head_bytes)?;
    let patch_uuid = patch_hdr
        .lc_uuid
        .ok_or_else(|| anyhow!("NXCSPAT2 header missing LC_UUID"))?;
    if let Some(want_uuid) = verify.expected_lc_uuid.filter(|s| !s.is_empty()) {
        if !patch_uuid.eq_ignore_ascii_case(want_uuid) {
            bail!("NXCSPAT2 LC_UUID mismatch (patch {patch_uuid} != expected {want_uuid})");
        }
    }

    let bin_path = resolve_framework_binary(fw_dir)?;
    {
        let local_f = File::open(&bin_path).with_context(|| format!("open {}", bin_path.display()))?;
        let local_len = local_f.metadata()?.len();
        if local_len < tail_off {
            bail!(
                "local cartridge binary too small for NXCSPAT2 ({local_len} < tail_off {tail_off})"
            );
        }
        let local_hdr = parse_macho_header_file(&local_f, local_len)?;
        let local_uuid = local_hdr
            .lc_uuid
            .ok_or_else(|| anyhow!("{}: missing LC_UUID", bin_path.display()))?;
        if !local_uuid.eq_ignore_ascii_case(&patch_uuid) {
            bail!("local cartridge LC_UUID {local_uuid} does not match NXCSPAT2 {patch_uuid}");
        }
    }

    let fname = bin_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("cartridge");
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_bin = fw_dir.join(format!(".{fname}.nxcs.{}.{nanos}", std::process::id()));

    struct TempGuard(std::path::PathBuf, bool);
    impl Drop for TempGuard {
        fn drop(&mut self) {
            if self.1 {
                let _ = std::fs::remove_file(&self.0);
            }
        }
    }
    let mut guard = TempGuard(tmp_bin.clone(), true);

    // Stage onto a fresh inode (use APFS CoW clonefile when available to avoid full copy).
    let staged_ok = {
        #[cfg(target_vendor = "apple")]
        {
            use std::ffi::CString;
            use std::os::unix::ffi::OsStrExt;
            extern "C" {
                fn clonefile(
                    src: *const std::ffi::c_char,
                    dst: *const std::ffi::c_char,
                    flags: u32,
                ) -> std::ffi::c_int;
            }
            match (
                CString::new(bin_path.as_os_str().as_bytes()),
                CString::new(tmp_bin.as_os_str().as_bytes()),
            ) {
                (Ok(s), Ok(d)) => unsafe { clonefile(s.as_ptr(), d.as_ptr(), 0) == 0 },
                _ => false,
            }
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            false
        }
    };
    if !staged_ok {
        std::fs::copy(&bin_path, &tmp_bin)
            .with_context(|| format!("stage {} -> {}", bin_path.display(), tmp_bin.display()))?;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_bin, std::fs::Permissions::from_mode(0o755));
    }

    {
        let mut f = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&tmp_bin)
            .with_context(|| format!("open staged {}", tmp_bin.display()))?;
        f.write_all_at(head_bytes, 0)?;
        f.write_all_at(tail_bytes, tail_off)?;
        f.set_len(signed_size)?;
        f.flush()?;

        // Pre-commit cryptographic verification: parse SuperBlob & verify EVERY CodeDirectory
        // (team_id, non-adhoc, every code page hash, Info.plist slot -1, CodeResources slot -3)
        // while folding the first CodeDirectory pass into the whole-file SHA-256 check (single read!).
        let staged_hdr = parse_macho_header_file(&f, signed_size)?;
        let (sig_off, sig_size) = staged_hdr
            .codesig
            .ok_or_else(|| anyhow!("NXCSPAT2 staged binary missing LC_CODE_SIGNATURE"))?;
        if sig_off + sig_size > signed_size || sig_size < 12 {
            bail!("NXCSPAT2 staged LC_CODE_SIGNATURE out of bounds");
        }
        let mut superblob = vec![0u8; sig_size as usize];
        f.read_exact_at(&mut superblob, sig_off)?;
        let slots = parse_superblob_entries(&superblob)?;
        let want_sha = verify.expected_signed_sha256.filter(|s| !s.is_empty());
        let mut whole_hasher = want_sha.map(|_| Sha256::new());
        let mut verified_cds = 0usize;
        for &(slot, blob) in &slots {
            if slot == CSSLOT_CODEDIRECTORY
                || (CSSLOT_ALTERNATE_CODEDIRECTORIES..=CSSLOT_ALTERNATE_CODEDIRECTORIES_MAX)
                    .contains(&slot)
            {
                let cd = parse_code_directory(blob)?;
                let pass_hasher = if verified_cds == 0 {
                    whole_hasher.as_mut()
                } else {
                    None
                };
                verify_code_directory_against_file(
                    &cd,
                    &f,
                    sig_off,
                    info_plist,
                    code_resources,
                    verify.expected_team_id,
                    pass_hasher,
                )?;
                verified_cds += 1;
            }
        }
        if verified_cds == 0 {
            bail!("NXCSPAT2 SuperBlob contains no CodeDirectory");
        }
        if let (Some(want_sha), Some(mut h)) = (want_sha, whole_hasher) {
            // Tail slice [sig_off..signed_size) is already in memory inside `superblob`
            // (and any trailing bytes past sig_off + sig_size).
            h.update(&superblob);
            if sig_off + sig_size < signed_size {
                let mut rest = vec![0u8; (signed_size - (sig_off + sig_size)) as usize];
                f.read_exact_at(&mut rest, sig_off + sig_size)?;
                h.update(&rest);
            }
            let got_digest: [u8; 32] = h.finalize().into();
            let got_sha = hex_lower(&got_digest);
            if !got_sha.eq_ignore_ascii_case(want_sha) {
                bail!(
                    "NXCSPAT2 reconstructed binary SHA-256 mismatch (got {got_sha}, expected {want_sha})"
                );
            }
        }
        f.sync_all()?;
    }

    // All cryptographic checks passed — atomically commit fresh inode + bundle seal files.
    std::fs::rename(&tmp_bin, &bin_path)
        .with_context(|| format!("commit {} -> {}", tmp_bin.display(), bin_path.display()))?;
    guard.1 = false;

    let info_tmp = fw_dir.join(format!(".Info.plist.{}.{nanos}", std::process::id()));
    std::fs::write(&info_tmp, info_plist)?;
    std::fs::rename(&info_tmp, fw_dir.join("Info.plist"))?;

    let cs_dir = fw_dir.join("_CodeSignature");
    std::fs::create_dir_all(&cs_dir)?;
    let cr_tmp = cs_dir.join(format!(".CodeResources.{}.{nanos}", std::process::id()));
    std::fs::write(&cr_tmp, code_resources)?;
    std::fs::rename(&cr_tmp, cs_dir.join("CodeResources"))?;

    Ok(if signed_mode.is_empty() {
        "xcode-team".to_string()
    } else {
        signed_mode
    })
}

#[cfg(test)]
pub(crate) static TEST_PKCS12_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cartridge_macho::{emit_cartridge_dylib, CartridgeSpec};
    use std::fs;
    use std::path::PathBuf;
    use std::process::Command;

    fn make_temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "nx18_cms_{label}_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn emit_test_dylib(dir: &Path) -> PathBuf {
        let patched = dir.join("patched");
        fs::create_dir_all(&patched).unwrap();
        let main_bin = vec![0x42u8; 0x10000];
        fs::write(patched.join("main.patched.bin"), &main_bin).unwrap();
        fs::write(
            patched.join("main.fixups.tsv"),
            "# TEXT_END 3000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n",
        )
        .unwrap();
        let dylib = dir.join("Game_Test");
        emit_cartridge_dylib(&CartridgeSpec {
            patched_dir: patched.to_string_lossy().into_owned(),
            modules: vec!["main".to_string()],
            tag: String::new(),
            jit_path: None,
            install_name: "@rpath/Game_Test.framework/Game_Test".to_string(),
            out_dylib_path: dylib.to_string_lossy().into_owned(),
            min_ios: "27.2".to_string(),
        })
        .unwrap();
        dylib
    }

    #[test]
    fn adhoc_signature_passes_apple_codesign_verify_and_entitlements() {
        let dir = make_temp_dir("adhoc");
        let dylib = emit_test_dylib(&dir);
        let ent_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>application-identifier</key>
    <string>TEAM123456.com.nx18.test</string>
    <key>com.apple.security.application-groups</key>
    <array>
        <string>group.com.nx18.test</string>
    </array>
    <key>get-task-allow</key>
    <true/>
</dict>
</plist>
"#;
        sign_macho_in_place(&dylib, None, "", Some(ent_xml), "com.nx18.test")
            .expect("ad-hoc sign failed");

        #[cfg(unix)]
        let ino1 = {
            use std::os::unix::fs::MetadataExt;
            fs::metadata(&dylib).unwrap().ino()
        };

        let disp = Command::new("/usr/bin/codesign")
            .args(["-d", "-vvvv", dylib.to_str().unwrap()])
            .output()
            .expect("codesign -d failed to launch");
        let disp_out = format!(
            "{}\n{}",
            String::from_utf8_lossy(&disp.stdout),
            String::from_utf8_lossy(&disp.stderr)
        );
        assert!(
            disp.status.success() && disp_out.contains("Page size=16384"),
            "expected ARM64 16 KiB Page size=16384:\n{disp_out}"
        );

        // Re-signing must publish to a fresh inode so XNU never reuses a cached CS_INVALID vnode.
        sign_macho_in_place(&dylib, None, "", Some(ent_xml), "com.nx18.test")
            .expect("re-sign failed");
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let ino2 = fs::metadata(&dylib).unwrap().ino();
            assert_ne!(ino1, ino2, "re-signing must allocate a fresh inode");
        }

        let v = Command::new("/usr/bin/codesign")
            .args(["--verify", "--strict", "-vvvv", dylib.to_str().unwrap()])
            .output()
            .expect("codesign --verify failed to launch");
        assert!(
            v.status.success(),
            "codesign --verify failed:\nstdout: {}\nstderr: {}",
            String::from_utf8_lossy(&v.stdout),
            String::from_utf8_lossy(&v.stderr)
        );

        let e = Command::new("/usr/bin/codesign")
            .args(["-d", "--entitlements", "-", dylib.to_str().unwrap()])
            .output()
            .expect("codesign -d --entitlements failed to launch");
        assert!(
            e.status.success(),
            "codesign -d --entitlements failed: {}",
            String::from_utf8_lossy(&e.stderr)
        );
        let ent_out = String::from_utf8_lossy(&e.stdout);
        assert!(
            ent_out.contains("TEAM123456.com.nx18.test") && ent_out.contains("group.com.nx18.test"),
            "unexpected entitlements output:\n{ent_out}"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn p12_cms_signature_produces_valid_signed_data() {
        let dir = make_temp_dir("p12");
        let dylib = emit_test_dylib(&dir);

        let key_path = dir.join("test.key");
        let crt_path = dir.join("test.crt");
        let p12_path = dir.join("test.p12");
        let pw = "testpass123";

        // Generate a temp self-signed RSA code-signing cert + PKCS#12 bundle
        let st1 = Command::new("openssl")
            .args([
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                key_path.to_str().unwrap(),
                "-out",
                crt_path.to_str().unwrap(),
                "-days",
                "1",
                "-subj",
                "/CN=NX18 Test Signer/OU=TEAM999999/O=NX18",
                "-addext",
                "basicConstraints=CA:FALSE",
                "-addext",
                "keyUsage=digitalSignature",
                "-addext",
                "extendedKeyUsage=codeSigning",
            ])
            .output()
            .expect("openssl req failed");
        assert!(
            st1.status.success(),
            "openssl req failed: {}",
            String::from_utf8_lossy(&st1.stderr)
        );

        let p12_cmd = |extra: &[&str]| {
            let mut args = vec![
                "pkcs12",
                "-export",
                "-inkey",
                key_path.to_str().unwrap(),
                "-in",
                crt_path.to_str().unwrap(),
                "-out",
                p12_path.to_str().unwrap(),
                "-passout",
                "pass:testpass123",
            ];
            args.extend_from_slice(extra);
            Command::new("openssl").args(&args).output().unwrap()
        };
        let mut st2 = p12_cmd(&["-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"]);
        if !st2.status.success() {
            st2 = p12_cmd(&[]);
        }
        assert!(
            st2.status.success(),
            "openssl pkcs12 failed: {}",
            String::from_utf8_lossy(&st2.stderr)
        );

        let _p12_guard = super::TEST_PKCS12_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let p12_bytes = fs::read(&p12_path).unwrap();
        sign_macho_in_place(&dylib, Some(&p12_bytes), pw, None, "com.nx18.p12test")
            .expect("p12 CMS sign failed");

        // 1. Inspect with `codesign -d -vvvv`
        let disp = Command::new("/usr/bin/codesign")
            .args(["-d", "-vvvv", dylib.to_str().unwrap()])
            .output()
            .expect("codesign -d failed");
        let combined = format!(
            "{}\n{}",
            String::from_utf8_lossy(&disp.stdout),
            String::from_utf8_lossy(&disp.stderr)
        );
        assert!(
            disp.status.success(),
            "codesign -d -vvvv failed:\n{combined}"
        );
        assert!(
            combined.contains("Identifier=com.nx18.p12test")
                && combined.contains("Authority=NX18 Test Signer")
                && combined.contains("CMSDigest=")
                && combined.contains("CMSDigestType=2")
                && combined.contains("TeamIdentifier=TEAM999999")
                && combined.contains("Page size=16384"),
            "unexpected codesign -d -vvvv output:\n{combined}"
        );

        // Extract embedded signing cert via codesign and verify CN matches our signer
        let cert_prefix = dir.join("extracted_cert_");
        let ext = Command::new("/usr/bin/codesign")
            .args([
                "-d",
                &format!("--extract-certificates={}", cert_prefix.display()),
                dylib.to_str().unwrap(),
            ])
            .output()
            .expect("codesign --extract-certificates failed");
        assert!(
            ext.status.success(),
            "codesign --extract-certificates failed: {}",
            String::from_utf8_lossy(&ext.stderr)
        );
        let extracted0 = dir.join("extracted_cert_0");
        assert!(extracted0.is_file(), "extracted_cert_0 not written by codesign");
        let subj = Command::new("openssl")
            .args(["x509", "-inform", "DER", "-in", extracted0.to_str().unwrap(), "-noout", "-subject"])
            .output()
            .expect("openssl x509 failed");
        let subj_s = String::from_utf8_lossy(&subj.stdout);
        assert!(
            subj.status.success() && subj_s.contains("NX18 Test Signer"),
            "unexpected extracted cert subject: {subj_s}"
        );

        // 2. Extract BlobWrapper CMS DER and verify with `openssl asn1parse` AND `openssl cms -verify -noverify`
        let macho = fs::read(&dylib).unwrap();
        let cd_pos = macho
            .windows(4)
            .position(|w| w == CSMAGIC_CODEDIRECTORY.to_be_bytes())
            .expect("missing CodeDirectory");
        let cd_len = u32::from_be_bytes(macho[cd_pos + 4..cd_pos + 8].try_into().unwrap()) as usize;
        let cd_bytes = &macho[cd_pos..cd_pos + cd_len];

        let bw_pos = macho
            .windows(4)
            .position(|w| w == CSMAGIC_BLOBWRAPPER.to_be_bytes())
            .expect("missing BlobWrapper");
        let bw_len = u32::from_be_bytes(macho[bw_pos + 4..bw_pos + 8].try_into().unwrap()) as usize;
        let cms_der = &macho[bw_pos + 8..bw_pos + bw_len];

        let cms_path = dir.join("sig.cms");
        let cd_path = dir.join("cd.bin");
        fs::write(&cms_path, cms_der).unwrap();
        fs::write(&cd_path, cd_bytes).unwrap();

        let asn1 = Command::new("openssl")
            .args(["asn1parse", "-inform", "DER", "-in", cms_path.to_str().unwrap()])
            .output()
            .expect("openssl asn1parse failed");
        assert!(
            asn1.status.success(),
            "openssl asn1parse failed: {}",
            String::from_utf8_lossy(&asn1.stderr)
        );
        let asn1_out = String::from_utf8_lossy(&asn1.stdout);
        assert!(
            asn1_out.contains("pkcs7-signedData") && asn1_out.contains("1.2.840.113635.100.9.2"),
            "unexpected asn1parse output:\n{asn1_out}"
        );

        // Cryptographically verify detached CMS signature over CodeDirectory bytes!
        let cms_verify = Command::new("openssl")
            .args([
                "cms",
                "-verify",
                "-binary",
                "-inform",
                "DER",
                "-in",
                cms_path.to_str().unwrap(),
                "-content",
                cd_path.to_str().unwrap(),
                "-noverify",
                "-out",
                "/dev/null",
            ])
            .output()
            .expect("openssl cms -verify failed");
        assert!(
            cms_verify.status.success(),
            "openssl cms -verify failed:\nstdout: {}\nstderr: {}",
            String::from_utf8_lossy(&cms_verify.stdout),
            String::from_utf8_lossy(&cms_verify.stderr)
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn p12_ecdsa_cms_signature_produces_valid_signed_data() {
        let dir = make_temp_dir("p12_ec");
        let dylib = emit_test_dylib(&dir);

        let key_path = dir.join("ec.key");
        let crt_path = dir.join("ec.crt");
        let p12_path = dir.join("ec.p12");
        let pw = "ecpass123";

        let st1 = Command::new("openssl")
            .args([
                "req",
                "-x509",
                "-newkey",
                "ec",
                "-pkeyopt",
                "ec_paramgen_curve:prime256v1",
                "-nodes",
                "-keyout",
                key_path.to_str().unwrap(),
                "-out",
                crt_path.to_str().unwrap(),
                "-days",
                "1",
                "-subj",
                "/CN=NX18 EC Signer/OU=TEAMEC1234/O=NX18",
                "-addext",
                "basicConstraints=CA:FALSE",
                "-addext",
                "keyUsage=digitalSignature",
                "-addext",
                "extendedKeyUsage=codeSigning",
            ])
            .output()
            .expect("openssl req ec failed");
        assert!(
            st1.status.success(),
            "openssl req ec failed: {}",
            String::from_utf8_lossy(&st1.stderr)
        );

        let st2 = Command::new("openssl")
            .args([
                "pkcs12",
                "-export",
                "-inkey",
                key_path.to_str().unwrap(),
                "-in",
                crt_path.to_str().unwrap(),
                "-out",
                p12_path.to_str().unwrap(),
                "-passout",
                "pass:ecpass123",
                "-keypbe",
                "PBE-SHA1-3DES",
                "-certpbe",
                "PBE-SHA1-3DES",
                "-macalg",
                "sha1",
            ])
            .output()
            .unwrap();
        assert!(
            st2.status.success(),
            "openssl pkcs12 ec failed: {}",
            String::from_utf8_lossy(&st2.stderr)
        );

        let _p12_guard = super::TEST_PKCS12_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let p12_bytes = fs::read(&p12_path).unwrap();
        sign_macho_in_place(&dylib, Some(&p12_bytes), pw, None, "com.nx18.ectest")
            .expect("EC p12 CMS sign failed");

        let disp = Command::new("/usr/bin/codesign")
            .args(["-d", "-vvvv", dylib.to_str().unwrap()])
            .output()
            .expect("codesign -d failed");
        let combined = format!(
            "{}\n{}",
            String::from_utf8_lossy(&disp.stdout),
            String::from_utf8_lossy(&disp.stderr)
        );
        assert!(
            disp.status.success()
                && combined.contains("Authority=NX18 EC Signer")
                && combined.contains("TeamIdentifier=TEAMEC1234"),
            "unexpected EC codesign -d -vvvv output:\n{combined}"
        );

        let macho = fs::read(&dylib).unwrap();
        let cd_pos = macho
            .windows(4)
            .position(|w| w == CSMAGIC_CODEDIRECTORY.to_be_bytes())
            .unwrap();
        let cd_len = u32::from_be_bytes(macho[cd_pos + 4..cd_pos + 8].try_into().unwrap()) as usize;
        let bw_pos = macho
            .windows(4)
            .position(|w| w == CSMAGIC_BLOBWRAPPER.to_be_bytes())
            .unwrap();
        let bw_len = u32::from_be_bytes(macho[bw_pos + 4..bw_pos + 8].try_into().unwrap()) as usize;
        let cms_path = dir.join("sig.cms");
        let cd_path = dir.join("cd.bin");
        fs::write(&cms_path, &macho[bw_pos + 8..bw_pos + bw_len]).unwrap();
        fs::write(&cd_path, &macho[cd_pos..cd_pos + cd_len]).unwrap();

        let cms_verify = Command::new("openssl")
            .args([
                "cms",
                "-verify",
                "-binary",
                "-inform",
                "DER",
                "-in",
                cms_path.to_str().unwrap(),
                "-content",
                cd_path.to_str().unwrap(),
                "-noverify",
                "-out",
                "/dev/null",
            ])
            .output()
            .unwrap();
        assert!(
            cms_verify.status.success(),
            "EC openssl cms -verify failed: {}",
            String::from_utf8_lossy(&cms_verify.stderr)
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn framework_bundle_seal_passes_apple_codesign_verify() {
        // Sanity check pure-Rust SHA-1 against FIPS 180-4 test vectors.
        let empty_hex: String = sha1_digest(b"").iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(empty_hex, "da39a3ee5e6b4b0d3255bfef95601890afd80709");
        let abc_hex: String = sha1_digest(b"abc").iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(abc_hex, "a9993e364706816aba3e25717850c26c9cd0d89d");

        let dir = make_temp_dir("fw_seal");
        let fw_dir = dir.join("Game_Test.framework");
        fs::create_dir_all(&fw_dir).unwrap();

        let patched = dir.join("patched");
        fs::create_dir_all(&patched).unwrap();
        let main_bin = vec![0x42u8; 0x10000];
        fs::write(patched.join("main.patched.bin"), &main_bin).unwrap();
        fs::write(
            patched.join("main.fixups.tsv"),
            "# TEXT_END 3000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n",
        )
        .unwrap();

        let dylib = fw_dir.join("Game_Test");
        emit_cartridge_dylib(&CartridgeSpec {
            patched_dir: patched.to_string_lossy().into_owned(),
            modules: vec!["main".to_string()],
            tag: String::new(),
            jit_path: None,
            install_name: "@rpath/Game_Test.framework/Game_Test".to_string(),
            out_dylib_path: dylib.to_string_lossy().into_owned(),
            min_ios: "27.2".to_string(),
        })
        .unwrap();

        let info_plist = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>Game_Test</string>
	<key>CFBundleIdentifier</key>
	<string>org.nx18.cartridge.Game_Test</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Game_Test</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
</dict>
</plist>
"#;
        fs::write(fw_dir.join("Info.plist"), info_plist).unwrap();

        sign_macho_in_place(&dylib, None, "", None, "org.nx18.cartridge.Game_Test")
            .expect("framework bundle sign failed");

        assert!(
            fw_dir.join("_CodeSignature").join("CodeResources").is_file(),
            "_CodeSignature/CodeResources was not written"
        );

        let verify = Command::new("/usr/bin/codesign")
            .args(["--verify", "--strict", "-vvvv", fw_dir.to_str().unwrap()])
            .output()
            .expect("codesign --verify failed to launch");
        let verify_out = format!(
            "{}\n{}",
            String::from_utf8_lossy(&verify.stdout),
            String::from_utf8_lossy(&verify.stderr)
        );
        assert!(
            verify.status.success(),
            "framework bundle codesign --verify failed:\n{verify_out}"
        );

        let disp = Command::new("/usr/bin/codesign")
            .args(["-d", "-vvvv", fw_dir.to_str().unwrap()])
            .output()
            .expect("codesign -d failed");
        let disp_out = format!(
            "{}\n{}",
            String::from_utf8_lossy(&disp.stdout),
            String::from_utf8_lossy(&disp.stderr)
        );
        assert!(
            disp.status.success()
                && disp_out.contains("Format=bundle")
                && disp_out.contains("Info.plist entries=")
                && disp_out.contains("Sealed Resources version=2"),
            "expected sealed bundle metadata in codesign -d -vvvv:\n{disp_out}"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn inspect_p12_extracts_cn_team_sha1_expiry_and_rejects_bad_password() {
        let dir = make_temp_dir("p12_inspect");
        let key_path = dir.join("id.key");
        let crt_path = dir.join("id.crt");
        let p12_path = dir.join("id.p12");
        let pw = "correct-horse-battery";

        let st1 = Command::new("openssl")
            .args([
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                key_path.to_str().unwrap(),
                "-out",
                crt_path.to_str().unwrap(),
                "-days",
                "30",
                "-subj",
                "/CN=Apple Development: Test Player (ABCDE12345)/OU=TEAM777888/O=NX18",
            ])
            .output()
            .expect("openssl req failed");
        assert!(
            st1.status.success(),
            "openssl req failed: {}",
            String::from_utf8_lossy(&st1.stderr)
        );

        let st2 = Command::new("openssl")
            .args([
                "pkcs12",
                "-export",
                "-inkey",
                key_path.to_str().unwrap(),
                "-in",
                crt_path.to_str().unwrap(),
                "-out",
                p12_path.to_str().unwrap(),
                "-passout",
                &format!("pass:{pw}"),
                "-keypbe",
                "PBE-SHA1-3DES",
                "-certpbe",
                "PBE-SHA1-3DES",
                "-macalg",
                "sha1",
            ])
            .output()
            .expect("openssl pkcs12 failed");
        assert!(
            st2.status.success(),
            "openssl pkcs12 failed: {}",
            String::from_utf8_lossy(&st2.stderr)
        );

        let _p12_guard = super::TEST_PKCS12_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let p12_bytes = fs::read(&p12_path).unwrap();
        let out_json = dir.join("identity.json");

        // Wrong password must fail cleanly with friendly message.
        let bad = inspect_p12_identity_to_json(&p12_bytes, "wrong-pass", &out_json);
        let bad_msg = format!("{:#}", bad.expect_err("wrong password must fail"));
        assert!(
            bad_msg.contains("Incorrect .p12 certificate password"),
            "unexpected wrong-password error: {bad_msg}"
        );

        // Correct password must extract CN, Team ID, SHA-1, expiry, and non-expired status.
        inspect_p12_identity_to_json(&p12_bytes, pw, &out_json)
            .expect("inspect_p12_identity_to_json failed");
        let parsed: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&out_json).unwrap()).unwrap();
        assert_eq!(
            parsed["common_name"],
            "Apple Development: Test Player (ABCDE12345)"
        );
        assert_eq!(parsed["team_id"], "TEAM777888");
        assert_eq!(parsed["sha1"].as_str().unwrap().len(), 40);
        assert!(parsed["expires_unix"].as_i64().unwrap() > 1_700_000_000);
        assert!(parsed["expires_iso"].as_str().unwrap().ends_with('Z'));
        assert_eq!(parsed["is_expired"], false);
        assert!(parsed["cert_chain_count"].as_u64().unwrap() >= 1);

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn nxcspat2_roundtrip_verifies_pages_and_passes_codesign_verify() {
        let dir = make_temp_dir("nxcspat2_rt");
        let patched = dir.join("patched");
        fs::create_dir_all(&patched).unwrap();
        let main_bin = vec![0x42u8; 0x10000];
        fs::write(patched.join("main.patched.bin"), &main_bin).unwrap();
        fs::write(
            patched.join("main.fixups.tsv"),
            "# TEXT_END 3000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n",
        )
        .unwrap();

        let make_fw = |sub: &str| -> PathBuf {
            let fw_dir = dir.join(sub).join("Game_Test.framework");
            fs::create_dir_all(&fw_dir).unwrap();
            let dylib = fw_dir.join("Game_Test");
            emit_cartridge_dylib(&CartridgeSpec {
                patched_dir: patched.to_string_lossy().into_owned(),
                modules: vec!["main".to_string()],
                tag: String::new(),
                jit_path: None,
                install_name: "@rpath/Game_Test.framework/Game_Test".to_string(),
                out_dylib_path: dylib.to_string_lossy().into_owned(),
                min_ios: "27.2".to_string(),
            })
            .unwrap();
            let info_plist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
<plist version=\"1.0\"><dict>\
<key>CFBundleExecutable</key><string>Game_Test</string>\
<key>CFBundleIdentifier</key><string>com.nx18.cartridge.Test</string>\
<key>CFBundleName</key><string>Game_Test</string>\
<key>CFBundlePackageType</key><string>FMWK</string>\
<key>CFBundleShortVersionString</key><string>1.0</string>\
<key>CFBundleVersion</key><string>1</string>\
</dict></plist>\n";
            fs::write(fw_dir.join("Info.plist"), info_plist).unwrap();
            fw_dir
        };

        // Generate self-signed test .p12 with OU=TEAMABC123
        let key_path = dir.join("t.key");
        let crt_path = dir.join("t.crt");
        let p12_path = dir.join("t.p12");
        let pw = "nxcs-test-pw";
        assert!(Command::new("openssl")
            .args([
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                key_path.to_str().unwrap(),
                "-out",
                crt_path.to_str().unwrap(),
                "-days",
                "7",
                "-subj",
                "/CN=NX18 NXCS Signer/OU=TEAMABC123/O=NX18",
                "-addext",
                "basicConstraints=CA:FALSE",
                "-addext",
                "keyUsage=digitalSignature",
                "-addext",
                "extendedKeyUsage=codeSigning",
            ])
            .status()
            .unwrap()
            .success());
        assert!(Command::new("openssl")
            .args([
                "pkcs12",
                "-export",
                "-inkey",
                key_path.to_str().unwrap(),
                "-in",
                crt_path.to_str().unwrap(),
                "-out",
                p12_path.to_str().unwrap(),
                "-passout",
                &format!("pass:{pw}"),
                "-keypbe",
                "PBE-SHA1-3DES",
                "-certpbe",
                "PBE-SHA1-3DES",
                "-macalg",
                "sha1",
            ])
            .status()
            .unwrap()
            .success());
        let _p12_guard = super::TEST_PKCS12_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let p12_bytes = fs::read(&p12_path).unwrap();

        // 1. Sign fw_src and encode NXCSPAT2 delta
        let fw_src = make_fw("src");
        sign_macho_in_place(
            &fw_src.join("Game_Test"),
            Some(&p12_bytes),
            pw,
            None,
            "com.nx18.cartridge.Test",
        )
        .expect("sign fw_src");
        let nxcs_path = dir.join("TEAMABC123.nxcs");
        let meta = encode_nxcspat2_from_framework(&fw_src, "cms-p12", &nxcs_path)
            .expect("encode_nxcspat2_from_framework");
        assert_eq!(meta.team_id, "TEAMABC123");
        assert_eq!(meta.authority, "NX18 NXCS Signer");
        assert_eq!(meta.cdhash.len(), 40);
        assert_eq!(meta.signed_sha256.len(), 64);
        assert!(meta.expires_unix > 1_700_000_000);
        let nxcs_bytes = fs::read(&nxcs_path).unwrap();
        assert_eq!(&nxcs_bytes[0..8], b"NXCSPAT2");

        // 2. Apply NXCSPAT2 to a freshly-emitted unsigned fw_dst -> must match fw_src byte-for-byte
        let fw_dst = make_fw("dst");
        let applied_mode = apply_nxcspat2_to_framework(
            &nxcs_bytes,
            &fw_dst,
            &NxcsVerifySpec {
                expected_team_id: Some("TEAMABC123"),
                expected_lc_uuid: Some(&meta.lc_uuid),
                expected_signed_sha256: Some(&meta.signed_sha256),
            },
        )
        .expect("apply_nxcspat2_to_framework");
        assert_eq!(applied_mode, "cms-p12");
        assert_eq!(
            fs::read(fw_src.join("Game_Test")).unwrap(),
            fs::read(fw_dst.join("Game_Test")).unwrap()
        );
        let verify = Command::new("/usr/bin/codesign")
            .args(["--verify", "--strict", "-vvvv", fw_dst.to_str().unwrap()])
            .output()
            .expect("codesign --verify");
        assert!(
            verify.status.success(),
            "codesign --verify on NXCSPAT2 target failed:\n{}",
            String::from_utf8_lossy(&verify.stderr)
        );

        // 3. Flip 1 byte in the payload of a fresh target -> pre-commit verification MUST reject
        //    and leave the target binary unmodified (and leave no stray temp files).
        let fw_tamper = make_fw("tamper");
        let tamper_bin = fw_tamper.join("Game_Test");
        let mut raw = fs::read(&tamper_bin).unwrap();
        raw[0x4010] ^= 0xFF;
        fs::write(&tamper_bin, &raw).unwrap();
        let before_bytes = fs::read(&tamper_bin).unwrap();
        let err = apply_nxcspat2_to_framework(
            &nxcs_bytes,
            &fw_tamper,
            &NxcsVerifySpec {
                expected_team_id: Some("TEAMABC123"),
                expected_lc_uuid: Some(&meta.lc_uuid),
                expected_signed_sha256: None, // force CodeDirectory page-hash check!
            },
        )
        .expect_err("tampered payload must fail pre-commit CodeDirectory page verification");
        let err_s = format!("{err:#}");
        assert!(
            err_s.contains("page") && err_s.contains("mismatch"),
            "expected page hash mismatch error, got: {err_s}"
        );
        assert_eq!(
            fs::read(&tamper_bin).unwrap(),
            before_bytes,
            "rejected NXCSPAT2 must leave original binary untouched"
        );

        // 4. Wrong expected_team_id must also reject cleanly.
        let fw_wrong_team = make_fw("wrong_team");
        let err_team = apply_nxcspat2_to_framework(
            &nxcs_bytes,
            &fw_wrong_team,
            &NxcsVerifySpec {
                expected_team_id: Some("OTHERTEAM9"),
                expected_lc_uuid: Some(&meta.lc_uuid),
                expected_signed_sha256: Some(&meta.signed_sha256),
            },
        )
        .expect_err("mismatched team_id must fail");
        assert!(format!("{err_team:#}").contains("Team ID mismatch"));

        let _ = fs::remove_dir_all(&dir);
    }
}
