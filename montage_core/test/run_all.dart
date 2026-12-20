// Tests de non-régression contre le script Python de référence (sans dépendance).
//
//   dart run test/run_all.dart            (depuis montage_core/)
//
// Les fixtures sont produites par tools/make_fixtures.py à partir de montage.py, carte.py et
// gopro.py : chaque test vérifie que le portage Dart donne les mêmes résultats.
// ignore_for_file: avoid_relative_lib_imports
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../lib/montage_core.dart';

late String fx;
var passes = 0, failures = 0;

void check(String name, bool ok, [Object detail = '']) {
  if (ok) {
    passes++;
    print('  ok    $name');
  } else {
    failures++;
    print('  ÉCHEC $name  $detail');
  }
}

dynamic load(String f) => jsonDecode(File('$fx/$f').readAsStringSync());

List<double> dl(dynamic l) => [for (final v in l as List) (v as num).toDouble()];

double maxDiff(List<double> a, List<double> b) {
  if (a.length != b.length) return double.infinity;
  var m = 0.0;
  for (var i = 0; i < a.length; i++) {
    m = math.max(m, (a[i] - b[i]).abs());
  }
  return m;
}

bool close(double a, double b, [double tol = 1e-9]) => (a - b).abs() <= tol * math.max(1.0, b.abs());

Float32List readF32(String f) {
  final b = File('$fx/$f').readAsBytesSync();
  final bd = ByteData.sublistView(b);
  return Float32List.fromList([for (var i = 0; i < b.length ~/ 4; i++) bd.getFloat32(i * 4, Endian.little)]);
}

MusicAnalysis musicFromFixture(Map j) => MusicAnalysis(dl(j['beats']), dl(j['strength']), dl(j['loud']),
    (j['period_s'] as num).toDouble(), (j['duration'] as num).toDouble());

void testMusic(String name) {
  print('Musique $name');
  final j = load(name) as Map;
  final y = readF32(j['pcm'] as String);
  check('PCM lu', y.length == j['n'], '${y.length} ≠ ${j['n']}');
  final sw = Stopwatch()..start();
  final oe = onsetEnvelope(y);
  final dEnv = maxDiff(oe.env, dl(j['env']));
  check('enveloppe d\'attaque', dEnv < 1e-6, 'écart max $dEnv');
  check('instants des trames', maxDiff(oe.t, dl(j['t'])) < 1e-9);
  final p = beatPeriod(dl(j['env']));
  check('période (trames)', close(p, (j['period_frames'] as num).toDouble(), 1e-9), '$p');
  final a = analyseMusic(y);
  sw.stop();
  final exp = musicFromFixture(j);
  check('nombre de temps', a.beats.length == exp.beats.length, '${a.beats.length} ≠ ${exp.beats.length}');
  check('instants des temps', maxDiff(a.beats, exp.beats) < 1e-6, maxDiff(a.beats, exp.beats));
  check('force des temps', maxDiff(a.strength, exp.strength) < 1e-6, maxDiff(a.strength, exp.strength));
  check('sonie par temps', maxDiff(a.loud, exp.loud) < 1e-6, maxDiff(a.loud, exp.loud));
  check('période (s)', close(a.periodS, exp.periodS, 1e-9), '${a.periodS}');
  check('durée', close(a.duration, exp.duration), '${a.duration}');
  print('        (${a.bpm.toStringAsFixed(1)} BPM, ${a.beats.length} temps, ${sw.elapsedMilliseconds} ms)');
}

