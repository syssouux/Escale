/// Carte : points du voyage, filtre des sauts GPS, projection Web Mercator, zoom, géométrie
/// du tracé animé (le dessin lui-même est fait par l'appli avec dart:ui).
library;

import 'dart:math' as math;

import 'media.dart';
import 'stats.dart';

const int kTile = 256;

enum PointKind { pin, track }

class MapPoint {
  final double lat;
  final double lon;
  final PointKind kind;

  /// Identifiant de la trace GPS (null pour une épingle isolée).
  final Object? seg;
  const MapPoint(this.lat, this.lon, this.kind, this.seg);
}

/// Web Mercator → pixels « monde » au zoom z.
(double, double) worldPx(double lat, double lon, int z) {
  final n = kTile * math.pow(2, z).toDouble();
  final r = lat.clamp(-85.0511, 85.0511).toDouble() * math.pi / 180;
  return ((lon + 180) / 360 * n, (1 - asinh(math.tan(r)) / math.pi) / 2 * n);
}

int chooseZoom(List<double> lat, List<double> lon, int w, int h, {double fill = 0.75, int zmax = 16}) {
  for (var z = zmax; z > 0; z--) {
    var x0 = double.infinity, x1 = double.negativeInfinity, y0 = double.infinity, y1 = double.negativeInfinity;
    for (var i = 0; i < lat.length; i++) {
      final (x, y) = worldPx(lat[i], lon[i], z);
      x0 = math.min(x0, x);
      x1 = math.max(x1, x);
      y0 = math.min(y0, y);
      y1 = math.max(y1, y);
    }
    if (x1 - x0 <= w * fill && y1 - y0 <= h * fill) return z;
  }
  return 1;
}

double kmBetween(double la1, double lo1, double la2, double lo2) {
  final p1 = la1 * math.pi / 180, p2 = la2 * math.pi / 180;
  final dl = (lo2 - lo1) * math.pi / 180;
  final h = math.pow(math.sin((p2 - p1) / 2), 2) + math.cos(p1) * math.cos(p2) * math.pow(math.sin(dl / 2), 2);
  return 12742 * math.asin(math.sqrt(math.min(1.0, h.toDouble())));
}

class JumpFilter {
  final List<MapPoint> kept;
  final int droppedPins;
  final int droppedTrackPoints;
  const JumpFilter(this.kept, this.droppedPins, this.droppedTrackPoints);
}

/// Ignore les points à plus de maxKm du point précédent du parcours. Chaque point rejoint le
/// groupe le plus récent dont le dernier point est à moins de maxKm, sinon il en ouvre un ;
/// on garde le groupe qui compte le plus de médias. Un point aberrant isolé (même le premier,
/// ou au milieu d'une trace GoPro) est ignoré sans perdre le voyage qui suit.
JumpFilter dropJumps(List<MapPoint> items, double maxKm) {
  if (items.isEmpty || maxKm <= 0) return JumpFilter(items, 0, 0);
  final groups = <(MapPoint, List<int>)>[];               // (dernier point, indices), récent en fin
  for (var i = 0; i < items.length; i++) {
    final it = items[i];
    var placed = false;
    for (var gi = groups.length - 1; gi >= 0; gi--) {
      final (last, idx) = groups[gi];
      if (kmBetween(last.lat, last.lon, it.lat, it.lon) <= maxKm) {
        idx.add(i);
        groups.removeAt(gi);
        groups.add((it, idx));
        placed = true;
        break;
      }
    }
    if (!placed) groups.add((it, [i]));
  }
  (int, int) weight((MapPoint, List<int>) g) =>
      (g.$2.where((i) => items[i].kind == PointKind.pin).length, g.$2.length);
  var best = groups.first;
  for (final g in groups.skip(1)) {
    final a = weight(g), b = weight(best);
    if (a.$1 > b.$1 || (a.$1 == b.$1 && a.$2 > b.$2)) best = g;
  }
  final keep = best.$2.toSet();
  var pins = 0, trk = 0;
  for (var i = 0; i < items.length; i++) {
    if (keep.contains(i)) continue;
    if (items[i].kind == PointKind.pin) {
      pins++;
    } else {
      trk++;
    }
  }
  return JumpFilter([for (var i = 0; i < items.length; i++) if (keep.contains(i)) items[i]], pins, trk);
}

/// Même prise de vue = même instant et même position (une copie renommée compte une fois).
Object placeKey(Media m) {
  final g = m.gps;
  if (m.dated && g != null) {
    return '${m.ts.round()}|${(g.lat * 1e4).round()}|${(g.lon * 1e4).round()}';
  }
  return '${m.name.toLowerCase()}|${m.ts.round()}';
}

