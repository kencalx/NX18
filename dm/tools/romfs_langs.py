#!/usr/bin/env python3
"""General sibling-bucket language asset classifier and resolver for NX 18 RomFS and voice-pack DLCs."""
from __future__ import annotations

from collections import defaultdict
from collections.abc import Collection, Iterable, Mapping, Sequence
from pathlib import Path
import re

import nacp
import romfs_image

CLASSIFIER_VERSION = '1'
MIN_TRIM_BYTES = 4096

# Same-language regional twins matching scripts/build_ipa_from_nsp.py LANG_NEAR
LANG_NEAR = {
    'en-US': 'en-GB', 'en-GB': 'en-US',
    'fr': 'fr-CA', 'fr-CA': 'fr',
    'es': 'es-419', 'es-419': 'es',
    'pt': 'pt-BR', 'pt-BR': 'pt',
}

# Canonical NACP codes & human names lookup
_CODE_BY_KEY: dict[str, str] = {}
for _code, _name in nacp.LANGUAGES:
    _CODE_BY_KEY[_code.lower()] = _code
    _CODE_BY_KEY[_code.lower().replace('-', '_')] = _code
    _CODE_BY_KEY[_name.lower()] = _code

_GENERIC_NAME_TO_CODES: dict[str, tuple[str, ...]] = {
    'en': ('en-US', 'en-GB'),
    'eng': ('en-US', 'en-GB'),
    'english': ('en-US', 'en-GB'),
    'ja': ('ja',),
    'jp': ('ja',),
    'jpn': ('ja',),
    'japanese': ('ja',),
    'fr': ('fr', 'fr-CA'),
    'fra': ('fr', 'fr-CA'),
    'fre': ('fr', 'fr-CA'),
    'french': ('fr', 'fr-CA'),
    'de': ('de',),
    'deu': ('de',),
    'ger': ('de',),
    'german': ('de',),
    'es': ('es', 'es-419'),
    'esp': ('es', 'es-419'),
    'spa': ('es', 'es-419'),
    'spanish': ('es', 'es-419'),
    'it': ('it',),
    'ita': ('it',),
    'italian': ('it',),
    'nl': ('nl',),
    'nld': ('nl',),
    'dut': ('nl',),
    'dutch': ('nl',),
    'pt': ('pt', 'pt-BR'),
    'por': ('pt', 'pt-BR'),
    'portuguese': ('pt', 'pt-BR'),
    'ru': ('ru',),
    'rus': ('ru',),
    'russian': ('ru',),
    'ko': ('ko',),
    'kor': ('ko',),
    'korean': ('ko',),
    'zh': ('zh-Hans', 'zh-Hant'),
    'zho': ('zh-Hans', 'zh-Hant'),
    'chi': ('zh-Hans', 'zh-Hant'),
    'chinese': ('zh-Hans', 'zh-Hant'),
    'chs': ('zh-Hans',),
    'cht': ('zh-Hant',),
    'pl': ('pl',),
    'pol': ('pl',),
    'polish': ('pl',),
    'th': ('th',),
    'tha': ('th',),
    'thai': ('th',),
}

