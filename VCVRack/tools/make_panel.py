#!/usr/bin/env python3
"""Generates res/FluxPlasma.svg (text as outlines, since Rack ignores SVG text) and
src/layout.hpp (widget positions in mm) from one layout, so the two always match.
Run from the plugin folder: python3 tools/make_panel.py  (needs fontTools)."""
import os
from fontTools.ttLib import TTFont
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FONT_DIR = '/usr/share/fonts/opentype/inter/'
FONTS = {'semi': 'Inter-SemiBold.otf', 'bold': 'InterDisplay-Bold.otf', 'med': 'Inter-Medium.otf', 'light': 'InterDisplay-ExtraLight.otf'}
_fonts = {}

HP = 40
W, H = HP * 5.08, 128.5

BG = '#050508'
PANEL = '#0d0d12'
SILVER = '#dcdce3'
DIM = '#8a8a99'
LOOP = ['#40d6d1', '#9475ff', '#9ec2fa']          # A teal, B violet, C ice blue (app colours)
LOOP_SILVER = ['#ccf2f0', '#dbd1ff', '#e0ebfc']

# ---------------- layout (mm) ----------------
STRIP_CX = [19.0, 45.0, 71.0]
def lc(i): return STRIP_CX[i] - 6.5
def rc(i): return STRIP_CX[i] + 6.5

pos = {}
for i in range(3):
    pos.setdefault('ON', []).append((rc(i), 16.5))
    pos.setdefault('PRE', []).append((lc(i), 30.0))
    pos.setdefault('MAKEUP', []).append((rc(i), 30.0))
    pos.setdefault('HPF', []).append((lc(i), 44.0))
    pos.setdefault('LPF', []).append((rc(i), 44.0))
    pos.setdefault('PHASE', []).append((lc(i), 58.0))
    pos.setdefault('SLOPE', []).append((rc(i), 58.0))
    pos.setdefault('INV', []).append((lc(i), 70.5))
    pos.setdefault('METER_S', []).append((rc(i) - 2.4, 70.5))
    pos.setdefault('METER_R', []).append((rc(i) + 2.4, 70.5))
    pos.setdefault('SEND_L', []).append((lc(i), 86.0))
    pos.setdefault('SEND_R', []).append((rc(i), 86.0))
    pos.setdefault('RET_L', []).append((lc(i), 101.0))
    pos.setdefault('RET_R', []).append((rc(i), 101.0))

MX_COL = [102.0, 118.0, 134.0]   # to A, B, C
MX_ROW = [27.0, 50.0, 73.0]      # from A, B, C
pos['FB'] = [(MX_COL[t], MX_ROW[f]) for f in range(3) for t in range(3)]          # index f*3+t
pos['FB_CV'] = [(MX_COL[t], MX_ROW[f] + 10.5) for f in range(3) for t in range(3)]

pos['LOOPMS'] = [(96.0, 100.0)]
pos['TRAILS'] = [(110.0, 100.0)]
pos['SAFETY'] = [(130.0, 100.0)]
pos['PING_BTN'] = [(142.0, 100.0)]

DISP = (153.0, 10.0, 44.0, 44.0)   # x, y, w, h
pos['DISPLAY'] = [(DISP[0], DISP[1])]
pos['PADX'] = [(163.0, 65.0)]
pos['PADY'] = [(187.0, 65.0)]
pos['PADX_CV'] = [(163.0, 76.0)]
pos['PADY_CV'] = [(187.0, 76.0)]
pos['DRY'] = [(161.0, 94.0)]
pos['WET'] = [(175.0, 94.0)]
pos['MASTER'] = [(189.0, 94.0)]

BOT = 116.5
pos['IN_L'] = [(13.0, BOT)]
pos['IN_R'] = [(25.0, BOT)]
pos['PING_IN'] = [(142.0, BOT)]
pos['OUT_L'] = [(168.0, BOT)]
pos['OUT_R'] = [(182.0, BOT)]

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

# ---------------- panel ----------------
els = []
els.append(f'<rect x="0" y="0" width="{W:.2f}" height="{H}" fill="{BG}"/>')
# subtle glow wash behind the display
els.append('<defs><radialGradient id="glow" cx="0.5" cy="0.5" r="0.5">'
           '<stop offset="0" stop-color="#3a2a7a" stop-opacity="0.55"/>'
           '<stop offset="1" stop-color="#3a2a7a" stop-opacity="0"/></radialGradient></defs>')
els.append(f'<circle cx="{DISP[0]+DISP[2]/2}" cy="{DISP[1]+DISP[3]/2}" r="34" fill="url(#glow)"/>')

els.append(text('FLUX PLASMA', 14.0, 4.6, 3.0, 'start', SILVER, 'bold', 0.12))
els.append(text('FLUXGEIST', W - 14.0, 4.6, 2.0, 'end', DIM, 'med', 0.25))

def rrect(x, y, w, h, r, fill, stroke=None, sw=0.25, op=1.0):
    st = f' stroke="{stroke}" stroke-width="{sw}"' if stroke else ''
    return f'<rect x="{x:.2f}" y="{y:.2f}" width="{w:.2f}" height="{h:.2f}" rx="{r}" fill="{fill}" fill-opacity="{op}"{st}/>'

L = lambda name, x, y, c=SILVER, s=1.75: text(name, x, y, s, 'middle', c, 'semi')

