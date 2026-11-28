#!/usr/bin/env python3
"""Generate app/icon/UA25-title.svg: "UA-25" as outlines whose slant grows from
upright for the U, to normal italic for the A, steepening letter by letter to a
high-speed lean at the 5 (standing still -> moving), with speed lines off the 2.

Spacing: the font's own kerning (via uharfbuzz if installed), then optical
correction so each visible gap equals the gap in the upright, kerned word even
though every letter leans differently.

Needs fontTools (pip install fonttools; uharfbuzz optional) and an upright bold
Helvetica-style font (default TeX Gyre Heros Bold; pass a font path as argv[1]).
"""
import math, os, sys
from fontTools.ttLib import TTFont
from fontTools.pens.recordingPen import RecordingPen

FONT = sys.argv[1] if len(sys.argv) > 1 else \
    '/usr/share/texmf/fonts/opentype/public/tex-gyre/texgyreheros-bold.otf'
TEXT = 'UA-25'
WIDTH = 665            # rendered ink width in icon pixels (1024 canvas)
XSCALE = 1.25          # widen like the front-panel lettering
YSCALE = 1.18          # then make the whole word a little taller (icon proportion)
TRACK = 0.02           # extra letter spacing, fraction of em
# one slant per letter (a varying slant inside a letter fans it out and reads as
# tipping towards the viewer): upright U, italic A, accelerating to the 5
ANGLES = [0, 12, 19, 26, 34]
# speed lines off the top of the 2: (height as fraction of cap height, length px, thickness px, opacity)
LINES_2 = [(0.97, 70, 3, 0.55), (0.88, 105, 4, 0.75), (0.78, 60, 3, 0.5),
           (0.68, 85, 3.5, 0.65), (0.58, 45, 3, 0.4)]

font = TTFont(FONT)
gs = font.getGlyphSet()
cmap = font.getBestCmap()
upm = font['head'].unitsPerEm
cap = font['OS/2'].sCapHeight or 0.72 * upm
names = [cmap[ord(c)] for c in TEXT]

# kerned advances
try:
    import uharfbuzz as hb
    hbf = hb.Font(hb.Face(hb.Blob.from_file_path(FONT)))
    buf = hb.Buffer(); buf.add_str(TEXT); buf.guess_segment_properties()
    hb.shape(hbf, buf, {'kern': True})
    adv = [p.x_advance for p in buf.glyph_positions]
except ImportError:
    adv = [gs[n].width for n in names]

def flatten(ops, steps=16):
    """outline -> list of closed polylines (font units)"""
    polys, cur, last = [], [], None
    for op, pts in ops:
        if op == 'moveTo':
            cur = [pts[0]]; last = pts[0]
        elif op == 'lineTo':
            for p in pts: cur.append(p); last = p
        elif op == 'curveTo':
            p0 = last
            for j in range(0, len(pts), 3):
                p1, p2, p3 = pts[j:j + 3]
                for s in range(1, steps + 1):
                    t = s / steps; u = 1 - t
                    cur.append((u**3*p0[0] + 3*u*u*t*p1[0] + 3*u*t*t*p2[0] + t**3*p3[0],
                                u**3*p0[1] + 3*u*u*t*p1[1] + 3*u*t*t*p2[1] + t**3*p3[1]))
                p0 = p3
            last = p0
        elif op == 'qCurveTo':
            p0 = last
            for j in range(len(pts) - 1):
                c = pts[j]
                e = pts[j + 1] if j == len(pts) - 2 else ((pts[j][0] + pts[j+1][0]) / 2, (pts[j][1] + pts[j+1][1]) / 2)
                for s in range(1, steps + 1):
                    t = s / steps; u = 1 - t
                    cur.append((u*u*p0[0] + 2*u*t*c[0] + t*t*e[0], u*u*p0[1] + 2*u*t*c[1] + t*t*e[1]))
                p0 = e
            last = p0
        elif op in ('closePath', 'endPath'):
            if cur: polys.append(cur)
            cur = []
    return polys

outlines = []
for n in names:
    pen = RecordingPen(); gs[n].draw(pen); outlines.append(flatten(pen.value))

# upright layout (font units)
X, x = [], 0.0
for i, n in enumerate(names):
    X.append(x); x += adv[i] + TRACK * upm
allx = [X[i] + px for i, polys in enumerate(outlines) for poly in polys for px, _ in poly]
x0, ink = min(allx), max(allx) - min(allx)

