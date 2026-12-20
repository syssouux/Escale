/// Description d'un média (photo ou vidéo) telle que la plateforme la fournit.
library;

import 'gpmf.dart';

class LatLon {
  final double lat;
  final double lon;
  const LatLon(this.lat, this.lon);

  @override
  String toString() => '($lat, $lon)';
}

/// Égalité par identité (comme dataclass(eq=False) en Python) : sert de clé dans les plans.
class Media {
  /// Identifiant stable : id d'asset de la galerie ou chemin de fichier.
  final String id;

  /// Nom de fichier (pour les messages et le dédoublonnage des copies).
  final String name;

  final bool isVideo;

  /// Instant de prise de vue, secondes POSIX (UTC).
  double ts;

  /// Vrai si la date vient du fichier (EXIF, métadonnées), pas de sa date système.
  bool dated;

  /// Vidéo : durée (s) et cadence (images/s).
  double duration;
  double fps;

  LatLon? gps;
  Telemetry? tel;

  /// Photo : netteté et empreinte perceptuelle 64 bits (voir quality.dart).
  double sharp;
  int dhash;

  /// Vient du dossier / de l'album de pré-tri.
  bool selected;

  Media({
    required this.id,
    required this.name,
    required this.ts,
    this.isVideo = false,
    this.dated = false,
    this.duration = 0,
    this.fps = 30,
    this.gps,
    this.tel,
    this.sharp = 0,
    this.dhash = 0,
    this.selected = false,
  });

  bool get hasPosition => gps != null || (tel != null && tel!.gps.isNotEmpty);

  @override
  String toString() => 'Media($id)';
}