# Specific locale tokens (lowercase) -> preferred NACP code(s) in priority order
_TOKEN_TO_CODES: dict[str, tuple[str, ...]] = {
    # Nintendo region+lang codes (USen, JPja, EUfr, ...)
    'usen': ('en-US',), 'euen': ('en-GB', 'en-US'), 'jpja': ('ja',),
    'eufr': ('fr',), 'usfr': ('fr-CA', 'fr'), 'cafr': ('fr-CA', 'fr'),
    'eude': ('de',), 'eues': ('es',), 'uses': ('es-419', 'es'),
    'euit': ('it',), 'eunl': ('nl',), 'euru': ('ru',),
    'krko': ('ko',), 'cnzh': ('zh-Hans',), 'twzh': ('zh-Hant',),
    'eupt': ('pt',), 'brpt': ('pt-BR', 'pt'), 'uspt': ('pt-BR', 'pt'),
    'eupl': ('pl',), 'thth': ('th',),
    # BCP-47 / POSIX / region-qualified names
    'en-us': ('en-US',), 'en_us': ('en-US',), 'enu': ('en-US',),
    'en-gb': ('en-GB',), 'en_gb': ('en-GB',), 'eng-uk': ('en-GB',), 'en_uk': ('en-GB',),
    'ja-jp': ('ja',), 'ja_jp': ('ja',), 'jp_jp': ('ja',),
    'fr-fr': ('fr',), 'fr_fr': ('fr',),
    'fr-ca': ('fr-CA',), 'fr_ca': ('fr-CA',),
    'de-de': ('de',), 'de_de': ('de',),
    'es-es': ('es',), 'es_es': ('es',),
    'es-419': ('es-419',), 'es_419': ('es-419',), 'es-mx': ('es-419', 'es'), 'es_mx': ('es-419', 'es'),
    'it-it': ('it',), 'it_it': ('it',),
    'nl-nl': ('nl',), 'nl_nl': ('nl',),
    'pt-pt': ('pt',), 'pt_pt': ('pt',),
    'pt-br': ('pt-BR',), 'pt_br': ('pt-BR',),
    'ru-ru': ('ru',), 'ru_ru': ('ru',),
    'ko-kr': ('ko',), 'ko_kr': ('ko',),
    'zh-hans': ('zh-Hans',), 'zh_hans': ('zh-Hans',), 'zh-cn': ('zh-Hans',), 'zh_cn': ('zh-Hans',),
    'zh-hant': ('zh-Hant',), 'zh_hant': ('zh-Hant',), 'zh-tw': ('zh-Hant',), 'zh_tw': ('zh-Hant',),
    'pl-pl': ('pl',), 'pl_pl': ('pl',),
    'th-th': ('th',), 'th_th': ('th',),
    # Wwise / FMOD / Unreal full names
    'english(us)': ('en-US',), 'english(uk)': ('en-GB', 'en-US'), 'english(gb)': ('en-GB', 'en-US'),
    'american english': ('en-US',), 'british english': ('en-GB',),
    'french(france)': ('fr',), 'french(canada)': ('fr-CA', 'fr'), 'canadian french': ('fr-CA', 'fr'),
    'spanish(spain)': ('es',), 'spanish(mexico)': ('es-419', 'es'),
    'spanish(latin_america)': ('es-419', 'es'), 'spanish(latin america)': ('es-419', 'es'),
    'latin american spanish': ('es-419', 'es'),
    'portuguese(portugal)': ('pt',), 'portuguese(brazil)': ('pt-BR', 'pt'), 'brazilian portuguese': ('pt-BR', 'pt'),
    'chinese(simplified)': ('zh-Hans',), 'simplified chinese': ('zh-Hans',),
    'chinese(traditional)': ('zh-Hant',), 'traditional chinese': ('zh-Hant',),
    'chinese(prc)': ('zh-Hans',), 'chinese(taiwan)': ('zh-Hant',),
    **_GENERIC_NAME_TO_CODES,
}

# Extensions eligible for trimming
AUDIO_EXTS = frozenset({
    '.pck', '.bnk', '.wem', '.bank', '.fsb', '.acb', '.awb',
    '.opus', '.lopus', '.ogg', '.wav', '.bwav', '.bfstm', '.bfwav',
    '.bars', '.ktsl2stbin', '.ktsl2asbin', '.at9', '.adx', '.hca',
    '.sab', '.mab',
})
VIDEO_EXTS = frozenset({'.webm', '.usm', '.bk2', '.mp4', '.m4v', '.h264'})
VOICE_SUBTREE_EXTS = frozenset({'.sarc', '.zs'})
ARCHIVE_EXTS = frozenset({'.ba2', '.forge', '.cpk'})