void testPlan() {
  print('Plan de montage');
  final j = load('plan.json') as Map;
  final music = musicFromFixture(load(j['music'] as String) as Map);
  for (final s in (j['scenarios'] as List).cast<Map>()) {
    final name = s['name'] as String;
    final e = s['expected'] as Map;
    final media = [
      for (final m in (s['media'] as List).cast<Map>())
        Media(
            id: m['id'] as String,
            name: m['id'] as String,
            ts: (m['ts'] as num).toDouble(),
            isVideo: m['video'] as bool,
            duration: (m['duration'] as num).toDouble(),
            fps: (m['fps'] as num).toDouble(),
            sharp: (m['sharp'] as num).toDouble())
    ];
    final plan = planMontage(media, music,
        PlanOptions(selection: s['selection'] as bool, hasMap: s['has_map'] as bool));
    final g = plan.grid;
    check('$name : grille', g.phase == e['phase'] && g.blockBeats == e['K'],
        'phase ${g.phase}/${e['phase']} K ${g.blockBeats}/${e['K']}');
    final st = (e['stats'] as Map).cast<String, int>();
    check('$name : blocs calme/normal/intense',
        st.length == g.stats.length && st.entries.every((x) => g.stats[x.key] == x.value), '${g.stats} ≠ $st');
    check('$name : début de la carte', close(plan.tMap, (e['t_map'] as num).toDouble()), '${plan.tMap}');
    check('$name : cases normales / retenues', plan.n0 == e['n0'] && plan.target == e['target'],
        '${plan.n0}/${plan.target} ≠ ${e['n0']}/${e['target']}');
    final ids = [for (final m in plan.shots) m?.id ?? 'MAP'];
    check('$name : ordre des plans', ids.join(',') == (e['shots'] as List).join(','),
        '\n          dart   ${ids.join(',')}\n          python ${(e['shots'] as List).join(',')}');
    check('$name : médias écartés', plan.dropped.map((m) => m.id).join(',') == (e['dropped'] as List).join(','));
    final reps = (e['reps'] as Map).cast<String, int>(), w = (e['w'] as Map).cast<String, int>();
    check('$name : répétitions et poids',
        plan.kept.every((m) => plan.reps[m] == reps[m.id] && plan.weight[m] == w[m.id]) &&
            plan.kept.length == reps.length);
    check('$name : bornes', maxDiff(plan.bounds, dl(e['bounds'])) < 1e-9, maxDiff(plan.bounds, dl(e['bounds'])));
    check('$name : images par plan', plan.nframes.join(',') == (e['nframes'] as List).join(','));
    check('$name : ratio', close(plan.ratio, (e['ratio'] as num).toDouble()), '${plan.ratio}');
  }
}

void testWindows() {
  print('Choix des passages vidéo');
  var k = 0;
  for (final c in (load('windows.json') as List).cast<Map>()) {
    final s = pickWindows(dl(c['cost']), (c['duration'] as num).toDouble(), (c['src_len'] as num).toDouble(),
        c['count'] as int);
    check('cas ${k++} (${c['duration']} s, ${c['count']} × ${c['src_len']} s)', maxDiff(s, dl(c['starts'])) < 1e-9,
        '$s ≠ ${c['starts']}');
  }
}

