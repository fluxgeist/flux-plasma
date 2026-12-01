#!/usr/bin/env python3
"""Generates res/FluxPlasma.svg (text as outlines, since Rack ignores SVG text) and
src/layout.hpp (widget positions in mm) from one layout, so the two always match.
Run from the VCVRack folder: python3 tools/make_panel.py  (needs fontTools and the Inter font;
set FONT_DIR below to where Inter is on your machine).

The middle of the panel is the Flux Plasma deck, laid out like the app (Shared/KleinCircle.swift):
slice centres A -30 deg (up-right), B 90 deg (down), C 210 deg (up-left), screen angles (0 = right,
90 = down). Outer ring: each loop's two sends, the one to the next loop at the larger angle, the one
to the previous loop at the smaller angle (app: t+6...t+54 and t-6...t-54). Inner ring: SELF on the side of
the send to the previous loop, PRE on the side of the send to the next loop (app: SELF t-54...t-6,
PRE t+6...t+54). Centre: the plasma display with the mix-pad puck."""
import os, math, json
from fontTools.ttLib import TTFont
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FONT_DIR = '/usr/share/fonts/opentype/inter/'
FONTS = {'semi': 'Inter-SemiBold.otf', 'bold': 'InterDisplay-Bold.otf', 'med': 'Inter-Medium.otf'}
_fonts = {}

HP = 48
W, H = HP * 5.08, 128.5

BG = '#050508'
PANEL = '#0d0d12'
SILVER = '#dcdce3'
DIM = '#8a8a99'
LOOP = ['#40d6d1', '#9475ff', '#9ec2fa']          # A teal, B violet, C ice blue (app colours)
LOOP_SILVER = ['#ccf2f0', '#dbd1ff', '#e0ebfc']
NAMES = 'ABC'

# ---------------- layout (mm) ----------------
pos = {}

# Loop strips (left)
STRIP_CX = [19.0, 45.0, 71.0]
def lc(i): return STRIP_CX[i] - 6.5
def rc(i): return STRIP_CX[i] + 6.5
for i in range(3):
    pos.setdefault('ON', []).append((rc(i), 16.5))
    pos.setdefault('HPF', []).append((lc(i), 30.0))
    pos.setdefault('LPF', []).append((rc(i), 30.0))
    pos.setdefault('MAKEUP', []).append((lc(i), 44.0))
    pos.setdefault('PHASE', []).append((rc(i), 44.0))
    pos.setdefault('SLOPE', []).append((lc(i), 57.0))
    pos.setdefault('INV', []).append((rc(i), 57.0))
    pos.setdefault('METER_S', []).append((STRIP_CX[i] - 2.4, 69.0))
    pos.setdefault('METER_R', []).append((STRIP_CX[i] + 2.4, 69.0))
    pos.setdefault('SEND_L', []).append((lc(i), 86.0))
    pos.setdefault('SEND_R', []).append((rc(i), 86.0))
    pos.setdefault('RET_L', []).append((lc(i), 101.0))
    pos.setdefault('RET_R', []).append((rc(i), 101.0))

# The deck (middle)
CX, CY = 143.5, 65.0
R_SEND = 48.5      # outer ring: sends
R_IN = 34.5        # inner ring: SELF and PRE
R_DISP = 27.0      # plasma display
SLICE = [-30.0, 90.0, 210.0]
BORDERS = [30.0, 150.0, 270.0]
SEND_OFF = 34.0    # sends at t +- 34
IN_OFF = 22.0      # SELF and PRE at t -+ 22
CV_OFF = 52.0      # send CV jacks toward the slice borders
IN_CV_OFF = 44.0   # SELF CV and PRE CV beside their knobs, toward the slice borders

def polar(r, deg):
    a = math.radians(deg)
    return (round(CX + r * math.cos(a), 3), round(CY + r * math.sin(a), 3))

fb = [None] * 9
fbcv = [None] * 9
pre = [None] * 3
precv = [None] * 3
for i in range(3):
    t = SLICE[i]
    nxt, prv = (i + 1) % 3, (i + 2) % 3
    fb[i * 3 + nxt] = polar(R_SEND, t + SEND_OFF)
    fb[i * 3 + prv] = polar(R_SEND, t - SEND_OFF)
    fbcv[i * 3 + nxt] = polar(R_SEND, t + CV_OFF)
    fbcv[i * 3 + prv] = polar(R_SEND, t - CV_OFF)
    fb[i * 3 + i] = polar(R_IN, t - IN_OFF)            # SELF
    fbcv[i * 3 + i] = polar(R_IN, t - IN_CV_OFF)
    pre[i] = polar(R_IN, t + IN_OFF)
    precv[i] = polar(R_IN, t + IN_CV_OFF)
