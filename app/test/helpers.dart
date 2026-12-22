/// Projet synthétique partagé par les tests du modèle et de la timeline.
library;

import 'dart:math' as math;

import 'package:escale/engine/project.dart';
import 'package:montage_core/montage_core.dart';

/// Morceau synthétique : 120 BPM, 2 min, couplets calmes et refrains forts.
MusicAnalysis song({double seconds = 120}) {
  final beats = [for (var t = 0.25; t < seconds; t += 0.5) t];
  final strength = [for (var i = 0; i < beats.length; i++) 1 + 0.5 * math.sin(i / 7) + (i % 4 == 0 ? 0.8 : 0)];
  final loud = [for (var i = 0; i < beats.length; i++) -20 + 8 * math.sin(i / 40)];
  return MusicAnalysis(beats, strength, loud, 0.5, seconds);
}

Project project({bool map = true}) {
  final t0 = DateTime(2025, 8, 3, 9).millisecondsSinceEpoch / 1000;
  final media = <Media>[
    for (var i = 0; i < 24; i++) Media(id: 'p$i', name: 'IMG_$i.jpg', ts: t0 + i * 600),
    Media(id: 'v1', name: 'GX01.MP4', ts: t0 + 3000, isVideo: true, duration: 40, fps: 30),
    Media(id: 'v2', name: 'GX02.MP4', ts: t0 + 9000, isVideo: true, duration: 12, fps: 120),
  ]..sort((a, b) => a.ts.compareTo(b.ts));
  final p = Project(
    music: song(),
    musicUri: 'file:///musique.flac',
    fps: 30,
    w: 1920,
    h: 1080,
    candidates: media,
    planPool: media.where((m) => m.id != 'p3').toList(),
    culled: Set<Media>.identity()..add(media.firstWhere((m) => m.id == 'p3')),
    uris: {for (final m in media) m: 'content://${m.id}'},
    mapItems: map ? const [MapPoint(57.4, -6.2, PointKind.pin, null)] : const [],
    settings: const MontageSettings(),
    selection: false,
    workDir: '/tmp',
    title: 'Skye',
    dates: 'Août 2025',
  );
  p.replan();
  return p;
}

