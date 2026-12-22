/// Timeline : aperçu en musique, plans calés sur les temps, retouches, réglages, export.
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart' show Ticker;
import 'package:material_ui/material_ui.dart';
import 'package:montage_core/montage_core.dart';

import '../engine/project.dart';
import 'services.dart';
import 'timeline_sheets.dart';

class TimelinePage extends StatefulWidget {
  const TimelinePage({super.key, required this.project, required this.services});
  final Project project;
  final TimelineServices services;

  @override
  State<TimelinePage> createState() => _TimelinePageState();
}

/// Valeurs recalculées après chaque retouche (lues 60 fois par seconde par l'aperçu).
class _Derived {
  /// Images par plan, la carte en dernier.
  final List<int> frames;

  /// Début de chaque plan (s) ; un élément de plus : la fin du film.
  final List<double> starts;
  final Map<int, VideoCut> cuts;
  final List<double> loud;
  const _Derived(this.frames, this.starts, this.cuts, this.loud);
  double get duration => starts.last;
}

class _TimelinePageState extends State<TimelinePage> with SingleTickerProviderStateMixin {
  Project get p => widget.project;
  TimelineServices get sv => widget.services;

  late _Derived d;
  final time = ValueNotifier<double>(0);
  final scroll = ScrollController();
  late final Ticker _ticker;
  final _sw = Stopwatch();
  double _t0 = 0;
  int _lastSync = 0;
  bool playing = false;
  double pps = 28;                                        // pixels par seconde

