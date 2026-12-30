#!/usr/bin/env python3
"""The official NX 18 logo: bold rounded cyan N, cyan X backslash with detached cyan lower-left arm and detached coral upper-right wedge,
and a full-height left-pointing coral chevron-tag badge tucked into the X's right V-pocket with a bold geometric 18 cutout.
Colours from the Switch 2 Joy-Con: charcoal body, cyan left rail, coral right rail. Every letter is drawn, no fonts.
python3 docs/images/nx18/make_logo.py writes the SVGs beside it, Beam's too (beam-icon*.svg, beam-title-*.svg), and updates the NX 18 mark layers
inside Beam's C3-B Liquid Glass app icon (beam/Resources/AppIcon.icon/Assets/{nx,x-under,pill-18}.svg) without touching the C3-B cosmic ring,
halo, lens, BEAM wordmark, X3 layers, or icon.json. nx18-icon-square-1024.png (the app icon the NSP script gives an app whose game has no icon)
is nx18-icon-square.svg rendered at 1024 px and flattened as an opaque 24-bit RGB PNG (no alpha / tRNS)."""
import math, os

OUT = os.path.dirname(os.path.abspath(__file__))
CHAR, CYAN, CORAL, WHITE = "#2A2A2D", "#00C8F5", "#FF6B5A", "#FFFFFF"
ICON_DIR = os.path.join(OUT, '..', '..', '..', 'beam', 'Resources', 'AppIcon.icon')

def f(v):
    s = f"{v:.2f}".rstrip("0").rstrip(".")
    return "0" if s == "-0" else s

def rpoly(pts):
    """Closed SVG path for a polygon whose vertices are (x, y, radius) with exact circular fillets."""
    n = len(pts)
    segs = []
    start = None
    for i in range(n):
        px, py, _ = pts[(i - 1) % n]
        x, y, r = pts[i]
        nx, ny, _ = pts[(i + 1) % n]
        ux, uy = px - x, py - y
        vx, vy = nx - x, ny - y
        lu, lv = math.hypot(ux, uy), math.hypot(vx, vy)
        if r <= 0 or lu < 1e-6 or lv < 1e-6:
            if start is None:
                start = (x, y)
                segs.append(f"M{f(x)} {f(y)}")
            else:
                segs.append(f"L{f(x)} {f(y)}")
            continue
        ux, uy = ux / lu, uy / lu
        vx, vy = vx / lv, vy / lv
        dot = max(-1.0, min(1.0, ux * vx + uy * vy))
        alpha = math.acos(dot)
        half = alpha / 2.0
        t = math.tan(half)
        if t < 1e-6:
            if start is None:
                start = (x, y)
                segs.append(f"M{f(x)} {f(y)}")
            else:
                segs.append(f"L{f(x)} {f(y)}")
            continue
        d = min(r / t, 0.45 * lu, 0.45 * lv)
        r_eff = d * t
        ax, ay = x + ux * d, y + uy * d
        bx, by = x + vx * d, y + vy * d
        # In Y-down SVG coords, cross((-u), v) > 0 => clockwise turn => sweep=1
        cross = (-ux) * vy - (-uy) * vx
        sweep = 1 if cross > 0 else 0
        if start is None:
            start = (ax, ay)
            segs.append(f"M{f(ax)} {f(ay)}")
        else:
            segs.append(f"L{f(ax)} {f(ay)}")
        segs.append(f"A{f(r_eff)} {f(r_eff)} 0 0 {sweep} {f(bx)} {f(by)}")
    segs.append("Z")
    return " ".join(segs)

