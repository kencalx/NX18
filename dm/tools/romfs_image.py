#!/usr/bin/env python3
# Pack an extracted RomFS folder into one image file the host reads in place of the folder (hle_fs.c, "RomFS image"): DM_ROMFS may name the image instead of a folder.
# One file instead of hundreds of thousands copies to an iPhone at full speed (Tears of the Kingdom's 304,000 files ran the phone's file service out of open files), and the host
# keeps one descriptor open for the whole RomFS.
# Layout (little-endian):
#   header  32 bytes: magic "DMROMFS1", u64 index offset, u64 index size, u64 entry count
#   data    each file's bytes, one after another
#   index   entry count entries of 24 bytes: u64 a, u64 b, u32 name offset, u16 name length, u8 type (0 directory, 1 file), u8 flags
#           a directory: a = its first child's entry, b = its number of children; a file: a = data offset in the image, b = size
#           flags: 0, or 1 on a file that failed the NCA's hash check and was written as read (nx_extract --allow-damaged; the host names it in its log)
#           then the names, one pool. Entry 0 is the root (empty name). Each directory's children are consecutive entries sorted by name (bytes), so a lookup is a
#           binary search per path component; directories are numbered breadth-first.
# The index comes last, so a copy cut off partway has no valid index (the header points past the end of the file) and the host refuses it.
# Names are the guest names: a host name chosen on a case collision (.dm-case-N) is replaced by the one in its xattr, as hle_fs.c's guest_name does.
# Usage: romfs_image.py [--reuse] <RomFS folder> <out image>   (written to <out>.part, renamed at the end)
# --reuse checks the source tree's names and file metadata, the packer's version and the image's identity before keeping a previous image.
import argparse, concurrent.futures, hashlib, json, os, struct, subprocess, threading
from pathlib import Path

MAGIC = b'DMROMFS1'
MAGIC2 = b'DMROMFS2'
HEAD = struct.Struct('<8sQQQ')
HEAD2 = struct.Struct('<8sQQQQQ')
ENT = struct.Struct('<QQIHBB')
IMG_ENT_DAMAGED = 0x01
IMG_ENT_ZSTD = 0x10
IMG_ENT_ZSTD_DICT = 0x20
IMG_ENT_ZSTD_BLK = 0x40
IMG_ENT_LZ4_BLK = 0x50
IMG_ENT_PLAIN_HEAD = 0x80
IMG_ENT_COMP_MASK = IMG_ENT_ZSTD | IMG_ENT_ZSTD_DICT | IMG_ENT_ZSTD_BLK
IMG_COMP_VALID = frozenset({0, IMG_ENT_ZSTD, IMG_ENT_ZSTD_DICT, IMG_ENT_ZSTD_BLK, IMG_ENT_LZ4_BLK})
IMG_ZBLK_RAW_BIT = 1 << 63
ZBLK_SIZE = 131072   # 128 KiB independent seekable blocks
ZSTD_SKIP_EXTS = frozenset({'.zs', '.zst', '.webm', '.mp4', '.m4a', '.aac', '.opus', '.ogg', '.binka', '.png', '.jpg', '.jpeg', '.webp', '.zip', '.gz', '.bz2', '.xz', '.7z'})
GUEST_NAME = 'org.d2rmobile.guest-name'
# Files a dump tool leaves in every folder of the game's tree, which are not game files: an FTP dump keeps the server's listing as .listing (as the NUP spec's §6.3 says a producer
# may). Packed, a game that lists a folder sees one more entry: Nintendo Switch Sports Resort cuts each name at its first '.', loaded "Parameter/<folder>/" with an empty name, got
# no resource and crashed at main+0x9d7c60. A folder's artifacts are left out of the image (and out of a NUP's, pack_nup.py), as they are of the survey's file list
ARTIFACTS = {b'.listing'}


def guest(parent, name):
    if not name.startswith('.dm-case-'): return name
    r = subprocess.run(['xattr', '-p', GUEST_NAME, os.path.join(parent, name)], capture_output=True, text=True)
    return r.stdout.rstrip('\n') if r.returncode == 0 else name


def children(path):
    out = []
    with os.scandir(path) as it:
        for e in it:
            name, isdir = guest(path, e.name).encode(), e.is_dir(follow_symlinks=True)
            if isdir or name not in ARTIFACTS: out.append((name, e.path, isdir))
    out.sort()
    return out


def entries(src):
    root_st = os.stat(src)
    ents = [[b'', src, True, 0, 0]]   # name, host path, is dir, a, b
    ancestors = [{(root_st.st_dev, root_st.st_ino)}]
    i = 0
    while i < len(ents):   # breadth-first: each directory's children land as one consecutive run
        name, path, isdir, _, _ = ents[i]
        anc = ancestors[i]
        if isdir:
            kids = children(path)
            ents[i][3], ents[i][4] = len(ents), len(kids)
            for n, p, d in kids:
                child_anc = anc
                if d:
                    st = os.stat(p)
                    key = (st.st_dev, st.st_ino)
                    if key in anc: raise ValueError(f'symlink cycle in RomFS source: {p}')
                    child_anc = anc | {key}
                ents.append([n, p, d, 0, 0])
                ancestors.append(child_anc)
        i += 1
    return ents


