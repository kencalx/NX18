#!/usr/bin/env python3
# The shader build's compile cache, one file per translation chain version (a generation): <cache folder>/cas-<chain>.db, read and written in place. It was a folder of a few files per shader (Metroid Dread: 84,541 files), kept as a tar between builds and unpacked
# for each build that ran. Nothing is unpacked now: an entry goes in and comes out by its name, and a file a tool needs is written only then.
# SQLite, as it is in Python and takes several writers: dmsh_build.py's threads share one connection (its worker processes use that one too, through this process: Served), and regress.py's chain builds and the NSP script can share a game's file at once (the wait is SQLite's).
# Generations: a chain's build writes only its own file. Its per-shader entries never hit another chain's (their digests cover the chain), and the Metal compiles it reuses from an older generation
# (keyed by the MSL, the convention and the compiler alone) are copied into its file when it takes them (for_chain). After a successful build the NSP script removes the other generations whole
# (drop_generations): an old chain, a stopped build of one, or a development build of another chain is one file, removed or deleted by hand without a vacuum. cas.db, the one file from before
# generations, holding every chain's entries, is the oldest generation and goes the same way.
# Two tables: entry (name, the blob it names, when it was written) and blob (the bytes, once each: a Zstandard frame when that is smaller, else as they are, codec says which). A library kept under its MSL's digest and under its shader's digest was one APFS clone of the other; inside
# one file it would be two copies, so bytes are stored by their hash. A file removed from the cache gives its pages back at the next prune (incremental vacuum), with no copy of the file.
# It only saves work: a damaged file costs the work it held and is made anew, and a full drive is one [RED] line. An entry is written and read whole, so its file is never seen half written.
# Names, as in the folder this replaces: metallib/<target>/<digest>[_x].metallib (dmsh_mtlcache.py), shader/<digest>/<mac|ios>/<output>, index/<key>.json, variant/<digest>/<file> (dmsh_build.py).
# Compression (upstream NXNative 5fa41f315): a blob of 64 bytes or more is kept as a Zstandard frame (level 1) when the frame is smaller, so the file is 40 to 62% smaller (upstream: Cuphead
# 180 to 107 MB, Super Mario Bros. Wonder 2.24 to 0.86 GB). That table is blob(hash, codec, payload), not blob(hash, data): an older checkout that opens such a file stops at "no such column:
# b.data" instead of reading a frame as a library. A file made before it (data) is read and written as it is, raw, and goes with its chain: the next chain's file is the new form. Without a zstd
# module (Python 3.14's compression.zstd, or backports.zstd before it, which the NSP script needs anyway) new blobs are kept raw and a compressed file cannot be read.
# Not part of the translation chain: it decides no output (dmsh_chain.py), like dmsh_mtlcache.py.
from __future__ import annotations
import contextlib, hashlib, json, multiprocessing, os, queue, re, shutil, sqlite3, tarfile, threading, time
from pathlib import Path

try: import vol_space   # beside this module in dm/tools
except ImportError: vol_space = None

try: from compression import zstd
except ImportError:
    try: from backports import zstd   # pyright: ignore[reportMissingImports]  # an optional package, only Python before 3.14 needs it
    except ImportError: zstd = None

SCHEMA = ('CREATE TABLE IF NOT EXISTS blob(id INTEGER PRIMARY KEY, hash BLOB UNIQUE NOT NULL, codec INTEGER NOT NULL, payload BLOB NOT NULL)',
          'CREATE TABLE IF NOT EXISTS entry(name TEXT PRIMARY KEY, blob INTEGER NOT NULL, mtime REAL NOT NULL) WITHOUT ROWID')
RAW, ZSTD, ZSTD_LEVEL, ZSTD_MIN = 0, 1, 1, 64   # blob.codec; a blob under ZSTD_MIN bytes, or one a frame does not make smaller, stays RAW
_BAD_FRAME = (zstd.ZstdError,) if zstd else ()   # a frame that does not decode: a damaged file
_TLS = threading.local()   # each thread's compressor
SHADER_ENTRY = re.compile(r'(?:shader|full)/([0-9a-f]{64})/')
WAIT = 600   # seconds another process's write may hold this one up
_DAMAGED = ('malformed', 'not a database', 'disk image')
NETWORK_FS = ('smbfs', 'nfs', 'afpfs', 'webdav')   # network file systems where SQLite WAL (-shm mmap + POSIX locks) and synchronous=OFF risk corruption
GENERATION = re.compile(r'cas-([0-9a-f]{12})\.db')   # a chain's file in a cache folder
LEGACY = 'cas.db'   # the one file of every chain, from before generations
TARGETS = ('mac', 'ios')   # metallib/<target>/


class _SourceDamaged(sqlite3.DatabaseError): pass   # an attached older generation is corrupt (Store.take -> drop_generations)


def _is_damaged(e):
    return isinstance(e, sqlite3.DatabaseError) and (not isinstance(e, sqlite3.OperationalError) or any(w in str(e) for w in _DAMAGED))


def _is_shared_mtl_entry(name):
    return name.startswith('metallib/') and name != 'metallib/filled.json'


def _encode(data):
    """(codec, payload) of a blob's bytes: a Zstandard frame when it is smaller, else the bytes"""
    if zstd is None or len(data) < ZSTD_MIN: return RAW, data
    comp = getattr(_TLS, 'zstd', None)
    if comp is None: comp = _TLS.zstd = zstd.ZstdCompressor(level=ZSTD_LEVEL)
    packed = comp.compress(data, mode=zstd.ZstdCompressor.FLUSH_FRAME)
    return (ZSTD, packed) if len(packed) < len(data) else (RAW, data)


def _decode(codec, payload):
    if not isinstance(payload, (bytes, bytearray, memoryview)):
        raise TypeError(f'non-bytes shader cache payload ({type(payload).__name__})')
    if codec == RAW: return bytes(payload)
    if codec != ZSTD: raise RuntimeError(f'a shader compile cache blob of codec {codec}, which this checkout does not know')
    if zstd is None: raise RuntimeError('reading a compressed shader compile cache needs Python 3.14+ or backports.zstd (pip install backports.zstd)')
    return zstd.decompress(payload)


def _compressed(db, schema='main'):   # True for a file whose blobs carry a codec (or one with no blob table yet), False for one from before (blob.data, raw)
    return 'data' not in {r[1] for r in db.execute(f'PRAGMA {schema}.table_info(blob)')}


def _get_sql(v2, with_hash=False):   # an entry's (codec, payload), with its hash first when asked
    cols = ('b.codec, b.payload' if v2 else '0, b.data')
    return f'SELECT {"b.hash, " if with_hash else ""}{cols} FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name=?'


def generations(folder):
    """The compile cache files of a cache folder, newest first (by when each was last written): cas-<chain>.db, then cas.db"""
    folder = os.fspath(folder)
    try: names = os.listdir(folder)
    except OSError: return []
    def when(p):
        try: return max(os.path.getmtime(p + s) for s in ('', '-wal') if os.path.exists(p + s))
        except (OSError, ValueError): return 0
    gens = sorted((os.path.join(folder, n) for n in names if GENERATION.fullmatch(n)), key=when, reverse=True)
    return gens + ([os.path.join(folder, LEGACY)] if LEGACY in names else [])


