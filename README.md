# Escale Tempo

**Turn your holiday photos and videos into a montage cut to the beat of a song, with an
animated GPS map of the trip.**

Escale Tempo is a Flutter app for Android and iOS. Pick the album of a trip and a song: the app
detects the tempo, cuts on the beat, keeps the best photos and the steadiest parts of each
video, and ends with a map that draws the route you travelled. Everything runs on the phone.

It is a port of an older Python tool (`tools/ref/`), rebuilt so it can be distributed on the
App Store and Google Play.

## Features

- **Cut to the music**: tempo and beat tracking (spectral flux, autocorrelation, dynamic
  programming), cut rate following the energy of the song (calm, normal, intense passages).
- **Photo culling**: bursts and near-duplicates are removed (perceptual hash), blurry photos
  are dropped (Laplacian variance).
- **Steadiest shots**: for each video, the least shaky window is chosen, using GoPro gyroscope
  data when available, or frame-by-frame phase correlation otherwise (videos up to 20 min).
- **GoPro telemetry**: GPMF parser (GPS5/GPS9, accelerometer, gyroscope, UTC time). Optional
  speed and altitude overlay.
- **Animated trip map**: route drawn over map tiles from every photo and video of the trip,
  with GPS outliers filtered (configurable jump threshold). Tile providers: Stadia Maps
  (default), MapTiler, Thunderforest, or OpenStreetMap for personal use.
- **Optional hand-picked album**: preselect your favourite shots; everything still feeds the map.
- **Timeline editor before export**: preview cut to the music (thumbnails and low-res clips),
  then lengthen or shorten shots by beats or bars, remove, insert or replace a shot (any media
  of the trip, culled photos included), drag to reorder, pick the passage of a video on its
  shake curve, add text on any shot, toggle the GoPro overlay per shot, edit the title and
  dates, set the map duration and where the song starts. Every cut stays on a beat.
  Undo and redo; projects are saved and reopen without a new analysis.
- **Per shot**: crossfade from the previous shot, original sound of a video (the music is
  lowered meanwhile), motion photos (iPhone Live Photos, Google and Samsung motion photos)
  played as short clips.
- **Export**: 1080p or 4K, landscape or portrait. On Android the export carries on in the
  background (foreground service with a progress notification); on iPhone it must stay in the
  foreground and resumes from the start if interrupted.
- **English and French** interface, following the phone language.
- **Title card** with the trip dates ("June – July 2020"), blurred background behind portrait
  shots, slow motion for high frame rate clips, 25 or 30 fps output chosen from the footage.

## Architecture: no GPL, no ffmpeg

The original Python tool relied on ffmpeg (x264 and vidstab are GPL), which cannot ship on
the App Store, and FFmpegKit is no longer maintained. Escale Tempo bundles no ffmpeg: all the
analysis is pure Dart, and video goes through the operating system's own frameworks, whose
hardware encoders cover the H.264 / AAC licensing.

| Task | iOS | Android |
|---|---|---|
| Decode the song to 22,050 Hz PCM | AVAssetReader | MediaExtractor + MediaCodec + windowed-sinc resampler |
| Photo thumbnails (sharpness, duplicates) | photo_manager | photo_manager |
| Low-res frames for shake analysis | AVAssetReader (4:2:0 luma) | MediaCodec (4:2:0 luma) |
| Compose and encode the film | Core Image (Metal) + AVAssetWriter, frame by frame | Media3 Transformer (composition, OpenGL effects) |
| Media date and location | PHAsset | MediaStore + `ACCESS_MEDIA_LOCATION` |

Not carried over from the Python tool: **vidstab** stabilisation (recent GoPros and phones
stabilise in camera).

## Project layout

```
montage_core/                pure Dart core, no dependencies
  lib/src/audio.dart           tempo, beats, energy (own FFT)
  lib/src/plan.dart            musical grid, shot planning, culling to fit the song
  lib/src/windows.dart         best video windows, shake by phase correlation
  lib/src/mp4.dart             MP4/MOV reader: duration, frame rate, date, location, gpmd track
  lib/src/gpmf.dart            GoPro telemetry
  lib/src/quality.dart         sharpness, dHash, burst and blur culling
  lib/src/geo.dart             GPS jumps, Web Mercator, zoom, animated route geometry
  lib/src/dates.dart           "June – July 2020"
  test/run_all.dart            tests against the Python reference outputs
app/                         Flutter app
  lib/main.dart                screen: trip album, preselection, dates, song, title, options
  lib/engine/collect.dart      gallery media: dates, GPS, GoPro telemetry, quality
  lib/engine/pipeline.dart     analysis → editable project; export → timeline JSON for the native renderer
  lib/engine/project.dart      editable project: shots measured in beats, edits, video passages
  lib/ui/timeline_page.dart    timeline editor with music preview
  lib/ui/timeline_sheets.dart  media picker, video passage, text on a shot
  lib/engine/store.dart        saved projects (JSON, paths relative to the app folders)
  lib/engine/live.dart         motion photos: Live Photo clip, MP4 inside Android motion photos
  lib/l10n.dart                French / English texts
  lib/engine/render_title.dart title card (dart:ui)
  lib/engine/render_map.dart   map tiles + animated route (dart:ui)
  lib/engine/tiles.dart        tile providers and API keys
  lib/engine/native.dart       channel to the native engine
  android/.../fr/escale/montage/   Kotlin engine (Media3), export foreground service
  android/.../androidx/media3/effect/EscaleFrameRepeat.kt  frame repetition for slow clips
  ios/Runner/                  Swift engine (AVFoundation, Core Image)
tools/
  ref/                         original Python tool (montage.py, carte.py, gopro.py)
  make_fixtures.py             builds the test reference data from tools/ref
  icone.py                     draws the app icon in every size
codemagic.yaml               cloud builds: iOS (no Mac needed) and signed Android bundle
docs/                        privacy policy, store listings (GitHub Pages)
```

