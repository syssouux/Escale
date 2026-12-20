#!/usr/bin/env python3
"""
Génère les données de référence du portage Dart à partir du script Python (dossier ref/).

    python make_fixtures.py CHEMIN_REF DOSSIER_SORTIE

Chaque fixture = entrées + résultats attendus calculés par le code Python d'origine, pour que
montage_core (Dart) soit validé à l'identique. Les données synthétiques sont déterministes.
"""
import base64, datetime as dt, json, struct, subprocess, sys, wave
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

REF, OUT = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
sys.path.insert(0, str(REF))
import montage as M   # noqa: E402
import carte as C     # noqa: E402
import gopro as G     # noqa: E402

OUT.mkdir(parents=True, exist_ok=True)
TMP = OUT / "_tmp"
TMP.mkdir(exist_ok=True)
L = lambda a: [float(x) for x in np.asarray(a, float).ravel()]


def dump(name, obj):
    (OUT / name).write_text(json.dumps(obj, indent=None, separators=(",", ":")))


# ───────────────────────── musique ─────────────────────────
def synth_music(path, T, bpm, loud_ranges, seed):
    rng = np.random.default_rng(seed)
    sr, p, off = 44100, 60 / bpm, 0.37
    t = np.arange(int(sr * T)) / sr
    y = 0.04 * np.sin(2 * np.pi * 220 * t)
    loud = lambda x: any(a <= x < b for a, b in loud_ranges)
    for i, b in enumerate(np.arange(off, T - 0.3, p)):
        n = int(b * sr); Ln = int(0.25 * sr); tt = np.arange(Ln) / sr; g = 1.0 if loud(b) else 0.22
        k = np.sin(2 * np.pi * (50 + 80 * np.exp(-tt * 30)) * tt) * np.exp(-tt * 12) * g
        y[n:n + len(k)] += k[:len(y) - n]
        if loud(b):
            if i % 2 == 1:
                S = int(0.15 * sr); y[n:n + S] += 0.5 * rng.standard_normal(S) * np.exp(-np.arange(S) / sr * 25)
            for h in (0, p / 2):
                m = int((b + h) * sr); Hh = int(0.04 * sr)
                if m + Hh < len(y):
                    y[m:m + Hh] += 0.2 * rng.standard_normal(Hh) * np.exp(-np.arange(Hh) / sr * 90)
    y /= np.abs(y).max() * 1.1
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(sr)
        w.writeframes((y * 32767).astype(np.int16).tobytes())


def music_fixture(name, T, bpm, loud_ranges, seed):
    wav = TMP / f"{name}.wav"
    synth_music(wav, T, bpm, loud_ranges, seed)
    y = M.load_audio(wav)
    (OUT / f"{name}.f32").write_bytes(np.asarray(y, "<f4").tobytes())
    env, t = M.onset_envelope(y)
    period = M.beat_period(env)
    times, strength, loud, period_s, dur = analyse_from_pcm(y)
    dump(f"{name}.json", dict(pcm=f"{name}.f32", n=len(y), env=L(env), t=L(t), period_frames=float(period),
                              beats=L(times), strength=L(strength), loud=L(loud),
                              period_s=float(period_s), duration=float(dur)))
    return times, strength, loud, period_s, dur


def analyse_from_pcm(y):
    """Copie d'analyse_music sans le décodage (mêmes calculs)."""
    orig = M.load_audio
    M.load_audio = lambda _p: y
    try:
        return M.analyse_music("pcm")
    finally:
        M.load_audio = orig


music = music_fixture("music_128", 45.0, 128, [(10, 20), (30, 40)], 0)
music_fixture("music_97", 30.0, 97, [(12, 22)], 1)


# ───────────────────────── plan de montage ─────────────────────────
class FakeMedia:
    def __init__(self, i, ts, video=False, duration=0.0, fps=30.0, sharp=100.0):
        self.id, self.ts, self.video, self.duration, self.fps, self.sharp = i, ts, video, duration, fps, sharp


