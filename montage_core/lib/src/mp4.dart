/// Lecture minimale d'un MP4 / MOV (ISO BMFF) : durée, cadence, date, position,
/// échantillons de la piste de télémétrie GoPro (gpmd). Lecture aléatoire : les gros
/// fichiers GoPro (4 Go) ne sont jamais chargés en entier.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'gpmf.dart';
import 'media.dart';

abstract class RandomRead {
  int get length;
  Uint8List read(int offset, int length);
}

class BytesRead implements RandomRead {
  final Uint8List bytes;
  BytesRead(this.bytes);
  @override
  int get length => bytes.length;
  @override
  Uint8List read(int offset, int length) =>
      Uint8List.sublistView(bytes, offset, (offset + length).clamp(0, bytes.length).toInt());
}

/// Accès fichier synchrone (à utiliser dans un isolate, pas sur le fil de l'interface).
class FileRead implements RandomRead {
  final RandomAccessFile _f;
  @override
  final int length;
  FileRead._(this._f, this.length);
  factory FileRead.open(String path) {
    final f = File(path).openSync();
    return FileRead._(f, f.lengthSync());
  }
  @override
  Uint8List read(int offset, int length) {
    _f.setPositionSync(offset);
    return _f.readSync(length);
  }

  void close() => _f.closeSync();
}

class _Box {
  final String type;
  final int start;     // début de l'en-tête
  final int header;    // 8 ou 16
  final int size;
  const _Box(this.type, this.start, this.header, this.size);
  int get body => start + header;
  int get end => start + size;
}

String _fourcc(Uint8List b, int o) => latin1.decode(b.sublist(o, o + 4));

Iterable<_Box> _boxes(Uint8List b, int start, int end) sync* {
  final bd = ByteData.sublistView(b);
  var off = start;
  while (off + 8 <= end) {
    var size = bd.getUint32(off);
    final type = _fourcc(b, off + 4);
    var hdr = 8;
    if (size == 1) {
      if (off + 16 > end) break;
      size = bd.getUint64(off + 8);
      hdr = 16;
    } else if (size == 0) {
      size = end - off;
    }
    if (size < hdr || off + size > end) break;
    yield _Box(type, off, hdr, size);
    off += size;
  }
}

_Box? _child(Uint8List b, _Box parent, String type, [int skip = 0]) {
  for (final c in _boxes(b, parent.body + skip, parent.end)) {
    if (c.type == type) return c;
  }
  return null;
}

class Mp4Sample {
  final int offset;
  final int size;
  final double t;
  final double duration;
  const Mp4Sample(this.offset, this.size, this.t, this.duration);
}

class Mp4Info {
  /// Durée (s) d'après l'en-tête du film.
  final double duration;

  /// Cadence moyenne de la piste vidéo (images/s) et nombre d'images.
  final double? fps;
  final int? videoFrames;

  /// Date de création (en-tête mvhd, UTC), et date de prise de vue Apple si présente.
  final DateTime? creationTime;

  /// Position : ©xyz (Android, GoPro récents) ou com.apple.quicktime.location.ISO6709 (iPhone).
  final LatLon? location;

  /// Échantillons de la piste de télémétrie GoPro (vide si absente).
  final List<Mp4Sample> gpmd;

  const Mp4Info(this.duration, this.fps, this.videoFrames, this.creationTime, this.location, this.gpmd);
}

/// « +45.8992+006.1294+447.000/ » → position.
LatLon? parseIso6709(String? s) {
  final m = RegExp(r'^\s*([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)').firstMatch(s ?? '');
  if (m == null) return null;
  return LatLon(double.parse(m.group(1)!), double.parse(m.group(2)!));
}

