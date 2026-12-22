/// Carton du premier plan : image légèrement assombrie, titre et mois centrés, ombre douce.
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

Future<void> renderTitlePng(String path, int w, int h, String title, String subtitle) async {
  final rec = ui.PictureRecorder();
  final c = Canvas(rec, Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()));
  c.drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = const Color(0x46000000));
  final shadow = Shadow(color: const Color(0xC0000000), blurRadius: h / 90, offset: Offset(h / 400, h / 400));

  TextPainter fit(String text, double size, FontWeight weight) {
    late TextPainter tp;
    do {                                           // le titre rétrécit s'il est trop long
      tp = TextPainter(
        text: TextSpan(
            text: text,
            style: TextStyle(fontSize: size, fontWeight: weight, color: const Color(0xFFFFFFFF), shadows: [shadow])),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
      )..layout();
      size *= 0.92;
    } while (tp.width > 0.9 * w && size > 12);
    return tp;
  }

  final t = fit(title, h / 7, FontWeight.w700);
  final s = fit(subtitle, h / 12, FontWeight.w600);
  final ty = h * 0.44 - t.height / 2;
  t.paint(c, Offset((w - t.width) / 2, ty));
  s.paint(c, Offset((w - s.width) / 2, ty + t.height + h * 0.03));
  final img = await rec.endRecording().toImage(w, h);
  final png = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  await File(path).writeAsBytes(png!.buffer.asUint8List());
}

/// Texte ajouté sur un plan : calque transparent plein cadre, texte blanc ombré, en haut, au
/// centre ou en bas, sur plusieurs lignes si besoin. [pos] : 0 haut, 1 centre, 2 bas.
Future<void> renderCaptionPng(String path, int w, int h, String text, int pos) async {
  final rec = ui.PictureRecorder();
  final c = Canvas(rec, Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()));
  final shadow = Shadow(color: const Color(0xD0000000), blurRadius: h / 80, offset: Offset(h / 400, h / 400));
  final side = w < h ? w : h;
  var size = side / 14;
  late TextPainter tp;
  do {                                             // texte long : il rétrécit, 4 lignes au plus
    tp = TextPainter(
      text: TextSpan(
          text: text,
          style: TextStyle(fontSize: size, fontWeight: FontWeight.w700, color: const Color(0xFFFFFFFF), shadows: [shadow])),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
      maxLines: 4,
      ellipsis: '…',
    )..layout(maxWidth: 0.86 * w);
    size *= 0.92;
  } while (tp.height > 0.3 * h && size > 12);
  final margin = h * 0.08;
  final y = switch (pos) {
    0 => margin,
    1 => (h - tp.height) / 2,
    _ => h - margin - tp.height,
  };
  tp.paint(c, Offset((w - tp.width) / 2, y));
  final img = await rec.endRecording().toImage(w, h);
  final png = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  await File(path).writeAsBytes(png!.buffer.asUint8List());
}