def plan_reference(media, music, *, selection, has_map, video_factor=2, min_shot=1.5, min_fast=0.6,
                   map_dur=10.0, max_cuts=4, fps=30):
    """Bloc « plan de montage » de montage.main(), recopié à l'identique (a.* → arguments)."""
    beats, strength, loud, period, T = music
    media = list(media)
    g = M.music_grid(beats, strength, loud, period, min_shot, min_fast)
    t_map = M.map_start(g, T, map_dur) if has_map else T
    slow = {m: (min(m.fps / fps, 4.0) if m.video and m.fps > 61 else 1.0) for m in media}
    V = max(1, video_factor)
    usable = lambda m: m.duration * slow[m]
    w = {m: V if m.video and usable(m) >= 1.5 * V * min_shot else 1 for m in media}
    cap = {m: max(1, min(max_cuts, int(usable(m) / (1.5 * w[m] * min_shot)))) if m.video else 1
           for m in media}
    n0 = int(M.cut_mask(g, 0, t_map, min_shot).sum()) + 1
    need = sum(w.values())
    avail = n0
    if need > n0 and selection:
        avail = min(need, int(M.cut_mask(g, -1, t_map, min_shot).sum()) + 1)
    dropped = []
    while need > avail and len(media) > 1:
        i = int(np.argmin(np.diff([m.ts for m in media])))
        d = M.worse(media[i], media[i + 1])
        media.remove(d)
        dropped.append(d)
        need -= w.pop(d)
    if need > avail:
        w = {m: 1 for m in media}
        need = len(media)
    reps = {m: 1 for m in media}
    spare = avail - need
    while spare > 0:
        cand = [m for m in media if m.video and reps[m] < cap[m] and w[m] <= spare]
        if not cand:
            break
        m = max(cand, key=lambda m: usable(m) / reps[m])
        reps[m] += 1
        spare -= w[m]
    target = avail - spare
    slots = M.fit_cuts(g, target, t_map, min_shot)
    shots = [m for m in media for _ in range(reps[m])]
    idx = np.concatenate([[0], np.cumsum([w[m] for m in shots])]).astype(int)
    assert len(slots) == target + 1 and idx[-1] == target
    bounds = slots[idx]
    ids = [m.id for m in shots]
    if has_map:
        bounds = np.append(bounds, T)
        ids.append("MAP")
    nframes = np.diff(np.round(bounds * fps).astype(int))
    return dict(phase=int(g["phase"]), K=int(g["K"]), stats=g["stats"], t_map=float(t_map), n0=n0,
                target=int(target), shots=ids, dropped=[m.id for m in dropped],
                reps={m.id: reps[m] for m in media}, w={m.id: w[m] for m in media},
                bounds=L(bounds), nframes=[int(x) for x in nframes], ratio=float(n0 / target))


def scenario(name, n_photos, videos, *, selection, has_map, seed):
    rng = np.random.default_rng(seed)
    t0 = 1593338400.0
    media = [FakeMedia(f"p{i:03d}", t0 + float(rng.uniform(0, 6 * 86400)), sharp=float(rng.uniform(20, 300)))
             for i in range(n_photos)]
    media += [FakeMedia(f"v{i}", t0 + float(rng.uniform(0, 6 * 86400)), True, d, f)
              for i, (d, f) in enumerate(videos)]
    media.sort(key=lambda m: m.ts)
    exp = plan_reference(media, music, selection=selection, has_map=has_map)
    return dict(name=name, selection=selection, has_map=has_map,
                media=[dict(id=m.id, ts=m.ts, video=m.video, duration=m.duration, fps=m.fps, sharp=m.sharp)
                       for m in media], expected=exp)


