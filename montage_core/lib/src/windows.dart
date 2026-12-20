/// Choix des passages vidéo : fenêtres les plus stables (et, pour une GoPro, les plus rapides).
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'stats.dart';

/// [count] débuts de fenêtres disjointes de durée [srcLen] (s), au coût cumulé minimal,
/// dans l'ordre chronologique. [cost] : un coût par pas de 1/[pfps] s
/// (gopro : [windowCost] ; autres vidéos : [shakeProfile]).
List<double> pickWindows(List<double> cost, double duration, double srcLen, int count, {int pfps = 5}) {
  final l = (srcLen * pfps).ceil();
  List<double> spread() {
    final hi = math.max(0.0, duration - srcLen - 0.05);
    if (count == 1) return [0.0];
    return [for (var i = 0; i < count; i++) hi * i / (count - 1)];
  }

  if (cost.length <= l + 2) {
    return count > 1 ? spread() : [math.max(0.0, (duration - srcLen) / 2)];
  }
  final cs = Float64List(cost.length + 1);
  for (var i = 0; i < cost.length; i++) {
    cs[i + 1] = cs[i] + cost[i];
  }
  final wc = Float64List(cost.length + 1 - l);
  for (var i = 0; i < wc.length; i++) {
    wc[i] = cs[i + l] - cs[i];
  }
  for (var i = 0; i < math.min(pfps ~/ 2, wc.length); i++) {
    wc[i] = double.infinity;                                // évite la toute première demi-seconde
  }
  final starts = <double>[];
  for (var c = 0; c < count; c++) {
    if (!wc.any((v) => v.isFinite)) break;
    final i = argmin(wc);
    starts.add(math.min(i / pfps, duration - srcLen - 0.05));
    for (var j = math.max(0, i - l); j < math.min(wc.length, i + l); j++) {
      wc[j] = double.infinity;
    }
  }
  if (starts.length < count) return spread();             // pas assez de place : régulières
  return starts..sort();
}

/// Vidéo sans télémétrie : déplacement global image à image par corrélation de phase,
/// secousse = |d²/dt²|, normalisée par la médiane et plafonnée à 5.
/// [frames] : images en niveaux de gris w × h (w, h puissances de 2, ex. 128 × 64) à [pfps] i/s.
List<double> shakeProfile(List<Uint8List> frames, int w, int h) {
  if (frames.length < 4) return const [];
  final win = Float64List(w * h);
  for (var y = 0; y < h; y++) {
    final wy = 0.5 - 0.5 * math.cos(2 * math.pi * y / (h - 1));
    for (var x = 0; x < w; x++) {
      win[y * w + x] = wy * (0.5 - 0.5 * math.cos(2 * math.pi * x / (w - 1)));
    }
  }
  (Float64List, Float64List) spectrum(Uint8List f) {
    var m = 0.0;
    for (var i = 0; i < w * h; i++) {
      m += f[i];
    }
    m /= w * h;
    final re = Float64List(w * h), im = Float64List(w * h);
    for (var i = 0; i < w * h; i++) {
      re[i] = (f[i] - m) * win[i];
    }
    fft2d(re, im, w, h);
    return (re, im);
  }

  final dx = <double>[], dy = <double>[];
  var prev = spectrum(frames[0]);
  for (var k = 1; k < frames.length; k++) {
    final cur = spectrum(frames[k]);
    final rr = Float64List(w * h), ri = Float64List(w * h);
    for (var i = 0; i < w * h; i++) {
      // R = F_k · conj(F_{k−1}) / (|R| + 1e-9)
      final a = cur.$1[i], b = cur.$2[i], c = prev.$1[i], d = -prev.$2[i];
      final xr = a * c - b * d, xi = a * d + b * c;
      final mag = math.sqrt(xr * xr + xi * xi) + 1e-9;
      rr[i] = xr / mag;
      ri[i] = xi / mag;
    }
    fft2d(rr, ri, w, h, inverse: true);
    var best = 0;
    for (var i = 1; i < w * h; i++) {
      if (rr[i] > rr[best]) best = i;
    }
    final iy = best ~/ w, ix = best % w;
    dy.add(((iy + h ~/ 2) % h - h ~/ 2).toDouble());
    dx.add(((ix + w ~/ 2) % w - w ~/ 2).toDouble());
    prev = cur;
  }
  final shake = <double>[
    for (var i = 0; i + 2 < dx.length; i++)
      (dx[i + 2] - 2 * dx[i + 1] + dx[i]).abs() + (dy[i + 2] - 2 * dy[i + 1] + dy[i]).abs()
  ];
  if (shake.isEmpty) return const [];
  final full = [shake.first, shake.first, ...shake];       // réaligné sur t = i / pfps
  final med = median(full) + 1e-9;
  return [for (final s in full) math.min(s / med, 5.0)];
}
