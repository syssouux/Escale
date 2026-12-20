/// Plan de montage : grille de coupe selon l'énergie de la musique, ajustement au nombre
/// de médias (jusqu'à ×0,5 en mode pré-tri), élagage, plans vidéo plus longs.
library;

import 'dart:math' as math;

import 'audio.dart';
import 'media.dart';
import 'stats.dart';

/// Grille musicale : blocs de 2 mesures classés calme / normal / intense.
class MusicGrid {
  final List<double> beats;
  final List<double> strength;

  /// Indice du temps fort de la phrase (début de bloc).
  final int phase;

  /// Longueur d'un bloc, en temps.
  final int blockBeats;

  /// Numéro de bloc de chaque temps (division entière par défaut : négatif avant `phase`).
  final List<int> blk;

  /// Cadence de coupe (en temps) par bloc.
  final Map<int, int> kb;

  /// Sonie moyenne (dB) par bloc.
  final Map<int, double> eb;

  /// Nombre de blocs par catégorie (« calme », « normal », « intense »).
  final Map<String, int> stats;

  final double bpm;

  const MusicGrid(this.beats, this.strength, this.phase, this.blockBeats, this.blk, this.kb, this.eb,
      this.stats, this.bpm);
}

int _floorDiv(int a, int b) => (a / b).floor();

MusicGrid musicGrid(MusicAnalysis m, {double minShot = 1.5, double minFast = 0.6}) {
  int kFor(double d) {
    var k = 1;
    while (k * m.periodS < d) {
      k *= 2;
    }
    return k;
  }

  final kMid = kFor(minShot);
  final bigK = 2 * kMid;                                  // bloc = cadence calme
  final st = m.strength;
  var phase = 0;
  var bestMean = double.negativeInfinity;
  for (var p = 0; p < bigK; p++) {                        // ≈ temps fort de la phrase
    final vals = [for (var i = p; i < st.length; i += bigK) st[i]];
    final v = vals.isEmpty ? double.negativeInfinity : mean(vals);
    if (v > bestMean) {
      bestMean = v;
      phase = p;
    }
  }
  final blk = [for (var i = 0; i < m.beats.length; i++) _floorDiv(i - phase, bigK)];
  final ids = blk.toSet().toList()..sort();
  final e = <double>[
    for (final b in ids) mean([for (var i = 0; i < blk.length; i++) if (blk[i] == b) m.loud[i]])
  ];
  final med = median(e);
  final mad = median([for (final v in e) (v - med).abs()]);
  final scale = math.max(1.4826 * mad, 1.5);
  final fast = math.min(kFor(minFast), kMid) / kMid;
  final kb = <int, int>{};
  final eb = <int, double>{};
  final stats = <String, int>{};
  for (var j = 0; j < ids.length; j++) {
    final z = (e[j] - med) / scale;
    final lvl = z < -1 ? 2.0 : (z > 1 ? fast : 1.0);
    final k = (lvl * kMid).toInt();
    kb[ids[j]] = k;
    eb[ids[j]] = e[j];
    final name = k == 2 * kMid ? 'calme' : (k == kMid ? 'normal' : 'intense');
    stats[name] = (stats[name] ?? 0) + 1;
  }
  return MusicGrid(m.beats, st, phase, bigK, blk, kb, eb, stats, 60 / m.periodS);
}

/// Début du plan carte : dernier début de bloc (phrase de 2 mesures) laissant ≥ mapDur.
double mapStart(MusicGrid g, double total, double mapDur) {
  final d = math.min(mapDur, 0.45 * total);
  double? last;
  for (var i = 0; i < g.beats.length; i++) {
    if ((i - g.phase) % g.blockBeats == 0 && g.beats[i] <= total - d) last = g.beats[i];
  }
  return last ?? total - d;
}

/// Coupes candidates à une cadence donnée : shift 0 = base, +1 deux fois plus lente,
/// −1 deux fois plus rapide. Pas de coupe avant 2,5 s (titre lisible).
List<bool> cutMask(MusicGrid g, int shift, double tEnd, double minShot) {
  final b = g.beats;
  int step(int k) => shift >= 0 ? k << shift : math.max(1, k >> -shift);
  final margin = tEnd < b.last ? 0.05 : 0.5 * minShot;
  final tMin = math.max(minShot, 2.5);
  return [
    for (var i = 0; i < b.length; i++)
      b[i] >= tMin && b[i] < tEnd - margin && (i - g.phase) % step(g.kb[g.blk[i]]!) == 0
  ];
}

