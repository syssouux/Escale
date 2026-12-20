# Escale — montage de vacances calé sur la musique (Flutter, iOS + Android)

Portage du script Python (montage calé sur le tempo, carte GPS, télémétrie GoPro), prévu pour
être **distribué sur l'App Store et le Play Store**.

## Choix d'architecture : aucun composant GPL, pas de ffmpeg

Le script Python repose sur ffmpeg (x264, vidstab = GPL). C'est incompatible avec l'App Store,
et FFmpegKit, le paquet Flutter habituel, n'est plus maintenu. Même en version LGPL, ffmpeg
reste délicat sur iOS (liaison dynamique, droit de remplacer la bibliothèque) et pose la
question des brevets H.264 / AAC pour ses propres encodeurs.

**Décision : l'appli n'embarque pas ffmpeg.** Tout le calcul est en Dart, et le traitement
vidéo passe par les frameworks du système. Les encodeurs matériels d'Apple et de Google
couvrent les licences H.264 / AAC.

| Besoin | iOS | Android |
|---|---|---|
| Décoder la musique en PCM 22 050 Hz | AVAssetReader (rééchantillonne lui-même) | MediaExtractor + MediaCodec + rééchantillonneur maison |
| Vignette d'une photo (netteté, doublons) | photo_manager (commun) | photo_manager (commun) |
| Images basse définition d'une vidéo (tremblement) | AVAssetReader (luminance 4:2:0) | MediaCodec (luminance 4:2:0) |
| Composer et encoder le film (fond flou, titre, carte) | AVAssetWriter + Core Image (Metal), image par image | Media3 Transformer (Composition, effets OpenGL, musique de fond) |
| Date et position des médias | PHAsset (date, position) | MediaStore + `ACCESS_MEDIA_LOCATION` |

Ce qui ne suit pas :

- **vidstab** (GPL). Les GoPro récentes (HyperSmooth) et les téléphones stabilisent déjà à la
  prise de vue. Plus tard, si besoin : une stabilisation simple, avec le mouvement estimé en Dart
  (déjà calculé pour choisir les passages) et appliqué par le moteur de rendu comme une
  transformation par image.
- **Les tuiles de tile.openstreetmap.org**. Leur politique d'usage exclut une appli
  distribuée à fort usage. L'appli propose Stadia Maps, MapTiler et Thunderforest (clé d'API).

## Appli Android (étape 2)

```
app/lib/main.dart                 écran : album du voyage, album de pré-tri, période, musique, titre, options
app/lib/engine/collect.dart       médias de la galerie (photo_manager) : dates, GPS, télémétrie GoPro, qualité
app/lib/engine/pipeline.dart      enchaînement complet (même ordre que montage.py) → timeline JSON
app/lib/engine/render_title.dart  carton titre (dart:ui)
app/lib/engine/render_map.dart    carte : tuiles + tracé animé (dart:ui, PNG transparents)
app/lib/engine/native.dart        canal vers le moteur natif
app/android/.../Engine.kt         musique → PCM 22 050 Hz, accès fichiers, photos préparées, galerie
app/android/.../Renderer.kt       rendu Media3 Transformer (H.264 + AAC matériels)
app/android/.../Effects.kt        fond flou OpenGL, titre, HUD, calques de carte, fondus
```

Compiler et installer (Flutter ≥ 3.50, SDK Android 36) :

```
cd app
flutter build apk --release
adb install build/app/outputs/flutter-apk/app-release.apk
```

Le film est enregistré dans la galerie, dans Films/Montages.

### Version 0.2.0
- **Tremblement image par image** : pour les vidéos sans télémétrie (≤ 3 min), le décodeur matériel
  produit 5 images/s en 128 × 64 niveaux de gris ; même corrélation de phase que le script Python
  (validée par les tests de montage_core). Les GoPro gardent le gyroscope.