/// Points de la carte, chronologiques : épingles (médias localisés) + traces GPS GoPro.
List<MapPoint> mapItems(List<Media> media) {
  final items = <(double, MapPoint)>[];
  final seen = <Object>{};
  for (final m in media) {
    if (!m.hasPosition || !seen.add(placeKey(m))) continue;
    final tel = m.tel;
    if (tel != null && tel.gps.isNotEmpty) {
      items.add((m.ts, MapPoint(tel.gps.first[1], tel.gps.first[2], PointKind.pin, null)));
      for (final r in tel.gps) {
        items.add((m.ts + r[0], MapPoint(r[1], r[2], PointKind.track, m)));
      }
    } else {
      items.add((m.ts, MapPoint(m.gps!.lat, m.gps!.lon, PointKind.pin, null)));
    }
  }
  final order = stableSorted(List.generate(items.length, (i) => i),
      (a, b) => items[a].$1.compareTo(items[b].$1));          // tri stable : épingle en tête
  return [for (final i in order) items[i].$2];
}

/// Géométrie du tracé à l'écran : zoom, origine, sommets décimés, longueur cumulée,
/// distance parcourue sur les traces GPS.
class MapGeometry {
  final int zoom;
  final int x0;
  final int y0;

  /// Sommets à l'écran (px), leur type, et si le segment i → i+1 suit une trace GPS.
  final List<(double, double)> points;
  final List<PointKind> kinds;
  final List<bool> onTrack;

  /// Longueur cumulée du tracé (px) à chaque sommet.
  final List<double> cumLen;

  /// Distance réelle parcourue sur les traces GPS (km).
  final double km;

  const MapGeometry(this.zoom, this.x0, this.y0, this.points, this.kinds, this.onTrack, this.cumLen, this.km);

  factory MapGeometry.build(List<MapPoint> items, int w, int h) {
    final lat = [for (final i in items) i.lat], lon = [for (final i in items) i.lon];
    final kind = [for (final i in items) i.kind];
    final seg = [for (final i in items) i.seg];
    // photo prise pendant une trace GoPro : elle hérite de la trace (pas de coupure)
    final prv = List<Object?>.filled(seg.length, null), nxt = List<Object?>.filled(seg.length, null);
    Object? last;
    for (var i = 0; i < seg.length; i++) {
      prv[i] = last;
      if (kind[i] == PointKind.track) last = seg[i];
    }
    last = null;
    for (var i = seg.length - 1; i >= 0; i--) {
      nxt[i] = last;
      if (kind[i] == PointKind.track) last = seg[i];
    }
    for (var i = 0; i < seg.length; i++) {
      if (kind[i] == PointKind.pin && prv[i] != null && identical(prv[i], nxt[i])) seg[i] = prv[i];
    }
    final z = chooseZoom(lat, lon, w, h);
    final xy = [for (var i = 0; i < lat.length; i++) worldPx(lat[i], lon[i], z)];
    final xs = [for (final p in xy) p.$1], ys = [for (final p in xy) p.$2];
    final x0 = ((xs.reduce(math.min) + xs.reduce(math.max)) / 2 - w / 2).floor();
    final y0 = ((ys.reduce(math.min) + ys.reduce(math.max)) / 2 - h / 2).floor();
    var km = 0.0;
    for (var i = 0; i + 1 < seg.length; i++) {
      if (seg[i] != null && identical(seg[i], seg[i + 1])) km += kmBetween(lat[i], lon[i], lat[i + 1], lon[i + 1]);
    }
    // sommets décimés à ~1,5 px (une trace GoPro = 18 points/s)
    final keep = <int>[0];
    for (var i = 1; i < items.length; i++) {
      final k = keep.last;
      if (kind[i] == PointKind.pin ||
          !identical(seg[i], seg[k]) ||
          math.sqrt(math.pow(xs[i] - xs[k], 2) + math.pow(ys[i] - ys[k], 2)) >= 1.5) {
        keep.add(i);
      }
    }
    final pts = [for (final i in keep) (xs[i] - x0, ys[i] - y0)];
    final kinds = [for (final i in keep) kind[i]];
    final g = [for (final i in keep) seg[i]];
    final onTrack = [for (var i = 0; i + 1 < pts.length; i++) g[i] != null && identical(g[i], g[i + 1])];
    final cum = <double>[0];
    for (var i = 1; i < pts.length; i++) {
      cum.add(cum.last +
          math.sqrt(math.pow(pts[i].$1 - pts[i - 1].$1, 2) + math.pow(pts[i].$2 - pts[i - 1].$2, 2)));
    }
    return MapGeometry(z, x0, y0, pts, kinds, onTrack, cum, km);
  }

  /// État de l'animation à l'image f sur n : dernier sommet atteint, position du bout du
  /// trait, et progression u ∈ [0, 1] (le tracé se dessine sur reveal × la durée).
  (int, (double, double), double) revealAt(int f, int n, {double reveal = 0.6}) {
    final u = math.min(1.0, f / math.max(1.0, (n - 1) * reveal));
    final target = u * u * (3 - 2 * u) * cumLen.last;        // départ et arrivée en douceur
    var i = 0;
    while (i + 1 < points.length && cumLen[i + 1] <= target) {
      i++;
    }
    var head = points[i];
    if (i + 1 < points.length && cumLen[i + 1] > cumLen[i]) {
      final t = (target - cumLen[i]) / (cumLen[i + 1] - cumLen[i]);
      head = (points[i].$1 + t * (points[i + 1].$1 - points[i].$1),
          points[i].$2 + t * (points[i + 1].$2 - points[i].$2));
    }
    return (i, head, u);
  }
}
