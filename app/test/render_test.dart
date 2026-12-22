// Rendu du titre et de la carte avec dart:ui, sans téléphone : vérifie les fichiers produits
// et donne des images à regarder (test/out/). Les tuiles viennent d'un cache local factice.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:escale/engine/render_map.dart';
import 'package:escale/engine/render_title.dart';
import 'package:montage_core/montage_core.dart';

Future<void> _fakeTiles(Directory cache, MapGeometry g, int w, int h) async {
  for (var ty = (g.y0 / kTile).floor(); ty <= ((g.y0 + h) / kTile).floor(); ty++) {
    for (var tx = (g.x0 / kTile).floor(); tx <= ((g.x0 + w) / kTile).floor(); tx++) {
      final rec = ui.PictureRecorder();
      final c = Canvas(rec);
      c.drawRect(const Rect.fromLTWH(0, 0, 256, 256), Paint()..color = const Color(0xFFECE8DE));
      c.drawRect(const Rect.fromLTWH(0.5, 0.5, 255, 255), Paint()
        ..style = PaintingStyle.stroke
        ..color = const Color(0xFFC8C2B6));
      final img = await rec.endRecording().toImage(256, 256);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      final f = File('${cache.path}/${g.zoom}/${tx % (1 << g.zoom)}/$ty.png');
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync(png!.buffer.asUint8List());
    }
  }
}

void main() {
  final out = Directory('test/out')..createSync(recursive: true);

  testWidgets('titre', (t) async {
    await t.runAsync(() => renderTitlePng('${out.path}/title.png', 1920, 1080, 'Vacances Annecy', 'Juin – Juillet 2020'));
    final img = await t.runAsync(() async =>
        (await (await ui.instantiateImageCodec(File('${out.path}/title.png').readAsBytesSync())).getNextFrame()).image);
    expect(img!.width, 1920);
    expect(img.height, 1080);
  });

  testWidgets('texte d\'un plan : en bas, transparent ailleurs', (t) async {
    final path = '${out.path}/caption.png';
    await t.runAsync(() => renderCaptionPng(path, 1920, 1080, 'Sommet du Quiraing, 543 m', 2));
    final img = await t.runAsync(() async =>
        (await (await ui.instantiateImageCodec(File(path).readAsBytesSync())).getNextFrame()).image);
    final px = (await t.runAsync(() => img!.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    int alpha(int x, int y) => px.getUint8((y * 1920 + x) * 4 + 3);
    var bottom = 0, top = 0;
    for (var y = 0; y < 1080; y += 6) {
      for (var x = 0; x < 1920; x += 6) {
        if (alpha(x, y) > 128) y > 700 ? bottom++ : top++;
      }
    }
    expect(bottom, greaterThan(200), reason: 'texte en bas');
    expect(top, 0, reason: 'rien en haut');
  });

  testWidgets('carte animée', (t) async {
    final geo = jsonDecode(File('../montage_core/test/fixtures/geo.json').readAsStringSync()) as Map;
    final segs = <int, Object>{};
    final items = [
      for (final r in (geo['kept'] as List).cast<List>())
        MapPoint((r[0] as num).toDouble(), (r[1] as num).toDouble(), r[2] == 'pin' ? PointKind.pin : PointKind.track,
            r[3] == null ? null : segs.putIfAbsent(r[3] as int, Object.new))
    ];
    const w = 1920, h = 1080, frames = 300;
    final cache = Directory('${out.path}/tiles');
    await t.runAsync(() => _fakeTiles(cache, MapGeometry.build(items, w, h), w, h));
    final r = await t.runAsync(() => renderMap(
          items: items,
          w: w,
          h: h,
          frames: frames,
          dir: '${out.path}/map',
          tileCache: cache,
          tileUrl: 'http://hors-ligne.invalid/{z}/{x}/{y}.png',
          attribution: '© OpenStreetMap contributors',
          userAgent: 'test',
        ));
    expect(r!.frameCount, 181);                                   // ceil(299 × 0,6) + 1
    expect(File(r.basePath).existsSync(), isTrue);
    expect(File('${r.framesDir}/frame_0180.png').existsSync(), isTrue);
    expect(r.km, greaterThan(1));
  });
}
