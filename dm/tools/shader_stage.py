#!/usr/bin/env python3
"""Unchained cache-check, full-hit replay, cross-generation retention, and direct shader-library packing.

Lives under dm/tools/ (outside dmsh_chain.FILES and dmsh_* code-fingerprint coverage) so edits to
caching, staging, progress, or packaging plumbing never bump DMSH_CHAIN or invalidate CODE_FP.
"""
from __future__ import annotations
import collections
import contextlib
import hashlib
import json
import mmap
import os
import re
import sqlite3
import sys

_TOOLS_DIR = os.path.dirname(os.path.abspath(__file__))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)
import shader_cache

CHAIN_RE = re.compile(rb'("chain"\s*:\s*")[^"]*"')
_REFL_JSON_RE = re.compile(r'^[0-9a-fA-F]{16}_.+\.json$')
STAMP_NAME = 'inputs.tsv'


def rewrite_chain(data: bytes, chain: str) -> bytes:
    """Rewrite the first JSON \"chain\":\"...\" value in data to chain."""
    return CHAIN_RE.sub(rb'\g<1>' + chain.encode() + b'"', data, count=1)


def rewrite_json_if_needed(name: str, data: bytes, chain: str | None) -> bytes:
    """Rewrite \"chain\" on reflection JSON entries (<16-hex>_*.json)."""
    if chain and _REFL_JSON_RE.fullmatch(name):
        return rewrite_chain(data, chain)
    return data


def _to_bytes(val) -> bytes:
    if isinstance(val, bytes):
        return val
    return str(val).encode('utf-8', 'surrogateescape')


def _to_str(val) -> str:
    if isinstance(val, bytes):
        return val.decode('utf-8', 'surrogateescape')
    return str(val)


def _open_ro(path: str):
    db = sqlite3.connect(f'file:{os.fspath(path)}?mode=ro', uri=True, timeout=60, check_same_thread=False)
    v2 = shader_cache._compressed(db)
    return db, v2


def _read_entry(db: sqlite3.Connection, v2: bool, name: str) -> bytes | None:
    sql = ('SELECT b.codec, b.payload FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name=?'
           if v2 else 'SELECT 0, b.data FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name=?')
    row = db.execute(sql, (name,)).fetchone()
    if row is None:
        return None
    return shader_cache._decode(row[0], row[1])


def _index_package(path: str):
    fd = os.open(path, os.O_RDONLY)
    n = os.fstat(fd).st_size
    if not n:
        return fd, {}
    with mmap.mmap(fd, n, access=mmap.ACCESS_READ) as m:
        offs = [x.start() for x in re.finditer(b'BTCDBTCD', m)] + [n]
        recs = {m[o + 8:o + 16].hex(): (o, e) for o, e in zip(offs, offs[1:]) if o + 16 <= n}
        return fd, recs


