import 'dart:typed_data';

import 'package:escale/engine/collect.dart' show StepCallback;
import 'package:escale/engine/pipeline.dart';
import 'package:escale/l10n.dart';
import 'package:escale/ui/services.dart';
import 'package:escale/ui/timeline_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:montage_core/montage_core.dart';

import 'helpers.dart';

class FakeServices implements TimelineServices {
  final played = <double>[];
  var paused = 0;
  Project? exported;
  final analysed = <Media>[];

  @override
  Future<Uint8List?> thumb(Media m) async => null;

  @override
  Future<List<String>> clipFrames(Project p, Media m, VideoCut c) async => const [];

  @override
  Future<void> musicPlay(String uri, double at) async => played.add(at);

  @override
  Future<void> musicPause() async => paused++;

  @override
  Future<double> musicPosition() async => played.isEmpty ? 0 : played.last;

  @override
  Future<void> analyse(Project p, Media m) async {
    analysed.add(m);
    p.cost[m] = centerCost(m.duration);
  }

  @override
  Future<MontageResult> export(Project p, StepCallback onStep) async {
    onStep('Encodage de la vidéo', 0.5);
    exported = p;
    return const MontageResult('content://film', '2025-08 - Skye.mp4', ['Montage enregistré : 2025-08 - Skye.mp4']);
  }

  @override
  Future<void> openVideo(String uri) async {}

  var saves = 0;

  @override
  Future<LiveVideo?> live(Project p, Media photo) async {
    final v = Media(id: '${photo.id}#live', name: photo.name, ts: photo.ts, isVideo: true, duration: 3, fps: 30);
    final l = LiveVideo(v, 'file:///tmp/${photo.id}.mov');
    p.liveVideos[photo] = l;
    return l;
  }

  @override
  Future<void> save(Project p) async => saves++;
}

/// Fait défiler la bande des plans jusqu'à [shot] (les vignettes sont construites à la demande).
Future<void> showTile(WidgetTester tester, Shot shot) async {
  final strip = find.descendant(of: find.byType(ReorderableListView), matching: find.byType(Scrollable)).first;
  await tester.drag(strip, const Offset(5000, 0));
  await tester.pumpAndSettle();
  await tester.scrollUntilVisible(find.byKey(ObjectKey(shot)), 120, scrollable: strip);
  await tester.pumpAndSettle();
}

void main() {
  isEnglish = false;                                   // textes de l'interface en français

  testWidgets('timeline : durée, retrait, insertion, texte, passage, lecture, réglages, export', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);

    final p = project();
    p.setMapDur(4);                                       // de la place pour allonger
    final sv = FakeServices();
    await tester.pumpWidget(MaterialApp(home: TimelinePage(project: p, services: sv)));
    await tester.pumpAndSettle();
    expect(find.text('Timeline'), findsOneWidget);
    expect(find.textContaining('plans + carte'), findsOneWidget);

    // durée d'un plan
    await tester.tap(find.byKey(ObjectKey(p.shots[1])));
    await tester.pumpAndSettle();
    final b = p.shots[1].beats;
    await tester.tap(find.text('+1 temps'));
    await tester.pumpAndSettle();
    expect(p.shots[1].beats, b + 1);
    await tester.tap(find.text('−1 temps'));
    await tester.pumpAndSettle();
    expect(p.shots[1].beats, b);

    // retrait
    final n = p.shots.length;
    final gone = p.shots[1];
    await tester.tap(find.text('Retirer'));
    await tester.pumpAndSettle();
    expect(p.shots.length, n - 1);
    expect(p.shots.contains(gone), isFalse);

    // insertion depuis la grille des médias
    await tester.tap(find.byKey(ObjectKey(p.shots[0])));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Insérer après'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Choisir un média'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(GridView), matching: find.byType(InkWell)).first);
    await tester.pumpAndSettle();
    expect(p.shots.length, n);

    // texte sur le plan
    await tester.tap(find.text('Texte'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Sommet du Quiraing');
    await tester.tap(find.text('Haut'));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    final captioned = p.shots.where((s) => s.caption != null).toList();
    expect(captioned.single.caption!.text, 'Sommet du Quiraing');
    expect(captioned.single.caption!.pos, TextPos.top);

    // passage d'une vidéo choisi à la main
    final vi = p.shots.indexWhere((s) => s.media.isVideo);
    expect(vi, greaterThanOrEqualTo(0));
    await showTile(tester, p.shots[vi]);
    await tester.tap(find.byKey(ObjectKey(p.shots[vi])));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Passage'));
    await tester.pumpAndSettle();
    expect(find.text('Passage de la vidéo'), findsOneWidget);
    await tester.tap(find.text('Valider'));
    await tester.pumpAndSettle();
    expect(p.shots[vi].start, isNotNull);

    // annuler / rétablir
    final before = p.shots.length;
    await showTile(tester, p.shots[2]);
    await tester.tap(find.byKey(ObjectKey(p.shots[2])));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retirer'));
    await tester.pumpAndSettle();
    expect(p.shots.length, before - 1);
    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();
    expect(p.shots.length, before);
    await tester.tap(find.byIcon(Icons.redo));
    await tester.pumpAndSettle();
    expect(p.shots.length, before - 1);
    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();

    // fondu enchaîné et photo animée sur une photo
    final pi = p.shots.indexWhere((s) => !s.media.isVideo, 1);
    await showTile(tester, p.shots[pi]);
    await tester.tap(find.byKey(ObjectKey(p.shots[pi])));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Fondu enchaîné depuis le plan précédent'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fondu enchaîné depuis le plan précédent'));
    await tester.pumpAndSettle();
    expect(p.shots[pi].fadeIn, isTrue);
    expect(p.fadeFrames(pi), greaterThan(0));
    await tester.ensureVisible(find.text('Photo animée (Live Photo)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Photo animée (Live Photo)'));
    await tester.pumpAndSettle();
    expect(p.shots[pi].live, isTrue);
    expect(p.effective(p.shots[pi]).isVideo, isTrue);
    expect(p.videoCuts()[pi], isNotNull);

    // son d'origine sur la photo animée (lue à vitesse normale)
    await tester.scrollUntilVisible(find.text('Son d\'origine'), 50, scrollable: find.byType(Scrollable).last);
    await tester.tap(find.text('Son d\'origine'));
    await tester.pumpAndSettle();
    expect(p.shots[pi].sound, isTrue);

    // lecture en musique
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pump(const Duration(milliseconds: 300));
    expect(sv.played, isNotEmpty);
    expect(find.byIcon(Icons.pause), findsOneWidget);
    await tester.tap(find.byIcon(Icons.pause));
    await tester.pumpAndSettle();
    expect(sv.paused, greaterThan(0));

    // réglages : titre
    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Titre'), 'Île de Skye');
    await tester.pumpAndSettle();
    expect(p.title, 'Île de Skye');
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();

    // export (enregistré avant)
    await tester.tap(find.text('Exporter'));
    await tester.pumpAndSettle();
    expect(sv.exported, same(p));
    expect(sv.saves, greaterThan(0));
    expect(find.text('Montage enregistré'), findsOneWidget);
    await tester.tap(find.text('Fermer'));
    await tester.pumpAndSettle();
  });
}
