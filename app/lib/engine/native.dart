/// Pont vers le moteur natif (Kotlin / Media3 sur Android, Swift / AVFoundation sur iOS).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

class NativeEngine {
  static const _ch = MethodChannel('montage/engine');
  static const _progress = EventChannel('montage/progress');

  /// Sélecteur de fichier audio du système → (uri, nom affiché), ou null si annulé.
  static Future<(String, String)?> pickMusic() async {
    final r = await _ch.invokeMapMethod<String, Object?>('pickMusic');
    if (r == null) return null;
    return (r['uri'] as String, (r['name'] as String?) ?? 'musique');
  }

  /// Décode la musique en PCM mono float 22 050 Hz dans [outPath] (lire avec [readPcm]), sans
  /// dépasser [maxSeconds]. [onProgress] reçoit 0..1. Renvoie la durée écrite, en secondes.
  static Future<double> decodeAudio(String uri, String outPath,
      {double maxSeconds = 1200, void Function(double)? onProgress}) async {
    final sub = onProgress == null
        ? null
        : _progress.receiveBroadcastStream().listen((v) {
            if (v is num) onProgress(v.toDouble());
          });
    try {
      await _ch.invokeMethod('decodeAudio', {'uri': uri, 'out': outPath, 'maxSeconds': maxSeconds});
    } finally {
      await sub?.cancel();
    }
    return File(outPath).lengthSync() / 4 / 22050;
  }

  /// Relit le PCM écrit par [decodeAudio] (appelable dans un isolate).
  static Float32List readPcm(String path) {
    final b = File(path).readAsBytesSync();
    final n = b.length ~/ 4;
    if (Endian.host == Endian.little) return b.buffer.asFloat32List(b.offsetInBytes, n);
    final bd = ByteData.sublistView(b);
    return Float32List(n)..setAll(0, [for (var i = 0; i < n; i++) bd.getFloat32(i * 4, Endian.little)]);
  }

  /// Rapport du dernier plantage du moteur natif (Android), ou null.
  static Future<String?> lastCrash() async {
    try {
      return await _ch.invokeMethod<String>('lastCrash');
    } catch (_) {
      return null;
    }
  }

  /// Images en niveaux de gris w × h, une tous les 1/fps s (analyse du tremblement), écrites
  /// bout à bout dans [outPath] → nombre d'images. [onProgress] reçoit 0..1.
  static Future<int> videoFrames(String uri, String outPath,
      {int fps = 5, int w = 128, int h = 64, void Function(double)? onProgress}) async {
    final sub = onProgress == null
        ? null
        : _progress.receiveBroadcastStream().listen((v) {
            if (v is num) onProgress(v.toDouble());
          });
    try {
      return await _ch.invokeMethod<int>('videoFrames', {'uri': uri, 'out': outPath, 'fps': fps, 'width': w, 'height': h}) ?? 0;
    } finally {
      await sub?.cancel();
    }
  }

  /// Relit les images écrites par [videoFrames] (appelable dans un isolate).
  static List<Uint8List> readFrames(String path, int n, int w, int h) {
    final b = File(path).readAsBytesSync();
    final count = n.clamp(0, b.length ~/ (w * h));
    return [for (var i = 0; i < count; i++) Uint8List.sublistView(b, i * w * h, (i + 1) * w * h)];
  }

  /// Ouvre un média en lecture : chemin lisible par dart:io (/proc/self/fd/N sur Android)
  /// et poignée à refermer avec [closeFd].
  static Future<(String, int)> openFd(String uri) async {
    final r = (await _ch.invokeMapMethod<String, Object?>('openFd', {'uri': uri}))!;
    return (r['path'] as String, r['handle'] as int);
  }

  static Future<void> closeFd(int handle) => _ch.invokeMethod('closeFd', {'handle': handle});

  /// Photo prête pour le montage : orientation EXIF, contraste auto, fond flou + photo
  /// entière centrée, au format exact de la vidéo (JPEG).
  static Future<void> prepareImage(String uri, String outPath, int w, int h) =>
      _ch.invokeMethod('prepareImage', {'uri': uri, 'out': outPath, 'width': w, 'height': h});

  /// Rendu de la timeline (JSON) ; [onProgress] reçoit 0..1.
  static Future<String> render(Map<String, Object?> timeline, void Function(double) onProgress) async {
    final sub = _progress.receiveBroadcastStream().listen((v) {
      if (v is num) onProgress(v.toDouble());
    });
    try {
      final path = await _ch.invokeMethod<String>('render', timeline);
      return path!;
    } finally {
      await sub.cancel();
    }
  }

  /// Copie le film dans la galerie (Films/Montages) → uri.
  static Future<String> saveToGallery(String path, String name) async =>
      (await _ch.invokeMethod<String>('saveToGallery', {'path': path, 'name': name}))!;

  static Future<void> openVideo(String uri) => _ch.invokeMethod('openVideo', {'uri': uri});

  /// Aperçu d'un extrait : images JPEG (côté ≤ [maxSide]) tous les 1/fps s de [start] à
  /// [start] + [duration], écrites dans [outDir]/f_000.jpg… → nombre d'images.
  static Future<int> videoPreview(String uri, String outDir, double start, double duration,
          {int fps = 6, int maxSide = 360}) async =>
      await _ch.invokeMethod<int>('videoPreview', {
        'uri': uri,
        'out': outDir,
        'start': start,
        'duration': duration,
        'fps': fps,
        'maxSide': maxSide,
      }) ??
      0;

  /// iOS : vidéo d'une Live Photo écrite dans [out] → (chemin, durée, cadence), ou null.
  static Future<(String, double, double)?> livePhoto(String uri, String out) async {
    final r = await _ch.invokeMapMethod<String, Object?>('livePhoto', {'uri': uri, 'out': out});
    if (r == null) return null;
    return (r['path'] as String, (r['duration'] as num).toDouble(), (r['fps'] as num).toDouble());
  }

  /// Lecture de la musique pour l'aperçu, à partir de [at] secondes du morceau.
  static Future<void> musicPlay(String uri, double at) => _ch.invokeMethod('musicPlay', {'uri': uri, 'at': at});
  static Future<void> musicPause() => _ch.invokeMethod('musicPause');

  /// Position de lecture (s, temps du morceau).
  static Future<double> musicPosition() async => (await _ch.invokeMethod<num>('musicPosition'))?.toDouble() ?? 0;
}