class _ReadOnly:
    """Live SQLite readers of other compile cache files, asked in order: mode=ro sees a writer's committed WAL, never migrates, repairs or writes them.
    prefixes: the default names they serve (per_path_prefixes can override per DB; permanent_paths marks cross-game stores that are never dropped by drop_generations)."""
    def __init__(self, paths, say, prefixes=('metallib/',), *, per_path_prefixes=None, permanent_paths=(), on_drop=None):
        self.say, self.lock, self.prefixes, self.dbs, self.on_drop = say, threading.RLock(), tuple(prefixes), [], on_drop   # (path, connection, compressed form, db_prefixes, is_permanent)
        perm_real = {os.path.realpath(os.fspath(p)) for p in permanent_paths}
        per_real = {os.path.realpath(os.fspath(k)): tuple(v) for k, v in (per_path_prefixes or {}).items()}
        for p in map(os.fspath, paths):
            if not os.path.isfile(p): continue
            rp = os.path.realpath(p)
            db_pref = per_real.get(rp, self.prefixes)
            is_perm = rp in perm_real
            try:
                db = sqlite3.connect(Path(p).resolve().as_uri() + '?mode=ro', uri=True, timeout=WAIT, check_same_thread=False, isolation_level=None)
                self.dbs.append((p, db, _compressed(db), db_pref, is_perm))
            except sqlite3.Error as e: self.say(f'[RED] the read-only shader cache {p} cannot be read and is ignored: {e}')

    def _failed(self, i, e):
        p, db, _, _, _ = self.dbs.pop(i)
        if self.on_drop is not None: self.on_drop(p)
        self.say(f'[RED] the read-only shader cache {p} cannot be read and is ignored: {e}')
        with contextlib.suppress(sqlite3.Error): db.close()

    def shared(self, name, db_prefixes=None):
        pref = self.prefixes if db_prefixes is None else db_prefixes
        return _is_shared_mtl_entry(name) if pref == ('metallib/',) else (name.startswith(pref) and name != 'metallib/filled.json')

    def _each(self, sql, *args, check_name=None, check_prefix=None):   # each matching file's rows, in order
        with self.lock:
            i = 0
            while i < len(self.dbs):
                _, db, _, db_pref, _ = self.dbs[i]
                if check_name is not None and not self.shared(check_name, db_pref):
                    i += 1; continue
                if check_prefix is not None and not any(check_prefix.startswith(p) or p.startswith(check_prefix) for p in db_pref):
                    i += 1; continue
                try: rows = db.execute(sql, args).fetchall()
                except sqlite3.Error as e: self._failed(i, e); continue
                i += 1; yield rows, db_pref

    def get_raw_blob(self, name):
        """(hash, codec, payload, compressed form, path, is_permanent) without Zstd decompression on the caller thread, or None."""
        with self.lock:
            i = 0
            while i < len(self.dbs):
                p, db, v2, db_pref, is_perm = self.dbs[i]
                if not self.shared(name, db_pref):
                    i += 1; continue
                try: rows = db.execute(_get_sql(v2, True), (name,)).fetchall()
                except sqlite3.Error as e: self._failed(i, e); continue
                if rows:
                    r0, codec, r2 = rows[0][0], rows[0][1], rows[0][2]
                    if not isinstance(r0, (bytes, bytearray, memoryview)) or not isinstance(r2, (bytes, bytearray, memoryview)):
                        self._failed(i, TypeError('non-bytes shader cache row')); continue
                    return bytes(r0), codec, bytes(r2), v2, p, is_perm
                i += 1
        return None

    def get_blob(self, name):
        """(hash, codec, payload, compressed form, bytes, path, is_permanent) of the first file holding name, None when none does. A file whose blob does not decode is dropped, and the next one asked"""
        with self.lock:
            i = 0
            while i < len(self.dbs):
                p, db, v2, db_pref, is_perm = self.dbs[i]
                if not self.shared(name, db_pref):
                    i += 1; continue
                try: rows = db.execute(_get_sql(v2, True), (name,)).fetchall()
                except sqlite3.Error as e: self._failed(i, e); continue
                if rows:
                    r0, codec, r2 = rows[0][0], rows[0][1], rows[0][2]
                    if not isinstance(r0, (bytes, bytearray, memoryview)) or not isinstance(r2, (bytes, bytearray, memoryview)):
                        self._failed(i, TypeError('non-bytes shader cache row')); continue
                    digest, payload = bytes(r0), bytes(r2)
                    try: data = _decode(codec, payload)
                    except (RuntimeError, TypeError, *_BAD_FRAME) as e: self._failed(i, e); continue
                    return digest, codec, payload, v2, data, p, is_perm
                i += 1
        return None

    def get(self, name) -> bytes | None:
        got = self.get_blob(name)
        return got[4] if got else None

    def has(self, name):
        return any(rows for rows, _ in self._each('SELECT 1 FROM entry WHERE name=?', name, check_name=name))

    def names(self, prefix):
        return {n for rows, db_pref in self._each('SELECT name FROM entry WHERE name>=? AND name<?', prefix, prefix + '\U0010ffff', check_prefix=prefix)
                for n, in rows if self.shared(n, db_pref)}

    def close(self):
        with self.lock:
            for _, db, _, _, _ in self.dbs:
                with contextlib.suppress(sqlite3.Error): db.close()
            self.dbs = []


class _Files:   # an entry from or to a file, by get and put
    def get(self, name) -> 'bytes | None': raise NotImplementedError
    def put(self, name, data, when=None): raise NotImplementedError

    def put_file(self, name, path):
        with open(path, 'rb') as f: self.put(name, f.read())

    def to_file(self, name, path):   # an entry written to path, whole or not at all; False when there is none
        data = self.get(name)
        if data is None: return False
        tmp = f'{path}.tmp-{os.getpid()}-{threading.get_ident()}'
        try:
            with open(tmp, 'wb') as f: f.write(data)
            os.replace(tmp, path)
        except BaseException:
            with contextlib.suppress(OSError): os.unlink(tmp)
            raise
        return True