- **Cadence homogène** : 25 i/s si la majorité des vidéos est filmée en 25/50/100/200 i/s
  (réglage 50 Hz), sinon 30 i/s. Chaque extrait est réduit à cette cadence après le ralenti, en
  gardant les images les plus proches de la grille. Seuls les clips filmés plus lentement que la
  cadence de sortie (24 i/s dans un montage à 30) gardent leur cadence.
- **Fond de carte au choix** : OpenStreetMap (usage perso), Stadia Maps, MapTiler, Thunderforest,
  avec la clé d'API enregistrée dans l'appli ; sans clé, repli sur OpenStreetMap.

Ce qui est vérifié sans téléphone :
- le Kotlin compile sans erreur contre Media3 1.11.1, Android 36 et l'embarquement Flutter ;
- le rééchantillonneur audio Kotlin, appliqué à du 44,1 ou 48 kHz, redonne exactement les mêmes
  temps que la chaîne de référence ;
- `flutter test` produit le carton titre et la carte animée (fond, 181 calques, distance) ;
- l'analyse statique Dart ne trouve rien.

Reste à valider sur un appareil : le rendu Media3 (fond flou OpenGL, calques, ralentis,
fondus), l'accès aux fichiers de la galerie et les performances.

### Version 0.3.0
- Analyse du tremblement jusqu'à 20 min de vidéo, avec progression.
- Stadia Maps « Outdoors » par défaut (OpenStreetMap tant qu'aucune clé n'est saisie).
- Correctif : les calculs en isolate (musique, tremblement, lecture des MP4) emportaient tout
  le contexte de la fonction appelante, rappels vers l'interface compris, et Isolate.run
  échouait. Les closures sont maintenant créées dans de petites fonctions dédiées.

## Appli iOS (étape 3)

Même interface et même code Dart ; le moteur natif est en Swift dans `app/ios/Runner/` :

| Fichier | Rôle |
|---|---|
| `MontagePlugin.swift` | canaux `montage/engine` et `montage/progress`, choix de la musique (Fichiers), lecteur |
| `MediaEngine.swift` | médias `ph://` de la photothèque (originaux, iCloud compris), musique en PCM, images du tremblement, photos préparées (Core Image), enregistrement dans l'album « Montages » |
| `MontageRenderer.swift` | rendu image par image : Core Image compose, AVAssetWriter encode (H.264 16 Mbit/s, AAC) |

Différences avec Android :
- la cadence est parfaitement constante, y compris pour les clips plus lents que la sortie
  (24 i/s dans un montage à 30) ;
- les vidéos HDR (iPhone, Dolby Vision / HLG) sont ramenées en SDR par AVFoundation
  (composition vidéo en Rec. 709) ;
- l'écran reste allumé pendant l'encodage : iOS interdit le GPU aux applis en arrière-plan,
  il faut donc garder l'appli ouverte ;
- la musique vient de l'appli Fichiers (MP3, AAC, FLAC, WAV…). Les morceaux Apple Music
  protégés ne sont pas lisibles.

**Le Swift n'a pas pu être compilé ici** (pas de Xcode sous Linux). Sa syntaxe est vérifiée,
mais pas les types : la première compilation sur Codemagic dira s'il reste des erreurs.

### Icône

