/// FFT complexe radix-2 en place, avec tables précalculées (taille puissance de 2).
library;

import 'dart:math' as math;
import 'dart:typed_data';

int nextPow2(int x) {
  var n = 1;
  while (n < x) {
    n <<= 1;
  }
  return n;
}

class Fft {
  final int n;
  final Float64List _cos;
  final Float64List _sin;
  final Int32List _rev;

  static final Map<int, Fft> _cache = {};

  /// Instance partagée pour une taille donnée.
  factory Fft(int n) => _cache.putIfAbsent(n, () => Fft._(n));

  Fft._(this.n)
      : _cos = Float64List(n ~/ 2),
        _sin = Float64List(n ~/ 2),
        _rev = Int32List(n) {
    if (n < 1 || (n & (n - 1)) != 0) {
      throw ArgumentError('taille de FFT non puissance de 2 : $n');
    }
    for (var k = 0; k < n ~/ 2; k++) {
      final a = -2 * math.pi * k / n;
      _cos[k] = math.cos(a);
      _sin[k] = math.sin(a);
    }
    var bits = 0;
    while ((1 << bits) < n) {
      bits++;
    }
    for (var i = 0; i < n; i++) {
      var r = 0;
      for (var b = 0; b < bits; b++) {
        if ((i >> b) & 1 == 1) r |= 1 << (bits - 1 - b);
      }
      _rev[i] = r;
    }
  }

  /// Transformée en place. inverse = true : transformée inverse normalisée (÷ n).
  void transform(Float64List re, Float64List im, {bool inverse = false}) {
    for (var i = 0; i < n; i++) {
      final j = _rev[i];
      if (i < j) {
        final tr = re[i];
        re[i] = re[j];
        re[j] = tr;
        final ti = im[i];
        im[i] = im[j];
        im[j] = ti;
      }
    }
    final sgn = inverse ? -1.0 : 1.0;
    for (var len = 2; len <= n; len <<= 1) {
      final half = len >> 1;
      final step = n ~/ len;
      for (var i = 0; i < n; i += len) {
        for (var k = 0; k < half; k++) {
          final wr = _cos[k * step];
          final wi = sgn * _sin[k * step];
          final a = i + k;
          final b = a + half;
          final xr = re[b] * wr - im[b] * wi;
          final xi = re[b] * wi + im[b] * wr;
          re[b] = re[a] - xr;
          im[b] = im[a] - xi;
          re[a] += xr;
          im[a] += xi;
        }
      }
    }
    if (inverse) {
      for (var i = 0; i < n; i++) {
        re[i] /= n;
        im[i] /= n;
      }
    }
  }
}

/// FFT 2D complexe en place d'un tableau h × w (lignes contiguës), h et w puissances de 2.
void fft2d(Float64List re, Float64List im, int w, int h, {bool inverse = false}) {
  final fw = Fft(w), fh = Fft(h);
  final rr = Float64List(w), ri = Float64List(w);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      rr[x] = re[y * w + x];
      ri[x] = im[y * w + x];
    }
    fw.transform(rr, ri, inverse: inverse);
    for (var x = 0; x < w; x++) {
      re[y * w + x] = rr[x];
      im[y * w + x] = ri[x];
    }
  }
  final cr = Float64List(h), ci = Float64List(h);
  for (var x = 0; x < w; x++) {
    for (var y = 0; y < h; y++) {
      cr[y] = re[y * w + x];
      ci[y] = im[y * w + x];
    }
    fh.transform(cr, ci, inverse: inverse);
    for (var y = 0; y < h; y++) {
      re[y * w + x] = cr[y];
      im[y * w + x] = ci[y];
    }
  }
}
