import AVFoundation
import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { m in SentTransferredFile(m.url) } importing: { r in
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent(r.file.lastPathComponent)
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: r.file, to: dst)
            return Movie(url: dst)
        }
    }
}

/// Preview player. It decodes a small copy of every frame once, then plays the EDITED timeline from those frames with the same
/// time map the exporter uses, so speed ramps, split, reverse and freeze all preview exactly as they will export.
/// (RIFE synthesis and motion blur only appear in the export.)
final class PlayerModel: ObservableObject {
    @Published var duration: Double = 0
    @Published var progress: Double = 0          // normalized source position (what the graph playhead shows)
    @Published var playing = false
    @Published var hasVideo = false
    @Published var loading = false
    @Published var speedNow = 1.0               // playback speed at the playhead (source seconds per output second)
    @Published var previewImage: CGImage?
    var curve: SpeedCurve?
    var timeline: Timeline?
    private(set) var url: URL?

    private var frames: [CGImage] = []
    private var fps = 24.0
    private var mapper: SpeedCurveMapper?
    private var mapperStamp = ""
    private var outTime = 0.0
    private var lastTick = 0.0
    private var generation = 0
    private var timer: Timer?

    init() {
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func load(_ url: URL) { DispatchQueue.main.async { self.beginLoad(url) } }

    private func beginLoad(_ url: URL) {
        self.url = url
        generation += 1
        let gen = generation
        playing = false; hasVideo = false; loading = true
        frames = []; previewImage = nil; progress = 0; outTime = 0; mapper = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = await PlayerModel.decode(url)
            await MainActor.run {
                guard let self = self, self.generation == gen else { return }
                self.loading = false
                guard let r = result else { return }
                self.frames = r.frames
                self.duration = r.duration
                self.fps = r.fps
                self.previewImage = r.frames.first
                self.hasVideo = true
            }
        }
    }

