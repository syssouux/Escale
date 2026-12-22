import 'package:escale/engine/project.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:montage_core/montage_core.dart';

import 'helpers.dart';

void checkOnBeats(Project p) {
  // chaque coupe tombe sur un temps, le film tient dans la musique, les images sont exactes
  var k = 0, f = 0;
  final fr = p.frames;
  for (var i = 0; i < p.shots.length; i++) {
    expect(p.shots[i].beats, greaterThanOrEqualTo(1));
    k += p.shots[i].beats;
    f += fr[i];
    expect(f, pyRound(p.timeAt(k) * p.fps));
    expect(p.beats.contains(p.timeAt(k)), isTrue);
  }
  expect(p.totalFrames, fr.fold<int>(0, (a, b) => a + b));
  expect(p.duration, lessThanOrEqualTo(p.available + 1e-6));
  if (p.hasMap) expect(fr.last, greaterThan(0));
}

void main() {
  test('le plan automatique devient des plans en temps de musique', () {
    final p = project();
    expect(p.shots, isNotEmpty);
    expect(p.shots.any((s) => s.media.isVideo), isTrue);
    expect(p.shots.any((s) => s.media.id == 'p3'), isFalse, reason: 'photo écartée par le tri');
    checkOnBeats(p);
    // la carte va jusqu'au bout de la musique, comme dans le plan automatique
    expect(p.duration, closeTo(p.available, 0.6));
  });

  test('allonger, raccourcir, retirer, insérer, déplacer : toujours sur les temps', () {
    final p = project();
    final n0 = p.shots.length;
    final b0 = p.shots[1].beats;

    expect(p.resize(1, -100), isNotNull, reason: 'pas en dessous d\'un temps');
    expect(p.resize(1, 2), isNotNull, reason: 'la carte occupe déjà la fin de la musique');
    p.setMapDur(4);
    expect(p.resize(1, 2), isNull);
    expect(p.shots[1].beats, b0 + 2);
    checkOnBeats(p);
    expect(p.resize(1, -1), isNull);
    expect(p.shots[1].beats, b0 + 1);

    final removed = p.shots[2].media;
    expect(p.remove(2), isNull);
    expect(p.shots.length, n0 - 1);
    expect(p.shots.any((s) => identical(s.media, removed)), isFalse);
    checkOnBeats(p);

    final extra = p.candidates.firstWhere((m) => m.id == 'p3');
    expect(p.insert(0, extra), isNull);
    expect(identical(p.shots.first.media, extra), isTrue);
    expect(p.shots.first.beats, p.defaultBeats(extra));
    checkOnBeats(p);

    final last = p.shots.last;
    p.move(p.shots.length - 1, 0);
    expect(identical(p.shots.first, last), isTrue);
    checkOnBeats(p);

    final v = p.candidates.firstWhere((m) => m.id == 'v1');
    p.replace(1, v);
    expect(identical(p.shots[1].media, v), isTrue);
    checkOnBeats(p);
  });

  test('pas d\'insertion au-delà de la musique', () {
    final p = project();
    var refused = false;
    for (var k = 0; k < 400 && !refused; k++) {
      refused = p.insert(0, p.candidates.first) != null;
    }
    expect(refused, isTrue);
    checkOnBeats(p);
    expect(p.remove(0), isNull);
    while (p.shots.length > 1) {
      p.remove(0);
    }
    expect(p.remove(0), isNotNull, reason: 'un plan au moins');
  });

  test('passages vidéo : automatiques sans chevauchement, ou choisis à la main', () {
    final p = project();
    final v = p.candidates.firstWhere((m) => m.id == 'v1');
    p.setMapDur(4);
    p.shots
      ..insert(0, Shot(v, 8))
      ..insert(3, Shot(v, 8));
    final cuts = p.videoCuts();
    final mine = [for (var i = 0; i < p.shots.length; i++) if (identical(p.shots[i].media, v)) cuts[i]!];
    expect(mine.length, greaterThanOrEqualTo(2));
    mine.sort((a, b) => a.start.compareTo(b.start));
    for (var k = 1; k < mine.length; k++) {
      expect(mine[k].start, greaterThanOrEqualTo(mine[k - 1].start + mine[k - 1].src - 1e-6));
    }
    for (final c in mine) {
      expect(c.start + c.src, lessThanOrEqualTo(v.duration));
      expect(c.speed, 1);
    }
    p.shots[0].start = 39;                                  // trop près de la fin : recalé
    final c = p.videoCuts()[0]!;
    expect(c.start + c.src, lessThanOrEqualTo(v.duration - 0.05 + 1e-9));
    expect(c.start, greaterThan(30));

    final slow = p.candidates.firstWhere((m) => m.id == 'v2');   // 120 i/s : ralenti ×4
    p.shots[1] = Shot(slow, 4);
    final s = p.videoCuts()[1]!;
    expect(s.speed, closeTo(0.25, 1e-9));
  });

  test('départ dans la musique : temps décalés, plan refait, retour arrière si impossible', () {
    final p = project();
    final t = p.snapStart(30.1);
    expect(p.music.beats.contains(t), isTrue);
    expect(p.setMusicStart(t), isNull);
    expect(p.musicStart, t);
    expect(p.beats.first, 0);
    expect(p.available, closeTo(120 - t, 1e-9));
    checkOnBeats(p);

    final before = (p.musicStart, p.shots.length);
    expect(p.setMusicStart(p.snapStart(119)), isNotNull);
    expect((p.musicStart, p.shots.length), before);
  });

  test('sans carte, le film finit sur un temps', () {
    final p = project(map: false);
    expect(p.hasMap, isFalse);
    expect(p.mapDur, 0);
    checkOnBeats(p);
    expect(p.frames.length, p.shots.length);
  });
}