# Loop strips
for i in range(3):
    cx = STRIP_CX[i]
    els.append(rrect(cx - 12.3, 8.5, 24.6, 99.5, 2.2, PANEL, LOOP[i], 0.3))
    els.append(text('ABC'[i], lc(i), 16.5, 5.0, 'middle', LOOP[i], 'bold'))
    els.append(L('ON', rc(i), 11.6, DIM, 1.45))
    for key, lab in (('PRE', 'PRE'), ('MAKEUP', 'MAKEUP'), ('HPF', 'HPF'), ('LPF', 'LPF'), ('PHASE', 'PHASE'), ('SLOPE', '12 dB'), ('INV', 'INV')):
        x, y = pos[key][i]
        els.append(L(lab, x, y - 6.4, SILVER, 1.5 if key == 'MAKEUP' else 1.75))
    x, y = pos['METER_S'][i]; els.append(L('S', x, y - 3.6, DIM, 1.45))
    x, y = pos['METER_R'][i]; els.append(L('R', x, y - 3.6, DIM, 1.45))
    # send / return jack wells
    els.append(rrect(cx - 11.0, 78.4, 22.0, 28.4, 1.6, '#000000', None, 0, 0.55))
    els.append(L('SEND', cx, 80.4, LOOP_SILVER[i], 1.6))
    els.append(L('RETURN', cx, 95.4, LOOP_SILVER[i], 1.6))
    for yy in (86.0, 101.0):
        els.append(L('L', lc(i), yy + 5.3, DIM, 1.2)); els.append(L('R', rc(i), yy + 5.3, DIM, 1.2))

# Feedback matrix
els.append(rrect(85.5, 8.5, 63.0, 82.0, 2.2, PANEL, '#2a2a36', 0.3))
els.append(text('FEEDBACK', 87.5, 12.6, 1.9, 'start', SILVER, 'bold', 0.18))
els.append(text('FROM → TO', 146.5, 12.6, 1.5, 'end', DIM, 'semi', 0.12))
for t in range(3):
    els.append(text('→' + 'ABC'[t], MX_COL[t], 18.0, 2.2, 'middle', LOOP[t], 'bold'))
for f in range(3):
    els.append(text('ABC'[f], 90.0, MX_ROW[f], 2.6, 'middle', LOOP[f], 'bold'))
    for t in range(3):
        x, y = MX_COL[t], MX_ROW[f]
        if f == t:   # SELF: halo in the loop colour
            els.append(f'<circle cx="{x}" cy="{y}" r="6.0" fill="{LOOP[f]}" fill-opacity="0.16" stroke="{LOOP[f]}" stroke-width="0.25"/>')
        else:
            els.append(f'<circle cx="{x}" cy="{y}" r="5.4" fill="none" stroke="#2c2c3a" stroke-width="0.25"/>')
        els.append(f'<line x1="{x}" y1="{y+4.6}" x2="{x}" y2="{y+6.6}" stroke="#2c2c3a" stroke-width="0.3"/>')

# Bottom-middle controls
els.append(rrect(85.5, 92.0, 63.0, 16.0, 2.2, PANEL, '#2a2a36', 0.3))
x, y = pos['LOOPMS'][0]; els.append(L('LOOP ms', x, y - 5.9))
x, y = pos['TRAILS'][0]; els.append(L('TRAILS', x + 2.6, y - 5.9))
for k, lab in enumerate(('ALL', 'SENDS', 'NONE')):
    els.append(text(lab, x + 3.6, y - 3.2 + k * 3.2, 1.3, 'start', DIM, 'semi', 0.08))
x, y = pos['SAFETY'][0]; els.append(L('SAFETY', x, y - 5.9))
x, y = pos['PING_BTN'][0]; els.append(L('PING', x, y - 5.9))

# Right side
dx, dy, dw, dh = DISP
els.append(rrect(dx - 0.6, dy - 0.6, dw + 1.2, dh + 1.2, 2.6, '#000000', '#3b3354', 0.35))
for key, lab in (('PADX', 'PAD X'), ('PADY', 'PAD Y'), ('DRY', 'DRY'), ('WET', 'WET'), ('MASTER', 'MASTER')):
    x, y = pos[key][0]; els.append(L(lab, x, y - 6.4))
els.append(L('CV', 175.0, 76.0, DIM, 1.45))

# Bottom row
els.append(rrect(6.5, 110.0, 25.0, 13.0, 1.6, '#000000', None, 0, 0.55))
els.append(L('IN', 19.0, 111.3, SILVER, 1.5))
els.append(L('L', 13.0, 122.0, DIM, 1.3)); els.append(L('R', 25.0, 122.0, DIM, 1.3))
els.append(L('PING', 142.0, 110.4, DIM, 1.45))
els.append(rrect(161.5, 110.0, 27.0, 13.0, 1.6, '#000000', None, 0, 0.55))
els.append(L('OUT', 175.0, 111.3, SILVER, 1.5))
els.append(L('L', 168.0, 122.0, DIM, 1.3)); els.append(L('R', 182.0, 122.0, DIM, 1.3))
els.append(text('mono in → both sides · patch a RETURN = TRACK on', 96.0, 116.5, 1.3, 'middle', DIM, 'semi', 0.08))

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

# positions as JSON for the preview script
import json
json.dump({'pos': pos, 'disp': DISP, 'W': W, 'H': H}, open(os.path.join(HERE, 'layout.json'), 'w'))
print('wrote res/FluxPlasma.svg and src/layout.hpp')
