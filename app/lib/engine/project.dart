/// Projet de montage éditable : la timeline le modifie entre l'analyse et l'export.
///
/// Les plans sont mesurés en temps de la musique : chaque coupe tombe sur un temps, quelles
/// que soient les retouches (allonger, déplacer, insérer, retirer). La carte ferme le film.
library;

import 'dart:math' as math;

import 'package:montage_core/montage_core.dart';

class MontageSettings {
  final bool vertical;
  final bool hud;
  final bool map;
  final bool cull;
  final double maxJumpKm;
  final int videoFactor;

  /// Fournisseur de tuiles. tile.openstreetmap.org n'est permis que pour un usage personnel
  /// occasionnel : une appli publiée passe par un fournisseur avec clé.
  final String tileUrl;
  final String attribution;

  const MontageSettings({
    this.vertical = false,
    this.hud = true,
    this.map = true,
    this.cull = true,
    this.maxJumpKm = 500,
    this.videoFactor = 2,
    this.tileUrl = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    this.attribution = '© OpenStreetMap contributors',
  });
}

/// Coût neutre pour une vidéo sans analyse : passages pris au milieu du clip.
List<double> centerCost(double duration, {int pfps = 5}) {
  final n = (duration * pfps).ceil();
  return [for (var i = 0; i < n; i++) ((i / pfps) - duration / 2).abs() / math.max(duration, 1e-6)];
}

enum TextPos { top, center, bottom }

class Caption {
  String text;
  TextPos pos;
  Caption(this.text, [this.pos = TextPos.bottom]);
}

class Shot {
  Media media;

  /// Durée en temps de la musique.
  int beats;

  /// Vidéo : début du passage choisi à la main (s, temps du clip) ; null = le plus stable.
  double? start;

  /// Vitesse et altitude (vidéos GoPro).
  bool hud;

  Caption? caption;

  Shot(this.media, this.beats, {this.start, this.hud = false, this.caption});
}

/// Extrait vidéo : début et longueur dans le clip (s), vitesse de lecture (< 1 : ralenti).
class VideoCut {
  final double start;
  final double src;
  final double speed;
  const VideoCut(this.start, this.src, this.speed);
}

class Project {
  Project({
    required this.music,
    required this.musicUri,
    required this.fps,
    required this.w,
    required this.h,
    required this.candidates,
    required this.planPool,
    required this.culled,
    required this.uris,
    required this.mapItems,
    required this.settings,
    required this.selection,
    required this.workDir,
    required this.title,
    required this.dates,
  }) : beats = music.beats.isEmpty ? [0] : List.of(music.beats);

  // ── entrées fixes
  /// Morceau entier (le départ choisi est appliqué par [shifted]).
  final MusicAnalysis music;
  final String musicUri;
  final int fps;
  final int w;
  final int h;

  /// Tous les médias du voyage, chronologiques : ceux qu'on peut insérer ou échanger.
  final List<Media> candidates;

  /// Médias proposés au plan automatique (pré-tri, après le tri des photos).
  final List<Media> planPool;

  /// Photos écartées par le tri (rafales, flou) : proposées quand même, signalées.
  final Set<Media> culled;
  final Map<Media, String> uris;
  final List<MapPoint> mapItems;
  final MontageSettings settings;
  final bool selection;
  final String workDir;

  /// Coût de passage par vidéo (télémétrie ou tremblement) ; absent = milieu du clip.
  final cost = Map<Media, List<double>>.identity();

  /// Photos déjà préparées au format du film (réutilisées d'un export à l'autre).
  final prepared = Map<Media, String>.identity();

  // ── retouches
  String title;
  String dates;

  /// Départ dans la musique (s), toujours sur un temps.
  double musicStart = 0;

  /// Durée de la carte finale (s) ; 0 sans carte.
  double mapDur = 0;
  List<Shot> shots = [];

  /// Médias écartés par le dernier plan automatique faute de place.
  List<Media> dropped = [];

  /// Temps de la musique comptés depuis [musicStart]. L'indice 0 est le début du film.
  List<double> beats;

  bool get hasMap => mapItems.isNotEmpty;
  double get period => music.periodS;