class Store(_Files):
    def __init__(self, path, say=print, *, older=(), older_prefixes=('metallib/',), shared_mtl=None, defer_adopts=False):
        """older: earlier generation files (for_chain); shared_mtl: optional permanent cross-game Metal cache (never read implicitly from env); defer_adopts: defer non-permanent local adoption in get() until flush_adopts()/close()."""
        self.path, self.say = os.fspath(path), say
        self.lock = threading.RLock()   # one connection, for dmsh_build.py's threads: a read or a write of an entry takes microseconds next to a compile
        self.full = False
        self.resets = 0   # incremented whenever _damage() wipes and recreates the database file
        self.network = bool(vol_space and vol_space.fs_type(self.path) in NETWORK_FS)
        self.v2 = True   # the file's blobs carry a codec (_prepare): False for a file from before, read and written raw as it is
        self.defer_adopts = bool(defer_adopts)
        self._adopt_lock = threading.Lock()
        self._pending_adopts: dict[str, set[str]] = {}
        self._dropped_older: frozenset[str] = frozenset()
        self._shared_lock = threading.Lock()
        self._shared_writer: 'Store | None' = None
        self._flush_mirror = None
        own = os.path.realpath(self.path)
        sm = os.fspath(shared_mtl) if shared_mtl else ''
        self.shared_mtl = sm if (sm and sm != '0' and os.path.realpath(sm) != own) else None
        sm_real = os.path.realpath(self.shared_mtl) if self.shared_mtl else None

        all_older: list[str] = []
        seen_real: set[str] = {own}
        per_path_prefixes: dict[str, tuple[str, ...]] = {}
        permanent_paths: list[str] = []
        self.local_older_paths: list[str] = []
        for p in map(os.fspath, older):
            rp = os.path.realpath(p)
            if rp in seen_real: continue
            seen_real.add(rp)
            all_older.append(p)
            if sm_real and rp == sm_real:
                per_path_prefixes[p] = ('metallib/',)
                permanent_paths.append(p)
            else:
                per_path_prefixes[p] = tuple(older_prefixes)
                if os.path.isfile(p): self.local_older_paths.append(p)
        if self.shared_mtl and sm_real not in seen_real and os.path.isfile(self.shared_mtl):
            all_older.append(self.shared_mtl)
            per_path_prefixes[self.shared_mtl] = ('metallib/',)
            permanent_paths.append(self.shared_mtl)
        self._older_paths = all_older
        self._older_per_path_prefixes = per_path_prefixes
        self._older_permanent_paths = tuple(permanent_paths)
        self._older_prefixes = tuple(older_prefixes)
        self.older = _ReadOnly(all_older, say, older_prefixes, per_path_prefixes=per_path_prefixes, permanent_paths=permanent_paths, on_drop=self._on_older_drop) if all_older else None
        self._open()

    def _open(self):
        os.makedirs(os.path.dirname(os.path.abspath(self.path)), exist_ok=True)
        self.db = sqlite3.connect(self.path, timeout=WAIT, check_same_thread=False, isolation_level=None)
        try:
            self.db.execute('PRAGMA page_size=16384'); self.db.execute('PRAGMA auto_vacuum=INCREMENTAL')   # both only before the first table
            if self.network:
                # Network file systems (SMB, NFS, ...) cannot safely share WAL's -shm mmap or tolerate synchronous=OFF; stay single-connection with a rollback journal.
                self.db.execute('PRAGMA journal_mode=DELETE')
                self.db.execute('PRAGMA synchronous=NORMAL')
            else:
                # WAL: a reader in another process does not wait for a writer, and a commit needs no fsync. A drive that cannot share its memory file stays on the rollback journal, unsynced: a stop costs the cache at worst
                jm = self.db.execute('PRAGMA journal_mode=WAL').fetchone()
                if jm and str(jm[0]).lower() == 'wal': self.db.execute('PRAGMA synchronous=NORMAL')
                else: self.db.execute('PRAGMA synchronous=OFF')
            self.v2 = _compressed(self.db)
            for s in SCHEMA if self.v2 else SCHEMA[1:]: self.db.execute(s)
        except sqlite3.DatabaseError as e:
            if not self._damage(e): raise

    def _damage(self, e, force=False):   # True when e says the file is damaged (or force: a blob that does not decode), which is now made anew
        if not force and not any(w in str(e) for w in _DAMAGED): return False
        self.resets += 1
        self.say(f'[RED] the shader compile cache {self.path} is damaged, and is made anew: {e}')
        with contextlib.suppress(sqlite3.Error): self.db.close()
        for suffix in ('', '-wal', '-shm', '-journal'):
            with contextlib.suppress(FileNotFoundError): os.unlink(self.path + suffix)
        self._open()
        return True

    def _run(self, sql, *args):   # a statement's rows, or [] when the file was damaged
        with self.lock:
            try: return self.db.execute(sql, args).fetchall()
            except sqlite3.DatabaseError as e:
                if not self._damage(e): raise
                return []

    def has(self, name): return bool(self._run('SELECT 1 FROM entry WHERE name=?', name)) or bool(self.older and self.older.has(name))

    def _on_older_drop(self, path):
        rp = os.path.realpath(path)
        with self._adopt_lock:
            self._dropped_older = self._dropped_older | {path, rp}
            for k in list(self._pending_adopts):
                if k == path or os.path.realpath(k) == rp:
                    del self._pending_adopts[k]

    def _queue_adopt(self, src_path, name):
        with self._adopt_lock:
            if src_path in self._dropped_older or os.path.realpath(src_path) in self._dropped_older:
                return
            self._pending_adopts.setdefault(src_path, set()).add(name)

    def flush_adopts(self):
        """Bulk-copy all deferred non-permanent older-generation reads into this file in one ATTACH transaction per source DB."""
        with self._adopt_lock:
            if not self._pending_adopts: return 0
            pending = self._pending_adopts
            dropped = self._dropped_older
            self._pending_adopts = {}
        total = 0
        for src_path, names_set in pending.items():
            if not names_set or src_path in dropped or os.path.realpath(src_path) in dropped or not os.path.isfile(src_path):
                continue
            total += self._adopt_names(src_path, sorted(names_set))
        return total

    def _adopt_names(self, src_path, names_list):
        if not names_list or not os.path.isfile(src_path) or os.path.realpath(src_path) == os.path.realpath(self.path):
            return 0
        with self.lock:
            was_resets, attached, total = self.resets, False, 0
            try:
                try:
                    self.db.execute('ATTACH DATABASE ? AS old', (os.fspath(src_path),))
                    attached = True
                    old_v2 = _compressed(self.db, 'old')
                except sqlite3.DatabaseError as e:
                    if _is_damaged(e): return 0
                    raise
                try:
                    with self.batch():
                        for i in range(0, len(names_list), 500):
                            chunk = names_list[i:i + 500]
                            ph = ','.join('?' * len(chunk))
                            pick = f'FROM old.entry e JOIN old.blob b ON b.id=e.blob WHERE e.name IN ({ph})'
                            if self.v2 == old_v2:
                                cols = 'hash, codec, payload' if self.v2 else 'hash, data'
                                self.db.execute(f'INSERT OR IGNORE INTO main.blob({cols}) SELECT {", ".join("b." + c for c in cols.split(", "))} {pick}', chunk)
                            else:
                                new = ' AND b.hash NOT IN (SELECT hash FROM main.blob)'
                                if self.v2:
                                    rows = self.db.execute(f'SELECT DISTINCT b.hash, b.data {pick}{new}', chunk).fetchall()
                                    self.db.executemany('INSERT OR IGNORE INTO main.blob(hash, codec, payload) VALUES(?, ?, ?)', ((h, *_encode(bytes(d))) for h, d in rows))
                                else:
                                    rows = self.db.execute(f'SELECT DISTINCT b.hash, b.codec, b.payload {pick}{new}', chunk).fetchall()
                                    self.db.executemany('INSERT OR IGNORE INTO main.blob(hash, data) VALUES(?, ?)', ((h, _decode(c, p)) for h, c, p in rows))
                            total += self.db.execute(
                                f'INSERT OR IGNORE INTO main.entry(name, blob, mtime) SELECT e.name, m.id, e.mtime '
                                f'FROM old.entry e JOIN old.blob b ON b.id=e.blob JOIN main.blob m ON m.hash=b.hash WHERE e.name IN ({ph})',
                                chunk,
                            ).rowcount
                except sqlite3.DatabaseError as e:
                    if not _is_damaged(e): raise
                    if not self._damage(e): raise
                    return 0
                except (RuntimeError, TypeError, *_BAD_FRAME):
                    return 0
            finally:
                if attached and self.resets == was_resets:
                    with contextlib.suppress(sqlite3.Error): self.db.execute('DETACH DATABASE old')
        return 0 if self.full or self.resets != was_resets else total

    def _adopt(self, name):   # (codec, payload, bytes) of an entry an older generation holds, copied into this file when non-permanent (deferred when self.defer_adopts)
        if not self.older or (got := self.older.get_blob(name)) is None: return None
        digest, codec, payload, from_v2, data, src_path, is_perm = got
        if is_perm:
            if self.v2 == from_v2: return codec, payload, data
            if self.v2:
                c, p = _encode(data)
                return c, p, data
            return RAW, data, data
        if self.defer_adopts and self.v2 == from_v2:
            self._queue_adopt(src_path, name)
            return codec, payload, data
        if self.v2 and not from_v2: codec, payload = _encode(data)   # a raw file's blob into a compressed one
        if not self.v2: codec, payload = RAW, data
        self._store(name, digest, lambda v2: (codec, payload) if v2 else data, None)
        return codec, payload, data

    def get_local_raw(self, name):
        """An entry's (codec, payload) from this DB only (never older generations), undecoded, or None."""
        rows = self._run(_get_sql(self.v2), name)
        if not rows: return None
        if not isinstance(rows[0][1], (bytes, bytearray, memoryview)):
            with self.lock: self._damage(TypeError('non-bytes shader cache payload'), force=True)
            return None
        return rows[0][0], bytes(rows[0][1])

    def get_local(self, name) -> bytes | None:
        """An entry's decoded bytes from this DB only (never older generations), or None."""
        rows = self._run(_get_sql(self.v2), name)
        if not rows: return None
        try: return _decode(rows[0][0], rows[0][1])
        except (TypeError, *_BAD_FRAME) as e:
            with self.lock: self._damage(e, force=True)
            return None

    def get_raw(self, name):
        """An entry's (codec, payload), undecoded (Remote decodes in its worker), None when there is none. Older-generation v2 hits avoid parent-thread Zstd decode and defer local adoption."""
        rows = self._run(_get_sql(self.v2), name)
        if rows:
            if not isinstance(rows[0][1], (bytes, bytearray, memoryview)):
                with self.lock: self._damage(TypeError('non-bytes shader cache payload'), force=True)
                return None
            return rows[0][0], bytes(rows[0][1])
        if not self.older: return None
        got = self.older.get_raw_blob(name)
        if got is None: return None
        digest, codec, payload, from_v2, src_path, is_perm = got
        if self.v2 != from_v2:
            adopted = self._adopt(name)
            return adopted[:2] if adopted else None
        if not is_perm: self._queue_adopt(src_path, name)
        return codec, payload

    def get(self, name) -> bytes | None:
        """An entry's bytes, None when there is none. One an older generation holds is copied into this file (deferred when defer_adopts=True; permanent shared_mtl hits are never copied)."""
        rows = self._run(_get_sql(self.v2), name)
        if rows:
            try: return _decode(rows[0][0], rows[0][1])
            except (TypeError, *_BAD_FRAME) as e:
                with self.lock: self._damage(e, force=True)
                return None
        got = self._adopt(name)
        return got[2] if got else None

    def names(self, prefix):   # the set of names starting with prefix
        local = {r[0] for r in self._run('SELECT name FROM entry WHERE name>=? AND name<?', prefix, prefix + '\U0010ffff')}
        return local | self.older.names(prefix) if self.older else local

    def blob_ids(self, prefix):   # {name: blob id} of local entries starting with prefix (dmsh_build.py's staged outputs, which share blobs in this file)
        return dict(self._run('SELECT name, blob FROM entry WHERE name>=? AND name<?', prefix, prefix + '\U0010ffff'))

    def _mirror_shared(self, items):
        """Mirror newly written metallib/ entries into parent-side shared_mtl (best-effort, never fails a build)."""
        if not self.shared_mtl or not items: return
        want = [it for it in items if _is_shared_mtl_entry(it[0])]
        if not want: return
        try:
            with self._shared_lock:
                if self._shared_writer is None:
                    self._shared_writer = Store(self.shared_mtl, say=lambda *_: None)
                self._shared_writer.put_many(want)
        except Exception:
            pass

    def _store(self, name, digest, payload_of, when, link_only=False):
        """name pointed at the blob of digest, which is written first when the file has none: payload_of(compressed form) gives (codec, payload), or the bytes for a raw file.
        link_only: write no blob; False when there is none (Remote then sends it). A cache that cannot be written (a full drive) is one [RED] line: the build goes on without it"""
        mirror_item = None
        with self.lock:
            try:
                with self.batch():
                    row = self.db.execute('SELECT id FROM blob WHERE hash=?', (digest,)).fetchone()
                    if row:
                        blob = row[0]
                        if self.shared_mtl and _is_shared_mtl_entry(name):
                            b_row = self.db.execute(f'SELECT {"codec, payload" if self.v2 else "0, data"} FROM blob WHERE id=?', (blob,)).fetchone()
                            if b_row: mirror_item = (name, digest, b_row[0], bytes(b_row[1]))
                    elif link_only: return False
                    elif self.v2:
                        c, p = payload_of(True)
                        blob = self.db.execute('INSERT INTO blob(hash, codec, payload) VALUES(?, ?, ?)', (digest, c, p)).lastrowid
                        if self.shared_mtl and _is_shared_mtl_entry(name):
                            mirror_item = (name, digest, c, bytes(p))
                    else:
                        raw = payload_of(False)
                        blob = self.db.execute('INSERT INTO blob(hash, data) VALUES(?, ?)', (digest, raw)).lastrowid
                        if self.shared_mtl and _is_shared_mtl_entry(name):
                            mirror_item = (name, digest, RAW, bytes(raw))
                    self.db.execute('INSERT OR REPLACE INTO entry(name, blob, mtime) VALUES(?, ?, ?)', (name, blob, time.time() if when is None else when))
            except sqlite3.OperationalError as e:
                if any(w in str(e) for w in _DAMAGED): self._damage(e)
                elif not self.full: self.full = True; self.say(f'[RED] the shader compile cache {self.path} cannot be written, the build goes on without it: {e}')
            except sqlite3.DatabaseError as e:
                if not self._damage(e): raise
        if mirror_item is not None and not self.full:
            self._mirror_shared([mirror_item])
        return True

    def has_blobs(self, digests):
        """Return [bool] indicating which Blake2b-128 blob digests already exist in main.blob."""
        if not digests: return []
        uniq = list(dict.fromkeys(digests))
        found = set()
        for i in range(0, len(uniq), 500):
            chunk = uniq[i:i + 500]
            ph = ','.join('?' * len(chunk))
            for r in self._run(f'SELECT hash FROM blob WHERE hash IN ({ph})', *chunk):
                found.add(bytes(r[0]))
        return [d in found for d in digests]

    def _put_many_in_batch(self, items, when=None, mirror_out=None):
        ts = time.time() if when is None else when
        by_hash: dict[bytes, int] = {}
        digests = list(dict.fromkeys(d for _, d, _, _ in items))
        for i in range(0, len(digests), 500):
            chunk = digests[i:i + 500]
            ph = ','.join('?' * len(chunk))
            for bid, h in self.db.execute(f'SELECT id, hash FROM blob WHERE hash IN ({ph})', chunk).fetchall():
                by_hash[bytes(h)] = bid
        for name, digest, codec, payload in items:
            bid = by_hash.get(digest)
            if bid is None:
                if codec is None or payload is None:
                    raise _MissingBlobs
                if self.v2:
                    bid = self.db.execute('INSERT INTO blob(hash, codec, payload) VALUES(?, ?, ?)', (digest, codec, payload)).lastrowid
                else:
                    raw = payload if codec == RAW else _decode(codec, payload)
                    bid = self.db.execute('INSERT INTO blob(hash, data) VALUES(?, ?)', (digest, raw)).lastrowid
                assert bid is not None
                by_hash[digest] = bid
            self.db.execute('INSERT OR REPLACE INTO entry(name, blob, mtime) VALUES(?, ?, ?)', (name, bid, ts))
            if mirror_out is not None and self.shared_mtl and _is_shared_mtl_entry(name):
                if codec is not None and payload is not None:
                    mirror_out.append((name, digest, codec, payload))
                else:
                    b_row = self.db.execute(f'SELECT {"codec, payload" if self.v2 else "0, data"} FROM blob WHERE id=?', (bid,)).fetchone()
                    if b_row: mirror_out.append((name, digest, b_row[0], bytes(b_row[1])))

    def put_many(self, items, when=None):
        """Store multiple entries in one transaction. Accepts either {name: bytes} or [(name, digest, codec_or_None, payload_or_None)]."""
        if not items: return True
        if isinstance(items, dict):
            prepared = []
            # Compute digests and compress outside self.lock when possible
            for name, data in items.items():
                d = hashlib.blake2b(data, digest_size=16).digest()
                c, p = _encode(data) if self.v2 else (RAW, data)
                prepared.append((name, d, c, p))
            items = prepared
        mirror: list = []
        with self.lock:
            was_resets = self.resets
            try:
                with self.batch():
                    self._put_many_in_batch(items, when=when, mirror_out=mirror if self.shared_mtl else None)
            except _MissingBlobs:
                return False
            except sqlite3.OperationalError as e:
                if any(w in str(e) for w in _DAMAGED): self._damage(e)
                elif not self.full: self.full = True; self.say(f'[RED] the shader compile cache {self.path} cannot be written, the build goes on without it: {e}')
                return False
            except sqlite3.DatabaseError as e:
                if not self._damage(e): raise
                return False
            if self.full or self.resets != was_resets:
                return False
        if mirror:
            self._mirror_shared(mirror)
        return True

    def adopt_prefixes(self, src_path, prefixes):
        """Bulk-copy all entries matching any prefix in prefixes from src_path into this file in one ATTACH transaction."""
        uniq = sorted(set(prefixes))
        if not uniq or not os.path.isfile(src_path) or os.path.realpath(src_path) == os.path.realpath(self.path):
            return 0
        with self.lock:
            was_resets, attached, total = self.resets, False, 0
            try:
                try:
                    self.db.execute('ATTACH DATABASE ? AS old', (os.fspath(src_path),))
                    attached = True
                    old_v2 = _compressed(self.db, 'old')
                except sqlite3.DatabaseError as e:
                    if _is_damaged(e): return 0
                    raise
                try:
                    with self.batch():
                        for prefix in uniq:
                            hi = prefix + '\U0010ffff'
                            pick = 'FROM old.entry e JOIN old.blob b ON b.id=e.blob WHERE e.name>=? AND e.name<?'
                            if self.v2 == old_v2:
                                cols = 'hash, codec, payload' if self.v2 else 'hash, data'
                                self.db.execute(f'INSERT OR IGNORE INTO main.blob({cols}) SELECT {", ".join("b." + c for c in cols.split(", "))} {pick}', (prefix, hi))
                            else:
                                new = ' AND b.hash NOT IN (SELECT hash FROM main.blob)'
                                if self.v2:
                                    rows = self.db.execute(f'SELECT DISTINCT b.hash, b.data {pick}{new}', (prefix, hi)).fetchall()
                                    self.db.executemany('INSERT OR IGNORE INTO main.blob(hash, codec, payload) VALUES(?, ?, ?)', ((h, *_encode(bytes(d))) for h, d in rows))
                                else:
                                    rows = self.db.execute(f'SELECT DISTINCT b.hash, b.codec, b.payload {pick}{new}', (prefix, hi)).fetchall()
                                    self.db.executemany('INSERT OR IGNORE INTO main.blob(hash, data) VALUES(?, ?)', ((h, _decode(c, p)) for h, c, p in rows))
                            total += self.db.execute(
                                'INSERT OR IGNORE INTO main.entry(name, blob, mtime) SELECT e.name, m.id, e.mtime '
                                'FROM old.entry e JOIN old.blob b ON b.id=e.blob JOIN main.blob m ON m.hash=b.hash '
                                'WHERE e.name>=? AND e.name<?',
                                (prefix, hi),
                            ).rowcount
                except sqlite3.DatabaseError as e:
                    if not _is_damaged(e): raise
                    if not self._damage(e): raise
                    return 0
                except (RuntimeError, TypeError, *_BAD_FRAME):
                    return 0
            finally:
                if attached and self.resets == was_resets:
                    with contextlib.suppress(sqlite3.Error): self.db.execute('DETACH DATABASE old')
        return 0 if self.full or self.resets != was_resets else total

    def backfill_shared_mtl(self):
        """Bulk-copy any metallib/<target>/ entries from this DB and local older generations into shared_mtl (best-effort)."""
        if not self.shared_mtl: return 0
        own_shared = os.path.realpath(self.shared_mtl)
        sources = [p for p in [self.path, *self.local_older_paths] if os.path.isfile(p) and os.path.realpath(p) != own_shared]
        if not sources: return 0
        total = 0
        try:
            with self._shared_lock:
                if self._shared_writer is None:
                    self._shared_writer = Store(self.shared_mtl, say=lambda *_: None)
                for src in sources:
                    for t in TARGETS:
                        try: total += self._shared_writer.take(src, f'metallib/{t}/', links_only=False)
                        except _SourceDamaged: break
                        except sqlite3.Error: continue
        except Exception:
            return total
        return total

    def put(self, name, data, when=None):
        """An entry's bytes, replacing what it held. A cache that cannot be written (a full drive) is one [RED] line: the build goes on without it"""
        digest = hashlib.blake2b(data, digest_size=16).digest()
        encoded = None
        if self.v2 and not self._run('SELECT 1 FROM blob WHERE hash=?', digest): encoded = _encode(data)   # outside the lock, so threads compress side by side (unless this one is in a batch)
        self._store(name, digest, lambda v2: (encoded or _encode(data)) if v2 else data, when)

    def put_link(self, name, digest, when=None):   # Remote: name pointed at a blob the file holds; False when it holds none, and the worker sends the blob (put_blob)
        return self._store(name, digest, None, when, link_only=True)

    def put_blob(self, name, digest, codec, payload, when=None):   # Remote: a blob its worker hashed and encoded (encoded for the form the worker knew; a raw file takes the bytes)
        self._store(name, digest, lambda v2: (codec, payload) if v2 else payload if codec == RAW else _decode(codec, payload), when)

    @contextlib.contextmanager
    def batch(self):
        """Several entries as one write: a stop leaves all of them or none (a shader's outputs and the index naming them), and thousands take one commit. Nests; the outermost commits"""
        with self.lock:
            if self.db.in_transaction: yield; return
            was, was_resets = self.full, self.resets
            self.db.execute('BEGIN IMMEDIATE')
            try: yield
            except BaseException:
                if self.db.in_transaction: self.db.rollback()
                raise
            else:
                if (self.full and not was) or self.resets != was_resets:
                    if self.db.in_transaction: self.db.rollback()
                else:
                    try: self.db.commit()
                    except sqlite3.OperationalError as e:
                        with contextlib.suppress(sqlite3.Error):
                            if self.db.in_transaction: self.db.rollback()
                        if any(w in str(e) for w in _DAMAGED): self._damage(e)
                        elif not self.full: self.full = True; self.say(f'[RED] the shader compile cache {self.path} cannot be written, the build goes on without it: {e}')
                    except sqlite3.DatabaseError as e:
                        with contextlib.suppress(sqlite3.Error):
                            if self.db.in_transaction: self.db.rollback()
                        if not self._damage(e): raise

    def prune_shaders(self, keep, since):
        """Remove the shader/<64 hex digits>/ and full/<64 hex digits>/ entries not in keep and all written before since, and the bytes nothing names any more, giving their pages back. Other names stay.
        Returns (shaders removed, bytes of their sources and reflection: their libraries are shared with metallib/)"""
        rows = self._run(
            f"SELECT e.name, e.mtime, length(b.{'payload' if self.v2 else 'data'}) "
            "FROM entry e JOIN blob b ON b.id=e.blob "
            "WHERE (e.name>='shader/' AND e.name<'shader0') OR (e.name>='full/' AND e.name<'full0')"
        )   # stored bytes
        newest, size, names = {}, {}, {}
        for name, mtime, n in rows:
            m = SHADER_ENTRY.match(name)
            if not m: continue
            d = m.group(1); newest[d] = max(newest.get(d, 0), mtime); names.setdefault(d, []).append(name)
            if not name.endswith('.metallib'): size[d] = size.get(d, 0) + n
        gone = [d for d in newest if d not in keep and newest[d] < since]
        if not gone: return 0, 0
        with self.lock:
            try:
                with self.batch():
                    self.db.executemany('DELETE FROM entry WHERE name=?', ((n,) for d in gone for n in names[d]))
                    self.db.execute('DELETE FROM blob WHERE id NOT IN (SELECT blob FROM entry)')
            except sqlite3.DatabaseError as e:
                if not self._damage(e): raise
                return 0, 0
        self._run('PRAGMA incremental_vacuum')
        return len(gone), sum(size.get(d, 0) for d in gone)

    def delete_prefix(self, prefix):
        """Remove every entry whose name starts with prefix, and the bytes nothing names any more, giving their pages back (dmsh_build.py's staged outputs once its image is written)"""
        with self.lock:
            try:
                with self.batch():
                    self.db.execute('DELETE FROM entry WHERE name>=? AND name<?', (prefix, prefix + '\U0010ffff'))
                    self.db.execute('DELETE FROM blob WHERE id NOT IN (SELECT blob FROM entry)')
            except sqlite3.DatabaseError as e:
                if not self._damage(e): raise
        self._run('PRAGMA incremental_vacuum')

    def holds(self, prefix): return bool(self._run('SELECT 1 FROM entry WHERE name>=? AND name<? LIMIT 1', prefix, prefix + '\U0010ffff'))

    def _old_damaged(self, prefix, hi, old_v2, links_only):
        col = 'payload' if old_v2 else 'data'
        sql = ('SELECT count(e.mtime), count(b.hash)' + ('' if links_only else f', count(substr(b.{col}, -1, 1))')
               + ' FROM old.entry e JOIN old.blob b ON b.id=e.blob WHERE e.name>=? AND e.name<?')
        try:
            self.db.execute(sql, (prefix, hi)).fetchall()
            return self.db.execute('PRAGMA old.quick_check(1)').fetchall() != [('ok',)]
        except sqlite3.DatabaseError as e:
            if _is_damaged(e): return True
            raise

    def take(self, path, prefix, *, links_only=False, exclude_shared=None):
        """Copy the entries of the cache file path whose names start with prefix into this one, as they are (bytes, names, times); an entry this file holds stays. With links_only, take only names whose bytes are already here.
        With exclude_shared, opens that shared DB read-only and skips any (name, blob.hash) pair already stored there without copying its blob payload. Returns the number taken.
        Between the two forms a blob is compressed (a raw file's into a compressed one) or decoded (the other way); a frame goes into a compressed file as it is"""
        hi = prefix + '\U0010ffff'
        shared_pairs = None
        if exclude_shared and os.path.isfile(exclude_shared):
            rp = os.path.realpath(exclude_shared)
            if rp not in (os.path.realpath(self.path), os.path.realpath(path)):
                try:
                    with contextlib.closing(sqlite3.connect(Path(exclude_shared).resolve().as_uri() + '?mode=ro', uri=True, timeout=WAIT, isolation_level=None)) as sdb:
                        shared_pairs = {(n, bytes(h)) for n, h in sdb.execute(
                            'SELECT e.name, b.hash FROM entry e JOIN blob b ON b.id=e.blob WHERE e.name>=? AND e.name<?', (prefix, hi)
                        ).fetchall()}
                except sqlite3.Error:
                    shared_pairs = None
        with self.lock:
            was_resets, attached, used_take_want, n = self.resets, False, False, 0
            try:
                try:
                    self.db.execute('ATTACH DATABASE ? AS old', (os.fspath(path),))
                    attached = True
                    old_v2 = _compressed(self.db, 'old')
                except sqlite3.DatabaseError as e:
                    if _is_damaged(e): raise _SourceDamaged(e) from e
                    raise
                try:
                    if shared_pairs is not None:
                        old_pairs = [(nm, bytes(h)) for nm, h in self.db.execute(
                            'SELECT e.name, b.hash FROM old.entry e JOIN old.blob b ON b.id=e.blob WHERE e.name>=? AND e.name<?', (prefix, hi)
                        ).fetchall()]
                        need = [(nm,) for nm, h in old_pairs if (nm, h) not in shared_pairs]
                        if not need:
                            return 0
                        used_take_want = True
                        self.db.execute('CREATE TEMP TABLE IF NOT EXISTS _take_want(name TEXT PRIMARY KEY)')
                        self.db.execute('DELETE FROM temp._take_want')
                        self.db.executemany('INSERT OR IGNORE INTO temp._take_want(name) VALUES(?)', need)
                        pick = 'FROM old.entry e JOIN old.blob b ON b.id=e.blob JOIN temp._take_want w ON w.name=e.name WHERE e.name>=? AND e.name<?'
                        entry_sql = ('INSERT OR IGNORE INTO main.entry(name, blob, mtime) SELECT e.name, m.id, e.mtime '
                                     'FROM old.entry e JOIN old.blob b ON b.id=e.blob JOIN temp._take_want w ON w.name=e.name JOIN main.blob m ON m.hash=b.hash '
                                     'WHERE e.name>=? AND e.name<?')
                    else:
                        pick = 'FROM old.entry e JOIN old.blob b ON b.id=e.blob WHERE e.name>=? AND e.name<?'
                        entry_sql = ('INSERT OR IGNORE INTO main.entry(name, blob, mtime) SELECT e.name, m.id, e.mtime '
                                     'FROM old.entry e JOIN old.blob b ON b.id=e.blob JOIN main.blob m ON m.hash=b.hash '
                                     'WHERE e.name>=? AND e.name<?')
                    with self.batch():
                        if links_only: pass   # the join below already excludes missing blobs
                        elif self.v2 == old_v2:
                            cols = 'hash, codec, payload' if self.v2 else 'hash, data'
                            self.db.execute(f'INSERT OR IGNORE INTO main.blob({cols}) SELECT {", ".join("b." + c for c in cols.split(", "))} {pick}', (prefix, hi))
                        else:
                            new = ' AND b.hash NOT IN (SELECT hash FROM main.blob)'
                            if self.v2:
                                rows = self.db.execute(f'SELECT DISTINCT b.hash, b.data {pick}{new}', (prefix, hi)).fetchall()
                                self.db.executemany('INSERT OR IGNORE INTO main.blob(hash, codec, payload) VALUES(?, ?, ?)', ((h, *_encode(bytes(d))) for h, d in rows))
                            else:
                                rows = self.db.execute(f'SELECT DISTINCT b.hash, b.codec, b.payload {pick}{new}', (prefix, hi)).fetchall()
                                self.db.executemany('INSERT OR IGNORE INTO main.blob(hash, data) VALUES(?, ?)', ((h, _decode(c, p)) for h, c, p in rows))
                        n = self.db.execute(entry_sql, (prefix, hi)).rowcount
                except sqlite3.DatabaseError as e:
                    if not _is_damaged(e): raise
                    if self._old_damaged(prefix, hi, old_v2, links_only): raise _SourceDamaged(e) from e
                    if not self._damage(e): raise
                    return 0
                except (RuntimeError, TypeError, *_BAD_FRAME) as e:
                    if zstd is not None and isinstance(e, zstd.ZstdError): raise _SourceDamaged(e) from e
                    raise
            finally:
                if used_take_want and self.resets == was_resets:
                    with contextlib.suppress(sqlite3.Error): self.db.execute('DROP TABLE IF EXISTS temp._take_want')
                if attached and self.resets == was_resets:
                    with contextlib.suppress(sqlite3.Error): self.db.execute('DETACH DATABASE old')
        return 0 if self.full or self.resets != was_resets else n

    def close(self):   # also flushes deferred adopts and folds the write-ahead log into the file, so that one file is left
        if self._flush_mirror is not None:
            with contextlib.suppress(Exception): self._flush_mirror()
        with contextlib.suppress(sqlite3.Error, OSError): self.flush_adopts()
        with self._shared_lock:
            if self._shared_writer is not None:
                self._shared_writer.close()
                self._shared_writer = None
        with self.lock, contextlib.suppress(sqlite3.Error): self.db.close()
        if self.older: self.older.close()


