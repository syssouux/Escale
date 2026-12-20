/// Petits outils numériques au comportement identique à numpy (médiane, std, interp,
/// convolution « same », arrondi bancaire de Python…), pour reproduire le script de référence.
library;

import 'dart:math' as math;
import 'dart:typed_data';

double mean(List<double> a) {
  if (a.isEmpty) return double.nan;
  var s = 0.0;
  for (final v in a) {
    s += v;
  }
  return s / a.length;
}

/// numpy.median : moyenne des deux valeurs centrales si la taille est paire.
double median(List<double> a) {
  if (a.isEmpty) return double.nan;
  final s = List<double>.of(a)..sort();
  final n = s.length;
  return n.isOdd ? s[n ~/ 2] : 0.5 * (s[n ~/ 2 - 1] + s[n ~/ 2]);
}

/// Variance de population (ddof = 0), comme numpy.var.
double variancePop(List<double> a) {
  if (a.isEmpty) return double.nan;
  final m = mean(a);
  var s = 0.0;
  for (final v in a) {
    s += (v - m) * (v - m);
  }
  return s / a.length;
}

double stdPop(List<double> a) => math.sqrt(variancePop(a));

/// numpy.percentile, interpolation linéaire (méthode par défaut).
double percentile(List<double> a, double q) {
  final s = List<double>.of(a)..sort();
  final idx = q / 100 * (s.length - 1);
  final lo = idx.floor();
  final hi = idx.ceil();
  final t = idx - lo;
  // même formule que numpy._lerp (stable pour t ≥ 0,5)
  return t >= 0.5 ? s[hi] - (s[hi] - s[lo]) * (1 - t) : s[lo] + (s[hi] - s[lo]) * t;
}

/// round() de Python / numpy.round : arrondi au pair le plus proche pour les ,5 exacts.
int pyRound(double x) {
  final f = x.floorToDouble();
  final d = x - f;
  final fi = f.toInt();
  if (d > 0.5) return fi + 1;
  if (d < 0.5) return fi;
  return fi.isEven ? fi : fi + 1;
}

/// Indice du premier maximum (numpy.argmax).
int argmax(List<double> a) {
  var best = 0;
  for (var i = 1; i < a.length; i++) {
    if (a[i] > a[best]) best = i;
  }
  return best;
}

/// Indice du premier minimum (numpy.argmin).
int argmin(List<double> a) {
  var best = 0;
  for (var i = 1; i < a.length; i++) {
    if (a[i] < a[best]) best = i;
  }
  return best;
}

/// numpy.convolve(a, ones(k)/k, "same") : moyenne glissante, zéros hors bornes.
/// Pour k pair, la fenêtre est décalée comme dans numpy : [i − k/2, i + k/2 − 1].
Float64List convolveSameBox(List<double> a, int k) {
  final n = a.length;
  final cs = Float64List(n + 1);
  for (var i = 0; i < n; i++) {
    cs[i + 1] = cs[i] + a[i];
  }
  final h = (k - 1) ~/ 2;
  final out = Float64List(n);
  for (var i = 0; i < n; i++) {
    final lo = math.max(0, i - (k - 1) + h);
    final hi = math.min(n - 1, i + h);
    out[i] = hi >= lo ? (cs[hi + 1] - cs[lo]) / k : 0.0;
  }
  return out;
}

/// Moyenne glissante centrée de largeur impaire k avec bords répétés
/// (numpy.convolve(np.pad(c, k//2, "edge"), ones(k)/k, "valid")).
Float64List movingMeanEdge(List<double> a, int k) {
  final n = a.length;
  final h = k ~/ 2;
  final cs = Float64List(n + 2 * h + 1);
  for (var j = 0; j < n + 2 * h; j++) {
    final v = a[math.min(math.max(j - h, 0), n - 1)];
    cs[j + 1] = cs[j] + v;
  }
  final out = Float64List(n);
  for (var i = 0; i < n; i++) {
    out[i] = (cs[i + k] - cs[i]) / k;
  }
  return out;
}

/// numpy.interp : interpolation linéaire, valeurs extrêmes répétées hors de [xp₀, xpₙ].
double interp(double x, List<double> xp, List<double> fp) {
  final n = xp.length;
  if (n == 0) return double.nan;
  if (x <= xp[0]) return fp[0];
  if (x >= xp[n - 1]) return fp[n - 1];
  var lo = 0, hi = n - 1;
  while (hi - lo > 1) {
    final mid = (lo + hi) >> 1;
    if (xp[mid] <= x) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  final dx = xp[hi] - xp[lo];
  if (dx == 0) return fp[hi];
  return fp[lo] + (fp[hi] - fp[lo]) * (x - xp[lo]) / dx;
}

/// log(1 + x) précis pour les petits x (dart:math n'a pas log1p).
double log1p(double x) {
  final u = 1.0 + x;
  return u == 1.0 ? x : math.log(u) * x / (u - 1.0);
}

double log2(double x) => math.log(x) / math.ln2;

double log10(double x) => math.log(x) / math.ln10;

double asinh(double x) {
  final ax = x.abs();
  final r = math.log(ax + math.sqrt(ax * ax + 1));
  return x < 0 ? -r : r;
}

/// Premier indice i tel que a[i] ≥ v (numpy.searchsorted, côté gauche).
int lowerBound(List<double> a, double v) {
  var lo = 0, hi = a.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (a[mid] < v) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

/// Tri stable d'indices selon une clé de comparaison (List.sort de Dart n'est pas stable).
List<int> stableSorted(List<int> idx, int Function(int a, int b) compare) {
  final order = List<int>.generate(idx.length, (i) => i);
  order.sort((x, y) {
    final c = compare(idx[x], idx[y]);
    return c != 0 ? c : x.compareTo(y);
  });
  return [for (final o in order) idx[o]];
}

/// Comparaison lexicographique de clés numériques.
int compareKeys(List<num> a, List<num> b) {
  for (var i = 0; i < a.length; i++) {
    final c = a[i].compareTo(b[i]);
    if (c != 0) return c;
  }
  return 0;
}
