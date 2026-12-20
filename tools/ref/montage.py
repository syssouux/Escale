#!/usr/bin/env python3
"""
Montage photo/vidéo calé sur le tempo d'une musique.
Dépendances : numpy, Pillow, et les binaires ffmpeg/ffprobe dans le PATH.
Modules locaux : gopro.py (télémétrie GPMF), carte.py (carte d'itinéraire animée).

    python montage.py DOSSIER musique.flac [--selection DOSSIER_TRI] [-o sortie.mp4] [--hud]
"""
import argparse, datetime as dt, json, re, subprocess, tempfile
from dataclasses import dataclass
from pathlib import Path

import carte
import gopro

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont, ImageOps

PIC = {".jpg", ".jpeg", ".png"}
VID = {".mp4", ".mov", ".m4v", ".avi"}
MOIS = ["Janvier", "Février", "Mars", "Avril", "Mai", "Juin", "Juillet",
        "Août", "Septembre", "Octobre", "Novembre", "Décembre"]
SR, NFFT, HOP = 22050, 2048, 512


def run(cmd):
    return subprocess.run(cmd, capture_output=True, check=True).stdout


# ───────────────────────── 1. Analyse audio (remplace audioowl) ─────────────────────────
def load_audio(path):
    raw = run(["ffmpeg", "-v", "error", "-i", str(path), "-ac", "1", "-ar", str(SR),
               "-f", "f32le", "-"])
    return np.frombuffer(raw, np.float32)


def onset_envelope(y):
    """Flux spectral sur ~40 bandes log : pic à chaque attaque (kick, snare...)."""
    frames = np.lib.stride_tricks.sliding_window_view(y, NFFT)[::HOP]
    S = np.abs(np.fft.rfft(frames * np.hanning(NFFT), axis=1))
    freqs = np.fft.rfftfreq(NFFT, 1 / SR)
    edges = np.unique(np.searchsorted(freqs, np.geomspace(30, 8000, 41)))
    B = np.add.reduceat(S, edges, axis=1)[:, :-1]
    L = np.log1p(100 * B / (B.max() + 1e-12))
    flux = np.maximum(0, np.diff(L, axis=0)).sum(axis=1)
    k = int(0.4 * SR / HOP) | 1                       # retrait de la moyenne locale (~0.4 s)
    flux = np.maximum(0, flux - np.convolve(flux, np.ones(k) / k, "same"))
    flux /= flux.std() + 1e-12
    t = (np.arange(len(flux)) + 1) * HOP / SR + NFFT / 2 / SR   # instant de chaque trame
    return flux, t


def beat_period(env, prior_bpm=120.0):
    """Autocorrélation (par FFT) pondérée par un a priori log-gaussien autour de 120 BPM."""
    n = len(env)
    x = env - env.mean()
    ac = np.fft.irfft(np.abs(np.fft.rfft(x, 2 * n)) ** 2)[:n]
    fr = SR / HOP
    with np.errstate(divide="ignore"):
        bpm = 60 * fr / np.arange(n)
        w = np.exp(-0.5 * np.log2(bpm / prior_bpm) ** 2)
    w[(bpm < 40) | (bpm > 220)] = 0
    k = int(np.argmax(ac * w))
    a, b, c = ac[k - 1:k + 2]                          # raffinement parabolique sub-trame
    return k + 0.5 * (a - c) / (a - 2 * b + c)


def track_beats(env, period, tightness=100.0):
    """Programmation dynamique (Ellis 2007) : battements = pics d'onset espacés ~ régulièrement."""
    offs = np.arange(-int(round(2 * period)), -int(round(period / 2)) + 1)
    pen = -tightness * np.log(-offs / period) ** 2
    score, back = env.astype(float).copy(), np.full(len(env), -1)
    for i in range(len(env)):
        prev = i + offs
        ok = prev >= 0
        if ok.any():
            cand = score[prev[ok]] + pen[ok]
            j = int(np.argmax(cand))
            if cand[j] > 0:                             # sinon : début d'une nouvelle chaîne
                score[i] += cand[j]
                back[i] = prev[ok][j]
    i = len(env) - int(period) + int(np.argmax(score[-int(period):]))
    beats = []
    while i >= 0:
        beats.append(i)
        i = back[i]
    return np.array(beats[::-1])


def analyse_music(path):
    y = load_audio(path)
    env, t = onset_envelope(y)
    period = beat_period(env)
    idx = track_beats(env, period)
    smooth = np.convolve(env, np.ones(5) / 5, "same")
    strength = smooth[idx]
    good = np.flatnonzero(strength > 0.3 * np.median(strength))   # vire les temps extrapolés
    idx, strength = idx[good[0]:good[-1] + 1], strength[good[0]:good[-1] + 1]  # dans le silence
    a, b, c = (env[np.clip(idx + o, 0, len(env) - 1)] for o in (-1, 0, 1))
    den = a - 2 * b + c
    frac = np.where(den < 0, 0.5 * (a - c) / np.where(den < 0, den, -1), 0)  # pic sub-trame
    times = t[idx] + np.clip(frac, -0.5, 0.5) * HOP / SR
    c2 = np.concatenate([[0.0], np.cumsum(y.astype(np.float64) ** 2)])   # sonie entre deux temps
    e = np.clip(np.round(np.append(times, len(y) / SR) * SR).astype(int), 0, len(y))
    loud = 10 * np.log10((c2[e[1:]] - c2[e[:-1]]) / np.maximum(np.diff(e), 1) + 1e-12)
    return times, strength, loud, period * HOP / SR, len(y) / SR