int _count(List<bool> m) => m.where((v) => v).length;

/// Bornes de exactement `target` plans sur [0, tEnd].
/// Trop de plans : cadence 2× plus lente par endroits, d'abord dans les blocs calmes.
/// Pas assez : cadence jusqu'à 2× plus rapide, en divisant d'abord les plans les plus longs.
List<double> fitCuts(MusicGrid g, int target, double tEnd, double minShot) {
  final eb = g.eb, blk = g.blk, kb = g.kb, st = g.strength;
  var cut = cutMask(g, 0, tEnd, minShot);
  final n = _count(cut) + 1;
  if (n < target) {
    final fine = cutMask(g, -1, tEnd, minShot);
    final cand = [for (var i = 0; i < cut.length; i++) if (fine[i] && !cut[i]) i];
    final order = stableSorted(cand, (a, b) => compareKeys(
        [-kb[blk[a]]!, eb[blk[a]]!, -st[a]], [-kb[blk[b]]!, eb[blk[b]]!, -st[b]]));
    for (final i in order.take(target - n)) {
      cut[i] = true;
    }
  }
  var sh = 0;
  while (_count(cut) + 1 > target && sh < 6) {            // cadence 2× plus lente, sur la grille
    final nxt = cutMask(g, sh + 1, tEnd, minShot);
    final cand = [for (var i = 0; i < cut.length; i++) if (cut[i] && !nxt[i]) i];
    final excess = _count(cut) + 1 - target;
    if (excess <= cand.length) {
      final order = stableSorted(
          cand, (a, b) => compareKeys([eb[blk[a]]!, st[a]], [eb[blk[b]]!, st[b]]));
      for (final i in order.take(excess)) {
        cut[i] = false;
      }
      break;
    }
    cut = nxt;
    sh += 1;
  }
  while (_count(cut) + 1 > target && cut.contains(true)) {   // garde-fou : temps faibles
    var best = -1;
    for (var i = 0; i < cut.length; i++) {
      if (cut[i] && (best < 0 || st[i] < st[best])) best = i;
    }
    cut[best] = false;
  }
  return [0.0, for (var i = 0; i < cut.length; i++) if (cut[i]) g.beats[i], tEnd];
}

/// Lequel sacrifier quand il faut élaguer : une photo plutôt qu'une vidéo, sinon la moins
/// nette (photos) ou la plus courte (vidéos).
Media worse(Media a, Media b) {
  if (a.isVideo != b.isVideo) return a.isVideo ? b : a;
  if (a.isVideo) return a.duration < b.duration ? a : b;
  return a.sharp < b.sharp ? a : b;
}

class PlanOptions {
  final bool selection;
  final bool hasMap;
  final int videoFactor;
  final double minShot;
  final double minFast;
  final double mapDur;
  final int maxCuts;
  final int fps;

  const PlanOptions({
    this.selection = false,
    this.hasMap = true,
    this.videoFactor = 2,
    this.minShot = 1.5,
    this.minFast = 0.6,
    this.mapDur = 10.0,
    this.maxCuts = 4,
    this.fps = 30,
  });
}

class MontagePlan {
  final MusicGrid grid;

  /// Début du plan carte (= durée de la musique sans carte).
  final double tMap;

  /// Nombre de plans à la cadence normale, et nombre retenu.
  final int n0;
  final int target;

  /// Médias gardés (ordre chronologique) et écartés faute de place.
  final List<Media> kept;
  final List<Media> dropped;

  /// Nombre de plans tirés de chaque média, et cases de grille par plan.
  final Map<Media, int> reps;
  final Map<Media, int> weight;

  /// Ralenti appliqué (vidéos > 61 i/s).
  final Map<Media, double> slow;

  /// Plans dans l'ordre ; null = plan carte (le dernier).
  final List<Media?> shots;

