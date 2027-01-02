use crate::par::{default_threads, par_map};
use crate::romfs_img::RomfsImage;
use anyhow::{Context, Result};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use regex::Regex;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::sync::{Mutex, OnceLock};

const MAX_CB_BYTES: i128 = 65536;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum IntType {
    Bool,
    Char,
    UChar,
    Short,
    UShort,
    Int,
    UInt,
    Long,
    ULong,
}

impl IntType {
    fn from_name(name: &str) -> Option<Self> {
        Some(match name {
            "bool" => Self::Bool,
            "char" => Self::Char,
            "uchar" => Self::UChar,
            "short" => Self::Short,
            "ushort" => Self::UShort,
            "int" => Self::Int,
            "uint" => Self::UInt,
            "long" => Self::Long,
            "ulong" => Self::ULong,
            _ => return None,
        })
    }

    fn range(self) -> (i128, i128) {
        match self {
            Self::Bool => (0, 1),
            Self::Char => (-(1i128 << 7), (1i128 << 7) - 1),
            Self::UChar => (0, (1i128 << 8) - 1),
            Self::Short => (-(1i128 << 15), (1i128 << 15) - 1),
            Self::UShort => (0, (1i128 << 16) - 1),
            Self::Int => (-(1i128 << 31), (1i128 << 31) - 1),
            Self::UInt => (0, (1i128 << 32) - 1),
            Self::Long => (-(1i128 << 63), (1i128 << 63) - 1),
            Self::ULong => (0, (1i128 << 64) - 1),
        }
    }

    fn rank(self) -> u8 {
        match self {
            Self::Bool | Self::Char | Self::UChar | Self::Short | Self::UShort | Self::Int => 0,
            Self::UInt => 1,
            Self::Long => 2,
            Self::ULong => 3,
        }
    }

    fn promote(self) -> Self {
        match self {
            Self::Int | Self::UInt | Self::Long | Self::ULong => self,
            _ => Self::Int,
        }
    }

    fn bits(self) -> i128 {
        match self {
            Self::Long | Self::ULong => 64,
            _ => 32,
        }
    }

    fn is_signed_wide(self) -> bool {
        matches!(self, Self::Int | Self::Long)
    }
}

type Bound = (Option<i128>, Option<i128>, Option<IntType>);
const UNBOUNDED: Bound = (None, None, None);
const SAFE_UNTYPED: (i128, i128) = (0, (1i128 << 31) - 1);

fn known(a: Option<i128>) -> bool {
    a.is_some()
}

fn promote_opt(kind: Option<IntType>) -> Option<IntType> {
    kind.map(IntType::promote)
}

fn common_type(a: Option<IntType>, b: Option<IntType>) -> Option<IntType> {
    let (pa, pb) = (promote_opt(a)?, promote_opt(b)?);
    if pa.rank() >= pb.rank() {
        Some(pa)
    } else {
        Some(pb)
    }
}

fn fit(lo: Option<i128>, hi: Option<i128>, kind: Option<IntType>) -> Bound {
    match kind {
        None => match (lo, hi) {
            (Some(l), Some(h)) if SAFE_UNTYPED.0 <= l && l <= h && h <= SAFE_UNTYPED.1 => (Some(l), Some(h), None),
            _ => UNBOUNDED,
        },
        Some(k) => {
            let (tlo, thi) = k.range();
            match (lo, hi) {
                (Some(l), Some(h)) if tlo <= l && l <= h && h <= thi => (Some(l), Some(h), Some(k)),
                _ => (Some(tlo), Some(thi), Some(k)),
            }
        }
    }
}

fn fallback_for(kind: Option<IntType>) -> Bound {
    match kind {
        Some(k) => {
            let (tlo, thi) = k.range();
            (Some(tlo), Some(thi), Some(k))
        }
        None => UNBOUNDED,
    }
}

fn bit_length(v: i128) -> u32 {
    if v <= 0 {
        0
    } else {
        128 - v.leading_zeros()
    }
}

struct Rx {
    access: Regex,
    definition: Regex,
    assignment: Regex,
    assigned: Regex,
    token: Regex,
    as_type_int: Regex,
    as_type: Regex,
    output_metal: Regex,
    output_json: Regex,
    declared: Regex,
    write: Regex,
    int_lit: Regex,
    float_lit: Regex,
    ident: Regex,
    temp_var: Regex,
}