# ───────────────────────── 2. Découpage : rythme selon l'énergie ─────────────────────────
def music_grid(beats, strength, loud, period_s, min_shot, min_fast):
    """Blocs de 2 mesures classés calme / normal / intense selon leur sonie (dB, écart robuste
    à la médiane) → cadence de coupe 2×, 1× ou ½× la cadence de base. Cadences en puissances
    de 2 de temps, alignées sur le temps fort : elles s'emboîtent, les coupes restent sur la mesure."""
    def k_for(d):                                      # plus petite puissance de 2 de temps ≥ d
        k = 1
        while k * period_s < d:
            k *= 2
        return k
    k_mid = k_for(min_shot)
    K = 2 * k_mid                                      # bloc = cadence calme
    phase = max(range(K), key=lambda p: strength[p::K].mean())   # ≈ temps fort de la phrase
    blk = (np.arange(len(beats)) - phase) // K
    ids = np.unique(blk)
    E = np.array([loud[blk == b].mean() for b in ids])
    z = (E - np.median(E)) / max(1.4826 * np.median(np.abs(E - np.median(E))), 1.5)
    lvl = np.where(z < -1, 2.0, np.where(z > 1, min(k_for(min_fast), k_mid) / k_mid, 1.0))
    kb = dict(zip(ids, (lvl * k_mid).astype(int)))
    names = {2 * k_mid: "calme", k_mid: "normal"}
    stats = {}
    for b in ids:
        stats[names.get(kb[b], "intense")] = stats.get(names.get(kb[b], "intense"), 0) + 1
    return dict(beats=beats, strength=strength, phase=phase, K=K, blk=blk, kb=kb,
                eb=dict(zip(ids, E)), stats=stats, bpm=60 / period_s)


def map_start(g, T, map_dur):
    """Début du plan carte : dernier début de bloc (phrase de 2 mesures) laissant ≥ map_dur."""
    d = min(map_dur, 0.45 * T)
    i = np.arange(len(g["beats"]))
    starts = g["beats"][((i - g["phase"]) % g["K"] == 0) & (g["beats"] <= T - d)]
    return float(starts[-1]) if len(starts) else T - d


def cut_mask(g, shift, t_end, min_shot):
    """Coupes candidates à une cadence donnée : shift = 0 base, +1 deux fois plus lente,
    −1 deux fois plus rapide. Pas de coupe avant 2,5 s (titre lisible)."""
    b, kb = g["beats"], g["kb"]
    step = (lambda k: k << shift) if shift >= 0 else (lambda k: max(1, k >> -shift))
    ok = (b >= max(min_shot, 2.5)) & (b < t_end - (0.05 if t_end < b[-1] else 0.5 * min_shot))
    return ok & np.array([(i - g["phase"]) % step(kb[bk]) == 0 for i, bk in enumerate(g["blk"])])


def fit_cuts(g, target, t_end, min_shot):
    """Coupes donnant exactement `target` plans sur [0, t_end].
    Trop de plans : cadence 2× plus lente par endroits, d'abord dans les blocs calmes.
    Pas assez : cadence jusqu'à 2× plus rapide (durées ×0,5 au plus), en divisant d'abord
    les plans les plus longs."""
    eb, blk, kb, st = g["eb"], g["blk"], g["kb"], g["strength"]
    cut = cut_mask(g, 0, t_end, min_shot)
    n = int(cut.sum()) + 1
    if n < target:
        cand = np.flatnonzero(cut_mask(g, -1, t_end, min_shot) & ~cut)
        order = sorted(cand, key=lambda i: (-kb[blk[i]], eb[blk[i]], -st[i]))
        cut[order[:target - n]] = True
    sh = 0
    while cut.sum() + 1 > target and sh < 6:           # cadence 2× plus lente, en restant sur
        nxt = cut_mask(g, sh + 1, t_end, min_shot)     # la grille, blocs calmes d'abord
        cand = np.flatnonzero(cut & ~nxt)
        excess = int(cut.sum()) + 1 - target
        if excess <= len(cand):
            cut[sorted(cand, key=lambda i: (eb[blk[i]], st[i]))[:excess]] = False
            break
        cut, sh = nxt, sh + 1
    while cut.sum() + 1 > target and cut.any():        # garde-fou : coupes sur temps faibles
        idx = np.flatnonzero(cut)
        cut[idx[np.argmin(st[idx])]] = False
    return np.concatenate([[0.0], g["beats"][cut], [t_end]])