  /// Musique disponible après le départ choisi (s).
  double get available => music.duration - musicStart;
  int get barBeats => 4;
  int get lastBeat => beats.length - 1;

  double timeAt(int k) => k <= 0 ? 0 : beats[math.min(k, lastBeat)];

  int get endBeat => shots.fold(0, (a, s) => a + s.beats);
  double get mapStartTime => timeAt(endBeat);
  double get duration => mapStartTime + (hasMap ? mapDur : 0);

  /// Début (s) de chaque plan.
  List<double> get starts {
    var k = 0;
    return [for (final s in shots) timeAt((k += s.beats) - s.beats)];
  }

  int _f(double t) => pyRound(t * fps);

  /// Images par plan (quantification globale, sans dérive) ; la carte en dernier.
  List<int> get frames {
    final out = <int>[];
    var prev = 0, k = 0;
    for (final s in shots) {
      k += s.beats;
      final f = _f(timeAt(k));
      out.add(f - prev);
      prev = f;
    }
    if (hasMap) out.add(_f(mapStartTime + mapDur) - prev);
    return out;
  }

  int get totalFrames => frames.fold(0, (a, b) => a + b);

  /// Le film tient-il dans la musique si les plans finissent au temps [end] ?
  bool fits(int end) => end <= lastBeat && timeAt(end) + (hasMap ? mapDur : 0) <= available + 1e-6;

  static bool hasTelemetry(Media m) => m.tel != null && m.tel!.gps.length > 1;
  bool hudFor(Media m) => settings.hud && hasTelemetry(m);
  int usage(Media m) => shots.where((s) => identical(s.media, m)).length;

  /// Ralenti des vidéos à haute cadence, comme le plan automatique.
  double slowOf(Media m) => m.isVideo && m.fps > 61 ? math.min(m.fps / fps, 4.0) : 1.0;

  /// Durée proposée pour un média inséré : la durée de photo la plus fréquente, ×2 en vidéo.
  int defaultBeats(Media m) {
    final counts = <int, int>{};
    for (final s in shots.where((s) => !s.media.isVideo)) {
      counts[s.beats] = (counts[s.beats] ?? 0) + 1;
    }
    var photo = counts.isEmpty ? math.max(1, (2.0 / period).round()) : counts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    photo = math.max(1, photo);
    return m.isVideo ? photo * 2 : photo;
  }

  // ── retouches : null si elle est faite, sinon la raison du refus

  static const _noRoom = 'Plus de musique : raccourcis ou retire d\'abord un autre plan';

  String? resize(int i, int delta) {
    final n = shots[i].beats + delta;
    if (n < 1) return 'Un plan dure au moins un temps';
    if (delta > 0 && !fits(endBeat + delta)) return _noRoom;
    shots[i].beats = n;
    return null;
  }

  String? remove(int i) {
    if (shots.length <= 1) return 'Le montage garde au moins un plan';
    shots.removeAt(i);
    return null;
  }

  String? insert(int at, Media m) {
    final b = defaultBeats(m);
    if (!fits(endBeat + b)) return _noRoom;
    shots.insert(at.clamp(0, shots.length), Shot(m, b, hud: hudFor(m)));
    return null;
  }

  void replace(int i, Media m) {
    final old = shots[i];
    shots[i] = Shot(m, old.beats, hud: hudFor(m), caption: old.caption);
  }

  void move(int from, int to) {
    final s = shots.removeAt(from);
    shots.insert(to.clamp(0, shots.length), s);
  }

  double get maxMapDur => math.max(0, available - mapStartTime);

  void setMapDur(double d) {
    if (hasMap) mapDur = d.clamp(math.min(3.0, maxMapDur), maxMapDur).toDouble();
  }

  // ── passages vidéo

  VideoCut cutFor(Media m, int frames, double start) {
    final out = frames / fps;
    var speed = 1 / slowOf(m);
    var src = out * speed;
    var st = start;
    final avail = m.duration - 0.05;
    if (src > avail) {                                    // clip trop court : léger ralenti
      src = math.max(0.1, avail);
      st = 0;
      speed = src / out;
    } else if (st + src > avail) {
      st = avail - src;
    }
    return VideoCut(math.max(0, st), src, speed);
  }