def file_identity(path):   # not st_dev: macOS numbers a volume when it mounts it, so a reboot moved the Data volume from 16777234 to 16777232 and a 24 GB image was packed again, 8 minutes over SMB
    s = os.stat(path)
    return [s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns]


def source_digest(src, ents):
    h = hashlib.sha256(Path(__file__).read_bytes())
    h.update(os.fsencode(os.path.realpath(src)) + b'\0')
    for name, path, isdir, _, _ in ents:
        h.update(struct.pack('<I?', len(name), isdir)); h.update(name)
        h.update(json.dumps(file_identity(path)).encode() + b'\0')
    return h.hexdigest()


def reusable(dst, digest):   # whether dst is the image the stamp beside it says was made from inputs with this digest
    try: return json.loads(Path(dst + '.inputs.json').read_text()) == {'source': digest, 'image': file_identity(dst)}
    except (OSError, ValueError): return False


def layout(ents, end):
    """The header and the index (entries, then the name pool) of an image of ents whose files' a and b are filled in, the file data ending at end.
    write() writes these bytes and a check of an existing image compares them, so the two cannot disagree on the format."""
    pool, idx = bytearray(), bytearray()
    for name, _, isdir, a, b in ents:
        if len(name) > 0xFFFF or len(pool) > 0xFFFFFFFF:
            raise ValueError(f'RomFS entry name or pool exceeds format limits ({len(name)} / {len(pool)})')
        idx += ENT.pack(a, b, len(pool), len(name), 0 if isdir else 1, 0); pool += name
    idx += pool
    return HEAD.pack(MAGIC, end, len(idx), len(ents)), bytes(idx)


def write(ents, dst, copy):
    """ents (entries(): [name, source, is dir, a, b], breadth-first) → dst + '.part'; copy(source, out) writes one file's bytes to out and returns how many. Fills in each file's a and b"""
    part = dst + '.part'
    with open(part, 'wb') as out:
        out.write(b'\0' * HEAD.size)
        off = HEAD.size
        for e in ents:
            if e[2]: continue
            e[3], e[4] = off, copy(e[1], out); off += e[4]
        head, idx = layout(ents, off)
        out.write(idx)
        out.seek(0); out.write(head)
    return part


def verify_image(ents, dst, size_of, sha_of):
    """The identity of the image at dst when it is, byte for byte, what write() makes of ents now (layout()'s header and index, and each file's bytes matching sha_of(source),
    size_of(source) bytes long), and it stayed the same while being read; else None. Reads the image only, not the source (a NUP or an NX: their hashes describe each file).
    pack_nup.py and pack_nx.py check an image of an earlier packer with this before packing it again: 21.6 s for Ocarina of Time's 26.25 GB image"""
    ents = [e.copy() for e in ents]
    off = HEAD.size
    for e in ents:
        if not e[2]: e[3], e[4] = off, size_of(e[1]); off += e[4]
    head, idx = layout(ents, off)
    try:
        before = file_identity(dst)
        if before[1] != off + len(idx): return None   # [inode, size, mtime, ctime]
        with open(dst, 'rb') as f:
            if f.read(len(head)) != head: return None
            f.seek(off)
            if f.read(len(idx)) != idx: return None
            f.seek(len(head))
            for _, src, isdir, _, size in ents:   # the data in entry order, one pass forward
                if isdir: continue
                h, left = hashlib.sha256(), size
                while left:
                    chunk = f.read(min(left, 8 << 20))
                    if not chunk: return None
                    h.update(chunk); left -= len(chunk)
                if h.digest() != sha_of(src): return None
        return before if file_identity(dst) == before else None
    except OSError:
        return None


def stamp(dst, digest, image):   # the stamp reusable() checks: dst, with identity image, is the image of inputs with this digest
    Path(dst + '.inputs.json.part').write_text(json.dumps({'source': digest, 'image': image}))
    os.replace(dst + '.inputs.json.part', dst + '.inputs.json')


def publish(part, dst, digest):   # the written image in place, with its stamp
    os.replace(part, dst)
    stamp(dst, digest, file_identity(dst))


def copy_file(path, out):
    n = 0
    with open(path, 'rb') as f:
        while b := f.read(8 << 20): out.write(b); n += len(b)
    return n


def _zstd():
    try:
        from compression import zstd
        return zstd
    except ImportError:
        try:
            from backports import zstd   # type: ignore[import-not-found]
            return zstd
        except ImportError:
            return None


_TLS = threading.local()


def _zstd_compressor(z, level):
    comps = getattr(_TLS, 'zstd_comps', None)
    if comps is None:
        comps = {}
        _TLS.zstd_comps = comps
    key = (id(z), level)
    c = comps.get(key)
    if c is None:
        c = z.ZstdCompressor(level=level)
        comps[key] = c
    return c


def _compress_block(args):
    block, level = args
    z = _zstd()
    assert z is not None
    c = _zstd_compressor(z, level)
    packed = c.compress(block, mode=z.ZstdCompressor.FLUSH_FRAME)
    if len(packed) * 100 <= len(block) * 88:   # require >= 12% savings to compress
        return False, packed
    return True, block


def _compress_small_zstd_chunk(chunk):
    z = _zstd()
    assert z is not None
    out = []
    for path, st_size, level in chunk:
        with open(path, 'rb') as f:
            raw = f.read()
        packed = _zstd_compressor(z, level).compress(raw, mode=z.ZstdCompressor.FLUSH_FRAME)
        if len(packed) + 4 <= (st_size * 88) // 100:
            out.append((True, packed))
        else:
            out.append((False, raw))
    return out