class _Gone(Exception): pass    # a worker's end closed inside its batch
class _Abort(Exception): pass   # a worker's batch raised
class _MissingBlobs(Exception): pass   # a put_many link-only entry's blob disappeared before commit


class _ThreadReader:
    """Per-server-thread read-only SQLite connections inside the parent process for lock-free WAL reads."""
    def __init__(self, store: Store):
        self.store = store
        self._resets = -1
        self._dropped: frozenset[str] = frozenset()
        self._db: 'sqlite3.Connection | None' = None
        self._v2 = True
        self._older: '_ReadOnly | None' = None

    def _ensure(self):
        if self.store.network: return False
        cur_resets = self.store.resets
        cur_dropped = self.store._dropped_older
        if self._db is not None and self._resets == cur_resets and self._dropped == cur_dropped:
            return True
        self.close()
        if not os.path.isfile(self.store.path):
            return False
        try:
            self._db = sqlite3.connect(Path(self.store.path).resolve().as_uri() + '?mode=ro', uri=True, timeout=WAIT, isolation_level=None)
            self._v2 = _compressed(self._db)
            active_older = [p for p in self.store._older_paths if p not in cur_dropped and os.path.realpath(p) not in cur_dropped]
            if active_older:
                self._older = _ReadOnly(
                    active_older,
                    lambda *_: None,
                    self.store._older_prefixes,
                    per_path_prefixes=self.store._older_per_path_prefixes,
                    permanent_paths=self.store._older_permanent_paths,
                    on_drop=self.store._on_older_drop,
                )
            if self.store.resets != cur_resets:
                self.close()
                return False
            self._resets = cur_resets
            self._dropped = cur_dropped
            return True
        except sqlite3.Error:
            self.close()
            return False

    def call(self, op, args):
        if not self._ensure(): return False, None
        db = self._db
        assert db is not None
        try:
            if op == 'get_local_raw':
                name, = args
                rows = db.execute(_get_sql(self._v2), (name,)).fetchall()
                if not rows: return True, None
                if not isinstance(rows[0][1], (bytes, bytearray, memoryview)):
                    return False, None   # let Store handle corruption recovery
                return True, (rows[0][0], bytes(rows[0][1]))
            if op == 'get_raw':
                name, = args
                rows = db.execute(_get_sql(self._v2), (name,)).fetchall()
                if rows:
                    if not isinstance(rows[0][1], (bytes, bytearray, memoryview)):
                        return False, None   # let Store handle corruption recovery
                    return True, (rows[0][0], bytes(rows[0][1]))
                if self._older:
                    got = self._older.get_raw_blob(name)
                    if got is None: return True, None
                    _, codec, payload, from_v2, src_path, is_perm = got
                    if self._v2 != from_v2: return False, None   # let Store convert v1<->v2
                    if not is_perm: self.store._queue_adopt(src_path, name)
                    return True, (codec, payload)
                return True, None
            if op == 'has':
                name, = args
                if db.execute('SELECT 1 FROM entry WHERE name=?', (name,)).fetchone():
                    return True, True
                return True, bool(self._older and self._older.has(name))
            if op == 'has_blobs':
                digests, = args
                if not digests: return True, []
                uniq = list(dict.fromkeys(digests))
                found = set()
                for i in range(0, len(uniq), 500):
                    chunk = uniq[i:i + 500]
                    ph = ','.join('?' * len(chunk))
                    for r in db.execute(f'SELECT hash FROM blob WHERE hash IN ({ph})', chunk).fetchall():
                        found.add(bytes(r[0]))
                return True, [d in found for d in digests]
            if op == 'names':
                prefix, = args
                local = {r[0] for r in db.execute('SELECT name FROM entry WHERE name>=? AND name<?', (prefix, prefix + '\U0010ffff')).fetchall()}
                return True, (local | self._older.names(prefix) if self._older else local)
            if op == 'blob_ids':
                prefix, = args
                return True, dict(db.execute('SELECT name, blob FROM entry WHERE name>=? AND name<?', (prefix, prefix + '\U0010ffff')).fetchall())
        except sqlite3.Error:
            self.close()
            return False, None
        return False, None

    def close(self):
        if self._db is not None:
            with contextlib.suppress(sqlite3.Error): self._db.close()
            self._db = None
        if self._older is not None:
            self._older.close()
            self._older = None