## Building

### Android

Flutter 3.50 or later, Android SDK 36:

```
cd app
flutter build apk --release
adb install build/app/outputs/flutter-apk/app-release.apk
```

Films are saved to the gallery in `Movies/Montages`.

### iOS, without a Mac: Codemagic

`codemagic.yaml` defines two workflows:

1. **ios-verif**: unsigned build, no Apple account needed. It also runs the `montage_core`
   tests and produces `montage-non-signe.ipa`, which Sideloadly can install on an iPhone with
   a free Apple ID (valid for 7 days).
2. **ios-testflight**: signed with an Apple Developer account and uploaded to TestFlight for
   internal testers (no App Review).

Setup:
1. Sign in to codemagic.io with GitHub, add this repository and run **ios-verif**.
2. For TestFlight, once the Apple Developer membership is active:
   - register the bundle ID `fr.escale.montage` on developer.apple.com;
   - create the app with this bundle ID on App Store Connect;
   - create an App Store Connect API key (Users and Access → Integrations) with the
     App Manager role, and add it to Codemagic under the name **Montage**;
   - in Codemagic (Code signing identities), generate or upload a distribution certificate,
     then fetch the App Store provisioning profile (create it on developer.apple.com if needed);
   - run **ios-testflight** and install the app from TestFlight.

Notes on iOS:
- output frame rate is strictly constant, even for clips slower than the output (24 fps in a
  30 fps film);
- HDR videos (Dolby Vision / HLG) are tone-mapped to SDR by AVFoundation (Rec. 709);
- keep the app open while the film is encoding: iOS denies GPU access to background apps
  (the screen stays on automatically);
- songs come from the Files app (MP3, AAC, ALAC, FLAC, WAV…); DRM-protected Apple Music
  tracks cannot be read.

## Publishing

### Google Play

1. Create an upload key once (keep it and its passwords safe, never in the repository):
   ```
   keytool -genkey -v -keystore escale-upload.jks -keyalg RSA -keysize 2048 -validity 10000 -alias upload
   ```
2. Local builds: write `app/android/key.properties` (ignored by Git):
   ```
   storePassword=…
   keyPassword=…
   keyAlias=upload
   storeFile=/absolute/path/escale-upload.jks
   ```
   then `flutter build appbundle --release`. Without this file, release builds use the debug key.
3. Codemagic: upload the keystore under **escale_upload** (Team settings → Code signing
   identities → Android keystores) and run **android-release**; it writes `key.properties`
   and produces the signed `.aab`.
4. Play Console: declare the foreground service (types `mediaProcessing`, `dataSync`) used to
   keep encoding in the background. Store texts and data safety answers: `docs/store-listing.md`.

### Built-in map key

Published builds should not ask users for an API key. Create a Stadia Maps key and add it in
Codemagic as `STADIA_API_KEY` in the variable group **escale_secrets**; both release
workflows pass it with `--dart-define`. Locally: `flutter build … --dart-define=STADIA_API_KEY=…`.
A key typed in the app still takes precedence.

### App Store

- Privacy manifest: `app/ios/Runner/PrivacyInfo.xcprivacy` (no tracking, no data collected;
  file timestamps read inside the app container).
- Privacy policy: `docs/privacy.md`, published with GitHub Pages (Settings → Pages → branch
  `main`, folder `/docs`) at `https://syssouux.github.io/Escale/privacy.html`. GitHub Pages on a
  private repository needs a paid GitHub plan; otherwise make the repository public or host the
  page elsewhere.
- Store texts and App Privacy answers: `docs/store-listing.md`.

## Tests

```
cd montage_core
dart run test/run_all.dart
```

142 tests compare the Dart core with the Python reference on the same inputs: two synthetic
songs, six planning scenarios, two GoPro files (GPS5, and GPS9 with glitches and fix losses),
a geotagged phone video, six photos, a shake case and the map. Differences are around 1e-14
and beat times are identical. A 4 min 30 s song is analysed in about 0.5 s on a PC.

To rebuild the reference data after changing the Python tool:

```
python tools/make_fixtures.py tools/ref montage_core/test/fixtures
```

App tests (title card, text overlays, map rendering, frame rate choice, tile providers,
isolates, the editable project, saved projects, motion photo extraction, and the timeline
screen driven with fake native services):

```
cd app
flutter test
```

## Status

- Core: complete and tested against the Python reference.
- App: timeline, projects, undo, translations tested on a PC with fake native services.
- Android: builds (APK); rendering, crossfades, frame repetition and background export still to
  be validated on real devices.
- iOS: the first engine compiled on Codemagic; the additions (sound, crossfades, Live Photos,
  interruption) are syntax-checked only until the next Codemagic build.

## App icon

A sunset over the sea whose reflection forms an audio equaliser. `tools/icone.py` (cairo)
draws every iOS size, the Android adaptive icon (background, foreground and monochrome layer
for Android 13+ themed icons) and the store artwork in `tools/icone/`:

```
pip install cairocffi pillow
python tools/icone.py
```

## Map data

Map tiles come from the selected provider and are subject to its terms; map data
© OpenStreetMap contributors (ODbL). The attribution is drawn on the map. The public
tile.openstreetmap.org servers are offered for personal use only: published builds should
use a provider with an API key.

## License

[MIT](LICENSE)
