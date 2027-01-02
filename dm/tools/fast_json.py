#!/usr/bin/env python3
"""Drop-in fast JSON helper preferring msgspec -> orjson -> stdlib json.

Provides `loads`, `load`, `dumps`, `dumps_bytes`, `dump`, `JSONDecodeError`, `JSONEncoder`,
`JSONDecoder`, and `BACKEND`.
Non-compact formatting options (including default stdlib `dumps()` spacing / ASCII escaping,
`indent`, or custom `default`) fall back cleanly to stdlib `json` so callers stay 100%
compatible and produce identical SHA-256 keys across environments with or without optional
native JSON wheels installed.
"""
from __future__ import annotations

import json as _stdlib_json

JSONDecodeError = _stdlib_json.JSONDecodeError
JSONEncoder = _stdlib_json.JSONEncoder
JSONDecoder = _stdlib_json.JSONDecoder

_MSGSPEC_DECODE = None
_MSGSPEC_ENCODE = None
_MSGSPEC_DECODE_ERROR: type[Exception] = _stdlib_json.JSONDecodeError
_ORJSON = None
_ORJSON_DECODE_ERROR: type[Exception] = _stdlib_json.JSONDecodeError
BACKEND = 'json'

try:
    import msgspec as _msgspec  # pyright: ignore[reportMissingImports]
    import msgspec.json as _ms_json  # pyright: ignore[reportMissingImports]

    _MSGSPEC_DECODE = _ms_json.decode
    _MSGSPEC_ENCODE = _ms_json.encode
    _MSGSPEC_DECODE_ERROR = _msgspec.DecodeError
    BACKEND = 'msgspec'
except Exception:
    try:
        import orjson as _oj  # pyright: ignore[reportMissingImports]

        _ORJSON = _oj
        _ORJSON_DECODE_ERROR = _oj.JSONDecodeError
        BACKEND = 'orjson'
    except Exception:
        pass


def loads(data, **kwargs):
    """Parse JSON from `bytes`, `bytearray`, `memoryview`, or `str`."""
    if not kwargs:
        if _MSGSPEC_DECODE is not None:
            try:
                return _MSGSPEC_DECODE(data)
            except _MSGSPEC_DECODE_ERROR as exc:
                raise _stdlib_json.JSONDecodeError(str(exc), '', 0) from exc
        if _ORJSON is not None:
            try:
                return _ORJSON.loads(data)
            except _ORJSON_DECODE_ERROR as exc:
                raise _stdlib_json.JSONDecodeError(str(exc), '', 0) from exc
    if isinstance(data, memoryview):
        data = bytes(data)
    try:
        return _stdlib_json.loads(data, **kwargs)
    except UnicodeDecodeError as exc:
        raise _stdlib_json.JSONDecodeError(str(exc), '', 0) from exc


def load(fp, **kwargs):
    """Parse JSON from a binary or text file-like object."""
    return loads(fp.read(), **kwargs)


def _is_compact_fast_path(kwargs) -> bool:
    """Use native compact UTF-8 encoders only when callers explicitly opt into compact UTF-8 output.

    Stdlib `json.dumps()` defaults to `separators=(', ', ': ')` and `ensure_ascii=True`,
    whereas `msgspec`/`orjson` emit compact UTF-8 (`separators=(',', ':')`, `ensure_ascii=False`).
    Requiring explicit opt-in guarantees byte-identical default `dumps()` across all backends.
    """
    if not kwargs:
        return False
    if kwargs.get('separators') != (',', ':') or kwargs.get('ensure_ascii', True) is not False:
        return False
    for k in kwargs:
        if k not in ('separators', 'ensure_ascii'):
            return False
    return True


def dumps_bytes(obj, **kwargs) -> bytes:
    """Serialize `obj` to UTF-8 JSON bytes."""
    if _is_compact_fast_path(kwargs):
        if _MSGSPEC_ENCODE is not None:
            return _MSGSPEC_ENCODE(obj)
        if _ORJSON is not None:
            return _ORJSON.dumps(obj)
    return _stdlib_json.dumps(obj, **kwargs).encode('utf-8')


def dumps(obj, **kwargs) -> str:
    """Serialize `obj` to a JSON `str`."""
    if _is_compact_fast_path(kwargs):
        if _MSGSPEC_ENCODE is not None:
            return _MSGSPEC_ENCODE(obj).decode('utf-8')
        if _ORJSON is not None:
            return _ORJSON.dumps(obj).decode('utf-8')
    return _stdlib_json.dumps(obj, **kwargs)


def dump(obj, fp, **kwargs) -> None:
    """Serialize `obj` into a text file-like object."""
    fp.write(dumps(obj, **kwargs))