fn rx() -> &'static Rx {
    static RX: OnceLock<Rx> = OnceLock::new();
    RX.get_or_init(|| Rx {
        access: Regex::new(r"\b[a-z]+_c1\)\._m0\[([^\]]+)\]").unwrap(),
        definition: Regex::new(r"\b(u?int|u?short|u?long|u?char|bool)\s+(_\d+)\s*=\s*([^;]+);").unwrap(),
        assignment: Regex::new(
            r"(_\d+)\s*(?:<<|>>|[-+*/%&|^])?=(?:[^=]|$)|(_\d+)\s*(?:\+\+|--)|(?:\+\+|--)\s*(_\d+)\b",
        )
        .unwrap(),
        assigned: Regex::new(r"(_\d+)\s*(?:<<|>>|[-+*/%&|^])?=(?:[^=]|$)").unwrap(),
        token: Regex::new(
            r"^\s*(0[xX][0-9a-fA-F]+[uU]?|\d+\.\d*(?:[eE][-+]?\d+)?f?|\d+[uU]?|[A-Za-z_]\w*(?:\.\w+)*|\.\w+|<<|>>|<=|>=|==|!=|&&|\|\||[-+*/%&|^~!?:(),<>\[\]])",
        )
        .unwrap(),
        as_type_int: Regex::new(r"\bas_type<(u?(?:char|short|int|long)|bool)>\s*\(").unwrap(),
        as_type: Regex::new(r"\bas_type<\w+>\s*\(").unwrap(),
        output_metal: Regex::new(r"^[0-9a-f]{16}_b\w*\.metal$").unwrap(),
        output_json: Regex::new(r"^[0-9a-f]{16}_b\.json$").unwrap(),
        declared: Regex::new(r"^\s*\[\[id\(").unwrap(),
        write: Regex::new(r"^\s*(?:=(?:[^=]|$)|[-+*/%&|^]=|<<=|>>=|\+\+|--)").unwrap(),
        int_lit: Regex::new(r"^(?:0[xX][0-9a-fA-F]+[uU]?|\d+[uU]?)$").unwrap(),
        float_lit: Regex::new(r"^\d+\.\d*(?:[eE][-+]?\d+)?f?$").unwrap(),
        ident: Regex::new(r"^[A-Za-z_]\w*(?:\.\w+)*$").unwrap(),
        temp_var: Regex::new(r"^_\d+$").unwrap(),
    })
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn is_ident_or_dot(b: u8) -> bool {
    is_word_byte(b) || b == b'.'
}

fn definitions_of(source: &str) -> HashMap<String, (String, String)> {
    let r = rx();
    let bytes = source.as_bytes();
    let mut writes: HashMap<String, usize> = HashMap::new();
    let has_inc = source.contains("++") || source.contains("--");
    let re = if has_inc { &r.assignment } else { &r.assigned };
    for cap in re.captures_iter(source) {
        let m = cap.get(1).or_else(|| cap.get(2)).or_else(|| cap.get(3));
        if let Some(m) = m {
            // Emulate lookbehind `(?<![\w.])`
            let start = m.start();
            if start > 0 && is_ident_or_dot(bytes[start - 1]) {
                continue;
            }
            *writes.entry(m.as_str().to_string()).or_insert(0) += 1;
        }
    }
    let mut decls: HashMap<String, HashSet<(String, String)>> = HashMap::new();
    let mut counts: HashMap<String, usize> = HashMap::new();
    for cap in r.definition.captures_iter(source) {
        let kind = cap[1].to_string();
        let name = cap[2].to_string();
        let text = cap[3].trim().to_string();
        decls.entry(name.clone()).or_default().insert((kind, text));
        *counts.entry(name).or_insert(0) += 1;
    }
    let mut out = HashMap::new();
    for (name, set) in decls {
        if set.len() == 1 && writes.get(&name).copied().unwrap_or(0) == counts[&name] {
            out.insert(name, set.into_iter().next().unwrap());
        }
    }
    out
}

struct LazyDefs<'a> {
    source: &'a str,
    built: Option<HashMap<String, (String, String)>>,
}

impl<'a> LazyDefs<'a> {
    fn new(source: &'a str) -> Self {
        Self { source, built: None }
    }
    fn get(&mut self, name: &str) -> Option<&(String, String)> {
        if self.built.is_none() {
            self.built = Some(definitions_of(self.source));
        }
        self.built.as_ref().unwrap().get(name)
    }
}

fn tokenize(text: &str) -> Option<Vec<String>> {
    let r = rx();
    let t1 = r.as_type_int.replace_all(text, "as_type_${1}(");
    let t2 = r.as_type.replace_all(&t1, "as_type(");
    let s = t2.as_ref();
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < s.len() {
        let tail = &s[i..];
        if let Some(cap) = r.token.captures(tail) {
            let full = cap.get(0).unwrap();
            let tok = cap.get(1).unwrap();
            out.push(tok.as_str().to_string());
            i += full.end();
        } else {
            if !tail.trim().is_empty() {
                return None;
            }
            break;
        }
    }
    Some(out)
}

fn bin_prec(op: &str) -> Option<u8> {
    Some(match op {
        "||" => 1,
        "&&" => 2,
        "|" => 3,
        "^" => 4,
        "&" => 5,
        "==" | "!=" => 6,
        "<" | ">" | "<=" | ">=" => 7,
        "<<" | ">>" => 8,
        "+" | "-" => 9,
        "*" | "/" | "%" => 10,
        _ => return None,
    })
}

struct Interval<'a, 'b> {
    defs: &'a mut LazyDefs<'b>,
    memo: HashMap<String, Bound>,
    depth: usize,
    toks: Vec<String>,
    pos: usize,
}

impl<'a, 'b> Interval<'a, 'b> {
    fn new(defs: &'a mut LazyDefs<'b>) -> Self {
        Self {
            defs,
            memo: HashMap::new(),
            depth: 0,
            toks: Vec::new(),
            pos: 0,
        }
    }

