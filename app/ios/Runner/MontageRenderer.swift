import AVFoundation
import CoreImage
import UIKit

/// Rendu de la timeline (même JSON que Renderer.kt) : chaque image du film est composée avec
/// Core Image puis encodée en H.264 par AVAssetWriter (encodeur matériel), la musique en AAC.
///  - photos préparées (déjà au format), extraits vidéo (ralenti, fond flou)
///  - par-dessus, en temps absolu : titre, HUD GoPro, calques de la carte, fondu au noir
/// Cadence parfaitement constante : pour chaque image du film, l'image source la plus proche
/// (les clips à 24 i/s sont donc aussi ramenés à 25 ou 30 i/s, par répétition).
final class MontageRenderer {
  private let engine: MediaEngine
  private var hudCache: [String: CIImage] = [:]

  init(engine: MediaEngine) {
    self.engine = engine
  }

  private struct Shot {
    let first: Int
    let frames: Int
    let path: String?
    let uri: String?
    let start: Double
    let speed: Double
    let duration: Double
    var sound = false
  }

  /// Fondu enchaîné : fin prolongée du plan précédent, sous le plan qui apparaît.
  private struct Tail {
    let at: Int
    let frames: Int
    let path: String?
    let uri: String?
    let start: Double
    let speed: Double
    let duration: Double
  }

  /// Vidéo source prête à lire : orientation, réduction et passage HDR → SDR confiés à une
  /// AVVideoComposition (la conversion de couleurs Rec.709 fait le mappage des tons).
  private struct Source {
    let asset: AVAsset
    let track: AVAssetTrack
    let composition: AVVideoComposition
    let duration: CMTime
  }

  func render(args a: [String: Any], onProgress: @escaping (Double) -> Void) async throws -> String {
    let w = Args.int(a, "width"), h = Args.int(a, "height"), fps = Args.int(a, "fps")
    let total = Args.int(a, "totalFrames")
    let out = Args.str(a, "output")
    guard w > 0, h > 0, fps > 0, total > 0 else { throw EngineError("Timeline vide") }

    var shots: [Shot] = []
    var f = 0
    for s in Args.list(a, "shots") {
      let n = Args.int(s, "frames")
      shots.append(Shot(
        first: f, frames: n, path: s["path"] as? String, uri: s["uri"] as? String,
        start: Args.dbl(s, "start"), speed: Args.dbl(s, "speed", 1), duration: Args.dbl(s, "duration"),
        sound: (s["sound"] as? Bool) ?? false))
      f += n
    }
    let tails = Args.list(a, "tails").map {
      Tail(at: Args.int($0, "at"), frames: Args.int($0, "frames"), path: $0["path"] as? String,
           uri: $0["uri"] as? String, start: Args.dbl($0, "start"), speed: Args.dbl($0, "speed", 1),
           duration: Args.dbl($0, "duration"))
    }

    // vidéos sources (une fois par fichier, même s'il sert à plusieurs plans)
    var sources: [String: Source] = [:]
    for uri in shots.compactMap(\.uri) + tails.compactMap(\.uri) where sources[uri] == nil {
      sources[uri] = try await makeSource(uri, w: w, h: h)
    }

    // musique à partir du départ choisi : une composition la remet à zéro pour l'encodeur
    let source = try await engine.avAsset(Args.str(a, "music"))
    let music = AVMutableComposition()
    var musicTrack: AVAssetTrack?
    if let st = try await source.loadTracks(withMediaType: .audio).first,
       let ct = music.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
      let from = CMTime(seconds: max(0, Args.dbl(a, "musicStart")), preferredTimescale: 44100)
      let end = try await source.load(.duration)
      let want = CMTime(value: CMTimeValue(total), timescale: CMTimeScale(fps))
      let len = CMTimeMinimum(want, CMTimeSubtract(end, from))
      if CMTimeCompare(len, .zero) > 0 {
        try ct.insertTimeRange(CMTimeRange(start: from, duration: len), of: st, at: .zero)
        musicTrack = ct
      }
    }