pos['FB'] = fb
pos['FB_CV'] = fbcv
pos['PRE'] = pre
pos['PRE_CV'] = precv
DISP = (CX - R_DISP, CY - R_DISP, 2 * R_DISP, 2 * R_DISP)
pos['DISPLAY'] = [(DISP[0], DISP[1])]

# Global column (right)
GX1, GX2 = 213.0, 231.0
pos['WET'] = [(GX1, 18.0)]
pos['MASTER'] = [(GX2, 18.0)]
pos['DRY'] = [(GX1, 34.0)]
pos['LOOPMS'] = [(GX2, 34.0)]
pos['PADX'] = [(GX1, 50.0)]
pos['PADY'] = [(GX2, 50.0)]
pos['PADX_CV'] = [(GX1, 61.0)]
pos['PADY_CV'] = [(GX2, 61.0)]
pos['TRAILS'] = [(GX1 - 2.5, 79.0)]
pos['SAFETY'] = [(GX2, 79.0)]
pos['PING_BTN'] = [(GX1, 96.0)]
pos['PING_IN'] = [(GX2, 96.0)]

BOT = 116.5
pos['IN_L'] = [(13.0, BOT)]
pos['IN_R'] = [(25.0, BOT)]
pos['OUT_L'] = [(GX1, BOT)]
pos['OUT_R'] = [(GX2, BOT)]

# ---------------- text as paths ----------------
def font(k):
    if k not in _fonts:
        _fonts[k] = TTFont(FONT_DIR + FONTS[k])
    return _fonts[k]

def text(s, x, y, size=2.1, anchor='middle', color=SILVER, weight='semi', spacing=0.06):
    """Text centred vertically on y (cap-height middle). size = cap height in mm (roughly)."""
    f = font(weight)
    gs = f.getGlyphSet(); cmap = f.getBestCmap(); upm = f['head'].unitsPerEm
    cap = getattr(f['OS/2'], 'sCapHeight', 0) or upm * 0.7
    scale = size / cap
    widths = []
    for ch in s:
        g = cmap.get(ord(ch))
        widths.append(gs[g].width * scale if g else size * 0.5)
    total = sum(widths) + spacing * size * (len(s) - 1)
    x0 = x - (total / 2 if anchor == 'middle' else (total if anchor == 'end' else 0))
    base = y + size / 2
    out = []
    cx = x0
    for ch, w in zip(s, widths):
        g = cmap.get(ord(ch))
        if g:
            pen = SVGPathPen(gs)
            gs[g].draw(TransformPen(pen, (scale, 0, 0, -scale, cx, base)))
            d = pen.getCommands()
            if d:
                out.append(d)
        cx += w + spacing * size
    return f'<path fill="{color}" d="{" ".join(out)}"/>' if out else ''

def rrect(x, y, w, h, r, fill, stroke=None, sw=0.25, op=1.0):
    st = f' stroke="{stroke}" stroke-width="{sw}"' if stroke else ''
    return f'<rect x="{x:.2f}" y="{y:.2f}" width="{w:.2f}" height="{h:.2f}" rx="{r}" fill="{fill}" fill-opacity="{op}"{st}/>'

def arc_band(r0, r1, a1, a2, fill, op):
    """A piece of a ring between two radii and two angles (degrees)."""
    p = lambda r, a: polar(r, a)
    large = 1 if abs(a2 - a1) > 180 else 0
    x1, y1 = p(r1, a1); x2, y2 = p(r1, a2); x3, y3 = p(r0, a2); x4, y4 = p(r0, a1)
    d = (f'M{x1} {y1} A{r1} {r1} 0 {large} 1 {x2} {y2} L{x3} {y3} A{r0} {r0} 0 {large} 0 {x4} {y4} Z')
    return f'<path d="{d}" fill="{fill}" fill-opacity="{op}"/>'