void testGopro() {
  print('MP4 et télémétrie GoPro');
  final j = load('gopro.json') as Map;
  for (final key in ['gps5', 'gps9']) {
    final e = j[key] as Map;
    final r = FileRead.open('$fx/${e['file']}');
    final info = readMp4Info(r);
    check('$key : durée', close(info.duration, (e['duration'] as num).toDouble(), 1e-6), '${info.duration}');
    check('$key : cadence', close(info.fps ?? 0, (e['fps'] as num).toDouble(), 1e-6), '${info.fps}');
    check('$key : date de création',
        info.creationTime?.isAtSameMomentAs(DateTime.parse(e['creation_time'] as String)) ?? false,
        '${info.creationTime}');
    final samples = (e['gpmd_samples'] as List).cast<Map>();
    check('$key : échantillons gpmd', info.gpmd.length == samples.length &&
        [for (var i = 0; i < samples.length; i++) i].every((i) =>
            info.gpmd[i].offset == samples[i]['offset'] && info.gpmd[i].size == samples[i]['size'] &&
            close(info.gpmd[i].t, (samples[i]['t'] as num).toDouble(), 1e-6) &&
            close(info.gpmd[i].duration, (samples[i]['dur'] as num).toDouble(), 1e-6)),
        info.gpmd.take(2).map((s) => '${s.offset}/${s.size}/${s.t}').join(' '));
    final tel = readTelemetry(readGpmdSamples(r, info));
    r.close();
    final gps = (e['gps'] as List).map(dl).toList();
    var dg = 0.0;
    if (tel.gps.length == gps.length) {
      for (var i = 0; i < gps.length; i++) {
        dg = math.max(dg, maxDiff(tel.gps[i], gps[i]));
      }
    }
    check('$key : points GPS', tel.gps.length == gps.length && dg < 1e-6, '${tel.gps.length}/${gps.length}, écart $dg');
    check('$key : accéléro / gyro', tel.accl.length == e['accl_n'] && tel.gyro.length == e['gyro_n']);
    final ah = (e['accl_head'] as List).map(dl).toList();
    check('$key : premières mesures accéléro',
        [for (var i = 0; i < ah.length; i++) maxDiff(tel.accl[i], ah[i])].every((d) => d < 1e-9));
    final gs = [for (var c = 0; c < 4; c++) tel.gyro.fold<double>(0, (a, row) => a + row[c])];
    check('$key : somme gyro', maxDiff(gs, dl(e['gyro_sum'])) < 1e-6, '$gs');
    check('$key : heure UTC', close(tel.utc0 ?? 0, (e['utc0'] as num).toDouble(), 1e-9), '${tel.utc0}');
    final at = tel.at(5.0)!;
    check('$key : vitesse/altitude à 5 s', maxDiff([at.$1, at.$2], dl(e['at_5s'])) < 1e-6, '$at');
    final cost = windowCost(tel, info.duration)!;
    check('$key : coût des fenêtres', maxDiff(cost, dl(e['window_cost'])) < 1e-6,
        'écart ${maxDiff(cost, dl(e['window_cost']))}');
  }
  final p = j['phone'] as Map;
  final r = FileRead.open('$fx/${p['file']}');
  final info = readMp4Info(r);
  r.close();
  check('téléphone : durée et cadence',
      close(info.duration, (p['duration'] as num).toDouble(), 1e-6) && close(info.fps ?? 0, (p['fps'] as num).toDouble(), 1e-6),
      '${info.duration} ${info.fps}');
  check('téléphone : date',
      info.creationTime?.isAtSameMomentAs(DateTime.parse(p['creation_time'] as String)) ?? false, '${info.creationTime}');
  final g = dl(p['gps']);
  check('téléphone : position', info.location != null && close(info.location!.lat, g[0]) && close(info.location!.lon, g[1]),
      '${info.location}');
}

int parseHash(String hex) => BigInt.parse(hex, radix: 16).toSigned(64).toInt();

void testQuality() {
  print('Netteté, dHash, tri des photos');
  final j = load('quality.json') as Map;
  for (final p in (j['photos'] as List).cast<Map>()) {
    final gray = File('$fx/${p['gray']}').readAsBytesSync();
    final w = p['w'] as int, h = p['h'] as int;
    final s = sharpness(gray, w, h);
    final exp = (p['sharp'] as num).toDouble();
    check('${p['name']} : netteté', (s - exp).abs() <= 1e-3 * exp + 1e-6, '$s ≠ $exp');
    final hx = parseHash(p['dhash'] as String);
    check('${p['name']} : dHash (vignette 9×8 Python)', dHashFrom9x8((p['small9x8'] as List).cast<int>()) == hx);
    final mine = dHashFrom9x8(resizeBilinear(gray, w, h, 9, 8));
    final ham = popcount64(mine ^ hx);
    check('${p['name']} : dHash (réduction Dart)', ham <= 2, '$ham bits d\'écart');
  }
  final c = j['cull'] as Map;
  final media = [
    for (final m in (c['input'] as List).cast<Map>())
      Media(
          id: m['id'] as String,
          name: m['id'] as String,
          ts: (m['ts'] as num).toDouble(),
          sharp: (m['sharp'] as num).toDouble(),
          dhash: parseHash(m['dhash'] as String))
  ];
  final res = cullPhotos(media);
  check('tri : photos gardées', res.kept.map((m) => m.id).join(',') == (c['kept'] as List).join(','),
      res.kept.map((m) => m.id).join(','));
  check('tri : rafales / floues', res.duplicates == c['n_dup'] && res.blurred == c['n_blur'],
      '${res.duplicates}/${res.blurred}');
}