# ───────────────────────── 3. Médias : dates, GPS, télémétrie ─────────────────────────
@dataclass(eq=False)
class Media:
    path: Path
    ts: float                                           # instant POSIX (tri chronologique)
    video: bool = False
    duration: float = 0.0
    fps: float = 30.0
    gps: tuple | None = None                            # (lat, lon)
    tel: gopro.Telemetry | None = None
    sharp: float = 0.0                                  # netteté (photos)
    dhash: int = 0                                      # empreinte perceptuelle 64 bits (photos)
    dated: bool = False                                 # date lue dans le fichier (pas sa date système)
    selected: bool = False                              # vient du dossier de pré-tri

    @property
    def date(self):
        return dt.datetime.fromtimestamp(self.ts)


def exif_gps(g):
    """IFD GPS EXIF → (lat, lon) décimaux."""
    try:
        dms = lambda v: sum(float(x) / 60 ** i for i, x in enumerate(v))
        lat = dms(g[2]) * (-1 if g.get(1) == "S" else 1)
        lon = dms(g[4]) * (-1 if g.get(3) == "W" else 1)
        return (lat, lon) if abs(lat) + abs(lon) > 1e-6 else None
    except Exception:
        return None


def iso6709(s):
    """'+45.8992+006.1294+447.000/' (iPhone, Android) → (lat, lon)."""
    m = re.match(r"\s*([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)", s or "")
    return (float(m.group(1)), float(m.group(2))) if m else None


def photo_media(p):
    ts, gps, dated = p.stat().st_mtime, None, False
    try:
        ex = Image.open(p).getexif()
    except Exception:
        return Media(p, ts)
    try:
        e = ex.get_ifd(0x8769)
        s = e.get(36867) or ex.get(306)                # DateTimeOriginal, sinon DateTime
        d = dt.datetime.strptime(s, "%Y:%m:%d %H:%M:%S")
        if e.get(0x9011):                              # OffsetTimeOriginal (« +02:00 ») si présent
            d = d.replace(tzinfo=dt.datetime.strptime(e[0x9011], "%z").tzinfo)
        ts, dated = d.timestamp(), True                # sinon : heure locale du PC
    except Exception:
        pass
    try:
        gps = exif_gps(ex.get_ifd(0x8825))
    except Exception:
        pass
    return Media(p, ts, gps=gps, dated=dated)


def photo_quality(path):
    """Netteté = 90e centile de la variance du laplacien sur une grille 4×4 (un sujet net sur
    fond flou reste « net ») ; dHash 64 bits pour repérer rafales et quasi-doublons."""
    im = Image.open(path)
    im.draft("L", (512, 512))                          # JPEG : décodage direct à échelle réduite
    im = ImageOps.exif_transpose(im).convert("L")
    im.thumbnail((512, 512))
    a = np.asarray(im, np.float32)
    lap = 4 * a[1:-1, 1:-1] - a[:-2, 1:-1] - a[2:, 1:-1] - a[1:-1, :-2] - a[1:-1, 2:]
    th, tw = lap.shape[0] // 4, lap.shape[1] // 4
    sharp = float(np.percentile(lap[:4 * th, :4 * tw].reshape(4, th, 4, tw).var(axis=(1, 3)), 90))
    d = np.asarray(im.resize((9, 8), Image.BILINEAR), np.int16)
    return sharp, int.from_bytes(np.packbits(d[:, 1:] > d[:, :-1]).tobytes(), "big")


def cull_photos(media, dup_bits=10, dup_window=300, blur_ratio=0.3):
    """Rafales / quasi-doublons (proches dans le temps ET visuellement) : on garde la plus nette.
    Puis on écarte les photos nettement plus floues que la médiane du lot."""
    photos = [m for m in media if not m.video]
    drop, groups, cur = set(), [], []
    for m in photos:
        if cur and m.ts - cur[-1].ts <= dup_window and (m.dhash ^ cur[-1].dhash).bit_count() <= dup_bits:
            cur.append(m)
        else:
            cur = [m]
            groups.append(cur)
    for g in groups:
        best = max(g, key=lambda m: m.sharp)
        drop |= {m for m in g if m is not best}
    n_dup = len(drop)
    rest = [m for m in photos if m not in drop]
    if len(rest) >= 3:
        med = np.median([m.sharp for m in rest])
        drop |= {m for m in rest if m.sharp < blur_ratio * med}
    return [m for m in media if m not in drop], n_dup, len(drop) - n_dup


def worse(a, b):
    """Lequel sacrifier quand il faut élaguer : une photo plutôt qu'une vidéo, sinon la moins nette
    (photos) ou la plus courte (vidéos)."""
    if a.video != b.video:
        return b if a.video else a
    if a.video:
        return a if a.duration < b.duration else b
    return a if a.sharp < b.sharp else b