PROTECTED_EXTS = frozenset({
    '.nro', '.nrr', '.nso',
    '.bnsh', '.sharc', '.sharcfb', '.glslc', '.g1s',
    '.rsizetable', '.locres', '.bfarc', '.ttf', '.otf', '.ttc',
    '.json', '.xml', '.ini', '.cfg', '.tsv', '.txt', '.csv', '.byml', '.bgyml', '.lua',
})
PROTECTED_DIRS = frozenset({'mals', 'font', 'fonts', 'system', 'shader', 'shaders', 'bootup'})
VOICE_DIRS = frozenset({'voice', 'voices', 'audio', 'sound', 'sounds', 'vo', 'speech', 'dialog', 'dialogue'})

# Suffixes like .eng_fsb, .jpn_fsb, .fra_fsb, .deu_fsb (UE3 / FMOD per-language banks)
_LANG_FSB_RE = re.compile(r'^(?P<head>.+\.)(?P<loc>[a-z]{2,3})(?P<tail>_(?:fsb|bank|pck|bnk))$', re.I)

# Match bounded locale tokens inside a single path component (either the whole component or delimited by _, -, ., space)
# Sort keys longest-first so 'english(us)' or 'en_us' matches before 'en'
_SORTED_TOKENS = sorted(_TOKEN_TO_CODES.keys(), key=len, reverse=True)
_TOKEN_ALT = '|'.join(re.escape(t) for t in _SORTED_TOKENS)
_BOUNDED_TOKEN_RE = re.compile(
    rf'(?<![A-Za-z0-9])(?P<tok>{_TOKEN_ALT})(?![A-Za-z0-9])',
    re.I,
)
# Also match underscores as delimiters (since _ is a word char, (?<![A-Za-z0-9]) handles _ cleanly!)


def lang_trim_mode(g) -> str:
    """Validate and return a profile's lang_trim setting ('auto' default or 'off')."""
    v = g.get('lang_trim', 'auto') if g is not None else 'auto'
    if v not in ('auto', 'off'):
        gid = getattr(g, 'id', '<profile>')
        raise ValueError(f'game profile {gid}: lang_trim must be auto or off, not {v!r} (dm/games/README.md)')
    return v


def parse_language_token(token: str) -> tuple[str, ...] | None:
    """Resolve one user-supplied language token (code or name) to candidate NACP code(s) in priority order."""
    s = token.strip().lower()
    if not s:
        return None
    if s in _CODE_BY_KEY:
        c = _CODE_BY_KEY[s]
        near = LANG_NEAR.get(c)
        return (c, near) if near else (c,)
    if s in _TOKEN_TO_CODES:
        return _TOKEN_TO_CODES[s]
    s_dash = s.replace('_', '-')
    if s_dash in _CODE_BY_KEY:
        c = _CODE_BY_KEY[s_dash]
        near = LANG_NEAR.get(c)
        return (c, near) if near else (c,)
    return None


def resolve_languages(requested: str | Sequence[str] | None, available: Sequence[str]) -> list[str] | None:
    """Resolve requested language(s) against a game's supported NACP languages.

    Returns None when all game languages should be kept (empty/None/'all' request,
    unknown available list, full coverage of available, or disjoint import fallback).
    Raises ValueError on an unknown requested language token.
    """
    if requested is None:
        return None
    if isinstance(requested, str):
        if ',' in requested or ';' in requested:
            raw_items = [p.strip() for p in re.split(r'[,;]+', requested) if p.strip()]
        elif parse_language_token(requested) is not None:
            raw_items = [requested.strip()]
        else:
            raw_items = [p.strip() for p in requested.split() if p.strip()]
    else:
        raw_items = [str(p).strip() for p in requested if str(p).strip()]
    if not raw_items:
        return None
    if any(p.lower() == 'all' for p in raw_items):
        return None

    parsed: list[tuple[str, ...]] = []
    for item in raw_items:
        cands = parse_language_token(item)
        if not cands:
            raise ValueError(f'unknown game language {item!r}')
        parsed.append(cands)

    avail_list = list(dict.fromkeys(available))
    if not avail_list:
        return None
    avail_set = set(avail_list)

    resolved: list[str] = []
    for cands in parsed:
        # Exact/first candidate in available wins; else regional twin in available
        picked = next((c for c in cands if c in avail_set), None)
        if picked is None:
            for c in cands:
                twin = LANG_NEAR.get(c)
                if twin and twin in avail_set:
                    picked = twin
                    break
        if picked is not None and picked not in resolved:
            resolved.append(picked)

    if not resolved or set(resolved) >= avail_set:
        return None
    return resolved


