/// Projets enregistrés : tout ce qu'il faut pour rouvrir la timeline sans refaire l'analyse
/// (médias, musique analysée, carte, coûts des passages, retouches).
///
/// Les chemins de fichiers de l'appli sont enregistrés relativement à ses dossiers (@support,
/// @cache) : sur iPhone, le chemin du conteneur change à chaque mise à jour de l'appli.
library;

import 'dart:convert';
import 'dart:io';

import 'package:montage_core/montage_core.dart';
import 'package:path_provider/path_provider.dart';

import 'project.dart';

/// Résumé d'un projet pour la liste de l'accueil.
class ProjectSummary {
  final String id;
  final String title;
  final String dates;
  final int shots;
  final double duration;
  final DateTime modified;
  const ProjectSummary(this.id, this.title, this.dates, this.shots, this.duration, this.modified);
}

class ProjectStore {
  ProjectStore._(this.support, this.cache);

  final String support;
  final String cache;

  static ProjectStore? _instance;

  /// Magasin sur des dossiers donnés (tests).
  factory ProjectStore.at(String support, String cache) => ProjectStore._(support, cache);

  static Future<ProjectStore> open() async {
    return _instance ??= ProjectStore._(
      (await getApplicationSupportDirectory()).path,
      (await getApplicationCacheDirectory()).path,
    );
  }

  /// Dossier de travail d'un projet (photos préparées, aperçus, calques) : effaçable.
  String workDir(String id) => '$cache/escale/$id';

  /// Dossier permanent d'un projet (sauvegarde, vidéos des photos animées).
  String projectDir(String id) => '$support/projets/$id';

  String _rel(String path) {
    if (path.startsWith('file://')) return 'file://${_rel(Uri.parse(path).toFilePath())}';
    if (path.startsWith('$support/')) return '@support/${path.substring(support.length + 1)}';
    if (path.startsWith('$cache/')) return '@cache/${path.substring(cache.length + 1)}';
    return path;
  }

  String _abs(String path) {
    if (path.startsWith('file://')) return Uri.file(_abs(path.substring(7))).toString();
    if (path.startsWith('@support/')) return '$support/${path.substring(9)}';
    if (path.startsWith('@cache/')) return '$cache/${path.substring(7)}';
    return path;
  }