    fn eval(&mut self, text: &str) -> Bound {
        let Some(toks) = tokenize(text) else {
            return UNBOUNDED;
        };
        self.toks = toks;
        self.pos = 0;
        match self.ternary() {
            Some(v) if self.pos == self.toks.len() => v,
            _ => UNBOUNDED,
        }
    }

    fn expression(&mut self, text: &str) -> (Option<i128>, Option<i128>) {
        let (lo, hi, _) = self.eval(text);
        (lo, hi)
    }

    fn eval_var(&mut self, name: &str) -> Bound {
        if let Some(&v) = self.memo.get(name) {
            return v;
        }
        if self.depth > 32 {
            return UNBOUNDED;
        }
        let Some((kind, text)) = self.defs.get(name).cloned() else {
            return UNBOUNDED;
        };
        self.memo.insert(name.to_string(), UNBOUNDED);
        self.depth += 1;
        let saved_toks = std::mem::take(&mut self.toks);
        let saved_pos = self.pos;
        let (lo, hi, _) = self.eval(&text);
        self.toks = saved_toks;
        self.pos = saved_pos;
        self.depth -= 1;

        let val = fit(lo, hi, IntType::from_name(&kind));
        self.memo.insert(name.to_string(), val);
        val
    }

    fn peek(&self) -> Option<&str> {
        self.toks.get(self.pos).map(|s| s.as_str())
    }

    fn take(&mut self) -> Option<String> {
        if self.pos >= self.toks.len() {
            return None;
        }
        let t = self.toks[self.pos].clone();
        self.pos += 1;
        Some(t)
    }

    fn take_eq(&mut self, want: &str) -> Option<()> {
        if self.peek() == Some(want) {
            self.pos += 1;
            Some(())
        } else {
            None
        }
    }

    fn ternary(&mut self) -> Option<Bound> {
        let cond = self.binary(1)?;
        if self.peek() != Some("?") {
            return Some(cond);
        }
        self.take_eq("?")?;
        let a = self.ternary()?;
        self.take_eq(":")?;
        let b = self.ternary()?;
        let t = common_type(a.2, b.2);
        let (al, ah, _) = fit(a.0, a.1, t);
        let (bl, bh, _) = fit(b.0, b.1, t);
        let lo = match (al, bl) {
            (Some(x), Some(y)) => Some(x.min(y)),
            _ => None,
        };
        let hi = match (ah, bh) {
            (Some(x), Some(y)) => Some(x.max(y)),
            _ => None,
        };
        Some((lo, hi, t))
    }

    fn binary(&mut self, level: u8) -> Option<Bound> {
        let mut left = self.unary()?;
        while let Some(op) = self.peek().and_then(|s| bin_prec(s).map(|p| (s.to_string(), p))) {
            if op.1 < level {
                break;
            }
            self.pos += 1;
            let right = self.binary(op.1 + 1)?;
            left = Self::combine(&op.0, left, right);
        }
        Some(left)
    }

    fn combine(op: &str, a: Bound, b: Bound) -> Bound {
        let (al, ah, at) = a;
        let (bl, bh, bt) = b;
        match op {
            "||" | "&&" | "==" | "!=" | "<" | ">" | "<=" | ">=" => (Some(0), Some(1), Some(IntType::Bool)),
            "<<" | ">>" => {
                let t = promote_opt(at);
                let bits = t.map_or(32, IntType::bits);
                let (Some(al), Some(ah), Some(bl), Some(bh)) = (al, ah, bl, bh) else {
                    return fallback_for(t);
                };
                if bl != bh || bl < 0 || bl >= bits {
                    return fallback_for(t);
                }
                if op == "<<" {
                    if al < 0 {
                        return fallback_for(t);
                    }
                    let (Some(nl), Some(nh)) = (al.checked_shl(bl as u32), ah.checked_shl(bl as u32)) else {
                        return fallback_for(t);
                    };
                    return fit(Some(nl), Some(nh), t);
                }
                if al < 0 && !matches!(t, Some(k) if k.is_signed_wide()) {
                    return fallback_for(t);
                }
                fit(Some(al >> (bl as u32)), Some(ah >> (bl as u32)), t)
            }
            _ => {
                let t = common_type(at, bt);
                let (al, ah, _) = fit(al, ah, t);
                let (bl, bh, _) = fit(bl, bh, t);
                let fallback = fallback_for(t);
                match op {
                    "+" => {
                        let (Some(al), Some(ah), Some(bl), Some(bh)) = (al, ah, bl, bh) else {
                            return fallback;
                        };
                        match (al.checked_add(bl), ah.checked_add(bh)) {
                            (Some(nl), Some(nh)) => fit(Some(nl), Some(nh), t),
                            _ => fallback,
                        }
                    }
                    "-" => {
                        let (Some(al), Some(ah), Some(bl), Some(bh)) = (al, ah, bl, bh) else {
                            return fallback;
                        };
                        match (al.checked_sub(bh), ah.checked_sub(bl)) {
                            (Some(nl), Some(nh)) => fit(Some(nl), Some(nh), t),
                            _ => fallback,
                        }
                    }
                    "*" => {
                        let (Some(al), Some(ah), Some(bl), Some(bh)) = (al, ah, bl, bh) else {
                            return fallback;
                        };
                        let (Some(p1), Some(p2), Some(p3), Some(p4)) = (
                            al.checked_mul(bl),
                            al.checked_mul(bh),
                            ah.checked_mul(bl),
                            ah.checked_mul(bh),
                        ) else {
                            return fallback;
                        };
                        let ps = [p1, p2, p3, p4];
                        fit(ps.iter().copied().min(), ps.iter().copied().max(), t)
                    }
                    "/" => {
                        let (Some(al), Some(ah), Some(bl), Some(bh)) = (al, ah, bl, bh) else {
                            return fallback;
                        };
                        if bl != bh || bl <= 0 || al < 0 {
                            return fallback;
                        }
                        fit(Some(al / bl), Some(ah / bl), t)
                    }
                    "%" => {
                        let (Some(bl), Some(bh)) = (bl, bh) else {
                            return fallback;
                        };
                        if bl != bh || bl <= 0 {
                            return fallback;
                        }
                        if let Some(x) = al {
                            if x >= 0 {
                                let hi = ah.map_or(bl - 1, |h| h.min(bl - 1));
                                return fit(Some(0), Some(hi), t);
                            }
                        }
                        fit(Some(-(bl - 1)), Some(bl - 1), t)
                    }
                    "&" => {
                        let mut caps = Vec::new();
                        if let (Some(l), Some(h)) = (al, ah) {
                            if l >= 0 {
                                caps.push(h);
                            }
                        }
                        if let (Some(l), Some(h)) = (bl, bh) {
                            if l >= 0 {
                                caps.push(h);
                            }
                        }
                        match caps.into_iter().min() {
                            Some(m) => fit(Some(0), Some(m), t),
                            None => fallback,
                        }
                    }
                    "|" | "^" => {
                        let (Some(al), Some(ah), Some(bl), Some(bh)) = (al, ah, bl, bh) else {
                            return fallback;
                        };
                        if al < 0 || bl < 0 {
                            return fallback;
                        }
                        let bits = bit_length(ah.max(bh));
                        if bits >= 127 {
                            return fallback;
                        }
                        fit(Some(0), Some((1i128 << bits) - 1), t)
                    }
                    _ => UNBOUNDED,
                }
            }
        }
    }