def _normalize_path(path: str) -> str:
    return path.replace('\\', '/').lstrip('/')


def _codes_for_token(token: str, supported_set: set[str], supported_order: list[str]) -> frozenset[str]:
    """Map a matched path locale token to the subset of supported_langs it represents."""
    key = token.lower()
    raw = _TOKEN_TO_CODES.get(key)
    if not raw:
        return frozenset()
    # Generic multi-region tokens (English, French, Spanish, Portuguese, Chinese) cover all matching supported twins
    if key in _GENERIC_NAME_TO_CODES:
        hits = frozenset(c for c in raw if c in supported_set)
        return hits
    # Specific tokens (USen, EUfr, en_US, ...) match exact first, else LANG_NEAR twin if exact absent
    exact = raw[0]
    if exact in supported_set:
        return frozenset({exact})
    for alt in raw[1:]:
        if alt in supported_set:
            return frozenset({alt})
    twin = LANG_NEAR.get(exact)
    if twin and twin in supported_set:
        return frozenset({twin})
    return frozenset()


def _is_protected(norm_path: str, protected_set: set[str], shader_prefixes: tuple[str, ...]) -> bool:
    if norm_path in protected_set:
        return True
    low = norm_path.lower()
    if any(low.startswith(pref) for pref in shader_prefixes):
        return True
    parts = low.split('/')
    if any(p in PROTECTED_DIRS for p in parts[:-1]):
        return True
    fname = parts[-1]
    if 'shader' in fname or 'rsizetable' in fname:
        return True
    if any(fname.endswith(ext) for ext in PROTECTED_EXTS):
        return True
    return False


def _is_eligible_media(norm_path: str, size: int) -> bool:
    if size < MIN_TRIM_BYTES:
        return False
    low = norm_path.lower()
    parts = low.split('/')
    fname = parts[-1]
    if _LANG_FSB_RE.match(fname):
        return True
    ext = Path(fname).suffix.lower()
    if ext in AUDIO_EXTS or ext in VIDEO_EXTS:
        return True
    if ext in VOICE_SUBTREE_EXTS or fname.endswith('.pack.zs'):
        # Only allow .sarc/.zs/.pack.zs strictly under a voice/audio subtree
        if any(p in VOICE_DIRS for p in parts[:-1]):
            return True
        return False
    if ext in ARCHIVE_EXTS:
        # Creation Engine Voices_<loc>.ba2, Ubisoft sibling .forge, CRI voice_<loc>.cpk
        if ext == '.ba2':
            return 'voice' in fname
        if ext == '.cpk':
            return any(k in fname for k in ('voice', 'vo_', '_vo', 'audio', 'sound'))
        if ext == '.forge':
            return True
    return False


