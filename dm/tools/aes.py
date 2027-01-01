"""Block-aligned AES decryption through macOS CommonCrypto, shared by archive readers."""
import ctypes
import sys

_cc = None
_cc_create_mode = None
_cc_update = None
_cc_release = None


def _ensure_cc():
    global _cc, _cc_create_mode, _cc_update, _cc_release
    if _cc is None:
        lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
        _cc = lib.CCCrypt
        _cc.restype = ctypes.c_int32
        _cc.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_size_t,
                       ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t,
                       ctypes.POINTER(ctypes.c_size_t)]
        _cc_create_mode = lib.CCCryptorCreateWithMode
        _cc_create_mode.restype = ctypes.c_int32
        _cc_create_mode.argtypes = [
            ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
            ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int32, ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_void_p),
        ]
        _cc_update = lib.CCCryptorUpdate
        _cc_update.restype = ctypes.c_int32
        _cc_update.argtypes = [
            ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t),
        ]
        _cc_release = lib.CCCryptorRelease
        _cc_release.restype = ctypes.c_int32
        _cc_release.argtypes = [ctypes.c_void_p]


def decrypt(key, data, iv=None):
    """AES ECB without an IV, CBC with a 16-byte IV; neither mode removes padding."""
    if len(key) not in (16, 24, 32) or len(data) % 16 or (iv is not None and len(iv) != 16):
        raise ValueError('invalid AES key, data or IV length')
    if '_nx18_native' in sys.modules:
        native = sys.modules['_nx18_native']
        if hasattr(native, 'aes_decrypt'):
            return native.aes_decrypt(bytes(key), bytes(data), bytes(iv) if iv is not None else None)
    _ensure_cc()
    assert _cc is not None
    out, moved = ctypes.create_string_buffer(len(data)), ctypes.c_size_t()
    if _cc(1, 0, 2 if iv is None else 0, key, len(key), iv, data, len(data), out, len(data), ctypes.byref(moved)):
        raise ValueError('CCCrypt failed')
    return out.raw[:moved.value]


def ctr_crypt_offset(key, iv_prefix, byte_offset, data):
    """AES-128-CTR (big-endian 128-bit counter) at arbitrary byte_offset via macOS CommonCrypto."""
    if len(key) != 16 or len(iv_prefix) != 8:
        raise ValueError('invalid AES-128-CTR key or iv_prefix length')
    if not data:
        return b''
    if '_nx18_native' in sys.modules:
        native = sys.modules['_nx18_native']
        if hasattr(native, 'aes_ctr_crypt_offset'):
            return native.aes_ctr_crypt_offset(bytes(key), bytes(iv_prefix), int(byte_offset), bytes(data))
    _ensure_cc()
    assert _cc is not None and _cc_create_mode is not None and _cc_update is not None and _cc_release is not None
    rem = byte_offset & 15
    blk = byte_offset >> 4
    parts = []
    pos = 0
    if rem:
        ctr_blk = iv_prefix + blk.to_bytes(8, 'big')
        ks = ctypes.create_string_buffer(16)
        moved = ctypes.c_size_t()
        if _cc(0, 0, 2, key, 16, None, ctr_blk, 16, ks, 16, ctypes.byref(moved)) or moved.value != 16:
            raise ValueError('CCCrypt AES-ECB failed')
        first = min(16 - rem, len(data))
        ks_raw = ks.raw
        parts.append(bytes(data[i] ^ ks_raw[rem + i] for i in range(first)))
        pos = first
        blk += 1
    if pos < len(data):
        rest = data[pos:]
        iv = iv_prefix + blk.to_bytes(8, 'big')
        cref = ctypes.c_void_p()
        # kCCEncrypt=0, kCCModeCTR=4, kCCAlgorithmAES=0, ccNoPadding=0, kCCModeOptionCTR_BE=2
        if _cc_create_mode(0, 4, 0, 0, iv, key, 16, None, 0, 0, 2, ctypes.byref(cref)) or not cref.value:
            raise ValueError('CCCryptorCreateWithMode(CTR) failed')
        try:
            out = ctypes.create_string_buffer(len(rest))
            moved = ctypes.c_size_t()
            if _cc_update(cref, rest, len(rest), out, len(rest), ctypes.byref(moved)) or moved.value != len(rest):
                raise ValueError('CCCryptorUpdate(CTR) failed')
            parts.append(out.raw[:moved.value])
        finally:
            _cc_release(cref)
    return b''.join(parts)
