/// Fournisseurs de fond de carte (tuiles raster 256 px) et réglages enregistrés dans l'appli.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../l10n.dart';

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
    'OpenStreetMap',
    'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    '© OpenStreetMap contributors',
    needsKey: false,
    note: 'personal',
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

/// Clé Stadia Maps intégrée à la compilation (--dart-define=STADIA_API_KEY=…), pour une appli
/// publiée : les utilisateurs n'ont rien à saisir. Absente du dépôt.
const kBuiltInStadiaKey = String.fromEnvironment('STADIA_API_KEY');

/// Note affichée sous le choix du fournisseur.
String providerNote(TileProvider p) => p.note == 'personal'
    ? tr('Serveurs publics : usage personnel occasionnel seulement', 'Public servers: occasional personal use only')
    : p.note;

class MapPrefs {
  String providerId;
  final Map<String, String> keys;
  MapPrefs(this.providerId, this.keys);

  TileProvider get provider => tileProvider(providerId);
  String get _family => provider.id.split('_').first;

  /// Clé saisie par l'utilisateur pour ce fournisseur.
  String get key => keys[_family] ?? '';
  set key(String v) => keys[_family] = v;

  /// Clé intégrée à l'appli pour ce fournisseur (Stadia), ou vide.
  String get builtInKey => _family == 'stadia' ? kBuiltInStadiaKey : '';

  /// Clé utilisée : celle de l'utilisateur, sinon celle de l'appli.
  String get usedKey => key.isNotEmpty ? key : builtInKey;

  /// Fournisseur utilisable : sans clé requise, ou clé disponible ; sinon repli sur OSM.
  TileProvider get effective => !provider.needsKey || usedKey.isNotEmpty ? provider : kTileProviders.first;
  String get effectiveUrl => effective.urlWithKey(usedKey);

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