K = [math.tan(math.radians(a)) for a in ANGLES]

def warp_local(i, px, py):
    """glyph i point -> leaned point relative to the glyph's own origin (font units)"""
    return px * XSCALE + K[i] * py, py

BANDS = 48
lo_y, hi_y = -0.05 * cap, 1.05 * cap
def band(y): return int((y - lo_y) / (hi_y - lo_y) * BANDS)

def profile(polys, fn):
    left, right = {}, {}
    for poly in polys:
        P = [fn(px, py) for px, py in poly]
        for (ax, ay), (bx, by) in zip(P, P[1:] + P[:1]):     # densify edges
            n = max(1, int(abs(by - ay) / ((hi_y - lo_y) / BANDS / 2)))
            for s in range(n + 1):
                xx, yy = ax + (bx - ax) * s / n, ay + (by - ay) * s / n
                b = band(yy)
                if 0 <= b < BANDS:
                    left[b] = min(left.get(b, 1e9), xx); right[b] = max(right.get(b, -1e9), xx)
    return left, right

def gap(r_prev, l_cur):
    common = [b for b in l_cur if b in r_prev]
    return min(l_cur[b] - r_prev[b] for b in common) if common else None

# target gaps from the upright, kerned word (scaled by XSCALE to match the widened letters)
up = [profile(p, lambda px, py, i=i: ((X[i] + px) * XSCALE, py)) for i, p in enumerate(outlines)]
lean = [profile(p, lambda px, py, i=i: warp_local(i, px, py)) for i, p in enumerate(outlines)]

O = [0.0]
for i in range(1, len(names)):
    target = gap(up[i - 1][1], up[i][0])
    # place glyph i so its nearest approach to the previous letter equals the upright gap
    rj = {b: v + O[i - 1] for b, v in lean[i - 1][1].items()}
    g = gap(rj, lean[i][0])
    O.append(target - g if (g is not None and target is not None) else O[i - 1] + adv[i - 1] * XSCALE)

def final(i, px, py):
    lx, ly = warp_local(i, px, py)
    return lx + O[i], ly

pts = [final(i, px, py) for i, p in enumerate(outlines) for poly in p for px, py in poly]
minx, maxx = min(p[0] for p in pts), max(p[0] for p in pts)
S = WIDTH / (maxx - minx)
cx = (minx + maxx) / 2

def fmt(v): return f'{v:.1f}'.rstrip('0').rstrip('.') if abs(v) >= 0.05 else '0'
d = []
for i, polys in enumerate(outlines):
    for poly in polys:
        P = [((fx - cx) * S, -fy * S * YSCALE) for fx, fy in (final(i, px, py) for px, py in poly)]
        d.append('M' + ' L'.join(f'{fmt(a)} {fmt(b)}' for a, b in P) + 'Z')
d = ''.join(d)

# speed lines trailing left from the 2, stopping short of earlier letters
i2 = TEXT.index('2')
fin = [profile(p, lambda px, py, i=i: final(i, px, py)) for i, p in enumerate(outlines)]
lines = []
for frac, length, thick, op in LINES_2:
    b = band(frac * cap)
    if b not in fin[i2][0]:
        b = min(fin[i2][0], key=lambda k: abs(k - b))
    xr = (fin[i2][0][b] - cx) * S - 0.035 * cap * S
    xl = xr - length
    for j in range(i2):
        if b in fin[j][1]:
            xl = max(xl, (fin[j][1][b] - cx) * S + 0.06 * cap * S)
    if xr - xl < 15: continue
    y = -frac * cap * S * YSCALE
    lines.append((op, f'M{fmt(xl)} {fmt(y)} L{fmt(xr)} {fmt(y - thick/2)} '
                      f'Q{fmt(xr + thick/2)} {fmt(y)} {fmt(xr)} {fmt(y + thick/2)} Z'))

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'app', 'icon', 'UA25-title.svg')
h = cap * S * YSCALE
with open(out, 'w') as f:
    f.write(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{fmt(-WIDTH/2-130)} {fmt(-h-20)} {WIDTH+170} {fmt(h+40)}">\n'
            f'<!-- baseline at y=0, centred on x=0; generated by scripts/make_title_art.py -->\n'
            f'<path id="title" d="{d}"/>\n'
            + ''.join(f'<path class="speed" opacity="{o}" d="{l}"/>\n' for o, l in lines) + '</svg>\n')
print('wrote', os.path.normpath(out), f'({len(lines)} speed lines)')