# Exact normalized geometry in 0..104 cap-height units (box: x=0..377, y=-3..107, width=377, height=110)
N_PTS = [
    (0, 104, 4.5), (0, 0, 4.5), (22, 0, 4.0), (87, 75, 1.4), (87, 0, 4.5),
    (108, 0, 4.5), (108, 104, 4.5), (86, 104, 4.0), (21, 29, 1.4), (21, 104, 4.5),
]
# X backslash (continuous top-left to bottom-right, width 23)
X_BACK_PTS = [
    (124, 0, 4.2), (147, 0, 4.2), (221, 104, 4.2), (198, 104, 4.2),
]
# X lower-left cyan arm (detached parallel to backslash with 11.8 horizontal gap)
X_LOW_PTS = [
    (123, 104, 4.2), (146, 104, 4.2), (166.4, 76.1, 3.8), (155.0, 60.2, 3.8),
]
# X upper-right coral wedge (exact reflection across (172.5, 52.0))
X_CORAL_PTS = [
    (199, 0, 4.2), (222, 0, 4.2), (190.0, 43.8, 3.8), (178.6, 27.9, 3.8),
]
# Left-pointing coral chevron-tag badge tucked into X's right V-pocket
PILL_PTS = [
    (250, -3, 16.0), (377, -3, 24.0), (377, 107, 24.0), (250, 107, 16.0), (210, 52, 13.0),
]
# Bold geometric "1" inside the badge (Y = 17..87)
ONE_PTS = [
    (275.5, 17.0, 2.2), (289.0, 17.0, 2.2), (289.0, 87.0, 2.2), (275.5, 87.0, 2.2),
    (275.5, 31.0, 1.4), (263.5, 39.2, 2.0), (260.5, 28.0, 2.0),
]

def ellipse_ccw(cx, cy, rx, ry):
    """Counter-clockwise elliptical hole path so both non-zero and even-odd fill rules cut it out cleanly."""
    return (f"M{f(cx + rx)} {f(cy)} "
            f"A{f(rx)} {f(ry)} 0 1 0 {f(cx - rx)} {f(cy)} "
            f"A{f(rx)} {f(ry)} 0 1 0 {f(cx + rx)} {f(cy)} Z")

def eight_path():
    outer = (
        "M327.5 17 "
        "C342.5 17 351 24.2 351 34.5 "
        "C351 43 346.5 47.8 343.5 50.8 "
        "C350 54.2 354 59.8 354 68.5 "
        "C354 79.8 343.8 87 327.5 87 "
        "C311.2 87 301 79.8 301 68.5 "
        "C301 59.8 305 54.2 311.5 50.8 "
        "C308.5 47.8 304 43 304 34.5 "
        "C304 24.2 312.5 17 327.5 17 Z"
    )
    hole_top = ellipse_ccw(327.5, 35.0, 10.6, 8.0)
    hole_bot = ellipse_ccw(327.5, 68.0, 12.8, 10.2)
    return f"{outer} {hole_top} {hole_bot}"

CYAN_D = f"{rpoly(N_PTS)} {rpoly(X_BACK_PTS)} {rpoly(X_LOW_PTS)}"
CORAL_D = rpoly(X_CORAL_PTS)
PILL_D = rpoly(PILL_PTS)
DIGITS_D = f"{rpoly(ONE_PTS)} {eight_path()}"
BOX = (0.0, -3.0, 377.0, 110.0)

KN = 0

def mark(cN, cXo, cXu, pill, digits, filled):
    """The whole official NX 18 mark in cap-height 104 units; returns (svg_body, bbox)."""
    global KN
    # Support legacy callers passing cXo/cXu; cyan X stroke + lower arm share cXo, coral wedge uses cXu.
    cyan_body = f'<path d="{rpoly(N_PTS)}" fill="{cN}"/><path d="{rpoly(X_BACK_PTS)} {rpoly(X_LOW_PTS)}" fill="{cXo}"/>'
    coral_body = f'<path d="{CORAL_D}" fill="{cXu}"/>'
    if filled == 'knock':
        KN += 1
        mid = f"knock{KN}"
        p = (f'<mask id="{mid}" maskUnits="userSpaceOnUse" x="200" y="-12" width="188" height="128">'
             f'<path d="{PILL_D}" fill="#fff"/>'
             f'<path d="{DIGITS_D}" fill="#000" fill-rule="evenodd"/></mask>'
             f'<path d="{PILL_D}" fill="{pill}" mask="url(#{mid})"/>')
        return cyan_body + coral_body + p, BOX
    if filled:
        p = f'<path d="{PILL_D}" fill="{pill}"/>'
    else:
        p = f'<path d="{PILL_D}" fill="none" stroke="{pill}" stroke-width="5"/>'
    d = f'<path d="{DIGITS_D}" fill="{digits}" fill-rule="evenodd"/>'
    return cyan_body + coral_body + p + d, BOX