VIDS = [(12.0, 59.94), (10.0, 30.0), (6.0, 120.0), (3.0, 30.0), (40.0, 29.97)]
scenarios = [
    scenario("peu_de_medias", 5, VIDS[:3], selection=True, has_map=True, seed=1),
    scenario("selection_tient_x05", 30, VIDS[:3], selection=True, has_map=True, seed=2),
    scenario("selection_trop_grosse", 70, VIDS, selection=True, has_map=True, seed=3),
    scenario("sans_selection_elagage", 45, VIDS, selection=False, has_map=True, seed=4),
    scenario("sans_carte", 12, VIDS[:2], selection=False, has_map=False, seed=5),
    scenario("photos_seules", 20, [], selection=True, has_map=False, seed=6),
]
dump("plan.json", dict(music="music_128.json", scenarios=scenarios))


# ───────────────────────── choix des passages vidéo ─────────────────────────
win_cases = []
rng = np.random.default_rng(7)
for dur, src_len, count in [(12.0, 1.9, 3), (12.0, 3.75, 2), (40.0, 3.75, 4), (6.0, 7.5, 2), (3.0, 4.0, 1), (20.0, 1.0, 1)]:
    cost = rng.uniform(0, 3, int(np.ceil(dur / 0.2)))
    cost[int(len(cost) * 0.4):int(len(cost) * 0.6)] *= 0.1
    fake = FakeMedia("v", 0.0, True, dur)
    fake.tel = object()
    orig = M.gopro.window_cost
    M.gopro.window_cost = lambda tel, d, pfps, sw, c=cost: c
    try:
        starts = M.pick_windows(fake, src_len, count)
    finally:
        M.gopro.window_cost = orig
    win_cases.append(dict(duration=dur, src_len=src_len, count=count, cost=L(cost), starts=L(starts)))
dump("windows.json", win_cases)


# ───────────────────────── GoPro : MP4 + GPMF ─────────────────────────
def klv(key, typ, size, rep, data):
    return key.encode() + struct.pack(">cBH", typ.encode(), size, rep) + data + b"\0" * ((-len(data)) % 4)