def arc_line(r, a1, a2, color, sw, op=1.0):
    x1, y1 = polar(r, a1); x2, y2 = polar(r, a2)
    large = 1 if abs(a2 - a1) > 180 else 0
    return f'<path d="M{x1} {y1} A{r} {r} 0 {large} 1 {x2} {y2}" fill="none" stroke="{color}" stroke-width="{sw}" stroke-opacity="{op}" stroke-linecap="round"/>'

L = lambda name, x, y, c=SILVER, s=1.75: text(name, x, y, s, 'middle', c, 'semi')

# ---------------- panel ----------------
els = []
els.append(f'<rect x="0" y="0" width="{W:.2f}" height="{H}" fill="{BG}"/>')
els.append('<defs><radialGradient id="glow" cx="0.5" cy="0.5" r="0.5">'
           '<stop offset="0" stop-color="#3a2a7a" stop-opacity="0.5"/>'
           '<stop offset="1" stop-color="#3a2a7a" stop-opacity="0"/></radialGradient></defs>')
els.append(f'<circle cx="{CX}" cy="{CY}" r="62" fill="url(#glow)"/>')

els.append(text('FLUX PLASMA', 14.0, 4.6, 3.0, 'start', SILVER, 'bold', 0.12))
els.append(text('FLUXGEIST', W - 14.0, 4.6, 2.0, 'end', DIM, 'med', 0.25))

# Loop strips
for i in range(3):
    cx = STRIP_CX[i]
    els.append(rrect(cx - 12.3, 8.5, 24.6, 99.5, 2.2, PANEL, LOOP[i], 0.3))
    els.append(text(NAMES[i], lc(i), 16.5, 5.0, 'middle', LOOP[i], 'bold'))
    els.append(L('ON', rc(i), 11.6, DIM, 1.45))
    for key, lab in (('HPF', 'HPF'), ('LPF', 'LPF'), ('MAKEUP', 'MAKEUP'), ('PHASE', 'PHASE'), ('SLOPE', '12 dB'), ('INV', 'INV')):
        x, y = pos[key][i]
        els.append(L(lab, x, y - 6.4, SILVER, 1.5 if key == 'MAKEUP' else 1.75))
    x, y = pos['METER_S'][i]; els.append(L('S', x - 3.2, y, DIM, 1.3))
    x, y = pos['METER_R'][i]; els.append(L('R', x + 3.2, y, DIM, 1.3))
    els.append(rrect(cx - 11.0, 78.4, 22.0, 28.4, 1.6, '#000000', None, 0, 0.55))
    els.append(L('SEND', cx, 80.4, LOOP_SILVER[i], 1.6))
    els.append(L('RETURN', cx, 95.4, LOOP_SILVER[i], 1.6))
    for yy in (86.0, 101.0):
        els.append(L('L', lc(i), yy + 5.3, DIM, 1.2)); els.append(L('R', rc(i), yy + 5.3, DIM, 1.2))

# The deck: a ring band per slice on each ring, slice borders, loop letters
for i in range(3):
    t = SLICE[i]
    els.append(arc_band(R_SEND - 5.6, R_SEND + 5.6, t - 57, t + 57, LOOP[i], 0.10))
    els.append(arc_band(R_IN - 5.2, R_IN + 5.2, t - 57, t + 57, LOOP[i], 0.07))
    els.append(arc_line(R_SEND + 5.6, t - 57, t + 57, LOOP[i], 0.35, 0.8))
    els.append(arc_line(R_IN - 5.2, t - 57, t + 57, LOOP[i], 0.25, 0.5))
