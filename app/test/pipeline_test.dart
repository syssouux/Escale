import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:escale/engine/collect.dart';
import 'package:escale/engine/pipeline.dart';
import 'package:escale/engine/tiles.dart';
import 'package:montage_core/montage_core.dart';

Media v(double fps, double d) => Media(id: '$fps', name: '$fps', ts: 0, isVideo: true, fps: fps, duration: d);

void main() {
  test('cadence de sortie', () {
    expect(chooseFps([]), 30);                                         // photos seules
    expect(chooseFps([v(29.97, 20), v(59.94, 30)]), 30);               // téléphone
    expect(chooseFps([v(50, 60), v(100, 10), v(25, 5)]), 25);          // GoPro en 50 Hz
    expect(chooseFps([v(50, 10), v(30, 40)]), 30);                     // majorité en 30
    expect(chooseFps([v(119.88, 12), v(240, 6)]), 30);                 // ralentis NTSC
    expect(chooseFps([v(200, 8)]), 25);                                // ralenti 50 Hz
  });

  test('fournisseurs de tuiles', () {
    final p = MapPrefs('stadia_outdoors', {});
    expect(p.effective.id, 'osm');                                     // pas de clé : repli
    p.key = 'ab c';
    expect(p.effectiveUrl, 'https://tiles.stadiamaps.com/tiles/outdoors/{z}/{x}/{y}.png?api_key=ab+c');
    p.providerId = 'stadia_smooth';
    expect(p.key, 'ab c');                                             // même clé pour Stadia
    p.providerId = 'maptiler_outdoor';
    expect(p.effective.id, 'osm');
  });

  test('fond de carte par défaut : Stadia, OpenStreetMap sans clé', () {
    expect(kDefaultProvider, 'stadia_outdoors');
    final p = MapPrefs(kDefaultProvider, {});
    expect(p.effective.id, 'osm');
  });

  test('lecture MP4 en isolate depuis une fonction qui tient un objet intransmissible', () async {
    // comme collect(), dont le contexte contient le rappel vers l'interface
    final port = ReceivePort();
    void note(Object m) => port.sendPort.send(m);
    final p = await probeVideoAsync('../montage_core/test/fixtures/gopro_gps9.mp4');
    note(p.duration);
    expect(p.duration, greaterThan(0));
    expect(p.tel, isNotNull);
    port.close();
  });
}