    fn unary(&mut self) -> Option<Bound> {
        match self.peek() {
            Some("-") => {
                self.pos += 1;
                let (lo, hi, kind) = self.unary()?;
                let pt = promote_opt(kind);
                let (Some(lo), Some(hi)) = (lo, hi) else {
                    return Some(fallback_for(pt));
                };
                match (hi.checked_neg(), lo.checked_neg()) {
                    (Some(nl), Some(nh)) => Some(fit(Some(nl), Some(nh), pt)),
                    _ => Some(fallback_for(pt)),
                }
            }
            Some("+") => {
                self.pos += 1;
                let (lo, hi, kind) = self.unary()?;
                Some(fit(lo, hi, promote_opt(kind)))
            }
            Some("!") => {
                self.pos += 1;
                let _ = self.unary()?;
                Some((Some(0), Some(1), Some(IntType::Bool)))
            }
            Some("~") | Some("*") => {
                self.pos += 1;
                let _ = self.unary()?;
                Some(UNBOUNDED)
            }
            _ => {
                let p = self.primary()?;
                self.postfix(p)
            }
        }
    }

    fn postfix(&mut self, mut val: Bound) -> Option<Bound> {
        while let Some(tok) = self.peek() {
            if tok == "[" {
                self.pos += 1;
                let _ = self.ternary()?;
                self.take_eq("]")?;
                val = UNBOUNDED;
            } else if tok.starts_with('.') {
                self.pos += 1;
                val = UNBOUNDED;
            } else {
                break;
            }
        }
        Some(val)
    }

    fn primary(&mut self) -> Option<Bound> {
        let r = rx();
        let t = self.take()?;
        if t == "(" {
            let v = self.ternary()?;
            self.take_eq(")")?;
            return Some(v);
        }
        if r.int_lit.is_match(&t) {
            let u = t.ends_with('u') || t.ends_with('U');
            let raw = if u { &t[..t.len() - 1] } else { t.as_str() };
            let v = if let Some(h) = raw.strip_prefix("0x").or_else(|| raw.strip_prefix("0X")) {
                u128::from_str_radix(h, 16).ok()?
            } else if raw.len() > 1 && raw.starts_with('0') {
                u128::from_str_radix(&raw[1..], 8).ok()?
            } else {
                raw.parse::<u128>().ok()?
            };
            if u {
                if v <= 0xffff_ffff {
                    return Some((Some(v as i128), Some(v as i128), Some(IntType::UInt)));
                }
                if v <= 0xffff_ffff_ffff_ffff {
                    return Some((Some(v as i128), Some(v as i128), Some(IntType::ULong)));
                }
                return Some(UNBOUNDED);
            }
            let is_hex_oct = raw.starts_with("0x") || raw.starts_with("0X") || (raw.len() > 1 && raw.starts_with('0'));
            if v <= 0x7fff_ffff {
                return Some((Some(v as i128), Some(v as i128), Some(IntType::Int)));
            }
            if is_hex_oct && v <= 0xffff_ffff {
                return Some((Some(v as i128), Some(v as i128), Some(IntType::UInt)));
            }
            if v <= 0x7fff_ffff_ffff_ffff {
                return Some((Some(v as i128), Some(v as i128), Some(IntType::Long)));
            }
            if is_hex_oct && v <= 0xffff_ffff_ffff_ffff {
                return Some((Some(v as i128), Some(v as i128), Some(IntType::ULong)));
            }
            return Some(UNBOUNDED);
        }
        if r.float_lit.is_match(&t) {
            return Some(UNBOUNDED);
        }
        if !r.ident.is_match(&t) {
            return None;
        }
        if self.peek() == Some("(") {
            self.pos += 1;
            let mut args = Vec::new();
            if self.peek() != Some(")") {
                args.push(self.ternary()?);
                while self.peek() == Some(",") {
                    self.pos += 1;
                    args.push(self.ternary()?);
                }
            }
            self.take_eq(")")?;
            return Some(Self::call(&t, &args));
        }
        if r.temp_var.is_match(&t) {
            return Some(self.eval_var(&t));
        }
        if t == "true" {
            return Some((Some(1), Some(1), Some(IntType::Bool)));
        }
        if t == "false" {
            return Some((Some(0), Some(0), Some(IntType::Bool)));
        }
        Some(UNBOUNDED)
    }

