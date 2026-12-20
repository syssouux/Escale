"""
Lecture de la télémétrie GoPro (GPMF) sans outil externe : remplace gpmd2csv.exe.

GPMF = suite de KLV big-endian : clé 4 car. | type 1 car. | taille 1 o | répétitions 2 o
| données (taille × répétitions, alignées sur 4 o). Type 0 = conteneur (DEVC → STRM → ...).
"""
import datetime as dt
import json
import struct
import subprocess
from dataclasses import dataclass, field

import numpy as np

DT = {"b": ">i1", "B": ">u1", "s": ">i2", "S": ">u2", "l": ">i4", "L": ">u4",
      "j": ">i8", "J": ">u8", "f": ">f4", "d": ">f8", "q": ">i4", "Q": ">i8"}
FIXED = {"q": 2.0 ** 16, "Q": 2.0 ** 32}               # Q15.16 / Q31.32


def klv(buf, start=0, end=None):
    off, end = start, len(buf) if end is None else end
    while off + 8 <= end:
        key = bytes(buf[off:off + 4])
        if key == b"\0\0\0\0":                         # bourrage
            break
        typ, size, rep = struct.unpack(">cBH", buf[off + 4:off + 8])
        yield key.decode("latin1"), typ.decode("latin1"), size, rep, off + 8
        off += 8 + ((size * rep + 3) & ~3)


def decode(buf, typ, size, rep, off, typestr=None):
    raw = bytes(buf[off:off + size * rep])
    if typ == "c":
        return raw.rstrip(b"\0").decode("latin1", "replace")
    if typ == "U":                                     # date UTC "yymmddhhmmss.sss"
        s = raw[:16].decode("latin1")
        return dt.datetime.strptime(s[:12], "%y%m%d%H%M%S").replace(
            tzinfo=dt.timezone.utc) + dt.timedelta(seconds=float(s[12:] or 0))
    if typ == "?" and typestr:                         # structure décrite par TYPE (ex. GPS9)
        rec = np.dtype([(f"f{i}", DT[c]) for i, c in enumerate(typestr)])
        a = np.frombuffer(raw, rec, count=rep)
        return np.column_stack([a[f].astype(float) for f in rec.names])
    if typ not in DT:
        return None
    a = np.frombuffer(raw, DT[typ]).astype(float) / FIXED.get(typ, 1.0)
    return a.reshape(rep, -1)


def parse_payload(p):
    """→ {clé: (valeurs mises à l'échelle, métadonnées du flux)} pour un paquet (~1 s)."""
    out = {}
    for k, t, s, r, o in klv(p):
        if k != "DEVC":
            continue
        for k2, t2, s2, r2, o2 in klv(p, o, o + s * r):
            if k2 != "STRM":
                continue
            scal, typestr, meta = 1.0, None, {}
            for k3, t3, s3, r3, o3 in klv(p, o2, o2 + s2 * r2):
                if k3 == "TYPE":
                    typestr = bytes(p[o3:o3 + s3 * r3]).rstrip(b"\0").decode()
                    continue
                v = decode(p, t3, s3, r3, o3, typestr)
                if k3 == "SCAL":
                    scal = v.ravel()
                elif k3 in ("GPSF", "GPSP", "GPSU"):
                    meta[k3] = v
                elif k3 in ("GPS5", "GPS9", "ACCL", "GYRO") and v is not None:
                    out[k3] = (v / (scal if np.size(scal) in (1, v.shape[1]) else 1.0), meta)
    return out


@dataclass
class Telemetry:
    gps: np.ndarray = field(default_factory=lambda: np.zeros((0, 6)))   # t, lat, lon, alt, v2d, v3d
    accl: np.ndarray = field(default_factory=lambda: np.zeros((0, 4)))  # t, a1, a2, a3 (m/s²)
    gyro: np.ndarray = field(default_factory=lambda: np.zeros((0, 4)))  # t, w1, w2, w3 (rad/s)
    utc0: float | None = None                                           # instant UTC de t = 0

    def at(self, t):
        """Vitesse (km/h) et altitude (m) interpolées à l'instant t de la vidéo."""
        if len(self.gps) < 2:
            return None
        return (3.6 * np.interp(t, self.gps[:, 0], self.gps[:, 4]),
                np.interp(t, self.gps[:, 0], self.gps[:, 3]))


