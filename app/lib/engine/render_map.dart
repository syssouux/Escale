/// Carte animée : fond de tuiles + attribution + distance (image fixe), puis le tracé qui se
/// dessine, image par image (PNG transparents superposés par le moteur natif).
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:montage_core/montage_core.dart';

class MapRender {
  /// Fond de carte au format de la vidéo.
  final String basePath;

  /// Dossier des calques frame_0000.png… ; au-delà du dernier, le tracé reste complet.
  final String framesDir;
  final int frameCount;
  final double km;
  const MapRender(this.basePath, this.framesDir, this.frameCount, this.km);
}

const _red = Color(0xFFE1371E);
const _redSoft = Color(0xAAE1371E);
const _blue = Color(0xFF0073BE);
const _halo = Color(0xC8FFFFFF);

Future<ui.Image?> _tile(HttpClient http, String url, int z, int x, int y, Directory cache) async {
  x %= 1 << z;
  final f = File('${cache.path}/$z/$x/$y.png');
  if (!f.existsSync()) {
    final u = url.replaceAll('{z}', '$z').replaceAll('{x}', '$x').replaceAll('{y}', '$y');
    final req = await http.getUrl(Uri.parse(u));
    final res = await req.close();
    if (res.statusCode != 200) {
      await res.drain<void>();
      return null;
    }
    final bytes = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(bytes);
  }
  final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
  return (await codec.getNextFrame()).image;
}

Future<void> _savePng(ui.Picture pic, int w, int h, String path) async {
  final img = await pic.toImage(w, h);
  final png = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  await File(path).writeAsBytes(png!.buffer.asUint8List());
}

void _label(Canvas c, String text, double size, Offset at, {Color color = const Color(0xFFFFFFFF), bool right = false}) {
  final tp = TextPainter(
    text: TextSpan(
        text: text,
        style: TextStyle(
            fontSize: size,
            fontWeight: FontWeight.w700,
            color: color,
            shadows: color == const Color(0xFFFFFFFF)
                ? [Shadow(color: const Color(0x96000000), blurRadius: size / 12, offset: Offset(size / 25, size / 25))]
                : null)),
    textDirection: TextDirection.ltr,
  )..layout();
  tp.paint(c, Offset(right ? at.dx - tp.width : at.dx, at.dy - tp.height));
}

Future<MapRender> renderMap({
  required List<MapPoint> items,
  required int w,
  required int h,
  required int frames,
  required String dir,
  required Directory tileCache,
  required String tileUrl,
  required String attribution,
  required String userAgent,
  double reveal = 0.6,
  void Function(double)? onProgress,
}) async {
  Directory(dir).createSync(recursive: true);
  final g = MapGeometry.build(items, w, h);
  final sc = math.min(w, h) / 1080;                       // épaisseurs prévues pour du 1080p

  // ── fond : tuiles, attribution, distance
  final rec = ui.PictureRecorder();
  final c = Canvas(rec);
  c.drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = const Color(0xFF22262E));
  final http = HttpClient()
    ..userAgent = userAgent
    ..connectionTimeout = const Duration(seconds: 10);
  var got = 0;
  final n = 1 << g.zoom;
  for (var ty = (g.y0 / kTile).floor(); ty <= ((g.y0 + h) / kTile).floor(); ty++) {
    if (ty < 0 || ty >= n) continue;
    for (var tx = (g.x0 / kTile).floor(); tx <= ((g.x0 + w) / kTile).floor(); tx++) {
      try {
        final img = await _tile(http, tileUrl, g.zoom, tx, ty, tileCache);
        if (img == null) continue;
        c.drawImage(img, Offset((tx * kTile - g.x0).toDouble(), (ty * kTile - g.y0).toDouble()), Paint());
        img.dispose();
        got++;
      } catch (_) {
        // hors ligne : fond uni, le tracé est dessiné quand même
      }
    }
  }
  http.close(force: true);
  if (got > 0) {
    final fs = math.max(10.0, h / 70);
    final tp = TextPainter(
      text: TextSpan(text: attribution, style: TextStyle(fontSize: fs, color: const Color(0xFF282828))),
      textDirection: TextDirection.ltr,
    )..layout();
    c.drawRect(Rect.fromLTWH(w - tp.width - 14, h - tp.height - 10, tp.width + 14, tp.height + 10),
        Paint()..color = const Color(0xBEFFFFFF));
    tp.paint(c, Offset(w - tp.width - 8, h - tp.height - 6));
  }
  if (g.km >= 1) _label(c, '${g.km.round()} km', h / 16, Offset(w * 0.05, h * 0.95));
  final base = '$dir/base.png';
  await _savePng(rec.endRecording(), w, h, base);

  // ── calques du tracé : jusqu'à la fin du dessin, puis le dernier reste affiché
  final last = math.min(frames - 1, ((frames - 1) * reveal).ceil());
  final pts = [for (final p in g.points) Offset(p.$1, p.$2)];
  for (var f = 0; f <= last; f++) {
    final (i, head, u) = g.revealAt(f, frames, reveal: reveal);
    final r = ui.PictureRecorder();
    final cv = Canvas(r);
    final segs = <(Path, bool)>[];                         // un chemin par style de trait
    for (var a = 0; a < i; a++) {
      final on = g.onTrack[a];
      if (segs.isEmpty || segs.last.$2 != on) segs.add((Path()..moveTo(pts[a].dx, pts[a].dy), on));
      segs.last.$1.lineTo(pts[a + 1].dx, pts[a + 1].dy);
    }
    final hd = Offset(head.$1, head.$2);
    if (u < 1 && i + 1 < pts.length) {
      final on = g.onTrack[i];
      if (segs.isEmpty || segs.last.$2 != on) segs.add((Path()..moveTo(pts[i].dx, pts[i].dy), on));
      segs.last.$1.lineTo(hd.dx, hd.dy);
    }
    for (final (p, on) in segs) {
      cv.drawPath(
          p,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round
            ..strokeWidth = (on ? 11 : 5) * sc
            ..color = _halo);
    }
    for (final (p, on) in segs) {
      cv.drawPath(
          p,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round
            ..strokeWidth = (on ? 6 : 2) * sc
            ..color = on ? _red : _redSoft);
    }
    for (var k = 0; k <= i; k++) {                         // épingles des médias atteints
      if (g.kinds[k] != PointKind.pin) continue;
      cv.drawCircle(pts[k], 8 * sc, Paint()..color = _blue);
      cv.drawCircle(pts[k], 8 * sc, Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3 * sc
        ..color = const Color(0xFFFFFFFF));
    }
    if (u < 1) {                                           // bout du trait
      cv.drawCircle(hd, 9 * sc, Paint()..color = const Color(0xFFFFFFFF));
      cv.drawCircle(hd, 9 * sc, Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4 * sc
        ..color = _red);
    }
    await _savePng(r.endRecording(), w, h, '$dir/frame_${f.toString().padLeft(4, '0')}.png');
    onProgress?.call((f + 1) / (last + 1));
  }
  return MapRender(base, dir, last + 1, g.km);
}
