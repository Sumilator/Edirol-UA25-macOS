#!/usr/bin/env python3
"""Rebuild app/icon/AppIcon-drawn.icns (the original drawn icon) from app/icon/AppIcon.svg.
The default AppIcon.icns is made from the photo: scripts/make_photo_icon.py app/icon/ua25-front.png --title-art --default
Needs rsvg-convert (brew install librsvg). Works on macOS or Linux, no iconutil needed."""
import os, struct, subprocess, tempfile
here = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'app', 'icon')
svg, out = os.path.join(here, 'AppIcon.svg'), os.path.join(here, 'AppIcon-drawn.icns')
types = [('icp4',16),('icp5',32),('ic11',32),('icp6',64),('ic12',64),('ic07',128),
         ('ic08',256),('ic13',256),('ic09',512),('ic14',512),('ic10',1024)]
with tempfile.TemporaryDirectory() as t:
    body = b''
    for tag, s in types:
        png = os.path.join(t, f'{s}.png')
        if not os.path.exists(png):
            subprocess.run(['rsvg-convert', '-w', str(s), '-h', str(s), svg, '-o', png], check=True)
        d = open(png, 'rb').read()
        body += tag.encode() + struct.pack('>I', len(d) + 8) + d
open(out, 'wb').write(b'icns' + struct.pack('>I', len(body) + 8) + body)
print('wrote', out)