class Served:
    """A store for forked worker processes (dmsh_build.py's), which must not open the file themselves: Apple's SQLite (/usr/lib/libsqlite3.dylib, which Xcode's Python and Pythons built
    from source use) calls os_signpost when it opens a database, and in a fork of a process that has opened one, that call reads the parent's logging state at an address the child does
    not have (SIGSEGV in _os_log_preferences_refresh, GitHub issue #2354). So the process that opened the store makes every call: each worker has a pipe to a thread here.
    Reads outside an active worker batch run concurrently on per-thread ?mode=ro connections (zero Store.lock contention), and put_many bundles coalesce into shared commits on a writer queue."""
    OPS = ('get', 'get_raw', 'get_local', 'get_local_raw', 'has', 'has_blobs', 'names', 'blob_ids', 'put', 'put_link', 'put_blob', 'put_many', 'delete_prefix')
    RO_OPS = ('get_raw', 'get_local_raw', 'has', 'has_blobs', 'names', 'blob_ids')
    COALESCE_MAX = 64

    def __init__(self, store, n):
        ctx = multiprocessing.get_context('fork')
        self.store, self.pipes, self.taken = store, [ctx.Pipe() for _ in range(n)], ctx.Value('i', 0)
        self._write_q: queue.Queue = queue.Queue()
        self._mirror_q: queue.Queue = queue.Queue()
        self._mirror_started = False

    def start(self):
        self._mirror_started = True
        self.store._flush_mirror = self._mirror_q.join
        threading.Thread(target=self._mirror_loop, daemon=True).start()
        threading.Thread(target=self._writer_loop, daemon=True).start()
        for here, there in self.pipes:
            there.close()   # so that a dead worker ends its thread's read
            threading.Thread(target=self._serve, args=(here,), daemon=True).start()

    def _mirror_loop(self):
        while True:
            items = self._mirror_q.get()
            try:
                self.store._mirror_shared(items)
            finally:
                self._mirror_q.task_done()

    def worker(self):
        with self.taken.get_lock(): i = self.taken.value; self.taken.value += 1
        for j, (here, there) in enumerate(self.pipes):
            here.close()
            if j != i: there.close()
        return Remote(self.pipes[i][1], self.store.v2, self.store.resets)

    def _writer_loop(self):
        s = self.store
        while True:
            first = self._write_q.get()
            batch = [first]
            while len(batch) < self.COALESCE_MAX:
                try: batch.append(self._write_q.get_nowait())
                except queue.Empty: break
            mirror: list = []
            bundle_res: list[tuple[bool, object]] = [(True, True)] * len(batch)
            with s.lock:
                was_resets = s.resets
                need_replay = False
                try:
                    with s.batch():
                        for items, when, _, _ in batch:
                            s._put_many_in_batch(items, when=when, mirror_out=mirror if s.shared_mtl else None)
                except _MissingBlobs:
                    need_replay = True
                except sqlite3.OperationalError as e:
                    if any(w in str(e) for w in _DAMAGED): s._damage(e)
                    elif not s.full: s.full = True; s.say(f'[RED] the shader compile cache {s.path} cannot be written, the build goes on without it: {e}')
                    bundle_res = [(True, False)] * len(batch)
                except sqlite3.DatabaseError as e:
                    if not s._damage(e):
                        bundle_res = [(False, e)] * len(batch)
                    else:
                        bundle_res = [(True, False)] * len(batch)
                except Exception as e:
                    if len(batch) > 1:
                        need_replay = True
                    else:
                        bundle_res = [(False, e)]
                if need_replay:
                    # One or more bundles had a missing blob or per-bundle error; replay per-bundle so valid siblings still commit.
                    mirror.clear()
                    for idx, (items, when, _, _) in enumerate(batch):
                        b_mirror: list = []
                        b_resets = s.resets
                        try:
                            with s.batch():
                                s._put_many_in_batch(items, when=when, mirror_out=b_mirror if s.shared_mtl else None)
                        except _MissingBlobs:
                            bundle_res[idx] = (True, False)
                        except sqlite3.OperationalError as e:
                            if any(w in str(e) for w in _DAMAGED): s._damage(e)
                            elif not s.full: s.full = True; s.say(f'[RED] the shader compile cache {s.path} cannot be written, the build goes on without it: {e}')
                            bundle_res[idx] = (True, False)
                        except sqlite3.DatabaseError as e:
                            if not s._damage(e):
                                bundle_res[idx] = (False, e)
                            else:
                                bundle_res[idx] = (True, False)
                        except Exception as e:
                            bundle_res[idx] = (False, e)
                        else:
                            if s.full or s.resets != b_resets:
                                bundle_res[idx] = (True, False)
                            else:
                                bundle_res[idx] = (True, True)
                                mirror.extend(b_mirror)
                reset_or_full = s.full or (s.resets != was_resets)
            for idx, (_, _, ev, box) in enumerate(batch):
                ok_i, val_i = bundle_res[idx]
                if ok_i and reset_or_full:
                    val_i = False
                box.append((ok_i, val_i))
                ev.set()
            if mirror and not reset_or_full:
                if self._mirror_started:
                    self._mirror_q.put(mirror)
                else:
                    s._mirror_shared(mirror)

    def _serve(self, conn):
        reader = _ThreadReader(self.store)
        try:
            with contextlib.suppress(_Gone, EOFError, OSError): self._calls(conn, False, reader)
        finally:
            reader.close()

    def _calls(self, conn, inside, reader):   # answers a worker's calls: until its end closes, or inside its batch until the batch ends
        s = self.store
        while True:
            try: op, args = conn.recv()
            except (EOFError, OSError):
                if inside: raise _Gone from None
                return
            if op == 'end' and inside: return
            if op == 'abort' and inside: raise _Abort
            try:
                if op == 'begin' and not inside:
                    try:
                        with s.batch(): conn.send((True, None, s.full, s.resets)); self._calls(conn, True, reader)
                    except _Abort: pass
                    value = None   # the answer to the batch's end, once it is committed or rolled back
                elif not inside and op in self.RO_OPS:
                    handled, val = reader.call(op, args)
                    value = val if handled else getattr(s, op)(*args)
                elif not inside and op == 'put_many':
                    items, when = args
                    ev, box = threading.Event(), []
                    self._write_q.put((items, when, ev, box))
                    ev.wait()
                    ok_w, val_w = box[0]
                    if not ok_w: raise val_w
                    value = val_w
                elif op in self.OPS: value = getattr(s, op)(*args)
                else: raise ValueError(f'shader cache: no call {op!r}')
            except _Gone: raise
            except Exception as e: conn.send((False, e, s.full, s.resets))
            else: conn.send((True, value, s.full, s.resets))


