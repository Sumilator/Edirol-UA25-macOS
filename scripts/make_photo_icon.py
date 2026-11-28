#!/usr/bin/env python3
"""Build a local-only app icon from a photo of the UA-25.

    python3 scripts/make_photo_icon.py ~/Pictures/ua25.png [--no-wave | --title UA-25 | --title-art]

--title-art uses app/icon/UA25-title.svg (scripts/make_title_art.py): upright U leaning into an italic A.

Writes app/icon/AppIcon.local.icns, which is git-ignored and which the Makefile
uses in place of AppIcon.icns. Delete it to go back to the drawn icon.
A plain white (or other flat) background works best; it is cut away.
Needs ImageMagick and rsvg-convert (brew install imagemagick librsvg).
--default writes app/icon/AppIcon.icns (the committed icon) instead.
The committed icon is: app/icon/ua25-front.png --title-art --default
(the photo is the author's own; keep other people's photos out of the public repo).
"""
import os, struct, subprocess, sys, tempfile
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
ICON = os.path.join(ROOT, 'app', 'icon')
IM = 'magick' if subprocess.run(['which', 'magick'], capture_output=True).returncode == 0 else 'convert'

BG = '''<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024">
<defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#4f7fc4"/><stop offset="0.55" stop-color="#9dbfe6"/><stop offset="1" stop-color="#f0cfb4"/></linearGradient>
<linearGradient id="w" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#35d0ff"/><stop offset="1" stop-color="#8a7dff"/></linearGradient>
<linearGradient id="sl" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#2db84d" stop-opacity="0"/><stop offset="1" stop-color="#2db84d" stop-opacity="1"/></linearGradient>
<linearGradient id="tg" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#e3261f"/><stop offset="0.05" stop-color="#e3261f"/><stop offset="0.16" stop-color="#f2971b"/><stop offset="0.27" stop-color="#f7d11e"/><stop offset="0.36" stop-color="#e4d625"/><stop offset="0.47" stop-color="#2db84d"/><stop offset="1" stop-color="#1f9e45"/></linearGradient>
<filter id="g" x="-20%" y="-50%" width="140%" height="200%"><feDropShadow dx="0" dy="5" stdDeviation="5" flood-color="#0b2a4a" flood-opacity="0.55"/></filter></defs>
<rect x="100" y="100" width="824" height="824" rx="185" fill="url(#bg)"/>
WAVE</svg>'''
# red (stop: the abandoned driver) through amber and yellow (the A) to green (go).
# model name in a wide bold oblique grotesque, proportioned like the front-panel lettering
# (measured: overall width ~4.9x cap height). Helvetica on macOS; TeX Gyre Heros elsewhere.
TITLE = ('<text transform="translate(512 312) scale(1.25 1)" text-anchor="middle" '
         'font-family="Helvetica Neue, Helvetica, TeX Gyre Heros, Arial" font-weight="bold" '
         'font-style="italic" font-size="170" letter-spacing="4" fill="url(#tg)" filter="url(#g)">{}</text>')
TITLE_ART = ('<g transform="translate(512 312)" filter="url(#g)">{}'
             '<path fill="url(#tg)" d="{}"/></g>')
SPEED = '<path fill="url(#sl)" opacity="{}" d="{}"/>'

WAVE = ('<path d="M190 250 C 240 250, 260 170, 320 170 S 400 320, 460 320 S 530 160, 590 160 '
        'S 660 310, 720 290 S 790 240, 834 242" fill="none" stroke="url(#w)" stroke-width="22" '
        'stroke-linecap="round" filter="url(#g)"/>')

def run(*a): subprocess.run(list(a), check=True)

def main():
    argv = sys.argv[1:]
    title = None
    if '--title' in argv:
        i = argv.index('--title'); title = argv[i + 1]; del argv[i:i + 2]
    art = None
    import re
    if '--title-art' in argv:
        svg = svg_text = open(os.path.join(ICON, 'UA25-title.svg')).read()
        title_d = re.search(r'id="title" d="([^"]+)"', svg).group(1)
        speed = ''.join(SPEED.format(o, d) for o, d in re.findall(r'class="speed" opacity="([^"]+)" d="([^"]+)"', svg))
        art = (speed, title_d)
        argv.remove('--title-art')
    default = '--default' in argv     # write the repo's AppIcon.icns instead of the local one
    wave = '--no-wave' not in argv
    args = [a for a in argv if not a.startswith('--')]
    if len(args) != 1: sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as t:
        bg_svg, bg, cut, full = (os.path.join(t, n) for n in ('bg.svg', 'bg.png', 'cut.png', 'full.png'))
        # remove the flat background by flood-filling from the corner (transparent input is fine)
        corner = subprocess.run([IM, args[0], '-format', '%[pixel:p{0,0}]', 'info:'],
                                capture_output=True, text=True, check=True).stdout.strip()
        run(IM, args[0], '-alpha', 'set', '-bordercolor', corner, '-border', '2',
            '-fuzz', '2%', '-fill', 'none', '-draw', 'color 0,0 floodfill', '-shave', '2x2',
            '-trim', '+repage', '-resize', '740x620', cut)
        h = int(subprocess.run([IM, cut, '-format', '%h', 'info:'], capture_output=True,
                               text=True, check=True).stdout)
        if art or title:
            # centre lettering + unit as one group: cap height, a gap, then the unit
            if art:
                vb = re.search(r'viewBox="[^"]*?([-\d.]+) ([-\d.]+)"', svg_text).group(2)
                cap = float(vb) - 40
            else:
                cap = 0.72 * 170
            gap = 124
            top = 512 - (cap + gap + h) / 2
            baseline = top + cap
            gravity_off = '%+d%+d' % (0, round(baseline + gap + h / 2 - 512))
        else:
            baseline = 312
            gravity_off = '+0+50' if wave else '+0+0'
        layer = (TITLE_ART.format(*art) if art else TITLE.format(title) if title
                 else WAVE if wave else '').replace('translate(512 312)', 'translate(512 %d)' % round(baseline))
        open(bg_svg, 'w').write(BG.replace('WAVE', layer))
        run('rsvg-convert', '-w', '1024', '-h', '1024', bg_svg, '-o', bg)
        run(IM, bg, '(', cut, '(', '+clone', '-background', 'black', '-shadow', '60x16+0+18', ')',
            '+swap', '-background', 'none', '-layers', 'merge', '+repage', ')',
            '-gravity', 'center', '-geometry', gravity_off, '-composite',
            # clip to the squircle so nothing spills outside it
            '(', bg, '-alpha', 'extract', ')', '-compose', 'CopyOpacity', '-composite', full)
        types = [('icp4',16),('icp5',32),('ic11',32),('icp6',64),('ic12',64),('ic07',128),
                 ('ic08',256),('ic13',256),('ic09',512),('ic14',512),('ic10',1024)]
        body = b''
        for tag, s in types:
            png = os.path.join(t, f'{s}.png')
            if not os.path.exists(png):
                run(IM, full, '-filter', 'Lanczos', '-resize', f'{s}x{s}', png)
            d = open(png, 'rb').read()
            body += tag.encode() + struct.pack('>I', len(d) + 8) + d
        out = os.path.join(ICON, 'AppIcon.icns' if default else 'AppIcon.local.icns')
        open(out, 'wb').write(b'icns' + struct.pack('>I', len(body) + 8) + body)
        run(IM, full, '-resize', '512x512', os.path.join(ICON, 'AppIcon-preview.png' if default else 'AppIcon.local-preview.png'))
    print('wrote', os.path.normpath(out), '- run make (and sudo make install) to use it')

main()