def place(body, bbox, cw, ch, scale):
    x0, y0, w, h = bbox
    return f'<g transform="translate({f((cw - w * scale) / 2 - x0 * scale)} {f((ch - h * scale) / 2 - y0 * scale)}) scale({f(scale)})">{body}</g>'

V = {  # name: (background, N, X cyan, X coral wedge, pill, digits, mode)
    'dark':              (CHAR,  CYAN,  CYAN,  CORAL, CORAL, CHAR,  True),
    'light':             (WHITE, CHAR,  CHAR,  CORAL, CORAL, WHITE, True),
    'mono-black':        (None,  CHAR,  CHAR,  CHAR,  CHAR,  None,  'knock'),
    'mono-white':        (None,  WHITE, WHITE, WHITE, WHITE, None,  'knock'),
    'color-transparent': (None,  CYAN,  CYAN,  CORAL, CORAL, CHAR,  True),
}

def lockup(v):
    bg, *c = V[v]
    body, bb = mark(*c)
    r = f'<rect width="433" height="200" rx="36" fill="{bg}"/>' if bg else ''
    return r + place(body, bb, 433, 200, 0.96)

def icon():
    body, bb = mark(CYAN, CYAN, CORAL, CORAL, CHAR, True)
    return f'<rect width="1024" height="1024" rx="230" fill="{CHAR}"/>' + place(body, bb, 1024, 1024, 2.2)

def icon_square():   # full-bleed square for App Store / Xcode asset catalogues (iOS rounds the corners itself)
    body, bb = mark(CYAN, CYAN, CORAL, CORAL, CHAR, True)
    return f'<rect width="1024" height="1024" fill="{CHAR}"/>' + place(body, bb, 1024, 1024, 2.2)

# Beam icon SVGs (for docs/images/nx18/beam-icon*.svg): official NX 18 mark above BEAM wordmark
BEAM_WORD_D = (
    '<path fill-rule="evenodd" d="M0 0 H48 C65 0 76 9 76 24 C76 35 70 42 60 45 C72 48 80 57 80 70 C80 86 67 96 49 96 H0 Z '
    'M19 16 V39 H44 C52 39 57 34 57 27.5 C57 21 52 16 44 16 Z '
    'M19 55 V80 H46 C55 80 61 75 61 67.5 C61 60 55 55 46 55 Z"/>'
    '<path d="M104 0 H174 V17 H123 V39 H167 V56 H123 V79 H175 V96 H104 Z"/>'
    '<path fill-rule="evenodd" d="M230 0 H250 L286 96 H265 L257 74 H223 L215 96 H194 Z M240 24 L228 57 H252 Z"/>'
    '<path d="M306 0 H327 L357 52 L387 0 H408 V96 H389 V33 L361 81 H353 L325 33 V96 H306 Z"/>'
)

def beam_icon(rounded):
    body, bb = mark(CYAN, CYAN, CORAL, CORAL, CHAR, True)
    beam_row = f'<g transform="translate(26.5 148) scale(0.794)" fill="{WHITE}">{BEAM_WORD_D}</g>'
    bg = f'<rect width="1024" height="1024"{" rx=\"230\"" if rounded else ""} fill="{CHAR}"/>'
    return bg + place(body + beam_row, (0, -3, 377, 227.5), 1024, 1024, 2.05)

