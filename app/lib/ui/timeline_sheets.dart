/// Fenêtres de la timeline : choix d'un média, passage d'une vidéo, texte d'un plan.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:montage_core/montage_core.dart';

import '../engine/project.dart';
import 'services.dart';
import '../l10n.dart';

String fmtTime(double s) {
  final t = s.isFinite ? s.round().clamp(0, 359999) : 0;
  return '${t ~/ 60}:${(t % 60).toString().padLeft(2, '0')}';
}

String fmtDate(double ts) {
  final d = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}/${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
}

/// Vignette d'un média, chargée une fois.
class MediaThumb extends StatelessWidget {
  const MediaThumb({super.key, required this.media, required this.services, this.fit = BoxFit.cover});
  final Media media;
  final TimelineServices services;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: services.thumb(media),
      builder: (context, snap) {
        final b = snap.data;
        if (b == null) {
          return ColoredBox(
            color: const Color(0xFF2A2F3A),
            child: Icon(media.isVideo ? Icons.videocam_outlined : Icons.photo_outlined, color: Colors.white54),
          );
        }
        return Image.memory(b, fit: fit, gaplessPlayback: true);
      },
    );
  }
}

// ───────────────────────── choix d'un média

/// Tous les médias du voyage, en commençant près de [around]. Signale ceux déjà utilisés et
/// les photos écartées par le tri.
Future<Media?> pickMedia(BuildContext context, Project p, TimelineServices sv, {Media? around}) {
  final list = p.candidates;
  final start = around == null ? 0 : math.max(0, list.indexWhere((m) => identical(m, around)));
  return showModalBottomSheet<Media>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.75,
      child: _MediaGrid(project: p, services: sv, start: start),
    ),
  );
}

class _MediaGrid extends StatefulWidget {
  const _MediaGrid({required this.project, required this.services, required this.start});
  final Project project;
  final TimelineServices services;
  final int start;

  @override
  State<_MediaGrid> createState() => _MediaGridState();
}

class _MediaGridState extends State<_MediaGrid> {
  static const _cols = 4;
  static const _label = 18.0;
  ScrollController? _ctrl;

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.project;
    final list = p.candidates;
    final small = Theme.of(context).textTheme.labelSmall;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(tr('Choisir un média (${list.length})', 'Choose a photo or video (${list.length})'), style: Theme.of(context).textTheme.titleMedium),
        ),
        Expanded(
          child: LayoutBuilder(builder: (context, box) {
            final cell = (box.maxWidth - 8) / _cols;
            _ctrl ??= ScrollController(
                initialScrollOffset: math.max(0.0, (widget.start ~/ _cols) * (cell + _label) - cell));
            return GridView.builder(
              controller: _ctrl,
              padding: const EdgeInsets.all(4),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: _cols,
                childAspectRatio: cell / (cell + _label),
              ),
              itemCount: list.length,
              itemBuilder: (context, k) {
                final m = list[k];
                final used = p.usage(m);
                return InkWell(
                  onTap: () => Navigator.pop(context, m),
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Column(
                      children: [
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: Opacity(
                                  opacity: p.culled.contains(m) ? 0.55 : 1,
                                  child: MediaThumb(media: m, services: widget.services),
                                ),
                              ),
                              if (m.isVideo) _badge(Alignment.bottomRight, '▶ ${fmtTime(m.duration)}'),
                              if (used > 0) _badge(Alignment.topRight, used > 1 ? '×$used' : '✓'),
                              if (p.culled.contains(m)) _badge(Alignment.topLeft, tr('écartée', 'culled')),
                            ],
                          ),
                        ),
                        SizedBox(height: _label - 2, child: Text(fmtDate(m.ts), style: small, maxLines: 1)),
                      ],
                    ),
                  ),
                );
              },
            );
          }),
        ),
      ],
    );
  }

  Widget _badge(Alignment a, String text) => Align(
        alignment: a,
        child: Container(
          margin: const EdgeInsets.all(3),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
          decoration: BoxDecoration(color: const Color(0xB0000000), borderRadius: BorderRadius.circular(4)),
          child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 10)),
        ),
      );
}

// ───────────────────────── passage d'une vidéo

class PassageChoice {
  /// Vrai : passage automatique (le plus stable).
  final bool auto;
  final double start;
  const PassageChoice(this.auto, this.start);
}

Future<PassageChoice?> choosePassage(BuildContext context, Project p, TimelineServices sv, int shot, int frames) {
  return showModalBottomSheet<PassageChoice>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => _PassageSheet(project: p, services: sv, shot: shot, frames: frames),
  );
}

class _PassageSheet extends StatefulWidget {
  const _PassageSheet({required this.project, required this.services, required this.shot, required this.frames});
  final Project project;
  final TimelineServices services;
  final int shot;
  final int frames;

  @override
  State<_PassageSheet> createState() => _PassageSheetState();
}

class _PassageSheetState extends State<_PassageSheet> {
  late double _start;
  late double _len;
  List<String>? _frames;
  int _k = 0;
  int _req = 0;
  Timer? _anim;

  Project get p => widget.project;
  Media get m => p.shots[widget.shot].media;

  @override
  void initState() {
    super.initState();
    final c = p.videoCuts()[widget.shot]!;
    _start = c.start;
    _len = c.src;
    _load();
    _anim = Timer.periodic(const Duration(milliseconds: 1000 ~/ kPreviewFps), (_) {
      final f = _frames;
      if (f != null && f.length > 1 && mounted) setState(() => _k = (_k + 1) % f.length);
    });
  }

