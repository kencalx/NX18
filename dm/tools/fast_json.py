#!/usr/bin/env python3
"""Drop-in fast JSON helper preferring msgspec -> orjson -> stdlib json.

Provides `loads`, `load`, `dumps`, `dumps_bytes`, `dump`, `JSONDecodeError`, and `BACKEND`.
Non-compact formatting options (such as `indent` or custom `default`) fall back cleanly to
stdlib `json` so callers stay 100% compatible across environments with or without optional
native JSON wheels installed.
"""
from __future__ import annotations

import json as _stdlib_json

JSONDecodeError = _stdlib_json.JSONDecodeError

_MSGSPEC_DECODE = None
_MSGSPEC_ENCODE = None
_ORJSON = None
BACKEND = 'json'

try:
    import msgspec.json as _ms_json

    _MSGSPEC_DECODE = _ms_json.decode
    _MSGSPEC_ENCODE = _ms_json.encode
    BACKEND = 'msgspec'
except Exception:
    try:
        import orjson as _oj

        _ORJSON = _oj
        BACKEND = 'orjson'
    except Exception:
        pass


def loads(data):
    """Parse JSON from `bytes`, `bytearray`, `memoryview`, or `str`."""
    if _MSGSPEC_DECODE is not None:
        try:
            return _MSGSPEC_DECODE(data)
        except Exception as exc:
            raise _stdlib_json.JSONDecodeError(str(exc), '', 0) from exc
    if _ORJSON is not None:
        try:
            return _ORJSON.loads(data)
        except Exception as exc:
            raise _stdlib_json.JSONDecodeError(str(exc), '', 0) from exc
    return _stdlib_json.loads(data)


def load(fp):
    """Parse JSON from a binary or text file-like object."""
    return loads(fp.read())


def _is_compact_fast_path(kwargs) -> bool:
    if not kwargs:
        return True
    for k, v in kwargs.items():
        if k == 'ensure_ascii':
            if v:
                return False
        elif k == 'separators':
            if v not in ((',', ':'), None):
                return False
        else:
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