def video_media(p):
    j = json.loads(run(["ffprobe", "-v", "error", "-show_entries",
                        "stream=index,codec_type,codec_tag_string,r_frame_rate:format=duration:format_tags",
                        "-of", "json", str(p)]))
    vs = next(s for s in j["streams"] if s.get("codec_type") == "video")
    num, den = vs["r_frame_rate"].split("/")
    tags = {k.lower(): v for k, v in j["format"].get("tags", {}).items()}
    m = Media(p, p.stat().st_mtime, True, float(j["format"]["duration"]), float(num) / float(den))
    gi = gopro.gpmd_stream(j["streams"])
    if gi is not None:
        try:
            m.tel = gopro.read(p, gi)
        except Exception as e:
            print(f"  télémétrie illisible ({p.name}) : {e}")
    ct = tags.get("creation_time")
    m.dated = bool(ct) or (m.tel is not None and m.tel.utc0 is not None)
    if m.tel is not None and m.tel.utc0 is not None:
        m.ts = m.tel.utc0                              # heure GPS : la plus fiable
    elif ct and gi is not None:                        # GoPro sans fix : creation_time est en
        m.ts = dt.datetime.fromisoformat(ct[:19]).timestamp()   # heure locale malgré le « Z »
    elif ct:
        m.ts = dt.datetime.fromisoformat(ct.replace("Z", "+00:00")).timestamp()
    if m.tel is not None and len(m.tel.gps):
        m.gps = tuple(m.tel.gps[0, 1:3])
    else:
        m.gps = iso6709(tags.get("com.apple.quicktime.location.iso6709") or tags.get("location")
                        or tags.get("location-eng"))
    return m


def list_media(folder):
    return {p.resolve(): p for p in sorted(Path(folder).rglob("*")) if p.suffix.lower() in PIC | VID}


def collect(folder, selection=None):
    """→ (médias candidats au montage, tous les médias pour la carte), triés chronologiquement.
    Avec un dossier de pré-tri : le montage puise dans ce dossier (ses vidéos s'il en contient,
    sinon celles du dossier principal) ; la carte utilise tout, dossier principal compris."""
    main = list_media(folder)
    sel = list_media(selection) if selection else {}
    cache = {}

    def load(r, p):
        if r not in cache:
            cache[r] = video_media(p) if p.suffix.lower() in VID else photo_media(p)
        return cache[r]

    everything = [load(r, p) for r, p in {**main, **sel}.items()]
    if not selection:
        pool = everything
    else:
        pool = [load(r, p) for r, p in sel.items()]
        for m in pool:
            m.selected = True
        if not any(m.video for m in pool):
            pool += [load(r, p) for r, p in main.items() if r not in sel and p.suffix.lower() in VID]
        ref = {}                                       # photo exportée sans EXIF (logiciel photo,
        for r, p in main.items():                      # messagerie) : date et GPS repris du fichier
            if r not in sel:                           # de même nom du dossier principal
                ref.setdefault((p.stem.lower(), p.suffix.lower() in VID), load(r, p))
        for m in pool:
            o = ref.get((m.path.stem.lower(), m.video))
            if o is not None:
                if not m.dated and o.dated:
                    m.ts, m.dated = o.ts, True
                if m.gps is None and o.gps:
                    m.gps = o.gps
    by_time = lambda lst: sorted(lst, key=lambda m: m.ts)
    return by_time(pool), by_time(everything)


def ensure_quality(media):
    for m in media:
        if not m.video and not m.sharp:
            try:
                m.sharp, m.dhash = photo_quality(m.path)
            except Exception:
                pass


def has_position(m):
    return bool(m.gps) or (m.tel is not None and len(m.tel.gps) > 0)


def place_key(m):
    """Même prise de vue = même instant et même position (une copie renommée compte une fois)."""
    if m.dated and m.gps:
        return round(m.ts), round(m.gps[0], 4), round(m.gps[1], 4)
    return m.path.name.lower(), round(m.ts)


def map_items(media):
    """Points de la carte, chronologiques : épingles (médias localisés) + traces GPS GoPro."""
    items, seen = [], set()
    for m in media:
        if not has_position(m) or place_key(m) in seen:
            continue
        seen.add(place_key(m))
        if m.tel is not None and len(m.tel.gps):
            g = m.tel.gps
            items.append((m.ts, g[0, 1], g[0, 2], "pin", None))
            items += [(m.ts + t, la, lo, "trk", id(m)) for t, la, lo in g[:, :3]]
        else:
            items.append((m.ts, m.gps[0], m.gps[1], "pin", None))
    items.sort(key=lambda it: it[0])                   # tri stable : l'épingle reste en tête
    return [it[1:] for it in items]