void testShake() {
  print('Tremblement (vidéos sans télémétrie)');
  final j = load('shake.json') as Map;
  final w = j['w'] as int, h = j['h'] as int, n = j['n'] as int;
  final raw = File('$fx/${j['frames']}').readAsBytesSync();
  final frames = [for (var i = 0; i < n; i++) Uint8List.sublistView(raw, i * w * h, (i + 1) * w * h)];
  final s = shakeProfile(frames, w, h);
  check('profil de secousse', maxDiff(s, dl(j['expected'])) < 1e-6, 'écart ${maxDiff(s, dl(j['expected']))}');
}

void testGeo() {
  print('Carte');
  final j = load('geo.json') as Map;
  final segs = <int, Object>{};
  MapPoint pt(List r) => MapPoint((r[0] as num).toDouble(), (r[1] as num).toDouble(),
      r[2] == 'pin' ? PointKind.pin : PointKind.track, r[3] == null ? null : segs.putIfAbsent(r[3] as int, Object.new));
  final items = [for (final r in j['items'] as List) pt(r as List)];
  final res = dropJumps(items, (j['max_km'] as num).toDouble());
  final kept = (j['kept'] as List).cast<List>();
  check('sauts GPS : points gardés', res.kept.length == kept.length &&
      [for (var i = 0; i < kept.length; i++) i].every((i) =>
          close(res.kept[i].lat, (kept[i][0] as num).toDouble()) && close(res.kept[i].lon, (kept[i][1] as num).toDouble())),
      '${res.kept.length}/${kept.length}');
  check('sauts GPS : ignorés', res.droppedPins == j['far_pins'] && res.droppedTrackPoints == j['far_pts'],
      '${res.droppedPins}/${res.droppedTrackPoints}');
  final lat = [for (final p in res.kept) p.lat], lon = [for (final p in res.kept) p.lon];
  final w = j['W'] as int, h = j['H'] as int;
  final z = chooseZoom(lat, lon, w, h);
  check('zoom', z == j['zoom'], '$z');
  final wp = [for (var i = 0; i < 5; i++) worldPx(lat[i], lon[i], z)];
  final ew = (j['world'] as List).cast<List>();
  check('projection Web Mercator', [for (var i = 0; i < 5; i++) i].every((i) =>
      close(wp[i].$1, (ew[i][0] as num).toDouble()) && close(wp[i].$2, (ew[i][1] as num).toDouble())));
  final geom = MapGeometry.build(res.kept, w, h);
  check('origine de la carte', geom.x0 == j['x0'] && geom.y0 == j['y0'], '${geom.x0},${geom.y0}');
  final km = kmBetween(lat[1], lon[1], lat[2], lon[2]) + kmBetween(lat[2], lon[2], lat[3], lon[3]);
  check('distance (haversine)', close(km, (j['km'] as num).toDouble(), 1e-9), '$km');
  final (i, _, u) = geom.revealAt(geom.cumLen.isEmpty ? 0 : 299, 300);
  check('animation : tracé complet à la fin', i == geom.points.length - 1 && u == 1.0);
}

void testDates() {
  print('Dates');
  for (final c in ((load('geo.json') as Map)['months'] as List).cast<Map>()) {
    final s = monthRange(dl(c['stamps']));
    check('« ${c['expected']} »', s == c['expected'], s);
  }
}

void main(List<String> args) {
  fx = args.isNotEmpty ? args[0] : '${File(Platform.script.toFilePath()).parent.path}/fixtures';
  final tests = [
    () => testMusic('music_128.json'),
    () => testMusic('music_97.json'),
    testPlan,
    testWindows,
    testGopro,
    testQuality,
    testShake,
    testGeo,
    testDates,
  ];
  for (final t in tests) {
    try {
      t();
    } catch (e, st) {
      failures++;
      print('  ERREUR $e\n$st');
    }
  }
  print('\n$passes réussis, $failures échecs');
  exit(failures == 0 ? 0 : 1);
}