_SMALL_CHUNK = 64


def write_zstd(ents, dst, level=3, block_size=ZBLK_SIZE):
    """Pack ents into a seekable DMROMFS2 image: small compressible files use IMG_ENT_ZSTD, larger compressible files use
    IMG_ENT_ZSTD_BLK (128 KiB blocks with O(1) seek table, raw bit 63 for incompressible blocks), and already-compressed files stay raw (flags=0)."""
    z = _zstd()
    if z is None: raise RuntimeError('DMROMFS2 zstd packing needs Python 3.14+ compression.zstd or backports.zstd')
    part = dst + '.part'
    workers = min(8, os.cpu_count() or 1)
    flags_list = [0] * len(ents)
    with open(part, 'wb') as out, concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        out.write(b'\0' * HEAD2.size)
        off = HEAD2.size
        small_pending = []

        def flush_small():
            nonlocal off
            if not small_pending:
                return
            chunks = [small_pending[i:i + _SMALL_CHUNK] for i in range(0, len(small_pending), _SMALL_CHUNK)]
            work = [[(p, sz, level) for _, p, sz in ch] for ch in chunks]
            res_chunks = [(_compress_small_zstd_chunk(work[0]),)] if len(work) == 1 else [(r,) for r in pool.map(_compress_small_zstd_chunk, work)]
            for ch, (res,) in zip(chunks, res_chunks):
                for (idx_i, _, st_size), (is_zstd, payload) in zip(ch, res):
                    ents[idx_i][3], ents[idx_i][4] = off, st_size
                    if is_zstd:
                        out.write(struct.pack('<I', len(payload))); out.write(payload)
                        off += 4 + len(payload); flags_list[idx_i] = IMG_ENT_ZSTD
                    else:
                        out.write(payload); off += st_size
            small_pending.clear()

        for idx_i, e in enumerate(ents):
            if e[2]: continue
            name_b, path = e[0], e[1]
            ext = os.path.splitext(name_b.decode('utf-8', 'replace'))[1].lower()
            st_size = os.path.getsize(path)
            if st_size == 0 or st_size < 256 or ext in ZSTD_SKIP_EXTS:
                flush_small()
                e[3], e[4] = off, st_size
                copy_file(path, out); off += st_size
                continue
            if st_size <= block_size:
                small_pending.append((idx_i, path, st_size))
                if len(small_pending) >= workers * _SMALL_CHUNK:
                    flush_small()
                continue
            flush_small()
            e[3], e[4] = off, st_size
            # Large file (> block_size): probe first block; if it fails to shrink by >= 12% and file is <= 4 MiB, store whole file raw; otherwise block-compress in parallel.
            with open(path, 'rb') as f:
                first_blk = f.read(block_size)
                first_raw, first_out = _compress_block((first_blk, level))
                if first_raw and st_size <= 4 << 20:
                    out.write(first_blk)
                    while b := f.read(8 << 20): out.write(b)
                    off += st_size
                    continue
                nblk = (st_size + block_size - 1) // block_size
                tbl_off = off + 8
                data_start = tbl_off + nblk * 8
                out.write(struct.pack('<II', block_size, nblk))
                out.write(b'\0' * (nblk * 8))
                ends, rel = [], 0
                def emit_block(is_raw, payload, _ends=ends):
                    nonlocal rel
                    out.write(payload); rel += len(payload)
                    _ends.append(rel | (IMG_ZBLK_RAW_BIT if is_raw else 0))
                emit_block(first_raw, first_out)
                batch = []
                while True:
                    blk = f.read(block_size)
                    if not blk: break
                    batch.append((blk, level))
                    if len(batch) >= workers * 2:
                        for ir, pl in pool.map(_compress_block, batch): emit_block(ir, pl)
                        batch.clear()
                if batch:
                    for ir, pl in pool.map(_compress_block, batch): emit_block(ir, pl)
                assert len(ends) == nblk
                if all(w & IMG_ZBLK_RAW_BIT for w in ends):   # every block stayed raw: rewrite as raw file so no table overhead stays
                    out.seek(off); copy_file(path, out); out.truncate(off + st_size)
                    off += st_size
                else:
                    end_pos = data_start + rel
                    out.seek(tbl_off); out.write(struct.pack(f'<{nblk}Q', *ends))
                    out.seek(end_pos); off = end_pos; flags_list[idx_i] = IMG_ENT_ZSTD_BLK
        flush_small()
        pool_b, idx_b = bytearray(), bytearray()
        for (name, _, isdir, a, b), fl in zip(ents, flags_list):
            if len(name) > 0xFFFF or len(pool_b) > 0xFFFFFFFF:
                raise ValueError(f'RomFS entry name or pool exceeds format limits ({len(name)} / {len(pool_b)})')
            idx_b += ENT.pack(a, b, len(pool_b), len(name), 0 if isdir else 1, 0 if isdir else fl); pool_b += name
        idx_b += pool_b
        out.write(idx_b)
        out.seek(0); out.write(HEAD2.pack(MAGIC2, off, len(idx_b), len(ents), 0, 0))
    return part