    /// Small copies of every frame, sized so all of them stay under about 150 MB.
    private static func decode(_ url: URL) async -> (frames: [CGImage], duration: Double, fps: Double)? {
        let asset = AVURLAsset(url: url)
        guard let d = try? await asset.load(.duration).seconds, d > 0,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform),
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let nominal = (try? await track.load(.nominalFrameRate)) ?? 30
        let est = max(1, Int(d * Double(nominal > 0 ? nominal : 30)))
        let budgetPixels = Double(150_000_000 / 4) / Double(est)
        var w = Int(sqrt(budgetPixels * Double(size.width / size.height)))
        w = min(max(w, 160), 640) & ~1
        let h = max(2, Int(Double(w) * Double(size.height / size.width)) & ~1)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { return nil }
        let ctx = CIContext()
        let orientation = orientationFor(transform)
        var result: [CGImage] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            var ci = CIImage(cvPixelBuffer: pb)
            if orientation != .up { ci = ci.oriented(orientation) }
            if let cg = ctx.createCGImage(ci, from: ci.extent) { result.append(cg) }
        }
        guard !result.isEmpty else { return nil }
        return (result, d, Double(result.count) / d)
    }

    private static func orientationFor(_ t: CGAffineTransform) -> CGImagePropertyOrientation {
        if t.a == 0 && t.b == 1 && t.c == -1 && t.d == 0 { return .right }
        if t.a == 0 && t.b == -1 && t.c == 1 && t.d == 0 { return .left }
        if t.a == -1 && t.d == -1 { return .down }
        return .up
    }

    private func frameIndex(_ p: Double) -> Int {
        min(max(Int((p * duration * fps).rounded()), 0), max(frames.count - 1, 0))
    }

    private func makeMapper() -> SpeedCurveMapper? {
        guard let c = curve, let t = timeline, duration > 0 else { return nil }
        return SpeedCurveMapper(curve: c, timeline: t, sourceDuration: duration, sourceFPS: fps, outputFPS: 30)
    }

    /// What the time map was built from. If the pieces (curves, splits, freezes) or the speed graph differ, the map is rebuilt, so
    /// playback can never keep following an old edit even if a change notification is missed.
    private func stamp() -> String {
        guard let c = curve, let t = timeline else { return "" }
        return String(describing: t.pieces) + "|" + String(describing: c.keys) + "|\(c.arcBlend)"
    }

    private func currentMapper() -> SpeedCurveMapper? {
        let s = stamp()
        if mapper == nil || s != mapperStamp { mapper = makeMapper(); mapperStamp = s }
        return mapper
    }

    /// Call when the speed graph or the pieces change, so playback follows the edit.
    func invalidate() {
        mapper = nil
        if !playing, hasVideo { outTime = outputTime(forSource: progress); updateSpeed() }
    }

    /// First output time at which the edited timeline shows source position p.
    private func outputTime(forSource p: Double) -> Double {
        guard let m = makeMapper() else { return 0 }
        var best = 0.0, bestErr = Double.infinity, t = 0.0
        while t <= m.outputDuration {
            let err = abs(m.sourceTime(atOutputTime: t) / duration - p)
            if err < bestErr - 1e-9 { bestErr = err; best = t }
            t += 1.0 / 60.0
        }
        return best
    }

    private func updateSpeed() {
        guard duration > 0, let m = currentMapper() else { return }
        // Keep the sampling window inside the clip: the mapper clamps outside times, which read as a fake slowdown at the ends.
        let window = min(0.06, m.outputDuration)
        guard window > 0 else { return }
        let a = min(max(outTime - window / 2, 0), m.outputDuration - window), b = a + window
        speedNow = abs(m.sourceTime(atOutputTime: b) - m.sourceTime(atOutputTime: a)) / (b - a)
    }

    // Frame-accurate readouts and stepping, all derived from one source frame index.
    var outputTimeNow: Double { outTime }
    var sourceFrame: Int { Int((progress * duration * fps).rounded()) }
    func stepFrame(_ d: Int) {
        let total = duration * fps
        guard total > 0 else { return }
        seek(Double(sourceFrame + d) / total)
    }

    func seek(_ p: Double) {
        guard hasVideo, !frames.isEmpty else { return }
        let q = min(max(p, 0), 1)
        progress = q
        previewImage = frames[frameIndex(q)]
        outTime = outputTime(forSource: q)
        updateSpeed()
    }

    /// Output length and the slowest / fastest source speed of the edited timeline: the same map the preview plays and the export follows.
    func timingSummary() -> (out: Double, lo: Double, hi: Double)? {
        guard let m = currentMapper(), m.outputDuration > 0 else { return nil }
        var lo = Double.infinity, hi = 0.0, t = 0.0
        let step = max(0.02, m.outputDuration / 200)
        while t + step <= m.outputDuration + 1e-9 {
            let v = abs(m.sourceTime(atOutputTime: t + step) - m.sourceTime(atOutputTime: t)) / step
            lo = min(lo, v); hi = max(hi, v); t += step
        }
        if !lo.isFinite { lo = 1; hi = 1 }
        return (m.outputDuration, lo, hi)
    }

    func toggle() { playing ? pause() : play() }

    func play() {
        guard hasVideo, !frames.isEmpty, let m = currentMapper() else { return }
        if outTime >= m.outputDuration - 0.05 { outTime = 0 }
        lastTick = CACurrentMediaTime()
        playing = true
    }

    func pause() { playing = false }

    private func tick() {
        guard playing, hasVideo, !frames.isEmpty else { return }
        let now = CACurrentMediaTime()
        let dt = min(now - lastTick, 0.1)
        lastTick = now
        guard let m = currentMapper() else { return }
        outTime += dt
        if outTime >= m.outputDuration { outTime = m.outputDuration; playing = false }
        progress = min(max(m.sourceTime(atOutputTime: outTime) / duration, 0), 1)
        previewImage = frames[frameIndex(progress)]
        updateSpeed()
    }
}

/// Kept for reference; the editor now draws the preview frames directly.
final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.backgroundColor = .black
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {}
}
