/// Télémétrie GoPro (GPMF) : GPS (GPS5 / GPS9), accéléromètre, gyroscope, heure UTC.
///
/// GPMF = suite de KLV big-endian : clé 4 car. | type 1 car. | taille 1 o | répétitions 2 o
/// | données (taille × répétitions, alignées sur 4 o). Type 0 = conteneur (DEVC → STRM → …).
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'stats.dart';

class Klv {
  final String key;
  final String type;
  final int size;
  final int repeat;
  final int offset;
  const Klv(this.key, this.type, this.size, this.repeat, this.offset);
}

Iterable<Klv> klv(Uint8List buf, [int start = 0, int? end]) sync* {
  final bd = ByteData.sublistView(buf);
  var off = start;
  final stop = end ?? buf.length;
  while (off + 8 <= stop) {
    if (buf[off] == 0 && buf[off + 1] == 0 && buf[off + 2] == 0 && buf[off + 3] == 0) break;
    final key = String.fromCharCodes(buf, off, off + 4);
    final type = String.fromCharCode(buf[off + 4]);
    final size = buf[off + 5];
    final rep = bd.getUint16(off + 6, Endian.big);
    yield Klv(key, type, size, rep, off + 8);
    off += 8 + ((size * rep + 3) & ~3);
  }
}

/// Tableau numérique rows × cols (valeurs mises à l'échelle en double).
class GMatrix {
  final int rows;
  final int cols;
  final Float64List data;
  GMatrix(this.rows, this.cols, this.data);

  double at(int r, int c) => data[r * cols + c];
}

const _sizes = {'b': 1, 'B': 1, 's': 2, 'S': 2, 'l': 4, 'L': 4, 'j': 8, 'J': 8, 'f': 4, 'd': 8, 'q': 4, 'Q': 8};

double _readScalar(ByteData bd, int off, String t) {
  switch (t) {
    case 'b':
      return bd.getInt8(off).toDouble();
    case 'B':
      return bd.getUint8(off).toDouble();
    case 's':
      return bd.getInt16(off, Endian.big).toDouble();
    case 'S':
      return bd.getUint16(off, Endian.big).toDouble();
    case 'l':
      return bd.getInt32(off, Endian.big).toDouble();
    case 'L':
      return bd.getUint32(off, Endian.big).toDouble();
    case 'j':
      return bd.getInt64(off, Endian.big).toDouble();
    case 'J':
      return bd.getUint64(off, Endian.big).toDouble();
    case 'f':
      return bd.getFloat32(off, Endian.big);
    case 'd':
      return bd.getFloat64(off, Endian.big);
    case 'q':
      return bd.getInt32(off, Endian.big) / 65536.0;          // Q15.16
    case 'Q':
      return bd.getInt64(off, Endian.big) / 4294967296.0;     // Q31.32
  }
  throw ArgumentError(t);
}

/// Décode une valeur : String ('c'), DateTime UTC ('U'), GMatrix (numérique), ou null.
Object? decode(Uint8List buf, Klv e, [String? typestr]) {
  final n = e.size * e.repeat;
  final bd = ByteData.sublistView(buf);
  if (e.type == 'c') {
    var end = e.offset + n;
    while (end > e.offset && buf[end - 1] == 0) {
      end--;
    }
    return String.fromCharCodes(buf, e.offset, end);
  }
  if (e.type == 'U') {                                       // « yymmddhhmmss.sss » UTC
    final s = String.fromCharCodes(buf, e.offset, e.offset + math.min(16, n));
    final yy = int.parse(s.substring(0, 2));
    final base = DateTime.utc(yy < 69 ? 2000 + yy : 1900 + yy, int.parse(s.substring(2, 4)),
        int.parse(s.substring(4, 6)), int.parse(s.substring(6, 8)), int.parse(s.substring(8, 10)),
        int.parse(s.substring(10, 12)));
    final rest = s.substring(12).replaceAll('\u0000', '');
    final frac = rest.isEmpty ? 0.0 : double.parse(rest);
    return base.add(Duration(microseconds: (frac * 1e6).round()));
  }
  if (e.type == '?' && typestr != null) {                   // structure décrite par TYPE (GPS9…)
    final widths = [for (final c in typestr.split('')) _sizes[c]!];
    final rec = widths.fold<int>(0, (a, b) => a + b);
    final cols = typestr.length;
    final rows = math.min(e.repeat, n ~/ rec);
    final out = Float64List(rows * cols);
    for (var r = 0; r < rows; r++) {
      var o = e.offset + r * rec;
      for (var c = 0; c < cols; c++) {
        out[r * cols + c] = _readScalar(bd, o, typestr[c]);
        o += widths[c];
      }
    }
    return GMatrix(rows, cols, out);
  }
  final w = _sizes[e.type];
  if (w == null) return null;
  final count = n ~/ w;
  final out = Float64List(count);
  for (var i = 0; i < count; i++) {
    out[i] = _readScalar(bd, e.offset + i * w, e.type);
  }
  final rows = e.repeat == 0 ? 0 : e.repeat;
  return GMatrix(rows, rows == 0 ? 0 : count ~/ rows, out);
}

