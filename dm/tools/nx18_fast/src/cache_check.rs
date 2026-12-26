use crate::ffi;
use crate::par::{default_threads, par_map};
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::os::unix::fs::FileExt;
use std::path::Path;

#[derive(Deserialize)]
pub struct CacheCheckSpec {
    pub dm_dir: String,
    pub keys: Vec<String>,
    /// key -> package file name
    pub loc: HashMap<String, String>,
    /// key -> sorted list of paired pixel keys
    #[serde(default)]
    pub pairs: HashMap<String, Vec<String>>,
    /// key -> pre-encoded dmsh_facts row bytes (UTF-8)
    #[serde(default)]
    pub facts: HashMap<String, String>,
    /// key -> pre-encoded map row bytes (UTF-8, including conflicts if any)
    #[serde(default)]
    pub map_rows: HashMap<String, String>,
    /// pkg_name -> rule source string
    #[serde(default)]
    pub rule_sources: HashMap<String, String>,
    #[serde(default)]
    pub dual_want: HashSet<String>,
    pub tool_fp: String,
    pub code_fp: String,
    pub profile_rows: String,
    pub cas_db: String,
    /// labels active: ["mac"], ["ios"], or ["mac", "ios"]
    pub labels: Vec<String>,
    /// target names compiled: ["mac"], ["ios"], or ["mac", "ios"]
    pub targets: Vec<String>,
    #[serde(default)]
    pub out_json: Option<String>,
}

#[derive(Serialize)]
pub struct CacheCheckOut {
    pub digests: HashMap<String, String>,
    pub rule_fps: HashMap<String, String>,
    pub hits: Vec<String>,
    pub reasons: HashMap<String, String>,
    pub missing_keys: Vec<String>,
    pub stats: HashMap<String, usize>,
}

fn find_marker(hay: &[u8], needle: &[u8]) -> Vec<usize> {
    let mut offs = Vec::new();
    let n = needle.len();
    if hay.len() < n {
        return offs;
    }
    let first = needle[0];
    let mut i = 0usize;
    let limit = hay.len() - n;
    while i <= limit {
        if let Some(rel) = hay[i..=limit].iter().position(|&b| b == first) {
            let pos = i + rel;
            if &hay[pos..pos + n] == needle {
                offs.push(pos);
                i = pos + n;
            } else {
                i = pos + 1;
            }
        } else {
            break;
        }
    }
    offs
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0xf) as usize] as char);
    }
    s
}

fn index_package(path: &Path) -> Result<(File, HashMap<String, (u64, u64)>)> {
    let f = File::open(path).with_context(|| format!("open package {}", path.display()))?;
    let len = f.metadata()?.len();
    if len == 0 {
        return Ok((f, HashMap::new()));
    }
    // mmap read-only to avoid copying multi-GB packages into heap
    let ptr = unsafe {
        libc::mmap(
            std::ptr::null_mut(),
            len as usize,
            libc::PROT_READ,
            libc::MAP_SHARED,
            std::os::unix::io::AsRawFd::as_raw_fd(&f),
            0,
        )
    };
    if ptr == libc::MAP_FAILED {
        anyhow::bail!("mmap failed for {}", path.display());
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr as *const u8, len as usize) };
    let mut offs = find_marker(slice, b"BTCDBTCD");
    offs.push(len as usize);
    let mut map = HashMap::with_capacity(offs.len().saturating_sub(1));
    for w in offs.windows(2) {
        let o = w[0];
        let e = w[1];
        if o + 16 <= slice.len() {
            let k = hex_encode(&slice[o + 8..o + 16]);
            map.insert(k, (o as u64, e as u64));
        }
    }
    unsafe { libc::munmap(ptr, len as usize) };
    Ok((f, map))
}

fn compute_shader_digest(
    key: &str,
    rec: &[u8],
    spec: &CacheCheckSpec,
    rule_src: &[u8],
) -> String {
    let map_row = spec.map_rows.get(key).map(|s| s.as_bytes()).unwrap_or(b"missing");
    let pc = spec.facts.get(key).map(|s| s.as_bytes()).unwrap_or(b"missing");
    let pairs_str = spec
        .pairs
        .get(key)
        .map(|v| {
            let mut s = v.clone();
            s.sort();
            s.join(",")
        })
        .unwrap_or_default();
    let dual = if spec.dual_want.contains(key) { b"1" } else { b"0" };

    let mut h = Sha256::new();
    h.update(b"record\0");
    h.update(rec);
    h.update(b"\0map\0");
    h.update(map_row);
    h.update(b"\0pc\0");
    h.update(pc);
    h.update(b"\0tools\0");
    h.update(spec.tool_fp.as_bytes());
    h.update(b"\0code\0");
    h.update(spec.code_fp.as_bytes());
    h.update(b"\0rule\0");
    h.update(rule_src);
    h.update(b"\0profile\0");
    h.update(spec.profile_rows.as_bytes());
    h.update(b"\0pairs\0");
    h.update(pairs_str.as_bytes());
    h.update(b"\0dual\0");
    h.update(dual);
    hex_encode(&h.finalize())
}

