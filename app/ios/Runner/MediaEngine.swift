import AVFoundation
import CoreImage
import Photos
import UIKit

struct EngineError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Drapeau partagé entre rappels : une continuation ne reprend qu'une seule fois.
final class Once: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false

  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if done { return false }
    done = true
    return true
  }
}

/// Moteur média iOS (AVFoundation, Photos, Core Image ; aucun composant GPL).
/// Les médias de la photothèque arrivent sous la forme « ph://<identifiant local> ».
final class MediaEngine {
  /// Core Image sans gestion des couleurs : les valeurs passent telles quelles, comme dans le
  /// moteur Android (photos sRGB et vidéos SDR Rec.709 ne sont pas reconverties).
  let ci = CIContext(options: [
    .workingColorSpace: NSNull(),
    .outputColorSpace: NSNull(),
    .cacheIntermediates: false,
  ])

  private let lock = NSLock()
  private var openAssets: [Int: AVURLAsset] = [:]
  private var nextHandle = 1

  // MARK: adresses

  static func fileURL(_ uri: String) -> URL {
    if uri.hasPrefix("file://"), let u = URL(string: uri) { return u }
    return URL(fileURLWithPath: uri)
  }

  static func phAsset(_ uri: String) throws -> PHAsset {
    let id = String(uri.dropFirst("ph://".count))
    guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
      throw EngineError("Média introuvable dans la photothèque")
    }
    return a
  }

  static func supportDirectory(_ name: String) throws -> URL {
    let fm = FileManager.default
    let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let dir = base.appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// Vidéo : fichier original de la photothèque (téléchargé d'iCloud au besoin), ou fichier local.
  /// L'original garde la télémétrie GoPro et la vraie cadence des ralentis.
  func avAsset(_ uri: String) async throws -> AVURLAsset {
    if !uri.hasPrefix("ph://") { return AVURLAsset(url: Self.fileURL(uri)) }
    let asset = try Self.phAsset(uri)
    let opts = PHVideoRequestOptions()
    opts.version = .original
    opts.deliveryMode = .highQualityFormat
    opts.isNetworkAccessAllowed = true
    let once = Once()
    return try await withCheckedThrowingContinuation { cont in
      PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { av, _, info in
        guard once.claim() else { return }
        if let u = av as? AVURLAsset {
          cont.resume(returning: u)
        } else if let e = info?[PHImageErrorKey] as? Error {
          cont.resume(throwing: e)
        } else {
          cont.resume(throwing: EngineError("Vidéo illisible"))
        }
      }
    }
  }

  /// Lecteur pour le film enregistré.
  func playerItem(_ uri: String) async throws -> AVPlayerItem {
    if !uri.hasPrefix("ph://") { return AVPlayerItem(url: Self.fileURL(uri)) }
    let asset = try Self.phAsset(uri)
    let opts = PHVideoRequestOptions()
    opts.isNetworkAccessAllowed = true
    let once = Once()
    return try await withCheckedThrowingContinuation { cont in
      PHImageManager.default().requestPlayerItem(forVideo: asset, options: opts) { item, info in
        guard once.claim() else { return }
        if let item {
          cont.resume(returning: item)
        } else {
          cont.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? EngineError("Lecture impossible"))
        }
      }
    }
  }

  // MARK: fichiers lus par Dart (en-têtes MP4, télémétrie)

  /// Chemin du fichier vidéo original, lisible par dart:io tant que la poignée est ouverte.
  func openFd(uri: String) async throws -> [String: Any] {
    let a = try await avAsset(uri)
    return ["path": a.url.path, "handle": keep(a)]
  }

  private func keep(_ a: AVURLAsset) -> Int {
    lock.lock()
    defer { lock.unlock() }
    let h = nextHandle
    nextHandle += 1
    openAssets[h] = a
    return h
  }

  func closeFd(_ handle: Int) {
    lock.lock()
    defer { lock.unlock() }
    openAssets[handle] = nil
  }

  // MARK: musique

  /// PCM mono float 32 bits (petit-boutiste) à 22 050 Hz : AVFoundation rééchantillonne et
  /// mélange les canaux. MP3, AAC, ALAC, FLAC, WAV…
  /// Musique en PCM mono float 22 050 Hz, écrite au fil de l'eau ; au-delà de [maxSeconds], la suite
  /// est ignorée. Renvoie la durée écrite (s).
  func decodeAudio(
    uri: String, out: String, maxSeconds: Double, onProgress: @escaping (Double) -> Void
  ) async throws -> Double {
    let asset = try await avAsset(uri)
    let assetSeconds = (try? await asset.load(.duration))?.seconds ?? 0
    let span = assetSeconds.isFinite && assetSeconds > 0 ? min(maxSeconds, assetSeconds) : maxSeconds
    guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
      throw EngineError("Aucune piste audio dans ce fichier")
    }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: 22050,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 32,
      AVLinearPCMIsFloatKey: true,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false,
    ])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw EngineError("Format audio non pris en charge") }
    reader.add(output)
    guard reader.startReading() else {
      throw reader.error ?? EngineError("Lecture audio impossible (morceau protégé ?)")
    }
    let fh = try Self.createFile(out)
    defer { try? fh.close() }
    let maxBytes = Int(maxSeconds * 22050) * 4
    var written = 0
    var lastP = -1.0
    while let sb = output.copyNextSampleBuffer() {
      guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
      let n = min(CMBlockBufferGetDataLength(bb), maxBytes - written)
      if n <= 0 { continue }
      var data = Data(count: n)
      let st = data.withUnsafeMutableBytes { raw in
        CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n, destination: raw.baseAddress!)
      }
      if st == kCMBlockBufferNoErr {
        try fh.write(contentsOf: data)
        written += n
      }
      let p = min(1, Double(written) / 4 / 22050 / span)
      if p - lastP >= 0.01 {
        lastP = p
        onProgress(p)
      }
      if written >= maxBytes {
        reader.cancelReading()
        break
      }
    }
    if reader.status == .failed { throw reader.error ?? EngineError("Décodage audio interrompu") }
    return Double(written) / 4 / 22050
  }

  static func createFile(_ path: String) throws -> FileHandle {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.removeItem(at: url)
    guard FileManager.default.createFile(atPath: path, contents: nil) else {
      throw EngineError("Écriture impossible : \(url.lastPathComponent)")
    }
    return try FileHandle(forWritingTo: url)
  }

  // MARK: analyse du tremblement

  /// Images en niveaux de gris w × h tous les 1/pfps s, bout à bout dans [out] → nombre
  /// d'images. Même échantillonnage que le moteur Android (4 points par case de la luminance).
  func videoFrames(
    uri: String, out: String, fps pfps: Int, width w: Int, height h: Int,
    onProgress: @escaping (Double) -> Void
  ) async throws -> Int {
    let asset = try await avAsset(uri)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
      throw EngineError("Aucune piste vidéo")
    }
    let duration = try await asset.load(.duration).seconds
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    ])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw EngineError("Format vidéo non pris en charge") }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? EngineError("Lecture vidéo impossible") }
    let fh = try Self.createFile(out)
    defer { try? fh.close() }
    var frame = [UInt8](repeating: 0, count: w * h)
    var count = 0
    var first: Double?
    var next = 0.0
    var shown = 0
    let step = 1.0 / Double(pfps)
    while let sb = output.copyNextSampleBuffer() {
      guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
      let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
      if first == nil { first = pts }
      let t = pts - (first ?? 0)
      if duration > 0 {
        let pc = min(100, max(0, Int(100 * t / duration)))
        if pc > shown {
          shown = pc
          onProgress(Double(pc) / 100)
        }
      }
      if t + 1e-6 >= next {
        Self.grayThumb(pb, into: &frame, w: w, h: h)
        let data = Data(frame)
        while t + 1e-6 >= next {  // source lente : image répétée
          try fh.write(contentsOf: data)
          count += 1
          next += step
        }
      }
    }
    if reader.status == .failed { throw reader.error ?? EngineError("Décodage vidéo interrompu") }
    return count
  }

  static func grayThumb(_ pb: CVPixelBuffer, into dst: inout [UInt8], w: Int, h: Int) {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }
    let rs = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let pw = CVPixelBufferGetWidthOfPlane(pb, 0)
    let ph = CVPixelBufferGetHeightOfPlane(pb, 0)
    let p = base.assumingMemoryBound(to: UInt8.self)
    for oy in 0..<h {
      for ox in 0..<w {
        var s = 0
        for k in 0..<4 {
          let x = ((ox * 4 + 1 + 2 * (k & 1)) * pw) / (w * 4)
          let y = ((oy * 4 + 1 + 2 * (k >> 1)) * ph) / (h * 4)
          s += Int(p[y * rs + x])
        }
        dst[oy * w + ox] = UInt8(s / 4)
      }
    }
  }

  // MARK: aperçu de la timeline

  /// Images JPEG d'un extrait (côté ≤ maxSide, orientées, SDR), une tous les 1/fps s, écrites
  /// dans out/f_000.jpg… → nombre d'images. Image manquante : la précédente.
  func videoPreview(
    uri: String, out: String, start: Double, duration: Double, fps: Int, maxSide: Int
  ) async throws -> Int {
    let asset = try await avAsset(uri)
    let dir = URL(fileURLWithPath: out, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: maxSide, height: maxSide)
    let tol = CMTime(seconds: 0.5 / Double(max(1, fps)), preferredTimescale: 600)
    gen.requestedTimeToleranceBefore = tol
    gen.requestedTimeToleranceAfter = tol
    let n = max(1, Int((duration * Double(fps)).rounded(.up)))
    let times = (0..<n).map {
      NSValue(time: CMTime(seconds: start + Double($0) / Double(fps), preferredTimescale: 600))
    }
    let images = Box<[Int: CGImage]>([:])
    func index(_ t: CMTime) -> Int { Int(((t.seconds - start) * Double(fps)).rounded()) }
    let lock = NSLock()
    let pending = Box(n)
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      gen.generateCGImagesAsynchronously(forTimes: times) { requested, image, _, _, _ in
        lock.lock()
        if let image { images.value[index(requested)] = image }
        pending.value -= 1
        let done = pending.value == 0
        lock.unlock()
        if done { cont.resume() }
      }
    }
    var last: CGImage?
    for i in 0..<n {
      guard let cg = images.value[i] ?? last else { continue }
      last = cg
      let file = dir.appendingPathComponent(String(format: "f_%03ld.jpg", i))
      try UIImage(cgImage: cg).jpegData(compressionQuality: 0.8)?.write(to: file)
    }
    return n
  }

  // MARK: photos

  /// Photo prête pour le montage : orientation, contraste auto, fond flou + photo entière
  /// centrée, au format exact de la vidéo (JPEG).
  func prepareImage(uri: String, out: String, width w: Int, height h: Int) async throws {
    let src = try await photo(uri, w: w, h: h)
    let img = Self.blurFill(autoContrast(src), w: w, h: h)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { throw EngineError("Espace couleur indisponible") }
    try ci.writeJPEGRepresentation(
      of: img, to: URL(fileURLWithPath: out), colorSpace: cs,
      options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
  }

  /// Photo de la photothèque (retouches comprises), orientée, assez grande pour w × h.
  private func photo(_ uri: String, w: Int, h: Int) async throws -> CIImage {
    if !uri.hasPrefix("ph://") {
      guard let im = CIImage(contentsOf: Self.fileURL(uri), options: [.applyOrientationProperty: true]) else {
        throw EngineError("Photo illisible")
      }
      return im
    }
    let asset = try Self.phAsset(uri)
    let opts = PHImageRequestOptions()
    opts.version = .current
    opts.deliveryMode = .highQualityFormat
    opts.resizeMode = .fast
    opts.isNetworkAccessAllowed = true
    opts.isSynchronous = false
    let target = CGSize(width: Double(w) * 1.25, height: Double(h) * 1.25)
    let once = Once()
    let ui: UIImage = try await withCheckedThrowingContinuation { cont in
      PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: opts) {
        im, info in
        if (info?[PHImageResultIsDegradedKey] as? NSNumber)?.boolValue == true { return }
        guard once.claim() else { return }
        if let im {
          cont.resume(returning: im)
        } else {
          cont.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? EngineError("Photo illisible"))
        }
      }
    }
    guard let cg = ui.cgImage else { throw EngineError("Photo illisible") }
    return CIImage(cgImage: cg).oriented(cgOrientation(ui.imageOrientation))
  }

  /// Contraste automatique à tons préservés (comme ImageOps.autocontrast(cutoff=0,5 %,
  /// preserve_tone=True)) : histogramme de luminance, même échelle sur R, G et B.
  func autoContrast(_ im: CIImage) -> CIImage {
    let e = im.extent
    guard e.width >= 1, e.height >= 1, e.width.isFinite, e.height.isFinite else { return im }
    let sw = 256
    let sh = max(1, Int(256 * e.height / e.width))
    let small = im
      .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
      .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / e.width, y: CGFloat(sh) / e.height))
    var px = [UInt8](repeating: 0, count: sw * sh * 4)
    ci.render(small, toBitmap: &px, rowBytes: sw * 4, bounds: CGRect(x: 0, y: 0, width: sw, height: sh),
              format: .RGBA8, colorSpace: nil)
    var hist = [Int](repeating: 0, count: 256)
    for i in 0..<(sw * sh) {
      let r = Int(px[4 * i]), g = Int(px[4 * i + 1]), b = Int(px[4 * i + 2])
      hist[(r * 299 + g * 587 + b * 114 + 500) / 1000] += 1
    }
    let cut = Int(Double(sw * sh) * 0.005)
    var lo = 0
    var acc = 0
    while lo < 255 && acc + hist[lo] <= cut {
      acc += hist[lo]
      lo += 1
    }
    var hi = 255
    acc = 0
    while hi > 0 && acc + hist[hi] <= cut {
      acc += hist[hi]
      hi -= 1
    }
    if hi <= lo { return im }
    let s = CGFloat(255.0 / Double(hi - lo))
    let off = CGFloat(-Double(lo) / Double(hi - lo))
    return im
      .applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: s, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: s, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: s, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        "inputBiasVector": CIVector(x: off, y: off, z: off, w: 0),
      ])
      .applyingFilter("CIColorClamp")
  }

  /// Fond : l'image recadrée pour remplir w × h, réduite ×8 et floutée ; devant : l'image
  /// entière centrée. Même rendu que BlurFillEffect (Android), pour photos et vidéos.
  static func blurFill(_ src: CIImage, w: Int, h: Int) -> CIImage {
    let e = src.extent
    let W = CGFloat(w), H = CGFloat(h)
    let frame = CGRect(x: 0, y: 0, width: W, height: H)
    guard e.width >= 1, e.height >= 1, e.width.isFinite, e.height.isFinite else {
      return CIImage(color: .black).cropped(to: frame)
    }
    let im = src.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    let sw = CGFloat(max(8, w / 8)), sh = CGFloat(max(8, h / 8))
    let fill = max(sw / e.width, sh / e.height)
    let bg = scaled(im, fill)
      .transformed(by: CGAffineTransform(translationX: (sw - e.width * fill) / 2, y: (sh - e.height * fill) / 2))
      .clampedToExtent()
      .applyingGaussianBlur(sigma: 3)
      .cropped(to: CGRect(x: 0, y: 0, width: sw, height: sh))
      .transformed(by: CGAffineTransform(scaleX: W / sw, y: H / sh))
    let fit = min(W / e.width, H / e.height)
    let fx = ((W - e.width * fit) / 2).rounded(), fy = ((H - e.height * fit) / 2).rounded()
    return scaled(im, fit)
      .transformed(by: CGAffineTransform(translationX: fx, y: fy))
      .composited(over: bg)
      .cropped(to: frame)
  }

  /// Réduction Lanczos (pas de crénelage sur les vidéos 4K), agrandissement bilinéaire.
  static func scaled(_ im: CIImage, _ k: CGFloat) -> CIImage {
    if abs(k - 1) < 1e-6 { return im }
    if k < 1 {
      return im.applyingFilter("CILanczosScaleTransform", parameters: [
        kCIInputScaleKey: k,
        kCIInputAspectRatioKey: 1.0,
      ])
    }
    return im.transformed(by: CGAffineTransform(scaleX: k, y: k))
  }

  // MARK: Live Photos

  /// Vidéo d'une Live Photo écrite dans [out] (.mov) → chemin, durée, cadence ; nil si la photo
  /// n'est pas animée.
  func livePhoto(uri: String, out: String) async throws -> [String: Any]? {
    guard uri.hasPrefix("ph://") else { return nil }
    let asset = try Self.phAsset(uri)
    guard asset.mediaSubtypes.contains(.photoLive),
          let res = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .pairedVideo })
    else { return nil }
    let url = URL(fileURLWithPath: out)
    try? FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = true
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      PHAssetResourceManager.default().writeData(for: res, toFile: url, options: opts) { error in
        if let error { cont.resume(throwing: error) } else { cont.resume() }
      }
    }
    let av = AVURLAsset(url: url)
    let duration = try await av.load(.duration).seconds
    var fps = 30.0
    if let track = try await av.loadTracks(withMediaType: .video).first {
      let nominal = try await track.load(.nominalFrameRate)
      fps = Double(nominal)
    }
    return ["path": url.path, "duration": duration, "fps": fps]
  }

  // MARK: photothèque

  /// Enregistre le film dans la photothèque, album « Montages » → « ph://<identifiant> ».
  func saveToGallery(path: String, name: String) async throws -> String {
    let url = URL(fileURLWithPath: path)
    let created = Box<String?>(nil)
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      PHPhotoLibrary.shared().performChanges({
        let req = PHAssetCreationRequest.forAsset()
        let opts = PHAssetResourceCreationOptions()
        opts.originalFilename = name
        opts.shouldMoveFile = true
        req.addResource(with: .video, fileURL: url, options: opts)
        guard let ph = req.placeholderForCreatedAsset else { return }
        created.value = ph.localIdentifier
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var album: PHAssetCollection?
        albums.enumerateObjects { c, _, stop in
          if c.localizedTitle == "Montages" {
            album = c
            stop.pointee = true
          }
        }
        if let album {
          PHAssetCollectionChangeRequest(for: album)?.addAssets([ph] as NSArray)
        } else {
          PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "Montages")
            .addAssets([ph] as NSArray)
        }
      }, completionHandler: { ok, error in
        if ok {
          cont.resume()
        } else {
          cont.resume(throwing: error ?? EngineError("Enregistrement dans la photothèque refusé"))
        }
      })
    }
    guard let id = created.value else { throw EngineError("Enregistrement dans la photothèque impossible") }
    return "ph://" + id
  }
}

/// Valeur modifiable partagée avec un rappel.
final class Box<T>: @unchecked Sendable {
  var value: T
  init(_ value: T) { self.value = value }
}

func cgOrientation(_ o: UIImage.Orientation) -> CGImagePropertyOrientation {
  switch o {
  case .up: return .up
  case .down: return .down
  case .left: return .left
  case .right: return .right
  case .upMirrored: return .upMirrored
  case .downMirrored: return .downMirrored
  case .leftMirrored: return .leftMirrored
  case .rightMirrored: return .rightMirrored
  @unknown default: return .up
  }
}
