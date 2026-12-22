/// Ce dont la timeline a besoin hors de Dart : vignettes, aperçus d'extraits, lecture de la
/// musique, analyse et export. Remplacé par des faux dans les tests d'interface.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:montage_core/montage_core.dart';
import 'package:photo_manager/photo_manager.dart';

import '../engine/collect.dart' show StepCallback;
import '../engine/live.dart';
import '../engine/native.dart';
import '../engine/store.dart';
import '../engine/pipeline.dart';

abstract class TimelineServices {
  /// Vignette d'un média (~320 px), ou null.
  Future<Uint8List?> thumb(Media m);

  /// Images d'aperçu d'un extrait (6 par seconde de clip), chemins dans l'ordre.
  Future<List<String>> clipFrames(Project p, Media m, VideoCut c);

  Future<void> musicPlay(String uri, double at);
  Future<void> musicPause();

  /// Position de la musique (s, temps du morceau).
  Future<double> musicPosition();

  /// Coût de passage d'une vidéo ajoutée à la main (télémétrie ou tremblement).
  Future<void> analyse(Project p, Media m);

  Future<MontageResult> export(Project p, StepCallback onStep);
  Future<void> openVideo(String uri);

  /// Vidéo d'une photo animée (extraite une fois), ou null si la photo est fixe.
  Future<LiveVideo?> live(Project p, Media photo);

  /// Enregistre le projet (pour le rouvrir sans refaire l'analyse).
  Future<void> save(Project p);
}

/// Images par seconde de clip dans les aperçus.
const kPreviewFps = 6;

class NativeTimelineServices implements TimelineServices {
  final _thumbs = <String, Future<Uint8List?>>{};
  final _clips = <String, Future<List<String>>>{};
  Future<void> _queue = Future.value();

  @override
  Future<Uint8List?> thumb(Media m) => _thumbs[m.id] ??= () async {
        final a = await AssetEntity.fromId(m.id);
        return a?.thumbnailDataWithSize(const ThumbnailSize(320, 320));
      }();

  @override
  Future<List<String>> clipFrames(Project p, Media m, VideoCut c) {
    final key = '${m.id}|${c.start.toStringAsFixed(2)}|${c.src.toStringAsFixed(2)}';
    return _clips[key] ??= _serial(() async {
      final dir = '${p.workDir}/preview/${key.hashCode.toUnsigned(32).toRadixString(16)}';
      final uri = p.uriOf(m);
      if (uri == null) return <String>[];
      final n = await NativeEngine.videoPreview(uri, dir, c.start, c.src, fps: kPreviewFps);
      return [
        for (var i = 0; i < n; i++)
          if (File('$dir/f_${i.toString().padLeft(3, '0')}.jpg').existsSync()) '$dir/f_${i.toString().padLeft(3, '0')}.jpg'
      ];
    });
  }

  /// Un aperçu à la fois : le moteur natif n'est pas submergé et les premiers plans arrivent vite.
  Future<T> _serial<T>(Future<T> Function() job) {
    final c = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        c.complete(await job());
      } catch (e, st) {
        c.completeError(e, st);
      }
    });
    return c.future;
  }

  @override
  Future<void> musicPlay(String uri, double at) => NativeEngine.musicPlay(uri, at);

  @override
  Future<void> musicPause() => NativeEngine.musicPause();

  @override
  Future<double> musicPosition() => NativeEngine.musicPosition();

  @override
  Future<void> analyse(Project p, Media m) => ensureCost(p, m);

  @override
  Future<MontageResult> export(Project p, StepCallback onStep) => exportMontage(p, onStep: onStep);

  @override
  Future<void> openVideo(String uri) => NativeEngine.openVideo(uri);

  @override
  Future<LiveVideo?> live(Project p, Media photo) async {
    final store = await ProjectStore.open();
    return liveVideoOf(p, photo, store.projectDir(p.id));
  }

  @override
  Future<void> save(Project p) async => (await ProjectStore.open()).save(p);
}