  /// Bornes des plans (s) et nombre d'images par plan (quantification globale, sans dérive).
  final List<double> bounds;
  final List<int> nframes;

  const MontagePlan(this.grid, this.tMap, this.n0, this.target, this.kept, this.dropped, this.reps,
      this.weight, this.slow, this.shots, this.bounds, this.nframes);

  /// < 1 : plans raccourcis pour caser le pré-tri ; > 1 : plans allongés.
  double get ratio => n0 / target;
}

/// Plan complet, identique au bloc « plan de montage » de montage.py.
/// [media] : candidats au montage, triés chronologiquement (après tri des photos).
MontagePlan planMontage(List<Media> media, MusicAnalysis music, PlanOptions o) {
  media = List<Media>.of(media);
  final total = music.duration;
  final g = musicGrid(music, minShot: o.minShot, minFast: o.minFast);
  final tMap = o.hasMap ? mapStart(g, total, o.mapDur) : total;
  final slow = Map<Media, double>.identity();
  for (final m in media) {
    slow[m] = m.isVideo && m.fps > 61 ? math.min(m.fps / o.fps, 4.0) : 1.0;
  }
  final v = math.max(1, o.videoFactor);
  double usable(Media m) => m.duration * slow[m]!;       // durée à l'écran (ralentis inclus)
  var w = Map<Media, int>.identity();
  final cap = Map<Media, int>.identity();
  for (final m in media) {
    w[m] = m.isVideo && usable(m) >= 1.5 * v * o.minShot ? v : 1;
    cap[m] = m.isVideo
        ? math.max(1, math.min(o.maxCuts, (usable(m) / (1.5 * w[m]! * o.minShot)).toInt()))
        : 1;
  }
  final n0 = _count(cutMask(g, 0, tMap, o.minShot)) + 1;
  var need = w.values.fold<int>(0, (a, b) => a + b);
  var avail = n0;
  if (need > n0 && o.selection) {                          // pré-tri : on raccourcit (×0,5 au plus)
    avail = math.min(need, _count(cutMask(g, -1, tMap, o.minShot)) + 1);
  }
  final dropped = <Media>[];
  while (need > avail && media.length > 1) {               // trop de médias : dans la paire la plus
    final gaps = [for (var i = 0; i < media.length - 1; i++) media[i + 1].ts - media[i].ts];
    final i = argmin(gaps);                                // rapprochée, on retire le moins bon
    final d = worse(media[i], media[i + 1]);
    media.remove(d);
    dropped.add(d);
    need -= w.remove(d)!;
  }
  if (need > avail) {                                      // cas limite : une vidéo, musique courte
    w = Map<Media, int>.identity()..addEntries(media.map((m) => MapEntry(m, 1)));
    need = media.length;
  }
  final reps = Map<Media, int>.identity()..addEntries(media.map((m) => MapEntry(m, 1)));
  var spare = avail - need;
  while (spare > 0) {                                      // place en trop : vidéos redécoupées
    Media? best;
    for (final m in media) {
      if (m.isVideo && reps[m]! < cap[m]! && w[m]! <= spare) {
        if (best == null || usable(m) / reps[m]! > usable(best) / reps[best]!) best = m;
      }
    }
    if (best == null) break;
    reps[best] = reps[best]! + 1;
    spare -= w[best]!;
  }
  final target = avail - spare;                            // le reste : plans un peu plus longs
  final slots = fitCuts(g, target, tMap, o.minShot);
  final shots = <Media?>[for (final m in media) for (var r = 0; r < reps[m]!; r++) m];
  final idx = <int>[0];
  for (final m in shots) {
    idx.add(idx.last + w[m!]!);
  }
  if (slots.length != target + 1 || idx.last != target) {
    throw StateError('plan de montage incohérent');
  }
  final bounds = [for (final i in idx) slots[i]];
  if (o.hasMap) {
    bounds.add(total);
    shots.add(null);
  }
  final fr = [for (final b in bounds) pyRound(b * o.fps)];
  final nframes = [for (var i = 0; i < fr.length - 1; i++) fr[i + 1] - fr[i]];
  return MontagePlan(g, tMap, n0, target, media, dropped, reps, w, slow, shots, bounds, nframes);
}
