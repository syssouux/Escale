/// Deux temps, avec la timeline entre les deux :
///  - [analyseTrip] : médias → carte → tri → musique → plan → passages vidéo → [Project]
///  - [exportMontage] : photos, titre, textes, carte → timeline → rendu natif → galerie
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart' show DateTimeRange;
import 'package:montage_core/montage_core.dart';
import 'package:path_provider/path_provider.dart';

import 'collect.dart';
import 'native.dart';
import 'project.dart';
import 'render_map.dart';
import 'render_title.dart';

export 'project.dart';

class MontageResult {
  final String galleryUri;
  final String fileName;
  final List<String> log;
  const MontageResult(this.galleryUri, this.fileName, this.log);
}

String _hud(double kmh, double alt) => '${kmh.round()} km/h   ${alt.round()} m';

/// Cadence de sortie : 25 i/s si la majorité des vidéos (en durée) est filmée en 25/50/100/200
/// i/s (réglage anti-scintillement 50 Hz), sinon 30. Les deux divisent proprement les cadences
/// de leur famille, ralentis compris : la réduction de cadence ne garde que des images entières.
int chooseFps(List<Media> media) {
  double pal = 0, ntsc = 0;
  bool near(double v) => (v - v.roundToDouble()).abs() < 0.03 && v.round() >= 1;
  for (final m in media.where((m) => m.isVideo)) {
    if (near(m.fps / 25)) {
      pal += m.duration;
    } else if (near(m.fps / 30) || near(m.fps * 1.001 / 30)) {
      ntsc += m.duration;
    }
  }
  return pal > ntsc ? 25 : 30;
}

/// Au-delà (20 min), l'analyse image par image serait trop longue : passage pris au milieu.
/// 20 min à 5 i/s = 6000 images de 8 Ko, soit 48 Mo, lues dans l'isolate d'analyse.
const double kMaxShakeAnalysis = 1200;

// Calculs lourds en isolate. Chaque closure est créée dans une petite fonction où seuls ses
// arguments sont visibles : créée dans une grande fonction, elle emporterait tout son contexte
// (rappels vers l'interface compris, intransmissibles) et Isolate.run échouerait.
Future<MusicAnalysis> _analyseMusicAsync(Float32List pcm) => Isolate.run(() => analyseMusic(pcm));

Future<List<double>> _shakeAsync(String grayPath, int n) =>
    Isolate.run(() => shakeProfile(NativeEngine.readFrames(grayPath, n, 128, 64), 128, 64));

