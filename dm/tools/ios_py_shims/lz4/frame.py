"""lz4.frame shim backed by `_nx18_native` on iOS."""
import io
import _nx18_native  # pyright: ignore[reportMissingImports]


class LZ4FrameError(Exception):
    pass


def decompress(source, return_bytearray=False):
    try:
        out = _nx18_native.lz4_frame_decompress(bytes(source))
    except Exception as exc:
        raise LZ4FrameError(str(exc)) from exc
    return bytearray(out) if return_bytearray else out


def open(filename, mode='rb', **kwargs):
    if 'r' not in mode:
        raise NotImplementedError('lz4.frame.open write mode is not supported on iOS')
    with __import__('builtins').open(filename, 'rb') if isinstance(filename, (str, bytes)) else filename as f:
        data = decompress(f.read())
    if 't' in mode:
        return io.StringIO(data.decode(kwargs.get('encoding') or 'utf-8'))
    return io.BytesIO(data)