# ───────────────────────── 4. Choix des passages vidéo ─────────────────────────
def shake_profile(path, pfps=5, w=160, h=90):
    """Sans télémétrie : déplacement global par corrélation de phase → secousse = |d²/dt²|."""
    raw = run(["ffmpeg", "-v", "error", "-i", str(path), "-vf",
               f"fps={pfps},scale={w}:{h},format=gray", "-f", "rawvideo", "-"])
    fr = np.frombuffer(raw, np.uint8).reshape(-1, h, w)
    if len(fr) < 4:
        return np.zeros(0)
    win = np.outer(np.hanning(h), np.hanning(w)).astype(np.float32)
    dx, dy, Fp = [], [], None
    for c0 in range(0, len(fr), 256):                  # par blocs pour limiter la RAM
        blk = fr[c0:c0 + 256].astype(np.float32)
        F = np.fft.rfft2((blk - blk.mean((1, 2), keepdims=True)) * win)
        if Fp is not None:
            F = np.concatenate([Fp[None], F])
        R = F[1:] * np.conj(F[:-1])
        c = np.fft.irfft2(R / (np.abs(R) + 1e-9), s=(h, w))
        iy, ix = np.unravel_index(c.reshape(len(c), -1).argmax(1), (h, w))
        dy.append((iy + h // 2) % h - h // 2)
        dx.append((ix + w // 2) % w - w // 2)
        Fp = F[-1]
    dx, dy = np.concatenate(dx).astype(float), np.concatenate(dy).astype(float)
    shake = np.abs(np.diff(dx, 2)) + np.abs(np.diff(dy, 2))
    shake = np.concatenate([shake[:1], shake[:1], shake])     # réaligné sur t = i / pfps
    return np.minimum(shake / (np.median(shake) + 1e-9), 5)


def pick_windows(m, src_len, count, speed_weight=1.0, pfps=5):
    """`count` fenêtres disjointes de durée src_len, les meilleures, dans l'ordre chrono.
    GoPro : coût = secousse gyro − bonus vitesse (instantané). Sinon : analyse d'image."""
    cost = gopro.window_cost(m.tel, m.duration, pfps, speed_weight) if m.tel is not None else None
    if cost is None:
        cost = shake_profile(m.path, pfps)
    L = int(np.ceil(src_len * pfps))
    spread = lambda: list(np.linspace(0, max(0.0, m.duration - src_len - 0.05), count))
    if len(cost) <= L + 2:
        return spread() if count > 1 else [max(0.0, (m.duration - src_len) / 2)]
    cs = np.concatenate([[0], np.cumsum(cost)])
    wc = cs[L:] - cs[:-L]
    wc[:pfps // 2] = np.inf                            # évite la toute première demi-seconde
    starts = []
    for _ in range(count):
        if not np.isfinite(wc).any():
            break
        i = int(np.argmin(wc))
        starts.append(min(i / pfps, m.duration - src_len - 0.05))
        wc[max(0, i - L):i + L] = np.inf
    if len(starts) < count:                            # pas assez de place : réparties régulièrement
        return spread()
    return sorted(starts)


# ───────────────────────── 5. Rendu (remplace ImageMagick + passes ffmpeg) ─────────────────────────
def photo_frames(path, n, W, H):
    """Photo fixe, centrée sur fond flou (remplace BlurIt) : rendue une fois, répétée n fois."""
    im = ImageOps.exif_transpose(Image.open(path)).convert("RGB")
    im = ImageOps.autocontrast(im, cutoff=0.5, preserve_tone=True)
    bg = ImageOps.fit(im, (W // 8, H // 8)).filter(ImageFilter.GaussianBlur(4))
    bg = bg.resize((W, H), Image.BILINEAR)
    fg = ImageOps.contain(im, (W, H), Image.LANCZOS)
    bg.paste(fg, ((W - fg.width) // 2, (H - fg.height) // 2))
    buf = bg.tobytes()
    for _ in range(n):
        yield buf


def video_frames(m, start, n, W, H, FPS, stab_dir=None):
    """Segment vidéo décodé par ffmpeg, mis en page sur fond flou, stabilisé si stab_dir.
    Stabilisation : vidstabdetect puis vidstabtransform sur exactement les mêmes images
    (même -ss, mêmes filtres en amont), avec un zoom fixe par plan (optzoom=1, pas de zoom animé)."""
    slow = min(m.fps / FPS, 4.0) if m.fps > 61 else 1.0   # ralenti pour les vidéos 120/240 fps
    pre = (f"setpts={slow}*PTS," if slow > 1 else "") + \
        f"fps={FPS},scale={W}:{H}:force_original_aspect_ratio=decrease:force_divisible_by=2"
    if stab_dir is not None:
        trf = f"{m.path.stem}_{start:.2f}.trf"         # nom relatif : pas de « C:\ » dans le filtre
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{start:.3f}", "-i", str(m.path.resolve()),
                        "-vf", pre + f",vidstabdetect=result={trf}:shakiness=6:accuracy=15",
                        "-frames:v", str(n), "-f", "null", "-"], cwd=stab_dir, check=True,
                       capture_output=True)
        pre += f",vidstabtransform=input={trf}:smoothing={FPS // 2}:optzoom=1:interpol=bicubic," \
               "unsharp=5:5:0.6:3:3:0.3"
    vf = pre + f",split[a][b];[a]scale={W}:{H}:force_original_aspect_ratio=increase,crop={W}:{H}," \
               f"scale=iw/8:-2,gblur=sigma=4,scale={W}:{H}[bg];[bg][b]overlay=(W-w)/2:(H-h)/2,format=rgb24"
    p = subprocess.Popen(["ffmpeg", "-v", "error", "-ss", f"{start:.3f}", "-i", str(m.path.resolve()),
                          "-vf", vf, "-frames:v", str(n), "-f", "rawvideo", "-"],
                         stdout=subprocess.PIPE, cwd=stab_dir)
    size, last = W * H * 3, None
    for _ in range(n):
        buf = p.stdout.read(size)
        if len(buf) == size:
            last = buf
        yield last if last is not None else bytes(size)   # complète si la vidéo est trop courte
    p.kill()
    p.wait()


def month_range(stamps):
    """« Juin 2020 », « Juillet – Août 2020 » ou « Décembre 2019 – Janvier 2020 ».
    Les dates à plus de 45 jours de la médiane (fichier égaré) sont ignorées."""
    t = np.sort(np.asarray(stamps, float))
    t = t[np.abs(t - np.median(t)) <= 45 * 86400]
    a, b = dt.datetime.fromtimestamp(t[0]), dt.datetime.fromtimestamp(t[-1])
    if (a.year, a.month) == (b.year, b.month):
        return f"{MOIS[a.month - 1]} {a.year}"
    if a.year == b.year:
        return f"{MOIS[a.month - 1]} – {MOIS[b.month - 1]} {a.year}"
    return f"{MOIS[a.month - 1]} {a.year} – {MOIS[b.month - 1]} {b.year}"


def title_layer(W, H, title, subtitle, font):
    """Carton du premier plan : image légèrement assombrie, titre et date (mois année) centrés,
    ombre douce pour rester lisible sur une photo claire. Le titre rétrécit s'il est trop long."""
    def fit(txt, size):
        f = carte.load_font(font, size)
        while size > 12 and f.getlength(txt) > 0.9 * W:
            size = int(size * 0.92)
            f = carte.load_font(font, size)
        return f
    ft, fs = fit(title, H // 7), fit(subtitle, H // 12)
    txt = Image.new("RGBA", (W, H))
    d = ImageDraw.Draw(txt)
    d.text((W / 2, H * 0.44), title, font=ft, fill="white", anchor="mm")
    y = d.textbbox((W / 2, H * 0.44), title, font=ft, anchor="mm")[3] + H * 0.03
    d.text((W / 2, y), subtitle, font=fs, fill=(255, 255, 255, 235), anchor="mt")
    blur = txt.getchannel("A").filter(ImageFilter.GaussianBlur(max(2, H // 180)))
    shadow = Image.new("RGBA", (W, H))
    shadow.putalpha(blur.point(lambda v: min(255, 2 * v)))
    lay = Image.new("RGBA", (W, H), (0, 0, 0, 70))
    lay.alpha_composite(shadow, (max(1, H // 400), max(1, H // 400)))
    lay.alpha_composite(txt)
    return lay


def draw_hud(img, speed_kmh, alt_m, fnt):
    """Incrustation vitesse / altitude issue de la télémétrie GoPro."""
    W, H = img.size
    d = ImageDraw.Draw(img)
    txt = f"{speed_kmh:4.0f} km/h   {alt_m:5.0f} m"
    for dxy, col in (((3, 3), (0, 0, 0)), ((0, 0), (255, 255, 255))):
        d.text((W * 0.95 + dxy[0], H * 0.93 + dxy[1]), txt, font=fnt, fill=col, anchor="rs")


# ───────────────────────── 6. Orchestration ─────────────────────────
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("folder", help="dossier du voyage (tous les médias : sert aussi à la carte)")
    ap.add_argument("music")
    ap.add_argument("-s", "--selection", help="dossier de pré-tri manuel : le montage puise dedans "
                    "(le tri automatique peut encore en retirer) ; si tout ne rentre pas dans la musique, "
                    "les plans sont raccourcis jusqu'à ×0,5 avant d'écarter quoi que ce soit ; "
                    "la carte garde tous les médias du dossier principal")
    ap.add_argument("-o", "--out")
    ap.add_argument("--size", default="1920x1080")
    ap.add_argument("--fps", type=int, default=30)
    ap.add_argument("--min-shot", type=float, default=1.5, help="durée mini d'un plan, passages normaux (s)")
    ap.add_argument("--min-fast", type=float, default=0.6, help="durée mini d'un plan, passages intenses (s)")
    ap.add_argument("--no-cull", action="store_true", help="garde toutes les photos (pas de tri)")
    ap.add_argument("--blur-ratio", type=float, default=0.3, help="floue si netteté < ratio × médiane")
    ap.add_argument("--dup-bits", type=int, default=10, help="seuil dHash (sur 64 bits) des doublons")
    ap.add_argument("--stab", choices=["gopro", "all", "none"], default="gopro", help="stabilisation vidstab")
    ap.add_argument("--max-cuts", type=int, default=4, help="plans max tirés d'une même vidéo")
    ap.add_argument("--video-factor", type=int, default=2,
                    help="un plan vidéo dure N fois un plan photo (sur la grille musicale)")
    ap.add_argument("--speed-weight", type=float, default=1.0,
                    help="GoPro : poids du bonus « moments rapides » dans le choix des passages")
    ap.add_argument("--hud", action="store_true", help="incruste vitesse/altitude sur les plans GoPro")
    ap.add_argument("--no-map", action="store_true")
    ap.add_argument("--map-dur", type=float, default=10.0, help="durée mini du plan carte (s)")
    ap.add_argument("--max-jump", type=float, default=500.0,
                    help="carte : ignore un point à plus de N km du précédent (0 = désactivé)")
    ap.add_argument("--tiles", default=carte.OSM, help="modèle d'URL de tuiles {z}/{x}/{y}")
    ap.add_argument("--attribution", default="© OpenStreetMap contributors")
    ap.add_argument("--font", default="DejaVuSans-Bold.ttf")
    a = ap.parse_args()
    W, H = map(int, a.size.lower().split("x"))

    media, everything = collect(a.folder, a.selection)
    if a.selection:
        n_sel = sum(m.selected for m in media)
        print(f"pré-tri : {n_sel} médias sélectionnés"
              + (f" + {len(media) - n_sel} vidéo(s) du dossier principal" if len(media) > n_sel else ""))
    items = []
    if not a.no_map:                                   # carte : tous les médias, avant tout tri
        loc = {place_key(m) for m in everything if has_position(m)}
        out_sel = loc - {place_key(m) for m in everything if m.selected and has_position(m)}
        items, far_pins, far_pts = carte.drop_jumps(map_items(everything), a.max_jump)
        n_tel = sum(m.tel is not None and len(m.tel.gps) > 0 for m in everything)
        print(f"carte : {len(everything)} fichiers du voyage, {len(loc)} médias localisés"
              + (f" (dont {len(out_sel)} hors pré-tri)" if a.selection else "")
              + f", {n_tel} trace(s) GoPro"
              + (f" — ignorés (saut > {a.max_jump:g} km) : {far_pins} média(s), {far_pts} point(s) de trace"
                 if far_pins or far_pts else ""))
    has_map = len(items) > 0
    ensure_quality(media)
    if not a.no_cull:
        media, n_dup, n_blur = cull_photos(media, a.dup_bits, blur_ratio=a.blur_ratio)
        print(f"tri : {n_dup} photo(s) de rafale/doublon et {n_blur} photo(s) floue(s) écartée(s)")
    if not media:
        raise SystemExit("aucun média à monter")
    dates = month_range([m.ts for m in media])
    print(f"{len(media)} médias pour le montage — {dates}")

    # ── plan de montage : chaque photo occupe 1 case de la grille musicale, chaque vidéo V cases
    beats, strength, loud, period, T = analyse_music(a.music)
    g = music_grid(beats, strength, loud, period, a.min_shot, a.min_fast)
    t_map = map_start(g, T, a.map_dur) if has_map else T
    slow = {m: (min(m.fps / a.fps, 4.0) if m.video and m.fps > 61 else 1.0) for m in media}
    V = max(1, a.video_factor)
    usable = lambda m: m.duration * slow[m]            # durée exploitable à l'écran (ralentis inclus)
    w = {m: V if m.video and usable(m) >= 1.5 * V * a.min_shot else 1 for m in media}
    cap = {m: max(1, min(a.max_cuts, int(usable(m) / (1.5 * w[m] * a.min_shot)))) if m.video else 1
           for m in media}
    n0 = int(cut_mask(g, 0, t_map, a.min_shot).sum()) + 1   # cases à la cadence normale
    need = sum(w.values())
    avail = n0
    if need > n0 and a.selection:                      # pré-tri : on raccourcit (×0,5 au plus)
        avail = min(need, int(cut_mask(g, -1, t_map, a.min_shot).sum()) + 1)
    dropped = []
    while need > avail and len(media) > 1:             # trop de médias : dans la paire la plus
        i = int(np.argmin(np.diff([m.ts for m in media])))   # rapprochée, on retire le moins bon
        d = worse(media[i], media[i + 1])
        media.remove(d)
        dropped.append(d)
        need -= w.pop(d)
    if need > avail:                                   # cas limite : une seule vidéo, musique courte
        w = {m: 1 for m in media}
        need = len(media)
    reps = {m: 1 for m in media}
    spare = avail - need
    while spare > 0:                                   # place en trop : on redécoupe les vidéos longues
        cand = [m for m in media if m.video and reps[m] < cap[m] and w[m] <= spare]
        if not cand:
            break
        m = max(cand, key=lambda m: usable(m) / reps[m])
        reps[m] += 1
        spare -= w[m]
    target = avail - spare                             # le reste : plans un peu plus longs
    slots = fit_cuts(g, target, t_map, a.min_shot)
    shots = [m for m in media for _ in range(reps[m])]
    idx = np.concatenate([[0], np.cumsum([w[m] for m in shots])]).astype(int)
    assert len(slots) == target + 1 and idx[-1] == target, "plan de montage incohérent"
    bounds = slots[idx]
    if has_map:
        bounds = np.append(bounds, T)
        shots.append("MAP")

    ratio = n0 / target
    print(f"{g['bpm']:.1f} BPM, blocs de 2 mesures : " + ", ".join(f"{v} {k}" for k, v in g["stats"].items())
          + f" → {len(shots) - has_map} plans" + (f" + carte ({T - t_map:.1f} s)" if has_map else "")
          + (f", durées ×{ratio:.2f} pour caser le pré-tri" if ratio < 0.97 else "")
          + (f", durées ×{ratio:.2f} (pas assez de médias)" if ratio > 1.5 else ""))
    if dropped:
        why = "même à ×0,5 la musique est trop courte" if a.selection else "trop de médias pour la musique"
        names = ", ".join(m.path.name for m in dropped[:10]) + (" …" if len(dropped) > 10 else "")
        print(f"  {why} : {len(dropped)} média(s) écarté(s) : {names}")

    nframes = np.diff(np.round(bounds * a.fps).astype(int))   # quantification globale → pas de dérive
    starts = {}
    for m in media:
        if m.video:
            lens = [nframes[i] / a.fps for i, s in enumerate(shots) if s is m]
            starts[m] = pick_windows(m, max(lens) / slow[m], reps[m], a.speed_weight)

    mid = sorted(m.date for m in media)[len(media) // 2]
    out = a.out or f"{mid.year}-{mid.month:02d} - {Path(a.folder).resolve().name}.mp4"
    title = title_layer(W, H, Path(a.folder).resolve().name, dates, a.font)
    alpha0 = title.getchannel("A")
    hud_font = carte.load_font(a.font, H // 18)
    if a.stab != "none" and b"vidstabdetect" not in run(["ffmpeg", "-hide_banner", "-filters"]):
        print("  ffmpeg compilé sans vidstab : pas de stabilisation")
        a.stab = "none"
    tmp = tempfile.TemporaryDirectory()                # fichiers .trf de vidstab

    enc = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}",
         "-r", str(a.fps), "-i", "-", "-i", a.music, "-map", "0:v", "-map", "1:a",
         "-vf", f"fade=t=out:st={T - 1.5:.2f}:d=1.5", "-af", f"afade=t=out:st={T - 2.5:.2f}:d=2.5",
         "-c:v", "libx264", "-crf", "20", "-preset", "medium", "-pix_fmt", "yuv420p",
         "-c:a", "aac", "-b:a", "192k", "-shortest", "-movflags", "+faststart", out],
        stdin=subprocess.PIPE)

    used = {m: 0 for m in media}
    for i, (m, n) in enumerate(zip(shots, nframes)):
        hud = None
        if m == "MAP":
            print(f"  {i + 1:3d}/{len(shots)}  {n / a.fps:5.2f} s  carte ({len(items)} points)")
            frames = carte.frames(items, n, W, H, a.fps, a.tiles, a.attribution, a.font)
        elif m.video:
            print(f"  {i + 1:3d}/{len(shots)}  {n / a.fps:5.2f} s  {m.path.name}"
                  + ("  (stabilisé)" if a.stab == "all" or (a.stab == "gopro" and m.tel is not None) else ""))
            st = starts[m][used[m]]
            used[m] += 1
            stab = a.stab == "all" or (a.stab == "gopro" and m.tel is not None)
            frames = video_frames(m, st, n, W, H, a.fps, tmp.name if stab else None)
            if a.hud and m.tel is not None and len(m.tel.gps) > 1:
                hud = lambda j, m=m, st=st: m.tel.at(st + j / a.fps / slow[m])
        else:
            print(f"  {i + 1:3d}/{len(shots)}  {n / a.fps:5.2f} s  {m.path.name}")
            frames = photo_frames(m.path, n, W, H)
        for j, fr in enumerate(frames):
            if i == 0 or hud:
                img = fr if isinstance(fr, Image.Image) else Image.frombytes("RGB", (W, H), fr)
                te = min(n, int(4.5 * a.fps))          # titre : 4,5 s max, en fondu
                aj = min(1.0, j / (0.4 * a.fps), (te - j) / (0.4 * a.fps)) if i == 0 else 0
                if aj > 0:
                    img.paste(title, (0, 0), alpha0.point(lambda v: int(v * aj)))
                if hud:
                    draw_hud(img, *hud(j), hud_font)
                fr = img
            enc.stdin.write(fr.tobytes() if isinstance(fr, Image.Image) else fr)
    enc.stdin.close()
    enc.wait()
    tmp.cleanup()
    print("→", out)


if __name__ == "__main__":
    main()
