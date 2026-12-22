/// Projet de montage éditable : la timeline le modifie entre l'analyse et l'export.
///
/// Les plans sont mesurés en temps de la musique : chaque coupe tombe sur un temps, quelles
/// que soient les retouches (allonger, déplacer, insérer, retirer). La carte ferme le film.
library;

import 'dart:math' as math;

import 'package:montage_core/montage_core.dart';
import '../l10n.dart';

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

  /// Son d'origine de la vidéo (la musique s'atténue pendant le plan).
  bool sound;

  /// Fondu enchaîné depuis le plan précédent (sinon coupe franche).
  bool fadeIn;

  /// Photo animée (Live Photo, photo animée Android) : sa vidéo remplace la photo.
  bool live;

  Shot(this.media, this.beats,
      {this.start, this.hud = false, this.caption, this.sound = false, this.fadeIn = false, this.live = false});

  Shot copy() => Shot(media, beats,
      start: start,
      hud: hud,
      caption: caption == null ? null : Caption(caption!.text, caption!.pos),
      sound: sound,
      fadeIn: fadeIn,
      live: live);
}

/// Vidéo d'une photo animée, extraite dans le dossier du projet.
class LiveVideo {
  final Media video;
  final String uri;
  const LiveVideo(this.video, this.uri);
}

/// État retouchable du projet, pour annuler et rétablir.
class ProjectState {
  final List<Shot> shots;
  final double musicStart;
  final List<double> beats;
  final double mapDur;
  final bool mapFade;
  final String title;
  final String dates;
  final List<Media> dropped;
  final int w;
  final int h;
  const ProjectState(this.shots, this.musicStart, this.beats, this.mapDur, this.mapFade, this.title, this.dates,
      this.dropped, this.w, this.h);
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
    String? id,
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
  })  : id = id ?? DateTime.now().millisecondsSinceEpoch.toRadixString(36),
        beats = music.beats.isEmpty ? [0] : List.of(music.beats);

  /// Identifiant du projet enregistré (dossier de travail, sauvegarde).
  final String id;

  // ── entrées fixes
  /// Morceau entier (le départ choisi est appliqué par [shifted]).
  final MusicAnalysis music;
  final String musicUri;
  final int fps;

  /// Définition du film (1080p ou 4K, horizontal ou vertical).
  int w;
  int h;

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

  /// Vidéos des photos animées déjà extraites.
  final liveVideos = Map<Media, LiveVideo>.identity();

  /// Musique affichée dans l'accueil (nom du fichier).
  String musicName = '';

  /// Fondu enchaîné vers la carte finale.
  bool mapFade = false;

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

  /// Média réellement monté : la vidéo d'une photo animée si elle est choisie.
  Media effective(Shot s) => (s.live ? liveVideos[s.media]?.video : null) ?? s.media;
  String? uriOf(Media m) => uris[m] ?? liveVideos.values.where((l) => identical(l.video, m)).firstOrNull?.uri;

  bool get isUhd => math.max(w, h) >= 3840;
  void setResolution({required bool uhd}) {
    final v = settings.vertical;
    final (nw, nh) = uhd ? (v ? (2160, 3840) : (3840, 2160)) : (v ? (1080, 1920) : (1920, 1080));
    if (nw == w && nh == h) return;
    w = nw;
    h = nh;
    prepared.clear();                                     // photos à refaire à la bonne taille
  }

  /// Durée d'un fondu enchaîné vers le plan [i] (images) : un temps, au plus 0,8 s et la
  /// moitié des deux plans. Le plan [shots.length] est la carte.
  int fadeFrames(int i, [List<int>? fr]) {
    if (i <= 0 || i > shots.length) return 0;
    if (i < shots.length ? !shots[i].fadeIn : !(hasMap && mapFade)) return 0;
    final f = fr ?? frames;
    return math.min((math.min(period, 0.8) * fps).round(), math.min(f[i] ~/ 2, f[i - 1] ~/ 2));
  }

  /// Son d'origine possible : vidéo lue à vitesse normale.
  bool canSound(int i) {
    final m = effective(shots[i]);
    if (!m.isVideo) return false;
    final c = videoCuts()[i];
    return c != null && (c.speed - 1).abs() < 0.02;
  }

  ProjectState snapshot() => ProjectState([for (final s in shots) s.copy()], musicStart, List.of(beats), mapDur,
      mapFade, title, dates, List.of(dropped), w, h);

  void restore(ProjectState st) {
    shots = [for (final s in st.shots) s.copy()];
    musicStart = st.musicStart;
    beats = List.of(st.beats);
    mapDur = st.mapDur;
    mapFade = st.mapFade;
    title = st.title;
    dates = st.dates;
    dropped = List.of(st.dropped);
    if (st.w != w || st.h != h) {
      w = st.w;
      h = st.h;
      prepared.clear();
    }
  }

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

  static String get _noRoom => tr('Plus de musique : raccourcis ou retire d\'abord un autre plan',
      'Out of music: shorten or remove another shot first');

  String? resize(int i, int delta) {
    final n = shots[i].beats + delta;
    if (n < 1) return tr('Un plan dure au moins un temps', 'A shot lasts at least one beat');
    if (delta > 0 && !fits(endBeat + delta)) return _noRoom;
    shots[i].beats = n;
    return null;
  }

  String? remove(int i) {
    if (shots.length <= 1) return tr('Le montage garde au moins un plan', 'The film keeps at least one shot');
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
    shots[i] = Shot(m, old.beats, hud: hudFor(m), caption: old.caption, fadeIn: old.fadeIn);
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
      final m = effective(s);
      if (m.isVideo && s.start == null) (auto[m] ??= []).add(i);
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
        if (effective(shots[i]).isVideo) i: cutFor(effective(shots[i]), fr[i], shots[i].start ?? autoStart[i] ?? 0),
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
      return tr('Impossible de démarrer la musique ici : pas assez de musique pour les médias',
          'Cannot start the song here: not enough music left');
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