for b in BORDERS:
    x1, y1 = polar(R_DISP + 1.5, b); x2, y2 = polar(R_SEND + 6.5, b)
    els.append(f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="#3b3354" stroke-width="0.35"/>')
els.append(f'<circle cx="{CX}" cy="{CY}" r="{R_DISP + 0.7}" fill="#000000" stroke="#3b3354" stroke-width="0.35"/>')

for i in range(3):
    t = SLICE[i]
    x, y = polar(R_SEND, t)
    els.append(text(NAMES[i], x, y, 5.0, 'middle', LOOP[i], 'bold'))
    nxt, prv = (i + 1) % 3, (i + 2) % 3
    # send labels: radially outside the outer ring
    for k, deg in ((nxt, t + SEND_OFF), (prv, t - SEND_OFF)):
        lx, ly = polar(R_SEND + 7.3, deg)
        els.append(text('→' + NAMES[k], lx, ly, 1.8, 'middle', LOOP[k], 'bold'))
    # SELF and PRE labels: radially outside their knobs
    for lab, deg in (('SELF', t - IN_OFF), ('PRE', t + IN_OFF)):
        lx, ly = polar(R_IN + 6.6, deg)
        els.append(text(lab, lx, ly, 1.55, 'middle', LOOP_SILVER[i], 'semi'))
    for deg in (t - IN_CV_OFF, t + IN_CV_OFF):
        lx, ly = polar(R_IN + 6.4, deg)
        els.append(text('CV', lx, ly, 1.2, 'middle', DIM, 'semi'))
    # small "CV" marks outside the send CV jacks
    for deg in (t + CV_OFF, t - CV_OFF):
        lx, ly = polar(R_SEND + 6.4, deg)
        els.append(text('CV', lx, ly, 1.2, 'middle', DIM, 'semi'))

# Global column
els.append(rrect(GX1 - 9.5, 8.5, 37.0, 99.5, 2.2, PANEL, '#2a2a36', 0.3))
for key, lab in (('WET', 'WET'), ('MASTER', 'MASTER'), ('DRY', 'DRY'), ('LOOPMS', 'LOOP ms'), ('PADX', 'PAD X'), ('PADY', 'PAD Y'), ('SAFETY', 'SAFETY'), ('PING_BTN', 'PING')):
    x, y = pos[key][0]; els.append(L(lab, x, y - 6.4))
x, y = pos['PADX_CV'][0]; els.append(L('CV', (GX1 + GX2) / 2, y, DIM, 1.3))
x, y = pos['TRAILS'][0]
els.append(L('TRAILS', x + 2.5, y - 7.4))
for k, lab in enumerate(('ALL', 'SENDS', 'NONE')):
    els.append(text(lab, x + 3.6, y - 3.2 + k * 3.2, 1.3, 'start', DIM, 'semi', 0.08))
x, y = pos['PING_IN'][0]; els.append(L('TRIG', x, y - 6.4, DIM, 1.45))

# Bottom row
els.append(rrect(6.5, 110.0, 25.0, 13.0, 1.6, '#000000', None, 0, 0.55))
els.append(L('IN', 19.0, 111.3, SILVER, 1.5))
els.append(L('L', 13.0, 122.0, DIM, 1.3)); els.append(L('R', 25.0, 122.0, DIM, 1.3))
els.append(rrect(GX1 - 7.5, 110.0, GX2 - GX1 + 15.0, 13.0, 1.6, '#000000', None, 0, 0.55))
els.append(L('OUT', (GX1 + GX2) / 2, 111.3, SILVER, 1.5))
els.append(L('L', GX1, 122.0, DIM, 1.3)); els.append(L('R', GX2, 122.0, DIM, 1.3))
els.append(text('mono in → both sides · patch a RETURN = TRACK on', 57.0, 116.5, 1.3, 'middle', DIM, 'semi', 0.08))

svg = (f'<?xml version="1.0" encoding="UTF-8"?>\n'
       f'<svg xmlns="http://www.w3.org/2000/svg" width="{W:.2f}mm" height="{H}mm" viewBox="0 0 {W:.2f} {H}">\n'
       + '\n'.join(e for e in els if e) + '\n</svg>\n')
os.makedirs(os.path.join(ROOT, 'res'), exist_ok=True)
open(os.path.join(ROOT, 'res', 'FluxPlasma.svg'), 'w').write(svg)

# ---------------- layout.hpp ----------------
lines = ['// Generated by tools/make_panel.py. Do not edit; change the layout there.',
         '#pragma once', '#include <rack.hpp>', 'namespace layout {', 'using rack::math::Vec;']
for k, v in pos.items():
    vals = ', '.join(f'Vec({x:.3f}f, {y:.3f}f)' for x, y in v)
    lines.append(f'static const Vec {k}[{len(v)}] = {{{vals}}};')
lines.append(f'static const Vec DISPLAY_SIZE = Vec({DISP[2]:.3f}f, {DISP[3]:.3f}f);')
lines.append('}  // namespace layout')
open(os.path.join(ROOT, 'src', 'layout.hpp'), 'w').write('\n'.join(lines) + '\n')

json.dump({'pos': pos, 'disp': DISP, 'W': W, 'H': H, 'round_display': True}, open(os.path.join(HERE, 'layout.json'), 'w'))
print('wrote res/FluxPlasma.svg and src/layout.hpp')
