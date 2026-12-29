/// Deux temps, avec la timeline entre les deux :
///  - [analyseTrip] : médias → carte → tri → musique → plan → passages vidéo → [Project]
///  - [exportMontage] : photos, titre, textes, carte → timeline → rendu natif → galerie
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart' show DateTimeRange;
import 'package:montage_core/montage_core.dart';
import 'package:path_provider/path_provider.dart';

import '../l10n.dart';
import 'collect.dart';
import 'native.dart';
import 'project.dart';
import 'render_map.dart';
import 'render_title.dart';
import 'store.dart';

export 'project.dart';

/// L'export s'est arrêté parce que l'appli est passée en arrière-plan (iPhone) : il peut reprendre.
class ExportInterrupted implements Exception {
  const ExportInterrupted();
  @override
  String toString() => tr('Export interrompu : l\'appli est passée en arrière-plan',
      'Export interrupted: the app went to the background');
}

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
Future<MusicAnalysis> _analyseMusicAsync(String pcmPath) =>
    Isolate.run(() => analyseMusic(NativeEngine.readPcm(pcmPath)));

/// Durée de musique analysée au plus : au-delà, la suite du morceau est ignorée.
const double kMaxMusic = 1200;

Future<List<double>> _shakeAsync(String grayPath, int n) =>
    Isolate.run(() => shakeProfile(NativeEngine.readFrames(grayPath, n, 128, 64), 128, 64));