def nest(key, ch):
    return key.encode() + struct.pack(">BBH", 0, 4, len(ch) // 4) + ch


def gpmf_stream(seconds, gps9, seed):
    rng = np.random.default_rng(seed)
    P = 4096; lat0, lon0 = 45.8992, 6.1294
    utc0 = dt.datetime(2020, 6, 30, 7, 30, tzinfo=dt.timezone.utc)
    out = b""
    for k in range(seconds):
        t = k + np.arange(18) / 18
        v = np.where(t < 4, 2.0, np.where(t < 8, 12.0, 6.0))
        s = np.where(t < 4, 2 * t, np.where(t < 8, 8 + 12 * (t - 4), 56 + 6 * (t - 8))) * 40
        lat = lat0 + s * np.cos(0.3 * t) / 111320
        lon = lon0 + s * np.sin(0.3 * t + 0.5) / (111320 * np.cos(np.radians(lat0)))
        alt = 447 + 0.5 * s / 40
        if k == 6:
            lat[9] += 8.0
        if gps9:
            days = (utc0 + dt.timedelta(seconds=k)).date() - dt.date(2000, 1, 1)
            secs = 7 * 3600 + 30 * 60 + t
            fix = np.where((k == 2) & (np.arange(18) < 5), 0, 3)
            dop = np.full(18, 150)
            rec = np.zeros(18, dtype=[(f"f{i}", c) for i, c in enumerate([">i4"] * 7 + [">u2"] * 2)])
            for i, col in enumerate([lat * 1e7, lon * 1e7, alt * 1000, v * 1000, v * 100,
                                     np.full(18, days.days), secs * 1000, dop, fix]):
                rec[f"f{i}"] = np.round(col)
            sg = nest("STRM", klv("TYPE", "c", 9, 1, b"lllllllSS")
                      + klv("SCAL", "l", 4, 9, np.array([1e7, 1e7, 1000, 1000, 100, 1, 1000, 100, 1], ">i4").tobytes())
                      + klv("GPS9", "?", rec.itemsize, 18, rec.tobytes()))
        else:
            gps = np.column_stack([lat * 1e7, lon * 1e7, alt * 1000, v * 1000, v * 100]).round().astype(">i4")
            u = (utc0 + dt.timedelta(seconds=k)).strftime("%y%m%d%H%M%S") + ".000"
            sg = nest("STRM", klv("GPSF", "L", 4, 1, struct.pack(">I", 3)) + klv("GPSU", "U", 16, 1, u.encode())
                      + klv("GPSP", "S", 2, 1, struct.pack(">H", 150))
                      + klv("SCAL", "l", 4, 5, np.array([1e7, 1e7, 1000, 1000, 100], ">i4").tobytes())
                      + klv("GPS5", "l", 20, 18, gps.tobytes()))
        ta = k + np.arange(200) / 200
        sh = np.where((ta < 3) | (ta >= 8), 1.5, 0.05)
        gy = (np.column_stack([0.2 * np.sin(ta)] * 3) + sh[:, None] * rng.standard_normal((200, 3))) * 939
        ac = (np.array([9.81, 0, 0]) + 0.5 * sh[:, None] * rng.standard_normal((200, 3))) * 418
        sa = nest("STRM", klv("SCAL", "s", 2, 1, struct.pack(">h", 418)) + klv("ACCL", "s", 6, 200, ac.round().astype(">i2").tobytes()))
        sy = nest("STRM", klv("SCAL", "s", 2, 1, struct.pack(">h", 939)) + klv("GYRO", "s", 6, 200, gy.round().astype(">i2").tobytes()))
        pl = nest("DEVC", klv("DVID", "L", 4, 1, struct.pack(">I", 1)) + sg + sa + sy)
        assert len(pl) <= P
        out += pl + b"\0" * (P - len(pl))
    return out


def gopro_fixture(name, gps9, seed):
    binf = TMP / f"{name}.bin"
    binf.write_bytes(gpmf_stream(12, gps9, seed))
    src = TMP / f"{name}_src.mp4"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=60:duration=12",
                    "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", str(src)], check=True)
    mp4 = OUT / f"{name}.mp4"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(src), "-f", "data", "-raw_packet_size", "4096",
                    "-i", str(binf), "-map", "0:v", "-map", "1:0", "-c", "copy", "-tag:d", "gpmd",
                    "-bsf:d", "setts=ts=N*1001/(1000*TB):duration=1001/(1000*TB)",
                    "-metadata", "creation_time=2020-06-30T09:30:00Z", "-f", "mov", str(mp4)], check=True)
    j = json.loads(subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                                   "stream=index,codec_tag_string,r_frame_rate,nb_frames:format=duration:format_tags",
                                   "-of", "json", str(mp4)], capture_output=True, check=True).stdout)
    gi = G.gpmd_stream(j["streams"])
    pk = json.loads(subprocess.run(["ffprobe", "-v", "error", "-select_streams", str(gi), "-show_entries",
                                    "packet=pts_time,duration_time,size,pos", "-of", "json", str(mp4)],
                                   capture_output=True, check=True).stdout)["packets"]
    tel = G.read(mp4, gi)
    vs = next(s for s in j["streams"] if s["codec_tag_string"] != "gpmd")
    num, den = vs["r_frame_rate"].split("/")
    cost = G.window_cost(tel, float(j["format"]["duration"]), 5, 1.0)
    return dict(file=mp4.name, duration=float(j["format"]["duration"]), fps=float(num) / float(den),
                video_frames=int(vs.get("nb_frames", 0)),
                creation_time=j["format"].get("tags", {}).get("creation_time"),
                gpmd_samples=[dict(offset=int(p["pos"]), size=int(p["size"]), t=float(p["pts_time"]),
                                   dur=float(p["duration_time"])) for p in pk],
                gps=[L(r) for r in tel.gps], accl_head=[L(r) for r in tel.accl[:5]], accl_n=len(tel.accl),
                gyro_head=[L(r) for r in tel.gyro[:5]], gyro_n=len(tel.gyro),
                gyro_sum=L(tel.gyro.sum(axis=0)), utc0=tel.utc0, at_5s=L(tel.at(5.0)),
                window_cost=L(cost))


