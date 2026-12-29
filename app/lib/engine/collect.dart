/// Collecte des médias depuis la galerie (photo_manager) : dates, positions, télémétrie
/// GoPro, qualité des photos. Produit les `Media` de montage_core.
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart' show DateTimeRange;
import 'package:montage_core/montage_core.dart';
import 'package:photo_manager/photo_manager.dart';

import 'native.dart';
import '../l10n.dart';

typedef StepCallback = void Function(String message, double? progress);

class Album {
  final AssetPathEntity path;
  final int count;
  const Album(this.path, this.count);
  String get name => path.isAll ? tr('Toutes les photos et vidéos', 'All photos and videos') : path.name;
}

/// Accès à la photothèque, avec la position des photos (ACCESS_MEDIA_LOCATION sur Android).
Future<bool> requestAccess() async {
  final st = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
          androidPermission: AndroidPermission(type: RequestType.common, mediaLocation: true)));
  return st.hasAccess;
}

Future<List<Album>> listAlbums() async {
  final paths = await PhotoManager.getAssetPathList(type: RequestType.common);
  return [for (final p in paths) Album(p, await p.assetCountAsync)];
}

Future<List<AssetEntity>> _assets(AssetPathEntity p, DateTimeRange? range) async {
  final n = await p.assetCountAsync;
  final out = <AssetEntity>[];
  for (var s = 0; s < n; s += 500) {
    out.addAll(await p.getAssetListRange(start: s, end: math.min(n, s + 500)));
  }
  if (range == null) return out;
  final end = range.end.add(const Duration(days: 1));
  return [
    for (final a in out)
      if (!a.createDateTime.isBefore(range.start) && a.createDateTime.isBefore(end)) a
  ];
}

class VideoProbe {
  final double duration;
  final double? fps;
  final double? created;
  final LatLon? location;
  final Telemetry? tel;
  const VideoProbe(this.duration, this.fps, this.created, this.location, this.tel);
}

/// Lecture du MP4 (en isolate : jamais sur le fil de l'interface).
VideoProbe probeVideo(String path) {
  final r = FileRead.open(path);
  try {
    final info = readMp4Info(r);
    final tel = info.gpmd.isEmpty ? null : readTelemetry(readGpmdSamples(r, info));
    final ct = info.creationTime;
    double? created;
    if (ct != null) {
      created = tel != null && tel.utc0 == null
          // GoPro sans fix GPS : creation_time est l'heure locale malgré le « Z »
          ? DateTime(ct.year, ct.month, ct.day, ct.hour, ct.minute, ct.second).millisecondsSinceEpoch / 1000
          : ct.millisecondsSinceEpoch / 1000;
    }
    return VideoProbe(info.duration, info.fps, created, info.location, tel);
  } finally {
    r.close();
  }
}

/// [probeVideo] dans un isolate. La closure est créée ici, où seul [path] est visible : créée
/// dans [collect], elle emporterait tout le contexte de la fonction (dont le rappel vers
/// l'interface, intransmissible) et l'isolate refuserait de démarrer.
Future<VideoProbe> probeVideoAsync(String path) => Isolate.run(() => probeVideo(path));

class Collected {
  /// Candidats au montage (pré-tri s'il y en a un), triés chronologiquement.
  final List<Media> pool;

  /// Tous les médias du voyage (dossier principal ∪ pré-tri), pour la carte.
  final List<Media> everything;

  /// Adresse de chaque média (content:// sur Android, ph:// sur iOS).
  final Map<Media, String> uris;

  const Collected(this.pool, this.everything, this.uris);
}

