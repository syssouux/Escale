/// Qualité des photos : netteté (variance du laplacien par zones) et empreinte dHash,
/// puis tri des rafales / quasi-doublons et des photos floues.
/// Entrée : vignette en niveaux de gris (~512 px de grand côté) fournie par la plateforme.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'media.dart';
import 'stats.dart';

/// 90e centile de la variance du laplacien sur une grille 4 × 4 : un sujet net sur fond flou
/// reste « net ».
double sharpness(Uint8List gray, int w, int h) {
  final lw = w - 2, lh = h - 2;
  final th = lh ~/ 4, tw = lw ~/ 4;
  final vars = <double>[];
  for (var gy = 0; gy < 4; gy++) {
    for (var gx = 0; gx < 4; gx++) {
      final vals = <double>[];
      for (var y = gy * th; y < (gy + 1) * th; y++) {
        for (var x = gx * tw; x < (gx + 1) * tw; x++) {
          final c = (y + 1) * w + (x + 1);
          vals.add(4.0 * gray[c] - gray[c - w] - gray[c + w] - gray[c - 1] - gray[c + 1]);
        }
      }
      vars.add(variancePop(vals));
    }
  }
  return percentile(vars, 90);
}

/// Réduction façon Pillow (filtre triangle élargi au facteur de réduction, deux passes
/// arrondies à l'octet), pour la vignette 9 × 8 du dHash.
Uint8List resizeBilinear(Uint8List src, int w, int h, int ow, int oh) {
  List<(int, List<double>)> coeffs(int inSize, int outSize) {
    final scale = inSize / outSize;
    final fs = math.max(scale, 1.0);
    final support = fs;
    final out = <(int, List<double>)>[];
    for (var xx = 0; xx < outSize; xx++) {
      final center = (xx + 0.5) * scale;
      final xmin = math.max((center - support + 0.5).toInt(), 0);
      final xmax = math.min((center + support + 0.5).toInt(), inSize) - xmin;
      final k = <double>[];
      var ww = 0.0;
      for (var x = 0; x < xmax; x++) {
        final t = ((x + xmin - center + 0.5) / fs).abs();
        final v = t < 1 ? 1 - t : 0.0;
        k.add(v);
        ww += v;
      }
      out.add((xmin, [for (final v in k) ww == 0 ? 0.0 : v / ww]));
    }
    return out;
  }

  int clip8(double v) => math.min(255, math.max(0, v.round()));
  final cx = coeffs(w, ow), cy = coeffs(h, oh);
  final tmp = Uint8List(ow * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < ow; x++) {
      final (x0, k) = cx[x];
      var s = 0.0;
      for (var i = 0; i < k.length; i++) {
        s += k[i] * src[y * w + x0 + i];
      }
      tmp[y * ow + x] = clip8(s);
    }
  }
  final out = Uint8List(ow * oh);
  for (var y = 0; y < oh; y++) {
    final (y0, k) = cy[y];
    for (var x = 0; x < ow; x++) {
      var s = 0.0;
      for (var i = 0; i < k.length; i++) {
        s += k[i] * tmp[(y0 + i) * ow + x];
      }
      out[y * ow + x] = clip8(s);
    }
  }
  return out;
}

/// dHash à partir de la vignette 9 × 8 : bit = pixel plus clair que son voisin de gauche,
/// ligne par ligne, premier bit = bit de poids fort.
int dHashFrom9x8(List<int> d) {
  var hash = 0;
  for (var y = 0; y < 8; y++) {
    for (var x = 0; x < 8; x++) {
      hash = (hash << 1) | (d[y * 9 + x + 1] > d[y * 9 + x] ? 1 : 0);
    }
  }
  return hash;
}

(double, int) photoQuality(Uint8List gray, int w, int h) =>
    (sharpness(gray, w, h), dHashFrom9x8(resizeBilinear(gray, w, h, 9, 8)));

int popcount64(int x) {
  var c = 0;
  while (x != 0) {
    x &= x - 1;
    c++;
  }
  return c;
}

class CullResult {
  final List<Media> kept;
  final int duplicates;
  final int blurred;
  const CullResult(this.kept, this.duplicates, this.blurred);
}

/// Rafales / quasi-doublons (proches dans le temps ET visuellement) : on garde la plus nette.
/// Puis on écarte les photos nettement plus floues que la médiane du lot.
CullResult cullPhotos(List<Media> media, {int dupBits = 10, double dupWindow = 300, double blurRatio = 0.3}) {
  final photos = [for (final m in media) if (!m.isVideo) m];
  final drop = Set<Media>.identity();
  final groups = <List<Media>>[];
  List<Media>? cur;
  for (final m in photos) {
    if (cur != null &&
        m.ts - cur.last.ts <= dupWindow &&
        popcount64(m.dhash ^ cur.last.dhash) <= dupBits) {
      cur.add(m);
    } else {
      cur = [m];
      groups.add(cur);
    }
  }
  for (final g in groups) {
    var best = g.first;
    for (final m in g) {
      if (m.sharp > best.sharp) best = m;
    }
    drop.addAll(g.where((m) => !identical(m, best)));
  }
  final nDup = drop.length;
  final rest = [for (final m in photos) if (!drop.contains(m)) m];
  if (rest.length >= 3) {
    final med = median([for (final m in rest) m.sharp]);
    drop.addAll(rest.where((m) => m.sharp < blurRatio * med));
  }
  return CullResult([for (final m in media) if (!drop.contains(m)) m], nDup, drop.length - nDup);
}