def _candidate_templates(norm_path: str, supported_set: set[str], supported_order: list[str]) -> list[tuple[str, frozenset[str]]]:
    """Extract candidate (structural_template, owner_codes) pairs from bounded locale tokens in path."""
    out: list[tuple[str, frozenset[str]]] = []
    parts = norm_path.split('/')

    # Special case: UE3/FMOD .<loc>_fsb suffix
    m_fsb = _LANG_FSB_RE.match(parts[-1])
    if m_fsb:
        owners = _codes_for_token(m_fsb.group('loc'), supported_set, supported_order)
        if owners:
            tmpl_name = f"{m_fsb.group('head')}{{LANG}}{m_fsb.group('tail')}"
            out.append(('/'.join(parts[:-1] + [tmpl_name]), owners))
            return out

    # Scan directory components first (strongest structural signal), then filename stem
    for idx, comp in enumerate(parts):
        is_file = idx == len(parts) - 1
        if is_file:
            stem = Path(comp).stem
            suffix = comp[len(stem):]
            target = stem
        else:
            target = comp
            suffix = ''

        for m in _BOUNDED_TOKEN_RE.finditer(target):
            tok = m.group('tok')
            # Avoid matching 2-letter tokens at start of filename without a voice/movie/archive separator
            # (e.g. 'de_facto' would still need a sibling 'fr_facto' to pass the >=2 sibling test,
            # but we also skip pure numeric or un-delimited substrings via the regex boundaries).
            owners = _codes_for_token(tok, supported_set, supported_order)
            if not owners:
                continue
            replaced = target[:m.start()] + '{LANG}' + target[m.end():] + suffix
            if is_file:
                tmpl = '/'.join(parts[:-1] + [replaced])
            else:
                # Group at the directory-slot level so Voice/Resource/{LANG}/... collapses even when
                # per-language filenames differ slightly, while still requiring >=2 sibling dirs.
                tmpl = '/'.join(parts[:idx] + ['{LANG}']) + '/*'
            out.append((tmpl, owners))
    return out


def classify_entries(
    entries: Iterable[tuple[str, int]],
    supported_langs: Sequence[str],
    *,
    protected_paths: Collection[str] = (),
    shader_prefixes: Sequence[str] = (),
    lang_trim: str = 'auto',
) -> dict[str, frozenset[str]]:
    """Classify separable per-language voice/audio/localized-video RomFS entries.

    Returns {guest_path: frozenset(supported_lang_codes)} only for entries whose
    structural template spans >= 2 distinct language sets in supported_langs.
    """
    if lang_trim not in ('auto', 'off'):
        raise ValueError(f'lang_trim must be auto or off, not {lang_trim!r}')
    if lang_trim == 'off':
        return {}
    supported_order = list(dict.fromkeys(supported_langs))
    if len(supported_order) <= 1:
        return {}
    supported_set = set(supported_order)
    protected_set = {_normalize_path(p) for p in protected_paths if p}
    shader_prefs = tuple(norm for p in shader_prefixes if (norm := _normalize_path(p).lower()))

    # template -> list of (norm_path, owners)
    groups: dict[str, list[tuple[str, frozenset[str]]]] = defaultdict(list)
    group_owner_sets: dict[str, set[frozenset[str]]] = defaultdict(set)

    for raw_path, size in entries:
        norm = _normalize_path(raw_path)
        if not norm or _is_protected(norm, protected_set, shader_prefs):
            continue
        if not _is_eligible_media(norm, size):
            continue
        cands = _candidate_templates(norm, supported_set, supported_order)
        if not cands:
            continue
        # Prefer the first (outermost directory or explicit suffix) candidate per path
        tmpl, owners = cands[0]
        groups[tmpl].append((norm, owners))
        group_owner_sets[tmpl].add(owners)

    classified: dict[str, frozenset[str]] = {}
    for tmpl, items in groups.items():
        if len(group_owner_sets[tmpl]) < 2:
            continue
        for norm, owners in items:
            classified[norm] = owners
    return classified


def drop_paths_for(classified: Mapping[str, frozenset[str]], kept_langs: Collection[str]) -> set[str]:
    """Return guest paths from classified whose language owners have zero overlap with kept_langs."""
    kept = set(kept_langs)
    return {p for p, owners in classified.items() if owners.isdisjoint(kept)}


def language_bytes_summary(
    entries: Iterable[tuple[str, int]],
    classified: Mapping[str, frozenset[str]],
    supported_langs: Sequence[str],
) -> dict[str, int]:
    """Compute estimated separable byte totals per language code without double-counting shared regional twins."""
    if not classified:
        return {}
    order = {code: idx for idx, code in enumerate(supported_langs)}
    totals: dict[str, int] = defaultdict(int)
    for raw_path, size in entries:
        norm = _normalize_path(raw_path)
        owners = classified.get(norm)
        if not owners:
            continue
        primary = min(owners, key=lambda c: order.get(c, 999))
        totals[primary] += int(size)
    return {c: totals[c] for c in supported_langs if totals.get(c, 0) > 0}


