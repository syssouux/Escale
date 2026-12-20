/// Plage de mois du voyage, pour le carton titre (« Juin 2020 », « Juillet – Août 2020 »…).
library;

import 'stats.dart';

const List<String> kMois = [
  'Janvier', 'Février', 'Mars', 'Avril', 'Mai', 'Juin',
  'Juillet', 'Août', 'Septembre', 'Octobre', 'Novembre', 'Décembre'
];

/// Les dates à plus de 45 jours de la médiane (fichier égaré) sont ignorées.
/// [stamps] : secondes POSIX ; affichage en heure locale de l'appareil.
String monthRange(List<double> stamps, {List<String> months = kMois}) {
  final t = List<double>.of(stamps)..sort();
  final med = median(t);
  final kept = [for (final s in t) if ((s - med).abs() <= 45 * 86400) s];
  DateTime local(double s) => DateTime.fromMillisecondsSinceEpoch((s * 1000).round());
  final a = local(kept.first), b = local(kept.last);
  if (a.year == b.year && a.month == b.month) return '${months[a.month - 1]} ${a.year}';
  if (a.year == b.year) return '${months[a.month - 1]} – ${months[b.month - 1]} ${a.year}';
  return '${months[a.month - 1]} ${a.year} – ${months[b.month - 1]} ${b.year}';
}
