import AVFoundation
import CoreVideo
import Foundation

struct ExportOptions {
    enum Mode: String, CaseIterable { case rife = "RIFE v4", anime = "RIFE anime", blend = "Frame blend" }
    var mode: Mode = .rife
    var outputFPS: Double = 0            // 0 = match source
    var sceneCuts = true
    var cutSensitivity = 0.15            // mean luma delta that counts as a hard cut
    enum Quality: String, CaseIterable { case max = "Max", balanced = "Balanced", fast = "Fast" }
    var quality: Quality = .balanced     // v4: network runs at full / 1/2 / 1/4 size, final warp always full size
    var useGPU = false                   // only honored in the GPU build
    var dedupe = false                   // anime on 2s/3s: stretch interpolation across unique frames
    var dupThreshold = 0.004
    var aiOnlyWhenSlow = true            // faster than 1x uses the nearest source frame, no synthesis
}

private struct ExportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Decodes the source once, in order, keeping only the frames the current plan needs.
private final class SequentialFrames {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var next = 0
    private var cache: [Int: CVPixelBuffer] = [:]
    private var last: CVPixelBuffer?

    init(asset: AVAsset, track: AVAssetTrack) throws {
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ExportError(message: "Cannot read video") }
    }

    func frames(_ wanted: [Int]) -> [Int: CVPixelBuffer] {
        let maxIdx = wanted.max() ?? 0
        while next <= maxIdx {
            guard let sb = output.copyNextSampleBuffer() else { break }
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            last = pb
            if wanted.contains(next) { cache[next] = pb }
            next += 1
        }
        cache = cache.filter { wanted.contains($0.key) }
        var res: [Int: CVPixelBuffer] = [:]
        for w in wanted { if let f = cache[w] ?? last { res[w] = f } }
        return res
    }
}

enum Blender {
    static func blend(_ a: CVPixelBuffer, _ b: CVPixelBuffer, t: Float, into o: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly); CVPixelBufferLockBaseAddress(o, [])
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly); CVPixelBufferUnlockBaseAddress(o, [])
        }
        guard let ba = CVPixelBufferGetBaseAddress(a), let bb = CVPixelBufferGetBaseAddress(b), let bo = CVPixelBufferGetBaseAddress(o) else { return }
        let h = CVPixelBufferGetHeight(o), rowBytes = CVPixelBufferGetWidth(o) * 4
        let sa = CVPixelBufferGetBytesPerRow(a), sb = CVPixelBufferGetBytesPerRow(b), so = CVPixelBufferGetBytesPerRow(o)
        let wt = Int(t * 256), wi = 256 - wt
        DispatchQueue.concurrentPerform(iterations: h) { y in
            let pa = ba.advanced(by: y * sa).assumingMemoryBound(to: UInt8.self)
            let pb = bb.advanced(by: y * sb).assumingMemoryBound(to: UInt8.self)
            let po = bo.advanced(by: y * so).assumingMemoryBound(to: UInt8.self)
            for x in 0..<rowBytes { po[x] = UInt8((Int(pa[x]) * wi + Int(pb[x]) * wt) >> 8) }
        }
    }
}

final class ExportJob: ObservableObject {
    @Published var progress = 0.0
    @Published var status = ""
    @Published var running = false
    @Published var resultURL: URL?
    @Published var errorText: String?
    @Published var summary = ""
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private func checkCancel() throws {
        lock.lock(); let c = cancelled; lock.unlock()
        if c { throw ExportError(message: "Export cancelled") }
    }
    private func post(_ p: Double, _ s: String) {
        DispatchQueue.main.async { self.progress = p; self.status = s }
    }