  /// Extrait de chaque plan vidéo : passage choisi à la main, sinon le plus stable, sans
  /// chevauchement entre les plans tirés du même clip.
  Map<int, VideoCut> videoCuts() {
    final fr = frames;
    final auto = <Media, List<int>>{};
    for (var i = 0; i < shots.length; i++) {
      final s = shots[i];
      if (s.media.isVideo && s.start == null) (auto[s.media] ??= []).add(i);
    }
    final autoStart = <int, double>{};
    for (final e in auto.entries) {
      final m = e.key;
      final srcMax = e.value.map((i) => fr[i] / fps / slowOf(m)).reduce(math.max);
      final starts = pickWindows(cost[m] ?? centerCost(m.duration), m.duration,
          math.min(srcMax, math.max(0.1, m.duration - 0.05)), e.value.length);
      for (var k = 0; k < e.value.length; k++) {
        autoStart[e.value[k]] = starts[math.min(k, starts.length - 1)];
      }
    }
    return {
      for (var i = 0; i < shots.length; i++)
        if (shots[i].media.isVideo) i: cutFor(shots[i].media, fr[i], shots[i].start ?? autoStart[i] ?? 0),
    };
  }

  // ── plan automatique et départ dans la musique

  /// Analyse musicale vue depuis [musicStart].
  MusicAnalysis shifted() {
    if (musicStart <= 0) return music;
    var i0 = music.beats.indexWhere((b) => b >= musicStart - 1e-6);
    if (i0 < 0) i0 = music.beats.length;
    return MusicAnalysis(
      [for (var i = i0; i < music.beats.length; i++) music.beats[i] - musicStart],
      music.strength.sublist(i0),
      music.loud.sublist(i0),
      music.periodS,
      music.duration - musicStart,
    );
  }

  /// Temps le plus proche de [t] (s, temps du morceau) pour démarrer la musique.
  double snapStart(double t) {
    if (t <= 0 || music.beats.isEmpty) return 0;
    var best = music.beats.first;
    for (final b in music.beats) {
      if ((b - t).abs() < (best - t).abs()) best = b;
    }
    return best;
  }

  /// Démarre la musique à [t] (s, sur un temps) et refait le plan ; rien ne change si le plan
  /// est impossible depuis ce point (musique restante trop courte).
  String? setMusicStart(double t) {
    final old = (musicStart, beats, shots, mapDur, dropped);
    musicStart = t;
    try {
      if (available < 20) throw StateError('moins de 20 s de musique');
      replan();
      if (shots.isEmpty || frames.any((n) => n <= 0)) throw StateError('plan vide');
      return null;
    } catch (_) {
      musicStart = old.$1;
      beats = old.$2;
      shots = old.$3;
      mapDur = old.$4;
      dropped = old.$5;
      return 'Impossible de démarrer la musique ici : pas assez de musique pour les médias';
    }
  }

  /// Refait le plan automatique (au départ choisi) : les retouches sont perdues.
  void replan() {
    final m = shifted();
    beats = m.beats.isEmpty ? [0] : List.of(m.beats);
    final plan = planMontage(planPool, m,
        PlanOptions(selection: selection, hasMap: hasMap, videoFactor: settings.videoFactor, fps: fps));
    applyPlan(plan);
  }

  /// Plans du plan automatique, convertis en nombres de temps.
  void applyPlan(MontagePlan plan) {
    int nearest(double t) {
      var lo = 0, hi = lastBeat;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (beats[mid] < t) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      if (lo > 0 && (t - beats[lo - 1]).abs() <= (beats[lo] - t).abs()) lo--;
      return lo;
    }

    shots = [];
    var prev = 0;
    for (var i = 0; i < plan.shots.length; i++) {
      final m = plan.shots[i];
      if (m == null) continue;
      var end = nearest(plan.bounds[i + 1]);
      if (end <= prev) end = prev + 1;
      shots.add(Shot(m, end - prev, hud: hudFor(m)));
      prev = end;
    }
    dropped = List.of(plan.dropped);
    mapDur = hasMap ? math.max(0.0, available - timeAt(prev)) : 0;
  }
}
