"""lz4.frame shim backed by `_nx18_native` on iOS."""
import io
import os
import _nx18_native  # pyright: ignore[reportMissingImports]


class LZ4FrameError(RuntimeError):
    pass


class LZ4FrameDecompressor:
    def __init__(self, return_bytearray=False):
        self._return_bytearray = bool(return_bytearray)
        self._buf = b''
        self.eof = False
        self.needs_input = True
        self.unused_data = b''

    def decompress(self, data, max_length=-1):
        if self.eof:
            raise EOFError('End of stream already reached')
        raw = bytes(data)
        if not self._buf and raw:
            try:
                self._buf = _nx18_native.lz4_frame_decompress(raw)
            except Exception as exc:
                raise LZ4FrameError(str(exc)) from exc
            self.needs_input = False
        if max_length == 0:
            return bytearray() if self._return_bytearray else b''
        if max_length is None or max_length < 0 or max_length >= len(self._buf):
            out = self._buf
            self._buf = b''
            if not self.needs_input:
                self.eof = True
        else:
            out = self._buf[:max_length]
            self._buf = self._buf[max_length:]
        return bytearray(out) if self._return_bytearray else out


def decompress(source, return_bytearray=False):
    try:
        out = _nx18_native.lz4_frame_decompress(bytes(source))
    except Exception as exc:
        raise LZ4FrameError(str(exc)) from exc
    return bytearray(out) if return_bytearray else out


def open(filename, mode='rb', **kwargs):
    if 'r' not in mode:
        raise NotImplementedError('lz4.frame.open write mode is not supported on iOS')
    if isinstance(filename, (str, bytes, os.PathLike)):
        with __import__('builtins').open(filename, 'rb') as f:
            data = decompress(f.read())
    else:
        data = decompress(filename.read())
    if 't' in mode:
        return io.StringIO(data.decode(kwargs.get('encoding') or 'utf-8'))
    return io.BytesIO(data)