class Remote(_Files):
    """A worker's store (Served.worker): each call is made by the process that opened the file; hashing, compression and decompression run here, in the worker
    (upstream NXNative 5fa41f315), so a blob the file already holds is linked by its hash without its bytes crossing the pipe"""
    def __init__(self, conn, v2=True, resets=0): self.conn, self.v2, self.lock, self.inside, self.full, self.resets = conn, v2, threading.RLock(), False, False, resets

    def _call(self, op, *args):
        with self.lock:
            self.conn.send((op, args)); ok, value, self.full, self.resets = self.conn.recv()
        if not ok: raise value
        return value

    def get(self, name) -> bytes | None:
        raw = self._call('get_raw', name)
        if raw is None: return None
        try: return _decode(*raw)
        except _BAD_FRAME: return self._call('get', name)   # the process that opened the file finds the damage and makes the file anew

    def get_local(self, name) -> bytes | None:
        raw = self._call('get_local_raw', name)
        if raw is None: return None
        try: return _decode(*raw)
        except _BAD_FRAME: return self._call('get_local', name)

    def has(self, name): return self._call('has', name)
    def has_blobs(self, digests): return self._call('has_blobs', digests)
    def names(self, prefix): return self._call('names', prefix)
    def blob_ids(self, prefix): return self._call('blob_ids', prefix)
    def put(self, name, data, when=None):
        digest = hashlib.blake2b(data, digest_size=16).digest()
        if self._call('put_link', name, digest, when): return
        self._call('put_blob', name, digest, *(_encode(data) if self.v2 else (RAW, data)), when)
    def put_many(self, entries, when=None):
        """Hash entries in the worker, probe existing blobs once, compress only missing blobs in the worker, and send one coalesced put_many RPC."""
        if not entries: return True
        pairs = [(name, data, hashlib.blake2b(data, digest_size=16).digest()) for name, data in entries.items()]
        uniq_digests = list(dict.fromkeys(d for _, _, d in pairs))
        present = dict(zip(uniq_digests, self.has_blobs(uniq_digests)))
        encoded_cache: dict[bytes, tuple[int, bytes]] = {}
        items = []
        used_link_only = False
        for name, data, d in pairs:
            if present.get(d):
                items.append((name, d, None, None))
                used_link_only = True
            else:
                enc = encoded_cache.get(d)
                if enc is None:
                    enc = _encode(data) if self.v2 else (RAW, data)
                    encoded_cache[d] = enc
                items.append((name, d, enc[0], enc[1]))
        if self._call('put_many', items, when):
            return True
        if self.full or not used_link_only:
            return False
        full_items = []
        for name, data, d in pairs:
            enc = encoded_cache.get(d)
            if enc is None:
                enc = _encode(data) if self.v2 else (RAW, data)
                encoded_cache[d] = enc
            full_items.append((name, d, enc[0], enc[1]))
        return self._call('put_many', full_items, when)
    def delete_prefix(self, prefix): self._call('delete_prefix', prefix)

    @contextlib.contextmanager
    def batch(self):   # as Store.batch: nests, and the lock is held for all of it
        with self.lock:
            if self.inside: yield; return
            self._call('begin'); self.inside = True
            try: yield
            except BaseException: self.inside = False; self._call('abort'); raise
            else: self.inside = False; self._call('end')


