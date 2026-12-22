import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:escale/engine/live.dart';
import 'package:escale/engine/project.dart';
import 'package:escale/engine/store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:montage_core/montage_core.dart';

import 'helpers.dart';

void main() {
  test('projet enregistré puis relu : retouches, passages, carte et photos animées identiques', () {
    final tmp = Directory.systemTemp.createTempSync('escale');
    final store = ProjectStore.at('${tmp.path}/support', '${tmp.path}/cache');
    final p = project();
    final v = p.candidates.firstWhere((m) => m.id == 'v1');
    v.tel = Telemetry([
      [0, 57.40, -6.20, 120, 3],
      [1, 57.41, -6.21, 122, 4],
    ], [
      [0, 0, 0, 9.8]
    ], [
      [0, 0, 0, 0]
    ], 1754200000);
    p.cost[v] = [0.1, 0.2, 0.3];
    p.setMapDur(5);
    p.shots[0].caption = Caption('Sommet', TextPos.top);
    p.shots[1].fadeIn = true;
    p.shots.insert(2, Shot(v, 8, start: 4.5, hud: true, sound: true));
    final photo = p.shots.firstWhere((s) => !s.media.isVideo && s != p.shots[0]);
    final clip = File('${tmp.path}/support/projets/${p.id}/live_x.mov')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync([0]);
    p.liveVideos[photo.media] = LiveVideo(
        Media(id: '${photo.media.id}#live', name: 'x', ts: photo.media.ts, isVideo: true, duration: 3, fps: 30),
        Uri.file(clip.path).toString());
    photo.live = true;
    p.musicName = 'Morceau.flac';
    p.mapFade = true;
    p.setResolution(uhd: true);

    final j = jsonDecode(jsonEncode(store.encode(p))) as Map<String, dynamic>;
    expect(j['musicUri'], 'file:///musique.flac');
    expect((j['live'] as Map).values.first['uri'], startsWith('file://@support/projets/'));
    final q = store.decode(j, const MontageSettings(tileUrl: 'https://x/{z}/{x}/{y}.png'));

    expect(q.id, p.id);
    expect(q.settings.tileUrl, 'https://x/{z}/{x}/{y}.png');
    expect(q.workDir, store.workDir(p.id));
    expect((q.w, q.h, q.fps), (3840, 2160, 30));
    expect(q.musicName, 'Morceau.flac');
    expect(q.mapFade, isTrue);
    expect(q.candidates.map((m) => m.id), p.candidates.map((m) => m.id));
    expect(q.culled.map((m) => m.id), p.culled.map((m) => m.id));
    expect(q.frames, p.frames);
    expect(q.duration, closeTo(p.duration, 1e-9));
    for (var i = 0; i < p.shots.length; i++) {
      final a = p.shots[i], b = q.shots[i];
      expect(b.media.id, a.media.id);
      expect((b.beats, b.start, b.hud, b.sound, b.fadeIn, b.live), (a.beats, a.start, a.hud, a.sound, a.fadeIn, a.live));
      expect(b.caption?.text, a.caption?.text);
      expect(b.caption?.pos, a.caption?.pos);
    }
    final ca = p.videoCuts(), cb = q.videoCuts();
    expect(cb.keys, ca.keys);
    for (final k in ca.keys) {
      expect((cb[k]!.start, cb[k]!.src, cb[k]!.speed), (ca[k]!.start, ca[k]!.src, ca[k]!.speed));
    }
    final qv = q.candidates.firstWhere((m) => m.id == 'v1');
    expect(q.cost[qv], [0.1, 0.2, 0.3]);
    expect(qv.tel!.gps.length, 2);
    expect(qv.tel!.at(0.5), isNotNull);
    expect(q.effective(q.shots.firstWhere((s) => s.live)).isVideo, isTrue);
    expect(q.uriOf(q.effective(q.shots.firstWhere((s) => s.live))), Uri.file(clip.path).toString());
    tmp.deleteSync(recursive: true);
  });

  test('photos animées Android : vidéo trouvée par XMP, marqueur Samsung ou boîte ftyp', () {
    Uint8List mp4() => Uint8List.fromList([0, 0, 0, 24, ...'ftypisom'.codeUnits, ...List.filled(40, 7)]);
    Uint8List jpeg(String xmp) =>
        Uint8List.fromList([0xFF, 0xD8, ...xmp.codeUnits, ...List.filled(100, 1), 0xFF, 0xD9]);

    final v = mp4();
    final google = Uint8List.fromList([...jpeg('<x GCamera:MotionPhoto="1" Item:Length="${v.length}"/>'), ...v]);
    expect(motionPhotoOffset(google), google.length - v.length);

    final old = Uint8List.fromList([...jpeg('GCamera:MicroVideoOffset="${v.length}"'), ...v]);
    expect(motionPhotoOffset(old), old.length - v.length);

    final samsung = Uint8List.fromList([...jpeg('<x/>'), ...'MotionPhoto_Data'.codeUnits, ...v]);
    expect(motionPhotoOffset(samsung), samsung.length - v.length);

    expect(motionPhotoOffset(jpeg('<x/>')), isNull, reason: 'photo fixe');
  });
}