# Beam welcome title X3 lockup: [Official NX 18 Mark] BEAM [X3] (height 190, preserving X3 wordmark gradients & shapes)
W, T, B, GAP = 18, 9, 95, 6
_dx, _dy = 64, -86
_L = math.hypot(_dx, _dy)
_ux, _uy = _dx / _L, _dy / _L
_t = (W + GAP) / abs((64 * 86 * 2) / (_L * _L))
_p1, _p2 = (41 - _ux * _t, 52 - _uy * _t), (41 + _ux * _t, 52 + _uy * _t)

def beam_title(v):
    if v == 'dark':
        defs = (
            '<defs>'
            '<linearGradient id="nxCyan" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#3FE6FF"/><stop offset="100%" stop-color="#00B0EA"/></linearGradient>'
            '<linearGradient id="nxCoral" x1="0" y1="1" x2="1" y2="0"><stop offset="0%" stop-color="#FF5D4D"/><stop offset="100%" stop-color="#FF7A66"/></linearGradient>'
            '<linearGradient id="beamWhite" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#FFFFFF"/><stop offset="68%" stop-color="#EDF1FA"/><stop offset="100%" stop-color="#DCE4F5"/></linearGradient>'
            '<linearGradient id="x3Gold" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#FFF0D8"/><stop offset="48%" stop-color="#E8AD7E"/><stop offset="100%" stop-color="#C97E55"/></linearGradient>'
            '</defs>'
        )
        c_cyan, c_coral, c_pill, c_beam, c_x3 = 'url(#nxCyan)', 'url(#nxCoral)', 'url(#nxCoral)', 'url(#beamWhite)', 'url(#x3Gold)'
        beam_stroke = ' stroke="#FF8B73" stroke-opacity="0.38" stroke-width="1.6" stroke-linejoin="round"'
        x3_stroke = ' stroke="#FFF2DD" stroke-width="1.6" stroke-linejoin="round"'
        mid = 'bt18Dark'
    else:
        defs = (
            '<defs>'
            '<linearGradient id="nxCyanL" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#00A5D8"/><stop offset="100%" stop-color="#007DA8"/></linearGradient>'
            '<linearGradient id="nxCoralL" x1="0" y1="1" x2="1" y2="0"><stop offset="0%" stop-color="#E84638"/><stop offset="100%" stop-color="#C9352B"/></linearGradient>'
            '<linearGradient id="beamInk" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#2C303A"/><stop offset="100%" stop-color="#14161C"/></linearGradient>'
            '<linearGradient id="x3Bronze" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#D98850"/><stop offset="55%" stop-color="#C4713E"/><stop offset="100%" stop-color="#A85729"/></linearGradient>'
            '</defs>'
        )
        c_cyan, c_coral, c_pill, c_beam, c_x3 = 'url(#nxCyanL)', 'url(#nxCoralL)', 'url(#nxCoralL)', 'url(#beamInk)', 'url(#x3Bronze)'
        beam_stroke = ''
        x3_stroke = ' stroke-linejoin="round"'
        mid = 'bt18Light'

    nx_mark = (
        f'<g transform="translate(22 44) scale(1.0769)">'
        f'<path d="{CYAN_D}" fill="{c_cyan}"/>'
        f'<path d="{CORAL_D}" fill="{c_coral}"/>'
        f'<mask id="{mid}" maskUnits="userSpaceOnUse" x="200" y="-12" width="188" height="128">'
        f'<path d="{PILL_D}" fill="#fff"/>'
        f'<path d="{DIGITS_D}" fill="#000" fill-rule="evenodd"/></mask>'
        f'<path d="{PILL_D}" fill="{c_pill}" mask="url(#{mid})"/>'
        f'</g>'
    )
    beam_word = f'<g transform="translate(464 44) scale(1.1667)" fill="{c_beam}"{beam_stroke}>{BEAM_WORD_D}</g>'
    x3_mark = (
        f'<g transform="translate(998 44) scale(1.0769)" fill="none" stroke-width="18.6" stroke-linecap="round" stroke-linejoin="round">'
        f'<path d="M9 {B} L{f(_p1[0])} {f(_p1[1])} M{f(_p2[0])} {f(_p2[1])} L73 {T}" stroke="{c_coral}"/>'
        f'<path d="M9 {T} L73 {B}" stroke="{c_cyan}"/></g>'
        f'<g transform="translate(979.13 31.42) scale(1.2584)">'
        f'<path d="M108 10 H188 V24 L152 46 C176 47 190 59 190 73 C190 91 172 99 148 99 C127 99 112 91 104 79 L118 71 C124 80 135 84 148 84 C163 84 173 79 173 71 C173 61 161 56 138 56 H128 V44 L161 24 H108 Z" fill="{c_x3}"{x3_stroke}/></g>'
    )
    return defs + nx_mark + beam_word + x3_mark, 1248, 190