pub fn cmd_cache_check(spec_path: &Path) -> Result<()> {
    let raw = fs::read(spec_path)?;
    let spec: CacheCheckSpec = serde_json::from_slice(&raw)?;
    let threads = default_threads();

    // Collect distinct package names needed (keys + paired pixel shaders)
    let mut pkg_names: HashSet<String> = HashSet::new();
    let mut need_keys: HashSet<String> = spec.keys.iter().cloned().collect();
    for ps_list in spec.pairs.values() {
        for p in ps_list {
            need_keys.insert(p.clone());
        }
    }
    for k in &need_keys {
        if let Some(n) = spec.loc.get(k) {
            pkg_names.insert(n.clone());
        }
    }

    let pkg_vec: Vec<String> = pkg_names.into_iter().collect();
    let dm_dir = Path::new(&spec.dm_dir);
    let indexed = par_map(&pkg_vec, threads, |_, name| {
        let res = index_package(&dm_dir.join(name));
        (name.clone(), res)
    });
    let mut pkgs: HashMap<String, (File, HashMap<String, (u64, u64)>)> = HashMap::new();
    for (name, res) in indexed {
        pkgs.insert(name, res?);
    }

    // Check for any missing record in packages
    let mut missing_keys = Vec::new();
    for k in &spec.keys {
        let Some(pkg) = spec.loc.get(k) else {
            missing_keys.push(k.clone());
            continue;
        };
        if !pkgs[pkg].1.contains_key(k) {
            missing_keys.push(k.clone());
        }
    }
    if !missing_keys.is_empty() {
        let out = CacheCheckOut {
            digests: HashMap::new(),
            rule_fps: HashMap::new(),
            hits: Vec::new(),
            reasons: HashMap::new(),
            missing_keys,
            stats: HashMap::new(),
        };
        let json = serde_json::to_vec(&out)?;
        if let Some(p) = &spec.out_json {
            fs::write(p, json)?;
        } else {
            use std::io::Write;
            std::io::stdout().write_all(&json)?;
        }
        return Ok(());
    }

    // Compute plain digests in parallel for all needed keys present in loc
    let plain_key_list: Vec<String> = need_keys
        .into_iter()
        .filter(|k| spec.loc.contains_key(k))
        .collect();
    let plain_results = par_map(&plain_key_list, threads, |_, key| {
        let pkg = &spec.loc[key];
        let (f, recs) = &pkgs[pkg];
        let (o, e) = recs[key];
        let mut buf = vec![0u8; (e - o) as usize];
        let _ = f.read_exact_at(&mut buf, o);
        let rule_src = spec
            .rule_sources
            .get(pkg)
            .map(|s| s.as_bytes())
            .unwrap_or(b"");
        let d = compute_shader_digest(key, &buf, &spec, rule_src);
        (key.clone(), d)
    });
    let plain_digests: HashMap<String, String> = plain_results.into_iter().collect();

    // Compute final digests (with pair_keyed) and rule_fps
    let mut digests: HashMap<String, String> = HashMap::with_capacity(spec.keys.len());
    let mut rule_fps: HashMap<String, String> = HashMap::with_capacity(spec.keys.len());
    for key in &spec.keys {
        let mut d = plain_digests[key].clone();
        if let Some(ps_list) = spec.pairs.get(key) {
            if !ps_list.is_empty() {
                let mut sorted = ps_list.clone();
                sorted.sort();
                let pds: Vec<&str> = sorted
                    .iter()
                    .map(|p| plain_digests.get(p).map(|s| s.as_str()).unwrap_or("missing"))
                    .collect();
                let mut h = Sha256::new();
                h.update(d.as_bytes());
                h.update(b"\0");
                h.update(pds.join(",").as_bytes());
                d = hex_encode(&h.finalize());
            }
        }
        digests.insert(key.clone(), d);

        let pkg = &spec.loc[key];
        let rule_src = spec
            .rule_sources
            .get(pkg)
            .map(|s| s.as_bytes())
            .unwrap_or(b"");
        let pairs_joined = spec
            .pairs
            .get(key)
            .map(|v| {
                let mut s = v.clone();
                s.sort();
                s.join(",")
            })
            .unwrap_or_default();
        let mut h = Sha256::new();
        h.update(rule_src);
        h.update(pairs_joined.as_bytes());
        rule_fps.insert(key.clone(), hex_encode(&h.finalize()));
    }

    // Load all existing entry names from cas_db in ONE sequential scan (far faster than 63k B-tree lookups!)
    let mut entry_set: HashSet<String> = HashSet::new();
    let mut index_blobs: HashMap<String, Vec<u8>> = HashMap::new();
    let db_path = Path::new(&spec.cas_db);
    if db_path.is_file() {
        if let Ok(db) = ffi::SqliteDb::open_readonly(db_path) {
            if let Ok(stmt) = db.prepare("SELECT name FROM entry") {
                while let Ok(ffi::SQLITE_ROW) = stmt.step() {
                    if let Some(name) = stmt.col_text(0) {
                        entry_set.insert(name);
                    }
                }
            }
            // Only fetch index/*.json for cache misses
            let mut misses: Vec<&String> = Vec::new();
            for key in &spec.keys {
                let d = &digests[key];
                let mut all_ok = true;
                for label in &spec.labels {
                    if !entry_set.contains(&format!("shader/{d}/{label}/{key}_b.json")) {
                        all_ok = false;
                        break;
                    }
                    if label == "mac" && !entry_set.contains(&format!("shader/{d}/mac/{key}_b.metal")) {
                        all_ok = false;
                        break;
                    }
                    if spec.targets.iter().any(|t| t == label)
                        && !entry_set.contains(&format!("shader/{d}/{label}/{key}_b.metallib"))
                    {
                        all_ok = false;
                        break;
                    }
                }
                if !all_ok {
                    misses.push(key);
                }
            }
            if !misses.is_empty() {
                // Determine blob codec schema
                let mut has_data = false;
                if let Ok(ti) = db.prepare("PRAGMA main.table_info(blob)") {
                    while let Ok(ffi::SQLITE_ROW) = ti.step() {
                        if ti.col_text(1).as_deref() == Some("data") {
                            has_data = true;
                        }
                    }
                }
                let sql = if has_data {
                    "SELECT 0, b.data FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name=?"
                } else {
                    "SELECT b.codec, b.payload FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name=?"
                };
                if let Ok(stmt) = db.prepare(sql) {
                    for key in misses {
                        let name = format!("index/{key}.json");
                        if !entry_set.contains(&name) {
                            continue;
                        }
                        stmt.reset();
                        if stmt.bind_text(1, &name).is_ok()
                            && matches!(stmt.step(), Ok(ffi::SQLITE_ROW))
                        {
                            let codec = stmt.col_int(0);
                            let blob = stmt.col_blob(1);
                            let decoded = match codec {
                                0 => Some(blob),
                                #[cfg(has_zstd)]
                                1 => ffi::ZstdDCtx::new().ok().and_then(|mut dc| dc.decompress_frame(&blob).ok()),
                                _ => None,
                            };
                            if let Some(b) = decoded {
                                index_blobs.insert(key.clone(), b);
                            }
                        }
                    }
                }
            }
        }
    }

    let mut hits = Vec::new();
    let mut reasons: HashMap<String, String> = HashMap::with_capacity(spec.keys.len());
    let mut stats: HashMap<String, usize> = HashMap::new();
    for key in &spec.keys {
        let d = &digests[key];
        let mut all_ok = true;
        for label in &spec.labels {
            if !entry_set.contains(&format!("shader/{d}/{label}/{key}_b.json")) {
                all_ok = false;
                break;
            }
            if label == "mac" && !entry_set.contains(&format!("shader/{d}/mac/{key}_b.metal")) {
                all_ok = false;
                break;
            }
            if spec.targets.iter().any(|t| t == label)
                && !entry_set.contains(&format!("shader/{d}/{label}/{key}_b.metallib"))
            {
                all_ok = false;
                break;
            }
        }
        if all_ok {
            hits.push(key.clone());
            reasons.insert(key.clone(), "hit".to_string());
            *stats.entry("hit".to_string()).or_insert(0) += 1;
        } else {
            let mut reason = "new key";
            if let Some(b) = index_blobs.get(key) {
                if let Ok(v) = serde_json::from_slice::<serde_json::Value>(b) {
                    if v.get("code_fp").and_then(|x| x.as_str()) != Some(spec.code_fp.as_str()) {
                        reason = "code fingerprint changed: all rebuilt";
                    } else if v.get("rule_fp").and_then(|x| x.as_str()) != Some(rule_fps[key].as_str()) {
                        reason = "rule changed";
                    }
                }
            }
            reasons.insert(key.clone(), reason.to_string());
            *stats.entry("miss".to_string()).or_insert(0) += 1;
            *stats.entry(reason.to_string()).or_insert(0) += 1;
        }
    }

    let out = CacheCheckOut {
        digests,
        rule_fps,
        hits,
        reasons,
        missing_keys: Vec::new(),
        stats,
    };
    let json = serde_json::to_vec(&out)?;
    if let Some(p) = &spec.out_json {
        fs::write(p, json)?;
    } else {
        use std::io::Write;
        std::io::stdout().write_all(&json)?;
    }
    Ok(())
}