    // son d'origine des plans choisis, à leur place dans le film ; la musique s'atténue
    var clipTrack: AVAssetTrack?
    var ducks: [CMTimeRange] = []
    let soundShots = shots.filter { $0.sound && $0.uri != nil }
    if !soundShots.isEmpty, let ct = music.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
      for sh in soundShots {
        guard let src = sources[sh.uri!]?.asset, let at = try await src.loadTracks(withMediaType: .audio).first else {
          continue
        }
        let range = CMTimeRange(start: CMTime(seconds: sh.start, preferredTimescale: 600),
                                duration: CMTime(seconds: sh.duration, preferredTimescale: 600))
        let place = CMTime(value: CMTimeValue(sh.first), timescale: CMTimeScale(fps))
        do {
          try ct.insertTimeRange(range, of: at, at: place)
          ducks.append(CMTimeRange(start: place, duration: CMTime(value: CMTimeValue(sh.frames), timescale: CMTimeScale(fps))))
        } catch {
          continue                                    // piste illisible : plan muet
        }
      }
      if !ducks.isEmpty { clipTrack = ct }
    }

    let job = Job(
      w: w, h: h, fps: fps, total: total, out: out, shots: shots, tails: tails, sources: sources,
      music: music, musicTrack: musicTrack, clipTrack: clipTrack, ducks: ducks,
      duck: Args.dbl(a, "duck", 0.3), args: a, onProgress: onProgress)
    // boucle d'encodage synchrone, sur sa propre file (elle attend l'encodeur)
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      DispatchQueue(label: "montage.render", qos: .userInitiated).async {
        do {
          try self.encode(job)
          cont.resume()
        } catch {
          cont.resume(throwing: error)
        }
      }
    }
    return out
  }

  private struct Job {
    let w: Int, h: Int, fps: Int, total: Int
    let out: String
    let shots: [Shot]
    let tails: [Tail]
    let sources: [String: Source]
    let music: AVAsset
    let musicTrack: AVAssetTrack?
    let clipTrack: AVAssetTrack?
    let ducks: [CMTimeRange]
    let duck: Double
    let args: [String: Any]
    let onProgress: (Double) -> Void
  }

  private func makeSource(_ uri: String, w: Int, h: Int) async throws -> Source {
    let asset = try await engine.avAsset(uri)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
      throw EngineError("Aucune piste vidéo")
    }
    let (size, transform, minFrame, nominal) = try await track.load(
      .naturalSize, .preferredTransform, .minFrameDuration, .nominalFrameRate)
    let duration = try await asset.load(.duration)
    let disp = CGRect(origin: .zero, size: size).applying(transform)
    let dw = abs(disp.width), dh = abs(disp.height)
    guard dw >= 2, dh >= 2 else { throw EngineError("Vidéo sans image") }
    // assez de pixels pour la vidéo centrée comme pour le fond : inutile de décoder en 4K
    let k = min(1, max(CGFloat(w) / dw, CGFloat(h) / dh))
    let rw = max(2, Int((dw * k / 2).rounded()) * 2)
    let rh = max(2, Int((dh * k / 2).rounded()) * 2)
    var frameDur = minFrame
    if !frameDur.isValid || frameDur.seconds <= 0 || frameDur.seconds > 0.5 {
      frameDur = CMTime(value: 1, timescale: CMTimeScale(max(1, min(240, nominal.rounded()))))
    }
    let place = transform
      .concatenating(CGAffineTransform(translationX: -disp.minX, y: -disp.minY))
      .concatenating(CGAffineTransform(scaleX: CGFloat(rw) / dw, y: CGFloat(rh) / dh))
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    layer.setTransform(place, at: .zero)
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
    instruction.layerInstructions = [layer]
    let vc = AVMutableVideoComposition()
    vc.renderSize = CGSize(width: rw, height: rh)
    vc.frameDuration = frameDur
    vc.instructions = [instruction]
    vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    return Source(asset: asset, track: track, composition: vc, duration: duration)
  }

  /// Lecture séquentielle d'un extrait ; rend l'image la plus proche de l'instant demandé.
  private final class ClipReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderVideoCompositionOutput
    private var cur: (t: Double, pb: CVPixelBuffer)?
    private var nxt: (t: Double, pb: CVPixelBuffer)?
    private var primed = false

    init(_ src: Source, start: Double, duration: Double) throws {
      reader = try AVAssetReader(asset: src.asset)
      output = AVAssetReaderVideoCompositionOutput(videoTracks: [src.track], videoSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ])
      output.videoComposition = src.composition
      output.alwaysCopiesSampleData = false
      guard reader.canAdd(output) else { throw EngineError("Vidéo non prise en charge") }
      reader.add(output)
      let st = CMTime(seconds: max(0, start), preferredTimescale: 600)
      let end = CMTimeMinimum(src.duration, CMTime(seconds: start + duration + 0.25, preferredTimescale: 600))
      if CMTimeCompare(end, st) > 0 {
        reader.timeRange = CMTimeRange(start: st, end: end)
      }
      guard reader.startReading() else { throw reader.error ?? EngineError("Lecture vidéo impossible") }
    }

    private func read() -> (t: Double, pb: CVPixelBuffer)? {
      while let sb = output.copyNextSampleBuffer() {
        if let pb = CMSampleBufferGetImageBuffer(sb) {
          return (CMSampleBufferGetPresentationTimeStamp(sb).seconds, pb)
        }
      }
      return nil
    }

    /// Image la plus proche de t (secondes, temps du fichier source).
    func frame(at t: Double) -> CVPixelBuffer? {
      if !primed {
        cur = read()
        nxt = read()
        primed = true
      }
      while let n = nxt, n.t <= t {
        cur = n
        nxt = read()
      }
      if let c = cur, let n = nxt, abs(n.t - t) < abs(t - c.t) { return n.pb }
      return cur?.pb ?? nxt?.pb
    }

    func cancel() {
      if reader.status == .reading { reader.cancelReading() }
    }
  }

  // MARK: encodage

  private func encode(_ job: Job) throws {
    let w = job.w, h = job.h, fps = job.fps, total = job.total
    let a = job.args
    let url = URL(fileURLWithPath: job.out)
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let rec709: [String: Any] = [
      AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
      AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
      AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]
    let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: w,
      AVVideoHeightKey: h,
      AVVideoColorPropertiesKey: rec709,
      AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: min(50_000_000, max(8_000_000, Int(16_000_000.0 * Double(w * h) / (1920.0 * 1080.0)))),
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoExpectedSourceFrameRateKey: fps,
        AVVideoMaxKeyFrameIntervalKey: 2 * fps,
      ] as [String: Any],
    ])
    vIn.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: w,
      kCVPixelBufferHeightKey as String: h,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ])
    guard writer.canAdd(vIn) else { throw EngineError("Encodeur vidéo indisponible") }
    writer.add(vIn)

    // musique : coupée à la durée du film, fondu de sortie par l'AVAudioMix
    let totalTime = CMTime(value: CMTimeValue(total), timescale: CMTimeScale(fps))
    var aReader: AVAssetReader?
    var aOut: AVAssetReaderAudioMixOutput?
    var aIn: AVAssetWriterInput?
    if let mt = job.musicTrack {
      let r = try AVAssetReader(asset: job.music)
      r.timeRange = CMTimeRange(start: .zero, duration: totalTime)
      let tracks = [mt] + (job.clipTrack.map { [$0] } ?? [])
      let o = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 44100,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
      ])
      let fade = CMTime(seconds: Args.dbl(a, "fadeAudio", 2.5), preferredTimescale: 600)
      let fadeStart = CMTimeSubtract(totalTime, fade)
      let mix = AVMutableAudioMix()
      mix.inputParameters = [
        Self.musicVolume(track: mt, ducks: job.ducks, duck: Float(job.duck), fadeStart: fadeStart, fade: fade)
      ] + (job.clipTrack.map { ct in
        let p = AVMutableAudioMixInputParameters(track: ct)
        p.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: CMTimeRange(start: fadeStart, duration: fade))
        return [p]
      } ?? [])
      o.audioMix = mix
      let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 44100,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 192_000,
      ])
      i.expectsMediaDataInRealTime = false
      if r.canAdd(o), writer.canAdd(i) {
        r.add(o)
        writer.add(i)
        aReader = r
        aOut = o
        aIn = i
      }
    }

    guard writer.startWriting() else { throw writer.error ?? EngineError("Encodage impossible") }
    writer.startSession(atSourceTime: .zero)
    if let r = aReader, !r.startReading() {
      writer.cancelWriting()
      throw r.error ?? EngineError("Lecture de la musique impossible")
    }

    // calques
    // titre et textes des plans : calques plein cadre, chargés à la demande
    let texts = Args.list(a, "overlays").map {
      TextLayer(path: Args.str($0, "path"), start: Args.int($0, "start"), frames: Args.int($0, "frames"),
                fade: Args.int($0, "fade"))
    }
    var hud: [Int: String] = [:]
    for e in Args.list(a, "hud") {
      let st = Args.int(e, "start")
      for (j, v) in (e["values"] as? [Any] ?? []).enumerated() {
        if let s = v as? String { hud[st + j] = s }
      }
    }
    let mapInfo = a["map"] as? [String: Any]
    let mapStart = mapInfo.map { Args.int($0, "start") } ?? -1
    let mapCount = mapInfo.map { Args.int($0, "count") } ?? 0
    let mapDir = mapInfo.map { Args.str($0, "dir") } ?? ""
    var mapIdx = -1
    var mapLayer: CIImage?
    let fadeVideo = Args.dbl(a, "fadeVideo", 1.5)
    let frameRect = CGRect(x: 0, y: 0, width: w, height: h)
    let black = CIImage(color: .black).cropped(to: frameRect)

    var g = 0
    var shotIdx = -1
    var clip: ClipReader?
    var still: CIImage?
    var tailIdx = -1
    var tailClip: ClipReader?
    var tailStill: CIImage?
    var audioDone = aIn == nil
    var shown = -1
    let interrupted = Flag()
    let observer = NotificationCenter.default.addObserver(
      forName: Notification.Name("UIApplicationDidEnterBackgroundNotification"), object: nil, queue: nil
    ) { _ in interrupted.set() }
    defer {
      NotificationCenter.default.removeObserver(observer)
      clip?.cancel()
      tailClip?.cancel()
    }
    do {
      while g < total || !audioDone {
        // iOS refuse le GPU et l'encodeur aux applis en arrière-plan : on s'arrête proprement
        if interrupted.isSet { throw InterruptedError() }
        var busy = false
        if g < total && vIn.isReadyForMoreMediaData {
          try autoreleasepool {
            // plan courant
            while shotIdx + 1 < job.shots.count && job.shots[shotIdx + 1].first <= g {
              shotIdx += 1
              clip?.cancel()
              clip = nil
              still = nil
              let s = job.shots[shotIdx]
              if let uri = s.uri, let src = job.sources[uri] {
                clip = try ClipReader(src, start: s.start, duration: s.duration)
              } else if let p = s.path {
                still = CIImage(contentsOf: URL(fileURLWithPath: p))
              }
            }
            var img = black
            if shotIdx >= 0 {
              let s = job.shots[shotIdx]
              if let c = clip {
                let t = s.start + Double(g - s.first) / Double(fps) * s.speed
                if let pb = c.frame(at: t) {
                  img = MediaEngine.blurFill(CIImage(cvPixelBuffer: pb), w: w, h: h)
                }
              } else if let st = still {
                img = st.extent.size == frameRect.size
                  ? st.transformed(by: CGAffineTransform(translationX: -st.extent.minX, y: -st.extent.minY))
                  : MediaEngine.blurFill(st, w: w, h: h)
              }
            }
            // fondu enchaîné : le plan apparaît sur la fin prolongée du précédent
            if let ti = job.tails.firstIndex(where: { g >= $0.at && g < $0.at + $0.frames }) {
              let t = job.tails[ti]
              if ti != tailIdx {
                tailIdx = ti
                tailClip?.cancel()
                tailClip = nil
                tailStill = nil
                if let uri = t.uri, let src = job.sources[uri] {
                  tailClip = try ClipReader(src, start: t.start, duration: t.duration)
                } else if let p = t.path {
                  tailStill = CIImage(contentsOf: URL(fileURLWithPath: p))
                }
              }
              var under: CIImage?
              if let c = tailClip, let pb = c.frame(at: t.start + Double(g - t.at) / Double(fps) * t.speed) {
                under = MediaEngine.blurFill(CIImage(cvPixelBuffer: pb), w: w, h: h)
              } else if let st = tailStill {
                under = st.extent.size == frameRect.size
                  ? st.transformed(by: CGAffineTransform(translationX: -st.extent.minX, y: -st.extent.minY))
                  : MediaEngine.blurFill(st, w: w, h: h)
              }
              if let u = under {
                let alpha = Double(g - t.at + 1) / Double(max(1, t.frames))
                img = Self.withAlpha(img, alpha).composited(over: u)
              }
            } else if tailIdx >= 0 {
              tailClip?.cancel()
              tailClip = nil
              tailStill = nil
              tailIdx = -1
            }
            // carte : calques dessinés par l'appli, le dernier reste affiché
            if mapStart >= 0 && g >= mapStart && mapCount > 0 {
              let idx = min(g - mapStart, mapCount - 1)
              if idx != mapIdx {
                let p = String(format: "%@/frame_%04ld.png", mapDir, idx)
                mapLayer = CIImage(contentsOf: URL(fileURLWithPath: p)) ?? mapLayer
                mapIdx = idx
              }
              if let m = mapLayer { img = m.composited(over: img) }
            }
            // titre et textes, en fondu
            for t in texts {
              let j = g - t.start
              guard j >= 0, j < t.frames else {
                t.image = nil
                continue
              }
              let fade = Double(max(1, t.fade))
              let alpha = max(0, min(1, min(Double(j + 1) / fade, Double(t.frames - j) / fade)))
              if t.image == nil { t.image = CIImage(contentsOf: URL(fileURLWithPath: t.path)) }
              if alpha > 0, let im = t.image { img = Self.withAlpha(im, alpha).composited(over: img) }
            }
            // HUD GoPro
            if let text = hud[g] {
              img = hudImage(text, w: w, h: h).composited(over: img)
            }
            // fondu au noir final
            let k = max(0, min(1, (Double(total - g) / Double(fps)) / max(1e-6, fadeVideo)))
            if k < 1 {
              let kk = CGFloat(k)
              img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: kk, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: kk, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: kk, w: 0),
              ])
            }
            guard let pool = adaptor.pixelBufferPool else {
              throw writer.error ?? EngineError("Encodeur vidéo indisponible")
            }
            var pbOut: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
            guard let pb = pbOut else { throw EngineError("Mémoire insuffisante") }
            engine.ci.render(img.cropped(to: frameRect), to: pb, bounds: frameRect, colorSpace: nil)
            let pts = CMTime(value: CMTimeValue(g), timescale: CMTimeScale(fps))
            if !adaptor.append(pb, withPresentationTime: pts) {
              throw writer.error ?? EngineError("Encodage interrompu")
            }
          }
          g += 1
          if g == total {
            vIn.markAsFinished()
            clip?.cancel()
            clip = nil
          }
          let pc = 100 * g / total
          if pc != shown {
            shown = pc
            job.onProgress(Double(g) / Double(total))
          }
          busy = true
        }
        if !audioDone, let ai = aIn, let ao = aOut, ai.isReadyForMoreMediaData {
          if let sb = ao.copyNextSampleBuffer() {
            if !ai.append(sb) { throw writer.error ?? EngineError("Encodage audio interrompu") }
          } else {
            ai.markAsFinished()
            audioDone = true
          }
          busy = true
        }
        if !busy {
          if writer.status == .failed { throw writer.error ?? EngineError("Encodage interrompu") }
          usleep(2000)
        }
      }
    } catch {
      aReader?.cancelReading()
      writer.cancelWriting()
      // encodeur coupé par le passage en arrière-plan (AVError.operationInterrupted)
      if let e = error as? AVError, e.code == .operationInterrupted { throw InterruptedError() }
      if (error as NSError).domain == AVFoundationErrorDomain, (error as NSError).code == -11847 {
        throw InterruptedError()
      }
      throw error
    }

    writer.endSession(atSourceTime: totalTime)
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? EngineError("Encodage échoué") }
  }

  /// Volume de la musique : atténuée à [duck] pendant les plans au son d'origine (rampes de
  /// 0,25 s, plages voisines fusionnées), puis fondu de sortie.
  private static func musicVolume(
    track: AVAssetTrack, ducks: [CMTimeRange], duck: Float, fadeStart: CMTime, fade: CMTime
  ) -> AVMutableAudioMixInputParameters {
    let p = AVMutableAudioMixInputParameters(track: track)
    let ramp = 0.25
    let end = fadeStart.seconds
    var merged: [(Double, Double)] = []
    for r in ducks.sorted(by: { $0.start.seconds < $1.start.seconds }) {
      let a = r.start.seconds, b = r.end.seconds
      if let last = merged.last, a - last.1 < 2 * ramp {
        merged[merged.count - 1].1 = max(last.1, b)
      } else {
        merged.append((a, b))
      }
    }
    func t(_ s: Double) -> CMTime { CMTime(seconds: max(0, s), preferredTimescale: 600) }
    var level: Float = 1
    for (a, b) in merged where a - ramp < end {
      let down = max(0, a - ramp)
      p.setVolumeRamp(fromStartVolume: 1, toEndVolume: duck, timeRange: CMTimeRange(start: t(down), end: t(min(a, end))))
      level = duck
      if b + ramp <= end {
        p.setVolumeRamp(fromStartVolume: duck, toEndVolume: 1, timeRange: CMTimeRange(start: t(b), end: t(b + ramp)))
        level = 1
      }
    }
    p.setVolumeRamp(fromStartVolume: level, toEndVolume: 0, timeRange: CMTimeRange(start: fadeStart, duration: fade))
    return p
  }

  /// Calque texte : fichier PNG plein cadre, chargé pendant son affichage seulement.
  private final class TextLayer {
    let path: String
    let start: Int
    let frames: Int
    let fade: Int
    var image: CIImage?

    init(path: String, start: Int, frames: Int, fade: Int) {
      self.path = path
      self.start = start
      self.frames = frames
      self.fade = fade
    }
  }

  /// Calque avec opacité réduite (CIColorMatrix agit sur les couleurs non prémultipliées).
  private static func withAlpha(_ im: CIImage, _ alpha: Double) -> CIImage {
    if alpha >= 1 { return im }
    return im.applyingFilter("CIColorMatrix", parameters: [
      "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alpha))
    ])
  }

  /// Vitesse et altitude en bas à droite, comme HudOverlay (Android).
  private func hudImage(_ text: String, w: Int, h: Int) -> CIImage {
    if let c = hudCache[text] { return c }
    let bw = w / 2, bh = h / 10
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    fmt.opaque = false
    let image = UIGraphicsImageRenderer(size: CGSize(width: bw, height: bh), format: fmt).image { _ in
      let font = UIFont.boldSystemFont(ofSize: CGFloat(h) / 18)
      let shadow = NSShadow()
      shadow.shadowColor = UIColor(white: 0, alpha: 200.0 / 255)
      shadow.shadowOffset = CGSize(width: CGFloat(h) / 400, height: CGFloat(h) / 400)
      shadow.shadowBlurRadius = CGFloat(h) / 300
      let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white, .shadow: shadow]
      let str = text as NSString
      let size = str.size(withAttributes: attrs)
      let x = CGFloat(bw) - CGFloat(bh) * 0.2 - size.width
      str.draw(at: CGPoint(x: x, y: CGFloat(bh) * 0.75 - font.ascender), withAttributes: attrs)
    }
    guard let cg = image.cgImage else { return CIImage.empty() }
    let ci = CIImage(cgImage: cg)
      .transformed(by: CGAffineTransform(translationX: CGFloat(w) * 0.96 - CGFloat(bw), y: CGFloat(h) * 0.06))
    if hudCache.count > 24 { hudCache.removeAll() }
    hudCache[text] = ci
    return ci
  }
}

/// L'export s'est arrêté parce que l'appli est passée en arrière-plan ; il peut reprendre.
struct InterruptedError: Error {}

/// Drapeau posé depuis une notification, lu par la boucle d'encodage.
final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  func set() {
    lock.lock()
    value = true
    lock.unlock()
  }

  var isSet: Bool {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}
