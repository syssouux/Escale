# Fiches des stores / Store listings

Textes prêts à coller. Les captures d'écran restent à faire sur un téléphone.

## Commun

- **Nom** : Escale Tempo (une autre appli « Escale » existe déjà sur l'App Store ; vérifier la marque
  sur TMview, https://www.tmdn.org/tmview, avant de publier)
- **Catégorie** : Photo et vidéo (App Store) · Vidéo/Éditeurs vidéo (Play Store)
- **Âge** : 4+ (App Store) · Tout public (Play Store)
- **Politique de confidentialité** : https://syssouux.github.io/Escale/privacy.html
- **Prix** : gratuit, sans achat intégré ni publicité

## Français

**Sous-titre (30 car.)** : Vos vacances en rythme

**Texte promotionnel / description courte (80 car.)** :
Vos photos et vidéos de voyage montées sur votre musique, avec la carte du parcours.

**Description** :
Escale Tempo transforme les photos et vidéos d'un voyage en un film calé sur la musique de votre choix.

• Le montage suit le tempo : chaque coupe tombe sur un temps, le rythme s'accélère dans les refrains.
• Les meilleures images : rafales, doublons et photos floues sont écartés, et pour chaque vidéo Escale Tempo garde le passage le plus stable.
• La carte du voyage : le parcours se dessine à la fin du film, à partir de la position de vos photos et de la télémétrie GoPro.
• GoPro : vitesse et altitude en surimpression, ralentis des vidéos à haute cadence.
• Une vraie timeline : allongez ou raccourcissez un plan d'un temps ou d'une mesure, déplacez, remplacez, ajoutez du texte, des fondus enchaînés, le son d'origine d'une vidéo, les Live Photos.
• 1080p ou 4K, horizontal ou vertical.

Tout est calculé sur le téléphone : vos photos, vidéos et musiques ne sont envoyées nulle part.

**Mots-clés (App Store, 100 car.)** : montage,vidéo,voyage,vacances,musique,diaporama,gopro,carte,gps,souvenirs,rythme

## English

**Subtitle (30 chars)**: Your trips, cut to the beat

**Promotional text / short description (80 chars)**:
Your travel photos and videos edited to your music, with a map of the route.

**Description**:
Escale Tempo turns the photos and videos of a trip into a film cut to the song of your choice.

• Edited to the tempo: every cut lands on a beat, and the pace picks up in the choruses.
• The best shots: bursts, duplicates and blurry photos are left out, and Escale Tempo keeps the steadiest part of each video.
• A map of the trip: the route draws itself at the end of the film, from your photos' locations and GoPro telemetry.
• GoPro: speed and altitude overlay, slow motion for high frame rate clips.
• A real timeline: lengthen or shorten a shot by a beat or a bar, move, replace, add text, crossfades, a video's original sound, Live Photos.
• 1080p or 4K, landscape or portrait.

Everything runs on your phone: your photos, videos and songs are never uploaded.

**Keywords (App Store, 100 chars)**: montage,video,travel,holiday,music,slideshow,gopro,map,gps,memories,beat

## App Store — confidentialité (App Privacy)

- **Data Not Collected** : rien n'est collecté par le développeur.
- Nuance : les requêtes de tuiles donnent au fournisseur de carte la zone du voyage (et l'adresse IP). Pour être prudent, on peut déclarer **Localisation approximative — Fonctionnalités de l'appli — non liée à l'utilisateur — pas de pistage**. C'est le choix recommandé si la clé Stadia est celle de l'appli.

## Play Store — sécurité des données (Data safety)

- Données collectées : aucune par le développeur ; même nuance pour la position approximative transmise au fournisseur de tuiles (déclarable comme « Position approximative, partagée, fonctionnalité de l'appli, non facultatif »).
- Chiffrement en transit : oui (HTTPS).
- Suppression des données : les projets se suppriment dans l'appli.

## Play Store — service de premier plan

L'appli déclare un service de premier plan (types `mediaProcessing` et `dataSync`) pour
continuer l'export vidéo quand elle passe en arrière-plan. Dans la Play Console (Contenu de
l'appli → Services de premier plan), indiquer : « Encodage du film lancé par l'utilisateur,
avec notification de progression », et joindre une courte vidéo de l'export.