/// Analyse du voyage et plan automatique, prêt à retoucher dans la timeline.
///
/// [onStep] reçoit des étapes avec la progression d'ensemble (0..1) et des notes (progression
/// nulle) : collecte 0 → 40 %, musique 40 → 56 %, tremblement des vidéos 56 → 100 %.
Future<Project> analyseTrip({
  required Album source,
  Album? selection,
  DateTimeRange? range,
  required String musicUri,
  String musicName = '',
  required String title,
  MontageSettings s = const MontageSettings(),
  required StepCallback onStep,
}) async {
  void note(String m) => onStep(m, null);
  StepCallback span(double a, double b) =>
      (m, v) => onStep(m, v == null ? null : a + (b - a) * v.clamp(0.0, 1.0));

  final store = await ProjectStore.open();
  final id = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
  final work = Directory(store.workDir(id))..createSync(recursive: true);

  // 1. médias
  final col = await collect(source: source.path, selection: selection?.path, range: range, onStep: span(0, 0.40));
  if (selection != null) {
    final n = col.pool.where((m) => m.selected).length;
    note(tr('Pré-tri : $n médias, ${col.everything.length} au total pour la carte',
        'Hand-picked: $n items, ${col.everything.length} in all for the map'));
  }

  // 2. carte : tous les médias du voyage, avant tout tri
  var items = <MapPoint>[];
  if (s.map) {
    final r = dropJumps(mapItems(col.everything), s.maxJumpKm);
    items = r.kept;
    final pins = items.where((p) => p.kind == PointKind.pin).length;
    final jumps = r.droppedPins + r.droppedTrackPoints > 0;
    note(tr(
      'Carte : $pins médias localisés${jumps ? ', ignorés (saut > ${s.maxJumpKm.round()} km) : ${r.droppedPins} média(s), ${r.droppedTrackPoints} point(s) de trace' : ''}',
      'Map: $pins located items${jumps ? ', skipped (jump > ${s.maxJumpKm.round()} km): ${r.droppedPins} item(s), ${r.droppedTrackPoints} track point(s)' : ''}',
    ));
  }

  // 3. tri des photos
  var pool = col.pool;
  if (s.cull) {
    final c = cullPhotos(pool);
    pool = c.kept;
    note(tr('Tri : ${c.duplicates} photo(s) de rafale/doublon et ${c.blurred} floue(s) écartée(s)',
        'Culling: ${c.duplicates} burst/duplicate and ${c.blurred} blurry photo(s) skipped'));
  }
  if (pool.isEmpty) throw StateError(tr('Aucun média à monter', 'Nothing to edit'));
  final keptSet = Set<Media>.identity()..addAll(pool);
  final fps = chooseFps(pool);
  note(tr('Cadence : $fps images/s', 'Frame rate: $fps fps'));

  // 4. musique : décodée au fil de l'eau, puis analysée dans un isolate qui relit le fichier
  final decoding = tr('Lecture de la musique', 'Reading the song');
  onStep(decoding, 0.40);
  final pcmPath = '${work.path}/music.f32';
  final seconds = await NativeEngine.decodeAudio(musicUri, pcmPath,
      maxSeconds: kMaxMusic, onProgress: (v) => onStep(decoding, 0.40 + 0.12 * v));
  if (seconds < 20) {
    throw StateError(tr('Musique illisible ou trop courte (${seconds.toStringAsFixed(1)} s)',
        'The song cannot be read or is too short (${seconds.toStringAsFixed(1)} s)'));
  }
  if (seconds >= kMaxMusic - 1) {
    note(tr('Musique longue : seules les ${kMaxMusic ~/ 60} premières minutes sont utilisées',
        'Long song: only the first ${kMaxMusic ~/ 60} minutes are used'));
  }
  onStep(tr('Analyse du rythme', 'Finding the beat'), 0.52);
  final music = await _analyseMusicAsync(pcmPath);
  File(pcmPath).deleteSync();

  // 5. plan automatique
  final p = Project(
    id: id,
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
  p.musicName = musicName;
  p.replan();
  note(tr('${music.bpm.toStringAsFixed(1)} BPM → ${p.shots.length} plans${p.hasMap ? ' + carte' : ''}',
      '${music.bpm.toStringAsFixed(1)} BPM → ${p.shots.length} shots${p.hasMap ? ' + map' : ''}'));
  if (p.dropped.isNotEmpty) {
    note(tr('${p.dropped.length} média(s) écarté(s) faute de place dans la musique',
        '${p.dropped.length} item(s) left out: not enough music'));
  }

  // 6. passages vidéo : télémétrie GoPro, sinon tremblement image par image ; chaque vidéo
  // occupe une part de la barre proportionnelle à sa durée (les GoPro ne coûtent rien)
  final videos = <Media>[];
  for (final sh in p.shots) {
    if (sh.media.isVideo && !videos.any((v) => identical(v, sh.media))) videos.add(sh.media);
  }
  double weight(Media v) => v.tel == null && v.duration <= kMaxShakeAnalysis ? math.max(1.0, v.duration) : 0.0;
  final total = videos.fold(0.0, (s, v) => s + weight(v));
  var done = 0.0;
  onStep(tr('Plan de montage prêt', 'Edit plan ready'), 0.56);
  for (var k = 0; k < videos.length; k++) {
    final w = weight(videos[k]);
    final a = total > 0 ? 0.56 + 0.44 * done / total : 1.0;
    final b = total > 0 ? 0.56 + 0.44 * (done + w) / total : 1.0;
    await ensureCost(p, videos[k],
        onStep: span(a, b),
        label: tr('Analyse du tremblement (${k + 1}/${videos.length})', 'Measuring shake (${k + 1}/${videos.length})'));
    done += w;
  }
  onStep(tr('Terminé', 'Done'), 1);
  return p;
}

/// Coût de passage d'une vidéo (calculé une fois) : secousses au gyroscope et vitesse pour une
/// GoPro, sinon tremblement mesuré image par image ; vidéo trop longue : milieu du clip.
Future<void> ensureCost(Project p, Media m, {StepCallback? onStep, String? label}) async {
  if (!m.isVideo || p.cost.containsKey(m)) return;
  List<double>? cost = m.tel != null ? windowCost(m.tel!, m.duration) : null;
  final uri = p.uriOf(m);
  if (cost == null && uri != null && m.duration <= kMaxShakeAnalysis) {
    final text = '${label ?? tr('Analyse du tremblement', 'Measuring shake')} : ${m.name}';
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
    final m = p.effective(s);
    final ready = p.prepared[m];
    if (ready != null && !File(ready).existsSync()) p.prepared.remove(m);   // cache vidé par le système
    if (!m.isVideo && !p.prepared.containsKey(m) && !photos.any((x) => identical(x, m))) photos.add(m);
  }
  for (var i = 0; i < photos.length; i++) {
    onStep(tr('Préparation des photos (${i + 1}/${photos.length})', 'Preparing photos (${i + 1}/${photos.length})'),
        (i + 1) / photos.length);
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
      userAgent: 'EscaleTempo/0.5 (Flutter; github.com/syssouux/Escale)',
      onProgress: (v) => onStep(tr('Dessin de la carte', 'Drawing the map'), v),
    );
  }

  // 4. timeline
  final shots = <Map<String, Object?>>[];
  final hud = <Map<String, Object?>>[];
  for (var i = 0; i < p.shots.length; i++) {
    final s = p.shots[i];
    final m = p.effective(s);
    final n = fr[i];
    if (!m.isVideo) {
      shots.add({'type': 'image', 'path': p.prepared[m], 'frames': n});
      continue;
    }
    final c = cuts[i]!;
    shots.add({
      'type': 'video',
      'uri': p.uriOf(m),
      'start': c.start,
      'duration': c.src,
      'speed': c.speed,
      'fps': m.fps,
      'sound': s.sound && (c.speed - 1).abs() < 0.02,
      'frames': n,
    });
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

  // fondus enchaînés : la fin du plan précédent continue sous le plan qui apparaît
  final tails = <Map<String, Object?>>[];
  for (var i = 1; i <= p.shots.length; i++) {
    if (i == p.shots.length && map == null) break;
    final n = p.fadeFrames(i, fr);
    if (n <= 0) continue;
    final prev = shots[i - 1];
    final tail = <String, Object?>{'at': firsts[i], 'frames': n};
    if (prev['type'] == 'image') {
      tail.addAll({'type': 'image', 'path': prev['path']});
    } else {
      final m = p.effective(p.shots[i - 1]);
      final speed = prev['speed'] as double;
      final src = n / fps * speed;
      var st = (prev['start'] as double) + (prev['duration'] as double);
      if (st + src > m.duration - 0.05) st = math.max(0.0, m.duration - 0.05 - src);
      tail.addAll({'type': 'video', 'uri': prev['uri'], 'start': st, 'duration': src, 'speed': speed, 'fps': m.fps});
    }
    tails.add(tail);
  }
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
    'tails': tails,
    'duck': 0.3,
    'overlays': overlays,
    'hud': hud,
    if (map != null) 'map': {'start': firsts[p.shots.length], 'dir': map.framesDir, 'count': map.frameCount},
  };

  // 5. rendu natif puis galerie
  final String path;
  try {
    path = await NativeEngine.render(timeline, (v) => onStep(tr('Encodage de la vidéo', 'Encoding the video'), v));
  } on PlatformException catch (e) {
    if (e.code == 'interrupted') throw const ExportInterrupted();
    rethrow;
  }
  final first = p.shots.map((s) => s.media.ts).reduce(math.min);
  final d = DateTime.fromMillisecondsSinceEpoch((first * 1000).round());
  final safe = (title.isEmpty ? 'Escale Tempo' : title).replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  final name = '${d.year}-${d.month.toString().padLeft(2, '0')} - $safe.mp4';
  final uri = await NativeEngine.saveToGallery(path, name);
  note(tr('Montage enregistré : ${Platform.isIOS ? 'album Montages' : 'Films/Montages'}/$name',
      'Film saved: ${Platform.isIOS ? 'Montages album' : 'Movies/Montages'}/$name'));
  return MontageResult(uri, name, log);
}
