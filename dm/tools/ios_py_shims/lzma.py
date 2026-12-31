"""lzma shim supporting FORMAT_RAW + FILTER_LZMA1 via `_nx18_native` on iOS."""
import _nx18_native  # pyright: ignore[reportMissingImports]

FORMAT_AUTO = 0
FORMAT_XZ = 1
FORMAT_ALONE = 2
FORMAT_RAW = 3
FILTER_LZMA1 = 0x4000000000000001
FILTER_LZMA2 = 0x21


class LZMAError(Exception):
    pass


def _parse_lzma1_filter(filters):
    if not filters:
        raise LZMAError('missing LZMA1 filter specification')
    flt = filters[0]
    if flt.get('id') != FILTER_LZMA1:
        raise LZMAError(f'unsupported LZMA filter id {flt.get("id")!r} on iOS')
    lc = int(flt.get('lc', 3))
    lp = int(flt.get('lp', 0))
    pb = int(flt.get('pb', 2))
    dict_size = int(flt.get('dict_size', 1 << 23))
    return lc, lp, pb, dict_size


class LZMADecompressor:
    def __init__(self, format=FORMAT_AUTO, memlimit=None, filters=None):
        self._format = format
        self._filters = filters
        self.eof = False
        self.needs_input = True
        self.unused_data = b''

    def decompress(self, data, max_length=-1):
        if self.eof:
            raise EOFError('End of stream already reached')
        if self._format != FORMAT_RAW:
            raise LZMAError(f'unsupported LZMA format {self._format} on iOS (only FORMAT_RAW LZMA1)')
        lc, lp, pb, dict_size = _parse_lzma1_filter(self._filters)
        max_out = 0 if (max_length is None or max_length < 0) else int(max_length)
        if max_length == 0:
            return b''
        try:
            out = _nx18_native.lzma_raw_decompress(bytes(data), max_out, lc, lp, pb, dict_size)
        except Exception as exc:
            raise LZMAError(str(exc)) from exc
        self.eof = True
        return out


def decompress(data, format=FORMAT_AUTO, memlimit=None, filters=None):
    return LZMADecompressor(format=format, memlimit=memlimit, filters=filters).decompress(data)
