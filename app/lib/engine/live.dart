/// Photos animées : la vidéo d'une Live Photo (iPhone) ou d'une photo animée Android (Google
/// « Motion Photo », Samsung), extraite pour être montée à la place de la photo.
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:montage_core/montage_core.dart';

import 'collect.dart' show probeVideoAsync;
import 'native.dart';
import 'project.dart';

/// Début de la vidéo MP4 intégrée à une photo animée Android, ou null.
///  - XMP « Container » (Motion Photo 1.0) : longueur du dernier élément (Item:Length)
///  - XMP ancien (MicroVideo) : GCamera:MicroVideoOffset, compté depuis la fin
///  - Samsung : la vidéo suit le marqueur « MotionPhoto_Data »
///  - sinon : boîte « ftyp » après la fin de l'image JPEG
int? motionPhotoOffset(Uint8List b) {
  final head = String.fromCharCodes(b.sublist(0, b.length < 262144 ? b.length : 262144));
  final animated = head.contains('MotionPhoto') || head.contains('MicroVideo');
  final micro = RegExp(r'MicroVideoOffset\s*=\s*"(\d+)"').firstMatch(head) ??
      RegExp(r'<GCamera:MicroVideoOffset>(\d+)<').firstMatch(head);
  if (micro != null) {
    final off = b.length - int.parse(micro.group(1)!);
    if (_isFtyp(b, off)) return off;
  }
  final lengths = RegExp(r'Item:Length\s*=\s*"(\d+)"').allMatches(head).toList();
  if (lengths.isNotEmpty) {
    final off = b.length - int.parse(lengths.last.group(1)!);
    if (_isFtyp(b, off)) return off;
  }
  final samsung = _indexOf(b, 'MotionPhoto_Data'.codeUnits, 0);
  if (samsung >= 0 && _isFtyp(b, samsung + 16)) return samsung + 16;
  if (!animated) return null;
  // dernier recours : première boîte ftyp après le marqueur de fin JPEG (FF D9)
  var i = _indexOf(b, 'ftyp'.codeUnits, 2);
  while (i >= 4) {
    if (_isFtyp(b, i - 4)) return i - 4;
    i = _indexOf(b, 'ftyp'.codeUnits, i + 4);
  }
  return null;
}

bool _isFtyp(Uint8List b, int off) {
  if (off < 2 || off + 12 > b.length) return false;
  final size = (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];
  return b[off + 4] == 0x66 && b[off + 5] == 0x74 && b[off + 6] == 0x79 && b[off + 7] == 0x70 &&
      size >= 8 && size <= 256;
}

int _indexOf(Uint8List b, List<int> pat, int from) {
  outer:
  for (var i = from; i <= b.length - pat.length; i++) {
    for (var k = 0; k < pat.length; k++) {
      if (b[i + k] != pat[k]) continue outer;
    }
    return i;
  }
  return -1;
}

bool _extract(String path, String out) {
  final b = File(path).readAsBytesSync();
  final off = motionPhotoOffset(b);
  if (off == null) return false;
  File(out)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(Uint8List.sublistView(b, off));
  return true;
}

Future<bool> _extractAsync(String path, String out) => Isolate.run(() => _extract(path, out));

/// Vidéo d'une photo animée (extraite une fois, gardée dans [dir]) ; null si la photo est fixe.
Future<LiveVideo?> liveVideoOf(Project p, Media photo, String dir) async {
  final known = p.liveVideos[photo];
  if (known != null) return known;
  final uri = p.uris[photo];
  if (uri == null || photo.isVideo) return null;
  final base = '$dir/live_${photo.id.hashCode.toUnsigned(32).toRadixString(16)}';
  String path;
  double duration, fps;
  if (Platform.isIOS) {
    final r = await NativeEngine.livePhoto(uri, '$base.mov');
    if (r == null) return null;
    (path, duration, fps) = r;
  } else {
    path = '$base.mp4';
    final (fd, handle) = await NativeEngine.openFd(uri);
    try {
      if (!await _extractAsync(fd, path)) return null;
    } finally {
      await NativeEngine.closeFd(handle);
    }
    final probe = await probeVideoAsync(path);
    duration = probe.duration;
    fps = probe.fps ?? 30;
  }
  if (duration < 0.3) return null;
  final video = Media(id: '${photo.id}#live', name: photo.name, ts: photo.ts, isVideo: true, duration: duration, fps: fps);
  final l = LiveVideo(video, Uri.file(path).toString());
  p.liveVideos[photo] = l;
  p.cost[video] = centerCost(duration);
  return l;
}
