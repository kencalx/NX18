#!/usr/bin/env python3
"""Unit tests for dm/tools/fast_json.py across active and stdlib fallback backends."""
from __future__ import annotations

import io
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import fast_json  # noqa: E402


class _FakeDecodeError(ValueError):
    pass


class FastJsonTests(unittest.TestCase):
    def _exercise_loads_contract(self) -> None:
        payload = {'k': 1, 's': 'héllo', 'arr': [True, None, 2.5]}
        text = json.dumps(payload)
        raw = text.encode('utf-8')

        self.assertEqual(fast_json.loads(text), payload)
        self.assertEqual(fast_json.loads(raw), payload)
        self.assertEqual(fast_json.loads(bytearray(raw)), payload)
        self.assertEqual(fast_json.loads(memoryview(raw)), payload)
        padded = b'XX' + raw + b'YY'
        self.assertEqual(fast_json.loads(memoryview(padded)[2:-2]), payload)

        # kwargs (e.g. object_hook) route through stdlib json for every input type including memoryview
        hook = lambda d: {f'h_{k}': v for k, v in d.items()}
        self.assertEqual(fast_json.loads('{"a": 1}', object_hook=hook), {'h_a': 1})
        self.assertEqual(fast_json.loads(memoryview(b'{"a": 1}'), object_hook=hook), {'h_a': 1})
        self.assertEqual(fast_json.load(io.StringIO('{"a": 2}'), object_hook=hook), {'h_a': 2})
        self.assertEqual(fast_json.load(io.BytesIO(b'{"a": 3}')), {'a': 3})

        # Invalid JSON and invalid UTF-8 raise JSONDecodeError
        for bad in ('{', b'{', bytearray(b'[1,'), memoryview(b'{"a":'), b'\xff\xfe', memoryview(b'\xff\xfe')):
            with self.subTest(bad=type(bad).__name__, val=bad):
                with self.assertRaises(fast_json.JSONDecodeError):
                    fast_json.loads(bad)

        # Non-JSON input types raise TypeError (never swallowed as JSONDecodeError)
        for bad_type in (None, 123, object()):
            with self.subTest(bad_type=type(bad_type).__name__):
                with self.assertRaises(TypeError):
                    fast_json.loads(bad_type)

    def test_active_backend(self) -> None:
        self._exercise_loads_contract()

    def test_stdlib_fallback(self) -> None:
        with (
            mock.patch.object(fast_json, '_MSGSPEC_DECODE', None),
            mock.patch.object(fast_json, '_MSGSPEC_ENCODE', None),
            mock.patch.object(fast_json, '_ORJSON', None),
            mock.patch.object(fast_json, 'BACKEND', 'json'),
        ):
            self._exercise_loads_contract()

    def test_msgspec_error_filtering(self) -> None:
        def fake_decode(data: object) -> object:
            if not isinstance(data, (str, bytes, bytearray, memoryview)):
                raise TypeError('expected str or bytes-like')
            raw = bytes(data) if isinstance(data, (bytearray, memoryview)) else data
            try:
                return json.loads(raw)
            except (json.JSONDecodeError, UnicodeDecodeError) as exc:
                raise _FakeDecodeError(str(exc)) from exc

        with (
            mock.patch.object(fast_json, '_MSGSPEC_DECODE', fake_decode),
            mock.patch.object(fast_json, '_MSGSPEC_DECODE_ERROR', _FakeDecodeError),
            mock.patch.object(fast_json, '_ORJSON', None),
            mock.patch.object(fast_json, 'BACKEND', 'msgspec'),
        ):
            self._exercise_loads_contract()

    def test_orjson_error_filtering(self) -> None:
        class _FakeOrjson:
            JSONDecodeError = _FakeDecodeError

            @staticmethod
            def loads(data: object) -> object:
                if not isinstance(data, (str, bytes, bytearray, memoryview)):
                    raise TypeError('Input must be bytes, bytearray, memoryview, or str')
                raw = bytes(data) if isinstance(data, (bytearray, memoryview)) else data
                try:
                    return json.loads(raw)
                except (json.JSONDecodeError, UnicodeDecodeError) as exc:
                    raise _FakeDecodeError(str(exc)) from exc

        with (
            mock.patch.object(fast_json, '_MSGSPEC_DECODE', None),
            mock.patch.object(fast_json, '_ORJSON', _FakeOrjson),
            mock.patch.object(fast_json, '_ORJSON_DECODE_ERROR', _FakeDecodeError),
            mock.patch.object(fast_json, 'BACKEND', 'orjson'),
        ):
            self._exercise_loads_contract()

    def test_dumps_roundtrip_and_compact_opt_in(self) -> None:
        obj = {'a': 1, 'b': 'café'}
        self.assertEqual(fast_json.dumps(obj), json.dumps(obj))
        self.assertEqual(fast_json.dumps_bytes(obj), json.dumps(obj).encode('utf-8'))
        compact = fast_json.dumps(obj, separators=(',', ':'), ensure_ascii=False)
        self.assertEqual(fast_json.loads(compact), obj)
        self.assertEqual(fast_json.loads(fast_json.dumps_bytes(obj, separators=(',', ':'), ensure_ascii=False)), obj)


if __name__ == '__main__':
    unittest.main()
