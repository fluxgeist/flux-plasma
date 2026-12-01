# Panel preview with Rack's real component graphics composited at the layout positions.
import json, subprocess, io, os, sys
from PIL import Image, ImageDraw
HERE = os.path.dirname(os.path.abspath(__file__)); ROOT = os.path.dirname(HERE)
CL = sys.argv[1] if len(sys.argv) > 1 else '/home/claude/rack/res/ComponentLibrary'
S = 8  # px per mm
lay = json.load(open(os.path.join(HERE, 'layout.json')))
def render(svg, scale=S, dpi=75):
    w = subprocess.run(['rsvg-convert', '-z', str(scale / (dpi / 25.4)), svg], capture_output=True).stdout
    return Image.open(io.BytesIO(w)).convert('RGBA')
panel = render(os.path.join(ROOT, 'res/FluxPlasma.svg'), dpi=96)
knob = Image.alpha_composite(render(f'{CL}/RoundSmallBlackKnob_bg.svg'), render(f'{CL}/RoundSmallBlackKnob.svg'))
jack = render(f'{CL}/PJ301M-dark.svg'); btn = render(f'{CL}/VCVButton_0.svg'); bez = render(f'{CL}/VCVBezel.svg')
sw3 = render(f'{CL}/CKSSThree_1.svg'); screw = render(f'{CL}/ScrewBlack.svg')
kinds = {'knob': ['PRE','MAKEUP','HPF','LPF','PHASE','FB','LOOPMS','PADX','PADY','DRY','WET','MASTER'],
         'jack': ['SEND_L','SEND_R','RET_L','RET_R','FB_CV','PRE_CV','PADX_CV','PADY_CV','IN_L','IN_R','PING_IN','OUT_L','OUT_R'],
         'btn': ['ON','SLOPE','INV','SAFETY'], 'bez': ['PING_BTN'], 'sw3': ['TRAILS']}
imgs = {'knob': knob, 'jack': jack, 'btn': btn, 'bez': bez, 'sw3': sw3}
d = ImageDraw.Draw(panel)
for kind, names in kinds.items():
    im = imgs[kind]
    for n in names:
        for x, y in lay['pos'][n]:
            panel.alpha_composite(im, (int(x * S - im.width / 2), int(y * S - im.height / 2)))
for x, y in lay['pos']['METER_S'] + lay['pos']['METER_R']:
    d.ellipse([x*S-6, y*S-6, x*S+6, y*S+6], fill=(150, 120, 255, 255))
dx, dy, dw, dh = lay['disp']
(d.ellipse if lay.get('round_display') else d.rectangle)([dx*S, dy*S, (dx+dw)*S, (dy+dh)*S], outline=(120, 100, 200, 255))
W = lay['W']
for x, y in [(5.08*1.5, 3.0), (W - 5.08*1.5, 3.0), (5.08*1.5, 125.5), (W - 5.08*1.5, 125.5)]:
    panel.alpha_composite(screw, (int(x*S - screw.width/2), int(y*S - screw.height/2)))
bg = Image.new('RGBA', panel.size, (40, 40, 40, 255)); bg.alpha_composite(panel)
bg.convert('RGB').save(os.path.join(HERE, 'preview.png'))
print(panel.size, knob.size, jack.size)