def gpmd_stream(streams):
    for s in streams:
        if s.get("codec_tag_string") == "gpmd":
            return s["index"]
    return None


def read(path, stream_index):
    """Extrait la piste gpmd (ffmpeg), la découpe par paquet (ffprobe) et la décode."""
    j = json.loads(subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", str(stream_index), "-show_entries",
         "packet=pts_time,duration_time,size", "-of", "json", str(path)],
        capture_output=True, check=True).stdout)
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-map", f"0:{stream_index}",
                          "-c", "copy", "-f", "rawvideo", "-"], capture_output=True, check=True).stdout
    tel, gps, acc, gyr, off = Telemetry(), [], [], [], 0
    for pk in j.get("packets", []):
        n = int(pk["size"])
        t0, d = float(pk.get("pts_time", 0)), float(pk.get("duration_time") or 1.001)
        payload = memoryview(raw)[off:off + n]
        off += n
        try:
            data = parse_payload(payload)
        except Exception:
            continue                                   # paquet corrompu : on l'ignore
        for key, dst in (("ACCL", acc), ("GYRO", gyr)):
            if key in data:
                v = data[key][0][:, :3]
                dst.append(np.column_stack([t0 + d * np.arange(len(v)) / len(v), v]))
        key = "GPS9" if "GPS9" in data else "GPS5" if "GPS5" in data else None
        if key:
            v, meta = data[key]
            t = t0 + d * np.arange(len(v)) / len(v)
            if key == "GPS9":                          # fix et DOP par échantillon
                ok = (v[:, 8] >= 2) & (v[:, 7] < 5)
            else:
                fix = float(np.ravel(meta.get("GPSF", [[3]]))[0])
                dop = float(np.ravel(meta.get("GPSP", [[0]]))[0]) / 100
                ok = np.full(len(v), fix >= 2 and dop < 5)
            ok &= (np.abs(v[:, 0]) > 1e-6) | (np.abs(v[:, 1]) > 1e-6)
            if ok.any():
                gps.append(np.column_stack([t[ok], v[ok, :5]]))
                if tel.utc0 is None and isinstance(meta.get("GPSU"), dt.datetime):
                    tel.utc0 = meta["GPSU"].timestamp() - t0
                elif tel.utc0 is None and key == "GPS9":    # jours depuis 2000 + s depuis minuit
                    i = int(np.flatnonzero(ok)[0])
                    epoch = dt.datetime(2000, 1, 1, tzinfo=dt.timezone.utc).timestamp()
                    tel.utc0 = epoch + v[i, 5] * 86400 + v[i, 6] - t[i]
    if gps:
        tel.gps = np.concatenate(gps)
    if acc:
        tel.accl = np.concatenate(acc)
    if gyr:
        tel.gyro = np.concatenate(gyr)
    return tel


def _highpass_mag(x, rate, tau=0.3):
    """Norme de la partie haute fréquence (secousse) d'un signal 3 axes."""
    k = max(3, int(tau * rate) | 1)
    ker = np.ones(k) / k
    hp = x - np.column_stack([np.convolve(np.pad(c, k // 2, mode="edge"), ker, "valid") for c in x.T])
    return np.linalg.norm(hp, axis=1)


def window_cost(tel, duration, pfps=5, speed_weight=1.0):
    """Coût par pas de 1/pfps s : secousse (gyro, sinon accéléro) − bonus de vitesse."""
    grid = np.arange(0, duration, 1 / pfps)
    src = tel.gyro if len(tel.gyro) > 10 else tel.accl if len(tel.accl) > 10 else None
    if src is None:
        return None
    rate = (len(src) - 1) / max(src[-1, 0] - src[0, 0], 1e-6)
    shake = _highpass_mag(src[:, 1:], rate)
    k = max(1, int(rate / pfps))
    shake = np.convolve(shake, np.ones(k) / k, "same")
    cost = np.interp(grid, src[:, 0], shake)
    cost = np.minimum(cost / (np.median(cost) + 1e-9), 5)
    if len(tel.gps) > 2 and np.ptp(tel.gps[:, 5]) > 1.0:   # privilégie les moments rapides
        v = np.interp(grid, tel.gps[:, 0], tel.gps[:, 5])
        cost -= speed_weight * v / v.max()
    return cost
