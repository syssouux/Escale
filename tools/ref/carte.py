"""
Carte d'itinéraire animée, sans navigateur : remplace folium + selenium + Firefox + geckodriver.
Tuiles « slippy map » téléchargées avec urllib (et mises en cache), tracé dessiné avec Pillow.
"""
import math
import urllib.request
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

TILE = 256
OSM = "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
UA = "Escale/1.0 (script perso, usage occasionnel)"   # exigé par la politique OSM
CACHE = Path.home() / ".cache" / "montage_tiles"


def load_font(path, size):
    """Police demandée, sinon une grasse courante (Linux, Windows, macOS), sinon celle de Pillow."""
    for f in (path, "DejaVuSans-Bold.ttf", "arialbd.ttf", "Arial Bold.ttf", "Arial.ttf"):
        try:
            return ImageFont.truetype(f, size)
        except Exception:
            pass
    try:
        return ImageFont.load_default(size)
    except TypeError:                                   # Pillow < 10.1
        return ImageFont.load_default()


def world_px(lat, lon, z):
    """Web Mercator → pixels « monde » au zoom z."""
    n = TILE * 2 ** z
    lat = np.radians(np.clip(lat, -85.0511, 85.0511))
    return (np.asarray(lon) + 180) / 360 * n, (1 - np.arcsinh(np.tan(lat)) / np.pi) / 2 * n


def choose_zoom(lat, lon, W, H, fill=0.75, zmax=16):
    for z in range(zmax, 0, -1):
        x, y = world_px(lat, lon, z)
        if np.ptp(x) <= W * fill and np.ptp(y) <= H * fill:
            return z
    return 1


def get_tile(z, x, y, url):
    x %= 2 ** z
    f = CACHE / url.split("//")[-1].split("/")[0] / f"{z}/{x}/{y}.png"
    if not f.exists():
        req = urllib.request.Request(url.format(z=z, x=x, y=y), headers={"User-Agent": UA})
        data = urllib.request.urlopen(req, timeout=10).read()
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_bytes(data)
    return Image.open(f).convert("RGB")