    /// Main thread. The curve is copied so later edits can't race the render.
    func start(url: URL, curve: SpeedCurve, options: ExportOptions) {
        let snap = SpeedCurve(); snap.keys = curve.keys
        running = true; resultURL = nil; errorText = nil; progress = 0; status = "Analyzing…"
        lock.lock(); cancelled = false; lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let out = try self.run(url: url, curve: snap, opts: options)
                DispatchQueue.main.async { self.resultURL = out; self.running = false; self.status = "Done" }
            } catch {
                DispatchQueue.main.async { self.errorText = error.localizedDescription; self.running = false }
            }
        }
    }

    private func run(url: URL, curve: SpeedCurve, opts: ExportOptions) throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { throw ExportError(message: "No video track") }
        let duration = asset.duration.seconds
        let size = track.naturalSize
        let w = Int(size.width), h = Int(size.height)

        // Pass 1: tiny luma signatures for scene cuts and duplicate frames.
        let analysis = FrameAnalysis(cutThreshold: opts.cutSensitivity, dupThreshold: opts.dupThreshold)
        do {
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90])
            out.alwaysCopiesSampleData = false
            reader.add(out)
            guard reader.startReading() else { throw reader.error ?? ExportError(message: "Cannot read video") }
            var k = 0
            while let sb = out.copyNextSampleBuffer() {
                try checkCancel()
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
                analysis.append(signature: FrameAnalysis.signature(of: pb))
                k += 1
                if k % 30 == 0 { post(min(0.1, CMSampleBufferGetPresentationTimeStamp(sb).seconds / max(duration, 0.001) * 0.1), "Analyzing…") }
            }
        }
        analysis.finish()
        guard analysis.frameCount > 1 else { throw ExportError(message: "Video has too few frames") }

        let srcFPS = Double(analysis.frameCount) / duration
        let outFPS = opts.outputFPS > 0 ? opts.outputFPS : srcFPS
        let mapper = SpeedCurveMapper(curve: curve, sourceDuration: duration, sourceFPS: srcFPS, outputFPS: outFPS)
        let total = mapper.outputFrameCount

        var rife: RIFEInterpolator?
        var note = ""
        if opts.mode != .blend {
            // Models are found by content anywhere under Models/, so folder layout does not matter.
            let dir = Bundle.main.resourceURL!.appendingPathComponent("Models").path
            do {
                rife = try RIFEInterpolator(model: RIFEModelKind(rawValue: opts.mode == .anime ? 1 : 0)!, directory: dir, useGPU: opts.useGPU && RIFEInterpolator.gpuAvailable())
                rife?.flowDivisor = opts.quality == .max ? 1 : (opts.quality == .balanced ? 2 : 4)
                rife?.animeDepth = opts.quality == .max ? 2 : 1
            } catch {
                note = " (\(error.localizedDescription), using blend)"
            }
        }

        // Count the frames that will really need synthesis, so the time estimate is accurate.
        var synthTotal = 0
        for n in 0..<total {
            let s = mapper.sample(n)
            let p = analysis.plan(position: s.sourcePos, dedupe: opts.dedupe, sceneCuts: opts.sceneCuts)
            let st = mapper.sample(n + 1).sourcePos - s.sourcePos
            if p.needsInterpolation && !(opts.aiOnlyWhenSlow && st >= 1) { synthTotal += 1 }
        }

        // Writer
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("TimeRamp-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        // Match or beat the source's quality: at least the source bitrate (scaled for higher fps), and never below 0.25 bits per pixel.
        let srcRate = Double(track.estimatedDataRate) * max(1, outFPS / srcFPS)
        let bitrate = Int(min(max(max(srcRate, Double(w * h) * outFPS * 0.25), 8_000_000), 100_000_000))
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]])
        input.expectsMediaDataInRealTime = false
        input.transform = track.preferredTransform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? ExportError(message: "Cannot start writer") }
        writer.startSession(atSourceTime: .zero)

        // Own output pool: never depend on the writer's pool, which can be nil.
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var poolRef: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, poolAttrs as CFDictionary, &poolRef)
        guard let outPool = poolRef else { throw ExportError(message: "Could not create frame pool") }

        let frames = try SequentialFrames(asset: asset, track: track)
        let began = Date()
        var rifeFailed = false
        var rifeError = ""
        var aiFrames = 0, blendFrames = 0, heldFrames = 0
        var synthDone = 0
        var synthSeconds = 0.0

        for n in 0..<total {
            try checkCancel()
            let s = mapper.sample(n)
            var plan = analysis.plan(position: s.sourcePos, dedupe: opts.dedupe, sceneCuts: opts.sceneCuts)
            // Source frames advanced per output frame: >= 1 means every output frame already lands on a new source frame.
            let step = mapper.sample(n + 1).sourcePos - s.sourcePos
            if plan.needsInterpolation && opts.aiOnlyWhenSlow && step >= 1 {
                let pick = plan.t < 0.5 ? plan.a : plan.b
                plan = FramePlan(a: pick, b: pick, t: 0)
            }
            let bufs = frames.frames(plan.a == plan.b ? [plan.a] : [plan.a, plan.b])
            guard let fa = bufs[plan.a] else { throw ExportError(message: "Decode failed at frame \(plan.a)") }

            var outBuf = fa
            if plan.needsInterpolation {
                guard let fb = bufs[plan.b] else { throw ExportError(message: "Decode failed at frame \(plan.b)") }
                var dst: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, outPool, &dst)
                guard let dstBuf = dst else { throw ExportError(message: "Could not allocate an output frame") }
                var done = false
                let synthStart = Date()
                if let r = rife, !rifeFailed {
                    r.pairKey = (Int64(plan.a) << 32) | Int64(plan.b)
                    do { try r.interpolate(from: fa, to: fb, t: plan.t, output: dstBuf); done = true; aiFrames += 1 }
                    catch { rifeFailed = true; rifeError = error.localizedDescription }
                }
                if !done { Blender.blend(fa, fb, t: plan.t, into: dstBuf); blendFrames += 1 }
                outBuf = dstBuf
                synthDone += 1
                synthSeconds += Date().timeIntervalSince(synthStart)
            } else {
                heldFrames += 1
            }
            while !input.isReadyForMoreMediaData { try checkCancel(); Thread.sleep(forTimeInterval: 0.004) }
            let pts = CMTime(seconds: Double(n) / outFPS, preferredTimescale: 60000)
            if !adaptor.append(outBuf, withPresentationTime: pts) { throw writer.error ?? ExportError(message: "Write failed") }

            if n % 2 == 0 {
                let frac = Double(n + 1) / Double(total)
                let perFrame = synthDone > 0 ? synthSeconds / Double(synthDone) : 0
                let eta = Int(perFrame * Double(max(synthTotal - synthDone, 0)))
                let etaText = synthDone > 0 ? (eta >= 90 ? " · ~\(eta / 60) min left" : " · ~\(eta)s left") : ""
                post(0.1 + 0.9 * frac, "Frame \(n + 1)/\(total) · \(synthDone)/\(synthTotal) synthesized\(etaText)\(note)\(rifeFailed ? " · RIFE failed, blending" : "")")
            }
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else { throw writer.error ?? ExportError(message: "Export failed") }
        let summaryText = "\(aiFrames) AI frames, \(blendFrames) blended, \(heldFrames) original" + (rifeFailed ? " · AI failed: \(rifeError)" : "") + note
        DispatchQueue.main.async { self.summary = summaryText }
        return outURL
    }
}