/// Analyse du voyage et plan automatique, prêt à retoucher dans la timeline.
Future<Project> analyseTrip({
  required Album source,
  Album? selection,
  DateTimeRange? range,
  required String musicUri,
  required String title,
  MontageSettings s = const MontageSettings(),
  required StepCallback onStep,
}) async {
  void note(String m) => onStep(m, null);

  final cache = await getApplicationCacheDirectory();
  final work = Directory('${cache.path}/montage');
  if (work.existsSync()) work.deleteSync(recursive: true);
  work.createSync(recursive: true);

  // 1. médias
  final col = await collect(source: source.path, selection: selection?.path, range: range, onStep: onStep);
  if (selection != null) {
    note('Pré-tri : ${col.pool.where((m) => m.selected).length} médias, '
        '${col.everything.length} au total pour la carte');
  }

  // 2. carte : tous les médias du voyage, avant tout tri
  var items = <MapPoint>[];
  if (s.map) {
    final r = dropJumps(mapItems(col.everything), s.maxJumpKm);
    items = r.kept;
    final pins = items.where((p) => p.kind == PointKind.pin).length;
    note('Carte : $pins médias localisés'
        '${r.droppedPins + r.droppedTrackPoints > 0 ? ', ignorés (saut > ${s.maxJumpKm.round()} km) : ${r.droppedPins} média(s), ${r.droppedTrackPoints} point(s) de trace' : ''}');
  }

  // 3. tri des photos
  var pool = col.pool;
  if (s.cull) {
    final c = cullPhotos(pool);
    pool = c.kept;
    note('Tri : ${c.duplicates} photo(s) de rafale/doublon et ${c.blurred} floue(s) écartée(s)');
  }
  if (pool.isEmpty) throw StateError('Aucun média à monter');
  final keptSet = Set<Media>.identity()..addAll(pool);
  final fps = chooseFps(pool);
  note('Cadence : $fps images/s');

  // 4. musique
  onStep('Analyse de la musique…', null);
  final pcm = await NativeEngine.decodeAudio(musicUri, '${work.path}/music.f32');
  final music = await _analyseMusicAsync(pcm);

  // 5. plan automatique
  final p = Project(
    music: music,
    musicUri: musicUri,
    fps: fps,
    w: s.vertical ? 1080 : 1920,
    h: s.vertical ? 1920 : 1080,
    candidates: col.everything,
    planPool: pool,
    culled: Set<Media>.identity()..addAll(col.pool.where((m) => !m.isVideo && !keptSet.contains(m))),
    uris: col.uris,
    mapItems: items,
    settings: s,
    selection: selection != null,
    workDir: work.path,
    title: title,
    dates: monthRange([for (final m in pool) m.ts]),
  );
  p.replan();
  note('${music.bpm.toStringAsFixed(1)} BPM → ${p.shots.length} plans${p.hasMap ? ' + carte' : ''}');
  if (p.dropped.isNotEmpty) note('${p.dropped.length} média(s) écarté(s) faute de place dans la musique');

  // 6. passages vidéo : télémétrie GoPro, sinon tremblement image par image
  final videos = <Media>[];
  for (final sh in p.shots) {
    if (sh.media.isVideo && !videos.any((v) => identical(v, sh.media))) videos.add(sh.media);
  }
  for (var k = 0; k < videos.length; k++) {
    await ensureCost(p, videos[k], onStep: onStep, label: 'Analyse du tremblement (${k + 1}/${videos.length})');
  }
  return p;
}

/// Coût de passage d'une vidéo (calculé une fois) : secousses au gyroscope et vitesse pour une
/// GoPro, sinon tremblement mesuré image par image ; vidéo trop longue : milieu du clip.
Future<void> ensureCost(Project p, Media m, {StepCallback? onStep, String? label}) async {
  if (!m.isVideo || p.cost.containsKey(m)) return;
  List<double>? cost = m.tel != null ? windowCost(m.tel!, m.duration) : null;
  final uri = p.uris[m];
  if (cost == null && uri != null && m.duration <= kMaxShakeAnalysis) {
    final text = '${label ?? 'Analyse du tremblement'} : ${m.name}';
    onStep?.call(text, 0);
    try {
      final gray = '${p.workDir}/shake.gray';
      final n = await NativeEngine.videoFrames(uri, gray, onProgress: (v) => onStep?.call(text, v));
      final shake = await _shakeAsync(gray, n);
      if (shake.isNotEmpty) cost = shake;
    } catch (_) {
      // décodeur indisponible pour ce format : passage pris au milieu
    }
  }
  p.cost[m] = cost ?? centerCost(m.duration);
}