phone = OUT / "phone.mov"
subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=180x320:rate=120:duration=2",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                "-metadata", "creation_time=2020-07-02T07:00:00Z", "-metadata", "location=+45.8150+006.1700/",
                str(phone)], check=True)
pj = json.loads(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=r_frame_rate:format=duration:format_tags",
                                "-of", "json", str(phone)], capture_output=True, check=True).stdout)
n_, d_ = pj["streams"][0]["r_frame_rate"].split("/")
dump("gopro.json", dict(
    gps5=gopro_fixture("gopro_gps5", False, 11),
    gps9=gopro_fixture("gopro_gps9", True, 12),
    phone=dict(file=phone.name, duration=float(pj["format"]["duration"]), fps=float(n_) / float(d_),
               creation_time=pj["format"]["tags"].get("creation_time"),
               gps=list(M.iso6709(pj["format"]["tags"].get("location")) or []))))


# ───────────────────────── photos : netteté, dHash, tri ─────────────────────────
def photo(seed, W=1600, H=1200):
    r = np.random.default_rng(seed)
    im = Image.new("RGB", (W, H), tuple(int(v) for v in r.integers(30, 200, 3)))
    d = ImageDraw.Draw(im)
    for _ in range(40):
        x, y0 = r.integers(0, W), r.integers(0, H); s = int(r.integers(30, 200))
        d.ellipse([x, y0, x + s, y0 + s], fill=tuple(int(v) for v in r.integers(0, 255, 3)))
    return im


qual = []
imgs = [("p1", photo(1)), ("p1_flou", photo(1).filter(ImageFilter.GaussianBlur(1.5))),
        ("p1_decale", photo(1).transform((1600, 1200), Image.AFFINE, (1, 0, 6, 0, 1, 4))),
        ("p2", photo(2)), ("p3_tres_flou", photo(3).filter(ImageFilter.GaussianBlur(6))),
        ("p4_portrait", photo(4, 1080, 1440))]
for name, im in imgs:
    f = TMP / f"{name}.jpg"
    im.save(f, quality=92)
    g = Image.open(f); g.draft("L", (512, 512)); g = g.convert("L"); g.thumbnail((512, 512))
    (OUT / f"{name}.gray").write_bytes(np.asarray(g, np.uint8).tobytes())
    sharp, dh = M.photo_quality(f)
    d98 = np.asarray(g.resize((9, 8), Image.BILINEAR), np.uint8)
    qual.append(dict(name=name, gray=f"{name}.gray", w=g.width, h=g.height, sharp=sharp,
                     dhash=f"{dh:016x}", small9x8=[int(x) for x in d98.ravel()]))
cull_in = []
t0 = 1593338400.0
for i, q in enumerate(qual):
    cull_in.append(dict(id=q["name"], ts=t0 + {"p1": 0, "p1_flou": 1, "p1_decale": 2}.get(q["name"], 3600 * (i + 1)),
                        sharp=q["sharp"], dhash=q["dhash"]))


class Q:
    def __init__(self, d):
        self.id, self.ts, self.sharp, self.dhash, self.video = d["id"], d["ts"], d["sharp"], int(d["dhash"], 16), False


kept, n_dup, n_blur = M.cull_photos([Q(d) for d in cull_in])
dump("quality.json", dict(photos=qual, cull=dict(input=cull_in, kept=[m.id for m in kept], n_dup=n_dup, n_blur=n_blur)))


