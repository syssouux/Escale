/// Analyse musicale : flux spectral, tempo, suivi des temps (Ellis 2007), sonie par temps.
/// Entrée : PCM mono float à 22 050 Hz (décodé par la plateforme).
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'stats.dart';

const int kSampleRate = 22050;
const int kNfft = 2048;
const int kHop = 512;

class MusicAnalysis {
  /// Instants des temps (s).
  final List<double> beats;

  /// Force d'attaque lissée à chaque temps.
  final List<double> strength;

  /// Sonie (dB) entre un temps et le suivant (le dernier va jusqu'à la fin).
  final List<double> loud;

  /// Période d'un temps (s).
  final double periodS;

  /// Durée de la musique (s).
  final double duration;

  const MusicAnalysis(this.beats, this.strength, this.loud, this.periodS, this.duration);

  double get bpm => 60 / periodS;
}

class OnsetEnvelope {
  final Float64List env;
  final Float64List t;
  const OnsetEnvelope(this.env, this.t);
}

/// Flux spectral sur ~40 bandes log : un pic à chaque attaque (kick, snare…).
OnsetEnvelope onsetEnvelope(Float32List y) {
  final nFrames = y.length >= kNfft ? (y.length - kNfft) ~/ kHop + 1 : 0;
  final win = Float64List(kNfft);
  for (var i = 0; i < kNfft; i++) {
    win[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / (kNfft - 1));
  }
  final nb = kNfft ~/ 2 + 1;
  final freqs = List<double>.generate(nb, (k) => k * kSampleRate / kNfft);
  final edges = <int>[];
  for (var i = 0; i <= 40; i++) {
    final g = i == 0 ? 30.0 : i == 40 ? 8000.0 : 30.0 * math.pow(8000 / 30, i / 40);
    final e = lowerBound(freqs, g);
    if (edges.isEmpty || edges.last != e) edges.add(e);
  }
  final nBands = edges.length - 1;
  final bands = Float64List(nFrames * nBands);
  final fft = Fft(kNfft);
  final re = Float64List(kNfft), im = Float64List(kNfft);
  var bmax = 0.0;
  for (var f = 0; f < nFrames; f++) {
    final o = f * kHop;
    for (var i = 0; i < kNfft; i++) {
      re[i] = y[o + i] * win[i];
      im[i] = 0;
    }
    fft.transform(re, im);
    for (var b = 0; b < nBands; b++) {
      var s = 0.0;
      for (var k = edges[b]; k < edges[b + 1]; k++) {
        s += math.sqrt(re[k] * re[k] + im[k] * im[k]);
      }
      bands[f * nBands + b] = s;
      if (s > bmax) bmax = s;
    }
  }
  for (var i = 0; i < bands.length; i++) {
    bands[i] = log1p(100 * bands[i] / (bmax + 1e-12));
  }
  final n = math.max(0, nFrames - 1);
  final flux = Float64List(n);
  for (var f = 0; f < n; f++) {
    var s = 0.0;
    for (var b = 0; b < nBands; b++) {
      final d = bands[(f + 1) * nBands + b] - bands[f * nBands + b];
      if (d > 0) s += d;
    }
    flux[f] = s;
  }
  final k = (0.4 * kSampleRate / kHop).toInt() | 1;   // retrait de la moyenne locale (~0,4 s)
  final loc = convolveSameBox(flux, k);
  for (var i = 0; i < n; i++) {
    flux[i] = math.max(0.0, flux[i] - loc[i]);
  }
  final sd = stdPop(flux) + 1e-12;
  for (var i = 0; i < n; i++) {
    flux[i] /= sd;
  }
  final t = Float64List(n);
  for (var i = 0; i < n; i++) {
    t[i] = (i + 1) * kHop / kSampleRate + kNfft / 2 / kSampleRate;
  }
  return OnsetEnvelope(flux, t);
}

