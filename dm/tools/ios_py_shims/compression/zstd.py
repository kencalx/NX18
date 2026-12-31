"""compression.zstd shim backed by `_nx18_native` (linked ZSTD_* in libnx18_ios_host.a)."""
import io
import _nx18_native  # pyright: ignore[reportMissingImports]


class ZstdError(Exception):
    pass


class ZstdDict:
    def __init__(self, dict_content, *, is_raw=False):
        self.dict_content = bytes(dict_content)
        self.is_raw = bool(is_raw)


class ZstdDecompressor:
    def __init__(self, zstd_dict=None, options=None):
        self._dict = zstd_dict.dict_content if isinstance(zstd_dict, ZstdDict) else (bytes(zstd_dict) if zstd_dict else b'')
        self._stream = _nx18_native.zstd_stream_new(self._dict)
        self.eof = False
        self.needs_input = True
        self.unused_data = b''

    def decompress(self, data, max_length=-1):
        if self.eof:
            raise EOFError('End of stream already reached')
        if max_length == 0:
            return b''
        raw = bytes(data)
        limit = -1 if max_length is None else int(max_length)
        try:
            out, eof, needs_in = _nx18_native.zstd_stream_decompress(self._stream, raw, limit)
        except Exception as exc:
            raise ZstdError(str(exc)) from exc
        self.eof = bool(eof)
        self.needs_input = bool(needs_in)
        return out


def decompress(data, zstd_dict=None, options=None):
    raw = bytes(data)
    d = zstd_dict.dict_content if isinstance(zstd_dict, ZstdDict) else (bytes(zstd_dict) if zstd_dict else b'')
    try:
        return _nx18_native.zstd_decompress(raw, d, 0)
    except Exception as exc:
        raise ZstdError(str(exc)) from exc


def open(file, mode='rb', *, zstd_dict=None, encoding=None, errors=None, newline=None, **kwargs):
    if 'r' not in mode:
        raise NotImplementedError('zstd write mode is not supported on iOS')
    if hasattr(file, 'read'):
        raw = file.read()
    else:
        with __import__('builtins').open(file, 'rb') as f:
            raw = f.read()
    data = decompress(raw, zstd_dict=zstd_dict)
    if 't' in mode:
        return io.StringIO(data.decode(encoding or 'utf-8', errors=errors or 'strict'), newline=newline)
    return io.BytesIO(data)