    fn call(name: &str, args: &[Bound]) -> Bound {
        if let Some(tname) = name.strip_prefix("as_type_") {
            if args.len() == 1 {
                if let Some(k) = IntType::from_name(tname) {
                    let (tlo, thi) = k.range();
                    return (Some(tlo), Some(thi), Some(k));
                }
            }
            return UNBOUNDED;
        }
        if let Some(k) = IntType::from_name(name) {
            if args.len() == 1 {
                let (lo, hi, _) = args[0];
                return fit(lo, hi, Some(k));
            }
            return UNBOUNDED;
        }
        match (name, args.len()) {
            ("min" | "max", 2) => {
                let (al, ah, at) = args[0];
                let (bl, bh, bt) = args[1];
                if let (Some(ka), Some(kb)) = (at, bt) {
                    if ka != kb {
                        return UNBOUNDED;
                    }
                }
                let t = at.or(bt);
                let (al, ah, _) = fit(al, ah, t);
                let (bl, bh, _) = fit(bl, bh, t);
                if name == "min" {
                    let lo = match (al, bl) {
                        (Some(x), Some(y)) => Some(x.min(y)),
                        _ => None,
                    };
                    let hi = [ah, bh].into_iter().flatten().min();
                    (lo, hi, t)
                } else {
                    let lo = [al, bl].into_iter().flatten().max();
                    let hi = match (ah, bh) {
                        (Some(x), Some(y)) => Some(x.max(y)),
                        _ => None,
                    };
                    (lo, hi, t)
                }
            }
            ("clamp", 3) => {
                let (_, _, xt) = args[0];
                let (ll, lh, lt) = args[1];
                let (hl, hh, ht) = args[2];
                let mut t: Option<IntType> = None;
                for k in [xt, lt, ht].into_iter().flatten() {
                    if let Some(prev) = t {
                        if prev != k {
                            return UNBOUNDED;
                        }
                    } else {
                        t = Some(k);
                    }
                }
                let (ll, lh, _) = fit(ll, lh, t);
                let (hl, hh, _) = fit(hl, hh, t);
                match (lh, hl) {
                    (Some(a), Some(b)) if a <= b => (ll, hh, t),
                    _ => fallback_for(t),
                }
            }
            _ => UNBOUNDED,
        }
    }
}

fn normalize_newlines(bytes: &[u8]) -> Option<String> {
    let s = std::str::from_utf8(bytes).ok()?;
    if !s.contains('\r') {
        return Some(s.to_string());
    }
    Some(s.replace("\r\n", "\n").replace('\r', "\n"))
}

fn c1_span_of(refl: Option<&[u8]>) -> Option<i128> {
    let data = refl?;
    let s = normalize_newlines(data)?;
    let v: Value = serde_json::from_str(&s).ok()?;
    let c1_hex = v.get("c1").and_then(|x| x.as_str()).unwrap_or("");
    let length = (c1_hex.len() / 2) as i128;
    Some(((length + 255) / 256) * 256 + 256)
}

fn c1_unproven(source: &str, refl: Option<&[u8]>) -> bool {
    let r = rx();
    let mut accesses: HashSet<String> = HashSet::new();
    for cap in r.access.captures_iter(source) {
        accesses.insert(cap[1].to_string());
    }
    if accesses.is_empty() {
        return false;
    }
    let Some(span) = c1_span_of(refl) else {
        return true;
    };
    let mut defs = LazyDefs::new(source);
    for idx in accesses {
        let (lo, hi) = Interval::new(&mut defs).expression(&idx);
        if !known(lo) || !known(hi) || lo.unwrap() < 0 || 16 * (hi.unwrap() + 1) > span {
            return true;
        }
    }
    false
}

