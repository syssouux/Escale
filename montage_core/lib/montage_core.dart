/// Cœur de calcul du montage calé sur le tempo (portage Dart du script Python).
///
/// Aucun accès aux médias ici : la plateforme fournit le PCM de la musique, les vignettes
/// en niveaux de gris, les métadonnées de la galerie ; ce package calcule tout le reste.
library montage_core;

export 'src/audio.dart';
export 'src/dates.dart';
export 'src/fft.dart';
export 'src/geo.dart';
export 'src/gpmf.dart';
export 'src/media.dart';
export 'src/mp4.dart';
export 'src/plan.dart';
export 'src/quality.dart';
export 'src/stats.dart';
export 'src/windows.dart';
