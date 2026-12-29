"""Minimal ctypes stub for embedded iOS CPython (where _ctypes is disabled)."""
import sys

c_int = int
c_int8 = int
c_int16 = int
c_int32 = int
c_int64 = int
c_uint = int
c_uint8 = int
c_uint16 = int
c_uint32 = int
c_uint64 = int
c_size_t = int
c_ssize_t = int
c_void_p = int
c_char_p = bytes
c_char = bytes
c_ubyte = int
c_float = float
c_double = float
c_bool = bool


class _DummyLib:
    def __init__(self, name=None):
        self._name = name

    def __getattr__(self, item):
        raise OSError(f'ctypes dynamic loading is unavailable on iOS ({self._name}.{item})')


def CDLL(name=None, *args, **kwargs):
    if '_nx18_native' in sys.modules:
        raise OSError(f'ctypes.CDLL({name!r}) is unavailable on iOS')
    raise OSError(f'ctypes.CDLL({name!r}) is unavailable')


def POINTER(tp):
    return tp


def byref(obj, offset=0):
    return obj


def create_string_buffer(init, size=None):
    n = size if size is not None else (init if isinstance(init, int) else len(init))
    return bytearray(n)


def sizeof(tp):
    return 8


def cast(obj, tp):
    return obj