def check_caches(
    store,
    dm_dir,
    keys,
    loc,
    pairs,
    facts,
    map_rows,
    map_conflict_rows,
    rule_sources,
    dual_want,
    bf_want,
    tool_fp,
    code_fp,
    side_fp,
    profile_rows,
    labels,
    targets,
    work_dir,
    progress_cb,
    fallback_fn=None,
) -> dict:
    """Compute per-shader digests and classify full_hits, base hits, and misses across cas_dbs.

    Uses nx18-fast cache-check when available and enabled, falling back to an identical multi-DB
    Python scanner when nx18-fast is absent or NX18_NO_RUST=1.
    """
    cas_dbs = [store.path, *getattr(store, 'local_older_paths', ())] if isinstance(getattr(store, 'path', None), str) else []
    labels_list = list(labels)
    targets_set = set(targets)
    targets_list = sorted(targets_set)
    dual_set = set(dual_want)
    bf_set = set(bf_want)

    spec_keys = set(keys)
    for k in keys:
        for p in pairs.get(k, ()):
            if p in loc:
                spec_keys.add(p)

    loc_pkg = {k: (loc[k][0] if isinstance(loc[k], tuple) else loc[k]) for k in spec_keys}

    if cas_dbs and work_dir and os.environ.get('NX18_NO_RUST') != '1':
        try:
            import nx18_fast
            if nx18_fast.available():
                cc_out = os.path.join(work_dir, 'cache_check_out.json')
                cc_spec = {
                    'dm_dir': dm_dir,
                    'keys': list(keys),
                    'loc': loc_pkg,
                    'pairs': {k: sorted(pairs[k]) for k in keys if pairs.get(k)},
                    'facts': {k: _to_str(facts[k]) for k in spec_keys if k in facts},
                    'map_rows': {
                        k: _to_str(_to_bytes(map_rows.get(k, b'missing')) + _to_bytes(map_conflict_rows.get(k, b'')))
                        for k in spec_keys
                    },
                    'rule_sources': {n: _to_str(rule_sources.get(n, b'')) for n in set(loc_pkg.values())},
                    'dual_want': sorted(dual_set),
                    'bf_want': sorted(bf_set),
                    'tool_fp': _to_str(tool_fp),
                    'code_fp': code_fp,
                    'side_fp': side_fp,
                    'profile_rows': _to_str(profile_rows),
                    'cas_db': cas_dbs[0],
                    'cas_dbs': cas_dbs,
                    'labels': labels_list,
                    'targets': targets_list,
                    'out_json': cc_out,
                }
                r_cc = nx18_fast.run_json_spec('cache-check', cc_spec, work_dir=work_dir)
                if r_cc is not None and r_cc.returncode == 0 and os.path.isfile(cc_out):
                    with open(cc_out) as f:
                        res = json.load(f)
                    res.setdefault('full_digests', {})
                    res.setdefault('full_hits', {})
                    res.setdefault('hits', [])
                    res.setdefault('reasons', {})
                    res.setdefault('stats', {})
                    res.setdefault('missing_keys', [])
                    if not res['missing_keys'] and progress_cb:
                        progress_cb('cache check', len(keys), len(keys), force=True,
                                    cached=len(res['full_hits']) + len(res['hits']))
                    return res
        except Exception:
            pass

    if fallback_fn is not None and not cas_dbs:
        return fallback_fn()

    # Pure-Python multi-DB fallback matching nx18-fast cache-check semantics
    tool_fp_b = _to_bytes(tool_fp)
    code_fp_b = code_fp.encode()
    profile_rows_b = _to_bytes(profile_rows)
    rule_bytes = {n: _to_bytes(rule_sources.get(n, b'')) for n in set(loc_pkg.values())}

    pkgs: dict[str, tuple[int, dict[str, tuple[int, int]]]] = {}
    open_dbs: list[tuple[sqlite3.Connection, bool] | None] = []
    try:
        for pkg_name in sorted(set(loc_pkg.values())):
            pkgs[pkg_name] = _index_package(os.path.join(dm_dir, pkg_name))

        missing_keys = [k for k in keys if k not in loc_pkg or k not in pkgs[loc_pkg[k]][1]]
        if missing_keys:
            return {
                'digests': {}, 'full_digests': {}, 'rule_fps': {},
                'full_hits': {}, 'hits': [], 'reasons': {}, 'stats': {},
                'missing_keys': missing_keys,
            }

        def plain_digest_of(k: str) -> str:
            pkg = loc_pkg[k]
            fd, recs = pkgs[pkg]
            o, e = recs[k]
            rec = os.pread(fd, e - o, o)
            map_b = _to_bytes(map_rows.get(k, b'missing')) + _to_bytes(map_conflict_rows.get(k, b''))
            pc_b = _to_bytes(facts[k]) if k in facts else b'missing'
            pairs_b = ','.join(sorted(pairs.get(k, ()))).encode()
            payload = (
                b'record\0' + rec + b'\0map\0' + map_b + b'\0pc\0' + pc_b
                + b'\0tools\0' + tool_fp_b + b'\0code\0' + code_fp_b
                + b'\0rule\0' + rule_bytes.get(pkg, b'')
                + b'\0profile\0' + profile_rows_b + b'\0pairs\0' + pairs_b
                + b'\0dual\0' + (b'1' if k in dual_set else b'0')
            )
            return hashlib.sha256(payload).hexdigest()

        plain_digests = {k: plain_digest_of(k) for k in spec_keys}
        digests: dict[str, str] = {}
        full_digests: dict[str, str] = {}
        rule_fps: dict[str, str] = {}
        for k in keys:
            d = plain_digests[k]
            ps_list = pairs.get(k)
            if ps_list:
                pds = [plain_digests.get(p, 'missing') for p in sorted(ps_list)]
                d = hashlib.sha256((d + '\0' + ','.join(pds)).encode()).hexdigest()
            digests[k] = d
            if side_fp is not None:
                bf_flag = '1' if k in bf_set else '0'
                full_digests[k] = hashlib.sha256(f'{d}\0{side_fp}\0{bf_flag}'.encode()).hexdigest()
            pkg = loc_pkg[k]
            rule_fps[k] = hashlib.sha256(
                rule_bytes.get(pkg, b'') + ','.join(sorted(pairs.get(k, ()))).encode()
            ).hexdigest()

        per_db_entries: list[set[str]] = []
        entry_first_db: dict[str, int] = {}
        for db_idx, p in enumerate(cas_dbs):
            entries: set[str] = set()
            opened = None
            if os.path.isfile(p):
                try:
                    db, v2 = _open_ro(p)
                    for (name,) in db.execute('SELECT name FROM entry'):
                        if name not in entry_first_db:
                            entry_first_db[name] = db_idx
                        entries.add(name)
                    opened = (db, v2)
                except sqlite3.DatabaseError:
                    opened = None
            open_dbs.append(opened)
            per_db_entries.append(entries)

        def read_from(db_idx: int, name: str) -> bytes | None:
            pair = open_dbs[db_idx] if db_idx < len(open_dbs) else None
            if pair is None:
                return None
            try:
                return _read_entry(pair[0], pair[1], name)
            except Exception:
                return None

        mac_targeted = 'mac' in targets_set
        full_hits: dict[str, dict] = {}
        if side_fp is not None:
            for k in keys:
                fd = full_digests[k]
                meta_name = f'full/{fd}/meta.json'
                db_idx = entry_first_db.get(meta_name)
                if db_idx is None:
                    continue
                raw_meta = read_from(db_idx, meta_name)
                if raw_meta is None:
                    continue
                try:
                    meta = json.loads(raw_meta)
                except Exception:
                    continue
                if not targets_set <= set(meta.get('targets', ())):
                    continue
                db_set = per_db_entries[db_idx]
                meta_files = meta.get('files', {})
                label_files: dict[str, list[str]] = {}
                ok = True
                for lbl in labels_list:
                    raw_list = meta_files.get(lbl)
                    if raw_list is None:
                        ok = False
                        break
                    filtered = [
                        fn for fn in raw_list
                        if not (lbl == 'mac' and not mac_targeted and fn.endswith('.metallib'))
                    ]
                    if f'{k}_b.json' not in filtered:
                        ok = False
                        break
                    if lbl == 'mac' and f'{k}_b.metal' not in filtered:
                        ok = False
                        break
                    if lbl in targets_set and f'{k}_b.metallib' not in filtered:
                        ok = False
                        break
                    if any(f'full/{fd}/{lbl}/{fn}' not in db_set for fn in filtered):
                        ok = False
                        break
                    label_files[lbl] = filtered
                if ok:
                    full_hits[k] = {'db': db_idx, 'files': label_files}

        hits: list[str] = []
        reasons: dict[str, str] = {}
        stats: dict[str, int] = collections.Counter()
        for i, k in enumerate(keys):
            if k in full_hits:
                reasons[k] = 'hit'
                stats['hit'] += 1
            else:
                d = digests[k]
                all_ok = True
                for lbl in labels_list:
                    if f'shader/{d}/{lbl}/{k}_b.json' not in entry_first_db:
                        all_ok = False
                        break
                    if lbl == 'mac' and f'shader/{d}/mac/{k}_b.metal' not in entry_first_db:
                        all_ok = False
                        break
                    if lbl in targets_set and f'shader/{d}/{lbl}/{k}_b.metallib' not in entry_first_db:
                        all_ok = False
                        break
                if all_ok:
                    hits.append(k)
                    reasons[k] = 'hit'
                    stats['hit'] += 1
                else:
                    reason = 'new key'
                    idx_name = f'index/{k}.json'
                    idx_db = entry_first_db.get(idx_name)
                    if idx_db is not None:
                        raw_idx = read_from(idx_db, idx_name)
                        if raw_idx is not None:
                            try:
                                old = json.loads(raw_idx)
                                if old.get('code_fp') != code_fp:
                                    reason = 'code fingerprint changed: all rebuilt'
                                elif old.get('rule_fp') != rule_fps[k]:
                                    reason = 'rule changed'
                            except Exception:
                                pass
                    reasons[k] = reason
                    stats['miss'] += 1
                    stats[reason] += 1
            if progress_cb:
                progress_cb('cache check', i + 1, len(keys), force=i + 1 == len(keys),
                            cached=len(full_hits) + len(hits))

        return {
            'digests': digests,
            'full_digests': full_digests,
            'rule_fps': rule_fps,
            'full_hits': full_hits,
            'hits': hits,
            'reasons': reasons,
            'stats': dict(stats),
            'missing_keys': [],
        }
    finally:
        for fd, _ in pkgs.values():
            with contextlib.suppress(OSError):
                os.close(fd)
        for pair in open_dbs:
            if pair is not None:
                with contextlib.suppress(sqlite3.Error):
                    pair[0].close()