def _adopted_name(name):
    """What a file of the old folder is called here, None for one not taken. A shader/ or index/ entry's digest covers the chain's code, which the change to this file moved, so none can hit. A variant/ entry from
    before shader compiles read their source from standard input (f2a50f35) holds its source's file name in its function constants, so its bytes differ from a fresh compile's: few, and cheap to compile again.
    The compile results are the ones worth keeping, and their digests cover the MSL and the compiler alone"""
    m = re.fullmatch(r'metallib/([^/]+)/[0-9a-f]{2}/([^/]+\.metallib)', name.replace('\\', '/'))
    if not m or m.group(1) in ('.', '..') or m.group(2) in ('.', '..'): return None
    return f'metallib/{m.group(1)}/{m.group(2)}'


def adopt(old, path, say=print):
    """A compile cache from before this file (the folder old, or old.tar: tree_tar.py) into the file path, and the old one removed, so a build folder converts by itself at its next build. A damaged tar costs the work it held.
    Returns the number of entries taken"""
    folder, tar = os.fspath(old), f'{os.fspath(old)}.tar'
    leftovers = [p for p in (f'{folder}.gone', f'{folder}.unpack', f'{tar}.part') if os.path.lexists(p)]
    if not (os.path.isdir(folder) or os.path.isfile(tar) or leftovers): return 0
    n, store = 0, None
    def take(name, read):
        nonlocal n, store
        new = _adopted_name(name.removeprefix('./'))
        if new is None or os.path.basename(name).startswith('._'): return
        store = store or Store(path, say)
        store.put(new, read()); n += 1
    def in_batches(items):
        for i, item in enumerate(items):
            if not i % 2000 and store is not None and store.db.in_transaction: store.db.commit()
            if store is not None and not store.db.in_transaction: store.db.execute('BEGIN IMMEDIATE')
            yield item
        if store is not None and store.db.in_transaction: store.db.commit()
    try:
        if os.path.isfile(tar):
            say(f'moving the compile cache {tar} into one file read in place')
            with tarfile.open(tar, 'r:') as t:
                for m in in_batches(t):
                    source = t.extractfile(m) if m.isfile() else None
                    if source: take(m.name, source.read)
    except (tarfile.TarError, OSError) as e: say(f'[RED] could not read {tar}, the build goes on without it: {e}')
    if os.path.isdir(folder):   # the newer of the two, when a stopped build left both
        say(f'moving the compile cache {folder} into one file read in place')
        def files():
            for d, _, fs in os.walk(folder):
                for f in fs: yield os.path.join(d, f)
        for p in in_batches(files()):
            def read(p=p):
                with open(p, 'rb') as f: return f.read()
            take(os.path.relpath(p, folder), read)
    if store is not None: store.close()
    for p in [folder, tar] + leftovers:
        try:
            if os.path.isdir(p) and not os.path.islink(p): shutil.rmtree(p, onexc=lambda f, q, e: None if isinstance(e, FileNotFoundError) else (_ for _ in ()).throw(e))
            elif os.path.lexists(p): os.unlink(p)
        except OSError as e: say(f'[RED] could not remove the old compile cache {p}: {e}')
    return n