  @override
  void dispose() {
    _anim?.cancel();
    super.dispose();
  }

  double get _maxStart => math.max(0.0, m.duration - _len - 0.05);

  void _load() {
    final req = ++_req;
    final c = p.cutFor(m, widget.frames, _start);
    setState(() => _frames = null);
    widget.services.clipFrames(p, m, c).then((f) {
      if (mounted && req == _req) {
        setState(() {
          _frames = f;
          _k = 0;
        });
      }
    }, onError: (Object _) {
      if (mounted && req == _req) setState(() => _frames = const []);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final f = _frames;
    final cost = p.cost[m];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(tr('Passage de la vidéo', 'Video passage'), style: Theme.of(context).textTheme.titleMedium),
          Text(tr('${_start.toStringAsFixed(1)} s → ${(_start + _len).toStringAsFixed(1)} s, sur ${fmtTime(m.duration)}',
              '${_start.toStringAsFixed(1)} s → ${(_start + _len).toStringAsFixed(1)} s, of ${fmtTime(m.duration)}')),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.3),
            child: AspectRatio(
              aspectRatio: p.w / p.h,
              child: ColoredBox(
                color: Colors.black,
                child: f == null
                    ? const Center(child: CircularProgressIndicator())
                    : f.isEmpty
                        ? MediaThumb(media: m, services: widget.services, fit: BoxFit.contain)
                        : Image.file(File(f[math.min(_k, f.length - 1)]), fit: BoxFit.contain, gaplessPlayback: true),
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 64,
            child: LayoutBuilder(builder: (context, box) {
              final w = box.maxWidth;
              double at(double x) => (x / w * m.duration - _len / 2).clamp(0.0, _maxStart);
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (e) {
                  setState(() => _start = at(e.localPosition.dx));
                  _load();
                },
                onHorizontalDragUpdate: (e) =>
                    setState(() => _start = (_start + e.delta.dx / w * m.duration).clamp(0.0, _maxStart)),
                onHorizontalDragEnd: (_) => _load(),
                child: CustomPaint(
                  size: Size(w, 64),
                  painter: _CostPainter(
                    cost: cost ?? centerCost(m.duration),
                    duration: m.duration,
                    start: _start,
                    len: _len,
                    line: scheme.onSurfaceVariant,
                    accent: scheme.primary,
                  ),
                ),
              );
            }),
          ),
          Text(
            cost == null
                ? tr('Analyse du tremblement en cours…', 'Measuring camera shake…')
                : tr('Plus la courbe est basse, plus l\'image est stable.', 'The lower the curve, the steadier the image.'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              TextButton(
                onPressed: () => Navigator.pop(context, const PassageChoice(true, 0)),
                child: Text(tr('Automatique', 'Automatic')),
              ),
              const Spacer(),
              FilledButton(
                onPressed: () => Navigator.pop(context, PassageChoice(false, _start)),
                child: Text(tr('Valider', 'Done')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CostPainter extends CustomPainter {
  _CostPainter({
    required this.cost,
    required this.duration,
    required this.start,
    required this.len,
    required this.line,
    required this.accent,
  });
  final List<double> cost;
  final double duration;
  final double start;
  final double len;
  final Color line;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final x0 = start / duration * size.width;
    final x1 = math.min(size.width, (start + len) / duration * size.width);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTRB(x0, 0, x1, size.height), const Radius.circular(4)),
      Paint()..color = accent.withValues(alpha: 0.22),
    );
    if (cost.length > 1) {
      final lo = cost.reduce(math.min), hi = cost.reduce(math.max);
      final path = Path();
      for (var i = 0; i < cost.length; i++) {
        final x = i / (cost.length - 1) * size.width;
        final y = 6 + (1 - (cost[i] - lo) / (hi - lo + 1e-9)) * (size.height - 12);   // stable = en bas
        i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = line
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTRB(x0, 0, x1, size.height), const Radius.circular(4)),
      Paint()
        ..color = accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_CostPainter old) => old.start != start || old.cost != cost || old.len != len;
}

// ───────────────────────── texte d'un plan

/// null : annulé ; texte vide : supprimer.
Future<Caption?> editCaption(BuildContext context, Caption? current) {
  final ctrl = TextEditingController(text: current?.text ?? '');
  var pos = current?.pos ?? TextPos.bottom;
  return showDialog<Caption>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setLocal) => AlertDialog(
        title: Text(tr('Texte sur le plan', 'Text on the shot')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              minLines: 1,
              maxLines: 3,
              decoration: InputDecoration(hintText: tr('Ex. : Sommet du Quiraing', 'E.g. Top of the Quiraing')),
            ),
            const SizedBox(height: 12),
            SegmentedButton<TextPos>(
              segments: [
                ButtonSegment(value: TextPos.top, label: Text(tr('Haut', 'Top'))),
                ButtonSegment(value: TextPos.center, label: Text(tr('Centre', 'Middle'))),
                ButtonSegment(value: TextPos.bottom, label: Text(tr('Bas', 'Bottom'))),
              ],
              selected: {pos},
              onSelectionChanged: (v) => setLocal(() => pos = v.first),
            ),
          ],
        ),
        actions: [
          if (current != null)
            TextButton(onPressed: () => Navigator.pop(context, Caption('')), child: Text(tr('Supprimer', 'Delete'))),
          TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Annuler', 'Cancel'))),
          FilledButton(onPressed: () => Navigator.pop(context, Caption(ctrl.text, pos)), child: const Text('OK')),
        ],
      ),
    ),
  );
}