def replay_full_hits(
    cas_dbs,
    full_hits: dict,
    full_digests: dict,
    labels,
    targets,
    counters: dict,
    progress_cb=None,
) -> tuple[dict[str, dict[str, tuple[int, str]]], dict[str, tuple], list[str]]:
    """Read full/<fd>/meta.json in one sequential pass per referenced DB and replay stats/refl/logs."""
    full_hit_sources: dict[str, dict[str, tuple[int, str]]] = {lbl: {} for lbl in labels}
    res_by_key: dict[str, tuple] = {}
    replay_logs: list[str] = []
    if not full_hits:
        return full_hit_sources, res_by_key, replay_logs

    targets_set = set(targets)
    by_db: dict[int, list[tuple[str, dict]]] = {}
    for k, info in full_hits.items():
        by_db.setdefault(int(info['db']), []).append((k, info))

    failed_keys: list[str] = []
    done = 0
    total = len(full_hits)
    for db_idx, items in by_db.items():
        if db_idx >= len(cas_dbs) or not os.path.isfile(cas_dbs[db_idx]):
            failed_keys.extend(k for k, _ in items)
            continue
        db = None
        try:
            db, v2 = _open_ro(cas_dbs[db_idx])
            for k, info in items:
                fd = full_digests[k]
                try:
                    raw = _read_entry(db, v2, f'full/{fd}/meta.json')
                    meta = json.loads(raw) if raw is not None else None
                except Exception:
                    meta = None
                if not isinstance(meta, dict):
                    failed_keys.append(k)
                    continue
                for lbl, fnames in info.get('files', {}).items():
                    if lbl not in full_hit_sources:
                        continue
                    dst_map = full_hit_sources[lbl]
                    for fn in fnames:
                        dst_map[fn] = (db_idx, f'full/{fd}/{lbl}/{fn}')
                res_by_key[k] = (k, 'ok', '', meta.get('refl'))
                mstats = meta.get('stats') or {}
                for cname in ('VIN_STATS', 'PULL_STATS', 'SIDE_STATS', 'BF_STATS'):
                    if cname in mstats and cname in counters:
                        counters[cname].update(mstats[cname])
                if 'MTL' in counters:
                    for t, n in (mstats.get('MTL_REUSED') or {}).items():
                        if t in targets_set:
                            counters['MTL'][(t, 'reused')] += n
                logs = meta.get('logs')
                if logs:
                    replay_logs.extend(logs)
                done += 1
                if progress_cb:
                    progress_cb('replaying cached shaders', done, total, force=done == total)
        except sqlite3.DatabaseError:
            failed_keys.extend(k for k, _ in items if k not in res_by_key)
        finally:
            if db is not None:
                with contextlib.suppress(sqlite3.Error):
                    db.close()

    for k in failed_keys:
        full_hits.pop(k, None)

    return full_hit_sources, res_by_key, replay_logs