class StreamData {
  final GMatrix values;
  final Map<String, Object?> meta;
  const StreamData(this.values, this.meta);
}

/// Un paquet (~1 s) → {clé: (valeurs mises à l'échelle, métadonnées du flux)}.
Map<String, StreamData> parsePayload(Uint8List p) {
  final out = <String, StreamData>{};
  for (final d in klv(p)) {
    if (d.key != 'DEVC') continue;
    for (final s in klv(p, d.offset, d.offset + d.size * d.repeat)) {
      if (s.key != 'STRM') continue;
      List<double> scal = const [1.0];
      String? typestr;
      final meta = <String, Object?>{};
      for (final e in klv(p, s.offset, s.offset + s.size * s.repeat)) {
        if (e.key == 'TYPE') {
          var end = e.offset + e.size * e.repeat;
          while (end > e.offset && p[end - 1] == 0) {
            end--;
          }
          typestr = String.fromCharCodes(p, e.offset, end);
          continue;
        }
        final v = decode(p, e, typestr);
        if (e.key == 'SCAL') {
          if (v is GMatrix) scal = v.data.toList();
        } else if (e.key == 'GPSF' || e.key == 'GPSP' || e.key == 'GPSU') {
          meta[e.key] = v;
        } else if (const {'GPS5', 'GPS9', 'ACCL', 'GYRO'}.contains(e.key) && v is GMatrix) {
          final data = Float64List.fromList(v.data);
          if (scal.length == 1 || scal.length == v.cols) {
            for (var r = 0; r < v.rows; r++) {
              for (var c = 0; c < v.cols; c++) {
                data[r * v.cols + c] /= scal.length == 1 ? scal[0] : scal[c];
              }
            }
          }
          out[e.key] = StreamData(GMatrix(v.rows, v.cols, data), meta);
        }
      }
    }
  }
  return out;
}

class GpmfSample {
  final double t0;
  final double duration;
  final Uint8List payload;
  const GpmfSample(this.t0, this.duration, this.payload);
}

class Telemetry {
  /// Lignes [t, lat, lon, alt, v2d, v3d] (s, °, °, m, m/s, m/s).
  final List<List<double>> gps;

  /// Lignes [t, a1, a2, a3] (m/s²) et [t, w1, w2, w3] (rad/s).
  final List<List<double>> accl;
  final List<List<double>> gyro;

  /// Instant UTC (s POSIX) correspondant à t = 0 dans la vidéo.
  final double? utc0;

  const Telemetry(this.gps, this.accl, this.gyro, this.utc0);

  /// Vitesse (km/h) et altitude (m) interpolées à l'instant t de la vidéo.
  (double, double)? at(double t) {
    if (gps.length < 2) return null;
    final ts = [for (final r in gps) r[0]];
    return (3.6 * interp(t, ts, [for (final r in gps) r[4]]), interp(t, ts, [for (final r in gps) r[3]]));
  }
}

