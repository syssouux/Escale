import 'package:material_ui/material_ui.dart';

import 'engine/collect.dart';
import 'engine/native.dart';
import 'engine/pipeline.dart';
import 'engine/tiles.dart';
import 'ui/services.dart';
import 'ui/timeline_page.dart';

void main() => runApp(const MontageApp());

class MontageApp extends StatelessWidget {
  const MontageApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Escale',
      theme: ThemeData(colorSchemeSeed: const Color(0xFF0073BE), useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: const Color(0xFF0073BE), brightness: Brightness.dark, useMaterial3: true),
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
  String _step = '';
  double? _progress;
  final _log = <String>[];
  Project? _project;
  final _services = NativeTimelineServices();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final mp = await MapPrefs.load();
    setState(() {
      _mapPrefs = mp;
      _key.text = mp.key;
    });
    if (!await requestAccess()) {
      setState(() => _error = 'Accès aux photos refusé. Autorise-le dans les réglages du téléphone.');
      return;
    }
    final albums = await listAlbums();
    setState(() => _albums = albums);
  }

  Future<void> _pickRange() async {
    final now = DateTime.now();
    final r = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2000),
      lastDate: now,
      initialDateRange: _range,
      helpText: 'Période du voyage',
    );
    if (r != null) setState(() => _range = r);
  }

  Future<void> _pickMusic() async {
    final m = await NativeEngine.pickMusic();
    if (m != null) setState(() => _music = m);
  }

  Future<void> _run() async {
    setState(() {
      _busy = true;
      _log.clear();
      _project = null;
      _step = 'Préparation…';
      _progress = null;
    });
    try {
      final p = await analyseTrip(
        source: _source!,
        selection: _selection,
        range: _range,
        musicUri: _music!.$1,
        title: _title.text.trim().isEmpty ? _source!.name : _title.text.trim(),
        s: MontageSettings(
          vertical: _vertical,
          hud: _hud,
          map: _map,
          cull: _cull,
          tileUrl: _mapPrefs!.effectiveUrl,
          attribution: _mapPrefs!.effective.attribution,
        ),
        onStep: (msg, p) {
          if (!mounted) return;
          setState(() {
            _step = msg;
            _progress = p;
            if (p == null && (_log.isEmpty || _log.last != msg)) _log.add(msg);
          });
        },
      );
      setState(() => _project = p);
      _openTimeline();
    } catch (e) {
      setState(() => _log.add('Erreur : $e'));
    } finally {
      setState(() => _busy = false);
    }
  }

  void _openTimeline() {
    final p = _project;
    if (p == null) return;
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => TimelinePage(project: p, services: _services)));
  }

  String _fmt(DateTime d) => '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  @override
  Widget build(BuildContext context) {
    final albums = _albums;
    return Scaffold(
      appBar: AppBar(title: const Text('Escale')),
      body: _error != null
          ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!)))
          : albums == null
              ? const Center(child: CircularProgressIndicator())
              : AbsorbPointer(
                  absorbing: _busy,
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      DropdownButtonFormField<Album>(
                        initialValue: _source,
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: 'Album du voyage'),
                        items: [
                          for (final a in albums) DropdownMenuItem(value: a, child: Text('${a.name} (${a.count})'))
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
                        decoration: const InputDecoration(
                            labelText: 'Album de pré-tri (optionnel)',
                            helperText: 'Le montage puise dedans ; la carte garde tout le voyage'),
                        items: [
                          const DropdownMenuItem<Album?>(value: null, child: Text('Aucun')),
                          for (final a in albums) DropdownMenuItem<Album?>(value: a, child: Text('${a.name} (${a.count})'))
                        ],
                        onChanged: (a) => setState(() => _selection = a),
                      ),
                      const SizedBox(height: 8),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.date_range),
                        title: Text(_range == null ? 'Toute la période' : '${_fmt(_range!.start)} → ${_fmt(_range!.end)}'),
                        subtitle: const Text('Restreindre l\'album aux dates du voyage'),
                        trailing: _range == null
                            ? null
                            : IconButton(icon: const Icon(Icons.clear), onPressed: () => setState(() => _range = null)),
                        onTap: _pickRange,
                      ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.music_note),
                        title: Text(_music?.$2 ?? 'Choisir la musique'),
                        onTap: _pickMusic,
                      ),
                      TextField(controller: _title, decoration: const InputDecoration(labelText: 'Titre')),
                      const SizedBox(height: 8),
                      SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Carte du voyage à la fin'),
                          value: _map,
                          onChanged: (v) => setState(() => _map = v)),
                      if (_map && _mapPrefs != null) ...[
                        DropdownButtonFormField<String>(
                          initialValue: _mapPrefs!.providerId,
                          isExpanded: true,
                          decoration: InputDecoration(
                              labelText: 'Fond de carte',
                              helperText: _mapPrefs!.provider.note.isEmpty ? null : _mapPrefs!.provider.note),
                          items: [for (final p in kTileProviders) DropdownMenuItem(value: p.id, child: Text(p.name))],
                          onChanged: (id) {
                            if (id == null) return;
                            setState(() {
                              _mapPrefs!.providerId = id;
                              _key.text = _mapPrefs!.key;
                            });
                            _mapPrefs!.save();
                          },
                        ),
                        if (_mapPrefs!.provider.needsKey)
                          TextField(
                            controller: _key,
                            decoration: const InputDecoration(
                                labelText: 'Clé d\'API du fournisseur', helperText: 'Sans clé : OpenStreetMap'),
                            onChanged: (v) {
                              _mapPrefs!.key = v.trim();
                              _mapPrefs!.save();
                            },
                          ),
                        const SizedBox(height: 8),
                      ],
                      SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Vitesse et altitude sur les vidéos GoPro'),
                          value: _hud,
                          onChanged: (v) => setState(() => _hud = v)),
                      SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Écarter les rafales et les photos floues'),
                          value: _cull,
                          onChanged: (v) => setState(() => _cull = v)),
                      SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Format vertical (9:16)'),
                          value: _vertical,
                          onChanged: (v) => setState(() => _vertical = v)),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        icon: const Icon(Icons.movie_creation_outlined),
                        label: const Text('Analyser et monter'),
                        onPressed: _busy || _source == null || _music == null ? null : _run,
                      ),
                      if (_busy) ...[
                        const SizedBox(height: 16),
                        Text(_step),
                        const SizedBox(height: 8),
                        LinearProgressIndicator(value: _progress),
                      ],
                      if (_log.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        for (final l in _log) Padding(padding: const EdgeInsets.only(bottom: 4), child: Text('• $l')),
                      ],
                      if (_project != null && !_busy) ...[
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.view_timeline_outlined),
                          label: const Text('Rouvrir la timeline'),
                          onPressed: _openTimeline,
                        ),
                      ],
                    ],
                  ),
                ),
    );
  }
}