# Beam C3-B AppIcon.icon: ONLY regenerate the three NX 18 mark layers (nx.svg, x-under.svg, pill-18.svg),
# centered cleanly above beam-word.svg (y=459.36) inside the cosmic lens. Preserve every C3-B layer & icon.json!
def beam_icon_mark_layers():
    s = 1.06
    tx = 512.0 - (377.0 / 2.0) * s
    ty = 344.0 - 52.0 * s
    wrap = f'translate({f(tx)} {f(ty)}) scale({f(s)})'
    c3b_coral = "#FF6152"
    pill_svg = (
        f'<g transform="{wrap}">'
        f'<mask id="c3b_digits" maskUnits="userSpaceOnUse" x="200" y="-12" width="188" height="128">'
        f'<path d="{PILL_D}" fill="#fff"/>'
        f'<path d="{DIGITS_D}" fill="#000" fill-rule="evenodd"/></mask>'
        f'<path d="{PILL_D}" fill="{c3b_coral}" mask="url(#c3b_digits)"/>'
        f'</g>'
    )
    return {
        'nx.svg': svg(1024, 1024, f'<g transform="{wrap}"><path d="{CYAN_D}" fill="{CYAN}"/></g>', 'NX mark'),
        'x-under.svg': svg(1024, 1024, f'<g transform="{wrap}"><path d="{CORAL_D}" fill="{c3b_coral}"/></g>', 'X coral wedge'),
        'pill-18.svg': svg(1024, 1024, pill_svg, '18 chevron badge'),
    }

def svg(w, h, body, title):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}"><title>{title}</title>{body}</svg>\n'

def write(n, s):
    with open(n, 'w', encoding='utf-8') as fh:
        fh.write(s)

if __name__ == '__main__':
    for v in V:
        write(os.path.join(OUT, f'nx18-lockup-{v}.svg'), svg(433, 200, lockup(v), f'NX18 ({v})'))
    write(os.path.join(OUT, 'nx18-icon.svg'), svg(1024, 1024, icon(), 'NX18 app icon'))
    write(os.path.join(OUT, 'nx18-icon-square.svg'), svg(1024, 1024, icon_square(), 'NX18 app icon, full bleed'))
    write(os.path.join(OUT, 'beam-icon.svg'), svg(1024, 1024, beam_icon(True), 'NX 18 Beam app icon'))
    write(os.path.join(OUT, 'beam-icon-square.svg'), svg(1024, 1024, beam_icon(False), 'NX 18 Beam app icon, full bleed'))
    for v in ('dark', 'light'):
        body, tw, th = beam_title(v)
        write(os.path.join(OUT, f'beam-title-{v}.svg'), svg(tw, th, body, f'NX 18 Beam X3 ({v})'))
    os.makedirs(os.path.join(ICON_DIR, 'Assets'), exist_ok=True)
    for n, s in beam_icon_mark_layers().items():
        write(os.path.join(ICON_DIR, 'Assets', n), s)