def base_map(x0, y0, z, W, H, url):
    img, got = Image.new("RGB", (W, H), (34, 38, 46)), 0
    for ty in range(y0 // TILE, (y0 + H) // TILE + 1):
        if not 0 <= ty < 2 ** z:
            continue
        for tx in range(x0 // TILE, (x0 + W) // TILE + 1):
            try:
                img.paste(get_tile(z, tx, ty, url), (tx * TILE - x0, ty * TILE - y0))
                got += 1
            except Exception:
                pass                                   # hors ligne : fond uni, tracé quand même
    return img, got > 0


def haversine_km(lat, lon):
    la, lo = np.radians(lat), np.radians(lon)
    a = np.sin(np.diff(la) / 2) ** 2 + np.cos(la[:-1]) * np.cos(la[1:]) * np.sin(np.diff(lo) / 2) ** 2
    return 6371 * 2 * np.arcsin(np.sqrt(a))


def _km(a, b):
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
    return 12742 * math.asin(math.sqrt(min(1.0, h)))


def drop_jumps(items, max_km):
    """Ignore les points à plus de max_km du point précédent du parcours.
    Chaque point rejoint le groupe le plus récent dont le dernier point est à moins de max_km,
    sinon il ouvre un nouveau groupe ; on garde le groupe qui compte le plus de médias.
    Ainsi un point aberrant isolé (même le tout premier, ou au milieu d'une trace GoPro) est
    ignoré, sans que tout le voyage qui suit soit perdu."""
    if not items or not max_km or max_km <= 0:
        return items, 0, 0
    groups = []                                         # [dernier point, indices], le plus récent en fin
    for i, it in enumerate(items):
        for g in reversed(groups):
            if _km(g[0], it) <= max_km:
                g[0] = it
                g[1].append(i)
                groups.remove(g)
                groups.append(g)
                break
        else:
            groups.append([it, [i]])
    weight = lambda g: (sum(items[i][2] == "pin" for i in g[1]), len(g[1]))
    keep = set(max(groups, key=weight)[1])
    pins = sum(it[2] == "pin" and i not in keep for i, it in enumerate(items))
    trk = sum(it[2] == "trk" and i not in keep for i, it in enumerate(items))
    return [it for i, it in enumerate(items) if i in keep], pins, trk


def frames(items, n, W, H, fps, url=OSM, attribution="© OpenStreetMap contributors",
           font="DejaVuSans-Bold.ttf", reveal=0.6):
    """
    items : [(lat, lon, kind, seg)] trié chronologiquement ; kind = "pin" (photo/vidéo localisée)
    ou "trk" (échantillon GPS GoPro, seg = identifiant de la trace).
    Génère n images : le tracé se dessine sur `reveal` × la durée, puis la carte complète reste
    affichée le temps restant.
    """
    lat = np.array([i[0] for i in items], float)
    lon = np.array([i[1] for i in items], float)
    kind = [i[2] for i in items]
    seg = [i[3] for i in items]
    prv, nxt, last = [None] * len(seg), [None] * len(seg), None
    for i in range(len(seg)):
        prv[i], last = last, seg[i] if kind[i] == "trk" else last
    last = None
    for i in range(len(seg) - 1, -1, -1):
        nxt[i], last = last, seg[i] if kind[i] == "trk" else last
    for i in range(len(seg)):                           # photo prise pendant une trace GoPro :
        if kind[i] == "pin" and prv[i] is not None and prv[i] == nxt[i]:
            seg[i] = prv[i]                             # elle hérite de la trace (pas de coupure)
    z = choose_zoom(lat, lon, W, H)
    x, y = world_px(lat, lon, z)
    x0 = int(np.floor((x.min() + x.max()) / 2 - W / 2))
    y0 = int(np.floor((y.min() + y.max()) / 2 - H / 2))
    base, online = base_map(x0, y0, z, W, H, url)

    # distance réelle parcourue = somme sur les traces GPS uniquement
    same = np.array([seg[i] is not None and seg[i] == seg[i + 1] for i in range(len(seg) - 1)], bool)
    km = haversine_km(lat, lon)[same].sum() if len(lat) > 1 else 0.0

    d = ImageDraw.Draw(base, "RGBA")
    if online:
        f = load_font(font, max(10, H // 70))
        bb = d.textbbox((W - 8, H - 6), attribution, font=f, anchor="rd")
        d.rectangle((bb[0] - 6, bb[1] - 4, W, H), fill=(255, 255, 255, 190))
        d.text((W - 8, H - 6), attribution, font=f, fill=(40, 40, 40), anchor="rd")
    if km >= 1:
        f = load_font(font, H // 16)
        d.text((W * 0.05 + 3, H * 0.92 + 3), f"{km:.0f} km", font=f, fill=(0, 0, 0, 150), anchor="ls")
        d.text((W * 0.05, H * 0.92), f"{km:.0f} km", font=f, fill="white", anchor="ls")

    # sommets en coordonnées écran, décimés à ~1.5 px (une trace GoPro = 18 pts/s)
    sx, sy = x - x0, y - y0
    keep = [0]
    for i in range(1, len(items)):
        if kind[i] == "pin" or seg[i] != seg[keep[-1]] or \
                np.hypot(sx[i] - sx[keep[-1]], sy[i] - sy[keep[-1]]) >= 1.5:
            keep.append(i)
    P = np.column_stack([sx[keep], sy[keep]])
    K = [kind[i] for i in keep]
    G = [seg[i] for i in keep]
    on_track = [G[i] is not None and G[i] == G[i + 1] for i in range(len(P) - 1)]
    L = np.concatenate([[0], np.cumsum(np.hypot(*np.diff(P, axis=0).T))]) if len(P) > 1 else np.zeros(1)

    S = 2                                               # sur-échantillonnage → traits anti-aliasés
    layers = [Image.new("RGBA", (W * S, H * S)) for _ in range(3)]   # halo, trait, épingles
    dh, dl, dp = (ImageDraw.Draw(im) for im in layers)
    RED, BLUE = (225, 55, 30, 255), (0, 115, 190, 255)

    def pin(i):
        r = 8 * S
        dp.ellipse((P[i, 0] * S - r, P[i, 1] * S - r, P[i, 0] * S + r, P[i, 1] * S + r),
                   fill=BLUE, outline="white", width=3 * S)

    def stroke(i0, i1):                                 # sommets i0..i1, regroupés par style
        a = i0
        while a < i1:
            b = a + 1
            while b < i1 and on_track[b] == on_track[a]:
                b += 1
            pts = [tuple(p) for p in P[a:b + 1] * S]
            wl, wh = (6, 11) if on_track[a] else (2, 5)
            dh.line(pts, fill=(255, 255, 255, 200), width=wh * S, joint="curve")
            dl.line(pts, fill=RED if on_track[a] else (225, 55, 30, 170), width=wl * S, joint="curve")
            for q, w, im in ((pts[0], wh, dh), (pts[0], wl, dl)):   # raccord entre lots
                im.ellipse((q[0] - w * S / 2, q[1] - w * S / 2, q[0] + w * S / 2, q[1] + w * S / 2),
                           fill=(255, 255, 255, 200) if im is dh else RED if on_track[a] else (225, 55, 30, 170))
            a = b

    if K[0] == "pin":
        pin(0)
    drawn, cur, dirty = 0, None, True
    for f in range(n):
        u = min(1.0, f / max(1.0, (n - 1) * reveal))
        target = (u * u * (3 - 2 * u)) * L[-1]          # départ et arrivée en douceur
        new = drawn
        while new + 1 < len(P) and L[new + 1] <= target:
            new += 1
        if new > drawn:
            stroke(drawn, new)
            for i in range(drawn + 1, new + 1):
                if K[i] == "pin":
                    pin(i)
            drawn, dirty = new, True
        if dirty:
            cur = base.convert("RGBA")
            for im in layers:
                cur.alpha_composite(im.reduce(S))
            cur, dirty = cur.convert("RGB"), False
        frame = cur.copy()
        fd = ImageDraw.Draw(frame)
        head = P[drawn]
        if drawn + 1 < len(P) and L[drawn + 1] > L[drawn]:   # bout du trait en cours
            t = (target - L[drawn]) / (L[drawn + 1] - L[drawn])
            head = P[drawn] + t * (P[drawn + 1] - P[drawn])
            fd.line([tuple(P[drawn]), tuple(head)], fill=RED[:3], width=6 if on_track[drawn] else 2)
        if u < 1:
            fd.ellipse((head[0] - 9, head[1] - 9, head[0] + 9, head[1] + 9),
                       fill="white", outline=RED[:3], width=4)
        yield frame