/// Encode le montage tel qu'il est dans la timeline et l'enregistre dans la galerie.
Future<MontageResult> exportMontage(Project p, {required StepCallback onStep}) async {
  final log = <String>[];
  void note(String m) {
    log.add(m);
    onStep(m, null);
  }

  final cache = await getApplicationCacheDirectory();
  final work = p.workDir;
  Directory(work).createSync(recursive: true);
  final w = p.w, h = p.h, fps = p.fps;
  final fr = p.frames;
  final cuts = p.videoCuts();
  final firsts = <int>[0];
  for (final n in fr) {
    firsts.add(firsts.last + n);
  }

  // 1. photos au format du film (fond flou, orientation, contraste), gardées d'un export à l'autre
  final photos = <Media>[];
  for (final s in p.shots) {
    if (!s.media.isVideo && !p.prepared.containsKey(s.media) && !photos.any((m) => identical(m, s.media))) {
      photos.add(s.media);
    }
  }
  for (var i = 0; i < photos.length; i++) {
    onStep('Préparation des photos (${i + 1}/${photos.length})', (i + 1) / photos.length);
    final out = '$work/img_${p.prepared.length.toString().padLeft(4, '0')}.jpg';
    await NativeEngine.prepareImage(p.uris[photos[i]]!, out, w, h);
    p.prepared[photos[i]] = out;
  }

  // 2. titre sur le premier plan, textes ajoutés sur les plans
  final overlays = <Map<String, Object?>>[];
  final title = p.title.trim();
  if (title.isNotEmpty || p.dates.trim().isNotEmpty) {
    final path = '$work/title.png';
    await renderTitlePng(path, w, h, title, p.dates.trim());
    overlays.add({'path': path, 'start': 0, 'frames': math.min(fr.first, (4.5 * fps).toInt()), 'fade': (0.4 * fps).round()});
  }
  for (var i = 0; i < p.shots.length; i++) {
    final c = p.shots[i].caption;
    if (c == null || c.text.trim().isEmpty) continue;
    final path = '$work/text_$i.png';
    await renderCaptionPng(path, w, h, c.text.trim(), c.pos.index);
    overlays.add({'path': path, 'start': firsts[i], 'frames': fr[i], 'fade': (0.3 * fps).round()});
  }

  // 3. carte animée
  MapRender? map;
  if (p.hasMap) {
    final dir = Directory('$work/map');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    map = await renderMap(
      items: p.mapItems,
      w: w,
      h: h,
      frames: fr.last,
      dir: dir.path,
      tileCache: Directory('${cache.path}/tiles'),
      tileUrl: p.settings.tileUrl,
      attribution: p.settings.attribution,
      userAgent: 'Escale/0.4 (appli perso)',
      onProgress: (v) => onStep('Dessin de la carte', v),
    );
  }

  // 4. timeline
  final shots = <Map<String, Object?>>[];
  final hud = <Map<String, Object?>>[];
  for (var i = 0; i < p.shots.length; i++) {
    final s = p.shots[i];
    final m = s.media;
    final n = fr[i];
    if (!m.isVideo) {
      shots.add({'type': 'image', 'path': p.prepared[m], 'frames': n});
      continue;
    }
    final c = cuts[i]!;
    shots.add({'type': 'video', 'uri': p.uris[m], 'start': c.start, 'duration': c.src, 'speed': c.speed, 'frames': n});
    final tel = m.tel;
    if (s.hud && tel != null && tel.gps.length > 1) {
      hud.add({
        'start': firsts[i],
        'values': [
          for (var j = 0; j < n; j++)
            if (tel.at(c.start + j / fps * c.speed) case (final kmh, final alt)) _hud(kmh, alt) else ''
        ],
      });
    }
  }
  if (map != null) shots.add({'type': 'image', 'path': map.basePath, 'frames': fr.last});
  final total = firsts.last;
  final timeline = <String, Object?>{
    'width': w,
    'height': h,
    'fps': fps,
    'output': '$work/montage.mp4',
    'music': p.musicUri,
    'musicStart': p.musicStart,
    'totalFrames': total,
    'fadeVideo': 1.5,
    'fadeAudio': 2.5,
    'shots': shots,
    'overlays': overlays,
    'hud': hud,
    if (map != null) 'map': {'start': firsts[p.shots.length], 'dir': map.framesDir, 'count': map.frameCount},
  };

  // 5. rendu natif puis galerie
  final path = await NativeEngine.render(timeline, (v) => onStep('Encodage de la vidéo', v));
  final first = p.shots.map((s) => s.media.ts).reduce(math.min);
  final d = DateTime.fromMillisecondsSinceEpoch((first * 1000).round());
  final safe = (title.isEmpty ? 'Escale' : title).replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  final name = '${d.year}-${d.month.toString().padLeft(2, '0')} - $safe.mp4';
  final uri = await NativeEngine.saveToGallery(path, name);
  note('Montage enregistré : ${Platform.isIOS ? 'album Montages' : 'Films/Montages'}/$name');
  return MontageResult(uri, name, log);
}