def retain_cross_gen_hits(store, cas_dbs, full_hits, base_hits, digests, full_digests, *, adopted_dbs_out=None) -> int:
    """Bulk-adopt referenced full/, shader/, and index/ prefixes from older DBs into store."""
    if not cas_dbs or not hasattr(store, 'adopt_prefixes'):
        return 0
    by_db: dict[str, set[str]] = {}
    for k, info in (full_hits or {}).items():
        db_idx = int(info.get('db', 0))
        if 0 < db_idx < len(cas_dbs):
            bucket = by_db.setdefault(cas_dbs[db_idx], set())
            fd = full_digests.get(k)
            if fd:
                bucket.add(f'full/{fd}/')
            d = digests.get(k)
            if d:
                bucket.add(f'shader/{d}/')
            bucket.add(f'index/{k}.json')

    if base_hits and len(cas_dbs) > 1:
        if isinstance(base_hits, dict):
            for k, db_idx in base_hits.items():
                if 0 < db_idx < len(cas_dbs):
                    bucket = by_db.setdefault(cas_dbs[db_idx], set())
                    d = digests.get(k)
                    if d:
                        bucket.add(f'shader/{d}/')
                    bucket.add(f'index/{k}.json')
        else:
            # Skip base_hits whose index/ and shader/ are already in db 0 (e.g., adopted by flush_adopts), and route remaining ones only to the newest older DB holding them.
            local_names: set[str] = set()
            if os.path.isfile(cas_dbs[0]):
                db0 = None
                try:
                    db0, _ = _open_ro(cas_dbs[0])
                    local_names = {r[0] for r in db0.execute("SELECT name FROM entry WHERE name>='index/' AND name<'index0'")}
                except sqlite3.DatabaseError:
                    local_names = set()
                finally:
                    if db0 is not None:
                        with contextlib.suppress(sqlite3.Error):
                            db0.close()
            need_idx = {k for k in base_hits if f'index/{k}.json' not in local_names}
            if need_idx:
                for src_path in cas_dbs[1:]:
                    if not need_idx or not os.path.isfile(src_path):
                        continue
                    db_old = None
                    try:
                        db_old, _ = _open_ro(src_path)
                        old_idx = {r[0] for r in db_old.execute("SELECT name FROM entry WHERE name>='index/' AND name<'index0'")}
                    except sqlite3.DatabaseError:
                        old_idx = set()
                    finally:
                        if db_old is not None:
                            with contextlib.suppress(sqlite3.Error):
                                db_old.close()
                    matched = {k for k in need_idx if f'index/{k}.json' in old_idx}
                    if matched:
                        bucket = by_db.setdefault(src_path, set())
                        for k in matched:
                            d = digests.get(k)
                            if d:
                                bucket.add(f'shader/{d}/')
                            bucket.add(f'index/{k}.json')
                        need_idx -= matched

    total = 0
    for src_path, prefixes in by_db.items():
        before_resets = getattr(store, 'resets', 0)
        n = store.adopt_prefixes(src_path, prefixes)
        total += n
        if adopted_dbs_out is not None and n > 0 and not getattr(store, 'full', False) and getattr(store, 'resets', 0) == before_resets:
            adopted_dbs_out.add(src_path)
    return total