  Future<List<ProjectSummary>> list() async {
    final dir = Directory('$support/projets');
    if (!dir.existsSync()) return [];
    final out = <ProjectSummary>[];
    for (final d in dir.listSync().whereType<Directory>()) {
      final f = File('${d.path}/summary.json');
      if (!f.existsSync()) continue;
      try {
        final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        out.add(ProjectSummary(
          j['id'] as String,
          j['title'] as String,
          j['dates'] as String,
          j['shots'] as int,
          (j['duration'] as num).toDouble(),
          f.lastModifiedSync(),
        ));
      } catch (_) {
        // sauvegarde illisible : ignorée
      }
    }
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  Future<void> delete(String id) async {
    final d = Directory(projectDir(id));
    if (d.existsSync()) d.deleteSync(recursive: true);
    final w = Directory(workDir(id));
    if (w.existsSync()) w.deleteSync(recursive: true);
  }

  Future<void> save(Project p) async {
    final dir = Directory(projectDir(p.id))..createSync(recursive: true);
    final json = jsonEncode(encode(p));
    // écriture atomique : un projet n'est jamais à moitié enregistré
    final tmp = File('${dir.path}/project.json.tmp')..writeAsStringSync(json);
    tmp.renameSync('${dir.path}/project.json');
    File('${dir.path}/summary.json').writeAsStringSync(jsonEncode({
      'id': p.id,
      'title': p.title,
      'dates': p.dates,
      'shots': p.shots.length,
      'duration': p.duration,
    }));
  }

  Future<Project> load(String id, MontageSettings current) async {
    final j = jsonDecode(File('${projectDir(id)}/project.json').readAsStringSync()) as Map<String, dynamic>;
    return decode(j, current);
  }

  // ── encodage

  Map<String, Object?> encode(Project p) {
    final index = Map<Media, int>.identity();
    for (var i = 0; i < p.candidates.length; i++) {
      index[p.candidates[i]] = i;
    }
    int ix(Media m) => index[m]!;
    final s = p.settings;
    return {
      'version': 1,
      'id': p.id,
      'title': p.title,
      'dates': p.dates,
      'musicUri': _rel(p.musicUri),
      'musicName': p.musicName,
      'musicStart': p.musicStart,
      'mapDur': p.mapDur,
      'mapFade': p.mapFade,
      'fps': p.fps,
      'w': p.w,
      'h': p.h,
      'selection': p.selection,
      'settings': {
        'vertical': s.vertical,
        'hud': s.hud,
        'map': s.map,
        'cull': s.cull,
        'maxJumpKm': s.maxJumpKm,
        'videoFactor': s.videoFactor,
      },
      'music': {
        'beats': p.music.beats,
        'strength': p.music.strength,
        'loud': p.music.loud,
        'period': p.music.periodS,
        'duration': p.music.duration,
      },
      'beats': p.beats,
      'media': [
        for (final m in p.candidates)
          {
            'id': m.id,
            'name': m.name,
            'ts': m.ts,
            'video': m.isVideo,
            'dated': m.dated,
            'duration': m.duration,
            'fps': m.fps,
            if (m.gps != null) 'gps': [m.gps!.lat, m.gps!.lon],
            // la télémétrie GoPro garde le GPS (HUD, carte) ; accéléromètre et gyroscope ont
            // déjà servi au choix des passages (coûts enregistrés à part)
            if (m.tel != null) 'tel': {'gps': m.tel!.gps, 'utc0': m.tel!.utc0},
            'sharp': m.sharp,
            'dhash': m.dhash,
            'selected': m.selected,
            if (p.uris[m] != null) 'uri': _rel(p.uris[m]!),
          }
      ],
      'planPool': [for (final m in p.planPool) ix(m)],
      'culled': [for (final m in p.culled) ix(m)],
      'dropped': [for (final m in p.dropped) ix(m)],
      'map': [
        for (final it in p.mapItems)
          [it.lat, it.lon, it.kind.index, it.seg is Media && index.containsKey(it.seg) ? index[it.seg] : null]
      ],
      'cost': {for (final e in p.cost.entries) if (index.containsKey(e.key)) '${ix(e.key)}': e.value},
      'live': {
        for (final e in p.liveVideos.entries)
          '${ix(e.key)}': {
            'uri': _rel(e.value.uri),
            'duration': e.value.video.duration,
            'fps': e.value.video.fps,
          }
      },
      'shots': [
        for (final sh in p.shots)
          {
            'm': ix(sh.media),
            'beats': sh.beats,
            if (sh.start != null) 'start': sh.start,
            'hud': sh.hud,
            if (sh.caption != null) 'caption': {'text': sh.caption!.text, 'pos': sh.caption!.pos.index},
            'sound': sh.sound,
            'fadeIn': sh.fadeIn,
            'live': sh.live,
          }
      ],
    };
  }

  Project decode(Map<String, dynamic> j, MontageSettings current) {
    List<double> dl(Object? v) => [for (final x in v as List) (x as num).toDouble()];
    List<List<double>> dll(Object? v) => [for (final r in v as List) dl(r)];

    final media = <Media>[];
    final uris = Map<Media, String>.identity();
    for (final o in (j['media'] as List).cast<Map<String, dynamic>>()) {
      final gps = o['gps'] as List?;
      final tel = o['tel'] as Map<String, dynamic>?;
      final m = Media(
        id: o['id'] as String,
        name: o['name'] as String,
        ts: (o['ts'] as num).toDouble(),
        isVideo: o['video'] as bool,
        dated: o['dated'] as bool? ?? false,
        duration: (o['duration'] as num).toDouble(),
        fps: (o['fps'] as num).toDouble(),
        gps: gps == null ? null : LatLon((gps[0] as num).toDouble(), (gps[1] as num).toDouble()),
        tel: tel == null ? null : Telemetry(dll(tel['gps']), const [], const [], (tel['utc0'] as num?)?.toDouble()),
        sharp: (o['sharp'] as num).toDouble(),
        dhash: o['dhash'] as int,
        selected: o['selected'] as bool? ?? false,
      );
      media.add(m);
      final u = o['uri'] as String?;
      if (u != null) uris[m] = _abs(u);
    }
    Media at(Object? i) => media[i as int];

    final st = j['settings'] as Map<String, dynamic>;
    final settings = MontageSettings(
      vertical: st['vertical'] as bool,
      hud: st['hud'] as bool,
      map: st['map'] as bool,
      cull: st['cull'] as bool,
      maxJumpKm: (st['maxJumpKm'] as num).toDouble(),
      videoFactor: st['videoFactor'] as int,
      tileUrl: current.tileUrl,                          // fond de carte : réglage du moment
      attribution: current.attribution,
    );
    final mu = j['music'] as Map<String, dynamic>;
    final id = j['id'] as String;
    final p = Project(
      id: id,
      music: MusicAnalysis(dl(mu['beats']), dl(mu['strength']), dl(mu['loud']), (mu['period'] as num).toDouble(),
          (mu['duration'] as num).toDouble()),
      musicUri: _abs(j['musicUri'] as String),
      fps: j['fps'] as int,
      w: j['w'] as int,
      h: j['h'] as int,
      candidates: media,
      planPool: [for (final i in j['planPool'] as List) at(i)],
      culled: Set<Media>.identity()..addAll([for (final i in j['culled'] as List) at(i)]),
      uris: uris,
      mapItems: [
        for (final r in (j['map'] as List).cast<List>())
          MapPoint((r[0] as num).toDouble(), (r[1] as num).toDouble(), PointKind.values[r[2] as int],
              r[3] == null ? null : at(r[3]))
      ],
      settings: settings,
      selection: j['selection'] as bool,
      workDir: workDir(id),
      title: j['title'] as String,
      dates: j['dates'] as String,
    );
    p.musicName = j['musicName'] as String? ?? '';
    p.musicStart = (j['musicStart'] as num).toDouble();
    p.mapDur = (j['mapDur'] as num).toDouble();
    p.mapFade = j['mapFade'] as bool? ?? false;
    p.beats = dl(j['beats']);
    p.dropped = [for (final i in j['dropped'] as List) at(i)];
    for (final e in (j['cost'] as Map<String, dynamic>).entries) {
      p.cost[media[int.parse(e.key)]] = dl(e.value);
    }
    for (final e in (j['live'] as Map<String, dynamic>).entries) {
      final photo = media[int.parse(e.key)];
      final v = e.value as Map<String, dynamic>;
      final uri = _abs(v['uri'] as String);
      if (!File(uri.startsWith('file://') ? Uri.parse(uri).toFilePath() : uri).existsSync()) continue;
      p.liveVideos[photo] = LiveVideo(
        Media(
          id: '${photo.id}#live',
          name: photo.name,
          ts: photo.ts,
          isVideo: true,
          duration: (v['duration'] as num).toDouble(),
          fps: (v['fps'] as num).toDouble(),
        ),
        uri,
      );
    }
    p.shots = [
      for (final o in (j['shots'] as List).cast<Map<String, dynamic>>())
        Shot(
          at(o['m']),
          o['beats'] as int,
          start: (o['start'] as num?)?.toDouble(),
          hud: o['hud'] as bool? ?? false,
          caption: o['caption'] == null
              ? null
              : Caption((o['caption'] as Map)['text'] as String, TextPos.values[(o['caption'] as Map)['pos'] as int]),
          sound: o['sound'] as bool? ?? false,
          fadeIn: o['fadeIn'] as bool? ?? false,
          live: o['live'] as bool? ?? false,
        )
    ];
    return p;
  }
}