/// Décode tous les paquets d'une piste gpmd (voir mp4.dart pour leur extraction).
Telemetry readTelemetry(List<GpmfSample> samples) {
  final gps = <List<double>>[], acc = <List<double>>[], gyr = <List<double>>[];
  double? utc0;
  for (final s in samples) {
    Map<String, StreamData> data;
    try {
      data = parsePayload(s.payload);
    } catch (_) {
      continue;                                             // paquet corrompu : ignoré
    }
    for (final (key, dst) in [('ACCL', acc), ('GYRO', gyr)]) {
      final v = data[key]?.values;
      if (v == null) continue;
      for (var r = 0; r < v.rows; r++) {
        dst.add([s.t0 + s.duration * r / v.rows, v.at(r, 0), v.at(r, 1), v.at(r, 2)]);
      }
    }
    final key = data.containsKey('GPS9') ? 'GPS9' : (data.containsKey('GPS5') ? 'GPS5' : null);
    if (key == null) continue;
    final v = data[key]!.values, meta = data[key]!.meta;
    double fixAll = 3, dopAll = 0;
    if (key == 'GPS5') {
      final f = meta['GPSF'], p = meta['GPSP'];
      if (f is GMatrix && f.data.isNotEmpty) fixAll = f.data[0];
      if (p is GMatrix && p.data.isNotEmpty) dopAll = p.data[0] / 100;
    }
    int? firstOk;
    for (var r = 0; r < v.rows; r++) {
      final t = s.t0 + s.duration * r / v.rows;
      final ok = key == 'GPS9'                               // fix et DOP par échantillon
          ? v.at(r, 8) >= 2 && v.at(r, 7) < 5
          : fixAll >= 2 && dopAll < 5;
      if (!ok || (v.at(r, 0).abs() <= 1e-6 && v.at(r, 1).abs() <= 1e-6)) continue;
      firstOk ??= r;
      gps.add([t, v.at(r, 0), v.at(r, 1), v.at(r, 2), v.at(r, 3), v.at(r, 4)]);
    }
    if (firstOk != null && utc0 == null) {
      final u = meta['GPSU'];
      if (u is DateTime) {
        utc0 = u.microsecondsSinceEpoch / 1e6 - s.t0;
      } else if (key == 'GPS9') {                           // jours depuis 2000 + s depuis minuit
        final r = firstOk;
        final t = s.t0 + s.duration * r / v.rows;
        utc0 = DateTime.utc(2000).millisecondsSinceEpoch / 1000 + v.at(r, 5) * 86400 + v.at(r, 6) - t;
      }
    }
  }
  return Telemetry(gps, acc, gyr, utc0);
}

/// Coût par pas de 1/pfps s : secousse (gyro, sinon accéléro) − bonus de vitesse.
List<double>? windowCost(Telemetry tel, double duration, {int pfps = 5, double speedWeight = 1.0}) {
  final step = 1 / pfps;
  final n = (duration / step).ceil();
  final grid = [for (var i = 0; i < n; i++) i * step];
  final src = tel.gyro.length > 10 ? tel.gyro : (tel.accl.length > 10 ? tel.accl : null);
  if (src == null) return null;
  final rate = (src.length - 1) / math.max(src.last[0] - src.first[0], 1e-6);
  final kh = math.max(3, (0.3 * rate).toInt() | 1);
  final comps = [for (var c = 1; c <= 3; c++) [for (final r in src) r[c]]];
  final lows = [for (final c in comps) movingMeanEdge(c, kh)];
  final shake0 = <double>[
    for (var i = 0; i < src.length; i++)
      math.sqrt([for (var c = 0; c < 3; c++) math.pow(comps[c][i] - lows[c][i], 2).toDouble()]
          .fold<double>(0, (a, b) => a + b))
  ];
  final k = math.max(1, rate ~/ pfps);
  final shake = convolveSameBox(shake0, k);
  final ts = [for (final r in src) r[0]];
  var cost = [for (final x in grid) interp(x, ts, shake)];
  final med = median(cost) + 1e-9;
  cost = [for (final c in cost) math.min(c / med, 5.0)];
  if (tel.gps.length > 2) {
    final v3 = [for (final r in tel.gps) r[5]];
    final ptp = v3.reduce(math.max) - v3.reduce(math.min);
    if (ptp > 1.0) {                                        // privilégie les moments rapides
      final gt = [for (final r in tel.gps) r[0]];
      final v = [for (final x in grid) interp(x, gt, v3)];
      final vmax = v.reduce(math.max);
      cost = [for (var i = 0; i < cost.length; i++) cost[i] - speedWeight * v[i] / vmax];
    }
  }
  return cost;
}
