/// Fournisseurs de fond de carte (tuiles raster 256 px) et réglages enregistrés dans l'appli.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

class TileProvider {
  final String id;
  final String name;

  /// Modèle d'adresse : {z} {x} {y} et {key}.
  final String url;
  final String attribution;
  final bool needsKey;
  final String note;

  const TileProvider(this.id, this.name, this.url, this.attribution, {this.needsKey = true, this.note = ''});

  String urlWithKey(String key) => url.replaceAll('{key}', Uri.encodeQueryComponent(key));
}

const kTileProviders = <TileProvider>[
  TileProvider(
    'osm',
    'OpenStreetMap (usage perso)',
    'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    '© OpenStreetMap contributors',
    needsKey: false,
    note: 'Interdit dans une appli publiée à fort usage',
  ),
  TileProvider(
    'stadia_outdoors',
    'Stadia Maps — Outdoors',
    'https://tiles.stadiamaps.com/tiles/outdoors/{z}/{x}/{y}.png?api_key={key}',
    '© Stadia Maps © OpenMapTiles © OpenStreetMap contributors',
  ),
  TileProvider(
    'stadia_smooth',
    'Stadia Maps — Alidade Smooth',
    'https://tiles.stadiamaps.com/tiles/alidade_smooth/{z}/{x}/{y}.png?api_key={key}',
    '© Stadia Maps © OpenMapTiles © OpenStreetMap contributors',
  ),
  TileProvider(
    'maptiler_outdoor',
    'MapTiler — Outdoor',
    'https://api.maptiler.com/maps/outdoor-v4/256/{z}/{x}/{y}.png?key={key}',
    '© MapTiler © OpenStreetMap contributors',
  ),
  TileProvider(
    'maptiler_streets',
    'MapTiler — Streets',
    'https://api.maptiler.com/maps/streets-v4/256/{z}/{x}/{y}.png?key={key}',
    '© MapTiler © OpenStreetMap contributors',
  ),
  TileProvider(
    'thunderforest_outdoors',
    'Thunderforest — Outdoors',
    'https://api.thunderforest.com/outdoors/{z}/{x}/{y}.png?apikey={key}',
    'Cartes © Thunderforest, données © OpenStreetMap contributors',
  ),
];

TileProvider tileProvider(String id) =>
    kTileProviders.firstWhere((p) => p.id == id, orElse: () => kTileProviders.first);

/// Choix du fournisseur et clés (une par fournisseur), dans un fichier JSON de l'appli.
/// Fond par défaut : Stadia Maps « Outdoors » (relief, sentiers). Sans clé : OpenStreetMap.
const kDefaultProvider = 'stadia_outdoors';

class MapPrefs {
  String providerId;
  final Map<String, String> keys;
  MapPrefs(this.providerId, this.keys);

  TileProvider get provider => tileProvider(providerId);
  String get key => keys[provider.id.split('_').first] ?? '';
  set key(String v) => keys[provider.id.split('_').first] = v;

  /// Fournisseur utilisable : sans clé requise, ou clé saisie ; sinon repli sur OSM.
  TileProvider get effective => !provider.needsKey || key.isNotEmpty ? provider : kTileProviders.first;
  String get effectiveUrl => effective.urlWithKey(key);

  static Future<File> _file() async => File('${(await getApplicationSupportDirectory()).path}/carte.json');

  static Future<MapPrefs> load() async {
    try {
      final j = jsonDecode(await (await _file()).readAsString()) as Map<String, dynamic>;
      return MapPrefs(j['provider'] as String? ?? kDefaultProvider, Map<String, String>.from(j['keys'] as Map? ?? {}));
    } catch (_) {
      return MapPrefs(kDefaultProvider, {});
    }
  }

  Future<void> save() async {
    final f = await _file();
    f.parent.createSync(recursive: true);
    await f.writeAsString(jsonEncode({'provider': providerId, 'keys': keys}));
  }
}