Future<Collected> collect({
  required AssetPathEntity source,
  AssetPathEntity? selection,
  DateTimeRange? range,
  required StepCallback onStep,
}) async {
  final main = await _assets(source, range);
  final sel = selection == null ? <AssetEntity>[] : await _assets(selection, null);
  final selIds = {for (final a in sel) a.id};
  final all = <String, AssetEntity>{for (final a in main) a.id: a, for (final a in sel) a.id: a};
  final uris = Map<Media, String>.identity();
  final byId = <String, Media>{};
  var k = 0;
  for (final a in all.values) {
    // progression de la collecte : lecture 0 → 0,6 puis analyse des photos 0,6 → 1
    onStep(tr('Lecture des médias (${++k}/${all.length})', 'Reading media ($k/${all.length})'), 0.6 * k / all.length);
    if (a.type != AssetType.image && a.type != AssetType.video) continue;
    // Android : content://… ; iOS : identifiant de la photothèque, résolu par le moteur natif
    // (photo_manager ne donne pas d'adresse de fichier pour les photos sur iOS)
    final uri = Platform.isIOS ? 'ph://${a.id}' : await a.getMediaUrl();
    if (uri == null) continue;
    final m = Media(
      id: a.id,
      name: a.title ?? a.id,
      ts: a.createDateTime.millisecondsSinceEpoch / 1000,
      isVideo: a.type == AssetType.video,
      dated: true,
      duration: a.duration.toDouble(),
      selected: selIds.contains(a.id),
    );
    final ll = await a.latlngAsync();
    if (ll != null && (ll.latitude != 0 || ll.longitude != 0)) m.gps = LatLon(ll.latitude, ll.longitude);
    if (m.isVideo) {
      try {
        final (path, h) = await NativeEngine.openFd(uri);
        try {
          final p = await probeVideoAsync(path);
          if (p.duration > 0) m.duration = p.duration;
          m.fps = p.fps ?? 30;
          m.tel = p.tel;
          final utc0 = p.tel?.utc0;
          if (utc0 != null) {
            m.ts = utc0;                                   // heure GPS : la plus fiable
          } else if (p.created != null) {
            m.ts = p.created!;
          }
          final g = p.tel?.gps;
          if (g != null && g.isNotEmpty) {
            m.gps = LatLon(g.first[1], g.first[2]);
          } else {
            m.gps ??= p.location;
          }
        } finally {
          await NativeEngine.closeFd(h);
        }
      } catch (_) {
        // vidéo illisible par le lecteur MP4 : on garde les métadonnées de la galerie
      }
    }
    uris[m] = uri;
    byId[a.id] = m;
  }
  final everything = byId.values.toList()..sort((a, b) => a.ts.compareTo(b.ts));
  List<Media> pool;
  if (selection == null) {
    pool = List.of(everything);
  } else {
    pool = [for (final m in everything) if (m.selected) m];
    if (!pool.any((m) => m.isVideo)) {                    // pré-tri sans vidéo : on garde celles
      pool.addAll(everything.where((m) => m.isVideo && !m.selected));   // du dossier principal
      pool.sort((a, b) => a.ts.compareTo(b.ts));
    }
  }
  var q = 0;
  final photos = pool.where((m) => !m.isVideo).toList();
  for (final m in photos) {
    onStep(tr('Analyse des photos (${++q}/${photos.length})', 'Checking photos ($q/${photos.length})'),
        0.6 + 0.4 * q / math.max(1, photos.length));
    await _quality(all[m.id]!, m);
  }
  return Collected(pool, everything, uris);
}

/// Netteté et dHash sur la vignette de la galerie (~512 px).
Future<void> _quality(AssetEntity a, Media m) async {
  final bytes = await a.thumbnailDataWithSize(const ThumbnailSize(512, 512), quality: 90);
  if (bytes == null) return;
  final codec = await ui.instantiateImageCodec(bytes);
  final img = (await codec.getNextFrame()).image;
  final rgba = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final w = img.width, h = img.height;
  img.dispose();
  codec.dispose();
  if (rgba == null || w < 16 || h < 16) return;
  final gray = Uint8List(w * h);
  for (var i = 0; i < w * h; i++) {                     // luminance ITU-R 601 (comme Pillow « L »)
    final r = rgba.getUint8(4 * i), g = rgba.getUint8(4 * i + 1), b = rgba.getUint8(4 * i + 2);
    gray[i] = (r * 299 + g * 587 + b * 114 + 500) ~/ 1000;
  }
  final (s, d) = photoQuality(gray, w, h);
  m.sharp = s;
  m.dhash = d;
}