/// Période d'un temps (en trames), par autocorrélation pondérée autour de 120 BPM,
/// avec raffinement parabolique sous la trame.
double beatPeriod(List<double> env, {double priorBpm = 120.0}) {
  final n = env.length;
  final m = mean(env);
  final x = Float64List(n);
  for (var i = 0; i < n; i++) {
    x[i] = env[i] - m;
  }
  final fr = kSampleRate / kHop;
  final maxLag = math.min(n - 1, (60 * fr / 40).ceil() + 2);
  final ac = Float64List(maxLag + 2);
  for (var lag = 0; lag <= maxLag + 1 && lag < n; lag++) {
    var s = 0.0;
    for (var i = 0; i + lag < n; i++) {
      s += x[i] * x[i + lag];
    }
    ac[lag] = s;
  }
  // Au-delà de maxLag le poids est nul (< 40 BPM) : l'argmax sur 0..maxLag est le même que
  // sur toute la plage, le produit nul du retard 0 passant avant.
  final prod = Float64List(maxLag + 1);
  for (var lag = 1; lag <= maxLag; lag++) {
    final bpm = 60 * fr / lag;
    if (bpm >= 40 && bpm <= 220) {
      final l = log2(bpm / priorBpm);
      prod[lag] = ac[lag] * math.exp(-0.5 * l * l);
    }
  }
  final k = argmax(prod);
  if (k < 1) return 60 * fr / priorBpm;
  final a = ac[k - 1], b = ac[k], c = ac[k + 1];
  final den = a - 2 * b + c;
  return den == 0 ? k.toDouble() : k + 0.5 * (a - c) / den;
}

/// Programmation dynamique (Ellis 2007) : temps = pics d'attaque espacés ~ régulièrement.
List<int> trackBeats(List<double> env, double period, {double tightness = 100.0}) {
  final n = env.length;
  final o0 = -pyRound(2 * period), o1 = -pyRound(period / 2);
  final offs = <int>[for (var o = o0; o <= o1; o++) o];
  final pen = [for (final o in offs) -tightness * math.pow(math.log(-o / period), 2).toDouble()];
  final score = Float64List.fromList(env);
  final back = Int32List(n)..fillRange(0, n, -1);
  for (var i = 0; i < n; i++) {
    var bestV = double.negativeInfinity;
    var bestP = -1;
    for (var j = 0; j < offs.length; j++) {
      final p = i + offs[j];
      if (p < 0) continue;
      final v = score[p] + pen[j];
      if (v > bestV) {
        bestV = v;
        bestP = p;
      }
    }
    if (bestP >= 0 && bestV > 0) {
      score[i] += bestV;
      back[i] = bestP;
    }
  }
  final ip = period.toInt();
  final tail = score.sublist(n - ip);
  var i = n - ip + argmax(tail);
  final beats = <int>[];
  while (i >= 0) {
    beats.add(i);
    i = back[i];
  }
  return beats.reversed.toList();
}

/// Analyse complète, identique à analyse_music() du script Python.
double _meanSquare(Float32List y, int a, int b) {
  var s = 0.0;
  for (var i = a; i < b; i++) {
    final v = y[i].toDouble();
    s += v * v;
  }
  return s / math.max(b - a, 1);
}

MusicAnalysis analyseMusic(Float32List y) {
  final oe = onsetEnvelope(y);
  final env = oe.env, t = oe.t;
  final period = beatPeriod(env);
  var idx = trackBeats(env, period);
  final smooth = convolveSameBox(env, 5);
  var strength = [for (final i in idx) smooth[i]];
  final thr = 0.3 * median(strength);
  final good = [for (var j = 0; j < strength.length; j++) if (strength[j] > thr) j];
  if (good.isNotEmpty) {
    idx = idx.sublist(good.first, good.last + 1);
    strength = strength.sublist(good.first, good.last + 1);
  }
  final ne = env.length;
  final times = <double>[];
  for (final i in idx) {
    final a = env[math.max(0, i - 1)], b = env[i], c = env[math.min(ne - 1, i + 1)];
    final den = a - 2 * b + c;
    final frac = den < 0 ? 0.5 * (a - c) / den : 0.0;
    times.add(t[i] + frac.clamp(-0.5, 0.5).toDouble() * kHop / kSampleRate);
  }
  final e = <int>[
    for (final x in [...times, y.length / kSampleRate])
      math.min(math.max(pyRound(x * kSampleRate), 0), y.length)
  ];
  // énergie moyenne de chaque temps, sommée directement (une somme cumulée sur tout le morceau
  // coûterait 8 octets par échantillon : 200 Mo pour 20 min)
  final loud = <double>[
    for (var j = 0; j < e.length - 1; j++) 10 * log10(_meanSquare(y, e[j], e[j + 1]) + 1e-12)
  ];
  return MusicAnalysis(times, strength, loud, period * kHop / kSampleRate, y.length / kSampleRate);
}