fn cached_regex(pat: &str) -> Option<Regex> {
    const MAX_CACHED_REGEX: usize = 4096;
    static CACHE: OnceLock<Mutex<HashMap<String, Regex>>> = OnceLock::new();
    let map = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(g) = map.lock() {
        if let Some(r) = g.get(pat) {
            return Some(r.clone());
        }
    }
    let compiled = Regex::new(pat).ok()?;
    if let Ok(mut g) = map.lock() {
        if g.len() >= MAX_CACHED_REGEX {
            g.clear();
        }
        g.insert(pat.to_string(), compiled.clone());
    }
    Some(compiled)
}

fn uses_of(source: &str, name: &str) -> (usize, usize) {
    if name.is_empty() {
        return (0, 0);
    }
    let bytes = source.as_bytes();
    let nb = name.as_bytes();
    if !is_word_byte(nb[0]) || !is_word_byte(nb[nb.len() - 1]) {
        let esc = regex::escape(name);
        let Some(re1) = cached_regex(&format!(r"\b{esc}\b")) else { return (0, 0); };
        let Some(re2) = cached_regex(&format!(r"\b{esc}\s*\[\[id\(")) else { return (0, 0); };
        return (re1.find_iter(source).count(), re2.find_iter(source).count());
    }
    let r = rx();
    let mut uses = 0usize;
    let mut declared = 0usize;
    let mut start = 0usize;
    while let Some(pos) = source[start..].find(name) {
        let i = start + pos;
        let j = i + name.len();
        let left_ok = i == 0 || !is_word_byte(bytes[i - 1]);
        let right_ok = j >= bytes.len() || !is_word_byte(bytes[j]);
        if left_ok && right_ok {
            uses += 1;
            if r.declared.is_match(&source[j..]) {
                declared += 1;
            }
        }
        start = i + 1;
    }
    (uses, declared)
}

fn cb_tokens(refl: Option<&[u8]>, metal: Option<&[u8]>, kind_cbuf: &str, kind_sbuf: &str) -> String {
    let Some(refl_bytes) = refl else {
        return String::new();
    };
    let Some(rs) = normalize_newlines(refl_bytes) else {
        return String::new();
    };
    let Ok(v) = serde_json::from_str::<Value>(&rs) else {
        return String::new();
    };
    let Some(bindings) = v.get("bindings").and_then(|x| x.as_array()) else {
        return String::new();
    };
    if !bindings.iter().any(|b| {
        let k = b.get("kind").and_then(|x| x.as_str()).unwrap_or("");
        k == kind_cbuf || k == kind_sbuf
    }) {
        return String::new();
    }
    let Some(metal_bytes) = metal else {
        return String::new();
    };
    let Some(source) = normalize_newlines(metal_bytes) else {
        return String::new();
    };

    let r = rx();
    let bytes = source.as_bytes();
    let mut defs = LazyDefs::new(&source);
    let mut extents: BTreeMap<i64, i128> = BTreeMap::new();
    let mut unwritten: BTreeSet<i64> = BTreeSet::new();

    for b in bindings {
        let kind = b.get("kind").and_then(|x| x.as_str()).unwrap_or("");
        let Some(reg) = b.get("reg").and_then(|x| x.as_i64()) else {
            continue;
        };
        let Some(msl_name) = b.get("msl_name").and_then(|x| x.as_str()) else {
            continue;
        };
        if kind == kind_cbuf {
            let (uses, declared) = uses_of(&source, msl_name);
            let pat = format!(r"\(\*spvDescriptorSet0\.{}\)\._m0\[([^\]]+)\]", regex::escape(msl_name));
            let Some(re) = cached_regex(&pat) else { continue };
            let reads: Vec<String> = re.captures_iter(&source).map(|c| c[1].to_string()).collect();
            if uses != reads.len() + declared {
                continue;
            }
            let uniq: HashSet<String> = reads.into_iter().collect();
            let mut high: Option<i128> = Some(-1);
            for idx in uniq {
                let (lo, top) = Interval::new(&mut defs).expression(&idx);
                if !known(lo) || !known(top) || lo.unwrap() < 0 {
                    high = None;
                    break;
                }
                high = Some(high.unwrap().max(top.unwrap()));
            }
            if let Some(h) = high {
                let span = 16 * (h + 1);
                if span < MAX_CB_BYTES {
                    extents.insert(reg, span);
                }
            }
        } else if kind == kind_sbuf {
            let full = format!("spvDescriptorSet0.{msl_name}");
            let esc = regex::escape(&full);
            let Some(re_ptr) = cached_regex(&format!(r"\(\*{esc}\b")) else { continue };
            let Some(re_all) = cached_regex(&format!(r"{esc}\b")) else { continue };
            let mut ok = true;
            for m in re_ptr.find_iter(&source) {
                let start = m.start();
                if start > 0 && bytes[start - 1] == b'&' {
                    ok = false;
                    break;
                }
                let after = &source[m.end()..];
                if !after.starts_with(")._m0[") {
                    ok = false;
                    break;
                }
                let mut j = m.end() + ")._m0".len();
                let mut depth = 0i32;
                while j < bytes.len() {
                    let c = bytes[j];
                    if c == b'[' {
                        depth += 1;
                    } else if c == b']' {
                        depth -= 1;
                    } else if depth == 0 && !(c == b'.' || is_word_byte(c)) {
                        break;
                    }
                    j += 1;
                }
                if r.write.is_match(&source[j..]) {
                    ok = false;
                    break;
                }
            }
            if ok && re_all.find_iter(&source).count() == re_ptr.find_iter(&source).count() {
                unwritten.insert(reg);
            }
        }
    }

    let mut parts: Vec<String> = extents.into_iter().map(|(r, n)| format!("{r}:{n}")).collect();
    parts.extend(unwritten.into_iter().map(|r| format!("s{r}")));
    parts.join(" ")
}