def language_shared_bytes(
    entries: Iterable[tuple[str, int]],
    classified: Mapping[str, frozenset[str]],
) -> dict[str, int]:
    """Return {sorted '|'-joined owner codes: total bytes} for multi-owner regional-twin buckets."""
    if not classified:
        return {}
    totals: dict[str, int] = defaultdict(int)
    for raw_path, size in entries:
        norm = _normalize_path(raw_path)
        owners = classified.get(norm)
        if not owners or len(owners) <= 1:
            continue
        key = '|'.join(sorted(owners))
        totals[key] += int(size)
    return {k: v for k, v in sorted(totals.items()) if v > 0}


def _has_explicit_voice_path(norm_path: str) -> bool:
    low = norm_path.lower()
    parts = low.split('/')
    if any(p in VOICE_DIRS for p in parts[:-1]):
        return True
    fname = parts[-1]
    return any(tok in fname for tok in ('voice', 'vo_', '_vo', 'dub', 'speech', 'dialog'))


def classify_dlc_images(
    aoc_imgs: Sequence[Path],
    supported_langs: Sequence[str],
    *,
    lang_trim: str = 'auto',
) -> dict[Path, frozenset[str]]:
    """Identify pure voice/localized-media DLC .img files in aoc_imgs.

    A DLC image is classified only when >= 1 file is >= 4 KiB, 100% of its >= 4 KiB
    files are eligible localized media for the same language owner set, and either
    >= 2 DLC images form sibling voice packs or internal paths explicitly prove a
    standalone voice/dub container for one language.
    """
    if lang_trim not in ('auto', 'off'):
        raise ValueError(f'lang_trim must be auto or off, not {lang_trim!r}')
    if lang_trim == 'off' or len(set(supported_langs)) <= 1:
        return {}
    supported_order = list(dict.fromkeys(supported_langs))
    supported_set = set(supported_order)

    # First pass: inspect every DLC .img and ensure 100% of its non-tiny files are eligible media for one owner set
    candidates: list[tuple[Path, tuple[str, ...], frozenset[str], bool]] = []
    for img in aoc_imgs:
        p = Path(img)
        if not p.is_file():
            continue
        try:
            idx = romfs_image.read_index(str(p))
        except (OSError, ValueError):
            continue
        non_tiny = [(k, size) for k, (isdir, _, size) in idx.items() if not isdir and size >= MIN_TRIM_BYTES]
        if not non_tiny:
            continue
        dlc_owners: set[frozenset[str]] = set()
        dlc_tmpls: set[str] = set()
        pure = True
        all_explicit_voice = True
        for rel, size in non_tiny:
            norm = _normalize_path(rel)
            if _is_protected(norm, set(), ()) or not _is_eligible_media(norm, size):
                pure = False
                break
            cands = _candidate_templates(norm, supported_set, supported_order)
            if not cands:
                pure = False
                break
            tmpl, owners = cands[0]
            dlc_tmpls.add(tmpl)
            dlc_owners.add(owners)
            if not _has_explicit_voice_path(norm):
                all_explicit_voice = False
        if pure and len(dlc_owners) == 1:
            owner = next(iter(dlc_owners))
            sig = tuple(sorted(dlc_tmpls))
            candidates.append((p, sig, owner, all_explicit_voice))

    by_sig: dict[tuple[str, ...], list[tuple[Path, frozenset[str], bool]]] = defaultdict(list)
    sig_owners: dict[tuple[str, ...], set[frozenset[str]]] = defaultdict(set)
    for p, sig, owner, all_explicit_voice in candidates:
        by_sig[sig].append((p, owner, all_explicit_voice))
        sig_owners[sig].add(owner)

    out: dict[Path, frozenset[str]] = {}
    for sig, items in by_sig.items():
        if len(sig_owners[sig]) >= 2:
            for p, owner, _ in items:
                out[p] = owner
        else:
            for p, owner, all_explicit_voice in items:
                if all_explicit_voice:
                    out[p] = owner
    return out