def _query_blob_keys(cas_dbs: list[str], db_keys: dict[int, list[str]], multi_db: bool) -> dict[tuple[int, str], tuple]:
    """Resolve per-(db_idx, entry_name) dedup tags: ('blob', id) on single DB 0, ('hash', hex) across DBs."""
    out: dict[tuple[int, str], tuple] = {}
    for db_idx, names in db_keys.items():
        if not names or db_idx >= len(cas_dbs) or not os.path.isfile(cas_dbs[db_idx]):
            continue
        uniq = list(dict.fromkeys(names))
        db = None
        try:
            db, _ = _open_ro(cas_dbs[db_idx])
            for i in range(0, len(uniq), 500):
                chunk = uniq[i:i + 500]
                ph = ','.join('?' * len(chunk))
                if multi_db:
                    sql = f'SELECT e.name, b.hash FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name IN ({ph})'
                    for n, h in db.execute(sql, chunk):
                        out[(db_idx, n)] = ('hash', bytes(h).hex())
                else:
                    sql = f'SELECT name, blob FROM entry WHERE name IN ({ph})'
                    for n, bid in db.execute(sql, chunk):
                        out[(db_idx, n)] = ('blob', bid)
        except sqlite3.DatabaseError:
            pass
        finally:
            if db is not None:
                with contextlib.suppress(sqlite3.Error):
                    db.close()
    return out