  /// Plan sélectionné ; -1 = la carte.
  int? sel;
  final _clips = <String, List<String>>{};
  final _pending = <String>{};
  final _analysing = Set<Media>.identity();

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick);
    _derive();
  }

  @override
  void dispose() {
    _ticker.dispose();
    if (playing) sv.musicPause();
    time.dispose();
    scroll.dispose();
    super.dispose();
  }

  void _derive() {
    final fr = p.frames;
    final st = <double>[0];
    var acc = 0;
    for (final n in fr) {
      acc += n;
      st.add(acc / p.fps);
    }
    d = _Derived(fr, st, p.videoCuts(), p.shifted().loud);
    if (time.value > d.duration) time.value = d.duration;
    if (sel != null && sel! >= p.shots.length) sel = null;
    _ensureClips();
  }

  /// Applique une retouche ; si elle est refusée, dit pourquoi.
  void _edit(String? Function() f) {
    final err = f();
    if (err != null) {
      _toast(err);
      return;
    }
    setState(_derive);
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  String _clipKey(Media m, VideoCut c) => '${m.id}|${c.start.toStringAsFixed(2)}|${c.src.toStringAsFixed(2)}';

  /// Aperçus des extraits vidéo, préparés en arrière-plan dans l'ordre des plans.
  void _ensureClips() {
    for (final e in d.cuts.entries) {
      final m = p.shots[e.key].media;
      final k = _clipKey(m, e.value);
      if (_clips.containsKey(k) || !_pending.add(k)) continue;
      sv.clipFrames(p, m, e.value).then((f) {
        if (mounted) setState(() => _clips[k] = f);
      }, onError: (Object _) {
        _clips[k] = const [];
      }).whenComplete(() => _pending.remove(k));
    }
  }

  void _analyse(Media m) {
    if (!m.isVideo || p.cost.containsKey(m) || _analysing.contains(m)) return;
    setState(() => _analysing.add(m));
    sv.analyse(p, m).whenComplete(() {
      if (!mounted) return;
      setState(() {
        _analysing.remove(m);
        _derive();
      });
    });
  }

  int _shotAt(double t) {
    for (var i = 0; i < d.frames.length; i++) {
      if (t < d.starts[i + 1]) return i;
    }
    return d.frames.length - 1;
  }

  // ── lecture

  Future<void> _play() async {
    if (time.value >= d.duration - 0.05) time.value = 0;
    try {
      await sv.musicPlay(p.musicUri, p.musicStart + time.value);
    } catch (e) {
      _toast('Lecture de la musique impossible : $e');
      return;
    }
    _t0 = time.value;
    _sw
      ..reset()
      ..start();
    _lastSync = 0;
    if (!mounted) return;
    setState(() => playing = true);
    _ticker.start();
  }

  Future<void> _pause() async {
    _ticker.stop();
    _sw.stop();
    if (mounted) setState(() => playing = false);
    await sv.musicPause();
  }

  void _tick(Duration _) {
    final t = _t0 + _sw.elapsedMicroseconds / 1e6;
    if (t >= d.duration) {
      time.value = d.duration;
      _pause();
      return;
    }
    time.value = t;
    _follow(t);
    final ms = _sw.elapsedMilliseconds;
    if (ms - _lastSync > 1500) {                          // recalage sur la position de la musique
      _lastSync = ms;
      sv.musicPosition().then((pos) {
        if (!playing) return;
        final now = _t0 + _sw.elapsedMicroseconds / 1e6;
        final err = (pos - p.musicStart) - now;
        if (err.abs() > 0.06) _t0 += err;
      });
    }
  }

  Future<void> _seek(double t) async {
    t = t.clamp(0.0, d.duration);
    time.value = t;
    if (playing) {
      _t0 = t;
      _sw
        ..reset()
        ..start();
      await sv.musicPlay(p.musicUri, p.musicStart + t);
    }
  }

  void _follow(double t) {
    if (!scroll.hasClients) return;
    final x = t * pps, view = scroll.position.viewportDimension, off = scroll.offset;
    if (x < off || x > off + view - 40) {
      scroll.jumpTo((x - 60).clamp(0.0, scroll.position.maxScrollExtent));
    }
  }

  // ── écran

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Timeline'),
        actions: [
          IconButton(tooltip: 'Réglages', icon: const Icon(Icons.tune), onPressed: _settings),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton.icon(
              icon: const Icon(Icons.movie_creation_outlined),
              label: const Text('Exporter'),
              onPressed: _export,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.36),
            child: Center(
              child: AspectRatio(
                aspectRatio: p.w / p.h,
                child: ValueListenableBuilder<double>(
                  valueListenable: time,
                  builder: (context, t, child) => _preview(t),
                ),
              ),
            ),
          ),
          _transport(),
          _strip(),
          const Divider(height: 1),
          Expanded(
            child: Theme(
              data: Theme.of(context).copyWith(visualDensity: VisualDensity.compact),
              child: _panel(),
            ),
          ),
        ],
      ),
    );
  }

  /// Aperçu rapide : vignettes, extraits basse définition, textes ; pas de fond flou ni de
  /// carte animée (réservés à l'export).
  Widget _preview(double t) {
    final i = _shotAt(t);
    final isMap = i >= p.shots.length;
    final dt = t - d.starts[i];
    Widget base;
    if (isMap) {
      base = const ColoredBox(
        color: Color(0xFF16255E),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.map_outlined, color: Colors.white70, size: 48),
              Text('Carte du voyage', style: TextStyle(color: Colors.white70)),
            ],
          ),
        ),
      );
    } else {
      final s = p.shots[i];
      final c = d.cuts[i];
      final frames = c == null ? null : _clips[_clipKey(s.media, c)];
      if (c != null && frames != null && frames.isNotEmpty) {
        final k = (dt * c.speed * kPreviewFps).floor().clamp(0, frames.length - 1);
        base = Image.file(File(frames[k]), fit: BoxFit.contain, gaplessPlayback: true);
      } else {
        base = MediaThumb(media: s.media, services: sv, fit: BoxFit.contain);
      }
    }
    return ClipRect(
      child: ColoredBox(
        color: Colors.black,
        child: LayoutBuilder(builder: (context, box) {
          final hgt = box.maxHeight, wdt = box.maxWidth;
          final shadow = [Shadow(color: const Color(0xDD000000), blurRadius: hgt / 60)];
          final layers = <Widget>[Positioned.fill(child: base)];
          if (i == 0 && !isMap && t < math.min(d.starts[1], 4.5) && (p.title.isNotEmpty || p.dates.isNotEmpty)) {
            layers.add(Positioned.fill(
              child: ColoredBox(
                color: const Color(0x46000000),
                child: Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(p.title,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: hgt / 7, fontWeight: FontWeight.w700, shadows: shadow)),
                    Text(p.dates,
                        style: TextStyle(color: Colors.white, fontSize: hgt / 12, fontWeight: FontWeight.w600, shadows: shadow)),
                  ]),
                ),
              ),
            ));
          }
          if (!isMap) {
            final s = p.shots[i];
            final cap = s.caption;
            if (cap != null && cap.text.trim().isNotEmpty) {
              layers.add(Positioned.fill(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: hgt * 0.08, horizontal: wdt * 0.07),
                  child: Align(
                    alignment: switch (cap.pos) {
                      TextPos.top => Alignment.topCenter,
                      TextPos.center => Alignment.center,
                      TextPos.bottom => Alignment.bottomCenter,
                    },
                    child: Text(cap.text,
                        textAlign: TextAlign.center,
                        maxLines: 4,
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: math.min(hgt, wdt) / 14,
                            fontWeight: FontWeight.w700,
                            shadows: shadow)),
                  ),
                ),
              ));
            }
            final c = d.cuts[i];
            final tel = s.media.tel;
            if (s.hud && c != null && tel != null) {
              final v = tel.at(c.start + dt * c.speed);
              if (v != null) {
                layers.add(Positioned(
                  right: wdt * 0.04,
                  bottom: hgt * 0.06,
                  child: Text('${v.$1.round()} km/h   ${v.$2.round()} m',
                      style: TextStyle(color: Colors.white, fontSize: hgt / 18, fontWeight: FontWeight.w700, shadows: shadow)),
                ));
              }
            }
          }
          final fade = ((d.duration - t) / 1.5).clamp(0.0, 1.0);
          if (fade < 1) {
            layers.add(Positioned.fill(child: ColoredBox(color: Color.fromRGBO(0, 0, 0, 1 - fade))));
          }
          return Stack(children: layers);
        }),
      ),
    );
  }

  Widget _transport() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          IconButton.filledTonal(
            tooltip: playing ? 'Pause' : 'Lecture',
            icon: Icon(playing ? Icons.pause : Icons.play_arrow),
            onPressed: playing ? _pause : _play,
          ),
          const SizedBox(width: 8),
          ValueListenableBuilder<double>(
            valueListenable: time,
            builder: (context, t, child) => Text('${fmtTime(t)} / ${fmtTime(d.duration)}'),
          ),
          const Spacer(),
          Text('${p.music.bpm.round()} BPM', style: Theme.of(context).textTheme.bodySmall),
          IconButton(
            tooltip: 'Dézoomer',
            icon: const Icon(Icons.zoom_out),
            onPressed: () => setState(() => pps = math.max(6, pps / 1.5)),
          ),
          IconButton(
            tooltip: 'Zoomer',
            icon: const Icon(Icons.zoom_in),
            onPressed: () => setState(() => pps = math.min(160, pps * 1.5)),
          ),
        ],
      ),
    );
  }

  static const _tileH = 64.0;
  static const _rulerH = 26.0;

  Widget _strip() {
    final scheme = Theme.of(context).colorScheme;
    double timeAtX(double dx) => (dx + (scroll.hasClients ? scroll.offset : 0)) / pps;
    return SizedBox(
      height: _tileH + _rulerH + 8,
      child: Stack(
        children: [
          Positioned(
            left: 0,
            right: 0,
            top: 4,
            height: _tileH,
            child: ReorderableListView.builder(
              scrollController: scroll,
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.zero,
              itemCount: p.shots.length,
              onReorderItem: (a, b) => _edit(() {
                final moved = sel == a;
                p.move(a, b);
                sel = moved ? b : null;
                return null;
              }),
              footer: p.hasMap ? _mapTile() : null,
              itemBuilder: (context, i) => _tile(i),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            top: 4 + _tileH,
            height: _rulerH,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (e) => _seek(timeAtX(e.localPosition.dx)),
              onHorizontalDragUpdate: (e) => _seek(timeAtX(e.localPosition.dx)),
              child: CustomPaint(
                size: Size.infinite,
                painter: _RulerPainter(
                  project: p,
                  loud: d.loud,
                  duration: d.duration,
                  scroll: scroll,
                  pps: pps,
                  tick: scheme.onSurfaceVariant,
                  level: scheme.primary,
                ),
              ),
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(painter: _PlayheadPainter(time: time, scroll: scroll, pps: pps, color: scheme.error)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tile(int i) {
    final s = p.shots[i];
    final scheme = Theme.of(context).colorScheme;
    final width = math.max(10.0, d.frames[i] / p.fps * pps);
    final flags = <IconData>[
      if (i == 0 && p.title.isNotEmpty) Icons.title,
      if (s.media.isVideo) Icons.videocam,
      if (s.caption != null) Icons.notes,
      if (s.hud && Project.hasTelemetry(s.media)) Icons.speed,
      if (s.start != null) Icons.push_pin_outlined,
    ];
    return SizedBox(
      key: ObjectKey(s),
      width: width,
      height: _tileH,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1),
        child: GestureDetector(
          onTap: () {
            setState(() => sel = i);
            if (!playing) _seek(d.starts[i]);
          },
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              border: Border.all(color: sel == i ? scheme.primary : Colors.transparent, width: 3),
              borderRadius: BorderRadius.circular(4),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  MediaThumb(media: s.media, services: sv),
                  if (flags.isNotEmpty && width > 24)
                    Positioned(
                      left: 2,
                      top: 2,
                      child: Container(
                        padding: const EdgeInsets.all(1),
                        decoration: BoxDecoration(color: const Color(0x99000000), borderRadius: BorderRadius.circular(3)),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [for (final f in flags.take(math.max(1, (width - 8) ~/ 14))) Icon(f, size: 12, color: Colors.white)],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _mapTile() {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: () {
        setState(() => sel = -1);
        if (!playing) _seek(d.starts[p.shots.length]);
      },
      child: Container(
        width: math.max(10.0, d.frames.last / p.fps * pps),
        height: _tileH,
        margin: const EdgeInsets.symmetric(horizontal: 1),
        decoration: BoxDecoration(
          color: const Color(0xFF16255E),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: sel == -1 ? scheme.primary : Colors.transparent, width: 3),
        ),
        child: const Icon(Icons.map_outlined, color: Colors.white70),
      ),
    );
  }

  // ── panneau de retouche du plan sélectionné

  Widget _panel() {
    final i = sel;
    final small = Theme.of(context).textTheme.bodySmall;
    if (i == null) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('${p.shots.length} plans${p.hasMap ? ' + carte' : ''} · ${fmtTime(d.duration)}'
              '${p.musicStart > 0 ? ' · musique depuis ${fmtTime(p.musicStart)}' : ''}'),
          const SizedBox(height: 8),
          Text('Touche un plan pour le retoucher. Appui long puis glisser pour le déplacer. '
              'Touche la règle des temps pour te placer.', style: small),
        ],
      );
    }
    if (i < 0 || i >= p.shots.length) {
      final max = p.maxMapDur;
      final min = math.min(3.0, max);
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Carte du voyage · ${p.mapDur.toStringAsFixed(1)} s'),
          if (max > min + 0.1)
            Slider(
              min: min,
              max: max,
              value: p.mapDur.clamp(min, max),
              onChanged: (v) => setState(() {
                p.setMapDur(v);
                _derive();
              }),
            ),
          Text('La carte se dessine pendant 60 % de sa durée, puis reste affichée.', style: small),
        ],
      );
    }
    final s = p.shots[i];
    final m = s.media;
    final secs = d.frames[i] / p.fps;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Row(
          children: [
            Icon(m.isVideo ? Icons.videocam_outlined : Icons.photo_outlined, size: 18),
            const SizedBox(width: 6),
            Expanded(child: Text('${fmtDate(m.ts)} · ${m.name}', maxLines: 1, overflow: TextOverflow.ellipsis)),
            Text('${s.beats} temps · ${secs.toStringAsFixed(1)} s'),
          ],
        ),
        if (p.culled.contains(m)) Text('Photo écartée par le tri (rafale ou flou)', style: small),
        if (_analysing.contains(m)) const Padding(padding: EdgeInsets.only(top: 6), child: LinearProgressIndicator()),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            OutlinedButton(onPressed: () => _edit(() => p.resize(i, -p.barBeats)), child: const Text('−1 mesure')),
            OutlinedButton(onPressed: () => _edit(() => p.resize(i, -1)), child: const Text('−1 temps')),
            OutlinedButton(onPressed: () => _edit(() => p.resize(i, 1)), child: const Text('+1 temps')),
            OutlinedButton(onPressed: () => _edit(() => p.resize(i, p.barBeats)), child: const Text('+1 mesure')),
          ],
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            FilledButton.tonalIcon(
              icon: const Icon(Icons.swap_horiz),
              label: const Text('Remplacer'),
              onPressed: () => _pick(i, replace: true),
            ),
            FilledButton.tonalIcon(
              icon: const Icon(Icons.add),
              label: const Text('Insérer après'),
              onPressed: () => _pick(i, replace: false),
            ),
            if (m.isVideo)
              FilledButton.tonalIcon(
                icon: const Icon(Icons.content_cut),
                label: const Text('Passage'),
                onPressed: () => _passage(i),
              ),
            FilledButton.tonalIcon(
              icon: const Icon(Icons.title),
              label: Text(s.caption == null ? 'Texte' : 'Modifier le texte'),
              onPressed: () => _text(i),
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.delete_outline),
              label: const Text('Retirer'),
              onPressed: () => _edit(() {
                final e = p.remove(i);
                if (e == null) sel = null;
                return e;
              }),
            ),
          ],
        ),
        if (Project.hasTelemetry(m))
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Vitesse et altitude'),
            value: s.hud,
            onChanged: (v) => setState(() => s.hud = v),
          ),
        if (m.isVideo && s.start != null) Text('Passage choisi à la main', style: small),
      ],
    );
  }

  Future<void> _pick(int i, {required bool replace}) async {
    final m = await pickMedia(context, p, sv, around: p.shots[i].media);
    if (m == null || !mounted) return;
    if (replace) {
      _edit(() {
        p.replace(i, m);
        return null;
      });
    } else {
      _edit(() {
        final e = p.insert(i + 1, m);
        if (e == null) sel = i + 1;
        return e;
      });
    }
    _analyse(m);
  }

  Future<void> _passage(int i) async {
    final s = p.shots[i];
    _analyse(s.media);
    final r = await choosePassage(context, p, sv, i, d.frames[i]);
    if (r == null || !mounted) return;
    setState(() {
      s.start = r.auto ? null : r.start;
      _derive();
    });
  }

  Future<void> _text(int i) async {
    final c = await editCaption(context, p.shots[i].caption);
    if (c == null || !mounted) return;
    setState(() => p.shots[i].caption = c.text.trim().isEmpty ? null : c);
  }

  Future<bool> _confirm(String title, String body) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Annuler')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Continuer')),
        ],
      ),
    );
    return r ?? false;
  }

  // ── réglages : titre, dates, durée de la carte, départ dans la musique

  Future<void> _settings() async {
    if (playing) await _pause();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => _SettingsSheet(
        project: p,
        onChanged: () => setState(_derive),
        onMusicStart: (start) async {
          final ok = await _confirm('Changer le départ de la musique ?',
              'Le montage est recalculé depuis ce point : les retouches des plans seront perdues.');
          if (!ok || !mounted) return false;
          final err = p.setMusicStart(start);
          if (err != null) {
            _toast(err);
            return false;
          }
          setState(() {
            sel = null;
            time.value = 0;
            _derive();
          });
          return true;
        },
      ),
    );
    if (mounted) setState(_derive);
  }

  // ── export

  Future<void> _export() async {
    if (playing) await _pause();
    if (!mounted) return;
    final step = ValueNotifier<(String, double?)>(('Préparation…', null));
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('Export du montage'),
          content: ValueListenableBuilder<(String, double?)>(
            valueListenable: step,
            builder: (context, v, child) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [Text(v.$1), const SizedBox(height: 12), LinearProgressIndicator(value: v.$2)],
            ),
          ),
        ),
      ),
    );
    try {
      final r = await sv.export(p, (msg, v) => step.value = (msg, v));
      if (!mounted) return;
      Navigator.of(context).pop();
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Montage enregistré'),
          content: Text(r.log.join('\n')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Fermer')),
            FilledButton.icon(
              icon: const Icon(Icons.play_arrow),
              label: const Text('Voir'),
              onPressed: () => sv.openVideo(r.galleryUri),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context).pop();
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Échec de l\'export'),
          content: Text('$e'),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Fermer'))],
        ),
      );
    } finally {
      step.dispose();
    }
  }
}