Mp4Info readMp4Info(RandomRead r) {
  // boîte moov au premier niveau, lue en entier (quelques Mo au plus)
  Uint8List? moov;
  var moovHdr = 8;
  var off = 0;
  while (off + 8 <= r.length) {
    final h = r.read(off, 16);
    if (h.length < 8) break;
    final hd = ByteData.sublistView(h);
    var size = hd.getUint32(0);
    final type = _fourcc(h, 4);
    var hdr = 8;
    if (size == 1) {
      if (h.length < 16) break;
      size = hd.getUint64(8);
      hdr = 16;
    } else if (size == 0) {
      size = r.length - off;
    }
    if (size < hdr) break;
    if (type == 'moov') {
      moov = r.read(off, size);
      moovHdr = hdr;
      break;
    }
    off += size;
  }
  if (moov == null) throw const FormatException('MP4 sans boîte moov');
  final b = moov;
  final bd = ByteData.sublistView(b);
  final root = _Box('moov', 0, moovHdr, b.length);

  double duration = 0;
  DateTime? created;
  final mvhd = _child(b, root, 'mvhd');
  if (mvhd != null) {
    final p = mvhd.body;
    final v1 = b[p] == 1;
    final ctime = v1 ? bd.getUint64(p + 4) : bd.getUint32(p + 4);
    final ts = bd.getUint32(p + (v1 ? 20 : 12));
    final dur = v1 ? bd.getUint64(p + 24) : bd.getUint32(p + 16);
    if (ts > 0) duration = dur / ts;
    if (ctime > 0) {
      created = DateTime.utc(1904).add(Duration(seconds: ctime));
    }
  }

  LatLon? loc;
  final udta = _child(b, root, 'udta');
  if (udta != null) {
    for (final c in _boxes(b, udta.body, udta.end)) {
      if (c.type == '\u00a9xyz' && c.size > c.header + 4) {
        final n = bd.getUint16(c.body);
        final end = (c.body + 4 + n).clamp(0, c.end).toInt();
        loc = parseIso6709(latin1.decode(b.sublist(c.body + 4, end)));
      }
    }
  }
  final meta = _child(b, root, 'meta');
  if (meta != null && loc == null) {
    loc = parseIso6709(_appleMeta(b, meta)['com.apple.quicktime.location.ISO6709']);
  }

  double? fps;
  int? frames;
  var gpmd = <Mp4Sample>[];
  for (final trak in _boxes(b, root.body, root.end).where((x) => x.type == 'trak')) {
    final mdia = _child(b, trak, 'mdia');
    if (mdia == null) continue;
    final mdhd = _child(b, mdia, 'mdhd');
    final hdlr = _child(b, mdia, 'hdlr');
    final minf = _child(b, mdia, 'minf');
    final stbl = minf == null ? null : _child(b, minf, 'stbl');
    if (mdhd == null || hdlr == null || stbl == null) continue;
    final v1 = b[mdhd.body] == 1;
    final timescale = bd.getUint32(mdhd.body + (v1 ? 20 : 12));
    final handler = _fourcc(b, hdlr.body + 8);
    final stsd = _child(b, stbl, 'stsd');
    final format = stsd == null ? '' : _fourcc(b, stsd.body + 12);
    final times = _sampleTimes(b, stbl, timescale);
    if (handler == 'vide' && fps == null && times.isNotEmpty) {
      final total = times.last.$1 + times.last.$2;
      frames = times.length;
      if (total > 0) fps = times.length / total;
    }
    if (format == 'gpmd') {
      final offs = _sampleOffsets(b, stbl);
      gpmd = [
        for (var i = 0; i < offs.length && i < times.length; i++)
          Mp4Sample(offs[i].$1, offs[i].$2, times[i].$1, times[i].$2)
      ];
    }
  }
  return Mp4Info(duration, fps, frames, created, loc, gpmd);
}

/// (instant, durée) de chaque échantillon, d'après stts.
List<(double, double)> _sampleTimes(Uint8List b, _Box stbl, int timescale) {
  final stts = _child(b, stbl, 'stts');
  if (stts == null || timescale == 0) return const [];
  final bd = ByteData.sublistView(b);
  final n = bd.getUint32(stts.body + 4);
  final out = <(double, double)>[];
  var t = 0;
  for (var i = 0; i < n; i++) {
    final count = bd.getUint32(stts.body + 8 + i * 8);
    final delta = bd.getUint32(stts.body + 12 + i * 8);
    for (var k = 0; k < count; k++) {
      out.add((t / timescale, delta / timescale));
      t += delta;
    }
  }
  return out;
}

