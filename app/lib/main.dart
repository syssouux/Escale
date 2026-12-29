import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/services.dart' show Clipboard, ClipboardData, PlatformException;
import 'package:material_ui/material_ui.dart';

import 'engine/collect.dart';
import 'engine/native.dart';
import 'engine/pipeline.dart';
import 'engine/store.dart';
import 'engine/tiles.dart';
import 'l10n.dart';
import 'ui/services.dart';
import 'ui/timeline_page.dart';
import 'ui/timeline_sheets.dart' show fmtTime;

const kVersion = '0.5.2';

void main() {
  // crédits affichés dans l'écran des licences, avec ceux des bibliothèques
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      ['OpenStreetMap'],
      '''
Map data © OpenStreetMap contributors, available under the Open Database License (ODbL).
https://www.openstreetmap.org/copyright

Map tiles: Stadia Maps, MapTiler or Thunderforest (as selected), under their own terms.''',
    );
    yield const LicenseEntryWithLineBreaks(
      ['Escale Tempo'],
      '''
MIT License — Copyright (c) 2026 syssouux
https://github.com/syssouux/Escale''',
    );
  });
  runApp(const EscaleApp());
}

class EscaleApp extends StatelessWidget {
  const EscaleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Escale Tempo',
      theme: ThemeData(colorSchemeSeed: const Color(0xFF0073BE), useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: const Color(0xFF0073BE), brightness: Brightness.dark, useMaterial3: true),
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('fr'), Locale('en')],
      locale: Locale(isEnglish ? 'en' : 'fr'),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<Album>? _albums;
  String? _error;
  Album? _source;
  Album? _selection;
  DateTimeRange? _range;
  (String, String)? _music;
  final _title = TextEditingController();
  final _key = TextEditingController();
  MapPrefs? _mapPrefs;
  var _vertical = false, _hud = true, _map = true, _cull = true;

  bool _busy = false;
  bool _analysing = false; // écran de progression à la place du formulaire
  String _step = '';
  double? _progress;
  final _log = <String>[];
  DateTime? _started;
  Timer? _ticker; // rafraîchit le temps écoulé
  final _services = NativeTimelineServices();
  List<ProjectSummary> _projects = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _title.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final mp = await MapPrefs.load();
    setState(() {
      _mapPrefs = mp;
      _key.text = mp.key;
    });
    await _refreshProjects();
    final crash = await NativeEngine.lastCrash();
    if (crash != null && mounted) {
      await _report(
        tr("L'appli s'est fermée la dernière fois", 'The app closed unexpectedly last time'),
        tr(
          'Copie ce rapport et envoie-le pour aider à corriger le problème.',
          'Copy this report and send it to help fix the problem.',
        ),
        crash,
      );
    }
    if (!await requestAccess()) {
      setState(
        () => _error = tr(
          'Accès aux photos refusé. Autorise-le dans les réglages du téléphone.',
          'Photo access denied. Allow it in the phone settings.',
        ),
      );
      return;
    }
    final albums = await listAlbums();
    setState(() => _albums = albums);
  }

  Future<void> _refreshProjects() async {
    final list = await (await ProjectStore.open()).list();
    if (mounted) setState(() => _projects = list);
  }

  MontageSettings get _settings => MontageSettings(
    vertical: _vertical,
    hud: _hud,
    map: _map,
    cull: _cull,
    tileUrl: _mapPrefs!.effectiveUrl,
    attribution: _mapPrefs!.effective.attribution,
  );

  Future<void> _pickRange() async {
    final now = DateTime.now();
    final r = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2000),
      lastDate: now,
      initialDateRange: _range,
      helpText: tr('Période du voyage', 'Trip dates'),
    );
    if (r != null) setState(() => _range = r);
  }

  Future<void> _pickMusic() async {
    final m = await NativeEngine.pickMusic();
    if (m != null) setState(() => _music = m);
  }

  /// Étape en cours avec la progression d'ensemble (jamais en arrière), ou note pour le journal.
  void _onStep(String msg, double? p) {
    if (!mounted) return;
    setState(() {
      if (p != null) {
        _step = msg;
        _progress = math.max(_progress ?? 0, p);
      } else if (_log.isEmpty || _log.last != msg) {
        _log.add(msg);
      }
    });
  }

  static String _describe(Object e) => switch (e) {
    PlatformException(:final message, :final code) => message ?? code,
    StateError(:final message) => message,
    _ => '$e',
  };

  Future<void> _report(String title, String intro, String text) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (intro.isNotEmpty) ...[Text(intro), const SizedBox(height: 12)],
            SelectableText(text, style: const TextStyle(fontSize: 12)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Clipboard.setData(ClipboardData(text: text)),
          child: Text(tr('Copier', 'Copy')),
        ),
        FilledButton(onPressed: () => Navigator.pop(context), child: const Text('OK')),
      ],
    ),
  );

  Future<void> _run() async {
    setState(() {
      _busy = true;
      _analysing = true;
      _log.clear();
      _step = tr('Préparation…', 'Preparing…');
      _progress = 0;
      _started = DateTime.now();
    });
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    try {
      final p = await analyseTrip(
        source: _source!,
        selection: _selection,
        range: _range,
        musicUri: _music!.$1,
        musicName: _music!.$2,
        title: _title.text.trim().isEmpty ? _source!.name : _title.text.trim(),
        s: _settings,
        onStep: _onStep,
      );
      await _services.save(p);
      await _refreshProjects();
      if (!mounted) return;
      _ticker?.cancel();
      setState(() {                        // retour de la timeline : le formulaire, pas la barre à 100 %
        _busy = false;
        _analysing = false;
      });
      await _open(p);
    } catch (e) {
      final text = _describe(e);
      if (mounted) {
        setState(() {
          _log.add(tr('Erreur : $text', 'Error: $text'));
          _analysing = false;
        });
        await _report(tr("L'analyse a échoué", 'The analysis failed'), '', '$_step\n\n$text');
      }
    } finally {
      _ticker?.cancel();
      _ticker = null;
      if (mounted) {
        setState(() {
          _busy = false;
          _analysing = false;
        });
      }
    }
  }

  String _elapsed() {
    final s = _started == null ? 0 : DateTime.now().difference(_started!).inSeconds;
    return s < 60 ? '$s s' : '${s ~/ 60} min ${(s % 60).toString().padLeft(2, '0')} s';
  }

  /// Écran affiché pendant l'analyse : barre d'ensemble, étape en cours et journal.
  Widget _progressView(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final p = _progress ?? 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 32, 24, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(tr('Préparation du montage', 'Preparing the film'), style: t.titleLarge),
          const SizedBox(height: 4),
          Text(tr('Temps écoulé : ${_elapsed()}', 'Elapsed: ${_elapsed()}'), style: t.bodySmall),
          const SizedBox(height: 24),
          Row(
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(value: p, minHeight: 10),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 52,
                child: Text('${(p * 100).floor()} %', textAlign: TextAlign.right, style: t.titleMedium),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(_step, style: t.bodyLarge),
          const SizedBox(height: 24),
          Expanded(
            child: ListView(
              children: [
                for (final l in _log)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text('• $l', style: t.bodyMedium),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _open(Project p) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TimelinePage(project: p, services: _services),
      ),
    );
    await _refreshProjects();
  }

  Future<void> _openSaved(ProjectSummary s) async {
    if (_mapPrefs == null) return;
    setState(() => _busy = true);
    try {
      final p = await (await ProjectStore.open()).load(s.id, _settings);
      if (mounted) await _open(p);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(tr('Projet illisible : $e', 'Cannot open the project: $e'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(ProjectSummary s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('Supprimer « ${s.title} » ?', 'Delete “${s.title}”?')),
        content: Text(tr('Le film déjà exporté reste dans la galerie.', 'Films already exported stay in the gallery.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('Annuler', 'Cancel'))),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr('Supprimer', 'Delete'))),
        ],
      ),
    );
    if (ok != true) return;
    await (await ProjectStore.open()).delete(s.id);
    await _refreshProjects();
  }

  void _about() {
    showAboutDialog(
      context: context,
      applicationName: 'Escale Tempo',
      applicationVersion: kVersion,
      applicationIcon: Image.asset('assets/icon.png', width: 48, height: 48),
      applicationLegalese: '© 2026 syssouux — MIT',
      children: [
        const SizedBox(height: 12),
        Text(
          tr(
            'Montage de vacances calé sur la musique, avec la carte du voyage. Tout est calculé sur le '
                'téléphone : photos, vidéos et musique ne sont envoyées nulle part.',
            'Holiday montage cut to the beat of a song, with a map of the trip. Everything runs on the '
                'phone: photos, videos and music are never uploaded.',
          ),
        ),
        const SizedBox(height: 8),
        Text(
          tr(
            'Carte : données © contributeurs OpenStreetMap (ODbL), tuiles ${_mapPrefs?.effective.name ?? ''}. '
                'Seules les tuiles de la zone du voyage sont téléchargées.',
            'Map: data © OpenStreetMap contributors (ODbL), tiles ${_mapPrefs?.effective.name ?? ''}. '
                'Only the tiles around the trip are downloaded.',
          ),
        ),
      ],
    );
  }

  String _fmt(DateTime d) => '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  @override
  Widget build(BuildContext context) {
    final albums = _albums;
    final mp = _mapPrefs;
    return PopScope(
      canPop: !_analysing,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Escale Tempo'),
          actions: [
            IconButton(tooltip: tr('À propos', 'About'), icon: const Icon(Icons.info_outline), onPressed: _about),
          ],
          bottom: _busy && !_analysing
              ? const PreferredSize(preferredSize: Size.fromHeight(4), child: LinearProgressIndicator())
              : null,
        ),
        body: _error != null
            ? Center(
                child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!)),
              )
            : albums == null
            ? const Center(child: CircularProgressIndicator())
            : _analysing
            ? _progressView(context)
            : AbsorbPointer(
                absorbing: _busy,
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    if (_projects.isNotEmpty) ...[
                      Text(tr('Projets', 'Projects'), style: Theme.of(context).textTheme.titleMedium),
                      for (final s in _projects)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.view_timeline_outlined),
                          title: Text(s.title.isEmpty ? 'Escale Tempo' : s.title),
                          subtitle: Text(
                            tr(
                              '${s.dates} · ${s.shots} plans · ${fmtTime(s.duration)}',
                              '${s.dates} · ${s.shots} shots · ${fmtTime(s.duration)}',
                            ),
                          ),
                          trailing: IconButton(
                            tooltip: tr('Supprimer', 'Delete'),
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => _delete(s),
                          ),
                          onTap: () => _openSaved(s),
                        ),
                      const Divider(),
                      Text(tr('Nouveau montage', 'New film'), style: Theme.of(context).textTheme.titleMedium),
                    ],
                    DropdownButtonFormField<Album>(
                      initialValue: _source,
                      isExpanded: true,
                      decoration: InputDecoration(labelText: tr('Album du voyage', 'Trip album')),
                      items: [
                        for (final a in albums) DropdownMenuItem(value: a, child: Text('${a.name} (${a.count})')),
                      ],
                      onChanged: (a) => setState(() {
                        _source = a;
                        if (_title.text.isEmpty && a != null && !a.path.isAll) _title.text = a.name;
                      }),
                    ),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<Album?>(
                      initialValue: _selection,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: tr('Album de pré-tri (optionnel)', 'Hand-picked album (optional)'),
                        helperText: tr(
                          'Le montage puise dedans ; la carte garde tout le voyage',
                          'The film draws from it; the map keeps the whole trip',
                        ),
                      ),
                      items: [
                        DropdownMenuItem<Album?>(value: null, child: Text(tr('Aucun', 'None'))),
                        for (final a in albums)
                          DropdownMenuItem<Album?>(value: a, child: Text('${a.name} (${a.count})')),
                      ],
                      onChanged: (a) => setState(() => _selection = a),
                    ),
                    const SizedBox(height: 8),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.date_range),
                      title: Text(
                        _range == null
                            ? tr('Toute la période', 'Any date')
                            : '${_fmt(_range!.start)} → ${_fmt(_range!.end)}',
                      ),
                      subtitle: Text(
                        tr('Restreindre l\'album aux dates du voyage', 'Limit the album to the trip dates'),
                      ),
                      trailing: _range == null
                          ? null
                          : IconButton(icon: const Icon(Icons.clear), onPressed: () => setState(() => _range = null)),
                      onTap: _pickRange,
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.music_note),
                      title: Text(_music?.$2 ?? tr('Choisir la musique', 'Choose the song')),
                      onTap: _pickMusic,
                    ),
                    TextField(
                      controller: _title,
                      decoration: InputDecoration(labelText: tr('Titre', 'Title')),
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(tr('Carte du voyage à la fin', 'Trip map at the end')),
                      value: _map,
                      onChanged: (v) => setState(() => _map = v),
                    ),
                    if (_map && mp != null) ...[
                      DropdownButtonFormField<String>(
                        initialValue: mp.providerId,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: tr('Fond de carte', 'Map style'),
                          helperText: providerNote(mp.provider).isEmpty ? null : providerNote(mp.provider),
                        ),
                        items: [for (final p in kTileProviders) DropdownMenuItem(value: p.id, child: Text(p.name))],
                        onChanged: (id) {
                          if (id == null) return;
                          setState(() {
                            mp.providerId = id;
                            _key.text = mp.key;
                          });
                          mp.save();
                        },
                      ),
                      if (mp.provider.needsKey)
                        TextField(
                          controller: _key,
                          decoration: InputDecoration(
                            labelText: tr('Clé d\'API du fournisseur', 'Provider API key'),
                            helperText: mp.builtInKey.isNotEmpty
                                ? tr('Facultatif : l\'appli a sa propre clé', 'Optional: the app has its own key')
                                : tr('Sans clé : OpenStreetMap', 'Without a key: OpenStreetMap'),
                          ),
                          onChanged: (v) {
                            mp.key = v.trim();
                            mp.save();
                          },
                        ),
                      const SizedBox(height: 8),
                    ],
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(tr('Vitesse et altitude sur les vidéos GoPro', 'Speed and altitude on GoPro videos')),
                      value: _hud,
                      onChanged: (v) => setState(() => _hud = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(tr('Écarter les rafales et les photos floues', 'Skip bursts and blurry photos')),
                      value: _cull,
                      onChanged: (v) => setState(() => _cull = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(tr('Format vertical (9:16)', 'Vertical format (9:16)')),
                      value: _vertical,
                      onChanged: (v) => setState(() => _vertical = v),
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      icon: const Icon(Icons.movie_creation_outlined),
                      label: Text(tr('Analyser et monter', 'Analyse and edit')),
                      onPressed: _busy || _source == null || _music == null ? null : _run,
                    ),
                    if (_log.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      for (final l in _log) Padding(padding: const EdgeInsets.only(bottom: 4), child: Text('• $l')),
                    ],
                  ],
                ),
              ),
      ),
    );
  }
}