fn read_table_head(lib_path: &Path) -> String {
    let s = lib_path.to_string_lossy();
    let trimmed = s.trim_end_matches('/');
    let stripped = trimmed.strip_suffix(".img").unwrap_or(trimmed);
    let base = Path::new(stripped)
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    let img_path = Path::new(&format!("{stripped}.img")).to_path_buf();
    let folder_path = Path::new(stripped).to_path_buf();
    let stamp_text = if img_path.is_file() && !folder_path.join("inputs.tsv").is_file() {
        RomfsImage::open(&img_path)
            .ok()
            .and_then(|im| im.read_entry_by_name("inputs.tsv").ok())
            .and_then(|b| String::from_utf8(b).ok())
    } else {
        fs::read_to_string(folder_path.join("inputs.tsv")).ok()
    };
    let inputs = stamp_text
        .and_then(|t| {
            t.lines()
                .filter(|l| !l.starts_with('#'))
                .find_map(|l| l.split_once('\t').filter(|(k, _)| *k == "inputs").map(|(_, v)| v.to_string()))
        })
        .unwrap_or_else(|| "none".to_string());
    format!("# chain {base} inputs {inputs}")
}

fn write_table_if_changed(lib_path: &Path, out: &Path, lines: &[String]) -> Result<()> {
    let head = read_table_head(lib_path);
    let mut text = String::with_capacity(head.len() + 1 + lines.iter().map(|l| l.len() + 1).sum::<usize>());
    text.push_str(&head);
    text.push('\n');
    for l in lines {
        text.push_str(l);
        text.push('\n');
    }
    if let Ok(existing) = fs::read_to_string(out) {
        if existing == text {
            return Ok(());
        }
    }
    if let Some(p) = out.parent() {
        if !p.as_os_str().is_empty() {
            fs::create_dir_all(p)?;
        }
    }
    let tmp = out.with_file_name(format!(
        ".{}.{}.tmp",
        out.file_name().and_then(|s| s.to_str()).unwrap_or("table"),
        std::process::id()
    ));
    if let Err(err) = fs::write(&tmp, text) {
        let _ = fs::remove_file(&tmp);
        return Err(err).with_context(|| format!("write {}", tmp.display()));
    }
    if let Err(err) = fs::rename(&tmp, out) {
        let _ = fs::remove_file(&tmp);
        return Err(err).with_context(|| format!("rename {} -> {}", tmp.display(), out.display()));
    }
    Ok(())
}