/// Règle sous les plans : temps (traits), mesures (traits longs), sonie de la musique.
class _RulerPainter extends CustomPainter {
  _RulerPainter({
    required this.project,
    required this.loud,
    required this.duration,
    required this.scroll,
    required this.pps,
    required this.tick,
    required this.level,
  }) : super(repaint: scroll);

  final Project project;
  final List<double> loud;
  final double duration;
  final ScrollController scroll;
  final double pps;
  final Color tick;
  final Color level;

  @override
  void paint(Canvas canvas, Size size) {
    final off = scroll.hasClients ? scroll.offset : 0.0;
    final p = project;
    final n = p.lastBeat;
    if (loud.isNotEmpty) {
      final lo = loud.reduce(math.min), hi = loud.reduce(math.max);
      final fill = Paint()..color = level.withValues(alpha: 0.28);
      for (var k = 0; k < math.min(n, loud.length); k++) {
        final t0 = p.timeAt(k), t1 = p.timeAt(k + 1);
        if (t0 > duration) break;
        final x0 = t0 * pps - off, x1 = t1 * pps - off;
        if (x1 < 0 || x0 > size.width) continue;
        final v = (loud[k] - lo) / (hi - lo + 1e-9);
        canvas.drawRect(Rect.fromLTRB(x0, size.height * (1 - 0.7 * v), x1 - 1, size.height), fill);
      }
    }
    final thin = Paint()
      ..color = tick.withValues(alpha: 0.5)
      ..strokeWidth = 1;
    final bar = Paint()
      ..color = tick
      ..strokeWidth = 1.5;
    for (var k = 0; k <= n; k++) {
      final t = p.timeAt(k);
      if (t > duration) break;
      final x = t * pps - off;
      if (x < -2 || x > size.width + 2) continue;
      final isBar = k % p.barBeats == 0;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height * (isBar ? 0.55 : 0.3)), isBar ? bar : thin);
    }
  }

  @override
  bool shouldRepaint(_RulerPainter old) => true;
}