# ───────────────────────── carte : sauts, zoom, géométrie ─────────────────────────
items = []
for k, (la, lo) in enumerate([(48.3904, -4.4861), (45.8992, 6.1294), (45.86, 6.195), (45.838, 6.217)]):
    items.append((la, lo, "pin", None))
gp = [(45.8992 + 0.0004 * i, 6.1294 + 0.0006 * i) for i in range(60)]
gp[30] = (53.89, 6.14)
items += [(la, lo, "trk", 7) for la, lo in gp]
items.insert(30, (45.905, 6.14, "pin", None))
items += [(40.4168, -3.7038, "pin", None), (45.801, 6.105, "pin", None), (45.923, 6.869, "pin", None)]
kept, fp, ft = C.drop_jumps(items, 500)
lat = np.array([i[0] for i in kept]); lon = np.array([i[1] for i in kept])
W, H = 1920, 1080
z = C.choose_zoom(lat, lon, W, H)
x, y = C.world_px(lat, lon, z)
x0 = int(np.floor((x.min() + x.max()) / 2 - W / 2)); y0 = int(np.floor((y.min() + y.max()) / 2 - H / 2))
months = [dict(stamps=s, expected=M.month_range(s)) for s in [
    [dt.datetime(2020, 6, 28, 12).timestamp(), dt.datetime(2020, 6, 30).timestamp()],
    [dt.datetime(2020, 6, 28).timestamp(), dt.datetime(2020, 7, 3).timestamp(), dt.datetime(2020, 5, 2).timestamp()],
    [dt.datetime(2019, 12, 27).timestamp(), dt.datetime(2020, 1, 4).timestamp()]]]
dump("geo.json", dict(items=[list(i) for i in items], max_km=500, kept=[list(i) for i in kept],
                      far_pins=fp, far_pts=ft, W=W, H=H, zoom=z, x0=x0, y0=y0,
                      world=[[float(a), float(b)] for a, b in zip(x[:5], y[:5])],
                      km=float(C.haversine_km(lat[[1, 2, 3]], lon[[1, 2, 3]]).sum()), months=months,
                      tz_offset_s=int(dt.datetime.now().astimezone().utcoffset().total_seconds())))

# ───────────────────────── tremblement par corrélation de phase (vidéos sans télémétrie) ─────────
r = np.random.default_rng(3)
n = r.standard_normal((250, 400))
k = np.hypot(*np.meshgrid(np.fft.fftfreq(400), np.fft.fftfreq(250)))
f = np.real(np.fft.ifft2(np.fft.fft2(n) / (k + 0.01) ** 1.2))
f = (f - f.min()) / (f.max() - f.min())
Image.fromarray((np.stack([f, f ** 0.8, f ** 1.3], 2) * 255).astype(np.uint8)).resize((900, 560), Image.BICUBIC).save(TMP / "tex.png")
shaky = TMP / "shaky.mp4"
subprocess.run(["ffmpeg", "-v", "error", "-y", "-loop", "1", "-framerate", "30", "-t", "8", "-i", str(TMP / "tex.png"),
                "-vf", "crop=640:360:'100+15*t+20*sin(2*PI*1.3*t)*gt(t,4)':'80+12*sin(2*PI*1.7*t+1)*gt(t,4)',format=yuv420p",
                "-c:v", "libx264", "-crf", "16", str(shaky)], check=True)
SW, SH = 128, 64
raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(shaky), "-vf", f"fps=5,scale={SW}:{SH},format=gray",
                      "-f", "rawvideo", "-"], capture_output=True, check=True).stdout
(OUT / "shake_frames.gray").write_bytes(raw)
dump("shake.json", dict(frames="shake_frames.gray", w=SW, h=SH, n=len(raw) // (SW * SH),
                        expected=L(M.shake_profile(shaky, 5, SW, SH))))

for f in TMP.iterdir():
    f.unlink()
TMP.rmdir()
print("fixtures :", sorted(p.name for p in OUT.iterdir()))