Soleil couchant sur la mer, dont le reflet forme un égaliseur audio. Elle est dessinée par
`tools/icone.py` (cairo), qui génère toutes les tailles iOS et l'icône adaptative Android
(fond, premier plan, monochrome pour les icônes à thème d'Android 13+), plus les visuels
des boutiques dans `tools/icone/`. Pour la modifier : `pip install cairocffi pillow`, puis
`python tools/icone.py`.

### Compiler sans Mac : Codemagic

`codemagic.yaml` (racine du dépôt) contient deux workflows :

1. **ios-verif** : compilation sans signature, sans compte Apple. Elle lance aussi les tests de
   `montage_core` et produit `montage-non-signe.ipa`. Avec un identifiant Apple gratuit, Sideloadly
   (Windows) l'installe sur l'iPhone, valable 7 jours.
2. **ios-testflight** : signature avec le compte Apple Developer, puis envoi sur TestFlight pour
   les testeurs internes (sans validation par Apple).

Mise en route :
1. Pousser le dossier `escale/` dans un dépôt GitHub privé (par exemple « escale »).
2. Sur codemagic.io, se connecter avec GitHub et ajouter le dépôt. Codemagic lit
   `codemagic.yaml`. Lancer **ios-verif**.
3. Pour TestFlight, une fois le compte Apple Developer actif :
   - sur developer.apple.com, créer l'identifiant `fr.escale.montage` ;
   - sur appstoreconnect.apple.com, créer l'appli avec cet identifiant ;
   - créer une clé d'API (Utilisateurs et accès → Intégrations) avec le rôle App Manager ;
   - dans Codemagic, enregistrer cette clé sous le nom **Montage** ;
   - dans Codemagic (Code signing identities), générer ou importer le certificat de
     distribution, puis récupérer le profil App Store (à créer sur developer.apple.com
     s'il n'existe pas) ;
   - lancer **ios-testflight**, puis installer l'appli depuis TestFlight sur l'iPhone.

## Structure

```
montage_core/          cœur de calcul, pur Dart, sans dépendance   ← FAIT (étape 1)
  lib/src/audio.dart     tempo, temps, énergie (FFT maison)
  lib/src/plan.dart      grille musicale, ×0,5 en pré-tri, élagage, plans vidéo ×2
  lib/src/windows.dart   choix des passages, tremblement par corrélation de phase
  lib/src/mp4.dart       lecteur MP4/MOV : durée, cadence, date, position, piste gpmd
  lib/src/gpmf.dart      télémétrie GoPro (GPS5/GPS9, accéléro, gyro, heure UTC)
  lib/src/quality.dart   netteté, dHash, tri des rafales et des photos floues
  lib/src/geo.dart       sauts GPS, Web Mercator, zoom, géométrie du tracé animé
  lib/src/dates.dart     « Juin – Juillet 2020 »
  test/run_all.dart      tests contre les résultats du script Python
tools/make_fixtures.py   génère les données de référence depuis tools/ref/*.py
tools/ref/               script Python de référence (montage.py, carte.py, gopro.py)
```

## Tester le cœur de calcul

```
cd montage_core
dart run test/run_all.dart
```

**État : 142 tests sur 142 passent** (Dart 3.14.4, analyse statique sans remarque). Les écarts
avec Python sont de l'ordre de 1e-14, et les instants des temps sont identiques. Une musique
de 4 min 30 s s'analyse en 0,5 s sur PC.

Chaque test compare le résultat Dart à celui du script Python sur les mêmes entrées : deux
musiques synthétiques, 6 scénarios de plan (pré-tri qui tient à ×0,72, pré-tri trop gros,
élagage sans pré-tri, sans carte…), deux fichiers GoPro (GPS5, et GPS9 avec glitch et pertes
de fix), une vidéo de téléphone géolocalisée, 6 photos, un cas de tremblement, la carte.

Pour régénérer les références après une modification du script Python :

```
python tools/make_fixtures.py tools/ref montage_core/test/fixtures
```

## Étapes

1. **Cœur de calcul en Dart**, validé contre Python. ← cette livraison
2. **Moteurs de rendu natifs** (Swift et Kotlin) derrière une seule interface Dart :
   `decodeAudio`, `grayThumbnail`, `videoFrames`, `render(timeline)`. La timeline est une liste
   de plans (photo, extrait vidéo avec début et ralenti, carte) avec un nombre exact d'images.
   Calques : titre (PNG), HUD vitesse/altitude, images de la carte dessinées en Dart.
3. **Interface Flutter** : choix de l'album et de la musique, album de pré-tri, réglages,
   progression, aperçu, partage.
4. **Carte** dessinée en Dart (`dart:ui`), fournisseur de tuiles configurable avec clé,
   attribution.
5. **Publication** : permissions (photothèque, `ACCESS_MEDIA_LOCATION`), manifeste de
   confidentialité iOS, mentions des licences.

État : 1 à 4 écrits pour Android et iOS. Android est compilé (APK) ; iOS se compile sur
Codemagic.
