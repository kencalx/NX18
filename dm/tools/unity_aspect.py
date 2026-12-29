#!/usr/bin/env python3
"""Engine-wide Unity Camera::get_aspect matcher and CAMERA_ASPECT stub emitter.

Reuses unity_fps.py's IL2CPP internal-call locators (`icall_table`, `icall_offset_table`,
`icall_code`) to find `UnityEngine.Camera::get_aspect` / `get_aspect_Injected` across
Unity 2017–6000 builds without build-ID-pinned addresses.

Strictly matches a single unambiguous `fdiv s0, sN, sM` instruction (producing the float
aspect ratio in `s0`) inside the located internal call (following tail branches up to
2 hops), then emits the standard CAMERA_ASPECT stub reading state +0x64 and acknowledging
at state +0x68 with `stlr`.
"""
from __future__ import annotations

import struct

import unity_fps

GET_ASPECT_NAMES = (
    'UnityEngine.Camera::get_aspect',
    'UnityEngine.Camera::get_aspect_Injected',
)


def _is_fdiv_s0(w: int) -> bool:
    """True for `fdiv s0, sN, sM` (0x1E201800 mask 0xFFE0FC1F)."""
    return (w & 0xFFE0FC1F) == 0x1E201800


def _locate_aspect_icall(img: bytes, rel: dict, text_end: int, ro_off: int, data_off: int) -> int | None:
    """Return the native function offset for Camera::get_aspect, or None if absent/ambiguous."""
    found: set[int] = set()

    tbl = unity_fps.icall_table(img, rel, ro_off, data_off)
    for name in GET_ASPECT_NAMES:
        fn = tbl.get(name)
        if fn is not None and 0 <= fn < text_end:
            found.add(fn)

    if not found:
        otbl = unity_fps.icall_offset_table(img, rel, text_end, ro_off, data_off, GET_ASPECT_NAMES)
        for name in GET_ASPECT_NAMES:
            fn = otbl.get(name)
            if fn is not None and 0 <= fn < text_end:
                found.add(fn)

    if not found:
        ctbl = unity_fps.icall_code(img, rel, text_end, ro_off, data_off, GET_ASPECT_NAMES)
        for name in GET_ASPECT_NAMES:
            fn = ctbl.get(name)
            if fn is not None and 0 <= fn < text_end:
                found.add(fn)

    if len(found) != 1:
        return None
    return next(iter(found))


def _scan_fdiv_s0_site(img: bytes, start: int, text_end: int, max_insns: int = 48) -> int | None:
    """Follow unconditional tail branches (up to 2 hops) and find a single unambiguous `fdiv s0, sN, sM`.

    Deliberately does NOT descend into `bl` callees so shared helper functions are never patched.
    """
    lim = min(text_end, len(img))
    fn = unity_fps.follow(img, start, lim, hops=2)
    if fn is None:
        return None

    hits: list[int] = []
    hi = min(lim, fn + max_insns * 4)
    for off in range(fn, hi - 3, 4):
        w = struct.unpack_from('<I', img, off)[0]
        if _is_fdiv_s0(w):
            hits.append(off)
            continue
        if w == unity_fps.RET:
            break

    if len(hits) != 1:
        return None
    return hits[0]


def find(img: bytes, text_end: int, ro_off: int, data_off: int, rel: dict | None = None) -> tuple[tuple[int, ...], str]:
    """Return ((site_off,), reason) when Unity Camera::get_aspect has an unambiguous fdiv s0 site."""
    if not img or text_end <= 0 or ro_off <= 0 or data_off <= ro_off:
        return (), ''
    if not any(nm.encode() in img for nm in GET_ASPECT_NAMES):
        return (), ''
    if rel is None:
        rel = unity_fps.relocated(img)
    if not rel:
        return (), ''
    fn = _locate_aspect_icall(img, rel, text_end, ro_off, data_off)
    if fn is None:
        return (), ''
    site = _scan_fdiv_s0_site(img, fn, text_end)
    if site is None:
        return (), ''
    return (site,), f'Unity Camera::get_aspect camera aspect ({site:#x})'


def emit_stub(ctx, site_off: int, orig_word: int, addi_fn, adrp_fn, b_fn) -> int:
    """Emit a CAMERA_ASPECT stub at ctx.here() replacing `fdiv s0, sN, sM` with host ratio when set."""
    assert ctx.state % 0x1000 == 0, f'unity_aspect state page must be 4 KiB aligned: {ctx.state:#x}'
    entry = ctx.here()
    for w in (
        orig_word,                               # original: fdiv s0, sN, sM
        0xA9BF47F0,                              # stp  x16, x17, [sp, #-0x10]!
        adrp_fn(16, entry + 2 * 4, ctx.state),   # adrp x16, state
        0xB9406611,                              # ldr  w17, [x16, #0x64]
        0x34000051,                              # cbz  w17, +8 (keep native s0)
        0x1E270220,                              # fmov s0, w17
        addi_fn(16, 16, 0x68),                   # add  x16, x16, #0x68
        0x889FFE11,                              # stlr w17, [x16]
        0xA8C147F0,                              # ldp  x16, x17, [sp], #0x10
        b_fn(entry + 9 * 4, site_off + 4),       # b    site_off + 4
    ):
        ctx.emit(w)
    return entry