class _PlayheadPainter extends CustomPainter {
  _PlayheadPainter({required this.time, required this.scroll, required this.pps, required this.color})
      : super(repaint: Listenable.merge([time, scroll]));
  final ValueNotifier<double> time;
  final ScrollController scroll;
  final double pps;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final x = time.value * pps - (scroll.hasClients ? scroll.offset : 0.0);
    if (x < 0 || x > size.width) return;
    canvas.drawLine(
      Offset(x, 0),
      Offset(x, size.height),
      Paint()
        ..color = color
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_PlayheadPainter old) => old.pps != pps || old.color != color;
}

/// Réglages du montage : titre, dates, durée de la carte, départ dans la musique.
class _SettingsSheet extends StatefulWidget {
  const _SettingsSheet({required this.project, required this.onChanged, required this.onMusicStart});
  final Project project;
  final VoidCallback onChanged;
  final Future<bool> Function(double start) onMusicStart;

  @override
  State<_SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<_SettingsSheet> {
  Project get p => widget.project;
  late final _title = TextEditingController(text: p.title);
  late final _dates = TextEditingController(text: p.dates);
  late double _start = p.musicStart;

  @override
  void dispose() {
    _title.dispose();
    _dates.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final maxMap = p.maxMapDur;
    final minMap = math.min(3.0, maxMap);
    final maxStart = math.max(0.0, p.music.duration - 30);
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Réglages du montage', style: Theme.of(context).textTheme.titleMedium),
          TextField(
            controller: _title,
            decoration: const InputDecoration(labelText: 'Titre'),
            onChanged: (v) {
              p.title = v;
              widget.onChanged();
            },
          ),
          TextField(
            controller: _dates,
            decoration: const InputDecoration(labelText: 'Dates sous le titre'),
            onChanged: (v) {
              p.dates = v;
              widget.onChanged();
            },
          ),
          const SizedBox(height: 12),
          if (p.hasMap && maxMap > minMap + 0.1) ...[
            Text('Durée de la carte : ${p.mapDur.toStringAsFixed(1)} s'),
            Slider(
              min: minMap,
              max: maxMap,
              value: p.mapDur.clamp(minMap, maxMap),
              onChanged: (v) {
                setState(() => p.setMapDur(v));
                widget.onChanged();
              },
            ),
          ],
          Text('Départ dans la musique : ${fmtTime(_start)}'),
          if (maxStart > 0)
            Slider(
              min: 0,
              max: maxStart,
              value: _start.clamp(0.0, maxStart),
              onChanged: (v) => setState(() => _start = p.snapStart(v)),
            ),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.tonal(
              onPressed: (_start - p.musicStart).abs() < 1e-6
                  ? null
                  : () async {
                      await widget.onMusicStart(_start);
                      if (mounted) setState(() => _start = p.musicStart);
                    },
              child: const Text('Appliquer le départ'),
            ),
          ),
        ],
      ),
    );
  }
}