def exists(path): return os.path.isfile(os.fspath(path))


def chain_file(folder, chain): return os.path.join(os.fspath(folder), f'cas-{chain}.db')


def for_chain(folder, chain, say=print, *, prefixes=('metallib/',), defer_adopts=False, **kw):
    """The cache of chain's build in a cache folder: its own file, cas-<chain>.db, over the folder's other generations (serving prefixes, deferred/adopted into this file)
    and optional cross-game shared Metal compile cache (DMSH_SHARED_MTL_CACHE, permanent and metallib/-only)."""
    older = list(generations(folder))
    shared = os.environ.get('DMSH_SHARED_MTL_CACHE')
    cur = chain_file(folder, chain)
    shared_mtl = shared if (shared and shared != '0' and os.path.realpath(shared) != os.path.realpath(cur)) else None
    return Store(cur, say, older=older, older_prefixes=prefixes, shared_mtl=shared_mtl, defer_adopts=defer_adopts, **kw)


def _file_size(p): return sum(os.path.getsize(p + s) for s in ('', '-wal') if os.path.isfile(p + s))


def drop_generations(folder, chain, say=print, *, shared_mtl=None):
    """After a successful build of chain: remove the cache folder's other generations whole, the files of older chains and cas.db (the one file from before generations).
    The build copied in every Metal compile it reused; a target it compiled nothing for (iOS after a Mac-only build, the Mac after an iPhone-only one) first takes the compiles of the newest
    other generation that holds some, skipping any (name, hash) already stored in shared_mtl (opened read-only). Nothing goes without the chain's own file, or when copying fails (a full drive).
    Returns the names of the files removed"""
    cur = chain_file(folder, chain)
    others = [p for p in generations(folder) if os.path.realpath(p) != os.path.realpath(cur)]
    if not others or not os.path.isfile(cur): return []
    if shared_mtl is None: shared_mtl = os.environ.get('DMSH_SHARED_MTL_CACHE')
    exclude_shared = shared_mtl if (shared_mtl and str(shared_mtl) != '0' and os.path.isfile(shared_mtl) and os.path.realpath(shared_mtl) != os.path.realpath(cur)) else None
    store = Store(cur, say)
    try:
        if store.resets: return []
        damaged = set()
        for t in TARGETS:
            prefix = f'metallib/{t}/'
            # A shader hit adopts its library under shader/<digest>/... without asking the Metal cache.
            # Keep the MSL lookup for those same bytes too, so a later translator edit can still reuse them.
            links_only = store.holds(prefix)
            if store.resets: return []
            for p in others:
                if p in damaged: continue
                src = _ReadOnly([p], say)
                try: has = any(rows for rows, _ in src._each('SELECT 1 FROM entry WHERE name>=? AND name<? LIMIT 1', prefix, prefix + '\U0010ffff'))
                finally: src.close()
                if not has: continue
                try: n = store.take(p, prefix, links_only=links_only, exclude_shared=exclude_shared)
                except _SourceDamaged as e:
                    damaged.add(p)
                    say(f'[RED] the shader cache {p} is damaged and is dropped: {e}')
                    continue
                except sqlite3.OperationalError as e:
                    say(f'[RED] could not copy shader cache entries from {p}, keeping the old caches: {e}')
                    return []
                if store.full or store.resets: return []
                if n and not links_only: say(f'kept {n:,} {t} Metal compiles of {os.path.basename(p)}: this build compiled none for {t}')
                links_only = True
    finally: store.close()
    gone, size = [], 0
    for p in others:
        n = _file_size(p)
        try:
            for s in ('', '-wal', '-shm', '-journal', '.lock'):
                with contextlib.suppress(FileNotFoundError): os.unlink(p + s)
        except OSError as e: say(f'[RED] could not remove the old shader compile cache {p}: {e}'); continue
        gone.append(os.path.basename(p)); size += n
    if gone: say(f'removed old shader compile caches {", ".join(gone)} ({size / 1e9:.2f} GB)')
    return gone


def main():
    import sys
    if len(sys.argv) != 2: sys.exit('usage: shader_cache.py <cas.db>: what it holds')
    s = Store(sys.argv[1])
    kinds = {}
    for name, in s._run('SELECT name FROM entry'): kinds[name.split('/', 1)[0]] = kinds.get(name.split('/', 1)[0], 0) + 1
    print(json.dumps({'entries': kinds, 'blobs': s._run('SELECT count(*) FROM blob')[0][0], 'bytes': os.path.getsize(sys.argv[1]), 'codec': 'zstd' if s.v2 else 'raw'}))
    s.close()


if __name__ == '__main__': main()
