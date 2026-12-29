import AVFoundation
import AVKit
import Flutter
import UIKit
import UniformTypeIdentifiers

/// Canaux Flutter ↔ moteur natif iOS. Même API que MainActivity.kt sur Android :
/// le code Dart (lib/engine/native.dart) est commun aux deux plateformes.
final class MontagePlugin: NSObject, FlutterPlugin, FlutterStreamHandler, UIDocumentPickerDelegate {
  private let engine = MediaEngine()
  private var progressSink: FlutterEventSink?
  private var pendingPick: FlutterResult?
  private var player: AVAudioPlayer?
  private var playerUri: String?

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = MontagePlugin()
    let channel = FlutterMethodChannel(name: "montage/engine", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: channel)
    let events = FlutterEventChannel(name: "montage/progress", binaryMessenger: registrar.messenger())
    events.setStreamHandler(instance)
  }

  // MARK: progression (EventChannel)

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    progressSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    progressSink = nil
    return nil
  }

  private func progress(_ p: Double) {
    DispatchQueue.main.async { self.progressSink?(p) }
  }

  // MARK: méthodes

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let a = call.arguments as? [String: Any] ?? [:]
    let engine = self.engine
    switch call.method {
    case "pickMusic":
      pickMusic(result)
    case "decodeAudio":
      run(result) {
        try await engine.decodeAudio(
          uri: Args.str(a, "uri"), out: Args.str(a, "out"), maxSeconds: Args.dbl(a, "maxSeconds", 1200),
          onProgress: { [weak self] p in self?.progress(p) })
      }
    case "lastCrash":
      result(nil)                 // pas de rapport de plantage sur iOS (voir Xcode Organizer)
    case "videoFrames":
      run(result) {
        try await engine.videoFrames(
          uri: Args.str(a, "uri"), out: Args.str(a, "out"),
          fps: Args.int(a, "fps"), width: Args.int(a, "width"), height: Args.int(a, "height"),
          onProgress: { [weak self] p in self?.progress(p) })
      }
    case "openFd":
      run(result) { try await engine.openFd(uri: Args.str(a, "uri")) }
    case "closeFd":
      engine.closeFd(Args.int(a, "handle"))
      result(nil)
    case "prepareImage":
      run(result) {
        try await engine.prepareImage(
          uri: Args.str(a, "uri"), out: Args.str(a, "out"),
          width: Args.int(a, "width"), height: Args.int(a, "height"))
        return nil
      }
    case "render":
      // L'encodage utilise le GPU, interdit en arrière-plan : l'écran reste allumé
      UIApplication.shared.isIdleTimerDisabled = true
      let renderer = MontageRenderer(engine: engine)
      run(result) {
        do {
          let path = try await renderer.render(args: a, onProgress: { [weak self] p in self?.progress(p) })
          await MainActor.run { UIApplication.shared.isIdleTimerDisabled = false }
          return path
        } catch {
          await MainActor.run { UIApplication.shared.isIdleTimerDisabled = false }
          throw error
        }
      }
    case "saveToGallery":
      run(result) { try await engine.saveToGallery(path: Args.str(a, "path"), name: Args.str(a, "name")) }
    case "openVideo":
      run(result) {
        let item = try await engine.playerItem(Args.str(a, "uri"))
        await MainActor.run {
          let pvc = AVPlayerViewController()
          pvc.player = AVPlayer(playerItem: item)
          MontagePlugin.topViewController()?.present(pvc, animated: true) { pvc.player?.play() }
        }
        return nil
      }
    case "videoPreview":
      run(result) {
        try await engine.videoPreview(
          uri: Args.str(a, "uri"), out: Args.str(a, "out"), start: Args.dbl(a, "start"),
          duration: Args.dbl(a, "duration"), fps: Args.int(a, "fps"), maxSide: Args.int(a, "maxSide"))
      }
    case "musicPlay":
      do {
        try musicPlay(Args.str(a, "uri"), at: Args.dbl(a, "at"))
        result(nil)
      } catch {
        result(FlutterError(code: "music", message: error.localizedDescription, details: nil))
      }
    case "livePhoto":
      run(result) { try await engine.livePhoto(uri: Args.str(a, "uri"), out: Args.str(a, "out")) }
    case "musicPause":
      player?.pause()
      result(nil)
    case "musicPosition":
      result(player?.currentTime ?? 0)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Travail long hors du fil principal ; réponse sur le fil principal.
  private func run(_ result: @escaping FlutterResult, _ work: @escaping () async throws -> Any?) {
    Task.detached(priority: .userInitiated) {
      do {
        let v = try await work()
        DispatchQueue.main.async { result(v) }
      } catch is InterruptedError {
        DispatchQueue.main.async {
          result(FlutterError(code: "interrupted", message: "Export interrompu : l'appli est passée en arrière-plan", details: nil))
        }
      } catch {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        DispatchQueue.main.async { result(FlutterError(code: "engine", message: message, details: nil)) }
      }
    }
  }

  /// Aperçu de la timeline : la musique depuis [at] secondes du morceau.
  private func musicPlay(_ uri: String, at: Double) throws {
    if player == nil || playerUri != uri {
      try? AVAudioSession.sharedInstance().setCategory(.playback)
      try? AVAudioSession.sharedInstance().setActive(true)
      player = try AVAudioPlayer(contentsOf: MediaEngine.fileURL(uri))
      player?.prepareToPlay()
      playerUri = uri
    }
    player?.currentTime = max(0, at)
    player?.play()
  }

  // MARK: choix de la musique

  private func pickMusic(_ result: @escaping FlutterResult) {
    pendingPick?(nil)
    pendingPick = result
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.audio], asCopy: true)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    guard let vc = MontagePlugin.topViewController() else {
      pendingPick = nil
      result(nil)
      return
    }
    vc.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let r = pendingPick else { return }
    pendingPick = nil
    guard let src = urls.first else {
      r(nil)
      return
    }
    do {
      // copie dans l'appli (asCopy), dans son propre dossier : les projets enregistrés gardent
      // chacun leur musique
      let fm = FileManager.default
      let dir = try MediaEngine.supportDirectory("Musique")
        .appendingPathComponent(String(Int(Date().timeIntervalSince1970 * 1000)), isDirectory: true)
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      let dst = dir.appendingPathComponent(src.lastPathComponent)
      do {
        try fm.moveItem(at: src, to: dst)
      } catch {
        try fm.copyItem(at: src, to: dst)
      }
      r(["uri": dst.absoluteString, "name": src.lastPathComponent])
    } catch {
      r(FlutterError(code: "pickMusic", message: error.localizedDescription, details: nil))
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingPick?(nil)
    pendingPick = nil
  }

  /// Contrôleur affiché au premier plan (pour présenter le sélecteur et le lecteur).
  static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let windows = scenes.flatMap { $0.windows }
    var vc = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
    while let p = vc?.presentedViewController {
      vc = p
    }
    return vc
  }
}

/// Lecture des arguments du canal (nombres transmis en NSNumber).
enum Args {
  static func str(_ a: [String: Any], _ k: String) -> String {
    a[k] as? String ?? ""
  }

  static func int(_ a: [String: Any], _ k: String) -> Int {
    (a[k] as? NSNumber)?.intValue ?? 0
  }

  static func dbl(_ a: [String: Any], _ k: String, _ fallback: Double = 0) -> Double {
    (a[k] as? NSNumber)?.doubleValue ?? fallback
  }

  static func list(_ a: [String: Any], _ k: String) -> [[String: Any]] {
    (a[k] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
  }
}