/// (position dans le fichier, taille) de chaque échantillon, d'après stsz/stsc/stco(co64).
List<(int, int)> _sampleOffsets(Uint8List b, _Box stbl) {
  final bd = ByteData.sublistView(b);
  final stsz = _child(b, stbl, 'stsz');
  final stsc = _child(b, stbl, 'stsc');
  final stco = _child(b, stbl, 'stco') ?? _child(b, stbl, 'co64');
  if (stsz == null || stsc == null || stco == null) return const [];
  final fixed = bd.getUint32(stsz.body + 4);
  final count = bd.getUint32(stsz.body + 8);
  final sizes = [for (var i = 0; i < count; i++) fixed != 0 ? fixed : bd.getUint32(stsz.body + 12 + 4 * i)];
  final co64 = stco.type == 'co64';
  final nChunks = bd.getUint32(stco.body + 4);
  final chunks = [
    for (var i = 0; i < nChunks; i++)
      co64 ? bd.getUint64(stco.body + 8 + 8 * i) : bd.getUint32(stco.body + 8 + 4 * i)
  ];
  final nRuns = bd.getUint32(stsc.body + 4);
  final runs = [
    for (var i = 0; i < nRuns; i++)
      (bd.getUint32(stsc.body + 8 + 12 * i), bd.getUint32(stsc.body + 12 + 12 * i))
  ];
  final out = <(int, int)>[];
  var s = 0;
  for (var c = 0; c < chunks.length && s < count; c++) {
    var per = 0;
    for (final (first, spc) in runs) {
      if (first - 1 <= c) per = spc;
    }
    var off = chunks[c];
    for (var k = 0; k < per && s < count; k++) {
      out.add((off, sizes[s]));
      off += sizes[s];
      s++;
    }
  }
  return out;
}

/// Métadonnées QuickTime « mdta » (iPhone) : clé → valeur texte.
Map<String, String> _appleMeta(Uint8List b, _Box meta) {
  final bd = ByteData.sublistView(b);
  // meta QuickTime = simple conteneur ; meta ISO = FullBox (4 octets version/drapeaux en plus)
  var skip = 0;
  if (meta.size >= meta.header + 12 && _fourcc(b, meta.body + 4) != 'hdlr' && _fourcc(b, meta.body + 8) == 'hdlr') {
    skip = 4;
  }
  final keysBox = _child(b, meta, 'keys', skip);
  final ilst = _child(b, meta, 'ilst', skip);
  if (keysBox == null || ilst == null) return const {};
  final keys = <String>[];
  final n = bd.getUint32(keysBox.body + 4);
  var o = keysBox.body + 8;
  for (var i = 0; i < n && o + 8 <= keysBox.end; i++) {
    final sz = bd.getUint32(o);
    if (sz < 8) break;
    keys.add(utf8.decode(b.sublist(o + 8, o + sz), allowMalformed: true));
    o += sz;
  }
  final out = <String, String>{};
  for (final item in _boxes(b, ilst.body, ilst.end)) {
    final idx = bd.getUint32(item.start + 4);              // le « type » est l'indice de la clé
    if (idx < 1 || idx > keys.length) continue;
    final data = _child(b, item, 'data');
    if (data == null || data.size < data.header + 8) continue;
    out[keys[idx - 1]] = utf8.decode(b.sublist(data.body + 8, data.end), allowMalformed: true);
  }
  return out;
}

/// Paquets de télémétrie GoPro, prêts pour [readTelemetry].
List<GpmfSample> readGpmdSamples(RandomRead r, Mp4Info info) =>
    [for (final s in info.gpmd) GpmfSample(s.t, s.duration, r.read(s.offset, s.size))];