pub fn cmd_shader_tables(
    lib: &Path,
    c1_out: Option<&Path>,
    cb_out: Option<&Path>,
    kind_cbuf: &str,
    kind_sbuf: &str,
) -> Result<()> {
    let s = lib.to_string_lossy();
    let stripped = s.strip_suffix(".img").unwrap_or(&s);
    let folder = Path::new(stripped);
    let img_path_buf = Path::new(stripped).with_file_name(format!(
        "{}.img",
        Path::new(stripped).file_name().unwrap_or_default().to_string_lossy()
    ));
    let img_path = img_path_buf.as_path();
    let use_img = img_path.is_file() && !folder.join("inputs.tsv").is_file();
    let img = if use_img {
        Some(RomfsImage::open(img_path)?)
    } else {
        None
    };

    let all_names: Vec<String> = if let Some(im) = &img {
        let mut v: Vec<String> = im.file_entries().into_iter().map(|e| e.name.clone()).collect();
        v.sort();
        v
    } else {
        let mut v: Vec<String> = fs::read_dir(folder)?
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        v.sort();
        v
    };

    let read_opt = |name: &str| -> Option<Vec<u8>> {
        if let Some(im) = &img {
            im.read_entry_by_name(name).ok()
        } else {
            fs::read(folder.join(name)).ok()
        }
    };

    let r = rx();
    let threads = default_threads();

    if let (Some(c1_path), Some(cb_path)) = (c1_out, cb_out) {
        // Fused single pass: read each shader's `_b.metal` and `_b.json` at most once.
        let mut work_map: BTreeMap<String, (Option<String>, bool)> = BTreeMap::new();
        let mut extra_metals: Vec<String> = Vec::new();
        for name in &all_names {
            if r.output_metal.is_match(name) {
                if let Some(key) = name.strip_suffix("_b.metal") {
                    work_map.entry(key.to_string()).or_default().0 = Some(name.clone());
                } else {
                    extra_metals.push(name.clone());
                }
            } else if r.output_json.is_match(name) {
                if let Some(key) = name.strip_suffix("_b.json") {
                    work_map.entry(key.to_string()).or_default().1 = true;
                }
            }
        }
        let work_items: Vec<(String, Option<String>, bool)> = work_map
            .into_iter()
            .map(|(k, (m, j))| (k, m, j))
            .collect();
        let fused_hits = par_map(&work_items, threads, |_, (key, metal_opt, has_json)| {
            let metal = metal_opt.as_deref().and_then(read_opt);
            let refl = if *has_json || metal_opt.is_some() {
                read_opt(&format!("{key}_b.json"))
            } else {
                None
            };
            let c1_hit = if metal_opt.is_some() {
                metal
                    .as_deref()
                    .and_then(normalize_newlines)
                    .map(|src| c1_unproven(&src, refl.as_deref()))
                    .unwrap_or(false)
            } else {
                false
            };
            let cb_row = if *has_json {
                let toks = cb_tokens(refl.as_deref(), metal.as_deref(), kind_cbuf, kind_sbuf);
                if toks.is_empty() {
                    None
                } else {
                    Some(format!("{key}\t{toks}"))
                }
            } else {
                None
            };
            (if c1_hit { Some(key.clone()) } else { None }, cb_row)
        });
        let extra_hits = par_map(&extra_metals, threads, |_, name| -> Option<String> {
            let key = name.strip_suffix(".metal")?;
            let metal = read_opt(name)?;
            let source = normalize_newlines(&metal)?;
            let refl = read_opt(&format!("{key}_b.json"));
            if c1_unproven(&source, refl.as_deref()) {
                Some(key.to_string())
            } else {
                None
            }
        });
        let mut keys: Vec<String> = fused_hits.iter().filter_map(|(k, _)| k.clone()).collect();
        keys.extend(extra_hits.into_iter().flatten());
        keys.sort();
        write_table_if_changed(lib, c1_path, &keys)?;
        println!("not proven bounded: {} shaders", keys.len());

        let rows: Vec<String> = fused_hits.into_iter().filter_map(|(_, r)| r).collect();
        let slots: usize = rows.iter().map(|r| r.matches(':').count()).sum();
        let ro: usize = rows
            .iter()
            .map(|r| {
                r.split_once('\t')
                    .map(|(_, rest)| {
                        rest.split(' ')
                            .filter(|t| t.starts_with('s') && t[1..].bytes().all(|b| b.is_ascii_digit()) && t.len() > 1)
                            .count()
                    })
                    .unwrap_or(0)
            })
            .sum();
        let mut lines = Vec::with_capacity(rows.len() + 1);
        lines.push("# shader key, then reg:bytes for each uniform slot whose reads stay inside its first bytes, and s<reg> for each storage slot it never writes (cb_extent.py)".to_string());
        lines.extend(rows);
        write_table_if_changed(lib, cb_path, &lines)?;
        println!("bounded uniform reads: {slots} slots; storage slots never written: {ro}; {} shaders", lines.len() - 1);
        return Ok(());
    }

    if let Some(out) = c1_out {
        let metals: Vec<String> = all_names
            .iter()
            .filter(|n| r.output_metal.is_match(n))
            .cloned()
            .collect();
        let hits = par_map(&metals, threads, |_, name| -> Option<String> {
            let key = name
                .strip_suffix("_b.metal")
                .or_else(|| name.strip_suffix(".metal"))?;
            let metal = read_opt(name)?;
            let source = normalize_newlines(&metal)?;
            let refl = read_opt(&format!("{key}_b.json"));
            if c1_unproven(&source, refl.as_deref()) {
                Some(key.to_string())
            } else {
                None
            }
        });
        let keys: Vec<String> = hits.into_iter().flatten().collect();
        write_table_if_changed(lib, out, &keys)?;
        println!("not proven bounded: {} shaders", keys.len());
    }

    if let Some(out) = cb_out {
        let jsons: Vec<String> = all_names
            .iter()
            .filter(|n| r.output_json.is_match(n))
            .cloned()
            .collect();
        let rows_opt = par_map(&jsons, threads, |_, name| -> Option<String> {
            let key = name.strip_suffix("_b.json")?;
            let refl = read_opt(name)?;
            let metal = read_opt(&format!("{key}_b.metal"));
            let toks = cb_tokens(Some(&refl), metal.as_deref(), kind_cbuf, kind_sbuf);
            if toks.is_empty() {
                None
            } else {
                Some(format!("{key}\t{toks}"))
            }
        });
        let rows: Vec<String> = rows_opt.into_iter().flatten().collect();
        let slots: usize = rows.iter().map(|r| r.matches(':').count()).sum();
        let ro: usize = rows
            .iter()
            .map(|r| {
                r.split_once('\t')
                    .map(|(_, rest)| {
                        rest.split(' ')
                            .filter(|t| t.starts_with('s') && t[1..].bytes().all(|b| b.is_ascii_digit()) && t.len() > 1)
                            .count()
                    })
                    .unwrap_or(0)
            })
            .sum();
        let mut lines = Vec::with_capacity(rows.len() + 1);
        lines.push("# shader key, then reg:bytes for each uniform slot whose reads stay inside its first bytes, and s<reg> for each storage slot it never writes (cb_extent.py)".to_string());
        lines.extend(rows);
        write_table_if_changed(lib, out, &lines)?;
        println!("bounded uniform reads: {slots} slots; storage slots never written: {ro}; {} shaders", lines.len() - 1);
    }
    Ok(())
}
