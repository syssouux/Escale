/// Interface en français ou en anglais selon la langue du téléphone.
///
/// Chaque texte est écrit dans les deux langues à l'endroit où il sert : `tr('Retirer', 'Remove')`.
library;

import 'dart:ui' show PlatformDispatcher;

/// Vrai si le téléphone n'est pas en français (l'anglais sert alors de langue par défaut).
bool isEnglish = PlatformDispatcher.instance.locale.languageCode != 'fr';

String tr(String fr, String en) => isEnglish ? en : fr;