def _lz4_raw_encode(block: bytes) -> bytes:
    """Encode a single block as raw LZ4 (COMPRESSION_LZ4_RAW on macOS via libcompression, pure-Python literal fallback elsewhere)."""
    import ctypes
    try:
        lib = getattr(_lz4_raw_encode, '_lib', None)
        if lib is None:
            lib = ctypes.CDLL('/usr/lib/libcompression.dylib')
            lib.compression_encode_buffer.argtypes = [
                ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t,
                ctypes.c_void_p, ctypes.c_int,
            ]
            lib.compression_encode_buffer.restype = ctypes.c_size_t
            _lz4_raw_encode._lib = lib
        dst_cap = len(block) + (len(block) // 255) + 64
        buf = getattr(_TLS, 'lz4_buf', None)
        if buf is None or len(buf) < dst_cap:
            alloc_cap = max(dst_cap, ZBLK_SIZE + (ZBLK_SIZE // 255) + 64)
            buf = (ctypes.c_ubyte * alloc_cap)()
            _TLS.lz4_buf = buf
        out_n = lib.compression_encode_buffer(buf, len(buf), block, len(block), None, 0x101)   # COMPRESSION_LZ4_RAW
        if out_n > 0:
            return bytes(memoryview(buf)[:out_n])
    except OSError:
        pass
    # Portable raw-LZ4 literal-only fallback (incompressible, caller falls back to RAW bit if >= 95%)
    n = len(block)
    out = bytearray()
    if n < 15:
        out.append(n << 4)
    else:
        out.append(0xF0)
        rem = n - 15
        while rem >= 255:
            out.append(255); rem -= 255
        out.append(rem)
    out += block
    return bytes(out)


def _compress_lz4_block(block: bytes):
    packed = _lz4_raw_encode(block)
    if len(packed) * 100 <= len(block) * 95:   # require >= 5% savings for LZ4 seekable block
        return False, packed
    return True, block


def _compress_small_lz4_chunk(chunk):
    out = []
    for path in chunk:
        with open(path, 'rb') as f:
            raw = f.read()
        out.append(_compress_lz4_block(raw))
    return out


def write_lz4(ents, dst, block_size=ZBLK_SIZE):
    """Pack ents into a seekable DMROMFS2 image using IMG_ENT_LZ4_BLK (0x50) for fast-streaming compressible files >= 64 KiB."""
    part = dst + '.part'
    workers = min(8, os.cpu_count() or 1)
    flags_list = [0] * len(ents)
    with open(part, 'wb') as out, concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        out.write(b'\0' * HEAD2.size)
        off = HEAD2.size
        small_pending = []

        def flush_small():
            nonlocal off
            if not small_pending:
                return
            chunks = [small_pending[i:i + _SMALL_CHUNK] for i in range(0, len(small_pending), _SMALL_CHUNK)]
            work = [[p for _, p, _ in ch] for ch in chunks]
            res_chunks = [_compress_small_lz4_chunk(work[0])] if len(work) == 1 else list(pool.map(_compress_small_lz4_chunk, work))
            for ch, res in zip(chunks, res_chunks):
                for (idx_i, _, st_size), (is_raw, payload) in zip(ch, res):
                    ents[idx_i][3], ents[idx_i][4] = off, st_size
                    if is_raw:
                        out.write(payload); off += st_size
                    else:
                        out.write(struct.pack('<II', block_size, 1))
                        out.write(struct.pack('<Q', len(payload)))
                        out.write(payload)
                        off += 16 + len(payload)
                        flags_list[idx_i] = IMG_ENT_LZ4_BLK
            small_pending.clear()

        for idx_i, e in enumerate(ents):
            if e[2]: continue
            name_b, path = e[0], e[1]
            ext = os.path.splitext(name_b.decode('utf-8', 'replace'))[1].lower()
            st_size = os.path.getsize(path)
            if st_size < 65536 or ext in ZSTD_SKIP_EXTS:
                flush_small()
                e[3], e[4] = off, st_size
                copy_file(path, out); off += st_size
                continue
            if st_size <= block_size:
                small_pending.append((idx_i, path, st_size))
                if len(small_pending) >= workers * _SMALL_CHUNK:
                    flush_small()
                continue
            flush_small()
            e[3], e[4] = off, st_size
            with open(path, 'rb') as f:
                nblk = (st_size + block_size - 1) // block_size
                tbl_off = off + 8
                data_start = tbl_off + nblk * 8
                out.write(struct.pack('<II', block_size, nblk))
                out.write(b'\0' * (nblk * 8))
                ends, rel = [], 0
                def emit_block(is_raw, payload, _ends=ends):
                    nonlocal rel
                    out.write(payload); rel += len(payload)
                    _ends.append(rel | (IMG_ZBLK_RAW_BIT if is_raw else 0))
                batch = []
                while True:
                    blk = f.read(block_size)
                    if not blk: break
                    batch.append(blk)
                    if len(batch) >= workers * 2:
                        for ir, pl in pool.map(_compress_lz4_block, batch): emit_block(ir, pl)
                        batch.clear()
                if batch:
                    for ir, pl in pool.map(_compress_lz4_block, batch): emit_block(ir, pl)
                assert len(ends) == nblk
                if all(w & IMG_ZBLK_RAW_BIT for w in ends):
                    out.seek(off); copy_file(path, out); out.truncate(off + st_size)
                    off += st_size
                else:
                    end_pos = data_start + rel
                    out.seek(tbl_off); out.write(struct.pack(f'<{nblk}Q', *ends))
                    out.seek(end_pos); off = end_pos; flags_list[idx_i] = IMG_ENT_LZ4_BLK
        flush_small()
        pool_b, idx_b = bytearray(), bytearray()
        for (name, _, isdir, a, b), fl in zip(ents, flags_list):
            if len(name) > 0xFFFF or len(pool_b) > 0xFFFFFFFF:
                raise ValueError(f'RomFS entry name or pool exceeds format limits ({len(name)} / {len(pool_b)})')
            idx_b += ENT.pack(a, b, len(pool_b), len(name), 0 if isdir else 1, 0 if isdir else fl); pool_b += name
        idx_b += pool_b
        out.write(idx_b)
        out.seek(0); out.write(HEAD2.pack(MAGIC2, off, len(idx_b), len(ents), 0, 0))
    return part


def pack(src, dst, reuse=False, zstd=False, level=3, lz4=False):
    src, dst = os.fspath(src), os.fspath(dst)
    ents = entries(src)
    mode_tag = ':lz4' if lz4 else (f':zstd:{level}' if zstd else '')
    digest = source_digest(src, ents) + mode_tag
    if reuse and reusable(dst, digest): return len(ents)
    part = dst + '.part'
    try:
        if lz4: write_lz4(ents, dst)
        elif zstd: write_zstd(ents, dst, level=level)
        else: write(ents, dst, copy_file)
        # A changing source must not publish a mixed image or a reuse stamp for stale data.
        if (source_digest(src, entries(src)) + mode_tag) != digest:
            raise RuntimeError('RomFS changed while packing; run the packer again when its files are stable')
        publish(part, dst, digest)
    except BaseException:
        try: Path(part).unlink(missing_ok=True)
        except OSError: pass
        raise
    return len(ents)


def read_index(img):   # for tests and checks: {guest path: (is dir, offset, size)}
    fsize = os.path.getsize(img)
    with open(img, 'rb') as f:
        head = f.read(HEAD.size)
        if len(head) != HEAD.size: raise ValueError(f'invalid RomFS image header: {img}')
        magic, ioff, isz, n = HEAD.unpack(head)
        if magic == MAGIC: hdr_sz = HEAD.size; ver = 1
        elif magic == MAGIC2:
            extra = f.read(HEAD2.size - HEAD.size)
            if len(extra) != HEAD2.size - HEAD.size: raise ValueError(f'invalid RomFS image header: {img}')
            hdr_sz = HEAD2.size; ver = 2
        else:
            raise ValueError(f'invalid RomFS image header: {img}')
        if not 0 < n <= 0xffffffff or ioff < hdr_sz or ioff > fsize or isz != fsize - ioff or n > isz // ENT.size:
            raise ValueError(f'invalid RomFS image header: {img}')
        f.seek(ioff); raw = f.read(isz)
    if len(raw) != isz: raise ValueError(f'incomplete RomFS image: {img}')
    pool = raw[n * ENT.size:]
    e = [ENT.unpack_from(raw, k * ENT.size) for k in range(n)]
    next_child = 1
    for k, (a, b, no, nl, t, flags) in enumerate(e):
        if no + nl > len(pool) or t > 1 or (k == 0 and (t or nl)):
            raise ValueError(f'invalid RomFS image entry {k}: {img}')
        if not t:
            if flags: raise ValueError(f'invalid RomFS image entry {k}: {img}')
        elif ver == 1:
            if flags & ~(IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD): raise ValueError(f'invalid RomFS image entry {k}: {img}')
        else:
            comp = flags & IMG_ENT_COMP_MASK
            if (flags & ~(IMG_ENT_DAMAGED | IMG_ENT_COMP_MASK | IMG_ENT_PLAIN_HEAD)) or (comp not in IMG_COMP_VALID):
                raise ValueError(f'invalid RomFS image entry {k}: {img}')
        nm = pool[no:no + nl]
        if k and (not nl or nl > 0x300 or b'\0' in nm or b'/' in nm or b'\\' in nm or nm in (b'.', b'..')):
            raise ValueError(f'invalid RomFS image name: {img}')
        if t:
            comp = flags & IMG_ENT_COMP_MASK
            if not comp:
                if a < hdr_sz or a > ioff or b > ioff - a: raise ValueError(f'invalid RomFS image file range: {img}')
            elif a < hdr_sz or a > ioff:
                raise ValueError(f'invalid RomFS image file range: {img}')
        else:
            if a != next_child or a <= k or a > n or b > n - a: raise ValueError(f'invalid RomFS image tree: {img}')
            next_child += b
    if next_child != n: raise ValueError(f'unreachable RomFS image entries: {img}')
    out, todo, seen = {}, [(0, '')], set()
    while todo:
        k, path = todo.pop()
        if k in seen: raise ValueError(f'cyclic RomFS image entry {k}: {img}')
        seen.add(k)
        a, b, no, nl, t, _ = e[k]
        if t == 0:
            if path: out[path] = (True, 0, 0)
            for c in range(a, a + b):
                part = pool[e[c][2]:e[c][2] + e[c][3]].decode('utf-8', 'strict')
                todo.append((c, (path + '/' if path else '') + part))
        else: out[path] = (False, a, b)
    return out


# File names that promise a format, and the first bytes that format starts with. A file whose name promises one and whose bytes start with none of its heads is damaged:
# a NUP or a dump folder carries no NCA hashes, so this is the check its extraction has. A zstd stream starts with a frame (28 b5 2f fd) or a skippable frame (5? 2a 4d 18).
# Found on a NUP of Ocarina of Time whose three .zs textures began with 12,288 zero bytes: the game asked for one again on every pass of its background loader (PR #1530).
# The host reads the same heads at a file's first open (hle_fs.c img_head_check) and names a damaged one, for an image packed with --allow-damaged, which flags no such file.
FORMAT_HEADS = {'.zs': ((b'\x28\xb5\x2f\xfd', b'\xff\xff\xff\xff'), (b'\x50\x2a\x4d\x18', b'\xf0\xff\xff\xff'))}   # suffix: ((bytes, mask), ...)


def format_mismatches(img, progress=None):   # [(guest path, size, first 4 bytes)] of the image's files whose bytes do not start as their name promises (FORMAT_HEADS); empty files are left out. progress(done, total): every 4,096 files
    files = sorted((off, size, p) for p, (d, off, size) in read_index(img).items() if not d and size and os.path.splitext(p)[1].lower() in FORMAT_HEADS)
    bad = []
    if hasattr(os, 'pread'):
        fd = os.open(img, os.O_RDONLY)
        try:
            for k, (off, size, p) in enumerate(files):   # in image order: one pass forward over the disk without 8 KiB BufferedReader amplification
                if progress and not k % 4096: progress(k, len(files))
                head = os.pread(fd, min(size, 4), off)   # not into the next file's bytes
                if not any(len(head) == 4 and all(h & m == w & m for h, w, m in zip(head, want, mask)) for want, mask in FORMAT_HEADS[os.path.splitext(p)[1].lower()]):
                    bad.append((p, size, head))
        finally:
            os.close(fd)
    else:
        with open(img, 'rb', buffering=0) as f:
            for k, (off, size, p) in enumerate(files):   # in image order: one pass forward over the disk without 8 KiB BufferedReader amplification
                if progress and not k % 4096: progress(k, len(files))
                f.seek(off); head = f.read(min(size, 4))   # not into the next file's bytes
                if not any(len(head) == 4 and all(h & m == w & m for h, w, m in zip(head, want, mask)) for want, mask in FORMAT_HEADS[os.path.splitext(p)[1].lower()]):
                    bad.append((p, size, head))
    return bad


ID_MAGIC = 'DMROMFSID1'
_FNV_OFFSET, _FNV_PRIME, _MASK = 0xcbf29ce484222325, 0x100000001b3, (1 << 64) - 1


def _clean(text):   # one token of the identity line: no spaces, no newlines
    return ''.join(c if c.isalnum() or c in '._-+' else '_' for c in str(text)) or '-'


def identity(img, title='', version='', build=''):
    """The identity line of a complete image (dm/host/romfs_identity.h defines the format and the C reader): its size and an FNV-1a 64 hash of its header and index
    (the file data is not read, so a 14 GB image takes a moment). Raises ValueError for a cut off or invalid image."""
    size = os.path.getsize(img)
    with open(img, 'rb') as f:
        head = f.read(HEAD.size)
        if len(head) != HEAD.size: raise ValueError(f'not a RomFS image: {img}')
        magic, ioff, isz, _ = HEAD.unpack(head)
        if magic == MAGIC: hdr_sz = HEAD.size
        elif magic == MAGIC2:
            extra = f.read(HEAD2.size - HEAD.size)
            if len(extra) != HEAD2.size - HEAD.size: raise ValueError(f'not a RomFS image: {img}')
            head += extra; hdr_sz = HEAD2.size
        else: raise ValueError(f'incomplete or invalid RomFS image: {img}')
        if ioff < hdr_sz or ioff > size or isz != size - ioff: raise ValueError(f'incomplete or invalid RomFS image: {img}')
        h, rest = _FNV_OFFSET, b''
        f.seek(ioff)
        def mix(h, data):
            for w in struct.unpack(f'<{len(data) // 8}Q', data): h = ((h ^ w) * _FNV_PRIME) & _MASK
            return h
        h = mix(h, head)
        left = isz
        while left:
            chunk = f.read(min(left, 8 << 20))
            if not chunk: raise ValueError(f'incomplete RomFS image: {img}')
            left -= len(chunk)
            chunk = rest + chunk
            keep = len(chunk) % 8 if left else 0
            rest = chunk[len(chunk) - keep:]; chunk = chunk[:len(chunk) - keep]
            if not left and len(chunk) % 8: chunk += b'\0' * (8 - len(chunk) % 8)
            h = mix(h, chunk)
    return f'{ID_MAGIC} title={_clean(title)} version={_clean(version)} build={_clean(build)} size={size} index={h:016x}'


def parse_identity(text):   # {field: value} of an identity line; size is an int
    parts = text.split()
    if not parts or parts[0] != ID_MAGIC: raise ValueError('not an identity line')
    d = dict(p.split('=', 1) for p in parts[1:] if '=' in p)
    if 'size' not in d or 'index' not in d: raise ValueError('identity line without size or index')
    d['size'] = int(d['size']); return d


def same_identity(a, b):   # two lines name the same image when size and index agree (title, version and build only describe it)
    x, y = parse_identity(a), parse_identity(b)
    return (x['size'], x['index']) == (y['size'], y['index'])


def _stored_payload_len(f, a, b, flags, data_end):
    comp = flags & IMG_ENT_COMP_MASK
    if comp == 0:
        if a + b > data_end:
            raise ValueError('raw RomFS entry out of bounds')
        return b
    if comp in (IMG_ENT_ZSTD, IMG_ENT_ZSTD_DICT):
        if a + 4 > data_end:
            raise ValueError('zstd RomFS entry header out of bounds')
        f.seek(a)
        clen = struct.unpack('<I', f.read(4))[0]
        total = 4 + clen
        if a + total > data_end:
            raise ValueError('zstd RomFS entry payload out of bounds')
        return total
    if comp in (IMG_ENT_ZSTD_BLK, IMG_ENT_LZ4_BLK):
        if a + 8 > data_end:
            raise ValueError('block RomFS entry header out of bounds')
        f.seek(a)
        _, nblk = struct.unpack('<II', f.read(8))
        tbl_bytes = nblk * 8
        if a + 8 + tbl_bytes > data_end:
            raise ValueError('block RomFS entry table out of bounds')
        if nblk == 0:
            return 8
        f.seek(a + 8 + (nblk - 1) * 8)
        last_end = struct.unpack('<Q', f.read(8))[0] & ~IMG_ZBLK_RAW_BIT
        total = 8 + tbl_bytes + last_end
        if a + total > data_end:
            raise ValueError('block RomFS entry payload out of bounds')
        return total
    raise ValueError(f'unsupported RomFS entry compression flags 0x{flags:02x}')


def _copy_range(src_f, src_off, remaining, dst_f):
    src_f.seek(src_off)
    while remaining > 0:
        chunk = src_f.read(min(remaining, 1 << 20))
        if not chunk:
            raise ValueError('unexpected EOF reading RomFS image payload')
        dst_f.write(chunk)
        remaining -= len(chunk)


def _subset_image_py(src, drop_paths, dst):
    from collections import deque
    src, dst = str(src), str(dst)
    drop_set = {str(p).lstrip('/') for p in drop_paths if str(p).lstrip('/')}
    orig_file_len = os.path.getsize(src)
    with open(src, 'rb') as sf:
        h1 = sf.read(HEAD.size)
        if len(h1) != HEAD.size:
            raise ValueError(f'invalid RomFS image header: {src}')
        magic, ioff, isz, count = HEAD.unpack(h1)
        if magic == MAGIC:
            ver, hdr_sz, dict_off, dict_size = 1, HEAD.size, 0, 0
        elif magic == MAGIC2:
            h2 = sf.read(HEAD2.size - HEAD.size)
            if len(h2) != HEAD2.size - HEAD.size:
                raise ValueError(f'invalid DMROMFS2 header: {src}')
            ver, hdr_sz = 2, HEAD2.size
            dict_off, dict_size = struct.unpack('<QQ', h2)
        else:
            raise ValueError(f'invalid RomFS magic: {src}')
        if (count == 0 or count > 0xFFFF_FFFF or ioff < hdr_sz or ioff > orig_file_len
                or isz != orig_file_len - ioff or count > isz // ENT.size):
            raise ValueError(f'invalid RomFS index bounds: {src}')
        if dict_size == 0 and dict_off != 0:
            raise ValueError(f'invalid RomFS dictionary offset with zero size: {src}')
        if dict_size > 0 and (dict_size > 0x100000 or dict_off < hdr_sz or dict_off > ioff or dict_size > ioff - dict_off):
            raise ValueError(f'invalid RomFS dictionary bounds: {src}')
        sf.seek(ioff)
        idx_raw = sf.read(isz)
        pool = idx_raw[count * ENT.size:]
        orig_ents = []
        for k in range(count):
            a, b, no, nl, kind, fl = ENT.unpack_from(idx_raw, k * ENT.size)
            if no + nl > len(pool) or kind > 1:
                raise ValueError(f'invalid RomFS entry {k}: {src}')
            orig_ents.append([a, b, pool[no:no + nl], kind, fl])
        if orig_ents[0][3] != 0:
            raise ValueError(f'RomFS root entry is not a directory: {src}')

        new_ents = [[1, 0, orig_ents[0][2], 0, 0]]
        queue = deque([(0, 0, '')])
        kept_files = dropped_files = 0
        need_dict = False
        while queue:
            orig_idx, new_idx, prefix = queue.popleft()
            da, db = orig_ents[orig_idx][0], orig_ents[orig_idx][1]
            if da + db > count:
                raise ValueError(f'directory child range out of bounds at entry {orig_idx}: {src}')
            first_child = len(new_ents)
            child_count = 0
            for c in range(da, da + db):
                ca, cb, cname, ckind, cflags = orig_ents[c]
                part = cname.decode('utf-8', 'replace')
                full = f'{prefix}/{part}' if prefix else part
                if ckind == 1:
                    if full in drop_set:
                        dropped_files += 1
                        continue
                    kept_files += 1
                    if (cflags & IMG_ENT_COMP_MASK) == IMG_ENT_ZSTD_DICT:
                        need_dict = True
                    new_ents.append([ca, cb, cname, 1, cflags])
                    child_count += 1
                else:
                    cnew = len(new_ents)
                    new_ents.append([0, 0, cname, 0, 0])
                    child_count += 1
                    queue.append((c, cnew, full))
            new_ents[new_idx][0] = first_child
            new_ents[new_idx][1] = child_count

        if need_dict and dict_size == 0:
            raise ValueError(f'IMG_ENT_ZSTD_DICT entry present with empty dictionary: {src}')

        Path(dst).parent.mkdir(parents=True, exist_ok=True)
        part_dst = dst + '.part'
        try:
            with open(part_dst, 'wb') as df:
                df.write(b'\0' * hdr_sz)
                off = hdr_sz
                if ver == 2 and need_dict and dict_size > 0:
                    pad = (16 - (off % 16)) % 16
                    if pad:
                        df.write(b'\0' * pad); off += pad
                    new_dict_off = off
                    _copy_range(sf, dict_off, dict_size, df)
                    off += dict_size
                    new_dict_size = dict_size
                else:
                    new_dict_off = new_dict_size = 0

                copied = {}
                for ent in new_ents:
                    if ent[3] != 1:
                        continue
                    slen = _stored_payload_len(sf, ent[0], ent[1], ent[4], ioff)
                    key = (ent[0], slen, ent[4] & IMG_ENT_COMP_MASK)
                    if key in copied:
                        ent[0] = copied[key]
                        continue
                    if ver == 2:
                        pad = (16 - (off % 16)) % 16
                        if pad:
                            df.write(b'\0' * pad); off += pad
                    new_off = off
                    _copy_range(sf, ent[0], slen, df)
                    off += slen
                    copied[key] = new_off
                    ent[0] = new_off

                new_idx_off = off
                new_idx = bytearray()
                new_pool = bytearray()
                for a, b, nm, kind, fl in new_ents:
                    if len(nm) > 0xFFFF or len(new_pool) > 0xFFFF_FFFF:
                        raise ValueError('RomFS entry name or pool exceeds format limits')
                    new_idx += ENT.pack(a, b, len(new_pool), len(nm), kind, fl)
                    new_pool += nm
                new_idx += new_pool
                df.write(new_idx)
                new_file_len = new_idx_off + len(new_idx)
                df.seek(0)
                if ver == 2:
                    df.write(HEAD2.pack(MAGIC2, new_idx_off, len(new_idx), len(new_ents), new_dict_off, new_dict_size))
                else:
                    df.write(HEAD.pack(MAGIC, new_idx_off, len(new_idx), len(new_ents)))
            os.replace(part_dst, dst)
        except BaseException:
            try:
                os.unlink(part_dst)
            except OSError:
                pass
            raise
    return {
        'kept_files': kept_files,
        'dropped_files': dropped_files,
        'saved_bytes': max(0, orig_file_len - new_file_len),
    }


def subset_image(src, drop_paths, dst):
    """Create a zero-recompression DMROMFS1/DMROMFS2 subset image dropping drop_paths.

    Dispatches to native Rust `nx18-fast romfs-subset` when available, else falls back
    to the byte-identical pure-Python implementation.
    """
    import tempfile as _tempfile
    try:
        import nx18_fast
    except ImportError:
        nx18_fast = None
    if nx18_fast is not None and nx18_fast.available():
        drop_lines = '\n'.join(sorted({str(p).lstrip('/') for p in drop_paths if str(p).lstrip('/')})) + '\n'
        fd, list_path = _tempfile.mkstemp(prefix='nx18-drop-', suffix='.txt')
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as f:
                f.write(drop_lines)
            r = nx18_fast.run(['romfs-subset', str(src), list_path, str(dst)], capture=True, check=False)
            if r is not None:
                if r.returncode != 0:
                    err = (r.stderr or r.stdout or '').strip()
                    raise RuntimeError(f'nx18-fast romfs-subset failed (exit {r.returncode}): {err}')
                if r.stdout.strip():
                    return json.loads(r.stdout.strip().splitlines()[-1])
                raise RuntimeError('nx18-fast romfs-subset produced no summary output')
        finally:
            try:
                os.unlink(list_path)
            except OSError:
                pass
    return _subset_image_py(src, drop_paths, dst)


if __name__ == '__main__':
    import sys
    if sys.argv[1:2] == ['--identity']:   # romfs_image.py --identity IMAGE [TITLE [VERSION [BUILD]]]: the identity line of IMAGE
        try: print(identity(*sys.argv[2:6]))
        except (OSError, ValueError, TypeError) as e: sys.exit(f'[RED] {e}')
        sys.exit(0)
    ap = argparse.ArgumentParser(description='Pack a RomFS folder into an indexed image')
    ap.add_argument('--reuse', action='store_true', help='keep the image only while its source tree, packer and image are unchanged')
    ap.add_argument('--zstd', action='store_true', help='pack as seekable DMROMFS2 with Zstd compression on compressible files/blocks')
    ap.add_argument('--lz4', action='store_true', help='pack as seekable DMROMFS2 with fast-streaming LZ4 blocks (IMG_ENT_LZ4_BLK)')
    ap.add_argument('--level', type=int, default=3, help='Zstd compression level (with --zstd, default 3)')
    ap.add_argument('source'); ap.add_argument('image')
    args = ap.parse_args()
    n = pack(args.source, args.image, reuse=args.reuse, zstd=args.zstd, level=args.level, lz4=args.lz4)
    print(f'{args.image}: {n} entries, {os.path.getsize(args.image)} bytes')
