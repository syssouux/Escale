"""Icône d'Escale Tempo : soleil couchant sur la mer, dont le reflet est un égaliseur audio.

Génère toutes les tailles iOS (AppIcon, sans transparence) et Android (icône adaptative :
fond, premier plan, monochrome pour les icônes à thème, plus les anciennes icônes).

    pip install cairocffi pillow
    python tools/icone.py            # depuis la racine du dépôt
"""
import math
import os
import sys

import cairocffi as cairo
from PIL import Image, ImageDraw

RACINE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(RACINE, 'app')

HORIZON = 0.60          # hauteur de l'horizon (fraction du côté)
SOLEIL = 0.21           # rayon du soleil
BARRES = [0.08, 0.15, 0.23, 0.27, 0.20, 0.13, 0.07]   # reflet : longueur des barres
LARGEUR, ECART = 0.046, 0.024


def couleur(h, a=1.0):
    h = h.lstrip('#')
    return int(h[0:2], 16) / 255, int(h[2:4], 16) / 255, int(h[4:6], 16) / 255, a


class Vue:
    """Coordonnées du dessin (carré unité) → pixels. Le carré unité occupe [o, o + k]."""

    def __init__(self, o, k):
        self.o, self.k = o, k

    def x(self, u):
        return self.o + u * self.k

    def l(self, u):
        return u * self.k


def degrade(v, y0, y1, arrets):
    g = cairo.LinearGradient(0, v.x(y0), 0, v.x(y1))
    for pos, c in arrets:
        g.add_color_stop_rgba(pos, *couleur(c))
    return g


def fond(ctx, v, taille):
    hy = v.x(HORIZON)
    ctx.rectangle(0, 0, taille, hy)
    ctx.set_source(degrade(v, 0, HORIZON, [(0, '#1A2466'), (0.55, '#8A3E86'), (1, '#FF8A5B')]))
    ctx.fill()
    ctx.rectangle(0, hy, taille, taille - hy)
    ctx.set_source(degrade(v, HORIZON, 1, [(0, '#1B2B6E'), (1, '#0C1538')]))
    ctx.fill()


def motif(ctx, v, mono=False):
    """Soleil (au-dessus de l'horizon) et reflet en barres d'égaliseur."""
    hy = v.x(HORIZON)
    ctx.save()
    ctx.rectangle(0, 0, v.x(1) + v.o, hy)
    ctx.clip()
    ctx.arc(v.x(0.5), hy, v.l(SOLEIL), 0, 2 * math.pi)
    if mono:
        ctx.set_source_rgb(1, 1, 1)
    else:
        ctx.set_source(degrade(v, HORIZON - SOLEIL, HORIZON, [(0, '#FFE38F'), (1, '#FFB04A')]))
    ctx.fill()
    ctx.restore()
    x0 = 0.5 - (len(BARRES) * LARGEUR + (len(BARRES) - 1) * ECART) / 2
    ctx.set_line_cap(cairo.LINE_CAP_ROUND)
    ctx.set_line_width(v.l(LARGEUR))
    for i, h in enumerate(BARRES):
        x = v.x(x0 + i * (LARGEUR + ECART) + LARGEUR / 2)
        haut = HORIZON + 0.045 + LARGEUR / 2
        ctx.move_to(x, v.x(haut))
        ctx.line_to(x, v.x(haut + h))
    if mono:
        ctx.set_source_rgb(1, 1, 1)
    else:
        ctx.set_source(degrade(v, HORIZON, HORIZON + 0.35, [(0, '#FFD36E'), (1, '#FF7A4D')]))
    ctx.stroke()


def rendu(taille, couches, vue):
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, taille, taille)
    ctx = cairo.Context(surf)
    ctx.set_antialias(cairo.ANTIALIAS_BEST)
    if 'fond' in couches:
        fond(ctx, vue, taille)
    if 'motif' in couches:
        motif(ctx, vue)
    if 'mono' in couches:
        motif(ctx, vue, mono=True)
    surf.flush()
    im = Image.frombuffer('RGBA', (taille, taille), bytes(surf.get_data()), 'raw', 'BGRA', 0, 1)
    return im.copy()


def complet(taille):
    """Icône pleine (iOS, anciennes icônes Android), dessinée à 4× puis réduite."""
    grand = taille * 4 if taille < 512 else taille
    im = rendu(grand, ('fond', 'motif'), Vue(0, grand))
    return im.resize((taille, taille), Image.LANCZOS) if grand != taille else im


def adaptative(taille, couches):
    """Couche d'icône adaptative Android : 108 dp, dont les 72 dp centraux sont visibles."""
    grand = taille * 4
    k = grand * 72 / 108
    im = rendu(grand, couches, Vue((grand - k) / 2, k))
    return im.resize((taille, taille), Image.LANCZOS)


def arrondi(im):
    s = im.size[0]
    m = Image.new('L', (s * 4, s * 4), 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, s * 4 - 1, s * 4 - 1], radius=int(s * 4 * 0.2237), fill=255)
    out = im.copy()
    out.putalpha(m.resize((s, s), Image.LANCZOS))
    return out


def main():
    # iOS : toutes les tailles listées par Contents.json, sans canal alpha
    import json
    ios = os.path.join(APP, 'ios/Runner/Assets.xcassets/AppIcon.appiconset')
    for img in json.load(open(os.path.join(ios, 'Contents.json')))['images']:
        cote = round(float(img['size'].split('x')[0]) * int(img['scale'][:-1]))
        complet(cote).convert('RGB').save(os.path.join(ios, img['filename']))

    # Android : icône adaptative (API 26+) et anciennes icônes
    res = os.path.join(APP, 'android/app/src/main/res')
    densites = {'mdpi': 1, 'hdpi': 1.5, 'xhdpi': 2, 'xxhdpi': 3, 'xxxhdpi': 4}
    for nom, f in densites.items():
        d = os.path.join(res, f'mipmap-{nom}')
        os.makedirs(d, exist_ok=True)
        arrondi(complet(round(48 * f))).save(os.path.join(d, 'ic_launcher.png'))
        c = round(108 * f)
        adaptative(c, ('fond',)).convert('RGB').save(os.path.join(d, 'ic_launcher_background.png'))
        adaptative(c, ('motif',)).save(os.path.join(d, 'ic_launcher_foreground.png'))
        adaptative(c, ('mono',)).save(os.path.join(d, 'ic_launcher_monochrome.png'))
    xml = os.path.join(res, 'mipmap-anydpi-v26')
    os.makedirs(xml, exist_ok=True)
    with open(os.path.join(xml, 'ic_launcher.xml'), 'w') as f:
        f.write('''<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@mipmap/ic_launcher_background" />
    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
    <monochrome android:drawable="@mipmap/ic_launcher_monochrome" />
</adaptive-icon>
''')

    # boutiques : 1024 (App Store) et 512 (Play Store)
    sortie = os.path.join(RACINE, 'tools', 'icone')
    os.makedirs(sortie, exist_ok=True)
    complet(1024).convert('RGB').save(os.path.join(sortie, 'escale_1024.png'))
    complet(512).convert('RGB').save(os.path.join(sortie, 'escale_512_play.png'))
    print('icônes générées')


if __name__ == '__main__':
    sys.exit(main())