def pack_library(
    label,
    d,
    sd,
    image,
    store,
    cas_dbs,
    chain,
    want,
    old_image,
    stamp_before,
    inputs,
    stage_prefix,
    direct_sources,
    on_progress,
    work_dir,
    shader_lib_mod,
    romfs_mod,
    out_key_re,
) -> dict:
    """Pack a shader library image from old_image, direct full/ CAS entries, staged entries, and disk files.

    Runs nx18-fast shader-pack when work_dir is provided and nx18-fast is available; otherwise uses
    shader_lib_mod.write with in-memory JSON \"chain\" rewriting for direct full/ entries.
    Returns the staged {entry_name: blob_id} map so callers can restore on write failure.
    """
    store_path = getattr(store, 'path', None)
    cas_dbs_list = list(cas_dbs) if cas_dbs else ([store_path] if isinstance(store_path, str) else [])

    # Normalize direct_sources: {short_name: (db_idx, cas_key)}
    norm_direct: dict[str, tuple[int, str]] = {}
    for short, src in (direct_sources or {}).items():
        if isinstance(src, tuple):
            db_idx, cas_key = int(src[0]), src[1]
        else:
            db_idx, cas_key = 0, src
        if cas_dbs_list and db_idx >= len(cas_dbs_list):
            db_idx = 0
        norm_direct[short] = (db_idx, cas_key)

    staged = store.blob_ids(stage_prefix)
    used_dbs = {db_idx for db_idx, _ in norm_direct.values()}
    if staged:
        used_dbs.add(0)
    multi_db = bool(used_dbs - {0})

    # Compute dedup tags for direct_sources (and staged when multi-DB hash sharing is needed)
    db_keys: dict[int, list[str]] = {}
    for db_idx, cas_key in norm_direct.values():
        db_keys.setdefault(db_idx, []).append(cas_key)
    if multi_db and staged:
        db_keys.setdefault(0, []).extend(staged.keys())
    blob_tags = _query_blob_keys(cas_dbs_list, db_keys, multi_db) if db_keys and cas_dbs_list else {}

    files: dict = {}
    share: dict = {}
    entry_specs: dict[str, dict] = {}

    if old_image is not None:
        old_img = romfs_mod.Image(old_image)
        for name, k in old_img.children(0):
            m = out_key_re.match(name)
            if (m and m.group(1) in want) or (name == STAMP_NAME and stamp_before != inputs):
                continue
            files[name] = str(old_image / name)
            sh_val = ('old', *old_img.entry(k)[:2])
            share[name] = sh_val
            entry_specs[name] = {'old': name, 'share': f'{sh_val[0]}:{sh_val[1]}:{sh_val[2]}'}

    # Direct full/<fd>/<label>/<name> entries (lazy loaders bound after opening fallback DBs if needed)
    direct_entries_for_py: dict[str, tuple[int, str]] = {}
    for short, (db_idx, cas_key) in norm_direct.items():
        direct_entries_for_py[short] = (db_idx, cas_key)
        ent: dict = {'cas': cas_key, 'db': db_idx}
        tag = blob_tags.get((db_idx, cas_key))
        if tag is not None:
            share[short] = tag
            ent['share'] = f'{tag[0]}:{tag[1]}'
        entry_specs[short] = ent

    # Staged entries override direct_sources
    for n, blob in staged.items():
        short = n[len(stage_prefix):]
        direct_entries_for_py.pop(short, None)
        files[short] = (lambda n=n: store.get(n))
        tag = blob_tags.get((0, n)) if multi_db else ('blob', blob)
        if tag is not None:
            share[short] = tag
        ent = {'cas': n, 'db': 0}
        if tag is not None:
            ent['share'] = f'{tag[0]}:{tag[1]}'
        entry_specs[short] = ent

    # Loose files on disk win over everything
    for src_dir in (d, sd) if sd != d else (d,):
        if not src_dir or not os.path.isdir(src_dir):
            continue
        for n in os.listdir(src_dir):
            fp = os.path.join(src_dir, n)
            if not n.startswith('.') and '.tmp' not in n and os.path.isfile(fp):
                direct_entries_for_py.pop(n, None)
                files[n] = fp
                share.pop(n, None)
                entry_specs[n] = {'file': fp}

    os.makedirs(os.path.dirname(image), exist_ok=True)

    # Fast Rust shader-pack path (only when work_dir is provided so standalone AST tests run Python fallback)
    if (
        work_dir
        and os.environ.get('NX18_NO_RUST') != '1'
        and os.environ.get('DM_SHLIB_ZSTD', '1') != '0'
        and (cas_dbs_list or not any('cas' in e for e in entry_specs.values()))
    ):
        try:
            import nx18_fast
            if nx18_fast.available():
                spec = {
                    'dst': image,
                    'compress': True,
                    'level': 3,
                    'cas_db': cas_dbs_list[0] if cas_dbs_list else None,
                    'cas_dbs': cas_dbs_list,
                    'chain_rewrite': chain,
                    'old_image': shader_lib_mod.image_of(d) if old_image is not None else None,
                    'progress_file': os.environ.get('DMSH_PROGRESS') or None,
                    'entries': entry_specs,
                }
                r_pack = nx18_fast.run_json_spec('shader-pack', spec, work_dir=work_dir)
                if r_pack is not None and r_pack.returncode == 0 and os.path.isfile(image):
                    return staged
        except Exception:
            pass

    # Python fallback via shader_lib_mod.write
    py_dbs: dict[int, tuple[sqlite3.Connection, bool]] = {}
    try:
        for short, (db_idx, cas_key) in direct_entries_for_py.items():
            if db_idx > 0 and db_idx not in py_dbs and db_idx < len(cas_dbs_list) and os.path.isfile(cas_dbs_list[db_idx]):
                py_dbs[db_idx] = _open_ro(cas_dbs_list[db_idx])

            def _load(short=short, db_idx=db_idx, cas_key=cas_key):
                if db_idx in py_dbs:
                    data = _read_entry(py_dbs[db_idx][0], py_dbs[db_idx][1], cas_key)
                else:
                    data = store.get(cas_key)
                if data is None:
                    return None
                return rewrite_json_if_needed(short, data, chain)

            files[short] = _load

        if on_progress:
            shader_lib_mod.write(files, image, on_progress=on_progress, share=share or None)
        else:
            shader_lib_mod.write(files, image, share=share or None)
    finally:
        for db, _ in py_dbs.values():
            with contextlib.suppress(sqlite3.Error):
                db.close()

    return staged
