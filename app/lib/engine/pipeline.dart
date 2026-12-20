/// Orchestration : médias → carte → tri → musique → plan → passages → photos, titre, carte
/// → timeline → rendu natif → galerie. Même enchaînement que montage.py.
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
import 'render_map.dart';
import 'render_title.dart';

class MontageSettings {
  final bool vertical;
  final bool hud;
  final bool map;
  final bool cull;
  final double maxJumpKm;
  final int videoFactor;

  /// Fournisseur de tuiles. tile.openstreetmap.org n'est permis que pour un usage personnel
  /// occasionnel : avant de publier l'appli, passer à un fournisseur avec clé.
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

class MontageResult {
  final String galleryUri;
  final String fileName;
  final List<String> log;
  const MontageResult(this.galleryUri, this.fileName, this.log);
}

/// Coût neutre pour une vidéo sans télémétrie : passages pris au milieu du clip.
List<double> centerCost(double duration, {int pfps = 5}) {
  final n = (duration * pfps).ceil();
  return [for (var i = 0; i < n; i++) ((i / pfps) - duration / 2).abs() / math.max(duration, 1e-6)];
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
// arguments sont visibles : créée dans buildMontage, elle emporterait tout son contexte
// (rappels vers l'interface compris, intransmissibles) et Isolate.run échouerait.
Future<MusicAnalysis> _analyseMusicAsync(Float32List pcm) => Isolate.run(() => analyseMusic(pcm));

Future<List<double>> _shakeAsync(String grayPath, int n) =>
    Isolate.run(() => shakeProfile(NativeEngine.readFrames(grayPath, n, 128, 64), 128, 64));

Future<MontageResult> buildMontage({
  required Album source,
  Album? selection,
  DateTimeRange? range,
  required String musicUri,
  required String title,
  MontageSettings s = const MontageSettings(),
  required StepCallback onStep,
}) async {
  final log = <String>[];
  void note(String m) {
    log.add(m);
    onStep(m, null);
  }

  final cache = await getApplicationCacheDirectory();
  final work = Directory('${cache.path}/montage');
  if (work.existsSync()) work.deleteSync(recursive: true);
  work.createSync(recursive: true);
  final w = s.vertical ? 1080 : 1920, h = s.vertical ? 1920 : 1080;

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
  final dates = monthRange([for (final m in pool) m.ts]);
  final fps = chooseFps(pool);
  note('Cadence : $fps images/s');

  // 4. musique
  onStep('Analyse de la musique…', null);
  final pcm = await NativeEngine.decodeAudio(musicUri, '${work.path}/music.f32');
  final music = await _analyseMusicAsync(pcm);

  // 5. plan
  final plan = planMontage(pool, music,
      PlanOptions(selection: selection != null, hasMap: items.isNotEmpty, videoFactor: s.videoFactor, fps: fps));
  final nShots = plan.shots.where((m) => m != null).length;
  note('${music.bpm.toStringAsFixed(1)} BPM → $nShots plans${items.isNotEmpty ? ' + carte' : ''}'
      '${plan.ratio < 0.97 ? ', durées ×${plan.ratio.toStringAsFixed(2)} pour caser le pré-tri' : ''}');
  if (plan.dropped.isNotEmpty) {
    note('${plan.dropped.length} média(s) écarté(s) faute de place dans la musique');
  }

  // 6. passages vidéo : télémétrie GoPro (secousse au gyroscope, vitesse), sinon tremblement
  //    mesuré image par image (corrélation de phase) ; vidéo trop longue : milieu du clip
  final starts = Map<Media, List<double>>.identity();
  final videos = plan.kept.where((m) => m.isVideo).toList();
  for (var k = 0; k < videos.length; k++) {
    final m = videos[k];
    final lens = [
      for (var i = 0; i < plan.shots.length; i++)
        if (identical(plan.shots[i], m)) plan.nframes[i] / fps
    ];
    final srcLen = lens.reduce(math.max) / plan.slow[m]!;
    List<double>? cost = m.tel != null ? windowCost(m.tel!, m.duration) : null;
    if (cost == null && m.duration <= kMaxShakeAnalysis) {
      final label = 'Analyse du tremblement (${k + 1}/${videos.length}) : ${m.name}';
      onStep(label, 0);
      try {
        final gray = '${work.path}/shake.gray';
        final n = await NativeEngine.videoFrames(col.uris[m]!, gray, onProgress: (p) => onStep(label, p));
        final shake = await _shakeAsync(gray, n);
        if (shake.isNotEmpty) cost = shake;
      } catch (_) {
        // décodeur indisponible pour ce format : passage pris au milieu
      }
    }
    starts[m] = pickWindows(cost ?? centerCost(m.duration), m.duration, srcLen, plan.reps[m]!);
  }

  // 7. photos au format de la vidéo (fond flou, orientation, contraste)
  final prepared = Map<Media, String>.identity();
  final photos = plan.kept.where((m) => !m.isVideo).toList();
  for (var i = 0; i < photos.length; i++) {
    onStep('Préparation des photos (${i + 1}/${photos.length})', (i + 1) / photos.length);
    final out = '${work.path}/img_${i.toString().padLeft(3, '0')}.jpg';
    await NativeEngine.prepareImage(col.uris[photos[i]]!, out, w, h);
    prepared[photos[i]] = out;
  }

  // 8. titre
  final titlePath = '${work.path}/title.png';
  await renderTitlePng(titlePath, w, h, title, dates);

  // 9. carte animée
  MapRender? map;
  if (items.isNotEmpty) {
    map = await renderMap(
      items: items,
      w: w,
      h: h,
      frames: plan.nframes.last,
      dir: '${work.path}/map',
      tileCache: Directory('${cache.path}/tiles'),
      tileUrl: s.tileUrl,
      attribution: s.attribution,
      userAgent: 'Escale/0.3 (appli perso)',
      onProgress: (p) => onStep('Dessin de la carte', p),
    );
  }

  // 10. timeline
  final shots = <Map<String, Object?>>[];
  final hud = <Map<String, Object?>>[];
  final used = Map<Media, int>.identity();
  var frame = 0;
  var mapStart = -1;
  for (var i = 0; i < plan.shots.length; i++) {
    final m = plan.shots[i];
    final n = plan.nframes[i];
    if (m == null) {
      mapStart = frame;
      shots.add({'type': 'image', 'path': map!.basePath, 'frames': n});
    } else if (!m.isVideo) {
      shots.add({'type': 'image', 'path': prepared[m], 'frames': n});
    } else {
      final k = used[m] ?? 0;
      used[m] = k + 1;
      var st = starts[m]![k];
      final out = n / fps;
      var speed = 1 / plan.slow[m]!;
      var src = out * speed;
      final avail = m.duration - 0.05;
      if (src > avail) {                                  // clip trop court : léger ralenti
        src = math.max(0.1, avail);
        st = 0;
        speed = src / out;
      } else if (st + src > avail) {
        st = math.max(0, avail - src);
      }
      shots.add({'type': 'video', 'uri': col.uris[m], 'start': st, 'duration': src, 'speed': speed, 'frames': n});
      final tel = m.tel;
      if (s.hud && tel != null && tel.gps.length > 1) {
        hud.add({
          'start': frame,
          'values': [
            for (var j = 0; j < n; j++)
              if (tel.at(st + j / fps * speed) case (final kmh, final alt)) _hud(kmh, alt)
          ],
        });
      }
    }
    frame += n;
  }
  final out = '${work.path}/montage.mp4';
  final timeline = <String, Object?>{
    'width': w,
    'height': h,
    'fps': fps,
    'output': out,
    'music': musicUri,
    'totalFrames': frame,
    'fadeVideo': 1.5,
    'fadeAudio': 2.5,
    'shots': shots,
    'title': {'path': titlePath, 'frames': math.min(plan.nframes.first, (4.5 * fps).toInt()), 'fade': (0.4 * fps).round()},
    'hud': hud,
    if (map != null) 'map': {'start': mapStart, 'dir': map.framesDir, 'count': map.frameCount},
  };

  // 11. rendu natif puis galerie
  final path = await NativeEngine.render(timeline, (p) => onStep('Encodage de la vidéo', p));
  final first = pool.first.ts;
  final d = DateTime.fromMillisecondsSinceEpoch((first * 1000).round());
  final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  final name = '${d.year}-${d.month.toString().padLeft(2, '0')} - $safe.mp4';
  final uri = await NativeEngine.saveToGallery(path, name);
  note('Montage enregistré : ${Platform.isIOS ? 'album Montages' : 'Films/Montages'}/$name');
  return MontageResult(uri, name, log);
}
